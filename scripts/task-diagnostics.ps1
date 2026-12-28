#requires -Version 7.0

function Get-AiSopRunProgress {
    param($Record, [string]$WorkspacePath, [string]$SpecDirectory, [string]$TaskId, [ValidateRange(0,200)][int]$LogTailLines=0)
    $result=@{observationOnly=$true;startedAt=$Record.executedAt;elapsedSeconds=$null;timeoutSeconds=$null;logFile=$null;logStatus='UNKNOWN';logUpdatedAt=$null;logBytes=$null;logTail=@();tailBytesRead=0;tailTruncated=$false;diagnostics=@()}
    try {
        $elapsed=([DateTimeOffset]::UtcNow-[DateTimeOffset]::Parse($Record.executedAt)).TotalSeconds
        if ($elapsed -ge 0) { $result.elapsedSeconds=[long][math]::Floor($elapsed) }
    } catch { $result.diagnostics+=@('RUN_START_TIME_UNAVAILABLE') }
    $limit=0
    if ($null -ne $Record.context.timeoutSeconds -and [int]::TryParse([string]$Record.context.timeoutSeconds,[ref]$limit) -and $limit -ge 0 -and $limit -le 86400) { $result.timeoutSeconds=$limit }
    if ($Record.context.runnerMachine -cne [Environment]::MachineName -or $Record.context.workspace -cne (Resolve-PhysicalPathIdentity $WorkspacePath)) {
        $result.logStatus='REMOTE_UNKNOWN'; return $result
    }
    try {
        $result.logFile=Get-AiSopRunLogPath $Record $WorkspacePath $SpecDirectory $TaskId
        if (-not $result.logFile -or -not [IO.File]::Exists($result.logFile)) { $result.logStatus='MISSING'; return $result }
        $info=[IO.FileInfo]::new($result.logFile)
        $result.logBytes=$info.Length; $result.logUpdatedAt=$info.LastWriteTimeUtc.ToString('o'); $result.logStatus='AVAILABLE'
        if ($LogTailLines) {
            $stream=[IO.FileStream]::new($result.logFile,[IO.FileMode]::Open,[IO.FileAccess]::Read,([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
            try {
                $length=$stream.Length; $start=[math]::Max(0,$length-32768)
                [void]$stream.Seek($start,[IO.SeekOrigin]::Begin)
                $buffer=[byte[]]::new([int]($length-$start)); $read=0
                while ($read -lt $buffer.Length) { $count=$stream.Read($buffer,$read,$buffer.Length-$read); if (-not $count) { break }; $read+=$count }
                $result.tailBytesRead=$read; $result.tailTruncated=$start -gt 0
                $text=[Text.Encoding]::UTF8.GetString($buffer,0,$read)
                if ($start -gt 0 -and $text.Contains("`n")) { $text=$text.Substring($text.IndexOf("`n")+1) }
                $lines=@($text.TrimEnd("`r","`n") -split '\r?\n')
                if ($lines.Count -gt $LogTailLines) { $result.tailTruncated=$true }
                $result.logTail=@($lines | Select-Object -Last $LogTailLines)
            } finally { $stream.Dispose() }
        }
    } catch { $result.logStatus='UNAVAILABLE'; $result.diagnostics+=@($_.Exception.Message) }
    return $result
}

function Resolve-AiSopFeatureName {
    param([string]$WorkspacePath, [string]$Feature)
    if (-not $Feature) { return '' }
    if ($Feature -notmatch '^[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9_-])?$') { throw 'FEATURE_INVALID' }
    $specsRel = Get-AiSopSpecsRelativeRoot -WorkspaceRoot $WorkspacePath
    $roots = @((Resolve-AiSopWorkspaceChild $WorkspacePath "$specsRel/features"))
    if ($specsRel -ceq '.ai-specs') {
        $legacyRoot = Resolve-AiSopWorkspaceChild $WorkspacePath '.ai-workspace/specs/features'
        if (Test-Path -LiteralPath $legacyRoot -PathType Container) { $roots += $legacyRoot }
    }
    $comparison = if ([OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    foreach ($root in $roots) {
        foreach ($dir in Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue) {
            if ($dir.Name.Equals($Feature, $comparison)) { return $dir.Name }
        }
    }
    return $Feature
}

function Get-AiSopNormalizedTextSha256 {
    param([string]$FilePath)
    $raw = [System.IO.File]::ReadAllText($FilePath)
    $lf = $raw -replace "`r`n", "`n"
    $enc = [System.Text.UTF8Encoding]::new($false)
    return ([Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($enc.GetBytes($lf)))).ToLowerInvariant()
}

function Get-AiSopDeploymentWarnings {
    param([string]$WorkspacePath)
    $engine = Resolve-AiSopWorkspaceChild $WorkspacePath '.ai-sop'
    if (-not [IO.File]::Exists((Join-Path $engine 'scripts/workflow-task.ps1'))) { return }
    foreach ($name in @('ai-sop.ps1','AGENTS.md','CLAUDE.md','ANTIGRAVITY.md','GEMINI.md')) {
        $template = Resolve-AiSopWorkspaceChild $WorkspacePath ".ai-sop/distribution/templates/root/$name"
        if (-not [IO.File]::Exists($template)) { continue }
        $target = Resolve-AiSopWorkspaceChild $WorkspacePath $name
        if (-not [IO.File]::Exists($target)) {
            if ($name -in @('ai-sop.ps1', 'AGENTS.md')) {
                "DEPLOYMENT_PROJECTION_STALE: $name differs from the installed engine; run the installed tools/ai-sop/install-ai-sop.ps1 installer (-Action Install -Mode Auto) to refresh projections, then Doctor."
            }
            continue
        }
        if ((Get-AiSopNormalizedTextSha256 $template) -cne (Get-AiSopNormalizedTextSha256 $target)) {
            "DEPLOYMENT_PROJECTION_STALE: $name differs from the installed engine; run the installed tools/ai-sop/install-ai-sop.ps1 installer (-Action Install -Mode Auto) to refresh projections, then Doctor."
        }
    }
    $coreInstaller = Join-Path $engine 'distribution/install-ai-sop-core.ps1'
    $hasInstalledProjections = [IO.File]::Exists((Resolve-AiSopWorkspaceChild $WorkspacePath 'AGENTS.md')) -or
        [IO.Directory]::Exists((Resolve-AiSopWorkspaceChild $WorkspacePath '.claude/skills')) -or
        [IO.Directory]::Exists((Resolve-AiSopWorkspaceChild $WorkspacePath '.agents/skills'))
    if ($hasInstalledProjections -and [IO.File]::Exists($coreInstaller)) {
        try {
            if (-not (Get-Command Get-AiSopDirectoryProjectionDrifts -ErrorAction SilentlyContinue)) {
                . $coreInstaller
            }
            if (Get-Command Get-AiSopDirectoryProjectionDrifts -ErrorAction SilentlyContinue) {
                foreach ($drift in @(Get-AiSopDirectoryProjectionDrifts -WorkspaceRoot $WorkspacePath -SopRoot $engine)) {
                    $drift
                }
            }
        } catch {
            "DEPLOYMENT_CHECK_UNAVAILABLE: directory projection check failed: $($_.Exception.Message)"
        }
    }
    # Keep lock lookup within the physical workspace boundary: when .ai-workspace is mounted via an
    # external symlink/junction (flagged by Doctor as EXTERNAL_LINK_MOUNT), Resolve-AiSopWorkspaceChild
    # fails closed and diagnostics fall back safely to tools/ai-sop/ai-sop.lock.json if present.
    $wsLockPath = $null
    try { $wsLockPath = Resolve-AiSopWorkspaceChild $WorkspacePath '.ai-workspace/ai-sop.lock.json' } catch { $wsLockPath = $null }
    $legacyLockPath = Resolve-AiSopWorkspaceChild $WorkspacePath 'tools/ai-sop/ai-sop.lock.json'
    $lockPath = if ($null -ne $wsLockPath -and [IO.File]::Exists($wsLockPath)) { $wsLockPath } else { $legacyLockPath }
    if ([IO.File]::Exists($lockPath) -and (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) {
        try {
            $lock = ConvertFrom-AiSopWorkflowJson ([IO.File]::ReadAllText($lockPath)) -AsHashtable
            $git=(@(Get-Command git -CommandType Application)[0]).Source
            $gitRoot=Invoke-AiSopMetadataProbe $git @('-C',$engine,'rev-parse','--show-toplevel')
            if ($gitRoot.diagnostic) { "DEPLOYMENT_CHECK_UNAVAILABLE: $($gitRoot.diagnostic)"; return }
            if ($gitRoot.exitCode -eq 0 -and (Resolve-PhysicalPathIdentity $gitRoot.output) -ceq $engine) {
                $head=Invoke-AiSopMetadataProbe $git @('-C',$engine,'rev-parse','HEAD')
                if ($head.diagnostic) { "DEPLOYMENT_CHECK_UNAVAILABLE: $($head.diagnostic)"; return }
                if ($head.exitCode -eq 0 -and $lock.commit -and $lock.commit -cne $head.output) { 'DEPLOYMENT_ENGINE_DRIFT: installed engine HEAD differs from the lock; run ai-sop.ps1 Verify and refresh the installation deliberately.' }
            }
        } catch { "DEPLOYMENT_LOCK_INVALID: $lockPath; $($_.Exception.Message)" }
    }
}

function Get-AiSopLegacyTaskSummary {
    param([string]$SpecDirectory, [string]$WorkspacePath)
    $feature = Split-Path -Leaf $SpecDirectory
    $result = @{ feature=$feature; taskId=$null; status='LEGACY'; tier='UNKNOWN'; phase='UNKNOWN'; recordedApprovals=(Get-AiSopRecordedApprovals $SpecDirectory); diagnostics=@(); suggestedAction='Legacy feature state is not an independent task. Use Start with a new TaskId for new work; use Resume explicitly to adopt unfinished ownership, preserving its tier.' }
    $path = Join-Path $SpecDirectory 'feature-state.json'
    if ([IO.File]::Exists($path)) {
        try {
            $state=ConvertFrom-AiSopWorkflowJson ([IO.File]::ReadAllText($path)) -AsHashtable
            $result.tier=[string]$state.tier; $result.phase=[string]$state.phase
        } catch { $result.diagnostics += "LEGACY_STATE_INVALID: $path; $($_.Exception.Message)" }
    }
    $ownerPath = Join-Path (Get-AiSopWorkflowOwnerRegistryRoot -WorkspacePath $WorkspacePath) ($feature.ToLowerInvariant() + '.json')
    $result.ownerStatus='MISSING'
    if ([IO.File]::Exists($ownerPath)) {
        try {
            $raw=(Read-AiSopWorkflowText $ownerPath); Assert-AiSopWorkflowJsonSchema -Json $raw -SchemaId OWNER
            $owner=ConvertFrom-AiSopWorkflowJson $raw -AsHashtable
            $result.ownerStatus=$owner.status; $result.ownerId=$owner.ownerId
        } catch { $result.ownerStatus='UNAVAILABLE'; $result.diagnostics += "LEGACY_OWNER_INVALID: $($_.Exception.Message)" }
    }
    return $result
}

function Write-AiSopTaskOperationResult {
    param([ValidateSet('Resume','Suspend','Cancel','Complete')][string]$Operation,
        [string]$Feature, [string]$TaskId, [string]$Tier)
    # Called only after the owner transaction succeeds. Report that operation's
    # result without a second authority lookup or a business-input scan.
    $result=switch ($Operation) {
        'Resume' { @{code='RESUMED';status='ACTIVE';ownership='bound to current session'} }
        'Suspend' { @{code='SUSPENDED';status='PAUSED';ownership='released'} }
        'Cancel' { @{code='CANCELLED';status='CANCELLED';ownership='released'} }
        'Complete' { @{code='COMPLETED';status='DONE';ownership='released'} }
    }
    Write-Output "TASK_$($result.code):$Feature/$TaskId tier=$Tier status=$($result.status); ownership $($result.ownership)"
}

function Format-AiSopSingleLineText {
    param([AllowNull()][string]$Text)
    if ($null -eq $Text) { return '' }
    return ([regex]::Replace($Text, '[\p{Cc}\p{Zl}\p{Zp}]+', ' ')).Trim()
}

function Write-AiSopVcsDeliveryAdvisory {
    param([string]$WorkspacePath)
    if ([string]::IsNullOrWhiteSpace($WorkspacePath)) { return }
    try {
        $policy = Get-AiSopEffectiveProjectPolicy -WorkspaceRoot $WorkspacePath
        $invalidSources = if ($null -ne $policy -and $policy.PSObject.Properties['invalidSources']) { @($policy.invalidSources) } else { @() }
        if ($invalidSources.Count -gt 0) {
            $layerDetails = @($invalidSources | ForEach-Object {
                $layerLabel = Format-AiSopSingleLineText ([string]$_.layer)
                $errLabel = Format-AiSopSingleLineText ([string]$_.error)
                if ([string]::IsNullOrWhiteSpace($errLabel)) { $layerLabel } else { "${layerLabel}: $errLabel" }
            }) -join '; '
            Write-Output "NEXT_VCS_DELIVERY_ADVISORY: policy file failed to parse ($layerDetails); treat all targets as manual (do not commit/push) and run ./ai-sop.ps1 Doctor."
            return
        }
        $vcs = $policy.vcsDeliveryPolicy
        if ($null -eq $vcs) { return }

        $rawMode = [string]$vcs.collaborationMode
        $rawHostCode = [string]$vcs.hostCode
        $rawAiWorkspace = [string]$vcs.aiWorkspace
        $rawAiSpecs = [string]$vcs.aiSpecs

        $mode = Format-AiSopSingleLineText $rawMode
        $hostCode = Format-AiSopSingleLineText $rawHostCode
        $aiWorkspace = Format-AiSopSingleLineText $rawAiWorkspace
        $aiSpecs = Format-AiSopSingleLineText $rawAiSpecs

        $isSvn = Test-Path -LiteralPath (Join-Path $WorkspacePath '.svn')
        $vcsSources = if ($policy.PSObject.Properties['vcsDeliveryPolicySources']) { @($policy.vcsDeliveryPolicySources) } else { @() }
        $sourceNote = if ($vcsSources.Count -eq 0) { ' (source=default)' } else { '' }

        $isTeamMode = $rawMode -cin @('team-reviewed', 'Team')
        $isSoloMode = $rawMode -cin @('solo-unreviewed', 'Solo')
        $hasStandaloneWsGit = Test-Path -LiteralPath (Join-Path $WorkspacePath '.ai-workspace/.git')
        $specsRelRoot = if (Get-Command Get-AiSopSpecsRelativeRoot -ErrorAction SilentlyContinue) {
            Get-AiSopSpecsRelativeRoot -WorkspaceRoot $WorkspacePath
        } elseif (Test-Path -LiteralPath (Join-Path $WorkspacePath '.ai-specs') -PathType Container) {
            '.ai-specs'
        } elseif (Test-Path -LiteralPath (Join-Path $WorkspacePath '.ai-workspace/specs') -PathType Container) {
            '.ai-workspace/specs'
        } else {
            '.ai-specs'
        }
        $hasStandaloneSpecsGit = (Test-Path -LiteralPath (Join-Path $WorkspacePath '.ai-specs/.git')) -or (Test-Path -LiteralPath (Join-Path $WorkspacePath "$specsRelRoot/.git"))

        $autoPush = [Collections.Generic.List[string]]::new()
        $localCommit = [Collections.Generic.List[string]]::new()
        $manual = [Collections.Generic.List[string]]::new()
        $sharedFollowsHost = [Collections.Generic.List[string]]::new()
        $notes = [Collections.Generic.List[string]]::new()

        if (-not $isTeamMode -and -not $isSoloMode) {
            $notes.Add("invalid policy for collaborationMode='$mode' (treat as manual, do not commit/push; run Doctor)")
        }

        foreach ($entry in @(
            @{ Name = 'hostCode'; Raw = $rawHostCode; Safe = $hostCode },
            @{ Name = 'aiWorkspace'; Raw = $rawAiWorkspace; Safe = $aiWorkspace },
            @{ Name = 'aiSpecs'; Raw = $rawAiSpecs; Safe = $aiSpecs }
        )) {
            if ($entry.Name -ceq 'hostCode') {
                $hostValid = $entry.Raw -cin @('auto-push', 'local-commit-only', 'manual')
                if (-not $hostValid) {
                    $notes.Add("invalid policy for hostCode='$($entry.Safe)' (treat as manual, do not commit/push; run Doctor)")
                    if ($isSvn) {
                        $notes.Add('hostCode is SVN (never run svn commit)')
                    }
                    continue
                }
                if ($isSvn) {
                    $notes.Add('hostCode is SVN (never run svn commit)')
                    continue
                }
                if (-not $isTeamMode -and -not $isSoloMode -and $entry.Raw -cin @('auto-push', 'local-commit-only')) {
                    $notes.Add('hostCode held back due to invalid collaborationMode (do not commit/push; run Doctor)')
                    continue
                }
                switch -CaseSensitive ($entry.Raw) {
                    'auto-push' { $autoPush.Add('hostCode') }
                    'local-commit-only' { $localCommit.Add('hostCode') }
                    'manual' { $manual.Add('hostCode') }
                }
                continue
            }

            $isWs = $entry.Name -ceq 'aiWorkspace'
            $hasStandaloneGit = if ($isWs) { $hasStandaloneWsGit } else { $hasStandaloneSpecsGit }
            $repoRelPath = if ($isWs) { '.ai-workspace/.git' } else { "$specsRelRoot/.git" }

            switch -CaseSensitive ($entry.Raw) {
                { $_ -cin @('auto-push', 'local-commit-only') } {
                    if ($isSoloMode) {
                        $notes.Add("policy conflict: collaborationMode=$mode conflicts with $($entry.Name)=$($entry.Safe) (do not commit/push; run Doctor)")
                    } elseif (-not $isTeamMode) {
                        $notes.Add("$($entry.Name) held back due to invalid collaborationMode (do not commit/push; run Doctor)")
                    } elseif (-not $hasStandaloneGit) {
                        $notes.Add("$($entry.Name) has no standalone $repoRelPath repo yet (do not commit/push via hostCode; run Doctor)")
                    } elseif ($entry.Raw -ceq 'auto-push') {
                        $autoPush.Add($entry.Name)
                    } else {
                        $localCommit.Add($entry.Name)
                    }
                }
                'manual' {
                    $manual.Add($entry.Name)
                    if ($isSoloMode) {
                        $notes.Add("policy conflict: collaborationMode=$mode expects shared-repo/solo-unreviewed for $($entry.Name)=manual (run Doctor)")
                    }
                }
                { $_ -cin @('shared-repo', 'solo-unreviewed') } {
                    if ($isTeamMode) {
                        $notes.Add("policy conflict: collaborationMode=$mode conflicts with $($entry.Name)=$($entry.Safe) (do not commit/push; run Doctor)")
                    } elseif (-not $isSoloMode) {
                        $notes.Add("$($entry.Name) held back due to invalid collaborationMode (do not commit/push; run Doctor)")
                    } elseif ($hasStandaloneGit) {
                        $notes.Add("layout conflict: $($entry.Name)=$($entry.Safe) cannot coexist with standalone $repoRelPath (do not commit/push; run Doctor)")
                    } else {
                        $sharedFollowsHost.Add($entry.Name)
                    }
                }
                default {
                    $notes.Add("invalid policy for $($entry.Name)='$($entry.Safe)' (treat as manual, do not commit/push; run Doctor)")
                }
            }
        }

        if ($isSoloMode) {
            if ($hasStandaloneWsGit -and $rawAiWorkspace -cnotin @('shared-repo', 'solo-unreviewed')) {
                $notes.Add("layout conflict: collaborationMode=$mode cannot coexist with standalone .ai-workspace/.git (run Doctor)")
            }
            if ($hasStandaloneSpecsGit -and $rawAiSpecs -cnotin @('shared-repo', 'solo-unreviewed')) {
                $notes.Add("layout conflict: collaborationMode=$mode cannot coexist with standalone $specsRelRoot/.git (run Doctor)")
            }
        }

        $actions = [Collections.Generic.List[string]]::new()
        if ($autoPush.Count -gt 0) {
            $actions.Add("commit & push [$($autoPush -join ', ')]")
        }
        if ($localCommit.Count -gt 0) {
            $actions.Add("local commit only, no push [$($localCommit -join ', ')]")
        }
        if ($manual.Count -gt 0) {
            $actions.Add("no commit/push [$($manual -join ', ')]")
        }
        if ($sharedFollowsHost.Count -gt 0) {
            $verb = if ($sharedFollowsHost.Count -eq 1) { 'follows' } else { 'follow' }
            $svnSharedNote = if ($isSvn) { ' (SVN: do not run svn commit)' } else { '' }
            $actions.Add("shared-repo [$($sharedFollowsHost -join ', ')] $verb hostCode$svnSharedNote")
        }
        foreach ($n in $notes) {
            $actions.Add($n)
        }

        $actionSuffix = if ($actions.Count -gt 0) { " — action: $($actions -join '; ')" } else { '' }
        Write-Output "NEXT_VCS_DELIVERY: collaborationMode=$mode, hostCode=$hostCode, aiWorkspace=$aiWorkspace, aiSpecs=$aiSpecs$sourceNote$actionSuffix"
    } catch {
        $safeErr = Format-AiSopSingleLineText ([string]$_.Exception.Message)
        Write-Output "NEXT_VCS_DELIVERY_ADVISORY: unable to inspect vcsDeliveryPolicy ($safeErr)."
    }
}

function Get-AiSopRunInputDiagnostics {
    param($Before, $After)
    # Use the snapshots already captured by Run; never rescan for presentation.
    if ($Before.digest -ceq $After.digest) { return }
    if ($Before.algorithm -cne $After.algorithm -or [string]$Before.policyDigest -cne [string]$After.policyDigest) {
        'INPUT_POLICY_CHANGED_DURING_RUN: input selection policy or fingerprint algorithm changed'
    }
    $changed=@(Get-AiSopChangedInputs $Before $After)
    foreach ($path in @($changed | Select-Object -First 20)) {
        $kind=if (-not $Before.files.ContainsKey($path)) { 'ADDED' } elseif (-not $After.files.ContainsKey($path)) { 'DELETED' } else { 'MODIFIED' }
        "INPUT_FILE_CHANGED:${kind}:$($path | ConvertTo-Json -Compress)"
    }
    if ($changed.Count -gt 20) { "INPUT_CHANGES_TRUNCATED: showing 20 of $($changed.Count) changed paths" }
    if (-not $changed.Count) { 'INPUT_DIGEST_CHANGED_DURING_RUN: no file-content differences; inspect input policy/algorithm' }
}

function Write-AiSopTaskStartSummary {
    param($Task)
    $origin=$Task.startInputs
    if ($origin.status -eq 'CAPTURED') {
        Write-Output "TASK_START_INPUTS: CAPTURED mode=$($origin.mode); original inputs saved. T3/T4 scope and applicability still require their policy checks."
    } else {
        $reason=if ($origin.reason) { [string]$origin.reason } else { 'No complete Start snapshot recorded' }
        $reason=$reason | ConvertTo-Json -Compress
        Write-Output "TASK_START_INPUTS: UNAVAILABLE reason=$reason; normal T1/T2 verification remains available. T3/T4 upgrade and NOT_APPLICABLE require the original Start snapshot; a future task can use Start -CaptureBaseline before edits."
    }
}

function Write-AiSopTaskTierSummary {
    param($Task)
    # 只使用成功事务后读到的任务记录，不为展示扫描业务输入或重新判定档位。
    $source=if ($Task.tierSelection) { [string]$Task.tierSelection.source } else { 'LEGACY_UNRECORDED' }
    $history=@($Task.tierHistory | Where-Object { $null -ne $_ })
    if ($history.Count -and $history[-1].to -ceq $Task.tier) { $source='USER_REQUEST_CHANGE' }
    $requirements=switch ($Task.tier) {
        'T1' { '先急交付完成修改及适用的编译检查；非免同步，凡影响文档/用例/已有验收资产且当次未同步须记 AddFollowUp 事后补齐。T1 仍受任务归属保护。' }
        'T2' { '先做轻量改前探查，完成修改，同步受影响的文档和用例及宿主已有验收资产（已有才同步），执行适用的编译及相关测试；无需更新时说明依据。' }
        'T3' { '执行纯底座/复杂重构完整流程，保留需求与设计批准、独立审核及完整交付门禁（触及已有业务模块时同步其已有验收资产）。' }
        'T4' { '执行业务 0→1 完整流程并强校验宿主声明的 T4 必过验收批次（tierGates.T4.requiredBatches），保留需求与设计批准、独立审核及完整交付门禁。' }
        default { throw 'TASK_TIER_INVALID' }
    }
    Write-Output "TASK_TIER: $($Task.tier) source=$source; $requirements"
}

function Get-AiSopUnmappedT4RequiredBatches {
    param([hashtable]$ConfigResult)
    if (-not $ConfigResult -or $ConfigResult.status -ne 'OK' -or -not $ConfigResult.requiredBatches.Count) { return @() }
    $declaredBatches = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    if ($ConfigResult.config.commands -is [Collections.IDictionary]) {
        foreach ($profileName in $ConfigResult.config.commands.Keys) {
            $cmd = $ConfigResult.config.commands[$profileName]
            $effectiveBatch = if ($cmd.batch) { [string]$cmd.batch } else { [string]$profileName }
            [void]$declaredBatches.Add($effectiveBatch)
        }
    }
    return @($ConfigResult.requiredBatches | Where-Object { -not $declaredBatches.Contains([string]$_) })
}

function Write-AiSopT4HostGateAdvisory {
    param($Task, [string]$WorkspacePath)
    if ($Task.tier -cne 'T4' -or [string]::IsNullOrWhiteSpace($WorkspacePath)) { return }
    try {
        $cfg = Get-AiSopVerificationCommandsConfig $WorkspacePath
        if ($cfg.status -eq 'PATH_ESCAPE') {
            Write-Output 'T4_HOST_GATES_ADVISORY: verification-commands.json path escapes workspace; Complete will fail closed.'
            return
        }
        if ($cfg.status -eq 'MISSING') {
            Write-Output 'T4_HOST_GATES_ADVISORY: T4_HOST_GATES_UNCONFIGURED (.ai-workspace/context/verification-commands.json missing; configure tierGates.T4.requiredBatches before Task Complete).'
            return
        }
        if ($cfg.status -eq 'INVALID') {
            Write-Output 'T4_HOST_GATES_ADVISORY: T4_HOST_GATES_INVALID (.ai-workspace/context/verification-commands.json failed schema validation).'
            return
        }
        if (-not $cfg.requiredBatches.Count) {
            Write-Output 'T4_HOST_GATES_ADVISORY: T4_HOST_GATES_UNCONFIGURED (tierGates.T4.requiredBatches missing or empty in verification-commands.json; Task Complete will fail closed).'
            return
        }
        Write-Output ("T4_HOST_GATES: CONFIGURED requiredBatches=" + ($cfg.requiredBatches -join ','))
        foreach ($reqBatch in @(Get-AiSopUnmappedT4RequiredBatches $cfg)) {
            Write-Output "T4_HOST_GATES_HINT: required batch '$reqBatch' does not match any commands.*.batch in verification-commands.json (ignore if invoked via ad-hoc Task Run -Batch '$reqBatch'; avoid confusing profile key names with batch names)."
        }
    } catch {
        Write-Output "T4_HOST_GATES_ADVISORY: unable to inspect verification-commands.json ($($_.Exception.Message))."
    }
}

function Write-AiSopTaskStatus {
    param($Items, [string]$WorkspacePath, [string]$Operation, [string]$Format, [string[]]$Warnings)
    if ($Format -eq 'Json') {
        # Exactly one JSON document; tasks is always an array (including zero).
        [ordered]@{ schemaVersion='1.0'; operation=$Operation; workspace=$WorkspacePath; tasks=@($Items); warnings=@($Warnings) } | ConvertTo-Json -Depth 20
    } elseif ($Format -eq 'JsonLines') {
        foreach ($item in $Items) { $item | ConvertTo-Json -Depth 20 -Compress }
        foreach ($warning in $Warnings) { Write-Warning $warning }
    } else {
        Write-Output "$Operation — $WorkspacePath"
        if (-not $Items.Count) { Write-Output 'No unfinished tasks or pending follow-ups. Use -IncludeHistory to inspect completed work.' }
        foreach ($item in $Items) {
            Write-Output "[$($item.status)] $($item.feature)/$($item.taskId) $($item.tier) — $($item.objective)"
            Write-Output "  owner=$($item.ownerStatus) session=$($item.sessionStatus) evidence=$($item.verification)"
            if ($item.executionDelegation) { Write-Output "  delegation=$($item.executionDelegation.status) child=$($item.executionDelegation.sessionKey) expires=$($item.executionDelegation.expiresAt)" }
            if ($item.executionLocation) { Write-Output "  execution=$($item.executionLocality) $($item.executionLocation.machine):$($item.executionLocation.workspace) (synced observation, not permission)" }
            if ($item.status -in @('DONE','CANCELLED')) {
                if ($item.verificationScope -eq 'CURRENT_INPUTS') { Write-Output '  history: explicit current-input recheck; terminal task status is unchanged' }
                else { Write-Output '  history: recorded terminal status retained; current inputs not rechecked; follow-ups remain non-blocking' }
            }
            if ($item.startInputs.status -eq 'UNAVAILABLE') { Write-Output '  start inputs: UNAVAILABLE; normal tier verification remains available; no post-change baseline adoption' }
            if ($item.nextAction) { Write-Output "  checkpoint: $($item.nextAction)" }
            Write-Output "  next: $($item.suggestedAction)"
            foreach ($run in $item.runs) {
                $limit=if ($null -eq $run.timeoutSeconds) { 'UNKNOWN (older record)' } elseif ($run.timeoutSeconds -eq 0) { 'unlimited' } else { "$($run.timeoutSeconds)s" }
                $elapsed=if ($null -eq $run.elapsedSeconds) { 'UNKNOWN' } else { "$($run.elapsedSeconds)s" }
                Write-Output "  run: $($run.kind)/$($run.batch) $($run.activity) elapsed=$elapsed limit=$limit pending=$($run.pendingStatus)/$($run.pendingOutcome)"
                Write-Output "    log=$($run.logFile) status=$($run.logStatus) bytes=$($run.logBytes) updated=$($run.logUpdatedAt)"
                if ($run.logTail.Count) {
                    Write-Output "    log tail (observed output, truncated=$($run.tailTruncated)):"
                    foreach ($line in $run.logTail) { Write-Output "      $line" }
                }
                foreach ($diagnostic in $run.diagnostics) { Write-Output "    ! $diagnostic" }
            }
            foreach ($failed in $item.failedVerifications) { Write-Output "  failed verification: $($failed.kind)/$($failed.batch) exit=$($failed.exitCode) $($failed.outcome)" }
            foreach ($followUp in $item.pendingFollowUps) { Write-Output "  follow-up (non-blocking): $($followUp.id) $($followUp.summary)" }
            foreach ($diagnostic in @($item.diagnostics) + @($item.diagnostic) | Where-Object { $_ }) { Write-Output "  ! $diagnostic" }
        }
        foreach ($warning in $Warnings) { Write-Output "! $warning" }
    }
}
