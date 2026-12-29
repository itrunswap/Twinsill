import { File, Folder as FolderIcon, FolderPlus, Upload } from "lucide-react";
import { Queue, sizeLabel } from "./file-queue";
import { useCallback, useEffect, useRef, useState } from "react";
import type { ChangeEvent, DragEvent } from "react";
import { embeddedClient, saveOnDevice } from "./mobile-save";
import {
  browserCore,
  Capability,
  type Purpose,
  type RemoteSession,
} from "./protocol";

type Stamp = { size: number; sha256: number[] };
type Entry = { name: string; kind: "directory" | "file"; size: number };
type Page = { entries: Entry[]; next: string | null; omitted?: number };
type SaveTarget = FileSystemFileHandle | (() => Promise<FileSystemFileHandle>);
type Destination =
  | { state: "writing"; offset: number }
  | { state: "complete"; name: string | null };
type Folder = FileSystemDirectoryHandle & {
  values(): AsyncIterableIterator<
    FileSystemDirectoryHandle | FileSystemFileHandle
  >;
};
type PickerWindow = Window & {
  showDirectoryPicker?: (options: {
    mode: "read" | "readwrite";
  }) => Promise<Folder>;
  showSaveFilePicker?: (options: {
    suggestedName: string;
  }) => Promise<FileSystemFileHandle>;
};

const pickers = window as PickerWindow;
const block = 12 * 1024;
const blocksInFlight = 8;
const blobLimit = 64 * 1024 * 1024;
const streamLimit = 512 * 1024 * 1024 * 1024;
const itemLimit = 4096;
let serial = 0;

