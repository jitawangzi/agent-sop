# Agent-SOP

<p align="center">
  <b>企业级 AI 编码智能体治理引擎与运行时操作系统</b><br>
  <i>Tool-call Guardrails, Evidence Binding, and Transactional Workflow State</i>
</p>

<p align="center">
  <a href="#-核心原理深度剖析"><img src="https://img.shields.io/badge/Architecture-Deterministic%20OS-orange.svg" alt="Architecture"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="License"></a>
  <a href="https://github.com/PowerShell/PowerShell"><img src="https://img.shields.io/badge/PowerShell-7.0%2B-blue.svg" alt="PowerShell"></a>
  <a href="#-全量自动化测试矩阵"><img src="https://img.shields.io/badge/Tests-run%20locally-blue.svg" alt="Tests"></a>
  <a href="#-支持的-ide--harness-矩阵"><img src="https://img.shields.io/badge/Harness-Claude%20Code%20|%20Antigravity%20|%20Cursor%20|%20Copilot-green.svg" alt="Harness"></a>
</p>

<p align="center">
  <a href="#-极简使用导航先读这个">极简导航</a> •
  <a href="#-为什么需要-agent-sop">痛点背景</a> •
  <a href="#-3-分钟快速上手">快速上手</a> •
  <a href="#-核心原理深度剖析">底层原理</a> •
  <a href="#-与-superpowers-生态的深度融合与架构分工">Superpowers 融合</a> •
  <a href="#-执行强度-t-档分流">T 档调度</a> •
  <a href="#english-summary">English Summary</a>
</p>

---

## 🧭 极简使用导航（先读这个）

