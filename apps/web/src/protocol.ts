import {
  checkReply,
  sameMode,
  validMode,
  type DisplayMode,
} from "./replies.ts";
import { createShellChannel, ShellStream, unavailable } from "./shell.ts";
export type { DisplayMode } from "./replies.ts";

type BrowserCore = typeof import("../public/core/nexdesk_core.js");

let runtime: Promise<BrowserCore> | undefined;

export function browserCore(): Promise<BrowserCore> {
  runtime ??= (async () => {
    // Use the same public asset in development and production. Vite appends
    // ?import to relative module URLs, which public assets reject.
    const version = "directory-auto-v2";
    const entry = new URL("/core/nexdesk_core.js?v=" + version, location.href)
      .href;
    const core = (await import(/* @vite-ignore */ entry)) as BrowserCore;
    const wasm = await core.default({
      module_or_path: new URL(
        "/core/nexdesk_core_bg.wasm?v=" + version,
        location.href,
      ),
    });
    if (
      typeof core.BrowserPairing.for_route !== "function" ||
      typeof wasm.browserpairing_for_route !== "function"
    )
      throw new Error("页面与连接组件版本不一致，请刷新页面。");
    return core;
  })().catch((error: unknown) => {
    runtime = undefined;
    throw error;
  });
  return runtime;
}

export type DesktopState = {
  generation: number;
  can_input: boolean;
  selected: string;
  security?: { display_mode_hint?: boolean };
  displays: { id: string; label: string }[];
  width: number;
  height: number;
  notice: string;
  hardware_encoding?: boolean;
  capture_zero_copy?: boolean;
  h264_profile_idc?: number;
};

export const Capability = {
  Audio: 1,
  Clipboard: 2,
  FileRead: 4,
  FileWrite: 8,
  Display: 16,
  Text: 32,
  Shell: 64,
  Delivery: 128,
} as const;

export const desktopMask =
  Capability.Audio |
  Capability.Clipboard |
  Capability.Display |
  Capability.Text;
const managerMask = Capability.FileRead | Capability.FileWrite;

export type Purpose =
  | { kind: "desktop" }
  | { kind: "shell" }
  | { kind: "browse" }
  | {
      kind: "deliver";
      manifest: readonly (readonly [string, number | null])[];
    };

export function validPassword(value: string) {
  return /^[!-~]{6,24}$/u.test(value);
}

function validRequest(kind: Purpose["kind"], input: boolean, bits: number) {
  if (!Number.isSafeInteger(bits) || bits < 0 || bits > 255) return false;
  switch (kind) {
    case "desktop":
      return (
        (bits & ~desktopMask) === 0 && (input || !(bits & Capability.Text))
      );
    case "deliver":
      return !input && bits === Capability.Delivery;
    case "shell":
      return !input && bits === Capability.Shell;
    case "browse":
      return (
        !input &&
        (bits & ~managerMask) === 0 &&
        Boolean(bits & Capability.FileRead)
      );
    default:
      return false;
  }
}

export const shellRequest = {
  purpose: { kind: "shell" },
  input: false,
  capabilities: Capability.Shell,
} as const;

type Target = Pick<
  ConnectionOptions,
  "device" | "input" | "capabilities" | "purpose"
>;

export function checkTarget(target: Target) {
  const { device, input, capabilities, purpose } = target;
  if (
    !/^[0-9]{9}$/u.test(device) ||
    typeof input !== "boolean" ||
    !validRequest(purpose.kind, input, capabilities)
  )
    throw new Error("连接请求无效，请重新选择操作。");
  if (purpose.kind === "deliver") {
    if (purpose.manifest.length < 1 || purpose.manifest.length > 32)
      throw new Error("每次可发送 1 至 32 项，请分批发送。");
    for (const [name, size] of purpose.manifest) {
      if (
        typeof name !== "string" ||
        !name ||
        name === "." ||
        name === ".." ||
        /[ .]$/u.test(name) ||
        /[<>:"/\\|?*\u0000-\u001f\u007f\u202a-\u202e\u2066-\u2069]/u.test(
          name,
        ) ||
        new TextEncoder().encode(name).length > 255 ||
        (size !== null &&
          (!Number.isSafeInteger(size) || size < 0 || size > 512 * 1024 ** 3))
      )
        throw new Error("文件名或大小不受支持，请重新选择。");
    }
  }
}

export const ActionKind = {
  Move: 1,
  Button: 2,
  Wheel: 3,
  Key: 4,
  Release: 5,
  Select: 6,
  Close: 7,
  Heartbeat: 8,
} as const;
export type ActionKind = (typeof ActionKind)[keyof typeof ActionKind];

type Action = {
  kind: ActionKind;
  generation: number;
  x: number;
  y: number;
  code: number;
  down: boolean;
  display: string;
};

type Reply<T> = { value: T; data: Uint8Array };
type Waiting = {
  kind: string;
  display: unknown;
  mode: unknown;
  accept: (data: Reply<unknown>) => void;
  fail: (reason: Error) => void;
  timer: number;
  unlisten: () => void;
};

const controlHighWater = 32 * 1024;
const channelHighWater = 64 * 1024;
const channelRequests = 32;

