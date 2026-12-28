#requires -Version 7.0

# Shared L2 stack contract helpers:
#   1. ai-stack.lock.json read / write / validate / restore (.ai-workspace/ai-stack.lock.json preferred under standalone .ai-workspace/.git, else tools/ai-sop/ai-stack.lock.json)
#   2. .ai-stack/stack.json manifest parsing, requiredSopFeatures matrix & entrypoint resolution

$script:AiSopSupportedStackFeatures = @(
    'three-layer-policy-merge',
    'stack-overlay-projections',
    'stack-doctor-hook',
    'stack-init-host-hook',
    'single-hop-stack-rules',
    'stack-lock-v1'
)

function Get-AiSopStackLockPath {
    param(
        [Parameter(Mandatory)][string]$WorkspaceRoot,
        [switch]$ForWrite
    )
    $wsLock = Join-Path $WorkspaceRoot '.ai-workspace/ai-stack.lock.json'
    $legacyLock = Join-Path $WorkspaceRoot 'tools/ai-sop/ai-stack.lock.json'
    if (Test-Path -LiteralPath $wsLock -PathType Leaf) {
        return $wsLock
    }
    if (Test-Path -LiteralPath $legacyLock -PathType Leaf) {
        return $legacyLock
    }
    if (Test-Path -LiteralPath (Join-Path $WorkspaceRoot '.ai-workspace/.git')) {
        return $wsLock
    }
    return $legacyLock
}

