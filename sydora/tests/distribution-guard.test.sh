#!/usr/bin/env bash
# Tests for sydora/scripts/lib/distribution.sh. No network, no real
# GitHub: `gh` is a stub that answers visibility from FAKE_VISIBILITY
# (or fails when it is "error"). Runs on macOS's bash 3.2 and in CI.
#
#   sydora/tests/distribution-guard.test.sh
# shellcheck disable=SC2034  # variables set here are read by the sourced guards
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../scripts/lib/distribution.sh
source "$HERE/../scripts/lib/distribution.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0

mkdir -p "$T/bin"
cat > "$T/bin/gh" <<'GH'
#!/usr/bin/env bash
[[ "${FAKE_VISIBILITY:-}" == error ]] && { echo "network down" >&2; exit 1; }
echo "${FAKE_VISIBILITY:-public}"
GH
printf '#!/usr/bin/env bash\necho "check-public: clean"\n' > "$T/clean.sh"
printf '#!/usr/bin/env bash\necho "leak file: x"; exit 1\n' > "$T/leaky.sh"
chmod +x "$T/bin/gh" "$T/clean.sh" "$T/leaky.sh"
PATH="$T/bin:$PATH"; export PATH

repo() {  # <dir> <origin url> [private layer: yes]
  git init -q "$1"; git -C "$1" remote add origin "$2"
  if [[ "${3:-}" == yes ]]; then mkdir -p "$1/sydora"; echo 'NAME=x' > "$1/sydora/identity.local.env"; git -C "$1" add -f sydora/identity.local.env; fi
}
expect() {  # <ok|refused> <name> <command...>
  local want="$1" name="$2"; shift 2
  local out rc; out="$("$@" 2>&1)"; rc=$?
  if { [[ $want == ok && $rc == 0 ]]; } || { [[ $want == refused && $rc != 0 && "$out" == *REFUSED* ]]; }; then
    pass=$((pass + 1)); printf 'ok    %s\n' "$name"
  else
    fail=$((fail + 1)); printf 'FAIL  %s (rc=%s)\n%s\n' "$name" "$rc" "$out"
  fi
}
publish() {  # <dist> <visibility> <check> <root> <target>
  ( DISTRIBUTION="$1" FAKE_VISIBILITY="$2" SYDORA_CHECK_PUBLIC="$3"; export FAKE_VISIBILITY
    sydora_publish_guard "$4" "$5" )
}

repo "$T/pub" git@github.com:acme/browser.git
repo "$T/priv" git@github.com:acme/my-browser.git yes
repo "$T/https" https://github.com/acme/browser.git

echo "== publish"
expect ok      "community -> its own public origin, clean"      publish community public  "$T/clean.sh" "$T/pub" acme/browser
expect ok      "https origin URL is understood"                  publish community public  "$T/clean.sh" "$T/https" acme/browser
expect ok      "personal -> its own private origin"              publish personal  private "$T/leaky.sh" "$T/priv" acme/my-browser
expect refused "personal -> a public repo"                       publish personal  public  "$T/clean.sh" "$T/priv" acme/my-browser
expect refused "target is not the checkout's origin"             publish personal  private "$T/clean.sh" "$T/priv" acme/browser
expect refused "private layer tracked but DISTRIBUTION=community" publish community private "$T/clean.sh" "$T/priv" acme/my-browser
expect refused "visibility unknown (GitHub unreachable)"         publish community error   "$T/clean.sh" "$T/pub" acme/browser
expect refused "public target with a leak"                       publish community public  "$T/leaky.sh" "$T/pub" acme/browser
expect refused "public target without a leak check"              publish community public  "$T/none.sh"  "$T/pub" acme/browser
expect refused "unknown DISTRIBUTION"                            publish custom    private "$T/clean.sh" "$T/pub" acme/browser
expect refused "malformed target"                                publish community public  "$T/clean.sh" "$T/pub" 'acme/browser;rm'
repo "$T/noorigin" ""; git -C "$T/noorigin" remote remove origin
expect refused "no origin remote"                                publish community public  "$T/clean.sh" "$T/noorigin" acme/browser

