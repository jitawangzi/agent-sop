#requires -Version 7.0
# External SOP bootstrap entry (distribution/bootstrap/install-ai-sop.ps1).
# Fixed CLI per DC-014. Dispatches to the installer core library. This file
# performs no authorization and writes no secrets; it only parses parameters
# and routes to Verify (read-only) or Install (transactional).
#
# Usage:
#   pwsh -NoProfile -File ./.ai-sop/distribution/bootstrap/install-ai-sop.ps1 `
#     -Mode Auto -Action Verify -WorkspaceRoot . -OutputFormat Json

[CmdletBinding()]
param(
    [ValidateSet("Auto", "Git", "Svn")]
    [string]$Mode = "Auto",

    [ValidateSet("Install", "Verify")]
    [string]$Action = "Verify",

    [string]$WorkspaceRoot = ".",

    [string]$SourceUrl = "",

    [ValidateSet("Text", "Json")]
    [string]$OutputFormat = "Text",

    [ValidateRange(1,3600)]
    [int]$GitTimeoutSeconds = 300
)

$ErrorActionPreference = "Stop"
$WorkspaceRoot = [System.IO.Path]::GetFullPath($WorkspaceRoot)
$SopRoot = Join-Path $WorkspaceRoot ".ai-sop"
$CorePath = Join-Path $SopRoot "distribution\install-ai-sop-core.ps1"

if (-not (Test-Path -LiteralPath $CorePath)) {
    $r = [ordered]@{
        schemaVersion="1.0"; action=$Action; mode=$Mode; sourceUrl=$SourceUrl; commit=""
        result="CORE_MISSING"; changedProjections=@(); errorCode="AI_SOP_CORE_MISSING"
        errorMessage=$CorePath
    }
    if ($OutputFormat -eq "Json") { $r | ConvertTo-Json -Compress } else { Write-Host "result=CORE_MISSING" }
    exit 1
}

. $CorePath

