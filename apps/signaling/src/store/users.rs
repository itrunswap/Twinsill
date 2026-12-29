use super::rows;
use crate::api::{Api, Fault, text};
use nexdesk_directory::token_bytes;
use ring::signature;
use rusqlite::{Connection, OptionalExtension, params};
use serde::Deserialize;
use serde_json::{Value, json};

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Binding {
    alias: Option<String>,
    group_name: Option<String>,
    unattended: Option<bool>,
}

impl Binding {
    fn validate(&self) -> Api<()> {
        if let Some(alias) = &self.alias
            && !alias.is_empty()
        {
            text(alias, 128)?;
        }
        if let Some(group) = &self.group_name {
            text(group, 128)?;
        }
        Ok(())
    }
}

#[derive(Deserialize)]
pub struct BindProof {
    pub device_id: String,
    nonce: String,
    signature: String,
    #[serde(default)]
    force_transfer: bool,
    #[serde(flatten)]
    binding: Binding,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct VaultItem {
    fingerprint: String,
    ciphertext: String,
    nonce: String,
    expected_revision: Option<u64>,
}

pub trait Users {
    fn devices(&self, user: &str) -> Api<Vec<Value>>;
    fn challenge(&self, user: &str, device: &str, nonce: &str) -> Api<()>;
    fn bind(&self, user: &str, origin: &str, proof: BindProof) -> Api<Option<String>>;
    fn patch_binding(&self, user: &str, device: &str, fields: Binding) -> Api<()>;
    fn unbind(&self, user: &str, device: &str) -> Api<()>;
    fn vault(&self, user: &str, device: &str) -> Api<Value>;
    fn put_vault(&self, user: &str, device: &str, item: VaultItem) -> Api<u64>;
    fn delete_vault(&self, user: &str, device: &str) -> Api<()>;
}

fn owned(db: &Connection, user: &str, device: &str) -> Api<()> {
    let is_owner = "SELECT EXISTS(SELECT 1
             FROM user_device_bindings
             WHERE user_id=?1 AND device_id=?2)";
    if !db.query_row(is_owner, [user, device], |r| r.get::<_, bool>(0))? {
        return Err(Fault::missing());
    }
    Ok(())
}

impl Users for Connection {
    fn devices(&self, user: &str) -> Api<Vec<Value>> {
        let list_devices =
            "SELECT d.id, b.alias, b.group_name, b.unattended, b.bound_at, d.hostname, d.os_family,
                 d.os_version, d.app_version, d.relay_node, d.last_seen_at, d.revoked, v.revision,
                 d.fingerprint
             FROM user_device_bindings b JOIN device d ON b.device_id=d.id
             LEFT JOIN user_vault_items v ON v.device_id=d.id AND v.user_id=b.user_id
             WHERE b.user_id=?1
             ORDER BY b.bound_at, d.id";
        rows(self, list_devices, [user], |r| {
            let revision = r.get::<_, Option<u64>>(12)?;
            Ok(json!({
                "device_id": r.get::<_, String>(0)?,
                "alias": r.get::<_, String>(1)?,
                "group_name": r.get::<_, String>(2)?,
                "unattended": r.get::<_, bool>(3)?,
                "bound_at": r.get::<_, i64>(4)?,
                "hostname": r.get::<_, String>(5)?,
                "os_family": r.get::<_, String>(6)?,
                "os_version": r.get::<_, String>(7)?,
                "app_version": r.get::<_, String>(8)?,
                "relay_node": r.get::<_, String>(9)?,
                "last_seen_at": r.get::<_, Option<i64>>(10)?,
                "revoked": r.get::<_, bool>(11)?,
                "has_vault": revision.is_some(),
                "revision": revision,
                "fingerprint": r.get::<_, String>(13)?,
            }))
        })
    }

    fn challenge(&self, user: &str, device: &str, nonce: &str) -> Api<()> {
        let replace_nonce =
            "INSERT INTO bind_challenges(user_id, device_id, nonce, expires_at) SELECT ?1, id,?3,
                 unixepoch()+300
             FROM device
             WHERE id=?2 AND revoked=0
             ON CONFLICT(user_id, device_id) DO UPDATE
             SET nonce=excluded.nonce, expires_at=excluded.expires_at";
        self.execute(
            "DELETE FROM bind_challenges WHERE expires_at<=unixepoch()",
            [],
        )?;
        if self.execute(replace_nonce, [user, device, nonce])? == 0 {
            return Err(Fault::missing());
        }
        Ok(())
    }

