import type { Device, Plan, Tier } from "./types.ts";

export const tiers = { free: "免费版", pro: "专业版", unlimited: "无限版" } as const;
export const statusNames = { active: "正常", flagged: "已标记", banned: "已封禁" } as const;
export const unlimited = 2147483647;

// Keep these aligned with store/accounts.rs::quotas. Selecting a tier resets all three overrides.
export function defaultPlan(tier: Tier): Plan {
  const defaults = {
    free: { max_devices: 5, relay_bw_mbps: 12, ai_enabled: false },
    pro: { max_devices: 50, relay_bw_mbps: 50, ai_enabled: true },
    unlimited: { max_devices: unlimited, relay_bw_mbps: 0, ai_enabled: true },
  };
  return { plan_tier: tier, ...defaults[tier] };
}

export function deviceState(device: Pick<Device, "revoked" | "owner_banned">) {
  if (device.revoked) return "设备已封禁";
  return device.owner_banned ? "账号已封禁" : null;
}

export function banAction(banned: boolean) {
  return banned ? { path: "unban", label: "解封" } : { path: "ban", label: "封禁" };
}

export function relayAction(draining: boolean) {
  return {
    draining: !draining,
    label: draining ? "恢复正常调度" : "进入维护排流",
    status: draining ? "维护排流" : "健康运行",
  };
}

export interface ListState {
  page: number;
  size: number;
  filters: Record<string, string>;
}

export const firstPage: ListState = { page: 1, size: 20, filters: {} };
export type ListChange = { page: number } | { size: number } | { filter: string; value: string };

export function updateList(state: ListState, change: ListChange): ListState {
  if ("page" in change) return { ...state, page: Math.max(change.page, 1) };
  if ("size" in change) return { ...state, page: 1, size: change.size };
  return { ...state, page: 1, filters: { ...state.filters, [change.filter]: change.value } };
}

export function queryString({ page, size, filters }: ListState) {
  const query = new URLSearchParams();
  for (const [key, value] of Object.entries(filters)) {
    if (value.trim()) query.set(key, value.trim());
  }
  query.set("page", String(page));
  query.set("page_size", String(size));
  return "?" + query.toString();
}

const number = new Intl.NumberFormat("zh-CN");
export function count(n: number) {
  return number.format(n);
}
export function quota(used: number, max: number) {
  return `${count(used)} / ${max === unlimited ? "不限" : count(max)}`;
}
export function bandwidth(mbps: number) {
  return mbps === 0 ? "不限速" : count(mbps) + " Mbps";
}
export function share(part: number, total: number) {
  return total > 0 ? Math.min(100, Math.max(0, (part / total) * 100)) : 0;
}
export function shortId(id: string) {
  return id.length > 16 ? id.slice(0, 8) + "…" + id.slice(-5) : id;
}

const pad = (value: number) => String(value).padStart(2, "0");
export function timestamp(seconds: number | null, format: "full" | "short" | "clock" = "full") {
  if (seconds === null) return "—";
  const d = new Date(seconds * 1000);
  if (Number.isNaN(d.getTime())) return "—";
  const time = [d.getHours(), d.getMinutes(), d.getSeconds()].map(pad).join(":");
  if (format === "clock") return time;
  const day = [d.getMonth() + 1, d.getDate()].map(pad).join("-");
  return (format === "full" ? d.getFullYear() + "-" : "") + day + " " + time;
}

export function formatDetail(raw: string) {
  try {
    return JSON.stringify(JSON.parse(raw), null, 2);
  } catch {
    return raw;
  }
}
