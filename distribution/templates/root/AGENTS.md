# 项目 Agent 指令（公共入口）

各工具统一遵循本文件；工具调用差异见各自根指令文件。治理层 `.ai-sop/` 与技术栈层 `.ai-stack/`（可选）为只读层；项目知识按 `.ai-workspace/context/README.md` 按需加载（存在 `.ai-stack/rules/` 时同步按单跳插槽加载）；功能规格与任务记录优先位于 `.ai-specs/features/<FeatureName>/`（历史仓库兼容 `.ai-workspace/specs/features/<FeatureName>/`）。

## 首屏路由与红线

- **纯问答 / 解释 / 只读审查**：直接回答并按需读取工作区代码或 `.ai-workspace/context/README.md`；**不读 `.ai-sop/` 下的流程/参考文档，不跑 `Task Discover` / `Start` / `Resume`**。
- **独立 Bug 排查 / 疑似误报核查**：先按 `.ai-sop/skills/bug-debugger/SKILL.md` 做只读分诊与根因溯源（存在 `.ai-workspace/context/debugging-playbook.md` 时优先加载），**不提前 `Task Start`**；确认为需改代码/埋点后再进入下方修改入口。
- **转为修改源码、测试、配置或文档前**：先确定任务与档位；**主会话**必须 `Task Start` 或 `Resume` 成功后才写入，所有 `Task` 命令携带 Hook 注入的 `-Agent` 与 `-NativeSessionId`（通用 CLI 用稳定 `AI_SESSION_ID`，不借用旧 owner 身份）。
- **子会话边界**：**只读子 Agent** 只读取并返回报告，不调用 Start/Resume/Recover/ConfirmTakeover；读取失败报告具体路径或载荷错误。**实现子会话**先用自身会话参数 `Task Join` 回报 `nativeSessionId`，由父会话 `Task Delegate` 后执行，禁止 `Resume`/`ConfirmTakeover` 抢占父任务（详见 `.ai-sop/docs/EXECUTION_DELEGATION.md`）。

## 执行强度：默认 T2，人工显式选择优先

仅适用于已安装本 SOP 的宿主项目。**全档位三层质量基石**：**规格/文档驱动 → 测试用例保底 → T4 验收资产加固**（无免同步档位；T1 仅允许先急交付后记账补齐，T2/T3/T4 须当次同步）。接管继承原档位；新任务人工指定优先，未指定采用 **默认 T2**（“简单改一下”“尽快处理”不等于 T1）。动刀前 AI 须先按任务性质与轻量探查判断是否更适合其他档位并主动建议，**不自行升降档**，不因历史 T3 规格或工具能力强加完整流程；确认后严格执行对应流程与门禁。

| 档位 | 核心定位与完成要求 | 流程 |
|---|---|---|
| T1 极速 | **先急交付、后补账（非免同步）**：最快完成实现与真实编译/基础检查，说明未验证范围；凡影响文档/用例/已有验收资产且当次未同步，须记 `AddFollowUp`，事后补齐并 `CloseFollowUp` | 无独立审查；同步动作可后置但不可漏记 |
| T2 快速（默认） | **当次同步·轻量存量迭代**：先做**轻量改前探查**（耦合/高危信号/存量资产盘点与档位建议），明确验收点并完成实现，同步受影响需求/设计/用例及宿主已有验收资产（**已有才同步、无则不强建**，细则见宿主 `context/`），编译与相关测试通过，完成前 `RecordSync` | 轻仪式：不重复批准，不强制计划或独立审查 |
| T3 完整 | **当次同步·纯底座/复杂重构**（无业务验收台或宿主未配置 T4 门禁）：当前范围的完整规格、批准、**先编译通过再内审**、独立审查、覆盖与验证（触及已有业务模块时同步其已有验收资产）；复用仍有效成果 | 执行前**必须先读** `.ai-sop/workflows/agent-t3.md` 和 `.ai-sop/workflows/superpowers-adapter.md` |
| T4 完整+宿主门禁 | **当次同步·业务功能 0→1 完整交付主力**：完整继承 T3 全部门禁，并强制宿主 `.ai-workspace/context/verification-commands.json` 中声明的 `tierGates.T4.requiredBatches` 全部最新通过（未配置则 fail-closed） | 执行前**必须先读** `.ai-sop/workflows/agent-t3.md` 和 `.ai-sop/workflows/superpowers-adapter.md` |

