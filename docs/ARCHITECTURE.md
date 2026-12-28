# AI SOP 架构与维护指南（开发者文档）

> 面向：维护这套 AI SOP 的人（架构演进、工具适配、问题排查）
> 不面向：日常用 SOP 干活的开发者——见《AI SOP 使用指南》
> 真源位置：`.ai-sop/`（远程 agent-sop，推荐 gitignored 独立受控克隆，也兼容 Git submodule）

---

# 第一部分：设计层面（为什么这么设计）

## 一、要解决的核心问题

### 问题背景
AI 编码工具百花齐放（Claude Code、Copilot、Cursor、Antigravity、Pi、Codex…），但带来三个痛点：

1. **工具绑定陷阱**：流程知识写死在某个工具的约定里（如 Claude Code 的 `.claude/`），换工具时积累的工作流清零，要重学重配。
2. **质量不可控**：AI 直接改生产代码无门禁，易引入回归；AI 自己审自己有盲区。
3. **跨项目/跨人不可复现**：换机器、换人、换项目时 SOP 无法可靠复现，靠人记忆和手工搬运。

### 本 SOP 的设计目标
- **工具无关**：标准流程不绑死任何工具名，换工具只换薄适配层，流程资产不变。
- **可复现**：fresh clone + 一条命令，全套 SOP 就位，跨机/跨人一致。
- **质量门禁**：生产编辑有归属拦截、独立审查、双人工批准、篡改检测。
- **分层演进**：标准流程作为核心资产持续演进（git 历史干净），项目领域知识随项目漂移互不污染。

每个子系统都对应这些目标的一部分，下面逐个讲"为什么需要它、解决什么问题、为什么这么设计"。

---

## 二、核心设计决策与原因

### 决策1：三层静态架构 + 动态规格平铺分层（为什么分四目录）

**问题**：早期所有 SOP 内容混在 `.claude/`——通用流程（skills）、技术栈规则（stack）、项目业务知识（context）和动态规格（specs）混在一个 git 历史。导致：
- 改通用引擎（值得跨所有语言复用）、改语言技术栈规则和改单项目 context 混在一起，git 历史不清晰
- 换项目时，标准流程被项目领域知识或特定语言硬编码"污染"，难以干净复用
- 动态规格嵌套在 `.ai-workspace/specs/` 下，增加嵌套 Git 管理与隔离复杂度

**为什么这么设计**：按"复用半径与变更频率"将根目录平铺为三层静态资产 + 一层动态规格：
- **L1 通用流程引擎**（`.ai-sop/` 子模块，只读治理层）：100% 领域与语言无关的门禁/流程/事务/投影底座——跨所有项目共享。
- **L2 技术栈规则包**（`.ai-stack/` 独立挂载，可选只读治理层）：按语言/领域沉淀的通用编码规则、测试门禁与风险模式（如 `stack-policy.json`）——跨同栈项目共享。
- **L3 项目领域层**（`.ai-workspace/` 独立 Git 或随主仓）：仅存本项目私有架构地图、验证配置（`project-policy.json` / `verification-commands.json`）与自建 Skill。
- **动态规格层**（`.ai-specs/` 根目录平铺，历史兼容 `.ai-workspace/specs/`）：存放具体业务功能的需求/设计/测试契约、任务状态与 `.artifacts/` 输入/变更清单。

**考虑过的替代**：
- 不分层（全混一个仓）：git 历史脏，核心资产被项目噪音淹没——否决。
- 仅分两层（引擎直接硬编码特定语言栈）：换 Go/Python/Node 工程时无法干净复用——否决。
- 将 specs 嵌套在 `.ai-workspace/specs/`：嵌套独立 Git 易引发父仓忽略规则混淆——演进为根平铺 `.ai-specs/`（保留历史兼容）。

**价值**：通用引擎 100% 领域中立；同技术栈多项目共享 L2 规则；业务规格与静态知识彻底解耦。

### 决策2：单一真源 + 投影（为什么不复制多份）

**问题**：各工具的 skills 发现路径不同（Claude Code 认 `.claude/skills`、Pi/Codex 认 `.agents/skills`、Cursor 认 `.cursor/skills`）。若每工具各维护一份 skills 内容，会漂移——改了一处忘同步另一处，行为不一致。

**为什么这么设计**：三层真源叠加（`L1 .ai-sop/skills -> L2 .ai-stack/skills -> L3 .ai-workspace/skills`）+ installer 生成投影（`.claude/skills`、`.agents/skills` 与 `.claude/agents`）。投影是生成的、gitignored、受 `Verify` / `Doctor` / `Check` 一致性校验约束——手工改投影或更新 L2/L3 Skill 后未重投都会被检出。
Installer 执行时先清空并完整投影通用底座 L1 `.ai-sop/skills/`（杜绝底座升级后残留的僵尸 Skill），再按 `L2 (.ai-stack) -> L3 (.ai-workspace)` 顺序安全叠加（Overlay）到 `.claude/skills` 与 `.agents/skills` 中（L3 可覆盖 L2 同名 Skill）。若 L2/L3 Skill 与 L1 核心门禁 Skill 重名，安装器将立即报错（`AI_SOP_SKILL_CONFLICT`）阻断，杜绝业务技能对核心治理门禁的越权劫持。

**考虑过的替代**：
- 每工具一份独立维护：漂移、维护成本高——否决。
- 软链代替复制投影：Windows 软链需管理员权限、跨平台不稳——否决（用复制 + hash 校验）。
- 不投影，各工具配 path 指向 `.ai-sop/skills`：部分工具不支持自定义 skill 路径（Claude Code 固定认 `.claude/skills`）——需投影兜底。

**价值**：改一处真源，installer 重新生成所有投影，全工具行为一致；fresh clone 后一条命令复现。

