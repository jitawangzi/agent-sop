#requires -Version 7.0

# AI SOP unified entry point. Use this instead of remembering multiple script paths.
#
# Usage:
#   pwsh -NoProfile -File ./ai-sop.ps1 Install          # install/refresh projections + self-check
#   pwsh -NoProfile -File ./ai-sop.ps1 Doctor            # env self-check (runs even if .ai-sop missing)
#   pwsh -NoProfile -File ./ai-sop.ps1 Update            # same as Install but re-generates projections
#   pwsh -NoProfile -File ./ai-sop.ps1 Verify            # read-only verification
#   pwsh -NoProfile -File ./ai-sop.ps1 Check             # workspace syntax/schema/links/context-meta check
#   pwsh -NoProfile -File ./ai-sop.ps1 InitHost [-Stack <urlOrPath>] [-StackRef <ref>] [-CollaborationMode Team|Solo] [-Force]
#   pwsh -NoProfile -File ./ai-sop.ps1 SyncSop [-SopRef <ref>]
#   pwsh -NoProfile -File ./ai-sop.ps1 SyncStack [-StackRef <ref>]
#   pwsh -NoProfile -File ./ai-sop.ps1 Status -Feature X # feature gate/phase status
#
# New users: run 'Doctor' first (works even before .ai-sop is initialized).

[CmdletBinding()]
param(
    [Parameter(Position=0)]
    [ValidateSet("Install", "Doctor", "Update", "Verify", "Check", "InitHost", "SyncSop", "SyncStack", "Status", "Task", "Inputs", "Preflight", "Help", "")]
    [string]$Action = "Help",

    [string]$SopRef = "",
    [string]$Stack = "",
    [string]$StackRef = "",
    [ValidateSet("Team", "Solo")]
    [string]$CollaborationMode = "Team",
    [switch]$Force,
    [ValidateSet("Syntax", "Contract", "All")]
    [string]$Mode = "All",
    [switch]$SkipVerify,
    [string[]]$AllowedExternalSiblings = @(),

    [string]$Feature = "",
    [string]$SpecDirectory = "",
    [string]$Operation = 'Discover',
    [string]$TaskId,
    [ValidatePattern('^[A-Za-z0-9._:-]+$')][string]$ChildNativeSessionId,
    [ValidateRange(1,480)][int]$DelegationMinutes = 120,
    [ValidatePattern('^[A-Za-z0-9._:-]+$')][string]$NativeSessionId,
    [ValidateSet('T1','T2','T3','T4')][string]$Tier = 'T2',
    [string]$Objective,
    [string]$Agent,
    [string]$NextAction,
    [string]$Notes,
    [string]$Kind,
    [string]$Batch = 'main',
    [string]$Executable,
    [string[]]$Arguments = @(),
    [string[]]$CaseIds = @(),
    [string]$Profile,
    [ValidateRange(0,86400)][int]$TimeoutSeconds = 0,
    [switch]$ForceRecovery,
    [switch]$ConfirmTakeover,
    [string]$RunId,
    [string]$Reason,
    [string]$UserRequest,
    [string]$Documentation,
    [string]$Tests,
    [string]$Summary,
    [string]$Applicability,
    [string]$FollowUpId,
    [string]$FollowUpKind,
    [string[]]$Scope = @(),
    [string]$SourceTaskId,
    [string]$Disposition,
    [string]$Resolution,
    [switch]$Json,
    [ValidateSet('Human','JsonLines')][string]$OutputFormat = 'Human',
    [switch]$IncludeHistory,
    [switch]$RecheckHistory,
    [string]$BaselineInputsRef,
    [switch]$CaptureBaseline,
    [string[]]$JUnitReports = @(),
    [string]$CaseMap,
    [switch]$QuarantineInvalidEvidence,
    [string[]]$InputPath = @(),
    [string]$CandidatePolicy,
    [string]$TargetEnginePath,
    [switch]$ExplainOnly,
    [ValidateRange(0,200)][int]$LogTailLines=0
)

$ErrorActionPreference = "Stop"
$WorkspaceRoot = $PSScriptRoot
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}

# --- Doctor (works even if .ai-sop is not initialized) ---
function Invoke-Doctor {
    $doctorScript = Join-Path $WorkspaceRoot ".ai-sop/scripts/doctor.ps1"
    if (Test-Path -LiteralPath $doctorScript -PathType Leaf) {
        $doctorArgs = @{}
        if (-not [string]::IsNullOrWhiteSpace($Feature)) { $doctorArgs.Feature = $Feature }
        if (-not [string]::IsNullOrWhiteSpace($SpecDirectory)) { $doctorArgs.SpecDirectory = $SpecDirectory }
        & $doctorScript @doctorArgs
        exit $LASTEXITCODE
    }
    # .ai-sop not initialized — run a minimal self-check that doesn't depend on .ai-sop.
    Write-Host "=== AI SOP Doctor (minimal — .ai-sop not initialized) ===" -ForegroundColor Yellow
    $checks = [System.Collections.Generic.List[pscustomobject]]::new()
    function Add-Check { param([string]$N, [bool]$P, [string]$D) $checks.Add([pscustomobject]@{Name=$N;Pass=$P;Detail=$D}) }

    # PowerShell version
    Add-Check "PowerShell 7+" ($PSVersionTable.PSVersion.Major -ge 7) $PSVersionTable.PSVersion.ToString()

    # Git
    try {
        $g = (git --version 2>&1) | Out-String
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($g)) {
            Add-Check "Git CLI" $true $g.Trim()
        } else {
            Add-Check "Git CLI" $false "not found or exited with $LASTEXITCODE"
        }
    }
    catch { Add-Check "Git CLI" $false "not found" }

    # SVN (required only when .svn directory exists; optional for pure Git workspaces)
    $needsSvn = Test-Path -LiteralPath (Join-Path $WorkspaceRoot ".svn")
    try {
        $s = (svn --version --quiet 2>&1) | Out-String
        if (-not [string]::IsNullOrWhiteSpace($s) -and $LASTEXITCODE -eq 0) {
            $svnDetail = if ($needsSvn) { $s.Trim() } else { "$($s.Trim()) (optional)" }
            Add-Check "SVN CLI" $true $svnDetail
        } else {
            Add-Check "SVN CLI" (-not $needsSvn) $(if ($needsSvn) { "not found (required for SVN workspace)" } else { "not found (optional — Git workspace)" })
        }
    } catch {
        Add-Check "SVN CLI" (-not $needsSvn) $(if ($needsSvn) { "not found (required for SVN workspace)" } else { "not found (optional — Git workspace)" })
    }

    # 最小诊断不假定项目 Java 版本；具体版本要求由宿主构建配置决定。
    $jh = [string]$env:JAVA_HOME
    $jok = $false; $jd = "JAVA_HOME not set and java/javac not found on PATH"
    $javaBin = $null; $javacBin = $null; $usedPathFallback = $false
    if (-not [string]::IsNullOrWhiteSpace($jh) -and (Test-Path -LiteralPath $jh)) {
        $javaBin = Join-Path $jh 'bin/java'
        $javacBin = Join-Path $jh 'bin/javac'
    } else {
        $javaCmd = Get-Command java -ErrorAction SilentlyContinue
        $javacCmd = Get-Command javac -ErrorAction SilentlyContinue
        if ($null -ne $javaCmd -and $null -ne $javacCmd) {
            $javaBin = $javaCmd.Source
            $javacBin = $javacCmd.Source
            $usedPathFallback = $true
        }
    }
    if ($null -ne $javaBin -and $null -ne $javacBin) {
        try {
            $jo = (& $javaBin -version 2>&1) | Out-String
            $javaExit = $LASTEXITCODE
            $co = (& $javacBin -version 2>&1) | Out-String
            $jok = ($javaExit -eq 0 -and $LASTEXITCODE -eq 0)
            $verDetail = (($jo.Trim() -replace '\s+', ' ') + "; " + ($co.Trim() -replace '\s+', ' '))
            $jd = if ($usedPathFallback) { "WARN: JAVA_HOME unset; using PATH ($verDetail)" } else { $verDetail }
        }
        catch { $jd = "java not runnable: $_" }
    }
    if (
        (Test-Path (Join-Path $WorkspaceRoot 'pom.xml')) -or
        (Test-Path (Join-Path $WorkspaceRoot 'build.gradle')) -or
        (Test-Path (Join-Path $WorkspaceRoot 'build.gradle.kts')) -or
        (Test-Path (Join-Path $WorkspaceRoot 'settings.gradle')) -or
        (Test-Path (Join-Path $WorkspaceRoot 'settings.gradle.kts')) -or
        (Test-Path (Join-Path $WorkspaceRoot 'gradlew.bat')) -or
        (Test-Path (Join-Path $WorkspaceRoot 'gradlew'))
    ) {
        Add-Check "JDK Toolchain" $jok $jd
    }

    # SOP engine init
    $disp = Join-Path $WorkspaceRoot ".ai-sop/scripts/hook-dispatcher.ps1"
    Add-Check "SOP engine" (Test-Path -LiteralPath $disp -PathType Leaf) $disp

    # Hook injection
    $ah = Join-Path $WorkspaceRoot ".agents/hooks.json"
    $cs = Join-Path $WorkspaceRoot ".claude/settings.json"
    Add-Check "Hook injected" ((Test-Path -LiteralPath $ah) -or (Test-Path -LiteralPath $cs)) ".agents/hooks.json or .claude/settings.json"

    # Lock file (.ai-workspace/ai-sop.lock.json preferred under Team mode, else tools/ai-sop/ai-sop.lock.json)
    $wsLock = Join-Path $WorkspaceRoot ".ai-workspace/ai-sop.lock.json"
    $legacyLock = Join-Path $WorkspaceRoot "tools/ai-sop/ai-sop.lock.json"
    $hasWsLock = Test-Path -LiteralPath $wsLock -PathType Leaf
    $hasLegacyLock = Test-Path -LiteralPath $legacyLock -PathType Leaf
    $lock = if ($hasWsLock) { $wsLock } else { $legacyLock }
    $lockDetail = if ($hasWsLock -and $hasLegacyLock) {
        "WARN: DUPLICATE_LOCK_FILE: using .ai-workspace/ai-sop.lock.json; remove legacy tools/ai-sop/ai-sop.lock.json"
    } else {
        $lock
    }
    Add-Check "Lock file" ($hasWsLock -or $hasLegacyLock) $lockDetail

    # Report
    $pc = @($checks | Where-Object { $_.Pass }).Count
    foreach ($r in $checks) { $m = if ($r.Pass) {"✅"} else {"❌"}; Write-Host ("{0} {1,-22} {2}" -f $m,$r.Name,$r.Detail) }
    Write-Host ""
    $c = if ($pc -eq $checks.Count) {"Green"} else {"Yellow"}
    Write-Host ("{0}/{1} checks passed" -f $pc,$checks.Count) -ForegroundColor $c
    if ($pc -lt $checks.Count) { Write-Host "Fix failing checks, then run: pwsh -NoProfile -File ./ai-sop.ps1 Install" -ForegroundColor Cyan }
    if ($pc -eq $checks.Count) { exit 0 } else { exit 1 }
}

