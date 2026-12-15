#requires -Version 7.0

# Idempotent generic host initializer for AI SOP 3-layer flat architecture.
# Generates:
#   - .ai-specs/features/
#   - .ai-workspace/context/<requiredContextFiles>
#   - .ai-workspace/context/project-policy.json
#   - .gitignore entries appropriate for Team or Solo collaboration mode

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$WorkspaceRoot,

    [ValidateSet("Team", "Solo")]
    [string]$CollaborationMode = "Team",

    [switch]$Force,

    [switch]$CleanSoloGitignore,

    [switch]$CleanModeGitignore
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "path-identity.ps1")
. (Join-Path $PSScriptRoot "workspace-identity.ps1")
. (Join-Path $PSScriptRoot "project-policy.ps1")

$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$ws = Resolve-PhysicalPathIdentity -Path $WorkspaceRoot
if (-not (Test-Path -LiteralPath $ws -PathType Container)) {
    throw "INIT_HOST_WORKSPACE_MISSING: workspace directory does not exist: $ws"
}

function Write-AiSopUtf8LfFile {
    param(
        [string]$Path,
        [string]$Content,
        [switch]$Overwrite
    )
    if ((Test-Path -LiteralPath $Path -PathType Leaf) -and -not $Overwrite) {
        return $false
    }
    $dir = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir -PathType Container)) {
        [System.IO.Directory]::CreateDirectory($dir) | Out-Null
    }
    $lf = ($Content -replace "`r`n", "`n")
    if (-not $lf.EndsWith("`n")) { $lf += "`n" }
    [System.IO.File]::WriteAllBytes($Path, $utf8NoBom.GetBytes($lf))
    return $true
}

# 0. Pre-flight check: reject conflicting collaboration mode switch without -Force BEFORE touching the filesystem
$specsFeaturesDir = Join-Path $ws ".ai-specs/features"
$contextDir = Join-Path $ws ".ai-workspace/context"
$policyPath = Join-Path $contextDir "project-policy.json"
if (-not $Force -and (Test-Path -LiteralPath $policyPath -PathType Leaf)) {
    try {
        $existingPolicyObj = [System.IO.File]::ReadAllText($policyPath) | ConvertFrom-Json
        $existingMode = if ($existingPolicyObj.PSObject.Properties['vcsDeliveryPolicy'] -and $null -ne $existingPolicyObj.vcsDeliveryPolicy -and $existingPolicyObj.vcsDeliveryPolicy.PSObject.Properties['collaborationMode']) {
            [string]$existingPolicyObj.vcsDeliveryPolicy.collaborationMode
        } else { '' }
        $existingIsSolo = $existingMode -in @('solo-unreviewed', 'Solo')
        $existingIsTeam = $existingMode -in @('team-reviewed', 'Team')
        if (($CollaborationMode -eq 'Solo' -and $existingIsTeam) -or ($CollaborationMode -eq 'Team' -and $existingIsSolo)) {
            [Console]::Error.WriteLine("COLLABORATION_MODE_MISMATCH: existing .ai-workspace/context/project-policy.json uses '$existingMode', which conflicts with requested -CollaborationMode '$CollaborationMode'. Pass -Force to switch collaboration mode.")
            exit 1
        }
    } catch {
        [Console]::Error.WriteLine("PROJECT_POLICY_INVALID: failed to parse existing .ai-workspace/context/project-policy.json: $($_.Exception.Message). Fix the JSON or pass -Force to overwrite.")
        exit 1
    }
}

# 1. Create .ai-specs/features/ and .ai-workspace/context/
[System.IO.Directory]::CreateDirectory($specsFeaturesDir) | Out-Null
[System.IO.Directory]::CreateDirectory($contextDir) | Out-Null

