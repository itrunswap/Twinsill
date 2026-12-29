import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import init, * as core from "../public/core/nexdesk_core.js";
import {
  ActionKind,
  Capability,
  RemoteSession,
  buildOffer,
  checkAnswer,
  checkTarget,
  desktopMask,
  shellRequest,
} from "../src/protocol.ts";
import {
  SHELL_CHUNK,
  ShellStream,
  createShellChannel,
  shellSize,
} from "../src/shell.ts";
import { TerminalOutput } from "../src/terminal-output.ts";

globalThis.window = globalThis;
await init({
  module_or_path: await readFile(
    new URL("../public/core/nexdesk_core_bg.wasm", import.meta.url),
  ),
});
const encode = (value) => new TextEncoder().encode(value);
const decode = (data) => new TextDecoder("utf-8", { fatal: true }).decode(data);
const device = "123456789";
const origin = "https://desk.test";
const target = { ...shellRequest, device };
const sdp = "v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n";

test("only a standalone Shell grant can start the PTY", () => {
  assert.equal(Capability.Shell, 64);
  assert.equal(desktopMask & Capability.Shell, 0);
  for (const input of [false, true]) {
    for (let capabilities = 0; capabilities <= 255; capabilities++) {
      const request = { ...target, input, capabilities };
      if (!input && capabilities === 64) checkTarget(request);
      else assert.throws(() => checkTarget(request));
      if (capabilities & 64) {
        for (const kind of ["desktop", "browse", "deliver"]) {
          assert.throws(() =>
            checkTarget({
              ...request,
              purpose: { kind, manifest: [["file", 12]] },
            }),
          );
        }
      }
    }
  }
  const offer = JSON.parse(buildOffer(target, origin, sdp));
  assert.equal(offer.request_input, false);
  assert.equal(offer.capabilities, 64);
  assert.equal(offer.video_enabled, false);
  assert.throws(() =>
    buildOffer(target, origin, sdp + "m=video 9 UDP 123\r\n"),
  );
  assert.equal(offer.delivery, undefined);
  assert.equal(offer.resume, null);
  assert.match(offer.sdp, /a=x-nexdesk-approval-errors:1/);
  assert.throws(() => buildOffer(target, origin, sdp, { token: "stale" }));
  const answer = {
    remote: { device, origin },
    sdp,
    grant: "view",
    capabilities: 64,
    video_enabled: false,
    resume: "a".repeat(43),
  };
  checkAnswer(target, origin, answer);
  assert.throws(
    () => checkAnswer(target, origin, { ...answer, capabilities: 0 }),
    /未授予终端权限/,
  );
  for (const patch of [
    { grant: "control" },
    { video_enabled: true },
    { capabilities: 65 },
    { capabilities: 4 },
    { sdp: sdp + "m=audio 9 UDP 123\r\n" },
    { remote: { device: "000000000", origin } },
  ])
    assert.throws(() => checkAnswer(target, origin, { ...answer, ...patch }));
});

// Real Rust/WASM envelope for every packet. A tiny RTC double controls
// scheduling and SCTP backpressure without a network or native desktop.
class Pipe extends EventTarget {
  readyState = "connecting";
  bufferedAmount = 0;
  sent = [];
  open() {
    this.readyState = "open";
    this.dispatchEvent(new Event("open"));
  }
  send(packet) {
    assert.equal(this.readyState, "open");
    this.sent.push(packet);
    this.bufferedAmount += packet.length;
  }
  drain() {
    this.bufferedAmount = 0;
    this.dispatchEvent(new Event("bufferedamountlow"));
  }
  close() {
    this.readyState = "closed";
    this.dispatchEvent(new Event("close"));
  }
  receive(reply, payload = new Uint8Array(), id = 1) {
    const data = core.collaboration_packet(id, JSON.stringify(reply), payload);
    this.dispatchEvent(
      new MessageEvent("message", { data: data.slice().buffer }),
    );
  }
}

function unpack(raw) {
  const packet = core.decode_collaboration(raw);
  try {
    assert.equal(packet.id(), 1);
    return [JSON.parse(packet.message()), packet.bytes()];
  } finally {
    packet.free();
  }
}

function fixture(t) {
  const channel = new Pipe();
  const events = [];
  const stream = new ShellStream(channel, core, (reason) =>
    events.push(reason),
  );
  t.after(() => stream.close());
  const listener = {
    opened: () => events.push("ready"),
    output: (s) => events.push(s),
  };
  return { channel, stream, events, listener };
}

