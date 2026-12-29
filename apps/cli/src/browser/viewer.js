import { buttonChanges, buttons, hid } from "./hid.js";

const get = (id) => document.getElementById(id);
const canvas = get("screen");
const context = canvas.getContext("2d", { alpha: false });
const end = get("end");
const scale = get("scale");
const full = get("full");

let socket;
let generation;
let allowed = false;
let active = false;
let closed = false;
let move;
let heldButtons = 0;
const keys = new Set();

function send(message) {
  if (socket?.readyState === WebSocket.OPEN)
    socket.send(JSON.stringify(message));
}

function input(event) {
  if (allowed && active) send({ kind: "input", generation, event });
}

function hint() {
  get("hint").textContent = allowed
    ? active
      ? "Shift + Esc 释放键鼠"
      : "点击画面接管键鼠"
    : "";
}

function release() {
  input({ kind: "release" });
  active = false;
  keys.clear();
  heldButtons = 0;
  move = undefined;
  canvas.blur();
  hint();
}

function finish(reason) {
  if (closed) return;
  closed = true;
  release();
  send({ kind: "close" });
  socket?.close();
  canvas.hidden = true;
  canvas.width = 0;
  end.disabled = scale.disabled = true;
  get("lamp").className = "off";
  get("size").textContent = get("hint").textContent = "";
  get("access").textContent = "已断开";
  get("notice").hidden = false;
  get("title").textContent = "会话已结束";
  get("detail").textContent = reason;
  if (document.fullscreenElement)
    void document.exitFullscreen().catch(() => {});
}

function update(state) {
  if (generation !== state.generation || !state.control) release();
  generation = state.generation;
  allowed = state.control;
  get("access").textContent = allowed ? "可控制" : "仅观看";
  get("lamp").className = "live";
  get("detail").textContent = "已接入 CLI，正在等待首帧画面…";
  hint();
}

async function paint(blob) {
  const image = await createImageBitmap(blob);
  try {
    if (closed) return;
    if (canvas.width !== image.width || canvas.height !== image.height) {
      canvas.width = image.width;
      canvas.height = image.height;
    }
    context.drawImage(image, 0, 0);
    get("size").textContent = image.width + " × " + image.height;
    canvas.hidden = false;
    scale.disabled = false;
    get("notice").hidden = true;
    send({ kind: "painted" });
  } finally {
    image.close();
  }
}

function connect() {
  let ticket = location.hash.slice(1);
  history.replaceState(null, "", "/");
  if (!/^[A-Za-z0-9_-]{43}$/u.test(ticket)) {
    finish("请从 CLI 打开完整的一次性链接。");
    return;
  }
  socket = new WebSocket("ws://" + location.host + "/session");
  socket.onopen = () => {
    socket.send(ticket);
    ticket = "";
  };
  socket.onmessage = ({ data }) => {
    if (closed) return;
    if (typeof data === "string") update(JSON.parse(data));
    else void paint(data).catch(() => finish("浏览器无法解码远程画面。"));
  };
  socket.onclose = () =>
    finish(
      generation === undefined
        ? "链接无效或已过期。请检查 SSH 转发并从 CLI 重新连接。"
        : "连接已关闭。重新连接时请从 CLI 获取新的链接。",
    );
}

function point(event) {
  const rect = canvas.getBoundingClientRect();
  const normalize = (v) => Math.round(Math.max(0, Math.min(1, v)) * 65535);
  return {
    x: normalize((event.clientX - rect.left) / rect.width),
    y: normalize((event.clientY - rect.top) / rect.height),
  };
}

function button(event) {
  if (!allowed || !event.isPrimary) return;
  if (event.type === "pointerdown") {
    if (!buttons[event.button]) return;
    canvas.focus({ preventScroll: true });
    active = true;
    canvas.setPointerCapture(event.pointerId);
    hint();
  }
  if (!active) return;
  event.preventDefault();
  move = undefined;
  const position = point(event);
  for (const change of buttonChanges(heldButtons, event.buttons)) {
    input({ kind: "button", ...change, ...position });
  }
  heldButtons = event.buttons;
}

canvas.addEventListener("pointerdown", button);
canvas.addEventListener("pointerup", button);
canvas.addEventListener("pointercancel", release);
canvas.addEventListener("lostpointercapture", () => {
  if (heldButtons) release();
});
canvas.addEventListener("contextmenu", (e) => e.preventDefault());
canvas.addEventListener("pointermove", (event) => {
  if (!active || !event.isPrimary) return;
  if (heldButtons && event.buttons !== heldButtons) return button(event);
  if (!move)
    requestAnimationFrame(() => {
      if (move) input({ kind: "move", ...move });
      move = undefined;
    });
  move = point(event);
});
canvas.addEventListener(
  "wheel",
  (event) => {
    if (!active) return;
    event.preventDefault();
    const unit = event.deltaMode === 1 ? 90 : event.deltaMode === 2 ? 480 : 1.8;
    const wheel = (delta) =>
      Math.max(-1200, Math.min(1200, Math.round(-delta * unit)));
    input({ kind: "move", ...point(event) });
    input({ kind: "wheel", x: wheel(event.deltaX), y: wheel(event.deltaY) });
  },
  { passive: false },
);

function key(event) {
  if (!active) return;
  if (event.code === "Escape" && event.shiftKey) {
    event.preventDefault();
    release();
    return;
  }
  const code = hid(event.code);
  const down = event.type === "keydown";
  if (code === undefined || (event.isComposing && down)) return;
  event.preventDefault();
  if (down) keys.add(code);
  else if (!keys.delete(code)) return;
  input({ kind: "key", code, down });
}

canvas.addEventListener("keydown", key);
canvas.addEventListener("keyup", key);
canvas.addEventListener("blur", release);
window.addEventListener("blur", release);
document.addEventListener("visibilitychange", () => {
  if (document.hidden) release();
});
window.addEventListener("pagehide", () => finish("页面已关闭。"));
scale.onclick = () => {
  scale.querySelector("span").textContent = canvas.classList.toggle("actual")
    ? "适应窗口"
    : "原始大小";
};
full.hidden = !document.fullscreenEnabled;
full.onclick = async () => {
  if (document.fullscreenElement) await document.exitFullscreen();
  else await document.documentElement.requestFullscreen();
};
document.addEventListener("fullscreenchange", () => {
  full.title = document.fullscreenElement ? "退出全屏" : "全屏";
  full.setAttribute("aria-label", full.title);
});
end.onclick = () => finish("已主动断开连接，可以关闭此页面。");
connect();
