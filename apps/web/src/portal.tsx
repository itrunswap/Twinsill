import { useEffect, useRef, useState, type ReactNode } from "react";
import {
  ArrowRight,
  Check,
  KeyRound,
  Laptop,
  Link2,
  LockKeyhole,
  Monitor,
  QrCode,
  RefreshCw,
  ShieldCheck,
  Smartphone,
  UserRoundPlus,
} from "lucide-react";
import { QRCodeSVG } from "qrcode.react";
import {
  ApiError,
  type Flow,
  type Login,
  type Poll,
  type User,
  message,
} from "./api";
import type { Account } from "./account-state";
import type { Connection } from "./connection";
import {
  createEphemeralKey,
  createVault,
  unsealAvk,
  unwrapAvk,
  type Avk,
} from "./vault-crypto";
import { Brand, Loader, Password } from "./ui";
import { go } from "./navigation";
import { QuickConnect } from "./quick-connect";
import { qrLink } from "./device-flow";

function QrLogin({ account }: { account: Account }) {
  const [version, refresh] = useState(0);
  const [flow, set] = useState<Flow>();
  const [left, tick] = useState(0);
  const [error, fail] = useState("");
  const { api, accept } = account;
  useEffect(() => {
    const controller = new AbortController();
    const { signal } = controller;
    let timer: number, clock: number;
    set(undefined);
    fail("");
    async function start() {
      const pair = await createEphemeralKey();
      signal.throwIfAborted();
      const flow = await api.publicRequest<Flow>(
        "/auth/device/start",
        {
          kind: "web_qr",
          client_label: "Twinsill Web · " + (navigator.platform || "浏览器"),
          ephemeral_pubkey: pair.ephemeral_pubkey,
        },
        signal,
      );
      if (signal.aborted) return;
      set(flow);
      const expires = Date.now() + flow.expires_in * 1000;
      tick(flow.expires_in);
      clock = window.setInterval(() => {
        const next = Math.max(0, Math.ceil((expires - Date.now()) / 1000));
        tick(next);
        if (!next) clearInterval(clock);
      }, 1000);
      async function poll() {
        try {
          if (signal.aborted || Date.now() > expires) return;
          const result = await api.publicRequest<Poll>(
            "/auth/device/" + encodeURIComponent(flow.code_id) + "/poll",
            undefined,
            signal,
          );
          if (signal.aborted) return;
          if (result.status === "pending") {
            timer = window.setTimeout(poll, 2000);
            return;
          }
          clearInterval(clock);
          if (result.status === "approved") {
            try {
              if (!result.sealed_avk) throw new Error("未收到加密金库密钥。");
              const key = await unsealAvk(pair.privateKey, result.sealed_avk);
              if (signal.aborted) key.fill(0);
              else accept(result.user, key);
            } catch {
              await api.publicRequest("/auth/logout", {});
              throw new Error("无法验证扫码密钥，请刷新二维码后重试。");
            }
          } else tick(0);
        } catch (error) {
          if (!signal.aborted) fail(message(error));
        }
      }
      timer = window.setTimeout(poll, 2000);
    }
    void start().catch((error) => {
      if (!signal.aborted) fail(message(error));
    });
    return () => {
      controller.abort();
      clearInterval(clock);
      clearTimeout(timer);
    };
  }, [api, accept, version]);
  return (
    <div className="qr-box stack">
      {error ? (
        <div role="alert">{error}</div>
      ) : !flow ? (
        <Loader label="正在创建安全登录请求" />
      ) : !left ? (
        <p>二维码已过期</p>
      ) : (
        <>
          <div className="qr">
            <QRCodeSVG
              size={190}
              level="M"
              marginSize={4}
              title="邻窗登录二维码"
              value={qrLink(flow)}
            />
          </div>
          <strong className="code">{flow.user_code}</strong>
          <p>
            在已登录的邻窗中扫码，或输入上方授权码。
            <br />
            请核对设备后批准，剩余 {Math.floor(left / 60)} 分 {left % 60} 秒。
          </p>
        </>
      )}
      <button onClick={() => refresh((v) => v + 1)}>
        <RefreshCw />
        刷新二维码
      </button>
    </div>
  );
}

