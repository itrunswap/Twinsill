import { useEffect, useState } from "react";
import { createRoot } from "react-dom/client";
import { ChevronRight, KeyRound, LogOut, Menu, PanelLeft, X } from "lucide-react";
import { ApiError, errorMessage, request, unauthorized } from "./api.ts";
import { Brand, HeaderTools, type Theme } from "./brand.tsx";
import { useTask } from "./hooks.ts";
import { Link, pageKeys, pages, usePage } from "./navigation.tsx";
import { Alert, Icon, Loading, Toast, ToastContext } from "./ui.tsx";
import type { Admin } from "./types.ts";
import { Login } from "./pages/Login.tsx";
import { OverviewPage } from "./pages/Overview.tsx";
import { Users } from "./pages/Users.tsx";
import { Devices } from "./pages/Devices.tsx";
import { Relays } from "./pages/Relays.tsx";
import { SettingsPage } from "./pages/Settings.tsx";
import { Admins } from "./pages/Admins.tsx";
import { AuditPage } from "./pages/Audit.tsx";
import "./styles/base.css";
import "./styles/layout.css";
import "./styles/dashboard.css";
import "./styles/admins.css";

function initialTheme(): Theme {
  try {
    if (localStorage.getItem("twinsill-ops-theme") === "porcelain") return "porcelain";
  } catch {
    /* Storage can be disabled in private browsing. */
  }
  return "obsidian";
}

function App() {
  const [theme, setTheme] = useState(initialTheme);
  const [admin, setAdmin] = useState<Admin | null>();
  const [expired, setExpired] = useState(false);
  const [startupError, setStartupError] = useState("");
  const [attempt, setAttempt] = useState(0);
  const [compact, setCompact] = useState(false);
  const [open, setOpen] = useState(false);
  const [toast, setToast] = useState("");
  const page = usePage(admin === undefined ? undefined : !!admin);
  const logout = useTask();

  useEffect(() => {
    document.documentElement.dataset.theme = theme;
    try {
      localStorage.setItem("twinsill-ops-theme", theme);
    } catch {
      /* The in-memory choice still works. */
    }
  }, [theme]);

  useEffect(() => {
    const controller = new AbortController();
    request<Admin>("/auth/me", "GET", undefined, controller.signal)
      .then(setAdmin)
      .catch((e) => {
        if (controller.signal.aborted) return;
        if (e instanceof ApiError && e.status === 401) setAdmin(null);
        else setStartupError(errorMessage(e));
      });
    return () => controller.abort();
  }, [attempt]);

  useEffect(() => {
    if (!admin) return;
    const endSession = () => {
      setAdmin(null);
      setExpired(true);
      setOpen(false);
    };
    window.addEventListener(unauthorized, endSession);
    return () => window.removeEventListener(unauthorized, endSession);
  }, [admin]);

  useEffect(() => {
    if (!toast) return;
    const timer = window.setTimeout(() => setToast(""), 2800);
    return () => window.clearTimeout(timer);
  }, [toast]);
  useEffect(() => {
    const close = (e: KeyboardEvent) => {
      if (e.key === "Escape") setOpen(false);
    };
    window.addEventListener("keydown", close);
    return () => window.removeEventListener("keydown", close);
  }, []);

  const tools = (
    <HeaderTools
      theme={theme}
      toggle={() => setTheme(theme === "obsidian" ? "porcelain" : "obsidian")}
    />
  );
  if (admin === undefined)
    return (
      <div className="startup">
        {startupError ? (
          <Alert
            message={startupError}
            retry={() => {
              setStartupError("");
              setAttempt(attempt + 1);
            }}
          />
        ) : (
          <Loading />
        )}
      </div>
    );
  if (!admin)
    return (
      <Login
        onLogin={(user) => {
          setExpired(false);
          setAdmin(user);
        }}
        tools={tools}
        expired={expired}
      />
    );

  const view = {
    overview: <OverviewPage admin={admin} />,
    users: <Users />,
    devices: <Devices />,
    relays: <Relays />,
    settings: <SettingsPage />,
    admins: <Admins admin={admin} onAdminChange={setAdmin} />,
    audit: <AuditPage admin={admin} />,
  }[page];
  return (
    <ToastContext.Provider value={setToast}>
      <div className={`shell${compact ? " compact" : ""}${open ? " open" : ""}`}>
        {open && (
          <button className="backdrop" aria-label="关闭导航" onClick={() => setOpen(false)} />
        )}
        <aside className="sidebar">
          <div className="sidebar-head">
            <Link to="overview" onNavigate={() => setOpen(false)}>
              <Brand />
            </Link>
            <button
              className="mobile-only icon-button"
              aria-label="收起导航"
              onClick={() => setOpen(false)}
            >
              <Icon glyph={X} />
            </button>
          </div>
          <nav aria-label="主导航">
            {pageKeys.map((key) => {
              const { icon, name } = pages[key];
              return (
                <div key={key}>
                  {(key === "overview" || key === "settings") && (
                    <div className="nav-label">{key === "overview" ? "平台运营" : "系统管理"}</div>
                  )}
                  <Link
                    className="nav-item"
                    current={page === key}
                    title={name}
                    to={key}
                    onNavigate={() => setOpen(false)}
                  >
                    <Icon glyph={icon} size={18} />
                    <span>{name}</span>
                  </Link>
                </div>
              );
            })}
          </nav>
          <div className="account">
            <div className="avatar" aria-hidden="true">
              {admin.username.slice(0, 1).toUpperCase()}
            </div>
            <div className="identity">
              <strong title={admin.username}>{admin.username}</strong>
              <small>{admin.role === "superadmin" ? "超级管理员" : admin.role}</small>
            </div>
            <Link
              className="icon-button"
              title="账号安全"
              to="admins"
              onNavigate={() => setOpen(false)}
            >
              <Icon glyph={KeyRound} />
            </Link>
            <button
              className="icon-button"
              aria-label="退出登录"
              disabled={logout.busy}
              title="退出登录"
              onClick={() =>
                void logout.run(async () => {
                  await request("/auth/logout", "POST");
                  setAdmin(null);
                  setOpen(false);
                  setExpired(false);
                })
              }
            >
              <Icon glyph={LogOut} />
            </button>
          </div>
        </aside>
        <div className="workspace">
          <header className="topbar">
            <div className="breadcrumbs">
              <button
                className="icon-button desktop-only"
                onClick={() => setCompact(!compact)}
                aria-label={compact ? "展开侧栏" : "收起侧栏"}
              >
                <Icon glyph={PanelLeft} size={18} />
              </button>
              <button
                className="icon-button mobile-only"
                onClick={() => setOpen(true)}
                aria-label="打开导航"
              >
                <Icon glyph={Menu} size={19} />
              </button>
              <span className="divider" />
              <span>平台控制台</span>
              <Icon glyph={ChevronRight} size={14} />
              <strong>{pages[page].name}</strong>
            </div>
            {tools}
          </header>
          <main className="content">
            <Alert message={logout.error} />
            {view}
          </main>
        </div>
      </div>
      {toast && <Toast message={toast} />}
    </ToastContext.Provider>
  );
}

document.documentElement.dataset.theme = initialTheme();
createRoot(document.getElementById("root")!).render(<App />);
