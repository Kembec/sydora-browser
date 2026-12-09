# Fail-closed guards that keep distributions apart (sourced, not run).
# shellcheck shell=bash
#
# A distribution is what sydora/identity.env (plus an optional
# identity.local.env) says this checkout builds:
#   DISTRIBUTION  community (default) or personal
#   REPOSITORY    GitHub repo its releases are published to and read from
#   BUNDLE_ID     the app's identity on the Mac (data, keychain, updates)
#
# Rules, each refusing when it cannot be checked:
#   publish  - the target is this checkout's own origin;
#            - a personal distribution publishes only to a PRIVATE repo;
#            - a checkout that tracks a private layer (identity.local.env or
#              private/) is a personal distribution;
#            - anything published to a PUBLIC repo passes check-public.sh.
#   install  - a build never replaces an installed app with another bundle
#              id (two distributions would share one data folder), nor a
#              build of another channel (development vs release).
#   manifest - a release is installed only if its signed manifest names
#              this distribution, bundle id and repository, is fresh, is a
#              newer stable build and its zip matches (update trust, below).
# Every refusal prints "REFUSED:" and returns 1. Tests:
# sydora/tests/distribution-guard.test.sh.

sydora_refuse() { printf 'REFUSED: %s\n' "$*" >&2; return 1; }

# owner/name from a GitHub remote URL (ssh or https), else empty.
sydora_slug_of_url() {
  sed -E -n 's#^(git@github\.com:|ssh://git@github\.com/|https://github\.com/)([^/]+/[^/]+)$#\2#p' <<<"$1" | sed -E 's#\.git$##'
}

sydora_valid_slug() { [[ "$1" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; }

# public | private, or nothing when GitHub cannot say.
sydora_repo_visibility() {
  local v; v="$(gh api "repos/$1" --jq .visibility 2>/dev/null)" || return 1
  case "$v" in public|private|internal) echo "$v";; *) return 1;; esac
}

sydora_tracks_private_layer() {  # <root>
  [[ -n "$(git -C "$1" ls-files -- sydora/identity.local.env private 2>/dev/null)" ]]
}

# sydora_publish_guard <root> <target owner/name>
sydora_publish_guard() {
  local root="$1" target="$2" dist="${DISTRIBUTION:-community}" origin vis
  sydora_valid_slug "$target" || { sydora_refuse "release target '$target' is not owner/name"; return 1; }
  case "$dist" in community|personal) ;; *) sydora_refuse "DISTRIBUTION is '$dist' (community or personal)"; return 1;; esac
  if sydora_tracks_private_layer "$root" && [[ "$dist" != personal ]]; then
    sydora_refuse "this checkout tracks a private layer (identity.local.env or private/) but DISTRIBUTION is '$dist': set DISTRIBUTION=\"personal\" in sydora/identity.local.env"; return 1
  fi
  origin="$(sydora_slug_of_url "$(git -C "$root" remote get-url --push origin 2>/dev/null)")"
  [[ -n "$origin" ]] || { sydora_refuse "cannot read this checkout's origin push URL"; return 1; }
  [[ "$(tr "[:upper:]" "[:lower:]" <<<"$origin")" == "$(tr "[:upper:]" "[:lower:]" <<<"$target")" ]] || { sydora_refuse "release target $target is not this checkout's origin ($origin)"; return 1; }
  vis="$(sydora_repo_visibility "$target")" || { sydora_refuse "cannot read the visibility of $target from GitHub; not publishing blind"; return 1; }
  if [[ "$dist" == personal && "$vis" != private ]]; then
    sydora_refuse "a personal distribution publishes only to a private repository; $target is $vis"; return 1
  fi
  if [[ "$vis" == public ]]; then
    local check="${SYDORA_CHECK_PUBLIC:-$root/sydora/dev/check-public.sh}"
    [[ -x "$check" || -f "$check" ]] || { sydora_refuse "no leak check at $check"; return 1; }
    SYDORA_PRIVATE=0 bash "$check" >&2 || { sydora_refuse "check-public found personal data or secrets; not publishing to public $target"; return 1; }
  fi
  printf 'publish guard: %s distribution -> %s (%s)\n' "$dist" "$target" "$vis" >&2
}

# sydora_install_guard <new app> <installed app path>
sydora_install_guard() {
  local new installed
  new="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null)" \
    || { sydora_refuse "cannot read the bundle id of $1"; return 1; }
  [[ -d "$2" ]] || return 0
  installed="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$2/Contents/Info.plist" 2>/dev/null)" \
    || { sydora_refuse "cannot read the bundle id of the installed $2"; return 1; }
  [[ "$new" == "$installed" || "${SYDORA_REPLACE_DISTRIBUTION:-0}" == 1 ]] || {
    sydora_refuse "$2 is $installed; this build is $new. Installing it would hand that app's data folder and keychain item to another distribution. Install it under another NAME, or set SYDORA_REPLACE_DISTRIBUTION=1 if you mean it."; return 1; }
  sydora_channel_guard "$1" "$2"   # development vs release build (below)
}

