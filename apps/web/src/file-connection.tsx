import { useEffect, useRef, useState } from "react";
import { FileContent, fileIntent, type FileIntent } from "./files";
import { Capability, RemoteSession, type ResumeGrant } from "./protocol";

export type FileKind = "browse" | "deliver";

export function FileFields({
  kind,
  write,
  setWrite,
  choose,
  disabled,
}: {
  kind: FileKind;
  write: boolean;
  setWrite: (write: boolean) => void;
  choose: (files: File[]) => void;
  disabled: boolean;
}) {
  if (kind === "browse")
    return (
      <label className="check">
        <input
          type="checkbox"
          checked={write}
          disabled={disabled}
          onChange={(e) => setWrite(e.currentTarget.checked)}
        />
        申请读写权限（默认只读，写入授权含上传、改名和删除）
      </label>
    );
  return (
    <label>
      本次发送的文件（最多 32 个）
      <input
        type="file"
        multiple
        required
        disabled={disabled}
        onChange={(e) => choose(Array.from(e.currentTarget.files ?? []))}
      />
    </label>
  );
}

export function fileError(error: unknown) {
  if (
    typeof error === "string" &&
    error.startsWith("peer identity did not match")
  )
    return "设备身份已变化，已停止文件连接。";
  if (error === "pairing rejected") return "连接密码验证失败，请重新连接。";
  if (error instanceof Error && /[\u4e00-\u9fff]/u.test(error.message))
    return error.message;
  return "文件连接没有成功，请检查网络和对方的文件访问设置。";
}

export function FileView({
  standalone = false,
  session,
  intent,
  cancels,
  cancel,
}: {
  session: RemoteSession;
  intent: FileIntent;
  standalone?: boolean;
  cancels: Set<number>;
  cancel: () => void;
}) {
  return (
    <section className="file-view">
      <div className="session-heading">
        <h2>
          {session.device} ·{" "}
          {intent.purpose.kind === "deliver"
            ? "发送文件"
            : session.capabilities & Capability.FileWrite
              ? "文件管理 · 读写"
              : "文件管理 · 只读"}
        </h2>
        <button className="end" type="button" onClick={cancel}>
          结束文件连接
        </button>
      </div>
      {Boolean(intent.capabilities & Capability.FileWrite) &&
        !(session.capabilities & Capability.FileWrite) && (
          <p role="status">对方只允许浏览和下载文件。</p>
        )}
      <FileContent
        standalone={standalone}
        session={session}
        pendingCancels={cancels}
        batch={intent.batch}
      />
    </section>
  );
}

type FileOwner = {
  abort: AbortController;
  intent: FileIntent;
  cancels: Set<number>;
  session?: RemoteSession;
};

