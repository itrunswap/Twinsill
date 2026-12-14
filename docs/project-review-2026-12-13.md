# 邻窗 Twinsill（NexDesk）项目深度分析与问题清单

**代码与实验基线**　2026 年 12 月 12 日 · Windows x64 · Twinsill 1.0.0

**文档整理**　2026 年 12 月 13 日 · 问题及建议均以原审查结果为准

分支 `main`，基线 `a9c52cd`，提交标题 `Release Twinsill 1.0.0`。审查覆盖源代码、构建配置、CI、部署入口与文档，结合静态追踪、项目测试、故障注入和事件模拟。文中“当前”均指审查时的版本和工作区。第 12 节收录了复现代码与观察结果，单独保留本文件即可查阅。

<a name="contents"></a>

**阅读导航**　首次了解项目可从第 02 至 04 节开始。排查具体问题可在第 01 节点击编号。源码链接相对本文件定位，多个行号的链接跳到第一处，文字保留全部位置。行号以审查基线为准。

| 项目与问题 | 运行、验证与改进 |
| --- | --- |
| [01　结论与优先级](#section-01) | [07　测试盲区与当前工作区的发布风险](#section-07) |
| [02　工程地图与依赖](#section-02) | [08　跨端兼容、并发与运行成本](#section-08) |
| [03　业务模型与各端能力](#section-03) | [09　工程规范、可维护性和文档](#section-09) |
| [04　从连接到断开，代码怎样协同](#section-04) | [10　本次验证记录与适用范围](#section-10) |
| [05　文件传输的关键问题](#section-05) | [11　建议的实施次序与验收标准](#section-11) |
| [06　持久化、身份与历史语义](#section-06) | [12　单文件复现材料](#section-12) |

<a name="section-01"></a>

## 01　结论与优先级

**这套远程桌面已经具备完整的产品主干。最值得先解决的是用户看到的操作结果是否与真实状态一致。** 核心已经为认证、授权、网络、音视频、文件接收、平台 API 划出边界。可靠性薄弱处集中在边界两侧分别维护状态的地方。Dart 认为等待已结束，Rust 仍可完成操作。文件引擎认为所有条目已处理，界面就宣称所有文件已校验。近期记录显示记住了密码，实际对应密文可能已经不存在。

修改顺序建议先保护数据操作与用户判断，再处理兼容性和性能。保留双引擎、主控与被控分离、文件独立连接这些设计。没有足够证据支持重写核心、拆分更多服务或更换 UI 框架。

| 编号 | 优先级 | 结果或影响 | 证据 |
| --- | --- | --- | --- |
| [R1](#issue-r1) | 发布前阻断 | 当前工作区缺失 17 个受版本管理的工具文件，多个工作流仍依赖它们 | 文件系统、Git 与工作流交叉核对，HEAD 有文件 |
| [F1](#issue-f1) | P1 | Flutter 等待超时，远端操作仍可能提交，直接重试有重复或误判风险 | Rust 虚拟时间与真实临时目录，结合 Dart 调用链 |
| [F2](#issue-f2) | P1 | Web 切换目录时拖放，写请求仍指向旧目录 | 源码函数与模拟事件、会话 |
| [S1](#issue-s1) | P1 | 记住或忘记密码出错后，密文和近期设备标记不一致 | SQLite 内存库两项故障注入 |
| [F3](#issue-f3) | P1 | 在有 4,097 个条目的目录里只选一个 2 字节文件，任务也失败 | FFI 调度与真实本地目录复现 |
| [F4](#issue-f4) | P2 | 已进入 Rust 队列的任务取消后，可能一直等前一项结束 | FFI 队列复现 |
| [F5](#issue-f5) | P2 | 同名冲突全跳过，仍显示成功和 SHA-256 已校验 | 实际文件内容与进度快照，结合界面映射 |
| [T1](#issue-t1) | P1 测试 | 两条真实拖放验收用例在默认检查中跳过，本机启用后重复超时 | Debug 与 Release 各做原版和对照实验 |
| [C1](#issue-c1) | P2 | CLI、Pi 与 Web 具有部分桌面接入能力，部分合法组合无法连接或提示含糊 | 参数、握手、引擎选择和错误映射静态追踪 |
| [C2](#issue-c2) | P2 | 主控两处各按 16 路限额判断，底层查看器池共用 16 个名额 | 不同层级限额静态核对 |
| [A1](#issue-a1) | 待测量 | 单线程会话内的同步存储可能延后帧、心跳或恢复 | 调用链和锁等待上限，未做延迟压测 |
| [A2](#issue-a2) | 容量规划 | 目录服务依赖实例内在线表，直接加副本无法保证跨实例寻址 | 状态所有权和请求路由分析 |

这里的 P1 指优先纳入当前修复批次，P2 指随后安排。优先级考虑误写、误判、重复执行、常见目录规模和回归检测能力，属于本次工程建议。R1 只针对按当前磁盘状态构建或提交删除的情况。未做公网、攻击性或独立密码学审计，不能据此推断存在凭据泄漏或给出整体安全认证。

**如何判断证据强度**　真实文件与内存数据库测试可以确认相关代码路径的行为。虚拟时间和 Web 事件模拟只确认所模拟的层次。其余静态结论需要结合真实设备、部署拓扑或负载验证。优先级与整改批次是工程建议，未在本次整理中修改产品实现。

### 各维度判断

| 维度 | 判断 | 主要依据 |
| --- | --- | --- |
| 技术选型与架构 | 适合当前产品，保留主干 | Rust 复用会话与协议，Flutter 承载桌面交互，浏览器使用 WebRTC，原生端可控制传输调度 |
| 媒体与传输 | 已有低延迟设计和仿真覆盖 | 反馈、重传、带宽调整和优先级有针对性测试，硬件路径与公网表现仍需实测 |
| 业务完整性 | 主流程已形成，多端能力存在差异 | 远控、文件、设备、终端均有入口，凭据类型和引擎选择仍不统一 |
| 代码风格与可维护性 | 格式与类型约束较好，部分模块职责过多 | 静态检查通过。FFI、桌面主壳及双栏文件浏览器都维护跨层状态 |
| 文件操作与数据一致性 | 优先修复 | 目标选择、超时、取消、跳过与两表提交都已有具体复现证据 |
| 测试与发布 | 常规检查有基础，真实集成和干净构建需要补齐 | 默认配置跳过两项拖放验收，当前工作区缺少工作流引用的工具 |

### 其他需要跟踪的事项

| 事项 | 影响 | 详细分析 |
| --- | --- | --- |
| 传输历史缺少目录服务来源，写库失败缺少反馈 | 同号设备不易区分，已成功的传输可能没有记录 | [第 06 节](#history) |
| 单次文件操作的超时与大文件校验耗时不匹配 | 慢盘上校验尚未结束，客户端可能已停止等待 | [A1](#issue-a1) |
| 存储依赖原生会话和媒体，FFI 集中承载业务 | 扩大构建依赖，增加独立测试和改动范围 | [第 02 节](#dependencies) |
| 大文件承担多种职责，跨端状态与错误定义散落 | 修改一端后，其他端行为可能发生偏差 | [第 09 节](#section-09) |
| 历史文档与当前实现存在差异 | 容易误判已有能力或重复安排已完成的修复 | [文档核对](#docs-check) |

**验证摘要**　原生 Rust Release 工作区 288 项通过，13 项由项目忽略，另主动过滤 1 项。Flutter 默认 266 项通过、5 项跳过。接入真实 Debug 动态库和 Agent 后 266 项通过、3 项跳过、2 项失败。对照实验只重跑了文件面板，详见 [T1](#issue-t1) 与[完整测试记录](#section-10)。

[返回目录](#contents)

<a name="section-02"></a>

## 02　工程地图与依赖

对外产品名为「邻窗 Twinsill」，仓库目录与 Rust 包名沿用 NexDesk。[`README.md`](../README.md) 说明升级时继续沿用身份、凭据和自托管配置标识。品牌名与兼容标识分开属于有意的兼容策略，批量替换 `nexdesk_` 符号、存储名称和协议标识会影响已有安装。

### 运行架构图

图中实线表示调用或会话数据路径，虚线表示目录协商与按需中继。局域网入口可独立完成寻址。不同引擎分别协商直连与中继条件。

```mermaid
flowchart TB
    subgraph Clients["主控入口"]
        D["Flutter 桌面"]
        F["Dart FFI 与 Rust 查看器"]
        M["移动端 WebView"]
        W["React 与 WASM"]
        P["Pi 扩展"]
        C["Rust CLI"]
        D --> F
        M --> W
        P --> C
    end
    subgraph Session["连接与传输"]
        S["原生会话与身份认证"]
        N["Native UDP"]
        L["原生 WebRTC"]
        B["浏览器 WebRTC"]
    end
    subgraph Services["自托管服务"]
        G["目录与信令"]
        R["TURN 中继"]
    end
    subgraph Host["被控设备"]
        H["Flutter 被控管理界面"]
        A["Rust Agent 与授权策略"]
        I["采集、输入与显示"]
        X["文件服务与授权根"]
        H <-->|本地进程通信| A
        A --> I
        A --> X
    end
    F --> S
    C --> S
    S --> N
    S --> L
    W --> B
    S -.-> G
    W -.-> G
    G -.-> A
    N --> A
    L --> A
    B --> A
    N -.-> R
    L -.-> R
    B -.-> R
    R -.-> A
```

### 各端调用关系

```text
桌面主控   Flutter → Dart FFI → Rust 查看器与任务 → 会话与媒体
桌面被控   Flutter ⇄ 子进程标准输入输出 ⇄ Agent → 采集、输入、文件、系统 API
网页主控   React + WASM → 浏览器 WebRTC、视频和数据通道
手机主控   Flutter 宿主 → Android WebView / iOS WKWebView → 同源 Web 主控
终端主控   终端视图或授权 Shell → Rust CLI → Rust 会话与媒体
Pi 扩展    TypeScript → 本地 CLI bridge → Rust 会话与媒体

寻址       局域网地址 → 被控端入口
           目录来源 + 九位 ID → HTTPS / WSS 目录与信令 → 被控端
会话       已选引擎 → ICE 选路 → 直连或按需经 TURN 中继
```

桌面进程有两种不同的通信方式。主控通常在进程内调用动态库，被控由独立的 Agent 执行并向界面报告事件。排查主控卡顿要看查看器线程、回调和纹理。排查被控授权或进度不刷新要另看子进程状态、消息消费和输出阻塞。CLI 直接使用 Rust 依赖，手机在当前入口加载 Web 页面，因此仅改 Dart 桌面逻辑无法同步修复手机的文件交互。

### 代码规模与模块职责

Cargo 工作区共有 13 个成员，包括 4 个应用包和 9 个共享 crate。Flutter、Web 前端和 Pi 扩展还分别维护自己的工具链。[`Cargo.toml`](../Cargo.toml) 使用 Rust 2024、最低 Rust 1.96、resolver 3，统一主要依赖与版本，通过 `[patch.crates-io]` 指向仓库内的 libwebrtc 和 turn 分支。更新上游依赖时需要同时验证补丁、二进制引擎、头文件及各目标平台构建。

| 模块 | 约计行数 | 主要职责与建议阅读入口 |
| --- | ---: | --- |
| [`apps/desktop`](../apps/desktop) | 58,777 | Flutter 主壳、远控多标签、屏幕墙、文件窗口、设置、移动宿主与平台 runner。先读 [`lib/main.dart`](../apps/desktop/lib/main.dart)、[`lib/ui/app_shell.dart`](../apps/desktop/lib/ui/app_shell.dart) |
| [`apps/agent`](../apps/agent) | 9,228 | 监听、接入策略、授权和资源占用、桌面与文件会话、分辨率回滚、终端。先读 [`src/desktop_host.rs`](../apps/agent/src/desktop_host.rs)、[`src/desktop_session.rs`](../apps/agent/src/desktop_session.rs) |
| [`apps/signaling`](../apps/signaling) | 1,563 | Axum 路由、注册、在线表、临时协商、限额和指标。读 [`src/main.rs`](../apps/signaling/src/main.rs) 与 [`src/store.rs`](../apps/signaling/src/store.rs) |
| [`apps/web`](../apps/web) | 4,405 | React、TypeScript、浏览器 WebRTC 与 Rust WASM。读 [`src/main.tsx`](../apps/web/src/main.tsx)、[`src/protocol.ts`](../apps/web/src/protocol.ts)、[`wasm/src/lib.rs`](../apps/web/wasm/src/lib.rs) |
| [`apps/cli`](../apps/cli)、[`extensions/pi`](../extensions/pi) | 1,872 + 440 | 交互式终端、图形渲染、输入与本地桥接 |
| [`crates/nexdesk-core`](../crates/nexdesk-core) | 230 | 地址、设备号、光标、传输偏好和协议常量。底层类型体积小，便于复用 |
| [`crates/nexdesk-directory`](../crates/nexdesk-directory) | 725 | 目录来源、协商消息、ICE 配置和原生目录客户端 |
| [`crates/nexdesk-session`](../crates/nexdesk-session) | 5,713 | 配对、身份、授权数据、连接协商、控制与协作消息、原生 ICE |
| [`crates/nexdesk-transport`](../crates/nexdesk-transport) | 6,081 | 原生 UDP 数据收发、分流、反馈、拥塞控制、前向纠错和重传 |
| [`crates/nexdesk-media`](../crates/nexdesk-media) | 14,476 | 协商后的媒体管线、采集、编码解码、静态画面、实时反馈与统计 |
| [`crates/nexdesk-platform`](../crates/nexdesk-platform) | 4,298 | 键鼠、文本、剪贴板、显示器、音频等平台能力 |
| [`crates/nexdesk-files`](../crates/nexdesk-files) | 1,818 | 虚拟根、相对路径、目录分页、文件校验、临时落盘与提交 |
| [`crates/nexdesk-store`](../crates/nexdesk-store) | 3,382 | SQLite、配置、设备、信任、加密凭据、文件历史 |
| [`crates/nexdesk-ffi`](../crates/nexdesk-ffi) | 6,519 | C ABI、查看器注册、连接和恢复、命令结果、传输任务。当前也承载较多主控业务逻辑 |
| [`native/windows`](../native/windows)、[`native/macos`](../native/macos)、[`native/video`](../native/video) | 4,829 + 1,337 + 108 | 图形、媒体、平台 SDK 及共享接口边界 |

统计口径为 `git ls-files` 下 `apps`、`crates`、`extensions`、`native` 范围的常用源码后缀，排除供应商目录。合计 376 个文件、125,801 行，包含注释、空行、测试、平台模板和头文件。27 个文件超过 1,000 行。Flutter 的 `lib` 为 126 个文件、35,429 行，`test` 为 15,699 行。数量用来寻找需要深入阅读的边界，不代表有效代码量或测试覆盖率。

<a name="dependencies"></a>

### 依赖方向的实际代价

整体方向由应用指向共享 crate，UI 框架没有渗入协议和文件根目录类型。依赖图中有两个值得关注的位置。

- [`crates/nexdesk-store/Cargo.toml`](../crates/nexdesk-store/Cargo.toml) 启用 `nexdesk-session/native`，再带入媒体和原生构建依赖。仅改近期列表或数据库测试，也可能需要准备 C++ 和音频工具链。先用 `cargo tree -p nexdesk-store -e features` 锁定真正需要的类型，尝试让身份、配对和配置类型在较小的 feature 集里编译。用纯存储测试能否脱离媒体构建验证收益。
- `nexdesk-ffi` 同时管理 C 接口、会话恢复、任务调度、持久化与历史。将无指针依赖的任务状态和重试规则提取为普通 Rust 模块，可先在同一 crate 内完成。只有出现第二个稳定复用方，才有理由新增 crate。

[返回目录](#contents)

<a name="section-03"></a>

## 03　业务模型与各端能力

### 三个独立的选择

理解项目先把三个问题分开。**连接谁**由 LAN 地址或目录来源与设备 ID 决定。**用什么协议**由传输引擎设置决定。**数据从哪里经过**取决于 ICE 选路和是否使用 TURN。设备 ID 与中继并不绑定，能查到在线设备也不代表双方引擎相容。切换 TURN 配置不会让浏览器获得 Native UDP 引擎。

| 入口 | 寻址与会话 | 密码和传输 | 重要限制 |
| --- | --- | --- | --- |
| 桌面主控 | LAN 或同目录九位 ID。远控窗口、屏幕墙、独立文件连接 | 支持临时与安全密码。Windows、macOS 默认 Native UDP，可选 WebRTC。Linux 走 WebRTC | 新会话要求双方引擎匹配。恢复继续沿用会话引擎 |
| 浏览器 | 与目录服务同源，以设备 ID 连接。视频、输入、协作和文件功能依赖授权及浏览器 API | 当前连接表单和 WASM 路径接收六位临时码，声明 WebRTC | 被控端需要允许相应凭据并选择 WebRTC。文件夹与大文件能力受浏览器文件 API 限制 |
| 手机与平板 | Flutter 宿主负责页面及生命周期，当前主控使用 WebView 加载同源 Web | 继承 Web 的握手、传输和密码类型 | 移动系统对后台、触控、文件选择和 WebView 有额外约束，需要分别做真机验收 |
| CLI | 目录 ID，`view` 支持 ANSI、Kitty、Sixel。输入与音频按选项启用，`shell` 申请独立能力 | `AccessCode`，使用本机平台默认传输引擎 | 无显式引擎切换参数。可核对被控身份指纹，Shell 还需被控授权 |
| Pi 扩展 | 通过本机 `twinsill-cli bridge` 连接 | 继承所调用 CLI 的会话实现 | 更新扩展界面不会改变 CLI 传输参数或凭据种类 |

临时密码规则为六位 ASCII 字母或数字，安全密码为 6 至 24 位可见 ASCII 字符。二者在协议内有不同凭据类型。安全密码碰巧只有六位，仍不能用临时码路径替代。被控端还可能要求设备信任或人工确认。[`apps/desktop/lib/connection/password_policy.dart:1-20`](../apps/desktop/lib/connection/password_policy.dart#L1-L20)、[`crates/nexdesk-session/src/pairing.rs:114-131`](../crates/nexdesk-session/src/pairing.rs#L114-L131)、[`crates/nexdesk-store/src/host_authentication.rs:9-39`](../crates/nexdesk-store/src/host_authentication.rs#L9-L39)、[`apps/agent/src/server.rs:458`](../apps/agent/src/server.rs#L458)。

### 各界面的业务职责

- **远程协助与屏幕墙**。主窗口维护目标设备、近期记录、会话列表和窗口路由。选择设备后可进入多标签远控或集中监看。焦点变化、输入接管和全屏属于视图控制，最终权限仍由对端决定。主要入口为 [`apps/desktop/lib/main.dart:25-121`](../apps/desktop/lib/main.dart#L25-L121)、[`apps/desktop/lib/ui/app_shell.dart`](../apps/desktop/lib/ui/app_shell.dart)、[`apps/desktop/lib/wall/wall_controller.dart`](../apps/desktop/lib/wall/wall_controller.dart)。
- **文件中心**。管理文件会话、发送任务、任务抽屉和持久化历史。独立文件连接可以不打开视频，双栏窗口各自保存目录和选择状态。原有远控会话也保留协作文件路径。[`apps/desktop/lib/transfer/file_session_manager.dart`](../apps/desktop/lib/transfer/file_session_manager.dart)、[`file_transfer_deck_screen.dart`](../apps/desktop/lib/transfer/file_transfer_deck_screen.dart)、[`transfer_center.dart`](../apps/desktop/lib/transfer/transfer_center.dart)。
- **自主接入与设备管理**。被控端持有本地接收策略、能力许可、认证资料及设备信任。LAN 与目录设备使用不同身份索引，已记住密码、设备已验证、本次允许控制是不同状态。[`apps/agent/src/desktop_host.rs`](../apps/agent/src/desktop_host.rs)、[`crates/nexdesk-store/src/directory.rs`](../crates/nexdesk-store/src/directory.rs)。
- **显示、音频与输入**。画质设置影响编码和帧率，分辨率改变远端系统状态，窗口适配只改变本地呈现。故障定位要分别看采集尺寸、码流尺寸、解码帧率和纹理展示，不能仅看窗口大小。
- **终端与自托管**。CLI 直接复用会话，Pi 是本地桥接入口。自托管侧由 Web 静态页面、目录与信令、可选 TURN 组成。[`apps/cli/src/main.rs:79-178`](../apps/cli/src/main.rs#L79-L178)、[`extensions/pi/index.ts:116,438`](../extensions/pi/index.ts#L116)、[`deploy/`](../deploy/)。

两份本地未跟踪文件 [`docs/file-transfer-redesign-plan.md`](../docs/file-transfer-redesign-plan.md)、[`docs/file-transfer-v2-prototype.html`](../docs/file-transfer-v2-prototype.html) 描述了独立文件连接与多标签设计。代码已经具备文件中心、独立窗口、会话管理和无视频会话等主要构件。后续评审应对照连接关闭、队列取消、窗口复用、任务终态等逐项验收，避免把设计稿整体当作待开发项或已验收规格。

[返回目录](#contents)

<a name="section-04"></a>

## 04　从连接到断开，代码怎样协同

### 接入、配对与授权

1. **启动被控入口**。桌面 `HostController` 管理 Agent 子进程并订阅事件。LAN 缺省端口 `53980`，接收配置变更先尝试绑定，成功后再切换偏好。目录入口由主机向同一服务注册并保持 WSS 连接。见 [`apps/agent/src/receivers.rs:81-124,177-205`](../apps/agent/src/receivers.rs#L81-L124)、[`apps/agent/src/directory_host.rs`](../apps/agent/src/directory_host.rs)、[`apps/desktop/lib/lan/host_controller.dart:918-950`](../apps/desktop/lib/lan/host_controller.dart#L918-L950)。
2. **寻址和认证**。LAN 从本地握手入口进入。设备 ID 使用带来源的目录请求分步协商。核心通过 OPAQUE 配对、上下文和身份核对保护协商内容，协议将设备标识、会话参数及凭据类型纳入不同阶段。目录负责注册与协商转发。为什么“能看到设备在线”仍可能无法连接，往往需要继续检查凭据、引擎、授权和媒体准备。
3. **区分模式并验证引擎**。Agent 校验会话目标、是否申请视频、文件能力组合与对端引擎声明。桌面会话和纯文件模式对采集的要求不同。见 [`apps/agent/src/desktop_session.rs:94-211`](../apps/agent/src/desktop_session.rs#L94-L211)、[`crates/nexdesk-session/src/transport.rs:132-142`](../crates/nexdesk-session/src/transport.rs#L132-L142)。
4. **决定本次能做什么**。`authorize_with_store` 综合本地策略、访问证明、是否恢复、输入可用性和申请能力。`View/Control` 与音频、剪贴板、文件读写、显示、文本、Shell 等能力分开表达。文件服务在执行请求时再核对能力。Shell 有单独授权分支。见 [`apps/agent/src/desktop_host.rs:349-580`](../apps/agent/src/desktop_host.rs#L349-L580)、[`crates/nexdesk-session/src/collaboration.rs:23-47`](../crates/nexdesk-session/src/collaboration.rs#L23-L47)、[`apps/agent/src/file_service.rs:571-583`](../apps/agent/src/file_service.rs#L571-L583)。
5. **等待真正可用**。视频会话还要等到画面与必要通道就绪。无视频会话依赖控制与文件通道就绪。信令完成、通道打开、用户拿到首帧是三个不同事件。见 [`crates/nexdesk-ffi/src/desktop.rs:1125,1175,1329`](../crates/nexdesk-ffi/src/desktop.rs#L1125)。

Agent 内的桌面槽位为 1，独立文件槽位为 4，授权等待期为 24 秒，恢复记录有效期为 20 秒，最多保留 8 条。它们是单个被控实例的资源与授权约束。主控同时查看多少台设备是另一组限制。[`apps/agent/src/desktop_host.rs:42-44,253-254,694`](../apps/agent/src/desktop_host.rs#L42-L44)。

### 数据面、媒体与低延迟

| 路径 | 当前设计 | 工程含义 |
| --- | --- | --- |
| 原生 UDP | `nexdesk-transport` 负责发送节奏、反馈、重传和 Reed–Solomon 前向纠错。[`mux.rs:9-24`](../crates/nexdesk-transport/src/mux.rs#L9-L24) 按输入、反馈、音频、视频、大块数据排序 | 调度策略优先保证交互。文件传输与高码率视频并行时仍须看真实吞吐与控制延迟 |
| WebRTC | 桌面原生路径依赖固定的 libwebrtc，浏览器使用 `RTCPeerConnection`、视频播放和 DataChannel | 浏览器省去独立媒体实现，仍需要维护两端的协商、错误映射及能力兼容性 |
| 控制与协作 | 控制协议版本 2。协作封包版本 1，Protobuf 外层包含编号、JSON 消息和二进制数据，要求非零请求号，整包至多 16 KiB | 不同协议有自己的版本。加字段时要覆盖旧客户端、未知能力、消息总大小和错误回传 |
| 文件 | 12 KiB 数据块，桌面流水线深度 16，Web 为 8。浏览器 Blob 路径上限 64 MiB，流式路径常量为 512 GiB | 有界并发限制内存和积压。声明的最大大小无法保证慢磁盘、大文件或浏览器实测成功 |
| 图像呈现 | 采集、编码、解码、纹理发布与视图缩放分开。静态画面还有条件性细节补偿 | 控制消息适合跨 FFI 传递。图像交给原生纹理路径，设备条件和回退路径决定实际拷贝次数 |

关键入口为 [`crates/nexdesk-session/src/control.rs:7-13`](../crates/nexdesk-session/src/control.rs#L7-L13)、[`crates/nexdesk-session/src/envelope.rs:7-48`](../crates/nexdesk-session/src/envelope.rs#L7-L48)、[`crates/nexdesk-core/src/lib.rs:31`](../crates/nexdesk-core/src/lib.rs#L31)、[`crates/nexdesk-media/src/peer.rs`](../crates/nexdesk-media/src/peer.rs)、[`crates/nexdesk-media/src/still.rs:199,432,702`](../crates/nexdesk-media/src/still.rs#L199)、[`apps/web/src/files.tsx:25-30`](../apps/web/src/files.tsx#L25-L30)。

平台适配分散在 `nexdesk-media`、`nexdesk-platform`、[`native/`](../native/) 和 Flutter runner。Windows 需要分别看 DXGI、Windows Graphics Capture、D3D11、Media Foundation 及可用时的 NVIDIA 编解码路径。macOS 涉及 ScreenCaptureKit、VideoToolbox。Linux 有 X11 与 WebRTC 相关路径。H.264、AV1、VP8 和音频 Opus 的实际使用受编译特性、双方能力与设备影响。静态存在某个后端、编译成功、成功启用硬件编解码需分别记录。

### 会话恢复与资源释放

桌面 `ReconnectBudget` 提供 650、1,500、3,200、4,600 毫秒的等待序列。持续有帧约 5 秒后才能重新获得预算，中间长停顿会重算稳定期。各轮还要消耗实际连接时间，并受到被控端恢复记录生命周期约束。因此不能将四个延时相加就承诺用户一定能重连四次。[`crates/nexdesk-ffi/src/desktop.rs:1054-1081`](../crates/nexdesk-ffi/src/desktop.rs#L1054-L1081)。

输入静默阈值为 3 秒，恢复宽限常量为 14 秒。切换画面、恢复传输与允许继续注入输入有不同条件。改变系统显示模式则采用 15 秒确认和回滚。这个分离值得保留，适合推广到文件命令的已接收、已提交与最终结果。[`crates/nexdesk-session/src/control.rs:11-13`](../crates/nexdesk-session/src/control.rs#L11-L13)、[`crates/nexdesk-session/src/pointer.rs`](../crates/nexdesk-session/src/pointer.rs)、[`apps/agent/src/resolution.rs:9,103-179`](../apps/agent/src/resolution.rs#L9)。

[返回目录](#contents)

<a name="section-05"></a>

## 05　文件传输的关键问题

### 正常路径与已有保障

桌面 `TransferCenter` 管理发送意图和界面任务，`FileSessionManager` 管理独立连接，双栏浏览器维护两侧目录。命令经 `NativeCollaboration.request` 进入 FFI，`Context` 分发，`Files` 管理排队、暂停、恢复、取消和历史快照。任务生成清单，再按目录和文件顺序处理。对端 `FileService` 验证能力、调度工作，`nexdesk-files` 管理授权根、分块写入、临时文件、完整性校验与最终提交。

核心已有质量不错的测试。例如上传确认丢失后按被控端确认的偏移重新打开、下载暂停时按序处理已排队写入、取消时清理远端临时文件，以及提交校验期间仍可列目录或取消。见 [`crates/nexdesk-ffi/src/file_transfer.rs:1543-1692`](../crates/nexdesk-ffi/src/file_transfer.rs#L1543-L1692)、[`apps/agent/src/file_service.rs:722-893`](../apps/agent/src/file_service.rs#L722-L893)。本轮发现的缺口主要在操作的起止边界和客户端解释结果的方式。

<a name="issue-f1"></a>

### F1　界面先超时，操作仍可能在远端完成

**现象与证据**　Dart 给协作请求 10 秒等待时间。超时抛出 `CollaborationIssue('timeout')`，清理接收端口与回复缓冲区。模拟远端收到创建目录请求后，让 Tokio 虚拟时钟推进 11 秒，此时 Rust 请求仍在等待。再让原有处理函数操作临时目录，得到 `Some("reports")`，实际目录存在。

| 调用层 | 目前行为 |
| --- | --- |
| [`apps/desktop/lib/lan/native_collaboration.dart:150-211`](../apps/desktop/lib/lan/native_collaboration.dart#L150-L211) | 统一 10 秒。新动态库支持端口通知，旧接口走短轮询。结束等待没有撤销已提交请求 |
| [`crates/nexdesk-ffi/src/collaboration.rs:307-355`](../crates/nexdesk-ffi/src/collaboration.rs#L307-L355) | 部分文件命令在容量为 12 的通道中串行处理，进入执行前已有排队成本 |
| [`crates/nexdesk-ffi/src/file_transfer.rs:34,392-452,1296-1335`](../crates/nexdesk-ffi/src/file_transfer.rs#L34) | 文件 RPC 使用 120 秒预算。创建目录、重命名、删除等操作存在等待时间差 |
| [`crates/nexdesk-ffi/src/file_transfer.rs:556-604`](../crates/nexdesk-ffi/src/file_transfer.rs#L556-L604) | 快速上传入口还可能先查询远端目录，再启动实际任务 |

**影响**　等待超时只能说明界面未及时拿到结果。假设用户点击创建目录，超时后用保留两份策略重试，可能得到两个目录。删除或重命名可能已经发生，继续按旧列表操作会造成误判。实验实际只创建了临时目录，后两种情形由代码推导。没有让真实客户端对真实用户目录执行这些操作。10 秒约束的是界面等待命令回复的时间。已返回任务号的传输会继续在后台运行。

**改法**　把命令的接收和完成分开。入队即附带请求号与剩余预算，发往远端前检查是否已过期。未派发可以确定取消，已派发且未收到确认则显示“结果待确认”，主动刷新目标或查询请求号。对同一次操作保留去重键和有限期结果，重发应返回第一次的实际结果。仅延长 Dart 等待时间仍无法消除回包丢失后的歧义。

**回归**　覆盖排队超时、发送后延迟、已提交但确认丢失、重试以及窗口关闭。逐项断言用户看到的状态、实际目录内容、重复提交次数和历史记录数。新增用例 `review_late_directory` 验证了其中的原生等待窗口。

<a name="issue-f2"></a>

### F2　Web 打开新目录的过程中，拖放仍可能写入旧目录

[`apps/web/src/files.tsx:390-410`](../apps/web/src/files.tsx#L390-L410) 中 `listRevision` 防止较早的查询覆盖较新的列表，但 `setPath(target)` 在查询成功之后才执行。`pending` 主要描述传输状态。[`files.tsx:441-470,517-538,627-631`](../apps/web/src/files.tsx#L441-L470) 中的拖放和上传判断没有区分“正在切换目录”。

使用项目本身的 TypeScript 编译器转译该组件，替身提供 React 状态、文件接口及一个未返回的列表请求。在目录 A 点击打开 B，立即拖入 `demo.txt`，记录到的调用顺序如下。

```text
list        [A, B]           请求新目录，等待返回
write_open  [A, demo.txt]    实际发送旧目录
list        [A]              模拟写完后刷新旧目录
```

**结论范围**　事件处理函数确实构造了旧目标。模拟没有渲染真实浏览器或发生网络写入。此时旧列表还可能可见，用户是否意识到目标没有切换取决于交互和延迟。移动 WebView 继承这段代码，真机触发方式需另测。

**改法与回归**　分别保存已确认目录、正在进入的目录、传输目标快照。发起导航时同步设置标记，禁用拖放、文件选择与其他写入口，在实际提交前再核对导航版本和会话。只有当前导航成功后才能切换目标。失败则保持旧目录并明确提示。覆盖 A→B、A→B→C 乱序返回、文件选择器延迟返回、断线和导航失败。参考桌面 [`apps/desktop/lib/transfer/dual_pane_file_browser.dart:410-449`](../apps/desktop/lib/transfer/dual_pane_file_browser.dart#L410-L449) 的加载与版本处理。

<a name="issue-f3"></a>

### F3　单文件选择受到整个父目录大小限制

**复现**　创建一个 2 字节的 `sample.bin`，再创建 4,096 个合法空文件。只选择前一个文件上传，原生任务在扫描阶段结束，得到 `phase=failed`、`error=limit`、`items=0`。用例 `review_one_file_in_large_folder` 使用临时目录和测试通道，实际未开始发送文件内容。

**原因**　[`crates/nexdesk-ffi/src/file_transfer.rs:826-899`](../crates/nexdesk-ffi/src/file_transfer.rs#L826-L899) 的 `Work::plan` 先调用 `children(source)` 获取全部同级条目，再根据选中的名称过滤。`children` 在累计数超过 `MAX_ITEMS=4096` 时已提前失败。[`crates/nexdesk-files/src/lib.rs:13-15`](../crates/nexdesk-files/src/lib.rs#L13-L15) 的任务上限因而作用到了未选中的文件。上传已经实测，下载共享同一规划逻辑，远端目录情形是代码推导。

**额外成本**　[`crates/nexdesk-files/src/root.rs:19-24,289-370`](../crates/nexdesk-files/src/root.rs#L19-L24) 将每页限制为 64 个条目和约 12 KiB JSON。普通物理目录每一页重新枚举目录，再用有界有序容器筛选下一页。4,097 个短名称若每页装满，共需 65 页，约 266,305 次目录项遍历。这个估算描述枚举量，不代表读取了同等次数的文件内容。远端还会增加分页往返。单次物理目录扫描另有限额 200,000，目的与传输任务上限不同。

**改法与回归**　为已选择的条目提供限定在授权根内的元数据查询，保留名称、路径、重定向和权限校验。兼容旧端时可边翻页边筛选，找齐后停止，只对实际入选的递归树计数。需要经常浏览超大目录时再引入有期限的目录快照，限制总字节、游标生命周期与会话范围。验证 4,096、4,097 和更多同级条目，分别选择首尾文件、消失文件、整棵超限目录，检查取消时延及内存峰值。单纯调高上限会继续放大扫描开销。

<a name="issue-f4"></a>

### F4　暂停占用串行名额，后续任务取消不能及时完成

**复现**　原生任务 A 暂停后，提交任务 B 并立即取消。550 毫秒后 B 快照仍为 `queued`。取消 A 释放名额后，B 才进入 `canceled`。用例 `review_cancel_queued_behind_paused`。时间点只是观测样本，代码的等待条件取决于前一项何时交还许可。

[`crates/nexdesk-ffi/src/file_transfer.rs:128-135,293-314,533-544,675-701`](../crates/nexdesk-ffi/src/file_transfer.rs#L128-L135) 里每个文件上下文使用一个执行许可。暂停的任务保留许可，等待者直接 `gate.acquire_owned().await`，没有同时等待取消信号。Dart 层尚未交给原生的任务可以直接取消，见 [`apps/desktop/lib/transfer/transfer_center.dart:556-572`](../apps/desktop/lib/transfer/transfer_center.dart#L556-L572)。影响范围是已进入原生调度器的任务。

**改法与回归**　等待执行许可时同时监听可重查的取消状态，获得许可后再次检查。确保只发布一次终态和一次历史，不发送任何已取消任务的文件请求。暂停是否允许其他任务先执行是独立的产品策略。先保证取消及时，又不改变同一通道的串行约束。测试暂停长驻、同时抢到许可与取消、关闭会话及取消全部。

<a name="issue-f5"></a>

### F5　跳过与完成混用，历史和校验提示可能误导

**复现**　源文件 10 字节，目标同名但内容为 `old`。选择跳过后，目标内容保持原样，任务快照为 `phase=complete`、`bytes=0`、`size=10`、`completed=1`、`items=1`。用例 `review_skip_history` 断言了进度与真实文件内容。界面和数据库后果由以下代码映射确定。

- [`crates/nexdesk-ffi/src/file_transfer.rs:988-1001,1125`](../crates/nexdesk-ffi/src/file_transfer.rs#L988-L1001) 将部分跳过结果表示为零字节或空值。[`file_transfer.rs:774-824`](../crates/nexdesk-ffi/src/file_transfer.rs#L774-L824) 无条件累计已处理条数，[`file_transfer.rs:243-282`](../crates/nexdesk-ffi/src/file_transfer.rs#L243-L282) 只按有无错误映射终态，历史大小取计划大小。
- [`apps/desktop/lib/transfer/transfer_queue_drawer.dart:163-166`](../apps/desktop/lib/transfer/transfer_queue_drawer.dart#L163-L166) 对 `complete` 显示“已完成 · SHA-256 已校验”，[`transfer_history.dart:185`](../apps/desktop/lib/transfer/transfer_history.dart#L185) 对应“传输成功”。该结果没有验证目标内容与源文件相同，用户可能据此误认备份已完成。
- [`crates/nexdesk-store/src/transfer_history.rs:6-21,35-36`](../crates/nexdesk-store/src/transfer_history.rs#L6-L21) 保存至多 500 条任务摘要，状态仅允许 `complete`、`failed`、`canceled`。扩展终态需同时考虑记录校验、旧数据和筛选器。

**改法与回归**　让每一项返回明确结果，例如已提交且校验、已跳过、已创建目录、失败或取消。汇总时区分计划大小、实际完成大小、跳过数和失败数。全跳过、部分跳过和零字节文件需要不同显示。只有确实完成目标校验时才显示校验成功，保留两份时记录实际发布名。测试全跳过、混合结果、空目录、空文件、覆盖、同名重命名和续传，检查目标内容、快照、历史与界面一致。

[返回目录](#contents)

<a name="section-06"></a>

## 06　持久化、身份与历史语义

<a name="issue-s1"></a>

### S1　两张表的写入没有共享完整事务

本地存储在 SQLite 上维护近期设备、偏好、身份、会话和传输历史。[`crates/nexdesk-store/src/vault.rs:123-163,233-260`](../crates/nexdesk-store/src/vault.rs#L123-L163) 将加密记录写入同一数据库的 `encrypted_secrets`。Windows 和 Linux 使用系统密钥环保存主密钥，macOS 代码选择单独的密钥文件。加密记录与“用户是否选择记住此设备”的状态需要共同提交。

| 内存库实验 | 强制失败位置 | 实际结果 |
| --- | --- | --- |
| LAN 首次成功连接后尝试记住密码 | `lan_recent` 插入时中止 | API 返回错误，仍有 1 条密文，近期记录为 0 |
| 已记住的 ID 设备执行忘记密码，保留近期条目 | `id_recent` 更新时中止 | API 返回错误，密文为 0，近期记录仍为 `remembered=true` |

实验使用 `:memory:` 和合成设备，SQLite 触发器只中止目标语句。两项结果证明错误路径下的持久化不一致。没有读取用户的真实密码，也没有发现由这两项实验导致的明文暴露。

**成因**　[`crates/nexdesk-store/src/lib.rs:451-478`](../crates/nexdesk-store/src/lib.rs#L451-L478)、[`directory.rs:107-140`](../crates/nexdesk-store/src/directory.rs#L107-L140) 先写密文，之后才执行近期设备的增改。[`lib.rs:521-539`](../crates/nexdesk-store/src/lib.rs#L521-L539)、[`directory.rs:160-184`](../crates/nexdesk-store/src/directory.rs#L160-L184) 先删密文，之后才开始更新设备记录的事务。`lock_credentials` 使多个写入者有序，前一条已提交的 SQL 仍会在后一条失败后保留。

**建议**　复用 [`crates/nexdesk-store/src/workspace.rs:261-291`](../crates/nexdesk-store/src/workspace.rs#L261-L291) 已有的代理凭据模式。将关联表、加密记录、遗留迁移标记、必要的分组变更纳入同一事务。提交成功后再清理旧系统凭据。保留产品允许“连接成功但本次密码保存失败”时仍能记录近期设备的行为，明确走降级分支，确保标记反映实际可用的旧凭据或未记住状态。区分暂时无法读密钥与确实丢失凭据，避免一次读取失败就误删历史数据。

**验收**　LAN 与 ID 两类目标分别验证首次保存、更新、忘记、连同近期记录删除、旧凭据迁移及中途失败。重新打开数据库后核对标记与密文是否一致。加入跨进程写入、只读存储和密钥环暂不可用的测试。证据用例 `review_changing_recent_fails_after_secret_write` 和 `review_id_forget_rollback` 覆盖了两种失败顺序。

<a name="history"></a>

### 历史记录应能解释真实结果

[`crates/nexdesk-ffi/src/desktop.rs:220-240`](../crates/nexdesk-ffi/src/desktop.rs#L220-L240) 对目录设备只将九位 ID 写成 `device_id`，查标签时才使用来源。对同时使用多套自托管目录的用户，两个目录下的同号设备可能在历史中难以区分。这里只影响记录辨识，不能由此推断登录凭据或实际会话串用。

[`crates/nexdesk-ffi/src/file_transfer.rs:706-733`](../crates/nexdesk-ffi/src/file_transfer.rs#L706-L733) 用阻塞线程写历史，避免在连接循环直接写盘，是合理设计。打开库失败时直接退出，追加失败只参与成功标记汇总。当前可能出现传输已完成、历史缺失且没有明确提示。建议补充来源与寻址类型，保留历史版本，旧数据来源标记为未知。增加脱敏写入失败计数和有限重试，保证重复写入可去重。不要把历史写入失败反向显示成文件传输失败。

文件历史目前适合查最近结果。若产品期望重启后继续未完成任务，还需保存可重建的任务描述、源版本、目标、确认偏移、冲突决策和重新授权条件。当前单次连接内的断点续传与进程重启后恢复整条队列是不同能力。

[返回目录](#contents)

<a name="section-07"></a>

## 07　测试盲区与当前工作区的发布风险

<a name="issue-t1"></a>

### T1　真实拖放验收的两组对照

[`apps/desktop/test/file_panel_acceptance_test.dart:20-22,532`](../apps/desktop/test/file_panel_acceptance_test.dart#L20-L22) 要求同时提供编译定义 `NEXDESK_CORE_LIBRARY`、环境变量 `NEXDESK_FILE_PANEL_TEST_AGENT` 和 `NEXDESK_DATA_DIR`。任一缺失，拖放两种模式均会跳过。[`.github/workflows/checks.yml:58-60`](../.github/workflows/checks.yml#L58-L60) 的 Windows 测试命令只明确传了动态库路径。

| 运行条件 | 原始文件面板测试 | 只改变测试副本中事件读取方式 |
| --- | --- | --- |
| Debug 动态库与 Agent，原生引擎 | 2 通过，2 超时 | 4 通过 |
| Release 动态库与 Agent，默认构建特性 | 2 通过，2 超时 | 4 通过 |

**过程**　原测试用 `StreamIterator` 逐次等待 `ready`、`request`、`active`。在 [`file_panel_acceptance_test.dart:181-199,226`](../apps/desktop/test/file_panel_acceptance_test.dart#L181-L199) 之后不再持续读取子进程的标准输出。视频模式等待校验完成提示，纯文件模式等待批量文件完成，在 [`file_panel_acceptance_test.dart:290,355,536-553`](../apps/desktop/test/file_panel_acceptance_test.dart#L290) 一带的约 8 秒等待内未满足条件。独立复跑仍失败。对照副本收到 `active` 后持续消费事件，没有延长等待时间，没有修改产品代码。两个配置的文件面板测试均恢复通过。

**判断**　被控端进度事件经 [`apps/agent/src/file_service.rs:206-221,497`](../apps/agent/src/file_service.rs#L206-L221) 进入 [`apps/agent/src/desktop_host.rs:1191-1193`](../apps/agent/src/desktop_host.rs#L1191-L1193) 的同步标准输出。读取端停下时，管道积压可以反过来拖住写入者。实验强烈支持测试事件没有持续消费是关键因素，未对操作系统管道逐字节追踪。实际桌面 [`apps/desktop/lib/lan/host_controller.dart:918-950`](../apps/desktop/lib/lan/host_controller.dart#L918-L950) 持续监听，不能据此断言正式应用每次拖放都会卡死。

**建议**　将测试夹具改成单个持续订阅，按事件类型分发给等待者，记录异常并在清理时结束订阅。[第 12 节的最小对照](#experiment-flutter)用于检验持续消费事件对测试结果的影响。生产端可合并频繁进度，将授权、错误、终态等可靠事件与可覆盖进度分开处理。加入读取缓慢的回归场景。CI 用独立临时数据目录启用两种模式，并检查两项确实执行，避免测试报告全绿时关键用例实际跳过。

<a name="issue-r1"></a>

### R1　当前磁盘缺少工作流依赖

工作区基线为 `main` 的 `a9c52cd`。审查开始时有 17 项未暂存删除和 2 个未跟踪的设计文件。下面的工具在 HEAD 中存在，当前磁盘缺失。本次保留了原始变动。

| 丢失范围 | 数量 | 影响与引用位置 |
| --- | ---: | --- |
| `tools/m1` | 3 | Windows 构建准备、预览打包和 H.264 验证，见 [`.github/workflows/checks.yml:73`](../.github/workflows/checks.yml#L73)、[`package-release.yml:216`](../.github/workflows/package-release.yml#L216) |
| `tools/m4` | 2 | Web/WASM 生成脚本，见 [`checks.yml:159`](../.github/workflows/checks.yml#L159)、[`package-release.yml:84`](../.github/workflows/package-release.yml#L84) |
| `tools/m6` | 1 | 触控回归，见 [`package-release.yml:87`](../.github/workflows/package-release.yml#L87) |
| `tools/release` | 11 | macOS 窗口补丁、呈现及运行检查、打包、签名、第三方声明和测试等，见 [`checks.yml:119,129`](../.github/workflows/checks.yml#L119)、[`package-release.yml:93,158-159,221,223`](../.github/workflows/package-release.yml#L93)、[`release-macos.yml:77-79,153`](../.github/workflows/release-macos.yml#L77-L79) |

<details>
<summary>展开查看审查时缺失的 17 个已跟踪文件</summary>

```text
tools/m1/build-windows-preview.ps1
tools/m1/prepare-windows.ps1
tools/m1/test-windows-h264.ps1
tools/m4/build-web.ps1
tools/m4/build-web.sh
tools/m6/touch.test.mjs
tools/release/check-macos-presentation.swift
tools/release/check-macos-runtime.py
tools/release/database.py
tools/release/flutter-3.47-macos-windowing.patch
tools/release/notices.py
tools/release/package-desktop.py
tools/release/package-macos.sh
tools/release/package-server.py
tools/release/portable.py
tools/release/sign-macos.sh
tools/release/test_release.py
```

</details>

**范围**　按当前目录执行这些步骤会找不到对应文件。若把删除一起提交且工作流不变，相关阶段会因路径缺失失败。已提交的 HEAD 和已发布资产不能据此判坏。部分容器构建另有内联步骤，应独立验证。

**为什么本地 Web 还能构建**　[`apps/web/public/core/`](../apps/web/public/core/) 是被忽略的生成目录，本机留有已有文件。这次独立编译了 WASM Rust 源码，也通过了使用现有绑定的 TypeScript 与 Vite 构建。没有新生成 wasm-bindgen 的 JS 绑定，不能将两次成功组合成全新检出的端到端发布验证。

**建议**　若这些工具原计划迁移，把替代文件和全部工作流引用放在同一次变更内。若删除属于本地清理，保持提交中原有脚本。在新的干净检出中从空的 `public/core` 生成绑定、执行触控测试并组装产物。打包检查要验证可运行文件、动态库、同源 Web 静态资源、第三方声明和平台签名。

[返回目录](#contents)

<a name="section-08"></a>

## 08　跨端兼容、并发与运行成本

<a name="issue-c1"></a>

### C1　接入条件和失败原因尚未统一

**CLI 与 Pi**　[`apps/cli/src/main.rs:89-114,137-174`](../apps/cli/src/main.rs#L89-L114) 将 `transport_engine` 固定为 `TransportPreference::default()`，参数解析没有覆盖入口。[`crates/nexdesk-core/src/lib.rs:11-29`](../crates/nexdesk-core/src/lib.rs#L11-L29) 在 Windows 和 macOS 默认 Native UDP，其他目标默认 WebRTC。[`apps/agent/src/desktop_session.rs:175-186`](../apps/agent/src/desktop_session.rs#L175-L186) 会拒绝不包含本机所选引擎的协商。

因此 Windows 上运行的 CLI 连接使用 WebRTC 的 Linux 被控端，或连接为兼容浏览器而选了 WebRTC 的 Windows 被控端，都可能因引擎不匹配失败。相同设备通过允许选择 WebRTC 的桌面 UI 却可能成功。[`extensions/pi/index.ts`](../extensions/pi/index.ts) 经 CLI 连接，也应有明确的兼容说明。建议给 CLI 添加显式传输选项，保持缺省值的兼容行为，将所选引擎和失败类型传回 Pi。验收应覆盖两个方向的不匹配和本机未编译相关引擎的情形。

**浏览器、手机与凭据**　[`apps/web/src/main.tsx:345-349`](../apps/web/src/main.tsx#L345-L349) 限制六位临时码，[`apps/web/wasm/src/lib.rs:26-29`](../apps/web/wasm/src/lib.rs#L26-L29) 构造 `AccessCode`。CLI 也走同类路径。只允许安全密码的被控端无法经这些入口使用安全密码接入。[`apps/desktop/lib/mobile/mobile_home.dart:255-330`](../apps/desktop/lib/mobile/mobile_home.dart#L255-L330) 表明移动远控入口复用 Web。当前限制可以作为产品选择保留，但应在被控设置和各主控帮助中明确。若决定支持第二种凭据，需要一起更新表单、WASM、CLI、Pi、协商类型和测试，单放宽长度会使用户在更深层失败。

**错误与恢复**　[`apps/agent/src/desktop_session.rs:420-445`](../apps/agent/src/desktop_session.rs#L420-L445) 将传输拒绝原因编码到受保护回答里。原生 [`crates/nexdesk-session/src/lan.rs:629-644`](../crates/nexdesk-session/src/lan.rs#L629-L644) 优先提取原因。Web [`apps/web/src/protocol.ts:559-600`](../apps/web/src/protocol.ts#L559-L600) 直接套用成功授权的字段约束，遇到空恢复令牌与缺省能力会落到笼统的协商错误。[`apps/web/src/main.tsx:188-234`](../apps/web/src/main.tsx#L188-L234) 恢复在 15 秒内最多尝试 3 次，部分重试判定依赖中文错误文案。修改翻译就可能改变恢复行为。建议由 WASM 统一解码可信回答中的错误类型，使用稳定错误码决定重试，界面最后一步再翻译。对未知值仍应保守拒绝。

<a name="issue-c2"></a>

### C2　主控窗口的配额与底层共用资源不一致

[`apps/desktop/lib/wall/wall_controller.dart:23,52`](../apps/desktop/lib/wall/wall_controller.dart#L23) 和 [`apps/desktop/lib/transfer/file_session_manager.dart:36,48`](../apps/desktop/lib/transfer/file_session_manager.dart#L36) 各自设定 16 路。[`apps/desktop/lib/ui/app_shell.dart:392`](../apps/desktop/lib/ui/app_shell.dart#L392) 根据本次是文件还是桌面选择一处检查。[`crates/nexdesk-ffi/src/preview.rs:25,166-190`](../crates/nexdesk-ffi/src/preview.rs#L25) 则使用同一进程级查看器表，最多 16 个。[`crates/nexdesk-ffi/src/desktop.rs:512-514`](../crates/nexdesk-ffi/src/desktop.rs#L512-L514) 失败返回 0，调用方难以判断具体原因。

例如同进程 12 个桌面查看器和 4 个独立文件查看器已分别分配句柄，再开新的独立会话时，两组 UI 计数都未满，底层池已经满。该例根据代码推算，未同时启动 17 个真实连接，复用既有句柄时不增加该项占用。建议由底层提供可查询的总容量和结构化拒绝原因，创建时仍原子检查。覆盖并发开窗、正在连接、关闭未释放、复用及失败后归还配额。

<a name="issue-a1"></a>

### A1　会话线程可能被存储等待拖住

每个查看器由单独系统线程承载一个 Tokio 单线程运行时，见 [`crates/nexdesk-ffi/src/desktop.rs:523-532`](../crates/nexdesk-ffi/src/desktop.rs#L523-L532)。这样能隔离会话，但同一线程里的同步等待会延后该会话其他任务。[`desktop.rs:719-769`](../crates/nexdesk-ffi/src/desktop.rs#L719-L769) 在连接初期打开存储并加载偏好、身份和控制端信息，[`desktop.rs:920-941`](../crates/nexdesk-ffi/src/desktop.rs#L920-L941) 在首次有效进展回调中同步记会话和近期设备。

[`crates/nexdesk-store/src/lib.rs:211,331-354`](../crates/nexdesk-store/src/lib.rs#L211) 的 SQLite 忙等待和凭据锁都允许秒级等待，后者按 20 毫秒休眠重试。额外的系统密钥服务调用也需要单独计时。考虑到心跳为亚秒量级，输入静默阈值 3 秒，应该测量多窗口首连同时写入、数据库被占用和密钥服务变慢时的线程停顿。这个风险没有通过真实掉线或帧率压测确认。

建议建连必需数据先在受限的阻塞任务内取得，首帧之后的记录写入按设备有序异步执行。持久化结果回到会话时核对会话代次，让保存失败仍可被用户看见。先测首帧 P50/P95、运行时调度延迟、输入确认延迟、数据库等待和同步写时长，再决定是否合并线程或调整运行时。

**大文件另有时间预算风险**　Web 单次通道请求为 30 秒，桌面文件请求为 120 秒。若某次远端文件哈希或提交校验需要顺序读完整文件，20 GiB 按 100 MiB/s 读取约需 205 秒。这是量级估算，实际缓存、文件类型和后端不同。建议将长操作建模为可查询进度的任务，区分无进展超时与总期限。见 [`apps/web/src/protocol.ts:177-179`](../apps/web/src/protocol.ts#L177-L179)、[`apps/agent/src/file_service.rs:530-644,722-857`](../apps/agent/src/file_service.rs#L530-L644)。

<a name="issue-a2"></a>

### A2　自托管目录的扩容边界

[`apps/signaling/src/main.rs:56-120`](../apps/signaling/src/main.rs#L56-L120) 将在线设备和短期协商路由保存在本进程的 `Mutex<Live>` 中。设备注册等持久数据进入 SQLite。默认代码上限为在线 1,024、临时路由 512，心跳间隔 10 秒。这些上限用于限制资源占用，实际吞吐与可支持的视频会话数还需要压测。

单实例自托管与这个选择匹配。多实例时，被控设备的 WSS 可能落在节点 A，发起方的 HTTP 请求落在节点 B。共享注册数据库仍不能让 B 直接向 A 的连接写消息。扩容前要定义设备连接归属、跨节点转发、短期路由一致性和断线清理。先用短连接请求量、在线设备数、协商成功率和尾延迟判断是否需要扩容。

[`apps/signaling/src/metrics.rs:21-68,100-137`](../apps/signaling/src/metrics.rs#L21-L68) 提供在线数、待处理和就绪路由数，以及 open、handshake 的 HTTP 结果。首帧与文件真正落盘只有端侧知道。建议按寻址、认证、同意、引擎、通道、首帧、恢复和文件提交分阶段统计，使用短期关联标识。默认排除密码、完整 SDP、完整路径、剪贴板与文件内容，限制高基数字段。

[返回目录](#contents)

<a name="section-09"></a>

## 09　工程规范、可维护性和文档

### 哪些约束已落到代码里

[`docs/engineering-standards.md`](../docs/engineering-standards.md) 涵盖编码格式、类型、生命周期、ABI、错误、协议、存储和平台验收。其价值在于明确了跨语言边界需要承担的责任。现有校验在排版和类型方面较严格，几个业务状态还缺少对应的自动检查。

| 范围 | 做得好的部分 | 后续约束 |
| --- | --- | --- |
| Rust | 使用类型表示设备 ID、端点、权限、相对路径、错误。核心模块限制 unsafe，工作区要求明确标记不安全操作。大量测试直接覆盖状态机 | 对每个有界队列说明满载、取消、关闭后如何返回。对执行副作用的请求说明超时后谁能确认最终结果 |
| Dart | 目录按功能区分，使用具名组件、控制器和原生适配层。主页、会话、设置和文件已有独立目录 | 将加载中、目标已确认、任务已提交、结果未知和已结束建模为明确状态。减少字符串散落在组件里各自解释 |
| TypeScript | React 19、TypeScript 5.9 严格检查、ESLint、Prettier、Vite。浏览器重用核心配对与消息封装 | 用可穷尽的错误类型驱动重试。为文件目标、过期回调、恢复和协议拒绝维护可重复的组件测试 |
| ABI 与平台 | 控制和状态经 C ABI，图像交给纹理。Rust 与 C 头文件的 `nexdesk_` 导出函数名各 50 个，本次比对名称集合相同 | 名称相同只能验证存在性。补充参数宽度、结构尺寸、对齐、线程、回调注销、帧所有权和旧版 DLL 的集成测试 |
| 存储与日志 | 已有 WAL、跨进程凭据锁、加密记录、代理配置事务和保密日志规范 | 把多表写入、旧凭据清理、历史失败可见性一并纳入校验。只记录阶段、耗时和错误码 |

### 拆分优先看修改原因

| 热点文件 | 约计行数 | 建议的边界 |
| --- | ---: | --- |
| [`crates/nexdesk-media/src/peer.rs`](../crates/nexdesk-media/src/peer.rs) | 3,328 | 测试从约 2,629 行起。将媒体协商、运行时反馈、编解码器选择分开，确保测试仍覆盖整条管线 |
| [`apps/agent/src/desktop_host.rs`](../apps/agent/src/desktop_host.rs) | 1,952 | 测试从约 1,195 行起。保留授权规则集中判断，把等待队列、恢复记录和事件输出分开 |
| [`crates/nexdesk-ffi/src/desktop.rs`](../crates/nexdesk-ffi/src/desktop.rs) | 1,935 | 分离会话驱动、重连预算、首次连接写库、帧发布与 ABI 参数转换 |
| [`crates/nexdesk-ffi/src/file_transfer.rs`](../crates/nexdesk-ffi/src/file_transfer.rs) | 1,692 | 分开规划、执行许可、取消、分块传输、完成结果汇总和历史映射。优先为规划与终态写纯状态测试 |
| [`crates/nexdesk-session/src/native_ice.rs`](../crates/nexdesk-session/src/native_ice.rs) | 1,560 | 测试从约 745 行起，行数中已有大量验证代码。应按协议行为或真实的修改冲突决定是否拆分 |
| [`apps/desktop/lib/transfer/dual_pane_file_browser.dart`](../apps/desktop/lib/transfer/dual_pane_file_browser.dart) | 1,748 | 拆出每一侧目录状态、目标版本、拖放意图和冲突决策，Widget 负责渲染和发起命令 |
| [`apps/desktop/lib/ui/app_shell.dart`](../apps/desktop/lib/ui/app_shell.dart) | 1,511 | 把目标解析、连接复用、配额预留与窗口编排抽离，窗口不再维护一套底层连接状态 |
| [`apps/desktop/lib/lan/session_screen.dart`](../apps/desktop/lib/lan/session_screen.dart)、[`settings/settings_page.dart`](../apps/desktop/lib/settings/settings_page.dart)、[`lan/host_controller.dart`](../apps/desktop/lib/lan/host_controller.dart) | 1,234 / 1,120 / 1,005 | 分别关注输入与视图生命周期、设置分区及校验、子进程协议与事件订阅 |

建议优先重构文件结果与命令生命周期，因为这些位置已经有实际行为证据。纯粹按文件行数机械拆分容易把一个状态机散落到更多位置。先写能描述行为的测试，再移动拥有单一职责的数据和方法。

<a name="docs-check"></a>

### 文档与实现的差距

- [`docs/m4-m5.md:3,7,49`](../docs/m4-m5.md#L3) 仍有早期 WebRTC 统一描述和旧二进制名称。以当前 Cargo 二进制名、实际传输选项与 [`README.md`](../README.md) 为主，历史手册加适用版本。
- [`docs/architecture.md`](../docs/architecture.md) 的图将移动端与桌面主控都画在 FFI 一侧。当前移动的远控入口实际经嵌入式 Web。也应区分已经落地的用户态 Agent 和文档中的可选系统代理，避免误读为已验证登录前、锁屏或所有系统桌面。
- [`docs/audit-followup.md`](../docs/audit-followup.md) 是历史问题快照。例如备份已有 [`apps/signaling/src/store.rs:137`](../apps/signaling/src/store.rs#L137) 的真实临时库测试且本次通过，WAL 已在 [`crates/nexdesk-store/src/lib.rs:214-216`](../crates/nexdesk-store/src/lib.rs#L214-L216) 设置，路由清理也已有守卫和回归测试。应按问题逐条注明已修复版本、仍需验证的平台与验收用例。
- [`docs/engineering-standards.md`](../docs/engineering-standards.md) 的通用命令与 [`.github/workflows/checks.yml`](../.github/workflows/checks.yml) 的发布模式、浏览器 crate 分离和原生动态库条件存在差异。建议提供一份可复现的本地检查表，列出常规、原生集成、交互式硬件、干净打包四组检查。

[返回目录](#contents)

<a name="section-10"></a>

## 10　本次验证记录与适用范围

环境为 Windows x64、Rust 1.96.0 MSVC、Flutter 3.47.0、Dart 3.13.0、Node 24.16。为编译原生与 WASM 依赖，在仓库忽略的 `target` 范围准备了 CMake 3.31.6 和 Zig 0.13.0 工具，使用其 Clang/归档能力，构建过程中还获取了原生 WebRTC 构建依赖。本次没有提交代码，也没有恢复或删除用户原有变动。

| 检查 | 结果 | 应怎样解读 |
| --- | --- | --- |
| Rust 格式与 Clippy | 通过，Clippy 将警告当错误 | 原生发布模式、全目标，浏览器核心另行编译 |
| Rust 发布模式工作区 | **288 通过，0 失败，13 忽略，1 主动过滤** | 含 271 个库或二进制测试、8 个桌面传输集成测试、8 个 UDP 仿真、1 个文档测试 |
| 关闭默认特性的原生子集 | 177 通过，2 忽略。另有 2 个文件集成用例通过 | 与发布模式有重复，不相加 |
| Flutter 格式、分析、默认测试 | 格式检查 161 文件无变化，分析通过，**266 通过，5 跳过** | 默认测试未执行两条真实拖放 |
| Flutter 接 Release 动态库，未启用 Agent 夹具 | 266 通过，5 跳过 | 跳过集合与默认配置有差别，相同数字不代表同一覆盖范围 |
| Flutter 接 Debug 动态库、Agent 和临时数据 | **266 通过，3 跳过，2 失败** | 两项都是拖放验收，见 T1。没有把修过测试副本后的结果混入原版 |
| 原版文件面板单独复跑与对照 | Debug 和 Release 原版均 2/4，对照均 4/4 | 只改变测试副本的持续读取逻辑。未将其当作完整测试套件重跑 |
| Web 与 Pi | Web ESLint、Prettier、TypeScript、Vite 通过。Pi 类型检查通过 | 使用本地已有的 Web 绑定，无真实浏览器端到端或移动端实测 |
| WASM | `nexdesk-browser-core` 的 `wasm32-unknown-unknown` 发布编译通过 | 未生成新的 JS 绑定，未运行完整 Web 发布流程 |
| 追加诊断 | 原生文件 4 个、存储 2 个、Web 事件模拟 1 个，均观察到预期异常 | 这些用例专门断言异常存在，执行成功表示复现成功 |

### 可追溯的关键命令

下面为核心命令和路径。`--offline` 依赖本机已经缓存依赖。Windows 的 C++、编解码库和 WASM 编译器路径按环境准备。

```powershell
# 仓库根目录
cargo fmt --all -- --check
cargo clippy --release --workspace --exclude nexdesk-browser-core --all-targets --offline --locked -- -D warnings
cargo test --offline --release --workspace --exclude nexdesk-browser-core --locked -- --skip true_color_can_switch_without_reconnecting
cargo build --release --offline --locked --target wasm32-unknown-unknown -p nexdesk-browser-core

# apps/desktop
dart format --output=none --set-exit-if-changed lib test test_support
flutter analyze --no-pub
flutter test --no-pub --reporter expanded

# apps/web
npm.cmd run lint
npm.cmd run format
npm.cmd run build -- --outDir ../../target/review-web-dist

# extensions/pi
npm.cmd run check
```

`true_color_can_switch_without_reconnecting` 涉及真实桌面采集和 NVIDIA 4:4:4 硬件路径，本次主动过滤。另 13 个项目标记的忽略项涉及交互桌面、硬件媒体、独立 ICE 和 PTY 等环境。有些平台测试还会根据设备能力选择路径。UDP 仿真涵盖队列增长与恢复、3/5 Mbps 模拟链路、精确重传及文件并行时的输入优先级，不能直接等同于公网与真实中继下的时延表现。

本次未做 macOS、Linux、Android、iOS 真机运行，未测试公网目录、真实 TURN 长稳、GPU 性能曲线、完整签名及分发流程。也没有逐行审计第三方源码。仓库中的 `target/review-*.log`、`target/review-cases`、`target/review-store` 和 [`apps/desktop/build/review`](../apps/desktop/build/review) 是本轮检查生成的临时结果，构建清理后可能消失。[第 12 节](#section-12)保留了测试差异、模拟脚本和脱敏结果，无需依赖这些临时文件。

[返回目录](#contents)

<a name="section-11"></a>

## 11　建议的实施次序与验收标准

| 批次 | 改动范围 | 合并前应能证明的结果 |
| --- | --- | --- |
| 1　恢复可靠检查 | R1 与 T1。核对脚本迁移，保持干净检出可以生成 Web 和组装桌面。修复测试事件订阅并在 CI 启用两个原生拖放用例 | 所有工作流引用存在，两种文件会话真实执行且通过。缺环境时明确报告，关键任务没有悄悄跳过 |
| 2　优先防止误写与状态不一致 | F2 和 S1 可分别提交。F1 先补充超时后刷新和结果待确认，再扩展请求去重 | 导航未确定时不会发往旧目录。持久化中途出错不留下不一致。延迟或重复响应只产生一次预期效果 |
| 3　完善文件任务 | F3、F4、F5。分离单项选择与递归上限，取消可以打断排队，任务结果区别跳过和校验 | 4,097 个兄弟项中单选可用，真正超限仍被拒绝。暂停时能取消后续任务。目标内容、界面和历史逐项吻合 |
| 4　跨端一致性 | C1、C2。规范引擎与凭据能力表、错误码、CLI 选项、全局查看器配额 | Windows、macOS、Linux、Web、移动、CLI 和 Pi 的可用组合与失败文案有测试或明确记录。混合开窗配额可解释 |
| 5　实测后优化 | A1、A2。加入脱敏阶段耗时、单线程调度延迟、文件请求进度及目录容量观测 | 给出可重复基线，确认瓶颈后再调整线程数、队列、磁盘路径或部署拓扑 |

### 新接手工程师的读码顺序

1. 从 [`README.md`](../README.md)、[`Cargo.toml`](../Cargo.toml)、[`apps/desktop/lib/main.dart`](../apps/desktop/lib/main.dart) 与 [`apps/desktop/lib/ui/app_shell.dart`](../apps/desktop/lib/ui/app_shell.dart) 建立产品入口和进程地图。
2. 选一条桌面连接，沿 [`crates/nexdesk-ffi/src/desktop.rs`](../crates/nexdesk-ffi/src/desktop.rs)、[`crates/nexdesk-session/src/lan.rs`](../crates/nexdesk-session/src/lan.rs)、[`apps/agent/src/desktop_session.rs`](../apps/agent/src/desktop_session.rs)、[`apps/agent/src/desktop_host.rs`](../apps/agent/src/desktop_host.rs) 追踪一次握手、拒绝、首帧、断线与回收。
3. 选一次文件拖放，顺着 [`transfer_center.dart`](../apps/desktop/lib/transfer/transfer_center.dart)、[`native_collaboration.dart`](../apps/desktop/lib/lan/native_collaboration.dart)、[`crates/nexdesk-ffi/src/file_transfer.rs`](../crates/nexdesk-ffi/src/file_transfer.rs)、[`apps/agent/src/file_service.rs`](../apps/agent/src/file_service.rs) 进入 [`crates/nexdesk-files/src/transfer.rs`](../crates/nexdesk-files/src/transfer.rs)，再倒查历史与提示。
4. 需要优化延迟时读 [`crates/nexdesk-transport/tests/udp_simulation.rs`](../crates/nexdesk-transport/tests/udp_simulation.rs)，再进入 [`mux.rs`](../crates/nexdesk-transport/src/mux.rs)、反馈与限速实现、[`crates/nexdesk-media/src/peer.rs`](../crates/nexdesk-media/src/peer.rs) 和对应平台渲染。先固定同一台机器、画面、驱动和网络条件。
5. 最后用 [`apps/web/src/protocol.ts`](../apps/web/src/protocol.ts)、[`apps/web/wasm/src/lib.rs`](../apps/web/wasm/src/lib.rs)、[`apps/cli/src/main.rs`](../apps/cli/src/main.rs) 对照桌面。每次协议变更都列出已经适配、需要回退和明确不支持的入口。

**最值得保留的设计习惯**　让真正拥有资源的一层确认结果。被控端确认授权，文件接收端确认落盘，存储事务确认记住或忘记，展示层保留尚未确定的状态。按这个原则修复现有边界，可以在维持当前架构的前提下解决本次发现的大多数问题。

[返回目录](#contents)

<a name="section-12"></a>

## 12　单文件复现材料

本节包含 4 个文件任务测试、2 个 SQLite 故障注入测试、Web 事件模拟、Flutter 拖放对照和脱敏输出。代码与输出摘自 2026 年 12 月 12 日的隔离实验。测试代码只使用临时文件、内存库和合成数据。

> **结果如何解释**　Rust 与 Web 诊断用例断言当前的异常行为，执行通过表示复现成功。修复后应改成断言正确行为。Flutter 对照只用于判断持续读取进程输出的影响，正式测试还需处理订阅清理和异常分发。

| 复查对象 | 观察到的行为 | 材料 |
| --- | --- | --- |
| [F1](#issue-f1) | 第 11 秒创建目录仍成功 | [Rust 文件测试](#experiment-files) |
| [F2](#issue-f2) | 请求进入 A/B 时立即拖放，写入请求指向 A | [Web 事件模拟](#experiment-web) |
| [F3](#issue-f3) | 同级 4,097 项，单选文件失败 | [Rust 文件测试](#experiment-files) |
| [F4](#issue-f4) | 取消排队任务后仍等待暂停任务释放名额 | [Rust 文件测试](#experiment-files) |
| [F5](#issue-f5) | 全跳过时传输 0 字节，状态仍为完成 | [Rust 文件测试](#experiment-files) |
| [S1](#issue-s1) | 密文和近期记录在两个故障点分别失去一致性 | [存储测试](#experiment-store) |
| [T1](#issue-t1) | 两种构建的面板测试从各 2/4 恢复到各 4/4 | [Flutter 对照](#experiment-flutter) |

### 如何复查

只阅读分析可直接查看[脱敏输出](#experiment-output)。如需复现，建议在 `a9c52cd` 的独立副本中进行。先根据[构建文档](build.md)准备原生编译工具、Rust、Flutter、Python 3 及项目依赖。下方的 `git apply` 命令会改变副本中的测试代码，完成后不要把诊断用例作为产品修复提交。

把本文件原样放入该副本的 `docs` 目录。在仓库根目录执行以下 Python 代码，可将本节 4 份代码提取到 `target/repro`。也可以手动复制下方各代码块，按标题里的文件名保存为 UTF-8、LF。提取只写入测试材料，不改动产品代码。

```python
from pathlib import Path
import re

document = Path("docs/project-review-2026-12-13.md").read_text(encoding="utf-8")
folder = Path("target/repro")
folder.mkdir(parents=True, exist_ok=True)
for name in ("01-ffi-tests.patch", "02-store-tests.patch",
             "03-flutter-drain-experiment.patch", "04-web-events.cjs"):
    pattern = r"<!-- file " + re.escape(name) + r" -->\n`{3}\w+\n(.*?)\n`{3}"
    match = re.search(pattern, document, flags=re.S)
    if not match:
        raise ValueError(name)
    (folder / name).write_bytes((match[1] + "\n").encode("utf-8"))
```

### Rust 和 Web 实验

```powershell
# 仅在独立副本中应用诊断用例
$env:CXXFLAGS_x86_64_pc_windows_msvc = '/await:strict'
git apply --check target/repro/01-ffi-tests.patch target/repro/02-store-tests.patch
git apply target/repro/01-ffi-tests.patch target/repro/02-store-tests.patch
cargo test --locked -p nexdesk-ffi --no-default-features --lib review_ -- --nocapture
cargo test --locked -p nexdesk-store --lib review_ -- --nocapture

# Web 使用 apps/web 已安装的 TypeScript 和 React
node target/repro/04-web-events.cjs
```

Web 脚本针对当前组件的 Hook 顺序和按钮文案，适合作为最小机制演示。长期回归建议使用带真实重新渲染的组件测试和可控延迟的会话替身。

### Flutter 原版与对照

在独立 PowerShell 进程中执行，先运行原版，记录结果，再应用第 3 个差异后单独复跑。若已有同一编译配置的二进制，可以直接从环境设置开始。隔离目录只用于测试。

```powershell
$env:CXXFLAGS_x86_64_pc_windows_msvc = '/await:strict'
cargo build --locked --release -p nexdesk-ffi -p nexdesk-agent
$env:NEXDESK_FILE_PANEL_TEST_AGENT = (Resolve-Path 'target/release/twinsill-agent.exe').Path
$core = (Resolve-Path 'target/release/nexdesk_ffi.dll').Path
$env:NEXDESK_DATA_DIR = (New-Item -ItemType Directory -Path (Join-Path 'target' ([guid]::NewGuid().ToString()))).FullName
Push-Location apps/desktop
flutter test --no-pub --reporter expanded "--dart-define=NEXDESK_CORE_LIBRARY=$core" test/file_panel_acceptance_test.dart
Pop-Location
```

```powershell
git apply --check target/repro/03-flutter-drain-experiment.patch
git apply target/repro/03-flutter-drain-experiment.patch
$env:NEXDESK_DATA_DIR = (New-Item -ItemType Directory -Path (Join-Path 'target' ([guid]::NewGuid().ToString()))).FullName
Push-Location apps/desktop
flutter test --no-pub --reporter expanded "--dart-define=NEXDESK_CORE_LIBRARY=$core" test/file_panel_acceptance_test.dart
Pop-Location
```

另做 Debug 原生路径时，构建使用 `--no-default-features` 并移除 `--release`，执行文件和库来自 `target/debug`。本机管道缓冲区大小与调度时序可能影响复现，建议先确认两个变体确实执行，再对照测试输出。

<a name="experiment-files"></a>

### FFI 文件任务诊断

<details>
<summary>展开 01-ffi-tests.patch</summary>

<!-- file 01-ffi-tests.patch -->
```diff
--- a/crates/nexdesk-ffi/src/file_transfer.rs
+++ b/crates/nexdesk-ffi/src/file_transfer.rs
@@ -1689,4 +1689,89 @@
         context.files.clear_finished(false).unwrap();
         assert!(context.files.snapshot().is_empty());
     }
-}
+
+    #[tokio::test]
+    async fn review_one_file_in_large_folder() {
+        let dir = tempfile::tempdir().unwrap();
+        fs::write(dir.path().join(NAME), b"ok").unwrap();
+        for i in 0..MAX_ITEMS { fs::write(dir.path().join(format!("z{i:05}")), b"").unwrap(); }
+        let (context, _rx) = Context::new(None);
+        let (pipe, _peer) = pair(PIPELINE_DEPTH);
+        context.set_test_files(pipe, Capabilities::FILE_WRITE);
+        let now = Instant::now();
+        let id = begin(&context,dir.path(),Direction::Upload).await;
+        let status = tokio::time::timeout(Duration::from_secs(90),async {
+          loop {
+            let s=context.files.snapshot().into_iter().find(|t|t.id==id).unwrap();
+            if s.phase.terminal() || s.phase==Phase::Transferring { break s; }
+            tokio::time::sleep(Duration::from_millis(20)).await;
+          }
+        }).await.unwrap();
+        println!("large folder result {:?} in {:?}",serde_json::to_string(&status),now.elapsed());
+        assert_eq!(status.error, Some(FileError::Limit));
+    }
+
+    #[tokio::test]
+    async fn review_cancel_queued_behind_paused() {
+        let dir=tempfile::tempdir().unwrap();
+        fs::write(dir.path().join(NAME),b"test").unwrap();
+        let (context,_rx) = Context::new(None);
+        let (pipe,_peer) = pair(PIPELINE_DEPTH);
+        context.set_test_files(pipe,Capabilities::FILE_WRITE);
+        let first=begin(&context,dir.path(),Direction::Upload).await;
+        context.files.control(first,Control::Pause).unwrap();
+        wait_phase(&context,first,Phase::Paused).await;
+        let second=begin(&context,dir.path(),Direction::Upload).await;
+        context.files.control(second,Control::Cancel).unwrap();
+        tokio::time::sleep(Duration::from_millis(550)).await;
+        let s=context.files.snapshot().into_iter().find(|t|t.id==second).unwrap();
+        println!("canceled while first paused {:?}",serde_json::to_string(&s));
+        assert!(s.phase==Phase::Queued);
+        context.files.control(first,Control::Cancel).unwrap();
+        wait_phase(&context,second,Phase::Canceled).await;
+    }
+
+    #[tokio::test]
+    async fn review_skip_history() {
+        let local=tempfile::tempdir().unwrap();
+        let remote=tempfile::tempdir().unwrap();
+        fs::write(local.path().join(NAME),b"fresh data").unwrap();
+        fs::write(remote.path().join(NAME),b"old").unwrap();
+        let mut store=TransferStore::default();
+        let root=Root::open(remote.path()).unwrap();
+        let (context,_rx)=Context::new(None);
+        let (pipe,mut peer)=pair(PIPELINE_DEPTH);
+        context.set_test_files(pipe,Capabilities::FILE_WRITE);
+        context.files.set_root(local.path().to_str().unwrap().into()).await.unwrap();
+        let id=context.files.start(context.clone(),TransferSpec { direction:Direction::Upload,source:Default::default(),destination:Default::default(),items:vec![NAME.into()],conflict:Conflict::Skip }).unwrap();
+        let (req_id,request,bytes)=peer.request::<FileRequest>().await;
+        let (response,body)=answer(&root,&mut store,request,&bytes);
+        peer.respond(req_id,&response,body).await;
+        let s=wait_phase(&context,id,Phase::Complete).await;
+        println!("all skipped {:?} remote contents unchanged",serde_json::to_string(&s));
+        assert_eq!((s.bytes,s.size),(0,10));
+        assert_eq!(fs::read(remote.path().join(NAME)).unwrap(),b"old");
+    }
+
+    #[tokio::test(start_paused=true)]
+    async fn review_late_directory() {
+        let (ctx,_rx)=Context::new(None);
+        let (pipe,mut peer)=pair(PIPELINE_DEPTH);
+        ctx.set_test_files(pipe,Capabilities::FILE_WRITE);
+        let copy=ctx.clone();
+        let remote=tempfile::tempdir().unwrap();
+        let root=Root::open(remote.path()).unwrap();
+        let mut store=TransferStore::default();
+        let job=tokio::spawn(async move {
+            copy.files.create_directory(&copy,true,RelativePath(vec!["reports".into()]),Conflict::KeepBoth).await
+        });
+        let (id,req,bytes)=peer.request::<FileRequest>().await;
+        tokio::time::advance(Duration::from_secs(11)).await;
+        assert!(!job.is_finished());
+        let (response,body)=answer(&root,&mut store,req,&bytes);
+        peer.respond(id,&response,body).await;
+        let name=job.await.unwrap().unwrap();
+        println!("11s after RPC began mkdir returned {:?}, present {}",name,remote.path().join("reports").is_dir());
+        assert!(remote.path().join("reports").is_dir());
+    }
+}
```

</details>

<a name="experiment-store"></a>

### SQLite 事务故障注入

<details>
<summary>展开 02-store-tests.patch</summary>

<!-- file 02-store-tests.patch -->
```diff
--- a/crates/nexdesk-store/src/lib.rs
+++ b/crates/nexdesk-store/src/lib.rs
@@ -676,3 +676,38 @@
 fn remote_account(addr: SocketAddr, identity: HostIdentity) -> String {
     format!("remote:{addr}:{identity}")
 }
+
+#[cfg(test)]
+mod review_cases {
+    use super::*;
+    #[test]
+    fn review_changing_recent_fails_after_secret_write() -> Result<(),StoreError>{
+        let store=Store::open_at(Path::new(":memory:"))?;
+        let endpoint:SocketAddr = "127.0.0.1:53980".parse().unwrap();
+        let code=AccessCode::parse(b"Z5Ta9p")?;
+        let identity=HostPairing::enroll(&code)?.identity();
+        store.db.execute_batch("CREATE TRIGGER fail_recent BEFORE INSERT ON lan_recent BEGIN SELECT RAISE(ABORT,'test'); END;")?;
+        assert!(store.connected(endpoint,identity,Some(&code)).is_err());
+        let n:i64=store.db.query_row("SELECT count(*) FROM encrypted_secrets",[],|row|row.get(0))?;
+        println!("failed LAN save leaves {} secret rows and {} recent rows",n,store.recent()?.len());
+        assert_eq!(n,1);
+        assert!(store.recent()?.is_empty());
+        Ok(())
+    }
+    #[test]
+    fn review_id_forget_rollback() -> Result<(),StoreError>{
+        let store=Store::open_at(Path::new(":memory:"))?;
+        let origin:nexdesk_directory::ServerOrigin="https://office.test".parse().unwrap();
+        let id:nexdesk_core::DeviceId="123456789".parse().unwrap();
+        let code=AccessCode::parse(b"Z5Ta9p")?;
+        let identity=HostPairing::enroll(&code)?.identity();
+        store.directory_connected(&origin,&id,identity,Some(&code))?;
+        store.db.execute_batch("CREATE TRIGGER fail_recent BEFORE UPDATE ON id_recent BEGIN SELECT RAISE(ABORT,'test'); END;")?;
+        assert!(store.directory_forget(&origin,&id,false).is_err());
+        let n:i64=store.db.query_row("SELECT count(*) FROM encrypted_secrets",[],|row|row.get(0))?;
+        println!("failed directory forget leaves {} secret rows, remembered {}",n,store.directory_recent()?[0].remembered);
+        assert!(store.directory_recent()?[0].remembered);
+        assert_eq!(n,0);
+        Ok(())
+    }
+}
```

</details>

<a name="experiment-flutter"></a>

### Flutter 子进程事件读取对照

<details>
<summary>展开 03-flutter-drain-experiment.patch</summary>

<!-- file 03-flutter-drain-experiment.patch -->
```diff
--- a/apps/desktop/test/file_panel_acceptance_test.dart
+++ b/apps/desktop/test/file_panel_acceptance_test.dart
@@ -224,6 +224,9 @@
           );
           await process.stdin.flush();
           await event('active');
+          unawaited(() async {
+            while (await events.moveNext()) {}
+          }());
           await _waitFor(() => preview.inspect(id).status == 2);
           if (!videoEnabled) {
             expect(preview.inspect(id).width, 0);
```

</details>

<a name="experiment-web"></a>

### Web 导航与拖放事件模拟

<details>
<summary>展开 04-web-events.cjs</summary>

<!-- file 04-web-events.cjs -->
```javascript
const fs=require("fs");
const {createRequire}=require('module');
const src=require('path').resolve('apps/web/src/files.tsx');
const webRequire=createRequire(src);
const ts=webRequire('typescript');
const {outputText} = ts.transpileModule(fs.readFileSync(src,'utf8'),{compilerOptions:{target:ts.ScriptTarget.ES2022,module:ts.ModuleKind.CommonJS,jsx:ts.JsxEmit.ReactJSX}});
const exportsMock={};
const calls=[];
const path=['A'];
const state=[path,{entries:[{kind:'directory',name:'B',size:0}],next:null}];
let index=0;
const hooks={useCallback:f=>f,useRef:v=>({current:v}),useEffect:()=>{},useState:v=>[state[index++]??v,()=>{}]};
const protocol={Capability:{FileRead:4,FileWrite:8},browserCore:async()=>({FileHash:class {digest(){return []}free(){}}})};
const mockRequire=name=> name=='react'?hooks:name=='./protocol'?protocol:webRequire(name);
new Function('require','exports','window',outputText)(mockRequire,exportsMock,{});
const files={request:async message=>{
 calls.push([message.kind,message.path]);
 if(message.kind==='list')return new Promise(()=>{});
 if(message.kind==='write_open')return {value:{status:{state:'complete'}}};
 throw new Error('unexpected');
}};
const rendered=exportsMock.Files({session:{files,capabilities:12}});
const findOpen=node=>{
 if(!node) return;
 if(node.type==='button'&&node.props.children==='打开')return node;
 for(const child of [node.props?.children].flat(Infinity))if(child?.props){const btn=findOpen(child); if(btn)return btn;}
};
const open=findOpen(rendered);
if(open.props.disabled)throw new Error('already disabled');
open.props.onClick();
rendered.props.onDrop({preventDefault(){},dataTransfer:{files:[new File([], 'demo.txt')]}});
setImmediate(()=>{console.log(JSON.stringify(calls));if(JSON.stringify(calls[1])!==JSON.stringify(['write_open',['A','demo.txt']]))throw new Error('unexpected');});
```

</details>

<a name="experiment-output"></a>

### 脱敏输出

以下摘录保留当次运行的通过数、失败数、异常状态与回调顺序。文件路径已经脱敏，毫秒数仅用于说明本次观测。

```text
Twinsill | a9c52cd | Windows x64 | 2026-12-12
Rust release: {"passed": 288, "failed": 0, "ignored": 13, "measured": 0, "filtered": 1}

cases2
running 4 tests
11s after RPC began mkdir returned Some("reports"), present true
test file_transfer::pipeline_tests::review_late_directory ... ok
all skipped Ok("{\"id\":1,\"direction\":\"upload\",\"label\":\"sample.bin\",\"phase\":\"complete\",\"error\":null,\"bytes\":0,\"size\":10,\"completed\":1,\"items\":1,\"local_directory\":\"<temporary-directory>\",\"elapsed_secs\":0}") remote contents unchanged
test file_transfer::pipeline_tests::review_skip_history ... ok
canceled while first paused Ok("{\"id\":2,\"direction\":\"upload\",\"label\":\"sample.bin\",\"phase\":\"queued\",\"error\":null,\"bytes\":0,\"size\":0,\"completed\":0,\"items\":0,\"local_directory\":\"<temporary-directory>\",\"elapsed_secs\":0}")
test file_transfer::pipeline_tests::review_cancel_queued_behind_paused ... ok
large folder result Ok("{\"id\":1,\"direction\":\"upload\",\"label\":\"sample.bin\",\"phase\":\"failed\",\"error\":\"limit\",\"bytes\":0,\"size\":0,\"completed\":0,\"items\":0,\"local_directory\":\"<temporary-directory>\",\"elapsed_secs\":0}") in 742.7815ms
test file_transfer::pipeline_tests::review_one_file_in_large_folder ... ok

test result: ok. 4 passed; 0 failed; 0 ignored; 0 measured; 25 filtered out; finished in 1.76s

store
running 2 tests
failed LAN save leaves 1 secret rows and 0 recent rows
test review_cases::review_changing_recent_fails_after_secret_write ... ok
failed directory forget leaves 0 secret rows, remembered true
test review_cases::review_id_forget_rollback ... ok

test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 27 filtered out; finished in 0.48s

Web event simulation
[["list",["A","B"]],["write_open",["A","demo.txt"]],["list",["A"]]]

Flutter | file_panel_acceptance_test.dart
debug recheck
Actual: _TextWidgetFinder:<Found 0 widgets with text "已完成 · SHA-256 已校验": []>
Actual: <false>
00:33 +2 -2: Some tests failed.
debug drain
00:13 +4: All tests passed!
release recheck
Actual: _TextWidgetFinder:<Found 0 widgets with text "已完成 · SHA-256 已校验": []>
Actual: <false>
00:30 +2 -2: Some tests failed.
release drain
00:05 +4: All tests passed!
```

[返回目录](#contents) · [返回问题清单](#section-01)
