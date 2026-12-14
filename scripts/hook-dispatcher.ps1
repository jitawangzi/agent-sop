#requires -Version 7.0

[CmdletBinding()]
param(
    [ValidateSet(
        "",
        "SESSION_START",
        "PRE_INVOCATION",
        "PRE_TOOL_USE",
        "SESSION_END",
        "STOP"
    )]
    [string]$EventHint = "",
    [ValidateSet('', 'CODEX', 'PI', 'CURSOR', 'ANTIGRAVITY', 'COPILOT')][string]$AgentHint = ''
)

$ErrorActionPreference = "Stop"

$script:DispatcherWasDotSourced = $MyInvocation.InvocationName -eq "."
if (-not $script:DispatcherWasDotSourced) {
    [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
}
$script:DispatcherClaudeRoot = Split-Path -Parent $PSScriptRoot
$script:DispatcherWorkspaceRoot = Split-Path -Parent (
    $script:DispatcherClaudeRoot
)

# Missing dispatcher deps: fail-closed on write-ish hook events so production
# edits cannot proceed without Guard. Session lifecycle events still ALLOW so
# `git submodule update --init` / installer can run from a session hook.
$script:DispatcherMissingDeps = [System.Collections.Generic.List[string]]::new()
foreach ($dependency in @(
    'atomic-file.ps1',
    'native-types.ps1',
    'native/PhysicalPath.cs',
    'native/AtomicFile.cs',
    "hook-event-normalizer.ps1",
    "hook-dedup.ps1",
    "workflow-transaction.ps1",
    "workflow-session.ps1",
    "workflow-command-grant.ps1",
    'task-execution.ps1',
    'task-entry-command.ps1',
    'read-only-shell.ps1',
    "guard-production-edit.ps1"
)) {
    $depPath = Join-Path $PSScriptRoot $dependency
    if (-not (Test-Path -LiteralPath $depPath -PathType Leaf)) {
        $script:DispatcherMissingDeps.Add($depPath)
    }
}
if ($script:DispatcherMissingDeps.Count -gt 0) {
    try {
        $logDir = Join-Path ([System.IO.Path]::GetTempPath()) "ai-sop-hook"
        New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        Add-Content -LiteralPath (Join-Path $logDir "degraded.log") `
            -Value ("[" + [DateTimeOffset]::UtcNow.ToString("o") + "] .ai-sop submodule not initialized or hook deps missing. Run 'git submodule update --init' then the ai-sop installer. Missing: " + ($script:DispatcherMissingDeps -join '; '))
    } catch {}
    $writeish = $EventHint -in @("", "PRE_TOOL_USE", "PRE_INVOCATION")
    if ($writeish) {
        Write-Output '{"decision":"deny","permissionDecision":"deny","reasonCode":"SOP_DEGRADED_MISSING_DEPS"}'
        if ($script:DispatcherWasDotSourced) { return }
        exit 2
    }
    Write-Output '{"decision":"ALLOW","reasonCode":"SOP_DEGRADED_MISSING_DEPS"}'
    if ($script:DispatcherWasDotSourced) { return }
    exit 0
}

foreach ($dependency in @(
    "hook-event-normalizer.ps1",
    "hook-dedup.ps1",
    "workflow-transaction.ps1",
    "workflow-session.ps1",
    "workflow-command-grant.ps1",
    'task-execution.ps1',
    'task-entry-command.ps1',
    'read-only-shell.ps1',
    "guard-production-edit.ps1"
)) {
    . (Join-Path $PSScriptRoot $dependency)
}

function New-AiSopDispatcherResult {
    param(
        [string]$Agent,
        [ValidateSet("ALLOW", "DENY")]
        [string]$Decision,
        [string]$ReasonCode,
        [string]$GrantId = "",
        [string]$SessionKey = "",
        [string]$DedupKey = "",
        [bool]$IsDuplicate = $false,
        [bool]$SideEffectAppliedNow = $false,
        [string]$Envelope,
        [int]$ExitCode,
        [int64]$DurationMs
    )

    return [pscustomobject][ordered]@{
        Agent = $Agent
        Decision = $Decision
        ReasonCode = $ReasonCode
        GrantId = $GrantId
        SessionKey = $SessionKey
        DedupKey = $DedupKey
        IsDuplicate = $IsDuplicate
        SideEffectAppliedNow = $SideEffectAppliedNow
        Envelope = $Envelope
        ExitCode = $ExitCode
        DurationMs = $DurationMs
    }
}

function Get-AiSopDispatcherDenyReason {
    param([string]$ReasonCode)

    $prefix = "AI_SOP_GUARD_${ReasonCode}:"
    switch ($ReasonCode) {
        'TASK_PARALLEL_T3_UNSUPPORTED' {
            return "$prefix 已同步记录中存在同功能的另一项活动 T3/T4。先保留两边现场，在原工作区暂停其中一项并同步其任务记录，再继续；不能改哈希或删除任务绕过。恢复步骤见 .ai-sop/docs/PARALLEL_TASKS.md。"
        }
        { $_ -in @('TASK_ACTIVE_CONFLICT','TASK_EXECUTION_LOCATION_MISMATCH','TASK_INDEX_UNREADABLE') } {
            return "$prefix 本工作区任务归属冲突、来源不一致或任务索引损坏。先 Discover/InspectRecovery；本地任务串行，来源未知记录需正常恢复，不能仅因 owner 缺失就当作外部任务。"
        }
        "OWNER_REQUIRED" {
            return "$prefix missing active Owner. Run ./ai-sop.ps1 Task -Operation Discover to identify the feature and task; use Start for an independent task or Resume to continue it. For interrupted ownership, inspect Status and InspectRecovery before Recover, then Resume. Confirm the old agent has stopped before any forced recovery; do not auto-Claim or force-release to bypass this guard."
        }
        { $_ -in @('TASK_REQUIRED', 'TASK_NOT_FOUND', 'TASK_INACTIVE', 'SESSION_NOT_FOUND', 'SESSION_INACTIVE', 'SESSION_BINDING_INVALID', 'OWNER_NOT_FOUND') } {
            return "$prefix 写入前必须存在本会话绑定的 ACTIVE 任务和 T1/T2/T3/T4 档位。先运行 ./ai-sop.ps1 Task -Operation Discover；独立任务使用 Start（未指定默认 T2），继续任务或收编历史归属使用 Resume。Start/Resume 成功并向用户说明实际档位后再修改；正常 T1 也必须登记任务，不可用停用防护替代。"
        }
        { $_ -in @('TASK_ID_INVALID', 'TASK_PATH_ESCAPE', 'TASK_IDENTITY_MISMATCH', 'TASK_REGISTRY_CORRUPT', 'TASK_TIER_INVALID') } {
            return "$prefix 任务身份、路径或档位无效，已拒绝修改。运行 ./ai-sop.ps1 Task -Operation Discover，再用 Task -Operation InspectRecovery 核对本工作区及任务；不要手改 task.json 或停用防护来绕过。"
        }
        'EDIT_PATH_OUTSIDE_WORKSPACE' {
            return "$prefix 目标路径或工作目录位于当前 SOP 工作区之外，已被安全边界拦截。仅对当前工作区内的路径放行读写；若处于多工作区窗口需要访问其他仓库，请在对应独立工作区窗口中执行，或由人工在本机 .ai-workspace/trusted-siblings.local.json 显式登记可信兄弟仓库。"
        }
        'TRUSTED_SIBLINGS_CONFIG_INVALID' {
            return "$prefix 本机 .ai-workspace/trusted-siblings.local.json 格式无效、包含文件系统根或与当前 SOP 工作区/注册表重叠，已按 fail-closed 拦截。请由人工修正或移除该配置后重试，禁止 AI 自动修改治理配置。"
        }
        'GOVERNANCE_LAYER_READONLY' {
            return "$prefix 宿主工作区下的 .ai-sop/ 与 .ai-stack/ 属于只读治理层，禁止在宿主项目中直接修改（即使持有活跃任务锁）。请在上游 agent-sop 或技术栈仓库中修改并通过 ./ai-sop.ps1 SyncStack 或安装器升级；仅人工紧急维护可通过环境变量 AI_SOP_SKIP_OWNER_GUARD=1 显式覆盖。"
        }
        "WORKFLOW_TRANSACTION_INDETERMINATE" {
            $journalPath = ""
            if (Get-Command Get-AiSopLastIndeterminateJournalPath -ErrorAction SilentlyContinue) {
                $journalPath = Get-AiSopLastIndeterminateJournalPath
            }
            $location = if ([string]::IsNullOrWhiteSpace($journalPath)) {
                "Transaction journal location unavailable."
            } else {
                "Transaction journal: $journalPath."
            }
            return "$prefix $location Preserve the journal and target files. Run ./ai-sop.ps1 Preflight for read-only diagnostics and inspect the journal/targets. After resolving the underlying cause, retry the original operation so transaction recovery can validate the journal. If it remains indeterminate, report the diagnosis and stop edits; do not delete the journal or force-release ownership to bypass this guard. See .ai-sop/SUPERPOWERS_MANUAL.md."
        }
        default { return "$prefix operation denied by policy" }
    }
}

function ConvertTo-AiSopDispatcherEnvelope {
    param(
        [string]$Agent,
        [string]$EventHint,
        [ValidateSet("ALLOW", "DENY")]
        [string]$Decision,
        [string]$ReasonCode
    )

    # Antigravity native contracts (hooks.md):
    #   PRE_INVOCATION / STOP ALLOW -> {}
    #   PRE_TOOL_USE -> {decision:"allow"|"deny", reason?}
    # Do not emit `decision` on PreInvocation: that event only accepts injectSteps.
    if ($Agent -eq "ANTIGRAVITY") {
        if ($EventHint -ne "PRE_TOOL_USE") {
            return "{}"
        }
        $nativeDecision = $Decision.ToLowerInvariant()
        $result = [ordered]@{ decision = $nativeDecision }
        if ($Decision -eq "DENY") {
            $result.reason = Get-AiSopDispatcherDenyReason -ReasonCode $ReasonCode
        }
        return ConvertTo-Json -Compress -InputObject $result
    }

    if ($EventHint -ne "PRE_TOOL_USE" -and $Decision -eq "ALLOW") {
        return "{}"
    }

    $nativeDecision = $Decision.ToLowerInvariant()
    $reason = if ($Decision -eq "DENY") { Get-AiSopDispatcherDenyReason -ReasonCode $ReasonCode }
    switch ($Agent) {
        { $_ -in @('CLAUDE_CODE','CODEX') } {
            $specific = [ordered]@{
                hookEventName = "PreToolUse"
                permissionDecision = $nativeDecision
            }
            if ($Decision -eq "DENY") {
                $specific.permissionDecisionReason = $reason
            }
            return ConvertTo-Json `
                -Compress `
                -Depth 10 `
                -InputObject ([ordered]@{
                    hookSpecificOutput = $specific
                })
        }
        'PI' {
            $result=@{block=($Decision -eq 'DENY')}
            if ($Decision -eq 'DENY') { $result.reason=$reason }
            return ($result | ConvertTo-Json -Compress)
        }
        "COPILOT" {
            $result = [ordered]@{
                permissionDecision = $nativeDecision
            }
            if ($Decision -eq "DENY") {
                $result.permissionDecisionReason = $reason
            }
            return ConvertTo-Json -Compress -InputObject $result
        }
        "CURSOR" {
            $result = [ordered]@{
                permission = $nativeDecision
            }
            if ($Decision -eq "DENY") {
                $result.user_message = $reason
                $result.agent_message = $reason
            }
            return ConvertTo-Json -Compress -InputObject $result
        }
        default {
            $result = [ordered]@{
                decision = $nativeDecision
            }
            if ($Decision -eq "DENY") {
                $result.reason = $reason
                # 载荷损坏时仍给 Cursor 明确的拒绝字段；不能依赖外层 Shell 保留退出码。
                $result.permission = 'deny'
                $result.agent_message = $reason
            }
            return ConvertTo-Json -Compress -InputObject $result
        }
    }
}

