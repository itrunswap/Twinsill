import { useState } from "react";
import {
  ArrowRight,
  ArrowRightLeft,
  FolderOpen,
  Monitor,
  Send,
  ShieldCheck,
  Terminal,
  Zap,
} from "lucide-react";
import type { Connection } from "./connection";
import type { Device } from "./api";
import { Queue } from "./file-queue";
import { FileFields, FileView } from "./file-connection";
import { Password, deviceName, formatId, Loader } from "./ui";

type Kind = "desktop" | "browse" | "deliver" | "shell";
const choices = [
  ["desktop", "远程桌面", Monitor],
  ["shell", "远程终端", Terminal],
  ["browse", "浏览文件", FolderOpen],
  ["deliver", "投送文件", Send],
] as const;

export function QuickConnect({
  connection,
  compact = false,
  devices,
  device = "",
}: {
  connection: Connection;
  compact?: boolean;
  devices?: Device[];
  device?: string;
}) {
  const [kind, select] = useState<Kind>(devices ? "browse" : "desktop");
  const [selected, choose] = useState("");
  const [manual, edit] = useState(device);
  const [files, setFiles] = useState<File[]>([]);
  const [write, setWrite] = useState(false);
  const chosen = devices?.find(
    (d) => d.device_id === selected && d.online && !d.revoked,
  );
  const id = chosen?.device_id ?? manual;
  const ready = kind !== "deliver" || (files.length > 0 && files.length <= 32);
  return (
    <form
      className={compact ? "quick card" : "stack connect-form"}
      onSubmit={(e) => {
        e.preventDefault();
        const fields = new FormData(e.currentTarget);
        void connection.request(
          { device: id, kind, files, write, bound: chosen },
          chosen ? undefined : String(fields.get("password")),
        );
        const secret = e.currentTarget.elements.namedItem("password");
        if (secret instanceof HTMLInputElement) secret.value = "";
      }}
    >
      {compact && (
        <div className="spread">
          <h2>
            <Zap />
            快速协助
          </h2>
          {kind === "desktop" && (
            <button
              type="button"
              className="plain link-btn"
              onClick={() => connection.edit(id)}
            >
              <ShieldCheck />
              连接权限
            </button>
          )}
        </div>
      )}
      <div className={compact ? "quick-fields" : "stack"}>
        {devices && (
          <label className="field">
            选择在线设备
            <select
              value={chosen?.device_id ?? ""}
              onChange={(e) => choose(e.target.value)}
            >
              <option value="">输入设备识别码直连</option>
              {devices
                .filter((d) => d.online && !d.revoked)
                .map((d) => (
                  <option key={d.device_id} value={d.device_id}>
                    {deviceName(d)} · {formatId(d.device_id)}
                  </option>
                ))}
            </select>
          </label>
        )}
        {!chosen && (
          <>
            <label className="field">
              设备识别码
              <input
                name="device"
                required
                inputMode="numeric"
                autoComplete="off"
                pattern="[0-9]{9}"
                value={manual}
                onChange={(e) =>
                  edit(e.target.value.replace(/\D/gu, "").slice(0, 9))
                }
                placeholder="输入 9 位识别码"
              />
            </label>
            <Password label="设备连接密码" device />
          </>
        )}
        {compact ? (
          <label className="field">
            连接方式
            <select
              value={kind}
              onChange={(e) => select(e.target.value as Kind)}
            >
              {choices.map(([key, name]) => (
                <option value={key} key={key}>
                  {name}
                </option>
              ))}
            </select>
          </label>
        ) : (
          <div className="segmented">
            {choices.map(
              ([key, name, Icon]) =>
                (!devices || key === "browse" || key === "deliver") && (
                  <button
                    key={key}
                    type="button"
                    aria-pressed={kind === key}
                    onClick={() => select(key)}
                  >
                    <Icon />
                    {name}
                  </button>
                ),
            )}
          </div>
        )}
        {compact && (
          <button
            className="primary"
            disabled={!ready || connection.connecting}
          >
            发起连接
            <ArrowRight />
          </button>
        )}
      </div>
      {kind === "shell" && (
        <p className="shell-consent">
          仅申请终端权限，每次连接都需要被控端单独批准。
        </p>
      )}
      {kind === "browse" && (
        <FileFields
          kind={kind}
          write={write}
          setWrite={setWrite}
          choose={setFiles}
          disabled={false}
        />
      )}
      {kind === "deliver" && (
        <div className="delivery-list">
          <h3>本地待发送 · {files.length} / 32</h3>
          <Queue files={files} choose={setFiles} />
          {files.length > 32 && (
            <div role="alert">每次最多投送 32 个文件。</div>
          )}
        </div>
      )}
      {!compact && (
        <>
          {kind === "desktop" && (
            <button
              type="button"
              className="plain link-btn"
              onClick={() => connection.edit(id)}
            >
              <ShieldCheck />
              {connection.permissions.input ? "键鼠控制" : "仅观看"} · 连接权限
            </button>
          )}
          <button
            className="primary wide"
            disabled={!ready || connection.connecting}
          >
            {kind === "deliver"
              ? "投送文件"
              : kind === "browse"
                ? "连接文件中心"
                : kind === "shell"
                  ? "连接远程终端"
                  : connection.permissions.input
                    ? "远程控制"
                    : "仅观看"}
            <ArrowRight />
          </button>
        </>
      )}
    </form>
  );
}

export function FilesPage({
  connection,
  devices,
}: {
  connection: Connection;
  devices: Device[];
}) {
  const { session, connecting, status, cancel } = connection;
  return (
    <div className="files-center">
      {session?.intent ? (
        <FileView
          session={session.remote}
          intent={session.intent}
          cancels={session.pendingCancels}
          cancel={cancel}
          standalone
        />
      ) : connecting ? (
        <div className="card stack">
          <Loader label={status} />
          <button onClick={cancel}>取消连接</button>
        </div>
      ) : (
        <>
          <div className="card file-target">
            <h2>
              <ArrowRightLeft />
              连接设备
            </h2>
            <QuickConnect connection={connection} devices={devices} />
            {status && <p role="status">{status}</p>}
          </div>
          <div className="card placeholder">
            <div className="empty-icon">
              <FolderOpen />
            </div>
            <h2>远端共享目录</h2>
            <p>连接后可浏览和下载文件。上传与新建文件夹需申请读写权限。</p>
            <p>仅需发送时，可直接投送至对方的接收文件夹。</p>
          </div>
        </>
      )}
    </div>
  );
}
