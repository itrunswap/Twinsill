import assert from "node:assert/strict";
import test from "node:test";
import { checkReply } from "../src/replies.ts";

test("file replies match the request and pending payload", () => {
  const page = { kind: "page", page: { next: null, entries: [] } };
  const block = { kind: "block", offset: 0 };
  assert.equal(checkReply("list", { Ok: page }, 0), page);
  assert.equal(checkReply("read_block", { Ok: block }, 32), block);
  assert.equal(checkReply("write_open", { Err: "busy" }, 0), "busy");
  for (const packet of [
    null,
    {},
    [],
    { Err: {} },
    { Err: "denied", Ok: page },
    { Ok: block },
    { Ok: { kind: "page", page: { entries: [null], next: null } } },
    { Ok: { kind: "page", page: { ...page.page, omitted: -1 } } },
  ]) {
    assert.throws(() => checkReply("list", packet, 0));
  }
  assert.throws(() => checkReply("write_block", { Ok: block }, 0));
  assert.throws(() => checkReply("list", { Ok: page }, 1));
  assert.throws(() => checkReply("commit", { Ok: { kind: "canceled" } }, 0));
  assert.throws(() => checkReply("future", { Ok: {} }, 0));
});

test("old display replies allow missing display and reject malformed modes", () => {
  const mode = { width: 800, height: 600, refresh_millihz: 60000 };
  const modes = { kind: "modes", choices: [mode] };
  assert.equal(checkReply("modes", { Ok: modes }, 0), modes);
  assert.throws(() =>
    checkReply("modes", { Ok: { ...modes, choices: [{}] } }, 0),
  );
  assert.throws(() => checkReply("apply", { Ok: modes }, 0));
  assert.throws(() => checkReply("clipboard_read", { Ok: { kind: "ok" } }, 0));
});