# 2. Generate .ai-workspace/context/project-policy.json (idempotent unless -Force)
$vcsDeliveryPolicy = if ($CollaborationMode -eq "Solo") {
    [ordered]@{
        collaborationMode = "solo-unreviewed"
        hostCode = "auto-push"
        aiWorkspace = "shared-repo"
        aiSpecs = "shared-repo"
    }
} else {
    [ordered]@{
        collaborationMode = "team-reviewed"
        hostCode = "manual"
        aiWorkspace = "auto-push"
        aiSpecs = "auto-push"
    }
}
$policyDoc = [ordered]@{
    schemaVersion = "1.0"
    additionalProductionPatterns = @()
    vcsDeliveryPolicy = $vcsDeliveryPolicy
}
$policyJson = $policyDoc | ConvertTo-Json -Depth 10
$policyCreated = Write-AiSopUtf8LfFile -Path $policyPath -Content $policyJson -Overwrite:$Force

# 3. Resolve effective policy (includes L2 .ai-stack/stack-policy.json if present)
$effectivePolicy = Get-AiSopEffectiveProjectPolicy -WorkspaceRoot $ws
$reviewedAt = ([DateTimeOffset]::UtcNow).ToString("yyyy-MM-dd")
$expiresAt = ([DateTimeOffset]::UtcNow.AddMonths(6)).ToString("yyyy-MM")
$metaOwner = if ($CollaborationMode -eq "Solo") { "solo" } else { "team" }
$projectName = Split-Path -Leaf $ws

function Get-DefaultContextTemplate {
    param([string]$FileName)
    $meta = "<!-- context-meta owner:$metaOwner reviewedAt:$reviewedAt expiresAt:$expiresAt -->"
    switch ($FileName.ToLowerInvariant()) {
        "readme.md" {
            return @"
$meta
# Project AI Context ($projectName)

This directory holds project-specific engineering context consumed by AI SOP roles on demand.

## Index
- [project-summary.md](./project-summary.md) — architecture, module layout, and key entry points
- [coding-style.md](./coding-style.md) — coding standards and hard engineering constraints
- [project-tooling.md](./project-tooling.md) — build, test, lint, and local verification commands
- [project-policy.json](./project-policy.json) — production path patterns, risk patterns, and VCS delivery policy
"@
        }
        "project-summary.md" {
            return @"
$meta
# Project Summary ($projectName)

## Overview
Describe the system responsibilities, top-level modules, and primary runtime entry points.

## Module Layout
- Document key source directories, boundaries, and data stores here.
"@
        }
        "coding-style.md" {
            return @"
$meta
# Coding Style & Engineering Constraints ($projectName)

## Core Conventions
- Document language-specific conventions, error handling, concurrency, and logging rules here.

## Review Checkpoints
- List non-negotiable invariants that design and implementation audits must enforce.
"@
        }
        "project-tooling.md" {
            return @"
$meta
# Project Tooling & Verification ($projectName)

## Build & Compile
- Document local build commands and required SDK/runtime versions here.

## Automated Tests
- Document unit, integration, and acceptance test commands here.
"@
        }
        default {
            $title = [System.IO.Path]::GetFileNameWithoutExtension($FileName)
            return @"
$meta
# $title ($projectName)

Document project-specific guidance for ``$FileName`` here.
"@
        }
    }
}

$createdFiles = [System.Collections.Generic.List[string]]::new()
if ($policyCreated) { $createdFiles.Add(".ai-workspace/context/project-policy.json") }