### 决策3：`.ai-sop` 中立名 + `.claude` 退化为适配壳（为什么不叫 .claude）

**问题**：原标准流程真源叫 `.claude/`（Claude Code 工具名），名字偏袒 Claude。虽然其它工具通过 `.agents/skills` 不碰 `.claude`，但"真源目录名是某工具名"本身是耦合信号，且语义混乱（`.claude` 既指"标准流程"又指"Claude Code 专属"）。

**为什么这么设计**：真源改名 `.ai-sop`（中立），`.claude` 退化为 **Claude Code 专属适配壳**（和 `.agents`/`.cursor`/`.github` 同级的投影层，只含 settings + skills 投影，不含 scripts 真源）。

**考虑过的替代**：
- 直接改名不留 `.claude`：Claude Code 硬依赖 `.claude/settings.json` + `.claude/skills/`，改名会破坏它的发现机制——必须保留 `.claude` 作壳。
- `.claude` 当真源、`.ai-sop` 不存在：名字偏 Claude，不中立——否决。
- 合并 `.agents` 和 `.ai-sop`：破坏 Agent Skills 规范（`.agents/skills` 是规范定义的发现点，不该塞 scripts/schemas）——否决。

**约束/代价**：Claude Code 仍硬依赖 `.claude/` 这个名（settings/skills 必须在那），这是工具约束改不掉；但 `.claude` 内容退化为纯适配壳，不再是真源。hooks 命令指向 `./.ai-sop/scripts/`，绕过 `.claude` 当执行路径。

### 决策4：Owner/Session 双绑定（为什么功能开发要 Claim 归属）

**问题**：多 AI 工具/多 session 并行开发时，谁在改什么、是否授权、是否冲突——无归属则混乱。且生产代码编辑若无归属，任何 session 都能改，无质量边界。

**为什么这么设计**：
- **Owner 1.1**：功能开发先 Claim 归属（`SUPERPOWERS/工具/ownerId`），绑定一个 session。Validate/Complete 消耗 AST 校验的 command grant（one-use）。
- **生产编辑 guard**：按有效策略 `productionPatterns`（默认支持 `src/**`、`<module>/src/**`、`pkg/**`、`config/**` 等）识别生产路径，要求 session-bound owner；同时以 `GOVERNANCE_LAYER_READONLY` 拦截宿主 `.ai-sop/**` 与 `.ai-stack/**` 写入。
- **双人工批准**：需求(01)+设计(06)必须人工确认 + SHA 锁定，篡改检测。

**为什么用 grant 而非简单 owner 字段**：grant 绑定 AST 校验的 canonical 命令文本（不含变量/管道/重定向），one-use，10 秒过期——防止伪造归属、重放、命令注入。比"owner 字段存在就放行"安全得多。

**考虑过的替代**：
- 无归属，靠人自觉：并行时混乱、生产无边界——否决。
- 简单 owner 标记（存 ACTIVE 即放行）：无法证明当前 session 绑定、易被任意 ACTIVE owner 放行——不安全，否决。
- 全局单 owner：不支持多功能并行——否决。

**价值**：并行开发有归属边界，生产编辑可追溯，审查隔离可证明（设计者与审查者不同 session）。

### 决策5：Guard 手动开关（为什么允许绕过门禁）

**问题**：guard 在某些情况（session 注册链断、迁移期、确认安全的批量编辑）会误拦，导致 AI 工具完全无法干活——门禁变成阻塞而非保护。但全局硬编码绕过又不安全。

**为什么这么设计**：保留人工紧急维护的手动开关 `.ai-sop/.guard-disabled`（创建=关、删除=恢复）、兼容 env 及限定范围的一次性 token；它们是停用防护，不是正常 T1。env 优先（显式设非1 不停用），未设才看开关文件。开关文件 gitignored（本机运行时开关）；启用时明确输出 GUARD_DISABLED / GUARD_DISABLED_FOR_FEATURE，Agent 不得自行以赶工或小改为由使用。

**为什么不用纯 env**：Claude Code 的 hook 是子进程，env 继承不可靠（用户级 env 要重启才生效）。开关文件是文件系统，每个 hook 子进程都能可靠读。

**价值与边界**：人工处理门禁异常时可以临时维护，结束后必须恢复防护；gitignored 本身不保证恢复，也不提供安全隔离。正常 T1 仍须登记任务、按档验证和 Complete，停用提示不能冒充执行档位或完成证明。

### 决策6：能力准入 STRICT/BLOCKED（为什么不让所有工具都跑 T3/T4）

**问题**：不同 AI 工具能力差异大（有无 subagent、会话恢复、独立审查证据）。若都允许跑 T3/T4 自动流程，弱能力工具跑出来的"独立审查"实为自审，完整交付的质量保证失效——但工具不会自己声明能力不足。

**为什么这么设计**：`harness-capability.ps1` 探测每工具的能力并区分关键与辅助：**关键能力** = {subagent, evidence}（全满足→STRICT，任一缺失→BLOCKED）；**辅助能力** = {skillDiscovery, blockingHook, workspace, pauseResume}（记录但不 gating）。未知默认 BLOCKED（不静默降级）。T3/T4 核心是独立审查，需要 subagent 派发独立上下文的审查者且能产出 evidence；pauseResume/blockingHook/skillDiscovery 影响体验与可用性，但不决定能否做独立审查。

**为什么 evidence 是关键能力**：T3/T4 核心是独立审查（design-reviewer 必须独立 subagent 派发，禁止内联自审）。无 subagent 的工具无法独立派发，evidence=false→BLOCKED，支持 T1/T2（另 T4 还需 `runtime-compatibility.json` 的 `supportedTiers` 包含 `T4`）。

