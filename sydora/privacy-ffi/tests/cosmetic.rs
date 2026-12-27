//! The cosmetic filter through its C interface, as the engine calls it.
//! What cosmetic.js does with a page is checked in a browser
//! (tests/cosmetic_page.mjs).

mod common;

use std::ffi::{CStr, c_char, c_void};

use common::*;
use sydora_privacy_ffi::*;

const NEWS: &str = "https://news.example/story";
const NEWS_TOP: &str = "https://news.example";

unsafe extern "C" fn take(context: *mut c_void, script: *const c_char, length: usize) {
    let bytes = unsafe { std::slice::from_raw_parts(script.cast::<u8>(), length) };
    unsafe { *context.cast::<Option<String>>() = Some(String::from_utf8(bytes.to_vec()).unwrap()) };
}

fn call(url: &str, top: &str, report: Option<&str>) -> Option<String> {
    let filter = unsafe { &*sydora_privacy_cosmetic_filter() };
    let (url, top) = (cstr(url), cstr(top));
    let document = SydoraDocument {
        struct_size: std::mem::size_of::<SydoraDocument>() as u32,
        url: url.as_ptr(),
        top_frame_origin: top.as_ptr(),
        off_the_record: 0,
    };
    let mut script: Option<String> = None;
    let context = (&raw mut script).cast();
    match report {
        None => unsafe { (filter.document_script)(&document, take, context) },
        Some(report) => unsafe { (filter.report)(&document, cstr(report).as_ptr(), take, context) },
    }
    script
}

/// The JSON a document's script carries.
fn data(script: &str) -> serde_json::Value {
    let start = script.rfind("}\n)({").expect("the data follows the function") + 4;
    serde_json::from_str(script[start..].strip_suffix(");").unwrap()).unwrap()
}

#[test]
fn a_page_gets_the_selectors_of_its_site() {
    let _g = LOCK.lock().unwrap();
    load_test_list("cosmetic");
    let data = data(&call(NEWS, NEWS_TOP, None).unwrap());
    let hide: Vec<&str> = data["hide"].as_array().unwrap().iter().map(|s| s.as_str().unwrap()).collect();
    assert!(hide.contains(&".ad-slot") && hide.contains(&".sponsored-box"), "{hide:?}");
    assert_eq!(data["generic"], true);
    let other = call("https://other.example/", "https://other.example", None).unwrap();
    assert!(!other.contains(".ad-slot"));
}

#[test]
fn sydoras_own_rules_reach_their_sites_and_no_other() {
    let _g = LOCK.lock().unwrap();
    load_test_list("sites");
    let hidden = |url: &str| -> String { data(&call(url, url, None).unwrap()).to_string() };
    let paper = hidden("https://larepublica.pe/");
    assert!(paper.contains(".ad-container") && paper.contains("_mgwidget"), "{paper}");
    let radio = hidden("https://rpp.pe/");
    for rule in [".banner:has(> .banner__cover)", "_Slot", ".column-fixed", ".col:has(", "repeat(auto-fit"] {
        assert!(radio.contains(rule), "{rule} in {radio}");
    }
    // One selector each, so all of it becomes CSS: nothing for the page script
    // to run again on every change.
    let rules = data(&call("https://rpp.pe/", "https://rpp.pe", None).unwrap())["procedural"].clone();
    assert!(rules.as_array().unwrap().iter().all(|r| r["selector"].as_array().unwrap().len() == 1), "{rules}");
    for elsewhere in ["https://other.example/", "https://notrpp.pe/"] {
        let text = hidden(elsewhere);
        assert!(!text.contains(".banner") && !text.contains(".ad-container"), "{elsewhere}: {text}");
    }
    assert_eq!(stats().list_count, 1, "the count is of the pinned lists");
}

