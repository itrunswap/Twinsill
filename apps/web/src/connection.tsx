import { useEffect, useRef, useState } from "react";
import {
  RemoteSession,
  forgetIdentity,
  shellRequest,
  validPassword,
  type ConnectionOptions,
  type DesktopState,
  type ResumeGrant,
} from "./protocol";
import { fileIntent, type FileIntent } from "./files";
import type { FileKind } from "./file-connection";
import {
  handleConnectionDialogKey,
  loadConnectionPermissions,
  PermissionsDialog,
  storeConnectionPermissions,
} from "./connection-permissions";
import { type Device, type VaultEntry, message } from "./api";
import type { Account } from "./account-state";
import { decryptDevicePassword, encryptDevicePassword } from "./vault-crypto";
import { go } from "./navigation";
import { deviceName, formatId, Modal, Password } from "./ui";
import { ShieldCheck } from "lucide-react";

export type Mode = "desktop" | "shell" | FileKind | "preview";
type Request = {
  device: string;
  kind: Mode;
  files?: File[];
  write?: boolean;
  bound?: Device;
};
type Prompt = { request: Request; error?: string };

type Target = Pick<
  ConnectionOptions,
  "device" | "input" | "capabilities" | "purpose" | "boundIdentity"
>;

function clearCode(code: { current: Uint8Array | undefined }) {
  code.current?.fill(0);
  code.current = undefined;
}

