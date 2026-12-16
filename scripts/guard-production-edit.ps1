#requires -Version 7.0

# Shared Guard policy library. Native payload parsing, transaction recovery,
# deduplication, lifecycle processing and envelope rendering are owned by
# hook-dispatcher.ps1. This file performs only target classification and the
# exact session-bound Owner 1.1 authorization decision.

$script:GuardClaudeRoot = Split-Path -Parent $PSScriptRoot
$script:GuardPathIdentityScript = Join-Path $PSScriptRoot "path-identity.ps1"
$script:GuardTransactionScript = Join-Path (
    $PSScriptRoot
) "workflow-transaction.ps1"
$script:GuardSessionScript = Join-Path $PSScriptRoot "workflow-session.ps1"
$script:GuardOwnerSchema = Join-Path (
    $script:GuardClaudeRoot
) "schemas/workflow-owner.schema.json"

if (-not (Get-Command Resolve-PhysicalPathIdentity -ErrorAction SilentlyContinue)) {
    . $script:GuardPathIdentityScript
}
if (-not (Get-Command Get-AiSopWorkspaceScopeHash -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot "workspace-identity.ps1")
}
if (-not (Get-Command Get-AiSopEffectiveProjectPolicy -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot "project-policy.ps1")
}
if (-not (Get-Command Get-AiSopWorkflowSha256 -ErrorAction SilentlyContinue)) {
    . $script:GuardTransactionScript
}
if (-not (Get-Command Get-AiSopWorkflowSessionKey -ErrorAction SilentlyContinue)) {
    . $script:GuardSessionScript
}
. (Join-Path $PSScriptRoot 'task-execution.ps1')
. (Join-Path $PSScriptRoot 'task-delegation.ps1')

function Get-AiSopGuardRoot {
    if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_GUARD_ROOT)) {
        return [System.IO.Path]::GetFullPath($env:AI_SOP_GUARD_ROOT)
    }
    if (-not [string]::IsNullOrWhiteSpace($script:DispatcherClaudeRoot)) {
        return $script:DispatcherClaudeRoot
    }
    return Split-Path -Parent $PSScriptRoot
}

function Test-AiSopGuardEnvSkipEnabled {
    $envSkip = if (-not [string]::IsNullOrEmpty($env:AI_SOP_SKIP_OWNER_GUARD)) {
        $env:AI_SOP_SKIP_OWNER_GUARD
    } else {
        $env:SERVER_NEW_SKIP_OWNER_GUARD
    }
    return $envSkip -eq "1"
}

function Test-AiSopGuardEnvSkipDenied {
    $envSkip = if (-not [string]::IsNullOrEmpty($env:AI_SOP_SKIP_OWNER_GUARD)) {
        $env:AI_SOP_SKIP_OWNER_GUARD
    } else {
        $env:SERVER_NEW_SKIP_OWNER_GUARD
    }
    return (-not [string]::IsNullOrEmpty($envSkip) -and $envSkip -ne "1")
}

function Test-AiSopGuardEscapeEnabled {
    [CmdletBinding()]
    param()

    # 人工维护可通过环境变量或 .guard-disabled 停用防护；这不代表正常 T1。
    # 功能令牌仅在 Get-AiSopGuardDecision 内匹配会话绑定的功能，不全局放行。
    if (Test-AiSopGuardEnvSkipEnabled) { return $true }
    if (Test-AiSopGuardEnvSkipDenied) { return $false }

    $switchPath = Join-Path (Get-AiSopGuardRoot) ".guard-disabled"
    return (Test-Path -LiteralPath $switchPath)
}

