# Superpowers 自动化开发指南

> **任务模式更新**：新修改优先使用 `ai-sop.ps1 Task`。默认 T2，人工指定优先。T1/T2/T3/T4 属于本次修改，不由风险关键词或历史功能产物自动决定。未带 taskId 的旧命令仍保留兼容语义，下面的旧功能级证据说明不覆盖任务模式。
> **三层平铺目录约定**：新项目通过 `ai-sop.ps1 InitHost` 初始化后，功能规格默认位于根目录 `.ai-specs/features/<FeatureName>/`；文中历史示例出现的 `.ai-workspace/specs/features/<FeatureName>/` 由底座自动兼容回退，新旧布局共用同一套命令。

## 日常最短路径

任务强度只随 SOP 安装应用于宿主项目，不自动用于普通未安装项目或引擎开发仓库。讨论、解释和只读审核无需选择档位或 Discover。转为修改源码、测试、配置或项目文档时，新任务、切换功能/工作区或跨 Agent 接管先 Discover，确认目标后 Start 或 Resume；成功后才能修改。同一会话连续执行已确认的任务，无需按文件或回复重复识别/接管。独立新任务人工指定优先、未指定直接 T2；续做继承原档位，“尽快处理”不能被 Agent 当成 T1 授权。

首次修改前，Agent 必须按已登记结果向用户说明档位、来源和本档工作范围，例如“本次按 **T2（默认）** 执行：先做轻量改前探查，修改实现并同步受影响文档、用例及宿主已有验收资产（已有才同步），完成编译与相关测试”。人工选择则说明“人工指定”，接管则说明“沿用原任务”；不额外等待确认。同一任务不重复，接管、新任务或人工改档时再说明。子 Agent 沿用 controller 的任务、档位与工作范围，不自行另选或另建，也不自动继承会话写权限。只读审查不调用 Start/Resume/Recover/ConfirmTakeover；读取失败时报告路径或载荷错误，由 controller 处理。

| 档位 | 核心定位与正常执行路径 |
|---|---|
| T1 | **先急交付、后补账（非免同步）**：Start / Resume → 修改 → Run 编译/基础检查 → **凡影响文档/用例/已有验收资产且当次未同步，Complete 前必须记 `AddFollowUp` 以便事后回补 `CloseFollowUp`** → Complete |
| T2 | **当次同步·轻量存量迭代（默认）**：轻量改前探查（耦合/高危信号/存量资产盘点与档位建议）→ Start / Resume → 修改并同步受影响规格/用例及宿主已有验收资产（已有才同步、无则不强建）→ Run 编译和相关测试 → RecordSync → Complete |
| T3 | **当次同步·纯底座/复杂重构**：Start / Resume → 需求设计、审查、实现及覆盖等完整流程（触及已有业务模块时同步已有验收资产）→ Run 和适用的证据绑定 → Complete |
| T4 | **当次同步·业务功能 0→1 主力**：完整继承 T3 流程与门禁，并在 Complete 额外强制校验宿主 `tierGates.T4.requiredBatches` 全部最新通过（未配置则 fail-closed 拦截） |

Complete 内含本档完成校验，成功才保存 DONE、释放归属。Verify 用于想提前列出缺项时；日常无需固定执行 Verify → Status → Complete。Complete 失败按实际缺项修复，条件未变时不重复尝试。长任务重要节点按需 Checkpoint；准备暂停直接 Suspend 并带 NextAction / Notes，保存进度并释放占用。

## 任务状态、异常恢复和验证命令配置

`ai-sop.ps1 Status` 与 `Task -Operation Status` 使用同一任务摘要；支持 `-Feature`、`-TaskId` 筛选。Discover 显示相同的任务/归属/会话信息而不扫描全部验证输入。摘要中的 `recordedApprovals` 是批准记录展示，`EXECUTION_EVIDENCE_CURRENT` 只说明执行证据适用；`APPLICABILITY_RECORDED` 表示含不适用声明，不是未运行的命令通过，完整 T3/T4 收尾由 Complete 执行最终校验。日常查进度优先 Discover；Status 用于需要核对当前输入时，避免把全树内容扫描用于频繁轮询。

Status/Discover 默认输出简明文本，列出未完成任务及仍有待同步项的历史任务。指定 `-TaskId` 始终显示该任务；`-IncludeHistory` 查看完整历史。自动化请使用 `-Json`：输出单个 JSON 文档，固定包含 `schemaVersion: "1.0"`、`operation`、`workspace`、`tasks[]`、`warnings[]`（空结果仍为数组），契约见 `schemas/task-status.schema.json`。原逐行 JSON 调用需加 `-OutputFormat JsonLines`；不要解析默认文本。Start 遇到已存在的 TaskId 会提示使用 Resume，不会恢复旧任务或忽略新目标；Resume 保留原目标，新目标使用新 TaskId。

DONE/CANCELLED 默认显示 `HISTORICAL_NOT_RECHECKED`，保留已记录的终态、失败记录与待同步项，不用后续代码变化重新判旧任务“需要处理”。这不表示历史证据仍适用于当前代码。需要复核时使用 `Status -TaskId <任务> -RecheckHistory`，或 `Status -IncludeHistory -RecheckHistory`；JSON 的 `verificationScope=CURRENT_INPUTS` 表示本次显式核对，结果不改变任务状态。Discover 始终不扫描输入，不接受 RecheckHistory。

正常切换 Agent 用 Resume。异常中断、本地 owner 丢失、或接收到没有本地 owner 的 ACTIVE 任务时，先 InspectRecovery，再按诊断 `Task -Operation Recover`，恢复为 PAUSED 后 Resume。Recover 不把任务标成完成，不导入其他工作区的权限。若原会话仍标记 ACTIVE/IDLE，先确认旧 Agent 已停止，再显式使用 `-ForceRecovery -Notes "恢复原因"`；本机验证进程还在运行时，即使带该参数也会拒绝恢复。旧 ForceRelease 也会同步暂停任务、清除原会话绑定，使用同一事务。

Start、Resume（含旧 owner 收编、同会话续接及跨会话转移）、会话绑定和 ChangeTier 都会在同功能归属锁内检查其他 ACTIVE 任务。同工作区同功能仍串行；不同工作区允许同功能 T1/T2 互相并行、T3/T4 与 T1/T2 并行，T3/T4 与 T3/T4 并行暂不支持。新记录保存执行来源，外部 ACTIVE 只作同步观察；旧记录缺来源时仍保守拒绝。`TASK_ACTIVE_CONFLICT:<taskId>` 表示本地或来源不明的占用，`TASK_PARALLEL_T3_UNSUPPORTED:<taskId>` 表示已同步可见的 T3/T4 冲突。冲突不阻止 Suspend、Cancel 或 Recover，无需补旧完成门禁。无跨机器实时锁，未同步冲突不能自动探测；操作、限制及误开双 T3 的恢复见 [有限并行](docs/PARALLEL_TASKS.md)。

Task Verify 和 Complete 使用相同的批准文件定位规则：优先 `00_workflow_state.json`，不存在时兼容 `workflow-state.json`。带 TaskId 的 T3/T4 AssessRisk 在任务基线缺失、损坏或无法读取时返回 JSON，包含 `TASK_SCOPE_UNAVAILABLE` 和实际原因；此时 `changeSetDigest` 为 null，不能解释为“无变化”。该诊断不改任务档位、归属或批准记录。

跨会话 Resume 遇到仍为 ACTIVE/IDLE 的旧会话，需要 `-ConfirmTakeover`，记录有意交接。用户已明确要求切换且旧 Agent 已停止时直接使用，不重复询问；普通 Checkpoint 不会借用旧 owner 的会话身份。Task 写操作可从唯一的 CODEX_SESSION_ID / ANTIGRAVITY_SESSION_ID 推断 Agent，否则显式传 `-Agent`。没有原生会话环境变量的 CLI 应为同一次会话设置稳定的 `AI_SESSION_ID`，跨进程调用保持一致；不能用读取 owner 的方式冒充该会话。

宿主可在 `.ai-workspace/context/verification-commands.json` 配置常用命令与 T4 声明式门禁（由项目上下文仓库管理；注意 `tierGates.T4.requiredBatches` 填写的是每个命令的 `batch` 字段值，若未填 `batch` 则默认为 Profile 键名）：

```json
{
  "schemaVersion": "1.0",
  "tierGates": {
    "T4": {
      "requiredBatches": ["live-acceptance"]
    }
  },
  "commands": {
    "build": {
      "kind": "compile",
      "executable": "pwsh",
      "arguments": ["-NoProfile", "-File", "./scripts/build.ps1"]
    },
    "regression": {
      "kind": "test",
      "batch": "regression",
      "executable": "pwsh",
      "arguments": ["-NoProfile", "-File", "./scripts/test.ps1"],
      "timeoutSeconds": 600
    },
    "live_check": {
      "kind": "test",
      "batch": "live-acceptance",
      "executable": "pwsh",
      "arguments": ["-NoProfile", "-File", "./scripts/live-acceptance.ps1"]
    }
  }
}
```

脚本由宿主提供。执行 `Task -Operation Run -Feature Example -TaskId fix-1 -Agent CODEX -Profile build` 即可调用；配置采用参数数组，工作目录固定为宿主根目录。T3/T4 测试配置可加 `caseIds`。若启用 T4，宿主须在 `tierGates.T4.requiredBatches` 声明必过批次名（每个批次建议对应单一 `kind`），未配置或为空时 T4 `Complete` 按 `T4_HOST_GATES_UNCONFIGURED` 拦截。Profile 不与显式 Kind/Executable/Arguments/Batch/CaseIds/JUnitReports/CaseMap 混用，避免实际命令与配置不一致；超时可用 `-TimeoutSeconds` 覆盖，0 表示不限制。

Start、Resume、ChangeTier 成功后从已登记任务回显 `TASK_TIER`、档位来源和交付要求；它供 Agent 在首次修改前向用户说明，不要求用户确认。旧任务缺少选择记录时显示来源未记录，不能补造人工原话。Resume、Suspend、Cancel、Complete 另输出 Feature、taskId、档位、任务状态与归属结果，无需再跑 Status 确认。反馈表示本次操作已完成，不代替未来时刻的状态查询；失败不输出成功摘要，底层 owner 兼容接口不变。

Run 在启动前持久保存 RUNNING，再持续输出并写入任务日志，结束时更新为 PASSED、FAILED 或 TIMED_OUT。异常退出可能留下 RUNNING；Status 根据本机进程身份（PID 与启动时间）区分仍运行和已中断，Recover 将已停止的尝试记为 INTERRUPTED。远端进程无法本地确认，需要先确认原执行已停止。超时会终止本次启动的进程树并记录退出码 124。查看实时日志可使用 PowerShell 的 Get-Content -Wait；停止运行器后，后续 Agent 应检查是否还有遗留子进程。

Run 结束发现输入不稳定时，直接使用已有前后快照列出新增/修改/删除路径（最多 20 条，超出显示总数），并区分输入策略变化、T3 规格变化和输入/规格读取失败。诊断同时保存在该次执行记录的 diagnostic，所选 Profile/报告映射变化沿用原有具体诊断。此反馈不追加输入扫描，不自动重跑或放宽完成条件；命令退出 0 但证据不稳定仍不能完成。

Status/Discover 显示未完成运行的开始时间、已运行秒数、配置的超时、日志字节数及最后更新时间，默认只读取日志元数据。需要最近输出时，可用 `./ai-sop.ps1 Task -Operation Discover -Feature Example -TaskId change-1 -LogTailLines 20`，无需为看日志扫描当前源码；Status 也支持此参数；也支持 `Task -Operation InspectRecovery -LogTailLines 20`。最多请求 200 行，每份日志最多读取末尾 32 KiB，截断时标记 `tailTruncated`。远端运行不读取同名本地日志；旧记录未保存超时则显示 UNKNOWN，不能推断为无限运行。日志不更新不等于卡死；这些即时观察不续期、不终止进程、不构成执行证据。

Run 自动续期当前绑定会话，不重新激活已结束或已转移的会话。运行中的会话检查/续期遇到锁竞争或并发心跳导致事务快照过期，会先重验原会话、epoch 及执行委派，再在最后确认的原租约有效期内退避重试，连续重试最多 30 秒；租约到期、身份变化或其他协调错误会停止子进程，记为 INTERRUPTED 并保留 RUN_CONTROL_INTERRUPTED 诊断，不冒充测试断言失败。执行结果先原子保存到任务目录的 `<runId>.pending.json`，再通过事务入账；只有成功入账才删除待保存文件。事务失败时可用 `Task -Operation RetryEvidence -Feature Example -TaskId fix-1 -Agent CODEX -RunId <id>` 重试保存，不重新执行命令。会话已结束/到期时，待原进程停止后 Recover：匹配的本地终态结果会随恢复事务保存，再 Resume；没有有效终态结果才记 INTERRUPTED。旧任务的终态 owner 不阻塞另一任务的恢复。

