// node --experimental-transform-types --test fingerprint.test.mjs
import assert from "node:assert/strict";
import { test } from "node:test";
import { DesktopComponent } from "./index.ts";

const fingerprint = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789abcdefg";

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
