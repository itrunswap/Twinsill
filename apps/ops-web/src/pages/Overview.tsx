import {
  Activity,
  ArrowRight,
  ArrowUpRight,
  ChartPie,
  Monitor,
  RadioTower,
  ScrollText,
  UsersRound,
  type LucideIcon,
} from "lucide-react";
import type { ReactNode } from "react";
import { request } from "../api.ts";
import { useResource } from "../hooks.ts";
import { count, relayAction, share, timestamp } from "../model.ts";
import { Link, type Page } from "../navigation.tsx";
import type { Admin, Overview, Relay } from "../types.ts";
import { Dot, Empty, Icon, Id, OsBrandIcon, PageHead } from "../ui.tsx";
import { Action, actor } from "./Audit.tsx";

async function loadOverview(signal: AbortSignal) {
  const [overview, relay] = await Promise.all([
    request<Overview>("/overview", "GET", undefined, signal),
    request<Relay>("/relays", "GET", undefined, signal),
  ]);
  return { overview, relay };
}

function Kpi({
  icon,
  title,
  tone,
  value,
  children,
  to,
}: {
  icon: LucideIcon;
  title: string;
  tone: string;
  value: ReactNode;
  children: ReactNode;
  to: Page;
}) {
  return (
    <Link className="panel kpi" to={to}>
      <div className="kpi-title">
        <span className={"kpi-icon " + tone}>
          <Icon glyph={icon} size={18} />
        </span>
        {title}
        <Icon glyph={ArrowUpRight} size={15} />
      </div>
      <div className="kpi-value">{value}</div>
      <div className="kpi-info">{children}</div>
    </Link>
  );
}

function Distribution({ overview }: { overview: Overview }) {
  const { os_distribution: rows, total_devices: total } = overview;
  const colors = [
    "var(--blue)",
    "var(--purple)",
    "var(--accent)",
    "var(--green)",
    "var(--red)",
    "var(--muted)",
  ];
  let offset = 0;
  const segments = [];
  for (const [index, item] of rows.entries()) {
    segments.push({
      ...item,
      color: colors[index % colors.length],
      portion: share(item.count, total),
      start: share(offset, total),
    });
    offset += item.count;
  }
  return (
    <section className="panel distribution">
      <div className="panel-head">
        <h2>
          <Icon glyph={ChartPie} />
          操作系统分布
        </h2>
        <Link className="text-button" to="devices">
          设备库
          <Icon glyph={ArrowRight} size={14} />
        </Link>
      </div>
      <div className="chart">
        <svg viewBox="0 0 200 200" aria-hidden="true" fill="none" strokeWidth="16">
          <circle cx="100" cy="100" r="90" stroke="var(--track)" />
          {segments.map(({ os_family, portion, start, color }) => (
            <circle
              key={os_family}
              cx="100"
              cy="100"
              r="90"
              pathLength="100"
              stroke={color}
              strokeDasharray={`${portion - (segments.length > 1 ? Math.min(0.6, portion * 0.15) : 0)} 100`}
              strokeDashoffset={-start}
              transform="rotate(-90 100 100)"
            />
          ))}
        </svg>
        <div>
          <strong>{count(total)}</strong>
          <span>设备总数</span>
        </div>
      </div>
      {segments.length === 0 ? (
        <div className="chart-placeholder">暂无设备接入</div>
      ) : (
        <ul className="distribution-list">
          {segments.map(({ os_family, count: n, color, portion }) => (
            <li key={os_family}>
              <OsBrandIcon os={os_family} size={19} />
              <span className="os-name" title={os_family}>
                {os_family || "未上报"}
              </span>
              <span className="meter">
                <span style={{ width: portion + "%", background: color }} />
              </span>
              <strong>{count(n)}</strong>
              <span className="ratio">{Number(portion.toFixed(1))}%</span>
            </li>
          ))}
        </ul>
      )}
    </section>
  );
}

export function OverviewPage({ admin }: { admin: Admin }) {
  const resource = useResource(loadOverview, 30000);
  const data = resource.data;
  if (!data) return <PageHead title="全网运营概览" resource={resource} />;
  const { overview: o, relay } = data;
  return (
    <>
      <PageHead title="全网运营概览" resource={resource} live />
      <div className="kpi-grid">
        <Kpi
          title="全平台注册用户"
          icon={UsersRound}
          tone="gold"
          to="users"
          value={count(o.total_users)}
        >
          今日新增 <b className="positive">+{count(o.new_users_today)}</b>
          <i />
          付费用户 <b>{count(o.paid_users)}</b>
        </Kpi>
        <Kpi
          title="全网托管设备"
          icon={Monitor}
          tone="blue"
          to="devices"
          value={
            <>
              {count(o.online_devices)} <small>/ {count(o.total_devices)}</small>
            </>
          }
        >
          <Dot on={o.online_devices > 0} />
          在线 / 设备总数
        </Kpi>
        <Kpi
          title="实时活跃路由"
          icon={Activity}
          tone="violet"
          to="relays"
          value={count(o.active_routes)}
        >
          当前并发会话 <b>{count(o.concurrent_sessions)}</b>
        </Kpi>
        <Kpi
          title="当前节点状态"
          icon={RadioTower}
          tone={relay.draining ? "gold" : "green"}
          to="relays"
          value={
            <span className={relay.draining ? "health maintenance" : "health"}>
              <Dot on={!relay.draining} />
              {relayAction(relay.draining).status}
            </span>
          }
        >
          中继节点 <code>{relay.node}</code>
        </Kpi>
      </div>
      <div className="overview-grid">
        <Distribution overview={o} />
        <section className="panel recent">
          <div className="panel-head">
            <h2>
              <Icon glyph={ScrollText} />
              最近运营审计
            </h2>
            <Link className="text-button" to="audit">
              全部日志
              <Icon glyph={ArrowRight} size={14} />
            </Link>
          </div>
          {!o.recent_audit.length ? (
            <Empty>暂无审计记录</Empty>
          ) : (
            <ul>
              {o.recent_audit.slice(0, 6).map((log) => (
                <li key={log.id}>
                  <Action log={log} />
                  <span className="actor" title={log.actor_id}>
                    {actor(log, admin)}
                  </span>
                  <Id value={log.target_id} />
                  <time title={timestamp(log.created_at)}>
                    {timestamp(log.created_at, "short")}
                  </time>
                </li>
              ))}
            </ul>
          )}
        </section>
      </div>
    </>
  );
}
