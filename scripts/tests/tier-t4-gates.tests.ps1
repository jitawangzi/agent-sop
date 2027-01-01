#requires -Version 7.0
$ErrorActionPreference = 'Stop'

$scripts = Split-Path -Parent $PSScriptRoot
$sopRoot = Split-Path -Parent $scripts
$taskEntry = Join-Path $scripts 'workflow-task.ps1'
$stateEntry = Join-Path $scripts 'workflow-state.ps1'
. (Join-Path $scripts 'task-context.ps1')

$root = Join-Path ([IO.Path]::GetTempPath()) ('sop-tier-t4-' + [guid]::NewGuid().ToString('N'))
$workspace = Join-Path $root 'workspace'
$spec = Join-Path $workspace '.ai-workspace/specs/features/Example'
$contextDir = Join-Path $workspace '.ai-workspace/context'
$utf8NoBom = [Text.UTF8Encoding]::new($false)

$saved = @{}
foreach ($key in @('AI_SOP_OWNER_REGISTRY','AI_SOP_SESSION_REGISTRY','AI_SOP_COMMAND_GRANT_REGISTRY','AI_SOP_TRANSACTION_REGISTRY','AI_SOP_WORKFLOW_OWNER_DEADLINE_MS','CODEX_SESSION_ID','AI_SESSION_ID')) {
    $saved[$key] = [Environment]::GetEnvironmentVariable($key)
}

function Assert($value, [string]$message) {
    if (-not $value) { throw $message }
}

function Task([string]$op, [string]$id, [hashtable]$extra = @{}, [string]$ws = $workspace) {
    $output = & $taskEntry -Operation $op -WorkspacePath $ws -Feature Example -TaskId $id -Agent CODEX @extra 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Task $op ($id) failed ($LASTEXITCODE): $($output -join "`n")" }
    return $output
}

function Fails([scriptblock]$action, [string]$pattern) {
    $failure = ''
    try {
        $out = & $action 2>&1
        if ($LASTEXITCODE -ne 0) { $failure = ($out | Out-String) }
    } catch {
        $failure = $_.Exception.Message
    }
    Assert ($failure -match $pattern) "Expected failure matching '$pattern', got '$failure'"
}

function Write-Artifact([string]$relative, [string]$content, [string]$ws = $workspace) {
    $target = Join-Path $ws $relative
    [IO.Directory]::CreateDirectory((Split-Path -Parent $target)) | Out-Null
    [IO.File]::WriteAllText($target, $content, $utf8NoBom)
}

function Get-NormalizedSha([string]$path) {
    $raw = [IO.File]::ReadAllText($path)
    if ($raw.Length -gt 0 -and [int][char]$raw[0] -eq 0xFEFF) { $raw = $raw.Substring(1) }
    $normalized = ($raw -replace "`r`n", "`n") -replace "`r", "`n"
    $normalized = $normalized -replace "[ \t]+`n", "`n"
    $normalized = $normalized.TrimEnd() + "`n"
    return Get-AiSopWorkflowSha256 $normalized
}