class Channel {
  private pending = new Map<number, Waiting>();
  private outgoing = new Map<number, Uint8Array<ArrayBuffer>>();
  private serial = 0;

  private readonly channel: RTCDataChannel;
  private readonly core: BrowserCore;
  private readonly sessionClosed: () => boolean;

  constructor(
    channel: RTCDataChannel,
    core: BrowserCore,
    sessionClosed: () => boolean,
  ) {
    this.channel = channel;
    this.core = core;
    this.sessionClosed = sessionClosed;
    channel.binaryType = "arraybuffer";
    channel.bufferedAmountLowThreshold = channelHighWater;
    channel.addEventListener("message", this.receive);
    channel.addEventListener("close", this.close);
    channel.addEventListener("bufferedamountlow", this.flush);
  }

  private receive = (event: MessageEvent<unknown>) => {
    if (!(event.data instanceof ArrayBuffer)) {
      this.close();
      return;
    }
    try {
      const packet = this.core.decode_collaboration(new Uint8Array(event.data));
      try {
        const serial = packet.id();
        const waiting = this.pending.get(serial);
        if (!waiting) return;
        const data = packet.bytes();
        const result = checkReply(
          waiting.kind,
          JSON.parse(packet.message()),
          data.length,
          waiting,
        );
        this.take(serial);
        if (typeof result === "string") waiting.fail(new Error(result));
        else waiting.accept({ value: result, data });
      } finally {
        packet.free();
      }
    } catch {
      this.close();
    }
  };

  close = () => {
    this.channel.removeEventListener("message", this.receive);
    this.channel.removeEventListener("close", this.close);
    this.channel.removeEventListener("bufferedamountlow", this.flush);
    for (const serial of this.pending.keys()) {
      this.take(serial)?.fail(new Error("会话通道已关闭。"));
    }
    this.channel.close();
  };

  private take(serial: number) {
    const waiting = this.pending.get(serial);
    if (!waiting) return;
    this.outgoing.delete(serial);
    this.pending.delete(serial);
    window.clearTimeout(waiting.timer);
    waiting.unlisten();
    return waiting;
  }

  private flush = () => {
    if (this.sessionClosed() || this.channel.readyState !== "open") return;
    for (const [serial, packet] of this.outgoing) {
      if (this.channel.bufferedAmount > channelHighWater) return;
      this.outgoing.delete(serial);
      try {
        this.channel.send(packet);
      } catch {
        this.close();
        return;
      }
    }
  };

  async request<T>(
    message: { kind: string; [key: string]: unknown },
    data = new Uint8Array(),
    signal?: AbortSignal,
  ): Promise<Reply<T>> {
    signal?.throwIfAborted();
    if (
      this.sessionClosed() ||
      this.channel.readyState !== "open" ||
      this.pending.size >= channelRequests
    ) {
      throw new Error("会话通道暂不可用。");
    }
    const serial = (this.serial = (this.serial % 0xffffffff) + 1);
    return new Promise((accept, fail) => {
      const packet = this.core.collaboration_packet(
        serial,
        JSON.stringify(message),
        data,
      );
      const timer = window.setTimeout(() => {
        this.take(serial)?.fail(new Error("远端操作超时。"));
      }, 30_000);
      const abort = () => {
        if (this.take(serial)) fail(signal?.reason);
      };
      this.pending.set(serial, {
        kind: message.kind,
        display: message.display,
        mode: message.mode,
        accept: (result) => accept(result as Reply<T>),
        fail,
        timer,
        unlisten: () => signal?.removeEventListener("abort", abort),
      });
      signal?.addEventListener("abort", abort, { once: true });
      this.outgoing.set(serial, packet.slice());
      this.flush();
    });
  }

  onOpen(callback: () => void) {
    let active = true;
    const ready = () => {
      if (active && !this.sessionClosed()) callback();
    };
    if (this.channel.readyState === "open") queueMicrotask(ready);
    else this.channel.addEventListener("open", ready, { once: true });
    return () => {
      active = false;
      this.channel.removeEventListener("open", ready);
    };
  }
}

type IceConfiguration = { servers: RTCIceServer[]; relay_only: boolean };

type Route = {
  id: string;
  ice: IceConfiguration;
  pairing?: number;
};

type Answer = {
  sdp: string;
  grant: "view" | "control";
  resume: string;
  remote: { origin: string; device: string };
  capabilities: number;
  video_enabled?: boolean;
};

export type ResumeGrant = {
  // Never loop indefinitely when the peer repeatedly opens and closes a channel.
  retries: readonly number[];
  token: string;
  identity: string;
  input: boolean;
  capabilities: number;
};

export type ConnectionOptions = {
  purpose: Purpose;
  device: string;
  code: Uint8Array;
  input: boolean;
  capabilities: number;
  resume?: ResumeGrant;
  expectedIdentity?: string;
  // A directory identity is an extra constraint, never a substitute for local trust.
  boundIdentity?: string;
  accountSession?: boolean;
  signal: AbortSignal;
  trust: (identity: string) => Promise<boolean>;
  status: (text: string) => void;
  desktop: (state: DesktopState) => void;
  closed: (reason: string, resume?: ResumeGrant) => void;
};

