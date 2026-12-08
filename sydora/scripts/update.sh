#!/usr/bin/env bash
# Sydora's updater. Nothing installs by itself: you run it.
#
#   update.sh check                 newest signed release vs. installed build
#   update.sh install [sydora-vX.Y.Z]      download, verify, install, health-check
#   update.sh install-local <app>   install a local build (same checks, no signature)
#   update.sh rollback [--with-data] put the previous version back
#   update.sh status
#   update.sh verify <dir>          check a release folder (manifest.json, .sig, zip) without installing
#
# A release is installed only if all of these hold:
#   1. manifest.json is signed by the release key in ~/.config/sydora/allowed_signers
#      (a local copy: the repo or the network cannot swap the key);
#   2. the zip's SHA-256 and size match the signed manifest;
#   3. the app is validly signed (codesign --strict), by TEAM_ID when one is
#      set, with BUNDLE_ID (sydora/identity.env), and its build number is the
#      manifest's;
#   4. its build is newer than the installed one (unless --allow-downgrade);
#   5. the manifest names this distribution, bundle id and repository, and
#      the app it replaces has the same bundle id (lib/distribution.sh).
# Before replacing anything the current app and an APFS clone of the data
# folder are kept in "~/Library/Application Support/Sydora Rollback/<build>".
# After installing, Sydora is started; if it does not stay up, the previous
# version is put back automatically.
set -euo pipefail
# shellcheck source=../identity.env
source "$(cd "$(dirname "$0")/.." && pwd)/identity.env"
# shellcheck source=lib/distribution.sh
source "$(cd "$(dirname "$0")" && pwd)/lib/distribution.sh"
REPO="${SYDORA_REPO:-$REPOSITORY}"
APP="${SYDORA_APP:-/Applications/$NAME.app}"
DATA="$HOME/Library/Application Support/$NAME"
ROLLBACK="$HOME/Library/Application Support/$NAME Rollback"
SIGNERS="$ALLOWED_SIGNERS"
TEAM="$TEAM_ID"; KEEP=3

say() { printf '%s\n' "$*" >&2; }
die() { say "update: $*"; exit 1; }
plist() { /usr/libexec/PlistBuddy -c "Print $2" "$1/Contents/Info.plist" 2>/dev/null; }
installed_build() { [[ -d "$APP" ]] && plist "$APP" CFBundleVersion || echo 0; }
json() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1" "$2"; }
running() { pgrep -f "^$APP/Contents/MacOS/$NAME" >/dev/null; }

verify_app() {  # <app> [expected build]
  local app="$1"
  codesign --verify --deep --strict "$app" || die "invalid code signature: $app"
  local info; info="$(codesign -dv "$app" 2>&1)"
  if [[ -n "$TEAM" ]]; then grep -q "^TeamIdentifier=$TEAM$" <<<"$info" || die "not signed by team $TEAM"; fi
  grep -q "^Identifier=$BUNDLE_ID$" <<<"$info" || die "bundle id is not $BUNDLE_ID"
  [[ -z "${2:-}" || "$(plist "$app" CFBundleVersion)" == "$2" ]] || die "build number differs from the manifest"
}

fetch_manifest() {  # <dir> [tag] -> verified manifest in <dir>
  local dir="$1" tag="${2:-}"
  [[ -f "$SIGNERS" ]] || die "no allowed_signers at $SIGNERS"
  if [[ -z "$tag" ]]; then
    tag="$(gh release list --repo "$REPO" --exclude-drafts --exclude-pre-releases --limit 30 \
           --json tagName --jq '[.[] | select(.tagName | startswith("sydora-v"))][0].tagName')"
    [[ -n "$tag" && "$tag" != null ]] || die "no release in $REPO"
  fi
  gh release download "$tag" --repo "$REPO" --pattern manifest.json --pattern manifest.json.sig --dir "$dir" --clobber
  ssh-keygen -q -Y verify -f "$SIGNERS" -I "$RELEASE_PRINCIPAL" -n sydora-release \
    -s "$dir/manifest.json.sig" < "$dir/manifest.json" >/dev/null || die "manifest signature INVALID for $tag"
  sydora_manifest_guard "$dir/manifest.json" "$REPOSITORY" >&2 || die "release $tag is not for this distribution"
  echo "$tag"
}