function Credentials({
  account,
  action,
}: {
  account: Account;
  action: "login" | "register" | "reset";
}) {
  const register = action === "register";
  const reset = action === "reset";
  const [error, fail] = useState("");
  const [busy, setBusy] = useState(false);
  const pending = useRef<AbortController | null>(null);
  useEffect(() => () => pending.current?.abort(), []);
  const mode = account.config?.registration_mode;
  if (register && mode === "closed")
    return <div className="inset">平台当前暂未开放新注册</div>;
  async function submit(fields: FormData) {
    const controller = new AbortController();
    pending.current = controller;
    const { signal } = controller;
    const password = String(fields.get("password"));
    const email = String(fields.get("email")).trim();
    const api = account.api;
    let key: Avk | undefined;
    setBusy(true);
    fail("");
    try {
      if (!crypto.subtle)
        throw new Error("请通过 HTTPS 或本机安全地址访问邻窗。");
      let user: User;
      if (register || reset) {
        const { avk, vault } = await createVault(password);
        key = avk;
        signal.throwIfAborted();
        const credentials = reset
          ? {
              reset_code: String(fields.get("reset_code")).trim(),
              new_password: password,
            }
          : {
              password,
              display_name: String(fields.get("name")).trim(),
              invite_code: fields.get("invite")?.toString().trim(),
            };
        const result = await api.publicRequest<{ user: User }>(
          reset ? "/auth/reset-password" : "/auth/register",
          { email, ...credentials, ...vault },
          signal,
        );
        user = result.user;
      } else {
        const result = await api.publicRequest<Login>(
          "/auth/login",
          {
            email,
            password,
          },
          signal,
        );
        user = result.user;
        try {
          key = await unwrapAvk(result.vault, password);
        } catch {
          if (signal.aborted) return;
          // An older client may have written an unsupported wrapper. Never overwrite it.
          account.accept(user);
          account.notify("金库未能解锁，可手工输入设备密码。");
          return;
        }
      }
      if (signal.aborted) key.fill(0);
      else {
        account.accept(user, key);
        if (reset)
          account.notify(
            "密码已重置，如需免密连接请在各电脑端重新同步设备密码",
          );
      }
    } catch (error) {
      key?.fill(0);
      if (!signal.aborted)
        fail(
          reset && error instanceof ApiError && error.status === 401
            ? "邮箱或重置码无效，请核对输入或向管理员申请新码。"
            : message(error),
        );
    } finally {
      pending.current = null;
      if (!signal.aborted) setBusy(false);
    }
  }
  return (
    <form
      className="stack"
      onSubmit={(e) => {
        e.preventDefault();
        if (!busy) void submit(new FormData(e.currentTarget));
      }}
    >
      {register && (
        <label className="field">
          显示名称
          <input
            name="name"
            autoComplete="nickname"
            required
            maxLength={48}
            placeholder="如何称呼你"
          />
        </label>
      )}
      <label className="field">
        邮箱地址
        <input
          name="email"
          type="email"
          autoComplete="username"
          required
          placeholder="name@example.com"
        />
      </label>
      {reset && (
        <label className="field">
          一次性重置码
          <input
            name="reset_code"
            autoComplete="one-time-code"
            autoCapitalize="none"
            spellCheck={false}
            required
            placeholder="输入管理员签发的重置码"
          />
        </label>
      )}
      <Password
        create={register || reset}
        label={reset ? "新登录密码" : undefined}
      />
      {reset && (
        <p className="inset">
          重置后将清空旧云金库中的设备密码，保留设备绑定。其他已登录设备会退出账号。
        </p>
      )}
      {register && mode === "invite" && (
        <label className="field">
          平台邀请码
          <input name="invite" required placeholder="请输入平台邀请码" />
        </label>
      )}
      {error && <div role="alert">{error}</div>}
      <button className="primary wide" disabled={busy}>
        {busy
          ? "正在验证"
          : reset
            ? "重置密码并登录"
            : register
              ? "注册并进入工作台"
              : "登录工作台"}
        <ArrowRight />
      </button>
      {!register && (
        <button
          className="plain link-btn"
          type="button"
          disabled={busy}
          onClick={() => go(reset ? "/login" : "/login?mode=reset")}
        >
          {reset ? "返回密码登录" : "忘记密码 / 使用重置码"}
        </button>
      )}
    </form>
  );
}

