# 登录后接收与系统服务诊断

邻窗桌面版在已登录的用户会话中接收远控。要在用户登录后启动应用，在「设置 → 基本设置」开启「开机自动启动」。需要关闭主窗口后继续接收时，开启「系统托盘常驻」并确认托盘图标可见。接入仍受「安全与授权」中的密码、设备和来访权限约束。

## Windows

- 便携版完整解压后直接运行。安装版默认仅安装给当前用户，也可选择为所有用户安装。后者需要本机管理员同意，只改变文件与快捷方式的安装范围。静默安装可用 `/CURRENTUSER` 明确选择当前用户。[Inno Setup 的安装范围说明](https://jrsoftware.org/ishelp/topic_setup_privilegesrequiredoverridesallowed.htm)
- 应用启动时会在接收端初始化后异步查询一次。在「设置 → 基本设置 → 系统运行」查看「系统服务」，点击刷新可重新查询。命令行可在程序目录运行 `.\twinsill-service.exe status`。工具只查询本机名为 `TwinsillService` 的服务，不会注册、启动或卸载服务，也不读取用户数据库和凭据。
- 当前发行包不提供登录前接收、锁屏操作、UAC 安全桌面或跨权限操作管理员窗口的能力。请由本机用户登录、解锁或完成系统授权后继续。解锁后，输入工作线程和 GPU 采集线程会尝试重新关联当前用户的普通桌面 `Default`。线程已有窗口或钩子时系统可能拒绝切换，此时可在普通桌面重新连接。[Windows 线程桌面限制](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setthreaddesktop)

| 查询结果 | 含义 |
| --- | --- |
| `not_installed` | 本机没有同名服务，普通桌面模式可以正常使用 |
| `running` | 系统报告同名服务运行中，无法据此确认程序身份或远控能力 |
| `stopped`、`paused`、`pending` | 服务已停止、已暂停或正在切换状态 |
| `access_denied`、`unavailable` | 权限不足或状态不可读，不能据此判断服务是否存在 |

工具只使用本机服务管理器的连接权和[查询状态权限](https://learn.microsoft.com/en-us/windows/win32/api/winsvc/nf-winsvc-queryservicestatus)。它不连接同名服务的 IPC 端点，也不向服务传递账户或授权信息。

接收端识别到系统服务账户、会话 0 或无法验证身份时拒绝启动，不进入用户凭据和传输清理流程。`host --service` 不受支持。不要让特权进程复用用户的 `NEXDESK_DATA_DIR`、SQLite 数据库或密钥。

远程终端按当前进程令牌的有效权限判断。未提权的普通用户，以及管理员组 SID 经 UAC 过滤后仅用于拒绝访问（`deny-only`）的未提权用户，均可按原授权流程申请终端。已提权的令牌、具有已启用且非 `deny-only` 的管理员组 SID 的令牌，以及身份检查失败的请求都会被拒绝。终端仍需本机允许，普通桌面接收和终端授权分别检查。[Windows 令牌组属性说明](https://learn.microsoft.com/en-us/windows/win32/api/winnt/ns-winnt-token_groups)

## macOS 与 Linux

**内置「开机自动启动」和用户级模板二选一。** 只需登录时启动一次，可直接使用应用内设置。需要异常退出后重启时，先关闭内置启动项，从托盘或菜单栏退出邻窗，再安装下列模板。安装命令会立即启动可见的桌面应用。正常退出后本次登录不再重启，下次登录仍会启动。

两份模板都运行桌面主程序。它会加载当前用户保存的目录、密码和屏幕设置，并管理 `twinsill-agent host --managed`。单独启动 `twinsill-agent host` 默认使用测试画面，不会自动加载这些配置。独立部署需要显式指定 `--screen <ID>` 和 `--directory <ORIGIN>`。

### macOS 用户登录项

macOS 请在当前用户的「系统设置 → 隐私与安全性」中核对[辅助功能](https://support.apple.com/guide/mac-help/allow-accessibility-apps-to-access-your-mac-mh43185/mac)和[屏幕与系统音频录制](https://support.apple.com/guide/mac-help/control-access-screen-system-audio-recording-mchld6aa7d23/mac)。当前使用临时签名，升级或更换应用位置后可能需要重新确认权限。桌面接收依赖用户的图形会话，本版本不安装 LaunchDaemon。

[LaunchAgent 模板](../deploy/service/dev.nexdesk.twinsill.agent.plist)仅在当前用户的 Aqua 图形会话运行，启动 `/Applications/Twinsill.app/Contents/MacOS/Twinsill`。ScreenCaptureKit 依赖登录用户的图形环境和 TCC 授权。请先手动运行应用完成系统授权，关闭内置的 SMAppService 登录项，再退出应用。以普通登录用户在仓库根目录执行[安装脚本](../deploy/service/install-macos-agent.sh)，不要使用 `sudo`。

```bash
bash deploy/service/install-macos-agent.sh install
bash deploy/service/install-macos-agent.sh status
```

脚本把日志路径展开到 `~/Library/Logs/Twinsill/`，将配置写入 `~/Library/LaunchAgents/dev.nexdesk.twinsill.agent.plist`。请通过脚本安装，直接复制模板不会展开日志路径。卸载时运行以下命令，保留日志和用户配置。

```bash
bash deploy/service/install-macos-agent.sh uninstall
```

### Linux 用户图形会话

[systemd 用户单元](../deploy/service/twinsill-agent.service)使用 .deb 安装的 `/opt/twinsill/twinsill_desktop`。请在提供 `graphical-session.target` 的图形桌面内以登录用户操作。用户管理器需能访问当前显示服务器和会话总线。不要用 root 安装系统级单元。先关闭应用内的 XDG 自启动，退出邻窗，再从仓库根目录执行以下命令。

```bash
mkdir -p "$HOME/.config/systemd/user"
install -m 0644 deploy/service/twinsill-agent.service "$HOME/.config/systemd/user/"
systemctl --user daemon-reload
systemctl --user enable --now twinsill-agent.service
systemctl --user status twinsill-agent.service
```

卸载用户单元时依次执行以下命令。

```bash
systemctl --user disable --now twinsill-agent.service
rm -f "$HOME/.config/systemd/user/twinsill-agent.service"
systemctl --user daemon-reload
```

如果当前桌面未提供图形会话目标，请使用内置 XDG 自启动。没有可用托盘时，关闭主窗口可能退出程序。[自托管部署中的 systemd 单元](deployment.md#linux-nginx-与-systemd)只负责目录和信令。

## 验收

验证时分别检查登录前、登录后、锁屏及解锁状态。Windows 服务状态查询失败不应中断普通连接或请求管理员权限。macOS 和 Linux 登录后应只有一个邻窗桌面实例，正常退出后确认接收停止。
