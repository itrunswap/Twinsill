# Twinsill 桌面端调研 | 文件传输、Mac 授权与远控入口

2026-12-16 · 对照 Twinsill 1.0.3 工作区（基线 `3a842b0`）· Windows 与 macOS

## 建议先定下的三件事

| 截图中的问题 | 建议的用户体验 | 仍须保留的限制 |
|---|---|---|
| 收文件为什么还要设共享目录 | 基本设置只显示一个「文件接收位置」。首次使用即可收件，默认放到系统下载目录下的 `Twinsill` 文件夹 | 允许对方浏览、下载、修改已有文件时，才需要选择可访问范围 |
| 为什么要到设置底部申请 Mac 权限 | 首次启用「允许连接本机」时自动检查，首页引导补齐缺项，全部正常后收起 | macOS 由本机用户授权。拒绝、撤销或换包后仍要有修复入口 |
| 是否要用户选远控档位 | 首页主按钮「远程控制」，旁边保留「文件传输」。设备菜单里可以直接发起仅观看，普通连接不要求选档 | 被控方可只允许观看。会话只能使用实际获准的能力。远程终端另行审批 |

**最值得先改的体验**是让发一个文件的人不必先学会配置共享目录，让接收一个文件的人不必顺带同意对方管理整个下载目录。上述是建议，下面分别列出已核实的产品行为和现有代码。

## 一、成熟产品如何处理

### ToDesk 个人版