// A companion must authenticate the already verified desktop identity. Its
// resume token, cancel ledger and signed manifest never belong to the video
// session or to the other companion.
function Companion({
  kind,
  desktop,
  credential,
}: {
  kind: FileKind;
  desktop: RemoteSession;
  credential: () => Uint8Array | undefined;
}) {
  const [write, setWrite] = useState(false);
  const [files, setFiles] = useState<File[]>([]);
  const [pending, setPending] = useState(false);
  const [session, setSession] = useState<RemoteSession>();
  const [status, setStatus] = useState("");
  const [revision, setRevision] = useState(0);
  const owner = useRef<FileOwner | undefined>(undefined);
  const active = useRef(true);
  function reset(message: string) {
    const previous = owner.current;
    owner.current = undefined;
    previous?.abort.abort();
    previous?.session?.close();
    setSession(undefined);
    setFiles([]);
    setWrite(false);
    setRevision((v) => v + 1);
    setPending(false);
    setStatus(message);
  }
  useEffect(() => {
    active.current = true;
    const suspend = () => owner.current?.session?.setForeground(false);
    const resume = () =>
      owner.current?.session?.setForeground(!document.hidden);
    const visibility = () => (document.hidden ? suspend() : resume());
    const leave = () => reset("");
    window.addEventListener("pagehide", leave);
    window.addEventListener("nexdesk:suspend", suspend);
    window.addEventListener("nexdesk:resume", resume);
    document.addEventListener("visibilitychange", visibility);
    return () => {
      active.current = false;
      window.removeEventListener("pagehide", leave);
      window.removeEventListener("nexdesk:suspend", suspend);
      window.removeEventListener("nexdesk:resume", resume);
      document.removeEventListener("visibilitychange", visibility);
      const previous = owner.current;
      owner.current = undefined;
      previous?.abort.abort();
      previous?.session?.close();
    };
  }, []);
  async function open(current: FileOwner, resume?: ResumeGrant) {
    if (!active.current || owner.current !== current) return;
    const code = credential();
    if (!code) {
      reset("请重新连接设备。");
      return;
    }
    setSession(undefined);
    setPending(true);
    setStatus(resume ? "正在恢复原文件连接…" : "正在申请文件权限…");
    const { purpose, capabilities } = current.intent;
    try {
      const remote = await RemoteSession.connect({
        device: desktop.device,
        accountSession: desktop.accountSession,
        expectedIdentity: desktop.verifiedIdentity,
        purpose,
        capabilities: resume?.capabilities ?? capabilities,
        input: false,
        code,
        signal: current.abort.signal,
        resume,
        trust: async () => false,
        status: (message) => {
          if (owner.current === current) setStatus(message);
        },
        desktop: () => {},
        closed: (reason, token) => {
          if (owner.current !== current) return;
          current.session = undefined;
          if (
            token &&
            !document.hidden &&
            navigator.onLine &&
            !current.intent.batch?.stopped
          )
            void open(current, token);
          else reset(reason || "文件连接已结束。");
        },
      });
      if (owner.current !== current) {
        remote.close();
        return;
      }
      current.session = remote;
      remote.setForeground(!document.hidden);
      setSession(remote);
      setPending(false);
      setStatus("");
    } catch (error) {
      if (owner.current === current) reset(fileError(error));
    }
  }
  const current = owner.current;
  if (session && current)
    return (
      <FileView
        session={session}
        intent={current.intent}
        cancels={current.cancels}
        cancel={() => reset("文件连接已结束。")}
      />
    );
  return (
    <form
      className="bar file-request"
      onSubmit={(event) => {
        event.preventDefault();
        if (owner.current) return;
        try {
          const intent = fileIntent(kind, files, write);
          const current = {
            intent,
            abort: new AbortController(),
            cancels: new Set<number>(),
          };
          owner.current = current;
          void open(current);
        } catch (error) {
          setStatus(fileError(error));
        }
      }}
    >
      <FileFields
        kind={kind}
        key={revision}
        write={write}
        setWrite={setWrite}
        choose={setFiles}
        disabled={pending}
      />
      {pending ? (
        <button type="button" onClick={() => reset("已取消本次文件请求。")}>
          取消请求
        </button>
      ) : (
        <button className="primary" type="submit">
          {kind === "browse" ? "浏览对方文件" : "发送文件"}
        </button>
      )}
      {status && <output role="status">{status}</output>}
    </form>
  );
}

export function FileTools({
  desktop,
  credential,
}: {
  desktop: RemoteSession;
  credential: () => Uint8Array | undefined;
}) {
  const [kind, setKind] = useState<FileKind>("deliver");
  return (
    <section className="settings">
      <div className="bar">
        <button
          type="button"
          aria-pressed={kind === "deliver"}
          onClick={() => setKind("deliver")}
        >
          发送文件
        </button>
        <button
          type="button"
          aria-pressed={kind === "browse"}
          onClick={() => setKind("browse")}
        >
          浏览对方文件
        </button>
      </div>
      {(["deliver", "browse"] as const).map((which) => (
        <div key={which} hidden={which !== kind}>
          <Companion kind={which} desktop={desktop} credential={credential} />
        </div>
      ))}
    </section>
  );
}
