#Requires -Version 7.0
<#
.SYNOPSIS
    领域中立的反证式审计证据卡（Proof-Carrying Audit）静态硬校验门禁（L1 通用底座）。
.DESCRIPTION
    核验正交窄域只读审计角色产出的 audit-evidence-card-*.json：
    1. 强校验 JSON 结构、角色标识符（支持 -AllowedRoles 白名单与 -RequiredRoles 必齐集合）、非空且无重复 checks[]（防敷衍 PASS）与合法 findings[]；
    2. 逐条核验 file 路径在源码根内物理存在（防路径穿越）、line 为真实非空非注释代码行（完整跟踪 C-family /*...*/、PowerShell 块/行注释与 Python/Shell # 行注释状态）、symbol 为大小写敏感的合法代码标识符且真实存在于去注释后的源码中；
    3. 核验 contractSourcesRead[] 契约/协议真源路径类型、去重、无占位符、物理存在且不得与被审源码文件重合（支持 -RequireContractSources 与 -ForbiddenContractSourcePatterns）；
    4. 核验 CONFIRMED_RED 项无条件必须附具体非空 reproTest 与权威依据 basis（防伪 CONFIRMED_RED），findings 若声明 symbol 亦执行存在性校验；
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
    [string[]]$ForbiddenContractSourcePatterns = @(),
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

function Test-IsPlaceholderText([string]$Trimmed) {
    if ([string]::IsNullOrWhiteSpace($Trimmed)) { return $true }
    if ($Trimmed -match 'TODO_AUDIT_') { return $true }
    if ($Trimmed -match '(?i)^TODO(?:\s*:|\s|$)') { return $true }
    return $false
}

