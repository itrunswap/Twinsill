import { useEffect, useRef, useState, type ReactNode } from "react";
import {
  Check,
  Copy,
  Eye,
  EyeOff,
  Laptop,
  LoaderCircle,
  Moon,
  Sun,
  X,
} from "lucide-react";
import { siApple, siWindows, siLinux } from "simple-icons";
import { handleConnectionDialogKey } from "./connection-permissions";
import type { Device, User } from "./api";

export const deviceName = (d: Device) => d.alias || d.hostname || "未命名设备";
export const formatId = (id: string) =>
  id.replace(/(\d{3})(\d{3})(\d{3})/u, "$1 $2 $3");
export const dateTime = (at: number) =>
  new Date(at * 1000).toLocaleString("zh-CN", {
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
  });
export const plan = (user: User) =>
  ({ free: "免费版", pro: "专业版", unlimited: "无限版" })[user.plan_tier] ??
  user.plan_tier;
export const quota = (user: User) =>
  user.max_devices >= 2147483647 ? "不限" : user.max_devices;

export function SystemIcon({ os }: { os: string }) {
  const icon = /mac|darwin|ios|apple/iu.test(os)
    ? siApple
    : /win/iu.test(os)
      ? siWindows
      : /linux|ubuntu/iu.test(os)
        ? siLinux
        : null;
  return (
    <span className="os-icon" title={os}>
      {icon ? (
        <svg viewBox="0 0 24 24" aria-label={icon.title} role="img">
          <path fill="currentColor" d={icon.path} />
        </svg>
      ) : (
        <Laptop />
      )}
    </span>
  );
}

export function CopyId({ id }: { id: string }) {
  const [status, set] = useState("");
  useEffect(() => {
    if (status) {
      const timer = setTimeout(() => set(""), 1800);
      return () => clearTimeout(timer);
    }
  }, [status]);
  return (
    <button
      className="copy-id plain"
      title="复制设备识别码"
      onClick={async () => {
        try {
          await navigator.clipboard.writeText(id);
          set("已复制");
        } catch {
          set("复制失败");
        }
      }}
    >
      {formatId(id)} {status === "已复制" ? <Check /> : <Copy />}
      <span role="status">{status}</span>
    </button>
  );
}

export function Brand() {
  return (
    <div className="brand">
      <img width="34" height="34" alt="" src="/twinsill.svg" />
      邻窗 <span>Twinsill</span>
    </div>
  );
}
export function Loader({ label = "正在加载" }: { label?: string }) {
  return (
    <div className="loading" role="status">
      <LoaderCircle className="spin" />
      {label}
    </div>
  );
}

function preferredTheme() {
  try {
    const saved = localStorage.getItem("twinsill.theme");
    if (saved === "obsidian" || saved === "porcelain") return saved;
  } catch {
    /* Storage can be disabled. */
  }
  return matchMedia("(prefers-color-scheme:dark)").matches
    ? "obsidian"
    : "porcelain";
}
export function useTheme() {
  const [theme, set] = useState(preferredTheme);
  useEffect(() => {
    document.documentElement.dataset.theme = theme;
    try {
      localStorage.setItem("twinsill.theme", theme);
    } catch {
      /* The page still switches theme. */
    }
  }, [theme]);
  const dark = theme === "obsidian";
  const title = dark ? "切换浅色 Porcelain" : "切换深色 Obsidian";
  return (
    <button
      className="square"
      aria-label={title}
      title={title}
      onClick={() => set(dark ? "porcelain" : "obsidian")}
    >
      {dark ? <Sun /> : <Moon />}
    </button>
  );
}

export function Password({
  label = "登录密码",
  name = "password",
  create = false,
  device = false,
}: {
  label?: string;
  name?: string;
  create?: boolean;
  device?: boolean;
}) {
  const [shown, set] = useState(false);
  return (
    <label className="field">
      {label}
      <span className="password">
        <input
          aria-label={label}
          name={name}
          autoComplete={
            device ? "off" : create ? "new-password" : "current-password"
          }
          type={shown ? "text" : "password"}
          required
          minLength={device ? 6 : create ? 8 : 1}
          maxLength={device ? 24 : 1024}
          placeholder={
            device
              ? "6 至 24 位连接密码"
              : create
                ? "至少 8 位字符"
                : "请输入" + label
          }
        />
        <button
          className="plain square"
          type="button"
          aria-label={shown ? "隐藏密码" : "显示密码"}
          onClick={() => set(!shown)}
        >
          {shown ? <EyeOff /> : <Eye />}
        </button>
      </span>
    </label>
  );
}

export function Modal({
  title,
  close,
  children,
}: {
  title: string;
  close: () => void;
  children: ReactNode;
}) {
  const ref = useRef<HTMLElement>(null);
  useEffect(() => {
    const previous = document.activeElement;
    ref.current?.focus();
    return () => {
      if (previous instanceof HTMLElement)
        previous.focus({ preventScroll: true });
    };
  }, []);
  return (
    <div
      className="scrim"
      onMouseDown={(e) => {
        if (e.target === e.currentTarget) close();
      }}
    >
      <section
        ref={ref}
        tabIndex={-1}
        role="dialog"
        aria-modal="true"
        aria-label={title}
        className="dialog sheet"
        onKeyDown={(e) => handleConnectionDialogKey(e, close)}
      >
        <div className="spread">
          <h2>{title}</h2>
          <button
            type="button"
            className="square plain"
            aria-label="关闭"
            onClick={close}
          >
            <X />
          </button>
        </div>
        {children}
      </section>
    </div>
  );
}