try {
$WorkspaceRoot = Resolve-PhysicalPathIdentity $WorkspaceRoot
$resolvedMode = Resolve-AiSopMode -Mode $Mode -WorkspaceRoot $WorkspaceRoot

if ($Action -eq "Verify") {
    $result = Invoke-AiSopVerify -WorkspaceRoot $WorkspaceRoot -Mode $resolvedMode `
        -SourceUrl $SourceUrl -OutputFormat $OutputFormat
    Write-AiSopInstallResult -Result $result -OutputFormat $OutputFormat
    if ($result.result -eq "VERIFIED") { exit 0 } else { exit 1 }
}

# 只读 Verify 保留未决现场并报告失败；恢复仅在显式安装时执行。
Restore-AiSopInstallTransactions -WorkspaceRoot $WorkspaceRoot -ClaudeRoot $SopRoot

# Install path: if lock is missing, auto-bootstrap it from .ai-sop submodule HEAD
$lockPath = Join-Path $WorkspaceRoot "tools\ai-sop\ai-sop.lock.json"
if (-not (Test-Path -LiteralPath $lockPath)) {
    $headCommit = ""
    if (Test-Path -LiteralPath (Join-Path $SopRoot ".git")) {
        $headCommit = Get-AiSopGitHead $SopRoot
    }
    if ([string]::IsNullOrWhiteSpace($headCommit) -or $headCommit.Trim().Length -ne 40) {
        $result = New-AiSopInstallResult -Action "Install" -Mode $resolvedMode -SourceUrl $SourceUrl `
            -Commit "" -Result "LOCK_MISSING" -ErrorCode "AI_SOP_LOCK_MISSING"
        Write-AiSopInstallResult -Result $result -OutputFormat $OutputFormat
        exit 1
    }
    $headCommit = $headCommit.Trim()
    $manifestFile = Join-Path $SopRoot "distribution\project-manifest.json"
    $resolvedSourceUrl = $SourceUrl
    if ([string]::IsNullOrWhiteSpace($resolvedSourceUrl)) {
        $detectedOrigin = ((& git -C $SopRoot remote get-url origin 2>$null) | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($detectedOrigin)) {
            $resolvedSourceUrl = $detectedOrigin
        }
    }
    if ([string]::IsNullOrWhiteSpace($resolvedSourceUrl) -and (Test-Path -LiteralPath $manifestFile -PathType Leaf)) {
        try {
            $manifestMeta = Get-Content -Raw -LiteralPath $manifestFile | ConvertFrom-Json
            if ($manifestMeta.PSObject.Properties['sourceUrl'] -and -not [string]::IsNullOrWhiteSpace([string]$manifestMeta.sourceUrl)) {
                $resolvedSourceUrl = ([string]$manifestMeta.sourceUrl).Trim()
                if ($OutputFormat -ne "Json") {
                    [Console]::Error.WriteLine("[WARN] .ai-sop has no 'origin' remote and -SourceUrl was omitted; falling back to project-manifest.json sourceUrl '$resolvedSourceUrl'.")
                }
            }
        } catch {}
    }
    if ([string]::IsNullOrWhiteSpace($resolvedSourceUrl)) {
        $result = New-AiSopInstallResult -Action "Install" -Mode $resolvedMode -SourceUrl "" `
            -Commit $headCommit -Result "SOURCE_URL_REQUIRED" -ErrorCode "AI_SOP_SOURCE_URL_REQUIRED" `
            -ErrorMessage "Unable to detect .ai-sop origin remote; pass -SourceUrl explicitly when bootstrapping ai-sop.lock.json."
        Write-AiSopInstallResult -Result $result -OutputFormat $OutputFormat
        exit 1
    }

    $getLfLockSha = {
        param([string]$p)
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return "" }
        $normBytes = Get-AiSopNormalizedFileBytes -FilePath $p
        return ([Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($normBytes))).ToLowerInvariant()
    }
    $manifestSha = & $getLfLockSha $manifestFile
    $coreFile = Join-Path $SopRoot "distribution\install-ai-sop-core.ps1"
    $coreSha = & $getLfLockSha $coreFile
    $bootstrapFile = Join-Path $SopRoot "distribution\bootstrap\install-ai-sop.ps1"
    $bootstrapSha = & $getLfLockSha $bootstrapFile
    $certFile = Join-Path $SopRoot "distribution\harness-certification.json"
    $certSha = & $getLfLockSha $certFile

    $lockDir = Split-Path -Parent $lockPath
    if (-not (Test-Path -LiteralPath $lockDir)) {
        New-Item -ItemType Directory -Path $lockDir -Force | Out-Null
    }
    $initialLock = [ordered]@{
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
    $initialLock | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $lockPath -Encoding utf8
}
$lock = Read-AiSopLock -WorkspaceRoot $WorkspaceRoot

