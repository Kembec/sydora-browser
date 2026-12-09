#!/usr/bin/env bash
# Sydora's resource benchmark (RF-005): runs one scenario against a build and
# measures it from outside at every phase the app announces. What each
# number means, and where each measurement starts and ends:
# sydora/docs/BENCHMARKS.md.
#
#   sydora/dev/resource-bench.sh [options]
#     --app <path>        the build (default: App/build/<NAME>.app)
#     --scenario <name>   developer | power | ai | stress | custom:<tabs>:<spaces>:<visits>
#     --label <text>      names the results folder (e.g. baseline, governor)
#     --out <dir>         results folder (default: App/build/bench/<label>-<scenario>-<time>)
#     --app-args "<args>" more arguments for the app
#
# Environment: SETTLE (s, default 150), SWITCHES (60), RESTORES (20),
# CYCLES (3), CYCLE_IDLE (s of idle after each cycle, default 0; a soak run
# is many cycles with idle time), MAX_SECONDS (the run's limit, default
# 3600), PAGE_MB (JS memory each page holds, default 6), PAGE_NODES (DOM
# elements per page, default 1500), MIN_FREE (abort when the system's free
# memory falls below this percentage, default 15).
#
# The app runs with the self-test's own data folder (never your profile), in
# the background (it does not take the focus), with Chromium's normal
# background throttling and without the self-test's probe extension. Pages
# are synthetic and served from 127.0.0.1: no network, same load each run.
# Writes results.tsv (one row per phase), bench.log (the app's BENCH lines)
# and app.log into the results folder.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=../identity.env
source "$ROOT/sydora/identity.env"

APP="$ROOT/App/build/$NAME.app"
SCENARIO="developer"
LABEL="run"
OUT=""
APP_ARGS=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) APP="$2"; shift 2 ;;
    --scenario) SCENARIO="$2"; shift 2 ;;
    --label) LABEL="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --app-args) APP_ARGS="$2"; shift 2 ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
SETTLE="${SETTLE:-150}" SWITCHES="${SWITCHES:-60}" RESTORES="${RESTORES:-20}" CYCLES="${CYCLES:-3}"
CYCLE_IDLE="${CYCLE_IDLE:-0}" MAX_SECONDS="${MAX_SECONDS:-3600}"
PAGE_MB="${PAGE_MB:-6}" PAGE_NODES="${PAGE_NODES:-1500}" MIN_FREE="${MIN_FREE:-15}"
APP="$(cd "$APP" && pwd)"
BIN="$APP/Contents/MacOS/$(defaults read "$APP/Contents/Info" CFBundleExecutable)"
[[ -x "$BIN" ]] || { echo "No app at $APP" >&2; exit 1; }
case "$SCENARIO" in
  developer) TABS=50 ;; power) TABS=150 ;; ai) TABS=300 ;; stress) TABS=500 ;;
  custom:*) TABS="$(cut -d: -f2 <<<"$SCENARIO")" ;;
  *) echo "unknown scenario $SCENARIO" >&2; exit 2 ;;
