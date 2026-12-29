import { useEffect, useState } from "react";
import { KeyRound, ShieldCheck, ShieldOff, UserPlus } from "lucide-react";
import { QRCodeSVG } from "qrcode.react";
import { ApiError, request } from "../api.ts";
import { useResource } from "../hooks.ts";
import { timestamp } from "../model.ts";
import { PasswordField, TotpField } from "../SecurityFields.tsx";
import type { Admin, AdminRecord, TotpSetup } from "../types.ts";
import {
  Alert,
  Badge,
  CopyButton,
  Dialog,
  Icon,
  Loading,
  PageHead,
  Table,
  useToast,
} from "../ui.tsx";

type Action =
  | { kind: "create" | "password" | "enable" | "disable" }
  | { kind: "reset" | "emergency" | "delete"; target: AdminRecord };

type ModalProps = {
  close: () => void;
  saved: (message: string, admin?: Admin) => void;
};

function FactorStatus({ enabled }: { enabled: boolean }) {
  return (
    <Badge tone={enabled ? "green" : "muted"}>
      <Icon glyph={enabled ? ShieldCheck : ShieldOff} size={14} />
      {enabled ? "已开启" : "未开启"}
    </Badge>
  );
}

function role(admin: Admin) {
  return admin.role === "superadmin" ? "超级管理员" : admin.role;
}

function currentPassword() {
  return <PasswordField name="current_password" label="当前密码" />;
}

function password(fields: FormData) {
  const value = String(fields.get("new_password"));
  const length = new TextEncoder().encode(value).length;
  if (length < 8 || length > 1024) throw new ApiError(400, false, "password_length");
  if (value !== fields.get("confirmation")) throw new ApiError(400, false, "password_mismatch");
  return value;
}

const loadSetup = (signal: AbortSignal) =>
  request<TotpSetup>("/auth/totp/setup", "POST", undefined, signal);

function BindAuthenticator({ close, saved, restart }: ModalProps & { restart: () => void }) {
  const { data, loading, error } = useResource(loadSetup);
  const [expired, setExpired] = useState(false);
  useEffect(() => {
    if (!data) return;
    const timer = window.setTimeout(() => setExpired(true), data.expires_in * 1000);
    return () => window.clearTimeout(timer);
  }, [data]);
  return (
    <Dialog
      title="开启两步验证"
      submit="确认开启"
      disabled={!data || expired}
      onClose={close}
      onSubmit={async (fields) => {
        if (!data || expired) return;
        try {
          const { admin } = await request<{ admin: Admin }>("/auth/totp/enable", "POST", {
            setup_token: data.setup_token,
            current_password: fields.get("current_password"),
            totp: fields.get("totp"),
          });
          saved("两步验证已开启", admin);
        } catch (e) {
          if (e instanceof ApiError && e.code === "setup_expired") setExpired(true);
          throw e;
        }
      }}
    >
      {loading && <Loading />}
      <Alert message={error} retry={restart} />
      {expired ? (
        <div className="setup-expired">
          <p>二维码已过期，请重新扫码绑定。</p>
          <button type="button" className="button" onClick={restart}>
            重新生成二维码
          </button>
        </div>
      ) : (
        data && (
          <>
            <p>用验证器扫描二维码，或手动输入下方密钥。请在 10 分钟内完成验证。</p>
            <div className="setup-qr">
              <QRCodeSVG
                title="两步验证绑定二维码"
                value={data.otpauth_uri}
                size={176}
                includeMargin
              />
            </div>
            <div className="reset-code setup-secret">
              <code>{data.secret}</code>
              <CopyButton label="复制绑定密钥" value={data.secret} />
            </div>
            {currentPassword()}
            <TotpField />
          </>
        )
      )}
    </Dialog>
  );
}

