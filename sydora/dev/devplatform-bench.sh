#!/usr/bin/env bash
# Developer-workload benchmark (RF-012): the local fixtures of
# sydora/bench/devplatforms (shapes of Linear, ChatGPT, Claude, Gemini,
# Cloudflare, GCP, AWS and Azure traffic) in Sydora or, under the same
# conditions, in Google Chrome. Offline and deterministic: no account, no
# real service, nothing outside 127.0.0.1.
#
#   sydora/dev/devplatform-bench.sh [target] [scenario] [runs]
#     target    path to a Sydora .app (default: this checkout's build),
#               or "chrome" (Google Chrome with a throwaway profile)
#     scenario  developer | idle (sydora/bench/devplatforms/matrix.json)
#   SETTLE=30 IDLE=60 OUT=<dir>
#
# Per run, one TSV line (also in $OUT/results.tsv):
#   memory: de-duplicated physical footprint of the whole process tree
#   (footprint's "Summary Footprint", shared memory counted once; the same
#   method as resource-bench.sh) and each process type's own footprint;
#   idle: CPU %, energy impact (top's POWER) and the requests the fixtures
#   received during IDLE seconds after settling (polls of hidden tabs,
#   tails, sockets): work without a consumer;
#   continuity: fixture sessions that ended during the run (a terminal or
#   sync socket closed, a stream or upload interrupted).
# The Sydora run uses the self-test's own data folder (wiped at start), so
# don't run it while another session runs a self-test of the same build name.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=../identity.env
source "$ROOT/sydora/identity.env"
TARGET="${1:-$ROOT/App/build/$NAME.app}"
SCENARIO="${2:-developer}"
RUNS="${3:-3}"
SETTLE="${SETTLE:-30}"
IDLE="${IDLE:-60}"
BENCH="$ROOT/sydora/bench/devplatforms"
WORK="$(mktemp -d)"
OUT="${OUT:-$WORK/out}"
mkdir -p "$OUT"
SERVER_PID=""
APP_PID=""
cleanup() {
  [[ -z "$APP_PID" ]] || kill "$APP_PID" 2>/dev/null || true
  [[ -z "$SERVER_PID" ]] || kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$WORK/chrome" "$WORK/ready"
}
trap cleanup EXIT

python3 -I "$BENCH/server.py" --ready "$WORK/ready" &
SERVER_PID=$!
for _ in $(seq 1 50); do [[ -s "$WORK/ready" ]] && break; sleep 0.1; done
PORT=$(cat "$WORK/ready")
BASE="http://127.0.0.1:$PORT"
python3 -I - "$BENCH/matrix.json" "$SCENARIO" "$BASE" > "$WORK/urls.txt" <<'EOF'
import json, sys
matrix, scenario, base = json.load(open(sys.argv[1])), sys.argv[2], sys.argv[3]
paths = {f["id"]: f["path"] for p in matrix["platforms"] for f in p["fixture"]}
for fixture in matrix["fixture_scenarios"][scenario]:
    print(f"{base}/{paths[fixture]}")
EOF
TABS=$(wc -l < "$WORK/urls.txt" | tr -d ' ')

tree() {
  echo "$1"
  for child in $(pgrep -P "$1" || true); do tree "$child"; done
}
cpu_seconds() {  # total CPU time of the given pids
  local total=0 pid
  for pid in "$@"; do
    total=$(ps -o time= -p "$pid" 2>/dev/null | awk -v t="$total" '{
      n = split($1, a, /[-:]/); s = 0
      if (n == 2) s = a[1] * 60 + a[2]; else if (n == 3) s = a[1] * 3600 + a[2] * 60 + a[3]
      printf "%.2f", t + s } END { if (NR == 0) printf "%.2f", t }')
  done
  echo "$total"
}
free_port() { python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }

printf "target\trun\ttabs\ttotal_mb\tbrowser_mb\tgpu_mb\trenderers_mb\tother_mb\trenderer_procs\tidle_cpu_pct\tidle_power\tidle_requests\tidle_polls\tsessions_ended\tstates\tpressure\n" \
  | tee "$OUT/results.tsv"
