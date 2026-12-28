#requires -Version 7.0

# 3-layer project policy loader and field-level deep merger.
# Precedence (highest to lowest):
#   L3: <ws>/.ai-workspace/context/project-policy.json
#   L2: <ws>/.ai-stack/stack-policy.json
#   L1-local: <ws>/.ai-sop/config/project-policy.json
#   L1-default: built-in domain-agnostic defaults

if (-not (Get-Command Resolve-PhysicalPathIdentity -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot "path-identity.ps1")
}

$script:AiSopProjectPolicySchemaPath = Join-Path (
    Split-Path -Parent $PSScriptRoot
) "schemas/project-policy.schema.json"

function Get-AiSopDefaultProjectPolicy {
    [CmdletBinding()]
    param()

    return [ordered]@{
        schemaVersion = "1.0"
        productionPatterns = @(
            "^(?i:(?:[^/]+/)?src)(?:/|$)",
            "^(?i:pkg)(?:/|$)",
            "^(?i:cmd)(?:/|$)",
            "^(?i:internal)(?:/|$)",
            "^(?i:app)(?:/|$)",
            "^(?i:lib)(?:/|$)",
            "^(?i:config)(?:/|$)",
            "^(?i:include)(?:/|$)"
        )
        additionalProductionPatterns = @()
        riskPatterns = [ordered]@{
            statePersistenceMutation = @(
                '(?im)^\+(?!\+\+)\s*.*?\b(?:user|account|role|member)\s*\.\s*(?:get\w+\(\)\s*\.\s*)?(?:set|add|cost|reduce|consume|deduct|modify|reset|grant|pay|spend|give|clear|charge)\w*\b',
                '(?im)^\+(?!\+\+)\s*.*?\b\w*(?:Dao|Repository|Repo|Mapper|Service|Manager|Store|Cache|Table|Entity|Record|Helper)\s*\.\s*(?:save|saveOrUpdate|saveAll|insert|insertSelective|update|updateById|delete|deleteById|deleteAll|remove|modify|upsert|persist|merge|flush|findAndModify|findByIdAndUpdate|batchUpdate|execute|cost|add|reduce|consume|deduct|grant|reset)\w*\b',
                '(?im)^\+(?!\+\+)\s*.*?\b(?:mongoTemplate|redisTemplate|entityManager|session|jdbcTemplate|sqlSession)\b',
                '(?im)^\+(?!\+\+)\s*.*?\b(?:resetDaily|resetCycle|resetWeekly|resetMonth|addCurrency|deductCurrency|modifyCurrency|(?:get|set|add|cost|reduce|consume|has)(?:Money|Currency|Point|Score))\b'
            )
            typeExtension = @()
            publicRouting = @()
            compatConcurrency = @()
            structuralConfig = @()
            custom = @()
        }
        requiredContextFiles = @(
            "README.md",
            "project-summary.md",
            "coding-style.md",
            "project-tooling.md"
        )
        vcsDeliveryPolicy = [ordered]@{
            collaborationMode = "team-reviewed"
            hostCode = "manual"
            aiWorkspace = "auto-push"
            aiSpecs = "auto-push"
        }
    }
}

function Test-AiSopPolicyRegexValid {
    param(
        [AllowEmptyString()]
        [string]$Pattern,
        [string]$Source = "policy"
    )

    if ([string]::IsNullOrWhiteSpace($Pattern)) {
        [Console]::Error.WriteLine("[WARN] POLICY_REGEX_INVALID: empty regex pattern in $Source (skipped).")
        return $false
    }
    try {
        [void][regex]::new(
            $Pattern,
            [System.Text.RegularExpressions.RegexOptions]::None,
            [TimeSpan]::FromMilliseconds(200)
        )
        return $true
    } catch {
        [Console]::Error.WriteLine("[WARN] POLICY_REGEX_INVALID: invalid regex '$Pattern' in $Source ($($_.Exception.Message)); skipped.")
        return $false
    }
}

