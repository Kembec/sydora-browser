//! C ABI of the Sydora Privacy Engine (RF-004).
//!
//! The app links this crate as a static library (App/build.sh) and hands
//! [`sydora_privacy_filter`] to Sydora's Chromium layer with
//! `+[OACEngine setRequestFilter:]`; the engine then asks it about every
//! request of every page, frame and worker, in normal and private windows
//! (App/Sources/SydoraCore/include/SydoraRequestFilter.h is the contract).
//! The app loads the filter lists with [`sydora_privacy_load`] off the main
//! thread and reads [`sydora_privacy_stats`] for the Shield UI.
//!
//! Kept apart from `sydora-privacy` so that crate stays free of `unsafe`.
//! Every pointer from C is checked here; nothing here panics across the
//! boundary (a panic lets the request through and is counted).
//!
//! Lists come from a manifest the app ships (`lists.json`: id, file,
//! sequence, size and SHA-256 of each list, pinned in the repository). A
//! list whose size or hash doesn't match is refused, and a failed load keeps
//! the engine that was active. The compiled engine is cached (SHA-256
//! checked by `PrivacyEngine::from_cache`) and rebuilt when the cache is
//! stale, corrupt or from another adblock-rust version.

use std::ffi::{CStr, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, RwLock};

use serde::Deserialize;
use sydora_privacy::engine::{CompileOptions, ListSource, PrivacyEngine, RequestType, sha256_hex};
use sydora_privacy::policy::{Policy, ProfilePolicy};

// SydoraRequestFilter.h, kept in step by the tests and the app's build.
pub const FILTER_ALLOW: i32 = 0;
pub const FILTER_BLOCK: i32 = 1;

pub const DEST_OTHER: i32 = 0;
pub const DEST_DOCUMENT: i32 = 1;
pub const DEST_SUBDOCUMENT: i32 = 2;
pub const DEST_SCRIPT: i32 = 3;
pub const DEST_STYLESHEET: i32 = 4;
pub const DEST_IMAGE: i32 = 5;
pub const DEST_FONT: i32 = 6;
pub const DEST_MEDIA: i32 = 7;
pub const DEST_XHR: i32 = 8;
pub const DEST_PING: i32 = 9;
pub const DEST_WEBSOCKET: i32 = 10;

/// `SydoraFilterRequest` from SydoraRequestFilter.h.
#[repr(C)]
pub struct SydoraFilterRequest {
    pub struct_size: u32,
    pub destination: i32,
    pub url: *const c_char,
    pub top_frame_origin: *const c_char,
    pub initiator_origin: *const c_char,
    pub off_the_record: u8,
}

// sydora_privacy_load results (include/sydora_privacy.h).
pub const LOAD_OK: i32 = 0;
pub const LOAD_BAD_ARGUMENT: i32 = -1;
pub const LOAD_BAD_MANIFEST: i32 = -2;
pub const LOAD_BAD_LIST: i32 = -3;
pub const LOAD_HASH_MISMATCH: i32 = -4;
pub const LOAD_FAILED: i32 = -5;

// SydoraPrivacyStats.state
pub const STATE_NO_LISTS: i32 = 0;
pub const STATE_PROTECTED: i32 = 1;
pub const STATE_OFF: i32 = 2;

/// Counters for the Shield UI, since the process started (or the last
/// [`sydora_privacy_reset`]). Local only: never sent anywhere.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SydoraPrivacyStats {
    pub state: i32,
    pub list_count: u32,
    /// 1 when the active engine came from the cache, 0 when compiled.
    pub compiled_from_cache: u32,
    pub checked: u64,
    pub blocked: u64,
    /// Requests let through without a decision: no lists yet, filter off,
    /// or a malformed request.
    pub unfiltered: u64,
}

/// A list file must not be larger than this (EasyList is about 2 MiB).
const MAX_LIST_BYTES: u64 = 16 << 20;
const MAX_MANIFEST_BYTES: u64 = 1 << 20;

