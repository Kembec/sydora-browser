#!/usr/bin/env bash
# The runtime half of the privacy regression gate (RF-007,
# sydora/docs/PRIVACY-CONSTITUTION.md): runs the last build's
# `--selftest --privacy-test` with a fresh self-test data folder, a local
# server (sydora/tools/privacy_server.py) and Chromium's net log (the data
# folder is $OUT/data, not the shared self-test folder), then
# checks every host the browser contacted against sydora/security/egress.json
# and that text typed in the command bar but never confirmed went nowhere.
#
#   sydora/dev/privacy-gate.sh                 run and enforce
#   sydora/dev/privacy-gate.sh --report-only   run and print the inventory
#   IDLE=60 sydora/dev/privacy-gate.sh         a longer idle phase (seconds)
#
# Evidence: $OUT/report-{clean,restart}.json (hosts, counts, verdicts; no paths, queries,
# cookies or bodies) and $OUT/server.jsonl (local requests: path and cookie
# names only). The raw net log is deleted unless KEEP_NETLOG=1.
# Exit code 0 only when the self-test ends "DONE failures=0" and no host or
# leak fails the registry.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=../identity.env
source "$ROOT/sydora/identity.env"
BIN="$ROOT/App/build/$NAME.app/Contents/MacOS/$NAME"
[[ -x "$BIN" ]] || { echo "No build: App/build.sh first" >&2; exit 1; }
report_only=()
[[ "${1:-}" == "--report-only" ]] && report_only=(--report-only)
OUT="${OUT:-$ROOT/App/build/privacy}"
rm -rf "$OUT"
mkdir -p "$OUT"
chmod 700 "$OUT"

python3 -I "$ROOT/sydora/tools/privacy_server.py" --port-file "$OUT/port" --log "$OUT/server.jsonl" &
server=$!
trap 'kill "$server" 2>/dev/null' EXIT
for _ in $(seq 1 50); do [[ -s "$OUT/port" ]] && break; sleep 0.1; done
[[ -s "$OUT/port" ]] || { echo "local server did not start" >&2; exit 1; }
PORT="$(cat "$OUT/port")"

SENTINEL="sydora-sentinel-q7f3a"   # SelfTest.privacySentinel
status=0
# Two launches: a clean install (fresh self-test data folder), then a
# restart on the data the first one left (what every later start sees).
for run in ${RUNS:-clean restart}; do
  keep=()
  [[ $run == restart ]] && keep=(--keep-data)
  echo "== $run"
  SYDORA_SELFTEST_DATA="$OUT/data" "$BIN" --selftest --privacy-test --privacy-server "$PORT" --netlog "$OUT/netlog-$run.json" \
    "--privacy-idle=${IDLE:-20}" ${keep[@]+"${keep[@]}"} > "$OUT/selftest-$run.log" 2>&1 &
  pid=$!
  for _ in $(seq 1 "${TIMEOUT:-240}"); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
  if kill -0 "$pid" 2>/dev/null; then kill "$pid"; echo "Timed out; log: $OUT/selftest-$run.log"; fi
  wait "$pid" 2>/dev/null
  grep "^\[selftest\]" "$OUT/selftest-$run.log" | grep -E "FAIL|DONE" || true
  grep -q "DONE failures=0" "$OUT/selftest-$run.log" || status=1
  if [[ ! -s "$OUT/netlog-$run.json" ]]; then
    echo "FAIL no net log written ($OUT/netlog-$run.json)"
    status=1
    continue
  fi
  echo "Hosts contacted (sydora/security/egress.json):"
  python3 -I "$ROOT/sydora/tools/privacy_netlog.py" --netlog "$OUT/netlog-$run.json" \
    --registry "$ROOT/sydora/security/egress.json" --sentinel "$SENTINEL" \
    --report "$OUT/report-$run.json" ${report_only[@]+"${report_only[@]}"} || status=1
  # KEM-958 diagnostic only (never merged): which gstatic paths Chrome 159 asks for.
  python3 -I - "$OUT/netlog-$run.json" <<'PY' || true
import json, re, sys, collections
t = open(sys.argv[1]).read().rstrip()
if not t.endswith('}'):
    t = t.rstrip(',') + ']}'
seen = collections.Counter()
for e in json.loads(t).get('events', []):
    u = (e.get('params') or {}).get('url') or ''
    if 'gstatic.com' in u:
        seen[re.sub(r'[?#].*', '', u)] += 1
for u, c in seen.most_common():
    print('DIAG-GSTATIC', c, u)
PY
  [[ "${KEEP_NETLOG:-0}" == 1 ]] || rm -f "$OUT/netlog-$run.json"
done
echo "Evidence: $OUT/report-clean.json $OUT/report-restart.json"
if [[ ${#report_only[@]} -gt 0 ]]; then
  echo "privacy gate: REPORT ONLY (not enforced)"
else
  [[ $status == 0 ]] && echo "privacy gate: PASS" || echo "privacy gate: FAIL"
fi
exit "$status"