try {
    foreach ($kind in @('OWNER','SESSION','COMMAND_GRANT','TRANSACTION')) {
        [Environment]::SetEnvironmentVariable("AI_SOP_${kind}_REGISTRY", (Join-Path $root $kind))
    }
    $env:AI_SOP_WORKFLOW_OWNER_DEADLINE_MS = '15000'
    $env:CODEX_SESSION_ID = 't4-main-session'

    [IO.Directory]::CreateDirectory($spec) | Out-Null
    [IO.Directory]::CreateDirectory($contextDir) | Out-Null

    Write-Artifact 'src/App.java' 'public class App { public int value() { return 1; } }'
    Write-Artifact 'test/AppTest.java' "import org.junit.Test;`npublic class AppTest { @Test public void testCase01() { int v = new App().value(); } }"

    # Initialize specs (01, 06, 05, 00_workflow_state, 07_design_review, 05_test_coverage, feature-state)
    $reqPath = Join-Path $spec '01_server_rules.md'
    $desPath = Join-Path $spec '06_design_contract.md'
    $tpPath = Join-Path $spec '05_test_plan.md'
    Write-Artifact '.ai-workspace/specs/features/Example/01_server_rules.md' "# Req`n- BR-01: basic rule"
    Write-Artifact '.ai-workspace/specs/features/Example/06_design_contract.md' "# Design`n- DC-01: src/App.java"
    Write-Artifact '.ai-workspace/specs/features/Example/05_test_plan.md' "# Plan`n## TC-01: Verify App behavior`n<!-- meta: { ""id"": ""TC-01"", ""covers"": [""BR-01"", ""DC-01""], ""carrier"": ""test/AppTest.java#testCase01"" } -->"

    $approval = @{
        schemaVersion = '1.0'
        feature = 'Example'
        gateMode = 'DUAL'
        requirement = @{
            artifact = '01_server_rules.md'
            status = 'APPROVED'
            sha256 = (Get-NormalizedSha $reqPath)
            approvedAt = '2026-11-29T00:00:00Z'
            approvedBy = 'human'
        }
        design = @{
            artifact = '06_design_contract.md'
            status = 'APPROVED'
            sha256 = (Get-NormalizedSha $desPath)
            approvedAt = '2026-11-29T00:00:00Z'
            approvedBy = 'human'
        }
    }
    Write-Artifact '.ai-workspace/specs/features/Example/00_workflow_state.json' ($approval | ConvertTo-Json -Depth 8)

    $coverage = @{
        schemaVersion = '1.0'
        feature = 'Example'
        requirementArtifact = '01_server_rules.md'
        requirementSha256 = (Get-NormalizedSha $reqPath)
        designArtifact = '06_design_contract.md'
        designSha256 = (Get-NormalizedSha $desPath)
        testPlanArtifact = '05_test_plan.md'
        testPlanSha256 = (Get-NormalizedSha $tpPath)
        riskExemptions = @()
        cases = @(
            @{
                id = 'TC-01'
                title = 'Verify App behavior'
                status = 'VERIFIED'
                priority = 'P0'
                testTypes = @('FUNCTIONAL')
                requirementIds = @('BR-01')
                designIds = @('DC-01')
                automationCarrier = 'test/AppTest.java#testCase01'
                setup = @('Init App')
                trigger = @('Call value()')
                assertions = @{ protocol = @(@{ target = 'value'; operator = 'EQ'; expected = '1' }) }
                cleanup = @('None')
            }
        )
    }
    Write-Artifact '.ai-workspace/specs/features/Example/05_test_coverage.json' ($coverage | ConvertTo-Json -Depth 12)
    Write-Artifact '.ai-workspace/specs/features/Example/07_design_review.md' ("# Design Review`n审查对象 sha256：" + (Get-NormalizedSha $desPath) + "`n审查状态：PASS")

    # 1. Start T4 without -UserRequest must fail
    Fails { Task Start 't4-no-req' @{ Tier = 'T4'; Objective = 'Missing human request' } } 'TASK_TIER_USER_REQUEST_REQUIRED'
    Assert (-not [IO.Directory]::Exists((Join-Path $spec 'tasks/t4-no-req'))) 'Rejected T4 Start created task dir'

    # 2. Default tier remains T2
    Task Start 't2-default' @{ Objective = 'Verify default T2 remains intact' } | Out-Null
    Assert ((Read-AiSopTask $spec 't2-default').tier -eq 'T2') 'Default tier changed from T2'
    Task Cancel 't2-default' | Out-Null

    # 3. Start T4 with -UserRequest captures FULL origin and baseline
    $t4StartOut = (Task Start 't4-main' @{ Tier = 'T4'; Objective = 'Full T4 acceptance workflow'; UserRequest = '按 T4 执行并验收' }) | Out-String
    $t4Task = Read-AiSopTask $spec 't4-main'
    Assert ($t4Task.tier -eq 'T4' -and $t4Task.tierSelection.tier -eq 'T4' -and $t4Task.tierSelection.source -eq 'USER_REQUEST') 'T4 tierSelection not persisted'
    Assert ($t4Task.startInputs.mode -eq 'FULL' -and $t4Task.startInputs.status -eq 'CAPTURED' -and $t4Task.baseline.inputsRef) 'T4 failed to capture FULL Start baseline'
    Assert ($t4StartOut -match 'TASK_TIER: T4 source=USER_REQUEST') 'T4 startup summary missing'
    Assert ($t4StartOut -match 'T4_HOST_GATES_ADVISORY: T4_HOST_GATES_UNCONFIGURED') 'T4 startup advisory missing when host gates unconfigured'

    # 4. T4 forbids SetApplicability NOT_APPLICABLE (inherits T3 rule)
    Fails { Task SetApplicability 't4-main' @{ Kind = 'test'; Applicability = 'NOT_APPLICABLE'; Reason = 'Skip tests' } } 'T3_VERIFICATION_REQUIRED'

    # 5. T4 requires SetCaseScope and passes T3 coverage / specDigest checks
    Fails { Task Complete 't4-main' } 'TASK_CASE_SCOPE_REQUIRED'
    Task SetCaseScope 't4-main' @{ CaseIds = @('TC-01'); Reason = 'Cover TC-01 under T4' } | Out-Null

    # 6. Verify fail-closed when verification-commands.json is missing (Status aligns with Verify/Complete)
    Task Run 't4-main' @{ Kind = 'compile'; Batch = 'main'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0') } | Out-Null
    Task Run 't4-main' @{ Kind = 'test'; Batch = 'unit'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0'); CaseIds = @('TC-01') } | Out-Null
    $statusUnconfigured = (Task Status 't4-main') | Out-String
    Assert ($statusUnconfigured -match 'evidence=NEEDS_ATTENTION' -and $statusUnconfigured -match 'T4_HOST_GATES_UNCONFIGURED') "Task Status should surface T4_HOST_GATES_UNCONFIGURED: $statusUnconfigured"
    Fails { Task Complete 't4-main' } 'T4_HOST_GATES_UNCONFIGURED'

    # 7. Verify fail-closed when verification-commands.json has no tierGates or empty requiredBatches
    Write-Artifact '.ai-workspace/context/verification-commands.json' (@{
        schemaVersion = '1.0'
        commands = @{
            build = @{ kind = 'compile'; batch = 'main'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
        }
    } | ConvertTo-Json -Depth 8)
    Fails { Task Complete 't4-main' } 'T4_HOST_GATES_UNCONFIGURED'

    Write-Artifact '.ai-workspace/context/verification-commands.json' (@{
        schemaVersion = '1.0'
        tierGates = @{ T4 = @{ requiredBatches = @() } }
        commands = @{
            build = @{ kind = 'compile'; batch = 'main'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
        }
    } | ConvertTo-Json -Depth 8)
    Fails { Task Complete 't4-main' } 'T4_HOST_GATES_UNCONFIGURED'

    # 8. Invalid schema in verification-commands.json fails closed
    Write-Artifact '.ai-workspace/context/verification-commands.json' (@{
        schemaVersion = '1.0'
        tierGates = @{ T4 = @{ requiredBatches = @('invalid batch name with spaces') } }
        commands = @{
            build = @{ kind = 'compile'; batch = 'main'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
        }
    } | ConvertTo-Json -Depth 8)
    Fails { Task Complete 't4-main' } 'T4_HOST_GATES_INVALID'

    # 9. Valid host tierGates.T4.requiredBatches configured
    Write-Artifact '.ai-workspace/context/verification-commands.json' (@{
        schemaVersion = '1.0'
        tierGates = @{
            T4 = @{
                requiredBatches = @('gm-panel-check', 'live-acceptance')
            }
        }
        commands = @{
            build = @{ kind = 'compile'; batch = 'main'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            gm_check = @{ kind = 'test'; batch = 'gm-panel-check'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            live_check = @{ kind = 'test'; batch = 'live-acceptance'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
        }
    } | ConvertTo-Json -Depth 8)

    # 9a. Missing both required batches -> blocked
    Fails { Task Complete 't4-main' } 'T4_REQUIRED_BATCH_MISSING'

    # 9b. One passes, second missing -> Status & Complete both surface T4_REQUIRED_BATCH_MISSING
    Task Run 't4-main' @{ Profile = 'gm_check' } | Out-Null
    $statusMissing = (Task Status 't4-main') | Out-String
    Assert ($statusMissing -match 'evidence=NEEDS_ATTENTION' -and $statusMissing -match 'T4_REQUIRED_BATCH_MISSING.*live-acceptance') "Task Status should surface T4_REQUIRED_BATCH_MISSING: $statusMissing"
    Fails { Task Complete 't4-main' } 'T4_REQUIRED_BATCH_MISSING.*live-acceptance'

    # 9c. Ad-hoc bypass of mapped T4 required batch is blocked at runtime (T4_REQUIRED_BATCH_PROFILE_BYPASS),
    #     and a failing mapped Profile is recorded and blocks Complete (T4_REQUIRED_BATCH_FAILED).
    Fails { Task Run 't4-main' @{ Kind = 'test'; Batch = 'live-acceptance'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0') } } 'T4_REQUIRED_BATCH_PROFILE_BYPASS'
    Write-Artifact '.ai-workspace/context/verification-commands.json' (@{
        schemaVersion = '1.0'
        tierGates = @{ T4 = @{ requiredBatches = @('gm-panel-check', 'live-acceptance') } }
        commands = @{
            build = @{ kind = 'compile'; batch = 'main'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            gm_check = @{ kind = 'test'; batch = 'gm-panel-check'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            live_check = @{ kind = 'test'; batch = 'live-acceptance'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 2') }
        }
    } | ConvertTo-Json -Depth 8)
    Fails { Task Run 't4-main' @{ Profile = 'live_check' } } 'Task Run'
    Fails { Task Complete 't4-main' } 'T4_REQUIRED_BATCH_FAILED.*live-acceptance'
    Write-Artifact '.ai-workspace/context/verification-commands.json' (@{
        schemaVersion = '1.0'
        tierGates = @{ T4 = @{ requiredBatches = @('gm-panel-check', 'live-acceptance') } }
        commands = @{
            build = @{ kind = 'compile'; batch = 'main'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            gm_check = @{ kind = 'test'; batch = 'gm-panel-check'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            live_check = @{ kind = 'test'; batch = 'live-acceptance'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
        }
    } | ConvertTo-Json -Depth 8)

    # 9d. Second passes + record an extra compile kind under gm-panel-check before edit (auxiliary compile must NOT be blocked)
    Task Run 't4-main' @{ Profile = 'live_check'; Reason = 'Run configured live_check profile after initial failure' } | Out-Null
    Task Run 't4-main' @{ Kind = 'compile'; Batch = 'gm-panel-check'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0') } | Out-Null

    # 9e. Completion-side defense: forged ad-hoc verification record without mapped profile triggers T4_REQUIRED_BATCH_PROFILE_BYPASS
    $forgedTaskPath = Get-AiSopTaskPath $spec 't4-main'
    $savedTaskBeforeForge = [IO.File]::ReadAllText($forgedTaskPath)
    $forgedTask = Read-AiSopTask $spec 't4-main'
    $liveEntry = @($forgedTask.verifications | Where-Object { $_.batch -ceq 'live-acceptance' -and $_.kind -ceq 'test' })[-1]
    $liveEntry.context.Remove('profile')
    $liveEntry.context.Remove('profileDigest')
    $liveEntry.context.Remove('profileDigestAlgorithm')
    [IO.File]::WriteAllText($forgedTaskPath, (ConvertTo-AiSopWorkflowCanonicalJson $forgedTask), $utf8NoBom)
    Fails { Task Complete 't4-main' } 'T4_REQUIRED_BATCH_PROFILE_BYPASS.*live-acceptance'
    [IO.File]::WriteAllText($forgedTaskPath, $savedTaskBeforeForge, $utf8NoBom)

    # Check inherited T3 gate: remove design review -> must fail even when all T4 batches are green
    $reviewPath = Join-Path $spec '07_design_review.md'
    $reviewText = [IO.File]::ReadAllText($reviewPath)
    [IO.File]::Delete($reviewPath)
    Fails { Task Complete 't4-main' } '07_design_review\.md missing'
    [IO.File]::WriteAllText($reviewPath, $reviewText, $utf8NoBom)

    # Check inherited T3 gate: unapproved design -> must fail
    $approval.design.status = 'DRAFT'; $approval.design.sha256 = ''; $approval.design.approvedAt = ''; $approval.design.approvedBy = ''
    Write-Artifact '.ai-workspace/specs/features/Example/00_workflow_state.json' ($approval | ConvertTo-Json -Depth 8)
    Fails { Task Complete 't4-main' } 'design gate not APPROVED'
    $approval.design.status = 'APPROVED'; $approval.design.sha256 = (Get-NormalizedSha $desPath); $approval.design.approvedAt = '2026-11-29T00:00:00Z'; $approval.design.approvedBy = 'human'
    Write-Artifact '.ai-workspace/specs/features/Example/00_workflow_state.json' ($approval | ConvertTo-Json -Depth 8)

    # 10. Code edit after batches passed -> stale inputDigest blocks Complete even if only compile/unit were rerun
    Write-Artifact 'src/App.java' 'public class App { public int value() { return 2; } }'
    Task Run 't4-main' @{ Kind = 'compile'; Batch = 'main'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0') } | Out-Null
    Task Run 't4-main' @{ Kind = 'test'; Batch = 'unit'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0'); CaseIds = @('TC-01') } | Out-Null
    Fails { Task Complete 't4-main' } 'T4_REQUIRED_BATCH_STALE.*gm-panel-check'

    # 10b. Unstable inputs during a required batch run -> blocked
    $unstableTask = Read-AiSopTask $spec 't4-main'
    $snap = Get-AiSopInputSnapshot $workspace
    $unstableTask.verifications += @{
        kind = 'test'; batch = 'live-acceptance'; command = '["pwsh","-NoProfile","-Command","exit 0"]'
        exitCode = 0; outcome = 'PASSED'; executedAt = [DateTimeOffset]::UtcNow.ToString('o')
        inputDigest = $snap.digest; inputsRef = (Save-AiSopInputManifest $snap $workspace)
        inputsStable = $false; caseIds = @(); specDigest = (Get-AiSopTaskSpecDigest $spec)
    }
    [IO.File]::WriteAllText((Get-AiSopTaskPath $spec 't4-main'), (ConvertTo-AiSopWorkflowCanonicalJson $unstableTask), $utf8NoBom)
    Fails { Task Complete 't4-main' } 'T4_REQUIRED_BATCH_UNSTABLE.*live-acceptance'

    # 11. Mixed-kind strictness + stale-profile diagnostic consistency + full pass
    Task Run 't4-main' @{ Profile = 'gm_check' } | Out-Null
    Task Run 't4-main' @{ Profile = 'live_check'; Reason = 'Rerun live_check after unstable fixture check' } | Out-Null
    # Only test kind under gm-panel-check was rerun; prior compile kind under gm-panel-check is still stale
    Fails { Task Complete 't4-main' } 'T4_REQUIRED_BATCH_STALE.*gm-panel-check'
    Task Run 't4-main' @{ Kind = 'compile'; Batch = 'gm-panel-check'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0') } | Out-Null

    # Drift gm_check command definition temporarily -> Verify must fail STALE_PROFILE_EVIDENCE without printing [v] PASSED for gm-panel-check
    Write-Artifact '.ai-workspace/context/verification-commands.json' (@{
        schemaVersion = '1.0'
        tierGates = @{ T4 = @{ requiredBatches = @('gm-panel-check', 'live-acceptance') } }
        commands = @{
            build = @{ kind = 'compile'; batch = 'main'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            gm_check = @{ kind = 'test'; batch = 'gm-panel-check'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0; # drifted') }
            live_check = @{ kind = 'test'; batch = 'live-acceptance'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
        }
    } | ConvertTo-Json -Depth 8)
    $driftVerifyOut = (& $taskEntry -Operation Verify -WorkspacePath $workspace -Feature Example -TaskId 't4-main' -Agent CODEX 2>&1) | Out-String
    Assert ($LASTEXITCODE -ne 0 -and $driftVerifyOut -match 'STALE_PROFILE_EVIDENCE') "Expected STALE_PROFILE_EVIDENCE verify failure, got: $driftVerifyOut"
    Assert (-not ($driftVerifyOut -match "\[v\] T4 宿主必过批次 'gm-panel-check'.*PASSED")) "Contradictory PASSED line emitted on drifted profile batch: $driftVerifyOut"

    # Restore valid profile definition & re-run gm_check, then Verify and Complete succeed
    Write-Artifact '.ai-workspace/context/verification-commands.json' (@{
        schemaVersion = '1.0'
        tierGates = @{ T4 = @{ requiredBatches = @('gm-panel-check', 'live-acceptance') } }
        commands = @{
            build = @{ kind = 'compile'; batch = 'main'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            gm_check = @{ kind = 'test'; batch = 'gm-panel-check'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            live_check = @{ kind = 'test'; batch = 'live-acceptance'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
        }
    } | ConvertTo-Json -Depth 8)
    Task Run 't4-main' @{ Profile = 'gm_check' } | Out-Null

    # Delete gm-panel-check input manifest temporarily -> Verify must fail INPUT_MANIFEST_MISSING without printing [v] PASSED for gm-panel-check
    $gmInputsRef = @((Read-AiSopTask $spec 't4-main').verifications | Where-Object { $_.batch -ceq 'gm-panel-check' })[-1].inputsRef
    $gmInputsPath = Join-Path $workspace ".ai-workspace/specs/.artifacts/inputs/$gmInputsRef.json"
    $gmInputsText = [IO.File]::ReadAllText($gmInputsPath)
    [IO.File]::Delete($gmInputsPath)
    $missingInputVerifyOut = (& $taskEntry -Operation Verify -WorkspacePath $workspace -Feature Example -TaskId 't4-main' -Agent CODEX 2>&1) | Out-String
    Assert ($LASTEXITCODE -ne 0 -and $missingInputVerifyOut -match 'INPUT_MANIFEST_MISSING') "Expected INPUT_MANIFEST_MISSING failure when input manifest missing, got: $missingInputVerifyOut"
    Assert (-not ($missingInputVerifyOut -match "\[v\] T4 宿主必过批次 'gm-panel-check'.*PASSED")) "Contradictory PASSED line emitted when input manifest missing: $missingInputVerifyOut"
    [IO.File]::WriteAllText($gmInputsPath, $gmInputsText, $utf8NoBom)

    # Task Run environment injection check (AI_SOP_WORKSPACE_ROOT, AI_SOP_FEATURE, AI_SOP_TASK_ID, AI_SOP_SPEC_DIR)
    $envProbeCmd = 'if ($env:AI_SOP_WORKSPACE_ROOT -and $env:AI_SOP_FEATURE -eq "Example" -and $env:AI_SOP_TASK_ID -eq "t4-main" -and $env:AI_SOP_SPEC_DIR) { exit 0 } else { exit 9 }'
    Task Run 't4-main' @{ Kind = 'compile'; Batch = 'env-probe'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command',$envProbeCmd) } | Out-Null

    $verifyOut = (Task Verify 't4-main') | Out-String
    Assert ($verifyOut -match 'VERIFY_COMPLETION_PASS' -and $verifyOut -match "T4 宿主必过批次 'gm-panel-check'.*PASSED" -and $verifyOut -match "T4 宿主必过批次 'live-acceptance'.*PASSED") "Verify output unexpected: $verifyOut"
    $completeOut = (Task Complete 't4-main') | Out-String
    Assert ($completeOut -match 'TASK_COMPLETED:Example/t4-main tier=T4 status=DONE') "Complete output unexpected: $completeOut"
    Assert ((Read-AiSopTask $spec 't4-main').status -eq 'DONE') 'T4 task status did not become DONE'

    # 12. T3 compatibility: T3 task completes WITHOUT running tierGates.T4.requiredBatches
    #     AND T3 ad-hoc Task Run on a batch listed in T4 requiredBatches is NEVER blocked by T4_REQUIRED_BATCH_PROFILE_BYPASS.
    Task Start 't3-compat' @{ Tier = 'T3'; Objective = 'T3 compatibility check'; UserRequest = '按 T3 执行兼容测试' } | Out-Null
    Task SetCaseScope 't3-compat' @{ CaseIds = @('TC-01'); Reason = 'Cover TC-01 under T3' } | Out-Null
    Task Run 't3-compat' @{ Kind = 'compile'; Batch = 'main'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0') } | Out-Null
    Task Run 't3-compat' @{ Kind = 'test'; Batch = 'unit'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0'); CaseIds = @('TC-01') } | Out-Null
    Task Run 't3-compat' @{ Kind = 'test'; Batch = 'live-acceptance'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0') } | Out-Null
    $t3CompleteOut = (Task Complete 't3-compat') | Out-String
    Assert ($t3CompleteOut -match 'TASK_COMPLETED:Example/t3-compat tier=T3 status=DONE') "T3 compatibility failed: $t3CompleteOut"

    # 13. ChangeTier to T4 & root ai-sop.ps1 forwarding & SyncCoverage preserves T4
    Write-Artifact '.ai-workspace/specs/features/Example/feature-state.json' (@{
        schemaVersion = '1.0'; feature = 'Example'; tier = 'T4'; phase = 'IMPLEMENTING'; updatedAt = '2026-11-29T00:00:00Z'
    } | ConvertTo-Json -Depth 5)
    & $stateEntry -Operation SyncCoverage -Path (Join-Path $spec '05_test_coverage.json') | Out-Null
    $fsAfterSync = Get-Content -LiteralPath (Join-Path $spec 'feature-state.json') -Raw | ConvertFrom-Json
    Assert ($fsAfterSync.tier -eq 'T4') "SyncCoverage downgraded feature-state tier from T4 to $($fsAfterSync.tier)"
    Write-Artifact '.ai-workspace/specs/features/Example/05_test_coverage.json' ($coverage | ConvertTo-Json -Depth 12)

    $sopInstallDir = Join-Path $workspace '.ai-sop'
    [IO.Directory]::CreateDirectory($sopInstallDir) | Out-Null
    Copy-Item -LiteralPath $scripts -Destination $sopInstallDir -Recurse
    Copy-Item -LiteralPath (Join-Path $sopRoot 'schemas') -Destination $sopInstallDir -Recurse
    $rootEntry = Join-Path $workspace 'ai-sop.ps1'
    Copy-Item -LiteralPath (Join-Path $sopRoot 'distribution/templates/root/ai-sop.ps1') -Destination $rootEntry

    & $rootEntry Task -Operation Start -Feature Example -TaskId 't4-upgrade' -Objective 'Upgrade T2 to T4' -Agent CODEX | Out-Null
    Assert ((Read-AiSopTask $spec 't4-upgrade').tier -eq 'T2') 'Root Start failed'
    # Pre-run a batch while under T2 (has no specDigest bound), then ChangeTier to T4 -> must trigger T4_REQUIRED_BATCH_STALE_SPEC
    Task Run 't4-upgrade' @{ Profile = 'gm_check' } | Out-Null
    $upgradeOut = (& $rootEntry Task -Operation ChangeTier -Feature Example -TaskId 't4-upgrade' -Tier T4 -Reason 'Need live acceptance' -UserRequest '升级到 T4 验收' -Agent CODEX) | Out-String
    Assert ((Read-AiSopTask $spec 't4-upgrade').tier -eq 'T4') 'ChangeTier to T4 failed'
    Assert ($upgradeOut -match 'T4_HOST_GATES: CONFIGURED requiredBatches=gm-panel-check,live-acceptance') 'ChangeTier to T4 missing configured host gate summary'
    Assert ((Read-AiSopTask $spec 't4-upgrade').baseline.inputsRef -ceq (Read-AiSopTask $spec 't4-upgrade').startInputs.inputsRef) 'ChangeTier to T4 failed to reuse Start baseline'

    Task SetCaseScope 't4-upgrade' @{ CaseIds = @('TC-01'); Reason = 'Cover TC-01 after T4 upgrade' } | Out-Null
    Task Run 't4-upgrade' @{ Kind = 'compile'; Batch = 'main'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0') } | Out-Null
    Task Run 't4-upgrade' @{ Kind = 'test'; Batch = 'unit'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0'); CaseIds = @('TC-01') } | Out-Null
    Task Run 't4-upgrade' @{ Profile = 'live_check' } | Out-Null
    Fails { Task Complete 't4-upgrade' } 'T4_REQUIRED_BATCH_STALE_SPEC.*gm-panel-check'

    # Suspend & Resume emits T4_HOST_GATES advisory + unmapped batch hint
    Task Suspend 't4-upgrade' @{ Reason = 'Pause to verify Resume advisory' } | Out-Null
    Write-Artifact '.ai-workspace/context/verification-commands.json' (@{
        schemaVersion = '1.0'
        tierGates = @{ T4 = @{ requiredBatches = @('gm-panel-check', 'unmapped-batch') } }
        commands = @{
            build = @{ kind = 'compile'; batch = 'main'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            gm_check = @{ kind = 'test'; batch = 'gm-panel-check'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
        }
    } | ConvertTo-Json -Depth 8)
    $resumeOut = (& $rootEntry Task -Operation Resume -Feature Example -TaskId 't4-upgrade' -Agent CODEX) | Out-String
    Assert ($resumeOut -match 'T4_HOST_GATES: CONFIGURED requiredBatches=gm-panel-check,unmapped-batch') "Resume missing T4_HOST_GATES advisory: $resumeOut"
    Assert ($resumeOut -match 'T4_HOST_GATES_HINT:.*unmapped-batch') "Resume missing unmapped batch hint: $resumeOut"
    # Refresh installed .ai-sop/scripts copy so Doctor exercises current doctor.ps1 & task-diagnostics.ps1
    Copy-Item -LiteralPath $scripts -Destination $sopInstallDir -Recurse -Force
    $docUnmappedOut = (& $rootEntry Doctor *>&1) | Out-String
    Assert ($docUnmappedOut -match 'T4 Host Gates\s+WARN: Configured requiredBatches=gm-panel-check,unmapped-batch; unmapped requiredBatches=unmapped-batch') "Doctor missing T4 unmapped batch warning: $docUnmappedOut"
    Write-Artifact '.ai-workspace/context/verification-commands.json' (@{
        schemaVersion = '1.0'
        tierGates = @{ T4 = @{ requiredBatches = @('gm-panel-check', 'live-acceptance') } }
        commands = @{
            build = @{ kind = 'compile'; batch = 'main'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            gm_check = @{ kind = 'test'; batch = 'gm-panel-check'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            live_check = @{ kind = 'test'; batch = 'live-acceptance'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
        }
    } | ConvertTo-Json -Depth 8)
    $docOkOut = (& $rootEntry Doctor *>&1) | Out-String
    Assert ($docOkOut -match 'T4 Host Gates.*Configured requiredBatches=gm-panel-check,live-acceptance' -and $docOkOut -notmatch 'WARN unmapped requiredBatches') "Doctor T4 clean check failed: $docOkOut"

    # 14. Parallel exclusion: T4 + T3 across external workspaces is blocked
    $extWorkspace = Join-Path $root 'workspace-ext'
    $extSpec = Join-Path $extWorkspace '.ai-workspace/specs/features/Example'
    [IO.Directory]::CreateDirectory($extSpec) | Out-Null
    Copy-Item -LiteralPath (Join-Path $spec 'tasks') -Destination $extSpec -Recurse
    foreach ($kind in @('OWNER','SESSION','COMMAND_GRANT','TRANSACTION')) {
        [Environment]::SetEnvironmentVariable("AI_SOP_${kind}_REGISTRY", (Join-Path $root "ext-reg/$kind"))
    }
    $env:CODEX_SESSION_ID = 't4-ext-session'
    Fails { Task Start 't3-parallel' @{ Tier = 'T3'; Objective = 'Parallel T3 against T4'; UserRequest = '按 T3 执行' } $extWorkspace } 'TASK_PARALLEL_T3_UNSUPPORTED'

    foreach ($kind in @('OWNER','SESSION','COMMAND_GRANT','TRANSACTION')) {
        [Environment]::SetEnvironmentVariable("AI_SOP_${kind}_REGISTRY", (Join-Path $root $kind))
    }
    $env:CODEX_SESSION_ID = 't4-main-session'

    # 15. Strict case-sensitive -Tier validation across entrypoints & Task entry allowlist
    . (Join-Path $scripts 'task-entry-command.ps1')
    $entryAllowed = Get-AiSopTaskEntryCommand -CommandText "pwsh -NoProfile -File ./ai-sop.ps1 Task -Operation Start -Feature Example -TaskId t4-entry -Tier T4 -Objective 'Allow T4' -UserRequest '按 T4 执行' -Agent CODEX" -WorkspacePath $workspace -Cwd $workspace -Agent 'CODEX' -NativeSessionId 't4-main-session' -ToolArguments @{ CommandLine = "pwsh -NoProfile -File ./ai-sop.ps1 Task -Operation Start -Feature Example -TaskId t4-entry -Tier T4 -Objective 'Allow T4' -UserRequest '按 T4 执行' -Agent CODEX" }
    Assert ($null -ne $entryAllowed -and $entryAllowed.reasonCode -eq 'TASK_BOOTSTRAP_COMMAND') 'task-entry-command.ps1 rejected -Tier T4'
    $entryLowerRejected = Get-AiSopTaskEntryCommand -CommandText "pwsh -NoProfile -File ./ai-sop.ps1 Task -Operation Start -Feature Example -TaskId t4-entry -Tier t4 -Objective 'Allow t4' -UserRequest '按 t4 执行' -Agent CODEX" -WorkspacePath $workspace -Cwd $workspace -Agent 'CODEX' -NativeSessionId 't4-main-session' -ToolArguments @{ CommandLine = "pwsh -NoProfile -File ./ai-sop.ps1 Task -Operation Start -Feature Example -TaskId t4-entry -Tier t4 -Objective 'Allow t4' -UserRequest '按 t4 执行' -Agent CODEX" }
    Assert ($null -eq $entryLowerRejected) 'task-entry-command.ps1 should reject lowercase -Tier t4'
    Assert (-not (Test-AiSopIsValidTaskTier 't4' -CaseSensitive)) 'Test-AiSopIsValidTaskTier -CaseSensitive should reject lowercase t4'
    Fails { & $taskEntry -Operation Start -WorkspacePath $workspace -Feature Example -TaskId 't4-lower-start' -Tier t4 -Objective 'Lowercase tier' -UserRequest '按 t4 执行' -Agent CODEX } 'TASK_TIER_INVALID'

    # 16. Feature-level T4_*_REQUIRED without -TaskId
    $checkNoTaskOut = (& $stateEntry -Operation CheckCompletion -Path (Join-Path $spec '00_workflow_state.json') 2>&1) | Out-String
    Assert ($checkNoTaskOut -match 'T4 档位需要通过 -TaskId 执行任务级完成校验') "CheckCompletion without -TaskId under T4 missing T4 guidance: $checkNoTaskOut"
    Fails { & $stateEntry -Operation VerifyCompletion -Path (Join-Path $spec '00_workflow_state.json') } 'T4_TASK_ID_REQUIRED'

    # 17. Commands omitting `batch` default to profile key name + coldReloadPatterns reuse in verification-commands.json
    Write-Artifact '.ai-workspace/context/verification-commands.json' (@{
        schemaVersion = '1.0'
        coldReloadPatterns = @('reloadState')
        tierGates = @{ T4 = @{ requiredBatches = @('live_profile_default') } }
        commands = @{
            build = @{ kind = 'compile'; batch = 'main'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            gm_check = @{ kind = 'test'; batch = 'gm-panel-check'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            live_check = @{ kind = 'test'; batch = 'live-acceptance'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
            live_profile_default = @{ kind = 'test'; executable = 'pwsh'; arguments = @('-NoProfile','-Command','exit 0') }
        }
    } | ConvertTo-Json -Depth 8)
    $docDefaultBatchOut = (& $rootEntry Doctor *>&1) | Out-String
    Assert ($docDefaultBatchOut -match '✅ T4 Host Gates\s+Configured requiredBatches=live_profile_default' -and $docDefaultBatchOut -notmatch 'unmapped requiredBatches') "Doctor should treat profile key as default batch: $docDefaultBatchOut"

    # Downgrade T4 -> T2 succeeds without requiredBatches, while a fresh T4 task passes using profile-key default batch + coldReloadPatterns
    Task Run 't4-upgrade' @{ Kind = 'compile'; Batch = 'main'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0') } | Out-Null
    Task Run 't4-upgrade' @{ Kind = 'test'; Batch = 'unit'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0'); CaseIds = @('TC-01') } | Out-Null
    Task ChangeTier 't4-upgrade' @{ Tier = 'T2'; Reason = 'Downgrade back to T2'; UserRequest = '降级回 T2 完成' } | Out-Null
    Task RecordSync 't4-upgrade' @{ Documentation = 'UNCHANGED'; Tests = 'UPDATED'; Summary = 'Unit verified under T2 after downgrade' } | Out-Null
    $downgradedComplete = (Task Complete 't4-upgrade') | Out-String
    Assert ($downgradedComplete -match 'TASK_COMPLETED:Example/t4-upgrade tier=T2 status=DONE') "Downgraded T4->T2 task failed to complete without requiredBatches: $downgradedComplete"

    # Verify fresh T4 completes with profile-key default batch AND ValidateTestCoverage exercises Get-WorkspaceColdReloadPatterns
    Write-Artifact 'src/App.java' 'public class App { public int value() { return 1; } public static void reloadState() {} }'
    Task Start 't4-default-batch' @{ Tier = 'T4'; Objective = 'Verify profile-key batch & coldReloadPatterns'; UserRequest = '按 T4 执行默认 batch 测试' } | Out-Null
    Task SetCaseScope 't4-default-batch' @{ CaseIds = @('TC-01'); Reason = 'Cover TC-01' } | Out-Null
    Task Run 't4-default-batch' @{ Profile = 'build' } | Out-Null
    Task Run 't4-default-batch' @{ Kind = 'test'; Batch = 'unit'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0'); CaseIds = @('TC-01') } | Out-Null
    Task Run 't4-default-batch' @{ Profile = 'live_profile_default' } | Out-Null
    $defaultBatchComplete = (Task Complete 't4-default-batch') | Out-String
    Assert ($defaultBatchComplete -match 'TASK_COMPLETED:Example/t4-default-batch tier=T4 status=DONE') "T4 completion with default profile-key batch + coldReloadPatterns failed: $defaultBatchComplete"
    & $stateEntry -Operation ValidateTestCoverage -Path (Join-Path $spec '05_test_coverage.json') -TaskId 't4-default-batch' | Out-Null
    Assert ($LASTEXITCODE -eq 0) 'ValidateTestCoverage with coldReloadPatterns in verification-commands.json failed'

    # 18. Round 3 (D5-HIGH-01): modifying findings/*.json or models/*.qnt after Task Run must invalidate specDigest for T4
    Write-Artifact '.ai-workspace/specs/features/Example/findings/audit-evidence-card-a.json' '{"schemaVersion":"1.0","checks":[],"findings":[]}'
    Write-Artifact '.ai-workspace/specs/features/Example/models/transfer.qnt' "module Transfer { var x: int`n action init = x' = 0`n action step = x' = x`n val InvOk = x >= 0 }"
    Task Start 't4-spec-subfiles' @{ Tier = 'T4'; Objective = 'Verify findings and models participate in specDigest'; UserRequest = '按 T4 校验子目录凭证哈希' } | Out-Null
    Task SetCaseScope 't4-spec-subfiles' @{ CaseIds = @('TC-01'); Reason = 'Cover TC-01' } | Out-Null
    Task Run 't4-spec-subfiles' @{ Profile = 'build' } | Out-Null
    Task Run 't4-spec-subfiles' @{ Kind = 'test'; Batch = 'unit'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0'); CaseIds = @('TC-01') } | Out-Null
    Task Run 't4-spec-subfiles' @{ Profile = 'live_profile_default' } | Out-Null
    Write-Artifact '.ai-workspace/specs/features/Example/findings/audit-evidence-card-a.json' '{"schemaVersion":"1.0","checks":[],"findings":[{"tampered":true}]}'
    Fails { Task Complete 't4-spec-subfiles' } 'T4_REQUIRED_BATCH_STALE_SPEC|STALE_SPEC_EVIDENCE'
    Task Run 't4-spec-subfiles' @{ Kind = 'test'; Batch = 'unit'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0'); CaseIds = @('TC-01') } | Out-Null
    Task Run 't4-spec-subfiles' @{ Profile = 'live_profile_default' } | Out-Null
    Write-Artifact '.ai-workspace/specs/features/Example/models/transfer.qnt' "module Transfer { var x: int`n action init = x' = 0`n action step = x' = x`n val InvOk = true }"
    Fails { Task Complete 't4-spec-subfiles' } 'T4_REQUIRED_BATCH_STALE_SPEC|STALE_SPEC_EVIDENCE'
    Task SetCaseScope 't4-spec-subfiles' @{ CaseIds = @('TC-01'); Reason = 'Re-confirm TC-01 after findings/models update' } | Out-Null
    Task Run 't4-spec-subfiles' @{ Kind = 'test'; Batch = 'unit'; Executable = 'pwsh'; Arguments = @('-NoProfile','-Command','exit 0'); CaseIds = @('TC-01') } | Out-Null
    Task Run 't4-spec-subfiles' @{ Profile = 'live_profile_default' } | Out-Null
    $subfileComplete = (Task Complete 't4-spec-subfiles') | Out-String
    Assert ($subfileComplete -match 'TASK_COMPLETED:Example/t4-spec-subfiles tier=T4 status=DONE') "Re-verified T4 task after findings/models change should complete: $subfileComplete"

    # 19. Legacy owner adoption via Resume inherits feature-state tier=T4 and emits T4_HOST_GATES
    $legacySpec = Join-Path $workspace '.ai-workspace/specs/features/LegacyT4'
    [IO.Directory]::CreateDirectory($legacySpec) | Out-Null
    Copy-Item -LiteralPath (Join-Path $spec '01_server_rules.md') -Destination $legacySpec
    Copy-Item -LiteralPath (Join-Path $spec '06_design_contract.md') -Destination $legacySpec
    $legacyReqPath = Join-Path $legacySpec '01_server_rules.md'
    $legacyDesPath = Join-Path $legacySpec '06_design_contract.md'
    $legacyApproval = @{
        schemaVersion = '1.0'; feature = 'LegacyT4'; gateMode = 'DUAL'
        requirement = @{ artifact = '01_server_rules.md'; status = 'APPROVED'; sha256 = (Get-NormalizedSha $legacyReqPath); approvedAt = '2026-11-29T00:00:00Z'; approvedBy = 'human' }
        design = @{ artifact = '06_design_contract.md'; status = 'APPROVED'; sha256 = (Get-NormalizedSha $legacyDesPath); approvedAt = '2026-11-29T00:00:00Z'; approvedBy = 'human' }
    }
    Write-Artifact '.ai-workspace/specs/features/LegacyT4/00_workflow_state.json' ($legacyApproval | ConvertTo-Json -Depth 8)
    Write-Artifact '.ai-workspace/specs/features/LegacyT4/feature-state.json' (@{
        schemaVersion = '1.0'; feature = 'LegacyT4'; tier = 'T4'; phase = 'IMPLEMENTING'; updatedAt = '2026-11-29T00:00:00Z'
    } | ConvertTo-Json -Depth 5)
    & (Join-Path $scripts 'workflow-owner.ps1') -Operation Claim -SpecDirectory $legacySpec -Feature LegacyT4 -Workflow SUPERPOWERS -Agent CODEX -OwnerId 'legacy-t4-owner' -Tier T4 | Out-Null
    Assert ($LASTEXITCODE -eq 0) 'Legacy T4 owner Claim failed'
    $adoptOut = (& $taskEntry -Operation Resume -WorkspacePath $workspace -Feature LegacyT4 -Agent CODEX) | Out-String
    Assert ($LASTEXITCODE -eq 0 -and $adoptOut -match 'tier=T4' -and $adoptOut -match 'T4_HOST_GATES: CONFIGURED requiredBatches=live_profile_default') "Legacy T4 adoption Resume failed: $adoptOut"

    Write-Output 'PASS: T4 host declarative gates, T3 inheritance, fail-closed checks, stale detection, and zero-regression verified.'
} finally {
    foreach ($key in $saved.Keys) {
        [Environment]::SetEnvironmentVariable($key, $saved[$key])
    }
    $resolved = [IO.Path]::GetFullPath($root)
    $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\','/') + [IO.Path]::DirectorySeparatorChar
    if ($resolved.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
    }
}
