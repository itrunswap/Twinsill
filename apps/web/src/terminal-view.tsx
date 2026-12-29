import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { Terminal } from "@xterm/xterm";
import { FitAddon } from "@xterm/addon-fit";
import {
  ClipboardPaste,
  Copy,
  Eraser,
  Power,
  RotateCw,
  Terminal as Prompt,
  X,
} from "lucide-react";
import type { TerminalProps } from "./terminal";
import { shellSize } from "./shell";
import { Loader } from "./ui";
import "@xterm/xterm/css/xterm.css";
import "./terminal.css";

function palette() {
  const dark = document.documentElement.dataset.theme === "obsidian";
  return {
    background: dark ? "#0c1019" : "#ffffff",
    foreground: dark ? "#e7eefc" : "#14223b",
    cursor: dark ? "#80afff" : "#1d4ed8",
    cursorAccent: dark ? "#0c1019" : "#ffffff",
    selectionBackground: dark ? "#375382" : "#c5dcff",
    black: "#182336",
    red: dark ? "#fa8085" : "#ba243b",
    green: dark ? "#50d6ae" : "#067751",
    yellow: dark ? "#f4cd83" : "#9e6203",
    blue: dark ? "#80afff" : "#1d4ed8",
    magenta: dark ? "#caa1ff" : "#7936ac",
    cyan: dark ? "#7adce9" : "#067682",
    white: "#d1d9e5",
  };
}

const shortcuts = [
  ["Ctrl+C", "\x03"],
  ["Tab", "\t"],
  ["Esc", "\x1b"],
  ["↑", "\x1b[A"],
  ["↓", "\x1b[B"],
  ["Ctrl+D", "\x04"],
] as const;

