import { useCallback, useEffect, useState } from "react";
import {
  ArrowRight,
  Check,
  KeyRound,
  Laptop,
  LockKeyhole,
  LogOut,
  ScanLine,
  ShieldCheck,
  Smartphone,
  Terminal,
  UnlockKeyhole,
  Vault,
} from "lucide-react";
import { message, type Sessions } from "./api";
import { wrapAvk } from "./vault-crypto";
import type { SignedIn } from "./account-state";
import { go } from "./navigation";
import { dateTime, Loader, Password, plan, quota } from "./ui";

export function Unlock({ account }: { account: SignedIn }) {
  const [error, fail] = useState("");
  const [busy, set] = useState(false);
  return (
    <form
      className="stack"
      onSubmit={async (e) => {
        e.preventDefault();
        if (busy) return;
        set(true);
        fail("");
        try {
          await account.unlock(
            String(new FormData(e.currentTarget).get("password")),
          );
          account.notify("本地金库已解锁。");
        } catch (error) {
          fail(message(error));
        } finally {
          set(false);
        }
      }}
    >
      <Password label="输入登录密码解锁本地金库" />
      {error && <div role="alert">{error}</div>}
      <button disabled={busy}>
        <UnlockKeyhole />
        解锁金库
      </button>
    </form>
  );
}

function ChangePassword({
  account,
  refresh,
}: {
  account: SignedIn;
  refresh: () => void;
}) {
  const [busy, set] = useState(false);
  const [error, fail] = useState("");
  return (
    <form
      className="stack card"
      onSubmit={async (e) => {
        e.preventDefault();
        if (busy) return;
        const form = e.currentTarget;
        const fields = new FormData(form);
        const old_password = String(fields.get("old"));
        const new_password = String(fields.get("password"));
        if (new_password !== fields.get("confirm")) {
          fail("两次输入的新密码不一致。");
          return;
        }
        if (new_password === old_password) {
          fail("请输入与旧密码不同的新密码。");
          return;
        }
        fail("");
        set(true);
        try {
          const key = account.avk ?? (await account.unlock(old_password));
          const vault = await wrapAvk(key, new_password);
          await account.api.request("/auth/change-password", "POST", {
            old_password,
            new_password,
            revoke_other_sessions: fields.has("revoke"),
            ...vault,
          });
          form.reset();
          refresh();
          account.notify("登录密码已更改，金库密钥已重新包装。");
        } catch (error) {
          fail(message(error));
        } finally {
          set(false);
        }
      }}
    >
      <h2>
        <KeyRound />
        修改登录密码
      </h2>
      <Password name="old" label="当前登录密码" />
      <Password create label="新密码" />
      <Password name="confirm" create label="确认新密码" />
      <label className="check">
        <input type="checkbox" name="revoke" />
        同时踢出其他终端
      </label>
      {error && <div role="alert">{error}</div>}
      <button className="primary" disabled={busy}>
        {busy ? "正在更新" : "确认修改"}
      </button>
    </form>
  );
}

export function AccountPage({ account }: { account: SignedIn }) {
  const { user, api, avk } = account;
  const [data, set] = useState<Sessions>();
  const [error, fail] = useState("");
  const [pending, busy] = useState("");
  const refresh = useCallback(() => {
    fail("");
    void api
      .request<Sessions>("/auth/sessions")
      .then(set, (error) => fail(message(error)));
  }, [api]);
  useEffect(() => refresh(), [refresh]);
  async function revoke(id: string) {
    busy(id);
    try {
      await api.request("/auth/sessions/" + encodeURIComponent(id), "DELETE");
      refresh();
    } catch (error) {
      fail(message(error));
    } finally {
      busy("");
    }
  }
  return (
    <div className="account-grid">
      <div className="card profile">
        <div className="spread">
          <div className="row">
            <span className="avatar">{user.display_name.slice(0, 1)}</span>
            <div>
              <h2>{user.display_name}</h2>
              <span className="muted">{user.email}</span>
            </div>
          </div>
          <button onClick={() => void account.logout()}>
            <LogOut />
            退出登录
          </button>
        </div>
        <div className="facts">
          <div>
            <small>当前套餐</small>
            <strong>{plan(user)}</strong>
          </div>
          <div>
            <small>设备配额</small>
            <strong>
              {user.bound_devices} / {quota(user)}
            </strong>
          </div>
          <div>
            <small>中继带宽</small>
            <strong>
              {user.relay_bw_mbps ? user.relay_bw_mbps + " Mbps" : "不限"}
            </strong>
          </div>
          <div>
            <small>AI 功能</small>
            <strong>{user.ai_enabled ? "已启用" : "未启用"}</strong>
          </div>
        </div>
      </div>
      <div className="stack">
        <section className="card stack">
          <div className="spread">
            <h2>
              <Vault />
              端到端加密金库
            </h2>
            <span className="badge">
              {avk ? (
                <>
                  <UnlockKeyhole />
                  已解锁
                </>
              ) : (
                <>
                  <LockKeyhole />
                  已锁定
                </>
              )}
            </span>
          </div>
          <p>金库密钥只在此页面的内存中使用，刷新后需重新解锁。</p>
          {!avk && <Unlock account={account} />}
        </section>
        <button className="card scan-link" onClick={() => go("/approve")}>
          <ScanLine />
          扫码或输入授权码批准登录
          <ArrowRight />
        </button>
        <section className="card stack">
          <div className="spread">
            <h2>
              <ShieldCheck />
              已登录终端
            </h2>
            <button className="plain link-btn" onClick={refresh}>
              刷新
            </button>
          </div>
          {error ? (
            <div role="alert">{error}</div>
          ) : !data ? (
            <Loader />
          ) : (
            data.sessions.map((s) => (
              <div className="session-row" key={s.id}>
                {/cli/u.test(s.client_kind) ? (
                  <Terminal />
                ) : /mobile|android|ios/u.test(s.client_kind) ? (
                  <Smartphone />
                ) : (
                  <Laptop />
                )}
                <div>
                  <strong>{s.client_label || s.client_kind}</strong>
                  <small>
                    {s.client_kind} · {s.ip_masked}
                  </small>
                  <small>最近活动 {dateTime(s.last_used_at)}</small>
                </div>
                {s.id === data.current_session_id ? (
                  <span className="badge">
                    <Check />
                    当前会话
                  </span>
                ) : (
                  <button
                    disabled={!!pending}
                    className="end"
                    onClick={() => void revoke(s.id)}
                  >
                    踢出
                  </button>
                )}
              </div>
            ))
          )}
        </section>
      </div>
      <ChangePassword account={account} refresh={refresh} />
    </div>
  );
}