同一 kind/batch 的重跑保持命令、Profile 和 CaseIds 范围一致。确需更换时在 Run 提供 `-Reason "调整验证命令/范围的具体原因"`，保留旧尝试及替换关联；不得改用无关成功命令掩盖失败。修复代码后用原命令重跑不需要额外参数。

新 Profile 证据使用 `profile-command-v2`，只绑定所选命令的规范化定义（命令及参数顺序、kind/batch、CaseIds、默认超时和可选报告/映射配置）。JSON 排版、键顺序或其他 Profile 的有效改动不使它过期。`caseMap`、`junitReports` 按工作区内的物理路径规范化，Windows 下等价的大小写、分隔符写法不使新证据过期；不改写 executable 或命令参数。Status/Verify 及 Run 结束时都会核对当前定义；所选命令删除、损坏或语义改变会指出具体批次。按新定义重跑同批次时带 Reason，不重填旧摘要。已有 `profile-command-v1` 继续按原命令定义摘要核对，更早无版本记录仍按原整文件摘要核对，不重解释或迁移旧证据；格式升级后的首次重跑也可能需要 Reason。Preflight 会提示目标引擎是否支持新摘要。

可选 JUnit 映射另保存 `junit-map-v1` 与工作区内的来源路径，映射内容变更、删除或越界会使相关证据失效；单纯 JSON 排版、对象键序和 Case 排列变化不影响新绑定。Run 期间变更所用定义会保存失败结果，即使命令退出码为 0。旧映射记录若没有来源路径，会提示 `JUNIT_MAP_SOURCE_UNBOUND`，继续当前任务时重跑相关批次以建立绑定；不猜测文件来源、不改写历史 DONE。Profile 与报告映射继续可选，不给普通 T1/T2 新增必填配置。

T1/T2 的 Run 不读取历史需求设计和覆盖矩阵，历史损坏的覆盖 JSON 不会阻断轻量编译/测试。完整 T3 测试仍绑定规格摘要。未结束的运行会阻止 Complete、Suspend 和接管；失败/中断的必需测试批次需要同批次成功复跑，不能用旧成功记录覆盖。

## Guard 拦截与事务不确定状态

`OWNER_REQUIRED` 表示缺少有效执行归属。先 Discover 识别当前功能和任务：独立修改 Start，继续原任务 Resume；异常中断先 Status / InspectRecovery，再 Recover → Resume。不要创建临时 ownerId 直接 Claim。接管不依赖固定提示词；需要强制恢复时，先确认原 Agent 已停止，并检查验证进程状态。

`WORKFLOW_TRANSACTION_INDETERMINATE` 表示事务恢复不能确定目标状态，不等于普通的遗留归属锁。保留报错中的 journal 路径与目标文件，在宿主根目录执行只读诊断：

```powershell
pwsh -NoProfile -File ./ai-sop.ps1 Preflight -Feature <FeatureName>
```

Preflight 列出本地未决事务等问题，不修复、不抢锁，也不表示门禁通过。只读检查 journal 的 phase、目标路径与前后快照及相关错误；路径未知时用预检定位，不猜测注册表目录或批量清理。排除已确认的 IO/环境原因后重试原操作，由事务协调器在锁内校验并回滚/重放。若目标既不匹配前像也不匹配后像、记录损坏或来源不明，停止写入并报告实际差异，需要针对该事务诊断修复；目前没有通用的强制修复命令。

**禁止删除 journal、改写快照或 ForceRelease 来消除报错**；日志清理由协调器成功恢复并校验目标后完成。Task Recover 处理任务中断与归属，不是跳过事务一致性检查的入口。这样的暂停只针对真实的状态一致性故障，不给普通 T1/T2 增加新门禁。

## T3 的任务基线和必测范围

新任务记录 `baseline`：VCS 类型和启动时版本用于追溯，功能 owner/feature-state 的长期基线不因此改变。`startInputs` 与任务创建一起通过事务保存，绑定 taskId、feature、创建时间和创建事务，引用原始内容清单。Resume、Run、Recover 均不重新采集这个起点。必须先 Start 再修改代码；启动前已有改动不自动归属于新任务。

T3 Start 总是完整采集。T1/T2 默认只尝试预算为 500ms、读取量最多 8MiB 的内容采集，完整结束才保存清单；超出预算或读取失败则记 UNAVAILABLE，不保存部分清单，不阻塞普通编译/测试或强制升档。这是扫描预算，不是整个 Start 或底层文件系统 IO 的硬超时。若预期申请“不适用”或之后升级 T3，可在修改前显式使用 `Task -Operation Start ... -CaptureBaseline`，完整采集而不改变任务强度。T1/T2 仍无需下面的 T3 范围登记。

Start 成功后立即输出 `TASK_START_INPUTS`：CAPTURED 表示起点已保存，后续操作仍需满足各自规则；UNAVAILABLE 同时给出原因和限制，普通本档验证仍可继续。反馈读取已有任务记录，不额外扫描输入、不询问确认或自动扩大预算，也不允许修改后重建起点。

在宿主根目录运行：

```powershell
& ./ai-sop.ps1 Task -Operation Changes -Feature Example -TaskId change-1
pwsh -NoProfile -File ./ai-sop.ps1 Inputs
& ./ai-sop.ps1 Task -Operation SetCaseScope -Feature Example -TaskId change-1 -Agent CODEX `
  -CaseIds @('TC-CURRENT', 'TC-REGRESSION') -Reason '本次调整的行为及共享路径回归'
```

`Changes` 为只读 JSON，返回任务基线到当前输入的新增、修改、删除文件及前后哈希、`changeSetDigest`。未改变的启动前脏文件不属于本任务差异；暂存/提交不会改变该摘要。编译和测试仍绑定保守的完整输入，不能因文件不在任务差异中而忽略共享依赖变化。

T3 确需 04 影响分析时，在 `.ai-workspace/specs/features/<Feature>/04_change_impact.json` 填入当前 `taskId`、`baseline`（任务的 revision）、`baselineInputDigest`、`changedFiles`（完整差异路径）及 `changeSetDigest`，并实际更新行为分析。ReviewImpact 校验绑定并保存 `.ai-workspace/specs/.artifacts/changes/<sha256>.json`；后续 Verify 再检查文件、输入和差异清单。该清单与 inputs 清单一起在 specs 仓库同步。不要用旧功能基线计算出的 diff 哈希填入任务模式。语义扫描按任务差异文件筛选；同一文件在启动前已有改动时仍保守纳入 VCS diff，无法读取差异时要求影响分析，不静默跳过。

新任务 Start 同时记录 `startImpact`：04 不存在、已保存摘要或读取失败。T3 校验允许忽略启动前已有且未修改的历史 04（包括没有 taskId 的旧文件）；本任务新增、修改的 04 必须关联当前 taskId，已记录或审核的 04 删除后也不能静默跳过。Resume、升档不重建这个起点。旧任务缺少 startImpact 时保留兼容并明确提示来源未核实，不声称已证明文件未变；已有 impactReview 的归属仍必须匹配。

新建的 startImpact 和 ReviewImpact 使用标记 `hashAlgorithm=sha256-text-lf-v1`，仅把 04 文本中的 CRLF 转为 LF 后计算摘要；Git 换行转换不会让新记录失效，文字、空白或字段改动仍使摘要变化。没有算法标记的旧记录继续按原始字节校验，不自动迁移；旧审核可在核实内容后重新 ReviewImpact，旧启动快照则保持不变。源码输入、inputs/changes 内容寻址清单和 Profile 摘要的规则不受此变更影响。

SetCaseScope 记录本任务必测用例和原因，保留变更历史。ID 必须存在于覆盖矩阵，且包含当前 04 声明的 requiredRegressionCases；需求、设计或测试定义修改后需重新核对登记。T3 验证这些用例的载体、断言及执行结果，不把功能内其他尚未开发用例强制加入本次执行；功能规格批准、哈希及整体覆盖定义仍检查。不能通过缩小范围掩盖已发生的失败批次。

ValidateTestCoverage 输出 `COVERAGE_SCOPE`，区分功能范围、本任务范围和未选择范围。T1/T2 未登记用例范围时可以完成本档验证，但覆盖命令只输出 `VALID_CONTRACT_ONLY` 和未检查载体/断言的提示；T3 空范围仍失败。用例在矩阵中存在但不在本任务 SetCaseScope 中时，诊断会明确指出范围遗漏。

显式 ChangeTier 升到 T3 时自动复用本任务的 startInputs，保留 T1/T2 阶段已有改动；没有可信起点则拒绝升级并保留原档位。`SetBaseline -BaselineInputsRef <sha256> -Reason ...` 也只接受本任务创建时登记的同一引用，不能凭理由导入任意 manifest，更不能采用修改后 Run 的清单。已设定的基线不可重置。

旧版直接在 T3 Start 创建的 baseline（source=START）继续可用；历史 DONE 不迁移。旧版手工 ADOPTED 基线、缺起点的旧任务不能被当成机器已验证的修改前状态。缺文件时从原工作区恢复原 task.json 和引用清单；从未采集过起点则不能事后补造，已有 T1/T2 可照常执行本档验证收尾。此类历史 T3 应核实完整改动范围后用原引擎收尾，再切换新引擎。接收含 startInputs 的新记录时，各 Agent 引擎需同步升级。

## 可选 JUnit XML 映射

宿主维护映射文件，例如 `.ai-workspace/context/junit-case-map.json`：

```json
{
  "schemaVersion": "1.0",
  "cases": [{ "id": "TC-CURRENT", "className": "example.CheckTest", "name": "currentBehavior" }]
}
```

```powershell
& ./ai-sop.ps1 Task -Operation Run -Feature Example -TaskId change-1 -Agent CODEX `
  -Kind test -Batch regression -Executable pwsh -Arguments @('-NoProfile', '-File', './scripts/test.ps1') `
  -JUnitReports @('build/test-results/TEST-example.CheckTest.xml') `
  -CaseMap '.ai-workspace/context/junit-case-map.json'
```

Profile 可使用 `junitReports` 和 `caseMap` 同名字段。配置二者后不另传 CaseIds，成功用例从本次报告的精确 classname/name 映射生成。报告路径是宿主内的明确文件，不支持 glob；命令须生成或更新报告，旧文件、缺失、跳过、映射未命中、失败/错误均不能充当通过，进程退出 0 也不例外。重复同名测试必须全部通过。输出目录应按实际构建配置排除，不能为通过检查而排除源码。映射和报告路径绑定批次定义，调整需 Reason；原始 XML 可保留本地，持久执行记录保存报告摘要及通过的 CaseIds。此功能核对正常工具输出，不证明本地进程无法伪造 XML；T1/T2 不强制启用。

报告提供的 `tests`、`failures`、`errors`、`skipped` 汇总须为非负整数，成功报告的汇总须与 testcase 明细一致。嵌套 suite 按其后代用例核对，报告总数不重复累加父子汇总；映射外的跳过用例不影响已映射用例通过。

## 损坏执行结果的恢复

先用 `Task -Operation InspectRecovery -Feature Example -TaskId change-1` 只读检查 task、owner、session 和待入账结果。任务/权限记录损坏时需可信备份或事务恢复，不能删除后猜测重建。待入账结果损坏或身份不匹配时，默认 Recover 明确报错；确认原执行停止且结果不可信后，可用 `Recover -QuarantineInvalidEvidence -Reason "损坏原因和重跑安排"`，会话仍活跃时还需 ForceRecovery。

Status、Discover、InspectRecovery 和 Preflight 共用恢复建议，JSON 提供 `suggestedActionCode` 与 `guidanceSteps`。存在 pending 文件不代表可以 RetryEvidence：仍在运行时先等待，远端/不明状态先确认原执行停止；停止后，只有校验通过的终态记录才建议保存，RUNNING 记录需要恢复中断，损坏记录需先诊断。未完成 T3 还会单独检查原始基线及输入策略；缺失或不兼容时，恢复可信的原始记录/策略，或按旧任务兼容处理。Resume 只处理接管身份，不能修复或重拍原始基线。这些建议不会自动执行操作，也不会增加新任务的必经步骤。

隔离先原样备份到 `.ai-workspace/.runtime/quarantine/`，再通过恢复事务把尝试记为 INTERRUPTED、任务记为 PAUSED，并在 lastRecovery 保留路径和哈希。成功提交且原文件未变化后才清除原待入账文件；事务失败保留原文件。备份留在源机器，接管端能看到审计引用但不要求同步备份，也不会把坏结果当成功。Resume 后重跑相关批次。

## 独立修改、续做与暂停

验证批次应按目标固定命名，RED/GREEN 与多轮修复复用同一批次；旧失败不会被另一个新建成功批次覆盖。参数数组误传、覆盖未登记以及旧任务收尾的处理见 [验证续做与收尾](docs/VERIFICATION_CONTINUATION.md)。

