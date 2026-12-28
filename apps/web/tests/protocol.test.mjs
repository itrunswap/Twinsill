import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import test from "node:test";
import { checkReply } from "../src/replies.ts";
import init, * as core from "../public/core/nexdesk_core.js";
import {
  RemoteSession,
  buildOffer,
  checkAnswer,
  checkTarget,
  startPairing,
  validPassword,
} from "../src/protocol.ts";

globalThis.window = globalThis;
await init({
  module_or_path: await readFile(
    new URL("../public/core/nexdesk_core_bg.wasm", import.meta.url),
  ),
});

const device = "123456789";
const bytes = (value) => new TextEncoder().encode(value);
const route = (id, pairing = 2) => ({ id: id.repeat(43), pairing });
const challenge = { proof_version: 2 };

test("single password field and WASM agree without truncation or case folding", () => {
  for (const password of ["000000", "Pa55!$", "0Aa!z7&", "~".repeat(24)]) {
    assert.equal(validPassword(password), true);
    const typed = bytes(password);
    const context = core.BrowserPairing.for_route(typed, true);
    assert.ok(typed.every((v) => v === 0));
    try {
      const request = JSON.parse(context.request());
      assert.equal(typeof request.auto_v1, "string");
      assert.equal(request.credential, undefined);
      assert.equal(context.request().includes(password), false);
    } finally {
      context.free();
    }
  }
  for (const password of [
    "abc12",
    "A".repeat(25),
    "a bCde",
    "ab中123",
    "012345\n",
    "12345\u007f",
  ]) {
    assert.equal(validPassword(password), false);
    const typed = bytes(password);
    assert.throws(() => core.BrowserPairing.for_route(typed, true));
    assert.ok(typed.every((v) => v === 0));
  }
});

async function pair(
  t,
  replies,
  password = "01bA0z",
  signal = new AbortController().signal,
) {
  const requests = [];
  const code = bytes(password);
  const fetch = t.mock.method(globalThis, "fetch", async (url, options) => {
    requests.push([url, JSON.parse(options.body)]);
    assert.equal(options.redirect, "error");
    assert.equal(options.credentials, "omit");
    assert.equal((options.body + url).includes(password), false);
    const reply = replies.shift();
    assert.notEqual(reply, undefined, "unexpected extra request");
    if (reply instanceof Response) return reply;
    return typeof reply === "number"
      ? new Response("untrusted error", { status: reply })
      : Response.json(reply);
  });
  try {
    const result = await startPairing(core, device, code, signal);
    result.context.free();
    return requests;
  } finally {
    fetch.mock.restore();
    assert.equal(replies.length, 0);
    assert.equal(
      code.every((v) => v === 0),
      true,
    );
  }
}

test("pairing uses the route version before starting and never guesses on a failed login", async (t) => {
  const modern = await pair(t, [route("a"), challenge]);
  assert.ok(modern[1][1].auto_v1);
  const classic = await pair(t, [{ id: "a".repeat(43) }, {}], "01bA!zZ");
  assert.equal(classic[1][1].credential, "security");
  assert.equal(classic[1][1].auto_v1, undefined);
  const legacy = await pair(t, [route("a"), 400, route("b"), challenge]);
  assert.equal(legacy[1][0], "/api/v1/sessions/" + "a".repeat(43) + "/start");
  assert.equal(legacy[3][0], "/api/v1/sessions/" + "b".repeat(43) + "/start");
  assert.equal(legacy[3][1].auto_v1, undefined);
  assert.notEqual(legacy[1][1].message, legacy[3][1].message);
  for (const status of [401, 403, 404, 409, 429, 500]) {
    await assert.rejects(
      pair(t, [route("a"), status]),
      (e) => !e.message.includes("untrusted"),
    );
  }
  await assert.rejects(pair(t, [503]), /连接服务暂不可用/);
  await assert.rejects(pair(t, [route("a"), 503]), /转发连接请求/);
  await assert.rejects(
    pair(t, [
      route("a"),
      new Response(null, {
        status: 503,
        headers: { "x-nexdesk-route-issue": "registry-not-ready" },
      }),
    ]),
    /目录尚未就绪/,
  );
  await assert.rejects(pair(t, [route("a"), {}]), /验证版本/);
  await assert.rejects(
    pair(t, [route("a"), 400, { id: "b".repeat(43) }]),
    /版本不一致/,
  );
  await assert.rejects(pair(t, [route("a"), 400, route("b"), 400]), /不支持/);
  await assert.rejects(pair(t, [route("a", 3)]), /版本不一致/);
  await assert.rejects(pair(t, [], undefined, AbortSignal.abort()), {
    name: "AbortError",
  });
});