# Git Install: regular submodule update/checkout, never swap .ai-sop (DC-016).
$previousGitHead = ""
$gitSwitched = $false
if ($resolvedMode -eq "Git") {
    $sopRoot = Join-Path $WorkspaceRoot ".ai-sop"
    if (Test-Path -LiteralPath (Join-Path $sopRoot ".git")) {
        $currentHead = try { Get-AiSopGitHead -Path $sopRoot } catch { "" }
        if ($currentHead -cne $lock.commit) {
            $previousGitHead = $currentHead
            Invoke-AiSopInstallGit -Arguments @('-C',$sopRoot,'fetch','--quiet','origin') -Operation fetch -TimeoutSeconds $GitTimeoutSeconds | Out-Null
            Invoke-AiSopInstallGit -Arguments @('-C',$sopRoot,'checkout',$lock.commit) -Operation checkout -TimeoutSeconds $GitTimeoutSeconds | Out-Null
            $gitSwitched = $true
        }
    }
} else {
    # SVN Install: independent clone + same-volume rename (DC-012).
    $txId = "svn-" + [guid]::NewGuid().ToString("N").Substring(0, 12)
    try {
        $journalPath = Invoke-AiSopSvnInstall -WorkspaceRoot $WorkspaceRoot `
            -Lock $lock -TransactionId $txId -GitTimeoutSeconds $GitTimeoutSeconds
    } catch {
        # On clone/checkout failure, attempt rollback before reporting.
        [void](Invoke-AiSopSvnRollback -WorkspaceRoot $WorkspaceRoot -TransactionId $txId)
        $result = New-AiSopInstallResult -Action "Install" -Mode $resolvedMode `
            -SourceUrl $lock.sourceUrl -Commit $lock.commit `
            -Result "INSTALL_FAILED" -ErrorCode $(if ($_.Exception.Data['AiSopCode']) { [string]$_.Exception.Data['AiSopCode'] } else { $_.Exception.Message }) -ErrorMessage "$($_.Exception.Message)"
        Write-AiSopInstallResult -Result $result -OutputFormat $OutputFormat
        exit 1
    }
}

$rollbackPendingInstall = {
    if ($resolvedMode -eq "Svn" -and -not [string]::IsNullOrWhiteSpace($txId) -and -not [string]::IsNullOrWhiteSpace($journalPath)) {
        $txDirLocal = Split-Path -Parent $journalPath
        $markerLocal = Join-Path $txDirLocal "commit.marker"
        if (-not (Test-Path -LiteralPath $markerLocal -PathType Leaf)) {
            $rolledBack = $false
            try { $rolledBack = [bool](Invoke-AiSopSvnRollback -WorkspaceRoot $WorkspaceRoot -TransactionId $txId) } catch { $rolledBack = $false }
            if ($rolledBack -and (Test-Path -LiteralPath $txDirLocal -PathType Container)) {
                Remove-Item -LiteralPath $txDirLocal -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    } elseif ($resolvedMode -eq "Git" -and $gitSwitched -and -not [string]::IsNullOrWhiteSpace($previousGitHead)) {
        try {
            & git -C $sopRoot checkout --quiet $previousGitHead 2>$null | Out-Null
            $gitSwitched = $false
        } catch {}
    }
}

# Reload install-ai-sop-core.ps1 from the newly checked-out/swapped .ai-sop so projection generation
# and Verify run the target version's core logic (after verifying core.blobSha256 fail-closed).
if (-not (Test-Path -LiteralPath $CorePath -PathType Leaf)) {
    & $rollbackPendingInstall
    $result = New-AiSopInstallResult -Action "Install" -Mode $resolvedMode `
        -SourceUrl $lock.sourceUrl -Commit $lock.commit `
        -Result "CORE_MISSING" -ErrorCode "AI_SOP_CORE_MISSING" -ErrorMessage $CorePath
    Write-AiSopInstallResult -Result $result -OutputFormat $OutputFormat
    exit 1
}
$expectedCoreSha = if ($null -ne $lock.core -and -not [string]::IsNullOrWhiteSpace([string]$lock.core.blobSha256)) { ([string]$lock.core.blobSha256).ToLowerInvariant() } else { "" }
if ($expectedCoreSha -match '^[0-9a-f]{64}$') {
    $rawCoreSha = (Get-AiSopSha256 -Path $CorePath).ToLowerInvariant()
    $lfCoreBytes = Get-AiSopNormalizedFileBytes -FilePath $CorePath
    $lfCoreSha = ([Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($lfCoreBytes))).ToLowerInvariant()
    if ($rawCoreSha -cne $expectedCoreSha -and $lfCoreSha -cne $expectedCoreSha) {
        & $rollbackPendingInstall
        $result = New-AiSopInstallResult -Action "Install" -Mode $resolvedMode `
            -SourceUrl $lock.sourceUrl -Commit $lock.commit `
            -Result "LOCK_HASH_MISMATCH" -ErrorCode "AI_SOP_CORE_HASH_MISMATCH" `
            -ErrorMessage "Checked-out install-ai-sop-core.ps1 hash mismatch: actual=$lfCoreSha expected=$expectedCoreSha"
        Write-AiSopInstallResult -Result $result -OutputFormat $OutputFormat
        exit 1
    }
}
. $CorePath