// Interpret only authenticated session attributes. Never display a peer's raw
// error, path or arbitrary SDP text to the user.
function checkRejection(sdp: string, desktop: boolean) {
  const prefix = "a=x-nexdesk-transport:";
  const attributes = sdp.split(/\r?\n/u);
  let advertised = false;
  for (const line of attributes) {
    if (line.startsWith("m=")) break;
    if (!line.startsWith(prefix)) continue;
    if (advertised)
      throw new Error("收到重复的连接信息，请更新两端版本后重试。");
    advertised = true;
    let info: {
      rejection?: unknown;
      native_video_issue?: string;
      transport_engines?: unknown;
    };
    try {
      const body = line.slice(prefix.length);
      if (body.length > 8192) throw new Error();
      info = JSON.parse(atob(body.replaceAll("-", "+").replaceAll("_", "/")));
      if (!info || typeof info !== "object") throw new Error();
    } catch {
      throw new Error("收到的连接信息无效，请更新两端版本后重试。");
    }
    const cause = info.rejection;
    if (cause === undefined || cause === null) {
      if (
        !Array.isArray(info.transport_engines) ||
        !info.transport_engines.includes("webrtc")
      )
        throw new Error("对方暂不支持网页连接，请对方检查连接方式或更新邻窗。");
      continue;
    }
    if (!desktop && typeof cause === "object" && "files" in cause) {
      switch (cause.files) {
        case "share_unavailable":
          throw new Error("对方的共享目录暂不可用，请对方检查文件访问设置。");
        case "receive_unavailable":
          throw new Error("对方的接收目录不可用，请对方选择可写入的文件夹。");
        case "disabled":
          throw new Error("对方已关闭此文件操作。");
        case "trusted_only":
          throw new Error("对方只允许已授权的可信设备访问文件。");
        case "declined":
          throw new Error("对方拒绝了这次文件请求。");
        case "approval_timeout":
          throw new Error("还没收到对方确认，请提醒对方查看文件请求。");
        default:
          throw new Error("本次文件请求没有获得允许。");
      }
    }
    if (cause === "declined") throw new Error("对方拒绝了这次连接。");
    if (cause === "approval_timeout")
      throw new Error("还没收到对方确认，请提醒对方查看连接请求。");
    if (cause === "web_rtc_startup_failed")
      throw new Error("对方暂时无法启动网页连接，请对方重启邻窗后重试。");
    if (cause === "engine_mismatch" || cause === "web_rtc_unavailable")
      throw new Error("对方暂不支持网页连接，请对方检查连接方式或更新邻窗。");
    if (desktop && info.native_video_issue === "screen_recording_denied")
      throw new Error(
        "对方的 Mac 尚未允许共享屏幕，请对方在「隐私与安全性」中允许邻窗录屏。",
      );
    if (desktop && cause === "capture_unavailable")
      throw new Error("暂时无法显示对方画面，请对方检查屏幕共享。");
    throw new Error("对方暂时无法建立连接，请稍后重试。");
  }
}

export function checkAnswer(target: Target, origin: string, answer: Answer) {
  checkTarget(target);
  const desktop = target.purpose.kind === "desktop";
  const invalid = () => new Error("被控端返回的授权或连接信息无效。");
  if (
    answer?.remote?.origin !== origin ||
    answer.remote.device !== target.device ||
    typeof answer.sdp !== "string" ||
    answer.sdp.length > 48 * 1024
  )
    throw invalid();
  checkRejection(answer.sdp, desktop || target.purpose.kind === "shell");
  if (target.purpose.kind === "shell" && !answer.capabilities)
    throw new Error(unavailable);
  const video =
    answer.video_enabled === undefined ? true : answer.video_enabled;
  if (
    video !== desktop ||
    !["view", "control"].includes(answer.grant) ||
    (!target.input && answer.grant === "control") ||
    !validRequest(
      target.purpose.kind,
      answer.grant === "control",
      answer.capabilities,
    ) ||
    (answer.capabilities & ~target.capabilities) !== 0 ||
    typeof answer.resume !== "string" ||
    !/^[A-Za-z0-9_-]{43}$/u.test(answer.resume) ||
    (!desktop &&
      (!/^m=application /mu.test(answer.sdp) ||
        /^m=(?!application )/mu.test(answer.sdp)))
  )
    throw invalid();
}

class StartUnsupported extends Error {}

const responseLimit = 80 * 1024;

