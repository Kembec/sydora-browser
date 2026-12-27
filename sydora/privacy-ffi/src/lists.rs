//! Loading the filter lists a manifest describes (see the crate's docs).

use std::path::Path;

use serde::Deserialize;
use sydora_privacy::engine::{CompileOptions, ListSource, PrivacyEngine, sha256_hex};

use crate::state::{Active, set_active};
use crate::{LOAD_BAD_LIST, LOAD_BAD_MANIFEST, LOAD_HASH_MISMATCH, LOAD_OK};

/// A list file must not be larger than this (EasyList is about 2 MiB).
const MAX_LIST_BYTES: u64 = 16 << 20;
const MAX_MANIFEST_BYTES: u64 = 1 << 20;

/// Sydora's own rules, loaded after the pinned lists and never without them.
const SITE_RULES: &str = include_str!("sites.txt");

#[derive(Deserialize)]
struct Manifest {
    lists: Vec<ManifestList>,
}

#[derive(Deserialize)]
struct ManifestList {
    id: String,
    file: String,
    sequence: u64,
    sha256: String,
    bytes: u64,
}

fn read_capped(path: &Path, cap: u64) -> Result<Vec<u8>, ()> {
    let size = std::fs::metadata(path).map_err(|_| ())?.len();
    if size > cap {
        return Err(());
    }
    std::fs::read(path).map_err(|_| ())
}

pub(crate) fn load(manifest_path: &Path, cache_path: Option<&Path>) -> i32 {
    let Ok(bytes) = read_capped(manifest_path, MAX_MANIFEST_BYTES) else {
        return LOAD_BAD_MANIFEST;
    };
    let Ok(manifest) = serde_json::from_slice::<Manifest>(&bytes) else {
        return LOAD_BAD_MANIFEST;
    };
    if manifest.lists.is_empty() {
        return LOAD_BAD_MANIFEST;
    }
    let folder = manifest_path.parent().unwrap_or(Path::new("."));
    let mut texts = Vec::with_capacity(manifest.lists.len());
    for list in &manifest.lists {
        // Only a plain file name next to the manifest: no paths out of it.
        if list.file.is_empty() || list.file.contains('/') || list.file.starts_with('.') {
            return LOAD_BAD_MANIFEST;
        }
        if list.bytes > MAX_LIST_BYTES {
            return LOAD_BAD_LIST;
        }
        let Ok(data) = read_capped(&folder.join(&list.file), MAX_LIST_BYTES) else {
            return LOAD_BAD_LIST;
        };
        if data.len() as u64 != list.bytes {
            return LOAD_BAD_LIST;
        }
        if sha256_hex(&data) != list.sha256.to_ascii_lowercase() {
            return LOAD_HASH_MISMATCH;
        }
        let Ok(text) = String::from_utf8(data) else {
            return LOAD_BAD_LIST;
        };
        texts.push(text);
    }
    let site_rules_sha256 = sha256_hex(SITE_RULES.as_bytes());
    let mut sources: Vec<ListSource<'_>> = manifest
        .lists
        .iter()
        .zip(&texts)
        .map(|(l, text)| ListSource {
            list_id: &l.id,
            sequence: l.sequence,
            sha256: &l.sha256,
            text,
        })
        .collect();
    // Its hash is part of the cache's key: changed rules are compiled anew.
    sources.push(ListSource {
        list_id: "sydora-sites",
        sequence: 1,
        sha256: &site_rules_sha256,
        text: SITE_RULES,
    });

    let cached = cache_path
        .and_then(|p| read_capped(p, 64 << 20).ok())
        .and_then(|b| PrivacyEngine::from_cache(&b).ok())
        .filter(|e| {
            let built = &e.meta().lists;
            built.len() == sources.len()
                && built.iter().zip(&sources).all(|(b, s)| {
                    b.list_id == s.list_id && b.sha256.eq_ignore_ascii_case(s.sha256) && b.sequence == s.sequence
                })
        });
    let from_cache = cached.is_some();
    let engine = cached.unwrap_or_else(|| PrivacyEngine::compile(&sources, CompileOptions::default()));
    if !from_cache {
        if let Some(path) = cache_path {
            // Atomic: a crash mid-write leaves the old cache or none.
            let tmp = path.with_extension("tmp");
            if std::fs::write(&tmp, engine.to_cache()).is_ok() {
                let _ = std::fs::rename(&tmp, path);
            }
        }
    }
    set_active(Some(Active {
        engine,
        list_count: manifest.lists.len() as u32,
        from_cache,
    }));
    LOAD_OK
}
