use crate::api::{Api, Fault};
use argon2::{Argon2, PasswordHash, PasswordHasher, PasswordVerifier, password_hash::SaltString};
use ring::{
    hmac,
    rand::{SecureRandom, SystemRandom},
};
use std::time::{SystemTime, UNIX_EPOCH};
use subtle::ConstantTimeEq;
use tokio::sync::Semaphore;

static PASSWORD_JOBS: Semaphore = Semaphore::const_new(4);

pub fn validate_password(password: &str) -> Api<()> {
    if !(8..=1024).contains(&password.len()) {
        return Err(Fault::invalid());
    }
    Ok(())
}

fn bytes<const N: usize>() -> Api<[u8; N]> {
    let mut bytes = [0; N];
    SystemRandom::new()
        .fill(&mut bytes)
        .map_err(|_| Fault::busy())?;
    Ok(bytes)
}

pub fn user_code() -> Api<String> {
    const SYMBOLS: &[u8; 31] = b"ABCDEFGHJKMNPQRSTUVWXYZ23456789";
    let mut code = String::with_capacity(9);
    while code.len() < 8 {
        // Draw five bits per symbol, discarding the unused value to avoid modulo bias.
        let symbols = bytes::<16>()?
            .into_iter()
            .filter_map(|b| SYMBOLS.get(usize::from(b & 31)).copied())
            .map(char::from);
        code.extend(symbols.take(8 - code.len()));
    }
    code.insert(4, '-');
    Ok(code)
}

fn derive(password: &str) -> Api<String> {
    let salt = SaltString::encode_b64(&bytes::<16>()?).map_err(|_| Fault::busy())?;
    Argon2::default()
        .hash_password(password.as_bytes(), &salt)
        .map(|s| s.to_string())
        .map_err(|_| Fault::busy())
}

async fn work<T: Send + 'static>(task: impl FnOnce() -> Api<T> + Send + 'static) -> Api<T> {
    let permit = PASSWORD_JOBS.try_acquire().map_err(|_| Fault::limited())?;
    tokio::task::spawn_blocking(move || {
        let _permit = permit;
        task()
    })
    .await
    .map_err(|_| Fault::busy())?
}

pub async fn password_hash(password: String) -> Api<String> {
    validate_password(&password)?;
    work(move || derive(&password)).await
}

pub async fn verify(password: String, encoded: Option<String>) -> Api<String> {
    if password.len() > 1024 {
        return Err(Fault::unauthorized());
    }
    work(move || {
        let Some(encoded) = encoded else {
            // Unknown accounts still pay the cost of one password operation.
            derive(&password)?;
            return Err(Fault::unauthorized());
        };
        let hash = PasswordHash::new(&encoded).map_err(|_| Fault::unauthorized())?;
        Argon2::default()
            .verify_password(password.as_bytes(), &hash)
            .map_err(|_| Fault::unauthorized())?;
        Ok(encoded)
    })
    .await
}

const ALPHABET: &[u8; 32] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

pub fn secret() -> Api<String> {
    let mut out = String::new();
    let (mut bits, mut left) = (0u16, 0);
    for byte in bytes::<20>()? {
        bits = (bits << 8) | u16::from(byte);
        left += 8;
        while left >= 5 {
            left -= 5;
            out.push(ALPHABET[usize::from((bits >> left) & 31)] as char);
        }
    }
    Ok(out)
}

fn decode_secret(encoded: &str) -> Option<Vec<u8>> {
    let (mut bits, mut left) = (0u16, 0);
    let mut data = Vec::new();
    for c in encoded.trim_end_matches('=').bytes() {
        bits = (bits << 5) | ALPHABET.iter().position(|b| *b == c.to_ascii_uppercase())? as u16;
        left += 5;
        if left >= 8 {
            left -= 8;
            data.push((bits >> left) as u8);
        }
    }
    (data.len() >= 10 && left < 5 && bits & ((1 << left) - 1) == 0).then_some(data)
}

// RFC 6238, 30-second steps, SHA-1 and six decimal digits.
fn totp(key: &[u8], step: u64) -> String {
    let key = hmac::Key::new(hmac::HMAC_SHA1_FOR_LEGACY_USE_ONLY, key);
    let tag = hmac::sign(&key, &step.to_be_bytes());
    let mac = tag.as_ref();
    let start = (mac[19] & 15) as usize;
    let mut value = [0; 4];
    value.copy_from_slice(&mac[start..start + 4]);
    format!(
        "{:06}",
        (u32::from_be_bytes(value) & 0x7fff_ffff) % 1_000_000
    )
}

pub fn check_totp(secret: &str, code: &str) -> Api<u64> {
    let key = decode_secret(secret).ok_or_else(Fault::unauthorized)?;
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| Fault::busy())?
        .as_secs()
        / 30;
    let mut valid = None;
    for step in now.saturating_sub(1)..=now + 1 {
        if bool::from(totp(&key, step).as_bytes().ct_eq(code.as_bytes())) {
            valid = Some(step);
        }
    }
    valid.ok_or_else(Fault::unauthorized)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn rfc6238_sha1_vectors_and_base32() {
        let key = decode_secret("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ").unwrap();
        assert_eq!(totp(&key, 59 / 30), "287082");
        assert_eq!(totp(&key, 1111111109 / 30), "081804");
        let secret = secret().unwrap();
        assert_eq!(decode_secret(&secret).unwrap().len(), 20);
    }
}