async function post<T>(
  url: string,
  body: unknown,
  parent: AbortSignal,
  timeout: number,
  purpose?: Purpose["kind"],
  accountSession = false,
): Promise<T> {
  const controller = new AbortController();
  const cancel = () => controller.abort(parent.reason);
  parent.throwIfAborted();
  parent.addEventListener("abort", cancel, { once: true });
  const timer = window.setTimeout(
    () => controller.abort(new Error("连接服务响应超时，请稍后再试。")),
    timeout,
  );
  try {
    const response = await fetch(url, {
      method: "POST",
      cache: "no-store",
      credentials: accountSession ? "same-origin" : "omit",
      redirect: "error",
      headers: { "Content-Type": "application/json", "X-NexDesk-Pairing": "2" },
      body: JSON.stringify(body),
      signal: controller.signal,
    });
    if (!response.ok) {
      if (response.status === 400 && url.endsWith("/start"))
        throw new StartUnsupported("对方暂不支持当前连接方式，请更新邻窗。");
      if (response.status === 400 && purpose === "deliver")
        throw new Error("对方未确认支持单独收件，请更新对方的邻窗后重试。");
      if (response.status === 400 && purpose === "shell")
        throw new Error("被控端暂不支持独立终端通道，请更新被控端后重试。");
      if (response.status === 403 && purpose === "shell")
        throw new Error(unavailable);
      const messages: Record<number, string> = {
        401: "无法验证连接密码，请核对密码和大小写。",
        403: "这次连接没有获得允许，请和对方确认是否收到请求。",
        404: "设备离线或设备 ID 不存在。",
        409: "被控端正忙，请稍后重试。",
        410: "协商已过期，请重新连接。",
        426: "两端连接版本不兼容，请更新邻窗并刷新网页。",
        429: url.endsWith("/session")
          ? "请求过于频繁，请稍后重试。"
          : "被控端正忙，请稍后重试。",
        503:
          response.headers.get("x-nexdesk-route-issue") === "registry-not-ready"
            ? "设备目录尚未就绪，请稍后重试。"
            : url.endsWith("/session")
              ? "连接服务暂不可用，请稍后重试。"
              : "暂时无法转发连接请求，请稍后重试。",
      };
      throw new Error(
        messages[response.status] ?? "连接服务暂时无法完成请求。",
      );
    }
    const reader = response.body?.getReader();
    if (!reader) throw new Error("服务未返回数据。");
    let received = 0;
    let raw = "";
    const decoder = new TextDecoder("utf-8", { fatal: true });
    try {
      for (;;) {
        const chunk = await reader.read();
        if (chunk.done) break;
        received += chunk.value.byteLength;
        if (received > responseLimit)
          throw new Error("连接服务返回的数据过大，请稍后重试。");
        raw += decoder.decode(chunk.value, { stream: true });
      }
      const result: unknown = JSON.parse(raw + decoder.decode());
      if (!result || typeof result !== "object" || Array.isArray(result))
        throw new Error("连接服务返回的数据无效。");
      return result as T;
    } finally {
      await reader.cancel();
    }
  } finally {
    clearTimeout(timer);
    parent.removeEventListener("abort", cancel);
  }
}

function gather(peer: RTCPeerConnection, signal: AbortSignal): Promise<void> {
  return new Promise((resolve, reject) => {
    const done = () => {
      clearTimeout(timer);
      peer.removeEventListener("icegatheringstatechange", changed);
      signal.removeEventListener("abort", abort);
      if (signal.aborted) reject(signal.reason);
      else resolve();
    };
    const changed = () => {
      if (peer.iceGatheringState === "complete") done();
    };
    const abort = () => done();
    const timer = window.setTimeout(done, 6_000);
    peer.addEventListener("icegatheringstatechange", changed);
    signal.addEventListener("abort", abort, { once: true });
    if (signal.aborted) abort();
    else changed();
  });
}

