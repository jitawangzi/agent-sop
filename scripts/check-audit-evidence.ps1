#Requires -Version 7.0
<#
.SYNOPSIS
    领域中立的反证式审计证据卡（Proof-Carrying Audit）静态硬校验门禁（L1 通用底座）。
.DESCRIPTION
    核验正交窄域只读审计角色产出的 audit-evidence-card-*.json：
    1. 强校验 JSON 结构、角色标识符（支持 -AllowedRoles 白名单与 -RequiredRoles 必齐集合）、非空且无重复 checks[]（防敷衍 PASS）与合法 findings[]；
    2. 逐条核验 file 路径在源码根内物理存在（防路径穿越）、line 为真实非空非注释代码行（完整跟踪 C-family /*...*/、PowerShell 块/行注释与 Python/Shell # 行注释状态）、symbol 为大小写敏感的合法代码标识符且真实存在于去注释后的源码中；
    3. 核验 contractSourcesRead[] 契约/协议真源路径在源码根内物理存在（支持 -RequireContractSources 强制先读需求/设计/协议注释再审代码）与 finding.basis 合法性（防伪 CONFIRMED_RED）；
    4. 核验 CONFIRMED_RED 项必须附具体非空 reproTest，findings 若声明 symbol 亦执行存在性校验；
    5. 支持 -RequireCrossModel（强制审计与编码模型异构）与 -RequireConfirmedRedForFix（阻止未跑出 RED 复现的 HIGH 级猜测项直接触发改码）。
