import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import { createServer } from "vite";
import init, * as core from "../public/core/nexdesk_core.js";
import { buttonChanges, buttons, hid } from "../src/hid.js";
import { ActionKind as Kind, RemoteSession } from "../src/protocol.ts";
import { TouchInput } from "../src/touch.ts";

globalThis.window = globalThis;
globalThis.MediaStream = class {
  getTracks() {
    return [];
  }
};
await init({
  module_or_path: await readFile(
    new URL("../public/core/nexdesk_core_bg.wasm", import.meta.url),
  ),
});
const vite = await createServer({
  server: { middlewareMode: true, hmr: false, ws: false, watch: null },
  optimizeDeps: { noDiscovery: true },
  appType: "custom",
});
const { sendChord } = await vite.ssrLoadModule("/src/surface.tsx");
await vite.close();

const limit = 32 * 1024;
const shift = 0x700e1;
const ctrl = 0x700e0;

test("shared HID mapping preserves mouse chords and releases every held button", () => {
  assert.equal(hid("ControlLeft"), ctrl);
  assert.equal(hid("KeyA"), 0x70004);
  assert.equal(hid("Unidentified"), undefined);
  for (const [button, mask] of [1, 4, 2, 8, 16].entries()) {
    assert.deepEqual(buttonChanges(0, mask), [
      { code: buttons[button], down: true },
    ]);
  }
  const sequence = [0, 1, 3, 3, 2, 0];
  assert.deepEqual(
    sequence.slice(1).flatMap((mask, i) => buttonChanges(sequence[i], mask)),
    [
      { code: 1, down: true },
      { code: 2, down: true },
      { code: 1, down: false },
      { code: 2, down: false },
    ],
  );
  assert.deepEqual(buttonChanges(3, 0), [
    { code: 1, down: false },
    { code: 2, down: false },
  ]);
});

// Drive the real session listeners and WASM encoder. Only packets accepted
// by the ordered channel can change the simulated receiver's held inputs.
function connect(t, purpose = "desktop", grant = "control") {
  const held = new Set();
  const sent = [];
  let action;
  const channel = () => Object.assign(new EventTarget(), { close() {} });
  const peer = channel();
  const control = Object.assign(channel(), {
    readyState: "open",
    bufferedAmount: 0,
    failures: 0,
    send(packet) {
      if (this.failures) {
        this.failures--;
        throw new Error("channel busy");
      }
      this.bufferedAmount += packet.length;
      sent.push(action);
      if (action.kind === Kind.Release) held.clear();
      if (action.kind === Kind.Key || action.kind === Kind.Button) {
        if (action.down) held.add(action.code);
        else held.delete(action.code);
      }
      this.afterSend?.(action);
    },
  });
  const state = (generation = 1, can_input = true) =>
    control.dispatchEvent(
      new MessageEvent("message", {
        data: new Uint8Array([generation, Number(can_input)]).buffer,
      }),
    );
  const session = new RemoteSession(
    peer,
    control,
    {
      control_packet(raw) {
        action = JSON.parse(raw);
        return core.control_packet(raw);
      },
      decode_control([generation, input]) {
        return JSON.stringify({
          state: { generation, can_input: input === 1 },
        });
      },
    },
    { purpose: { kind: purpose }, desktop() {} },
    0,
    false,
    grant,
    "",
    "",
    channel(),
    channel(),
    new MediaStream(),
  );
  t.after(() => session.close());
  state();
  const key = (code, down) => session.send(Kind.Key, { code, down });
  const connection = (status) => {
    peer.connectionState = status;
    peer.dispatchEvent(new Event("connectionstatechange"));
  };
  return { session, key, connection, control, state, sent, held };
}

test("only matched key and mouse ups drain over the input watermark", (t) => {
  for (const start of [limit - 1, limit, limit + 1]) {
    for (const [kind, code] of [
      [Kind.Key, shift],
      [Kind.Button, 1],
    ]) {
      const { session, control, sent, held } = connect(t);
      const input = (down) => session.send(kind, { code, down });
      control.bufferedAmount = start;
      assert.equal(input(true), start <= limit);
      assert.ok(control.bufferedAmount > limit);
      assert.equal(session.send(Kind.Move), false);
      assert.equal(input(false), start <= limit);
      assert.equal(held.size, 0);
      assert.equal(input(false), false);
      assert.equal(sent.length, start <= limit ? 2 : 0);
    }
  }
});

test("a failed up releases all inputs before any new input or heartbeat", (t) => {
  for (const next of [Kind.Heartbeat, Kind.Key]) {
    const { session, key, control, held, sent } = connect(t);
    assert.ok(key(ctrl, true));
    assert.ok(key(shift, true));
    control.failures = 3;
    assert.equal(key(shift, false), false);
    assert.equal(session.send(Kind.Move), false);
    assert.equal(sent.length, 2);
    assert.ok(next === Kind.Key ? key(0x70004, true) : session.send(next));
    assert.deepEqual(
      sent.map((a) => a.kind),
      [Kind.Key, Kind.Key, Kind.Release, next],
    );
    assert.equal(held.has(ctrl), false);
    assert.equal(held.has(shift), false);
    assert.equal(session.keyPressed(ctrl), false);
    assert.equal(session.keyPressed(shift), false);
  }
});

