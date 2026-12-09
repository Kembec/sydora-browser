mod common;

use std::sync::Arc;

use common::*;
use sydora_privacy::engine::{CompileOptions, PrivacyEngine, Reason, RequestType};
use sydora_privacy::lifecycle::{
    DirArchive, FilterLifecycle, LifecycleError, Limits, MemoryArchive, ProtectionState,
    UpdateOutcome,
};
use sydora_privacy::manifest::ManifestEnvelope;
use sydora_privacy::policy::{Policy, ProfilePolicy};

fn lifecycle(key: &ed25519_dalek::SigningKey) -> FilterLifecycle<MemoryArchive> {
    FilterLifecycle::new(
        trusted(key),
        Limits::default(),
        &["easylist", "easyprivacy"],
        CompileOptions::default(),
        MemoryArchive::new(),
    )
    .unwrap()
}

fn blocks_ads(engine: &PrivacyEngine) -> bool {
    engine
        .check(
            "https://ads.example/x.js",
            "https://site.example/",
            RequestType::Script,
            &ProfilePolicy::new("p", Policy::Balanced),
        )
        .block
}

/// Applies seq 1 of "easylist" and returns the active engine.
fn good_start(
    lc: &mut FilterLifecycle<MemoryArchive>,
    key: &ed25519_dalek::SigningKey,
) -> Arc<PrivacyEngine> {
    let content = list_v(1);
    let out = lc
        .apply_update(
            "easylist",
            &signed(key, &manifest_for("easylist", 1, &content)),
            &content,
            NOW,
        )
        .unwrap();
    assert_eq!(
        out,
        UpdateOutcome::Applied {
            list_id: "easylist".into(),
            from: None,
            to: 1
        }
    );
    assert_eq!(lc.status(NOW).state, ProtectionState::Current);
    lc.active().unwrap()
}

fn assert_lkg(lc: &FilterLifecycle<MemoryArchive>, before: &Arc<PrivacyEngine>) {
    let active = lc.active().expect("still protected");
    assert!(
        Arc::ptr_eq(&active, before),
        "last-known-good engine replaced"
    );
    assert!(blocks_ads(&active));
    assert!(matches!(
        lc.status(NOW).state,
        ProtectionState::LastKnownGood { .. }
    ));
}

#[test]
fn valid_update_is_applied_and_blocks() {
    let key = test_key();
    let mut lc = lifecycle(&key);
    assert!(matches!(
        lc.status(NOW).state,
        ProtectionState::Unprotected { failure: None }
    ));
    let engine = good_start(&mut lc, &key);
    assert!(blocks_ads(&engine));
    let status = lc.status(NOW);
    assert_eq!(status.lists.len(), 1);
    assert_eq!(status.lists[0].sequence, 1);
}

#[test]
fn hash_mismatch_keeps_last_known_good() {
    let key = test_key();
    let mut lc = lifecycle(&key);
    let before = good_start(&mut lc, &key);
    let content = list_v(2);
    let mut corrupted = content.clone();
    corrupted[3] ^= 0x20; // one flipped bit in transit
    let env = signed(&key, &manifest_for("easylist", 2, &content));
    assert_eq!(
        lc.apply_update("easylist", &env, &corrupted, NOW),
        Err(LifecycleError::HashMismatch)
    );
    assert_lkg(&lc, &before);
    // A good update afterwards clears the failure.
    lc.apply_update("easylist", &env, &content, NOW).unwrap();
    assert_eq!(lc.status(NOW).state, ProtectionState::Current);
}

#[test]
fn rollback_is_refused() {
    let key = test_key();
    let mut lc = lifecycle(&key);
    let c5 = list_v(5);
    lc.apply_update(
        "easylist",
        &signed(&key, &manifest_for("easylist", 5, &c5)),
        &c5,
        NOW,
    )
    .unwrap();
    let before = lc.active().unwrap();

    // An older, validly signed manifest (replayed by a mirror or attacker).
    let c4 = list_v(4);
    let err = lc
        .apply_update(
            "easylist",
            &signed(&key, &manifest_for("easylist", 4, &c4)),
            &c4,
            NOW,
        )
        .unwrap_err();
    assert_eq!(
        err,
        LifecycleError::Rollback {
            list_id: "easylist".into(),
            accepted: 5,
            offered: 4
        }
    );
    assert_lkg(&lc, &before);

    // Same sequence, other content: also refused.
    let other = list_v(99);
    let err = lc
        .apply_update(
            "easylist",
            &signed(&key, &manifest_for("easylist", 5, &other)),
            &other,
            NOW,
        )
        .unwrap_err();
    assert!(matches!(err, LifecycleError::Rollback { .. }));

    // Same sequence, same content: a no-op.
    let out = lc.apply_update(
        "easylist",
        &signed(&key, &manifest_for("easylist", 5, &c5)),
        &c5,
        NOW,
    );
    assert_eq!(out, Ok(UpdateOutcome::Unchanged));
}

