#requires -Version 7.0
# AI SOP installer core library (DC-014..DC-019, DC-003..DC-005).
#
# Pure library: the root bootstrap (tools/ai-sop/install-ai-sop.ps1) and the
# external bootstrap (distribution/bootstrap/install-ai-sop.ps1) parse CLI and
# dispatch here. This file declares the lock/manifest/transaction schemas and
# the Git/SVN-separated install + verify algorithms with a persistent journal
# and strong-kill recovery.
#
# Git Install uses regular submodule update/checkout and never swaps the
# `.claude` directory (DC-016). SVN Install uses an independent clone plus a
# same-volume directory rename (DC-012). Verify is local read-only (DC-015).

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot '../scripts/path-identity.ps1')
. (Join-Path $PSScriptRoot '../scripts/hidden-process.ps1')
$script:AiSopInstallGitLogRoot = Join-Path ([IO.Path]::GetTempPath()) ('ai-sop-install-' + [guid]::NewGuid().ToString('N'))

function Invoke-AiSopInstallGit {
    param(
        [string[]]$Arguments,
        [ValidatePattern('^[a-z-]+$')][string]$Operation,
        [ValidateRange(1,3600)][int]$TimeoutSeconds=300,
        [switch]$ReadOutput
    )
    [IO.Directory]::CreateDirectory($script:AiSopInstallGitLogRoot) | Out-Null
    $prefix=Join-Path $script:AiSopInstallGitLogRoot ($Operation+'-'+[guid]::NewGuid().ToString('N').Substring(0,8))
    $outFile=$prefix+'.stdout.log'; $errFile=$prefix+'.stderr.log'; $failureFile=$prefix+'.failure.json'
    $child=$null
    try {
        $child=Start-AiSopHiddenProcess -FilePath 'git' -ArgumentList $Arguments `
            -RedirectStandardOutput $outFile -RedirectStandardError $errFile -FailurePath $failureFile `
            -TimeoutSeconds $TimeoutSeconds -HeartbeatSeconds 30 -CloseStandardInput -PassThru `
            -Environment @{LC_ALL='C';GIT_TERMINAL_PROMPT='0';GCM_INTERACTIVE='never'} -Label "installer git $Operation"
        # Keep stdout a single JSON result for -OutputFormat Json callers.
        & { $child.WaitForExit() } 6>&1 | ForEach-Object { [Console]::Error.WriteLine([string]$_) }
        if ($child.ExitCode -ne 0) {
            $code=if ($child.Diagnostic -like 'PROCESS_TIMED_OUT:*') { 'AI_SOP_GIT_TIMED_OUT' } else { 'AI_SOP_GIT_FAILED' }
            $exception=[InvalidOperationException]::new("${code}: $Operation exit=$($child.ExitCode); stdout=$outFile; stderr=$errFile; $($child.Diagnostic)")
            $exception.Data['AiSopCode']=$code
            throw $exception
        }
        return @{stdoutPath=$outFile;stderrPath=$errFile;output=$(if ($ReadOutput) { [IO.File]::ReadAllText($outFile) } else { '' })}
    } catch {
        if (-not $_.Exception.Data['AiSopCode']) { $_.Exception.Data['AiSopCode']='AI_SOP_GIT_START_FAILED' }
        @{operation=$Operation;errorCode=$_.Exception.Data['AiSopCode'];message=$_.Exception.Message;stdout=$outFile;stderr=$errFile} |
            ConvertTo-Json | Set-Content -LiteralPath ($prefix+'.result.json') -Encoding utf8
        throw
    } finally { if ($child) { $child.Dispose() } }
}

function Get-AiSopGitHead {
    param([Parameter(Mandatory)][string]$Path)
    $path=Resolve-PhysicalPathIdentity $Path
    $result=Invoke-AiSopInstallGit -Arguments @('-C',$path,'rev-parse','HEAD') -Operation head -TimeoutSeconds 10 -ReadOutput
    return $result.output.Trim()
}

function Get-AiSopSchemaRoot {
    return Join-Path $PSScriptRoot "../schemas"
}

function Test-AiSopLock {
    param([string]$Path)
    $schema = Join-Path (Get-AiSopSchemaRoot) "ai-sop-lock.schema.json"
    try { return [bool](Get-Content -Raw -LiteralPath $Path | Test-Json -SchemaFile $schema) }
    catch { return $false }
}

function Test-AiSopManifest {
    param([string]$Path)
    $schema = Join-Path (Get-AiSopSchemaRoot) "ai-sop-project-manifest.schema.json"
    try { return [bool](Get-Content -Raw -LiteralPath $Path | Test-Json -SchemaFile $schema) }
    catch { return $false }
}

function Test-AiSopInstallTransaction {
    param([string]$Path)
    $schema = Join-Path (Get-AiSopSchemaRoot) "ai-sop-install-transaction.schema.json"
    try { return [bool](Get-Content -Raw -LiteralPath $Path | Test-Json -SchemaFile $schema) }
    catch { return $false }
}

function Get-AiSopSha256 {
    param([Parameter(Mandatory)][string]$Path)
    # Get-FileHash only works on files, not directories. For a directory,
    # use the git HEAD commit SHA if it's a git repo, else empty string.
    if (Test-Path -LiteralPath $Path -PathType Container) {
        $gitDir = Join-Path $Path ".git"
        if (Test-Path -LiteralPath $gitDir) {
            return Get-AiSopGitHead -Path $Path
        }
        return ""
    }
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLower()
}

function Get-AiSopGitBlobSha256 {
    param(
        [Parameter(Mandatory)][string]$GitDir,
        [Parameter(Mandatory)][string]$Commit,
        [Parameter(Mandatory)][string]$Path
    )
    # DC-004: hash the raw Git blob byte stream (git cat-file blob <commit>:<path>).
    $spec = "$Commit`:$Path"
    $GitDir=Resolve-PhysicalPathIdentity $GitDir
    $result=Invoke-AiSopInstallGit -Arguments @("--git-dir=$GitDir",'cat-file','blob',$spec) -Operation blob -TimeoutSeconds 10
    return (Get-FileHash -LiteralPath $result.stdoutPath -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Resolve-AiSopLockPath {
    param(
        [Parameter(Mandatory)][string]$WorkspaceRoot
    )
    $wsLock = Join-Path $WorkspaceRoot ".ai-workspace/ai-sop.lock.json"
    $legacyLock = Join-Path $WorkspaceRoot "tools/ai-sop/ai-sop.lock.json"
    if (Test-Path -LiteralPath $wsLock -PathType Leaf) {
        return $wsLock
    }
    if (Test-Path -LiteralPath $legacyLock -PathType Leaf) {
        return $legacyLock
    }
    if (Test-Path -LiteralPath (Join-Path $WorkspaceRoot ".ai-workspace/.git")) {
        return $wsLock
    }
    return $legacyLock
}

function Test-AiSopIsLocalGitSourceUrl {
    param([string]$SourceUrl)
    if ([string]::IsNullOrWhiteSpace($SourceUrl)) { return $false }
    $u = $SourceUrl.Trim()
    if ($u -match '^(?i:https?|ssh|git)://') { return $false }
    if ($u -match '^[A-Za-z0-9._-]+@[A-Za-z0-9._-]+:') { return $false }
    if ($u -match '^(?i:file)://') { return $true }
    if ($u -match '^[A-Za-z]:[\\/]' -or $u.StartsWith('\\') -or $u.StartsWith('/') -or $u.StartsWith('./') -or $u.StartsWith('../') -or $u.StartsWith('.\') -or $u.StartsWith('..\')) { return $true }
    return $false
}

function Write-AiSopLock {
    param(
        [Parameter(Mandatory)][string]$WorkspaceRoot,
        [Parameter(Mandatory)][string]$SopRoot,
        [string]$SourceUrl = "",
        [string]$FallbackSourceUrl = "",
        [string]$TargetPath = "",
        [switch]$Quiet
    )
    $headCommit = ""
    if (Test-Path -LiteralPath (Join-Path $SopRoot ".git")) {
        $headCommit = Get-AiSopGitHead -Path $SopRoot
    }
    if ([string]::IsNullOrWhiteSpace($headCommit) -or $headCommit.Trim() -notmatch '^[0-9a-f]{40}$') {
        $ex = [System.Exception]::new("Unable to read valid 40-char HEAD commit from '$SopRoot'.")
        $ex.Data['AiSopCode'] = 'AI_SOP_LOCK_MISSING'
        throw $ex
    }
    $headCommit = $headCommit.Trim()

    $manifestFile = Join-Path $SopRoot "distribution/project-manifest.json"
    $resolvedSourceUrl = $SourceUrl
    if ([string]::IsNullOrWhiteSpace($resolvedSourceUrl)) {
        $detectedOrigin = ((& git -C $SopRoot remote get-url origin 2>$null) | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($detectedOrigin)) {
            $resolvedSourceUrl = $detectedOrigin
        }
    }
    if ([string]::IsNullOrWhiteSpace($resolvedSourceUrl) -and -not [string]::IsNullOrWhiteSpace($FallbackSourceUrl)) {
        $resolvedSourceUrl = $FallbackSourceUrl.Trim()
    }
    if ([string]::IsNullOrWhiteSpace($resolvedSourceUrl) -and (Test-Path -LiteralPath $manifestFile -PathType Leaf)) {
        try {
            $manifestMeta = Get-Content -Raw -LiteralPath $manifestFile | ConvertFrom-Json
            if ($manifestMeta.PSObject.Properties['sourceUrl'] -and -not [string]::IsNullOrWhiteSpace([string]$manifestMeta.sourceUrl)) {
                $resolvedSourceUrl = ([string]$manifestMeta.sourceUrl).Trim()
                if (-not $Quiet) {
                    [Console]::Error.WriteLine("[WARN] .ai-sop has no 'origin' remote and -SourceUrl was omitted; falling back to project-manifest.json sourceUrl '$resolvedSourceUrl'.")
                }
            }
        } catch {}
    }
    if ([string]::IsNullOrWhiteSpace($resolvedSourceUrl)) {
        $ex = [System.Exception]::new("Unable to detect .ai-sop origin remote; pass -SourceUrl explicitly when bootstrapping ai-sop.lock.json.")
        $ex.Data['AiSopCode'] = 'AI_SOP_SOURCE_URL_REQUIRED'
        throw $ex
    }

    $getLfLockSha = {
        param([string]$p, [string]$label)
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
            $ex = [System.Exception]::new("Missing required lock component '$label': $p")
            $ex.Data['AiSopCode'] = 'AI_SOP_LOCK_COMPONENT_MISSING'
            throw $ex
        }
        $normBytes = Get-AiSopNormalizedFileBytes -FilePath $p
        $sha = ([Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($normBytes))).ToLowerInvariant()
        if ($sha -notmatch '^[0-9a-f]{64}$') {
            $ex = [System.Exception]::new("Invalid SHA-256 computed for lock component '$label': $p")
            $ex.Data['AiSopCode'] = 'AI_SOP_LOCK_INVALID'
            throw $ex
        }
        return $sha
    }
    $manifestSha = & $getLfLockSha $manifestFile 'manifest'
    $coreFile = Join-Path $SopRoot "distribution/install-ai-sop-core.ps1"
    $coreSha = & $getLfLockSha $coreFile 'core'
    $bootstrapFile = Join-Path $SopRoot "distribution/bootstrap/install-ai-sop.ps1"
    $bootstrapSha = & $getLfLockSha $bootstrapFile 'bootstrap'
    $certFile = Join-Path $SopRoot "distribution/harness-certification.json"
    $certSha = & $getLfLockSha $certFile 'certification'

    $lockPath = if (-not [string]::IsNullOrWhiteSpace($TargetPath)) {
        $TargetPath
    } else {
        Resolve-AiSopLockPath -WorkspaceRoot $WorkspaceRoot
    }
    $lockDir = Split-Path -Parent $lockPath
    if (-not (Test-Path -LiteralPath $lockDir)) {
        New-Item -ItemType Directory -Path $lockDir -Force | Out-Null
    }
    if (-not $Quiet -and (Test-AiSopIsLocalGitSourceUrl -SourceUrl $resolvedSourceUrl)) {
        $relLabel = try { [System.IO.Path]::GetRelativePath($WorkspaceRoot, $lockPath).Replace('\', '/') } catch { $lockPath }
        [Console]::Error.WriteLine("[WARN] SOP_LOCK_LOCAL_SOURCE: writing local filesystem path '$resolvedSourceUrl' into $relLabel. Other machines/teammates will fail to restore .ai-sop; use a shared remote Git URL before committing to a team repo.")
    }
    $lockObj = [ordered]@{
        schemaVersion = "1.0"
        sourceUrl = $resolvedSourceUrl
        commit = $headCommit
        manifest = [ordered]@{
            path = "distribution/project-manifest.json"
            blobSha256 = $manifestSha
        }
        core = [ordered]@{
            path = "distribution/install-ai-sop-core.ps1"
            blobSha256 = $coreSha
        }
        bootstrap = [ordered]@{
            path = "distribution/bootstrap/install-ai-sop.ps1"
            blobSha256 = $bootstrapSha
        }
        certification = [ordered]@{
            path = "distribution/harness-certification.json"
            blobSha256 = $certSha
        }
    }
    $lockJson = (($lockObj | ConvertTo-Json -Depth 10) -replace "`r`n", "`n")
    if (-not $lockJson.EndsWith("`n")) { $lockJson += "`n" }

    $tmpPath = Join-Path $lockDir ("ai-sop.lock.json.tmp." + [guid]::NewGuid().ToString("N").Substring(0, 12))
    try {
        [System.IO.File]::WriteAllText($tmpPath, $lockJson, [System.Text.UTF8Encoding]::new($false))
        if (-not (Test-AiSopLock -Path $tmpPath)) {
            $ex = [System.Exception]::new("Generated ai-sop.lock.json failed schema validation before commit.")
            $ex.Data['AiSopCode'] = 'AI_SOP_LOCK_INVALID'
            throw $ex
        }
        [System.IO.File]::Move($tmpPath, $lockPath, $true)
    } finally {
        if (Test-Path -LiteralPath $tmpPath -PathType Leaf) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
    }
    return $lockPath
}

function Read-AiSopLock {
    param([Parameter(Mandatory)][string]$WorkspaceRoot)
    $lockPath = Resolve-AiSopLockPath -WorkspaceRoot $WorkspaceRoot
    if (-not (Test-Path -LiteralPath $lockPath -PathType Leaf)) {
        throw "AI_SOP_LOCK_MISSING"
    }
    if (-not (Test-AiSopLock -Path $lockPath)) {
        throw "AI_SOP_LOCK_INVALID"
    }
    return Get-Content -Raw -LiteralPath $lockPath | ConvertFrom-Json
}

function Resolve-AiSopMode {
    param(
        [string]$Mode,          # Auto|Git|Svn
        [string]$WorkspaceRoot
    )
    if ($Mode -eq "Git") { return "Git" }
    if ($Mode -eq "Svn") { return "Svn" }
    # Auto: SVN wins when the working copy is also SVN-managed.
    $svn = Join-Path $WorkspaceRoot ".svn"
    if (Test-Path -LiteralPath $svn) { return "Svn" }
    return "Git"
}

function Get-AiSopTransactionRoot {
    param([Parameter(Mandatory)][string]$WorkspaceRoot)
    return Join-Path $WorkspaceRoot ".ai-sop-staging/transactions"
}

function New-AiSopInstallResult {
    param(
        [string]$Action,
        [string]$Mode,
        [string]$SourceUrl,
        [string]$Commit,
        [string]$Result,         # INSTALLED|VERIFIED|INSTALL_TRANSACTION_INCOMPLETE|...
        [string[]]$ChangedProjections = @(),
        [string]$ErrorCode = "",
        [string]$ErrorMessage = ""
    )
    return [ordered]@{
        schemaVersion       = "1.0"
        action              = $Action
        mode                = $Mode
        sourceUrl           = $SourceUrl
        commit              = $Commit
        result              = $Result
        changedProjections  = $ChangedProjections
        errorCode           = $ErrorCode
        errorMessage        = $ErrorMessage
    }
}

function Restore-AiSopInstallTransactions {
    # DC-018: 显式 Install 前恢复未决日志；Verify 仅检查，不执行恢复。
    param(
        [Parameter(Mandatory)][string]$WorkspaceRoot,
        [Parameter(Mandatory)][string]$ClaudeRoot
    )
    $txRoot = Get-AiSopTransactionRoot -WorkspaceRoot $WorkspaceRoot
    if (-not (Test-Path -LiteralPath $txRoot)) { return }
    $journals = Get-ChildItem -LiteralPath $txRoot -Directory -ErrorAction SilentlyContinue
    foreach ($j in $journals) {
        $journalPath = Join-Path $j.FullName "journal.json"
        $markerPath = Join-Path $j.FullName "commit.marker"
        if (-not (Test-Path -LiteralPath $journalPath)) {
            # No journal: incomplete staging, leave for explicit review.
            continue
        }
        if (-not (Test-AiSopInstallTransaction -Path $journalPath)) {
            throw "AI_SOP_JOURNAL_INVALID"
        }
        $journal = Get-Content -Raw -LiteralPath $journalPath | ConvertFrom-Json
        $hasMarker = Test-Path -LiteralPath $markerPath
        if ([string]$journal.phase -eq "PREPARED" -and -not $hasMarker) {
            # Rollback in reverse: restore each item from backup.
            foreach ($item in ($journal.items | Sort-Object -Descending)) {
                if (-not $item.applied) { continue }
                if ([string]$item.kind -eq "svn-directory") {
                    [void](Invoke-AiSopSvnRollback -WorkspaceRoot $WorkspaceRoot -TransactionId ([string]$journal.transactionId))
                    continue
                }
                $backup = Join-Path $j.FullName $item.backupPath
                if ([string]::IsNullOrWhiteSpace($item.backupPath) -or -not (Test-Path -LiteralPath $backup)) {
                    continue
                }
                $target = Join-Path $WorkspaceRoot $item.targetPath
                Copy-Item -LiteralPath $backup -Destination $target -Force
            }
        }
        # COMMITTED or valid marker: idempotent roll-forward (no-op here;
        # the next Install re-verifies). Cleanup of COMMITTED journals is
        # performed only after a successful Verify of the final state.
    }
}

function Invoke-AiSopVerifyProjections {
    # DC-015/DC-019: verify each projection target hash matches the manifest,
    # and verify 3-layer directory projections (L1 -> L2 -> L3) for skills/agents.
    param(
        [Parameter(Mandatory)][object]$Manifest,
        [Parameter(Mandatory)][string]$WorkspaceRoot,
        [Parameter(Mandatory)][string]$ClaudeRoot
    )
    $changed = @()
    foreach ($p in $Manifest.projections) {
        $targetPath = Join-Path $WorkspaceRoot $p.target
        if (-not (Test-Path -LiteralPath $targetPath)) {
            throw "AI_SOP_PROJECTION_MISSING"
        }
        if ((Get-AiSopProjectionVerifyMode -Projection $p) -eq "json-hooks-merge") {
            if (-not (Test-AiSopClaudeSettingsHasSopHooks -TargetPath $targetPath)) {
                throw "AI_SOP_PROJECTION_DRIFT"
            }
            continue
        }
        # Render target hash = UTF-8 no BOM + LF bytes of the current file
        # after normalizing CRLF to LF (DC-004).
        $raw = [System.IO.File]::ReadAllText($targetPath)
        $lf = $raw -replace "`r`n", "`n"
        $enc = [System.Text.UTF8Encoding]::new($false)
        $hash = [System.Security.Cryptography.SHA256]::Create().ComputeHash(
            $enc.GetBytes($lf)
        ) | ForEach-Object { $_.ToString("x2") } | Join-String
        if ($hash -cne $p.targetSha256) {
            throw "AI_SOP_PROJECTION_DRIFT"
        }
    }

    # Verify 3-layer directory projections (skills/agents) whenever source directories exist in SopRoot.
    $dirDrifts = @(Get-AiSopDirectoryProjectionDrifts -WorkspaceRoot $WorkspaceRoot -SopRoot $ClaudeRoot)
    if ($dirDrifts.Count -gt 0) {
        $first = $dirDrifts[0]
        if ($first -match '^AI_SOP_SKILL_CONFLICT:') {
            throw $first
        }
        throw "AI_SOP_PROJECTION_DRIFT"
    }
    return $changed
}

function Invoke-AiSopVerify {
    # DC-015: read-only verification of checkout, lock, manifest, projections.
    param(
        [Parameter(Mandatory)][string]$WorkspaceRoot,
        [Parameter(Mandatory)][string]$Mode,
        [string]$SourceUrl = "",
        [Parameter(Mandatory)][string]$OutputFormat,
        # Internal Install continuation only; public Verify never supplies it.
        [string]$CompletingTransactionId = ""
    )
    try {
        $lock = Read-AiSopLock -WorkspaceRoot $WorkspaceRoot
    } catch {
        $r = New-AiSopInstallResult -Action "Verify" -Mode $Mode -SourceUrl $SourceUrl `
            -Commit "" -Result "LOCK_MISSING" -ErrorCode $_.Exception.Message
        return $r
    }
    $claudeRoot = Join-Path $WorkspaceRoot ".ai-sop"
    # Report any incomplete transaction first (DC-018).
    $txRoot = Get-AiSopTransactionRoot -WorkspaceRoot $WorkspaceRoot
    if (Test-Path -LiteralPath $txRoot) {
        $pending = Get-ChildItem -LiteralPath $txRoot -Directory -ErrorAction SilentlyContinue
        foreach ($p in $pending) {
            $jp = Join-Path $p.FullName "journal.json"
            $mp = Join-Path $p.FullName "commit.marker"
            if ((Test-Path -LiteralPath $jp) -and -not (Test-Path -LiteralPath $mp)) {
                # Verify the just-applied installation before writing its marker.
                # Only this exact, fully applied transaction may be pending; other
                # journals and mismatched identities must still block completion.
                if ($Mode -eq 'Svn' -and $CompletingTransactionId -ceq $p.Name -and
                    (Test-AiSopInstallTransaction -Path $jp)) {
                    $journal = Get-Content -LiteralPath $jp -Raw | ConvertFrom-Json
                    $item = @($journal.items)[0]
                    if ($journal.transactionId -ceq $CompletingTransactionId -and
                        $journal.phase -ceq 'PREPARED' -and $journal.mode -ceq 'Svn' -and
                        $journal.action -ceq 'Install' -and
                        (Resolve-PhysicalPathIdentity $journal.workspaceRoot) -ceq (Resolve-PhysicalPathIdentity $WorkspaceRoot) -and
                        $journal.sourceCommit -ceq $lock.commit -and $journal.sourceUrl -ceq $lock.sourceUrl -and
                        @($journal.items).Count -eq 1 -and $item.kind -ceq 'svn-directory' -and
                        $item.targetPath -ceq '.ai-sop' -and $item.applied -eq $true -and
                        $item.afterSha256 -ceq $lock.commit) { continue }
                }
                return New-AiSopInstallResult -Action "Verify" -Mode $Mode `
                    -SourceUrl $lock.sourceUrl -Commit $lock.commit `
                    -Result "INSTALL_TRANSACTION_INCOMPLETE" `
                    -ErrorCode "AI_SOP_TX_PREPARED_NO_MARKER"
            }
        }
    }
    # Verify .claude checkout HEAD == lock commit.
    if (Test-Path -LiteralPath (Join-Path $claudeRoot ".git")) {
        try { $head = Get-AiSopGitHead -Path $claudeRoot }
        catch {
            return New-AiSopInstallResult -Action 'Verify' -Mode $Mode -SourceUrl $lock.sourceUrl -Commit $lock.commit `
                -Result 'GIT_FAILED' -ErrorCode ([string]$_.Exception.Data['AiSopCode']) -ErrorMessage $_.Exception.Message
        }
        if ([string]$head -cne $lock.commit) {
            return New-AiSopInstallResult -Action "Verify" -Mode $Mode `
                -SourceUrl $lock.sourceUrl -Commit $lock.commit `
                -Result "COMMIT_MISMATCH" -ErrorCode "AI_SOP_HEAD_DRIFT" `
                -ErrorMessage "claude HEAD=$head lock=$($lock.commit)"
        }
    } else {
        return New-AiSopInstallResult -Action "Verify" -Mode $Mode `
            -SourceUrl $lock.sourceUrl -Commit $lock.commit `
            -Result "CHECKOUT_MISSING" -ErrorCode "AI_SOP_NO_CLAUDE_CHECKOUT"
    }
    # Verify manifest exists and all locked component blob hashes match lock.
    $manifestPath = Join-Path $claudeRoot $lock.manifest.path
    if (-not (Test-Path -LiteralPath $manifestPath) -or -not (Test-AiSopManifest -Path $manifestPath)) {
        return New-AiSopInstallResult -Action "Verify" -Mode $Mode `
            -SourceUrl $lock.sourceUrl -Commit $lock.commit `
            -Result "MANIFEST_MISSING" -ErrorCode "AI_SOP_MANIFEST_INVALID"
    }
    foreach ($lockKey in @("manifest", "core", "bootstrap", "certification")) {
        $entry = $lock.$lockKey
        if ($null -eq $entry -or [string]::IsNullOrWhiteSpace([string]$entry.path) -or [string]::IsNullOrWhiteSpace([string]$entry.blobSha256)) {
            continue
        }
        $compPath = Join-Path $claudeRoot ([string]$entry.path)
        if (-not (Test-Path -LiteralPath $compPath -PathType Leaf)) {
            return New-AiSopInstallResult -Action "Verify" -Mode $Mode `
                -SourceUrl $lock.sourceUrl -Commit $lock.commit `
                -Result "LOCK_HASH_MISMATCH" -ErrorCode "AI_SOP_LOCK_COMPONENT_MISSING" `
                -ErrorMessage "Missing locked component '$lockKey': $($entry.path)"
        }
        $rawSha = Get-AiSopSha256 -Path $compPath
        $lfSha = ([Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData((Get-AiSopNormalizedFileBytes -FilePath $compPath)))).ToLowerInvariant()
        $expectedSha = ([string]$entry.blobSha256).ToLowerInvariant()
        if ($rawSha -cne $expectedSha -and $lfSha -cne $expectedSha) {
            return New-AiSopInstallResult -Action "Verify" -Mode $Mode `
                -SourceUrl $lock.sourceUrl -Commit $lock.commit `
                -Result "LOCK_HASH_MISMATCH" -ErrorCode "AI_SOP_LOCK_HASH_MISMATCH" `
                -ErrorMessage "Locked component '$lockKey' ($($entry.path)) hash mismatch: actual=$rawSha expected=$expectedSha"
        }
    }
    $manifest = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
    try {
        $null = Invoke-AiSopVerifyProjections -Manifest $manifest `
            -WorkspaceRoot $WorkspaceRoot -ClaudeRoot $claudeRoot
    } catch {
        return New-AiSopInstallResult -Action "Verify" -Mode $Mode `
            -SourceUrl $lock.sourceUrl -Commit $lock.commit `
            -Result "PROJECTION_DRIFT" -ErrorCode $_.Exception.Message
    }
    $stackContractScript = Join-Path $claudeRoot "scripts/stack-contract.ps1"
    if (Test-Path -LiteralPath $stackContractScript -PathType Leaf) {
        . $stackContractScript
        $stackLockCheck = Test-AiSopStackLockCompliance -WorkspaceRoot $WorkspaceRoot
        if ($stackLockCheck.HasLock -and -not $stackLockCheck.Pass) {
            return New-AiSopInstallResult -Action "Verify" -Mode $Mode `
                -SourceUrl $lock.sourceUrl -Commit $lock.commit `
                -Result $stackLockCheck.ErrorCode -ErrorCode $stackLockCheck.ErrorCode `
                -ErrorMessage $stackLockCheck.Detail
        }
        $stackManifestCheck = Test-AiSopStackManifest -WorkspaceRoot $WorkspaceRoot
        if ($stackManifestCheck.Present -and -not $stackManifestCheck.Pass) {
            return New-AiSopInstallResult -Action "Verify" -Mode $Mode `
                -SourceUrl $lock.sourceUrl -Commit $lock.commit `
                -Result $stackManifestCheck.ErrorCode -ErrorCode $stackManifestCheck.ErrorCode `
                -ErrorMessage $stackManifestCheck.Detail
        }
    }
    return New-AiSopInstallResult -Action "Verify" -Mode $Mode `
        -SourceUrl $lock.sourceUrl -Commit $lock.commit -Result "VERIFIED"
}

function Write-AiSopInstallResult {
    param([Parameter(Mandatory)][object]$Result, [string]$OutputFormat)
    if ($OutputFormat -eq "Json") {
        $Result | ConvertTo-Json -Compress
    } else {
        Write-Host "action=$($Result.action) mode=$($Result.mode) result=$($Result.result)"
        if ($Result.commit) { Write-Host "commit=$($Result.commit)" }
        if ($Result.errorCode) { Write-Host "errorCode=$($Result.errorCode)" }
        if ($Result.errorMessage) { Write-Host "errorMessage=$($Result.errorMessage)" }
        if ($Result.changedProjections.Count -gt 0) {
            Write-Host "changedProjections=$($Result.changedProjections -join ',')"
        }
    }
}

function Get-AiSopProjectionVerifyMode {
    param([object]$Projection)
    $mode = [string]$Projection.verifyMode
    if ([string]::IsNullOrWhiteSpace($mode)) {
        return "bytes"
    }
    return $mode
}

function ConvertTo-AiSopOrderedHashtable {
    param($Value)
    if ($null -eq $Value) {
        return [ordered]@{}
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $out = [ordered]@{}
        foreach ($key in $Value.Keys) {
            $out[[string]$key] = ConvertTo-AiSopOrderedHashtable $Value[$key]
        }
        return $out
    }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
        $list = @()
        foreach ($item in $Value) {
            $list += ,(ConvertTo-AiSopOrderedHashtable $item)
        }
        return $list
    }
    return $Value
}

function Merge-AiSopClaudeSettingsHooks {
    param(
        [Parameter(Mandatory)][string]$TemplatePath,
        [Parameter(Mandatory)][string]$TargetPath
    )
    $enc = [System.Text.UTF8Encoding]::new($false)
    $templateRaw = [System.IO.File]::ReadAllText($TemplatePath)
    $template = $templateRaw | ConvertFrom-Json -AsHashtable -Depth 100
    $existing = [ordered]@{}
    if (Test-Path -LiteralPath $TargetPath -PathType Leaf) {
        try {
            $existingRaw = [System.IO.File]::ReadAllText($TargetPath)
            $parsed = $existingRaw | ConvertFrom-Json -AsHashtable -Depth 100
            $existing = ConvertTo-AiSopOrderedHashtable $parsed
        } catch {
            $existing = [ordered]@{}
        }
    }
    if ($existing -isnot [System.Collections.IDictionary]) {
        $existing = [ordered]@{}
    }
    $hooksValue = $existing["hooks"]
    if ($hooksValue -isnot [System.Collections.IDictionary]) {
        $existing["hooks"] = [ordered]@{}
    }
    foreach ($eventName in @("SessionStart", "SessionEnd", "PreToolUse")) {
        $existing.hooks[$eventName] = $template.hooks[$eventName]
    }
    $json = ($existing | ConvertTo-Json -Depth 30) -replace "`r`n", "`n"
    if (-not $json.EndsWith("`n")) {
        $json += "`n"
    }
    $tgtDir = Split-Path -Parent $TargetPath
    if (-not (Test-Path -LiteralPath $tgtDir)) {
        New-Item -ItemType Directory -Path $tgtDir -Force | Out-Null
    }
    [System.IO.File]::WriteAllBytes($TargetPath, $enc.GetBytes($json))
}

function Test-AiSopClaudeSettingsHasSopHooks {
    param([Parameter(Mandatory)][string]$TargetPath)
    if (-not (Test-Path -LiteralPath $TargetPath -PathType Leaf)) {
        return $false
    }
    try {
        $raw = [System.IO.File]::ReadAllText($TargetPath)
        $obj = $raw | ConvertFrom-Json -Depth 100
    } catch {
        return $false
    }
    $blob = ($obj | ConvertTo-Json -Depth 30)
    return (
        $blob -match "hook-wrapper\.ps1" -or
        $blob -match "hook-dispatcher\.ps1"
    ) -and (
        $blob -match "SESSION_START" -or $blob -match "SessionStart"
    ) -and (
        $blob -match "PRE_TOOL_USE" -or $blob -match "PreToolUse"
    )
}

function Get-AiSopProjectionBytes {
    # Render the canonical projection bytes for a source file: UTF-8 no BOM + LF.
    param([Parameter(Mandatory)][string]$SourcePath)
    $raw = [System.IO.File]::ReadAllText($SourcePath)
    $lf = $raw -replace "`r`n", "`n"
    $enc = [System.Text.UTF8Encoding]::new($false)
    return $enc.GetBytes($lf)
}

function Test-AiSopIsBinaryFile {
    param([Parameter(Mandatory)][string]$FilePath)
    $ext = [System.IO.Path]::GetExtension($FilePath).ToLowerInvariant()
    if ($ext -in @('.png','.jpg','.jpeg','.gif','.webp','.ico','.pdf','.zip','.gz','.tar','.7z','.jar','.war','.class','.xlsx','.xls','.docx','.pptx','.bin','.bytes','.exe','.dll','.so','.dylib','.woff','.woff2','.ttf','.otf','.mp3','.mp4','.ogg','.wav')) {
        return $true
    }
    $bytes = [System.IO.File]::ReadAllBytes($FilePath)
    $checkLen = [Math]::Min($bytes.Length, 8192)
    for ($i = 0; $i -lt $checkLen; $i++) {
        if ($bytes[$i] -eq 0) { return $true }
    }
    return $false
}

function Get-AiSopNormalizedFileBytes {
    # Binary-safe projection bytes: raw bytes for binary files; UTF-8 no BOM + LF for text files.
    param([Parameter(Mandatory)][string]$FilePath)
    if (Test-AiSopIsBinaryFile -FilePath $FilePath) {
        return [System.IO.File]::ReadAllBytes($FilePath)
    }
    $raw = [System.IO.File]::ReadAllText($FilePath)
    $lf = $raw -replace "`r`n", "`n"
    $enc = [System.Text.UTF8Encoding]::new($false)
    return $enc.GetBytes($lf)
}

function Get-AiSopTreeSha256 {
    # Deterministic recursive hash of a directory: sort files by relative path,
    # hash each file's normalized bytes (raw for binary, LF-normalized UTF-8 for text),
    # feed "<relpath>\0<hash>\n" into a running SHA-256.
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return "" }
    $fileMap = [System.Collections.Generic.SortedDictionary[string,string]]::new([System.StringComparer]::Ordinal)
    foreach ($f in (Get-ChildItem -LiteralPath $Path -Recurse -File)) {
        $rel = $f.FullName.Substring($Path.Length).TrimStart('\','/') -replace '\\','/'
        $fileMap[$rel] = $f.FullName
    }
    return (Get-AiSopFileMapSha256 -FileMap $fileMap)
}

function Get-AiSopFileMapSha256 {
    param([Parameter(Mandatory)][System.Collections.Generic.SortedDictionary[string,string]]$FileMap)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = New-Object System.IO.MemoryStream
    try {
        foreach ($kvp in $FileMap.GetEnumerator()) {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($kvp.Key)
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.WriteByte(0)
            $content = Get-AiSopNormalizedFileBytes -FilePath $kvp.Value
            $h = $sha.ComputeHash($content)
            $hex = ($h | ForEach-Object { $_.ToString("x2") }) -join ''
            $hbytes = [System.Text.Encoding]::UTF8.GetBytes($hex + "`n")
            $stream.Write($hbytes, 0, $hbytes.Length)
        }
        $final = $sha.ComputeHash($stream.ToArray())
        return (($final | ForEach-Object { $_.ToString("x2") }) -join '')
    } finally {
        $stream.Dispose()
        $sha.Dispose()
    }
}

function Get-AiSopExpectedOverlayTreeSha256 {
    # Read-only computation of the expected 3-layer merged directory tree SHA-256
    # (L1 Core -> L2 Stack -> L3 Workspace). Throws AI_SOP_SKILL_CONFLICT on L1 collision.
    param(
        [Parameter(Mandatory)][string]$CoreSourcePath,
        [AllowEmptyString()][string]$StackSourcePath = "",
        [AllowEmptyString()][string]$WorkspaceSourcePath = "",
        [string]$Kind = "skills"
    )
    $fileMap = [System.Collections.Generic.SortedDictionary[string,string]]::new([System.StringComparer]::Ordinal)
    $coreNames = @{}
    if (Test-Path -LiteralPath $CoreSourcePath -PathType Container) {
        Get-ChildItem -LiteralPath $CoreSourcePath | ForEach-Object {
            $coreNames[$_.Name.ToLowerInvariant()] = $_.Name
        }
        foreach ($f in (Get-ChildItem -LiteralPath $CoreSourcePath -Recurse -File)) {
            $rel = $f.FullName.Substring($CoreSourcePath.Length).TrimStart('\','/') -replace '\\','/'
            $fileMap[$rel] = $f.FullName
        }
    }

    foreach ($overlayPath in @($StackSourcePath, $WorkspaceSourcePath)) {
        if ([string]::IsNullOrWhiteSpace($overlayPath) -or -not (Test-Path -LiteralPath $overlayPath -PathType Container)) {
            continue
        }
        foreach ($item in (Get-ChildItem -LiteralPath $overlayPath)) {
            $itemNameLower = $item.Name.ToLowerInvariant()
            if (-not ($item.PSIsContainer -or ($item -is [System.IO.DirectoryInfo])) -and $itemNameLower -in @("readme.md", ".gitkeep")) {
                continue
            }
            if ($coreNames.ContainsKey($itemNameLower)) {
                $code = "AI_SOP_SKILL_CONFLICT"
                $ex = [InvalidOperationException]::new("${code}: Custom $Kind '$($item.Name)' conflicts with core SOP $Kind.")
                $ex.Data['AiSopCode'] = $code
                throw $ex
            }
            $keyCmp = if ([System.OperatingSystem]::IsWindows()) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
            if ($item.PSIsContainer -or ($item -is [System.IO.DirectoryInfo])) {
                $prefix = "$($item.Name)/"
                $toRemove = @($fileMap.Keys | Where-Object {
                    $_.StartsWith($prefix, $keyCmp) -or $_.Equals($item.Name, $keyCmp)
                })
                foreach ($k in $toRemove) { [void]$fileMap.Remove($k) }
                foreach ($f in (Get-ChildItem -LiteralPath $item.FullName -Recurse -File)) {
                    $subRel = $f.FullName.Substring($item.FullName.Length).TrimStart('\','/') -replace '\\','/'
                    $fileMap["$($item.Name)/$subRel"] = $f.FullName
                }
            } else {
                $prefix = "$($item.Name)/"
                $toRemove = @($fileMap.Keys | Where-Object {
                    $_.StartsWith($prefix, $keyCmp) -or $_.Equals($item.Name, $keyCmp)
                })
                foreach ($k in $toRemove) { [void]$fileMap.Remove($k) }
                $fileMap[$item.Name] = $item.FullName
            }
        }
    }
    return (Get-AiSopFileMapSha256 -FileMap $fileMap)
}

function Get-AiSopDirectoryProjectionDrifts {
    param(
        [Parameter(Mandatory)][string]$WorkspaceRoot,
        [Parameter(Mandatory)][string]$SopRoot
    )
    $drifts = [System.Collections.Generic.List[string]]::new()
    $stackRoot = Join-Path $WorkspaceRoot ".ai-stack"
    $wsDomainRoot = Join-Path $WorkspaceRoot ".ai-workspace"
    foreach ($kind in @("skills", "agents")) {
        $coreDir = Join-Path $SopRoot $kind
        if (-not (Test-Path -LiteralPath $coreDir -PathType Container)) { continue }
        $stackDir = Join-Path $stackRoot $kind
        $projDir = Join-Path $wsDomainRoot $kind
        try {
            $expectedHash = Get-AiSopExpectedOverlayTreeSha256 `
                -CoreSourcePath $coreDir `
                -StackSourcePath $stackDir `
                -WorkspaceSourcePath $projDir `
                -Kind $kind
        } catch {
            $drifts.Add($_.Exception.Message)
            continue
        }
        $targets = @(
            [pscustomobject]@{ Label = ".claude/$kind"; Path = (Join-Path $WorkspaceRoot ".claude/$kind") }
        )
        if ($kind -eq "skills") {
            $targets += [pscustomobject]@{ Label = ".agents/skills"; Path = (Join-Path $WorkspaceRoot ".agents/skills") }
        }
        foreach ($t in $targets) {
            if (-not (Test-Path -LiteralPath $t.Path -PathType Container)) {
                $drifts.Add("SKILL_PROJECTION_STALE: $($t.Label) is missing; refresh 3-layer projections via './ai-sop.ps1 Update' or './ai-sop.ps1 Install'.")
                continue
            }
            $actualHash = Get-AiSopTreeSha256 -Path $t.Path
            if ($actualHash -cne $expectedHash) {
                $drifts.Add("SKILL_PROJECTION_STALE: $($t.Label) differs from merged 3-layer (.ai-sop -> .ai-stack -> .ai-workspace) $kind; refresh projections via './ai-sop.ps1 Update' or './ai-sop.ps1 SyncStack'.")
            }
        }
    }
    return $drifts.ToArray()
}

function Copy-AiSopDirectoryProjection {
    # Copy a source directory to a target, clearing the target first, preserving
    # LF for text files (UTF-8 no BOM) and raw bytes for binary files. Returns the target tree SHA-256.
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$TargetPath
    )
    if (Test-Path -LiteralPath $TargetPath) { Remove-Item -Recurse -Force -LiteralPath $TargetPath }
    New-Item -ItemType Directory -Path $TargetPath -Force | Out-Null
    Get-ChildItem -LiteralPath $SourcePath -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($SourcePath.Length)
        $dest = Join-Path $TargetPath $rel
        $destDir = Split-Path -Parent $dest
        if (-not (Test-Path -LiteralPath $destDir)) { New-Item -ItemType Directory -Path $destDir -Force | Out-Null }
        [System.IO.File]::WriteAllBytes($dest, (Get-AiSopNormalizedFileBytes -FilePath $_.FullName))
    }
    return (Get-AiSopTreeSha256 -Path $TargetPath)
}

function Overlay-AiSopDirectoryProjection {
    # Overlay custom directory items (e.g. project-specific skills/agents from .ai-workspace)
    # onto an existing projection target without clearing it. Rejects any custom item that
    # collides with a core SOP item to protect governance boundaries.
    param(
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$TargetPath,
        [Parameter(Mandatory)][string]$CoreSourcePath,
        [string]$Kind = "skills"
    )
    if (-not (Test-Path -LiteralPath $SourcePath -PathType Container)) { return @() }
    $overlaid = @()

    $coreNames = @{}
    if (Test-Path -LiteralPath $CoreSourcePath -PathType Container) {
        Get-ChildItem -LiteralPath $CoreSourcePath | ForEach-Object {
            $coreNames[$_.Name.ToLowerInvariant()] = $_.Name
        }
    }

    $projectItems = Get-ChildItem -LiteralPath $SourcePath
    foreach ($item in $projectItems) {
        $itemNameLower = $item.Name.ToLowerInvariant()
        # Skip non-directory repository helper files (e.g. README.md, .gitkeep) so
        # top-level directory docs in L2/L3 do not collide with core L1 docs.
        if (-not ($item.PSIsContainer -or ($item -is [System.IO.DirectoryInfo])) -and $itemNameLower -in @("readme.md", ".gitkeep")) {
            continue
        }
        if ($coreNames.ContainsKey($itemNameLower)) {
            $code = "AI_SOP_SKILL_CONFLICT"
            $ex = [InvalidOperationException]::new("${code}: Custom $Kind '$($item.Name)' conflicts with core SOP $Kind.")
            $ex.Data['AiSopCode'] = $code
            throw $ex
        }

        if ($item.PSIsContainer -or ($item -is [System.IO.DirectoryInfo])) {
            $destSubDir = Join-Path $TargetPath $item.Name
            # Clear existing target subdirectory before copying so L3 overrides of L2
            # never leave orphan files from L2 behind.
            if (Test-Path -LiteralPath $destSubDir) {
                Remove-Item -LiteralPath $destSubDir -Recurse -Force
            }
            New-Item -ItemType Directory -Path $destSubDir -Force | Out-Null
            Get-ChildItem -LiteralPath $item.FullName -Recurse -File | ForEach-Object {
                $rel = $_.FullName.Substring($item.FullName.Length)
                $destFile = Join-Path $destSubDir $rel
                $destFileDir = Split-Path -Parent $destFile
                if (-not (Test-Path -LiteralPath $destFileDir)) {
                    New-Item -ItemType Directory -Path $destFileDir -Force | Out-Null
                }
                [System.IO.File]::WriteAllBytes($destFile, (Get-AiSopNormalizedFileBytes -FilePath $_.FullName))
            }
            $overlaid += "$Kind/$($item.Name)"
        } else {
            $destFile = Join-Path $TargetPath $item.Name
            if (Test-Path -LiteralPath $destFile) {
                Remove-Item -LiteralPath $destFile -Recurse -Force
            }
            [System.IO.File]::WriteAllBytes($destFile, (Get-AiSopNormalizedFileBytes -FilePath $item.FullName))
            $overlaid += "$Kind/$($item.Name)"
        }
    }
    return $overlaid
}

function Invoke-AiSopGenerateProjections {
    # DC-019: generate all projections from the .ai-sop source.
    #   - manifest single-file projections (root md + hooks) rendered with LF.
    #   - skills/agents directory projections: .ai-sop/skills -> .claude/skills
    #     and .agents/skills; .ai-sop/agents -> .claude/agents.
    #   - project overlay: .ai-stack and .ai-workspace skills/agents safely
    #     overlaid on top of base projections (rejecting L1 name collisions).
    # Single-file managed projections are canonical read-only copies and are
    # restored verbatim on Install/Update (except json-hooks-merge targets like
    # .claude/settings.json, which preserve non-SOP user settings). Drift on
    # managed targets is detected non-destructively by Action=Verify.
    param(
        [Parameter(Mandatory)][string]$WorkspaceRoot,
        [Parameter(Mandatory)][object]$Manifest,
        [Parameter(Mandatory)][string]$SopRoot
    )
    $changed = @()
    $enc = [System.Text.UTF8Encoding]::new($false)

    # Single-file projections from manifest.
    foreach ($p in $Manifest.projections) {
        $src = Join-Path $SopRoot $p.source
        $tgt = Join-Path $WorkspaceRoot $p.target
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) {
            throw "AI_SOP_PROJECTION_SOURCE_MISSING"
        }
        $tgtDir = Split-Path -Parent $tgt
        if (-not (Test-Path -LiteralPath $tgtDir)) { New-Item -ItemType Directory -Path $tgtDir -Force | Out-Null }
        if ((Get-AiSopProjectionVerifyMode -Projection $p) -eq "json-hooks-merge") {
            Merge-AiSopClaudeSettingsHooks -TemplatePath $src -TargetPath $tgt
        } else {
            $bytes = Get-AiSopProjectionBytes -SourcePath $src
            [System.IO.File]::WriteAllBytes($tgt, $bytes)
        }
        $changed += $p.target
    }

    # Directory projections (skills/agents). .claude/ is the Claude Code adapter
    # shell (skills/agents projections); .agents/skills is the cross-tool layer.
    $claudeRoot = Join-Path $WorkspaceRoot ".claude"
    $agentsRoot = Join-Path $WorkspaceRoot ".agents"
    if (-not (Test-Path -LiteralPath $claudeRoot)) { New-Item -ItemType Directory -Path $claudeRoot -Force | Out-Null }
    if (-not (Test-Path -LiteralPath $agentsRoot)) { New-Item -ItemType Directory -Path $agentsRoot -Force | Out-Null }

    foreach ($kind in @("skills", "agents")) {
        $srcDir = Join-Path $SopRoot $kind
        if (Test-Path -LiteralPath $srcDir) {
            Copy-AiSopDirectoryProjection -SourcePath $srcDir -TargetPath (Join-Path $claudeRoot $kind) | Out-Null
            $changed += ".claude/$kind"
            if ($kind -eq "skills") {
                Copy-AiSopDirectoryProjection -SourcePath $srcDir -TargetPath (Join-Path $agentsRoot "skills") | Out-Null
                $changed += ".agents/skills"
            }
        }
    }

    # 3-layer directory projections:
    #   L1 (.ai-sop) -> L2 (.ai-stack) -> L3 (.ai-workspace)
    # L2/L3 collisions with L1 throw AI_SOP_SKILL_CONFLICT.
    # L3 may override L2 (Overlay-AiSopDirectoryProjection clears target subdir first).
    $stackRoot = Join-Path $WorkspaceRoot ".ai-stack"
    foreach ($kind in @("skills", "agents")) {
        $stackDir = Join-Path $stackRoot $kind
        if (Test-Path -LiteralPath $stackDir -PathType Container) {
            $coreDir = Join-Path $SopRoot $kind
            $overlaidStack = Overlay-AiSopDirectoryProjection -SourcePath $stackDir `
                -TargetPath (Join-Path $claudeRoot $kind) -CoreSourcePath $coreDir -Kind $kind
            if ($kind -eq "skills") {
                $null = Overlay-AiSopDirectoryProjection -SourcePath $stackDir `
                    -TargetPath (Join-Path $agentsRoot "skills") -CoreSourcePath $coreDir -Kind $kind
            }
            foreach ($o in $overlaidStack) {
                $changed += "$o (stack-overlay)"
            }
        }
    }

    # Project-level overlay from .ai-workspace (project-specific skills/agents)
    $workspaceDomainRoot = Join-Path $WorkspaceRoot ".ai-workspace"
    foreach ($kind in @("skills", "agents")) {
        $projDir = Join-Path $workspaceDomainRoot $kind
        if (Test-Path -LiteralPath $projDir -PathType Container) {
            $coreDir = Join-Path $SopRoot $kind
            $overlaidClaude = Overlay-AiSopDirectoryProjection -SourcePath $projDir `
                -TargetPath (Join-Path $claudeRoot $kind) -CoreSourcePath $coreDir -Kind $kind
            if ($kind -eq "skills") {
                $null = Overlay-AiSopDirectoryProjection -SourcePath $projDir `
                    -TargetPath (Join-Path $agentsRoot "skills") -CoreSourcePath $coreDir -Kind $kind
            }
            foreach ($o in $overlaidClaude) {
                $changed += "$o (overlay)"
            }
        }
    }

    return $changed
}

function Invoke-AiSopSvnInstall {
    # DC-012: install .claude as a detached clean Git checkout via same-volume
    # staging + rename. No svn:externals, no vendoring the full SOP into SVN.
    # DC-017: persist a transaction journal; DC-018: recoverable on strong-kill.
    param(
        [Parameter(Mandatory)][string]$WorkspaceRoot,
        [Parameter(Mandatory)][object]$Lock,
        [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_-]*$')][string]$TransactionId,
        [ValidateRange(1,3600)][int]$GitTimeoutSeconds=300
    )
    $ErrorActionPreference = "Stop"
    $WorkspaceRoot=Resolve-PhysicalPathIdentity $WorkspaceRoot
    $stagingRoot = Join-Path $WorkspaceRoot ".ai-sop-staging"
    $txDir = Join-Path $stagingRoot ("transactions/" + $TransactionId)
    $stagingCheckout = Join-Path $stagingRoot ("staging-" + $TransactionId)
    $backupDir = Join-Path $stagingRoot ("backup-" + $TransactionId)
    $claudeTarget = Join-Path $WorkspaceRoot ".ai-sop"
    $journalPath = Join-Path $txDir "journal.json"
    $markerPath = Join-Path $txDir "commit.marker"

    New-Item -ItemType Directory -Path $txDir -Force | Out-Null
    # Ensure the staging root exists so same-volume backup/checkout moves succeed.
    New-Item -ItemType Directory -Path $stagingRoot -Force | Out-Null
    # Preserve unresolved journals. A retry must not erase recovery evidence.
    if (Test-Path -LiteralPath (Join-Path $stagingRoot "transactions")) {
        Get-ChildItem -LiteralPath (Join-Path $stagingRoot "transactions") -Directory -ErrorAction SilentlyContinue | ForEach-Object {
            $jp = Join-Path $_.FullName "journal.json"
            $mp = Join-Path $_.FullName "commit.marker"
            if ((Test-Path -LiteralPath $jp) -and -not (Test-Path -LiteralPath $mp)) {
                throw "AI_SOP_TX_PREPARED_NO_MARKER: inspect $jp before retrying installation"
            }
        }
    }

    # Only clean unused paths after checking journals, including this transaction.
    foreach ($cleanupPath in @($stagingCheckout,$backupDir)) {
        if (Test-Path -LiteralPath $cleanupPath) {
            $physicalCleanup = Resolve-PhysicalPathIdentity $cleanupPath
            $physicalStaging = (Resolve-PhysicalPathIdentity $stagingRoot).TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
            $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
            if (-not $physicalCleanup.StartsWith($physicalStaging,$comparison)) { throw 'AI_SOP_UNSAFE_STAGING_PATH' }
            Remove-Item -Recurse -Force -LiteralPath $cleanupPath
        }
    }

    # 1. Clone the SOP repo to a same-volume staging directory (detached).
    #    Skip clone if .ai-sop already exists at the locked commit (re-install = re-projection only).
    $existingHead = $null
    if (Test-Path -LiteralPath (Join-Path $claudeTarget '.git')) { $existingHead=Get-AiSopGitHead $claudeTarget }
    if ($existingHead -eq $Lock.commit) {
        # Already at locked commit — skip clone/backup/move entirely.
        # Write a COMMITTED journal (no staging needed) and return.
        $journal = [ordered]@{
            schemaVersion = "1.0"
            transactionId = $TransactionId
            mode = "Svn"
            action = "Install"
            workspaceRoot = $WorkspaceRoot
            sourceUrl = $Lock.sourceUrl
            sourceCommit = $Lock.commit
            phase = "COMMITTED"
            createdAt = [DateTimeOffset]::UtcNow.ToString("o")
            committedAt = [DateTimeOffset]::UtcNow.ToString("o")
            finalStateSha256 = ""
            items = @(@{
                kind = "svn-directory"
                targetPath = ".ai-sop"
                beforeSha256 = $existingHead
                afterSha256 = $Lock.commit
                backupPath = ""
                applied = $true
            })
        }
        $journal | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $journalPath -NoNewline
        # Write commit marker so Verify sees COMMITTED + marker.
        $markerPath = Join-Path (Split-Path -Parent $JournalPath) "commit.marker"
        Set-Content -LiteralPath $markerPath -Value $Lock.commit -NoNewline
        return $journalPath
    } else {
        Invoke-AiSopInstallGit -Arguments @('clone','--quiet',$Lock.sourceUrl,$stagingCheckout) -Operation clone -TimeoutSeconds $GitTimeoutSeconds | Out-Null
        Invoke-AiSopInstallGit -Arguments @('-C',$stagingCheckout,'checkout','--quiet',$Lock.commit) -Operation checkout -TimeoutSeconds $GitTimeoutSeconds | Out-Null
        $stagedHead = Get-AiSopGitHead $stagingCheckout
        if ([string]$stagedHead -cne $Lock.commit) { throw "AI_SOP_STAGED_HEAD_DRIFT" }
    }

    # 2. Prepare the journal (PREPARED) before any destructive replace.
    # beforeSha256 captures the existing .ai-sop HEAD commit if it is a git
    # checkout (empty when .ai-sop is absent or not a git repo).
    # backupPath is empty when no prior .ai-sop directory exists (fresh install, per schema).
    $hadExistingTarget = Test-Path -LiteralPath $claudeTarget
    $beforeSha = ""
    if (Test-Path -LiteralPath (Join-Path $claudeTarget ".git")) {
        $beforeSha = Get-AiSopGitHead $claudeTarget
    }
    $journal = [ordered]@{
        schemaVersion = "1.0"
        transactionId = $TransactionId
        mode = "Svn"
        action = "Install"
        workspaceRoot = $WorkspaceRoot
        sourceUrl = $Lock.sourceUrl
        sourceCommit = $Lock.commit
        phase = "PREPARED"
        createdAt = [DateTimeOffset]::UtcNow.ToString("o")
        committedAt = ""
        finalStateSha256 = ""
        items = @(@{
            kind = "svn-directory"
            targetPath = ".ai-sop"
            beforeSha256 = $beforeSha
            afterSha256 = $Lock.commit
            backupPath = $(if ($hadExistingTarget) { "backup" } else { "" })
            applied = $false
        })
    }
    $journal | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $journalPath -NoNewline

    # 3. Backup existing .claude (same volume, so rename is atomic).
    if (Test-Path -LiteralPath $claudeTarget) {
        # Clear read-only bits git may have set on pack/object files so the
        # directory move succeeds on Windows.
        Get-ChildItem -LiteralPath $claudeTarget -Recurse -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReadOnly } |
            ForEach-Object { $_.Attributes = $_.Attributes -bxor [System.IO.FileAttributes]::ReadOnly }
        Move-Item -LiteralPath $claudeTarget -Destination $backupDir -Force
    }
    # 4. Promote the staged checkout into place (atomic same-volume rename).
    Get-ChildItem -LiteralPath $stagingCheckout -Recurse -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReadOnly } |
        ForEach-Object { $_.Attributes = $_.Attributes -bxor [System.IO.FileAttributes]::ReadOnly }
    Move-Item -LiteralPath $stagingCheckout -Destination $claudeTarget -Force

    # 5. Mark item applied and persist updated journal.
    $journal.items[0].applied = $true
    $journal | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $journalPath -NoNewline

    return $journalPath
}

