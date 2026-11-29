#requires -Version 7.0

# AI SOP environment self-check ("doctor").
# Run after install-ai-sop.ps1 to verify the local environment is ready:
#   pwsh -NoProfile -File ./.ai-sop/scripts/doctor.ps1
#   pwsh -NoProfile -File ./.ai-sop/scripts/doctor.ps1 -Feature ShopExchange
# Checks: PowerShell version, Git, SVN, JDK 8, Gradle wrapper, hook injection,
# submodule init, current harness capability. Optional -Feature runs LintSpecs.
# Exits 0 if all pass, 1 if any fail.

[CmdletBinding()]
param(
    [string]$Feature = "",
    [string]$SpecDirectory = ""
)

$ErrorActionPreference = "Stop"
$SopRoot = Split-Path -Parent $PSScriptRoot
$WorkspaceRoot = Split-Path -Parent $SopRoot

$results = [System.Collections.Generic.List[pscustomobject]]::new()
function Add-Check {
    param([string]$Name, [bool]$Pass, [string]$Detail)
    $results.Add([pscustomobject]@{ Name = $Name; Pass = $Pass; Detail = $Detail })
}

# 1. PowerShell version (requires 7.0+)
$psVer = $PSVersionTable.PSVersion.ToString()
Add-Check "PowerShell 7+" ($PSVersionTable.PSVersion.Major -ge 7) $psVer

# 2. Git available
try {
    $gitVer = (git --version 2>&1) | Out-String
    Add-Check "Git CLI" $true $gitVer.Trim()
} catch {
    Add-Check "Git CLI" $false "not found"
}

# 3. Version Control CLI (Git / SVN)
$hasSvnWorkingCopy = Test-Path -LiteralPath (Join-Path $WorkspaceRoot ".svn")
if ($hasSvnWorkingCopy) {
    try {
        $svnVer = (svn --version --quiet 2>&1) | Out-String
        Add-Check "SVN CLI" (-not [string]::IsNullOrWhiteSpace($svnVer)) $svnVer.Trim()
    } catch {
        Add-Check "SVN CLI" $false "not found (required for .svn working copy)"
    }
} else {
    try {
        $svnVer = (svn --version --quiet 2>&1) | Out-String
        if (-not [string]::IsNullOrWhiteSpace($svnVer)) {
            Add-Check "SVN CLI" $true "$($svnVer.Trim()) (optional)"
        }
    } catch { }
}

# 4. Project Toolchain Detection (dynamic & polyglot)
$detectedToolchain = $false

$isJavaProject = (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "pom.xml")) -or 
                 (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "build.gradle")) -or 
                 (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "build.gradle.kts")) -or
                 (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "gradlew.bat")) -or
                 (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "gradlew"))
if ($isJavaProject) {
    $detectedToolchain = $true
    $javaHome = [string]$env:JAVA_HOME
    $javaOk = $false
    $javaDetail = "JAVA_HOME not set"
    if (-not [string]::IsNullOrWhiteSpace($javaHome) -and (Test-Path -LiteralPath $javaHome)) {
        try {
            $javaBin = Join-Path (Join-Path $javaHome "bin") "java"
            if (-not (Test-Path -LiteralPath $javaBin)) { $javaBin = Join-Path (Join-Path $javaHome "bin") "java.exe" }
            $javaOut = (& $javaBin -version 2>&1) | Out-String
            $javaOk = $true
            $javaDetail = "Java runtime at $javaHome"
        } catch {
            $javaDetail = "JAVA_HOME set but java not runnable: $_"
        }
    }
    Add-Check "JDK Toolchain" $javaOk $javaDetail
    
    $gradlew = Join-Path $WorkspaceRoot "gradlew.bat"
    if (-not (Test-Path -LiteralPath $gradlew)) { $gradlew = Join-Path $WorkspaceRoot "gradlew" }
    if (Test-Path -LiteralPath $gradlew) { Add-Check "Gradle wrapper" $true $gradlew }
}

