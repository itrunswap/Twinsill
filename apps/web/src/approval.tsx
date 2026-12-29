import { useEffect, useRef, useState } from "react";
import {
  CheckCircle,
  ScanLine,
  Search,
  ShieldCheck,
  Smartphone,
} from "lucide-react";
import type { SignedIn } from "./account-state";
import { type Challenge, message } from "./api";
import { lookup, scanTarget } from "./device-flow";
import { go } from "./navigation";
import { sealAvk } from "./vault-crypto";
import { Unlock } from "./account";
import { dateTime } from "./ui";

declare global {
  interface Window {
    nexdeskMobileScan?: (uri: string) => void;
  }
}

// The native wrapper may handle the cancelable request and call this hook
// with the scanned URI. Scanning only opens a preview, never approval.
export function useScanner(notify: (text: string) => void) {
  useEffect(() => {
    function scan(uri: string) {
      try {
        go(scanTarget(uri));
      } catch {
        notify("无法识别，请扫描邻窗登录二维码。");
      }
    }
    window.nexdeskMobileScan = scan;
    return () => {
      if (window.nexdeskMobileScan === scan) delete window.nexdeskMobileScan;
    };
  }, [notify]);
}

export function Approval({ account, url }: { account: SignedIn; url: URL }) {
  const [code, input] = useState(url.searchParams.get("user_code") ?? "");
  const [challenge, show] = useState<Challenge>();
  const [error, fail] = useState("");
  const [searching, search] = useState(false);
  const [approving, approve] = useState(false);
  const [complete, done] = useState(false);
  const [expired, setExpired] = useState(false);
  const query = useRef<AbortController | null>(null);

  async function find(id: string | null, value: string) {
    query.current?.abort();
    const controller = new AbortController();
    query.current = controller;
    fail("");
    search(true);
    show(undefined);
    done(false);
    try {
      const found = await lookup(account.api, id, value, controller.signal);
      if (controller.signal.aborted) return;
      input(found.user_code);
      show(found);
    } catch (error) {
      if (!controller.signal.aborted) fail(message(error));
    } finally {
      if (!controller.signal.aborted) search(false);
    }
  }

  useEffect(() => {
    const id = url.searchParams.get("code_id");
    const value = url.searchParams.get("user_code") ?? "";
    if (id || value) void find(id, value);
    return () => query.current?.abort();
  }, [url]);
  useEffect(() => {
    setExpired(false);
    if (!challenge) return;
    const timer = setTimeout(
      () => setExpired(true),
      Math.max(0, challenge.expires_at * 1000 - Date.now()),
    );
    return () => clearTimeout(timer);
  }, [challenge]);

  async function confirm() {
    if (!account.avk || !challenge?.ephemeral_pubkey || approving || expired)
      return;
    fail("");
    approve(true);
    try {
      const sealed_avk = await sealAvk(account.avk, challenge.ephemeral_pubkey);
      await account.api.request(
        "/auth/device/" + encodeURIComponent(challenge.code_id) + "/approve",
        "POST",
        { user_code: challenge.user_code, sealed_avk },
      );
      done(true);
      show(undefined);
      input("");
    } catch (error) {
      fail(message(error));
    } finally {
      approve(false);
    }
  }
  return (
    <section className="card approval stack">
      <div className="empty-icon">
        <Smartphone />
      </div>
      <h2>批准其他设备登录</h2>
      <p>输入申请端的 8 位授权码，或用手机扫描邻窗二维码。</p>
      <form
        className="stack"
        onSubmit={(e) => {
          e.preventDefault();
          void find(null, code);
        }}
      >
        <input
          className="code"
          value={code}
          autoCapitalize="characters"
          autoComplete="one-time-code"
          required
          aria-label="授权码"
          placeholder="XXXX-XXXX"
          maxLength={12}
          disabled={approving}
          onChange={(e) => {
            query.current?.abort();
            search(false);
            input(e.target.value.toUpperCase());
            show(undefined);
            done(false);
            fail("");
          }}
        />
        <div className="row">
          <button className="primary" disabled={searching || approving}>
            <Search />
            查询请求
          </button>
          <button
            type="button"
            disabled={approving}
            onClick={() => {
              if (
                window.dispatchEvent(
                  new Event("nexdesk:scan", { cancelable: true }),
                )
              )
                account.notify("请使用支持扫码的手机端，或手动输入授权码。");
            }}
          >
            <ScanLine />
            扫码批准
          </button>
        </div>
      </form>
      {challenge && (
        <div className="stack inset">
          <h3>{challenge.client_label}</h3>
          <div className="spread">
            <span>
              {challenge.kind === "web_qr" ? "网页扫码登录" : "CLI 终端登录"}
            </span>
            <strong>{challenge.user_code}</strong>
          </div>
          <span>到期时间 {dateTime(challenge.expires_at)}</span>
          {expired ? (
            <div role="alert">请求已过期，请重新申请。</div>
          ) : (
            <>
              <p>
                请核对申请端和授权码。批准后，该设备将能访问你的账号和加密金库。
              </p>
              {account.avk ? (
                <button
                  className="primary"
                  disabled={approving}
                  onClick={() => void confirm()}
                >
                  <ShieldCheck />
                  确认批准登录
                </button>
              ) : (
                <Unlock account={account} />
              )}
            </>
          )}
        </div>
      )}
      {error && <div role="alert">{error}</div>}
      {complete && (
        <div className="inset row" role="status">
          <CheckCircle />
          已批准登录，请回到申请端继续。
        </div>
      )}
    </section>
  );
}
