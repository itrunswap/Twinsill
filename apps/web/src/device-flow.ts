import type { Api, Challenge, Flow } from "./api.ts";

export function userCode(input: string) {
  const code = input.toUpperCase().replace(/[\s-]/gu, "");
  if (!/^[ABCDEFGHJKMNPQRSTUVWXYZ23456789]{8}$/u.test(code))
    throw new Error("请输入完整的 8 位授权码。");
  return code.slice(0, 4) + "-" + code.slice(4);
}

export function qrLink(flow: Pick<Flow, "code_id" | "user_code">) {
  return (
    "twinsill://approve?" +
    new URLSearchParams({ code_id: flow.code_id, user_code: flow.user_code })
  );
}
export function scanTarget(input: string) {
  const url = new URL(input);
  if (
    url.protocol !== "twinsill:" ||
    url.host !== "approve" ||
    url.pathname ||
    url.username ||
    url.password
  )
    throw new Error("请扫描邻窗登录二维码。");
  const id = url.searchParams.get("code_id");
  const code = userCode(url.searchParams.get("user_code") ?? "");
  if (!id || !/^[\w-]{1,128}$/u.test(id))
    throw new Error("二维码中的请求编号无效。");
  return "/approve?" + new URLSearchParams({ code_id: id, user_code: code });
}

export async function lookup(
  api: Api,
  id: string | null,
  input: string,
  signal?: AbortSignal,
) {
  const code = input ? userCode(input) : undefined;
  // M1 accepts precisely one lookup key. Check the other independently for a QR.
  const query: Record<string, string> = id
    ? { code_id: id }
    : { user_code: code ?? userCode(input) };
  const challenge = await api.request<Challenge>(
    "/auth/device/lookup?" + new URLSearchParams(query),
    "GET",
    undefined,
    signal,
  );
  if (
    (id && challenge.code_id !== id) ||
    (code && challenge.user_code !== code)
  )
    throw new Error("授权码与登录请求不匹配。");
  if (!challenge.ephemeral_pubkey)
    throw new Error("申请端未提供临时公钥，请更新客户端后再试。");
  return challenge;
}