$physContextDir = Resolve-PhysicalPathIdentity -Path $contextDir
$ctxPrefix = $physContextDir.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
$cmp = if ([System.OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
foreach ($cf in @($effectivePolicy.requiredContextFiles)) {
    if ([string]::IsNullOrWhiteSpace($cf)) { continue }
    $cfPath = Join-Path $contextDir $cf
    $resolvedCf = Resolve-PhysicalPathIdentity -Path $cfPath
    if (-not $resolvedCf.StartsWith($ctxPrefix, $cmp)) {
        throw "INIT_HOST_CONTEXT_PATH_ESCAPE: $cf"
    }
    if (Write-AiSopUtf8LfFile -Path $resolvedCf -Content (Get-DefaultContextTemplate -FileName $cf) -Overwrite:$Force) {
        $createdFiles.Add(".ai-workspace/context/$cf")
    }
}

# 4. Update .gitignore idempotently with required rules for CollaborationMode
$gitignorePath = Join-Path $ws ".gitignore"
$gitmodulesPath = Join-Path $ws ".gitmodules"
$hasAiSopSubmodule = $false
$hasAiStackSubmodule = $false
if (Test-Path -LiteralPath $gitmodulesPath -PathType Leaf) {
    $gmText = [System.IO.File]::ReadAllText($gitmodulesPath)
    if ($gmText -match '(?m)^\s*path\s*=\s*\.ai-sop\s*$') {
        $hasAiSopSubmodule = $true
    }
    if ($gmText -match '(?m)^\s*path\s*=\s*\.ai-stack\s*$') {
        $hasAiStackSubmodule = $true
    }
}

$requiredIgnoreEntries = if ($CollaborationMode -eq "Solo") {
    $soloEntries = [System.Collections.Generic.List[string]]::new()
    if (-not $hasAiSopSubmodule) {
        $soloEntries.Add(".ai-sop/")
    }
    if (-not $hasAiStackSubmodule) {
        $soloEntries.Add(".ai-stack/")
    }
    foreach ($e in @(
        ".ai-workspace/.runtime/",
        ".ai-workspace/.artifacts/",
        ".ai-workspace/.external/",
        ".ai-workspace/trusted-siblings.json",
        ".ai-workspace/trusted-siblings.local.json",
        ".ai-workspace/studio-whole-review/",
        ".ai-specs/.runtime/",
        ".ai-sop-staging/",
        ".agents/",
        ".claude/",
        ".codex/",
        ".cursor/",
        ".github/hooks/ai-sop.json",
        ".github/hook-wrapper.ps1",
        ".pi/"
    )) {
        $soloEntries.Add($e)
    }
    $soloEntries.ToArray()
} else {
    $teamEntries = [System.Collections.Generic.List[string]]::new()
    if (-not $hasAiSopSubmodule) {
        $teamEntries.Add(".ai-sop/")
    }
    if (-not $hasAiStackSubmodule) {
        $teamEntries.Add(".ai-stack/")
    }
    foreach ($e in @(
        ".ai-workspace/",
        ".ai-workspace/.runtime/",
        ".ai-specs/",
        ".ai-specs/.runtime/",
        ".ai-sop-staging/",
        ".agents/",
        ".claude/",
        ".codex/",
        ".cursor/",
        ".github/hooks/ai-sop.json",
        ".github/hook-wrapper.ps1",
        ".pi/"
    )) {
        $teamEntries.Add($e)
    }
    $teamEntries.ToArray()
}

# 4a. Idempotently scaffold .ai-workspace/.gitignore and .ai-specs/.gitignore (both Team & Solo)
$wsGitignorePath = Join-Path $ws ".ai-workspace/.gitignore"
$wsGitignoreContent = @(
    "# AI SOP workspace runtime & local scratch files",
    "/.runtime/",
    "/.artifacts/",
    "/.external/",
    "/studio-whole-review/",
    "/trusted-siblings.json",
    "*.local.json",
    "*.log",
    "*.tmp"
) -join "`n"
if (Write-AiSopUtf8LfFile -Path $wsGitignorePath -Content $wsGitignoreContent -Overwrite:$Force) {
    $createdFiles.Add(".ai-workspace/.gitignore")
}

$specsGitignorePath = Join-Path $ws ".ai-specs/.gitignore"
$specsGitignoreContent = @(
    "# AI SOP specs runtime & lock files",
    "/.runtime/",
    ".workflow-owner.json",
    "*.lock",
    ".workflow-mutation.lock",
    "*.log",
    "*.tmp"
) -join "`n"
if (Write-AiSopUtf8LfFile -Path $specsGitignorePath -Content $specsGitignoreContent -Overwrite:$Force) {
    $createdFiles.Add(".ai-specs/.gitignore")
}

$existingLines = if (Test-Path -LiteralPath $gitignorePath -PathType Leaf) {
    @([System.IO.File]::ReadAllText($gitignorePath) -replace "`r`n", "`n" -split "`n")
} else {
    @()
}
$gitignoreUpdated = $false
if (($Force -or $CleanSoloGitignore -or $CleanModeGitignore) -and $CollaborationMode -eq "Solo" -and $existingLines.Count -gt 0) {
    # When switching Team -> Solo with -Force, remove whole-dir .ai-workspace/.ai-specs ignores so Solo can commit them.
    $filtered = [System.Collections.Generic.List[string]]::new()
    $removedAny = $false
    foreach ($line in $existingLines) {
        $normLine = $line.Trim().Trim('/')
        if ($normLine -in @('.ai-workspace', '.ai-specs')) {
            $removedAny = $true
            continue
        }
        $filtered.Add($line)
    }
    if ($removedAny) {
        $existingLines = $filtered.ToArray()
        [System.IO.File]::WriteAllBytes($gitignorePath, $utf8NoBom.GetBytes((($existingLines -join "`n").TrimEnd("`n") + "`n")))
        $gitignoreUpdated = $true
    }
} elseif (($Force -or $CleanModeGitignore) -and $CollaborationMode -eq "Team" -and $existingLines.Count -gt 0) {
    # When switching Solo -> Team with -Force, remove redundant Solo-only fine-grained .ai-workspace entries.
    $soloOnlyEntries = @(
        '.ai-workspace/.artifacts',
        '.ai-workspace/.external',
        '.ai-workspace/trusted-siblings.json',
        '.ai-workspace/trusted-siblings.local.json',
        '.ai-workspace/studio-whole-review'
    )
    $filtered = [System.Collections.Generic.List[string]]::new()
    $removedAny = $false
    foreach ($line in $existingLines) {
        $normLine = $line.Trim().Trim('/')
        if ($normLine -in $soloOnlyEntries) {
            $removedAny = $true
            continue
        }
        $filtered.Add($line)
    }
    if ($removedAny) {
        $existingLines = $filtered.ToArray()
        [System.IO.File]::WriteAllBytes($gitignorePath, $utf8NoBom.GetBytes((($existingLines -join "`n").TrimEnd("`n") + "`n")))
        $gitignoreUpdated = $true
    }
}
$existingSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
foreach ($line in $existingLines) {
    $trimmed = $line.Trim()
    if (-not [string]::IsNullOrEmpty($trimmed)) {
        [void]$existingSet.Add($trimmed.Trim('/'))
    }
}
$missingEntries = [System.Collections.Generic.List[string]]::new()
foreach ($entry in $requiredIgnoreEntries) {
    if (-not $existingSet.Contains($entry.Trim('/'))) {
        $missingEntries.Add($entry)
    }
}
if ($missingEntries.Count -gt 0) {
    $baseContent = if (Test-Path -LiteralPath $gitignorePath -PathType Leaf) {
        ([System.IO.File]::ReadAllText($gitignorePath) -replace "`r`n", "`n").TrimEnd("`n")
    } else {
        ""
    }
    $appendBlock = @("# AI SOP ($CollaborationMode mode)") + $missingEntries.ToArray()
    $newContent = if ([string]::IsNullOrEmpty($baseContent)) {
        ($appendBlock -join "`n") + "`n"
    } else {
        $baseContent + "`n`n" + ($appendBlock -join "`n") + "`n"
    }
    [System.IO.File]::WriteAllBytes($gitignorePath, $utf8NoBom.GetBytes($newContent))
    $gitignoreUpdated = $true
}

$warnings = @()
if ($CollaborationMode -eq "Team" -and (Test-Path -LiteralPath (Join-Path $ws ".git"))) {
    $trackedLayered = @(& git -C $ws ls-files -- .ai-workspace .ai-specs 2>$null | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($LASTEXITCODE -eq 0 -and $trackedLayered.Count -gt 0) {
        $warnMsg = "SOLO_TO_TEAM_TRACKED_FILES: Host Git still tracks $($trackedLayered.Count) file(s) under .ai-workspace/ or .ai-specs/; .gitignore entries will not take effect until you run 'git rm -r --cached .ai-workspace .ai-specs'."
        $warnings += $warnMsg
        [Console]::Error.WriteLine("[WARN] $warnMsg")
    }
}

Write-Output ([ordered]@{
    status = "OK"
    workspaceRoot = $ws
    collaborationMode = $CollaborationMode
    specsDirectory = $specsFeaturesDir
    createdFiles = $createdFiles.ToArray()
    gitignoreUpdated = $gitignoreUpdated
    gitignoreAddedCount = $missingEntries.Count
    warnings = $warnings
} | ConvertTo-Json -Depth 6)
exit 0
