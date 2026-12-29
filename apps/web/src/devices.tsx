import { useEffect, useRef, useState } from "react";
import {
  ArrowRight,
  ChevronRight,
  Cloud,
  FileUp,
  Maximize,
  Monitor,
  Pencil,
  Play,
  RefreshCw,
  ScanLine,
  Search,
  Square,
  Terminal,
  Trash2,
  Unlink,
  Vault,
} from "lucide-react";
import { message, type Device } from "./api";
import type { SignedIn } from "./account-state";
import type { Connection } from "./connection";
import { QuickConnect } from "./quick-connect";
import {
  CopyId,
  deviceName,
  dateTime,
  formatId,
  Modal,
  SystemIcon,
  plan,
  quota,
} from "./ui";
import { go } from "./navigation";
import { previewQuality } from "./video-quality";
import type { RemoteSession } from "./protocol";

type Props = { account: SignedIn; connection: Connection };
function EditDevice({
  device: d,
  account,
  close,
  remove,
}: {
  device: Device;
  account: SignedIn;
  close: () => void;
  remove: boolean;
}) {
  const [busy, set] = useState(false);
  const [error, fail] = useState("");
  async function submit(fields: FormData) {
    set(true);
    fail("");
    try {
      const change = {
        alias: String(fields.get("alias")).trim(),
        group_name: String(fields.get("group")).trim() || "默认分组",
      };
      await account.api.request(
        "/user/devices/" + d.device_id,
        remove ? "DELETE" : "PATCH",
        remove ? undefined : change,
      );
      await account.reload();
      close();
      account.notify(remove ? "设备已解绑。" : "设备信息已更新。");
    } catch (error) {
      fail(message(error));
    } finally {
      set(false);
    }
  }
  return (
    <Modal title={remove ? "确认解绑设备" : "编辑设备信息"} close={close}>
      <form
        className="stack"
        onSubmit={(e) => {
          e.preventDefault();
          if (!busy) void submit(new FormData(e.currentTarget));
        }}
      >
        <div className="inset">
          {deviceName(d)} · {formatId(d.device_id)}
        </div>
        {remove ? (
          <p>
            解绑后将移除这台设备和对应的云金库密码。再次绑定需要在主机端确认。
          </p>
        ) : (
          <>
            <label className="field">
              备注名
              <input
                name="alias"
                defaultValue={d.alias}
                maxLength={40}
                placeholder={d.hostname || "设备名称"}
              />
            </label>
            <label className="field">
              分组
              <input
                name="group"
                list="groups"
                defaultValue={d.group_name}
                placeholder="默认分组"
                maxLength={40}
              />
            </label>
            <datalist id="groups">
              {[...new Set(account.devices.map((d) => d.group_name))].map(
                (name) => (
                  <option key={name}>{name}</option>
                ),
              )}
            </datalist>
          </>
        )}
        {error && <div role="alert">{error}</div>}
        <div className="actions">
          <button type="button" onClick={close}>
            取消
          </button>
          <button className={remove ? "danger" : "primary"} disabled={busy}>
            {remove ? (
              <>
                <Unlink />
                确认解绑
              </>
            ) : (
              "保存更改"
            )}
          </button>
        </div>
      </form>
    </Modal>
  );
}

function Online({ device: d }: { device: Device }) {
  return (
    <span
      className={"presence " + (d.online && !d.revoked ? "up" : "")}
      title={
        d.last_seen_at ? "上次在线 " + dateTime(d.last_seen_at) : undefined
      }
    >
      <i className={"dot " + (d.online && !d.revoked ? "online" : "")} />
      {d.revoked ? "已停用" : d.online ? "在线" : "离线"}
    </span>
  );
}

