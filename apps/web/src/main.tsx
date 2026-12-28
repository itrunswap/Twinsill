import {
  StrictMode,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
} from "react";
import type { FormEvent } from "react";
import { createRoot } from "react-dom/client";
import {
  ActionKind,
  Capability,
  RemoteSession,
  forgetIdentity,
  validPassword,
  type ConnectionOptions,
  type DesktopState,
  type DisplayMode,
  type ResumeGrant,
} from "./protocol";
import { sameMode } from "./replies";
import { fileIntent, type FileIntent } from "./files";
import {
  FileFields,
  FileTools,
  FileView,
  type FileKind,
} from "./file-connection";
import { VideoQualityControls } from "./video-quality";
import {
  handleConnectionDialogKey,
  loadConnectionPermissions,
  PermissionsDialog,
  storeConnectionPermissions,
} from "./connection-permissions";
import { Surface, chords, sendChord } from "./surface";
import "./style.css";

const embedded =
  new URLSearchParams(location.search).get("client") === "mobile";
const mobile = embedded || matchMedia("(any-pointer: coarse)").matches;

type Target = Pick<
  ConnectionOptions,
  "device" | "input" | "capabilities" | "purpose"
>;

function clearCode(code: { current: Uint8Array | undefined }) {
  code.current?.fill(0);
  code.current = undefined;
}

function errorText(error: unknown) {
  if (
    typeof error === "string" &&
    error.startsWith("peer identity did not match")
  )
    return "设备指纹已变化，请重新独立核对。";
  if (error === "pairing rejected") return "配对失败，请核对连接密码。";
  if (error instanceof TypeError)
    return "暂时联系不上连接服务，请检查网络后重试。";
  if (error instanceof Error && /[\u4e00-\u9fff]/u.test(error.message))
    return error.message;
  return "操作没有成功，请重试或更新两端版本。";
}

type ConnectionAttempt = {
  controller: AbortController;
  pendingCancels: Set<number>;
  intent?: FileIntent;
};