const iceUrl = /^(stuns?|turns?):[^\/@#\s]{1,250}$/u;
function checkIce(ice: IceConfiguration) {
  if (
    !Array.isArray(ice.servers) ||
    ice.servers.length > 8 ||
    typeof ice.relay_only !== "boolean" ||
    ice.servers.some((server) => {
      if (!server) return true;
      const { urls, username, credential } = server;
      return (
        !Array.isArray(urls) ||
        urls.length === 0 ||
        urls.length > 4 ||
        urls.some((url) => typeof url !== "string" || !iceUrl.test(url)) ||
        typeof username !== "string" ||
        username.length > 256 ||
        typeof credential !== "string" ||
        credential.length > 256
      );
    })
  ) {
    throw new Error("连接服务返回的配置无效，请稍后重试。");
  }
  if (
    ice.relay_only &&
    !ice.servers.some(
      (server) =>
        Array.isArray(server.urls) &&
        server.urls.some((url) => /^turns?:/u.test(url)),
    )
  )
    throw new Error("当前没有可用的中转服务，请稍后再试或联系管理员。");
}

const pin = (device: string) => `nexdesk:trust:v1:${device}`;
function readSaved(key: string) {
  try {
    return localStorage.getItem(key);
  } catch {
    return null;
  }
}

export function forgetIdentity(device: string) {
  localStorage.removeItem(pin(device));
}

// Only session-level attributes apply to the file channel. Early v2 peers
// still acknowledged late cancellations without reporting a published file.
export function advertisesCancelResult(sdp: string): boolean {
  for (const line of sdp.split(/\r?\n/u)) {
    if (line.startsWith("m=")) break;
    if (/^a=x-nexdesk-cancel-result:0*[1-9][0-9]*$/u.test(line)) return true;
  }
  return false;
}

// The route determines which OPAQUE exchange is permitted. An old host may
// reject an unknown start field before issuing any challenge. That is the sole
// retry case and requires a new route at the same proof version.
export async function startPairing(
  core: BrowserCore,
  device: string,
  code: Uint8Array,
  signal: AbortSignal,
  accountSession = false,
) {
  try {
    for (const initial of [true, false]) {
      const route = await post<Route>(
        `/api/v1/devices/${device}/session`,
        { version: 1 },
        signal,
        10_000,
        undefined,
        accountSession,
      );
      if (
        typeof route?.id !== "string" ||
        !/^[A-Za-z0-9_-]{43}$/u.test(route.id) ||
        (route.pairing !== undefined && route.pairing !== 2) ||
        (!initial && route.pairing !== 2)
      )
        throw new Error("连接服务版本不一致，请更新邻窗后重试。");
      signal.throwIfAborted();
      const path = `/api/v1/sessions/${route.id}`;
      const automatic = initial && route.pairing === 2;
      const context = core.BrowserPairing.for_route(code.slice(), automatic);
      try {
        const challenge = await post<{ proof_version?: number }>(
          `${path}/start`,
          JSON.parse(context.request()),
          signal,
          10_000,
        );
        if (challenge.proof_version !== route.pairing)
          throw new Error("对方的验证版本与当前服务不一致。");
        return { route, path, context, challenge };
      } catch (error) {
        context.free();
        if (!automatic || !(error instanceof StartUnsupported)) throw error;
      }
    }
    throw new Error("对方暂不支持当前连接方式，请更新邻窗。");
  } finally {
    code.fill(0);
  }
}

export function buildOffer(
  target: Target,
  origin: string,
  sdp: string,
  resume?: ResumeGrant,
) {
  checkTarget(target);
  const { device, capabilities } = target;
  const desktop = target.purpose.kind === "desktop";
  const shell = target.purpose.kind === "shell";
  if (
    !/^m=application /mu.test(sdp) ||
    (!desktop && /^m=(?!application )/mu.test(sdp)) ||
    (shell && resume)
  )
    throw new Error("当前浏览器无法单独打开此连接，请更新浏览器。");
  const engines = btoa(JSON.stringify({ transport_engines: ["webrtc"] }))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/, "");

  return JSON.stringify({
    sdp: sdp.replace(
      "\nm=",
      `\na=x-nexdesk-transport:${engines}\r\na=x-nexdesk-${desktop || shell ? "approval" : "file"}-errors:1\r\nm=`,
    ),
    request_input: target.input,
    video_enabled: desktop ? undefined : false,
    delivery:
      target.purpose.kind === "deliver" ? target.purpose.manifest : undefined,
    resume: resume?.token ?? null,
    capabilities,
    remote: { device, origin },
  });
}

export class RemoteSession {
  readonly stream = new MediaStream();
  private readonly collaborationChannel?: Channel;
  private readonly fileChannel?: Channel;
  readonly shell?: ShellStream;
  private latest?: DesktopState;
  private heartbeat?: number;
  private openTimer?: number;
  private disconnectTimer?: number;
  private closed = false;
  private installed = false;
  private fileReady = false;
  private foreground = true;
  private readonly keys = new Set<number>();
  private readonly buttons = new Set<number>();
  private inputRelease?: "pending" | "sent";
  private resetInput?: () => void;

  private readonly peer: RTCPeerConnection;
  private readonly control: RTCDataChannel;
  private readonly core: BrowserCore;
  private readonly options: ConnectionOptions;
  readonly capabilities: number;
  readonly cancelReportsCommit: boolean;
  readonly grant: "view" | "control";
  private readonly identity: string;
  private readonly resumeToken: string;

