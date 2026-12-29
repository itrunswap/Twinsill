# 邻窗 Twinsill

<img src="apps/web/public/twinsill.svg" width="64" height="64" alt="邻窗 Twinsill 标志">

邻窗 Twinsill 是一款跨平台远程桌面。两台电脑可以通过局域网 IP 或九位设备 ID 连接。浏览器、手机、平板和独立 CLI 也可以通过同一目录服务控制电脑。

## 下载

当前源码版本为 **1.0.1**，桌面构建号为 `1.0.1+2`。请查看 [1.0.1 发行说明](docs/releases/1.0.1.md)，从 [GitHub 发行页](https://github.com/itrunswap/Twinsill/releases) 选择已公开的版本。主控端和被控端尽量使用同一版本。

桌面端安装包和便携包任选其一，便携包需要完整解压。下表列出 1.0.1 的文件类型，实际下载项以发行页为准。

| 平台 | 安装包或发行文件 | 便携包与使用方式 |
| --- | --- | --- |
| Windows x64 | `Desktop-Windows-x64-Setup.exe` | 解压 `Desktop-Windows-x64.zip`，运行 `twinsill_desktop.exe` |
| macOS Apple Silicon / Intel | 对应架构的 `.pkg` | M 系列选 `macOS-arm64.zip`，Intel 选 `macOS-x64.zip`，打开 `Twinsill.app`。参见[系统权限与签名](docs/build.md#macos) |
| Linux x64 | `Desktop-Linux-x64.deb` | 解压 `Desktop-Linux-x64.tar.gz`，运行 `./twinsill_desktop` |
| Android ARM64 | `Android-ARM64-Preview.apk` | 覆盖安装需要相同签名 |
| iOS / iPadOS | `iOS-Unsigned.zip` | 原生应用须由 Apple 开发团队签名，也可使用 Safari 访问 HTTPS 服务 |
| Web | `Web.zip` | 与目录接口部署在同一个 HTTPS 来源 |
| 独立 CLI | [Windows x64 ZIP](https://github.com/itrunswap/Twinsill/releases/download/v1.0.1/Twinsill-1.0.1-CLI-Windows-x64.zip) 或 [Linux x64 tar.gz](https://github.com/itrunswap/Twinsill/releases/download/v1.0.1/Twinsill-1.0.1-CLI-Linux-x64.tar.gz) | 解压后运行 `twinsill-cli doctor`，Linux 使用 `./twinsill-cli doctor` |
| 终端与 Pi | 桌面包附带 `twinsill-cli`，扩展为 `Pi-Extension.tgz` | 使用 `twinsill-cli view` 或在 Pi 内运行 `/twinsill` |
| 自托管 | `SelfHost-Linux-x64.tar.gz` 或 `SelfHost-Windows-x64.zip` | 内含用户工作台和独立的[平台控制台](deploy/control-plane.md)，管理端口默认关闭 |

下载后可在发行页获取 `SHA256SUMS.txt`，按完整文件名核对哈希。Windows 使用 `Get-FileHash -Algorithm SHA256 <文件>`，macOS 使用 `shasum -a 256 <文件>`，Linux 使用 `sha256sum <文件>`。

## 连接一台电脑

在被控电脑打开邻窗 Twinsill。默认服务地址是 [desk.zoukaixin.cn](https://desk.zoukaixin.cn)。也可以在「设置 → 网络与代理」更换自托管目录。

- **同一局域网**。在「远程协助」选择「局域网直连」。主控输入被控端显示的 IP、端口和对应密码，端口省略时使用 `53980`。这条路径独立于设备目录。
- **设备 ID**。两台电脑使用同一目录服务。主控输入被控端展示的九位 ID 和对应密码。使用浏览器或移动端主控时，在被控端选择 WebRTC，再打开同一个 HTTPS 服务。
- **桌面连接**。点击「发起远程控制」进入独立多标签远控窗。用「加入屏幕墙」集中监看多个设备。近期连接可使用与已验证设备身份绑定的密码。
- **文件中心**。选择设备或输入设备代码即可发起独立文件连接。双栏窗口负责目录浏览和收发，主窗口集中显示发送任务和传输记录。
- **被控授权**。在被控电脑的设置内选择接入方式，并为来访会话配置键鼠、剪贴板和文件等权限。
- **会话画质**。在「显示」菜单中调整画质、刷新率、屏幕分辨率和窗口适配。点击会话的延迟指标打开「网络诊断」，可固定浮卡观察帧率、连接路径和编解码状态。

阅读代码或表格时，可在「显示 → 画质调整」选择「原画」，再用「画面窗口适配 → 1:1 原始像素」检查解码画面的细节。实际画面仍取决于远端尺寸、网络带宽和双方协商的编解码能力。

桌面会话默认「适配窗口」。选择「原始像素（物理 1:1）」可以逐像素检查图像。在 2× Retina 屏上，1920 × 1080 的解码帧占 960 × 540 个逻辑点。Mac 适配窗口时对非整数倍放大使用高质量重采样。「提亮暗部」可在当前 Mac 会话中即时调整阴影可读性，默认关闭。

从 NexDesk 升级时使用[品牌升级说明](docs/build.md#从-nexdesk-升级)。设备身份、凭据和自托管配置继续使用原有兼容标识。

## 运行、构建与部署

| 指南 | 内容 |
| --- | --- |
| [各端运行与打包](docs/build.md) | Windows、macOS、Linux、Android、iOS、Web、CLI 和 Pi 的工具链与命令 |
| [虚拟屏幕](docs/virtual-display.md) | macOS 14+ 原生虚拟显示器、Windows 已签名驱动安装与会话回切 |
| [登录后接收与服务诊断](docs/unattended-service.md) | Windows 安装范围、系统服务状态、远程终端限制及各平台的登录要求 |
| [自托管部署](docs/deployment.md) | 本机运行、Linux Docker Compose、Nginx 与 systemd、HTTPS、TURN、备份 |
| [技术架构](docs/architecture.md) | Rust 核心、Flutter 和 WebRTC、连接协议、权限及存储 |
| [功能清单](docs/features.md) · [桌面交互](docs/desktop-design.md) | 跨端能力、首页、会话操作及文件传输 |
| [工程规范](docs/engineering-standards.md) · [开发路线](docs/roadmap.md) | 代码规范、模块边界及里程碑 |
| [ID / 终端使用手册](docs/m4-m5.md) · [维护手册](docs/m6-m7.md) | 终端操作、移动端、设备授权和发布维护 |

## 许可证

邻窗 Twinsill 采用 [Apache License 2.0](LICENSE)。第三方代码和字体沿用各自的许可证，相关声明见发行包中的 `THIRD-PARTY-NOTICES.txt`。