function Screen() {
  const [device, setDevice] = useState("");
  const [kind, setKind] = useState<"desktop" | FileKind>("desktop");
  const [write, setWrite] = useState(false);
  const [files, setFiles] = useState<File[]>([]);
  const [permissions, setPermissions] = useState(loadConnectionPermissions);
  const [editingPermissions, setEditingPermissions] = useState(false);
  const [status, setStatus] = useState("");
  const [connecting, setConnecting] = useState(false);
  const [session, setSession] = useState<{
    remote: RemoteSession;
    intent?: FileIntent;
    pendingCancels: Set<number>;
  }>();
  const [desktop, setDesktop] = useState<DesktopState>();
  const [fingerprint, setFingerprint] = useState("");
  const secret = useRef<HTMLInputElement>(null);
  const preferencesButton = useRef<HTMLButtonElement>(null);
  const connectionButton = useRef<HTMLButtonElement>(null);
  const trustFocus = useRef<HTMLElement | null>(null);
  const active = useRef<RemoteSession | undefined>(undefined);
  const attempt = useRef<ConnectionAttempt | undefined>(undefined);
  const trust = useRef<((confirmed: boolean) => void) | undefined>(undefined);
  const savedCode = useRef<Uint8Array | undefined>(undefined);
  const foreground = useRef(!document.hidden);

  useEffect(() => {
    const pause = () => {
      foreground.current = false;
      active.current?.setForeground(false);
    };
    const resume = () => {
      foreground.current = !document.hidden;
      active.current?.setForeground(foreground.current);
    };
    const visibility = () => {
      if (document.hidden) pause();
      else resume();
    };
    const leave = () => {
      const previous = attempt.current;
      attempt.current = undefined;
      previous?.controller.abort();
      clearCode(savedCode);
      trust.current?.(false);
      trust.current = undefined;
      active.current?.close();
      active.current = undefined;
      if (secret.current) secret.current.value = "";
      setFingerprint("");
      setDevice("");
      setFiles([]);
      setKind("desktop");
      setWrite(false);
      setSession(undefined);
      setConnecting(false);
      setDesktop(undefined);
      setStatus("");
    };
    window.addEventListener("pagehide", leave);
    window.addEventListener("nexdesk:suspend", pause);
    window.addEventListener("nexdesk:resume", resume);
    document.addEventListener("visibilitychange", visibility);
    return () => {
      const current = attempt.current;
      attempt.current = undefined;
      current?.controller.abort();
      clearCode(savedCode);
      trust.current?.(false);
      active.current?.close();
      window.removeEventListener("pagehide", leave);
      window.removeEventListener("nexdesk:suspend", pause);
      window.removeEventListener("nexdesk:resume", resume);
      document.removeEventListener("visibilitychange", visibility);
    };
  }, []);

  const decide = (confirmed: boolean) => {
    const respond = trust.current;
    trust.current = undefined;
    setFingerprint("");
    if (respond) {
      const previousFocus = trustFocus.current;
      trustFocus.current = null;
      respond(confirmed);
      requestAnimationFrame(() => {
        const target =
          previousFocus?.isConnected && !previousFocus.matches(":disabled")
            ? previousFocus
            : connectionButton.current;
        if (!target?.closest("[inert]")) target?.focus({ preventScroll: true });
      });
    }
  };

  const cancel = () => {
    const previous = attempt.current;
    attempt.current = undefined;
    previous?.controller.abort();
    clearCode(savedCode);
    decide(false);
    active.current?.close();
    active.current = undefined;
    setSession(undefined);
    setConnecting(false);
    setDesktop(undefined);
    setStatus("会话已结束。");
  };

  function finish(owner: ConnectionAttempt, reason: string) {
    if (attempt.current !== owner) return;
    attempt.current = undefined;
    active.current = undefined;
    clearCode(savedCode);
    setSession(undefined);
    setDesktop(undefined);
    setConnecting(false);
    setStatus(reason);
  }

  function install(owner: ConnectionAttempt, connected: RemoteSession) {
    if (attempt.current !== owner) {
      connected.close();
      return;
    }
    active.current = connected;
    connected.setForeground(foreground.current);
    setSession({
      remote: connected,
      pendingCancels: owner.pendingCancels,
      intent: owner.intent,
    });
    setFiles([]);
    setConnecting(false);
    setStatus("");
  }

  function open(
    owner: ConnectionAttempt,
    target: Target,
    code: Uint8Array,
    signal = owner.controller.signal,
    resume?: ResumeGrant,
  ) {
    return RemoteSession.connect({
      ...target,
      code,
      signal,
      resume,
      trust: (identity) =>
        new Promise((resolve) => {
          if (signal.aborted || resume) resolve(false);
          else {
            const focused = document.activeElement;
            trustFocus.current =
              focused instanceof HTMLElement && focused !== document.body
                ? focused
                : null;
            trust.current = resolve;
            setFingerprint(identity);
          }
        }),
      status: (text) => {
        if (attempt.current === owner) setStatus(text);
      },
      desktop: (state) => {
        if (attempt.current === owner && target.purpose.kind === "desktop")
          setDesktop(state);
      },
      closed: (reason, token) => {
        if (attempt.current !== owner) return;
        active.current = undefined;
        setSession(undefined);
        setDesktop(undefined);
        if (token && savedCode.current && !owner.intent?.batch?.stopped) {
          void restore(owner, target.device, token);
        } else {
          finish(owner, reason || "会话已结束。");
        }
      },
    });
  }

  async function restore(
    owner: ConnectionAttempt,
    device: string,
    resume: ResumeGrant,
  ) {
    setConnecting(true);
    setStatus("网络中断，正在恢复原会话。");
    const bounded = new AbortController();
    const cancel = () => bounded.abort();
    owner.controller.signal.addEventListener("abort", cancel, { once: true });
    const timer = window.setTimeout(cancel, 15_000);
    try {
      let attempts = 0;
      while (!bounded.signal.aborted && attempts < 3) {
        await new Promise((resolve) => window.setTimeout(resolve, 800));
        if (bounded.signal.aborted || !savedCode.current) break;
        if (!foreground.current || !navigator.onLine) continue;
        attempts++;
        try {
          const connected = await open(
            owner,
            {
              device,
              purpose: owner.intent?.purpose ?? { kind: "desktop" },
              input: resume.input,
              capabilities: resume.capabilities,
            },
            savedCode.current.slice(),
            bounded.signal,
            resume,
          );
          install(owner, connected);
          return;
        } catch (error) {
          if (bounded.signal.aborted) break;
          const retryable =
            error instanceof TypeError ||
            ["被控端正忙，请稍后重试。"].includes(errorText(error));
          if (!retryable) break;
        }
      }
      finish(owner, "原会话无法恢复，请重新输入密码连接。");
    } finally {
      clearTimeout(timer);
      owner.controller.signal.removeEventListener("abort", cancel);
    }
  }

  async function connect(event: FormEvent) {
    event.preventDefault();
    if (editingPermissions || attempt.current || !secret.current) return;
    if (!window.isSecureContext || !window.RTCPeerConnection) {
      setStatus("请用支持视频通话的新版浏览器，通过安全网址打开页面。");
      return;
    }
    if (!validPassword(secret.current.value)) {
      setStatus(
        "请输入 6 至 24 位连接密码，可使用英文字母、数字和标点，不含空格。",
      );
      return;
    }
    let intent: FileIntent | undefined;
    try {
      if (kind !== "desktop") intent = fileIntent(kind, files, write);
    } catch (error) {
      setStatus(errorText(error));
      return;
    }
    const code = new TextEncoder().encode(secret.current.value);
    secret.current.value = "";
    // Only restore() reuses the same attempt and its unfinished writer IDs.
    const owner = {
      controller: new AbortController(),
      intent,
      pendingCancels: new Set<number>(),
    };
    savedCode.current = code.slice();
    attempt.current = owner;
    setConnecting(true);
    setStatus("验证被控设备");
    try {
      const connected = await open(
        owner,
        {
          device,
          ...(intent
            ? {
                purpose: intent.purpose,
                input: intent.input,
                capabilities: intent.capabilities,
              }
            : { purpose: { kind: "desktop" as const }, ...permissions }),
        },
        code,
      );
      install(owner, connected);
    } catch (error) {
      finish(owner, errorText(error));
    }
  }

  function closePreferences() {
    setEditingPermissions(false);
    requestAnimationFrame(() => preferencesButton.current?.focus());
  }

  return (
    <main
      className={[
        session && !session.intent ? "shell shell-session" : "shell",
        mobile && "mobile-client",
        embedded && "embedded-client",
      ]
        .filter(Boolean)
        .join(" ")}
    >
      {!embedded && !session && (
        <header className="brandbar">
          <h1>
            <img className="desk-mark" src="/twinsill.svg" alt="" />
            邻窗 Twinsill
          </h1>
          <span className="edition">Web 控制台</span>
        </header>
      )}
      {session?.intent ? (
        <FileView
          intent={session.intent}
          session={session.remote}
          cancels={session.pendingCancels}
          cancel={cancel}
        />
      ) : session ? (
        <Workspace
          session={session.remote}
          credential={() =>
            active.current === session.remote
              ? savedCode.current?.slice()
              : undefined
          }
          state={desktop}
          cancel={cancel}
        />
      ) : (
        <div
          className="connection-grid"
          inert={editingPermissions || Boolean(fingerprint)}
        >
          {!embedded && (
            <aside
              className="connection-info"
              aria-labelledby="service-heading"
            >
              <h2 id="service-heading">连接服务</h2>
              <div className="service-address">
                <span className="service-label">当前服务器</span>
                <strong>{location.host}</strong>
              </div>
              <p>
                在被控电脑打开 邻窗
                Twinsill，确认它已连接同一服务，然后使用该电脑显示的设备 ID
                和连接密码。
              </p>
              <p>发送文件和浏览对方文件单独授权，无需打开远程画面。</p>
            </aside>
          )}
          <form className="connect" onSubmit={(event) => void connect(event)}>
            <div className="connect-heading">
              <h2>连接远程电脑</h2>
              <button
                type="button"
                ref={preferencesButton}
                disabled={connecting}
                onClick={() => setEditingPermissions(true)}
              >
                连接偏好
              </button>
            </div>
            <div
              className="connection-actions"
              role="group"
              aria-label="连接用途"
            >
              {(
                [
                  ["desktop", "远程协助"],
                  ["deliver", "发送文件"],
                  ["browse", "浏览对方文件"],
                ] as const
              ).map(([mode, label]) => (
                <button
                  type="button"
                  key={mode}
                  disabled={connecting}
                  aria-pressed={kind === mode}
                  onClick={() => {
                    if (mode !== kind) {
                      setKind(mode);
                      setWrite(false);
                      setFiles([]);
                      setStatus("");
                    }
                  }}
                >
                  {label}
                </button>
              ))}
            </div>
            <label>
              设备 ID{" "}
              <input
                name="device"
                inputMode="numeric"
                pattern="[0-9]{9}"
                maxLength={9}
                placeholder="输入九位设备 ID"
                value={device}
                onChange={(event) => setDevice(event.target.value)}
                required
                disabled={connecting}
              />
            </label>
            <label>
              连接密码{" "}
              <input
                name="code"
                type="password"
                autoComplete="off"
                ref={secret}
                autoCapitalize="off"
                autoCorrect="off"
                spellCheck={false}
                placeholder="输入 6 至 24 位连接密码"
                onPaste={(event) => {
                  const pasted = event.clipboardData.getData("text/plain");
                  if (/[^!-~]/u.test(pasted)) {
                    event.preventDefault();
                    event.currentTarget.value = "";
                    setStatus(
                      "连接密码不能包含空格、换行或非英文字符，请重新输入。",
                    );
                  }
                }}
                required
                disabled={connecting}
              />
            </label>
            {kind !== "desktop" && (
              <FileFields
                kind={kind}
                disabled={connecting}
                write={write}
                setWrite={setWrite}
                choose={setFiles}
              />
            )}
            <div className="bar connect-actions">
              {connecting ? (
                <button type="button" ref={connectionButton} onClick={cancel}>
                  取消连接
                </button>
              ) : (
                <button
                  className="primary"
                  type="submit"
                  ref={connectionButton}
                >
                  {kind === "desktop"
                    ? permissions.input
                      ? "连接"
                      : "仅观看"
                    : kind === "deliver"
                      ? "发送文件"
                      : "浏览对方文件"}
                </button>
              )}
            </div>
            {status && <output role="status">{status}</output>}
          </form>
        </div>
      )}
      {editingPermissions && (
        <PermissionsDialog
          value={permissions}
          onClose={closePreferences}
          onSave={(next) => {
            storeConnectionPermissions(next);
            setPermissions(next);
            closePreferences();
          }}
          onForget={
            /^[0-9]{9}$/u.test(device)
              ? () => {
                  try {
                    forgetIdentity(device);
                    setStatus("已清除该设备的信任记录。");
                  } catch (error) {
                    setStatus(errorText(error));
                  }
                  closePreferences();
                }
              : undefined
          }
        />
      )}
      {fingerprint && (
        <div className="scrim">
          <section
            role="dialog"
            aria-modal="true"
            aria-labelledby="trust-heading"
            aria-describedby="trust-instructions"
            tabIndex={-1}
            className="dialog"
            onKeyDown={(event) =>
              handleConnectionDialogKey(event, () => decide(false))
            }
          >
            <h2 id="trust-heading">核对设备指纹</h2>
            <p id="trust-instructions">
              通过可信渠道与被控端显示的完整指纹核对。
            </p>
            <code>{fingerprint}</code>
            <div className="bar">
              <button type="button" autoFocus onClick={() => decide(false)}>
                取消
              </button>
              <button
                type="button"
                className="primary"
                onClick={() => decide(true)}
              >
                指纹一致
              </button>
            </div>
          </section>
        </div>
      )}
    </main>
  );
}

