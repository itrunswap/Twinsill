//! Twinsill vault v1. The wire format is shared with apps/web/src/vault-crypto.ts.
use std::num::NonZeroU32;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as B64};
use ring::{
    aead::{AES_256_GCM, Aad, LessSafeKey, Nonce, UnboundKey},
    agreement::{self, ECDH_P256, EphemeralPrivateKey, UnparsedPublicKey},
    hkdf, pbkdf2,
    rand::{SecureRandom, SystemRandom},
};
use serde::{Deserialize, Serialize};
use zeroize::Zeroizing;

pub type Avk = Zeroizing<[u8; 32]>;

#[derive(Debug, thiserror::Error)]
#[error("invalid or unsupported vault data")]
pub struct VaultError;
type Result<T> = std::result::Result<T, VaultError>;

impl From<ring::error::Unspecified> for VaultError {
    fn from(_: ring::error::Unspecified) -> Self {
        Self
    }
}

#[derive(Serialize, Deserialize)]
pub struct WrappedVault {
    pub vault_kdf_ver: u32,
    pub vault_salt: String,
    pub wrapped_avk: String,
    pub wrapped_avk_iv: String,
}

#[derive(Serialize, Deserialize)]
pub struct EncryptedPassword {
    pub nonce: String,
    pub ciphertext: String,
}

#[derive(Serialize, Deserialize)]
struct Envelope {
    v: u8,
    ephemeral_pubkey: String,
    #[serde(flatten)]
    item: EncryptedPassword,
}

fn random<const N: usize>() -> Result<[u8; N]> {
    let mut bytes = [0; N];
    SystemRandom::new().fill(&mut bytes)?;
    Ok(bytes)
}

fn decode(s: &str) -> Result<Vec<u8>> {
    if s.is_empty() || s.len() > 16384 {
        return Err(VaultError);
    }
    B64.decode(s).map_err(|_| VaultError)
}

fn kek(password: &str, salt: &[u8; 16]) -> Avk {
    let mut key = Zeroizing::new([0; 32]);
    pbkdf2::derive(
        pbkdf2::PBKDF2_HMAC_SHA256,
        NonZeroU32::new(600_000).unwrap(),
        salt,
        password.as_bytes(),
        key.as_mut(),
    );
    key
}

fn aes(key: &Avk) -> Result<LessSafeKey> {
    Ok(LessSafeKey::new(UnboundKey::new(
        &AES_256_GCM,
        key.as_ref(),
    )?))
}

fn encrypt(key: &Avk, iv: [u8; 12], clear: &[u8], aad: &[u8]) -> Result<EncryptedPassword> {
    let mut data = Zeroizing::new(Vec::with_capacity(clear.len() + AES_256_GCM.tag_len()));
    data.extend_from_slice(clear);
    aes(key)?.seal_in_place_append_tag(
        Nonce::assume_unique_for_key(iv),
        Aad::from(aad),
        &mut *data,
    )?;
    Ok(EncryptedPassword {
        nonce: B64.encode(iv),
        ciphertext: B64.encode(&*data),
    })
}

fn decrypt(key: &Avk, nonce: &str, ciphertext: &str, aad: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    let mut data = Zeroizing::new(decode(ciphertext)?);
    let len = aes(key)?
        .open_in_place(
            Nonce::try_assume_unique_for_key(&decode(nonce)?)?,
            Aad::from(aad),
            &mut data,
        )?
        .len();
    data.truncate(len);
    Ok(data)
}

fn avk(bytes: Zeroizing<Vec<u8>>) -> Result<Avk> {
    Ok(Zeroizing::new(
        bytes.as_slice().try_into().map_err(|_| VaultError)?,
    ))
}

pub fn create_vault(password: &str) -> Result<(Avk, WrappedVault)> {
    let mut key = Zeroizing::new([0; 32]);
    SystemRandom::new().fill(key.as_mut())?;
    let wrapped = wrap_avk(&key, password)?;
    Ok((key, wrapped))
}

pub fn wrap_avk(key: &Avk, password: &str) -> Result<WrappedVault> {
    let salt = random()?;
    let item = encrypt(&kek(password, &salt), random()?, key.as_ref(), b"")?;
    Ok(WrappedVault {
        vault_kdf_ver: 1,
        vault_salt: B64.encode(salt),
        wrapped_avk: item.ciphertext,
        wrapped_avk_iv: item.nonce,
    })
}

pub fn unwrap_avk(vault: &WrappedVault, password: &str) -> Result<Avk> {
    if vault.vault_kdf_ver != 1 {
        return Err(VaultError);
    }
    let salt = decode(&vault.vault_salt)?
        .try_into()
        .map_err(|_| VaultError)?;
    avk(decrypt(
        &kek(password, &salt),
        &vault.wrapped_avk_iv,
        &vault.wrapped_avk,
        b"",
    )?)
}

fn aad(device: &str) -> String {
    format!("twinsill-vault-v1:{device}")
}

pub fn encrypt_device_password(
    key: &Avk,
    device: &str,
    password: &str,
) -> Result<EncryptedPassword> {
    encrypt(key, random()?, password.as_bytes(), aad(device).as_bytes())
}

