import type { WrappedVault, EncryptedPassword } from "./vault-crypto.ts";

export type Config = {
  auth_mode: string;
  registration_mode: "open" | "invite" | "closed";
};
type Plan = {
  plan_tier: "free" | "pro" | "unlimited";
  max_devices: number;
  relay_bw_mbps: number;
  ai_enabled: boolean;
  status: string;
};
export type User = Plan & {
  id: string;
  email: string;
  display_name: string;
  bound_devices: number;
};
export type Device = {
  device_id: string;
  alias: string;
  group_name: string;
  hostname: string;
  os_family: string;
  os_version: string;
  app_version: string;
  relay_node: string;
  last_seen_at: number | null;
  online: boolean;
  revoked: boolean;
  fingerprint: string;
  has_vault: boolean;
  revision: number | null;
};
export type VaultEntry = EncryptedPassword & {
  device_id: string;
  fingerprint: string;
  revision: number;
};
export type Sessions = {
  current_session_id: string;
  sessions: Array<{
    id: string;
    client_label: string;
    client_kind: string;
    ip_masked: string;
    last_used_at: number;
    created_at: number;
    expires_at: number;
  }>;
};
export type Login = { user: User; vault: WrappedVault };
export type Challenge = {
  code_id: string;
  user_code: string;
  kind: "web_qr" | "cli_device";
  client_label: string;
  ephemeral_pubkey: string | null;
  expires_at: number;
};
export type Flow = Pick<Challenge, "code_id" | "user_code"> & {
  expires_in: number;
};
export type Poll =
  | { status: "expired" | "pending" }
  | { status: "approved"; user: User; sealed_avk: string | null };

const reasons: Record<string, string> = {
  unauthorized: "登录信息无效，请检查邮箱和密码。",
  invalid_invite: "邀请码无效或已过期。",
  registration_closed: "平台当前暂未开放新注册",
  email_taken: "此邮箱已注册，请直接登录。",
  revision_conflict: "其他终端刚刚更新了金库，请刷新设备后重试。",
  invalid_challenge: "授权请求已失效，请重新申请。",
};

export class ApiError extends Error {
  status: number;
  code: string;
  constructor(status: number, code: string) {
    super(
      reasons[code] ??
        (
          {
            400: "请检查输入内容。",
            401: "请重新登录。",
            403: "没有权限执行此操作。",
            404: "记录不存在或已过期。",
            429: "请求过于频繁，请稍后重试。",
          } as Record<number, string>
        )[status] ??
        "服务暂时不可用，请稍后重试。",
    );
    this.status = status;
    this.code = code;
  }
}

export function message(error: unknown) {
  if (error instanceof Error && /[\u4e00-\u9fff]/u.test(error.message))
    return error.message;
  if (error instanceof DOMException && error.name === "OperationError")
    return "解密失败，请核对密码或重新登录。";
  return "操作失败，请检查网络和浏览器的安全连接。";
}

async function decode<T>(response: Response): Promise<T> {
  if (!response.ok) {
    const body = await response.json().catch(() => null);
    throw new ApiError(response.status, body?.code ?? "");
  }
  return response.json();
}

export class Api {
  private rotation?: Promise<void>;
  private generation = 0;
  onExpired?: () => void;
  onAccountChange?: (user: User) => void;

  private send(
    path: string,
    method: string,
    body?: unknown,
    signal?: AbortSignal,
  ) {
    return fetch("/api/v1" + path, {
      credentials: "same-origin",
      redirect: "error",
      method,
      signal,
      cache: "no-store",
      ...(body === undefined
        ? {}
        : {
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify(body),
          }),
    });
  }

  publicRequest<T>(path: string, body?: unknown, signal?: AbortSignal) {
    return this.send(
      path,
      body === undefined ? "GET" : "POST",
      body,
      signal,
    ).then(decode<T>);
  }