**考虑过的替代**：
- 都允许 T3/T4，靠人自觉选工具：人会忘/图省事，独立审查失效——否决。
- 静默降级（弱工具自动跑 T2）：无提醒，质量隐性下降——否决（要明确输出缺口）。
- 全局禁用某工具：太死板，工具升级后不能自动升档——否决。

**价值**："Pi 支持 T1/T2"从文档约束变可查询判定；未知工具默认 BLOCKED 防止静默降级；工具能力升级后校准表即可升 STRICT。

### 决策7：Installer + Lock + Manifest（为什么需要版本锁和投影校验）

**问题**：fresh clone 后，`.ai-sop` 子模块可能 checkout 到任意 commit，投影可能漂移，无法保证"SOP 是预期版本且各工具投影一致"。靠人手动同步不可靠。

**为什么这么设计**：
- **Lock**（`.ai-workspace/ai-sop.lock.json` [Team 独立 `.ai-workspace` 仓优先] 或 `tools/ai-sop/ai-sop.lock.json` [Solo/兼容]）：pin `.ai-sop` 到哪个 commit + manifest/core/bootstrap/certification 的 blob hash。commit 必须是已发布 40 位 SHA（禁 branch/tag/latest）。
- **Manifest**：声明全部单文件投影（根指令、`ai-sop.ps1` 及多端 Hook 配置）的 source/target/hash（targetSha256 = 渲染后 LF hash）。
- **Verify**（只读）：校验 HEAD==lock.commit、lock 中 4 项关键组件 blobSha256、manifest schema、全部单文件投影 hash 及三层目录投影（`.claude/skills` / `.agents/skills` / `.claude/agents`）一致性。报告 `LOCK_HASH_MISMATCH` / `PROJECTION_DRIFT` 等。
- **Install**：checkout lock commit + 生成投影 + hash 校验。

**为什么 hash 用 git blob bytes 而非工作树文本**：工作树文本受 `core.autocrlf` 影响换行，hash 不稳；git blob bytes 是规范化的，跨机一致（DC-004）。`.gitattributes` 强制 LF 保证渲染目标 hash 可复现。

**考虑过的替代**：
- 无 lock，submodule 跟随分支：版本不可控，可能拉到未发布/不稳定 commit——否决。
- 只 lock commit 不校验投影 hash：投影可能漂移，各工具行为不一致——不够，加 manifest hash。
- 手动同步投影：易忘、易错——自动化。

**价值**：fresh clone + Install = 确定版本 + 一致投影，跨机跨人可复现；Verify 主动报告漂移。

### 决策8：Git + SVN 混合共存（为什么不用单一 VCS）

**问题**：部分团队业务代码使用 SVN 作为共享正式版本控制；SOP 则是持续优化的工程治理资产，需要用 Git 跟踪并推送到远程。两者不能合并（SVN 是团队正式业务代码、Git 是治理资产），且 SOP 不应直接混入业务 SVN 仓库。

**为什么这么设计**：
- 根目录：SVN 工作副本（业务代码）+ 独立治理层（历史上可用根 Git 叠加层管理 SOP/gitlink，现代三层布局推荐直接将 `.ai-sop` / `.ai-stack` 作为 gitignored 独立受控克隆，并将锁托管于独立 `.ai-workspace` 仓）。
- `.ai-sop`：独立受控克隆（推荐）或 Git submodule（兼容历史根 Git 叠加层）。
- 根 `.gitignore`：ignore 全部业务代码（叠加层场景）或 ignore `.ai-sop/`、`.ai-stack/` 及多端投影（纯 Git 宿主场景）。
- installer 在非 submodule Git 宿主与 SVN 模式下均采用 lock 锁定的独立克隆还原（不创建 svn:externals，不 vendor 完整 SOP）；已声明 `.ai-sop` submodule 的宿主仍按 DC-016 使用 submodule update。

**为什么 SOP 不进 SVN**：每人 SOP 演进不同，进 SVN 会污染团队仓库；SVN 只版本化 lock + bootstrap（DC-012），安装出的 `.ai-sop` 是 detached 到 lock commit 的独立 Git checkout。

**考虑过的替代**：
- 全迁 SVN：SOP 是个人 Git 资产，迁 SVN 失去 Git 演进能力——否决。
- 全迁 Git（业务代码也 Git）：已有团队以 SVN 为业务代码正式版本控制时，不能擅改——否决。
- SOP vendor 进 SVN：每人不同，污染团队——否决。

**价值**：业务代码（SVN 团队）和 SOP（Git 治理资产）各自用合适 VCS，互不污染；根 Git 只管 SOP，ignore 业务代码；fresh clone 可复现。

### 决策9：测试串行默认 + 弹窗抑制（为什么不一味追求并行快）

**问题**：测试套件含时序敏感的 strong-kill 恢复测试（750ms deadline + 文件锁），并行运行曾出现截止时间、锁与提前退出异常。负载相关性不等于根因，不能直接排除真实缺陷；应保留底层异常、退出输出和失败现场，区分夹具问题、环境约束与引擎缺陷。且 hook 子进程弹窗影响开发体验。

**为什么这么设计**：
- `run-all-tests.ps1` 默认串行（时序测试安全），`-Parallel` 可选（快但可能 flake）。
- 所有测试子进程用 `CreateNoWindow`（不要用 `Start-Process -WindowStyle Hidden`：一旦重定向 stdout，该参数会被忽略，Windows 仍会弹 pwsh 窗口）。
- deadline 用 env 可覆盖（`AI_SOP_WORKFLOW_TRANSACTION_DEADLINE_MS`、`AI_SOP_WORKFLOW_OWNER_DEADLINE_MS`），strong-kill 子进程设宽值。

**考虑过的替代**：
- 默认全并行：同时放大调度与资源干扰，不利于失败定位——未采用。
- 全串行无并行选项：太慢，开发体验差——保留 `-Parallel`。
- 放宽所有 deadline：生产语义变松，掩盖真卡死——只对测试子进程放宽。