const origin = "https://host.example";
const remote = { device, origin };
const desktop = {
  device,
  input: true,
  capabilities: 51,
  purpose: { kind: "desktop" },
};
const browse = {
  device,
  input: false,
  capabilities: 12,
  purpose: { kind: "browse" },
};
const deliver = {
  device,
  input: false,
  capabilities: 128,
  purpose: { kind: "deliver", manifest: [["a.txt", 7]] },
};
const answer = {
  sdp: "v=0\r\nm=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n",
  remote,
  video_enabled: false,
  grant: "view",
  resume: "b".repeat(43),
  capabilities: 128,
};
test("independent grant validation rejects media, control and any extra capability on files", () => {
  for (const target of [desktop, browse, deliver]) checkTarget(target);
  checkAnswer(deliver, origin, answer);
  checkAnswer(browse, origin, { ...answer, capabilities: 4 });
  checkAnswer(browse, origin, { ...answer, capabilities: 12 });
  checkAnswer(desktop, origin, {
    ...answer,
    video_enabled: undefined,
    grant: "control",
    capabilities: 51,
  });
  assert.throws(() =>
    checkAnswer(desktop, origin, {
      ...answer,
      video_enabled: true,
      capabilities: 32,
      grant: "view",
    }),
  );
  for (const patch of [
    { remote: { ...remote, origin: "https://other.example" } },
    { remote: { ...remote, device: "987654321" } },
    { video_enabled: true },
    { video_enabled: undefined },
    { grant: "control" },
    { grant: "root" },
    { sdp: answer.sdp + "m=video 9 UDP 123\r\n" },
    { sdp: "v=0\r\n" },
    {
      sdp:
        "a=x-nexdesk-transport:" +
        Buffer.from(
          JSON.stringify({ transport_engines: ["native-udp-v1"] }),
        ).toString("base64url") +
        "\r\n" +
        answer.sdp,
    },
    { resume: "" },
    ...[0, 4, 8, 12, 129, 132, 192, 256, 4294967424].map((capabilities) => ({
      capabilities,
    })),
  ])
    assert.throws(() => checkAnswer(deliver, origin, { ...answer, ...patch }));
  for (const capabilities of [0, 1, 8, 13, 64, 128, 140])
    assert.throws(() =>
      checkAnswer(browse, origin, { ...answer, capabilities }),
    );
  assert.throws(() =>
    checkAnswer({ ...browse, capabilities: 4 }, origin, {
      ...answer,
      capabilities: 12,
    }),
  );
  assert.throws(() =>
    checkAnswer(desktop, origin, {
      ...answer,
      video_enabled: true,
      capabilities: 4,
    }),
  );
  assert.throws(() => checkTarget({ ...desktop, capabilities: 63 }));
  assert.throws(() => checkTarget({ ...browse, input: true }));
  for (const manifest of [
    [],
    Array(33).fill(["f", 7]),
    [["../a", 2]],
    [["f", -1]],
    [["f", Number.MAX_SAFE_INTEGER]],
    [["\u202eabc", 3]],
  ]) {
    assert.throws(() =>
      checkTarget({ ...deliver, purpose: { kind: "deliver", manifest } }),
    );
  }
});

test("only signed session rejection fields are translated to user-facing messages", () => {
  const withRejection = (reject) => ({
    ...answer,
    sdp:
      "a=x-nexdesk-transport:" +
      Buffer.from(JSON.stringify({ rejection: reject })).toString("base64url") +
      "\r\n" +
      answer.sdp,
  });
  assert.throws(
    () =>
      checkAnswer(
        deliver,
        origin,
        withRejection({ files: "receive_unavailable" }),
      ),
    /接收目录/,
  );
  assert.throws(
    () => checkAnswer(deliver, origin, withRejection({ files: "declined" })),
    /拒绝/,
  );
  assert.throws(
    () => checkAnswer(desktop, origin, withRejection("approval_timeout")),
    /确认/,
  );
  assert.throws(
    () => checkAnswer(desktop, origin, withRejection("injected user text")),
    (e) => !e.message.includes("injected"),
  );
  assert.throws(
    () => checkAnswer(desktop, origin, withRejection({ files: "declined" })),
    (e) => !e.message.includes("文件"),
  );
});

