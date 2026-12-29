import { useEffect, useReducer, useState } from "react";
import { errorMessage, request } from "./api.ts";
import { firstPage, queryString, updateList } from "./model.ts";

type Loader<T> = string | ((signal: AbortSignal) => Promise<T>);

export function useResource<T>(source: Loader<T>, pollMs = 0) {
  const [revision, refresh] = useReducer((value: number) => value + 1, 0);
  const [result, setResult] = useState<{ source: Loader<T>; data: T; updated: number }>();
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");
  useEffect(() => {
    const controller = new AbortController();
    const { signal } = controller;
    let timer: number | undefined;
    async function load() {
      if (!document.hidden || !pollMs || !timer) {
        setLoading(true);
        setError("");
        try {
          const data = await (typeof source === "string"
            ? request<T>(source, "GET", undefined, signal)
            : source(signal));
          if (!signal.aborted) setResult({ source, data, updated: Date.now() / 1000 });
        } catch (e) {
          if (!signal.aborted) setError(errorMessage(e));
        } finally {
          if (!signal.aborted) setLoading(false);
        }
      }
      if (pollMs && !signal.aborted) timer = window.setTimeout(load, pollMs);
    }
    void load();
    return () => {
      controller.abort();
      window.clearTimeout(timer);
    };
  }, [source, pollMs, revision]);
  return {
    data: result?.source === source ? result.data : undefined,
    updated: result?.updated,
    loading,
    error,
    refresh,
  };
}

export function useList<T extends { total: number }>(path: string) {
  const [state, change] = useReducer(updateList, firstPage);
  const resource = useResource<T>(path + queryString(state));
  const total = resource.data?.total;
  useEffect(() => {
    if (total === undefined) return;
    const last = Math.max(1, Math.ceil(total / state.size));
    if (state.page > last) change({ page: last });
  }, [total, state.size, state.page]);
  return { ...resource, state, change };
}

export function useTask() {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  async function run(action: () => Promise<void>) {
    setBusy(true);
    setError("");
    try {
      await action();
    } catch (e) {
      setError(errorMessage(e));
    } finally {
      setBusy(false);
    }
  }
  return { run, busy, error, clearError: () => setError("") };
}
