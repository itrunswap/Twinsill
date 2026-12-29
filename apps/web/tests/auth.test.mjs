import test from "node:test";
import assert from "node:assert/strict";
import {
  Api,
  ApiError,
  applyPush,
  retryDelay,
  socketUrl,
  watchUser,
} from "../src/api.ts";
import { lookup, scanTarget, qrLink, userCode } from "../src/device-flow.ts";
import { startPairing } from "../src/protocol.ts";

const unauthorized = () =>
  Response.json({ code: "unauthorized" }, { status: 401 });

test("a signed-in controller attaches cookies only to the same-origin route request", async (t) => {
  globalThis.window = globalThis;
  t.after(() => {
    delete globalThis.window;
  });
  const calls = [];
  t.mock.method(globalThis, "fetch", async (url, options) => {
    calls.push([url, options.credentials, options.redirect]);
    return Response.json(
      calls.length === 1
        ? { id: "a".repeat(43), pairing: 2 }
        : { proof_version: 2 },
    );
  });
  const core = {
    BrowserPairing: { for_route: () => ({ request: () => "{}" }) },
  };
  const code = new Uint8Array([1, 2, 3]);
  await startPairing(
    core,
    "123456789",
    code,
    new AbortController().signal,
    true,
  );
  assert.deepEqual(calls, [
    ["/api/v1/devices/123456789/session", "same-origin", "error"],
    ["/api/v1/sessions/" + "a".repeat(43) + "/start", "omit", "error"],
  ]);
  assert.ok(code.every((b) => !b));
});

test("a refresh under a different account must not replay a write", async (t) => {
  const api = new Api();
  let writes = 0;
  api.onAccountChange = (user) => {
    if (user.id !== "A") throw new Error("account switched");
  };
  t.mock.method(globalThis, "fetch", async (path) => {
    if (path === "/api/v1/auth/refresh")
      return Response.json({ user: { id: "B" } });
    writes++;
    return unauthorized();
  });
  await assert.rejects(
    api.request("/user/devices/123456789", "PATCH", { alias: "test" }),
    /account switched/,
  );
  assert.equal(writes, 1);
});

