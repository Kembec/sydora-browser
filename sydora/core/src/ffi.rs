//! The C interface Swift calls (include/sydora_core.h). Text goes in as
//! UTF-8 bytes with a length and comes out owned by the result, until the
//! caller frees it. No panic crosses it: a call that fails answers as if
//! nothing was found.

use crate::filter::Filter;
use crate::history::History;
use crate::index::{Entry, Scope};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::ptr;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct SydoraText {
    bytes: *const u8,
    length: usize,
}

impl SydoraText {
    fn of(text: &str) -> Self {
        SydoraText { bytes: text.as_ptr(), length: text.len() }
    }

    /// # Safety
    /// `bytes` points to `length` readable bytes that outlive the call.
    unsafe fn read<'a>(self) -> &'a str {
        if self.bytes.is_null() || self.length == 0 {
            return "";
        }
        // SAFETY: the caller's promise above.
        std::str::from_utf8(unsafe { std::slice::from_raw_parts(self.bytes, self.length) }).unwrap_or("")
    }
}

#[repr(C)]
pub struct SydoraPage {
    profile: SydoraText,
    url: SydoraText,
    title: SydoraText,
    visits: i64,
    last_visit: f64,
}

#[repr(C)]
pub struct SydoraPages {
    pages: *const SydoraPage,
    count: usize,
    owner: *mut Owner,
}

/// What a result's texts point into. A completion is a page whose title is
/// the completed text.
pub struct Owner {
    _entries: Vec<Entry>,
    pages: Vec<SydoraPage>,
}

impl SydoraPages {
    const NONE: SydoraPages = SydoraPages { pages: ptr::null(), count: 0, owner: ptr::null_mut() };

    fn new(entries: Vec<Entry>) -> Self {
        if entries.is_empty() {
            return Self::NONE;
        }
        // The texts live on the heap: moving `entries` leaves them in place.
        let pages = entries
            .iter()
            .map(|entry| SydoraPage {
                profile: SydoraText::of(&entry.profile),
                url: SydoraText::of(&entry.url),
                title: SydoraText::of(&entry.title),
                visits: entry.visits,
                last_visit: entry.last_visit,
            })
            .collect();
        let owner = Box::new(Owner { _entries: entries, pages });
        SydoraPages { pages: owner.pages.as_ptr(), count: owner.pages.len(), owner: Box::into_raw(owner) }
    }
}

/// # Safety
/// `history` is null or came from `sydora_history_open` and is not closed.
unsafe fn with<T>(history: *const History, otherwise: T, run: impl FnOnce(&History) -> T) -> T {
    // SAFETY: the caller's promise above.
    let Some(history) = (unsafe { history.as_ref() }) else { return otherwise };
    catch_unwind(AssertUnwindSafe(|| run(history))).unwrap_or(otherwise)
}

fn scope(profile: &str, all_profiles: bool) -> Scope<'_> {
    if all_profiles {
        Scope::All
    } else {
        Scope::Profile(profile)
    }
}

/// # Safety
/// `path` is readable for the call. Every function below also needs a
/// `history` that is null or open.
#[no_mangle]
pub unsafe extern "C" fn sydora_history_open(path: SydoraText) -> *mut History {
    // SAFETY: the caller's promise.
    let path = PathBuf::from(unsafe { path.read() });
    catch_unwind(|| History::open(path))
        .ok()
        .and_then(Result::ok)
        .map_or(ptr::null_mut(), |history| Box::into_raw(Box::new(history)))
}

/// Writes what is left and closes the file.
/// # Safety
/// `history` is not used again.
#[no_mangle]
pub unsafe extern "C" fn sydora_history_close(history: *mut History) {
    if !history.is_null() {
        // SAFETY: it came from `Box::into_raw` above and is closed once.
        let history = unsafe { Box::from_raw(history) };
        let _ = catch_unwind(AssertUnwindSafe(|| drop(history)));
    }
}

/// # Safety
/// See `sydora_history_open`.
#[no_mangle]
pub unsafe extern "C" fn sydora_history_record(
    history: *const History,
    profile: SydoraText,
    url: SydoraText,
    title: SydoraText,
    at: f64,
) {
    // SAFETY: the caller's promise.
    unsafe { with(history, (), |history| history.record(profile.read(), url.read(), title.read(), at)) }
}

/// # Safety
/// See `sydora_history_open`.
#[no_mangle]
pub unsafe extern "C" fn sydora_history_set_title(
    history: *const History,
    profile: SydoraText,
    url: SydoraText,
    title: SydoraText,
) {
    // SAFETY: the caller's promise.
    unsafe { with(history, (), |history| history.set_title(profile.read(), url.read(), title.read())) }
}

