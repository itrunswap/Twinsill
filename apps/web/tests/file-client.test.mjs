import test from "node:test";
import assert from "node:assert/strict";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer } from "vite";

globalThis.window = globalThis;
globalThis.location = { search: "", href: "https://host.example/" };
const vite = await createServer({
  server: { middlewareMode: true, hmr: false, watch: null },
  optimizeDeps: { noDiscovery: true },
  appType: "custom",
});
const { fileIntent, Files } = await vite.ssrLoadModule("/src/files.tsx");
const { FileFields } = await vite.ssrLoadModule("/src/file-connection.tsx");
const { loadConnectionPermissions, PermissionsDialog } =
  await vite.ssrLoadModule("/src/connection-permissions.tsx");
await vite.close();

test("video preferences survive legacy upgrade without inheriting files or activating control", () => {
  let saved = null;
  Object.defineProperty(globalThis, "localStorage", {
    value: { getItem: () => saved },
    configurable: true,
  });
  assert.equal(loadConnectionPermissions().capabilities & (4 | 8 | 128), 0);
  saved = JSON.stringify({ input: false, capabilities: 255 });
  assert.deepEqual(loadConnectionPermissions(), {
    input: false,
    capabilities: 0,
  });
  for (const input of [false, true]) {
    saved = JSON.stringify({ input, capabilities: 63 });
    const value = loadConnectionPermissions();
    assert.deepEqual(value, { input, capabilities: input ? 51 : 1 });
    const html = renderToStaticMarkup(
      createElement(PermissionsDialog, { value }),
    );
    assert.doesNotMatch(html, /日常远控|完整远控|仅观看|允许上传/);
    assert.match(html, /键鼠控制/);
  }
});

test("browser file delivery binds exact files to independent writer IDs; browse is read-only by default", () => {
  const first = new File(["xyz"], "a.txt");
  const second = new File(["xy"], "a.txt");
  const drop = fileIntent("deliver", [first, second], true);
  assert.equal(drop.input, false);
  assert.equal(drop.capabilities, 128);
  assert.deepEqual(drop.purpose.manifest, [
    ["a.txt", 3],
    ["a.txt", 2],
  ]);
  assert.notEqual(drop.batch.entries[0].id, drop.batch.entries[1].id);
  assert.equal(drop.batch.entries[0].file, first);
  for (const selection of [
    [],
    Array(33).fill(first),
    [new File([], "../bad")],
  ]) {
    assert.throws(() => fileIntent("deliver", selection, false));
  }
  for (const write of [false, true]) {
    const target = fileIntent("browse", [first], write);
    assert.deepEqual(target, {
      input: false,
      capabilities: write ? 12 : 4,
      purpose: { kind: "browse" },
    });
    const html = renderToStaticMarkup(
      createElement(Files, { session: target, pendingCancels: new Set() }),
    );
    assert.equal(html.includes('type="file"'), write);
  }
  const browse = renderToStaticMarkup(
    createElement(FileFields, { kind: "browse", write: false }),
  );
  assert.match(browse, /默认只读/);
  assert.doesNotMatch(browse, /type="file"|checked/);
  const send = renderToStaticMarkup(
    createElement(FileFields, { kind: "deliver" }),
  );
  assert.match(send, /type="file"/);
  assert.doesNotMatch(send, /type="checkbox"/);
});

test("mobile base64 encoding handles full bridge chunks and large unaligned buffers", async () => {
  const { bytesToBase64 } = await import("../src/mobile-save.ts?encoding");
  for (const length of [0, 8191, 8192, 8193, 48 * 1024, 1024 * 1024 + 1]) {
    const data = Uint8Array.from({ length }, (_, i) => i % 256);
    assert.equal(bytesToBase64(data), Buffer.from(data).toString("base64"));
  }
});

