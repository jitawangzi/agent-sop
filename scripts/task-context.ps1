#requires -Version 7.0
# Shared task identity and validation inputs. No project-domain assumptions.
. (Join-Path $PSScriptRoot 'workflow-transaction.ps1')
. (Join-Path $PSScriptRoot 'project-policy.ps1')
. (Join-Path $PSScriptRoot 'task-policy.ps1')
. (Join-Path $PSScriptRoot 'verification-evidence.ps1')
. (Join-Path $PSScriptRoot 'verification-inputs.ps1')
. (Join-Path $PSScriptRoot 'task-diagnostics.ps1')
. (Join-Path $PSScriptRoot 'task-scope.ps1')
. (Join-Path $PSScriptRoot 'junit-evidence.ps1')
. (Join-Path $PSScriptRoot 'task-recovery.ps1')
. (Join-Path $PSScriptRoot 'hidden-process.ps1')
. (Join-Path $PSScriptRoot 'task-execution.ps1')
. (Join-Path $PSScriptRoot 'task-delegation.ps1')

function Resolve-AiSopTaskWorkflowStatePath {
    param([string]$SpecDirectory)
    $root = Resolve-PhysicalPathIdentity $SpecDirectory
    foreach ($name in @('00_workflow_state.json', 'workflow-state.json')) {
        $path = Resolve-PhysicalPathIdentity (Join-Path $root $name)
        if ([IO.File]::Exists($path)) { return $path }
    }
    return Join-Path $root '00_workflow_state.json'
}

function Get-AiSopChangedInputs {
    param($Before, $After)
    return @(@($Before.files.Keys) + @($After.files.Keys) | Sort-Object -CaseSensitive -Unique | Where-Object {
        $Before.files[$_] -cne $After.files[$_]
    })
}

function Assert-AiSopNoOtherActiveTask {
    param([string]$SpecDirectory, [string]$TaskId, [string]$WorkspacePath, [string]$Tier)
    # 调用方持有功能归属锁；旧记录缺少来源时不能推断为外部任务。
    if (-not $WorkspacePath) { $WorkspacePath=Resolve-AiSopWorkspaceRoot -StartPath $SpecDirectory }
    if (-not $Tier -and $TaskId) { $Tier=(Read-AiSopTask $SpecDirectory $TaskId).tier }
    $problems=@(Get-AiSopTaskParallelProblems $SpecDirectory $TaskId $WorkspacePath $Tier)
    if ($problems.Count) { throw ($problems -join "`n") }
}