echo "== install"
app() { mkdir -p "$1/Contents"; /usr/libexec/PlistBuddy -c "Add CFBundleIdentifier string $2" "$1/Contents/Info.plist" >/dev/null 2>&1 \
  || printf '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>%s</string></dict></plist>' "$2" > "$1/Contents/Info.plist"; }
if [[ -x /usr/libexec/PlistBuddy ]]; then
  app "$T/a.app" dev.sydora.browser; app "$T/b.app" com.example.sydora; app "$T/c.app" dev.sydora.browser
  expect ok      "nothing installed yet"                         sydora_install_guard "$T/a.app" "$T/missing.app"
  expect ok      "same bundle id replaces"                       sydora_install_guard "$T/a.app" "$T/c.app"
  expect refused "other bundle id would take over its data"      sydora_install_guard "$T/a.app" "$T/b.app"
  expect ok      "explicit SYDORA_REPLACE_DISTRIBUTION=1"         env SYDORA_REPLACE_DISTRIBUTION=1 bash -c "source '$HERE/../scripts/lib/distribution.sh'; sydora_install_guard '$T/a.app' '$T/b.app'"
  expect refused "unreadable new app"                            sydora_install_guard "$T/nothing.app" "$T/b.app"
else
  echo "skip  install guard tests (no PlistBuddy: not macOS)"
fi

echo "== manifest"
printf '{"distribution":"community","bundleID":"dev.sydora.browser","repository":"acme/browser"}' > "$T/m.json"
mguard() { ( DISTRIBUTION="$1" BUNDLE_ID="$2"; sydora_manifest_guard "$T/m.json" "$3" ); }
expect ok      "manifest matches"                               mguard community dev.sydora.browser acme/browser
expect refused "manifest of another distribution"               mguard personal  dev.sydora.browser acme/browser
expect refused "manifest of another bundle id"                  mguard community com.example.sydora acme/browser
expect refused "manifest from another repository"               mguard community dev.sydora.browser acme/my-browser
printf '{"bundleID":"dev.sydora.browser"}' > "$T/m.json"
expect refused "manifest without distribution (old release)"   mguard community dev.sydora.browser acme/browser

