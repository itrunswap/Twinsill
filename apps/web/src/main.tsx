import { StrictMode, useEffect, useRef, type ReactNode } from "react";
import { createRoot } from "react-dom/client";
import {
  ArrowLeft,
  CircleUserRound,
  Cloud,
  CloudOff,
  FolderOpen,
  LayoutGrid,
  LockKeyhole,
  Monitor,
  ScanLine,
  ShieldCheck,
  Zap,
} from "lucide-react";
import { AccountPage } from "./account";
import { useAccount, type SignedIn } from "./account-state";
import { Approval, useScanner } from "./approval";
import { useConnection, type Connection } from "./connection";
import { Devices, Wall } from "./devices";
import { embedded, go, useMobile, useRoute } from "./navigation";
import { Portal } from "./portal";
import { FilesPage, QuickConnect } from "./quick-connect";
import {
  Brand,
  deviceName,
  formatId,
  Loader,
  Modal,
  plan,
  quota,
  useTheme,
} from "./ui";
import { Workspace } from "./workspace";
import { TerminalPanel } from "./terminal";
import "./style.css";
import "./desk.css";
import "./dashboard.css";
import "./session.css";

export { Workspace };

const pages = [
  ["/devices", "我的设备", "设备", Monitor],
  ["/quick", "快速连接", "快连", Zap],
  ["/wall", "我的屏幕墙", "屏幕墙", LayoutGrid],
  ["/files", "文件中心", "文件", FolderOpen],
  ["/approve", "登录审批", "审批", ScanLine],
  ["/account", "我的账号", "我的", CircleUserRound],
] as const;
function Navigation({ path, account }: { path: string; account: SignedIn }) {
  const { user } = account;
  return (
    <>
      <aside className="sidebar">
        <Brand />
        <small>个人工作台</small>
        <nav>
          {pages.map(([url, label, , Icon]) => (
            <button
              key={url}
              aria-current={url === path ? "page" : undefined}
              onClick={() => go(url)}
            >
              <Icon />
              {label}
            </button>
          ))}
        </nav>
        <div className="sidebar-end">
          <div className="plan">
            <div className="spread">
              <strong>{plan(user)}</strong>
              <span>AI {user.ai_enabled ? "已启用" : "未启用"}</span>
            </div>
            <div className="spread">
              <span>设备配额</span>
              <span>
                {user.bound_devices} / {quota(user)}
              </span>
            </div>
            <progress
              aria-label="已绑定设备"
              value={user.bound_devices}
              max={user.max_devices || 1}
            />
          </div>
          <button className="plain owner" onClick={() => go("/account")}>
            <span className="avatar">{user.display_name.slice(0, 1)}</span>
            <div>
              <strong>{user.display_name}</strong>
              <small>{user.email}</small>
            </div>
          </button>
        </div>
      </aside>
      <nav className="bottom-nav">
        {pages.map(
          ([url, , short, Icon]) =>
            url !== "/approve" &&
            url !== "/wall" && (
              <button
                key={url}
                aria-current={
                  url ===
                  (path === "/wall"
                    ? "/devices"
                    : path === "/approve"
                      ? "/account"
                      : path)
                    ? "page"
                    : undefined
                }
                onClick={() => go(url)}
              >
                <Icon />
                {short}
              </button>
            ),
        )}
      </nav>
    </>
  );
}

function Dashboard({
  account,
  connection,
  route,
  theme,
}: {
  account: SignedIn;
  connection: Connection;
  route: URL;
  theme: ReactNode;
}) {
  const path = route.pathname;
  const title = pages.find(([url]) => url === path)?.[1];
  return (
    <div className="dashboard">
      <Navigation account={account} path={path} />
      <div className="desk">
        <header className="topbar">
          <h1>{title}</h1>
          <div className="row">
            <span
              className="connectivity"
              title={account.live ? "实时同步已连接" : "正在重新连接"}
            >
              {account.live ? <Cloud /> : <CloudOff />}
              <span>{account.live ? "实时同步" : "正在重连"}</span>
            </span>
            <button
              className="square"
              title={account.avk ? "金库已解锁" : "解锁金库"}
              aria-label={account.avk ? "金库已解锁" : "解锁金库"}
              onClick={() => go("/account")}
            >
              {account.avk ? <ShieldCheck /> : <LockKeyhole />}
            </button>
            {theme}
            <button
              className="primary header-scan"
              aria-label="扫码或输入授权码"
              onClick={() => go("/approve")}
            >
              <ScanLine />
              <span>批准登录</span>
            </button>
          </div>
        </header>
        <main className="content">
          {path === "/devices" && (
            <Devices account={account} connection={connection} />
          )}
          {path === "/quick" && (
            <section className="card narrow stack">
              <h2>
                <Zap />
                连接另一台设备
              </h2>
              <p>请向对方获取识别码和连接密码。</p>
              <QuickConnect connection={connection} />
            </section>
          )}
          {path === "/wall" && (
            <Wall account={account} connection={connection} />
          )}
          {path === "/files" && (
            <FilesPage devices={account.devices} connection={connection} />
          )}
          {path === "/account" && <AccountPage account={account} />}
          {path === "/approve" && (
            <Approval key={route.href} account={account} url={route} />
          )}
        </main>
      </div>
    </div>
  );
}

