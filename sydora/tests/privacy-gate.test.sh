#!/usr/bin/env bash
# Tests of the Privacy Regression Gate's deterministic parts
# (sydora/docs/PRIVACY-CONSTITUTION.md, PRIV-GATE-1): the egress registry,
# the net log analyzer with clean and leaking logs, and the static privacy
# check of the source tree with its mutation self-test. Runs on Linux and
# macOS; needs only python3. The runtime gate (sydora/dev/privacy-gate.sh)
# needs a built app and runs in the macOS build job.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0 fail=0
check() {  # check <name> <expected exit> <command…>
  local name="$1" expected="$2"; shift 2
  "$@" >"$WORK/out" 2>&1; local got=$?
  if [[ "$got" == "$expected" ]]; then pass=$((pass + 1)); echo "ok   $name"
  else fail=$((fail + 1)); echo "FAIL $name (exit $got, expected $expected)"; sed 's/^/     /' "$WORK/out"; fi
}
registry="$ROOT/sydora/security/egress.json"
netlog=(python3 -I "$ROOT/sydora/tools/privacy_netlog.py")
static=(python3 -I "$ROOT/sydora/tools/privacy_check.py")
sentinel="sydora-sentinel-q7f3a"

mutate() {  # mutate <name> <python statement on m>
  python3 -I -c "import json,sys; m=json.load(open(sys.argv[1])); $2; json.dump(m, open(sys.argv[2],'w'))" "$registry" "$WORK/$1.json"
}
log() {  # log <name> <url>… : a minimal Chromium net log naming these URLs
  local name="$1"; shift
  python3 -I -c '
import json, sys
events = [{"type": 2, "source": {"id": i, "type": 1}, "phase": 1, "params": {"url": u}}
          for i, u in enumerate(sys.argv[2:])]
json.dump({"constants": {}, "events": events}, open(sys.argv[1], "w"))' "$WORK/$name.json" "$@"
}

# Registry
check "the repository's egress registry is valid" 0 "${netlog[@]}" --registry "$registry" --validate
mutate bad-class 'm["rules"][0]["class"]="whatever"'
check "a rule with an unknown class fails" 1 "${netlog[@]}" --registry "$WORK/bad-class.json" --validate
mutate no-reason 'm["rules"][0].pop("reason", None); m["rules"][0].pop("purpose", None)'
check "a rule without a purpose fails" 1 "${netlog[@]}" --registry "$WORK/no-reason.json" --validate

# Net log analyzer
check "the analyzer's own self-test" 0 "${netlog[@]}" --self-test
log clean "http://127.0.0.1:8123/page/a" "https://update.googleapis.com/service/update2/json"
check "local and security-class traffic passes" 0 "${netlog[@]}" --netlog "$WORK/clean.json" --registry "$registry" --sentinel "$sentinel"
log accounts "https://accounts.google.com/ListAccounts?gpsia=1"
check "an automatic account lookup fails" 1 "${netlog[@]}" --netlog "$WORK/accounts.json" --registry "$registry" --sentinel "$sentinel"
log suggest "https://suggestqueries.google.com/complete/search?q=$sentinel"
check "typed text sent for suggestions fails" 1 "${netlog[@]}" --netlog "$WORK/suggest.json" --registry "$registry" --sentinel "$sentinel"
log leak "https://duckduckgo.com/ac/?q=$sentinel"
check "the sentinel fails even on an opt-in host" 1 "${netlog[@]}" --netlog "$WORK/leak.json" --registry "$registry" --sentinel "$sentinel"
log unknown "https://tracker.example.net/collect"
check "an unregistered host fails" 1 "${netlog[@]}" --netlog "$WORK/unknown.json" --registry "$registry" --sentinel "$sentinel"
log optin "https://duckduckgo.com/ac/?q=weather"
check "an opt-in host fails when the run did not opt in" 1 "${netlog[@]}" --netlog "$WORK/optin.json" --registry "$registry" --sentinel "$sentinel"
check "an opt-in host passes when the run opted in" 0 "${netlog[@]}" --netlog "$WORK/optin.json" --registry "$registry" --sentinel "$sentinel" --consented search-suggestions-opt-in
check "report-only never fails" 0 "${netlog[@]}" --netlog "$WORK/unknown.json" --registry "$registry" --report-only

# Static check of the source tree
check "the source tree passes the static privacy check" 0 "${static[@]}"
check "the static check catches every mutation" 0 "${static[@]}" --self-test

echo "privacy gate tests: $pass passed, $fail failed"
[[ "$fail" == 0 ]]