/// # Safety
/// See `sydora_history_open`. Free the result with `sydora_pages_free`.
#[no_mangle]
pub unsafe extern "C" fn sydora_history_search(
    history: *const History,
    query: SydoraText,
    profile: SydoraText,
    all_profiles: bool,
    limit: usize,
) -> SydoraPages {
    // SAFETY: the caller's promise.
    unsafe {
        with(history, SydoraPages::NONE, |history| {
            SydoraPages::new(history.search(query.read(), scope(profile.read(), all_profiles), limit))
        })
    }
}

/// # Safety
/// See `sydora_history_open`. Free the result with `sydora_pages_free`.
#[no_mangle]
pub unsafe extern "C" fn sydora_history_recent(
    history: *const History,
    profile: SydoraText,
    all_profiles: bool,
    limit: usize,
) -> SydoraPages {
    // SAFETY: the caller's promise.
    unsafe {
        with(history, SydoraPages::NONE, |history| {
            SydoraPages::new(history.recent(scope(profile.read(), all_profiles), limit))
        })
    }
}

/// None, or one page: its address, and the completed text as its title.
/// # Safety
/// See `sydora_history_open`. Free the result with `sydora_pages_free`.
#[no_mangle]
pub unsafe extern "C" fn sydora_history_complete(
    history: *const History,
    typed: SydoraText,
    profile: SydoraText,
) -> SydoraPages {
    // SAFETY: the caller's promise.
    unsafe {
        with(history, SydoraPages::NONE, |history| {
            let found = history.complete(typed.read(), profile.read());
            SydoraPages::new(Vec::from_iter(found.map(|completion| Entry {
                profile: String::new(),
                url: completion.url,
                title: completion.text,
                visits: 0,
                last_visit: 0.0,
            })))
        })
    }
}

/// None, or the page with this address.
/// # Safety
/// See `sydora_history_open`. Free the result with `sydora_pages_free`.
#[no_mangle]
pub unsafe extern "C" fn sydora_history_entry(
    history: *const History,
    url: SydoraText,
    profile: SydoraText,
) -> SydoraPages {
    // SAFETY: the caller's promise.
    unsafe {
        with(history, SydoraPages::NONE, |history| {
            SydoraPages::new(Vec::from_iter(history.entry(url.read(), profile.read())))
        })
    }
}

/// # Safety
/// See `sydora_history_open`.
#[no_mangle]
pub unsafe extern "C" fn sydora_history_flush(history: *const History) {
    // SAFETY: the caller's promise.
    unsafe { with(history, (), History::flush) }
}

/// # Safety
/// See `sydora_history_open`.
#[no_mangle]
pub unsafe extern "C" fn sydora_history_reload(history: *const History) {
    // SAFETY: the caller's promise.
    unsafe { with(history, (), History::reload) }
}

/// # Safety
/// See `sydora_history_open`.
#[no_mangle]
pub unsafe extern "C" fn sydora_history_lost_writes(history: *const History) -> u64 {
    // SAFETY: the caller's promise.
    unsafe { with(history, 0, History::lost_writes) }
}

/// # Safety
/// `pages` came from one of the functions above and is freed once.
#[no_mangle]
pub unsafe extern "C" fn sydora_pages_free(pages: SydoraPages) {
    if !pages.owner.is_null() {
        // SAFETY: it came from `Box::into_raw` in `SydoraPages::new`.
        drop(unsafe { Box::from_raw(pages.owner) });
    }
}

/// # Safety
/// `typed` is readable for the call. Free the result with `sydora_filter_free`.
#[no_mangle]
pub unsafe extern "C" fn sydora_filter_new(typed: SydoraText) -> *mut Filter {
    // SAFETY: the caller's promise.
    let typed = unsafe { typed.read() };
    catch_unwind(|| Filter::new(typed)).map_or(ptr::null_mut(), |filter| Box::into_raw(Box::new(filter)))
}

/// # Safety
/// `filter` is null or came from `sydora_filter_new` and is not freed;
/// `text` is readable for the call.
#[no_mangle]
pub unsafe extern "C" fn sydora_filter_matches(filter: *const Filter, text: SydoraText) -> bool {
    // SAFETY: the caller's promise.
    let (Some(filter), text) = (unsafe { filter.as_ref() }, unsafe { text.read() }) else { return false };
    catch_unwind(AssertUnwindSafe(|| filter.matches(text))).unwrap_or(false)
}

/// # Safety
/// `filter` came from `sydora_filter_new` and is freed once.
#[no_mangle]
pub unsafe extern "C" fn sydora_filter_free(filter: *mut Filter) {
    if !filter.is_null() {
        // SAFETY: it came from `Box::into_raw` above.
        drop(unsafe { Box::from_raw(filter) });
    }
}
