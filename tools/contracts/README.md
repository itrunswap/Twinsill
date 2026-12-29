# 跨端协议样例

Rust、Web 和 Dart 共享 [protocol.json](protocol.json)。在仓库根目录运行前两条命令，进入桌面应用目录后运行第三条。需要 Node 24 或 26、Flutter SDK 和已恢复的桌面依赖。检查无需网络、设备或本地动态库。

```sh
cargo test --locked -p nexdesk-ffi --lib contract_tests
node tools/contracts/check.mjs
cd apps/desktop
flutter test --no-pub ../../tools/contracts/desktop_test.dart
```

| 范围 | 检查内容 |
| --- | --- |
| 能力位 | 读取 Rust 常量，运行 Web `checkTarget` 和 Dart 权限判定。Web 将 `fileDrop` 命名为 `Delivery`。两端均不在桌面权限枚举中声明 Shell |
| 输入 | 比对 Rust、Web 与 Dart 编号。零值为协议占位符。桌面关闭和心跳由原生端处理 |
| 文件 | 读取 Rust FFI 的任务阶段和终态声明，用 Dart 真实任务快照检查全部阶段。Web 使用文件通道，只对照取消时的 `complete` 和 `canceled` 回应 |
| 登记 | 比对 Rust 回复及 Agent 状态名称，用桌面控制器检查提示、重试与未知值。中断、重试和旧版本兼容提示属于本地状态。Web 不承担被控端登记 |

变更协议时先核对新旧版本的行为，再更新样例。Rust 测试对输入执行实际打包与解包，检查越界、未知能力、旧版可选字段、注册与业务回复序列化。Web 还会在分派前校验响应和请求是否匹配。

## 跨版本 FFI 验证

运行 `cargo build -p nexdesk-ffi --locked` 后，使用 `python tools/contracts/ffi_matrix.py` 验证当前调试库。测试使用独立临时配置目录，检查未登录账号摘要、受保护的云操作和订阅停止。在 `apps/desktop` 下直接运行 `flutter test --no-pub ../../tools/contracts/ffi_test.dart` 也会自动采用该配置。三参数模式继续覆盖跨版本回滚，旧库无需支持账号操作。

分别在两个版本中恢复桌面依赖并构建动态库，将两份库保存在不同路径。脚本先用两个版本各自的 Flutter 包配置与两份动态库交叉运行四次。每个进程都校验加载路径，在独立临时用户目录中加载预览、协作与设置，读写偏好并读取近期设备。

之后再用同一个临时目录依次运行三个独立进程。当前客户端和库保存 120 FPS、自动虚拟屏和锐度 125，v1.0.2 客户端和库按默认 30 FPS 读取并核对锐度，最后当前版本重开并核对三项设置。旧版阶段只读，防止重新保存覆盖原偏好。

```sh
python tools/contracts/ffi_matrix.py <previous-checkout> <previous-library> <current-library>
```

该测试验证公共本地接口，网络协商、显示驱动和跨平台打包另行验证。
