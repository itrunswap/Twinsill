# 邻窗 Twinsill 阶段四后项目复核

> 下文保留修复前的复现记录。后续处理见[四阶段修复与复测结果](project-recheck-fixes-2026-12-15.md)。

2026-12-15 · Windows 工作区 · `main` 基线 `01e31cc`，包含复核开始时的 80 个已修改文件、21 个未跟踪文件。本文中的行号对应这份工作区快照。只做审查和隔离测试，未改产品代码。

## 发布判断

**建议暂缓发布。** 在真实 Flutter 会话组件搭配模拟接收端的测试中，本地密码框仍可见时，远控画布重新取得了焦点，测试按键被发给原会话或刚加入的另一台设备。建议优先修复这条输入路径，再处理授权范围、接收状态和文件替换等问题。现有自动化测试通过，仍未覆盖这类跨窗口和异步时序。

| 等级 | 数量 | 判断依据 |
| --- | ---: | --- |
| P0 | 1 | 本地弹窗输入可能被发送给远端，作为发布阻断项 |
| P1 | 7 | 涉及授权、接收状态、共享屏幕选择、误操作、数据覆盖或会话丢失 |
| P2 | 13 | 影响兼容性、状态一致性、可用性或故障恢复，部分需要真机复现 |

下文按独立问题计数。**实测**指在组件、模拟通道或浏览器测试中实际观察到所述行为，影响范围以测试边界为准。**代码路径**指已核对触发条件、调用顺序和结果，未完成真实设备端到端复现。**待验证**表示存在相应条件或超时窗口，实际影响取决于设备与环境。旧版已知限制另列，不重复计数。

## P0 · 本地弹窗输入可能进入远控会话

### P0-1　恢复窗口或新增标签会把焦点从本地表单抢回远端画布【实测】

**复现。** 打开可控会话 7，点独立远控窗的加号。分别将光标放在近期设备搜索框和通过 ID / IP 添加的密码框。保持弹窗打开，执行下列操作之一，再发送一个测试键 J。

| 事件 | 本地输入框 | 画布 | 模拟接收端 | 两个平台、两种输入框 |
| --- | --- | --- | --- | ---: |
| 保持窗口与标签不变 | 持有焦点 | 无焦点 | 无事件 | 4 项对照通过 |
| 窗口失活后恢复 | 失去焦点 | 有焦点 | 会话 7 收到按下和抬起 | 4 项失败 |
| 收到新增会话 8 的平台消息 | 失去焦点 | 有焦点 | 会话 8 收到按下和抬起 | 4 项失败 |

平台为 Flutter Windows、macOS 测试变体。测试只发送模拟按键，未输入真实密码，未连接实际远端。**已证实按键进入发送接口，不能据此断言发生过真实密码泄露。**