  private async rotate() {
    try {
      const { user } = await this.publicRequest<{ user: User }>(
        "/auth/refresh",
        {},
      );
      this.onAccountChange?.(user);
      this.generation++;
    } catch (error) {
      if (error instanceof ApiError && [401, 403].includes(error.status))
        this.onExpired?.();
      throw error;
    } finally {
      this.rotation = undefined;
    }
  }

  // A 401 for an old password is a credential error, not an expired cookie.
  async request<T>(
    path: string,
    method = "GET",
    body?: unknown,
    signal?: AbortSignal,
  ): Promise<T> {
    const initial = this.generation;
    let response = await this.send(path, method, body, signal);
    if (response.status === 401 && path !== "/auth/change-password") {
      if (initial === this.generation) await (this.rotation ??= this.rotate());
      response = await this.send(path, method, body, signal);
      if (response.status === 401) this.onExpired?.();
    }
    return decode<T>(response);
  }

  // M1 exposes the wrapped key only on password login. Do not replace the
  // current cookie or its WS session when unlocking after a page reload.
  async recoverVault(user: User, password: string) {
    const post = (path: string, body: unknown, token?: string) =>
      fetch("/api/v1/auth/" + path, {
        method: "POST",
        credentials: "omit",
        redirect: "error",
        headers: {
          "Content-Type": "application/json",
          ...(token ? { Authorization: "Bearer " + token } : {}),
        },
        body: JSON.stringify(body),
      });
    const login = await decode<Login & { access_token: string }>(
      await post("login", {
        email: user.email,
        password,
        client_label: "Web 金库解锁",
      }),
    );
    try {
      if (login.user.id !== user.id)
        throw new Error("当前账号已切换，请重新登录。");
      return login.vault;
    } finally {
      await decode(await post("logout", {}, login.access_token));
    }
  }
}

export type Snapshot = { user: User; devices: Device[] };
export type Push =
  | ({ type: "account_updated" } & Plan)
  | {
      type: "device_presence";
      device_id: string;
      online: boolean;
      last_seen_at: number;
    }
  | { type: "device_binding_changed"; device_id: string; action: string };

export function applyPush(data: Snapshot, event: Push): Snapshot {
  if (event.type === "device_presence")
    return {
      ...data,
      devices: data.devices.map((device) =>
        device.device_id === event.device_id
          ? {
              ...device,
              online: event.online,
              last_seen_at: event.last_seen_at,
            }
          : device,
      ),
    };
  if (event.type === "account_updated") {
    const { status, plan_tier, max_devices, ai_enabled, relay_bw_mbps } = event;
    return {
      ...data,
      user: {
        ...data.user,
        status,
        plan_tier,
        max_devices,
        ai_enabled,
        relay_bw_mbps,
      },
    };
  }
  return data;
}

export function socketUrl(origin: string) {
  const url = new URL("/api/v1/ws/user", origin);
  url.protocol = url.protocol === "https:" ? "wss:" : "ws:";
  return url.href;
}
export const retryDelay = (attempt: number) =>
  Math.min(30_000, 1000 * 2 ** attempt);

export function watchUser(
  onPush: (event: Push) => void,
  online: (live: boolean) => void,
  check: () => Promise<void>,
) {
  let stopped = false,
    attempt = 0,
    timer: number | undefined,
    socket: WebSocket | undefined;
  function retry() {
    if (stopped) return;
    online(false);
    timer = window.setTimeout(async () => {
      // Revalidate HTTP cookies even if the next WS handshake would fail.
      try {
        await check();
        if (!stopped) connect();
      } catch {
        retry();
      }
    }, retryDelay(attempt++));
  }
  function connect() {
    const ws = new WebSocket(socketUrl(location.origin));
    socket = ws;
    ws.onopen = () => {
      if (!stopped) {
        attempt = 0;
        online(true);
      }
    };
    ws.onmessage = ({ data }) => {
      if (stopped) return;
      try {
        const event = JSON.parse(data);
        if (event?.type) onPush(event);
      } catch {
        ws.close();
      }
    };
    ws.onclose = retry;
  }
  connect();
  return () => {
    stopped = true;
    clearTimeout(timer);
    socket?.close();
  };
}