echo "== update trust (signature, fields, freshness, downgrade, artifact, channel)"
# A throwaway release key, made here; never a real one.
ssh-keygen -q -t ed25519 -N '' -C test-release -f "$T/rel" && ssh-keygen -q -t ed25519 -N '' -C test-other -f "$T/oth"
echo "sydora-release $(cat "$T/rel.pub")" > "$T/signers"
NOW="$(date -u +%s)"
printf 'not really a zip\n' > "$T/Sydora-1.2.3.zip"
ZSHA="$(_sydora_sha256 "$T/Sydora-1.2.3.zip")"; ZSIZE="$(wc -c < "$T/Sydora-1.2.3.zip" | tr -d ' ')"
mkman() {  # <file> [key=json-value ...]: a valid release manifest with overrides ("key=" deletes)
  local f="$1"; shift
  python3 -I - "$f" "$NOW" "$ZSHA" "$ZSIZE" "$@" <<'MK'
import json, sys
f, now, sha, size = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
m = {"product": "Sydora", "distribution": "community", "repository": "acme/browser",
     "bundleID": "dev.sydora.browser", "version": "1.2.3", "build": 120, "channel": "stable",
     "issuedAt": now - 3600, "expiresAt": now + 89 * 86400, "archive": "Sydora-1.2.3.zip",
     "sha256": sha, "size": size}
for kv in sys.argv[5:]:
    k, v = kv.split("=", 1)
    if v == "": m.pop(k, None)
    else: m[k] = json.loads(v)
json.dump(m, open(f, "w"))
MK
}
sign() { rm -f "$1.sig"; ssh-keygen -q -Y sign -f "${2:-$T/rel}" -n "${3:-sydora-release}" "$1"; }
trusted() {  # <manifest> [tag]
  ( DISTRIBUTION=community BUNDLE_ID=dev.sydora.browser ALLOWED_SIGNERS="$T/signers" RELEASE_PRINCIPAL=sydora-release
    SYDORA_REVOKED_KEYS="${KRL:-}"; sydora_trusted_manifest "$1" "$1.sig" acme/browser "${2:-}" )
}
mkman "$T/ok.json"; sign "$T/ok.json"
expect ok      "signed, fresh, stable manifest"                 trusted "$T/ok.json"
expect ok      "tag matches the signed version"                 trusted "$T/ok.json" sydora-v1.2.3
expect refused "tag of another version (mix and match)"         trusted "$T/ok.json" sydora-v9.9.9
cp "$T/ok.json" "$T/tampered.json"; cp "$T/ok.json.sig" "$T/tampered.json.sig"
python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); m["build"]=999; json.dump(m, open(sys.argv[1],"w"))' "$T/tampered.json"
expect refused "field changed after signing"                    trusted "$T/tampered.json"
mkman "$T/other.json"; sign "$T/other.json" "$T/oth"
expect refused "signed by a key not in allowed_signers"         trusted "$T/other.json"
mkman "$T/ns.json"; sign "$T/ns.json" "$T/rel" other-namespace
expect refused "signature for another namespace"                trusted "$T/ns.json"
rm -f "$T/nosig.json.sig"; mkman "$T/nosig.json"
expect refused "no signature file"                              trusted "$T/nosig.json"
ssh-keygen -q -k -f "$T/revoked.krl" "$T/rel.pub"
KRL="$T/revoked.krl" expect refused "release key revoked (KRL)"   trusted "$T/ok.json"
ssh-keygen -q -k -f "$T/other.krl" "$T/oth.pub"
KRL="$T/other.krl" expect ok "another key revoked, release key still valid" trusted "$T/ok.json"
KRL="$T/missing.krl" expect ok "no revocation list: nothing revoked" trusted "$T/ok.json"
echo "sydora-release $(cat "$T/oth.pub")" >> "$T/signers"
expect ok      "rotation: old and next key both listed (old signs)" trusted "$T/ok.json"
expect ok      "rotation: old and next key both listed (next signs)" trusted "$T/other.json"
echo "sydora-release valid-before=\"20200101\" $(cat "$T/rel.pub")" > "$T/signers"
expect refused "release key past its valid-before"              trusted "$T/ok.json"
echo "sydora-release $(cat "$T/rel.pub")" > "$T/signers"
# Every field guard, each with a validly signed manifest (the signature holds).
bad() {  # <name> <override...>
  local n="$1"; shift; mkman "$T/bad.json" "$@"; sign "$T/bad.json"
  expect refused "$n" trusted "$T/bad.json"
}
bad "expired (freeze)"                       "expiresAt=$((NOW - 60))"
bad "older than 90 days (stale/replayed)"    "issuedAt=$((NOW - 91 * 86400))" "expiresAt=$((NOW + 86400))"
bad "issued in the future"                   "issuedAt=$((NOW + 3 * 86400))"
bad "no issuedAt/expiresAt (old release)"    "issuedAt=" "expiresAt="
bad "freshness fields not numbers"           'issuedAt="soon"'
bad "development channel (nightly)"          'channel="nightly"'
bad "no channel"                             "channel="
bad "build 0 (development build number)"     "build=0"
bad "build not a number"                     'build="1;touch x"'
bad "archive with a path"                    'archive="../../Sydora.zip"'
bad "archive not a zip"                      'archive="Sydora.dmg"'
bad "archive with a slash"                   'archive="x/Sydora.zip"'
mkman "$T/space.json" 'archive="Sydora Dev-1.2.3.zip"'; sign "$T/space.json"
expect ok      "archive name with a space (NAME may hold one)" trusted "$T/space.json"
bad "sha256 not a SHA-256"                   'sha256="abc"'
bad "size not a number"                      'size="12kb"'
bad "version not X.Y.Z"                      'version="1.2"'
bad "another distribution (signed)"          'distribution="personal"'
expect ok      "freshness at 89 days"           sydora_manifest_freshness_guard "$T/ok.json" "$((NOW + 88 * 86400))"
expect refused "freshness at 91 days"           sydora_manifest_freshness_guard "$T/ok.json" "$((NOW + 91 * 86400))"
mkman "$T/long.json" "expiresAt=$((NOW + 400 * 86400))"
expect refused "a signer's long expiry is capped at 90 days"   sydora_manifest_freshness_guard "$T/long.json" "$((NOW + 91 * 86400))"
expect ok      "newer build"                     sydora_downgrade_guard 121 120
expect refused "same build"                      sydora_downgrade_guard 120 120
expect refused "older build (rollback attack)"   sydora_downgrade_guard 119 120
expect refused "build with leading digits only"  sydora_downgrade_guard '121a' 120
expect refused "arithmetic injection in build"   sydora_downgrade_guard 'a[$(touch '"$T"'/pwned)]' 120
[[ ! -e "$T/pwned" ]] || { fail=$((fail + 1)); echo "FAIL  downgrade guard evaluated a command"; }
expect ok      "artifact matches the signed sha256 and size"   sydora_artifact_guard "$T/ok.json" "$T/Sydora-1.2.3.zip"
cp "$T/Sydora-1.2.3.zip" "$T/swapped.zip"; printf 'x' >> "$T/swapped.zip"
expect refused "artifact swapped"                              sydora_artifact_guard "$T/ok.json" "$T/swapped.zip"
expect refused "artifact missing"                              sydora_artifact_guard "$T/ok.json" "$T/none.zip"
mkman "$T/size.json" "size=1"
expect refused "artifact size differs"                         sydora_artifact_guard "$T/size.json" "$T/Sydora-1.2.3.zip"
chapp() {  # <dir> <bundle id> [channel]
  mkdir -p "$1/Contents"
  python3 -I -c 'import plistlib,sys
d = {"CFBundleIdentifier": sys.argv[2]}
if len(sys.argv) > 3: d["OpenArchChannel"] = sys.argv[3]
plistlib.dump(d, open(sys.argv[1] + "/Contents/Info.plist", "wb"))' "$@"
}
chapp "$T/stable.app" dev.sydora.browser stable; chapp "$T/stable2.app" dev.sydora.browser stable
chapp "$T/nightly.app" dev.sydora.browser nightly
expect ok      "release zip holds a stable build"              sydora_release_channel_guard "$T/ok.json" "$T/stable.app"
expect refused "release zip holds a development build"         sydora_release_channel_guard "$T/ok.json" "$T/nightly.app"
expect ok      "stable replaces stable"                        sydora_channel_guard "$T/stable.app" "$T/stable2.app"
expect ok      "nothing installed: any channel"                sydora_channel_guard "$T/nightly.app" "$T/none.app"
expect refused "development build over a release install"     sydora_channel_guard "$T/nightly.app" "$T/stable.app"
expect refused "release over a development install"           sydora_channel_guard "$T/stable.app" "$T/nightly.app"
expect ok      "explicit SYDORA_REPLACE_CHANNEL=1"              env SYDORA_REPLACE_CHANNEL=1 bash -c "source '$HERE/../scripts/lib/distribution.sh'; sydora_channel_guard '$T/nightly.app' '$T/stable.app'"
if [[ -x /usr/libexec/PlistBuddy ]]; then
  expect refused "install guard also checks the channel"       sydora_install_guard "$T/nightly.app" "$T/stable.app"
fi

echo
echo "distribution-guard: $pass passed, $fail failed"
[[ $fail == 0 ]]
