# 邻窗 Web 工作台

## 本地运行

使用 Node 24 或 26。首次构建需要生成 `public/core` 下的 WASM 和 JS 绑定。可在仓库根目录执行 `bash tools/m4/build-web.sh`，对应的 Rust 工具链和 wasm-bindgen 版本见仓库工作流。如果已生成绑定，可直接在本目录运行 `npm ci` 和 `npm run build`。

在仓库根目录运行 `cargo build -p nexdesk-signaling --locked`，让信令进程的 `NEXDESK_WEB_ROOT` 指向 `apps/web/dist` 的绝对路径。浏览器和接口共用同一来源，开发可使用回环地址，部署使用 HTTPS。默认入口为 `/`，未登录可从 `/guest` 直连。History 路由依赖服务端的 SPA 回退。

在本目录验证前端与真实信令服务。

```sh
npm run build
npm run lint
npm run format
npm test
npm run test:integration
node ../../tools/contracts/check.mjs
```

联调测试使用临时数据库和随机回环端口，默认启动 `target/debug/twinsill-signaling`。可设置 `WEB_SIGNALING_BIN` 指定其他构建。三个已有浏览器测试位于 `tests/files-*.html`，可在本目录启动本地 Vite 后逐个访问。

## 远程终端

请同时部署支持独立终端通道的 Agent 和 Web。被控端需以普通用户身份运行并启用终端权限。命令行启动时使用 `--directory` 指向信令服务，并显式添加 `--allow-shell`。旧版 Agent 会拒绝仅有数据通道的终端请求。

- 在「我的设备」点击在线设备的「终端」。已解锁金库且保存了该设备密码时会自动取用，其他情况会提示输入密码。
- 在 `/quick` 或 `/guest` 选择「远程终端」，输入九位设备代码和连接密码。独立页面地址为 `/terminal/:deviceId`，刷新后需重新连接。
- 在远控工具栏点击「终端」可打开可调宽度的抽屉。打开时桌面暂停键盘捕获，关闭时结束这条终端连接并将焦点交还桌面。

每次打开或重连都单独申请 `Shell` 权限，需要被控端明确批准。桌面授权不包含此权限。传输使用 WebRTC 的有序可靠通道 `nexdesk-shell`，控制通道保持心跳。xterm 和适配插件随站点本地打包。

选中文本后按 Ctrl+C 可复制，未选中时 Ctrl+C 发给远端。右键和粘贴按钮需要浏览器允许读取剪贴板。终端过滤远端剪贴板指令和设备查询，输入队列上限为 1 MiB。

## 金库 v1 跨端格式

所有二进制字段使用无填充 Base64URL。文本使用 UTF-8，设备 ID 保留完整九位数字。AES-256-GCM 使用 12 字节随机 IV，16 字节认证标签附在密文末尾。

| 用途     | 约定                                                                                                                                                                                                                                       |
| -------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| 账号密钥 | AVK 为 32 字节随机值。`vault_kdf_ver` 为 1。使用登录密码原始 UTF-8 字节、16 字节随机 `vault_salt` 和 600000 次 PBKDF2-HMAC-SHA256 得到 32 字节 KEK。                                                                                       |
| 账号信封 | 用 KEK 和 `wrapped_avk_iv` 加密 AVK，AAD 为空。`wrapped_avk` 解码后为 48 字节。改密仅更新盐、IV 和信封。                                                                                                                                   |
| 设备密码 | 用 AVK 和 `nonce` 加密密码，AAD 为 `twinsill-vault-v1:{device_id}`。配对通过后才保存，并提交已验证指纹和 `expected_revision`。                                                                                                             |
| 设备审批 | 双方各自生成临时 P-256 密钥对。默认公钥为 65 字节未压缩 SEC1 点，首字节为 `04`。导入时也接受 DER SPKI。以 32 字节 ECDH 共享值执行 HKDF-SHA256，salt 为空，info 为 `twinsill-device-avk-v1`，输出 32 字节。用该密钥加密原始 AVK，AAD 为空。 |

`sealed_avk` 是下面对象经紧凑 JSON、UTF-8、Base64URL 编码后的单个字符串。对象内的 `ephemeral_pubkey` 属于批准端，申请端用自己保留的临时私钥解封。未知版本、密钥长度异常或认证失败时停止解封。

```json
{
  "v": 1,
  "ephemeral_pubkey": "<批准端公钥>",
  "nonce": "<12 字节 IV>",
  "ciphertext": "<密文与标签>"
}
```

浏览器使用 HttpOnly Cookie 维持会话。AVK 仅驻留当前页面内存，退出和离开文档时清除。刷新后可手工输入设备密码。要重新解锁，M1 只在密码登录时提供信封，前端通过不携带 Cookie 的临时登录取得信封，再立即用临时访问令牌注销该会话。服务端的账号密码验证仍按 M1 登录协议执行。

## 手机扫码桥接

`?client=mobile` 强制启用移动布局，页面跳转会保留此参数。手机壳可监听 `window` 上可取消的 `nexdesk:scan` 事件，接管时调用 `event.preventDefault()` 并启动原生相机。扫码完成后，把原始字符串作为参数传入 `window.nexdeskMobileScan(uri)`，不要将扫码内容拼接为代码。

二维码为 `twinsill://approve?code_id=...&user_code=XXXX-XXXX`。页面只打开本站审批预览，按请求 ID 查询后核对授权码。用户仍需查看申请端信息并点击确认。未提供相机桥接时可手输授权码。

屏幕墙同一时刻最多预览一个在线设备，申请只读、无音频的会话，并尝试请求 720p、10 帧每秒、1 Mbps。切到主会话时重新协商用户选择的权限。文件浏览默认只读，上传和新建目录需主机授予写权限，独立投送仅获得本次清单的权限。
