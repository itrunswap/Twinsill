// A page can only submit the bytes of a verified download. The shell chooses
// the destination through the system picker and never returns a local path.
type Request =
  | { start: string; size: number }
  | { chunk: string }
  | { finish: true }
  | { cancel: true };
type SavePort = { postMessage: (request: Request) => Promise<string> };
type SaveWindow = Window & {
  webkit?: { messageHandlers?: { twinsillSave?: SavePort } };
};
export const embeddedClient =
  new URLSearchParams(location.search).get("client") === "mobile";
let android: MessagePort | undefined;
let saving = false;
let pendingSend: ((reason: Error) => void) | undefined;

function closePort(reason: Error = new DOMException("Canceled", "AbortError")) {
  const current = android;
  android = undefined;
  pendingSend?.(reason);
  current?.close();
}

if (embeddedClient) {
  window.addEventListener("message", (event) => {
    // Only a port posted by WebView to the main frame is accepted.
    if (
      event.source !== null ||
      event.data !== "twinsill.save.v1" ||
      event.ports.length !== 1
    )
      return;
    closePort();
    android = event.ports[0];
  });
  window.addEventListener("pagehide", () => closePort());
}

function send(port: MessagePort, message: Request) {
  return new Promise<string>((resolve, reject) => {
    if (port !== android) {
      reject(new DOMException("Canceled", "AbortError"));
      return;
    }
    // Reject an unfinished save immediately when the WebView is replaced.
    // Waiting on a closed MessagePort otherwise blocks the next save for
    // the entire document picker timeout.
    function clear() {
      clearTimeout(timer);
      port.onmessage = null;
      port.onmessageerror = null;
      pendingSend = undefined;
    }
    const timer = setTimeout(
      () => {
        // Ignore a late reply from the timed-out picker. A future save
        // may only use a newly established channel after a page reload.
        closePort(new Error("保存超时，请核对保存位置，刷新页面后再试。"));
      },
      "finish" in message ? 300_000 : 30_000,
    );
    pendingSend = (error) => {
      clear();
      reject(error);
    };
    port.onmessage = (event) => {
      if (port !== android) return;
      clear();
      resolve(event.data);
    };
    const failed = () => {
      if (port === android)
        closePort(new Error("保存连接已中断，请刷新页面后重试。"));
    };
    port.onmessageerror = failed;
    try {
      port.postMessage(JSON.stringify(message));
    } catch {
      failed();
    }
  });
}

export function bytesToBase64(data: Uint8Array): string {
  // Keep each call below JavaScriptCore's argument limit. Encode once so
  // base64 padding is only applied to the end of the bridge message.
  const step = 8 * 1024;
  let binary = "";
  for (let offset = 0; offset < data.length; offset += step) {
    binary += String.fromCharCode(...data.subarray(offset, offset + step));
  }
  return btoa(binary);
}

export async function saveOnDevice(
  name: string,
  blob: Blob,
  signal: AbortSignal,
) {
  if (saving) throw new Error("请先完成上一个文件的保存。");
  if (
    !embeddedClient ||
    !window.isSecureContext ||
    navigator.userActivation?.isActive === false
  )
    throw new Error("请点按保存按钮选择位置。");
  signal.throwIfAborted();
  const port = android;
  const ios = (window as SaveWindow).webkit?.messageHandlers?.twinsillSave;
  if (!port && !ios) {
    const file = new File([blob], name, { type: blob.type });
    if (navigator.canShare?.({ files: [file] }) && navigator.share) {
      saving = true;
      try {
        await navigator.share({ files: [file] });
        return "文件已交给系统处理。";
      } finally {
        saving = false;
      }
    }
    throw new Error("此版本暂不支持保存。请更新手机端或使用系统浏览器下载。");
  }
  const request = async (message: Request) => {
    const reply = port
      ? await send(port, message)
      : await ios!.postMessage(message);
    if (reply === "canceled") throw new DOMException("Canceled", "AbortError");
    if (reply !== "ok") throw new Error("文件未能保存，请检查可用空间后重试。");
  };
  saving = true;
  let started = false;
  try {
    await request({ start: name, size: blob.size });
    started = true;
    // Keep bridge messages and memory bounded on small devices. Request the
    // next block only after the shell acknowledges the preceding one.
    const chunk = 48 * 1024;
    for (let offset = 0; offset < blob.size; offset += chunk) {
      signal.throwIfAborted();
      const data = new Uint8Array(
        await blob.slice(offset, offset + chunk).arrayBuffer(),
      );
      signal.throwIfAborted();
      await request({ chunk: bytesToBase64(data) });
    }
    signal.throwIfAborted();
    await request({ finish: true });
    return "文件已保存。";
  } catch (error) {
    if (started && (!port || port === android))
      await request({ cancel: true }).catch(() => undefined);
    throw error;
  } finally {
    saving = false;
  }
}