function AdminDialog({ action, close, saved }: ModalProps & { action: Action }) {
  const [revision, setRevision] = useState(0);
  if (action.kind === "enable")
    return (
      <BindAuthenticator
        key={revision}
        restart={() => setRevision(revision + 1)}
        close={close}
        saved={saved}
      />
    );
  if (action.kind === "disable")
    return (
      <Dialog
        title="关闭两步验证"
        danger
        submit="确认关闭"
        onClose={close}
        onSubmit={async (fields) => {
          const { admin } = await request<{ admin: Admin }>("/auth/totp/disable", "POST", {
            current_password: fields.get("current_password"),
            totp: fields.get("totp"),
          });
          saved("两步验证已关闭", admin);
        }}
      >
        <p>
          关闭后，只需密码即可登录。请输入验证器中新生成的验证码，已使用过的验证码无法再次使用。
        </p>
        {currentPassword()}
        <TotpField />
      </Dialog>
    );

  const target = "target" in action ? action.target : undefined;
  const path = target ? "/admins/" + encodeURIComponent(target.id) : "/admins";
  if (action.kind === "delete" || action.kind === "emergency") {
    const remove = action.kind === "delete";
    return (
      <Dialog
        title={remove ? "删除管理员" : "紧急关闭两步验证"}
        danger
        submit={remove ? "确认删除" : "确认关闭"}
        onClose={close}
        onSubmit={async () => {
          if (remove) await request(path, "DELETE");
          else await request(path + "/totp/disable", "POST");
          saved(remove ? "管理员已删除" : "已关闭该管理员的两步验证");
        }}
      >
        <p>
          管理员 <strong className="subject">{action.target.username}</strong>
        </p>
        <p>
          {remove
            ? "删除后所有会话将立即失效，此操作无法撤销。"
            : "请先核实管理员身份。关闭后该账号可仅凭密码登录，请提醒对方尽快重新绑定验证器。"}
        </p>
      </Dialog>
    );
  }

  const title =
    action.kind === "password" ? "修改密码" : action.kind === "create" ? "添加管理员" : "重置密码";
  return (
    <Dialog
      title={title}
      submit={
        action.kind === "create" ? "确认添加" : action.kind === "reset" ? "确认重置" : "保存修改"
      }
      onClose={close}
      onSubmit={async (fields) => {
        const next = password(fields);
        if (action.kind === "create") {
          await request("/admins", "POST", {
            username: String(fields.get("username")).trim(),
            password: next,
          });
          saved("管理员已添加");
        } else if (action.kind === "password") {
          await request("/auth/password", "POST", {
            current_password: fields.get("current_password"),
            new_password: next,
          });
          saved("密码已修改，其他会话已退出");
        } else {
          await request(path + "/password", "POST", { new_password: next });
          saved("管理员密码已重置");
        }
      }}
    >
      {action.kind === "create" ? (
        <>
          <p>新账号将拥有超级管理员权限。请提醒对方首次登录后修改密码并开启两步验证。</p>
          <label>
            用户名
            <input
              name="username"
              required
              autoComplete="off"
              maxLength={64}
              pattern="[A-Za-z0-9._@\-]{1,64}"
              title="仅限英文字母、数字、点、下划线、@ 和短横线"
              placeholder="输入管理员用户名"
            />
          </label>
        </>
      ) : action.kind === "password" ? (
        <>
          <p>修改后保留当前会话，其他设备需重新登录。</p>
          {currentPassword()}
        </>
      ) : (
        <p>
          重置 <strong className="subject">{target?.username}</strong>{" "}
          的密码后，该管理员的所有会话将立即失效。
        </p>
      )}
      <PasswordField
        label={action.kind === "create" ? "初始密码" : "新密码"}
        name="new_password"
        fresh
      />
      <PasswordField
        label={action.kind === "create" ? "确认密码" : "确认新密码"}
        name="confirmation"
        fresh
      />
    </Dialog>
  );
}

export function Admins({
  admin,
  onAdminChange,
}: {
  admin: Admin;
  onAdminChange: (admin: Admin) => void;
}) {
  const list = useResource<{ admins: AdminRecord[] }>("/admins");
  const [action, setAction] = useState<Action>();
  const toast = useToast();
  const refreshed = list.data?.admins.find((item) => item.id === admin.id);
  useEffect(() => {
    if (refreshed) onAdminChange(refreshed);
  }, [refreshed, onAdminChange]);
  const enabled = admin.totp_enabled;
  return (
    <>
      <PageHead title="后台管理员" resource={list} />
      <section className="panel account-security">
        <div className="panel-head">
          <h2>当前账号安全</h2>
        </div>
        <div className="security-body">
          <div className="security-identity">
            <div className="avatar" aria-hidden="true">
              {admin.username.slice(0, 1).toUpperCase()}
            </div>
            <div>
              <strong className="subject">{admin.username}</strong>
              <small>{role(admin)}</small>
            </div>
          </div>
          <div className="security-state">
            两步验证 <FactorStatus enabled={enabled} />
          </div>
          <div className="actions">
            <button className="button" onClick={() => setAction({ kind: "password" })}>
              <Icon glyph={KeyRound} size={16} />
              修改密码
            </button>
            <button
              className={enabled ? "button" : "button primary"}
              onClick={() => setAction({ kind: enabled ? "disable" : "enable" })}
            >
              <Icon glyph={enabled ? ShieldOff : ShieldCheck} size={16} />
              {enabled ? "关闭两步验证" : "开启两步验证"}
            </button>
          </div>
        </div>
      </section>
      <section className="panel admin-list">
        <div className="panel-head">
          <h2>管理员列表</h2>
          <button className="button primary" onClick={() => setAction({ kind: "create" })}>
            <Icon glyph={UserPlus} size={16} />
            添加管理员
          </button>
        </div>
        {list.data && (
          <Table columns={["用户名", "角色", "两步验证", "创建时间", "操作"]}>
            {list.data.admins.map((target) => {
              const self = target.id === admin.id;
              return (
                <tr key={target.id}>
                  <td>
                    <span className="account-cell">
                      <strong title={target.username}>{target.username}</strong>
                      {self && <Badge tone="gold">当前</Badge>}
                    </span>
                  </td>
                  <td data-label="角色">{role(target)}</td>
                  <td data-label="两步验证">
                    <FactorStatus enabled={self ? enabled : target.totp_enabled} />
                  </td>
                  <td data-label="创建时间">{timestamp(target.created_at)}</td>
                  <td>
                    {self ? (
                      <small>请在上方管理账号安全</small>
                    ) : (
                      <div className="actions">
                        <button
                          className="text-button"
                          onClick={() => setAction({ kind: "reset", target })}
                        >
                          重置密码
                        </button>
                        {target.totp_enabled && (
                          <button
                            className="text-button"
                            onClick={() => setAction({ kind: "emergency", target })}
                          >
                            关闭 2FA
                          </button>
                        )}
                        <button
                          className="text-button destructive"
                          onClick={() => setAction({ kind: "delete", target })}
                        >
                          删除
                        </button>
                      </div>
                    )}
                  </td>
                </tr>
              );
            })}
          </Table>
        )}
      </section>
      {action && (
        <AdminDialog
          action={action}
          close={() => setAction(undefined)}
          saved={(message, updated) => {
            if (updated) onAdminChange(updated);
            toast(message);
            list.refresh();
          }}
        />
      )}
    </>
  );
}