snapshot() {  # keep current app + data for rollback
  [[ -d "$APP" || -d "$DATA" ]] || { echo "(nothing installed before)"; return; }
  local build; build="$(installed_build)"
  local dest; dest="$ROLLBACK/$build-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$dest"; chmod 700 "$ROLLBACK"
  [[ -d "$APP" ]] && ditto "$APP" "$dest/$NAME.app"
  [[ -d "$DATA" ]] && cp -cR "$DATA" "$dest/Data"   # APFS clone: instant, no extra space until changed
  echo "$dest"
  ls -1d "$ROLLBACK"/*/ 2>/dev/null | sort -r | tail -n +"$((KEEP + 1))" | while read -r old; do rm -rf "$old"; done || true
}

place() {  # <new app> : atomic-ish replace of $APP
  ditto "$1" "$APP.new"
  rm -rf "$APP.old"; [[ -d "$APP" ]] && mv "$APP" "$APP.old"
  mv "$APP.new" "$APP" && rm -rf "$APP.old"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP" || true
}

health_check() {
  open -g -a "$APP"
  for _ in $(seq 1 25); do sleep 1; running || return 1; done
  return 0
}

install_app() {  # <verified app> <snapshot dir>
  running && die "$NAME is running: quit it (⌘Q) first, then run this again"
  sydora_install_guard "$1" "$APP" || die "not replacing $APP"
  local snap="$2"
  place "$1"
  say "Installed build $(installed_build). Starting it for a health check…"
  if health_check; then say "OK: $NAME is up. Previous version kept in $snap"
  else
    say "$NAME did not stay up: rolling back to $snap"
    pkill -f "^$APP/Contents/MacOS/$NAME" 2>/dev/null || true
    place "$snap/$NAME.app"; die "update rolled back"
  fi
}

cmd="${1:-status}"; shift || true
case "$cmd" in
  status)
    echo "installed: $(plist "$APP" CFBundleShortVersionString 2>/dev/null || echo none) (build $(installed_build))"
    ls -1 "$ROLLBACK" 2>/dev/null | sed 's/^/rollback: /' || true ;;
  check)
    T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
    tag="$(fetch_manifest "$T")"
    echo "newest: $tag (build $(json "$T/manifest.json" build)), installed build $(installed_build), signature OK" ;;
  verify)
    d="${1:?usage: verify <dir with manifest.json, manifest.json.sig and the zip>}"
    ssh-keygen -q -Y verify -f "$SIGNERS" -I "$RELEASE_PRINCIPAL" -n sydora-release \
      -s "$d/manifest.json.sig" < "$d/manifest.json" >/dev/null || die "manifest signature INVALID"
    sydora_manifest_guard "$d/manifest.json" "$REPOSITORY" || die "release is not for this distribution"
    zip="$(json "$d/manifest.json" archive)"; build="$(json "$d/manifest.json" build)"
    echo "$(json "$d/manifest.json" sha256)  $d/$zip" | shasum -a 256 -c - >/dev/null || die "SHA-256 mismatch"
    [[ "$(stat -f %z "$d/$zip")" == "$(json "$d/manifest.json" size)" ]] || die "size mismatch"
    T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
    ditto -x -k "$d/$zip" "$T"; verify_app "$T/$NAME.app" "$build"
    echo "OK: signature, SHA-256, size, code signature (team ${TEAM:-unchecked}, $BUNDLE_ID, build $build)" ;;
  install)
    allow_down=0; tag=""
    for a in "$@"; do [[ "$a" == --allow-downgrade ]] && allow_down=1 || tag="$a"; done
    T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
    tag="$(fetch_manifest "$T" "$tag")"
    build="$(json "$T/manifest.json" build)"; zip="$(json "$T/manifest.json" archive)"
    [[ $allow_down == 1 || "$build" -gt "$(installed_build)" ]] || die "build $build is not newer than installed $(installed_build)"
    gh release download "$tag" --repo "$REPO" --pattern "$zip" --dir "$T" --clobber
    echo "$(json "$T/manifest.json" sha256)  $T/$zip" | shasum -a 256 -c - >/dev/null || die "SHA-256 mismatch"
    [[ "$(stat -f %z "$T/$zip")" == "$(json "$T/manifest.json" size)" ]] || die "size mismatch"
    ditto -x -k "$T/$zip" "$T/x"; verify_app "$T/x/$NAME.app" "$build"
    running && die "$NAME is running: quit it (⌘Q) first, then run this again"
    sydora_install_guard "$T/x/$NAME.app" "$APP" || die "not replacing $APP"   # before taking a snapshot
    install_app "$T/x/$NAME.app" "$(snapshot)" ;;
  install-local)
    src="${1:?usage: install-local <Sydora.app>}"; verify_app "$src"
    running && die "$NAME is running: quit it (⌘Q) first, then run this again"
    sydora_install_guard "$src" "$APP" || die "not replacing $APP"   # before taking a snapshot
    install_app "$src" "$(snapshot)" ;;
  rollback)
    running && die "quit $NAME first"
    prev="$(ls -1d "$ROLLBACK"/*/ 2>/dev/null | sort | tail -1)"; [[ -n "$prev" ]] || die "nothing to roll back to"
    verify_app "$prev/$NAME.app"; place "$prev/$NAME.app"
    if [[ "${1:-}" == --with-data && -d "$prev/Data" ]]; then
      mv "$DATA" "$DATA (replaced $(date +%Y%m%d-%H%M%S))"; cp -cR "$prev/Data" "$DATA"
    fi
    say "Rolled back to build $(installed_build) from $prev" ;;
  *) die "unknown command $cmd" ;;
esac
