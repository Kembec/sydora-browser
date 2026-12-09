#!/usr/bin/env bash
# Tests for sydora/tools/chromium_security.py and
# sydora/scripts/check-chromium-security.sh. No network: every case reads
# trimmed copies of the official responses in fixtures/chromium-security
# (VersionHistory versions/releases for Mac stable >= 157, and the Chrome
# Releases blog's feed of 8 Dec 2026) with the clock fixed by --now.
# Runs on macOS's bash 3.2 and in CI.
#
#   sydora/tests/chromium-security.test.sh
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
TOOL="$HERE/../tools/chromium_security.py"
CHECK="$HERE/../scripts/check-chromium-security.sh"
FIX="$HERE/fixtures/chromium-security"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0

status() {  # <fixtures dir> <pinned> <now>
  python3 -I "$TOOL" status --pinned "$2" --now "$3" --fixtures "$1"
}
field() {  # <json file> <python expression over r>
  python3 -I -c 'import json,sys; r=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2" 2>/dev/null
}
expect() {  # <name> <exit code> <fixtures> <pinned> <now> [<python expression> <expected value>]...
  local name="$1" want="$2" fixtures="$3" pinned="$4" now="$5"; shift 5
  local rc why=""
  status "$fixtures" "$pinned" "$now" > "$T/out.json" 2> "$T/err.txt"; rc=$?
  [[ $rc == "$want" ]] || why="exit $rc, wanted $want"
  if [[ -z "$why" ]] && ! field "$T/out.json" 'r["schema"]' > /dev/null; then why="no JSON report"; fi
  while [[ -z "$why" && $# -ge 2 ]]; do
    local got; got="$(field "$T/out.json" "$1")"
    [[ "$got" == "$2" ]] || why="$1 = '$got', wanted '$2'"
    shift 2
  done
  if [[ -z "$why" ]]; then
    pass=$((pass + 1)); printf 'ok    %s\n' "$name"
  else
    fail=$((fail + 1)); printf 'FAIL  %s (%s)\n' "$name" "$why"; head -c 1500 "$T/out.json" "$T/err.txt"; echo
  fi
}
check() {  # <name> <condition command...>
  local name="$1"; shift
  if "$@"; then pass=$((pass + 1)); printf 'ok    %s\n' "$name"
  else fail=$((fail + 1)); printf 'FAIL  %s\n' "$name"; fi
}
variant() {  # <name>: a copy of the fixtures to break
  rm -rf "${T:?}/$1"; cp -R "$FIX" "$T/$1"; echo "$T/$1"
}

echo "== within / beyond the SLA targets"
expect "up-to-date pin -> 0, current" 0 "$FIX" 159.0.8154.59 2026-12-09T00:00:00Z \
  'r["status"]' current 'r["counts"]["total"]' 0 'r["skew_class"]' none 'r["latest_stable"]' 159.0.8154.59
expect "Critical fix missing for more than 48 h -> 1" 1 "$FIX" 158.0.8127.91 2026-12-04T00:00:00Z \
  'r["status"]' breached 'r["skew_class"]' critical 'r["breached_classes"]' "['critical']" \
  'r["counts"]["Critical"]' 2 'r["counts"]["High"]' 2 'r["counts"]["overdue"]' 2 \
  'r["missing_fixes"][0]["fixed_in"]' 158.0.8127.107 'r["earliest_deadline"]' 2026-12-03T20:13:50Z
expect "fix exploited in the wild missing for more than 24 h -> 1, 24 h class" 1 "$FIX" 157.0.8103.38 2026-11-10T22:00:00Z \
  'r["skew_class"]' exploited 'r["breached_classes"]' "['exploited']" 'r["counts"]["in_the_wild"]' 1 \
  '[f["cve"] for f in r["missing_fixes"] if f["in_the_wild"]]' "['CVE-2026-125350']" \
  '[f["deadline"] for f in r["missing_fixes"] if f["in_the_wild"]]' "['2026-11-10T20:52:57Z']"
expect "fixes newer than their deadline -> 0, pending with deadlines" 0 "$FIX" 158.0.8127.91 2026-12-02T00:00:00Z \
  'r["status"]' pending 'r["skew_class"]' critical 'r["counts"]["total"]' 6 'r["counts"]["overdue"]' 0 \
  'r["earliest_deadline"]' 2026-12-03T20:13:50Z \
  'sorted({(f["class"], f["deadline"]) for f in r["missing_fixes"]})' \
  "[('critical', '2026-12-03T20:13:50Z'), ('security', '2026-12-04T20:13:50Z')]"
expect "new milestone inside 7 days -> 0, pending" 0 "$FIX" 158.0.8127.108 2026-12-09T00:00:00Z \
  'r["status"]' pending 'r["skew_class"]' milestone 'r["milestone"]["deadline"]' 2026-12-15T20:08:25Z \
  'len(r["pending_security_notes"])' 1
expect "new milestone older than 7 days -> 1" 1 "$FIX" 158.0.8127.108 2026-12-16T00:00:00Z \
  'r["breached_classes"]' "['milestone']" 'r["milestones_behind"]' 1
expect "early-stable rollout alone does not start the milestone clock" 0 "$FIX" 158.0.8127.108 2026-12-04T00:00:00Z \
  'r["status"]' current 'r["milestone"]' None 'len(r["warnings"])' 1
expect "milestone jump 157 -> 159: 2 behind, fixes of both milestones" 1 "$FIX" 157.0.8103.79 2026-12-09T00:00:00Z \
  'r["milestones_behind"]' 2 'r["milestone"]["milestone"]' 158 'r["counts"]["Critical"]' 4 \
  '"CVE-2026-126885" in [f["cve"] for f in r["missing_fixes"]]' False

echo "== version comparison"
cmp_is() { [[ "$(python3 -I "$TOOL" compare "$1" "$2")" == "$3" ]]; }
check "158.0.8127.91 < 158.0.8127.100 (numeric, not text)" cmp_is 158.0.8127.91 158.0.8127.100 -1
check "158.0.8127.9 < 158.0.8127.10"                      cmp_is 158.0.8127.9 158.0.8127.10 -1
check "159.0.8154.13 > 158.0.8127.109 (milestone jump)"    cmp_is 159.0.8154.13 158.0.8127.109 1
check "equal versions"                                     cmp_is 158.0.8127.91 158.0.8127.91 0
check "not a version -> exit 2" bash -c 'python3 -I "$1" compare 158.0.8127 158.0.8127.1 >/dev/null 2>&1; [[ $? == 2 ]]' _ "$TOOL"
expect "pin .100 still lacks the fixes of .107" 1 "$FIX" 158.0.8127.100 2026-12-04T00:00:00Z 'r["counts"]["Critical"]' 2
expect "pin .108 (second of '.107/.108') has them" 0 "$FIX" 158.0.8127.108 2026-12-04T00:00:00Z 'r["counts"]["total"]' 0

echo "== fail closed: cannot determine -> 2"
d="$(variant unreachable)"; rm "$d/feed-1.xml"
expect "blog feed unreachable" 2 "$d" 158.0.8127.91 2026-12-04T00:00:00Z 'r["status"]' unknown
d="$(variant vh-unreachable)"; rm "$d/releases-1.json"
expect "VersionHistory unreachable" 2 "$d" 158.0.8127.91 2026-12-04T00:00:00Z 'r["status"]' unknown
d="$(variant malformed)"; printf '{"versions": [' > "$d/versions-1.json"
expect "malformed JSON" 2 "$d" 158.0.8127.91 2026-12-04T00:00:00Z '"malformed JSON" in r["errors"][0]' True
d="$(variant schema)"; sed 's/"versions"/"items"/' "$FIX/versions-1.json" > "$d/versions-1.json"
expect "VersionHistory schema change" 2 "$d" 158.0.8127.91 2026-12-04T00:00:00Z '"schema changed" in r["errors"][0]' True
d="$(variant releases-schema)"; sed 's/"startTime"/"start"/' "$FIX/releases-1.json" > "$d/releases-1.json"
expect "releases schema change" 2 "$d" 158.0.8127.91 2026-12-04T00:00:00Z '"schema changed" in r["errors"][0]' True
d="$(variant empty-feed)"
printf '<?xml version="1.0" encoding="UTF-8"?>\n<feed xmlns="http://www.w3.org/2005/Atom"><title>Google Chrome Releases</title></feed>\n' > "$d/feed-1.xml"
expect "empty feed" 2 "$d" 158.0.8127.91 2026-12-04T00:00:00Z '"empty feed" in r["errors"][0]' True
d="$(variant retitled)"; sed 's/Stable Channel Update for Desktop/Desktop release/' "$FIX/feed-1.xml" > "$d/feed-1.xml"
expect "feed schema change (no desktop posts)" 2 "$d" 158.0.8127.91 2026-12-04T00:00:00Z '"schema changed" in r["errors"][0]' True
d="$(variant cve-format)"; sed 's/CVE-2026-141/CVE_2026_141/g' "$FIX/feed-1.xml" > "$d/feed-1.xml"
expect "post declares fixes but lists none readable" 2 "$d" 158.0.8127.91 2026-12-04T00:00:00Z 'r["status"]' unknown
d="$(variant not-xml)"; printf '<html><body>Service Unavailable</body></html>' > "$d/feed-1.xml"
expect "feed answers HTML instead of Atom" 2 "$d" 158.0.8127.91 2026-12-04T00:00:00Z 'r["status"]' unknown
d="$(variant entity)"; { echo '<?xml version="1.0"?><!DOCTYPE f [<!ENTITY a "aaaa">]>'; tail -n +2 "$FIX/feed-1.xml"; } > "$d/feed-1.xml"
expect "XML with DOCTYPE/ENTITY refused" 2 "$d" 158.0.8127.91 2026-12-04T00:00:00Z 'r["status"]' unknown
expect "pin older than page 1, next page unreachable" 2 "$FIX" 156.0.8078.80 2026-12-09T00:00:00Z '"feed-2.xml" in r["errors"][0]' True
d="$(variant short-feed)"; cp "$T/empty-feed/feed-1.xml" "$d/feed-2.xml"
expect "feed does not reach back to the pin" 2 "$d" 156.0.8078.80 2026-12-09T00:00:00Z '"does not reach back" in r["errors"][0]' True
expect "not a version as pin" 2 "$FIX" 158.0.8127 2026-12-04T00:00:00Z 'r["status"]' unknown
check "bad arguments -> exit 2" bash -c 'python3 -I "$1" status >/dev/null 2>&1; [[ $? == 2 ]]' _ "$TOOL"

echo "== wrapper and rendering"
printf 'CHROMIUM_VERSION=158.0.8127.91\nENGINE_TAG=engine-158.0.8127.91-x\n' > "$T/engine.lock"
out="$("$CHECK" --lock "$T/engine.lock" --fixtures "$FIX" --now 2026-12-04T00:00:00Z --out "$T/r.json")"; rc=$?
check "wrapper propagates exit 1"          [ "$rc" = 1 ]
check "wrapper prints a summary"           grep -q '^Chromium security: BREACHED (exit 1)' <<< "$out"
check "wrapper writes the JSON (--out)"    [ "$(field "$T/r.json" 'r["exit_code"]')" = 1 ]
"$CHECK" --lock "$T/engine.lock" --fixtures "$T/unreachable" --now 2026-12-04T00:00:00Z > /dev/null 2>&1; rc=$?
check "wrapper propagates exit 2"          [ "$rc" = 2 ]
"$CHECK" --lock "$T/engine.lock" --fixtures "$FIX" --now 2026-12-02T00:00:00Z > /dev/null 2>&1; rc=$?
check "wrapper propagates exit 0"          [ "$rc" = 0 ]
printf 'CHROMIUM_VERSION=$(touch %s/pwned)\n' "$T" > "$T/bad.lock"
"$CHECK" --lock "$T/bad.lock" --fixtures "$FIX" > /dev/null 2>&1; rc=$?
check "bad pin in the lock -> 2, never sourced" bash -c '[[ $1 == 2 && ! -e $2 ]]' _ "$rc" "$T/pwned"
md="$(python3 -I "$TOOL" render --markdown "$T/r.json")"
check "issue body names the CVEs and links the official post" \
  bash -c 'grep -q "CVE-2026-141751" <<< "$1" && grep -q "https://chromereleases.googleblog.com/2026/12/stable-channel-update-for-desktop.html" <<< "$1"' _ "$md"
check "issue body carries no vulnerability details" bash -c '! grep -qiE "use after free|buffer overflow|reported by|issues.chromium.org" <<< "$1"' _ "$md"

echo
echo "chromium-security: $pass passed, $fail failed"
[[ $fail == 0 ]]