function Get-AiSopDispatcherDenyExitCode {
    param([string]$Agent)

    # Claude Code's approved protocol requires a non-zero deny exit. Cursor,
    # Copilot and Antigravity consume their native JSON denial on exit zero.
    if ($Agent -in @("COPILOT", "CURSOR", "ANTIGRAVITY", 'CODEX', 'PI')) {
        return 0
    }
    return 2
}

function Get-AiSopDispatcherInferredAgent {
    param([string]$RawPayload)

    try {
        $payload = ConvertFrom-AiSopJson -Json $RawPayload
    } catch {
        return "UNKNOWN"
    }
    if ($payload -isnot [System.Collections.IDictionary]) {
        return "UNKNOWN"
    }

    $candidates = [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::Ordinal
    )
    if (
        $payload.Contains("conversation_id") -or
        $payload.Contains("generation_id") -or
        $payload.Contains("is_background_agent") -or
        $payload.Contains("duration_ms")
    ) {
        [void]$candidates.Add("CURSOR")
    }
    if (
        $payload.Contains("toolCall") -or
        $payload.Contains("conversationId") -or
        $payload.Contains("workspacePaths") -or
        $payload.Contains("fullyIdle")
    ) {
        [void]$candidates.Add("ANTIGRAVITY")
    }
    if (
        $payload.Contains("sessionId") -or
        $payload.Contains("toolName") -or
        $payload.Contains("toolArgs") -or
        $payload.Contains("timestamp")
    ) {
        [void]$candidates.Add("COPILOT")
    }
    if (-not $candidates.Contains('CURSOR') -and (
        $payload.Contains("tool_use_id") -or
        $payload.Contains("permission_mode") -or
        $payload.Contains("prompt_id") -or
        (
            $payload.Contains("hook_event_name") -and
            -not $payload.Contains("timestamp")
        )
    )) {
        [void]$candidates.Add("CLAUDE_CODE")
    }
    if ($candidates.Count -eq 1) {
        return @($candidates)[0]
    }
    return "UNKNOWN"
}

function Get-AiSopDispatcherSessionKey {
    param([object]$HookEvent)

    return Get-AiSopWorkflowSessionKey `
        -Agent ([string]$HookEvent.agent) `
        -NativeSessionId ([string]$HookEvent.nativeSessionId) `
        -WorkspacePath ([string]$HookEvent.workspacePath)
}

function Get-AiSopDispatcherSession {
    param(
        [object]$HookEvent,
        [DateTimeOffset]$AcceptedAt,
        [Nullable[DateTimeOffset]]$DeadlineUtc
    )

    $sessionKey = Get-AiSopDispatcherSessionKey -HookEvent $HookEvent
    try {
        return Get-AiSopWorkflowSession `
            -SessionKey $sessionKey `
            -AcceptedAt $AcceptedAt `
            -DeadlineUtc $DeadlineUtc `
            -WorkspacePath ([string]$HookEvent.workspacePath)
    } catch {
        if ($_.Exception.Message -eq "SESSION_NOT_FOUND") {
            return $null
        }
        throw
    }
}

function Get-AiSopDispatcherDedupRecordState {
    param(
        [object]$HookEvent,
        [DateTimeOffset]$AcceptedAt,
        [Nullable[DateTimeOffset]]$DeadlineUtc
    )

    $lock = $null
    try {
        $sessionDirectory = Join-Path (
            Get-AiSopHookDedupRegistryRoot -WorkspacePath ([string]$HookEvent.workspacePath)
        ) (Get-AiSopHookSessionKey -HookEvent $HookEvent)
        $recordPath = Join-Path (
            $sessionDirectory
        ) "$($HookEvent.dedupKey).json"
        if (-not [System.IO.File]::Exists($recordPath)) {
            return "ABSENT"
        }
        $lock = Enter-AiSopHookDedupLock `
            -LockPath "$recordPath.lock" `
            -DeadlineUtc $DeadlineUtc
        if (-not [System.IO.File]::Exists($recordPath)) {
            return "ABSENT"
        }
        $sessionKey = Get-AiSopHookSessionKey -HookEvent $HookEvent
        $record = ConvertFrom-AiSopHookDedupRecord `
            -RecordPath $recordPath `
            -HookEvent $HookEvent `
            -SessionKey $sessionKey
        try {
            $expiresAt = [DateTimeOffset]::Parse(
                [string]$record.expiresAt,
                [System.Globalization.CultureInfo]::InvariantCulture
            )
        } catch {
            throw "REGISTRY_CORRUPT"
        }
        if ($AcceptedAt -ge $expiresAt) {
            return "EXPIRED"
        }
        return [string]$record.state
    } catch {
        if ($_.Exception.Message -in @(
            "REGISTRY_CORRUPT",
            "REGISTRY_IO_ERROR",
            "REGISTRY_LOCK_TIMEOUT",
            "REGISTRY_DEADLINE_EXCEEDED"
        )) {
            throw
        }
        throw "REGISTRY_IO_ERROR"
    } finally {
        if ($null -ne $lock) {
            $lock.Dispose()
        }
    }
}

function Get-AiSopDispatcherToolContext {
    param(
        [string]$RawPayload,
        [object]$HookEvent
    )

    $payload = ConvertFrom-AiSopJson -Json $RawPayload
    $toolPayload = Get-AiSopToolPayload `
        -Payload $payload `
        -NativeShape ([string]$HookEvent.nativeShape)
    return [pscustomobject]@{
        Name = [string]$toolPayload.ToolName
        Arguments = $toolPayload.Arguments
    }
}

function Get-AiSopDispatcherShellCommandText {
    param($Arguments)

    if ($null -eq $Arguments) {
        return $null
    }
    $keys = @("command", "CommandLine", "commandLine", "cmd")
    foreach ($key in $keys) {
        $value = $null
        if ($Arguments -is [System.Collections.IDictionary]) {
            $match = @(
                $Arguments.Keys | Where-Object { [string]$_ -ieq $key }
            ) | Select-Object -First 1
            if ($null -ne $match) {
                $value = $Arguments[$match]
            }
        } else {
            $prop = $Arguments.PSObject.Properties | Where-Object {
                $_.Name -ieq $key
            } | Select-Object -First 1
            if ($null -ne $prop) {
                $value = $prop.Value
            }
        }
        if ($value -is [string] -and -not [string]::IsNullOrWhiteSpace([string]$value)) {
            return [string]$value
        }
    }
    return $null
}

function Test-AiSopDispatcherShellTool {
    param([string]$ToolName)

    return $ToolName -cin @(
        "Bash",
        "Shell",
        "PowerShell",
        "bash",
        "powershell",
        "run_command"
    )
}

function New-AiSopDispatcherPlan {
    param(
        [ValidateSet("ALLOW", "DENY")]
        [string]$Decision,
        [string]$ReasonCode,
        [string]$SideEffectKind = "NONE",
        [AllowNull()]
        [object]$Session,
        [AllowNull()]
        [object]$GrantPlan,
        [string]$CommandText = "",
        [Nullable[bool]]$FullyIdle,
        [string]$AuthorizationSnapshotSha256 = "",
        [bool]$RecheckExactOwner = $false
    )

    return [pscustomobject][ordered]@{
        Decision = $Decision
        ReasonCode = $ReasonCode
        SideEffectKind = $SideEffectKind
        Session = $Session
        GrantPlan = $GrantPlan
        CommandText = $CommandText
        FullyIdle = $FullyIdle
        AuthorizationSnapshotSha256 = $AuthorizationSnapshotSha256
        RecheckExactOwner = $RecheckExactOwner
    }
}