1. 进入新任务、切换功能/工作区或跨 Agent 接管时，用 `pwsh -NoProfile -File ./ai-sop.ps1 Task -Operation Discover` 查看候选；同一会话持续执行已确认的任务无需重复；讨论不认领。
2. 独立修改使用 `Task -Operation Start -Feature Example -TaskId fix-1 -Tier T2 -Objective "修复既有行为" -Agent CODEX`。
3. 继续原任务使用 `Task -Operation Resume -Feature Example -TaskId fix-1 -Agent CODEX`，异常中断先按 InspectRecovery 的建议处理；任务身份和档位不变。旧 ACTIVE owner 可省略 TaskId 显式收编，不重置批准。
4. 使用 Run 执行真实构建与测试，自动保存成功/失败和输入指纹。参数数组推荐在 PowerShell 中调用：

```powershell
& ./ai-sop.ps1 Task -Operation Run -Feature Example -TaskId fix-1 -Agent CODEX `
  -Kind compile -Executable pwsh -Arguments @('-NoProfile', '-File', './scripts/build.ps1')
& ./ai-sop.ps1 Task -Operation Run -Feature Example -TaskId fix-1 -Agent CODEX `
  -Kind test -Batch regression -Executable pwsh -Arguments @('-NoProfile', '-File', './scripts/test.ps1')
```

命令和脚本路径由宿主工程提供，以上仅展示参数形式。原生可执行程序直接调用；Windows 批处理可经显式 `pwsh -Command` 调用，参数作为数组传递，不拼接不可信 shell 文本。T3/T4 测试带 `-CaseIds @('TC-ONE','TC-TWO')`，根据真实运行结果映射；也可选用下方 JUnit XML 映射；其他框架仍由控制器依据真实输出声明 CaseIds。

可执行文件的相对路径按宿主工作区解析，与调用端当前目录无关。`.ps1` 使用 `pwsh -File`；`.bat/.cmd` 使用显式宿主调用，直接传给 Executable 会得到明确诊断。SVN CLI 缺失仅跳过 Run 的版本号注记并提示；真正依赖 SVN 的基线/版本操作仍需要相应工具。

5. 长任务在重要阶段或准备交接时，用 `Task -Operation Checkpoint ... -NextAction "下一步" -Notes "已完成与未解决项"` 保存恢复线索；短 T1/T2 不为每次编辑写检查点。环境阻塞或离开时，直接 `Suspend -NextAction ... -Notes ...` 保存暂停并释放占用，无需紧邻再写 Checkpoint。取消用 Cancel，均不宣称完成。
6. 证据与本档产物就绪后直接 `Task -Operation Complete ...`，内含完成校验；需要提前列出缺失/失败批次、变化文件、T3/T4 规格问题与 T4 必过批次状态时，可选 `Verify`。T3/T4 要求的影响分析必须经检查，再用 ReviewImpact 显式记录当前分析与代码绑定，禁止盲目刷新哈希。

T1 当次只需真实编译/基础检查（但非免同步，凡影响文档/用例/已有验收资产且未当场同步须记 `AddFollowUp` 事后补齐）；T2 还需相关测试和 RecordSync 记录受影响规格、用例及宿主已有验收资产（已有才同步、归入 `-Tests` 并在 `-Summary` 留痕）的同步结果，均不背负原功能历史 T3/T4 收尾。涉及原契约语义变化要明确告知用户，不能把原批准当成新语义已批准。暂停任务与独立新任务可以顺序存在；同一工作区同功能不同时推进两个独立主任务，跨工作区遵循有限并行范围。

不同功能并行采用独立工作区；同功能有限并行也各自保有代码、规格副本和不同 TaskId，最终组合重新验收。共享外部环境遵循宿主约定，不新增测试数据隔离服务。跨工作区接管同一任务先 Suspend、同步任务/规格与代码，接收端 Resume 取得本地会话。Discover/Doctor 若提示 SPECS_IGNORED，应检查提示中实际管理规格的 Git 仓库。若 `.ai-workspace` 和 `.ai-workspace/specs` 是两个独立仓库，应分别同步项目上下文和功能规格/任务记录，父仓库忽略 `specs/` 属正常隔离；工具不会擅自提交存量文档。

任务内容指纹排除暂存状态、日志及常见构建输出，但保守包含公共输入。它不是完整的环境快照；服务、工具链或外部依赖变化时仍应按实际风险重新验证。详细约束见 `workflows/shared-artifacts.md`。

当前算法为 `inputs-v2`：修复源码中同名 build/bin 等目录被漏扫，排除 worktree 的 .git 文件、滚动日志和根目录 .ai-sop-staging。常规输出目录仅在工作区根或可识别的 Maven/Gradle 模块根排除；有 web.xml 的 WEB-INF/classes 作为标准 Java Web 编译输出排除，web.xml 本身仍是输入。升级会使旧 inputs-v1 执行证据过期，下一次相关验证重新采集；不重写旧成功记录的哈希，不撤销历史 DONE 任务。

宿主可以在 `.ai-workspace/context/verification-inputs.json` 调整输入范围：

```json
{
  "schemaVersion": "1.0",
  "include": ["build/handwritten", ".ai-workspace/context/runtime-contract.json"],
  "exclude": [
    { "path": "generated-output", "reason": "构建生成目录，不包含手写源码或构建配置" }
  ],
  "nonExecutable": [
    { "path": "docs/operator-guide", "reason": "仅供人工阅读，不被构建、测试或运行时代码消费" }
  ]
}
```

`include` 是补充纳入被默认规则排除的真实输入，不是限制扫描范围的白名单；未列出的公共代码仍检查。`exclude` 排除明确的生成文件或目录，必须说明原因。均为宿主根目录下的字面路径，匹配自身及子目录，不支持 glob、绝对路径或 `..`。更具体的路径规则优先；显式 include 可以覆盖同路径的默认排除，不能覆盖更深层的输出或日志排除；同路径同时写 include/exclude 则报配置冲突。Windows 下冲突判断不区分大小写。include 目标必须预先存在，适用于真实源码或测试夹具，不用于构建后才生成的目标文件；不能纳入 VCS、引擎、规格和运行时目录。修改配置前应核对共享依赖，不应为了通过门禁而排除源码。机器检查配置格式及路径边界，不证明排除理由的语义；不自动采用 Git/SVN ignore 作为验证依据。

例如 include `module` 仍排除可识别模块下的 `module/build`、`module/target`；显式 exclude `module/build` 也优先于父目录 include。需要其中的手写夹具时，include `module/build/fixtures` 可重新纳入该子目录，兄弟输出仍排除。`app.log.2026-10-15.gz` 等日期滚动日志默认排除；确为测试输入时可 include 其精确路径。`app.log.config` 之类的普通文件不按滚动日志排除。

配置结构仍为 schemaVersion 1.0，新匹配语义使用绑定配置摘要的 `inputs-v4`，旧 v3 清单可读取但不能复用为当前成功证据；新增/更改/移除配置也会使执行证据过期。无配置继续 v2，仅实际受日志排除修正影响的输入摘要变化。使用 v3 基线的活动 T3 应在原引擎完成后升级，避免中途改变差异口径；升级后不重填旧基线或成功哈希。历史 DONE 不迁移，接收 v4 清单的 Agent 引擎需同步升级。

新 Run 将完整清单按内容哈希去重保存到 `.ai-workspace/specs/.artifacts/inputs/<sha256>.json`，task.json 仅保存 `inputsRef` 和输入摘要。这部分须随规格 Git 一起提交、同步；只复制功能目录不足以交接新记录。缺失、损坏或摘要不匹配会明确诊断，不能冒充成功。旧内嵌清单仍可读取，无需迁移历史任务；接收新记录的引擎需要升级到支持 inputsRef 的版本。日志默认写入 `.ai-workspace/.runtime/verification/<Feature>/<taskId>/<runId>.log`，该本地目录自动放置忽略规则，不随规格同步；日志缺失不等于执行失败，结果依据持久证据判断。旧日志路径仍可读取。

单次 Status 和 Verify 的任务校验共用一次输入快照和规格摘要；下一次调用重新扫描。Run 前后始终分别扫描，不能缓存掉运行期间的输入变化。Status/Discover/Doctor 会提示宿主入口、AGENTS 投影或引擎锁版本不一致；这是部署提醒，不增加 T1/T2 完成门禁。缺少引擎时 Task/Status 明确提示初始化。旧功能会显示 LEGACY、档位、阶段及本地归属；T3 的损坏规格 JSON 会标出文件和错误，T1/T2 不因历史损坏规格而被迫补跑完整流程。

### 按需解释输入范围

```powershell
& ./ai-sop.ps1 Inputs -InputPath @('src/example.txt', 'module/build/output.bin')
& ./ai-sop.ps1 Inputs -InputPath 'module/build/output.bin' `
  -CandidatePolicy '.ai-workspace/context/verification-inputs.candidate.json' -Json