esac
OUT="${OUT:-$ROOT/App/build/bench/$LABEL-${SCENARIO//:/_}-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$OUT"
WORK="$(mktemp -d)"
mkdir -p "$WORK/pages" "$WORK/ack"
APP_PID=""
SERVER_PID=""
cleanup() {
  [[ -z "$APP_PID" ]] || kill "$APP_PID" 2>/dev/null || true
  [[ -z "$SERVER_PID" ]] || kill "$SERVER_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

# Synthetic "app" pages: a DOM of PAGE_NODES elements, PAGE_MB of live JS
# data, and a timer that does a little work every second (as dashboards,
# chats and docs do), so background CPU is measurable too.
for i in $(seq 0 $((TABS - 1))); do
  cat > "$WORK/pages/$i.html" <<HTML
<!doctype html><meta charset="utf-8"><title>Page $i</title>
<h1>Page $i</h1><input id="field" placeholder="type here"><div id="list"></div>
<script>
const list = document.getElementById('list');
for (let n = 0; n < $PAGE_NODES; n++) { const row = document.createElement('div'); row.textContent = 'Row ' + n + ' of page $i'; list.appendChild(row); }
window.keep = [];
for (let m = 0; m < $PAGE_MB; m++) { const block = new Float64Array(131072); for (let k = 0; k < block.length; k += 512) block[k] = k * $i; window.keep.push(block); }
window.ticks = 0;
setInterval(() => { window.ticks++; let s = 0; for (let k = 0; k < 20000; k++) s += Math.sqrt(k); list.dataset.sum = s; }, 1000);
</script>
HTML
done
PORT=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
python3 -I -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK/pages" >/dev/null 2>&1 &
SERVER_PID=$!
disown "$SERVER_PID" 2>/dev/null || true

# All processes below |pid|, itself included.
tree() {
  echo "$1"
  for child in $(pgrep -P "$1" || true); do tree "$child"; done
}

free_pct() { memory_pressure 2>/dev/null | sed -nE 's/.*free percentage: ([0-9]+)%.*/\1/p'; }
swap_mb() { sysctl -n vm.swapusage | sed -nE 's/.*used = ([0-9.]+)M.*/\1/p' | cut -d. -f1; }
compressed_mb() {
  local page pages
  page=$(vm_stat | sed -nE 's/.*page size of ([0-9]+) bytes.*/\1/p')
  pages=$(vm_stat | sed -nE 's/^Pages occupied by compressor: +([0-9]+).*/\1/p')
  echo $(( pages * page / 1048576 ))
}
# CPU time of a process in seconds ([[dd-]hh:]mm:ss.cc).
cpu_seconds() {
  ps -o time= -p "$1" 2>/dev/null | awk '{
    n = split($1, a, /[-:]/); s = 0
    if (n == 2) s = a[1] * 60 + a[2]; else if (n == 3) s = a[1] * 3600 + a[2] * 60 + a[3]; else if (n == 4) s = a[1] * 86400 + a[2] * 3600 + a[3] * 60 + a[4]
    printf "%.2f", s }'
}

printf "phase\tseconds\tbrowser_mb\tgpu_mb\trenderers_mb\tother_mb\tagents_mb\ttotal_mb\trenderer_procs\tprocs\tcpu_s\tcpu_pct\tswap_mb\tcompressed_mb\tfree_pct\tapp_counts\n" > "$OUT/results.tsv"
START=$(date +%s)
LAST_CPU=0
LAST_TIME=$START

measure() {
  local phase="$1" browser=0 gpu=0 renderers=0 other=0 agents=0 nrenderers=0 nprocs=0 cpu=0 args=() pid bytes command
  local pids
  pids=$(tree "$APP_PID")
  for pid in $pids; do args+=(-p "$pid"); done
  local report
  report=$(footprint -f bytes --noCategories "${args[@]}" 2>/dev/null || true)
  for pid in $pids; do
    # Each process's own footprint (shared memory counted once overall
    # by the summary line below, which is the total we report).
    bytes=$(awk -v pid="[$pid]:" '$0 ~ /Footprint:/ && index($0, pid) { found = 1 } found && /phys_footprint:/ { print $2; exit }' <<<"$report")
    [[ -n "$bytes" ]] || continue
    nprocs=$((nprocs + 1))
    command=$(ps -o command= -p "$pid" 2>/dev/null || true)
    case "$command" in
      *--type=renderer*) renderers=$((renderers + bytes)); nrenderers=$((nrenderers + 1)) ;;
      *--type=gpu-process*) gpu=$((gpu + bytes)) ;;
      *--type=*) other=$((other + bytes)) ;;
      *claude*) agents=$((agents + bytes)) ;;
      *) browser=$((browser + bytes)) ;;
    esac
    cpu=$(awk -v a="$cpu" -v b="$(cpu_seconds "$pid")" 'BEGIN { printf "%.2f", a + b }')
  done
  local total
  total=$(sed -nE 's/^Summary Footprint: ([0-9]+) B.*/\1/p' <<<"$report")
  [[ -n "$total" ]] || total=$((browser + gpu + renderers + other + agents))
  local now elapsed pct
  now=$(date +%s)
  elapsed=$((now - LAST_TIME))
  pct=$(awk -v c="$cpu" -v l="$LAST_CPU" -v e="$elapsed" 'BEGIN { if (e > 0) printf "%.1f", (c - l) * 100 / e; else print "0" }')
  LAST_CPU=$cpu
  LAST_TIME=$now
  local counts
  counts=$(grep "BENCH phase=$phase " "$OUT/app.log" | tail -1 | sed -E 's/.*BENCH phase=[^ ]+ //' | tr ' ' ',')
  printf "%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%s\t%s\t%s\t%s\t%s\n" "$phase" $((now - START)) \
    $((browser / 1048576)) $((gpu / 1048576)) $((renderers / 1048576)) $((other / 1048576)) $((agents / 1048576)) \
    $((total / 1048576)) "$nrenderers" "$nprocs" "$cpu" "$pct" "$(swap_mb)" "$(compressed_mb)" "$(free_pct)" "$counts" >> "$OUT/results.tsv"
  echo "measured $phase: total $((total / 1048576)) MB, $nrenderers renderers, cpu ${pct}%" >&2
}