export function Workspace({
  session,
  credential,
  state,
  cancel,
}: {
  session: RemoteSession;
  credential?: () => Uint8Array | undefined;
  state: DesktopState | undefined;
  cancel: () => void;
}) {
  const [scale, setScale] = useState<"fit" | "actual" | "double">("fit");
  const [volume, setVolume] = useState(0);
  const [menuOpen, setMenuOpen] = useState(false);
  const [surfaceControls, setSurfaceControls] = useState<HTMLDivElement | null>(
    null,
  );
  const [files, showFiles] = useState<{
    session: RemoteSession;
    visible: boolean;
  }>();
  const [fullscreen, setFullscreen] = useState(false);
  const [keyboard, showKeyboard] = useState(false);
  const [status, setStatus] = useState("");
  const [network, setNetwork] = useState("");
  const [text, setText] = useState("");
  const [sendingText, setSendingText] = useState(false);
  const draftVersion = useRef(0);
  const textInFlight = useRef(false);
  const [modes, setModes] = useState<DisplayMode[]>([]);
  const modesRequest = useRef(0);
  const selectedDisplay = useRef(state?.selected);
  const [rememberMode, setRememberMode] = useState(true);
  const [preview, setPreview] = useState<{
    token: number;
    expires_ms: number;
    display: string;
    mode: DisplayMode;
  }>();
  const previewInFlight = useRef<typeof preview>(undefined);
  const [decidingPreview, setDecidingPreview] = useState(false);
  const view = useRef<HTMLDivElement>(null);
  const menuButton = useRef<HTMLButtonElement>(null);
  const filePanel = files?.session === session ? files : undefined;
  const filesVisible = filePanel?.visible ?? false;
  const keyboardVisible = mobile && keyboard && state?.can_input;
  const grant = (bit: number) => Boolean(session.capabilities & bit);
  const remembered = state
    ? session.rememberedMode(state.selected, modes)
    : undefined;

  function closeMenu() {
    setMenuOpen(false);
    menuButton.current?.focus({ preventScroll: true });
  }

  useLayoutEffect(() => {
    selectedDisplay.current = state?.selected;
    setModes([]);
    setPreview(undefined);
    return () => {
      modesRequest.current++;
    };
  }, [session, state?.selected]);

  async function readModes(targetDisplay: string) {
    selectedDisplay.current = targetDisplay;
    const req = ++modesRequest.current;
    const current = () =>
      req === modesRequest.current && targetDisplay === selectedDisplay.current;
    try {
      const { value } = await session.collaboration.request<{
        display?: string;
        choices: DisplayMode[];
      }>(session.modesRequest(targetDisplay));
      if (
        !current() ||
        (value.display !== undefined && value.display !== targetDisplay)
      )
        return;
      setModes(value.choices);
      setStatus("");
    } catch (error) {
      if (current()) setStatus(errorText(error));
    }
  }

  function toggleMenu() {
    if (menuOpen) {
      closeMenu();
    } else {
      session.send(ActionKind.Release);
      menuButton.current?.focus({ preventScroll: true });
      setMenuOpen(true);
    }
  }

  useEffect(() => {
    const syncFullscreen = () =>
      setFullscreen(
        document.fullscreenElement === view.current && view.current !== null,
      );
    document.addEventListener("fullscreenchange", syncFullscreen);
    syncFullscreen();
    return () =>
      document.removeEventListener("fullscreenchange", syncFullscreen);
  }, []);

  useEffect(() => {
    let closed = false;
    const refresh = () => {
      void session
        .network()
        .then((line) => {
          if (!closed) setNetwork(line);
        })
        .catch(() => undefined);
    };
    refresh();
    const timer = setInterval(refresh, 2_000);
    return () => {
      closed = true;
      clearInterval(timer);
    };
  }, [session]);
  useLayoutEffect(() => {
    setDecidingPreview(false);
    if (!preview) return;
    const timer = setTimeout(() => setPreview(undefined), preview.expires_ms);
    return () => {
      clearTimeout(timer);
      previewInFlight.current = undefined;
    };
  }, [preview]);

  async function decidePreview(kind: "confirm" | "rollback") {
    // Both actions consume the same token, even before React disables the UI.
    if (!preview || previewInFlight.current) return;
    previewInFlight.current = preview;
    setDecidingPreview(true);
    try {
      const { value } = await session.collaboration.request<{
        display: string;
        mode: DisplayMode;
      }>({ kind, token: preview.token });
      if (previewInFlight.current !== preview) return;
      setPreview((active) => (active === preview ? undefined : active));
      if (kind === "confirm") {
        if (
          value.display !== preview.display ||
          !sameMode(value.mode, preview.mode)
        )
          throw new Error("远端确认的显示模式与预览不一致。");
        if (rememberMode && !session.rememberMode(value.display, value.mode))
          throw new Error("当前分辨率已保留。浏览器存储不可用。");
      }
      setStatus("");
    } catch (error) {
      if (previewInFlight.current === preview) setStatus(errorText(error));
    } finally {
      if (previewInFlight.current === preview) {
        previewInFlight.current = undefined;
        setDecidingPreview(false);
      }
    }
  }

  const run = (operation: () => Promise<unknown>, success = "") => {
    void operation().then(
      () => setStatus(success),
      (error: unknown) => setStatus(errorText(error)),
    );
  };
  const sendText = (event: FormEvent) => {
    event.preventDefault();
    if (!state?.can_input || !text.length || textInFlight.current) return;
    const sentVersion = draftVersion.current;
    const direct = grant(Capability.Text);
    run(
      async () => {
        if (new TextEncoder().encode(text).length > 4096)
          throw new Error("输入文本超过 4 KiB。");
        textInFlight.current = true;
        setSendingText(true);
        try {
          await session.collaboration.request(
            direct
              ? { kind: "text", generation: state.generation, text }
              : { kind: "clipboard_write", text },
          );
          if (draftVersion.current === sentVersion) setText("");
        } finally {
          textInFlight.current = false;
          setSendingText(false);
        }
      },
      direct ? "" : "文本已写入远端剪贴板，可在远端粘贴。",
    );
  };
  const textInput = (
    <form className="bar input-method" onSubmit={sendText}>
      <label>
        输入法文本{" "}
        <input
          value={text}
          onChange={(event) => {
            draftVersion.current++;
            setText(event.target.value);
          }}
          autoComplete="off"
          autoCapitalize="off"
          spellCheck={false}
        />
      </label>
      <button type="submit" disabled={sendingText}>
        {grant(Capability.Text) ? "发送" : "写入远端剪贴板"}
      </button>
    </form>
  );
  const canReadLocal = typeof navigator.clipboard?.readText === "function";
  const canWriteLocal =
    typeof navigator.clipboard?.writeText === "function" ||
    (typeof ClipboardItem !== "undefined" &&
      typeof navigator.clipboard?.write === "function");
  const clipboard = async (read: boolean) => {
    try {
      if (!navigator.clipboard) throw new Error("此浏览器未开放本地剪贴板。");
      if (read) {
        // Start the write inside the user gesture, including on Safari.
        const reply = session.collaboration.request<{ text: string }>({
          kind: "clipboard_read",
        });
        if (typeof ClipboardItem !== "undefined" && navigator.clipboard.write) {
          await navigator.clipboard.write([
            new ClipboardItem({
              "text/plain": reply.then(
                ({ value }) => new Blob([value.text], { type: "text/plain" }),
              ),
            }),
          ]);
        } else {
          await navigator.clipboard.writeText((await reply).value.text);
        }
      } else {
        const local = await navigator.clipboard.readText();
        if (new TextEncoder().encode(local).length > 4096)
          throw new Error("剪贴板文本超过 4 KiB。");
        await session.collaboration.request({
          kind: "clipboard_write",
          text: local,
        });
      }
    } catch (error) {
      if (error instanceof DOMException && error.name === "NotAllowedError")
        throw new Error(
          "无法使用本机剪贴板，请在浏览器或系统提示中允许访问后重试。",
        );
      throw error;
    }
  };

  return (
    <div className="workspace" ref={view}>
      <div className="workspace-stage">
        <Surface
          session={session}
          state={state}
          scale={scale}
          volume={volume}
          mobile={mobile}
          controls={surfaceControls}
          onToolAction={closeMenu}
        />
        {(status || state?.notice) && (
          <output role="status" className="session-notice">
            {status || state?.notice}
          </output>
        )}
      </div>
      {menuOpen && (
        <div
          className="session-shield"
          aria-hidden="true"
          onPointerDown={closeMenu}
        />
      )}
      <div
        className="session-tools"
        onKeyDown={(event) => {
          if (menuOpen && event.key === "Escape") {
            event.preventDefault();
            event.stopPropagation();
            closeMenu();
          }
        }}
      >
        <button
          className="session-trigger"
          type="button"
          ref={menuButton}
          title={menuOpen ? "收起会话操作" : "会话操作"}
          aria-label={menuOpen ? "收起会话操作" : "会话操作"}
          aria-expanded={menuOpen}
          aria-controls="session-menu"
          onClick={toggleMenu}
        >
          <span aria-hidden="true">{menuOpen ? "×" : "⋯"}</span>
        </button>
        <section
          id="session-menu"
          className="session-menu"
          aria-label="会话操作"
          hidden={!menuOpen}
        >
          <div className="session-heading">
            <div>
              <h2>会话操作</h2>
              <div className="state">
                {state
                  ? state.can_input
                    ? "键鼠控制"
                    : "只读观看"
                  : "正在连接媒体"}
                {network && ` · ${network}`}
              </div>
            </div>
            <button className="end" type="button" onClick={cancel}>
              断开
            </button>
          </div>
          <div className="bar">
            <label>
              显示器{" "}
              <select
                value={state?.selected ?? ""}
                disabled={!state || Boolean(preview)}
                onChange={(event) => {
                  const nextDisplay = event.target.value;
                  modesRequest.current++;
                  setModes([]);
                  session.send(ActionKind.Release);
                  if (
                    session.send(ActionKind.Select, { display: nextDisplay })
                  ) {
                    selectedDisplay.current = nextDisplay;
                  }
                }}
              >
                {state?.displays.map(({ id, label }) => (
                  <option key={id} value={id}>
                    {label}
                  </option>
                ))}
              </select>
            </label>
            <label>
              缩放{" "}
              <select
                value={scale}
                onChange={(event) => {
                  const value = event.target.value;
                  if (
                    value === "fit" ||
                    value === "actual" ||
                    value === "double"
                  )
                    setScale(value);
                }}
              >
                <option value="fit">适配</option>
                <option value="actual">原始像素（1:1）</option>
                <option value="double">200%</option>
              </select>
            </label>
            {!mobile && (
              <button
                onClick={() => {
                  closeMenu();
                  run(async () => {
                    if (document.fullscreenElement === view.current)
                      await document.exitFullscreen();
                    else await view.current?.requestFullscreen();
                  });
                }}
              >
                {fullscreen ? "退出全屏" : "全屏"}
              </button>
            )}
            {mobile && state?.can_input && (
              <button
                aria-pressed={keyboard}
                onClick={() => {
                  showKeyboard(!keyboard);
                  closeMenu();
                }}
              >
                {keyboard ? "收起键盘" : "键盘"}
              </button>
            )}
            {credential && (
              <button
                aria-expanded={filesVisible}
                onClick={() => {
                  showFiles({ session, visible: !filesVisible });
                  closeMenu();
                }}
              >
                {filesVisible ? "收起文件" : "文件"}
              </button>
            )}
          </div>
          <div ref={setSurfaceControls} className="session-surface-controls" />
          <section className="session-options" aria-label="会话设置">
            <div className="bar">
              <VideoQualityControls session={session} />
              {grant(Capability.Audio) && (
                <>
                  <button onClick={() => setVolume(volume === 0 ? 1 : 0)}>
                    {volume === 0 ? "解除静音" : "静音"}
                  </button>
                  <label>
                    音量{" "}
                    <input
                      type="range"
                      min={0}
                      max={1}
                      step={0.05}
                      value={volume}
                      onChange={(event) =>
                        setVolume(Number(event.target.value))
                      }
                    />
                  </label>
                </>
              )}
              {state?.can_input && (
                <label>
                  组合键{" "}
                  <select
                    value=""
                    onChange={(event) => sendChord(session, event.target.value)}
                  >
                    <option value="">选择</option>
                    {Object.keys(chords).map((chord) => (
                      <option key={chord}>{chord}</option>
                    ))}
                  </select>
                </label>
              )}
              {grant(Capability.Clipboard) && (
                <>
                  <button
                    disabled={!canWriteLocal}
                    onClick={() =>
                      run(() => clipboard(true), "已复制远端文本。")
                    }
                  >
                    读远端剪贴板
                  </button>
                  <button
                    disabled={!canReadLocal}
                    onClick={() =>
                      run(() => clipboard(false), "已写入远端剪贴板。")
                    }
                  >
                    写远端剪贴板
                  </button>
                  {(!canWriteLocal || !canReadLocal) && (
                    <small>当前浏览器未开放部分剪贴板功能。</small>
                  )}
                </>
              )}
              {grant(Capability.Display) && state?.selected && (
                <button
                  disabled={Boolean(preview)}
                  onClick={() => void readModes(state.selected)}
                >
                  读取分辨率
                </button>
              )}
              {modes.length > 0 && state?.selected && (
                <label>
                  分辨率{" "}
                  <select
                    value=""
                    disabled={Boolean(preview)}
                    onChange={(event) => {
                      const mode = modes[Number(event.target.value)];
                      if (
                        !event.target.value ||
                        !mode ||
                        selectedDisplay.current !== state.selected
                      )
                        return;
                      run(async () => {
                        const { value } = await session.collaboration.request<{
                          token: number;
                          expires_ms: number;
                          display: string;
                          mode: DisplayMode;
                        }>({
                          kind: "apply",
                          display: state.selected,
                          mode,
                        });
                        if (selectedDisplay.current !== value.display) return;
                        setPreview(value);
                        setMenuOpen(true);
                      });
                    }}
                  >
                    <option value="">选择</option>
                    {modes.map((mode, index) => (
                      <option key={index} value={index}>
                        {mode.width} × {mode.height} ·{" "}
                        {mode.refresh_millihz / 1000} Hz
                        {mode === remembered && " · 上次确认"}
                      </option>
                    ))}
                  </select>
                </label>
              )}
            </div>
            {preview && (
              <div className="bar">
                <span>请确认远端画面可用</span>
                <label className="check">
                  <input
                    type="checkbox"
                    checked={rememberMode}
                    disabled={decidingPreview}
                    onChange={(event) => setRememberMode(event.target.checked)}
                  />
                  记住确认的分辨率
                </label>
                {(["confirm", "rollback"] as const).map((kind) => (
                  <button
                    key={kind}
                    disabled={decidingPreview}
                    onClick={() => void decidePreview(kind)}
                  >
                    {kind === "confirm" ? "保留" : "恢复"}
                  </button>
                ))}
              </div>
            )}
            {!mobile && grant(Capability.Text) && state?.can_input && textInput}
          </section>
        </section>
      </div>
      {(filePanel || keyboardVisible) && (
        <div
          className="workspace-aux"
          hidden={!filesVisible && !keyboardVisible}
        >
          {keyboardVisible && (
            <section className="settings touch-keyboard">
              <div className="bar">
                {(
                  [
                    ["Esc", 0x70029],
                    ["Tab", 0x7002b],
                    ["退格", 0x7002a],
                    ["回车", 0x70028],
                    ["←", 0x70050, "左方向键"],
                    ["↑", 0x70052, "上方向键"],
                    ["↓", 0x70051, "下方向键"],
                    ["→", 0x7004f, "右方向键"],
                  ] as const
                ).map(([label, code, ariaLabel]) => (
                  <button
                    type="button"
                    key={label}
                    aria-label={ariaLabel}
                    onClick={() => {
                      if (session.send(ActionKind.Key, { code, down: true }))
                        session.send(ActionKind.Key, { code, down: false });
                    }}
                  >
                    {label}
                  </button>
                ))}
              </div>
              {(grant(Capability.Text) || grant(Capability.Clipboard)) &&
                textInput}
            </section>
          )}
          {filePanel && (
            <div hidden={!filesVisible}>
              {credential && (
                <FileTools desktop={session} credential={credential} />
              )}
            </div>
          )}
        </div>
      )}
    </div>
  );
}

const container = document.getElementById("root");
if (container)
  createRoot(container).render(
    <StrictMode>
      <Screen />
    </StrictMode>,
  );