    fn bind(&self, user: &str, origin: &str, proof: BindProof) -> Api<Option<String>> {
        let key_for_nonce = "SELECT d.registration_key
             FROM bind_challenges c JOIN device d ON d.id=c.device_id
             WHERE c.user_id=?1 AND c.device_id=?2 AND c.nonce=?3 AND c.expires_at>unixepoch() AND
                 d.revoked=0";
        let at_capacity = "SELECT (SELECT count(*)
             FROM user_device_bindings
             WHERE user_id=?1)>=max_devices
             FROM users
             WHERE id=?1";
        let add_binding = "INSERT INTO user_device_bindings(device_id, user_id, bound_at)
             VALUES(?1,?2, unixepoch())";
        let device = proof.device_id;
        proof.binding.validate()?;
        let invalid = || Fault::denied("invalid_proof");
        let key = self
            .query_row(key_for_nonce, params![user, device, proof.nonce], |r| {
                r.get::<_, String>(0)
            })
            .optional()?
            .ok_or_else(invalid)?;
        let key = token_bytes::<32>(&key).ok_or_else(invalid)?;
        let signed = token_bytes::<64>(&proof.signature).ok_or_else(invalid)?;
        let message = format!(
            "nexdesk/directory/bind/v1\n{origin}\n{user}\n{device}\n{}",
            proof.nonce
        );
        signature::UnparsedPublicKey::new(&signature::ED25519, key)
            .verify(message.as_bytes(), &signed)
            .map_err(|_| invalid())?;
        let previous = self
            .query_row(
                "SELECT user_id FROM user_device_bindings WHERE device_id=?1",
                [&device],
                |r| r.get::<_, String>(0),
            )
            .optional()?;
        if previous.is_some() && (!proof.force_transfer || previous.as_deref() == Some(user)) {
            return Err(Fault::conflict("already_bound"));
        }
        if self.query_row(at_capacity, [user], |r| r.get::<_, bool>(0))? {
            return Err(Fault::denied("quota_exceeded"));
        }
        if let Some(old) = &previous {
            self.unbind(old, &device)?;
        }
        self.execute("DELETE FROM bind_challenges WHERE device_id=?1", [&device])?;
        self.execute(add_binding, params![device, user])?;
        self.patch_binding(user, &device, proof.binding)?;
        Ok(previous)
    }

    fn patch_binding(&self, user: &str, device: &str, b: Binding) -> Api<()> {
        let update_binding = "UPDATE user_device_bindings
             SET alias=COALESCE(?3, alias), group_name=COALESCE(?4, group_name),
                 unattended=COALESCE(?5, unattended)
             WHERE user_id=?1 AND device_id=?2";
        b.validate()?;
        if self.execute(
            update_binding,
            params![user, device, b.alias, b.group_name, b.unattended],
        )? == 0
        {
            return Err(Fault::missing());
        }
        Ok(())
    }

    fn unbind(&self, user: &str, device: &str) -> Api<()> {
        // The same trigger also clears ciphertext on device pruning.
        if self.execute(
            "DELETE FROM user_device_bindings WHERE user_id=?1 AND device_id=?2",
            [user, device],
        )? == 0
        {
            return Err(Fault::missing());
        }
        self.execute("DELETE FROM bind_challenges WHERE device_id=?1", [device])?;
        Ok(())
    }

    fn vault(&self, user: &str, device: &str) -> Api<Value> {
        let read_item = "SELECT fingerprint, CAST(ciphertext AS TEXT), CAST(nonce AS TEXT), revision, updated_at
             FROM user_vault_items
             WHERE user_id=?1 AND device_id=?2";
        owned(self, user, device)?;
        self.query_row(read_item, [user, device], |r| {
            Ok(json!({
                "device_id": device,
                "fingerprint": r.get::<_, String>(0)?,
                "ciphertext": r.get::<_, String>(1)?,
                "nonce": r.get::<_, String>(2)?,
                "revision": r.get::<_, u64>(3)?,
                "updated_at": r.get::<_, i64>(4)?,
            }))
        })
        .optional()?
        .ok_or_else(Fault::missing)
    }

    fn put_vault(&self, user: &str, device: &str, item: VaultItem) -> Api<u64> {
        let save_item =
            "INSERT INTO user_vault_items(user_id, device_id, fingerprint, ciphertext, nonce,
                 updated_at)
             VALUES(?1,?2,?3,?4,?5, unixepoch())
             ON CONFLICT(user_id, device_id) DO UPDATE
             SET fingerprint=excluded.fingerprint, ciphertext=excluded.ciphertext,
                 nonce=excluded.nonce, updated_at=excluded.updated_at, revision=revision+1";
        owned(self, user, device)?;
        text(&item.fingerprint, 256)?;
        text(&item.ciphertext, 64 * 1024)?;
        text(&item.nonce, 256)?;
        let current = self
            .query_row(
                "SELECT revision FROM user_vault_items WHERE user_id=?1 AND device_id=?2",
                [user, device],
                |r| r.get::<_, u64>(0),
            )
            .optional()?
            .unwrap_or(0);
        if item.expected_revision.is_some_and(|rev| rev != current) {
            return Err(Fault::conflict("revision_conflict"));
        }
        self.execute(
            save_item,
            params![
                user,
                device,
                item.fingerprint,
                item.ciphertext.as_bytes(),
                item.nonce.as_bytes()
            ],
        )?;
        Ok(current + 1)
    }

    fn delete_vault(&self, user: &str, device: &str) -> Api<()> {
        owned(self, user, device)?;
        self.execute(
            "DELETE FROM user_vault_items WHERE user_id=?1 AND device_id=?2",
            [user, device],
        )?;
        Ok(())
    }
}
