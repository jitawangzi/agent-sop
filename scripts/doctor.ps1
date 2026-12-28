#requires -Version 7.0

# AI SOP environment self-check ("doctor").
# Run after install-ai-sop.ps1 to verify the local environment is ready:
#   pwsh -NoProfile -File ./.ai-sop/scripts/doctor.ps1
#   pwsh -NoProfile -File ./.ai-sop/scripts/doctor.ps1 -Feature ShopExchange
# Checks: PowerShell version, Git, SVN, JDK, Gradle/Maven wrapper, hook injection,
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

. (Join-Path $PSScriptRoot 'path-identity.ps1')
. (Join-Path $PSScriptRoot 'workspace-identity.ps1')
. (Join-Path $PSScriptRoot 'project-policy.ps1')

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
    $global:LASTEXITCODE = 0
    $gitVer = (git --version 2>&1) | Out-String
    $gitOk = ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($gitVer))
    Add-Check "Git CLI" $gitOk $(if ($gitOk) { $gitVer.Trim() } else { "git exited with $LASTEXITCODE" })
} catch {
    Add-Check "Git CLI" $false "not found"
}

# 3. Version Control CLI (Git / SVN)
$hasSvnWorkingCopy = Test-Path -LiteralPath (Join-Path $WorkspaceRoot ".svn")
if ($hasSvnWorkingCopy) {
    try {
        $global:LASTEXITCODE = 0
        $svnVer = (svn --version --quiet 2>&1) | Out-String
        $svnOk = ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($svnVer))
        Add-Check "SVN CLI" $svnOk $(if ($svnOk) { $svnVer.Trim() } else { "svn exited with $LASTEXITCODE (required for .svn working copy)" })
    } catch {
        Add-Check "SVN CLI" $false "not found (required for .svn working copy)"
    }
} else {
    try {
        $global:LASTEXITCODE = 0
        $svnVer = (svn --version --quiet 2>&1) | Out-String
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($svnVer)) {
            Add-Check "SVN CLI" $true "$($svnVer.Trim()) (optional)"
        }
    } catch { }
}

# 4. Project Toolchain Detection (dynamic & polyglot)
$detectedToolchain = $false

$isJavaProject = (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "pom.xml")) -or 
                 (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "build.gradle")) -or 
                 (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "build.gradle.kts")) -or
                 (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "settings.gradle")) -or
                 (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "settings.gradle.kts")) -or
                 (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "gradlew.bat")) -or
                 (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "gradlew"))
