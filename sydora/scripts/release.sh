#!/usr/bin/env bash
# Builds a Sydora release from a clean checkout of a tag and publishes it
# to $REPOSITORY's GitHub releases (sydora/identity.env):
#   <NAME>-<version>.zip, manifest.json, manifest.json.sig
# manifest.json carries version, build, commit, upstream commit, engine tag
# and the zip's SHA-256; manifest.json.sig is an SSH (Ed25519) signature by
# the release key ($RELEASE_KEY, never committed).
# sydora/scripts/update.sh accepts only releases signed by that key.
#
#   sydora/scripts/release.sh            # version from sydora/VERSION
#   sydora/scripts/release.sh --dry-run  # build + sign, don't publish
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=../identity.env
source "$ROOT/sydora/identity.env"
# shellcheck source=lib/distribution.sh
source "$ROOT/sydora/scripts/lib/distribution.sh"
KEY="$RELEASE_KEY"
DRY=0; [[ "${1:-}" == "--dry-run" ]] && DRY=1
VERSION="$(cat "$ROOT/sydora/VERSION")"
TAG="sydora-v$VERSION"   # prefixed: upstream OpenArch tags (v0.1.0 …) live in this repo too
REPO="$REPOSITORY"
[[ -f "$KEY" ]] || { echo "No release key at $KEY" >&2; exit 1; }
[[ -z "$(git -C "$ROOT" status --porcelain)" ]] || { echo "Working tree not clean" >&2; exit 1; }
# Before any tag, build or upload: may this checkout publish to $REPO at all?
# (personal builds never reach a public repo; the target must be origin.)
if [[ $DRY == 0 ]]; then sydora_publish_guard "$ROOT" "$REPO" || exit 1; fi

# Build number: strictly increasing, from the commit count (reproducible
# from the tag alone).
BUILD="$(git -C "$ROOT" rev-list --count HEAD)"
COMMIT="$(git -C "$ROOT" rev-parse --short HEAD)"
if git -C "$ROOT" rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
  echo "Tag $TAG exists already: bump sydora/VERSION" >&2; exit 1
fi
git -C "$ROOT" tag -a "$TAG" -m "$NAME $VERSION (build $BUILD)" >/dev/null

# Clean checkout of the tag: what is released is exactly what is tagged.
WORK="$(mktemp -d)"
# The tag stays only once it is pushed; a dry run or a failure removes it.
cleanup() { git -C "$ROOT" worktree remove --force "$WORK/src" 2>/dev/null; rm -rf "$WORK"
  [[ ${KEEP_TAG:-0} == 1 ]] || git -C "$ROOT" tag -d "$TAG" >/dev/null 2>&1 || true; }
trap cleanup EXIT
git -C "$ROOT" worktree add -q --detach "$WORK/src" "$TAG"
git -C "$WORK/src" branch -f upstream-main "$(git -C "$ROOT" rev-parse upstream-main)" 2>/dev/null || true
cp -cR "$ROOT/Vendor" "$WORK/src/" 2>/dev/null || true   # APFS clone; re-verified by fetch-engine.sh
(cd "$WORK/src" && CONFIG=release OPENARCH_BUILD="$BUILD" OPENARCH_CHANNEL=stable OPENARCH_COMMIT="$COMMIT" App/build.sh)
APP="$WORK/src/App/build/$NAME.app"
codesign --verify --deep --strict "$APP"
if [[ -n "$TEAM_ID" ]]; then
  grep -q "^TeamIdentifier=$TEAM_ID$" <<<"$(codesign -dv "$APP" 2>&1)" || { echo "Not signed by team $TEAM_ID" >&2; exit 1; }
fi

# Self-test of the import path before anything is published.
"$APP/Contents/MacOS/$NAME" --selftest --import-test 2>&1 | tee "$WORK/selftest.log" | grep -E "^\[selftest\] (FAIL|DONE)" || true
grep -q "DONE failures=0" "$WORK/selftest.log" || { echo "Import self-test failed; not releasing" >&2; exit 1; }

OUT="$ROOT/App/build/release-$VERSION"; rm -rf "$OUT"; mkdir -p "$OUT"
ZIP="$NAME-$VERSION.zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT/$ZIP"
SHA="$(shasum -a 256 "$OUT/$ZIP" | awk '{print $1}')"
source "$ROOT/sydora/engine.lock"
ISSUED="$(date -u +%s)"   # freshness: update.sh refuses expired or >90-day-old manifests
cat > "$OUT/manifest.json" <<JSON
{
  "product": "$NAME",
  "channel": "$SYDORA_RELEASE_CHANNEL",
  "issuedAt": $ISSUED,
  "expiresAt": $((ISSUED + SYDORA_MANIFEST_MAX_AGE_DAYS * 86400)),
  "distribution": "${DISTRIBUTION:-community}",
  "repository": "$REPO",
  "bundleID": "$BUNDLE_ID",
  "teamID": "$TEAM_ID",
  "version": "$VERSION",
  "build": $BUILD,
  "commit": "$COMMIT",
  "upstreamCommit": "$(git -C "$ROOT" rev-parse --short upstream-main)",
  "engineTag": "$ENGINE_TAG",
  "engineSHA256": "$ENGINE_SHA256",
  "archive": "$ZIP",
  "sha256": "$SHA",
  "size": $(stat -f %z "$OUT/$ZIP")
}
JSON
ssh-keygen -q -Y sign -f "$KEY" -n sydora-release "$OUT/manifest.json"   # -> manifest.json.sig
ssh-keygen -q -Y verify -f "$ALLOWED_SIGNERS" -I "$RELEASE_PRINCIPAL" -n sydora-release \
  -s "$OUT/manifest.json.sig" < "$OUT/manifest.json"
echo "Release $TAG built and signed in $OUT"
if [[ $DRY == 1 ]]; then echo "(dry run: not published, tag removed)"; exit 0; fi
KEEP_TAG=1
sydora_publish_guard "$ROOT" "$REPO" || exit 1   # again: nothing changed during the build
git -C "$ROOT" push origin "$TAG"
gh release create "$TAG" --repo "$REPO" --title "$NAME $VERSION" \
  --notes "Build $BUILD, commit $COMMIT, upstream $(git -C "$ROOT" rev-parse --short upstream-main), engine $ENGINE_TAG." \
  "$OUT/$ZIP" "$OUT/manifest.json" "$OUT/manifest.json.sig"
