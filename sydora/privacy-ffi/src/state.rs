//! What the filter knows, process-wide: the active lists, the user's
//! settings and the counters.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex, RwLock};

use sydora_privacy::engine::PrivacyEngine;
use sydora_privacy::policy::{Policy, ProfilePolicy, SiteExceptions};

pub(crate) struct Active {
    pub engine: PrivacyEngine,
    pub list_count: u32,
    pub from_cache: bool,
}

static ACTIVE: RwLock<Option<Arc<Active>>> = RwLock::new(None);
static ENABLED: AtomicBool = AtomicBool::new(true);
/// Kept apart from the lists: the user's exceptions are set before the lists
/// are loaded, and outlive a reload.
static PROFILE: LazyLock<RwLock<Arc<Profile>>> = LazyLock::new(|| RwLock::new(Arc::default()));

pub(crate) static CHECKED: AtomicU64 = AtomicU64::new(0);
pub(crate) static BLOCKED: AtomicU64 = AtomicU64::new(0);
pub(crate) static UNFILTERED: AtomicU64 = AtomicU64::new(0);

/// Sites with a count of their own; beyond it, only the total grows.
const MAX_COUNTED_SITES: usize = 2_000;

/// Blocked requests by the page's site, private windows' apart. This is
/// browsing history in disguise: memory only, cleared with the history.
static BLOCKED_BY_SITE: LazyLock<Mutex<HashMap<(bool, String), u64>>> = LazyLock::new(Mutex::default);

pub(crate) struct Profile(ProfilePolicy);

impl Default for Profile {
    fn default() -> Self {
        Profile(ProfilePolicy::new("default", Policy::Balanced))
    }
}

impl std::ops::Deref for Profile {
    type Target = ProfilePolicy;
    fn deref(&self) -> &ProfilePolicy {
        &self.0
    }
}

impl Profile {
    /// Whether the user turned the filter off for the site of `origin`.
    pub fn excepts_url(&self, origin: &str) -> bool {
        !self.exceptions.is_empty() && host_of(origin).is_some_and(|h| self.exceptions.covering(h).is_some())
    }
}

/// The host of an origin or an http(s) address.
pub(crate) fn host_of(origin: &str) -> Option<&str> {
    let rest = origin.split_once("://")?.1;
    let authority = rest.split(['/', '?', '#']).next()?;
    let host = if authority.starts_with('[') {
        authority.split_inclusive(']').next()?
    } else {
        authority.split(':').next()?
    };
    (!host.is_empty()).then_some(host)
}

pub(crate) fn active() -> Option<Arc<Active>> {
    ACTIVE.read().ok().and_then(|a| a.clone())
}

pub(crate) fn set_active(next: Option<Active>) {
    if let Ok(mut slot) = ACTIVE.write() {
        *slot = next.map(Arc::new);
    }
}

pub(crate) fn enabled() -> bool {
    ENABLED.load(Ordering::Relaxed)
}

pub(crate) fn set_enabled(enabled: bool) {
    ENABLED.store(enabled, Ordering::Relaxed);
}

pub(crate) fn profile() -> Arc<Profile> {
    PROFILE.read().map(|p| p.clone()).unwrap_or_default()
}

/// Makes `hosts` the sites the filter leaves alone; returns how many aren't
/// host names (or are beyond the limit) and were left out.
pub(crate) fn set_exceptions<'a>(hosts: impl Iterator<Item = &'a str>) -> usize {
    let mut exceptions = SiteExceptions::new();
    let refused = hosts.filter(|h| exceptions.add(h).is_err()).count();
    if let Ok(mut slot) = PROFILE.write() {
        let mut next = ProfilePolicy::clone(&slot.0);
        next.exceptions = exceptions;
        *slot = Arc::new(Profile(next));
    }
    refused
}

pub(crate) fn count_blocked(top: &str, off_the_record: bool) {
    BLOCKED.fetch_add(1, Ordering::Relaxed);
    let Some(host) = host_of(top) else { return };
    let Ok(mut sites) = BLOCKED_BY_SITE.lock() else { return };
    let key = (off_the_record, host.to_string());
    if let Some(count) = sites.get_mut(&key) {
        *count += 1;
    } else if sites.len() < MAX_COUNTED_SITES {
        sites.insert(key, 1);
    }
}

pub(crate) fn blocked_on(host: &str, off_the_record: bool) -> u64 {
    BLOCKED_BY_SITE
        .lock()
        .ok()
        .and_then(|sites| sites.get(&(off_the_record, host.to_ascii_lowercase())).copied())
        .unwrap_or(0)
}

pub(crate) fn clear_site_counts(only_off_the_record: bool) {
    if let Ok(mut sites) = BLOCKED_BY_SITE.lock() {
        sites.retain(|(off_the_record, _), _| only_off_the_record && !off_the_record);
    }
}

pub(crate) fn reset() {
    set_active(None);
    set_enabled(true);
    set_exceptions(std::iter::empty());
    clear_site_counts(false);
    for counter in [&CHECKED, &BLOCKED, &UNFILTERED] {
        counter.store(0, Ordering::Relaxed);
    }
}
