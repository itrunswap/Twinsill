import { useState, type ReactNode } from "react";
import {
  ArrowRight,
  Eye,
  EyeOff,
  KeyRound,
  LoaderCircle,
  LockKeyhole,
  UserRound,
} from "lucide-react";
import { request } from "../api.ts";
import { Brand, WindowStack } from "../brand.tsx";
import { useTask } from "../hooks.ts";
import type { Admin } from "../types.ts";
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
  const [show, setShow] = useState(false);
  const { run, busy, error } = useTask();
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
          method="post"
          className="login-form panel"
          onSubmit={(e) => {
            e.preventDefault();
            const fields = new FormData(e.currentTarget);
            const username = String(fields.get("username")).trim();
            const password = String(fields.get("password"));
            const totp = String(fields.get("totp")) || undefined;
            void run(async () => {
              const { admin } = await request<{ admin: Admin }>("/auth/login", "POST", {
                username,
                password,
                totp,
              });
              onLogin(admin);
            });
          }}
        >
          <h1>管理员登录</h1>
          <p>请使用平台管理员账号登录</p>
          <Alert message={error || (expired ? "会话已过期，请重新登录。" : "")} />
          <label>
            用户名
            <span className="field-icon">
              <Icon glyph={UserRound} />
              <input
                name="username"
                autoComplete="username"
                placeholder="输入管理员用户名"
                required
                maxLength={64}
              />
            </span>
          </label>
          <label>
            密码
            <span className="field-icon">
              <Icon glyph={LockKeyhole} />
              <input
                name="password"
                type={show ? "text" : "password"}
                required
                placeholder="输入登录密码"
                autoComplete="current-password"
              />
              <button
                className="icon-button"
                type="button"
                aria-label={show ? "隐藏密码" : "显示密码"}
                onClick={() => setShow(!show)}
              >
                <Icon glyph={show ? EyeOff : Eye} />
              </button>
            </span>
          </label>
          <label>
            <span>
              动态验证码 <small>选填</small>
            </span>
            <span className="field-icon">
              <Icon glyph={KeyRound} />
              <input
                name="totp"
                placeholder="已开启两步验证时输入 6 位验证码"
                pattern="[0-9]{6}"
                title="请输入 6 位数字验证码"
                inputMode="numeric"
                maxLength={6}
                autoComplete="one-time-code"
              />
            </span>
          </label>
          <button className="button primary" disabled={busy}>
            {busy ? "正在登录" : "登录控制台"}
            <Icon glyph={busy ? LoaderCircle : ArrowRight} className={busy ? "spin" : ""} />
          </button>
        </form>
      </main>
    </div>
  );
}