function Test-AiSopReadOnlySubagentCall {
    param(
        [string]$ToolName,
        $Arguments
    )

    if ($ToolName -cnotin @('invoke_subagent', 'InvokeSubagent')) {
        return $false
    }
    if ($null -eq $Arguments -or $Arguments -isnot [System.Collections.IDictionary]) {
        return $false
    }
    function Test-ResearchEntry([object]$Entry) {
        if ($null -eq $Entry -or $Entry -isnot [System.Collections.IDictionary]) {
            return $false
        }
        foreach ($key in $Entry.Keys) {
            if ([string]$key -cnotin @('TypeName', 'Role', 'Prompt', 'Model', 'Workspace')) {
                return $false
            }
        }
        if (-not $Entry.Contains('TypeName') -or $Entry['TypeName'] -isnot [string] -or $Entry['TypeName'] -cne 'research') {
            return $false
        }
        foreach ($req in @('Role', 'Prompt')) {
            if (-not $Entry.Contains($req) -or $Entry[$req] -isnot [string] -or [string]::IsNullOrWhiteSpace($Entry[$req])) {
                return $false
            }
        }
        if ($Entry.Contains('Model') -and ($Entry['Model'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Entry['Model']))) {
            return $false
        }
        if ($Entry.Contains('Workspace') -and ($Entry['Workspace'] -isnot [string] -or $Entry['Workspace'] -cne 'inherit')) {
            return $false
        }
        return $true
    }
    if ($Arguments.Contains('Subagents')) {
        if ($Arguments.Count -ne 1) { return $false }
        $list = $Arguments['Subagents']
        if ($null -eq $list -or $list -is [string] -or $list -isnot [System.Collections.IEnumerable]) {
            return $false
        }
        $count = 0
        foreach ($item in $list) {
            if (-not (Test-ResearchEntry $item)) { return $false }
            $count++
        }
        return ($count -gt 0)
    }
    return (Test-ResearchEntry $Arguments)
}