| 场景 | 官方资料能确认什么 | Twinsill 可以借鉴什么 |
|---|---|---|
| 从哪里开始 | [设备操作](https://www.todesk.com/helpcenter/solo-259.html)区分远程控制、观看模式、文件传输、终端和协作等动作。[互传文件教程](https://www.todesk.com/news/777.html)还展示了独立传输、远控内互传、拖放和复制粘贴 | 同一项任务可从首页、设备、会话内进入。用户无须在连接前预判所有需求 |
| 默认目录 | [文件传输管理器](https://www.todesk.com/helpcenter/solo-265.html)可记住上次主控端位置或自定义初始目录。[文件中心](https://www.todesk.com/helpcenter/solo-371.html)允许指定本地下载路径或每次选择。上传时可以选择目标设备及文件夹 | 分别处理窗口初始位置、文件保存位置和远端访问范围。普通收件只需看到保存位置 |
| 访问与提醒 | [安全验证](https://www.todesk.com/helpcenter/solo-284.html)和[密码验证](https://www.todesk.com/helpcenter/solo-285.html)分开配置。[被控端文件传输提醒](https://www.todesk.com/helpcenter/solo-269.html)默认开启 | 保留被控侧可见的传输来源、进度、完成位置和停止操作 |
| Mac 第一次使用 | [Mac 使用指南第 2 节](https://www.todesk.com/helpcenter/solo-69.html)和[首次安装 FAQ](https://www.todesk.com/faq/60.html)说明，缺权限时出现「立即设置」，点击缺失项进入相应系统设置，用户授权后按提示重启 | 缺少权限时主动出现，按项目处理，用户拒绝后仍能返回 |

**证据边界**　ToDesk 文件中心这篇帮助注明 Windows 10 64 位、双端 ≥ 4.8.1.0。它不能说明 macOS 的固定接收路径。公开资料也不足以证明只要远控成功就无条件获得文件读写，或默认把整个下载目录开放给来访者。其设备操作文档把远程控制称为全功能连接，未列出「日常远控／完整远控」二选一。

### 开源项目和另一款商用远控

| 产品 | 可核实的实现 | 取舍 |
|---|---|---|
| RustDesk · 开源桌面远控 | [被控端安全设置](https://rustdesk.com/docs/en/self-host/client-configuration/advanced-settings/#access-mode)提供自定义、完整、仅查看，默认自定义。文件传输有独立开关。[权限判定](https://github.com/rustdesk/rustdesk/blob/master/src/server/connection.rs#L2741-L2776)和[文件会话检查](https://github.com/rustdesk/rustdesk/blob/master/src/server/connection.rs#L2961-L2973)分开执行 | 权限预设适合需要集中配置的被控设备。主控端可以直接选任务。被控端禁用文件时应给出明确原因 |
| RustDesk · 首次使用 | [Mac 首页](https://github.com/rustdesk/rustdesk/blob/master/flutter/lib/desktop/pages/desktop_home_page.dart#L473-L496)针对可被控设备先静默检测录屏和辅助功能，缺哪项就展示相应配置卡，用户操作后请求并继续检测。[文件面板](https://github.com/rustdesk/rustdesk/blob/master/flutter/lib/models/file_model.dart#L399-L452)会尝试当前、记忆和主目录等位置 | 借鉴按需引导。文件面板记忆路径不能用来推断获准访问的范围 |
| Apache Guacamole · 开源远程访问网关 | [SFTP 配置](https://guacamole.apache.org/doc/gug/configuring-guacamole.html)将拖入文件未指定目标时的上传目录 `sftp-directory`、浏览器展示根目录 `sftp-root-directory`、禁用上传及禁用下载分别配置 | 直接支持将保存位置、可浏览范围、传输方向分开。网关部署场景和桌面客户端不同，只借鉴概念 |
| LocalSend · 开源文件互传 | [协议第 4 节](https://github.com/localsend/protocol#4-file-transfer-http-aka-upload-api)先协商文件清单，接收方可全部接受、部分接受或拒绝，随后按文件使用接收方发放的凭据上传 | 适合「发一个文件」的流程。接收方可以决定落盘位置，发送方无需先读取对方的目录 |
| AnyDesk · 商用远控 | [文件管理器](https://support.anydesk.com/docs/file-manager-and-file-transfer)可独立打开或在远控会话内启动。[权限配置](https://support.anydesk.com/setting-up-permission-profiles)提供默认、屏幕共享、完整访问等预设，[接受窗口](https://support.anydesk.com/docs/accepting-the-connection)可调整当次权限。[Mac 首次安装](https://support.anydesk.com/security-permissions-on-macos)在设备 ID 附近展示权限状态入口 | 权限预设有使用场景，但普通用户最需要知道本次允许做什么。可在本机识别码旁显示缺项 |

跨产品最有用的共同点是把「现在想做什么」放在入口，把「本机允许别人做什么」交给被控侧。不同产品对文件授权的默认值有差异，不能从按钮位置推断授权规则。

### 专项对照 · 连接前是否要选「仅观看、日常远控、完整远控」

这些名称把两个决策放到了一起。第一个是能否操作对方的键鼠，第二个是能否额外读写文件。有人只想在不接管电脑时取文件，也有人愿意接受远程操作却不希望授予独立文件管理权限。按三档组织会让这两种需求都难以表达。

| 产品 | 实际操作 | 对 Twinsill 的启发 |
|---|---|---|
| ToDesk 个人版 | [双击设备直接远程控制](https://www.todesk.com/helpcenter/solo-259.html)，观看模式在设备侧栏另选。[窗口标签栏](https://www.todesk.com/helpcenter/solo-183.html)右键菜单支持在观看与控制之间切换 | 高频操作直接进入，保留次级观看入口。公开说明未表示这能覆盖对方拒绝控制的决定 |
| 向日葵 | [识别码远协时的权限设置](https://service.oray.com/question/17616.html)允许被控方在悬浮角标中分别管理键鼠、剪贴板同步及剪贴板和拖拽传文件 | 让被控人直接关闭具体操作，降低理解档位的负担 |
| TeamViewer Remote | [访问策略](https://www.teamviewer.com/en-us/global/support/knowledge-base/teamviewer-remote/devices/policy-settings/)包括完整访问、逐项确认、查看和自定义等选项 | 批量管理时可以预设设备权限，个人用户的连接首页无需承载这些策略 |
| RustDesk 桌面端 | [连接页面](https://github.com/rustdesk/rustdesk/blob/master/flutter/lib/desktop/pages/connection_page.dart#L311-L350)按连接、传文件等任务区分。[会话工具栏](https://github.com/rustdesk/rustdesk/blob/master/flutter/lib/desktop/widgets/remote_toolbar.dart#L2595-L2608)在对端版本及键鼠条件允许时切换只看。被控侧另有权限预设 | 工具栏的临时操作与被控端授权可以独立设计 |
| AnyDesk | [接受连接窗口](https://support.anydesk.com/docs/accepting-the-connection)允许被控方在批准之前和会话期间调整授权，也支持改动本次具体权限 | 有人值守时让被控方决定本次范围。高级权限预设无须放在每次连接之前 |
| 微软快速助手 | [被协助方先同意共享屏幕](https://support.microsoft.com/zh-cn/windows/apps/solve-pc-problems-remotely-using-quick-assist)，需要操作时再请求控制，被协助方可以取消控制 | 适合临时技术支持。自己的可信设备若已授予控制，强制每次先看再申请会多一步 |
| Apple 屏幕共享 | [会话期间可以切换到观察或请求控制](https://support.apple.com/zh-cn/guide/mac-help/mh14066/27/mac/27) | 按当前是否获准操作，显示不同动作 |

#### Twinsill 建议交互

1. **发起方**　远程协助首页延续现有一个远控主按钮和独立传文件入口。双击设备直接发起远控。「仅观看」移到设备更多菜单，适合明确不申请键鼠的场景。无需新增日常、完整或自定义档位。
2. **被控方**　需要人工确认时保留「拒绝」「仅允许观看」「允许控制」。已关闭键鼠或系统未授权时，说明原因并只提供可行选项。按既有策略处理可信与无人值守连接。
3. **已获控制后主动停手**　提供「暂停操作／恢复操作」。暂停时释放已按下的键鼠，阻止新的输入。恢复前核对当前授权是否仍有效。
4. **对方只允许观看或已收回控制**　显示「仅观看」，允许请求时提供「申请控制」。对方同意前不发送键鼠。文件与终端按各自权限审批，控制被撤销时立即重算可用操作。

改造前，控制栏把本地主动暂停称为「仅观看」，浮动菜单叫「切换为只读」。第二阶段统一从 `SessionControlState` 读取授权与暂停状态。当前行为见[桌面设计](desktop-design.md)，复测见[远控验收清单](desktop-control-checklist.md)。下文的调研记录保留改造前的基线。

当前真正只读的会话发起「申请控制」后，原生层会关闭原连接并重新请求控制，见 `crates/nexdesk-ffi/src/desktop.rs:1546,1243`。界面应在申请前提示可能短暂中断。后续若要做到被拒绝时保留原有观看画面，需要调整会话协商流程。

**验收要点**　普通远控一步发起。被控方只允许观看时，主控方无法自行恢复控制。已获控制后主动暂停可自行恢复，暂停期间若权限被收回则改为申请控制。申请文件被拒绝不影响当前画面。以上是目标体验，未将其视为当前所有客户端均已实现的行为。

## 二、Twinsill 1.0.3 现在实际怎么走

### 1. 两个路径确实各管一部分

| 使用方式 | 现有行为 | 代码定位 |
|---|---|---|
| 基本设置的文件默认存储路径 | 自定义路径优先。留空时 Windows 读取系统 Downloads 已知文件夹，macOS 读取用户下载目录。取不到才尝试用户主目录下的 Downloads | `apps/desktop/lib/settings/settings_general.dart:139`、`apps/desktop/lib/transfer/local_directories.dart:61`、`apps/desktop/windows/runner/preview_texture.cpp:532`、`apps/desktop/macos/Runner/MainFlutterWindow.swift:1262` |
| 本机主动取回文件 | 双栏文件窗口本地侧及剪贴板文件取回使用本机下载设置，双栏另可指定具体目标 | `apps/desktop/lib/transfer/dual_pane_file_browser.dart:146`、`apps/desktop/lib/session/clipboard_downloads.dart:41` |
| 对方在文件中心选本机快发 | 快发不指定目标子目录。限定共享时落到被控端共享根。全部目录模式优先使用被控端系统下载目录，其次主目录，无可用目标再要求选择。这条路径没有使用被控端自定义下载目录 | `apps/desktop/lib/transfer/transfer_page.dart:249`、`apps/desktop/lib/transfer/transfer_center.dart:382`、`crates/nexdesk-ffi/src/file_transfer.rs:964,1151`、`crates/nexdesk-files/src/root.rs:449` |
| 被控端允许访问的目录 | 新配置为限定共享，初始共享路径为空。为空时不提供文件共享根。「选择目录」仅填入输入框，点击「保存目录」才提交 | `crates/nexdesk-store/src/preferences.rs:113`、`apps/agent/src/receivers.rs:172,381`、`apps/desktop/lib/settings/settings_receiver.dart:302,349` |

假设 Mac 的基本设置选了「项目收件」，共享目录设成「下载」。Windows 从文件中心直接发给 Mac，当前限定共享逻辑会把文件送到「下载」。Mac 主动从 Windows 取回文件时才会用到「项目收件」。这就是同一个人看到两个“收件路径”的原因。

**截图中的风险**　界面填的是整个 `~/Downloads`。若保存生效、系统允许访问且该连接获批文件读写，对方通过文件管理器也能操作其中已有的文件。当前 `FILE_WRITE` 允许查看条目、列目录、改名和删除，弹窗却只概括为「浏览并上传文件」。仅把它改名为「接收文件」会低估真实权限。见 `apps/agent/src/file_service.rs:641,816` 和 `apps/desktop/lib/lan/native_collaboration.dart:14`。

文件访问范围约束的是 Twinsill 的文件服务。若同时允许远程键鼠控制，对方仍能在当前桌面操作 Finder 或资源管理器。只想收文件时，独立传输应保持无画面、无键鼠、无终端。

### 2. 日常和完整的差别只有这两项文件能力

| 内部定义 | 默认请求或上限 | 在产品里承担的作用 |
|---|---|---|
| `viewing` · 1 | 画面，可有系统声音，无键鼠 | 「仅观看」按配置保留声音 |
| `everyday` · 51 | 键鼠控制另开，声音 1、剪贴板 2、分辨率 16、输入已提交文本 32 | 新装主控端默认发起远程控制。实际请求还受已保存配置和剪贴板开关影响 |
| `full` · 63 | 在 51 上增加文件浏览下载 4、上传管理 8 | 新装被控端可审批的普通能力上限。仍需本机会话政策和实际授权，不会自动开放全部目录 |
| 文件会话 · 12 | 文件读 4 和写 8，不请求视频和键鼠 | 独立文件入口。实际获批能力可能更少 |

现有界面没有「日常远控／完整远控」切换器。远程终端需要另行批准。旧文档 `docs/desktop-design.md:153` 将分辨率调整归到完整远控，当前代码中日常远控已包含此项。建议同步文档，并把内部名称改为「默认远控请求」和「可审批普通权限上限」，降低把上限当成已授权的概率。

核对位置为 `apps/desktop/lib/connection/session_permissions.dart:6,31`、`apps/desktop/lib/lan/native_collaboration.dart:11`、`apps/desktop/lib/ui/app_shell.dart:911`、`crates/nexdesk-store/src/preferences.rs:49` 和 `apps/desktop/lib/lan/connection_approval_dialog.dart:52`。

### 3. 上次看到的两个故障要分开处理

| 现象 | 触发条件和证据 | 应给用户的反馈 |
|---|---|---|
| 已经能控制 Mac，菜单「文件传输」却是灰色 | 默认远控未请求文件，且菜单要求拥有读或写。Flutter 的按钮及执行函数都检查权限，原生层只按已授予的文件能力建立附属连接信息 | 可申请时保留可点入口，提示「需要对方允许文件传输」。已明确禁用时显示原因 |
| 独立文件传输失败，被控端没有弹窗 | 限定共享目录未配置或没有可用共享根时，纯文件请求可能在审批前被拒绝。诊断为 `host_file_share_unavailable` | 被控端提示「文件目录不可用，请选择可访问的文件夹」。主控端提示联系对方检查文件接收设置 |
| 审批未通过、政策禁止或实际未获得任何文件权限 | 已进入授权流程仍可能被策略拒绝。审批完成后文件能力为空会记录 `host_file_access_denied`。目前状态 10 将多类失败合并显示 | 区分对方禁用、拒绝、确认超时、目录不可用。远端无需知道对方本机绝对路径 |

界面检查见 `apps/desktop/lib/session/floating_control_menu.dart:203`、`apps/desktop/lib/lan/session_tools.dart:73,343`，原生检查见 `crates/nexdesk-ffi/src/desktop.rs:215,1180`。被控检查见 `apps/agent/src/desktop_session.rs:308–352` 和 `apps/agent/src/desktop_host.rs:504–568`。通用提示在 `apps/desktop/lib/lan/session_status.dart:34`。截图只证明当时界面显示了路径，不能确认当时是否已保存、可访问或最终获批。

被控端已有可复用的审批逻辑。在适用的接入策略下，匹配当前连接且文件权限足够时可以复用。超出范围时，手动审批策略可以另行询问。仅可信设备模式必须尊重已有授权范围。只改按钮颜色或把所有普通连接统一改成 63，都无法正确覆盖上述路径。

### 4. Mac 启动检查和请求授权目前分离

启动时会探测可共享屏幕，录屏未获准时可以直接返回空列表。设置底部按钮才显式调用 Agent 的 `permissions` 命令。该命令分别检查录屏和输入，合并为一个 `available` 返回。用户只缺辅助功能时也可能收到两项都要检查的提示。实际注入键鼠还会检查辅助功能信任状态。

核对位置为 `apps/desktop/lib/lan/host_controller.dart:250,284,801`、`apps/agent/src/main.rs:123–147` 和 `crates/nexdesk-platform/src/macos.rs:153,220`。

## 三、建议的界面和默认行为

### 基本设置只需要一个保存位置

| 页面位置 | 建议文案或操作 |
|---|---|
| 基本设置 → 文件接收位置 | 显示当前有效路径，提供「更改」「打开」「恢复默认」。说明“别人发给你的文件，以及未指定保存位置的下载，都存放在这里。” |
| 安全与授权 → 本机被控权限 | 「允许接收文件」默认可请求，首次按接入策略审批。保留「文件传入／传出时显示桌面提示」，默认开启，可中止 |
| 安全与授权 → 远程文件管理 | 默认折叠并显示「尚未共享文件夹」。首次有人申请管理时，本机可选择文件夹并决定「仅浏览和下载」或「允许修改和删除」。可仅本次，长期共享需显式选择 |
| 远程文件管理 → 高级 | 保留「允许访问当前账号可访问的全部目录」，新装默认关闭，开启前说明影响范围。继续遵守系统文件权限 |
| 被控共享范围 | 保留初始共享显示器和刷新操作，可改名为「屏幕共享」。Mac 权限状态放回首页本机连接区，在设置或诊断中提供复查 |
| 远控中 → 文件传输 | 提供「发送文件」「浏览对方文件」。已获相应授权直接继续，缺少授权且策略允许则发起申请。被拒绝后保留当前远控 |

**默认位置建议**　Windows 和 macOS 都先解析系统实际下载目录，再使用其中的 `Twinsill` 专用文件夹。常见结果分别为 `%USERPROFILE%\Downloads\Twinsill` 和 `~/Downloads/Twinsill`。Windows 用户迁移了下载目录时跟随系统。用户手选路径后直接使用所选位置，不重复追加子目录。默认目录可以在首次接收时创建，失败时引导重新选择。已指定双栏目标文件夹、另存为等操作尊重当次选择。

### 两个实际操作示例

**Windows 给 Mac 发一个 HTML 文件**

1. Windows 选择文件和 Mac，点击发送。若当次需要审批，Mac 显示「这台电脑想发送 1 个文件」并展示文件名、大小和保存位置，提供「拒绝」「另存到…」「接收」。
2. 接收后由 Mac 将文件写入接收位置，重名默认保留两份。双方都看得到进度，Mac 完成后可打开所在文件夹。
3. 这次许可只覆盖已接受的文件。发送方不能通过该许可列出、下载、覆盖、改名或删除原有文件。不能把现有 `FILE_WRITE` 直接当成这种权限。

**远控中需要从 Mac 取回一个文件**

1. Windows 点击「文件传输 → 浏览对方文件」。若已有有效读取权限，直接打开双栏。否则在策略允许时申请。
2. Mac 用户可仅共享选定文件夹。审批时明确显示访问者、范围和允许的操作。下载文件仅请求读，只有确需修改时才申请更高权限。
3. 拒绝或超时仅结束本次文件申请。主动撤销文件授权时同步停止相关操作，防止旧会话继续使用失效范围。独立文件会话和远控的关闭互不干扰，同时保留本机可见的活动提示。

### Mac 第一次打开应该自动到哪一步

[Apple 隐私设计指南](https://developer.apple.com/design/human-interface-guidelines/privacy/)建议在功能需要时请求权限。建议第一次打开就检查状态。如果产品默认开启被控，首页直接展示「让别人连接这台 Mac」引导和「稍后设置」。如果用户仅主控别的电脑或只传文件，可跳过录屏和辅助功能请求。

| 实际状态 | 首页应该怎么显示 | 操作 |
|---|---|---|
| 缺录屏 | 无法共享这台 Mac 的画面 | 「设置录屏」触发系统请求，必要时打开[录屏与系统录音](https://support.apple.com/zh-cn/guide/mac-help/mchld6aa7d23/mac) |
| 录屏可用，缺辅助功能 | 可以观看，暂时无法操作键鼠 | 「开启键鼠控制」引导至[辅助功能](https://support.apple.com/zh-cn/guide/mac-help/mh43185/mac)，允许先仅观看 |
| 两项都可用 | 收起权限卡，连接就绪状态仍按实际服务和网络显示 | 设置或诊断里保留「检查系统权限」 |
| 已拒绝、被撤销或换包后失效 | 只显示失效的项目及影响 | 返回应用时重新检测实际被控进程，必要时提示重新启动。避免反复弹窗 |
| 文件目录不可访问 | 「无法保存到所选文件夹」 | 就地选择目录或按系统提示授权文件访问，避免引导用户重置录屏 |

系统是否弹窗、是否要手动打开开关或重启，受系统和已有授权状态影响。[Apple 的 ScreenCaptureKit 示例](https://developer.apple.com/documentation/screencapturekit/capturing-screen-content-in-macos)明确包含授权后重启的流程。[文件与文件夹访问](https://support.apple.com/zh-cn/guide/security/secddd1d86a6/web)还可能限制下载、桌面、文稿等位置。不要承诺一次点击就能全部生效，也无需给普通收件默认索要完全磁盘访问权限。

## 四、落地顺序与验收

| 顺序 | 建议改动 | 验收条件 |
|---|---|---|
| 1 · 先解决失败无从判断 | 同时改主控菜单、原生连接和错误分类。复用匹配的有效授权，缺授权时走允许的独立文件申请。共享路径未保存或失效时提供本地提示 | 普通远控连接后可以发起文件请求。缺目录、拒绝、超时、禁用各有反馈。仅可信模式不会弹出越权确认。文件失败不影响画面 |
| 2 · 收文件无需提前配置共享 | 从接收端解析统一保存位置，新增只接收指定文件的能力和操作校验。老版本不支持时明确提示升级或经双方授权走原有文件管理 | Windows ↔ Mac、Windows ↔ Windows 新装均能在许可后收件。验证自定义路径、系统目录迁移、重名、断点续传、目录不可写。仅收件连接无法浏览、改名、删除或写出指定范围 |
| 3 · 整理 Mac 引导和设置 | 拆分录屏与输入反馈，按缺项引导。收起多余选择器，更新预设说明和审批文案 | 首装、只做主控、仅文件、仅观看、拒绝、重新授权、撤销、替换安装包分别验收。权限齐全后首页无常驻申请按钮 |

**升级约束**　保留已有下载路径、明确设置的共享目录、禁用策略和可信授权范围。原共享路径为空的设备不得自动共享下载目录。已显式选择全部目录的设备保留原选择并突出提醒。修改接收位置不自动改变共享范围，已开始的任务不悄悄切换目录。老客户端无法表示“仅接收”时，不静默改用允许删除的写权限。

**本次验证**　在 Windows 工作区运行 `cargo test --offline --locked -p nexdesk-agent -p nexdesk-ffi companion`，5 项通过。覆盖授权匹配、超范围手动审批、策略变更撤权、文件与远控独立生命周期及原生层只使用已授予的文件权限。该测试没有覆盖 Mac 系统弹窗或 Windows 到 Mac 的现场操作。竞品结论基于公开官方资料和开源代码，未做竞品真机抓包或全版本实测。以上建议未改变当前程序行为。
