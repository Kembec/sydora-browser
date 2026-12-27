//! C ABI of the Sydora Privacy Engine (RF-004).
//!
//! The app links this crate inside its Rust library (sydora/rust) and hands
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
use std::sync::atomic::Ordering;

use sydora_privacy::engine::RequestType;

mod cosmetic;
mod lists;
mod state;

pub use cosmetic::{SydoraCosmeticFilter, SydoraDocument, SydoraScriptSink, sydora_privacy_cosmetic_filter};
use state::{BLOCKED, CHECKED, UNFILTERED, active};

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
    if !state::enabled() {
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
    let decision = active.engine.check(url, source, kind, &state::profile());
    if decision.block {
        state::count_blocked(top, request.off_the_record != 0);
        FILTER_BLOCK
    } else {
        FILTER_ALLOW
    }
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
    catch_unwind(|| lists::load(Path::new(manifest), cache.map(Path::new))).unwrap_or(LOAD_FAILED)
}

/// Turns filtering on (non-zero) or off (0) for every profile.
#[unsafe(no_mangle)]
pub extern "C" fn sydora_privacy_set_enabled(enabled: i32) {
    state::set_enabled(enabled != 0);
}

/// Makes `hosts` (separated by newlines) the sites the filter leaves alone,
/// with their subdomains: their pages load and show everything. Replaces the
/// previous ones; works before any list is loaded. Returns how many entries
/// were refused (not a host name), or -1 when `hosts` isn't text.
///
/// # Safety
/// `hosts` is NULL or a NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sydora_privacy_set_site_exceptions(hosts: *const c_char) -> i32 {
    let Some(hosts) = (unsafe { text(hosts) }) else {
        return -1;
    };
    let hosts = hosts.lines().map(str::trim).filter(|h| !h.is_empty());
    state::set_exceptions(hosts) as i32
}

/// How many requests were blocked on the pages of `host` since the app
/// started or the counts were cleared; a private window's are apart.
///
/// # Safety
/// `host` is NULL or a NUL-terminated string.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn sydora_privacy_site_blocked(host: *const c_char, off_the_record: i32) -> u64 {
    unsafe { text(host) }.map_or(0, |h| state::blocked_on(h, off_the_record != 0))
}

/// Forgets the counts per site (with the history), or only the private
/// windows' (when the last one closes).
#[unsafe(no_mangle)]
pub extern "C" fn sydora_privacy_clear_site_counts(only_off_the_record: i32) {
    state::clear_site_counts(only_off_the_record != 0);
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
    let state = match (&active, state::enabled()) {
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
    state::reset();
    cosmetic::forget_pages();
}
