// The policy is local to one control session. No input history is persisted.
export type ControlAction =
  | { kind: "local" | "text"; text: string }
  | { kind: "keys"; key: string; text?: string }
  | {
      kind: "pointer";
      col: number;
      row: number;
      button: number;
      down: boolean;
    };

const patterns: [RegExp, string][] = [
  [
    /\brm\s+(?=[^;&|\n]*(?:-[a-z]*r|--recursive))(?=[^;&|\n]*(?:-[a-z]*f|--force))/iu,
    "递归强制删除",
  ],
  [/\bgit\s+(?:-[^\s]+\s+\S+\s+)*push\b/iu, "推送到远程仓库"],
  [/\bgit\s+(?:-[^\s]+\s+\S+\s+)*reset\b[^;&|\n]*--hard\b/iu, "丢弃工作区更改"],
  [/\b(?:sudo|doas|runas)\b/iu, "提升系统权限"],
  [
    /\b(?:shutdown|reboot|poweroff|halt|restart-computer|stop-computer)\b/iu,
    "关机或重启",
  ],
  [
    /\b(?:mkfs(?:\.\w+)?|diskpart|format(?:\.com)?|format-volume)\b|\bdd\s+[^;&|\n]*\b(?:if|of)\s*=/iu,
    "格式化或覆盖磁盘",
  ],
  [
    /\b(?:curl|wget|iwr|invoke-webrequest)\b[^;\n]*\|\s*(?:\/(?:usr\/)?bin\/)?(?:ba|da|z|k)?sh\b|\|\s*(?:iex|invoke-expression|pwsh|powershell)\b/iu,
    "下载后直接执行",
  ],
  [
    /\bchmod\b[^;&|\n]*(?:\b[0-7]?777\b|[ao]\+rwx)|\bchown\s+-[a-z]*r\b/iu,
    "大范围修改文件权限",
  ],
  [
    /\b(?:remove-item|rd|rmdir|del)\b[^;&|\n]*(?:-recurse\b|-force\b|\/[sq]\b)/iu,
    "批量删除文件",
  ],
];

export function evaluatePolicy(action: ControlAction): string | undefined {
  if (action.kind === "pointer") return;
  if (action.kind === "keys") {
    const keys = new Set(
      action.key
        .toLowerCase()
        .split("+")
        .map((s) => s.trim()),
    );
    const system = ["super", "win", "meta", "cmd"].some((key) => keys.has(key));
    if (
      keys.has("ctrl") &&
      keys.has("alt") &&
      (keys.has("delete") || keys.has("del") || keys.has("end"))
    ) {
      return "系统安全组合键";
    }
    if (system && keys.has("l")) return "锁定远程屏幕";
    if (system && keys.has("r")) return "打开系统运行窗口";
    if ((keys.has("alt") && keys.has("f4")) || (system && keys.has("q")))
      return "关闭远程应用";
    if (
      ((keys.has("ctrl") || system) && keys.has("v")) ||
      (keys.has("shift") && keys.has("insert"))
    ) {
      return "远程剪贴板内容未知";
    }
  }
  const text = action.text?.normalize("NFKC").replace(/['"]/gu, "") ?? "";
  return patterns.find(([pattern]) => pattern.test(text))?.[1];
}

export type Approval =
  | { kind: "risk"; action: ControlAction; reason: string }
  | { kind: "limit"; reason: string };

export class PolicyGate {
  readonly maxSteps: number;
  steps = 0;
  pending?: Approval;

  constructor(maxSteps = 25) {
    if (!Number.isSafeInteger(maxSteps) || maxSteps < 1)
      throw new RangeError("maxSteps");
    this.maxSteps = maxSteps;
  }

  submit(action: ControlAction) {
    if (this.pending) return;
    const reason = evaluatePolicy(action);
    if (reason) {
      this.pending = { kind: "risk", action, reason };
      return;
    }
    return this.count(action);
  }

  private count(action: ControlAction) {
    // Count a complete click/drag once. Never pause with a mouse button held.
    if (
      action.kind !== "local" &&
      (action.kind !== "pointer" || (!action.down && action.button !== 0))
    ) {
      if (++this.steps >= this.maxSteps) {
        this.pending = {
          kind: "limit",
          reason: `已执行 ${this.maxSteps} 步，控制已暂停`,
        };
      }
    }
    return action;
  }

  approve() {
    const item = this.pending;
    this.pending = undefined;
    if (item?.kind === "risk") return this.count(item.action);
    if (item?.kind === "limit") this.steps = 0;
  }

  reset() {
    this.pending = undefined;
    this.steps = 0;
  }
}