if ($isJavaProject) {
    $detectedToolchain = $true
    $javaHome = [string]$env:JAVA_HOME
    $javaOk = $false
    $javaDetail = "JAVA_HOME not set and java not found on PATH"
    if (-not [string]::IsNullOrWhiteSpace($javaHome)) {
        if (-not (Test-Path -LiteralPath $javaHome)) {
            $javaDetail = "JAVA_HOME set to missing path: $javaHome"
        } else {
            try {
                $javaBin = Join-Path (Join-Path $javaHome "bin") "java"
                if (-not (Test-Path -LiteralPath $javaBin)) { $javaBin = Join-Path (Join-Path $javaHome "bin") "java.exe" }
                $javacBin = Join-Path (Join-Path $javaHome "bin") "javac"
                if (-not (Test-Path -LiteralPath $javacBin)) { $javacBin = Join-Path (Join-Path $javaHome "bin") "javac.exe" }
                if (-not (Test-Path -LiteralPath $javaBin)) {
                    $javaDetail = "JAVA_HOME set but java binary not found under $javaHome/bin"
                } elseif (-not (Test-Path -LiteralPath $javacBin)) {
                    $javaDetail = "JAVA_HOME points to JRE only (javac missing under $javaHome/bin)"
                } else {
                    $global:LASTEXITCODE = 0
                    $javaOut = (& $javaBin -version 2>&1) | Out-String
                    $javaCode = $LASTEXITCODE
                    $global:LASTEXITCODE = 0
                    $javacOut = (& $javacBin -version 2>&1) | Out-String
                    $javacCode = $LASTEXITCODE
                    if ($javaCode -eq 0 -and $javacCode -eq 0) {
                        $javaOk = $true
                        $javaDetail = "JDK at $javaHome"
                    } else {
                        $javaDetail = "JAVA_HOME set but java(exit=$javaCode)/javac(exit=$javacCode) failed"
                    }
                }
            } catch {
                $javaDetail = "JAVA_HOME set but java/javac not runnable: $_"
            }
        }
    } else {
        $javaCmd = Get-Command java -ErrorAction SilentlyContinue
        $javacCmd = Get-Command javac -ErrorAction SilentlyContinue
        if ($null -ne $javaCmd) {
            if ($null -eq $javacCmd) {
                $javaDetail = "JAVA_HOME not set and javac not found on PATH (JRE only: $($javaCmd.Source))"
            } else {
                try {
                    $global:LASTEXITCODE = 0
                    $javaOut = (& $javaCmd.Source -version 2>&1) | Out-String
                    $javaCode = $LASTEXITCODE
                    $global:LASTEXITCODE = 0
                    $javacOut = (& $javacCmd.Source -version 2>&1) | Out-String
                    $javacCode = $LASTEXITCODE
                    if ($javaCode -eq 0 -and $javacCode -eq 0) {
                        $javaOk = $true
                        $javaDetail = "WARN: JAVA_HOME not set; falling back to PATH JDK ($($javacCmd.Source))"
                    } else {
                        $javaDetail = "JAVA_HOME not set and PATH java(exit=$javaCode)/javac(exit=$javacCode) failed"
                    }
                } catch {
                    $javaDetail = "JAVA_HOME not set and PATH java/javac not runnable: $_"
                }
            }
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
        $global:LASTEXITCODE = 0
        $goVer = (go version 2>&1) | Out-String
        $goOk = ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($goVer))
        Add-Check "Go Toolchain" $goOk $(if ($goOk) { $goVer.Trim() } else { "go exited with $LASTEXITCODE" })
    } catch {
        Add-Check "Go Toolchain" $false "go CLI not found"
    }
}

$isNodeProject = Test-Path -LiteralPath (Join-Path $WorkspaceRoot "package.json")
if ($isNodeProject) {
    $detectedToolchain = $true
    try {
        $global:LASTEXITCODE = 0
        $nodeVer = (node -v 2>&1) | Out-String
        $nodeOk = ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($nodeVer))
        Add-Check "Node.js" $nodeOk $(if ($nodeOk) { $nodeVer.Trim() } else { "node exited with $LASTEXITCODE" })
    } catch {
        Add-Check "Node.js" $false "node not found"
    }
}

$isPythonProject = (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "pyproject.toml")) -or 
                   (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "requirements.txt"))
if ($isPythonProject) {
    $detectedToolchain = $true
    try {
        $global:LASTEXITCODE = 0
        $pyVer = (python --version 2>&1) | Out-String
        $pyOk = ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($pyVer))
        Add-Check "Python" $pyOk $(if ($pyOk) { $pyVer.Trim() } else { "python exited with $LASTEXITCODE" })
    } catch {
        Add-Check "Python" $false "python not found"
    }
}

$isRustProject = Test-Path -LiteralPath (Join-Path $WorkspaceRoot "Cargo.toml")
if ($isRustProject) {
    $detectedToolchain = $true
    try {
        $global:LASTEXITCODE = 0
        $cargoVer = (cargo --version 2>&1) | Out-String
        $cargoOk = ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($cargoVer))
        Add-Check "Rust/Cargo" $cargoOk $(if ($cargoOk) { $cargoVer.Trim() } else { "cargo exited with $LASTEXITCODE" })
    } catch {
        Add-Check "Rust/Cargo" $false "cargo not found"
    }
}

if (-not $detectedToolchain) {
    Add-Check "Project Toolchain" $true "Generic Codebase"
}

# 6. .ai-sop engine initialized (hook-dispatcher.ps1 exists)
$dispatcher = Join-Path $SopRoot "scripts/hook-dispatcher.ps1"
Add-Check "SOP engine" (Test-Path -LiteralPath $dispatcher -PathType Leaf) $dispatcher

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
    Add-Check "Superpowers Suite" $true "WARN: Not detected (T1/T2 works; T3/T4 needs install per SUPERPOWERS_MANUAL.md)"
}

