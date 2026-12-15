#requires -Version 7.0

if (-not (Get-Command Test-AiSopIsValidTaskTier -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'task-execution.ps1')
}
if (-not (Get-Command Test-AiSopCanonicalSpecDirectory -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'workspace-identity.ps1')
}

function Get-AiSopAntigravityRunCommandOverwrite {
    param(
        [string]$CommandText,
        [string]$WorkspacePath,
        [System.Collections.IDictionary]$ToolArguments,
        [string]$UpdatedCommandLine = ""
    )

    if (-not $ToolArguments -or $ToolArguments.CommandLine -cne $CommandText) { return $null }
    foreach ($key in $ToolArguments.Keys) {
        if ($key -cnotin @('CommandLine','Cwd','WaitMsBeforeAsync','toolSummary','toolAction','IsDaemon','RunPersistent')) { return $null }
    }
    foreach ($key in @('IsDaemon','RunPersistent')) {
        if ($ToolArguments.Contains($key) -and ($ToolArguments[$key] -isnot [bool] -or $ToolArguments[$key])) { return $null }
    }
    if ($ToolArguments.Contains('WaitMsBeforeAsync') -and
        (($ToolArguments.WaitMsBeforeAsync -isnot [int] -and $ToolArguments.WaitMsBeforeAsync -isnot [long]) -or $ToolArguments.WaitMsBeforeAsync -lt 0)) { return $null }
    foreach ($key in @('toolSummary','toolAction')) {
        if ($ToolArguments.Contains($key) -and $ToolArguments[$key] -isnot [string]) { return $null }
    }
    $updated=[ordered]@{}
    foreach ($key in $ToolArguments.Keys) { $updated[$key]=$ToolArguments[$key] }
    if ($UpdatedCommandLine) { $updated.CommandLine=$UpdatedCommandLine }
    $updated.Cwd=$WorkspacePath
    return $updated
}

