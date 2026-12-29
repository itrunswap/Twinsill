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

test("only explicit unauthorized on protected paths expires the session", async (t) => {
  const events = new EventTarget();
  globalThis.window = events;
  t.after(() => {
    delete globalThis.window;
  });
  let redirects = 0;
  events.addEventListener(unauthorized, () => redirects++);
  let reply;
  t.mock.method(globalThis, "fetch", async () => reply);
  for (const [path, status, code, message] of [
    ["/auth/login", 401, "unauthorized", /用户名、密码或动态验证码错误/],
    ["/auth/login/totp", 401, "unauthorized", /用户名、密码或动态验证码错误/],
    ["/auth/login", 429, "rate_limited", /过于频繁/],
    ["/users", 403, "forbidden", /来源或权限/],
    ["/auth/login/totp", 401, "challenge_expired", /超时或失败次数过多/],
    ["/auth/login/totp", 401, "invalid_totp", /动态验证码错误或已过期/],
    ["/auth/totp/enable", 401, "setup_expired", /绑定已过期/],
    ["/auth/totp/disable", 401, "invalid_totp", /动态验证码错误或已过期/],
    ["/auth/password", 401, "invalid_password", /当前密码不正确/],
    ["/admins", 409, "admin_exists", /用户名已存在/],
    ["/admins/a", 409, "cannot_delete_self", /不能删除/],
    ["/admins/b", 409, "last_admin", /至少需要保留/],
    ["/auth/totp/setup", 409, "totp_already_enabled", /已开启两步验证/],
    ["/auth/me", 401, "", /登录已过期/],
    ["/audit", 401, "unauthorized", /登录已过期/],
  ]) {
    reply = code ? Response.json({ code }, { status }) : new Response(null, { status });
    await assert.rejects(request(path), (e) => {
      assert.ok(e instanceof ApiError);
      assert.equal(e.status, status);
      assert.equal(e.code, code);
      assert.match(errorMessage(e), message);
      return true;
    });
    assert.equal(redirects, path === "/audit" ? 1 : 0);
  }
  assert.match(errorMessage(new TypeError("network")), /网络/);
});
