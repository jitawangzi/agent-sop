---
name: proof-carrying-audit
description: 领域中立的正交窄域盲审与反证式审计门禁（Proof-Carrying Audit）专家。将大 Prompt 泛泛审查拆分为互不重叠的窄域只读猎手独立盲审，强制产出真实源码行号与符号证据卡并经 check-audit-evidence.ps1 硬校验防敷衍 PASS，且高危逻辑缺陷必须先经最小 RED 复现测试确认（CONFIRMED_RED）方可修改生产源码。
---

# Proof-Carrying Audit Skill（通用正交窄域盲审与反证式门禁）

## Portability Rule
- 本 Skill 位于 **L1 通用底座（`.ai-sop/skills/proof-carrying-audit/SKILL.md`）**，100% 领域与语言无关，不绑定任何具体编程语言、业务框架或存储引擎。
- L2 技术栈包（`.ai-stack/skills/proof-carrying-audit/SKILL.md`）或 L3 宿主项目（`.ai-workspace/skills/proof-carrying-audit/SKILL.md`）可通过三层覆盖投影细化各自领域的正交猎手角色枚举与专项缺陷检查清单。

## 核心三铁律

1. **正交窄域只读盲审（Orthogonal Micro-Auditors）**：
   - 严禁把所有安全、并发、数值、协议与架构检查塞进单一超大 Prompt；
   - 拆分为 2～3 个关注点互不重叠的窄域只读猎手并行或分轮独立审阅，首轮互不共享结论；
   - 只读猎手严禁修改生产源码、严禁认领或抢占父会话 SOP 写锁。
2. **机器可核验的证据卡（消灭敷衍 `PASS`）**：
   - 每个猎手必须输出符合 `schemas/audit-evidence-card.schema.json` 的 JSON 证据卡至 `.ai-specs/features/<Feature>/findings/audit-evidence-card-<role>.json`；
   - `checks[]` 必须非空、无重复，且逐条登记真实的相对路径 `file`、真实非空非注释代码行号 `line` 及大小写精确匹配的源码标识符 `symbol`；
   - 使用 `.ai-sop/scripts/check-audit-evidence.ps1` 做物理校验（支持 `-AllowedRoles`、`-RequiredRoles`、`-RequireCrossModel`、`-RequireConfirmedRedForFix`）。
3. **高危逻辑缺陷先 `RED` 反证再改码（消灭幻觉误报）**：
   - 猎手初报阶段所有发现一律标记 `"proofStatus": "UNPROVEN_OBSERVATION"`；
   - 凡 `severity == "HIGH"` 的业务逻辑/并发缺陷，严禁仅凭静态猜测直接修改生产代码；须先编写最小复现测试真实跑出 `RED`，更新为 `"proofStatus": "CONFIRMED_RED"` 并填入具体 `reproTest` 后，方可实施精准修复并纳入永久回归。

## 标准校验命令

```powershell
# 基础行号/符号/Schema 校验
pwsh -NoProfile -File ./.ai-sop/scripts/check-audit-evidence.ps1 -Feature <FeatureName>

# 指定领域角色集 + 异构模型交叉 + 改码前强制 CONFIRMED_RED 校验
pwsh -NoProfile -File ./.ai-sop/scripts/check-audit-evidence.ps1 `
    -Feature <FeatureName> `
    -AllowedRoles ROLE_A,ROLE_B,ROLE_C `
    -RequiredRoles ROLE_A,ROLE_B,ROLE_C `
    -RequireCrossModel `
    -RequireConfirmedRedForFix
```