#>
[CmdletBinding()]
param(
    [string]$Feature = '',
    [string]$FindingsDir = '',
    [string[]]$CardPath = @(),
    [string]$SourceRoot = '',
    [string[]]$AllowedRoles = @(),
    [string[]]$RequiredRoles = @(),
    [switch]$RequireCrossModel,
    [switch]$RequireConfirmedRedForFix,
    [switch]$RequireContractSources
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$sopRoot = Split-Path -Parent $PSScriptRoot
$hostRoot = Split-Path -Parent $sopRoot
$effectiveSourceRoot = if ([string]::IsNullOrWhiteSpace($SourceRoot)) {
    [IO.Path]::GetFullPath($hostRoot)
} else {
    [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($SourceRoot))
}
$sourceRootPrefix = $effectiveSourceRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar

$allowedRoleSet = $null
if ($null -ne $AllowedRoles -and $AllowedRoles.Count -gt 0) {
    $allowedRoleSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($r in $AllowedRoles) {
        if ([string]::IsNullOrWhiteSpace($r)) { continue }
        foreach ($token in ($r -split ',')) {
            $t = $token.Trim()
            if (-not [string]::IsNullOrWhiteSpace($t)) {
                [void]$allowedRoleSet.Add($t)
            }
        }
    }
}

$requiredRoleList = [System.Collections.Generic.List[string]]::new()
if ($null -ne $RequiredRoles -and $RequiredRoles.Count -gt 0) {
    foreach ($r in $RequiredRoles) {
        if ([string]::IsNullOrWhiteSpace($r)) { continue }
        foreach ($token in ($r -split ',')) {
            $t = $token.Trim()
            if (-not [string]::IsNullOrWhiteSpace($t) -and -not $requiredRoleList.Contains($t)) {
                $requiredRoleList.Add($t)
            }
        }
    }
}

$forbiddenBareKeywords = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
foreach ($kw in @(
    'if', 'else', 'for', 'while', 'do', 'switch', 'case', 'default', 'break', 'continue', 'return',
    'try', 'catch', 'finally', 'throw', 'new', 'this', 'super', 'class', 'interface', 'enum', 'record',
    'public', 'private', 'protected', 'static', 'final', 'void', 'int', 'long', 'boolean', 'double',
    'float', 'byte', 'short', 'char', 'true', 'false', 'null', 'package', 'import', 'function', 'param',
    'def', 'pass', 'None', 'True', 'False', 'fn', 'let', 'mut', 'const', 'var', 'func', 'type', 'struct'
)) {
    [void]$forbiddenBareKeywords.Add($kw)
}

$sourceViewCache = @{}

function Build-SourceCodeView([string]$FullPath) {
    $rawLines = [IO.File]::ReadAllLines($FullPath, [Text.Encoding]::UTF8)
    $ext = [IO.Path]::GetExtension($FullPath).ToLowerInvariant()
    $isPowerShell = ($ext -in @('.ps1', '.psm1', '.psd1'))
    $isHashCommentLang = ($ext -in @('.py', '.sh', '.bash', '.zsh', '.rb', '.yaml', '.yml', '.toml'))
    $codeLines = New-Object string[] $rawLines.Length

    $inBlockComment = $false
    for ($row = 0; $row -lt $rawLines.Length; $row++) {
        $line = $rawLines[$row]
        $sb = [System.Text.StringBuilder]::new()
        $inSingleQuote = $false
        $inDoubleQuote = $false
        $len = $line.Length
        $i = 0

        while ($i -lt $len) {
            if ($inBlockComment) {
                if ($isPowerShell) {
                    if ($line[$i] -eq '#' -and ($i + 1) -lt $len -and $line[$i + 1] -eq '>') {
                        $inBlockComment = $false
                        $i += 2
                        continue
                    }
                } else {
                    if ($line[$i] -eq '*' -and ($i + 1) -lt $len -and $line[$i + 1] -eq '/') {
                        $inBlockComment = $false
                        $i += 2
                        continue
                    }
                }
                $i++
                continue
            }

            $ch = $line[$i]
            if ($inSingleQuote) {
                [void]$sb.Append($ch)
                if ($isPowerShell) {
                    if ($ch -eq "'") {
                        if (($i + 1) -lt $len -and $line[$i + 1] -eq "'") {
                            [void]$sb.Append("'")
                            $i += 2
                            continue
                        }
                        $inSingleQuote = $false
                    }
                } else {
                    if ($ch -eq '\' -and ($i + 1) -lt $len) {
                        [void]$sb.Append($line[$i + 1])
                        $i += 2
                        continue
                    }
                    if ($ch -eq "'") {
                        $inSingleQuote = $false
                    }
                }
                $i++
                continue
            }

            if ($inDoubleQuote) {
                [void]$sb.Append($ch)
                if ($isPowerShell) {
                    if ($ch -eq '`' -and ($i + 1) -lt $len) {
                        [void]$sb.Append($line[$i + 1])
                        $i += 2
                        continue
                    }
                    if ($ch -eq '"') {
                        $inDoubleQuote = $false
                    }
                } else {
                    if ($ch -eq '\' -and ($i + 1) -lt $len) {
                        [void]$sb.Append($line[$i + 1])
                        $i += 2
                        continue
                    }
                    if ($ch -eq '"') {
                        $inDoubleQuote = $false
                    }
                }
                $i++
                continue
            }

            if ($isPowerShell) {
                if ($ch -eq '<' -and ($i + 1) -lt $len -and $line[$i + 1] -eq '#') {
                    $inBlockComment = $true
                    $i += 2
                    continue
                }
                if ($ch -eq '#') {
                    break
                }
            } elseif ($isHashCommentLang) {
                if ($ch -eq '#') {
                    break
                }
            } else {
                if ($ch -eq '/' -and ($i + 1) -lt $len -and $line[$i + 1] -eq '/') {
                    break
                }
                if ($ch -eq '/' -and ($i + 1) -lt $len -and $line[$i + 1] -eq '*') {
                    $inBlockComment = $true
                    $i += 2
                    continue
                }
            }

            if ($ch -eq "'") {
                $inSingleQuote = $true
                [void]$sb.Append($ch)
                $i++
                continue
            }
            if ($ch -eq '"') {
                $inDoubleQuote = $true
                [void]$sb.Append($ch)
                $i++
                continue
            }

            [void]$sb.Append($ch)
            $i++
        }
        $codeLines[$row] = $sb.ToString()
    }

    return [pscustomobject]@{
        RawLines  = $rawLines
        CodeLines = $codeLines
        CodeText  = ($codeLines -join "`n")
    }
}

function Get-ValidatedSourceView([string]$RelFile, [string]$CardFile) {
    if ([string]::IsNullOrWhiteSpace($RelFile) -or $RelFile -match 'TODO_AUDIT_') {
        throw "AUDIT_EVIDENCE_INVALID_FILE: Empty or placeholder file path '$RelFile' in $CardFile"
    }
    if ([IO.Path]::IsPathRooted($RelFile) -or $RelFile -match '(^|[\\/])\.\.([\\/]|$)') {
        throw "AUDIT_EVIDENCE_PATH_TRAVERSAL: File path '$RelFile' must be relative without '..' in $CardFile"
    }
    $fullPath = [IO.Path]::GetFullPath((Join-Path $effectiveSourceRoot $RelFile))
    if (-not $fullPath.StartsWith($sourceRootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "AUDIT_EVIDENCE_PATH_TRAVERSAL: Resolved path '$fullPath' escapes source root in $CardFile"
    }
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
        throw "AUDIT_EVIDENCE_FILE_NOT_FOUND: Source file '$RelFile' does not exist under '$effectiveSourceRoot' (card: $CardFile)"
    }
    if (-not $sourceViewCache.ContainsKey($fullPath)) {
        $sourceViewCache[$fullPath] = Build-SourceCodeView -FullPath $fullPath
    }
    return $sourceViewCache[$fullPath]
}

function Assert-ContractSourcesRead([psobject]$Parsed, [string]$CardFile) {
    $hasProp = ($null -ne $Parsed.PSObject.Properties['contractSourcesRead'])
    if (-not $hasProp) {
        if ($RequireContractSources.IsPresent) {
            throw "AUDIT_EVIDENCE_MISSING_CONTRACT_SOURCES: contractSourcesRead[] is required under -RequireContractSources in $CardFile"
        }
        return
    }
    if (-not ($Parsed.contractSourcesRead -is [array]) -or $Parsed.contractSourcesRead.Count -eq 0) {
        throw "AUDIT_EVIDENCE_MISSING_CONTRACT_SOURCES: contractSourcesRead[] must be a non-empty array of read spec/contract/interface files in $CardFile"
    }
    $realFileCount = 0
    foreach ($entry in $Parsed.contractSourcesRead) {
        $raw = [string]$entry
        if ([string]::IsNullOrWhiteSpace($raw) -or $raw -match 'TODO_AUDIT_|^TODO$') {
            throw "AUDIT_EVIDENCE_INVALID_CONTRACT_SOURCE: Empty or placeholder contract source '$raw' in $CardFile"
        }
        $trimmed = $raw.Trim()
        if ($trimmed -ieq 'spec:none') {
            continue
        }
        if ([IO.Path]::IsPathRooted($trimmed) -or $trimmed -match '(^|[\\/])\.\.([\\/]|$)') {
            throw "AUDIT_EVIDENCE_PATH_TRAVERSAL: Contract source '$trimmed' must be relative without '..' in $CardFile"
        }
        $fullPath = [IO.Path]::GetFullPath((Join-Path $effectiveSourceRoot $trimmed))
        if (-not $fullPath.StartsWith($sourceRootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "AUDIT_EVIDENCE_PATH_TRAVERSAL: Resolved contract source '$fullPath' escapes source root in $CardFile"
        }
        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
            throw "AUDIT_EVIDENCE_CONTRACT_SOURCE_NOT_FOUND: Contract/interface file '$trimmed' does not exist under '$effectiveSourceRoot' (card: $CardFile)"
        }
        $realFileCount++
    }
    if ($realFileCount -eq 0) {
        throw "AUDIT_EVIDENCE_MISSING_CONTRACT_SOURCES: contractSourcesRead[] must include at least one existing spec or interface/protocol file in $CardFile"
    }
}

function Assert-RealCodeLine([psobject]$SourceView, [object]$LineObj, [string]$RelFile, [string]$CardFile) {
    if ($null -eq $LineObj -or (-not ($LineObj -is [int] -or $LineObj -is [long]))) {
        throw "AUDIT_EVIDENCE_INVALID_LINE: Line number must be a positive integer for '$RelFile' in $CardFile"
    }
    $lineLong = [long]$LineObj
    $totalLines = [long]$SourceView.RawLines.Length
    if ($lineLong -lt 1L -or $lineLong -gt $totalLines) {
        throw "AUDIT_EVIDENCE_LINE_OUT_OF_RANGE: Line $lineLong is out of range (1..$totalLines) for '$RelFile' in $CardFile"
    }
    $lineIdx = [int]($lineLong - 1L)
    $codeOnly = $SourceView.CodeLines[$lineIdx].Trim()
    if ([string]::IsNullOrWhiteSpace($codeOnly)) {
        $rawSnippet = $SourceView.RawLines[$lineIdx].Trim()
        throw "AUDIT_EVIDENCE_NON_CODE_LINE: Line $lineLong of '$RelFile' is blank or comment-only ('$rawSnippet') in $CardFile"
    }
}

function Assert-SymbolExistsInSource([psobject]$SourceView, [string]$Symbol, [string]$RelFile, [string]$CardFile) {
    if ([string]::IsNullOrWhiteSpace($Symbol) -or $Symbol -match 'TODO_AUDIT_|^TODO$') {
        throw "AUDIT_EVIDENCE_INVALID_SYMBOL: Empty or placeholder symbol '$Symbol' for '$RelFile' in $CardFile"
    }
    $trimmed = $Symbol.Trim()
    if ($trimmed -notmatch '^[A-Za-z_$][A-Za-z0-9_$.#-]*$') {
        throw "AUDIT_EVIDENCE_INVALID_SYMBOL: Symbol '$trimmed' is not a valid code identifier for '$RelFile' in $CardFile"
    }
    $lookupToken = $trimmed
    if ($trimmed.Contains('#')) {
        $parts = $trimmed -split '#', 2
        if ([string]::IsNullOrWhiteSpace($parts[0]) -or [string]::IsNullOrWhiteSpace($parts[1])) {
            throw "AUDIT_EVIDENCE_INVALID_SYMBOL: Malformed qualified symbol '$trimmed' for '$RelFile' in $CardFile"
        }
        $lookupToken = $parts[1]
    }
    if ($forbiddenBareKeywords.Contains($lookupToken)) {
        throw "AUDIT_EVIDENCE_INVALID_SYMBOL: Bare language keyword '$lookupToken' cannot be used as an audit symbol in $CardFile"
    }
    $pattern = '(?<![A-Za-z0-9_$-])' + [regex]::Escape($lookupToken) + '(?![A-Za-z0-9_$-])'
    if ($SourceView.CodeText -cnotmatch $pattern) {
        throw "AUDIT_EVIDENCE_SYMBOL_NOT_FOUND: Symbol '$trimmed' (case-sensitive) not found in non-comment code of '$RelFile' (card: $CardFile)"
    }
}

function Resolve-TargetCards {
    $resolvedList = [System.Collections.Generic.List[string]]::new()
    if ($null -ne $CardPath -and $CardPath.Count -gt 0) {
        foreach ($cp in $CardPath) {
            if ([string]::IsNullOrWhiteSpace($cp)) { continue }
            $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($cp)
            if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
                throw "AUDIT_EVIDENCE_CARD_NOT_FOUND: Evidence card not found: '$full'"
            }
            $resolvedList.Add($full)
        }
        if ($resolvedList.Count -eq 0) {
            throw 'AUDIT_EVIDENCE_NO_CARDS: -CardPath did not contain any valid file path'
        }
        return $resolvedList.ToArray()
    }

    $dirToScan = ''
    if (-not [string]::IsNullOrWhiteSpace($FindingsDir)) {
        $dirToScan = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($FindingsDir)
    } elseif (-not [string]::IsNullOrWhiteSpace($Feature)) {
        if ($Feature -notmatch '^[A-Za-z0-9][A-Za-z0-9_-]*$') {
            throw "AUDIT_EVIDENCE_INVALID_FEATURE: -Feature '$Feature' must be a single alphanumeric feature directory name"
        }
        $dirToScan = Join-Path $hostRoot ".ai-specs/features/$Feature/findings"
    } elseif (-not [string]::IsNullOrWhiteSpace($env:AI_SOP_SPEC_DIR)) {
        $dirToScan = Join-Path $env:AI_SOP_SPEC_DIR 'findings'
    } else {
        throw 'AUDIT_EVIDENCE_TARGET_MISSING: Provide -CardPath, -FindingsDir, -Feature, or run with AI_SOP_SPEC_DIR set.'
    }

    if (-not (Test-Path -LiteralPath $dirToScan -PathType Container)) {
        throw "AUDIT_EVIDENCE_DIR_NOT_FOUND: Findings directory not found: '$dirToScan'"
    }
    foreach ($f in (Get-ChildItem -LiteralPath $dirToScan -File -Filter 'audit-evidence-card-*.json' | Sort-Object Name)) {
        $resolvedList.Add($f.FullName)
    }
    if ($resolvedList.Count -eq 0) {
        throw "AUDIT_EVIDENCE_NO_CARDS: No audit-evidence-card-*.json files found under '$dirToScan'"
    }
    return $resolvedList.ToArray()
}

