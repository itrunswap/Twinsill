// Exercise the release bundle through the real M1 listeners, using an isolated database.
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";
import test from "node:test";
import { createVault, unwrapAvk } from "../../web/src/vault-crypto.ts";

const dist = resolve(import.meta.dirname, "../dist");
const executable = process.platform === "win32" ? "twinsill-signaling.exe" : "twinsill-signaling";
const binary =
  process.env.OPS_SIGNALING_BIN ||
  resolve(import.meta.dirname, "../../../target/debug", executable);
const secret = () => randomBytes(32).toString("base64url");

test(
  "built SPA, listener isolation and cookie-authenticated governance",
  { timeout: 30000 },
  async (t) => {
    const dir = await mkdtemp(join(tmpdir(), "twinsill-ops-"));
    let child;
    t.after(async () => {
      if (child?.pid && child.exitCode === null && child.signalCode === null) {
        const stopped = once(child, "exit");
        child.kill();
        await stopped;
      }
      await rm(dir, { recursive: true, force: true, maxRetries: 3 });
    });
    const web = join(dir, "public");
    await mkdir(web);
    await writeFile(join(web, "index.html"), "public");
    const env = Object.fromEntries(
      Object.entries(process.env).filter(([k]) => !k.startsWith("NEXDESK_")),
    );
    const db = join(dir, "registry.sqlite3");
    const password = secret();
    execFileSync(binary, ["init-ops-admin", db, "operator"], {
      env: { ...env, NEXDESK_OPS_ADMIN_PASSWORD: password },
      windowsHide: true,
    });
    child = spawn(binary, [], {
      env: {
        ...env,
        NEXDESK_SIGNAL_DB: db,
        NEXDESK_AUTH_MODE: "saas",
        NEXDESK_SIGNAL_LISTEN: "127.0.0.1:" + (process.env.OPS_TEST_MAIN_PORT || "54000"),
        NEXDESK_OPS_LISTEN: "127.0.0.1:0",
        NEXDESK_WEB_ROOT: web,
        NEXDESK_OPS_WEB_ROOT: dist,
        NEXDESK_OPS_TOKEN_SECRET: secret(),
      },
      stdio: ["ignore", "pipe", "inherit"],
      windowsHide: true,
    });
    const lines = createInterface({ input: child.stdout })[Symbol.asyncIterator]();
    async function listener(event) {
      const { value } = await lines.next();
      assert.ok(value, "signaling exited before " + event);
      const ready = JSON.parse(value);
      assert.equal(ready.event, event);
      return "http://" + ready.listen;
    }
    const main = await listener("ready");
    const ops = await listener("ops_ready");
    t.diagnostic("User listener " + main + " | management listener " + ops);
    const index = await readFile(join(dist, "index.html"), "utf8");
    for (const path of [
      "/",
      "/login",
      "/users",
      "/devices",
      "/overview",
      "/settings",
      "/audit",
      "/relays",
    ]) {
      const response = await fetch(ops + path);
      assert.equal(response.status, 200);
      assert.match(response.headers.get("content-type"), /^text\/html/);
      assert.match(response.headers.get("content-security-policy"), /script-src 'self'/);
      assert.equal(await response.text(), index);
    }
    const assets = Array.from(index.matchAll(/(?:src|href)="([^"]+)"/g), (m) => m[1]);
    for (const extension of ["js", "css", "svg"])
      assert.ok(assets.some((path) => path.endsWith("." + extension)));
    for (const path of assets) {
      assert.match(path, /^\/(assets\/)?[\w.-]+$/);
      const response = await fetch(ops + path);
      assert.equal(response.status, 200);
      assert.match(
        response.headers.get("content-type"),
        /^(text\/(javascript|css)|image\/svg\+xml)/,
      );
      assert.deepEqual(Buffer.from(await response.arrayBuffer()), await readFile(join(dist, path)));
      assert.equal((await fetch(main + path)).status, 404);
    }
    assert.equal((await fetch(main + "/ops")).status, 404);
    assert.equal((await fetch(main + "/ops/api/v1/users")).status, 404);
    assert.equal((await fetch(ops + "/api/v1/auth/config")).status, 404);
    const api = ops + "/ops/api/v1";
    assert.equal((await fetch(api + "/auth/me")).status, 401);
    const login = {
      method: "POST",
      body: JSON.stringify({ username: "operator", password }),
      headers: { "Content-Type": "application/json" },
    };
    assert.equal((await fetch(api + "/auth/login", login)).status, 403);
    login.headers.Origin = ops;
    const response = await fetch(api + "/auth/login", login);
    assert.equal(response.status, 200);
    const session = response.headers.get("set-cookie");
    assert.match(session, /Path=\/ops\/api\/v1;.*HttpOnly; SameSite=Strict/);
    const headers = {
      Origin: ops,
      Cookie: session.split(";")[0],
      "Content-Type": "application/json",
    };
    async function call(path, method = "GET", body) {
      const res = await fetch(api + path, { method, headers, body: JSON.stringify(body) });
      assert.equal(res.status, 200, path);
      return res.json();
    }
    assert.equal((await call("/auth/me")).username, "operator");
    assert.equal(
      (await call("/settings", "PATCH", { registration_mode: "invite" })).registration_mode,
      "invite",
    );
    const invite = await call("/invites", "POST", {
      default_tier: "pro",
      max_uses: 1,
      expires_in_days: 2,
    });
    assert.equal((await call("/invites")).invites[0].code, invite.code);
    const originalPassword = secret();
    const original = await createVault(originalPassword);
    const registration = await fetch(main + "/api/v1/auth/register", {
      method: "POST",
      headers: { "Content-Type": "application/json", Origin: main },
      body: JSON.stringify({
        email: "test@example.test",
        display_name: "Test",
        password: originalPassword,
        invite_code: invite.code,
        ...original.vault,
      }),
    });
    assert.equal(registration.status, 200);
    const { user } = await registration.json();
    const users = await call("/users?q=test&tier=pro&status=active&page=1&page_size=1");
    assert.equal(users.total, 1);
    assert.equal(users.users[0].id, user.id);
    const path = "/users/" + user.id;
    const issued = await call(path + "/reset-code", "POST");
    assert.match(issued.reset_code, /^[A-Za-z0-9_-]{32}$/);
    const history = await call("/audit");
    assert.equal(history.logs[0].action, "user.reset_code");
    assert.ok(!JSON.stringify(history).includes(issued.reset_code));
    const nextPassword = secret();
    const replacement = await createVault(nextPassword);
    const auth = (name, fields) =>
      fetch(main + "/api/v1/auth/" + name, {
        method: "POST",
        headers: { "Content-Type": "application/json", Origin: main },
        body: JSON.stringify({ email: user.email, ...fields }),
      });
    const reset = {
      reset_code: issued.reset_code,
      new_password: nextPassword,
      ...replacement.vault,
    };
    const changed = await auth("reset-password", reset);
    assert.equal(changed.status, 200);
    assert.equal((await changed.json()).user.id, user.id);
    assert.equal((await auth("reset-password", reset)).status, 401);
    const again = await auth("login", { password: nextPassword });
    assert.equal(again.status, 200);
    const key = await unwrapAvk((await again.json()).vault, nextPassword);
    assert.deepEqual(key, replacement.avk);
    assert.notDeepEqual(key, original.avk);
    assert.equal(
      (
        await call(path, "PATCH", {
          plan_tier: "free",
          max_devices: 7,
          relay_bw_mbps: 18,
          ai_enabled: true,
        })
      ).max_devices,
      7,
    );
    assert.equal((await call(path + "/ban", "POST")).status, "banned");
    assert.equal((await call(path + "/unban", "POST")).status, "active");
    await call("/invites/" + invite.code, "DELETE");
    assert.equal((await call("/devices?page=1&page_size=20")).total, 0);
    assert.equal((await call("/overview")).total_users, 1);
    for (const draining of [true, false]) {
      await call("/relays/drain", "POST", { draining });
      assert.equal((await call("/relays")).draining, draining);
    }
    const audit = await call("/audit?page=1&page_size=1");
    assert.ok(audit.total > 1);
    assert.equal(audit.logs[0].action, "relay.drain");
    await call("/auth/logout", "POST");
    assert.equal((await fetch(api + "/auth/me", { headers })).status, 401);
  },
);