test("simultaneous protected 401s share one cookie refresh and retry once", async (t) => {
  const api = new Api();
  let attempts = 0,
    refreshes = 0;
  t.mock.method(globalThis, "fetch", async (path, init) => {
    assert.equal(init.credentials, "same-origin");
    if (path === "/api/v1/auth/refresh") {
      refreshes++;
      assert.equal(init.method, "POST");
      await new Promise((resolve) => setTimeout(resolve, 5));
      return Response.json({ user: { id: "A" } });
    }
    assert.equal(path, "/api/v1/user/me");
    return ++attempts <= 2 ? unauthorized() : Response.json({ id: "A" });
  });
  const result = await Promise.all([
    api.request("/user/me"),
    api.request("/user/me"),
  ]);
  assert.equal(result[1].id, "A");
  assert.equal(attempts, 4);
  assert.equal(refreshes, 1);
});
test("refresh rejection signs out, wrong login and wrong old password never rotate cookies", async (t) => {
  const api = new Api();
  const paths = [];
  let expired = 0;
  api.onExpired = () => expired++;
  t.mock.method(globalThis, "fetch", async (path) => {
    paths.push(path);
    return unauthorized();
  });
  await assert.rejects(api.publicRequest("/auth/login", {}), ApiError);
  await assert.rejects(
    api.request("/auth/change-password", "POST", {}),
    ApiError,
  );
  assert.equal(expired, 0);
  await assert.rejects(api.request("/user/me"), ApiError);
  assert.equal(expired, 1);
  assert.deepEqual(paths, [
    "/api/v1/auth/login",
    "/api/v1/auth/change-password",
    "/api/v1/user/me",
    "/api/v1/auth/refresh",
  ]);
});
test("unlock uses a temporary login without replacing the original HttpOnly cookie", async (t) => {
  const api = new Api();
  const calls = t.mock.method(globalThis, "fetch", async (path, init) => {
    assert.equal(init.credentials, "omit");
    if (path.endsWith("/login"))
      return Response.json({
        user: { id: "1" },
        access_token: "test",
        vault: { vault_kdf_ver: 1 },
      });
    assert.ok(path.endsWith("/logout"));
    assert.equal(init.headers.Authorization, "Bearer test");
    return Response.json({ ok: true });
  });
  assert.equal(
    (await api.recoverVault({ id: "1", email: "test@example.com" }, "pw"))
      .vault_kdf_ver,
    1,
  );
  await assert.rejects(api.recoverVault({ id: "2" }, "pw"));
  assert.equal(calls.mock.callCount(), 4);
});
test("presence, binding and account events preserve unrelated data and surface bans", () => {
  const data = {
    user: { id: "u", email: "test@example.com" },
    devices: [{ device_id: "a" }, { device_id: "b" }],
  };
  const online = applyPush(data, {
    type: "device_presence",
    device_id: "a",
    online: true,
    last_seen_at: 42,
  });
  assert.equal(online.devices[0].last_seen_at, 42);
  assert.equal(online.devices[0].online, true);
  assert.equal(online.devices[1], data.devices[1]);
  const ban = applyPush(online, {
    type: "account_updated",
    plan_tier: "pro",
    ai_enabled: true,
    status: "banned",
    max_devices: 12,
    relay_bw_mbps: 5,
  });
  assert.equal(ban.user.status, "banned");
  assert.equal(ban.user.ai_enabled, true);
  assert.equal(ban.user.max_devices, 12);
  assert.equal(ban.user.id, "u");
  assert.equal(
    applyPush(data, { type: "device_binding_changed", device_id: "a" }),
    data,
  );
});
test("WS retries use backoff, check cookies, reset on open, stop on teardown", async (t) => {
  assert.equal(
    socketUrl("https://example.test"),
    "wss://example.test/api/v1/ws/user",
  );
  assert.equal(
    socketUrl("http://127.0.0.1:1234"),
    "ws://127.0.0.1:1234/api/v1/ws/user",
  );
  assert.deepEqual(
    [0, 1, 2, 5, 10].map(retryDelay),
    [1000, 2000, 4000, 30000, 30000],
  );
  const sockets = [],
    timers = [],
    events = [];
  const original = globalThis.WebSocket;
  t.after(() => {
    delete globalThis.window;
    delete globalThis.location;
    globalThis.WebSocket = original;
  });
  globalThis.location = { origin: "https://example.test" };
  globalThis.window = {
    setTimeout: (fn, ms) => {
      timers.push({ fn, ms });
    },
  };
  globalThis.WebSocket = class {
    constructor() {
      sockets.push(this);
    }
    close() {
      this.onclose();
    }
  };
  const stop = watchUser(
    (e) => events.push(e.type),
    (live) => events.push(live),
    async () => events.push("check"),
  );
  sockets[0].close();
  assert.equal(timers[0].ms, 1000);
  await timers[0].fn();
  sockets[1].close();
  assert.equal(timers[1].ms, 2000);
  await timers[1].fn();
  sockets[2].onopen();
  sockets[2].onmessage({
    data: JSON.stringify({ type: "device_binding_changed" }),
  });
  sockets[2].close();
  assert.equal(timers[2].ms, 1000);
  stop();
  assert.equal(timers.length, 3);
  assert.deepEqual(events, [
    false,
    "check",
    false,
    "check",
    true,
    "device_binding_changed",
    false,
  ]);
});
test("scans resolve only local approval previews and reject mismatches", async () => {
  assert.equal(userCode("abcd 3456"), "ABCD-3456");
  assert.throws(() => userCode("0OIL-1111"));
  const code = { user_code: "ABCD-3456", code_id: "test_id" };
  assert.equal(
    scanTarget(qrLink(code)),
    "/approve?code_id=test_id&user_code=ABCD-3456",
  );
  assert.throws(() => scanTarget("https://example.test"));
  const api = {
    request: async (path) => {
      assert.equal(path, "/auth/device/lookup?code_id=test_id");
      return { ...code, ephemeral_pubkey: "key" };
    },
  };
  await lookup(api, code.code_id, code.user_code);
  await assert.rejects(lookup(api, code.code_id, "EEEE-3456"));
});
