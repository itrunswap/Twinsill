# 邻窗 Twinsill（NexDesk）Step 3 后全面复核

**2026 年 12 月 13 日 · Windows x64 · `main` · HEAD `a9c52cd`**

**尚未全部修复。建议先解决下列 5 个 P1 问题再发布。** 本轮影响最直接的结果是，用户在批量传输中取消后选择“断点重试”，此前已经传完的文件又会被写一次。在“替换”策略下，目标端在两次操作之间保存的新内容被覆盖。其次，较早启动的连接仍可能重新保存用户刚刚忘记的密码。

[原项目评审](project-review-2026-12-13.md) · [Step 2 后复核](project-recheck-2026-12-13.md) · [本次证据](#priority) · [其他边界](#remaining) · [逐项对照](#matrix) · [验证与交付](#checks)

| 优先级 | 触发条件 | 本轮观察 | 证据 |
| --- | --- | --- | --- |
| [P1-1](#replay) | 批量传输中断后手动重试，或首次提交成功但回执丢失后重试 | 已完成项被写第二次，替换会覆盖后续修改，保留两份会产生副本 | FFI、实际文件、受控 RPC |
| [P1-2](#credentials) | 连接读取已存密码后，首帧到达前点击忘记或删除设备 | LAN 和设备 ID 两条路径均恢复了密码，删除的近期行也会回来 | Store 内存数据库与 FFI 目标读写接口 |
| [P1-3](#writer) | 取消 A 时提交线程尚未退出，B 很快提交 | B 报 `Limit`，C 和 D 都报 `Changed`，远端残留一个 `.part`，没有待清理 ID | Agent 与 FFI 处理代码、受控线程时序、实际文件 |
| [P1-4](#desktop) | 提交中点击取消，终态快照到达前会话移除 | Rust 保守标记结果未确认，Flutter 把取消请求直接显示成“已取消” | Rust 和 Dart 分层验证 |
| [P1-5](#web) | Web 提交成功后取消刷新，或旧宿主只回复 `Canceled` | 文件已保存仍显示“已取消。”，批量传输还会遗漏已完成数量 | Chrome、实际 React 组件、模拟 RPC |

另有两项可复现的 P2 问题，涉及[重连时漏掉清理](#cleanup)和[创建目录超时后重试](#mkdir)。第 2 节也记录了 stdout 积压、历史记录、部署和性能限制。优先级依据用户可能丢失修改、判断错误或无法继续工作来安排，未测量线上出现概率。

**范围与方法**　审查的是当前磁盘内容，含开始时已修改的 49 个跟踪文件和 9 个未跟踪文件。以原评审 12 项、后续 7 项要求和 Step 3 的 8 个修复项为主线，核对了协议、Agent、传输和存储、FFI、Flutter、Web 与 CI。本轮仅做复核。附加诊断位于忽略的 `target/` 下，使用临时源码副本、临时目录、模拟凭据及受控时钟。未编辑产品源码、正式测试或脚本，未暂存或提交。下文源码链接指向本轮工作区行号。

<a id="priority"></a>

## 1　建议优先修复的 5 个问题

<a id="replay"></a>

### P1-1　“断点重试”会重新执行已完成的写入

**批量任务实测**　选择 `first.txt` 和 `second.txt`。第一项提交到临时接收目录后暂缓原回执，点击取消，让宿主通过取消回复确认第一项已落盘。此时任务正确记录 `completed = 1`、`verified_files = 1`，第二项尚未开始。修改接收端的第一项，再调用与界面重试相同的 `Files::retry`。

| 冲突策略 | 重试后收到的结果 | 对第一项的影响 |
| --- | --- | --- |
| 替换 | 新任务显示完成 2 项，目标目录有 2 个文件 | 用户中途保存的内容被旧源文件覆盖 |
| 保留两份 | 新任务也显示完成 2 项，目标目录有 3 个文件 | 修改得以保留，但第一项多出一个副本 |

**单文件实测**　宿主提交 `x.txt`，丢弃回执，虚拟时钟前进 121 秒。任务按预期进入 `Failed / Timeout`，`commit_unconfirmed = true`。用户手动重试时，宿主对旧 ID 的清理请求已经返回 `Complete`，客户端仍然上传，最终同时存在 `x.txt` 与 `x (2).txt`。对照组未执行首次提交，重试只产生一个文件。

**原因**　[面板标为“断点重试”](../apps/desktop/lib/transfer/file_transfer_panel.dart#L312)，[普通任务调用原生 retry，路径上传重新排队](../apps/desktop/lib/transfer/transfer_center.dart#L601)。[原生重试](../crates/nexdesk-ffi/src/file_transfer.rs#L377)复制原始选择和策略，重新启动整个计划。[每次上传重新分配 ID](../crates/nexdesk-ffi/src/file_transfer.rs#L1196)，[清理旧 ID](../crates/nexdesk-ffi/src/file_transfer.rs#L615)把 `Complete` 和 `Canceled` 都当成可以移除记录的信号，丢失了对旧文件已经发布的确认。正常的[同一任务自动重连](../crates/nexdesk-ffi/src/file_transfer.rs#L1225)已有复用传输 ID 的路径，本次重复写入由用户手动重试触发。

**修复与验收**　先把“继续未完成项”和“重新传输全部”分开。对于已确认项，保留源路径、目标实际路径、文件指纹和完成状态。只对未完成项继续，恢复目录任务时沿用已创建的真实目录名。未知结果先用原 ID 核实，确认已发布就更新原记录。若目标已改变或旧宿主无法证明结果，应重新确认覆盖意图。在实现按项继续前，至少明确重试将重传全部，并在可能覆盖时提示。回归检查应断言目标内容和文件数，同时核对两种入口的提示。

<a id="credentials"></a>

### P1-2　忘记操作仍可能被首帧之前启动的连接撤销

[已存密码连接会携带记住标记](../apps/desktop/lib/lan/connection_password.dart#L29)，[桌面桥接传递该标记](../apps/desktop/lib/lan/native_desktop.dart#L332)。[连接准备阶段](../crates/nexdesk-ffi/src/desktop.rs#L748)先读取密码，等待握手、审批或首帧后才[获取写入令牌](../crates/nexdesk-ffi/src/desktop.rs#L1021)。如果期间用户已成功忘记，首帧取得的是忘记之后的序号，旧密码仍在本次连接的内存中，[写库时检查](../crates/nexdesk-store/src/lib.rs#L383)会认为这次保存有效。

在内存数据库用模拟密码依次执行保存、读取、忘记或删除、按首帧时点取令牌、写回，使用 LAN 地址和带 `origin` 的设备 ID 各跑两组。每次忘记后均先确认密码不可读，再放行保存。

| 操作 | 忘记后近期行数 | 按当前时点取令牌并写回后 | 对照组在读取前取得令牌 |
| --- | --- | --- | --- |
| 仅忘记密码 | 1 | 行数 1，密码再次可读 | 旧保存被拒绝 |
| 删除近期设备 | 0 | 行数 1，密码再次可读 | 旧保存被拒绝 |

[现有测试](../crates/nexdesk-ffi/src/desktop.rs#L1867)覆盖了首帧已经排入写库任务、用户随后忘记、旧任务最后执行的顺序。该顺序通过。当前实现也符合 Step 3 要求的首帧取令牌时点，但保护区间起点过晚。

**同一目标两次保存**　[序号只在忘记成功时递增](../crates/nexdesk-store/src/lib.rs#L394)。在两次保存之间没有忘记操作时，两个令牌相同。分别给两个连接传入不同模拟密码，先执行较新保存、后执行较旧保存，LAN 和设备 ID 的最终值都来自较旧连接。这是独立的顺序问题。是否要求“最后发起的有效保存优先”需明确，单次 SQLite 事务已能保证表间原子性。

**修复与验收**　在接受本次连接意图时取得令牌，最迟在第一次读取已存凭据前捕获，并贯穿重连和首帧回调。保留锁内检查、事务提交后发布忘记序号以及按存储位置和目标隔离的设计。对显式保存另行记录顺序，防止较早的成功回调覆盖较新的保存。增加首帧前忘记和删除、两次保存逆序、忘记事务回滚、用户主动重新保存、不同来源的同号设备互不影响等用例。当前序号在进程内，跨进程共享同一库的场景未验证。

<a id="writer"></a>

### P1-3　取消后紧接着提交下一项，同会话后续上传可能一直失败

将当前 Agent 文件服务与 FFI 通过内存 RPC 通道连接，使用真实临时目录。只在临时副本中延迟 A 的提交工作线程，模拟它已接到任务但尚未执行的调度顺序。保留 Agent 请求分派、存储、取消和响应分支。另直接注入一次 `Commit → Limit`，对照出相同的写入残留。

1. A 已经打开目标并传完数据。发出 `Commit(A)` 后暂缓工作线程，客户端取消 A，收到 `Canceled`。
2. B 的 `WriteOpen` 和文件块均被接受。B 提交时，Agent 尚未收回 A 的提交线程，返回 `Limit`。
3. 放行 A，等旧线程退出，随后启动 C 和 D。两次均返回 `Changed`。检查临时目录，仍有 B 留下的一个 `.part`，FFI 待清理集合为空。

**两层状态分离**　[取消清理 TransferStore](../crates/nexdesk-files/src/transfer.rs#L492)后，[新写入可以打开](../crates/nexdesk-files/src/transfer.rs#L559)。Agent 还保留独立的 `committing`，直到[收到原工作线程结果](../apps/agent/src/file_service.rs#L274)才清除。在此之前，[第二次 Commit 被直接拒绝](../apps/agent/src/file_service.rs#L313)，未进入取走写入句柄的逻辑。[FFI 收到提交错误](../crates/nexdesk-ffi/src/file_transfer.rs#L1230)时只登记超时、断线和无效回复。`Limit` 直接退出，B 的写入句柄没有释放。下一个 ID 在[匹配已有写入目标](../crates/nexdesk-files/src/transfer.rs#L567)时被拒绝，即使 A 早已退出也一样。

**修复与验收**　客户端对会保留写入句柄的错误必须执行按 ID 清理，清理未获确认就保留待处理记录。宿主需要协调“允许打开新写入”和“允许提交”两个判断，确保不会接收一个必然被拒绝提交且无法收尾的写入。对旧线程使用独立身份校验，避免它退出时误清新任务。建议把上述 A 到 D 的时序加入正式集成测试，确保 B 能完成或可安全重试，C 和 D 正常完成，临时文件为零。

<a id="desktop"></a>

### P1-4　桌面端仍会把未确认的提交展示为已取消

**Rust 层实验**　`Replace` 已用新内容替换旧文件，原回执被暂缓。快照是 `transferring` 且 `commit_unconfirmed = true`。收到取消请求后，在任一回执返回前调用[会话收尾](../crates/nexdesk-ffi/src/file_transfer.rs#L659)，结果是 `Failed / Disconnected`，未确认标记为真。检查文件确实已被替换。这个原生结果符合当前证据。

**Flutter 层实验**　把同形快照喂给实际 `TransferCenter.withTransport`，让取消命令被接收，在下一张终态快照到达前移除最后一个会话所有者。上传和下载均得到下列状态，任务仍在总队列中。

`phase=canceled · error=disconnected · commitUnconfirmed=true · terminal=true`

[会话移除](../apps/desktop/lib/transfer/transfer_center.dart#L236)会调用 [`_fail`](../apps/desktop/lib/transfer/transfer_center.dart#L543)，只按 `canceling` 决定是否已取消。[队列抽屉](../apps/desktop/lib/transfer/transfer_queue_drawer.dart#L121)仅在失败的上传上显示核对提示。即便 Rust 失败快照已到，独立文件窗口的[任务列表](../apps/desktop/lib/transfer/file_transfer_panel.dart#L234)和[日志](../apps/desktop/lib/transfer/file_transfer_deck_screen.dart#L102)也只显示普通失败或取消，面板仍提供“断点重试”。[历史结构](../crates/nexdesk-store/src/transfer_history.rs#L10)未保留结果未确认标志。

**证据范围**　两层分别复现了输入和输出。没有在同一场真实网络故障中同时录制原生快照和 Flutter 界面。普通网络短断且会话仍保留时，不一定触发移除分支。

**修复与验收**　区分“已请求取消”和“已确认撤销”。本地尚未提交给原生层的排队任务可立即取消，已交给原生的任务应优先使用最终快照。无法取到终态时保留断开和结果未确认，按方向提示核对本机或远端目录。任务列表、抽屉、日志、历史和重试入口应共享判断。覆盖取消后立即关闭会话、两个快照间断开、已收到完成确认及纯排队取消。

<a id="web"></a>

### P1-5　Web 在提交后取消仍会误报，旧宿主兼容也有缺口

在本机 Chrome 加载当前 React 文件组件，使用真实浏览器拖放事件、空文件和浏览器哈希模块。模拟 `session.files.request` 控制提交、取消与目录刷新的返回时点。下表“已保存”由模拟宿主记录，未连接真实旧版本宿主。

| 受控场景 | 界面实际输出 | 判断 |
| --- | --- | --- |
| `Commit` 已返回 `Complete`，后续 `List` 卡住，此时点取消 | 已取消。 | 取消的是刷新，已保存事实丢失 |
| 批量第一项已保存，第二项在 `WriteOpen` 时取消 | 已取消。 | 缺少第一项完成的信息 |
| 宿主已保存，原回执暂缓，旧宿主对取消一律回复 `Canceled` | 已取消。 | 旧协议无法证明已撤销 |
| 相同顺序，新宿主对取消回复 `Complete` | 文件已保存到远端，请刷新目录核对。 | 正确 |
| 提交和清理回执都无法取得 | 上传结果尚未确认，请核对远端目录后再重试。 | 正确，待清理集合保留 1 个 ID |

**原因**　[上传和完成后的刷新共用取消信号](../apps/web/src/files.tsx#L581)。[刷新捕获错误](../apps/web/src/files.tsx#L515)时会先抛出取消异常，随后[统一显示“已取消。”](../apps/web/src/files.tsx#L447)。[已有浏览器用例](../apps/web/tests/files-cancel.html#L54)明确要求刷新取消后出现该文案，即使目录已经创建。因此测试通过只能证明刷新可中止、按钮可再次使用。

另一条路径是 [`cancelWriter`](../apps/web/src/files.tsx#L254) 将 `canceled` 与 `complete` 都视为清理结束。[提交的异常处理](../apps/web/src/files.tsx#L337)只有在未收到任何有效结果时才提示未确认。桌面协议已有[独立的回执能力标记](../crates/nexdesk-session/src/lan.rs#L123)，[Rust 只信任声明了能力的宿主](../crates/nexdesk-ffi/src/file_transfer.rs#L1340)。Web 当前没有同等判断。

**修复与验收**　将文件提交结果、批次已保存数量和刷新进度分开。取消刷新时显示“文件已保存，已停止刷新”，批量中途取消显示已完成数量。未协商可靠取消回执时，提交发出后的普通 `Canceled` 应按未确认处理。保留清理的独立超时和恢复同一会话时先清理再上传的机制。同步更新现有浏览器断言，覆盖上表五种顺序。

<a id="remaining"></a>

## 2　仍可复现的边界与长期事项

<a id="cleanup"></a>

### P2-1　重连比登记待清理 ID 更早时，空闲连接会漏掉一次清理

现有[重连后无需新上传即可清理的测试](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L404)通过。该用例先等取消终态，再安装新通道。本轮反转了顺序。

1. 写入已打开，拦住 `Commit` 和随后发出的 `Cancel`，均不让它们到达存储层，模拟请求丢失。
2. 丢弃旧通道，在旧任务处理断开前安装新通道。此时待清理集合为空。
3. 等任务失败，集合中已有旧 ID。推进 60 秒虚拟时间，新通道没有收到清理请求，目录仍有 1 个临时文件。主动调用同一个清理函数并确认应答后，数量降为 0。

[安装通道时只检查一次集合](../crates/nexdesk-ffi/src/collaboration.rs#L290)，[提交结果不明时可能稍后才登记](../crates/nexdesk-ffi/src/file_transfer.rs#L1232)。[登记动作](../crates/nexdesk-ffi/src/file_transfer.rs#L1579)本身不唤醒清理。连接始终可用、提交超时的对照实验也观察到待清理 ID 留在集合中。下一次[远端修改](../crates/nexdesk-ffi/src/file_transfer.rs#L504)或传输仍会尝试补偿，因此和 P1-3 的“没有任何待清理记录”影响不同。

**建议**　安装通道和新增待清理 ID 两个事件都能唤醒同一个清理任务。合并重复唤醒，待当前传输释放槽位再执行。避免持有传输槽位时同步等待再次获取该槽位。失败应限制重试频率，确认 `Complete` 时将真实结果回传给原任务。

<a id="mkdir"></a>

### P2-2　目录操作超时后手动重试仍能产生副本

本轮重跑了上次报告中的实验。首次请求创建 `reports`，对请求延迟 16 秒，调用方得到 `Timeout`。随后让宿主执行该请求，再用“保留两份”重新创建，返回 `reports (2)`，真实临时目录中共两个目录。

[命令入队即计时](../crates/nexdesk-ffi/src/collaboration.rs#L815)和[分发前检查过期](../crates/nexdesk-ffi/src/collaboration.rs#L357)已解决排队后迟发的问题。已发出的写请求仍可能在本端超时后落地。[手动创建分配新 ID](../crates/nexdesk-ffi/src/file_transfer.rs#L463)，[宿主只为相同 ID 回放原目录名](../crates/nexdesk-files/src/transfer.rs#L529)。上轮报告中的此项未列入 Step 3 八项实现任务。

**建议**　写操作超时要提示结果不确定，先刷新目标目录，区分“重试上次操作”和“再创建一份”。在同一会话并且操作参数未变时，允许前者沿用原操作 ID。两次独立创建仍应得到两份。重命名和删除也应分别核对源、目标当前状态，未对它们作重复执行的实测断言。

### 2.3　运行和维护边界

| 项目 | 证据与影响 | 建议 |
| --- | --- | --- |
| Agent 事件积压，已做阻塞输出实验 | [独立线程写 stdout](../apps/agent/src/desktop_host/events.rs#L31)，[进度丢弃且保留关键事件空间](../apps/agent/src/desktop_host/events.rs#L58)。让写入端停止消费，投递 257 个打开或完成事件后，[`ready()`](../apps/agent/src/desktop_host/events.rs#L116) 在 80 ms 观察窗内未返回，关闭写端后可恢复。[新文件流入口](../apps/agent/src/file_service.rs#L290)等待期间，同一接收循环无法取后续请求。此时 Tokio 线程本身仍然可调度。 | 明确长期不读时可接受的等待和退出策略。观察积压数量、最久等待和取消延迟。[队列满时串接异步发送](../apps/agent/src/desktop_host/events.rs#L86)也意味着通道容量不能代表全部等待任务的上限。 |
| 历史记录可追溯性，静态审查 | [设备展示名按来源查询](../crates/nexdesk-ffi/src/desktop.rs#L227)，但[设备 ID 忽略来源](../crates/nexdesk-ffi/src/desktop.rs#L220)。[历史记录](../crates/nexdesk-ffi/src/file_transfer.rs#L293)也未存已确认子项、提交不确定性，失败时大小取计划大小。[异步保存](../crates/nexdesk-ffi/src/file_transfer.rs#L849)打开库或写入失败时没有可供用户判断的记录。 | 对有多目录服务或审计要求的环境，保存来源、实际完成量和未知结果。区分传输成功与历史保存失败。 |
| 慢盘和大文件，估算 | [提交需重读文件核对 SHA-256 并同步落盘](../crates/nexdesk-files/src/transfer.rs#L201)。按持续 100 MiB/s 估算，仅重读 20 GiB 约 205 秒，超过[桌面 120 秒](../crates/nexdesk-ffi/src/file_transfer.rs#L33)和 [Web 30 秒](../apps/web/src/protocol.ts#L181)的单次请求预算。 | 先记录打开、哈希、同步和等待回执各阶段耗时，再设计有进度的长操作等待机制。本轮没有测量真实慢盘吞吐。 |
| 跨端接入 C1，静态审查 | [CLI 默认引擎](../apps/cli/src/main.rs#L108)和[六位接入码](../apps/cli/src/main.rs#L174)、[Pi 经 CLI 连接](../extensions/pi/index.ts#L110)、[Web 六位限制](../apps/web/src/main.tsx#L365)仍在。Web 仍有[依靠提示字符串判断是否重试](../apps/web/src/main.tsx#L232)的代码。 | 发布前明确各客户端支持的凭据和引擎组合，逐渐使用稳定的错误码。是否扩展能力属于产品决策。 |
| 信令多实例 A2，静态审查 | [设备和路由表在进程内](../apps/signaling/src/main.rs#L85)，[默认在线和路由上限](../apps/signaling/src/main.rs#L56)为 1,024 和 512。没有做跨实例路由测试。 | 现有单实例部署可按容量运行。水平扩展前明确设备归属、请求转发、断线切换和容量告警。 |

<a id="matrix"></a>

## 3　原评审及历次修复逐项核对

“通过”只针对表中给出的操作顺序和证据。本轮在原用例前后增加了时序变化，同一功能可以在原场景通过的同时仍有待修问题。不同轮次的条目有重叠，不能相加作为独立缺陷总数。

### 3.1　原评审 12 项

| 编号 | 复核结论 | 代码或验证证据 |
| --- | --- | --- |
| R1 工具误删 | 已恢复 | `tools/` 中 17 个跟踪文件均存在，与 HEAD 一致。新增未跟踪文件的交付注意事项见第 4 节。 |
| F1 管理 RPC 超时 | 时间预算已对齐，已发出的操作仍待核对 | [Flutter 18 秒](../apps/desktop/lib/lan/native_collaboration.dart#L178)，[元数据 15 秒，其余传输请求 120 秒](../crates/nexdesk-ffi/src/file_transfer.rs#L1744)，[队列过期测试](../crates/nexdesk-ffi/src/collaboration.rs#L948)通过。晚到写入见 [P2-2](#mkdir)。 |
| F2 Web 旧路径上传 | 原场景通过 | [导航版本和任务归属](../apps/web/src/files.tsx#L483)、[提交前复查](../apps/web/src/files.tsx#L558)。Chrome 中先后打开 left、right，让 right 先返回。切换同一事件循环内拖放和在途拖放均未写入，最终唯一写入路径为 `right/file.txt`。 |
| S1 密文与近期表 | 单次事务已修复 | [LAN 保存](../crates/nexdesk-store/src/lib.rs#L694)与[忘记](../crates/nexdesk-store/src/lib.rs#L769)、[ID 保存](../crates/nexdesk-store/src/directory.rs#L134)与[忘记](../crates/nexdesk-store/src/directory.rs#L192)使用同一凭据锁与立即事务。[故障注入回滚](../crates/nexdesk-store/src/lib.rs#L142)通过。多次操作顺序见 [P1-2](#credentials)。 |
| F3 大目录单传 | 通过 | [本地 stat](../crates/nexdesk-files/src/root.rs#L324)与[按宿主能力选择 Stat 或分页](../crates/nexdesk-ffi/src/file_transfer.rs#L1027)。[4,097 项中单选 2 字节文件、双向传输、超限子树](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L446)和[旧宿主第 65 页](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L506)通过。旧宿主仍受[目录枚举上限](../crates/nexdesk-files/src/root.rs#L24)约束。 |
| F4 暂停和排队取消 | 原场景通过 | [等待时监听控制动作、暂停释放槽位](../crates/nexdesk-ffi/src/file_transfer.rs#L928)，[排队立即取消](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L525)与[暂停后继续上传](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L699)通过。提交阶段另见 [P1-3](#writer)。 |
| F5 跳过误报成功 | 通过 | [Rust 终态](../crates/nexdesk-ffi/src/file_transfer.rs#L231)、[计数](../crates/nexdesk-ffi/src/file_transfer.rs#L1005)、[桌面文案](../apps/desktop/lib/transfer/transfer_center.dart#L53)、[历史徽章](../apps/desktop/lib/transfer/transfer_history.dart#L184)一致。全跳过、部分跳过、零字节文件、跳过目录子树有测试。 |
| T1 真实拖放卡住 | 原场景通过 | [夹具持续消费 stdout](../apps/desktop/test/file_panel_acceptance_test.dart#L185)，Debug 和 Release 均实际执行带视频和纯文件两种拖放。关键事件塞满的情况见第 2.3 节。 |
| C1 多端接入差异 | 保留 | 见第 2.3 节。未扩展 CLI、Pi、Web 的接入能力。 |
| C2 原生池容量 | 数值和调用提示通过 | [原生上限 32](../crates/nexdesk-ffi/src/preview.rs#L26)与[屏幕墙 16](../apps/desktop/lib/wall/wall_controller.dart#L23)和[文件会话 16](../apps/desktop/lib/transfer/file_session_manager.dart#L38)对齐。[分配和回收测试](../crates/nexdesk-ffi/src/preview.rs#L915)通过，未实测 32 路同时运行。 |
| A1 单线程存储阻塞 | 指定路径已迁移 | [会话记录](../crates/nexdesk-ffi/src/desktop.rs#L820)、[首帧保存](../crates/nexdesk-ffi/src/desktop.rs#L835)、[准备连接](../crates/nexdesk-ffi/src/desktop.rs#L874)走阻塞线程池。[模拟慢存储](../crates/nexdesk-ffi/src/desktop.rs#L1930)通过，未测真实磁盘高负载延迟。 |
| A2 多实例路由 | 保留 | 见第 2.3 节。单进程状态仍决定寻址边界。 |

### 3.2　Step 1 和 Step 2 后的七项补充要求

| 项目 | 本次结论 |
| --- | --- |
| 1　断线取消上传、下载取消 | [断线取消后再上传](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L550)、[清理失败保留未确认 ID](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L634)、[下载不重放共享读句柄 0](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L672)均通过。仍需处理 [P1-3](#writer) 和 [P2-1](#cleanup)。 |
| 2　宿主中止与 Suspend | [宿主存储判断](../crates/nexdesk-files/src/transfer.rs#L410)和[Agent 判断](../apps/agent/src/file_service.rs#L135)均涵盖已中止的非零 ID。原测试通过。 |
| 3　暂停时本地改名 | [仍有非终态任务时限制目录改名](../crates/nexdesk-ffi/src/file_transfer.rs#L526)，普通文件修改和后续上传用例通过。 |
| 4　跳过日志和重试耗时 | [独立窗口日志](../apps/desktop/lib/transfer/file_transfer_deck_screen.dart#L102)区分全跳过和部分跳过，[重置重试计数](../apps/desktop/lib/transfer/transfer_center.dart#L609)生效。重试的写入范围另见 [P1-1](#replay)。 |
| 5　失败提示 | [原生池满提示](../apps/desktop/lib/transfer/file_session_manager.dart#L126)、[调用侧接收独立结果](../apps/desktop/lib/ui/app_shell.dart#L1167)已实现，单次和并发回归通过。 |
| 6　Web 刷新取消 | [已有页面](../apps/web/tests/files-cancel.html)通过，刷新可停、控件可用。已保存内容的提示仍需修正，见 [P1-5](#web)。 |
| 7　验证 | 已执行可用的本地检查与原生验收，范围见第 4 节。 |

### 3.3　Step 3 八项要求

| Step 3 原编号 | 本次判断 | 证据与剩余问题 |
| --- | --- | --- |
| P1-1　提交与取消 | 指定 Rust 场景通过，跨层仍有问题 | [宿主发布与取消共用锁](../crates/nexdesk-files/src/transfer.rs#L360)，[取消可回放已发布名](../crates/nexdesk-files/src/transfer.rs#L492)。[提交和取消双回执](../crates/nexdesk-ffi/src/file_transfer.rs#L1298)、[下载本地发布](../crates/nexdesk-ffi/src/file_transfer.rs#L1432)、[迟到取消和批次停止](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L142)通过。手动重试、拒绝提交和界面断开另见第 1 节。 |
| P1-2　首帧异步写入 | 已入队旧保存被挡住 | [目标隔离及回滚测试](../crates/nexdesk-store/src/lib.rs#L65)通过。首帧前忘记与保存逆序未覆盖。 |
| P1-3　Web 恢复清理 | 指定顺序通过 | [同一次连接尝试持有集合](../apps/web/src/main.tsx#L150)，[下次打开前先清理](../apps/web/src/files.tsx#L290)。[恢复测试](../apps/web/tests/files-resume.html)验证失败清理不能放行新写入。旧宿主提交语义见 [P1-5](#web)。 |
| P2-1　重连自动清理 | 先登记后重连通过 | [新通道触发清理](../crates/nexdesk-ffi/src/collaboration.rs#L290)。顺序反转有缺口，见 [P2-1](#cleanup)。 |
| P2-2　扫描取消 | 通过 | [只读计划整体可取消](../crates/nexdesk-ffi/src/file_transfer.rs#L959)，[Stat 和旧分页挂起时释放槽位](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L382)通过。 |
| P2-4　12 项暂停 | 通过 | [按 viewer 计算原生占用](../apps/desktop/lib/transfer/transfer_center.dart#L487)，[20 项中 12 暂停、8 排队，取消一项放行一个，另一设备继续](../apps/desktop/test/transfer_center_test.dart#L10)通过。 |
| P2-5　并发打开文件连接 | 通过 | [每次调用返回独立结果](../apps/desktop/lib/transfer/file_session_manager.dart#L87)，[第 17 个请求与复用第 1 个并发测试](../apps/desktop/test/file_transfer_deck_test.dart#L431)通过。 |
| P2-6　保留两份后显示真实文件名 | 通过 | [以最终文件名更新单项标签](../crates/nexdesk-ffi/src/file_transfer.rs#L1017)，[单项双向快照和历史](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L353)验证 `data (2).txt`，[Flutter 采用新标签](../apps/desktop/lib/transfer/transfer_center.dart#L299)。 |

<a id="checks"></a>

## 4　验证、交付与下一轮验收

### 4.1　项目正式检查

| 范围 | 结果 |
| --- | --- |
| Rust 原生 Release 工作区 | **327 通过，0 失败，13 忽略，另过滤 1 项**。排除单独构建的浏览器核心。过滤项是[要求交互桌面和 NVIDIA 真彩路径的切换测试](../apps/agent/tests/desktop_transport.rs#L942)。忽略项涉及本地 ICE、媒体编解码、交互桌面、PTY 等。 |
| Rust Debug 重点测试 | 三个包 **99 通过**，其中 `nexdesk-files` 17、`nexdesk-store` 30、`nexdesk-ffi` 52。另单独运行通常忽略的 FFI 本地 ICE 迟到回执测试 1 项、Agent 文件服务 8 项、会话文件能力 2 项，均通过。各套件存在重叠。 |
| Rust 静态检查和构建 | `cargo fmt`、Release 工作区 Clippy（警告视为错误）、Agent 与 FFI 的 Debug 和 Release 构建均通过。 |
| Flutter 默认测试 | **275 通过，5 跳过**。`flutter analyze --no-pub` 无问题，Dart 格式检查 162 文件无需修改。 |
| Flutter 真实原生验收 | 重新构建后，Release 选跑屏幕墙、原生验证、界面和文件面板 4 个测试文件，**69 通过，3 条件跳过**。Debug 单跑文件面板 **4 通过，0 跳过**。两种构建中的真实拖放均覆盖带视频和纯文件变体。此处与默认测试有重叠，不能直接累加。 |
| Web 与 Pi | TypeScript、ESLint、Prettier、两份 HTML 格式、Vite 生产构建、Pi `npm.cmd run check` 均通过。Chrome 实际执行 `files-cancel.html` 和 `files-resume.html` 均通过。浏览器页面使用模拟文件 RPC，未接入真实旧版宿主。 |
| WebAssembly | `nexdesk-browser-core` 的 `wasm32-unknown-unknown` Release 构建通过。环境缺少 `wasm-bindgen` CLI，浏览器测试和 Vite 使用已有绑定。未验证从零生成绑定并打包的完整链路。 |
| 工作区规范 | `git diff --check` 通过。跟踪变更和新增源码中新增 `unwrap()` 为 0。162 个 Dart 文件中 Material `Icons.*` 引用为 0。`pubspec.yaml`、`pubspec.lock` 和 17 个工具脚本均与 HEAD 一致。 |

**附加诊断**　9 项临时 Rust 诊断连续执行 3 轮，忽略随机临时文件名后 18 条观测一致。Flutter 另做 1 项上传和下载会话移除诊断。Chrome 在两份正式页面之外运行了提交取消、批次、旧宿主与目录导航实验。诊断可正常执行仅说明受控顺序得到了观测结果，发现的异常仍待修复。以上数字均未计入正式套件。未做公网劣化压测、跨操作系统与移动端真机验收、全量硬件覆盖、32 路同时编解码或独立安全审计。

### 4.2　主要复核命令

原生构建使用本地 CMake 和 MSVC `/await:strict`。以下省略本机工具路径。真实验收使用与构建模式匹配的 DLL、Agent 可执行文件和独立临时数据目录，启用 `NEXDESK_REQUIRE_NATIVE_TEST=1`。Web 构建输出到 `target/` 下的独立目录。

```powershell
# 仓库根目录
cargo fmt --all -- --check
cargo clippy --release --offline --workspace --exclude nexdesk-browser-core --all-targets --locked -- -D warnings
cargo test --offline --release --workspace --exclude nexdesk-browser-core --locked --no-fail-fast -- --skip true_color_can_switch_without_reconnecting
cargo test --offline --locked -p nexdesk-files -p nexdesk-store -p nexdesk-ffi --no-fail-fast
cargo test --offline --locked -p nexdesk-ffi --lib -- --ignored --exact rpc::tests::a_late_reply_does_not_interrupt_the_next_request
cargo test --offline --locked -p nexdesk-agent --bin twinsill-agent file_service::tests
cargo build --offline --locked -p nexdesk-ffi -p nexdesk-agent
cargo build --release --offline --locked -p nexdesk-ffi -p nexdesk-agent
cargo build --release --offline --locked --target wasm32-unknown-unknown -p nexdesk-browser-core
git diff --check
git status --short -- tools/

# apps/desktop
dart format --output=none --set-exit-if-changed lib test test_support
flutter analyze --no-pub
flutter test --no-pub --reporter expanded
# 真实验收前设置 NEXDESK_FILE_PANEL_TEST_AGENT、NEXDESK_DATA_DIR，$core 为对应 DLL 绝对路径
flutter test --no-pub "--dart-define=NEXDESK_CORE_LIBRARY=$core" --concurrency=1 test/file_panel_acceptance_test.dart

# apps/web
npx.cmd tsc --noEmit
npm.cmd run lint
npm.cmd run format
npm.cmd run build -- --outDir ../../target/post3-vite

# extensions/pi
npm.cmd run check
```

### 4.3　交付完整性

工作区磁盘上已有以下 5 个未跟踪的代码或测试文件。本轮保留原状态。只交付跟踪文件的差异会遗漏它们。

| 文件 | 若漏交 |
| --- | --- |
| [events.rs](../apps/agent/src/desktop_host/events.rs) | [Agent 声明](../apps/agent/src/desktop_host.rs#L42)找不到模块 |
| [transfer_result_badge.dart](../apps/desktop/lib/transfer/transfer_result_badge.dart) | [文件面板](../apps/desktop/lib/transfer/file_transfer_panel.dart#L10)和[队列抽屉](../apps/desktop/lib/transfer/transfer_queue_drawer.dart#L8)无法解析导入 |
| [reliability_tests.rs](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs) | [FFI 测试模块](../crates/nexdesk-ffi/src/file_transfer.rs#L1867)无法编译 |
| [files-cancel.html](../apps/web/tests/files-cancel.html)、[files-resume.html](../apps/web/tests/files-resume.html) | 刷新取消与会话恢复两个浏览器回归用例缺失 |

[Web CI](../.github/workflows/checks.yml#L160)目前构建并检查格式和静态规则，未自动打开这两个页面。建议把浏览器交互断言纳入 CI，并在统一审阅后用实际准备交付的文件清单做一次干净构建。原评审、上次复核、本报告及原有传输设计和原型也属于未跟踪文档。

### 4.4　建议的修复与验收顺序

1. **先防止二次写入和密码恢复。** 固定两项批量任务中途修改目标、旧 ID 回放完成、首帧前忘记或删除、两次保存逆序等测试。验收看最终文件字节、目录条数、密文是否可读和近期设备是否存在。
2. **再修复写入句柄生命周期。** 将 A 取消、B 快速提交、C 和 D 继续上传以及“先安装通道、后登记清理”纳入可控时序测试。验收时不应依赖用户重启会话或再次传输来清理。
3. **统一结果表达。** Rust、Flutter 与 Web 明确区分真实完成、确认取消、部分已保存和结果待核对。测试同时检查存储结果、用户可见文案与重试操作，覆盖新旧宿主和会话移除。
4. **最后验证目录幂等、事件积压和交付清单。** 替换、保留两份和跳过三种策略分别验收。对需要交互桌面、特定编解码器或完整 WASM 工具链的路径，在具备相应条件的环境补测。
