#!/usr/bin/env bash
# Tests of the performance gate's tools: the budget manifest checker
# (sydora/tools/perf_budgets.py) and the benchmark comparison
# (sydora/dev/perf-compare.py), with good and broken inputs.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0 fail=0
check() {  # check <name> <expected exit> <command…>
  local name="$1" expected="$2"; shift 2
  "$@" >"$WORK/out" 2>&1; local got=$?
  if [[ "$got" == "$expected" ]]; then pass=$((pass + 1)); echo "ok   $name"
  else fail=$((fail + 1)); echo "FAIL $name (exit $got, expected $expected)"; sed 's/^/     /' "$WORK/out"; fi
}
budgets="$ROOT/sydora/perf/budgets.json"
tool=(python3 -I "$ROOT/sydora/tools/perf_budgets.py")
mutate() {  # mutate <name> <python expression on m>
  python3 -I -c "import json,sys; m=json.load(open(sys.argv[1])); $2; json.dump(m, open(sys.argv[2],'w'))" "$budgets" "$WORK/$1.json"
}

check "the repository's manifest passes" 0 "${tool[@]}" "$budgets"
mutate no-cancel 'del m["integrations"][0]["cancellation"]'
check "an integration without 'cancellation' fails" 1 "${tool[@]}" "$WORK/no-cancel.json"
mutate unknown-metric 'm["integrations"][0]["budgets"]["made_up"]={"target":1,"unit":"x","status":"hypothesis","evidence":"e"}'
check "an undefined metric fails" 1 "${tool[@]}" "$WORK/unknown-metric.json"
mutate measured-no-value 'm["integrations"][0]["budgets"]["timers_when_dormant"].pop("value")'
check "a measured budget without a value fails" 1 "${tool[@]}" "$WORK/measured-no-value.json"
mutate over 'm["integrations"][0]["budgets"]["max_concurrent_requests"]["value"]=9'
check "a measured value over its target fails (must be marked exceeded)" 1 "${tool[@]}" "$WORK/over.json"
mutate exceeded 'b=m["integrations"][0]["budgets"]["max_concurrent_requests"]; b["value"]=9; b["status"]="exceeded"'
check "an exceeded budget declared as such passes" 0 "${tool[@]}" "$WORK/exceeded.json"
mutate state 'm["integrations"][0]["lifecycle"].append("sleeping")'
check "an unknown lifecycle state fails" 1 "${tool[@]}" "$WORK/state.json"
mutate source 'm["integrations"][0]["sources"].append("App/Nope.swift")'
check "a missing source file fails" 1 "${tool[@]}" "$WORK/source.json"
mutate dup 'm["integrations"].append(dict(m["integrations"][0]))'
check "a duplicate id fails" 1 "${tool[@]}" "$WORK/dup.json"

cmp=(python3 -I "$ROOT/sydora/dev/perf-compare.py")
samples() { for v in "${@:2}"; do echo "{\"metric\":\"$1\",\"value\":$v}"; done; }
samples ram 100 101 102 > "$WORK/base.jsonl"
samples ram 100 102 101 > "$WORK/same.jsonl"
check "same numbers: no regression" 0 "${cmp[@]}" "$WORK/base.jsonl" "$WORK/same.jsonl"
samples ram 110 111 109 > "$WORK/worse.jsonl"
check "+9 % beyond the spread: regression" 1 "${cmp[@]}" "$WORK/base.jsonl" "$WORK/worse.jsonl"
samples ram 100 120 140 > "$WORK/noisy.jsonl"
samples ram 125 126 127 > "$WORK/noisy-c.jsonl"
check "+4.8 % within a noisy base: not a regression" 0 "${cmp[@]}" "$WORK/noisy.jsonl" "$WORK/noisy-c.jsonl"
samples ram 90 91 92 > "$WORK/better.jsonl"
check "lower memory: improvement" 0 "${cmp[@]}" "$WORK/base.jsonl" "$WORK/better.jsonl"
{ samples ram 100 101 102; echo '{"metric":"fps","value":60,"better":"higher"}'; } > "$WORK/b2.jsonl"
{ samples ram 100 101 102; echo '{"metric":"fps","value":50,"better":"higher"}'; } > "$WORK/c2.jsonl"
check "higher-is-better metric dropping 17 %: regression" 1 "${cmp[@]}" "$WORK/b2.jsonl" "$WORK/c2.jsonl"
samples other 1 > "$WORK/missing.jsonl"
check "a base metric missing from the candidate fails" 1 "${cmp[@]}" "$WORK/base.jsonl" "$WORK/missing.jsonl"

echo "perf-budgets: $pass passed, $fail failed"
[[ "$fail" == 0 ]]
