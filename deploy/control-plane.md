# 邻窗控制面、平台控制台与桌面账号

## 部署模式与数据

升级前用原程序执行 `twinsill-signaling backup DATABASE NEW_FILE`，在受控位置保留快照。新程序打开数据库时会在事务内补列、建表并登记迁移版本。原注册公钥、设备 ID、指纹、撤销时间和来源限额保留。旧记录无法追溯的创建时间允许为空。数据库和新快照包含账号密码摘要、管理员 TOTP 密钥和加密数据，应限制文件权限。

1.0.0 的 Compose 模板默认 `NEXDESK_AUTH_MODE=saas`，新库默认邀请注册。直接启动原生二进制时请显式设置 `NEXDESK_AUTH_MODE=saas`。省略该变量时原生程序采用 `private_key` 模式，适用于共享注册密钥的私有部署。设备仍可省略 `x-nexdesk-host-meta`。新主机可提交 URL-safe Base64 编码的 JSON，字段为 `hostname`、`os_family`、`os_version`、`app_version`，解码后最多 1024 字节。元数据由主机自报，仅用于展示。管理员在设备列表中可看到已去除控制字符的完整主机名，所有者邮箱仍然脱敏。

| 可选配置 | 默认行为 |
| --- | --- |
| `NEXDESK_MAX_ONLINE` | 最多同时在线 1024 台，同一设备重连可替换旧连接 |
| `NEXDESK_MAX_DEVICES` | 目录最多保留 10000 台设备，旧设备重连不占新名额 |
| `NEXDESK_OPS_LISTEN` | 留空关闭治理端口。单机可设 `127.0.0.1:54002` |
| `NEXDESK_OPS_ORIGIN` | 默认按治理监听地址生成 HTTP 源。经过代理时明确设置独立 HTTPS 源 |
| `NEXDESK_OPS_WEB_ROOT` | 留空仅提供治理 API。容器内置平台目录为 `/srv/nexdesk-ops`，与用户目录 `/srv/nexdesk` 互不包含 |
| `NEXDESK_OPS_TOKEN_SECRET` | 使用独立的至少 32 字节随机密钥。留空时启动生成并告警，重启后管理员需重新登录 |

## 启用独立管理入口

1. 在受控终端把初始密码注入一次性命令的环境变量 `NEXDESK_OPS_ADMIN_PASSWORD`，执行 `twinsill-signaling init-ops-admin DATABASE USERNAME`。如需双因素认证，同时设置 `NEXDESK_OPS_ADMIN_TOTP=1`，立即将命令输出的 Base32 密钥录入验证器。使用 30 秒、六位、SHA-1 的 TOTP，允许相邻一步时钟偏差，同一时间步只能成功登录一次。使用后清除这两个环境变量，勿把初始密码写入 Compose 文件或服务常驻环境。
2. Compose 中可从 `deploy/` 执行 `docker compose run --rm --no-deps -e NEXDESK_OPS_ADMIN_PASSWORD -e NEXDESK_OPS_ADMIN_TOTP directory init-ops-admin /var/lib/nexdesk/directory.sqlite3 USERNAME`。镜像默认关闭治理监听，宿主机不发布治理端口。要启用内置控制台，在 `.env` 中同时设置 `NEXDESK_OPS_LISTEN=0.0.0.0:54002` 和 `NEXDESK_OPS_WEB_ROOT=/srv/nexdesk-ops`，无需挂载前端目录。仅在管理网络或独立访问边界内启用 [Caddyfile.public](Caddyfile.public) 末尾的治理站点，并配置 `NEXDESK_OPS_HOST` 与对应的 `NEXDESK_OPS_ORIGIN`。默认单域名部署无需启用这些选项。
3. 管理端仅使用 `/ops/api/v1/`。向 `POST /auth/login` 提交 `username` 和 `password`。收到 `totp_required: true` 时尚未登录，需向 `POST /auth/login/totp` 提交 `challenge_token` 和六位字符串 `totp`，挑战在 5 分钟后或第 5 次失败时作废。已有客户端仍可在首次登录请求中一并提交 `totp`。所有写请求都必须带匹配的 `Origin`。独立 Bearer 或管理 Cookie 有效期为一小时。反向代理须覆盖 `X-NexDesk-Source`，仅信任明确配置的代理地址。
4. 封禁用户会吊销其会话、使已批准但未消费的登录挑战失效并断开名下设备。解封用户保留单独的设备封禁。治理端在线操作会立即通知本进程持有的连接。独立 CLI 的 `revoke DATABASE DEVICE_ID` 和 `unban DATABASE DEVICE_ID` 通过现有数据库刷新及心跳机制生效。执行 `prune-revoked` 前先备份，删除设备会级联清理绑定和对应密文。
5. `GET /ops/api/v1/users` 的 `total` 是按 `q`、`tier` 和 `status` 筛选后的用户数。`GET /ops/api/v1/audit` 的 `total` 是审计日志总数。两者在当前页为空时仍返回总数。

