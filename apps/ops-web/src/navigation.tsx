import { useEffect, useState, type ReactNode } from "react";
import {
  LayoutDashboard,
  UsersRound,
  Monitor,
  Network,
  Settings2,
  ShieldCheck,
  ScrollText,
} from "lucide-react";

export const pages = {
  overview: { name: "运营概览", icon: LayoutDashboard },
  users: { name: "注册用户", icon: UsersRound },
  devices: { name: "托管设备", icon: Monitor },
  relays: { name: "中继节点", icon: Network },
  settings: { name: "平台设置", icon: Settings2 },
  admins: { name: "后台管理员", icon: ShieldCheck },
  audit: { name: "审计日志", icon: ScrollText },
};
export type Page = keyof typeof pages;
export const pageKeys = Object.keys(pages) as Page[];

function currentPage() {
  const path = location.pathname.replace(/\/$/, "");
  return pageKeys.find((key) => "/" + key === path) ?? "overview";
}

export function usePage(loggedIn: boolean | undefined) {
  const [page, setPage] = useState(currentPage);
  useEffect(() => {
    if (loggedIn === undefined) return;
    function sync() {
      const current = loggedIn ? currentPage() : "overview";
      const route = loggedIn ? "/" + current : "/login";
      if (location.pathname !== route) history.replaceState(null, "", route);
      setPage(current);
      document.title = (loggedIn ? pages[current].name : "管理员登录") + " · 邻窗 Twinsill";
    }
    sync();
    window.addEventListener("popstate", sync);
    return () => window.removeEventListener("popstate", sync);
  }, [loggedIn]);
  return page;
}

export function Link({
  to,
  children,
  className,
  onNavigate,
  current,
  title,
}: {
  to: Page;
  children: ReactNode;
  className?: string;
  onNavigate?: () => void;
  current?: boolean;
  title?: string;
}) {
  return (
    <a
      href={"/" + to}
      title={title}
      className={className}
      aria-current={current ? "page" : undefined}
      onClick={(e) => {
        if (
          e.defaultPrevented ||
          e.button !== 0 ||
          e.metaKey ||
          e.ctrlKey ||
          e.shiftKey ||
          e.altKey
        )
          return;
        e.preventDefault();
        if (location.pathname !== "/" + to) {
          history.pushState(null, "", "/" + to);
          window.dispatchEvent(new PopStateEvent("popstate"));
          window.scrollTo(0, 0);
        }
        onNavigate?.();
      }}
    >
      {children}
    </a>
  );
}