function Get-AiSopDispatcherToolPlan {
    param(
        [string]$RawPayload,
        [object]$HookEvent,
        [DateTimeOffset]$AcceptedAt,
        [Nullable[DateTimeOffset]]$DeadlineUtc
    )

    # 任务登记和恢复入口必须先于会话/任务检查，防止要求先有任务才能 Start。
    # 仅放行限定的本地治理命令；业务执行及任意脚本仍走正常写前授权。
    if ([string]$HookEvent.toolClass -ceq 'OWNER_REQUIRED') {
        $entryTool = Get-AiSopDispatcherToolContext -RawPayload $RawPayload -HookEvent $HookEvent
        if (Test-AiSopDispatcherShellTool -ToolName $entryTool.Name) {
            $entryCommand = Get-AiSopDispatcherShellCommandText -Arguments $entryTool.Arguments
            $entry = Get-AiSopTaskEntryCommand -CommandText $entryCommand -WorkspacePath ([string]$HookEvent.workspacePath) `
                -Cwd ([string]$HookEvent.cwd) -Agent ([string]$HookEvent.agent) -NativeSessionId ([string]$HookEvent.nativeSessionId) -ToolArguments $entryTool.Arguments
            if ($null -ne $entry) {
                return New-AiSopDispatcherPlan -Decision ALLOW -ReasonCode $entry.reasonCode -SideEffectKind NONE
            }
            if (($HookEvent.agent -ceq 'CODEX' -or ($HookEvent.agent -ceq 'ANTIGRAVITY' -and $entryTool.Name -ceq 'run_command')) -and
                $null -ne (Get-AiSopReadOnlyShellInput -CommandText $entryCommand -Agent $HookEvent.agent `
                -WorkspacePath $HookEvent.workspacePath -Cwd $HookEvent.cwd -ToolArguments $entryTool.Arguments `
                -TrustedReadRoots @(Get-AiSopTrustedSiblingWorkspaces -WorkspaceRoot $HookEvent.workspacePath | ForEach-Object { $_.Physical }))) {
                return New-AiSopDispatcherPlan -Decision ALLOW -ReasonCode READ_ONLY_SHELL_COMMAND -SideEffectKind NONE
            }
        }
        if ($HookEvent.agent -ceq 'ANTIGRAVITY' -and (Test-AiSopReadOnlySubagentCall -ToolName $entryTool.Name -Arguments $entryTool.Arguments)) {
            return New-AiSopDispatcherPlan -Decision ALLOW -ReasonCode READ_ONLY_SUBAGENT -SideEffectKind NONE
        }
    }

    $session = Get-AiSopDispatcherSession `
        -HookEvent $HookEvent `
        -AcceptedAt $AcceptedAt `
        -DeadlineUtc $DeadlineUtc
    if ($null -eq $session) {
        if ([string]$HookEvent.agent -ceq "CURSOR") {
            return New-AiSopDispatcherPlan `
                -Decision DENY `
                -ReasonCode CURSOR_LIFECYCLE_PENDING `
                -SideEffectKind REGISTER_PENDING
        }
        $targetDecision = Get-AiSopGuardTargetDecision -HookEvent $HookEvent
        if ($targetDecision.RequiresExactOwner) {
            return New-AiSopDispatcherPlan `
                -Decision DENY `
                -ReasonCode SESSION_NOT_FOUND `
                -SideEffectKind REGISTER_CONFIRMED
        }
        return New-AiSopDispatcherPlan `
            -Decision $targetDecision.Decision `
            -ReasonCode $targetDecision.ReasonCode `
            -SideEffectKind REGISTER_CONFIRMED
    }

    if ([string]$session.EffectiveStatus -cne "ACTIVE") {
        $reason = if (
            [string]$HookEvent.agent -ceq "CURSOR" -and
            [string]$session.EffectiveStatus -ceq "PENDING"
        ) {
            "SESSION_IDENTITY_MISMATCH"
        } else {
            "SESSION_INACTIVE"
        }
        return New-AiSopDispatcherPlan `
            -Decision DENY `
            -ReasonCode $reason `
            -Session $session
    }

    if ([string]$HookEvent.toolClass -ceq "OWNER_REQUIRED") {
        $tool = Get-AiSopDispatcherToolContext `
            -RawPayload $RawPayload `
            -HookEvent $HookEvent
        $cmdText = Get-AiSopDispatcherShellCommandText -Arguments $tool.Arguments
        if (
            (Test-AiSopDispatcherShellTool -ToolName $tool.Name) -and
            -not [string]::IsNullOrWhiteSpace($cmdText)
        ) {
            try {
                $grantPlan = Get-AiSopWorkflowCommandGrantPlan `
                    -CommandText $cmdText `
                    -SessionKey ([string]$session.Record.sessionKey) `
                    -SessionEpochId ([string]$session.Record.sessionEpochId) `
                    -DedupKey ([string]$HookEvent.dedupKey) `
                    -AcceptedAt $AcceptedAt `
                    -DeadlineUtc $DeadlineUtc `
                    -WorkspacePath ([string]$HookEvent.workspacePath)
                return New-AiSopDispatcherPlan `
                    -Decision ALLOW `
                    -ReasonCode COMMAND_GRANT_ISSUED `
                    -SideEffectKind ISSUE_GRANT `
                    -Session $session `
                    -GrantPlan $grantPlan `
                    -CommandText $cmdText
            } catch {
                # A non-canonical command remains OWNER_REQUIRED. It can still
                # run under an independently exact Owner 1.1 authorization.
            }
        }
    }

    $guardDecision = Get-AiSopGuardDecision `
        -HookEvent $HookEvent `
        -AcceptedAt $AcceptedAt `
        -DeadlineUtc $DeadlineUtc
    $sideEffect = if ($guardDecision.Decision -eq "ALLOW") {
        "TOUCH"
    } else {
        "NONE"
    }
    return New-AiSopDispatcherPlan `
        -Decision $guardDecision.Decision `
        -ReasonCode $guardDecision.ReasonCode `
        -SideEffectKind $sideEffect `
        -Session $session `
        -AuthorizationSnapshotSha256 (
            [string]$guardDecision.AuthorizationSnapshotSha256
        ) `
        -RecheckExactOwner $guardDecision.RequiresExactOwner
}

function Get-AiSopDispatcherLifecyclePlan {
    param(
        [string]$RawPayload,
        [object]$HookEvent,
        [DateTimeOffset]$AcceptedAt,
        [Nullable[DateTimeOffset]]$DeadlineUtc
    )

    switch ([string]$HookEvent.event) {
        "SESSION_START" {
            return New-AiSopDispatcherPlan `
                -Decision ALLOW `
                -ReasonCode LIFECYCLE_ACCEPTED `
                -SideEffectKind REGISTER_CONFIRMED
        }
        "PRE_INVOCATION" {
            $session = Get-AiSopDispatcherSession `
                -HookEvent $HookEvent `
                -AcceptedAt $AcceptedAt `
                -DeadlineUtc $DeadlineUtc
            if ($null -eq $session) {
                return New-AiSopDispatcherPlan `
                    -Decision ALLOW `
                    -ReasonCode LIFECYCLE_ACCEPTED `
                    -SideEffectKind REGISTER_CONFIRMED
            }
            if ([string]$session.EffectiveStatus -notin @("ACTIVE", "IDLE")) {
                if ([string]$session.EffectiveStatus -ceq "EXPIRED" -and
                    [string]::IsNullOrEmpty([string]$session.Record.boundFeature)) {
                    return New-AiSopDispatcherPlan `
                        -Decision ALLOW `
                        -ReasonCode LIFECYCLE_ACCEPTED `
                        -SideEffectKind REGISTER_CONFIRMED
                }
                return New-AiSopDispatcherPlan `
                    -Decision DENY `
                    -ReasonCode SESSION_INACTIVE `
                    -Session $session
            }
            return New-AiSopDispatcherPlan `
                -Decision ALLOW `
                -ReasonCode LIFECYCLE_ACCEPTED `
                -SideEffectKind RECOVER_IDLE `
                -Session $session
        }
        "SESSION_END" {
            $session = Get-AiSopDispatcherSession `
                -HookEvent $HookEvent `
                -AcceptedAt $AcceptedAt `
                -DeadlineUtc $DeadlineUtc
            if ($null -eq $session) {
                return New-AiSopDispatcherPlan `
                    -Decision DENY `
                    -ReasonCode SESSION_NOT_FOUND
            }
            return New-AiSopDispatcherPlan `
                -Decision ALLOW `
                -ReasonCode LIFECYCLE_ACCEPTED `
                -SideEffectKind END_SESSION `
                -Session $session
        }
        "STOP" {
            $payload = ConvertFrom-AiSopJson -Json $RawPayload
            if (
                -not $payload.Contains("fullyIdle") -or
                $payload.fullyIdle -isnot [bool]
            ) {
                return New-AiSopDispatcherPlan `
                    -Decision DENY `
                    -ReasonCode PAYLOAD_SHAPE_INVALID
            }
            $session = Get-AiSopDispatcherSession `
                -HookEvent $HookEvent `
                -AcceptedAt $AcceptedAt `
                -DeadlineUtc $DeadlineUtc
            if (
                $null -eq $session -or
                [string]$session.EffectiveStatus -notin @("ACTIVE", "IDLE")
            ) {
                return New-AiSopDispatcherPlan `
                    -Decision DENY `
                    -ReasonCode SESSION_INACTIVE `
                    -Session $session
            }
            return New-AiSopDispatcherPlan `
                -Decision ALLOW `
                -ReasonCode LIFECYCLE_ACCEPTED `
                -SideEffectKind SET_IDLE `
                -Session $session `
                -FullyIdle ([bool]$payload.fullyIdle)
        }
    }
    return New-AiSopDispatcherPlan `
        -Decision DENY `
        -ReasonCode EVENT_HINT_MISMATCH
}

function Get-AiSopDispatcherPlan {
    param(
        [string]$RawPayload,
        [object]$HookEvent,
        [DateTimeOffset]$AcceptedAt,
        [Nullable[DateTimeOffset]]$DeadlineUtc
    )

    if ([string]$HookEvent.event -ceq "PRE_TOOL_USE") {
        return Get-AiSopDispatcherToolPlan `
            -RawPayload $RawPayload `
            -HookEvent $HookEvent `
            -AcceptedAt $AcceptedAt `
            -DeadlineUtc $DeadlineUtc
    }
    return Get-AiSopDispatcherLifecyclePlan `
        -RawPayload $RawPayload `
        -HookEvent $HookEvent `
        -AcceptedAt $AcceptedAt `
        -DeadlineUtc $DeadlineUtc
}

function Get-AiSopDispatcherSessionSideEffectProof {
    param(
        [object]$HookEvent,
        [object]$Plan,
        [DateTimeOffset]$AcceptedAt,
        [Nullable[DateTimeOffset]]$DeadlineUtc
    )

    if ($Plan.SideEffectKind -eq "ISSUE_GRANT") {
        return Get-AiSopWorkflowCommandGrantProofState `
            -TransactionId (
                "hook-grant-" + [string]$HookEvent.dedupKey
            ) `
            -GrantId ([string]$Plan.GrantPlan.GrantId) `
            -DeadlineUtc $DeadlineUtc `
            -RemainingMilliseconds (
                Get-AiSopWorkflowRemainingMilliseconds $DeadlineUtc
            ) `
            -WorkspacePath ([string]$HookEvent.workspacePath)
    }
    try {
        $session = Get-AiSopDispatcherSession `
            -HookEvent $HookEvent `
            -AcceptedAt $AcceptedAt `
            -DeadlineUtc $DeadlineUtc
        if ($null -eq $session) {
            return "NOT_APPLIED"
        }
        $record = $session.Record
        $eventTime = $AcceptedAt.ToUniversalTime()
        $lastSeen = [DateTimeOffset]::Parse([string]$record.lastSeenAt)
        $stateChanged = [DateTimeOffset]::Parse([string]$record.stateChangedAt)
        switch ([string]$Plan.SideEffectKind) {
            { $_ -in @("REGISTER_PENDING", "REGISTER_CONFIRMED") } {
                $requiredProof = if ($_ -eq "REGISTER_PENDING") {
                    "PENDING"
                } else {
                    "CONFIRMED"
                }
                if (
                    [string]$record.lifecycleProof -eq $requiredProof -or
                    (
                        $requiredProof -eq "PENDING" -and
                        [string]$record.lifecycleProof -eq "CONFIRMED"
                    )
                ) {
                    return "APPLIED"
                }
                return "NOT_APPLIED"
            }
            { $_ -in @("TOUCH", "RECOVER_IDLE") } {
                if ($lastSeen -ge $eventTime -or $stateChanged -gt $eventTime) {
                    return "APPLIED"
                }
                return "NOT_APPLIED"
            }
            "END_SESSION" {
                if (
                    [string]$record.status -eq "ENDED" -and
                    $stateChanged -ge $eventTime
                ) {
                    return "APPLIED"
                }
                if ($stateChanged -gt $eventTime) {
                    return "APPLIED"
                }
                return "NOT_APPLIED"
            }
            "SET_IDLE" {
                if ($stateChanged -gt $eventTime) {
                    return "APPLIED"
                }
                $target = if ([bool]$Plan.FullyIdle) { "IDLE" } else { "ACTIVE" }
                if (
                    [string]$record.status -eq $target -and
                    $stateChanged -ge $eventTime
                ) {
                    return "APPLIED"
                }
                return "NOT_APPLIED"
            }
            default {
                return "APPLIED"
            }
        }
    } catch {
        return "INDETERMINATE"
    }
}

function Invoke-AiSopDispatcherSideEffect {
    param(
        [object]$HookEvent,
        [object]$Plan,
        [DateTimeOffset]$AcceptedAt,
        [Nullable[DateTimeOffset]]$DeadlineUtc
    )

    switch ([string]$Plan.SideEffectKind) {
        "NONE" {
            return
        }
        "REGISTER_PENDING" {
            Invoke-AiSopWorkflowSession `
                -Operation Register `
                -Agent ([string]$HookEvent.agent) `
                -NativeSessionId ([string]$HookEvent.nativeSessionId) `
                -WorkspacePath ([string]$HookEvent.workspacePath) `
                -LifecycleProof PENDING `
                -AcceptedAt $AcceptedAt `
                -DeadlineUtc $DeadlineUtc |
                Out-Null
        }
        "REGISTER_CONFIRMED" {
            Invoke-AiSopWorkflowSession `
                -Operation Register `
                -Agent ([string]$HookEvent.agent) `
                -NativeSessionId ([string]$HookEvent.nativeSessionId) `
                -WorkspacePath ([string]$HookEvent.workspacePath) `
                -LifecycleProof CONFIRMED `
                -AcceptedAt $AcceptedAt `
                -DeadlineUtc $DeadlineUtc |
                Out-Null
        }
        "RECOVER_IDLE" {
            Invoke-AiSopWorkflowSession `
                -Operation Touch `
                -Agent ([string]$HookEvent.agent) `
                -NativeSessionId ([string]$HookEvent.nativeSessionId) `
                -WorkspacePath ([string]$HookEvent.workspacePath) `
                -AcceptedAt $AcceptedAt `
                -AllowIdleRecovery `
                -DeadlineUtc $DeadlineUtc |
                Out-Null
        }
        "END_SESSION" {
            Invoke-AiSopWorkflowSession `
                -Operation End `
                -Agent ([string]$HookEvent.agent) `
                -NativeSessionId ([string]$HookEvent.nativeSessionId) `
                -WorkspacePath ([string]$HookEvent.workspacePath) `
                -AcceptedAt $AcceptedAt `
                -DeadlineUtc $DeadlineUtc |
                Out-Null
        }
        "SET_IDLE" {
            Invoke-AiSopWorkflowSession `
                -Operation Idle `
                -Agent ([string]$HookEvent.agent) `
                -NativeSessionId ([string]$HookEvent.nativeSessionId) `
                -WorkspacePath ([string]$HookEvent.workspacePath) `
                -AcceptedAt $AcceptedAt `
                -FullyIdle ([bool]$Plan.FullyIdle) `
                -DeadlineUtc $DeadlineUtc |
                Out-Null
        }
        "TOUCH" {
            if ($Plan.RecheckExactOwner) {
                $recheck = Get-AiSopGuardDecision `
                    -HookEvent $HookEvent `
                    -AcceptedAt $AcceptedAt `
                    -DeadlineUtc $DeadlineUtc
                if ($recheck.Decision -ne "ALLOW") {
                    throw [string]$recheck.ReasonCode
                }
            }
            Invoke-AiSopWorkflowSession `
                -Operation Touch `
                -Agent ([string]$HookEvent.agent) `
                -NativeSessionId ([string]$HookEvent.nativeSessionId) `
                -WorkspacePath ([string]$HookEvent.workspacePath) `
                -AcceptedAt $AcceptedAt `
                -DeadlineUtc $DeadlineUtc |
                Out-Null
        }
        "ISSUE_GRANT" {
            $transactionId = "hook-grant-" + [string]$HookEvent.dedupKey
            $grant = Invoke-AiSopWorkflowCommandGrant `
                -Operation Issue `
                -CommandText ([string]$Plan.CommandText) `
                -SessionKey ([string]$Plan.Session.Record.sessionKey) `
                -SessionEpochId (
                    [string]$Plan.Session.Record.sessionEpochId
                ) `
                -DedupKey ([string]$HookEvent.dedupKey) `
                -AcceptedAt $AcceptedAt `
                -TransactionId $transactionId `
                -DeadlineUtc $DeadlineUtc `
                -WorkspacePath ([string]$HookEvent.workspacePath)
            if (
                [string]$grant.Record.grantId -cne
                    [string]$Plan.GrantPlan.GrantId
            ) {
                throw "COMMAND_GRANT_IDENTITY_MISMATCH"
            }
            Invoke-AiSopWorkflowSession `
                -Operation Touch `
                -Agent ([string]$HookEvent.agent) `
                -NativeSessionId ([string]$HookEvent.nativeSessionId) `
                -WorkspacePath ([string]$HookEvent.workspacePath) `
                -AcceptedAt $AcceptedAt `
                -DeadlineUtc $DeadlineUtc |
                Out-Null
        }
    }
}

function ConvertFrom-AiSopDispatcherDedupResult {
    param(
        [string]$RawPayload,
        [object]$HookEvent,
        [object]$DedupResult,
        [int64]$DurationMs,
        [DateTimeOffset]$AcceptedAt,
        [Nullable[DateTimeOffset]]$DeadlineUtc
    )

    $decision = [string]$DedupResult.Record.decision
    $reason = [string]$DedupResult.Record.reasonCode
    # 去重记录只证明上次已处理；写入许可必须依据当前任务和档位重新检查。
    # 已登记或恢复任务后，旧拒绝结果同样不能把合法重试永久锁住。
    # 启动/恢复专用命令的授权有独立校验，不在这里阻断无任务的登记入口。
    if ($DedupResult.IsDuplicate -and $DedupResult.Record.state -ceq 'APPLIED' -and
        $HookEvent.event -ceq 'PRE_TOOL_USE' -and $reason -cnotin @('COMMAND_GRANT_ISSUED', 'TASK_BOOTSTRAP_COMMAND', 'SOP_DIAGNOSTIC_COMMAND', 'READ_ONLY_SHELL_COMMAND', 'READ_ONLY_SUBAGENT') -and
        $HookEvent.toolClass -in @('FILE_EDIT', 'OWNER_REQUIRED')) {
        $current = Get-AiSopGuardDecision -HookEvent $HookEvent -AcceptedAt $AcceptedAt -DeadlineUtc $DeadlineUtc
        $decision = [string]$current.Decision
        $reason = [string]$current.ReasonCode
    }
    if ($reason -in @('GUARD_DISABLED', 'GUARD_DISABLED_FOR_FEATURE')) {
        [Console]::Error.WriteLine("[WARN] ${reason}: 人工维护已停用写前防护，本次放行不代表按 T1/T2/T3/T4 正常执行。")
    }
    $grantId = [string]$DedupResult.Record.bootstrapGrantId
    $agent = [string]$HookEvent.agent
    if ($reason -ceq 'READ_ONLY_SUBAGENT') {
        $tool = Get-AiSopDispatcherToolContext -RawPayload $RawPayload -HookEvent $HookEvent
        if ($agent -cne 'ANTIGRAVITY' -or -not (Test-AiSopReadOnlySubagentCall -ToolName $tool.Name -Arguments $tool.Arguments)) {
            throw 'READ_ONLY_SUBAGENT_CHANGED'
        }
    }
    if ($reason -ceq 'SOP_DIAGNOSTIC_COMMAND') {
        # 每次响应都重验入口和路径，去重记录不能永久授权被替换的入口。
        $tool=Get-AiSopDispatcherToolContext -RawPayload $RawPayload -HookEvent $HookEvent
        $diagnostic=Get-AiSopTaskEntryCommand -CommandText (Get-AiSopDispatcherShellCommandText $tool.Arguments) `
            -WorkspacePath $HookEvent.workspacePath -Cwd $HookEvent.cwd -Agent $agent `
            -NativeSessionId $HookEvent.nativeSessionId -ToolArguments $tool.Arguments
        if ($null -eq $diagnostic -or $diagnostic.reasonCode -cne 'SOP_DIAGNOSTIC_COMMAND') { throw 'READ_ONLY_COMMAND_CHANGED' }
    }
    $bootstrap=$null
    if ($reason -ceq 'TASK_BOOTSTRAP_COMMAND' -and $agent -ceq 'ANTIGRAVITY') {
        $tool=Get-AiSopDispatcherToolContext -RawPayload $RawPayload -HookEvent $HookEvent
        if (Test-AiSopDispatcherShellTool -ToolName $tool.Name) {
            $bootstrap=Get-AiSopTaskEntryCommand -CommandText (Get-AiSopDispatcherShellCommandText $tool.Arguments) `
                -WorkspacePath $HookEvent.workspacePath -Cwd $HookEvent.cwd -Agent $agent `
                -NativeSessionId $HookEvent.nativeSessionId -ToolArguments $tool.Arguments
            if ($null -eq $bootstrap -or $bootstrap.reasonCode -cne 'TASK_BOOTSTRAP_COMMAND') { throw 'TASK_BOOTSTRAP_COMMAND_CHANGED' }
        }
    }
    $envelope = ConvertTo-AiSopDispatcherEnvelope `
        -Agent $agent `
        -EventHint ([string]$HookEvent.event) `
        -Decision $decision `
        -ReasonCode $reason
    if ($reason -ceq 'SOP_DIAGNOSTIC_COMMAND' -and $agent -ceq 'ANTIGRAVITY') {
        $native=ConvertFrom-AiSopJson $envelope
        $native.overwrite=$diagnostic.updatedInput
        $envelope=$native | ConvertTo-Json -Compress -Depth 30
    }
    if ($reason -ceq 'TASK_BOOTSTRAP_COMMAND' -and $agent -ceq 'ANTIGRAVITY' -and $null -ne $bootstrap -and $null -ne $bootstrap.updatedInput) {
        $native=ConvertFrom-AiSopJson $envelope
        $native.overwrite=$bootstrap.updatedInput
        $envelope=$native | ConvertTo-Json -Compress -Depth 30
    }
    if ($reason -ceq 'READ_ONLY_SHELL_COMMAND') {
        # 去重重放也重新检查路径及参数，并始终携带安全化后的命令，不能重放裸 ALLOW。
        $tool=Get-AiSopDispatcherToolContext -RawPayload $RawPayload -HookEvent $HookEvent
        $updated=if ($agent -ceq 'CODEX' -or ($agent -ceq 'ANTIGRAVITY' -and $tool.Name -ceq 'run_command')) { Get-AiSopReadOnlyShellInput -Agent $agent `
            -CommandText (Get-AiSopDispatcherShellCommandText $tool.Arguments) `
            -WorkspacePath $HookEvent.workspacePath -Cwd $HookEvent.cwd -ToolArguments $tool.Arguments `
            -TrustedReadRoots @(Get-AiSopTrustedSiblingWorkspaces -WorkspaceRoot $HookEvent.workspacePath | ForEach-Object { $_.Physical }) }
        if ($null -eq $updated) { throw 'READ_ONLY_COMMAND_CHANGED' }
        $native=ConvertFrom-AiSopJson $envelope
        if ($agent -ceq 'ANTIGRAVITY') { $native.overwrite=$updated }
        else { $native.hookSpecificOutput.updatedInput=$updated }
        $envelope=$native | ConvertTo-Json -Compress -Depth 30
    }
    $exitCode = if ($decision -eq "ALLOW") {
        0
    } else {
        Get-AiSopDispatcherDenyExitCode -Agent $agent
    }
    return New-AiSopDispatcherResult `
        -Agent $agent `
        -Decision $decision `
        -ReasonCode $reason `
        -GrantId $grantId `
        -SessionKey (Get-AiSopDispatcherSessionKey -HookEvent $HookEvent) `
        -DedupKey ([string]$HookEvent.dedupKey) `
        -IsDuplicate $DedupResult.IsDuplicate `
        -SideEffectAppliedNow $DedupResult.SideEffectAppliedNow `
        -Envelope $envelope `
        -ExitCode $exitCode `
        -DurationMs $DurationMs
}

function Test-AiSopAllTargetsInTrustedWriteSiblings {
    param(
        [string[]]$TargetPaths,
        [string]$WorkspacePath
    )

    if ($null -eq $TargetPaths -or $TargetPaths.Count -eq 0 -or [string]::IsNullOrWhiteSpace($WorkspacePath)) {
        return $false
    }
    $workspace = Resolve-PhysicalPathIdentity -Path $WorkspacePath
    $writeRoots = @(
        Get-AiSopTrustedSiblingWorkspaces -WorkspaceRoot $workspace |
            Where-Object { $_.Access -ceq "read_write" } |
            ForEach-Object { $_.Physical }
    )
    if ($writeRoots.Count -eq 0) {
        return $false
    }
    foreach ($target in $TargetPaths) {
        if ([string]::IsNullOrWhiteSpace($target)) { return $false }
        try {
            $lexical = [System.IO.Path]::GetFullPath($target)
            $physical = Resolve-PhysicalPathIdentity -Path $lexical
        } catch {
            return $false
        }
        if (
            (Test-AiSopPathWithinRoot $lexical $workspace) -or
            (Test-AiSopPathWithinRoot $physical $workspace) -or
            (Test-AiSopGuardGovernanceSwitchPath -Path $lexical -WorkspaceRoot $workspace) -or
            (Test-AiSopGuardGovernanceSwitchPath -Path $physical -WorkspaceRoot $workspace)
        ) {
            return $false
        }
        $matched = $false
        foreach ($sibRoot in $writeRoots) {
            if (
                (Test-AiSopPathWithinRoot $lexical $sibRoot) -and
                (Test-AiSopPathWithinRoot $physical $sibRoot)
            ) {
                $matched = $true
                break
            }
        }
        if (-not $matched) {
            return $false
        }
    }
    return $true
}

function Invoke-AiSopHookDispatcher {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$RawPayload,

        [Parameter(Mandatory)]
        [ValidateSet(
            "SESSION_START",
            "PRE_INVOCATION",
            "PRE_TOOL_USE",
            "SESSION_END",
            "STOP"
        )]
        [string]$EventHint,

        [Parameter(Mandatory)]
        [string]$TrustedWorkspaceRoot,

        [DateTimeOffset]$AcceptedAt = [DateTimeOffset]::UtcNow,
        [ValidateSet('', 'CODEX', 'PI', 'CURSOR', 'ANTIGRAVITY', 'COPILOT')][string]$AgentHint = ''
    )

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    # 已知入口身份时不重复解析仅用于猜测身份的载荷；后续完整载荷校验及身份一致性检查保持。
    $agent = if ($AgentHint) { $AgentHint } else { Get-AiSopDispatcherInferredAgent -RawPayload $RawPayload }
    try {
        $originalRawPayload=$RawPayload
        # 客户端身份来自安装的入口参数，不能由工具载荷声明或覆盖。
        if ($AgentHint -in @('CODEX','PI')) { $RawPayload = ConvertFrom-AiSopHarnessPayload $RawPayload $AgentHint $EventHint }
        # Total workflow budget for this hook pass. 750ms was too tight for a
        # cold session Register (measured ~915ms including transaction
        # recovery), so default to 5s; overridable for locked-down or very
        # slow environments via AI_SOP_WORKFLOW_HOOK_DEADLINE_MS (fallback: SERVER_NEW_WORKFLOW_HOOK_DEADLINE_MS).
        $dispatcherDeadlineMs = 10000
        $dispatcherDeadlineEnv = if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_WORKFLOW_HOOK_DEADLINE_MS)) { [string]$env:AI_SOP_WORKFLOW_HOOK_DEADLINE_MS } else { [string]$env:SERVER_NEW_WORKFLOW_HOOK_DEADLINE_MS }
        if (
            -not [string]::IsNullOrWhiteSpace($dispatcherDeadlineEnv) -and
            [int]::TryParse($dispatcherDeadlineEnv, [ref]$dispatcherDeadlineEnv)
        ) {
            $dispatcherDeadlineMs = [int]$dispatcherDeadlineEnv
        }
        $deadlineUtc = [DateTimeOffset]::UtcNow.AddMilliseconds($dispatcherDeadlineMs)

        # 先解析工具分类；人工维护开关随后跳过归属/日志检查。
        # 解析失败时仍保留人工修复入口，但不能将此放行称为正常 T1。
        $hookEvent = ConvertTo-AiSopHookEvent `
            -RawPayload $RawPayload `
            -EventHint $EventHint `
            -TrustedWorkspaceRoot $TrustedWorkspaceRoot `
            -AcceptedAt $AcceptedAt `
            -AgentOverride $(if ($AgentHint -in @('CODEX','PI')) { $AgentHint } else { '' }) `
            -DeadlineUtc $deadlineUtc
        $agent = [string]$hookEvent.agent
        if ($AgentHint -and $agent -cne $AgentHint) { $agent=$AgentHint; throw 'PAYLOAD_AGENT_MISMATCH' }
        if ($AgentHint) { $hookEvent.rawPayloadSha256=Get-AiSopSha256Hex $originalRawPayload }

        # 完整校验的读取和原生结果传输免会话，不扩展 ANY_OBJECT 工具权限。
        $statelessRead = $false
        if ($EventHint -ceq 'PRE_TOOL_USE' -and $hookEvent.toolClass -ceq 'SAFE_NON_EDIT') {
            $readPayload = Get-AiSopToolPayload -Payload (ConvertFrom-AiSopJson $RawPayload) -NativeShape $hookEvent.nativeShape
            $readPolicy = Resolve-AiSopToolPolicy -Policy (Get-AiSopToolPolicy -PolicyPath $script:HookToolPolicyPath) `
                -NativeShape $hookEvent.nativeShape -ToolName $hookEvent.toolName -Arguments $readPayload.Arguments
            $statelessRead = $readPolicy.ToolClass -ceq 'SAFE_NON_EDIT' -and $readPolicy.ArgumentProfile -cin @('READ','GLOB','SEARCH','STRUCTURED_OUTPUT')
        }
        # 子会话可直接审查并返回结果；不登记会话、不续租父任务、不触发权限事务恢复。
        if ($statelessRead) {
            $watch.Stop()
            return New-AiSopDispatcherResult -Agent $agent -Decision ALLOW -ReasonCode SAFE_NON_EDIT `
                -Envelope (ConvertTo-AiSopDispatcherEnvelope -Agent $agent -EventHint $EventHint -Decision ALLOW -ReasonCode SAFE_NON_EDIT) `
                -ExitCode 0 -DurationMs $watch.ElapsedMilliseconds
        }

        # 本机显式登记为 read_write 的不相交兄弟仓库：全部显式编辑目标均严格落在该兄弟仓库内时无状态放行，不触碰本工作区会话/任务权限。
        if (
            $EventHint -ceq 'PRE_TOOL_USE' -and
            $hookEvent.toolClass -ceq 'FILE_EDIT' -and
            (Test-AiSopAllTargetsInTrustedWriteSiblings -TargetPaths @($hookEvent.targetPaths) -WorkspacePath $hookEvent.workspacePath)
        ) {
            $watch.Stop()
            return New-AiSopDispatcherResult -Agent $agent -Decision ALLOW -ReasonCode TRUSTED_SIBLING_EDIT `
                -Envelope (ConvertTo-AiSopDispatcherEnvelope -Agent $agent -EventHint $EventHint -Decision ALLOW -ReasonCode TRUSTED_SIBLING_EDIT) `
                -ExitCode 0 -DurationMs $watch.ElapsedMilliseconds
        }

        if (Test-AiSopGuardEscapeEnabled) {
            # Even when .guard-disabled is active, governance switches and read-only layers
            # (.ai-sop/**, .ai-stack/**) remain protected unless AI_SOP_SKIP_OWNER_GUARD=1 is explicitly set.
            if (
                $null -ne $hookEvent -and
                $EventHint -ceq 'PRE_TOOL_USE' -and
                $hookEvent.toolClass -ceq 'FILE_EDIT' -and
                -not (Test-AiSopGuardEnvSkipEnabled)
            ) {
                $escapeWs = try { Resolve-PhysicalPathIdentity -Path ([string]$hookEvent.workspacePath) } catch { [string]$hookEvent.workspacePath }
                foreach ($tPath in @($hookEvent.targetPaths)) {
                    if ([string]::IsNullOrWhiteSpace([string]$tPath)) { continue }
                    $lex = [System.IO.Path]::GetFullPath([string]$tPath)
                    $phys = try { Resolve-PhysicalPathIdentity -Path $lex } catch { $lex }
                    foreach ($cand in @($lex, $phys)) {
                        if (Test-AiSopGuardGovernanceSwitchPath -Path $cand -WorkspaceRoot $escapeWs) {
                            $watch.Stop()
                            return New-AiSopDispatcherResult -Agent $agent -Decision DENY -ReasonCode GOVERNANCE_SWITCH_PROTECTED `
                                -Envelope (ConvertTo-AiSopDispatcherEnvelope -Agent $agent -EventHint $EventHint -Decision DENY -ReasonCode GOVERNANCE_SWITCH_PROTECTED) `
                                -ExitCode (Get-AiSopDispatcherDenyExitCode -Agent $agent) -DurationMs $watch.ElapsedMilliseconds
                        }
                        if (Test-AiSopGuardGovernanceLayerPath -Path $cand -WorkspaceRoot $escapeWs) {
                            $watch.Stop()
                            return New-AiSopDispatcherResult -Agent $agent -Decision DENY -ReasonCode GOVERNANCE_LAYER_READONLY `
                                -Envelope (ConvertTo-AiSopDispatcherEnvelope -Agent $agent -EventHint $EventHint -Decision DENY -ReasonCode GOVERNANCE_LAYER_READONLY) `
                                -ExitCode (Get-AiSopDispatcherDenyExitCode -Agent $agent) -DurationMs $watch.ElapsedMilliseconds
                        }
                    }
                }
            }
            [Console]::Error.WriteLine('[WARN] GUARD_DISABLED: 人工维护已停用写前防护，本次放行不代表按 T1/T2/T3/T4 正常执行。')
            $watch.Stop()
            return New-AiSopDispatcherResult `
                -Agent $agent `
                -Decision ALLOW `
                -ReasonCode GUARD_DISABLED `
                -Envelope (
                    ConvertTo-AiSopDispatcherEnvelope `
                        -Agent $agent `
                        -EventHint $EventHint `
                        -Decision ALLOW `
                        -ReasonCode GUARD_DISABLED
                ) `
                -ExitCode 0 `
                -DurationMs $watch.ElapsedMilliseconds
        }

        # 3. Every authoritative read follows transaction recovery.
        Invoke-AiSopWorkflowTransactionRecovery `
            -DeadlineUtc $deadlineUtc `
            -WorkspacePath $TrustedWorkspaceRoot |
            Out-Null

        # 4. Applied duplicates replay before lifecycle, Guard or grant work.
        $dedupState = Get-AiSopDispatcherDedupRecordState `
            -HookEvent $hookEvent `
            -AcceptedAt $AcceptedAt `
            -DeadlineUtc $deadlineUtc
        if ($dedupState -eq "APPLIED") {
            $duplicate = Invoke-AiSopHookDedup `
                -HookEvent $hookEvent `
                -Decision DENY `
                -ReasonCode DUPLICATE_REPLAY `
                -AcceptedAt $AcceptedAt `
                -DeadlineUtc $deadlineUtc
            $watch.Stop()
            return ConvertFrom-AiSopDispatcherDedupResult `
                -RawPayload $RawPayload `
                -HookEvent $hookEvent `
                -DedupResult $duplicate `
                -DurationMs $watch.ElapsedMilliseconds `
                -AcceptedAt $AcceptedAt `
                -DeadlineUtc $deadlineUtc
        }

        # 5-8. Plan lifecycle, four-state target policy, canonical command
        # grant, and exact Owner 1.1 authorization without writing state.
        $plan = Get-AiSopDispatcherPlan `
            -RawPayload $RawPayload `
            -HookEvent $hookEvent `
            -AcceptedAt $AcceptedAt `
            -DeadlineUtc $deadlineUtc
        $grantId = if ($null -ne $plan.GrantPlan) {
            [string]$plan.GrantPlan.GrantId
        } else {
            ""
        }
        $intentSha = if ($null -ne $plan.GrantPlan) {
            [string]$plan.GrantPlan.IntentSha256
        } else {
            ""
        }
        $sideEffectId = if ($plan.SideEffectKind -eq "ISSUE_GRANT") {
            "hook-grant-" + [string]$hookEvent.dedupKey
        } else {
            "hook-session-" + [string]$hookEvent.dedupKey
        }
        $reconcileFunc = ${function:Get-AiSopDispatcherSessionSideEffectProof}
        $reconcile = {
            param($record, $callbackDeadline, $remainingMilliseconds)
            return & $reconcileFunc `
                -HookEvent $hookEvent `
                -Plan $plan `
                -AcceptedAt $AcceptedAt `
                -DeadlineUtc $callbackDeadline
        }.GetNewClosure()
        $sideEffect = $null
        if ($plan.SideEffectKind -ne "NONE") {
            $sideEffectFunc = ${function:Invoke-AiSopDispatcherSideEffect}
            $sideEffect = {
                param($record, $callbackDeadline, $remainingMilliseconds)
                & $sideEffectFunc `
                    -HookEvent $hookEvent `
                    -Plan $plan `
                    -AcceptedAt $AcceptedAt `
                    -DeadlineUtc $callbackDeadline
            }.GetNewClosure()
        }

        $dedup = Invoke-AiSopHookDedup `
            -HookEvent $hookEvent `
            -Decision $plan.Decision `
            -ReasonCode $plan.ReasonCode `
            -AuthorizationSnapshotSha256 (
                [string]$plan.AuthorizationSnapshotSha256
            ) `
            -BootstrapGrantId $grantId `
            -IntentSha256 $intentSha `
            -SideEffectId $sideEffectId `
            -AcceptedAt $AcceptedAt `
            -DeadlineUtc $deadlineUtc `
            -ReconcilePrepared $reconcile `
            -SideEffect $sideEffect

        # 9. Native envelope is selected only from the normalized Agent.
        $watch.Stop()
        return ConvertFrom-AiSopDispatcherDedupResult `
            -RawPayload $RawPayload `
            -HookEvent $hookEvent `
            -DedupResult $dedup `
            -DurationMs $watch.ElapsedMilliseconds `
            -AcceptedAt $AcceptedAt `
            -DeadlineUtc $deadlineUtc
    } catch {
        $watch.Stop()
        if ([string]::IsNullOrWhiteSpace($agent)) {
            $agent = Get-AiSopDispatcherInferredAgent -RawPayload $RawPayload
        }
        if (Test-AiSopGuardEscapeEnabled) {
            # Even when .guard-disabled is active, governance switches and read-only layers
            # (.ai-sop/**, .ai-stack/**) remain protected unless AI_SOP_SKIP_OWNER_GUARD=1 is explicitly set.
            if (
                $null -ne $hookEvent -and
                $EventHint -ceq 'PRE_TOOL_USE' -and
                $hookEvent.toolClass -ceq 'FILE_EDIT' -and
                -not (Test-AiSopGuardEnvSkipEnabled)
            ) {
                $escapeWs = try { Resolve-PhysicalPathIdentity -Path ([string]$hookEvent.workspacePath) } catch { [string]$hookEvent.workspacePath }
                foreach ($tPath in @($hookEvent.targetPaths)) {
                    if ([string]::IsNullOrWhiteSpace([string]$tPath)) { continue }
                    $lex = [System.IO.Path]::GetFullPath([string]$tPath)
                    $phys = try { Resolve-PhysicalPathIdentity -Path $lex } catch { $lex }
                    foreach ($cand in @($lex, $phys)) {
                        if (Test-AiSopGuardGovernanceSwitchPath -Path $cand -WorkspaceRoot $escapeWs) {
                            $watch.Stop()
                            return New-AiSopDispatcherResult -Agent $agent -Decision DENY -ReasonCode GOVERNANCE_SWITCH_PROTECTED `
                                -Envelope (ConvertTo-AiSopDispatcherEnvelope -Agent $agent -EventHint $EventHint -Decision DENY -ReasonCode GOVERNANCE_SWITCH_PROTECTED) `
                                -ExitCode (Get-AiSopDispatcherDenyExitCode -Agent $agent) -DurationMs $watch.ElapsedMilliseconds
                        }
                        if (Test-AiSopGuardGovernanceLayerPath -Path $cand -WorkspaceRoot $escapeWs) {
                            $watch.Stop()
                            return New-AiSopDispatcherResult -Agent $agent -Decision DENY -ReasonCode GOVERNANCE_LAYER_READONLY `
                                -Envelope (ConvertTo-AiSopDispatcherEnvelope -Agent $agent -EventHint $EventHint -Decision DENY -ReasonCode GOVERNANCE_LAYER_READONLY) `
                                -ExitCode (Get-AiSopDispatcherDenyExitCode -Agent $agent) -DurationMs $watch.ElapsedMilliseconds
                        }
                    }
                }
            }
            [Console]::Error.WriteLine('[WARN] GUARD_DISABLED: 人工维护已停用写前防护，本次放行不代表按 T1/T2/T3/T4 正常执行。')
            return New-AiSopDispatcherResult `
                -Agent $agent `
                -Decision ALLOW `
                -ReasonCode GUARD_DISABLED `
                -Envelope (
                    ConvertTo-AiSopDispatcherEnvelope `
                        -Agent $agent `
                        -EventHint $EventHint `
                        -Decision ALLOW `
                        -ReasonCode GUARD_DISABLED
                ) `
                -ExitCode 0 `
                -DurationMs $watch.ElapsedMilliseconds
        }
        $reason = [string]$_.Exception.Message
        if ($reason -notmatch "^[A-Z][A-Z0-9_]*$") {
            [Console]::Error.WriteLine("[WARN] Hook 内部检查失败：$reason")
            $reason = "GUARD_INTERNAL_ERROR"
        }
        $envelope = ConvertTo-AiSopDispatcherEnvelope `
            -Agent $agent `
            -EventHint $EventHint `
            -Decision DENY `
            -ReasonCode $reason
        return New-AiSopDispatcherResult `
            -Agent $agent `
            -Decision DENY `
            -ReasonCode $reason `
            -Envelope $envelope `
            -ExitCode (Get-AiSopDispatcherDenyExitCode -Agent $agent) `
            -DurationMs $watch.ElapsedMilliseconds
    }
}

function Get-AiSopDispatcherActiveTaskInfo {
    param(
        [string]$SessionKey,
        [string]$WorkspacePath
    )

    if ($SessionKey -notmatch '^[0-9a-f]{64}$' -or [string]::IsNullOrWhiteSpace($WorkspacePath)) {
        return $null
    }
    try {
        $resolvedWorkspace = Resolve-PhysicalPathIdentity -Path $WorkspacePath
        $sessionPath = Get-AiSopWorkflowSessionPath -SessionKey $SessionKey -WorkspacePath $resolvedWorkspace
        if (-not [System.IO.File]::Exists($sessionPath)) {
            return $null
        }
        $record = Read-AiSopWorkflowSessionRecord -SessionPath $sessionPath -ExpectedSessionKey $SessionKey
        $effective = Get-AiSopWorkflowSessionEffectiveStatus -Record $record -AcceptedAt ([DateTimeOffset]::UtcNow)
        if (
            $effective -cne 'ACTIVE' -or
            [string]::IsNullOrWhiteSpace([string]$record.boundFeature) -or
            [string]$record.boundSessionEpochId -cne [string]$record.sessionEpochId
        ) {
            return $null
        }
        $ownerPath = Join-Path (Get-AiSopWorkflowOwnerRegistryRoot -WorkspacePath $resolvedWorkspace) (([string]$record.boundFeature).ToLowerInvariant() + '.json')
        if (-not [System.IO.File]::Exists($ownerPath)) {
            return $null
        }
        $owner = Read-AiSopWorkflowText $ownerPath | ConvertFrom-Json
        if (
            [string]$owner.status -cne 'ACTIVE' -or
            [string]::IsNullOrWhiteSpace([string]$owner.taskId) -or
            [string]::IsNullOrWhiteSpace([string]$owner.specDirectory)
        ) {
            return $null
        }
        $taskPath = Join-Path ([string]$owner.specDirectory) "tasks/$($owner.taskId)/task.json"
        if (-not [System.IO.File]::Exists($taskPath)) {
            return $null
        }
        $task = Read-AiSopWorkflowText $taskPath | ConvertFrom-Json
        if ([string]$task.status -cne 'ACTIVE' -or -not (Test-AiSopIsValidTaskTier ([string]$task.tier) -CaseSensitive)) {
            return $null
        }
        return [pscustomobject]@{
            Feature = [string]$owner.feature
            TaskId = [string]$owner.taskId
            Tier = [string]$task.tier
        }
    } catch {
        return $null
    }
}

function Add-AiSopHarnessSessionContext {
    param(
        $Result,
        [string]$RawPayload,
        [string]$EventHint,
        [string]$WorkspacePath = $script:DispatcherWorkspaceRoot
    )
    $payload=ConvertFrom-AiSopJson $RawPayload
    $sessionId=if ($payload.Contains('conversationId')) { $payload.conversationId } elseif ($payload.Contains('conversation_id')) { $payload.conversation_id } else { $payload.session_id }
    if ($Result.Agent -ceq 'CLAUDE_CODE') { $sessionId=Get-AiSopClaudeExecutionSessionId -Payload $payload }
    if ($Result.Agent -ceq 'CODEX' -and $payload.Contains('agent_id')) { $sessionId=$payload.agent_id }
    if ($sessionId -isnot [string] -or $sessionId -notmatch '^[A-Za-z0-9._:-]+$') { return $Result.Envelope }

    $isChildSession = (
        ($payload.Contains('parentConversationId') -and -not [string]::IsNullOrWhiteSpace([string]$payload.parentConversationId)) -or
        ($payload.Contains('parent_conversation_id') -and -not [string]::IsNullOrWhiteSpace([string]$payload.parent_conversation_id)) -or
        ($Result.Agent -ceq 'CLAUDE_CODE' -and ($sessionId -like 'claude-child:*' -or ($payload.Contains('agent_id') -and -not [string]::IsNullOrWhiteSpace([string]$payload.agent_id)))) -or
        ($Result.Agent -ceq 'CODEX' -and $payload.Contains('agent_id') -and -not [string]::IsNullOrWhiteSpace([string]$payload.agent_id))
    )

    $envelope=ConvertFrom-AiSopJson $Result.Envelope
    if (($Result.Decision -eq 'ALLOW' -and $EventHint -in @('SESSION_START','PRE_INVOCATION')) -or
        ($Result.Agent -ceq 'CLAUDE_CODE' -and $Result.Decision -eq 'ALLOW' -and $EventHint -eq 'PRE_TOOL_USE' -and $sessionId -like 'claude-child:*')) {
        $activeTask = if (-not $isChildSession) {
            Get-AiSopDispatcherActiveTaskInfo -SessionKey ([string]$Result.SessionKey) -WorkspacePath $WorkspacePath
        } else {
            $null
        }
        $message = if ($isChildSession) {
            "AI SOP 子会话：$sessionId（-Agent $($Result.Agent) -NativeSessionId '$sessionId'）。只读审查勿启任务；受委派实现须先 Task Join 回报本 ID，禁止 Resume/ConfirmTakeover 抢占父任务。"
        } elseif ($null -ne $activeTask) {
            "AI SOP 当前会话：$sessionId（-Agent $($Result.Agent) -NativeSessionId '$sessionId'），已绑定 ACTIVE 任务：$($activeTask.Feature)/$($activeTask.TaskId)（$($activeTask.Tier)）。"
        } else {
            "AI SOP 当前会话：$sessionId（-Agent $($Result.Agent) -NativeSessionId '$sessionId'）。纯讨论/只读无需启动 SOP，修改前再 Task Start/Resume。"
        }
        if ($Result.Agent -ceq 'CLAUDE_CODE' -and $Result.Decision -eq 'ALLOW' -and
            $EventHint -eq 'PRE_TOOL_USE' -and $sessionId -like 'claude-child:*') {
            # 子会话可能没有 SessionStart；首次只读工具也回显自己的身份，无需故意触发一次拒绝。
            $envelope.hookSpecificOutput.additionalContext=$message
        }
        if ($Result.Decision -eq 'ALLOW' -and $EventHint -in @('SESSION_START','PRE_INVOCATION')) {
            switch ($Result.Agent) {
                { $_ -in @('CLAUDE_CODE','CODEX') } { $envelope.hookSpecificOutput=@{hookEventName='SessionStart';additionalContext=$message} }
                'CURSOR' { $envelope.additional_context=$message }
                'ANTIGRAVITY' {
                    $invocationNum = if ($payload.Contains('invocationNum') -and ($payload.invocationNum -is [int] -or $payload.invocationNum -is [long])) {
                        [int]$payload.invocationNum
                    } else {
                        1
                    }
                    # 未绑定主会话保持静默，由 PreToolUse 拦截（及 Task 入口自动补全 -NativeSessionId）兜底；
                    # 已绑定 ACTIVE 任务或子会话仅在首调（invocationNum <= 1）注入一次，避免同轮重复刷屏。
                    if ($invocationNum -le 1 -and ($isChildSession -or $null -ne $activeTask)) {
                        $envelope.injectSteps=@(@{systemMessage=@{systemMessage=$message}})
                    }
                }
            }
        }
    } elseif ($Result.Decision -eq 'DENY' -and $EventHint -eq 'PRE_TOOL_USE') {
        $nonTaskReasons = @(
            'EDIT_PATH_OUTSIDE_WORKSPACE','EDIT_PATH_AMBIGUOUS','EDIT_PATH_MISSING','EDIT_PATH_INVALID',
            'PAYLOAD_JSON_INVALID','PAYLOAD_SHAPE_INVALID','PAYLOAD_SHAPE_UNKNOWN','PAYLOAD_SHAPE_AMBIGUOUS',
            'TOOL_ARGS_INVALID','TOOL_UNKNOWN','GOVERNANCE_SWITCH_PROTECTED','GOVERNANCE_LAYER_READONLY','TRUSTED_SIBLINGS_CONFIG_INVALID'
        )
        $deniedToolName = if ($payload.Contains('toolCall') -and $payload.toolCall -is [System.Collections.IDictionary] -and $payload.toolCall.Contains('name')) {
            [string]$payload.toolCall.name
        } elseif ($payload.Contains('tool_name')) {
            [string]$payload.tool_name
        } elseif ($payload.Contains('toolName')) {
            [string]$payload.toolName
        } else {
            ''
        }
        $isShellDeny = (Test-AiSopDispatcherShellTool -ToolName $deniedToolName) -or ($deniedToolName -in @('shell','exec_command'))
        $isReadOnlyShellCapable = ($Result.Agent -ceq 'CODEX') -or ($Result.Agent -ceq 'ANTIGRAVITY' -and $deniedToolName -ceq 'run_command')
        $readOnlyShellHint = if (-not $isShellDeny) {
            ""
        } elseif ($isReadOnlyShellCapable) {
            " 若仅为只读探索，无需启动任务：请改用原生只读工具，或简化为受支持的无脚本块只读命令（如 rg / git status|diff|log / svn status|log|diff / Get-ChildItem / Get-Content / Select-String / Select-Object / Format-Table，避免脚本块 {}、变量 $ 与输出重定向 >）。"
        } else {
            " 若仅为只读探索，无需启动任务：请改用客户端原生只读工具（Read / Glob / Grep / 只读子 Agent）代替任意 Shell。"
        }
        $denyMessage = if ([string]$Result.ReasonCode -in $nonTaskReasons) {
            "当前会话：$sessionId（-Agent $($Result.Agent) -NativeSessionId '$sessionId'）。"
        } elseif ($isChildSession) {
            "当前子会话：$sessionId（所有 Task 命令须带 -Agent $($Result.Agent) -NativeSessionId '$sessionId'）。只读子 Agent 禁止 Start/Resume/Recover/ConfirmTakeover，读取被拒请直接报告路径或载荷原因；受委派实现先执行：pwsh -NoProfile -File ./ai-sop.ps1 Task -Operation Join -Feature <Feature> -TaskId <TaskId> -Agent $($Result.Agent) -NativeSessionId '$sessionId'，再由父会话 Delegate。"
        } else {
            "当前会话：$sessionId（所有 Task 命令须带 -Agent $($Result.Agent) -NativeSessionId '$sessionId'；未指定档位默认 T2，Start/Resume 成功后向用户说明实际档位再修改）。命令模板：Discover：pwsh -NoProfile -File ./ai-sop.ps1 Task -Operation Discover；独立任务 Start：pwsh -NoProfile -File ./ai-sop.ps1 Task -Operation Start -Feature <Feature> -TaskId <TaskId> -Objective `"本次目标`" -Agent $($Result.Agent) -NativeSessionId '$sessionId'；续做/收编 Resume：pwsh -NoProfile -File ./ai-sop.ps1 Task -Operation Resume -Feature <Feature> -TaskId <TaskId> -Agent $($Result.Agent) -NativeSessionId '$sessionId'；中断恢复先 InspectRecovery 再 Recover → Resume，详见 .ai-sop/docs/TASK_RECOVERY_GUIDE.md。$readOnlyShellHint"
        }
        switch ($Result.Agent) {
            { $_ -in @('CLAUDE_CODE','CODEX') } { $envelope.hookSpecificOutput.permissionDecisionReason+=" $denyMessage" }
            'CURSOR' {
                $envelope.agent_message+=" $denyMessage"
                # 部分客户端只向模型展示 user_message，两个通道都提供正常启动入口。
                $envelope.user_message=$envelope.agent_message
            }
            default { $envelope.reason+=" $denyMessage" }
        }
    }
    return ($envelope | ConvertTo-Json -Compress -Depth 20)
}

