#requires -Version 7.0

$ErrorActionPreference = 'Stop'

$ScriptsRoot = Split-Path -Parent $PSScriptRoot
$RepoRoot = Split-Path -Parent $ScriptsRoot
$Utf8NoBom = [System.Text.UTF8Encoding]::new($false)

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "ASSERTION_FAILED: $Message" }
}

function Assert-Equal {
    param([AllowNull()]$Actual, [AllowNull()]$Expected, [string]$Message)
    if ($Actual -cne $Expected) {
        throw "ASSERTION_FAILED: $Message (expected='$Expected', actual='$Actual')"
    }
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Pattern, [string]$Message)
    try {
        & $Action | Out-Null
    } catch {
        $err = $_.Exception.Message
        if (-not $Pattern -or $err -match $Pattern) { return }
        throw "ASSERTION_FAILED: $Message — expected error matching '$Pattern', got '$err'"
    }
    throw "ASSERTION_FAILED: $Message — expected throw matching '$Pattern', but succeeded"
}

function Write-Utf8Lf {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir -PathType Container)) {
        [System.IO.Directory]::CreateDirectory($dir) | Out-Null
    }
    $lf = $Content -replace "`r`n", "`n"
    [System.IO.File]::WriteAllBytes($Path, $Utf8NoBom.GetBytes($lf))
}

. (Join-Path $ScriptsRoot 'path-identity.ps1')
. (Join-Path $ScriptsRoot 'workspace-identity.ps1')
. (Join-Path $ScriptsRoot 'project-policy.ps1')
. (Join-Path $ScriptsRoot 'workflow-transaction.ps1')
. (Join-Path $ScriptsRoot 'workflow-session.ps1')
. (Join-Path $ScriptsRoot 'hook-event-normalizer.ps1')
. (Join-Path $ScriptsRoot 'hook-dedup.ps1')
. (Join-Path $ScriptsRoot 'guard-production-edit.ps1')
. (Join-Path $ScriptsRoot 'hook-dispatcher.ps1')
. (Join-Path $ScriptsRoot 'verification-inputs.ps1')
. (Join-Path $RepoRoot 'distribution/install-ai-sop-core.ps1')

$TestRoot = Resolve-PhysicalPathIdentity (Join-Path ([IO.Path]::GetTempPath()) ('ai-sop-3layer-' + [guid]::NewGuid().ToString('N')))
[System.IO.Directory]::CreateDirectory($TestRoot) | Out-Null

$EnvVarsToRestore = @(
    'AI_SOP_REGISTRY_ROOT',
    'AI_SOP_OWNER_REGISTRY',
    'AI_SOP_SESSION_REGISTRY',
    'AI_SOP_COMMAND_GRANT_REGISTRY',
    'AI_SOP_TRANSACTION_REGISTRY',
    'AI_SOP_WORKFLOW_REGISTRY',
    'AI_SOP_WORKFLOW_SESSION_REGISTRY',
    'AI_SOP_WORKFLOW_COMMAND_GRANT_REGISTRY',
    'AI_SOP_WORKFLOW_TRANSACTION_REGISTRY',
    'AI_SOP_HOOK_DEDUP_REGISTRY',
    'AI_SOP_HOOK_CORRELATION_REGISTRY',
    'AI_SOP_GUARD_ROOT',
    'AI_SOP_SKIP_OWNER_GUARD',
    'CODEX_SESSION_ID',
    'AI_SESSION_ID',
    'AI_SOP_INVOCATION_SESSION_ID'
)
$SavedEnv = @{}
foreach ($v in $EnvVarsToRestore) {
    $SavedEnv[$v] = [Environment]::GetEnvironmentVariable($v)
}

try {
    # =========================================================================
    # 1. Task 1.1: Workspace Identity, Cache Root, Dedup/Correlation Isolation
    # =========================================================================
    $wsA = Join-Path $TestRoot 'ws-alpha'
    $wsB = Join-Path $TestRoot 'ws-beta'
    [System.IO.Directory]::CreateDirectory($wsA) | Out-Null
    [System.IO.Directory]::CreateDirectory($wsB) | Out-Null

    $hashA = Get-AiSopWorkspaceScopeHash -WorkspacePath $wsA
    $hashB = Get-AiSopWorkspaceScopeHash -WorkspacePath $wsB
    $keyA = Get-AiSopWorkspaceScopeKey -WorkspacePath $wsA
    Assert-True ($hashA -cmatch '^[0-9a-f]{12}$') "Scope hash must be 12-char lowercase hex, got '$hashA'"
    Assert-Equal $hashA $keyA "Get-AiSopWorkspaceScopeHash must match Get-AiSopWorkspaceScopeKey for registry compatibility"
    Assert-True ($hashA -cne $hashB) "Distinct workspaces must produce distinct scope hashes"
    Assert-Equal (Get-AiSopWorkspaceScopeHash -WorkspacePath '') '_global' "Empty workspace path must map to _global"
    Assert-Equal (Get-AiSopWorkspaceScopeHash -WorkspacePath $wsA -Length 16).Length 16 "Custom -Length must be respected"

    $cacheRoot = Get-AiSopCrossPlatformCacheRoot
    Assert-True (-not [string]::IsNullOrWhiteSpace($cacheRoot)) "Get-AiSopCrossPlatformCacheRoot must return a non-empty path"

    # Verify default dedup & correlation roots isolate by workspace scope hash and drop legacy hardcoded segments
    Remove-Item Env:AI_SOP_HOOK_DEDUP_REGISTRY -ErrorAction SilentlyContinue
    Remove-Item Env:AI_SOP_HOOK_CORRELATION_REGISTRY -ErrorAction SilentlyContinue
    $dedupA = Get-AiSopHookDedupRegistryRoot -WorkspacePath $wsA
    $dedupB = Get-AiSopHookDedupRegistryRoot -WorkspacePath $wsB
    $dedupGlobal = Get-AiSopHookDedupRegistryRoot
    $corrA = Get-AiSopCorrelationRoot -WorkspacePath $wsA
    $corrGlobal = Get-AiSopCorrelationRoot
    Assert-True ($dedupA.EndsWith($hashA)) "Dedup root must end with workspace scope hash: $dedupA"
    Assert-True ($dedupA -cne $dedupB) "Dedup root must isolate distinct workspaces"
    Assert-True ($dedupGlobal.EndsWith('_global')) "Dedup root without WorkspacePath must end with _global: $dedupGlobal"
    Assert-True ($corrA.EndsWith($hashA)) "Correlation root must end with workspace scope hash: $corrA"
    Assert-True ($corrGlobal.EndsWith('_global')) "Correlation root without WorkspacePath must end with _global: $corrGlobal"
    Assert-True ($dedupA -notmatch 'server_new' -and $corrA -notmatch 'server_new') "Default dedup/correlation roots must not contain legacy project name"

    # Verify AI_SOP_HOOK_DEDUP_REGISTRY / AI_SOP_HOOK_CORRELATION_REGISTRY are protected in trusted-siblings
    $env:AI_SOP_HOOK_DEDUP_REGISTRY = Join-Path $TestRoot 'isolated-dedup'
    $env:AI_SOP_HOOK_CORRELATION_REGISTRY = Join-Path $TestRoot 'isolated-corr'
    [System.IO.Directory]::CreateDirectory($env:AI_SOP_HOOK_DEDUP_REGISTRY) | Out-Null
    [System.IO.Directory]::CreateDirectory($env:AI_SOP_HOOK_CORRELATION_REGISTRY) | Out-Null
    Write-Utf8Lf (Join-Path $wsA '.ai-workspace/trusted-siblings.local.json') (@{
        schemaVersion = '1.0'
        siblings = @(@{ path = $env:AI_SOP_HOOK_DEDUP_REGISTRY; access = 'read' })
    } | ConvertTo-Json -Depth 5)
    Assert-Throws { Get-AiSopTrustedSiblingWorkspaces -WorkspaceRoot $wsA } 'TRUSTED_SIBLINGS_CONFIG_INVALID' 'Trusted siblings must reject AI_SOP_HOOK_DEDUP_REGISTRY overlap'
    Write-Utf8Lf (Join-Path $wsA '.ai-workspace/trusted-siblings.local.json') (@{
        schemaVersion = '1.0'
        siblings = @(@{ path = $env:AI_SOP_HOOK_CORRELATION_REGISTRY; access = 'read' })
    } | ConvertTo-Json -Depth 5)
    Assert-Throws { Get-AiSopTrustedSiblingWorkspaces -WorkspaceRoot $wsA } 'TRUSTED_SIBLINGS_CONFIG_INVALID' 'Trusted siblings must reject AI_SOP_HOOK_CORRELATION_REGISTRY overlap'
    Remove-Item -LiteralPath (Join-Path $wsA '.ai-workspace/trusted-siblings.local.json') -Force

    # Default productionPatterns: single/multi-module src supported; WebRoot removed from L1 default
    Assert-True (Test-AiSopGuardProductionPath -Path (Join-Path $wsA 'src/main.go') -WorkspaceRoot $wsA) 'src/ must match default productionPatterns'
    Assert-True (Test-AiSopGuardProductionPath -Path (Join-Path $wsA 'billing/src/main/java/App.java') -WorkspaceRoot $wsA) '<module>/src/ must match default productionPatterns'
    Assert-True (-not (Test-AiSopGuardProductionPath -Path (Join-Path $wsA 'WebRoot/index.jsp') -WorkspaceRoot $wsA)) 'WebRoot must not be in L1 default productionPatterns'

    # =========================================================================
    # 2. Task 1.2: Dual Specs Layout, Policy Merge, Readonly Governance Layer
    # =========================================================================
    # 2a. Dual specs layout resolution
    $wsLegacy = Join-Path $TestRoot 'ws-legacy'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsLegacy '.ai-workspace/specs/features/OldFeat')) | Out-Null
    Assert-Equal (Get-AiSopSpecsRelativeRoot -WorkspaceRoot $wsLegacy) '.ai-workspace/specs' 'Legacy layout must resolve to .ai-workspace/specs'
    Assert-True (Test-AiSopCanonicalSpecDirectory -SpecDirectory (Join-Path $wsLegacy '.ai-workspace/specs/features/OldFeat') -Feature 'OldFeat' -WorkspaceRoot $wsLegacy) '3-layer .ai-workspace/specs layout must validate'
    Assert-True (Test-AiSopCanonicalSpecDirectory -SpecDirectory (Join-Path $wsLegacy '.ai-sop/specs/features/OldFeat') -Feature 'OldFeat' -WorkspaceRoot $wsLegacy) '3-layer .ai-sop/specs layout must validate'
    Assert-Equal (Resolve-AiSopWorkspaceFromSpecDirectory -SpecDirectory (Join-Path $wsLegacy '.ai-workspace/specs/features/OldFeat')) (Resolve-PhysicalPathIdentity $wsLegacy) '3-layer workspace resolution failed'

    $wsV2 = Join-Path $TestRoot 'ws-v2'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsV2 '.ai-specs/features/NewFeat')) | Out-Null
    Assert-Equal (Get-AiSopSpecsRelativeRoot -WorkspaceRoot $wsV2) '.ai-specs' 'Root .ai-specs must take precedence'
    Assert-Equal (Resolve-AiSopFeatureSpecDirectory -WorkspaceRoot $wsV2 -Feature 'NewFeat') (Resolve-PhysicalPathIdentity (Join-Path $wsV2 '.ai-specs/features/NewFeat')) '2-layer feature resolution failed'
    Assert-True (Test-AiSopCanonicalSpecDirectory -SpecDirectory (Join-Path $wsV2 '.ai-specs/features/NewFeat') -Feature 'NewFeat' -WorkspaceRoot $wsV2) '2-layer .ai-specs layout must validate'
    Assert-Equal (Resolve-AiSopWorkspaceFromSpecDirectory -SpecDirectory (Join-Path $wsV2 '.ai-specs/features/NewFeat')) (Resolve-PhysicalPathIdentity $wsV2) '2-layer workspace resolution failed'
    Assert-True (-not (Test-AiSopCanonicalSpecDirectory -SpecDirectory (Join-Path $wsV2 'random/features/NewFeat') -Feature 'NewFeat' -WorkspaceRoot $wsV2)) 'Non-canonical spec directory must be rejected'

    # 2b. 3-layer project-policy.ps1 deep merge + regex validation (warn & skip broken regex, never lock out)
    $wsPolicy = Join-Path $TestRoot 'ws-policy'
    [System.IO.Directory]::CreateDirectory($wsPolicy) | Out-Null
    Write-Utf8Lf (Join-Path $wsPolicy '.ai-stack/stack-policy.json') (@{
        schemaVersion = '1.0'
        additionalProductionPatterns = @('^(?i:WebRoot)(?:/|$)')
        riskPatterns = @{ statePersistenceMutation = @('(?im)^\+.*\bs_buyTotal\b') }
        vcsDeliveryPolicy = @{ collaborationMode = 'team-reviewed'; hostCode = 'manual'; aiWorkspace = 'auto-push'; aiSpecs = 'auto-push' }
    } | ConvertTo-Json -Depth 8)
    Write-Utf8Lf (Join-Path $wsPolicy '.ai-workspace/context/project-policy.json') (@{
        schemaVersion = '1.0'
        additionalProductionPatterns = @('^(?i:proto)(?:/|$)', '[unclosed-bad-regex')
        vcsDeliveryPolicy = @{ hostCode = 'local-commit-only' }
    } | ConvertTo-Json -Depth 8)

    Assert-True (Test-AiSopProjectPolicySchema -Path (Join-Path $wsPolicy '.ai-stack/stack-policy.json')).Valid 'L2 stack-policy.json should pass schema validation'
    Assert-True (Test-AiSopProjectPolicySchema -Path (Join-Path $wsPolicy '.ai-workspace/context/project-policy.json')).Valid 'L3 project-policy.json should pass schema validation'
    $merged = Get-AiSopEffectiveProjectPolicy -WorkspaceRoot $wsPolicy
    Assert-True ('^(?i:WebRoot)(?:/|$)' -in @($merged.productionPatterns)) 'L2 additionalProductionPatterns must append to baseline'
    Assert-True ('^(?i:proto)(?:/|$)' -in @($merged.productionPatterns)) 'L3 additionalProductionPatterns must append to baseline'
    Assert-True ('[unclosed-bad-regex' -notin @($merged.productionPatterns)) 'Invalid regex must be skipped without throwing'
    Assert-Equal $merged.vcsDeliveryPolicy.hostCode 'local-commit-only' 'L3 vcsDeliveryPolicy.hostCode must override L2'
    Assert-Equal $merged.vcsDeliveryPolicy.aiSpecs 'auto-push' 'L2 vcsDeliveryPolicy.aiSpecs must be preserved by deep merge'
    Assert-True (Test-AiSopGuardProductionPath -Path (Join-Path $wsPolicy 'WebRoot/a.jsp') -WorkspaceRoot $wsPolicy) 'L2 WebRoot pattern must apply in Guard'
    Assert-True (Test-AiSopGuardProductionPath -Path (Join-Path $wsPolicy 'proto/msg.proto') -WorkspaceRoot $wsPolicy) 'L3 proto pattern must apply in Guard'

    # 2b. project-policy.json fail-closed on empty/all-invalid productionPatterns + schema minItems: 1
    $wsEmptyProd = Join-Path $TestRoot 'ws-empty-prod'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsEmptyProd '.ai-workspace/context')) | Out-Null
    Write-Utf8Lf (Join-Path $wsEmptyProd '.ai-workspace/context/project-policy.json') (@{
        schemaVersion = '1.0'
        productionPatterns = @('[unclosed-only-bad')
    } | ConvertTo-Json -Depth 6)
    $effAllBad = Get-AiSopEffectiveProjectPolicy -WorkspaceRoot $wsEmptyProd
    Assert-True ($effAllBad.productionPatterns.Count -ge 1) 'All-invalid productionPatterns must preserve previous baseline instead of fail-open'
    Assert-True (Test-AiSopGuardProductionPath -Path (Join-Path $wsEmptyProd 'src/app.go') -WorkspaceRoot $wsEmptyProd) 'Guard must still protect src/ when productionPatterns has only invalid regexes'
    Write-Utf8Lf (Join-Path $wsEmptyProd '.ai-workspace/context/project-policy.json') (@{
        schemaVersion = '1.0'
        productionPatterns = @()
    } | ConvertTo-Json -Depth 6)
    Assert-True (-not (Test-AiSopProjectPolicySchema -Path (Join-Path $wsEmptyProd '.ai-workspace/context/project-policy.json')).Valid) 'Schema must reject empty productionPatterns (minItems: 1)'
    $effEmptyArr = Get-AiSopEffectiveProjectPolicy -WorkspaceRoot $wsEmptyProd
    Assert-True ($effEmptyArr.productionPatterns.Count -ge 1) 'Empty productionPatterns array must preserve previous baseline instead of fail-open'

    # 2c. AssessRisk: domain-neutral default vs policy riskPatterns + .ai-specs/.git workspace isolation
    $wsRisk = Join-Path $TestRoot 'ws-risk'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsRisk '.ai-specs/features/RiskDemo')) | Out-Null
    & git init -q $wsRisk | Out-Null
    & git -C $wsRisk config user.name 'Test' | Out-Null
    & git -C $wsRisk config user.email 'test@example.com' | Out-Null
    Write-Utf8Lf (Join-Path $wsRisk 'src/Calc.java') 'public class Calc { int x = 1; }'
    & git -C $wsRisk add src/Calc.java | Out-Null
    & git -C $wsRisk commit -q -m 'init' | Out-Null
    $baseSha = (& git -C $wsRisk rev-parse HEAD).Trim()
    # Create standalone .ai-specs/.git to prove Team mode .ai-specs/.git does NOT hijack Resolve-AiSopWorkspaceRoot
    & git init -q (Join-Path $wsRisk '.ai-specs') | Out-Null
    Write-Utf8Lf (Join-Path $wsRisk '.ai-specs/features/RiskDemo/01_server_rules.md') "# Rules`nRef: Calc.java`n"
    Write-Utf8Lf (Join-Path $wsRisk 'src/Calc.java') "public class Calc { int s_buyTotal = 2; }`n"

    $riskWithoutPolicy = (& (Join-Path $ScriptsRoot 'workflow-state.ps1') -Operation AssessRisk -Path (Join-Path $wsRisk '.ai-specs/features/RiskDemo') -Baseline $baseSha 2>&1 | Out-String) | ConvertFrom-Json
    Assert-Equal (Resolve-PhysicalPathIdentity $riskWithoutPolicy.workspaceRoot) (Resolve-PhysicalPathIdentity $wsRisk) 'Team .ai-specs/.git must not hijack workspaceRoot'
    Assert-True ('STATE_PERSISTENCE_MUTATION' -notin @($riskWithoutPolicy.triggersHit)) 'L1 default AssessRisk must not hardcode s_buyTotal'

    Write-Utf8Lf (Join-Path $wsRisk '.ai-stack/stack-policy.json') (@{
        schemaVersion = '1.0'
        riskPatterns = @{ statePersistenceMutation = @('(?im)^\+.*\bs_buyTotal\b') }
    } | ConvertTo-Json -Depth 6)
    $riskWithPolicy = (& (Join-Path $ScriptsRoot 'workflow-state.ps1') -Operation AssessRisk -Path (Join-Path $wsRisk '.ai-specs/features/RiskDemo') -Baseline $baseSha 2>&1 | Out-String) | ConvertFrom-Json
    Assert-True ('STATE_PERSISTENCE_MUTATION' -in @($riskWithPolicy.triggersHit)) 'AssessRisk must detect riskPatterns injected by stack-policy.json'

    # 2d. verification-inputs.ps1 excludes .ai-stack, .ai-specs, .ai-workspace/.external and blocks explicit include
    $wsInputs = Join-Path $TestRoot 'ws-inputs'
    Write-Utf8Lf (Join-Path $wsInputs 'src/main.py') 'print("ok")'
    Write-Utf8Lf (Join-Path $wsInputs '.ai-stack/rules/r.md') '# rule'
    Write-Utf8Lf (Join-Path $wsInputs '.ai-specs/features/F/01.md') '# spec'
    Write-Utf8Lf (Join-Path $wsInputs '.ai-workspace/.external/cache.txt') 'cache'
    Write-Utf8Lf (Join-Path $wsInputs 'WebRoot/WEB-INF/web.xml') '<web-app/>'
    Write-Utf8Lf (Join-Path $wsInputs 'WebRoot/WEB-INF/classes/A.class') 'bytecode'
    $snap = Get-AiSopInputSnapshot -WorkspacePath $wsInputs
    Assert-True ($snap.files.ContainsKey('src/main.py')) 'src/main.py must be hashed'
    Assert-True (-not ($snap.files.Keys | Where-Object { $_ -match '^\.ai-(stack|specs)|^\.ai-workspace/\.external|WEB-INF/classes' })) '.ai-stack, .ai-specs, .ai-workspace/.external, and WEB-INF/classes must be excluded'
    foreach ($forbidden in @('.ai-stack', '.ai-specs', '.ai-workspace/.external')) {
        Write-Utf8Lf (Join-Path $wsInputs '.ai-workspace/context/verification-inputs.json') (@{
            schemaVersion = '1.0'; include = @($forbidden); exclude = @()
        } | ConvertTo-Json -Depth 5)
        Assert-Throws { Get-AiSopInputPolicy -WorkspacePath $wsInputs } 'INPUT_POLICY_INVALID' "verification-inputs must forbid including $forbidden"
    }

    # 2e. GOVERNANCE_LAYER_READONLY in Guard & Dispatcher
    $wsGuard = Join-Path $TestRoot 'ws-guard'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsGuard '.ai-sop/scripts')) | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $wsGuard '.ai-stack/rules')) | Out-Null
    $env:AI_SOP_GUARD_ROOT = Join-Path $wsGuard '.ai-sop'
    Remove-Item Env:AI_SOP_SKIP_OWNER_GUARD -ErrorAction SilentlyContinue
    $nowUtc = [DateTimeOffset]::UtcNow
    $sopEditEvent = [pscustomobject]@{
        event = 'PRE_TOOL_USE'; toolClass = 'FILE_EDIT'; workspacePath = $wsGuard
        agent = 'CODEX'; nativeSessionId = 'sess-1'; targetPaths = @((Join-Path $wsGuard '.ai-sop/scripts/x.ps1'))
    }
    $stackEditEvent = [pscustomobject]@{
        event = 'PRE_TOOL_USE'; toolClass = 'FILE_EDIT'; workspacePath = $wsGuard
        agent = 'CODEX'; nativeSessionId = 'sess-1'; targetPaths = @((Join-Path $wsGuard '.ai-stack/rules/x.md'))
    }
    $switchEditEvent = [pscustomobject]@{
        event = 'PRE_TOOL_USE'; toolClass = 'FILE_EDIT'; workspacePath = $wsGuard
        agent = 'CODEX'; nativeSessionId = 'sess-1'; targetPaths = @((Join-Path $wsGuard '.ai-sop/.guard-disabled'))
    }
    $sopDec = Get-AiSopGuardDecision -HookEvent $sopEditEvent -AcceptedAt $nowUtc
    $stackDec = Get-AiSopGuardDecision -HookEvent $stackEditEvent -AcceptedAt $nowUtc
    $switchDec = Get-AiSopGuardDecision -HookEvent $switchEditEvent -AcceptedAt $nowUtc
    Assert-Equal $sopDec.ReasonCode 'GOVERNANCE_LAYER_READONLY' 'Editing host .ai-sop/** must deny with GOVERNANCE_LAYER_READONLY'
    Assert-Equal $stackDec.ReasonCode 'GOVERNANCE_LAYER_READONLY' 'Editing host .ai-stack/** must deny with GOVERNANCE_LAYER_READONLY'
    Assert-Equal $switchDec.ReasonCode 'GOVERNANCE_SWITCH_PROTECTED' 'Editing .guard-disabled must keep GOVERNANCE_SWITCH_PROTECTED'
    $denyReasonText = Get-AiSopDispatcherDenyReason -ReasonCode 'GOVERNANCE_LAYER_READONLY'
    Assert-True ($denyReasonText -match 'AI_SOP_GUARD_GOVERNANCE_LAYER_READONLY:' -and $denyReasonText -match '\.ai-stack/') 'Dispatcher must expose dedicated GOVERNANCE_LAYER_READONLY guidance'

    # Direct development inside agent-sop itself must NOT be blocked by GOVERNANCE_LAYER_READONLY
    $selfDevEvent = [pscustomobject]@{
        event = 'PRE_TOOL_USE'; toolClass = 'FILE_EDIT'; workspacePath = $RepoRoot
        agent = 'CODEX'; nativeSessionId = 'sess-self'; targetPaths = @((Join-Path $RepoRoot 'scripts/doctor.ps1'))
    }
    $selfDevTarget = Get-AiSopGuardTargetDecision -HookEvent $selfDevEvent
    Assert-True ($selfDevTarget.ReasonCode -cne 'GOVERNANCE_LAYER_READONLY') 'Direct development of agent-sop must not trigger GOVERNANCE_LAYER_READONLY'

    # Emergency maintenance env var allows bypassing GOVERNANCE_LAYER_READONLY
    $env:AI_SOP_SKIP_OWNER_GUARD = '1'
    $skipTarget = Get-AiSopGuardTargetDecision -HookEvent $stackEditEvent
    Assert-True ($skipTarget.ReasonCode -cne 'GOVERNANCE_LAYER_READONLY') 'AI_SOP_SKIP_OWNER_GUARD=1 must allow emergency maintenance on .ai-stack/**'
    Remove-Item Env:AI_SOP_SKIP_OWNER_GUARD -ErrorAction SilentlyContinue

    # =========================================================================
    # 3. Task 1.3: 3-Layer Projection, InitHost, SyncStack, Doctor, CheckBase
    # =========================================================================
    $wsProj = Join-Path $TestRoot 'ws-proj'
    [System.IO.Directory]::CreateDirectory($wsProj) | Out-Null
    Write-Utf8Lf (Join-Path $wsProj '.ai-stack/skills/stack-custom/SKILL.md') "---`nname: stack-custom`n---`nL2 version`n"
    Write-Utf8Lf (Join-Path $wsProj '.ai-stack/skills/stack-custom/l2-orphan.txt') "should-be-cleaned-by-l3`n"
    Write-Utf8Lf (Join-Path $wsProj '.ai-stack/skills/stack-only/SKILL.md') "---`nname: stack-only`n---`nL2 only`n"
    Write-Utf8Lf (Join-Path $wsProj '.ai-workspace/skills/stack-custom/SKILL.md') "---`nname: stack-custom`n---`nL3 override`n"
    $manifest = Get-Content -LiteralPath (Join-Path $RepoRoot 'distribution/project-manifest.json') -Raw | ConvertFrom-Json
    $projChanged = Invoke-AiSopGenerateProjections -WorkspaceRoot $wsProj -Manifest $manifest -SopRoot $RepoRoot
    Assert-True (Test-Path -LiteralPath (Join-Path $wsProj '.claude/skills/stack-only/SKILL.md')) 'L2 skill must project to .claude/skills'
    Assert-True (Test-Path -LiteralPath (Join-Path $wsProj '.agents/skills/stack-only/SKILL.md')) 'L2 skill must project to .agents/skills'
    $overriddenText = [System.IO.File]::ReadAllText((Join-Path $wsProj '.claude/skills/stack-custom/SKILL.md'))
    Assert-True ($overriddenText -match 'L3 override') 'L3 skill must override L2 skill'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $wsProj '.claude/skills/stack-custom/l2-orphan.txt'))) 'L3 override of L2 must remove orphan L2 files in .claude/skills'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $wsProj '.agents/skills/stack-custom/l2-orphan.txt'))) 'L3 override of L2 must remove orphan L2 files in .agents/skills'

    # L2 colliding with L1 must throw AI_SOP_SKILL_CONFLICT
    Write-Utf8Lf (Join-Path $wsProj '.ai-stack/skills/design-architect/SKILL.md') "conflict`n"
    Assert-Throws { Invoke-AiSopGenerateProjections -WorkspaceRoot $wsProj -Manifest $manifest -SopRoot $RepoRoot } 'AI_SOP_SKILL_CONFLICT' 'L2 skill colliding with L1 must throw AI_SOP_SKILL_CONFLICT'
    Remove-Item -LiteralPath (Join-Path $wsProj '.ai-stack/skills/design-architect') -Recurse -Force

    # SyncStack tests (dirty check + detached HEAD handling + projection refresh)
    $stackOrigin = Join-Path $TestRoot 'stack-origin'
    [System.IO.Directory]::CreateDirectory($stackOrigin) | Out-Null
    & git init -q $stackOrigin | Out-Null
    & git -C $stackOrigin config user.name 'Test' | Out-Null
    & git -C $stackOrigin config user.email 'test@example.com' | Out-Null
    Write-Utf8Lf (Join-Path $stackOrigin 'stack-policy.json') '{"schemaVersion":"1.0","additionalProductionPatterns":["^custom_stack/"]}'
    Write-Utf8Lf (Join-Path $stackOrigin 'skills/s-tool/SKILL.md') "---`nname: s-tool`n---`nv1`n"
    Write-Utf8Lf (Join-Path $stackOrigin 'scripts/doctor-stack.ps1') 'param([string]$WorkspaceRoot); Write-Output "STACK_DOCTOR_OK"; exit 0'
    Write-Utf8Lf (Join-Path $stackOrigin 'scripts/init-host.ps1') @'