const tabs = [
  ["/login", "密码登录", KeyRound],
  ["/register", "注册账号", UserRoundPlus],
  ["/login?mode=qr", "扫码登录", QrCode],
  ["/guest", "访客直连", Link2],
] as const;

function Illustration() {
  return (
    <div className="illustration" aria-hidden="true">
      <div className="orbit" />
      <div className="orbit small-orbit" />
      <div className="art-screen">
        <div className="art-top">
          <i />
          <i />
          <i />
        </div>
        <div className="wallpaper">
          <span />
          <span />
          <span />
        </div>
        <div className="art-cursor" />
      </div>
      <div className="art-base" />
      <div className="art-phone">
        <div className="wallpaper">
          <span />
          <span />
          <span />
        </div>
        <i />
      </div>
      <div className="art-badge">
        <ShieldCheck />
        端到端加密 <Check />
      </div>
    </div>
  );
}

export function Portal({
  route,
  account,
  connection,
  theme,
}: {
  route: URL;
  account: Account;
  connection: Connection;
  theme: ReactNode;
}) {
  const page =
    route.pathname === "/register"
      ? 1
      : route.pathname === "/guest" || route.pathname === "/quick"
        ? 3
        : route.searchParams.get("mode") === "qr"
          ? 2
          : route.searchParams.get("mode") === "reset"
            ? 4
            : 0;
  return (
    <main className="portal">
      <aside className="hero">
        <Brand />
        <div className="hero-content">
          <div className="hero-kicker">
            <span /> TWINSILL • REMOTE DESKTOP
          </div>
          <h1>
            设备在远方，
            <br />
            操作近在眼前。
          </h1>
          <p>从浏览器连接你的电脑，随时继续手边的工作。</p>
          <Illustration />
        </div>
        <div className="hero-end">
          <Monitor />
          <Laptop />
          <Smartphone />
          跨设备访问
        </div>
      </aside>
      <section className="auth-pane">
        <div className="portal-top">
          <Brand />
          {theme}
        </div>
        <div className="auth-body">
          <h2>
            {
              [
                "欢迎回来",
                "创建邻窗账号",
                "扫码登录",
                "连接远端设备",
                "重置登录密码",
              ][page]
            }
          </h2>
          <p>
            {
              [
                "登录后管理设备、远程桌面和文件。",
                "创建账号，同步你的设备与加密金库。",
                "请使用已登录的设备确认本次请求。",
                "无需登录，输入对方提供的识别码与密码。",
                "请向平台管理员申请一次性重置码，在 24 小时内使用。",
              ][page]
            }
          </p>
          <nav className="segmented auth-tabs" aria-label="访问方式">
            {tabs.map(([url, label, Icon], index) => (
              <button
                key={url}
                aria-pressed={index === (page === 4 ? 0 : page)}
                onClick={() => go(url)}
              >
                <Icon />
                {label}
              </button>
            ))}
          </nav>
          {page === 3 ? (
            <QuickConnect connection={connection} />
          ) : page === 2 ? (
            <QrLogin account={account} />
          ) : (
            <Credentials
              key={page}
              account={account}
              action={page === 4 ? "reset" : page === 1 ? "register" : "login"}
            />
          )}
          <div className="disclaimer">
            <LockKeyhole />
            {page === 3
              ? "仅连接你信任并获准访问的设备"
              : "设备密码在本地加密后同步"}
          </div>
        </div>
      </section>
    </main>
  );
}
