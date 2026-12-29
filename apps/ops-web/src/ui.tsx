import {
  createContext,
  useContext,
  useEffect,
  useId,
  useRef,
  useState,
  type Dispatch,
  type ReactNode,
} from "react";
import {
  Check,
  ChevronDown,
  ChevronLeft,
  ChevronRight,
  CircleAlert,
  CircleCheck,
  Copy,
  Inbox,
  LoaderCircle,
  Monitor,
  RefreshCw,
  Search,
  X,
  type LucideIcon,
} from "lucide-react";
import { siApple, siLinux, siWindows } from "simple-icons";
import { useTask } from "./hooks.ts";
import { count, shortId, tiers, timestamp, type ListChange, type ListState } from "./model.ts";
import type { Tier } from "./types.ts";

export function Icon({
  glyph: Glyph,
  size = 17,
  className,
}: {
  glyph: LucideIcon;
  size?: number;
  className?: string;
}) {
  return <Glyph size={size} className={className} strokeWidth={1.75} aria-hidden="true" />;
}

export function OsBrandIcon({ os, size = 22 }: { os: string; size?: number }) {
  const family = os.toLowerCase();
  const brand = family.startsWith("win")
    ? siWindows
    : /mac|darwin|ios/.test(family)
      ? siApple
      : family.includes("linux")
        ? siLinux
        : null;
  if (!brand) return <Icon glyph={Monitor} size={size} />;
  return (
    <svg aria-hidden="true" width={size} height={size} viewBox="0 0 24 24" fill="currentColor">
      <path d={brand.path} />
    </svg>
  );
}

export const ToastContext = createContext<(message: string) => void>(() => {});
export const useToast = () => useContext(ToastContext);

export function Toast({ message }: { message: string }) {
  return (
    <div className="toast" role="status">
      <Icon glyph={CircleCheck} />
      {message}
    </div>
  );
}

export function CopyButton({ value, label = "复制" }: { value: string; label?: string }) {
  const [status, setStatus] = useState<"ok" | "error">();
  useEffect(() => {
    if (!status) return;
    const timer = window.setTimeout(() => setStatus(undefined), 2500);
    return () => window.clearTimeout(timer);
  }, [status]);
  const hint = status === "ok" ? "已复制" : status === "error" ? "复制失败，请手动复制" : label;
  return (
    <button
      type="button"
      className="icon-button copy"
      title={hint}
      aria-label={hint}
      onClick={async () => {
        try {
          await navigator.clipboard.writeText(value);
          setStatus("ok");
        } catch {
          setStatus("error");
        }
      }}
    >
      <Icon glyph={status === "ok" ? Check : status === "error" ? CircleAlert : Copy} size={14} />
      {status && (
        <span role="status" className="copy-hint">
          {hint}
        </span>
      )}
    </button>
  );
}

export function Id({ value, copy = false }: { value: string; copy?: boolean }) {
  return (
    <span className="id">
      <code title={value}>{shortId(value)}</code>
      {copy && <CopyButton label="复制 ID" value={value} />}
    </span>
  );
}

export function Badge({ children, tone = "muted" }: { children: ReactNode; tone?: string }) {
  return <span className={"badge " + tone}>{children}</span>;
}

export function TierBadge({ tier }: { tier: Tier }) {
  return (
    <Badge tone={{ free: "muted", pro: "blue", unlimited: "gold" }[tier]}>{tiers[tier]}</Badge>
  );
}

export function Dot({ on }: { on: boolean }) {
  return <span className={on ? "dot on" : "dot"} aria-hidden="true" />;
}

export function Empty({ children }: { children: ReactNode }) {
  return (
    <div className="empty">
      <Icon glyph={Inbox} size={28} />
      {children}
    </div>
  );
}

export function Alert({ message, retry }: { message: string; retry?: () => void }) {
  return message ? (
    <div className="alert" role="alert">
      <Icon glyph={CircleAlert} />
      <span>{message}</span>
      {retry && (
        <button type="button" className="text-button" onClick={retry}>
          重试
        </button>
      )}
    </div>
  ) : null;
}

export function Loading() {
  return (
    <div className="loading" role="status">
      <Icon glyph={LoaderCircle} className="spin" />
      正在加载
    </div>
  );
}

interface Resource {
  loading: boolean;
  error: string;
  refresh: () => void;
  updated?: number;
  data?: unknown;
}

export function PageHead({
  title,
  resource,
  children,
  live = false,
}: {
  title: string;
  resource: Resource;
  children?: ReactNode;
  live?: boolean;
}) {
  const { updated, loading, error, refresh, data } = resource;
  return (
    <>
      <div className="page-head">
        <h1>{title}</h1>
        <div className="actions">
          {children}
          {live && updated && (
            <span className="updated" title="每 30 秒自动刷新">
              更新于 {timestamp(updated, "clock")}
            </span>
          )}
          <button
            className="button refresh"
            type="button"
            disabled={loading}
            onClick={refresh}
            aria-label="刷新数据"
          >
            <Icon glyph={RefreshCw} size={15} className={loading ? "spin" : ""} />
            <span>刷新</span>
          </button>
        </div>
      </div>
      <Alert message={error} retry={refresh} />
      {!data && !error && !updated && <Loading />}
    </>
  );
}

