import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { resolve, join } from "node:path";
import { createInterface } from "node:readline";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";
import {
  createVault,
  unwrapAvk,
  wrapAvk,
  createEphemeralKey,
  sealAvk,
  unsealAvk,
} from "../src/vault-crypto.ts";

const dist = resolve(import.meta.dirname, "../dist");
const binary =
  process.env.WEB_SIGNALING_BIN ||
  resolve(
    import.meta.dirname,
    "../../../target/debug",
    process.platform === "win32"
      ? "twinsill-signaling.exe"
      : "twinsill-signaling",
  );

test(
  "real signaling serves the isolated Web SPA, rotates cookies and passes an encrypted AVK to Web and CLI",
  { timeout: 45000 },
  async (t) => {
    const dir = await mkdtemp(join(tmpdir(), "twinsill-web-"));
    const db = join(dir, "registry.sqlite3");
    const env = Object.fromEntries(
      Object.entries(process.env).filter(
        ([name]) => !name.toUpperCase().startsWith("NEXDESK_"),
      ),
    );
    const child = spawn(binary, [], {
      env: {
        ...env,
        NEXDESK_SIGNAL_DB: db,
        NEXDESK_AUTH_MODE: "saas",
        NEXDESK_WEB_ROOT: dist,
        NEXDESK_SIGNAL_LISTEN: "127.0.0.1:0",
      },
      stdio: ["ignore", "pipe", "inherit"],
      windowsHide: true,
    });
    t.after(async () => {
      if (child.pid && child.exitCode === null && child.signalCode === null) {
        const stopped = once(child, "exit");
        child.kill();
        await stopped;
      }
      await rm(dir, { recursive: true, force: true, maxRetries: 3 });
    });
    const output = createInterface({ input: child.stdout });
    const { value } = await output[Symbol.asyncIterator]().next();
    assert.ok(value, "signaling did not start");
    const ready = JSON.parse(value);
    assert.equal(ready.event, "ready");
    const origin = "http://" + ready.listen;
    t.diagnostic(origin);
    const index = await readFile(join(dist, "index.html"), "utf8");
    for (const path of [
      "/",
      "/login",
      "/register",
      "/guest",
      "/devices",
      "/quick",
      "/wall",
      "/files",
      "/account",
      "/approve?client=mobile",
      "/session/123456789",
      "/terminal/123456789",
    ]) {
      const response = await fetch(origin + path);
      assert.equal(response.status, 200, path);
      assert.match(
        response.headers.get("content-security-policy"),
        /script-src 'self' 'wasm-unsafe-eval'/,
      );
      assert.equal(await response.text(), index);
    }
    for (const path of [
      ...Array.from(index.matchAll(/(?:href|src)="([^"]+)"/g), (m) => m[1]),
      "/core/nexdesk_core.js",
      "/core/nexdesk_core_bg.wasm",
    ]) {
      assert.match(path, /^\/(assets\/|core\/)?[\w.-]+$/);
      const response = await fetch(origin + path);
      assert.equal(response.status, 200, path);
      assert.deepEqual(
        Buffer.from(await response.arrayBuffer()),
        await readFile(join(dist, path)),
      );
      if (path.endsWith(".wasm"))
        assert.match(
          response.headers.get("content-type"),
          /^application\/wasm/,
        );
    }
    assert.equal((await fetch(origin + "/ops")).status, 404);

    async function send(
      path,
      { body, cookie, method = body ? "POST" : "GET", status = 200 } = {},
    ) {
      const response = await fetch(origin + "/api/v1/" + path, {
        method,
        headers: {
          Origin: origin,
          ...(cookie ? { Cookie: cookie } : {}),
          ...(body ? { "Content-Type": "application/json" } : {}),
        },
        body: body && JSON.stringify(body),
      });
      const result = await response.json();
      assert.equal(response.status, status, path + " " + (result.code || ""));
      const cookies = response.headers.getSetCookie();
      if (result.access_token) {
        assert.equal(cookies.length, 2);
        assert.ok(cookies.every((c) => c.includes("HttpOnly")));
      }
      return {
        ...result,
        cookie: cookies.map((c) => c.split(";")[0]).join("; "),
      };
    }
    const sql = new DatabaseSync(db);
    try {
      sql.exec(
        "UPDATE platform_settings SET value='open' WHERE key='registration_mode'",
      );
    } finally {
      sql.close();
    }
    assert.equal((await send("auth/config")).registration_mode, "open");
    const email = "web@example.test",
      password = randomBytes(24).toString("base64url");
    const { avk, vault } = await createVault(password);
    const registered = await send("auth/register", {
      body: { email, password, display_name: "邻窗测试", ...vault },
    });
    await send("auth/logout", { cookie: registered.cookie, body: {} });
    await send("user/me", { cookie: registered.cookie, status: 401 });
    const login = await send("auth/login", { body: { email, password } });
    assert.deepEqual(await unwrapAvk(login.vault, password), avk);
    const { cookie } = await send("auth/refresh", {
      body: {},
      cookie: login.cookie,
    });
    assert.notEqual(cookie, login.cookie);
    assert.equal((await send("user/me", { cookie })).id, registered.user.id);
    await send("user/me", { cookie: login.cookie, status: 401 });
    assert.deepEqual((await send("user/devices", { cookie })).devices, []);
    for (const kind of ["web_qr", "cli_device"]) {
      const request = await createEphemeralKey();
      const { code_id, user_code } = await send("auth/device/start", {
        body: {
          kind,
          client_label: "Web Test",
          ephemeral_pubkey: request.ephemeral_pubkey,
        },
      });
      assert.match(
        user_code,
        /^[ABCDEFGHJKMNPQRSTUVWXYZ23456789]{4}-[ABCDEFGHJKMNPQRSTUVWXYZ23456789]{4}$/,
      );
      const path = "auth/device/" + code_id;
      const byId = "auth/device/lookup?code_id=" + code_id;
      await send(byId, { status: 401 });
      assert.equal((await send(path + "/poll")).status, "pending");
      const challenge = await send(byId, { cookie });
      assert.equal(challenge.kind, kind);
      assert.equal(challenge.ephemeral_pubkey, request.ephemeral_pubkey);
      assert.equal(
        (await send("auth/device/lookup?user_code=" + user_code, { cookie }))
          .code_id,
        code_id,
      );
      const sealed_avk = await sealAvk(avk, challenge.ephemeral_pubkey);
      await send(path + "/approve", {
        cookie,
        body: { user_code, sealed_avk },
      });
      await send(byId, { cookie, status: 404 });
      const result = await send(path + "/poll");
      assert.equal(result.status, "approved");
      assert.deepEqual(
        await unsealAvk(request.privateKey, result.sealed_avk),
        avk,
      );
      assert.equal(
        (await send("user/me", { cookie: result.cookie })).id,
        login.user.id,
      );
      await send(path + "/poll", { status: 409 });
    }
    const sessions = await send("auth/sessions", { cookie });
    assert.equal(sessions.sessions.length, 3);
    const other = sessions.sessions.find(
      (item) => item.id !== sessions.current_session_id,
    );
    await send("auth/sessions/" + other.id, { cookie, method: "DELETE" });
    const next = randomBytes(24).toString("base64url");
    await send("auth/change-password", {
      cookie,
      body: {
        old_password: password,
        new_password: next,
        revoke_other_sessions: true,
        ...(await wrapAvk(avk, next)),
      },
    });
    assert.equal((await send("auth/sessions", { cookie })).sessions.length, 1);
    const updated = await send("auth/login", {
      body: { email, password: next },
    });
    assert.deepEqual(await unwrapAvk(updated.vault, next), avk);
  },
);
