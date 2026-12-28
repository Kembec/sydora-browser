#!/usr/bin/env bash
# Prints the bundle identifier of Sydora for iPhone and iPad: the last
# SYDORA_IOS_BUNDLE_ID of iOS/Identity.xcconfig and, when present,
# iOS/Identity.local.xcconfig, which Identity.xcconfig includes last.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
id="$({ cat "$root/iOS/Identity.xcconfig"; cat "$root/iOS/Identity.local.xcconfig" 2>/dev/null || true; } |
  sed -nE 's/^[[:space:]]*SYDORA_IOS_BUNDLE_ID[[:space:]]*=[[:space:]]*([A-Za-z0-9.-]+)[[:space:]]*$/\1/p' | tail -1)"
[[ -n "$id" ]] || { echo "No SYDORA_IOS_BUNDLE_ID in iOS/Identity.xcconfig" >&2; exit 1; }
printf '%s\n' "$id"
