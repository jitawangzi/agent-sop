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
    [IO.File]::WriteAllText($pA, ($cardA | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText($pB, ($cardB | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))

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

    # 5. 反例：注释内伪造符号、大小写不匹配、裸关键字、路径穿越、超 Int32 行号、同模型、未证实 HIGH 均须拦截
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

    # 6. 反例：Contract-Before-Code 门禁（缺 contractSourcesRead、仅写 spec:none、伪造不存在契约路径、CONFIRMED_RED 缺 basis）均须拦截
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

    $noBasisObj = $cardA | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    $noBasisObj.findings[0].PSObject.Properties.Remove('basis')
    $f9 = Join-Path $tempRoot 'no-basis.json'
    [IO.File]::WriteAllText($f9, ($noBasisObj | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
    $o9 = (& pwsh -NoProfile -File $checkScript -CardPath $f9 -SourceRoot $srcRoot -RequireContractSources -RequireConfirmedRedForFix 2>&1) | Out-String
    Assert-Check ($LASTEXITCODE -ne 0 -and $o9 -match 'AUDIT_EVIDENCE_MISSING_FINDING_BASIS') "CONFIRMED_RED without basis must fail under -RequireContractSources -RequireConfirmedRedForFix: $o9"

    Write-Output 'L1_AUDIT_EVIDENCE_TESTS_PASS'
} finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
