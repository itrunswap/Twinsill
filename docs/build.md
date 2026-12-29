# 各端运行与打包

在仓库根目录运行各段命令。各平台发行包使用对应 Git 标签的源码。桌面与移动版本取自 `apps/desktop/pubspec.yaml`，目录版本可运行 `twinsill-signaling --version` 查看。[发行页](https://github.com/itrunswap/Twinsill/releases)

| 工具 | 版本与用途 |
| --- | --- |
| Rust / Cargo | `1.96.0`，编译原生代理、FFI、目录及 CLI |
| Flutter / Dart | Flutter `3.47.0` 携带 Dart `3.13.0`，编译桌面和移动客户端 |
| Node.js / npm | Node.js `24`，构建浏览器端和 Pi 扩展 |
| WASM 工具 | Clang、`wasm32-unknown-unknown` Rust 目标、`wasm-bindgen-cli 0.2.130` |
| Python | `3.12` 或以上，生成第三方声明、便携发行包和数据库快照 |

桌面端在对应操作系统上构建。先执行 `flutter doctor -v` 检查平台工具链。客户端源码默认使用 `https://desk.zoukaixin.cn`。自行运营时，在 Flutter 构建或运行命令追加 `--dart-define=NEXDESK_DEFAULT_DIRECTORY=https://desk.example.com`。桌面用户也可以通过设置改用自己的服务。[Flutter 桌面环境](https://docs.flutter.dev/platform-integration/desktop)

## Windows

安装 Git、Rust MSVC 工具链、Flutter、Visual Studio 的“使用 C++ 的桌面开发”工作负载及 Windows SDK。使用 x64 开发者 PowerShell。默认版的 WebRTC SDK 由脚本下载并校验。

Windows 的独立 Opus 依赖 `audiopus_sys` 需要 CMake 编译。可单独安装 CMake，或通过 Visual Studio Installer 安装 C++ CMake 工具组件。在构建前运行 `cmake --version` 确认当前终端能找到它。

使用 CMake 4 构建时，在开发者 PowerShell 中设置 `$env:CMAKE_POLICY_VERSION_MINIMUM = '3.5'`，与发布流水线使用的 Opus 兼容配置一致。

```powershell
rustup override set 1.96.0
$env:LK_CUSTOM_WEBRTC = & .\tools\m1\prepare-windows.ps1
cargo build --locked --release -p nexdesk-agent -p nexdesk-ffi -p nexdesk-cli -p nexdesk-service
$native = (Resolve-Path target\release).Path

Push-Location apps\desktop
flutter pub get --enforce-lockfile
flutter build windows --release --no-pub
$bundle = 'build\windows\x64\runner\Release'
Copy-Item -LiteralPath @(
    "$native\twinsill-agent.exe",
    "$native\twinsill-service.exe",
    "$native\nexdesk_ffi.dll",
    "$native\twinsill-cli.exe"
) -Destination $bundle
Pop-Location
& .\apps\desktop\build\windows\x64\runner\Release\twinsill_desktop.exe
```

分发 `apps/desktop/build/windows/x64/runner/Release` 内的全部文件。以下命令生成 ZIP，保留 Flutter 资源目录结构。

```powershell
Compress-Archive -Path 'apps\desktop\build\windows\x64\runner\Release\*' -DestinationPath 'target\Twinsill-Desktop-Windows-x64.zip'
Get-FileHash 'target\Twinsill-Desktop-Windows-x64.zip' -Algorithm SHA256
```

开发时可从 `apps/desktop` 运行 `flutter run -d windows`。若把 Rust 文件留在 Cargo 输出目录，同时传入 `--dart-define=NEXDESK_CORE_LIBRARY=<DLL 完整路径>` 和 `--dart-define=NEXDESK_AGENT_PATH=<代理完整路径>`。

### Windows 纯 Native UDP 版

默认版包含 Native UDP 和 WebRTC，可在「设置 → 网络与代理」手动选择。纯 Native UDP 版支持局域网及 ID 连接的 UDP 打洞和 TURN UDP 中继。M1 浏览器预览及 WebRTC 会话由默认版提供。Flutter 使用同一套桌面界面，构建变体由随包分发的 Rust 文件决定。

```powershell
cargo build --locked --release --no-default-features -p nexdesk-agent -p nexdesk-ffi -p nexdesk-cli -p nexdesk-service --target-dir target/native-only
cargo tree --locked --no-default-features -p nexdesk-agent -p nexdesk-ffi -p nexdesk-cli -p nexdesk-service
$env:CARGO_TARGET_DIR = (Resolve-Path target/native-only).Path
$flutterRoot = Split-Path (Split-Path (Get-Command flutter.bat).Source)
.\tools\m1\build-windows-preview.ps1 -FlutterRoot $flutterRoot -Configuration Release -NativeOnly -SkipCargo
```

纯 Native UDP 版的构建依赖不含 `libwebrtc`、`webrtc-sys` 和 `webrtc-sys-build`。Rust ICE 依赖继续提供 STUN 和 TURN。构建后可在 `apps/desktop/build/nexdesk-windows-x64-native-release` 打开 `twinsill_desktop.exe`。独立 CLI 位于 `target/native-only/release/twinsill-cli.exe`。重新构建默认版时为它指定单独的 Cargo 输出目录。检查会话工具条中的实际传输引擎和编码格式。

## macOS

安装完整的 Xcode、命令行工具、Rust 和 Flutter。在目标架构的 Mac 上运行下列命令。Apple Silicon 选 `arm64`，Intel 选 `x64`。同一脚本也在 GitHub Actions 的两种原生 runner 上运行。

macOS 的 Native UDP 音频使用独立 Opus 编解码。构建前确认 `cmake --version` 可用。

Flutter 3.47.0 的 macOS 发布构建使用专用 SDK 副本固定关闭 Flutter 实验性多窗口，以避开 AOT 崩溃。独立会话窗由 Twinsill 的原生 macOS Runner 管理。[Flutter AOT 问题记录](https://github.com/flutter/flutter/issues/191575)

Windows 和 macOS 的独立远控会话共用一个由 Runner 创建的子窗口和 Flutter Engine。切换标签会暂停后台会话的视频预览，单独收回标签时会先解绑子窗口纹理，再把同一个会话交回屏幕墙。Linux 继续使用现有单会话窗口。

```sh
rustup override set 1.96.0
sudo xcodebuild -runFirstLaunch
git clone --depth 1 --branch 3.47.0 https://github.com/flutter/flutter.git target/flutter-macos-release
git -C target/flutter-macos-release apply "$PWD/tools/release/flutter-3.47-macos-windowing.patch"
export PATH="$PWD/target/flutter-macos-release/bin:$PATH"
bash tools/release/package-macos.sh
```

输出在 `target/release-<版本号>/`，包括 `Twinsill.app` 的 ZIP 和独立 SHA-256 文件。首次允许被控时，邻窗会引导开启屏幕录制。允许远程键鼠控制时还需开启辅助功能。选择「稍后设置」后，可点击远程协助页的「待授权」继续。授权后会自动检测并更新显示器列表。如果接收程序需要重启，邻窗会等来访请求和会话结束后自动处理。

GitHub 预览包使用 ad hoc 签名，Gatekeeper 可能要求到「隐私与安全性」确认打开。用于正式分发时设置 `NEXDESK_MACOS_SIGN_IDENTITY` 和 `NEXDESK_NOTARY_PROFILE` 再执行同一脚本，完成 Developer ID 签名、公证和 stapling。[Apple 的应用打开说明](https://support.apple.com/102445)

GitHub Actions 使用发行标签中的应用源码和本次工作流所在提交的打包脚本。发布前在签名后的包内启动接收程序，验证原生媒体初始化、凭据持久化和重启后的设备身份恢复。
两种 macOS 架构由发行工作流同时打包。也可以单独运行 `Package macOS`，选择 `archive_only` 先验收，或选择 `verify_download` 检查已发布的包。

#### Native UDP 双向验收

macOS 与 Windows 之间、两台 macOS 之间的原生会话按双端能力协商 H.264 或 HEVC 4:2:0。macOS 被控端在 12.3 或以上使用 ScreenCaptureKit，将选定屏幕或窗口的 NV12 IOSurface 直接交给 VideoToolbox。分辨率上限由 ScreenCaptureKit 调整，实时画面沿用传输层码率和背压。协商了 BT.709 全范围的会话会核对编码关键帧的色彩标记。开启静帧增强时，画面稳定后才按需读取一张 RGB 快照。系统选择器、旧端以及硬编或原生建连不可用时，可在两端手动选择 WebRTC 后重新连接。

```sh
cargo test --release --workspace --locked
cargo check --release --locked --no-default-features -p nexdesk-agent -p nexdesk-ffi
NEXDESK_REQUIRE_VIDEOTOOLBOX=1 cargo test --release --locked -p nexdesk-media videotoolbox -- --nocapture
NEXDESK_REQUIRE_NATIVE_TEST=1 cargo test --release --locked -p nexdesk-agent --test desktop_transport -- --nocapture
NEXDESK_REQUIRE_NATIVE_TEST=1 cargo test --release --locked -p nexdesk-agent --test desktop_transport macos_real_screen -- --ignored --nocapture
xcrun swiftc apps/desktop/macos/Runner/SessionPresentation.swift \
  tools/release/check-macos-presentation.swift -o target/check-macos-presentation
NEXDESK_REQUIRE_VIDEOTOOLBOX=1 target/check-macos-presentation
```

硬件验收覆盖 H.264 High 和 HEVC 的编解码环回、在线调码率、强制关键帧、时间戳、IOSurface 租约和裁剪；实屏用例还检查采集零拷贝与会话中切换分辨率上限。Windows Media Foundation 编码的 320 × 184 黑白样本也用于复测 Mac 接收色准。探测不到相应硬件时，CI 会标记硬件用例跳过。设定 `NEXDESK_REQUIRE_VIDEOTOOLBOX=1` 可在具备两种编解码能力的真机上强制验收，实屏用例需要屏幕录制授权。

按 Mac → Windows、Windows → Mac 和 Mac → Mac 分别连一次，在「连接与媒体统计」确认传输为 Native UDP · FEC。Mac 被控时「实际发送」应显示 VideoToolbox 和采集零拷贝，Mac 主控且开启渲染加速时应显示 VideoToolbox 和 GPU 纹理直出。启用全范围时，颜色显示 `NV12 · BT.709 Full (0–255)`。

## Linux

在 x86_64 Linux 上安装 GTK 3、Ninja、CMake、pkg-config、C/C++ 工具链、X11 和 PulseAudio 开发库。以下包名适用于 Ubuntu。在构建前从发行版或 LLVM 软件源安装可用的 Clang 21 或更新版本。预构建 WebRTC SDK 需要支持 Chromium libc++ 头文件的编译器。

```sh
sudo apt-get install build-essential cmake ninja-build pkg-config libgtk-3-dev \
    libpulse-dev libx11-dev libxext-dev libxrandr-dev libxfixes-dev libxtst-dev
rustup override set 1.96.0
export CC=clang-21 CXX=clang++-21
cargo build --locked --release -p nexdesk-agent -p nexdesk-ffi -p nexdesk-cli
(
    cd apps/desktop
    flutter pub get --enforce-lockfile
    flutter build linux --release --no-pub
)
bundle=apps/desktop/build/linux/x64/release/bundle
install -m 755 target/release/twinsill-agent target/release/libnexdesk_ffi.so \
    target/release/twinsill-cli "$bundle/"
tar -czf target/Twinsill-Desktop-Linux-x64.tar.gz -C "$bundle" \
    twinsill_desktop twinsill-agent twinsill-cli libnexdesk_ffi.so lib data
```

在图形用户会话中运行 `"$bundle/twinsill_desktop"`。发行包需要 GTK 3、PulseAudio 客户端库和 X11 运行库。在 Ubuntu 可按发行版安装 `libgtk-3-0t64`（旧版为 `libgtk-3-0`）、`libpulse0`、`libx11-6`、`libxext6`、`libxrandr2` 和 `libxtst6`。用 `ldd ./twinsill_desktop` 和 `ldd ./twinsill-cli` 核对缺少的动态库。PulseAudio 或 PipeWire 的 PulseAudio 兼容服务提供系统声音。准备打包到更旧的发行版时，在相同或更早的系统上构建并校验 glibc 与 GTK 依赖。

## Android

安装 Flutter、JDK 21、Android SDK 平台和构建工具。调试时可以在 `apps/desktop` 执行 `flutter run -d <设备编号>`。发布 APK 使用自己的 keystore，在仓库外创建签名属性文件，包含 `storeFile`、`storePassword`、`keyAlias`、`keyPassword`。`storeFile` 使用绝对路径。

```powershell
$env:NEXDESK_ANDROID_SIGNING_PROPERTIES = Read-Host '签名属性文件绝对路径'
Set-Location apps\desktop
flutter pub get --enforce-lockfile
flutter build apk --release --no-pub --target-platform android-arm64
flutter build appbundle --release --no-pub
```

本地分发使用 `build/app/outputs/flutter-apk/app-release.apk`。应用商店可使用 `build/app/outputs/bundle/release/app-release.aab`。覆盖安装必须使用同一签名密钥。移动端用于连接并控制电脑。

## iOS / iPadOS

在 Mac 上为 Runner 配置 Apple 开发团队、应用标识和分发描述文件。用 Xcode 查看所选证书、团队和部署目标。发布渠道要求的导出选项可通过 `--export-options-plist` 提供。

```sh
cd apps/desktop
flutter pub get --enforce-lockfile
flutter run -d <设备编号>
flutter build ipa --release
```

签名归档和分发文件分别出现在 `build/ios/archive/` 和 `build/ios/ipa/`。需要直接使用时可在 Safari 打开自托管服务的 HTTPS 首页。

## 浏览器与目录服务

在 Linux、macOS 或 WSL 中使用仓库内的构建脚本，生成 WebRTC 前端资源和原生目录程序。

```sh
rustup target add wasm32-unknown-unknown
cargo install --locked wasm-bindgen-cli --version 0.2.130
bash tools/m4/build-web.sh
cargo build --locked --release -p nexdesk-signaling
./target/release/twinsill-signaling
```

打开 `http://127.0.0.1:54000` 调试。Windows PowerShell 可运行 `.\tools\m4\build-web.ps1`，若 WASM 已在 WSL 构建，传入 `-WasmBinary <文件路径>`。Web 输出在 `apps/web/dist`。目录二进制与同版本 Web 输出可通过下列命令打包为自托管资产，Windows 上将文件名换成 `twinsill-signaling.exe`。

```sh
npm --prefix apps/ops-web ci --no-audit --no-fund
npm --prefix apps/ops-web run build
npm --prefix apps/ops-web test
python3 tools/release/package-server.py target/release/twinsill-signaling
```

`package-server.py` 将两套 Vite 输出分别放入 `web/` 和 `ops-web/`，同时收集两套前端的生产依赖许可证与服务端声明。两个目录各自只与对应的 API 同源。参见[自托管部署](deployment.md)和[平台端独立入口](../deploy/control-plane.md)。

## CLI 与 Pi 扩展

在依赖项目原生 WebRTC SDK 的桌面构建环境下执行以下命令。编译后把 `twinsill-cli` 放在 PATH 或使用完整路径。Windows 文件名为 `twinsill-cli.exe`。

```sh
cargo build --locked --release -p nexdesk-cli
./target/release/twinsill-cli check-id 012345678
./target/release/twinsill-cli view https://desk.example.com 012345678 --control --render auto
```

终端的 `view`、`shell` 和 `bridge` 均支持 `--engine auto|native|webrtc`。默认使用 `auto`。Windows、macOS 默认先使用 Native UDP，Linux 使用 WebRTC。自动选择仅在已验证身份且明确存在引擎不匹配或中继传输不兼容时允许改用 WebRTC 一次。强制指定引擎、用户取消和普通拒绝不会自动改用另一种传输方式。纯 Native 构建不提供 WebRTC。Pi 可用 `/twinsill native`、`/twinsill webrtc` 或 `/twinsill auto`，显式选择需要配套的新版 CLI。

Pi 扩展用 `pi -e "$PWD/extensions/pi/index.ts"` 加载。扩展通过 PATH 或 `TWINSILL_CLI` 调用 CLI。在 Pi 内输入 `/twinsill` 后选择连接。单独检查扩展的 TypeScript 可在 `extensions/pi` 执行 `npm ci` 和 `npm run check`。会话快捷键和本地命令见[终端使用手册](m4-m5.md#终端主控)。无图形界面的服务器可以使用 [CLI 浏览器模式](m4-m5.md#通过-ssh-在本地浏览器查看桌面)。

## 从 NexDesk 升级

退出旧版后启动新包。桌面与移动端沿用原有应用标识，桌面数据库继续读取既有设置、已授权设备和连接历史。协议兼容范围包括原有的 `nexdesk_*` C ABI、目录请求头、局域网发现以及 `NEXDESK_*` 环境变量。

桌面凭据统一保存在 SQLite 加密保险库。Windows 和 Linux 将主密钥放在系统凭据库，首次读取旧条目时自动迁移。macOS 将主密钥保存在数据库同目录的 `vault.key`，数据目录和密钥文件权限分别为 `0700` 和 `0600`。设置了 `NEXDESK_CREDENTIAL_NAMESPACE` 时，密钥文件名为 `vault.<namespace>.key`。从旧版 macOS 升级时，本机会生成新的配对身份，需要重新配对，并按需重新输入已保存的密码、重设安全密码和代理密码。备份或迁移数据目录时请同时保管数据库与对应的主密钥文件。

新桌面入口为 `twinsill_desktop.exe`、`Twinsill.app` 或 `twinsill_desktop`。同目录升级时，Windows 与 Linux 会更新原先启用的自动启动入口。换到新的解压目录后，可从设置重新启用自动启动。旧的 Cargo 包名仍适用于源码构建，编译产物的代理、CLI 与目录程序名分别为 `twinsill-agent`、`twinsill-cli` 和 `twinsill-signaling`。

macOS 预览包使用 ad hoc 签名。遇到辅助功能或录屏授权失效时，在 macOS 的隐私和安全设置中重新确认。Android 更新需要相同的签名证书。使用临时密钥的预览包无法覆盖其他签名的版本。iOS 未签名包可由自己的 Apple 团队签名，浏览器入口可直接使用。

## GitHub 发行

更新 Rust 工作区、Flutter、Web、平台控制台和 Pi 的版本及锁文件。Flutter 构建号须递增。创建 GitHub 草稿发行后，运行 `Package Twinsill release` 并传入对应标签（如 `v1.0.1`）。默认构建已有标签的提交。若先验证草稿再创建公开标签，请用完整提交 SHA 作为草稿的 `--target`，从指向该提交的分支运行工作流并启用 `draft_commit`。工作流会核对草稿状态和提交，所有平台共用同一 SHA。

构建包含 Android 的草稿发行前，请在 GitHub Actions 中配置以下四项 Secrets。固定使用同一把发布密钥，单独备份原始 keystore 和口令，不要把它们提交到仓库。

| Secret | 内容 |
| --- | --- |
| `ANDROID_KEYSTORE_BASE64` | 发布 keystore 文件的 Base64 编码 |
| `ANDROID_KEYSTORE_PASSWORD` | 密钥库口令 |
| `ANDROID_KEY_ALIAS` | 发布密钥别名 |
| `ANDROID_KEY_PASSWORD` | 对应私钥的口令 |

正式标签构建和 `draft_commit` 都要求完整签名配置。只想验证分支时，手动运行工作流，选择分支，填写与源码一致的版本号并勾选 `preview_only`。此模式仅保存 Actions 产物，不需要草稿，也不上传到发行页。四项 Secrets 均为空时才会使用一次性测试密钥。部分配置缺失时工作流会报错。

四种桌面目标各提供便携包和安装包。Windows 使用 Inno Setup 6 打包并以 `/CURRENTUSER` 在临时目录静默安装、逐文件校验和卸载。安装范围只影响文件和快捷方式。[服务状态工具](unattended-service.md)只查询本机状态。macOS 使用 `pkgbuild`，Linux 使用 `dpkg-deb`，两者都解开安装包与原始便携版比对并运行 CLI 检查。Windows 和 Linux 另有自托管包及独立 CLI 包。独立包和桌面包中的 CLI 使用同一份二进制文件，打包时核对文件和版本。

汇总任务会校验十六个包并生成 `SHA256SUMS.txt`。仅重建 Linux、单独更新 macOS 或跳过 Windows 时，清单会同时覆盖草稿中保留的平台包。各平台构建任务保持只读。版本检查和汇总任务使用 `contents: write` 读取草稿，只有最终上传任务会更新草稿。公开发布前仍需核对[发行资产清单](releases/1.0.1.md#发行资产)和工作流结果。macOS 脚本另外生成两个 ZIP 的校验文件。Windows 用户可用 `Get-FileHash -Algorithm SHA256 -LiteralPath <下载文件>` 核对所下载的归档。发布后从公开发行页复查下载地址和校验文件。

## 同批构建与校验

从项目根目录运行以下命令。需要 Python 3.11 及以上、原生端构建环境、Flutter、Node、Rust 的 `wasm32-unknown-unknown` 目标、`wasm-bindgen 0.2.130` 和支持该目标的 Clang。Windows 上可通过 `CC_wasm32_unknown_unknown` 和 `AR_wasm32_unknown_unknown` 指定 Clang 和 LLVM ar。依赖已缓存时可在第一条命令末尾加 `--offline`。

```sh
python tools/release/build_record.py target/check-build
python tools/release/build_record.py target/check-build --verify-only
```

每次使用不同的输出目录。[脚本](../tools/release/build_record.py)只复制 Git 列出的构建输入，包含工作区中尚未提交的修改。若源码目录含未跟踪文件，先核对需要纳入的文件。使用全新 Cargo 输出、锁定的 Flutter 与 npm 依赖、独立用户目录，构建默认特性的 Agent、FFI、网页核心及两套前端，运行 Web、平台控制台、偏好读写及本机文件会话测试。最后生成 `verification.json`，记录提交、工作区改动标志、源码摘要、目标、特性、工具版本以及各产物的 SHA-256。校验范围为 `artifacts` 中的两份原生程序、四个网页核心文件和 `web/`、`ops-web/` 的全部静态文件。校验值用于检查混用或损坏，发行签名和平台验收仍按原流程执行。