function Get-AiSopValidatedRegexList {
    param(
        [object]$Patterns,
        [string]$Source = "policy"
    )

    $valid = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Patterns) {
        return $valid.ToArray()
    }
    foreach ($p in @($Patterns)) {
        if ($p -isnot [string]) {
            [Console]::Error.WriteLine("[WARN] POLICY_REGEX_INVALID: non-string regex entry in $Source (skipped).")
            continue
        }
        if (Test-AiSopPolicyRegexValid -Pattern $p -Source $Source) {
            if (-not $valid.Contains($p)) {
                $valid.Add($p)
            }
        }
    }
    return $valid.ToArray()
}

function Test-AiSopProjectPolicySchema {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [pscustomobject]@{
            Valid = $false
            Error = "Policy file does not exist: $Path"
        }
    }
    try {
        $raw = [System.IO.File]::ReadAllText($Path)
        $schemaErr = $null
        $ok = $raw | Test-Json -SchemaFile $script:AiSopProjectPolicySchemaPath -ErrorAction SilentlyContinue -ErrorVariable schemaErr
        if (-not $ok) {
            $detail = if ($schemaErr) { ($schemaErr | Out-String).Trim() } else { "Schema validation failed." }
            return [pscustomobject]@{
                Valid = $false
                Error = $detail
            }
        }
        return [pscustomobject]@{
            Valid = $true
            Error = ""
        }
    } catch {
        return [pscustomobject]@{
            Valid = $false
            Error = $_.Exception.Message
        }
    }
}

function Read-AiSopPolicyLayerFile {
    param(
        [string]$Path,
        [string]$LayerName,
        [ref]$ParseError
    )

    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }
    try {
        $raw = [System.IO.File]::ReadAllText($Path)
        $obj = $raw | ConvertFrom-Json -AsHashtable -Depth 20
        if ($obj -isnot [System.Collections.IDictionary]) {
            $errMsg = "is not a JSON object"
            if ($null -ne $ParseError) { $ParseError.Value = $errMsg }
            [Console]::Error.WriteLine("[WARN] POLICY_LAYER_INVALID: $LayerName ($Path) $errMsg; skipped.")
            return $null
        }
        return $obj
    } catch {
        $errMsg = $_.Exception.Message
        if ($null -ne $ParseError) { $ParseError.Value = $errMsg }
        [Console]::Error.WriteLine("[WARN] POLICY_LAYER_INVALID: failed to parse $LayerName ($Path): $errMsg; skipped.")
        return $null
    }
}

function Resolve-AiSopStackPolicyPath {
    param(
        [Parameter(Mandatory)][string]$WorkspaceRoot,
        [ref]$ResolveError
    )
    $ws = try {
        Resolve-PhysicalPathIdentity -Path $WorkspaceRoot
    } catch {
        [System.IO.Path]::GetFullPath($WorkspaceRoot)
    }
    $defaultPath = Join-Path $ws ".ai-stack/stack-policy.json"
    $stackManifestPath = Join-Path $ws ".ai-stack/stack.json"
    if (Test-Path -LiteralPath $stackManifestPath -PathType Leaf) {
        try {
            $stackManifestObj = [System.IO.File]::ReadAllText($stackManifestPath) | ConvertFrom-Json
            if ($stackManifestObj.PSObject.Properties['entrypoints'] -and $null -ne $stackManifestObj.entrypoints -and $stackManifestObj.entrypoints.PSObject.Properties['policy']) {
                $relPol = ([string]$stackManifestObj.entrypoints.policy).Trim()
                if (-not [string]::IsNullOrWhiteSpace($relPol)) {
                    $stackDirPhys = Resolve-PhysicalPathIdentity -Path (Join-Path $ws ".ai-stack")
                    $candPol = Join-Path $stackDirPhys $relPol
                    if (Test-Path -LiteralPath $candPol -PathType Leaf) {
                        $candPhys = Resolve-PhysicalPathIdentity -Path $candPol
                        $cmpPol = if ([System.OperatingSystem]::IsWindows()) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
                        $stackPolPrefix = $stackDirPhys.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
                        if ($candPhys.StartsWith($stackPolPrefix, $cmpPol)) {
                            return $candPhys
                        }
                        if ($null -ne $ResolveError) { $ResolveError.Value = "stack.json entrypoints.policy '$relPol' escapes .ai-stack" }
                        return ""
                    }
                    # Explicit entrypoints.policy declared in stack.json is missing or escapes .ai-stack:
                    # refuse to silently fall back to a stale .ai-stack/stack-policy.json;
                    # Test-AiSopStackManifest surfaces STACK_ENTRYPOINT_MISSING / STACK_ENTRYPOINT_ESCAPE.
                    if ($null -ne $ResolveError) { $ResolveError.Value = "stack.json entrypoints.policy '$relPol' not found" }
                    return ""
                }
            }
        } catch {
            if ($null -ne $ResolveError) { $ResolveError.Value = "failed to parse .ai-stack/stack.json: $($_.Exception.Message)" }
            return ""
        }
    }
    return $defaultPath
}

