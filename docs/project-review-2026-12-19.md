# 邻窗 Twinsill 工程深度审阅

2026-12-19 · Windows x64 · 源码 1.0.3+20 · 分支 `codex/stage1-baseline-20261218` · 基准提交 `8fd5bd9`

本次审阅以开始时的磁盘内容为准。相对 HEAD 有 30 个已跟踪文件发生变化，另有 5 个未跟踪文件。范围包含新增的目录注册界面、虚拟屏处理和真机检查清单。下文的行号对应这份工作区快照。检查没有改动产品源码、现有测试或用户设置。

## 1. 总体判断

这是一个有多端主控、同一套被控执行逻辑、可选自托管目录的远程桌面系统。最有价值的设计是把远端操作的最终裁决放在 Agent，把高频媒体留在原生层，并允许文件会话独立于屏幕运行。桌面、浏览器与终端能共享部分连接规则，运行时又能各自选择呈现方式。现有技术选型值得延续。

近期质量风险集中在**两个子系统对同一个状态作出不同解释**。文件中心用显示文本去重，连接层用地址和端口标识目标。Web 发送层用同一个缓冲阈值处理按下与松开，而输入层依赖两个动作配对。切屏时采集线程会主动退出，链路检测却将短暂缺失当作故障。修复这些边界，比继续拆分进程或更换 UI 框架更能改善体验。

| 优先级 | 建议先处理 | 证据 |
| --- | --- | --- |
| P1 | 同一 IP 不同端口被合并，Web 按键松开可能丢失 | Flutter 组件与 Node 模拟分别复现 |
| P1 | Native UDP 切源被误判为断线，环境注册密钥没有绑定目录来源 | 已核对实现，前者仍需驱动时序验证，后者依赖部署配置 |
| P2 | 批量投送先联系接收端再检查容量，离线缓存没有过期机制 | 两项均由临时 Flutter 用例复现 |
| P2 | 注册异常与混版处理、就绪检查、在线查询排队、切屏后的画质与恢复 | 已定位代码路径，部分需要特定环境验证 |

这里的 P1 表示建议在扩大测试或发布前优先解决，P2 表示建议纳入近期迭代。优先级是基于影响和触发条件的工程判断，未对发生频率做线上估算。实测、源码推导和产品策略分开记录。

## 2. 规模、版本和代码地图

以 Git 跟踪文件与非忽略的新文件为基础，统计 `apps/`、`crates/`、`native/`、`extensions/`、`tools/` 中的 Rust、Dart、C 系语言、Swift、Kotlin、Web 代码与构建脚本。排除路径中含 `/vendor/` 的文件、构建目录和文档。物理行包含空行、注释、测试与平台模板。共 **489 个文件、195,312 行**，其中 Dart 86,540 行，Rust 82,586 行。此口径用于定位维护成本，不能直接作为业务代码量或测试覆盖率。