# --- Status (feature gate + phase) ---
function Invoke-Status {
    param([string]$FeatureName, [string]$SpecDir)
    $statusArgs = @{ Operation='Status'; WorkspacePath=$WorkspaceRoot; Json=$Json; OutputFormat=$OutputFormat; IncludeHistory=$IncludeHistory; RecheckHistory=$RecheckHistory; LogTailLines=$LogTailLines }
    if ($FeatureName) { $statusArgs.Feature=$FeatureName }
    if ($SpecDir) { $statusArgs.SpecDirectory=$SpecDir }
    if ($TaskId) { $statusArgs.TaskId=$TaskId }
    & (Join-Path $WorkspaceRoot '.ai-sop/scripts/workflow-task.ps1') @statusArgs
    exit $LASTEXITCODE
}

function Invoke-Installer {
    param([string]$Mode)  # Install / Update / Verify
    $installerAction = if ($Mode -eq "Verify") { "Verify" } else { "Install" }
    $installer = Join-Path $WorkspaceRoot "tools/ai-sop/install-ai-sop.ps1"
    if (-not (Test-Path -LiteralPath $installer -PathType Leaf)) {
        $fallback = Join-Path $WorkspaceRoot ".ai-sop/distribution/bootstrap/install-ai-sop.ps1"
        if (Test-Path -LiteralPath $fallback -PathType Leaf) {
            $installer = $fallback
        } else {
            Write-Host "Installer not found: $installer" -ForegroundColor Red
            Write-Host "This directory may not be an AI SOP workspace root." -ForegroundColor Red
            exit 1
        }
    }
    # Initialize .ai-sop submodule if missing (fresh clone/checkout), scoped strictly to .ai-sop when declared in .gitmodules.
    $sopDir = Join-Path $WorkspaceRoot ".ai-sop"
    $dispExists = Test-Path -LiteralPath (Join-Path $sopDir "scripts/hook-dispatcher.ps1") -PathType Leaf
    if (-not $dispExists -and $installerAction -ne 'Verify') {
        if (Test-Path -LiteralPath (Join-Path $WorkspaceRoot ".git")) {
            $gitmodulesPath = Join-Path $WorkspaceRoot ".gitmodules"
            $hasAiSopSubmodule = (Test-Path -LiteralPath $gitmodulesPath -PathType Leaf) -and (([System.IO.File]::ReadAllText($gitmodulesPath)) -match '(?m)^\s*path\s*=\s*\.ai-sop\s*$')
            if ($hasAiSopSubmodule) {
                # Git workspace with .ai-sop submodule: init only .ai-sop so unrelated submodules never block install.
                Write-Host "Initializing .ai-sop submodule..." -ForegroundColor Cyan
                & git -C $WorkspaceRoot submodule update --init --recursive -- .ai-sop 2>&1 | ForEach-Object { Write-Host $_ }
                if ($LASTEXITCODE -ne 0) {
                    Write-Host "git submodule update failed. Try: git submodule update --init --recursive -- .ai-sop" -ForegroundColor Red
                    exit 1
                }
            } else {
                Write-Host "No .ai-sop submodule in .gitmodules — delegating to lock-pinned installer bootstrap..." -ForegroundColor Cyan
            }
        } else {
            # No .git — could be SVN checkout or pure SVN workspace.
            # Don't exit! Delegate to installer which will use -Mode Auto -> Svn
            # and clone the SOP repo via lock's sourceUrl+commit.
            Write-Host "No .ai-sop and no .git — attempting Svn install (clone from lock sourceUrl)..." -ForegroundColor Yellow
        }
    }
    & $installer -Mode Auto -Action $installerAction -WorkspaceRoot $WorkspaceRoot
    $code = $LASTEXITCODE
    if ($null -eq $code) { $code = 0 }
    # Run Doctor after Install (help says 'install + self-check').
    if ($installerAction -eq "Install" -and $code -eq 0) {
        $postDoctor = Join-Path $WorkspaceRoot ".ai-sop/scripts/doctor.ps1"
        if (Test-Path -LiteralPath $postDoctor -PathType Leaf) {
            Write-Host ""
            Write-Host "=== Post-install self-check ===" -ForegroundColor Cyan
            & $postDoctor
            $code = $LASTEXITCODE
            if ($null -eq $code) { $code = 0 }
        }
        if ($code -eq 0) {
            Write-Host ""
            Write-Host "==================================================================" -ForegroundColor Green
            Write-Host "  ✅ AI SOP 安装完成。" -ForegroundColor Green
            Write-Host "  👉 下一步：在你的 AI 工具中输入 ""开发新功能 <FeatureName>"" 开始任务。" -ForegroundColor Cyan
            Write-Host "  📖 完整手册：.ai-sop/SUPERPOWERS_MANUAL.md" -ForegroundColor Gray
            Write-Host "  🩺 环境自检：pwsh -NoProfile -File ./ai-sop.ps1 Doctor" -ForegroundColor Gray
            Write-Host "==================================================================" -ForegroundColor Green
            Write-Host ""
        }
    }
    exit $code
}