echo "free memory before: $(free_pct)%  swap: $(swap_mb) MB" >&2
DEVTOOLS=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
# shellcheck disable=SC2086
"$BIN" --selftest --resource-bench "$SCENARIO" --bench-base "http://127.0.0.1:$PORT/" --bench-dir "$WORK/ack" \
  --bench-settle "$SETTLE" --bench-switches "$SWITCHES" --bench-restores "$RESTORES" --bench-cycles "$CYCLES" --bench-cycle-idle "$CYCLE_IDLE" \
  --remote-debugging-port "$DEVTOOLS" $APP_ARGS > "$OUT/app.log" 2>&1 &
APP_PID=$!

done_phases=" "
aborted=""
while kill -0 "$APP_PID" 2>/dev/null; do
  while read -r phase; do
    [[ -n "$phase" && "$done_phases" != *" $phase "* ]] || continue
    measure "$phase"
    done_phases+="$phase "
    touch "$WORK/ack/$phase.ack"
  done < <(sed -nE 's/^\[selftest\] STEP bench wait (.+)$/\1/p' "$OUT/app.log")
  free=$(free_pct)
  if [[ -n "$free" && "$free" -lt "$MIN_FREE" ]]; then
    aborted="free memory $free% < $MIN_FREE%"
    echo "ABORT: $aborted" >&2
    kill "$APP_PID" 2>/dev/null || true
    break
  fi
  if (( $(date +%s) - START > MAX_SECONDS )); then aborted="timeout"; kill "$APP_PID" 2>/dev/null || true; break; fi
  sleep 1
done
for _ in $(seq 1 30); do kill -0 "$APP_PID" 2>/dev/null || break; sleep 0.5; done
kill -9 "$APP_PID" 2>/dev/null || true
APP_PID=""
# Helper processes left behind once the app is gone.
sleep 5
orphans=$({ pgrep -f "$APP/Contents/Frameworks" || true; } | wc -l | tr -d ' ')
[[ "$orphans" == 0 ]] || pkill -9 -f "$APP/Contents/Frameworks" || true

grep -E "\[selftest\] (BENCH|FAIL|DONE)" "$OUT/app.log" > "$OUT/bench.log" || true
{
  echo "scenario=$SCENARIO label=$LABEL app=$(defaults read "$APP/Contents/Info" CFBundleShortVersionString 2>/dev/null) commit=$(defaults read "$APP/Contents/Info" OpenArchCommit 2>/dev/null || echo ?)"
  echo "settle=${SETTLE}s switches=$SWITCHES restores=$RESTORES cycles=$CYCLES cycle_idle=${CYCLE_IDLE}s page_mb=$PAGE_MB page_nodes=$PAGE_NODES"
  echo "machine: $(sysctl -n hw.model) $(sysctl -n hw.ncpu) cores $(( $(sysctl -n hw.memsize) / 1073741824 )) GB, macOS $(sw_vers -productVersion)"
  echo "orphan_helpers_after_quit=$orphans"
  [[ -z "$aborted" ]] || echo "ABORTED: $aborted"
} > "$OUT/meta.txt"
cat "$OUT/meta.txt"
column -t -s $'\t' "$OUT/results.tsv" | cut -c1-200
grep "BENCH result" "$OUT/bench.log" | sed 's/^\[selftest\] BENCH //'
echo "results: $OUT"
[[ -z "$aborted" ]]
