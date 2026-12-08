#!/usr/bin/env bash
# Is the pinned engine behind Chrome on security? Read-only.
#
#   sydora/scripts/check-chromium-security.sh [--json] [--out FILE]
#                                             [--fixtures DIR] [--now ISO-8601]
#                                             [--lock FILE]
#
# Reads CHROMIUM_VERSION from sydora/engine.lock (or --lock), runs
# sydora/tools/chromium_security.py against Google's VersionHistory API and
# the Chrome Releases blog, and prints a summary (--json: the tool's JSON).
# --out also writes the JSON to FILE (the watch workflow builds its issue
# from it). --fixtures and --now are passed to the tool (tests).
#
# Exit codes (the tool's): 0 within the SLA targets, 1 a target is breached,
# 2 cannot determine. Anything else the tool returns, or a missing/bad pin,
# is 2: this check fails closed. Targets: sydora/docs/ENGINE-SECURITY.md.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TOOL="$ROOT/sydora/tools/chromium_security.py"
LOCK="$ROOT/sydora/engine.lock"
JSON=0; OUT=""; PASS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --json) JSON=1; shift ;;
    --out) OUT="${2:?--out needs a file}"; shift 2 ;;
    --lock) LOCK="${2:?--lock needs a file}"; shift 2 ;;
    --fixtures|--now) PASS+=("$1" "${2:?$1 needs a value}"); shift 2 ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "check-chromium-security: unknown argument: $1" >&2; exit 2 ;;
  esac
done

# Read the pin without sourcing the file: only the one key, strictly checked.
pinned="$(sed -n 's/^CHROMIUM_VERSION=\([0-9.]*\)[[:space:]]*$/\1/p' "$LOCK" 2>/dev/null | head -1 || true)"
if [[ ! "$pinned" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "check-chromium-security: no valid CHROMIUM_VERSION in $LOCK (cannot determine)" >&2
  exit 2
fi

tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
set +e
python3 -I "$TOOL" status --pinned "$pinned" --platform mac ${PASS[@]+"${PASS[@]}"} > "$tmp"
code=$?
set -e
case "$code" in 0|1|2) ;; *) echo "check-chromium-security: the tool exited $code (cannot determine)" >&2; code=2 ;; esac

[[ -n "$OUT" ]] && cp "$tmp" "$OUT"
if [[ $JSON == 1 ]]; then
  cat "$tmp"
elif ! python3 -I "$TOOL" render "$tmp"; then
  echo "check-chromium-security: no readable report from the tool (cannot determine)" >&2
  code=2
fi
exit "$code"