& ./ai-sop.ps1 Inputs -ExplainOnly -InputPath 'module/build/output.bin'
```

`Inputs` 复用真实扫描规则，显示路径是否纳入、获胜规则、命中的 include/exclude、默认排除原因，以及扫描条目数、哈希文件数、实际读取的输入内容字节数、耗时和最大的 10 个输入文件。被剪枝目录的子文件按祖先规则解释，不为诊断额外读取其内容；统计不含目录元数据及配置读取开销，耗时仅代表这次诊断。

只想知道某个路径为何纳入/排除时，加 `-ExplainOnly -InputPath ...`，只检查指定路径及父目录的元数据并复用相同选择规则，不遍历无关目录、不哈希文件内容。此模式返回 `mode=RULES_ONLY`，无输入摘要和完整文件清单，不能用于证明验证通过；`CandidatePolicy` 在此模式也只比较指定路径的规则。默认完整扫描返回 `mode=FULL`。两种模式均在扫描前验证候选配置，配置缺失或无效时立即报告。

`CandidatePolicy` 是宿主根下的候选 JSON 字面路径，结构与正式配置相同；建议放在上述 context 目录。预览报告列出新增/移除输入及策略摘要是否变化，不安装配置、不保存证据。命令完整扫描一次，候选比较再扫描一次，只在排查时使用，不自动加入 Start。比较期间继续改文件可能影响结果；报告会指出共同输入的内容变化，正式采用前应在文件稳定时复核。即使文件集合不变，配置摘要变化也可能使旧证据过期。

### 按需检查交接和升级

```powershell
& ./ai-sop.ps1 Preflight -Feature Example -TaskId change-1
& ./ai-sop.ps1 Preflight -TargetEnginePath '../agent-sop-next' -Json
```

`Preflight` 列出任务目标、检查点、非阻塞待办、需同步的 task.json、功能规格、inputs/changes 引用清单和项目验证配置；按实际所属 Git 仓库显示 TRACKED/UNTRACKED/IGNORED 及本地改动，适用于 `.ai-workspace` 与 `specs` 分别独立 Git 的布局。项目 context 和功能目录整体也列为同步范围，以覆盖自定义引用与附件。有清单引用时，syncRoots 同时列出 `.ai-workspace/specs/.artifacts/`；可同步整个目录，也可按 artifacts 中逐条列出的引用文件同步，不能只复制功能目录。TRACKED 不代表已推送或目标机器已收到；代码、共享依赖和规格需对应同一实际版本。

预检读取清单并校验哈希，同时检查本机归属/会话、未完成运行、损坏 pending 结果和未决事务。它不读取业务源码内容、不编译、不抢锁、不续期、不执行事务恢复，也不修改完成状态。运行中的命令或 pending 结果应先在原工作区处理；本机注册表、事务日志及 `.runtime` 不作为可移植归属复制，接收方仍通过 Resume/Recover 获取本机执行权。

没有 taskId 的旧功能也会列出根目录规格、嵌套仓库和同步范围，JSON 中放在 `legacyFeatures`，标记 `LEGACY_UNVERIFIED`。批准字段只展示原记录，不能据此宣称哈希或完成门禁有效；不会创建任务或采纳旧归属。明确指定不存在的 TaskId 仍报告选择为空。活动任务还会检查所选 Profile/JUnit 映射是否改变，并列出对应来源文件；目标引擎未声明支持这些绑定时提示兼容缺口。

Preflight 将清单文件损坏与任务引用不匹配分开：文件有效但某条 inputDigest 或差异基线绑定不符时，诊断归属具体任务/记录，不把共享文件标为损坏。历史任务的本地归属显示 NOT_APPLICABLE，损坏任务显示 NOT_CHECKED。InspectRecovery 和 Preflight 都核对任务、Owner、工作区及会话绑定；OTHER_TASK 代表本地 Owner 属于其他任务，不读取它的会话作为当前任务的有效身份。

省略 `TargetEnginePath` 只检查运行此命令的引擎；提供候选引擎目录时，读取其 `config/runtime-compatibility.json` 和任务 Schema，不执行候选脚本。目标缺少兼容性声明显示 UNKNOWN，不能推断安全；声明及 Schema 通过也不是完整发布认证。活动 T3 的基线算法或配置口径不兼容时，会提示在原引擎收尾。T1/T2 起点不兼容时，提示后续升级/豁免的限制，正常档位验证仍可执行；历史 DONE/CANCELLED 不重新按当前输入判断完成与否。

旧安装没有 Preflight 入口时，可直接运行候选引擎的 `scripts/preflight.ps1 -WorkspacePath <宿主根目录>`，先检查再决定升级。没有指定 Feature/TaskId 时检查未结束或有待同步项的任务；`-IncludeHistory` 纳入全部历史。`-Json` 输出 schemaVersion 1.0 的单个报告。发现问题时返回 NEEDS_ATTENTION，但报告成功生成仍退出 0；参数、路径或执行错误才失败。结果是非原子的即时观察，不代表目标代码相同或远端同步成功，也不是新门禁，不要求每个 T1/T2 任务先执行。


本指南说明多个 harness（Claude Code / GitHub Copilot / Antigravity / Cursor / Codex / Pi）如何使用 AI SOP 开发宿主项目。**T3/T4 由 Superpowers 过程引擎编排；T2/T1 用 AGENTS.md 与按需专家 Skills，不调用 Superpowers**。T3/T4 派发角色须绑定项目专家 Skill；详见 `.ai-sop/workflows/superpowers-adapter.md`。各 harness 共享 `.ai-workspace/context/` 与规范化功能产物。各工具的能力差异（能跑 T3/T4 还是支持 T1/T2）见 `.ai-sop/scripts/harness-capability.ps1` 的 STRICT/BLOCKED 判定。

## 指令分层与规则索引

宿主 `AGENTS.md` 是默认加载的公共入口，T3/T4 与旧流程细节按触发场景读取。下表记录拆分前各类规则的现行位置，供维护和排查使用，不是新增的任务步骤。T3/T4 的“必须读取”需要 Agent 实际打开文件，仅看见路径不代表已读取。默认入口缩短不改变各档完成条件或机器门禁。

| 原规则主题 | 现行位置 |
|---|---|
| 任务入口、T 档、证据、起点、待同步提醒 | [入口模板](distribution/templates/root/AGENTS.md)「执行强度」「开始、执行、完成」；命令细节见本手册开头的 Task 使用说明 |
| 暂停、跨 Agent 接管、损坏恢复、有限并行 | 入口模板「暂停、接管与异常」；[并行范围与双 T3/T4 恢复](docs/PARALLEL_TASKS.md)；本手册的 Preflight 与事务恢复说明 |
| T3/T4 工作流、影响与覆盖、独立审查、人工确认及例外 | [T3/T4 执行参考](workflows/agent-t3.md)，编排顺序见 [适配器](workflows/superpowers-adapter.md) |
| 全新功能与旧系统扩展、全功能审计、AUDIT-EXEMPT | T3/T4 执行参考中的对应章节；全功能审计仍为人工按需触发 |
| 共享项目知识、规范优先级、已批准文档修改 | 入口模板「项目知识与文档一致性」与本手册「项目上下文与能力诊断」 |
| 规范产物、ID 缩写、专家职责与派发约束 | T3/T4 执行参考「规范功能产物」「领域专家 Skills」；[共享产物契约](workflows/shared-artifacts.md) |
| 完成定义、验证范围与机检/自报边界 | 入口模板的档位表；T3/T4 执行参考「完成验收」；[质量门禁](docs/QUALITY_GATES.md) |
| Claim / Transfer / ForceRelease、feature-state、旧诊断与 FAST_TRACK | [旧流程兼容与诊断](workflows/agent-legacy.md)；不用于创建新任务 |
| SVN 与本地 Git、VCS 增删移动、运行时隔离 | 入口模板「项目知识与文档一致性」；适配器「宿主版本控制与并行」保留 SVN 宿主条件示例；具体工具由宿主 context 指定 |
| 工具能力、Superpowers 缺失、术语释义 | 本手册下一节、[能力矩阵](scripts/harness-capability.ps1)、[架构说明](docs/ARCHITECTURE.md)；Superpowers 是 T3/T4 流程技能包，harness 指 AI 编码工具 |
| 进度、SOP 拦截与交接汇报 | 入口模板「汇报」；T3/T4 人工澄清与批准的详细规则见 T3/T4 执行参考「人工 review 阶段」 |

## 项目上下文与能力诊断

项目知识以 `.ai-workspace/context/README.md` 为导航。存在时须读取 `project-summary.md`、`coding-style.md`、`business-logic-pattern.md`、`project-tooling.md`；配置、协议和业务验证按需读 `config-rules.md`、`proto-rules.md`、项目测试及领域模式文件。设计、实现和审查角色必须读实际规范原文，不能以 06 或 Skill 摘要替代。缺失文件记 INFO，先从现有代码及基础组件核实惯例，不停工、不臆造规则；完成时提示可根据项目代码补全缺失 context。

context 的 `<!-- context-meta owner:X reviewedAt:YYYY-MM expiresAt:YYYY-MM -->` 标记用于过期提醒。Doctor 提示 WARN 后，Agent 仍须说明过期文件并核实现行代码/配置，不能根据旧 context 改坏正确实现。强制工程规范与功能 06 冲突时，以强制规范为准，记设计缺陷并 ResetApproval -Gate design；经人工确认的 AUDIT-EXEMPT 除外。项目存储字段、协议命名等具体规则留在 context，不写入通用引擎。

`harness-capability.ps1` 的 STRICT/BLOCKED 表是能力声明，**不是运行时探测**。某工具版本实际缺少 subagent/evidence 时，可在本机 `.ai-sop/.harness-capability-override.json`（gitignored，不共享）记录降级，例如 `{"CLAUDE_CODE":{"subagent":false,"_reason":"当前环境无法派发独立审查"}}`。脚本合并覆盖后重判，Doctor 提示覆盖存在；不能以静态 STRICT 声明代替真实独立审查。已选 T3/T4 缺能力时保留进度并说明缺口，由用户选择切换工具或改档；T1/T2 不依赖这些能力，不因此受阻。

## 安装器的等待上限与日志

正式安装入口 `tools/ai-sop/install-ai-sop.ps1` 的 Git clone、fetch、checkout 默认每条最多运行 300 秒；网络较慢时可指定 `-GitTimeoutSeconds 600`（允许 1～3600 秒）。读取 HEAD 和 Git blob 等本地元数据操作最多 10 秒。超时后终止子进程并有界清理，不把超时记成成功。这是各条 Git 命令的上限，不是整个安装流程的总时限。

等待期间每 30 秒输出一次进度，包含操作、PID、耗时和日志路径；使用 `-OutputFormat Json` 时，进度写入 stderr，stdout 保持单个 JSON 结果。Git 使用非交互认证，认证失败应先在安装器外配置凭据。Git 非零退出或超时立即中止后续安装步骤，返回非零退出码与 `AI_SOP_GIT_FAILED` / `AI_SOP_GIT_TIMED_OUT` 等诊断。

日志保存在系统临时目录的 `ai-sop-install-<标识>/` 中，包含每次 Git 操作的 stdout、stderr；失败还保留结构化诊断。失败后先按返回路径查看日志，不连续盲目重试。SVN 模式在 clone/checkout 成功前保留当前安装；发现上次未决安装事务时保留其日志与备份，先检查、恢复，再重试。

宿主根 `AGENTS.md` 只保留日常 T1/T2、任务交接与证据规则。已选 T3/T4 时必须再读 `.ai-sop/workflows/agent-t3.md` 和适配器；旧功能级归属/证据按需读 `.ai-sop/workflows/agent-legacy.md`。精简入口不改变档位、批准或完成门禁。

## 🧭 用户任务选择

- 日常任务直接描述，默认 T2；用户提供的明确需求可以直接实施。
- 时间紧时明确说“按 T1，先完成实现并编译”，可以用于紧急修复或协议调整。Agent 不重复要求确认。
- 希望完整需求设计、计划、审核和验证时明确说“按 T3”；需叠加宿主必过验收批次硬门禁时明确说“按 T4”（需宿主配置 `tierGates.T4.requiredBatches`）。复杂功能建议 T3/T4，但最终由人工决定。
- 历史 `FAST_TRACK` 快通道已移除；纯文档/配置在 T1/T2 内按 `SetApplicability` 判断编译和测试适用性。

## 为什么不需要声明流程模式

各 harness 统一以 Superpowers 为过程引擎（仅 T3/T4）。用户明确选择 T3/T4 后，Superpowers 才按阶段选择对应的过程 Skill；默认 T2 不调用这些完整流程节点：

| 任务形态 | 默认路由与过程 Skill |
|---|---|
| 新功能或行为变更 | `brainstorming` |
| bug 与异常行为 | 原生 `bug-debugger`（分诊定因） -> `implementation-engine(REPAIR)`（受控修复）；全档禁用 `superpowers:systematic-debugging` |
| 需求/设计批准后实现 | `quality-assurance(PLAN)` -> `test-plan-auditor` -> `writing-plans` -> `subagent-driven-development` + `test-driven-development` -> `quality-assurance(VERIFY)` & `ValidateTestCoverage` |
| 交付前验证 | `requesting-code-review` -> `verification-before-completion` |

**不要手动激活 `workflow-orchestrator` 作为顶层调度器**。它是 T3/T4 主流程之外的**人工手动片段编排器**（当前用于全功能审计，可扩展），不是完整功能从需求到交付的调度器。完整 T3/T4 功能统一走 Superpowers。

## 工作流概览

主流程为 Superpowers 原生骨架；领域专家 Skill 作执行单元/校验组件，不作流程节点。

```mermaid
flowchart TD
    A[用户输入指令] --> B{人工指定或默认 T2}
    
    B -->|T1: 先急交付后补账| C[Start 任务 + 非阻断待同步提醒]
    C --> C1[实现 + Task Run 编译]
    C1 --> C2[影响文档/用例/已有验收资产须 AddFollowUp 记账]
    C2 --> S
    
    B -->|T2: 默认轻量存量迭代| D[轻量改前探查: 耦合/高危信号/存量资产与档位建议]
    D --> D0[Start 任务 + 非阻断待同步提醒]
    D0 --> D1[修改代码 + 同步规格/用例及宿主已有验收资产 + 编译]
    D1 --> D2[相关测试与轻检 + RecordSync 留痕]
    D2 --> S[Task Complete 内含本次档位验收]
    
    B -->|T3/T4: 纯底座完整 / 业务0到1主力| E[Start 任务]
    E --> F[Superpowers brainstorming 澄清与探索]
    F --> G[产出 01_server_rules.md 需求规则]
    G --> H{人工确认需求门禁}
    H -->|Approve| I[design-architect 产出 06_design_contract.md]
    I --> J[design-reviewer 机器闭环审查 最多2轮]
    J -->|PASS / PASS_WITH_WARNINGS| K{人工确认设计门禁}
    J -->|NEEDS_FIX| I
    K -->|Approve| L0[quality-assurance PLAN 覆盖矩阵与表征定义]
    L0 --> L1[test-plan-auditor 独立测试计划审计]
    L1 --> L[Superpowers writing-plans 写计划 小改动可1个Task]
    L --> M[subagent-driven-development + TDD]
    M --> N[每 Task 双重内审 auditor 守门]
    N --> O[quality-assurance VERIFY 与 ValidateTestCoverage]
    O --> P[Superpowers requesting-code-review 最终自审]
    P --> Q[Superpowers verification-before-completion 全量验证]
    Q --> Q1{是否为 T4 档位}
    Q1 -->|T3 纯底座/无T4门禁| S
    Q1 -->|T4 业务0到1主力| Q2[宿主 tierGates.T4.requiredBatches 必过验收批次全绿]
    Q2 --> S
    
    S --> T[完成校验通过后自动标记 DONE 并释放归属]
    T --> U[VCS 提交交付]
