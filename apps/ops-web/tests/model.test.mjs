import test from "node:test";
import assert from "node:assert/strict";
import {
  banAction,
  bandwidth,
  defaultPlan,
  deviceState,
  firstPage,
  formatDetail,
  queryString,
  quota,
  relayAction,
  share,
  timestamp,
  unlimited,
  updateList,
} from "../src/model.ts";

test("server-side filters encode special characters and omit empty fields", () => {
  const state = {
    page: 2,
    size: 50,
    filters: {
      q: " a+b@例.test ",
      os: "macOS",
      owner_filter: "guest",
      status: "offline",
      tier: "",
    },
  };
  const params = new URLSearchParams(queryString(state));
  assert.deepEqual(Object.fromEntries(params), {
    q: "a+b@例.test",
    owner_filter: "guest",
    os: "macOS",
    status: "offline",
    page: "2",
    page_size: "50",
  });
  assert.equal(queryString(firstPage), "?page=1&page_size=20");
  const users = updateList({ ...firstPage, page: 4 }, { filter: "tier", value: "pro" });
  assert.equal(queryString(users), "?tier=pro&page=1&page_size=20");
  assert.deepEqual(updateList(state, { size: 10 }), { ...state, size: 10, page: 1 });
  assert.equal(updateList(state, { page: 0 }).page, 1);
  assert.equal(state.page, 2);
});

test("timestamps use Unix seconds in local time and missing values remain distinct", () => {
  const when = new Date(2026, 0, 2, 8, 9, 5).getTime() / 1000;
  assert.equal(timestamp(when), "2026-01-02 08:09:05");
  assert.equal(timestamp(when, "short"), "01-02 08:09:05");
  assert.equal(timestamp(when, "clock"), "08:09:05");
  assert.equal(timestamp(null), "—");
  assert.equal(formatDetail('{"count":1}'), '{\n  "count": 1\n}');
  assert.equal(formatDetail("legacy"), "legacy");
});

test("plan defaults, custom caps and unlimited values follow M1", () => {
  assert.deepEqual(defaultPlan("pro"), {
    plan_tier: "pro",
    max_devices: 50,
    relay_bw_mbps: 50,
    ai_enabled: true,
  });
  assert.deepEqual(defaultPlan("free"), {
    plan_tier: "free",
    max_devices: 5,
    relay_bw_mbps: 12,
    ai_enabled: false,
  });
  assert.equal(defaultPlan("unlimited").max_devices, unlimited);
  assert.equal(quota(3, unlimited), "3 / 不限");
  assert.equal(quota(7, 5), "7 / 5");
  assert.equal(bandwidth(0), "不限速");
  assert.equal(bandwidth(12), "12 Mbps");
  assert.equal(share(3, 0), 0);
  assert.equal(share(5, 4), 100);
  assert.equal(share(1, 4), 25);
});

test("revoking a device is independent of its owner's ban; drain toggles both ways", () => {
  const device = { revoked: false, owner_banned: true };
  assert.equal(deviceState(device), "账号已封禁");
  assert.equal(banAction(device.revoked).path, "ban");
  assert.equal(deviceState({ ...device, revoked: true }), "设备已封禁");
  assert.equal(banAction(true).path, "unban");
  assert.equal(relayAction(false).draining, true);
  assert.equal(relayAction(true).draining, false);
});
