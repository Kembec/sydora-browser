//! Sydora Privacy Engine: the first vertical slice (RF-004).
//!
//! What this crate does, and only this:
//!
//! - [`lifecycle`]: verifies signed filter-list manifests (Ed25519 over the
//!   exact manifest bytes, SHA-256 of the list, size, sequence number,
//!   expiry) before any list is used, and keeps the last-known-good compiled
//!   engine active when an update fails. It never drops to "no protection"
//!   silently: [`lifecycle::ProtectionState`] says which state is active.
//! - [`engine`]: a thin wrapper over Brave's `adblock` crate (adblock-rust):
//!   network decisions, cosmetic selectors, compiled-engine cache.
//! - [`policy`]: Balanced / Strict / Custom presets and per-profile,
//!   per-site exceptions.
//! - [`shield`]: the counters the "Sydora Shield" UI reads (per tab, site and
//!   profile), bounded in memory.
//!
//! Filter lists are untrusted input. Nothing in this crate executes,
//! evaluates or injects code: scriptlet filters (`##+js(...)`) are parsed as
//! data and never turned into script text here (no scriptlet resources are
//! registered with adblock-rust, and [`engine::Cosmetic`] has no script
//! field). Scriptlet injection, if Sydora adds it, belongs to the browser
//! engine and runs in the page's isolated world (docs/PRIVACY-ENGINE.md).
//!
//! The crate has no `unsafe` code of its own.
#![forbid(unsafe_code)]

pub mod engine;
pub mod hex;
pub mod lifecycle;
pub mod manifest;
pub mod policy;
pub mod shield;

pub use engine::{CompileOptions, Cosmetic, Decision, PrivacyEngine, Reason, RequestType};
pub use lifecycle::{FilterLifecycle, Limits, ProtectionState};
pub use manifest::{ListManifest, ManifestEnvelope, TrustedKeys};
pub use policy::{Policy, ProfilePolicy, SiteExceptions};