#[test]
fn expired_manifest_is_refused_and_active_list_goes_stale() {
    let key = test_key();
    let mut lc = lifecycle(&key);
    let before = good_start(&mut lc, &key);

    let c2 = list_v(2);
    let mut m = manifest_for("easylist", 2, &c2);
    m.published_at = NOW - 10 * DAY;
    m.expires_at = NOW - DAY;
    let err = lc
        .apply_update("easylist", &signed(&key, &m), &c2, NOW)
        .unwrap_err();
    assert!(matches!(err, LifecycleError::Expired { .. }));
    assert_lkg(&lc, &before);

    // Time passes with no fresh update (freeze): reported, still filtering.
    let later = NOW + 5 * DAY;
    assert_eq!(
        lc.status(later).state,
        ProtectionState::Stale {
            lists: vec!["easylist".into()]
        }
    );
    assert!(blocks_ads(&lc.active().unwrap()));
}

#[test]
fn oversized_list_is_refused_before_hashing() {
    let key = test_key();
    let limits = Limits {
        max_list_bytes: 1024,
        ..Limits::default()
    };
    let mut lc = FilterLifecycle::new(
        trusted(&key),
        limits,
        &["easylist"],
        CompileOptions::default(),
        MemoryArchive::new(),
    )
    .unwrap();
    let small = list_v(1);
    lc.apply_update(
        "easylist",
        &signed(&key, &manifest_for("easylist", 1, &small)),
        &small,
        NOW,
    )
    .unwrap();
    let before = lc.active().unwrap();

    let huge = vec![b'!'; 4096];
    // Honest manifest declaring the huge size.
    let err = lc
        .apply_update(
            "easylist",
            &signed(&key, &manifest_for("easylist", 2, &huge)),
            &huge,
            NOW,
        )
        .unwrap_err();
    assert_eq!(err, LifecycleError::ListTooLarge(4096));
    // Lying manifest (small size) with huge content.
    let mut m = manifest_for("easylist", 3, &small);
    m.size = 100;
    let err = lc
        .apply_update("easylist", &signed(&key, &m), &huge, NOW)
        .unwrap_err();
    assert_eq!(err, LifecycleError::ListTooLarge(4096));
    assert!(Arc::ptr_eq(&lc.active().unwrap(), &before));
}

#[test]
fn malformed_content_is_refused() {
    let key = test_key();
    let mut lc = lifecycle(&key);
    let before = good_start(&mut lc, &key);
    let cases: Vec<(Vec<u8>, fn(&LifecycleError) -> bool)> = vec![
        (vec![0xff, 0xfe, b'|', b'|'], |e| {
            matches!(e, LifecycleError::MalformedList(_))
        }),
        (b"||ads.example^\n\0\n".to_vec(), |e| {
            matches!(e, LifecycleError::MalformedList(_))
        }),
        (b"! only comments\n! nothing else\n".to_vec(), |e| {
            matches!(e, LifecycleError::TooFewRules { rules: 0 })
        }),
        (
            b"||ok.example^\nexample.com##\n||$\n||a.example^$nosuchoption\n##\n".to_vec(),
            |e| {
                matches!(
                    e,
                    LifecycleError::TooManyErrors {
                        errors: 4,
                        rules: 1
                    }
                )
            },
        ),
    ];
    for (i, (content, expected)) in cases.into_iter().enumerate() {
        let env = signed(&key, &manifest_for("easylist", 10 + i as u64, &content));
        let err = lc
            .apply_update("easylist", &env, &content, NOW)
            .unwrap_err();
        assert!(expected(&err), "case {i}: {err:?}");
        assert_lkg(&lc, &before);
    }
}

