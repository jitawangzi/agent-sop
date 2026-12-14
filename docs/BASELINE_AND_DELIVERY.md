# 大型项目起点与证据交付

T1/T2 Start 默认仍为 500ms、8MiB。项目可在 `.ai-workspace/context/start-inputs.json` 声明 `budgetMilliseconds`（1 至 60000 的整数）和 `maxBytes`（正整数），例如 `{"budgetMilliseconds":15000,"maxBytes":134217728}`。预算只用于新 Start，记录在 startInputs.budget；超限或配置无效记 UNAVAILABLE，不阻塞普通验证，不保存部分起点。预算检查是协作式检查，底层一次 IO 不承诺硬超时。所有实际选中的输入仍计算内容摘要；不会按时间戳复用或缩小源码范围。

显式 Start -CaptureBaseline 和 T3 保留完整采集语义。Resume/Run 不读取新预算补拍起点。修改此配置本身不改档，不新增完成门禁；已有任务与旧引擎记录不追溯改写。

测试可复用 `scripts/tests/fixtures/owned-process.ps1`：New 创建登记集合，Register 在启动后立即持有独立进程身份，Close 补救终止并回收输出资源。登记失败仍保留原始启动对象；成功项移除，失败项保留以便重试。只处理本次登记对象，不能根据裸 PID 推断归属。结合 retained-fixture 保存原始异常、清理结果及失败现场。旧类型升级测试和 owned-process 测试已接入；不批量重写无关测试。

从项目根运行：

```powershell
& ./.ai-sop/scripts/pack-review-evidence.ps1 -WorkspacePath . -Feature Example -TaskId change -OutputPath ./.ai-specs/features/Example/tasks/change/evidence/review-package
```

替换功能、任务标识及对应输出路径，输出目录须不存在。使用现有任务证据目录；不要输出到项目根的普通目录，否则材料会进入输入扫描，使刚通过的验证过期。不要通过排除真实源码解决此问题。入口从任务记录收集起点、各次执行的输入清单、日志和报告，以及 evidence.json；按内容摘要命名对象，避免保留原始长路径。index.json 保留来源映射、缺失项、审查导航和观察摘要比较，manifest.json 同时声明对象及索引。缺失或变化不会伪装成功，不修改任务、暂存文件或上传。包中可能包含原始日志和命令，提交前检查实际内容。补充材料内部附件不会递归抓取。

输出排空超时表示后代退出未确认，即使本地句柄的 Cleanup.confirmed 为真，共用测试清理仍保留登记和原始诊断。再次清理不能消除此未知结论；测试须独立回收有可信身份的探针，不按裸 PID 或程序名称终止未知进程。

使用已有 export-review.ps1 -DeliveryManifest 对包内 manifest.json 检查实际 Git 入库情况；未跟踪、忽略、字节变化仍是非阻断诊断。复制字节一致不代表报告语义正确、推送完成或资源已清理。原始记录仍是权威来源。

## 显式补充附件

需要一起交付全量测试、干净检出等补充报告时，添加可选 `-AttachmentsManifest <工作区相对清单路径>`。清单为 JSON 字符串数组，逐项列出工作区相对文件，例如 `[".ai-specs/features/Example/tasks/change/evidence/full/results.json"]`（历史仓库兼容 `.ai-workspace/specs/...`）。在运行验证前后已有的原始报告仍是权威来源；清单只描述复制范围，不证明测试有效。

清单读取一次，按同一份字节解析和归档；相同来源去重，大小写保持区分。不接受绝对路径、上级越界、链接后代或无效JSON结构；不递归扫描目录或补充对象里的任意字段。缺失或不可读文件逐项记 UNAVAILABLE，其他材料继续输出。清单自身与附件纳入同一 index/manifest，可复用交付字节检查。输出仍使用本任务 evidence 目录；工具不自动暂存、提交或上传。

## 全量并行调度