# --- Refresh 3-layer projections (.ai-sop -> .ai-stack -> .ai-workspace) ---
function Invoke-RefreshThreeLayerProjections {
    $sopRoot = Join-Path $WorkspaceRoot ".ai-sop"
    $coreScript = Join-Path $sopRoot "distribution/install-ai-sop-core.ps1"
    $manifestPath = Join-Path $sopRoot "distribution/project-manifest.json"
    if (-not (Test-Path -LiteralPath $coreScript -PathType Leaf) -or -not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
        throw "AI_SOP_ENGINE_INCOMPLETE: .ai-sop/distribution/install-ai-sop-core.ps1 or project-manifest.json missing."
    }
    . $coreScript
    $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
    $changed = Invoke-AiSopGenerateProjections -WorkspaceRoot $WorkspaceRoot -Manifest $manifest -SopRoot $sopRoot
    Write-Host ("Refreshed 3-layer projections ({0} item(s))." -f @($changed).Count) -ForegroundColor Cyan
}

# --- InitHost ---
function Invoke-InitHost {
    if (-not [string]::IsNullOrWhiteSpace($StackRef)) {
        $StackRef = $StackRef.Trim()
        if ($StackRef.StartsWith('-')) {
            Write-Host "InitHost failed: STACK_REF_INVALID: -StackRef '$StackRef' cannot start with '-'." -ForegroundColor Red
            exit 1
        }
    }
    $sopRoot = Join-Path $WorkspaceRoot ".ai-sop"
    $genericInit = Join-Path $sopRoot "scripts/init-host-generic.ps1"
    if (-not (Test-Path -LiteralPath $genericInit -PathType Leaf)) {
        Write-Host "InitHost requires .ai-sop/scripts/init-host-generic.ps1. Run './ai-sop.ps1 Install' first." -ForegroundColor Red
        exit 1
    }
    . (Join-Path $sopRoot "scripts/path-identity.ps1")
    $stackContractPath = Join-Path $sopRoot "scripts/stack-contract.ps1"
    if (Test-Path -LiteralPath $stackContractPath -PathType Leaf) {
        . $stackContractPath
    }
    $wsPhys = Resolve-PhysicalPathIdentity -Path $WorkspaceRoot
    $stackDir = Join-Path $wsPhys ".ai-stack"
    $stackAlreadyExists = Test-Path -LiteralPath $stackDir
    $removeDirForce = {
        param([string]$TargetPath)
        if (-not [string]::IsNullOrWhiteSpace($TargetPath) -and (Test-Path -LiteralPath $TargetPath)) {
            Get-ChildItem -LiteralPath $TargetPath -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object { try { $_.Attributes = 'Normal' } catch {} }
            Remove-Item -LiteralPath $TargetPath -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    $needCloneToStaging = $false
    $willReplaceExisting = $false
    $initStackState = @{
        StagingDir   = $null
        BackupDir    = $null
        CreatedFresh = $false
        SwitchedRef  = $false
        OrigBranch   = ""
        OrigAttached = $false
        OrigHead     = ""
    }

    $rollbackInitStack = {
        param([switch]$RefreshProjections)
        & $removeDirForce $initStackState.StagingDir
        $initStackState.StagingDir = $null
        if (-not [string]::IsNullOrWhiteSpace($initStackState.BackupDir) -and (Test-Path -LiteralPath $initStackState.BackupDir)) {
            Write-Host "Rolling back .ai-stack to previous installation..." -ForegroundColor Yellow
            & $removeDirForce $stackDir
            Move-Item -LiteralPath $initStackState.BackupDir -Destination $stackDir -Force
            $initStackState.BackupDir = $null
            if ($RefreshProjections) { try { Invoke-RefreshThreeLayerProjections } catch {} }
        } elseif ($initStackState.CreatedFresh) {
            Write-Host "Cleaning up newly staged .ai-stack after InitHost failure..." -ForegroundColor Yellow
            & $removeDirForce $stackDir
            $initStackState.CreatedFresh = $false
        } elseif ($initStackState.SwitchedRef -and -not [string]::IsNullOrWhiteSpace($initStackState.OrigHead)) {
            Write-Host "Rolling back .ai-stack to pre-InitHost state ($($initStackState.OrigHead.Substring(0, [Math]::Min(7, $initStackState.OrigHead.Length))))..." -ForegroundColor Yellow
            if ($initStackState.OrigAttached) {
                & git -C $stackDir checkout --quiet $initStackState.OrigBranch 2>&1 | Out-Null
                & git -C $stackDir reset --hard --quiet $initStackState.OrigHead 2>&1 | Out-Null
            } else {
                & git -C $stackDir checkout --quiet $initStackState.OrigHead 2>&1 | Out-Null
            }
            $initStackState.SwitchedRef = $false
            if ($RefreshProjections) { try { Invoke-RefreshThreeLayerProjections } catch {} }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($Stack)) {
        $hasAiStackSubmodule = $false
        $gitmodulesPath = Join-Path $wsPhys ".gitmodules"
        if (Test-Path -LiteralPath $gitmodulesPath -PathType Leaf) {
            $gmText = [System.IO.File]::ReadAllText($gitmodulesPath)
            if ($gmText -match '(?m)^\s*path\s*=\s*\.ai-stack\s*$') {
                $hasAiStackSubmodule = $true
            }
        }
        if ($stackAlreadyExists) {
            if ($Force) {
                if ($hasAiStackSubmodule) {
                    Write-Host "STACK_SUBMODULE_PROTECTED: .ai-stack is registered as a Git submodule in .gitmodules; refuse to delete it with -Force. Update the submodule via git instead." -ForegroundColor Red
                    exit 1
                }
                $needCloneToStaging = $true
                $willReplaceExisting = $true
            } else {
                # Verify existing .ai-stack origin URL matches requested -Stack to prevent silent mismatch.
                if (Test-Path -LiteralPath (Join-Path $stackDir ".git")) {
                    $existingOrigin = (& git -C $stackDir remote get-url origin 2>$null | Out-String).Trim()
                    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($existingOrigin)) {
                        Write-Host "STACK_ORIGIN_MISMATCH: existing .ai-stack has no 'origin' remote to match requested -Stack '$Stack'. Pass -Force to replace .ai-stack." -ForegroundColor Red
                        exit 1
                    }
                    $normUrl = {
                        param([string]$u)
                        $t = $u.Trim()
                        if (-not [System.IO.Path]::IsPathRooted($t) -and $t -notmatch '^[a-zA-Z][a-zA-Z0-9+.-]*://|^\S+@\S+:') {
                            $wsRel = Join-Path $wsPhys $t
                            if (Test-Path -LiteralPath $wsRel) { $t = $wsRel }
                        }
                        if (Test-Path -LiteralPath $t) {
                            try { $t = Resolve-PhysicalPathIdentity -Path $t } catch { $t = [System.IO.Path]::GetFullPath($t) }
                        }
                        $t = ($t -replace '\\', '/').TrimEnd('/')
                        if ($t.EndsWith('.git', [System.StringComparison]::OrdinalIgnoreCase)) {
                            $t = $t.Substring(0, $t.Length - 4)
                        }
                        return $t
                    }
                    $normExisting = & $normUrl $existingOrigin
                    $normRequested = & $normUrl $Stack
                    $urlCmp = if ([System.OperatingSystem]::IsWindows()) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
                    if (-not $normExisting.Equals($normRequested, $urlCmp)) {
                        Write-Host "STACK_ORIGIN_MISMATCH: existing .ai-stack origin '$existingOrigin' differs from requested -Stack '$Stack'. Pass -Force to replace .ai-stack." -ForegroundColor Red
                        exit 1
                    }
                } else {
                    Write-Host "STACK_NOT_GIT_REPO: existing .ai-stack is not a Git repository; cannot verify requested -Stack '$Stack'. Pass -Force to replace .ai-stack." -ForegroundColor Red
                    exit 1
                }
            }
        } else {
            $needCloneToStaging = $true
        }

        if ($needCloneToStaging) {
            $initStackState.StagingDir = Join-Path $wsPhys (".ai-stack.staging." + [guid]::NewGuid().ToString("N").Substring(0, 8))
            Write-Host "Cloning stack layer from '$Stack' into staging directory..." -ForegroundColor Cyan
            & git clone $Stack $initStackState.StagingDir 2>&1 | ForEach-Object { Write-Host $_ }
            if ($LASTEXITCODE -ne 0) {
                & $removeDirForce $initStackState.StagingDir
                $initStackState.StagingDir = $null
                Write-Host "InitHost failed: git clone of stack '$Stack' exited with $LASTEXITCODE." -ForegroundColor Red
                exit 1
            }
            if (-not [string]::IsNullOrWhiteSpace($StackRef)) {
                & git -C $initStackState.StagingDir checkout $StackRef 2>&1 | ForEach-Object { Write-Host $_ }
                if ($LASTEXITCODE -ne 0) {
                    & $removeDirForce $initStackState.StagingDir
                    $initStackState.StagingDir = $null
                    Write-Host "InitHost failed: git checkout '$StackRef' in staged .ai-stack exited with $LASTEXITCODE." -ForegroundColor Red
                    exit 1
                }
            }
            if (Get-Command Test-AiSopStackManifest -ErrorAction SilentlyContinue) {
                $stagedManifestCheck = Test-AiSopStackManifest -WorkspaceRoot $wsPhys -StackRoot $initStackState.StagingDir
                if ($stagedManifestCheck.Present -and -not $stagedManifestCheck.Pass) {
                    & $removeDirForce $initStackState.StagingDir
                    $initStackState.StagingDir = $null
                    Write-Host "InitHost failed: $($stagedManifestCheck.Detail)" -ForegroundColor Red
                    exit 1
                }
            }
            if ($willReplaceExisting) {
                $initStackState.BackupDir = Join-Path $wsPhys (".ai-stack.backup." + [guid]::NewGuid().ToString("N").Substring(0, 8))
                Move-Item -LiteralPath $stackDir -Destination $initStackState.BackupDir -Force
            } else {
                $initStackState.CreatedFresh = $true
            }
            try {
                Move-Item -LiteralPath $initStackState.StagingDir -Destination $stackDir -Force
                $initStackState.StagingDir = $null
            } catch {
                & $rollbackInitStack
                Write-Host "InitHost failed while activating staged .ai-stack: $($_.Exception.Message)" -ForegroundColor Red
                exit 1
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($StackRef) -and -not $needCloneToStaging) {
        if (-not (Test-Path -LiteralPath $stackDir -PathType Container)) {
            Write-Host "STACK_MISSING: -StackRef '$StackRef' requires -Stack <urlOrPath> or an existing .ai-stack Git repository." -ForegroundColor Red
            exit 1
        }
        if (-not (Test-Path -LiteralPath (Join-Path $stackDir ".git"))) {
            Write-Host "STACK_NOT_GIT_REPO: existing .ai-stack is not a git repository; remove it or re-run InitHost with -Force." -ForegroundColor Red
            exit 1
        }
        $porcelain = (& git -C $stackDir status --porcelain 2>&1) | Out-String
        if ($LASTEXITCODE -ne 0) {
            Write-Host "InitHost failed: unable to inspect existing .ai-stack git status." -ForegroundColor Red
            exit 1
        }
        if (-not [string]::IsNullOrWhiteSpace($porcelain)) {
            Write-Host "STACK_DIRTY: existing .ai-stack has uncommitted changes; clean local edits or use -Force / SyncStack -StackRef '$StackRef'." -ForegroundColor Red
            exit 1
        }
        $initStackState.OrigBranch = ((& git -C $stackDir symbolic-ref --short -q HEAD 2>$null) | Out-String).Trim()
        $initStackState.OrigAttached = ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($initStackState.OrigBranch))
        $initStackState.OrigHead = ((& git -C $stackDir rev-parse HEAD 2>$null) | Out-String).Trim()

        $remotes = (& git -C $stackDir remote 2>&1) | Out-String
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($remotes)) {
            & git -C $stackDir fetch --all --tags --prune 2>&1 | ForEach-Object { Write-Host $_ }
            if ($LASTEXITCODE -ne 0) {
                Write-Host "InitHost failed: git fetch in existing .ai-stack exited with $LASTEXITCODE." -ForegroundColor Red
                exit 1
            }
        }
        & git -C $stackDir checkout $StackRef 2>&1 | ForEach-Object { Write-Host $_ }
        if ($LASTEXITCODE -ne 0) {
            Write-Host "InitHost failed: git checkout '$StackRef' in .ai-stack exited with $LASTEXITCODE." -ForegroundColor Red
            exit 1
        }
        $initStackState.SwitchedRef = $true
    }

    # Validate .ai-stack/stack.json, run scaffolding, refresh projections, and write lock atomically.
    # Any terminating error or non-zero exit triggers $rollbackInitStack so .ai-stack.backup.* is never orphaned.
    $projectionsAttempted = $false
    try {
        $stackInitCandidates = [System.Collections.Generic.List[string]]::new()
        if (Get-Command Test-AiSopStackManifest -ErrorAction SilentlyContinue) {
            $stackManifestCheck = Test-AiSopStackManifest -WorkspaceRoot $wsPhys
            if ($stackManifestCheck.Present -and -not $stackManifestCheck.Pass) {
                Write-Host "InitHost failed: $($stackManifestCheck.Detail)" -ForegroundColor Red
                & $rollbackInitStack
                exit 1
            }
            if ($stackManifestCheck.Present -and $stackManifestCheck.Pass -and $stackManifestCheck.Entrypoints.ContainsKey('initHost')) {
                $stackInitCandidates.Add([string]$stackManifestCheck.Entrypoints['initHost'])
            }
        }

        $stackInitCandidates.Add((Join-Path $wsPhys ".ai-stack/scripts/init-host.ps1"))
        $stackInit = $null
        foreach ($candidate in $stackInitCandidates) {
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                $stackInit = $candidate
                break
            }
        }

        $stackInitRan = $false
        if (-not [string]::IsNullOrWhiteSpace($stackInit)) {
            $physStackRoot = Resolve-PhysicalPathIdentity -Path (Join-Path $wsPhys ".ai-stack")
            $physStackInit = Resolve-PhysicalPathIdentity -Path $stackInit
            $cmp = if ([System.OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
            $stackPrefix = $physStackRoot.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
            if (-not $physStackInit.StartsWith($stackPrefix, $cmp)) {
                Write-Host "InitHost failed: STACK_INIT_PATH_ESCAPE ($stackInit resolves outside .ai-stack)." -ForegroundColor Red
                & $rollbackInitStack
                exit 1
            }
            $global:LASTEXITCODE = 0
            & $physStackInit -WorkspaceRoot $wsPhys -CollaborationMode $CollaborationMode -Force:$Force
            if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) {
                $initCode = $LASTEXITCODE
                & $rollbackInitStack
                exit $initCode
            }
            $stackInitRan = $true
        }

        # Backfill missing generic files and .gitignore idempotently; do not overwrite stack-generated templates.
        $global:LASTEXITCODE = 0
        & $genericInit -WorkspaceRoot $wsPhys -CollaborationMode $CollaborationMode -Force:($Force -and -not $stackInitRan) -CleanSoloGitignore:($Force -and $CollaborationMode -eq 'Solo') -CleanModeGitignore:$Force
        if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) {
            $genCode = $LASTEXITCODE
            & $rollbackInitStack
            exit $genCode
        }

        $projectionsAttempted = $true
        Invoke-RefreshThreeLayerProjections

        # Only commit ai-stack.lock.json and discard backup after scaffolding and 3-layer projections succeed.
        if ((Get-Command Write-AiSopStackLock -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath (Join-Path $stackDir ".git"))) {
            $writtenLock = Write-AiSopStackLock -WorkspaceRoot $wsPhys -FallbackSourceUrl $Stack
            if ($writtenLock) {
                $relLock = [System.IO.Path]::GetRelativePath($wsPhys, $writtenLock).Replace('\', '/')
                Write-Host "Updated stack lock: $relLock" -ForegroundColor Cyan
            }
        }
        & $removeDirForce $initStackState.BackupDir
        $initStackState.BackupDir = $null
    } catch {
        Write-Host "InitHost failed: $($_.Exception.Message)" -ForegroundColor Red
        & $rollbackInitStack -RefreshProjections:$projectionsAttempted
        exit 1
    }

    $postDoctor = Join-Path $wsPhys ".ai-sop/scripts/doctor.ps1"
    $docCode = 0
    if (Test-Path -LiteralPath $postDoctor -PathType Leaf) {
        Write-Host ""
        Write-Host "=== Post-InitHost self-check ===" -ForegroundColor Cyan
        & $postDoctor
        $docCode = $LASTEXITCODE
        if ($null -eq $docCode) { $docCode = 0 }
    }
    if ($docCode -ne 0) {
        Write-Host "InitHost completed scaffolding, but Doctor self-check reported failures (exit $docCode)." -ForegroundColor Red
        exit $docCode
    }
    Write-Host "InitHost completed (CollaborationMode=$CollaborationMode)." -ForegroundColor Green
    exit 0
}

# --- SyncStack ---
function Invoke-SyncStack {
    $sopRoot = Join-Path $WorkspaceRoot ".ai-sop"
    $stackDir = Join-Path $WorkspaceRoot ".ai-stack"
    if (-not (Test-Path -LiteralPath (Join-Path $stackDir ".git"))) {
        Write-Host "SyncStack failed: .ai-stack is not initialized as a Git repository. Run './ai-sop.ps1 InitHost -Stack <urlOrPath>' first." -ForegroundColor Red
        exit 1
    }

    # Verify .ai-stack working tree is clean
    $porcelain = (& git -C $stackDir status --porcelain 2>&1) | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Host "SyncStack failed: unable to inspect .ai-stack git status." -ForegroundColor Red
        exit 1
    }
    if (-not [string]::IsNullOrWhiteSpace($porcelain)) {
        Write-Host "STACK_DIRTY: .ai-stack has uncommitted changes; clean or discard local edits before SyncStack." -ForegroundColor Red
        exit 1
    }

    # Record pre-sync state so failed pull or incompatible stack.json can be rolled back cleanly
    $origBranch = ((& git -C $stackDir symbolic-ref --short -q HEAD 2>$null) | Out-String).Trim()
    $origWasAttached = ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($origBranch))
    $origHead = ((& git -C $stackDir rev-parse HEAD 2>$null) | Out-String).Trim()
    $rollbackStack = {
        if (-not [string]::IsNullOrWhiteSpace($origHead)) {
            Write-Host "Rolling back .ai-stack to pre-sync state ($($origHead.Substring(0, [Math]::Min(7, $origHead.Length))))..." -ForegroundColor Yellow
            if ($origWasAttached) {
                & git -C $stackDir checkout --quiet $origBranch 2>&1 | Out-Null
                & git -C $stackDir reset --hard --quiet $origHead 2>&1 | Out-Null
            } else {
                & git -C $stackDir checkout --quiet $origHead 2>&1 | Out-Null
            }
        }
    }

    # Fetch from remotes when configured
    $remotes = (& git -C $stackDir remote 2>&1) | Out-String
    if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($remotes)) {
        & git -C $stackDir fetch --all --tags --prune 2>&1 | ForEach-Object { Write-Host $_ }
        if ($LASTEXITCODE -ne 0) {
            Write-Host "SyncStack failed: git fetch in .ai-stack exited with $LASTEXITCODE." -ForegroundColor Red
            exit 1
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($StackRef)) {
        $StackRef = $StackRef.Trim()
        if ($StackRef.StartsWith('-')) {
            Write-Host "SyncStack failed: STACK_REF_INVALID: -StackRef '$StackRef' cannot start with '-'." -ForegroundColor Red
            exit 1
        }
        & git -C $stackDir checkout $StackRef 2>&1 | ForEach-Object { Write-Host $_ }
        if ($LASTEXITCODE -ne 0) {
            Write-Host "SyncStack failed: git checkout '$StackRef' in .ai-stack exited with $LASTEXITCODE." -ForegroundColor Red
            exit 1
        }
    }

    # Gracefully handle detached HEAD vs attached branch
    $null = & git -C $stackDir symbolic-ref -q HEAD 2>&1
    $isAttached = ($LASTEXITCODE -eq 0)
    if ($isAttached) {
        $null = & git -C $stackDir rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>&1
        if ($LASTEXITCODE -eq 0) {
            & git -C $stackDir pull --ff-only 2>&1 | ForEach-Object { Write-Host $_ }
            if ($LASTEXITCODE -ne 0) {
                Write-Host "SyncStack failed: git pull --ff-only in .ai-stack exited with $LASTEXITCODE." -ForegroundColor Red
                & $rollbackStack
                exit 1
            }
        } else {
            Write-Host "SyncStack: .ai-stack branch has no upstream tracking branch; keeping current HEAD." -ForegroundColor Yellow
        }
    } else {
        $headSha = ((& git -C $stackDir rev-parse --short HEAD 2>&1) | Out-String).Trim()
        if (-not [string]::IsNullOrWhiteSpace($StackRef)) {
            Write-Host "SyncStack: .ai-stack checked out requested ref '$StackRef' ($headSha, detached HEAD); refreshing projections and lock." -ForegroundColor Cyan
        } else {
            $upstreamHint = ""
            foreach ($candRef in @('refs/remotes/origin/HEAD', 'refs/remotes/origin/main', 'refs/remotes/origin/master')) {
                $candSha = ((& git -C $stackDir rev-parse --short $candRef 2>$null) | Out-String).Trim()
                if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($candSha)) {
                    if ($candSha -ne $headSha) {
                        $upstreamHint = " Upstream ($($candRef -replace '^refs/remotes/', '')) is at $candSha."
                    }
                    break
                }
            }
            Write-Host "SyncStack: .ai-stack is pinned in detached HEAD state ($headSha); skipping git pull and refreshing projections only.$upstreamHint To upgrade to a branch/tag, run './ai-sop.ps1 SyncStack -StackRef <branch|tag|commit>' (e.g. -StackRef main)." -ForegroundColor Yellow
        }
    }

    $stackContractPath = Join-Path $sopRoot "scripts/stack-contract.ps1"
    $hasStackContract = Test-Path -LiteralPath $stackContractPath -PathType Leaf
    if ($hasStackContract) {
        . $stackContractPath
        $stackManifestCheck = Test-AiSopStackManifest -WorkspaceRoot $WorkspaceRoot
        if ($stackManifestCheck.Present -and -not $stackManifestCheck.Pass) {
            Write-Host "SyncStack failed: $($stackManifestCheck.Detail)" -ForegroundColor Red
            & $rollbackStack
            exit 1
        }
    }

    try {
        Invoke-RefreshThreeLayerProjections
    } catch {
        Write-Host "SyncStack failed during 3-layer projection refresh: $($_.Exception.Message)" -ForegroundColor Red
        & $rollbackStack
        try { Invoke-RefreshThreeLayerProjections } catch {}
        exit 1
    }

    if ($hasStackContract) {
        $writtenLock = Write-AiSopStackLock -WorkspaceRoot $WorkspaceRoot
        if ($writtenLock) {
            $relLock = [System.IO.Path]::GetRelativePath($WorkspaceRoot, $writtenLock).Replace('\', '/')
            Write-Host "Updated stack lock: $relLock" -ForegroundColor Cyan
        }
    }

    $postSyncDoctor = Join-Path $sopRoot "scripts/doctor.ps1"
    $wsContextDir = Join-Path $WorkspaceRoot ".ai-workspace/context"
    $hasSopLockFile = (Test-Path -LiteralPath (Join-Path $WorkspaceRoot ".ai-workspace/ai-sop.lock.json") -PathType Leaf) -or
        (Test-Path -LiteralPath (Join-Path $WorkspaceRoot "tools/ai-sop/ai-sop.lock.json") -PathType Leaf)
    if ((Test-Path -LiteralPath $postSyncDoctor -PathType Leaf) -and (Test-Path -LiteralPath $wsContextDir -PathType Container) -and $hasSopLockFile) {
        Write-Host ""
        Write-Host "=== Post-SyncStack self-check ===" -ForegroundColor Cyan
        $global:LASTEXITCODE = 0
        & $postSyncDoctor
        $syncDocCode = if ($null -eq $LASTEXITCODE) { 0 } else { $LASTEXITCODE }
        if ($syncDocCode -ne 0) {
            Write-Host "SyncStack updated projections and lock, but Doctor self-check reported failures (exit $syncDocCode)." -ForegroundColor Red
            exit $syncDocCode
        }
    }

    Write-Host "SyncStack completed." -ForegroundColor Green
    exit 0
}

