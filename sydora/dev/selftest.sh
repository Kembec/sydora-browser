#!/usr/bin/env bash
# Runs the app's built-in self-test (App/Sources/Sydora/SelfTest*.swift)
# against the last build and prints the failures. The self-test uses its own
# data folder and keychain item ("<NAME> SelfTest"), never your profile.
#
#   sydora/dev/selftest.sh                    everything (~2–4 min)
#   sydora/dev/selftest.sh --import-test      one suite: --import-test,
#                                             --sidebar-test, --profiles-test …
#   TIMEOUT=600 sydora/dev/selftest.sh
# Exit code 0 only when the run ends with "DONE failures=0".
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=../identity.env
source "$ROOT/sydora/identity.env"
BIN="$ROOT/App/build/$NAME.app/Contents/MacOS/$NAME"
[[ -x "$BIN" ]] || { echo "No build: App/build.sh first" >&2; exit 1; }
LOG="${LOG:-$ROOT/App/build/selftest.log}"
"$BIN" --selftest "$@" > "$LOG" 2>&1 &
pid=$!
for _ in $(seq 1 "${TIMEOUT:-420}"); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
timed_out=0
if kill -0 "$pid" 2>/dev/null; then kill "$pid"; timed_out=1; echo "Timed out; log: $LOG"; fi
wait "$pid"
status=$?
grep "^\[selftest\]" "$LOG" | grep -E "FAIL|SKIP|DONE" || true
echo "$(grep -c '^\[selftest\] ok' "$LOG") checks passed. Log: $LOG"
# Sydora: every DONE line counts (the keychain test prints one per launch
# and a summary); one with failures fails the run.
# A launch that prints DONE for its child launches and then hangs or ends by
# a signal fails too. A timed-out app can still exit 0: Chromium quits
# cleanly on the SIGTERM above.
if (( timed_out )); then
  echo "FAIL the app did not finish within ${TIMEOUT:-420} s"
  exit 1
fi
if (( status > 128 )); then
  echo "FAIL the app ended by signal $((status - 128)) (exit $status)"
  exit 1
fi
grep -q "DONE failures=0" "$LOG" && ! grep -Eq "DONE failures=[1-9]" "$LOG"