export default function TerminalView({
  name,
  theme,
  remote,
  pending,
  status,
  connect,
  close,
}: TerminalProps) {
  const screen = useRef<HTMLDivElement>(null);
  const renderer = useRef<Terminal | null>(null);
  const [font, setFont] = useState(15);
  const [connected, setConnected] = useState(false);
  const [size, setSize] = useState("");
  const [network, setNetwork] = useState("");
  const [hint, setHint] = useState("");
  const [selected, setSelected] = useState(false);
  const stream = remote?.shell;

  async function copy(term: Terminal) {
    if (!term.hasSelection()) return;
    try {
      await navigator.clipboard.writeText(term.getSelection());
      if (renderer.current === term) setHint("已复制选中文本");
    } catch {
      if (renderer.current === term)
        setHint("浏览器未允许复制，请检查剪贴板权限。");
    }
  }

  async function paste() {
    const term = renderer.current;
    if (!term || !connected) return;
    try {
      const text = await navigator.clipboard.readText();
      if (renderer.current !== term) return;
      if (text) term.paste(text);
      term.focus();
    } catch {
      if (renderer.current === term)
        setHint("无法读取剪贴板，请允许访问或使用系统粘贴快捷键。");
    }
  }

  useEffect(() => {
    if (!hint) return;
    const timer = setTimeout(() => setHint(""), 3200);
    return () => clearTimeout(timer);
  }, [hint]);

  useEffect(() => {
    if (!remote) return;
    let stopped = false;
    const refresh = () =>
      void remote
        .network()
        .then((value) => {
          if (!stopped) setNetwork(value);
        })
        .catch(() => {});
    refresh();
    const timer = setInterval(refresh, 2000);
    return () => {
      stopped = true;
      clearInterval(timer);
    };
  }, [remote]);

  const resize = useRef<() => void>(undefined);
  useLayoutEffect(() => {
    setConnected(false);
    setSelected(false);
    setHint("");
    setNetwork("");
    setSize("");
    const container = screen.current;
    if (!container || !remote || !stream) return;
    const term = new Terminal({
      theme: palette(),
      fontFamily: 'Consolas, "SFMono-Regular", "Liberation Mono", monospace',
      fontSize: font,
      lineHeight: 1.22,
      cursorBlink: true,
      scrollback: 3000,
      disableStdin: true,
      minimumContrastRatio: 4.5,
      allowProposedApi: false,
    });
    const fit = new FitAddon();
    term.loadAddon(fit);
    term.open(container);
    renderer.current = term;
    term.attachCustomKeyEventHandler((event) => {
      if (
        (event.ctrlKey || event.metaKey) &&
        event.key.toLowerCase() === "c" &&
        term.hasSelection()
      ) {
        if (event.type === "keydown") {
          event.preventDefault();
          void copy(term);
        }
        return false;
      }
      return true;
    });
    term.onSelectionChange(() => setSelected(term.hasSelection()));
    term.onData((text) => {
      if (!stream.input(text))
        setHint("输入过长或发送队列已满，本次输入未发送。");
    });
    const measure = () => {
      const proposed = fit.proposeDimensions();
      if (!proposed || !container.clientWidth || !container.clientHeight)
        return;
      const { cols, rows } = shellSize(proposed.cols, proposed.rows);
      term.resize(cols, rows);
      setSize(`${cols} × ${rows}`);
      stream.resize(cols, rows);
    };
    resize.current = measure;
    const bounds = new ResizeObserver(measure);
    bounds.observe(container);
    measure();
    const colors = new MutationObserver(() => {
      term.options.theme = palette();
    });
    colors.observe(document.documentElement, {
      attributes: true,
      attributeFilter: ["data-theme"],
    });

    let queued = 0;
    let detach: (() => void) | undefined;
    // Wait for the mounted renderer before draining any early PTY output.
    queueMicrotask(() => {
      if (renderer.current !== term) return;
      detach = stream.listen({
        opened() {
          term.options.disableStdin = false;
          setConnected(true);
          term.focus();
        },
        output(text) {
          queued += text.length;
          if (queued > 2 * 1024 * 1024) {
            remote.close("终端输出过快，已关闭连接。");
            return;
          }
          term.write(text, () => {
            queued -= text.length;
          });
        },
      });
    });
    return () => {
      detach?.();
      resize.current = undefined;
      colors.disconnect();
      bounds.disconnect();
      renderer.current = null;
      term.dispose();
    };
  }, [remote, stream]);

  useLayoutEffect(() => {
    const term = renderer.current;
    if (!term) return;
    term.options.fontSize = font;
    resize.current?.();
  }, [font]);

  const waiting = pending || (!!stream && !connected);
  const state = connected
    ? "已连接"
    : waiting
      ? "连接中"
      : status
        ? "已断开"
        : "待连接";
  const exit = connected ? "断开" : "关闭";
  return (
    <section className="terminal-panel" aria-label="远端终端">
      <header className="terminal-bar">
        <div className="terminal-id">
          <Prompt />
          <strong title={name}>{name}</strong>
          <span className="terminal-state" role="status">
            <i className={connected ? "dot online" : "dot"} />
            {state}
          </span>
          {connected && (
            <small>{[network, size].filter(Boolean).join(" · ")}</small>
          )}
        </div>
        <div className="terminal-actions">
          <select
            aria-label="终端字号"
            title="终端字号"
            value={font}
            onChange={(e) => setFont(Number(e.target.value))}
          >
            <option value={13}>小字号</option>
            <option value={15}>中字号</option>
            <option value={18}>大字号</option>
          </select>
          <button
            className="square"
            title="清屏"
            aria-label="清屏"
            disabled={!connected}
            onClick={() => {
              renderer.current?.clear();
              renderer.current?.focus();
            }}
          >
            <Eraser />
          </button>
          <button
            className="square"
            title="复制选中文本"
            aria-label="复制选中文本"
            disabled={!selected}
            onClick={() => {
              if (renderer.current) void copy(renderer.current);
            }}
          >
            <Copy />
          </button>
          <button
            className="square"
            title="粘贴"
            aria-label="粘贴"
            disabled={!connected}
            onClick={() => void paste()}
          >
            <ClipboardPaste />
          </button>
          {theme}
          <button
            className="terminal-exit"
            title={exit}
            aria-label={connected ? "断开" : "关闭终端"}
            onClick={close}
          >
            {connected ? <Power /> : <X />}
            <span>{exit}</span>
          </button>
        </div>
      </header>
      <div className="terminal-body">
        <div
          ref={screen}
          className="terminal-screen"
          onContextMenuCapture={(e) => {
            if (!connected) return;
            e.preventDefault();
            e.stopPropagation();
            void paste();
          }}
        />
        {!connected && (
          <div className="terminal-message">
            {waiting ? (
              <Loader
                label={
                  pending ? status || "正在申请终端权限" : "正在启动远端终端"
                }
              />
            ) : (
              <>
                <div className="empty-icon">
                  <Prompt />
                </div>
                <h2>{status || "远程终端"}</h2>
                <p>每次连接都需要被控端单独批准终端权限。</p>
                <div className="row">
                  <button onClick={close}>关闭</button>
                  <button className="primary" onClick={connect}>
                    {status ? <RotateCw /> : <Prompt />}
                    {status ? "重新连接" : "连接终端"}
                  </button>
                </div>
              </>
            )}
          </div>
        )}
        {hint && (
          <output role="status" className="terminal-hint">
            {hint}
          </output>
        )}
      </div>
      {connected && (
        <div className="terminal-keys" role="group" aria-label="终端快捷键">
          {shortcuts.map(([label, text]) => (
            <button
              key={label}
              onPointerDown={(e) => e.preventDefault()}
              onClick={() => {
                const term = renderer.current;
                if (
                  term?.modes.applicationCursorKeysMode &&
                  (label === "↑" || label === "↓")
                )
                  stream?.input(text.replace("[", "O"));
                else stream?.input(text);
                term?.focus();
              }}
            >
              {label}
            </button>
          ))}
        </div>
      )}
    </section>
  );
}
