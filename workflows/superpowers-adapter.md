# Superpowers Adapter（唯一过程引擎）

宿主 `AGENTS.md` 是公共入口（源模板：[AGENTS.md](../distribution/templates/root/AGENTS.md)）；T3/T4 详细规则见 [T3/T4 执行参考](agent-t3.md)，无 taskId 的旧归属与旧证据见 [旧流程兼容与诊断](agent-legacy.md)。本适配器说明编排顺序，不另设一套档位、批准或完成规则。

## 修改任务入口（优先于下方兼容示例）

本规则只用于安装 SOP 的宿主。讨论、解释和只读审核无需档位或 Discover；转为修改源码、测试、配置或项目文档时，新任务、切换功能/工作区或跨 Agent 接管先 `ai-sop.ps1 Task -Operation Discover`，根据用户目标与已有记录选择 Start 或 Resume。独立新任务人工指定优先、未指定 T2；续做继承原档位。Start/Resume 成功后才能写入；首次修改前向用户说明已登记档位、来源及本档义务。同一会话连续执行已确认任务时无需重复 Discover / Resume 或播报；不要求用户记住接管口令。子 Agent 沿用 controller 的 taskId、档位与工作范围，但不自动继承会话写权限。只读审查不调用 Start/Resume/Recover/ConfirmTakeover；读取失败时报告路径或载荷错误，由 controller 处理。任务身份、档位和下一动作记录在功能目录的 `tasks/<taskId>/task.json`，与 SDD 计划内的 Task/Step 区分。

- T1/T2 使用任务自己的档位和验证，不因历史 T3/T4 规格自动升档；无需创建完整计划。
- T3/T4 沿用本适配器的需求设计、独立审查和覆盖要求。调用 `workflow-state.ps1` 的 ValidateChangeImpact、ValidateTestCoverage、VerifyCompletion 时带 `-TaskId`，避免误走旧执行证据规则。
- 用 `Task Run` 执行编译和测试并留存真实结果；T3/T4 测试批次提供实际覆盖的 CaseIds。原有文字编译摘录用于审查上下文，不能替代执行记录。
- T3/T4 Start 固定任务基线。用 `Task Changes` 获取本次内容差异，04 的 taskId/baseline/baselineInputDigest/changedFiles/changeSetDigest 必须对应当前任务；用 SetCaseScope 登记本次必测 CaseIds 和理由，包含 04 要求的回归用例。其他未开发用例不作为本任务执行要求，整体规格覆盖定义仍检查。可选 JUnitReports + CaseMap 从报告映射结果。
- 检查 04 分析后使用 `Task ReviewImpact` 记录当前绑定；证据就绪后直接 `Task Complete`，内含完成校验，只完成本次修改。`Task Verify` 仅作可选的提前诊断。
- 日常任务和进度查询用 Task Discover；需要核对当前代码的证据适用性时用根 Status 或 Task Status。异常中断或归属丢失先 InspectRecovery，再按诊断 Recover → Resume。发现 RUNNING 先检查实际进程和日志，不能覆盖旧运行记录。常用验证命令可由宿主 context/verification-commands.json 提供，用 Run -Profile 调用。
- 长任务重要节点按需 Checkpoint；中断或环境阻塞时直接 Suspend 保存未完成项并释放执行占用。独立后续任务另建身份，接管 Resume 保留原身份和档位。
- 不同功能可在独立工作区并行；同功能在不同工作区允许 T1/T2 互相并行以及 T3/T4 与 T1/T2 并行，同工作区仍串行，T3/T4 与 T3/T4 并行暂不支持。合并后的输入需要重新验证，详见 [并行与恢复](../docs/PARALLEL_TASKS.md)。

下方旧 Claim/Complete 与功能级 evidence 命令用于未迁移任务的兼容路径；新任务以本节及 `shared-artifacts.md` 为准。

## 实现子会话的执行权

父会话先派发身份登记，子会话 Task Join 回报真实 nativeSessionId；父会话 Delegate 后再恢复同一子会话。父归属保持不变，委派期间只有该子会话编辑和 Run，父会话可派发、读取和控制任务。完成后先 RevokeDelegation，再记录同步、审查和完成门禁。子会话不 Resume/ConfirmTakeover；没有可靠会话 ID 或客户端不能恢复同一子会话时，由父会话自行实现，不冒用父身份。详见 [执行委派与恢复](../docs/EXECUTION_DELEGATION.md)。

## 归属

**Superpowers 是 T3/T4 的完整过程引擎**。六个 harness 使用同一任务入口，默认 T2；STRICT 表示具备 T3/T4 能力，不表示自动选择 T3/T4。T1/T2 按各自轻量流程执行，不要求加载完整 Superpowers 编排。工具能力不足时说明缺口，不能自行改档（见 `harness-capability.ps1`）。`workflow-orchestrator` 是人工按需调用的独立审计编排器，不是新任务的默认入口。

