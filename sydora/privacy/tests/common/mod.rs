#![allow(dead_code)]

use std::collections::hash_map::RandomState;
use std::hash::{BuildHasher, Hasher};

use ed25519_dalek::SigningKey;
use sydora_privacy::engine::sha256_hex;
use sydora_privacy::manifest::{ListManifest, TrustedKeys, sign_manifest};

pub const NOW: u64 = 1_800_000_000;
pub const DAY: u64 = 24 * 3600;

/// A throw-away key generated for this test run (OS-seeded hasher state,
/// never a real publisher key).
pub fn test_key() -> SigningKey {
    let mut seed = [0u8; 32];
    for chunk in seed.chunks_mut(8) {
        let mut h = RandomState::new().build_hasher();
        h.write_u64(0x5359_444f_5241);
        chunk.copy_from_slice(&h.finish().to_le_bytes());
    }
    SigningKey::from_bytes(&seed)
}

pub fn trusted(key: &SigningKey) -> TrustedKeys {
    let mut keys = TrustedKeys::new();
    keys.add("test", &key.verifying_key().to_bytes()).unwrap();
    keys
}

pub fn manifest_for(list_id: &str, sequence: u64, content: &[u8]) -> ListManifest {
    ListManifest {
        list_id: list_id.to_string(),
        sequence,
        sha256: sha256_hex(content),
        size: content.len() as u64,
        published_at: NOW - 3600,
        expires_at: NOW + 4 * DAY,
    }
}

pub fn signed(key: &SigningKey, manifest: &ListManifest) -> Vec<u8> {
    sign_manifest(manifest, "test", key)
}

pub fn test_list() -> String {
    std::fs::read_to_string(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/fixtures/test-list.txt"
    ))
    .unwrap()
}

/// A small valid list, different per `n` so updates change the hash.
pub fn list_v(n: u64) -> Vec<u8> {
    format!(
        "! version {n}\n||ads.example^\n||tracker.example^$third-party\nnews.example##.ad-slot\n"
    )
    .into_bytes()
}