function App() {
  const route = useRoute();
  const path = route.pathname;
  const mobile = useMobile();
  const theme = useTheme();
  const account = useAccount();
  useScanner(account.notify);
  const connection = useConnection(account, path);
  const { user, ready } = account;
  const pending = useRef("");
  const sessionId = path.match(/^\/session\/(\d{9})$/u)?.[1];
  const terminalId = path.match(/^\/terminal\/(\d{9})$/u)?.[1];
  const gateway =
    path === "/login" || path === "/register" || path === "/guest";
  useEffect(() => {
    if (!ready || sessionId || terminalId || path === "/files") return;
    if (user) {
      if (gateway || !pages.some(([url]) => url === path)) {
        go(pending.current || "/devices", true);
        pending.current = "";
      }
    } else if (!gateway && path !== "/quick") {
      if (path === "/approve") pending.current = path + route.search;
      go("/login", true);
    }
  }, [ready, user, path, sessionId, terminalId, route]);
  useEffect(() => {
    if (!sessionId) return;
    return () => {
      if (document.fullscreenElement)
        void document.exitFullscreen().catch(() => {});
    };
  }, [sessionId]);

  if (account.failure)
    return (
      <div className="stage">
        <div className="card stack">
          <Brand />
          <p role="alert">{account.failure}</p>
          <button onClick={() => location.reload()}>重试</button>
        </div>
      </div>
    );
  if (!ready)
    return (
      <div className="stage">
        <Loader label="正在打开邻窗" />
      </div>
    );
  const back = () => {
    connection.cancel();
    go(user ? "/devices" : "/guest", true);
  };
  const session = connection.session;
  const bound = account.devices.find(
    (d) => d.device_id === (terminalId ?? sessionId),
  );
  const signed = user ? { ...account, user } : undefined;
  let view: ReactNode;
  if (terminalId) {
    view = (
      <main className="terminal-page">
        <TerminalPanel
          key={terminalId}
          name={bound ? deviceName(bound) : formatId(terminalId)}
          theme={theme}
          remote={
            session?.remote.device === terminalId &&
            session.remote.purpose.kind === "shell"
              ? session.remote
              : undefined
          }
          pending={connection.connecting}
          status={connection.status}
          connect={() =>
            void connection.request({
              kind: "shell",
              device: terminalId,
              bound,
            })
          }
          close={back}
        />
      </main>
    );
  } else if (sessionId) {
    view =
      session &&
      session.remote.purpose.kind === "desktop" &&
      session.remote.device === sessionId ? (
        <main className="shell shell-session">
          <Workspace
            mobile={mobile}
            session={session.remote}
            name={bound ? deviceName(bound) : formatId(sessionId)}
            state={connection.desktop}
            credential={connection.credential}
            cancel={back}
          />
        </main>
      ) : (
        <main className="stage">
          <section className="card stack narrow">
            <Brand />
            <h2>
              {bound ? deviceName(bound) : "远程桌面"} · {formatId(sessionId)}
            </h2>
            {connection.connecting ? (
              <Loader label={connection.status} />
            ) : (
              <>
                {connection.status && <p role="status">{connection.status}</p>}
                <QuickConnect connection={connection} device={sessionId} />
              </>
            )}
            <button onClick={back}>
              <ArrowLeft />
              {connection.connecting ? "取消连接" : "返回"}
            </button>
          </section>
        </main>
      );
  } else if (signed)
    view = (
      <Dashboard
        account={signed}
        connection={connection}
        route={route}
        theme={theme}
      />
    );
  else if (path === "/files")
    view = (
      <main className="guest-files content stack">
        <div className="spread">
          <Brand />
          <button onClick={back}>返回访客直连</button>
        </div>
        <FilesPage connection={connection} devices={[]} />
      </main>
    );
  else
    view = (
      <Portal
        account={account}
        route={route}
        connection={connection}
        theme={theme}
      />
    );
  return (
    <div
      className={[
        mobile ? "mobile-client" : "",
        embedded ? "embedded-client" : "",
      ].join(" ")}
    >
      <div inert={connection.modalOpen || account.banned}>{view}</div>
      {connection.dialogs}
      {account.notice && (
        <output role="status" className="toast">
          {account.notice}
        </output>
      )}
      {account.banned && (
        <Modal title="账号已被封禁" close={account.dismissBan}>
          <p>当前登录和远程会话已退出，请联系平台管理员。</p>
          <button onClick={account.dismissBan}>知道了</button>
        </Modal>
      )}
    </div>
  );
}

const container = document.getElementById("root");
if (container)
  createRoot(container).render(
    <StrictMode>
      <App />
    </StrictMode>,
  );