| 区域 | 规模 | 主要职责与阅读入口 |
| --- | ---: | --- |
| Flutter 主体 | `lib` 160 文件，51,717 行 | [main.dart](../apps/desktop/lib/main.dart#L27) 按平台与启动参数分流，[app_shell.dart](../apps/desktop/lib/ui/app_shell.dart) 管主窗口和跨窗口路由 |
| Flutter 测试 | `test` 45 文件，33,708 行 | 组件、窗口交接、连接恢复、文件中心、真实 FFI 接入。另有 8 个测试辅助文件 |
| Agent | `src` 15,807 行 | [server.rs](../apps/agent/src/server.rs#L365) 提供 LAN 入口，[desktop_host.rs](../apps/agent/src/desktop_host.rs#L72) 仲裁授权与名额，[desktop_session.rs](../apps/agent/src/desktop_session.rs#L1091) 运行单次会话 |
| 媒体与传输 | media 15,116 行，transport 6,285 行 | [peer.rs](../crates/nexdesk-media/src/peer.rs)、[capture.rs](../crates/nexdesk-media/src/capture.rs)、[endpoint.rs](../crates/nexdesk-transport/src/endpoint.rs) 分管媒体对象、采集和原生传输 |
| 会话与接口 | session 7,792 行，ffi 12,980 行 | [会话模块](../crates/nexdesk-session/src/lib.rs)、[FFI 桌面连接](../crates/nexdesk-ffi/src/desktop.rs#L460)、[传输任务](../crates/nexdesk-ffi/src/file_transfer.rs) |
| 领域、持久化、平台 | core 388 行，store 6,202 行，files 4,151 行，platform 6,682 行 | 目标地址与设备 ID、偏好、存储迁移、文件根和系统能力。Windows、macOS 的原生桥接另在 `native/` |
| 目录与服务 | signaling 2,200 行，directory 867 行，service 171 行 | [目录服务](../apps/signaling/src/main.rs#L360)、[目录客户端](../crates/nexdesk-directory/src/lib.rs)、[本机服务查询](../apps/service/src/windows.rs) |
| 其他主控 | Web 6,521 行，CLI 1,910 行，Pi 586 行 | [Web 连接](../apps/web/src/protocol.ts#L671)、[终端入口](../apps/cli/src/main.rs#L125)、[Pi 扩展](../extensions/pi/index.ts) |

对外品牌是 Twinsill，源码路径、协议、ABI、凭据标识仍使用 NexDesk。升级时需保留这些稳定标识，尤其是数据库目录、系统凭据账户、原生符号与移动端通道名。若将来需要更名，应先设计兼容读取与迁移。

## 3. 实际运行架构

```mermaid
flowchart TD
  D["Flutter 桌面主窗口、远控标签、屏幕墙、文件中心"] -->|"C ABI、端口事件、纹理"| F["nexdesk-ffi"]
  D -->|"子进程命令与事件"| H["本机 twinsill-agent"]
  PI["Pi 扩展"] -->|"子进程标准流"| C["Rust CLI"]
  F --> S["nexdesk-session 与 nexdesk-media"]
  C --> S
  M["Android WebView / iOS WKWebView"] --> B["React + TypeScript + WASM"]
  S -. "设备 ID 寻址" .-> R["Axum 目录服务 + SQLite"]
  B -. "同源 HTTPS" .-> R
  A["远端用户会话中的 Agent"] -. "WSS 注册与协商" .-> R
  S -->|"LAN 或 ID 协商后的 Native UDP / WebRTC"| A
  B -->|"浏览器 WebRTC"| A
  S -. "需要中继时" .-> T["coturn"]
  B -. "需要中继时" .-> T
  T -.-> A
  A --> P["平台采集、输入、剪贴板、文件、终端、显示器"]
  H --> P2["本机被控能力"]
```

图中主控和被控是一次连接里的角色。两台桌面都可以同时安装相同程序。主窗口以 FFI 使用本机主控核心，同时通过 `host --managed` 启动独立的本机接收进程。远端 Agent 执行远控命令。诊断时要分清是主控窗口、主控库、本机接收进程、远端接收进程还是目录服务发生异常。

### 3.1 依赖方向与技术选择

从 [Cargo.toml](../Cargo.toml) 和 `cargo metadata --no-deps` 确认共有 14 个工作区成员。Rust 2024、最低版本 1.96，Tokio 负责异步工作，Axum 提供 HTTP 与 WebSocket 入口。默认原生构建包含 WebRTC，工作区通过 patch 使用本地的 libwebrtc 和 TURN 代码。升级时需要同时回归本地差异、原生库和平台编译参数。

- **主控侧**。`nexdesk-ffi` 和 CLI 都依赖 session、media、platform。CLI 直接使用 Rust 接口，不需要 Flutter。FFI 额外承担本地设置、历史、凭据和任务编排。[ABI 入口](../crates/nexdesk-ffi/src/lib.rs#L19) 的版本为 1，部分后续能力由 Dart 通过符号探测识别。
- **协议与媒体**。`nexdesk-core` 依赖很少，负责设备 ID、LAN 地址、MAC、基础上限等。`nexdesk-session` 的 native 特性引入媒体、平台、ICE 和传输，browser 特性让 WASM 使用较小的协议子集。控制消息采用 Prost，协作与文件采用带编号的数据封装。部分业务字段由各端手工维护。
- **存储耦合**。[store 的依赖](../crates/nexdesk-store/Cargo.toml#L10) 包含带 native 特性的 session，而 [preferences.rs](../crates/nexdesk-store/src/preferences.rs#L5) 从协作层取得能力和编码类型。导致单独维护偏好模型也要带入部分原生依赖。建议先抽出双方共同使用且稳定的配置值类型，再评估是否值得新增 crate。
- **Web 与移动**。浏览器用 React 19、严格模式 TypeScript 和浏览器 WebRTC。WASM 提供配对、编码与摘要接口。移动端由 [MobileHome](../apps/desktop/lib/mobile/mobile_home.dart) 管理 HTTPS 来源与宿主生命周期，由 [Android WebView](../apps/desktop/android/app/src/main/kotlin/dev/nexdesk/nexdesk_desktop/MainActivity.kt#L239) 和 [iOS WKWebView](../apps/desktop/ios/Runner/AppDelegate.swift) 承载网页。因此 Web 变更也应进入移动回归，特别是触控、文件保存、后台恢复与网页资源版本。
- **服务边界**。[twinsill-service](../apps/service/src/main.rs#L5) 只提供版本与状态查询。托盘常驻、登录后自启、受管接收和 Windows 服务运行状态是四个不同概念。现有实现不能据此承诺登录前远控、控制 UAC 安全桌面或接管锁屏。

### 3.2 业务链路与关键约束

**发起连接**。桌面先将 LAN 目标规范为 IP 与端口，将设备目标规范为服务来源与九位字符串 ID，保留前导零。Dart 通过 [NativeDesktop](../apps/desktop/lib/lan/native_desktop.dart) 创建 viewer。Rust 的 [prepare_connection](../crates/nexdesk-ffi/src/desktop.rs#L882) 读取持久配置、处理记住的凭据与引擎，再由 [lan.rs](../crates/nexdesk-session/src/lan.rs) 进入协商。目标地址用于寻址，已验证身份用于判断能否复用信任与凭据。仅凭 IP、显示名或 ID 相同无法替代后者。

| 连接方式 | 协商与数据路径 | 限制 |
| --- | --- | --- |
| LAN | 默认端口 53980。Agent 的 [HTTP 路由](../apps/agent/src/server.rs#L370) 处理授权和协商，媒体走协商后的通道 | 不依赖公网目录。HTTP 入口连通只能说明能访问入口 |
| 设备 ID | 被控端向目录建立长连接，主控获取短期路由，目录转交握手。ICE 尝试建立路径，按配置使用 TURN | 需要一致的目录来源。在线、正在授权、通道可用、已出首帧是不同状态 |
| 原生自动模式 | [新工作区](../crates/nexdesk-store/src/workspace.rs#L138) 默认自动。Windows 和 macOS 优先 Native UDP，其他平台默认 WebRTC | [首次协商的部分失败](../crates/nexdesk-ffi/src/desktop.rs#L1296) 可退到 WebRTC。明确指定引擎、已建立连接的恢复与控制升级保持原选择 |
| Web 和移动 | 浏览器原生 WebRTC，媒体进音视频轨，控制、协作和文件使用不同 DataChannel | 被控需可接受 WebRTC。包含 WebRTC 的自动接收模式也支持，强制 Native UDP 或纯 Native 构建不适用 |
| CLI 和 Pi | CLI 走设备 ID。Pi 通过带版本的子进程消息调用 CLI，支持本地视口、渲染和控制 | [CLI](../apps/cli/src/main.rs#L88) 直接选平台默认值，未复用 Flutter 的自动回退。远程 PTY 有独立授权 |

**被控授权**。配对使用 opaque-ke。Agent 在 [authorize_inner](../apps/agent/src/desktop_host.rs#L744) 结合入口、权限、会话用途、信任、已有会话和策略裁定本次能力。授权后的会话仍受撤销和时效约束。[文件授权对象](../apps/agent/src/desktop_host/file_access.rs#L111) 追踪父会话、配置版本、移交和有效期。控制菜单、双栏文件管理、单批投递、临时快速收发、远程终端需要分别测试。仅在 UI 禁用按钮不足以判断主机行为。

**多窗口与并发**。一个原生 viewer 可以在屏幕墙与远控标签间复用。视图的显示、输入焦点、暂停采集、断开会话和销毁原生对象需要分别处理。单个 [Agent](../apps/agent/src/desktop_host.rs#L442) 的信号量为 1 个桌面和 4 个纯文件名额。主控的 [屏幕墙](../apps/desktop/lib/wall/wall_controller.dart#L31) 和 [文件会话管理器](../apps/desktop/lib/transfer/file_session_manager.dart#L55) 各有 16 个名额，[FFI 注册表](../crates/nexdesk-ffi/src/preview.rs#L31) 还有 32 个 viewer 的上限。各层限制的对象不同，不能把屏幕墙容量解释成同一台被控机的并发控制人数。

**实时媒体与输入**。采集线程交付画面，媒体层选择原生编码与 WebRTC 或 Native UDP 通道，主控解码后由桌面原生纹理、Web 视频元素或终端渲染器呈现。Native UDP 独立处理视频分片、纠错、拥塞与可靠流。显示区域变化会释放已按键并更新 generation，用于淘汰旧坐标系的输入。[控制常量](../crates/nexdesk-session/src/control.rs#L11) 区分 3 秒输入静默、14 秒恢复宽限和 20 秒恢复授权时间。断线排查需先区分信令、媒体、画面、输入各自的状态。

**传输任务**。文件中心先挑选接收方、申请文件会话，再建发送任务。FFI 建立传输计划、冲突策略和流水线，Agent 通过文件服务执行。普通块为 12 KiB，Native V3 使用 64 KiB，超过 16 MiB 时支持流式处理。[接收提交](../crates/nexdesk-files/src/transfer.rs#L414) 核实长度、已哈希范围、摘要，执行同步与发布。中断后的部分文件登记和最终历史使用不同存储，故“能恢复文件内容”“重启后恢复一整批任务”和“历史中存在成功记录”应分开验收。

**存储与恢复**。

| 存储位置 | 保存内容 | 维护含义 |
| --- | --- | --- |
| [desktop.sqlite3](../crates/nexdesk-store/src/lib.rs#L875) | 桌面配置、历史、信任等。WAL、2 秒忙等待、事务迁移，当前 schema 4 | 迁移区分新库与升级库。测试要覆盖已有配置和没有保存过配置的旧库 |
| [Vault](../crates/nexdesk-store/src/vault.rs#L42) | 对凭据分条加密。Windows、Linux 使用系统凭据服务保存主密钥，macOS 使用受权限约束的文件 | 迁移或备份时需要处理主密钥和命名空间，仅复制业务库不能保证凭据可读 |
| [.nexdesk-transfers.sqlite3](../crates/nexdesk-files/src/resume.rs#L20) | 部分文件、文件身份、目标、策略、偏移及时间 | 根据真实文件和检查点判断续传。清理时保护活动任务 |
| [传输历史](../crates/nexdesk-store/src/transfer_history.rs#L6) | 桌面库中最近 500 条终态记录 | 适合近期追溯，不承诺永久审计 |
| [目录注册库](../apps/signaling/src/store.rs#L106) | 已登记设备、撤销与新登记配额 | 在线连接和握手路由在进程内。重启后需设备重连，横向扩展还需解决连接归属 |

### 3.3 产品默认值须独立评审

[全新桌面配置](../crates/nexdesk-store/src/preferences.rs#L113) 使用 `PasswordAccess`、`FullSystem`，允许控制和文件修改。Shell 默认关闭，隐私操作默认关闭，允许创建虚拟屏与主控自动创建是两个开关。[Agent 的受管授权分支](../apps/agent/src/desktop_host.rs#L878) 可以在正确密码、本机许可、已绑定文件范围等条件满足后直接授予文件管理。这里的全系统范围仍受运行用户权限与文件实现约束。普通桌面请求本身不等于已经取得全部文件能力。

这是一项产品取舍。个人固定设备方便直连，临时协助时用户可能只打算给对方看屏幕。建议首次启用明确展示“凭密码可执行什么操作、可访问哪些文件”，提供临时协助和个人设备两套可选配置，旧版明确选择保留。修改默认策略前应分别测试全新安装、从旧库迁移、复用信任和撤销后的行为。

## 4. 已复现的行为

以下用例直接调用当前实现，设备、文件选择器或发送通道由测试替身提供。临时测试在忽略目录内单独运行，没有加入正式测试集。表中预期是本次建议的回归条件。已有测试通过与新增场景触发问题可以同时成立。

### 4.1 P1　不同端口被文件中心当作同一目标

- **复现**。沿用 [file_center_test.dart](../apps/desktop/test/file_center_test.dart#L866) 的发送夹具，把卡片改为 `192.168.1.7:60000`。勾选后再输入裸地址 `192.168.1.7`，其默认端口为 53980。结果显示已匹配，连接回调只执行 1 次，上传列表只有第一个 viewer。第二个目标未被联系。
- **原因**。[transfer_page.dart](../apps/desktop/lib/transfer/transfer_page.dart#L265) 先比较去空格的地址、显示代码和名称，裸地址相同即判重。[发送流程](../apps/desktop/lib/transfer/transfer_page.dart#L296) 因此跳过手输地址回调，未运行 [app_shell.dart](../apps/desktop/lib/ui/app_shell.dart#L1200) 中带端口、目录来源和名称歧义检查的解析逻辑。
- **修复与验收**。预览、计数和发送使用同一个解析结果，按 [SessionTarget](../apps/desktop/lib/devices/device_history.dart#L18) 去重。名称只能在唯一匹配时解析。补同 IP 不同端口、默认端口显式与隐式、IPv6 规范化、不同目录相同 ID、同名设备五组测试。跨目录情况取决于设备列表来源，实测覆盖的是 LAN 端口。

### 4.2 P1　Web 控制通道积压时可能丢掉按键松开

- **复现**。在 Node 24 中直接调用 [RemoteSession.send](../apps/web/src/protocol.ts#L946)，以打开且允许输入的模拟通道发送同一按键的按下和松开。发送缓冲从 0 变为 32,769 字节，再回到 0 发心跳。三个调用分别返回 `true / false / true`，发包序列只剩 `Key(down=true)` 与 `Heartbeat`。
- **原因**。缓冲超过 32 KiB 时只有 `Release` 和 `Close` 豁免。普通 Key 的松开同样被拒绝。[surface.tsx](../apps/web/src/surface.tsx#L343) 仅在发送成功时更新本地按键集合，没有针对失败的 keyup 补发或执行全释放。[快捷键组合](../apps/web/src/surface.tsx#L547) 也忽略逐次发送结果。被控端[收到心跳](../apps/agent/src/desktop_session.rs#L1697)会处理画面可见性，心跳本身不会清空按键。
- **影响边界**。已复现客户端缺少松开包。短时积压解除且心跳尚未超时，远端修饰键可能保持按下，直到主动释放、失焦或中断恢复。未在真实浏览器与被控 OS 上验证持续时间。
- **修复与验收**。优先发送已按下按键的松开事件。若无法发送，记录仍需释放按键，恢复后先执行 Release、清空本地集合，再允许新按键。补缓冲恰好跨阈值、组合键中途积压、窗口失焦和断线恢复的状态测试。

### 4.3 P2　超预算批次已发出接收请求，最终没有任务

- **复现**。在空队列中选 32 个模拟文件和 5 台可写模拟设备，连接回调全部同意。记录为 `dispatch calls=5, uploads=[], queued=0`。这也解释了为何单测只验证队列容量会遗漏用户体验问题。
- **原因**。[TransferPage](../apps/desktop/lib/transfer/transfer_page.dart#L290) 在逐台建立连接后才调用上传函数。[TransferCenter](../apps/desktop/lib/transfer/transfer_center.dart#L522) 按去重后的设备和文件构建任务，并在加入列表前将活动上传数与新任务数之和限制在 128。此例为 160，整批被拒绝。队列拒绝逻辑本身保持了原子性。
- **修复与验收**。将去重和预算计算提取为可复用的纯函数，在用户确认前展示估计任务数与剩余容量，超出时允许拆批。入队时保留最终检查。测试 32×4、32×5、已有活跃任务、部分重复和部分拒绝，确认无法入队的批次不会先请求多台设备批准。

### 4.4 P2　上次离线在查询失败后持续影响发送资格

- **复现**。沿用 [设备历史测试](../apps/desktop/test/device_history_refresh_test.dart) 的模拟目录，第一次返回 `online=false`，之后每推进 30 秒模拟时钟返回一次 `online=null`。120 次后仍是“上次查询离线”。此处模拟了一小时，没有实际等待或请求目录。
- **原因**。[FFI](../crates/nexdesk-ffi/src/desktop.rs#L2243) 会把网络、代理等失败转为 null。[DeviceHistory](../apps/desktop/lib/devices/device_history.dart#L121) 在已有成功值时保留它，状态中没有时间戳。[主窗口](../apps/desktop/lib/ui/app_shell.dart#L1796) 在没有活动连接和局域网发现等覆盖证据时将旧值当作布尔值，[文件中心](../apps/desktop/lib/transfer/transfer_page.dart#L43) 会据此禁选。反向也可能继续显示旧的在线状态。
- **修复与验收**。保存成功时间、最近尝试时间和失败原因。短暂失败时显示最近一次结果及时间，超过有效期转成未知并允许手动尝试。保留真正的只读限制。测试失败后恢复、切换目录、已有会话覆盖旧缓存和设备删除重加。

## 5. 高优先级源码发现

### 5.1 P1　Native UDP 切屏可能被判为媒体连接失败

这是最值得在 Win ↔ Mac 真机验收中优先验证的时序。现有代码可以构成如下交错，还没有据此测出真实断线率。

1. [显示器变更任务](../apps/agent/src/collaboration.rs#L567) 标记正在切换，并在阻塞线程池中执行相关操作。普通切屏、部分物理模式变更和虚拟屏切换都可能调用 `switch_source`。
2. [HostPeer::switch_source](../crates/nexdesk-media/src/peer.rs#L1372) 调用 [stop_worker](../crates/nexdesk-media/src/capture.rs#L358)，取走原线程句柄，释放采集锁后等待旧线程退出。新线程稍后才装入。
3. 这段时间 [CaptureTask::status](../crates/nexdesk-media/src/capture.rs#L538) 将 `worker.is_none()` 报为不可用，[Native 连接状态](../crates/nexdesk-media/src/peer.rs#L1416) 将它转换为 `Failed`。WebRTC 分支读取自身连接状态，表现可能不同。
4. [会话每 100 ms 检查一次](../apps/agent/src/desktop_session.rs#L1114)，在 [1156 行](../apps/agent/src/desktop_session.rs#L1156) 遇到失败就结束本次会话循环。检查“正在切屏”的 [update](../apps/agent/src/desktop_session.rs#L1439) 以及新增的虚拟屏恢复分支均在后面。该退出路径允许恢复，因此用户也可能看到重连或短时黑屏。
5. [采集等待上限](../crates/nexdesk-media/src/event_capture.rs#L165) 为 150 ms，[Windows](../crates/nexdesk-media/src/windows_capture.rs#L107) 和 [macOS](../crates/nexdesk-media/src/macos_capture.rs#L320) 都有使用这段等待的路径。这里是可能的时间窗口，不表示每次切屏都会等待 150 ms。

**建议**。将传输连接健康、采集状态、切换事务分别表达。切换中的暂时无采集线程应允许有界等待，真正的网络断开、撤销和用户退出仍立即处理。切换失败先尝试恢复原源，无法恢复后报告采集故障。可用可阻塞的测试采集器人为停在 join 与新线程启动之间，推进两个检查周期，验证未触发链路失败。另测切换中真实断网、撤销和原屏被拔出。

### 5.2 P1　受管模式继承的注册密钥与服务来源没有绑定

界面输入路径已有防护。[host_enrollment.dart](../apps/desktop/lib/lan/host_enrollment.dart) 比较当前进程、目录来源与代次，[ManagedReceivers::enroll](../apps/agent/src/receivers.rs#L71) 也再检查一次。这套设计值得保留。

另一条路径有不同语义。[主窗口](../apps/desktop/lib/lan/host_controller.dart#L414) 启动受管 Agent 时默认继承环境。[更换目录或部分设置](../apps/agent/src/receivers.rs#L326) 会重建目录接收任务。每次 [directory_host::run](../apps/agent/src/directory_host.rs#L75) 都从进程环境读取 `NEXDESK_ENROLLMENT_KEY`，首次构造[注册消息](../apps/agent/src/directory_host.rs#L194)时直接附带。若进程继承了用于目录 A 的值，用户改用目录 B 时该值也可能随新登记请求提交。仅通过弹窗输入、环境没有配置此值的普通用户不满足这个条件。

**建议**。受管桌面优先使用绑定来源和代次的交互流程，明确将环境变量方式限定在指定来源的部署配置中。兼容已有命令行部署时补充来源检查。可用两个本地假目录和无意义测试标记，断言接收任务重建、来源变更、代理重连、已登记设备重连时的消息字段。此次仅依据代码核对，没有读取真实密钥或访问外部服务。

## 6. 需要补齐的边界场景

### 6.1 注册、在线状态和目录运维

| 现象与触发条件 | 实现证据 | 建议与验收 |
| --- | --- | --- |
| 新设备首次登记在写出后、入库前中断，或暂时受限，重试可能变成“需要密钥”。非受管目录任务可退出，Agent 主进程仍等待 | [客户端](../apps/agent/src/directory_host.rs#L99) 在 [201 行](../apps/agent/src/directory_host.rs#L201) 提前取走一次性值。[注册库](../apps/signaling/src/store.rs#L127) 将满额或同来源每小时新增 10 台后的请求判为 Limited，[服务端](../apps/signaling/src/main.rs#L526) 返回空结果。[后台任务](../apps/agent/src/server.rs#L335) 与进程生命周期分离 | 区分限额、临时故障、密钥错误和撤销。确认成功前仅对原来源、同代次进行有限重试，拒绝或切换立即清理。测写出前失败、入库前后断线两种时序 |
| 新旧目录混用时对新设备登记失败的理解不同 | [ToHost](../crates/nexdesk-directory/src/lib.rs#L313) 本轮增加两类回复，版本仍为 1。对比 HEAD，老目录曾把无有效密钥归到 Denied 并回复 Revoked。老 Agent 也不能解码新增类型 | 加能力协商或明确版本匹配和升级顺序。覆盖新旧各两端组合、已登记与新登记、密钥缺失与无效。已登记身份匹配的正常重连不属于此问题 |
| ID 已在线后被撤销，设备详情仍可能提供过期邀请 | [Agent](../apps/agent/src/directory_host.rs#L116) 发出 revoked 与空设备号，[HostController](../apps/desktop/lib/lan/host_controller.dart#L1288) 保留旧值，[设备详情](../apps/desktop/lib/devices/devices_page.dart#L510) 依据是否有 ID 决定复制内容 | 分离历史 ID 与当前可分享地址。被撤销时停止 ID 邀请，LAN 可用则明确切换入口。测在线 → 撤销，同时 LAN 仍在线 |
| 目录不可用时保存设置、加载历史也可能排队 | 每个 Flutter 引擎按库路径复用一个 [LocalWorker](../apps/desktop/lib/lan/native_desktop.dart#L551)，串行同步执行请求。[FFI](../crates/nexdesk-ffi/src/desktop.rs#L2243) 阻塞等待 [5 秒超时的在线探测](../crates/nexdesk-directory/src/lib.rs#L430) | 网络操作与本地命令分队列，按目标合并、有限并发、超时可取消。首页最多 6 项同时提交，若依次超时，队后命令可能多等约 30 秒。此为推算，UI 绘制线程仍可工作 |
| 注册表长期刷新失败时仍报告健康 | [healthz](../apps/signaling/src/main.rs#L361) 固定返回成功。[后台刷新](../apps/signaling/src/main.rs#L414) 失败仅输出错误，[缓存](../apps/signaling/src/store.rs#L182) 超过 10 秒会过期，[心跳](../apps/signaling/src/main.rs#L642) 遇到过期将结束连接。[Compose](../deploy/compose.yaml#L26) 依赖该探针 | 保留存活探针，另加就绪状态、最近成功刷新时间和错误计数。注入刷新失败，验证就绪状态能从可用转为不可用并恢复 |

**容量边界**。[服务常量](../apps/signaling/src/main.rs#L56) 设定在线设备全局 1,024、单来源 16，路由全局 512、单来源 4、单设备 8。[在线查询](../apps/signaling/src/main.rs#L865) 在 30 秒内全局 512 次、单来源 24 次，还有针对单个目标的限制。设备页[每轮最多轮询 12 个](../apps/desktop/lib/devices/device_history.dart#L91)且[定时器周期为 30 秒](../apps/desktop/lib/ui/app_shell.dart#L1638)。假设同一出口 3 个独立主控各在同一窗口内查询 12 个目标，合计 36 次，会超过单来源预算。这是限额推算，不能当作系统吞吐压测。

可以先对轮询加抖动、可见性筛选和限流退避，统计申请、限流和握手成功率，再决定是否需要批量查询。若今后确需多实例，先解决 WebSocket 所属实例、路由续接、撤销广播和配额协调。单纯共享 SQLite 文件无法让实例间转交已建立的连接。

### 6.2 画面、窗口和传输

1. **独立远控窗切到高刷屏，可能沿用旧帧率上限**。[Agent](../apps/agent/src/collaboration.rs#L336) 在接到 Quality 请求时读取刷新率，[媒体层](../crates/nexdesk-media/src/peer.rs#L1245) 存入按当前屏裁剪后的质量。切源时复用 settings，后续按尺寸重算码率。[屏幕墙全屏模式](../apps/desktop/lib/wall/wall_session.dart#L243) 会在源变更后重发部分请求，[独立窗口](../apps/desktop/lib/lan/session_screen.dart#L493) 没有对应处理。建议保留用户请求与实际生效值，在切源完成后重新计算。验收时用明确的 120 FPS 请求，从 60 Hz 切到满足供电、带宽和硬件条件的 120 Hz 屏，分别检查请求、有效上限和实测帧率。
2. **自动虚拟屏失败后，物理屏预设可能被跳过**。[SessionDisplayModes](../apps/desktop/lib/session/session_display_modes.dart#L98) 在探测中或支持创建时暂不自动套用物理预设，[独立窗口](../apps/desktop/lib/lan/session_screen.dart#L523) 已记录检查过的显示器 ID。[自动申请失败](../apps/desktop/lib/session/session_controller.dart#L162) 不改变原屏 ID，可能没有再次评估的机会。建议区分探测、请求、已生效和失败，失败或缺驱动时对同一连接代次补做一次物理预设判断。
3. **从主窗口复用独立屏幕墙中的会话可能拿到旧状态**。[独立墙](../apps/desktop/lib/wall/wall_window_screen.dart#L221) 仅在 viewer 列表变化时报告初始 launch。[主窗口复用逻辑](../apps/desktop/lib/ui/app_shell.dart#L1111) 只主动轮询本地格子，随后用 [windowLaunch](../apps/desktop/lib/wall/wall_session.dart#L545) 构造新窗口。[attach](../apps/desktop/lib/session/session_controller.dart#L54) 依赖 connectedAt 判断是否已申请过虚拟屏。建议在交接时向持有实时状态的窗口请求快照，按 viewer 和连接代次去重。测试“独立墙连接 → 手动关虚拟屏 → 回主窗口打开同设备”，检查屏数、剪贴板和输入法设置。
4. **显示模式排序、截断与确认规则存在差异**。Windows、macOS、Linux 均按尺寸和刷新率升序去重，随后 [Agent](../apps/agent/src/resolution.rs#L32) 仅取前 128 个，[FFI](../crates/nexdesk-ffi/src/collaboration.rs#L924) 过滤不在列表中的记忆项。超过上限时高分辨率或高刷方案优先丢失。另外 [Agent 会把画面尺寸上取偶数](../apps/agent/src/desktop_session.rs#L1665)，[确认时接受一像素差](../apps/agent/src/collaboration.rs#L775)，[Dart](../apps/desktop/lib/session/session_display_modes.dart#L52) 却严格比较。建议用 129 个合成模式及奇数边长模式验证，优先保留当前和常用模式，统一传输尺寸与物理尺寸的判断。
5. **最终断开时可能多启动一次采集**。[会话退出](../apps/agent/src/desktop_session.rs#L1289) 先执行 restore，稍后 stop_capture。[Resolution::finish](../apps/agent/src/resolution.rs#L169) 释放虚拟屏租约，[析构回调](../apps/agent/src/desktop_session/virtual_display.rs#L196) 在 peer 仍可用时会[切回原屏并重建采集](../apps/agent/src/desktop_session/virtual_display.rs#L263)。手动关闭虚拟屏后仍需继续观看，最终断开则只需恢复系统状态。建议区分两种退出原因，断开时验证不再创建新采集线程，仍能回滚物理模式、清理虚拟输出。
6. **持续拥塞下，非控制流可能牵连整条 Native UDP 会话**。[可靠流](../crates/nexdesk-transport/src/reliable.rs#L129) 的控制超时为 12 秒，其他流为 30 秒。[主循环](../crates/nexdesk-transport/src/endpoint.rs#L795) 检查任意流的确认超时，而 [文件、终端与静帧的重发](../crates/nexdesk-transport/src/endpoint.rs#L987) 也受批量流调度限制。若已有分片发出未获确认，随后长时间不允许重传，控制心跳正常仍可能退出。需要在模拟器里同时制造单分片丢失和持续限流，再决定是保留最小重传预算，还是在协议允许时隔离失败流。
7. **CLI 的跨平台体验与桌面有差异**。Windows 或 macOS 上的 CLI 用平台默认 Native UDP 连接 Linux 或强制 WebRTC 的主机时，[主机可拒绝引擎不匹配](../apps/agent/src/desktop_session.rs#L219)。[通用目录连接函数](../crates/nexdesk-session/src/lan.rs#L921) 传入禁用回退的回调，CLI 选项中也没有传输引擎参数。Pi 复用同一路径。建议增加显式引擎选项，将可回退的条件提到共享会话层，保持用户强制指定时的行为。

### 6.3 文件历史与异常可诊断性

[文件任务结束](../crates/nexdesk-ffi/src/file_transfer.rs#L1303) 后异步尝试写历史。[persist_history 和 append_history](../crates/nexdesk-ffi/src/file_transfer.rs#L1321) 在缺少运行时、Store 打开失败或单条插入失败时可能没有可见提示。传输文件已成功提交时，应保留成功结果，同时把历史写入失败独立记录为可诊断事件。建议补数据库忙、只读、批量结束和刚清空历史时仍有后台写入的用例。不要将历史记录反推为文件完整性证明。

## 7. 代码风格与长期维护

### 7.1 规范执行情况

[工程规范](engineering-standards.md)、[EditorConfig](../.editorconfig) 和 [CI](../.github/workflows/checks.yml) 对格式、模块边界、错误处理和验证都有明确要求。实际代码的格式一致性较好，维护成本主要来自业务状态分散和跨语言契约重复。

| 维度 | 值得保留的做法 | 建议收紧的环节 |
| --- | --- | --- |
| Rust | 领域、会话、文件、存储、目录、传输和 CLI 禁止 unsafe。用类型、Result、Drop、watch、信号量表达错误、所有权和取消 | 把跨网络、采集和平台操作的状态分别建模。为每个会话级阻塞操作记录开始、取消、超时及资源归属 |
| FFI 和平台 | [JSON 快照](../crates/nexdesk-ffi/src/json_snapshot.rs) 限制大小，探测长度与读取内容指向同一份对象，有独立释放函数。Dart 通过原生端口接收事件 | 动态符号探测、JSON 操作名、整数状态码适合兼容旧版，但需要当前库与上一版客户端的双向契约测试 |
| Flutter | 使用标准 Flutter 组件、ChangeNotifier、具名控制器、统一主题及组件库。测试包含窗口尺寸、焦点、快捷键和资源释放 | 同一 viewer 的状态避免分别由主窗口、墙和独立标签推断。将在线状态从本地化字符串改为枚举与时间戳，显示文案留到视图层 |
| Web | [TypeScript 配置](../apps/web/tsconfig.json) 启用 strict 与 noUncheckedIndexedAccess，已有请求上限、超时和关闭清理 | 对 JSON 到业务对象的边界集中校验。输入发送结果需要被调用方消费，把拥塞、关闭和永久拒绝分开 |
| CI | 锁文件、格式与静态分析、多系统构建、Web 和打包工具测试齐全 | [主检查工作流](../.github/workflows/checks.yml#L76) 第二轮只点名文件面板，投递测试另需 Agent 和数据目录。建议加入同批投递测试，再单跑无原生库的四个窗口主题用例 |

**协议字段重复**。以文件投递为例，[Rust 能力位](../crates/nexdesk-session/src/collaboration.rs#L54)、[Dart 枚举](../apps/desktop/lib/lan/native_collaboration.dart#L11)、[Dart 默认组合](../apps/desktop/lib/connection/session_permissions.dart#L4) 和 [Web 能力位](../apps/web/src/protocol.ts#L51) 都要理解 128 的含义。当前主要字段值能对齐，各端有意只支持自己的子集。新增能力时建议由 Rust 导出稳定的协议样例，包含合法组合、禁止组合、缺少旧字段和未知值，让 Dart 与 TS 使用同一批输入断言。先从权限、注册响应和文件终态开始，避免一次性重写协议。

### 7.2 按职责拆分热点

统计范围内有 53 个文件超过 1,000 行，10 个超过 2,000 行。Rust 的内联测试占了相当部分。例如 desktop_host.rs 共 3,913 行，测试模块从第 2,056 行开始。建议以变更原因和状态所有者决定拆分方向。

| 热点文件 | 当前职责 | 首次拆分建议 |
| --- | --- | --- |
| [desktop_host.rs](../apps/agent/src/desktop_host.rs) · 3,913 行 | 授权策略、来访审批、恢复记录、活动会话、本机命令 | 依照已有 file_access 子模块，提取纯授权决策函数。将输入、授权上限和拒绝原因组成测试表，锁和网络交给外层 |
| [peer.rs](../crates/nexdesk-media/src/peer.rs) · 3,424 行 | 双引擎适配、采集切换、质量、编解码和连接状态 | 优先拆出采集生命周期，增加可替换的采集器和受控时钟，保留统一的连接接口 |
| [FFI desktop.rs](../crates/nexdesk-ffi/src/desktop.rs) · 3,163 行 | ABI 导出、连接准备、回退、恢复、本地操作 | 将本地操作与连接生命周期分离。把回退判定变成可供 CLI 复用的规则 |
| [FFI file_transfer.rs](../crates/nexdesk-ffi/src/file_transfer.rs) · 3,109 行 | 任务队列、计划、网络传输、恢复、历史写入和通知 | 先分离历史写入与不可变传输计划，保留单一任务终态入口。通过现有 [可靠性用例](../crates/nexdesk-ffi/src/file_transfer/reliability_tests.rs) 保护行为 |
| [dual_pane_file_browser.dart](../apps/desktop/lib/transfer/dual_pane_file_browser.dart) · 2,219 行 | 双栏导航、选择、剪贴板、拖放和操作反馈 | 把“所选源、目标、冲突策略”转成不可变操作计划，列表与拖放只提交意图 |
| [app_shell.dart](../apps/desktop/lib/ui/app_shell.dart) · 2,199 行 | 连接复用、子窗口、设备发现、文件、页面和主题 | 先提取目标解析与窗口交接，统一设备页和文件中心的目标判断。Dart 的 part 文件仍共享同一 library 的私有状态 |
| [host_controller.dart](../apps/desktop/lib/lan/host_controller.dart) · 1,758 行 | 子进程、配置同步、事件、目录授权、权限恢复 | 将目录注册独立为带代次的状态机，明确配置已保存、接收端已接收命令、目录已确认三个时点 |

### 7.3 文档、构建与交付

- **当前工作区的交付完整性**。[host_controller.dart](../apps/desktop/lib/lan/host_controller.dart#L21) 和 [app_shell.dart](../apps/desktop/lib/ui/app_shell.dart#L17) 已引用未跟踪的 `host_enrollment.dart`、`enrollment_dialog.dart`。当前磁盘能构建。若只导出已跟踪差异会漏掉这两个编译依赖，提交或制作补丁时需一起纳入。现有 `debug.log` 未纳入审阅交付物。
- **文档存在历史口径**。[技术架构](architecture.md#L166) 写 WebRTC 起始码率为直连 8、转发 3.5 Mbps，[实现](../crates/nexdesk-media/src/quality.rs#L9) 为 12 和 5 Mbps，并受 [cap](../crates/nexdesk-media/src/peer.rs#L2555) 限制。起始值与实测码率还有区别。[传输协议表](../crates/nexdesk-transport/README.md) 只列 0–3，[实际](../crates/nexdesk-transport/src/reliable.rs#L20) 还有 4 号静帧流。建议以版本化的当前能力表作为统一入口，旧验收记录保留当时版本。
- **平台目标与现状需要分栏**。[架构中的 Wayland 条目](architecture.md#L188) 包含 Portal 和输入适配方向，当前 [键鼠](../crates/nexdesk-platform/src/linux.rs#L60) 与 [物理显示模式](../crates/nexdesk-platform/src/display_linux.rs#L25) 遇到 Wayland 环境会返回不可用。能否抓屏需另测。移动端也应标明 WebView 承载关系。
- **构建产物新鲜度**。首次使用仓库已有的 release 缓存，编译器报告 core 缺少 MacAddress 和 local_ipv4。磁盘上的 [core](../crates/nexdesk-core/src/lib.rs#L5) 已导出两者，旧的依赖清单却未包含 mac_address.rs。改用独立输出目录后编译和全部启用的 Rust 测试通过。该现象不作为源码编译缺陷。建议预览包记录源码提交、未提交差异标记、目标平台、特性、工具链和产物摘要，并从同一次构建取 Agent 与动态库。

## 8. 验证记录

测试使用 Windows x64，Rust/Cargo 1.96.0、Dart 3.13.0、Flutter SDK 3.47.0、Node 24.16.0。优先使用已安装的依赖、仓库内的 WebRTC SDK 和独立构建目录。Rust 及 Flutter 的本机集成测试使用隔离的数据目录，未向实际部署的目录服务发起注册，也没有操作正在运行的用户会话。

| 检查 | 本次结果 | 范围说明 |
| --- | --- | --- |
| Git、Rust 格式与静态分析 | 通过 | `git diff --check`、`cargo fmt --all -- --check`、Windows release Clippy 全目标，警告视为错误，浏览器核心单独构建 |
| Rust 工作区测试 | **594 通过，13 忽略，0 失败** | Windows release，按 CI 排除 browser-core，包含文档测试。忽略项涉及特定媒体编解码、ICE、交互式桌面、PTY 等 |
| Windows 原生构建 | 通过 | 同一份当前源码构建 Agent、FFI、服务诊断程序 |
| Dart 格式与 Flutter 分析 | 通过 | 212 个 Dart 文件，0 个需格式化，静态分析未报告问题 |
| Flutter 正式测试集 | **753 通过，4 条件跳过** | 传入新建 DLL、回环测试 Agent 与独立数据目录，含文件投递、两种拖放配置和偏好写入 |
| Flutter 补测 | **4 通过** | 不传入原生库，单独运行上述四个互斥的窗口主题测试 |
| Web 与 WASM | **11 项通过**，另有触控 4 项通过 | ESLint、Prettier、TypeScript、Vite 通过。独立编译 wasm32 并运行 wasm-bindgen 0.2.130。与缓存相比 JS 及声明一致、WASM 二进制不同，改指向新核心再跑原协议子集 5 项全部通过，不重复计数 |
| Pi 与发布工具 | **6 项和 13 项通过** | Pi 类型检查、指纹与重绘相关测试、Python 发布工具单元测试 |
| 针对性模拟 | 4 个场景观察到第 4 节所述行为 | 三条临时 Flutter 用例未满足建议的回归预期。Node 探测在模拟通道和实际新编译 WASM 下观察到丢包。均与正式套件分开统计 |

**没有覆盖的范围**。没有运行 Windows 与 macOS 双向真机控制、真实 VDD 驱动装卸、Wayland 会话、Android/iOS 真机、跨公网 TURN、系统睡眠与唤醒、断电恢复或大规模压力测试。没有为此次审阅制作安装包、部署容器或更改系统配置。测试通过可以证明上述环境中的指定用例可运行，不能证明所有平台组合满足发布条件。

## 9. 建议的实施顺序

| 顺序 | 任务 | 完成条件 |
| --- | --- | --- |
| 第一批 | 将第 4 节的三个 Flutter 场景和一个 Web 场景转为仓库回归测试，先修文件去重、Web 松开事件和批次检查 | 不丢第二个端口、不遗留按键、超额批次在联系接收方前给出反馈、过期离线可重新尝试 |
| 同期独立处理 | 限制目录注册信息的来源，区分登记失败与限额。将新增 Dart 文件纳入同一份交付 | 两个本地测试目录之间无跨来源值复用，首包异常可恢复，新旧版本拒绝原因有明确结果 |
| 第二批 | 拆分采集与链路状态，统一虚拟屏、模式回滚和画质重新计算 | 阻塞旧采集器超过两个 tick 仍可成功切屏。真实断网可结束。退出后无遗留虚拟屏或再启动的采集 |
| 第三批 | 按 viewer 统一跨窗口状态。将网络探测与本地操作分离，增加目录就绪检查 | 墙和标签之间多次切换只执行一次自动创建。目录不可达时仍能及时保存本地配置。缓存过期可观测 |
| 持续改进 | 收拢跨语言契约样例，补混版测试、文档校对与容量测试 | 协议、默认权限、画质和平台能力变更能在同一次评审中检查到其他端受影响的行为 |

### 真机验收建议

沿用 [阶段 2 测试清单](stage2-device-checklist.md)，将下面四组结果与正式版本号、所用引擎及预览包构建号一起记录。

- **切屏和恢复**。在 V04、V05、V07、V08 中加入静止画面后切源、连续换屏、虚拟屏创建失败、主窗口重新打开外置墙中的同一会话。记录切源开始与结束、采集线程退出、首帧时间、连接结束原因、重连次数和系统实际屏幕数。
- **输入和弱网**。按下修饰键，在发送时产生短暂积压，松开后恢复网络。用被控端按键状态确认释放。文件流压测与视频同时运行时记录控制延时、可靠流最久未确认时间和限流时长。
- **隐私与唤醒**。[隐私会话](../apps/agent/src/privacy.rs#L55) 结合控制权、主机策略、采集后端与本地紧急退出决定可用性。检查断开和撤销后屏幕与原音量恢复。[跳板唤醒](../apps/agent/src/collaboration.rs#L75) 需要受控会话并限制每分钟次数，[实际发送](../crates/nexdesk-platform/src/network.rs#L73) 使用本地子网广播。发包、目标苏醒、登录后可控制需要分别判定。
- **诊断和反馈**。[反馈页](../apps/desktop/lib/settings/feedback_page.dart#L122) 汇总本地接收状态、历史与媒体诊断，可复制或导出。建议增加切屏耗时、注册失败类别、缓存年龄、队列等待时间与文件历史保存失败计数。沿用字段白名单，避免把凭据、用户文件内容与完整路径放入诊断。

**总体建议**。保留现有 Rust、Flutter 与 Web 分工，先解决可复现的用户问题以及影响连接稳定性的状态冲突。后续重构围绕目标身份、权限、采集生命周期和窗口交接逐项展开，每项以可执行的行为测试作为验收依据。