param([string]$WorkspaceRoot, [string]$CollaborationMode = 'Team', [switch]$Force)
$ctx = Join-Path $WorkspaceRoot '.ai-workspace/context'
[System.IO.Directory]::CreateDirectory($ctx) | Out-Null
$enc = [System.Text.UTF8Encoding]::new($false)
$marker = "<!-- context-meta owner:stack expiresAt:2030-01 anchors:ai-sop.ps1 -->`n# Stack Summary`nSTACK_TEMPLATE_FIRST`n"
[System.IO.File]::WriteAllBytes((Join-Path $ctx 'project-summary.md'), $enc.GetBytes($marker))
exit 0
'@
    & git -C $stackOrigin add -A | Out-Null
    & git -C $stackOrigin commit -q -m 'v1' | Out-Null
    $v1Sha = (& git -C $stackOrigin rev-parse HEAD).Trim()
    Write-Utf8Lf (Join-Path $stackOrigin 'skills/s-tool/SKILL.md') "---`nname: s-tool`n---`nv2`n"
    & git -C $stackOrigin add -A | Out-Null
    & git -C $stackOrigin commit -q -m 'v2' | Out-Null

    $wsSync = Join-Path $TestRoot 'ws-sync'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsSync '.ai-sop')) | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $RepoRoot $sub) -Destination (Join-Path $wsSync ".ai-sop/$sub") -Recurse
    }
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/root/ai-sop.ps1') -Destination (Join-Path $wsSync 'ai-sop.ps1')
    Write-Utf8Lf (Join-Path $wsSync 'tools/ai-sop/ai-sop.lock.json') '{"schemaVersion":"1.0"}'
    $initStackOut = (& (Join-Path $wsSync 'ai-sop.ps1') InitHost -Stack $stackOrigin -StackRef $v1Sha -CollaborationMode Solo *>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "InitHost with -Stack and -StackRef (detached HEAD) must succeed and pass Doctor: $initStackOut"
    Assert-True ($initStackOut -match 'Post-InitHost self-check' -and $initStackOut -match 'STACK_DOCTOR_OK') "InitHost must automatically run Doctor (including stack doctor): $initStackOut"
    Assert-True (([IO.File]::ReadAllText((Join-Path $wsSync '.claude/skills/s-tool/SKILL.md'))) -match 'v1') 'InitHost must project stack v1 skill'
    Assert-True (([IO.File]::ReadAllText((Join-Path $wsSync '.ai-workspace/context/project-summary.md'))) -match 'STACK_TEMPLATE_FIRST') 'Stack init-host.ps1 must run BEFORE init-host-generic.ps1 so stack templates win'
    Assert-True (Test-Path -LiteralPath (Join-Path $wsSync '.ai-workspace/context/coding-style.md') -PathType Leaf) 'init-host-generic.ps1 must still backfill missing context files after stack init-host.ps1'

    # Existing .ai-stack + -StackRef without -Force: dirty tree must fail STACK_DIRTY, clean tree must fetch & checkout new commit
    $v2Sha = (& git -C $stackOrigin rev-parse HEAD).Trim()
    Write-Utf8Lf (Join-Path $wsSync '.ai-stack/dirty-init.txt') 'dirty'
    $dirtyInitOut = (& (Join-Path $wsSync 'ai-sop.ps1') InitHost -Stack $stackOrigin -StackRef $v2Sha -CollaborationMode Solo *>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $dirtyInitOut -match 'STACK_DIRTY') "InitHost -Stack -StackRef on dirty existing .ai-stack must fail STACK_DIRTY: $dirtyInitOut"
    Remove-Item -LiteralPath (Join-Path $wsSync '.ai-stack/dirty-init.txt') -Force
    $fetchCheckoutOut = (& (Join-Path $wsSync 'ai-sop.ps1') InitHost -Stack $stackOrigin -StackRef $v2Sha -CollaborationMode Solo *>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "InitHost -Stack -StackRef on clean existing .ai-stack must fetch & checkout v2: $fetchCheckoutOut"
    Assert-True (([IO.File]::ReadAllText((Join-Path $wsSync '.claude/skills/s-tool/SKILL.md'))) -match 'v2') 'InitHost -Stack -StackRef must update projected stack skill to v2'

    # Team mode without .gitmodules must add .ai-sop/ to .gitignore
    $wsTeamGi = Join-Path $TestRoot 'ws-team-no-gitmodules'
    [System.IO.Directory]::CreateDirectory($wsTeamGi) | Out-Null
    & (Join-Path $ScriptsRoot 'init-host-generic.ps1') -WorkspaceRoot $wsTeamGi -CollaborationMode Team | Out-Null
    Assert-Equal $LASTEXITCODE 0 'init-host-generic Team mode without .gitmodules must succeed'
    $teamGi = [IO.File]::ReadAllText((Join-Path $wsTeamGi '.gitignore'))
    Assert-True ($teamGi -match '(?m)^\.ai-sop/$') 'Team mode without .gitmodules .ai-sop entry must ignore .ai-sop/'

    # Dirty .ai-stack must fail SyncStack with STACK_DIRTY
    Write-Utf8Lf (Join-Path $wsSync '.ai-stack/dirty.txt') 'dirty'
    $dirtyOut = (& (Join-Path $wsSync 'ai-sop.ps1') SyncStack *>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $dirtyOut -match 'STACK_DIRTY') "SyncStack must reject dirty .ai-stack: $dirtyOut"
    Remove-Item -LiteralPath (Join-Path $wsSync '.ai-stack/dirty.txt') -Force

    # Detached HEAD SyncStack must succeed gracefully
    $detachedOut = (& (Join-Path $wsSync 'ai-sop.ps1') SyncStack *>&1) | Out-String
    Assert-True ($LASTEXITCODE -eq 0 -and $detachedOut -match 'detached HEAD') "SyncStack must gracefully handle detached HEAD: $detachedOut"

    # Doctor must chain .ai-stack/scripts/doctor-stack.ps1
    $wsSyncLock = Join-Path $wsSync 'tools/ai-sop/ai-sop.lock.json'
    Write-Utf8Lf $wsSyncLock '{"schemaVersion":"1.0"}'
    $docStackOut = (& (Join-Path $wsSync 'ai-sop.ps1') Doctor *>&1) | Out-String
    Assert-True ($docStackOut -match 'Stack Doctor' -and $docStackOut -match 'STACK_DOCTOR_OK') "Doctor must chain .ai-stack/scripts/doctor-stack.ps1: $docStackOut"

    # Doctor checks: missing required context file -> FAIL exit 1; dual specs -> WARN; solo-unreviewed + .ai-specs/.git -> FAIL exit 1
    Remove-Item -LiteralPath (Join-Path $wsSync '.ai-workspace/context/coding-style.md') -Force
    $docMissingCtx = (& (Join-Path $wsSync 'ai-sop.ps1') Doctor *>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $docMissingCtx -match 'Missing required context file') "Doctor must FAIL when required context file is missing: $docMissingCtx"
    & (Join-Path $wsSync 'ai-sop.ps1') InitHost -CollaborationMode Solo | Out-Null

    [System.IO.Directory]::CreateDirectory((Join-Path $wsSync '.ai-workspace/specs')) | Out-Null
    $docDualSpecs = (& (Join-Path $wsSync 'ai-sop.ps1') Doctor *>&1) | Out-String
    Assert-True ($docDualSpecs -match 'WARN: both \.ai-specs/ and \.ai-workspace/specs/ coexist') "Doctor must WARN on dual specs coexistence: $docDualSpecs"
    Remove-Item -LiteralPath (Join-Path $wsSync '.ai-workspace/specs') -Recurse -Force

    [System.IO.Directory]::CreateDirectory((Join-Path $wsSync '.ai-specs/.git')) | Out-Null
    $docVcsMismatch = (& (Join-Path $wsSync 'ai-sop.ps1') Doctor *>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $docVcsMismatch -match 'solo-unreviewed.*cannot coexist with standalone \.ai-specs/\.git') "Doctor must FAIL on solo-unreviewed + standalone .ai-specs/.git: $docVcsMismatch"
    Remove-Item -LiteralPath (Join-Path $wsSync '.ai-specs/.git') -Recurse -Force

    # Team mode with shared-repo aiWorkspace must FAIL symmetrically in Doctor
    $savedPolicyRaw = [IO.File]::ReadAllText((Join-Path $wsSync '.ai-workspace/context/project-policy.json'))
    Write-Utf8Lf (Join-Path $wsSync '.ai-workspace/context/project-policy.json') (@{
        schemaVersion = '1.0'
        vcsDeliveryPolicy = @{ collaborationMode = 'team-reviewed'; hostCode = 'manual'; aiWorkspace = 'shared-repo'; aiSpecs = 'auto-push' }
    } | ConvertTo-Json -Depth 6)
    $docTeamWsConflict = (& (Join-Path $wsSync 'ai-sop.ps1') Doctor *>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $docTeamWsConflict -match "conflicts with aiWorkspace='shared-repo'") "Doctor must FAIL on Team mode + shared-repo aiWorkspace: $docTeamWsConflict"
    Write-Utf8Lf (Join-Path $wsSync '.ai-workspace/context/project-policy.json') $savedPolicyRaw

    # check-workspace-base.ps1 & ai-sop.ps1 Check: valid passes (including comma+space anchors), missing/escaping anchors fail
    $chkViaEntry = (& (Join-Path $wsSync 'ai-sop.ps1') Check -SkipVerify 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -eq 0 -and $chkViaEntry -match '1 anchor\(s\) valid') "ai-sop.ps1 Check must invoke check-workspace-base.ps1 and PASS: $chkViaEntry"
    Write-Utf8Lf (Join-Path $wsSync '.ai-workspace/context/extra-doc.md') "<!-- context-meta owner:ops expiresAt:2030-01 anchors: ai-sop.ps1, missing/after-space.ps1 -->`n# Extra`n"
    $chkMissingAnchor = (& (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsSync -SkipVerify 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $chkMissingAnchor -match 'anchor target missing: missing/after-space\.ps1') "check-workspace-base.ps1 must parse comma+space anchors and FAIL on missing second anchor: $chkMissingAnchor"
    Write-Utf8Lf (Join-Path $wsSync '.ai-workspace/context/extra-doc.md') "<!-- context-meta owner:ops expiresAt:2030-01 anchors:../outside.txt -->`n# Extra`n"
    $chkEscapeAnchor = (& (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsSync -SkipVerify 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $chkEscapeAnchor -match 'escapes workspace') "check-workspace-base.ps1 must FAIL on workspace-escaping context-meta anchor: $chkEscapeAnchor"
    Remove-Item -LiteralPath (Join-Path $wsSync '.ai-workspace/context/extra-doc.md') -Force
    Write-Utf8Lf (Join-Path $wsSync '.ai-workspace/context/README.md') "<!-- context-meta: expiresAt: 2030-01 -->`n# Index`n- [Broken](./project-summary.md#non-existent-anchor)`n"
    $chkBadOut = (& (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsSync -SkipVerify 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $chkBadOut -match 'missing anchor #non-existent-anchor') "check-workspace-base.ps1 must fail on broken markdown anchor: $chkBadOut"

    # =========================================================================
    # 4. E2E Test: Pure Go/Python Repo WITHOUT .ai-stack
    #    Install -> Doctor WARN -> InitHost -> Doctor PASS -> Task Start/Run/Complete
    # =========================================================================
    $wsE2E = Join-Path $TestRoot 'pure-go-python-e2e'
    [System.IO.Directory]::CreateDirectory($wsE2E) | Out-Null
    & git init -q $wsE2E | Out-Null
    & git -C $wsE2E config user.name 'E2E' | Out-Null
    & git -C $wsE2E config user.email 'e2e@example.com' | Out-Null
    Write-Utf8Lf (Join-Path $wsE2E 'cmd/app/main.go') "package main`nfunc main() {}`n"
    Write-Utf8Lf (Join-Path $wsE2E 'src/service.py') "def greet():`n    return 'hello'`n"
    & git -C $wsE2E add -A | Out-Null
    & git -C $wsE2E commit -q -m 'initial pure go/python repo' | Out-Null

    # Stage local .ai-sop engine copy (NO .ai-stack!)
    $e2eSop = Join-Path $wsE2E '.ai-sop'
    [System.IO.Directory]::CreateDirectory($e2eSop) | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $RepoRoot $sub) -Destination (Join-Path $e2eSop $sub) -Recurse
    }
    # Generate projections (equivalent to Install without remote network) + create lock file
    Invoke-AiSopGenerateProjections -WorkspaceRoot $wsE2E -Manifest $manifest -SopRoot $e2eSop | Out-Null
    Write-Utf8Lf (Join-Path $wsE2E 'tools/ai-sop/ai-sop.lock.json') '{"schemaVersion":"1.0"}'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $wsE2E '.ai-stack'))) 'E2E repo must have NO .ai-stack'

    # Step 1: Doctor before InitHost -> WARN & exit 0 (no Install deadlock!)
    $env:AI_SOP_REGISTRY_ROOT = Join-Path $TestRoot 'e2e-reg'
    $env:AI_SOP_OWNER_REGISTRY = Join-Path $TestRoot 'e2e-reg/owners'
    $env:AI_SOP_SESSION_REGISTRY = Join-Path $TestRoot 'e2e-reg/sessions'
    $env:AI_SOP_COMMAND_GRANT_REGISTRY = Join-Path $TestRoot 'e2e-reg/grants'
    $env:AI_SOP_TRANSACTION_REGISTRY = Join-Path $TestRoot 'e2e-reg/tx'
    $env:AI_SOP_WORKFLOW_REGISTRY = $env:AI_SOP_OWNER_REGISTRY
    $env:AI_SOP_WORKFLOW_SESSION_REGISTRY = $env:AI_SOP_SESSION_REGISTRY
    $env:AI_SOP_WORKFLOW_COMMAND_GRANT_REGISTRY = $env:AI_SOP_COMMAND_GRANT_REGISTRY
    $env:AI_SOP_WORKFLOW_TRANSACTION_REGISTRY = $env:AI_SOP_TRANSACTION_REGISTRY
    $env:AI_SOP_GUARD_ROOT = $e2eSop
    $env:CODEX_SESSION_ID = 'e2e-pure-gopy-session'

    $docBeforeOut = (& (Join-Path $wsE2E 'ai-sop.ps1') Doctor *>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Doctor before InitHost must exit 0 with WARN: $docBeforeOut"
    Assert-True ($docBeforeOut -match 'WARN: \.ai-workspace/context/ not found' -and $docBeforeOut -match 'InitHost') "Doctor before InitHost must warn and suggest InitHost: $docBeforeOut"

    # Step 2: InitHost (Solo mode, no .ai-stack)
    $initOut = (& (Join-Path $wsE2E 'ai-sop.ps1') InitHost -CollaborationMode Solo *>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "InitHost must succeed on pure Go/Python repo: $initOut"
    Assert-True (Test-Path -LiteralPath (Join-Path $wsE2E '.ai-specs/features') -PathType Container) 'InitHost must create .ai-specs/features/'
    $giContent = [System.IO.File]::ReadAllText((Join-Path $wsE2E '.gitignore'))
    foreach ($ignoreRule in @(
        '.ai-workspace/.runtime/', '.ai-specs/.runtime/', '.ai-sop/', '.ai-stack/',
        '.ai-sop-staging/', '.agents/', '.claude/', '.codex/', '.cursor/',
        '.github/hooks/ai-sop.json', '.pi/'
    )) {
        Assert-True ($giContent -match [regex]::Escape($ignoreRule)) "Solo .gitignore missing required P0-4 rule: $ignoreRule"
    }

    # Step 3: Doctor after InitHost -> PASS (exit 0, all required context present)
    $docAfterOut = (& (Join-Path $wsE2E 'ai-sop.ps1') Doctor *>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Doctor after InitHost must exit 0: $docAfterOut"
    Assert-True ($docAfterOut -match 'Required context.*all \d+ required context file\(s\) present') "Doctor must confirm all required context files present: $docAfterOut"
    Assert-True ($docAfterOut -match 'Specs layout.*\.ai-specs/') "Doctor must recognize .ai-specs/ layout: $docAfterOut"

    # Step 4: Task Start -> Edit -> Task Run (with env injection check) -> RecordSync -> Complete
    $startOut = (& (Join-Path $wsE2E 'ai-sop.ps1') Task -Operation Start -Feature PyGoDemo -TaskId demo-1 -Objective 'Pure Go/Python E2E' -Agent CODEX 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Task Start failed: $startOut"
    Assert-True (Test-Path -LiteralPath (Join-Path $wsE2E '.ai-specs/features/PyGoDemo/tasks/demo-1/task.json') -PathType Leaf) 'Task record must be created under .ai-specs/features/PyGoDemo'

    Write-Utf8Lf (Join-Path $wsE2E 'src/service.py') "def greet():`n    return 'hello-3layer'`n"

    $envCheckCmd = 'if ($env:AI_SOP_WORKSPACE_ROOT -and $env:AI_SOP_FEATURE -eq "PyGoDemo" -and $env:AI_SOP_TASK_ID -eq "demo-1" -and $env:AI_SOP_SPEC_DIR -match "\.ai-specs") { exit 0 } else { exit 9 }'
    $runCompileOut = (& (Join-Path $wsE2E 'ai-sop.ps1') Task -Operation Run -Feature PyGoDemo -TaskId demo-1 -Agent CODEX -Kind compile -Batch main -Executable pwsh -Arguments @('-NoProfile','-Command',$envCheckCmd) 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Task Run compile + env injection check failed: $runCompileOut"

    $runTestOut = (& (Join-Path $wsE2E 'ai-sop.ps1') Task -Operation Run -Feature PyGoDemo -TaskId demo-1 -Agent CODEX -Kind test -Batch unit -Executable pwsh -Arguments @('-NoProfile','-Command','exit 0') 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Task Run test failed: $runTestOut"

    $syncOut = (& (Join-Path $wsE2E 'ai-sop.ps1') Task -Operation RecordSync -Feature PyGoDemo -TaskId demo-1 -Agent CODEX -Documentation UNCHANGED -Tests UPDATED -Summary 'Pure Go/Python E2E verified' 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Task RecordSync failed: $syncOut"

    $completeOut = (& (Join-Path $wsE2E 'ai-sop.ps1') Task -Operation Complete -Feature PyGoDemo -TaskId demo-1 -Agent CODEX 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Task Complete failed: $completeOut"
    Assert-True ($completeOut -match 'TASK_COMPLETED:PyGoDemo/demo-1 tier=T2 status=DONE') "Unexpected Complete output: $completeOut"

    # Step 5: export-review.ps1 works in Solo mode when .ai-specs is NOT an independent git repo
    $exportOut = (& (Join-Path $e2eSop 'scripts/export-review.ps1') -WorkspacePath $wsE2E -Feature PyGoDemo -TaskId demo-1 2>&1 | Out-String) | ConvertFrom-Json
    Assert-Equal $exportOut.taskStatus 'DONE' 'export-review must work in Solo .ai-specs layout'
    Assert-Equal $exportOut.repositories[0].status 'AVAILABLE' 'export-review host repo must be AVAILABLE'

    # =========================================================================
    # 9. Solo .gitmodules symmetry & non-git .ai-stack guard in InitHost
    # =========================================================================
    $wsSoloSub = Join-Path $TestRoot 'ws-solo-submodule'
    [System.IO.Directory]::CreateDirectory($wsSoloSub) | Out-Null
    Write-Utf8Lf (Join-Path $wsSoloSub '.gitmodules') "[submodule `".ai-sop`"]`n`tpath = .ai-sop`n`turl = https://example.com/agent-sop.git`n"
    $soloSubOut = (& (Join-Path $RepoRoot 'scripts/init-host-generic.ps1') -WorkspaceRoot $wsSoloSub -CollaborationMode Solo *>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "init-host-generic Solo with .ai-sop submodule failed: $soloSubOut"
    $soloSubGi = [System.IO.File]::ReadAllText((Join-Path $wsSoloSub '.gitignore'))
    Assert-True ($soloSubGi -notmatch '(?m)^\.ai-sop/$') "Solo .gitignore must omit .ai-sop/ when .gitmodules declares .ai-sop: $soloSubGi"
    Assert-True ($soloSubGi -match '(?m)^\.ai-stack/$') "Solo .gitignore must still ignore .ai-stack/: $soloSubGi"

    $wsPlainStack = Join-Path $TestRoot 'ws-plain-stack-dir'
    [System.IO.Directory]::CreateDirectory($wsPlainStack) | Out-Null
    & git -C $wsPlainStack init -q
    & git -C $wsPlainStack config user.email 'test@example.com'
    & git -C $wsPlainStack config user.name 'Test'
    Write-Utf8Lf (Join-Path $wsPlainStack 'README.md') "# Host`n"
    & git -C $wsPlainStack add -A
    & git -C $wsPlainStack commit -qm 'init'
    $plainSop = Join-Path $wsPlainStack '.ai-sop'
    [System.IO.Directory]::CreateDirectory($plainSop) | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $RepoRoot $sub) -Destination (Join-Path $plainSop $sub) -Recurse
    }
    Invoke-AiSopGenerateProjections -WorkspaceRoot $wsPlainStack -Manifest $manifest -SopRoot $plainSop | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $wsPlainStack '.ai-stack')) | Out-Null
    Write-Utf8Lf (Join-Path $wsPlainStack '.ai-stack/notes.txt') "plain directory, not a git repo`n"
    $plainStackOut = (& (Join-Path $wsPlainStack 'ai-sop.ps1') InitHost -Stack 'https://example.invalid/stack.git' -StackRef 'v1.0.0' *>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $plainStackOut -match 'STACK_NOT_GIT_REPO') "InitHost -Stack -StackRef must fail safely with STACK_NOT_GIT_REPO when existing .ai-stack lacks .git: $plainStackOut"

    # check-workspace-base.ps1: non-markdown #L70 links pass; missing #anchor on heading-less markdown fails cleanly (no null crash)
    $wsBaseAnchor = Join-Path $TestRoot 'ws-base-anchor'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsBaseAnchor '.ai-workspace/context')) | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $wsBaseAnchor 'src')) | Out-Null
    Write-Utf8Lf (Join-Path $wsBaseAnchor 'src/Demo.java') "class Demo {}`n"
    Write-Utf8Lf (Join-Path $wsBaseAnchor '.ai-workspace/context/plain.md') "No headings here.`n"
    Write-Utf8Lf (Join-Path $wsBaseAnchor '.ai-workspace/context/project-summary.md') "<!-- context-meta owner:team expiresAt:2027-06 -->`n# Summary`n"
    Write-Utf8Lf (Join-Path $wsBaseAnchor '.ai-workspace/context/coding-style.md') "<!-- context-meta owner:team expiresAt:2027-06 -->`n# Style`n"
    Write-Utf8Lf (Join-Path $wsBaseAnchor '.ai-workspace/context/project-tooling.md') "<!-- context-meta owner:team expiresAt:2027-06 -->`n# Tooling`n"
    Write-Utf8Lf (Join-Path $wsBaseAnchor '.ai-workspace/context/README.md') "<!-- context-meta owner:team expiresAt:2027-06 -->`nSee [Demo.java](../../src/Demo.java#L1).`n"
    $codeAnchorOut = (& (Join-Path $RepoRoot 'scripts/check-workspace-base.ps1') -WorkspaceRoot $wsBaseAnchor -Mode Contract -SkipVerify *>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "check-workspace-base must accept non-md line anchor links like Demo.java#L1: $codeAnchorOut"

    Write-Utf8Lf (Join-Path $wsBaseAnchor '.ai-workspace/context/README.md') "<!-- context-meta owner:team expiresAt:2027-06 -->`nSee [plain.md](plain.md#missing).`n"
    $badMdAnchorOut = (& (Join-Path $RepoRoot 'scripts/check-workspace-base.ps1') -WorkspaceRoot $wsBaseAnchor -Mode Contract -SkipVerify *>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $badMdAnchorOut -match 'missing anchor #missing') "check-workspace-base must report missing anchor cleanly on heading-less markdown (no null method crash): $badMdAnchorOut"

    # =========================================================================
    # 6. Post-Phase3 Audit Regressions (empty specs default, Owner migration,
    #    Check whitelist, git status -sb, gitignore, custom dedup, stack check,
    #    overlay helper files, SVN rollback)
    # =========================================================================
    # 6a. Empty workspace defaults to .ai-specs (not legacy .ai-workspace/specs)
    $wsEmptySpecs = Join-Path $TestRoot 'ws-empty-specs'
    [System.IO.Directory]::CreateDirectory($wsEmptySpecs) | Out-Null
    Assert-Equal (Get-AiSopSpecsRelativeRoot -WorkspaceRoot $wsEmptySpecs) '.ai-specs' 'Empty workspace must default to .ai-specs'
    Assert-Equal (Resolve-AiSopSpecsRoot -WorkspaceRoot $wsEmptySpecs) (Resolve-PhysicalPathIdentity (Join-Path $wsEmptySpecs '.ai-specs')) 'Resolve-AiSopSpecsRoot on empty workspace must default to .ai-specs'

    # 6b. Test-AiSopOwnerSpecDirectoryCompatible (2-layer -> 3-layer migration)
    $wsMig = Join-Path $TestRoot 'ws-owner-migration'
    $oldSpec = Join-Path $wsMig '.ai-workspace/specs/features/MigratedFeat'
    $newSpec = Join-Path $wsMig '.ai-specs/features/MigratedFeat'
    $otherFeatSpec = Join-Path $wsMig '.ai-specs/features/OtherFeat'
    $nonCanonSpec = Join-Path $wsMig 'random/features/MigratedFeat'
    [System.IO.Directory]::CreateDirectory($newSpec) | Out-Null
    Assert-True (Test-AiSopOwnerSpecDirectoryCompatible -OwnerSpecDirectory $oldSpec -ResolvedSpecDirectory $newSpec -Feature 'MigratedFeat' -WorkspaceRoot $wsMig) 'Legacy .ai-workspace/specs owner must be compatible with migrated .ai-specs for same Feature+Workspace'
    Assert-True (-not (Test-AiSopOwnerSpecDirectoryCompatible -OwnerSpecDirectory $otherFeatSpec -ResolvedSpecDirectory $newSpec -Feature 'MigratedFeat' -WorkspaceRoot $wsMig)) 'Cross-feature specDirectory must be rejected'
    Assert-True (-not (Test-AiSopOwnerSpecDirectoryCompatible -OwnerSpecDirectory $nonCanonSpec -ResolvedSpecDirectory $newSpec -Feature 'MigratedFeat' -WorkspaceRoot $wsMig)) 'Non-canonical specDirectory must be rejected'

    # 6c. task-entry-command.ps1 allows ./ai-sop.ps1 Check (valid args) and rejects invalid -Mode
    . (Join-Path $ScriptsRoot 'task-entry-command.ps1')
    $wsCheckCmd = Join-Path $TestRoot 'ws-check-cmd'
    [System.IO.Directory]::CreateDirectory($wsCheckCmd) | Out-Null
    Write-Utf8Lf (Join-Path $wsCheckCmd 'ai-sop.ps1') "# stub`n"
    $checkAllowed = Get-AiSopTaskEntryCommand -CommandText 'pwsh -NoProfile -File ./ai-sop.ps1 Check -Mode Syntax -SkipVerify' -WorkspacePath $wsCheckCmd -Agent 'CODEX'
    Assert-True ($null -ne $checkAllowed -and $checkAllowed.operation -eq 'Check' -and $checkAllowed.reasonCode -eq 'SOP_DIAGNOSTIC_COMMAND') 'Check action must be whitelisted as SOP_DIAGNOSTIC_COMMAND'
    $checkInvalidMode = Get-AiSopTaskEntryCommand -CommandText 'pwsh -NoProfile -File ./ai-sop.ps1 Check -Mode InvalidMode' -WorkspacePath $wsCheckCmd -Agent 'CODEX'
    Assert-True ($null -eq $checkInvalidMode) 'Check action with invalid -Mode must be rejected'

    # 6d. read-only-shell.ps1 allows git status -sb and -bs
    . (Join-Path $ScriptsRoot 'read-only-shell.ps1')
    $gitSb = Get-AiSopReadOnlyShellInput -CommandText 'git status -sb' -WorkspacePath $wsCheckCmd -Cwd $wsCheckCmd -ToolArguments @{ command = 'git status -sb'; shell = 'pwsh'; workdir = $wsCheckCmd } -Agent 'CODEX'
    Assert-True ($null -ne $gitSb) 'git status -sb must be allowed by read-only-shell'
    $gitBs = Get-AiSopReadOnlyShellInput -CommandText 'git status -bs' -WorkspacePath $wsCheckCmd -Cwd $wsCheckCmd -ToolArguments @{ command = 'git status -bs'; shell = 'pwsh'; workdir = $wsCheckCmd } -Agent 'CODEX'
    Assert-True ($null -ne $gitBs) 'git status -bs must be allowed by read-only-shell'

    # 6e. init-host-generic.ps1 ignores .github/hook-wrapper.ps1, normalizes trailing slash dedup, creates sub-gitignores
    $wsGi = Join-Path $TestRoot 'ws-gi-dedup'
    [System.IO.Directory]::CreateDirectory($wsGi) | Out-Null
    Write-Utf8Lf (Join-Path $wsGi '.gitignore') ".ai-workspace`n.claude`n"
    $giOut = (& (Join-Path $ScriptsRoot 'init-host-generic.ps1') -WorkspaceRoot $wsGi -CollaborationMode Team *>&1) | Out-String
    $giObj = $giOut | ConvertFrom-Json
    Assert-Equal $giObj.status 'OK' "init-host-generic Team failed: $giOut"
    $giText = [System.IO.File]::ReadAllText((Join-Path $wsGi '.gitignore'))
    Assert-True ($giText -match '(?m)^\.github/hook-wrapper\.ps1$') 'init-host-generic must ignore .github/hook-wrapper.ps1'
    Assert-True ($giText -notmatch '(?m)^\.ai-workspace/$') 'init-host-generic must not duplicate .ai-workspace/ when .ai-workspace exists'
    Assert-True ($giText -notmatch '(?m)^\.claude/$') 'init-host-generic must not duplicate .claude/ when .claude exists'
    Assert-True (Test-Path -LiteralPath (Join-Path $wsGi '.ai-workspace/.gitignore') -PathType Leaf) 'init-host-generic must generate .ai-workspace/.gitignore'
    Assert-True (Test-Path -LiteralPath (Join-Path $wsGi '.ai-specs/.gitignore') -PathType Leaf) 'init-host-generic must generate .ai-specs/.gitignore'
    $specsGiText = [System.IO.File]::ReadAllText((Join-Path $wsGi '.ai-specs/.gitignore'))
    Assert-True ($specsGiText -match '(?m)^\.workflow-owner\.json$') 'init-host-generic .ai-specs/.gitignore must ignore .workflow-owner.json'
    Assert-True ($specsGiText -match '(?m)^\*\.log$') 'init-host-generic .ai-specs/.gitignore must ignore *.log'

    # 6f. project-policy.ps1 deduplicates identical riskPatterns.custom entries across L2 and L3
    $wsDedup = Join-Path $TestRoot 'ws-custom-dedup'
    Write-Utf8Lf (Join-Path $wsDedup '.ai-stack/stack-policy.json') (@{
        schemaVersion = '1.0'
        riskPatterns = @{ custom = @(@{ trigger = 'DUP_TRIG'; pattern = '(?m)\bfoo\b'; detail = 'L2 detail' }) }
    } | ConvertTo-Json -Depth 6)
    Write-Utf8Lf (Join-Path $wsDedup '.ai-workspace/context/project-policy.json') (@{
        schemaVersion = '1.0'
        riskPatterns = @{ custom = @(@{ trigger = 'DUP_TRIG'; pattern = '(?m)\bfoo\b'; detail = 'L3 override detail' }) }
    } | ConvertTo-Json -Depth 6)
    $effDedup = Get-AiSopEffectiveProjectPolicy -WorkspaceRoot $wsDedup
    Assert-Equal @($effDedup.riskPatterns.custom).Count 1 'Identical riskPatterns.custom entries must be deduplicated across layers'
    Assert-Equal $effDedup.riskPatterns.custom[0].detail 'L3 override detail' 'L3 custom detail should override L2 for deduplicated trigger+pattern'

    # 6g. check-workspace-base.ps1 scans .ai-stack/scripts/*.ps1, .ai-stack/{rules,skills} links, and multiline context-meta
    $wsStackCheck = Join-Path $TestRoot 'ws-stack-check'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsStackCheck '.ai-workspace/context')) | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $wsStackCheck '.ai-stack/scripts')) | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $wsStackCheck '.ai-stack/rules')) | Out-Null
    Write-Utf8Lf (Join-Path $wsStackCheck 'pom.xml') '<project/>'
    Write-Utf8Lf (Join-Path $wsStackCheck '.ai-workspace/context/README.md') "<!-- context-meta`n  owner:team`n  expiresAt:2027-06`n  anchors:pom.xml`n-->`n# Context`n"
    Write-Utf8Lf (Join-Path $wsStackCheck '.ai-workspace/context/project-summary.md') "<!-- context-meta owner:team expiresAt:2027-06 -->`n# Summary`n"
    Write-Utf8Lf (Join-Path $wsStackCheck '.ai-workspace/context/coding-style.md') "<!-- context-meta owner:team expiresAt:2027-06 -->`n# Style`n"
    Write-Utf8Lf (Join-Path $wsStackCheck '.ai-workspace/context/project-tooling.md') "<!-- context-meta owner:team expiresAt:2027-06 -->`n# Tooling`n"
    Write-Utf8Lf (Join-Path $wsStackCheck '.ai-stack/scripts/good.ps1') "Write-Output 'ok'`n"
    Write-Utf8Lf (Join-Path $wsStackCheck '.ai-stack/rules/r.md') "# Rule`nSee [missing](missing.md).`n"
    $stackBadLinkOut = (& (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsStackCheck -Mode All -SkipVerify *>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $stackBadLinkOut -match 'target missing') "check-workspace-base must scan .ai-stack/rules markdown links: $stackBadLinkOut"
    Write-Utf8Lf (Join-Path $wsStackCheck '.ai-stack/rules/r.md') "# Rule`n"
    Write-Utf8Lf (Join-Path $wsStackCheck '.ai-stack/scripts/bad.ps1') "function Broken {`n"
    $stackBadAstOut = (& (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsStackCheck -Mode Syntax -SkipVerify *>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $stackBadAstOut -match 'bad\.ps1') "check-workspace-base must scan .ai-stack/scripts PowerShell AST: $stackBadAstOut"
    Remove-Item -LiteralPath (Join-Path $wsStackCheck '.ai-stack/scripts/bad.ps1') -Force
    $stackCleanOut = (& (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsStackCheck -Mode All -SkipVerify *>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "check-workspace-base must pass clean .ai-stack + multiline context-meta: $stackCleanOut"

    # 6h. Overlay-AiSopDirectoryProjection skips top-level README.md / .gitkeep without AI_SOP_SKILL_CONFLICT
    $wsOverlayAux = Join-Path $TestRoot 'ws-overlay-aux'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsOverlayAux '.ai-stack/skills')) | Out-Null
    Write-Utf8Lf (Join-Path $wsOverlayAux '.ai-stack/skills/README.md') "# Stack skills`n"
    Write-Utf8Lf (Join-Path $wsOverlayAux '.ai-stack/skills/.gitkeep') ""
    $auxCoreDir = Join-Path $TestRoot 'aux-core-skills'
    $auxTargetDir = Join-Path $TestRoot 'aux-target-skills'
    [System.IO.Directory]::CreateDirectory($auxCoreDir) | Out-Null
    [System.IO.Directory]::CreateDirectory($auxTargetDir) | Out-Null
    Write-Utf8Lf (Join-Path $auxCoreDir 'README.md') "# Core skills`n"
    $auxOverlaid = Overlay-AiSopDirectoryProjection -SourcePath (Join-Path $wsOverlayAux '.ai-stack/skills') -TargetPath $auxTargetDir -CoreSourcePath $auxCoreDir -Kind 'skills'
    Assert-Equal @($auxOverlaid).Count 0 'Top-level README.md/.gitkeep in overlay skills dir must be skipped without conflict'

    # 6i. Restore-AiSopInstallTransactions rolls back svn-directory from .ai-sop-staging/backup-<txId>
    $wsSvnRec = Join-Path $TestRoot 'ws-svn-recover'
    $svnTxId = 'tx-svn-rollback-test'
    $svnTxDir = Join-Path $wsSvnRec ".ai-sop-staging/transactions/$svnTxId"
    $svnBackup = Join-Path $wsSvnRec ".ai-sop-staging/backup-$svnTxId"
    $svnCurrent = Join-Path $wsSvnRec '.ai-sop'
    [System.IO.Directory]::CreateDirectory($svnTxDir) | Out-Null
    [System.IO.Directory]::CreateDirectory($svnBackup) | Out-Null
    [System.IO.Directory]::CreateDirectory($svnCurrent) | Out-Null
    Write-Utf8Lf (Join-Path $svnBackup 'marker.txt') 'original-backup'
    Write-Utf8Lf (Join-Path $svnCurrent 'marker.txt') 'broken-new'
    Write-Utf8Lf (Join-Path $svnTxDir 'journal.json') (@{
        schemaVersion = '1.0'
        transactionId = $svnTxId
        mode = 'Svn'
        action = 'Install'
        workspaceRoot = $wsSvnRec
        sourceUrl = 'https://example.invalid/agent-sop.git'
        sourceCommit = ('a' * 40)
        phase = 'PREPARED'
        createdAt = [DateTimeOffset]::UtcNow.ToString('o')
        committedAt = ''
        finalStateSha256 = ''
        items = @(@{
            kind = 'svn-directory'
            targetPath = '.ai-sop'
            beforeSha256 = ('b' * 40)
            afterSha256 = ('a' * 40)
            backupPath = 'backup'
            applied = $true
        })
    } | ConvertTo-Json -Depth 8)
    Restore-AiSopInstallTransactions -WorkspaceRoot $wsSvnRec -ClaudeRoot (Join-Path $wsSvnRec '.claude')
    Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $svnCurrent 'marker.txt')).Trim()) 'original-backup' 'Restore-AiSopInstallTransactions must restore svn-directory from .ai-sop-staging/backup-<txId>'

    # 6j. 2->3 layer migrated ACTIVE Owner + expired session -> same-agent Resume (RebindSession) normalizes specDirectory and passes Guard
    $env:CODEX_SESSION_ID = 'e2e-mig-rebind-sess-1'
    $migStartOut = (& (Join-Path $wsE2E 'ai-sop.ps1') Task -Operation Start -Feature PyGoDemo -TaskId mig-rebind-1 -Objective 'Migration RebindSession regression' -Agent CODEX 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Task Start for 6j failed: $migStartOut"
    $migOwnerPath = Join-Path $env:AI_SOP_OWNER_REGISTRY 'pygodemo.json'
    $migOwnerObj = Get-Content -Raw -LiteralPath $migOwnerPath | ConvertFrom-Json
    $legacySpecDir = Join-Path $wsE2E '.ai-workspace\specs\features\PyGoDemo'
    $canonicalSpecDir = Join-Path $wsE2E '.ai-specs\features\PyGoDemo'
    $migOwnerObj.specDirectory = $legacySpecDir
    Write-Utf8Lf $migOwnerPath ($migOwnerObj | ConvertTo-Json -Depth 10)
    $oldSessKey = [string]$migOwnerObj.sessionBinding.sessionKey
    $oldSessPath = Join-Path $env:AI_SOP_SESSION_REGISTRY "$oldSessKey.json"
    $oldSessObj = Get-Content -Raw -LiteralPath $oldSessPath | ConvertFrom-Json
    $oldSessObj.expiresAt = '2020-01-01T00:00:00.0000000+00:00'
    Write-Utf8Lf $oldSessPath ($oldSessObj | ConvertTo-Json -Depth 10)

    $env:CODEX_SESSION_ID = 'e2e-mig-rebind-sess-2'
    $migResumeOut = (& (Join-Path $wsE2E 'ai-sop.ps1') Task -Operation Resume -Feature PyGoDemo -TaskId mig-rebind-1 -Agent CODEX 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Same-agent Resume (RebindSession) after 2->3 migration failed: $migResumeOut"
    $migOwnerAfter = Get-Content -Raw -LiteralPath $migOwnerPath | ConvertFrom-Json
    Assert-Equal $migOwnerAfter.specDirectory $canonicalSpecDir 'RebindSession must normalize legacy 2-layer specDirectory to canonical .ai-specs path'

    . (Join-Path $ScriptsRoot 'guard-production-edit.ps1')
    $guardEvent = [pscustomobject][ordered]@{
        agent                      = 'CODEX'
        nativeShape                = 'CODEX_PRE_TOOL_USE'
        event                      = 'PRE_TOOL_USE'
        nativeSessionId            = 'e2e-mig-rebind-sess-2'
        generationId               = 'mig-rebind-gen'
        workspacePath              = $wsE2E
        workspaceRoots             = @($wsE2E)
        cwd                        = $wsE2E
        normalizedTimestampEpochMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        timestampSource            = 'FIXTURE'
        toolName                   = 'Edit'
        toolClass                  = 'FILE_EDIT'
        targetPaths                = @((Join-Path $wsE2E 'src/service.py'))
    }
    $guardDecision = Get-AiSopExactOwnerDecision -HookEvent $guardEvent -AcceptedAt ([DateTimeOffset]::UtcNow) -DeadlineUtc ([DateTimeOffset]::UtcNow.AddSeconds(15))
    Assert-Equal $guardDecision.Decision 'ALLOW' "Guard must ALLOW edit after same-agent RebindSession migration (got $($guardDecision.Decision)/$($guardDecision.ReasonCode))"

    # 6k. Same-session Validate after 2->3 migration must also normalize owner.specDirectory (P1-6)
    $migOwnerVal = Get-Content -Raw -LiteralPath $migOwnerPath | ConvertFrom-Json
    $migOwnerVal.specDirectory = $legacySpecDir
    Write-Utf8Lf $migOwnerPath ($migOwnerVal | ConvertTo-Json -Depth 10)
    $migValOut = (& (Join-Path $wsE2E 'ai-sop.ps1') Task -Operation Resume -Feature PyGoDemo -TaskId mig-rebind-1 -Agent CODEX 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Same-session Resume (Validate) after 2->3 migration failed: $migValOut"
    $migOwnerValAfter = Get-Content -Raw -LiteralPath $migOwnerPath | ConvertFrom-Json
    Assert-Equal $migOwnerValAfter.specDirectory $canonicalSpecDir 'Validate must normalize legacy 2-layer specDirectory to canonical .ai-specs path'

    # 6l. workflow-state.ps1 Owner 1.1 mutation under flat .ai-specs/features/<F> (P0-1)
    Write-Utf8Lf (Join-Path $canonicalSpecDir '01_server_rules.md') "# Rules`n- BR-01: demo rule`n"
    Write-Utf8Lf (Join-Path $canonicalSpecDir '06_design_contract.md') "# Design`n- DC-01: demo design`n"
    $wfStatePath = Join-Path $canonicalSpecDir '00_workflow_state.json'
    $wfStateOut = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'workflow-state.ps1') `
        -Operation InitApproval -Path $wfStatePath -Feature PyGoDemo `
        -OwnerWorkflow SUPERPOWERS -OwnerAgent CODEX -OwnerId ([string]$migOwnerValAfter.ownerId) 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "workflow-state.ps1 InitApproval under .ai-specs/features must succeed with Owner 1.1: $wfStateOut"
    Assert-True (Test-Path -LiteralPath $wfStatePath -PathType Leaf) 'workflow-state.ps1 must write 00_workflow_state.json under .ai-specs/features'

    # 6m. workflow-command-grant.ps1 Get-AiSopWorkflowGrantIntentFromParameters under flat .ai-specs/features/<F> (P0-2)
    . (Join-Path $ScriptsRoot 'workflow-command-grant.ps1')
    $flatIntent = Get-AiSopWorkflowGrantIntentFromParameters `
        -GrantOperation Validate `
        -SpecDirectory $canonicalSpecDir `
        -Feature PyGoDemo `
        -Workflow SUPERPOWERS `
        -Agent CODEX `
        -OwnerId ([string]$migOwnerValAfter.ownerId)
    Assert-Equal $flatIntent.workspacePath (Resolve-PhysicalPathIdentity -Path $wsE2E) 'CommandGrant parameter intent must resolve flat .ai-specs workspace root accurately'

    # 6n. InitHost in fresh pwsh ($LASTEXITCODE=$null) with no -Stack must still complete generic backfill + projections + Doctor (P0-3)
    $wsFreshInit = Join-Path $TestRoot 'ws-fresh-init-null-exit'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsFreshInit '.ai-sop')) | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $RepoRoot $sub) -Destination (Join-Path $wsFreshInit ".ai-sop/$sub") -Recurse
    }
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/root/ai-sop.ps1') -Destination (Join-Path $wsFreshInit 'ai-sop.ps1')
    Write-Utf8Lf (Join-Path $wsFreshInit 'tools/ai-sop/ai-sop.lock.json') '{"schemaVersion":"1.0"}'
    $freshInitOut = (& pwsh -NoProfile -File (Join-Path $wsFreshInit 'ai-sop.ps1') InitHost -CollaborationMode Solo 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Fresh-process InitHost (null LASTEXITCODE) must succeed: $freshInitOut"
    Assert-True ($freshInitOut -match 'Post-InitHost self-check' -and (Test-Path -LiteralPath (Join-Path $wsFreshInit '.claude/skills') -PathType Container)) "Fresh-process InitHost must run projections and Doctor: $freshInitOut"

    # 6o. Verify & Diagnostics detect 3-layer skill projection drift + Doctor surfaces [WARN] from doctor-stack.ps1 (A-1/P1-5/A-6)
    Write-Utf8Lf (Join-Path $wsFreshInit '.ai-workspace/skills/custom-demo/SKILL.md') "---`nname: custom-demo`n---`nv1`n"
    $driftsBefore = @(Get-AiSopDirectoryProjectionDrifts -WorkspaceRoot $wsFreshInit -SopRoot (Join-Path $wsFreshInit '.ai-sop'))
    Assert-True ($driftsBefore.Count -gt 0 -and ($driftsBefore -join ';') -match 'SKILL_PROJECTION_STALE') "3-layer drift check must detect unprojected L3 skill: $($driftsBefore -join ';')"
    # Binary-safe projection test (P2-4)
    $binBytes = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01, 0x0D, 0x0A, 0xFF)
    [System.IO.File]::WriteAllBytes((Join-Path $wsFreshInit '.ai-workspace/skills/custom-demo/icon.png'), $binBytes)
    $manifestObj = Get-Content -Raw -LiteralPath (Join-Path $wsFreshInit '.ai-sop/distribution/project-manifest.json') | ConvertFrom-Json
    $null = Invoke-AiSopGenerateProjections -WorkspaceRoot $wsFreshInit -Manifest $manifestObj -SopRoot (Join-Path $wsFreshInit '.ai-sop')
    $projBin = [System.IO.File]::ReadAllBytes((Join-Path $wsFreshInit '.claude/skills/custom-demo/icon.png'))
    Assert-Equal ([Convert]::ToHexString($projBin)) ([Convert]::ToHexString($binBytes)) 'Directory projection must preserve binary file bytes without UTF-8/LF corruption'
    $driftsAfter = @(Get-AiSopDirectoryProjectionDrifts -WorkspaceRoot $wsFreshInit -SopRoot (Join-Path $wsFreshInit '.ai-sop'))
    Assert-Equal $driftsAfter.Count 0 "3-layer drift check must pass after projection refresh: $($driftsAfter -join ';')"

    # Doctor surfacing [WARN] from doctor-stack.ps1
    [System.IO.Directory]::CreateDirectory((Join-Path $wsFreshInit '.ai-stack/scripts')) | Out-Null
    Write-Utf8Lf (Join-Path $wsFreshInit '.ai-stack/scripts/doctor-stack.ps1') "param([string]`$WorkspaceRoot)`nWrite-Output '[PASS] JDK Toolchain ok'`nWrite-Output '[WARN] JDK Version Match WARN: legacy target'`nexit 0`n"
    $docWarnOut = (& pwsh -NoProfile -File (Join-Path $wsFreshInit 'ai-sop.ps1') Doctor 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -eq 0 -and $docWarnOut -match 'Stack Doctor\s+WARN:') "Doctor must surface [WARN] from doctor-stack.ps1 as WARN: $docWarnOut"

    # 6p. InitHost -Stack origin mismatch without -Force must fail STACK_ORIGIN_MISMATCH (A-5)
    $otherOrigin = Join-Path $TestRoot 'other-stack-origin'
    [System.IO.Directory]::CreateDirectory($otherOrigin) | Out-Null
    & git -C $otherOrigin init -q | Out-Null
    $mismatchOut = (& pwsh -NoProfile -File (Join-Path $wsSync 'ai-sop.ps1') InitHost -Stack $otherOrigin -CollaborationMode Solo 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $mismatchOut -match 'STACK_ORIGIN_MISMATCH') "InitHost with different -Stack URL without -Force must fail STACK_ORIGIN_MISMATCH: $mismatchOut"

    # 6q. project-policy.ps1 solo-unreviewed defaults aiWorkspace/aiSpecs to shared-repo & rejects empty requiredContextFiles (P2-6)
    $wsPolEdge = Join-Path $TestRoot 'ws-policy-edge'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsPolEdge '.ai-workspace/context')) | Out-Null
    Write-Utf8Lf (Join-Path $wsPolEdge '.ai-workspace/context/project-policy.json') '{"schemaVersion":"1.0","requiredContextFiles":[],"vcsDeliveryPolicy":{"collaborationMode":"solo-unreviewed"}}'
    $edgePol = Get-AiSopEffectiveProjectPolicy -WorkspaceRoot $wsPolEdge
    Assert-True (@($edgePol.requiredContextFiles).Count -gt 0) 'Empty requiredContextFiles must fail-closed and preserve baseline'
    Assert-Equal $edgePol.vcsDeliveryPolicy.aiWorkspace 'shared-repo' 'solo-unreviewed without aiWorkspace override must default to shared-repo'
    Assert-Equal $edgePol.vcsDeliveryPolicy.aiSpecs 'shared-repo' 'solo-unreviewed without aiSpecs override must default to shared-repo'

    # 6r. Guard allows 2->3 migrated owner immediately before Validate (P1-3)
    $migOwnerDirect = Get-Content -Raw -LiteralPath $migOwnerPath | ConvertFrom-Json
    $migOwnerDirect.specDirectory = $legacySpecDir
    Write-Utf8Lf $migOwnerPath ($migOwnerDirect | ConvertTo-Json -Depth 10)
    $directGuardDec = Get-AiSopExactOwnerDecision -HookEvent $guardEvent -AcceptedAt ([DateTimeOffset]::UtcNow) -DeadlineUtc ([DateTimeOffset]::UtcNow.AddSeconds(15))
    Assert-Equal $directGuardDec.Decision 'ALLOW' "Guard must ALLOW 2->3 migrated owner immediately (got $($directGuardDec.Decision)/$($directGuardDec.ReasonCode))"
    # Restore canonical specDirectory
    $migOwnerDirect.specDirectory = $canonicalSpecDir
    Write-Utf8Lf $migOwnerPath ($migOwnerDirect | ConvertTo-Json -Depth 10)

    # 6s. InitHost -CollaborationMode Solo -Force cleans Team .gitignore entries even when L2 stack init-host.ps1 ran (R2 P1-1 / P2-7)
    Write-Utf8Lf (Join-Path $wsSync '.gitignore') ".ai-workspace/`n/.ai-specs/`n.ai-workspace/.runtime/`n"
    $soloForceOut = (& pwsh -NoProfile -File (Join-Path $wsSync 'ai-sop.ps1') InitHost -CollaborationMode Solo -Force 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "InitHost -CollaborationMode Solo -Force with L2 stack must succeed: $soloForceOut"
    $soloForceGi = [System.IO.File]::ReadAllText((Join-Path $wsSync '.gitignore'))
    Assert-True (($soloForceGi -notmatch '(?m)^/?\.ai-workspace/?$') -and ($soloForceGi -notmatch '(?m)^/?\.ai-specs/?$')) "Team->Solo -Force with L2 stack must remove top-level .ai-workspace/.ai-specs ignores: $soloForceGi"

    # 6t. SVN bootstrap fails closed and removes .ai-sop when locked commit does not exist (R2 P1-2/3)
    $wsBadSvn = Join-Path $TestRoot 'ws-bad-svn-boot'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsBadSvn 'tools/ai-sop')) | Out-Null
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/tools/install-ai-sop.ps1') -Destination (Join-Path $wsBadSvn 'tools/ai-sop/install-ai-sop.ps1')
    Write-Utf8Lf (Join-Path $wsBadSvn 'tools/ai-sop/ai-sop.lock.json') (@{
        schemaVersion = '1.0'
        sourceUrl = $stackOrigin
        commit = ('a' * 40)
        manifest = @{ path = 'distribution/project-manifest.json'; blobSha256 = ('b' * 64) }
        core = @{ path = 'distribution/install-ai-sop-core.ps1'; blobSha256 = ('b' * 64) }
        bootstrap = @{ path = 'distribution/bootstrap/install-ai-sop.ps1'; blobSha256 = ('b' * 64) }
        certification = @{ path = 'distribution/harness-certification.json'; blobSha256 = ('b' * 64) }
    } | ConvertTo-Json -Depth 6)
    $badBootOut = (& pwsh -NoProfile -File (Join-Path $wsBadSvn 'tools/ai-sop/install-ai-sop.ps1') -Mode Svn -Action Install -WorkspaceRoot $wsBadSvn -OutputFormat Json 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and -not (Test-Path -LiteralPath (Join-Path $wsBadSvn '.ai-sop'))) "SVN bootstrap must fail closed and clean up .ai-sop on checkout failure: $badBootOut"

    # 6u. Round-4: InitHost -StackRef without -Stack switches existing .ai-stack and fails STACK_MISSING when absent
    $refOnlyOut = (& pwsh -NoProfile -File (Join-Path $wsSync 'ai-sop.ps1') InitHost -StackRef $v1Sha -CollaborationMode Solo 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "InitHost -StackRef without -Stack must switch existing .ai-stack: $refOnlyOut"
    $wsSyncHead = ((& git -C (Join-Path $wsSync '.ai-stack') rev-parse HEAD 2>$null) | Out-String).Trim()
    Assert-Equal $wsSyncHead $v1Sha "InitHost -StackRef without -Stack must checkout v1Sha"
    $wsSyncStackLock = Get-Content -LiteralPath (Join-Path $wsSync 'tools/ai-sop/ai-stack.lock.json') -Raw | ConvertFrom-Json
    Assert-Equal $wsSyncStackLock.commit $v1Sha "InitHost must update tools/ai-sop/ai-stack.lock.json to v1Sha"

    $wsNoStackRef = Join-Path $TestRoot 'ws-no-stack-ref'
    [System.IO.Directory]::CreateDirectory($wsNoStackRef) | Out-Null
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/root/ai-sop.ps1') -Destination (Join-Path $wsNoStackRef 'ai-sop.ps1')
    $null = New-Item -ItemType Junction -Path (Join-Path $wsNoStackRef '.ai-sop') -Target $RepoRoot
    $noStackRefOut = (& pwsh -NoProfile -File (Join-Path $wsNoStackRef 'ai-sop.ps1') InitHost -StackRef $v1Sha -CollaborationMode Solo 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $noStackRefOut -match 'STACK_MISSING') "InitHost -StackRef without .ai-stack must fail STACK_MISSING: $noStackRefOut"

    # 6v. Round-4: ai-stack.lock.json compliance (Doctor detects missing/mismatched .ai-stack, Restore-AiSopStackFromLock restores fresh clone)
    . (Join-Path $ScriptsRoot 'stack-contract.ps1')
    $wsFreshLock = Join-Path $TestRoot 'ws-fresh-stack-lock'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsFreshLock 'tools/ai-sop')) | Out-Null
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/root/ai-sop.ps1') -Destination (Join-Path $wsFreshLock 'ai-sop.ps1')
    [System.IO.Directory]::CreateDirectory((Join-Path $wsFreshLock '.ai-sop')) | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $wsSync ".ai-sop/$sub") -Destination (Join-Path $wsFreshLock ".ai-sop/$sub") -Recurse
    }
    Write-Utf8Lf (Join-Path $wsFreshLock 'tools/ai-sop/ai-stack.lock.json') (@{
        schemaVersion = '1.0'
        sourceUrl = $stackOrigin
        commit = $v2Sha
    } | ConvertTo-Json -Depth 4)
    $missingLockCheck = Test-AiSopStackLockCompliance -WorkspaceRoot $wsFreshLock
    Assert-True ($missingLockCheck.HasLock -and -not $missingLockCheck.Pass -and $missingLockCheck.ErrorCode -eq 'STACK_MISSING') "Stack lock check must fail STACK_MISSING when .ai-stack absent"
    $restored = Restore-AiSopStackFromLock -WorkspaceRoot $wsFreshLock
    Assert-True ($restored.Restored -and $restored.Changed) "Restore-AiSopStackFromLock must clone and checkout locked commit"
    $alignedLockCheck = Test-AiSopStackLockCompliance -WorkspaceRoot $wsFreshLock
    Assert-True ($alignedLockCheck.HasLock -and $alignedLockCheck.Pass) "Stack lock check must PASS after restore: $($alignedLockCheck.Detail)"

    # 6w. Round-4: stack.json requiredSopFeatures incompatibility detected by Doctor and check-workspace-base
    Write-Utf8Lf (Join-Path $wsFreshLock '.ai-stack/stack.json') (@{
        schemaVersion = '1.0'
        name = 'future-stack'
        version = '9.0.0'
        requiredSopFeatures = @('three-layer-policy-merge', 'future-quantum-gate-v99')
    } | ConvertTo-Json -Depth 4)
    $incompatManifest = Test-AiSopStackManifest -WorkspaceRoot $wsFreshLock
    Assert-True ($incompatManifest.Present -and -not $incompatManifest.Pass -and $incompatManifest.ErrorCode -eq 'STACK_SOP_VERSION_INCOMPATIBLE') "Test-AiSopStackManifest must reject unsupported requiredSopFeatures"
    $chkIncompatOut = (& (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsFreshLock -Mode Contract -SkipVerify 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $chkIncompatOut -match 'STACK_SOP_VERSION_INCOMPATIBLE') "check-workspace-base must fail STACK_SOP_VERSION_INCOMPATIBLE: $chkIncompatOut"

    # 6x. Round-4: check-workspace-base -AllowedExternalSiblings permits whitelisted sibling while still rejecting other escapes
    $wsSibParent = Join-Path $TestRoot 'sib-group'
    $wsSibHost = Join-Path $wsSibParent 'host'
    $wsSibAllowed = Join-Path $wsSibParent 'configs'
    $wsSibBlocked = Join-Path $wsSibParent 'secret-sibling'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsSibHost '.ai-workspace/context')) | Out-Null
    [System.IO.Directory]::CreateDirectory($wsSibAllowed) | Out-Null
    [System.IO.Directory]::CreateDirectory($wsSibBlocked) | Out-Null
    Write-Utf8Lf (Join-Path $wsSibAllowed 'README.md') "# Configs`n"
    Write-Utf8Lf (Join-Path $wsSibBlocked 'README.md') "# Secret`n"
    foreach ($reqDoc in @('README.md', 'project-summary.md', 'coding-style.md', 'project-tooling.md')) {
        Write-Utf8Lf (Join-Path $wsSibHost ".ai-workspace/context/$reqDoc") "<!-- context-meta reviewedAt:2026-12-01 expiresAt:2027-12 -->`n# $reqDoc`n"
    }
    Write-Utf8Lf (Join-Path $wsSibHost '.ai-workspace/context/doc.md') "[Configs](../../../configs/README.md)`n"
    $sibFailDefault = (& (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsSibHost -Mode Contract -SkipVerify 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $sibFailDefault -match 'escapes workspace') "Default check-workspace-base must still reject external sibling links"
    $sibPassAllowed = (& (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsSibHost -Mode Contract -SkipVerify -AllowedExternalSiblings @('configs') 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Whitelisted sibling link must pass check-workspace-base: $sibPassAllowed"
    $sibPassCsv = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsSibHost -Mode Contract -SkipVerify -AllowedExternalSiblings 'dic_generate,configs' 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Comma-separated AllowedExternalSiblings via pwsh -File must pass check-workspace-base: $sibPassCsv"
    Write-Utf8Lf (Join-Path $wsSibHost '.ai-workspace/context/doc.md') "[Secret](../../../secret-sibling/README.md)`n"
    $sibBlockOther = (& (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsSibHost -Mode Contract -SkipVerify -AllowedExternalSiblings @('configs') 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $sibBlockOther -match 'escapes workspace') "Non-whitelisted sibling must still be rejected: $sibBlockOther"

    # 6y. Round-4: workflow-state.ps1 SVN diff header tab suffix stripped before data-file filter
    $svnDiffSample = "Index: data/config.json`n===================================================================`n--- data/config.json`t(revision 10)`n+++ data/config.json`t(working copy)`n@@ -1,1 +1,2 @@`n+{`"enum`": `"TYPE_REWARD`"}`n"
    $svnMatches = [regex]::Matches($svnDiffSample, '(?ms)(?:diff --git a/([^\r\n]+?)\s+b/[^\r\n]+|\+\+\+\s+(?:b/)?([^\r\n]+))(?:(?!diff --git|\+\+\+).)*')
    Assert-Equal $svnMatches.Count 1 'SVN diff sample must match file block'
    $svnFilePath = ($svnMatches[0].Groups[2].Value.Trim() -replace '\t.*$', '').Trim()
    Assert-True ($svnFilePath -match '\.(?:csv|tsv|json|txt|md|ya?ml)$') "SVN diff tab-suffixed JSON path must match data-file filter: '$svnFilePath'"

    # 6z. Round-5: -AllowedExternalSiblings skips missing sibling repo, but still rejects missing file when sibling repo exists
    Write-Utf8Lf (Join-Path $wsSibHost '.ai-workspace/context/doc.md') "[UncheckedOut](../../../dic_generate/README.md)`n"
    $sibUncheckedOut = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsSibHost -Mode Contract -SkipVerify -AllowedExternalSiblings 'dic_generate,configs' 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Unchecked-out allowed sibling dir must be skipped cleanly: $sibUncheckedOut"
    Write-Utf8Lf (Join-Path $wsSibHost '.ai-workspace/context/doc.md') "[BrokenInConfigs](../../../configs/does-not-exist.md)`n"
    $sibBrokenInPresent = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsSibHost -Mode Contract -SkipVerify -AllowedExternalSiblings 'dic_generate,configs' 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $sibBrokenInPresent -match 'target missing') "Missing file inside an existing allowed sibling must still fail target missing: $sibBrokenInPresent"

    # 6za. Round-5: InitHost / SyncStack fail-closed on incompatible stack.json BEFORE writing ai-stack.lock.json, and Doctor skips doctor-stack.ps1
    $oldLockContent = [System.IO.File]::ReadAllText((Join-Path $wsFreshLock 'tools/ai-sop/ai-stack.lock.json'))
    Write-Utf8Lf (Join-Path $wsFreshLock '.ai-stack/scripts/doctor-stack.ps1') "Write-Output 'SHOULD_NOT_RUN_STACK_DOCTOR'; exit 0`n"
    & git -C (Join-Path $wsFreshLock '.ai-stack') add stack.json scripts/doctor-stack.ps1 2>$null
    & git -C (Join-Path $wsFreshLock '.ai-stack') -c user.email=t@e.com -c user.name=T commit -m "incompat stack" --quiet 2>$null
    $syncIncompatOut = (& pwsh -NoProfile -File (Join-Path $wsFreshLock 'ai-sop.ps1') SyncStack 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $syncIncompatOut -match 'STACK_SOP_VERSION_INCOMPATIBLE') "SyncStack must fail-closed on incompatible stack.json: $syncIncompatOut"
    Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $wsFreshLock 'tools/ai-sop/ai-stack.lock.json'))) $oldLockContent "Failed SyncStack must not overwrite ai-stack.lock.json"
    $initIncompatOut = (& pwsh -NoProfile -File (Join-Path $wsFreshLock 'ai-sop.ps1') InitHost -CollaborationMode Solo 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $initIncompatOut -match 'STACK_SOP_VERSION_INCOMPATIBLE') "InitHost must fail-closed on incompatible stack.json: $initIncompatOut"
    $docIncompatOut = (& pwsh -NoProfile -File (Join-Path $wsFreshLock 'ai-sop.ps1') Doctor 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $docIncompatOut -match 'STACK_SOP_VERSION_INCOMPATIBLE' -and $docIncompatOut -notmatch 'SHOULD_NOT_RUN_STACK_DOCTOR') "Doctor must skip doctor-stack.ps1 after Stack Manifest failure: $docIncompatOut"

    # 6zb. Round-5: Restore-AiSopStackFromLock detects sourceUrl origin mismatch before fetching
    Write-Utf8Lf (Join-Path $wsFreshLock 'tools/ai-sop/ai-stack.lock.json') (@{
        schemaVersion = '1.0'
        sourceUrl = 'https://example.invalid/other-stack.git'
        commit = $v1Sha
    } | ConvertTo-Json -Depth 4)
    $originErr = ''
    try { $null = Restore-AiSopStackFromLock -WorkspaceRoot $wsFreshLock } catch { $originErr = $_.Exception.Message }
    Assert-True ($originErr -match 'STACK_ORIGIN_MISMATCH') "Restore-AiSopStackFromLock must reject origin URL mismatch: $originErr"

    # 6zc. Round-5: project-policy.ps1 honors stack.json entrypoints.policy
    $wsCustomPol = Join-Path $TestRoot 'ws-custom-stack-policy'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsCustomPol '.ai-stack/policies')) | Out-Null
    Write-Utf8Lf (Join-Path $wsCustomPol '.ai-stack/stack.json') (@{
        schemaVersion = '1.0'
        name = 'custom-policy-stack'
        version = '1.0.0'
        requiredSopFeatures = @('three-layer-policy-merge')
        entrypoints = @{ policy = 'policies/custom-stack-policy.json' }
    } | ConvertTo-Json -Depth 4)
    Write-Utf8Lf (Join-Path $wsCustomPol '.ai-stack/policies/custom-stack-policy.json') (@{
        schemaVersion = '1.0'
        additionalProductionPatterns = @('^custom-stack-src/.*\.kt$')
    } | ConvertTo-Json -Depth 4)
    $effCustomPol = Get-AiSopEffectiveProjectPolicy -WorkspaceRoot $wsCustomPol
    Assert-True ($effCustomPol.productionPatterns -contains '^custom-stack-src/.*\.kt$') "project-policy.ps1 must load L2 policy from stack.json entrypoints.policy"
    # Verify check-workspace-base.ps1 & doctor.ps1 validate custom entrypoints.policy against project-policy.schema.json
    Write-Utf8Lf (Join-Path $wsCustomPol '.ai-stack/policies/custom-stack-policy.json') (@{
        schemaVersion = '1.0'
        unknownInvalidField = $true
    } | ConvertTo-Json -Depth 4)
    $chkCustomBadPol = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsCustomPol -Mode Contract -SkipVerify 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $chkCustomBadPol -match 'custom-stack-policy\.json') "check-workspace-base must schema-validate custom stack.json entrypoints.policy: $chkCustomBadPol"
    [System.IO.Directory]::CreateDirectory((Join-Path $wsCustomPol '.ai-sop')) | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $wsSync ".ai-sop/$sub") -Destination (Join-Path $wsCustomPol ".ai-sop/$sub") -Recurse
    }
    $docCustomBadPol = (& pwsh -NoProfile -File (Join-Path $wsCustomPol '.ai-sop/scripts/doctor.ps1') 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $docCustomBadPol -match 'Project policy.*Schema invalid.*custom-stack-policy\.json') "doctor.ps1 must schema-validate custom stack.json entrypoints.policy: $docCustomBadPol"

    # 6zd. Round-5: Direct bootstrap/install-ai-sop.ps1 -Action Install restores .ai-stack from ai-stack.lock.json
    $wsDirectBoot = Join-Path $TestRoot 'ws-direct-boot-stack'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsDirectBoot 'tools/ai-sop')) | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $wsDirectBoot '.ai-sop')) | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $wsSync ".ai-sop/$sub") -Destination (Join-Path $wsDirectBoot ".ai-sop/$sub") -Recurse
    }
    Remove-Item -LiteralPath (Join-Path $wsDirectBoot '.ai-sop/scripts/tests') -Recurse -Force -ErrorAction SilentlyContinue
    & git init -q (Join-Path $wsDirectBoot '.ai-sop') | Out-Null
    & git -C (Join-Path $wsDirectBoot '.ai-sop') config user.name 'Test' | Out-Null
    & git -C (Join-Path $wsDirectBoot '.ai-sop') config user.email 'test@example.com' | Out-Null
    & git -C (Join-Path $wsDirectBoot '.ai-sop') add -A | Out-Null
    & git -C (Join-Path $wsDirectBoot '.ai-sop') commit -q -m 'fixture sop' | Out-Null
    Write-Utf8Lf (Join-Path $wsDirectBoot 'tools/ai-sop/ai-stack.lock.json') (@{
        schemaVersion = '1.0'
        sourceUrl = $stackOrigin
        commit = $v2Sha
    } | ConvertTo-Json -Depth 4)
    $directBootOut = (& pwsh -NoProfile -File (Join-Path $wsDirectBoot '.ai-sop/distribution/bootstrap/install-ai-sop.ps1') -Mode Git -Action Install -WorkspaceRoot $wsDirectBoot 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Direct bootstrap Install must restore .ai-stack and verify cleanly: $directBootOut"
    $directStackHead = ((& git -C (Join-Path $wsDirectBoot '.ai-stack') rev-parse HEAD 2>$null) | Out-String).Trim()
    Assert-Equal $directStackHead $v2Sha "Direct bootstrap Install must checkout locked .ai-stack commit"
    Assert-True (([IO.File]::ReadAllText((Join-Path $wsDirectBoot '.claude/skills/s-tool/SKILL.md'))) -match 'v2') "Direct bootstrap Install must project restored L2 stack skill"

    # 6ze. Round-6 (#2): InitHost -Stack <url> -Force clears ReadOnly attributes on existing .ai-stack before deletion
    $roFile = Join-Path $wsSync '.ai-stack/.git/objects/pack/mock-readonly.pack'
    [System.IO.Directory]::CreateDirectory((Split-Path -Parent $roFile)) | Out-Null
    [System.IO.File]::WriteAllText($roFile, 'readonly-pack')
    (Get-Item -LiteralPath $roFile).Attributes = [System.IO.FileAttributes]::ReadOnly
    $forceRoOut = (& pwsh -NoProfile -File (Join-Path $wsSync 'ai-sop.ps1') InitHost -Stack $stackOrigin -StackRef $v1Sha -CollaborationMode Solo -Force 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "InitHost -Stack -Force must remove existing .ai-stack even with ReadOnly files: $forceRoOut"

    # 6zf. Round-6 (#3): SyncStack -StackRef rolls back .ai-stack when target commit has incompatible stack.json
    $stackBadOrigin = Join-Path $TestRoot 'stack-rollback-origin'
    [System.IO.Directory]::CreateDirectory($stackBadOrigin) | Out-Null
    & git init -q $stackBadOrigin | Out-Null
    & git -C $stackBadOrigin config user.name 'Test' | Out-Null
    & git -C $stackBadOrigin config user.email 'test@example.com' | Out-Null
    Write-Utf8Lf (Join-Path $stackBadOrigin 'stack.json') (@{ schemaVersion = '1.0'; name = 'rb-stack'; version = '1.0.0'; requiredSopFeatures = @('three-layer-policy-merge') } | ConvertTo-Json -Depth 4)
    & git -C $stackBadOrigin add -A | Out-Null
    & git -C $stackBadOrigin commit -q -m 'good v1' | Out-Null
    $rbGoodSha = (& git -C $stackBadOrigin rev-parse HEAD).Trim()
    Write-Utf8Lf (Join-Path $stackBadOrigin 'stack.json') (@{ schemaVersion = '1.0'; name = 'rb-stack'; version = '2.0.0'; requiredSopFeatures = @('unsupported-future-v99') } | ConvertTo-Json -Depth 4)
    & git -C $stackBadOrigin add -A | Out-Null
    & git -C $stackBadOrigin commit -q -m 'bad v2' | Out-Null
    $rbBadSha = (& git -C $stackBadOrigin rev-parse HEAD).Trim()
    $wsRollback = Join-Path $TestRoot 'ws-sync-rollback'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsRollback '.ai-sop')) | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $wsSync ".ai-sop/$sub") -Destination (Join-Path $wsRollback ".ai-sop/$sub") -Recurse
    }
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/root/ai-sop.ps1') -Destination (Join-Path $wsRollback 'ai-sop.ps1')
    Write-Utf8Lf (Join-Path $wsRollback 'tools/ai-sop/ai-sop.lock.json') '{"schemaVersion":"1.0"}'
    $rbInitOut = (& pwsh -NoProfile -File (Join-Path $wsRollback 'ai-sop.ps1') InitHost -Stack $stackBadOrigin -StackRef $rbGoodSha -CollaborationMode Solo 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Rollback fixture InitHost at good commit must succeed: $rbInitOut"
    $rbSyncFailOut = (& pwsh -NoProfile -File (Join-Path $wsRollback 'ai-sop.ps1') SyncStack -StackRef $rbBadSha 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $rbSyncFailOut -match 'STACK_SOP_VERSION_INCOMPATIBLE') "SyncStack to incompatible commit must fail STACK_SOP_VERSION_INCOMPATIBLE: $rbSyncFailOut"
    $rbHeadAfterFail = ((& git -C (Join-Path $wsRollback '.ai-stack') rev-parse HEAD 2>$null) | Out-String).Trim()
    Assert-Equal $rbHeadAfterFail $rbGoodSha "SyncStack must roll back .ai-stack HEAD to pre-sync commit on stack.json failure"

    # 6zg. Round-6 (#5): ai-sop.ps1 Check forwards -AllowedExternalSiblings and task-entry-command allows it
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/root/ai-sop.ps1') -Destination (Join-Path $wsSibHost 'ai-sop.ps1')
    [System.IO.Directory]::CreateDirectory((Join-Path $wsSibHost '.ai-sop')) | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'config')) {
        Copy-Item -LiteralPath (Join-Path $wsSync ".ai-sop/$sub") -Destination (Join-Path $wsSibHost ".ai-sop/$sub") -Recurse
    }
    Write-Utf8Lf (Join-Path $wsSibHost '.ai-workspace/context/doc.md') "[Configs](../../../configs/README.md)`n"
    $entryCheckSibOut = (& pwsh -NoProfile -File (Join-Path $wsSibHost 'ai-sop.ps1') Check -Mode Contract -SkipVerify -AllowedExternalSiblings 'dic_generate,configs' 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "ai-sop.ps1 Check -AllowedExternalSiblings must forward to check-workspace-base: $entryCheckSibOut"
    $checkSibCmd = Get-AiSopTaskEntryCommand -CommandText 'pwsh -NoProfile -File ./ai-sop.ps1 Check -Mode Contract -SkipVerify -AllowedExternalSiblings dic_generate,configs' -WorkspacePath $wsSibHost -Agent 'CODEX'
    Assert-True ($null -ne $checkSibCmd -and $checkSibCmd.operation -eq 'Check') 'task-entry-command must whitelist Check -AllowedExternalSiblings'

    # 6zh. Round-7 (#1): L1 default riskPatterns must NOT falsely match +++ b/... diff headers
    $defPol = Get-AiSopDefaultProjectPolicy
    $headerOnlyDiff = "diff --git a/src/session/Foo.java b/src/session/Foo.java`n--- a/src/session/Foo.java`n+++ b/src/session/Foo.java`n@@ -1,1 +1,2 @@`n+// harmless comment`n"
    foreach ($pat in @($defPol.riskPatterns.statePersistenceMutation)) {
        Assert-True (-not ($headerOnlyDiff -match $pat)) "Default statePersistenceMutation regex must not match +++ b/ diff header: $pat"
    }

    # 6zi. Round-7 (#2) + Round-19 (#7): Uncommitted .ai-stack edit fails STACK_DIRTY; clean committed incompatible .ai-stack/stack.json fails STACK_SOP_VERSION_INCOMPATIBLE on both Verify and Install
    Write-Utf8Lf (Join-Path $wsDirectBoot '.ai-stack/stack.json') (@{
        schemaVersion = '1.0'
        name = 'bad-verify-stack'
        version = '9.0.0'
        requiredSopFeatures = @('unsupported-feature-z99')
    } | ConvertTo-Json -Depth 4)
    $directVerifyDirtyOut = (& pwsh -NoProfile -File (Join-Path $wsDirectBoot '.ai-sop/distribution/bootstrap/install-ai-sop.ps1') -Mode Git -Action Verify -WorkspaceRoot $wsDirectBoot 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $directVerifyDirtyOut -match 'STACK_DIRTY') "Action=Verify must fail closed with STACK_DIRTY on dirty .ai-stack even when HEAD matches lock: $directVerifyDirtyOut"
    & git -C (Join-Path $wsDirectBoot '.ai-stack') add stack.json | Out-Null
    & git -C (Join-Path $wsDirectBoot '.ai-stack') -c user.email=t@e.com -c user.name=T commit -q -m 'commit incompatible stack.json' | Out-Null
    $null = Write-AiSopStackLock -WorkspaceRoot $wsDirectBoot
    $directVerifyBadOut = (& pwsh -NoProfile -File (Join-Path $wsDirectBoot '.ai-sop/distribution/bootstrap/install-ai-sop.ps1') -Mode Git -Action Verify -WorkspaceRoot $wsDirectBoot 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $directVerifyBadOut -match 'STACK_SOP_VERSION_INCOMPATIBLE') "Action=Verify must fail closed on clean incompatible stack.json: $directVerifyBadOut"
    $directInstallBadOut = (& pwsh -NoProfile -File (Join-Path $wsDirectBoot '.ai-sop/distribution/bootstrap/install-ai-sop.ps1') -Mode Git -Action Install -WorkspaceRoot $wsDirectBoot 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $directInstallBadOut -match 'STACK_SOP_VERSION_INCOMPATIBLE') "Action=Install must fail closed on clean incompatible stack.json: $directInstallBadOut"

    # 6zj. Round-7 (#3): Resolve-AiSopStackPolicyPath does NOT silently fall back to stale stack-policy.json when explicit entrypoints.policy is missing
    $wsStalePol = Join-Path $TestRoot 'ws-stale-stack-policy'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsStalePol '.ai-stack')) | Out-Null
    Write-Utf8Lf (Join-Path $wsStalePol '.ai-stack/stack-policy.json') (@{ schemaVersion = '1.0'; additionalProductionPatterns = @('^stale-should-not-load/') } | ConvertTo-Json -Depth 4)
    Write-Utf8Lf (Join-Path $wsStalePol '.ai-stack/stack.json') (@{
        schemaVersion = '1.0'; name = 'missing-pol'; version = '1.0.0'
        requiredSopFeatures = @('three-layer-policy-merge')
        entrypoints = @{ policy = 'policies/nonexistent.json' }
    } | ConvertTo-Json -Depth 4)
    Assert-Equal (Resolve-AiSopStackPolicyPath -WorkspaceRoot $wsStalePol) '' 'Explicit missing entrypoints.policy must not silently fall back to stale stack-policy.json'
    $effNoStale = Get-AiSopEffectiveProjectPolicy -WorkspaceRoot $wsStalePol
    Assert-True ($effNoStale.productionPatterns -notcontains '^stale-should-not-load/') 'Effective policy must not load stale stack-policy.json when explicit entrypoints.policy is missing'

    # 6zk. Round-7 (#4): SyncStack rolls back .ai-stack when git pull --ff-only fails after checkout
    $stackDivOrigin = Join-Path $TestRoot 'stack-div-origin'
    [System.IO.Directory]::CreateDirectory($stackDivOrigin) | Out-Null
    & git init -q $stackDivOrigin | Out-Null
    & git -C $stackDivOrigin config user.name 'Test' | Out-Null
    & git -C $stackDivOrigin config user.email 'test@example.com' | Out-Null
    Write-Utf8Lf (Join-Path $stackDivOrigin 'README.md') "base`n"
    & git -C $stackDivOrigin add -A | Out-Null
    & git -C $stackDivOrigin commit -q -m 'base' | Out-Null
    $divBaseSha = (& git -C $stackDivOrigin rev-parse HEAD).Trim()
    & git -C $stackDivOrigin checkout -q -b diverge-branch | Out-Null
    Write-Utf8Lf (Join-Path $stackDivOrigin 'README.md') "origin-change`n"
    & git -C $stackDivOrigin add -A | Out-Null
    & git -C $stackDivOrigin commit -q -m 'origin diverge' | Out-Null
    $wsDiv = Join-Path $TestRoot 'ws-sync-div'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsDiv '.ai-sop')) | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $wsSync ".ai-sop/$sub") -Destination (Join-Path $wsDiv ".ai-sop/$sub") -Recurse
    }
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/root/ai-sop.ps1') -Destination (Join-Path $wsDiv 'ai-sop.ps1')
    Write-Utf8Lf (Join-Path $wsDiv 'tools/ai-sop/ai-sop.lock.json') '{"schemaVersion":"1.0"}'
    $null = (& pwsh -NoProfile -File (Join-Path $wsDiv 'ai-sop.ps1') InitHost -Stack $stackDivOrigin -StackRef $divBaseSha -CollaborationMode Solo 2>&1)
    # Create local branch tracking origin/diverge-branch that has diverged from remote so pull --ff-only fails
    & git -C (Join-Path $wsDiv '.ai-stack') config user.name 'Test' | Out-Null
    & git -C (Join-Path $wsDiv '.ai-stack') config user.email 'test@example.com' | Out-Null
    & git -C (Join-Path $wsDiv '.ai-stack') checkout -q -B diverge-branch $divBaseSha | Out-Null
    & git -C (Join-Path $wsDiv '.ai-stack') branch --set-upstream-to=origin/diverge-branch diverge-branch 2>$null | Out-Null
    Write-Utf8Lf (Join-Path $wsDiv '.ai-stack/local-only.txt') "local diverge`n"
    & git -C (Join-Path $wsDiv '.ai-stack') add local-only.txt | Out-Null
    & git -C (Join-Path $wsDiv '.ai-stack') commit -q -m 'local diverge' | Out-Null
    & git -C (Join-Path $wsDiv '.ai-stack') checkout -q $divBaseSha | Out-Null
    $divSyncOut = (& pwsh -NoProfile -File (Join-Path $wsDiv 'ai-sop.ps1') SyncStack -StackRef diverge-branch 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $divSyncOut -match 'pull --ff-only') "SyncStack on diverged branch must fail pull --ff-only: $divSyncOut"
    $divHeadAfter = ((& git -C (Join-Path $wsDiv '.ai-stack') rev-parse HEAD 2>$null) | Out-String).Trim()
    Assert-Equal $divHeadAfter $divBaseSha "SyncStack must roll back .ai-stack HEAD to pre-sync commit when git pull --ff-only fails"

    # 6zl. Round-7 (#5): InitHost rejects Team<->Solo switch without -Force and warns on Solo->Team tracked files
    $wsModeSwitch = Join-Path $TestRoot 'ws-mode-switch'
    [System.IO.Directory]::CreateDirectory($wsModeSwitch) | Out-Null
    & git init -q $wsModeSwitch | Out-Null
    & git -C $wsModeSwitch config user.name 'Test' | Out-Null
    & git -C $wsModeSwitch config user.email 'test@example.com' | Out-Null
    $null = & (Join-Path $ScriptsRoot 'init-host-generic.ps1') -WorkspaceRoot $wsModeSwitch -CollaborationMode Solo
    Assert-Equal $LASTEXITCODE 0 'Initial Solo init-host-generic must succeed'
    & git -C $wsModeSwitch add .ai-workspace/context/project-policy.json | Out-Null
    & git -C $wsModeSwitch commit -q -m 'track workspace in solo' | Out-Null
    $modeMismatchOut = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'init-host-generic.ps1') -WorkspaceRoot $wsModeSwitch -CollaborationMode Team 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $modeMismatchOut -match 'COLLABORATION_MODE_MISMATCH') "Switching Solo->Team without -Force must fail COLLABORATION_MODE_MISMATCH: $modeMismatchOut"
    $modeForceOut = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'init-host-generic.ps1') -WorkspaceRoot $wsModeSwitch -CollaborationMode Team -Force 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -eq 0 -and $modeForceOut -match 'SOLO_TO_TEAM_TRACKED_FILES') "Switching Solo->Team with -Force must succeed and warn about tracked .ai-workspace files: $modeForceOut"

    # 6zm. Round-8 (#1): SVN Install rolls back & cleans its own pending tx when stack restore fails, allowing immediate clean retry
    $sopRemote = Join-Path $TestRoot 'sop-svn-remote'
    [System.IO.Directory]::CreateDirectory($sopRemote) | Out-Null
    & git init -q $sopRemote | Out-Null
    & git -C $sopRemote config user.name 'Test' | Out-Null
    & git -C $sopRemote config user.email 'test@example.com' | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $wsSync ".ai-sop/$sub") -Destination (Join-Path $sopRemote $sub) -Recurse
    }
    Remove-Item -LiteralPath (Join-Path $sopRemote 'scripts/tests') -Recurse -Force -ErrorAction SilentlyContinue
    & git -C $sopRemote add -A | Out-Null
    & git -C $sopRemote commit -q -m 'sop v1' | Out-Null
    $sopV1Sha = (& git -C $sopRemote rev-parse HEAD).Trim()
    Write-Utf8Lf (Join-Path $sopRemote 'config/noop.txt') "v2`n"
    & git -C $sopRemote add config/noop.txt | Out-Null
    & git -C $sopRemote commit -q -m 'sop v2' | Out-Null
    $sopV2Sha = (& git -C $sopRemote rev-parse HEAD).Trim()

    $wsSvnRb = Join-Path $TestRoot 'ws-svn-stack-rb'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsSvnRb '.svn')) | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $wsSvnRb 'tools/ai-sop')) | Out-Null
    & git clone --quiet $sopRemote (Join-Path $wsSvnRb '.ai-sop') | Out-Null
    & git -C (Join-Path $wsSvnRb '.ai-sop') checkout --quiet $sopV1Sha | Out-Null
    & git clone --quiet $stackOrigin (Join-Path $wsSvnRb '.ai-stack') | Out-Null
    & git -C (Join-Path $wsSvnRb '.ai-stack') checkout --quiet $v1Sha | Out-Null
    Write-Utf8Lf (Join-Path $wsSvnRb '.ai-stack/dirty-blocker.txt') "dirty`n"
    $encNoBom = [Text.UTF8Encoding]::new($false)
    $lfShaOf = { param([string]$f) [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($encNoBom.GetBytes(([IO.File]::ReadAllText($f) -replace "`r`n", "`n")))).ToLowerInvariant() }
    Write-Utf8Lf (Join-Path $wsSvnRb 'tools/ai-sop/ai-sop.lock.json') (@{
        schemaVersion = '1.0'
        sourceUrl = $sopRemote
        commit = $sopV2Sha
        manifest = @{ path = 'distribution/project-manifest.json'; blobSha256 = (& $lfShaOf (Join-Path $sopRemote 'distribution/project-manifest.json')) }
        core = @{ path = 'distribution/install-ai-sop-core.ps1'; blobSha256 = (& $lfShaOf (Join-Path $sopRemote 'distribution/install-ai-sop-core.ps1')) }
        bootstrap = @{ path = 'distribution/bootstrap/install-ai-sop.ps1'; blobSha256 = (& $lfShaOf (Join-Path $sopRemote 'distribution/bootstrap/install-ai-sop.ps1')) }
        certification = @{ path = 'distribution/harness-certification.json'; blobSha256 = (& $lfShaOf (Join-Path $sopRemote 'distribution/harness-certification.json')) }
    } | ConvertTo-Json -Depth 6)
    Write-Utf8Lf (Join-Path $wsSvnRb 'tools/ai-sop/ai-stack.lock.json') (@{
        schemaVersion = '1.0'
        sourceUrl = $stackOrigin
        commit = $v2Sha
    } | ConvertTo-Json -Depth 4)
    $svnDirtyFailOut = (& pwsh -NoProfile -File (Join-Path $wsSvnRb '.ai-sop/distribution/bootstrap/install-ai-sop.ps1') -Mode Svn -Action Install -WorkspaceRoot $wsSvnRb 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $svnDirtyFailOut -match 'STACK_DIRTY') "SVN Install must fail STACK_DIRTY when .ai-stack is dirty: $svnDirtyFailOut"
    $svnSopHeadAfterRb = ((& git -C (Join-Path $wsSvnRb '.ai-sop') rev-parse HEAD 2>$null) | Out-String).Trim()
    Assert-Equal $svnSopHeadAfterRb $sopV1Sha "SVN Install failure in stack restore must roll .ai-sop back to v1"
    Remove-Item -LiteralPath (Join-Path $wsSvnRb '.ai-stack/dirty-blocker.txt') -Force
    $svnRetryOut = (& pwsh -NoProfile -File (Join-Path $wsSvnRb '.ai-sop/distribution/bootstrap/install-ai-sop.ps1') -Mode Svn -Action Install -WorkspaceRoot $wsSvnRb 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Retrying SVN Install after cleaning .ai-stack must succeed without AI_SOP_TX_PREPARED_NO_MARKER deadlock: $svnRetryOut"

    # 6zn. Round-8 (#2): SyncStack rolls back .ai-stack and preserves ai-stack.lock.json when projection fails (AI_SOP_SKILL_CONFLICT)
    $stackConflictOrigin = Join-Path $TestRoot 'stack-conflict-origin'
    [System.IO.Directory]::CreateDirectory($stackConflictOrigin) | Out-Null
    & git init -q $stackConflictOrigin | Out-Null
    & git -C $stackConflictOrigin config user.name 'Test' | Out-Null
    & git -C $stackConflictOrigin config user.email 'test@example.com' | Out-Null
    Write-Utf8Lf (Join-Path $stackConflictOrigin 'skills/ok-skill/SKILL.md') "---`nname: ok-skill`n---`nok`n"
    & git -C $stackConflictOrigin add -A | Out-Null
    & git -C $stackConflictOrigin commit -q -m 'ok v1' | Out-Null
    $confGoodSha = (& git -C $stackConflictOrigin rev-parse HEAD).Trim()
    Write-Utf8Lf (Join-Path $stackConflictOrigin 'skills/implementation-engine/SKILL.md') "---`nname: implementation-engine`n---`nconflict`n"
    & git -C $stackConflictOrigin add -A | Out-Null
    & git -C $stackConflictOrigin commit -q -m 'conflict v2' | Out-Null
    $confBadSha = (& git -C $stackConflictOrigin rev-parse HEAD).Trim()
    $wsConf = Join-Path $TestRoot 'ws-sync-proj-conflict'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsConf '.ai-sop')) | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $wsSync ".ai-sop/$sub") -Destination (Join-Path $wsConf ".ai-sop/$sub") -Recurse
    }
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/root/ai-sop.ps1') -Destination (Join-Path $wsConf 'ai-sop.ps1')
    Write-Utf8Lf (Join-Path $wsConf 'tools/ai-sop/ai-sop.lock.json') '{"schemaVersion":"1.0"}'
    $null = (& pwsh -NoProfile -File (Join-Path $wsConf 'ai-sop.ps1') InitHost -Stack $stackConflictOrigin -StackRef $confGoodSha -CollaborationMode Solo 2>&1)
    $lockBeforeConf = [System.IO.File]::ReadAllText((Join-Path $wsConf 'tools/ai-sop/ai-stack.lock.json'))
    $syncConfOut = (& pwsh -NoProfile -File (Join-Path $wsConf 'ai-sop.ps1') SyncStack -StackRef $confBadSha 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $syncConfOut -match 'AI_SOP_SKILL_CONFLICT') "SyncStack must fail AI_SOP_SKILL_CONFLICT on L1 skill collision: $syncConfOut"
    $confHeadAfter = ((& git -C (Join-Path $wsConf '.ai-stack') rev-parse HEAD 2>$null) | Out-String).Trim()
    Assert-Equal $confHeadAfter $confGoodSha "SyncStack must roll back .ai-stack HEAD on projection failure"
    Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $wsConf 'tools/ai-sop/ai-stack.lock.json'))) $lockBeforeConf "SyncStack must NOT overwrite ai-stack.lock.json when projection fails"

    # 6zo. Round-8 (#3): Minimal Doctor (before .ai-sop installed) treats SVN CLI as optional on pure Git workspace
    $wsMinDoc = Join-Path $TestRoot 'ws-min-doctor-git'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsMinDoc '.git')) | Out-Null
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/root/ai-sop.ps1') -Destination (Join-Path $wsMinDoc 'ai-sop.ps1')
    $savedPathForMin = $env:PATH
    try {
        # Strip any directory containing svn.exe/svn from PATH while keeping pwsh and git reachable
        $gitDir = Split-Path -Parent (Get-Command git).Source
        $pwshDir = Split-Path -Parent (Get-Process -Id $PID).Path
        $env:PATH = "$pwshDir$([IO.Path]::PathSeparator)$gitDir"
        $minDocOut = (& pwsh -NoProfile -File (Join-Path $wsMinDoc 'ai-sop.ps1') Doctor 2>&1) | Out-String
        Assert-True ($minDocOut -match '✅ SVN CLI.*optional') "Minimal Doctor must mark SVN CLI as optional pass on pure Git workspace without svn: $minDocOut"
    } finally {
        $env:PATH = $savedPathForMin
    }

    # 6zp. Round-9 (High #1 + Mid #1): InitHost rolls back .ai-stack and preserves ai-stack.lock.json on projection failure; -Stack -Force failed clone preserves existing .ai-stack
    $initConfOut = (& pwsh -NoProfile -File (Join-Path $wsConf 'ai-sop.ps1') InitHost -StackRef $confBadSha -CollaborationMode Solo 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $initConfOut -match 'AI_SOP_SKILL_CONFLICT') "InitHost must fail AI_SOP_SKILL_CONFLICT on colliding stack skill: $initConfOut"
    $initConfHeadAfter = ((& git -C (Join-Path $wsConf '.ai-stack') rev-parse HEAD 2>$null) | Out-String).Trim()
    Assert-Equal $initConfHeadAfter $confGoodSha "InitHost must roll back .ai-stack HEAD on projection failure"
    Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $wsConf 'tools/ai-sop/ai-stack.lock.json'))) $lockBeforeConf "InitHost must NOT overwrite ai-stack.lock.json when projection fails"

    $badForceCloneOut = (& pwsh -NoProfile -File (Join-Path $wsConf 'ai-sop.ps1') InitHost -Stack (Join-Path $TestRoot 'missing-stack-repo.git') -Force -CollaborationMode Solo 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0) "InitHost -Stack <missing> -Force must fail: $badForceCloneOut"
    $headAfterBadForce = ((& git -C (Join-Path $wsConf '.ai-stack') rev-parse HEAD 2>$null) | Out-String).Trim()
    Assert-Equal $headAfterBadForce $confGoodSha "InitHost -Stack <bad> -Force must preserve existing .ai-stack intact"
    $leftoverStage = @(Get-ChildItem -LiteralPath $wsConf -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '.ai-stack.staging.*' -or $_.Name -like '.ai-stack.backup.*' })
    Assert-Equal $leftoverStage.Count 0 "InitHost failed staging clone must leave no .ai-stack.staging/.backup directories"

    # 6zq. Round-9 (High #3): SVN Install rolls back PREPARED transaction when final Invoke-AiSopVerify fails
    $badLockObj = Get-Content -Raw -LiteralPath (Join-Path $wsSvnRb 'tools/ai-sop/ai-sop.lock.json') | ConvertFrom-Json
    $badLockObj.commit = $sopV1Sha
    $badLockObj.certification.blobSha256 = ('f' * 64)
    Write-Utf8Lf (Join-Path $wsSvnRb 'tools/ai-sop/ai-sop.lock.json') ($badLockObj | ConvertTo-Json -Depth 6)
    $svnVerifyFailOut = (& pwsh -NoProfile -File (Join-Path $wsSvnRb '.ai-sop/distribution/bootstrap/install-ai-sop.ps1') -Mode Svn -Action Install -WorkspaceRoot $wsSvnRb -OutputFormat Json 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $svnVerifyFailOut -match 'LOCK_HASH_MISMATCH|INSTALL_FAILED') "SVN Install with bad lock cert hash must fail verification: $svnVerifyFailOut"
    $svnHeadAfterVerifyFail = ((& git -C (Join-Path $wsSvnRb '.ai-sop') rev-parse HEAD 2>$null) | Out-String).Trim()
    Assert-Equal $svnHeadAfterVerifyFail $sopV2Sha "SVN Install verification failure must roll .ai-sop back to pre-install commit"
    $pendingJournalsAfterFail = @(Get-ChildItem -LiteralPath (Join-Path $wsSvnRb '.ai-sop-staging/transactions') -Recurse -Filter 'journal.json' -ErrorAction SilentlyContinue | Where-Object {
        -not (Test-Path -LiteralPath (Join-Path $_.DirectoryName 'commit.marker'))
    })
    Assert-Equal $pendingJournalsAfterFail.Count 0 "SVN Install verification failure must not leave uncommitted PREPARED journal behind"

    # 6zr. Round-9 (High #4): run-all-tests.ps1 auto-discovers .ai-stack/scripts/tests/*.tests.ps1 in installed host layout
    $wsRunStackTests = Join-Path $TestRoot 'ws-run-stack-tests'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsRunStackTests '.ai-sop/scripts/tests')) | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $wsRunStackTests '.ai-stack/scripts/tests')) | Out-Null
    foreach ($fn in @('run-all-tests.ps1', 'hidden-process.ps1', 'test-execution-environment.ps1')) {
        Copy-Item -LiteralPath (Join-Path $ScriptsRoot $fn) -Destination (Join-Path $wsRunStackTests ".ai-sop/scripts/$fn")
    }
    Write-Utf8Lf (Join-Path $wsRunStackTests '.ai-stack/scripts/tests/stack-smoke-discovery.tests.ps1') "Write-Output 'STACK_TEST_DISCOVERED_OK'; exit 0`n"
    $runStackDiscOut = (& pwsh -NoProfile -File (Join-Path $wsRunStackTests '.ai-sop/scripts/run-all-tests.ps1') -Suite 'stack-smoke-discovery' 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -eq 0 -and $runStackDiscOut -match 'stack-smoke-discovery\.tests\s+PASSED') "run-all-tests.ps1 must auto-discover and run .ai-stack/scripts/tests/*.tests.ps1: $runStackDiscOut"

    # 6zs. Round-9 (Mid #2): bootstrap/install-ai-sop.ps1 detects .ai-sop origin URL automatically when ai-sop.lock.json is missing
    $wsAutoOrigin = Join-Path $TestRoot 'ws-auto-origin-lock'
    [System.IO.Directory]::CreateDirectory($wsAutoOrigin) | Out-Null
    & git init -q $wsAutoOrigin | Out-Null
    & git clone --quiet $sopRemote (Join-Path $wsAutoOrigin '.ai-sop') | Out-Null
    $autoOrigOut = (& pwsh -NoProfile -File (Join-Path $wsAutoOrigin '.ai-sop/distribution/bootstrap/install-ai-sop.ps1') -Mode Git -Action Install -WorkspaceRoot $wsAutoOrigin -OutputFormat Json 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Bootstrap auto-lock install with origin remote must succeed: $autoOrigOut"
    $autoLockObj = Get-Content -Raw -LiteralPath (Join-Path $wsAutoOrigin 'tools/ai-sop/ai-sop.lock.json') | ConvertFrom-Json
    Assert-Equal $autoLockObj.sourceUrl $sopRemote "Auto-bootstrapped ai-sop.lock.json must use detected .ai-sop origin remote instead of hardcoded URL"

    # 6zt. Round-9 (Mid #3): init-host-generic.ps1 Solo->Team -Force cleans Solo-only .gitignore entries
    $wsGenModeSwitch = Join-Path $TestRoot 'ws-gen-solo-to-team'
    [System.IO.Directory]::CreateDirectory($wsGenModeSwitch) | Out-Null
    $null = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'init-host-generic.ps1') -WorkspaceRoot $wsGenModeSwitch -CollaborationMode Solo 2>&1)
    $genTeamSwitchOut = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'init-host-generic.ps1') -WorkspaceRoot $wsGenModeSwitch -CollaborationMode Team -Force 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "init-host-generic Solo->Team -Force must succeed: $genTeamSwitchOut"
    $genTeamGi = [System.IO.File]::ReadAllText((Join-Path $wsGenModeSwitch '.gitignore'))
    Assert-True ($genTeamGi -match '(?m)^\.ai-workspace/$' -and $genTeamGi -notmatch '(?m)^\.ai-workspace/\.artifacts/?$' -and $genTeamGi -notmatch '(?m)^\.ai-workspace/studio-whole-review/?$') "init-host-generic Solo->Team -Force must clean Solo-only .gitignore entries: $genTeamGi"

    # 6zu. Round-10 (High #1): Non-submodule Git host fresh clone bootstraps .ai-sop from ai-sop.lock.json, while submodule Git host stays DC-016 protected
    $wsGitNoSub = Join-Path $TestRoot 'ws-git-non-submodule-boot'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsGitNoSub 'tools/ai-sop')) | Out-Null
    & git init -q $wsGitNoSub | Out-Null
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/tools/install-ai-sop.ps1') -Destination (Join-Path $wsGitNoSub 'tools/ai-sop/install-ai-sop.ps1')
    Write-Utf8Lf (Join-Path $wsGitNoSub 'tools/ai-sop/ai-sop.lock.json') (@{
        schemaVersion = '1.0'
        sourceUrl = $sopRemote
        commit = $sopV2Sha
        manifest = @{ path = 'distribution/project-manifest.json'; blobSha256 = (& $lfShaOf (Join-Path $sopRemote 'distribution/project-manifest.json')) }
        core = @{ path = 'distribution/install-ai-sop-core.ps1'; blobSha256 = (& $lfShaOf (Join-Path $sopRemote 'distribution/install-ai-sop-core.ps1')) }
        bootstrap = @{ path = 'distribution/bootstrap/install-ai-sop.ps1'; blobSha256 = (& $lfShaOf (Join-Path $sopRemote 'distribution/bootstrap/install-ai-sop.ps1')) }
        certification = @{ path = 'distribution/harness-certification.json'; blobSha256 = (& $lfShaOf (Join-Path $sopRemote 'distribution/harness-certification.json')) }
    } | ConvertTo-Json -Depth 6)
    $nonSubBootOut = (& pwsh -NoProfile -File (Join-Path $wsGitNoSub 'tools/ai-sop/install-ai-sop.ps1') -Mode Auto -Action Install -WorkspaceRoot $wsGitNoSub -OutputFormat Json 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Non-submodule Git host Install must bootstrap .ai-sop from ai-sop.lock.json: $nonSubBootOut"
    $nonSubHead = ((& git -C (Join-Path $wsGitNoSub '.ai-sop') rev-parse HEAD 2>$null) | Out-String).Trim()
    Assert-Equal $nonSubHead $sopV2Sha "Non-submodule Git host bootstrap must checkout locked commit"

    $wsGitWithSub = Join-Path $TestRoot 'ws-git-submodule-boot-guard'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsGitWithSub 'tools/ai-sop')) | Out-Null
    & git init -q $wsGitWithSub | Out-Null
    Write-Utf8Lf (Join-Path $wsGitWithSub '.gitmodules') "[submodule `".ai-sop`"]`n`tpath = .ai-sop`n`turl = $sopRemote`n"
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/tools/install-ai-sop.ps1') -Destination (Join-Path $wsGitWithSub 'tools/ai-sop/install-ai-sop.ps1')
    Copy-Item -LiteralPath (Join-Path $wsGitNoSub 'tools/ai-sop/ai-sop.lock.json') -Destination (Join-Path $wsGitWithSub 'tools/ai-sop/ai-sop.lock.json')
    $subGuardOut = (& pwsh -NoProfile -File (Join-Path $wsGitWithSub 'tools/ai-sop/install-ai-sop.ps1') -Mode Auto -Action Install -WorkspaceRoot $wsGitWithSub -OutputFormat Json 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $subGuardOut -match 'BOOTSTRAP_MISSING') "Git host with .gitmodules path=.ai-sop must keep DC-016 BOOTSTRAP_MISSING guard: $subGuardOut"

    # 6zv. Round-10 (Mid #3 + Low #5): init-host-generic supports Junction-mounted .ai-workspace & deduplicates leading-slash .gitignore
    $wsJuncHost = Join-Path $TestRoot 'ws-junction-host'
    $wsJuncTarget = Join-Path $TestRoot 'ws-junction-target'
    [System.IO.Directory]::CreateDirectory($wsJuncHost) | Out-Null
    [System.IO.Directory]::CreateDirectory($wsJuncTarget) | Out-Null
    $linkType = if ([System.OperatingSystem]::IsWindows()) { 'Junction' } else { 'SymbolicLink' }
    $null = New-Item -ItemType $linkType -Path (Join-Path $wsJuncHost '.ai-workspace') -Target $wsJuncTarget
    Write-Utf8Lf (Join-Path $wsJuncHost '.gitignore') "/.ai-workspace/`n/.ai-stack/`n"
    $juncInitOut = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'init-host-generic.ps1') -WorkspaceRoot $wsJuncHost -CollaborationMode Team 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "init-host-generic must succeed when .ai-workspace is a Junction/Symlink: $juncInitOut"
    Assert-True (Test-Path -LiteralPath (Join-Path $wsJuncTarget 'context/README.md') -PathType Leaf) "init-host-generic must write context templates inside mounted .ai-workspace target"
    $juncGi = [System.IO.File]::ReadAllText((Join-Path $wsJuncHost '.gitignore'))
    Assert-True (($juncGi -notmatch '(?m)^\.ai-workspace/$') -and ($juncGi -notmatch '(?m)^\.ai-stack/$')) "init-host-generic must deduplicate root-anchored /.ai-workspace/ and /.ai-stack/: $juncGi"

    # 6zw. Round-10 (Low #6): check-workspace-base ignores double-backtick inline code links and preserves leading dot in requiredContextFiles
    $wsBaseEdge = Join-Path $TestRoot 'ws-base-edge'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsBaseEdge '.ai-workspace/context')) | Out-Null
    Write-Utf8Lf (Join-Path $wsBaseEdge '.ai-workspace/context/project-policy.json') '{"schemaVersion":"1.0","requiredContextFiles":["README.md",".dot-guide.md"]}'
    Write-Utf8Lf (Join-Path $wsBaseEdge '.ai-workspace/context/README.md') ('<!-- context-meta reviewedAt:2026-12-01 expiresAt:2027-12 -->' + "`n" + 'Inline double-backtick example: ``[fake](missing-file.md)``' + "`n")
    Write-Utf8Lf (Join-Path $wsBaseEdge '.ai-workspace/context/.dot-guide.md') "# Dot guide without context-meta`n"
    $baseEdgeOut = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsBaseEdge -Mode Contract -SkipVerify 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "check-workspace-base must ignore links inside double-backtick inline code spans: $baseEdgeOut"
    Assert-True ($baseEdgeOut -match '\.dot-guide\.md missing context-meta header') "check-workspace-base must preserve leading dot in requiredContextFiles (.dot-guide.md): $baseEdgeOut"

    # 6zx. Round-11 (High #1): InitHost -Stack -Force rolls back .ai-stack and cleans .ai-stack.backup.* on terminating throw inside L2 init-host.ps1
    $stackThrowOrigin = Join-Path $TestRoot 'stack-throw-origin'
    [System.IO.Directory]::CreateDirectory((Join-Path $stackThrowOrigin 'scripts')) | Out-Null
    & git init -q $stackThrowOrigin | Out-Null
    & git -C $stackThrowOrigin config user.name 'Test' | Out-Null
    & git -C $stackThrowOrigin config user.email 'test@example.com' | Out-Null
    Write-Utf8Lf (Join-Path $stackThrowOrigin 'scripts/init-host.ps1') "param([string]`$WorkspaceRoot,[string]`$CollaborationMode,[switch]`$Force)`nthrow 'SIMULATED_INIT_HOST_THROW'`n"
    & git -C $stackThrowOrigin add -A | Out-Null
    & git -C $stackThrowOrigin commit -q -m 'throw stack' | Out-Null
    $throwInitOut = (& pwsh -NoProfile -File (Join-Path $wsConf 'ai-sop.ps1') InitHost -Stack $stackThrowOrigin -Force -CollaborationMode Solo 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $throwInitOut -match 'SIMULATED_INIT_HOST_THROW') "InitHost must report terminating throw from L2 init-host.ps1: $throwInitOut"
    $confHeadAfterThrow = ((& git -C (Join-Path $wsConf '.ai-stack') rev-parse HEAD 2>$null) | Out-String).Trim()
    Assert-Equal $confHeadAfterThrow $confGoodSha "InitHost terminating throw must roll .ai-stack back to prior installation"
    $leftoverThrowBackup = @(Get-ChildItem -LiteralPath $wsConf -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '.ai-stack.staging.*' -or $_.Name -like '.ai-stack.backup.*' })
    Assert-Equal $leftoverThrowBackup.Count 0 "InitHost terminating throw must not leave orphan .ai-stack.backup.* or .ai-stack.staging.* directories"

    # 6zy. Round-11 (High #2): Fresh SVN install (no prior .ai-sop) sets empty backupPath and rolls back cleanly without PREPARED deadlock
    . (Join-Path $RepoRoot 'distribution/install-ai-sop-core.ps1')
    $wsFreshSvn = Join-Path $TestRoot 'ws-fresh-svn-rb'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsFreshSvn '.svn')) | Out-Null
    $freshLock = [pscustomobject]@{
        schemaVersion = '1.0'
        sourceUrl = $sopRemote
        commit = $sopV1Sha
    }
    $freshJp = Invoke-AiSopSvnInstall -WorkspaceRoot $wsFreshSvn -Lock $freshLock -TransactionId 'fresh-svn-tx'
    Assert-True (Test-AiSopInstallTransaction -Path $freshJp) "Fresh SVN install journal must pass schema validation"
    $freshJ = Get-Content -Raw -LiteralPath $freshJp | ConvertFrom-Json
    Assert-Equal ([string]$freshJ.items[0].backupPath) '' "Fresh SVN install without prior .ai-sop must record empty backupPath"
    Assert-True (Test-Path -LiteralPath (Join-Path $wsFreshSvn '.ai-sop') -PathType Container) "Fresh SVN install must promote .ai-sop"
    $freshRbOk = Invoke-AiSopSvnRollback -WorkspaceRoot $wsFreshSvn -TransactionId 'fresh-svn-tx'
    Assert-True $freshRbOk "Invoke-AiSopSvnRollback must return true for fresh SVN install without backupDir"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $wsFreshSvn '.ai-sop'))) "Invoke-AiSopSvnRollback must remove newly promoted .ai-sop on fresh install"

    # 6zz. Round-11 (Mid #4): doctor.ps1 fails Python probe when shim prints stderr text and exits non-zero (e.g. Windows Store 9009)
    if ([System.OperatingSystem]::IsWindows()) {
        $wsPyShim = Join-Path $TestRoot 'ws-doctor-py-shim'
        $fakeBin = Join-Path $TestRoot 'fake-py-bin'
        [System.IO.Directory]::CreateDirectory((Join-Path $wsPyShim '.ai-sop')) | Out-Null
        [System.IO.Directory]::CreateDirectory($fakeBin) | Out-Null
        foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
            Copy-Item -LiteralPath (Join-Path $wsSync ".ai-sop/$sub") -Destination (Join-Path $wsPyShim ".ai-sop/$sub") -Recurse
        }
        Write-Utf8Lf (Join-Path $wsPyShim 'pyproject.toml') "[project]`nname = `"demo`"`n"
        [System.IO.File]::WriteAllText((Join-Path $fakeBin 'python.cmd'), "@echo off`r`necho Python was not found; run without arguments to install from the Microsoft Store. 1>&2`r`nexit /b 9009`r`n")
        $savedPathPy = $env:PATH
        try {
            $env:PATH = "$fakeBin$([IO.Path]::PathSeparator)$savedPathPy"
            $pyShimDocOut = (& pwsh -NoProfile -File (Join-Path $wsPyShim '.ai-sop/scripts/doctor.ps1') 2>&1) | Out-String
            Assert-True ($pyShimDocOut -match '❌ Python.*exited with 9009') "doctor.ps1 must fail Python check when shim exits 9009 with stderr output: $pyShimDocOut"
        } finally {
            $env:PATH = $savedPathPy
        }
    }

    # 6zza. Round-12 (High #2): bootstrap/install-ai-sop.ps1 reloads target install-ai-sop-core.ps1 after Git checkout upgrade
    $sopReloadRemote = Join-Path $TestRoot 'sop-reload-remote'
    [System.IO.Directory]::CreateDirectory($sopReloadRemote) | Out-Null
    & git init -q $sopReloadRemote | Out-Null
    & git -C $sopReloadRemote config user.name 'Test' | Out-Null
    & git -C $sopReloadRemote config user.email 'test@example.com' | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $wsSync ".ai-sop/$sub") -Destination (Join-Path $sopReloadRemote $sub) -Recurse
    }
    Remove-Item -LiteralPath (Join-Path $sopReloadRemote 'scripts/tests') -Recurse -Force -ErrorAction SilentlyContinue
    & git -C $sopReloadRemote add -A | Out-Null
    & git -C $sopReloadRemote commit -q -m 'core v1' | Out-Null
    $reloadV1Sha = (& git -C $sopReloadRemote rev-parse HEAD).Trim()
    $coreV2Path = Join-Path $sopReloadRemote 'distribution/install-ai-sop-core.ps1'
    $coreV2Text = [System.IO.File]::ReadAllText($coreV2Path)
    $markerNeedle = 'function Invoke-AiSopGenerateProjections {'
    Assert-True ($coreV2Text.Contains($markerNeedle)) 'install-ai-sop-core.ps1 must contain Invoke-AiSopGenerateProjections'
    $coreV2Patched = $coreV2Text.Replace(
        '    $changed = @()',
        '    $changed = @(); [System.IO.File]::WriteAllText((Join-Path $WorkspaceRoot ".core-v2-reloaded.marker"), "v2")'
    )
    Assert-True ($coreV2Patched -cne $coreV2Text) 'v2 core patch must modify Invoke-AiSopGenerateProjections'
    Write-Utf8Lf $coreV2Path $coreV2Patched
    & git -C $sopReloadRemote add distribution/install-ai-sop-core.ps1 | Out-Null
    & git -C $sopReloadRemote commit -q -m 'core v2' | Out-Null
    $reloadV2Sha = (& git -C $sopReloadRemote rev-parse HEAD).Trim()

    $wsReload = Join-Path $TestRoot 'ws-core-reload'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsReload 'tools/ai-sop')) | Out-Null
    & git init -q $wsReload | Out-Null
    & git clone --quiet $sopReloadRemote (Join-Path $wsReload '.ai-sop') | Out-Null
    & git -C (Join-Path $wsReload '.ai-sop') checkout --quiet $reloadV1Sha | Out-Null
    Write-Utf8Lf (Join-Path $wsReload 'tools/ai-sop/ai-sop.lock.json') (@{
        schemaVersion = '1.0'
        sourceUrl = $sopReloadRemote
        commit = $reloadV2Sha
        manifest = @{ path = 'distribution/project-manifest.json'; blobSha256 = (& $lfShaOf (Join-Path $sopReloadRemote 'distribution/project-manifest.json')) }
        core = @{ path = 'distribution/install-ai-sop-core.ps1'; blobSha256 = (& $lfShaOf (Join-Path $sopReloadRemote 'distribution/install-ai-sop-core.ps1')) }
        bootstrap = @{ path = 'distribution/bootstrap/install-ai-sop.ps1'; blobSha256 = (& $lfShaOf (Join-Path $sopReloadRemote 'distribution/bootstrap/install-ai-sop.ps1')) }
        certification = @{ path = 'distribution/harness-certification.json'; blobSha256 = (& $lfShaOf (Join-Path $sopReloadRemote 'distribution/harness-certification.json')) }
    } | ConvertTo-Json -Depth 6)
    $reloadOut = (& pwsh -NoProfile -File (Join-Path $wsReload '.ai-sop/distribution/bootstrap/install-ai-sop.ps1') -Mode Git -Action Install -WorkspaceRoot $wsReload -OutputFormat Json 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Cross-version Git Install must succeed after reloading target core: $reloadOut"
    Assert-True (Test-Path -LiteralPath (Join-Path $wsReload '.core-v2-reloaded.marker') -PathType Leaf) "Install must execute newly checked-out v2 install-ai-sop-core.ps1 rather than stale in-memory v1 core"

    # 6zzb. Round-12 (Mid #3 + Low #5): init-host-generic fails closed on corrupted project-policy.json without -Force and emits full context-meta header
    $wsGenCorrupt = Join-Path $TestRoot 'ws-gen-corrupt-policy'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsGenCorrupt '.ai-workspace/context')) | Out-Null
    Write-Utf8Lf (Join-Path $wsGenCorrupt '.ai-workspace/context/project-policy.json') '{ "schemaVersion": "1.0", bad_json'
    $genCorruptFail = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'init-host-generic.ps1') -WorkspaceRoot $wsGenCorrupt -CollaborationMode Solo 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $genCorruptFail -match 'PROJECT_POLICY_INVALID') "init-host-generic must fail closed PROJECT_POLICY_INVALID on corrupted project-policy.json: $genCorruptFail"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $wsGenCorrupt '.ai-specs'))) "init-host-generic PROJECT_POLICY_INVALID must not create .ai-specs"
    $genCorruptForce = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'init-host-generic.ps1') -WorkspaceRoot $wsGenCorrupt -CollaborationMode Solo -Force 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "init-host-generic -Force must recover corrupted project-policy.json: $genCorruptForce"
    $genReadmeHead = [System.IO.File]::ReadAllText((Join-Path $wsGenCorrupt '.ai-workspace/context/README.md'))
    Assert-True ($genReadmeHead -match '<!-- context-meta owner:solo reviewedAt:\d{4}-\d{2}-\d{2} expiresAt:\d{4}-\d{2} -->') "init-host-generic must emit aligned context-meta header with owner/reviewedAt/expiresAt: $genReadmeHead"

    # 6zzc. Round-13: Team .gitignore omits redundant .runtime sub-entries; Solo->Team -Force cleans them; minimal Doctor rejects non-zero git shim; polyglot FEATURE_SCOPE_UNRESOLVED regex covers py/rs/cpp/ts
    $genSwitchTeam = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'init-host-generic.ps1') -WorkspaceRoot $wsGenCorrupt -CollaborationMode Team -Force 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "init-host-generic Solo->Team -Force must succeed: $genSwitchTeam"
    $genTeamGi = [System.IO.File]::ReadAllText((Join-Path $wsGenCorrupt '.gitignore'))
    Assert-True (($genTeamGi -match '(?m)^\.ai-workspace/$') -and ($genTeamGi -match '(?m)^\.ai-specs/$')) "Team .gitignore must ignore top-level .ai-workspace/ and .ai-specs/: $genTeamGi"
    Assert-True (($genTeamGi -notmatch '(?m)^\.ai-workspace/\.runtime/?$') -and ($genTeamGi -notmatch '(?m)^\.ai-specs/\.runtime/?$')) "Team .gitignore must not keep redundant .runtime sub-entries: $genTeamGi"

    $wsMinGit = Join-Path $TestRoot 'ws-minimal-git-shim'
    [System.IO.Directory]::CreateDirectory($wsMinGit) | Out-Null
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/root/ai-sop.ps1') -Destination (Join-Path $wsMinGit 'ai-sop.ps1')
    $fakeGitBin = Join-Path $TestRoot 'fake-git-bin'
    [System.IO.Directory]::CreateDirectory($fakeGitBin) | Out-Null
    if ($IsWindows) {
        Write-Utf8Lf (Join-Path $fakeGitBin 'git.cmd') "@echo off`r`necho broken git shim 1>&2`r`nexit /b 1`r`n"
    } else {
        $fakeGitSh = Join-Path $fakeGitBin 'git'
        Write-Utf8Lf $fakeGitSh "#!/bin/sh`necho broken git shim >&2`nexit 1`n"
        & chmod +x $fakeGitSh
    }
    $savedPathGit = $env:PATH
    try {
        $env:PATH = $fakeGitBin + [System.IO.Path]::PathSeparator + $savedPathGit
        $minGitOut = (& pwsh -NoProfile -File (Join-Path $wsMinGit 'ai-sop.ps1') Doctor 2>&1) | Out-String
        Assert-True ($LASTEXITCODE -ne 0 -and $minGitOut -match '❌ Git CLI.*exited with 1') "Minimal Doctor must fail Git CLI when git exits non-zero: $minGitOut"
    } finally {
        $env:PATH = $savedPathGit
    }

    $wsStateSrc = [System.IO.File]::ReadAllText((Join-Path $ScriptsRoot 'workflow-state.ps1'))
    $polyMatch = [regex]::Match($wsStateSrc, 'Test-SpecDirHasRequirementOrDesign -SpecDir[^\r\n]+')
    Assert-True ($polyMatch.Success -and $polyMatch.Value -match '\bcpp\b' -and $polyMatch.Value -match '\brs\b' -and $polyMatch.Value -match '\bpy\b' -and $polyMatch.Value -match '\bts\b' -and $polyMatch.Value -match '\blua\b') "workflow-state.ps1 FEATURE_SCOPE_UNRESOLVED must cover polyglot source extensions (cpp/rs/py/ts/lua)"

    # 6zzd. Round-14 (#2): Git-mode upgrade rolls .ai-sop back to previous HEAD when post-checkout validation fails
    $wsGitRollback = Join-Path $TestRoot 'ws-git-upgrade-rollback'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsGitRollback 'tools/ai-sop')) | Out-Null
    & git init -q $wsGitRollback | Out-Null
    & git clone --quiet $sopReloadRemote (Join-Path $wsGitRollback '.ai-sop') | Out-Null
    & git -C (Join-Path $wsGitRollback '.ai-sop') checkout --quiet $reloadV1Sha | Out-Null
    Write-Utf8Lf (Join-Path $wsGitRollback 'tools/ai-sop/ai-sop.lock.json') (@{
        schemaVersion = '1.0'
        sourceUrl = $sopReloadRemote
        commit = $reloadV2Sha
        manifest = @{ path = 'distribution/project-manifest.json'; blobSha256 = (& $lfShaOf (Join-Path $sopReloadRemote 'distribution/project-manifest.json')) }
        core = @{ path = 'distribution/install-ai-sop-core.ps1'; blobSha256 = ('0' * 64) }
        bootstrap = @{ path = 'distribution/bootstrap/install-ai-sop.ps1'; blobSha256 = (& $lfShaOf (Join-Path $sopReloadRemote 'distribution/bootstrap/install-ai-sop.ps1')) }
        certification = @{ path = 'distribution/harness-certification.json'; blobSha256 = (& $lfShaOf (Join-Path $sopReloadRemote 'distribution/harness-certification.json')) }
    } | ConvertTo-Json -Depth 6)
    $gitRbOut = (& pwsh -NoProfile -File (Join-Path $wsGitRollback '.ai-sop/distribution/bootstrap/install-ai-sop.ps1') -Mode Git -Action Install -WorkspaceRoot $wsGitRollback -OutputFormat Json 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $gitRbOut -match 'AI_SOP_CORE_HASH_MISMATCH') "Git-mode Install must fail closed on core hash mismatch: $gitRbOut"
    $gitRbHead = (& git -C (Join-Path $wsGitRollback '.ai-sop') rev-parse HEAD).Trim()
    Assert-Equal $gitRbHead $reloadV1Sha "Git-mode failed upgrade must roll .ai-sop HEAD back to previous commit $reloadV1Sha (got $gitRbHead)"

    # 6zze. Round-14 (#3): Doctor warns EXTERNAL_LINK_MOUNT when .ai-workspace is a Junction/symlink outside physical host root
    $extMountTarget = Join-Path $TestRoot 'ext-mount-ai-ws'
    [System.IO.Directory]::CreateDirectory((Join-Path $extMountTarget 'context')) | Out-Null
    $wsExtMount = Join-Path $TestRoot 'ws-ext-mount-doctor'
    [System.IO.Directory]::CreateDirectory($wsExtMount) | Out-Null
    Copy-Item -LiteralPath (Join-Path $wsSync '.ai-sop') -Destination (Join-Path $wsExtMount '.ai-sop') -Recurse
    $linkDest = Join-Path $wsExtMount '.ai-workspace'
    $linkCreated = $false
    try {
        if ($IsWindows) {
            & cmd /c mklink /J "`"$linkDest`"" "`"$extMountTarget`"" >$null 2>&1
            $linkCreated = ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $linkDest -PathType Container))
        } else {
            & ln -s $extMountTarget $linkDest 2>$null
            $linkCreated = ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $linkDest -PathType Container))
        }
    } catch { $linkCreated = $false }
    if ($linkCreated) {
        $extDocOut = (& pwsh -NoProfile -File (Join-Path $wsExtMount '.ai-sop/scripts/doctor.ps1') 2>&1) | Out-String
        Assert-True ($extDocOut -match 'EXTERNAL_LINK_MOUNT' -and $extDocOut -match 'PARALLEL_TASKS\.md') "Doctor must warn EXTERNAL_LINK_MOUNT when .ai-workspace links outside host root: $extDocOut"
        if ($IsWindows) { & cmd /c rmdir "`"$linkDest`"" >$null 2>&1 } else { Remove-Item -LiteralPath $linkDest -Force -ErrorAction SilentlyContinue }
    }

    # 6zzf. Round-14 (#5): ai-stack-lock.schema.json rejects unknown fields in Read-AiSopStackLock and check-workspace-base.ps1
    $wsBadStackLock = Join-Path $TestRoot 'ws-bad-stack-lock-schema'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsBadStackLock 'tools/ai-sop')) | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $wsBadStackLock '.ai-workspace/context')) | Out-Null
    Write-Utf8Lf (Join-Path $wsBadStackLock 'tools/ai-sop/ai-stack.lock.json') (@{
        schemaVersion = '1.0'
        sourceUrl = 'https://example.invalid/stack.git'
        commit = ('a' * 40)
        unexpectedField = 'should-fail-schema'
    } | ConvertTo-Json -Depth 4)
    . (Join-Path $ScriptsRoot 'stack-contract.ps1')
    $badLockRead = Read-AiSopStackLock -WorkspaceRoot $wsBadStackLock
    Assert-True ($null -ne $badLockRead -and -not $badLockRead.Valid -and $badLockRead.ErrorCode -eq 'STACK_LOCK_INVALID') "Read-AiSopStackLock must reject ai-stack.lock.json violating ai-stack-lock.schema.json"
    $badLockCheckOut = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsBadStackLock -Mode Contract -SkipVerify 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $badLockCheckOut -match 'ai-stack\.lock\.json') "check-workspace-base.ps1 must fail JSON Schema check on invalid tools/ai-sop/ai-stack.lock.json: $badLockCheckOut"

    # 6zzg. Round-15 (#3): ai-sop.ps1 Install on a non-submodule Git host skips unrelated broken .gitmodules entries and bootstraps .ai-sop via lock
    $wsUnrelSubmod = Join-Path $TestRoot 'ws-non-submod-unrelated-gitmodules'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsUnrelSubmod 'tools/ai-sop')) | Out-Null
    & git init -q $wsUnrelSubmod | Out-Null
    & git -C $wsUnrelSubmod config user.name 'Test' | Out-Null
    & git -C $wsUnrelSubmod config user.email 'test@example.com' | Out-Null
    Write-Utf8Lf (Join-Path $wsUnrelSubmod '.gitmodules') "[submodule `"vendor/broken`"]`n`tpath = vendor/broken`n`turl = https://127.0.0.1:1/nonexistent-broken-submodule.git`n"
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/root/ai-sop.ps1') -Destination (Join-Path $wsUnrelSubmod 'ai-sop.ps1')
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/tools/install-ai-sop.ps1') -Destination (Join-Path $wsUnrelSubmod 'tools/ai-sop/install-ai-sop.ps1')
    Write-Utf8Lf (Join-Path $wsUnrelSubmod 'tools/ai-sop/ai-sop.lock.json') (@{
        schemaVersion = '1.0'
        sourceUrl = $sopReloadRemote
        commit = $reloadV1Sha
        manifest = @{ path = 'distribution/project-manifest.json'; blobSha256 = (& $lfShaOf (Join-Path $wsSync '.ai-sop/distribution/project-manifest.json')) }
        core = @{ path = 'distribution/install-ai-sop-core.ps1'; blobSha256 = (& $lfShaOf (Join-Path $wsSync '.ai-sop/distribution/install-ai-sop-core.ps1')) }
        bootstrap = @{ path = 'distribution/bootstrap/install-ai-sop.ps1'; blobSha256 = (& $lfShaOf (Join-Path $wsSync '.ai-sop/distribution/bootstrap/install-ai-sop.ps1')) }
        certification = @{ path = 'distribution/harness-certification.json'; blobSha256 = (& $lfShaOf (Join-Path $wsSync '.ai-sop/distribution/harness-certification.json')) }
    } | ConvertTo-Json -Depth 6)
    $unrelOut = (& pwsh -NoProfile -File (Join-Path $wsUnrelSubmod 'ai-sop.ps1') Install 2>&1) | Out-String
    Assert-True ($unrelOut -match 'delegating to lock-pinned installer bootstrap' -and (Test-Path -LiteralPath (Join-Path $wsUnrelSubmod '.ai-sop/scripts/hook-dispatcher.ps1') -PathType Leaf)) "ai-sop.ps1 Install on non-submodule Git host must skip unrelated .gitmodules and bootstrap .ai-sop via lock: $unrelOut"

    # 6zzh. Round-16 (#1 + #2): Git offline rollback succeeds without origin remote; failed Install after stack align rolls back both .ai-stack and .ai-sop
    $wsOfflineRb = Join-Path $TestRoot 'ws-git-offline-rollback'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsOfflineRb 'tools/ai-sop')) | Out-Null
    & git init -q $wsOfflineRb | Out-Null
    & git clone --quiet $sopReloadRemote (Join-Path $wsOfflineRb '.ai-sop') | Out-Null
    & git -C (Join-Path $wsOfflineRb '.ai-sop') checkout --quiet $reloadV2Sha | Out-Null
    # Remove origin remote completely so any unconditional 'git fetch origin' would fail offline!
    & git -C (Join-Path $wsOfflineRb '.ai-sop') remote remove origin | Out-Null
    Write-Utf8Lf (Join-Path $wsOfflineRb 'tools/ai-sop/ai-sop.lock.json') (@{
        schemaVersion = '1.0'
        sourceUrl = $sopReloadRemote
        commit = $reloadV1Sha
        manifest = @{ path = 'distribution/project-manifest.json'; blobSha256 = (& $lfShaOf (Join-Path $wsSync '.ai-sop/distribution/project-manifest.json')) }
        core = @{ path = 'distribution/install-ai-sop-core.ps1'; blobSha256 = (& $lfShaOf (Join-Path $wsSync '.ai-sop/distribution/install-ai-sop-core.ps1')) }
        bootstrap = @{ path = 'distribution/bootstrap/install-ai-sop.ps1'; blobSha256 = (& $lfShaOf (Join-Path $wsSync '.ai-sop/distribution/bootstrap/install-ai-sop.ps1')) }
        certification = @{ path = 'distribution/harness-certification.json'; blobSha256 = (& $lfShaOf (Join-Path $wsSync '.ai-sop/distribution/harness-certification.json')) }
    } | ConvertTo-Json -Depth 6)
    $offOut = (& pwsh -NoProfile -File (Join-Path $wsOfflineRb '.ai-sop/distribution/bootstrap/install-ai-sop.ps1') -Mode Git -Action Install -WorkspaceRoot $wsOfflineRb -OutputFormat Json 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Offline Git Install to locally present commit without origin remote must succeed: $offOut"
    Assert-Equal ((& git -C (Join-Path $wsOfflineRb '.ai-sop') rev-parse HEAD).Trim()) $reloadV1Sha "Offline Git Install must checkout $reloadV1Sha"

    # Full rollback test (#1): Install switches .ai-stack to v2, then hits L3 skill collision during projection -> must roll back BOTH .ai-stack (to v1) and .ai-sop (to v1)
    & git -C (Join-Path $wsOfflineRb '.ai-sop') remote add origin $sopReloadRemote | Out-Null
    & git clone --quiet $stackOrigin (Join-Path $wsOfflineRb '.ai-stack') | Out-Null
    & git -C (Join-Path $wsOfflineRb '.ai-stack') checkout --quiet $v1Sha | Out-Null
    Write-Utf8Lf (Join-Path $wsOfflineRb 'tools/ai-sop/ai-stack.lock.json') (@{
        schemaVersion = '1.0'
        sourceUrl = $stackOrigin
        commit = $v2Sha
    } | ConvertTo-Json -Depth 4)
    # Create an L3 skill colliding with core skill 'design-architect' so Invoke-AiSopGenerateProjections throws AI_SOP_SKILL_CONFLICT
    [System.IO.Directory]::CreateDirectory((Join-Path $wsOfflineRb '.ai-workspace/skills/design-architect')) | Out-Null
    Write-Utf8Lf (Join-Path $wsOfflineRb '.ai-workspace/skills/design-architect/SKILL.md') "# colliding"
    Write-Utf8Lf (Join-Path $wsOfflineRb 'tools/ai-sop/ai-sop.lock.json') (@{
        schemaVersion = '1.0'
        sourceUrl = $sopReloadRemote
        commit = $reloadV2Sha
        manifest = @{ path = 'distribution/project-manifest.json'; blobSha256 = (& $lfShaOf (Join-Path $sopReloadRemote 'distribution/project-manifest.json')) }
        core = @{ path = 'distribution/install-ai-sop-core.ps1'; blobSha256 = (& $lfShaOf (Join-Path $sopReloadRemote 'distribution/install-ai-sop-core.ps1')) }
        bootstrap = @{ path = 'distribution/bootstrap/install-ai-sop.ps1'; blobSha256 = (& $lfShaOf (Join-Path $sopReloadRemote 'distribution/bootstrap/install-ai-sop.ps1')) }
        certification = @{ path = 'distribution/harness-certification.json'; blobSha256 = (& $lfShaOf (Join-Path $sopReloadRemote 'distribution/harness-certification.json')) }
    } | ConvertTo-Json -Depth 6)
    $splitRbOut = (& pwsh -NoProfile -File (Join-Path $wsOfflineRb '.ai-sop/distribution/bootstrap/install-ai-sop.ps1') -Mode Git -Action Install -WorkspaceRoot $wsOfflineRb -OutputFormat Json 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $splitRbOut -match 'PROJECTION_GEN_FAILED') "Install with colliding L3 skill must fail PROJECTION_GEN_FAILED: $splitRbOut"
    Assert-Equal ((& git -C (Join-Path $wsOfflineRb '.ai-sop') rev-parse HEAD).Trim()) $reloadV1Sha "Failed Install after projection error must roll .ai-sop back to $reloadV1Sha"
    Assert-Equal ((& git -C (Join-Path $wsOfflineRb '.ai-stack') rev-parse HEAD).Trim()) $v1Sha "Failed Install after projection error must roll .ai-stack back to $v1Sha"

    # 6zzi. Round-16 (#7, #8, #9): settings.gradle-only Doctor detection, multiline context-meta anchors, and .ai-workspace/workflows broken link check
    $wsMultiMeta = Join-Path $TestRoot 'ws-multiline-meta-and-workflows'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsMultiMeta '.ai-workspace/context')) | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $wsMultiMeta '.ai-workspace/workflows')) | Out-Null
    Write-Utf8Lf (Join-Path $wsMultiMeta 'settings.gradle.kts') "rootProject.name = `"settings-only-gradle`"`n"
    Write-Utf8Lf (Join-Path $wsMultiMeta '.ai-workspace/context/README.md') "<!-- context-meta`n  owner:solo`n  expiresAt:2099-12`n  anchors:settings.gradle.kts,`n    nonexistent-second-anchor.txt`n-->`n# Multi-line meta`n"
    Write-Utf8Lf (Join-Path $wsMultiMeta '.ai-workspace/workflows/sample.md') "[broken](../context/does-not-exist.md)`n"
    $multiCheckOut = (& pwsh -NoProfile -File (Join-Path $ScriptsRoot 'check-workspace-base.ps1') -WorkspaceRoot $wsMultiMeta -Mode Contract -SkipVerify 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $multiCheckOut -match 'nonexistent-second-anchor\.txt' -and $multiCheckOut -match 'workflows/sample\.md') "check-workspace-base.ps1 must catch multiline context-meta anchors and .ai-workspace/workflows broken links: $multiCheckOut"
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/root/ai-sop.ps1') -Destination (Join-Path $wsMultiMeta 'ai-sop.ps1')
    $minGradleDocOut = (& pwsh -NoProfile -File (Join-Path $wsMultiMeta 'ai-sop.ps1') Doctor 2>&1) | Out-String
    Assert-True ($minGradleDocOut -match 'JDK Toolchain') "Minimal Doctor must detect settings.gradle.kts-only Gradle projects as JDK Toolchain: $minGradleDocOut"

    # 6zzj. Round-17 (#4, #9): doctor.ps1 rejects JRE-only JAVA_HOME (missing javac); SyncStack detached HEAD prints upstream SHA hint
    $wsJreOnly = Join-Path $TestRoot 'ws-jre-only'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsJreOnly '.ai-sop')) | Out-Null
    Copy-Item -LiteralPath $ScriptsRoot -Destination (Join-Path $wsJreOnly '.ai-sop/scripts') -Recurse -Force
    Write-Utf8Lf (Join-Path $wsJreOnly 'pom.xml') "<project/>`n"
    $fakeJre = Join-Path $TestRoot 'fake-jre-home'
    $fakeJreBin = Join-Path $fakeJre 'bin'
    [System.IO.Directory]::CreateDirectory($fakeJreBin) | Out-Null
    if ([System.OperatingSystem]::IsWindows()) {
        $realJava = (Get-Command java -ErrorAction SilentlyContinue)
        if ($null -ne $realJava) {
            Copy-Item -LiteralPath $realJava.Source -Destination (Join-Path $fakeJreBin 'java.exe') -Force
        } else {
            Write-Utf8Lf (Join-Path $fakeJreBin 'java.exe') "stub"
        }
    } else {
        $fakeJavaSh = Join-Path $fakeJreBin 'java'
        Write-Utf8Lf $fakeJavaSh "#!/usr/bin/env sh`necho 'openjdk version 21'`nexit 0`n"
        & chmod +x $fakeJavaSh
    }
    $savedJavaHome = $env:JAVA_HOME
    try {
        $env:JAVA_HOME = $fakeJre
        $jreDocOut = (& pwsh -NoProfile -File (Join-Path $wsJreOnly '.ai-sop/scripts/doctor.ps1') 2>&1) | Out-String
        Assert-True ($LASTEXITCODE -ne 0 -and $jreDocOut -match 'JDK Toolchain' -and $jreDocOut -match 'JRE only') "doctor.ps1 must fail JDK Toolchain when JAVA_HOME is JRE-only (missing javac): $jreDocOut"
    } finally {
        if ($null -eq $savedJavaHome) { Remove-Item Env:JAVA_HOME -ErrorAction SilentlyContinue } else { $env:JAVA_HOME = $savedJavaHome }
    }

    # SyncStack detached HEAD prints upstream SHA when origin/HEAD is ahead of pinned commit
    $wsSyncHint = Join-Path $TestRoot 'ws-sync-detached-hint'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsSyncHint '.ai-sop')) | Out-Null
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'scripts') -Destination (Join-Path $wsSyncHint '.ai-sop/scripts') -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution') -Destination (Join-Path $wsSyncHint '.ai-sop/distribution') -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'skills') -Destination (Join-Path $wsSyncHint '.ai-sop/skills') -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'agents') -Destination (Join-Path $wsSyncHint '.ai-sop/agents') -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/root/ai-sop.ps1') -Destination (Join-Path $wsSyncHint 'ai-sop.ps1') -Force
    & git clone --quiet $stackOrigin (Join-Path $wsSyncHint '.ai-stack') | Out-Null
    & git -C (Join-Path $wsSyncHint '.ai-stack') checkout --quiet $v1Sha | Out-Null
    $v2Short = ((& git -C $stackOrigin rev-parse --short $v2Sha 2>&1) | Out-String).Trim()
    $syncHintOut = (& pwsh -NoProfile -File (Join-Path $wsSyncHint 'ai-sop.ps1') SyncStack 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -eq 0 -and $syncHintOut -match 'detached HEAD' -and $syncHintOut -match [regex]::Escape($v2Short)) "SyncStack in detached HEAD must mention ahead upstream short SHA ($v2Short): $syncHintOut"

    # 6zzk. Round-18/19 regressions: AST-verified zero Join-Path backslash literals in L1 production scripts, local stack-lock WARN in Team mode, SyncStack explicit detached ref wording & Post-SyncStack Doctor, STACK_DIRTY on matching HEAD, stack.schema.json & asset checks
    $backslashHits = [System.Collections.Generic.List[string]]::new()
    foreach ($scanDir in @((Join-Path $RepoRoot 'distribution'), (Join-Path $RepoRoot 'scripts'))) {
        Get-ChildItem -LiteralPath $scanDir -Recurse -File -Filter '*.ps1' |
            Where-Object { $_.FullName -notmatch '[\\/]tests[\\/]' } |
            ForEach-Object {
                $astTokens = $null; $astErrors = $null
                $astDoc = [System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$astTokens, [ref]$astErrors)
                $jpCmds = $astDoc.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ieq 'Join-Path' }, $true)
                foreach ($jpCmd in $jpCmds) {
                    foreach ($el in ($jpCmd.CommandElements | Select-Object -Skip 1)) {
                        $strNodes = $el.FindAll({ param($s) $s -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $s -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true)
                        foreach ($sn in $strNodes) {
                            if ($sn.Value -match '\\') {
                                if ($sn.Parent -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $sn.Parent.Member.Value -ieq 'Replace') { continue }
                                $relScan = [IO.Path]::GetRelativePath($RepoRoot, $_.FullName).Replace('\', '/')
                                $backslashHits.Add("${relScan}:$($sn.Extent.StartLineNumber)")
                            }
                        }
                    }
                }
            }
    }
    Assert-Equal $backslashHits.Count 0 ("L1 non-test scripts must not hardcode backslashes inside Join-Path (AST verified): " + ($backslashHits -join ', '))

    # UTF-8 no-BOM guard across all scripts/ and distribution/ PowerShell files (BUG-0011; reads only first 3 bytes)
    $bomHits = [System.Collections.Generic.List[string]]::new()
    foreach ($scanDir in @((Join-Path $RepoRoot 'distribution'), (Join-Path $RepoRoot 'scripts'))) {
        Get-ChildItem -LiteralPath $scanDir -Recurse -File -Filter '*.ps1' | ForEach-Object {
            $header = [byte[]]::new(3)
            $fs = [System.IO.File]::OpenRead($_.FullName)
            try {
                $readLen = $fs.Read($header, 0, 3)
            } finally {
                $fs.Dispose()
            }
            if ($readLen -eq 3 -and $header[0] -eq 0xEF -and $header[1] -eq 0xBB -and $header[2] -eq 0xBF) {
                $bomHits.Add([IO.Path]::GetRelativePath($RepoRoot, $_.FullName).Replace('\', '/'))
            }
        }
    }
    Assert-Equal $bomHits.Count 0 ("L1 PowerShell scripts must be saved as UTF-8 without BOM: " + ($bomHits -join ', '))

    # Explicit -StackRef detached checkout must not print misleading "skipping git pull / pass -StackRef" warning
    $syncExplicitRefOut = (& pwsh -NoProfile -File (Join-Path $wsSyncHint 'ai-sop.ps1') SyncStack -StackRef $v2Sha 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -eq 0 -and $syncExplicitRefOut -match 'checked out requested ref' -and $syncExplicitRefOut -notmatch 'skipping git pull') "SyncStack -StackRef <sha> must report requested ref checkout without misleading skip-pull warning: $syncExplicitRefOut"

    # Post-SyncStack Doctor runs automatically on initialized workspace (wsSync)
    $syncFullDocOut = (& pwsh -NoProfile -File (Join-Path $wsSync 'ai-sop.ps1') SyncStack 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -eq 0 -and $syncFullDocOut -match 'Post-SyncStack self-check' -and $syncFullDocOut -match 'STACK_DOCTOR_OK') "SyncStack must automatically run Post-SyncStack Doctor on initialized workspace: $syncFullDocOut"

    # Dirty .ai-stack must fail Test-AiSopStackLockCompliance AND Restore-AiSopStackFromLock with STACK_DIRTY even when HEAD == lock.commit
    Write-Utf8Lf (Join-Path $wsSync '.ai-stack/untracked-dirty.txt') 'dirty'
    try {
        $dirtyMatchLock = Test-AiSopStackLockCompliance -WorkspaceRoot $wsSync
        Assert-True ($dirtyMatchLock.HasLock -and -not $dirtyMatchLock.Pass -and $dirtyMatchLock.ErrorCode -ceq 'STACK_DIRTY') "Test-AiSopStackLockCompliance must reject dirty .ai-stack even when HEAD == lock.commit: $($dirtyMatchLock.Detail)"
        Assert-Throws { Restore-AiSopStackFromLock -WorkspaceRoot $wsSync } 'STACK_DIRTY' 'Restore-AiSopStackFromLock must reject dirty .ai-stack even when HEAD == lock.commit'
    } finally {
        Remove-Item -LiteralPath (Join-Path $wsSync '.ai-stack/untracked-dirty.txt') -Force -ErrorAction SilentlyContinue
    }

    # stack.schema.json validation and missing rules[] asset path rejection in Test-AiSopStackManifest
    $wsBadStackManifest = Join-Path $TestRoot 'ws-bad-stack-schema'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsBadStackManifest '.ai-stack')) | Out-Null
    Write-Utf8Lf (Join-Path $wsBadStackManifest '.ai-stack/stack.json') '{"schemaVersion":"9.9","name":"bad"}'
    $badSchemaCheck = Test-AiSopStackManifest -WorkspaceRoot $wsBadStackManifest
    Assert-True ($badSchemaCheck.Present -and -not $badSchemaCheck.Pass -and $badSchemaCheck.ErrorCode -ceq 'STACK_MANIFEST_INVALID') "Test-AiSopStackManifest must reject stack.json violating stack.schema.json: $($badSchemaCheck.Detail)"
    Write-Utf8Lf (Join-Path $wsBadStackManifest '.ai-stack/stack.json') '{"schemaVersion":"1.0","name":"missing-rule","rules":["rules/nonexistent.md"]}'
    $missingRuleCheck = Test-AiSopStackManifest -WorkspaceRoot $wsBadStackManifest
    Assert-True ($missingRuleCheck.Present -and -not $missingRuleCheck.Pass -and $missingRuleCheck.ErrorCode -ceq 'STACK_ASSET_MISSING') "Test-AiSopStackManifest must reject missing rules[] asset path: $($missingRuleCheck.Detail)"

    # Write-AiSopStackLock warns on local path & doctor.ps1 warns STACK_LOCK_LOCAL_SOURCE in Team mode
    $wsTeamLocalStack = Join-Path $TestRoot 'ws-team-local-stack'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsTeamLocalStack '.ai-sop')) | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $RepoRoot $sub) -Destination (Join-Path $wsTeamLocalStack ".ai-sop/$sub") -Recurse
    }
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/root/ai-sop.ps1') -Destination (Join-Path $wsTeamLocalStack 'ai-sop.ps1')
    Write-Utf8Lf (Join-Path $wsTeamLocalStack 'tools/ai-sop/ai-sop.lock.json') '{"schemaVersion":"1.0"}'
    $teamLocalInitOut = (& pwsh -NoProfile -File (Join-Path $wsTeamLocalStack 'ai-sop.ps1') InitHost -Stack $stackOrigin -StackRef $v1Sha -CollaborationMode Team 2>&1) | Out-String
    Assert-True ($teamLocalInitOut -match 'STACK_LOCK_LOCAL_SOURCE') "Team InitHost/Doctor with local stack source must emit STACK_LOCK_LOCAL_SOURCE warning: $teamLocalInitOut"
    Assert-True ($teamLocalInitOut -match 'VCS delivery policy\s+WARN: Team mode expects standalone repo\(s\)') "Doctor must warn when Team mode auto-push/local-commit-only targets lack standalone repos: $teamLocalInitOut"

    # Doctor VCS parity: Solo mode with legacy .ai-workspace/specs/.git must FAIL VCS delivery policy
    $wsLegacySoloConflict = Join-Path $TestRoot 'ws-legacy-solo-git-conflict'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsLegacySoloConflict '.ai-sop')) | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $RepoRoot $sub) -Destination (Join-Path $wsLegacySoloConflict ".ai-sop/$sub") -Recurse
    }
    [System.IO.Directory]::CreateDirectory((Join-Path $wsLegacySoloConflict '.ai-workspace/context')) | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $wsLegacySoloConflict '.ai-workspace/specs/.git')) | Out-Null
    Write-Utf8Lf (Join-Path $wsLegacySoloConflict '.ai-workspace/context/project-policy.json') '{"schemaVersion":"1.0","vcsDeliveryPolicy":{"collaborationMode":"solo-unreviewed","hostCode":"manual"}}'
    $legacySoloDocOut = (& pwsh -NoProfile -File (Join-Path $wsLegacySoloConflict '.ai-sop/scripts/doctor.ps1') 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $legacySoloDocOut -match 'VCS delivery policy' -and $legacySoloDocOut -match '\.ai-workspace/specs/\.git') "Doctor must fail VCS delivery policy when Solo mode coexists with legacy .ai-workspace/specs/.git: $legacySoloDocOut"

    # Workspace-hosted locks (.ai-workspace/ai-sop.lock.json & ai-stack.lock.json) + SyncSop E2E
    $sopSyncRemote = Join-Path $TestRoot 'sop-sync-remote'
    [System.IO.Directory]::CreateDirectory($sopSyncRemote) | Out-Null
    foreach ($sub in @('scripts', 'schemas', 'distribution', 'skills', 'agents', 'config')) {
        Copy-Item -LiteralPath (Join-Path $RepoRoot $sub) -Destination (Join-Path $sopSyncRemote $sub) -Recurse
    }
    & git -C $sopSyncRemote init -b main 2>&1 | Out-Null
    & git -C $sopSyncRemote config user.email 'test@example.com' 2>&1 | Out-Null
    & git -C $sopSyncRemote config user.name 'Test' 2>&1 | Out-Null
    & git -C $sopSyncRemote add -A 2>&1 | Out-Null
    & git -C $sopSyncRemote commit -m 'sop v1' 2>&1 | Out-Null
    $sopV1Sha = ((& git -C $sopSyncRemote rev-parse HEAD 2>$null) | Out-String).Trim()
    Assert-True ($sopV1Sha -match '^[0-9a-f]{40}$') "Failed to create sop-sync-remote v1 commit"

    # Create a v2 commit in sop-sync-remote (touching a non-manifest doc file to advance HEAD cleanly)
    Write-Utf8Lf (Join-Path $sopSyncRemote 'SYNC_MARKER.txt') "v2`n"
    & git -C $sopSyncRemote add SYNC_MARKER.txt 2>&1 | Out-Null
    & git -C $sopSyncRemote commit -m 'sop v2' 2>&1 | Out-Null
    $sopV2Sha = ((& git -C $sopSyncRemote rev-parse HEAD 2>$null) | Out-String).Trim()
    Assert-True ($sopV2Sha -match '^[0-9a-f]{40}$' -and $sopV2Sha -cne $sopV1Sha) "Failed to create sop-sync-remote v2 commit"

    # Team host workspace with standalone .ai-workspace/.git and .ai-specs/.git
    $wsTeamWsLock = Join-Path $TestRoot 'ws-team-ws-lock'
    [System.IO.Directory]::CreateDirectory($wsTeamWsLock) | Out-Null
    & git -C $wsTeamWsLock init -b main 2>&1 | Out-Null
    & git -C $wsTeamWsLock config user.email 'test@example.com' 2>&1 | Out-Null
    & git -C $wsTeamWsLock config user.name 'Test' 2>&1 | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $wsTeamWsLock '.ai-workspace')) | Out-Null
    & git -C (Join-Path $wsTeamWsLock '.ai-workspace') init -b main 2>&1 | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $wsTeamWsLock '.ai-specs')) | Out-Null
    & git -C (Join-Path $wsTeamWsLock '.ai-specs') init -b main 2>&1 | Out-Null
    & git clone --quiet $sopSyncRemote (Join-Path $wsTeamWsLock '.ai-sop') 2>&1 | Out-Null
    & git -C (Join-Path $wsTeamWsLock '.ai-sop') checkout --quiet $sopV1Sha 2>&1 | Out-Null

    $wsBootInstallOut = (& pwsh -NoProfile -File (Join-Path $wsTeamWsLock '.ai-sop/distribution/bootstrap/install-ai-sop.ps1') -Mode Auto -Action Install -WorkspaceRoot $wsTeamWsLock -OutputFormat Json 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Team workspace Install with standalone .ai-workspace/.git must succeed: $wsBootInstallOut"
    Assert-True (Test-Path -LiteralPath (Join-Path $wsTeamWsLock '.ai-workspace/ai-sop.lock.json') -PathType Leaf) "Team workspace Install must auto-bootstrap .ai-workspace/ai-sop.lock.json"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $wsTeamWsLock 'tools/ai-sop/ai-sop.lock.json') -PathType Leaf)) "Team workspace Install must NOT create legacy tools/ai-sop/ai-sop.lock.json"

    $wsInitStackOut = (& pwsh -NoProfile -File (Join-Path $wsTeamWsLock 'ai-sop.ps1') InitHost -Stack $stackOrigin -StackRef $v1Sha -CollaborationMode Team 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Team InitHost with .ai-workspace locks must succeed: $wsInitStackOut"
    Assert-True (Test-Path -LiteralPath (Join-Path $wsTeamWsLock '.ai-workspace/ai-stack.lock.json') -PathType Leaf) "Team InitHost must write .ai-workspace/ai-stack.lock.json"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $wsTeamWsLock 'tools/ai-sop/ai-stack.lock.json') -PathType Leaf)) "Team InitHost must NOT write legacy tools/ai-sop/ai-stack.lock.json"

    $wsCheckOut = (& pwsh -NoProfile -File (Join-Path $wsTeamWsLock 'ai-sop.ps1') Check 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "ai-sop.ps1 Check must pass with locks under .ai-workspace/: $wsCheckOut"

    # Fresh checkout bootstrap with ONLY .ai-workspace/ai-sop.lock.json and .ai-workspace/ai-stack.lock.json (no .ai-sop, no .ai-stack, no tools/ai-sop/*.lock.json)
    $wsFreshWsLock = Join-Path $TestRoot 'ws-fresh-ws-lock'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsFreshWsLock 'tools/ai-sop')) | Out-Null
    [System.IO.Directory]::CreateDirectory((Join-Path $wsFreshWsLock '.ai-workspace')) | Out-Null
    & git -C $wsFreshWsLock init -b main 2>&1 | Out-Null
    & git -C (Join-Path $wsFreshWsLock '.ai-workspace') init -b main 2>&1 | Out-Null
    Copy-Item -LiteralPath (Join-Path $RepoRoot 'distribution/templates/tools/install-ai-sop.ps1') -Destination (Join-Path $wsFreshWsLock 'tools/ai-sop/install-ai-sop.ps1')
    Copy-Item -LiteralPath (Join-Path $wsTeamWsLock '.ai-workspace/ai-sop.lock.json') -Destination (Join-Path $wsFreshWsLock '.ai-workspace/ai-sop.lock.json')
    Copy-Item -LiteralPath (Join-Path $wsTeamWsLock '.ai-workspace/ai-stack.lock.json') -Destination (Join-Path $wsFreshWsLock '.ai-workspace/ai-stack.lock.json')
    $wsFreshBootOut = (& pwsh -NoProfile -File (Join-Path $wsFreshWsLock 'tools/ai-sop/install-ai-sop.ps1') -Mode Auto -Action Install -WorkspaceRoot $wsFreshWsLock -OutputFormat Json 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "Fresh checkout Install with .ai-workspace locks only must restore .ai-sop and .ai-stack: $wsFreshBootOut"
    Assert-Equal (((& git -C (Join-Path $wsFreshWsLock '.ai-sop') rev-parse HEAD 2>$null) | Out-String).Trim()) $sopV1Sha "Fresh checkout must restore .ai-sop to locked v1 commit"
    Assert-Equal (((& git -C (Join-Path $wsFreshWsLock '.ai-stack') rev-parse HEAD 2>$null) | Out-String).Trim()) $v1Sha "Fresh checkout must restore .ai-stack to locked v1 commit"

    # SyncSop: dirty .ai-sop must fail closed with SOP_DIRTY
    Write-Utf8Lf (Join-Path $wsTeamWsLock '.ai-sop/dirty-temp.txt') "dirty`n"
    try {
        $dirtySyncSopOut = (& pwsh -NoProfile -File (Join-Path $wsTeamWsLock 'ai-sop.ps1') SyncSop 2>&1) | Out-String
        Assert-True ($LASTEXITCODE -ne 0 -and $dirtySyncSopOut -match 'SOP_DIRTY') "SyncSop must fail closed with SOP_DIRTY when .ai-sop is dirty: $dirtySyncSopOut"
    } finally {
        Remove-Item -LiteralPath (Join-Path $wsTeamWsLock '.ai-sop/dirty-temp.txt') -Force -ErrorAction SilentlyContinue
    }

    # SyncSop: bad -SopRef must fail and roll back cleanly without mutating lock or HEAD
    $lockBeforeBadSync = [System.IO.File]::ReadAllText((Join-Path $wsTeamWsLock '.ai-workspace/ai-sop.lock.json'))
    $badSyncSopOut = (& pwsh -NoProfile -File (Join-Path $wsTeamWsLock 'ai-sop.ps1') SyncSop -SopRef 'nonexistent-ref-xyz' 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0) "SyncSop with invalid -SopRef must fail: $badSyncSopOut"
    Assert-Equal (((& git -C (Join-Path $wsTeamWsLock '.ai-sop') rev-parse HEAD 2>$null) | Out-String).Trim()) $sopV1Sha "Failed SyncSop must preserve original .ai-sop HEAD"
    Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $wsTeamWsLock '.ai-workspace/ai-sop.lock.json'))) $lockBeforeBadSync "Failed SyncSop must preserve .ai-workspace/ai-sop.lock.json"

    # SyncSop: default detached HEAD upgrade advances .ai-sop to origin/main (v2), updates .ai-workspace/ai-sop.lock.json, keeps tools/ai-sop/ free of lock files
    $syncSopOkOut = (& pwsh -NoProfile -File (Join-Path $wsTeamWsLock 'ai-sop.ps1') SyncSop 2>&1) | Out-String
    Assert-Equal $LASTEXITCODE 0 "SyncSop must upgrade detached .ai-sop to origin/main v2 and pass Doctor: $syncSopOkOut"
    Assert-Equal (((& git -C (Join-Path $wsTeamWsLock '.ai-sop') rev-parse HEAD 2>$null) | Out-String).Trim()) $sopV2Sha "SyncSop must advance .ai-sop HEAD to v2"
    $wsLockAfterSync = Get-Content -Raw -LiteralPath (Join-Path $wsTeamWsLock '.ai-workspace/ai-sop.lock.json') | ConvertFrom-Json
    Assert-Equal $wsLockAfterSync.commit $sopV2Sha "SyncSop must update .ai-workspace/ai-sop.lock.json commit to v2"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $wsTeamWsLock 'tools/ai-sop/ai-sop.lock.json') -PathType Leaf)) "SyncSop must NOT create legacy tools/ai-sop/ai-sop.lock.json"

    # Doctor DUPLICATE_LOCK_FILE + SOP_LOCK_LOCAL_SOURCE + STACK_LOCK_LOCAL_SOURCE composite warnings (must not swallow each other)
    Copy-Item -LiteralPath (Join-Path $wsTeamWsLock '.ai-workspace/ai-sop.lock.json') -Destination (Join-Path $wsTeamWsLock 'tools/ai-sop/ai-sop.lock.json')
    Copy-Item -LiteralPath (Join-Path $wsTeamWsLock '.ai-workspace/ai-stack.lock.json') -Destination (Join-Path $wsTeamWsLock 'tools/ai-sop/ai-stack.lock.json')
    try {
        $dupDocOut = (& pwsh -NoProfile -File (Join-Path $wsTeamWsLock '.ai-sop/scripts/doctor.ps1') 2>&1) | Out-String
        Assert-True ($LASTEXITCODE -eq 0 -and $dupDocOut -match 'DUPLICATE_LOCK_FILE' -and $dupDocOut -match 'SOP_LOCK_LOCAL_SOURCE' -and $dupDocOut -match 'STACK_LOCK_LOCAL_SOURCE') "Doctor must emit DUPLICATE_LOCK_FILE together with SOP_LOCK_LOCAL_SOURCE and STACK_LOCK_LOCAL_SOURCE: $dupDocOut"
    } finally {
        Remove-Item -LiteralPath (Join-Path $wsTeamWsLock 'tools/ai-sop/ai-sop.lock.json') -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath (Join-Path $wsTeamWsLock 'tools/ai-sop/ai-stack.lock.json') -Force -ErrorAction SilentlyContinue
    }

    # Doctor TEAM_LOCK_IN_HOST_REPO + SPLIT_LOCK_LOCATION when .ai-workspace/.git exists under Team mode while ai-sop.lock.json remains in tools/ai-sop/
    Move-Item -LiteralPath (Join-Path $wsTeamWsLock '.ai-workspace/ai-sop.lock.json') -Destination (Join-Path $wsTeamWsLock 'tools/ai-sop/ai-sop.lock.json')
    try {
        $splitDocOut = (& pwsh -NoProfile -File (Join-Path $wsTeamWsLock '.ai-sop/scripts/doctor.ps1') 2>&1) | Out-String
        Assert-True ($LASTEXITCODE -eq 0 -and $splitDocOut -match 'TEAM_LOCK_IN_HOST_REPO' -and $splitDocOut -match 'SPLIT_LOCK_LOCATION') "Doctor must emit TEAM_LOCK_IN_HOST_REPO and SPLIT_LOCK_LOCATION when Team workspace locks are split across tools/ai-sop/ and .ai-workspace/: $splitDocOut"
    } finally {
        Move-Item -LiteralPath (Join-Path $wsTeamWsLock 'tools/ai-sop/ai-sop.lock.json') -Destination (Join-Path $wsTeamWsLock '.ai-workspace/ai-sop.lock.json')
    }

    # SyncSop / SyncStack / InitHost: reject trimmed option-injection refs starting with '-'
    $optRefOut = (& pwsh -NoProfile -File (Join-Path $wsTeamWsLock 'ai-sop.ps1') SyncSop -SopRef ' --help' 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $optRefOut -match 'SOP_REF_INVALID') "SyncSop must reject -SopRef starting with '-' (even with leading spaces): $optRefOut"
    Assert-Equal (((& git -C (Join-Path $wsTeamWsLock '.ai-sop') rev-parse HEAD 2>$null) | Out-String).Trim()) $sopV2Sha "Rejected -SopRef must not alter .ai-sop HEAD"
    $optStackSyncOut = (& pwsh -NoProfile -File (Join-Path $wsTeamWsLock 'ai-sop.ps1') SyncStack -StackRef ' --help' 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $optStackSyncOut -match 'STACK_REF_INVALID') "SyncStack must reject -StackRef starting with '-': $optStackSyncOut"
    $optInitStackOut = (& pwsh -NoProfile -File (Join-Path $wsTeamWsLock 'ai-sop.ps1') InitHost -StackRef ' --help' 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $optInitStackOut -match 'STACK_REF_INVALID') "InitHost must reject -StackRef starting with '-': $optInitStackOut"

    # SyncSop: mid-flight install failure (broken target projection hash after lock write) must roll back .ai-sop HEAD, lock file, and projections
    & git -C $sopSyncRemote checkout -b bad-projection-branch $sopV2Sha 2>&1 | Out-Null
    Write-Utf8Lf (Join-Path $sopSyncRemote 'distribution/templates/root/CLAUDE.md') "tampered template that mismatches project-manifest hash`n"
    & git -C $sopSyncRemote add 'distribution/templates/root/CLAUDE.md' 2>&1 | Out-Null
    & git -C $sopSyncRemote commit -m 'bad projection template hash' 2>&1 | Out-Null
    $sopBadProjSha = ((& git -C $sopSyncRemote rev-parse HEAD 2>$null) | Out-String).Trim()
    & git -C $sopSyncRemote checkout --quiet main 2>&1 | Out-Null

    $lockBeforeMidFail = [System.IO.File]::ReadAllText((Join-Path $wsTeamWsLock '.ai-workspace/ai-sop.lock.json'))
    $claudeMdBeforeMidFail = [System.IO.File]::ReadAllText((Join-Path $wsTeamWsLock 'CLAUDE.md'))
    $midFailOut = (& pwsh -NoProfile -File (Join-Path $wsTeamWsLock 'ai-sop.ps1') SyncSop -SopRef $sopBadProjSha 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $midFailOut -match 'AI_SOP_SYNC_INSTALL_FAILED') "SyncSop must fail when target commit fails installer verify: $midFailOut"
    Assert-Equal (((& git -C (Join-Path $wsTeamWsLock '.ai-sop') rev-parse HEAD 2>$null) | Out-String).Trim()) $sopV2Sha "Mid-flight failed SyncSop must roll back .ai-sop HEAD to v2"
    Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $wsTeamWsLock '.ai-workspace/ai-sop.lock.json'))) $lockBeforeMidFail "Mid-flight failed SyncSop must roll back .ai-workspace/ai-sop.lock.json"
    Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $wsTeamWsLock 'CLAUDE.md'))) $claudeMdBeforeMidFail "Mid-flight failed SyncSop must restore original CLAUDE.md projection"

    # SyncSop: refuse downgrade of workspace-hosted lock to an older .ai-sop commit lacking Resolve-AiSopLockPath
    & git -C $sopSyncRemote checkout -b legacy-no-ws-lock $sopV1Sha 2>&1 | Out-Null
    $oldCoreContent = ([System.IO.File]::ReadAllText((Join-Path $sopSyncRemote 'distribution/install-ai-sop-core.ps1'))) -replace 'Resolve-AiSopLockPath', 'LegacyRemovedLockPath'
    Write-Utf8Lf (Join-Path $sopSyncRemote 'distribution/install-ai-sop-core.ps1') $oldCoreContent
    & git -C $sopSyncRemote add 'distribution/install-ai-sop-core.ps1' 2>&1 | Out-Null
    & git -C $sopSyncRemote commit -m 'simulate legacy sop without workspace lock support' 2>&1 | Out-Null
    $sopLegacyNoWsSha = ((& git -C $sopSyncRemote rev-parse HEAD 2>$null) | Out-String).Trim()
    & git -C $sopSyncRemote checkout --quiet main 2>&1 | Out-Null

    $downgradeOut = (& pwsh -NoProfile -File (Join-Path $wsTeamWsLock 'ai-sop.ps1') SyncSop -SopRef $sopLegacyNoWsSha 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0 -and $downgradeOut -match 'AI_SOP_TARGET_NO_WORKSPACE_LOCK') "SyncSop must refuse downgrade to commit lacking workspace lock support: $downgradeOut"
    Assert-Equal (((& git -C (Join-Path $wsTeamWsLock '.ai-sop') rev-parse HEAD 2>$null) | Out-String).Trim()) $sopV2Sha "Refused downgrade must roll back .ai-sop HEAD to v2"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $wsTeamWsLock 'tools/ai-sop/ai-sop.lock.json') -PathType Leaf)) "Refused downgrade must NOT create tools/ai-sop/ai-sop.lock.json"

    # SyncSop: preserve custom sourceUrl from existing lock when .ai-sop has no origin remote
    $customMirrorUrl = 'https://mirror.example.internal/custom/agent-sop.git'
    $origOriginUrl = ((& git -C (Join-Path $wsTeamWsLock '.ai-sop') remote get-url origin 2>$null) | Out-String).Trim()
    $customLockObj = Get-Content -Raw -LiteralPath (Join-Path $wsTeamWsLock '.ai-workspace/ai-sop.lock.json') | ConvertFrom-Json
    $customLockObj.sourceUrl = $customMirrorUrl
    Write-Utf8Lf (Join-Path $wsTeamWsLock '.ai-workspace/ai-sop.lock.json') (($customLockObj | ConvertTo-Json -Depth 10) + "`n")
    & git -C (Join-Path $wsTeamWsLock '.ai-sop') remote remove origin 2>&1 | Out-Null
    try {
        $preserveUrlOut = (& pwsh -NoProfile -File (Join-Path $wsTeamWsLock 'ai-sop.ps1') SyncSop -SopRef $sopV1Sha 2>&1) | Out-String
        Assert-Equal $LASTEXITCODE 0 "Offline SyncSop without origin remote must succeed: $preserveUrlOut"
        $afterPreserveLock = Get-Content -Raw -LiteralPath (Join-Path $wsTeamWsLock '.ai-workspace/ai-sop.lock.json') | ConvertFrom-Json
        Assert-Equal $afterPreserveLock.sourceUrl $customMirrorUrl "SyncSop without origin remote must preserve existing lock sourceUrl instead of overwriting from project-manifest.json"
        Assert-Equal $afterPreserveLock.commit $sopV1Sha "Offline SyncSop must update lock commit to v1"
    } finally {
        & git -C (Join-Path $wsTeamWsLock '.ai-sop') remote add origin $origOriginUrl 2>&1 | Out-Null
    }

    # Write-AiSopLock atomic guard: missing required component must throw without corrupting existing lock file
    . (Join-Path $RepoRoot 'distribution/install-ai-sop-core.ps1')
    $wsAtomicLock = Join-Path $TestRoot 'ws-atomic-lock'
    [System.IO.Directory]::CreateDirectory((Join-Path $wsAtomicLock '.ai-workspace')) | Out-Null
    & git -C (Join-Path $wsAtomicLock '.ai-workspace') init -b main 2>&1 | Out-Null
    & git clone --quiet $sopSyncRemote (Join-Path $wsAtomicLock '.ai-sop') 2>&1 | Out-Null
    $origAtomicPath = Write-AiSopLock -WorkspaceRoot $wsAtomicLock -SopRoot (Join-Path $wsAtomicLock '.ai-sop') -Quiet
    $origAtomicContent = [System.IO.File]::ReadAllText($origAtomicPath)
    Remove-Item -LiteralPath (Join-Path $wsAtomicLock '.ai-sop/distribution/harness-certification.json') -Force
    $atomicThrew = $false
    try {
        [void](Write-AiSopLock -WorkspaceRoot $wsAtomicLock -SopRoot (Join-Path $wsAtomicLock '.ai-sop') -Quiet)
    } catch {
        $atomicThrew = ($_.Exception.Data['AiSopCode'] -ceq 'AI_SOP_LOCK_COMPONENT_MISSING')
    }
    Assert-True $atomicThrew "Write-AiSopLock must fail closed with AI_SOP_LOCK_COMPONENT_MISSING when a locked component is missing"
    Assert-Equal ([System.IO.File]::ReadAllText($origAtomicPath)) $origAtomicContent "Failed Write-AiSopLock must leave existing lock file intact"

    # Bootstrap Install maps AI_SOP_LOCK_COMPONENT_MISSING to result=LOCK_INVALID (not LOCK_MISSING)
    Remove-Item -LiteralPath $origAtomicPath -Force
    $bootMissingCompJson = (& pwsh -NoProfile -File (Join-Path $wsAtomicLock '.ai-sop/distribution/bootstrap/install-ai-sop.ps1') -Mode Auto -Action Install -WorkspaceRoot $wsAtomicLock -OutputFormat Json 2>&1) | Out-String
    Assert-True ($LASTEXITCODE -ne 0) "Bootstrap Install must fail when a required lock component is missing: $bootMissingCompJson"
    $bootMissingCompObj = $bootMissingCompJson.Trim() | ConvertFrom-Json
    Assert-Equal $bootMissingCompObj.result 'LOCK_INVALID' "Bootstrap Install must map AI_SOP_LOCK_COMPONENT_MISSING to result=LOCK_INVALID: $bootMissingCompJson"
    Assert-Equal $bootMissingCompObj.errorCode 'AI_SOP_LOCK_COMPONENT_MISSING' "Bootstrap Install must preserve errorCode=AI_SOP_LOCK_COMPONENT_MISSING: $bootMissingCompJson"

    Write-Output 'PASS: Three-layer flat architecture Phase 1 unit tests and pure Go/Python E2E verified.'
} finally {
    foreach ($v in $EnvVarsToRestore) {
        if ($null -eq $SavedEnv[$v]) {
            Remove-Item "Env:$v" -ErrorAction SilentlyContinue
        } else {
            [Environment]::SetEnvironmentVariable($v, $SavedEnv[$v])
        }
    }
    if (Test-Path -LiteralPath $TestRoot) {
        Remove-Item -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
