import { useState, type KeyboardEvent } from "react";
import { Capability, desktopMask } from "./protocol";

export type ConnectionPermissions = {
  input: boolean;
  capabilities: number;
};

const storageKey = "nexdesk.connection-permissions.v1";
const choices = [
  [Capability.Audio, "系统声音"],
  [Capability.Clipboard, "文本剪贴板"],
  [Capability.Display, "调整远端分辨率"],
  [Capability.Text, "发送输入法文本"],
] as const;
function normalized(
  input: boolean,
  capabilities: number,
): ConnectionPermissions {
  return {
    input,
    capabilities: capabilities & (input ? desktopMask : Capability.Audio),
  };
}

export function loadConnectionPermissions(): ConnectionPermissions {
  try {
    const value: unknown = JSON.parse(
      localStorage.getItem(storageKey) ?? "null",
    );
    if (
      value &&
      typeof value === "object" &&
      "input" in value &&
      "capabilities" in value &&
      typeof value.input === "boolean" &&
      typeof value.capabilities === "number" &&
      Number.isInteger(value.capabilities) &&
      value.capabilities >= 0 &&
      value.capabilities <= 63
    ) {
      return normalized(value.input, value.capabilities);
    }
    if (
      value &&
      typeof value === "object" &&
      "input" in value &&
      value.input === false
    )
      return normalized(false, 0);
  } catch {
    // Private or restricted storage can still use in-memory preferences.
  }
  return normalized(
    true,
    Capability.Audio | Capability.Clipboard | Capability.Text,
  );
}

export function storeConnectionPermissions(settings: ConnectionPermissions) {
  try {
    localStorage.setItem(
      storageKey,
      JSON.stringify(normalized(settings.input, settings.capabilities)),
    );
  } catch {
    /* In-memory settings apply. */
  }
}

export function handleConnectionDialogKey(
  event: KeyboardEvent<HTMLElement>,
  dismiss: () => void,
) {
  if (event.key === "Escape") {
    event.preventDefault();
    event.stopPropagation();
    dismiss();
    return;
  }
  if (event.key !== "Tab") return;
  const controls = event.currentTarget.querySelectorAll<HTMLElement>(
    "button:enabled, input:enabled, select:enabled",
  );
  if (!controls.length) return;
  const first = controls.item(0);
  const last = controls.item(controls.length - 1);
  const active = document.activeElement;
  if (event.shiftKey ? active === first : active === last) {
    event.preventDefault();
    (event.shiftKey ? last : first).focus();
  }
}

export function PermissionsDialog({
  value,
  onSave,
  onClose,
  onForget,
}: {
  value: ConnectionPermissions;
  onSave: (permissions: ConnectionPermissions) => void;
  onClose: () => void;
  onForget?: () => void;
}) {
  const [custom, setCustom] = useState(value);
  return (
    <div className="scrim">
      <form
        role="dialog"
        aria-modal="true"
        aria-labelledby="permission-heading"
        className="dialog connection-permissions"
        onSubmit={(event) => {
          event.preventDefault();
          onSave(custom);
        }}
        onKeyDown={(event) => handleConnectionDialogKey(event, onClose)}
      >
        <h2 id="permission-heading">连接偏好</h2>
        <p>
          远程协助只请求下列权限，发送文件和浏览目录单独申请。关闭键鼠控制可只观看画面。
        </p>
        <div className="permission-options">
          <label className="check">
            <input
              type="checkbox"
              autoFocus
              checked={custom.input}
              onChange={(event) => {
                setCustom(
                  normalized(event.target.checked, custom.capabilities),
                );
              }}
            />
            键鼠控制
          </label>
          {choices.map(([bit, name]) => (
            <label className="check" key={bit}>
              <input
                type="checkbox"
                checked={Boolean(custom.capabilities & bit)}
                disabled={bit !== Capability.Audio && !custom.input}
                onChange={(event) =>
                  setCustom(
                    normalized(
                      custom.input,
                      event.target.checked
                        ? custom.capabilities | bit
                        : custom.capabilities & ~bit,
                    ),
                  )
                }
              />
              {name}
            </label>
          ))}
        </div>
        <div className="bar">
          {onForget && (
            <button type="button" onClick={onForget}>
              清除当前设备信任
            </button>
          )}
          <button type="button" onClick={onClose}>
            取消
          </button>
          <button className="primary" type="submit">
            保存
          </button>
        </div>
      </form>
    </div>
  );
}
