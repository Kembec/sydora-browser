#!/usr/bin/env bash
# Checks what building and running Sydora needs, and says how to fix what is
# missing. Changes nothing. Exit code: number of problems (0 = ready).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
problems=0
ok()   { printf '  \033[32mok\033[0m    %s\n' "$*"; }
warn() { printf '  \033[33mwarn\033[0m  %s\n' "$*"; }
bad()  { printf '  \033[31mfail\033[0m  %s\n' "$*"; problems=$((problems + 1)); }

echo "Sydora doctor ($ROOT)"
[[ "$(uname -s)" == Darwin ]] || bad "macOS is required"
[[ "$(uname -m)" == arm64 ]] && ok "Apple silicon" || bad "Apple silicon (arm64) is required; the engine is arm64 only"
macos="$(sw_vers -productVersion 2>/dev/null || echo 0)"
[[ "${macos%%.*}" -ge 15 ]] && ok "macOS $macos" || bad "macOS 15 or later is required (have $macos)"

if xcode="$(xcodebuild -version 2>/dev/null | head -1)"; then ok "$xcode"; else bad "Xcode not found: install it, then: sudo xcode-select -s /Applications/Xcode.app"; fi
swift="$( { xcrun swiftc --version 2>/dev/null || true; } | sed -n 's/.*Swift version \([0-9.]*\).*/\1/p')"
swift="${swift%%$'\n'*}"
IFS=. read -r swift_major swift_minor _ <<< "${swift:-0.0}"
if [[ -z "$swift" ]]; then bad "swiftc not found (xcrun swiftc)"
elif (( swift_major < 6 || (swift_major == 6 && ${swift_minor:-0} < 3) )); then bad "Swift $swift: Sydora needs Swift 6.3 or later (Xcode 26.6 or later; sydora/docs/KNOWN-ISSUES.md)"
else ok "Swift $swift"; fi

if cargo="$(cargo --version 2>/dev/null)"; then ok "$cargo"; else bad "cargo not found: Sydora's core is Rust; install it from https://rustup.rs (sydora/docs/RUST.md)"; fi

command -v git >/dev/null && ok "git $(git --version | awk '{print $3}')" || bad "git not found"
if command -v gh >/dev/null; then
  gh auth status >/dev/null 2>&1 && ok "gh signed in" || warn "gh not signed in: the engine comes over plain HTTPS instead (gh auth login)"
else warn "gh not installed: optional (brew install gh)"; fi
command -v shellcheck >/dev/null && ok "shellcheck" || warn "shellcheck not installed: CI lints scripts with it (brew install shellcheck)"

free_gb=$(( $(df -k "$ROOT" | awk 'NR==2 {print $4}') / 1024 / 1024 ))
[[ $free_gb -ge 3 ]] && ok "${free_gb} GB free" || bad "only ${free_gb} GB free: the engine and a build need ~3 GB"
[[ $free_gb -ge 80 ]] || warn "building the Chromium engine yourself needs ~80 GB (sydora/docs/ENGINE.md); the prebuilt pinned engine does not"

# shellcheck source=/dev/null
source "$ROOT/sydora/engine.lock"
if [[ -f "$ROOT/Vendor/engine/.tag" ]] && read -r tag sha < "$ROOT/Vendor/engine/.tag" && [[ "$tag" == "$ENGINE_TAG" && "$sha" == "$ENGINE_SHA256" ]]; then
  ok "engine $ENGINE_TAG present and pinned"
else warn "engine $ENGINE_TAG not fetched yet: App/build.sh fetches it (or sydora/scripts/fetch-engine.sh)"; fi

# shellcheck source=../identity.env
source "$ROOT/sydora/identity.env"
if [[ -f "$ROOT/sydora/identity.local.env" ]]; then ok "identity: $NAME ($BUNDLE_ID), from identity.local.env"
else ok "identity: $NAME ($BUNDLE_ID), public defaults"; fi
if [[ -n "$SIGN_IDENTITY" ]]; then
  grep -qF "$SIGN_IDENTITY" <<<"$(security find-identity -v -p codesigning 2>/dev/null)" && ok "signing identity found" || bad "signing identity \"$SIGN_IDENTITY\" not in the keychain"
else ok "signing: ad hoc"; fi
[[ -x "$ROOT/.git/hooks/pre-push" ]] && ok "pre-push leak check installed" || warn "no pre-push leak check: sydora/dev/install-hooks.sh"

echo
[[ $problems -eq 0 ]] && echo "Ready: sydora/dev/run.sh" || echo "$problems problem(s) to fix first."
exit "$problems"
