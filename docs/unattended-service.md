# 登录后接收与系统服务诊断

邻窗桌面版在已登录的用户会话中接收远控。要在用户登录后启动应用，在「设置 → 基本设置」开启「开机自动启动」。需要关闭主窗口后继续接收时，开启「系统托盘常驻」并确认托盘图标可见。接入仍受「安全与授权」中的密码、设备和来访权限约束。

## Windows

- 便携版完整解压后直接运行。安装版默认仅安装给当前用户，也可选择为所有用户安装。后者需要本机管理员同意，只改变文件与快捷方式的安装范围。静默安装可用 `/CURRENTUSER` 明确选择当前用户。[Inno Setup 的安装范围说明](https://jrsoftware.org/ishelp/topic_setup_privilegesrequiredoverridesallowed.htm)
- 应用启动时会在接收端初始化后异步查询一次。在「设置 → 基本设置 → 系统运行」查看「系统服务」，点击刷新可重新查询。命令行可在程序目录运行 `.\twinsill-service.exe status`。工具只查询本机名为 `TwinsillService` 的服务，不会注册、启动或卸载服务，也不读取用户数据库和凭据。
- 当前发行包不提供登录前接收、锁屏操作、UAC 安全桌面或跨权限操作管理员窗口的能力。请由本机用户登录、解锁或完成系统授权后继续。若画面未恢复，可在普通桌面重新连接。

| 查询结果 | 含义 |
| --- | --- |
| `not_installed` | 本机没有同名服务，普通桌面模式可以正常使用 |
| `running` | 系统报告同名服务运行中，无法据此确认程序身份或远控能力 |
| `stopped`、`paused`、`pending` | 服务已停止、已暂停或正在切换状态 |
| `access_denied`、`unavailable` | 权限不足或状态不可读，不能据此判断服务是否存在 |

工具只使用本机服务管理器的连接权和[查询状态权限](https://learn.microsoft.com/en-us/windows/win32/api/winsvc/nf-winsvc-queryservicestatus)。它不连接同名服务的 IPC 端点，也不向服务传递账户或授权信息。

接收端识别到系统服务账户、会话 0 或无法验证身份时拒绝启动，不进入用户凭据和传输清理流程。`host --service` 不受支持。不要让特权进程复用用户的 `NEXDESK_DATA_DIR`、SQLite 数据库或密钥。

远程终端仅向普通用户开放。已提升令牌和管理员组成员都不能启动远程终端，即使管理员 SID 在 UAC 过滤后仅用于拒绝访问。检查失败时同样拒绝。普通桌面接收和远程终端有各自的权限检查。[Windows 令牌组属性说明](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-token_groups)

## macOS 与 Linux

macOS 请在当前用户的「系统设置 → 隐私与安全性」中核对[辅助功能](https://support.apple.com/guide/mac-help/allow-accessibility-apps-to-access-your-mac-mh43185/mac)和[屏幕与系统音频录制](https://support.apple.com/guide/mac-help/control-access-screen-system-audio-recording-mchld6aa7d23/mac)。当前使用临时签名，升级或更换应用位置后可能需要重新确认权限。桌面接收依赖用户的图形会话，本版本不安装 LaunchDaemon。

Linux 使用登录用户的图形桌面和现有 XDG 自启动设置。没有可用托盘时，关闭主窗口可能退出程序。部署文档中的 [systemd 配置](deployment.md#linux-nginx-与-systemd)用于目录和信令服务，不负责接收桌面控制。

验证时请分别检查登录前、登录后、锁屏及解锁状态。服务状态查询失败不应中断普通连接，也不应请求管理员权限。退出桌面应用后确认接收停止。
