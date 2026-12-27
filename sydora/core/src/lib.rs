//! Sydora's core: the work behind the interface, in Rust.
//!
//! The interface (AppKit, SwiftUI) and Chromium's layer stay in their own
//! languages; everything between them that scans, ranks, parses or writes
//! belongs here (sydora/docs/RUST.md). Swift reaches it only through the C
//! interface in [`ffi`] (include/sydora_core.h).
//!
//! - [`index`]: pages visited, in memory, ranked and searchable in
//!   microseconds. Safe code, no I/O.
//! - [`store`]: the same pages in SQLite, read and written on a thread of
//!   its own.
//! - [`history`]: both together, as the command bar uses them.
//! - [`filter`]: typed words against the tabs' texts.
#![deny(unsafe_op_in_unsafe_fn)]

pub mod ffi;
pub mod filter;
pub mod history;
pub mod index;
mod sqlite;
pub mod store;