## 流程

先 Discover，再为独立工作 Start 或为原任务 Resume。默认 T2，人工指定优先：T1 实现与编译，T2 实现、相关规格/用例同步及编译/相关测试；两者无默认独立审查。下图仅展开人工选择的 **T3**（T4 完全同构并额外在 `Task Complete` 强制校验宿主 `tierGates.T4.requiredBatches`）：专家 Skill 作为执行单元与门禁组件调用。

```text
Task Discover -> Task Start -Tier T3 -UserRequest "人工选择原话"（T4 用 -Tier T4；或 Resume 原 T3/T4 任务）
              -> 向用户说明已登记 T3/T4、来源和本档义务
-> superpowers:brainstorming
     （一轮调用，两次独立呈递：需求探索 -> 人工确认 01_server_rules.md
       -> 续做设计 -> design-architect 产出 06_design_contract.md
       -> design-reviewer 机器审查（闭环自审自修，不进人工门禁）
       -> 人工确认 06_design_contract.md）
-> quality-assurance(PLAN)（产测试范围/覆盖矩阵/风险清单及旧系统扩展表征定义）
-> test-plan-auditor（独立审计测试计划范围与覆盖矩阵，不构成人工门禁）
-> superpowers:writing-plans（Task 粒度见下：小改动默认 1 个 Task，禁止按层拆；旧系统扩展将表征 Case 编入首 Task）
-> superpowers:subagent-driven-development + TDD
     实现者 = implementation-engine（执行单元；每 Task 交【编译证据】）
     每 Task 内审 = implementation-auditor / logic-auditor（执行单元，按风险；无编译证据不派）
-> quality-assurance(VERIFY) & ValidateTestCoverage（按路径决策表执行验证并校验覆盖闭环）
-> superpowers:requesting-code-review（整体收尾审查）
-> superpowers:verification-before-completion
-> Task Complete（内含完成校验；Task Verify 仅作可选的提前诊断）
```

