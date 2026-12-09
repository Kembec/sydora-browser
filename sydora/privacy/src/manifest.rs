//! Signed filter-list manifests.
//!
//! A list update is two files: the list text, and a small JSON envelope
//!
//! ```json
//! {"key_id":"lists-2027a","payload":"{...manifest JSON...}","signature":"<128 hex>"}
//! ```
//!
//! The Ed25519 signature covers the exact UTF-8 bytes of `payload` (the
//! manifest JSON as published, never re-serialized), so there is no
//! canonicalization step to get wrong. The manifest names the list, its
//! sequence number, the SHA-256 and size of the list text, and when it was
//! published and stops being valid. Nothing in the list is used before the
//! envelope, the manifest and the content all check out.

use ed25519_dalek::{Signature, VerifyingKey};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::hex;
use crate::lifecycle::{LifecycleError, Limits};

/// What a publisher signs for one version of one list.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ListManifest {
    /// Stable id, e.g. `easylist`. Must match the slot it is applied to.
    pub list_id: String,
    /// Strictly increasing per list. Lower than the last accepted one is a
    /// rollback and is refused.
    pub sequence: u64,
    /// SHA-256 of the list text, lower-case hex.
    pub sha256: String,
    /// Exact size of the list text in bytes.
    pub size: u64,
    /// Unix seconds.
    pub published_at: u64,
    /// Unix seconds. After this the manifest is stale: a new one with it is
    /// refused, and an active list past it is reported as stale.
    pub expires_at: u64,
}

/// The signed wrapper, as served next to the list.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ManifestEnvelope {
    pub key_id: String,
    pub payload: String,
    pub signature: String,
}

/// Publisher keys the client trusts, by key id. Several keys allow rotation.
#[derive(Clone, Debug, Default)]
pub struct TrustedKeys {
    keys: Vec<(String, VerifyingKey)>,
}

impl TrustedKeys {
    pub fn new() -> Self {
        Self::default()
    }

    /// Adds a 32-byte Ed25519 public key. Weak (small-order) keys are refused.
    pub fn add(&mut self, key_id: &str, public_key: &[u8; 32]) -> Result<(), LifecycleError> {
        let key = VerifyingKey::from_bytes(public_key).map_err(|_| LifecycleError::BadKey)?;
        if key.is_weak() {
            return Err(LifecycleError::BadKey);
        }
        self.keys.retain(|(id, _)| id != key_id);
        self.keys.push((key_id.to_string(), key));
        Ok(())
    }

    fn get(&self, key_id: &str) -> Option<&VerifyingKey> {
        self.keys
            .iter()
            .find(|(id, _)| id == key_id)
            .map(|(_, k)| k)
    }
}

/// Whether an expired manifest is refused. New updates always enforce it;
/// re-reading the already accepted lists at startup does not (an expired
/// active list is reported as stale, but still protects).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Expiry {
    Enforce,
    ReportOnly,
}

/// Parses an envelope and checks its signature and the manifest's own
/// fields (list id, times, declared size). Rollback is checked by the
/// lifecycle, which knows the last accepted sequence.
pub fn verify_envelope(
    envelope_bytes: &[u8],
    keys: &TrustedKeys,
    expected_list_id: &str,
    now: u64,
    limits: &Limits,
    expiry: Expiry,
) -> Result<ListManifest, LifecycleError> {
    if envelope_bytes.len() > limits.max_envelope_bytes {
        return Err(LifecycleError::EnvelopeTooLarge(envelope_bytes.len()));
    }
    let envelope: ManifestEnvelope =
        serde_json::from_slice(envelope_bytes).map_err(|_| LifecycleError::MalformedManifest)?;
    let key = keys
        .get(&envelope.key_id)
        .ok_or(LifecycleError::UnknownKey)?;
    let signature_bytes: [u8; 64] =
        hex::decode_fixed(&envelope.signature).ok_or(LifecycleError::BadSignature)?;
    let signature = Signature::from_bytes(&signature_bytes);
    // verify_strict: rejects non-canonical and small-order signature parts.
    key.verify_strict(envelope.payload.as_bytes(), &signature)
        .map_err(|_| LifecycleError::BadSignature)?;

    let manifest: ListManifest =
        serde_json::from_str(&envelope.payload).map_err(|_| LifecycleError::MalformedManifest)?;
    if manifest.list_id != expected_list_id {
        return Err(LifecycleError::WrongList {
            expected: expected_list_id.to_string(),
            got: manifest.list_id,
        });
    }
    if hex::decode_fixed::<32>(&manifest.sha256).is_none() {
        return Err(LifecycleError::MalformedManifest);
    }
    if manifest.size > limits.max_list_bytes as u64 {
        return Err(LifecycleError::ListTooLarge(manifest.size));
    }
    if manifest.expires_at <= manifest.published_at
        || manifest.expires_at - manifest.published_at > limits.max_validity_secs
    {
        // A far-future expiry would defeat the freeze protection.
        return Err(LifecycleError::BadValidityWindow);
    }
    if manifest.published_at > now.saturating_add(limits.max_clock_skew_secs) {
        return Err(LifecycleError::FromTheFuture);
    }
    if expiry == Expiry::Enforce && now >= manifest.expires_at {
        return Err(LifecycleError::Expired {
            list_id: manifest.list_id,
            expired_at: manifest.expires_at,
        });
    }
    Ok(manifest)
}

/// Checks list bytes against their verified manifest: size first (cheap),
/// then the hash, then that it is text.
pub fn verify_content<'a>(
    manifest: &ListManifest,
    content: &'a [u8],
    limits: &Limits,
) -> Result<&'a str, LifecycleError> {
    if content.len() > limits.max_list_bytes {
        return Err(LifecycleError::ListTooLarge(content.len() as u64));
    }
    if content.len() as u64 != manifest.size {
        return Err(LifecycleError::SizeMismatch {
            declared: manifest.size,
            actual: content.len() as u64,
        });
    }
    if hex::encode(&sha256(content)) != manifest.sha256 {
        return Err(LifecycleError::HashMismatch);
    }
    let text =
        std::str::from_utf8(content).map_err(|_| LifecycleError::MalformedList("not UTF-8"))?;
    if text.contains('\0') {
        return Err(LifecycleError::MalformedList("contains NUL"));
    }
    Ok(text)
}

pub fn sha256(data: &[u8]) -> [u8; 32] {
    let digest = Sha256::digest(data);
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
}

/// Test and tooling helper: signs a manifest into an envelope. Production
/// signing happens on the publisher's side; clients only verify.
pub fn sign_manifest(
    manifest: &ListManifest,
    key_id: &str,
    signing_key: &ed25519_dalek::SigningKey,
) -> Vec<u8> {
    use ed25519_dalek::Signer;
    let payload = serde_json::to_string(manifest).expect("manifest serializes");
    let signature = signing_key.sign(payload.as_bytes());
    let envelope = ManifestEnvelope {
        key_id: key_id.to_string(),
        payload,
        signature: hex::encode(&signature.to_bytes()),
    };
    serde_json::to_vec(&envelope).expect("envelope serializes")
}