```

需求与设计是两道独立门禁（默认两道独立确认，仅当符合 T3 小改动合并呈递豁免时允许一次呈递写入两道 SHA）；头脑风暴可连续产出 01→06 后呈递确认。设计产出后由 `design-reviewer` 机器闭环自审自修（不占人工时间），通过后才交人工确认。`06` 确认后先由 `quality-assurance(PLAN)` 产出测试范围与覆盖矩阵、经 `test-plan-auditor` 自动审计后进入 `writing-plans`：**GREENFIELD 不前置最终实现细节**（具体新功能 TC 在 TDD 中产出，实现后经 `quality-assurance(VERIFY)` 与 `ValidateTestCoverage` 校验）；**LEGACY_EXTENSION（旧系统加类型/改分发）例外**：在 `PLAN` 阶段定型 1–2 个共享同一分发的 `IDENTICAL_TO_LEGACY` 表征 Case 并编入首个 Task，必须在改生产代码前写好并能在当前基线上跑绿（锁的是已有限购/重置/补偿，不是尚未实现的新类型；不是每个旧类型一条 Case）。`implementation-auditor`/`logic-auditor` 是 subagent 内审执行单元；全部 Task 通过后由 `quality-assurance(VERIFY)` 执行选定验证路径并配合 `ValidateTestCoverage` 校验证据与覆盖闭环。旧系统扩展的人工总体审核按协议脚本走，见后文模板 11b。复杂大功能交付后可**手动**触发全功能审计（见后文）。

### 执行强度档位（T 档）与提示词指定

默认 T2，人工明确选择优先。相同任务可按时间与验收要求选择不同档位，Agent 不因风险分析自行改档。新 Start 省略 Tier 或仅指定 T2 均按默认 T2 登记；选择 T1/T3/T4 必须带非空 `-UserRequest`，否则在创建任务和归属前拒绝。人工明确选择 T2 时也可用该参数记录。已有选择直接引用原话，不另设审批；这是 Agent 留痕，不是不可伪造的人工授权。

| 档位 | 选择方式 | 核心定位与完成要求 |
|---|---|---|
| T1 极速 | 人工明确选择（等联调/急修） | **先急交付、后补账（非免同步）**：最快实现及真实编译；凡影响文档/用例/已有验收资产且当次未同步，须记 `AddFollowUp` 事后回补 `CloseFollowUp` |
| T2 快速 | 默认，或“快速修改” | **当次同步·轻量存量迭代**：轻量改前探查（耦合/五大高危信号/存量资产与档位建议）、实现、同步受影响规格/用例及宿主已有验收资产（已有才同步、无则不强建）、编译与相关测试及 `RecordSync` |
| T3 完整 | 人工要求完整流程 | **当次同步·纯底座/复杂重构**（无业务验收台或宿主未启 T4）：完整 Superpowers 流程（触及已有业务模块时同步其已有验收资产），复用仍有效的成果 |
| T4 强门禁 | 人工明确要求强门禁 | **当次同步·业务功能 0→1 主力**：完整继承 T3 全部门禁，并额外强制校验宿主 `tierGates.T4.requiredBatches` 全部最新通过 |

工具能力不足以执行 T3/T4（或目标引擎不支持 T4）时说明缺口，不能自动降档。接管保留原任务档位；独立新任务不继承历史 T3/T4。新任务的选择依据随任务保存，旧任务 Resume 不追溯补证，旧 owner 收编保留历史档位。

```powershell
# 人工已明确选择 T1，Agent 引用该次真实请求；T3/T4 同样带 UserRequest。
& ./ai-sop.ps1 Task -Operation Start -Feature Example -TaskId fix-1 -Agent CODEX `
  -Tier T1 -Objective '修复当前问题并提供编译结果' -UserRequest '这次用 T1，文档和测试稍后补'
```

### 同步记录、人工改档和适用性

以下命令由 Agent 根据实际工作自动执行，不要求用户填写表单。示例中的目标、范围和依据必须换成真实内容。

```powershell
& ./ai-sop.ps1 Task -Operation RecordSync -Feature Example -TaskId fix-1 -Agent CODEX `
  -Documentation UPDATED -Tests UNCHANGED -Summary '更新 06 的响应规则；既有 ResponseTests 覆盖此次恢复行为'
& ./ai-sop.ps1 Task -Operation ChangeTier -Feature Example -TaskId fix-1 -Agent CODEX `
  -Tier T1 -Reason '人工要求先交付联调' -UserRequest '这次先按 T1，文档和测试稍后补'
```

RecordSync 的 UPDATED/UNCHANGED 是 Agent 的语义核对记录，不用新的文档哈希门禁证明语义正确；旧文档无需变化时无需为了完成表修改文件。**宿主已有验收资产（如业务测试台、模块验收套件等）的增量同步统一归入 `-Tests`（仅改验收资产未改普通单测时同样填 `UPDATED`）并在 `-Summary` 写明文档、单测与验收资产的核对/同步或“暂无”结论**。T2 必须有这条简短记录，T1 不要求（T1 凡影响三类资产且未同步须用下方 `AddFollowUp` 记账）。T2 修改已批准规格的语义时先 ResetApproval，记录本次需求依据；无需当次走 T3 重新批准，但不得刷新哈希冒充旧批准仍覆盖新版本。

ChangeTier 只改变活动任务的交付要求，保留原 taskId、ownerId、历史执行结果及 tierHistory。必须记录人工请求，不能由风险扫描或工具故障代替人工决定；失败测试不会被改成通过。恢复暂停任务先 Resume，再按人工要求改档。升级 T3/T4 后须满足 T3/T4 的规格、审核和测试要求（T4 另需满足宿主 `tierGates.T4.requiredBatches`），旧轻量证据不自动成为 T3/T4 证据。

纯解释性文档等确无构建或可执行行为影响时，可在 T1/T2 记录适用性。项目应在 Start 前通过 verification-inputs.json 的可选 nonExecutable 列表声明这些字面路径及理由；这些文件仍进入指纹，不是 exclude。未声明的文件按可能影响构建/执行处理，不依据扩展名自动豁免。无需改变任何验证输入的治理文档修正，也可在起点完整时登记：

```powershell
& ./ai-sop.ps1 Task -Operation SetApplicability -Feature Example -TaskId docs-1 -Agent CODEX `
  -Kind compile -Applicability NOT_APPLICABLE -Reason '仅修正文档错字，无构建输入变化'
& ./ai-sop.ps1 Task -Operation SetApplicability -Feature Example -TaskId docs-1 -Agent CODEX `
  -Kind test -Applicability NOT_APPLICABLE -Reason '仅修正措辞，无可执行行为变化'
```

将 Applicability 设为 REQUIRED 可明确要求该验证（包括 T1 中人工要求的相关测试）。NOT_APPLICABLE 同时绑定 startInputsRef 与当前输入：创建时和 Verify 时都比较起点，所有新增/修改/删除的验证输入必须属于预先声明的 nonExecutable 范围，输入算法和策略须与 Start 一致。先改源码再写“只改文档”、事后扩大豁免路径、缺起点或旧声明未绑定起点，均不能跳过验证；正常执行本档编译/相关测试即可，不要求因此升级 T3。原有 NOT_APPLICABLE 可改回 REQUIRED 后正常验证。项目声明是否符合真实语义仍由维护者和 Agent 核实，机器不宣称理解业务含义。

测试失败、测试缺失、环境不可用不得写成不适用；尚未解决的失败也不能用此命令豁免。T1/T2 的源码修改默认需要编译，T1 仍默认不要求测试，T3/T4 不接受轻量豁免（均按 `T3_VERIFICATION_REQUIRED` 拦截，保持向后兼容）。RecordSync 的 Tests=NOT_APPLICABLE 仅描述用例同步，不替代测试执行适用性。

### 待同步事项：可见但不阻塞

```powershell
& ./ai-sop.ps1 Task -Operation AddFollowUp -Feature Example -TaskId fix-1 -Agent CODEX `
  -FollowUpId response-doc -FollowUpKind documentation -Summary '补充新响应字段含义' `
  -Scope @('06_design_contract.md#响应字段', 'ResponseCodec#decode')
& ./ai-sop.ps1 Task -Operation FollowUps -Feature Example
& ./ai-sop.ps1 Task -Operation CloseFollowUp -Feature Example -TaskId sync-1 -Agent CODEX `
  -SourceTaskId fix-1 -FollowUpId response-doc -Disposition RESOLVED -Resolution '已在 06 响应字段节补充类型、空值及兼容行为'
# 后续发现修改被回退或解决不完整时，由当前活动任务重新打开
& ./ai-sop.ps1 Task -Operation ReopenFollowUp -Feature Example -TaskId check-1 -Agent CODEX `
  -SourceTaskId fix-1 -FollowUpId response-doc -Reason '文档修改被回退，需要重新补充'
```

- 仅实际延期才 AddFollowUp，稳定 ID 用于避免重试重复。`-FollowUpKind` 合法枚举固定为 `documentation`（待补规格/文档）、`test-cases`（待补普通用例）、`verification`（待执行验证或**宿主已有验收资产**，如业务测试台/模块验收套件，统一使用 `-FollowUpKind verification` 并在 `-Scope` 标明具体资产路径）。
- 记录保存在来源任务的 `tasks/<taskId>/task.json`，随所属规格 Git 仓库同步。T1 完成或取消不自动隐藏 PENDING。
- Start/Resume 自动检查当前工作区；同功能显示详细事项，其他功能最多一行数量摘要。提醒后继续，不等待用户确认、不自行加入本次工作，不反复在执行中催办。
- 新 T2 只负责本次相关同步，不自动承担历史待办；如触及相同行为应指出关联，范围内可一起完成，范围外不扩展任务。
- CloseFollowUp 由当前活动任务执行；可关闭同功能历史任务的待办，保持原任务 DONE/PAUSED/CANCELLED 状态，以同一事务更新来源记录和当前任务。**T1 事后单独还账时，开启一个常规 T2 任务（或在下次同功能迭代中顺带处理），补齐文档/用例/验收资产同步后使用 `-SourceTaskId <原T1任务ID>` 销账**。跨功能事项在对应功能的任务中处理。
- 取消解决任务时会以 FOLLOW_UP_CANCEL_REVIEW 列出该任务关闭的事项，提醒核实实际修改是否保留；提醒不阻止 Cancel 或后续 Start，不自动回滚关闭状态。确需重新处理时使用 ReopenFollowUp 并给出 Reason，将事项改回 PENDING，原关闭依据及重新打开的任务、时间保存在 resolutionHistory。来源任务的完成状态保持不变。
- 实际完成记 RESOLVED，Resolution 给出文件、用例或验证结果等具体依据；人工明确不需要处理记 NOT_NEEDED，并附 UserRequest。暂不处理仍保留 PENDING，不需要额外命令。
- Discover/Status 显示来源任务的待办，FollowUps 可集中查询。提醒查询失败仅报诊断，不阻止新任务。仅有标记不阻塞任何档位；相关 T3/T4 整体验收仍需消除实际规格或验证缺口。

## 人机交互约定（以下完整编排仅 T3/T4）

- 每轮最多 3 个关键问题，允许用户一句话给齐。
- 对有意义的备选方案进行比较并推荐其一。
- 需求与设计可多轮澄清与分段确认。
- 只有完整的 `01_server_rules.md` 与 `06_design_contract.md` 需要最终确认。
- 设计最终确认后，测试计划、审计、实现、验证、修复与回归自动连续完成，不再增设批准检查点。
- 当任务可独立 review 时，默认采用 `subagent-driven-development`，不让用户选择执行策略。

新修改先 Discover，再 Start / Resume；归属与进度由任务入口管理，默认 T2，人工指定优先。独立修改沿用功能名、创建新 taskId；证据就绪后直接 Task Complete，长任务按需 Checkpoint，暂停用 Suspend。下面的直接 Claim / Validate / Complete 仅用于没有 taskId 的旧流程兼容，不能作为新任务入口。各 harness 统一使用 `SUPERPOWERS` 归属，`agent` 区分实际工具。

```powershell
pwsh -NoProfile -File .\.ai-sop\scripts\workflow-owner.ps1 -Operation Claim `
  -SpecDirectory ".ai-workspace\specs\features/<FeatureName>" `
  -Feature "<FeatureName>" `
  -Workflow SUPERPOWERS `
  -Agent "<CLAUDE_CODE|COPILOT|ANTIGRAVITY|CURSOR|CODEX|PI>" `
  -OwnerId "<superpowers-run-id>"
```

`agent` 值取自实际工具，而非底层模型。Codex 使用 `CODEX`，旧接口直接 Claim 时从 `CODEX_SESSION_ID` 注册 session。PI 因核心无 subagent，支持 T1/T2，但无法运行要求独立审查的完整 T3；旧 Claim 经 `pi-adapter/bootstrap-pi-session.ps1` 注册 session。工具能力不会自动改变任务档位。

旧流程恢复或开始修改批次前用同一身份执行 Validate；成功交付后执行 Complete。失败不得宣称完成；任务模式使用 Suspend 保存未完成工作并释放执行占用：

```powershell
pwsh -NoProfile -File .\.ai-sop\scripts\workflow-owner.ps1 -Operation Validate `
  -SpecDirectory ".ai-workspace\specs\features/<FeatureName>" `
  -Feature "<FeatureName>" -Workflow SUPERPOWERS `
  -Agent "<CLAUDE_CODE|COPILOT|ANTIGRAVITY|CURSOR|CODEX|PI>" -OwnerId "<superpowers-run-id>"

pwsh -NoProfile -File .\.ai-sop\scripts\workflow-owner.ps1 -Operation Complete `
  -SpecDirectory ".ai-workspace\specs\features/<FeatureName>" `
  -Feature "<FeatureName>" -Workflow SUPERPOWERS `
  -Agent "<CLAUDE_CODE|COPILOT|ANTIGRAVITY|CURSOR|CODEX|PI>" -OwnerId "<superpowers-run-id>"
