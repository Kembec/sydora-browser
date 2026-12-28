# Rust first

> **What Sydora computes, it computes in Rust. What it draws, it draws with
> the system.**

Work that scans, matches, ranks, parses, encodes or stores belongs in
[`sydora/core`](../core), a Rust crate linked into the app. New work of
that kind is written there from the start; existing Swift moves there when a
measurement shows it costs main-thread time ([PERFORMANCE.md](PERFORMANCE.md)).

## What goes where

| Layer | Language | Why |
|---|---|---|
| Indexes, search, text matching, storage behind the interface | **Rust** (`sydora/core`) | No reference counting or bridging per string, threads the compiler checks, the same speed in a debug build of the app |
| Request filtering, ad boxes, signed lists | **Rust** (`sydora/privacy`, linked through `sydora/privacy-ffi`) | [PRIVACY-ENGINE.md](PRIVACY-ENGINE.md) |
| Windows, sidebar, command bar, menus | Swift | AppKit and SwiftUI have no Rust interface of their own; a layer over them would add a crossing to every call and remove none of their work |
| Pages, network, GPU | C++ | Chromium. Sydora patches it as little as possible ([ENGINE.md](ENGINE.md)) |

So Rust does not make a sidebar lay out faster: there the cure is to ask for
less layout (one window instead of all, once instead of three times).

## Rules

1. **Small C interface.** `include/sydora_core.h` is all Swift sees;
   `tests/header.rs` fails when header and exports differ. Text crosses as
   UTF-8 with a length. Whoever allocates frees.
2. **`unsafe` only in `ffi.rs` and `sqlite.rs`**, each block with the reason
   it is sound. Everything else is safe Rust.
3. **No panic crosses into Swift.** Every entry point that can panic catches it and
   answers as if nothing was found.
4. **The main thread never waits for the disk**, except to flush at quit,
   around an import, and for the first question while the pages load.
5. **No dependency without a reason written here.** `sydora/core` has none: the
   only library is the system's SQLite. The filter's are in
   [PRIVACY-ENGINE.md](PRIVACY-ENGINE.md). `Cargo.lock` is committed and builds
   use `--locked`.
6. **Coarse calls.** One call answers one question; nothing calls into Rust
   per character or per row it could have looped over itself.
7. **Measured.** A move records before and after in PERFORMANCE.md.

## Building

`App/build.sh` runs Cargo before Swift, always in release. Install Rust from
<https://rustup.rs>; `rust-toolchain.toml` picks the version, the same in every crate.
The app itself links one library, [`sydora/rust`](../rust), which holds the
core and the content blocker (`sydora/scripts/build-rust.sh`): two Rust static
libraries in one program define the same runtime symbols and do not link. A
new crate with a C interface goes in there.

```bash
cargo test --locked --manifest-path sydora/core/Cargo.toml
```

## Next, in this order

| Work | Now | Why this place |
|---|---|---|
| Import of another browser's history | Swift, one SQL statement prepared per page, main thread | Freezes both windows while it runs; the core already owns the table |
| `Library.json` snapshot and encoding | Swift; the encoding is in the background, the copy it encodes is made on the main thread | Grows with the number of tabs |
| Theme colors (`SpaceTheme.layerImage`) | Swift, main thread, at most 160 × 160 pixels | Small: measure it before moving it |