function permittedName(name: string): string {
  if (
    !name ||
    name === "." ||
    name === ".." ||
    new TextEncoder().encode(name).length > 255 ||
    /[ .]$/u.test(name) ||
    /[<>:"/\\|?*\u0000-\u001f\u007f\u202a-\u202e\u2066-\u2069]/u.test(name)
  )
    throw new Error("文件名不适用于远端文件协议。");
  return name;
}

async function makeDirectory(
  session: RemoteSession,
  parent: string[],
  name: string,
  signal: AbortSignal,
) {
  const { value } = await session.files.request<{ name: string | null }>(
    {
      kind: "directory",
      id: ++serial,
      path: [...parent, name],
      conflict: "keep_both",
    },
    undefined,
    signal,
  );
  if (!value.name) throw new Error("远端目录未创建。");
  return [...parent, permittedName(value.name)];
}
async function uploadFolder(
  session: RemoteSession,
  pendingCancels: Set<number>,
  initial: Folder,
  destination: string[],
  signal: AbortSignal,
  saved: () => void,
  report: (name: string, done: number, total: number) => void,
) {
  let items = 0;
  async function visit(folder: Folder, parent: string[]) {
    signal.throwIfAborted();
    if (++items > itemLimit || parent.length >= 32)
      throw new Error("目录深度或文件数超过单次传输上限。");
    const name = permittedName(folder.name);
    const path = await makeDirectory(session, parent, name, signal);
    for await (const entry of folder.values()) {
      signal.throwIfAborted();
      if (entry.kind === "directory") {
        await visit(entry as Folder, path);
      } else {
        if (++items > itemLimit)
          throw new Error("目录文件数超过单次传输上限。");
        const file = await (entry as FileSystemFileHandle).getFile();
        await pushFile(
          session,
          pendingCancels,
          [...path, permittedName(entry.name)],
          file,
          signal,
          (done) => report(file.name, done, file.size),
        );
        saved();
      }
    }
  }
  await visit(initial, destination);
}

// File System Access handles use "open or create", not exclusive creation.
// An earlier directory listing cannot protect against a new local file, or
// the filesystem treating two Unicode spellings as the same name. Probe at
// the moment of creation and stop on a collision instead of opening it.
async function requireUnusedName(
  parent: FileSystemDirectoryHandle,
  name: string,
  signal: AbortSignal,
) {
  signal.throwIfAborted();
  try {
    await parent.getFileHandle(name, { create: false });
  } catch (error) {
    signal.throwIfAborted();
    if (error instanceof DOMException && error.name === "NotFoundError") return;
    // getFileHandle also rejects a directory with the requested name.
    if (!(error instanceof DOMException && error.name === "TypeMismatchError"))
      throw error;
  }
  throw new Error("保存位置已出现同名项目，已停止下载，请重新选择目录。");
}

const localNameKey = (name: string) => name.normalize("NFC").toLowerCase();

async function downloadFolder(
  session: RemoteSession,
  source: string[],
  selected: Folder,
  signal: AbortSignal,
  report: (name: string, done: number, total: number) => void,
) {
  const result = { savedFiles: 0, createdDirs: 0, omitted: 0, canceled: false };
  signal.throwIfAborted();
  const occupied = new Set<string>();
  for await (const child of selected.values()) {
    signal.throwIfAborted();
    occupied.add(localNameKey(child.name));
    if (occupied.size >= 100_000) throw new Error("请选择项目较少的保存目录。");
  }
  const name = distinctName(permittedName(source.at(-1) ?? ""), occupied);
  await requireUnusedName(selected, name, signal);
  signal.throwIfAborted();
  const root = await selected.getDirectoryHandle(name, { create: true });
  result.createdDirs++;
  let items = 0;
  async function visit(path: string[], folder: FileSystemDirectoryHandle) {
    if (++items > itemLimit || path.length > 32)
      throw new Error("目录深度或文件数超过单次传输上限。");
    let after: string | null = null;
    const occupied = new Set<string>();
    do {
      signal.throwIfAborted();
      const response: { value: { page: Page } } = await session.files.request(
        {
          kind: "list",
          path,
          after,
        },
        undefined,
        signal,
      );
      const { entries, next } = response.value.page;
      signal.throwIfAborted();
      result.omitted += response.value.page.omitted ?? 0;
      for (const entry of entries) {
        signal.throwIfAborted();
        const name = permittedName(entry.name);
        const localName = distinctName(name, occupied);
        const nextPath = [...path, name];
        if (entry.kind === "directory") {
          await requireUnusedName(folder, localName, signal);
          signal.throwIfAborted();
          const child = await folder.getDirectoryHandle(localName, {
            create: true,
          });
          result.createdDirs++;
          await visit(nextPath, child);
        } else {
          if (++items > itemLimit)
            throw new Error("目录文件数超过单次传输上限。");
          signal.throwIfAborted();
          let opened = false;
          try {
            const outcome = await pullFile(
              session,
              nextPath,
              async () => {
                await requireUnusedName(folder, localName, signal);
                signal.throwIfAborted();
                const file = await folder.getFileHandle(localName, {
                  create: true,
                });
                // The API has no create-new flag. Never truncate an existing
                // nonempty file if another writer won the race after the probe.
                if ((await file.getFile()).size !== 0)
                  throw new Error("同名文件已有内容，已停止下载。");
                opened = true;
                return file;
              },
              signal,
              (done, total) => report(name, done, total),
            );
            if (outcome.kind === "saved") result.savedFiles++;
          } catch (error) {
            // create:true can also return an existing file. Never remove it
            // based on an abort, which could discard another writer's data.
            if (opened) {
              throw new Error(
                `已保存 ${result.savedFiles} 个文件。${announceError(error)} 请检查“${localName}”，可能留下空文件。`,
              );
            }
            throw error;
          }
        }
      }
      if (next && next === after) throw new Error("远端目录页码无效。");
      after = next;
    } while (after !== null);
  }
  try {
    await visit(source, root);
  } catch (error) {
    if (!(error instanceof DOMException && error.name === "AbortError"))
      throw error;
    result.canceled = true;
  }
  return result;
}

function distinctName(original: string, occupied: Set<string>) {
  const dot = original.lastIndexOf(".");
  const stem = dot > 0 ? original.slice(0, dot) : original;
  const extension = dot > 0 ? original.slice(dot) : "";
  let name = original;
  for (let copy = 2; occupied.has(localNameKey(name)); copy++) {
    name = permittedName(`${stem} (${copy})${extension}`);
  }
  occupied.add(localNameKey(name));
  return name;
}

async function stamp(file: File, signal: AbortSignal): Promise<Stamp> {
  const { FileHash } = await browserCore();
  const hash = new FileHash();
  try {
    for (let offset = 0; offset < file.size; offset += 1024 * 1024) {
      signal.throwIfAborted();
      hash.update(
        new Uint8Array(
          await file.slice(offset, offset + 1024 * 1024).arrayBuffer(),
        ),
      );
    }
    return { size: file.size, sha256: Array.from(hash.digest()) };
  } finally {
    hash.free();
  }
}

async function* fileBlocks(
  session: RemoteSession,
  start: number,
  size: number,
  signal: AbortSignal,
  message: (offset: number) => { kind: string; offset: number },
  source?: File,
) {
  const controller = new AbortController();
  const active = controller.signal;
  const cancel = () => controller.abort(signal.reason);
  signal.throwIfAborted();
  signal.addEventListener("abort", cancel, { once: true });
  const pending: {
    offset: number;
    length: number;
    result: Promise<
      | { reply: { value: { offset: number }; data: Uint8Array } }
      | { error: unknown }
    >;
  }[] = [];
  let offset = start;
  try {
    while (offset < size || pending.length) {
      active.throwIfAborted();
      while (pending.length < blocksInFlight && offset < size) {
        const length = Math.min(block, size - offset);
        const data = source
          ? new Uint8Array(
              await source.slice(offset, offset + length).arrayBuffer(),
            )
          : undefined;
        const result = session.files
          .request<{ offset: number }>(message(offset), data, active)
          .then(
            (reply) => ({ reply }),
            (error: unknown) => ({ error }),
          );
        pending.push({ offset, length, result });
        offset += length;
      }
      const current = pending.shift();
      if (!current) break;
      const result = await current.result;
      if ("error" in result) throw result.error;
      yield {
        offset: current.offset,
        length: current.length,
        reply: result.reply,
      };
    }
  } finally {
    signal.removeEventListener("abort", cancel);
    controller.abort();
  }
}

async function cancelWriter(
  session: RemoteSession,
  pendingCancels: Set<number>,
  id: number,
  signal?: AbortSignal,
) {
  signal?.throwIfAborted();
  const cleanup = new AbortController();
  const abort = () => cleanup.abort(signal?.reason);
  signal?.addEventListener("abort", abort, { once: true });
  const timer = window.setTimeout(
    () => cleanup.abort(new Error("等待上次上传清理超时。")),
    2000,
  );
  try {
    const { value } = await session.files.request<{ kind: string }>(
      { kind: "cancel", id },
      undefined,
      cleanup.signal,
    );
    if (value.kind !== "canceled" && value.kind !== "complete")
      throw new Error("上次上传的结果尚未确认，请稍后重试。");
    pendingCancels.delete(id);
    return value.kind;
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener("abort", abort);
  }
}

async function flushPendingCancels(
  session: RemoteSession,
  pendingCancels: Set<number>,
  signal: AbortSignal,
  resuming?: number,
) {
  for (const id of pendingCancels) {
    // Only a delivery replay uses the same authenticated batch and writer
    // ID. Canceling that writer would delete the resumable partial file.
    if (id === resuming) continue;
    await cancelWriter(session, pendingCancels, id, signal);
  }
}

class UploadMayHaveCommitted extends Error {}

async function pushFile(
  session: RemoteSession,
  pendingCancels: Set<number>,
  path: string[],
  file: File,
  signal: AbortSignal,
  report: (bytes: number) => void,
  deliveryId?: number,
) {
  const id = deliveryId ?? ++serial;
  if (file.size > streamLimit) throw new Error("文件超过传输上限。");
  const fingerprint = await stamp(file, signal);
  await flushPendingCancels(session, pendingCancels, signal, deliveryId);
  signal.throwIfAborted();
  // Register before dispatch. A restored panel can mount before this one
  // finishes unwinding its rejected request.
  pendingCancels.add(id);
  let committing = false;
  try {
    const { value } = await session.files.request<{ status: Destination }>(
      {
        kind: "write_open",
        id,
        path,
        stamp: fingerprint,
        conflict: "keep_both",
      },
      undefined,
      signal,
    );
    if (value.status.state === "complete") {
      pendingCancels.delete(id);
      return;
    }
    const offset = value.status.offset;
    if (!Number.isSafeInteger(offset) || offset < 0 || offset > file.size)
      throw new Error("远端确认的写入位置无效。");
    for await (const chunk of fileBlocks(
      session,
      offset,
      file.size,
      signal,
      (offset) => ({ kind: "write_block", id, offset }),
      file,
    )) {
      const end = chunk.offset + chunk.length;
      if (chunk.reply.value.offset !== end) throw new Error("写入确认不一致。");
      report(end);
    }
    signal.throwIfAborted();
    committing = true;
    const result = await session.files.request<{ kind: string }>(
      { kind: "commit", id },
      undefined,
      signal,
    );
    if (result.value.kind !== "complete")
      throw new Error("未收到上传完成确认。");
    pendingCancels.delete(id);
  } catch (error) {
    // The original transfer signal may already be aborted. Cleanup has
    // its own deadline and a failed attempt remains pending for resume.
    const outcome = await cancelWriter(session, pendingCancels, id).catch(
      () => undefined,
    );
    if (outcome === "complete")
      throw new UploadMayHaveCommitted("文件已保存到远端，请刷新目录核对。");
    if (committing && !(outcome === "canceled" && session.cancelReportsCommit))
      throw new UploadMayHaveCommitted(
        "上传结果尚未确认，请核对远端目录后再重试。",
      );
    throw error;
  }
}

async function pullFile(
  session: RemoteSession,
  path: string[],
  handle: SaveTarget | undefined,
  signal: AbortSignal,
  report: (bytes: number, total: number) => void,
) {
  signal.throwIfAborted();
  let canceled = false;
  const cancel = () => {
    if (canceled) return;
    canceled = true;
    void session.files
      .request({ kind: "cancel", id: 0 })
      .catch(() => undefined);
  };
  signal.addEventListener("abort", cancel, { once: true });
  try {
    return await receiveFile(session, path, handle, signal, report);
  } catch (error) {
    // A failed local write, rejected size or invalid block is just as final
    // as pressing Cancel. Retire the host's reader and progress notification.
    cancel();
    throw error;
  } finally {
    signal.removeEventListener("abort", cancel);
  }
}

async function receiveFile(
  session: RemoteSession,
  path: string[],
  handle: SaveTarget | undefined,
  signal: AbortSignal,
  report: (bytes: number, total: number) => void,
) {
  const { value } = await session.files.request<{ stamp: Stamp }>(
    { kind: "read_open", path, expected: null },
    undefined,
    signal,
  );
  const expected = value.stamp;
  if (
    !Number.isSafeInteger(expected.size) ||
    expected.size < 0 ||
    expected.size > (handle ? streamLimit : blobLimit) ||
    !Array.isArray(expected.sha256) ||
    expected.sha256.length !== 32
  ) {
    throw new Error(
      handle
        ? "远端文件大小或摘要无效。"
        : "当前下载方式限 64 MiB。支持保存位置选择的浏览器可流式下载大文件。",
    );
  }
  signal.throwIfAborted();
  const { FileHash } = await browserCore();
  signal.throwIfAborted();
  let writer: FileSystemWritableFileStream | undefined;
  const openWriter = async (target: SaveTarget) => {
    signal.throwIfAborted();
    const file = typeof target === "function" ? await target() : target;
    signal.throwIfAborted();
    writer = await file.createWritable();
    signal.throwIfAborted();
    return writer;
  };
  const hash = new FileHash();
  const chunks: Uint8Array<ArrayBuffer>[] = [];
  try {
    for await (const { offset, length, reply } of fileBlocks(
      session,
      0,
      expected.size,
      signal,
      (offset) => ({ kind: "read_block", offset }),
    )) {
      const data = reply.data.slice();
      if (reply.value.offset !== offset || data.length !== length)
        throw new Error("远端返回的文件块不完整。");
      hash.update(data);
      // Stream large files only after the first valid block. For small
      // folder items, defer creation until even the checksum has passed.
      if (
        handle &&
        (typeof handle !== "function" || expected.size > blobLimit)
      ) {
        await (writer ?? (await openWriter(handle))).write(data);
      } else chunks.push(data);
      report(offset + length, expected.size);
    }
    signal.throwIfAborted();
    if (!hash.digest().every((byte, index) => byte === expected.sha256[index]))
      throw new Error("文件校验失败。");
    if (handle) {
      const output = writer ?? (await openWriter(handle));
      if (chunks.length) await output.write(new Blob(chunks));
      signal.throwIfAborted();
      await output.close();
      return { kind: "saved" } as const;
    }
    return {
      kind: "blob",
      blob: new Blob(chunks, { type: "application/octet-stream" }),
    } as const;
  } catch (error) {
    await writer?.abort().catch(() => undefined);
    throw error;
  } finally {
    hash.free();
  }
}

function announceError(error: unknown) {
  const names: Record<string, string> = {
    denied: "被控端未授权该操作。",
    conflict: "目标已存在同名项目。",
    unsupported_destination:
      "目标文件系统不支持当前重名处理方式，请选择其他接收目录。",
    missing: "远端项目已移动或删除。",
    changed: "传输时源文件发生变化。",
    full: "目标磁盘空间不足。",
    invalid: "路径或文件名无效。",
    limit: "已达到文件数量或大小上限。",
  };
  if (error instanceof DOMException && error.name === "AbortError")
    return "已取消。";
  if (error instanceof DOMException)
    return "无法访问这个文件，请检查权限或重新选择。";
  if (error instanceof Error) {
    if (Object.hasOwn(names, error.message)) return names[error.message]!;
    if (/[\u4e00-\u9fff]/u.test(error.message)) return error.message;
  }
  return "文件操作失败，请检查文件是否仍可访问后重试。";
}

export type FileIntent = {
  purpose: Exclude<Purpose, { kind: "desktop" }>;
  input: false;
  capabilities: number;
  batch?: DeliveryBatch;
};

type DeliveryBatch = {
  entries: { file: File; id: number }[];
  completed: number;
  stopped: boolean;
};

export function fileIntent(
  kind: "deliver" | "browse",
  files: File[],
  write: boolean,
): FileIntent {
  if (kind === "browse")
    return {
      purpose: { kind },
      input: false,
      capabilities: Capability.FileRead | (write ? Capability.FileWrite : 0),
    };
  if (!files.length || files.length > 32)
    throw new Error("每次可发送 1 至 32 个文件，请重新选择。");
  const entries = files.map((file) => ({ file, id: ++serial }));
  return {
    purpose: {
      kind,
      manifest: entries.map(({ file }) => [
        permittedName(file.name),
        file.size,
      ]),
    },
    input: false,
    capabilities: Capability.Delivery,
    batch: { entries, completed: 0, stopped: false },
  };
}

// Delivery has no list or read operations. File objects and writer IDs are
// retained only by this attempt so a restored connection can replay the same
// claims, with the same manifest and content hashes.
function Delivery({
  session,
  batch,
  pendingCancels,
}: {
  session: RemoteSession;
  batch: DeliveryBatch;
  pendingCancels: Set<number>;
}) {
  const [message, setMessage] = useState("正在连接对方接收文件夹…");
  const [fraction, progress] = useState<number>();
  const [running, setRunning] = useState(false);
  const [retry, setRetry] = useState(0);
  const [retryable, setRetryable] = useState(false);
  const task = useRef<AbortController | undefined>(undefined);
  useEffect(() => {
    let active = true;
    const controller = new AbortController();
    task.current = controller;
    const signal = controller.signal;
    const show = (text: string) => {
      if (active) setMessage(text);
    };
    const send = async () => {
      if (batch.stopped) {
        show("传输已停止，请核对已接收文件。");
        return;
      }
      if (
        session.purpose.kind !== "deliver" ||
        session.capabilities !== Capability.Delivery ||
        batch.entries.length !== session.purpose.manifest.length ||
        session.purpose.manifest.some(([name, size], i) => {
          const file = batch.entries[i]?.file;
          return !file || name !== file.name || size !== file.size;
        })
      ) {
        batch.stopped = true;
        show("文件清单与本次授权不一致，已停止。");
        return;
      }
      setRetryable(false);
      setRunning(true);
      try {
        while (batch.completed < batch.entries.length) {
          signal.throwIfAborted();
          const item = batch.entries[batch.completed]!;
          const label =
            batch.completed +
            1 +
            " / " +
            batch.entries.length +
            " · " +
            item.file.name;
          if (active) progress(undefined);
          show(label + " · 正在校验");
          await pushFile(
            session,
            pendingCancels,
            [item.file.name],
            item.file,
            signal,
            (done) => {
              if (active) progress(done / Math.max(1, item.file.size));
              show(label + " · " + done + " / " + item.file.size + " B");
            },
            item.id,
          );
          batch.completed++;
        }
        show("已发送 " + batch.completed + " 个文件，文件校验通过。");
      } catch (error) {
        if (!active) return;
        const msg = announceError(error);
        if (signal.aborted || error instanceof UploadMayHaveCommitted)
          batch.stopped = true;
        else setRetryable(true);
        show(
          "已完成 " +
            batch.completed +
            " / " +
            batch.entries.length +
            "。" +
            msg,
        );
      } finally {
        if (active) setRunning(false);
      }
    };
    const unlisten = session.files.onOpen(() => {
      if (active) void send();
    });
    return () => {
      active = false;
      unlisten();
      controller.abort();
      task.current = undefined;
    };
  }, [session, batch, pendingCancels, retry]);
  return (
    <section className="settings delivery">
      <h3>发送到对方接收文件夹</h3>
      {running && <progress aria-label="投送进度" value={fraction} max={1} />}
      <div className="bar">
        <output role="status">{message}</output>
        {running ? (
          <button
            onClick={() => {
              batch.stopped = true;
              task.current?.abort();
            }}
          >
            取消传输
          </button>
        ) : (
          retryable && (
            <button onClick={() => setRetry((v) => v + 1)}>重试未完成项</button>
          )
        )}
      </div>
    </section>
  );
}

export function FileContent({
  standalone = false,
  session,
  pendingCancels,
  batch,
}: {
  session: RemoteSession;
  pendingCancels: Set<number>;
  batch?: DeliveryBatch;
  standalone?: boolean;
}) {
  const [ready, setReady] = useState<RemoteSession>();
  useEffect(() => session.files.onOpen(() => setReady(session)), [session]);
  if (ready !== session)
    return <output role="status">正在打开文件连接…</output>;
  if (session.purpose.kind === "deliver" && batch)
    return (
      <>
        {standalone && (
          <section className="settings">
            <h3>本次投送 · {batch.entries.length} 个文件</h3>
            <Queue files={batch.entries.map((item) => item.file)} />
          </section>
        )}
        <Delivery
          session={session}
          pendingCancels={pendingCancels}
          batch={batch}
        />
      </>
    );
  if (
    session.purpose.kind === "browse" &&
    session.capabilities & Capability.FileRead
  )
    return (
      <Files
        standalone={standalone}
        session={session}
        pendingCancels={pendingCancels}
      />
    );
  return <output role="status">这次连接没有获得文件权限。</output>;
}

export function Files({
  standalone = false,
  session,
  pendingCancels,
}: {
  session: RemoteSession;
  pendingCancels: Set<number>;
  standalone?: boolean;
}) {
  const [queue, setQueue] = useState<File[]>([]);
  const [folder, setFolder] = useState<string>();
  const [fraction, progress] = useState<number>();
  function report(name: string, done: number, total: number) {
    progress(done / Math.max(1, total));
    setMessage(name + " · " + done + " / " + total + " B");
  }
  const read = Boolean(session.capabilities & Capability.FileRead);
  const write = Boolean(session.capabilities & Capability.FileWrite);
  const [location, setLocation] = useState<{
    session: RemoteSession;
    path: string[];
    revision: number;
  }>();
  const path = location?.session === session ? location.path : [];
  const [navigating, setNavigating] = useState(true);
  const [page, setPage] = useState<Page | null>(null);
  const [picked, setPicked] = useState<Folder[]>([]);
  const [local, setLocal] = useState<
    (FileSystemDirectoryHandle | FileSystemFileHandle)[]
  >([]);
  const [pending, setPending] = useState(false);
  const [message, setMessage] = useState("");
  const [download, setDownload] = useState<{
    name: string;
    url: string;
    blob: Blob;
  }>();
  const task = useRef<AbortController | undefined>(undefined);
  const listRevision = useRef(0);
  const localRevision = useRef(0);
  const [browsingLocal, setBrowsingLocal] = useState(false);
  const selection = useRef<number | undefined>(undefined);
  const blocked = pending || navigating || location?.session !== session;

  const list = useCallback(
    async (
      target: string[],
      after: string | null = null,
      owner?: AbortSignal,
    ) => {
      // Only the active transfer may refresh its own destination.
      if (task.current?.signal !== owner || owner?.aborted) return;
      const revision = ++listRevision.current;
      setNavigating(true);
      if (!owner) setMessage("");
      try {
        const { value } = await session.files.request<{ page: Page }>(
          { kind: "list", path: target, after },
          undefined,
          owner,
        );
        if (revision !== listRevision.current) return;
        setLocation({ session, path: target, revision });
        if (after) {
          setPage((old) => ({
            entries: [...(old?.entries ?? []), ...value.page.entries],
            next: value.page.next,
          }));
        } else setPage(value.page);
      } catch (error) {
        if (revision !== listRevision.current) return;
        // A failed navigation keeps the last confirmed directory. Invalidate
        // any file picker or getFile() still bound to the previous revision.
        setLocation((previous) =>
          previous?.session === session ? { ...previous, revision } : undefined,
        );
        owner?.throwIfAborted();
        if (owner)
          throw new Error(`文件已上传，刷新目录失败。${announceError(error)}`);
        setMessage(announceError(error));
      } finally {
        if (revision === listRevision.current) setNavigating(false);
      }
    },
    [session],
  );

  useEffect(() => {
    setQueue([]);
    setFolder(undefined);
    setPage(null);
    setLocation(undefined);
    setLocal([]);
    setPicked([]);
    setBrowsingLocal(false);
    setPending(false);
    setDownload(undefined);
    void list([]);
    return () => {
      listRevision.current++;
      localRevision.current++;
      task.current?.abort();
      task.current = undefined;
    };
  }, [list]);

  useEffect(() => {
    return () => {
      if (download?.url) URL.revokeObjectURL(download.url);
    };
  }, [download]);

  const browseLocal = async (next?: Folder[]) => {
    const revision = ++localRevision.current;
    setBrowsingLocal(true);
    try {
      const folders = next ?? [
        await pickers.showDirectoryPicker?.({ mode: "read" }),
      ];
      const folder = folders.at(-1);
      if (!folder || revision !== localRevision.current) return;
      const items: (FileSystemFileHandle | FileSystemDirectoryHandle)[] = [];
      for await (const item of folder.values()) {
        if (revision !== localRevision.current) return;
        items.push(item);
        if (items.length >= 4096) break;
      }
      if (revision !== localRevision.current) return;
      items.sort((a, b) => a.name.localeCompare(b.name));
      setLocal(items);
      setPicked(next ?? [folder]);
    } catch (error) {
      if (revision === localRevision.current) setMessage(announceError(error));
    } finally {
      if (revision === localRevision.current) setBrowsingLocal(false);
    }
  };

  const start = async (operation: (signal: AbortSignal) => Promise<string>) => {
    // State changes take a render. The revision also rejects a drop in the
    // same tick as list(), or a delayed callback from the old location.
    if (blocked || task.current || location?.revision !== listRevision.current)
      return;
    const controller = new AbortController();
    task.current = controller;
    setPending(true);
    progress(undefined);
    setMessage("");
    try {
      const result = await operation(controller.signal);
      if (task.current === controller) setMessage(result);
    } catch (error) {
      if (task.current === controller) setMessage(announceError(error));
    } finally {
      if (task.current === controller) {
        task.current = undefined;
        setPending(false);
      }
    }
  };

  const startUpload = (
    send: (signal: AbortSignal, saved: () => void) => Promise<void>,
  ) => {
    void start(async (signal) => {
      let savedCount = 0;
      try {
        await send(signal, () => {
          savedCount++;
        });
      } catch (error) {
        if (
          savedCount &&
          error instanceof DOMException &&
          error.name === "AbortError"
        )
          return `已保存 ${savedCount} 个文件，其余已取消。`;
        throw error;
      }

      // At this point publication has finished. Stopping a directory refresh
      // cannot revoke the files or the empty directory already created.
      try {
        await list(path, null, signal);
        signal.throwIfAborted();
      } catch (error) {
        if (error instanceof DOMException && error.name === "AbortError")
          return savedCount
            ? `已保存 ${savedCount} 个文件，已停止刷新目录。`
            : "目录已创建，已停止刷新目录。";
        throw error;
      }
      return savedCount ? "传输完成，SHA-256 已校验。" : "目录已创建。";
    });
  };

  const upload = (files: File[], queued = false) => {
    if (!write || files.length === 0) return;
    startUpload(async (signal, saved) => {
      for (const file of files) {
        signal.throwIfAborted();
        const name = permittedName(file.name);
        await pushFile(
          session,
          pendingCancels,
          [...path, name],
          file,
          signal,
          (count) => report(name, count, file.size),
        );
        saved();
        if (queued) setQueue((items) => items.slice(1));
      }
    });
  };

  const retrieve = (entry: Entry) => {
    void start(async (signal) => {
      setDownload(undefined);
      const name = permittedName(entry.name);
      const handle =
        !embeddedClient && pickers.showSaveFilePicker
          ? await pickers.showSaveFilePicker({ suggestedName: name })
          : undefined;
      const result = await pullFile(
        session,
        [...path, name],
        handle,
        signal,
        (bytes, total) => report(name, bytes, total),
      );
      if (result.kind === "saved") return "文件已保存，SHA-256 已校验。";
      signal.throwIfAborted();
      setDownload({
        name,
        url: embeddedClient ? "" : URL.createObjectURL(result.blob),
        blob: result.blob,
      });
      return "文件已校验，可点击保存。";
    });
  };

  const transferFolder = (folder: Folder) => {
    startUpload((signal, saved) =>
      uploadFolder(
        session,
        pendingCancels,
        folder,
        path,
        signal,
        saved,
        report,
      ),
    );
  };

  const retrieveFolder = (entry: Entry) => {
    void start(async (signal) => {
      const folder = await pickers.showDirectoryPicker?.({ mode: "readwrite" });
      if (!folder) throw new Error("浏览器未提供目录保存权限。");
      const { savedFiles, createdDirs, omitted, canceled } =
        await downloadFolder(
          session,
          [...path, entry.name],
          folder,
          signal,
          report,
        );
      if (canceled)
        return savedFiles
          ? `已保存 ${savedFiles} 个文件，其余已取消。`
          : "已取消。";
      if (omitted) return `已保存 ${savedFiles} 个文件，遗漏 ${omitted} 项。`;
      if (!savedFiles && createdDirs) return "目录已创建。";
      return `已保存 ${savedFiles} 个文件，SHA-256 已校验。`;
    });
  };

  function selectFiles(event: ChangeEvent<HTMLInputElement>) {
    if (selection.current === listRevision.current) {
      upload(Array.from(event.currentTarget.files ?? []));
    }
    selection.current = undefined;
    event.currentTarget.value = "";
  }

  function drop(event: DragEvent) {
    event.preventDefault();
    if (
      [...event.dataTransfer.items].some(
        (item) => item.webkitGetAsEntry?.()?.isDirectory,
      )
    ) {
      setMessage("拖入文件夹暂不可用，请选择本机目录或分批上传文件。");
      return;
    }
    if (write && !blocked) {
      const files = Array.from(event.dataTransfer.files);
      if (standalone) setQueue((prev) => [...prev, ...files]);
      else upload(files);
    }
  }

  return (
    <div
      className={standalone ? "files split-files" : "files"}
      onDragOver={(event) => event.preventDefault()}
      onDrop={drop}
    >
      {(write || standalone) && (
        <section>
          <h3>{standalone ? "本地待发送 · " + queue.length : "本机文件"}</h3>
          {standalone &&
            (write ? (
              <>
                <Queue files={queue} choose={setQueue} disabled={blocked} />
                <button
                  className="primary wide"
                  disabled={blocked || !queue.length}
                  onClick={() => upload(queue, true)}
                >
                  <Upload />
                  上传至当前目录
                </button>
              </>
            ) : (
              <p>当前为只读连接。请重新连接并申请读写权限后上传。</p>
            ))}
          <div className="bar">
            {write && !standalone && (
              <label>
                选文件上传{" "}
                <input
                  key={location?.revision}
                  type="file"
                  multiple
                  onClick={() => {
                    selection.current = location?.revision;
                  }}
                  onChange={selectFiles}
                  disabled={blocked}
                />
              </label>
            )}
            {write && pickers.showDirectoryPicker && (
              <button disabled={blocked} onClick={() => void browseLocal()}>
                选本机目录
              </button>
            )}
          </div>
          {picked.length > 1 && (
            <button
              disabled={blocked}
              onClick={() => void browseLocal(picked.slice(0, -1))}
            >
              上一级
            </button>
          )}
          {picked.length > 0 && (
            <div className="bar">
              <p>{picked.map(({ name }) => name).join(" / ")}</p>
              <button
                disabled={blocked || browsingLocal}
                onClick={() => {
                  const folder = picked.at(-1);
                  if (folder) transferFolder(folder);
                }}
              >
                上传此目录
              </button>
            </div>
          )}
          {local.map((item) => (
            <div className="entry" key={item.name}>
              <span>{item.name}</span>
              <button
                disabled={blocked || (browsingLocal && item.kind === "file")}
                onClick={() => {
                  if (item.kind === "directory") {
                    void browseLocal([...picked, item as Folder]);
                    return;
                  }
                  const revision = localRevision.current;
                  void (item as FileSystemFileHandle).getFile().then(
                    (file) => {
                      if (revision === localRevision.current) upload([file]);
                    },
                    (error: unknown) => {
                      if (revision === localRevision.current)
                        setMessage(announceError(error));
                    },
                  );
                }}
              >
                {item.kind === "directory" ? "打开" : "上传"}
              </button>
            </div>
          ))}
          {!pickers.showDirectoryPicker && (
            <small>当前环境支持选择文件，暂不支持上传整个文件夹。</small>
          )}
        </section>
      )}
      <section aria-busy={navigating}>
        <h3>远端共享目录</h3>
        {standalone && (
          <>
            <nav aria-label="远端路径" className="crumbs">
              {["根目录", ...path].map((name, index) => (
                <button
                  key={index}
                  className="plain"
                  disabled={pending}
                  onClick={() => void list(path.slice(0, index))}
                >
                  {index > 0 && "/ "}
                  {name}
                </button>
              ))}
            </nav>
            <details className="tree" open>
              <summary>目录树</summary>
              {[
                ...["共享目录", ...path].map((name, i) => ({
                  name,
                  target: path.slice(0, i),
                })),
                ...(page?.entries ?? [])
                  .filter((entry) => entry.kind === "directory")
                  .map(({ name }) => ({ name, target: [...path, name] })),
              ].map(({ name, target }) => (
                <button
                  key={JSON.stringify(target)}
                  className="plain"
                  disabled={pending}
                  style={{
                    paddingInlineStart: 12 + Math.min(7, target.length) * 16,
                  }}
                  onClick={() => void list(target)}
                >
                  <FolderIcon />
                  {name}
                </button>
              ))}
            </details>
            {write &&
              (folder === undefined ? (
                <button disabled={blocked} onClick={() => setFolder("")}>
                  <FolderPlus />
                  新建文件夹
                </button>
              ) : (
                <form
                  className="bar"
                  onSubmit={(e) => {
                    e.preventDefault();
                    startUpload(async (signal) => {
                      await makeDirectory(
                        session,
                        path,
                        permittedName(folder),
                        signal,
                      );
                      setFolder(undefined);
                    });
                  }}
                >
                  <input
                    value={folder}
                    required
                    disabled={blocked}
                    onChange={(e) => setFolder(e.target.value)}
                    aria-label="文件夹名称"
                    placeholder="文件夹名称"
                  />
                  <button disabled={blocked}>创建</button>
                  <button
                    type="button"
                    disabled={blocked}
                    onClick={() => setFolder(undefined)}
                  >
                    取消
                  </button>
                </form>
              ))}
          </>
        )}
        <div className="bar">
          <button
            disabled={pending || path.length === 0}
            onClick={() => void list(path.slice(0, -1))}
          >
            上一级
          </button>
          <button disabled={pending} onClick={() => void list(path)}>
            刷新
          </button>
          {!standalone && (
            <span>{path.length === 0 ? "/" : path.join(" / ")}</span>
          )}
        </div>
        {!pickers.showDirectoryPicker && (
          <small>可逐个下载文件，当前环境暂不支持保存整个文件夹。</small>
        )}
        {download && (
          <p>
            {embeddedClient ? (
              <button
                disabled={blocked}
                onClick={() =>
                  void start(async (signal) => {
                    setMessage("正在准备保存，请在系统窗口选择位置…");
                    return saveOnDevice(download.name, download.blob, signal);
                  })
                }
              >
                保存 {download.name}
              </button>
            ) : (
              <a href={download.url} download={download.name}>
                下载 {download.name}
              </a>
            )}
          </p>
        )}
        {standalone && !navigating && page?.entries.length === 0 && (
          <p>当前目录为空</p>
        )}
        {page?.entries.map((entry) => (
          <div className="entry" key={entry.name}>
            <span>
              {standalone &&
                (entry.kind === "directory" ? <FolderIcon /> : <File />)}
              {entry.name}
              {standalone && entry.kind === "file" && (
                <small>{sizeLabel(entry.size)}</small>
              )}
            </span>
            {entry.kind === "directory" ? (
              <div className="bar">
                <button
                  disabled={pending}
                  onClick={() => void list([...path, entry.name])}
                >
                  打开
                </button>
                {read && pickers.showDirectoryPicker && (
                  <button
                    disabled={blocked}
                    onClick={() => retrieveFolder(entry)}
                  >
                    下载文件夹
                  </button>
                )}
              </div>
            ) : (
              read && (
                <button disabled={blocked} onClick={() => retrieve(entry)}>
                  下载
                </button>
              )
            )}
          </div>
        ))}
        {page?.next && (
          <button disabled={blocked} onClick={() => void list(path, page.next)}>
            下一页
          </button>
        )}
      </section>
      <div className="file-status bar">
        {pending && (
          <progress value={fraction} max={1} aria-label="文件传输进度" />
        )}
        <output role="status">
          {navigating ? "正在读取远端目录…" : message}
        </output>
        {pending && (
          <button onClick={() => task.current?.abort()}>取消传输</button>
        )}
      </div>
    </div>
  );
}