pub fn decrypt_device_password(
    key: &Avk,
    device: &str,
    item: &EncryptedPassword,
) -> Result<Zeroizing<String>> {
    let bytes = decrypt(key, &item.nonce, &item.ciphertext, aad(device).as_bytes())?;
    Ok(Zeroizing::new(
        std::str::from_utf8(&bytes)
            .map_err(|_| VaultError)?
            .to_owned(),
    ))
}

/// ring owns the private key. A single exchange consumes it.
pub struct EphemeralKey {
    pub ephemeral_pubkey: String,
    private: EphemeralPrivateKey,
}

pub fn create_ephemeral_key() -> Result<EphemeralKey> {
    let private = EphemeralPrivateKey::generate(&ECDH_P256, &SystemRandom::new())?;
    Ok(EphemeralKey {
        ephemeral_pubkey: B64.encode(private.compute_public_key()?),
        private,
    })
}

const SPKI: &[u8] = b"\x30\x59\x30\x13\x06\x07\x2a\x86\x48\xce\x3d\x02\x01\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07\x03\x42\x00";

fn expand(secret: &[u8]) -> Result<Avk> {
    let prk = hkdf::Salt::new(hkdf::HKDF_SHA256, b"").extract(secret);
    let mut key = Zeroizing::new([0; 32]);
    prk.expand(&[b"twinsill-device-avk-v1"], &AES_256_GCM)?
        .fill(key.as_mut())?;
    Ok(key)
}

fn exchange(private: EphemeralPrivateKey, other: &str) -> Result<Avk> {
    let bytes = decode(other)?;
    let raw = bytes.strip_prefix(SPKI).unwrap_or(&bytes);
    if raw.len() != 65 || raw[0] != 4 {
        return Err(VaultError);
    }
    agreement::agree_ephemeral(private, &UnparsedPublicKey::new(&ECDH_P256, raw), expand)?
}

pub fn seal_avk(key: &Avk, other: &str) -> Result<String> {
    let pair = create_ephemeral_key()?;
    let cipher = exchange(pair.private, other)?;
    let envelope = Envelope {
        v: 1,
        ephemeral_pubkey: pair.ephemeral_pubkey,
        item: encrypt(&cipher, random()?, key.as_ref(), b"")?,
    };
    Ok(B64.encode(serde_json::to_vec(&envelope).map_err(|_| VaultError)?))
}

pub fn unseal_avk(pair: EphemeralKey, sealed: &str) -> Result<Avk> {
    let envelope: Envelope = serde_json::from_slice(&decode(sealed)?).map_err(|_| VaultError)?;
    if envelope.v != 1 {
        return Err(VaultError);
    }
    let cipher = exchange(pair.private, &envelope.ephemeral_pubkey)?;
    avk(decrypt(
        &cipher,
        &envelope.item.nonce,
        &envelope.item.ciphertext,
        b"",
    )?)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn web_crypto_v1_vectors() -> Result<()> {
        // Web Crypto createVault + encryptDevicePassword, getRandomValues = 00,01,...,47.
        let vault = WrappedVault {
            vault_kdf_ver: 1,
            vault_salt: "ICEiIyQlJicoKSorLC0uLw".into(),
            wrapped_avk: "ecbrR5RBrBTtg6OgMx0_p6TUXNsyQrVGZpbxC_muWHQoSBnfwokIA8OsQFmvYdAR".into(),
            wrapped_avk_iv: "MDEyMzQ1Njc4OTo7".into(),
        };
        let key = unwrap_avk(&vault, "twin密码-123")?;
        assert_eq!(*key, std::array::from_fn(|i| i as u8));
        assert_eq!(
            B64.encode(*expand(&*key)?),
            "f5bDC4z7JN7uAEOQIwYAeyhqbut-6aMkrB2YgrD7vs0"
        );
        let mut item = encrypt(
            &key,
            std::array::from_fn(|i| 60 + i as u8),
            "设备密钥!Ab1".as_bytes(),
            aad("123456789").as_bytes(),
        )?;
        assert_eq!(item.nonce, "PD0-P0BBQkNERUZH");
        assert_eq!(
            item.ciphertext,
            "n3CHFVDIMBgqS_2JDwseEEafWLgooRn-rp8b0cIz0Dg"
        );
        assert_eq!(
            &*decrypt_device_password(&key, "123456789", &item)?,
            "设备密钥!Ab1"
        );
        assert!(decrypt_device_password(&key, "123456788", &item).is_err());
        item.ciphertext.replace_range(..1, "A");
        assert!(decrypt_device_password(&key, "123456789", &item).is_err());
        assert!(unwrap_avk(&vault, "wrong").is_err());
        Ok(())
    }

    #[test]
    fn raw_and_spki_envelopes_are_authenticated() -> Result<()> {
        let key = Zeroizing::new([7; 32]);
        for prefix in [b"".as_slice(), SPKI] {
            let pair = create_ephemeral_key()?;
            let public = B64.encode([prefix, &decode(&pair.ephemeral_pubkey)?].concat());
            let sealed = seal_avk(&key, &public)?;
            assert!(unseal_avk(create_ephemeral_key()?, &sealed).is_err());
            assert_eq!(unseal_avk(pair, &sealed)?, key);
        }
        assert!(seal_avk(&key, &B64.encode([4; 65])).is_err());
        Ok(())
    }
}