if (-not $script:DispatcherWasDotSourced) {
    if ([string]::IsNullOrWhiteSpace($EventHint)) {
        $result = New-AiSopDispatcherResult `
            -Agent UNKNOWN `
            -Decision DENY `
            -ReasonCode EVENT_HINT_MISSING `
            -Envelope (
                ConvertTo-AiSopDispatcherEnvelope `
                    -Agent UNKNOWN `
                    -EventHint PRE_TOOL_USE `
                    -Decision DENY `
                    -ReasonCode EVENT_HINT_MISSING
            ) `
            -ExitCode 2 `
            -DurationMs 0
    } else {
        $raw = [Console]::In.ReadToEnd().TrimStart([char]0xFEFF)
        $result = Invoke-AiSopHookDispatcher `
            -RawPayload $raw `
            -EventHint $EventHint `
            -AgentHint $AgentHint `
            -TrustedWorkspaceRoot $script:DispatcherWorkspaceRoot
        try { $result.Envelope=Add-AiSopHarnessSessionContext $result $raw $EventHint }
        catch { [Console]::Error.WriteLine("[WARN] HOOK_SESSION_CONTEXT_UNAVAILABLE: $($_.Exception.Message)") }
    }
    [Console]::Out.WriteLine($result.Envelope)
    exit $result.ExitCode
}
