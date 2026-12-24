//! The C ABI end to end, as the app and the engine use it. The engine's
//! state is process-wide, so the tests run one at a time (LOCK).

use std::ffi::{CString, c_char};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use sydora_privacy_ffi::*;

static LOCK: Mutex<()> = Mutex::new(());

const LIST: &str = include_str!("../../privacy/fixtures/test-list.txt");
const PAGE: &str = "https://site.example";

fn folder(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("sydora-privacy-ffi-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn write_lists(dir: &Path, text: &str, sha: &str, bytes: usize) -> CString {
    std::fs::write(dir.join("test.txt"), text).unwrap();
    let manifest = format!(
        r#"{{"lists":[{{"id":"test","file":"test.txt","sequence":1,"sha256":"{sha}","bytes":{bytes}}}]}}"#
    );
    let path = dir.join("lists.json");
    std::fs::write(&path, manifest).unwrap();
    CString::new(path.to_str().unwrap()).unwrap()
}

fn good_lists(dir: &Path) -> CString {
    let sha = sydora_privacy::engine::sha256_hex(LIST.as_bytes());
    write_lists(dir, LIST, &sha, LIST.len())
}

fn cstr(s: &str) -> CString {
    CString::new(s).unwrap()
}

fn ask(url: &str, top: &str, destination: i32) -> i32 {
    let (url, top, initiator) = (cstr(url), cstr(top), cstr(top));
    let request = SydoraFilterRequest {
        struct_size: std::mem::size_of::<SydoraFilterRequest>() as u32,
        destination,
        url: url.as_ptr(),
        top_frame_origin: top.as_ptr(),
        initiator_origin: initiator.as_ptr(),
        off_the_record: 0,
    };
    unsafe { sydora_privacy_filter(&request) }
}

fn stats() -> SydoraPrivacyStats {
    let mut out = SydoraPrivacyStats::default();
    assert_eq!(unsafe { sydora_privacy_stats(&mut out) }, 0);
    out
}

fn reset() {
    sydora_privacy_reset();
}

#[test]
fn nothing_loaded_lets_requests_through_and_says_so() {
    let _g = LOCK.lock().unwrap();
    reset();
    assert_eq!(ask("https://ads.example/banner.js", PAGE, DEST_SCRIPT), FILTER_ALLOW);
    let s = stats();
    assert_eq!(s.state, STATE_NO_LISTS);
    assert_eq!(s.unfiltered, 1);
    assert_eq!(s.blocked, 0);
}

#[test]
fn verified_lists_block_third_party_ads() {
    let _g = LOCK.lock().unwrap();
    reset();
    let dir = folder("verified");
    let lists = good_lists(&dir);
    let cache = cstr(dir.join("engine.cache").to_str().unwrap());
    assert_eq!(unsafe { sydora_privacy_load(lists.as_ptr(), cache.as_ptr()) }, LOAD_OK);
    assert_eq!(ask("https://ads.example/banner.js", PAGE, DEST_SCRIPT), FILTER_BLOCK);
    assert_eq!(ask("https://site.example/app.js", PAGE, DEST_SCRIPT), FILTER_ALLOW);
    let s = stats();
    assert_eq!(s.state, STATE_PROTECTED);
    assert_eq!((s.checked, s.blocked), (2, 1));
    assert!(dir.join("engine.cache").exists(), "the compiled engine is cached");
}

#[test]
fn private_windows_are_filtered_too() {
    let _g = LOCK.lock().unwrap();
    reset();
    let dir = folder("private");
    let lists = good_lists(&dir);
    assert_eq!(unsafe { sydora_privacy_load(lists.as_ptr(), std::ptr::null()) }, LOAD_OK);
    let (url, top) = (cstr("https://ads.example/pixel.gif"), cstr(PAGE));
    let request = SydoraFilterRequest {
        struct_size: std::mem::size_of::<SydoraFilterRequest>() as u32,
        destination: DEST_IMAGE,
        url: url.as_ptr(),
        top_frame_origin: top.as_ptr(),
        initiator_origin: top.as_ptr(),
        off_the_record: 1,
    };
    assert_eq!(unsafe { sydora_privacy_filter(&request) }, FILTER_BLOCK);
}

#[test]
fn a_cached_engine_loads_without_recompiling_and_a_tampered_one_is_rebuilt() {
    let _g = LOCK.lock().unwrap();
    reset();
    let dir = folder("cache");
    let lists = good_lists(&dir);
    let cache_path = dir.join("engine.cache");
    let cache = cstr(cache_path.to_str().unwrap());
    assert_eq!(unsafe { sydora_privacy_load(lists.as_ptr(), cache.as_ptr()) }, LOAD_OK);
    assert_eq!(stats().compiled_from_cache, 0);
    reset();
    assert_eq!(unsafe { sydora_privacy_load(lists.as_ptr(), cache.as_ptr()) }, LOAD_OK);
    assert_eq!(stats().compiled_from_cache, 1);
    // Flip a byte at the end (the engine bytes): the SHA-256 check refuses
    // it and the lists are compiled again; protection stays on.
    let mut bytes = std::fs::read(&cache_path).unwrap();
    let last = bytes.len() - 1;
    bytes[last] ^= 0xff;
    std::fs::write(&cache_path, bytes).unwrap();
    reset();
    assert_eq!(unsafe { sydora_privacy_load(lists.as_ptr(), cache.as_ptr()) }, LOAD_OK);
    assert_eq!(stats().compiled_from_cache, 0);
    assert_eq!(ask("https://ads.example/banner.js", PAGE, DEST_SCRIPT), FILTER_BLOCK);
}

#[test]
fn a_list_that_does_not_match_its_pinned_hash_is_refused() {
    let _g = LOCK.lock().unwrap();
    reset();
    let dir = folder("hash");
    let sha = sydora_privacy::engine::sha256_hex(LIST.as_bytes());
    let tampered = LIST.replace("||ads.example^", "||site.example^");
    let lists = write_lists(&dir, &tampered, &sha, tampered.len());
    assert_eq!(unsafe { sydora_privacy_load(lists.as_ptr(), std::ptr::null()) }, LOAD_HASH_MISMATCH);
    assert_eq!(stats().state, STATE_NO_LISTS);
}

#[test]
fn a_list_of_the_wrong_size_is_refused() {
    let _g = LOCK.lock().unwrap();
    reset();
    let dir = folder("size");
    let sha = sydora_privacy::engine::sha256_hex(LIST.as_bytes());
    let lists = write_lists(&dir, LIST, &sha, LIST.len() + 1);
    assert_eq!(unsafe { sydora_privacy_load(lists.as_ptr(), std::ptr::null()) }, LOAD_BAD_LIST);
}

#[test]
fn a_failed_reload_keeps_the_last_good_engine() {
    let _g = LOCK.lock().unwrap();
    reset();
    let dir = folder("keep");
    let lists = good_lists(&dir);
    assert_eq!(unsafe { sydora_privacy_load(lists.as_ptr(), std::ptr::null()) }, LOAD_OK);
    let missing = cstr(dir.join("missing.json").to_str().unwrap());
    assert_eq!(unsafe { sydora_privacy_load(missing.as_ptr(), std::ptr::null()) }, LOAD_BAD_MANIFEST);
    assert_eq!(stats().state, STATE_PROTECTED);
    assert_eq!(ask("https://ads.example/banner.js", PAGE, DEST_SCRIPT), FILTER_BLOCK);
}

#[test]
fn turned_off_lets_everything_through() {
    let _g = LOCK.lock().unwrap();
    reset();
    let dir = folder("off");
    let lists = good_lists(&dir);
    assert_eq!(unsafe { sydora_privacy_load(lists.as_ptr(), std::ptr::null()) }, LOAD_OK);
    sydora_privacy_set_enabled(0);
    assert_eq!(ask("https://ads.example/banner.js", PAGE, DEST_SCRIPT), FILTER_ALLOW);
    assert_eq!(stats().state, STATE_OFF);
    sydora_privacy_set_enabled(1);
    assert_eq!(ask("https://ads.example/banner.js", PAGE, DEST_SCRIPT), FILTER_BLOCK);
}

#[test]
fn a_site_exception_lets_that_site_load_its_ads() {
    let _g = LOCK.lock().unwrap();
    reset();
    let dir = folder("exception");
    let lists = good_lists(&dir);
    assert_eq!(unsafe { sydora_privacy_load(lists.as_ptr(), std::ptr::null()) }, LOAD_OK);
    let host = cstr("site.example");
    assert_eq!(unsafe { sydora_privacy_set_site_exception(host.as_ptr(), 1) }, 0);
    assert_eq!(ask("https://ads.example/banner.js", PAGE, DEST_SCRIPT), FILTER_ALLOW);
    assert_eq!(ask("https://ads.example/banner.js", "https://other.example", DEST_SCRIPT), FILTER_BLOCK);
    assert_eq!(unsafe { sydora_privacy_set_site_exception(host.as_ptr(), 0) }, 0);
    assert_eq!(ask("https://ads.example/banner.js", PAGE, DEST_SCRIPT), FILTER_BLOCK);
}

#[test]
fn top_level_pages_are_never_blocked() {
    let _g = LOCK.lock().unwrap();
    reset();
    let dir = folder("document");
    let lists = good_lists(&dir);
    assert_eq!(unsafe { sydora_privacy_load(lists.as_ptr(), std::ptr::null()) }, LOAD_OK);
    assert_eq!(ask("https://ads.example/", "", DEST_DOCUMENT), FILTER_ALLOW);
}

#[test]
fn malformed_requests_are_let_through_not_crashed_on() {
    let _g = LOCK.lock().unwrap();
    reset();
    let dir = folder("malformed");
    let lists = good_lists(&dir);
    assert_eq!(unsafe { sydora_privacy_load(lists.as_ptr(), std::ptr::null()) }, LOAD_OK);
    assert_eq!(unsafe { sydora_privacy_filter(std::ptr::null()) }, FILTER_ALLOW);
    // An older engine's smaller struct.
    let url = cstr("https://ads.example/banner.js");
    let mut request = SydoraFilterRequest {
        struct_size: 4,
        destination: DEST_SCRIPT,
        url: url.as_ptr(),
        top_frame_origin: std::ptr::null(),
        initiator_origin: std::ptr::null(),
        off_the_record: 0,
    };
    assert_eq!(unsafe { sydora_privacy_filter(&request) }, FILTER_ALLOW);
    // NULL url, NULL origins, invalid UTF-8, unknown destination.
    request.struct_size = std::mem::size_of::<SydoraFilterRequest>() as u32;
    request.url = std::ptr::null();
    assert_eq!(unsafe { sydora_privacy_filter(&request) }, FILTER_ALLOW);
    let bad = [0xffu8, 0xfe, 0];
    request.url = bad.as_ptr() as *const c_char;
    assert_eq!(unsafe { sydora_privacy_filter(&request) }, FILTER_ALLOW);
    request.url = url.as_ptr();
    request.destination = 999;
    let _ = unsafe { sydora_privacy_filter(&request) };
    assert_eq!(unsafe { sydora_privacy_load(std::ptr::null(), std::ptr::null()) }, LOAD_BAD_ARGUMENT);
}
