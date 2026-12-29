// Exercise the release bundle through the real M1 listeners, using an isolated database.
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { createHmac, randomBytes } from "node:crypto";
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
  { timeout: 90000 },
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
      "/admins",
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
    await verifyAdmins(api, ops, headers, password);
    assert.equal((await fetch(api + "/auth/me", { headers })).status, 401);
  },
);

// The server accepts adjacent 30-second windows and consumes each step once.
function totp(base32, step) {
  let buffer = 0,
    bits = 0;
  const key = [];
  for (const letter of base32) {
    const digit = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".indexOf(letter);
    assert.ok(digit >= 0);
    buffer = (buffer << 5) | digit;
    bits += 5;
    if (bits >= 8) {
      bits -= 8;
      key.push((buffer >>> bits) & 255);
    }
  }
  const counter = Buffer.alloc(8);
  counter.writeBigUInt64BE(BigInt(step));
  const mac = createHmac("sha1", Buffer.from(key)).update(counter).digest();
  const number = mac.readUInt32BE(mac[19] & 15) & 0x7fffffff;
  return String(number % 1000000).padStart(6, "0");
}

async function verifyAdmins(api, origin, session, password) {
  const anonymous = { Origin: origin, "Content-Type": "application/json" };
  async function send(headers, path, method = "GET", body, status = 200) {
    const response = await fetch(api + path, { method, headers, body: JSON.stringify(body) });
    assert.equal(response.status, status, path);
    assert.equal(response.headers.get("cache-control"), "no-store");
    return response;
  }
  const call = async (...args) => (await send(...args)).json();
  const login = (username, password) =>
    send(anonymous, "/auth/login", "POST", { username, password });
  const cookie = (response) => {
    const value = response.headers.get("set-cookie");
    assert.ok(value?.includes("HttpOnly; SameSite=Strict"));
    return { ...anonymous, Cookie: value.split(";")[0] };
  };

  assert.equal((await fetch(api + "/admins")).status, 401);
  const [me] = (await call(session, "/admins")).admins;
  assert.equal(me.totp_enabled, false);
  assert.deepEqual(Object.keys(me).sort(), [
    "created_at",
    "id",
    "role",
    "totp_enabled",
    "username",
  ]);
  const mePath = "/admins/" + me.id;
  assert.equal((await call(session, mePath, "DELETE", undefined, 409)).code, "cannot_delete_self");
  await send(session, mePath + "/password", "POST", { new_password: secret() }, 400);
  await send(session, mePath + "/totp/disable", "POST", {}, 400);
  await send(session, "/admins", "POST", { username: "bad name", password }, 400);
  const helper = { username: "help.desk@example.test", password: secret() };
  const { admin: second } = await call(session, "/admins", "POST", helper);
  assert.equal(second.role, "superadmin");
  assert.equal(second.totp_enabled, false);
  assert.equal((await call(session, "/admins", "POST", helper, 409)).code, "admin_exists");
  const path = "/admins/" + second.id;
  assert.equal(
    (await call(session, path + "/totp/disable", "POST", {}, 409)).code,
    "totp_not_enabled",
  );
  assert.equal((await call(session, "/admins")).admins.length, 2);

  const old = cookie(await login(me.username, password));
  const changed = secret();
  await call(session, "/auth/password", "POST", {
    current_password: password,
    new_password: changed,
  });
  await send(old, "/auth/me", "GET", undefined, 401);
  assert.equal((await call(session, "/auth/me")).id, me.id);
  const setup = await call(session, "/auth/totp/setup", "POST");
  assert.equal(setup.expires_in, 600);
  assert.ok(/^[A-Z2-7]{32}$/.test(setup.secret));
  assert.ok(
    setup.otpauth_uri ===
      "otpauth://totp/Twinsill%20Ops:operator?secret=" + setup.secret + "&issuer=Twinsill%20Ops",
  );
  const remainder = 30000 - (Date.now() % 30000);
  if (remainder < 4000) await new Promise((resolve) => setTimeout(resolve, remainder + 50));
  const step = Math.floor(Date.now() / 30000);
  const enabled = await call(session, "/auth/totp/enable", "POST", {
    current_password: changed,
    setup_token: setup.setup_token,
    totp: totp(setup.secret, step - 1),
  });
  assert.equal(enabled.admin.totp_enabled, true);
  assert.equal(
    (await call(session, "/auth/totp/setup", "POST", {}, 409)).code,
    "totp_already_enabled",
  );
  await call(session, "/auth/logout", "POST");
  const first = await login(me.username, changed);
  assert.ok(!first.headers.has("set-cookie"));
  const challenge = await first.json();
  assert.equal(challenge.totp_required, true);
  assert.equal(challenge.expires_in, 300);
  assert.equal(challenge.username, me.username);
  assert.ok(!("access_token" in challenge) && !("admin" in challenge));
  const completed = await send(anonymous, "/auth/login/totp", "POST", {
    challenge_token: challenge.challenge_token,
    totp: totp(setup.secret, step),
  });
  const verified = cookie(completed);
  assert.equal((await completed.json()).admin.totp_enabled, true);
  const disabled = await call(verified, "/auth/totp/disable", "POST", {
    current_password: changed,
    totp: totp(setup.secret, step + 1),
  });
  assert.equal(disabled.admin.totp_enabled, false);
  await call(verified, "/auth/logout", "POST");
  const direct = await login(me.username, changed);
  assert.equal((await direct.json()).admin.totp_enabled, false);
  const current = cookie(direct);

  const other = cookie(await login(helper.username, helper.password));
  const binding = await call(other, "/auth/totp/setup", "POST");
  assert.ok(binding.otpauth_uri.includes("help.desk%40example.test?"));
  await call(other, "/auth/totp/enable", "POST", {
    current_password: helper.password,
    setup_token: binding.setup_token,
    totp: totp(binding.secret, Math.floor(Date.now() / 30000)),
  });
  const list = (await call(current, "/admins")).admins;
  assert.equal(list.find((a) => a.id === second.id).totp_enabled, true);
  await call(current, path + "/totp/disable", "POST");
  assert.equal((await call(other, "/auth/me")).totp_enabled, false);
  const replacement = secret();
  await call(current, path + "/password", "POST", { new_password: replacement });
  await send(other, "/auth/me", "GET", undefined, 401);
  await call(current, path, "DELETE");
  await send(current, path, "DELETE", undefined, 404);
  assert.equal((await call(current, "/admins")).admins.length, 1);
  assert.equal((await call(current, mePath, "DELETE", undefined, 409)).code, "cannot_delete_self");
  const audit = await call(current, "/audit");
  for (const action of [
    "admin.create",
    "admin.delete",
    "admin.password",
    "admin.password.reset",
    "admin.totp.enable",
    "admin.totp.disable",
    "admin.totp.reset",
  ]) {
    assert.ok(
      audit.logs.some((row) => row.action === action),
      action,
    );
  }
  const publicData = JSON.stringify([list, audit, enabled, disabled, second]);
  for (const value of [
    "password_hash",
    "totp_secret",
    "$argon2",
    setup.secret,
    setup.setup_token,
    binding.secret,
    challenge.challenge_token,
    password,
    changed,
    helper.password,
    replacement,
  ]) {
    assert.ok(!publicData.includes(value), "credential leaked to public projection");
  }
  await call(current, "/auth/logout", "POST");
  await send(current, "/auth/me", "GET", undefined, 401);
}
