export type Tier = "free" | "pro" | "unlimited";
export type UserStatus = "active" | "flagged" | "banned";

export interface Admin {
  id: string;
  username: string;
  role: string;
  totp_enabled: boolean;
}

export interface AdminRecord extends Admin {
  created_at: number;
}

export type LoginResult =
  | { admin: Admin }
  | {
      totp_required: true;
      challenge_token: string;
      username: string;
      expires_in: number;
    };

export interface TotpSetup {
  secret: string;
  otpauth_uri: string;
  setup_token: string;
  expires_in: number;
}

export interface Plan {
  plan_tier: Tier;
  max_devices: number;
  relay_bw_mbps: number;
  ai_enabled: boolean;
}

export interface User extends Plan {
  id: string;
  email: string;
  display_name: string;
  bound_devices: number;
  status: UserStatus;
  created_at: number;
  last_login_at: number | null;
}

export interface Device {
  device_id: string;
  hostname: string;
  os_family: string;
  os_version: string;
  app_version: string;
  relay_node: string;
  last_seen_at: number | null;
  created_at: number | null;
  online: boolean;
  revoked: boolean;
  owner_banned: boolean;
  owner: { id: string; email: string | null } | null;
}

export interface Audit {
  id: number;
  actor_kind: string;
  actor_id: string;
  action: string;
  target_id: string;
  detail_json: string;
  created_at: number;
}

export interface Activity {
  online_devices: number;
  active_routes: number;
  draining: boolean;
}

export interface Overview extends Activity {
  total_users: number;
  new_users_today: number;
  paid_users: number;
  total_devices: number;
  concurrent_sessions: number;
  os_distribution: { os_family: string; count: number }[];
  recent_audit: Audit[];
}

export interface Relay extends Activity {
  node: string;
  stun: string[];
  turn: string[];
}

export interface Settings {
  registration_mode: "open" | "invite" | "closed";
  guest_turn_policy: "deny" | "limited" | "allow";
  latest_client_ver: string;
  min_client_ver: string;
}

export interface Invite {
  code: string;
  default_tier: Tier;
  max_uses: number;
  used_count: number;
  expires_at: number | null;
  created_at: number;
  created_by: string;
}

export type UsersPage = { users: User[]; total: number };
export type DevicesPage = { devices: Device[]; total: number };
export type AuditPage = { logs: Audit[]; total: number; page: number; page_size: number };
