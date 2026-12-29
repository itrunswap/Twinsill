import { useState, type ReactNode } from "react";
import { ArrowRight, LoaderCircle, UserRound } from "lucide-react";
import { ApiError, request } from "../api.ts";
import { Brand, WindowStack } from "../brand.tsx";
import { useTask } from "../hooks.ts";
import { PasswordField, TotpField } from "../SecurityFields.tsx";
import type { Admin, LoginResult } from "../types.ts";
import { Alert, Icon } from "../ui.tsx";

export function Login({
  onLogin,
  tools,
  expired,
}: {
  onLogin: (admin: Admin) => void;
  tools: ReactNode;
  expired: boolean;
}) {
  const [challenge, setChallenge] = useState<Extract<LoginResult, { totp_required: true }>>();
  const [username, setUsername] = useState("");
  const { run, busy, error, clearError } = useTask();
  async function submit(form: HTMLFormElement) {
    const fields = new FormData(form);
    if (challenge) {
      try {
        const { admin } = await request<{ admin: Admin }>("/auth/login/totp", "POST", {
          challenge_token: challenge.challenge_token,
          totp: fields.get("totp"),
        });
        onLogin(admin);
      } catch (e) {
        if (e instanceof ApiError && e.code === "challenge_expired") {
          setChallenge(undefined);
        } else {
          form.reset();
          form.querySelector("input")?.focus();
        }
        throw e;
      }
      return;
    }
    const result = await request<LoginResult>("/auth/login", "POST", {
      username: username.trim(),
      password: fields.get("password"),
    });
    if ("totp_required" in result) {
      form.reset();
      setChallenge(result);
    } else {
      onLogin(result.admin);
    }
  }

  return (
    <div className="login-page">
      <header>
        <Brand />
        {tools}
      </header>
      <main className="login-main">
        <div className="login-art">
          <WindowStack />
          <h2>邻窗平台控制台</h2>
          <span>TWINSILL OPERATIONS</span>
        </div>
        <form
          key={challenge ? "totp" : "password"}
          method="post"
          className="login-form panel"
          onSubmit={(e) => {
            e.preventDefault();
            const form = e.currentTarget;
            if (!busy) void run(() => submit(form));
          }}
        >
          <h1>{challenge ? "两步验证" : "管理员登录"}</h1>
          {challenge ? (
            <p>
              正在登录 <strong className="subject">{challenge.username}</strong>
              ，请打开验证器获取动态验证码。
            </p>
          ) : (
            <p>请使用平台管理员账号登录</p>
          )}
          <Alert message={error || (!challenge && expired ? "会话已过期，请重新登录。" : "")} />
          {challenge ? (
            <TotpField focus />
          ) : (
            <>
              <label>
                用户名
                <span className="field-icon">
                  <Icon glyph={UserRound} />
                  <input
                    name="username"
                    autoComplete="username"
                    placeholder="输入管理员用户名"
                    value={username}
                    onChange={(e) => setUsername(e.target.value)}
                    required
                    maxLength={64}
                  />
                </span>
              </label>
              <PasswordField name="password" label="密码" />
            </>
          )}
          <button className="button primary" disabled={busy}>
            {busy ? "正在登录" : challenge ? "验证并登录" : "登录控制台"}
            <Icon glyph={busy ? LoaderCircle : ArrowRight} className={busy ? "spin" : ""} />
          </button>
          {challenge && (
            <button
              type="button"
              className="text-button login-back"
              disabled={busy}
              onClick={() => {
                clearError();
                setChallenge(undefined);
                setUsername("");
              }}
            >
              返回重新输入账号
            </button>
          )}
        </form>
      </main>
    </div>
  );
}
