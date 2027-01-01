#requires -Version 7.0
# L1 领域中立反证式审计证据卡校验脚本（check-audit-evidence.ps1）全量自测套件。
$ErrorActionPreference = 'Stop'

$sopRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$checkScript = Join-Path $sopRoot 'scripts/check-audit-evidence.ps1'
$schemaPath = Join-Path $sopRoot 'schemas/audit-evidence-card.schema.json'
$skillPath = Join-Path $sopRoot 'skills/proof-carrying-audit/SKILL.md'

function Assert-Check([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

Assert-Check (Test-Path -LiteralPath $checkScript -PathType Leaf) "Missing script: $checkScript"
Assert-Check (Test-Path -LiteralPath $schemaPath -PathType Leaf) "Missing schema: $schemaPath"
Assert-Check (Test-Path -LiteralPath $skillPath -PathType Leaf) "Missing skill: $skillPath"

$schemaObj = ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($schemaPath, [Text.Encoding]::UTF8)) -ErrorAction Stop
Assert-Check ($schemaObj.'$id' -eq 'audit-evidence-card.schema.json') 'Invalid schema $id'

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('l1-audit-evidence-test-' + [guid]::NewGuid().ToString('N'))

try {
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
    $srcRoot = Join-Path $tempRoot 'repo'

    $protoRel = 'proto/OrderMsg.proto'
    $protoFull = Join-Path $srcRoot $protoRel
    New-Item -ItemType Directory -Path (Split-Path -Parent $protoFull) -Force | Out-Null
    [IO.File]::WriteAllLines($protoFull, @(
        'syntax = "proto3";'
        'message SubmitOrderRequest {'
        '    int32 amount = 1; // must be > 0'
        '}'
    ), [Text.UTF8Encoding]::new($false))

    $javaRel = 'src/service/OrderService.java'
    $javaFull = Join-Path $srcRoot $javaRel
    New-Item -ItemType Directory -Path (Split-Path -Parent $javaFull) -Force | Out-Null
    [IO.File]::WriteAllLines($javaFull, @(
        'package example.order;'          # 1
        ''                                # 2
        '// line comment'                 # 3
        '/*'                              # 4
        'hiddenCommentSymbol();'          # 5 (block comment interior without leading *)
        '*/'                              # 6
        'public class OrderService {'     # 7
        '    public void submitOrder() {' # 8
        '        validateAmount();'       # 9
        '    }'                           # 10
        '}'                               # 11
    ), [Text.UTF8Encoding]::new($false))

    $otherJavaRel = 'src/main/java/example/Helper.java'
    $otherJavaFull = Join-Path $srcRoot $otherJavaRel
    New-Item -ItemType Directory -Path (Split-Path -Parent $otherJavaFull) -Force | Out-Null
    [IO.File]::WriteAllLines($otherJavaFull, @('public class Helper {}'), [Text.UTF8Encoding]::new($false))

    $pyRel = 'scripts/worker.py'
    $pyFull = Join-Path $srcRoot $pyRel
    New-Item -ItemType Directory -Path (Split-Path -Parent $pyFull) -Force | Out-Null
    [IO.File]::WriteAllLines($pyFull, @(
        '# python comment line'           # 1
        'def process_batch(items):'       # 2
        '    return len(items)'           # 3
    ), [Text.UTF8Encoding]::new($false))

    $psRel = 'tools/check.ps1'
    $psFull = Join-Path $srcRoot $psRel
    New-Item -ItemType Directory -Path (Split-Path -Parent $psFull) -Force | Out-Null
    [IO.File]::WriteAllLines($psFull, @(
        '<#'                              # 1
        'block comment body'              # 2
        '#>'                              # 3
        '# single line ps comment'        # 4
        'function Invoke-Verify { 1 }'    # 5
    ), [Text.UTF8Encoding]::new($false))

    $findingsDir = Join-Path $tempRoot 'findings'
    New-Item -ItemType Directory -Path $findingsDir -Force | Out-Null

    $cardA = @{
        schemaVersion       = '1.0'
        feature             = 'OrderCheckout'
        auditorRole         = 'DOMAIN_A'
        auditorModel        = 'model-reviewer-a'
        implementerModel    = 'model-builder-x'
        commitOrSnapshot    = 'abc1234'
        contractSourcesRead = @('spec:none', $protoRel)
        checks              = @(
            @{ protocol = 'POST /orders'; checkPoint = 'amount validation'; file = $javaRel; line = 9; symbol = 'validateAmount'; verdict = 'OK' }
        )
        findings            = @(
            @{ id = 'F-01'; severity = 'HIGH'; file = $javaRel; line = 9; symbol = 'validateAmount'; basis = 'PROTO: OrderMsg.proto#amount must be > 0'; summary = 'negative amount accepted'; proofStatus = 'CONFIRMED_RED'; reproTest = 'OrderServiceTest#testNegativeAmount' }
        )
    }
    $cardB = @{
        schemaVersion       = '1.0'
        feature             = 'OrderCheckout'
        auditorRole         = 'DOMAIN_B'
        auditorModel        = 'model-reviewer-b'
        implementerModel    = 'model-builder-x'
        commitOrSnapshot    = 'abc1234'
        contractSourcesRead = @($protoRel)
        checks              = @(
            @{ protocol = 'batch_worker'; checkPoint = 'python batch check'; file = $pyRel; line = 2; symbol = 'process_batch'; verdict = 'OK' },
            @{ protocol = 'tool_verify'; checkPoint = 'ps verify check'; file = $psRel; line = 5; symbol = 'Invoke-Verify'; verdict = 'OK' }
        )
        findings            = @()
    }

    $pA = Join-Path $findingsDir 'audit-evidence-card-domain-a.json'
    $pB = Join-Path $findingsDir 'audit-evidence-card-domain-b.json'
    $jsonA = $cardA | ConvertTo-Json -Depth 6
    $jsonB = $cardB | ConvertTo-Json -Depth 6
    [IO.File]::WriteAllText($pA, $jsonA, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText($pB, $jsonB, [Text.UTF8Encoding]::new($false))

    # 0. 真 JSON Schema 校验（正例卡片必须通过，CONFIRMED_RED 缺 basis 必须被 Schema allOf 拒绝）
    Assert-Check (Test-Json -Json $jsonA -SchemaFile $schemaPath -ErrorAction SilentlyContinue) 'cardA must satisfy audit-evidence-card.schema.json'
    Assert-Check (Test-Json -Json $jsonB -SchemaFile $schemaPath -ErrorAction SilentlyContinue) 'cardB must satisfy audit-evidence-card.schema.json'
    $schemaNoBasisObj = $jsonA | ConvertFrom-Json
    $schemaNoBasisObj.findings[0].PSObject.Properties.Remove('basis')
    $schemaNoBasisJson = $schemaNoBasisObj | ConvertTo-Json -Depth 6
    Assert-Check (-not (Test-Json -Json $schemaNoBasisJson -SchemaFile $schemaPath -ErrorAction SilentlyContinue)) 'Schema allOf must reject CONFIRMED_RED without basis'

    # 1. 正例：领域中立多语言（Java + Python + PowerShell）+ 契约真源核验 + 自定义 AllowedRoles/RequiredRoles + 异构模型 + CONFIRMED_RED 全绿
    $okOut = (& pwsh -NoProfile -File $checkScript -FindingsDir $findingsDir -SourceRoot $srcRoot -AllowedRoles DOMAIN_A,DOMAIN_B -RequiredRoles DOMAIN_A,DOMAIN_B -RequireContractSources -RequireCrossModel -RequireConfirmedRedForFix 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -eq 0 -and $okOut -match 'AUDIT_EVIDENCE_CHECK_PASS: cards=2 roles=DOMAIN_A,DOMAIN_B checks=3 findings=1 confirmedRed=1 unprovenHigh=0') "Valid multi-language L1 cards should pass: $okOut"

    # 2. 反例：角色不在 AllowedRoles 白名单必须失败
    $badRoleOut = (& pwsh -NoProfile -File $checkScript -CardPath $pA -SourceRoot $srcRoot -AllowedRoles ONLY_OTHER_ROLE 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $badRoleOut -match 'AUDIT_EVIDENCE_INVALID_ROLE') "Role outside AllowedRoles must fail: $badRoleOut"

    # 3. 反例：缺少 RequiredRoles 中声明的角色必须失败
    $missRoleOut = (& pwsh -NoProfile -File $checkScript -CardPath $pA -SourceRoot $srcRoot -RequiredRoles DOMAIN_A,DOMAIN_B 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $missRoleOut -match 'AUDIT_EVIDENCE_MISSING_ROLES.*DOMAIN_B') "Missing RequiredRoles must fail: $missRoleOut"

    # 4. 反例：Java 块注释无前导 * 行、Python # 行、PowerShell <# #>/# 行均须拦截
    $commentCases = @(
        @{ File = $javaRel; Line = 5; Symbol = 'submitOrder' }
        @{ File = $pyRel;   Line = 1; Symbol = 'process_batch' }
        @{ File = $psRel;   Line = 2; Symbol = 'Invoke-Verify' }
        @{ File = $psRel;   Line = 4; Symbol = 'Invoke-Verify' }
    )
    $idx = 0
    foreach ($cc in $commentCases) {
        $idx++
        $cObj = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
        $cObj.checks = @(@{ protocol = 'p'; checkPoint = 'c'; file = $cc.File; line = $cc.Line; symbol = $cc.Symbol; verdict = 'OK' })
        $cFile = Join-Path $tempRoot "comment-$idx.json"
        [IO.File]::WriteAllText($cFile, ($cObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
        $cOut = (& pwsh -NoProfile -File $checkScript -CardPath $cFile -SourceRoot $srcRoot 2>&1) | Out-String
        Assert-Check ($LASTEXITCODE -ne 0 -and $cOut -match 'AUDIT_EVIDENCE_NON_CODE_LINE') "Comment line $($cc.File):$($cc.Line) must fail: $cOut"
    }

    # 5. 反例：注释内伪造符号、路径穿越、超 Int32 行号、同模型、未证实 HIGH 均须拦截
    $symOnlyComment = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $symOnlyComment.checks = @(@{ protocol = 'p'; checkPoint = 'c'; file = $javaRel; line = 8; symbol = 'hiddenCommentSymbol'; verdict = 'OK' })
    $f1 = Join-Path $tempRoot 'comment-sym.json'
    [IO.File]::WriteAllText($f1, ($symOnlyComment | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o1 = (& pwsh -NoProfile -File $checkScript -CardPath $f1 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o1 -match 'AUDIT_EVIDENCE_SYMBOL_NOT_FOUND') "Comment-only symbol must fail: $o1"

    $travObj = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $travObj.checks = @(@{ protocol = 'p'; checkPoint = 'c'; file = '../escape.java'; line = 1; symbol = 'foo'; verdict = 'OK' })
    $f2 = Join-Path $tempRoot 'trav.json'
    [IO.File]::WriteAllText($f2, ($travObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o2 = (& pwsh -NoProfile -File $checkScript -CardPath $f2 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o2 -match 'AUDIT_EVIDENCE_PATH_TRAVERSAL') "Path traversal must fail: $o2"

    $bigObj = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $bigObj.checks = @(@{ protocol = 'p'; checkPoint = 'c'; file = $javaRel; line = [long]2147483648; symbol = 'submitOrder'; verdict = 'OK' })
    $f3 = Join-Path $tempRoot 'bigline.json'
    [IO.File]::WriteAllText($f3, ($bigObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o3 = (& pwsh -NoProfile -File $checkScript -CardPath $f3 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o3 -match 'AUDIT_EVIDENCE_LINE_OUT_OF_RANGE') "Int64 line overflow must fail: $o3"

    $sameModelObj = $cardA | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $sameModelObj.auditorModel = 'model-builder-x'
    $f4 = Join-Path $tempRoot 'same-model.json'
    [IO.File]::WriteAllText($f4, ($sameModelObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o4 = (& pwsh -NoProfile -File $checkScript -CardPath $f4 -SourceRoot $srcRoot -RequireCrossModel 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o4 -match 'AUDIT_EVIDENCE_SAME_MODEL_VIOLATION') "Same model must fail under -RequireCrossModel: $o4"

    $unprovenObj = $cardA | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $unprovenObj.findings[0].proofStatus = 'UNPROVEN_OBSERVATION'
    $unprovenObj.findings[0].reproTest = ''
    $f5 = Join-Path $tempRoot 'unproven-high.json'
    [IO.File]::WriteAllText($f5, ($unprovenObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o5 = (& pwsh -NoProfile -File $checkScript -CardPath $f5 -SourceRoot $srcRoot -RequireConfirmedRedForFix 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o5 -match 'AUDIT_EVIDENCE_UNPROVEN_HIGH_FINDING') "Unproven HIGH finding must fail under -RequireConfirmedRedForFix: $o5"

    # 6. 反例：Contract-Before-Code 边界全覆盖
    $noContractObj = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $noContractObj.PSObject.Properties.Remove('contractSourcesRead')
    $f6 = Join-Path $tempRoot 'no-contract.json'
    [IO.File]::WriteAllText($f6, ($noContractObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o6 = (& pwsh -NoProfile -File $checkScript -CardPath $f6 -SourceRoot $srcRoot -RequireContractSources 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o6 -match 'AUDIT_EVIDENCE_MISSING_CONTRACT_SOURCES') "Missing contractSourcesRead must fail under -RequireContractSources: $o6"

    $onlyNoneObj = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $onlyNoneObj.contractSourcesRead = @('spec:none')
    $f7 = Join-Path $tempRoot 'only-spec-none.json'
    [IO.File]::WriteAllText($f7, ($onlyNoneObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o7 = (& pwsh -NoProfile -File $checkScript -CardPath $f7 -SourceRoot $srcRoot -RequireContractSources 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o7 -match 'AUDIT_EVIDENCE_MISSING_CONTRACT_SOURCES') "spec:none without real interface/proto file must fail: $o7"

    $ghostContractObj = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $ghostContractObj.contractSourcesRead = @('proto/Ghost.proto')
    $f8 = Join-Path $tempRoot 'ghost-contract.json'
    [IO.File]::WriteAllText($f8, ($ghostContractObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o8 = (& pwsh -NoProfile -File $checkScript -CardPath $f8 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o8 -match 'AUDIT_EVIDENCE_CONTRACT_SOURCE_NOT_FOUND') "Non-existent contract source must fail: $o8"

    # 默认无开关模式下 CONFIRMED_RED 缺失 basis 也必须拦截（与 reproTest 同等强校验）
    $noBasisObj = $cardA | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $noBasisObj.findings[0].PSObject.Properties.Remove('basis')
    $f9 = Join-Path $tempRoot 'no-basis.json'
    [IO.File]::WriteAllText($f9, ($noBasisObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o9 = (& pwsh -NoProfile -File $checkScript -CardPath $f9 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o9 -match 'AUDIT_EVIDENCE_MISSING_FINDING_BASIS') "CONFIRMED_RED without basis must always fail: $o9"

    # 7. 反例：contractSourcesRead 路径穿越、非数组、空数组、重复路径、占位符、非字符串、源码冒充契约、禁用正则与 basis 类型/Trim 绕过
    $travContractObj = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $travContractObj.contractSourcesRead = @('../outside.proto')
    $f10 = Join-Path $tempRoot 'trav-contract.json'
    [IO.File]::WriteAllText($f10, ($travContractObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o10 = (& pwsh -NoProfile -File $checkScript -CardPath $f10 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o10 -match 'AUDIT_EVIDENCE_PATH_TRAVERSAL') "Contract path traversal must fail: $o10"

    $nonArrayJson = '{"schemaVersion":"1.0","feature":"OrderCheckout","auditorRole":"DOMAIN_B","contractSourcesRead":"proto/OrderMsg.proto","checks":[{"protocol":"p","checkPoint":"c","file":"scripts/worker.py","line":2,"symbol":"process_batch","verdict":"OK"}],"findings":[]}'
    $f11 = Join-Path $tempRoot 'non-array-contract.json'
    [IO.File]::WriteAllText($f11, $nonArrayJson, [Text.UTF8Encoding]::new($false))
    $o11 = (& pwsh -NoProfile -File $checkScript -CardPath $f11 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o11 -match 'AUDIT_EVIDENCE_MISSING_CONTRACT_SOURCES') "Non-array contractSourcesRead must fail: $o11"

    $emptyArrayJson = '{"schemaVersion":"1.0","feature":"OrderCheckout","auditorRole":"DOMAIN_B","contractSourcesRead":[],"checks":[{"protocol":"p","checkPoint":"c","file":"scripts/worker.py","line":2,"symbol":"process_batch","verdict":"OK"}],"findings":[]}'
    $f12 = Join-Path $tempRoot 'empty-array-contract.json'
    [IO.File]::WriteAllText($f12, $emptyArrayJson, [Text.UTF8Encoding]::new($false))
    $o12 = (& pwsh -NoProfile -File $checkScript -CardPath $f12 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o12 -match 'AUDIT_EVIDENCE_MISSING_CONTRACT_SOURCES') "Empty contractSourcesRead[] must fail: $o12"

    $dupContractObj = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $dupContractObj.contractSourcesRead = @($protoRel, $protoRel)
    $f13 = Join-Path $tempRoot 'dup-contract.json'
    [IO.File]::WriteAllText($f13, ($dupContractObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o13 = (& pwsh -NoProfile -File $checkScript -CardPath $f13 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o13 -match 'AUDIT_EVIDENCE_DUPLICATE_CONTRACT_SOURCE') "Duplicate contractSourcesRead entry must fail: $o13"

    $todoContractObj = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $todoContractObj.contractSourcesRead = @(' TODO ')
    $f14 = Join-Path $tempRoot 'todo-contract.json'
    [IO.File]::WriteAllText($f14, ($todoContractObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o14 = (& pwsh -NoProfile -File $checkScript -CardPath $f14 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o14 -match 'AUDIT_EVIDENCE_INVALID_CONTRACT_SOURCE') "Trimmed TODO placeholder in contractSourcesRead must fail: $o14"

    $nonStrContractJson = '{"schemaVersion":"1.0","feature":"OrderCheckout","auditorRole":"DOMAIN_B","contractSourcesRead":[123],"checks":[{"protocol":"p","checkPoint":"c","file":"scripts/worker.py","line":2,"symbol":"process_batch","verdict":"OK"}],"findings":[]}'
    $f15 = Join-Path $tempRoot 'nonstr-contract.json'
    [IO.File]::WriteAllText($f15, $nonStrContractJson, [Text.UTF8Encoding]::new($false))
    $o15 = (& pwsh -NoProfile -File $checkScript -CardPath $f15 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o15 -match 'AUDIT_EVIDENCE_INVALID_CONTRACT_SOURCE') "Non-string contractSourcesRead element must fail: $o15"

    $sutAsContractObj = $cardA | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $sutAsContractObj.contractSourcesRead = @($javaRel)
    $f16 = Join-Path $tempRoot 'sut-as-contract.json'
    [IO.File]::WriteAllText($f16, ($sutAsContractObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o16 = (& pwsh -NoProfile -File $checkScript -CardPath $f16 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o16 -match 'AUDIT_EVIDENCE_CONTRACT_SOURCE_IS_SUT_CODE') "Using audited SUT source file as contract source must fail: $o16"

    $forbiddenImplObj = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $forbiddenImplObj.contractSourcesRead = @($otherJavaRel)
    $f17 = Join-Path $tempRoot 'forbidden-impl-contract.json'
    [IO.File]::WriteAllText($f17, ($forbiddenImplObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o17 = (& pwsh -NoProfile -File $checkScript -CardPath $f17 -SourceRoot $srcRoot -ForbiddenContractSourcePatterns '(?i)(?:^|/)src/main/java/.*\.java$' 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o17 -match 'AUDIT_EVIDENCE_CONTRACT_SOURCE_FORBIDDEN') "Forbidden implementation pattern in contractSourcesRead must fail: $o17"

    $todoBasisObj = $cardA | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $todoBasisObj.findings[0].basis = ' TODO: fill later '
    $f18 = Join-Path $tempRoot 'todo-basis.json'
    [IO.File]::WriteAllText($f18, ($todoBasisObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o18 = (& pwsh -NoProfile -File $checkScript -CardPath $f18 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o18 -match 'AUDIT_EVIDENCE_INVALID_BASIS') "Whitespace-padded TODO basis must fail: $o18"

    $nonStrBasisJson = '{"schemaVersion":"1.0","feature":"OrderCheckout","auditorRole":"DOMAIN_A","contractSourcesRead":["proto/OrderMsg.proto"],"checks":[{"protocol":"POST /orders","checkPoint":"amount validation","file":"src/service/OrderService.java","line":9,"symbol":"validateAmount","verdict":"OK"}],"findings":[{"id":"F-01","severity":"HIGH","file":"src/service/OrderService.java","line":9,"basis":true,"summary":"bad","proofStatus":"CONFIRMED_RED","reproTest":"OrderServiceTest#t"}]}'
    $f19 = Join-Path $tempRoot 'nonstr-basis.json'
    [IO.File]::WriteAllText($f19, $nonStrBasisJson, [Text.UTF8Encoding]::new($false))
    $o19 = (& pwsh -NoProfile -File $checkScript -CardPath $f19 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o19 -match 'AUDIT_EVIDENCE_INVALID_BASIS') "Non-string basis must fail: $o19"

    # 8. 二次审查回归：/./ 与 // 绕过禁用正则、./ 规范化去重（contract 与 checks[]）、大小写敏感枚举、todo-list.proto 合法路径不误伤
    $bypassSlashDot = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $bypassSlashDot.contractSourcesRead = @('src/main/./java/example/Helper.java')
    $f20 = Join-Path $tempRoot 'bypass-dot.json'
    [IO.File]::WriteAllText($f20, ($bypassSlashDot | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o20 = (& pwsh -NoProfile -File $checkScript -CardPath $f20 -SourceRoot $srcRoot -ForbiddenContractSourcePatterns '(?i)(?:^|/)src/main/java/.*\.java$' 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o20 -match 'AUDIT_EVIDENCE_CONTRACT_SOURCE_FORBIDDEN') "/./ bypass against ForbiddenContractSourcePatterns must fail: $o20"

    $bypassDoubleSlash = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $bypassDoubleSlash.contractSourcesRead = @('src/main//java/example/Helper.java')
    $f21 = Join-Path $tempRoot 'bypass-double-slash.json'
    [IO.File]::WriteAllText($f21, ($bypassDoubleSlash | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o21 = (& pwsh -NoProfile -File $checkScript -CardPath $f21 -SourceRoot $srcRoot -ForbiddenContractSourcePatterns '(?i)(?:^|/)src/main/java/.*\.java$' 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o21 -match 'AUDIT_EVIDENCE_CONTRACT_SOURCE_FORBIDDEN') "// bypass against ForbiddenContractSourcePatterns must fail: $o21"

    $dupCanonicalContract = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $dupCanonicalContract.contractSourcesRead = @($protoRel, ('./' + $protoRel))
    $f22 = Join-Path $tempRoot 'dup-canonical-contract.json'
    [IO.File]::WriteAllText($f22, ($dupCanonicalContract | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o22 = (& pwsh -NoProfile -File $checkScript -CardPath $f22 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o22 -match 'AUDIT_EVIDENCE_DUPLICATE_CONTRACT_SOURCE') "Canonical duplicate ./proto path must fail: $o22"

    $dupCanonicalCheck = $cardA | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $dupChk2 = $dupCanonicalCheck.checks[0] | ConvertTo-Json -Depth 4 | ConvertFrom-Json
    $dupChk2.file = './' + $javaRel
    $dupCanonicalCheck.checks = @($dupCanonicalCheck.checks[0], $dupChk2)
    $f23 = Join-Path $tempRoot 'dup-canonical-check.json'
    [IO.File]::WriteAllText($f23, ($dupCanonicalCheck | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o23 = (& pwsh -NoProfile -File $checkScript -CardPath $f23 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o23 -match 'AUDIT_EVIDENCE_DUPLICATE_CHECK') "Canonical duplicate ./check path must fail: $o23"

    $lowerVerdict = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $lowerVerdict.checks[0].verdict = 'ok'
    $f24 = Join-Path $tempRoot 'lower-verdict.json'
    [IO.File]::WriteAllText($f24, ($lowerVerdict | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o24 = (& pwsh -NoProfile -File $checkScript -CardPath $f24 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o24 -match 'AUDIT_EVIDENCE_INVALID_VERDICT') "Lowercase verdict 'ok' must fail: $o24"

    $lowerSev = $cardA | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $lowerSev.findings[0].severity = 'high'
    $f25 = Join-Path $tempRoot 'lower-sev.json'
    [IO.File]::WriteAllText($f25, ($lowerSev | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o25 = (& pwsh -NoProfile -File $checkScript -CardPath $f25 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o25 -match 'AUDIT_EVIDENCE_INVALID_SEVERITY') "Lowercase severity 'high' must fail: $o25"

    $lowerProof = $cardA | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $lowerProof.findings[0].proofStatus = 'confirmed_red'
    $f26 = Join-Path $tempRoot 'lower-proof.json'
    [IO.File]::WriteAllText($f26, ($lowerProof | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o26 = (& pwsh -NoProfile -File $checkScript -CardPath $f26 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o26 -match 'AUDIT_EVIDENCE_INVALID_PROOF_STATUS') "Lowercase proofStatus 'confirmed_red' must fail: $o26"

    $todoNamedProtoRel = 'todo/todo-list.proto'
    $todoNamedProtoFull = Join-Path $srcRoot $todoNamedProtoRel
    New-Item -ItemType Directory -Path (Split-Path -Parent $todoNamedProtoFull) -Force | Out-Null
    [IO.File]::WriteAllLines($todoNamedProtoFull, @('syntax = "proto3";'), [Text.UTF8Encoding]::new($false))
    $todoNamedCard = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $todoNamedCard.contractSourcesRead = @($todoNamedProtoRel)
    $f27 = Join-Path $tempRoot 'todo-named-proto.json'
    [IO.File]::WriteAllText($f27, ($todoNamedCard | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o27 = (& pwsh -NoProfile -File $checkScript -CardPath $f27 -SourceRoot $srcRoot -RequireContractSources 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -eq 0 -and $o27 -match 'AUDIT_EVIDENCE_CHECK_PASS') "Legitimate path 'todo/todo-list.proto' must not be rejected as placeholder: $o27"

    # 9. Round 2 上游回传加固（D5-MED-06 + #13）：字符串内伪符号、多行文本块/here-string、限定符号伪造宿主类、RISK verdict 与 findings[] 非空联动
    $lexJavaRel = 'src/service/LexService.java'
    $lexJavaFull = Join-Path $srcRoot $lexJavaRel
    [IO.File]::WriteAllLines($lexJavaFull, @(
        'public class LexService {'               # 1
        '    String msg = "fakeStringSymbol";'    # 2
        '    String block = """'                  # 3
        '        /* not a block comment */'       # 4
        '        fakeBlockStringSymbol'           # 5
        '        """;'                            # 6
        '    public void realAction() {}'         # 7
        '}'                                       # 8
    ), [Text.UTF8Encoding]::new($false))

    $fakeStrSym = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $fakeStrSym.checks = @(@{ protocol = 'p'; checkPoint = 'c'; file = $lexJavaRel; line = 2; symbol = 'fakeStringSymbol'; verdict = 'OK' })
    $f28 = Join-Path $tempRoot 'fake-str-sym.json'
    [IO.File]::WriteAllText($f28, ($fakeStrSym | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o28 = (& pwsh -NoProfile -File $checkScript -CardPath $f28 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o28 -match 'AUDIT_EVIDENCE_SYMBOL_NOT_FOUND') "Symbol appearing only inside string literal must fail: $o28"

    $fakeBlockSym = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $fakeBlockSym.checks = @(@{ protocol = 'p'; checkPoint = 'c'; file = $lexJavaRel; line = 7; symbol = 'fakeBlockStringSymbol'; verdict = 'OK' })
    $f29 = Join-Path $tempRoot 'fake-block-sym.json'
    [IO.File]::WriteAllText($f29, ($fakeBlockSym | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o29 = (& pwsh -NoProfile -File $checkScript -CardPath $f29 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o29 -match 'AUDIT_EVIDENCE_SYMBOL_NOT_FOUND') "Symbol appearing only inside Java text block must fail: $o29"

    $realAfterBlock = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $realAfterBlock.checks = @(@{ protocol = 'p'; checkPoint = 'c'; file = $lexJavaRel; line = 7; symbol = 'LexService#realAction'; verdict = 'OK' })
    $f30 = Join-Path $tempRoot 'real-after-block.json'
    [IO.File]::WriteAllText($f30, ($realAfterBlock | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o30 = (& pwsh -NoProfile -File $checkScript -CardPath $f30 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -eq 0 -and $o30 -match 'AUDIT_EVIDENCE_CHECK_PASS') "Valid qualified symbol after Java text block should pass: $o30"

    $fakeOwnerSym = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $fakeOwnerSym.checks = @(@{ protocol = 'p'; checkPoint = 'c'; file = $lexJavaRel; line = 7; symbol = 'GhostClass#realAction'; verdict = 'OK' })
    $f31 = Join-Path $tempRoot 'fake-owner-sym.json'
    [IO.File]::WriteAllText($f31, ($fakeOwnerSym | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o31 = (& pwsh -NoProfile -File $checkScript -CardPath $f31 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o31 -match 'AUDIT_EVIDENCE_SYMBOL_NOT_FOUND') "Qualified symbol with non-existent owner class must fail: $o31"

    $riskNoFindings = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $riskNoFindings.checks = @(@{ protocol = 'p'; checkPoint = 'c'; file = $lexJavaRel; line = 7; symbol = 'realAction'; verdict = 'RISK' })
    $riskNoFindings.findings = @()
    $f32 = Join-Path $tempRoot 'risk-no-findings.json'
    [IO.File]::WriteAllText($f32, ($riskNoFindings | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o32 = (& pwsh -NoProfile -File $checkScript -CardPath $f32 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o32 -match 'AUDIT_EVIDENCE_RISK_WITHOUT_FINDINGS') "RISK verdict with empty findings[] must fail: $o32"

    $riskWithFinding = $cardA | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $riskWithFinding.checks[0].verdict = 'RISK'
    $f33 = Join-Path $tempRoot 'risk-with-finding.json'
    [IO.File]::WriteAllText($f33, ($riskWithFinding | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o33 = (& pwsh -NoProfile -File $checkScript -CardPath $f33 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -eq 0 -and $o33 -match 'AUDIT_EVIDENCE_CHECK_PASS') "RISK verdict backed by non-empty findings[] should pass: $o33"

    # 10. Round 3 上游回传加固（D5-MED-04）：减号相邻符号与 -Feature 遵守 -SourceRoot
    $opJavaRel = 'src/service/MinusOpService.java'
    $opJavaFull = Join-Path $srcRoot $opJavaRel
    [IO.File]::WriteAllLines($opJavaFull, @(
        'public class MinusOpService {'     # 1
        '    int remain(int quota) {'        # 2
        '        return MAX_BUY-1 + --quota;' # 3
        '    }'                              # 4
        '}'                                  # 5
    ), [Text.UTF8Encoding]::new($false))

    $minusSymCard = $cardB | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $minusSymCard.checks = @(
        @{ protocol = 'p'; checkPoint = 'c1'; file = $opJavaRel; line = 3; symbol = 'MAX_BUY'; verdict = 'OK' },
        @{ protocol = 'p'; checkPoint = 'c2'; file = $opJavaRel; line = 3; symbol = 'quota'; verdict = 'OK' }
    )
    $f34 = Join-Path $tempRoot 'minus-adj-sym.json'
    [IO.File]::WriteAllText($f34, ($minusSymCard | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o34 = (& pwsh -NoProfile -File $checkScript -CardPath $f34 -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -eq 0 -and $o34 -match 'AUDIT_EVIDENCE_CHECK_PASS') "Java symbol adjacent to '-' operator must be matched: $o34"

    $featFindingsDir = Join-Path $srcRoot '.ai-specs/features/DemoRemoteFeat/findings'
    New-Item -ItemType Directory -Path $featFindingsDir -Force | Out-Null
    $featCardPath = Join-Path $featFindingsDir 'audit-evidence-card-demo.json'
    [IO.File]::WriteAllText($featCardPath, ($minusSymCard | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o35 = (& pwsh -NoProfile -File $checkScript -Feature 'DemoRemoteFeat' -SourceRoot $srcRoot 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -eq 0 -and $o35 -match 'AUDIT_EVIDENCE_CHECK_PASS') "-Feature must resolve findings under -SourceRoot instead of script hostRoot: $o35"

    Write-Output 'L1_AUDIT_EVIDENCE_TESTS_PASS'
} finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