  private constructor(
    peer: RTCPeerConnection,
    control: RTCDataChannel,
    core: BrowserCore,
    options: ConnectionOptions,
    capabilities: number,
    cancelReportsCommit: boolean,
    grant: "view" | "control",
    identity: string,
    resumeToken: string,
    collaboration: RTCDataChannel | undefined,
    files: RTCDataChannel | undefined,
    stream: MediaStream,
    shell?: RTCDataChannel,
  ) {
    this.peer = peer;
    this.control = control;
    this.core = core;
    this.options = options;
    this.capabilities = capabilities;
    this.cancelReportsCommit = cancelReportsCommit;
    this.grant = grant;
    this.identity = identity;
    this.resumeToken = resumeToken;
    this.stream = stream;
    const sessionClosed = () => this.closed;
    if (collaboration)
      this.collaborationChannel = new Channel(
        collaboration,
        core,
        sessionClosed,
      );
    if (files) this.fileChannel = new Channel(files, core, sessionClosed);
    control.binaryType = "arraybuffer";
    const desktop = options.purpose.kind === "desktop";
    if (shell) {
      this.shell = new ShellStream(shell, core, (reason) => this.close(reason));
    } else if (files && !desktop) {
      files.addEventListener("close", () =>
        this.close("文件连接已中断。", true),
      );
      this.files.onOpen(() => {
        this.fileReady = true;
        clearTimeout(this.openTimer);
      });
    }
    control.addEventListener("open", () => {
      if (this.closed) return;
      if (desktop || shell) clearTimeout(this.openTimer);
      this.send(ActionKind.Heartbeat);
      this.heartbeat = window.setInterval(
        () => this.send(ActionKind.Heartbeat),
        750,
      );
    });
    control.addEventListener("message", (event: MessageEvent<unknown>) => {
      if (this.closed) return;
      try {
        if (!(event.data instanceof ArrayBuffer)) throw new Error();
        const reply = JSON.parse(
          core.decode_control(new Uint8Array(event.data)),
        ) as { state?: DesktopState; ended?: number };
        if (reply.state) {
          const previous = this.latest;
          this.latest = reply.state;
          if (
            previous &&
            (previous.generation !== reply.state.generation ||
              (previous.can_input && !reply.state.can_input))
          )
            this.send(ActionKind.Release);
          this.publishDesktop();
        } else
          this.close(reply.ended === 1 ? "被控端已撤销授权。" : "会话已结束。");
      } catch {
        this.close("控制数据无效。");
      }
    });
    control.addEventListener("close", () => this.close("连接已中断。", true));
    peer.addEventListener("connectionstatechange", () => {
      if (this.closed) return;
      if (peer.connectionState === "failed") {
        this.close("网络连接中断。", true);
      } else if (
        peer.connectionState === "connected" &&
        this.disconnectTimer !== undefined
      ) {
        clearTimeout(this.disconnectTimer);
        this.disconnectTimer = undefined;
        this.send(ActionKind.Heartbeat);
        this.publishDesktop();
      } else if (
        peer.connectionState === "disconnected" &&
        this.disconnectTimer === undefined
      ) {
        this.send(ActionKind.Release);
        this.disconnectTimer = window.setTimeout(
          () => this.close("网络连接中断。", true),
          14_000,
        );
        this.publishDesktop();
      }
    });
    this.openTimer = window.setTimeout(
      () => this.close("两台电脑暂时连不上，请确认两边网络正常后重试。"),
      14_000,
    );
  }

  private publishDesktop() {
    if (!this.latest) return;
    this.options.desktop(
      this.disconnectTimer === undefined
        ? this.latest
        : {
            ...this.latest,
            can_input: false,
            notice: "网络暂时中断，正在等待原连接恢复…",
          },
    );
  }

  static async connect(options: ConnectionOptions): Promise<RemoteSession> {
    const { device, code, capabilities, signal } = options;
    const origin = location.origin;
    const shell = options.purpose.kind === "shell";
    let core: BrowserCore;
    try {
      checkTarget(options);
      core = await browserCore();
      signal.throwIfAborted();
    } catch (error) {
      code.fill(0);
      throw error;
    }
    const { route, path, context, challenge } = await startPairing(
      core,
      device,
      code,
      signal,
      options.accountSession,
    );
    let peer: RTCPeerConnection | undefined;
    try {
      signal.throwIfAborted();
      const previous =
        options.expectedIdentity ??
        options.resume?.identity ??
        readSaved(pin(device)) ??
        "";
      const proof = JSON.parse(
        context.authenticate(JSON.stringify(challenge), previous),
      ) as {
        identity: string;
        proof: unknown;
      };
      if (options.boundIdentity && options.boundIdentity !== proof.identity) {
        throw new Error("设备指纹与绑定记录不匹配，已停止连接。");
      }
      if (!previous && !(await options.trust(proof.identity))) {
        throw new Error("未确认被控设备指纹。");
      }
      const scoped = route.pairing === 2;
      const ice = scoped
        ? await post<IceConfiguration>(
            `${path}/authenticate`,
            proof.proof,
            signal,
            10_000,
          )
        : route.ice;
      checkIce(ice);
      peer = new RTCPeerConnection({
        iceServers: ice.servers,
        iceTransportPolicy: ice.relay_only ? "relay" : "all",
        bundlePolicy: "max-bundle",
      });
      const stream = new MediaStream();
      peer.addEventListener("track", ({ track, receiver }) => {
        if (track.kind === "video" && "jitterBufferTarget" in receiver) {
          try {
            receiver.jitterBufferTarget = 0;
          } catch {
            // Some embedded browsers expose a read-only playout target.
          }
        }
        stream.addTrack(track);
      });
      if (options.purpose.kind === "desktop")
        peer.addTransceiver("video", { direction: "recvonly" });
      if (capabilities & Capability.Audio) {
        peer.addTransceiver("audio", { direction: "recvonly" });
      }
      const channels = [
        peer.createDataChannel("nexdesk-control", {
          negotiated: true,
          id: 0,
          protocol: "nexdesk.control.v2",
        }),
        shell
          ? undefined
          : peer.createDataChannel("nexdesk-collaboration", {
              negotiated: true,
              id: 2,
              protocol: "nexdesk.collaboration.v1",
            }),
        shell
          ? undefined
          : peer.createDataChannel("nexdesk-files", {
              negotiated: true,
              id: 4,
              protocol: "nexdesk.files.v1",
            }),
      ] as const;
      const pty = shell ? createShellChannel(peer) : undefined;
      await peer.setLocalDescription(await peer.createOffer());
      await gather(peer, signal);
      const sdp = peer.localDescription?.sdp;
      if (
        ice.relay_only &&
        !/^a=candidate:.* typ relay(?:\s|$)/mu.test(sdp ?? "")
      )
        throw new Error("暂时连不上中转服务，请检查本机网络后重试。");
      if (!sdp?.includes("\na=candidate:"))
        throw new Error("暂时无法建立连接，请检查本机网络后重试。");
      const description: unknown = JSON.parse(
        context.offer(buildOffer(options, origin, sdp, options.resume), scoped),
      );
      options.status(options.resume ? "验证原会话授权" : "等待被控电脑同意");
      const reply = await post<{ answer: string }>(
        `${path}/finish`,
        description,
        signal,
        45_000,
        options.purpose.kind,
      );
      if (typeof reply.answer !== "string" || !reply.answer)
        throw new Error("连接服务返回的数据无效。");
      const answer = JSON.parse(context.answer(reply.answer)) as Answer;
      checkAnswer(options, origin, answer);
      options.status(
        shell
          ? "正在打开远端终端"
          : options.purpose.kind === "desktop"
            ? "正在打开画面"
            : options.purpose.kind === "deliver"
              ? "正在连接对方接收文件夹"
              : "正在打开对方文件夹",
      );
      const session = new RemoteSession(
        peer,
        channels[0],
        core,
        options,
        answer.capabilities,
        advertisesCancelResult(answer.sdp),
        answer.grant,
        proof.identity,
        answer.resume,
        channels[1],
        channels[2],
        stream,
        pty,
      );
      peer = undefined;
      try {
        await session.peer.setRemoteDescription({
          type: "answer",
          sdp: answer.sdp,
        });
        signal.throwIfAborted();
        if (session.closed) throw new Error("连接已中断，请重新连接。");
        try {
          localStorage.setItem(pin(device), proof.identity);
        } catch {
          /* Browser policy may block persistence for this origin. */
        }
      } catch (error) {
        session.close();
        throw error;
      }
      session.installed = true;
      return session;
    } finally {
      context.free();
      peer?.close();
    }
  }