function Get-AiSopRelativeLockLabel {
    param(
        [Parameter(Mandatory)][string]$WorkspaceRoot,
        [Parameter(Mandatory)][string]$LockPath
    )
    try {
        return [System.IO.Path]::GetRelativePath($WorkspaceRoot, $LockPath).Replace('\', '/')
    } catch {
        return $LockPath
    }
}

function Read-AiSopStackLock {
    param([Parameter(Mandatory)][string]$WorkspaceRoot)
    $lockPath = Get-AiSopStackLockPath -WorkspaceRoot $WorkspaceRoot
    if (-not (Test-Path -LiteralPath $lockPath -PathType Leaf)) {
        return $null
    }
    $lockLabel = Get-AiSopRelativeLockLabel -WorkspaceRoot $WorkspaceRoot -LockPath $lockPath
    $rawText = ''
    try {
        $rawText = [System.IO.File]::ReadAllText($lockPath)
        $obj = $rawText | ConvertFrom-Json
    } catch {
        return [pscustomobject]@{
            Path       = $lockPath
            Label      = $lockLabel
            Valid      = $false
            ErrorCode  = 'STACK_LOCK_INVALID'
            Error      = "Failed to parse ${lockLabel}: $($_.Exception.Message)"
            SourceUrl  = ''
            Commit     = ''
        }
    }
    $schemaPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'schemas/ai-stack-lock.schema.json'
    if (Test-Path -LiteralPath $schemaPath -PathType Leaf) {
        $schemaErr = $null
        if (-not ($rawText | Test-Json -SchemaFile $schemaPath -ErrorAction SilentlyContinue -ErrorVariable schemaErr)) {
            $msg = if ($schemaErr) { ($schemaErr | Out-String).Trim() } else { 'schema mismatch' }
            return [pscustomobject]@{
                Path       = $lockPath
                Label      = $lockLabel
                Valid      = $false
                ErrorCode  = 'STACK_LOCK_INVALID'
                Error      = "$lockLabel violates ai-stack-lock.schema.json: $msg"
                SourceUrl  = if ($obj.PSObject.Properties['sourceUrl']) { [string]$obj.sourceUrl } else { '' }
                Commit     = if ($obj.PSObject.Properties['commit']) { [string]$obj.commit } else { '' }
            }
        }
    }
    $url = if ($obj.PSObject.Properties['sourceUrl']) { [string]$obj.sourceUrl } else { '' }
    $commit = if ($obj.PSObject.Properties['commit']) { [string]$obj.commit } else { '' }
    if ([string]::IsNullOrWhiteSpace($url) -or $commit -notmatch '^[0-9a-f]{40}$') {
        return [pscustomobject]@{
            Path       = $lockPath
            Label      = $lockLabel
            Valid      = $false
            ErrorCode  = 'STACK_LOCK_INVALID'
            Error      = "$lockLabel must declare non-empty 'sourceUrl' and 40-char lowercase hex 'commit'."
            SourceUrl  = $url
            Commit     = $commit
        }
    }
    return [pscustomobject]@{
        Path      = $lockPath
        Label     = $lockLabel
        Valid     = $true
        ErrorCode = ''
        Error     = ''
        SourceUrl = $url.Trim()
        Commit    = $commit.Trim()
    }
}

function Test-AiSopIsLocalStackSourceUrl {
    param([string]$SourceUrl)
    if ([string]::IsNullOrWhiteSpace($SourceUrl)) { return $false }
    $u = $SourceUrl.Trim()
    if ($u -match '^(?i:https?|ssh|git)://') { return $false }
    if ($u -match '^[A-Za-z0-9._-]+@[A-Za-z0-9._-]+:') { return $false }
    if ($u -match '^(?i:file)://') { return $true }
    if ($u -match '^[A-Za-z]:[\\/]' -or $u.StartsWith('\\') -or $u.StartsWith('/') -or $u.StartsWith('./') -or $u.StartsWith('../') -or $u.StartsWith('.\') -or $u.StartsWith('..\')) { return $true }
    return $false
}

function Write-AiSopStackLock {
    param(
        [Parameter(Mandatory)][string]$WorkspaceRoot,
        [string]$FallbackSourceUrl = ''
    )
    $stackDir = Join-Path $WorkspaceRoot '.ai-stack'
    if (-not (Test-Path -LiteralPath (Join-Path $stackDir '.git'))) {
        return $null
    }
    $head = ((& git -C $stackDir rev-parse HEAD 2>$null) | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $head -notmatch '^[0-9a-f]{40}$') {
        return $null
    }
    $originUrl = ((& git -C $stackDir remote get-url origin 2>$null) | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($originUrl)) {
        $originUrl = $FallbackSourceUrl.Trim()
    }
    if ([string]::IsNullOrWhiteSpace($originUrl)) {
        return $null
    }
    $lockPath = Get-AiSopStackLockPath -WorkspaceRoot $WorkspaceRoot -ForWrite
    $lockLabel = Get-AiSopRelativeLockLabel -WorkspaceRoot $WorkspaceRoot -LockPath $lockPath
    if (Test-AiSopIsLocalStackSourceUrl -SourceUrl $originUrl) {
        [Console]::Error.WriteLine("[WARN] STACK_LOCK_LOCAL_SOURCE: writing local filesystem path '$originUrl' into $lockLabel. Other machines/teammates will fail to restore .ai-stack; use a shared remote Git URL before committing to a team repo.")
    }
    $lockDir = Split-Path -Parent $lockPath
    if (-not (Test-Path -LiteralPath $lockDir)) {
        [System.IO.Directory]::CreateDirectory($lockDir) | Out-Null
    }
    $payload = [ordered]@{
        schemaVersion = '1.0'
        sourceUrl     = $originUrl
        commit        = $head
    }
    $json = ($payload | ConvertTo-Json -Depth 4) -replace "`r`n", "`n"
    if (-not $json.EndsWith("`n")) { $json += "`n" }
    [System.IO.File]::WriteAllText($lockPath, $json, [System.Text.UTF8Encoding]::new($false))
    return $lockPath
}

function Test-AiSopStackLockCompliance {
    param([Parameter(Mandatory)][string]$WorkspaceRoot)
    $lock = Read-AiSopStackLock -WorkspaceRoot $WorkspaceRoot
    if ($null -eq $lock) {
        return [pscustomobject]@{
            HasLock   = $false
            Pass      = $true
            ErrorCode = ''
            Detail    = 'no ai-stack.lock.json'
            Commit    = ''
            SourceUrl = ''
        }
    }
    if (-not $lock.Valid) {
        return [pscustomobject]@{
            HasLock   = $true
            Pass      = $false
            ErrorCode = $lock.ErrorCode
            Detail    = $lock.Error
            Commit    = $lock.Commit
            SourceUrl = $lock.SourceUrl
        }
    }
    $lockLabel = if ($lock.PSObject.Properties['Label'] -and -not [string]::IsNullOrWhiteSpace([string]$lock.Label)) { [string]$lock.Label } else { Get-AiSopRelativeLockLabel -WorkspaceRoot $WorkspaceRoot -LockPath $lock.Path }
    $stackDir = Join-Path $WorkspaceRoot '.ai-stack'
    if (-not (Test-Path -LiteralPath (Join-Path $stackDir '.git'))) {
        return [pscustomobject]@{
            HasLock   = $true
            Pass      = $false
            ErrorCode = 'STACK_MISSING'
            Detail    = "STACK_MISSING: $lockLabel requires .ai-stack at $($lock.Commit.Substring(0,7)) ($($lock.SourceUrl)); run './ai-sop.ps1 Install' or './ai-sop.ps1 InitHost -Stack $($lock.SourceUrl)'."
            Commit    = $lock.Commit
            SourceUrl = $lock.SourceUrl
        }
    }
    $actualHead = ((& git -C $stackDir rev-parse HEAD 2>$null) | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $actualHead -notmatch '^[0-9a-f]{40}$') {
        return [pscustomobject]@{
            HasLock   = $true
            Pass      = $false
            ErrorCode = 'STACK_GIT_FAILED'
            Detail    = 'STACK_GIT_FAILED: unable to read .ai-stack HEAD commit.'
            Commit    = $lock.Commit
            SourceUrl = $lock.SourceUrl
        }
    }
    if ($actualHead -cne $lock.Commit) {
        return [pscustomobject]@{
            HasLock   = $true
            Pass      = $false
            ErrorCode = 'STACK_LOCK_MISMATCH'
            Detail    = "STACK_LOCK_MISMATCH: .ai-stack HEAD=$($actualHead.Substring(0,7)) differs from $lockLabel ($($lock.Commit.Substring(0,7))); run './ai-sop.ps1 Install' (to match lock) or './ai-sop.ps1 SyncStack' (to update lock)."
            Commit    = $lock.Commit
            SourceUrl = $lock.SourceUrl
        }
    }
    $porcelain = ((& git -C $stackDir status --porcelain 2>&1) | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or -not [string]::IsNullOrWhiteSpace($porcelain)) {
        return [pscustomobject]@{
            HasLock   = $true
            Pass      = $false
            ErrorCode = 'STACK_DIRTY'
            Detail    = "STACK_DIRTY: .ai-stack has uncommitted local modifications; .ai-stack is a read-only governance layer — clean or revert local changes in .ai-stack."
            Commit    = $lock.Commit
            SourceUrl = $lock.SourceUrl
        }
    }
    return [pscustomobject]@{
        HasLock   = $true
        Pass      = $true
        ErrorCode = ''
        Detail    = "commit=$($actualHead.Substring(0,7)) ($($lock.SourceUrl))"
        Commit    = $lock.Commit
        SourceUrl = $lock.SourceUrl
    }
}

function Restore-AiSopStackFromLock {
    param([Parameter(Mandatory)][string]$WorkspaceRoot)
    $lock = Read-AiSopStackLock -WorkspaceRoot $WorkspaceRoot
    if ($null -eq $lock) {
        return [pscustomobject]@{ Restored = $false; Changed = $false; Detail = 'no lock' }
    }
    if (-not $lock.Valid) {
        throw "$($lock.ErrorCode): $($lock.Error)"
    }
    $stackDir = Join-Path $WorkspaceRoot '.ai-stack'
    $prevPrompt = $env:GIT_TERMINAL_PROMPT
    $env:GIT_TERMINAL_PROMPT = '0'
    try {
        if (-not (Test-Path -LiteralPath (Join-Path $stackDir '.git'))) {
            if (Test-Path -LiteralPath $stackDir) {
                $entries = @(Get-ChildItem -LiteralPath $stackDir -Force -ErrorAction SilentlyContinue)
                if ($entries.Count -gt 0) {
                    throw "STACK_NOT_GIT_REPO: .ai-stack exists and is non-empty without .git; cannot restore locked stack $($lock.Commit)."
                }
                Remove-Item -LiteralPath $stackDir -Force
            }
            Write-Host "Restoring .ai-stack from lock ($($lock.SourceUrl) @ $($lock.Commit.Substring(0,7)))..." -ForegroundColor Cyan
            & git clone --quiet $lock.SourceUrl $stackDir 2>&1 | ForEach-Object { Write-Host $_ }
            if ($LASTEXITCODE -ne 0) {
                if (Test-Path -LiteralPath $stackDir) {
                    Get-ChildItem -LiteralPath $stackDir -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object { try { $_.Attributes = 'Normal' } catch {} }
                    Remove-Item -LiteralPath $stackDir -Recurse -Force -ErrorAction SilentlyContinue
                }
                throw "STACK_RESTORE_FAILED: git clone of $($lock.SourceUrl) failed (exit $LASTEXITCODE)."
            }
            & git -C $stackDir checkout --quiet $lock.Commit 2>&1 | ForEach-Object { Write-Host $_ }
            $coCode = $LASTEXITCODE
            $head = ((& git -C $stackDir rev-parse HEAD 2>$null) | Out-String).Trim()
            if ($coCode -ne 0 -or $head -cne $lock.Commit) {
                if (Test-Path -LiteralPath $stackDir) {
                    Get-ChildItem -LiteralPath $stackDir -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object { try { $_.Attributes = 'Normal' } catch {} }
                    Remove-Item -LiteralPath $stackDir -Recurse -Force -ErrorAction SilentlyContinue
                }
                throw "STACK_RESTORE_FAILED: failed to checkout locked commit $($lock.Commit) in .ai-stack."
            }
            return [pscustomobject]@{ Restored = $true; Changed = $true; Detail = "cloned $($lock.Commit.Substring(0,7))" }
        }

        $actualHead = ((& git -C $stackDir rev-parse HEAD 2>$null) | Out-String).Trim()
        if ($LASTEXITCODE -ne 0) {
            throw "STACK_GIT_FAILED: unable to read .ai-stack HEAD."
        }
        $porcelain = ((& git -C $stackDir status --porcelain 2>&1) | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or -not [string]::IsNullOrWhiteSpace($porcelain)) {
            throw "STACK_DIRTY: .ai-stack has uncommitted local changes; clean .ai-stack before Install/Update."
        }
        if ($actualHead -ceq $lock.Commit) {
            return [pscustomobject]@{ Restored = $true; Changed = $false; Detail = "already at $($actualHead.Substring(0,7))" }
        }
        $existingOrigin = ((& git -C $stackDir remote get-url origin 2>$null) | Out-String).Trim()
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($existingOrigin)) {
            $normGitUrl = {
                param([string]$u)
                $t = $u.Trim()
                if (-not [System.IO.Path]::IsPathRooted($t) -and $t -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://|^\S+@\S+:') {
                    $wsRel = Join-Path $WorkspaceRoot $t
                    if (Test-Path -LiteralPath $wsRel) { $t = $wsRel }
                }
                if (Test-Path -LiteralPath $t) {
                    if (Get-Command Resolve-PhysicalPathIdentity -ErrorAction SilentlyContinue) {
                        try { $t = Resolve-PhysicalPathIdentity -Path $t } catch { $t = [System.IO.Path]::GetFullPath($t) }
                    } else {
                        $t = [System.IO.Path]::GetFullPath($t)
                    }
                }
                $t = ($t -replace '\\', '/').TrimEnd('/')
                if ($t.EndsWith('.git', [System.StringComparison]::OrdinalIgnoreCase)) { $t = $t.Substring(0, $t.Length - 4) }
                return $t
            }
            $urlCmp = if ([System.OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
            if (-not (& $normGitUrl $existingOrigin).Equals((& $normGitUrl $lock.SourceUrl), $urlCmp)) {
                $lockLabel = if ($lock.PSObject.Properties['Label'] -and -not [string]::IsNullOrWhiteSpace([string]$lock.Label)) { [string]$lock.Label } else { Get-AiSopRelativeLockLabel -WorkspaceRoot $WorkspaceRoot -LockPath $lock.Path }
                throw "STACK_ORIGIN_MISMATCH: .ai-stack origin '$existingOrigin' differs from $lockLabel sourceUrl '$($lock.SourceUrl)'; re-run './ai-sop.ps1 InitHost -Stack $($lock.SourceUrl) -Force' to switch stack repository."
            }
        }
        Write-Host "Aligning .ai-stack to locked commit $($lock.Commit.Substring(0,7))..." -ForegroundColor Cyan
        $remotes = ((& git -C $stackDir remote 2>$null) | Out-String).Trim()
        if (-not [string]::IsNullOrWhiteSpace($remotes)) {
            & git -C $stackDir fetch --all --tags --prune --quiet 2>&1 | ForEach-Object { Write-Host $_ }
            if ($LASTEXITCODE -ne 0) {
                throw "STACK_RESTORE_FAILED: git fetch in .ai-stack failed (exit $LASTEXITCODE)."
            }
        }
        & git -C $stackDir checkout --quiet $lock.Commit 2>&1 | ForEach-Object { Write-Host $_ }
        $coCode = $LASTEXITCODE
        $newHead = ((& git -C $stackDir rev-parse HEAD 2>$null) | Out-String).Trim()
        if ($coCode -ne 0 -or $newHead -cne $lock.Commit) {
            throw "STACK_RESTORE_FAILED: git checkout $($lock.Commit) in .ai-stack failed."
        }
        return [pscustomobject]@{ Restored = $true; Changed = $true; Detail = "aligned to $($lock.Commit.Substring(0,7))" }
    } finally {
        $env:GIT_TERMINAL_PROMPT = $prevPrompt
    }
}

function Test-AiSopStackManifest {
    param(
        [Parameter(Mandatory)][string]$WorkspaceRoot,
        [string]$StackRoot = ''
    )
    $stackDir = if (-not [string]::IsNullOrWhiteSpace($StackRoot)) { $StackRoot } else { Join-Path $WorkspaceRoot '.ai-stack' }
    $manifestPath = Join-Path $stackDir 'stack.json'
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        return [pscustomobject]@{
            Present     = $false
            Pass        = $true
            ErrorCode   = ''
            Detail      = 'no .ai-stack/stack.json'
            Manifest    = $null
            Entrypoints = @{}
        }
    }
    try {
        $manifestRaw = [System.IO.File]::ReadAllText($manifestPath)
        $manifest = $manifestRaw | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return [pscustomobject]@{
            Present     = $true
            Pass        = $false
            ErrorCode   = 'STACK_MANIFEST_INVALID'
            Detail      = "STACK_MANIFEST_INVALID: failed to parse .ai-stack/stack.json: $($_.Exception.Message)"
            Manifest    = $null
            Entrypoints = @{}
        }
    }
    $stackSchemaPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'schemas/stack.schema.json'
    if (Test-Path -LiteralPath $stackSchemaPath -PathType Leaf) {
        if (-not (Test-Json -Json $manifestRaw -SchemaFile $stackSchemaPath -ErrorAction SilentlyContinue)) {
            return [pscustomobject]@{
                Present     = $true
                Pass        = $false
                ErrorCode   = 'STACK_MANIFEST_INVALID'
                Detail      = 'STACK_MANIFEST_INVALID: .ai-stack/stack.json violates schemas/stack.schema.json'
                Manifest    = $manifest
                Entrypoints = @{}
            }
        }
    }

    $supported = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($feat in $script:AiSopSupportedStackFeatures) { [void]$supported.Add($feat) }
    $unsupported = [System.Collections.Generic.List[string]]::new()
    if ($manifest.PSObject.Properties['requiredSopFeatures'] -and $null -ne $manifest.requiredSopFeatures) {
        foreach ($req in @($manifest.requiredSopFeatures)) {
            $reqStr = ([string]$req).Trim()
            if (-not [string]::IsNullOrWhiteSpace($reqStr) -and -not $supported.Contains($reqStr)) {
                $unsupported.Add($reqStr)
            }
        }
    }
    if ($unsupported.Count -gt 0) {
        return [pscustomobject]@{
            Present     = $true
            Pass        = $false
            ErrorCode   = 'STACK_SOP_VERSION_INCOMPATIBLE'
            Detail      = "STACK_SOP_VERSION_INCOMPATIBLE: .ai-stack/stack.json requires unsupported L1 feature(s): [$($unsupported -join ', ')]; upgrade .ai-sop."
            Manifest    = $manifest
            Entrypoints = @{}
        }
    }

    $entrypoints = @{}
    $missingEntrypoints = [System.Collections.Generic.List[string]]::new()
    if ($manifest.PSObject.Properties['entrypoints'] -and $null -ne $manifest.entrypoints) {
        $physStackRoot = if (Get-Command Resolve-PhysicalPathIdentity -ErrorAction SilentlyContinue) {
            Resolve-PhysicalPathIdentity -Path $stackDir
        } else {
            [System.IO.Path]::GetFullPath($stackDir)
        }
        $stackCmp = if ([System.OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
        $stackPrefix = $physStackRoot.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
        foreach ($prop in $manifest.entrypoints.PSObject.Properties) {
            $rel = ([string]$prop.Value).Trim()
            if ([string]::IsNullOrWhiteSpace($rel)) { continue }
            $full = Join-Path $stackDir $rel
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
                $missingEntrypoints.Add("$($prop.Name)=$rel")
                continue
            }
            $physTarget = if (Get-Command Resolve-PhysicalPathIdentity -ErrorAction SilentlyContinue) {
                Resolve-PhysicalPathIdentity -Path $full
            } else {
                [System.IO.Path]::GetFullPath($full)
            }
            if (-not $physTarget.StartsWith($stackPrefix, $stackCmp)) {
                return [pscustomobject]@{
                    Present     = $true
                    Pass        = $false
                    ErrorCode   = 'STACK_ENTRYPOINT_ESCAPE'
                    Detail      = "STACK_ENTRYPOINT_ESCAPE: stack.json entrypoint '$($prop.Name)' ($rel) resolves outside .ai-stack."
                    Manifest    = $manifest
                    Entrypoints = @{}
                }
            }
            $entrypoints[$prop.Name] = $physTarget
        }
    }
    if ($missingEntrypoints.Count -gt 0) {
        return [pscustomobject]@{
            Present     = $true
            Pass        = $false
            ErrorCode   = 'STACK_ENTRYPOINT_MISSING'
            Detail      = "STACK_ENTRYPOINT_MISSING: .ai-stack/stack.json declares missing entrypoint(s): [$($missingEntrypoints -join ', ')]."
            Manifest    = $manifest
            Entrypoints = $entrypoints
        }
    }

    # Validate optional declared rules[], skills[], and templates.* paths exist and stay inside .ai-stack
    $physStackRoot2 = if (Get-Command Resolve-PhysicalPathIdentity -ErrorAction SilentlyContinue) {
        Resolve-PhysicalPathIdentity -Path $stackDir
    } else {
        [System.IO.Path]::GetFullPath($stackDir)
    }
    $stackCmp2 = if ([System.OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $stackPrefix2 = $physStackRoot2.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $missingAssets = [System.Collections.Generic.List[string]]::new()
    foreach ($assetCheck in @(
        @{ Field = 'rules'; Items = $(if ($manifest.PSObject.Properties['rules'] -and $null -ne $manifest.rules) { @($manifest.rules) } else { @() }); ExpectType = 'Leaf' },
        @{ Field = 'skills'; Items = $(if ($manifest.PSObject.Properties['skills'] -and $null -ne $manifest.skills) { @($manifest.skills) } else { @() }); ExpectType = 'Leaf' }
    )) {
        foreach ($relItem in $assetCheck.Items) {
            $rel = ([string]$relItem).Trim()
            if ([string]::IsNullOrWhiteSpace($rel)) { continue }
            $full = Join-Path $stackDir $rel
            if (-not (Test-Path -LiteralPath $full -PathType $assetCheck.ExpectType)) {
                $missingAssets.Add("$($assetCheck.Field):$rel")
                continue
            }
            $physItem = if (Get-Command Resolve-PhysicalPathIdentity -ErrorAction SilentlyContinue) { Resolve-PhysicalPathIdentity -Path $full } else { [System.IO.Path]::GetFullPath($full) }
            if (-not $physItem.StartsWith($stackPrefix2, $stackCmp2)) {
                return [pscustomobject]@{
                    Present     = $true
                    Pass        = $false
                    ErrorCode   = 'STACK_ASSET_ESCAPE'
                    Detail      = "STACK_ASSET_ESCAPE: stack.json $($assetCheck.Field) path '$rel' resolves outside .ai-stack."
                    Manifest    = $manifest
                    Entrypoints = $entrypoints
                }
            }
        }
    }
    if ($manifest.PSObject.Properties['templates'] -and $null -ne $manifest.templates) {
        foreach ($tProp in $manifest.templates.PSObject.Properties) {
            $rel = ([string]$tProp.Value).Trim()
            if ([string]::IsNullOrWhiteSpace($rel)) { continue }
            $full = Join-Path $stackDir $rel
            if (-not (Test-Path -LiteralPath $full)) {
                $missingAssets.Add("templates.$($tProp.Name):$rel")
                continue
            }
            $physItem = if (Get-Command Resolve-PhysicalPathIdentity -ErrorAction SilentlyContinue) { Resolve-PhysicalPathIdentity -Path $full } else { [System.IO.Path]::GetFullPath($full) }
            if (-not $physItem.StartsWith($stackPrefix2, $stackCmp2)) {
                return [pscustomobject]@{
                    Present     = $true
                    Pass        = $false
                    ErrorCode   = 'STACK_ASSET_ESCAPE'
                    Detail      = "STACK_ASSET_ESCAPE: stack.json templates.$($tProp.Name) path '$rel' resolves outside .ai-stack."
                    Manifest    = $manifest
                    Entrypoints = $entrypoints
                }
            }
        }
    }
    if ($missingAssets.Count -gt 0) {
        return [pscustomobject]@{
            Present     = $true
            Pass        = $false
            ErrorCode   = 'STACK_ASSET_MISSING'
            Detail      = "STACK_ASSET_MISSING: .ai-stack/stack.json declares missing asset path(s): [$($missingAssets -join ', ')]."
            Manifest    = $manifest
            Entrypoints = $entrypoints
        }
    }

    $stackName = if ($manifest.PSObject.Properties['name'] -and -not [string]::IsNullOrWhiteSpace([string]$manifest.name)) { [string]$manifest.name } else { '.ai-stack' }
    $stackVer = if ($manifest.PSObject.Properties['version'] -and -not [string]::IsNullOrWhiteSpace([string]$manifest.version)) { [string]$manifest.version } else { 'unknown' }
    $reqCount = if ($manifest.PSObject.Properties['requiredSopFeatures'] -and $null -ne $manifest.requiredSopFeatures) { @($manifest.requiredSopFeatures).Count } else { 0 }
    return [pscustomobject]@{
        Present     = $true
        Pass        = $true
        ErrorCode   = ''
        Detail      = "$stackName@$stackVer ($reqCount required feature(s) supported)"
        Manifest    = $manifest
        Entrypoints = $entrypoints
    }
}
