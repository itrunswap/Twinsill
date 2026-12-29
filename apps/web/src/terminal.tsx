import { lazy, Suspense, useEffect, useState, type ReactNode } from "react";
import { RemoteSession, shellRequest } from "./protocol";
import { errorText } from "./connection";
import { Loader } from "./ui";

export type TerminalProps = {
  name: string;
  theme?: ReactNode;
  remote?: RemoteSession;
  pending: boolean;
  status: string;
  connect: () => void;
  close: () => void;
};

// Keep the renderer and its stylesheet in a local, on-demand Vite chunk.
const TerminalView = lazy(() => import("./terminal-view"));
export function TerminalPanel(props: TerminalProps) {
  return (
    <Suspense fallback={<Loader label="正在加载终端" />}>
      <TerminalView {...props} />
    </Suspense>
  );
}

export function TerminalDrawer({
  desktop,
  credential,
  name,
  close,
}: {
  desktop: RemoteSession;
  credential: () => Uint8Array | undefined;
  name: string;
  close: () => void;
}) {
  const [remote, setRemote] = useState<RemoteSession>();
  const [revision, retry] = useState(0);
  const [pending, setPending] = useState(true);
  const [status, setStatus] = useState("");
  const [width, setWidth] = useState(() =>
    Math.max(460, Math.round(window.innerWidth * 0.47)),
  );

  useEffect(() => {
    const controller = new AbortController();
    const signal = controller.signal;
    let active: RemoteSession | undefined;
    const stop = () => {
      controller.abort();
      active?.close();
    };
    const finish = (reason: string) => {
      if (signal.aborted) return;
      setStatus(reason || "终端连接已结束。");
      setRemote(undefined);
      setPending(false);
    };
    async function open() {
      if (signal.aborted) return;
      const code = credential();
      if (!code) return finish("设备凭证已失效，请重新连接桌面。");
      try {
        const session = await RemoteSession.connect({
          ...shellRequest,
          device: desktop.device,
          accountSession: desktop.accountSession,
          expectedIdentity: desktop.verifiedIdentity,
          trust: async () => false,
          code,
          signal,
          desktop: () => {},
          status: (text) => {
            if (!signal.aborted) setStatus(text);
          },
          closed: finish,
        });
        if (signal.aborted) return session.close();
        active = session;
        setRemote(session);
        setPending(false);
      } catch (error) {
        finish(errorText(error));
      }
    }
    // StrictMode may immediately dispose a new drawer. Do not consume a
    // pairing attempt until the component has survived that first cleanup.
    queueMicrotask(() => void open());
    window.addEventListener("pagehide", stop);
    return () => {
      window.removeEventListener("pagehide", stop);
      stop();
    };
  }, [desktop, revision]);

  function resize(px: number) {
    setWidth(Math.min(window.innerWidth, Math.max(360, px)));
  }
  return (
    <aside
      className="terminal-drawer"
      aria-label="远端终端抽屉"
      style={{ width }}
    >
      <div
        className="terminal-grip"
        role="separator"
        tabIndex={0}
        aria-label="调整终端宽度"
        aria-orientation="vertical"
        aria-valuemin={360}
        aria-valuemax={window.innerWidth}
        aria-valuenow={Math.min(width, window.innerWidth)}
        onPointerDown={(e) => {
          e.preventDefault();
          e.currentTarget.setPointerCapture(e.pointerId);
        }}
        onPointerMove={(e) => {
          if (e.currentTarget.hasPointerCapture(e.pointerId))
            resize(window.innerWidth - e.clientX);
        }}
        onKeyDown={(e) => {
          if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return;
          e.preventDefault();
          resize(width + (e.key === "ArrowLeft" ? 32 : -32));
        }}
      />
      <TerminalPanel
        name={name}
        remote={remote}
        pending={pending}
        status={status}
        close={close}
        connect={() => {
          setPending(true);
          setStatus("");
          retry((n) => n + 1);
        }}
      />
    </aside>
  );
}
