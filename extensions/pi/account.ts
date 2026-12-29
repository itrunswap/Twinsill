import { execFile } from "node:child_process";
import { isIPv4 } from "node:net";

export const entitlementMessage =
  "当前账号未开通 Pi AI 托管权益，请在平台端升级套餐或开启 AI 权限";
const checkFailed =
  "无法核验账号，请检查目录连接或重新运行 twinsill-cli login。";
const manual = "手动输入目录与 9 位设备 ID";

// Keep the same profile and OS credential service for all three CLI calls.
// No ambient passwords, bearer tokens, shell or Node startup options.
const environment = [
  "PATH",
  "Path",
  "SystemRoot",
  "SystemDrive",
  "HOME",
  "USERPROFILE",
  "APPDATA",
  "LOCALAPPDATA",
  "TEMP",
  "TMP",
  "TMPDIR",
  "SSL_CERT_FILE",
  "SSL_CERT_DIR",
  "DISPLAY",
  "XDG_RUNTIME_DIR",
  "XDG_DATA_HOME",
  "DBUS_SESSION_BUS_ADDRESS",
  "NEXDESK_DATA_DIR",
  "NEXDESK_CREDENTIAL_NAMESPACE",
];

export function cli() {
  const executable =
    process.env.TWINSILL_CLI ??
    process.env.NEXDESK_CLI ??
    (process.platform === "win32" ? "twinsill-cli.exe" : "twinsill-cli");
  const env = Object.fromEntries(
    environment.map((name) => [name, process.env[name]]),
  );
  return { executable, env };
}

export type Destination = {
  origin: string;
  device: string;
  account: boolean;
  vault: boolean;
};

type UI = {
  input(title: string, placeholder?: string): Promise<string | undefined>;
  select(title: string, choices: string[]): Promise<string | undefined>;
  notify(text: string, kind: "error" | "warning"): void;
};

type Row = Record<string, unknown>;
type Query = (args: string[]) => Promise<Row>;

function record(value: unknown): value is Row {
  return !!value && typeof value === "object" && !Array.isArray(value);
}

const query: Query = (args) =>
  new Promise((resolve, reject) => {
    const { executable, env } = cli();
    execFile(
      executable,
      args,
      {
        env,
        windowsHide: true,
        timeout: 45_000,
        maxBuffer: 1024 * 1024,
      },
      (error, stdout) => {
        // Pre-account CLI releases print usage and exit 2 for unknown commands.
        if (error?.code === 2 && !stdout && args[0] === "whoami") {
          resolve({ error: "not_logged_in" });
          return;
        }
        try {
          const value: unknown = JSON.parse(stdout);
          if (record(value) && (!error || typeof value.error === "string")) {
            resolve(value);
            return;
          }
        } catch {
          // Never echo CLI diagnostics or untrusted server text in the TUI.
        }
        reject(new Error(checkFailed));
      },
    );
  });

export function entitlement(user: Row) {
  if (user.error === "not_logged_in") return "guest";
  if (
    user.status === "banned" ||
    user.ai_enabled === false ||
    user.error === "banned" ||
    user.error === "unauthorized"
  )
    return "denied";
  if (!user.error && user.ai_enabled === true && user.status === "active")
    return "allowed";
  return "unknown";
}

function directory(value: unknown): string | undefined {
  if (
    typeof value !== "string" ||
    Buffer.byteLength(value) > 512 ||
    /\p{Cc}/u.test(value) ||
    !/^https?:\/\//iu.test(value)
  )
    return;
  try {
    const url = new URL(value);
    if (
      url.username ||
      url.password ||
      url.search ||
      url.hash ||
      url.pathname !== "/"
    )
      return;
    // Match ServerOrigin's HTTP exception for loopback addresses only.
    const loopback =
      url.hostname === "localhost" ||
      url.hostname === "[::1]" ||
      (isIPv4(url.hostname) && url.hostname.startsWith("127."));
    if (url.protocol === "https:" || (url.protocol === "http:" && loopback)) {
      return url.origin;
    }
  } catch {
    return;
  }
}

function name(value: unknown) {
  return typeof value === "string"
    ? value
        .replace(/[\p{Cc}\p{Cf}]/gu, "")
        .trim()
        .slice(0, 64)
    : "";
}

export async function selectTarget(
  ui: UI,
  invoke: Query = query,
): Promise<Destination | undefined> {
  try {
    const user = await invoke(["whoami", "--json"]);
    const access = entitlement(user);
    if (access === "denied") {
      ui.notify(entitlementMessage, "error");
      return;
    }
    if (access === "unknown") throw new Error(checkFailed);
    const server = directory(user.origin);
    if (access === "allowed") {
      if (!server) throw new Error(checkFailed);
      const list = await invoke(["devices", "--json", "--server", server]);
      if (!Array.isArray(list.devices) || list.origin !== server)
        throw new Error(checkFailed);
      const devices = new Map<string, Destination>();
      for (const item of list.devices) {
        if (
          !record(item) ||
          item.online !== true ||
          item.revoked !== false ||
          typeof item.device_id !== "string" ||
          !/^[0-9]{9}$/u.test(item.device_id)
        )
          continue;
        const label = name(item.alias) || name(item.hostname) || "未命名设备";
        const vault = item.has_vault === true;
        devices.set(
          `${item.device_id}  ${label}  ·  ${vault ? "云金库" : "输入密码"}`,
          {
            origin: server,
            device: item.device_id,
            account: true,
            vault,
          },
        );
      }
      const selection = await ui.select("选择在线设备", [
        ...devices.keys(),
        manual,
      ]);
      if (!selection) return;
      if (selection !== manual) return devices.get(selection);
    }
    const input = await ui.input(
      "自托管目录地址",
      server ?? "https://desk.example.org",
    );
    if (!input) return;
    const origin = directory(input.trim());
    if (!origin) {
      ui.notify("请输入有效的 HTTPS 目录地址。", "warning");
      return;
    }
    const device = await ui.input("九位设备 ID");
    if (!device || !/^[0-9]{9}$/u.test(device)) return;
    return {
      origin,
      device,
      account: access === "allowed" && server === origin,
      vault: false,
    };
  } catch {
    ui.notify(checkFailed, "error");
    return;
  }
}
