#!/usr/bin/env bash
# The perceptual baseline (sydora/docs/EXPERIENCE.md): runs the self-test's
# --ux-bench against the last build, in the self-test's own data folder
# (never your profile), and prints a summary.
#
#   sydora/dev/ux-bench.sh                       100, 500 and 1,000 tabs
#   SIZES=100 sydora/dev/ux-bench.sh             one size
#   OUT=before.json sydora/dev/ux-bench.sh       keep the report
#   sydora/dev/ux-bench.sh --compare a.json b.json
#
# Run it on an idle machine with the same build configuration each time;
# the report records the load average, display rate and commit.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SUMMARY="$ROOT/sydora/dev/ux-bench-summary.py"

if [[ "${1:-}" == "--compare" ]]; then
  exec python3 -I "$SUMMARY" "$2" "$3"
fi

LOG="${LOG:-$ROOT/App/build/ux-bench.log}"
LOG="$LOG" TIMEOUT="${TIMEOUT:-300}" "$ROOT/sydora/dev/selftest.sh" --ux-bench --ux-sizes "${SIZES:-100,500,1000}"
status=$?
report="$(sed -n 's/^\[selftest\] ux-bench written to //p' "$LOG" | tail -1)"
[[ -n "$report" && -f "$report" ]] || { echo "No report; log: $LOG" >&2; exit 1; }
if [[ -n "${OUT:-}" ]]; then cp "$report" "$OUT"; report="$OUT"; fi
python3 -I "$SUMMARY" "$report"
exit "$status"
