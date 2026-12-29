import { useState } from "react";
import { Ban, Lock, ShieldCheck } from "lucide-react";
import { request } from "../api.ts";
import { useList, useResource } from "../hooks.ts";
import { banAction, deviceState, timestamp } from "../model.ts";
import type { Device, DevicesPage, Overview } from "../types.ts";
import {
  Badge,
  Dialog,
  Dot,
  Filters,
  Icon,
  Id,
  OsBrandIcon,
  PageHead,
  Pagination,
  Table,
  useToast,
} from "../ui.tsx";

function DeviceRow({ device: d, onSelect }: { device: Device; onSelect: () => void }) {
  const blocked = deviceState(d);
  return (
    <tr>
      <td>
        <div className="account-cell">
          <span className="os-icon">
            <OsBrandIcon os={d.os_family} />
          </span>
          <div className="stack">
            <strong>
              <Id value={d.device_id} copy />
            </strong>
            <span title={d.hostname}>{d.hostname || "主机名未上报"}</span>
          </div>
        </div>
      </td>
      <td>
        <div className="stack">
          <span title={[d.os_family, d.os_version].join(" ")}>
            {d.os_family || "未知系统"} {d.os_version}
          </span>
          <small>
            客户端 {d.app_version || "—"} · 节点 {d.relay_node || "—"}
          </small>
        </div>
      </td>
      <td>
        {d.owner ? (
          <div className="stack">
            <span title={d.owner.email ?? undefined}>{d.owner.email || "已绑定"}</span>
            <Id value={d.owner.id} copy />
          </div>
        ) : (
          <small>未绑定访客</small>
        )}
      </td>
      <td>
        <div className="stack">
          <span className="presence">
            <Dot on={d.online} />
            {d.online ? "在线" : "离线"}
            {blocked && <Badge tone="red">{blocked}</Badge>}
          </span>
          <time title="最后在线时间">{timestamp(d.last_seen_at)}</time>
        </div>
      </td>
      <td>
        <Badge tone="muted">
          <Icon glyph={Lock} size={13} />
          E2EE · 不可远控
        </Badge>
      </td>
      <td>
        <button
          className={d.revoked ? "text-button positive" : "text-button destructive"}
          onClick={onSelect}
        >
          <Icon glyph={d.revoked ? ShieldCheck : Ban} size={14} />
          {banAction(d.revoked).label}设备 ID
        </button>
      </td>
    </tr>
  );
}

export function Devices() {
  const list = useList<DevicesPage>("/devices");
  const overview = useResource<Overview>("/overview");
  const osNames = new Set([
    "Windows",
    "macOS",
    "Linux",
    ...(overview.data?.os_distribution ?? []).map((row) => row.os_family).filter(Boolean),
  ]);
  const systems = Object.fromEntries(Array.from(osNames, (name) => [name, name]));
  const [target, setTarget] = useState<Device>();
  const toast = useToast();
  const data = list.data;
  const action = banAction(target?.revoked ?? false);
  return (
    <>
      <PageHead
        title="全网托管设备库"
        resource={{
          ...list,
          refresh: () => {
            list.refresh();
            overview.refresh();
          },
        }}
      />
      <section className="panel">
        <Filters
          list={list}
          placeholder="搜索设备 ID、主机名或归属邮箱"
          fields={[
            ["owner_filter", "全部归属", { bound: "已绑定", guest: "仅访客" }],
            [
              "status",
              "全部状态",
              { online: "在线", offline: "离线", active: "未封禁", banned: "已封禁" },
            ],
            ["os", "全部系统", systems],
          ]}
        />
        {data && (
          <>
            <Table
              columns={[
                "设备 ID / 主机名",
                "版本与节点",
                "归属账号",
                "状态 / 最后在线",
                "安全边界",
                "治理操作",
              ]}
              empty={data.devices.length ? undefined : "没有符合条件的设备"}
            >
              {data.devices.map((device) => (
                <DeviceRow
                  key={device.device_id}
                  device={device}
                  onSelect={() => setTarget(device)}
                />
              ))}
            </Table>
            <Pagination list={list} total={data.total} />
          </>
        )}
      </section>
      {target && (
        <Dialog
          title={action.label + "设备 ID"}
          submit={"确认" + action.label}
          danger={!target.revoked}
          onClose={() => setTarget(undefined)}
          onSubmit={async () => {
            await request(
              `/devices/${encodeURIComponent(target.device_id)}/${action.path}`,
              "POST",
            );
            list.refresh();
            toast("设备 ID 已" + action.label);
          }}
        >
          <p className="subject">设备 ID · {target.device_id}</p>
          <p>
            {target.revoked
              ? target.owner_banned
                ? "解除设备封禁后，所属账号仍处于封禁状态，设备暂时无法接入。"
                : "解封后，该设备可以重新接入目录并参与配对。"
              : "封禁会立即断开该设备的信令连接，并阻止其重新接入和发起配对。"}
          </p>
        </Dialog>
      )}
    </>
  );
}