test("shortcuts abort on the first rejected key and release the prefix", (t) => {
  const { session, control, sent, held } = connect(t);
  control.bufferedAmount = limit - 10;
  sendChord(session, "Ctrl + Shift + Esc");
  assert.deepEqual(
    sent.map((a) => a.kind),
    [Kind.Release, Kind.Key, Kind.Release],
  );
  assert.equal(held.size, 0);
  control.bufferedAmount = 0;
  sent.length = 0;
  sendChord(session, "Ctrl + Shift + Esc");
  assert.deepEqual(
    sent.filter((a) => a.kind === Kind.Key).map((a) => a.code),
    [ctrl, shift, 0x70029, 0x70029, shift, ctrl],
  );
  assert.equal(held.size, 0);
});

test("a transient failure in a shortcut never presses the remaining keys", (t) => {
  const { session, control, sent, held } = connect(t);
  control.afterSend = (a) => {
    if (a.code === ctrl && a.down) control.failures = 1;
  };
  sendChord(session, "Ctrl + Shift + Esc");
  assert.deepEqual(
    sent.map((a) => a.kind),
    [Kind.Release, Kind.Key, Kind.Release],
  );
  assert.equal(held.size, 0);
});

test("background, permission loss, generation changes and reconnect clear input", (t) => {
  const { session, key, control, state, connection, held } = connect(t);
  assert.ok(key(ctrl, true));
  control.bufferedAmount = limit + 1;
  session.setForeground(false);
  assert.equal(held.size, 0);
  control.bufferedAmount = 0;
  assert.equal(key(ctrl, true), false);
  session.setForeground(true);
  assert.ok(key(ctrl, true));
  state(1, false);
  assert.equal(held.size, 0);
  assert.equal(key(shift, true), false);
  state(1);
  assert.ok(key(ctrl, true));
  state(2);
  assert.equal(held.size, 0);
  assert.ok(key(ctrl, true));
  control.failures = 1;
  connection("disconnected");
  assert.equal(key(shift, true), false);
  connection("connected");
  assert.equal(held.size, 0);
  assert.ok(key(shift, true));
  session.close();
  assert.equal(held.size, 0);
  assert.equal(key(ctrl, true), false);
});

test("a touch tap crossing the watermark never leaves the button down", (t) => {
  const { session, control, held, sent } = connect(t);
  const touch = new TouchInput({
    move() {},
    button: (point, code, down) =>
      session.send(Kind.Button, { ...point, code, down }),
    release: () => session.send(Kind.Release),
  });
  control.bufferedAmount = limit;
  const at = { x: 12, y: 45 };
  touch.down(11, at, 1);
  touch.up(11, at, 2, "direct", () => at, true);
  assert.deepEqual(
    sent.map((a) => a.down),
    [true, false],
  );
  assert.equal(held.size, 0);
});

test("a failed mouse up clears other inputs and the local drag gesture", (t) => {
  const { session, control, held, key } = connect(t);
  const touch = new TouchInput({
    button: (point, code, down) =>
      session.send(Kind.Button, { ...point, code, down }),
    release: () => session.send(Kind.Release),
  });
  const unsubscribe = session.onInputReset(() => touch.reset());
  assert.ok(key(shift, true));
  assert.ok(touch.toggleDrag());
  assert.ok(touch.down(1, { x: 11, y: 2 }, 1));
  assert.ok(session.send(Kind.Button, { code: 2, down: true }));
  control.failures = 1;
  assert.equal(session.send(Kind.Button, { code: 2, down: false }), false);
  assert.equal(session.buttonHeld, false);
  assert.equal(session.keyPressed(shift), false);
  assert.equal(touch.ownsPointer(1), false);
  assert.equal(held.size, 0);
  assert.ok(touch.toggleDrag());
  touch.cancel();
  assert.equal(held.size, 0);
  unsubscribe();
});

test("repeated cancellations while congested do not flood the channel", (t) => {
  const { session, control, held, sent, key } = connect(t);
  assert.ok(key(shift, true));
  control.bufferedAmount = limit + 1;
  for (let i = 0; i < 100; i++) {
    session.send(Kind.Release);
    sendChord(session, "Ctrl + Shift + Esc");
  }
  assert.equal(held.size, 0);
  assert.deepEqual(
    sent.map((a) => a.kind),
    [Kind.Key, Kind.Release],
  );
});

test("closed, read-only and file channels cannot resume input", (t) => {
  const { session, key, control, sent } = connect(t);
  assert.ok(key(ctrl, true));
  control.readyState = "closed";
  control.dispatchEvent(new Event("close"));
  assert.equal(session.keyPressed(ctrl), false);
  assert.equal(key(ctrl, true), false);
  assert.equal(sent.length, 1);
  for (const purpose of ["desktop", "browse"]) {
    const view = connect(t, purpose, "view");
    assert.equal(view.key(shift, true), false);
    assert.equal(view.key(shift, false), false);
    assert.equal(
      view.session.send(Kind.Button, { code: 1, down: true }),
      false,
    );
    assert.equal(view.sent.length, 0);
    assert.equal(view.session.send(Kind.Release), purpose === "desktop");
    assert.ok(view.session.send(Kind.Heartbeat));
  }
});
