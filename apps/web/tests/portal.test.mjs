import test from "node:test";
import assert from "node:assert/strict";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { createServer } from "vite";

globalThis.window = globalThis;
globalThis.location = new URL("http://127.0.0.1:54000/");
const vite = await createServer({
  server: { middlewareMode: true, hmr: false, ws: false, watch: null },
  optimizeDeps: { noDiscovery: true },
  appType: "custom",
});
const { Portal } = await vite.ssrLoadModule("/src/portal.tsx");
const { Files } = await vite.ssrLoadModule("/src/files.tsx");
const { Workspace } = await vite.ssrLoadModule("/src/workspace.tsx");
await vite.close();

function page(url, mode) {
  return renderToStaticMarkup(
    createElement(Portal, {
      route: new URL(url, location),
      account: { config: { registration_mode: mode } },
      connection: { permissions: { input: true } },
    }),
  );
}
test("registration reacts to the platform setting and guest access remains available", () => {
  const closed = page("/register", "closed");
  assert.match(closed, /平台当前暂未开放新注册/);
  assert.doesNotMatch(closed, /name="password"/);
  const invite = page("/register", "invite");
  assert.match(invite, /平台邀请码/);
  assert.match(
    invite,
    /<input[^>]*required=""[^>]*name="invite"|<input[^>]*name="invite"[^>]*required=""/,
  );
  assert.doesNotMatch(page("/register", "open"), /平台邀请码/);
  const guest = page("/guest", "closed");
  for (const entry of [
    "设备识别码",
    "远程桌面",
    "远程终端",
    "投送文件",
    "浏览文件",
    "连接权限",
  ])
    assert.ok(guest.includes(entry));
  assert.doesNotMatch(guest, /name="email"/);
  const quick = page("/quick", "closed");
  assert.match(quick, /远程终端/);
  assert.doesNotMatch(quick, /name="email"/);
});
test("password reset is available when registration is closed and warns about vault loss", () => {
  assert.match(page("/login", "closed"), /忘记密码.*使用重置码/);
  const reset = page("/login?mode=reset", "closed");
  assert.match(reset, /name="email"/);
  assert.match(reset, /name="reset_code"/);
  assert.match(reset, /new-password/);
  assert.match(reset, /清空旧云金库.*保留设备绑定/);
  assert.doesNotMatch(reset, /name="invite"|current-password/);
});
test("the standalone file queue and directory actions require granted write access", () => {
  const files = (capabilities) =>
    renderToStaticMarkup(
      createElement(Files, {
        session: { capabilities },
        pendingCancels: new Set(),
        standalone: true,
      }),
    );
  const read = files(4),
    write = files(12);
  assert.match(read, /当前为只读连接/);
  assert.doesNotMatch(read, /选择待发送文件|新建文件夹/);
  for (const entry of [
    "选择待发送文件",
    "新建文件夹",
    "目录树",
    "远端路径",
    "上传至当前目录",
  ])
    assert.ok(write.includes(entry));
});
test("workspace exposes the shortcut bar only on an authorized mobile control session", () => {
  globalThis.matchMedia = () => ({ matches: false });
  const workspace = (can_input) =>
    renderToStaticMarkup(
      createElement(Workspace, {
        session: { capabilities: 0, rememberedMode: () => null },
        state: { can_input, displays: [] },
        mobile: true,
      }),
    );
  assert.match(workspace(true), /mobile-chords/);
  assert.doesNotMatch(workspace(false), /mobile-chords/);
  const desktop = renderToStaticMarkup(
    createElement(Workspace, {
      session: { capabilities: 0, rememberedMode: () => null },
      state: { can_input: false, displays: [] },
      credential: () =>
        assert.fail("rendering alone must not request credentials"),
      mobile: true,
    }),
  );
  assert.match(desktop, /aria-label="远端终端" aria-expanded="false"/);
  assert.doesNotMatch(desktop, /远端终端抽屉/);
});
