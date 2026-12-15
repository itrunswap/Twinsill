# NexDesk 桌面端复核 · 添加设备、跨窗口连接与远控输入

2026-12-15 · Windows 工作区 · 基线 `7d7f7f5` 加当前未提交改动

## 修复进展（2026-12-15）

本报告列出的 3 组 P1 和 9 组 P2 已在当前工作区修复。下方保留修复前的复现条件、原始行号和验证记录，便于对照回归。P1 已覆盖单选隐藏目标、跨窗口保存密码偏好和本机直输时的文字与按键顺序。

| P2 | 修复后行为 | 主要回归用例 |
| --- | --- | --- |
| 1、2、7 | 文件加号固定来源标签。仅回收已无使用者的临时伴随连接。关窗会使迟到表单失效，确认期间新增标签需再次确认。近期设备随标签增删更新。 | [文件标签](../apps/desktop/test/file_transfer_deck_test.dart)、[远控标签](../apps/desktop/test/session_deck_test.dart)、[屏幕墙与主窗](../apps/desktop/test/wall_window_test.dart) |
| 3、4 | 保存密码失效时在来源窗口允许一次手动更正。指纹变化不触发密码重试。核对期间连接结束或超过 17 秒，仅撤销该次核对并释放连接占用。密码输入不受核对期限限制。 | [跨窗验证及超时](../apps/desktop/test/wall_window_test.dart) |
| 5、9 | 复用成功后才保存分组。非空分组未命中记录时返回失败。异步更新电脑名和系统信息需同时匹配设备身份及当前连接代次。 | [会话复用](../apps/desktop/test/wall_window_test.dart)、[LAN 和 ID 存储](../crates/nexdesk-store/src/lib.rs) |
| 6、8 | 键盘及按钮粘贴共用首行解析，旧剪贴板请求不会覆盖新输入。清空后结合新按键及编辑状态识别同前缀短语，继续过滤旧回调。 | [添加设备](../apps/desktop/test/add_device_dialogs_test.dart)、[输入法](../apps/desktop/test/remote_ime_test.dart) |

本轮 Flutter 常规运行 423 项通过，使用新构建的 Windows Release DLL 和回环 Agent 补跑 5 项通过，合计 428 项。Rust 相关测试共 210 项通过，含单独运行的 ICE 回执测试。Agent 的 shell 撤权测试要求普通用户和 PTY 环境，本轮沿用默认忽略。Dart 格式、Flutter 静态分析、Rust 格式、Store 和 FFI 的 Release Clippy 均通过。

跨窗竞态和中文输入法使用可控的模拟事件复现。本轮未进行双机中文输入法实测或 macOS、Linux 原生编译。

## 修复前结论

仍有 **3 组 P1、9 组 P2**。P1 会影响连接目标、密码保存意愿或输入顺序，建议在发给用户测试前优先修复。P2 包括特定时序下的交互阻塞、状态错位和数据一致性问题。编号按共同原因归类，关联表现合并计算。

本轮覆盖设备页与命令面板、独立和内嵌屏幕墙、远控与文件标签页，以及相关的原生分发、输入法、历史记录、文件传输和 SQLite 写入。复核基于现有代码与新增的临时诊断，未改动业务逻辑或正式测试。项目中与这批工作区改动无关的服务、移动端、Web 和发布流水线未逐项重审。

### 上轮修复复查

| 项目 | 本轮核对结果 |
| --- | --- |
| 多选计数 | 全量可选目标按连接键去重，筛选结果只影响全选。搜索无结果时已选项保留，分母正确。单选行为另见 P1-1。 |
| 粘贴按钮 | 空值、空白、无数字和平台异常保留输入。邀请信息仅取首行，IP 按 100 字符裁切。键盘粘贴另见 P2-6。 |
| 验证与关窗 | 已经打开关窗确认时，新到的验证请求会被拒绝。远控菜单关闭与输入释放、原生返回 false 的提示均有用例。仍需覆盖异步打开表单的路径。 |
| 细节与归属 | 文件窗缓存校验器、无历史先显示 ID、菜单省略、表单互切去除旧预填均已接入。新连接被本地墙拒收时，仅回收新 viewer 一次，未写分组。复用已有会话另见 P2-5。 |