test("mobile saving requires a user gesture, chunks with acknowledgement, and discards on cancel", async () => {
  globalThis.location.search = "?client=mobile";
  globalThis.isSecureContext = true;
  globalThis.addEventListener = () => {};
  const { saveOnDevice } = await import("../src/mobile-save.ts");
  let controller = new AbortController();
  let cancel = false;
  const writes = [];
  globalThis.webkit = {
    messageHandlers: {
      twinsillSave: {
        postMessage: async (msg) => {
          writes.push(msg);
          if (cancel && msg.chunk) controller.abort();
          return "ok";
        },
      },
    },
  };
  const blob = new Blob([new Uint8Array(48 * 1024 + 3).fill(123)]);
  const gesture = { isActive: false };
  Object.defineProperty(navigator, "userActivation", {
    value: gesture,
    configurable: true,
  });
  await assert.rejects(
    saveOnDevice("payload", blob, controller.signal),
    /点按/,
  );
  assert.equal(writes.length, 0);
  gesture.isActive = true;
  await saveOnDevice("payload", blob, controller.signal);
  assert.deepEqual(writes[0], { start: "payload", size: blob.size });
  assert.equal(Buffer.from(writes[1].chunk, "base64").length, 48 * 1024);
  assert.equal(Buffer.from(writes[2].chunk, "base64").length, 3);
  assert.deepEqual(writes[3], { finish: true });
  writes.length = 0;
  cancel = true;
  await assert.rejects(saveOnDevice("payload", blob, controller.signal), {
    name: "AbortError",
  });
  assert.deepEqual(writes.at(-1), { cancel: true });
  assert.equal(
    writes.some((w) => w.finish),
    false,
  );
  controller = new AbortController();
  globalThis.webkit.messageHandlers.twinsillSave.postMessage = async (msg) =>
    msg.finish ? "canceled" : "ok";
  await assert.rejects(saveOnDevice("empty", new Blob([]), controller.signal), {
    name: "AbortError",
  });
});

test("Android saves only on the native port and forgets it when leaving the page", async () => {
  globalThis.location.search = "?client=mobile";
  globalThis.isSecureContext = true;
  delete globalThis.webkit;
  Object.defineProperty(navigator, "userActivation", {
    value: { isActive: true },
    configurable: true,
  });
  const listeners = {};
  globalThis.addEventListener = (name, callback) => {
    listeners[name] = callback;
  };
  const { saveOnDevice } = await import("../src/mobile-save.ts?android");
  const signal = new AbortController().signal;
  const file = new Blob(["example"]);
  const writes = [];
  const port = {
    closed: false,
    postMessage(raw) {
      writes.push(JSON.parse(raw));
      queueMicrotask(() => this.onmessage({ data: "ok" }));
    },
    close() {
      this.closed = true;
    },
  };
  const message = { data: "twinsill.save.v1", ports: [port] };
  listeners.message({ ...message, source: globalThis.window });
  await assert.rejects(saveOnDevice("example", file, signal), /不支持/);
  assert.equal(writes.length, 0);
  listeners.message({ ...message, source: null });
  await saveOnDevice("example", file, signal);
  assert.deepEqual(writes, [
    { start: "example", size: 7 },
    { chunk: "ZXhhbXBsZQ==" },
    { finish: true },
  ]);
  listeners.pagehide();
  assert.equal(port.closed, true);
  await assert.rejects(saveOnDevice("example", file, signal), /不支持/);
});

test("Android navigation retires a pending save without blocking the replacement page", async () => {
  globalThis.location.search = "?client=mobile";
  globalThis.isSecureContext = true;
  delete globalThis.webkit;
  Object.defineProperty(navigator, "userActivation", {
    value: { isActive: true },
    configurable: true,
  });
  const listeners = {};
  globalThis.addEventListener = (name, callback) => {
    listeners[name] = callback;
  };
  const { saveOnDevice } = await import("../src/mobile-save.ts?navigation");
  const bind = (port) =>
    listeners.message({
      data: "twinsill.save.v1",
      source: null,
      ports: [port],
    });
  const signal = new AbortController().signal;
  const empty = new Blob([]);
  const waiting = { postMessage() {}, close() {} };
  const live = {
    postMessage() {
      queueMicrotask(() => this.onmessage({ data: "ok" }));
    },
    close() {},
  };
  for (const replace of [true, false]) {
    bind(waiting);
    const first = saveOnDevice("old", empty, signal);
    const stale = waiting.onmessage;
    if (replace) bind(live);
    else listeners.pagehide();
    assert.equal(waiting.onmessage, null);
    await assert.rejects(first, { name: "AbortError" });
    if (!replace) bind(live);
    const second = saveOnDevice("new", empty, signal);
    stale({ data: "canceled" });
    assert.equal(await second, "文件已保存。");
  }
  bind({
    postMessage() {
      throw Error("disconnected");
    },
    close() {},
  });
  await assert.rejects(saveOnDevice("failed", empty, signal), /保存连接已中断/);
  bind(live);
  assert.equal(await saveOnDevice("again", empty, signal), "文件已保存。");
});
