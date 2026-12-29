import { useState } from "react";
import { Eye, EyeOff, KeyRound, LockKeyhole } from "lucide-react";
import { Icon } from "./ui.tsx";

export function PasswordField({
  label,
  name,
  fresh = false,
}: {
  label: string;
  name: string;
  fresh?: boolean;
}) {
  const [show, setShow] = useState(false);
  return (
    <label>
      {label}
      <span className="field-icon">
        <Icon glyph={LockKeyhole} />
        <input
          name={name}
          type={show ? "text" : "password"}
          required
          minLength={fresh ? 8 : undefined}
          maxLength={1024}
          placeholder={fresh ? "至少 8 位" : "输入登录密码"}
          autoComplete={fresh ? "new-password" : "current-password"}
        />
        <button
          className="icon-button"
          type="button"
          aria-label={show ? "隐藏" + label : "显示" + label}
          onClick={() => setShow(!show)}
        >
          <Icon glyph={show ? EyeOff : Eye} />
        </button>
      </span>
    </label>
  );
}

export function TotpField({ focus = false }: { focus?: boolean }) {
  return (
    <label>
      动态验证码
      <span className="field-icon">
        <Icon glyph={KeyRound} />
        <input
          name="totp"
          required
          autoFocus={focus}
          placeholder="输入验证器中的 6 位数字"
          pattern="[0-9]{6}"
          title="请输入 6 位数字验证码"
          inputMode="numeric"
          maxLength={6}
          autoComplete="one-time-code"
        />
      </span>
    </label>
  );
}