function Complete-AiSopSvnTransaction {
    # DC-017: after final local Verify succeeds, mark the transaction COMMITTED
    # and write the commit marker. Backups are kept until this point.
    param(
        [Parameter(Mandatory)][string]$JournalPath,
        [Parameter(Mandatory)][string]$FinalStateSha256
    )
    $txDir = Split-Path -Parent $JournalPath
    $markerPath = Join-Path $txDir "commit.marker"
    $journal = Get-Content -Raw -LiteralPath $JournalPath | ConvertFrom-Json
    $journal.phase = "COMMITTED"
    $journal.committedAt = [DateTimeOffset]::UtcNow.ToString("o")
    $journal.finalStateSha256 = $FinalStateSha256
    $journal | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $JournalPath -NoNewline
    Set-Content -LiteralPath $markerPath -Value $FinalStateSha256 -NoNewline
}

function Invoke-AiSopSvnRollback {
    # DC-018: rollback a PREPARED svn-directory transaction by restoring backup,
    # or removing the newly promoted .ai-sop on a fresh install (empty backupPath & beforeSha256).
    param(
        [Parameter(Mandatory)][string]$WorkspaceRoot,
        [Parameter(Mandatory)][string]$TransactionId
    )
    $stagingRoot = Join-Path $WorkspaceRoot ".ai-sop-staging"
    $backupDir = Join-Path $stagingRoot ("backup-" + $TransactionId)
    $claudeTarget = Join-Path $WorkspaceRoot ".ai-sop"
    if (Test-Path -LiteralPath $backupDir) {
        if (Test-Path -LiteralPath $claudeTarget) {
            Get-ChildItem -LiteralPath $claudeTarget -Recurse -Force -ErrorAction SilentlyContinue |
                Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReadOnly } |
                ForEach-Object { $_.Attributes = $_.Attributes -bxor [System.IO.FileAttributes]::ReadOnly }
            Remove-Item -Recurse -Force -LiteralPath $claudeTarget
        }
        Move-Item -LiteralPath $backupDir -Destination $claudeTarget -Force
        return $true
    }
    # Fresh SVN install (no prior .ai-sop): journal records backupPath="" and beforeSha256="".
    $txJournalPath = Join-Path (Join-Path (Join-Path $stagingRoot "transactions") $TransactionId) "journal.json"
    if (-not (Test-Path -LiteralPath $txJournalPath -PathType Leaf)) { return $false }
    try {
        $j = Get-Content -Raw -LiteralPath $txJournalPath | ConvertFrom-Json
        if (
            [string]$j.phase -ceq "PREPARED" -and
            @($j.items).Count -gt 0 -and
            [string]$j.items[0].kind -ceq "svn-directory" -and
            [string]::IsNullOrWhiteSpace([string]$j.items[0].backupPath) -and
            [string]::IsNullOrWhiteSpace([string]$j.items[0].beforeSha256)
        ) {
            if (Test-Path -LiteralPath $claudeTarget) {
                Get-ChildItem -LiteralPath $claudeTarget -Recurse -Force -ErrorAction SilentlyContinue |
                    Where-Object { $_.Attributes -band [System.IO.FileAttributes]::ReadOnly } |
                    ForEach-Object { $_.Attributes = $_.Attributes -bxor [System.IO.FileAttributes]::ReadOnly }
                Remove-Item -Recurse -Force -LiteralPath $claudeTarget
            }
            return $true
        }
    } catch {}
    return $false
}