**价值**：默认串行减少并发干扰，保留按需并行；任何失败都保留诊断，串行通过不证明并行可靠，也不自动关闭历史发现。开发时不被弹窗打扰。

### 决策10：专家 Skill 自包含；Superpowers 只给控制器调用

**问题**：曾声称专家 Skill「运行时继承」Superpowers 原生模板，或要求模型去读 `task-reviewer-prompt.md` / `implementer-prompt.md` / `code-reviewer.md`。那些文件是 **controller 派发模板**（只看 diff、别爬仓库、再派 general-purpose subagent），与本项目专家 overlay（按协议走查、编译证据、领域 checklist）冲突。模型也不会稳定去读；文档若写成「会先读上游」是假保证。

**为什么这么设计**：
- T3/T4 **控制器**用 Skill 工具显式调用 Superpowers **流程** skill（`brainstorming`、`writing-plans`、`subagent-driven-development`、`requesting-code-review`）。
- 专家执行单元（`implementation-engine` / `implementation-auditor` / `logic-auditor` / `design-reviewer`）**只读本仓库对应 SKILL.md**。需要的通用纪律已内联在 Skill 正文。
- **禁止**专家 subagent 再去嗅探/阅读 Superpowers 插件目录。无 loader、无拼接脚本。插件升级不会自动进入专家审查。

**价值**：一套人设，不打架；T3/T4 编排仍用 Superpowers 流程节点。

### 决策11：04 只对旧系统扩展强制（绿场 T3/T4 不造假材料）

**问题**：`VerifyCompletion` 曾对所有 T3 强制 `04_change_impact.json`。绿场（新玩法/新协议/新存储）没有 8 切面可填，AI 只能写 `N_A` 套话；证据门禁再拒套话，结果是假绿或卡死。宿主已交付功能往往没有 04，一装新 SOP 就全过不了 Complete。

**为什么这么设计**：
- 命中 `TYPE_EXTENSION` / `PUBLIC_ROUTING` 才强制完整 04（兄弟键、8 切面、表征、冷重载）——这是旧分发加类型的真防线。
- 绿场 T3/T4 不交 04 也可 Complete（01/06 + 覆盖矩阵照旧）。
- 风险看不清则 fail-closed 仍要 04：`WORKSPACE_UNRESOLVED`、`VCS_ERROR`、`VCS_UNAVAILABLE`、以及 overlay git + `.svn` 但 SVN 工作副本不可用（`HYBRID_PRODUCTION_VCS_UNSCANNED`）。
- 混合工作区（根上 overlay git 管 SOP、SVN 管 `src/`）：语义触发只扫 SVN，不用 overlay git 证明「没有类型扩展」。全数字 baseline 不当成 git SHA，避免 SVN 修订号被 git 吃掉。已有功能若只记下 overlay git SHA 且该 SHA 已不在 overlay 仓里、或根本没有 baseline，只要 SVN 工作副本可用，就按 SVN 工作副本评估风险，不因 `INVALID_BASELINE` / `BASELINE_MISSING` 中断。Git-only 或 SVN 不可用时仍 fail-closed。
- AssessRisk 按功能收窄：只把规格里能定位到的 Class/源文件（01/06/05/04 的路径、`Class#method`、PascalCase 类型名、带扩展名的源文件）与工作区 diff 求交。小写噪声词（`false`/`stock`）和 camelCase 方法名不进定位表。脏工作副本里别人的 enum 不记到本功能头上。规格没有任何定位且工作区有生产源码 diff 时 fail-closed（`FEATURE_SCOPE_UNRESOLVED`），仍要 04。
- 宿主存量产物兼容（读入时规范化，不改文件）：`05_test_coverage.json` 的 `COVERED`→`VERIFIED`、缺 `status`→`PLANNED`、缺 setup/assertions 的 AUTOMATED 补占位、`assertions.database` 映射到 `serverState`、`NOT_EXISTS` 等操作符别名映射到 schema 枚举；条款 ID 允许 `BR-1.3` 并与扁平写法 `BR-13` 视为同一条款，父级标题在有子条款时不要求单独覆盖。`feature-state.phase` 接受宿主常用的 `COMPLETED` / `IMPLEMENTATION_DONE`，避免 AssessRisk 回写被 schema 拒掉。

**考虑过的替代**：
- 全 T3 强制 04：绿场造假材料——否决。
- 04 全面可选：旧系统加类型回到审查清单说说而已——否决。
- 另做一份「轻量 04」schema：复杂度 + 假 N_A——否决。

**价值**：门禁对准旧切面漏检，而不是逼绿场填空。

### 决策12：当前功能早失败 + 审查/编译要证据文件（假绿收口）

**问题**：覆盖缺口、缺 `00_workflow_state.json`、载体不存在往往拖到 Complete 才爆。T3 `VerifyCompletion` 不读 design-reviewer 产物，有 `build/classes` 就算编译过。AI 可以不审、不重编译，照样绿。

**为什么这么设计**：
- `LintSpecs`（`doctor.ps1 -Feature` 也会调）只扫当前功能目录：缺 00、未覆盖条款、PLAN 占位/MISSING 载体，实现中途就能修。
- T3/T4 Complete 必须有 `07_design_review.md`，状态 `PASS` 或 `PASS_WITH_WARNINGS`，且 `审查对象 sha256` 等于当前 `06_design_contract.md`；`NEEDS_FIX`、无文件或 SHA 漂移失败。
- 旧无 `taskId` 的 T3 编译看 `compile-evidence.json`（command + exitCode=0 + executedAt + workingTreeDigest 匹配当前工作区），不把构建目录存在当证据。
- T2 `test-evidence.json` 可选；一旦提交就必须 exitCode=0。
- `SyncCoverage` 从测试计划 Given/When/Then 与 `载体:` 推断字段，并打印 `MISSING:`，少留 `__TODO__` 假矩阵。

