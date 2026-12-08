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
#              id (two distributions would share one data folder).
#   manifest - a release is installed only if its signed manifest names
#              this distribution, bundle id and repository.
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
