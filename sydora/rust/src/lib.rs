//! All of Sydora's Rust as the one static library the app links
//! (sydora/scripts/build-rust.sh, App/Package.swift).
//!
//! Two Rust static libraries in one program define the same runtime symbols
//! (`rust_eh_personality` and others) and do not link. So the crates with a C
//! interface meet here, over one standard library. There is no code of its
//! own here: a new crate with a C interface is a dependency and a line below.
//!
//! - `sydora_core`: `sydora_history_*`, `sydora_filter_*` (sydora/docs/RUST.md)
//! - `sydora_privacy_ffi`: `sydora_privacy_*` (sydora/docs/PRIVACY-ENGINE.md)

pub use sydora_core::ffi::*;
pub use sydora_privacy_ffi::*;