# 9. Lock file present (.ai-workspace/ai-sop.lock.json preferred under Team mode, else tools/ai-sop/ai-sop.lock.json)
$effectivePolicy = Get-AiSopEffectiveProjectPolicy -WorkspaceRoot $WorkspaceRoot
$earlyVcsMode = if ($null -ne $effectivePolicy.vcsDeliveryPolicy) { [string]$effectivePolicy.vcsDeliveryPolicy.collaborationMode } else { "" }
$isTeamModeEarly = $earlyVcsMode -cin @("team-reviewed", "Team")
$hasStandaloneWsGitEarly = Test-Path -LiteralPath (Join-Path $WorkspaceRoot ".ai-workspace/.git")

$wsSopLockPath = Join-Path $WorkspaceRoot ".ai-workspace/ai-sop.lock.json"
$legacySopLockPath = Join-Path $WorkspaceRoot "tools/ai-sop/ai-sop.lock.json"
$hasWsSopLock = Test-Path -LiteralPath $wsSopLockPath -PathType Leaf
$hasLegacySopLock = Test-Path -LiteralPath $legacySopLockPath -PathType Leaf
$lockPath = if ($hasWsSopLock) { $wsSopLockPath } else { $legacySopLockPath }
$sopLockWarns = [System.Collections.Generic.List[string]]::new()
if ($hasWsSopLock -and $hasLegacySopLock) {
    $sopLockWarns.Add("DUPLICATE_LOCK_FILE: using .ai-workspace/ai-sop.lock.json; remove legacy tools/ai-sop/ai-sop.lock.json to avoid host-repo lock drift")
}
if ($isTeamModeEarly -and $hasStandaloneWsGitEarly -and -not $hasWsSopLock -and $hasLegacySopLock) {
    $sopLockWarns.Add("TEAM_LOCK_IN_HOST_REPO: .ai-workspace/.git exists under Team mode, but ai-sop.lock.json is still in tools/ai-sop/ai-sop.lock.json; move it to .ai-workspace/ai-sop.lock.json to avoid host-repo branch conflicts")
}
if ($isTeamModeEarly -and ($hasWsSopLock -or $hasLegacySopLock)) {
    try {
        $sopLockObj = Get-Content -LiteralPath $lockPath -Raw | ConvertFrom-Json
        $sopSourceUrl = if ($sopLockObj.PSObject.Properties['sourceUrl']) { ([string]$sopLockObj.sourceUrl).Trim() } else { "" }
        $isLocalSopUrl = $false
        if (-not [string]::IsNullOrWhiteSpace($sopSourceUrl)) {
            if ($sopSourceUrl -notmatch '^(?i:https?|ssh|git)://' -and $sopSourceUrl -notmatch '^[A-Za-z0-9._-]+@[A-Za-z0-9._-]+:') {
                if ($sopSourceUrl -match '^(?i:file)://' -or $sopSourceUrl -match '^[A-Za-z]:[\\/]' -or $sopSourceUrl.StartsWith('\\') -or $sopSourceUrl.StartsWith('/') -or $sopSourceUrl.StartsWith('./') -or $sopSourceUrl.StartsWith('../') -or $sopSourceUrl.StartsWith('.\') -or $sopSourceUrl.StartsWith('..\')) {
                    $isLocalSopUrl = $true
                }
            }
        }
        if ($isLocalSopUrl) {
            $sopLockWarns.Add("SOP_LOCK_LOCAL_SOURCE: ai-sop.lock.json points to local path '$sopSourceUrl' under Team mode; switch origin to a shared Git remote URL so other machines can restore .ai-sop")
        }
    } catch {}
}
$lockDetail = if ($sopLockWarns.Count -gt 0) {
    "WARN: " + ($sopLockWarns -join " | ") + " ($lockPath)"
} else {
    $lockPath
}
Add-Check "Lock file" ($hasWsSopLock -or $hasLegacySopLock) $lockDetail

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

# 11. .ai-workspace/context/ exists + requiredContextFiles + freshness check
$contextDir = Join-Path $WorkspaceRoot ".ai-workspace/context"
$contextExists = Test-Path -LiteralPath $contextDir -PathType Container

if (-not $contextExists) {
    # WARN (exit 0) when uninitialized so fresh Install -> Doctor does not deadlock.
    Add-Check "Context dir" $true "WARN: .ai-workspace/context/ not found — run: pwsh -NoProfile -File ./ai-sop.ps1 InitHost [-CollaborationMode Team|Solo]"
} else {
    Add-Check "Context dir" $true $contextDir
    $required = @($effectivePolicy.requiredContextFiles)
    $missing = @()
    $stale = @()
    foreach ($cf in $required) {
        $cfPath = Join-Path $contextDir $cf
        if (-not (Test-Path -LiteralPath $cfPath -PathType Leaf)) {
            $missing += $cf
            continue
        }
        $firstLines = (Get-Content -LiteralPath $cfPath -TotalCount 10 -ErrorAction SilentlyContinue) -join "`n"
        if ($firstLines -match "(?s)<!--\s*context-meta:?.*?expiresAt:\s*(\d{4}-\d{2}).*?-->") {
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
    if ($missing.Count -gt 0) {
        Add-Check "Required context" $false ("Missing required context file(s): " + ($missing -join ", ") + " — run ./ai-sop.ps1 InitHost")
    } else {
        Add-Check "Required context" $true ("all $($required.Count) required context file(s) present")
    }
    # Freshness is advisory — stale/bad-date context is WARN not FAIL (never blocks install).
    Add-Check "Context freshness" $true $(if ($stale.Count -eq 0) { "all fresh" } else { "WARN: " + ($stale -join "; ") })
}

# 11b. Dual specs layout check (.ai-specs vs .ai-workspace/specs)
$v2SpecsDir = Join-Path $WorkspaceRoot ".ai-specs"
$legacySpecsDir = Join-Path $WorkspaceRoot ".ai-workspace/specs"
$hasV2Specs = Test-Path -LiteralPath $v2SpecsDir -PathType Container
$hasLegacySpecs = Test-Path -LiteralPath $legacySpecsDir -PathType Container
if ($hasV2Specs -and $hasLegacySpecs) {
    Add-Check "Specs layout" $true "WARN: both .ai-specs/ and .ai-workspace/specs/ coexist; .ai-specs/ takes precedence — complete migration and remove .ai-workspace/specs/"
} elseif ($hasV2Specs) {
    Add-Check "Specs layout" $true ".ai-specs/"
} elseif ($hasLegacySpecs) {
    Add-Check "Specs layout" $true ".ai-workspace/specs/ (legacy layout)"
}

# 11b2. External symlink/Junction mount check for .ai-workspace and .ai-specs
# Task Guard and verification-inputs enforce physical containment inside the host root (see docs/PARALLEL_TASKS.md).
if (Get-Command Resolve-PhysicalPathIdentity -ErrorAction SilentlyContinue) {
    $wsPhysMount = try { Resolve-PhysicalPathIdentity -Path $WorkspaceRoot } catch { [System.IO.Path]::GetFullPath($WorkspaceRoot) }
    $wsPhysMountPrefix = $wsPhysMount.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $mountCmp = if ([System.OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $externalMounts = [System.Collections.Generic.List[string]]::new()
    foreach ($mountRel in @('.ai-workspace', '.ai-specs')) {
        $mountPath = Join-Path $WorkspaceRoot $mountRel
        if (-not (Test-Path -LiteralPath $mountPath -PathType Container)) { continue }
        $physTarget = try { Resolve-PhysicalPathIdentity -Path $mountPath } catch { "" }
        if (
            -not [string]::IsNullOrWhiteSpace($physTarget) -and
            -not ($physTarget.Equals($wsPhysMount, $mountCmp) -or $physTarget.StartsWith($wsPhysMountPrefix, $mountCmp))
        ) {
            $externalMounts.Add("$mountRel -> $physTarget")
        }
    }
    if ($externalMounts.Count -gt 0) {
        Add-Check "Workspace mount" $true ("WARN: EXTERNAL_LINK_MOUNT: " + ($externalMounts -join "; ") + " resolves outside the physical host workspace root; Guard and Task verification require independent working copies inside the host root (see .ai-sop/docs/PARALLEL_TASKS.md)")
    }
}

# 11c. project-policy.json Schema & vcsDeliveryPolicy layout consistency
$resolvedStackPolicyPath = Resolve-AiSopStackPolicyPath -WorkspaceRoot $WorkspaceRoot
$policyCandidates = @(
    (Join-Path $WorkspaceRoot ".ai-workspace/context/project-policy.json"),
    $resolvedStackPolicyPath,
    (Join-Path $WorkspaceRoot ".ai-sop/config/project-policy.json")
)
$policyErrors = @()
$policyFound = 0
foreach ($pp in $policyCandidates) {
    if (-not [string]::IsNullOrWhiteSpace($pp) -and (Test-Path -LiteralPath $pp -PathType Leaf)) {
        $policyFound++
        if (Test-Path -LiteralPath $script:AiSopProjectPolicySchemaPath -PathType Leaf) {
            $schemaCheck = Test-AiSopProjectPolicySchema -Path $pp
            if (-not $schemaCheck.Valid) {
                $policyErrors += "$pp`: $($schemaCheck.Error)"
            }
        }
    }
}
if ($policyErrors.Count -gt 0) {
    Add-Check "Project policy" $false ("Schema invalid: " + ($policyErrors -join "; "))
} elseif ($policyFound -gt 0) {
    Add-Check "Project policy" $true "valid ($policyFound layer(s))"
}

$vcsPolicy = $effectivePolicy.vcsDeliveryPolicy
$specsRelRootForVcs = Get-AiSopSpecsRelativeRoot -WorkspaceRoot $WorkspaceRoot
$hasDirectSpecsGit = Test-Path -LiteralPath (Join-Path $WorkspaceRoot ".ai-specs/.git")
$hasResolvedSpecsGit = Test-Path -LiteralPath (Join-Path $WorkspaceRoot "$specsRelRootForVcs/.git")
$hasStandaloneSpecsGit = $hasDirectSpecsGit -or $hasResolvedSpecsGit
$specsGitLabel = if ($hasDirectSpecsGit) { ".ai-specs/.git" } else { "$specsRelRootForVcs/.git" }
$hasStandaloneWsGit = Test-Path -LiteralPath (Join-Path $WorkspaceRoot ".ai-workspace/.git")
$isSoloMode = [string]$vcsPolicy.collaborationMode -cin @("solo-unreviewed", "Solo")
$isTeamMode = [string]$vcsPolicy.collaborationMode -cin @("team-reviewed", "Team")
$isSharedSpecs = [string]$vcsPolicy.aiSpecs -cin @("shared-repo", "solo-unreviewed")
$isSharedWs = [string]$vcsPolicy.aiWorkspace -cin @("shared-repo", "solo-unreviewed")
$missingTeamRepos = [System.Collections.Generic.List[string]]::new()
if ($isTeamMode) {
    if (([string]$vcsPolicy.aiWorkspace -cin @("auto-push", "local-commit-only")) -and -not $hasStandaloneWsGit) {
        $missingTeamRepos.Add(".ai-workspace/.git (aiWorkspace=$($vcsPolicy.aiWorkspace))")
    }
    if (([string]$vcsPolicy.aiSpecs -cin @("auto-push", "local-commit-only")) -and -not $hasStandaloneSpecsGit) {
        $missingTeamRepos.Add("$specsGitLabel (aiSpecs=$($vcsPolicy.aiSpecs))")
    }
}
if (-not $isSoloMode -and -not $isTeamMode) {
    Add-Check "VCS delivery policy" $false "Invalid policy: unrecognized collaborationMode='$($vcsPolicy.collaborationMode)'"
} elseif ($isSoloMode -and $hasStandaloneSpecsGit) {
    Add-Check "VCS delivery policy" $false "Inconsistent layout: collaborationMode='$($vcsPolicy.collaborationMode)' cannot coexist with standalone $specsGitLabel"
} elseif ($isSoloMode -and $hasStandaloneWsGit) {
    Add-Check "VCS delivery policy" $false "Inconsistent layout: collaborationMode='$($vcsPolicy.collaborationMode)' cannot coexist with standalone .ai-workspace/.git"
} elseif ($isSoloMode -and (-not $isSharedSpecs -or -not $isSharedWs)) {
    Add-Check "VCS delivery policy" $false "Inconsistent policy: collaborationMode='$($vcsPolicy.collaborationMode)' requires shared-repo/solo-unreviewed for aiWorkspace ('$($vcsPolicy.aiWorkspace)') and aiSpecs ('$($vcsPolicy.aiSpecs)')"
} elseif ($isSharedSpecs -and $hasStandaloneSpecsGit) {
    Add-Check "VCS delivery policy" $false "Inconsistent layout: vcsDeliveryPolicy.aiSpecs='$($vcsPolicy.aiSpecs)' cannot coexist with standalone $specsGitLabel"
} elseif ($isSharedWs -and $hasStandaloneWsGit) {
    Add-Check "VCS delivery policy" $false "Inconsistent layout: vcsDeliveryPolicy.aiWorkspace='$($vcsPolicy.aiWorkspace)' cannot coexist with standalone .ai-workspace/.git"
} elseif ($isTeamMode -and $isSharedSpecs) {
    Add-Check "VCS delivery policy" $false "Inconsistent policy: collaborationMode='$($vcsPolicy.collaborationMode)' conflicts with aiSpecs='$($vcsPolicy.aiSpecs)'"
} elseif ($isTeamMode -and $isSharedWs) {
    Add-Check "VCS delivery policy" $false "Inconsistent policy: collaborationMode='$($vcsPolicy.collaborationMode)' conflicts with aiWorkspace='$($vcsPolicy.aiWorkspace)'"
} elseif ($missingTeamRepos.Count -gt 0) {
    Add-Check "VCS delivery policy" $true ("WARN: Team mode expects standalone repo(s) not yet initialized: " + ($missingTeamRepos -join ", ") + " (Task Complete will hold back commit/push until initialized)")
} else {
    Add-Check "VCS delivery policy" $true "mode=$($vcsPolicy.collaborationMode), hostCode=$($vcsPolicy.hostCode), aiWorkspace=$($vcsPolicy.aiWorkspace), aiSpecs=$($vcsPolicy.aiSpecs)"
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
        Resolve-AiSopFeatureSpecDirectory -WorkspaceRoot $WorkspaceRoot -Feature $Feature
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

# 15. Optional L2 stack lock, manifest capability check, and stack doctor
$stackContractScript = Join-Path $PSScriptRoot "stack-contract.ps1"
$stackManifestInfo = $null
if (Test-Path -LiteralPath $stackContractScript -PathType Leaf) {
    . $stackContractScript
    $stackLockStatus = Test-AiSopStackLockCompliance -WorkspaceRoot $WorkspaceRoot
    if ($stackLockStatus.HasLock) {
        $lockDetail = $stackLockStatus.Detail
        if ($stackLockStatus.Pass) {
            $stackLockWarns = [System.Collections.Generic.List[string]]::new()
            $wsStackLockPath = Join-Path $WorkspaceRoot ".ai-workspace/ai-stack.lock.json"
            $legacyStackLockPath = Join-Path $WorkspaceRoot "tools/ai-sop/ai-stack.lock.json"
            $hasWsStackLock = Test-Path -LiteralPath $wsStackLockPath -PathType Leaf
            $hasLegacyStackLock = Test-Path -LiteralPath $legacyStackLockPath -PathType Leaf
            if ($hasWsStackLock -and $hasLegacyStackLock) {
                $stackLockWarns.Add("DUPLICATE_LOCK_FILE: using .ai-workspace/ai-stack.lock.json; remove legacy tools/ai-sop/ai-stack.lock.json to avoid host-repo lock drift")
            }
            if ($isTeamMode -and $hasStandaloneWsGit -and -not $hasWsStackLock -and $hasLegacyStackLock) {
                $stackLockWarns.Add("TEAM_LOCK_IN_HOST_REPO: .ai-workspace/.git exists under Team mode, but ai-stack.lock.json is still in tools/ai-sop/ai-stack.lock.json; move it to .ai-workspace/ai-stack.lock.json to avoid host-repo branch conflicts")
            }
            $effectiveSopInWs = $hasWsSopLock
            $effectiveStackInWs = $hasWsStackLock
            if (($hasWsSopLock -or $hasLegacySopLock) -and ($effectiveSopInWs -ne $effectiveStackInWs)) {
                $stackLockWarns.Add("SPLIT_LOCK_LOCATION: ai-sop.lock.json and ai-stack.lock.json are in different directories (.ai-workspace/ vs tools/ai-sop/); keep both locks together")
            }
            if ($isTeamMode -and (Get-Command Test-AiSopIsLocalStackSourceUrl -ErrorAction SilentlyContinue) -and (Test-AiSopIsLocalStackSourceUrl -SourceUrl $stackLockStatus.SourceUrl)) {
                $stackLockWarns.Add("STACK_LOCK_LOCAL_SOURCE: ai-stack.lock.json points to local path '$($stackLockStatus.SourceUrl)' under Team mode; switch origin to a shared Git remote URL so other machines can restore .ai-stack")
            }
            if ($stackLockWarns.Count -gt 0) {
                $lockDetail = "WARN: " + ($stackLockWarns -join " | ") + " ($lockDetail)"
            }
        }
        Add-Check "Stack Lock" $stackLockStatus.Pass $lockDetail
    }
    $stackManifestInfo = Test-AiSopStackManifest -WorkspaceRoot $WorkspaceRoot
    if ($stackManifestInfo.Present) {
        Add-Check "Stack Manifest" $stackManifestInfo.Pass $stackManifestInfo.Detail
    }
}

$stackDir = Join-Path $WorkspaceRoot ".ai-stack"
$stackManifestFailed = ($null -ne $stackManifestInfo -and $stackManifestInfo.Present -and -not $stackManifestInfo.Pass)
$stackDoctor = Join-Path $stackDir "scripts/doctor-stack.ps1"
if (-not $stackManifestFailed -and $null -ne $stackManifestInfo -and $stackManifestInfo.Present -and $stackManifestInfo.Pass -and $stackManifestInfo.Entrypoints.ContainsKey('doctor')) {
    $stackDoctor = [string]$stackManifestInfo.Entrypoints['doctor']
}
if (-not $stackManifestFailed -and (Test-Path -LiteralPath $stackDoctor -PathType Leaf)) {
    try {
        $physStackRoot = Resolve-PhysicalPathIdentity -Path $stackDir
        $physStackDoctor = Resolve-PhysicalPathIdentity -Path $stackDoctor
        $stackCmp = if ([System.OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
        $stackPrefix = $physStackRoot.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
        if (-not $physStackDoctor.StartsWith($stackPrefix, $stackCmp)) {
            Add-Check "Stack Doctor" $false "STACK_DOCTOR_PATH_ESCAPE: $stackDoctor resolves outside .ai-stack"
        } else {
            $global:LASTEXITCODE = 0
            $stackDocOut = (& $physStackDoctor -WorkspaceRoot $WorkspaceRoot 2>&1) | Out-String
            $stackDocCode = if ($null -eq $LASTEXITCODE) { 0 } else { $LASTEXITCODE }
            $stackDocOk = ($stackDocCode -eq 0)
            $stackLines = @(($stackDocOut -replace "`r`n", "`n") -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            $failLines = @($stackLines | Where-Object { $_ -match '^\[FAIL\]' })
            $warnLines = @($stackLines | Where-Object { $_ -match '^\[WARN\]' })
            $otherLines = @($stackLines | Where-Object { $_ -notmatch '^\[(FAIL|WARN)\]' })
            $orderedLines = @($failLines + $warnLines + $otherLines)
            $stackSummary = ($orderedLines -join " " -replace "\s+", " ").Trim()
            if ($stackSummary.Length -gt 600) { $stackSummary = $stackSummary.Substring(0, 600) + "..." }
            if ([string]::IsNullOrWhiteSpace($stackSummary)) { $stackSummary = if ($stackDocOk) { "PASS" } else { "exit code $stackDocCode" } }
            if ($stackDocOk -and $warnLines.Count -gt 0 -and $stackSummary -notmatch '^WARN\b') {
                $stackSummary = "WARN: $stackSummary"
            }
            Add-Check "Stack Doctor" $stackDocOk $stackSummary
        }
    } catch {
        Add-Check "Stack Doctor" $false "failed to execute doctor-stack.ps1: $($_.Exception.Message)"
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