**考虑过的替代**：
- 旧功能一律豁免开关：掩盖规格债，否决。
- 用 `build/classes` 当编译证明：过期产物假绿，否决。

**价值**：假绿口从「口头说审查过/编译过」变成功能目录里的可读文件；过期证据用 digest / 06 SHA 绑死。完整分层、机器 vs 自报、明确不做的下一刀见 [`docs/QUALITY_GATES.md`](QUALITY_GATES.md)。

### 决策13：设计与实现共用同一份 coding-style；SDD 必须报进度

**问题**：若实现/审计加载 `.ai-workspace/context/coding-style.md`（含宿主持久化保存模型、存储字段命名/映射规则等硬约束），而 `design-architect` 漏载该文件、或 `design-reviewer` 只把专项放在协议（A5），违反宿主存储命名或持久化硬约束的设计就能进 06 并锁进 SHA。实现者按契约字面落地，审计仅对契约打勾。另：Superpowers SDD 要求「不要向人汇报进度」，Antigravity 等宿主在子代理 idle 后若父会话只调工具、不吐文本，主窗口会像卡死。

**为什么这么设计**：
- 设计与实现/审计引用**同一路径** `.ai-workspace/context/coding-style.md`，不在 SOP Skill 里硬编码特定项目的存储引擎、框架类名或简写例子（保持项目无关）。
- Controller 派发 `design-architect` / `design-reviewer` / `implementation-engine` / `implementation-auditor` / `logic-auditor` 时必须带【默认工程规范】：用 Read 打开该文件；`06` 不得违反其中硬规则（拆开「代码 vs 过期 context」与「强制规范 vs 本功能 06」两套位阶）。
- `design-reviewer` **A2 存储选型、保存模型与命名规范**按宿主 `coding-style.md` 核对持久化字段命名/映射（宿主有硬规则且违背记 `MAJOR`，无规则记 `N/A`）；**A5 协议规范**负责协议核对表（`BLOCKER`）。
- `implementation-auditor` Phase 2 清单按宿主 `coding-style.md` 原文逐项核对存储契约与命名规则，不跨项目套用条款编号。
- 已批 06 违反宿主 `coding-style.md` 硬规则时，`implementation-engine` 不得按图索骥，`implementation-auditor` 标 `[DESIGN_FLAW: plan-mandated]`。
- adapter **覆盖** SDD 的静默连跑：每个 subagent 返回后先给用户可见进度。

**价值**：宿主工程硬约束在锁 SHA 前拦住；主会话不再用「Thinking」代替进度。

### 决策14：T1–T4 四档全景与唯一生态位（全档位三层质量基石 + T1 先交付后补账）

**问题**：随着 T4（宿主声明式验收硬门禁）引入，以及日常开发形成「0→1 完整建设 + 1→N 存量增量演进」的双节奏，早期定位出现三处摩擦：
1. T1 与 T2/T3/T4 的关系容易被误解为“T1 可以不管文档与资产腐烂”，或把 T2 误解为“降质版 T3”而忽略改前探查与存量验收资产同步；
2. 宿主通过 T4 建起的验收资产（如业务测试台、领域验收套件）在后续 T1/T2/T3 迭代中缺少同步或补账约束而逐渐腐烂；
3. 历史遗留的 `feature-maintainer`（旧 `CLASSIFY` + `FAST_TRACK` 时代的 5 选 1 分类器）既无决策权、又与 T2 主流程和 T3 `design-architect` 重叠，长期闲置。

**为什么这么设计**：明确本 SOP 的**全档位三层质量基石**——**① 规格/文档驱动开发 → ② 测试用例保持基础质量 → ③ T4 验收资产进一步加固质量**。**任何档位最终都必须保持文档、测试用例与宿主已有验收资产同步不腐烂（无“免同步”档位）**；T1 与 T2/T3/T4 的真正区别不是“要不要同步”，而是**“先急交付、后补账（T1）” vs “当次同步闭环（T2/T3/T4）”**：

| 档位 | 核心取向 | 唯一生态位 / 适用场景 | 改前探查 / 设计 | 规格与用例同步 | 宿主验收资产（如测试台/验收套件） |
|---|---|---|---|---|---|
| **T1 极速** | **先急交付、后补账（非免同步）** | 紧急热修、等客户端联调/QA 测 Bug 等抢时效场景 | 无强制 | 允许当次后置；**凡影响规格/用例且未当场同步，必须记 `AddFollowUp`，事后补齐并 `CloseFollowUp`** | 允许当次后置；**凡影响已有验收资产且未当场同步，必须记 `AddFollowUp`，事后补齐并 `CloseFollowUp`** |
| **T2 快速（默认）** | **当次同步 · 轻仪式** | 已有功能的规则调整、小功能扩展、常规缺陷修复 | **轻量改前探查**（只读扫耦合、五大高危信号、存量资产盘点；超纲则主动建议升 T3/T4，不擅自升档） | **当次必须同步**（受影响 `01`/`06`/`05` + 相关单测 + `RecordSync`） | **已有则当次增量同步、无则不强建**（按宿主 context 约定跑轻量检查并在 `RecordSync` 留痕） |
| **T3 完整** | **当次同步 · 重设计** | 无业务验收台/模块号的**纯底座、框架、跨模块基础设施改造**（或未配置 T4 门禁的宿主） | 完整 Superpowers（头脑风暴 + `design-architect` + `design-reviewer` + 两道审批） | **完整门禁**（`01`/`06`/`04`/`05` 覆盖矩阵 + 双审） | **已有则当次增量同步、无则不强建**（纯底座不适用） |
| **T4 完整+宿主门禁** | **当次同步 · 业务 0→1 主力** | 具备业务验收载体的**常规业务功能 0→1 完整交付**或大型重构（在已配置 T4 门禁的宿主中实际取代 T3 成为业务主力） | 同 T3 完整设计审批 | 同 T3 完整门禁 | **0→1 必须建齐并由 `tierGates.T4.requiredBatches` 物理硬门禁验证全绿** |