#[test]
fn signature_and_manifest_checks() {
    let key = test_key();
    let mut lc = lifecycle(&key);
    let content = list_v(1);
    let m = manifest_for("easylist", 1, &content);

    // Signed by another key.
    let other = test_key();
    let err = lc
        .apply_update("easylist", &signed(&other, &m), &content, NOW)
        .unwrap_err();
    assert_eq!(err, LifecycleError::BadSignature);

    // Payload edited after signing (sequence bumped).
    let env: ManifestEnvelope = serde_json::from_slice(&signed(&key, &m)).unwrap();
    let tampered = ManifestEnvelope {
        payload: env.payload.replace("\"sequence\":1", "\"sequence\":9"),
        ..env.clone()
    };
    let err = lc
        .apply_update(
            "easylist",
            &serde_json::to_vec(&tampered).unwrap(),
            &content,
            NOW,
        )
        .unwrap_err();
    assert_eq!(err, LifecycleError::BadSignature);

    // Unknown key id.
    let unknown = ManifestEnvelope {
        key_id: "nope".into(),
        ..env.clone()
    };
    let err = lc
        .apply_update(
            "easylist",
            &serde_json::to_vec(&unknown).unwrap(),
            &content,
            NOW,
        )
        .unwrap_err();
    assert_eq!(err, LifecycleError::UnknownKey);

    // A valid manifest for another list, offered for this slot.
    let wrong = manifest_for("easyprivacy", 1, &content);
    let err = lc
        .apply_update("easylist", &signed(&key, &wrong), &content, NOW)
        .unwrap_err();
    assert!(matches!(err, LifecycleError::WrongList { .. }));

    // A slot this lifecycle doesn't have.
    let err = lc
        .apply_update("other", &signed(&key, &m), &content, NOW)
        .unwrap_err();
    assert_eq!(err, LifecycleError::UnknownList("other".into()));

    // Validity window longer than allowed (defeats freeze protection).
    let mut long = m.clone();
    long.expires_at = NOW + 365 * DAY;
    let err = lc
        .apply_update("easylist", &signed(&key, &long), &content, NOW)
        .unwrap_err();
    assert_eq!(err, LifecycleError::BadValidityWindow);

    // Published in the future (clock or publisher error).
    let mut future = m.clone();
    future.published_at = NOW + 2 * DAY;
    future.expires_at = NOW + 3 * DAY;
    let err = lc
        .apply_update("easylist", &signed(&key, &future), &content, NOW)
        .unwrap_err();
    assert_eq!(err, LifecycleError::FromTheFuture);

    // Garbage envelope, and an oversized one.
    assert_eq!(
        lc.apply_update("easylist", b"{not json", &content, NOW),
        Err(LifecycleError::MalformedManifest)
    );
    let big = vec![b' '; 70 * 1024];
    assert!(matches!(
        lc.apply_update("easylist", &big, &content, NOW),
        Err(LifecycleError::EnvelopeTooLarge(_))
    ));

    // Unknown manifest fields are refused even when signed.
    let payload = serde_json::to_string(&m)
        .unwrap()
        .replacen('{', "{\"extra\":1,", 1);
    use ed25519_dalek::Signer;
    let sig = key.sign(payload.as_bytes());
    let env = ManifestEnvelope {
        key_id: "test".into(),
        payload,
        signature: sydora_privacy::hex::encode(&sig.to_bytes()),
    };
    let err = lc
        .apply_update(
            "easylist",
            &serde_json::to_vec(&env).unwrap(),
            &content,
            NOW,
        )
        .unwrap_err();
    assert_eq!(err, LifecycleError::MalformedManifest);

    // Nothing ever verified: unprotected, and the UI is told why.
    match lc.status(NOW).state {
        ProtectionState::Unprotected { failure: Some(f) } => {
            assert_eq!(f.error, LifecycleError::MalformedManifest)
        }
        other => panic!("{other:?}"),
    }
    assert!(lc.active().is_none());
}

#[test]
fn corrupted_archive_is_caught_on_recompile() {
    let key = test_key();
    let mut lc = lifecycle(&key);
    let before = good_start(&mut lc, &key);
    // The stored easylist rots on disk...
    lc.archive_mut().tamper("easylist", |l| l.content[5] ^= 1);
    // ...then an easyprivacy update needs a recompile that reads it.
    let ep = list_v(7);
    let err = lc
        .apply_update(
            "easyprivacy",
            &signed(&key, &manifest_for("easyprivacy", 1, &ep)),
            &ep,
            NOW,
        )
        .unwrap_err();
    assert_eq!(err, LifecycleError::ArchiveCorrupt("easylist".into()));
    assert_lkg(&lc, &before);
}