# sydora_manifest_guard <manifest.json> <repository>
sydora_manifest_guard() {
  local m="$1" repo="$2" got
  for pair in "distribution=${DISTRIBUTION:-community}" "bundleID=$BUNDLE_ID" "repository=$repo"; do
    got="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], ""))' "$m" "${pair%%=*}" 2>/dev/null)" \
      || { sydora_refuse "cannot read $m"; return 1; }
    [[ "$got" == "${pair#*=}" ]] || { sydora_refuse "manifest ${pair%%=*} is '$got', expected '${pair#*=}'"; return 1; }
  done
}

# --- Update trust (RF-006). Each guard refuses when it cannot check. --------
# The order update.sh relies on: the signature first (sydora_trusted_manifest),
# no manifest field is read before it holds.
#
#   freshness - a manifest carries issuedAt/expiresAt (UTC epoch seconds,
#               written by release.sh); it is refused once expired, when
#               older than SYDORA_MANIFEST_MAX_AGE_DAYS, or issued in the
#               future (freeze / replay of an old release list).
#   downgrade - a release installs only over an older build; going back is
#               `update.sh rollback`, which never reads the network.
#   artifact  - the zip's SHA-256 and size are the signed manifest's.
#   channel   - releases are "stable" builds (release.sh); a development
#               build (App/build.sh default "nightly", build 0) is never a
#               release, and an install never swaps one channel for the
#               other without SYDORA_REPLACE_CHANNEL=1.
# 90 days: about three Chromium major versions (4-week cadence) and a dozen
# weekly security updates. A newer-looking release list older than that is
# either a frozen/replayed one or a release too stale to trust its engine;
# both are reported, never installed silently. The signer cannot extend it.
SYDORA_MANIFEST_MAX_AGE_DAYS=90
SYDORA_MANIFEST_FUTURE_SKEW=86400   # clock skew tolerated for issuedAt
SYDORA_RELEASE_CHANNEL=stable

# Value of a top-level manifest key ("" when absent); fails when unreadable.
sydora_manifest_field() {  # <manifest> <key>
  python3 -I -c 'import json,sys
d = json.load(open(sys.argv[1]))
v = d.get(sys.argv[2], "") if isinstance(d, dict) else sys.exit(1)
print("" if v is None else (str(v).lower() if isinstance(v, bool) else v))' "$1" "$2" 2>/dev/null
}

# sydora_manifest_signature_guard <manifest> <sig> <allowed_signers> <principal> [revoked KRL]
# The KRL (ssh-keygen -k) is optional: a missing file revokes nothing.
sydora_manifest_signature_guard() {
  local m="$1" sig="$2" signers="$3" principal="$4" krl="${5:-}" extra=()
  [[ -f "$signers" ]] || { sydora_refuse "no allowed_signers at $signers"; return 1; }
  [[ -f "$m" && -f "$sig" ]] || { sydora_refuse "manifest or signature missing ($m, $sig)"; return 1; }
  [[ -n "$principal" ]] || { sydora_refuse "no release principal"; return 1; }
  if [[ -n "$krl" && -f "$krl" ]]; then extra=(-r "$krl"); fi
  ssh-keygen -q -Y verify -f "$signers" -I "$principal" -n sydora-release -s "$sig" \
    ${extra[@]+"${extra[@]}"} < "$m" >/dev/null 2>&1 \
    || { sydora_refuse "manifest signature INVALID (not signed by $principal, key revoked or expired, or manifest altered)"; return 1; }
}

# sydora_manifest_fields_guard <manifest> [tag]
sydora_manifest_fields_guard() {
  local m="$1" tag="${2:-}" v
  v="$(sydora_manifest_field "$m" version)" || { sydora_refuse "cannot read $m"; return 1; }
  [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { sydora_refuse "manifest version '$v' is not X.Y.Z"; return 1; }
  if [[ -n "$tag" && "$tag" != "sydora-v$v" ]]; then sydora_refuse "release $tag carries the manifest of version $v"; return 1; fi
  v="$(sydora_manifest_field "$m" build)"
  [[ "$v" =~ ^[1-9][0-9]{0,9}$ ]] || { sydora_refuse "manifest build '$v' is not a release build number (0 is a development build)"; return 1; }
  v="$(sydora_manifest_field "$m" archive)"
  # "$NAME-$VERSION.zip": NAME may hold spaces; never a path or "..".
  [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9\ ._-]*\.zip$ && "$v" != *..* ]] || { sydora_refuse "manifest archive '$v' is not a plain .zip file name"; return 1; }
  v="$(sydora_manifest_field "$m" sha256)"
  [[ "$v" =~ ^[0-9a-f]{64}$ ]] || { sydora_refuse "manifest sha256 '$v' is not a SHA-256"; return 1; }
  v="$(sydora_manifest_field "$m" size)"
  [[ "$v" =~ ^[1-9][0-9]*$ ]] || { sydora_refuse "manifest size '$v' is not a byte count"; return 1; }
  v="$(sydora_manifest_field "$m" channel)"
  [[ "$v" == "$SYDORA_RELEASE_CHANNEL" ]] || { sydora_refuse "manifest channel is '$v', expected '$SYDORA_RELEASE_CHANNEL' (development builds are never releases)"; return 1; }
}