# --- SyncSop ---
function Invoke-SyncSop {
    if (-not [string]::IsNullOrWhiteSpace($SopRef)) {
        $SopRef = $SopRef.Trim()
        if ($SopRef.StartsWith('-')) {
            Write-Host "SyncSop failed: SOP_REF_INVALID: -SopRef '$SopRef' cannot start with '-'." -ForegroundColor Red
            exit 1
        }
    }

    $sopRoot = Join-Path $WorkspaceRoot ".ai-sop"
    if (-not (Test-Path -LiteralPath (Join-Path $sopRoot ".git"))) {
        Write-Host "SyncSop failed: .ai-sop is not initialized as a Git repository. Run './ai-sop.ps1 Install' first." -ForegroundColor Red
        exit 1
    }

    # Verify .ai-sop working tree is clean
    $porcelain = (& git -C $sopRoot status --porcelain 2>&1) | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-Host "SyncSop failed: unable to inspect .ai-sop git status." -ForegroundColor Red
        exit 1
    }
    if (-not [string]::IsNullOrWhiteSpace($porcelain)) {
        Write-Host "SOP_DIRTY: .ai-sop has uncommitted changes; clean or discard local edits before SyncSop." -ForegroundColor Red
        exit 1
    }

    $gitmodulesPath = Join-Path $WorkspaceRoot ".gitmodules"
    if ((Test-Path -LiteralPath $gitmodulesPath -PathType Leaf) -and (([System.IO.File]::ReadAllText($gitmodulesPath)) -match '(?m)^\s*path\s*=\s*\.ai-sop\s*$')) {
        Write-Host "NOTE: .ai-sop is registered as a Git submodule in .gitmodules; updating it will also change the host gitlink. To keep the host repo clean across branches/worktrees, migrate .ai-sop to a gitignored clone and store locks under .ai-workspace/." -ForegroundColor Yellow
    }

    $coreScript = Join-Path $sopRoot "distribution/install-ai-sop-core.ps1"
    if (-not (Test-Path -LiteralPath $coreScript -PathType Leaf)) {
        Write-Host "SyncSop failed: missing .ai-sop/distribution/install-ai-sop-core.ps1." -ForegroundColor Red
        exit 1
    }
    . $coreScript

    $wsPhys = Resolve-PhysicalPathIdentity -Path $WorkspaceRoot
    $origBranch = ((& git -C $sopRoot symbolic-ref --short -q HEAD 2>$null) | Out-String).Trim()
    $origWasAttached = ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($origBranch))
    $origHead = ((& git -C $sopRoot rev-parse HEAD 2>$null) | Out-String).Trim()
    $lockTargetPath = Resolve-AiSopLockPath -WorkspaceRoot $wsPhys
    $wsLockCandidate = Join-Path $wsPhys ".ai-workspace/ai-sop.lock.json"
    $pathCmp = if ([System.OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $lockTargetIsWorkspaceHosted = ([System.IO.Path]::GetFullPath($lockTargetPath)).Equals([System.IO.Path]::GetFullPath($wsLockCandidate), $pathCmp)
    $hadPrevLock = Test-Path -LiteralPath $lockTargetPath -PathType Leaf
    $prevLockBytes = if ($hadPrevLock) { [System.IO.File]::ReadAllBytes($lockTargetPath) } else { $null }
    $prevSourceUrl = ""
    if ($hadPrevLock) {
        try {
            $prevLockObj = [System.IO.File]::ReadAllText($lockTargetPath) | ConvertFrom-Json
            if ($prevLockObj.PSObject.Properties['sourceUrl'] -and -not [string]::IsNullOrWhiteSpace([string]$prevLockObj.sourceUrl)) {
                $prevSourceUrl = ([string]$prevLockObj.sourceUrl).Trim()
            }
        } catch {}
    }
    $lockWritten = $false
    $projectionsTouched = $false

    $rollbackSop = {
        if (-not [string]::IsNullOrWhiteSpace($origHead)) {
            Write-Host "Rolling back .ai-sop to pre-sync state ($($origHead.Substring(0, [Math]::Min(7, $origHead.Length))))..." -ForegroundColor Yellow
            if ($origWasAttached) {
                & git -C $sopRoot checkout --quiet $origBranch 2>&1 | Out-Null
                & git -C $sopRoot reset --hard --quiet $origHead 2>&1 | Out-Null
            } else {
                & git -C $sopRoot checkout --quiet $origHead 2>&1 | Out-Null
            }
        }
        if ($lockWritten) {
            if ($hadPrevLock -and $null -ne $prevLockBytes) {
                [System.IO.File]::WriteAllBytes($lockTargetPath, $prevLockBytes)
            } elseif (Test-Path -LiteralPath $lockTargetPath -PathType Leaf) {
                Remove-Item -LiteralPath $lockTargetPath -Force -ErrorAction SilentlyContinue
            }
        }
        if ($projectionsTouched) {
            try { Invoke-RefreshThreeLayerProjections } catch {}
        }
    }

    # Fetch from remotes when configured
    $remotes = ((& git -C $sopRoot remote 2>&1) | Out-String).Trim()
    $hasRemote = ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($remotes))
    if ($hasRemote) {
        & git -C $sopRoot fetch --all --tags --prune 2>&1 | ForEach-Object { Write-Host $_ }
        if ($LASTEXITCODE -ne 0) {
            Write-Host "SyncSop failed: git fetch in .ai-sop exited with $LASTEXITCODE." -ForegroundColor Red
            exit 1
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($SopRef)) {
        & git -C $sopRoot checkout $SopRef 2>&1 | ForEach-Object { Write-Host $_ }
        if ($LASTEXITCODE -ne 0) {
            Write-Host "SyncSop failed: git checkout '$SopRef' in .ai-sop exited with $LASTEXITCODE." -ForegroundColor Red
            & $rollbackSop
            exit 1
        }
        $null = & git -C $sopRoot symbolic-ref -q HEAD 2>&1
        if ($LASTEXITCODE -eq 0) {
            $null = & git -C $sopRoot rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>&1
            if ($LASTEXITCODE -eq 0) {
                & git -C $sopRoot pull --ff-only 2>&1 | ForEach-Object { Write-Host $_ }
                if ($LASTEXITCODE -ne 0) {
                    Write-Host "SyncSop failed: git pull --ff-only in .ai-sop exited with $LASTEXITCODE." -ForegroundColor Red
                    & $rollbackSop
                    exit 1
                }
            }
        }
    } else {
        $null = & git -C $sopRoot symbolic-ref -q HEAD 2>&1
        $isAttached = ($LASTEXITCODE -eq 0)
        if ($isAttached) {
            $null = & git -C $sopRoot rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>&1
            if ($LASTEXITCODE -eq 0) {
                & git -C $sopRoot pull --ff-only 2>&1 | ForEach-Object { Write-Host $_ }
                if ($LASTEXITCODE -ne 0) {
                    Write-Host "SyncSop failed: git pull --ff-only in .ai-sop exited with $LASTEXITCODE." -ForegroundColor Red
                    & $rollbackSop
                    exit 1
                }
            } else {
                Write-Host "SyncSop: .ai-sop branch has no upstream tracking branch; syncing lock and projections to current HEAD." -ForegroundColor Yellow
            }
        } elseif ($hasRemote) {
            $targetRef = $null
            $targetSha = $null
            foreach ($candRef in @('refs/remotes/origin/HEAD', 'refs/remotes/origin/main', 'refs/remotes/origin/master')) {
                $candSha = ((& git -C $sopRoot rev-parse --verify $candRef 2>$null) | Out-String).Trim()
                if ($LASTEXITCODE -eq 0 -and $candSha -match '^[0-9a-f]{40}$') {
                    $targetRef = $candRef -replace '^refs/remotes/', ''
                    $targetSha = $candSha
                    break
                }
            }
            if (-not [string]::IsNullOrWhiteSpace($targetSha)) {
                & git -C $sopRoot checkout --quiet $targetSha 2>&1 | ForEach-Object { Write-Host $_ }
                if ($LASTEXITCODE -ne 0) {
                    Write-Host "SyncSop failed: git checkout '$targetSha' ($targetRef) in .ai-sop exited with $LASTEXITCODE." -ForegroundColor Red
                    & $rollbackSop
                    exit 1
                }
                Write-Host "SyncSop: aligned detached .ai-sop HEAD to $targetRef ($($targetSha.Substring(0,7)))." -ForegroundColor Cyan
            } else {
                Write-Host "SyncSop: detached .ai-sop HEAD and no origin/HEAD, origin/main, or origin/master ref found; syncing lock to current HEAD. Pass -SopRef <branch|tag|commit> to target a specific ref." -ForegroundColor Yellow
            }
        }
    }

    $newCoreScript = Join-Path $sopRoot "distribution/install-ai-sop-core.ps1"
    $newManifestPath = Join-Path $sopRoot "distribution/project-manifest.json"
    $newBootstrap = Join-Path $sopRoot "distribution/bootstrap/install-ai-sop.ps1"
    if (-not (Test-Path -LiteralPath $newCoreScript -PathType Leaf) -or -not (Test-Path -LiteralPath $newManifestPath -PathType Leaf) -or -not (Test-Path -LiteralPath $newBootstrap -PathType Leaf)) {
        Write-Host "SyncSop failed: target .ai-sop commit is missing required installer files (install-ai-sop-core.ps1, bootstrap/install-ai-sop.ps1, or project-manifest.json)." -ForegroundColor Red
        & $rollbackSop
        exit 1
    }

    # Prevent silent dual-lock creation when downgrading a workspace-hosted lock (.ai-workspace/ai-sop.lock.json)
    # to an older .ai-sop commit that only understands tools/ai-sop/ai-sop.lock.json.
    if ($lockTargetIsWorkspaceHosted) {
        $newCoreText = [System.IO.File]::ReadAllText($newCoreScript)
        $newBootText = [System.IO.File]::ReadAllText($newBootstrap)
        if ($newCoreText -notmatch '(?m)^\s*function\s+Resolve-AiSopLockPath\b' -or $newBootText -notmatch '\bResolve-AiSopLockPath\b') {
            Write-Host "SyncSop failed: AI_SOP_TARGET_NO_WORKSPACE_LOCK: target .ai-sop commit does not support .ai-workspace/ai-sop.lock.json; refusing downgrade to avoid split locks." -ForegroundColor Red
            & $rollbackSop
            exit 1
        }
    }

    try {
        . $newCoreScript
        if (-not (Test-AiSopManifest -Path $newManifestPath)) {
            throw "AI_SOP_MANIFEST_INVALID: target project-manifest.json failed schema validation."
        }
        $lockWritten = $true
        $writeLockArgs = @{ WorkspaceRoot = $wsPhys; SopRoot = $sopRoot; TargetPath = $lockTargetPath }
        if ((Get-Command Write-AiSopLock).Parameters.ContainsKey('FallbackSourceUrl') -and -not [string]::IsNullOrWhiteSpace($prevSourceUrl)) {
            $writeLockArgs.FallbackSourceUrl = $prevSourceUrl
        }
        $writtenLock = Write-AiSopLock @writeLockArgs
        $relLock = [System.IO.Path]::GetRelativePath($wsPhys, $writtenLock).Replace('\', '/')
        $newHead = ((& git -C $sopRoot rev-parse --short HEAD 2>$null) | Out-String).Trim()
        Write-Host "Updated SOP lock: $relLock ($newHead)" -ForegroundColor Cyan

        $projectionsTouched = $true
        $global:LASTEXITCODE = 0
        & pwsh -NoProfile -File $newBootstrap -Mode Auto -Action Install -WorkspaceRoot $wsPhys
        $instCode = if ($null -eq $LASTEXITCODE) { 0 } else { $LASTEXITCODE }
        if ($instCode -ne 0) {
            throw "AI_SOP_SYNC_INSTALL_FAILED: installer exited with $instCode."
        }
    } catch {
        Write-Host "SyncSop failed: $($_.Exception.Message)" -ForegroundColor Red
        & $rollbackSop
        exit 1
    }

    $postSyncDoctor = Join-Path $sopRoot "scripts/doctor.ps1"
    if (Test-Path -LiteralPath $postSyncDoctor -PathType Leaf) {
        Write-Host ""
        Write-Host "=== Post-SyncSop self-check ===" -ForegroundColor Cyan
        $global:LASTEXITCODE = 0
        & $postSyncDoctor
        $syncDocCode = if ($null -eq $LASTEXITCODE) { 0 } else { $LASTEXITCODE }
        if ($syncDocCode -ne 0) {
            Write-Host "SyncSop updated .ai-sop, lock, and projections, but Doctor self-check reported failures (exit $syncDocCode)." -ForegroundColor Red
            exit $syncDocCode
        }
    }

    Write-Host "SyncSop completed." -ForegroundColor Green
    exit 0
}

# --- Help ---
function Show-Help {
    Write-Host @"
AI SOP unified entry point.

Usage:
  pwsh -NoProfile -File ./ai-sop.ps1 <Action> [options]

Actions:
  Install    Initialize .ai-sop + generate projections + self-check.
  InitHost   Initialize host workspace (.ai-specs, context, project-policy.json, .gitignore, optional .ai-stack).
             -Stack <urlOrPath> -StackRef <ref> -CollaborationMode Team|Solo -Force
  SyncSop    Verify .ai-sop is clean, sync ref/upstream, update ai-sop.lock.json, and refresh projections.
             -SopRef <ref>
  SyncStack  Verify .ai-stack is clean, sync ref/upstream (detached HEAD safe), and refresh 3-layer projections.
             -StackRef <ref>
  Doctor     Environment self-check (runs even if .ai-sop not initialized).
  Update     Re-generate projections (same as Install).
  Verify     Read-only verification of projections vs lock.
  Check      Run generic workspace check (PS AST, JSON Schema, Markdown links/#anchors, context-meta anchors, Verify).
             -Mode Syntax|Contract|All -SkipVerify -AllowedExternalSiblings <dir1,dir2>
  Status     Show task, ownership, execution evidence and suggested next action.
             -LogTailLines <1..200> optionally reads the last 32 KiB of each unfinished run log.
  Inputs     Read-only scan statistics, large inputs and inclusion/exclusion rules.
             -InputPath <workspace-relative path> -CandidatePolicy <workspace-relative JSON> -Json
             CandidatePolicy previews a configuration without installing it; Inputs defaults to a full scan.
             -ExplainOnly -InputPath <path> explains rules using path metadata only, without hashing inputs.
  Preflight  Advisory handoff/upgrade inventory; no source scan or state changes.
             -Feature X -TaskId fix-1 -TargetEnginePath <local candidate engine> -Json
             Without TargetEnginePath, checks the current engine only. Findings do not become task gates.
  Task       Task discovery, independent changes, handoff and verification.
             Task -Operation Discover
             Task -Operation Start -Feature X -TaskId fix-1 -Tier T2 -Objective "Fix existing behaviour" -Agent CODEX
             Task -Operation Resume -Feature X -TaskId fix-1 -Agent CODEX
             Task -Operation Run -Feature X -TaskId fix-1 -Agent CODEX -Kind compile -Executable pwsh -Arguments ...
             Core operations: Discover, Status, Start, Resume, Recover, InspectRecovery, Checkpoint, Suspend, Cancel, Run, RetryEvidence, ReviewImpact, Verify, Complete.
             Start -CaptureBaseline explicitly captures full inputs before edits (T3/T4 always do).
             T3/T4 scope: Changes, SetCaseScope -CaseIds ... -Reason ...; SetBaseline accepts only this task's recorded Start inputs.
             T4 inherits all T3 gates and additionally enforces host-declared tierGates.T4.requiredBatches in .ai-workspace/context/verification-commands.json.
             Optional test reports: Run -JUnitReports @(...) -CaseMap <mapping.json> (omit CaseIds).
             Invalid pending result: Recover -QuarantineInvalidEvidence -Reason ... after the original execution stops.
             Run accepts -Profile <name> and -TimeoutSeconds <seconds>.
             A changed batch command/case scope requires -Reason; previous attempts remain visible.
             RetryEvidence -RunId <id> saves a pending terminal result without rerunning the command.
             Resume -ConfirmTakeover records an intentional handoff from a potentially live session.
             Default tier: T2. ChangeTier requires -Tier, -Reason and -UserRequest.
             RecordSync -Documentation UPDATED|UNCHANGED -Tests UPDATED|UNCHANGED|NOT_APPLICABLE -Summary ...
             FollowUps lists non-blocking pending documentation/tests/verification work.
             AddFollowUp / CloseFollowUp record or resolve an item using the active task owner.
             ReopenFollowUp -SourceTaskId ... -FollowUpId ... -Reason ... restores pending work and keeps its resolution history.
             SetApplicability checks the Start snapshot and predeclared nonExecutable inputs (T1/T2 only).
             Recover pauses orphaned tasks; -ForceRecovery confirms the old agent has stopped.
  Help       Show this help.

Options:
  -Json                   Status/Discover: one versioned JSON object with tasks[] and warnings[].
  -OutputFormat JsonLines Legacy status output, one JSON object per task.
  -IncludeHistory         Include completed/cancelled tasks without pending follow-ups.
  -RecheckHistory         Status only: explicitly compare historical evidence with current inputs; never reopen tasks.
  -Feature <Name>         Feature name (for Status).
  -SpecDirectory <path>   Spec dir (default: .ai-specs/features/<Feature> or .ai-workspace/specs/features/<Feature>).

New users: run 'Doctor' first, then 'Install'.
"@
}

# --- Dispatch ---
if ($Action -in @('Task','Status') -and -not [IO.File]::Exists((Join-Path $WorkspaceRoot '.ai-sop/scripts/workflow-task.ps1'))) {
    throw 'TASK_ENGINE_MISSING: initialize/update .ai-sop, then run ai-sop.ps1 Install and Doctor before using Task or Status.'
}
switch ($Action) {
    "Inputs" {
        $script=Join-Path $WorkspaceRoot '.ai-sop/scripts/inspect-inputs.ps1'
        if (-not [IO.File]::Exists($script)) { throw 'DIAGNOSTIC_ENGINE_MISSING: update the engine and entry projection together' }
        & $script -WorkspacePath $WorkspaceRoot -InputPath $InputPath -CandidatePolicy $CandidatePolicy -ExplainOnly:$ExplainOnly -Json:$Json
        exit $LASTEXITCODE
    }
    "Preflight" {
        $script=Join-Path $WorkspaceRoot '.ai-sop/scripts/preflight.ps1'
        if (-not [IO.File]::Exists($script)) { throw 'DIAGNOSTIC_ENGINE_MISSING: use the candidate engine scripts/preflight.ps1 directly before updating an older installation' }
        & $script -WorkspacePath $WorkspaceRoot -Feature $Feature -TaskId $TaskId -TargetEnginePath $TargetEnginePath -IncludeHistory:$IncludeHistory -Json:$Json
        exit $LASTEXITCODE
    }
    "Task" {
        $taskArgs = @{ Operation=$Operation; WorkspacePath=$WorkspaceRoot }
        foreach ($name in @('Feature','SpecDirectory','TaskId','ChildNativeSessionId','DelegationMinutes','NativeSessionId','Tier','Objective','Agent','NextAction','Notes','Kind','Batch','Executable','Arguments','CaseIds','Profile','TimeoutSeconds','ForceRecovery','ConfirmTakeover','RunId','Reason','UserRequest','Documentation','Tests','Summary','Applicability','FollowUpId','FollowUpKind','Scope','SourceTaskId','Disposition','Resolution','Json','OutputFormat','IncludeHistory','RecheckHistory','BaselineInputsRef','CaptureBaseline','JUnitReports','CaseMap','QuarantineInvalidEvidence','LogTailLines')) {
            if ($PSBoundParameters.ContainsKey($name)) { $taskArgs[$name] = $PSBoundParameters[$name] }
        }
        & (Join-Path $WorkspaceRoot '.ai-sop/scripts/workflow-task.ps1') @taskArgs
        exit $LASTEXITCODE
    }
    "Doctor" { Invoke-Doctor }
    "Install" { Invoke-Installer -Mode "Install" }
    "Update" { Invoke-Installer -Mode "Update" }
    "Verify" { Invoke-Installer -Mode "Verify" }
    "Check" {
        $checkScript = Join-Path $WorkspaceRoot '.ai-sop/scripts/check-workspace-base.ps1'
        if (-not [IO.File]::Exists($checkScript)) { throw 'CHECK_ENGINE_MISSING: update .ai-sop engine before running Check.' }
        $checkArgs = @{ WorkspaceRoot = $WorkspaceRoot; Mode = $Mode; SkipVerify = $SkipVerify }
        if ($AllowedExternalSiblings.Count -gt 0) { $checkArgs.AllowedExternalSiblings = $AllowedExternalSiblings }
        & $checkScript @checkArgs
        exit $LASTEXITCODE
    }
    "InitHost" { Invoke-InitHost }
    "SyncSop" { Invoke-SyncSop }
    "SyncStack" { Invoke-SyncStack }
    "Status" { Invoke-Status -FeatureName $Feature -SpecDir $SpecDirectory }
    "Help" { Show-Help }
    default { Show-Help }
}
