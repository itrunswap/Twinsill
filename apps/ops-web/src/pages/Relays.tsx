import {
  Activity,
  CirclePause,
  Globe2,
  Monitor,
  Network,
  Play,
  RadioTower,
  Server,
  Waypoints,
} from "lucide-react";
import { useState } from "react";
import { request } from "../api.ts";
import { useResource } from "../hooks.ts";
import { count, relayAction } from "../model.ts";
import type { Relay } from "../types.ts";
import { Badge, Dialog, Dot, Icon, PageHead, useToast } from "../ui.tsx";

function Endpoints({ kind, urls }: { kind: "STUN" | "TURN"; urls: string[] }) {
  return (
    <section className="panel endpoints">
      <div className="panel-head">
        <h2>
          <Icon glyph={kind === "STUN" ? Globe2 : Waypoints} />
          {kind} 服务地址
        </h2>
        <Badge>{urls.length}</Badge>
      </div>
      {urls.length ? (
        <ul>
          {urls.map((url, i) => (
            <li key={i}>
              <Icon glyph={Server} size={16} />
              <code>{url}</code>
            </li>
          ))}
        </ul>
      ) : (
        <p>未配置 {kind} 服务</p>
      )}
    </section>
  );
}

export function Relays() {
  const resource = useResource<Relay>("/relays", 30000);
  const relay = resource.data;
  const [desired, setDesired] = useState<boolean>();
  const toast = useToast();
  if (!relay) return <PageHead title="中继节点与链路" resource={resource} />;
  const action = relayAction(relay.draining);
  return (
    <>
      <PageHead title="中继节点与链路" resource={resource} live />
      <section className="panel relay">
        <div className="panel-head">
          <h2>
            <Icon glyph={Network} />
            当前中继节点
          </h2>
          <button className="button" onClick={() => setDesired(action.draining)}>
            <Icon glyph={relay.draining ? Play : CirclePause} size={16} />
            {action.label}
          </button>
        </div>
        <div className="relay-stats">
          <div className="node">
            <div className="node-symbol">
              <Icon glyph={RadioTower} size={31} />
            </div>
            <div>
              <strong>{relay.node}</strong>
              <Badge tone={relay.draining ? "gold" : "green"}>
                <Dot on={!relay.draining} />
                {action.status}
              </Badge>
            </div>
          </div>
          <div>
            <span>
              <Icon glyph={Monitor} />
              在线终端
            </span>
            <strong>{count(relay.online_devices)}</strong>
          </div>
          <div>
            <span>
              <Icon glyph={Activity} />
              活跃路由
            </span>
            <strong>{count(relay.active_routes)}</strong>
          </div>
        </div>
        {relay.draining && (
          <div className="notice">节点正在排流，新配对已暂停。现有连接可继续使用。</div>
        )}
      </section>
      <div className="two-columns">
        <Endpoints kind="STUN" urls={relay.stun} />
        <Endpoints kind="TURN" urls={relay.turn} />
      </div>
      {desired !== undefined && (
        <Dialog
          title={relayAction(!desired).label}
          submit={desired ? "确认排流" : "确认恢复"}
          onClose={() => setDesired(undefined)}
          onSubmit={async () => {
            await request("/relays/drain", "POST", { draining: desired });
            resource.refresh();
            toast(desired ? "已进入维护排流" : "已恢复正常调度");
          }}
        >
          <p>
            {desired
              ? "将暂停当前节点的新配对，已建立的连接不会中断。"
              : "当前节点将重新接受新配对，已建立的连接不受影响。"}
          </p>
        </Dialog>
      )}
    </>
  );
}