**成因。** [窗口恢复和标签激活](../apps/desktop/lib/lan/session_screen.dart#L277)在恢复时或下一帧主动调用 `requestFocus()`，检查了会话状态，却没有核实顶层路由和当前输入框。[标签栏快捷键检查](../apps/desktop/lib/lan/session_deck_screen.dart#L375)只约束标签栏处理。[画布与剪贴板绑定](../apps/desktop/lib/lan/session_screen.dart#L1031)和[最终发送入口](../apps/desktop/lib/lan/session_screen.dart#L1085)没有共同的弹窗阻断条件。

**建议。** 在窗口级统一计算可接收远控输入的状态。进入本地弹窗时先释放已按键、停止输入法组合和在途粘贴，暂停画布和剪贴板绑定。恢复窗口、切标签以及延迟回调执行时都应重新检查顶层路由、原焦点和会话是否仍有效。禁止新输入时保留释放事件通路，避免卡键。不能只给某个加号按钮加判断。

**验收。** 将上述 12 个场景固定为回归测试，断言焦点仍在原输入框、两个接收端均无输入。补测嵌套确认框、中文组合、弹窗期间粘贴、关闭弹窗后恢复控制，以及屏幕墙和文件路径输入场景。真机复测只用测试文本。

## P1 · 建议在下一轮发布前处理

### P1-1　旧的文本剪贴板授权被沿用到图片能力【代码路径】

[授权要求 SEC-02](features.md#L28)规定能力提升需要新授权。当前[能力声明](../apps/desktop/lib/lan/native_collaboration.dart#L13)将原来的文本剪贴板扩展为文本与按需图片，仍使用数值 2。[可信记录](../crates/nexdesk-store/src/trusted.rs#L67)保存能力位，没有区分新旧授权范围。[被控端复用授权](../apps/agent/src/desktop_host.rs#L520)在原记录覆盖所需能力时直接通过。[能力通告](../apps/agent/src/desktop_session.rs#L846)和[请求校验](../apps/agent/src/collaboration.rs#L541)都复用了同一权限。

在旧可信记录仍有效、两端支持媒体剪贴板、相应会话已建立的条件下，原先只确认过文本的用户可能没有再次确认图片权限，主控可[按需取回图片](../apps/desktop/lib/lan/session_tools.dart#L222)。这里没有观察到自动读取全部图片。

**建议与验收。** 独立记录图片授权或引入授权版本，旧记录迁移为仅文本。在能力通告及实际执行两处校验。覆盖旧库升级、仅可信策略、明确授权、撤销和旧客户端兼容。

### P1-2　接收设置超时后，界面可能仍显示关闭，接收端却已启用【实测】

用模拟接收端让设备 ID 接收与局域网接收初始均关闭。启用局域网接收，客户端第 12 秒提示超时，第 13 秒接收端成功应用并回执。到第 43 秒，接收端状态仍为已启用，界面仍显示关闭且地址为空。测试未打开真实网络端口。

[设置保存](../apps/desktop/lib/lan/host_controller.dart#L509)在[请求超时](../apps/desktop/lib/lan/host_controller.dart#L1224)后不再等待该请求，[迟到回执](../apps/desktop/lib/lan/host_controller.dart#L1266)失去接收方。[Agent 应用配置](../apps/agent/src/receivers.rs#L163)仍可能完成。旧状态全关时，[周期刷新](../apps/desktop/lib/lan/host_controller.dart#L337)又会提前退出。

**建议与验收。** 超时显示“正在确认实际接收状态”，主动回读 Agent 的生效配置和监听地址。用进程序号和配置版本屏蔽旧结果。覆盖延迟启用、延迟关闭、连续两次反向操作和 Agent 重启。

### P1-3　WebRTC 指定的初始屏幕消失后会改选另一块屏幕【实测】

指定 `screen:8`，拔屏后只剩 `screen:7`。直接调用 [HostSource.resolve](../apps/desktop/lib/lan/host_controller.dart#L44)，WebRTC 返回 `screen:7`。Native UDP 对同一缺失选择返回空值，显式系统选择器仍保留。[设置页](../apps/desktop/lib/settings/settings_page.dart#L661)提示原选择已不可用，但[刷新流程](../apps/desktop/lib/lan/host_controller.dart#L268)可将新的目标传给 [Agent](../apps/agent/src/desktop_host.rs#L1257)。

选择的是初始共享屏幕，并非永久限制会话只能看到该屏。风险在于连接开始时出现非预期桌面。测试验证了选择结果，未实际发送画面。

**建议与验收。** 仅自动模式可以改选首屏。指定屏幕缺失时保留原值，提示重新选择，允许无关的纯文件会话继续。两种引擎都覆盖拔插、恢复、自动选择和系统选择器。

### P1-4　粘贴等待期间，鼠标操作可越过尚未释放的 Ctrl【实测】

Windows 模拟中让 Ctrl+V 的剪贴板准备保持等待。松开按键再单击，最后完成准备。接收端顺序为 `Ctrl↓ → 鼠标↓ → 鼠标↑ → V↓ → V↑ → Ctrl↑`。用户的普通单击可能变成 Ctrl 加单击，后续文字也可能落在刚切换的目标。

[粘贴和按键处理](../apps/desktop/lib/lan/remote_surface.dart#L547)经过[异步队列](../apps/desktop/lib/lan/remote_local_ime.dart#L186)，[指针输入](../apps/desktop/lib/lan/remote_surface.dart#L668)走另一条路径。

**建议与验收。** 让可能改变目标的点击、滚轮与粘贴共用顺序约束，或在新点击时取消未完成的粘贴并先释放修饰键。验证慢剪贴板、取消、跨会话切换和异常返回，确保按钮与修饰键成对释放，避免延迟期间堆积移动事件。

### P1-5　取消图片发送后，已发出的最后一批仍有机会写入远端剪贴板【实测】

模拟 3 字节负载，在最后一批请求发出后阻塞回执。取消后 V 键被拦下，模拟端提交次数为 0。解除阻塞后提交次数变成 1。测试使用模拟后端，未改写真实系统剪贴板。

[取消处理](../apps/desktop/lib/session/clipboard_image_transfer.dart#L17)可以结束本地等待，[写入撤销回调](../apps/desktop/lib/session/clipboard_image_transfer.dart#L73)用于取回到本机的方向。发送到远端时，[最后一批](../apps/desktop/lib/lan/clipboard_transfer.dart#L218)经 [FFI](../crates/nexdesk-ffi/src/collaboration/png.rs#L169)携带完成标志，[Agent](../apps/agent/src/collaboration/clipboard.rs#L508)可能已开始提交。现有[取消用例](../apps/desktop/test/clipboard_media_test.dart#L547)阻塞的是非最后一批。

**建议与验收。** 明确取消截止点，提交前可以丢弃暂存，进入提交阶段后显示“正在提交”或“结果待确认”。避免对已完成的系统写入承诺回滚。覆盖单批、多批、末批超时、失焦和会话关闭。

### P1-6　文件替换的确认数量可能小于实际执行范围【实测】

目标目录有四页，第一页存在 `a.txt`，第四页存在 `z.txt`。同时上传这两个文件时，界面已加载三页，[弹窗](../apps/desktop/lib/transfer/transfer_conflicts.dart#L55)显示“有 1 个同名项目”。选择替换后，实际发出的命令为 `items=[a.txt,z.txt], conflict=replace`。模拟通道记录到两个文件共用替换策略，未写入真实文件。默认策略仍是保留两份。

[分页加载](../apps/desktop/lib/transfer/dual_pane_file_browser.dart#L460)只维护已读条目，[重名检测](../apps/desktop/lib/transfer/dual_pane_file_browser.dart#L824)直接取当前列表，[传输提交](../apps/desktop/lib/transfer/dual_pane_file_browser.dart#L887)把选择用于整批。当没有发现任何重名时默认保留两份。最危险的情况是同时存在已发现和未发现的冲突。

**建议与验收。** 对本次选中的名称单独查询目标端。只替换已确认的项目，执行时遇到新增冲突应再次确认或保留两份。无需全量加载大目录。覆盖上传、下载、剪贴板、第四页重名和确认后目录变化。

### P1-7　移入屏幕墙时，来源标签可能先关闭，目标拒收后会话被停止【代码路径】

屏幕墙已有会话 A，打开关闭确认框，先不确认。在独立远控窗将 B 移入墙，再取消关闭。此时[墙窗口拒绝新增](../apps/desktop/lib/wall/wall_window_screen.dart#L177)，[确认状态](../apps/desktop/lib/wall/wall_window_screen.dart#L232)会一直持续到用户决定。

[来源标签](../apps/desktop/lib/lan/session_screen.dart#L707)先解绑纹理、移交所有权。[Windows](../apps/desktop/windows/runner/flutter_window.cpp#L917) 与 [macOS](../apps/desktop/macos/Runner/MainFlutterWindow.swift#L598) 将转交消息发给主窗后即可返回成功。[主窗](../apps/desktop/lib/ui/app_shell.dart#L202)异步处理移入，[明确拒收时](../apps/desktop/lib/ui/app_shell.dart#L711)会停止 viewer。来源窗口已按成功处理，无法走原有失败恢复逻辑。无插件回退分支与明确拒收分支不同。

**建议与验收。** 在目标明确接收前保留来源标签与 viewer 的所有权，保持任一时刻仅有一个渲染回调。拒收或超时要恢复原标签、纹理和输入状态。覆盖关闭确认、满 16 路、最后一个标签、迟到确认与目标窗口退出。

## P2 · 一致性、兼容性与恢复能力

### 键盘、输入法与剪贴板

| 编号与证据 | 现象及原因 | 建议与回归条件 |
| --- | --- | --- |
| P2-1　实测 | [设置](../apps/desktop/lib/settings/settings_editors.dart#L51)接受 Shift+F。[本机输入法分支](../apps/desktop/lib/lan/remote_surface.dart#L441)先消费可打印字符，未进入会话快捷键。Windows 和 macOS 变体中，本机模式回调 0 次，远端模式 1 次。 | 明确 Shift 加字母与输入大写的优先级。可以禁止录入不可用组合，或在非组合态优先匹配明确绑定。回归中文候选、普通大写和快捷键。 |
| P2-2　代码路径 | [远控窗](../apps/desktop/lib/lan/session_screen.dart#L936)与[墙内焦点视图](../apps/desktop/lib/wall/focus_session_view.dart#L102)各自保存临时输入法模式。[移交通道](../apps/desktop/lib/lan/session_window.dart#L179)和[墙内会话](../apps/desktop/lib/wall/wall_session.dart#L580)携带暂停与剪贴板状态，未传递该覆盖值。同一连接往返后可能回到全局偏好。 | 传递可空的会话覆盖值，空值继续跟随全局。群控时临时强制远端模式，退出群控后恢复。 |
| P2-3　代码路径 | 同时有图片和文本时，[Windows](../native/windows/clipboard.cpp#L87) 与 [macOS](../native/macos/clipboard.m#L8) 的格式判定优先选择图片。[Agent](../apps/agent/src/collaboration/clipboard.rs#L192)和[客户端](../apps/desktop/lib/session/session_clipboard.dart#L178)按单一格式处理，明确选择文本也可能失败。 | 保留文件路径隔离。对同时含图片与纯文本的内容，明确选择文本时单独验证文本可用性和剪贴板版本。 |

### 文件、设备与被控端状态

| 编号与证据 | 现象及原因 | 建议与回归条件 |
| --- | --- | --- |
| P2-4　实测 | [双栏多选](../apps/desktop/lib/transfer/dual_pane_file_browser.dart#L1393)经[传输中心](../apps/desktop/lib/transfer/transfer_center.dart#L433)向模拟原生端提交了 129 项。[原生上限](../crates/nexdesk-ffi/src/file_transfer.rs#L928)为 128 项，长文件名还可能提前触及[普通命令 12 KiB 上限](../apps/desktop/lib/lan/native_collaboration.dart#L160)。 | 同时按项目数、编码后的命令字节数预检。分批时保留冲突确认范围、已完成数和取消语义。覆盖 128、129 和多字节长文件名。 |
| P2-5　待验证 | [共享根路径映射](../crates/nexdesk-files/src/root.rs#L233)按路径组件做字面前缀比较。大小写不敏感的卷上，手动输入的共享根与系统剪贴板返回路径若仅大小写不同，合法文件也可能被拒绝。 | 在真实 Windows 和 macOS 卷上验证。保留固定目录句柄、链接限制和逐级检查，结合根目录标识判断，不能简单把全部路径转成小写。 |
| P2-6　实测 | [历史设备](../apps/desktop/lib/devices/device_history.dart#L80)每次取相同的前 12 台进行状态查询。[目录记录](../crates/nexdesk-store/src/directory.rs#L25)可达 32 台。顺序不变时，模拟 3 次刷新共 36 次查询，仅涉及 12 台，其余 20 台在该路径上可能长期未知或过期。 | 保持单轮查询预算，优先当前可见条目，再用轮转补齐。覆盖本机过滤、来源切换和在线筛选。 |
| P2-7　代码路径 | [显示器发现](../apps/desktop/lib/lan/host_controller.dart#L414)把子进程异常、解析失败和 6 秒超时都转换成空列表。[刷新流程](../apps/desktop/lib/lan/host_controller.dart#L268)可能发送空源，由 [Agent](../apps/agent/src/receivers.rs#L75)清掉当前选择。界面难以区分暂时失败与实际无屏。 | 明确区分发现失败、无屏、权限拒绝。暂时失败时保留原选择，等待 Agent 重新验证，权限拒绝仍应停止共享。 |

### Native UDP、媒体和恢复

| 编号与证据 | 现象及原因 | 建议与回归条件 |
| --- | --- | --- |
| P2-8　待验证 | 主控[等待首帧](../crates/nexdesk-media/src/native_receive.rs#L226)预算为 [4 秒](../crates/nexdesk-media/src/native_receive.rs#L26)，被控[启动总预算](../apps/agent/src/desktop_session.rs#L678)为 14 秒，包含 ICE 等步骤。macOS 的[发现](../native/macos/event_capture.m#L171)、[启动采集](../native/macos/event_capture.m#L227)和[首张图像](../crates/nexdesk-media/src/macos_capture.rs#L237)分别可能等待约 2 秒。两个计时起点不同，慢启动时主控可能先退出。 | 记录 ICE 选路、启动、采集、编码、收到首包、解码的时间。分别注入慢启动与完全无帧，按阶段进度统一期限。现有证据不能把此前 Mac 崩溃归因于这个时间差。 |
| P2-9　代码路径 | [续连错误分类](../crates/nexdesk-ffi/src/desktop.rs#L1258)对部分网络错误重试，但本地候选收集失败或超时会直接返回。[局域网](../crates/nexdesk-session/src/lan.rs#L482)及[设备 ID](../crates/nexdesk-session/src/lan.rs#L570)准备阶段的暂时错误可能提前耗尽恢复机会。 | 只对尚未提交最终握手、凭据仍可用的瞬时错误做有界重试。验证网络切换、用户拒绝、凭据已消耗和主动取消。 |
| P2-10　代码路径 | [TURN 响应分类](../crates/vendor/turn/src/client/mod.rs#L79)和[分配流程](../crates/vendor/turn/src/client/mod.rs#L590)处理首次挑战后，第二次认证分配若收到 438，当前尝试结束。仅能中继的网络可能因此连接失败。 | 在原有总时限内按新 nonce 有界重试。模拟 401 → 438 → 成功、重复 438 和无效应答。此前出现过的 437 是另一类错误。 |

### Web 与 Pi

| 编号与证据 | 现象及原因 | 建议与回归条件 |
| --- | --- | --- |
| P2-11　实测 | Chrome 模拟本机目录 A 较慢，先点击 A 再点 B，B 已显示后 A 才完成，界面从 `local / B` 退回 `local / A`。[本机浏览](../apps/web/src/files.tsx#L573)缺少请求版本约束，[后续目录上传](../apps/web/src/files.tsx#L797)可能选错目录。 | 每次导航递增版本，只有当前请求能更新路径、内容和错误状态。复测返回上级、重新选根目录和取消。 |
| P2-12　实测创建请求，磁盘结果待验证 | [目录下载](../apps/web/src/files.tsx#L151)在[远端打开、校验和写入](../apps/web/src/files.tsx#L403)前就请求创建本地文件。Chrome 模拟第二项取消时，已请求创建 `save,a,b`，只有 a 完成保存。实际文件系统可能留下空文件。 | 推迟创建，分别记录已保存和可能残留项。只在确知由本操作新建且未被改动时清理。回归已有同名文件、取消和远端打开失败。 |
| P2-13　代码路径 | Pi 要求[核对 43 字符指纹](../extensions/pi/index.ts#L216)，[渲染](../extensions/pi/index.ts#L282)会按终端宽度截断，[确认操作](../extensions/pi/index.ts#L319)仍可执行。40 列终端无法一次看到完整内容。 | 指纹分行或提供完整查看页，显示不全时提示扩大终端。覆盖 40、43、80 列和运行中缩放。 |

## 复核范围和验证结果

| 范围 | 本轮验证 | 结果 |
| --- | --- | --- |
| Rust 工作区 | `cargo fmt --all -- --check`，`cargo clippy --release --offline --workspace --exclude nexdesk-browser-core --all-targets --locked -- -D warnings` | 通过 |
| Rust Release 测试 | `cargo test --offline --release --workspace --exclude nexdesk-browser-core --locked --no-fail-fast` | 405 通过，0 失败，13 忽略。未手工跳过真彩切换测试 |
| 浏览器 Rust 核心 | `cargo build --release --offline --locked --target wasm32-unknown-unknown -p nexdesk-browser-core` | 首次缺少 clang 路径，指定本机已有 clang 与 llvm-ar 工具后通过 |
| Flutter 桌面端 | `dart format --output=none --set-exit-if-changed lib test test_support`，`flutter analyze --no-pub` | 196 个文件无需格式化，静态分析通过 |
| Flutter 原有全套测试 | `flutter test --no-pub` | 546 通过，0 失败，5 跳过 |
| Windows 原生相关子集 | 使用本地 Release DLL、Agent 及隔离数据目录，复测剪贴板、原生校验、文件面板、屏幕墙等 | 139 通过，4 跳过。和全套测试有重叠，不累加 |
| Web | `npm.cmd run lint`、`npm.cmd run format`、`npm.cmd run build -- --outDir ../../target/review4-web` | 检查、TypeScript 和 Vite 构建通过 |
| Chrome | 原有 `files-resume.html`、`files-cancel.html` | 两页均通过。注入额外延迟及创建记录后发现 P2-11、P2-12 |
| Pi | `npm.cmd run check` | 通过 |
| 工作区约束 | `git diff --check`，桌面端排除 mobile 扫描 Material 图标，核对 Flutter 清单及锁文件、Cargo.lock | 通过，禁用图标引用 0 处，指定清单及锁文件无差异 |

**额外测试单独统计。** 临时的焦点用例按正确行为断言，12 项中 8 项失败。另有 11 项 Flutter 诊断用例按实际异常现象断言，运行成功表示复现成功，修复后需要反转为正确行为断言。它们位于本地构建目录，未加入正式测试集。Chrome 增量测试用模拟文件句柄复现问题，未访问用户真实文件。

### 证据边界

- Rust 忽略项涉及交互桌面、系统编码器、本地 ICE、PTY 等条件。Windows 平台变体与 macOS 平台变体均在 Windows 环境运行。未在 Mac、Linux、Android、iOS 真机完成原生构建与端到端互控。
- 本轮没有重新生成 Web 的 JS 绑定，环境缺少 `wasm-bindgen` 命令。Chrome 页面使用已有 `apps/web/public/core` 资源。新 Rust 核心编译和现有浏览器测试分别通过，二者联合验证仍待完成。
- [CLI](../apps/cli/src/main.rs#L108) 与 [Pi 桥接](../extensions/pi/index.ts#L111)依赖[传输引擎默认值](../crates/nexdesk-core/src/lib.rs#L32)，与手动切换引擎的桌面端可能不一致。需按客户端和被控端配置做兼容测试。
- [Android](../apps/desktop/android/app/src/main/kotlin/dev/nexdesk/nexdesk_desktop/MainActivity.kt#L209) 与 [iOS](../apps/desktop/ios/Runner/AppDelegate.swift#L223) 内嵌页面的导航策略需配合 [Web 下载回退](../apps/web/src/files.tsx#L665)验证无保存选择器时的实际保存结果。暂不判断移动端下载一定失败。
- [Mac 打包脚本](../tools/release/package-macos.sh#L69)中存在临时签名预览路径。未对新包做覆盖安装、重新授权或分析新的崩溃报告。此前 M2 的权限和崩溃问题不计为本轮新复现。
- 既有[跨进程共用 SQLite](project-deep-review-after-step4-2026-12-13.md#origin)和[保留两份建目录超时重试](project-deep-review-after-step4-2026-12-13.md#mkdir)单列保留。本轮未重做 20 GiB 慢盘、信令多实例、Agent 输出背压或生产网络长时间压测。工作区测试不等于对所有部署方式、每行代码和所有设备作出无缺陷保证。

## 建议修复顺序

1. **优先阻断误输入。** 先将 P0-1 复现用例纳入正式测试，再修复焦点和发送条件，同时处理 P1-4 的异步输入顺序。对 Windows 控制 Mac、Mac 控制 Windows、Windows 互控分别验证本机与远端输入法、切窗和新增标签。
2. **保护用户确认范围。** 优先解决 P1-6 的未完整确认替换和 P1-1 的历史授权，再处理 P1-2、P1-3 的被控状态。验收时使用旧版配置、模拟延迟和双显示器。
3. **保证操作结果一致。** 修复 P1-5 和 P1-7，覆盖取消、拒收、回执丢失与重复消息。以远端最终状态和仍存活的会话数作为验收依据。
4. **分模块处理 P2。** 优先解决错误目录、批量传输上限和刷新失败，再安排真实平台的网络、编解码、权限和移动端验证。发布前使用新生成的 Web 绑定重跑浏览器回归。