for run in $(seq 1 "$RUNS"); do
  curl -s "$BASE/stats?reset=1" > /dev/null
  DEVTOOLS=$(free_port)
  if [[ "$TARGET" == chrome ]]; then
    label=chrome
    rm -rf "$WORK/chrome"
    # A throwaway profile: the everyday Chrome profile is never opened.
    # shellcheck disable=SC2046
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --user-data-dir="$WORK/chrome" --no-first-run \
      --no-default-browser-check --disable-sync --remote-debugging-port="$DEVTOOLS" $(cat "$WORK/urls.txt") \
      > "$OUT/chrome-$run.log" 2>&1 &
    APP_PID=$!
    for _ in $(seq 1 240); do
      count=$(curl -s "http://127.0.0.1:$DEVTOOLS/json/list" 2>/dev/null | grep -c "\"url\": \"$BASE" || true)
      [[ "$count" -ge "$TABS" ]] && break
      sleep 0.5
    done
    [[ "${count:-0}" -ge "$TABS" ]] || echo "chrome: only ${count:-0} of $TABS pages listed; log: $OUT/chrome-$run.log" >&2
  else
    label=$(basename "$TARGET" .app)
    BIN="$TARGET/Contents/MacOS/$(defaults read "$TARGET/Contents/Info" CFBundleExecutable)"
    "$BIN" --selftest --memory-bench "$WORK/urls.txt" --remote-debugging-port "$DEVTOOLS" > "$OUT/app-$run.log" 2>&1 &
    APP_PID=$!
    for _ in $(seq 1 240); do grep -q "STEP bench ready" "$OUT/app-$run.log" && break; sleep 0.5; done
    grep -q "STEP bench ready" "$OUT/app-$run.log" || { echo "not ready; log: $OUT/app-$run.log" >&2; exit 1; }
  fi
  sleep "$SETTLE"

  # Memory: one footprint call for the whole tree (shared memory once).
  pids=$(tree "$APP_PID")
  args=()
  for pid in $pids; do args+=(-p "$pid"); done
  report=$(footprint -f bytes --noCategories "${args[@]}" 2>/dev/null || true)
  browser=0 gpu=0 renderers=0 other=0 nrenderers=0
  for pid in $pids; do
    bytes=$(awk -v pid="[$pid]:" '$0 ~ /Footprint:/ && index($0, pid) { found = 1 } found && /phys_footprint:/ { print $2; exit }' <<<"$report")
    [[ -n "$bytes" ]] || continue
    case "$(ps -o command= -p "$pid" 2>/dev/null || true)" in
      *--type=renderer*) renderers=$((renderers + bytes)); nrenderers=$((nrenderers + 1)) ;;
      *--type=gpu-process*) gpu=$((gpu + bytes)) ;;
      *--type=*) other=$((other + bytes)) ;;
      *) browser=$((browser + bytes)) ;;
    esac
  done
  total=$(sed -nE 's/^Summary Footprint: ([0-9]+) B.*/\1/p' <<<"$report")
  [[ -n "$total" ]] || total=$((browser + gpu + renderers + other))

  # Idle: nothing is touched for IDLE seconds.
  # shellcheck disable=SC2086
  cpu0=$(cpu_seconds $pids)
  before=$(curl -s "$BASE/stats")
  sleep "$IDLE"
  pids=$(tree "$APP_PID")
  # shellcheck disable=SC2086
  cpu1=$(cpu_seconds $pids)
  cpu_pct=$(awk -v a="$cpu0" -v b="$cpu1" -v s="$IDLE" 'BEGIN { printf "%.1f", (b - a) * 100 / s }')
  power=$(top -l 2 -s 3 -stats pid,power 2>/dev/null | awk -v list=" ${pids//$'\n'/ } " '
    /^PID/ { sample++ ; next } sample == 2 && index(list, " " $1 " ") { p += $2 } END { printf "%.1f", p }')
  stats=$(curl -s "$BASE/stats")
  # Requests and polls: during the idle window. Sessions ended: whole run.
  read -r requests polls ended < <(python3 -I -c '
import json, sys
a, b = json.loads(sys.argv[1]), json.loads(sys.argv[2])
delta = {k: b.get(k, 0) - a.get(k, 0) for k in b}
requests = sum(v for k, v in delta.items() if k.startswith(("GET ", "POST ")) and k != "GET /stats")
polls = sum(v for k, v in delta.items() if k.startswith("poll "))
ended = sum(v for k, v in b.items() if k.endswith((" closed", " aborted")))
print(requests, polls, ended)' "$before" "$stats")

  # Continuity as each page saw it (CDP). A browser that is gone by now
  # makes the whole row invalid: it says so instead of empty columns.
  if ! kill -0 "$APP_PID" 2>/dev/null; then
    states="exited-before-end"
  else
  states=$(curl -s "http://127.0.0.1:$DEVTOOLS/json/list" | python3 -I -c '
import json, sys
for t in json.load(sys.stdin):
    if t.get("type") == "page" and t["url"].startswith("http://127.0.0.1"):
        print(t["webSocketDebuggerUrl"])' | while read -r ws; do
      python3 -I "$ROOT/scripts/cdp.py" "$ws" Runtime.evaluate \
        '{"expression":"window.__bench ? window.__bench.name + \"=\" + window.__bench.state : \"?\"","returnByValue":true}' 2>/dev/null \
        | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["result"]["result"]["value"])' 2>/dev/null || echo "unreachable"
    done | sort | uniq -c | awk '{ printf "%s%s:%s", (NR > 1 ? "," : ""), $2, $1 }')
  [[ -n "$states" ]] || states="no-pages-listed"
  fi

  # macOS memory pressure at the end (1 normal, 2 warning, 4 critical):
  # under a warning Chrome discards background tabs, so rows are only
  # comparable at the same level.
  pressure=$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null || echo "?")
  printf "%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" "$label" "$run" "$TABS" \
    $((total / 1048576)) $((browser / 1048576)) $((gpu / 1048576)) $((renderers / 1048576)) $((other / 1048576)) \
    "$nrenderers" "$cpu_pct" "$power" "$requests" "$polls" "$ended" "$states" "$pressure" | tee -a "$OUT/results.tsv"

  # The next run must not find this browser's helpers still holding the
  # data folder ("Opening in existing browser session"): wait for the tree.
  pids=$(tree "$APP_PID")
  kill "$APP_PID" 2>/dev/null || true
  for _ in $(seq 1 40); do kill -0 "$APP_PID" 2>/dev/null || break; sleep 0.5; done
  kill -9 "$APP_PID" 2>/dev/null || true
  for pid in $pids; do
    for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
    kill -9 "$pid" 2>/dev/null || true
  done
  APP_PID=""
  sleep 3
done
echo "results: $OUT/results.tsv" >&2
