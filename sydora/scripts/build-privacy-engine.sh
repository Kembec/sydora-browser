#!/usr/bin/env bash
# build-privacy-engine.sh <out dir>: builds the Sydora Privacy Engine
# (sydora/privacy-ffi, Rust over Brave's adblock-rust) as a static library,
# <out dir>/release/libsydora_privacy_ffi.a, which App/Package.swift links.
#
# Always the release profile: a debug adblock-rust is too slow to sit in
# front of every request. --locked: the versions in Cargo.lock, nothing
# newer. The Rust version is the one in rust-toolchain.toml; rustup
# installs it on first use (about 500 MB). SYDORA_CARGO overrides the
# cargo to use (it must be that version).
set -euo pipefail

OUT="${1:?usage: build-privacy-engine.sh <out dir>}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CRATE="$ROOT/sydora/privacy-ffi"
TOOLCHAIN="$(sed -n 's/^channel *= *"\(.*\)"/\1/p' "$CRATE/rust-toolchain.toml")"

if [[ -n "${SYDORA_CARGO:-}" ]]; then
  CARGO=("$SYDORA_CARGO")
elif command -v rustup >/dev/null; then
  if ! grep -q "^$TOOLCHAIN" <<<"$(rustup toolchain list)"; then
    echo "build-privacy-engine: installing Rust $TOOLCHAIN with rustup (first build only)" >&2
    rustup toolchain install "$TOOLCHAIN" --profile minimal
  fi
  # By path: another rustc earlier in PATH (Homebrew's) would be used else.
  RUSTC="$(rustup which --toolchain "$TOOLCHAIN" rustc)"
  export RUSTC
  CARGO=("$(rustup which --toolchain "$TOOLCHAIN" cargo)")
else
  cat >&2 <<MSG
build-privacy-engine: Sydora's content blocker is written in Rust and needs
Rust $TOOLCHAIN. Install rustup (https://rustup.rs, or: brew install rustup),
then build again; it installs that version by itself.
MSG
  exit 1
fi

MACOSX_DEPLOYMENT_TARGET=15.0 "${CARGO[@]}" build --release --locked --lib \
  --manifest-path "$CRATE/Cargo.toml" --target-dir "$OUT" >&2
test -f "$OUT/release/libsydora_privacy_ffi.a"