# After .ai-sop checkout, restore/align optional locked .ai-stack before generating 3-layer projections.
$stackContractScript = Join-Path $SopRoot "scripts/stack-contract.ps1"
if (Test-Path -LiteralPath $stackContractScript -PathType Leaf) {
    . $stackContractScript
    try {
        $null = Restore-AiSopStackFromLock -WorkspaceRoot $WorkspaceRoot
    } catch {
        & $rollbackPendingInstall
        $errMsg = $_.Exception.Message
        $errCode = if ($errMsg -match '^([A-Z][A-Z0-9_]+):') { $Matches[1] } else { 'STACK_RESTORE_FAILED' }
        $result = New-AiSopInstallResult -Action "Install" -Mode $resolvedMode `
            -SourceUrl $lock.sourceUrl -Commit $lock.commit `
            -Result $errCode -ErrorCode $errCode -ErrorMessage $errMsg
        Write-AiSopInstallResult -Result $result -OutputFormat $OutputFormat
        exit 1
    }
    $stackManifestCheck = Test-AiSopStackManifest -WorkspaceRoot $WorkspaceRoot
    if ($stackManifestCheck.Present -and -not $stackManifestCheck.Pass) {
        & $rollbackPendingInstall
        $result = New-AiSopInstallResult -Action "Install" -Mode $resolvedMode `
            -SourceUrl $lock.sourceUrl -Commit $lock.commit `
            -Result $stackManifestCheck.ErrorCode -ErrorCode $stackManifestCheck.ErrorCode -ErrorMessage $stackManifestCheck.Detail
        Write-AiSopInstallResult -Result $result -OutputFormat $OutputFormat
        exit 1
    }
}

# After checkout, generate projections (DC-019) then verify (DC-017).
$manifestPath = Join-Path $SopRoot $lock.manifest.path
if (Test-Path -LiteralPath $manifestPath) {
    $manifest = Get-Content -Raw -LiteralPath $manifestPath | ConvertFrom-Json
    try {
        $generated = Invoke-AiSopGenerateProjections -WorkspaceRoot $WorkspaceRoot `
            -Manifest $manifest -SopRoot $SopRoot
    } catch {
        & $rollbackPendingInstall
        $result = New-AiSopInstallResult -Action "Install" -Mode $resolvedMode `
            -SourceUrl $lock.sourceUrl -Commit $lock.commit `
            -Result "PROJECTION_GEN_FAILED" -ErrorCode "$($_.Exception.Message)"
        Write-AiSopInstallResult -Result $result -OutputFormat $OutputFormat
        exit 1
    }
}

# After install, verify projections + commit the transaction (DC-017).
$result = Invoke-AiSopVerify -WorkspaceRoot $WorkspaceRoot -Mode $resolvedMode `
    -SourceUrl $lock.sourceUrl -OutputFormat $OutputFormat `
    -CompletingTransactionId $(if ($resolvedMode -eq 'Svn') { $txId } else { '' })
if ($result.result -eq "VERIFIED" -and $resolvedMode -eq "Svn") {
    $finalSha = (Get-AiSopSha256 -Path (Join-Path $WorkspaceRoot ".ai-sop"))
    Complete-AiSopSvnTransaction -JournalPath $journalPath -FinalStateSha256 $finalSha
} elseif ($result.result -ne "VERIFIED") {
    & $rollbackPendingInstall
}
if ($generated) { $result.changedProjections = @($generated) }
Write-AiSopInstallResult -Result $result -OutputFormat $OutputFormat
if ($result.result -eq "VERIFIED") { exit 0 } else { exit 1 }
} catch {
    $code=if ($_.Exception.Data['AiSopCode']) { [string]$_.Exception.Data['AiSopCode'] } else { 'AI_SOP_INSTALLER_FAILED' }
    $result=New-AiSopInstallResult -Action $Action -Mode $Mode -SourceUrl $SourceUrl -Commit '' `
        -Result $(if ($Action -eq 'Install') { 'INSTALL_FAILED' } else { 'VERIFY_FAILED' }) `
        -ErrorCode $code -ErrorMessage $_.Exception.Message
    Write-AiSopInstallResult -Result $result -OutputFormat $OutputFormat
    exit 1
}
