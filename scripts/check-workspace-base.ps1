#requires -Version 7.0

# Generic workspace health & contract validator (L1 base).
# Checks:
#   1. PowerShell AST syntax for workspace scripts
#   2. JSON syntax & Schema validation for .ai-workspace/context/*.json & .ai-stack/stack-policy.json
#   3. Markdown relative links and #anchor resolution
#   4. context-meta header & freshness anchors on requiredContextFiles
#   5. Installer Verify (-Mode Auto) when lockfile is present

[CmdletBinding()]
param(
    [string]$WorkspaceRoot = (Get-Location).Path,
    [ValidateSet("Syntax", "Contract", "All")]
    [string]$Mode = "All",
    [switch]$SkipVerify,
    [string[]]$AllowedExternalSiblings = @()
)

$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "path-identity.ps1")
. (Join-Path $PSScriptRoot "workspace-identity.ps1")
. (Join-Path $PSScriptRoot "project-policy.ps1")
$stackContractScript = Join-Path $PSScriptRoot "stack-contract.ps1"
if (Test-Path -LiteralPath $stackContractScript -PathType Leaf) {
    . $stackContractScript
}

$ws = Resolve-PhysicalPathIdentity -Path $WorkspaceRoot
$wsParent = Split-Path -Parent $ws
$allowedSiblingPrefixes = [System.Collections.Generic.List[string]]::new()
foreach ($rawSib in @($AllowedExternalSiblings)) {
    foreach ($sib in (([string]$rawSib) -split ',')) {
    $cleanSib = ([string]$sib).Trim().Trim('\', '/')
    if ([string]::IsNullOrWhiteSpace($cleanSib) -or $cleanSib -match '[\\/]' -or $cleanSib -eq '.' -or $cleanSib -eq '..') { continue }
    if (-not [string]::IsNullOrWhiteSpace($wsParent)) {
        $sibCandidate = Join-Path $wsParent $cleanSib
        if (Test-Path -LiteralPath $sibCandidate) {
            try {
                $physSib = Resolve-PhysicalPathIdentity -Path $sibCandidate
                $allowedSiblingPrefixes.Add($physSib.TrimEnd('\', '/'))
            } catch {}
        } else {
            $allowedSiblingPrefixes.Add([System.IO.Path]::GetFullPath($sibCandidate).TrimEnd('\', '/'))
        }
    }
    }
}
$sopRoot = Split-Path -Parent $PSScriptRoot
$schemaRoot = Join-Path $sopRoot "schemas"
$pathComparison = if ([System.OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
$wsPrefix = $ws.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar

$results = [System.Collections.Generic.List[pscustomobject]]::new()
function Add-BaseCheck {
    param([string]$Name, [bool]$Pass, [string]$Detail)
    $results.Add([pscustomobject]@{ Name = $Name; Pass = $Pass; Detail = $Detail })
}

# --- 1. PowerShell AST check ---
if ($Mode -in @("Syntax", "All")) {
$psFiles = [System.Collections.Generic.List[string]]::new()
$rootEntry = Join-Path $ws "ai-sop.ps1"
if (Test-Path -LiteralPath $rootEntry -PathType Leaf) {
    $psFiles.Add($rootEntry)
}
$wsDomain = Join-Path $ws ".ai-workspace"
if (Test-Path -LiteralPath $wsDomain -PathType Container) {
    Get-ChildItem -LiteralPath $wsDomain -Recurse -File -Filter "*.ps1" -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch '[\\/](\.git|\.runtime|\.external)[\\/]' } |
        ForEach-Object { $psFiles.Add($_.FullName) }
}
$stackScriptsDir = Join-Path $ws ".ai-stack/scripts"
if (Test-Path -LiteralPath $stackScriptsDir -PathType Container) {
    Get-ChildItem -LiteralPath $stackScriptsDir -Recurse -File -Filter "*.ps1" -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -notmatch '[\\/](\.git|\.runtime|tests)[\\/]' } |
        ForEach-Object { $psFiles.Add($_.FullName) }
}
$astFailures = [System.Collections.Generic.List[string]]::new()
foreach ($psFile in $psFiles) {
    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($psFile, [ref]$tokens, [ref]$parseErrors)
    if ($parseErrors -and $parseErrors.Count -gt 0) {
        $rel = [System.IO.Path]::GetRelativePath($ws, $psFile).Replace('\', '/')
        $astFailures.Add("$rel`: $($parseErrors[0].Message)")
    }
}
if ($astFailures.Count -gt 0) {
    Add-BaseCheck "PowerShell AST" $false ($astFailures -join "; ")
} else {
    Add-BaseCheck "PowerShell AST" $true "$($psFiles.Count) script(s) parsed cleanly"
}
}

# --- 2. JSON & JSON Schema check ---
if ($Mode -in @("Contract", "All")) {
$jsonFailures = [System.Collections.Generic.List[string]]::new()
$jsonChecked = 0
$schemaMap = @{
    "project-policy.json"        = (Join-Path $schemaRoot "project-policy.schema.json")
    "stack-policy.json"          = (Join-Path $schemaRoot "project-policy.schema.json")
    "verification-commands.json" = (Join-Path $schemaRoot "verification-commands.schema.json")
    "verification-inputs.json"   = (Join-Path $schemaRoot "verification-inputs.schema.json")
    "junit-case-map.json"        = (Join-Path $schemaRoot "junit-case-map.schema.json")
    "ai-stack.lock.json"         = (Join-Path $schemaRoot "ai-stack-lock.schema.json")
}
$jsonTargets = [System.Collections.Generic.List[string]]::new()
$contextDir = Join-Path $ws ".ai-workspace/context"
if (Test-Path -LiteralPath $contextDir -PathType Container) {
    Get-ChildItem -LiteralPath $contextDir -File -Filter "*.json" -ErrorAction SilentlyContinue |
        ForEach-Object { $jsonTargets.Add($_.FullName) }
}
$stackPolicy = Resolve-AiSopStackPolicyPath -WorkspaceRoot $ws
$hasResolvedStackPolicy = (-not [string]::IsNullOrWhiteSpace($stackPolicy)) -and (Test-Path -LiteralPath $stackPolicy -PathType Leaf)
if ($hasResolvedStackPolicy) {
    $jsonTargets.Add($stackPolicy)
}
$wsStackLockJson = Join-Path $ws ".ai-workspace/ai-stack.lock.json"
$legacyStackLockJson = Join-Path $ws "tools/ai-sop/ai-stack.lock.json"
$stackLockJson = if (Test-Path -LiteralPath $wsStackLockJson -PathType Leaf) { $wsStackLockJson } else { $legacyStackLockJson }
if (Test-Path -LiteralPath $stackLockJson -PathType Leaf) {
    $jsonTargets.Add($stackLockJson)
}
foreach ($jf in $jsonTargets) {
    $jsonChecked++
    $rel = [System.IO.Path]::GetRelativePath($ws, $jf).Replace('\', '/')
    try {
        $raw = [System.IO.File]::ReadAllText($jf)
        $null = $raw | ConvertFrom-Json -ErrorAction Stop
        $leaf = [System.IO.Path]::GetFileName($jf).ToLowerInvariant()
        $targetSchema = $null
        if ($hasResolvedStackPolicy -and $jf.Equals($stackPolicy, $pathComparison)) {
            $targetSchema = (Join-Path $schemaRoot "project-policy.schema.json")
        } elseif ($schemaMap.ContainsKey($leaf)) {
            $targetSchema = $schemaMap[$leaf]
        }
        if ($null -ne $targetSchema -and (Test-Path -LiteralPath $targetSchema -PathType Leaf)) {
            $schemaErr = $null
            if (-not ($raw | Test-Json -SchemaFile $targetSchema -ErrorAction SilentlyContinue -ErrorVariable schemaErr)) {
                $msg = if ($schemaErr) { ($schemaErr | Out-String).Trim() } else { "schema mismatch" }
                $jsonFailures.Add("$rel`: $msg")
            }
        }
    } catch {
        $jsonFailures.Add("$rel`: $($_.Exception.Message)")
    }
}
if ($jsonFailures.Count -gt 0) {
    Add-BaseCheck "JSON Schema" $false ($jsonFailures -join "; ")
} else {
    Add-BaseCheck "JSON Schema" $true "$jsonChecked JSON file(s) validated"
}

# --- 3. Markdown relative links & #anchor check ---
function Get-AiSopMarkdownHeadingAnchors {
    param([string]$MarkdownText)
    $anchors = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $counts = @{}
    $inFence = $false
    foreach ($line in (($MarkdownText -replace "`r`n", "`n") -split "`n")) {
        if ($line -match '^\s*(`{3,}|~{3,})') {
            $inFence = -not $inFence
            continue
        }
        if ($inFence) { continue }
        if ($line -match '^\s{0,3}#{1,6}\s+(.+?)\s*#*\s*$') {
            $heading = $Matches[1].Trim()
            # Strip inline markdown formatting
            $heading = $heading -replace '`([^`]*)`', '$1'
            $heading = $heading -replace '\[([^\]]+)\]\([^)]+\)', '$1'
            $slug = $heading.ToLowerInvariant()
            # Keep letters, digits, CJK, underscores, hyphens, spaces; drop other punctuation
            $slug = [regex]::Replace($slug, '[^\p{L}\p{N}\s\-_]', '')
            $slug = [regex]::Replace($slug.Trim(), '\s+', '-')
            if ([string]::IsNullOrEmpty($slug)) { continue }
            if ($counts.ContainsKey($slug)) {
                $idx = $counts[$slug]
                $counts[$slug] = $idx + 1
                [void]$anchors.Add("$slug-$idx")
            } else {
                $counts[$slug] = 1
                [void]$anchors.Add($slug)
            }
        }
    }
    return ,$anchors
}

$mdFiles = [System.Collections.Generic.List[string]]::new()
foreach ($sub in @(".ai-workspace/context", ".ai-workspace/skills", ".ai-workspace/agents", ".ai-workspace/workflows", ".ai-stack/rules", ".ai-stack/skills", ".ai-stack/agents")) {
    $subPath = Join-Path $ws $sub
    if (Test-Path -LiteralPath $subPath -PathType Container) {
        Get-ChildItem -LiteralPath $subPath -Recurse -File -Filter "*.md" -ErrorAction SilentlyContinue |
            ForEach-Object { $mdFiles.Add($_.FullName) }
    }
}
foreach ($rootDoc in @(".ai-workspace/README.md", ".ai-stack/README.md")) {
    $rootDocPath = Join-Path $ws $rootDoc
    if (Test-Path -LiteralPath $rootDocPath -PathType Leaf) {
        $mdFiles.Add($rootDocPath)
    }
}
$anchorCache = @{}
$linkFailures = [System.Collections.Generic.List[string]]::new()
foreach ($mdFile in $mdFiles) {
    $raw = [System.IO.File]::ReadAllText($mdFile)
    $relSource = [System.IO.Path]::GetRelativePath($ws, $mdFile).Replace('\', '/')
    # Strip fenced code blocks and inline backtick code spans (including multi-backtick spans) before scanning links
    $stripped = [regex]::Replace(($raw -replace "`r`n", "`n"), '(?ms)^[ \t]*(`{3,}|~{3,}).*?^[ \t]*\1[ \t]*$', '')
    $stripped = [regex]::Replace($stripped, '(?<!`)(`+)(?!`)(?:[^`\r\n]+|(?!\1(?!`))(?>`+))*?(?<!`)\1(?!`)', '')
    $matches = [regex]::Matches($stripped, '(?<!!)\[[^\]]+\]\(([^)\s]+)(?:\s+"[^"]*")?\)')
    $mdDir = Split-Path -Parent $mdFile
    foreach ($m in $matches) {
        $target = $m.Groups[1].Value.Trim()
        if ([string]::IsNullOrWhiteSpace($target)) { continue }
        if ($target -match '^(?:https?://|mailto:|file://|conversation://|<)') { continue }
        $hashIdx = $target.IndexOf('#')
        $pathPart = if ($hashIdx -ge 0) { $target.Substring(0, $hashIdx) } else { $target }
        $anchorPart = if ($hashIdx -ge 0) { [System.Uri]::UnescapeDataString($target.Substring($hashIdx + 1)) } else { "" }

        $resolvedTarget = $mdFile
        if (-not [string]::IsNullOrWhiteSpace($pathPart)) {
            $unescapedPath = [System.Uri]::UnescapeDataString($pathPart)
            $candidate = if ([System.IO.Path]::IsPathRooted($unescapedPath)) {
                $unescapedPath
            } else {
                Join-Path $mdDir $unescapedPath
            }
            try {
                $resolvedTarget = Resolve-PhysicalPathIdentity -Path $candidate
            } catch {
                $linkFailures.Add("$relSource -> '$target' (unresolvable path)")
                continue
            }
            $inWorkspace = $resolvedTarget.Equals($ws, $pathComparison) -or $resolvedTarget.StartsWith($wsPrefix, $pathComparison)
            $inAllowedSibling = $false
            $matchedSibRoot = ''
            if (-not $inWorkspace -and $allowedSiblingPrefixes.Count -gt 0) {
                foreach ($sibRoot in $allowedSiblingPrefixes) {
                    $sibPrefix = $sibRoot + [System.IO.Path]::DirectorySeparatorChar
                    if ($resolvedTarget.Equals($sibRoot, $pathComparison) -or $resolvedTarget.StartsWith($sibPrefix, $pathComparison)) {
                        $inAllowedSibling = $true
                        $matchedSibRoot = $sibRoot
                        break
                    }
                }
            }
            if (-not $inWorkspace -and -not $inAllowedSibling) {
                $linkFailures.Add("$relSource -> '$target' (escapes workspace)")
                continue
            }
            if (-not (Test-Path -LiteralPath $resolvedTarget)) {
                if ($inAllowedSibling -and -not (Test-Path -LiteralPath $matchedSibRoot -PathType Container)) {
                    # Optional sibling repository is not checked out on this machine; skip broken-link failure.
                    continue
                }
                $linkFailures.Add("$relSource -> '$target' (target missing)")
                continue
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($anchorPart)) {
            if (-not (Test-Path -LiteralPath $resolvedTarget -PathType Leaf)) {
                $linkFailures.Add("$relSource -> '$target' (anchor target is not a file)")
                continue
            }
            if ($resolvedTarget.EndsWith('.md', [System.StringComparison]::OrdinalIgnoreCase)) {
                if (-not $anchorCache.ContainsKey($resolvedTarget)) {
                    $targetText = [System.IO.File]::ReadAllText($resolvedTarget)
                    $anchorCache[$resolvedTarget] = Get-AiSopMarkdownHeadingAnchors -MarkdownText $targetText
                }
                if (-not $anchorCache[$resolvedTarget].Contains($anchorPart)) {
                    $linkFailures.Add("$relSource -> '$target' (missing anchor #$anchorPart)")
                }
            }
        }
    }
}
if ($linkFailures.Count -gt 0) {
    Add-BaseCheck "Markdown links" $false ($linkFailures -join "; ")
} else {
    Add-BaseCheck "Markdown links" $true "$($mdFiles.Count) markdown file(s) checked"
}

# --- 4. context-meta expiry & anchors physical existence check ---
if (Test-Path -LiteralPath $contextDir -PathType Container) {
    $effectivePolicy = Get-AiSopEffectiveProjectPolicy -WorkspaceRoot $ws
    $metaFailures = [System.Collections.Generic.List[string]]::new()
    $metaWarnings = [System.Collections.Generic.List[string]]::new()
    $requiredSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($cf in @($effectivePolicy.requiredContextFiles)) {
        if ([string]::IsNullOrWhiteSpace($cf)) { continue }
        [void]$requiredSet.Add((($cf -replace '\\', '/') -replace '^(\./)+', ''))
        $cfPath = Join-Path $contextDir $cf
        if (-not (Test-Path -LiteralPath $cfPath -PathType Leaf)) {
            $metaFailures.Add("missing required context file: $cf")
        }
    }

    $ctxMdFiles = @(Get-ChildItem -LiteralPath $contextDir -Recurse -File -Filter '*.md' -ErrorAction SilentlyContinue)
    $wsPrefix = $ws.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $pathCmp = if ([System.OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    $checkedAnchors = 0
    foreach ($ctxFile in $ctxMdFiles) {
        $relCtx = [System.IO.Path]::GetRelativePath($contextDir, $ctxFile.FullName).Replace('\', '/')
        $head = (Get-Content -LiteralPath $ctxFile.FullName -TotalCount 10 -ErrorAction SilentlyContinue) -join "`n"
        $metaMatch = [regex]::Match($head, '(?s)<!--\s*context-meta:?(.*?)-->')
        if (-not $metaMatch.Success) {
            if ($requiredSet.Contains($relCtx)) {
                $metaWarnings.Add("$relCtx missing context-meta header")
            }
            continue
        }
        $metaBody = ($metaMatch.Groups[1].Value -replace '\s+', ' ').Trim()
        if ($metaBody -match '\bexpiresAt:\s*(\S+)') {
            $rawDate = $Matches[1].Trim()
            if ($rawDate -notmatch '^\d{4}-\d{2}$') {
                $metaFailures.Add("$relCtx has invalid context-meta expiresAt '$rawDate' (expected YYYY-MM)")
            } else {
                try {
                    $exp = [datetime]::ParseExact("$rawDate-01", "yyyy-MM-dd", [System.Globalization.CultureInfo]::InvariantCulture).AddMonths(1)
                    if ([datetime]::UtcNow -gt $exp) {
                        $metaWarnings.Add("$relCtx expired $rawDate")
                    }
                } catch {
                    $metaFailures.Add("$relCtx has unparseable context-meta date '$rawDate'")
                }
            }
        } elseif ($requiredSet.Contains($relCtx)) {
            $metaWarnings.Add("$relCtx missing context-meta expiresAt")
        }

        if ($metaBody -match '(?m)\banchors:\s*([^\r\n]+?)(?=\s+[A-Za-z][A-Za-z0-9_-]*:|$)') {
            $rawAnchors = $Matches[1].Trim()
            foreach ($token in ($rawAnchors -split ',')) {
                $anchorRel = $token.Trim()
                if ([string]::IsNullOrWhiteSpace($anchorRel)) { continue }
                $checkedAnchors++
                $normAnchor = $anchorRel.Replace('\', '/')
                if ([System.IO.Path]::IsPathRooted($anchorRel) -or $normAnchor -match '(^|/)\.\.(/|$)') {
                    $metaFailures.Add("$relCtx anchor '$anchorRel' escapes workspace")
                    continue
                }
                $candidateAnchor = Join-Path $ws $anchorRel
                if (-not (Test-Path -LiteralPath $candidateAnchor)) {
                    $metaFailures.Add("$relCtx anchor target missing: $anchorRel")
                    continue
                }
                try {
                    $physAnchor = Resolve-PhysicalPathIdentity -Path $candidateAnchor
                    if (-not ($physAnchor.Equals($ws, $pathCmp) -or $physAnchor.StartsWith($wsPrefix, $pathCmp))) {
                        $metaFailures.Add("$relCtx anchor '$anchorRel' resolves outside workspace")
                    }
                } catch {
                    $metaFailures.Add("$relCtx anchor '$anchorRel' failed physical path check: $($_.Exception.Message)")
                }
            }
        }
    }

    if ($metaFailures.Count -gt 0) {
        Add-BaseCheck "Context metadata" $false ($metaFailures -join "; ")
    } elseif ($metaWarnings.Count -gt 0) {
        Add-BaseCheck "Context metadata" $true ("WARN: " + ($metaWarnings -join "; "))
    } else {
        Add-BaseCheck "Context metadata" $true "all context-meta headers and $checkedAnchors anchor(s) valid"
    }
} else {
    Add-BaseCheck "Context metadata" $true "WARN: .ai-workspace/context/ not initialized"
}

# --- 5. Optional L2 stack.json capability & entrypoint check ---
if (Get-Command Test-AiSopStackManifest -ErrorAction SilentlyContinue) {
    $stackManifestCheck = Test-AiSopStackManifest -WorkspaceRoot $ws
    if ($stackManifestCheck.Present) {
        Add-BaseCheck "Stack Manifest" $stackManifestCheck.Pass $stackManifestCheck.Detail
    }
}

# --- 6. Installer Verify (-Mode Auto) & 3-layer directory projections ---
$sopRootForProj = Join-Path $ws ".ai-sop"
$coreInstForProj = Join-Path $sopRootForProj "distribution/install-ai-sop-core.ps1"
if (
    (Test-Path -LiteralPath $coreInstForProj -PathType Leaf) -and
    ((Test-Path -LiteralPath (Join-Path $ws ".claude/skills") -PathType Container) -or (Test-Path -LiteralPath (Join-Path $ws ".agents/skills") -PathType Container))
) {
    try {
        . $coreInstForProj
        $projDrifts = @(Get-AiSopDirectoryProjectionDrifts -WorkspaceRoot $ws -SopRoot $sopRootForProj)
        if ($projDrifts.Count -gt 0) {
            Add-BaseCheck "3-Layer Projections" $true ("WARN: " + ($projDrifts -join "; "))
        } else {
            Add-BaseCheck "3-Layer Projections" $true "skills and agents projections match merged 3-layer sources"
        }
    } catch {
        Add-BaseCheck "3-Layer Projections" $true "WARN: unable to verify directory projections ($($_.Exception.Message))"
    }
}

if (-not $SkipVerify) {
    $installer = Join-Path $ws "tools/ai-sop/install-ai-sop.ps1"
    $wsLockFile = Join-Path $ws ".ai-workspace/ai-sop.lock.json"
    $legacyLockFile = Join-Path $ws "tools/ai-sop/ai-sop.lock.json"
    $hasLockFile = (Test-Path -LiteralPath $wsLockFile -PathType Leaf) -or (Test-Path -LiteralPath $legacyLockFile -PathType Leaf)
    if ((Test-Path -LiteralPath $installer -PathType Leaf) -and $hasLockFile) {
        $verifyOut = (& $installer -Mode Auto -Action Verify -WorkspaceRoot $ws 2>&1) | Out-String
        $verifyOk = ($LASTEXITCODE -eq 0)
        $summary = ($verifyOut.Trim() -replace '\s+', ' ')
        if ($summary.Length -gt 200) { $summary = $summary.Substring(0, 200) + "..." }
        Add-BaseCheck "Installer Verify" $verifyOk $(if ($verifyOk) { "PASS" } else { $summary })
    } else {
        Add-BaseCheck "Installer Verify" $true "WARN: skipped (tools/ai-sop/install-ai-sop.ps1 or lockfile absent)"
    }
}
}

# Report
$failCount = @($results | Where-Object { -not $_.Pass }).Count
$warnCount = @($results | Where-Object { $_.Pass -and $_.Detail -match '^WARN' }).Count
foreach ($r in $results) {
    $mark = if (-not $r.Pass) { "FAIL" } elseif ($r.Detail -match '^WARN') { "WARN" } else { "PASS" }
    Write-Output ("[{0}] {1,-20} {2}" -f $mark, $r.Name, $r.Detail)
}
if ($failCount -gt 0) {
    exit 1
}
exit 0
