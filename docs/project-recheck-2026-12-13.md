# 邻窗 Twinsill（NexDesk）修复复核与剩余问题

**复核日期**　2026 年 12 月 13 日，Windows x64，分支 `main`，HEAD `a9c52cd`。检查对象包含当前磁盘上的未提交修改与未跟踪文件。源码行号按本轮工作区定位，原评审保留为历史基线。

**结论**　尚不能判定全部修复。原来的大目录单项传输、排队取消、暂停让出传输槽、跳过误报成功、单次凭据事务回滚、两条真实拖放验收等场景均已通过复核。优先处理三件事，避免用户误判文件是否已覆盖，避免较早的后台保存撤销用户刚做出的忘记决定，恢复 Web 会话断线后继续上传的能力。

[原评审](project-review-2026-12-13.md) · [原问题逐项核对](#original) · [七项补充要求](#followup) · [优先处理](#priority) · [其他问题](#remaining) · [提交完整性](#delivery) · [验证记录](#checks)

本轮仅做核查。诊断在 `target/` 下使用源码副本、临时文件、内存数据库、虚拟时间及模拟会话，未改业务代码、正式测试、Git 暂存区或真实凭据。下文把可控制顺序的复现、不同层次分别验证的现象、静态推断和未测量的风险分开记录。P1、P2 为本次建议的处理顺序。

<a id="original"></a>

## 1　原评审的 12 项问题

| 原编号 | 当前判断 | 复核依据与剩余边界 |
| --- | --- | --- |
| R1 工具误删 | 已恢复 | `tools/m1`、`m4`、`m6`、`release` 下 17 个跟踪文件与 HEAD 一致。本轮新增源文件的交付风险见第 5 节。 |
| F1 超时错位 | 原时间差已消除，写结果仍可能不确定 | [Flutter 等待 18 秒](../apps/desktop/lib/lan/native_collaboration.dart#L176)，[Rust 入队即开始计时](../crates/nexdesk-ffi/src/collaboration.rs#L791)，[过期命令不分发](../crates/nexdesk-ffi/src/collaboration.rs#L335)。[元数据 15 秒，传输 120 秒](../crates/nexdesk-ffi/src/file_transfer.rs#L1551)。已发出的写操作仍可能晚到，见第 4.3 节。 |
| F2 Web 在目录切换中误传 | 原场景通过 | [目录版本、会话与任务归属检查](../apps/web/src/files.tsx#L393)覆盖导航中拖放、旧选择与旧响应。浏览器测试通过。断线恢复另见第 3.3 节。 |
| S1 近期设备与密文分离提交 | 原事务问题已修复 | [LAN 写入](../crates/nexdesk-store/src/lib.rs#L548)、[LAN 忘记](../crates/nexdesk-store/src/lib.rs#L619)、[目录服务写入](../crates/nexdesk-store/src/directory.rs#L107)、[目录服务忘记](../crates/nexdesk-store/src/directory.rs#L161)在凭据锁内用同一立即事务，提交后才清理旧系统凭据。[故障注入回滚测试](../crates/nexdesk-store/src/lib.rs#L48)通过。多次操作先后顺序另见第 3.2 节。 |
| F3 父目录过大 | 原场景通过 | [本地 stat](../crates/nexdesk-files/src/root.rs#L324) 和[按能力选择远端 Stat 或分页](../crates/nexdesk-ffi/src/file_transfer.rs#L892)已生效。[4,097 项中单选 2 字节文件双向传输、超限子树及旧宿主第 65 页](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L123)均通过。旧宿主仍需分页，受 [20 万项目录上限](../crates/nexdesk-files/src/root.rs#L24)约束。 |
| F4 暂停占槽、排队取消 | 原场景通过 | [等待槽位和暂停控制](../crates/nexdesk-ffi/src/file_transfer.rs#L799)与[暂停、取消、恢复测试](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L202)通过。扫描中取消、暂停任务容量另见第 4 节。 |
| F5 跳过仍报成功 | 原场景通过 | [Rust 状态与历史映射](../crates/nexdesk-ffi/src/file_transfer.rs#L226)、[实际写入和跳过计数](../crates/nexdesk-ffi/src/file_transfer.rs#L876)、[桌面结果文案](../apps/desktop/lib/transfer/transfer_center.dart#L51)及[历史徽章](../apps/desktop/lib/transfer/transfer_history.dart#L185)一致。全跳过不触发下载完成打开目录。已校验的空文件、无文件的目录、整棵跳过的子树分别处理。 |
| T1 真实拖放卡住 | Debug 和 Release 两个变体均通过 | [验收夹具持续读取 stdout](../apps/desktop/test/file_panel_acceptance_test.dart#L185)，[Agent 独立写线程](../apps/agent/src/desktop_host/events.rs#L31)及[进度丢弃策略](../apps/agent/src/desktop_host/events.rs#L58)生效。[Windows CI](../.github/workflows/checks.yml#L65)包含真实验收。极端输出积压另见第 4.7 节。 |
| C1 多端接入差异 | 仍在，前两步未覆盖 | [CLI 使用默认传输策略](../apps/cli/src/main.rs#L108)和[六位临时密码](../apps/cli/src/main.rs#L174)，[Pi 经由 CLI](../extensions/pi/index.ts#L111)，[Web 表单限制六位密码](../apps/web/src/main.tsx#L348)。Web 还存在协商失败提示过于笼统和按提示文字重试的问题。是否扩展能力需要产品决策。 |
| C2 原生池与前端上限不一致 | 数值已对齐 | [共享池 32](../crates/nexdesk-ffi/src/preview.rs#L26)与屏幕墙、文件连接各 16 对齐。[池容量测试](../crates/nexdesk-ffi/src/preview.rs#L915)和单请求提示检查通过。未实测 32 路同时编解码。并发提示另见第 4.5 节。 |
| A1 单线程同步存储 | 指定路径已迁移，性能边界待测 | [会话写库](../crates/nexdesk-ffi/src/desktop.rs#L793)和[首帧记录](../crates/nexdesk-ffi/src/desktop.rs#L824)已移到阻塞线程池。慢存储模拟测试通过。真实磁盘延迟、大文件校验仍需测量。 |
| A2 多实例目录路由 | 设计约束仍在 | [在线表和路由表仍在进程内](../apps/signaling/src/main.rs#L77)，默认在线 1,024，路由 512。单实例部署可以继续使用。扩为多实例前需要确定连接归属和跨实例转发策略。 |

<a id="followup"></a>

## 2　后续七项要求

| 项目 | 当前结果 | 验证范围 |
| --- | --- | --- |
| 1 上传断线取消、下载取消归一化 | 指定的 A 取消后 B 上传用例通过，空闲清理仍有缺口 | [取消登记和确认](../crates/nexdesk-ffi/src/file_transfer.rs#L1347)只保留正 ID，确认为 `Canceled` 后移除。断线重试与清理失败测试通过，下载不重放共享的 0 号读句柄。第 4.1 节覆盖没有 B 的情况。 |
| 2 宿主中止与 Suspend 竞态 | 通过 | [TransferStore](../crates/nexdesk-files/src/transfer.rs#L410)与[Agent](../apps/agent/src/file_service.rs#L135)均处理已中止的非零写入 ID。[测试](../crates/nexdesk-files/src/transfer.rs#L639)验证返回 `Canceled`。 |
| 3 暂停时本地目录改名 | 通过 | [本地编辑](../crates/nexdesk-ffi/src/file_transfer.rs#L476)保护非终态任务依赖的目录路径。文件级操作和第二个上传仍能执行，恢复后从已确认位置继续。 |
| 4 跳过日志、重试耗时 | 通过 | [首次轮询即为终态的日志](../apps/desktop/lib/transfer/file_transfer_deck_screen.dart#L102)区分全跳过、部分跳过。[重试](../apps/desktop/lib/transfer/transfer_center.dart#L602)清除旧计数和耗时。 |
| 5 连接失败提示 | 单请求通过，并发有缺口 | [调用侧统一提示](../apps/desktop/lib/ui/app_shell.dart#L1167)与[重连识别池满](../apps/desktop/lib/lan/session_screen.dart#L301)已实现。共享的 `lastIssue` 可被另一个请求清空。 |
| 6 Web 上传后刷新可取消 | 通过 | [list 透传 owner](../apps/web/src/files.tsx#L410)。本地 Chrome 执行[已有浏览器用例](../apps/web/tests/files-cancel.html)通过。其他阶段没有全部透传。 |
| 7 验证 | 已执行，存在范围限制 | Rust、Flutter、Web、Pi 结果和未验证项见第 6 节。 |

<a id="priority"></a>

## 3　建议优先处理的三个问题

### 3.1　P1　宿主已经覆盖原文件，客户端仍可显示已取消

**已复现，使用真实临时文件、FFI 调度、TransferStore 和可控的 RPC 回执。** 受影响的窗口是宿主完成发布之后、客户端确认结果之前。用户看到取消成功后可能认为旧文件仍在，或者再次执行覆盖。

1. 本地文件写入 `new bytes`，远端同名文件内容为 `original`，上传策略设为 `Replace`。
2. 让宿主实际执行 `Commit`，断言返回 `Complete { name: Some(_) }`，暂缓把回复交给客户端。
3. 用户发出取消。等客户端发出 `Cancel` 后，再依次交付原成功回执和取消回执。
4. 读回目标文件得到 `new bytes`。客户端快照却为 `phase=Canceled`、`error=Some(Canceled)`、`verified_files=0`、`completed=0`。按现有映射，写入历史时也会记作 `canceled`。

[上传最外层的取消监听](../crates/nexdesk-ffi/src/file_transfer.rs#L1072)覆盖了[等待提交回执](../crates/nexdesk-ffi/src/file_transfer.rs#L1124)的全过程。取消分支可以先结束并丢弃等待中的成功结果。[宿主 Cancel](../crates/nexdesk-files/src/transfer.rs#L492)负责清理尚未完成的写入，已发布时仍会回复 `Canceled`。[最近一次完成结果](../crates/nexdesk-files/src/transfer.rs#L600)已有缓存，但取消路径没有用它判断是否已经发布。

**建议和验收**　提交发出后单独处理结果确认。宿主确认已发布时保留真实落盘名称和成功结果，确认未发布才报已取消。回执丢失或旧宿主无法确认时提示“结果待确认”，引导核对目标。优先考虑按当前会话和写入 ID 查询已有结果，避免为查询再次发起写入。分别测试发布前取消、发布后晚回执、提交时断线和多文件中途取消。下载最终写盘与 Web 提交也应加入同类测试，本轮直接复现的是桌面上传。

### 3.2　P1　较早连接的后台保存可以撤销较晚的忘记或删除

**LAN 两个时序均已复现。** 单次事务回滚正常。两个各自成功的事务仍可能按与用户操作相反的顺序提交。

- **忘记密码**　使用内存 SQLite 和模拟临时凭据。先让首帧后台写入开始，在打开存储之前阻住它。执行 `forget(addr, false)`，确认 `remembered_secret(addr)` 已为空。放行先前的写入，保存函数提交成功，`saved_credentials=Some(true)`。
- **删除近期设备**　使用临时目录数据库和无密码连接。按同样顺序执行 `forget(addr, true)`，近期记录数从 1 降到 0。放行旧任务后记录数重新变成 1。

[使用已保存密码的连接](../apps/desktop/lib/lan/connection_password.dart#L31)会带上记住标志。[首帧回调](../crates/nexdesk-ffi/src/desktop.rs#L1016)把当时的保存意图交给[后台任务](../crates/nexdesk-ffi/src/desktop.rs#L824)。旧任务在稍后进入[写入和插入或更新逻辑](../crates/nexdesk-store/src/lib.rs#L562)，此时忘记操作已经提交。现有会话结束前的等待能保证同一次会话的连接与结束日志顺序，无法约束独立的设备管理操作。目录服务有[同类写入逻辑](../crates/nexdesk-store/src/directory.rs#L107)，本轮只直接复现 LAN。没有读取用户的真实密码，也没有证据表明发生对外泄露。

**建议和验收**　按目标维护保存意图的顺序，在提交后台任务前确定顺序。忘记或删除时同步使旧任务失效，检查与写入放在同一事务里。删除近期行后仍需能识别旧写入。只用一把在后台任务启动后才获取的锁无法保证顺序。覆盖 LAN 和带来源的设备 ID，并验证用户随后主动重新连接、重新勾选记住仍可正常保存。

### 3.3　P1　Web 上传中断后，恢复同一会话可能持续拒绝新上传

**浏览器和宿主分别复现，尚未做真实网络断开到恢复的全链路实测。** 触发条件是宿主已接受旧写入，旧通道没有完成清理，且会话恢复后继续使用原写入状态。

- **浏览器**　在本地 Chrome 用实际文件组件和模拟 RPC 暂缓 `write_open(6)`。点击取消后界面仍在等待。切断旧通道，原通道的 `cancel(6)` 失败。恢复会话后观察到 `list → write_open(7) → cancel(7)`，没有补发 `cancel(6)`。注入宿主的 `Changed` 后，界面提示“传输时源文件发生变化。”
- **宿主**　在真实 `TransferStore` 中打开写入 1，保留该写入。再打开 2 和 3，两次都返回 `Changed`。每次取消各自的新 ID 仍留下旧写入和一个暂存文件。
- **连接条件**　[浏览器恢复流程](../apps/web/src/main.tsx#L174)重新建立会话对象。若连接可恢复并且文件权限未收窄，[Agent 保存旧 access](../apps/agent/src/desktop_host.rs#L681)并可[沿用原文件状态](../apps/agent/src/desktop_host.rs#L405)。[旧 writer 与新请求不匹配](../crates/nexdesk-files/src/transfer.rs#L560)会返回 `Changed`。

[Web 打开写入](../apps/web/src/files.tsx#L241)和[递归建目录](../apps/web/src/files.tsx#L59)没有传入取消信号。[异常后的清理](../apps/web/src/files.tsx#L265)只在原通道尝试一次，失败会被忽略。上传后刷新的修复只覆盖 `list`。

**建议和验收**　把待确认写入归到可恢复的会话上，保留在组件卸载之后。对打开写入和建目录传入取消信号，同时为已发出请求保留清理责任。对清理单独设置等待上限，恢复同一会话后在新写入前确认旧写入的结果。不要把旧 ID 发给新设备或新授权会话。补充从打开写入、传块、提交、刷新四个阶段分别断线的浏览器联调，检查新上传、暂存文件数量和最终文件内容。

<a id="remaining"></a>

## 4　其他复现结果与运行边界

### 4.1　P2　桌面断线取消后，只重连不传输，宿主写入未清理

**已复现。** 上传 A 打开写入后断开通道，在重连阶段取消 A，随后恢复同一个 `TransferStore`。虚拟时间推进 60 秒，期间没有传输 B。客户端显示 `busy=false`，待清理集合有 1 项，远端仍有 1 个 `.part`。这时给另一个远端目录改名返回 `Busy`。

[重连安装链路](../crates/nexdesk-ffi/src/collaboration.rs#L449)时没有主动发送清理。[Work 获取传输通道](../crates/nexdesk-ffi/src/file_transfer.rs#L1440)才会重放待取消 ID。[远端修改](../crates/nexdesk-ffi/src/file_transfer.rs#L461)直发请求，不经过这一流程。[宿主目录改名](../crates/nexdesk-files/src/transfer.rs#L428)会检查仍存活的写入。已有的[后续上传 B 用例](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L227)仍然通过。

**建议**　同一会话的链路恢复后，在传输槽保护下异步清理。远端目录修改在必要时先等待已启动的清理。保留未确认的 ID，避免重复清理与新写入交叉。新增“无传输 B，立即改名”的验证。

### 4.2　P2　扫描阶段取消仍可能等满 15 秒并显示失败

**已复现。** 下载任务已发出 `Stat`，暂不应答并点击取消。虚拟时间推进 1 秒后仍为 `Scanning`，可用传输槽为 0。超过元数据上限后进入 `Failed / Timeout`，用户的取消意图丢失。

[Stat 等待](../crates/nexdesk-ffi/src/file_transfer.rs#L909)和[分页 List](../crates/nexdesk-ffi/src/file_transfer.rs#L970)在发出前检查控制状态，请求在途时没有与任务取消同时等待。直接复现的是 `Stat`，分页存在相同等待结构。[排队取消](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L202)和[下载传块阶段](../crates/nexdesk-ffi/src/file_transfer.rs#L1194)已有单独保护。

**建议**　只读扫描请求与取消信号一起等待，取消后及时释放槽位并忽略过期回复。分别覆盖新版 `Stat` 和旧版分页 `List`。有落盘副作用的操作需要先确认结果，避免重现第 3.1 节的问题。

### 4.3　P2　目录创建超时后，按保留两份重试仍可能产生副本

**已复现，限指定冲突策略。** 通过 FFI 以 `KeepBoth` 创建 `reports`。把第一条请求暂存到虚拟时间第 16 秒，客户端先收到 `Timeout`，随后宿主执行成功。再次调用创建接口，新请求得到 `reports (2)`，目录数为 2。

[每次新建调用生成新 ID](../crates/nexdesk-ffi/src/file_transfer.rs#L1513)，[宿主按请求 ID 去重](../crates/nexdesk-files/src/transfer.rs#L515)。同一个请求重发与用户重新提交的语义不同。[桌面双栏手动新建](../apps/desktop/lib/transfer/dual_pane_file_browser.dart#L545)已经指定 `skip`，并在[超时后提示核对和刷新](../apps/desktop/lib/transfer/dual_pane_file_browser.dart#L565)，通常可避免同名重复。直接 API 的[默认策略](../apps/desktop/lib/transfer/transfer_center.dart#L418)和目录传输仍需考虑晚到的副作用。

**建议**　保留 15 秒和 18 秒的分层预算。对同一次意图的重试保留逻辑操作 ID 或先确认旧请求结果。区分“重试刚才的请求”和“用户确实要再创建一份”。超时不代表宿主或已运行的本地阻塞任务停止。

### 4.4　P2　同一文件会话暂停过多后，后续批量任务会连续失败

**两层分别复现。** Rust 侧暂停 12 项后，槽位空闲数为 1，第 13 项仍返回 `Limit`。Flutter 以模拟传输接口复现同一上限，加入 20 个路径，前 12 项返回暂停，得到 `attempts=20 paused=12 failed=8 queued=0`。

[原生每会话最多保留 12 个任务](../crates/nexdesk-files/src/lib.rs#L15)，[满额时只淘汰终态任务](../crates/nexdesk-ffi/src/file_transfer.rs#L669)。Flutter [单批上限 32、队列上限 128](../apps/desktop/lib/transfer/transfer_center.dart#L129)，[调度时跳过已暂停任务](../apps/desktop/lib/transfer/transfer_center.dart#L479)，提交遇到上限就标记失败并尝试下一项。这里与查看器池的 32 个连接无关。

**建议**　按会话分别统计未结束任务和正在传输的任务。遇到临时容量不足时保留排队状态，释放名额后再推进。不要将大小、深度、条目数超限一并重试。验收时取消 1 个暂停任务，应只放行 1 个待提交项，同时其他设备可继续传输。

### 4.5　P2　并发打开文件连接时，失败原因可被另一次复用清空

**Flutter 管理器层已复现。** 预先建立 16 个文件会话，单独请求第 17 个，能收到具体的上限原因。同一轮事件中用 `Future.wait` 并发请求第 17 个和已存在的第 1 个，均设 `notify: false`。第 1 个复用成功，第 17 个返回空，读取原因时也已为空。

[companion 每次调用都会清空共享的 lastIssue](../apps/desktop/lib/transfer/file_session_manager.dart#L88)，[AppShell 在 await 后再读这个字段](../apps/desktop/lib/ui/app_shell.dart#L1167)，导致具体提示可退回到通用提示。这个复现没有发现正常单次调用重复弹窗。

**建议**　让每个调用返回自己的会话和错误原因。内部已有 [_CompanionResult](../apps/desktop/lib/transfer/file_session_manager.dart#L115)，可以增加一个返回完整结果的方法，旧方法保留为兼容入口。测试不同设备同时申请、同设备复用和独立窗口发起三种情况。

### 4.6　P2　保留两份时，进度和历史没有记录最终落盘名称

**上传实测。** 远端已有 `data.txt`，上传另一个同名文件并选择保留两份。原文件保留，新文件实际落在 `data (2).txt`，快照仍为 `label=data.txt`。这会让用户从历史查找结果时容易打开原文件。

[上传返回值](../crates/nexdesk-ffi/src/file_transfer.rs#L1129)和[下载返回值](../crates/nexdesk-ffi/src/file_transfer.rs#L1273)只保留了有无写入及大小。[历史文件名](../crates/nexdesk-ffi/src/file_transfer.rs#L292)取初始标签。另有三个静态可见的历史记录问题。

- [设备 ID 生成](../crates/nexdesk-ffi/src/desktop.rs#L220)省略目录服务来源，不同来源的同号设备不易区分。
- [打开数据库或追加失败](../crates/nexdesk-ffi/src/file_transfer.rs#L738)缺乏可见反馈。失败或取消时记录的大小取计划总量，不能当作已写入字节。
- [历史徽章](../apps/desktop/lib/transfer/transfer_history.dart#L185)对 `complete` 统一显示“传输成功”。仅创建目录和旧版记录没有额外字段证明文件校验情况。新任务的全跳过与部分跳过已有独立状态。

**建议**　保留原始名称，增加可选的实际结果名。历史逐步补充设备来源、已传字节和写入失败诊断。兼容旧数据，历史落库失败单独提示，保持真实传输结果。覆盖冲突重命名、零字节、空目录和历史持久化失败。

### 4.7　运行边界　关键事件填满 stdout 队列后，新文件流会等待

**受控阻塞实验。** 将输出写入器停住，连续产生 257 个 `open` 和 `complete` 类型的关键事件。`ready()` 在 80 毫秒观察期内没有返回。令写入器报错关闭后等待解除。该实验没有发现高频进度事件阻塞 Tokio 执行线程。

[通道容量为 256，预留 32](../apps/agent/src/desktop_host/events.rs#L14)。进度可以丢弃。关键事件在满载时通过[异步发送任务串行等待](../apps/agent/src/desktop_host/events.rs#L86)，通道容量本身不能限制所有等待发送的任务总数。[新 ReadOpen 或 WriteOpen](../apps/agent/src/file_service.rs#L290)会等待[通道恢复容量](../apps/agent/src/desktop_host/events.rs#L116)。同一串行处理循环如果已经等在打开操作上，后续请求也可能延迟。未测得真实生产环境中的积压规模。

**建议**　明确输出消费端长期停止读取时的产品策略。保留进度限流与关键事件顺序，设置可观察的积压上限，并确保清理、关闭和取消可及时处理。用长期不读、随后恢复消费、直接关闭管道三种用例验证。

<a id="delivery"></a>

## 5　提交完整性与原评审中的长期事项

复核开始时有 47 个已跟踪文件发生修改。以下四个代码或测试文件仍未被 Git 跟踪。当前磁盘上文件齐全，若只交付普通 `git diff` 或只提交已跟踪文件，其他环境可能无法构建或测试。此次没有暂存或提交文件。

| 文件 | 漏交影响 |
| --- | --- |
| [apps/agent/src/desktop_host/events.rs](../apps/agent/src/desktop_host/events.rs) | [Agent 模块声明](../apps/agent/src/desktop_host.rs#L42)无法解析，构建失败。 |
| [apps/desktop/lib/transfer/transfer_result_badge.dart](../apps/desktop/lib/transfer/transfer_result_badge.dart) | [文件面板](../apps/desktop/lib/transfer/file_transfer_panel.dart#L10)和[队列](../apps/desktop/lib/transfer/transfer_queue_drawer.dart#L8)的导入失败。 |
| [crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs) | [FFI 测试模块](../crates/nexdesk-ffi/src/file_transfer.rs#L1674)编译失败。 |
| [apps/web/tests/files-cancel.html](../apps/web/tests/files-cancel.html) | 丢失浏览器回归用例。当前 [Web CI](../.github/workflows/checks.yml#L160)没有自动执行此页面。 |

发布前应按实际交付文件清单在干净检出中重跑构建与测试。原评审、文件传输设计文档和原型同样是工作区文件，是否一并交付可独立决定。

**延续原评审的事项**

- **跨端兼容**　核实 CLI、Pi 和 Web 支持的密码类型、传输引擎以及拒绝原因。[Web 协商响应检查](../apps/web/src/protocol.ts#L585)与[按错误文案决定重试](../apps/web/src/main.tsx#L222)仍可改为稳定错误码。先明确产品支持矩阵，再决定需要扩展的能力。
- **大文件预算**　[提交校验会全量读取文件](../crates/nexdesk-files/src/transfer.rs#L201)。按 100 MiB/s 估算，20 GiB 需要约 205 秒，超过桌面单次 120 秒和 [Web 单次 30 秒](../apps/web/src/protocol.ts#L177)的等待时间。这里是数量级估算，未做真实慢盘测量。建议按阶段记录耗时，再决定是否改为有进度的等待机制。
- **部署与维护**　多实例路由需要结合实际部署设计。原评审中的[依赖关系](project-review-2026-12-13.md#dependencies)、[大文件职责和历史文档](project-review-2026-12-13.md#section-09)仍需跟踪，例如 [m4-m5 手册](m4-m5.md)的旧名称和传输描述。无需为本轮的复现问题重写核心架构。

<a id="checks"></a>

## 6　验证记录与建议的验收顺序

### 6.1　项目已有检查

| 范围 | 本轮结果 |
| --- | --- |
| Rust Release 原生工作区 | **313 通过，0 失败，13 项由项目忽略，另过滤 1 项**。含 `nexdesk-files`、`nexdesk-ffi`、`nexdesk-store` 和 Agent。过滤的是[依赖交互桌面和 NVIDIA 4:4:4 解码的真彩切换](../apps/agent/tests/desktop_transport.rs#L942)。浏览器核心单独构建。 |
| Rust Debug 重点包 | `nexdesk-files` 16 项通过。`nexdesk-ffi` 默认 41 项通过，另单独运行了默认忽略的[本地 ICE 迟到回复测试](../crates/nexdesk-ffi/src/rpc.rs#L312)，也通过。与 Release 套件有重叠。 |
| Rust 静态检查与构建 | `cargo fmt`、Release 工作区 Clippy（警告视为错误）、Debug 和 Release Agent 与 FFI 构建通过。 |
| Flutter 默认测试 | **273 通过，5 跳过**。Dart 格式、`flutter analyze --no-pub` 通过。 |
| Flutter 接入 Release 原生库和 Agent | 选取屏幕墙、原生验证、界面和文件面板 4 个测试文件。**69 通过，3 条件跳过**，带视频和纯文件两种真实拖放通过。与默认套件有重叠，不能相加。 |
| Flutter 接入 Debug 原生库和 Agent | 重新构建后单独运行文件面板，**4 通过，0 跳过**。两种真实拖放均通过。 |
| Web 和 Pi | `npx.cmd tsc --noEmit`、`npm.cmd run lint`、`npm.cmd run format`、Vite 生产构建通过。Pi 的 `npm.cmd run check` 通过。 |
| 浏览器交互 | Chrome 本地执行刷新取消用例，得到 `PASS upload refresh cancellation`。另以受控 RPC 检查导航、拖放、旧文件选择回调、取消后再试。 |
| WebAssembly | `nexdesk-browser-core` 的 `wasm32-unknown-unknown` Release Rust 构建通过，使用本地 Zig 的 Clang 兼容工具。缺少 `wasm-bindgen` CLI，Vite 使用已有的绑定产物，未验证从零生成并打包的完整链路。 |
| 工作区规范 | `git diff --check` 通过。检查修改行和新增源码，新增 `unwrap()` 为 0。162 个桌面项目 Dart 文件中 `Icons.*` 为 0。`pubspec.yaml` 和 `pubspec.lock` 与 HEAD 一致，未新增 Flutter UI 依赖。 |

本轮主要命令如下。Windows 原生构建使用本地 CMake 和 `/await:strict`。真实桌面测试给 `NEXDESK_FILE_PANEL_TEST_AGENT` 指定对应构建产物，并将 `NEXDESK_DATA_DIR` 指向独立临时目录。

```powershell
# 在仓库根目录
cargo fmt --all -- --check
cargo clippy --release --offline --workspace --exclude nexdesk-browser-core --all-targets --locked -- -D warnings
cargo test --offline --release --workspace --exclude nexdesk-browser-core --locked --no-fail-fast -- --skip true_color_can_switch_without_reconnecting
cargo test -p nexdesk-files -p nexdesk-ffi --offline --locked --no-fail-fast
cargo test --offline --locked -p nexdesk-ffi --lib -- --ignored --exact rpc::tests::a_late_reply_does_not_interrupt_the_next_request
cargo build --release --offline --locked -p nexdesk-ffi -p nexdesk-agent
cargo build --offline --locked -p nexdesk-ffi -p nexdesk-agent
cargo build --release --locked --offline --target wasm32-unknown-unknown -p nexdesk-browser-core

# 在 apps/desktop
dart format --output=none --set-exit-if-changed lib test test_support
flutter analyze --no-pub
flutter test --no-pub --reporter expanded
# 单独验收时，$core 指向与 Agent 同一构建模式的 nexdesk_ffi.dll 绝对路径
flutter test --no-pub "--dart-define=NEXDESK_CORE_LIBRARY=$core" --concurrency=1 test/file_panel_acceptance_test.dart

# 在 apps/web
npx.cmd tsc --noEmit
npm.cmd run lint
npm.cmd run format
npm.cmd run build -- --outDir ../../target/audit2-vite

# 在 extensions/pi
npm.cmd run check
```

### 6.2　附加诊断的含义

以下数据来自与正式测试分开的定向诊断。复现用例能跑完代表观察到了相应时序，**不能计入产品回归通过数**。临时诊断文件位于本机 `target/`，清理构建缓存后可能消失。第 3、4 节已保留关键操作顺序、观察值和建议断言。

| 方法 | 可复核的结果 |
| --- | --- |
| 复用 [FFI 测试夹具](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L45)，控制宿主执行、回执与虚拟时钟 | 已覆盖却显示取消，扫描取消最终超时，只重连不清理，晚到请求重复建目录，暂停容量耗尽，实际文件名变化。 |
| 模拟旧浏览器通道失效，另对宿主执行写入序列 | 新通道未取消旧 ID，旧写入仍拒绝新 ID。未在真实公网链路上复现。 |
| 临时数据库、模拟凭据、受控的打开存储回调 | 删除后记录数 `0 → 1`，忘记后旧保存返回 `Some(true)`。 |
| Flutter 真实管理器配合模拟原生返回 | 20 项中暂停 12、失败 8、排队 0。两个并发连接请求可使第一个丢失错误原因。 |
| 专用输出线程加可控阻塞写入器 | 关键事件满载时新流等待，写入端关闭后恢复。 |

### 6.3　后续验收顺序

1. 优先用“真实文件最终内容”和“用户最后一次保存决定”作为断言，固定第 3 节的时序。将浏览器恢复用例接入自动化，保留错误回执与断线两个变体。
2. 补充无后续传输的清理、扫描阶段取消、目录写入晚到，以及同设备 12 项暂停与多设备并发提示。每个用例同时核对终态、下一操作能否执行、宿主残留状态。
3. 按实际提交清单做干净检出，补跑 Web 绑定生成。按发布平台补做 macOS、Linux、真实多会话、硬件和慢盘验证。

本轮结论覆盖上述工作区和已列场景。未实施公网压测、独立密码学审计或全平台设备矩阵验证。
