#!/usr/bin/env bash
# What changed outside Sydora since it was last synced. Read-only.
#
#   sydora/scripts/check-upstream.sh [--json]
#
# Reports:
#   - OpenArch commits on upstream/main not yet in upstream-main;
#   - a newer prebuilt OpenArch engine release than sydora/engine.lock pins;
#   - the current Chrome stable for Mac (chromiumdash) vs. the pinned engine;
#   - the security fixes (CVEs) Chrome shipped since the pinned version.
# Exit 0: nothing new. Exit 10: something to integrate (see output).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=/dev/null
source "$ROOT/sydora/engine.lock"
JSON=0; [[ "${1:-}" == --json ]] && JSON=1
new=0

git -C "$ROOT" fetch -q upstream main
ahead="$(git -C "$ROOT" rev-list --count upstream-main..upstream/main)"
[[ "$ahead" -gt 0 ]] && new=1

latest_engine="$(gh release list --repo "$UPSTREAM_REPO" --limit 50 --json tagName \
  --jq '[.[] | select(.tagName | startswith("engine-"))][0].tagName' 2>/dev/null || echo unknown)"
[[ "$latest_engine" != unknown && "$latest_engine" != "$ENGINE_TAG" ]] && new=1

stable="$(curl -fsS 'https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=Mac&num=1' \
  | python3 -I -c 'import json,sys; print(json.load(sys.stdin)[0]["version"])' 2>/dev/null || echo unknown)"
newer() { [[ "$1" != unknown && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" == "$1" && "$1" != "$2" ]]; }
newer "$stable" "$CHROMIUM_VERSION" && new=1

cves=""; max=null
if newer "$stable" "$CHROMIUM_VERSION"; then
  cves="$(python3 -I "$ROOT/scripts/chrome-cves.py" "$CHROMIUM_VERSION" "$stable" --json 2>/dev/null || echo '{"cves":[],"max":null}')"
  max="$(python3 -I -c 'import json,sys; m=json.loads(sys.argv[1]).get("max"); print(m or "null")' "$cves")"
fi

if [[ $JSON == 1 ]]; then
  printf '{"upstreamCommits":%s,"pinnedEngine":"%s","latestEngine":"%s","pinnedChromium":"%s","chromeStable":"%s","maxCVESeverity":"%s","new":%s}\n' \
    "$ahead" "$ENGINE_TAG" "$latest_engine" "$CHROMIUM_VERSION" "$stable" "$max" "$([[ $new == 1 ]] && echo true || echo false)"
else
  echo "OpenArch commits not yet integrated: $ahead"
  [[ "$ahead" -gt 0 ]] && git -C "$ROOT" log --oneline upstream-main..upstream/main | head -20
  echo "Engine: pinned $ENGINE_TAG, newest upstream $latest_engine"
  echo "Chromium: pinned $CHROMIUM_VERSION, Chrome stable (Mac) $stable"
  [[ -n "$cves" ]] && echo "Security fixes since pinned version: highest severity $max (scripts/chrome-cves.py $CHROMIUM_VERSION $stable)"
fi
[[ $new == 1 ]] && exit 10 || exit 0