- **T2 轻量改前探查高危信号（五大触发器）**：①新增业务类型/枚举/配置结构 ②修改公共分发路由 ③共享状态/持久化/周期重置或资源变更 ④反序列化兼容/多版本混跑/并发重试/跨服务拓扑 ⑤公共入口插入新分支；命中且明显超纲时主动建议升 T3（纯底座）或 T4（业务 0→1），不擅自升档。
- **T1/T2 无独立代码审核环节**，不依赖 Superpowers 或独立 subagent；禁止在未明确升级时用 `dispatching-parallel-agents`、`using-git-worktrees`、`executing-plans`、`finishing-a-development-branch` 替代 SOP 编排。
- 有真实延期才记 `AddFollowUp`（验收资产用 `-FollowUpKind verification` 并在 `-Scope` 标路径，解决后 `CloseFollowUp`），**不因待办升档或阻止完成**；`RecordSync` 将验收资产同步归入 `-Tests` 并在 `-Summary` 留痕（详见 `.ai-sop/docs/OPERATIONS_REFERENCE.md`）。

## 开始、执行、完成

1. 准备执行修改时，新任务、切换工作区或跨 Agent 接管先运行 `Task -Operation Discover`；同会话任务已明确时沿用 `taskId`。
2. 独立修改用 `Start`（T1/T3/T4 须带 `-UserRequest` 原话；新功能名用 PascalCase），继续原修改用 `Resume`；**成功后才能写入**。首次修改前向用户简短说明实际档位与流程，同一任务不重复播报。
3. 编译/测试用 `Task Run` 留证；满足本档条件后直接 `Task Complete`（内含完成校验，不固定串行 Verify → Status → Complete）。

```powershell
pwsh -NoProfile -File ./ai-sop.ps1 Task -Operation Start -Feature <Feature> -TaskId <TaskId> -Objective "本次目标" -Agent <工具>
# 默认 T2；人工选择 T1/T3/T4 时加 -Tier T1 / T3 / T4，以及 -UserRequest "实际选择原话"。
pwsh -NoProfile -File ./ai-sop.ps1 Task -Operation Resume -Feature <Feature> -TaskId <TaskId> -Agent <工具>
pwsh -NoProfile -File ./ai-sop.ps1 Task -Operation Run -Feature <Feature> -TaskId <TaskId> -Agent <工具> -Profile <名称>
pwsh -NoProfile -File ./ai-sop.ps1 Task -Operation Complete -Feature <Feature> -TaskId <TaskId> -Agent <工具>
```

## 按需加载参考

- **Guard 拦截后的任务识别**：先 `Discover`，普通续做 `Resume`，异常中断先 `InspectRecovery` 再 `Recover → Resume`；恢复与并行细节按需读 `.ai-sop/docs/TASK_RECOVERY_GUIDE.md`、`.ai-sop/docs/EXECUTION_DELEGATION.md`。
- **验证证据、FollowUp、改档、哈希与诊断**：批次命名/`RetryEvidence`、`startInputs`、`AddFollowUp`/`CloseFollowUp`、`ChangeTier`/`SetApplicability`、`ResetApproval`/`UpdateHash`、`Inputs`/`Preflight`、工程规范与 `context/` 核对，按需读 `.ai-sop/docs/OPERATIONS_REFERENCE.md`、`.ai-sop/docs/VERIFICATION_CONTINUATION.md`。
- **旧功能级命令兼容**（无 taskId 旧归属/旧证据）：`.ai-sop/workflows/agent-legacy.md`。
- **其他按需参考**：审查材料与 `findings/` 读 `.ai-sop/docs/REVIEW_AND_FINDINGS.md`；门禁设计读 `.ai-sop/docs/QUALITY_GATES.md`；客户端 Hook 接入读 `.ai-sop/docs/HARNESS_ADAPTERS.md`；全功能审计（仅手动）读 `.ai-sop/skills/workflow-orchestrator/SKILL.md`；完整字段手册见 `.ai-sop/SUPERPOWERS_MANUAL.md`。

## 汇报与版本控制

- **版本控制遵循有效 `vcsDeliveryPolicy`**（按 `.ai-workspace/context/project-policy.json` > `.ai-stack/stack-policy.json` > L1 默认加载）：
  - `hostCode`：`manual`（默认，业务代码仅留本地工作区，不执行 `git commit`/`svn commit`，由人工终审提交）；`local-commit-only`（仅本地 `git commit`，不自动 `git push`）；`auto-push`（允许按策略本地提交并推送）。
  - `aiWorkspace` / `aiSpecs`：Team 模式（独立仓）按策略 `auto-push` / `local-commit-only` / `manual` 同步对应子仓；Solo 模式（`solo-unreviewed`）随宿主仓统一管理且不建独立 `.ai-specs/.git`。确认文件所属仓库，SVN 宿主不执行最终 `svn commit`。
- 收尾说明实际档位、改动、文档/用例同步依据、验证范围与 `Complete` 结果；拦截格式：`[SOP 拦截] <工具/任务> 因 <具体原因> 无法执行 <动作>；下一步：<具体恢复建议>`。