function Get-AiSopEffectiveProjectPolicy {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$WorkspaceRoot
    )

    $ws = try {
        Resolve-PhysicalPathIdentity -Path $WorkspaceRoot
    } catch {
        [System.IO.Path]::GetFullPath($WorkspaceRoot)
    }

    $default = Get-AiSopDefaultProjectPolicy
    $effectiveProduction = [System.Collections.Generic.List[string]]::new()
    foreach ($p in @($default.productionPatterns)) {
        $effectiveProduction.Add([string]$p)
    }
    $effectiveRisk = [ordered]@{
        statePersistenceMutation = [System.Collections.Generic.List[string]]::new()
        typeExtension = [System.Collections.Generic.List[string]]::new()
        publicRouting = [System.Collections.Generic.List[string]]::new()
        compatConcurrency = [System.Collections.Generic.List[string]]::new()
        structuralConfig = [System.Collections.Generic.List[string]]::new()
        custom = [System.Collections.Generic.List[object]]::new()
    }
    foreach ($p in @($default.riskPatterns.statePersistenceMutation)) {
        $effectiveRisk.statePersistenceMutation.Add([string]$p)
    }
    $effectiveRequiredContext = [System.Collections.Generic.List[string]]::new()
    foreach ($f in @($default.requiredContextFiles)) {
        $effectiveRequiredContext.Add([string]$f)
    }
    $effectiveVcs = [ordered]@{
        collaborationMode = [string]$default.vcsDeliveryPolicy.collaborationMode
        hostCode = [string]$default.vcsDeliveryPolicy.hostCode
        aiWorkspace = [string]$default.vcsDeliveryPolicy.aiWorkspace
        aiSpecs = [string]$default.vcsDeliveryPolicy.aiSpecs
    }

    # Resolve L2 policy path from .ai-stack/stack.json entrypoints.policy when declared (contained inside .ai-stack)
    $l2ResolveErr = ""
    $l2PolicyPath = Resolve-AiSopStackPolicyPath -WorkspaceRoot $ws -ResolveError ([ref]$l2ResolveErr)

    # Ascending precedence: L1-local -> L2 -> L3
    $layers = @(
        [ordered]@{ Name = "L1-local"; Path = (Join-Path $ws ".ai-sop/config/project-policy.json") },
        [ordered]@{ Name = "L2-stack"; Path = $l2PolicyPath },
        [ordered]@{ Name = "L3-project"; Path = (Join-Path $ws ".ai-workspace/context/project-policy.json") }
    )

    $loadedSources = [System.Collections.Generic.List[string]]::new()
    $invalidSources = [System.Collections.Generic.List[object]]::new()
    $vcsDeliveryPolicySources = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrWhiteSpace($l2ResolveErr)) {
        $stackManifestPathForErr = Join-Path $ws ".ai-stack/stack.json"
        [Console]::Error.WriteLine("[WARN] POLICY_LAYER_INVALID: L2-stack ($stackManifestPathForErr) $l2ResolveErr; skipped.")
        $invalidSources.Add([pscustomobject][ordered]@{
            layer = "L2-stack"
            path = $stackManifestPathForErr
            error = $l2ResolveErr
        })
    }
    foreach ($layer in $layers) {
        if ([string]::IsNullOrWhiteSpace([string]$layer.Path)) { continue }
        $parseErr = ""
        $data = Read-AiSopPolicyLayerFile -Path $layer.Path -LayerName $layer.Name -ParseError ([ref]$parseErr)
        if ($null -eq $data) {
            if (-not [string]::IsNullOrWhiteSpace($parseErr)) {
                $invalidSources.Add([pscustomobject][ordered]@{
                    layer = $layer.Name
                    path = $layer.Path
                    error = $parseErr
                })
            }
            continue
        }
        $loadedSources.Add($layer.Path)

        # 1. productionPatterns (replaces baseline when explicitly specified; fail-closed if empty/all invalid)
        if ($data.Contains("productionPatterns") -and $null -ne $data["productionPatterns"]) {
            $validated = @(Get-AiSopValidatedRegexList -Patterns $data["productionPatterns"] -Source "$($layer.Name):productionPatterns")
            if ($validated.Count -eq 0) {
                [Console]::Error.WriteLine("[WARN] POLICY_PRODUCTION_PATTERNS_EMPTY: $($layer.Name) productionPatterns produced 0 valid pattern(s); preserving previous baseline to avoid fail-open.")
            } else {
                $effectiveProduction.Clear()
                foreach ($p in $validated) {
                    if (-not $effectiveProduction.Contains($p)) {
                        $effectiveProduction.Add($p)
                    }
                }
            }
        }

        # 2. additionalProductionPatterns (always appends to current baseline)
        if ($data.Contains("additionalProductionPatterns") -and $null -ne $data["additionalProductionPatterns"]) {
            $validated = @(Get-AiSopValidatedRegexList -Patterns $data["additionalProductionPatterns"] -Source "$($layer.Name):additionalProductionPatterns")
            foreach ($p in $validated) {
                if (-not $effectiveProduction.Contains($p)) {
                    $effectiveProduction.Add($p)
                }
            }
        }

        # 3. riskPatterns (additive per category; array shorthand maps to statePersistenceMutation)
        if ($data.Contains("riskPatterns") -and $null -ne $data["riskPatterns"]) {
            $rp = $data["riskPatterns"]
            if ($rp -is [System.Collections.IDictionary]) {
                foreach ($cat in @("statePersistenceMutation", "typeExtension", "publicRouting", "compatConcurrency", "structuralConfig")) {
                    if ($rp.Contains($cat) -and $null -ne $rp[$cat]) {
                        $validated = @(Get-AiSopValidatedRegexList -Patterns $rp[$cat] -Source "$($layer.Name):riskPatterns.$cat")
                        foreach ($p in $validated) {
                            if (-not $effectiveRisk[$cat].Contains($p)) {
                                $effectiveRisk[$cat].Add($p)
                            }
                        }
                    }
                }
                if ($rp.Contains("custom") -and $null -ne $rp["custom"]) {
                    foreach ($entry in @($rp["custom"])) {
                        if (
                            $entry -is [System.Collections.IDictionary] -and
                            $entry.Contains("trigger") -and
                            $entry.Contains("pattern") -and
                            -not [string]::IsNullOrWhiteSpace([string]$entry["trigger"]) -and
                            (Test-AiSopPolicyRegexValid -Pattern ([string]$entry["pattern"]) -Source "$($layer.Name):riskPatterns.custom.$($entry['trigger'])")
                        ) {
                            $trig = [string]$entry["trigger"]
                            $pat = [string]$entry["pattern"]
                            $det = if ($entry.Contains("detail") -and -not [string]::IsNullOrWhiteSpace([string]$entry["detail"])) { [string]$entry["detail"] } else { "Policy risk pattern matched: $trig" }
                            $dup = $false
                            foreach ($existing in $effectiveRisk.custom) {
                                if ($existing.trigger -ceq $trig -and $existing.pattern -ceq $pat) {
                                    $existing.detail = $det
                                    $dup = $true
                                    break
                                }
                            }
                            if (-not $dup) {
                                $effectiveRisk.custom.Add([ordered]@{
                                    trigger = $trig
                                    pattern = $pat
                                    detail = $det
                                })
                            }
                        }
                    }
                }
            } elseif ($rp -is [System.Collections.IList]) {
                $validated = @(Get-AiSopValidatedRegexList -Patterns $rp -Source "$($layer.Name):riskPatterns")
                foreach ($p in $validated) {
                    if (-not $effectiveRisk.statePersistenceMutation.Contains($p)) {
                        $effectiveRisk.statePersistenceMutation.Add($p)
                    }
                }
            } else {
                [Console]::Error.WriteLine("[WARN] POLICY_RISK_PATTERNS_INVALID: $($layer.Name) riskPatterns must be an object or array of regex strings; ignoring scalar value.")
            }
        }

        # 4. requiredContextFiles (override when specified; fail-closed if empty to avoid disabling context checks)
        if ($data.Contains("requiredContextFiles") -and $null -ne $data["requiredContextFiles"]) {
            $nextRequired = [System.Collections.Generic.List[string]]::new()
            foreach ($item in @($data["requiredContextFiles"])) {
                if ($item -is [string] -and -not [string]::IsNullOrWhiteSpace($item)) {
                    if (-not $nextRequired.Contains($item)) {
                        $nextRequired.Add($item)
                    }
                }
            }
            if ($nextRequired.Count -eq 0) {
                [Console]::Error.WriteLine("[WARN] POLICY_REQUIRED_CONTEXT_EMPTY: $($layer.Name) requiredContextFiles produced 0 valid file(s); preserving previous baseline.")
            } else {
                $effectiveRequiredContext.Clear()
                foreach ($item in $nextRequired) {
                    $effectiveRequiredContext.Add($item)
                }
            }
        }

        # 5. vcsDeliveryPolicy (key-level deep merge; strict key/casing/null/empty validation; case-sensitive mode defaulting)
        $exactVcsKey = $null
        foreach ($dk in @($data.Keys)) {
            $dkStr = [string]$dk
            if ($dkStr -ceq "vcsDeliveryPolicy") {
                $exactVcsKey = $dk
            } elseif ($dkStr -ieq "vcsDeliveryPolicy") {
                $errMsg = "invalid casing for key '$dkStr' (expected 'vcsDeliveryPolicy')"
                [Console]::Error.WriteLine("[WARN] POLICY_LAYER_INVALID: $($layer.Name) ($($layer.Path)) $errMsg; skipped.")
                $invalidSources.Add([pscustomobject][ordered]@{
                    layer = $layer.Name
                    path = $layer.Path
                    error = $errMsg
                })
            }
        }
        if ($null -ne $exactVcsKey) {
            $rawVcsVal = $data[$exactVcsKey]
            if ($null -eq $rawVcsVal -or $rawVcsVal -isnot [System.Collections.IDictionary]) {
                $errMsg = "vcsDeliveryPolicy is not a JSON object"
                [Console]::Error.WriteLine("[WARN] POLICY_LAYER_INVALID: $($layer.Name) ($($layer.Path)) $errMsg; skipped.")
                $invalidSources.Add([pscustomobject][ordered]@{
                    layer = $layer.Name
                    path = $layer.Path
                    error = $errMsg
                })
            } else {
                $v = $rawVcsVal
                $allowedVcsKeys = @("collaborationMode", "hostCode", "aiWorkspace", "aiSpecs")
                $exactVcs = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
                foreach ($rawKey in @($v.Keys)) {
                    $keyStr = [string]$rawKey
                    if ($keyStr -cnotin $allowedVcsKeys) {
                        $errMsg = "unknown vcsDeliveryPolicy key '$keyStr'"
                        [Console]::Error.WriteLine("[WARN] POLICY_LAYER_INVALID: $($layer.Name) ($($layer.Path)) $errMsg; skipped.")
                        $invalidSources.Add([pscustomobject][ordered]@{
                            layer = $layer.Name
                            path = $layer.Path
                            error = $errMsg
                        })
                    } else {
                        $exactVcs[$keyStr] = $v[$rawKey]
                    }
                }
                $layerContributedVcs = $false
                foreach ($k in $allowedVcsKeys) {
                    if ($exactVcs.ContainsKey($k)) {
                        $val = $exactVcs[$k]
                        if ($null -eq $val) {
                            $errMsg = "vcsDeliveryPolicy.$k must be a non-empty string (got null)"
                            [Console]::Error.WriteLine("[WARN] POLICY_LAYER_INVALID: $($layer.Name) ($($layer.Path)) $errMsg; skipped.")
                            $invalidSources.Add([pscustomobject][ordered]@{
                                layer = $layer.Name
                                path = $layer.Path
                                error = $errMsg
                            })
                        } elseif ($val -isnot [string]) {
                            $errMsg = "vcsDeliveryPolicy.$k must be a string"
                            [Console]::Error.WriteLine("[WARN] POLICY_LAYER_INVALID: $($layer.Name) ($($layer.Path)) $errMsg; skipped.")
                            $invalidSources.Add([pscustomobject][ordered]@{
                                layer = $layer.Name
                                path = $layer.Path
                                error = $errMsg
                            })
                        } elseif ([string]::IsNullOrWhiteSpace([string]$val)) {
                            $errMsg = "vcsDeliveryPolicy.$k must not be empty"
                            [Console]::Error.WriteLine("[WARN] POLICY_LAYER_INVALID: $($layer.Name) ($($layer.Path)) $errMsg; skipped.")
                            $invalidSources.Add([pscustomobject][ordered]@{
                                layer = $layer.Name
                                path = $layer.Path
                                error = $errMsg
                            })
                        } else {
                            $effectiveVcs[$k] = [string]$val
                            $layerContributedVcs = $true
                        }
                    }
                }
                $hasValidModeStr = $exactVcs.ContainsKey("collaborationMode") -and ($exactVcs["collaborationMode"] -is [string]) -and (-not [string]::IsNullOrWhiteSpace([string]$exactVcs["collaborationMode"]))
                if ($hasValidModeStr -and ([string]$exactVcs["collaborationMode"] -cin @("solo-unreviewed", "Solo"))) {
                    if (-not $exactVcs.ContainsKey("aiWorkspace")) {
                        $effectiveVcs["aiWorkspace"] = "shared-repo"
                    }
                    if (-not $exactVcs.ContainsKey("aiSpecs")) {
                        $effectiveVcs["aiSpecs"] = "shared-repo"
                    }
                } elseif ($hasValidModeStr -and ([string]$exactVcs["collaborationMode"] -cin @("team-reviewed", "Team"))) {
                    if ((-not $exactVcs.ContainsKey("aiWorkspace")) -and ($effectiveVcs["aiWorkspace"] -cin @("shared-repo", "solo-unreviewed"))) {
                        $effectiveVcs["aiWorkspace"] = "auto-push"
                    }
                    if ((-not $exactVcs.ContainsKey("aiSpecs")) -and ($effectiveVcs["aiSpecs"] -cin @("shared-repo", "solo-unreviewed"))) {
                        $effectiveVcs["aiSpecs"] = "auto-push"
                    }
                }
                if ($layerContributedVcs) {
                    $vcsDeliveryPolicySources.Add($layer.Path)
                }
            }
        }
    }

    return [pscustomobject][ordered]@{
        schemaVersion = "1.0"
        sources = $loadedSources.ToArray()
        invalidSources = $invalidSources.ToArray()
        vcsDeliveryPolicySources = $vcsDeliveryPolicySources.ToArray()
        productionPatterns = $effectiveProduction.ToArray()
        riskPatterns = [pscustomobject][ordered]@{
            statePersistenceMutation = $effectiveRisk.statePersistenceMutation.ToArray()
            typeExtension = $effectiveRisk.typeExtension.ToArray()
            publicRouting = $effectiveRisk.publicRouting.ToArray()
            compatConcurrency = $effectiveRisk.compatConcurrency.ToArray()
            structuralConfig = $effectiveRisk.structuralConfig.ToArray()
            custom = $effectiveRisk.custom.ToArray()
        }
        requiredContextFiles = $effectiveRequiredContext.ToArray()
        vcsDeliveryPolicy = [pscustomobject]$effectiveVcs
    }
}