## 管理员账号安全

在「系统管理 → 后台管理员」管理账号。修改自己的密码后只保留当前会话。新增管理员具有超级管理员权限，请通过可信渠道交付初始密码。

开启两步验证时，使用验证器扫描本地生成的二维码，或手动录入密钥。在 10 分钟内用当前密码和验证码确认后才会生效。登录、开启和关闭两步验证时，同一时间步的验证码只能使用一次。若刚刚登录，请等待验证器刷新后再关闭。请勿将二维码、密钥、令牌或验证码记录到日志或工单。

验证器丢失时，由另一名管理员核实身份后紧急关闭该账号的两步验证，再由本人重新绑定。若还需让该账号的所有会话立即失效，请重置其密码。无法删除当前登录账号或最后一名超级管理员。

## 平台前端构建与联调

控制台从独立管理源的 `/login` 进入，使用同源 HttpOnly Cookie。浏览器只在本地保存主题偏好。页面和静态资源均由管理端口提供，用户端口上的 `/ops` 和 `/ops/api/` 仍返回 404。

- **构建**。使用 Node.js 24 或 26，在 `apps/ops-web/` 下依次执行 `npm ci`、`npm run build`。非容器部署可将 `NEXDESK_OPS_WEB_ROOT` 指向构建出的 `dist` 绝对路径，同时设置 `NEXDESK_OPS_LISTEN=127.0.0.1:54002`。本地直连管理端口时可留空 `NEXDESK_OPS_ORIGIN`。
- **开发**。以 `NEXDESK_OPS_LISTEN=127.0.0.1:54002`、`NEXDESK_OPS_ORIGIN=http://127.0.0.1:5174` 启动本地信令服务。在前端目录执行 `npm run dev`，访问 `http://127.0.0.1:5174`。Vite 仅代理 `/ops/api`，保留浏览器的 `Origin`。可用进程环境变量 `VITE_OPS_API_TARGET` 覆盖默认目标 `http://127.0.0.1:54002`。切回直接托管时恢复实际管理源。
- **验证**。在前端目录执行 `npm test`、`npm run lint`、`npm run format`。在仓库根目录执行 `cargo build -p nexdesk-signaling --locked` 后，回到前端目录执行 `npm run test:integration`。它使用临时数据库和刚构建的 `dist`，验证静态文件、SPA 回退、两端口隔离、Cookie 登录及治理写操作。默认使用主端口 54000，端口冲突时可设 `OPS_TEST_MAIN_PORT=0`。自定义 Rust 产物路径可用 `OPS_SIGNALING_BIN` 指定可执行文件。

## 忘记密码与重置码

1. 管理员通过可信渠道核实用户身份后，在「注册用户管理」点击钥匙图标，确认邮箱并签发重置码。`POST /ops/api/v1/users/{id}/reset-code` 只返回一次明文和到期时间。请立即安全交付，避免保存到工单或日志中。重发会使旧码失效，审计事件为 `user.reset_code`。
2. 用户在 24 小时内打开登录页的「忘记密码 / 使用重置码」，输入邮箱、重置码和新密码。浏览器本地生成新 AVK 并提交新密钥信封，`POST /api/v1/auth/reset-password` 与登录共享限流。无需 SMTP。
3. 成功后用户自动登录。旧会话、用户 WebSocket 和待领取的扫码或 CLI 授权失效。设备绑定保留，旧云金库条目清空，需在各电脑重新同步设备密码。用户仍知道原密码时，可在「我的账号」改密并保留金库。

## 账号、同步和配额

