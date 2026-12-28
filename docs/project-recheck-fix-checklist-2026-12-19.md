# 邻窗 Twinsill 问题复核与修复清单

复核日期 2026-12-19 · 分支 `codex/stage1-baseline-20261218` · 基准 `8fd5bd9` 加当前工作区改动。对应[上一份审阅](project-review-2026-12-19.md)第 4 至 7 节，以及第 3 节的架构和默认策略。第 1 至 6 节的复现数据描述修复前的基线，实施记录按最新阶段在前排列。勾选框随实施更新，源码链接优先指向当前实现。

## 收口复核 · 2026-12-20

本轮 12 项源码和工程调整均已完成。下表按需求原编号记录。仍保留 F03、F12、F14、F17、F19、G10 六组现场验收。本轮没有替换远端安装包，12 月 19 日的实测记录对应当时的构建。

| 编号 | 修复和复核结果 |
| --- | --- |
| P1-01 | [macOS 捕获](../native/macos/event_capture.m)在同一串行队列上更新帧率、尺寸和移交流引用，拒绝空句柄、零帧率和已关闭的流。取出并清空引用后在队列外解绑、停流。队列调用顺序检查和 Clang ARC 编译检查通过。 |
| P1-02 | [存储迁移](../crates/nexdesk-store/src/lib.rs)升至第 6 版。[主控偏好](../crates/nexdesk-store/src/workspace.rs)把 0 和 120 FPS、自动虚拟屏分别写入旁表，旧测试库的内联值迁出时保留键盘、传输和接收端帧率。Dart 省略关闭的自动虚拟屏键。67 个存储测试通过，包括重复迁移及旧版重写。真实回滚见下表。 |
| P1-03 | [目录登记](../apps/desktop/lib/lan/host_enrollment.dart)在解锁按钮前消费本次挑战。只有本次提交后没有收到更新的有效状态，才切换到连接中。[三种挑战](../apps/desktop/test/host_recovery_test.dart)均验证延迟通知和先收到下一次错误的反序场景，重复提交只发送一次。 |
| P1-04 | [独立屏幕墙](../apps/desktop/lib/wall/wall_window_screen.dart)按最新标签列表解除占用。未知或不同代次的返回值无法恢复输入或覆盖画质。[回归测试](../apps/desktop/test/wall_window_test.dart)覆盖缺失打开通知、代次不一致、暂停输入和再次弹出。保留[交接专项](../apps/desktop/test/session_handoff_test.dart)。 |
| P2-05 | [Windows 工作线程](../crates/nexdesk-platform/src/windows.rs)重绑时保留最早借用的桌面句柄。桌面名比较及工作线程探测通过，系统桌面实际连续切换仍需交互环境。 |
| P2-06 | [虚拟屏租约](../apps/agent/src/desktop_session/virtual_display.rs)在切源成功后、再次鉴权前挂载回切。测试验证首次失败仅切源一次并卸载，切源后取消则先恢复原屏再卸载。 |
| P2-07 | [协作接口](../crates/nexdesk-ffi/src/collaboration.rs)仅在创建时要求支持标志，移除交由 Agent 判断活动租约。复核发现[桌面菜单](../apps/desktop/lib/lan/session_tools.dart)也会拦截移除，已同步修正。[点击回归](../apps/desktop/test/floating_session_menu_test.dart)验证探测失效时能关闭已有虚拟屏，关闭后不能新建，失去控制权或被明确拒绝时禁用开关。 |
| P2-08 | [设备记录](../crates/nexdesk-ffi/src/desktop.rs)修改 MAC 地址和分组共用规范化解析。已验证域名大小写、尾斜杠、ID 首尾空格、前导零、IPv6 和无效目标。 |
| P2-09 | [Linux 独立窗口](../apps/desktop/linux/runner/my_application.cc)校验并缓存系统、浅色和深色模式，广播到已就绪的窗口，在新窗口首次就绪时补发。模拟通道验证了重复就绪、非法参数、旧缓存释放和其他设置互不影响。 |
| P2-10 | [CI](../.github/workflows/checks.yml)对 FFI 契约启用访问权限复核断言，格式检查覆盖两份 Dart 契约，行尾检查补入 extensions 和 native。已本地执行对应检查。 |
| P2-11 | [Web 预览](../apps/web/src/main.tsx)的保留与恢复共用请求锁。两键互斥，失败可重试，过期或换会话后忽略迟到结果。[浏览器回归](../apps/web/tests/files-resume.html)覆盖同一轮连点、交叉点击、失败重试、保存、回滚和重连。 |
| P2-12 | [架构文档](architecture.md)同步自动传输、一次受限回退和重连规则。[Windows 虚拟屏](../crates/nexdesk-platform/src/virtual_display_windows.rs)保持分辨率精确匹配，允许刷新率相差 1 Hz。纯 Rust 测试覆盖 59/60、119/120、超出容差和默认值。 |

### 本轮验证

各测试组有重叠，计数不累加。下列命令最终退出码均为 0。Windows 本机首次并行编译内存不足，改为 `CARGO_BUILD_JOBS=1`。沙箱中 5 个 Agent 文件写入用例失败，改用本机临时目录环境重跑完整工作区后通过，未跳过这些用例。

| 位置和命令 | 最终结果 |
| --- | --- |
| 根目录 `git diff --check`、`git diff --cached --check`、`git diff HEAD --check` | 三项通过。已跟踪文件及未忽略的新文件中 825 个文本文件全部为 UTF-8、LF，非空文本均有末尾换行。CRLF、孤立 CR、BOM 各 0，包含 `recovery.rs`。排除 37 个二进制文件和 Flutter 临时目录。 |
| 根目录 `cargo fmt --all -- --check` | 通过 |
| 根目录 `cargo test --workspace --exclude nexdesk-browser-core --locked` | 30 组结果合计 655 通过、0 失败、13 忽略、0 过滤。忽略项包括 Shell 1、RPC 1、Windows 捕获 1、媒体端到端 7、硬件编码 2、交互输入 1。 |
| 根目录 `cargo clippy --workspace --exclude nexdesk-browser-core --all-targets --locked -- -D warnings` | 通过，0 警告。保留 `unsafe_op_in_unsafe_fn = "deny"`。 |
| apps/desktop `dart format --output=none --set-exit-if-changed lib test test_support ../../tools/contracts/desktop_test.dart ../../tools/contracts/ffi_test.dart` | 219 个文件，0 变更 |
| apps/desktop `flutter analyze --no-pub` | 0 问题，lib 内无 ignore 抑制 |
| apps/desktop `flutter test --no-pub ../../tools/contracts/desktop_test.dart` | 3 通过、0 失败 |
| apps/desktop `flutter test --no-pub` | 860 通过、0 失败、8 条件跳过。用本轮动态库、Agent 和隔离目录补跑全量，865 通过、0 失败、4 条件跳过。无库环境单跑四个实时主题用例全部通过，带库单跑文件窗口和投递 5 项全部通过。 |
| [FFI 验证矩阵](../tools/contracts/ffi_matrix.py) | 四组新旧客户端与动态库组合通过。共享临时目录三次打开均通过。新版保存 120 FPS、自动虚拟屏及锐度 125，v1.0.2 读回 30 FPS 和锐度 125，新版重开三项原值均保留。另用当前库开启 `NEXDESK_TEST_ACCESS_REVIEW=true` 运行 FFI 契约，1 通过。 |
| apps/web `npm run lint`、`npm run format`、`npm run build`、`npm test` | 四项通过。构建转换 38 个模块，24 项测试通过，0 失败、0 跳过。另用 Chrome 无头模式运行预览交互测试通过。 |
| extensions/pi `npm run check`、`node --experimental-transform-types --test fingerprint.test.mjs` | 类型检查通过，7 通过、0 失败、0 跳过 |
| 根目录 `node --experimental-transform-types tools/contracts/check.mjs` | Rust 声明、Agent 状态和 Web 协议检查通过 |
| 根目录 `python -m unittest tools/release/test_release.py` | 16 通过、0 失败 |
| `yaml.safe_load` 逐份读取 `.github/workflows/*.yml` | 5 份工作流全部解析成功，共 19 个任务 |

**平台验证边界**　Windows 上用模拟 SDK 声明将实际的帧率、尺寸、关闭函数编译成 macOS ARM64 ARC 中间代码，另用 MSVC 编译并执行抽取的 Linux 窗口方法，模拟 GTK 和 Flutter 通道。仍需在 macOS 上压测采集过程中改帧率与断开，在 Linux 桌面看新旧窗口主题，在 Windows 上用真实 VDD 和交互桌面验证驱动取整及重绑。

**仓库整理**　已清除根目录调试日志，补齐 iOS 启动图说明文件的末尾换行。[画面测试页](stage2-display-test.html)供[设备验收清单](stage2-device-checklist.md)使用，连同交接测试和已有复核文档纳入 Git 差异检查。保留原暂存内容，未提交。

## 真机问题补修 · 2026-12-19

**进度**　两项代码补修均已完成。清单剩余 **6 组现场验收**，分别为 F03、F12、F14、F17、F19 和 G10。下节保留 1.0.3+20 测试包的修复前实测证据。当前源码尚未在原两台远端设备上复测。

**F14 · P1**　[标签页](../apps/desktop/lib/lan/session_screen.dart)在释放前保存暂停状态，关闭重试沿用原值。Windows 和 macOS 的会话窗口把状态随关闭通知送到主窗口，文件标签继续使用原来的整数消息。[主窗口](../apps/desktop/lib/ui/workspace_handoff.dart)将归属和返回状态一起发给独立墙。[墙内格子](../apps/desktop/lib/wall/wall_session.dart)在解除输入限制前复核标签代次、连接代次及实时控制权，无法确认时保持暂停。旧标签或已处理过的墙通知不会覆盖后续操作。

[交接专项](../apps/desktop/test/session_handoff_test.dart)覆盖先监看与先暂停、正常未暂停、显式恢复、同步输入、取消关闭、超时重试、只读、未知代次和重连等。[独立墙测试](../apps/desktop/test/wall_window_test.dart)用两个界面依次收发真实编码的窗口消息。修复前临时反例 1 通过、5 失败。P1 修复后加载同批 Windows 动态库，交接、屏幕墙和标签四个测试文件 179 项通过，静态分析通过，项目 MSVC 调试构建通过。窗口消息由测试通道模拟，保留双系统真实窗口回归。