**流程关键点**：
- 需求与设计默认在同一轮 `brainstorming` skill 调用中连续产出，分两次独立呈递人工确认。合并呈递须满足 [T3/T4 执行参考「人工 review 阶段」](agent-t3.md#人工-review-阶段) 的用户显式要求、DC≤3 且无存储迁移条件，仍分别写入两道 Approve；DESIGN_ONLY 技术契约调整按同节规则处理，不把例外变成默认。
- 设计产出后由 `design-reviewer` 做**机器闭环自审自修**（宿主宏观规范守门 + 设计完整性自检 + 通用及技术栈缺陷模式对照），不进人工门禁、不占人工时间；存在 `BLOCKER`/`MAJOR` 未修复时不交人工确认。机器闭环**最多 2 轮**（审查→修正→重审）；第 2 轮后仅剩 `MINOR`/`INFO` → 自动豁免通过（`PASS_WITH_WARNINGS`）；仍有 `BLOCKER`/`MAJOR` → 交人工确认。`design-reviewer` 阻断级（`BLOCKER`/`MAJOR`）可判 `NEEDS_FIX`，建议级（`MINOR`/`INFO`）不得判 `NEEDS_FIX`（防挑刺震荡）。**硬证据约束**：进入 `QA(PLAN)` / `writing-plans` 前必须附 `design-reviewer` 审查报告（含 PASS/NEEDS_FIX/PASS_WITH_WARNINGS、发现分级、专项覆盖、循环轮次）；本条仅适用于 T3/T4，无报告不得推进。**独立派发约束**：`design-reviewer` 必须用 Agent 工具作为独立 subagent 派发（`subagent_type=design-reviewer`），禁止用 `Skill()` 内联自审；NEEDS_FIX 时由 controller 回派独立的 `design-architect`（Agent 派发）修正，禁止 design-reviewer 自改方案。
- **先规划覆盖再切分计划**：`06` 人工确认后先由 `quality-assurance(PLAN)` 产出测试范围与覆盖矩阵（经 `test-plan-auditor` 自动审计），再进入 `writing-plans`。GREENFIELD 不前置最终实现细节（具体新 TC 在 TDD 中产出）；LEGACY_EXTENSION 的旧行为表征 Case 在此阶段定型并编入首个 Task。
- **LEGACY_EXTENSION 例外**：旧系统加类型/改分发时，抽 1–2 个共享同一分发的 `IDENTICAL_TO_LEGACY` 表征 Case，必须在改生产代码前写好，并能在当前基线上跑绿。锁的是已有行为，不是尚未实现的新类型，也不是每个旧类型一条 Case。表征 Case 必须声明 `assertions.persistenceColdReload` 并在载体方法体包含符合宿主契约的存储冷重载调用。
- `implementation-auditor`/`logic-auditor` 是 subagent **内审执行单元**，全部 Task 内审通过后由 `quality-assurance(VERIFY)` 执行选定验证路径（含适用时的 Path B 完整业务链路）并配合 `ValidateTestCoverage` 校验证据与覆盖闭环。**Complete 不读实现/逻辑审计报告**（自报）；机器硬门禁分层见 `docs/QUALITY_GATES.md`。

## writing-plans Task 粒度（仅 T3/T4，项目叠加）

`writing-plans` 是 Superpowers 原生技能；本节省制切分，避免小需求被切成多次「实现→编译→内审」。不上机器门禁、不按 Task 个数计分。

**Task ≠ Step：**

| | 是什么 | 过几关 |
|---|---|---|
| **Task** | 审查员能单独批准或否决的交付切片 | 一次实现 + 编译 + 内审 |
| **Step** | Task 里的 2–5 分钟动作（写失败测试、最小实现、跑绿、commit） | 不过独立内审 |

**默认合成 1 个 Task**：同一条协议/存储/埋点切片、共享同一批类型与文件、审查无法批准 A 而否决 B。入参、内存结构、回包、埋点并进这一个 Task，里面用多个 Step 做 TDD。

**才拆成多个 Task**：审查员能批准其中一个、否决另一个仍有意义——例如几乎不交的文件集、可独立交付的入口、旧系统扩展里「先表征锁旧行为」与「再提交新类型」必须分开（表征须在改生产代码前跑绿）。

**禁止**：按分层拆（Model / Process / TA / 测试各一个 Task）；把「2–5 分钟」当成 Task 粒度。复杂大功能、多入口、多存储边界仍应拆。

SDD 按计划串行执行，不会在执行期合并 Task。切错了，贵的是多轮编译和内审，不是少写两行计划。

## 编译准入再审查（仅 T3/T4，SDD 硬约束）

controller 派发实现/修复时同时传入已有验证批次、命令/Profile 和用例映射；实现者复用这些批次留存 RED/GREEN 与复测，不按轮次新建批次。收到交工后继续独立复审及收尾，不能把一次测试成功当作已完成任务。旧任务出现多个失败/过期批次时，按 [验证续做与收尾](../docs/VERIFICATION_CONTINUATION.md) 核实并重跑，不能删历史或改成通过。

每个 Task 的合法顺序只有一条：

```text
implementation-engine（一次只做一个 Task）
  -> 编译成功（见下）
  -> 把【编译证据】交回 controller
  -> 才派 implementation-auditor
  -> 按风险再派 logic-auditor
```

审计官不是编译器：缺 import、改坏方法签名、调用方对不上，只有宿主编译命令能报。未编译就派审，得到的 PASS 没有审查对象。

**编译命令**：生产代码改动后必须跑宿主生产编译（使用宿主 `verification-commands.json` 编译 Profile 或宿主构建命令）。本 Task 还改了测试源时，必须再编译测试源。构建输出目录存在不算编过。只有构建工具客观不可用才允许标环境阻塞，不得用「先审后编」代替。

**【编译证据】最低字段**（写在实现者交工报告里，并由 controller **原样粘贴**进内审 prompt；任务模式的机器证据由 Task Run 记录，摘录不能替代它。只有无 taskId 的旧流程读取功能级 `compile-evidence.json`）：

- `command`：实际执行的宿主编译命令或 Profile
- `exitCode`：必须为 `0`
- `excerpt`：含宿主构建工具的真实成功标记

无此块、`exitCode≠0`、或 engine subagent 尚未返回：**禁止**派 `implementation-auditor` / `logic-auditor`。

**禁止（本次会话已实测的假绿路径）**：

1. engine 还在跑就并发派审计官。
2. 一条 prompt 把 Task 1–N 全部交给同一个 engine，然后立刻审。必须 **一 Task 一实现者**，该 Task 编译通过并内审通过，才做下一个。
3. controller / 编排会话自己改生产代码或测试源。编译失败、审计要修、缺符号，一律回派 `implementation-engine` `REPAIR`，修完再编译再审。
4. 用收尾 `requesting-code-review` 替代被作废的任务内审。收尾审的是全量一致性，不能给「未编译时那次 PASS」续命。

**生产代码或测试源任何再改**（含纯补 import、改回签名、按审计意见改分支）：先前该 Task 的内审 PASS **作废**。顺序仍是：engine 修 → 再编译 → 再派内审（logic 按风险）。不得沿用旧 PASS。

## 人机交互

以下需求、设计确认与 SDD 编排适用于 T3/T4；T1/T2 只澄清影响当前实现的必要信息，不新增批准阶段。

- 每轮最多 3 个聚焦问题，每个聚焦单一决策点，允许用户一句话给齐（统一口径见宿主 `AGENTS.md`「汇报与版本控制」与 `.ai-sop/workflows/agent-t3.md`「人工 review 阶段」）。
- 对有意义的备选方案进行比较并推荐其一。
- 需求与设计可在同一 brainstorming 内多轮澄清与分段确认。
- 只有完整的 `01_server_rules.md` 与 `06_design_contract.md` 需要最终确认。
- 设计最终确认后自动继续，除非需求/设计变得模糊或环境被阻塞。
- 不要让用户选择执行策略；当任务可独立 review 时默认采用 `subagent-driven-development`。
- **子代理进度可见（覆盖 Superpowers SDD）**：原生 `subagent-driven-development` 写「不要向人汇报进度 / progress summaries waste time」——**对本项目不生效**。每个独立 subagent（`design-reviewer` / `design-architect` / `implementation-engine` / `implementation-auditor` / `logic-auditor`）**返回后、发起下一串工具或下一个 subagent 之前**，controller 必须先向用户输出可见进度（1–3 行）：谁完成、结论（PASS/FAIL/阻塞/已交编译证据）、下一步。预计超过约 10 秒的编译/测试/门禁扫描，开始前同样先报正在跑什么。禁止 subagent 已 idle 后连续静默调工具，导致主窗口像卡死。无需固定的回复末尾状态行；有意义的进度不能省略。

## 领域专家（执行单元，非流程节点）

Superpowers 自身不含具体技术栈与宿主工程上下文。它的 `subagent-driven-development` 派发实现者与审查者时，**必须使用本项目的领域专家 Skill，禁止用 general-purpose 或 Superpowers 默认 agent**：

| 角色（执行单元） | 必须用的专家 Skill |
|---|---|
| 实现者 | `implementation-engine` |
| 每 Task 内审（实现/契约合规） | `implementation-auditor` |
| 每 Task 内审（高风险分支/状态/语义） | `logic-auditor` |
| 设计方案审查（人工确认前，机器闭环） | `design-reviewer` |

brainstorming 节点按需咨询 `design-architect`；设计产出后由 `design-reviewer` 机器审查；测试覆盖校验用 `quality-assurance`/`test-plan-auditor`。这些是**咨询/校验/审查**，不是流程节点。

**需求预处理（可选前置，手动）**：复杂 docx 资料可手动先调 `requirement-analyst` 产 `00_server_rules_draft.md` 草案，brainstorming 基于草案定稿 `01_server_rules.md`。简单需求跳过。不进主流程必经链。

被 Superpowers 调用时：
- 使用专家的领域 checklist 与交付格式
- **不 emit/apply 自定义流程的 Handoff JSON**
- **不创建或修改 `.ai-sop/runtime/`**
- 把发现返回给 Superpowers controller

任何编辑规范产物的专家调用都属于修改型工作，沿用 controller 的任务范围与档位，但子会话不自动获得写入授权；优先由 controller 落盘，确需交接时按串行交接流程执行。只读 review 直接返回审查结果，由 controller 写入报告与门禁，不认领或接管父任务；读取仍须通过载荷和物理路径检查。

**专家 Skill 自包含（禁止再读 Superpowers 原生全文）**：
专家执行单元只读本仓库对应 `SKILL.md`。**不要**再去读本机 Superpowers 插件模板（`implementer-prompt.md`、`task-reviewer-prompt.md`、`code-reviewer.md`、`test-driven-development` 等）——那些是 controller 派发/流程模板，与专家 overlay（按协议走查等）冲突。需要的通用纪律已内联在专家 Skill 正文。T3/T4 编排仍由 controller 显式调用 Superpowers 流程 skill。
- **Controller 派发子智能体时的显式 Skill 注入契约 (Prompt Injection Contract)**：
  Controller 在派发 subagent 时，必须在 subagent prompt 的开头显式指明其角色与对应 Skill 路径（这是 prompt 文本约定，不是文件 loader），并附同一句默认规范（文件存在才要求 Read）：
  - **【默认工程规范】**（`design-architect` / `design-reviewer` / `implementation-engine` / `implementation-auditor` / `logic-auditor` 均须带上）：`请按单跳插槽用 Read 打开 .ai-stack/rules/{coding-style-base,architecture-principles,defect-catalog}.md（存在即加载，无栈项目静默跳过）与 .ai-workspace/context/{coding-style,project-summary,defect-checkpoints}.md（若存在）；其中 coding-style.md 是本角色的默认工程规范，已批 06 不得违反其中硬规则（无 [AUDIT-EXEMPT] 不得用「符合契约」开脱）。不得只凭 Skill 摘要代替阅读原文。`
  - 派发架构师：Prompt 必须包含 `【角色与规范】你的角色是 design-architect，请首先读取并严格遵守 .ai-sop/skills/design-architect/SKILL.md。` + 【默认工程规范】
  - 派发实现者：Prompt 必须包含 `【角色与规范】你的角色是 implementation-engine，请首先读取并严格遵守 .ai-sop/skills/implementation-engine/SKILL.md 的实现规范。` + 【默认工程规范】
  - 派发内审者：Prompt 必须包含 `【角色与规范】你的角色是 implementation-auditor（或 logic-auditor），请首先读取并严格遵守 .ai-sop/skills/implementation-auditor/SKILL.md（或 logic-auditor/SKILL.md）的审计规范。` + 【默认工程规范】 **并且必须粘贴本 Task 实现者返回的【编译证据】**（`command` + `exitCode=0` + 成功摘录）。缺编译证据不得派发。
  - 派发设计审查者：Prompt 必须包含 `【角色与规范】你的角色是 design-reviewer，请首先读取并严格遵守 .ai-sop/skills/design-reviewer/SKILL.md 的审查规范。` + 【默认工程规范】
  - 调用 `writing-plans`：必须先遵守本文件「writing-plans Task 粒度」。紧耦合小改动默认 1 个 Task；禁止把 2–5 分钟 Step 写成多个 Task。

## 三层审查定位（职责不重叠）

| 层 | 何时 | 视角 | 执行 |
|---|---|---|---|
| 单任务内审 | 每个 Task（subagent 内） | spec 合规 + 代码质量 + 高风险逻辑 | `implementation-auditor`/`logic-auditor` 作执行单元 |
| 整体收尾 | 全部 Task 后 | 流程合规 + 整体一致性 | Superpowers `requesting-code-review` |
| 全功能审计（可选手动） | 交付后按需 | 跨任务契约一致 + 整体系统状态正确性 | `workflow-orchestrator` AUDIT_ONLY 全盘（见下） |

**审查铁律（仅 T3/T4）**：每个 Task 先编译通过，再 spec 合规审查 → 代码质量审查（顺序不可颠倒）→ 发现问题则回派实现者修复并再编译 → 重新审查 → 通过才标记该 Task 完成。整体收尾 `requesting-code-review` 独立于 subagent 内审，禁止跳过（哪怕 1 行改动），也**不能**替代未编译或已过期的任务内审。

## 模型分级调度

Superpowers 控制器派发 subagent 时，应按角色复杂度选档，平衡成本与质量。**轮次比 token 单价更费钱**——便宜模型在多步任务上多轮反而更贵；但纯转录/机械任务用便宜模型省。各 harness 都支持按 subagent 指定模型（Claude Code 与 Copilot 用 frontmatter `model` / per-invocation `model` 参数；Antigravity 用 agent 定义 `model` 字段）。注意 PI 核心无 subagent（能力准入 BLOCKED，支持 T1/T2），Cursor/Copilot/Antigravity 的 subagent 能力见 `harness-capability.ps1`。

用 **harness 无关的档位概念**，不写死模型名（各 harness 的可用模型不同，按其实际可选映射）：

| 档位 | 适用角色 | 理由 |
|---|---|---|
| **最强可用** | `design-architect`（架构设计）、`design-reviewer`（设计审查）、`requesting-code-review`（整体收尾）、`logic-auditor`（高风险逻辑）、`bug-debugger`（复杂根因溯源） | 需判断力/全局观/跨任务推理，错判代价高 |
| **标准** | `implementation-engine`（一般实现）、`implementation-auditor`（实现合规）、`quality-assurance`、`requirement-analyst` | 多文件协调与规范判断，需要稳定性 |
| **便宜** | `implementation-engine`（机械任务：纯转录、单文件小修、配置值改动）、`test-plan-auditor` | 规则明确、判断少，cheap 档足够 |

**派发铁律**：
- 派发时**显式指定 model**，不要省略（省略会继承会话默认模型，往往是最强最贵档，悄悄抵消分级收益）。
- **修复循环升档**：subagent-driven-development 的修复循环 R1-3 续派原模型；R4-5 换比卡住档位**高一档**的模型（卡住通常是实现者看不到自己的问题，需更强推理）。
- **任务复杂度信号**（实现任务）：1-2 文件 + 完整 spec → 便宜档；多文件 + 集成 → 标准档；需设计判断/广域理解 → 最强档。
- 当 plan 文本已含**完整待写代码**时，实现是"转录 + 测试"，用最便宜档。
- 单文件机械修复用最便宜档；subagent 内审按上表角色档位，不随实现任务降档。

**harness 限制**：若某 harness 不支持 per-agent model（或如 Copilot 部分版本 dispatch 路径不生效），则该 harness 全程用会话默认模型，文档指导作为"理想配置"记录，不阻塞流程。

## 全功能审计（手动，人工把关，不进主流程必经链）

单任务审计正确 ≠ 整个功能跨任务正确。对于复杂大功能，交付后可**手动触发**全盘审计，查跨任务的契约一致性、高风险逻辑与整体系统状态正确性——这是通用 `requesting-code-review` 覆盖不全的领域深度视角。

由 `workflow-orchestrator` 承载（它是 Superpowers 主流程之外的**人工手动片段编排器**）：手动触发 → 按序调 `implementation-auditor`+`logic-auditor` → 汇总报告交人工 → 人工决定下一步（不自动推进，不靠状态机）。`audit_fix_policy` 取 `REPORT_ONLY`（只出报告，默认，人工判断哪些改/哪些是允许的例外）或 `AUTO_REPAIR`（自动修复并回归）。

触发方式与模板见 `.ai-sop/SUPERPOWERS_MANUAL.md`。`AUTO_REPAIR` 修复生产代码后须重新走内审与验证。

## AUDIT-EXEMPT（审计例外声明）

工程实践存在"规则上不通过但有意允许"的反模式（如通常服务端不下发配置表给客户端，某些特殊场景允许）。这类有意例外在 `01_server_rules.md`/`06_design_contract.md` 条款行标 `[AUDIT-EXEMPT: 原因]`，**必须经人工确认**（随文档进门禁，不允许事后补）。`implementation-auditor`/`logic-auditor`/`design-reviewer` 见该声明对命中项降为 `INFO` 不阻断；理由须充分、范围须明确，否则仍要求补全。与 `[TEST-EXEMPT]` 对称。

## 不适用本项目

- `superpowers:dispatching-parallel-agents` — 不另起并行编排；不同功能的独立工作区和测试数据隔离遵循宿主 context 与 SOP 任务规则。
- `superpowers:using-git-worktrees` — 不自动创建 worktree；代码隔离方式由宿主版本控制约定决定，不能把所有宿主都当成 SVN 工程。
- `superpowers:executing-plans` — 与本 SOP 的 T3/T4 编排重叠；T3/T4 统一用 `subagent-driven-development`。
- `superpowers:finishing-a-development-branch` — 收尾由验证、Task Complete 和宿主提交约定管理，不额外引入另一套分支交付流程。
- `superpowers:systematic-debugging` — 缺陷排查与 T3/T4 调试统一以本仓库原生 `bug-debugger` Skill（`.ai-sop/skills/bug-debugger/SKILL.md`）为准；其已吸收根因优先、反向溯源与失败止损纪律，并补齐 Phase 0 只读分诊、A/B/C 三分类与 SOP `Task Run` 衔接，避免两套调试提示词冲突。

## 执行强度分层

默认 T2，人工指定优先；档位属于本次任务，接管保留，独立新任务不继承。Agent 负责影响分析与建议，不自动升降档。新 Start 选择 T1/T3/T4 必须带 UserRequest 保存已有人工原话；无依据时按默认 T2，不把“简单”“尽快”推断为 T1。选择留痕不是人工身份认证，已有明确选择不重复询问。

- **T1（先急交付、后补账，非免同步）**：先 Start 再实现，通过 Task Run 编译。全档位均不允许文档/用例/已有验收资产长期腐烂；T1 仅因等联调/急修允许当次后置同步，凡影响三类资产且未当场同步的，**必须**用 `AddFollowUp` 明确记账并在事后补齐 `CloseFollowUp`（纯不影响三类资产时才不创建待办）。已选择 T1 不重复确认。
- **T2（当次同步·轻量存量迭代，默认）**：先做轻量改前探查（核对耦合、高危信号与存量资产；若更适合 T3/T4 则主动建议但不自行升降档），需求与验收点明确即可实施，同步受影响的需求、设计、用例及宿主已有验收资产（已有才同步、无则不强建），编译和相关测试通过；RecordSync 记录已更新或无需更新的具体依据。无需头脑风暴、正式计划、独立代码审核，也不默认启动完整业务环境。
- **T3/T4（当次同步·完整设计/验收主力）**：本适配器的完整 Superpowers 流程（T3 聚焦纯底座/无业务验收台复杂改造，触及已有业务模块时同步已有验收资产；T4 为业务功能 0→1 完整交付主力，额外强制校验宿主 `.ai-workspace/context/verification-commands.json` 声明的 `tierGates.T4.requiredBatches`）；已有成果仍适用于当前输入与范围时复用。T3/T4 所需工具或 T4 `supportedTiers` 不可用时说明缺口，不自行降档。
- **适用性**：T1/T2 的 SetApplicability 需要完整 startInputs，起点至当前改动仅限 Start 前声明的 nonExecutable 路径，且策略未变；理由本身不能豁免源码变化。Start 输出起点采集结果，需要完整起点时在修改前 Start -CaptureBaseline；UNAVAILABLE 不阻塞普通本档验证。失败、缺测试、环境故障不是不适用。历史 `FAST_TRACK` 快通道已移除；纯文档/配置适用性通过 T1/T2 与 `SetApplicability` 处理。
- **变更与提醒**：ChangeTier 必须附人工原话和原因；保留失败证据。Start/Resume 自动提示当前工作区未解决 FollowUp，不等待确认、不自动扩展任务。具体命令见 SUPERPOWERS_MANUAL.md。

T2 更新已批准规格语义需 ResetApproval，避免旧批准继续代表新版本，但无需当次重走 T3/T4 批准；相关 T3/T4 验收时再确认。T1 待同步项和旧任务的验收状态均不阻塞独立新任务。

## 领域门禁组件（节点级，非流程引擎）

以下脚本作为 Superpowers 关键节点的**校验组件**被调用，不作为流程引擎：

- 需求/设计确认：`workflow-state.ps1 -Operation Approve`（写入 SHA-256 与确认状态）。
- 覆盖完整性校验（实现后）：`workflow-state.ps1 -Operation ValidateTestCoverage`。
- 人工确认后继续：`workflow-state.ps1 -Operation ValidateApproval`。

```powershell
pwsh -NoProfile -File .\.ai-sop\scripts\workflow-state.ps1 -Operation ValidateTestCoverage `
  -Path ".ai-specs\features\<FeatureName>\05_test_coverage.json"
```

覆盖校验在**实现后**进行：TDD 产出 TC 后，校验需求/设计到用例的追溯是否完整。校验发现都自动修复。需求/设计缺口返回对应的人工确认阶段。

## review 与验证

- 单任务内审（subagent 内）覆盖该 Task 的 spec 合规、代码质量与高风险逻辑，由 `implementation-auditor`/`logic-auditor` 作执行单元完成。**准入**：实现者已返回【编译证据】且 `exitCode=0`；否则不得派审。生产代码再改后必须再编译再审。
- 整体收尾由 Superpowers `requesting-code-review` 完成，覆盖流程合规与整体一致性。
- 跨任务全盘审计为可选的手动全功能审计（见上），按需触发。
- QA 遵循项目测试上下文与 `quality-assurance` 的路径决策表。覆盖定义用 SyncCoverage；执行通过 Task Run 保存证据，T3/T4 使用 SetCaseScope 登记本次必测用例（T4 另需通过全部宿主声明的 `tierGates.T4.requiredBatches`）。未使用 taskId 的历史流程才按旧功能级兼容规则处理 executionEvidence，不给新任务补旧证据。
- 完成校验会复查测试覆盖与所需的项目测试。

## 宿主版本控制与并行

先读取宿主 context 的版本控制与并行约定，确认代码、`.ai-workspace`、`.ai-specs` 各自所属仓库；它们可能使用不同 VCS。公共规则见宿主 `AGENTS.md`「汇报与版本控制」「按需加载参考」与 `.ai-sop/docs/PARALLEL_TASKS.md`。同功能有限并行使用独立工作副本和 TaskId，允许 T1/T2 互相并行以及 T3/T4 与 T1/T2 并行，合并后重新验证；不增加测试数据隔离服务或跨工作区串行队列。共享外部环境的使用遵循宿主已有约定。

以下仅适用于明确采用 **SVN + 本地 Git 检查点** 的宿主：SVN 是团队源码真源与代码隔离手段，本地 Git 仅作 SDD 的 commit 检查点 / review diff / 回滚。项目如提供运行时隔离工具，按项目 context 使用，通用流程不假定存在 Tomcat 或特定脚本。

推荐：

1. 在带 `.svn` 的 SVN 工作副本里开发（每功能一 SVN 分支）。
2. 检测并维护本地 Git 检查点仓库；宿主已约定使用它但尚不存在时，初始化无 remote 的 Git、排除构建产物/SVN 元数据并建立 baseline。它仅用于 SDD 检查点（commit/diff/回滚），不承担隔离，不覆盖 SVN properties。
3. 开发、测试与 review 都在该 SVN 工作副本中进行。
4. 交付前：`svn status` / `svn diff` 确认改动范围，对新增文件 `svn add`、删除文件 `svn delete`（未跟踪文件 `?` 不会被 `svn commit` 包含）。
5. 通过 SVN 提交（`svn commit` 涉及团队真源，由人工确认提交，不由 AI 自动执行）。
6. 如需合并到主干/其他分支，用 `svn merge`（有冲突检测，**禁止用文件复制覆盖**，会静默回退他人代码）。

**SVN 宿主禁止“Git worktree 开发→复制回 SVN 工作副本”**：缺少 `.svn` 元数据的目录不能直接完成 SVN 操作，文件复制覆盖也会静默回退他人代码；应使用宿主规定的工作副本与合并流程。若宿主提供 `.ai-workspace/workflows/parallel-development.md`，按需读取其代码和运行时隔离细则。

## 跨工具协作等价规范（工具中立）

以下规则不绑定任何特定 AI 客户端或模型厂商，适用于多工具/多模型协同推进同一 SOP 任务：

1. **外部已收敛方案直通导入**：若需求与技术方案已在外部评审工具、文档或另一 AI 会话中达成共识，可直接将收敛内容落盘为规范产物 `01_server_rules.md` / `06_design_contract.md`（优先位于 `.ai-specs/features/<FeatureName>/`，历史仓库兼容 `.ai-workspace/specs/features/<FeatureName>/`），无需重复执行冗余的头脑风暴问答；导入后仍必须完整通过 `design-reviewer` 审查与 `workflow-state.ps1 -Operation Approve` SHA-256 门禁（不可跳过机器校验）。
2. **外部多模型只读审核收尾等价条件**：收尾审查（`requesting-code-review` 阶段）允许由独立外部多模型只读审核替代或增强，前提是同时满足：① 审核上下文与实现上下文物理隔离且纯只读；② 明确绑定当前 commit / diff 范围并输出分级发现（BLOCKER/MAJOR/MINOR/INFO）与结论；③ BLOCKER/MAJOR 全部修复并完成回归；④ 不得替代或豁免任何 `Task Run` / `Task Complete` 机器门禁。
3. **Task Suspend 写锁交接规范**：将活跃写入任务跨工具、跨会话或跨终端交接前，原会话必须先执行 `Task -Operation Suspend -NextAction "<下一步>" -Notes "<交接摘要>"` 优雅释放写锁并持久化交接状态；接收方按 `Task Discover` → `Task Resume` 承接，严禁跳过 `Suspend` 直接强行接管或依赖超时清理。

## 归属强制

实际接入 PreToolUse 的适配器通过 `./.ai-sop/scripts/hook-dispatcher.ps1` 调用 `guard-production-edit.ps1`。所有识别出的工作区 FILE_EDIT（含测试、配置及项目文档）都检查会话绑定的 ACTIVE task、合法档位及 owner 身份；只有旧 owner 时先通过 Resume 收编，不能直接 Claim 代替任务入口。安全读取和专用登记/恢复命令保留各自路由。

正常 T1 仍需任务登记及本档验证。`.ai-sop/.guard-disabled`、一次性 `.guard-token.json` 和 `AI_SOP_SKIP_OWNER_GUARD=1` 仅用于人工明确的紧急维护，输出 GUARD_DISABLED / GUARD_DISABLED_FOR_FEATURE；Agent 不得自行以小改或赶工为由启用，停用不代表 T1 合规或任务完成。

写前阻断取决于工具真实执行 Hook 及调用识别，配置文件存在不能证明接入成功，也不保证识别任意 shell 写入。Codex 的原生 Hook 需客户端审核信任；所有客户端仍须遵守任务入口、档位回显及 Complete。详见操作手册「任务写前 Guard」。

## 归属完成

任务模式使用 Task Run 留证，T2 另用 RecordSync 说明同步结果，证据就绪后直接 Task Complete；收尾说明实际档位、同步/延期范围、验证结果及 Complete 是否成功。允许暂停或报告未完成，不以阻止结束回复替代完成门禁。失败按返回缺项修复；不把 Verify / Status 串成固定收尾步骤。长任务在重要阶段用 Checkpoint 保存下一动作；暂停时直接 Suspend 并带 NextAction / Notes，无需紧邻重复 Checkpoint。异常中断先 InspectRecovery，再按诊断 Recover → Resume。独立新修改沿用功能名、创建新 taskId。只读审计不创建任务或认领归属。

仅没有 taskId 的旧归属使用 ledger 中的 owner ID 调用 `workflow-owner.ps1 -Operation Validate` / Complete；不得把旧命令用作新任务的捷径。事务不确定时保留 journal 与目标文件，Preflight 只做诊断，不通过删除日志或强制释放绕过。

各 harness 统一 `SUPERPOWERS` 归属，`agent` 字段区分实际工具（CLAUDE_CODE/COPILOT/ANTIGRAVITY/CURSOR/CODEX/PI）。`CUSTOM_SKILLS`/`GEMINI` 作为兼容身份保留（供历史运行恢复等场景）。Codex 的直接 Claim 使用 `CODEX_SESSION_ID` 注册 session；Pi 通过项目扩展注册原生会话，旧 bootstrap 仅保留兼容用途。
