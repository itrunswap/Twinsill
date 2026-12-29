import { useState } from "react";
import {
  ChevronDown,
  ChevronRight,
  KeyRound,
  LogIn,
  LogOut,
  Network,
  Settings2,
  ShieldBan,
  ShieldCheck,
  SlidersHorizontal,
  Terminal,
  Ticket,
  TicketX,
  type LucideIcon,
} from "lucide-react";
import { useList } from "../hooks.ts";
import { formatDetail, shortId, timestamp } from "../model.ts";
import type { Admin, Audit, AuditPage as AuditData } from "../types.ts";
import { Icon, Id, PageHead, Pagination, Table } from "../ui.tsx";

const actions: Record<string, [string, LucideIcon, string]> = {
  "admin.init": ["初始化管理员", Terminal, "gold"],
  "admin.create": ["添加管理员", ShieldCheck, "green"],
  "admin.delete": ["删除管理员", ShieldBan, "red"],
  "admin.password": ["修改管理员密码", KeyRound, "gold"],
  "admin.password.reset": ["重置管理员密码", KeyRound, "gold"],
  "admin.totp.enable": ["开启两步验证", ShieldCheck, "green"],
  "admin.totp.disable": ["关闭两步验证", ShieldBan, "red"],
  "admin.totp.reset": ["管理员重置两步验证", ShieldBan, "red"],
  "admin.login": ["管理员登录", LogIn, "green"],
  "admin.logout": ["管理员退出", LogOut, "muted"],
  "user.plan": ["调整用户配额", SlidersHorizontal, "violet"],
  "user.reset_code": ["签发重置码", KeyRound, "gold"],
  "user.ban": ["封禁用户", ShieldBan, "red"],
  "user.unban": ["解封用户", ShieldCheck, "green"],
  "device.ban": ["封禁设备", ShieldBan, "red"],
  "device.unban": ["解封设备", ShieldCheck, "green"],
  "invite.create": ["生成邀请码", Ticket, "blue"],
  "invite.delete": ["删除邀请码", TicketX, "red"],
  "settings.update": ["更新平台策略", Settings2, "gold"],
  "relay.drain": ["切换排流状态", Network, "violet"],
};
export function actor(log: Audit, admin: Admin) {
  if (log.actor_kind === "cli") return "本地 CLI";
  return admin.id === log.actor_id ? admin.username : shortId(log.actor_id);
}
export function Action({ log }: { log: Audit }) {
  const [name, icon, tone] = actions[log.action] ?? [log.action, KeyRound, "muted"];
  return (
    <span className="audit-action" title={log.action}>
      <span className={"event-icon " + tone}>
        <Icon glyph={icon} size={15} />
      </span>
      {name}
    </span>
  );
}
function Entry({ log, admin }: { log: Audit; admin: Admin }) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <tr>
        <td className="num">{timestamp(log.created_at)}</td>
        <td title={log.actor_id}>{actor(log, admin)}</td>
        <td>
          <Action log={log} />
        </td>
        <td>
          <Id value={log.target_id} copy />
        </td>
        <td>
          <button className="text-button" aria-expanded={open} onClick={() => setOpen(!open)}>
            {open ? "收起" : "详情"}
            <Icon glyph={open ? ChevronDown : ChevronRight} size={14} />
          </button>
        </td>
      </tr>
      {open && (
        <tr className="audit-detail">
          <td colSpan={5}>
            <dl>
              <dt>记录编号</dt>
              <dd>{log.id}</dd>
              <dt>动作</dt>
              <dd>{log.action}</dd>
              <dt>操作人 ID</dt>
              <dd>
                {log.actor_kind} / {log.actor_id}
              </dd>
              <dt>目标 ID</dt>
              <dd>{log.target_id}</dd>
            </dl>
            <pre>{formatDetail(log.detail_json)}</pre>
          </td>
        </tr>
      )}
    </>
  );
}
export function AuditPage({ admin }: { admin: Admin }) {
  const list = useList<AuditData>("/audit");
  const data = list.data;
  return (
    <>
      <PageHead title="审计日志" resource={list} />
      {data && (
        <section className="panel">
          <Table
            columns={["操作时间", "操作人", "操作动作", "目标 ID", "操作"]}
            empty={data.logs.length ? undefined : "暂无审计记录"}
          >
            {data.logs.map((log) => (
              <Entry log={log} admin={admin} key={log.id} />
            ))}
          </Table>
          <Pagination list={list} total={data.total} />
        </section>
      )}
    </>
  );
}