**F14 / F12 · P2**　[窗口消息](../apps/desktop/lib/lan/session_window.dart#L150)沿用 `VideoQuality.toPreference` 和 `fromPreference` 保留画质选择、带宽、分辨率、帧率、固定帧率、极速刷新和色度偏好。只交回已收到确认的首选请求，允许主机实际应用更低帧率。画质选择不依赖写入设备预设。墙内先接收偏好再恢复画面，缩略图的 10 FPS、3 Mbps 不写入用户偏好。再次弹出直接沿用返回值。

[画质专项](../apps/desktop/test/session_handoff_test.dart#L353)在 P1 后、P2 前复现 10 个失败场景。包括放大时旧目标 120 FPS 取代 30 FPS，以及旧墙请求等到交还后才下发 160 FPS。[画质队列](../apps/desktop/lib/session/session_controller.dart#L215)在切换持有窗口或失去连接时使旧请求失效，排队和回执两处均核对。单纯切换缩略图只影响生效值。测试还覆盖手动 3 Mbps、原画、极速刷新、组合预设、自动帧率、失败、重连、畸形消息及[独立墙消息回放](../apps/desktop/test/wall_window_test.dart#L1610)。Linux 的独立窗口在 GTK 销毁时交回同样的状态。

**最终验证**　各组有重叠，不累加。

- 专项及相关的 6 个测试文件共 258 通过。桌面全量加载 1.0.3+20 对应的本地动态库和 Agent，独立数据目录，860 通过、4 条件跳过。无动态库环境单跑这 4 条主题测试均通过。桌面契约 3 项通过。Flutter 静态分析、217 个 Dart 文件格式检查和差异检查通过。
- 项目 Windows 构建脚本使用已有调试版 Rust 产物，MSVC 完成编译和链接。另用临时夹具让真实 Dart 消息经 Flutter C++ 标准编解码器和当前窗口关闭函数往返，32 位与 64 位编号、重复关闭、投递失败、文件标签和无快照退出均符合预期。窗口关闭投递与通道端点由夹具模拟。
- 未重新打包或发布。当前 Windows 机器未编译 macOS 和 Linux 运行器。回归时分别按「先暂停再加墙」「先加墙再暂停」关闭标签，检查放大、群控与再弹出均不能提前发送输入。另用 120 → 30 FPS、手动 3 Mbps 和原画逐项复测，检查目标、确认值、连接计时和虚拟屏数量。

## Windows 主控真机复核 · 2026-12-19（修复前）

此前九项补修已完成。真机复核时发现 **2 条需补修的交接问题**，另有 **6 组现场验收仍未全部满足**，当时合计 8 条未勾选。详见[真机验证记录](device-validation-2026-12-19.md)。本次以本机 Windows x64 为主控，通过已保存的设备 ID 连接 Windows 和 Mac M2。设备用例编号与本文问题编号分别统计。

- **优先补修 F14 输入暂停**　已共享到屏幕墙的 Mac 标签暂停输入后关闭，墙内放大后显示可控。未主动恢复就能在空白桌面点出右键菜单。原连接具有控制权，未观察到未授权访问。
- **再补修 F14 / F12 画质**　同一 Mac 会话在标签内已设为 30 FPS，关闭标签、回到独立屏幕墙放大后，目标又为 120 FPS，自动上限也从 16 回到 24 Mbps。连接计时连续。组件对照还复现了手动带宽、画质预设及极速刷新的丢失。与早先修复的连接代次问题分开跟踪。
- **F03、F17**　Mac 手动创建虚拟屏 5 次均出图，4 次手动关闭回切，1 次在开启状态断开后重连只见 1 屏。另有 1 次 WebRTC 连接自动创建成功，断开后恢复自动连接模式再连也只见 1 屏。Windows 两次虚拟屏预检均不可用。物理拔屏、驱动阻塞和异常断线仍待验证。
- **F12、F14**　完成部分帧率、限速、窗口移交和暂停输入对照。请求 120 FPS 时，Windows 首次确认 50，Mac 确认 60。未证明高刷实效。键盘输入和静帧无损补帧需要单独复测。
- **F19、G10**　两台设备经 Native UDP 中继出图，Mac 另验证仅 WebRTC 下的 TURN 中继。保持 Mac 的 Native UDP 视频会话时，1 MiB 合成文件上传、回传各一次，SHA-256 和逐字节比较均通过。长时间并发负载、CLI、Pi 和异构设备矩阵仍待补验。Windows 隐私屏由使用者手动开关，实体遮挡与恢复未经现场确认。Mac 隐私屏置灰，尚不能区分授权和采集过滤条件。

## 九项补修与真机测试包 · 2026-12-19

真机复核前已按建议顺序完成 **9/9 条非真机补修**，涉及 7 个编号。当时还剩 **6 条现场验收**，分别为 F03、F12、F14、F17、F19 和 G10。下方各批次测试有重叠，不累加。前次复核的数据和反例留作修复前对照。

**F03**　[采集切换](../crates/nexdesk-media/src/capture.rs)以可见源首个成功提交的帧作为启动确认，等待时停止和隐藏仍可生效。新源失败后等释放再回切，超时未释放时禁止并行替换。隐藏状态不探测新屏，保留旧选择。macOS 初始化时的采集源不可用交由切换逻辑回退，保留传输和编码错误。Windows [切源专项](../crates/nexdesk-media/src/peer/source_switch_tests.rs)两轮均 9/9，通过异步失败、回切再失败、隐藏、启动中停止和超时等对照。驱动与实际画面仍待现场验收。

**F12**　[画质探测](../apps/agent/src/collaboration/quality.rs)用会话内单个驱动查询名额、可取消等待和原请求截止时间。固定低帧率跳过驱动读取，队列超时独立回复并拒绝迟到提交。5/5 通过，包括真实阻塞闭包被撤销、驱动名额保持与恢复、到期只回复一次、切源不续期和旧值保留。

**F05**　[投递预估](../apps/desktop/lib/transfer/transfer_page.dart)同时检查上传数和所需文件会话，复用与实际连接相同的快传授权和身份检查，包含空队列。管理器计入待建、已建及批次会话，借用不占名额，落地时复查。已有 14、15、16 个会话再投两台，连接回调分别为 2、0、0。文件中心、文件窗口、连接状态及队列 91 项通过。

**G04**　[最近设备与完整列表](../apps/desktop/lib/devices/device_history.dart)共享按设备身份轮转的顺序。只将拿到预算的目标移至队尾，保留各目录独立退避和手动查询。持续对首台限流时，后六轮仍覆盖六台设备。设备历史、设备页及首页 54 项通过。

**G06 · Web 回复**　[业务校验](../apps/web/src/replies.ts)按平台约束验证候选、预览、确认和回滚，限制候选数、正数令牌及预览时限。保留旧版可选字段，按已发请求校验屏幕和模式，确认与预览不符时禁止记忆。[真实 WASM 往返](../apps/web/tests/protocol.test.mjs)包含合法上下界、越界与错误屏幕。Web 23/23、ESLint、类型与生产构建通过。

**G06 · 混版交接**　[窗口交接](../apps/desktop/lib/ui/workspace_handoff.dart)按实时核心信息区分缺失、零值和有效代次。缺字段时主窗口和标签入口都提示保留原屏幕墙或升级，零值与旧快照均拒绝交接。屏幕墙与会话标签页测试 165 通过、1 条件跳过。旧字段行为使用旧版结构的组件夹具验证，实际双进程仍保留 F14。

**G08 · 目录错误**　[信令服务](../apps/signaling/src/main.rs)仅在登记表未就绪时附加 `x-nexdesk-route-issue: registry-not-ready`。主机并发槽已满沿用已建路由的 429 忙语义。未标记的 503 在建路由和转发阶段分别走服务不可用与转发暂不可用，58 对应新增转发状态，历史及反馈同步更新。`/readyz` 保留既有语义。[回环 HTTP 验证](../apps/agent/tests/desktop_password.rs)覆盖 409、429、503、缺少及未知标记、明确未就绪。信令服务 21/21，桌面状态与诊断相关 47/47，Web 23/23。旧版目录不返回新标记，只有升级目录后客户端才会显示明确的未就绪原因。

**G08 · ICE 失败阶段**　[媒体报告](../apps/desktop/lib/lan/media_diagnostics.dart)按四种已知代码输出 `ice_gather`、`ice_connect`、`ice_transport`。未知内容与私有详情不入报告。诊断测试最初未保留其他有效指标，修正了对空报告的错误期望后，使用有效指标作对照，包含在上述 47 项通过记录中。

**F15**　[Web 主控](../apps/web/src/protocol.ts)只对当前屏幕、明确协商支持偏好提示的主机发送经过验证的尺寸和刷新率，其他情况发送原请求。损坏存储和多余字段不进入请求，按数值匹配本屏已枚举候选，保留手动确认。Web 24/24，Agent 模式 4/4，覆盖 128、129、217 项，失效记忆、错误屏幕、旧能力及高低频候选。

### 本轮综合回归

- **Rust**　Windows Release 工作区按项目 CI 分开验证浏览器核心，复跑 650 通过、0 失败、13 默认忽略。另跑其中 11 项全部通过，余下交互桌面采集与真实输入窗口两项待现场验证。格式、Clippy 与 Agent、FFI、CLI 的无默认特性检查通过。
- **回归中的异常**　临时目录权限影响文件测试，改用独立可写目录后通过。并行构建期间，Windows Media Foundation 测试 `mf_decoder_frame_reaches_native_or_portable_preview` 出现过一次首帧失败。同一程序单独连跑 5 次、随后全量复跑均通过。未放宽断言或延长测试期限，首次失败原因未确定，现场留意首帧和解码表现。
- **Flutter 与 FFI**　静态分析通过。加载本批动态库和 Agent 后 833 通过、4 条件跳过，另在无库环境跑完 4 个主题测试。桌面契约 3/3，独立构建的文件面板验收 4/4。1.0.2 与 1.0.3 两版桌面分别加载两版动态库，设置读取、保存四种组合均通过。双进程窗口交接仍按 F14 验收。
- **Web 与配套工具**　真实 WASM、Web 24/24、Node 契约、ESLint、Prettier、类型检查和生产构建通过。Pi 类型检查、7 项测试和发布工具 16 项测试通过。
- **构建复核**　独立快照中 778 个输入文件与工作区逐字节一致，6 个构建产物通过 G09 复验。构建记录保存在 `target/fix9-final/verification.json`，本轮日志为 `target/phase1-repair-1219/fix9-*.log`，仅保存在本机。

### 真机测试包 · 1.0.3+20

本机目录为 `target/Twinsill-20261219-fix9/`。三份包同批构建，安装前退出旧客户端和托盘。目录内有 `SHA256SUMS.txt`、`真机测试清单.md` 和 `stage2-display-test.html`，可按双向互控、切源、画质、窗口交接、退出恢复的顺序测试。本机另存有脱敏的 `真机验证记录.md`，源码链接以 [docs 中的记录](device-validation-2026-12-19.md)为准。

| 平台 | 文件 | 已完成的包验证 |
| --- | --- | --- |
| Windows x64 | `Twinsill-1.0.3-Desktop-Windows-x64.zip` | 便携包，完整解压后运行 `twinsill_desktop.exe`。ZIP 完整性、程序和运行库的 x64 架构、Flutter 资源与许可文件通过检查。包内 Agent、FFI 与 G09 验证产物一致。解压后 Agent 版本、CLI 标识检查通过。 |
| Mac M2 | `Twinsill-1.0.3-Desktop-macOS-arm64.pkg` | 安装至「应用程序」。macOS 构建机展开 PKG 后比对原应用目录，验证应用签名和 CLI。本机复核 PKG 文件头和复制前后摘要。 |
| Mac M2 | `Twinsill-1.0.3-Desktop-macOS-arm64.zip` | 可与 PKG 二选一。macOS 构建机验证归档签名、运行库和接收端启动。本机复验 ZIP 完整性、构建端 SHA-256、主程序、Agent、CLI 和动态库的 ARM64 架构。 |

Windows 为未签名便携包，Mac 应用使用临时签名，未做开发者签名或公证。两端使用同一批源码，独立公开构建分支为 `codex/mac-arm64-fix9-20261219-2122`，提交 `ac2f6fe7298babb38e9764acb0eb59a6902d75d4`，GitHub Actions 运行号 `50492739402`。未修改主分支，未发布 Release，未部署 Web 或目录服务。

## 五阶段交叉复核 · 补修前记录 · 2026-12-19

**下表为补修前的基线。** 当时共有 9 条代码待办和 6 条现场验收，合计 15 个未勾选框。以下复现过程、缺口及测试数均对应当时版本。源码链接指向修复后的同一功能位置，当前结果见文首和各编号的勾选状态。

| 阶段 | 补修前需继续处理 | 当时未发现其他可复现缺口的范围 |
| --- | --- | --- |
| 一 | F03 采集线程启动后的失败 | F01、F02、F04、G01 |
| 二 | F05 批量投递未预估文件会话名额 | F06–F11 |
| 三 | F12 画质请求可能超期占位，F15 Web 记忆模式可能落选 | F13、F16、F17。F14 与旧库交接的问题统一计入 G06 |
| 四 | 本轮未发现新的非现场待办 | F18–F20，跨系统组合仍按 F19 验收 |
| 五及配套工程项 | G04 轮询，G06 回复校验与混版，G08 错误分类与诊断 | G02、G03、G05、G07、G09。G10 单列现场验收 |

### 新旧行为对照与证据

| 编号与建议优先级 | 归因 | 触发条件和可观察结果 |
| --- | --- | --- |
| F03 · P1 | 原有回切逻辑覆盖不全 | [切换](../crates/nexdesk-media/src/capture.rs#L426)只对[创建线程](../crates/nexdesk-media/src/capture.rs#L628)同步报错回切。实际[打开采集源](../crates/nexdesk-media/src/capture.rs#L905)发生在线程内。合成源注入首帧前失败，切换返回成功，提交帧数为 0，采集已失败且不可用，可触发 [Native 失败分支](../crates/nexdesk-media/src/peer.rs#L1434)。原先 6 个切源用例仍通过。 |
| F05 · P2 | 原有容量缺口 | [批次预估](../apps/desktop/lib/transfer/transfer_page.dart#L371)检查 128 个上传任务上限，[16 个文件会话名额](../apps/desktop/lib/transfer/file_session_manager.dart#L72)到[逐个连接](../apps/desktop/lib/ui/app_shell.dart#L675)才检查。已有 15 个独立会话，1 个文件发往 2 个不可复用目标，模拟连接回调 2 次，仅 1 个上传，会话为 16，草稿保留。没有突破硬上限，回调数不代表真实授权弹窗数。 |
| F12 · P2 | 新增后台探测扩大既有等待风险 | [画质调度](../apps/agent/src/collaboration/quality.rs#L41)对高帧率或自动模式周期探测。[系统查询](../apps/agent/src/collaboration/quality.rs#L123)未返回时，取消标记无法释放占位。先成功设置 120 FPS，再保持后台探测未完成，请求 30 FPS，将模拟时钟推进 60 秒，超过 8 秒期限仍有待处理请求，下一次返回 Busy。复现的是调度状态，未测到真实驱动挂死。 |
| F15 · P3 | 新排序引入 Web 回退 | 构造同尺寸 24–152 Hz 共 129 项、当前 60 Hz、记忆 24 Hz。128 项时保留，增加第 129 项后，[新排序](../apps/agent/src/resolution.rs#L12)在未收到偏好时舍弃 24 Hz，原升序截断仍保留。[原生端带偏好](../crates/nexdesk-ffi/src/collaboration.rs#L896)可保留，[Web 请求](../apps/web/src/main.tsx#L669)只带屏幕，[本地匹配](../apps/web/src/protocol.ts#L1188)返回空，影响“上次确认”标记和选择，未删除记忆。 |
| G04 · P2 | 新预算引入轮询饥饿 | [首页最近设备](../apps/desktop/lib/devices/device_history.dart#L175)每轮从头查，未沿用[完整列表的轮转](../apps/desktop/lib/devices/device_history.dart#L291)。同一目录 6 台设备，首台始终返回 429、其余正常，每 30 秒刷新，9 轮查询数依次为 6、6、3、2、1、1、1、1、1，最后 4 轮只查首台。其他设备的成功结果可在 120 秒后过期。 |
| G06 · P2 | 新增校验未覆盖业务范围 | 经真实 WASM 编解码，[Web 校验](../apps/web/src/replies.ts#L18)接受宽高为 0、刷新率 999999 mHz 的候选，宽 99999、空屏幕标识与超长有效期的预览，以及 0×0 的确认。确认值可写入模拟本地存储。尺寸和刷新率超出[平台范围](../crates/nexdesk-platform/src/display.rs#L18)，有效期远超[当前主机的 15 秒](../apps/agent/src/resolution.rs#L9)。未观察到主机实际应用非法模式。 |
| G06 · P3 | F14 新保护的混版边界 | v1.0.2 库没有[连接尝试代次字段](../crates/nexdesk-ffi/src/desktop.rs#L225)。给真实桌面组件提供缺字段的旧版结构，外部墙转远控时[拒绝交接](../apps/desktop/lib/ui/workspace_handoff.dart#L182)，未读取快照、未创建新窗口，但[仅提示重试](../apps/desktop/lib/ui/app_shell.dart#L885)。旧库重试仍缺字段。上轮 2×2 加载与读写通过，未覆盖实际双进程交接。 |
| G08 · P2 | 新错误分类过度推断 | 本机 HTTP 对照下，建路由和已建路由转发的 429 分别为 RateLimited 和 Busy，503 均为 [Unavailable](../crates/nexdesk-directory/src/lib.rs#L482)，再[映射成目录未就绪](../crates/nexdesk-session/src/lan.rs#L1205)。[登记状态过期](../apps/signaling/src/main.rs#L1007)、[转发排队失败](../apps/signaling/src/main.rs#L733)和 [Agent 过载](../apps/agent/src/directory_host.rs#L368)都可能产生 503，状态码不能单独判定原因。 |
| G08 · P3 | 新导出遗漏既有事件 | 按[原生 ICE 事件](../crates/nexdesk-session/src/native_ice.rs#L232)和 [FFI 快照](../crates/nexdesk-ffi/src/collaboration.rs#L1282)结构构造报告，[导出](../apps/desktop/lib/lan/media_diagnostics.dart#L118)后 `ice_failed`、`ice_receive_closed`、`ice_send_closed`、`local_gather_failed` 均无失败阶段。对照组 `actor_failed` 和首帧解码错误正常归类，私有字段仍被过滤。 |

### 回归范围与复核材料

- **常规验证**　Windows Release 离线锁定依赖，Rust 工作区按 CI 分开处理浏览器核心，644 通过、0 失败、13 默认忽略。Agent、FFI、CLI 无默认特性检查通过。Flutter 使用同批动态库和 Agent，826 通过、4 跳过，另在无库环境执行主题用例 4/4。Web 22 项、Node 契约、Pi 类型检查和 7 项测试、发布工具 16 项通过。核对 G09 的 778 个输入文件及 6 个产物，摘要与上轮记录一致。
- **新增反例**　在同一源码的隔离副本上执行，使用合成采集、模拟时钟、桌面组件、回环 HTTP 和本地 WASM。失败断言用于揭示上述缺口，与常规套件分开统计。只改清单，未改产品或正式测试。证据包位于本机 `target/review-five-1219/review5-evidence.zip`，内含复查步骤、补丁、清单副本、构建记录和日志。临时用例见本机 `target/review-five-1219/review5.patch`，日志见 `target/phase1-repair-1219/review5-*.log`。构建目录清理后需从留存的证据包恢复。
- **验证边界**　13 个默认忽略项中，上轮单跑通过 10 项，本轮未重复运行这 10 项。本轮另补跑[普通用户 PTY 撤销](../apps/agent/src/shell.rs#L347)，工作区测试程序与独立重编均通过，按同一项计。累计 11/13 有通过记录，尚缺交互桌面采集与真实输入窗口。旧版动态库矩阵和同批构建有本地记录，[常规 CI](../.github/workflows/checks.yml#L100)仅验证当前组合，未自动重复整个矩阵。
- **本机构建环境**　直接复用默认 `target/release` 时遇到 E0432，旧 Core 产物的依赖记录缺少当前的 `mac_address.rs`。独立输出目录首次未配置 WebRTC SDK，构建脚本下载受阻。按[构建说明](build.md#L25)指定本机缓存的 `LK_CUSTOM_WEBRTC` 后，独立输出目录重编及测试通过。未清除默认缓存，未将该现象归为源码退化。
- **现场验收**　F03、F12、F14、F17、F19 和 G10 共 6 条仍保留，详见[设备测试清单](stage2-device-checklist.md)。同一编号的代码补修与现场验收独立关闭。

## 第五阶段 · 2026-12-19

第五阶段实施结束时，G06、G08、G07、G09、G04、G05 共 6 项均曾标记完成，当时剩余 6 条现场验收。下方为各轮实施时的记录，最新结论以文首真机复核及九项补修记录为准。专项与全量有交集，不累加。

**G06**　[共享样例](../tools/contracts/protocol.json)增加输入、拒绝、登记与业务回复，Rust [实际编解码](../crates/nexdesk-ffi/src/file_transfer/contract_tests.rs) 2 项通过。Web [按请求检查回复](../apps/web/src/replies.ts)，22 项、类型、格式、ESLint 与生产构建通过。[Windows 双向矩阵](../tools/contracts/ffi_matrix.py)使用 v1.0.2 与当前桌面及动态库。旧客户端向新版回传 `supports_webrtc` 曾导致保存失败。[偏好解析](../crates/nexdesk-store/src/workspace.rs)只接受该布尔值并丢弃，仍拒绝未知键。设置 16 项、四组加载及读写组合全部通过。覆盖本地公共接口，未覆盖全部系统或网络混版。

**G08**　[目录客户端](../crates/nexdesk-directory/src/lib.rs)分开处理 409 忙、429 限流、503 服务不可用。新增桌面状态 56 和 57，历史与反馈同步区分。在线查询按[独立任务计数](../apps/desktop/lib/lan/local_requests.dart)，包括排队、开始、撤销、超时和工作线程实际返回。反馈新增最近成功结果最大年龄、从连接尝试到首次发布画面、切源发送到匹配代次确认、原生可靠流等待确认、失败阶段，仍对登记与历史失败使用白名单。[导出测试](../apps/desktop/test/media_diagnostics_test.dart)覆盖越界和私密字段。Rust 316 通过、1 忽略，新动态库 Flutter 116 通过。计时反映应用层事件，物理呈现及驱动阻塞仍由现场验收覆盖。

**G07**　按现有 Rust 子模块和 Dart `part` 边界迁移[授权判定](../apps/agent/src/desktop_host/authorization.rs)、[切源](../apps/agent/src/desktop_session/sources.rs)、[恢复与回退](../crates/nexdesk-ffi/src/desktop/recovery.rs)、[双栏文件投递](../apps/desktop/lib/transfer/pane_transfer.dart)、[窗口交接](../apps/desktop/lib/ui/workspace_handoff.dart)和[登记发布](../apps/desktop/lib/lan/host_enrollment.dart)。历史持久化沿用已提取的模块。存储仅启用会话的 `preferences` 特性，原公开类型路径保留，不再引入 ICE，仍复用媒体画质定义。独立存储 63 项及 Clippy 通过，Agent、FFI、会话及集成 330 通过，2 忽略。集成验证发现已建路由内主机 429 仍应为忙，已修正 G08 并增加 HTTP 对照。双栏验收初次并发时一次等待审批超时，单独 4 项、降低并发后整组 262 项通过。

**G09**　[同批构建脚本](../tools/release/build_record.py)与[操作说明](build.md)已补齐。发布工具 16 项通过，包括拒绝重用、缺件与混用。首次构建发现缺少 Clang 命令和 npm 缓存，补齐工具检查和依赖后更换新目录。Windows x64 与 wasm32 从同一份 778 文件快照全新离线构建成功。源码 SHA-256 为 `163e4599245d8450cc5185376d1358d1e81758a440d3e93a7b54e52d644161fb`。本地 `target/g09-final/verification.json` 记录工作区有改动、工具链、特性及六个产物的 SHA-256，再次独立校验通过。Agent 版本 1.0.3，Web 22 项、跨端协议、真实动态库偏好与首次提示、文件会话 4 项通过。复现范围限本次 Windows 及 Wasm 目标，不推断不同机器输出逐字节相同。

**G04**　[自动在线查询](../apps/desktop/lib/devices/device_history.dart)对同一目录共享每 30 秒 12 次预算。限流后等待 30 秒并减半，逐窗口恢复，手动查询独立，旧结果仍按 120 秒过期。时钟回拨两小时也能恢复。[目录测试](../apps/signaling/src/main.rs) 21 项、桌面定向 151 项、追加回拨后轮询组 9 项通过。3 个主控通过共享出口、分散出口查询分别放行 24/36、36/36，集中查同一目标为 6/36、12/36。64 个模拟主控放行 512/768，限流 33.3%，本机内存处理约 3.4 毫秒。单目标 11 次建路由成功 8 次，超额 3 次均限流。结合此前 228 次本机查询与 15 次建路由，保留[服务端配额](deployment.md#L190)。结果只反映所测分布，实际部署仍需对照出口和设备规模。

**G05**　全新安装在启用接收时显示[来访权限提示](../apps/desktop/lib/assist/assist_components.dart)，按当前策略显示控制、文件管理范围、覆盖改名删除与终端权限，直接进入安全设置。[检查记录](../crates/nexdesk-store/src/preferences.rs)独立于 macOS 权限引导，只有主动关闭才清除。默认密码直连、全部目录与终端关闭保持不变，提示不阻塞接收。[部署说明](deployment.md#L196)列出临时协助与固定设备两种配置。存储 65 项、桌面定向 94 项通过，含 v4 升级、信任与撤销跨重启、设置变更、窄窗口和写入失败。

**本轮最终回归**　Windows x64 Release 的 Rust 工作区按项目 CI 单独排除浏览器核心，644 通过、0 失败、13 项默认忽略。对其中 10 项用本机 ICE、合成画面、仓库色彩图样和 Windows Media Foundation 单独补测，10 项全部通过。包含迟到回复、指针与可靠控制、隐藏恢复、静帧与首个变化帧、编码调整和同会话分辨率切换。日志显示 1080p、1440p、4K 编解码及主动切换软件路径均成功。144、240 FPS 是测试请求值，不代表物理屏幕呈现帧率。余下 3 项需要交互桌面采集、真实输入窗口或普通用户 PTY 环境，仍未执行。

Flutter 使用同批动态库和 Agent，826 项通过，另 4 项主题测试按项目约定不加载动态库，单独全部通过。v1.0.2 与快照版两套桌面和两份动态库交叉读写 4/4 通过。Rust 格式与原生 Clippy 全目标、Dart 格式与静态分析、Web 格式与 ESLint、Git 差异空白检查均通过。Windows Release 桌面预览包生成于 `target/g09-final/src/apps/desktop/build/phase5-release/`，其中 Agent 和动态库摘要与记录一致。程序包仅供本地验证，没有签名或发布。日志位于 `target/phase1-repair-1219/phase5-*.log`，包括 `rust-full`、`local-ice`、`codec`、`win-fixture`、`full-flutter`、`full-themes`、`final-matrix`、`g09-final` 和 `release-win`。这些结果未替代 G10。

## 专项修复与回归 · 2026-12-19

F05、F09、F14 的补修及 F18、F20 的专项测试已完成。第五阶段开始前剩余 12 条未勾选，包含 F03、F12、F14、F17、F19 五条现场验收和 G04–G10 七项工程与产品待办。下方未完成项复核保留当时修复前的对照数据。各组测试有交集，数量不累加。

| 编号 | 改动与验证 |
| --- | --- |
| F05 | [发送结果](../apps/desktop/lib/transfer/transfer_page.dart#L463)按本批次原始目标数与实际入队目标集合判断是否清空草稿。[三组对照](../apps/desktop/test/file_center_test.dart#L1438)在审批过程中刷新，旧实现在线拒绝通过、离线与移除失败。修复后三组均通过，恢复后明确重选，仅重试失败设备。文件中心、传输中心、传输分层及多标签文件窗口共 97 项通过 |
| F09 | [名片发布](../apps/desktop/lib/lan/host_enrollment.dart#L125)以原生确认更新缓存，串行写入，只保留最新意图。失败后 250 和 500 ms 各重试一次，换源和销毁取消旧重试，连续失败三次后由下次接收端事件触发新一轮，旧库不识别操作时不自动重试。[连接循环](../crates/nexdesk-ffi/src/desktop.rs#L1232)在每轮连接前重新取名片。已发出的请求不会被撤回。[六组用例](../apps/desktop/test/host_recovery_test.dart#L356)修复前 4 项失败，修复后全部通过。恢复、审批、设备及本地队列共 106 项通过，原生桌面模块 25 项通过。模拟两种平台与延迟写入，未模拟完整网络重连 |
| F14 | [主窗口发起交接](../apps/desktop/lib/ui/workspace_handoff.dart#L182)核对请求时、快照中和当前的原生连接代次。两种弹出路径同时核对窗口归属、目标、就绪和画面代次。复用已有 `connection_attempt`，无 ABI 变更。普通旧启动参数仍能解析，缺少有效代次的跨窗口快照拒绝复用。[窗口对照](../apps/desktop/test/wall_window_test.dart#L1705)旧版在重连后返回新旧快照两种情形均失败，关闭和超时对照通过。新版同时覆盖[挂起漏看重连及交接后首次轮询](../apps/desktop/test/session_deck_test.dart#L259)和[共享 viewer](../crates/nexdesk-ffi/src/desktop.rs#L2986)。同一连接保留连接时间和虚拟屏处理结果，换连接时重新评估。[隐藏墙格子重连](../apps/desktop/test/session_deck_test.dart#L304)曾沿用旧虚拟屏状态，现于[首次恢复就绪](../apps/desktop/lib/session/session_controller.dart#L105)刷新详情，自动申请由漏发恢复为一次。四个 Flutter 套件带新 FFI 共 210 项通过，真机双窗口验收另列 |
| F18 | 新增[双端模拟](../crates/nexdesk-transport/src/endpoint/bulk_tests.rs#L189)与[连续失去文件确认](../crates/nexdesk-transport/src/endpoint/bulk_tests.rs#L245)测试。相同单向 2 ms 延迟，基线、丢首段、持续拥塞分别采样 40、100、700 次，控制 P95 都为 2 ms。首段未确认约 5.056 秒，下一条排队约 34.470 秒。满载 80 条时第 81 条被阻塞，恢复后按序交付。完全失联约 11.974 秒退出。控制仍活跃但文件无确认进展时 30 秒退出。旧调度器两项均失败，当前 25 轮通过，包含这两项的 55 项单元测试与 8 项本机 UDP 集成测试通过。端点计时与 Tokio 调度使用同一单调时钟，[流超时及重连策略](../crates/nexdesk-transport/README.md#L27)已说明。模拟数据不能推断公网时延 |
| F20 | 新增[关闭运行时](../crates/nexdesk-ffi/src/file_transfer/history.rs#L244)、[清空后迟到](../crates/nexdesk-ffi/src/file_transfer/history.rs#L274)、[锁超时及释放](../crates/nexdesk-ffi/src/file_transfer/history.rs#L302)、[只读与实际上传](../crates/nexdesk-ffi/src/file_transfer/history.rs#L335)四项测试。独立子进程和临时 SQLite 验证排队记录要么落库要么计入失败，关闭后再提交 3 条计入 runtime，锁超时 3 条计入 busy，释放后仅增加 1 行。只读时文件校验和终态均成功，read_only 为 1，重复终态不重复入库。历史模块 7 项通过并复跑 5 轮，文件传输模块 57 项通过。仅增加测试依赖和测试代码 |

**最终回归。** Windows x64 Release 运行 Rust 工作区测试（排除 `nexdesk-browser-core`），632 项通过、0 项失败，13 项按项目配置忽略，涉及本地 ICE、交互桌面、PTY 和媒体编解码等环境。Rust 格式与 Clippy 全目标检查通过。Flutter 离线锁定依赖，格式和静态分析通过，加载本次构建的 FFI 和本地 Agent 后 820 项通过，其余 4 项主题测试在不加载 FFI 时单独通过。日志位于 `target/phase1-repair-1219/` 下的 `recheck-5-workspace.log`、`verified-r5-flutter.log` 和 `verified-r5-themes.log`。现场验收仍按各编号单列。

**构建复核。** 隔离副本的 358 个导出文件与工作区逐字节一致。项目脚本生成未签名的 [Windows 预览构建](../tools/m1/build-windows-preview.ps1)目录 `target/p5-ui-1219/apps/desktop/build/recheck-final/`。包内 FFI、Agent 和 Service 与本轮独立编译产物的 SHA-256 一致。5 个原生组件和 19 个包文件的校验值见 `target/phase1-repair-1219/recheck-final/verification.json`。本轮未重新构建 Web 端，也未提交或发布。

## 未完成项复核 · 2026-12-19

**补修前有 17 条未勾选，涉及 16 个编号。** 此前的 12 条包括 5 条现场验收和 G04–G10 共 7 项工程或产品待办。本次重新打开 3 条代码修复和 2 条专项测试。F14 同时需要代码修复与现场验收。此处为补修前的复现记录，最新结论见文首真机复核及九项补修记录。

| 类型 | 编号 | 本次证据与剩余工作 |
| --- | --- | --- |
| 已复现 | F05，关联 F01 | 选择 A、B 后等待 A 审批，刷新时 B 离线，A 成功、B 失败。两轮均只有 A 入队，提示已保留待发项目，实际草稿为 0。对照组 B 保持在线但拒绝，草稿为 1。[刷新时移除勾选](../apps/desktop/lib/transfer/transfer_page.dart#L252)与[回写草稿](../apps/desktop/lib/transfer/transfer_page.dart#L459)使用了变化中的选择。问题限于待发列表，未删除本地文件 |
| 故障注入复现 | F09 | 先发布测试 ID，再让撤销时的第一次清空请求失败。重复撤销并等待 5 秒，界面已禁止分享，模拟原生端仍保留旧 ID。Windows 和 macOS 配置均复现，无故障对照均清空。[控制器](../apps/desktop/lib/lan/host_enrollment.dart#L125)在写入成功前更新缓存，[原生进程](../crates/nexdesk-ffi/src/desktop.rs#L2144)只在实际收到设置后替换名片。未验证旧 ID 已对外发出 |
| 已复现 | F14 | 等待独立墙快照时，模拟同一 viewer 就绪 → 重连 → 就绪，画面代次仍为 1，旧快照被接受并打开 1 个标签。正常交接打开 1 个，窗口关闭、超过 3 秒才返回均为 0。[快照校验](../apps/desktop/lib/wall/wall_session.dart#L180)缺少跨重连标识，[新会话画面代次](../apps/agent/src/desktop_session.rs#L1432)可再次为 1。实机发生频率未知 |
| 验收证据不足 | F18、F20 | F18 已有[单次丢包与恢复](../crates/nexdesk-transport/src/endpoint.rs#L1473)和[发送窗口超时](../crates/nexdesk-transport/src/reliable.rs#L370)，缺持续拥塞下的端到端时间记录。F20 已测[无运行时](../crates/nexdesk-ffi/src/file_transfer/history.rs#L449)和[存储层锁竞争](../crates/nexdesk-store/src/transfer_history.rs#L150)，仍需验证任务排队后关闭运行时及 FFI 分类计数。未由此推断新的运行故障 |
| 现场验收 | F03、F12、F14、F17、F19 | 多屏切换与中断、高低刷及低电量、双窗口交接、驱动阻塞及拔屏、跨系统 CLI 与 Pi。具体条件见各编号下的现场验收 |
| 工程与产品 | G04–G10 | 目录容量与限流、首次授权决策、新旧 FFI 兼容、模块拆分、诊断、干净环境构建和真机矩阵。已有部分成果见工程待办进度 |

**复核范围。** 本轮在隔离副本中使用模拟设备和原生接口，复跑 10 个场景，6 个通过，4 个失败，其中两个失败来自同一名片问题的两套平台配置。另挂载真实 `FocusSessionView` 组件，F13 的初始缺驱动、探测后缺驱动、换屏、创建繁忙、创建成功、失去控制、一次重试和持续繁忙共 8 个场景通过。这批临时用例未纳入正式测试集。记录位于本机构建缓存 `target/phase1-repair-1219/audit-remaining-repeat.log` 和 `audit-remaining-focus-final.log`。

**补修前的构建与交付。** 当时复核上轮测试日志，未重跑全量。358 个导出文件与当时工作区一致，5 个原生组件、19 个 Windows 包文件、4 个 Web 核心文件与构建清单的 SHA-256 一致。补修前工作区仍含未提交改动，10 个新增文件只有 Git 添加意向，两份审阅文档和设备验收材料尚未跟踪。仅导出已暂存差异会遗漏实现和测试。交付时需核对实际纳入的文件，排除调试日志。

## 第二至第四阶段实施记录 · 2026-12-19

复核清单按依赖分批执行。下表记录修复后的行为，后文 F01–F20 的问题描述、错误数据与观察步骤保留为修复前对照。勾选表示该项列出的代码或本机验证已经完成，现场验收和产品决策另列。不同测试集存在重叠，数量不相加。

### 第二阶段 · 文件中心与目录

| 编号 | 实施结果 | 验证与边界 |
| --- | --- | --- |
| F05 | [任务预估](../apps/desktop/lib/transfer/transfer_center.dart#L522)与[发起投递](../apps/desktop/lib/transfer/transfer_page.dart#L397)使用同一组目标和有效路径。发送前展示新增量、剩余容量与重新选择提示，最终入队仍做原子校验 | [文件中心](../apps/desktop/test/file_center_test.dart#L868)在旧版观察到 32×5 仍发起 5 次连接，新版为 0。32×4 可入队 128 项。验证已在队列中的快传、部分失败、并发占用、临时会话释放及草稿保留 |
| F06 | [状态记录](../apps/desktop/lib/devices/device_history.dart#L39)保留来源、最后成功时间与最近结果。每 30 秒轮询 12 个目标，最多 32 个目标正常需三轮，设置 120 秒有效期。失效后回到未知，可主动再查 | [缓存测试](../apps/desktop/test/device_history_refresh_test.dart#L43)对在线和离线各连续失败 120 次。覆盖过期边界、活跃会话优先、切换服务、切页、后台与恢复。429、503 及成功的离线回复分别验证 |
| F07 | [登记任务](../apps/agent/src/directory_host.rs#L128)单次提交，区分限额、服务不可用、登记中断、缺失、错误及撤销。限额退避至少 30 秒，非受管任务明确上报停止 | 挑战前、入库前、入库后丢回包用本机模拟目录验证。构造后写出前由单测验证。已登记身份可重连，未入库的值不会自动重发 |
| F08 | [目录协商](../apps/signaling/src/main.rs#L567)保留协议 v1 与原成功报文。旧目录返回含义不明确的注册拒绝时，新 Agent 拒绝继续并提示版本不兼容 | 基准 8fd5bd9 与当前版本 Windows 无默认特性进程完成四种组合。实测正确、错误、缺失、重连、限额、在线撤销、建路由、升级与回滚。旧 Agent 接新目录时部分失败只能离线重试，两端都旧时仍可误报撤销。先升级目录，再升级 Agent，详见[部署说明](deployment.md) |
| F09 | [接收状态](../apps/desktop/lib/lan/host_enrollment.dart#L106)撤销后清理可分享 ID、邀请和文件名片，保留可用的 LAN 入口 | [恢复测试](../apps/desktop/test/host_recovery_test.dart#L356)覆盖同代撤销、旧代迟到、临时离线、重新登记和两种系统配置。四组进程实测在线撤销均识别为 revoked |
| F10 | [请求调度](../apps/desktop/lib/lan/local_requests.dart#L61)保留本地读写顺序。在线探测按来源和设备合并，最多 16 个不同目标，两个工作线程执行。退出取消等待和排队，已经发出的请求保留原生 5 秒超时，迟到结果丢弃，Dart 总等待上限 6 秒 | [真实 FFI 测试](../apps/desktop/test/local_requests_test.dart#L127)让两条本机 HTTP 阻塞，同时读历史和写设置，均先于放行完成。预热后每组 30 对、60 次本地调用，排队 P50/P95 正常为 0.268/0.516 ms，双阻塞为 0.314/0.581 ms，后者最大 47.336 ms。临时打点仅用于此次测量 |
| F11 | [独立就绪检查](../apps/signaling/src/main.rs#L417)返回缓存年龄、刷新记录及失败数。启动依赖和桌面预检采用就绪状态，进程存活单独检查 | 临时 SQLite 注入异常持续 11 秒，healthz 仍为 200，readyz 和业务查询为 503，恢复后登记、路由正常。旧目录缺少就绪接口时提示升级。未运行实际 Compose、反向代理 TLS 和公网部署 |

### 第三阶段 · 显示、画质与窗口交接

| 编号 | 实施结果 | 验证与边界 |
| --- | --- | --- |
| F12 | [Agent 画质控制](../apps/agent/src/collaboration/quality.rs#L20)保存原始请求，切源后重算。自动和超过 60 FPS 的请求每 2 秒检查刷新率，丢弃过时代次。可选状态回报请求与生效上限，旧 Agent 保留兼容路径 | 测试覆盖高低刷来回切换、固定低帧率、自动、限码率、切换中新请求以及新旧 Agent 显示。结果为配置上限，呈现帧率和低电量行为需真机验证 |
| F13 | [自动申请](../apps/desktop/lib/session/session_controller.dart)与[物理预设](../apps/desktop/lib/session/session_display_modes.dart)记录探测、创建、激活和失败。独立窗口与墙内聚焦共用启动判定，暂时繁忙延迟 500 ms 后只重试一次 | [独立窗口](../apps/desktop/test/floating_session_menu_test.dart)与[墙视图](../apps/desktop/test/wall_redesign_test.dart)验证缺驱动、创建繁忙、持续繁忙、已成功、失去控制、首帧后才可控和用户手动调整。离开、重连使旧回调失效 |
| F14 | [墙持有方](../apps/desktop/lib/wall/wall_window_screen.dart)交接前刷新并导出状态。主窗口核对窗口代次、viewer、目标、源代次及就绪状态，3 秒超时或申请中拒绝交接。Windows 和 macOS 使用独立消息，读取快照不激活墙 | [窗口测试](../apps/desktop/test/wall_window_test.dart)覆盖失败、过期、申请中、关闭、已有标签、只看与复用。保留连接时间、暂停、剪贴板、输入法和虚拟屏处理状态。真实双窗口与驱动联动待验 |
| F15 | [模式筛选](../apps/agent/src/resolution.rs#L12)在 128 项内优先保留当前模式、已验证预设和各尺寸高刷候选。仅能力协商成功时发送可选提示，旧版仍能解析原请求和回复 | 验证 127、128、129、384 项、重复和失效预设，排序末尾的有效预设仍可恢复。未统计真实驱动返回模式数量分布 |
| F16 | [Agent](../apps/agent/src/collaboration.rs#L788)与[桌面端](../apps/desktop/lib/session/session_display_modes.dart#L56)只接受物理原值或奇数轴向上取偶。继续校验屏幕、更新后的代次、有效令牌和期限 | Rust 双轴 100 组组合和 Flutter 奇宽、奇高、双奇、错误方向、两像素差、同代、旧代、错屏及过期回滚测试 |
| F17 | [虚拟屏租约](../apps/agent/src/desktop_session/virtual_display.rs#L179)区分手动移除、取消与最终终止。延续 F03 先停止采集，终止不再枚举、回切和重启采集 | 验证恢复顺序、启动计数、原屏缺失、手动移除、失败重试和租约清理。操作系统驱动实际拔出与阻塞另验 |

### 第四阶段 · 传输、命令行与历史

| 编号 | 实施结果 | 验证与边界 |
| --- | --- | --- |
| F18 | [调度器](../crates/nexdesk-transport/src/endpoint.rs)允许文件、终端、静帧的首个已发缺口等待 1 秒后在空闲反馈队列补发。三流合计每 250 ms 最多提升一条，仍让输入优先。新数据不绕过拥塞限制，只有确认进度更新期限 | [内存链路](../crates/nexdesk-transport/src/endpoint.rs#L1473)丢弃首段、保持正延迟梯度，控制先到，缺口补齐且带宽恢复后新记录才发送。[模拟时间](../crates/nexdesk-transport/src/reliable.rs)覆盖已预约分片和持续 30 秒无确认仍超时。目标为给健康会话恢复机会，失联仍有界退出 |
| F19 | [共享判定与重建](../crates/nexdesk-session/src/lan.rs#L903)供 CLI 与桌面使用。自动模式只允许一次受限回退，保持已核验身份、请求范围和中继限制。子进程关闭可直接取消连接。[CLI 与 Pi 选项](build.md) | 实际 Windows 本机目录、Agent、CLI bridge 跑 6 组。强制 WebRTC 的主机上自动回退与指定 WebRTC 成功，指定 Native 失败。拒绝信任、拒绝审批、等待中取消分别验证。只读未升级控制。原桥接进程在取消后 3 秒仍未结束，修正后及时退出。跨系统交互终端和远端 Shell 实机待验 |
| F20 | [历史写入](../crates/nexdesk-ffi/src/file_transfer/history.rs)独立计数运行时、打开库、繁忙、只读、无效与写入失败。沿用 SQLite 2 秒有界锁重试，只重试取锁。终态转换前取得清空代次，逐笔事务串行校验。成功清空后旧批次不会恢复 | 按 history 过滤的 10 项中，1 项验证 TURN 回退，9 项与历史相关。覆盖存储层只读及繁忙、部分失败、缺运行时、清空与迟到和文件发布。诊断只输出允许的计数，文件终态保持独立。计数为当前进程内数据，清空成功或重启后重置 |

### 第二至第四阶段验证结果

本轮按依赖将 F05–F11、F12–F17、F18–F20 划为三个批次。下表汇总 2026-12-19 在 Windows x64 工作区的最终结果。单项复核见上表，现场验收条件保留在各项下。

| 验证范围 | 结果 |
| --- | --- |
| Rust 1.96.0 | 工作区 Release 测试 624 通过、0 失败、13 忽略。忽略项涉及交互桌面、硬件编解码、本地 ICE 或终端环境。浏览器核心单独按 WASM 目标构建。全工作区格式检查及原生全目标 Clippy 严格检查通过 |
| Flutter 3.47.0、Dart 3.13.0 | 214 个文件格式检查通过，静态分析无问题。带本轮 FFI 与 Agent 的套件 805 通过、0 失败，4 项主题条件用例在无库环境单跑全部通过。按 CI 命令复核，主题 4、契约 3、投递及双栏 5 项均实际执行 |
| Web、CLI 与 Pi | 重新生成 wasm-bindgen 0.2.130 绑定，Web 类型、格式、ESLint 与生产构建通过。Web 20 项、触控 4 项、无默认特性 CLI 8 项、Pi 7 项、发布工具 13 项通过。Node 跨端契约与 Pi 类型检查通过 |
| Windows Release | 导出 358 个文件与当前工作树逐一比对一致。核对打包后的 Agent、Service、FFI 与独立构建产物 SHA-256 一致。提交基准、未提交状态、特性、工具版本和文件摘要见本机 `target/phase1-repair-1219/stage234/verification.json`，会随构建缓存清理 |

**复核中发现的测试问题。** 真实双栏测试原先选取第一个同名文本，两侧异步加载时可能误选远端文件，曾在并发全量测试中缺少上传确认框。[修正用例](../apps/desktop/test/file_panel_acceptance_test.dart#L317)等待两侧目标行后只拖动本地行。保留冲突确认、替换、文件内容和 SHA-256 校验。修改后通过并发全量与独立 CI 两轮验证。真实进程验证使用独立产物副本，避免运行中的 Windows 程序占用 Cargo 输出。

### 工程待办的进度

- **G02、G03**　[CI](../.github/workflows/checks.yml)对主题、投递和文件面板验证实际执行数。新增跨语言契约检查，验证结果见上表。同步[架构](architecture.md)、[流编号与重传](../crates/nexdesk-transport/README.md)、[部署](deployment.md)和[终端说明](build.md)。
- **G04**　临时单目录和真实 Agent，合计 228 次本机查询和 15 次建路由。三个并发主控各查 12 个目标，共用 IPv4 或同 IPv6 /64 时 24 成功、12 限额。可信代理传不同 IPv4 或不同 /64 时 36 成功。单目标集中查询，单来源与多来源分别 6 和 12 个明确离线，其余限额。31 秒后原出口 12/12 恢复，路由预算内 10/10、超额 0/5。保留配额，现场应按出口共享程度和目标集中度调整轮询。未推断公网吞吐。
- **G05、G06**　补首次部署核查与两套配置，保留既有默认值和用户选择。增加[跨语言样例](../tools/contracts/README.md)，Node 与 Dart 校验能力位、输入编号、登记和文件状态。Rust 部分为源码声明检查，上一版 FFI 和全平台二进制组合仍需单独验证。
- **G07、G08**　已分别提取画质探测、探测队列、历史持久化和回退判定。增加目录刷新状态、登记原因及历史失败计数。其余模块边界与全链路耗时指标继续跟踪。
- **G09、G10**　按 Git 清单导出桌面端并核对最终二进制。跨平台复现和物理设备验收仍按[设备测试清单](stage2-device-checklist.md)执行。

## 第一阶段实施记录 · 2026-12-19

范围为 F01、F02、F03、F04 和 G01。下表区分已完成的代码和自动化验证、尚待现场验收的项目。后续阶段的结果见本文开头。

| 项目 | 当前实现与回归证据 | 验证边界 |
| --- | --- | --- |
| F01 | [统一解析](../apps/desktop/lib/transfer/transfer_page.dart#L114) → [按目标构建发送清单](../apps/desktop/lib/transfer/transfer_page.dart#L364) → [主窗口统一授权](../apps/desktop/lib/ui/app_shell.dart#L1852)。旧实现新增用例有 5 项失败，修复后四个套件 76 项通过。[八组端口](../apps/desktop/test/file_center_test.dart#L1115)与[主窗口凭据隔离](../apps/desktop/test/transfer_layers_test.dart#L286)均已覆盖 | 手输和勾选使用同一设备标识。目录或别名换绑使旧目标失效，保留待发送文件。未做跨物理设备投递 |
| F02 | [控制通道](../apps/web/src/protocol.ts#L1014)记录成功按下的键和按钮，仅配对松开越过阈值。全释放失败时最多保留一个待释放标记，先于下次输入或心跳同步。[组合键](../apps/web/src/surface.tsx#L544)失败即清理。旧实现首批 5 项失败，现有[输入测试](../apps/web/tests/input.test.mjs#L99)共 9 项通过 | 实际 WASM 编码及模拟有序通道，覆盖触控、前后台切换、权限与重连。附加联调将 84 个已发送数据包交给 Rust ControlMessage::unpack，类型、按键码、按下状态和代次均相符。未接真实浏览器和被控操作系统 |
| F03 | [采集生命周期](../crates/nexdesk-media/src/capture.rs#L401)区分运行、切换、失败、终止。切换等待释放确认，启动失败尝试恢复旧源。超时或两次启动都失败时报告不可用。[会话清理](../apps/agent/src/desktop_session.rs#L1299)先停止采集，再恢复显示设置。旧实现在[慢退出测试](../crates/nexdesk-media/src/peer/source_switch_tests.rs#L97)中报告 Failed | [6 个媒体测试](../crates/nexdesk-media/src/peer/source_switch_tests.rs#L97)含[非预期退出](../crates/nexdesk-media/src/capture.rs#L1043)，连续 5 轮通过。另验证[旧代次输入](../apps/agent/src/desktop_session.rs#L1981)被拒绝。5 秒仅为等待采集资源释放确认的上限，不保证操作系统或其他清理步骤按时返回。多显示器驱动与真实切屏频率待现场验证 |
| F04 | [桌面进程环境](../apps/desktop/lib/lan/host_controller.dart#L417)过滤登记值，[Agent 受管入口](../apps/agent/src/directory_host.rs#L86)独立忽略，保留非受管 CLI 一次性读取。两处输入框保留有效值首尾空格。Rust 登记 3 项、Flutter 恢复和审批 65 项通过。[部署说明](deployment.md#L167)已同步 | [两个模拟来源](../apps/agent/src/directory_host.rs#L496)覆盖同源重建、换源与任务内重新构造消息，[桌面测试](../apps/desktop/test/host_recovery_test.dart#L207)覆盖进程环境、迟到事件和原值传递。另以最终版 Agent 进程连接两个本机临时目录服务，核对受管模式 5 条、固定来源 CLI 1 条登记消息。没有读取真实登记值或连接公网目录 |
| G01 | 登记弹窗和登记扩展均已加入 Git 暂存区。按 Git 文件清单将桌面端、FFI 头文件和[构建脚本](../tools/m1/build-windows-preview.ps1)的当前工作树内容导出到空目录，锁定依赖离线恢复后成功生成 Windows Release 应用 | 验证对象包含未提交的引用方。交付时须一起纳入，未创建提交。默认 Flutter 打包器未识别本机 VS 工具链，使用项目脚本调用 Flutter assemble 和 MSVC |

## 第一阶段验证结果

以下为最终代码的验证范围。定向测试与整套回归有重叠，不累计计算。

| 范围 | 结果 | 说明 |
| --- | --- | --- |
| 桌面端 | 771 项通过，另 4 项主题测试单独通过 | Git 清单导出的 356 份文件包含桌面代码、FFI 头文件和构建脚本。使用锁定的离线依赖，加载本轮构建的动态库和 Agent 运行测试。另在不加载原生库时运行主套件跳过的 4 项主题测试 |
| Windows Release | 构建通过 | 使用项目 Windows 预览构建脚本的 Release 模式。包内 Agent、服务程序和 FFI 动态库的 SHA-256 均与本轮 Rust Release 输出一致。未做安装、签名和升级验证 |
| Web | 20 项测试通过，触控套件 4 项通过 | ESLint、Prettier、TypeScript 检查及 Vite 生产构建通过。WASM 在 Web 测试中加载，Rust 主机回归排除仅面向 WASM 的浏览器核心 |
| Rust 工作区 | **603 项通过，0 项失败，13 项按项目配置忽略** | Windows Release，按 CI 排除 `nexdesk-browser-core`，包含文档测试。使用 `cargo test --release --workspace --exclude nexdesk-browser-core --offline --locked -- --test-threads=1`。忽略项需要本机 ICE、媒体编解码硬件或交互桌面等条件 |
| Rust 媒体 | 默认特性下验证慢退出、并发停止、超时、回切与意外退出，关闭默认特性后 5 项切源用例通过 | Windows 下的内存传输和合成图案，不计为多屏驱动验收 |
| 工程检查 | 通过 | Rust 格式检查与 Clippy 严格检查、Flutter 静态分析、Git 工作区及暂存区差异空白检查 |

**复测记录。** 初次在受限环境中运行真彩连接用例时首帧超时，在可访问本机桌面的环境中单独及整套复测均通过。新增的线程意外退出测试最初缺少 Tokio 运行时，改为异步测试后通过。并行编译其他产物期间，[UDP 模拟](../crates/nexdesk-transport/tests/udp_simulation.rs)的 5 Mbps 逐帧交付、延迟重传、弱网文件进度 3 项曾失败。停止并行编译后，整套串行复测和同一二进制的两轮独立重跑均为 8 项通过，连续 3 轮无失败。未修改传输模块、测试断言或超时阈值。仅凭这些结果无法确定负载是否是唯一原因。

**升级注意事项。** 曾在桌面进程中设置 `NEXDESK_ENROLLMENT_KEY` 的部署，首次登记时需核对 ID 服务地址并在桌面界面填写。已登记设备可使用原有身份，非受管固定目录 CLI 仍可读取一次。回滚到旧桌面端和旧 Agent 之前应先移除桌面启动环境中的全局登记值。

## 1. 结论与排期

上一份报告的四个 P1 均有依据。F01、F02、F03 已在相应代码层复现，F04 的发送路径已确认，实际触发取决于部署配置。这四项与 G01 已纳入第一阶段。

将第 6.2 节第 4 项拆成两个独立问题，将容量预算单列为 G04，得到 **20 项功能、兼容性与可靠性发现**。另有 **10 项交付、工程和产品待办**。这些项目的证据强度和发布影响不同。

| 证据 | 编号 | 本次能够确认的范围 |
| --- | --- | --- |
| 行为复现，11 项 | F01、F02、F03、F05、F06、F09、F12、F13、F14、F16、F20 | 临时用例直接观察到错误决定、缺包、状态或写入结果。每项都注明模拟层与下游影响边界 |
| 机制复现，3 项 | F07、F11、F18 | 复现了注册表判定顺序、缓存过期、跨流超时条件。部署中的完整故障链仍需验证 |
| 源码确认，6 项 | F04、F08、F10、F15、F17、F19 | 调用路径和缺少的保护有源码依据。未对真实凭据、混合版本、特定驱动、长等待或跨平台连接做端到端实验 |

| 优先级 | 建议安排 | 涉及范围 |
| --- | --- | --- |
| P1，4 项 | 优先进入最近一轮修复 | F01 收件人、F02 Web 输入、F03 切屏、F04 登记来源 |
| P2，13 项 | 按功能批次进入回归 | F05–F14、F16、F19、F20。部署允许混版时将 F08 提前到升级前 |
| P3，3 项 | 先测适用范围、成本和退化条件 | F15 模式过多、F17 断开额外采集、F18 批量流饥饿。F18 先做整链路试验，再决定策略 |

**排期依赖。** F01 的目标解析结果供 F05 计算容量。F04、F07、F08 共用目录登记测试矩阵，F09 单独修界面。F03 先明确切换与退出状态，F12、F13、F16、F17 复用同一组显示器代次和生命周期测试。F06、F10、F11、G04 统一区分离线、失败、限流和服务尚未就绪。各批优先加能在当前版本揭示问题的测试，再改实现。

## 2. 优先处理的四项

### F01 · P1 · 行为复现 · 原 4.1　文件中心会合并不同目标，也会把同一目标算两次

修复前的[文件中心匹配](../apps/desktop/lib/transfer/transfer_page.dart#L114)直接比较地址、显示码和名称。[发送入口](../apps/desktop/lib/transfer/transfer_page.dart#L397)据此决定要不要处理手输内容。[主窗口](../apps/desktop/lib/ui/app_shell.dart#L1852)实际按目录、地址和端口匹配，[LAN 解析器](../apps/desktop/lib/connection/desktop_settings.dart#L281)还会折叠全角冒号。默认端口为 [53980](../crates/nexdesk-core/src/target.rs#L6)。

用同一个 IPv4 地址、一个文件和模拟连接回调测试。两个勾选端口与四种输入共八组，下表列出关键对照。

| 勾选的端口 | 手输内容 | 解析后的端口 | 观察到的连接回调数 | 应有目标数 |
| --- | --- | ---: | ---: | ---: |
| 53980 | 裸 IP | 53980 | 1 | 1 |
| 60000 | 裸 IP | 53980 | **1** | **2** |
| 60000 | IP:53980 | 53980 | 2 | 2 |
| 60000 | IP:60000 | 60000 | 1 | 1 |
| 60000 | IP：60000（全角） | 60000 | **2** | **1** |

两次回调使用两个模拟 viewer 时也有两次模拟上传。真实投递还取决于是否复用 viewer、接收方审批和快传状态。未观察到真实文件重复落盘或跨目录误传。当前已有[切换服务确认](../apps/desktop/lib/ui/app_shell.dart#L596)，需要保留。

- [x] 抽出统一解析函数，预览、发送、失败重试共用同一份目标列表。LAN 使用规范化地址和有效端口，目录使用规范化来源与设备 ID。解析名称后再按目标去重，重名时要求明确选择。服务切换后使旧预览失效。
- [x] 在 [file_center_test.dart](../apps/desktop/test/file_center_test.dart#L1115) 和主窗口集成用例覆盖八组输入、带方括号的 IPv6、同名、多目录同 ID 和部分失败。断言预览数、目标集合、授权请求与实际上传任务一致。

### F02 · P1 · 行为复现 · 原 4.2　Web 积压时丢失按键松开

修复前用真实 [RemoteSession.send](../apps/web/src/protocol.ts#L1014) 与本地 WASM 编码，模拟通道按实际发包长度累加。初始缓冲 32,768 字节时按下成功，新增 14 字节后为 32,782，松开返回 false。排空再发心跳成功，未补松开。初始为 0 时按下、松开均成功，初始为 32,769 时两者均被拒绝。显式 Release 在这三组积压条件下都可发出。

修复前，[键盘事件](../apps/web/src/surface.tsx#L336)只在发送成功后更新集合，[组合键](../apps/web/src/surface.tsx#L544)忽略中间失败，[心跳处理](../apps/agent/src/desktop_session.rs#L1585)不补松开。失焦、显式释放和断连恢复可终止残留状态。只确认了客户端缺包，实际操作系统按键保持时间未知。

- [x] 给已按下按键的松开提供优先发送或有界补偿。通道仍可用时失败可退回 Release，连 Release 也失败时标记待释放，在恢复输入前先同步并清理本地集合。组合键失败立即停止并清理。
- [x] 覆盖阈值上下各一字节、组合键中途积压、失焦、通道关闭、重连、权限丢失及触控与鼠标释放。用接收端状态断言无残留修饰键，避免只检查发送函数返回值。

### F03 · P1 · 行为复现 · 原 5.1　Native UDP 切源期间把采集暂缺报告为连接失败

修复前的[切换代码](../crates/nexdesk-media/src/peer.rs#L1397)取走旧线程，释放采集锁后等待退出。[采集状态](../crates/nexdesk-media/src/capture.rs#L647)将线程暂缺视为不可用，[Native 分支](../crates/nexdesk-media/src/peer.rs#L1397)返回 Failed。[会话循环](../apps/agent/src/desktop_session.rs#L1017)在[切屏保护](../apps/agent/src/desktop_session/sources.rs#L106)之前先检查失败并退出，允许重连。

在隔离副本使用内存传输、合成图案和软件编码。仅给旧线程退出加等待门，在真实 `switch_source` 等待期间每隔约 101 ms 读一次。两次均为底层 Connected、采集 unavailable、HostPeer Failed。放行后恢复 Connected。初始暂停与非暂停均复现。没有使用真实桌面或驱动，未测每次切屏的断线概率。WebRTC 走另一条状态路径。

- [x] 显式区分稳定、切换、回切、失败和最终退出。切换中仅豁免预期的短暂缺失，保留真实断网、控制流关闭、撤销、编码失败和超时处理。保留新源线程创建同步失败时回切旧源的逻辑。
- [x] 在内存链路中阻塞旧线程超过两次检查周期，验证媒体与传输均保持连接。单独验证输入在新画面确认前禁用、成功后恢复。另测新源线程创建失败后恢复、两次创建均失败、等待超时、并发切换、断开和最终停止。
- [x] **补修 F03 · 采集初始化**　区分线程创建与采集源就绪，在有界时间内确认初始化成功。提交前异步失败时恢复旧源和原暂停状态，双失败或超时要明确退出。用首帧前失败、隐藏起步、迟到成功、切换中停止和撤销做对照，保证停止优先、不会并行占用新旧源。
- [ ] **现场验收**　在 Windows、macOS 真实多屏和虚拟屏环境记录切源耗时、首帧、连接退出原因与重连次数。包含切源时撤销、断网、驱动阻塞与恢复。

### F04 · P1 · 源码确认 · 原 5.2　受管 Agent 的环境登记值缺少目录来源约束

修复前[受管进程启动](../apps/desktop/lib/lan/host_controller.dart#L425)默认继承父环境。[改目录或改变部分权限](../apps/agent/src/receivers.rs#L330)会新建接收任务。[任务入口](../apps/agent/src/directory_host.rs#L128)重新读取 `NEXDESK_ENROLLMENT_KEY`，[构造登记消息](../apps/agent/src/directory_host.rs#L116)未将其与原目录绑定。同一次任务只取一次，重建任务又可读到。触发需要父环境有值、任务重建到另一来源且进入登记阶段。

[桌面弹窗](../apps/desktop/lib/lan/host_enrollment.dart)和[受管命令](../apps/agent/src/receivers.rs#L71)已有来源和代次检查。仅用弹窗且环境无值时不满足上述条件。没有读取真实环境值或向外部目录发请求，不能据此认定已有凭据外发。

- [x] 默认从受管子进程环境排除该变量，并在 Agent 受管入口拒绝无来源的环境登记值。保留非受管部署方式。若需支持桌面无人值守登记，配置中显式绑定规范化服务来源，切换时清理旧状态。
- [x] 使用两个模拟目录来源和无意义标记，验证同源重建、换源、代理重连、过时代次、已登记重连、无环境值和命令行部署。另一来源收到的消息不含旧标记，日志与持久化配置也不记录标记。同步 G03 的部署说明。

## 3. 文件、登记和目录 · 第二阶段

### F05 · P2 · 行为复现 · 原 4.3　超额批量投递在建立会话后才被拒绝

[逐台连接](../apps/desktop/lib/transfer/transfer_page.dart#L424)早于[按 viewer 和路径构造任务](../apps/desktop/lib/transfer/transfer_center.dart#L522)及[128 个活动上传上限](../apps/desktop/lib/transfer/transfer_center.dart#L175)。空队列、每台 32 个不同文件，四台触发 4 次连接回调、入队 128 项。五台触发 5 次回调、入队 0 项、上传调用 0 次。现有逻辑会提示错误并清理，复用已有快传也可能无需新审批。不能把回调数等同于真实弹窗数。

- [x] 在 F01 解析完成后，结合活动任务、重复路径和可复用目标预估上传队列可用量。在确认前显示预计新增数与剩余容量，超额时提供拆批或重新选择。保留最终原子校验，避免并发入队超额。
- [x] 空队列 32×4 可入队，32×5 在请求授权前得到拆批提示。覆盖已有活动任务、重复目标、队列动态变化和部分拒绝，确保已建临时会话得到释放，无重复投递。
- [x] **补修 F05**　审批期间目标变离线或被移出列表时，依据本批次原始目标及实际成功集合判断是否保留草稿。失败目标恢复后允许重新选择，重试不重复投递成功目标，提示与实际结果一致。加入双目标审批期间刷新与正常拒绝的对照用例。
- [x] **补修 F05 · 文件会话名额**　确认前同时预估任务和新会话数。计入已有、批次和待建会话，排除确实能复用且不占名额的快传。已知放不下时在首个连接请求前提示拆批，保留连接时复查和部分失败恢复。覆盖已有 14、15、16 个会话、待建、借用和审批途中名额变化。

### F06 · P2 · 行为复现 · 原 4.4　在线状态缺少有效期，连续失败延长旧的禁选状态

[缓存写入](../apps/desktop/lib/devices/device_history.dart#L317)保留上次成功文案，无时间信息。[主窗口](../apps/desktop/lib/ui/app_shell.dart#L1423)将其用于[选择资格](../apps/desktop/lib/transfer/transfer_page.dart#L45)。首次返回离线，模拟每 30 秒查询一次，连续 120 次失败后仍是“上次查询离线”。第 122 次返回在线即恢复。这是模拟时间下的 120 次直接查询，真实轮询有轮转预算。已有活跃会话等证据可以覆盖缓存，[手输地址](../apps/desktop/lib/transfer/transfer_page.dart#L114)也可重试。

- [x] 将状态改为枚举、最后成功时间、最近尝试结果和来源。短暂失败保留带时间的上次结果，超过约定有效期回到未知。分开处理离线、未知、查询失败和限流，提供手动重试。
- [x] 覆盖离线和在线两种旧值、边界时刻、页面切前后台、切目录、恢复及活跃连接优先。未知状态可发起连接尝试，仍需通过真实连接和授权检查。用 [device_history_refresh_test.dart](../apps/desktop/test/device_history_refresh_test.dart#L43) 保留轮转和防重入约束。

### F07 · P2 · 机制复现 · 原 6.1 第一项　首次登记的暂时失败可能转成再次索要密钥

[Agent](../apps/agent/src/directory_host.rs#L116)构造消息时取走一次性值，先于写出完成。[注册表](../apps/signaling/src/store.rs#L111)先识别已登记设备，再判是否需要登记值，随后才判额度。[服务端](../apps/signaling/src/main.rs#L567)在 Limited 时不发送明确原因。临时 SQLite 填满同来源 10 个新设备额度，下一新设备携带有效标记得到 Limited，去掉标记重试得到 KeyRequired，已登记设备仍为 Registered。

受影响的是要求登记值的新设备，在值被取走后、服务端尚未入库前发生失败或限额。[受管任务会等待重新输入，非受管目录任务会结束](../apps/agent/src/directory_host.rs#L146)。挑战前失败、已成功入库仅回包丢失都不同。一次性消费符合[部署说明](deployment.md#L167)，完整网络中断时序尚待联调。

- [x] 明确区分限额、临时错误、要求输入、输入无效与撤销。提供对应提示、退避和可用的重新登记入口。保留一次性输入约束，避免静默重发，非受管模式要能观测到目录任务退出。
- [x] 用假目录分别在挑战前、构造后写入前、入库前、入库后回包前断开。验证已入库身份可恢复，达到配额时显示限额，切换来源或代次后旧值失效，非受管模式能按文档恢复。

### F08 · P2 · 源码确认 · 原 6.1 第二项　混合版本对登记失败的解释不一致

对比 `8fd5bd9` 与当前工作区，[协议版本](../crates/nexdesk-directory/src/lib.rs#L13)仍是 1，[ToHost](../crates/nexdesk-directory/src/lib.rs#L329)增加两个回复类型。基准提交中无有效登记值时旧目录可返回 Revoked。新 Agent 按撤销处理。旧 Agent 无法解码新目录的新增回复，可能按连接错误重试。已登记且身份匹配的常规重连不走这条路径。本结论仅覆盖这两份代码，未遍历发行历史。

- [x] 明确混版支持范围。支持混版时引入能力协商或可识别的兼容回复，无法判别时提示版本不兼容。要求同步升级时在部署、预检和启动提示中明确说明。保留真实撤销的拒绝语义。
- [x] 以基准与当前两套 Agent、目录组成 2×2 矩阵，覆盖老设备、首次登记、缺失、错误、限额、真实撤销及回滚。不得把普通登记失败提示为已撤销，旧端无法兼容时给出升级路径。

### F09 · P2 · 行为复现 · 原 6.1 第三项　同代撤销后仍保留可复制的旧设备 ID

[Agent 上报撤销](../apps/agent/src/directory_host.rs#L174)时不再给设备号。[HostController](../apps/desktop/lib/lan/host_enrollment.dart#L106)使用空值合并保留旧值。改用 [host_recovery_test.dart](../apps/desktop/test/host_recovery_test.dart#L356) 的 Windows、macOS 两套模拟配置，online → revoked 后两者仍有 ID。[设备详情](../apps/desktop/lib/devices/devices_page.dart#L515)及[协助页](../apps/desktop/lib/assist/assist_page.dart#L378)按 ID 生成分享信息。复现的是状态残留，未证明撤销后仍可访问。

- [x] 区分历史展示 ID 和可分享 ID。撤销时同步更新设备详情、协助页、复制邀请与[文件名片](../apps/desktop/lib/lan/host_enrollment.dart#L125)。LAN 独立可用时明确标注 LAN 地址。
- [x] 验证同代撤销、旧代事件迟到、暂时离线、换源和新登记。撤销后所有复制入口都不再输出旧服务 ID，LAN 仍可用，新登记后只展示新 ID。
- [x] **补修 F09**　文件名片清空应在原生端确认成功后更新已发布状态。清空失败后支持有界恢复，旧代次的迟到写入不能覆盖新名片。补充首次清空失败、重复通知、换源和旧库不支持操作的测试。

### F10 · P2 · 源码确认 · 原 6.1 第四项　在线查询和本地读写共享串行执行队列

[同一引擎按动态库路径复用工作线程](../apps/desktop/lib/lan/native_desktop.dart#L556)，[请求同步执行](../apps/desktop/lib/lan/native_desktop.dart#L617)。[FFI](../crates/nexdesk-ffi/src/desktop.rs#L2195)等待[在线探测](../crates/nexdesk-directory/src/lib.rs#L452)，同队列设置和历史可能等待。首页最多同时提交 6 或 3 个目标，全部依次耗尽 5 秒时约为 30 或 15 秒。这个估算只适用于请求排在这些探测之后的情况。[设备页](../apps/desktop/lib/devices/device_history.dart#L291)逐个等待、轮转且防重入，不能按 12 个并发计算。未测得界面主线程卡死。

- [x] 分离网络查询与本地操作，网络侧限制并发，按来源和目标合并请求，支持超时、页面退出取消和过期结果丢弃。保持同一份设置写入的顺序。
- [x] 用可阻塞假探测器占住网络操作，再提交历史读取、设置保存。两项应在释放探测器之前完成。记录队列等待分位数，对照正常网络并测试切源、切页和退出。

### F11 · P2 · 机制复现 · 原 6.1 第五项　存活探针不能判断目录业务是否就绪

[healthz](../apps/signaling/src/main.rs#L362)固定报告存活和协议版本，[后台刷新](../apps/signaling/src/main.rs#L427)独立执行。将临时注册表[缓存时间](../apps/signaling/src/store.rs#L201)回拨一个心跳周期，allowed 从允许变成错误，刷新后恢复允许。[在线心跳](../apps/signaling/src/main.rs#L644)遇到该错误会中断等待重连，不能据此判断为设备被撤销。[Compose](../deploy/compose.yaml#L26)和[客户端状态](../crates/nexdesk-directory/src/lib.rs#L387)使用存活结果，易产生就绪误解。未做实际容器故障注入。

- [x] 保留存活检查，补独立就绪判断、缓存年龄、上次刷新成功时间与失败次数。按就绪结果调整依赖启动和界面说明，避免用临时数据库故障触发持续进程重启。
- [x] 注入持续刷新失败，到达过期阈值后存活仍成功、就绪失败、业务拒绝使用过期状态。恢复刷新后就绪与正常重连均恢复。保留真实登记和路由冒烟检查。

## 4. 画面、窗口、传输与历史 · 第三及第四阶段

### F12 · P2 · 行为复现 · 原 6.2 第一项　切屏不会自动恢复原请求的帧率上限

[Agent](../apps/agent/src/collaboration.rs#L215)只在接到画质请求时读取刷新率，[媒体层](../crates/nexdesk-media/src/peer.rs#L1249)保存裁剪值，切换复用设置。Rust 合成源试验请求 120 FPS、给定 60 Hz，切源且刷新画质后仍为 60，再用 120 Hz 重放同一请求才变为 120。[独立窗口](../apps/desktop/lib/lan/session_screen.dart#L494)模拟从物理屏 P 换到 S 时，画质调用总数仍为 1。两组试验分别验证上限和重发行为，未测硬件实际帧率。[屏幕墙部分路径](../apps/desktop/lib/wall/wall_session.dart#L261)及[重连](../crates/nexdesk-ffi/src/collaboration.rs#L976)已有重发。

- [x] 分开保存用户原始请求和实际生效值，切源或刷新率改变后按新源代次重算。由一处负责重算，避免窗口、FFI 和 Agent 重复重发，丢弃旧代次结果。
- [x] 测明确请求 120 FPS 下 60→120→60 Hz、固定低帧率、自动、码率上限、低电量和切换途中改画质。[macOS 的既有限制](../crates/nexdesk-media/src/quality.rs#L124)需保留。分别断言请求值、有效上限、编码器配置。
- [x] **补修 F12 · 探测超时**　调度器独立处理排队和执行期限，超期回复一次并清理请求，限制未返回的系统查询数量。验证探测持续未返回时固定低帧率请求可独立处理或按时失败，后续请求能恢复，切源、撤销及迟到结果不会覆盖新画质。
- [ ] **现场验收**　在高低刷屏幕上记录实际呈现帧率与低电量结果，覆盖 Windows、macOS。

### F13 · P2 · 行为复现 · 原 6.2 第二项　虚拟屏探测或申请失败后漏用物理屏预设

[独立窗口](../apps/desktop/lib/lan/session_screen.dart#L525)与[墙内聚焦视图](../apps/desktop/lib/wall/focus_session_view.dart#L64)先记住选中屏幕。[预设判断](../apps/desktop/lib/session/session_display_modes.dart#L98)在探测中或支持自动创建时跳过，[自动申请失败](../apps/desktop/lib/session/session_controller.dart#L165)没有恢复回调。给模拟后端提供与当前模式不同的记忆预设，在独立窗口观察到下列差异。

| 状态序列 | 实际调用 |
| --- | --- |
| 开始就缺驱动 | 查询模式，应用物理预设 |
| 探测中 → 同一屏幕缺驱动 | 仅查询模式，未应用 |
| 支持创建 → 创建返回 Busy → 同一屏幕缺驱动 | 请求创建，查询模式，未应用 |
| 上述探测中场景再改选另一物理屏 | 重新查询并应用 |

- [x] 把已检查、等待探测、创建中、虚拟屏已生效、失败可恢复分开。缺驱动、申请失败或模式查询暂时繁忙后，按连接代次和显示器重新评估一次，抑制无限重试和用户操作后的自动覆盖。
- [x] 在 [floating_session_menu_test.dart](../apps/desktop/test/floating_session_menu_test.dart#L403) 与墙内聚焦测试覆盖上表，并测创建成功保持协商尺寸、用户已手调、失去控制权和过期回调。

### F14 · P2 · 行为复现 · 原 6.2 第三项　主窗口复用独立墙会话时带入旧快照

[独立墙](../apps/desktop/lib/wall/wall_window_screen.dart#L212)主要报告初始 launch，[主窗口](../apps/desktop/lib/ui/workspace_handoff.dart#L128)不会持续更新外部格子的会话状态。[复用分支](../apps/desktop/lib/ui/workspace_handoff.dart#L182)只主动轮询本地格子。用 [wall_window_test.dart](../apps/desktop/test/wall_window_test.dart#L1550) 的模拟窗口，加入独立墙后推进 2.1 秒，从设备页点远程控制。复用 viewer 7，发往标签窗口的 connectedAt 仍为空，观察到的墙消息只有 addSession 和 deckState。

[控制器 attach](../apps/desktop/lib/session/session_controller.dart#L63)依赖该字段判断是否已经尝试创建虚拟屏。实际需要初始时间为空、没有可直接聚焦的标签、已手动关闭虚拟屏、仍有控制权且启用自动创建等条件，才可能再次申请。活跃虚拟屏和只读模式有保护。未观察到真实系统产生两块屏。

- [x] 交接时让持有会话的墙窗口轮询后导出快照，可复用已有 selectSession 和弹出流程。按 viewer 传递虚拟屏启动状态，校验窗口和画面代次，处理持有窗口关闭与请求超时。
- [x] Windows 上的模拟窗口验证成功交接、只看、申请中、超时迟到、错误画面代次和已关闭窗口。
- [x] **补修 F14**　让快照关联真实连接代次，校验请求至交接期间是否跨越重连。即使 viewer、目标、画面代次均相同，也需拒绝旧连接快照。将上述重连、窗口关闭和超时对照加入正式测试。
- [x] **实测补修 F14 · P1**　[关闭通知](../apps/desktop/lib/lan/session_window.dart)同时返回暂停状态。[墙内接管](../apps/desktop/lib/wall/wall_controller.dart)核对 viewer 和标签，按当前连接代次与控制权决定是否允许输入。已验证放大、再弹出、同步输入、显式恢复、取消、超时、只读、迟到及正常对照。现场复测单列。
- [x] **实测补修 F14 / F12 · P2**　[标签页](../apps/desktop/lib/lan/session_screen.dart#L718)返回最后成功确认的请求，按同一标签和连接代次交给[墙内会话](../apps/desktop/lib/wall/wall_session.dart#L121)。已覆盖关闭预设记忆、降帧确认、缩略图切换、请求失败、迟到回执、排队请求、重连换代、放大及再次弹出。真实双窗口复测单列。
- [ ] **现场验收**　使用包含本次补修的客户端覆盖独立墙连接 → 关闭虚拟屏 → 回主窗口远控、已有标签、只看、重连、墙内弹出和原窗口关闭。按文首两个次序核对暂停和画质，复核剪贴板、输入法和连接计时，确保同一代无多余创建或重复连接。

### F15 · P3 · 源码确认 · 原 6.2 第四项 A　超过 128 个显示模式时高端候选优先被截断

[Windows](../crates/nexdesk-platform/src/display_windows.rs#L79)、[macOS](../crates/nexdesk-platform/src/display_macos.rs#L112)、[Linux](../crates/nexdesk-platform/src/display_linux.rs#L74)按尺寸和刷新率升序去重。[Agent](../apps/agent/src/resolution.rs#L12)只保留前 128 项，[FFI](../crates/nexdesk-ffi/src/collaboration.rs#L88)再过滤未包含的记忆项。当前模式另行返回，存储记录仍在。未统计实际驱动返回超过 128 项的比例。

- [x] 在协议大小限制内优先保留当前和原生端已传入的有效预设，兼顾各尺寸主流刷新率。需要完整候选时提供分页或目标模式校验。由于记忆项在主控端，不能假定 Agent 已知道该值。
- [x] 构造 127、128、129 和更多模式，包含重复项、已失效预设和排序末尾的最高有效模式。已传入的末尾预设能被找到并恢复，失效项不可应用，旧客户端仍可解析。
- [x] **补修 F15 · Web 记忆项**　Web 仅在能力协商通过后传入本屏有效记忆项，旧主机沿用兼容请求。用 128、129 项及更大列表验证低频、高频和失效项，确认标记与可选模式一致，不自动应用，也不把未枚举模式加入候选。

### F16 · P2 · 行为复现 · 原 6.2 第四项 B　奇数物理尺寸和偶数画面尺寸的确认规则不一致

[物理模式校验](../crates/nexdesk-platform/src/display.rs#L18)允许奇数边长，[会话画面](../apps/agent/src/desktop_session.rs#L1548)对齐到偶数。[Agent 确认](../apps/agent/src/collaboration.rs#L788)允许一像素差，[Dart](../apps/desktop/lib/session/session_display_modes.dart#L56)要求完全相等。预览 1365×768，同屏、新代次、未过期时，报告宽度 1365 可确认，1366 和 1367 均不可确认。真实触发还要驱动支持且应用后读回奇数模式。

- [x] 明确物理尺寸、源画面和编码对齐的转换，按同一规则核对。可优先使用当前物理模式回读。限制允许的对齐差异，继续校验显示器、代次、令牌和预览期限。
- [x] 扩展 [wall_redesign_test.dart](../apps/desktop/test/wall_redesign_test.dart#L1155)，覆盖宽或高为奇数、两者皆奇、合法向上取偶、错误方向、相差两像素、旧代次和超时回滚。

### F17 · P3 · 源码确认 · 原 6.2 第五项　最终退出时可能额外重建一次采集

**第一阶段联动。** F03 的终止状态已阻止退出时再次启动采集。第三阶段对租约清理、手动回切及原屏缺失补充了验证，保留真机验收任务。下文为修复前路径。

[会话清理](../apps/agent/src/desktop_session.rs#L1299)仍持有 peer，先恢复状态再停采集。[恢复](../apps/agent/src/resolution.rs#L222)释放租约时，[虚拟屏回调](../apps/agent/src/desktop_session/virtual_display.rs#L179)在原屏仍可用时[切回并重建采集](../apps/agent/src/desktop_session/virtual_display.rs#L183)。手动关闭虚拟屏后仍需继续观看。最终退出走同一流程可能多做工作，未证实线程泄漏。

- [x] 明确区分手动关闭、取消创建、最终退出。最终退出先完成必要的采集释放，再移除虚拟输出、恢复物理设置，避免在即将销毁的 peer 上重新启动采集。
- [x] 保留[现有恢复顺序用例](../apps/agent/src/desktop_session/virtual_display.rs#L498)，增加采集启动和停止计数。断开后无额外启动、租约只清理一次，手动关闭仍可看原屏，原屏已拔出时仍清理虚拟屏。
- [ ] **现场验收**　物理拔屏和驱动阻塞下实测租约释放、显示设置恢复和退出时间。

### F18 · P3 · 机制复现 · 原 6.2 第六项　批量流无法重传时可能拖累整条连接

[可靠流](../crates/nexdesk-transport/src/reliable.rs#L134)在实际发包后开始计时，确认取得进展才更新预算。控制流 12 秒，其他流 30 秒。[连接主循环](../crates/nexdesk-transport/src/endpoint.rs#L807)检查任一流超时。[文件、终端、静帧](../crates/nexdesk-transport/src/endpoint.rs#L1009)的重传也依赖[批量调度许可](../crates/nexdesk-transport/src/congestion.rs#L364)，协作流走反馈队列。

在真实 Controller 与 SendWindow 上使用模拟时间。文件首段已发且未确认，每 100 ms 输入一次正 1 ms 的单向延迟梯度样本，连续 300 次批量发送均受限，控制流 300 次确认正常。到第 30 秒文件窗口超时，同期仅排队未发的窗口及控制窗口均未超时。该试验独立驱动计时与调度组件，未跑完整网络循环。已有[超时测试](../crates/nexdesk-transport/src/reliable.rs#L337)明确约束 30 秒，不能直接删除保护。

- [x] 使用内存链路验证已发文件数据丢失后控制流仍优先、受限期间只补发首个缺口、带宽恢复后允许新数据。保留发送窗口无进度时的超时退出。
- [x] **补验 F18**　用同一对端点持续制造拥塞和文件丢包，保持控制心跳，分别测试恢复与完全失联。记录排队时间与已发未确认时长，对比正常和拥塞下的控制延迟，验证无无限积压、真正失联有界退出，并说明结束整条连接的条件和恢复策略。

### F19 · P2 · 源码确认 · 原 6.2 第七项　CLI 和 Pi 的跨引擎回退能力有限

[CLI](../apps/cli/src/main.rs#L112)使用[平台默认引擎](../crates/nexdesk-core/src/lib.rs#L61)，[命令参数](../apps/cli/src/main.rs#L81)没有引擎选择，[Pi](../extensions/pi/index.ts#L106)复用 CLI。Windows 或 macOS 默认 Native UDP 与只接受 WebRTC 的主机组合可触发[引擎不匹配](../apps/agent/src/desktop_session.rs#L234)。同引擎组合不受此项影响。

修正前次因果说明。[通用目录连接](../crates/nexdesk-session/src/lan.rs#L1043)中的关闭回退回调只关系到[本地 TURN 兼容分支](../crates/nexdesk-session/src/lan.rs#L1138)。处理主机拒绝还需要桌面已有的[外层重试](../crates/nexdesk-ffi/src/desktop.rs#L1417)与[条件判定](../crates/nexdesk-session/src/lan.rs#L903)。仅修改该回调无法补齐 CLI。

- [x] 在会话层复用允许回退的判定及重建连接流程。CLI 支持自动、强制 Native、强制 WebRTC，Pi 透传。有条件地只重试一次，保留已核验身份、授权范围、中继要求与取消语义。
- [x] CLI 参数、Pi 桥接透传及本机目录、Agent 和 CLI 三进程测试。覆盖强制选择、拒绝授权、撤销信任确认和等待时关闭。
- [ ] **现场验收**　跨 Linux、Windows、macOS 组合验证 view、shell、bridge 与 Pi。覆盖主机不匹配、本地中继不兼容、强制引擎、构建无 WebRTC、用户取消和正常拒绝，后两类不自动重试。

### F20 · P2 · 行为复现 · 原 6.3　传输完成后历史写入失败缺少独立反馈

[文件终态](../crates/nexdesk-ffi/src/file_transfer.rs#L1303)与[异步写历史](../crates/nexdesk-ffi/src/file_transfer/history.rs#L127)分开。缺少运行时或 Store 打开失败会直接返回，逐条写入仅汇总是否至少有一条成功。给隔离 SQLite 连接加测试用只读开关，正常写入后有 1 条，只读时底层写入明确报错，调用 append_history 后仍为 1 条，恢复写入后变为 2 条。未模拟真实磁盘损坏。该证据只说明历史可能缺失，无法据此推断文件损坏。

- [x] 区分传输结果和历史保存结果。记录失败类别和条数，向诊断或界面给出可理解的提示。对短暂繁忙采用有界、可去重的重试，定义清空历史与在途写入的先后关系。
- [x] [历史模块](../crates/nexdesk-ffi/src/file_transfer/history.rs#L423)验证部分失败、无运行时、清空与迟到写入。存储层验证只读、繁忙及重试无重复。
- [x] **补验 F20**　验证任务已入队但尚未执行时关闭运行时，分别注入只读、锁超时和锁释放，核对 FFI 的 runtime、read_only、busy 计数与历史行数。覆盖重复终态、清空后迟到和文件仍为成功的组合。

## 5. 交付、工程与产品待办

以下 10 项单独跟踪。交付遗漏和 CI 覆盖可直接检查，其余按部署规模、产品目标与实际维护成本决定。每项均给出完成判据。G04、G06、G08 的已完成部分见前文实施记录，下列待办按缺口分别勾选。

- [x] **G01 · 本次交付完整性，优先处理。** [host_controller.dart](../apps/desktop/lib/lan/host_controller.dart#L21) 与 [app_shell.dart](../apps/desktop/lib/ui/app_shell.dart#L17) 已引用 [host_enrollment.dart](../apps/desktop/lib/lan/host_enrollment.dart) 和 [enrollment_dialog.dart](../apps/desktop/lib/assist/enrollment_dialog.dart)，两份依赖在复核时仍未跟踪。仅分发已跟踪改动会遗漏，当前磁盘可构建。现已纳入两份依赖，使用干净工作树快照验证分析、登记界面和构建，排除本地调试日志。
- [x] **G02 · CI 的条件用例。** [检查工作流](../.github/workflows/checks.yml#L76)此前首轮传原生库，第二轮准备 Agent 和数据目录后只指定文件面板。[投递测试](../apps/desktop/test/delivery_acceptance_test.dart#L155)需要三者齐备，[四个主题分支](../apps/desktop/test/nd_ui_v2_test.dart#L1128)依赖找不到原生库。将投递测试纳入第二轮，另设无库环境跑主题用例。检查 CI 每个目标用例都实际执行，保留条件跳过原因，避免通过总数掩盖缺口。
- [x] **G03 · 文档与实现。** 更新[架构起始码率](architecture.md#L166)，按[实现常量](../crates/nexdesk-media/src/quality.rs#L9)和[限幅](../crates/nexdesk-media/src/peer.rs#L2569)说明直连 12、中继 5 Mbps，区别于旧的 8 和 3.5 以及实际码率。[传输说明](../crates/nexdesk-transport/README.md)补[静帧流 4](../crates/nexdesk-transport/src/reliable.rs#L20)。统一[登记说明](deployment.md#L167)与[旧阶段文档](m4-m5.md#L48)。平台表分别标明 Wayland [输入](../crates/nexdesk-platform/src/linux.rs#L60)与[物理模式限制](../crates/nexdesk-platform/src/display_linux.rs#L25)、[Windows 服务程序](../apps/service/src/main.rs#L5)的诊断职责、[移动 WebView](../apps/desktop/lib/mobile/mobile_home.dart)的承载关系。按现有支持、特定条件、计划能力分栏，保留历史验收的版本语境。
- [x] **G04 · 目录容量与限流。** [在线和路由名额](../apps/signaling/src/main.rs#L57)与[在线查询预算](../apps/signaling/src/main.rs#L906)为显式设计。30 秒内单来源 24 次查询，三个共用同一出口的主控各查 12 次共 36 次，单来源预算不足。该算例不能推出实际吞吐不足。按[来源归组](../crates/nexdesk-core/src/lib.rs#L16)、代理配置、目标分布和实际用户规模压测。区分限流与离线，记录限流率、等待和路由成功率，持续超预算时减少请求或评估批量查询。若需多实例，先设计连接归属、路由、撤销传播与额度协调。**本轮已补修**　首页与完整设备列表按目录公平轮转，预算为 1 且首台持续 429 时也能轮到其他设备。验证跨入口共享预算、手动查询、退避恢复和过期规则。
- [x] **G05 · 新安装的默认授权。** [默认偏好](../crates/nexdesk-store/src/preferences.rs#L113)含 PasswordAccess 与 FullSystem，[实际授权](../apps/agent/src/desktop_host/authorization.rs#L100)还受请求、本机许可、文件范围和系统权限约束。首次启用展示控制、修改和可访问范围，评估临时协助与固定设备配置。验收覆盖新安装、旧库迁移、保存的信任、撤销及 Shell 默认关闭。保留既有用户明确选择，未发现由该默认值直接推导的越权事实。
- [x] **G06 · 跨语言契约。** [Rust 能力位](../crates/nexdesk-session/src/preferences.rs#L39)、[Dart 枚举](../apps/desktop/lib/lan/native_collaboration.dart#L11)、[权限组合](../apps/desktop/lib/connection/session_permissions.dart#L4)和[Web](../apps/web/src/protocol.ts#L54)分别维护各自支持的子集。将权限、注册回复、文件终态和输入字段导出成共享样例，校验合法、拒绝、未知值和旧字段缺省。增加当前与上一版 FFI 双向兼容测试，Web 业务入口统一校验响应。保留各端有意支持的功能子集。**本轮已补修**　对齐模式尺寸、像素面积及刷新率边界，检查预览有效期和屏幕归属，保留旧版候选回复缺省字段。用 WASM 往返验证候选、预览、确认及回滚，非法回复不得进入界面或记忆存储。
- [x] **G06 · 混版窗口交接**　保留 F14 代次保护，缺少能力时明确提示升级动态库或返回原窗口，避免无效重试。用旧版及当前结构的组件测试验证缺字段、零值、有效值和重连换代，确保旧代次不能接管。两版真实库的读写矩阵已通过，双进程的实际交接归入 F14 现场验收。
- [x] **G07 · 模块边界。** 根据[热点文件表](project-review-2026-12-19.md#L206)分批提取授权判定、采集生命周期、连接回退、文件历史、双栏传输计划、窗口交接和登记状态。核实 [store 对原生 session 的依赖](../crates/nexdesk-store/Cargo.toml#L16)，先提取稳定共享类型再评估拆包。每次只迁移一个职责，保持协议与公开接口稳定，并对比测试、编译依赖和错误路径。文件长度本身不构成功能故障。
- [x] **G08 · 诊断与可观测性。** [目录尚未就绪](../apps/signaling/src/main.rs#L824)时，建路由返回 503，[目录客户端](../crates/nexdesk-directory/src/lib.rs#L521)原先把它与 409、429 合并为 Busy。补充路由错误分类和提示，区分 F11 的就绪失败、限流与会话繁忙。在[反馈页](../apps/desktop/lib/settings/feedback_page.dart#L133)增加切源等待和首帧时间、失败阶段、登记反馈类别、在线结果年龄、查询排队、可靠流未确认时间、历史写入失败数。为阻塞任务记录起止、取消、超时和资源释放结果。以模拟异常导出诊断，确保可以区分问题，且不含登记值、个人文件内容和完整路径。**本轮已补修**　区分建路由和转发阶段的 503，主机过载在路由已建立后按 429 忙处理。无可靠来源时按阶段提示暂不可用，仅在证据明确时标记目录未就绪。回归 409、429、503、就绪探针、旧服务和桌面反馈。
- [x] **G08 · ICE 失败阶段**　将四种已知原生失败事件映射到稳定的阶段分类，覆盖候选地址收集、建连、收发关闭。验证已知事件、未知文本和私有字段，确保仅导出允许值，不直传原始原因。
- [x] **G09 · 可重复构建。** 首轮旧缓存曾报告 core 导出缺失，[磁盘源码](../crates/nexdesk-core/src/lib.rs#L5)已有定义，使用独立输出目录后通过。撤回任何“当前源码无法编译”的推断。给 Agent、动态库和 Web 核心记录提交、未提交改动标记、目标、特性、工具链及摘要，同批构建并在干净环境冒烟验证。仅凭二进制摘要变化无法证明功能退化。
- [ ] **G10 · 真机验收。** 结合[设备测试清单](stage2-device-checklist.md)，记录系统、驱动、引擎、构建、复现次数和失败次数。覆盖高低刷切屏、虚拟屏创建与退出、断网与重连、Web 按键、移动端触控和后台恢复、并发文件与视频。核对[隐私会话](../apps/agent/src/privacy.rs#L55)退出后的屏幕与音量恢复。[唤醒](../crates/nexdesk-platform/src/network.rs#L73)分别观察广播已发、设备苏醒和登录后可控。本轮已完成视频与小文件往返共存验证，详见[真机记录](device-validation-2026-12-19.md)。本组其余场景继续分项验收。

## 6. 修复前的验证记录与关闭条件

| 验证 | 结果 | 能解释的范围 |
| --- | --- | --- |
| Flutter 模拟设备与窗口 | 最终 18 条观察断言通过 | 8 组端口、2 组批量、1 组缓存、2 组撤销、3 组虚拟屏、1 组外部墙、1 组奇数尺寸。全部在 Windows 下运行，macOS 配置由夹具模拟 |
| Rust 隔离副本 | 4 条定向测试通过 | 合成采集切换与帧率、SQLite 登记及缓存、批量流计时、SQLite 历史写入。采集分别以暂停和非暂停起步复核。未改动主工作区源码中的业务判断 |
| Node 与本地 WASM | 3 组初始积压对照 | 使用实际发送和编码函数，通道在内存中累计包长度，无浏览器和远端系统输入 |
| 静态复核 | 对照调用方、被调方、已有保护与基准提交 | 注册协议对照 `git diff 8fd5bd9 -- crates/nexdesk-directory/src/lib.rs apps/signaling/src apps/agent/src/directory_host.rs`。未跟踪 Dart 依赖另按磁盘核对 |
| 未覆盖 | 需在相应实施批次补验 | 真实跨设备投递、多系统驱动、独立进程间交接、公网目录、代理与混版部署、长时间弱网和实际容量压测 |

**测试口径。** 观察断言按当前实际行为编写，通过表明上面的现象可以再次观察到。实施修复时将断言改为每项列出的期望结果，并先在旧实现上确认回归用例能揭示问题。初次复核只运行定向测试，上一轮的全量测试记录见[原报告第 8 节](project-review-2026-12-19.md#L227)。临时探针未纳入正式测试集，初次复核仅新增这份清单。五个阶段的代码和测试改动见前文实施记录。

**关闭条件。** 每项修复应保留触发输入、正确对照、旧版结果、修复后结果和测试位置。涉及驱动或网络的条目另附对应平台与引擎的实测记录。涉及兼容性的条目还应记录升级和回滚行为，尤其是已有配置、凭据命名空间、数据库、稳定 ABI 和移动端通道。对于决策或容量项，记录支持边界和接受该边界的理由即可。