export function errorText(error: unknown) {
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

export function useConnection(account: Account, path: string) {
  const [prompt, setPrompt] = useState<Prompt>();
  const [route, setRoute] = useState("");
  const [device, setDevice] = useState("");
  const [permissions, setPermissions] = useState(loadConnectionPermissions);
  const [editingPermissions, setEditingPermissions] = useState(false);
  const decrypting = useRef(0);
  const preferencesButton = useRef<HTMLElement | null>(null);
  const [status, setStatus] = useState("");
  const [connecting, setConnecting] = useState(false);
  const [session, setSession] = useState<{
    remote: RemoteSession;
    intent?: FileIntent;
    pendingCancels: Set<number>;
  }>();
  const [desktop, setDesktop] = useState<DesktopState>();
  const [fingerprint, setFingerprint] = useState("");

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
      setFingerprint("");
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
            : null;
        if (!target?.closest("[inert]")) target?.focus({ preventScroll: true });
      });
    }
  };

  const cancel = () => {
    decrypting.current++;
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
      accountSession: Boolean(account.user),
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

  async function start(
    { device, kind, files = [], write = false, bound }: Request,
    password: string,
    save = false,
  ) {
    if (!/^[0-9]{9}$/u.test(device)) throw new Error("请输入 9 位设备识别码。");
    if (!window.isSecureContext || !window.RTCPeerConnection)
      throw new Error("请使用支持视频通话的新版浏览器，通过安全网址打开页面。");
    if (!validPassword(password))
      throw new Error(
        "请输入 6 至 24 位连接密码，可使用英文字母、数字和标点，不含空格。",
      );
    const intent =
      kind === "browse" || kind === "deliver"
        ? fileIntent(kind, files, write)
        : undefined;
    const next =
      kind === "preview"
        ? "/wall"
        : intent
          ? "/files"
          : kind === "shell"
            ? "/terminal/" + device
            : "/session/" + device;
    const settings =
      kind === "preview" ? { input: false, capabilities: 0 } : permissions;
    if (
      path === "/wall" &&
      kind === "desktop" &&
      document.fullscreenEnabled &&
      !document.fullscreenElement
    )
      void document.documentElement
        .requestFullscreen()
        .catch(() =>
          account.notify("浏览器未允许全屏，可在会话工具栏中手动开启。"),
        );
    cancel();
    setPrompt(undefined);
    setDevice(device);
    setRoute(next);
    if (path !== next) go(next);
    const code = new TextEncoder().encode(password);
    const owner: ConnectionAttempt = {
      controller: new AbortController(),
      intent,
      pendingCancels: new Set<number>(),
    };
    // Terminal reconnects always require a fresh, independently approved session.
    if (kind !== "shell") savedCode.current = code.slice();
    attempt.current = owner;
    setConnecting(true);
    setStatus("验证被控设备");
    try {
      const connected = await open(
        owner,
        {
          device,
          ...(kind === "shell"
            ? shellRequest
            : intent
              ? {
                  purpose: intent.purpose,
                  input: intent.input,
                  capabilities: intent.capabilities,
                }
              : { purpose: { kind: "desktop" }, ...settings }),
          boundIdentity: bound?.fingerprint,
        },
        code,
      );
      install(owner, connected);
      if (save && bound && account.avk && attempt.current === owner) {
        try {
          const encrypted = await encryptDevicePassword(
            account.avk,
            device,
            password,
          );
          if (attempt.current !== owner) return;
          await account.api.request(
            "/user/vault/" + device,
            "PUT",
            {
              ...encrypted,
              fingerprint: connected.verifiedIdentity,
              expected_revision: bound.revision ?? 0,
            },
            owner.controller.signal,
          );
          await account.reload();
          account.notify("设备密码已加密保存。");
        } catch (error) {
          if (!owner.controller.signal.aborted)
            account.notify("密码未保存。" + message(error));
        }
      }
    } catch (error) {
      if (
        attempt.current === owner &&
        bound &&
        (error === "pairing rejected" || errorText(error).includes("连接密码"))
      ) {
        setPrompt({
          request: { device, kind, files, write, bound },
          error: "连接密码未通过验证，请重新输入。",
        });
      }
      finish(owner, errorText(error));
    } finally {
      code.fill(0);
    }
  }

  async function request(request: Request, password?: string, save = false) {
    const ticket = ++decrypting.current;
    const { device, bound } = request;
    try {
      if (
        password === undefined &&
        request.kind === "desktop" &&
        route === "/wall" &&
        active.current?.device === device &&
        active.current.verifiedIdentity === bound?.fingerprint &&
        savedCode.current
      ) {
        password = new TextDecoder().decode(savedCode.current);
      } else if (password === undefined && bound?.has_vault && account.avk) {
        const item = await account.api.request<VaultEntry>(
          "/user/vault/" + device,
        );
        if (ticket !== decrypting.current) return;
        if (item.device_id !== device || item.fingerprint !== bound.fingerprint)
          throw new Error("金库与设备指纹不匹配，请独立核实后手工连接。");
        password = await decryptDevicePassword(account.avk, device, item);
      }
      if (ticket !== decrypting.current) return;
      if (password === undefined) setPrompt({ request });
      else await start(request, password, save);
    } catch (error) {
      if (ticket !== decrypting.current) return;
      if (bound) setPrompt({ request, error: message(error) });
      else account.notify(message(error));
    }
  }

  useEffect(() => {
    if (route && route !== path) {
      cancel();
      setRoute("");
      setStatus("");
    }
    setEditingPermissions(false);
    setPrompt(undefined);
    return () => {
      decrypting.current++;
    };
  }, [path]);

  function edit(id: string) {
    preferencesButton.current =
      document.activeElement instanceof HTMLElement
        ? document.activeElement
        : null;
    setDevice(id);
    setEditingPermissions(true);
  }
  function closePreferences() {
    setEditingPermissions(false);
    requestAnimationFrame(() => preferencesButton.current?.focus());
  }

  const dialogs = (
    <>
      {prompt && (
        <Modal
          title={
            prompt.request.kind === "preview"
              ? "只读预览"
              : prompt.request.kind === "desktop"
                ? "连接设备"
                : prompt.request.kind === "shell"
                  ? "连接远端终端"
                  : "连接文件中心"
          }
          close={() => setPrompt(undefined)}
        >
          <form
            className="stack"
            onSubmit={(e) => {
              e.preventDefault();
              const fields = new FormData(e.currentTarget);
              void request(
                prompt.request,
                String(fields.get("password")),
                fields.has("save"),
              );
            }}
          >
            <div className="inset">
              <strong>
                {prompt.request.bound
                  ? deviceName(prompt.request.bound)
                  : "设备"}
              </strong>{" "}
              · {formatId(prompt.request.device)}
            </div>
            {prompt.request.kind === "shell" && (
              <p>终端需要被控端单独授权。请使用设备连接密码。</p>
            )}
            {prompt.error && <div role="alert">{prompt.error}</div>}
            <Password label="设备连接密码" device />
            {prompt.request.bound &&
              (account.avk ? (
                <label className="check">
                  <input type="checkbox" name="save" />
                  加密保存至云金库
                </label>
              ) : (
                <p>
                  本地金库已锁定。本次可手工连接，或前往「我的账号」输入登录密码解锁。
                </p>
              ))}
            <div className="spread">
              {prompt.request.kind === "desktop" && (
                <button
                  type="button"
                  onClick={() => edit(prompt.request.device)}
                >
                  <ShieldCheck />
                  连接权限
                </button>
              )}
              <button className="primary">开始连接</button>
            </div>
          </form>
        </Modal>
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
    </>
  );
  return {
    modalOpen: Boolean(prompt || fingerprint || editingPermissions),
    session,
    desktop,
    connecting,
    status,
    dialogs,
    request,
    cancel,
    edit,
    permissions,
    device,
    credential: () =>
      active.current && active.current === session?.remote
        ? savedCode.current?.slice()
        : undefined,
  };
}
export type Connection = ReturnType<typeof useConnection>;
