use super::*;
use crate::{DesktopOffer, pairing::ControllerBinding};
use ring::{
    digest,
    signature::{ED25519, KeyPair, UnparsedPublicKey},
};
use serde::{Deserialize, Serialize};

const PURPOSE: &[u8] = b"NexDesk controller authorization v2\0";
const PROOF_VERSION: u8 = 2;

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ControllerProof {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    version: Option<u8>,
    key: String,
    signature: String,
}

impl ControllerKey {
    pub(crate) fn prove(
        &self,
        binding: &ControllerBinding,
        challenge: &str,
        offer: &DesktopOffer,
    ) -> Result<ControllerProof, ControllerError> {
        Ok(ControllerProof {
            version: Some(PROOF_VERSION),
            key: BASE64.encode(self.0.public_key().as_ref()),
            signature: BASE64.encode(self.0.sign(&message(binding, challenge, offer)?).as_ref()),
        })
    }
}

impl ControllerProof {
    pub fn verify(
        &self,
        binding: &ControllerBinding,
        challenge: &str,
        offer: &DesktopOffer,
    ) -> Result<Option<ControllerIdentity>, ControllerError> {
        // Legacy clients can still use the password and local approval. Their
        // unbound proof cannot participate in trusted-device authorization.
        match self.version {
            None => return Ok(None),
            Some(PROOF_VERSION) => {}
            Some(_) => return Err(ControllerError),
        }
        let key = ControllerIdentity::parse(&self.key)?;
        if self.signature.len() != 86 {
            return Err(ControllerError);
        }
        let mut signature = [0; 64];
        if BASE64.decode_slice(&self.signature, &mut signature).ok() != Some(signature.len()) {
            return Err(ControllerError);
        }
        UnparsedPublicKey::new(&ED25519, key.0)
            .verify(&message(binding, challenge, offer)?, &signature)
            .map_err(|_| ControllerError)?;
        Ok(Some(key))
    }
}

fn message(
    binding: &ControllerBinding,
    challenge: &str,
    offer: &DesktopOffer,
) -> Result<Zeroizing<Vec<u8>>, ControllerError> {
    if challenge.is_empty() || challenge.len() > 128 || offer.controller_proof.is_some() {
        return Err(ControllerError);
    }
    let serialized = Zeroizing::new(serde_json::to_vec(offer).map_err(|_| ControllerError)?);
    let offer_hash = digest::digest(&digest::SHA256, &serialized);
    let mut message = Zeroizing::new(Vec::with_capacity(PURPOSE.len() + challenge.len() + 65));
    message.extend_from_slice(PURPOSE);
    message.extend_from_slice(binding.as_bytes());
    message.extend_from_slice(challenge.as_bytes());
    message.push(0);
    message.extend_from_slice(offer_hash.as_ref());
    Ok(message)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pairing::HostIdentity;

    #[test]
    fn proof_is_bound_to_the_challenge_and_requested_access() -> Result<(), ControllerError> {
        let key = ControllerKey::from_pkcs8(&ControllerKey::generate()?)?;
        let mut offer = DesktopOffer {
            delivery: Vec::new(),
            sdp: "fixture".into(),
            request_input: true,
            resume: None,
            capabilities: None,
            remote: None,
            controller_proof: None,
            video_enabled: true,
        };
        let host: HostIdentity = BASE64
            .encode([3; 32])
            .parse()
            .map_err(|_| ControllerError)?;
        let binding = ControllerBinding::new(b"session one", host);
        let other_session = ControllerBinding::new(b"session two", host);
        let other_host = BASE64
            .encode([4; 32])
            .parse()
            .map_err(|_| ControllerError)?;
        let different_identity = ControllerBinding::new(b"session one", other_host);
        let mut proof = key.prove(&binding, "first", &offer)?;
        assert!(proof.verify(&binding, "first", &offer)?.is_some());
        assert!(proof.verify(&binding, "second", &offer).is_err());
        assert!(proof.verify(&other_session, "first", &offer).is_err());
        assert!(proof.verify(&different_identity, "first", &offer).is_err());
        offer.video_enabled = false;
        assert!(proof.verify(&binding, "first", &offer).is_err());
        offer.video_enabled = true;
        offer.request_input = false;
        assert!(proof.verify(&binding, "first", &offer).is_err());
        proof.version = None;
        assert!(proof.verify(&binding, "first", &offer)?.is_none());
        Ok(())
    }
}
