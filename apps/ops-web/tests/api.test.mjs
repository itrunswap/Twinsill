import test from "node:test";
import assert from "node:assert/strict";
import { ApiError, errorMessage, request, unauthorized } from "../src/api.ts";

test("same-origin writes rely on HttpOnly cookies and browser-supplied Origin", async (t) => {
  const sent = { registration_mode: "invite" };
  t.mock.method(globalThis, "fetch", async (url, options) => {
    assert.equal(url, "/ops/api/v1/settings");
    assert.equal(options.method, "PATCH");
    assert.equal(options.credentials, "same-origin");
    assert.equal(options.cache, "no-store");
    assert.deepEqual(options.headers, { "Content-Type": "application/json" });
    assert.deepEqual(JSON.parse(options.body), sent);
    return Response.json(sent);
  });
  assert.deepEqual(await request("/settings", "PATCH", sent), sent);
});

test("only 401 on a protected endpoint expires the session", async (t) => {
  const events = new EventTarget();
  globalThis.window = events;
  t.after(() => {
    delete globalThis.window;
  });
  let redirects = 0;
  events.addEventListener(unauthorized, () => redirects++);
  let status = 401;
  t.mock.method(globalThis, "fetch", async () => new Response(null, { status }));
  for (const [path, code, message] of [
    ["/auth/login", 401, /用户名、密码或动态验证码错误/],
    ["/auth/login", 429, /过于频繁/],
    ["/users", 403, /来源或权限/],
    ["/audit", 401, /登录已过期/],
  ]) {
    status = code;
    await assert.rejects(request(path), (e) => {
      assert.ok(e instanceof ApiError);
      assert.equal(e.status, code);
      assert.match(errorMessage(e), message);
      return true;
    });
    assert.equal(redirects, path === "/audit" ? 1 : 0);
  }
  assert.match(errorMessage(new TypeError("network")), /网络/);
});
