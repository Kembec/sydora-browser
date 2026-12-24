#!/usr/bin/env bash
# Two browser windows on two displays: main-thread CPU per action
# (App/Sources/Sydora/SelfTestTwoWindows.swift), in the self-test's own data
# folder, never your profile. About 25 s.
#
#   sydora/dev/two-window-bench.sh
#   OUT=before.json sydora/dev/two-window-bench.sh     keep the report
#
# Compare runs of the same build configuration only.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LOG="${LOG:-$ROOT/App/build/two-window-bench.log}"
LOG="$LOG" TIMEOUT="${TIMEOUT:-120}" "$ROOT/sydora/dev/selftest.sh" --two-window-bench
status=$?
report="$(sed -n 's/^\[selftest\] two-window-bench written to //p' "$LOG" | tail -1)"
[[ -n "$report" && -f "$report" ]] || { echo "No report; log: $LOG" >&2; exit 1; }
if [[ -n "${OUT:-}" ]]; then cp "$report" "$OUT"; report="$OUT"; fi
python3 -I - "$report" <<'PY'
import json, sys
report = json.load(open(sys.argv[1]))
print(f"build {report['build']}, {report['displays']} displays (main-thread CPU, ms)")
for name, value in report.items():
    if isinstance(value, dict) and "sync_ms" in value:
        s = value["sync_ms"]
        print(f"{name:14} p50 {s['p50']:7.2f}  p95 {s['p95']:7.2f}  max {s['max']:7.2f}  total/action {value['total_ms_per_action']:7.2f}")
idle = report.get("idle_5s", {})
print(f"idle           cpu {idle.get('cpu_percent_total', 0):.2f} %  wakeups/s {idle.get('wakeups_per_s', 0):.0f}  footprint {idle.get('footprint_mb_all', 0):.0f} MB")
PY
exit "$status"