# sydora_manifest_freshness_guard <manifest> [now, epoch seconds]
sydora_manifest_freshness_guard() {
  local m="$1" now="${2:-$(date -u +%s)}" issued expires max
  issued="$(sydora_manifest_field "$m" issuedAt)" || { sydora_refuse "cannot read $m"; return 1; }
  expires="$(sydora_manifest_field "$m" expiresAt)"
  [[ "$issued" =~ ^[0-9]{1,12}$ && "$expires" =~ ^[0-9]{1,12}$ ]] \
    || { sydora_refuse "manifest has no issuedAt/expiresAt (released before freshness checks): ask for a re-signed manifest"; return 1; }
  max=$((SYDORA_MANIFEST_MAX_AGE_DAYS * 86400))
  (( issued <= now + SYDORA_MANIFEST_FUTURE_SKEW )) || { sydora_refuse "manifest issued in the future ($issued > $now): check the clock or the release"; return 1; }
  (( expires > now )) || { sydora_refuse "manifest expired at $expires (now $now): the release list is frozen or stale"; return 1; }
  (( now - issued <= max )) || { sydora_refuse "manifest is $(( (now - issued) / 86400 )) days old (limit $SYDORA_MANIFEST_MAX_AGE_DAYS): the release list is frozen or stale"; return 1; }
}

# sydora_trusted_manifest <manifest> <sig> <repository> [tag]
# Signature by $RELEASE_PRINCIPAL in $ALLOWED_SIGNERS (revocations in
# $SYDORA_REVOKED_KEYS) BEFORE any field is read; then every field guard.
sydora_trusted_manifest() {
  sydora_manifest_signature_guard "$1" "$2" "${ALLOWED_SIGNERS:-}" "${RELEASE_PRINCIPAL:-}" "${SYDORA_REVOKED_KEYS:-}" || return 1
  sydora_manifest_guard "$1" "$3" || return 1
  sydora_manifest_fields_guard "$1" "${4:-}" || return 1
  sydora_manifest_freshness_guard "$1" || return 1
}

# sydora_downgrade_guard <new build> <installed build>
sydora_downgrade_guard() {
  [[ "$1" =~ ^[0-9]{1,10}$ && "$2" =~ ^[0-9]{1,10}$ ]] || { sydora_refuse "build numbers '$1' / '$2' are not numbers"; return 1; }
  (( 10#$1 > 10#$2 )) || { sydora_refuse "build $1 is not newer than the installed $2 (going back: update.sh rollback)"; return 1; }
}

_sydora_sha256() { if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1"; else sha256sum "$1"; fi | awk '{print $1}'; }

# sydora_artifact_guard <manifest> <downloaded file>
sydora_artifact_guard() {
  local m="$1" f="$2" want size
  [[ -f "$f" ]] || { sydora_refuse "no artifact at $f"; return 1; }
  want="$(sydora_manifest_field "$m" sha256)" || { sydora_refuse "cannot read $m"; return 1; }
  [[ "$want" =~ ^[0-9a-f]{64}$ && "$(_sydora_sha256 "$f")" == "$want" ]] || { sydora_refuse "SHA-256 of $f is not the signed manifest's"; return 1; }
  size="$(sydora_manifest_field "$m" size)"
  [[ "$(wc -c < "$f" | tr -d ' ')" == "$size" ]] || { sydora_refuse "size of $f is not the signed manifest's"; return 1; }
}

# Channel an app was built for (Info.plist OpenArchChannel; "" when unset).
sydora_app_channel() {  # <app>
  python3 -I -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1], "rb")).get("OpenArchChannel", ""))' \
    "$1/Contents/Info.plist" 2>/dev/null
}

# sydora_release_channel_guard <manifest> <app from the release zip>
sydora_release_channel_guard() {
  local want got
  want="$(sydora_manifest_field "$1" channel)" || { sydora_refuse "cannot read $1"; return 1; }
  got="$(sydora_app_channel "$2")" || { sydora_refuse "cannot read the channel of $2"; return 1; }
  [[ "$want" == "$SYDORA_RELEASE_CHANNEL" && "$got" == "$want" ]] \
    || { sydora_refuse "the release's app is a '$got' build, its manifest says '$want': not a $SYDORA_RELEASE_CHANNEL release"; return 1; }
}

# sydora_channel_guard <new app> <installed app path>
sydora_channel_guard() {
  local new installed
  [[ -d "$2" ]] || return 0
  new="$(sydora_app_channel "$1")" || { sydora_refuse "cannot read the channel of $1"; return 1; }
  installed="$(sydora_app_channel "$2")" || { sydora_refuse "cannot read the channel of the installed $2"; return 1; }
  [[ "$new" == "$installed" || "${SYDORA_REPLACE_CHANNEL:-0}" == 1 ]] || {
    sydora_refuse "$2 is a '$installed' build; this one is '$new'. Development and release builds do not replace each other; set SYDORA_REPLACE_CHANNEL=1 if you mean it."; return 1; }
}