  get device() {
    return this.options.device;
  }

  get collaboration() {
    if (!this.collaborationChannel) throw new Error("此会话不支持桌面协作。");
    return this.collaborationChannel;
  }

  get files() {
    if (!this.fileChannel) throw new Error("此会话不支持文件操作。");
    return this.fileChannel;
  }

  get verifiedIdentity() {
    return this.identity;
  }

  get accountSession() {
    return this.options.accountSession;
  }

  get purpose() {
    return this.options.purpose;
  }

  keyPressed(code: number) {
    return this.keys.has(code);
  }

  get buttonHeld() {
    return this.buttons.size > 0;
  }

  onInputReset(callback: () => void) {
    this.resetInput = callback;
    return () => {
      if (this.resetInput === callback) this.resetInput = undefined;
    };
  }

  send(kind: ActionKind, fields: Partial<Action> = {}): boolean {
    if (
      this.closed ||
      (this.purpose.kind !== "desktop" &&
        kind !== ActionKind.Heartbeat &&
        kind !== ActionKind.Close)
    )
      return false;
    if (kind === ActionKind.Close) return this.writeControl(kind);
    if (kind === ActionKind.Release) {
      this.keys.clear();
      this.buttons.clear();
      this.resetInput?.();
      // Coalesce repeated blur and gesture cancellations while backed up.
      if (
        this.inputRelease === "sent" &&
        this.control.bufferedAmount > controlHighWater
      )
        return false;
      this.inputRelease = "pending";
    }
    // Keep one release barrier, never a queue of stale user input. The next
    // heartbeat or input must clear it on the same ordered channel first.
    if (this.inputRelease === "pending") {
      if (!this.writeControl(ActionKind.Release)) return false;
      this.inputRelease = "sent";
      if (kind === ActionKind.Release) return true;
    }
    if (
      this.disconnectTimer !== undefined &&
      (kind === ActionKind.Select ||
        (kind >= ActionKind.Move && kind <= ActionKind.Key))
    )
      return false;
    if (
      kind >= ActionKind.Move &&
      kind <= ActionKind.Key &&
      (!this.foreground || !this.latest?.can_input || this.grant !== "control")
    )
      return false;
    // Only a successfully queued down earns a matching up above the watermark.
    // The encoder limits these sets to the supported HID usages and buttons.
    const held =
      kind === ActionKind.Key
        ? this.keys
        : kind === ActionKind.Button
          ? this.buttons
          : undefined;
    const code = fields.code ?? 0;
    if (held && !fields.down) {
      if (!held.has(code)) return false;
      if (!this.writeControl(kind, fields)) {
        this.send(ActionKind.Release);
        return false;
      }
      held.delete(code);
      return true;
    }
    if (this.control.bufferedAmount > controlHighWater) return false;
    if (!this.writeControl(kind, fields)) return false;
    if (held) {
      held.add(code);
      this.inputRelease = undefined;
    }
    return true;
  }