export function Select({
  label,
  value,
  options,
  onChange,
  all,
}: {
  label: string;
  value: string;
  options: Record<string, string>;
  onChange: (value: string) => void;
  all?: string;
}) {
  return (
    <span className="select">
      <select value={value} aria-label={label} onChange={(e) => onChange(e.target.value)}>
        {all && <option value="">{all}</option>}
        {Object.entries(options).map(([key, name]) => (
          <option key={key} value={key}>
            {name}
          </option>
        ))}
      </select>
      <Icon glyph={ChevronDown} size={15} />
    </span>
  );
}

interface ListControls {
  state: ListState;
  change: Dispatch<ListChange>;
}

export function Filters({
  list,
  placeholder,
  fields,
}: {
  list: ListControls;
  placeholder: string;
  fields: [string, string, Record<string, string>][];
}) {
  const { state, change } = list;
  const [search, setSearch] = useState("");
  useEffect(() => {
    if (search.trim() === (state.filters.q ?? "")) return;
    const timer = window.setTimeout(() => change({ filter: "q", value: search.trim() }), 300);
    return () => window.clearTimeout(timer);
  }, [search, change, state.filters.q]);
  return (
    <div className="filters">
      <label className="field-icon search">
        <Icon glyph={Search} size={16} />
        <input
          type="search"
          aria-label={placeholder}
          placeholder={placeholder}
          value={search}
          onChange={(e) => setSearch(e.target.value)}
        />
      </label>
      {fields.map(([key, title, options]) => (
        <Select
          key={key}
          label={title}
          all={title}
          options={options}
          value={state.filters[key] ?? ""}
          onChange={(value) => change({ filter: key, value })}
        />
      ))}
    </div>
  );
}

export function Pagination({ list, total }: { list: ListControls; total: number }) {
  const {
    state: { page, size },
    change,
  } = list;
  const pages = Math.max(1, Math.ceil(total / size));
  return (
    <div className="pagination">
      <span>
        共 <b>{count(total)}</b> 条记录
      </span>
      <div className="actions">
        <Select
          label="每页条数"
          value={String(size)}
          options={{ 10: "10 条 / 页", 20: "20 条 / 页", 50: "50 条 / 页", 100: "100 条 / 页" }}
          onChange={(value) => change({ size: Number(value) })}
        />
        <button
          className="button"
          aria-label="上一页"
          disabled={page <= 1}
          onClick={() => change({ page: page - 1 })}
        >
          <Icon glyph={ChevronLeft} size={15} />
        </button>
        <span aria-live="polite">
          {page} / {pages}
        </span>
        <button
          className="button"
          aria-label="下一页"
          disabled={page >= pages}
          onClick={() => change({ page: page + 1 })}
        >
          <Icon glyph={ChevronRight} size={15} />
        </button>
      </div>
    </div>
  );
}

export function Table({
  columns,
  children,
  empty,
}: {
  columns: string[];
  children: ReactNode;
  empty?: string;
}) {
  return (
    <div className="table-wrap">
      <table>
        <thead>
          <tr>
            {columns.map((col) => (
              <th key={col}>{col}</th>
            ))}
          </tr>
        </thead>
        <tbody>
          {empty ? (
            <tr>
              <td colSpan={columns.length}>
                <Empty>{empty}</Empty>
              </td>
            </tr>
          ) : (
            children
          )}
        </tbody>
      </table>
    </div>
  );
}

interface DialogProps {
  title: string;
  children: ReactNode;
  submit: string;
  onSubmit?: (fields: FormData) => Promise<void>;
  disabled?: boolean;
  onClose: () => void;
  danger?: boolean;
}

export function Dialog({
  title,
  children,
  submit,
  onSubmit,
  onClose,
  danger = false,
  disabled = false,
}: DialogProps) {
  const dialog = useRef<HTMLDialogElement>(null);
  const id = useId();
  const { run, error, busy } = useTask();
  useEffect(() => {
    const element = dialog.current!;
    element.showModal();
    return () => element.close();
  }, []);
  return (
    <dialog
      ref={dialog}
      aria-labelledby={id}
      onCancel={(e) => {
        e.preventDefault();
        if (!busy) onClose();
      }}
    >
      <form
        method="post"
        onSubmit={(e) => {
          e.preventDefault();
          if (disabled || busy) return;
          if (!onSubmit) return onClose();
          const fields = new FormData(e.currentTarget);
          void run(async () => {
            await onSubmit(fields);
            onClose();
          });
        }}
      >
        <header className="panel-head">
          <h2 id={id}>{title}</h2>
          <button
            className="icon-button"
            aria-label="关闭"
            disabled={busy}
            type="button"
            onClick={onClose}
          >
            <Icon glyph={X} />
          </button>
        </header>
        <div className="dialog-body">
          {children}
          <Alert message={error} />
        </div>
        <footer className="dialog-actions">
          {onSubmit && (
            <button className="button" type="button" disabled={busy} onClick={onClose}>
              取消
            </button>
          )}
          <button
            className={danger ? "button danger" : "button primary"}
            disabled={busy || disabled}
          >
            {busy && <Icon glyph={LoaderCircle} className="spin" />}
            {submit}
          </button>
        </footer>
      </form>
    </dialog>
  );
}
