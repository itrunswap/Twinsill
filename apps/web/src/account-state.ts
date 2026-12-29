import { useCallback, useEffect, useRef, useState } from "react";
import {
  Api,
  ApiError,
  applyPush,
  message,
  watchUser,
  type Config,
  type Device,
  type Snapshot,
  type User,
} from "./api";
import { unwrapAvk, type Avk } from "./vault-crypto";
import { go } from "./navigation";

export function useAccount() {
  const [api] = useState(() => new Api());
  const [config, setConfig] = useState<Config>();
  const [ready, setReady] = useState(false);
  const [failure, setFailure] = useState("");
  const [live, setLive] = useState(false);
  const [account, setAccount] = useState<Snapshot>();
  const [avk, setKey] = useState<Avk>();
  const [banned, setBanned] = useState(false);
  const [notice, notify] = useState("");
  const current = useRef<string | undefined>(undefined);
  const vault = useRef<Avk | undefined>(undefined);
  const revision = useRef(0);
  const key = useCallback((next?: Avk) => {
    if (vault.current !== next) vault.current?.fill(0);
    vault.current = next;
    setKey(next);
  }, []);
  const accept = useCallback(
    (user?: User, avk?: Avk) => {
      revision.current++;
      current.current = user?.id;
      key(avk);
      setAccount(user ? { user, devices: [] } : undefined);
      setLive(false);
      notify("");
    },
    [key],
  );

  const exit = useCallback(
    (ban = false) => {
      if (!current.current) return;
      accept();
      setBanned(ban);
      go("/login", true);
    },
    [accept],
  );

  useEffect(() => {
    let ignore = false;
    api.onExpired = () => exit();
    api.onAccountChange = (user) => {
      if (current.current && current.current !== user.id) {
        exit();
        throw new Error("当前账号已切换，请重新登录。");
      }
    };
    async function init() {
      try {
        const config = await api.publicRequest<Config>("/auth/config");
        if (ignore) return;
        setConfig(config);
        try {
          const user = await api.request<User>("/user/me");
          if (!ignore) accept(user);
        } catch (error) {
          if (!(error instanceof ApiError && [401, 403].includes(error.status)))
            throw error;
        }
        if (!ignore) setReady(true);
      } catch (error) {
        if (!ignore) setFailure(message(error));
      }
    }
    void init();
    const lock = () => key();
    window.addEventListener("pagehide", lock);
    return () => {
      ignore = true;
      window.removeEventListener("pagehide", lock);
      vault.current?.fill(0);
    };
  }, [api, accept, exit, key]);

  const reload = useCallback(async () => {
    const owner = current.current;
    if (!owner) return;
    const seq = ++revision.current;
    const { devices } = await api.request<{ devices: Device[] }>(
      "/user/devices",
    );
    if (owner !== current.current || seq !== revision.current) return;
    setAccount(
      (data) =>
        data && {
          devices,
          user: { ...data.user, bound_devices: devices.length },
        },
    );
  }, [api]);
  const id = account?.user.id;
  useEffect(() => {
    if (!id) return;
    let stopped = false;
    const again = () =>
      void reload().catch((error) => {
        if (!stopped) notify(message(error));
      });
    const check = async () => {
      const user = await api.request<User>("/user/me");
      if (stopped) return;
      if (user.id !== id) {
        exit();
        return;
      }
      setAccount((data) => data && { ...data, user });
      again();
    };
    again();
    const stop = watchUser(
      (event) => {
        if (event.type === "device_binding_changed") {
          again();
          return;
        }
        if (event.type === "account_updated" && event.status === "banned") {
          exit(true);
          return;
        }
        setAccount((data) => data && applyPush(data, event));
      },
      (connected) => {
        setLive(connected);
        if (connected) again();
      },
      check,
    );
    const visible = () => {
      if (!document.hidden) void check().catch(() => setLive(false));
    };
    document.addEventListener("visibilitychange", visible);
    return () => {
      stopped = true;
      stop();
      document.removeEventListener("visibilitychange", visible);
    };
  }, [api, id, exit, reload]);

  useEffect(() => {
    if (!notice) return;
    const timer = setTimeout(() => notify(""), 5000);
    return () => clearTimeout(timer);
  }, [notice]);

  async function unlock(password: string) {
    if (!account) throw new Error("请先登录。");
    const wrapped = await api.recoverVault(account.user, password);
    const avk = await unwrapAvk(wrapped, password);
    if (current.current !== id) {
      avk.fill(0);
      throw new Error("登录已失效。");
    }
    key(avk);
    return avk;
  }
  async function logout() {
    try {
      await api.request("/auth/logout", "POST", {});
      exit();
    } catch (error) {
      notify(message(error));
    }
  }
  return {
    api,
    ready,
    config,
    failure,
    live,
    user: account?.user,
    devices: account?.devices ?? [],
    avk,
    accept,
    unlock,
    logout,
    reload,
    notice,
    notify,
    banned,
    dismissBan: () => setBanned(false),
  };
}

export type Account = ReturnType<typeof useAccount>;
export type SignedIn = Account & { user: User };