struct Active {
    engine: Arc<PrivacyEngine>,
    profile: ProfilePolicy,
    list_count: u32,
    from_cache: bool,
}

static ACTIVE: RwLock<Option<Arc<Active>>> = RwLock::new(None);
static ENABLED: AtomicBool = AtomicBool::new(true);
static CHECKED: AtomicU64 = AtomicU64::new(0);
static BLOCKED: AtomicU64 = AtomicU64::new(0);
static UNFILTERED: AtomicU64 = AtomicU64::new(0);

fn active() -> Option<Arc<Active>> {
    ACTIVE.read().ok().and_then(|a| a.clone())
}

fn set_active(next: Active) {
    if let Ok(mut slot) = ACTIVE.write() {
        *slot = Some(Arc::new(next));
    }
}

/// # Safety
/// `ptr` is NULL or a NUL-terminated string valid for the call.
unsafe fn text<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().ok()
}

fn request_type(destination: i32) -> RequestType {
    match destination {
        DEST_DOCUMENT => RequestType::Document,
        DEST_SUBDOCUMENT => RequestType::Subdocument,
        DEST_SCRIPT => RequestType::Script,
        DEST_STYLESHEET => RequestType::Stylesheet,
        DEST_IMAGE => RequestType::Image,
        DEST_FONT => RequestType::Font,
        DEST_MEDIA => RequestType::Media,
        DEST_XHR => RequestType::Xhr,
        DEST_PING => RequestType::Ping,
        DEST_WEBSOCKET => RequestType::Websocket,
        _ => RequestType::Other,
    }
}

fn unfiltered() -> i32 {
    UNFILTERED.fetch_add(1, Ordering::Relaxed);
    FILTER_ALLOW
}

/// The request filter the engine calls (`SydoraRequestFilter`). Thread-safe;
/// takes a read lock and an `Arc` clone, never waits for a load.
///
/// # Safety
/// `request` is NULL or points to a `SydoraFilterRequest` whose strings are
/// valid for the call (the engine's contract).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sydora_privacy_filter(request: *const SydoraFilterRequest) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| unsafe { decide(request) }));
    result.unwrap_or_else(|_| unfiltered())
}

unsafe fn decide(request: *const SydoraFilterRequest) -> i32 {
    if request.is_null() {
        return unfiltered();
    }
    // Read the size first: an older engine's struct may be shorter.
    let size = unsafe { std::ptr::addr_of!((*request).struct_size).read() } as usize;
    if size < std::mem::size_of::<SydoraFilterRequest>() {
        return unfiltered();
    }
    let request = unsafe { &*request };
    if !ENABLED.load(Ordering::Relaxed) {
        return unfiltered();
    }
    let Some(active) = active() else {
        return unfiltered();
    };
    let Some(url) = (unsafe { text(request.url) }) else {
        return unfiltered();
    };
    let kind = request_type(request.destination);
    CHECKED.fetch_add(1, Ordering::Relaxed);
    if kind == RequestType::Document {
        // The page the user asked for; ads are filtered inside it.
        return FILTER_ALLOW;
    }
    let top = unsafe { text(request.top_frame_origin) }.unwrap_or("");
    let initiator = unsafe { text(request.initiator_origin) }.unwrap_or("");
    let source = [top, initiator].into_iter().find(|s| !s.is_empty()).unwrap_or(url);
    let decision = active.engine.check(url, source, kind, &active.profile);
    if decision.block {
        BLOCKED.fetch_add(1, Ordering::Relaxed);
        FILTER_BLOCK
    } else {
        FILTER_ALLOW
    }
}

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

