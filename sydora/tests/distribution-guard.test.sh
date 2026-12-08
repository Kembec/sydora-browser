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

echo
echo "distribution-guard: $pass passed, $fail failed"
[[ $fail == 0 ]]