## P1 · 建议优先修复

### P1-1　单选弹窗会连接已被搜索隐藏的设备

**复现**　在独立远控窗或文件窗的近期单选弹窗选中 A（731048295），搜索 B（832000）或输入无匹配内容，按回车。两种情况下按钮都可用，提交结果均为 A。使用已保存密码时，可能直接发起与 A 的连接。

**原因**　[近期选择器](../apps/desktop/lib/connection/recent_device_picker_dialog.dart#L49) 的提交从全部可用设备取值。搜索只改变可见行，[按钮和回车](../apps/desktop/lib/connection/recent_device_picker_dialog.dart#L92) 仍使用原选择。多选有总数提示，单选没有提示隐藏目标。

**建议与验收**　单选时，目标离开可见且可选集合即清除选择，提交前再次校验。搜索 B 或无匹配后回车都不应建连，明确选择 B 才提交 B。多选继续允许跨筛选保留选择。

### P1-2　关闭保存密码后，已打开的远控窗重连仍可请求保存

**复现**　窗口启动时保存密码开启，随后把模拟后端的当前偏好改为关闭。旧窗口点加号仍显示已勾选，断线重连仍显示可用的“记住密码”。勾选并提交后，模拟原生入口收到 `remember=true`。验证止于调用参数，未用实际用户密码做持久化实验。

**原因**　[主窗偏好应用](../apps/desktop/lib/ui/app_shell.dart#L1561) 广播输入法、标签与主题，未同步保存密码偏好。[远控窗重连](../apps/desktop/lib/lan/session_screen.dart#L310) 读取启动偏好后直接调用原生，绕过主窗新建连接的最新偏好检查。[Rust 写入入口](../crates/nexdesk-ffi/src/desktop.rs#L1142) 根据请求中的记住标志决定是否传入密码。

**建议与验收**　同步保存密码设置到已开窗口，重连提交前读取最新策略，并在实际保存时校验。覆盖开窗后关闭设置、弹窗在途时关闭设置、关闭后重新打开。关闭自动保存与主动忘记旧密码分开处理。

### P1-3　本机输入法下，回车能越过已经上屏的文字

**复现**　模拟 Windows 本机直输，延迟第一笔文字回执。依次上屏“甲”“乙”并按回车。回执前记录到 `[甲, Enter]`，回执后变为 `[甲, Enter, 乙]`。已确认发送端乱序，未对真人远端应用做输入实验。聊天框可能提前发送半句话。

**原因**　[文字增量](../apps/desktop/lib/lan/remote_local_ime.dart#L178) 逐笔等待 [文本 RPC](../apps/desktop/lib/lan/session_tools.dart#L114) 返回。[物理按键](../apps/desktop/lib/lan/remote_surface.dart#L354) 则直接发送，前一笔等待期间无法保证相对顺序。

**建议与验收**　让同一会话中已确认的文字与回车、退格、方向键等编辑动作按触发顺序发送。组合态按键仍交给输入法，失焦释放和会话终止保持即时。模拟首笔阻塞后，断言文字、按下和抬起的先后顺序，并验证切换 viewer 后不发送旧操作。

## P2 · 需要补齐的边界

### P2-1　文件加号的来源标签会漂移，来源关闭后仍可保留新连接

- [文件窗](../apps/desktop/lib/transfer/file_transfer_deck_screen.dart#L170) 在弹窗返回后才读取 `_active`。从 7 开始选择，期间新增 8、关闭 7，原弹窗仍可提交，实际请求带的是 8。验证和错误提示可能归到另一标签。
- [主窗复用文件会话](../apps/desktop/lib/ui/app_shell.dart#L743) 时等待伴随连接。[管理器](../apps/desktop/lib/transfer/file_session_manager.dart#L139) 在成功时直接登记会话，[展示前](../apps/desktop/lib/ui/app_shell.dart#L776) 才检查来源是否存活。模拟关闭来源 107 后，108 建连成功但没有打开窗口，只收到 107 的停止调用。再次请求同一目标直接复用 108，确认连接仍存活。
- 建议在点击时固定来源 ID 和请求标识，每次异步返回检查归属。区分已存在、共享等待、本次专属的新连接。只回收失去全部使用者的临时连接，补测两个请求共享同一伴随连接的情况。

### P2-2　关窗确认仍会被迟到的添加表单遮住

- [屏幕墙](../apps/desktop/lib/wall/wall_window_screen.dart#L120)、[远控窗](../apps/desktop/lib/lan/session_deck_screen.dart#L250)、[文件窗](../apps/desktop/lib/transfer/file_transfer_deck_screen.dart#L170) 均已复现。点击添加，阻塞历史读取，发起关窗确认，再让读取完成。三处均出现上层添加弹窗，原确认按钮命中数为 0。文件窗场景有一个进行中的传输。
- 另测得远控窗弹出“关闭全部标签”确认后收到新标签 8，点击确认只关闭了原标签 7。[关闭清单](../apps/desktop/lib/lan/session_deck_screen.dart#L193) 在确认前已固定，新标签仍留在窗口中。
- 建议开始关闭时令未完成的添加操作失效，取消关闭后允许重新发起。确认期间对新标签明确拒绝并由调用方回收，或暂缓接收并重新确认变更后的范围。不可静默断开未列入确认的新会话。

### P2-3　文件窗保存密码失效时，用户无法在原窗更正

- [文件窗地址表单](../apps/desktop/lib/connection/add_device_dialogs.dart#L167) 不收密码。[主窗](../apps/desktop/lib/ui/app_shell.dart#L569) 发现已记住密码后自动使用。[静默连接](../apps/desktop/lib/lan/connect_dialog.dart#L115) 遇错直接返回，普通连接已有的 [重新输入逻辑](../apps/desktop/lib/lan/connect_dialog.dart#L205) 没有复用。
- 模拟同一目标状态 4、14、21，三次均使用已保存密码，发给原窗的密码验证请求数为 0。即使提示“请手动输入”，重新输入相同 IP 仍会走保存密码。
- 建议对可重试的密码问题，在原窗提供一次明确的重新输入机会，取消后停止。不得对指纹变化套用密码重试。补测旧密码失败、新密码成功、用户取消和第二次失败。

### P2-4　指纹核对期间连接已结束，主窗仍拒绝新的连接请求

- [等待验证](../apps/desktop/lib/connection/window_connection.dart#L48) 仅监测来源窗是否存在。[静默连接轮询](../apps/desktop/lib/lan/connect_dialog.dart#L108) 在等待答复期间暂停，[主窗的连接中状态](../apps/desktop/lib/ui/workspace_connections.dart#L43) 持续占用。
- 模拟状态 12 弹指纹核对，再切换到状态 3，来源窗存活且不回复。推进 125 秒后，新请求仍收到“正在连接其他设备”，旧 viewer 未停止。Rust 的[等待信任期限](../crates/nexdesk-ffi/src/desktop.rs#L1048) 为 17 秒。
- 常规首次连接可以自动确认，见 [Dart 连接选项](../apps/desktop/lib/lan/native_desktop.dart#L282) 与 [Rust 条件](../crates/nexdesk-ffi/src/desktop.rs#L769)。本项仅针对实际进入人工核对的路径。建议并行监听连接终态，只撤销本次核对，丢弃迟到回复。密码输入尚未分配 viewer，不宜套用相同期限。

### P2-5　复用会话未成功仍写分组，零行写入也可能被当成成功

- 对已在独立墙的目标，从设备页提交带分组的连接。模拟 `selectSession` 返回 false，观察到新建连接 0 次、分组写入 1 次。[复用逻辑](../apps/desktop/lib/ui/app_shell.dart#L786) 忽略了选中结果，调用方随后[直接保存](../apps/desktop/lib/ui/app_shell.dart#L544)。正在加入屏幕墙的目标也被直接视为已复用。
- [分组保存](../apps/desktop/lib/ui/workspace_connections.dart#L152) 先查历史，再写库。如果中间记录被移除，[SQLite 条件插入](../crates/nexdesk-store/src/lib.rs#L962) 影响 0 行，仍返回成功。用当前 SQL 在内存中验证，LAN 与 ID 两种目标结果均为 0 行。
- 建议区分没有现成会话、复用成功、复用未完成和复用失败。明确成功后再改组。需要为墙内聚焦成功、弹出失败但仍可用的情形定义独立结果。非空分组写入检查受影响行数，缺失记录不得显示保存成功。

### P2-6　键盘粘贴与右侧按钮不一致，迟到的剪贴板还会覆盖新输入

- 直接调用 Flutter 标准 `EditableTextState.pasteText` 的键盘路径，带连字符的 ID 和两行邀请均得到空输入框，空格分隔的 ID 正常。[按钮](../apps/desktop/lib/connection/add_device_dialog.dart#L85) 会清洗内容，[输入格式器](../apps/desktop/lib/connection/add_device_dialog.dart#L49) 仅接受数字和空白。
- 延迟按钮的剪贴板读取，手动输入 832000111，再返回旧值 731048295，最终显示旧 ID。现有判断只检查当前 Tab 和 mounted。
- 建议让按钮与常规粘贴共享首行解析，保留普通逐键编辑的光标规则。读取前记录编辑版本和请求号，只允许最新且期间未编辑的回执生效。覆盖连续粘贴、切换 Tab 后返回和端口被手动修改的情况。

### P2-7　打开选择弹窗后新增标签，禁用状态未刷新

- 在远控标签页打开近期列表，由另一入口打开列表中的设备。实测原列表仍允许选中该设备并启用提交。主窗有重复目标拦截，此处确认的是 UI 过期。
- [远控选择器](../apps/desktop/lib/lan/session_deck_screen.dart#L268) 和 [文件选择器](../apps/desktop/lib/transfer/file_transfer_deck_screen.dart#L183) 只监听历史，标签增删不会保证单独的弹窗路由重建。文件窗同类路径依据代码判断。
- 建议将标签变化纳入监听，提交前重新检查已开目标。测试打开选择器期间新增和关闭标签，验证禁用标记、已选项及按钮同步更新。

### P2-8　本机直输清空后的同前缀提交存在丢字条件

- 在测试输入客户端提交“你”，推进 280 ms 并确认编辑状态已清空，再模拟一次 `process` 按键，直接上报“你好”。实际提交为 `[你, 好]`，第二笔首字被剥离。
- [清空后的旧前缀判定](../apps/desktop/lib/lan/remote_local_ime.dart#L107) 只对整段完全相等的重复输入做了例外处理。无组合态快照、旧文本与新文本前缀相同的情况下，单凭字符串难以区分新旧回调。尚未用实际 Windows 输入法确认各候选上屏方式的发生频率。
- 建议优先使用能标识编辑来源的状态或输入增量，另测清空确认、重复短语、首字相同的长短语和迟到旧回调。不能简单移除现有去重，否则会恢复双打问题。

### P2-9　旧会话迟到的电脑名和 OS 可能写到重建的记录

- [异步元数据写入](../crates/nexdesk-ffi/src/desktop.rs#L944) 在单个 viewer 内排序，但后续更新只传目标和元数据。[LAN 更新](../crates/nexdesk-store/src/lib.rs#L933) 只按 endpoint，[ID 更新](../crates/nexdesk-store/src/directory.rs#L185) 只按 origin 和 device。
- 从仓库提取两条 UPDATE，分别在内存 SQLite 创建旧记录、移除、同键写入不同身份的新记录，再执行旧元数据更新。两个表均更新 1 行，新身份仍在，但电脑名和 OS 变为旧值。此项验证了 SQL 行为，未在真实设备间复现切换时序。影响范围是展示元数据。
- 建议将首次确认的身份加入写入条件，必要时附带连接代次。测试移除后未重建、同键异身份重建、同身份多会话乱序，确保保留最新名称和人工别名。

## 验证记录

| 范围 | 实际结果 |
| --- | --- |
| `git diff --check` | 通过。Git 对 MainMenu.xib、win32_window.h 提示后续换行转换。 |
| `dart format --output=none --set-exit-if-changed lib test test_support` | 181 个文件，0 个需要修改。 |
| `flutter analyze --no-pub` | 无问题。 |
| `flutter test --no-pub --reporter expanded` | 385 通过，5 项因缺少测试启动参数跳过。 |
| 使用已有 Windows Release DLL 和隔离数据目录补测 | 原生校验器、工作区偏好、屏幕墙画面状态 3 项通过。 |
| 使用同一构建的 Agent 在本机回环地址补测 | 文件面板拖放验收的带视频、纯文件两种模式均通过。以上 5 项补跑合计覆盖默认跳过的用例。 |
| `cargo fmt --all -- --check` | 通过。 |
| Rust FFI、Store、Platform、Session 库测试 | 148 通过。默认忽略的迟到 RPC 回执测试单独运行，另 1 项通过。 |
| Rust Agent 与 Files | Agent 二进制单测 41 通过，1 项要求普通用户、本机 ICE 与 PTY 的 shell 撤权测试未运行。Files 17 通过。Rust 总计 207 通过，1 项未运行。 |
| Windows 窗口几何 | MSVC C++14 以 /W4 /WX 编译并运行 window_geometry_test.cpp，通过。 |
| 工程约束 | 139 个非 mobile 的桌面 Dart 文件中未发现 Material Icons 调用。依赖清单与锁文件无新增变更，未发现新增非测试 unwrap、expect、panic。 |

### 核心复跑命令

Flutter 命令在 `apps/desktop` 执行。以下 Rust 命令在仓库根目录执行。

```powershell
cargo fmt --all -- --check
cargo test --offline --locked --lib -p nexdesk-ffi -p nexdesk-store -p nexdesk-platform -p nexdesk-session --no-fail-fast
cargo test --offline --locked --lib -p nexdesk-ffi rpc::tests::a_late_reply_does_not_interrupt_the_next_request -- --ignored --test-threads=1
cargo test --offline --locked -p nexdesk-agent --bin twinsill-agent
cargo test --offline --locked -p nexdesk-files
```

### 诊断与适用边界

本机另有 17 个临时 Flutter 诊断场景。它们使用项目现有的模拟后端和通道，在指定时机暂停、恢复回调，通过 `REPORT` 记录实际提交对象、输入事件顺序、窗口可点击性和 viewer 归属。诊断成功执行只说明观察过程完成。判定功能是否正确需对照上文的预期与实际输出。

本机可在 `apps/desktop` 运行以下命令。临时诊断保存在 Git 忽略的构建目录，清理构建产物后需要按上文步骤重建。合并输出位于仓库根目录下的 `target/window-a-inspect-probe-all.log`。

```powershell
flutter test --no-pub --reporter expanded --plain-name REVIEW-15 build/review_20261215
python build/review_20261215/review_sql.py
```

本次没有编译 macOS、Linux 原生窗口，也没有用实际中文输入法和两台物理机测量网络下的上屏时序。Windows 原生补测使用上一轮 Release 产物。UI 探针对平台通道使用模拟回执，不能替代实际多窗口焦点、最大化与系统输入法联调。

## 建议修复顺序

1. 先修单选目标、重连保存偏好和文字与物理键顺序。将对应观察值改为正式断言，再回归多选和远控快捷键。
2. 统一文件、远控、屏幕墙的来源检查，补齐关窗、密码重试和失效验证。验证在多窗口同时操作时，已有会话与共享请求不被误停。
3. 补上分组结果、身份条件、剪贴板与动态禁用状态。对输入法旧前缀问题保留真实 Windows 输入法验证，避免引入重复提交。
