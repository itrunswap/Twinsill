// node --experimental-transform-types --test fingerprint.test.mjs
import assert from "node:assert/strict";
import { test } from "node:test";
import { bridgeArgs, DesktopComponent } from "./index.ts";

const fingerprint = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefg";

test("connection passwords preserve case, punctuation and leading zeroes without echo", () => {
  for (const password of ["000AbC", "aB!23+?", "0".repeat(24)]) {
    const { view } = fixture(80);
    view.mode = "password";
    view.fingerprint = "";
    let submitted;
    view.start = () => {
      submitted = view.code;
    };
    for (const key of password) view.handleInput(key);
    assert(!view.render(80).join("").includes(password));
    view.handleInput("\r");
    assert.equal(submitted, password);
  }
});

test("invalid or overlong passwords cannot fall through to a truncated credential", () => {
  const { view } = fixture(80);
  view.mode = "password";
  let submitted;
  view.start = () => {
    submitted = view.code;
  };
  for (const invalid of [
    "12345",
    "0".repeat(25),
    "0".repeat(31),
    "A abc123",
    "AbC123 ",
    "AbC123中",
  ]) {
    view.code = "";
    for (const key of invalid) view.handleInput(key);
    view.handleInput("\r");
    assert.equal(submitted, undefined);
  }
  view.code = "";
  view.handleInput("\x1b[200~AbC123!\x1b[201~");
  view.handleInput("\r");
  assert.equal(submitted, "AbC123!");
});

function fixture(columns) {
  const terminal = { columns, rows: 24 };
  const view = new DesktopComponent(
    { terminal, requestRender() {} },
    "",
    "123456789",
    false,
    () => {},
  );
  const commands = [];
  view.mode = "waiting";
  view.send = (command) => commands.push(command);
  view.receive({ event: "identity", fingerprint });
  return { terminal, view, commands };
}

for (const width of [40, 43, 80]) {
  test(`complete fingerprint at ${width} columns`, () => {
    const { view, commands } = fixture(width);
    view.handleInput("\r");
    assert.deepEqual(commands, []);
    const lines = view.render(width).slice(2);
    assert.equal(lines.join(""), fingerprint);
    assert.ok(lines.every((line) => line.length <= width));
    view.handleInput("\r");
    view.handleInput("\r");
    assert.deepEqual(commands, [{ kind: "trust", accept: true }]);
  });
}

test("resize and replacement identity require another full render", () => {
  const { terminal, view, commands } = fixture(80);
  view.render(80);
  terminal.columns = 40;
  view.handleInput("\r");
  terminal.rows = 3;
  view.render(40);
  view.handleInput("\r");
  terminal.rows = 24;
  view.render(8);
  view.handleInput("\r");
  view.render(40);
  view.receive({ event: "identity", fingerprint: "A".repeat(43) });
  view.handleInput("\r");
  assert.deepEqual(commands, []);
  assert.equal(view.render(40).slice(2).join(""), "A".repeat(43));
  view.handleInput("\r");
  assert.equal(commands.length, 1);
});

test("bridge preserves scope and only overrides the selected engine", () => {
  for (const engine of ["auto", "native", "webrtc"]) {
    for (const control of [true, false]) {
      assert.deepEqual(bridgeArgs("host", "123456789", control, engine), [
        "bridge",
        "host",
        "123456789",
        ...(control ? ["--control"] : []),
        ...(engine === "auto" ? [] : ["--engine", engine]),
      ]);
    }
  }
});