test("signed offers keep desktop, inbox and file manager intents separate", () => {
  for (const target of [desktop, deliver, browse]) {
    const isDesktop = target === desktop;
    const offer = JSON.parse(buildOffer(target, origin, answer.sdp));
    assert.equal(offer.video_enabled, isDesktop ? undefined : false);
    assert.equal(offer.request_input, isDesktop);
    assert.equal(offer.capabilities, target.capabilities);
    assert.deepEqual(offer.remote, remote);
    assert.equal(offer.resume, null);
    assert.deepEqual(
      offer.delivery,
      target === deliver ? target.purpose.manifest : undefined,
    );
    assert.equal(
      offer.sdp.includes("a=x-nexdesk-file-errors:1\r\n"),
      !isDesktop,
    );
    assert.equal(
      offer.sdp.includes("a=x-nexdesk-approval-errors:1\r\n"),
      isDesktop,
    );
    assert.ok(
      offer.sdp.indexOf("a=x-nexdesk-transport:") <
        offer.sdp.indexOf("m=application"),
    );
  }
  assert.throws(() =>
    buildOffer(browse, origin, answer.sdp + "m=audio 9 UDP 124\r\n"),
  );
});

test("WASM display replies enforce limits and bind the requested screen and mode", () => {
  const mode = { width: 8192, height: 4320, refresh_millihz: 500000 };
  const display = "screen";
  const expected = { display, mode };
  const check = (kind, value) => {
    const packet = core.decode_collaboration(
      core.collaboration_packet(
        1,
        JSON.stringify({ Ok: value }),
        new Uint8Array(),
      ),
    );
    try {
      return checkReply(
        kind,
        JSON.parse(packet.message()),
        packet.bytes().length,
        expected,
      );
    } finally {
      packet.free();
    }
  };
  const preview = { kind: "preview", token: 1, expires_ms: 15000, ...expected };
  assert.deepEqual(check("apply", preview), preview);
  check("confirm", { kind: "confirmed", ...expected });
  check("modes", { kind: "modes", choices: [mode] });
  check("rollback", {
    kind: "restored",
    current: { width: 320, height: 200, refresh_millihz: 0 },
  });
  for (const change of [
    { width: 0 },
    { width: 8193 },
    { height: 199 },
    { height: 4321 },
    { refresh_millihz: 500001 },
  ]) {
    const invalid = { ...mode, ...change };
    assert.throws(() => check("modes", { kind: "modes", choices: [invalid] }));
    assert.throws(() =>
      check("modes", { kind: "modes", choices: [], current: invalid }),
    );
    assert.throws(() =>
      check("rollback", { kind: "restored", current: invalid }),
    );
    assert.throws(() =>
      check("confirm", { kind: "confirmed", display, mode: invalid }),
    );
    assert.throws(() => check("apply", { ...preview, mode: invalid }));
  }
  for (const field of [
    { token: 0 },
    { expires_ms: 0 },
    { expires_ms: 15001 },
    { display: "" },
    { display: "other" },
    { mode: { ...mode, width: 800 } },
  ]) {
    assert.throws(() => check("apply", { ...preview, ...field }));
  }
  assert.throws(() =>
    check("modes", { kind: "modes", choices: Array(129).fill(mode) }),
  );
  assert.throws(() =>
    check("modes", { kind: "modes", display: "other", choices: [] }),
  );
});

test("only the selected hint-capable display receives its bounded preference", (t) => {
  const original = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  let saved;
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: {
      setItem: (key, value) => {
        saved = [key, value];
      },
      getItem: (key) => (saved?.[0] === key ? saved[1] : null),
    },
  });
  t.after(() => {
    if (original) Object.defineProperty(globalThis, "localStorage", original);
    else delete globalThis.localStorage;
  });
  const session = Object.assign(Object.create(RemoteSession.prototype), {
    options: { device },
    identity: "peer",
  });
  const mode = { width: 1920, height: 1080, refresh_millihz: 24000 };
  const legacy = { kind: "modes", display: "A" };
  assert.equal(session.rememberMode("A", mode), true);
  assert.deepEqual(session.modesRequest("A"), legacy);
  for (const hint of [undefined, false, true]) {
    session.latest = { selected: "A", security: { display_mode_hint: hint } };
    assert.deepEqual(
      session.modesRequest("A"),
      hint ? { ...legacy, preferred: mode } : legacy,
    );
    assert.deepEqual(session.modesRequest("B"), {
      kind: "modes",
      display: "B",
    });
  }
  session.latest.selected = "B";
  assert.deepEqual(session.modesRequest("A"), legacy);
  session.latest.selected = "A";
  saved[1] = JSON.stringify({
    extra: "private",
    refresh_millihz: 24000,
    height: 1080,
    width: 1920,
  });
  assert.deepEqual(session.modesRequest("A"), { ...legacy, preferred: mode });
  assert.equal(session.rememberedMode("A", [mode]), mode);
  assert.equal(session.rememberedMode("A", []), undefined);
  assert.equal(session.rememberMode("A", { ...mode, width: 0 }), false);
  for (const raw of ["{", "null", JSON.stringify({ ...mode, height: 99999 })]) {
    saved[1] = raw;
    assert.deepEqual(session.modesRequest("A"), legacy);
    assert.equal(session.rememberedMode("A", [mode]), undefined);
  }
});