# 只识别独立的任务管理和只读诊断命令，避免引导入口依赖活动任务。
function Get-AiSopTaskEntryCommand {
    [CmdletBinding()]
    param(
        [string]$CommandText,
        [string]$WorkspacePath,
        [string]$Cwd,
        [string]$Agent,
        [string]$NativeSessionId,
        [System.Collections.IDictionary]$ToolArguments
    )
    if ([string]::IsNullOrWhiteSpace($CommandText)) { return $null }
    # 同一工具入口可能使用不同 Shell；反引号在 Bash 中会执行命令替换。
    # 引导命令统一使用单行字面参数，避免把 PowerShell 转义当作跨 Shell 安全依据。
    if ($CommandText.Contains([char]96)) { return $null }
    $tokens=$null; $errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseInput($CommandText,[ref]$tokens,[ref]$errors)
    if ($errors.Count -or $ast.ParamBlock -or $ast.BeginBlock -or $ast.ProcessBlock -or $ast.CleanBlock -or
        $ast.UsingStatements.Count -or $ast.EndBlock.Traps.Count -or @($ast.EndBlock.Statements).Count -ne 1) { return $null }
    $statement=$ast.EndBlock.Statements[0]
    if ($statement -isnot [Management.Automation.Language.PipelineAst] -or $statement.Background -or
        $statement.PipelineElements.Count -ne 1) { return $null }
    $command=$statement.PipelineElements[0]
    if ($command -isnot [Management.Automation.Language.CommandAst] -or $command.Redirections.Count -or
        $command.InvocationOperator -ne [Management.Automation.Language.TokenKind]::Unknown) { return $null }
    $parts=@($command.CommandElements)
    if ($parts.Count -lt 4 -or $parts[0] -isnot [Management.Automation.Language.StringConstantExpressionAst] -or
        $parts[0].Value -notin @('pwsh','pwsh.exe') -or
        $parts[1] -isnot [Management.Automation.Language.CommandParameterAst] -or $parts[1].ParameterName -ine 'NoProfile' -or $parts[1].Argument -or
        $parts[2] -isnot [Management.Automation.Language.CommandParameterAst] -or $parts[2].ParameterName -ine 'File' -or $parts[2].Argument -or
        $parts[3] -isnot [Management.Automation.Language.StringConstantExpressionAst]) { return $null }

    $workspace=Resolve-PhysicalPathIdentity $WorkspacePath
    $comparison=if ([OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $working=if ($Cwd) { Resolve-PhysicalPathIdentity $Cwd } else { $workspace }
    foreach ($name in @('cwd','workdir','working_directory','workingDirectory')) {
        if ($ToolArguments -and $ToolArguments.Contains($name)) {
            $value=$ToolArguments[$name]
            # Cursor 的空 cwd 表示沿用已规范化的调用目录，不表示另一个工作区。
            if ($Agent -ceq 'CURSOR' -and $name -ceq 'cwd' -and $value -is [string] -and $value.Length -eq 0) { continue }
            if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) { return $null }
            $candidate=if ([IO.Path]::IsPathRooted($value)) { $value } else { Join-Path $working $value }
            if (-not (Resolve-PhysicalPathIdentity $candidate).Equals($workspace,$comparison)) { return $null }
            $working=$workspace
        }
    }
    # 引导示例从宿主根执行；不猜测 Shell 在其他目录下如何解析同名入口。
    if (-not $working.Equals($workspace,$comparison)) { return $null }
    $scriptCandidate=if ([IO.Path]::IsPathRooted($parts[3].Value)) { $parts[3].Value } else { Join-Path $working $parts[3].Value }
    $scriptPath=Resolve-PhysicalPathIdentity $scriptCandidate
    $prefix=$workspace.TrimEnd('\','/')+[IO.Path]::DirectorySeparatorChar
    if (-not $scriptPath.StartsWith($prefix,$comparison)) { return $null }
    $rootEntry=Resolve-PhysicalPathIdentity (Join-Path $workspace 'ai-sop.ps1')
    $engineEntry=Resolve-PhysicalPathIdentity (Join-Path $workspace '.ai-sop/scripts/workflow-task.ps1')
    if (-not [IO.File]::Exists($scriptPath)) { return $null }
    $index=4
    $action='Task'
    if ($scriptPath.Equals($rootEntry,$comparison)) {
        $action='Help'
        if ($index -lt $parts.Count) {
            if ($parts[$index] -isnot [Management.Automation.Language.StringConstantExpressionAst]) { return $null }
            $action=$parts[$index++].Value
        }
        if ($action -notin @('Task','Verify','Doctor','Check','Status','Inputs','Preflight','Help')) { return $null }
    } elseif (-not $scriptPath.Equals($engineEntry,$comparison)) { return $null }

    $switches=@('Json','IncludeHistory','RecheckHistory','CaptureBaseline','ConfirmTakeover','ForceRecovery','QuarantineInvalidEvidence')
    $values=@('Operation','Feature','TaskId','Tier','Objective','Agent','NativeSessionId','WorkspacePath','SpecDirectory','NextAction','Notes','UserRequest','Reason','LogTailLines','OutputFormat','ChildNativeSessionId','DelegationMinutes')
    if ($action -ne 'Task') {
        $switches=switch ($action) {
            Check { @('SkipVerify') }
            Status { @('Json','IncludeHistory','RecheckHistory') }
            Inputs { @('Json','ExplainOnly') }
            Preflight { @('Json','IncludeHistory') }
            default { @() }
        }
        $values=switch ($action) {
            Check { @('Mode','AllowedExternalSiblings') }
            Doctor { @('Feature','SpecDirectory') }
            Status { @('Feature','SpecDirectory','TaskId','OutputFormat','LogTailLines') }
            Inputs { @('InputPath','CandidatePolicy') }
            Preflight { @('Feature','TaskId','TargetEnginePath') }
            default { @() }
        }
    }
    $parameters=@{}
    while ($index -lt $parts.Count) {
        $parameter=$parts[$index]
        if ($parameter -isnot [Management.Automation.Language.CommandParameterAst] -or $parameter.Argument) { return $null }
        $name=$parameter.ParameterName
        if ($parameters.ContainsKey($name)) { return $null }
        $index++
        if ($name -in $switches) { $parameters[$name]=$true; continue }
        if ($name -notin $values -or $index -ge $parts.Count) { return $null }
        $value=$parts[$index]
        if ($value -is [Management.Automation.Language.StringConstantExpressionAst]) { $parameters[$name]=$value.Value }
        elseif ($name -eq 'AllowedExternalSiblings' -and $value -is [Management.Automation.Language.ArrayLiteralAst] -and $value.Elements.Count -gt 0 -and (@($value.Elements | Where-Object { $_ -isnot [Management.Automation.Language.StringConstantExpressionAst] }).Count -eq 0)) { $parameters[$name]=($value.Elements | ForEach-Object { $_.Value }) -join ',' }
        elseif ($name -in @('LogTailLines','DelegationMinutes') -and $value -is [Management.Automation.Language.ConstantExpressionAst] -and $value.Value -is [int]) { $parameters[$name]=$value.Value }
        else { return $null }
        $index++
    }
    if ($action -ne 'Task') {
        if ($action -eq 'Check' -and $parameters.ContainsKey('Mode') -and $parameters.Mode -notin @('Syntax','Contract','All')) { return $null }
        if ($action -eq 'Check' -and $parameters.ContainsKey('AllowedExternalSiblings')) {
            $sibTokens = @(([string]$parameters.AllowedExternalSiblings) -split ',' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            if ($sibTokens.Count -eq 0) { return $null }
            foreach ($st in $sibTokens) { if ($st -in @('.','..') -or $st -notmatch '^[A-Za-z0-9._-]+$') { return $null } }
        }
        if ($parameters.Feature -and $parameters.Feature -notmatch '^[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9_-])?$') { return $null }
        if ($parameters.TaskId -and $parameters.TaskId -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,79}$') { return $null }
        foreach ($name in @('SpecDirectory','InputPath','CandidatePolicy','TargetEnginePath')) {
            if (-not $parameters.ContainsKey($name)) { continue }
            $value=[string]$parameters[$name]
            if ([string]::IsNullOrWhiteSpace($value)) { return $null }
            $candidate=Resolve-PhysicalPathIdentity $(if ([IO.Path]::IsPathRooted($value)) { $value } else { Join-Path $workspace $value })
            if (-not ($candidate.Equals($workspace,$comparison) -or $candidate.StartsWith($prefix,$comparison))) { return $null }
        }
        $result=@{operation=$action;reasonCode='SOP_DIAGNOSTIC_COMMAND'}
        if ($Agent -ceq 'ANTIGRAVITY') {
            $updated=Get-AiSopAntigravityRunCommandOverwrite -CommandText $CommandText -WorkspacePath $workspace -ToolArguments $ToolArguments
            if ($null -eq $updated) { return $null }
            $result.updatedInput=$updated
        }
        return $result
    }
    $readOperations=@('Discover','Status','FollowUps','InspectRecovery','Changes')
    $writeOperations=@('Start','Resume','Recover','Suspend','Cancel','ChangeTier','Join','Delegate','RevokeDelegation')
    $operation=if ($parameters.ContainsKey('Operation')) { $parameters.Operation } elseif ($scriptPath.Equals($rootEntry,$comparison)) { 'Discover' } else { '' }
    if ($operation -notin ($readOperations+$writeOperations)) { return $null }
    if ($parameters.ContainsKey('Agent') -and $parameters.Agent -cne $Agent) { return $null }
    if ($parameters.ContainsKey('NativeSessionId') -and (-not $NativeSessionId -or $parameters.NativeSessionId -cne $NativeSessionId)) { return $null }
    if ($operation -in $writeOperations -and -not $parameters.ContainsKey('Agent')) { return $null }
    if ($parameters.ContainsKey('Tier') -and -not (Test-AiSopIsValidTaskTier $parameters.Tier -CaseSensitive)) { return $null }
    if ($parameters.ContainsKey('WorkspacePath')) {
        if ($scriptPath.Equals($rootEntry,$comparison)) { return $null }
        $candidate=if ([IO.Path]::IsPathRooted($parameters.WorkspacePath)) { $parameters.WorkspacePath } else { Join-Path $workspace $parameters.WorkspacePath }
        if (-not (Resolve-PhysicalPathIdentity $candidate).Equals($workspace,$comparison)) { return $null }
    }
    if ($parameters.ContainsKey('Feature') -and $parameters.Feature -notmatch '^[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9_-])?$') { return $null }
    if ($parameters.ContainsKey('TaskId') -and $parameters.TaskId -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]{0,79}$') { return $null }
    if ($parameters.ContainsKey('SpecDirectory')) {
        if (-not $parameters.Feature) { return $null }
        $candidate=if ([IO.Path]::IsPathRooted($parameters.SpecDirectory)) { $parameters.SpecDirectory } else { Join-Path $workspace $parameters.SpecDirectory }
        $resolvedCandidate=Resolve-PhysicalPathIdentity $candidate
        if (-not $resolvedCandidate.StartsWith($prefix,$comparison) -or -not (Test-AiSopCanonicalSpecDirectory -SpecDirectory $resolvedCandidate -Feature $parameters.Feature -WorkspaceRoot $workspace)) { return $null }
    }
    $result=@{ operation=$operation; reasonCode='TASK_BOOTSTRAP_COMMAND' }
    if ($Agent -ceq 'ANTIGRAVITY' -and $operation -in $writeOperations -and
        -not $parameters.ContainsKey('NativeSessionId') -and $NativeSessionId -and
        $NativeSessionId -cmatch '^[A-Za-z0-9._:-]+$') {
        $updated=Get-AiSopAntigravityRunCommandOverwrite -CommandText $CommandText -WorkspacePath $workspace -ToolArguments $ToolArguments -UpdatedCommandLine "$CommandText -NativeSessionId '$NativeSessionId'"
        if ($null -ne $updated) { $result.updatedInput=$updated }
    }
    return $result
}