| 身份 / 场景 | 你只需要关注的内容 |
|---|---|
| 👤 **人类开发者（日常开发）** | 只需阅读下方的 [3 分钟快速上手](#-3-分钟快速上手)。日常 Bug 修复直接说 `快速修改：修复 X 的空指针`；新功能直接描述需求。不需要记复杂的命令或工单！ |
| 🔄 **跨 IDE / 工具切换** | 在新 IDE（如从 Cursor 切到 Claude Code）直接说 `接着做 <Feature>` 或 `接管任务`，SOP 会自动完成会话绑定与租约交接。 |
| 🤖 **AI 编码智能体 (Agent)** | 统一加载项目根目录下的 **`AGENTS.md`**（单一真源），严格执行 工具调用拦截与门禁。 |
| 🛠️ **框架维护与架构师** | 阅读 [底层原理剖析](#-核心原理深度剖析)、[`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) 与 [`docs/QUALITY_GATES.md`](docs/QUALITY_GATES.md)。 |

---

## 💡 为什么需要 Agent-SOP？

当前各大 AI 编程助手（Claude Code, Cursor, Antigravity, GitHub Copilot）展现了惊人的代码编写能力。然而，在**企业级大型真实工程**（特别是拥有数十万行代码、复杂状态机、混合 SVN/Git 版本控制的严肃业务系统）中，直接让 AI 裸奔写代码往往会引发灾难：

### 传统 AI 编程 vs Agent-SOP 治理

| 工业界痛点场景 | 裸奔 AI 的表现 (常规 Prompt 方式) | Agent-SOP 物理级治理表现 |
|---|---|---|
| **AI 产生幻觉偷改代码** | AI 随着上下文增长发生疲劳，跳过方案评审直接修改核心生产代码。 | **工具调用级 PreToolUse Hook 物理阻断**：未持有合法租约直接拒绝写入磁盘（Exit 2）。 |
| **AI 偷偷放宽测试标准** | 实现遇阻时，AI 经常会偷偷把需求或测试断言删减，伪造“全部通过”假象。 | **SHA-256 证据一致性门禁**：需求与设计一旦锁定，后续校验发现摘要不匹配时拒绝沿用旧批准。 |
| **多 Agent / 跨 IDE 并发踩踏** | 多个会话或不同 IDE 同时操作同一文件，导致代码被静默覆盖与回退。 | **两阶段事务锁与 Session 状态机**：物理文件锁排队、租约 TTL 超时自愈、崩溃安全日志。 |
| **改动 1 行代码耗费重型流程** | 修一个错别字也要走完 30 分钟的全套大模型拆解，极其浪费 Token 和时间。 | **T1 / T2 / T3 / T4 人工选择**：默认 T2，按时间与验收要求选择流程强度，风险分析仅提供建议。 |
| **无法融入企业私有工程** | 强依赖理想化的独立 Git 分支，无法适配企业现有的 SVN 工作副本或多端口沙盒。 | **原生混合 VCS 支持**：无侵入嵌入 SVN / Git Monorepo，动态分配端口与运行时隔离。 |

> **设计目标**：用可执行检查约束已接入的工具调用，并把结论绑定到输入、命令和结果。门禁通过不证明业务无缺陷；完整边界见 [质量保证设计](docs/QUALITY_GATES.md)。

---

## 🔬 核心原理深度剖析

Agent-SOP 不是一组简单的 Markdown 提示词，而是一套**深度介入操作系统进程与文件系统的运行时治理底座**。

```text
┌────────────────────────────────────────────────────────────────────────┐
│                        Agent-SOP 物理治理全景                          │
│                                                                        │
│  [ Claude Code ]    [ Antigravity ]    [ Cursor ]    [ Copilot ]       │
│        │                  │                 │             │            │
│        └──────────────────┼─────────────────┴─────────────┘            │
│                           ▼                                            │
│  ┌──────────────────────────────────────────────────────────────────┐  │
│  │ 1. 工具调用级 PreToolUse Hook 物理拦截层 (hook-dispatcher.ps1)        │  │
│  │  - 语法树 AST 解析，防止相对路径遍历与参数注入 bypass            │  │
│  │  - 校验 ACTIVE 归属锁状态与短期 CommandGrant 租约 (TTL 机制)      │  │
│  │  - 已识别未授权调用 Exit 2 拒绝；保障范围依赖 Hook 接入                  │  │
│  └─────────────────────────────────┬────────────────────────────────┘  │
│                                    ▼                                   │
│  ┌──────────────────────────────────────────────────────────────────┐  │
│  │ 2. 内容摘要一致性门禁系统 (workflow-state.ps1)                     │  │
│  │  - 01_server_rules.md (需求 BR/EX/AC) -> SHA-256 内容摘要      │  │
│  │  - 06_design_contract.md (设计 DC/DR) -> design-reviewer 机器闭环│  │
│  │  - 05_test_coverage.json -> 机器机检可追溯矩阵 (P0/P1 硬阻断)    │  │
│  └─────────────────────────────────┬────────────────────────────────┘  │
│                                    ▼                                   │
│  ┌──────────────────────────────────────────────────────────────────┐  │
│  │ 3. 跨 IDE 两阶段事务锁与 Session 状态机 (Schema 1.1)            │  │
│  │  - 顺序加锁: Session -> Owner -> CommandGrant                    │  │
│  │  - Two-Phase Commit (2PC) 事务日志，支持断电/强杀崩溃自愈恢复     │  │
│  └─────────────────────────────────┬────────────────────────────────┘  │
│                                    ▼                                   │
│  ┌──────────────────────────────────────────────────────────────────┐  │
│  │ 4. 业务工作区 (SVN 工作副本 / Git Monorepo / 多端口沙盒环境)     │  │
│  └──────────────────────────────────────────────────────────────────┘  │
└────────────────────────────────────────────────────────────────────────┘
```

---

### 原理 1：工具调用级 PreToolUse Hook 物理拦截（真正的硬约束）

仅靠提示词难以检查任务归属、证据过期和失败记录，Agent-SOP 为这些条件提供执行检查。

Agent-SOP 在操作系统与 IDE 工具层之间插入了 **`hook-dispatcher.ps1` 调用检查器**：
1. **调用识别与路径检查**：对已支持的载荷检查参数、写入意图和物理路径；未知工具、任意 shell 与客户端未启用 Hook 的情况不能宣称受完整保护。
2. **生产目录白名单扫描**：按有效策略（`project-policy.json` > `.ai-stack/stack-policy.json` > L1 默认，如 `src/**`、`<module>/src/**`、`pkg/**`、`config/**`）识别生产代码目录，并拦截 `.ai-sop/**` 与 `.ai-stack/**` 只读治理层写入。
3. **拒绝调用（Exit Code 2）**：已接线且识别成功的调用不满足归属条件时，Hook 拒绝该调用。它不是操作系统沙箱，不能防御同权限进程直接改写文件。

---

### 原理 2：SHA-256 证据一致性门禁（锁死需求与契约）

在复杂的开发任务中，大模型常常因无法解决某个边界 Bug，而“自作聪明”地修改原始需求或删除测试用例，谎称交付成功。

Agent-SOP 引入了**版本绑定与变化检测机制**：
- **两道独立人工门禁**：
  1. `01_server_rules.md`（业务需求）：人工确认后，计算 SHA-256 哈希写入 `00_workflow_state.json` 锁定。
  2. `06_design_contract.md`（设计契约）：必须先经过 `design-reviewer` 机器审查闭环（最多 2 轮熔断），再由人工确认并写入 SHA-256。
- **动态摘要比对**：后续校验检查适用需求、设计和证据的版本绑定。SHA-256 不是数字签名，不证明内容正确或批准者身份，也不防御同权限主体同时改写内容和摘要。

---

### 原理 3：跨 IDE 两阶段事务锁与 Session 状态机（Schema 1.1）

企业开发往往允许多个开发者、或同一个开发者使用多种工具（例如主界面用 Cursor，排查 Bug 用 Claude Code CLI，后台跑 Antigravity）协同工作。

Agent-SOP 实现了一套**无中心依赖的文件级两阶段事务（2PC）协调器**：
- **有序层级锁（Ordered Locking）**：统一按照 `Session -> Owner -> Grant` 严格顺序获取文件锁，避免锁顺序反转；仍需处理超时、进程中断和其他资源等待。
- **崩溃自愈与超时清理**：每次加锁操作均记录带有时间戳与状态（`PREPARED` / `COMMITTED`）的事务日志。若进程异常退出或断电，下次启动时自动执行 Crash Recovery 回滚或续期。
- **短期租约令牌（CommandGrant TTL）**：对单次命令执行颁发具有毫秒级 TTL 的一次性凭证，防止授权泄漏。

---

### 原理 4：机器机检测试追溯矩阵（拒绝人工盲目 Review）

- 传统的测试计划往往是一堆形式主义的自然语言。
- Agent-SOP 规定测试用例必须以结构化元数据标注：
  ```markdown
  <!-- meta: { "id": "TC-01", "title": "...", "covers": ["BR-01", "DC-02"], "priority": "P1" } -->
  ```
- 通过 `workflow-state.ps1 -Operation SyncCoverage` 自动生成机器可读的 `05_test_coverage.json` 覆盖矩阵。
- 在交付前，机检引擎会逐条扫描 P0/P1 用例的 `setup`、`trigger`、`assertions` 映射。**只要有任何一条核心业务需求未被自动化测试断言覆盖，交付命令直接报 FAIL 阻断**。
- T3/T4 Complete 还要求 `07_design_review.md`（绑当前 06 SHA）与编译/测试证据（`compile-evidence.json` 或 Task Run 证据绑当前工作区 digest；T4 额外校验宿主声明的 `tierGates.T4.requiredBatches`）。`build/classes` 不算编译过。分层见 [`docs/QUALITY_GATES.md`](docs/QUALITY_GATES.md)。

---

## 🤝 与 Superpowers 生态的深度融合与架构分工

在完整的 T3/T4 研发流程中，**Agent-SOP 与业界知名的 [Superpowers](https://github.com/obra/superpowers) 形成了完美的“大脑与身体”互补关系**：

```text
┌────────────────────────────────────────────────────────────────────────┐
│ 顶层认知编排器 (Cognitive Workflow Orchestrator): Superpowers          │
│                                                                        │
│  - superpowers:brainstorming           (多轮方案发散与反直觉探索)      │
│  - superpowers:writing-plans           (可执行敏捷任务分解)            │
│  - superpowers:subagent-driven-development (子智能体分发与自驱迭代)     │
│  - superpowers:requesting-code-review  (最终收尾审查)                  │
│  - superpowers:verification-before-completion (完工事实校验)           │
└───────────────────────────────────┬────────────────────────────────────┘
                                    │ 调度与驱动
                                    ▼
┌────────────────────────────────────────────────────────────────────────┐
│ 运行时治理操作系统 (Runtime Governance & OS Layer): Agent-SOP          │
│                                                                        │
│  🛡️ 工具调用级 PreToolUse Hook 物理阻断 (未获锁严禁写盘)                     │
│  🔐 需求与设计 SHA-256 内容一致性门禁 (防 AI 偷改断言)                │
│  👥 领域专家智能体 (design-reviewer / logic-auditor / 实现引擎)        │
│  🔒 跨 IDE 两阶段事务文件锁与崩溃自愈 (Schema 1.1)                     │
│  🚦 T1 / T2 / T3 / T4 人工选择，默认 T2 (平衡速度与完整度)             │
└────────────────────────────────────────────────────────────────────────┘
```

### 两者的角色与边界定义：
1. **Superpowers 是“顶层大脑”**：负责任务的思考流与认知编排。它指导 AI 如何有条理地与人类沟通、如何分解 Plan、如何调度子 Agent。
2. **Agent-SOP 是“骨骼与操作系统”**：负责底层的物理防护网与确定性基础设施。它将 Superpowers 的“纯提示词软约束”升级为“已接入工具调用的执行门禁”，并为每个执行步骤提供本项目专属的领域专家（替换掉了通用的 code-reviewer）。
3. **分层解耦与独立性**：
   - **T3 / T4 重型功能**：深度结合 Superpowers 的思考编排能力 + Agent-SOP 的物理治理底座（T4 额外强制校验宿主声明的 `tierGates.T4.requiredBatches`）。
   - **T1 / T2 修改**：完全不依赖 Superpowers；T2 须当次同步受影响规格、用例与宿主已有验收资产（已有才同步、无则不强建），T1 仅因急修/联调允许后置同步，但凡影响三类资产须用 `AddFollowUp` 记清欠项并在事后回补 `CloseFollowUp`。

---

## 🚦 执行强度 T 档分流

**全档位三层质量基石**：**规格/文档驱动开发 → 测试用例保底 → T4 验收资产加固质量**；**任何档位最终都须保持文档、测试用例与宿主已有验收资产同步不腐烂（无免同步档位）**。T1 是“先急交付、后补账”（允许当次后置同步，但须用 `AddFollowUp` 记清欠项并在事后回补 `CloseFollowUp`）；T2/T3/T4 须当次完成同步。默认 T2，人工指定优先；AI 动刀前先按任务性质与轻量探查判断是否更适合其他档位并主动建议，**不自行升降档**。

| 档位 | 核心取向与适用定位 | 本次交付要求 |
|---|---|---|
| T1 极速 | 人工明确选择，**先急交付、后补账（非免同步）**（紧急热修/等联调测 Bug） | 最快完成实现与编译；**凡影响文档、用例或已有验收资产且当次未同步，必须用 `AddFollowUp` 记清欠项，事后补齐并 `CloseFollowUp`** |
| T2 快速（默认） | **当次同步·轻量存量迭代**（规则调整、小功能扩展、常规修复） | 轻量改前探查（耦合/高危信号/存量资产与档位建议），明确验收点，代码与受影响规格/用例及宿主已有验收资产同步（已有才同步、无则不强建），编译及相关测试与 `RecordSync`；无需独立审核 |
| T3 完整 | 人工选择，**当次同步·纯底座/复杂重构**（无业务验收台或宿主未启 T4） | Superpowers 需求、设计、计划、实现、独立审核和完整验证（触及已有业务模块时同步已有验收资产）；复用仍有效的成果 |
| T4 强门禁 | 人工明确选择并在宿主配置 `tierGates.T4.requiredBatches`，**当次同步·业务功能 0→1 主力** | 完整继承 T3 全部门禁，并在 Complete 额外强制校验宿主声明的必过验收批次全部最新通过（未配置则 fail-closed 拦截） |

历史 `FAST_TRACK` 快通道已移除，纯文档等在 T1/T2 内说明验证适用性。Start/Resume 自动提醒未解决的待同步事项，不阻止启动或完成；人工改档使用 ChangeTier，保留历史证据。详见 [操作手册](SUPERPOWERS_MANUAL.md)。

---

## 👥 专家 Skill 矩阵

Agent-SOP 预置了高度分工的领域专家智能体（Subagents），在不同阶段各司其职：

| 角色 | 专家 Skill 名称 | 核心职责 | 调度机制 |
|---|---|---|---|
| 📐 **架构设计专家** | `design-architect` | 负责无损扩展、模块拆分与契约设计，产出 06 设计契约。 | Brainstorming 阶段按需咨询 |
| 🛡️ **设计方案审查官** | `design-reviewer` | 宏观规范守门与完整性自检，闭环自审自修，不浪费人工时间。 | 06 提交人工前的机器门禁 |
| 🔨 **高级开发工程师** | `implementation-engine` | 遵循 TDD 模式编写生产代码与测试代码，回填测试矩阵。 | Subagent 主实现者 |
| 🔍 **契约合规审计官** | `implementation-auditor` | 逐行比对代码与设计契约，检查编码规范与异常处理。 | Task 内审守门员 |
| 🧠 **高风险逻辑审计官** | `logic-auditor` | 专门审查能编译运行但语义错误的方法级、分支级隐蔽逻辑漏洞。 | 高风险逻辑专项内审 |
| 🧪 **资深测试开发 (SDET)**| `quality-assurance` | 自动化测试用例设计、断言有效性与全量回归保障。 | TDD 阶段与交付前校验 |
| 📋 **需求预处理专家** | `requirement-analyst` | 将产品需求文档（如 Docx）/草案提炼为结构化 BR/EX/AC 规范条款。 | 可选前置工具 |

---

## 🚀 3 分钟快速上手

### 1. 引入任何现有项目

Agent-SOP 对宿主工程是**零破坏、无侵入**的，直接支持 Java, Go, C++, Python, Rust, Web 前端等任意工程：

#### 选项 A：独立克隆引入（推荐，业务仓零 submodule 耦合）
```powershell
# Team 模式（推荐先将独立 .ai-workspace 仓克隆/初始化到项目根目录，使锁自动托管于 .ai-workspace/）：
git clone <你的 .ai-workspace 仓库URL> .ai-workspace   # 或新项目先: git init .ai-workspace
git clone https://github.com/jitawangzi/agent-sop.git .ai-sop
pwsh -NoProfile -File ./.ai-sop/distribution/bootstrap/install-ai-sop.ps1 -Mode Auto -Action Install
```

#### 选项 B：Git Submodule 引入（Solo 或单分支仓库可选）
```bash
# 在你的项目根目录下：
git submodule add https://github.com/jitawangzi/agent-sop.git .ai-sop
pwsh -NoProfile -File ./.ai-sop/distribution/bootstrap/install-ai-sop.ps1 -Mode Auto -Action Install
```

> **自动生成与迁移**：安装器会在项目根目录自动生成统一入口脚本 `ai-sop.ps1`、多端 IDE/CLI 挂载配置（`.agents/`、`.claude/`、`.codex/`、`.cursor/`、`.github/`、`.pi/`）以及版本锁定文件（当存在独立 `.ai-workspace/.git` 仓时默认写入 `.ai-workspace/ai-sop.lock.json`，避免污染业务分支；否则写入 `tools/ai-sop/ai-sop.lock.json`）。若已有项目从旧布局迁移到 Team 独立 `.ai-workspace` 仓，只需将 `tools/ai-sop/ai-sop.lock.json`（及可选 `ai-stack.lock.json`）移入 `.ai-workspace/` 提交，并在宿主业务仓 `git rm` 移除旧锁即可（`Doctor` 也会在检测到残留/分裂时给出迁移提示）。

### 2. 初始化三层项目骨架与日常运维

```powershell
# 新项目初始化（可选挂载 L2 技术栈规则包，CollaborationMode 支持 Team / Solo）：
pwsh -NoProfile -File ./ai-sop.ps1 InitHost -Stack <L2技术栈仓库URL> -CollaborationMode Team

# 环境一键自检（含三层策略、部署投影与可选 L2 Stack Doctor）：
pwsh -NoProfile -File ./ai-sop.ps1 Doctor

# 仓库完整性基线巡检（JSON Schema / 跨文档链接 / context-meta 锚点 / Verify）：
pwsh -NoProfile -File ./ai-sop.ps1 Check

# 更新 L1 通用流程引擎（.ai-sop）、更新锁文件并刷新全部投影（安装/校验失败自动回滚）：
pwsh -NoProfile -File ./ai-sop.ps1 SyncSop

# 更新 L2 技术栈规则包并刷新三层 Skill/Agent 投影：
pwsh -NoProfile -File ./ai-sop.ps1 SyncStack
```

```text
✔ PowerShell 7+          7.6.5
✔ Git CLI                git version 2.54.0
✔ Hook injected          .agents/hooks.json or .claude/settings.json
✔ Lock file              tools/ai-sop/ai-sop.lock.json
✔ Context dir            .ai-workspace/context
-----------------------------------------------
11/11 checks passed (All systems ready!)
```

### 3. 开始与 AI 结对编程

#### 路径 1：日常快速修改（T2 模式，单命令直达，推荐首次上手 ⚡）

直接在任何 AI 工具（Claude Code / Antigravity / Cursor / Copilot）中输入：

```text
按 T2 修复导入模块中的空指针异常。
```

> **执行效果**：AI 先 Discover 识别功能，再 Start 独立任务或 Resume 原任务，修改代码并同步受影响的规格/用例，通过 Task Run 编译与运行相关测试，用 RecordSync 记录同步结果，最后直接 Complete（内含完成校验，Verify 仅作可选的提前诊断）。无需完整头脑风暴或独立代码审核；未指定档位时同样默认 T2。

#### 路径 2：完整新功能开发 / 强门禁验收（T3 / T4 模式，双门禁严密闭环 🛡️）

当你希望按完整流程开发时，明确选择 T3（或配置宿主 `tierGates.T4.requiredBatches` 后选择 T4）：

```text
按 T3 开发批量导入功能 BatchImport，包括需求、设计、实现和验证。
```

若宿主需要启用 `T4`，先在宿主上下文仓库的 `.ai-workspace/context/verification-commands.json` 声明必过验收批次（引擎保持 100% 领域中立，由宿主声明具体批次名）：

```json
{
  "schemaVersion": "1.0",
  "tierGates": {
    "T4": {
      "requiredBatches": ["live-acceptance"]
    }
  },
  "commands": {
    "live_acceptance": {
      "kind": "test",
      "batch": "live-acceptance",
      "executable": "pwsh",
      "arguments": ["-NoProfile", "-File", "./scripts/live-acceptance.ps1"]
    }
  }
}
```

> **执行效果**：Agent-SOP 将自动接管整个研发流程，展开需求头脑风暴（产出 `01_server_rules.md` 待你确认）→ 架构设计并经 `design-reviewer` 机器审查（产出 `06_design_contract.md` 待你确认）→ 拆分任务并派发子智能体进行 TDD 编码与双重内审 → 全自动交付（选择 T4 时额外由宿主声明的必过批次硬门禁守门）！

---

## 🧪 全量自动化测试矩阵

底座仓库的验证范围以 [AGENTS.md](AGENTS.md#二按改动范围验证hard-requirement) 为准：普通说明文档和 Skill 指导文字使用相关检查；脚本、Schema、安装分发及关键治理规则变更仍须全量验证。该约定不改变宿主项目的任务档位与完成要求。

Agent-SOP 自身拥有极其严苛的自动化测试套件，全面覆盖状态机、AST 解析、并发锁竞争、崩溃自愈与两阶段事务：

```powershell
pwsh -NoProfile -File ./scripts/run-all-tests.ps1
```

运行器自动发现 `scripts/tests/*.tests.ps1` 并逐套报告结果；以本次运行的全部套件 **100% PASS** 为准。新增测试会自动纳入，不以手工维护的固定套数或输出示例作为验收依据。

---

## 🛠️ 支持的 IDE / Harness 矩阵

| Harness / 工具 | 准入支持等级 | 推荐使用流程 | 拦截机制 |
|---|:---:|:---:|---|
| **Claude Code** | `STRICT` (全功能) | 默认 T2，人工按需选 T1/T3/T4 | 深度挂载 `PreToolUse` Hook |
| **Antigravity** | `STRICT` (全功能) | 默认 T2，人工按需选 T1/T3/T4 | 跨 Subagent 治理与锁协同 |
| **Cursor** | `STRICT` (全功能) | 默认 T2，人工按需选 T1/T3/T4 | Rules & Hooks 自动投影 |
| **GitHub Copilot** | `STRICT` (全功能) | 默认 T2，人工按需选 T1/T3/T4 | Task/Subagent 桥接与门禁 |
| **Pi / 极简终端** | `BLOCKED` (轻量) | 默认 T2；T3/T4 缺能力时提示，不静默降档 | 静态规则与编译保护 |

---

## 🌐 English Summary

**Agent-SOP** is an open-source, industrial-grade governance engine and runtime operating system for AI coding agents.

### Why Agent-SOP?
- **Deterministic Guardrails**: Checks supported tool calls through enabled `PreToolUse` hooks. This is not an OS sandbox and cannot prevent arbitrary same-privilege writes.
- **Cryptographic Gates**: Binds requirements (`01`), designs (`06`) and execution evidence with SHA-256 content digests. Hashes are not signatures and do not prove semantic correctness or authorship.
- **Transactional Multi-Agent Locks**: Implements 2-Phase Commit (2PC) crash-safe journals and ordered file locks across multiple IDE sessions (Claude Code, Cursor, Antigravity, Copilot).
- **Task Tiers**: Built on a unified 3-layer quality foundation across all tiers (spec-driven docs → unit/regression tests → T4 host acceptance assets; no tier is exempt from preventing asset rot). Defaults to T2 (lightweight pre-change recon, implementation, syncing affected docs/tests/existing host acceptance assets, verification, and `RecordSync`). Users can explicitly choose T1 (urgent deliver-now, repay-later: compile first, record `AddFollowUp` for deferred docs/tests/acceptance assets and close later), T3 (full Superpowers workflow for infrastructure/base work), or T4 (primary 0→1 business feature tier: T3 plus declarative host `tierGates.T4.requiredBatches` fail-closed completion gates); agents advise on tier/risk without changing the selected tier. Deferred T1 work remains visible without blocking independent tasks.
- **Hybrid VCS & Runtime Isolation**: First-class support for both enterprise SVN working copies and Git monorepos with isolated port/directory sandboxes.

---

## 📄 开源协议 (License)

本项目采用 [MIT License](LICENSE) 开源协议。无论是个人开发者、独立工作室还是商业企业，均可免费引入、修改和商用。