- **默认与判断机制**：人工未指定时仍默认 **T2**，不自行升降档；但 AI 在动手前应先根据任务性质与轻量探查判断是否更适合 T3（纯底座重设计）或 T4（业务功能 0→1 完整交付），主动给出推荐档位与依据供人工拍板；档位确定后严格按对应流程与机器门禁收口。
- **全档位资产不腐烂原则（No Asset Rot）**：规格文档、测试用例与宿主已有验收资产是三层递进的质量护城河——T2/T3/T4 在当次完成同步闭环；T1 因联调/急修时效要求可暂缓当次同步，但必须通过 `AddFollowUp` 显式记清欠账项（由后续 `Start`/`Resume` 持续提醒）并在事后回补 `CloseFollowUp`（仅纯不影响三类资产的极小改动无需造假待办）。宿主具体的验收资产类型、增量同步方式与轻量校验命令由宿主始终加载的 `.ai-workspace/context/` 声明，不污染通用引擎。
- **下线 `feature-maintainer`**：旧分类器职责已由 T1–T4 档位体系、`bug-debugger`（缺陷分诊）与 `design-architect`（T3/T4 遗留考古）完全吸收；其高价值的【五大高危语义触发器】与存量影响盘点沉淀为 T2 改前轻量探查的标准动作，不再维护易漏调的独立分类 Skill（`workflow-state.ps1` 历史 `CLASSIFY` 状态枚举保留以兼容旧测试）。

**考虑过的替代**：
- 把 `feature-maintainer` 重写成独立 T2 四步闭环 Skill：会与 `AGENTS.md` T2 流程及 `implementation-engine` 重叠，且用户日常不点名调用时规则仍会落空——否决。
- 彻底删除 T3 只留 T1/T2/T4：纯底座/基础设施改造和未配置 T4 门禁的宿主仍需要完整设计+双审但不适用业务验收门禁——否决，保留 T3 聚焦底座。

**价值**：T1 守住极速，T2/T3/T4 守住质量与全资产不腐烂；T4 承接业务 0→1 主力，T3 聚焦底座，T2 凭轻量改前探查兼顾轻快与高质量，Skill 体系更正交。

---

## 三、关键不变量（设计契约的核心约束）

这些是整个架构必须始终成立的约束，违反就是缺陷：

1. **单一真源**：`.ai-sop` 是唯一可编辑标准流程；`.claude/skills`、`.agents/skills` 是投影，手工改被 hash 校验拒绝。
2. **生产编辑需归属**：按有效策略识别的源码/工作区写入必须有 session-bound owner；无归属则拦截，`.ai-sop/**` 与 `.ai-stack/**` 在宿主工作区只读保护。
3. **独立审查隔离**：design-reviewer 必须独立 subagent 派发（不同 session/run ID），禁止内联自审。T3/T4 Complete 必须能在功能目录读到 `07_design_review.md` 且状态为 PASS / PASS_WITH_WARNINGS，审查对象 sha256 与当前 06 一致。
4. **已批准产物不可篡改**：01/06 批准后 SHA 锁定，改动触发 ValidateTestCoverage 拦截。
5. **能力准入不静默降级**：未知能力默认 BLOCKED，明确输出缺口，不偷偷降级跑 T3/T4。
6. **lock 引用已发布 commit**：禁 branch/tag/latest/未发布 SHA，保证可复现。
7. **分发可复现**：fresh clone + Install = lock commit + 一致投影，0 无映射 gitlink。
8. **编译看证据文件**：T3/T4 Complete 认 `compile-evidence.json`（exitCode=0 + 当前工作区 digest；T4 另须满足宿主声明的 `tierGates.T4.requiredBatches`），不把构建目录存在当证明。

---

# 第二部分：架构与维护（怎么用/怎么改）

## 一、架构总览

本 SOP 采用**分层 + 单一真源 + 薄适配**架构，核心目标是换 AI 工具时低成本迁移、SOP 不随工具变。

```
项目根 (宿主业务代码仓库，Git 或 SVN)
│
├── .ai-sop/                   【L1 通用流程引擎】独立受控克隆（gitignored，推荐）或 Git submodule (只读治理层，100% 领域中立)
│   ├── skills/ agents/         通用领域角色 + 审查角色 (真源)
│   ├── scripts/                门禁/流程/事务/策略合并/Check/InitHost (真源)
│   ├── schemas/                流程与策略契约 schema
│   ├── workflows/              标准流程编排
│   ├── docs/                   ARCHITECTURE / QUALITY_GATES 等规范文档
│   ├── distribution/           installer + 投影模板 + project-manifest.json
│   └── config/                 流程状态机与兼容性声明
│
├── .ai-stack/                 【L2 技术栈规则包】(可选独立挂载，只读治理层，SyncStack 更新)
│   ├── stack.json              技术栈元数据
│   ├── stack-policy.json       栈级 productionPatterns / riskPatterns / requiredContextFiles
│   ├── rules/ skills/          栈级编码/架构/验收规则与专家 Skill (投影叠加至 L1 之上)
│   └── scripts/                init-host.ps1 / doctor-stack.ps1 / 测试门禁脚本
│
├── .ai-workspace/             【L3 项目领域层】(Team 模式独立 Git / Solo 模式随主仓)
│   ├── context/                项目领域知识、project-policy.json、verification-commands.json
│   ├── skills/ agents/         项目专属自定义技能/Agent (投影叠加，优先级高于 L2)
│   ├── scripts/                项目级校验与验收脚本
│   └── workflows/ templates/   项目协作约定与资产模板
│
├── .ai-specs/                 【动态规格层】(根目录平铺，历史兼容 .ai-workspace/specs/)
│   ├── features/<Feature>/     功能需求(01)、影响(04)、测试(05)、设计(06)、任务(tasks/)
│   └── .artifacts/             不可变输入(inputs/)与变更(changes/)校验清单
│
├── .claude/ .agents/          【多工具投影目录】(installer 三层叠加生成，gitignored)
├── .codex/ .cursor/ .github/ .pi/ 各 AI 工具 Hook/扩展投影 (gitignored)
├── AGENTS.md CLAUDE.md ...    根指令与 ai-sop.ps1 统一入口 (installer 投影生成)
├── tools/ai-sop/              installer 根入口 + Solo/兼容锁文件（Team 独立 .ai-workspace 仓下锁托管于 .ai-workspace/ai-sop.lock.json 与 .ai-workspace/ai-stack.lock.json）
└── .gitmodules .gitattributes .gitignore
```