  private writeControl(kind: ActionKind, fields: Partial<Action> = {}) {
    if (this.control.readyState !== "open") return false;
    try {
      this.control.send(
        this.core
          .control_packet(
            JSON.stringify({
              kind,
              generation: this.latest?.generation ?? 0,
              x: 0,
              y: 0,
              code: 0,
              down: false,
              display: "",
              video_visible:
                kind === ActionKind.Heartbeat
                  ? this.foreground && this.purpose.kind === "desktop"
                  : undefined,
              ...fields,
            }),
          )
          .slice(),
      );
    } catch {
      return false;
    }
    return true;
  }

  setForeground(foreground: boolean) {
    if (!foreground && this.foreground) this.send(ActionKind.Release);
    this.foreground = foreground;
    this.send(ActionKind.Heartbeat);
  }

  async network(): Promise<string> {
    const stats = await this.peer.getStats();
    const video = [...stats.values()].find(
      (entry) =>
        entry.type === "inbound-rtp" &&
        entry.kind === "video" &&
        entry.frameWidth > 0 &&
        entry.frameHeight > 0,
    );
    const codec = video && stats.get(video.codecId)?.mimeType?.split("/")[1];
    const decoded = video
      ? [
          `${video.frameWidth} × ${video.frameHeight}`,
          codec,
          video.framesPerSecond
            ? `${Math.round(video.framesPerSecond)} FPS`
            : "",
        ]
          .filter(Boolean)
          .join(" · ")
      : "";
    for (const record of stats.values()) {
      if (record.type !== "transport" || !record.selectedCandidatePairId)
        continue;
      const pair = stats.get(record.selectedCandidatePairId);
      if (!pair) continue;
      const candidates = [
        stats.get(pair.localCandidateId),
        stats.get(pair.remoteCandidateId),
      ];
      const relay = candidates.some(
        (entry) => entry?.candidateType === "relay",
      );
      const local = candidates[0];
      const turn =
        local?.candidateType === "relay" &&
        ["udp", "tcp", "tls"].includes(local.relayProtocol)
          ? `本端到中转服务 ${String(local.relayProtocol).toUpperCase()}`
          : "";
      const rtt =
        typeof pair.currentRoundTripTime === "number"
          ? ` · 延迟 ${Math.round(pair.currentRoundTripTime * 1000)} ms`
          : "";
      if (this.shell) return (relay ? "中转" : "直连") + rtt;
      const source =
        this.latest?.width && this.latest.height
          ? `远端桌面 ${this.latest.width} × ${this.latest.height}`
          : "";
      return [
        (relay ? "中转连接" : "直连") + rtt,
        turn,
        source,
        decoded && "实收 " + decoded,
      ]
        .filter(Boolean)
        .join(" · ");
    }
    return this.shell ? "" : decoded;
  }

  get qualityKey() {
    return `nexdesk:quality:v1:${this.options.device}:${this.identity}`;
  }

  private savedMode(display: string): DisplayMode | undefined {
    const raw = readSaved(this.modeKey(display));
    if (!raw) return;
    try {
      const saved: unknown = JSON.parse(raw);
      if (validMode(saved)) {
        // Do not copy extra fields from local storage into a wire request.
        const { width, height, refresh_millihz } = saved;
        return { width, height, refresh_millihz };
      }
    } catch {
      // An unreadable preference must not prevent enumeration.
    }
  }

  modesRequest(display: string) {
    const preferred =
      this.latest?.selected === display &&
      this.latest.security?.display_mode_hint === true
        ? this.savedMode(display)
        : undefined;
    // Older agents reject unknown request fields.
    return { kind: "modes", display, ...(preferred && { preferred }) };
  }

  rememberedMode(display: string, choices: DisplayMode[]) {
    const saved = this.savedMode(display);
    return saved && choices.find((choice) => sameMode(choice, saved));
  }

  rememberMode(display: string, mode: DisplayMode) {
    if (!display.trim() || !validMode(mode)) return false;
    try {
      localStorage.setItem(this.modeKey(display), JSON.stringify(mode));
      return true;
    } catch {
      return false;
    }
  }

  private modeKey(display: string) {
    return `nexdesk:resolution:v1:${this.options.device}:${this.identity}:${display}`;
  }

  close(reason = "", recover = false) {
    if (this.closed) return;
    this.shell?.close();
    this.send(ActionKind.Release);
    if (!recover) this.send(ActionKind.Close);
    this.closed = true;
    this.resetInput = undefined;
    clearInterval(this.heartbeat);
    clearTimeout(this.openTimer);
    clearTimeout(this.disconnectTimer);
    window.setTimeout(() => {
      this.control.close();
      this.collaborationChannel?.close();
      this.fileChannel?.close();
      for (const track of this.stream.getTracks()) track.stop();
      this.peer.close();
    }, 60);
    if (this.installed) {
      const now = performance.now();
      const retries = (this.options.resume?.retries ?? []).filter(
        (start) => now - start < 30_000,
      );
      const resume =
        recover &&
        retries.length < 2 &&
        (this.purpose.kind === "desktop" ? this.latest : this.fileReady)
          ? {
              retries: [...retries, now],
              token: this.resumeToken,
              identity: this.identity,
              input: this.grant === "control",
              capabilities: this.capabilities,
            }
          : undefined;
      this.options.closed(reason, resume);
    }
  }
}
