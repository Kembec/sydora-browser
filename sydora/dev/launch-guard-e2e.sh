#!/usr/bin/env bash
# End-to-end check of launch hardening (SydoraSecurity.LaunchPolicy) on a
# real build: a production launch ignores command-line switches and plain
# AI-control preferences, a development launch keeps its debugging port.
#
# A production launch runs on "<NAME>"'s everyday data folder, so this only
# runs on a build with a throwaway name (sydora/identity.local.env, e.g.
# NAME="Sydora SEC") and refuses any folder it did not make itself. Never
# point it at the build you browse with.
#
#   sydora/dev/launch-guard-e2e.sh          uses App/build/<NAME>.app
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=../identity.env
source "$ROOT/sydora/identity.env"
BIN="$ROOT/App/build/$NAME.app/Contents/MacOS/$NAME"
[[ -x "$BIN" ]] || { echo "No build at $BIN (App/build.sh first)" >&2; exit 1; }
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$ROOT/App/build/$NAME.app/Contents/Info.plist")"
for app in /Applications/*.app; do
  id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Contents/Info.plist" 2>/dev/null || true)"
  [[ "$id" != "$BUNDLE_ID" ]] || { echo "refusing: $BUNDLE_ID is installed as $app; use a throwaway NAME/BUNDLE_ID" >&2; exit 1; }
done
EVERYDAY="$HOME/Library/Application Support/$NAME"
MARK="$EVERYDAY/.sydora-launch-guard-e2e"
if [[ -d "$EVERYDAY" && ! -f "$MARK" ]]; then
  echo "refusing: $EVERYDAY exists and was not made by this test" >&2; exit 1
fi
mkdir -p "$EVERYDAY" && touch "$MARK"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/sydora-e2e.XXXXXX")"
pass=0; fail=0
check() { if eval "$2"; then echo "ok   $1"; pass=$((pass + 1)); else echo "FAIL $1"; fail=$((fail + 1)); fi; }
port_open() { curl -s --max-time 2 "http://127.0.0.1:$1/json/version" >/dev/null; }
run() {  # run <log> <seconds> <env...> -- <args...>
  local log="$1" seconds="$2"; shift 2
  local envs=(); while [[ "$1" != "--" ]]; do envs+=("$1"); shift; done; shift
  env ${envs[@]+"${envs[@]}"} "$BIN" "$@" >"$log" 2>&1 &
  local pid=$!
  sleep "$seconds"
  RUN_PID=$pid
}
stop() { kill "$RUN_PID" 2>/dev/null || true; for _ in $(seq 1 20); do kill -0 "$RUN_PID" 2>/dev/null || return 0; sleep 0.5; done; kill -9 "$RUN_PID" 2>/dev/null || true; }
P1=$((40000 + RANDOM % 10000)); P2=$((P1 + 1)); P3=$((P1 + 2))

# 1. Production: switches from the caller and a forged preference.
defaults write "$BUNDLE_ID" aiControlEnabled -bool true
defaults write "$BUNDLE_ID" aiControlGrant -data 7b7d
defaults write "$BUNDLE_ID" aiControlPort -int "$P3"
run "$WORK/prod.log" 12 -- --remote-debugging-port="$P1" --remote-allow-origins='*' -aiControlEnabled YES  # security-standard: allow (the attack under test)
check "production: --remote-debugging-port from the command line opens no DevTools port" "! port_open $P1"
check "production: a forged AI-control preference opens no DevTools port" "! port_open $P3"
check "production: the launch logs the arguments it kept from Chromium" "grep -q 'command-line argument(s) not passed to Chromium' '$WORK/prod.log'"
# ps shows the main process's original arguments (the kernel's copy), so
# only Chromium's own processes (helpers), started from its command line.
check "production: no Chromium helper process got --remote-debugging-port" "! ps -axww -o command= | grep -F -- \"$NAME.app/Contents/Frameworks/Chromium Framework.framework/\" | grep -q -- '--remote-debugging-port'"
check "production: Chromium helpers run (the check above saw them)" "ps -axww -o command= | grep -F -- \"$NAME.app/Contents/Frameworks/Chromium Framework.framework/\" | grep -qv grep"
check "production: Safe Storage uses the login keychain" "grep -q 'Safe Storage: login keychain' '$WORK/prod.log'"
check "production: the plain aiControlEnabled preference is removed" "! defaults read '$BUNDLE_ID' aiControlEnabled >/dev/null 2>&1"
stop

# 2. Development: a data folder of its own keeps the debugging port.
run "$WORK/dev.log" 12 OPENARCH_DATA_DIR="$WORK/dev-data" -- --remote-debugging-port="$P2"
check "development: --remote-debugging-port works on a data folder of its own" "port_open $P2"
check "development: never the production keychain item" "! grep -q 'Safe Storage: login keychain' '$WORK/dev.log' || grep -q '$NAME Dev' '$WORK/dev.log'"
stop

defaults delete "$BUNDLE_ID" >/dev/null 2>&1 || true
# The throwaway build's own keychain item (made by run 1), never another.
security delete-generic-password -s "$NAME Safe Storage" -a "$NAME" >/dev/null 2>&1 || true
# And its data folder (made by this test, see MARK), so the next run starts
# like the first: data whose key is gone would rightly stop at a dialog.
[[ -f "$MARK" ]] && rm -rf "$EVERYDAY"
echo "launch-guard-e2e: $pass passed, $fail failed (logs: $WORK)"
[[ $fail == 0 ]]
