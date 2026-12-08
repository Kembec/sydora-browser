#!/usr/bin/env bash
# Is there a Chrome Sydora's engine does not have yet? Read-only.
#
#   sydora/scripts/check-chromium.sh [--json]
#
# Reports:
#   - the current Chrome stable for Mac (chromiumdash) vs. the pinned engine;
#   - the highest severity among the security fixes (CVEs) Chrome shipped
#     since the pinned version, which sets how fast to update
#     (sydora/docs/ENGINE.md, "Urgency").
# Exit 0: nothing new. Exit 10: a newer Chrome (see output).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=/dev/null
source "$ROOT/sydora/engine.lock"
JSON=0; [[ "${1:-}" == --json ]] && JSON=1
new=0

stable="$(curl -fsS 'https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=Mac&num=1' \
  | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[0]["version"])' 2>/dev/null || echo unknown)"
newer() { [[ "$1" != unknown && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" == "$1" && "$1" != "$2" ]]; }
newer "$stable" "$CHROMIUM_VERSION" && new=1

kind=none
if [[ $new == 1 ]]; then
  if [[ "${stable%%.*}" != "${CHROMIUM_VERSION%%.*}" ]]; then kind="major"; else kind="patch"; fi
fi

cves=""; max=null
if [[ $new == 1 ]]; then
  cves="$(python3 -I "$ROOT/scripts/chrome-cves.py" "$CHROMIUM_VERSION" "$stable" --json 2>/dev/null || echo '{"cves":[],"max":null}')"
  max="$(python3 -I -c 'import json,sys; m=json.loads(sys.argv[1]).get("max"); print(m or "null")' "$cves")"
fi

if [[ $JSON == 1 ]]; then
  printf '{"pinnedEngine":"%s","pinnedChromium":"%s","chromeStable":"%s","kind":"%s","maxCVESeverity":"%s","new":%s}\n' \
    "$ENGINE_TAG" "$CHROMIUM_VERSION" "$stable" "$kind" "$max" "$([[ $new == 1 ]] && echo true || echo false)"
else
  echo "Engine: pinned $ENGINE_TAG (built by $ENGINE_BUILT_BY)"
  echo "Chromium: pinned $CHROMIUM_VERSION, Chrome stable (Mac) $stable"
  if [[ $new == 1 ]]; then
    echo "Update: $kind version"
    echo "Security fixes since pinned version: highest severity $max (scripts/chrome-cves.py $CHROMIUM_VERSION $stable)"
    echo "Next: sydora/docs/ENGINE.md, Chromium update protocol"
  fi
fi
[[ $new == 1 ]] && exit 10 || exit 0
