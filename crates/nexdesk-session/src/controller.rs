use std::sync::Arc;

use base64::{Engine, engine::general_purpose::URL_SAFE_NO_PAD as BASE64};
use ring::{rand::SystemRandom, signature::Ed25519KeyPair};
use zeroize::Zeroizing;

#[cfg(feature = "native")]
mod proof;
#[cfg(feature = "native")]
pub use proof::ControllerProof;

#[derive(Debug, thiserror::Error)]
#[error("invalid controller identity proof")]
pub struct ControllerError;

/// Private keys are managed by the desktop credential store.
#[derive(Clone)]
pub struct ControllerKey(
    // Only a live native session signs with the key loaded by the store.
    #[cfg_attr(not(feature = "native"), allow(dead_code))] Arc<Ed25519KeyPair>,
);

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ControllerIdentity([u8; 32]);

impl ControllerKey {
    pub fn generate() -> Result<Zeroizing<Vec<u8>>, ControllerError> {
        let key =
            Ed25519KeyPair::generate_pkcs8(&SystemRandom::new()).map_err(|_| ControllerError)?;
        Ok(Zeroizing::new(key.as_ref().to_vec()))
    }

    pub fn from_pkcs8(key: &[u8]) -> Result<Self, ControllerError> {
        Ed25519KeyPair::from_pkcs8(key)
            .map(|key| Self(Arc::new(key)))
            .map_err(|_| ControllerError)
    }
}

impl ControllerIdentity {
    pub fn parse(key: &str) -> Result<Self, ControllerError> {
        if key.len() != 43 {
            return Err(ControllerError);
        }
        let mut bytes = [0; 32];
        if BASE64.decode_slice(key, &mut bytes).ok() == Some(bytes.len()) {
            return Ok(Self(bytes));
        }
        Err(ControllerError)
    }

    pub fn encoded(&self) -> String {
        BASE64.encode(self.0)
    }
}
