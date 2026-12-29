import { useState } from "react";
import { Ban, KeyRound, Sparkles, ShieldCheck, SlidersHorizontal } from "lucide-react";
import { request } from "../api.ts";
import { useList } from "../hooks.ts";
import {
  bandwidth,
  banAction,
  defaultPlan,
  quota,
  share,
  statusNames,
  tiers,
  timestamp,
  unlimited,
} from "../model.ts";
import type { Tier, User, UsersPage } from "../types.ts";
import {
  Badge,
  CopyButton,
  Dialog,
  Filters,
  Icon,
  Id,
  PageHead,
  Pagination,
  Select,
  Table,
  TierBadge,
  useToast,
} from "../ui.tsx";

function EditPlan({
  user,
  onClose,
  onSaved,
}: {
  user: User;
  onClose: () => void;
  onSaved: () => void;
}) {
  const [tier, setTier] = useState(user.plan_tier);
  const [devices, setDevices] = useState(String(user.max_devices));
  const [mbps, setMbps] = useState(String(user.relay_bw_mbps));
  const [ai, setAi] = useState(user.ai_enabled);
  function choose(value: string) {
    const plan = defaultPlan(value as Tier);
    setTier(plan.plan_tier);
    setDevices(String(plan.max_devices));
    setMbps(String(plan.relay_bw_mbps));
    setAi(plan.ai_enabled);
  }
  return (
    <Dialog
      title="编辑套餐与配额"
      submit="保存更改"
      onClose={onClose}
      onSubmit={async () => {
        await request("/users/" + encodeURIComponent(user.id), "PATCH", {
          plan_tier: tier,
          max_devices: Number(devices),
          relay_bw_mbps: Number(mbps),
          ai_enabled: ai,
        });
        onSaved();
      }}
    >
      <p className="subject">
        {user.display_name} · {user.email}
      </p>
      <label>
        套餐档位
        <Select label="套餐档位" value={tier} options={tiers} onChange={choose} />
      </label>
      <div className="form-row">
        <label>
          设备上限
          <input
            required
            type="number"
            min={0}
            max={4294967295}
            value={devices}
            onChange={(e) => setDevices(e.target.value)}
          />
        </label>
        <label>
          中继带宽（Mbps）
          <input
            required
            type="number"
            min={0}
            max={4294967295}
            value={mbps}
            onChange={(e) => setMbps(e.target.value)}
          />
        </label>
      </div>
      <small>
        切换套餐会载入默认配额。带宽为 0 时无套餐限速。
        {Number(devices) === unlimited && "当前设备配额不限。"}
      </small>
      <label className="switch-field">
        <span>AI 托管</span>
        <input
          type="checkbox"
          role="switch"
          checked={ai}
          onChange={(e) => setAi(e.target.checked)}
        />
      </label>
    </Dialog>
  );
}

function Quota({ user }: { user: User }) {
  const { bound_devices: used, max_devices: max } = user;
  const percent = share(used, max);
  return (
    <div className="quota">
      <span>{quota(used, max)}</span>
      {max !== unlimited && (
        <span className="meter">
          <span style={{ width: percent + "%" }} />
        </span>
      )}
    </div>
  );
}

type ResetCode = { reset_code: string; expires_at: number };

