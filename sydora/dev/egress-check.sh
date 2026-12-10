#!/usr/bin/env bash
# Egress and persistence check for typed prompts and per-profile history
# (sydora/docs/IDENTITY-ISOLATION.md). Runs the self-test suite
# --profile-history-test with Chromium's net log on, then searches
#   - the net log (every request Chromium made, URLs and bodies), and
#   - the self-test's whole data folder (history index, library, Chromium
#     profiles, caches)
# for the synthetic markers the suite types and records. Any hit fails.
# Synthetic data only; never the everyday data folder.
#
#   sydora/dev/egress-check.sh            # after App/build.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=../identity.env
source "$ROOT/sydora/identity.env"
BIN="$ROOT/App/build/$NAME.app/Contents/MacOS/$NAME"
[[ -x "$BIN" ]] || { echo "No build: App/build.sh first" >&2; exit 1; }
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
NETLOG="$WORK/netlog.json"
DATA="$HOME/Library/Application Support/$NAME SelfTest"
MARKERS=(sydora-synthetic-egress-91c2 sydora-synthetic-prompt-7f3a)

LOG="$WORK/selftest.log" "$ROOT/sydora/dev/selftest.sh" --profile-history-test \
  "--log-net-log=$NETLOG" --net-log-capture-mode=Everything
status=$?
grep "^\[selftest\] METRIC" "$WORK/selftest.log" || true

fail=0
if [[ ! -s "$NETLOG" ]] || ! grep -q '"events"' "$NETLOG"; then
  echo "FAIL net log missing or empty ($NETLOG): the check would prove nothing"; fail=1
else
  requests=$(grep -o '"url":"http[^"]*"' "$NETLOG" | sort -u | wc -l | tr -d ' ')
  echo "net log: $requests distinct http(s) URLs during the run"
fi
for marker in "${MARKERS[@]}"; do
  if grep -q "$marker" "$NETLOG" 2>/dev/null; then echo "FAIL $marker left the Mac (net log)"; fail=1; fi
  # The self-test writes the marker on purpose into its own fixture
  # (profile-history/prompts.sqlite) and checks it is stripped there; any
  # other file holding it is a leak into storage.
  hits=$(grep -rl --exclude-dir=profile-history "$marker" "$DATA" 2>/dev/null | head -5)
  if [[ -n "$hits" ]]; then echo "FAIL $marker stored in: $hits"; fail=1; fi
done
if [[ $fail -eq 0 && $status -eq 0 ]]; then
  echo "egress-check: PASS"
else
  echo "egress-check: FAIL"
  exit 1
fi
