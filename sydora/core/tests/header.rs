//! The C header and the Rust exports name the same functions.
use std::collections::BTreeSet;

fn names(text: &str, before: &str) -> BTreeSet<String> {
    text.split(before)
        .skip(1)
        .map(|rest| rest.chars().take_while(|c| c.is_ascii_alphanumeric() || *c == '_').collect::<String>())
        .collect()
}

#[test]
fn the_header_and_the_exports_name_the_same_functions() {
    let header = include_str!("../include/sydora_core.h");
    let code: String =
        header.lines().filter(|line| !line.trim_start().starts_with("//")).collect::<Vec<_>>().join("\n");
    let declared: BTreeSet<String> = code
        .split(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
        .filter(|word| word.starts_with("sydora_"))
        .map(str::to_owned)
        .collect();
    assert_eq!(declared, names(include_str!("../src/ffi.rs"), "pub unsafe extern \"C\" fn "));
}
