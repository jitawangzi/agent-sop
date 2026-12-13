#requires -Version 7.0

# Persistent PREPARED/COMMITTED coordinator shared by Owner, session, and grant
# operations. Journals contain only canonical state snapshots and hashes.

$script:WorkflowClaudeRoot = Split-Path -Parent $PSScriptRoot
$script:WorkflowTransactionSchemaPath = Join-Path (
    $script:WorkflowClaudeRoot
) "schemas\workflow-transaction.schema.json"
$script:WorkflowStateSchemaPaths = @{
    FINDING = Join-Path $script:WorkflowClaudeRoot "schemas/finding.schema.json"
    TASK = Join-Path $script:WorkflowClaudeRoot "schemas/workflow-task.schema.json"
    SESSION = Join-Path $script:WorkflowClaudeRoot "schemas\workflow-session.schema.json"
    OWNER = Join-Path $script:WorkflowClaudeRoot "schemas\workflow-owner.schema.json"
    COMMAND_GRANT = Join-Path (
        $script:WorkflowClaudeRoot
    ) "schemas\workflow-command-grant.schema.json"
}
$script:WorkflowUtf8NoBom = [System.Text.UTF8Encoding]::new($false)
$script:AiSopLastIndeterminateJournalPath = ""
$script:AiSopForceUnixLockSemantics = $false
$script:WorkflowPathIdentityScriptPath = Join-Path $PSScriptRoot "path-identity.ps1"
if (-not (Get-Command Resolve-PhysicalPathIdentity -ErrorAction SilentlyContinue)) {
    . $script:WorkflowPathIdentityScriptPath
}
$script:WorkflowWorkspaceIdentityScriptPath = Join-Path $PSScriptRoot "workspace-identity.ps1"
if (-not (Get-Command Get-AiSopWorkspaceScopeHash -ErrorAction SilentlyContinue)) {
    . $script:WorkflowWorkspaceIdentityScriptPath
}

. (Join-Path $PSScriptRoot 'atomic-file.ps1')

function ConvertFrom-AiSopWorkflowJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Json,

        [switch]$AsHashtable
    )

    $parameters = @{
        InputObject = $Json
        Depth = 100
    }
    if ($AsHashtable) {
        $parameters.AsHashtable = $true
    }
    if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey("DateKind")) {
        $parameters.DateKind = "String"
    }
    return ConvertFrom-Json @parameters
}

function Get-AiSopWorkflowSha256 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Value
    )

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Value)
    $hash = [System.Security.Cryptography.SHA256]::HashData($bytes)
    return ([System.BitConverter]::ToString($hash) -replace "-", "").ToLowerInvariant()
}

function ConvertTo-AiSopWorkflowCanonicalValue {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) {
        return $null
    }
    if ($Value -is [string] -or $Value -is [System.ValueType]) {
        return $Value
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $result = [ordered]@{}
        foreach ($key in @(
            $Value.Keys | ForEach-Object { [string]$_ } | Sort-Object
        )) {
            $result[$key] = ConvertTo-AiSopWorkflowCanonicalValue $Value[$key]
        }
        return $result
    }
    if (
        $Value -is [System.Collections.IEnumerable] -and
        $Value -isnot [string]
    ) {
        $items = @(
            foreach ($item in $Value) {
                ConvertTo-AiSopWorkflowCanonicalValue $item
            }
        )
        Write-Output -NoEnumerate $items
        return
    }
    if ($Value -is [pscustomobject]) {
        $result = [ordered]@{}
        foreach ($property in @($Value.PSObject.Properties.Name | Sort-Object)) {
            $result[$property] = ConvertTo-AiSopWorkflowCanonicalValue (
                $Value.$property
            )
        }
        return $result
    }
    return $Value
}

function ConvertTo-AiSopWorkflowCanonicalJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowNull()]
        [object]$Value
    )

    return (
        ConvertTo-AiSopWorkflowCanonicalValue $Value |
            ConvertTo-Json -Compress -Depth 100
    )
}

function Assert-AiSopWorkflowDeadline {
    param([Nullable[DateTimeOffset]]$DeadlineUtc)

    $observedUtc = [DateTimeOffset]::UtcNow
    if (
        $null -ne $DeadlineUtc -and
        $observedUtc -ge ([DateTimeOffset]$DeadlineUtc)
    ) {
        # 保留实际截止时间及调用位置，不改变错误码或时间预算。
        try { [Console]::Error.WriteLine(("WORKFLOW_DEADLINE_DIAGNOSTIC: deadline={0:o} observed={1:o} stack={2}" -f ([DateTimeOffset]$DeadlineUtc),$observedUtc,((Get-PSCallStack | Select-Object -First 5 | ForEach-Object { "$($_.FunctionName):$($_.ScriptLineNumber)" }) -join '>'))) } catch { # 诊断失败不能覆盖原错误。
        }
        throw "WORKFLOW_DEADLINE_EXCEEDED"
    }
}

function Get-AiSopWorkflowRemainingMilliseconds {
    param(
        [Nullable[DateTimeOffset]]$DeadlineUtc,
        [int]$DefaultMilliseconds = 750
    )

    if ($null -eq $DeadlineUtc) {
        $envMs = if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_WORKFLOW_TRANSACTION_DEADLINE_MS)) { [string]$env:AI_SOP_WORKFLOW_TRANSACTION_DEADLINE_MS } else { [string]$env:SERVER_NEW_WORKFLOW_TRANSACTION_DEADLINE_MS }
        if (
            -not [string]::IsNullOrWhiteSpace($envMs) -and
            [int]::TryParse($envMs, [ref]$envMs)
        ) {
            $DefaultMilliseconds = [int]$envMs
        }
        return [int64]$DefaultMilliseconds
    }
    $remaining = (
        ([DateTimeOffset]$DeadlineUtc) - [DateTimeOffset]::UtcNow
    ).TotalMilliseconds
    return [int64][Math]::Max(0, [Math]::Floor($remaining))
}

