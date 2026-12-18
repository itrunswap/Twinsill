# 邻窗 Twinsill 功能盘点与产品调研

2026-12-16 · Windows 工作区 · main 基线 `3a842b0`，含本地未提交改动 · 面向 Windows、Mac 双向远控和自托管用户

[打开可筛选的 58 行清单](twinsill-feature-matrix-2026-12-16.html) · [原始 54 项需求](features.md) · [项目验收目标](roadmap.md) · [1.0.3 测试包说明](releases/1.0.3.md)

## 结论与取舍

**如果下一个版本主要给 Windows 和 Mac 用户使用，先解决画面拖放与粘贴、覆盖升级后权限自检、连接失败时说清卡在哪一步。** 这三项直接影响「连上以后能不能做完事」。新功能优先选临时协助邀请、同机双屏概览和远程指示笔。已有设备管理和屏幕墙适合继续做深。驱动类功能先做原型，暂不承诺多平台同时上线。

**如果同时发布 Web 和手机主控，应先处理认证、传输引擎、文件授权三个兼容问题。** 否则，同一台电脑在桌面端能连，换到手机或网页仍可能在输入、协商、授权三个不同阶段遇到障碍。只发桌面时，可先把这些端的支持范围写清楚，独立安排修复。

### 如何读这次盘点

| 核对结果 | 数量 | 判定方式 |
| --- | ---: | --- |
| 有实现 | 22 | 找到主要调用路径或对应测试，保留平台验收 |
| 受限 | 16 | 在特定系统、模式或功能范围内成立 |
| 待实测 | 12 | 关键结果取决于实机、网络、硬件或生命周期 |
| 存在断点 | 4 | 上下游代码对同一动作的要求不一致，见 CON-05、FS-03、WEB-01、WEB-02 |
| 仅预告 | 4 | 另列的界面预告，不在上述 54 行内 |

每条按主要发现归到一类。CON-05 和 WEB-01 共享一部分原因，不能把行数直接当成缺陷数或完成率。屏幕墙、升级和团队运维等额外场景也单独检查。下文把代码可证、需复现、产品建议分开。基线含本地改动，无法由同一个版本号推断某一台电脑安装包的功能。

## 一、界面里明确写了「即将支持」的有哪些