test("fixed channel parameters and control heartbeats keep an idle Shell independent", (t) => {
  t.mock.timers.enable({ apis: ["setInterval", "setTimeout"] });
  globalThis.MediaStream = class {
    getTracks() {
      return [];
    }
  };
  const peer = Object.assign(new Pipe(), {
    createDataChannel(label, options) {
      assert.equal(label, "nexdesk-shell");
      assert.deepEqual(options, {
        id: 6,
        negotiated: true,
        ordered: true,
        protocol: "nexdesk.shell.v1",
      });
      return new Pipe();
    },
  });
  const shell = createShellChannel(peer);
  assert.equal(shell.binaryType, "arraybuffer");
  const control = new Pipe();
  const actions = [];
  const session = new RemoteSession(
    peer,
    control,
    {
      ...core,
      control_packet(raw) {
        actions.push(JSON.parse(raw));
        return core.control_packet(raw);
      },
    },
    target,
    64,
    false,
    "view",
    "",
    "",
    undefined,
    undefined,
    new MediaStream(),
    shell,
  );
  assert.throws(() => session.files);
  assert.throws(() => session.collaboration);
  control.open();
  shell.open();
  shell.receive("opened");
  assert.equal(session.send(ActionKind.Key, { code: 4, down: true }), false);
  t.mock.timers.tick(1500);
  assert.ok(actions.length >= 3);
  assert.ok(
    actions.every(
      (a) => a.kind === ActionKind.Heartbeat && a.video_visible === false,
    ),
  );
  session.close();
  assert.equal(actions.at(-1).kind, ActionKind.Close);
  assert.deepEqual(
    shell.sent.map(unpack).map(([r]) => r.kind),
    ["open", "close"],
  );
  const n = actions.length;
  t.mock.timers.tick(15000);
  assert.equal(actions.length, n);
});

test("open and resize clamp dimensions, coalesce changes, and close exactly once", (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { channel, stream, events, listener } = fixture(t);
  stream.listen(listener);
  assert.equal(stream.input("a"), false);
  stream.resize(0, 500);
  channel.open();
  const empty = new Uint8Array();
  assert.deepEqual(unpack(channel.sent[0]), [
    { kind: "open", size: { cols: 2, rows: 256 } },
    empty,
  ]);
  assert.equal(stream.input("a"), false);
  stream.resize(96, 31);
  assert.equal(channel.sent.length, 1);
  channel.receive("opened");
  assert.deepEqual(events, ["ready"]);
  assert.deepEqual(unpack(channel.sent[1]), [
    { kind: "resize", size: { cols: 96, rows: 31 } },
    empty,
  ]);
  stream.resize(132, 31);
  stream.resize(2000, -5);
  t.mock.timers.tick(99);
  assert.equal(channel.sent.length, 2);
  t.mock.timers.tick(1);
  assert.deepEqual(unpack(channel.sent[2]), [
    { kind: "resize", size: { cols: 512, rows: 2 } },
    empty,
  ]);
  assert.deepEqual(shellSize(99.5, NaN), { cols: 99, rows: 2 });
  stream.resize(88, 30);
  stream.close();
  stream.close();
  t.mock.timers.tick(20000);
  assert.equal(channel.sent.length, 4);
  assert.deepEqual(unpack(channel.sent[3]), [{ kind: "close" }, empty]);
  assert.equal(stream.input("a"), false);
});

test("bounded UTF-8 paste resumes in order and never splits a Chinese code point", (t) => {
  const { channel, stream } = fixture(t);
  channel.open();
  channel.receive("opened");
  const text = "x".repeat(4095) + "邻窗终端".repeat(9000);
  assert.equal(stream.input(""), false);
  assert.equal(stream.input("a".repeat(1024 * 1024 + 1)), false);
  assert.ok(stream.input(text));
  assert.ok(channel.bufferedAmount < 70 * 1024);
  const before = channel.sent.length;
  assert.ok(stream.input("\x03\t\x04\x1b[A"));
  assert.equal(channel.sent.length, before);
  channel.drain();
  assert.ok(channel.sent.length > before);
  const chunks = channel.sent
    .slice(1)
    .map(unpack)
    .map(([message, payload]) => {
      assert.deepEqual(message, { kind: "input" });
      assert.ok(payload.length > 0 && payload.length <= SHELL_CHUNK);
      return decode(payload);
    });
  assert.equal(SHELL_CHUNK, 4096);
  assert.equal(chunks.join(""), text + "\x03\t\x04\x1b[A");
});