function Get-AiSopWorkflowBaseAppDataRoot {
    if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_REGISTRY_ROOT)) {
        return [System.IO.Path]::GetFullPath($env:AI_SOP_REGISTRY_ROOT)
    }
    
    $basePath = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::LocalApplicationData)
    if ([string]::IsNullOrWhiteSpace($basePath)) {
        $userProfile = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::UserProfile)
        if ([string]::IsNullOrWhiteSpace($userProfile)) {
            $userProfile = $env:HOME
        }
        $basePath = Join-Path $userProfile ".local/share"
    }
    return Join-Path $basePath "AIWorkflow"
}

function Get-AiSopWorkspaceScopeKey {
    param([string]$WorkspacePath = $null)
    try {
        $p = if (-not [string]::IsNullOrWhiteSpace($WorkspacePath)) {
            $WorkspacePath
        } else {
            (Get-Location).Path
        }
        return Get-AiSopWorkspaceScopeHash -WorkspacePath $p -Length 12
    } catch {
        return "default"
    }
}

function Test-AiSopShouldUnlinkLockFile {
    # POSIX flock is inode-based. Unlinking a lock file after Dispose lets a
    # waiter hold inode N while a new OpenOrCreate gets inode N+1 — mutex breaks.
    # Windows 解锁后删除同样会与重开竞争，产生 AccessDenied；各平台均保留空文件。
    return $false
}

function Remove-AiSopWorkflowLockFile {
    param([string]$LockPath)

    if ([string]::IsNullOrWhiteSpace($LockPath)) {
        return
    }
    if (-not (Test-AiSopShouldUnlinkLockFile)) {
        return
    }
    try {
        [System.IO.File]::Delete($LockPath)
    } catch {
        # Empty lock files are not authorization state.
    }
}

function Set-AiSopLastIndeterminateJournalPath {
    param([string]$JournalPath)
    $script:AiSopLastIndeterminateJournalPath = [string]$JournalPath
}

function Get-AiSopLastIndeterminateJournalPath {
    return [string]$script:AiSopLastIndeterminateJournalPath
}

function Throw-AiSopWorkflowTransactionIndeterminate {
    param([string]$JournalPath = "")
    if (-not [string]::IsNullOrWhiteSpace($JournalPath)) {
        Set-AiSopLastIndeterminateJournalPath -JournalPath $JournalPath
    }
    throw "WORKFLOW_TRANSACTION_INDETERMINATE"
}

function Get-AiSopWorkflowTransactionRegistryRoot {
    param([string]$WorkspacePath = $null)

    if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_TRANSACTION_REGISTRY)) {
        return [System.IO.Path]::GetFullPath($env:AI_SOP_TRANSACTION_REGISTRY)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_WORKFLOW_TRANSACTION_REGISTRY)) {
        return [System.IO.Path]::GetFullPath($env:AI_SOP_WORKFLOW_TRANSACTION_REGISTRY)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:SERVER_NEW_WORKFLOW_TRANSACTION_REGISTRY)) {
        return [System.IO.Path]::GetFullPath($env:SERVER_NEW_WORKFLOW_TRANSACTION_REGISTRY)
    }
    $scope = Get-AiSopWorkspaceScopeKey -WorkspacePath $WorkspacePath
    return Join-Path (Get-AiSopWorkflowBaseAppDataRoot) "Transactions/$scope"
}

function Get-AiSopStuckTransactionJournals {
    param([string]$WorkspacePath = $null)

    $txRoot = Get-AiSopWorkflowTransactionRegistryRoot -WorkspacePath $WorkspacePath
    if (-not (Test-Path -LiteralPath $txRoot -PathType Container)) {
        return @()
    }
    return @(Get-ChildItem -LiteralPath $txRoot -Filter "*.json" -File)
}

function Get-AiSopWorkflowSessionRegistryRoot {
    param([string]$WorkspacePath = $null)

    if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_SESSION_REGISTRY)) {
        return [System.IO.Path]::GetFullPath($env:AI_SOP_SESSION_REGISTRY)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_WORKFLOW_SESSION_REGISTRY)) {
        return [System.IO.Path]::GetFullPath($env:AI_SOP_WORKFLOW_SESSION_REGISTRY)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:SERVER_NEW_WORKFLOW_SESSION_REGISTRY)) {
        return [System.IO.Path]::GetFullPath($env:SERVER_NEW_WORKFLOW_SESSION_REGISTRY)
    }
    $scope = Get-AiSopWorkspaceScopeKey -WorkspacePath $WorkspacePath
    return Join-Path (Get-AiSopWorkflowBaseAppDataRoot) "Sessions/$scope"
}

function Get-AiSopWorkflowCommandGrantRegistryRoot {
    param([string]$WorkspacePath = $null)

    if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_COMMAND_GRANT_REGISTRY)) {
        return [System.IO.Path]::GetFullPath($env:AI_SOP_COMMAND_GRANT_REGISTRY)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_WORKFLOW_COMMAND_GRANT_REGISTRY)) {
        return [System.IO.Path]::GetFullPath($env:AI_SOP_WORKFLOW_COMMAND_GRANT_REGISTRY)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:SERVER_NEW_WORKFLOW_COMMAND_GRANT_REGISTRY)) {
        return [System.IO.Path]::GetFullPath($env:SERVER_NEW_WORKFLOW_COMMAND_GRANT_REGISTRY)
    }
    $scope = Get-AiSopWorkspaceScopeKey -WorkspacePath $WorkspacePath
    return Join-Path (Get-AiSopWorkflowBaseAppDataRoot) "CommandGrants/$scope"
}