fn load(manifest_path: &Path, cache_path: Option<&Path>) -> i32 {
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
    let sources: Vec<ListSource<'_>> = manifest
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
    let profile = active()
        .map(|a| a.profile.clone())
        .unwrap_or_else(|| ProfilePolicy::new("default", Policy::Balanced));
    set_active(Active {
        engine: Arc::new(engine),
        profile,
        list_count: sources.len() as u32,
        from_cache,
    });
    LOAD_OK
}

/// Loads (or reloads) the lists described by the manifest at `lists_json`
/// and makes them active. `cache` (may be NULL) is where the compiled engine
/// is kept between launches. Compiles in about 0.1 s when the cache is
/// missing or stale: call it off the main thread. On any failure the engine
/// that was active stays active.
///
/// # Safety
/// The arguments are NULL or NUL-terminated UTF-8 paths.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sydora_privacy_load(lists_json: *const c_char, cache: *const c_char) -> i32 {
    let Some(manifest) = (unsafe { text(lists_json) }) else {
        return LOAD_BAD_ARGUMENT;
    };
    let cache = unsafe { text(cache) }.filter(|c| !c.is_empty());
    catch_unwind(|| load(Path::new(manifest), cache.map(Path::new))).unwrap_or(LOAD_FAILED)
}

/// Turns filtering on (non-zero) or off (0) for every profile.
#[unsafe(no_mangle)]
pub extern "C" fn sydora_privacy_set_enabled(enabled: i32) {
    ENABLED.store(enabled != 0, Ordering::Relaxed);
}

/// Adds (`enabled` non-zero) or removes the user's exception for a site:
/// its pages load everything. Returns 0, or -1 for a host that isn't one.
///
/// # Safety
/// `host` is NULL or a NUL-terminated UTF-8 string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sydora_privacy_set_site_exception(host: *const c_char, enabled: i32) -> i32 {
    let Some(host) = (unsafe { text(host) }) else {
        return -1;
    };
    let Ok(mut slot) = ACTIVE.write() else {
        return -1;
    };
    let Some(current) = slot.as_ref() else {
        return -1;
    };
    let mut profile = current.profile.clone();
    let ok = if enabled != 0 {
        profile.exceptions.add(host).is_ok()
    } else {
        profile.exceptions.remove(host);
        true
    };
    if !ok {
        return -1;
    }
    *slot = Some(Arc::new(Active {
        engine: current.engine.clone(),
        profile,
        list_count: current.list_count,
        from_cache: current.from_cache,
    }));
    0
}

/// Fills `out` with the current state and counters. Returns 0, or -1 for
/// a NULL `out`.
///
/// # Safety
/// `out` is NULL or points to writable memory for a `SydoraPrivacyStats`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sydora_privacy_stats(out: *mut SydoraPrivacyStats) -> i32 {
    if out.is_null() {
        return -1;
    }
    let active = active();
    let state = match (&active, ENABLED.load(Ordering::Relaxed)) {
        (_, false) => STATE_OFF,
        (None, true) => STATE_NO_LISTS,
        (Some(_), true) => STATE_PROTECTED,
    };
    let stats = SydoraPrivacyStats {
        state,
        list_count: active.as_ref().map_or(0, |a| a.list_count),
        compiled_from_cache: active.as_ref().map_or(0, |a| a.from_cache as u32),
        checked: CHECKED.load(Ordering::Relaxed),
        blocked: BLOCKED.load(Ordering::Relaxed),
        unfiltered: UNFILTERED.load(Ordering::Relaxed),
    };
    unsafe { out.write(stats) };
    0
}

/// Drops the active engine, the exceptions and the counters, and turns
/// filtering on. For tests and the self-test.
#[unsafe(no_mangle)]
pub extern "C" fn sydora_privacy_reset() {
    if let Ok(mut slot) = ACTIVE.write() {
        *slot = None;
    }
    ENABLED.store(true, Ordering::Relaxed);
    CHECKED.store(0, Ordering::Relaxed);
    BLOCKED.store(0, Ordering::Relaxed);
    UNFILTERED.store(0, Ordering::Relaxed);
}