在桌面端找到 **6 处禁用入口，去重后 4 项**。[连接设置](../apps/desktop/lib/settings/settings_page.dart#L333)和[会话安全详情](../apps/desktop/lib/session/session_security_popover.dart#L157)各三处。[设置开关](../apps/desktop/lib/settings/settings_page.dart#L1200)和[会话开关](../apps/desktop/lib/session/session_security_popover.dart#L206)均禁用了交互。[设置测试](../apps/desktop/test/workspace_redesign_test.dart#L1182)及[悬浮菜单测试](../apps/desktop/test/floating_session_menu_test.dart#L384)也覆盖了禁用行为。没有找到可据以承诺的上线日期。

| 能力 | 设置 → 连接设置 | 会话 → 安全 → 隐私与安全详情 | 当前容易混淆的功能 | 满足什么才可开放 |
| --- | :---: | :---: | --- | --- |
| 隐私屏 | 有 | 有 | 断开后锁屏、仅观看 | 被控人明确授权，主控仍能看画面，被控人知道已生效且能本机退出，异常也能恢复 |
| 关闭被控显示器 | — | 有 | 防休眠、软件遮挡 | 真实设备支持关闭输出且仍可采集，拔线、唤醒、故障后能恢复，失败不显示已保护 |
| 虚拟屏幕 | 有 | 有 | 切换已有显示器、改物理分辨率 | 能创建独立屏、正确定位鼠标、回收屏并恢复窗口布局，处理热插拔和并发 |
| 被控静音运行 | 有 | — | 主控端把播放音量调到零 | 被控扬声器静音时主控仍能听见，耳机切换、断开和重启都不破坏用户原来的输出选择 |

**界面建议** 未排期项目移到「关于 → 功能计划」，减少日常操作区的灰色开关。有开发计划但设备不符合条件的项目才留在相关菜单，写明「需 Windows 安装版」「当前显示器不支持」等具体原因。隐私屏与关闭显示器可以合并到「保护本机画面」一组，但分别显示实际生效状态。

**工程顺序** 先分别验证音频路由和显示环境恢复，再选择 Windows 单虚拟屏原型。软件遮挡、物理息屏、创建新屏要分别验收。Windows 可评估[微软间接显示驱动模型](https://learn.microsoft.com/en-us/windows-hardware/drivers/display/indirect-display-driver-model-overview)，同时估算驱动签名、安装、卸载与兼容成本。macOS 单独评估公开接口与发行限制。若开启保护失败，应通知双方，允许立即暂停或结束会话。

## 二、四个需要优先处理的使用问题

### 1. 桌面连接只填一次密码，其他主控仍可能拒绝同一密码

桌面[输入策略](../apps/desktop/lib/connection/password_policy.dart#L14)允许 6 至 24 位可见 ASCII，不含空格。[连接实现](../crates/nexdesk-session/src/lan.rs#L613)和[配对实现](../crates/nexdesk-session/src/pairing.rs#L779)已有自动匹配路径。被控端仍决定接受哪类凭据。

- **网页和手机**　[页面校验](../apps/web/src/main.tsx#L371)仍限六位字母数字。[WASM 配对](../apps/web/wasm/src/lib.rs#L27)仍从 `AccessCode::parse` 进入旧临时码流程。即使某个安全密码恰好只有六位，也不能仅凭输入框放行判定可连。[移动端](../apps/desktop/lib/mobile/mobile_home.dart#L52)加载 HTTPS 网页，结果取决于实际部署的 Web 版本。
- **终端和 Pi**　[CLI 参数解析](../apps/cli/src/main.rs#L174)与[Pi 扩展](../extensions/pi/index.ts#L337)也有六位限制。CLI 后续可进入共享的连接实现，不能把 Web 的全部限制照搬到 CLI。
- **修复建议**　统一输入契约与配对版本，保留被控策略、身份绑定、撤权、错误限速和旧端提示。终端改用非回显输入。同步修订 CON-03、CON-05 的旧表述，区分临时码生成规则与连接密码输入范围。新配对扩展发布前单独审查，拒绝失败后静默改用更宽松策略。

### 2. 直连或中继成功，与两端使用同一种引擎是两件事

[默认配置](../crates/nexdesk-core/src/lib.rs#L33)中 Windows、macOS 优先 Native UDP，Linux 默认 WebRTC。[设置](../apps/desktop/lib/settings/settings_page.dart#L746)与[接收端检查](../apps/agent/src/desktop_session.rs#L256)表明只允许指定引擎时会拒绝不匹配的请求。浏览器使用 WebRTC。ICE 负责在当前传输方案内寻找可用路径。即使看到 `ice_selected`，后面的采集、编码、首帧送达和输入授权也仍可能失败。

建议把[已有错误分型](../apps/desktop/lib/lan/session_status.dart#L45)前移到连接页。先说明「当前被控端只允许 Native UDP，浏览器需要 WebRTC」，再提供被控端操作指引。后续可增加双方均允许的「自动兼容」，保留强制模式。仅显式不兼容或可恢复的媒体失败进入有限重试，拒绝、密码错误、身份异常、取消均停止。局域网连接保持离线，不自动改走公网。

### 3. 桌面远控内发文件，有四条名字相似的路径

| 用户动作 | 当前代码路径 | 判断 |
| --- | --- | --- |
| 文件中心选设备发送、悬浮菜单「发送文件」 | [菜单](../apps/desktop/lib/lan/session_tools.dart#L348)进入文件中心，接收端有[独立收件能力](../apps/agent/src/desktop_session.rs#L332) | 可申请投递，无需授予浏览全部目录 |
| 「浏览对方文件」、双栏窗口内拖放粘贴 | [独立连接](../crates/nexdesk-ffi/src/desktop.rs#L228)和[双栏文件管理](../apps/desktop/lib/transfer/dual_pane_file_browser.dart#L987) | 由被控端单独授予访问范围 |
| 直接拖文件到视频画面、复制本地文件后向画面粘贴 | [粘贴入口](../apps/desktop/lib/session/session_file_overlay.dart#L74)、[上传及放下区域](../apps/desktop/lib/session/session_file_overlay.dart#L259)先检查视频会话的文件写入能力 | 常规桌面托管会话可能无法进入独立申请，表现为无响应或要求去文件中心 |
| 远控内取回对方剪贴板里的文件 | [反向取回](../apps/desktop/lib/lan/session_tools.dart#L249)需要读取权限 | 必须另外验证来源和允许范围，文本同步无法替代文件授权 |

具体原因是[桌面默认申请值 51](../apps/desktop/lib/connection/session_permissions.dart#L10)包含声音、剪贴板、分辨率、文本，不含文件读写。更关键的是[托管被控端](../apps/agent/src/desktop_host/file_access.rs#L136)只在非视频会话提供文件管理，随后[取请求和可用能力交集](../apps/agent/src/desktop_session.rs#L347)。单改默认值或移除界面校验都不够。独立程序带固定共享目录有例外，[固定共享测试](../apps/agent/tests/desktop_transport.rs#L862)通过也不能证明桌面托管场景可用。

**建议统一用户动作，继续分开授权。** 用户拖入或粘贴后，先展示设备名、项目数、大小、接收位置和冲突策略。默认走收件申请，目标由被控端确定。若已有有效的独立目录授权，可选「发到当前目录」。开始传输前复核设备、会话代次、剪贴板和目标授权。切换标签、撤权或内容变化后停止旧动作。反向取回需被控端明确同意和主控选择保存位置。禁止因一次收件让对方获得目录浏览、修改或删除权。

### 4. Web 文件面板与桌面被控端的会话模型未对齐

[网页权限选项](../apps/web/src/connection-permissions.tsx#L19)仍有「仅观看、日常远控、完整远控、自定义」，完整选项含文件读写。[网页协议](../apps/web/src/protocol.ts#L561)随视频会话申请，[文件入口](../apps/web/src/main.tsx#L803)依据实际授权出现。桌面托管端会按上文规则排除视频文件权限。因此，即使改选完整远控，仍可能看不到文件入口。此结论来自调用链，实际部署版本要复测。

建议网页首屏只保留「连接」，接通后提供「发送文件」「浏览对方文件」两个独立动作。服务端不支持时写明原因。旧偏好迁移只能保留已有意图，不能自动扩大授权。手机共用网页逻辑，再补原生文件选择、取消与切后台恢复。视频继续时拒绝文件请求，两个会话应互不影响。

## 三、现有功能还可以补到哪一步

| 场景 | 已有基础与边界 | 下一步建议 |
| --- | --- | --- |
| Windows ↔ macOS | [键盘与输入法](../apps/desktop/lib/lan/remote_local_ime.dart)、[Mac 按键处理](../crates/nexdesk-platform/src/macos_keyboard.rs)、[指针回归用例](../apps/desktop/test/cursor_sync_test.dart)已有。系统输入源与网页按键计数并不总是一一对应 | 保留 Caps Lock 物理键和单独切换输入源的动作。补左右修饰键、组合键、中文候选、缩放后点选和打字后指针恢复实机用例 |
| 声音、摄像头、麦克风 | [安全详情](../apps/desktop/lib/session/session_security_popover.dart#L178)列出外设。[平台探测](../crates/nexdesk-platform/src/remote_devices.rs#L14)只读名称，不开启音视频流。已有远端系统声音 | 先写清「设备信息」。将来分开评估双向通话、麦克风重定向、相机共享。三者分别获同意，始终有状态和停止入口 |
| 文件管理与删除 | [访问策略](../apps/desktop/lib/settings/settings_receiver.dart#L309)区分每次询问、限定目录和系统允许访问的目录。旧限制目录为空时还要防止意外扩大范围。[双栏删除](../apps/desktop/lib/transfer/dual_pane_file_browser.dart#L852)有永久删除确认 | 远端面板常驻设备名、当前范围和可操作权限。优先在受支持卷使用回收站，永久删除时单独提示数量和影响。接收保存位置与浏览授权保持分离 |
| 剪贴板与大文件 | [设置](../apps/desktop/lib/settings/settings_page.dart#L350)说明文本至多 1 MiB，Win/Mac 图片按需至多 8 MiB。[传输中心](../apps/desktop/lib/transfer/transfer_center.dart#L151)有批次和并发限制，发送并发值为 3。[重试](../apps/desktop/lib/transfer/transfer_center.dart#L796)与[历史记录](../crates/nexdesk-store/src/transfer_history.rs)已有 | 先提示超限原因并引导改用文件发送。增加限速和「远控优先」。跨重启只恢复待确认清单，重新校验来源、目的、身份和授权后继续 |
| 画质与多屏 | 有真彩、极速刷新、静帧补偿、选屏及[分辨率确认回退](../apps/agent/src/resolution.rs#L9)。[设置](../apps/desktop/lib/settings/settings_page.dart#L315)有 160 Hz，[会话默认选项](../apps/desktop/lib/session/session_display_menu.dart#L295)没有固定列出 160，可补当前值。360 Hz 说明不等于可选档或实测帧率 | 共用配置数据，显示「设定上限、采集、解码、显示」各自可得数值。同机双屏先试缩略概览加单屏操作，再评估两窗同时高清 |
| 多设备屏幕墙 | [墙控制器](../apps/desktop/lib/wall/wall_controller.dart#L28)有 16 路上限和[同步控制](../apps/desktop/lib/wall/sync_popover.dart#L32)。[缩略档](../apps/desktop/lib/wall/wall_session.dart#L39)请求 HD、10 FPS、3 Mbps 上限，不能据此保证 16 路同时流畅 | 保存布局、设备分组轮播、失联高亮、点击接管。批量输入前显示准确设备范围，失焦后停止。分别测 4、9、16 路资源和带宽 |
| 登录后接收与重启 | [Windows 启动](../apps/desktop/windows/runner/flutter_window.cpp#L26)、[Mac 启动](../apps/desktop/macos/Runner/MainFlutterWindow.swift#L887)和[后台策略](m6-m7.md#L14)支持用户会话场景。已有电源操作。没找到全平台登录前接收和重启续接闭环 | 先做「等待设备重新上线」，登录后核对目标并重新申请。明确便携与安装版差别。系统级受管服务另立项 |
| Linux | [输入](../crates/nexdesk-platform/src/linux.rs#L60)与[显示模式](../crates/nexdesk-platform/src/display_linux.rs#L26)对 Wayland 有限制 | 分列 X11、GNOME Wayland、KDE Wayland。评估 [ScreenCast](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.ScreenCast.html) 和 [RemoteDesktop](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.RemoteDesktop.html) 的系统授权流程，逐项实测选屏、输入和重连 |
| 手机和平板 | [当前定位](m6-m7.md#L5)为移动主控，复用 Web。未发现完整手机被控产品 | 先补平板键盘、触控拖拽、端侧分享文件、Wi-Fi 与蜂窝切换。手机共享屏幕与手机被控分开承诺 |
| 诊断和自托管 | 已有[服务入口](../apps/signaling/src/main.rs#L303)、[服务指标](../apps/signaling/src/metrics.rs#L100)、[媒体诊断](../apps/desktop/lib/lan/media_diagnostics.dart#L158)及[本机反馈导出](../apps/desktop/lib/settings/feedback_page.dart#L206)。未见统一团队审计后台 | 将一条会话的认证、审批、网络、首帧、输入、文件结果串起来。先提供本机脱敏报告和自托管健康检查，再做可选团队汇总 |
| 安装和升级 | [构建指引](build.md)已有打包与签名路径。[1.0.3 测试说明](releases/1.0.3.md#L29)列出 Windows 安装程序未签名、Mac 临时签名及未公证、Android 预览签名可能变化和 iOS 需签名。[打包流程](../.github/workflows/package-release.yml#L304)可定位移动构建 | 发行渠道固定签名和版本标识。关于页同时显示主程序、接收程序、架构、构建号与更新渠道。先做版本检查、校验和回滚演练，再考虑自动更新 |

**结合此前 Mac 换包测试**，建议升级前检查旧接收进程，升级后用[真实接收端权限探测](../apps/desktop/lib/lan/host_permissions.dart#L75)分别显示能否读取屏幕、能否控制键鼠。发现不一致才引导重新授权，保留身份、历史及目录限制。代码签名要求会影响系统如何识别应用身份，但不能仅从系统开关或一次哈希变化认定根因。参考 [Apple TN3127](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements) 与 [Android 应用签名说明](https://developer.android.com/studio/publish/app-signing)。

## 四、市场产品与开源项目如何处理这些问题

取样覆盖五款商业产品和六个开源项目。对照依据为官方功能页、帮助中心、项目仓库和文档。本次没有购买商业套餐或在同一网络下实测速度。不同版本、地区、授权及平台可用性会变化，厂商宣传参数不用作邻窗验收值。

### 商业产品

| 产品及资料 | 值得借鉴的设计 | 在邻窗中的取舍 |
| --- | --- | --- |
| ToDesk · [文件传输](https://www.todesk.com/special_highspeedfiletransmission.html) · [隐私保护](https://www.todesk.com/special_privacyprotection.html) · [虚拟屏要求](https://www.todesk.com/helpcenter/solo-231.html) · [功能与套餐](https://www.todesk.com/pricing.html?product=remote&type=individual) | 用户可从拖放、复制粘贴或文件管理进入传输。隐私遮挡、关闭物理屏与虚拟屏有不同用途。另有多人批注和二次验证等分层能力 | 先统一传输反馈和目标选择。不要由对方能看到根目录推导出拥有所有读写权，也不能把特定套餐的能力视为跨端标配 |
| AnyDesk · [文件管理](https://support.anydesk.com/docs/file-manager-and-file-transfer) · [隐私](https://support.anydesk.com/docs/screen-privacy) · [重启](https://support.anydesk.com/docs/remote-restart) · [便携与安装](https://support.anydesk.com/portable-vs-installed) · [唤醒](https://support.anydesk.com/docs/wake-on-lan) | 独立文件会话和远控中的文件工具可并存。隐私有权限条件。重启后重新连接有发起方限制。远程唤醒依赖硬件与可达的同网设备等条件 | 与现有独立文件会话最契合。设备离线时区分等待上线、条件满足时唤醒、完全不可达。便携版不承诺安装版能力 |
| TeamViewer · [有人值守协助](https://www.teamviewer.com/en-us/global/support/knowledge-base/teamviewer-remote/remote-control/provide-attended-remote-support/?language-switched=true) · [QuickSupport](https://www.teamviewer.com/en/solutions/use-cases/quicksupport/) · [录制策略](https://www.teamviewer.com/en/global/support/knowledge-base/teamviewer-remote/devices/session-recording-policies/) · [工具栏](https://www.teamviewer.com/en/global/support/knowledge-base/teamviewer-remote/remote-control/remote-session-toolbar/) | 协助人发链接或会话码，受助方加入并确认。会话录制可与组织策略结合，打印等功能有平台和驱动门槛 | 为临时帮助家人、客户设计一次性邀请。先做指示笔、文字沟通和结束摘要。录制须告知、可停、可清理，打印排后 |
| 向日葵 · [屏幕墙](https://sunlogin.oray.com/product/feature/screen-wall?ici=bar) · [安全管理](https://sunlogin.oray.com/product/security) | 从多屏查看延伸到分组、轮播、状态告警和从异常设备进入远控 | 邻窗已有多路画面和接管。先做断线、画面停滞等会话级告警，再评估是否需要采集主机资源和团队通知 |
| Parsec · [隐私模式](https://support.parsec.app/hc/en-us/articles/32361381211284-Privacy-Mode) · [虚拟显示器](https://support.parsec.app/hc/en-us/articles/32381733729044-Multiple-Monitors-and-Virtual-Displays) | 隐私模式涉及订阅、显示驱动、物理屏与虚拟屏切换、最后一位用户离开后的处理。不同平台恢复行为有差异 | 先证明最坏情况下能恢复本机显示，才开放开关。多屏、无头主机和防旁观要分别定义用户故事 |

### 开源对照

| 项目及资料 | 值得借鉴的设计 | 适用边界与动作 |
| --- | --- | --- |
| CrossDesk · [开发分支用户指南](https://github.com/kunkundi/crossdesk/blob/dev/docs/USER_GUIDE_EN.md) · [版本记录](https://github.com/kunkundi/crossdesk/releases) | 文件复制可先同步清单，粘贴后才传内容。针对 Explorer、Finder 等可识别目标处理拖放 | 优先参考交互。邻窗第一版可保留本地清单，用户确认才发送必要元数据。无法确认目标文件夹时退回收件预览，禁止猜路径 |
| RustDesk · [客户端源码](https://github.com/rustdesk/rustdesk/blob/master/src/client.rs) · [高级选项](https://rustdesk.com/docs/en/self-host/client-configuration/advanced-settings/) | 剪贴板、文件、录制、隐私等能力可单独配置。[共享地址簿](https://rustdesk.com/docs/en/self-host/rustdesk-server-pro/address-book/)、[审计](https://rustdesk.com/docs/en/self-host/rustdesk-server-pro/audit-logs/)、[OIDC](https://rustdesk.com/docs/en/self-host/rustdesk-server-pro/oidc/) 属于 Server Pro 文档范围 | 借鉴功能拆分，明确区分开源客户端与商业服务能力。个人版保留本地使用，企业身份和权限作为可选自托管模块 |
| Apache Guacamole · [浏览器使用和分享](https://guacamole.apache.org/doc/gug/using-guacamole.html) · [录制回放](https://guacamole.apache.org/doc/gug/recording-playback.html) | 管理员可配置会话分享规则，分享随连接生命周期结束。回放可由扩展提供 | 借鉴可撤销分享和短期权限。网关架构与邻窗点对点模式不同，不应为了做回放默认让信令服务处理画面 |
| MeshCentral · [项目说明](https://github.com/Ylianst/MeshCentral) · [项目文档](https://ylianst.github.io/MeshCentral/) | 通过 Web 管理受管设备，分别提供桌面、终端和文件操作 | 以设备为中心展示在线、版本、允许动作和最近结果。远程终端保持单独批准，先解决自托管管理员的可见性 |
| Sunshine 与 Moonlight · [音频配置](https://docs.lizardbyte.dev/projects/sunshine/master/md_docs_2configuration.html?lng=en-US) · [延迟说明](https://github.com/moonlight-stream/moonlight-docs/wiki/Frequently-Asked-Questions) | 前者说明虚拟音频输出如何配合主机静音，后者拆分网络、解码和显示耗时 | 音频做设备切换与恢复验证。诊断页用分段耗时定位瓶颈，测不到的项显示「暂不可测」，RTT 单独显示 |

以上只借鉴公开交互与架构选择。若以后复用代码或驱动，需要按具体版本核对许可、分发和签名条件。

## 五、建议开发顺序与最小交付范围

优先级依据是复现影响、常用程度、能否复用现有实现和失效后的恢复成本。没有后台使用频次数据，以此前 Windows 与 Mac 互控、传文件和自托管场景为主要假设。小、中、大表示改动面，分别以单端、跨端协作、系统或服务基础设施为主，不能直接换算为工期。

### 先修复现有路径

| 顺序 | 范围 | 建议第一版 | 验收条件 |
| --- | --- | --- | --- |
| A1 · 桌面优先 | 文件拖入与粘贴 · 中 | 复用独立收件，统一确认卡、进度、取消和历史。远端文件夹识别放到后续 | 同一文件通过文件中心、悬浮菜单、拖入和粘贴送达同一台电脑，内容一致。拒收后远控继续，目录仍未开放 |
| A2 · 发布前 | 升级与可诊断性 · 中 | 渠道和构建号贯通两端与接收程序，区分旧进程、系统拒绝、检测失败、引擎不同、首帧超时 | 覆盖升级与回滚不丢身份和限制，普通用户能根据提示自行定位下一步，无需先删配置 |
| A3 · 跨端发布前 | 认证和传输兼容 · 大 | 让 Web、WASM、手机、CLI、Pi 使用同一输入规则和配对版本。引擎先做明确提示，再评估可选自动协商 | 允许的凭据可用，拒绝策略一致，旧端报兼容问题，取消不重试，LAN 不找公网 |
| A4 · Web 文件开放前 | 网页独立收件与管理 · 大 | 去除旧预设，先做收件，再做浏览。扩展测试到托管桌面，保留固定共享兼容 | 只收件、只读、可管理、拒绝、撤权都可验证。浏览与视频互不连带授予或中断 |
| A5 · 日常体验 | 一致性和性能 · 小到中 | 清理灰色入口，统一帧率列表、权限说明和不可用原因，建立大文件并发时的输入与音频基线 | 不出现无法解释的禁用项，实际帧率和上限可区分，传输负载影响可量化 |

如果宣传「直接拖到远控画面即可传文件」，把清单里的 FS-03 从日常优化提到发布前解决。若只发桌面且暂不承诺网页互通，可按 A1、A2、A5 交付，网页相关问题保持明确的支持说明。

### 值得新增的功能

下表为建议，部分已有基础，但本轮未发现完整交付链路。阶段 B 优先选两至三项验证需求，阶段 C 需平台或组织能力。不要一次把所有入口堆到悬浮菜单里。

| 阶段 | 功能与受益场景 | 首次交付及边界 | 成本 |
| --- | --- | --- | :---: |
| B1 | 一次性协助邀请，给家人或客户排障 | [现有复制邀请](../apps/desktop/lib/devices/devices_page.dart#L521)会复制目标及适用的临时密码。增加可撤销、限时、单次使用的会话码或链接，对方确认后加入。链接不含长期密码，过期明确提示 | 中 |
| B2 | 会话指示笔与文字沟通 | 先做仅临时显示的指点、箭头和简短消息，支持只看时指导对方操作。标注与真实点击独立，切屏即清除。后续再评估完整白板和语音 | 中 |
| B3 | 同一台电脑的双屏预览 | 同时看一张主画面和授权的低频缩略图，单击交换。禁止采集未授权屏幕。热拔插或屏幕变更时重算坐标，设备不足退回单屏 | 中到大 |
| B4 | 文件效率与保护 | 当前目录收藏、最近目标、已传项目检索、失败项单独重试、可选限速、支持卷优先回收站。跨设备同名收藏须绑定目标身份 | 中 |
| B5 | 屏幕墙巡检 | 已有设备分组接入墙布局、轮播、离线告警、冻结提示、低带宽预览。静止桌面不能仅凭画面不变判定断线 | 中 |
| B6 | 连接体检与会话摘要 | 一键显示本机可接收、系统权限、双方版本、线路、首帧时间和具体失败原因。结束后列出时长、文件数量、授权变更，用户可清理 | 小到中 |
| B7 | 重启后等待重连与远程唤醒 | 先做原发起方等待上线、超时可取消和本人同意后恢复。后续在硬件与本地网络支持时提供唤醒，离线原因未知时不显示成功 | 中到大 |
| B8 | 可选的本地会话录制 | 双方知情、明显提示、随时停止。限定存储位置、保留期、磁盘不足与残片处理。默认关闭，不自动上传 | 中到大 |
| C1 | 团队设备管理 | 先做可选自托管的设备标签、共享地址簿、成员角色、设备转交和离职撤销。随后接入 OIDC、多因素认证和分级审计。保留纯局域网独立使用 | 大 |
| C2 | 虚拟显示、隐私保护和被控静音 | 按第一节分成独立原型。以断开、崩溃、重启和多会话恢复为开放前提，按实际平台放行 | 大 |
| C3 | 受管安装版与更新 | 先完成可验证的更新清单、签名检查、失败回退与管理策略。登录前受管接收单独评估，必须由设备所有者显式启用，可见可撤销 | 大 |
| C4 | 行业外设与手机被控 | 远程打印、手柄、数位板、麦克风或摄像头转发、手机屏幕分享按目标行业选做。先确认目标系统、权限、驱动、运维成本和真实用户需求 | 大 |

**三条产品路线可分别选择。** 个人双机办公优先 B3、B4、B6，临时远程协助优先 B1、B2、B6，多机运维优先 B5、B7、C1。没有明确需求前，建议暂缓把 AI 审计、全外设透传、极高刷新率宣传作为主线。

### 架构上提前留出的边界

1. [协作能力](../crates/nexdesk-session/src/collaboration.rs#L37)现有 8 位已用满，键鼠控制另判。现有收件可以直接复用 `FILE_DROP`。确需新增协议权限时先定义版本协商与未知项处理，旧端默认不授予。界面分组无需每项都增加协议位。
2. 统一说明「支持」「允许申请」「已获授权」「正在工作」。例如文件管理可申请，即使视频会话无文件读写也能显示申请入口。终端单独审批，不能借桌面权限代替。
3. 每次会话只使用当前获准范围。跨标签、接管、断线恢复和版本切换均需核对设备身份与授权。诊断默认不记录密码、剪贴板内容、文件正文或完整路径。纯内网部署无需依赖外部统计服务。

## 六、怎样验证下一版确实变好

### 优先复测矩阵

| 复测 | 设置和操作 | 预期与记录 |
| --- | --- | --- |
| T1 · 桌面传文件 | Windows → Mac M2、Mac → Windows、Windows → Windows。桌面托管接收，允许收件，暂不开目录浏览。分别用四个发送入口传同一份测试文件 | 对比是否弹出收件批准、是否落到指定接收位置、最终校验和。再拒收一次，确认仍可看画面和操作。特别观察画面拖入与粘贴 |
| T2 · 管理范围 | 只在临时测试目录试每次询问、只读、允许修改、断开及撤销。用空目录、同名、取消和源变化样本 | 所有未批准访问均被拒绝，取消无误报，撤销后旧任务不扩大范围。单独运行固定共享程序作为对照 |
| T3 · 认证隔离 | 先将测试被控端设为 WebRTC，分开试临时码、仅安全密码、双密码。用六位字母数字与较长含符号的测试密码，分别从桌面、Web、手机、CLI、Pi 连接 | 区分被输入框阻止、配对协议不符、实际认证拒绝。再测旧版、已撤权、错误凭据。仅记录类型与结果 |
| T4 · Web 文件 | 在 T3 可连接条件下，用临时码连接，Web 请求文件，在桌面托管端与独立固定共享端分别测试 | 核对申请是否到达、返回的文件权限及实际文件入口。切换权限后不要求额外授予键鼠或终端 |
| T5 · 路径与恢复 | 同网断互联网、跨网直连、使用中继、引擎不一致、短断网、休眠唤醒。对比 Native 和 WebRTC | 分开记录认证、同意、ICE、首帧、可控五个节点。不同原因有不同提示，不重复弹窗。手机加测 Wi-Fi 与蜂窝切换 |
| T6 · 换包与输入 | 同渠道旧版覆盖升级，再回滚。测试 Mac 授权可用、单项缺失、接收程序异常。中英文打字后移动鼠标、跨屏、失焦、粘贴图片 | 主程序与接收程序版本对应。身份与受限目录保留。授权提示准确，指针恢复，修饰键释放。中英文以实际输入结果和本机行为对照 |
| T7 · 媒体与并发 | 相同机器、网络、分辨率下对比空载、单向和双向大文件，再测屏幕墙 4、9、16 路 | 记录首帧、卡顿、实际帧率、端到端延迟、吞吐、音频中断、内存和 GPU。不能把配置上限当作实测 |

建议先按系统、构建号、线路和引擎分组记录样本量与失败数。分别统计发起至认证成功、同意至首帧、已获控制至首次输入成功、文件批准至校验成功。用户主动拒绝或取消单列。数据足够后比较中位数和 P95。沿用[项目已有的受控条件](roadmap.md)作为起点，在有线 LAN、RTT 不高于 5 ms、1080p/60 Hz、硬件路径可用时，以输入到显示 P50 不高于 80 ms、P95 不高于 120 ms 为目标。以上是验收目标，尚无本轮实测性能值。

### 本轮实际验证

- 核对 [features.md](features.md) 的 54 个编号、桌面设置和会话菜单、Flutter 与平台原生代码、Rust 会话及接收端、Web 与 WASM、终端、移动端、服务和打包配置。配套 HTML 每行包含代码位置和下一步。
- Flutter 定向测试覆盖 10 个测试文件，包含首页、连接设置、两类菜单、文件与会话剪贴板、输入法、接收端恢复、屏幕墙、传输中心。首轮通过 253 项，1 项因原生库条件跳过，加载本地 Windows FFI 后单独补测通过，合计 254 项。
- Rust 接收程序定向测试通过 7 项，覆盖托管文件会话隔离、独立收件、授权策略和目录恢复。Web 的 TypeScript 无输出类型检查通过。
- 未运行全仓测试、双机端到端、Mac 安装回滚、真实 NAT 与弱网、移动真机、驱动原型或商业产品性能对跑。静态发现需要对应版本复测。此次交付为评估和规划，没有更改产品代码、权限默认值或构建产物。