function Get-AiSopGuardTokenRecord {
    if (Test-AiSopGuardEnvSkipDenied) {
        return $null
    }
    $tokenPath = Join-Path (Get-AiSopGuardRoot) ".guard-token.json"
    if (-not (Test-Path -LiteralPath $tokenPath -PathType Leaf)) {
        return $null
    }
    try {
        $token = Get-Content -LiteralPath $tokenPath -Raw | ConvertFrom-Json
        $expires = [DateTimeOffset]::Parse([string]$token.expiresAt)
        if ([DateTimeOffset]::UtcNow -ge $expires) {
            Remove-Item -LiteralPath $tokenPath -Force -ErrorAction SilentlyContinue
            return $null
        }
        $feature = [string]$token.feature
        if ([string]::IsNullOrWhiteSpace($feature)) {
            return $null
        }
        return [pscustomobject]@{
            Feature = $feature
            Path = $tokenPath
        }
    } catch {
        [Console]::Error.WriteLine('[WARN] GUARD_TOKEN_INVALID: 人工维护令牌不可读取或格式无效，继续执行正常防护。')
        return $null
    }
}

function Test-AiSopGuardGovernanceSwitchPath {
    param(
        [string]$Path,
        [string]$WorkspaceRoot = ""
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }
    $guardRoot = [System.IO.Path]::GetFullPath((Get-AiSopGuardRoot))
    $candidates = @(
        [System.IO.Path]::GetFullPath((Join-Path $guardRoot ".guard-disabled")),
        [System.IO.Path]::GetFullPath((Join-Path $guardRoot ".guard-token.json"))
    )
    $guardParent = Split-Path -Parent $guardRoot
    if (-not [string]::IsNullOrWhiteSpace($guardParent)) {
        $candidates += [System.IO.Path]::GetFullPath((Join-Path $guardParent ".ai-workspace/trusted-siblings.local.json"))
    }
    if (-not [string]::IsNullOrWhiteSpace($WorkspaceRoot)) {
        $wsFull = [System.IO.Path]::GetFullPath($WorkspaceRoot)
        $wsSopRoot = Join-Path $wsFull ".ai-sop"
        $candidates += [System.IO.Path]::GetFullPath((Join-Path $wsSopRoot ".guard-disabled"))
        $candidates += [System.IO.Path]::GetFullPath((Join-Path $wsSopRoot ".guard-token.json"))
        $candidates += [System.IO.Path]::GetFullPath((Join-Path $wsFull ".ai-workspace/trusted-siblings.local.json"))
    }
    $physical = [System.IO.Path]::GetFullPath($Path)
    foreach ($candidate in $candidates) {
        if ($physical.Equals($candidate, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    return $false
}

function Test-AiSopGuardGovernanceLayerPath {
    param(
        [string]$Path,
        [string]$WorkspaceRoot = ""
    )

    if ([string]::IsNullOrWhiteSpace($Path) -or [string]::IsNullOrWhiteSpace($WorkspaceRoot)) {
        return $false
    }
    $wsLex = [System.IO.Path]::GetFullPath($WorkspaceRoot)
    $wsPhys = try { Resolve-PhysicalPathIdentity -Path $WorkspaceRoot } catch { $wsLex }
    $protectedLayers = [System.Collections.Generic.List[string]]::new()
    foreach ($wsCandidate in @($wsLex, $wsPhys) | Select-Object -Unique) {
        foreach ($layerName in @(".ai-sop", ".ai-stack")) {
            $layerLex = [System.IO.Path]::GetFullPath((Join-Path $wsCandidate $layerName))
            if (-not $protectedLayers.Contains($layerLex)) {
                $protectedLayers.Add($layerLex)
            }
            try {
                $layerPhys = Resolve-PhysicalPathIdentity -Path $layerLex
                if (-not $protectedLayers.Contains($layerPhys)) {
                    $protectedLayers.Add($layerPhys)
                }
            } catch {}
        }
    }
    $targetLex = [System.IO.Path]::GetFullPath($Path)
    $targetPhys = try { Resolve-PhysicalPathIdentity -Path $Path } catch { $targetLex }
    foreach ($layerRoot in $protectedLayers) {
        if (
            (Test-AiSopGuardPathWithinRoot -Path $targetLex -Root $layerRoot) -or
            (Test-AiSopGuardPathWithinRoot -Path $targetPhys -Root $layerRoot)
        ) {
            return $true
        }
    }
    return $false
}

function New-AiSopGuardDecision {
    param(
        [ValidateSet("ALLOW", "DENY")]
        [string]$Decision,
        [string]$ReasonCode,
        [bool]$RequiresExactOwner = $false,
        [bool]$IsProduction = $false,
        [string]$AuthorizationSnapshotSha256 = ""
    )

    return [pscustomobject][ordered]@{
        Decision = $Decision
        ReasonCode = $ReasonCode
        RequiresExactOwner = $RequiresExactOwner
        IsProduction = $IsProduction
        AuthorizationSnapshotSha256 = $AuthorizationSnapshotSha256
    }
}

function Test-AiSopGuardPathWithinRoot {
    param(
        [string]$Path,
        [string]$Root
    )

    $normalizedPath = [System.IO.Path]::GetFullPath($Path).TrimEnd(
        [System.IO.Path]::DirectorySeparatorChar,
        [System.IO.Path]::AltDirectorySeparatorChar
    )
    $normalizedRoot = [System.IO.Path]::GetFullPath($Root).TrimEnd(
        [System.IO.Path]::DirectorySeparatorChar,
        [System.IO.Path]::AltDirectorySeparatorChar
    )
    $comparison = if ([OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    return (
        $normalizedPath.Equals(
            $normalizedRoot,
            $comparison
        ) -or
        $normalizedPath.StartsWith(
            $normalizedRoot + [System.IO.Path]::DirectorySeparatorChar,
            $comparison
        )
    )
}

function Get-AiSopProductionPatterns {
    param([string]$WorkspaceRoot)

    $policy = Get-AiSopEffectiveProjectPolicy -WorkspaceRoot $WorkspaceRoot
    return @($policy.productionPatterns)
}

function Test-AiSopGuardProductionPath {
    param(
        [string]$Path,
        [string]$WorkspaceRoot
    )

    if (-not (Test-AiSopGuardPathWithinRoot -Path $Path -Root $WorkspaceRoot)) {
        throw "EDIT_PATH_OUTSIDE_WORKSPACE"
    }
    $relative = [System.IO.Path]::GetRelativePath(
        [System.IO.Path]::GetFullPath($WorkspaceRoot),
        [System.IO.Path]::GetFullPath($Path)
    )
    $normalized = ($relative -replace "\\", "/").Trim()
    while ($normalized.StartsWith("./")) {
        $normalized = $normalized.Substring(2)
    }
    $normalized = $normalized.TrimStart("/")

    $patterns = Get-AiSopProductionPatterns -WorkspaceRoot $WorkspaceRoot
    foreach ($pattern in $patterns) {
        if ($normalized -match $pattern) {
            return $true
        }
    }
    return $false
}

function Get-AiSopGuardTargetDecision {
    param([object]$HookEvent)

    $toolClass = [string]$HookEvent.toolClass
    if ($toolClass -eq "SAFE_NON_EDIT") {
        return New-AiSopGuardDecision `
            -Decision ALLOW `
            -ReasonCode SAFE_NON_EDIT
    }
    if ($toolClass -eq "UNKNOWN") {
        return New-AiSopGuardDecision `
            -Decision DENY `
            -ReasonCode TOOL_UNKNOWN
    }
    if ($toolClass -eq "OWNER_REQUIRED") {
        return New-AiSopGuardDecision `
            -Decision DENY `
            -ReasonCode OWNER_REQUIRED `
            -RequiresExactOwner $true
    }
    if ($toolClass -ne "FILE_EDIT") {
        return New-AiSopGuardDecision `
            -Decision DENY `
            -ReasonCode TOOL_UNKNOWN
    }

    $targets = @($HookEvent.targetPaths)
    if (
        $targets.Count -eq 0 -or
        @($targets | Where-Object {
            $_ -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$_)
        }).Count -gt 0
    ) {
        return New-AiSopGuardDecision `
            -Decision DENY `
            -ReasonCode EDIT_PATH_MISSING
    }

    try {
        $workspace = Resolve-PhysicalPathIdentity `
            -Path ([string]$HookEvent.workspacePath)
        $hasProductionTarget = $false
        foreach ($target in $targets) {
            $lexical = [System.IO.Path]::GetFullPath([string]$target)
            if (
                (Test-AiSopGuardGovernanceSwitchPath -Path $lexical -WorkspaceRoot $workspace) -and
                -not (Test-AiSopGuardEnvSkipEnabled)
            ) {
                return New-AiSopGuardDecision `
                    -Decision DENY `
                    -ReasonCode GOVERNANCE_SWITCH_PROTECTED
            }
            if (
                (Test-AiSopGuardGovernanceLayerPath -Path $lexical -WorkspaceRoot $workspace) -and
                -not (Test-AiSopGuardEnvSkipEnabled)
            ) {
                return New-AiSopGuardDecision `
                    -Decision DENY `
                    -ReasonCode GOVERNANCE_LAYER_READONLY
            }
            if (
                Test-AiSopGuardProductionPath `
                    -Path $lexical `
                    -WorkspaceRoot $workspace
            ) {
                $hasProductionTarget = $true
            }
            $physical = Resolve-PhysicalPathIdentity -Path $lexical
            if (-not (
                Test-AiSopGuardPathWithinRoot `
                    -Path $physical `
                    -Root $workspace
            )) {
                throw "EDIT_PATH_OUTSIDE_WORKSPACE"
            }
            if (
                (Test-AiSopGuardGovernanceSwitchPath -Path $physical -WorkspaceRoot $workspace) -and
                -not (Test-AiSopGuardEnvSkipEnabled)
            ) {
                return New-AiSopGuardDecision `
                    -Decision DENY `
                    -ReasonCode GOVERNANCE_SWITCH_PROTECTED
            }
            if (
                (Test-AiSopGuardGovernanceLayerPath -Path $physical -WorkspaceRoot $workspace) -and
                -not (Test-AiSopGuardEnvSkipEnabled)
            ) {
                return New-AiSopGuardDecision `
                    -Decision DENY `
                    -ReasonCode GOVERNANCE_LAYER_READONLY
            }
            if (
                Test-AiSopGuardProductionPath `
                    -Path $physical `
                    -WorkspaceRoot $workspace
            ) {
                $hasProductionTarget = $true
            }
        }
    } catch {
        $code = if (
            $_.Exception.Message -eq "EDIT_PATH_OUTSIDE_WORKSPACE"
        ) {
            "EDIT_PATH_OUTSIDE_WORKSPACE"
        } else {
            "EDIT_PATH_INVALID"
        }
        return New-AiSopGuardDecision `
            -Decision DENY `
            -ReasonCode $code
    }

    # 首次修改前必须登记任务；测试、配置和文档不能因目录不在生产清单而绕过。
    return New-AiSopGuardDecision `
        -Decision DENY `
        -ReasonCode OWNER_REQUIRED `
        -RequiresExactOwner $true `
        -IsProduction $hasProductionTarget
}

function Read-AiSopGuardTask {
    param(
        [System.Collections.IDictionary]$Owner,
        [string]$SpecDirectory
    )

    $taskId = [string]$Owner.taskId
    if ([string]::IsNullOrWhiteSpace($taskId)) { throw 'TASK_REQUIRED' }
    if ($taskId -cnotmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,79}$') { throw 'TASK_ID_INVALID' }
    $taskPath = Resolve-PhysicalPathIdentity -Path (Join-Path $SpecDirectory "tasks/$taskId/task.json")
    $comparison = if ([OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $prefix = $SpecDirectory.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if (-not $taskPath.StartsWith($prefix, $comparison)) { throw 'TASK_PATH_ESCAPE' }
    if (-not [IO.File]::Exists($taskPath)) { throw 'TASK_NOT_FOUND' }
    try {
        $json = (Read-AiSopWorkflowText $taskPath)
        Assert-AiSopWorkflowJsonSchema -Json $json -SchemaId TASK
        $task = ConvertFrom-AiSopWorkflowJson -Json $json -AsHashtable
    } catch {
        [Console]::Error.WriteLine('[WARN] TASK_REGISTRY_CORRUPT: 任务记录无法验证，拒绝修改。')
        throw 'TASK_REGISTRY_CORRUPT'
    }
    if ($task.taskId -cne $taskId -or $task.feature -cne $Owner.feature -or $task.ownerId -cne $Owner.ownerId) {
        throw 'TASK_IDENTITY_MISMATCH'
    }
    if ($task.status -cne 'ACTIVE') { throw 'TASK_INACTIVE' }
    if (-not (Test-AiSopIsValidTaskTier $task.tier -CaseSensitive)) { throw 'TASK_TIER_INVALID' }
    if ((Get-AiSopTaskExecutionLocality $task $Owner.workspacePath) -eq 'EXTERNAL') { throw 'TASK_EXECUTION_LOCATION_MISMATCH' }
    $conflicts=@(Get-AiSopTaskParallelProblems $SpecDirectory $taskId $Owner.workspacePath $task.tier)
    if ($conflicts.Count) { throw ($conflicts[0].Split(':')[0]) }
    return $task
}

function Read-AiSopGuardOwner {
    param(
        [string]$OwnerPath,
        [string]$ExpectedFeature
    )

    if (-not [System.IO.File]::Exists($OwnerPath)) {
        throw "OWNER_NOT_FOUND"
    }
    try {
        $json = (Read-AiSopWorkflowText $OwnerPath)
        if (-not (
            $json |
                Test-Json `
                    -SchemaFile $script:GuardOwnerSchema `
                    -ErrorAction SilentlyContinue
        )) {
            throw "OWNER_REGISTRY_CORRUPT"
        }
        $owner = ConvertFrom-AiSopWorkflowJson -Json $json -AsHashtable
    } catch {
        if ($_.Exception.Message -eq "OWNER_REGISTRY_CORRUPT") {
            throw
        }
        throw "OWNER_REGISTRY_IO_ERROR"
    }
    if ([string]$owner.feature -cne $ExpectedFeature) {
        throw "OWNER_IDENTITY_MISMATCH"
    }
    return $owner
}

function Test-AiSopGuardTransactionJournalPresent {
    param([string]$WorkspacePath = $null)
    $root = Get-AiSopWorkflowTransactionRegistryRoot -WorkspacePath $WorkspacePath
    if (-not [System.IO.Directory]::Exists($root)) {
        if ([System.IO.File]::Exists($root)) {
            throw "WORKFLOW_REGISTRY_IO_ERROR"
        }
        return $false
    }
    try {
        return @(
            [System.IO.Directory]::EnumerateFiles($root, "*.json")
        ).Count -gt 0
    } catch {
        throw "WORKFLOW_REGISTRY_IO_ERROR"
    }
}

function Get-AiSopGuardAuthorizationSnapshot {
    param(
        [System.Collections.IDictionary]$Session,
        [System.Collections.IDictionary]$Owner,
        [System.Collections.IDictionary]$Task
    )

    $snapshot = [ordered]@{
        agent = [string]$Owner.agent
        ownerId = [string]$Owner.ownerId
        feature = [string]$Owner.feature
        workflow = [string]$Owner.workflow
        workspacePath = [string]$Owner.workspacePath
        specDirectory = [string]$Owner.specDirectory
        sessionKey = [string]$Owner.sessionBinding.sessionKey
        sessionEpochId = [string]$Owner.sessionBinding.sessionEpochId
        ownerLastTransactionId = [string]$Owner.lastTransactionId
        sessionLastTransactionId = [string]$Session.lastTransactionId
        taskId = [string]$Task.taskId
        taskFeature = [string]$Task.feature
        taskOwnerId = [string]$Task.ownerId
        taskStatus = [string]$Task.status
        taskTier = [string]$Task.tier
    }
    return Get-AiSopWorkflowSha256 (
        ConvertTo-AiSopWorkflowCanonicalJson $snapshot
    )
}

function Get-AiSopExactOwnerDecision {
    param(
        [object]$HookEvent,
        [DateTimeOffset]$AcceptedAt,
        [Nullable[DateTimeOffset]]$DeadlineUtc
    )

    $sessionLocks = @()
    $ownerLock = $null
    $sessionLockPath = ""
    $ownerLockPath = ""
    try {
        Assert-AiSopWorkflowDeadline $DeadlineUtc
        $workspace = Resolve-PhysicalPathIdentity `
            -Path ([string]$HookEvent.workspacePath)
        $sessionKey = Get-AiSopWorkflowSessionKey `
            -Agent ([string]$HookEvent.agent) `
            -NativeSessionId ([string]$HookEvent.nativeSessionId) `
            -WorkspacePath $workspace
        $sessionPath = Get-AiSopWorkflowSessionPath `
            -SessionKey $sessionKey `
            -WorkspacePath $workspace
        $sessionLockPath = "$sessionPath.lock"
        # 先读取锁集合提示，再按固定顺序获取全部 Session 锁，最后获取 Owner 锁。
        $hint=Read-AiSopWorkflowSessionRecord -SessionPath $sessionPath -ExpectedSessionKey $sessionKey
        $keys=@($sessionKey)
        if ($hint.boundFeature) {
            $hintOwnerPath=Join-Path (Get-AiSopWorkflowOwnerRegistryRoot -WorkspacePath $workspace) ($hint.boundFeature.ToLowerInvariant()+'.json')
            if ([IO.File]::Exists($hintOwnerPath)) {
                $hintOwner=Read-AiSopGuardOwner -OwnerPath $hintOwnerPath -ExpectedFeature $hint.boundFeature
                if ($hintOwner.executionDelegation.status -ceq 'ACTIVE') { $keys+= [string]$hintOwner.sessionBinding.sessionKey }
            }
        }
        foreach ($key in @($keys | Sort-Object -Unique)) {
            $lockPath=(Get-AiSopWorkflowSessionPath -SessionKey $key -WorkspacePath $workspace)+'.lock'
            $handle=Enter-AiSopWorkflowFileLock -LockPath $lockPath -DeadlineUtc $DeadlineUtc
            $sessionLocks+=@{path=$lockPath;handle=$handle}
        }
        $session = Read-AiSopWorkflowSessionRecord `
            -SessionPath $sessionPath `
            -ExpectedSessionKey $sessionKey
        Assert-AiSopWorkflowSessionIdentity `
            -Record $session `
            -SessionKey $sessionKey `
            -Agent ([string]$HookEvent.agent) `
            -NativeSessionIdSha256 (
                Get-AiSopWorkflowSha256 ([string]$HookEvent.nativeSessionId)
            ) `
            -WorkspacePath $workspace
        $effective = Get-AiSopWorkflowSessionEffectiveStatus `
            -Record $session `
            -AcceptedAt $AcceptedAt
        if (
            $effective -cne "ACTIVE" -or
            [string]$session.status -cne "ACTIVE" -or
            [string]$session.lifecycleProof -cne "CONFIRMED" -or
            -not [string]::IsNullOrEmpty([string]$session.endedAt)
        ) {
            throw "SESSION_INACTIVE"
        }
        if (
            [string]::IsNullOrEmpty([string]$session.boundFeature) -or
            [string]::IsNullOrEmpty([string]$session.boundWorkflow) -or
            [string]::IsNullOrEmpty([string]$session.boundOwnerId) -or
            [string]::IsNullOrEmpty(
                [string]$session.boundSessionEpochId
            ) -or
            [string]$session.boundWorkflow -cne "SUPERPOWERS" -or
            [string]$session.boundSessionEpochId -cne
                [string]$session.sessionEpochId
        ) {
            throw "SESSION_BINDING_INVALID"
        }

        $ownerRoot = Get-AiSopWorkflowOwnerRegistryRoot -WorkspacePath $workspace
        $ownerPath = Join-Path (
            $ownerRoot
        ) (([string]$session.boundFeature).ToLowerInvariant() + ".json")
        $ownerLockPath = "$ownerPath.lock"
        $ownerLock = Enter-AiSopWorkflowFileLock `
            -LockPath $ownerLockPath `
            -DeadlineUtc $DeadlineUtc

        # A transaction that appears after the dispatcher's recovery cannot
        # overlap this exact session/owner lock pair. Its durable journal is
        # therefore evidence of an incomplete or unrelated half-state, and the
        # conservative authorization result is deny.
        if (Test-AiSopGuardTransactionJournalPresent -WorkspacePath $workspace) {
            throw "WORKFLOW_TRANSACTION_PENDING"
        }

        $owner = Read-AiSopGuardOwner `
            -OwnerPath $ownerPath `
            -ExpectedFeature ([string]$session.boundFeature)
        if (
            [string]$owner.schemaVersion -cne "1.1" -or
            [string]$owner.status -cne "ACTIVE" -or
            [string]$owner.workflow -cne "SUPERPOWERS"
        ) {
            throw "OWNER_VERSION_UNAUTHORIZED"
        }

        $expectedSpec = Resolve-AiSopFeatureSpecDirectory `
            -WorkspaceRoot $workspace `
            -Feature ([string]$session.boundFeature)
        if (-not (Test-AiSopGuardPathWithinRoot -Path $expectedSpec -Root $workspace)) {
            throw 'TASK_PATH_ESCAPE'
        }
        $ownerWorkspace = Resolve-PhysicalPathIdentity `
            -Path ([string]$owner.workspacePath)
        $ownerSpec = Resolve-PhysicalPathIdentity `
            -Path ([string]$owner.specDirectory)
        if (-not (Test-AiSopGuardPathWithinRoot -Path $ownerSpec -Root $workspace)) {
            throw 'TASK_PATH_ESCAPE'
        }
        if (-not (Test-AiSopCanonicalSpecDirectory -SpecDirectory $ownerSpec -Feature ([string]$session.boundFeature) -WorkspaceRoot $workspace)) {
            throw "OWNER_IDENTITY_MISMATCH"
        }
        $pathComparison = if ([OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
        $delegated=Test-AiSopExecutionDelegate $owner $session $AcceptedAt
        $binding=if ($delegated) { $owner.executionDelegation } else { $owner.sessionBinding }
        if ($delegated) {
            if ($owner.sessionBinding.sessionKey -notin $keys) { throw 'DELEGATION_CHANGED_RETRY' }
            $parent=Read-AiSopWorkflowSessionRecord -SessionPath (Get-AiSopWorkflowSessionPath -SessionKey $owner.sessionBinding.sessionKey -WorkspacePath $workspace) -ExpectedSessionKey $owner.sessionBinding.sessionKey
            Assert-AiSopDelegationParent $owner $parent $AcceptedAt
            if ($HookEvent.toolName -in @('Task','Agent','SendMessage','dispatch_agent','spawn_agent','invoke_subagent','InvokeSubagent','define_subagent','DefineSubagent','manage_subagents','ManageSubagents')) { throw 'DELEGATE_CONTROL_DENIED' }
        } elseif ($owner.executionDelegation.status -ceq 'ACTIVE' -and $HookEvent.toolName -notin @('Task','Agent','SendMessage','dispatch_agent','spawn_agent','invoke_subagent','InvokeSubagent','define_subagent','DefineSubagent','manage_subagents','ManageSubagents')) { throw 'TASK_EXECUTION_DELEGATED' }
        if (
            [string]$owner.agent -cne [string]$HookEvent.agent -or
            [string]$owner.ownerId -cne [string]$session.boundOwnerId -or
            -not $ownerWorkspace.Equals(
                $workspace,
                $pathComparison
            ) -or
            -not (Test-AiSopOwnerSpecDirectoryCompatible `
                -OwnerSpecDirectory $ownerSpec `
                -ResolvedSpecDirectory $expectedSpec `
                -Feature ([string]$session.boundFeature) `
                -WorkspaceRoot $workspace) -or
            [string]$binding.sessionKey -cne $sessionKey -or
            [string]$binding.sessionEpochId -cne
                [string]$session.sessionEpochId
        ) {
            throw "OWNER_IDENTITY_MISMATCH"
        }

        # 会话的 lastTransactionId 会被单独发放 Grant 推进，不能拿它等同归属事务号。
        # 未决事务已在上方检查；权限仍依赖锁内匹配的完整会话绑定和任务身份。
        # 在既有 Session -> Owner 锁内校验同一份任务，避免检查期间被暂停或换档。
        $task = Read-AiSopGuardTask -Owner $owner -SpecDirectory $expectedSpec
        $snapshotHash = Get-AiSopGuardAuthorizationSnapshot `
            -Session $session `
            -Owner $owner `
            -Task $task
        return New-AiSopGuardDecision `
            -Decision ALLOW `
            -ReasonCode EXACT_OWNER_AUTHORIZED `
            -RequiresExactOwner $true `
            -IsProduction (
                [string]$HookEvent.toolClass -ceq "FILE_EDIT"
            ) `
            -AuthorizationSnapshotSha256 $snapshotHash
    } catch {
        $code = [string]$_.Exception.Message
        if ($code -notmatch "^[A-Z][A-Z0-9_]*$") {
            $code = "GUARD_INTERNAL_ERROR"
        }
        [Console]::Error.WriteLine("[WARN] ${code}: 写前任务授权未通过。")
        return New-AiSopGuardDecision `
            -Decision DENY `
            -ReasonCode $code `
            -RequiresExactOwner $true `
            -IsProduction (
                [string]$HookEvent.toolClass -ceq "FILE_EDIT"
            )
    } finally {
        if ($null -ne $ownerLock) {
            $ownerLock.Dispose()
            Remove-AiSopWorkflowLockFile -LockPath $ownerLockPath
        }
        for ($i=$sessionLocks.Count-1; $i -ge 0; $i--) {
            $sessionLocks[$i].handle.Dispose()
            Remove-AiSopWorkflowLockFile -LockPath $sessionLocks[$i].path
        }
    }
}

function Get-AiSopGuardDecision {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$HookEvent,

        [Parameter(Mandatory)]
        [DateTimeOffset]$AcceptedAt,

        [Nullable[DateTimeOffset]]$DeadlineUtc
    )

    if ([string]$HookEvent.event -cne "PRE_TOOL_USE") {
        return New-AiSopGuardDecision `
            -Decision DENY `
            -ReasonCode EVENT_HINT_MISMATCH
    }
    $targetDecision = Get-AiSopGuardTargetDecision -HookEvent $HookEvent
    if ($targetDecision.ReasonCode -in @("GOVERNANCE_SWITCH_PROTECTED", "GOVERNANCE_LAYER_READONLY")) {
        return $targetDecision
    }

    $token = Get-AiSopGuardTokenRecord
    if ($null -ne $token -and $targetDecision.RequiresExactOwner) {
        $boundFeature = ""
        try {
            $workspace = Resolve-PhysicalPathIdentity `
                -Path ([string]$HookEvent.workspacePath)
            $sessionKey = Get-AiSopWorkflowSessionKey `
                -Agent ([string]$HookEvent.agent) `
                -NativeSessionId ([string]$HookEvent.nativeSessionId) `
                -WorkspacePath $workspace
            $sessionPath = Get-AiSopWorkflowSessionPath `
                -SessionKey $sessionKey `
                -WorkspacePath $workspace
            $session = Read-AiSopWorkflowSessionRecord `
                -SessionPath $sessionPath `
                -ExpectedSessionKey $sessionKey
            $boundFeature = [string]$session.boundFeature
        } catch {
            [Console]::Error.WriteLine('[WARN] GUARD_TOKEN_SESSION_UNBOUND: 无法确认功能令牌的会话归属，继续执行正常防护。')
            $boundFeature = ""
        }
        if (
            -not [string]::IsNullOrWhiteSpace($boundFeature) -and
            $boundFeature.Equals(
                [string]$token.Feature,
                [System.StringComparison]::OrdinalIgnoreCase
            )
        ) {
            return New-AiSopGuardDecision `
                -Decision ALLOW `
                -ReasonCode GUARD_DISABLED_FOR_FEATURE `
                -RequiresExactOwner $false `
                -IsProduction $targetDecision.IsProduction
        }
    }

    if (-not $targetDecision.RequiresExactOwner) {
        return $targetDecision
    }
    return Get-AiSopExactOwnerDecision `
        -HookEvent $HookEvent `
        -AcceptedAt $AcceptedAt `
        -DeadlineUtc $DeadlineUtc
}
