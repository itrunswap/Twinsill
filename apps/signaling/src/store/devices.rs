use super::{DeviceCache, Enrollment, NEW_DEVICES_PER_HOUR, Registry, Result};
use nexdesk_core::{DeviceId, rate_limit_key};
use ring::rand::{SecureRandom, SystemRandom};
use rusqlite::{Connection, OptionalExtension, params};
use serde::Deserialize;
use std::{io, net::IpAddr};

#[derive(Default, Deserialize)]
#[serde(default)]
pub(crate) struct HostMeta {
    hostname: String,
    os_family: String,
    os_version: String,
    app_version: String,
}

impl HostMeta {
    pub fn parse(bytes: &[u8]) -> Option<Self> {
        if bytes.len() > 1024 {
            return None;
        }
        let mut meta: Self = serde_json::from_slice(bytes).ok()?;
        for text in [
            &mut meta.hostname,
            &mut meta.os_family,
            &mut meta.os_version,
            &mut meta.app_version,
        ] {
            text.retain(|c| !c.is_control());
        }
        Some(meta)
    }
}

#[cfg(test)]
#[test]
fn metadata_limit_is_on_decoded_bytes_and_controls_are_removed() {
    let mut bytes = br#"{"hostname":"a\nb","os_family":"Mac\u0000"}"#.to_vec();
    bytes.resize(1024, b' ');
    let meta = HostMeta::parse(&bytes).unwrap();
    assert_eq!(
        (meta.hostname.as_str(), meta.os_family.as_str()),
        ("ab", "Mac")
    );
    bytes.push(b' ');
    assert!(HostMeta::parse(&bytes).is_none());
    assert!(HostMeta::parse(b"not-json").is_none());
}

fn seen(db: &Connection, device: &str, meta: Option<HostMeta>) -> rusqlite::Result<()> {
    if let Some(meta) = meta {
        db.execute("UPDATE device SET last_seen_at=unixepoch(), hostname=?2, os_family=?3, os_version=?4, app_version=?5 WHERE id=?1",
            params![device,meta.hostname,meta.os_family,meta.os_version,meta.app_version])?;
    } else {
        db.execute(
            "UPDATE device SET last_seen_at=unixepoch() WHERE id=?1",
            [device],
        )?;
    }
    Ok(())
}

impl Registry {
    #[cfg(test)]
    pub fn register(
        &self,
        key: &str,
        identity: &str,
        can_enroll: bool,
        source: IpAddr,
    ) -> Result<Enrollment> {
        self.register_host(key, identity, can_enroll, source, None)
    }

    pub fn register_host(
        &self,
        key: &str,
        identity: &str,
        can_enroll: bool,
        source: IpAddr,
        meta: Option<HostMeta>,
    ) -> Result<Enrollment> {
        let mut database = self
            .database
            .lock()
            .map_err(|_| io::Error::other("registry unavailable"))?;
        let transaction =
            database.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        let saved = transaction
            .query_row(
                "SELECT d.id, d.fingerprint, d.revoked OR COALESCE(u.status='banned',0)
                 FROM device d LEFT JOIN user_device_bindings b ON b.device_id=d.id
                 LEFT JOIN users u ON u.id=b.user_id WHERE d.registration_key=?1",
                [key],
                |row| {
                    Ok((
                        row.get::<_, String>(0)?,
                        row.get::<_, String>(1)?,
                        row.get::<_, bool>(2)?,
                    ))
                },
            )
            .optional()?;
        if let Some((device, fingerprint, revoked)) = saved {
            return if fingerprint == identity && !revoked {
                seen(&transaction, &device, meta)?;
                transaction.commit()?;
                self.mark_registered(device.parse()?)
            } else {
                Ok(Enrollment::Denied)
            };
        }
        let size: u32 =
            transaction.query_row("SELECT COUNT(*) FROM device", [], |row| row.get(0))?;
        if size >= self.max_devices {
            return Ok(Enrollment::Limited);
        }
        // Charge only new identities, atomically with insertion, even across restarts.
        let source = rate_limit_key(source).to_string();
        // Return the quota even on the keyless retry after a lost reply.
        // Do not request a new one-shot key until a slot is available.
        let recent: u32 = transaction.query_row(
            "SELECT COUNT(*) FROM enrollment_log WHERE source=?1 AND created_at > unixepoch()-3600",
            [&source],
            |row| row.get(0),
        )?;
        if recent >= NEW_DEVICES_PER_HOUR {
            return Ok(Enrollment::Limited);
        }
        if !can_enroll {
            return Ok(Enrollment::KeyRequired);
        }
        transaction.execute(
            "DELETE FROM enrollment_log WHERE created_at <= unixepoch()-3600",
            [],
        )?;
        let random = SystemRandom::new();
        for _ in 0..16 {
            let mut bytes = [0; 8];
            random
                .fill(&mut bytes)
                .map_err(|_| io::Error::other("randomness unavailable"))?;
            let id = format!("{:09}", u64::from_le_bytes(bytes) % 1_000_000_000);
            let inserted = transaction.execute(
                "INSERT INTO device (id, registration_key, fingerprint, created_at) VALUES (?1, ?2, ?3, unixepoch())
                 ON CONFLICT(id) DO NOTHING",
                params![id, key, identity],
            )?;
            if inserted == 1 {
                transaction.execute(
                    "INSERT INTO enrollment_log(source, created_at) VALUES (?1, unixepoch())",
                    [&source],
                )?;
                seen(&transaction, &id, meta)?;
                transaction.commit()?;
                return self.mark_registered(id.parse()?);
            }
        }
        Err(io::Error::other("failed to allocate a device ID").into())
    }

    fn mark_registered(&self, device: DeviceId) -> Result<Enrollment> {
        self.cache
            .write()
            .map_err(|_| io::Error::other("cache unavailable"))?
            .revoked
            .insert(device.clone(), false);
        Ok(Enrollment::Registered(device))
    }

    pub fn unban(&self, device: &DeviceId) -> Result<bool> {
        let database = self
            .database
            .lock()
            .map_err(|_| io::Error::other("registry unavailable"))?;
        let changed = database.execute(
            "UPDATE device SET revoked=0, revoked_at=NULL WHERE id=?1",
            [device.to_string()],
        )?;
        self.reload(&database, DeviceCache::version(&database)?)?;
        Ok(changed == 1)
    }

    pub fn revoke(&self, device: &DeviceId) -> Result<bool> {
        let database = self
            .database
            .lock()
            .map_err(|_| io::Error::other("registry unavailable"))?;
        let changed = database.execute(
            "UPDATE device SET revoked = 1, revoked_at = COALESCE(revoked_at, unixepoch()) WHERE id = ?1",
            [device.to_string()],
        )?;
        if changed == 1 {
            self.cache
                .write()
                .map_err(|_| io::Error::other("cache unavailable"))?
                .revoked
                .insert(device.clone(), true);
        }
        Ok(changed == 1)
    }

    pub fn prune_revoked(&self, days: u32) -> Result<usize> {
        let database = self
            .database
            .lock()
            .map_err(|_| io::Error::other("registry unavailable"))?;
        let count = database.execute(
            "DELETE FROM device WHERE revoked != 0 AND revoked_at <= unixepoch() - ?1 * 86400",
            [days],
        )?;
        self.reload(&database, DeviceCache::version(&database)?)?;
        Ok(count)
    }
}