#[test]
fn restore_from_disk_and_compiled_cache() {
    let key = test_key();
    let dir = std::env::temp_dir().join(format!(
        "sydora-privacy-test-{}-{}",
        std::process::id(),
        NOW
    ));
    let _ = std::fs::remove_dir_all(&dir);
    let mut lc = FilterLifecycle::new(
        trusted(&key),
        Limits::default(),
        &["easylist", "easyprivacy"],
        CompileOptions::default(),
        DirArchive::new(&dir).unwrap(),
    )
    .unwrap();
    let el = list_v(1);
    let ep = list_v(2);
    lc.apply_update(
        "easylist",
        &signed(&key, &manifest_for("easylist", 3, &el)),
        &el,
        NOW,
    )
    .unwrap();
    lc.apply_update(
        "easyprivacy",
        &signed(&key, &manifest_for("easyprivacy", 8, &ep)),
        &ep,
        NOW,
    )
    .unwrap();
    let cache = lc.active().unwrap().to_cache();

    // Next launch, with the compiled cache: verified lists + cache match.
    let mut next = FilterLifecycle::new(
        trusted(&key),
        Limits::default(),
        &["easylist", "easyprivacy"],
        CompileOptions::default(),
        DirArchive::new(&dir).unwrap(),
    )
    .unwrap();
    next.restore(Some(&cache), NOW + 60);
    assert_eq!(next.status(NOW + 60).state, ProtectionState::Current);
    assert!(blocks_ads(&next.active().unwrap()));
    // Rollback protection survives the restart.
    let old = list_v(0);
    let err = next
        .apply_update(
            "easylist",
            &signed(&key, &manifest_for("easylist", 2, &old)),
            &old,
            NOW + 60,
        )
        .unwrap_err();
    assert!(matches!(
        err,
        LifecycleError::Rollback {
            accepted: 3,
            offered: 2,
            ..
        }
    ));

    // A cache that doesn't match the lists is ignored (recompiled instead).
    let stale_cache = PrivacyEngine::compile(&[], CompileOptions::default()).to_cache();
    let mut again = FilterLifecycle::new(
        trusted(&key),
        Limits::default(),
        &["easylist", "easyprivacy"],
        CompileOptions::default(),
        DirArchive::new(&dir).unwrap(),
    )
    .unwrap();
    again.restore(Some(&stale_cache), NOW + 60);
    assert!(blocks_ads(&again.active().unwrap()));

    // A list file edited on disk is dropped at restore and reported.
    let path = dir.join("easylist.txt");
    let mut bytes = std::fs::read(&path).unwrap();
    bytes.extend_from_slice(b"@@||ads.example^\n");
    std::fs::write(&path, bytes).unwrap();
    let mut tampered = FilterLifecycle::new(
        trusted(&key),
        Limits::default(),
        &["easylist", "easyprivacy"],
        CompileOptions::default(),
        DirArchive::new(&dir).unwrap(),
    )
    .unwrap();
    tampered.restore(Some(&cache), NOW + 60);
    let status = tampered.status(NOW + 60);
    assert_eq!(status.lists.len(), 1, "only easyprivacy verified");
    assert!(matches!(
        status.state,
        ProtectionState::LastKnownGood { .. }
    ));
    assert_eq!(
        status.last_failure.unwrap().error,
        LifecycleError::ArchiveCorrupt("easylist".into())
    );
    std::fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn compiled_cache_rejects_corruption() {
    let text = test_list();
    let sha = sydora_privacy::engine::sha256_hex(text.as_bytes());
    let engine = PrivacyEngine::compile(
        &[sydora_privacy::engine::ListSource {
            list_id: "t",
            sequence: 1,
            sha256: &sha,
            text: &text,
        }],
        CompileOptions::default(),
    );
    let cache = engine.to_cache();
    let loaded = PrivacyEngine::from_cache(&cache).unwrap();
    let p = ProfilePolicy::new("p", Policy::Balanced);
    let d1 = engine.check(
        "https://ads.example/a.js",
        "https://site.example/",
        RequestType::Script,
        &p,
    );
    let d2 = loaded.check(
        "https://ads.example/a.js",
        "https://site.example/",
        RequestType::Script,
        &p,
    );
    assert_eq!(d1, d2);
    assert_eq!(d2.reason, Reason::Blocked);

    let mut flipped = cache.clone();
    let last = flipped.len() - 10;
    flipped[last] ^= 0x01;
    assert_eq!(
        PrivacyEngine::from_cache(&flipped).err(),
        Some(sydora_privacy::engine::CacheError::HashMismatch)
    );
    assert_eq!(
        PrivacyEngine::from_cache(&cache[..20]).err(),
        Some(sydora_privacy::engine::CacheError::BadHeader)
    );
    assert_eq!(
        PrivacyEngine::from_cache(b"garbage").err(),
        Some(sydora_privacy::engine::CacheError::BadHeader)
    );
    // Same length, so only the meta's version string changes.
    let mut other_version = cache.clone();
    let at = other_version
        .windows(6)
        .position(|w| w == b"0.13.6")
        .unwrap();
    other_version[at..at + 6].copy_from_slice(b"0.13.5");
    assert_eq!(
        PrivacyEngine::from_cache(&other_version).err(),
        Some(sydora_privacy::engine::CacheError::VersionMismatch(
            "0.13.5".into()
        ))
    );
}