## 二、分层判据

| 内容 | 归属 | 判据 |
|---|---|---|
| skills/agents/workflows-标准/schemas/scripts-门禁/distribution/config | `.ai-sop`（L1 通用底座） | 100% 领域中立、跨项目长期演进、git 历史干净 |
| rules/skills-技术栈/stack-policy/init-host/doctor-stack/通用测试执行器 | `.ai-stack`（L2 技术栈包，可选） | 跨同技术栈多项目复用，零宿主私有符号 |
| context/scripts-项目定制/skills-项目专属/project-policy/verification-commands | `.ai-workspace`（L3 项目上下文） | 紧贴当前宿主项目架构、目录与业务验收 |
| features/*/01/05/06/tasks/.artifacts | `.ai-specs`（业务规格与任务状态） | 高频迭代的需求/设计/测试契约与证据（兼容旧 `.ai-workspace/specs/`） |

**核心原则**：`.ai-sop` 是标准流程唯一真源；`.claude/skills`、`.agents/skills` 与 `.claude/agents` 是 installer 按 `L1 -> L2 -> L3` 叠加生成的投影（gitignored，手工改或未同步更新都会被 Verify/Doctor 检出）。

## 三、换工具的适配方式

新增 AI 工具时，按"薄适配"接入（目标 ≤5 文件、≤1 人日）：

1. **skills 发现**：该工具是否认 `.agents/skills/`（pi/Codex/Antigravity）或自定义路径？若自定义，installer 加一条投影规则。
2. **hooks**：该工具的 hook 配置入口（如 `.cursor/hooks.json`、`.github/hooks/ai-sop.json`），命令统一指向 `./.ai-sop/scripts/hook-dispatcher.ps1`。
3. **能力准入**：在 `harness-capability.ps1` 的 known-capability 表加该工具条目，跑探测判定 STRICT/BLOCKED。
4. **真机认证**（阶段6）：接入真机跑黄金任务，填 `harness-certification.json`。

**不改**：标准流程真源（`.ai-sop`）、门禁逻辑、owner/session 流程。

## 四、能力准入（STRICT/BLOCKED）

`harness-capability.ps1` 对每个工具判定能跑 T3/T4 还是支持 T1/T2：
- **关键能力** = {subagent, evidence}（全满足→STRICT，任一缺失→BLOCKED）
- **辅助能力** = {skillDiscovery, blockingHook, workspace, pauseResume}（记录，不 gating）
- 全关键满足 → STRICT（可跑 T3/T4 自动实现+独立审查；T4 另须目标引擎 `runtime-compatibility.json` 在 `supportedTiers` 声明 `T4`）
- 任一关键缺失/未知 → BLOCKED（支持 T1/T2，明确输出缺口，不静默降级）

当前判定（`distribution/harness-capability.json`，由 `harness-capability.ps1 -All` 生成的快照；运行时以脚本探测为准）：
- STRICT：Claude Code/CLI、Copilot/CLI、Antigravity/CLI、Cursor/CLI（均有 subagent+evidence；Copilot/Antigravity 的 pauseResume 待 P3 真机确认，但 pauseResume 是辅助能力不影响 STRICT 判定）
- BLOCKED：Pi/CLI（核心无 subagent→无 evidence，支持 T1/T2）

判定命令：`pwsh -NoProfile -File ./.ai-sop/scripts/harness-capability.ps1 -All`

## 五、关键子系统

### Installer（tools/ai-sop/ + .ai-sop/distribution/）
- `Action=Install`：从 lock 指定 commit checkout `.ai-sop`，生成所有投影（根 md + hooks + .claude/skills + .agents/skills），hash 校验。
- `Action=Verify`：只读校验 lock/commit/manifest/projections 一致性（报告 PROJECTION_DRIFT 等）。
- Lock（优先 `.ai-workspace/ai-sop.lock.json` / `.ai-workspace/ai-stack.lock.json`，兼容 `tools/ai-sop/ai-sop.lock.json` / `tools/ai-sop/ai-stack.lock.json`）：前者 pin L1 受控克隆/子模块 commit 与 manifest/core/bootstrap/certification blob hash（可用 `./ai-sop.ps1 SyncSop` 事务性升级）；后者 pin L2 `.ai-stack` 的 `sourceUrl` 与 commit，供 `Install` 自动还原与 `Verify`/`Doctor` 校验。
- Manifest（`.ai-sop/distribution/project-manifest.json`）：声明全部单文件投影的 source/target/hash；目录级三层投影由 `install-ai-sop-core.ps1` 在 Install/Verify 阶段统一校验。

### Owner/Session（.ai-sop/scripts/workflow-owner.ps1 等）
- 功能归属：Claim/Validate/Complete，SUPERPOWERS + 六端（CLAUDE_CODE/COPILOT/ANTIGRAVITY/CURSOR/CODEX/PI）。
- Owner 1.1 需 session + AST 校验的 command grant；Codex 直接使用 `CODEX_SESSION_ID`，Pi 通过项目扩展自动注册；旧 bootstrap 仅保留兼容用途。
- 双人工批准（requirement + design）+ SHA 锁定 + 篡改检测。

### Guard（.ai-sop/scripts/guard-production-edit.ps1）
- 已接入 Hook 的工作区 FILE_EDIT 需 session-bound owner、关联的 ACTIVE task 及合法 T1/T2/T3/T4；工作区、功能和任务身份必须一致。历史 owner-only 通过 Resume 收编，安全读取与治理专用入口保留各自路由。
- 新任务默认 T2；T1/T3/T4 Start 需要 UserRequest 并随任务事务保存选择依据，续做保留原档位，改档保留 tierHistory。首次修改前按登记结果回显档位来源和义务，子 Agent 继承同一任务。人工原话属于自报留痕。
- 手动停用：`.ai-sop/.guard-disabled`、`AI_SOP_SKIP_OWNER_GUARD` 与一次性 token，仅用于人工明确的紧急维护；输出 GUARD_DISABLED / GUARD_DISABLED_FOR_FEATURE，不再称 T1 逃逸。
- 写前保证限于真实接入且识别到的调用；Codex 通过 .codex/hooks.json、Pi 通过 .pi/extensions/ai-sop.js 接入；支持的客户端必须实际启用或信任适配。Complete 仍按任务档位验证，不增设阻止 Agent 正常结束回复的门禁。

## 六、日常维护操作

### 改标准流程
- 编辑 `.ai-sop/`（真源），子模块 commit + push。
- 跑 `pwsh -NoProfile -File ./.ai-sop/scripts/run-all-tests.ps1` 确认绿。
- 跑 installer verify 确认投影一致；若改了模板，`Action=Install` 重新生成投影。

### 改项目领域知识
- 编辑 `.ai-workspace/context/`（Team 模式为独立 `.ai-workspace` 仓；Solo 模式随宿主仓管理），改动后运行 `./ai-sop.ps1 Check`。

### 加新功能 spec
- `.ai-specs/features/<Feature>/`（00_workflow_state + 01/06 + 05，历史两层仓库兼容 `.ai-workspace/specs/features/<Feature>/`）。
- 经 owner Claim + 双人工批准。

### 测试
- `run-all-tests.ps1`：默认串行（时序敏感测试安全），`-Parallel` 可并行，失败仍需定位，不能预先归为 flake。
- 单套件：`run-all-tests.ps1 -Suite <name>`。
- `workflow-transaction` 在高负载下对锁超时较为敏感——定向复现用于定位，不替代完整范围验收。

## 七、Git/SVN 拓扑

- 宿主业务仓：支持纯 Git 仓、Monorepo 或 SVN 工作副本（由 `vcsDeliveryPolicy` 声明交付策略）。
- `.ai-sop`：推荐作为 gitignored 独立受控 clone（多分支/多 worktree 下业务仓零冲突），也兼容 Git submodule；通过 `.ai-workspace/ai-sop.lock.json`（Team 独立 `.ai-workspace` 仓优先）或 `tools/ai-sop/ai-sop.lock.json` 锁定 commit 与组件哈希。
- `.ai-stack`（可选）：L2 技术栈规则包（由 `InitHost -Stack` / `SyncStack` 管理，通过 `.ai-workspace/ai-stack.lock.json` 或 `tools/ai-sop/ai-stack.lock.json` 锁定源地址与 commit，`Install` 自动还原，宿主侧只读）。
- `.ai-workspace` 与 `.ai-specs`：Team 模式下为独立 Git 仓（宿主 `.gitignore` 忽略）；Solo 模式下统一由宿主仓跟踪（仅忽略 `.runtime/` 等本地状态）。
- `.agents`/`.claude`/`.codex`/`.cursor`/`.github/hooks/ai-sop.json`/`.pi`：由 installer 投影生成，默认 gitignored。
- 分发：fresh clone 经 `./ai-sop.ps1 Install`（及新项目 `./ai-sop.ps1 InitHost`）复现全套 SOP 与三层投影。

## 八、已知项

- `workflow-transaction` 负载下曾有 deadline 失败——既有观察，尚不能仅凭此排除真实缺陷。
- `harness-certification.json` BLOCKED 占位，待真机认证校准。
- SOP 模板改动后需同步更新 `distribution/project-manifest.json` 并推送，再在宿主更新 lock 与投影。

## 九、阶段演进记录

| 阶段 | 内容 |
|---|---|
| 1 | 修拓扑（删意外根 Git、submodule、flaky） |
| 2 | P0 收尾（installer/manifest/lock/SVN Install） |
| 3 | AiSopLayering（标准流程 vs 项目领域分层） |
| 4 | AiSopRename（.claude→.ai-sop 改名 + 薄适配 + 投影生成） |
| 5 | P1 能力准入（harness-capability） |
| 6 | P3 真机认证（待真机环境） |
| P4 | 中立核心抽取（不做，数据驱动） |

## 十、相关文档
- [`docs/QUALITY_GATES.md`](QUALITY_GATES.md)（质量保证分层：机器门禁 vs 自报、证据绑定、明确不做）
- 《AI SOP 使用指南》（使用者）
- `.ai-sop/SUPERPOWERS_MANUAL.md`（Superpowers 流程）
- `docs/HARNESS_ADAPTERS.md`（多端客户端 Hook 接入与平台兼容矩阵）
