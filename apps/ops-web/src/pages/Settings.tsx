import { useState } from "react";
import { Plus, Save, Settings2, Ticket, Trash2 } from "lucide-react";
import { request } from "../api.ts";
import { useResource, useTask } from "../hooks.ts";
import { count, tiers, timestamp } from "../model.ts";
import type { Invite, Settings } from "../types.ts";
import {
  Alert,
  Badge,
  CopyButton,
  Dialog,
  Icon,
  Loading,
  PageHead,
  Select,
  Table,
  TierBadge,
  useToast,
} from "../ui.tsx";

function Choices<T extends string>({
  name,
  label,
  options,
  value,
  onChange,
}: {
  name: string;
  label: string;
  options: Record<T, string>;
  value: T;
  onChange: (key: T) => void;
}) {
  return (
    <fieldset>
      <legend>{label}</legend>
      <div className="choices">
        {(Object.keys(options) as T[]).map((key) => (
          <label key={key}>
            <input
              type="radio"
              name={name}
              checked={value === key}
              onChange={() => onChange(key)}
            />
            <span>{options[key]}</span>
          </label>
        ))}
      </div>
    </fieldset>
  );
}

function Policy({ settings, onSave }: { settings: Settings; onSave: () => void }) {
  const [form, setForm] = useState(settings);
  const { run, busy, error } = useTask();
  const toast = useToast();
  return (
    <form
      className="panel policy"
      onSubmit={(e) => {
        e.preventDefault();
        void run(async () => {
          const saved = await request<Settings>("/settings", "PATCH", form);
          setForm(saved);
          toast("平台策略已保存");
          onSave();
        });
      }}
    >
      <div className="panel-head">
        <h2>
          <Icon glyph={Settings2} />
          平台策略
        </h2>
        <button className="button primary" disabled={busy}>
          <Icon glyph={Save} size={15} />
          {busy ? "正在保存" : "保存策略"}
        </button>
      </div>
      <div className="policy-body">
        <div>
          <Choices
            name="registration_mode"
            label="用户注册方式"
            value={form.registration_mode}
            options={{ open: "开放注册", invite: "仅邀请码", closed: "关闭注册" }}
            onChange={(registration_mode) => setForm({ ...form, registration_mode })}
          />
          <small>
            {
              {
                open: "所有用户均可自主注册。",
                invite: "新用户须持有效邀请码注册。",
                closed: "暂停新账号注册，已有账号可正常登录。",
              }[form.registration_mode]
            }
          </small>
        </div>
        <div>
          <Choices
            name="guest_turn_policy"
            label="访客 TURN 策略"
            value={form.guest_turn_policy}
            options={{ deny: "拒绝", limited: "限时", allow: "允许" }}
            onChange={(guest_turn_policy) => setForm({ ...form, guest_turn_policy })}
          />
          <small>
            {
              {
                deny: "不向访客签发中继凭据。",
                limited: "向访客签发有效期为 120 秒的中继凭据。",
                allow: "向访客签发有效期为 900 秒的中继凭据。",
              }[form.guest_turn_policy]
            }
          </small>
        </div>
        {(["latest_client_ver", "min_client_ver"] as const).map((field) => (
          <label key={field}>
            {field === "latest_client_ver" ? "最新客户端版本" : "最低客户端版本"}
            <input
              required
              maxLength={64}
              pattern={"[A-Za-z0-9.+\\-]+"}
              title="仅可使用英文字母、数字、点、加号与连字符"
              value={form[field]}
              onChange={(e) => setForm({ ...form, [field]: e.target.value })}
            />
          </label>
        ))}
      </div>
      <Alert message={error} />
    </form>
  );
}

