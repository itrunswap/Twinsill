// Run directly on Node 24 or 26. No package install.
import { checkReply } from "../../apps/web/src/replies.ts";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import {
  ActionKind,
  Capability,
  checkTarget,
} from "../../apps/web/src/protocol.ts";

const source = (path) => readFileSync(new URL(path, import.meta.url), "utf8");
const fixture = JSON.parse(source("./protocol.json"));
const { capabilities, actions, registration, localStatuses } = fixture;

// Read only individual declarations. Fail if the location or shape changes
// instead of accepting an empty match. Production Rust is never evaluated.
function body(path, declaration) {
  const lines = source("../../" + path).split(/\r?\n/);
  const start = lines.findIndex((line) => line.trim() === declaration);
  assert.notEqual(start, -1, declaration);
  const end = lines.indexOf("}", start + 1);
  assert.ok(end > start, declaration);
  return lines
    .slice(start + 1, end)
    .map((line) => line.trim())
    .filter((line) => line && !line.startsWith("//") && !line.startsWith("#["));
}

function fields(lines, pattern) {
  return Object.fromEntries(
    lines.flatMap((line) => {
      const match = line.match(pattern);
      if (!match) return [];
      const key = match[1]
        .toLowerCase()
        .replace(/_([a-z])/g, (_, c) => c.toUpperCase());
      return [[key, Number(match[2])]];
    }),
  );
}

const session = "crates/nexdesk-session/src/";
const bits = fields(
  body(session + "preferences.rs", "impl Capabilities {"),
  /^pub const (\w+): Self = Self\((\d+)\);$/,
);
assert.deepEqual(bits, {
  ...capabilities,
  all: Object.values(capabilities).reduce((mask, bit) => mask | bit, 0),
});
assert.deepEqual(
  fields(
    body(session + "control.rs", "pub enum ActionKind {"),
    /^(\w+) = (\d+),$/,
  ),
  actions,
);

const files = "crates/nexdesk-ffi/src/file_transfer.rs";
const phases = body(files, "enum Phase {").map((line) =>
  line.replace(",", "").toLowerCase(),
);
assert.deepEqual(
  phases.sort(),
  [...fixture.active, ...fixture.terminal].sort(),
);
const terminal = body(files, "impl Phase {").flatMap((line) =>
  [...line.matchAll(/Self::(\w+)/g)].map((m) => m[1].toLowerCase()),
);
assert.deepEqual(terminal.sort(), fixture.terminal.slice().sort());

const replies = body("crates/nexdesk-directory/src/lib.rs", "pub enum ToHost {")
  .map((line) => line.split(/[ ,(]/)[0])
  .filter((name) => !["Challenge", "Request"].includes(name));
assert.deepEqual(replies.sort(), Object.keys(registration).sort());
const agent = source("../../apps/agent/src/directory_host.rs").split(
  "#[cfg(test)]",
)[0];
for (const name of replies) assert.ok(agent.includes("ToHost::" + name), name);
for (const status of [...Object.values(registration), ...localStatuses]) {
  assert.ok(agent.includes(JSON.stringify(status)), status);
}

// The Web peer names fileDrop "Delivery" and
// handles complete/canceled as file-channel replies, not desktop job phases.
const client = capabilities;
const { Delivery, ...web } = Capability;
const lowerFirst = (name) => name[0].toLowerCase() + name.slice(1);
assert.deepEqual(
  Object.fromEntries(
    Object.entries({ ...web, FileDrop: Delivery }).map(([k, v]) => [
      lowerFirst(k),
      v,
    ]),
  ),
  client,
);
const { unspecified, ...input } = actions;
assert.equal(unspecified, 0);
assert.deepEqual(
  Object.fromEntries(
    Object.entries(ActionKind)
      .filter(([, code]) => typeof code === "number")
      .map(([name, code]) => [lowerFirst(name), code]),
  ),
  input,
);
for (const { request, reply } of fixture.responses) {
  assert.deepEqual(checkReply(request, reply, 0), reply.Ok ?? reply.Err);
}
const webFiles = source("../../apps/web/src/files.tsx");
const outcomes = new Set(
  [...webFiles.matchAll(/value\.kind\s*!==\s*"(\w+)"/g)].map(
    (match) => match[1],
  ),
);
for (const name of ["complete", "canceled"]) {
  assert.ok(terminal.includes(name) && outcomes.has(name), name);
}

const target = (bits, kind, input = false) =>
  checkTarget({
    device: "123456789",
    input,
    capabilities: bits,
    purpose: { kind, manifest: [["sample.txt", 1]] },
  });
target(client.fileDrop, "deliver");
target(client.fileRead | client.fileWrite, "browse");
target(client.text, "desktop", true);
assert.throws(() => target(client.fileDrop | client.fileRead, "deliver"));
assert.throws(() => target(client.text, "desktop"));
target(client.shell, "shell");
assert.throws(() => target(client.shell, "shell", true));
assert.throws(() => target(client.shell | client.fileRead, "shell"));
assert.throws(() => target(client.shell, "desktop"));
assert.throws(() => target(client.shell | client.fileRead, "browse"));
assert.throws(() => target(client.shell | client.fileDrop, "deliver"));
assert.throws(() => target(bits.all + 1, "desktop"));
console.log(
  "Rust declarations, Agent statuses and Web protocol checks passed.",
);