export function Users() {
  const list = useList<UsersPage>("/users");
  const [editor, setEditor] = useState<User>();
  const [target, setTarget] = useState<User>();
  const [resetUser, setResetUser] = useState<User>();
  const [issued, setIssued] = useState<ResetCode & { email: string }>();
  const toast = useToast();
  const data = list.data;
  const action = banAction(target?.status === "banned");
  return (
    <>
      <PageHead title="注册用户管理" resource={list} />
      <section className="panel">
        <Filters
          list={list}
          placeholder="搜索邮箱、昵称或用户 ID"
          fields={[
            ["tier", "全部套餐", tiers],
            ["status", "全部状态", statusNames],
          ]}
        />
        {data && (
          <>
            <Table
              columns={[
                "账号与邮箱",
                "套餐",
                "绑定设备 / 配额",
                "中继带宽",
                "AI 托管",
                "账号状态",
                "治理操作",
              ]}
              empty={data.users.length ? undefined : "没有符合条件的用户"}
            >
              {data.users.map((user) => {
                const banned = user.status === "banned";
                return (
                  <tr key={user.id}>
                    <td>
                      <div className="account-cell">
                        <span className="avatar">
                          {user.display_name.slice(0, 1).toUpperCase()}
                        </span>
                        <div className="stack">
                          <strong title={user.display_name}>{user.display_name}</strong>
                          <span title={user.email}>{user.email}</span>
                          <Id value={user.id} copy />
                        </div>
                      </div>
                    </td>
                    <td>
                      <TierBadge tier={user.plan_tier} />
                    </td>
                    <td>
                      <Quota user={user} />
                    </td>
                    <td className="num">{bandwidth(user.relay_bw_mbps)}</td>
                    <td>
                      <span className={user.ai_enabled ? "ai active" : "ai"}>
                        <Icon glyph={Sparkles} size={14} />
                        {user.ai_enabled ? "开启" : "关闭"}
                      </span>
                    </td>
                    <td>
                      <Badge
                        tone={{ active: "green", flagged: "gold", banned: "red" }[user.status]}
                      >
                        {statusNames[user.status]}
                      </Badge>
                    </td>
                    <td>
                      <div className="actions">
                        <button className="text-button" onClick={() => setEditor(user)}>
                          <Icon glyph={SlidersHorizontal} size={14} />
                          配额
                        </button>
                        <button
                          className="icon-button"
                          title="重置密码"
                          aria-label="重置密码"
                          disabled={banned}
                          onClick={() => setResetUser(user)}
                        >
                          <Icon glyph={KeyRound} size={16} />
                        </button>
                        <button
                          className={banned ? "text-button positive" : "text-button destructive"}
                          onClick={() => setTarget(user)}
                        >
                          <Icon glyph={banned ? ShieldCheck : Ban} size={14} />
                          {banAction(banned).label}
                        </button>
                      </div>
                    </td>
                  </tr>
                );
              })}
            </Table>
            <Pagination total={data.total} list={list} />
          </>
        )}
      </section>
      {editor && (
        <EditPlan
          user={editor}
          onClose={() => setEditor(undefined)}
          onSaved={() => {
            list.refresh();
            toast("用户配额已保存");
          }}
        />
      )}
      {resetUser && (
        <Dialog
          title="为用户签发重置码？"
          submit="确认签发"
          danger
          onClose={() => setResetUser(undefined)}
          onSubmit={async () => {
            const code = await request<ResetCode>(
              `/users/${encodeURIComponent(resetUser.id)}/reset-code`,
              "POST",
            );
            setIssued({ ...code, email: resetUser.email });
          }}
        >
          <p className="subject">
            {resetUser.display_name} · {resetUser.email}
          </p>
          <p>请先核实用户身份。新码有效期为 24 小时，签发后旧码立即失效。</p>
          <p>用户重设密码后，旧云金库密码将被清空，所有旧会话将退出。设备绑定关系保留。</p>
        </Dialog>
      )}
      {issued && (
        <Dialog title="一次性重置码" submit="完成" onClose={() => setIssued(undefined)}>
          <p className="subject">{issued.email}</p>
          <div className="reset-code">
            <code>{issued.reset_code}</code>
            <CopyButton label="复制重置码" value={issued.reset_code} />
          </div>
          <small>有效至 {timestamp(issued.expires_at)}，请通过安全渠道交给用户。</small>
          <p>重置码仅显示一次；用户重设密码后将自动清空其旧云金库密码，设备绑定关系保留。</p>
        </Dialog>
      )}
      {target && (
        <Dialog
          title={action.label + "用户"}
          submit={"确认" + action.label}
          danger={action.path === "ban"}
          onClose={() => setTarget(undefined)}
          onSubmit={async () => {
            await request(`/users/${encodeURIComponent(target.id)}/${action.path}`, "POST");
            list.refresh();
            toast("用户已" + action.label);
          }}
        >
          <p className="subject">
            {target.display_name} · {target.email}
          </p>
          <p>
            {action.path === "ban"
              ? "封禁将立即吊销该用户在所有终端的会话，使待领取的登录授权失效，并强制其名下在线设备下线。"
              : "解封后该用户可以重新登录。单独封禁的设备仍将保持封禁。"}
          </p>
        </Dialog>
      )}
    </>
  );
}
