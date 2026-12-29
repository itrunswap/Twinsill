import {
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type FormEvent,
} from "react";
import {
  ActionKind,
  Capability,
  RemoteSession,
  type DesktopState,
  type DisplayMode,
} from "./protocol";
import { sameMode } from "./replies";
import { FileTools } from "./file-connection";
import { TerminalDrawer } from "./terminal";
import { VideoQualityControls } from "./video-quality";
import { Surface, chords, sendChord } from "./surface";
import {
  ChevronUp,
  FolderOpen,
  Keyboard,
  Maximize,
  Minimize,
  Monitor,
  Power,
  SlidersHorizontal,
  Terminal,
  X,
} from "lucide-react";
import { errorText } from "./connection";

const notices: Record<string, string> = {
  input_disabled: "对方已关闭键鼠控制。",
  input_view_only: "对方仅允许此设备观看。",
  input_requires_screen: "当前共享来源仅支持观看。",
  input_unavailable: "对方电脑暂时无法接受键鼠操作。",
  capture_unavailable: "对方的屏幕采集暂不可用。",
};

export function Workspace({
  mobile = false,
  name,
  session,
  credential,
  state,
  cancel,
}: {
  mobile?: boolean;
  name?: string;
  session: RemoteSession;
  credential?: () => Uint8Array | undefined;
  state: DesktopState | undefined;
  cancel: () => void;
}) {
  const touch = mobile || matchMedia("(any-pointer: coarse)").matches;
  const [folded, fold] = useState(
    () => mobile && matchMedia("(orientation: landscape)").matches,
  );
  useEffect(() => {
    const media = matchMedia("(orientation: landscape)");
    const changed = () => {
      if (mobile) fold(media.matches);
    };
    media.addEventListener("change", changed);
    return () => media.removeEventListener("change", changed);
  }, [mobile]);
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
  const [terminal, showTerminal] = useState<RemoteSession>();
  const terminalVisible = terminal === session && !!credential;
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

  function closeTerminal() {
    showTerminal(undefined);
    requestAnimationFrame(() => {
      view.current
        ?.querySelector<HTMLElement>(".surface")
        ?.focus({ preventScroll: true });
    });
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
      setFullscreen(Boolean(document.fullscreenElement));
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
      <div className="workspace-stage" inert={terminalVisible}>
        <Surface
          session={session}
          state={state}
          scale={scale}
          volume={volume}
          mobile={touch}
          controls={surfaceControls}
          onToolAction={closeMenu}
        />
        {(status || state?.notice) && (
          <output role="status" className="session-notice">
            {status ||
              (state?.notice &&
                (Object.hasOwn(notices, state.notice)
                  ? notices[state.notice]
                  : state.notice))}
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
        className={
          folded && !menuOpen ? "session-tools folded" : "session-tools"
        }
        onKeyDown={(event) => {
          if (menuOpen && event.key === "Escape") {
            event.preventDefault();
            event.stopPropagation();
            closeMenu();
          }
        }}
      >
        {folded && !menuOpen && (
          <button
            className="unfold"
            aria-label="展开会话工具"
            onClick={() => fold(false)}
          >
            <Monitor />
          </button>
        )}
        <div className="capsule" hidden={folded && !menuOpen}>
          <span className="session-name">
            <i className="dot online" />
            <strong>{name || session.device}</strong>
            <small>
              {!state ? "连接媒体" : state.can_input ? "控制中" : "仅观看"}
            </small>
          </span>
          <button
            className="session-trigger"
            type="button"
            ref={menuButton}
            title={menuOpen ? "收起会话操作" : "会话操作"}
            aria-label={menuOpen ? "收起会话操作" : "会话操作"}
            aria-expanded={menuOpen}
            disabled={terminalVisible}
            aria-controls="session-menu"
            onClick={toggleMenu}
          >
            <SlidersHorizontal />
            <span>画质与设置</span>
          </button>
          {credential && (
            <button
              title="文件抽屉"
              aria-label="文件抽屉"
              aria-expanded={filesVisible}
              onClick={() => {
                showTerminal(undefined);
                showFiles({ session, visible: !filesVisible });
                setMenuOpen(false);
                showKeyboard(false);
              }}
            >
              <FolderOpen />
            </button>
          )}
          {credential && (
            <button
              title="远端终端"
              aria-label="远端终端"
              aria-expanded={terminalVisible}
              onClick={() => {
                if (terminalVisible) return closeTerminal();
                session.send(ActionKind.Release);
                setMenuOpen(false);
                showKeyboard(false);
                if (filesVisible) showFiles({ session, visible: false });
                showTerminal(session);
              }}
            >
              <Terminal />
            </button>
          )}
          {state?.can_input &&
            !terminalVisible &&
            (mobile ? (
              <button
                aria-label="键盘与组合键"
                aria-pressed={keyboard}
                onClick={() => {
                  showKeyboard(!keyboard);
                  setMenuOpen(false);
                  if (filesVisible) showFiles({ session, visible: false });
                }}
              >
                <Keyboard />
              </button>
            ) : (
              <label className="chord-picker" title="发送组合键">
                <Keyboard />
                <select
                  aria-label="发送组合键"
                  value=""
                  onChange={(event) => sendChord(session, event.target.value)}
                >
                  <option value="" disabled>
                    发送组合键
                  </option>
                  {Object.keys(chords).map((c) => (
                    <option key={c}>{c}</option>
                  ))}
                </select>
              </label>
            ))}
          {!mobile && document.fullscreenEnabled && (
            <button
              aria-label={fullscreen ? "退出全屏" : "全屏"}
              onClick={() =>
                run(async () => {
                  if (document.fullscreenElement)
                    await document.exitFullscreen();
                  else await view.current?.requestFullscreen();
                })
              }
            >
              {fullscreen ? <Minimize /> : <Maximize />}
            </button>
          )}
          <button
            aria-label="断开"
            title="断开"
            className="disconnect"
            onClick={cancel}
          >
            <Power />
          </button>
          <button
            aria-label="收起会话工具"
            title="收起"
            onClick={() => {
              fold(true);
              setMenuOpen(false);
            }}
          >
            <ChevronUp />
          </button>
        </div>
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
                    if (document.fullscreenElement)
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
      {terminalVisible && (
        <TerminalDrawer
          desktop={session}
          name={name || session.device}
          credential={credential}
          close={closeTerminal}
        />
      )}
      {mobile && state?.can_input && !filesVisible && !terminalVisible && (
        <div className="mobile-chords">
          {Object.keys(chords).map((c) => (
            <button key={c} onClick={() => sendChord(session, c)}>
              {c}
            </button>
          ))}
        </div>
      )}
      {(filePanel || keyboardVisible) && (
        <div
          className={
            filesVisible ? "workspace-aux file-drawer" : "workspace-aux"
          }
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
              <div className="spread">
                <h2>快捷文件</h2>
                <button
                  className="plain square"
                  aria-label="关闭文件抽屉"
                  onClick={() => showFiles({ session, visible: false })}
                >
                  <X />
                </button>
              </div>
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