- 用户端使用 `/api/v1/auth/` 和 `/api/v1/user/`。注册默认为 `invite`，治理端可切换 `closed` 或 `open`。套餐默认值为免费版 5 台、12 Mbps、关闭 AI，专业版 50 台、50 Mbps、开启 AI，无限版使用 2147483647 台和 0 Mbps 表示无套餐上限、开启 AI。全局设备容量仍生效。带宽和 AI 为回传给客户端的权益数据，本阶段不修改 coturn 的逐用户限速。
- 注册和登录时可省略 `client_kind` 和 `client_label`，默认值分别为 `web` 和 `Web`。用户访问令牌有效 900 秒，刷新令牌有效 30 天。浏览器可使用 HttpOnly、SameSite=Lax Cookie，HTTPS 下加 Secure。刷新后两个旧令牌失效，用户 WebSocket 需用新令牌重连。用户通过 `GET /api/v1/ws/user` 订阅状态变更，重连后重新拉取 `me` 与 `devices` 快照。
- 扫码和 CLI 登录挑战有效 300 秒。已登录的审批端调用 `GET /api/v1/auth/device/lookup`，查询参数传 `code_id` 或 `user_code`（`XXXX-XXXX`）其中一个。仅待审批且未过期的挑战返回 `code_id`、`user_code`、`kind`、`client_label`、`ephemeral_pubkey` 和 `expires_at`。审批端核对客户端信息后，可用临时公钥封装 AVK，将 `sealed_avk` 随 `POST /api/v1/auth/device/{code_id}/approve` 提交。登录凭据只允许成功领取一次。代理访问日志需对路径和查询参数中的挑战 ID、短码、邀请码及会话路由脱敏。
- 绑定挑战有效 300 秒。用注册 Ed25519 私钥签名 `nexdesk/directory/bind/v1\n{origin}\n{user_id}\n{device_id}\n{nonce}` 的 UTF-8 字节，换行使用 LF，末尾不加换行。签名使用无填充 URL-safe Base64。强制转移仍须验签和检查配额。解绑和转移会清除旧主人该设备的 Vault 条目。
- 客户端自行加解密并以不含控制字符的文本传输密文、IV 和 nonce，建议使用 Base64。服务端按原文保存并回传，不能恢复 AVK。写入 Vault 时 `expected_revision=0` 表示仅新建，更新时传当前版本号，冲突返回 409。改密使用 `old_password`、`new_password`、`wrapped_avk`、`wrapped_avk_iv`，可同时更新盐和 KDF 版本，并用 `revoke_other_sessions` 吊销其他终端。

## 桌面账号与本机绑定

未登录时仍可使用识别码和局域网直连。侧栏账号名片使用当前目录的地址，切换目录会停止旧订阅，并尝试恢复对应地址的登录态。退出登录清除当前目录的本地会话。离线退出时，若服务端无法接收注销请求，可在恢复联网后通过其他已登录客户端撤销原会话。

1. 在「远程协助」选择「设备 ID」，等本机取得九位识别码，再点击「一键绑定本机」。强制转移须再次确认，会清除原账号的设备绑定和金库条目。
2. 设置设备 ID 安全密码时，桌面端在本机加密凭据库保存一份可用于同步的副本。只有勾选同步或主动点击同步按钮才会用账号密钥加密上传。旧版仅有 OPAQUE 验证记录的设备可先绑定，再到安全设置重新设置一次设备 ID 安全密码。临时密码和局域网接收密码不参与本机绑定同步。
3. 在「设备」选择带「已加密免密」标记的设备，可发起远控或文件连接。Rust 核对设备指纹并解密，Flutter 仅取得限时、单次使用的连接凭据编号。原有信任与被控端审批策略继续生效。手动输入密码连接成功后，可选择加密更新云金库。
4. 批准其他设备登录时，在账号详情输入该设备显示的八位授权码，确认设备名、类型和授权码均符合预期后再批准。对方将获得账号会话和解锁云金库所需的密钥。

主机向当前目录登记时附带主机名、操作系统及版本、应用版本。自托管反向代理应转发 `x-nexdesk-host-meta` 请求头，并避免将其写入访问日志。旧目录可忽略此请求头。

## SaaS 与中继

设置 `NEXDESK_AUTH_MODE=saas` 后，设备登记仍需主机签名和来源限额，免共享注册口令。只有主机确认分步配对后才签发 TURN。有效未封禁用户或绑定活跃账号的目标设备使用 900 秒凭据。其余访客按 `guest_turn_policy` 处理，`deny` 不发 TURN，`limited` 默认签发 120 秒凭据，`allow` 签发 900 秒凭据。强制中继下拒绝访客时返回 403。凭据时长不代表实际媒体吞吐量或会话时长。

向 `POST /ops/api/v1/relays/drain` 提交 `{"draining":true}` 可暂停新配对，已有路由继续完成。提交 `{"draining":false}` 可恢复，重启后默认恢复。节点状态和并发数以当前进程未过期的信令路由为准。1.0.0 主机在配对完成后不持续上报点对点媒体会话生命周期，目录无法据此统计仍在通话的实际连接数。