test("opened, early output, split UTF-8, process end and PTY refusal", (t) => {
  const { channel, stream, events, listener } = fixture(t);
  channel.open();
  channel.receive("opened");
  const data = encode("邻窗");
  channel.receive("output", data.slice(0, 4));
  stream.listen(listener);
  channel.receive("output", data.slice(4));
  channel.receive("ended");
  assert.deepEqual(events, ["ready", "邻", "窗", "远端终端进程已退出"]);
  assert.equal(channel.readyState, "closed");
  const denied = fixture(t);
  denied.channel.open();
  denied.channel.receive("unavailable");
  assert.deepEqual(denied.events, [
    "被控端无法启动用户终端 PTY，或未授予终端权限",
  ]);
});

test("handshake deadline starts when SCTP opens, invalid replies fail closed", (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const { channel, events } = fixture(t);
  t.mock.timers.tick(500);
  channel.open();
  t.mock.timers.tick(11999);
  assert.deepEqual(events, []);
  t.mock.timers.tick(1);
  assert.match(events[0], /启动超时/);
  for (const [opened, ...args] of [
    [false, "output", encode("untrusted")],
    [false, "opened", encode("x")],
    [false, { kind: "opened" }],
    [false, "opened", undefined, 2],
    [true, "opened"],
    [true, "output", new Uint8Array(4097)],
    [true, "output"],
    [true, "ended", encode("x")],
    [true, "unexpected"],
  ]) {
    const trial = fixture(t);
    trial.channel.open();
    if (opened) trial.channel.receive("opened");
    trial.channel.receive(...args);
    assert.match(trial.events[0], /终端数据无效/);
    assert.equal(trial.channel.readyState, "closed");
  }
});

test("streaming output strips clipboard, title, query and device replies, retaining VT rendering", () => {
  const safe =
    "中文\r\n\x1b[38;5;196mred\x1b[0m\x1b[2;12H\x1b[?1049h\x1b[?25l\x1b(B";
  const unsafe = [
    "\x1b]52;c;YWJj\x07",
    "\x1b]52;c;?\x1b\\",
    "\x1b]0;title\x07",
    "\x1b[6n",
    "\x1b[?6n",
    "\x1b[5n",
    "\x1b[0c",
    "\x1b[>c",
    "\x1bZ",
    "\x1b[?1004h",
    "\x1b[?1000h",
    "\x1b[18t",
    "\x1b[?1$p",
    "\x1bP$qm\x1b\\",
    "\x9d52;c;?\x9c",
    "\x9b6n",
    "\x1b[999999999A",
    "\x1b[" + "9".repeat(260) + "m",
  ].join("");
  for (const input of [safe + unsafe, unsafe + safe]) {
    const filter = new TerminalOutput();
    const result = Array.from(encode(input), (b) =>
      filter.write(Uint8Array.of(b)),
    ).join("");
    assert.equal(result, safe);
  }
});

test("public WASM matches Rust terminal Request and Reply protobuf envelopes byte for byte", () => {
  // Native vectors generated by nexdesk_session::envelope::encode(1, &message, data)
  // using terminal::{Request,Reply}, checked with decode::<Request/Reply>.
  const packets = [
    "080110011a2c7b226b696e64223a226f70656e222c2273697a65223a7b22636f6c73223a38302c22726f7773223a32347d7d",
    "080110011a107b226b696e64223a22696e707574227d2206e4b8ade69687",
    "080110011a2f7b226b696e64223a22726573697a65222c2273697a65223a7b22636f6c73223a3132302c22726f7773223a34307d7d",
    "080110011a107b226b696e64223a22636c6f7365227d",
    "080110011a08226f70656e656422",
    "080110011a08226f757470757422220468690d0a",
    "080110011a0722656e64656422",
    "080110011a0d22756e617661696c61626c6522",
  ];
  for (const [index, [json, body = ""]] of [
    ['{"kind":"open","size":{"cols":80,"rows":24}}'],
    ['{"kind":"input"}', "中文"],
    ['{"kind":"resize","size":{"cols":120,"rows":40}}'],
    ['{"kind":"close"}'],
    ['"opened"'],
    ['"output"', "hi\r\n"],
    ['"ended"'],
    ['"unavailable"'],
  ].entries()) {
    const data = encode(body);
    const native = new Uint8Array(Buffer.from(packets[index], "hex"));
    assert.deepEqual(core.collaboration_packet(1, json, data), native);
    assert.deepEqual(unpack(native), [JSON.parse(json), data]);
  }
});