```

## 任务写前 Guard

已实际接入 PreToolUse 的适配器通过 `./.ai-sop/scripts/hook-dispatcher.ps1` 调用 `guard-production-edit.ps1`。所有被识别为 FILE_EDIT 的工作区编辑（含源码、测试、配置和项目文档）都需当前会话绑定的 ACTIVE 任务、合法 T1/T2/T3/T4 及一致的工作区/功能/owner 身份；仅有旧 owner 没有 taskId 时返回 TASK_REQUIRED，先 Discover 辨认，再 Resume 收编。只读查询与专用任务登记/恢复命令保持各自路由，避免登记前被写前检查锁住。

正常 T1 同样需要 Start/Resume、验证与 Complete，不通过停用防护执行。`AI_SOP_SKIP_OWNER_GUARD=1`、`.ai-sop/.guard-disabled` 和一次性 `.guard-token.json` 仅用于人工明确要求的紧急维护；Agent 不得自行用来处理小改、赶工或绕过本任务失败。启用时输出 GUARD_DISABLED 或 GUARD_DISABLED_FOR_FEATURE，明确表示防护停用，不能作为 T1 合规或完成证据；维护后恢复防护。

该检查仅覆盖实际接入 Hook 且成功识别的调用，不声称能识别任意 shell 写入；配置文件存在不等于工具执行了 Hook。Codex 已有原生 Hook 适配；须使用支持 Hook 的客户端并审核信任，才能执行写前检查。配置、安装校验与真实客户端认证是三个不同层次，详见 docs/HARNESS_ADAPTERS.md。人工原话和同步结论是可追溯自报，不证明业务语义正确或防御同权限篡改。

## 有限并行开发

不同功能可以并行；同功能在独立工作区允许 T1/T2 互相并行以及 T3/T4 与 T1/T2 并行，同工作区同功能仍串行，T3/T4 + T3/T4 暂不支持（均沿用错误码 `TASK_PARALLEL_T3_UNSUPPORTED` 拦截）。两个 SVN 工作副本可以检出同一分支，由人工最终合并；Git 分支不是隔离身份，实际物理目录才是。代码、`.ai-workspace`、`specs` 都要保有各自的可写副本，不能通过目录链接共用一份规格。

不额外启动服务、建立测试数据隔离或跨工作区排队；每个任务完成自己的档位要求，合并后再验证受影响部分。宿主若有端口、运行环境或共享数据约定，读取对应 context。详细步骤及误开双 T3/T4 的保全恢复见 [有限并行](docs/PARALLEL_TASKS.md)。

## 使用模板

以下模板可直接复制，替换 `<...>` 即可。完整流程模板明确选择 T3（或配置宿主 `tierGates.T4.requiredBatches` 后选择 T4），其余修改默认 T2，人工指定优先；Agent 不因任务名称或功能规模自行升级。无需手动声明 Skill。

日常模板采用 T2 完成要求；已有人工指定的 T1/T3/T4 时按该档位调整，不用模板覆盖人工选择。T1 允许延期同步规格/用例，实际欠项记 FollowUp；T2 直接依据已明确的需求修改、同步并验证，不强制 Superpowers、重复批准或独立审计，只澄清影响实现的关键歧义。修改已批准规格的语义仍须先 ResetApproval，不能沿用失效批准；T3/T4 则按完整流程重新确认变更后的需求/设计。只读审核按指定范围报告发现与验证缺口，不自动变成开发或验收任务。

只要任务涉及 `<FeatureName>`，提示词就应同时携带：

```text
规格目录：.ai-workspace/specs/features/<FeatureName>/。
```

功能名只用于定位任务，规格目录中的原始需求、`01_server_rules.md` 和 `06_design_contract.md` 才是业务规则与技术契约依据。

原始需求可直接粘贴，也可使用 `.md`、`.txt` 或 `.docx` 文件。旧版 `.doc` 需先转换，不得直接按 `.docx` 解压解析。

### 1. 完整新功能开发

```text
按 T3 开发新功能 <FeatureName>。
需求资料位于 .ai-workspace/specs/features/<FeatureName>/。
按完整流程执行；除需求和设计确认外，其余阶段自动连续完成。
```

Superpowers 会从 `brainstorming` 开始。用户只需在生成 `01_server_rules.md` 和 `06_design_contract.md` 后分别确认。

### 2. 尚未整理规格资料的新功能

```text
按 T3 开发新功能 <FeatureName>。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
原始需求如下：
<粘贴需求内容>

请先将原始需求整理到规格目录并生成需求规则，按完整流程执行。
```

### 2a. 复杂 docx 需求预处理（可选前置）

产品/业务方给出复杂 `.docx`（混合前端/交互/服务端需求）时，可**手动**先调用 `requirement-analyst` 预处理，产出服务端需求草案，再进 Superpowers brainstorming 定稿。

```text
使用 requirement-analyst 预处理 <FeatureName> 的原始需求资料。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
原始需求文档位于 <docx 路径，已放入规格目录或给出绝对路径>。

请读取该 docx，剥离客户端与美术部分，提炼服务端需求，
产出 00_server_rules_draft.md（草案，非正式契约）。完成后停止，
列出待确认/模糊点，待我确认后进入 Superpowers brainstorming 定稿。
```

草案就绪后，用模板 1 启动 brainstorming，它会基于 `00_server_rules_draft.md` 交互澄清并定稿 `01_server_rules.md`。简单需求可跳过本步，直接 brainstorming。

### 3. 功能维护或需求调整

```text
调整 <FeatureName>。未指定档位时按 T2，已有人工指定则沿用。
本次调整内容：
<变更说明>

现有规格目录：.ai-workspace/specs/features/<FeatureName>/。
请先做轻量改前探查（核对影响范围、高危信号及已有规格/用例/宿主验收资产），确认适合本档后更新受影响代码、规格、用例及已有验收资产，完成编译与相关测试，并记录同步结果。
```

**T2 改前轻量探查清单（动刀前只读速查，不增加审批门禁）**：
1. **存量资产盘点**：核对目标功能已有的 `01_server_rules.md`、`06_design_contract.md`、`05_test_plan.md`、普通单测以及宿主 `context/` 声明的已有验收资产（如业务测试台、模块验收套件等）；遵守**已有才同步、无则不强建**，在 `RecordSync` 写明核对或同步结论。
2. **五大高危语义触发器（档位止损雷达）**：即使改动行数很少，只要命中以下任一项，须重点核查契约与兼容影响；若明显超出 T2 安全边界，**先向人工说明风险并建议升级 T3（纯底座重设计）或 T4（业务完整交付），不自行升降档**：
   - ① 新增业务类型、枚举项、配置行/结构或策略处理器（仅改既有配置字段数值除外；改结构按技术契约变化处理）；
   - ② 修改公共分发路由（`switch-case` / Map 路由 / Interceptor / Dispatcher）；
   - ③ 涉及共享内存状态、持久化结构、周期重置或资源变更；
   - ④ 涉及新旧数据反序列化兼容、多版本混跑、并发与重试或跨服务拓扑；
   - ⑤ 在已有公共入口插入新条件分支。
3. **语义变更与批准重置**：T2 更新已批准规格语义时按规 `ResetApproval`，不强制当次补走 T3/T4 批准；需求明确时直接执行，关键语义不明确时先澄清。

### 4. 明确的业务规则调整

```text
调整 <FeatureName> 的业务规则。未指定档位时按 T2，已有人工指定则沿用。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
调整内容：
<新的业务规则、公式、限制、状态或异常反馈>

请先做轻量改前探查，以以上明确需求为依据，更新受影响的需求规则、设计、实现、用例及宿主已有验收资产，完成编译与相关测试，并记录同步结果。
```

### 5. 明确的技术契约调整

```text
调整 <FeatureName> 的技术契约。未指定档位时按 T2，已有人工指定则沿用。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
调整内容：
<协议、存储结构、兼容策略、跨系统边界或实现方案变化>

现有需求规则不变。请先做轻量改前探查（命中高危信号时主动评估是否建议升 T3/T4），更新受影响的设计契约、实现、用例及宿主已有验收资产，完成编译与相关测试，并记录同步结果。
```

若分析发现调整同时改变未明确授权的业务语义，先说明差异并澄清；不因此自动升级到 T3。

### 6. 实现偏差或指定代码修复

```text
修复 <FeatureName> 的实现偏差。未指定档位时按 T2，已有人工指定则沿用。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
现象或问题：
<问题说明>

已确认需求和设计不需要修改。请核对现有契约与宿主已有验收资产，补充或复用相关回归用例，完成修复、编译和相关测试，并记录同步结果。
```

Agent 会复核“无需修改需求和设计”是否成立；发现契约差异时说明影响并按当前档位处理，不因调用修复技能增加独立审计。

### 7. 纯配置数值调整

```text
调整 <FeatureName> 的配置数值。未指定档位时按 T2，已有人工指定则沿用。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
调整项：
<配置文件、配置 ID、字段、旧值和新值>

业务语义、协议和存储结构不变。请执行适用的编译/配置检查和受影响场景回归，并记录规格、用例及宿主已有验收资产的同步结果。
```

### 8. 单个 Bug 排查

```text
排查 <FeatureName> 的 Bug。未指定档位时按 T2，已有人工指定则沿用。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
问题现象：
<复现步骤、预期结果、实际结果和已有证据>

请先定位根因并说明判责依据；只有实现缺陷才修改代码，补充或复用相关回归用例（并核对宿主已有验收资产），完成编译与相关测试，并记录同步结果。
```

全档位（T1/T2/T3/T4）的 Bug 排查均统一收口到原生 `bug-debugger`（先只读执行 Phase 0 分诊与根因溯源，不提前 `Task Start`；**禁用 `superpowers:systematic-debugging`**）。只有确认属于可修复的 A 类代码缺陷后才进入修改入口并由 `implementation-engine(REPAIR)` 受控修复与同批次回归；T2 不强制调用 Superpowers，需求/设计有歧义时先澄清，非代码/误报（C 类）或难复现（B 类）只输出证据与取证清单。

### 9. Bug 列表批量处理

```text
处理 <FeatureName> 的 BUGS.md。未指定档位时按 T2，已有人工指定则沿用。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
Bug 文件位于 <BUGS.md 路径>。
请逐条判责、逐条输出结论；实现缺陷自动修复并回归，其他问题只输出证据。
```

实现缺陷按 T2 完成修复、相关规格/用例及宿主已有验收资产同步、编译与回归；复用已有用例，不强制另建整套测试计划或独立审计。其他问题只输出证据，不自行扩大授权范围。

### 10. 长周期大功能拆分

适用于一次改版/大功能无法一蹴而就、需拆成多个子功能分阶段交付的场景。**先拆功能级子项目到文档，再让每个子功能独立走完整 Superpowers 流程**（Superpowers 的 `writing-plans` 拆的是实现任务，不是功能级拆分，故需本前置）。

```text
按 T3 拆分长周期大功能 <FeatureName> 改版。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
原始改版需求如下：
<粘贴改版需求>

本次为长周期任务，不要一蹴而就。请按以下步骤：
1. 先分析现有代码与逻辑，整理"现状基线"到规格目录（供改版对照）。
2. 通过 brainstorming 逐步确认改版需求与边界，产出改版总纲文档。
3. 将改版拆分为若干可独立交付的子功能（子功能级，非实现任务级），
   拆分计划写入文档，明确子功能间依赖与交付顺序。
4. 暂不实现。拆分计划待我确认后，每个子功能再各自独立走完整
   Superpowers 流程（需求→设计→design-reviewer 审查→确认→实现→审计→验证）。
```

拆分计划确认后，对每个子功能用模板 1（T3/T4 完整新功能开发）启动，规格目录用各子功能自己的目录。每个子功能用 Task Start 创建任务、独立交付；不同功能在独立工作区可并行，同功能遵循 [有限并行范围](docs/PARALLEL_TASKS.md)，不并行两个 T3/T4。全部子功能完成后，可用模板 11 做跨子功能审计。

### 11. 全功能审计（手动，人工把关）

复杂大功能交付后手动触发跨任务全盘审计。旧系统扩展必须按协议走旧类型（见模板 11b），不要只给 class/diff 范围。`audit_fix_policy` 取 `REPORT_ONLY`（只出报告）或 `AUTO_REPAIR`（自动修复并回归）。完整模板见后文 **"全功能审计"** 段。

### 11b. 人工总体功能审核（按协议脚本走旧类型）

旧功能加新类型、改公共分发后，人工总体审核用本模板，不要改成「再把整个功能读一遍」。

**协议脚本 ≠ 写新协议。** 不要为这次验收去加客户端包或改 proto。脚本 = 按固定顺序调用 `04.entryPoints` 里**已经存在**的正式入口。GM 只许 Arrange/Observe（造满额、拨时间、查库），禁止用 GM 当买入/领取 Act。

**也不必每个旧类型都点一遍。** 从 `IDENTICAL_TO_LEGACY` 抽 1–2 个共享同一分发的代表键。独立配置或独立分支的旧键，只对那一子集再各抽 1 个。新类型用自己的 FUNCTIONAL 验收，不能替代本脚本。

```text
对 <FeatureName> 做人工总体功能审核：执行协议脚本，不要按类/diff 审查，不要新写协议。
规格目录：.ai-workspace/specs/features/<FeatureName>/。