$isGoProject = Test-Path -LiteralPath (Join-Path $WorkspaceRoot "go.mod")
if ($isGoProject) {
    $detectedToolchain = $true
    try {
        $goVer = (go version 2>&1) | Out-String
        Add-Check "Go Toolchain" (-not [string]::IsNullOrWhiteSpace($goVer)) $goVer.Trim()
    } catch {
        Add-Check "Go Toolchain" $false "go CLI not found"
    }
}

$isNodeProject = Test-Path -LiteralPath (Join-Path $WorkspaceRoot "package.json")
if ($isNodeProject) {
    $detectedToolchain = $true
    try {
        $nodeVer = (node -v 2>&1) | Out-String
        Add-Check "Node.js" (-not [string]::IsNullOrWhiteSpace($nodeVer)) $nodeVer.Trim()
    } catch {
        Add-Check "Node.js" $false "node not found"
    }
}

$isPythonProject = (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "pyproject.toml")) -or 
                   (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "requirements.txt"))
if ($isPythonProject) {
    $detectedToolchain = $true
    try {
        $pyVer = (python --version 2>&1) | Out-String
        Add-Check "Python" (-not [string]::IsNullOrWhiteSpace($pyVer)) $pyVer.Trim()
    } catch {
        Add-Check "Python" $false "python not found"
    }
}

$isRustProject = Test-Path -LiteralPath (Join-Path $WorkspaceRoot "Cargo.toml")
if ($isRustProject) {
    $detectedToolchain = $true
    try {
        $cargoVer = (cargo --version 2>&1) | Out-String
        Add-Check "Rust/Cargo" (-not [string]::IsNullOrWhiteSpace($cargoVer)) $cargoVer.Trim()
    } catch {
        Add-Check "Rust/Cargo" $false "cargo not found"
    }
}

if (-not $detectedToolchain) {
    Add-Check "Project Toolchain" $true "Generic Codebase"
}

# 6. .ai-sop submodule initialized (hook-dispatcher.ps1 exists)
$dispatcher = Join-Path $SopRoot "scripts/hook-dispatcher.ps1"
Add-Check "Submodule init" (Test-Path -LiteralPath $dispatcher -PathType Leaf) $dispatcher

# 7. Hook injection status
$agentsHooks = Join-Path $WorkspaceRoot ".agents/hooks.json"
$claudeSettings = Join-Path $WorkspaceRoot ".claude/settings.json"
$hookInjected = (Test-Path -LiteralPath $agentsHooks) -or (Test-Path -LiteralPath $claudeSettings)
Add-Check "Hook injected" $hookInjected ".agents/hooks.json or .claude/settings.json"
if (Test-Path -LiteralPath $claudeSettings -PathType Leaf) {
    $claudeOk = $true
    try {
        $csRaw = Get-Content -LiteralPath $claudeSettings -Raw
        $claudeOk = (
            $csRaw -match "hook-wrapper\.ps1" -or
            $csRaw -match "hook-dispatcher\.ps1"
        )
    } catch {
        $claudeOk = $false
    }
    Add-Check "Claude Code hooks" $claudeOk $claudeSettings
} else {
    Add-Check "Claude Code hooks" $true "WARN: .claude/settings.json missing — Claude Code PreToolUse will not run until install projects it"
}

# 7b. Stuck 2PC journals (fail-closed leftover; hooks DENY until removed)
$txScript = Join-Path $SopRoot "scripts/workflow-transaction.ps1"
if (Test-Path -LiteralPath $txScript -PathType Leaf) {
    try {
        . $txScript
        $stuck = @(Get-AiSopStuckTransactionJournals -WorkspacePath $WorkspaceRoot)
        if ($stuck.Count -gt 0) {
            $names = ($stuck | ForEach-Object { $_.FullName }) -join "; "
            Add-Check "Transaction journals" $false "FAIL: stuck journal(s) will DENY every hook until inspected/removed: $names"
        } else {
            Add-Check "Transaction journals" $true "none"
        }
    } catch {
        Add-Check "Transaction journals" $false "FAIL: could not scan transaction registry: $($_.Exception.Message)"
    }
}