function Get-AiSopWorkflowOwnerRegistryRoot {
    param([string]$WorkspacePath = $null)

    if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_OWNER_REGISTRY)) {
        return [System.IO.Path]::GetFullPath($env:AI_SOP_OWNER_REGISTRY)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_WORKFLOW_REGISTRY)) {
        return [System.IO.Path]::GetFullPath($env:AI_SOP_WORKFLOW_REGISTRY)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:SERVER_NEW_WORKFLOW_REGISTRY)) {
        return [System.IO.Path]::GetFullPath($env:SERVER_NEW_WORKFLOW_REGISTRY)
    }
    $scope = Get-AiSopWorkspaceScopeKey -WorkspacePath $WorkspacePath
    return Join-Path (Get-AiSopWorkflowBaseAppDataRoot) "Owners/$scope"
}

function Get-AiSopWorkflowSchemaPath {
    param(
        [ValidateSet("SESSION", "OWNER", "COMMAND_GRANT", "TASK", "FINDING")]
        [string]$SchemaId
    )

    $path = [string]$script:WorkflowStateSchemaPaths[$SchemaId]
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "WORKFLOW_SCHEMA_INVALID"
    }
    return $path
}

function Assert-AiSopWorkflowJsonSchema {
    param(
        [string]$Json,
        [ValidateSet("SESSION", "OWNER", "COMMAND_GRANT", "TASK", "FINDING", "TRANSACTION")]
        [string]$SchemaId
    )

    $schemaPath = if ($SchemaId -eq "TRANSACTION") {
        $script:WorkflowTransactionSchemaPath
    } else {
        Get-AiSopWorkflowSchemaPath $SchemaId
    }
    try {
        if (
            $SchemaId -eq "COMMAND_GRANT" -and
            $null -ne (
                Get-Command `
                    Assert-AiSopWorkflowCommandGrantIndex `
                    -ErrorAction SilentlyContinue
            )
        ) {
            $candidate = ConvertFrom-AiSopWorkflowJson `
                -Json $Json `
                -AsHashtable
            if (
                $candidate -is [System.Collections.IDictionary] -and
                $candidate.Contains("indexKind")
            ) {
                Assert-AiSopWorkflowCommandGrantIndex `
                    -Index $candidate `
                    -ExpectedKind ([string]$candidate.indexKind) `
                    -ExpectedIntentSha256 ([string]$candidate.intentSha256) `
                    -ExpectedSessionKey ([string]$candidate.sessionKey) `
                    -ExpectedSessionEpochId ([string]$candidate.sessionEpochId)
                return
            }
        }
        if (
            -not (
                $Json |
                    Test-Json -SchemaFile $schemaPath -ErrorAction SilentlyContinue
            )
        ) {
            throw "WORKFLOW_SCHEMA_INVALID:$SchemaId"
        }
    } catch {
        if ($_.Exception.Message -like "WORKFLOW_SCHEMA_INVALID:*") {
            throw
        }
        throw "WORKFLOW_SCHEMA_INVALID:$SchemaId"
    }
}

function Read-AiSopWorkflowText {
    param([string]$Path)
    $stream=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,([IO.FileShare]::Read -bor [IO.FileShare]::Delete))
    $reader=$null
    try {$reader=[IO.StreamReader]::new($stream);return $reader.ReadToEnd()}
    finally {if($reader){$reader.Dispose()}else{$stream.Dispose()}}
}

function Write-AiSopWorkflowTextAtomic {
    param([string]$Path, [string]$Text)
    $temporaryPath = ''
    $published = $false
    try {
        [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path)) | Out-Null
        $temporaryPath = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
        [IO.File]::WriteAllText($temporaryPath, $Text, $script:WorkflowUtf8NoBom)
        Move-AiSopWorkflowFileAtomic -Source $temporaryPath -Target $Path
        $published = $true
    } catch {
        $cause=$_.Exception.GetBaseException()
        try {[Console]::Error.WriteLine(("WORKFLOW_ATOMIC_WRITE_DIAGNOSTIC: type={0} hresult=0x{1:X8} detail={2}" -f $cause.GetType().FullName,$cause.HResult,$cause.Message))}catch{}
        try {[Console]::Error.WriteLine("WORKFLOW_ATOMIC_WRITE_RECOVERY: target=$Path temporary=$temporaryPath")}catch{}
        throw 'WORKFLOW_REGISTRY_IO_ERROR'
    } finally {
        # Failed publication preserves the old target and the candidate for diagnosis.
        # Only confirmed success permits cleanup; there is no delete/replace gap.
        if ($published -and [IO.File]::Exists($temporaryPath)) {
            try {[IO.File]::Delete($temporaryPath)} catch { }
        }
    }
}
function Read-AiSopWorkflowCanonicalState {
    param(
        [string]$Path,
        [ValidateSet("SESSION", "OWNER", "COMMAND_GRANT", "TASK", "FINDING")]
        [string]$SchemaId
    )

    try {
        $raw = Read-AiSopWorkflowText $Path
        Assert-AiSopWorkflowJsonSchema -Json $raw -SchemaId $SchemaId
        $value = ConvertFrom-AiSopWorkflowJson -Json $raw -AsHashtable
        return ConvertTo-AiSopWorkflowCanonicalJson $value
    } catch {
        if ($_.Exception.Message -like "WORKFLOW_SCHEMA_INVALID:*") {
            throw
        }
        throw "WORKFLOW_REGISTRY_IO_ERROR"
    }
}

function New-AiSopWorkflowSnapshot {
    param(
        [bool]$Exists,
        [AllowEmptyString()]
        [string]$CanonicalJson = ""
    )

    if (-not $Exists) {
        return [ordered]@{
            exists = $false
            sha256 = ""
            canonicalJsonBase64 = ""
        }
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($CanonicalJson)
    return [ordered]@{
        exists = $true
        sha256 = Get-AiSopWorkflowSha256 $CanonicalJson
        canonicalJsonBase64 = [Convert]::ToBase64String($bytes)
    }
}

function Get-AiSopWorkflowSnapshotJson {
    param([object]$Snapshot)

    if (-not [bool]$Snapshot.exists) {
        return ""
    }
    try {
        $bytes = [Convert]::FromBase64String(
            [string]$Snapshot.canonicalJsonBase64
        )
        $json = [System.Text.Encoding]::UTF8.GetString($bytes)
    } catch {
        throw "WORKFLOW_TRANSACTION_CORRUPT"
    }
    if ((Get-AiSopWorkflowSha256 $json) -cne [string]$Snapshot.sha256) {
        throw "WORKFLOW_TRANSACTION_CORRUPT"
    }
    return $json
}

function Get-AiSopWorkflowTargetSnapshot {
    param(
        [string]$Path,
        [ValidateSet("SESSION", "OWNER", "COMMAND_GRANT", "TASK", "FINDING")]
        [string]$SchemaId
    )

    if (-not [System.IO.File]::Exists($Path)) {
        return New-AiSopWorkflowSnapshot -Exists $false
    }
    $canonical = Read-AiSopWorkflowCanonicalState `
        -Path $Path `
        -SchemaId $SchemaId
    return New-AiSopWorkflowSnapshot -Exists $true -CanonicalJson $canonical
}

function Test-AiSopWorkflowSnapshotEqual {
    param(
        [object]$Left,
        [object]$Right
    )

    return (
        [bool]$Left.exists -eq [bool]$Right.exists -and
        [string]$Left.sha256 -ceq [string]$Right.sha256 -and
        [string]$Left.canonicalJsonBase64 -ceq
            [string]$Right.canonicalJsonBase64
    )
}

function Set-AiSopWorkflowTargetSnapshot {
    param(
        [object]$Target,
        [object]$Snapshot,
        [switch]$SkipSchemaValidation
    )

    $path = [string]$Target.path
    if (-not [bool]$Snapshot.exists) {
        try {
            if ([System.IO.File]::Exists($path)) {
                [System.IO.File]::Delete($path)
            }
        } catch {
            throw "WORKFLOW_REGISTRY_IO_ERROR"
        }
        return
    }
    $json = Get-AiSopWorkflowSnapshotJson $Snapshot
    if (-not $SkipSchemaValidation) {
        Assert-AiSopWorkflowJsonSchema `
            -Json $json `
            -SchemaId ([string]$Target.schemaId)
    }
    Write-AiSopWorkflowTextAtomic -Path $path -Text $json
}

function Enter-AiSopWorkflowFileLock {
    param(
        [string]$LockPath,
        [Nullable[DateTimeOffset]]$DeadlineUtc
    )

    $localDeadline = if ($null -ne $DeadlineUtc) {
        ([DateTimeOffset]$DeadlineUtc).ToUniversalTime()
    } else {
        $defaultMs = 750
        $envMs = if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_WORKFLOW_TRANSACTION_DEADLINE_MS)) { [string]$env:AI_SOP_WORKFLOW_TRANSACTION_DEADLINE_MS } else { [string]$env:SERVER_NEW_WORKFLOW_TRANSACTION_DEADLINE_MS }
        if (
            -not [string]::IsNullOrWhiteSpace($envMs) -and
            [int]::TryParse($envMs, [ref]$envMs)
        ) {
            $defaultMs = [int]$envMs
        }
        [DateTimeOffset]::UtcNow.AddMilliseconds($defaultMs)
    }
    try {
        [System.IO.Directory]::CreateDirectory(
            [System.IO.Path]::GetDirectoryName($LockPath)
        ) | Out-Null
    } catch {
        throw "WORKFLOW_REGISTRY_IO_ERROR"
    }
    while ([DateTimeOffset]::UtcNow -lt $localDeadline) {
        try {
            return [System.IO.File]::Open(
                $LockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None
            )
        } catch [System.IO.IOException] {
            Start-Sleep -Milliseconds 10
        } catch {
            # 不把权限/其他 I/O 故障当锁争用重试，保留底层类型用于复现。
            $cause=$_.Exception.GetBaseException()
            try { [Console]::Error.WriteLine(("WORKFLOW_LOCK_OPEN_DIAGNOSTIC: type={0} hresult=0x{1:X8}" -f $cause.GetType().FullName,$cause.HResult)) } catch { # 诊断失败不能覆盖原错误。
            }
            throw "WORKFLOW_REGISTRY_IO_ERROR"
        }
    }
    throw "WORKFLOW_LOCK_TIMEOUT"
}

function Exit-AiSopWorkflowLocks {
    param([object[]]$Locks)

    for ($index = @($Locks).Count - 1; $index -ge 0; $index--) {
        $item = @($Locks)[$index]
        try {
            $item.Stream.Dispose()
        } catch {
            # Lock release is best effort after the authoritative action.
        }
        Remove-AiSopWorkflowLockFile -LockPath ([string]$item.Path)
    }
}

function Enter-AiSopWorkflowTransactionLocks {
    param(
        [string[]]$SessionKeys,
        [string]$OwnerPath,
        [object[]]$Targets,
        [Nullable[DateTimeOffset]]$DeadlineUtc,
        [string]$WorkspacePath = $null
    )

    $locks = @()
    $sessionOrder = @(
        $SessionKeys |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            ForEach-Object { $_.ToLowerInvariant() } |
            Sort-Object -Unique
    )
    try {
        foreach ($sessionKey in $sessionOrder) {
            $sessionPath = Join-Path (
                Get-AiSopWorkflowSessionRegistryRoot -WorkspacePath $WorkspacePath
            ) "$sessionKey.json"
            $lockPath = "$sessionPath.lock"
            $locks += [pscustomobject]@{
                Path = $lockPath
                Stream = Enter-AiSopWorkflowFileLock `
                    -LockPath $lockPath `
                    -DeadlineUtc $DeadlineUtc
            }
        }
        $ownerLockPath = "$OwnerPath.lock"
        $locks += [pscustomobject]@{
            Path = $ownerLockPath
            Stream = Enter-AiSopWorkflowFileLock `
                -LockPath $ownerLockPath `
                -DeadlineUtc $DeadlineUtc
        }
        foreach ($grantPath in @(
            $Targets |
                Where-Object { [string]$_.kind -eq "COMMAND_GRANT" } |
                ForEach-Object { [string]$_.path } |
                Sort-Object -Unique
        )) {
            $grantLockPath = "$grantPath.lock"
            $locks += [pscustomobject]@{
                Path = $grantLockPath
                Stream = Enter-AiSopWorkflowFileLock `
                    -LockPath $grantLockPath `
                    -DeadlineUtc $DeadlineUtc
            }
        }
        return [pscustomobject]@{
            Locks = $locks
            SessionOrder = $sessionOrder
        }
    } catch {
        Exit-AiSopWorkflowLocks $locks
        throw
    }
}

function Write-AiSopWorkflowTransactionJournal {
    param(
        [string]$JournalPath,
        [System.Collections.IDictionary]$Journal
    )

    $json = ConvertTo-AiSopWorkflowCanonicalJson $Journal
    Assert-AiSopWorkflowJsonSchema -Json $json -SchemaId TRANSACTION
    Write-AiSopWorkflowTextAtomic -Path $JournalPath -Text $json
}

function Read-AiSopWorkflowTransactionJournal {
    param([string]$JournalPath)

    try {
        $raw = Read-AiSopWorkflowText $JournalPath
    } catch {
        if ($_.Exception.GetBaseException() -is [IO.FileNotFoundException]) {
            # Retain the public code and a typed cause for the cleanup race.
            throw [IO.FileNotFoundException]::new('WORKFLOW_REGISTRY_IO_ERROR', $JournalPath)
        }
        throw "WORKFLOW_REGISTRY_IO_ERROR"
    }
    try {
        Assert-AiSopWorkflowJsonSchema -Json $raw -SchemaId TRANSACTION
        $journal = ConvertFrom-AiSopWorkflowJson -Json $raw -AsHashtable
    } catch {
        if ($_.Exception.Message -like "WORKFLOW_SCHEMA_INVALID:*") {
            throw "WORKFLOW_TRANSACTION_CORRUPT"
        }
        throw "WORKFLOW_REGISTRY_IO_ERROR"
    }
    $expectedName = [System.IO.Path]::GetFileNameWithoutExtension($JournalPath)
    if ([string]$journal.transactionId -cne $expectedName) {
        throw "WORKFLOW_TRANSACTION_CORRUPT"
    }
    $seenPaths = [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )
    foreach ($target in @($journal.targets)) {
        if ([string]$target.kind -cne [string]$target.schemaId) {
            throw "WORKFLOW_TRANSACTION_CORRUPT"
        }
        try {
            $targetPath = [System.IO.Path]::GetFullPath(
                [string]$target.path
            )
        } catch {
            throw "WORKFLOW_TRANSACTION_CORRUPT"
        }
        if (-not $seenPaths.Add($targetPath)) {
            throw "WORKFLOW_TRANSACTION_CORRUPT"
        }
    }
    return $journal
}

function Invoke-AiSopWorkflowPausePoint {
    param([string]$Point)

    $pausePoint = if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_WORKFLOW_TRANSACTION_PAUSE_POINT)) { [string]$env:AI_SOP_WORKFLOW_TRANSACTION_PAUSE_POINT } else { [string]$env:SERVER_NEW_WORKFLOW_TRANSACTION_PAUSE_POINT }
    if ($pausePoint -cne $Point) {
        return
    }
    $markerPath = if (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_WORKFLOW_TRANSACTION_PAUSE_MARKER)) { $env:AI_SOP_WORKFLOW_TRANSACTION_PAUSE_MARKER } else { $env:SERVER_NEW_WORKFLOW_TRANSACTION_PAUSE_MARKER }
    if (-not [string]::IsNullOrWhiteSpace($markerPath)) {
        [System.IO.Directory]::CreateDirectory(
            [System.IO.Path]::GetDirectoryName($markerPath)
        ) | Out-Null
        [System.IO.File]::WriteAllText(
            $markerPath,
            $Point,
            $script:WorkflowUtf8NoBom
        )
    }
    Start-Sleep -Seconds 60
}

function Resolve-AiSopWorkflowTransactionJournal {
    param(
        [string]$JournalPath,
        [Nullable[DateTimeOffset]]$DeadlineUtc,
        [string]$WorkspacePath = $null
    )

    Assert-AiSopWorkflowDeadline $DeadlineUtc
    $journal = Read-AiSopWorkflowTransactionJournal $JournalPath
    $lockResult = Enter-AiSopWorkflowTransactionLocks `
        -SessionKeys @($journal.sessionKeys) `
        -OwnerPath ([string]$journal.ownerPath) `
        -Targets @($journal.targets) `
        -DeadlineUtc $DeadlineUtc `
        -WorkspacePath $WorkspacePath
    try {
        # The live writer does not take recovery.lock. It may finish while we
        # wait for its state locks; never replay the snapshot read before them.
        try { $lockedJournal = Read-AiSopWorkflowTransactionJournal $JournalPath }
        catch {
            $cause=$_.Exception.GetBaseException()
            if ($cause -is [IO.FileNotFoundException] -and $cause.FileName -ceq $JournalPath) { return }
            throw
        }
        $beforeIdentity=$journal.Clone(); $lockedIdentity=$lockedJournal.Clone()
        foreach ($field in @('phase','committedAt')) { $beforeIdentity.Remove($field); $lockedIdentity.Remove($field) }
        if ((ConvertTo-AiSopWorkflowCanonicalJson $beforeIdentity) -cne (ConvertTo-AiSopWorkflowCanonicalJson $lockedIdentity) -or
            ($journal.phase -eq 'COMMITTED' -and $lockedJournal.phase -ne 'COMMITTED')) {
            # In particular, do not touch targets whose locks we did not take.
            throw 'WORKFLOW_TRANSACTION_CORRUPT'
        }
        $journal=$lockedJournal
        $rollForward = [string]$journal.phase -eq "COMMITTED"
        if ([string]$journal.phase -eq "PREPARED") {
            $currentStates = @()
            foreach ($target in @($journal.targets)) {
                Assert-AiSopWorkflowDeadline $DeadlineUtc
                try {
                    $current = Get-AiSopWorkflowTargetSnapshot `
                        -Path ([string]$target.path) `
                        -SchemaId ([string]$target.schemaId)
                } catch {
                    Throw-AiSopWorkflowTransactionIndeterminate -JournalPath $JournalPath
                }
                $matchesBefore = Test-AiSopWorkflowSnapshotEqual `
                    -Left $current `
                    -Right $target.before
                $matchesAfter = Test-AiSopWorkflowSnapshotEqual `
                    -Left $current `
                    -Right $target.after
                if (-not $matchesBefore -and -not $matchesAfter) {
                    Throw-AiSopWorkflowTransactionIndeterminate -JournalPath $JournalPath
                }
                $currentStates += [pscustomobject]@{
                    Before = $matchesBefore
                    After = $matchesAfter
                }
            }
            $rollForward = @(
                $currentStates | Where-Object { -not $_.After }
            ).Count -eq 0
            if ($rollForward) {
                $journal.phase = "COMMITTED"
                $journal.committedAt = [DateTimeOffset]::UtcNow.ToString("o")
                Write-AiSopWorkflowTransactionJournal `
                    -JournalPath $JournalPath `
                    -Journal $journal
            }
        }
        foreach ($target in @($journal.targets)) {
            Assert-AiSopWorkflowDeadline $DeadlineUtc
            $snapshot = if ($rollForward) {
                $target.after
            } else {
                $target.before
            }
            Set-AiSopWorkflowTargetSnapshot -Target $target -Snapshot $snapshot
        }
        foreach ($target in @($journal.targets)) {
            $expected = if ($rollForward) {
                $target.after
            } else {
                $target.before
            }
            $actual = Get-AiSopWorkflowTargetSnapshot `
                -Path ([string]$target.path) `
                -SchemaId ([string]$target.schemaId)
            if (-not (Test-AiSopWorkflowSnapshotEqual $actual $expected)) {
                Throw-AiSopWorkflowTransactionIndeterminate -JournalPath $JournalPath
            }
        }
        try {
            [System.IO.File]::Delete($JournalPath)
        } catch {
            throw "WORKFLOW_REGISTRY_IO_ERROR"
        }
        return [pscustomobject]@{
            TransactionId = [string]$journal.transactionId
            Result = if ($rollForward) { "ROLLED_FORWARD" } else { "ROLLED_BACK" }
            SessionLockOrder = @($lockResult.SessionOrder)
        }
    } finally {
        Exit-AiSopWorkflowLocks $lockResult.Locks
    }
}

function Invoke-AiSopWorkflowTransactionRecovery {
    [CmdletBinding()]
    param(
        [Nullable[DateTimeOffset]]$DeadlineUtc,
        [int64]$RemainingMilliseconds = -1,
        [string]$WorkspacePath = $null
    )

    if ($RemainingMilliseconds -eq 0) {
        throw "WORKFLOW_DEADLINE_EXCEEDED"
    }
    Assert-AiSopWorkflowDeadline $DeadlineUtc
    $root = Get-AiSopWorkflowTransactionRegistryRoot -WorkspacePath $WorkspacePath
    try {
        [System.IO.Directory]::CreateDirectory($root) | Out-Null
        $journals = @(
            [System.IO.Directory]::EnumerateFiles($root, "*.json") |
                Sort-Object
        )
    } catch {
        throw "WORKFLOW_REGISTRY_IO_ERROR"
    }
    $results = @()
    foreach ($journalPath in $journals) {
        Assert-AiSopWorkflowDeadline $DeadlineUtc
        $journalLockPath = "$journalPath.recovery.lock"
        $journalLock = Enter-AiSopWorkflowFileLock `
            -LockPath $journalLockPath `
            -DeadlineUtc $DeadlineUtc
        try {
            if ([System.IO.File]::Exists($journalPath)) {
                $resolved = Resolve-AiSopWorkflowTransactionJournal `
                    -JournalPath $journalPath `
                    -DeadlineUtc $DeadlineUtc `
                    -WorkspacePath $WorkspacePath
                if ($null -ne $resolved) { $results += $resolved }
            }
        } catch {
            $cause=$_.Exception.GetBaseException()
            # A live writer may finish and remove its journal after Exists but
            # before ReadAllText. Do not swallow other IO errors or target loss.
            if ($cause -isnot [IO.FileNotFoundException] -or $cause.FileName -cne $journalPath) { throw }
        } finally {
            $journalLock.Dispose()
            Remove-AiSopWorkflowLockFile -LockPath $journalLockPath
        }
    }
    return @($results)
}

function Invoke-AiSopWorkflowTransaction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet(
            "CLAIM",
            "BIND_SESSION",
            "REBIND_SESSION",
            "VALIDATE",
            "COMPLETE",
            "TRANSFER",
            "SUSPEND",
            "CANCEL",
            "CHECKPOINT",
            "WRITE_FINDING",
            "RECOVER"
        )]
        [string]$Operation,

        [Parameter(Mandatory)]
        [ValidatePattern("^[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9_-])?$")]
        [string]$Feature,

        [Parameter(Mandatory)]
        [string]$OwnerPath,

        [string[]]$SessionKeys = @(),

        [Parameter(Mandatory)]
        [object[]]$Targets,

        [Parameter(Mandatory)]
        [ValidatePattern("^[A-Za-z0-9._:-]+$")]
        [string]$TransactionId,

        [Nullable[DateTimeOffset]]$DeadlineUtc,

        [switch]$LocksAlreadyHeld,

        [string]$WorkspacePath = $null
    )

    Assert-AiSopWorkflowDeadline $DeadlineUtc
    if (-not $LocksAlreadyHeld) {
        Invoke-AiSopWorkflowTransactionRecovery `
            -DeadlineUtc $DeadlineUtc `
            -WorkspacePath $WorkspacePath |
            Out-Null
    }
    $root = Get-AiSopWorkflowTransactionRegistryRoot -WorkspacePath $WorkspacePath
    $journalPath = Join-Path $root "$TransactionId.json"
    if ([System.IO.File]::Exists($journalPath)) {
        throw "WORKFLOW_TRANSACTION_EXISTS"
    }

    $normalizedTargets = @()
    $seenPaths = [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )
    foreach ($target in $Targets) {
        $path = [System.IO.Path]::GetFullPath([string]$target.path)
        if (-not $seenPaths.Add($path)) {
            throw "WORKFLOW_TRANSACTION_TARGET_DUPLICATE"
        }
        $kind = [string]$target.kind
        $schemaId = [string]$target.schemaId
        if (
            $kind -notin @("SESSION", "OWNER", "COMMAND_GRANT", "TASK", "FINDING") -or
            $schemaId -notin @("SESSION", "OWNER", "COMMAND_GRANT", "TASK", "FINDING") -or
            $kind -cne $schemaId
        ) {
            throw "WORKFLOW_TRANSACTION_TARGET_INVALID"
        }
        $afterValue = if ($target.afterJson -is [string]) {
            try {
                ConvertFrom-AiSopWorkflowJson `
                    -Json ([string]$target.afterJson) `
                    -AsHashtable
            } catch {
                throw "WORKFLOW_TRANSACTION_TARGET_INVALID"
            }
        } else {
            $target.afterJson
        }
        $afterJson = ConvertTo-AiSopWorkflowCanonicalJson $afterValue
        Assert-AiSopWorkflowJsonSchema -Json $afterJson -SchemaId $schemaId
        $hasExpectedBefore = if (
            $target -is [System.Collections.IDictionary]
        ) {
            $target.Contains("expectedBeforeExists")
        } else {
            $null -ne $target.PSObject.Properties["expectedBeforeExists"]
        }
        $expectedBefore = $null
        if ($hasExpectedBefore) {
            if ([bool]$target.expectedBeforeExists) {
                $expectedBeforeValue = if (
                    $target.expectedBeforeJson -is [string]
                ) {
                    try {
                        ConvertFrom-AiSopWorkflowJson `
                            -Json ([string]$target.expectedBeforeJson) `
                            -AsHashtable
                    } catch {
                        throw "WORKFLOW_TRANSACTION_TARGET_INVALID"
                    }
                } else {
                    $target.expectedBeforeJson
                }
                $expectedBeforeJson = ConvertTo-AiSopWorkflowCanonicalJson (
                    $expectedBeforeValue
                )
                $expectedBefore = New-AiSopWorkflowSnapshot `
                    -Exists $true `
                    -CanonicalJson $expectedBeforeJson
            } else {
                $expectedBefore = New-AiSopWorkflowSnapshot -Exists $false
            }
        }
        $normalizedTargets += [pscustomobject][ordered]@{
            path = $path
            kind = $kind
            schemaId = $schemaId
            afterJson = $afterJson
            hasExpectedBefore = $hasExpectedBefore
            expectedBefore = $expectedBefore
        }
    }
    if ($normalizedTargets.Count -eq 0) {
        throw "WORKFLOW_TRANSACTION_TARGET_INVALID"
    }

    $lockResult = if ($LocksAlreadyHeld) {
        [pscustomobject]@{
            Locks = @()
            SessionOrder = @($SessionKeys | Sort-Object -Unique)
        }
    } else {
        Enter-AiSopWorkflowTransactionLocks `
            -SessionKeys $SessionKeys `
            -OwnerPath ([System.IO.Path]::GetFullPath($OwnerPath)) `
            -Targets $normalizedTargets `
            -DeadlineUtc $DeadlineUtc `
            -WorkspacePath $WorkspacePath
    }
    try {
        $journalTargets = @()
        foreach ($target in $normalizedTargets) {
            Assert-AiSopWorkflowDeadline $DeadlineUtc
            $before = Get-AiSopWorkflowTargetSnapshot `
                -Path $target.path `
                -SchemaId $target.schemaId
            if (
                $target.hasExpectedBefore -and
                -not (
                    Test-AiSopWorkflowSnapshotEqual `
                        -Left $before `
                        -Right $target.expectedBefore
                )
            ) {
                throw "WORKFLOW_TRANSACTION_PRECONDITION_FAILED"
            }
            $after = New-AiSopWorkflowSnapshot `
                -Exists $true `
                -CanonicalJson $target.afterJson
            $journalTargets += [ordered]@{
                path = $target.path
                kind = $target.kind
                schemaId = $target.schemaId
                before = $before
                after = $after
            }
        }
        $journal = [ordered]@{
            schemaVersion = "1.0"
            transactionId = $TransactionId
            operation = $Operation
            phase = "PREPARED"
            feature = $Feature
            ownerPath = [System.IO.Path]::GetFullPath($OwnerPath)
            sessionKeys = @($lockResult.SessionOrder)
            targets = $journalTargets
            createdAt = [DateTimeOffset]::UtcNow.ToString("o")
            committedAt = ""
        }
        Write-AiSopWorkflowTransactionJournal `
            -JournalPath $journalPath `
            -Journal $journal
        Invoke-AiSopWorkflowPausePoint "AFTER_PREPARED"

        $index = 0
        foreach ($target in @($journal.targets)) {
            Assert-AiSopWorkflowDeadline $DeadlineUtc
            Set-AiSopWorkflowTargetSnapshot `
                -Target $target `
                -Snapshot $target.after `
                -SkipSchemaValidation
            $index++
            Invoke-AiSopWorkflowPausePoint "AFTER_TARGET_$index"
        }
        Invoke-AiSopWorkflowPausePoint "BEFORE_COMMITTED"
        $journal.phase = "COMMITTED"
        $journal.committedAt = [DateTimeOffset]::UtcNow.ToString("o")
        Write-AiSopWorkflowTransactionJournal `
            -JournalPath $journalPath `
            -Journal $journal
        Invoke-AiSopWorkflowPausePoint "AFTER_COMMITTED"

        foreach ($target in @($journal.targets)) {
            $actual = Get-AiSopWorkflowTargetSnapshot `
                -Path ([string]$target.path) `
                -SchemaId ([string]$target.schemaId)
            if (-not (Test-AiSopWorkflowSnapshotEqual $actual $target.after)) {
                Throw-AiSopWorkflowTransactionIndeterminate -JournalPath $journalPath
            }
        }
        [System.IO.File]::Delete($journalPath)
        return [pscustomobject]@{
            TransactionId = $TransactionId
            Result = "COMMITTED"
            SessionLockOrder = @($lockResult.SessionOrder)
        }
    } finally {
        if (-not $LocksAlreadyHeld) {
            Exit-AiSopWorkflowLocks $lockResult.Locks
        }
    }
}

function Get-AiSopWorkflowTransactionProof {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern("^[A-Za-z0-9._:-]+$")]
        [string]$TransactionId,

        [Nullable[DateTimeOffset]]$DeadlineUtc,

        [int64]$RemainingMilliseconds = -1,

        [string]$WorkspacePath = $null
    )

    if ($RemainingMilliseconds -eq 0) {
        return "INDETERMINATE"
    }
    try {
        Assert-AiSopWorkflowDeadline $DeadlineUtc
        $journalPath = Join-Path (
            Get-AiSopWorkflowTransactionRegistryRoot -WorkspacePath $WorkspacePath
        ) "$TransactionId.json"
        if ([System.IO.File]::Exists($journalPath)) {
            $journal=$null
            try { $journal = Read-AiSopWorkflowTransactionJournal $journalPath }
            catch {
                $cause=$_.Exception.GetBaseException()
                if ($cause -isnot [IO.FileNotFoundException] -or $cause.FileName -cne $journalPath) { throw }
            }
            if ($journal) {
                if ([string]$journal.phase -eq "COMMITTED") { return "APPLIED" }
                return "INDETERMINATE"
            }
            # Normal writer cleanup raced with the read. Continue to the
            # durable registry proof; missing targets/other IO remain unknown.
        }

        $registries = @(
            [pscustomobject]@{
                Root = Get-AiSopWorkflowSessionRegistryRoot -WorkspacePath $WorkspacePath
                SchemaId = "SESSION"
                Property = "lastTransactionId"
            },
            [pscustomobject]@{
                Root = Get-AiSopWorkflowOwnerRegistryRoot -WorkspacePath $WorkspacePath
                SchemaId = "OWNER"
                Property = "lastTransactionId"
            },
            [pscustomobject]@{
                Root = Get-AiSopWorkflowCommandGrantRegistryRoot -WorkspacePath $WorkspacePath
                SchemaId = "COMMAND_GRANT"
                Property = "transactionId"
            }
        )
        foreach ($registry in $registries) {
            Assert-AiSopWorkflowDeadline $DeadlineUtc
            if (-not [System.IO.Directory]::Exists($registry.Root)) {
                continue
            }
            foreach ($path in @(
                [System.IO.Directory]::EnumerateFiles($registry.Root, "*.json")
            )) {
                Assert-AiSopWorkflowDeadline $DeadlineUtc
                $json = Read-AiSopWorkflowCanonicalState `
                    -Path $path `
                    -SchemaId $registry.SchemaId
                $record = ConvertFrom-AiSopWorkflowJson `
                    -Json $json `
                    -AsHashtable
                if (
                    [string]$record[$registry.Property] -ceq $TransactionId
                ) {
                    return "APPLIED"
                }
            }
        }
        return "NOT_APPLIED"
    } catch {
        return "INDETERMINATE"
    }
}
