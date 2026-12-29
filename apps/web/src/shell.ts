import { TerminalOutput } from "./terminal-output.ts";

type Codec = Pick<
  typeof import("../public/core/nexdesk_core.js"),
  "collaboration_packet" | "decode_collaboration"
>;
type Size = { cols: number; rows: number };
type Listener = { opened: () => void; output: (text: string) => void };
type Request =
  | { kind: "open" | "resize"; size: Size }
  | { kind: "input" | "close" };

export const SHELL_CHUNK = 4096;
export const unavailable = "被控端无法启动用户终端 PTY，或未授予终端权限";
const streamId = 1;
const highWater = 64 * 1024;
const pendingLimit = 1024 * 1024;
const encoder = new TextEncoder();

export function shellSize(cols: number, rows: number): Size {
  return {
    cols: Math.max(2, Math.min(512, Math.floor(cols) || 2)),
    rows: Math.max(2, Math.min(256, Math.floor(rows) || 2)),
  };
}

export function createShellChannel(peer: RTCPeerConnection) {
  const channel = peer.createDataChannel("nexdesk-shell", {
    id: 6,
    negotiated: true,
    ordered: true,
    protocol: "nexdesk.shell.v1",
  });
  channel.binaryType = "arraybuffer";
  return channel;
}

// One long-lived stream. Unlike the file RPC channel, every reply has ID 1
// and a JSON string (Rust unit variant), not a {kind: ...} object.
export class ShellStream {
  private readonly channel: RTCDataChannel;
  private readonly core: Codec;
  private readonly ended: (reason: string) => void;
  private readonly filter = new TerminalOutput();
  private state: "connecting" | "opening" | "open" | "closed" = "connecting";
  private timer?: number;
  private resizeTimer?: number;
  private size = shellSize(80, 24);
  private sentSize?: Size;
  private listener?: Listener;
  private earlyOutput = "";
  private queue: Uint8Array[] = [];
  private pending = 0;

  constructor(
    channel: RTCDataChannel,
    core: Codec,
    ended: (reason: string) => void,
  ) {
    this.channel = channel;
    this.core = core;
    this.ended = ended;
    channel.bufferedAmountLowThreshold = highWater / 2;
    channel.addEventListener("open", this.open);
    channel.addEventListener("message", this.receive);
    channel.addEventListener("bufferedamountlow", this.flush);
    channel.addEventListener("error", this.interrupted);
    channel.addEventListener("close", this.interrupted);
    this.timer = window.setTimeout(
      () => this.finish("终端通道连接超时，请重新连接。"),
      14_000,
    );
    if (channel.readyState === "open") this.open();
  }

  listen(listener: Listener) {
    this.listener = listener;
    if (this.state === "open") {
      listener.opened();
      if (this.earlyOutput) listener.output(this.earlyOutput);
      this.earlyOutput = "";
    }
    return () => {
      if (this.listener === listener) this.listener = undefined;
    };
  }

  private send(message: Request, bytes: Uint8Array = new Uint8Array()) {
    const packet = this.core.collaboration_packet(
      streamId,
      JSON.stringify(message),
      bytes,
    );
    this.channel.send(packet.slice());
  }

  private open = () => {
    if (this.state !== "connecting") return;
    this.state = "opening";
    clearTimeout(this.timer);
    this.timer = window.setTimeout(
      () => this.finish("远端终端启动超时，请重新连接。"),
      12_000,
    );
    try {
      this.sentSize = this.size;
      this.send({ kind: "open", size: this.size });
    } catch {
      this.interrupted();
    }
  };

  private receive = (event: MessageEvent<unknown>) => {
    if (this.state === "closed") return;
    try {
      if (
        !(event.data instanceof ArrayBuffer) ||
        event.data.byteLength > SHELL_CHUNK + 256
      )
        throw new Error();
      const packet = this.core.decode_collaboration(new Uint8Array(event.data));
      try {
        if (packet.id() !== streamId) throw new Error();
        const reply: unknown = JSON.parse(packet.message());
        const data = packet.bytes();
        if (reply === "output" && this.state === "open") {
          if (!data.length || data.length > SHELL_CHUNK) throw new Error();
          const text = this.filter.write(data);
          if (!text) return;
          if (this.listener) this.listener.output(text);
          else {
            // The RTC channel can open before React mounts the terminal.
            if (this.earlyOutput.length + text.length > pendingLimit)
              throw new Error();
            this.earlyOutput += text;
          }
          return;
        }
        if (data.length !== 0) throw new Error();
        if (reply === "opened" && this.state === "opening") {
          clearTimeout(this.timer);
          this.state = "open";
          this.flush();
          this.listener?.opened();
        } else if (reply === "unavailable" && this.state === "opening") {
          this.finish(unavailable);
        } else if (reply === "ended" && this.state === "open") {
          this.finish("远端终端进程已退出");
        } else throw new Error();
      } finally {
        packet.free();
      }
    } catch {
      this.finish("终端数据无效，连接已关闭。");
    }
  };

  resize(cols: number, rows: number) {
    if (this.state === "closed") return;
    this.size = shellSize(cols, rows);
    if (this.state !== "open") return;
    clearTimeout(this.resizeTimer);
    this.resizeTimer = window.setTimeout(() => {
      this.resizeTimer = undefined;
      this.flush();
    }, 100);
  }

  input(text: string) {
    if (this.state !== "open" || !text || text.length > pendingLimit)
      return false;
    const bytes = encoder.encode(text);
    // Reserve the whole paste before sending its first byte. Never submit a
    // partial command if the peer stops reading.
    if (this.pending + bytes.length > pendingLimit || this.queue.length >= 1024)
      return false;
    for (let start = 0; start < bytes.length; ) {
      let end = Math.min(start + SHELL_CHUNK, bytes.length);
      while (end < bytes.length && (bytes[end]! & 0xc0) === 0x80) end--;
      this.queue.push(bytes.subarray(start, end));
      start = end;
    }
    this.pending += bytes.length;
    this.flush();
    return true;
  }

  private flush = () => {
    if (this.state !== "open" || this.channel.readyState !== "open") return;
    try {
      if (
        this.resizeTimer === undefined &&
        this.channel.bufferedAmount <= highWater &&
        (this.size.cols !== this.sentSize?.cols ||
          this.size.rows !== this.sentSize?.rows)
      ) {
        this.send({ kind: "resize", size: this.size });
        this.sentSize = this.size;
      }
      while (this.queue.length && this.channel.bufferedAmount <= highWater) {
        const bytes = this.queue.shift()!;
        this.pending -= bytes.length;
        this.send({ kind: "input" }, bytes);
      }
    } catch {
      this.interrupted();
    }
  };

  private interrupted = () => this.finish("终端连接已中断，请重新连接。");

  private finish(reason: string) {
    if (this.state === "closed") return;
    this.close();
    this.ended(reason);
  }

  close() {
    if (this.state === "closed") return;
    this.state = "closed";
    clearTimeout(this.timer);
    clearTimeout(this.resizeTimer);
    this.listener = undefined;
    this.earlyOutput = "";
    this.queue = [];
    this.pending = 0;
    const channel = this.channel;
    channel.removeEventListener("open", this.open);
    channel.removeEventListener("message", this.receive);
    channel.removeEventListener("bufferedamountlow", this.flush);
    channel.removeEventListener("error", this.interrupted);
    channel.removeEventListener("close", this.interrupted);
    try {
      if (channel.readyState === "open") this.send({ kind: "close" });
    } catch {
      // The peer may have already closed SCTP.
    }
    channel.close();
  }
}
