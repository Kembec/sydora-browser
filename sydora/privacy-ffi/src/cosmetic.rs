//! The cosmetic filter the app registers with the engine
//! (App/Sources/SydoraCore/include/SydoraCosmeticFilter.h): for each
//! document, `cosmetic.js` with the page's selectors as JSON, and later
//! more selectors for the classes and ids that appeared in it.

use std::collections::{HashSet, VecDeque};
use std::ffi::{c_char, c_void};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::{Arc, Mutex};

use serde::Deserialize;
use sydora_privacy::engine::Cosmetic;

use crate::state::{Active, active, enabled, profile};
use crate::text;

const PAGE_SCRIPT: &str = include_str!("cosmetic.js");
const REPORT_SCRIPT: &std::ffi::CStr = c"globalThis.__sydoraCosmetic?.report() ?? null";
const MAX_REPORT_BYTES: usize = 512 * 1024;
const MAX_REPORT_NAMES: usize = 4_000;

/// `SydoraDocument` from SydoraCosmeticFilter.h.
#[repr(C)]
pub struct SydoraDocument {
    pub struct_size: u32,
    pub url: *const c_char,
    pub top_frame_origin: *const c_char,
    pub off_the_record: u8,
}

pub type SydoraScriptSink = unsafe extern "C" fn(*mut c_void, *const c_char, usize);

/// `SydoraCosmeticFilter` from SydoraCosmeticFilter.h.
#[repr(C)]
pub struct SydoraCosmeticFilter {
    pub struct_size: u32,
    pub document_script: unsafe extern "C" fn(*const SydoraDocument, SydoraScriptSink, *mut c_void),
    pub report_script: *const c_char,
    pub report: unsafe extern "C" fn(*const SydoraDocument, *const c_char, SydoraScriptSink, *mut c_void),
}

// Only pointers to functions and to a constant.
unsafe impl Sync for SydoraCosmeticFilter {}

static FILTER: SydoraCosmeticFilter = SydoraCosmeticFilter {
    struct_size: std::mem::size_of::<SydoraCosmeticFilter>() as u32,
    document_script: sydora_document_script,
    report_script: REPORT_SCRIPT.as_ptr(),
    report: sydora_document_report,
};

/// The filter for `+[OACEngine setCosmeticFilter:]`; valid forever.
#[unsafe(no_mangle)]
pub extern "C" fn sydora_privacy_cosmetic_filter() -> *const SydoraCosmeticFilter {
    &FILTER
}

/// The generic-hiding exceptions of the pages looked up last: reports come
/// in series, and looking a page up costs far more than answering one.
static EXCEPTIONS: Mutex<VecDeque<RememberedPage>> = Mutex::new(VecDeque::new());
const REMEMBERED_PAGES: usize = 64;

struct RememberedPage {
    lists: Arc<Active>,
    url: String,
    /// None: the page takes no generic selectors.
    exceptions: Option<Arc<HashSet<String>>>,
}

fn remember(lists: &Arc<Active>, url: &str, cosmetic: Cosmetic) -> Option<Arc<HashSet<String>>> {
    let exceptions = (!cosmetic.generichide).then(|| Arc::new(cosmetic.generic_exceptions));
    if let Ok(mut pages) = EXCEPTIONS.lock() {
        pages.retain(|p| p.url != url && Arc::ptr_eq(&p.lists, lists));
        pages.truncate(REMEMBERED_PAGES - 1);
        pages.push_front(RememberedPage {
            lists: lists.clone(),
            url: url.to_string(),
            exceptions: exceptions.clone(),
        });
    }
    exceptions
}

fn remembered(lists: &Arc<Active>, url: &str) -> Option<Option<Arc<HashSet<String>>>> {
    let pages = EXCEPTIONS.lock().ok()?;
    pages
        .iter()
        .find(|p| p.url == url && Arc::ptr_eq(&p.lists, lists))
        .map(|p| p.exceptions.clone())
}

pub(crate) fn forget_pages() {
    if let Ok(mut pages) = EXCEPTIONS.lock() {
        pages.clear();
    }
}

/// A selector that could end its rule early would be CSS of its own.
fn only_a_selector(selector: &str) -> bool {
    !selector.contains(['{', '}'])
}