$cards = Resolve-TargetCards
$seenRoles = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
$totalChecks = 0
$totalFindings = 0
$confirmedRedCount = 0
$unprovenHighCount = 0

foreach ($cardFile in $cards) {
    $rawJson = [IO.File]::ReadAllText($cardFile, [Text.Encoding]::UTF8)
    $parsed = $null
    try {
        $parsed = ConvertFrom-Json -InputObject $rawJson -ErrorAction Stop
    } catch {
        throw "AUDIT_EVIDENCE_INVALID_JSON: Failed to parse '$cardFile': $($_.Exception.Message)"
    }

    if ($null -eq $parsed -or $parsed.schemaVersion -ne '1.0') {
        throw "AUDIT_EVIDENCE_INVALID_SCHEMA_VERSION: schemaVersion must be '1.0' in $cardFile"
    }
    $role = [string]$parsed.auditorRole
    if ([string]::IsNullOrWhiteSpace($role) -or $role -cnotmatch '^[A-Z][A-Z0-9_]{1,63}$') {
        throw "AUDIT_EVIDENCE_INVALID_ROLE: auditorRole '$role' must match ^[A-Z][A-Z0-9_]{1,63}$ in $cardFile"
    }
    if ($null -ne $allowedRoleSet -and -not $allowedRoleSet.Contains($role)) {
        throw "AUDIT_EVIDENCE_INVALID_ROLE: auditorRole '$role' is not in AllowedRoles ($((@($allowedRoleSet) | Sort-Object) -join ', ')) in $cardFile"
    }
    if (-not $seenRoles.Add($role)) {
        throw "AUDIT_EVIDENCE_DUPLICATE_ROLE: Duplicate auditorRole '$role' across cards (detected in $cardFile)"
    }

    Assert-ContractSourcesRead -Parsed $parsed -CardFile $cardFile

    $auditorModel = [string]$parsed.auditorModel
    $implementerModel = [string]$parsed.implementerModel
    if ($RequireCrossModel.IsPresent) {
        if ([string]::IsNullOrWhiteSpace($auditorModel) -or $auditorModel -match 'TODO_AUDIT_') {
            throw "AUDIT_EVIDENCE_MISSING_AUDITOR_MODEL: auditorModel is required under -RequireCrossModel in $cardFile"
        }
        if ([string]::IsNullOrWhiteSpace($implementerModel) -or $implementerModel -match 'TODO_AUDIT_') {
            throw "AUDIT_EVIDENCE_MISSING_IMPLEMENTER_MODEL: implementerModel is required under -RequireCrossModel in $cardFile"
        }
        if ($auditorModel.Trim() -ieq $implementerModel.Trim()) {
            throw "AUDIT_EVIDENCE_SAME_MODEL_VIOLATION: auditorModel ('$auditorModel') must differ from implementerModel ('$implementerModel') under -RequireCrossModel in $cardFile"
        }
    }

    if ($null -eq $parsed.PSObject.Properties['checks'] -or -not ($parsed.checks -is [array]) -or $parsed.checks.Count -eq 0) {
        throw "AUDIT_EVIDENCE_EMPTY_CHECKS: checks[] must be a non-empty array of verified code locations in $cardFile"
    }
    $seenCheckKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($chk in $parsed.checks) {
        if ([string]::IsNullOrWhiteSpace([string]$chk.protocol) -or [string]$chk.protocol -match 'TODO_AUDIT_') {
            throw "AUDIT_EVIDENCE_INVALID_CHECK_PROTOCOL: check.protocol must be non-empty concrete entry name in $cardFile"
        }
        if ([string]::IsNullOrWhiteSpace([string]$chk.checkPoint) -or [string]$chk.checkPoint -match 'TODO_AUDIT_') {
            throw "AUDIT_EVIDENCE_INVALID_CHECK_POINT: check.checkPoint must be non-empty in $cardFile"
        }
        $verdict = [string]$chk.verdict
        if ($verdict -notin @('OK', 'RISK')) {
            throw "AUDIT_EVIDENCE_INVALID_VERDICT: check.verdict '$verdict' must be 'OK' or 'RISK' in $cardFile"
        }
        $chkKey = "{0}|{1}|{2}|{3}|{4}" -f ([string]$chk.protocol).Trim(), ([string]$chk.checkPoint).Trim(), ([string]$chk.file).Trim().Replace('\', '/'), [string]$chk.line, ([string]$chk.symbol).Trim()
        if (-not $seenCheckKeys.Add($chkKey)) {
            throw "AUDIT_EVIDENCE_DUPLICATE_CHECK: Duplicate check entry '$chkKey' in $cardFile"
        }
        $srcView = Get-ValidatedSourceView -RelFile ([string]$chk.file) -CardFile $cardFile
        Assert-RealCodeLine -SourceView $srcView -LineObj $chk.line -RelFile ([string]$chk.file) -CardFile $cardFile
        Assert-SymbolExistsInSource -SourceView $srcView -Symbol ([string]$chk.symbol) -RelFile ([string]$chk.file) -CardFile $cardFile
        $totalChecks++
    }

    if ($null -eq $parsed.PSObject.Properties['findings'] -or -not ($parsed.findings -is [array])) {
        throw "AUDIT_EVIDENCE_INVALID_FINDINGS: findings[] must be an array (may be empty) in $cardFile"
    }
    $seenFindingIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($fd in $parsed.findings) {
        $fid = [string]$fd.id
        if ([string]::IsNullOrWhiteSpace($fid) -or $fid -match 'TODO_AUDIT_') {
            throw "AUDIT_EVIDENCE_INVALID_FINDING_ID: finding.id must be non-empty in $cardFile"
        }
        if (-not $seenFindingIds.Add($fid)) {
            throw "AUDIT_EVIDENCE_DUPLICATE_FINDING_ID: Duplicate finding.id '$fid' in $cardFile"
        }
        $sev = [string]$fd.severity
        if ($sev -notin @('HIGH', 'MEDIUM', 'LOW')) {
            throw "AUDIT_EVIDENCE_INVALID_SEVERITY: finding '$fid' severity '$sev' must be HIGH, MEDIUM, or LOW in $cardFile"
        }
        if ([string]::IsNullOrWhiteSpace([string]$fd.summary) -or [string]$fd.summary -match 'TODO_AUDIT_') {
            throw "AUDIT_EVIDENCE_INVALID_SUMMARY: finding '$fid' summary must be non-empty in $cardFile"
        }
        $hasBasis = ($null -ne $fd.PSObject.Properties['basis'])
        $basisStr = if ($hasBasis) { [string]$fd.basis } else { '' }
        if ($hasBasis -and ([string]::IsNullOrWhiteSpace($basisStr) -or $basisStr -match 'TODO_AUDIT_|^TODO$')) {
            throw "AUDIT_EVIDENCE_INVALID_BASIS: finding '$fid' basis must be concrete safety invariant or contract clause in $cardFile"
        }
        $proofStatus = [string]$fd.proofStatus
        if ($proofStatus -notin @('UNPROVEN_OBSERVATION', 'CONFIRMED_RED')) {
            throw "AUDIT_EVIDENCE_INVALID_PROOF_STATUS: finding '$fid' proofStatus '$proofStatus' must be UNPROVEN_OBSERVATION or CONFIRMED_RED in $cardFile"
        }
        $reproTest = [string]$fd.reproTest
        if ($proofStatus -eq 'CONFIRMED_RED') {
            if ([string]::IsNullOrWhiteSpace($reproTest) -or $reproTest -match 'TODO_AUDIT_|^TODO$') {
                throw "AUDIT_EVIDENCE_MISSING_REPRO_TEST: CONFIRMED_RED finding '$fid' must provide concrete reproTest in $cardFile"
            }
            if ($RequireContractSources.IsPresent -and $RequireConfirmedRedForFix.IsPresent -and [string]::IsNullOrWhiteSpace($basisStr)) {
                throw "AUDIT_EVIDENCE_MISSING_FINDING_BASIS: CONFIRMED_RED finding '$fid' must specify basis (safety invariant or contract clause) under -RequireContractSources -RequireConfirmedRedForFix in $cardFile"
            }
            $confirmedRedCount++
        } elseif ($sev -eq 'HIGH') {
            $unprovenHighCount++
            if ($RequireConfirmedRedForFix.IsPresent) {
                throw "AUDIT_EVIDENCE_UNPROVEN_HIGH_FINDING: HIGH finding '$fid' is still UNPROVEN_OBSERVATION; reproduce a real RED test before editing production source ($cardFile)"
            }
        }
        $fdView = Get-ValidatedSourceView -RelFile ([string]$fd.file) -CardFile $cardFile
        Assert-RealCodeLine -SourceView $fdView -LineObj $fd.line -RelFile ([string]$fd.file) -CardFile $cardFile
        if ($null -ne $fd.PSObject.Properties['symbol'] -and -not [string]::IsNullOrWhiteSpace([string]$fd.symbol)) {
            Assert-SymbolExistsInSource -SourceView $fdView -Symbol ([string]$fd.symbol) -RelFile ([string]$fd.file) -CardFile $cardFile
        }
        $totalFindings++
    }
}

if ($requiredRoleList.Count -gt 0) {
    $missingRoles = [System.Collections.Generic.List[string]]::new()
    foreach ($reqRole in $requiredRoleList) {
        if (-not $seenRoles.Contains($reqRole)) {
            $missingRoles.Add($reqRole)
        }
    }
    if ($missingRoles.Count -gt 0) {
        throw ("AUDIT_EVIDENCE_MISSING_ROLES: Missing required orthogonal hunter role(s): {0}" -f ($missingRoles -join ', '))
    }
}

Write-Output ("AUDIT_EVIDENCE_CHECK_PASS: cards={0} roles={1} checks={2} findings={3} confirmedRed={4} unprovenHigh={5}" -f $cards.Count, (($seenRoles | Sort-Object) -join ','), $totalChecks, $totalFindings, $confirmedRedCount, $unprovenHighCount)
exit 0