交付字节检查按实际最近仓库固定HEAD，最多16条显式路径合批查询目录项；长路径缩小批次以限制参数长度。仅用已校验对象OID向Git批量读取原始内容，每批内容总量不超过64MiB，每个对象仍有原64MiB限制。按头部OID/类型/大小、准确字节数、分隔符和尾部逐项校验，整批完整解析后才发布Git摘要；截断批标为未知，保留本地事实并继续其他批。输入写入计入原10秒执行预算，输出排空与清理预算仍为2秒，不运行过滤器、不跨调用缓存，末尾仍检查HEAD漂移。优化减少Git进程启动，不减少材料或哈希读取。

`run-all-tests.ps1 -Parallel -MaxParallel 4 -DurationReport <已有results.json>` 使用既有 DurationMs 把耗时较长的套件提前排队。未记录的新套件仍执行，旧报告中的已删除套件不会重新执行；相同名称重复记录取最大时长。历史仅为调度提示，不作为验证证据，不复用PASS，不改变断言、并发上限或每套默认900秒超时。DurationMs 不接受布尔值；true/false 不能转为 1/0 毫秒。报告损坏或含无效时长时提示并恢复名称顺序；串行执行保持原顺序。

结果目录新增 schedule.json（实际队列、并发及超时）和 summary.json（总耗时、发现/执行/通过数），原 results.json 与逐套输出不变。跨版本或跨机器的历史时长只能作为提示；收益需在实际环境测量，不保证每次加速。native-harness-adapters 输出各适配器和两个Node阶段的耗时，便于后续准确定位重复准备成本；全部生命周期断言、20次性能样本及原阈值保持。

真实 Hook 测试的隔离运行目录只复制运行所需 scripts/schemas/config，排除 scripts/tests 源码。三个独立目录复制并发执行，任何复制失败均等待其余写入结束再抛原错误，避免与清理竞争；不增加测试子进程并发。HOOK_PROCESS_METRICS 输出准备、清理及 hook/task/其他命令调用次数和累计耗时。所有真实 pwsh 进程、断言、每个调用25秒及整套900秒预算保留；准备优化只减少复制/删除成本，不能解释为整个慢套件都会显著提速。衡量时分别报告准备阶段和全套耗时，注明单次观测与负载差异。

原客户端探针与Hook进程链仍保留在同一native-harness-adapters套件，共享原900秒外层限制，单次Hook仍为25秒。可信AgentHint存在时只省去会被其覆盖的身份猜测，完整载荷、身份一致性及权限检查保持。Windows的PhysicalPath和AtomicFile原生代码移入scripts/native，源码逻辑不变，冷进程中一次编译；已有其中一个类型时只编译缺少部分，Unix不加载Win32代码。不持久化编译制品、不跨进程缓存状态；部分安装缺少原生文件时仍拒绝写入并允许修复会话。减少编译/解析次数不等于已经证明整套耗时缩短，必须结合本机测量及负载限制报告。

### 测试依赖环境与只读 Hook 并行

已有工具未在 PATH 时，可在原入口传 `-ToolDirectory <本机已有工具目录>`；多个目录在 PowerShell 内以参数数组传入。相对目录按调用者 PowerShell 位置解析，带空格目录也作为单独参数传递。入口固定当前 pwsh 所在目录，再加入显式目录和原 PATH，传给套件及其子进程，不安装工具、不下载、不修改机器或调用者的 PATH。

结果目录的 `environment.json` 记录 pwsh/git/node/rg/svn/svnadmin 的实际路径和版本观察。默认测试目录探测版本；自定义夹具目录仅解析路径，版本标 NOT_OBSERVED。找不到工具标 MISSING，版本读取失败标 UNAVAILABLE；解析或版本成功都不代表依赖功能已经验收。Git 安装用例及 SVN 起点用例缺依赖会真实失败，不再静默跳过。清单仅含这些工具的路径和版本，不采集其他环境变量；本机路径随证据归档前仍须核对范围。

版本探测沿用每次10秒执行及原输出排空/清理预算。`environment.json` 的每个已执行探测保留最终有效退出码、父进程原始退出码、原始诊断、PID、尽力采集的启动时间及输出路径；另存 `<工具>.version.probe.json`，原生失败记录保留在 `<工具>.version.failure.json`，不以摘要覆盖。身份采集不完整会明确标记，不能按裸 PID 或工具名称终止未知进程。最终观察在 Dispose 之后生成，收尾抛错或输出排空超时都保留为清理未确认，即使父进程退出0或 Cleanup.confirmed 为真。