function CreateInvite({ close, onSaved }: { close: () => void; onSaved: (code: string) => void }) {
  const [tier, setTier] = useState("free");
  const [uses, setUses] = useState("1");
  const [days, setDays] = useState("7");
  return (
    <Dialog
      title="生成邀请码"
      submit="生成邀请码"
      onClose={close}
      onSubmit={async () => {
        const result = await request<{ code: string }>("/invites", "POST", {
          default_tier: tier,
          max_uses: Number(uses),
          expires_in_days: days ? Number(days) : undefined,
        });
        onSaved(result.code);
      }}
    >
      <label>
        默认套餐
        <Select label="默认套餐" value={tier} options={tiers} onChange={setTier} />
      </label>
      <div className="form-row">
        <label>
          最大使用次数
          <input
            type="number"
            required
            min={1}
            max={4294967295}
            value={uses}
            onChange={(e) => setUses(e.target.value)}
          />
        </label>
        <label>
          有效天数
          <input
            type="number"
            min={1}
            max={4294967295}
            placeholder="留空则永久有效"
            value={days}
            onChange={(e) => setDays(e.target.value)}
          />
        </label>
      </div>
      <small>有效天数留空时，邀请码将持续有效，直到用完或被删除。</small>
    </Dialog>
  );
}

function InvitePool() {
  const { data, refresh, error, loading, updated } = useResource<{ invites: Invite[] }>(
    "/invites",
    60_000,
  );
  const [dialog, setDialog] = useState<"create" | Invite>();
  const [created, setCreated] = useState("");
  const toast = useToast();
  return (
    <section className="panel invite-pool">
      <div className="panel-head">
        <h2>
          <Icon glyph={Ticket} />
          邀请码池{data && <Badge>{count(data.invites.length)}</Badge>}
        </h2>
        <button className="button" onClick={() => setDialog("create")}>
          <Icon glyph={Plus} size={16} />
          生成邀请码
        </button>
      </div>
      <Alert message={error} retry={refresh} />
      {!data && loading && <Loading />}
      {data && (
        <Table
          columns={["邀请码", "默认套餐", "使用次数", "有效期至", "状态", "操作"]}
          empty={data.invites.length ? undefined : "暂无邀请码"}
        >
          {data.invites.map((invite) => {
            const expired = invite.expires_at !== null && invite.expires_at <= (updated ?? 0);
            const used = invite.used_count >= invite.max_uses;
            return (
              <tr key={invite.code} className={created === invite.code ? "highlight" : ""}>
                <td>
                  <span className="id">
                    <code>{invite.code}</code>
                    <CopyButton label="复制邀请码" value={invite.code} />
                  </span>
                </td>
                <td>
                  <TierBadge tier={invite.default_tier} />
                </td>
                <td>
                  {count(invite.used_count)} / {count(invite.max_uses)}
                </td>
                <td>{invite.expires_at === null ? "永久有效" : timestamp(invite.expires_at)}</td>
                <td>
                  <Badge tone={expired || used ? "muted" : "green"}>
                    {expired ? "已过期" : used ? "已用完" : "可使用"}
                  </Badge>
                </td>
                <td>
                  <button className="text-button destructive" onClick={() => setDialog(invite)}>
                    <Icon glyph={Trash2} size={14} />
                    删除
                  </button>
                </td>
              </tr>
            );
          })}
        </Table>
      )}
      {dialog === "create" ? (
        <CreateInvite
          close={() => setDialog(undefined)}
          onSaved={(code) => {
            setCreated(code);
            refresh();
            toast("邀请码已生成");
          }}
        />
      ) : (
        dialog && (
          <Dialog
            title="删除邀请码"
            danger
            submit="确认删除"
            onClose={() => setDialog(undefined)}
            onSubmit={async () => {
              await request("/invites/" + encodeURIComponent(dialog.code), "DELETE");
              refresh();
              toast("邀请码已删除");
            }}
          >
            <code className="subject">{dialog.code}</code>
            <p>删除后，此邀请码将立即失效，已注册的账号不受影响。</p>
          </Dialog>
        )
      )}
    </section>
  );
}

export function SettingsPage() {
  const policy = useResource<Settings>("/settings");
  const [revision, update] = useState(0);
  return (
    <>
      <PageHead
        title="平台设置"
        resource={{
          ...policy,
          refresh: () => {
            policy.refresh();
            update(revision + 1);
          },
        }}
      />
      {policy.data && (
        <Policy key={policy.updated} settings={policy.data} onSave={policy.refresh} />
      )}
      <InvitePool key={revision} />
    </>
  );
}
