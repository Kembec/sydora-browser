#!/usr/bin/env bash
# Incremental memory of Live Folders, in the real app with a fake GitHub:
# alternates runs of the same library (20 spaces × 5 folders × 4 tabs, all
# visited) with live folders and with static folders holding the same tabs,
# one process per sample, and prints each footprint and the medians.
#
#   sydora/dev/livefolders-memory.sh [samples]     (default 5 of each)
#
# The difference of the medians is what Live Folders itself costs (service,
# caches, tasks, timer), not the sidebar or the items, which both have.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SAMPLES="${1:-5}"
OUT="$(mktemp -d)"
for i in $(seq 1 "$SAMPLES"); do
  for mode in static live; do
    LOG="$OUT/$mode-$i.log" TIMEOUT=120 "$ROOT/sydora/dev/selftest.sh" --livefolders-test "--livefolders-memory=$mode" >/dev/null
    grep -o "mode=$mode footprint_mb=[0-9.]*" "$OUT/$mode-$i.log" | sed 's/.*=//' >> "$OUT/$mode.txt"
  done
done
median() { sort -n "$1" | awk '{a[NR]=$1} END {print (NR%2 ? a[(NR+1)/2] : (a[NR/2]+a[NR/2+1])/2)}'; }
spread() { sort -n "$1" | awk 'NR==1{min=$1} {max=$1} END {print max-min}'; }
printf 'static footprints (MB): %s\n' "$(paste -sd' ' "$OUT/static.txt")"
printf 'live footprints (MB):   %s\n' "$(paste -sd' ' "$OUT/live.txt")"
s=$(median "$OUT/static.txt"); l=$(median "$OUT/live.txt")
printf 'median static %.2f, live %.2f, incremental %.2f MB (spread static %.2f, live %.2f)\n' \
  "$s" "$l" "$(echo "$l - $s" | bc -l)" "$(spread "$OUT/static.txt")" "$(spread "$OUT/live.txt")"
rm -rf "$OUT"
