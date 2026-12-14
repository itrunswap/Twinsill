# Twinsill 项目深度复核与剩余风险（Step 4 后）

2026-12-13 · Windows 本地工作区 · `main` · 基线 `a9c52cd`（Release Twinsill 1.0.0）

以当日未提交的工作区为准。重点追踪用户操作、会话、文件系统、SQLite 和界面回执。旧评审用于确定回归范围，行号按本轮实际文件定位。本次只新增报告，临时诊断材料位于 Git 忽略的 `target/` 下。

[结论](#summary) · [四项优先修复](#p1) · [六项次优先修复](#p2) · [架构与业务](#architecture) · [历史修复核对](#matrix) · [性能、存储与发布](#limits) · [代码规范](#engineering) · [验证记录](#evidence) · [实施顺序](#plan)

<a id="summary"></a>

## 1　审查结论

**仍有问题。优先处理文件夹内容不完整仍报成功、重试时实际写入范围变化。** 第一项已通过真实 Agent、Release 动态库、Flutter 拖放界面及目录比对确认。第二项在真实文件系统与生产传输逻辑上复现。用户若依赖绿色提示删除源目录，可能失去唯一副本。实验没有动用户数据，也没有观察到程序主动删除源文件。

Step 4 的六组指定场景均有对应实现和通过的回归用例，单文件提交、取消、写入线程退出及同进程凭据顺序比旧版更可靠。新发现主要围绕四个问题。哪些内容属于本次任务？重试依据的是哪一份计划？迟到的结果还有权改变当前界面吗？历史记录能否解释实际写入？

本轮按业务后果归并为 4 组 P1 和 6 组 P2。建议在下次发布前处理 P1，按触发范围和产品支持边界安排 P2。编号只在本文有效。性能估算、兼容差异、交付前提和待验证项另列。

| 优先级 | 发现 | 证据 | 用户影响 |
| --- | --- | --- | --- |
| [P1-1](#omission) | 递归传输漏掉普通文件，仍显示已校验 | Windows 真实 Agent 上传及双向 Rust 实验 | 不完整副本看起来已收齐 |
| [P1-2](#manifest) | 重试把新目录与旧完成记录混用 | 临时目录、真实读写、受控 RPC | 覆盖新出现的同名目标、计数矛盾或剩余项停传 |
| [P1-3](#late) | 会话关闭后回执重新占用发送名额 | Flutter 真实队列和可控异步回执 | 三个失效会话能阻塞第四台设备的拖放发送 |
| [P1-4](#download) | Web 下载未区分已保存、部分保存、空目录和取消 | Chrome 真实组件、模拟文件句柄 | 保存后报取消，空目录误报已校验 |
| [P2-1](#clear) | “清空已完成”能清掉失败项及待重试依据 | Flutter 队列与 Rust 清理分别复现 | 丢失原任务，重试返回 `Missing` |
| [P2-2](#unknown) | 排队重试、旧端核对与历史未完整保留上次提交状态 | Rust 受控回执与界面代码 | 已落盘仍可能只剩“已取消”或反复核对失败 |
| [P2-3](#origin) | 多进程共用同一数据目录时，较早回调可恢复已删除的近期设备 | 两个进程共用临时 SQLite 库 | 列表重新出现已移除的记录 |
| [P2-4](#display) | Web 切换显示器后仍可应用前一块屏幕的选项 | Chrome 工作区组件、模拟会话 | 为 B 发出来自 A 的分辨率请求 |
| [P2-5](#draft) | Web 输入法文本可重复提交，旧回执清空新草稿 | 同一 Chrome 组件实验 | 丢失未发送文字，可能重复发出请求 |
| [P2-6](#mkdir) | 保留两份建目录超时后再试可创建副本 | Tokio 虚拟时间、真实目录 | 出现 `reports` 与 `reports (2)` 两个目录 |

**交付前还应核对五个未跟踪源码和测试文件。** 只发送跟踪文件的差异会漏掉它们。[清单](#delivery)列出了具体路径。本轮没有暂存、提交或还原文件。

<a id="p1"></a>

## 2　四项建议优先修复的问题

<a id="omission"></a>

### P1-1　目录只复制了一部分，界面仍显示“已完成 · SHA-256 已校验”

**最短复现**

1. 在 Windows 测试目录中建一个文件夹，放入 `visible.txt` 和另一个文件。后者的文件名是 86 个“中”加 `.txt`，总长 90 个字符，UTF-8 编码 262 字节。两者都能由本机文件系统正常创建和读取。
2. 接收端预建同名空目录。通过文件面板拖动整个源文件夹，选择“替换同名文件，合并同名目录”，等待任务结束。
3. 对比源和目标的完整文件清单，再检查任务快照及界面。只检查任务终态会漏掉这个问题。

| 实验 | 源文件 | 目标文件 | 实测结果 |
| --- | ---: | ---: | --- |
| Release 远控连接派生独立文件连接，关闭原远控后上传 | 2 | 1 | `complete`，`skipped=0`，`verified_files=1`，界面显示 SHA-256 已校验 |
| Release 直接建立纯文件连接后上传 | 2 | 1 | 同上 |
| Rust 受控上传与下载，分别使用 `KeepBoth` | 各 2 | 各 1 | 两次均 `Complete`，`items=2` 对应目录与可见文件，均漏掉长名称文件 |

**根因**　[名称规则](../crates/nexdesk-files/src/root.rs#L49)将单段路径限制在 255 个 UTF-8 字节。[目录分页](../crates/nexdesk-files/src/root.rs#L362)遇到无法转换的名称、未通过命名规则的条目或元数据获取失败时直接继续。[递归计划](../crates/nexdesk-ffi/src/file_transfer.rs#L1254)依赖同一分页结果，无法知道哪些文件从未进入计划。[任务终态](../crates/nexdesk-ffi/src/file_transfer.rs#L258)只能统计计划内的结果。[Flutter 校验标记](../apps/desktop/lib/transfer/transfer_center.dart#L54)在成功、零跳过、至少一个文件已验证时点亮，[徽章](../apps/desktop/lib/transfer/transfer_result_badge.dart#L18)显示绿色。

实际验证通过的是 `visible.txt` 的内容。缺失的是源目录与传输清单的一致性检查。直接选择单个非法名称会进入校验错误路径，递归枚举却可能让它消失。

**建议**　区分用于展示的目录页和用于复制的完整清单。保留不跟随链接、限制重解析点、保护临时文件及路径合法性约束。普通文件无法表示或读取时，在复制前明确报错，或返回有原因的遗漏计数并标为部分完成。协议新增字段需提供默认值，处理旧宿主不能证明完整性的情况。分页时避免重复统计。避免向客户端暴露内部暂存文件名。

**验收**　对上传、下载、拖放和目录嵌套分别比较文件集合、长度和内容。覆盖 255 与 256 字节边界、混合语言、普通文件与不支持项并存、全部不可复制、遍历中条目消失。保留现有[短别名防护](../crates/nexdesk-files/src/root.rs#L561)和[重定向、常规文件检查](../crates/nexdesk-files/src/root.rs#L590)。只有所有应复制项都已核对时才允许整体绿色完成。

<a id="manifest"></a>

### P1-2　断点重试重新定义任务范围，替换模式下可能覆盖新出现的同名目标

[重试入口](../crates/nexdesk-ffi/src/file_transfer.rs#L427)复用原始选择与 [ResumeState](../crates/nexdesk-ffi/src/file_transfer.rs#L289)，保留已完成路径、实际目录名及一个未确认提交。[Work::run](../crates/nexdesk-ffi/src/file_transfer.rs#L1055)每次仍对当前源树生成新计划，再[按相对路径复用旧结果](../crates/nexdesk-ffi/src/file_transfer.rs#L1082)。新计划提供总量，旧结果提供已确认字节数，两者可能属于不同时间点。

实验使用临时源和目标、真实 `Root` 与 `TransferStore`，通过测试管道控制回执时序。初始 `first.txt` 为 3 字节，`second.txt` 为 4 字节。第一项发布成功后发出取消，确认旧任务已有 1 个已校验文件，再做下列变化。

| 操作 | 实测结果 | 影响 |
| --- | --- | --- |
| 原先选择 `reports` 目录，目标已有 `later.txt`。取消后才在源目录加入同名文件，再按原 `Replace` 重试 | 计划由 3 项变 4 项，目标内容由 `remote-original` 变成 `new-local` | 原计划未包含的文件被加入重试，旧冲突决策自动作用于新内容 |
| 直接选择两文件，第一项确认后将其源内容改为 13 字节 | `Complete`，`verified_files=2`，`bytes=7`，`size=17`，目标第一项仍是旧的 3 字节 | 已确认的目标得到保护，但所展示的总量和已校验内容不属于同一份清单 |
| 直接选择两文件，删除已确认的第一个源文件后重试 | `Failed / Missing`，第二个目标文件不存在 | 只需继续第二项，却被第一项重新查询阻止 |
| 单文件已发布，提交超时后清理已取回 `Complete`，此时移走源文件再核对 | 目标存在且内容为 `abc`，新任务仍 `Missing`，`verified_files=0` | 拿到的发布凭据没有直接形成最终结果 |

[既有重试测试](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L898)证明中途修改**已确认的目标文件**不会被重新覆盖。这一点应保留。新增实验改变的是源端集合或源文件，触发条件不同。

**建议**　首次规划成功后固定本次任务的条目清单、父子关系、源和目标根、冲突策略、实际落盘名及总量。重试只访问尚未确认的条目，先处理已知提交结果。对于未传输文件，检查类型、大小、可用修改时间或已有摘要，变化时要求重新选择或显式重新扫描。若产品需要“重新同步当前目录”，单独提供操作并重新提示新增项与覆盖范围。

**验收**　按 `KeepBoth`、`Replace`、`Skip` 覆盖源端新增、移除、改名、同名内容变化、类型变化及目标端修改。断言未经重新确认的新文件不进入旧任务，已确认目标保持不变，剩余项按原目标目录继续，完成时总量与确认结果可解释。零字节文件和跳过项单独检查。

<a id="late"></a>

### P1-3　迟到的任务编号会让已断开的会话重新占用发送名额

**受控复现**　用实际 `TransferCenter.withTransport`，保留设备 4 在线，向设备 1、2、3 各拖入一项。暂缓三个 `upload_path` 回执，移除前三个会话。此时三项均显示 `failed`。随后送回三个成功的任务编号，再向设备 4 发起发送。推进八轮 350 毫秒的轮询。

| 检查点 | 实测 |
| --- | --- |
| 移除会话后 | `failed, failed, failed` |
| 迟到回执和第四项入队后 | `scanning, scanning, scanning, queued` |
| 活跃数和实际发出请求的设备 | `activeCount=4`，请求只到了 `1, 2, 3` |

[会话变更](../apps/desktop/lib/transfer/transfer_center.dart#L227)正确把失联任务标为失败。[路径提交](../apps/desktop/lib/transfer/transfer_center.dart#L521)等待返回后只检查整个中心是否销毁，仍将旧任务写为 `scanning`。[轮询](../apps/desktop/lib/transfer/transfer_center.dart#L265)只检查当前设备，无法修正已移除设备的状态。[发送调度](../apps/desktop/lib/transfer/transfer_center.dart#L492)统计忙碌设备时又包含这些旧任务，最终占满 `parallelSends=3`。后续变更会话集合可能重新清理它们，因此影响持续到另一次有效清理。受影响的是路径上传队列，不能推断全部原生传输都停住。

[面板选择提交](../apps/desktop/lib/transfer/transfer_center.dart#L416)和[非拖放重试](../apps/desktop/lib/transfer/transfer_center.dart#L639)也缺少返回时的会话归属复验。两条路径为静态发现，未套用三设备实验的影响范围。

**建议与验收**　在提交时记录会话代次和本次提交标识。等待结束时同时核对当前注册、任务仍属于本次提交、未进入不可逆终态。保留“提交过程中点击取消，拿到编号后补发取消”的路径。调度统计只包含仍受管理的设备，迟到结果按原会话归属回收。补测先移除再回执、先回执再移除、重新登记同一标识、跨窗口转交、收到终态快照后才收到提交回执。第 4 台设备无需再次切换页面就应开始。

<a id="download"></a>

### P1-4　Web 下载完成状态落后于本地写入事实

[上传逻辑](../apps/web/src/files.tsx#L586)已有保存计数，并能区分上传结束和中止目录刷新。下载仍通过[通用包装函数](../apps/web/src/files.tsx#L560)收尾。文件哈希通过后执行 [writer.close](../apps/web/src/files.tsx#L421)，成功返回 `undefined`。外层对无返回值的任务再次检查取消标志，已成功的写入因此也能显示“已取消”。

以下在本地无头 Chrome 中运行真实 `Files`、React、哈希逻辑，使用模拟的远端回执及浏览器文件句柄。`close` 成功表示写入接口确认，未对真实浏览器磁盘目录作持久性断言。

| 时序 | 观察 | 当前提示 |
| --- | --- | --- |
| 单文件进入 `close` 后取消，随后 `close` 成功 | 成功关闭 1 次 | 已取消 |
| 下载空目录 | 创建 1 个目录，无文件和哈希 | 传输完成，SHA-256 已校验 |
| 枚举本地目标期间取消，枚举随后结束 | 取消之后仍发出一次创建根目录请求 | 已取消 |
| 下载两个文件，第一个已关闭，第二个在 `read_open` 时取消 | 1 个已保存，已请求创建第二个文件句柄 | 已取消 |

[目录下载](../apps/web/src/files.tsx#L103)在首次取消检查之前遍历目标并创建根目录。[创建子文件](../apps/web/src/files.tsx#L141)发生在读取和校验前，失败后可能留下空占位，具体落盘效果取决于浏览器。下载到 Blob 的路径还应区别“已校验可下载”和“已保存到指定目录”。

**建议与验收**　下载操作返回 `savedFiles`、`createdDirectories`、`verifiedFiles`、`canceled` 等明确结果。以写入流成功关闭作为单文件保存确认点，后续取消只能终止剩余工作。创建句柄前、枚举循环中、异步返回后检查取消。对刚创建的空占位仅在能证明属于当前任务且未被修改时清理。覆盖以上四种时序，以及关闭失败、同名目标、普通非空文件和零字节文件。空目录显示“目录已创建”，部分完成显示实际保存数。

<a id="p2"></a>

## 3　六项需要继续处理的问题

<a id="clear"></a>

### P2-1　抽屉的“清空已完成”能破坏尚未执行的重试

[传输面板](../apps/desktop/lib/transfer/file_transfer_panel.dart#L142)明确传入 `completeOnly: true`。[队列抽屉](../apps/desktop/lib/transfer/transfer_queue_drawer.dart#L66)按钮同样叫“清空已完成”，却使用默认的 `false`。[清理实现](../apps/desktop/lib/transfer/transfer_center.dart#L652)和[原生清理](../crates/nexdesk-ffi/src/file_transfer.rs#L617)在这一模式下会移除所有终态，包括失败、已取消和待核对的原任务。

拖放重试更容易看到后果。[retryTask](../apps/desktop/lib/transfer/transfer_center.dart#L623)先隐藏旧任务，把旧编号记在 `_retryFrom`，排到发送名额时才真正请求 `retry`。如果同一设备还有一条已完成记录，用户在此期间清空，原生会把仍需引用的旧记录一并删掉。

- Flutter 夹具按原生清理规则模拟同设备多个任务。顺序为两次 `upload_path`、`clear_finished`、`retry(1)`。重试项从 `queued` 变为 `failed / missing`。
- 独立 Rust 实验让一次提交超时并保留待核对任务。只清完成项后剩 1 条，再清所有终态后剩 0 条，调用 `retry` 得到 `Err(Missing)`。
- [12 项上限的淘汰逻辑](../crates/nexdesk-ffi/src/file_transfer.rs#L882)也会移除旧终态。它不知道 Flutter 是否正排队引用其中某项。这一分支属于代码风险。

**修复建议**　首先统一两个“清空已完成”入口，只清成功和跳过项。需要清失败记录时使用明确命名，保护排队重试引用和待核对记录。更稳妥的做法是原生在受理重试时先持有续传状态，再让旧 UI 记录可被回收。另测满 12 项、用户取消重试和跨窗口清理，确认不会在缺少原账本时改走全量重传。

<a id="unknown"></a>

### P2-2　上一轮提交是否已经写入，与新一轮重试是否被取消是两个事实

[清理回执](../crates/nexdesk-ffi/src/file_transfer.rs#L689)可能明确拿到 `Complete`，结果先存入缓存。[既有测试](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L945)明确约定原超时任务仍保留未确认标记，重试再消费缓存。它可以防止正常重试产生副本，但存在显示不完整的时序。

1. 单文件实际已发布。暂缓提交响应，推进虚拟时间 121 秒，让清理请求收到 `Complete`。原任务为 `Failed` 且待核对。
2. 保持发送槽位被占用，发起重试并在排队时取消。目标仍有 `abc`，新任务却为 `Canceled`，`commit_unconfirmed=false`，`verified_files=0`。
3. 原任务的记录可能还在。对拖放重试，[Flutter 会隐藏原编号](../apps/desktop/lib/transfer/transfer_center.dart#L625)，并在[取得新编号时重置标志](../apps/desktop/lib/transfer/transfer_center.dart#L539)。用户看到的最后一行可能只表达“本次尝试已取消”。本轮分别验证了原生状态和界面代码，未把这个组合称作真实窗口复现。

[新进度默认值](../crates/nexdesk-ffi/src/file_transfer.rs#L897)没有继承旧任务的未决事实。[获取槽位](../crates/nexdesk-ffi/src/file_transfer.rs#L1019)先于[处理旧提交](../crates/nexdesk-ffi/src/file_transfer.rs#L1157)，排队取消时不会触达缓存。另一个对照是旧宿主无法证明取消结果且没有可信完成回执。核对重试返回 `Failed / Invalid`，仍保留未确认状态。这是保护已有文件的保守行为，但[核对后重试](../apps/desktop/lib/transfer/transfer_center.dart#L66)无法自行解除该条件。

**修复建议**　把原始任务的发布结果、各次尝试的取消状态分别保存。收到确凿的 `Complete` 后更新原条目与实际名称，无法核对时持续保留“待核对”。对于旧端提供“打开目标目录核对”和经确认的“作为新任务发送”操作。禁止因旧宿主返回模糊的 `Canceled` 就自动覆盖目标。验收应覆盖排队取消、断线、清空、另一任务先完成及关闭后查历史。

<a id="origin"></a>

### P2-3　跨进程共用数据库时，删除近期记录的顺序保护失效

[凭据文件锁](../crates/nexdesk-store/src/lib.rs#L644)能跨进程串行操作数据库。[意图序号与顺序表](../crates/nexdesk-store/src/lib.rs#L48)保存在进程内，由数据库对应的[锁文件路径](../crates/nexdesk-store/src/lib.rs#L624)索引。取得文件锁后，另一个进程仍读不到本进程的“最后删除”序号。

实验只在临时库写入**不含密码**的近期设备。由进程 A 分配较早的连接序号，在另一个数据库连接中删除 LAN 和 ID 近期记录，确认两表已空，再让 A 使用原序号回写。

| 删除由谁执行 | 旧回调 | LAN 与 ID 近期记录数 |
| --- | --- | --- |
| 同进程内第二个 Store | 两次均为 `None`，正确忽略 | 0 和 0 |
| 独立子进程，访问同一个数据库 | 两次均为 `Some(false)`，允许写入，未记住密码 | 1 和 1 |

[Windows 主窗口有单实例约束](../apps/desktop/windows/runner/main.cpp#L57)，降低了普通用户触发概率。此实验说明 Store 的跨进程保证边界。未证明默认桌面流程中旧密码会重新出现，也没有接触系统存储中的真实凭据。

**修复建议**　先确认多个写入进程共享同一配置是否属于支持范围。需要支持时，使用持久化的单调版本与按目标隔离的删除记录，或由单一写入进程仲裁。删除行后仍需保存能阻止旧回调的版本信息。版本校验和近期表写入需在同一事务中完成。保留同进程、跨来源、逆序成功和失败回滚对照。

<a id="display"></a>

### P2-4　Web 在显示器 B 上展示并可提交显示器 A 的分辨率

在 Chrome 挂载实际 Workspace，用模拟会话延迟显示器 A 的 `modes` 请求。切到 B，传入 B 的新画面代次，然后交付 A 的 `1280 × 720 / 60 Hz` 选项。B 的下拉框出现该选项，选择后实际构造的 `apply` 请求携带 `display=B` 和来自 A 的模式。

[切屏逻辑](../apps/web/src/main.tsx#L684)会清空列表，但[读取分辨率](../apps/web/src/main.tsx#L815)只取 `choices`，异步返回时不验证屏幕归属，[应用操作](../apps/web/src/main.tsx#L842)则使用当前选中的屏幕。[Agent 返回的模式列表](../apps/agent/src/resolution.rs#L31)已经包含 `display`。[应用后的读回与超时回滚](../apps/agent/src/resolution.rs#L70)降低影响。实验验证到前端请求，未修改任何真实屏幕。

**建议与验收**　参考 [Flutter 的视图版本检查](../apps/desktop/lib/session/session_display_modes.dart#L61)和 [Web 画质控件](../apps/web/src/video-quality.tsx#L66)，按会话、显示器、请求代次核对响应。进入新显示器或重连时丢弃旧列表和预览。覆盖 A→B、A→B→A、乱序回包与申请预览期间换屏。过期数据不得生成应用请求。

<a id="draft"></a>

### P2-5　Web 发送文本期间可以重复提交，并丢失下一条草稿

[发送处理](../apps/web/src/main.tsx#L549)在请求成功后无条件执行 `setText("")`，[输入框与提交按钮](../apps/web/src/main.tsx#L567)没有在途语义。本轮输入 `first`，暂缓响应并连续提交两次，再输入 `next-draft`。浏览器记录到两次 `text` 请求，第一条回执到达后输入框由 `next-draft` 变为空。

这证明客户端发出了两次请求。[被控端还会校验权限与当前画面代次](../apps/agent/src/collaboration.rs#L314)，真实系统输入次数取决于调度和主机状态。

**建议与验收**　同一提交在途时禁用重复提交，允许继续编辑。仅当草稿版本与已发送版本一致时清空。失败保留原文，旧回执不得清除新内容或覆盖更新的错误。对双击、连续回车、移动端剪贴板回退以及重连各做一次延迟响应测试。

<a id="mkdir"></a>

### P2-6　保留两份建目录仍可能在超时后产生副本

这是 Step 4 明确保留的事项。[每次建目录分配新编号](../crates/nexdesk-ffi/src/file_transfer.rs#L514)，[宿主只复用同一编号的创建结果](../crates/nexdesk-files/src/transfer.rs#L522)。本轮拦住首个请求，推进虚拟时间 16 秒，客户端得到 `Timeout`。继而在宿主执行已经发出的请求，再手工请求同名目录。第二次返回 `reports (2)`，磁盘上有两个目录。

[命令队列截止时间](../crates/nexdesk-ffi/src/collaboration.rs#L347)能拦住排队期间已过期的命令。已经交付到对端的请求仍可能完成。15 秒原生预算与 18 秒 Flutter 等待顺序正确，继续加长等待时间无法消除这个歧义。

**建议与验收**　超时显示“结果待核对”，刷新目标目录。在同一次创建意图的重试中复用稳定操作编号，主动新建同名目录才分配新编号。区分宿主缓存保留期内、过期、换会话、断线和确实想创建第二份。重命名与删除超时也需要先核对结果，本轮没有复现这两类操作的数据损失。

<a id="architecture"></a>

## 4　项目架构、业务能力与关键调用链

### 4.1　工程地图

用户侧产品名为 Twinsill，项目目录和多数底层接口沿用 NexDesk。仓库同时包含桌面应用、被控进程、目录信令、自托管部署、Web 主控、移动壳、终端主控和 Pi 扩展。桌面双角色、独立文件会话和屏幕墙是业务主体。建议先理解三种相互独立的选择。

| 问题 | 当前实现 | 读码入口 |
| --- | --- | --- |
| 怎样定位设备 | 局域网用 IP 和端口，默认 53980。目录模式以服务源和九位设备 ID 共同定位，保留前导零 | [目标解析](../crates/nexdesk-core/src/target.rs#L6)、[目录来源与设备](../crates/nexdesk-directory/src/lib.rs#L97) |
| 允许做什么 | 观看、输入、剪贴板、音频、文本、文件读写、显示器操作、终端等有各自的授权条件。纯文件会话可以没有视频 | [协作能力](../crates/nexdesk-session/src/collaboration.rs#L14)、[Agent 授权](../apps/agent/src/desktop_host.rs#L353)、[文件请求权限](../apps/agent/src/file_service.rs#L641) |
| 经什么链路传输 | 原生端选择 Native UDP 或 WebRTC。Windows 和 macOS 默认前者，Linux 默认后者。浏览器使用 WebRTC。路径可涉及直连与中继 | [默认引擎](../crates/nexdesk-core/src/lib.rs#L11)、[协商](../crates/nexdesk-session/src/lan.rs#L326)、[ICE 选路](../crates/nexdesk-session/src/native_ice.rs#L438) |

选择 ID 连接不等于强制中继，连接成功也不自动具有控制或写文件权限。用户报“连不上”时，先分清寻址失败、配对失败、授权不足、引擎不匹配、媒体未出首帧和文件通道不可用，能显著缩小定位范围。

`cargo metadata` 输出 **13 个工作区成员**，包括 9 个共享库及 Agent、CLI、信令、浏览器 WASM 4 个应用侧成员。Rust 2024、最低 1.96，工作区集中管理依赖和补丁，见 [Cargo.toml](../Cargo.toml#L1)。统计本次报告生成前 Git 已跟踪和未忽略的新文件，共 709 个文件。按 `apps/`、`crates/`、`native/`、`extensions/` 内 Rust、Dart、TS/TSX、C/C++、Objective-C、Swift、Kotlin 与头文件统计，排除 `vendor/`，得到 376 个源文件、129,342 行。包含测试、模板、空行和注释，不含 HTML 测试页、样式、脚本和文档。

| 范围 | 文件 / 行 | 职责与主要依赖 |
| --- | ---: | --- |
| [桌面与移动](../apps/desktop/lib/main.dart#L27) | 196 / 59,548 | Flutter 工作台、远控窗口、屏幕墙、设备、文件中心、设置，平台视图和纹理 |
| [Agent](../apps/agent/src/main.rs) | 14 / 9,551 | 被控接入、配对、用户批准、会话资源、平台操作、文件与事件 |
| [FFI](../crates/nexdesk-ffi/src/lib.rs#L10) | 10 / 8,688 | C ABI、viewer 生命周期、命令、RPC、传输任务、JSON 快照、存储适配 |
| [媒体](../crates/nexdesk-media/src/lib.rs)、[平台](../crates/nexdesk-platform/src/lib.rs) | 55 / 18,774 | 采集、编码、解码、播放、系统输入、音频、显示器和原生资源 |
| [会话](../crates/nexdesk-session/src/lib.rs)、[传输](../crates/nexdesk-transport/src/lib.rs) | 29 / 11,850 | 配对、协商、控制协议、ICE、UDP 数据报、可靠流、拥塞控制及反馈 |
| [文件](../crates/nexdesk-files/src/lib.rs)、[存储](../crates/nexdesk-store/src/lib.rs) | 11 / 5,817 | 文件系统操作与传输状态，SQLite、凭据、偏好、授权和历史 |
| [核心](../crates/nexdesk-core/src/lib.rs)、[目录客户端](../crates/nexdesk-directory/src/lib.rs)、[信令](../apps/signaling/src/main.rs) | 8 / 2,518 | 目标类型、目录客户端、在线注册、存在查询、会话路由、指标 |
| [Web](../apps/web/src/main.tsx)、[CLI](../apps/cli/src/main.rs)、[Pi](../extensions/pi/index.ts) | 16 / 6,322 | React、WebRTC 与 WASM，终端渲染和本地子进程桥接 |
| [平台原生代码](../native/windows/mf_h264.cpp) | 37 / 6,274 | Windows 与 macOS 平台适配、硬件视频接口及头文件 |

### 4.2　连接如何建立、恢复与结束

1. **工作台受理。** [AppShell](../apps/desktop/lib/ui/app_shell.dart#L315)区分近期设备与手输目标、文件连接与屏幕墙、已有会话复用与新建。切换目录服务需确认原来源，等待密码输入后也会再次检查服务是否变更。[LAN 输入解析](../apps/desktop/lib/connection/desktop_settings.dart#L217)在常用入口去掉 IPv6 方括号，[Rust](../crates/nexdesk-core/src/target.rs#L39)还会规范化映射地址。单独调用 `sessionTarget` 传带括号字符串虽可得到不同键，但走正常输入流程会先解析，因此未将它判为业务故障。
2. **FFI 创建会话。** [原生入口](../crates/nexdesk-ffi/src/desktop.rs#L442)验证参数、连接类型和标记，保留本次连接的凭据顺序号。[Viewer 注册表](../crates/nexdesk-ffi/src/preview.rs#L184)检查总容量。[连接准备](../crates/nexdesk-ffi/src/desktop.rs#L712)读取配置、身份、已存密码和解码偏好。独立文件连接沿用已认证来源的身份与允许的文件权限，见 [connect_files](../crates/nexdesk-ffi/src/desktop.rs#L179)。
3. **寻址与配对。** [LAN 直连](../crates/nexdesk-session/src/lan.rs#L454)和[目录接入](../crates/nexdesk-session/src/lan.rs#L527)共享会话层。目录服务通过 [WSS 注册](../apps/signaling/src/main.rs#L470)、[存在查询](../apps/signaling/src/main.rs#L675)、[短期协商路由](../apps/signaling/src/main.rs#L608)连接双方。会话层使用 [OPAQUE 配对上下文](../crates/nexdesk-session/src/pairing.rs#L20)及主机身份校验。临时凭据和安全密码有不同类型。[被控侧](../apps/agent/src/desktop_session.rs#L115)验证配对、请求范围和传输能力，再进入授权。
4. **授权与资源分配。** [Agent](../apps/agent/src/desktop_host.rs#L369)依据本机权限、请求能力和当前环境决定可授予的范围。恢复连接还会检查原授权条件。[受信设备](../crates/nexdesk-store/src/trusted.rs#L16)按作用域、身份、能力和过期时间保存。观看、输入和文件操作分别受控。文件列表与 Stat 允许持有任一文件权限的会话，读取要求文件读权限，修改要求写权限。
5. **进入可用状态。** [驱动循环](../crates/nexdesk-ffi/src/desktop.rs#L1197)区分视频与纯文件连接。[Flutter 连接对话框](../apps/desktop/lib/lan/connect_dialog.dart#L103)对视频要求有效帧尺寸，纯文件连接只等可用状态。首次可用时[异步保存近期设备](../crates/nexdesk-ffi/src/desktop.rs#L1024)，后续重连沿用此次会话引擎并清除旧动作。结束时先等首个记录写入，再记最终结果，见 [run](../crates/nexdesk-ffi/src/desktop.rs#L799)。
6. **窗口和输入生命周期。** [屏幕墙](../apps/desktop/lib/wall/wall_controller.dart#L136)按前台状态、选中设备和授权计算输入目标。[同步输入](../apps/desktop/lib/wall/synchronized_input.dart#L22)在目标或代次变化时释放，发送失败也主动释放。[FFI](../crates/nexdesk-ffi/src/desktop.rs#L293)通过释放序号过滤旧动作，[平台输入租约](../crates/nexdesk-platform/src/lib.rs#L130)在结束时释放仍按下的键和按钮。[Agent 结束流程](../apps/agent/src/desktop_session.rs#L816)处理文件、终端、显示模式恢复和桌面资源。多层释放是值得保留的容错设计。

### 4.3　媒体与控制链路

- **数据路径。** Flutter 通过 FFI 管理句柄、状态和操作，常规桌面视频由原生渲染与纹理呈现。[JSON 快照](../crates/nexdesk-ffi/src/json_snapshot.rs#L9)显式管理读取与释放。[控制协议](../crates/nexdesk-session/src/control.rs#L41)包含动作、显示状态和代次，[协作封包](../crates/nexdesk-session/src/envelope.rs#L21)承载请求编号、结构化消息及二进制数据。
- **实时传输。** [原生 UDP 端点](../crates/nexdesk-transport/src/endpoint.rs#L35)将视频、音频和可靠流分队列，组合节奏控制、反馈、丢包处理和重传。[可靠流种类](../crates/nexdesk-transport/src/reliable.rs#L20)区分控制、协作、文件、终端、静帧。[WebRTC 媒体层](../crates/nexdesk-media/src/peer.rs#L196)负责另一套媒体与控制通道。两套实现共用上层业务约定，但不能凭一套通过就认定另一套完全相同。
- **画面质量。** [原生发送](../crates/nexdesk-media/src/native_send.rs)、[接收](../crates/nexdesk-media/src/native_receive.rs)、[画质参数](../crates/nexdesk-media/src/quality.rs)、[静帧处理](../crates/nexdesk-media/src/still.rs)与系统编解码适配共同影响首帧、文字清晰度和运动延迟。隐藏后暂停和恢复、静态 RGB 到首帧运动、指针通道兼容已另跑本地测试。硬件切换、跨网带宽和多屏并发仍需专门测量。
- **跨端差异。** [Web](../apps/web/src/protocol.ts#L375)使用原生 RTCPeerConnection，配对和协议部分由 Rust WASM 提供。[移动端](../apps/desktop/lib/mobile/mobile_home.dart#L293)使用平台视图承载远程页面并转发生命周期，Web 的部分问题也可能影响移动入口。未在移动实机验证。[CLI](../apps/cli/src/main.rs#L96)直接调用会话库，[Pi](../extensions/pi/index.ts#L110)调本地 CLI 子进程。两者不会自动继承 Flutter 工作台的设置和错误提示。

### 4.4　文件、凭据与历史的三种一致性

**文件系统**　[双栏浏览器](../apps/desktop/lib/transfer/dual_pane_file_browser.dart#L709)在冲突确认前后复验源和目标版本，冲突策略来自[当前目录中可见的条目](../apps/desktop/lib/transfer/dual_pane_file_browser.dart#L677)。拖放路径和面板多选在 Flutter 有不同入口，最终进入 [Files::start_at](../crates/nexdesk-ffi/src/file_transfer.rs#L840)。[选中项](../crates/nexdesk-ffi/src/file_transfer.rs#L1221)用本地 Stat 或协商后的远程 Stat，旧端分页查找。仅选中目录递归遍历。暂停、取消、重连和断点重试各有不同语义。

| 阶段 | 当前保证 | 容易误解的地方 |
| --- | --- | --- |
| 根目录与计划 | [Root](../crates/nexdesk-files/src/root.rs#L199)支持共享目录和显式系统挂载，限制路径深度及字节数 | 能够列出合法项目不代表已完整列出所有普通文件 |
| 读写与校验 | [源文件打开](../crates/nexdesk-files/src/transfer.rs#L50)计算尺寸和 SHA-256，接收方在临时文件内写入，[核验后同步并发布](../crates/nexdesk-files/src/transfer.rs#L201) | 传输进度 100% 时仍可能在等待校验、同步或回执 |
| 暂停与取消 | [暂停释放本地槽位](../crates/nexdesk-ffi/src/file_transfer.rs#L1019)，支持的宿主可[挂起写入](../crates/nexdesk-files/src/transfer.rs#L481)，[提交与取消](../crates/nexdesk-files/src/transfer.rs#L362)通过共享状态确定先后 | 已经发布的文件不能靠取消撤回，暂停任务仍可能需要原目录 |
| 重连与手动重试 | 链路重连可沿用写入 ID 与确认偏移，手动重试复用已完成条目 | 手动重试不保证从上次失败字节继续。内存记录也不保证应用重启后续传 |
| UI 与历史 | 活动任务、关闭窗口前的状态和持久历史分开管理 | 整体有一个校验成功文件，不能单独证明目录完整。失败历史也可能已有部分文件落盘 |

**凭据和近期记录**　[Store](../crates/nexdesk-store/src/lib.rs#L511)使用 SQLite、WAL 与 2 秒数据库等待。密文与近期设备更新已进入单个立即事务，删除后再清理旧凭据。Windows 和 Linux 的主密钥使用系统凭据存储，macOS 走独立密钥文件路径，见 [Vault](../crates/nexdesk-store/src/vault.rs#L41)。同一进程内，保存和忘记的先后按连接受理时序处理。数据库事务负责一组写入共同成功或回滚，回调新旧关系还依赖版本信息。跨进程限制见 [P2-3](#origin)。

**历史记录**　连接历史记录方向、接入模式和结果。传输历史独立记录任务名、设备、大小、路径、耗时和状态。[异步写入](../crates/nexdesk-ffi/src/file_transfer.rs#L945)与[历史刷新](../apps/desktop/lib/transfer/transfer_history.dart#L14)降低了工作台阻塞，但终态显示、SQLite 写入和历史页刷新不是同时发生的。历史适合作为用户近期操作记录，做完整审计或崩溃恢复需要更细的条目与结果信息。

<a id="matrix"></a>

## 5　历次修复逐项复核

对照 [最初评审](project-review-2026-12-13.md)、[Step 1 与 Step 2 复核](project-recheck-2026-12-13.md) 和 [Step 3 复核](project-step3-recheck-2026-12-13.md)。下表“通过”只覆盖列明的代码和时序。多轮报告存在同一根因的重复描述。

### 5.1　Step 4 六组要求

| 上轮编号 | 本轮复核 | 还要注意 |
| --- | --- | --- |
| P1-1 重试保留已确认项 | [目标修改保护](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L898)、[提交回执丢失先核对](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L946)、[后来任务提交后仍保留旧名](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L1022)、[已跳过项目不再写入](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L1092)均通过 | 源变化、排队取消、清理重试依据见本文 P1-2、P2-1、P2-2 |
| P1-2 首帧前忘记及保存逆序 | [连接入口取序号](../crates/nexdesk-ffi/src/desktop.rs#L478)、[延迟首帧](../crates/nexdesk-ffi/src/desktop.rs#L1869)及[多次保存顺序](../crates/nexdesk-store/src/lib.rs#L147)通过 | 保证范围限同进程和同一配置标识 |
| P1-3 旧提交退出与后续写入 | [Agent 暂存后续请求直到旧任务退出](../apps/agent/src/file_service.rs#L302)、[受控提交退出测试](../apps/agent/src/file_service.rs#L937)、[拒绝提交后释放写入](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L854)通过 | 此处解决的是旧任务占用写入资源，未涵盖任务历史的完整性 |
| P1-4 桌面断开时保留未知状态 | [失败判定](../apps/desktop/lib/transfer/transfer_center.dart#L558)、[面板](../apps/desktop/lib/transfer/file_transfer_panel.dart#L235)、[独立窗口日志](../apps/desktop/lib/transfer/file_transfer_deck_screen.dart#L102)、[移除会话测试](../apps/desktop/test/transfer_center_test.dart#L8)通过 | 本文 P1-3 的回执比会话移除更晚，属于另一个时序 |
| P1-5 Web 提交后取消和旧端兼容 | [能力识别](../apps/web/src/protocol.ts#L620)、[提交结果判断](../apps/web/src/files.tsx#L340)、[刷新取消](../apps/web/tests/files-cancel.html)、[恢复清理](../apps/web/tests/files-resume.html)通过。补测提交成功后刷新报错，界面保留“文件已上传” | 下载方向独立处理，见本文 P1-4 |
| P2-1 重连后迟登记的取消 | [安装新通道](../crates/nexdesk-ffi/src/collaboration.rs#L290)和[登记取消](../crates/nexdesk-ffi/src/file_transfer.rs#L1796)均触发清理。[反向时序](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L989)与[合并唤醒、失败不空转](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L1054)通过 | 同一连接上长期失败时，保留待清理 ID，等新触发条件 |

### 5.2　原评审及 Step 1 至 Step 3

| 历史问题 | 当前判断与证据 |
| --- | --- |
| R1　工具恢复 | 17 个已跟踪工具文件均存在，内容与 HEAD 一致 |
| F1　短请求与长传输超时 | [原生 15 / 120 秒](../crates/nexdesk-ffi/src/file_transfer.rs#L38)、[Flutter 18 秒](../apps/desktop/lib/lan/native_collaboration.dart#L176)、[命令队列过期测试](../crates/nexdesk-ffi/src/collaboration.rs#L943)通过。已发出的写操作仍有 P2-6 |
| F2　Web 切目录写错路径 | [路径版本和任务归属](../apps/web/src/files.tsx#L483)、[上传前检查](../apps/web/src/files.tsx#L560)有效。额外复现先点 left 再点 right，right 先返回、left 后返回，同一事件循环和导航期间均未误发，只写入 `right/file.txt` |
| S1　密文与近期表事务 | [LAN 保存](../crates/nexdesk-store/src/lib.rs#L787)、[忘记](../crates/nexdesk-store/src/lib.rs#L866)、[ID 保存](../crates/nexdesk-store/src/directory.rs#L134)、[忘记](../crates/nexdesk-store/src/directory.rs#L196)及[故障注入回滚](../crates/nexdesk-store/src/lib.rs#L219)通过 |
| F3　超过 4,096 项父目录单传 | [双向 4,097 项目录单选 2 字节文件及超限子树](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L446)、[旧端第 65 页](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L506)通过。旧端枚举仍有目录总上限 |
| F4　暂停和排队取消 | [排队立即取消](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L525)、[暂停后修改普通文件和下一任务继续](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L699)、[旧端暂停](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L704)通过。仍有任务依赖路径时目录修改保留限制 |
| F5　跳过误报成功 | [全跳过与零字节文件](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L805)、[目录跳过](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L840)、[历史徽章](../apps/desktop/lib/transfer/transfer_history.dart#L184)已区分。未进入计划的条目见 P1-1 |
| T1　真实拖放卡住 | [夹具持续消费 stdout](../apps/desktop/test/file_panel_acceptance_test.dart#L181)，Debug 与 Release 原生验收均跑通 |
| C1　多端接入条件 | 仍有差异，见第 6 节。Step 4 未要求扩展 |
| C2　会话上限 | [原生 32](../crates/nexdesk-ffi/src/preview.rs#L26)、[屏幕墙 16](../apps/desktop/lib/wall/wall_controller.dart#L23)、[文件连接 16](../apps/desktop/lib/transfer/file_session_manager.dart#L38)数值对齐，[分配失败提示](../apps/desktop/lib/transfer/file_session_manager.dart#L125)已实现 |
| A1　单线程同步存储 | 准备、首帧及结束写入移到阻塞线程池，[慢存储测试](../crates/nexdesk-ffi/src/desktop.rs#L1982)通过 |
| A2　多实例目录 | 仍采用进程内在线和路由表，部署前提见第 6 节 |

补充核对包括[挂起与中止](../crates/nexdesk-files/src/transfer.rs#L410)、[在途扫描取消](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L382)、[拒绝放行未清理写入](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L634)、[下载不重放共享读取编号](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L672)、[单项保留两份时显示实际名称](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs#L353)、[单设备 12 项暂停](../apps/desktop/test/transfer_center_test.dart#L47)、[并发复用文件连接](../apps/desktop/lib/transfer/file_session_manager.dart#L87)。对应本轮测试未见旧用例回归。

<a id="limits"></a>

## 6　性能、数据可追溯性和交付边界

### 6.1　容量要按使用范围分别看

| 资源 | 当前值和范围 | 实际含义 |
| --- | --- | --- |
| 主控进程 | 32 个原生 viewer，屏幕墙和文件管理各 16 | [原生池](../crates/nexdesk-ffi/src/preview.rs#L168)由不同类型的连接共享。窗口复用、正在打开和正在销毁的连接都要考虑 |
| 单个被控端 | [1 个桌面槽、4 个独立文件槽](../apps/agent/src/desktop_host.rs#L256) | 主控能连很多台，不代表同一台电脑可同时接受 16 个远控 |
| 文件中心路径发送 | [单批 32 条路径、128 项活动路径任务、3 个并发设备](../apps/desktop/lib/transfer/transfer_center.dart#L136) | 设备并发与同设备的传输顺序分开。面板选择走另一条提交路径 |
| 单个原生文件上下文 | [12 个任务](../crates/nexdesk-files/src/lib.rs#L13)，[根选择最多 128 项](../crates/nexdesk-ffi/src/file_transfer.rs#L850)，目录递归计划最多 4,096 项 | 包含目录节点。终态可被回收，挂起项仍占用容量。任务上限与文件夹内部文件数不同 |
| 浏览和路径 | [单页最多 64 项，JSON 预算 12 KiB，目录枚举上限 20 万，深度 32，路径 960 字节](../crates/nexdesk-files/src/root.rs#L19) | 长名称会减少每页项目数。目录浏览可见范围与整批可传输范围不同 |
| 文件大小和窗口 | Rust 单文件上限 512 GiB，块 12 KiB，桌面窗口 16。Web 窗口 8，Blob 路径上限 64 MiB，流式上限 512 GiB | [Rust 常量](../crates/nexdesk-files/src/lib.rs#L13)、[FFI 窗口](../crates/nexdesk-ffi/src/file_transfer.rs#L41)、[Web 常量](../apps/web/src/files.tsx#L25)。文件大小通过校验后仍受哈希耗时、磁盘与网络限制 |
| 信令进程 | [在线 1,024，协商路由 512，单设备 8、单来源 4、单来源到同设备 2](../apps/signaling/src/main.rs#L56) | 限制短期协商和在线登记。不能把 512 解读为最多 512 路已建立的媒体连接 |

### 6.2　性能与阻塞

**目录分页会反复扫描。** [Root::page](../crates/nexdesk-files/src/root.rs#L360)每取一页重新遍历目录，保留排序后的少量候选，优点是内存有界。若遍历 N 个条目共 P 页，最坏遍历量约为 N×P。单次 Windows Debug 临时目录实验中，4,096 个短名称文件共 64 页，单取第一页约 12.7 ms，取完约 714 ms，顺序查询 64 个指定文件的 Stat 约 11.9 ms。这只是本机一次样本，未扣缓存或测远端往返。按 20 万个短名称、每页 64 项估算，全量翻页约 3,125 页，累计约 6.25 亿次目录项访问。普通单选已走 Stat，不承担这个全量代价。可对递归规划引入一次有界遍历，对连续浏览引入带失效条件的短期目录快照，保持授权和变更检查。

**大文件打开、提交容易碰到单次超时。** [读端](../crates/nexdesk-files/src/transfer.rs#L50)先做全量哈希，[接收提交](../crates/nexdesk-files/src/transfer.rs#L201)重读核验并同步文件。按持续 100 MiB/s 估算，仅重读 20 GiB 约 205 秒，超过[桌面 120 秒](../crates/nexdesk-ffi/src/file_transfer.rs#L1969)和 [Web 30 秒](../apps/web/src/protocol.ts#L179)的单请求等待。这是一项量级估计。建议分段记录打开、读取、网络、核验、同步和回执耗时。对长操作用可取消的进度或状态查询，明确空闲超时和总截止时间，保留提交核对机制。

**stdout 积压仍有上限。** [事件线程](../apps/agent/src/desktop_host/events.rs#L58)使用容量 256 的通道并预留 32 个位置。进度通过非阻塞发送，关键事件积压时用串联的异步任务保证顺序。本轮使测试输出接口停止消费，投递 257 个打开或完成事件，[ready](../apps/agent/src/desktop_host/events.rs#L116) 在 80 ms 观察期内未返回，释放写端后恢复。[新文件流准入](../apps/agent/src/file_service.rs#L331)等待期间，同一接收循环随后到达的请求也可能延迟。Tokio 线程仍可调度。建议监测未完成关键事件、最老等待时长和取消延迟。通道大小不能代表所有等待发送的异步任务数量。此策略是上轮明确保留的范围。

**设备在线状态刷新可能滞后。** [设备历史](../apps/desktop/lib/devices/device_history.dart#L80)每次只依次查询前 12 个目录设备，[单次预算 5 秒](../crates/nexdesk-directory/src/lib.rs#L358)，[设备页定时器 30 秒](../apps/desktop/lib/ui/app_shell.dart#L1116)。如果 12 次都耗尽网络预算，单轮仅网络等待约 60 秒，刷新期间的下一轮会被跳过。查询失败还会保留旧的成功状态。当前提示已使用“上次查询”，可进一步显示查询时间，优先刷新可见行并按来源限额设置小规模并发。该项为推算。

### 6.3　数据管理与历史记录

- **可见记录少于保留记录。** [LAN](../crates/nexdesk-store/src/lib.rs#L670)和 [ID](../crates/nexdesk-store/src/directory.rs#L21)各取最近 32 条。[FFI 列表入口](../crates/nexdesk-ffi/src/desktop.rs#L1711)未传分页参数。内存库实验分别写入 33 条无密码记录，列表各返回 32 条，未展示那一条仍能查询到设备身份。近期列表这样裁剪可以理解，但不宜让它成为查看与移除所有已保存设备的唯一入口。建议另设分页的完整设备管理入口，明确移除、忘记和仅隐藏的区别。
- **同设备号码可能来自不同目录。** [Target](../crates/nexdesk-ffi/src/desktop.rs#L222)在查询设备标签时匹配来源，但转为历史设备 ID 后只保留设备号。[传输记录结构](../crates/nexdesk-store/src/transfer_history.rs#L10)缺少来源字段。相同九位 ID 在两个服务上的历史可能难以分辨。建议新增可空的来源标识，保留旧记录的实际未知状态。
- **历史信息比实时进度少。** [历史生成](../crates/nexdesk-ffi/src/file_transfer.rs#L343)遇到错误时记录计划大小，未区分已确认量、已跳过量和待核对项。批量任务以首项命名，未记录清单。[历史最多保留 500 条，按插入编号倒序](../crates/nexdesk-store/src/transfer_history.rs#L73)。异步写入的先后不必等于用户操作的先后，写库失败也没有显式的历史降级提示。建议保留任务与尝试编号、实际确认量及核对状态，明确保留周期。
- **存储失败缺少用户反馈。** [首帧回调](../crates/nexdesk-ffi/src/desktop.rs#L839)写出 `storage_failed`，Flutter 在 [NativeDesktop](../apps/desktop/lib/lan/native_desktop.dart#L689)解析该字段。本轮检索 `apps/desktop/lib`，使用点仅见定义、解析和相等性比较。[连接对话框](../apps/desktop/lib/lan/connect_dialog.dart#L119)在异步保存尚未结束时会采用原凭据状态。建议把“连接已建立”和“近期记录或密码保存失败”分别反馈，保存完成后刷新设备历史。不要让存储错误中断画面。

### 6.4　跨端接入和部署

[Web](../apps/web/src/main.tsx#L365)、[CLI](../apps/cli/src/main.rs#L174)与 [Pi](../extensions/pi/index.ts#L314)接受六位字母数字连接码，桌面还支持独立安全密码。[CLI 引擎](../apps/cli/src/main.rs#L108)采用平台默认值，Web 和移动 Web 入口要求被控端使用 WebRTC。[README](../README.md#L27)已说明部分条件。建议发布一张客户端、宿主引擎、凭据类型、授权能力的组合表。还应将 [Web 恢复逻辑](../apps/web/src/main.tsx#L230)对中文报错全文的比较改为稳定状态码，避免文案调整改变重试行为。

[部署示例](../deploy/compose.yaml#L1)组合目录服务、Caddy 和可选 coturn。[设备连接和路由表](../apps/signaling/src/main.rs#L84)在进程内，[宿主断开清理](../apps/signaling/src/main.rs#L593)绑定具体连接。现有单实例自托管结构清晰。扩为多个实例时，仅共享持久数据不足以把控制消息投递给另一实例上的 WSS 连接。先基于[已有指标](../apps/signaling/src/metrics.rs#L39)观察在线量、协商拒绝与耗时，再考虑设备归属、跨实例转发、切换及清理。未做公网、多实例或中继负载测试。

<a id="delivery"></a>

### 6.5　工作区能构建，交付包仍需核对

开始复核时，跟踪文件有 49 个变化，合计增加 3,535 行、删除 585 行。另有 10 个未跟踪文件，其中 5 个是既有设计与评审材料，另 5 个如下。

| 文件 | 漏交的后果 |
| --- | --- |
| [Agent 事件模块](../apps/agent/src/desktop_host/events.rs) | [模块声明](../apps/agent/src/desktop_host.rs#L42)找不到实现，Agent 不能编译 |
| [桌面结果徽章](../apps/desktop/lib/transfer/transfer_result_badge.dart) | [面板](../apps/desktop/lib/transfer/file_transfer_panel.dart#L10)与[抽屉](../apps/desktop/lib/transfer/transfer_queue_drawer.dart#L8)导入失败 |
| [FFI 可靠性测试](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs) | [测试模块](../crates/nexdesk-ffi/src/file_transfer.rs#L2092)缺失，影响测试编译 |
| [Web 取消回归页](../apps/web/tests/files-cancel.html) | 失去对上传完成后停止刷新及提示的浏览器回归覆盖 |
| [Web 恢复回归页](../apps/web/tests/files-resume.html) | 失去对恢复清理、能力识别及回执顺序的浏览器回归覆盖 |

本报告另算一个新文档。交付前建议在只包含拟交付内容的干净目录重跑核心检查。当前未跟踪状态属于交付风险，不能据此判断文件已被删除。脚本、历史文档和现有源码全部保留。

<a id="engineering"></a>

## 7　代码风格与架构可维护性

依据 [工程规范](engineering-standards.md) 与当前代码。整体分层合理，Rust 把路径、权限、终态和错误映射到具体类型，Tokio 通道、信号量、工作线程和资源释放有明确的职责。Flutter 复用自有组件、主题和图标，桌面端通过 FFI 控制，Web 使用 TypeScript 和 React。格式和静态检查情况良好。

**主要维护成本在状态跨越多个模块后，事实如何保持一致。** 例如一次上传同时有 Flutter 任务、原生 Job、逻辑续传记录、宿主写入 ID、RPC 请求 ID 和 SQLite 历史 ID。它们的生命周期不同。清空一行、取消一次尝试和终止整批任务必须明确区分。建议在现有实现上补充少量关键约束。

| 位置 | 现状与判断 | 建议的最小调整 |
| --- | --- | --- |
| [Files 与 Work](../crates/nexdesk-ffi/src/file_transfer.rs#L124) | 约 2,353 行，混合 FFI 通知、调度、计划、传输、核对、历史与测试 | 先抽出不可变清单与结果合并函数，明确哪些结果可以复用，再单独整理写入清理 |
| [TransferCenter](../apps/desktop/lib/transfer/transfer_center.dart#L227) | 管理窗口归属、轮询、队列、吞吐量、隐藏集合和重试，阶段为字符串 | 统一异步结果接收检查，用有缺省分支的阶段解析取代分散字符串判断。已确认、未确认、跳过分开建模 |
| [Agent 会话管理](../apps/agent/src/desktop_host.rs#L343) | 约 1,952 行，审批、恢复、主机设置、事件及测试交错 | 优先把策略判定和资源申请分开测试，保持授权、撤销与恢复测试在同一套规则下 |
| [媒体 WebRTC](../crates/nexdesk-media/src/peer.rs#L196) | 约 3,328 行，含大量平台测试和协商代码 | 按协商、媒体生命周期、统计、测试夹具分段，先保持媒体线程模型不动 |
| [信令入口](../apps/signaling/src/main.rs#L231) | 约 1,254 行，HTTP、WebSocket、路由状态和限额集中 | 提取可独立测试的路由状态变迁和时间限制，保留断开清理与来源预算测试 |
| [Web Workspace](../apps/web/src/main.tsx#L452) 与[文件面板](../apps/web/src/files.tsx#L456) | 导航、画质设置已有版本检查，显示器、文本、下载分别采用不同规则 | 复用相同的会话与请求归属原则，为显示模式、文本提交、下载结果分别定义小型状态模型 |

统计范围内有 31 个文件达到 1,000 行，包含测试和平台代码。文件长度只帮助确定阅读顺序。建议让每次拆分伴随一个具体行为测试，避免在重写协议、拆文件和修复竞态之间同时引入多个变量。

**工程约束复核**

- 17 个工具脚本与 HEAD 一致。`git diff --check` 通过，工作区无暂存变化。
- 相对 HEAD 的 Rust 新增行及未跟踪 Rust 源文件中未发现新增 `unwrap()`。另按 Step 4 开始时保留的工作区快照对照 19 个变更文件，未发现其引入新的 `unwrap`、`expect` 或 `panic!` 调用。原有测试中仍有这些调用。
- 扫描 162 个 Dart 文件，`Icons.*` 引用为零。[pubspec.yaml](../apps/desktop/pubspec.yaml#L9)及锁文件相对 HEAD 未变，应用依赖仍为 Flutter SDK 与 ffi。
- [Windows CI](../.github/workflows/checks.yml#L27)覆盖 Rust 格式、Clippy、Release 测试和原生构建。[Web CI](../.github/workflows/checks.yml#L160)覆盖 WASM 构建、Web 打包、lint 和格式，当前未见自动执行这两个浏览器回归页。[package.json](../apps/web/package.json#L5)同样没有浏览器测试命令。建议用已有浏览器运行两页并检查明确的成功标志，超时和脚本异常均视为失败。
- [早期架构图](architecture.md)适合了解系统全貌。准确的依赖判断以 Cargo 元数据为准，例如 CLI 直接依赖会话库。协议文档建议补齐文件能力协商、重试范围、历史状态、不同客户端登录条件和默认引擎矩阵。

<a id="evidence"></a>

## 8　本轮验证记录

### 8.1　正式检查

| 范围 | 实际执行结果 |
| --- | --- |
| Rust 格式与静态检查 | `cargo fmt --all -- --check` 通过。Release 工作区 Clippy 含所有目标并将 warning 当错误，排除浏览器 WASM 包，通过 |
| Rust Release 工作区 | 337 通过、0 失败、13 忽略、1 项显式过滤。浏览器核心独立编译 |
| Debug files / store / ffi | 108 通过、0 失败、1 忽略。对应 17、31、60 项通过 |
| Agent 文件服务专项 | Debug 9 通过，其他 33 项由过滤器排除 |
| 独立 ICE 与媒体补测 | FFI 迟到回执 1 项通过。用本次 Release 媒体测试程序单线程补跑 5 项通过，包含 H.264 SDR 往返、Windows 预录帧、静态 RGB 转运动、隐藏恢复和指针通道兼容 |
| Flutter 默认套件 | 格式检查 162 个文件，0 改动。`flutter analyze --no-pub` 无问题。`flutter test --no-pub` 277 通过、5 跳过 |
| Flutter 原生验收 | Debug 文件面板 4 通过。Release 指定的屏幕墙、校验器、UI 和面板共 69 通过、3 条件跳过。两种原生模式均实际跑到面板拖放 |
| Web 与 Pi | `tsc --noEmit`、ESLint、Prettier、两页 HTML 格式、Vite 生产构建、Pi 类型检查均通过。Chrome 运行 `files-cancel` 与 `files-resume` 均通过 |
| 浏览器 Rust 核心 | `wasm32-unknown-unknown` Release 离线构建通过。使用本地已有的 C 工具包装脚本 |

各套件存在重叠，不能将通过数直接相加。独立补跑的 6 项原本属于忽略项。尚未覆盖的包括真实屏幕采集、硬件编解码组合、交互式输入及普通用户 PTY 环境。[真彩切换测试](../apps/agent/tests/desktop_transport.rs#L942)依赖 NVDEC 4:4:4 和交互显示，本轮显式过滤。媒体测试出现 OpenH264 参数调整和连续跳帧警告，断言通过，不足以判断实机帧率。

本机未找到 [Web 构建脚本](../tools/m4/build-web.sh#L5)要求的 `wasm-bindgen 0.2.130` 命令。Vite 与浏览器测试使用已有 `apps/web/public/core` 绑定。本轮分别验证了 Rust WASM 编译和前端使用已有绑定，未验证从新 WASM 重新生成绑定后的完整打包流程。未做跨公网、跨平台 3×3、移动实机、32 路压力、实机掉电恢复或全面安全审计。

### 8.2　可复查命令

以下记录主要检查命令。Windows 原生工具链使用工作区既有配置和已缓存依赖。Flutter 原生专项另设置独立临时 `NEXDESK_DATA_DIR`、对应构建的 `NEXDESK_FILE_PANEL_TEST_AGENT`、`NEXDESK_REQUIRE_NATIVE_TEST=1`，通过 `--dart-define=NEXDESK_CORE_LIBRARY=...` 指定同一配置的动态库。

```powershell
cargo fmt --all -- --check
cargo clippy --release --offline --workspace --exclude nexdesk-browser-core --all-targets --locked -- -D warnings
cargo test --offline --locked -p nexdesk-files -p nexdesk-store -p nexdesk-ffi --no-fail-fast
cargo test --offline --locked -p nexdesk-agent --bin twinsill-agent file_service::tests
cargo test --offline --release --workspace --exclude nexdesk-browser-core --locked --no-fail-fast -- --skip true_color_can_switch_without_reconnecting
cargo test --offline --locked -p nexdesk-ffi --lib -- --ignored --exact rpc::tests::a_late_reply_does_not_interrupt_the_next_request
cargo build --offline --release --locked --target wasm32-unknown-unknown -p nexdesk-browser-core
git diff --check
```

```powershell
Push-Location apps/desktop
dart format --output=none --set-exit-if-changed lib test test_support
flutter analyze --no-pub
flutter test --no-pub --reporter expanded
Pop-Location

Push-Location apps/web
npx.cmd tsc --noEmit
npm.cmd run lint
npm.cmd run format
node_modules/.bin/prettier.cmd --check tests/files-cancel.html tests/files-resume.html
npm.cmd run build -- --outDir ../../target/review4-vite
Pop-Location

Push-Location extensions/pi
npm.cmd run check
Pop-Location
```

### 8.3　额外诊断与证据强度

| 诊断方法 | 做了什么 | 可以据此判断什么 |
| --- | --- | --- |
| 原生拖放对照 | 复用[真实夹具](../apps/desktop/test/file_panel_acceptance_test.dart#L130)的连接、审批、拖放、冲突选择及退出流程，在临时副本中把单文件改为含普通文件和长名称文件的目录。Release 两种连接各执行一次 | 实际界面成功文案与目标文件清单不符。属于本机回环和真实文件系统证据 |
| Rust 9 个临时诊断用例 | 在 `target/` 复制当前 FFI 源和事件模块，附加测试，使用项目实际库、临时目录、可控 RPC、虚拟时钟及独立 SQLite 子进程 | 覆盖目录变化、长文件名、清理、核对、建目录、背压、列表裁剪、顺序保护和分页耗时。没有模拟公网网络栈 |
| Flutter 3 个临时诊断用例 | 实际任务中心配合延迟回执与快照，并比较地址键 | 证明状态与调度在给定顺序下的变化，不能由此估算生产触发频率 |
| Chrome 组件实验 | 本地 Vite、独立临时配置、真实 React 组件，文件 RPC、选择器与写入流使用可控替身。远控实验以临时模块导出 Workspace，模拟显示器和文本请求 | 验证用户可见状态、提交参数和顺序。没有向真实主机发送文字或切换分辨率 |

临时诊断用于记录现象。执行完成不代表缺陷已消失。部分断言专门等待当前错误提示出现。它们没有替换项目正式测试，建议按下一节把正确行为固化为回归用例。

<a id="plan"></a>

## 9　建议下一轮按业务后果实施

1. **先保住文件内容和任务范围。** 为 P1-1、P1-2 添加失败用例，固定复制清单，明确不支持项，保护已确认目标。验收必须比对文件集合及内容，保留 4,097 项父目录单选和已确认目标不重传两个旧用例。
2. **统一任务归属与重试结果。** 将 P1-3、P2-1、P2-2 一起处理。抽屉与面板清理范围一致，失效会话不计入发送名额，待核对结果跨尝试保留。新一轮开始前先确定旧任务是否已经落盘。
3. **补齐 Web 异步结果的归属。** P1-4 先区分本地保存与取消，随后保护显示器选项和输入草稿。把现有两个 HTML 页面及新增延迟回执场景纳入 CI。
4. **再处理存储和目录操作的幂等性。** 明确同一配置可由哪些进程写入。按支持范围决定是否持久化操作版本。为建目录重试保留同一业务编号并定义过期行为。
5. **发布前验证交付内容。** 核对五个未跟踪的源码和测试文件，使用新生成的 WASM 绑定做一次完整构建，补硬件、双机、移动和真实中继验收。收集首帧、文件打开与提交耗时、取消延迟及队列积压，再决定后续性能优化。

当前架构可继续沿用。下一轮最有价值的工作是让**原始选择、已确认落盘、当前尝试、用户看到的结果**能够逐项对上。验收以文件系统事实和真实用户动作收尾。
