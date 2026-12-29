const base = "/ops/api/v1";
export const unauthorized = "ops:unauthorized";

const messages: Record<number, string> = {
  400: "参数不正确，请检查输入内容。",
  401: "登录已过期，请重新登录。",
  403: "来源或权限校验失败，请确认管理端地址与服务配置一致。",
  404: "记录不存在或已被移除，请刷新后重试。",
  409: "记录已变更，请刷新后重试。",
  429: "请求过于频繁，请稍后再试。",
  503: "服务暂时不可用，请稍后重试。",
};

const reasons: Record<string, string> = {
  password_mismatch: "两次输入的密码不一致，请重新确认。",
  password_length: "密码长度应为 8 至 1024 字节。",
  invalid_password: "当前密码不正确，请重新输入。",
  invalid_totp: "动态验证码错误或已过期，请重试。",
  challenge_expired: "两步验证已超时或失败次数过多，请重新输入账号密码。",
  setup_expired: "两步验证绑定已过期，请重新生成二维码。",
  admin_exists: "该管理员用户名已存在。",
  cannot_delete_self: "不能删除当前正在登录的管理员账号。",
  last_admin: "至少需要保留一名平台管理员。",
  totp_already_enabled: "当前账号已开启两步验证。",
  totp_not_enabled: "该账号尚未开启两步验证。",
};

export class ApiError extends Error {
  readonly status: number;
  readonly code: string;
  constructor(status: number, login = false, code = "") {
    super(
      Object.hasOwn(reasons, code)
        ? reasons[code]
        : status === 401 && login
          ? "用户名、密码或动态验证码错误，请重新输入。"
          : (messages[status] ?? `服务请求失败（HTTP ${status}），请稍后重试。`),
    );
    this.name = "ApiError";
    this.status = status;
    this.code = code;
  }
}

export function errorMessage(error: unknown) {
  return error instanceof ApiError ? error.message : "无法连接平台服务，请检查网络或服务配置。";
}

export async function request<T>(
  path: string,
  method: "GET" | "POST" | "PATCH" | "DELETE" = "GET",
  body?: unknown,
  signal?: AbortSignal,
): Promise<T> {
  const response = await fetch(base + path, {
    method,
    signal,
    credentials: "same-origin",
    cache: "no-store",
    headers: body === undefined ? undefined : { "Content-Type": "application/json" },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  if (!response.ok) {
    const login = path === "/auth/login" || path.startsWith("/auth/login/");
    const payload = await response.json().catch(() => null);
    const code = typeof payload?.code === "string" ? payload.code : "";
    if (response.status === 401 && code === "unauthorized" && !login && !signal?.aborted) {
      window.dispatchEvent(new Event(unauthorized));
    }
    throw new ApiError(response.status, login, code);
  }
  return response.json() as Promise<T>;
}