function Identity({ device: d }: { device: Device }) {
  return (
    <div className="device-id">
      <SystemIcon os={d.os_family} />
      <div>
        <h3 title={d.hostname}>{deviceName(d)}</h3>
        <CopyId id={d.device_id} />
      </div>
    </div>
  );
}
export function Devices({ account, connection }: Props) {
  const [query, search] = useState("");
  const [filter, select] = useState("all");
  const [edit, set] = useState<{ device: Device; remove: boolean }>();
  const { user, devices } = account;
  function clearFilters() {
    search("");
    select("all");
  }
  const filters = [
    ["all", "全部"],
    ["online", "在线"],
    ...[...new Set(devices.map((d) => d.group_name).filter(Boolean))].map(
      (name) => ["group:" + name, name],
    ),
  ];
  const current = filters.some(([value]) => value === filter) ? filter : "all";
  const matches = (d: Device, choice: string) =>
    choice === "all" ||
    (choice === "online"
      ? d.online && !d.revoked
      : "group:" + d.group_name === choice);
  const visible = devices.filter(
    (d) =>
      matches(d, current) &&
      [
        d.alias,
        d.hostname,
        d.device_id,
        formatId(d.device_id),
        d.group_name,
      ].some((value) =>
        value.toLowerCase().includes(query.trim().toLowerCase()),
      ),
  );
  return (
    <>
      <QuickConnect compact connection={connection} />
      <div className="spread section-title">
        <div className="row">
          <h2>设备列表</h2>
          <span className="muted">
            {user.bound_devices} / {quota(user)}
          </span>
          <span className="badge">{plan(user)}</span>
        </div>
        <div className="row">
          <label className="search">
            <Search />
            <input
              type="search"
              placeholder="搜索名称或识别码"
              aria-label="搜索设备"
              value={query}
              onChange={(e) => search(e.target.value)}
            />
          </label>
          <button
            className="square"
            title="刷新设备"
            aria-label="刷新设备"
            onClick={() =>
              void account
                .reload()
                .catch((error) => account.notify(message(error)))
            }
          >
            <RefreshCw />
          </button>
        </div>
      </div>
      <div className="filters">
        {filters.map(([value = "", label]) => (
          <button
            key={value}
            aria-pressed={current === value}
            onClick={() => select(value)}
          >
            {label}{" "}
            <span>{devices.filter((d) => matches(d, value)).length}</span>
          </button>
        ))}
      </div>
      <div className="devices">
        {visible.map((d) => (
          <article className="card device" key={d.device_id}>
            <div className="spread">
              <Identity device={d} />
              <Online device={d} />
            </div>
            <div className="device-meta">
              <span>
                {d.os_family || "未知系统"} {d.os_version}
              </span>
              <span>{d.app_version ? "v" + d.app_version : "版本未知"}</span>
              <span title="中继节点">
                <Cloud />
                {d.relay_node || "自动节点"}
              </span>
            </div>
            <div className="spread detail">
              <div className="row">
                <span className="tag">{d.group_name || "未分组"}</span>
                {d.has_vault && (
                  <span
                    className="vault-tag"
                    title={account.avk ? "已解锁" : "请到我的账号解锁"}
                  >
                    <Vault />
                    加密金库
                  </span>
                )}
              </div>
              {!d.online && d.last_seen_at && (
                <small>{dateTime(d.last_seen_at)}</small>
              )}
            </div>
            <div className="device-actions">
              <button
                className="primary"
                disabled={!d.online || d.revoked}
                onClick={() =>
                  void connection.request({
                    device: d.device_id,
                    bound: d,
                    kind: "desktop",
                  })
                }
              >
                <Monitor />
                {connection.permissions.input ? "远程控制" : "仅观看"}
              </button>
              <button
                disabled={!d.online || d.revoked}
                onClick={() =>
                  void connection.request({
                    device: d.device_id,
                    bound: d,
                    kind: "browse",
                  })
                }
              >
                <FileUp />
                文件传输
              </button>
              <button
                className="square"
                title="远程终端"
                aria-label="远程终端"
                disabled={!d.online || d.revoked}
                onClick={() =>
                  void connection.request({
                    device: d.device_id,
                    bound: d,
                    kind: "shell",
                  })
                }
              >
                <Terminal />
              </button>
              <button
                className="square"
                title="修改备注和分组"
                aria-label="编辑设备"
                onClick={() => set({ device: d, remove: false })}
              >
                <Pencil />
              </button>
              <button
                className="plain square end"
                title="解绑"
                aria-label="解绑"
                onClick={() => set({ device: d, remove: true })}
              >
                <Trash2 />
              </button>
            </div>
          </article>
        ))}
      </div>
      {visible.length === 0 && (
        <div className="card placeholder">
          <div className="empty-icon">
            <Monitor />
          </div>
          <h2>{devices.length ? "没有匹配的设备" : "还没有绑定设备"}</h2>
          <p>
            {devices.length
              ? "可以切换分组或更换搜索关键词。"
              : "在电脑端登录邻窗并绑定设备，设备就会显示在这里。"}
          </p>
          <button
            onClick={() => (devices.length ? clearFilters() : go("/quick"))}
          >
            {devices.length ? "清空筛选" : "使用识别码快连"}
            <ArrowRight />
          </button>
        </div>
      )}
      <div className="mobile-only mobile-extra">
        <button onClick={() => go("/wall")}>
          <Monitor />
          屏幕墙
          <ChevronRight />
        </button>
        <button onClick={() => go("/approve")}>
          <ScanLine />
          扫码或输入授权码
        </button>
      </div>
      {edit && (
        <EditDevice account={account} {...edit} close={() => set(undefined)} />
      )}
    </>
  );
}