function Build-SourceCodeView([string]$FullPath) {
    $rawLines = [IO.File]::ReadAllLines($FullPath, [Text.Encoding]::UTF8)
    $ext = [IO.Path]::GetExtension($FullPath).ToLowerInvariant()
    $isPowerShell = ($ext -in @('.ps1', '.psm1', '.psd1'))
    $isHashCommentLang = ($ext -in @('.py', '.sh', '.bash', '.zsh', '.rb', '.yaml', '.yml', '.toml'))
    $isPython = ($ext -eq '.py')
    $codeLines = New-Object string[] $rawLines.Length

    $inBlockComment = $false
    $inTripleDoubleQuote = $false
    $inTripleSingleQuote = $false
    $inPsHereDouble = $false
    $inPsHereSingle = $false

    for ($row = 0; $row -lt $rawLines.Length; $row++) {
        $line = $rawLines[$row]
        $sb = [System.Text.StringBuilder]::new()
        $inSingleQuote = $false
        $inDoubleQuote = $false
        $len = $line.Length
        $i = 0

        # PowerShell 多行 here-string 结束标记必须位于行首（"@ 或 '@）
        if ($inPsHereDouble) {
            if ($line -match '^"@') {
                $inPsHereDouble = $false
                [void]$sb.Append('""')
                $i = 2
            } else {
                $codeLines[$row] = if ([string]::IsNullOrWhiteSpace($line)) { '' } else { '""' }
                continue
            }
        } elseif ($inPsHereSingle) {
            if ($line -match "^'@") {
                $inPsHereSingle = $false
                [void]$sb.Append("''")
                $i = 2
            } else {
                $codeLines[$row] = if ([string]::IsNullOrWhiteSpace($line)) { '' } else { "''" }
                continue
            }
        }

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

            if ($inTripleDoubleQuote) {
                if ($line[$i] -eq '\' -and ($i + 1) -lt $len) {
                    $i += 2
                    continue
                }
                if ($line[$i] -eq '"' -and ($i + 2) -lt $len -and $line[$i + 1] -eq '"' -and $line[$i + 2] -eq '"') {
                    $inTripleDoubleQuote = $false
                    [void]$sb.Append('""')
                    $i += 3
                    continue
                }
                $i++
                continue
            }

            if ($inTripleSingleQuote) {
                if ($line[$i] -eq '\' -and ($i + 1) -lt $len) {
                    $i += 2
                    continue
                }
                if ($line[$i] -eq "'" -and ($i + 2) -lt $len -and $line[$i + 1] -eq "'" -and $line[$i + 2] -eq "'") {
                    $inTripleSingleQuote = $false
                    [void]$sb.Append("''")
                    $i += 3
                    continue
                }
                $i++
                continue
            }

            $ch = $line[$i]
            if ($inSingleQuote) {
                if ($isPowerShell) {
                    if ($ch -eq "'") {
                        if (($i + 1) -lt $len -and $line[$i + 1] -eq "'") {
                            $i += 2
                            continue
                        }
                        [void]$sb.Append("'")
                        $inSingleQuote = $false
                    }
                } else {
                    if ($ch -eq '\' -and ($i + 1) -lt $len) {
                        $i += 2
                        continue
                    }
                    if ($ch -eq "'") {
                        [void]$sb.Append("'")
                        $inSingleQuote = $false
                    }
                }
                $i++
                continue
            }

            if ($inDoubleQuote) {
                if ($isPowerShell) {
                    if ($ch -eq '`' -and ($i + 1) -lt $len) {
                        $i += 2
                        continue
                    }
                    if ($ch -eq '"') {
                        if (($i + 1) -lt $len -and $line[$i + 1] -eq '"') {
                            $i += 2
                            continue
                        }
                        [void]$sb.Append('"')
                        $inDoubleQuote = $false
                    }
                } else {
                    if ($ch -eq '\' -and ($i + 1) -lt $len) {
                        $i += 2
                        continue
                    }
                    if ($ch -eq '"') {
                        [void]$sb.Append('"')
                        $inDoubleQuote = $false
                    }
                }
                $i++
                continue
            }

            if ($isPowerShell) {
                if ($ch -eq '@' -and ($i + 1) -lt $len -and $line[$i + 1] -eq '"' -and ($i + 2 -eq $len -or $line.Substring($i + 2) -match '^\s*$')) {
                    $inPsHereDouble = $true
                    [void]$sb.Append('""')
                    break
                }
                if ($ch -eq '@' -and ($i + 1) -lt $len -and $line[$i + 1] -eq "'" -and ($i + 2 -eq $len -or $line.Substring($i + 2) -match '^\s*$')) {
                    $inPsHereSingle = $true
                    [void]$sb.Append("''")
                    break
                }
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

            if (-not $isPowerShell -and $ch -eq '"' -and ($i + 2) -lt $len -and $line[$i + 1] -eq '"' -and $line[$i + 2] -eq '"') {
                $inTripleDoubleQuote = $true
                [void]$sb.Append('""')
                $i += 3
                continue
            }
            if ($isPython -and $ch -eq "'" -and ($i + 2) -lt $len -and $line[$i + 1] -eq "'" -and $line[$i + 2] -eq "'") {
                $inTripleSingleQuote = $true
                [void]$sb.Append("''")
                $i += 3
                continue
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
        $lineResult = $sb.ToString()
        if ([string]::IsNullOrWhiteSpace($lineResult) -and ($inTripleDoubleQuote -or $inTripleSingleQuote) -and -not [string]::IsNullOrWhiteSpace($line)) {
            $lineResult = '""'
        }
        $codeLines[$row] = $lineResult
    }

    return [pscustomobject]@{
        FullPath     = $FullPath
        CanonicalRel = [IO.Path]::GetRelativePath($effectiveSourceRoot, $FullPath).Replace('\', '/')
        RawLines     = $rawLines
        CodeLines    = $codeLines
        CodeText     = ($codeLines -join "`n")
    }
}

function Get-ValidatedSourceView([object]$RelFileObj, [string]$CardFile) {
    if ($null -eq $RelFileObj -or $RelFileObj -isnot [string]) {
        throw "AUDIT_EVIDENCE_INVALID_FILE: File path must be a non-empty string in $CardFile"
    }
    $RelFile = $RelFileObj.Trim()
    if (Test-IsPlaceholderText $RelFile) {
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

function Resolve-ContractSourcesRead([psobject]$Parsed, [string]$CardFile) {
    $resolvedRealPaths = [System.Collections.Generic.List[string]]::new()
    $hasProp = ($null -ne $Parsed.PSObject.Properties['contractSourcesRead'])
    if (-not $hasProp) {
        if ($RequireContractSources.IsPresent) {
            throw "AUDIT_EVIDENCE_MISSING_CONTRACT_SOURCES: contractSourcesRead[] is required under -RequireContractSources in $CardFile"
        }
        return ,$resolvedRealPaths
    }
    if ($null -eq $Parsed.contractSourcesRead -or -not ($Parsed.contractSourcesRead -is [array]) -or $Parsed.contractSourcesRead.Count -eq 0) {
        throw "AUDIT_EVIDENCE_MISSING_CONTRACT_SOURCES: contractSourcesRead[] must be a non-empty array of read spec/contract/interface files in $CardFile"
    }
    $seenEntries = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $Parsed.contractSourcesRead) {
        if ($null -eq $entry -or $entry -isnot [string]) {
            throw "AUDIT_EVIDENCE_INVALID_CONTRACT_SOURCE: Every entry in contractSourcesRead[] must be a string in $CardFile"
        }
        $trimmed = $entry.Trim()
        if (Test-IsPlaceholderText $trimmed) {
            throw "AUDIT_EVIDENCE_INVALID_CONTRACT_SOURCE: Empty or placeholder contract source '$entry' in $CardFile"
        }
        if ($trimmed -ieq 'spec:none') {
            if (-not $seenEntries.Add('spec:none')) {
                throw "AUDIT_EVIDENCE_DUPLICATE_CONTRACT_SOURCE: Duplicate contract source 'spec:none' in $CardFile"
            }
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
        $canonicalRel = [IO.Path]::GetRelativePath($effectiveSourceRoot, $fullPath).Replace('\', '/')
        if (-not $seenEntries.Add($canonicalRel)) {
            throw "AUDIT_EVIDENCE_DUPLICATE_CONTRACT_SOURCE: Duplicate contract source '$canonicalRel' in $CardFile"
        }
        foreach ($forbiddenPat in $ForbiddenContractSourcePatterns) {
            if (-not [string]::IsNullOrWhiteSpace($forbiddenPat) -and $canonicalRel -match $forbiddenPat) {
                throw "AUDIT_EVIDENCE_CONTRACT_SOURCE_FORBIDDEN: Contract source '$canonicalRel' matches forbidden implementation pattern '$forbiddenPat' in $CardFile"
            }
        }
        $resolvedRealPaths.Add($fullPath)
    }
    if ($resolvedRealPaths.Count -eq 0) {
        throw "AUDIT_EVIDENCE_MISSING_CONTRACT_SOURCES: contractSourcesRead[] must include at least one existing spec or interface/protocol file in $CardFile"
    }
    return ,$resolvedRealPaths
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

function Assert-SymbolExistsInSource([psobject]$SourceView, [object]$SymbolObj, [string]$RelFile, [string]$CardFile) {
    if ($null -eq $SymbolObj -or $SymbolObj -isnot [string]) {
        throw "AUDIT_EVIDENCE_INVALID_SYMBOL: Symbol must be a non-empty string for '$RelFile' in $CardFile"
    }
    $trimmed = $SymbolObj.Trim()
    if (Test-IsPlaceholderText $trimmed) {
        throw "AUDIT_EVIDENCE_INVALID_SYMBOL: Empty or placeholder symbol '$SymbolObj' for '$RelFile' in $CardFile"
    }
    if ($trimmed -notmatch '^[A-Za-z_$][A-Za-z0-9_$.#-]*$' -or $trimmed -match '(^\.|\.$|\.\.)') {
        throw "AUDIT_EVIDENCE_INVALID_SYMBOL: Symbol '$trimmed' is not a valid code identifier for '$RelFile' in $CardFile"
    }
    $tokensToVerify = [System.Collections.Generic.List[string]]::new()
    if ($trimmed.Contains('#')) {
        $allHashParts = $trimmed -split '#'
        if ($allHashParts.Count -ne 2 -or [string]::IsNullOrWhiteSpace($allHashParts[0]) -or [string]::IsNullOrWhiteSpace($allHashParts[1])) {
            throw "AUDIT_EVIDENCE_INVALID_SYMBOL: Malformed qualified symbol '$trimmed' for '$RelFile' in $CardFile"
        }
        $ownerRaw = $allHashParts[0]
        $memberRaw = $allHashParts[1]
        if ($ownerRaw -match '(^\.|\.$|\.\.)' -or $memberRaw -match '(^\.|\.$|\.\.)') {
            throw "AUDIT_EVIDENCE_INVALID_SYMBOL: Malformed qualified symbol '$trimmed' for '$RelFile' in $CardFile"
        }
        $ownerLeaf = if ($ownerRaw.Contains('.')) { ($ownerRaw -split '\.')[-1] } else { $ownerRaw }
        if ([string]::IsNullOrWhiteSpace($ownerLeaf) -or $forbiddenBareKeywords.Contains($ownerLeaf)) {
            throw "AUDIT_EVIDENCE_INVALID_SYMBOL: Invalid owner token '$ownerRaw' in symbol '$trimmed' in $CardFile"
        }
        if ($forbiddenBareKeywords.Contains($memberRaw)) {
            throw "AUDIT_EVIDENCE_INVALID_SYMBOL: Bare language keyword '$memberRaw' cannot be used as an audit symbol in $CardFile"
        }
        $tokensToVerify.Add($ownerLeaf)
        $tokensToVerify.Add($memberRaw)
    } else {
        if ($forbiddenBareKeywords.Contains($trimmed)) {
            throw "AUDIT_EVIDENCE_INVALID_SYMBOL: Bare language keyword '$trimmed' cannot be used as an audit symbol in $CardFile"
        }
        $tokensToVerify.Add($trimmed)
    }
    $relExt = [IO.Path]::GetExtension($RelFile).ToLowerInvariant()
    $hyphenIdentExts = @('.ps1', '.psm1', '.psd1', '.css', '.scss', '.yaml', '.yml', '.xml', '.html', '.htm', '.toml')
    $fileAllowsHyphenIdent = $hyphenIdentExts -contains $relExt
    foreach ($lookupToken in $tokensToVerify) {
        $boundaryClass = if ($fileAllowsHyphenIdent -or $lookupToken.Contains('-')) { '[A-Za-z0-9_$-]' } else { '[A-Za-z0-9_$]' }
        $pattern = "(?<!$boundaryClass)" + [regex]::Escape($lookupToken) + "(?!$boundaryClass)"
        if ($SourceView.CodeText -cnotmatch $pattern) {
            throw "AUDIT_EVIDENCE_SYMBOL_NOT_FOUND: Symbol '$trimmed' (token '$lookupToken', case-sensitive) not found in non-comment code of '$RelFile' (card: $CardFile)"
        }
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
        $dirToScan = Join-Path $effectiveSourceRoot ".ai-specs/features/$Feature/findings"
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

    $contractFullPaths = Resolve-ContractSourcesRead -Parsed $parsed -CardFile $cardFile

    $auditorModel = [string]$parsed.auditorModel
    $implementerModel = [string]$parsed.implementerModel
    if ($RequireCrossModel.IsPresent) {
        if ($null -eq $parsed.auditorModel -or $parsed.auditorModel -isnot [string] -or (Test-IsPlaceholderText $auditorModel.Trim())) {
            throw "AUDIT_EVIDENCE_MISSING_AUDITOR_MODEL: auditorModel is required under -RequireCrossModel in $cardFile"
        }
        if ($null -eq $parsed.implementerModel -or $parsed.implementerModel -isnot [string] -or (Test-IsPlaceholderText $implementerModel.Trim())) {
            throw "AUDIT_EVIDENCE_MISSING_IMPLEMENTER_MODEL: implementerModel is required under -RequireCrossModel in $cardFile"
        }
        if ($auditorModel.Trim() -ieq $implementerModel.Trim()) {
            throw "AUDIT_EVIDENCE_SAME_MODEL_VIOLATION: auditorModel ('$auditorModel') must differ from implementerModel ('$implementerModel') under -RequireCrossModel in $cardFile"
        }
    }

    if ($null -eq $parsed.PSObject.Properties['checks'] -or -not ($parsed.checks -is [array]) -or $parsed.checks.Count -eq 0) {
        throw "AUDIT_EVIDENCE_EMPTY_CHECKS: checks[] must be a non-empty array of verified code locations in $cardFile"
    }
    $auditedSourceFullPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $seenCheckKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $riskCheckCount = 0
    foreach ($chk in $parsed.checks) {
        if ($null -eq $chk.protocol -or $chk.protocol -isnot [string] -or (Test-IsPlaceholderText $chk.protocol.Trim())) {
            throw "AUDIT_EVIDENCE_INVALID_CHECK_PROTOCOL: check.protocol must be non-empty concrete entry name in $cardFile"
        }
        if ($null -eq $chk.checkPoint -or $chk.checkPoint -isnot [string] -or (Test-IsPlaceholderText $chk.checkPoint.Trim())) {
            throw "AUDIT_EVIDENCE_INVALID_CHECK_POINT: check.checkPoint must be non-empty in $cardFile"
        }
        if ($null -eq $chk.verdict -or $chk.verdict -isnot [string] -or $chk.verdict -cnotin @('OK', 'RISK')) {
            throw "AUDIT_EVIDENCE_INVALID_VERDICT: check.verdict '$($chk.verdict)' must be 'OK' or 'RISK' in $cardFile"
        }
        if ($chk.verdict -ceq 'RISK') {
            $riskCheckCount++
        }
        $srcView = Get-ValidatedSourceView -RelFileObj $chk.file -CardFile $cardFile
        [void]$auditedSourceFullPaths.Add($srcView.FullPath)
        Assert-RealCodeLine -SourceView $srcView -LineObj $chk.line -RelFile ([string]$chk.file) -CardFile $cardFile
        Assert-SymbolExistsInSource -SourceView $srcView -SymbolObj $chk.symbol -RelFile ([string]$chk.file) -CardFile $cardFile
        $chkKey = "{0}|{1}|{2}|{3}|{4}" -f $chk.protocol.Trim(), $chk.checkPoint.Trim(), $srcView.CanonicalRel, [string]$chk.line, $chk.symbol.Trim()
        if (-not $seenCheckKeys.Add($chkKey)) {
            throw "AUDIT_EVIDENCE_DUPLICATE_CHECK: Duplicate check entry '$chkKey' in $cardFile"
        }
        $totalChecks++
    }

    if ($null -eq $parsed.PSObject.Properties['findings'] -or -not ($parsed.findings -is [array])) {
        throw "AUDIT_EVIDENCE_INVALID_FINDINGS: findings[] must be an array (may be empty) in $cardFile"
    }
    if ($riskCheckCount -gt 0 -and $parsed.findings.Count -eq 0) {
        throw "AUDIT_EVIDENCE_RISK_WITHOUT_FINDINGS: Card declares $riskCheckCount RISK check(s) but findings[] is empty; every RISK verdict must be backed by at least one concrete finding in $cardFile"
    }
    $seenFindingIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($fd in $parsed.findings) {
        if ($null -eq $fd.id -or $fd.id -isnot [string] -or (Test-IsPlaceholderText $fd.id.Trim())) {
            throw "AUDIT_EVIDENCE_INVALID_FINDING_ID: finding.id must be non-empty string in $cardFile"
        }
        $fid = $fd.id.Trim()
        if (-not $seenFindingIds.Add($fid)) {
            throw "AUDIT_EVIDENCE_DUPLICATE_FINDING_ID: Duplicate finding.id '$fid' in $cardFile"
        }
        if ($null -eq $fd.severity -or $fd.severity -isnot [string] -or $fd.severity -cnotin @('HIGH', 'MEDIUM', 'LOW')) {
            throw "AUDIT_EVIDENCE_INVALID_SEVERITY: finding '$fid' severity '$($fd.severity)' must be HIGH, MEDIUM, or LOW in $cardFile"
        }
        $sev = $fd.severity
        if ($null -eq $fd.summary -or $fd.summary -isnot [string] -or (Test-IsPlaceholderText $fd.summary.Trim())) {
            throw "AUDIT_EVIDENCE_INVALID_SUMMARY: finding '$fid' summary must be non-empty string in $cardFile"
        }
        $hasBasis = ($null -ne $fd.PSObject.Properties['basis'])
        $basisTrimmed = ''
        if ($hasBasis) {
            if ($null -eq $fd.basis -or $fd.basis -isnot [string]) {
                throw "AUDIT_EVIDENCE_INVALID_BASIS: finding '$fid' basis must be a non-empty string in $cardFile"
            }
            $basisTrimmed = $fd.basis.Trim()
            if (Test-IsPlaceholderText $basisTrimmed) {
                throw "AUDIT_EVIDENCE_INVALID_BASIS: finding '$fid' basis must be concrete safety invariant or contract clause in $cardFile"
            }
        }
        if ($null -eq $fd.proofStatus -or $fd.proofStatus -isnot [string] -or $fd.proofStatus -cnotin @('UNPROVEN_OBSERVATION', 'CONFIRMED_RED')) {
            throw "AUDIT_EVIDENCE_INVALID_PROOF_STATUS: finding '$fid' proofStatus '$($fd.proofStatus)' must be UNPROVEN_OBSERVATION or CONFIRMED_RED in $cardFile"
        }
        $proofStatus = $fd.proofStatus
        if ($proofStatus -ceq 'CONFIRMED_RED') {
            if ($null -eq $fd.reproTest -or $fd.reproTest -isnot [string] -or (Test-IsPlaceholderText $fd.reproTest.Trim())) {
                throw "AUDIT_EVIDENCE_MISSING_REPRO_TEST: CONFIRMED_RED finding '$fid' must provide concrete reproTest in $cardFile"
            }
            if ([string]::IsNullOrWhiteSpace($basisTrimmed)) {
                throw "AUDIT_EVIDENCE_MISSING_FINDING_BASIS: CONFIRMED_RED finding '$fid' must specify basis (safety invariant or contract clause) in $cardFile"
            }
            $confirmedRedCount++
        } elseif ($sev -ceq 'HIGH') {
            $unprovenHighCount++
            if ($RequireConfirmedRedForFix.IsPresent) {
                throw "AUDIT_EVIDENCE_UNPROVEN_HIGH_FINDING: HIGH finding '$fid' is still UNPROVEN_OBSERVATION; reproduce a real RED test before editing production source ($cardFile)"
            }
        }
        $fdView = Get-ValidatedSourceView -RelFileObj $fd.file -CardFile $cardFile
        [void]$auditedSourceFullPaths.Add($fdView.FullPath)
        Assert-RealCodeLine -SourceView $fdView -LineObj $fd.line -RelFile ([string]$fd.file) -CardFile $cardFile
        if ($null -ne $fd.PSObject.Properties['symbol'] -and $null -ne $fd.symbol) {
            if ($fd.symbol -isnot [string]) {
                throw "AUDIT_EVIDENCE_INVALID_SYMBOL: finding '$fid' symbol must be a string in $cardFile"
            }
            if (-not [string]::IsNullOrWhiteSpace($fd.symbol)) {
                Assert-SymbolExistsInSource -SourceView $fdView -SymbolObj $fd.symbol -RelFile ([string]$fd.file) -CardFile $cardFile
            }
        }
        $totalFindings++
    }

    foreach ($cfp in $contractFullPaths) {
        if ($auditedSourceFullPaths.Contains($cfp)) {
            $relDup = [IO.Path]::GetRelativePath($effectiveSourceRoot, $cfp).Replace('\', '/')
            throw "AUDIT_EVIDENCE_CONTRACT_SOURCE_IS_SUT_CODE: Contract source '$relDup' duplicates an audited source file in checks[]/findings[] (cannot use SUT code as contract source) in $cardFile"
        }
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
