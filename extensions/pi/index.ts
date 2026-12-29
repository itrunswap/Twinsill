import { spawn, type ChildProcessByStdio } from "node:child_process";
import type { Readable, Writable } from "node:stream";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import {
  decodeKittyPrintable,
  isKeyRelease,
  isKeyRepeat,
  wrapTextWithAnsi,
  matchesKey,
  parseKey,
  truncateToWidth,
  type TUI,
  type TuiMouseEvent,
  type TuiMouseEventResult,
} from "@earendil-works/pi-tui";

import { cli, entitlementMessage, selectTarget } from "./account.ts";
import { PolicyGate, type ControlAction } from "./policy.ts";

type Bridge = ChildProcessByStdio<Writable, Readable, null>;

const frameLimit = 220_000;
const validSgr = /\x1b\[(?:0|[34]8;2;\d{1,3};\d{1,3};\d{1,3})m/gu;
const keyNames: Record<string, number> = {
  enter: 0x28,
  return: 0x28,
  escape: 0x29,
  esc: 0x29,
  backspace: 0x2a,
  tab: 0x2b,
  space: 0x2c,
  insert: 0x49,
  home: 0x4a,
  pageup: 0x4b,
  delete: 0x4c,
  end: 0x4d,
  pagedown: 0x4e,
  right: 0x4f,
  left: 0x50,
  down: 0x51,
  up: 0x52,
};
const punctuation = [
  ["-", "_", 0x2d],
  ["=", "+", 0x2e],
  ["[", "{", 0x2f],
  ["]", "}", 0x30],
  ["\\", "|", 0x31],
  [";", ":", 0x33],
  ["'", '"', 0x34],
  ["`", "~", 0x35],
  [",", "<", 0x36],
  [".", ">", 0x37],
  ["/", "?", 0x38],
] as const;

function chord(key: string): number[] {
  const flags = { ctrl: 0xe0, shift: 0xe1, alt: 0xe2, super: 0xe3 } as const;
  const usages = new Set<number>();
  for (;;) {
    const prefix = /^(ctrl|shift|alt|super)\+/u.exec(key)?.[1] as
      | keyof typeof flags
      | undefined;
    if (!prefix) break;
    usages.add(flags[prefix]);
    key = key.slice(prefix.length + 1);
  }
  let usage = keyNames[key.toLowerCase()];
  if (/^[a-z]$/iu.test(key)) {
    usage = key.toLowerCase().charCodeAt(0) - 93;
    if (key !== key.toLowerCase()) usages.add(flags.shift);
  } else if (/^[0-9]$/u.test(key)) {
    usage = 0x1e + ((Number(key) + 9) % 10);
  } else if (/^f(?:[1-9]|1[0-2])$/u.test(key)) {
    usage = 0x39 + Number(key.slice(1));
  } else {
    const symbol = punctuation.find(
      ([base, shift]) => base === key || shift === key,
    );
    if (symbol) {
      usage = symbol[2];
      if (key === symbol[1]) usages.add(flags.shift);
    } else if (key.length === 1 && "!@#$%^&*()".includes(key)) {
      usage = 0x1e + "!@#$%^&*()".indexOf(key);
      usages.add(flags.shift);
    }
  }
  return usage === undefined
    ? []
    : [...usages, usage].map((value) => 0x70000 + value);
}

type Engine = "auto" | "native" | "webrtc";

export function bridgeArgs(
  origin: string,
  device: string,
  control: boolean,
  engine: Engine,
  account = false,
) {
  const args = ["bridge", origin, device];
  if (account) args.push("--account", "--require-ai");
  if (control) args.push("--control");
  if (engine !== "auto") args.push("--engine", engine);
  return args;
}

function launch(
  origin: string,
  device: string,
  control: boolean,
  engine: Engine,
  account: boolean,
): Bridge {
  const { executable, env } = cli();
  const args = bridgeArgs(origin, device, control, engine, account);
  return spawn(executable, args, {
    env,
    stdio: ["pipe", "pipe", "ignore"],
    windowsHide: true,
  });
}

export class DesktopComponent {
  private child?: Bridge;
  private code = "";
  private invalidPassword = false;
  private line = "";
  private pending = "";
  private frame: string[] = [];
  private status = "输入连接密码（6 至 24 位可见英文字符，不含空格）";
  private fingerprint = "";
  private fingerprintView?: { columns: number; rows: number };
  private mode: "password" | "waiting" | "local" | "remote" | "approval" =
    "password";
  private previousMode: "local" | "remote" = "local";
  private gate = new PolicyGate();
  private approvalView?: { columns: number; rows: number };
  private typed = "";
  private releasing = false;
  private started = false;
  private viewport = { cols: 72, rows: 14 };
  private sentSize = "";
  private closed = false;
  private mouseButton = 0;
  private previousPointer = 0;
  private isFocused = false;

  private readonly tui: TUI;
  private readonly origin: string;
  private readonly device: string;
  private readonly control: boolean;
  private readonly done: (result: string) => void;
  private readonly engine: Engine;
  private readonly account: boolean;
  private readonly vault: boolean;

  constructor(
    tui: TUI,
    origin: string,
    device: string,
    control: boolean,
    done: (result: string) => void,
    engine: Engine = "auto",
    account = false,
    vault = false,
  ) {
    this.tui = tui;
    this.origin = origin;
    this.device = device;
    this.control = control;
    this.done = done;
    this.engine = engine;
    this.account = account;
    this.vault = account && vault;
    if (this.vault) this.start();
  }

  get focused() {
    return this.isFocused;
  }
  set focused(value: boolean) {
    if (
      !value &&
      this.isFocused &&
      (this.mode === "remote" || this.mode === "approval")
    )
      this.local();
    this.isFocused = value;
  }

  private start() {
    this.mode = "waiting";
    this.status = "正在连接设备";
    const child = launch(
      this.origin,
      this.device,
      this.control,
      this.engine,
      this.account,
    );
    this.child = child;
    child.stdin.on("error", () => this.finish("终端连接进程已关闭。"));
    child.stdout.setEncoding("utf8").on("data", (chunk: string) => {
      this.pending += chunk;
      if (this.pending.length > frameLimit * 2) {
        this.finish("终端进程返回的数据过大。");
        return;
      }
      const lines = this.pending.split("\n");
      this.pending = lines.pop() ?? "";
      for (const line of lines) {
        if (line.length > frameLimit) {
          this.finish("终端进程返回的数据过大。");
          return;
        }
        try {
          this.receive(JSON.parse(line) as Record<string, unknown>);
        } catch {
          this.finish("终端连接协议无效。");
          return;
        }
      }
    });
    child.on("error", () =>
      this.finish("无法启动 Twinsill CLI。请检查本地可执行文件路径。"),
    );
    child.on("close", (code: number | null) =>
      this.finish(code === 0 ? "会话已结束。" : "会话建立失败或网络中断。"),
    );
    this.tui.requestRender();
  }

  private send(message: { kind: string; [key: string]: unknown }) {
    const input = this.child?.stdin;
    const barrier =
      message.kind === "release" ||
      message.kind === "close" ||
      (message.kind === "pointer" &&
        message.down === false &&
        message.button !== 0);
    // Node drains accepted writes in order, including the barriers queued
    // before end(). Dropping either barrier can leave remote keys held down.
    if (input?.writable && (barrier || input.writableLength < 8192))
      input.write(JSON.stringify(message) + "\n");
  }

  private receive(event: Record<string, unknown>) {
    switch (event.event) {
      case "ready":
        if (event.version !== 1 || this.started || (!this.code && !this.vault))
          throw new Error("bridge version or state");
        this.started = true;
        this.send({
          kind: "start",
          version: 1,
          ...(this.vault ? { use_vault: true } : { code: this.code }),
          ...this.viewport,
        });
        this.code = "";
        break;
      case "error":
        this.finish(
          event.code === "ai_entitlement_required"
            ? entitlementMessage
            : "无法核验账号或设备权限。",
        );
        return;
      case "identity":
        if (
          typeof event.fingerprint !== "string" ||
          !/^[A-Za-z0-9_-]{43}$/u.test(event.fingerprint)
        )
          throw new Error("identity");
        this.fingerprint = event.fingerprint;
        this.fingerprintView = undefined;
        this.status = "与被控端核对完整指纹后按 Enter";
        break;
      case "waiting":
        this.status = "等待被控端批准";
        break;
      case "connected":
        this.mode = "local";
        this.status = "本地命令模式 · help 查看命令";
        break;
      case "status":
        if (
          this.mode === "approval" ||
          (this.releasing && event.remote_mode === true)
        )
          break;
        this.releasing = false;
        this.status =
          typeof event.text === "string"
            ? event.text.replace(/[^ -~]/gu, " ")
            : "";
        this.mode = event.remote_mode === true ? "remote" : "local";
        break;
      case "desktop":
        if (
          event.remote_mode === false &&
          (this.mode === "remote" ||
            (this.mode === "approval" && this.previousMode === "remote"))
        )
          this.local();
        break;
      case "frame":
        if (!Array.isArray(event.lines) || event.lines.length > 30)
          throw new Error("frame");
        this.frame = event.lines.map((line: unknown) => {
          if (
            typeof line !== "string" ||
            !/^[▀]*$/u.test(line.replace(validSgr, ""))
          )
            throw new Error("frame row");
          return line;
        });
        break;
      case "ended":
        this.finish("会话已结束。");
        break;
    }
    this.tui.requestRender();
  }

  private local() {
    this.gate.reset();
    this.typed = "";
    this.releasing = true;
    this.approvalView = undefined;
    this.status = "本地人工接管 · help 查看命令";
    this.mode = "local";
    this.line = "";
    this.mouseButton = 0;
    this.send({ kind: "release" });
    this.tui.requestRender();
  }

  private remoteInput(data: string) {
    const paste = /^\x1b\[200~([\s\S]*)\x1b\[201~$/u.exec(data);
    if (paste || /^[ -~]{2,}$/u.test(data)) {
      // Never let an embedded newline submit a second command, or act as
      // approval. Unsupported input is rejected as a whole.
      const text = paste?.[1] ?? data;
      if (!/^[ -~]{1,128}$/u.test(text)) {
        this.status = "仅支持粘贴单行可见英文字符，最多 128 位";
        this.tui.requestRender();
        return;
      }
      this.submit({ kind: "text", text });
      return;
    }
    const key = parseKey(data);
    if (!key || !chord(key).length) return;
    const submit = /(?:^|\+)(enter|return)$|^ctrl\+[jm]$/u.test(key);
    this.submit({ kind: "keys", key, text: submit ? this.typed : undefined });
  }

  private submit(action: ControlAction) {
    if (this.mode !== "local" && this.mode !== "remote") return;
    this.previousMode = this.mode;
    this.apply(this.gate.submit(action));
  }

  private apply(action?: ControlAction) {
    this.approvalView = undefined;
    if (action?.kind === "keys") {
      const key = action.key;
      if (action.text !== undefined) this.typed = "";
      else if (key === "backspace") this.typed = this.typed.slice(0, -1);
      else if (key === "space" || key === "tab" || key.length === 1)
        this.typed = (this.typed + (key.length === 1 ? key : " ")).slice(-512);
      this.send({ kind: "keys", codes: chord(key) });
    } else if (action?.kind === "text") {
      this.typed = (this.typed + action.text).slice(-512);
      for (const ch of action.text)
        this.send({ kind: "keys", codes: chord(ch === " " ? "space" : ch) });
    } else if (action) {
      this.send(action);
    }
    if (this.gate.pending) {
      this.mode = "approval";
      this.tui.requestRender();
    } else if (!action) {
      this.status = `已获准继续 ${this.gate.maxSteps} 步`;
      this.tui.requestRender();
    }
  }

  private renderApproval(width: number) {
    const { columns, rows } = this.tui.terminal;
    const available = Math.min(width, columns);
    this.approvalView = undefined;
    const pending = this.gate.pending;
    if (!pending || available < 16)
      return [truncateToWidth("请扩大终端后审批", width)];
    const lines = [`待人工审批 · ${this.device}`, pending.reason];
    if (pending.kind === "risk") {
      const action = pending.action;
      if (action.kind === "keys") lines.push(`按键  ${action.key}`);
      if ("text" in action && action.text) lines.push(`内容  ${action.text}`);
      lines.push("Enter 批准本次执行", "Esc 拒绝并切回本地人工接管");
    } else {
      lines.push(`Enter 继续 ${this.gate.maxSteps} 步`, "Esc 人工接管结束");
    }
    const panel = lines.flatMap((line) =>
      wrapTextWithAnsi(line.replace(/[\p{Cc}\p{Cf}]/gu, " "), available),
    );
    if (rows < panel.length)
      return [truncateToWidth("请扩大终端后审批，Esc 拒绝", width)];
    this.approvalView = { columns, rows };
    return panel;
  }

  render(width: number) {
    if (this.mode === "approval") return this.renderApproval(width);
    if (this.mode === "waiting" && this.fingerprint) {
      const { columns, rows } = this.tui.terminal;
      this.fingerprintView = undefined;
      const available = Math.min(width, columns);
      const lines = [];
      // The bridge accepts exactly 43 ASCII characters. Never ellipsize
      // an identity or let Enter confirm a partially rendered fingerprint.
      if (available >= 16) {
        for (let i = 0; i < this.fingerprint.length; i += available) {
          lines.push(this.fingerprint.slice(i, i + available));
        }
      }
      if (!lines.length || rows < lines.length + 2)
        return [truncateToWidth("请扩大终端后核对指纹", width)];
      this.fingerprintView = { columns, rows };
      return [
        truncateToWidth(`Twinsill · ${this.device}`, available),
        available >= 32 ? this.status : "核对指纹后回车",
        ...lines,
      ];
    }
    const cols = Math.max(1, Math.min(width - 1, 100));
    const rows = Math.max(1, Math.min(this.tui.terminal.rows - 8, 30));
    this.viewport = { cols, rows };
    if (
      `${cols}:${rows}` !== this.sentSize &&
      (this.mode === "local" || this.mode === "remote")
    ) {
      this.sentSize = `${cols}:${rows}`;
      this.send({ kind: "size", cols, rows });
    }
    const image = this.frame.slice(0, rows);
    const footer =
      this.mode === "password"
        ? "> " + "•".repeat(this.code.length)
        : this.mode === "local"
          ? "> " + this.line
          : this.mode === "remote"
            ? "Ctrl+G 本地命令 · Ctrl+Q 退出"
            : this.fingerprint;
    return [`Twinsill · ${this.device}`, this.status, ...image, footer].map(
      (line) => truncateToWidth(line, width),
    );
  }

  handleInput(data: string) {
    if (this.closed || isKeyRelease(data)) return;
    if (this.mode === "approval") {
      if (matchesKey(data, "escape") || matchesKey(data, "ctrl+g")) {
        this.local();
      } else if (matchesKey(data, "ctrl+q")) {
        this.local();
        this.finish("已关闭远程桌面。");
      } else if (
        matchesKey(data, "enter") &&
        !isKeyRepeat(data) &&
        this.approvalView?.columns === this.tui.terminal.columns &&
        this.approvalView.rows === this.tui.terminal.rows
      ) {
        this.mode = this.previousMode;
        this.apply(this.gate.approve());
        this.tui.requestRender();
      }
      return;
    }
    if (
      matchesKey(data, "ctrl+q") ||
      (this.mode !== "remote" && matchesKey(data, "escape"))
    ) {
      this.finish("已关闭远程桌面。");
      return;
    }
    if (this.mode === "remote") {
      if (matchesKey(data, "ctrl+g")) this.local();
      else {
        this.remoteInput(data);
      }
      return;
    }
    const character = decodeKittyPrintable(data) ?? data;
    if (this.mode === "password") {
      if (this.invalidPassword) {
        if (matchesKey(data, "enter") || matchesKey(data, "backspace")) {
          this.invalidPassword = false;
          this.status = "请重新输入连接密码";
        }
      } else if (matchesKey(data, "enter")) {
        if (/^[!-~]{6,24}$/u.test(this.code)) this.start();
        else this.status = "请输入 6 至 24 位连接密码";
      } else if (matchesKey(data, "backspace")) {
        this.code = this.code.slice(0, -1);
        this.status = "输入连接密码";
      } else {
        // Accept terminal bracketed paste as one edit. Never submit a valid
        // prefix after a rejected key or a paste that exceeds the limit.
        const pasted = /^\x1b\[200~([\s\S]*)\x1b\[201~$/u.exec(data);
        if (!pasted && character.startsWith("\x1b")) return;
        const next = this.code + (pasted?.[1] ?? character);
        if (/^[!-~]{1,24}$/u.test(next)) {
          this.code = next;
          this.status = "输入连接密码";
        } else {
          this.code = "";
          this.invalidPassword = true;
          this.status =
            "输入无效，已清空。按回车后重新输入 6 至 24 位密码，不含空格";
        }
      }
    } else if (
      this.mode === "waiting" &&
      this.fingerprint &&
      this.fingerprintView?.columns === this.tui.terminal.columns &&
      this.fingerprintView.rows === this.tui.terminal.rows &&
      matchesKey(data, "enter")
    ) {
      this.fingerprint = "";
      this.fingerprintView = undefined;
      this.send({ kind: "trust", accept: true });
    } else if (this.mode === "local") {
      if (matchesKey(data, "enter")) {
        this.submit({ kind: "local", text: this.line });
        this.line = "";
      } else if (matchesKey(data, "backspace"))
        this.line = this.line.slice(0, -1);
      else {
        const edit =
          /^\x1b\[200~([ -~]+)\x1b\[201~$/u.exec(data)?.[1] ?? character;
        if (/^[ -~]+$/u.test(edit) && this.line.length + edit.length <= 128)
          this.line += edit;
      }
    }
    this.tui.requestRender();
  }

  handleMouse(event: TuiMouseEvent): TuiMouseEventResult | undefined {
    if (
      this.mode !== "remote" ||
      event.type === "click" ||
      event.type === "wheel"
    )
      return;
    const move = event.type === "move" || event.type === "drag";
    const row = event.y - 2;
    if (row < 0 || row >= this.frame.length || event.x < 0) {
      if (event.type === "release" && this.mouseButton) this.local();
      return;
    }
    if (move && Date.now() - this.previousPointer < 24)
      return { handled: true, render: false };
    this.previousPointer = Date.now();
    if (event.type === "press")
      this.mouseButton = { left: 1, right: 2, middle: 3, none: 0 }[
        event.button
      ];
    this.submit({
      kind: "pointer",
      col: event.x,
      row,
      button: move ? 0 : this.mouseButton,
      down: event.type === "press",
    });
    if (event.type === "release") this.mouseButton = 0;
    return {
      handled: true,
      capture: event.type === "press",
      focus: event.type === "press",
      render: false,
    };
  }

  invalidate() {}

  dispose() {
    this.gate.reset();
    this.typed = "";
    if (this.mode === "approval" || this.mode === "remote")
      this.send({ kind: "release" });
    this.code = "";
    this.frame = [];
    this.pending = "";
    const child = this.child;
    this.send({ kind: "close" });
    this.child = undefined;
    child?.stdin.end();
    if (child) {
      setTimeout(() => {
        if (child.exitCode === null) child.kill();
      }, 1000).unref();
    }
  }

  finish(result: string) {
    if (this.closed) return;
    this.closed = true;
    this.dispose();
    this.done(result);
  }
}

export default function twinsill(pi: ExtensionAPI) {
  let active: DesktopComponent | undefined;
  const dispose = () => {
    active?.dispose();
    active = undefined;
  };
  pi.on("session_shutdown", () => active?.finish("会话已关闭。"));
  const connect: Parameters<ExtensionAPI["registerCommand"]>[1] = {
    description: "通过本地 Twinsill CLI 查看和控制远程桌面",
    handler: async (args, ctx) => {
      if (!ctx.hasUI || ctx.mode !== "tui" || active) return;
      const engine = args.trim() || "auto";
      if (engine !== "auto" && engine !== "native" && engine !== "webrtc") {
        ctx.ui.notify("可用传输方式为 auto、native、webrtc。", "warning");
        return;
      }
      const target = await selectTarget(ctx.ui);
      if (!target) return;
      const { origin, device, account, vault } = target;
      const mode = await ctx.ui.select("申请的权限", ["只读观看", "键鼠控制"]);
      if (!mode) return;
      try {
        const ended = await ctx.ui.custom<string>(
          (tui, _theme, _keys, done) => {
            active = new DesktopComponent(
              tui,
              origin,
              device,
              mode === "键鼠控制",
              done,
              engine,
              account,
              vault,
            );
            return active;
          },
        );
        if (ended) ctx.ui.notify(ended, "info");
      } finally {
        dispose();
      }
    },
  };
  pi.registerCommand("twinsill", connect);
  pi.registerCommand("nexdesk", connect);
}