function Video({ session }: { session: RemoteSession }) {
  const ref = useRef<HTMLVideoElement>(null);
  useEffect(() => {
    const video = ref.current!;
    video.srcObject = session.stream;
    const detach = previewQuality(session);
    return () => {
      detach();
      video.srcObject = null;
    };
  }, [session]);
  return <video muted playsInline autoPlay ref={ref} />;
}

export function Wall({ account, connection }: Props) {
  const online = account.devices.filter((d) => d.online && !d.revoked);
  const [selected, set] = useState<string[]>([]);
  const [group, filter] = useState(false);
  const visible = online.filter(
    (d) => !group || selected.includes(d.device_id),
  );
  const active = connection.session?.remote;
  const hidden = Boolean(
    (active || connection.connecting) &&
      !visible.some((d) => d.device_id === connection.device),
  );
  useEffect(() => {
    if (hidden) connection.cancel();
  }, [hidden]);
  return (
    <>
      <div className="spread wall-tools">
        <p>
          <i className="dot online" /> {online.length} 台在线 ·
          按需开启一路只读预览
        </p>
        <div className="row">
          <button
            onClick={() => {
              filter(false);
              set([]);
            }}
          >
            清空选择
          </button>
          <button
            className="primary"
            disabled={!selected.length && !group}
            onClick={() => filter(!group)}
          >
            {group ? "显示全部" : "仅看已选 (" + selected.length + ")"}
          </button>
        </div>
      </div>
      <div className="devices wall">
        {visible.map((d) => {
          const busy =
            connection.connecting && connection.device === d.device_id;
          const preview = active?.device === d.device_id;
          return (
            <article key={d.device_id} className="card device">
              <div className="spread">
                <label className="row">
                  <input
                    type="checkbox"
                    checked={selected.includes(d.device_id)}
                    onChange={(e) =>
                      set(
                        e.target.checked
                          ? [...selected, d.device_id]
                          : selected.filter((id) => id !== d.device_id),
                      )
                    }
                  />
                  {deviceName(d)}
                </label>
                <Online device={d} />
              </div>
              <div className="preview">
                {preview ? (
                  <Video session={active} />
                ) : busy ? (
                  connection.status
                ) : (
                  <>
                    <SystemIcon os={d.os_family} />
                    <span>
                      {d.os_family} · {d.app_version || "版本未知"}
                    </span>
                  </>
                )}
              </div>
              <div className="row">
                <button
                  onClick={() =>
                    preview || busy
                      ? connection.cancel()
                      : void connection.request({
                          bound: d,
                          device: d.device_id,
                          kind: "preview",
                        })
                  }
                >
                  {preview || busy ? (
                    <>
                      <Square />
                      停止预览
                    </>
                  ) : (
                    <>
                      <Play />
                      只读预览
                    </>
                  )}
                </button>
                <button
                  className="primary"
                  onClick={() => {
                    void connection.request({
                      bound: d,
                      device: d.device_id,
                      kind: "desktop",
                    });
                  }}
                >
                  <Maximize />
                  全屏远控
                </button>
              </div>
            </article>
          );
        })}
      </div>
      {!visible.length && (
        <div className="placeholder card">
          <div className="empty-icon">
            <Monitor />
          </div>
          <h2>暂无在线设备</h2>
          <p>设备上线后会自动显示在屏幕墙。</p>
        </div>
      )}
      {!connection.connecting && connection.status && (
        <p role="status">{connection.status}</p>
      )}
    </>
  );
}
