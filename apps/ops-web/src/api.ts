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

export class ApiError extends Error {
  readonly status: number;
  constructor(status: number, login = false) {
    super(
      status === 401 && login
        ? "用户名、密码或动态验证码错误，请重新输入。"
        : (messages[status] ?? `服务请求失败（HTTP ${status}），请稍后重试。`),
    );
    this.name = "ApiError";
    this.status = status;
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
    const login = path === "/auth/login";
    if (response.status === 401 && !login && !signal?.aborted) {
      window.dispatchEvent(new Event(unauthorized));
    }
    throw new ApiError(response.status, login);
  }
  return response.json() as Promise<T>;
}