准备（从 04_change_impact.json 抄，不要发明新入口）：
- 写入入口（MUTATE）= <04.entryPoints 中的买/领/写>
- 查询入口（QUERY/INFO）= <成对查询；没有则写明 N_A 证据>
- 跨周期触发 = <拨时间 / 重置入口 / 会触发 RESET 的正式协议>
- 代表旧类型 typeKey = <IDENTICAL_TO_LEGACY 抽 1–2 个共享分发的键>
- 测试账号 = <隔离号>
- GM 白名单 = 仅造数/拨时/查库，禁止替代 Act

协议脚本（对人可复制执行；对 AI 必须留下追踪表）：
1. Arrange：把代表旧类型做到限购/计数满额。可用 GM 造数。用 QUERY 确认回包已满额。
2. 跨周期：推进时间过重置点。此步之后不要先发 QUERY。
3. Act：直接发 MUTATE 写入协议（绑定代表旧 typeKey）。这是「不先查直接买」。
4. Observe：看协议回包。然后冷重载（重登，或 DB/Redis 再读持久化字段）看次数/限购是否按旧规则重置或仍拦截。
5. 再发一次 QUERY，确认与冷重载一致。
6. COMPENSATE 切面不是 N_A 时，再走补偿/回放入口一次。
7. 记录：入口 id、typeKey、回包关键字段、冷重载字段、与改前基线是否一致。

通过标准：代表旧类型的限购/重置/「不先查直接写」与基线一致。看起来成功但次数没重置、或满额被击穿 = 失败。
不要把时间花在阅读新 Handler。新类型缺陷用 FUNCTIONAL Case / 新类型验收抓，不是本脚本的替代。
机器门禁：`CHARACTERIZATION` Case 的 `05_test_coverage.json` 必须含非 `N_A` 的 `assertions.persistenceColdReload`（带 `coldReloadEntity`），载体方法体须匹配引擎通用存储重载调用（`selectById` / `getById` / `findById` / `reloadFresh` / `flushAndColdReload` 等）或宿主在 `.ai-workspace/context/verification-commands.json` 中声明的 `coldReloadPatterns`；否则 `VerifyCompletion` 报 `TYPE_EXTENSION_COVERAGE_INCOMPLETE`，已声明该层但方法体未再读存储则 `ValidateTestCoverage` 报 `COLD_RELOAD_INCOMPLETE`。
AI 收尾：requesting-code-review 与 logic-auditor 必须走 Mode E / Protocol Trace，附协议追踪表。
```

### 12. 对指定类执行全盘审计

```text
对指定类执行全盘审计。
目标类：<完整类名>。
文件路径：<类文件路径>。
所属功能：<FeatureName>。
规格目录：.ai-workspace/specs/features/<FeatureName>/。

优先派发独立子代理（Subagent）依次执行 implementation-auditor 和 logic-auditor 并汇总报告；若当前环境不支持子代理，则在主会话严格以只读审计角色依次执行。
audit_fix_policy=REPORT_ONLY。
审计范围仅限目标类及其必要的直接调用链，不扩大到整个仓库，不修改代码。
```

如果该类不归属于某个具体功能，可以删除“所属功能”和“规格目录”两行，但必须提供类文件路径和必要的契约来源。
> **说明**：全盘审计涉及深层调用链路与大量源码走查，推荐优先使用独立子代理（Subagent）隔离运行，避免海量上下文挤占主会话；在不支持子代理的环境下会自动降级在当前会话执行。

### 13. 对指定类的方法执行全盘审计

```text
对指定方法执行全盘审计。
目标类：<完整类名>。
文件路径：<类文件路径>。
目标方法：<方法名及参数签名>。
所属功能：<FeatureName>。
规格目录：.ai-workspace/specs/features/<FeatureName>/。

优先派发独立子代理（Subagent）依次执行 implementation-auditor 和 logic-auditor 并汇总报告；若当前环境不支持子代理，则在主会话严格以只读审计角色依次执行。
audit_fix_policy=REPORT_ONLY。
以目标方法、分支和必要调用链为审计边界，不扩大到整个类或仓库，不修改代码。
```

### 14. 只执行实现审计

```text
优先派发独立子代理（Subagent）执行 implementation-auditor（若不支持则在主会话执行）。
审核范围：<类、方法、文件列表或变更集>。
重点检查：<契约一致性、架构规范、性能、兼容性等；可省略>。
只输出审计报告，不修改代码。
```

### 15. 只执行高风险逻辑审计

```text
优先派发独立子代理（Subagent）执行 logic-auditor（若不支持则在主会话执行）。
审核范围：<类、方法或核心链路>。
重点检查：<状态机、复杂分支、结算、幂等、补偿、资源扣除等>。
只输出审计报告，不修改代码。
```

### 16. 只生成或更新测试计划

```text
仅执行 quality-assurance 的 PLAN 阶段。
功能：<FeatureName>。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
只生成或更新测试计划，不进入实现。
```

### 17. 只执行 QA 验证

```text
仅执行 quality-assurance 的 VERIFY 阶段。
功能：<FeatureName>。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
验证范围：<测试计划、用例、Bug 回归 Case 或目标场景>。
只执行验证并输出证据，不自动扩大到完整开发流程。
```

### 18. 只做需求分析

```text
仅执行 requirement-analyst。
功能：<FeatureName>。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
原始需求资料位于 <资料路径；若已在规格目录中可删除本行>。
生成或更新需求规则后停止，等待人工确认。
```

### 19. 只做技术设计

```text
仅执行 design-architect。
功能：<FeatureName>。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
需求规则已经有效确认。生成或更新设计契约后停止，等待人工确认。
```

### 20. 人工确认后继续

需求确认：

```text
确认当前 01_server_rules.md。
```

设计确认：

```text
确认当前 06_design_contract.md。
```

本模板用于 T3 的需求/设计批准节点。Superpowers 会校验当前文件、写入归属与确认状态，然后自动继续，不需要用户再次激活后续阶段。普通 T2 修改不增加这两个批准节点。

### 21. 普通文档修改

```text
修改文档 <文件路径>。未指定档位时按 T2，已有人工指定则沿用。
修改目标：
<文档调整内容>

本次不改变业务规则和技术契约。完成文档检查、记录同步结果，并按任务适用性规则收尾；不启动业务环境或扩大修改范围。
```

如果实际修改触及业务规则或技术契约，应重新核对影响及验证范围，不能继续按普通文档改字处理，也不因此自动升级档位。

## 领域专家调用（执行单元，非流程节点）

领域专家 Skill 是 Superpowers 的**执行单元**（subagent 派发）与**咨询/校验组件**，不是流程节点。使用其领域 checklist 与交付格式，把发现返回给 Superpowers controller，不接管编排、不写 `.ai-sop/runtime/`：

| 角色（执行单元/咨询） | 专家 Skill |
|---|---|
| 实现者 | `implementation-engine` |
| 每 Task 内审（实现/契约合规） | `implementation-auditor` |
| 每 Task 内审（高风险分支/状态/语义） | `logic-auditor` |
| 设计方案审查（人工确认前，机器闭环） | `design-reviewer` |
| 需求预处理（可选手动前置，复杂 docx） | `requirement-analyst` |
| 架构/契约设计（brainstorming 咨询） | `design-architect` |
| 测试规划、覆盖审计与业务验证（PLAN / 计划审计 / VERIFY） | `quality-assurance` / `test-plan-auditor` |

任何编辑规范产物的专家调用都属于修改型工作，沿用 controller 的任务范围与档位，但子会话不自动获得写入授权；优先由 controller 落盘，需要实现子会话时按 [显式执行委派](docs/EXECUTION_DELEGATION.md) 执行 Join → Delegate → Run → RevokeDelegation；父会话保持归属，同一任务只允许一个执行者。只读 review 直接返回审查结果，由 controller 写入报告与门禁，不认领或接管父任务；读取仍须通过载荷和物理路径检查。

## 审计门禁（仅 T3/T4，三层职责）

| 层 | 何时 | 视角 | 执行 |
|---|---|---|---|
| 单任务内审 | 每个 Task（subagent 内） | spec 合规 + 代码质量 + 高风险逻辑 | `implementation-auditor`/`logic-auditor` 作执行单元 |
| 整体收尾 | 全部 Task 后 | 流程合规 + 整体一致性 | Superpowers `requesting-code-review` |
| 全功能审计（可选手动） | 交付后按需 | 跨任务契约一致 + 整体系统状态正确性 | `workflow-orchestrator` AUDIT_ONLY 全盘（见下） |

- 单任务内审：`implementation-auditor` 覆盖实现/契约合规；状态机、奖励结算、多资源扣除、兼容补偿、重试幂等等高风险项路由 `logic-auditor`。审查发现问题 → 回派实现者修复并再编译 → 重新审查 → 通过才标记完成。**未附【编译证据】（`exitCode=0`）不得派内审**；审计官不是编译器，不得对未编译代码给 PASS。**`VerifyCompletion` 不读这两份报告**（仍为 subagent 回传自报）；机器硬门禁分层见 `docs/QUALITY_GATES.md`。**每个 subagent 返回后必须先向用户输出可见进度再派下一步**；Superpowers 原生 SDD「不要汇报进度」对本项目不生效（见 adapter「人机交互」）。
- 业务代码修复后必须重新编译、重新审查、重新验证。先前内审 PASS 作废，收尾 `requesting-code-review` 不能替代被作废的任务内审。
- controller / 编排会话不得自己改生产代码来补编译错误，一律回派 `implementation-engine` `REPAIR`。
- QA 完成标准是已规划的覆盖场景返回成功，而不是仅编译通过或服务启动成功。

## 测试覆盖

TC 在 TDD 中随实现产出。实现后运行覆盖校验，确认需求/设计到用例的追溯完整：

```powershell
pwsh -NoProfile -File .\.ai-sop\scripts\workflow-state.ps1 -Operation ValidateTestCoverage `
  -Path ".ai-workspace\specs\features/<FeatureName>/05_test_coverage.json"
```

覆盖校验发现都自动修复。需求/设计缺口返回对应的人工确认阶段。

## 全功能审计（手动，人工把关）

单任务审计正确 ≠ 整个功能跨任务正确。复杂大功能交付后，可**手动触发**全盘审计，查跨任务的契约一致性、高风险逻辑与整体系统状态正确性。

`workflow-orchestrator` 是 **Superpowers 主流程之外的人工手动片段编排器**：手动触发 → 按序调 `implementation-auditor`+`logic-auditor` → 汇总报告交人工 → 人工决定下一步（不自动推进）。`audit_fix_policy` 取 `REPORT_ONLY`（只出报告，**默认**，人工判断哪些改/哪些是允许的例外）或 `AUTO_REPAIR`（自动修复并回归）。不进主流程必经链。

## AUDIT-EXEMPT（审计例外声明）

工程实践存在"规则上不通过但有意允许"的反模式（如通常服务端不下发配置表给客户端，某些特殊场景允许）。这类有意例外在 `01_server_rules.md`/`06_design_contract.md` 条款行标 `[AUDIT-EXEMPT: 原因]`，**必须经人工确认**（随文档进门禁，不允许事后补）。审计见该声明对命中项降为 `INFO` 不阻断；理由须充分、范围须明确。与 `[TEST-EXEMPT]` 对称。

### 全盘审计，只出报告

```text
使用 workflow-orchestrator 对 <FeatureName> 执行全盘审计。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
版本管理工具：<SVN 或 Git>。
提交版本范围：<起始版本/提交> -> <结束版本/提交或 WORKING>。

依次执行 implementation-auditor 和 logic-auditor。
若 04_change_impact.json 含类型/策略扩展：必须按协议审查（Protocol Trace / Mode E），entry_points 取自 04.entryPoints，禁止只按 class 或 revision diff。
audit_fix_policy=REPORT_ONLY。
本轮只审计、不修改代码、不进入 QA，完成后汇总所有发现、风险等级和证据。
```

### 全盘审计并自动修复

```text
使用 workflow-orchestrator 对 <FeatureName> 执行全盘审计。
规格目录：.ai-workspace/specs/features/<FeatureName>/。
版本管理工具：<SVN 或 Git>。
提交版本范围：<起始版本/提交> -> <结束版本/提交或 WORKING>。

依次执行 implementation-auditor 和 logic-auditor。
若 04_change_impact.json 含类型/策略扩展：必须按协议审查（Protocol Trace / Mode E），entry_points 取自 04.entryPoints，禁止只按 class 或 revision diff。
audit_fix_policy=AUTO_REPAIR。
实现缺陷自动修复，并重新编译、复审和执行目标回归；需求或设计缺口返回对应人工确认。
```