/// The page's lists, unless filtering is off, there are none, or the user
/// excepted the site the document is part of.
unsafe fn filtered<'a>(document: *const SydoraDocument) -> Option<(Arc<Active>, &'a str)> {
    if document.is_null() || !enabled() {
        return None;
    }
    let size = unsafe { std::ptr::addr_of!((*document).struct_size).read() } as usize;
    if size < std::mem::size_of::<SydoraDocument>() {
        return None;
    }
    let document = unsafe { &*document };
    let url = unsafe { text(document.url) }?;
    let top = unsafe { text(document.top_frame_origin) }.unwrap_or("");
    let lists = active()?;
    (!profile().excepts_url(top)).then_some((lists, url))
}

fn document_script(lists: &Arc<Active>, url: &str) -> Option<String> {
    let mut cosmetic = lists.engine.cosmetic(url, &profile());
    let hide: Vec<String> = std::mem::take(&mut cosmetic.hide_selectors)
        .into_iter()
        .filter(|s| only_a_selector(s))
        .collect();
    let procedural: Vec<serde_json::Value> = std::mem::take(&mut cosmetic.procedural_actions)
        .iter()
        .filter_map(|a| serde_json::from_str(a).ok())
        .collect();
    let generic = remember(lists, url, cosmetic).is_some();
    if hide.is_empty() && procedural.is_empty() && !generic {
        return None;
    }
    let data = serde_json::json!({ "hide": hide, "procedural": procedural, "generic": generic });
    Some(format!("({PAGE_SCRIPT})({data});"))
}

#[derive(Deserialize)]
struct Report {
    #[serde(default)]
    classes: Vec<String>,
    #[serde(default)]
    ids: Vec<String>,
}

fn answer(lists: &Arc<Active>, url: &str, report: &str) -> Option<String> {
    if report.len() > MAX_REPORT_BYTES {
        return None;
    }
    let report: Report = serde_json::from_str(report).ok()?;
    let exceptions = match remembered(lists, url) {
        Some(known) => known,
        None => remember(lists, url, lists.engine.cosmetic(url, &profile())),
    }?;
    let names = |list: &'_ [String]| -> Vec<String> { list.iter().take(MAX_REPORT_NAMES).cloned().collect() };
    let (classes, ids) = (names(&report.classes), names(&report.ids));
    let classes: Vec<&str> = classes.iter().map(String::as_str).collect();
    let ids: Vec<&str> = ids.iter().map(String::as_str).collect();
    let mut hide = lists.engine.generic_selectors(&classes, &ids, &exceptions);
    hide.retain(|s| only_a_selector(s));
    if hide.is_empty() {
        return None;
    }
    hide.sort();
    let hide = serde_json::to_string(&hide).ok()?;
    Some(format!("globalThis.__sydoraCosmetic?.hide({hide});"))
}

unsafe fn give(script: Option<String>, sink: SydoraScriptSink, context: *mut c_void) {
    if let Some(script) = script {
        unsafe { sink(context, script.as_ptr().cast(), script.len()) };
    }
}

/// `SydoraCosmeticFilter.document_script`.
///
/// # Safety
/// `document` is NULL or as SydoraCosmeticFilter.h describes it; `sink`
/// takes `context`.
pub unsafe extern "C" fn sydora_document_script(
    document: *const SydoraDocument,
    sink: SydoraScriptSink,
    context: *mut c_void,
) {
    let script = catch_unwind(AssertUnwindSafe(|| {
        let (lists, url) = unsafe { filtered(document) }?;
        document_script(&lists, url)
    }));
    unsafe { give(script.unwrap_or(None), sink, context) };
}

/// `SydoraCosmeticFilter.report`.
///
/// # Safety
/// As [`sydora_document_script`]; `report` is NULL or a NUL-terminated string.
pub unsafe extern "C" fn sydora_document_report(
    document: *const SydoraDocument,
    report: *const c_char,
    sink: SydoraScriptSink,
    context: *mut c_void,
) {
    let script = catch_unwind(AssertUnwindSafe(|| {
        let (lists, url) = unsafe { filtered(document) }?;
        answer(&lists, url, unsafe { text(report) }?)
    }));
    unsafe { give(script.unwrap_or(None), sink, context) };
}
