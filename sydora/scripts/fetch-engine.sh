#!/usr/bin/env bash
# Puts the engine pinned in sydora/engine.lock into Vendor/engine/Chromium.app,
# verified by SHA-256. Tries Sydora's own (private) release first with `gh`,
# then OpenArch's public release. Never trusts a hash fetched from the network.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=/dev/null
source "$ROOT/sydora/engine.lock"
TARGET="$ROOT/Vendor/engine"
if [[ -f "$TARGET/.tag" && -d "$TARGET/Chromium.app" ]]; then
  read -r have_tag have_sha < "$TARGET/.tag" || true
  if [[ "$have_tag" == "$ENGINE_TAG" && "$have_sha" == "$ENGINE_SHA256" ]]; then
    echo "Engine $ENGINE_TAG present (sha256 pinned)"; exit 0
  fi
fi
mkdir -p "$TARGET"; rm -f "$TARGET/$ENGINE_ARCHIVE"
fetched=""
if command -v gh >/dev/null && gh release download "$ENGINE_TAG" --repo "$MIRROR_REPO" \
     --pattern "$ENGINE_ARCHIVE" --dir "$TARGET" --clobber 2>/dev/null; then
  fetched="$MIRROR_REPO"
elif curl -fL --progress-bar -o "$TARGET/$ENGINE_ARCHIVE" \
     "https://github.com/$UPSTREAM_REPO/releases/download/$ENGINE_TAG/$ENGINE_ARCHIVE"; then
  fetched="$UPSTREAM_REPO"
else
  echo "Could not download $ENGINE_ARCHIVE from $MIRROR_REPO or $UPSTREAM_REPO" >&2; exit 1
fi
echo "$ENGINE_SHA256  $TARGET/$ENGINE_ARCHIVE" | shasum -a 256 -c - >/dev/null ||
  { echo "SHA-256 MISMATCH for $ENGINE_ARCHIVE from $fetched: refusing it" >&2; rm -f "$TARGET/$ENGINE_ARCHIVE"; exit 1; }
rm -rf "$TARGET/Chromium.app"
ditto -x -k "$TARGET/$ENGINE_ARCHIVE" "$TARGET"
rm -f "$TARGET/$ENGINE_ARCHIVE"
[[ -d "$TARGET/Chromium.app/Contents/Frameworks/Chromium Framework.framework" ]] ||
  { echo "Archive has no Chromium.app framework" >&2; exit 1; }
echo "$ENGINE_TAG $ENGINE_SHA256" > "$TARGET/.tag"
echo "Engine $ENGINE_TAG from $fetched, sha256 verified"