`AUTO_REPAIR` 修复生产代码后，须重新走内审与验证。

## 完成验证

交付前运行聚合测试与覆盖校验：

```powershell
pwsh -NoProfile -File .\.ai-sop\scripts\run-all-tests.ps1

pwsh -NoProfile -File .\.ai-sop\scripts\run-all-tests.ps1 -IncludeCompile
```

`run-all-tests.ps1` 默认串行跑工作流脚本测试；安装到宿主后还会发现 `.ai-workspace/scripts/tests` 的项目套件，因此总耗时取决于实际测试。`-IncludeCompile` 额外跑 `gradlew compileJava`。全过 exit 0，否则非零，超时不能作为通过。

运行器默认给**每套测试 900 秒**，可选编译 1800 秒；长测试须显式设置 `-SuiteTimeoutSeconds` / `-CompileTimeoutSeconds`（1～86400 秒）。每 30 秒显示当前套件、PID、已耗时、时限和日志路径，可用 `-HeartbeatSeconds` 调整。`-Quiet` 隐藏常规进度，仍显示失败原因和日志位置。`-Parallel` 默认最多并发 4 套，`-MaxParallel` 可指定上限；每套都从自己的启动时刻计时。

```powershell
# 项目中确实需要较长时间的测试，可显式延长到 1 小时
pwsh -NoProfile -File .\.ai-sop\scripts\run-all-tests.ps1 -SuiteTimeoutSeconds 3600
```

每次运行在系统临时目录的 `ai-sop-tests-<id>/` 保存独立的 stdout/stderr 日志及逐套更新的 `results.json`。超时记录为 `TIMED_OUT` / exitCode 124，运行器先保存 `<序号>.failure.json`，再尝试终止该套件进程树并继续其他套件，最后整体返回非零；日志保留供排查，可在不再需要时清理。父进程退出后，输出管道最多再等 5 秒，仍未关闭则报告 `OUTPUT_DRAIN_TIMED_OUT` 并判失败。

终止进程、取消输出复制、关闭流和释放进程对象共用独立的 **5 秒清理预算**，在后台线程执行。超过预算报告 `PROCESS_CLEANUP_TIMED_OUT`，保留原失败码；重复 Dispose 不会重新等待。`Task Run` 同样使用这层保护，失败结果在清理前保存为待入账记录，之后仍走原 Checkpoint 事务。清理超时或已脱离父进程的后台进程都可能无法确认退出；这时不能声称所有后台进程已被结束，也不能把未确认的清理当作验证成功。

`Task Run` 的 Git/SVN 版本注记和任务入口的 Git 诊断探测每条默认最多等 10 秒。探测超时会报告元信息不可用，并继续真正的编译/测试；这只影响可选版本注记，不产生成功验证证据，也不跳过门禁。业务命令本身的时限仍由 Profile 或 `-TimeoutSeconds` 指定，0 仍表示不限制业务运行时间；运行时每 30 秒报告进度，输出管道关闭也有 5 秒兜底。需要自动结束业务长任务时，应显式设定命令时限。

`Start` 的 Git/SVN 基线查询也使用 10 秒探测时限；有仓库但无法取得基线时明确报 `TASK_BASELINE_UNAVAILABLE`，不伪装成无仓库继续认领。尚无提交的合法 Git 仓库可使用 revision `0`，仍由任务输入快照记录起点。`Preflight` 的 Git 查询失败则标为 `UNKNOWN`，无法确认的 dirty 为 `null`（文本输出为 `UNKNOWN`），并提示检查不可用；不把失败解释成未跟踪或干净。一次预检中遇到探测超时、启动失败或清理异常后，后续 Git 查询直接返回未知，避免按产物数量累加等待；下次预检会重新尝试。探测运行、输出排空和清理分别计时，后两项各最多另等 5 秒。

这些保护对新启动的运行生效，更新脚本不能让已经卡住的旧进程自动获得超时。

### `.ai-sop` 脚本变更强制门禁

任何对 `.ai-sop/scripts/` 下脚本或其测试的修改，交付前**必须**本地跑 `run-all-tests.ps1` 且全过：

```powershell
pwsh -NoProfile -File .\.ai-sop\scripts\run-all-tests.ps1
```

这是本地的硬门禁（替代 GitHub CI）：失败必须先修复，不得跳过。它保证改动不会回归既有工作流脚本。新增脚本应同时新增 `*.tests.ps1`，聚合器会自动发现；对新脚本自身的首次提交，门禁适用于其后的变更。

T3/T4 最后由 Superpowers `verification-before-completion` 复查测试覆盖与所需项目测试；T1/T2 按本次任务档位收尾。

## 完成定义与交付闭环

收尾说明实际档位、文档/用例及宿主已有验收资产同步（或无需更新）的依据、验证结果及 Complete 是否成功；T1 凡影响三类资产且当次未同步的须保留 `AddFollowUp` 以便事后补齐并 `CloseFollowUp`。允许暂停或报告未完成，不以阻止结束回复代替完成检查。各档位完成条件以宿主 `AGENTS.md` 的档位表及「开始、执行、完成」为准（[源模板](distribution/templates/root/AGENTS.md)）；T3/T4 详细清单见 [T3/T4 执行参考「完成验收」](workflows/agent-t3.md#完成验收)，无 taskId 的旧命令见 [旧流程兼容与诊断](workflows/agent-legacy.md)。分层设计（机器 vs 自报、证据绑定）见 [QUALITY_GATES.md](docs/QUALITY_GATES.md)。

### 交付闭环时序

新任务正常收尾为 Task Run 留证 → Task Complete（内含完成校验，Verify 仅作可选的提前诊断）；T1/T2/T3/T4 分别检查各自完成条件，T2 需要 RecordSync，T3/T4 另需适用的批准与覆盖/影响绑定，T4 还额外检查宿主 `tierGates.T4.requiredBatches`。中断或环境阻塞用 Checkpoint / Suspend。以下是无 taskId 的旧功能级 T3 与 SVN 交付示例，不要求新任务补写功能级执行证据：

```text
阶段 1（验证）：AI 运行 VerifyCompletion（硬门禁：01/06 APPROVED+SHA、覆盖矩阵无占位、07_design_review PASS/PASS_WITH_WARNINGS 且审查对象 sha256 匹配当前 06、compile-evidence exitCode=0 且 workingTreeDigest 匹配当前工作区；仅类型/公共分发扩展或风险无法评估时要求 04；类型/公共分发扩展时再校验 8 切面与表征方法体。implementation-auditor/logic-auditor 仍为自报）
  ↓
阶段 2（释放锁）：AI 运行 workflow-owner.ps1 -Operation Complete 释放工作流开发锁
  ↓
阶段 3（提交准备）：AI 自动执行 svn status/svn diff 核对改动，执行 svn add（新增文件）与 svn delete（删除文件）
  ↓
阶段 4（人工提交）：开发者人工审查变更并手动敲下 svn commit -m "<FeatureName>: <message>"
```

> **注意**：`svn commit` 绝不由 AI 自动执行，始终由人工审核后手动提交。

## T3/T4 完整功能开发（以 T3 端到端实操演练为例）

以实现一个“商城限购”功能 `ShopBuyLimit` 为例，展示全流程交互：

### 第 1 步：下达开发指令
**用户**：
```text
按 T3 开发新功能 ShopBuyLimit。
规格目录：.ai-workspace/specs/features/ShopBuyLimit/。
需求：增加商城物品每日限购功能，每个商品配置 daily_limit，玩家每天最多购买 daily_limit 次，次日 0 点重置。
```
**AI**：先 Discover，确认是独立新任务后 Start -Tier T3 -UserRequest "<本次人工选择完整流程的原话>"，在修改前记录任务起点并回显 T3 来源与义务；进入 `superpowers:brainstorming`，发起澄清提问（$\le 3$ 个聚焦问题）：
1. 限购计数存储在 Redis 还是 MongoDB？（推荐：Redis 记录当天购买次数，每日 0 点自动失效；购买成功同步记日志）
2. 超过限购时的错误码返回什么？（推荐：`SHOP_DAILY_BUY_LIMIT_EXCEEDED`）
3. 是否支持周限购或总限购扩展？（推荐：本次先实现日限购，接口预留限购类型枚举）

### 第 2 步：需求确认（第 1 道门禁）
**用户**：`同意你的推荐方案。`  
**AI**：生成 `01_server_rules.md`（包含 BR-1~BR-3, EX-1, AC-1~AC-2），呈递人工审核：
> `【待批准：requirement】回复“确认”写入门禁。`

**用户**：`确认`  
**AI**：后台调用 `workflow-state.ps1 -Operation Approve -Gate requirement` 写入批准状态与哈希。

### 第 3 步：设计与机器闭环审查（第 2 道门禁）
**AI**：调用 `design-architect` 产出 `06_design_contract.md` $\rightarrow$ 派发独立 `design-reviewer` 机器审查（0 BLOCKER/MAJOR，审查 PASS）$\rightarrow$ 呈递人工审核：
> `【待批准：design】回复“确认”写入门禁。`

**用户**：`确认`  
**AI**：后台调用 `workflow-state.ps1 -Operation Approve -Gate design` 写入批准状态与哈希。

### 第 4 步：测试规划、实现计划、TDD 实现与内审验证（自动连续完成）
**AI**：自动执行 `quality-assurance(PLAN)` 生成 `05_test_plan.md` 并同步 `05_test_coverage.json` $\rightarrow$ `test-plan-auditor` 独立审计测试计划 $\rightarrow$ `writing-plans` 编排实现计划 $\rightarrow$ **按 Task** 派发 `implementation-engine` 编写测试与实现并等待【编译证据】（`exitCode=0`）$\rightarrow$ 再派发 `implementation-auditor` 和（按风险）`logic-auditor` 双重内审 $\rightarrow$ 有修复则回派实现者再编译再审 $\rightarrow$ 全部 Task 通过后执行 `quality-assurance(VERIFY)` 与 `ValidateTestCoverage` 校验 100% 覆盖。禁止实现未结束就并发派审，禁止编排会话自己改生产代码。

### 第 5 步：收尾、验证与 SVN 交付准备
**AI**：调用 `requesting-code-review` 整体收尾 $\rightarrow$ 用 Task Run 留存编译和本次必测用例结果，完成 ReviewImpact 等适用绑定 $\rightarrow$ Task Complete 校验通过后释放归属 $\rightarrow$ 执行 `svn status`/`svn add`，输出变更总结并提示：
```text
✅ ShopBuyLimit 功能开发与全量验证已完成！
请人工核对改动并执行提交：
svn commit -m "ShopBuyLimit: 实现商城物品每日限购与跨天重置"
```

---

## 常见错误码与自愈速查表

| 错误标识 | 常见触发场景 | 自愈操作 / 解决方案 |
|---|---|---|
| `COMMAND_GRANT_NOT_FOUND` | 旧版脚本或外部 Hook 丢失 | 现已内置智能自愈，直接重新执行命令即可自动注册 Session 并补签 Grant。 |
| `WORKFLOW_OWNER_ALREADY_ACTIVE` / `TASK_ACTIVE_CONFLICT` | 前任务尚未释放或另一会话仍在工作 | Discover / Status 识别任务。继续用 Resume；独立任务先让旧任务 Suspend，异常中断检查 InspectRecovery 后 Recover。强制恢复前确认旧 Agent 已停止，不直接抢占。 |
| `SESSION_INACTIVE` / `SESSION_TIMEOUT` | 本地会话失效或到期 | 任务模式检查 Status / InspectRecovery 后 Recover → Resume；没有 taskId 的旧归属才按兼容会话流程处理。 |
| `WORKFLOW_TRANSACTION_INDETERMINATE` | 未决事务的目标状态无法确定 | 保留 journal 与目标文件，Preflight 只读诊断；按本手册恢复边界处理，不删除日志或强制释放绕过。 |
| `WORKFLOW_LOCK_TIMEOUT` | 并发文件锁竞争或磁盘 IO 延迟 | 检查是否有其他进程卡死，重新执行即可（脚本会自动进行指数退避重试）。 |
| `GATE_NOT_APPROVED` / `HASH_DRIFT` | 需求/设计文档批准后被非受控修改 | 纯文本润色运行 `workflow-state.ps1 -Operation UpdateHash -Gate <requirement\|design>`；业务修改运行 `ResetApproval` 后重新确认。 |
| `COVERAGE_UNCOVERED_CLAUSES` | 01/06 新增了 BR/DC 条款但 05 未覆盖 | 运行 `workflow-state.ps1 -Operation SyncCoverage` 同步用例，并在 05 中补齐条款 ID 关联。 |

联调、持久化故障窗口及发布结论的适用边界见[验证与发布的证据边界](docs/VERIFICATION_RELEASE_BOUNDARIES.md)；按任务实际范围加载，不增加默认完成门禁。