function Get-AiSopTaskSpecDigest {
    param([string]$SpecDirectory, $ValidationContext)
    $SpecDirectory = Resolve-PhysicalPathIdentity $SpecDirectory
    if ($ValidationContext -and $ValidationContext.specDigests.ContainsKey($SpecDirectory)) {
        $cached = $ValidationContext.specDigests[$SpecDirectory]
        if ($cached.error) { throw $cached.error }; return $cached.value
    }
    $parts = @()
    foreach ($name in @('01_server_rules.md','06_design_contract.md','05_test_plan.md','05_test_coverage.json')) {
        $path = Join-Path $SpecDirectory $name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { $parts += "${name}:missing"; continue }
        $raw = [IO.File]::ReadAllText($path)
        if ($name -eq '05_test_coverage.json') {
            try {
                $coverage = ConvertFrom-AiSopWorkflowJson -Json $raw -AsHashtable
                if ($coverage -isnot [Collections.IDictionary]) { throw 'expected a JSON object' }
            } catch {
                $diagnostic = "SPEC_JSON_INVALID: $path; $($_.Exception.Message)"
                if ($ValidationContext) { $ValidationContext.specDigests[$SpecDirectory]=@{error=$diagnostic} }
                throw $diagnostic
            }
            $coverage.Remove('executionEvidence')
            $raw = ConvertTo-AiSopWorkflowCanonicalJson $coverage
        } else { $raw = ($raw -replace "`r`n", "`n").TrimEnd() }
        $parts += "${name}:$(Get-AiSopWorkflowSha256 $raw)"
    }
    foreach ($subSpec in @(
        @{ Dir = 'findings'; Filter = '*.json'; Prefix = 'findings' },
        @{ Dir = 'models'; Filter = '*.qnt'; Prefix = 'models' }
    )) {
        $subDirPath = Join-Path $SpecDirectory $subSpec.Dir
        if (-not (Test-Path -LiteralPath $subDirPath -PathType Container)) { continue }
        $subFiles = @(Get-ChildItem -LiteralPath $subDirPath -Recurse -File -Filter $subSpec.Filter -ErrorAction SilentlyContinue |
            Sort-Object { [IO.Path]::GetRelativePath($SpecDirectory, $_.FullName).Replace('\', '/') } -CaseSensitive)
        foreach ($sf in $subFiles) {
            $relSub = [IO.Path]::GetRelativePath($SpecDirectory, $sf.FullName).Replace('\', '/')
            $subRaw = ([IO.File]::ReadAllText($sf.FullName) -replace "`r`n", "`n").TrimEnd()
            $parts += "${relSub}:$(Get-AiSopWorkflowSha256 $subRaw)"
        }
    }
    $digest = Get-AiSopWorkflowSha256 ($parts -join "`n")
    if ($ValidationContext) { $ValidationContext.specDigests[$SpecDirectory]=@{value=$digest} }
    return $digest
}

function Get-AiSopTaskProblems {
    param($Task, [string]$WorkspacePath, [string]$SpecDirectory = '', $ValidationContext, [Collections.IDictionary]$OutEvaluation = $null)
    $problems = [Collections.Generic.List[string]]::new()
    if (-not $ValidationContext) { $ValidationContext=New-AiSopValidationContext }
    if ($SpecDirectory -and $Task.status -notin @('DONE','CANCELLED')) {
        foreach ($problem in @(Get-AiSopTaskParallelProblems $SpecDirectory $Task.taskId $WorkspacePath $Task.tier)) { $problems.Add($problem) }
    }
    try { $snapshot = Get-AiSopValidationSnapshot $WorkspacePath $ValidationContext }
    catch { return @($_.Exception.Message) }
    $specDigest = $null
    $isFullTier = Test-AiSopIsFullTier $Task.tier
    if ($isFullTier -and $SpecDirectory) {
        try { $specDigest=Get-AiSopTaskSpecDigest $SpecDirectory $ValidationContext }
        catch { $problems.Add($_.Exception.Message) }
    }
    foreach ($problem in @(Get-AiSopTaskScopeProblems $Task $WorkspacePath $SpecDirectory $ValidationContext)) { $problems.Add($problem) }
    if ($Task.tier -eq 'T2' -and -not $Task.syncReview) { $problems.Add('MISSING_SYNC_REVIEW: record affected documentation, test cases, and existing host acceptance asset updates, or explain why unchanged') }
    foreach ($pending in @($Task.verifications | Where-Object { $_.outcome -eq 'RUNNING' })) { $problems.Add("RUN_UNFINISHED:$($pending.runId):$(Get-AiSopRunActivity $pending $WorkspacePath)") }
    foreach ($kind in @('compile', 'test')) {
        $applicability = if ($Task.applicability) { $Task.applicability[$kind] } else { $null }
        if ($kind -eq 'test' -and $Task.tier -eq 'T1' -and $applicability.status -ne 'REQUIRED') { continue }
        $records = @($Task.verifications | Where-Object { $_.kind -eq $kind })
        if ($applicability.status -eq 'NOT_APPLICABLE' -and -not $isFullTier) {
            if ($applicability.inputDigest -cne $snapshot.digest) { $problems.Add("STALE_APPLICABILITY:$kind") }
            try {
                Assert-AiSopApplicabilityScope $Task $WorkspacePath $ValidationContext | Out-Null
                if ($applicability.startInputsRef -cne $Task.startInputs.inputsRef) { $problems.Add("APPLICABILITY_START_UNBOUND:${kind}:renew applicability against the original task Start record") }
            } catch { $problems.Add($_.Exception.Message) }
            $latest = @($records | Group-Object -CaseSensitive batch | ForEach-Object { @($_.Group)[-1] })
            foreach ($record in $latest) {
                if ($record.exitCode -ne 0 -or -not $record.inputsStable) { $problems.Add("EXECUTION_FAILED:${kind}:$($record.batch):cannot hide failure with NOT_APPLICABLE") }
            }
            continue
        }
        if (-not $records.Count) { $problems.Add("MISSING_EVIDENCE:$kind"); continue }
        # Each named test batch must have a successful latest execution. A later
        # green batch cannot hide an unresolved failure in another batch.
        foreach ($group in @($records | Group-Object -CaseSensitive batch)) {
            $record = @($group.Group)[-1]
            foreach ($problem in @(Get-AiSopRunDefinitionProblems $record $WorkspacePath $ValidationContext)) { $problems.Add($problem) }
            try { Assert-AiSopJUnitResult $record } catch { $problems.Add($_.Exception.Message) }
            $recordInputs=$null
            try { $recordInputs=Read-AiSopVerificationInputs $record $WorkspacePath $ValidationContext }
            catch { $problems.Add($_.Exception.Message) }
            if ($record.exitCode -ne 0) { $problems.Add("EXECUTION_FAILED:${kind}:$($record.batch):exit=$($record.exitCode)") }
            if ($isFullTier -and $kind -eq 'test' -and $SpecDirectory -and $record.specDigest -cne $specDigest) {
                $problems.Add("STALE_SPEC_EVIDENCE:test:$($record.batch):requirement/design/test-definition changed")
            }
            if ($record.inputDigest -cne $snapshot.digest -or -not $record.inputsStable) {
                $changed = if ($recordInputs) { Get-AiSopChangedInputs -Before $recordInputs -After $snapshot } else { @('input manifest unavailable') }
                $changed = @($changed)
                $detail = if ($changed.Count) { (@($changed | Select-Object -First 20) -join ',') + $(if ($changed.Count -gt 20) { " (+$($changed.Count - 20) more)" }) } else { 'input policy/algorithm changed or inputs were unstable during execution' }
                $problems.Add("STALE_EVIDENCE:${kind}:$($record.batch):$detail")
            }
        }
    }
    if ($isFullTier) {
        $latestTests = @($Task.verifications | Where-Object { $_.kind -eq 'test' } | Group-Object -CaseSensitive batch | ForEach-Object { @($_.Group)[-1] })
        $covered = @($latestTests | Where-Object { $_.exitCode -eq 0 -and $_.inputDigest -ceq $snapshot.digest -and $_.inputsStable -and (-not $SpecDirectory -or $_.specDigest -ceq $specDigest) } | ForEach-Object { if ($_.context.junitConfiguration) { $_.reportEvidence.passedCaseIds } else { $_.caseIds } } | Sort-Object -Unique)
        $missing = @($Task.requiredCaseIds | Where-Object { $_ -notin $covered })
        if ($missing.Count) { $problems.Add("UNCOVERED_CASES:$($missing -join ',')") }
    }
    if ($Task.tier -ceq 'T4') {
        $t4Eval = Get-AiSopT4HostGateEvaluation -Task $Task -WorkspacePath $WorkspacePath -SpecDirectory $SpecDirectory -Snapshot $snapshot -SpecDigest $specDigest -ValidationContext $ValidationContext
        if ($null -ne $OutEvaluation) { $OutEvaluation['T4GateEvaluation'] = $t4Eval }
        foreach ($f in $t4Eval.Failures) { $problems.Add($f) }
    }
    return $problems.ToArray()
}

# Inspect ignore rules in the repository that owns specs, which may itself be a
# nested repository or worktree. A parent's ignore rule is normal in that layout.
function Get-AiSopSpecSyncWarning {
    param([string]$WorkspacePath)
    $git=@(Get-Command git -CommandType Application -ErrorAction SilentlyContinue)[0]
    if (-not $git) { return }
    $specRoot = Resolve-AiSopSpecsRoot -WorkspaceRoot $WorkspacePath
    $existing = $specRoot
    while (-not (Test-Path -LiteralPath $existing -PathType Container)) {
        $parent = Split-Path -Parent $existing
        if (-not $parent -or $parent -eq $existing) { return }
        $existing = $parent
    }
    $probeResult=Invoke-AiSopMetadataProbe $git.Source @('-C',$existing,'rev-parse','--show-toplevel')
    if ($probeResult.diagnostic) { return "SPECS_SYNC_CHECK_UNAVAILABLE: $($probeResult.diagnostic)" }
    if ($probeResult.exitCode -ne 0) { return }
    $repo = Resolve-PhysicalPathIdentity -Path $probeResult.output
    foreach ($relative in @('features/__sop_sync_probe__/06_design_contract.md', '.artifacts/inputs/__sop_sync_probe__.json', '.artifacts/changes/__sop_sync_probe__.json')) {
        $probe = [IO.Path]::GetRelativePath($repo, (Join-Path $specRoot $relative)).Replace('\', '/')
        $ignored=Invoke-AiSopMetadataProbe $git.Source @('-C',$repo,'check-ignore','--',$probe)
        if ($ignored.diagnostic) { return "SPECS_SYNC_CHECK_UNAVAILABLE: $($ignored.diagnostic)" }
        if ($ignored.exitCode -eq 0 -and $ignored.output) {
            $isTeamPendingSpecsRepo = $false
            if (
                (Split-Path -Leaf $specRoot) -ceq '.ai-specs' -and
                -not (Test-Path -LiteralPath (Join-Path $specRoot '.git'))
            ) {
                try {
                    if (-not (Get-Command Get-AiSopEffectiveProjectPolicy -ErrorAction SilentlyContinue)) {
                        $policyHelper = Join-Path $PSScriptRoot 'project-policy.ps1'
                        if (Test-Path -LiteralPath $policyHelper -PathType Leaf) { . $policyHelper }
                    }
                    if (Get-Command Get-AiSopEffectiveProjectPolicy -ErrorAction SilentlyContinue) {
                        $effPolicy = Get-AiSopEffectiveProjectPolicy -WorkspaceRoot $WorkspacePath
                        if ($effPolicy.vcsDeliveryPolicy.collaborationMode -in @('team-reviewed', 'Team')) {
                            $isTeamPendingSpecsRepo = $true
                        }
                    }
                } catch {}
            }
            if ($isTeamPendingSpecsRepo) {
                return "SPECS_IGNORED: $relative is ignored by host Git repository '$repo' because Team mode expects '.ai-specs/' to be an independent Git repository (no '.ai-specs/.git' detected yet). Next step: run 'git -C .ai-specs init' or clone your team's specs repository into '.ai-specs/' before handoff."
            }
            return "SPECS_IGNORED: $relative is ignored by its owning Git repository '$repo'; review feature and input-manifest tracking there before handoff. No ignore rules or tracked files were changed."
        }
    }
}


function Get-AiSopRunActivity {
    param($Record, [string]$WorkspacePath)
    if ($Record.outcome -ne 'RUNNING') { return 'NONE' }
    if ($Record.context.runnerMachine -cne [Environment]::MachineName -or
        $Record.context.workspace -cne (Resolve-PhysicalPathIdentity $WorkspacePath)) { return 'REMOTE_UNKNOWN' }
    foreach ($prefix in @('runner','child')) {
        if (-not $Record.context["${prefix}Pid"] -or -not $Record.context["${prefix}StartedAt"]) { continue }
        $process = $null
        try {
            $process = [Diagnostics.Process]::GetProcessById([int]$Record.context["${prefix}Pid"])
            if ($process.StartTime.ToUniversalTime().ToString('o') -ceq $Record.context["${prefix}StartedAt"] -and -not $process.HasExited) { return 'RUNNING' }
        } catch [ArgumentException] { } catch { return 'UNCONFIRMED' } finally { if ($process) { $process.Dispose() } }
    }
    return 'INTERRUPTED'
}

function Get-AiSopTaskSummary {
    param($Task, [string]$WorkspacePath, [string]$SpecDirectory, [switch]$CheckInputs, $ValidationContext, [switch]$RecheckHistory, [ValidateRange(0,200)][int]$LogTailLines=0)
    $ownerPath = Join-Path (Get-AiSopWorkflowOwnerRegistryRoot -WorkspacePath $WorkspacePath) ($Task.feature.ToLowerInvariant() + '.json')
    $inspection=Get-AiSopTaskRecoveryDiagnostics $SpecDirectory $Task.taskId $WorkspacePath $ownerPath -LogTailLines $LogTailLines
    $ownerStatus=$inspection.ownerStatus; $sessionStatus=$inspection.sessionStatus
    $diagnostics=@($inspection.records | Where-Object { $_.diagnostic -and $_.status -ne 'MISSING' } | ForEach-Object { $_.diagnostic })
    $diagnostics+=@($inspection.parallelProblems)
    $runs=@(foreach ($record in @($Task.verifications | Where-Object outcome -eq 'RUNNING')) {
        $pending=@($inspection.records | Where-Object { $_.kind -eq 'PENDING' -and $_.runId -ceq $record.runId })[0]
        $run=@{runId=$record.runId;kind=$record.kind;batch=$record.batch;activity=$pending.activity;pendingStatus=$pending.status;pendingOutcome=$pending.outcome;pendingResult=$(if ($pending.status -ne 'MISSING') { $pending.path } else { $null })}
        foreach ($key in $pending.progress.Keys) { $run[$key]=$pending.progress[$key] }
        $run
    })
    $action=$inspection.guidance
    $terminal = $Task.status -in @('DONE','CANCELLED')
    $locality=Get-AiSopTaskExecutionLocality $Task $WorkspacePath
    $checkCurrentInputs = $CheckInputs -and ($locality -ne 'EXTERNAL' -or $RecheckHistory) -and (-not $terminal -or $RecheckHistory)
    $verification = if ($terminal) { 'HISTORICAL_NOT_RECHECKED' } else { 'NOT_CHECKED' }
    if ($checkCurrentInputs) {
        try {
            $problems = @(Get-AiSopTaskProblems $Task $WorkspacePath $SpecDirectory $ValidationContext)
            $verification = if ($problems.Count) { 'NEEDS_ATTENTION' }
                elseif (-not (Test-AiSopIsFullTier $Task.tier) -and $Task.applicability -and @($Task.applicability.Values | Where-Object { $_.status -eq 'NOT_APPLICABLE' }).Count) { 'APPLICABILITY_RECORDED' }
                else { 'EXECUTION_EVIDENCE_CURRENT' }
            $diagnostics += $problems
        } catch { $verification='UNAVAILABLE'; $diagnostics += $_.Exception.Message }
    }
    return [ordered]@{
        feature=$Task.feature; taskId=$Task.taskId; tier=$Task.tier; status=$Task.status; objective=$Task.objective
        executionLocality=$locality; executionLocation=$Task.executionLocation
        ownerStatus=$ownerStatus; sessionStatus=$sessionStatus; verification=$verification; executionDelegation=$inspection.executionDelegation
        verificationScope=$(if ($checkCurrentInputs) { 'CURRENT_INPUTS' } else { 'NOT_CHECKED' })
        recordedApprovals=(Get-AiSopRecordedApprovals $SpecDirectory)
        nextAction=$Task.nextAction; suggestedAction=$action; suggestedActionCode=$inspection.suggestedActionCode; guidanceSteps=$inspection.guidanceSteps; notes=$Task.notes; runs=$runs
        baseline=$Task.baseline; startInputs=$Task.startInputs; caseScope=$Task.caseScope; requiredCaseIds=@($Task.requiredCaseIds)
        syncReview=$Task.syncReview; applicability=$Task.applicability
        tierHistory=@($Task.tierHistory | Where-Object { $null -ne $_ })
        pendingFollowUps=@($Task.followUps | Where-Object { $_.status -eq 'PENDING' })
        failedVerifications=@($Task.verifications | Group-Object -CaseSensitive kind,batch | ForEach-Object { @($_.Group)[-1] } | Where-Object { $_.exitCode -ne 0 -and $_.outcome -ne 'RUNNING' } | ForEach-Object { @{ kind=$_.kind; batch=$_.batch; exitCode=$_.exitCode; outcome=$_.outcome } })
        diagnostics=$diagnostics; updatedAt=$Task.updatedAt
    }
}

function Get-AiSopRecordedApprovals {
    param([string]$SpecDirectory)
    $path=Join-Path $SpecDirectory '00_workflow_state.json'
    if (-not [IO.File]::Exists($path)) { $path=Join-Path $SpecDirectory 'workflow-state.json' }
    if (-not [IO.File]::Exists($path)) { return @{ requirement='NOT_RECORDED'; design='NOT_RECORDED' } }
    try {
        $state=ConvertFrom-AiSopWorkflowJson (Read-AiSopWorkflowText $path) -AsHashtable
        return @{ requirement=[string]$state.requirement.status; design=[string]$state.design.status }
    } catch { return @{ requirement='UNAVAILABLE'; design='UNAVAILABLE' } }
}

function ConvertTo-AiSopProfilePath {
    param([string]$WorkspacePath, [string]$Path)
    $physical=Resolve-AiSopWorkspaceChild $WorkspacePath $Path
    $relative=[IO.Path]::GetRelativePath((Resolve-PhysicalPathIdentity $WorkspacePath),$physical).Replace('\','/')
    if ([OperatingSystem]::IsWindows()) { return $relative.ToLowerInvariant() }
    return $relative
}

function Get-AiSopVerificationCommandsConfig {
    param([string]$WorkspacePath, $ValidationContext = $null)
    if ([string]::IsNullOrWhiteSpace($WorkspacePath)) {
        return @{ status='INVALID'; path=''; config=$null; requiredBatches=@(); detail='workspace root unresolved' }
    }
    $path = $null
    $resolvedRoot = $null
    try {
        $resolvedRoot = Resolve-PhysicalPathIdentity $WorkspacePath
        if ($ValidationContext -and $ValidationContext.verificationCommands -is [Collections.IDictionary] -and $ValidationContext.verificationCommands.Contains($resolvedRoot)) {
            return $ValidationContext.verificationCommands[$resolvedRoot]
        }
        $path = Resolve-AiSopWorkspaceChild $WorkspacePath '.ai-workspace/context/verification-commands.json'
    } catch {
        $res = @{ status='PATH_ESCAPE'; path=''; config=$null; requiredBatches=@(); detail=$_.Exception.Message }
        if ($resolvedRoot -and $ValidationContext -and $ValidationContext.verificationCommands -is [Collections.IDictionary]) {
            $ValidationContext.verificationCommands[$resolvedRoot] = $res
        }
        return $res
    }
    if (-not [IO.File]::Exists($path)) {
        $res = @{ status='MISSING'; path=$path; config=$null; requiredBatches=@(); detail="missing $path" }
        if ($ValidationContext -and $ValidationContext.verificationCommands -is [Collections.IDictionary]) {
            $ValidationContext.verificationCommands[$resolvedRoot] = $res
        }
        return $res
    }
    $raw = [IO.File]::ReadAllText($path)
    $schemaPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'schemas/verification-commands.schema.json'
    $schemaValid = $false
    try {
        $schemaValid = [bool]($raw | Test-Json -SchemaFile $schemaPath -ErrorAction Stop)
    } catch {
        $schemaValid = $false
    }
    if (-not $schemaValid) {
        $res = @{ status='INVALID'; path=$path; raw=$raw; config=$null; requiredBatches=@(); detail='.ai-workspace/context/verification-commands.json failed schema validation' }
        if ($ValidationContext -and $ValidationContext.verificationCommands -is [Collections.IDictionary]) {
            $ValidationContext.verificationCommands[$resolvedRoot] = $res
        }
        return $res
    }
    $config = ConvertFrom-AiSopWorkflowJson $raw -AsHashtable
    $t4Config = if ($config.tierGates -is [Collections.IDictionary]) { $config.tierGates['T4'] } else { $null }
    $requiredBatches = if ($t4Config -is [Collections.IDictionary] -and $t4Config.Contains('requiredBatches')) {
        @($t4Config['requiredBatches'] | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
    } else {
        @()
    }
    $res = @{ status='OK'; path=$path; raw=$raw; config=$config; requiredBatches=$requiredBatches; detail='' }
    if ($ValidationContext -and $ValidationContext.verificationCommands -is [Collections.IDictionary]) {
        $ValidationContext.verificationCommands[$resolvedRoot] = $res
    }
    return $res
}

function Get-AiSopT4MappedProfilesForBatch {
    param(
        [Parameter(Mandatory)]$ConfigResult,
        [Parameter(Mandatory)][string]$Batch,
        [Parameter(Mandatory)][string]$Kind
    )
    if ($null -eq $ConfigResult -or $ConfigResult.status -ne 'OK' -or $null -eq $ConfigResult.config) {
        return @()
    }
    if ($Batch -cnotin @($ConfigResult.requiredBatches)) {
        return @()
    }
    $commands = $ConfigResult.config.commands
    if ($commands -isnot [Collections.IDictionary]) {
        return @()
    }
    $matched = [Collections.Generic.List[string]]::new()
    foreach ($profileName in @($commands.Keys)) {
        $cmd = $commands[$profileName]
        if ($cmd -isnot [Collections.IDictionary]) { continue }
        $cmdBatch = if (-not [string]::IsNullOrWhiteSpace([string]$cmd.batch)) { [string]$cmd.batch } else { [string]$profileName }
        $cmdKind = [string]$cmd.kind
        if ($cmdBatch -ceq $Batch -and $cmdKind -ceq $Kind) {
            $matched.Add([string]$profileName)
        }
    }
    return @($matched | Sort-Object -CaseSensitive -Unique)
}

function Get-AiSopT4MappedKindsForBatch {
    param(
        [Parameter(Mandatory)]$ConfigResult,
        [Parameter(Mandatory)][string]$Batch
    )
    if ($null -eq $ConfigResult -or $ConfigResult.status -ne 'OK' -or $null -eq $ConfigResult.config) {
        return @()
    }
    if ($Batch -cnotin @($ConfigResult.requiredBatches)) {
        return @()
    }
    $commands = $ConfigResult.config.commands
    if ($commands -isnot [Collections.IDictionary]) {
        return @()
    }
    $kinds = [Collections.Generic.List[string]]::new()
    foreach ($profileName in @($commands.Keys)) {
        $cmd = $commands[$profileName]
        if ($cmd -isnot [Collections.IDictionary]) { continue }
        $cmdBatch = if (-not [string]::IsNullOrWhiteSpace([string]$cmd.batch)) { [string]$cmd.batch } else { [string]$profileName }
        $cmdKind = [string]$cmd.kind
        if ($cmdBatch -ceq $Batch -and -not [string]::IsNullOrWhiteSpace($cmdKind) -and -not $kinds.Contains($cmdKind)) {
            $kinds.Add($cmdKind)
        }
    }
    return $kinds.ToArray()
}

function Get-AiSopT4HostGateEvaluation {
    # Note on return contract: Failures contains T4 host-gate violations (T4_* / specDigest).
    # Per-record definition/JUnit/input-manifest errors ($extraProblems, which Get-AiSopTaskProblems
    # emits independently) suppress [v] PASSED lines and surface as [X] in Checks without duplicating Failures.
    param(
        [Parameter(Mandatory)]$Task,
        [string]$WorkspacePath,
        [string]$SpecDirectory = '',
        $Snapshot = $null,
        [string]$SpecDigest = '',
        $ValidationContext = $null
    )
    $failures = [Collections.Generic.List[string]]::new()
    $checks = [Collections.Generic.List[string]]::new()
    if (-not $ValidationContext) { $ValidationContext = New-AiSopValidationContext }

    $cfg = Get-AiSopVerificationCommandsConfig $WorkspacePath $ValidationContext
    if ($cfg.status -eq 'PATH_ESCAPE' -or $cfg.status -eq 'INVALID') {
        $code = if ($cfg.status -eq 'PATH_ESCAPE') { 'T4_HOST_GATES_INVALID: .ai-workspace/context/verification-commands.json path escapes workspace' } else { "T4_HOST_GATES_INVALID: $($cfg.detail)" }
        $failures.Add($code)
        $checks.Add("[X] T4 宿主必过批次: $($cfg.detail)")
        return [pscustomobject]@{ Failures=$failures.ToArray(); Checks=$checks.ToArray() }
    }
    if ($cfg.status -eq 'MISSING' -or -not $cfg.requiredBatches.Count) {
        $msg = if ($cfg.status -eq 'MISSING') { 'T4_HOST_GATES_UNCONFIGURED: .ai-workspace/context/verification-commands.json missing; T4 requires tierGates.T4.requiredBatches' } else { 'T4_HOST_GATES_UNCONFIGURED: tierGates.T4.requiredBatches is missing or empty in .ai-workspace/context/verification-commands.json' }
        $failures.Add($msg)
        $checks.Add('[X] T4 宿主必过批次: 未配置 tierGates.T4.requiredBatches')
        return [pscustomobject]@{ Failures=$failures.ToArray(); Checks=$checks.ToArray() }
    }

    if ($null -eq $Snapshot) {
        try {
            $Snapshot = if ($ValidationContext) { Get-AiSopValidationSnapshot $WorkspacePath $ValidationContext } else { Get-AiSopInputSnapshot $WorkspacePath }
        } catch {
            $failures.Add("T4_INPUT_SNAPSHOT_UNAVAILABLE: $($_.Exception.Message)")
            $checks.Add("[X] T4 宿主必过批次: 无法获取当前工作区输入摘要 ($($_.Exception.Message))")
            return [pscustomobject]@{ Failures=$failures.ToArray(); Checks=$checks.ToArray() }
        }
    }

    if ($SpecDirectory -and -not $SpecDigest) {
        try {
            $SpecDigest = Get-AiSopTaskSpecDigest $SpecDirectory $ValidationContext
        } catch {
            $failures.Add($_.Exception.Message)
            $checks.Add("[X] T4 宿主必过批次: 规格摘要校验失败 ($($_.Exception.Message))")
            return [pscustomobject]@{ Failures=$failures.ToArray(); Checks=$checks.ToArray() }
        }
    }

    foreach ($batchKey in $cfg.requiredBatches) {
        $matching = @($Task.verifications | Where-Object { $_.batch -ceq $batchKey })
        if (-not $matching.Count) {
            $failures.Add("T4_REQUIRED_BATCH_MISSING: required batch '$batchKey' has no record in task.verifications")
            $checks.Add("[X] T4 宿主必过批次 '$batchKey': 缺失验证记录")
            continue
        }
        $batchFailures = [Collections.Generic.List[string]]::new()
        $extraProblems = [Collections.Generic.List[string]]::new()
        $observedKinds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($group in @($matching | Group-Object kind)) {
            $latest = @($group.Group)[-1]
            [void]$observedKinds.Add([string]$latest.kind)
            $mappedProfiles = @(Get-AiSopT4MappedProfilesForBatch -ConfigResult $cfg -Batch $batchKey -Kind ([string]$latest.kind))
            if ($mappedProfiles.Count -gt 0) {
                $recordedProfile = if ($latest.context -is [Collections.IDictionary]) { [string]$latest.context['profile'] } else { '' }
                if ([string]::IsNullOrWhiteSpace($recordedProfile) -or $recordedProfile -cnotin $mappedProfiles) {
                    $batchFailures.Add("T4_REQUIRED_BATCH_PROFILE_BYPASS: required batch '$batchKey' ($($latest.kind)) must be executed via mapped profile [" + ($mappedProfiles -join ', ') + "] (got profile='$recordedProfile')")
                }
            }
            if ([string]$latest.outcome -cne 'PASSED' -or $latest.exitCode -ne 0) {
                $batchFailures.Add("T4_REQUIRED_BATCH_FAILED: required batch '$batchKey' ($($latest.kind)) latest run must have outcome=PASSED and exitCode=0 (got outcome='$($latest.outcome)', exitCode=$($latest.exitCode))")
            }
            if ($latest.inputsStable -ne $true) {
                $batchFailures.Add("T4_REQUIRED_BATCH_UNSTABLE: required batch '$batchKey' ($($latest.kind)) latest run has inputsStable=$($latest.inputsStable)")
            }
            if ([string]$latest.inputDigest -cne $Snapshot.digest) {
                $batchFailures.Add("T4_REQUIRED_BATCH_STALE: required batch '$batchKey' ($($latest.kind)) inputDigest does not match current workspace snapshot (rerun required)")
            }
            if ($latest.kind -eq 'test' -and $SpecDirectory -and $SpecDigest -and [string]$latest.specDigest -cne $SpecDigest) {
                $batchFailures.Add("T4_REQUIRED_BATCH_STALE_SPEC: required batch '$batchKey' (test) specDigest does not match current specification")
            }
            foreach ($p in @(Get-AiSopRunDefinitionProblems $latest $WorkspacePath $ValidationContext)) { $extraProblems.Add($p) }
            try { Assert-AiSopJUnitResult $latest } catch { $extraProblems.Add($_.Exception.Message) }
            try { Read-AiSopVerificationInputs $latest $WorkspacePath $ValidationContext | Out-Null } catch { $extraProblems.Add($_.Exception.Message) }
        }
        foreach ($expectedKind in @(Get-AiSopT4MappedKindsForBatch -ConfigResult $cfg -Batch $batchKey)) {
            if (-not $observedKinds.Contains($expectedKind)) {
                $mappedProfiles = @(Get-AiSopT4MappedProfilesForBatch -ConfigResult $cfg -Batch $batchKey -Kind $expectedKind)
                $batchFailures.Add("T4_REQUIRED_BATCH_PROFILE_BYPASS: required batch '$batchKey' ($expectedKind) has no run via mapped profile [" + ($mappedProfiles -join ', ') + "]")
            }
        }
        if ($batchFailures.Count -eq 0 -and $extraProblems.Count -eq 0) {
            $checks.Add("[v] T4 宿主必过批次 '$batchKey': 最新记录 PASSED (exitCode=0, inputsStable=true, inputDigest=CURRENT)")
        } else {
            foreach ($bf in $batchFailures) { $failures.Add($bf) }
            $summary = (@($batchFailures) + @($extraProblems)) -join '; '
            $checks.Add("[X] T4 宿主必过批次 '$batchKey': $summary")
        }
    }

    return [pscustomobject]@{ Failures=$failures.ToArray(); Checks=$checks.ToArray() }
}

function Get-AiSopVerificationProfile {
    param([string]$WorkspacePath, [string]$Name, [ValidateSet('profile-command-v1','profile-command-v2')][string]$DigestAlgorithm='profile-command-v2', $ValidationContext = $null)
    if ($Name -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,79}$') { throw 'PROFILE_NAME_INVALID' }
    $cfg = Get-AiSopVerificationCommandsConfig $WorkspacePath $ValidationContext
    if ($cfg.status -eq 'PATH_ESCAPE') { throw 'PROFILE_PATH_ESCAPE' }
    if ($cfg.status -eq 'MISSING') { throw "PROFILE_CONFIG_MISSING: $($cfg.path)" }
    if ($cfg.status -eq 'INVALID') { throw 'PROFILE_CONFIG_INVALID' }
    $path = $cfg.path
    $raw = $cfg.raw
    $config = $cfg.config
    if (-not $config.commands.Contains($Name)) { throw "PROFILE_NOT_FOUND: $Name" }
    $command=$config.commands[$Name]
    # Bind the selected command's meaning, not formatting or sibling profiles.
    # Arrays representing sets are sorted; argument order remains significant.
    $definition=@{
        kind=$command.kind; executable=$command.executable; arguments=@($command.arguments)
        batch=$(if ($command.batch) { $command.batch } else { $Name })
        caseIds=@($command.caseIds | Where-Object { $_ } | Sort-Object -CaseSensitive -Unique)
        timeoutSeconds=$(if ($command.timeoutSeconds) { [int]$command.timeoutSeconds } else { 0 })
        junitReports=@($command.junitReports | Where-Object { $_ } | Sort-Object -CaseSensitive)
        caseMap=[string]$command.caseMap
    }
    if ($DigestAlgorithm -eq 'profile-command-v2') {
        # Only typed workspace path fields have path semantics. Executable and
        # argument strings must retain their exact spelling and ordering.
        $definition.junitReports=@($definition.junitReports | ForEach-Object { ConvertTo-AiSopProfilePath $WorkspacePath $_ } | Sort-Object -CaseSensitive)
        if ($definition.caseMap) { $definition.caseMap=ConvertTo-AiSopProfilePath $WorkspacePath $definition.caseMap }
    }
    return @{ command=$command; path=$path; digest=(Get-AiSopWorkflowSha256 (ConvertTo-AiSopWorkflowCanonicalJson $definition)); digestAlgorithm=$DigestAlgorithm; legacyDigest=(Get-AiSopWorkflowSha256 $raw) }
}

function Get-AiSopRunDefinitionProblems {
    param($Record, [string]$WorkspacePath, $ValidationContext = $null)
    $scope="$($Record.kind):$($Record.batch)"
    if ($Record.context.profile) {
        try {
            $digest=switch ([string]$Record.context.profileDigestAlgorithm) {
                'profile-command-v2' { (Get-AiSopVerificationProfile $WorkspacePath $Record.context.profile 'profile-command-v2' $ValidationContext).digest }
                'profile-command-v1' { (Get-AiSopVerificationProfile $WorkspacePath $Record.context.profile 'profile-command-v1' $ValidationContext).digest }
                '' { (Get-AiSopVerificationProfile $WorkspacePath $Record.context.profile 'profile-command-v1' $ValidationContext).legacyDigest }
                default { throw 'PROFILE_DIGEST_ALGORITHM_UNSUPPORTED' }
            }
            if ($Record.context.profileDigest -cne $digest) { "STALE_PROFILE_EVIDENCE:${scope}:$($Record.context.profile); rerun the selected profile" }
        } catch { "PROFILE_DEFINITION_UNAVAILABLE:${scope}:$($_.Exception.Message)" }
    }
    if ($Record.context.junitConfiguration) {
        try {
            $saved=ConvertFrom-AiSopWorkflowJson $Record.context.junitConfiguration -AsHashtable
            if (-not $saved.mapPath) { throw 'JUNIT_MAP_SOURCE_UNBOUND: legacy record has no map path; rerun to bind its source' }
            if ($saved.bindingVersion -cne 'junit-map-v1') { throw 'JUNIT_MAP_BINDING_UNSUPPORTED' }
            $current=Get-AiSopJUnitConfiguration $WorkspacePath @($saved.reports) $saved.mapPath
            if ((ConvertTo-AiSopWorkflowCanonicalJson $current) -cne (ConvertTo-AiSopWorkflowCanonicalJson $saved)) { "STALE_JUNIT_MAP_EVIDENCE:${scope}:$($saved.mapPath); rerun with the current mapping" }
        } catch { "JUNIT_DEFINITION_UNAVAILABLE:${scope}:$($_.Exception.Message)" }
    }
}