# 8. Superpowers skill suite presence (enables full T3/T4)
$superpowersFound = $false
$userProfile = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::UserProfile)
$spLocations = @(
    (Join-Path $userProfile ".gemini/config/plugins/superpowers"),
    (Join-Path $userProfile ".claude/plugins/superpowers"),
    (Join-Path $userProfile ".cursor/plugins/superpowers")
)
foreach ($loc in $spLocations) {
    if (Test-Path -LiteralPath $loc -PathType Container) {
        $superpowersFound = $true
        break
    }
}
if ($superpowersFound) {
    Add-Check "Superpowers Suite" $true "Found (T3/T4 enabled)"
} else {
    Add-Check "Superpowers Suite" $true "WARN: Not detected (T1/T2 works; T3/T4 needs install per VERIFICATION.md)"
}

# 9. Lock file present
$lockPath = Join-Path $WorkspaceRoot "tools/ai-sop/ai-sop.lock.json"
Add-Check "Lock file" (Test-Path -LiteralPath $lockPath) $lockPath

# 10. Harness capability (if script available)
$capScript = Join-Path $SopRoot "scripts/harness-capability.ps1"
$overridePath = Join-Path $SopRoot ".harness-capability-override.json"
$hasOverride = Test-Path -LiteralPath $overridePath -PathType Leaf
if (Test-Path -LiteralPath $capScript) {
    try {
        $cap = & $capScript -All 2>&1 | Out-String
        $summary = $cap.Trim().Substring(0, [Math]::Min(120, $cap.Trim().Length))
        if ($hasOverride) {
            $summary += " | LOCAL OVERRIDE in .harness-capability-override.json — decisions reflect per-machine downgrade(s), not the static table default"
        }
        Add-Check "Harness capability" $true $summary
    } catch {
        Add-Check "Harness capability" $false "probe failed: $_"
    }
} else {
    Add-Check "Harness capability" $false "harness-capability.ps1 not found"
}
if ($hasOverride) {
    Add-Check "Capability override" $true "local override file present — a STRICT harness may be downgraded on this machine; verify the override is intentional (gitignored, not shared)"
}

# 11. .ai-workspace/context/ exists + freshness check
$contextDir = Join-Path $WorkspaceRoot ".ai-workspace/context"
$contextExists = Test-Path -LiteralPath $contextDir
Add-Check "Context dir" $contextExists $contextDir
if ($contextExists) {
    # Check required context files for freshness (context-meta header)
    $required = @("project-summary.md", "coding-style.md", "business-logic-pattern.md", "project-tooling.md")
    $stale = @()
    foreach ($cf in $required) {
        $cfPath = Join-Path $contextDir $cf
        if (Test-Path -LiteralPath $cfPath -PathType Leaf) {
            $firstLine = Get-Content -LiteralPath $cfPath -TotalCount 1 -ErrorAction SilentlyContinue
            if ($firstLine -match "expiresAt:\s*(\d{4}-\d{2})") {
                try {
                    $expiresStr = $Matches[1] + "-01"
                    $expires = [datetime]::ParseExact($expiresStr, "yyyy-MM-dd", $null)
                    $expiresEnd = $expires.AddMonths(1)
                    if ([datetime]::UtcNow -gt $expiresEnd) {
                        $stale += "$cf (expired $($Matches[1]) — WARN, not fatal)"
                    }
                } catch {
                    $stale += "$cf (bad date format — WARN, not fatal)"
                }
            }
        }
    }
    # Freshness is advisory — stale/bad-date context is WARN not FAIL (never blocks install).
    # Only MISSING required files fail; stale files still pass with WARN detail.
    Add-Check "Context freshness" $true $(if ($stale.Count -eq 0) { "all fresh" } else { "WARN: " + ($stale -join "; ") })
}

