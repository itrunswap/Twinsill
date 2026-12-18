# 自托管部署

一套服务提供设备目录、会话信令、浏览器页面和临时 TURN 凭据。桌面、浏览器、移动端和 CLI 使用同一个 HTTPS 地址。两种引擎均按可用路径选择直连或 TURN 中继。局域网的原生 IP 直连独立于这套服务。

桌面端在「设置 → 网络与代理 → 连接方式」同时设置主控和被控使用的传输引擎。Windows 和 macOS 在「自动」下优先使用 Native UDP。通过设备 ID 连接时，如果目录提供 TCP 或 TLS TURN 而 UDP 收集或连通性检查失败，主控端会用已核验的设备身份重新尝试一次 WebRTC，保留原有中继限制和授权要求。双方都需允许 WebRTC。手动指定引擎时不会自动切换。Linux、浏览器和移动端网页使用 WebRTC。

Tailscale、ZeroTier 等虚拟网卡可在局域网监听地址中选择 `100.64.0.0/10` 的本机地址。另一端用该地址和端口直连，无需公网中继。点对点接口通常不提供广播发现。运营商也会使用这个地址段，请先核对网卡归属和访问控制。

## 先在本机运行

从 [发行页](https://github.com/itrunswap/Twinsill/releases/latest) 下载与服务器操作系统对应的 `SelfHost` 包。Windows 解压后进入该目录，在 PowerShell 执行 `.\twinsill-signaling.exe`。Linux 解压后执行以下命令。

```sh
export NEXDESK_WEB_ROOT="$PWD/web"
./bin/twinsill-signaling
```

打开 `http://127.0.0.1:54000` 查看页面，访问 `/healthz` 应返回 `{"ok":true,"protocol":1}`。默认监听回环地址，设备数据库创建在当前工作目录。使用 `NEXDESK_SIGNAL_DB` 可指定持久化数据库路径。开发时把本机桌面端的自托管地址填为 `http://127.0.0.1:54000`。跨设备使用下列 HTTPS 部署。

## Linux Docker Compose

在 Linux 服务器安装 Docker Engine 和 Docker Compose 插件。准备两端都能解析的域名，将 DNS 指向服务器，并开放公网 HTTPS 所用的 TCP 443。Clone 源码后，在仓库根目录执行以下命令。

```sh
cp deploy/.env.example deploy/.env
chmod 600 deploy/.env
```

编辑 `deploy/.env`，把域名替换成自己的。

```dotenv
NEXDESK_HOST=desk.example.com
NEXDESK_HTTPS_PORT=443
NEXDESK_CADDYFILE=./Caddyfile.public
```

```sh
docker compose --env-file deploy/.env -f deploy/compose.yaml up -d --build
docker compose --env-file deploy/.env -f deploy/compose.yaml ps
curl -fsS https://desk.example.com/healthz
```

模板把目录数据保存在 `directory-data` 卷，目录监听地址仅在容器网络内。Caddy 的证书放在 `caddy-data` 卷。内网 CA 使用默认 `Caddyfile`，取出 `/data/caddy/pki/authorities/local/root.crt` 并在各客户端信任。外部 HTTPS 端口改为 9443 等非标准端口时，设置 `NEXDESK_HTTPS_PORT` 和包含端口的 `NEXDESK_SIGNAL_ORIGIN`，并配置可用的证书。[Caddy 自动 HTTPS](https://caddyserver.com/docs/automatic-https)

## Linux Nginx 与 systemd

适用于已有 Nginx 的服务器。下载并校验对应版本的 `Twinsill-<版本号>-SelfHost-Linux-x64.tar.gz`，放到当前目录。以下命令适用于 Debian/Ubuntu 上的首次部署。已有同名服务、目录或 Nginx 站点时，在复制前核对现有配置。

```sh
version=1.0.0
sudo apt-get install nginx certbot
getent passwd nexdesk >/dev/null || sudo useradd --system --no-create-home --user-group --shell /usr/sbin/nologin nexdesk
sudo install -d -m 755 "/opt/nexdesk/releases/$version" /var/lib/nexdesk-acme
sudo install -d -m 750 /etc/nexdesk
sudo tar -xzf "Twinsill-$version-SelfHost-Linux-x64.tar.gz" -C "/opt/nexdesk/releases/$version"
sudo ln -s "/opt/nexdesk/releases/$version" /opt/nexdesk/current
sudo install -m 644 /opt/nexdesk/current/nginx/nexdesk-signaling.service /etc/systemd/system/
sudo install -m 600 /dev/null /etc/nexdesk/signaling.env
sudoedit /etc/nexdesk/signaling.env
```

填入以下环境变量，用自己的 HTTPS 域名。继续使用现有注册库时，请保留原数据库路径。

```dotenv
NEXDESK_SIGNAL_LISTEN=127.0.0.1:54000
NEXDESK_SIGNAL_ORIGIN=https://desk.example.com
NEXDESK_SIGNAL_DB=/var/lib/nexdesk/directory.sqlite3
NEXDESK_WEB_ROOT=/opt/nexdesk/current/web
NEXDESK_TRUSTED_PROXY=127.0.0.1
NEXDESK_METRICS_LISTEN=127.0.0.1:54001
```

```sh
sudo systemctl daemon-reload
sudo systemctl enable --now nexdesk-signaling
curl -fsS http://127.0.0.1:54000/healthz
```

如果域名已有有效证书，使用包内的 `nginx/nexdesk.conf.example`，按实际情况替换域名与证书路径。首次使用 Certbot 可先仅启用模板的 80 端口 `server`，保留 `/.well-known/acme-challenge/` 的 webroot。开放 TCP 80，执行 `sudo nginx -t && sudo systemctl reload nginx`，再申请证书。

```sh
sudo certbot certonly --webroot -w /var/lib/nexdesk-acme -d desk.example.com
```

取得证书后，将完整模板放到 `/etc/nginx/conf.d/nexdesk.conf` 并按上面的域名、证书和代理地址调整。避免让同一域名的临时站点与正式站点同时加载。Nginx 需要转发 WebSocket 的 `Upgrade` 和 `Connection`，并覆盖 `X-NexDesk-Source`。加载站点后检查 HTTPS 页面和 API。使用 webroot 续期时应配置成功续期后的 Nginx reload。

```sh
sudo nginx -t && sudo systemctl reload nginx
curl -fsS https://desk.example.com/healthz
sudo journalctl -u nexdesk-signaling -n 50 --no-pager
```

`NEXDESK_TRUSTED_PROXY` 支持用逗号分隔的单个 IP 或 CIDR，例如 `172.30.88.2,10.0.0.0/8,::1/128`。只填写直接连接目录、会覆盖 `X-NexDesk-Source` 的受控代理地址。优先填写单个地址，避免信任整个客户端网段。未配置时按实际连接地址限流。

`54000` 和 `54001` 保持回环监听。公网访问经 HTTPS 入口。[Nginx WebSocket 代理](https://nginx.org/en/docs/http/websocket.html) · [Certbot webroot](https://eff-certbot.readthedocs.io/en/stable/using.html#webroot)

## 升级与回滚

先核对线上目录版本、数据库路径、Web 静态目录和服务管理方式。目录重启会中断当前信令连接，请在合适的维护窗口操作。保留现有域名、证书、TURN 配置、注册密钥和 SQLite 目录。

1. 从同一个发行版本获取目录程序与 Web 资源，核对 `SHA256SUMS.txt`。使用 Linux 自托管归档时，先在目标机器执行新程序的 `--version`，确认系统运行库兼容。
2. 用当前运行版本的 `twinsill-signaling backup DATABASE NEW_FILE` 获取在线 SQLite 快照。快照文件须位于受控目录并具有唯一文件名。
3. systemd 部署应在独立版本目录中解包。用 `systemctl cat nexdesk-signaling` 和 `readlink -f /opt/nexdesk/current` 确认既有单元与版本目录。核对新版本目录中的二进制位置满足现有 `ExecStart`，Web 目录满足现有 `NEXDESK_WEB_ROOT`。准备好后原子切换 `current` 符号链接，再重启目录服务。
4. Compose 部署在原项目中构建新的 `directory` 镜像。复用现有 `deploy/.env`、项目名和持久卷，保留升级前的目录镜像标识。仅升级目录服务时可用 `docker compose --env-file deploy/.env -f deploy/compose.yaml up -d --no-deps --build directory`。HTTPS 与 TURN 继续使用已有配置。
5. 验证进程运行的版本和内外网 `/healthz`，再请求首页引用的 JS、CSS 和 `/core/nexdesk_core_bg.wasm`，确认页面与目录是同一版本。任选已授权的设备验证注册与建立会话，启用 TURN 的部署另外确认跨网中继。

如果升级后的目录或 Web 资源检查失败，systemd 部署可将 `current` 链接切回升级前的目录并重启。Compose 部署可用上一目录镜像恢复同一个服务。保留原数据库和快照，只有确认数据库确实需要恢复时才停服务并恢复快照，避免覆盖升级后新增的注册。

## TURN 与跨网连接

被控端和主控端没有可用的 ICE 直连路径时，需要一个两端都能访问的 TURN 服务。Compose 可以使用附带的 coturn。在 `deploy/.env` 或目录进程环境里配置下面三个变量。

```dotenv
NEXDESK_ENROLLMENT_KEY=填写独立生成的至少32字节随机注册密钥
NEXDESK_TURN_URLS="turn:desk.example.com:3478?transport=udp turn:desk.example.com:3478?transport=tcp"
NEXDESK_TURN_SECRET=填写与coturn相同的至少32字节随机值
```

分别运行 `openssl rand -hex 32` 生成两个独立密钥。云防火墙和系统防火墙开放 3478 TCP/UDP，以及 49160–53255 UDP。该端口池含 4096 个端口。如果服务器在静态 NAT 后，按本机地址和公网地址设置 `NEXDESK_TURN_BIND_IP` 与 `NEXDESK_TURN_EXTERNAL_IP`，后者接受 `公网IP/内网IP`。独立 coturn 使用同一共享密钥和附带的 `deploy/turnserver.conf` 作为基线。

默认允许客户端通过 TCP 3478 连接 coturn。若出口仅允许 TLS，请移除 `deploy/turnserver.conf` 中的 `no-tls`，启用 `tls-listening-port=5349`、`cert` 和 `pkey`。将域名匹配的完整证书链和私钥以只读方式挂载到配置指定的位置，授予容器用户 65534 读取权限。开放 TCP 5349 并在 `NEXDESK_TURN_URLS` 追加 `turns:turn.example.com:5349?transport=tcp`，替换为实际域名。需要 TCP 443 时可将外部 443 转发到 5349，并同步修改 URL。请使用独立公网地址以免与 Caddy 冲突。若直接绑定 443，需确保进程有绑定低端口的权限。

WebRTC 经 TCP/TLS 访问 TURN 时仍可使用 UDP 中继端口池。仅在需要 RFC 6062 对端 TCP 中继时移除 `no-tcp-relay`，并同步开放相应 TCP 中继端口。参见 [coturn 示例配置](https://github.com/coturn/coturn/blob/master/examples/etc/turnserver.conf)。

TURN 默认每用户最多 4 个分配，实例总配额为 2048。临时凭据有效期为 900 秒，单次分配的最长租期为 600 秒。实际容量还受端口和带宽限制。

Windows 的「连接与媒体统计」显示最近的 Native UDP 故障。主控端与被控端在各自的 `%LOCALAPPDATA%\NexDesk\native-transport.log` 记录候选、桥接与会话结束事件。日志保留当前文件及一份轮转副本，每份上限 256 KiB。设置 `NEXDESK_DATA_DIR` 时，日志写入该目录。

附带的 coturn 配置默认禁止将流量转发到私网、链路本地地址和环回地址。对外服务应保留这些限制，并在出站防火墙中限制组织内部网段。内网专用部署若确实需要访问私网中继对端，可在独立的 TURN 实例上为受管地址添加精确的 `allowed-peer-ip`，再验证纯中继会话。

```sh
docker compose --env-file deploy/.env -f deploy/compose.yaml --profile turn up -d --build
```

新版目录在被控端核验配对证明后才发放临时 TURN 凭据。启用中继时应同时更新目录（含 Web 页面）、主控端和被控端。涉及旧客户端的会话在常规模式下仍可使用 ICE 直连。配置 TURN 后，未提供至少 32 字节的 `NEXDESK_ENROLLMENT_KEY` 时目录拒绝启动。仅在公开测试中可清空注册密钥并显式设置 `NEXDESK_ALLOW_OPEN_ENROLLMENT=1`。

HTTPS 目录下发的 ICE 地址在原生主控和被控端都会校验。默认拒绝回环、未指定、多播、链路本地和内网 IP 字面量。仅在信任的内网部署中，可在两端进程环境设置 `NEXDESK_ALLOW_PRIVATE_ICE=1`。本机回环 HTTP 调试自动允许。此检查不解析 DNS，部署时仍需限制出站访问。

升级后可以暂设 `NEXDESK_ICE_RELAY_ONLY=1`，重启目录，从不同网段建立会话并查看连接方式。该模式会要求旧客户端升级。完成后恢复默认 `0`，由 ICE 优先选用可达路径。

如果设备已在线且被控端同意，但会话停在等待画面，先从公网核对 TURN 的 TCP、UDP 3478，再检查中继 UDP 端口范围。`/healthz` 验证的是 HTTPS 目录和协议版本。TURN 在服务器内网可响应时，还要核对公网入口、云安全组和回程。会话统计出现所选传输路径并开始解码帧后，才算跑通媒体链路。

## 注册限额与撤销清理

每个 IPv4 地址或 IPv6 `/64` 每小时最多注册 10 台新设备，同时在线最多 16 台。现有设备重连不消耗新注册额度。WebSocket 注册响应须在 5 秒内到达。配对挑战和信令配对路由的后续步骤有效期均为 90 秒。

目录在启动时加载设备状态，每秒检查一次 SQLite 数据版本，有外部提交时刷新缓存。在线设备在 10 秒心跳时检查内存中的撤销状态。停止服务时使用 SIGTERM 或 Ctrl+C，让目录关闭连接并执行 WAL 检查点。

备份数据库后，可运行 `twinsill-signaling prune-revoked DATABASE --older-than-days 30` 清除撤销已满 30 天的记录。省略天数选项会清除全部撤销记录。旧库没有撤销时间的行从升级时间开始计算。清理同时删除该注册密钥的撤销记录，持有有效注册口令的设备可以重新注册。

## 客户端接入与维护

桌面端需要用户登录后运行。安装范围、Windows 服务状态、终端权限和 macOS 授权见[登录后接收与系统服务诊断](unattended-service.md)。

主窗口底栏的「已连接自托管服务」表示本机已登记。远程设备是否在线可单独通过 `GET /api/v1/devices/<设备ID>/presence` 确认。若目录健康而目标离线，请检查被控电脑是否已唤醒、邻窗 Twinsill 是否运行，以及两端是否使用同一服务。被控端在连续 45 秒没有收到信令消息后会重新注册，可从休眠或网络切换后残留的无响应连接中恢复。

1. 被控电脑在「设置 → 网络与代理」启用自托管，填写域名和 HTTPS 端口。主控桌面使用同一地址，浏览器或移动端打开同一 HTTPS 服务。
2. 确认设备 ID 在线，输入该 ID 和被控端显示的密码完成连接。单独测试局域网 IP 直连时使用被控端 IP、监听端口和 IP 模式密码。
3. 启用 TURN 或需要限制新设备注册时配置 `NEXDESK_ENROLLMENT_KEY`，并在首次注册的被控应用进程环境中提供同一值。
4. 保存部署配置、证书及数据库快照。按[升级与回滚](#升级与回滚)核对版本和站点健康。备份文件和配置中的密钥应存放在受控位置。
