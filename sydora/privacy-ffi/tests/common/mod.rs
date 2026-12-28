//! What the tests of the C ABI share. The filter's state is process-wide:
//! every test holds LOCK.
#![allow(dead_code)]

use std::ffi::CString;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use sydora_privacy_ffi::*;

pub static LOCK: Mutex<()> = Mutex::new(());

pub const LIST: &str = include_str!("../../../privacy/fixtures/test-list.txt");
pub const PAGE: &str = "https://site.example";

pub fn folder(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("sydora-privacy-ffi-{}-{name}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

pub fn write_lists(dir: &Path, text: &str, sha: &str, bytes: usize) -> CString {
    std::fs::write(dir.join("test.txt"), text).unwrap();
    let manifest = format!(
        r#"{{"lists":[{{"id":"test","file":"test.txt","sequence":1,"sha256":"{sha}","bytes":{bytes}}}]}}"#
    );
    let path = dir.join("lists.json");
    std::fs::write(&path, manifest).unwrap();
    CString::new(path.to_str().unwrap()).unwrap()
}

pub fn good_lists(dir: &Path) -> CString {
    let sha = sydora_privacy::engine::sha256_hex(LIST.as_bytes());
    write_lists(dir, LIST, &sha, LIST.len())
}

pub fn cstr(s: &str) -> CString {
    CString::new(s).unwrap()
}

pub fn ask(url: &str, top: &str, destination: i32) -> i32 {
    ask_from(url, top, destination, 0)
}

pub fn ask_private(url: &str, top: &str, destination: i32) -> i32 {
    ask_from(url, top, destination, 1)
}

fn ask_from(url: &str, top: &str, destination: i32, off_the_record: u8) -> i32 {
    let (url, top, initiator) = (cstr(url), cstr(top), cstr(top));
    let request = SydoraFilterRequest {
        struct_size: std::mem::size_of::<SydoraFilterRequest>() as u32,
        destination,
        url: url.as_ptr(),
        top_frame_origin: top.as_ptr(),
        initiator_origin: initiator.as_ptr(),
        off_the_record,
    };
    unsafe { sydora_privacy_filter(&request) }
}

pub fn stats() -> SydoraPrivacyStats {
    let mut out = SydoraPrivacyStats::default();
    assert_eq!(unsafe { sydora_privacy_stats(&mut out) }, 0);
    out
}

pub fn reset() {
    sydora_privacy_reset();
}

/// `reset`, then the test list loaded.
pub fn load_test_list(name: &str) {
    reset();
    let lists = good_lists(&folder(name));
    assert_eq!(unsafe { sydora_privacy_load(lists.as_ptr(), std::ptr::null()) }, LOAD_OK);
}

pub fn except(hosts: &str) -> i32 {
    unsafe { sydora_privacy_set_site_exceptions(cstr(hosts).as_ptr()) }
}