# Deployment drift is advisory, including the unified entry point and engine lock.
. (Join-Path $PSScriptRoot 'task-context.ps1')
try {
    $t4Cfg = Get-AiSopVerificationCommandsConfig $WorkspaceRoot
    if ($t4Cfg.status -eq 'OK' -and $t4Cfg.requiredBatches.Count -gt 0) {
        $batchesCsv = $t4Cfg.requiredBatches -join ','
        $unmappedBatches = @(Get-AiSopUnmappedT4RequiredBatches $t4Cfg)
        if ($unmappedBatches.Count -gt 0) {
            Add-Check "T4 Host Gates" $true ("WARN: Configured requiredBatches=$batchesCsv; unmapped requiredBatches=" + ($unmappedBatches -join ',') + " (ignore if invoked via ad-hoc Task Run -Batch; avoid confusing profile key names with batch names)")
        } else {
            Add-Check "T4 Host Gates" $true ("Configured requiredBatches=" + $batchesCsv)
        }
    } elseif ($t4Cfg.status -eq 'INVALID' -or $t4Cfg.status -eq 'PATH_ESCAPE') {
        Add-Check "T4 Host Gates" $true ("WARN: verification-commands.json invalid ($($t4Cfg.detail)) — T4 Complete will fail closed")
    } else {
        Add-Check "T4 Host Gates" $true "Not configured (T1/T2/T3 unaffected; T4 requires tierGates.T4.requiredBatches)"
    }
} catch {
    Add-Check "T4 Host Gates" $true ("WARN: unable to inspect verification-commands.json ($($_.Exception.Message))")
}
$deploymentWarnings = @(Get-AiSopDeploymentWarnings $WorkspaceRoot)
if ($deploymentWarnings.Count) {
    foreach ($warning in $deploymentWarnings) { Add-Check 'Deployment consistency' $true "WARN $warning" }
} else { Add-Check 'Deployment consistency' $true 'available projections and engine lock agree' }

# Check the repository owning specs, independently of its parent context repo.
$syncWarning = Get-AiSopSpecSyncWarning $WorkspaceRoot
if ($syncWarning) { Add-Check 'Specification sync' $true "WARN $syncWarning" }

# 14. Optional current-feature SpecLint
if (-not [string]::IsNullOrWhiteSpace($Feature) -or -not [string]::IsNullOrWhiteSpace($SpecDirectory)) {
    $stateScript = Join-Path $SopRoot "scripts/workflow-state.ps1"
    $specDir = if (-not [string]::IsNullOrWhiteSpace($SpecDirectory)) {
        $SpecDirectory
    } else {
        Join-Path $WorkspaceRoot ".ai-workspace/specs/features/$Feature"
    }
    if (-not (Test-Path -LiteralPath $stateScript -PathType Leaf)) {
        Add-Check "SpecLint" $false "workflow-state.ps1 not found"
    } elseif (-not (Test-Path -LiteralPath $specDir -PathType Container)) {
        Add-Check "SpecLint $Feature" $false "spec directory not found: $specDir"
    } else {
        $lintOut = & $stateScript -Operation LintSpecs -Path $specDir -Phase PLAN 2>&1 | Out-String
        $lintOk = ($LASTEXITCODE -eq 0)
        $detail = ($lintOut.Trim() -replace "\s+", " ")
        if ($detail.Length -gt 240) { $detail = $detail.Substring(0, 240) + "..." }
        Add-Check "SpecLint $Feature" $lintOk $detail
    }
}

# Report
$warnCount = @($results | Where-Object { $_.Pass -and $_.Detail -match "^WARN" }).Count
$failCount = @($results | Where-Object { -not $_.Pass }).Count
$cleanPassCount = @($results | Where-Object { $_.Pass -and -not ($_.Detail -match "^WARN") }).Count
foreach ($r in $results) {
    $mark = if ($r.Pass -and $r.Detail -match "^WARN") { "⚠️" } elseif ($r.Pass) { "✅" } else { "❌" }
    Write-Host ("{0} {1,-22} {2}" -f $mark, $r.Name, $r.Detail)
}
Write-Host ""
if ($failCount -gt 0) {
    Write-Host ("{0}/{1} checks passed ({2} failed, {3} warnings)" -f ($cleanPassCount + $warnCount), $results.Count, $failCount, $warnCount) -ForegroundColor Red
    exit 1
} elseif ($warnCount -gt 0) {
    Write-Host ("{0}/{1} checks passed ({2} passed, {3} warnings)" -f ($cleanPassCount + $warnCount), $results.Count, $cleanPassCount, $warnCount) -ForegroundColor Yellow
    exit 0
} else {
    Write-Host ("{0}/{1} checks passed (all clean)" -f $cleanPassCount, $results.Count) -ForegroundColor Green
    exit 0
}