/// A rule for every site would come from here unseen: each names its own.
#[test]
fn every_rule_of_sydoras_own_names_a_site() {
    let rules = include_str!("../src/sites.txt").lines().filter(|l| !l.is_empty() && !l.starts_with('!'));
    for rule in rules {
        let (site, selector) = rule.split_once("##").expect("a hiding rule");
        assert!(site.contains('.') && !site.contains('*') && !selector.is_empty(), "{rule}");
    }
}

#[test]
fn what_a_list_says_never_becomes_script_or_free_css() {
    let _g = LOCK.lock().unwrap();
    load_test_list("hostile");
    let script = call(NEWS, NEWS_TOP, None).unwrap();
    let text = data(&script).to_string();
    for hostile in ["javascript:", "set-constant", "window.alert", "background"] {
        assert!(!text.contains(hostile), "{hostile} in {text}");
    }
    let hide = data(&script)["hide"].to_string();
    assert!(!hide.contains(['{', '}']), "{hide}");
    assert!(text.contains("opacity: 0.5"), "a harmless :style() stays");
}

#[test]
fn a_report_is_answered_with_the_generic_selectors_it_needs() {
    let _g = LOCK.lock().unwrap();
    load_test_list("report");
    let report = r#"{"classes":["generic-ad-banner","headline"],"ids":["main"]}"#;
    let known = "globalThis.__sydoraCosmetic?.hide([\".generic-ad-banner\"]);";
    // With and without the page's own script asked for first.
    assert_eq!(call(NEWS, NEWS_TOP, Some(report)).as_deref(), Some(known));
    call(NEWS, NEWS_TOP, None);
    assert_eq!(call(NEWS, NEWS_TOP, Some(report)).as_deref(), Some(known));
    assert_eq!(call(NEWS, NEWS_TOP, Some(r#"{"classes":["headline"]}"#)), None);
    // $generichide: that site takes none.
    assert_eq!(call("https://docs.example/", "https://docs.example", Some(report)), None);
}

#[test]
fn off_or_excepted_pages_are_left_alone() {
    let _g = LOCK.lock().unwrap();
    reset();
    assert_eq!(call(NEWS, NEWS_TOP, None), None, "no lists");
    load_test_list("alone");
    except("news.example");
    assert_eq!(call(NEWS, NEWS_TOP, None), None);
    // A frame counts as the page it is in, whatever its own address.
    assert_eq!(call("https://frame.example/", NEWS_TOP, None), None);
    assert!(call(NEWS, "https://portal.example", None).is_some());
    except("");
    assert!(call(NEWS, NEWS_TOP, None).is_some());
    sydora_privacy_set_enabled(0);
    assert_eq!(call(NEWS, NEWS_TOP, None), None);
    reset();
}

#[test]
fn malformed_input_gets_no_answer() {
    let _g = LOCK.lock().unwrap();
    load_test_list("malformed-report");
    for report in ["", "null", "[]", "{", r#"{"classes":7}"#, r#"{"classes":[1]}"#] {
        assert_eq!(call(NEWS, NEWS_TOP, Some(report)), None, "{report}");
    }
    let many = format!(r#"{{"classes":["{}"]}}"#, "x".repeat(600 * 1024));
    assert_eq!(call(NEWS, NEWS_TOP, Some(&many)), None);
    let filter = unsafe { &*sydora_privacy_cosmetic_filter() };
    let mut script: Option<String> = None;
    let context: *mut c_void = (&raw mut script).cast();
    unsafe {
        (filter.document_script)(std::ptr::null(), take, context);
        (filter.report)(std::ptr::null(), std::ptr::null(), take, context);
        // An older engine's smaller struct.
        let old = SydoraDocument { struct_size: 8, url: std::ptr::null(), top_frame_origin: std::ptr::null(), off_the_record: 0 };
        (filter.document_script)(&old, take, context);
    }
    assert_eq!(script, None);
    assert!(unsafe { CStr::from_ptr(filter.report_script) }.to_str().unwrap().contains("report()"));
}