启动异常附带是否已启动、可得身份及最终清理事实；未启动或已确认清理的启动失败仍仅记版本 UNAVAILABLE，缺少清理事实不能推断安全。普通非零退出、空版本且清理已确认时，仍仅记版本 UNAVAILABLE；缺少工具继续由实际依赖测试判断。清理未确认是本次运行器执行失败：仍运行全部发现的套件，`results.json` 及 summary 的 passed/failed 保留真实套件结果，summary 的 `outcome=FAILED`、`environmentCleanupUnconfirmed` 和运行器退出1单独表达准备阶段未收尾。Quiet 模式也输出此诊断及报告路径。套件全通过不能覆盖准备阶段清理未知；这不增加 T2 完成门禁、不自动安装工具或终止身份未知的后代。

慢套件 native-harness-adapters 在并行入口中最多预留两个现有执行名额，其他套件每套一个；总名额不超过 MaxParallel。默认串行和 MaxParallel=1 仍逐项执行。Hook用例分为Cursor链与其余客户端链两组，每组使用独立临时目录及全部独立注册表，各组内部保持串行、重放及生命周期顺序。默认串行仍使用原all链顺序；并行时两组不共享权限、文件或任务状态。每例仍启动真实冷进程，保留全部断言及25秒/900秒原限制；不缓存权限或复用业务进程。任一并行回调失败便停止领取排队项，等待已启动回调结束后抛原错误。Hook超时或stdin故障先请求终止，再等待close才报告收尾确认；最多额外2秒仅用于清理，不延长25秒执行限制。清理无法确认时报告原故障、PID和未知状态，不再派发、不删除夹具，并尝试保存cleanup-unconfirmed.json供恢复；已有错误不变为成功。

HOOK_PROCESS_METRICS 增加 group 与 peakCalls，HOOK_GROUPS_COMPLETE 记录实际分组与 workers；results.json 记录套件预留 Workers。比较性能时核对原 hook/task/command 调用次数和断言保留，再分别报告阶段与总耗时。预留额度可能减少其他套件的重叠，负载差异也影响耗时；不能把单次总耗时变化全部归因于此优化。

### 终态事实与交付衔接

Get-AiSopProcessFacts 只读取已完成收尾后的标量事实，不等待、不终止进程、不修改句柄；不序列化pending Task。版本观察与测试运行器共享事实解释，各自保留对非零退出的策略。共享契约预期独立声明，真实后代/异常回归继续执行。

pack-review-evidence 的结果增加 deliveryCheck：工作区内的包提供 available=true 和可直接传给 export-review.ps1 的 arguments（WorkspacePath、Feature、TaskId、DeliveryManifest），pathBase=manifest-directory。包外输出仍支持，但 available=false 并说明不可从该工作区检查；不生成误导性参数。待材料实际提交后运行检查，未提交仍显示LOCAL；摘要不证明语义或远端推送。现有JSON数组清单格式兼容，附件路径仍相对工作区，包内manifest路径相对清单目录。

失败现场保留回归的隔离副本只复制运行脚本、schemas、所需安全套件及fixtures，省去其他套件源码复制；所有原有前置断言、七种真实故障路径、120秒子进程和900秒套件预算保留。RETAINED_PREPARE_MS及RETAINED_SCENARIO_MS用于区分复制和场景耗时；阶段计时不表示整体性能保证。

本轮全量发现的并发反例也纳入回归：状态机测试以真实互斥冲突判断就绪，保留空锁文件不能作为持锁证明。Windows物理路径解析在原子替换后可能读到已退休文件的系统删除路径；V2类型比较旧句柄与当前名字对应的文件身份，仅身份变化时最多重试三次，持续变化明确失败，真实链接越界继续拒绝。V2与同进程旧类型隔离，POSIX行为不因此扩大。本轮相关验证不延长原等待或测试超时。
