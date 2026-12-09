#!/usr/bin/env bash
# Tests sydora/tools/security_standard.py: the real tree passes, and each
# way of breaking the standard fails it. Works on copies in a temp folder.
#   sydora/tests/security-standard.test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TOOL="$ROOT/sydora/tools/security_standard.py"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0

# A minimal copy of what the rules read.
fresh() {
  local dir="$TMP/root"
  rm -rf "$dir"
  mkdir -p "$dir"
  (cd "$ROOT" && tar cf - sydora/security/STANDARD.md sydora/security/THREAT-MODEL.md sydora/security/controls.json \
    sydora/security/chromium-exceptions.json sydora/security/extension-permissions.json sydora/brand.env \
    App/Sources App/Resources/BuiltinExtensions/openarch/manifest.json) | tar xf - -C "$dir"
  # And every file a control names as its verifier.
  python3 -I - "$ROOT" "$dir" <<'PY'
import json, os, shutil, sys
root, dest = sys.argv[1], sys.argv[2]
for control in json.load(open(os.path.join(root, "sydora/security/controls.json")))["controls"]:
    for verifier in control["verifiers"]:
        if verifier["kind"] == "test":
            source, target = os.path.join(root, verifier["path"]), os.path.join(dest, verifier["path"])
            os.makedirs(os.path.dirname(target), exist_ok=True)
            if os.path.exists(source) and not os.path.exists(target):
                shutil.copy(source, target)
PY
  echo "$dir"
}

expect() {  # expect <name> <exit code> <grep pattern|-> ; runs on $R
  local name="$1" want="$2" pattern="$3" out code
  out="$(python3 -I "$TOOL" --root "$R" 2>&1)" && code=0 || code=$?
  if [[ "$code" == "$want" && ( "$pattern" == "-" || "$out" == *"$pattern"* ) ]]; then
    echo "ok   $name"; pass=$((pass + 1))
  else
    echo "FAIL $name (exit $code, want $want; pattern: $pattern)"; echo "$out" | sed 's/^/     /'; fail=$((fail + 1))
  fi
}

R="$(fresh)"; expect "the tree as it is passes" 0 "0 failure(s)"

R="$(fresh)"; sed -i.bak 's/settings.extraSwitches += \["restore-last-session"\]/settings.extraSwitches += ["restore-last-session", "enable-unsafe-swiftshader"]/' "$R/App/Sources/OpenArch/main.swift"
expect "an unregistered Chromium switch fails" 1 "enable-unsafe-swiftshader"

R="$(fresh)"; sed -i.bak 's/settings.extraSwitches += \["no-first-run", "no-default-browser-check"\]/settings.extraSwitches += ["no-first-run"]/' "$R/App/Sources/OpenArch/main.swift"
expect "a registered switch that is gone fails" 1 "no longer sets it"

M=App/Sources/OpenArch/main.swift
R="$(fresh)"; echo 'settings.extraSwitches += ["log-net-log=" + arguments[0], "enable-unsafe-swiftshader"]' >> "$R/$M"
expect "a switch after a subscript in the same list is seen" 1 "enable-unsafe-swiftshader"

R="$(fresh)"; echo 'settings.extraSwitches.append("enable-unsafe-swiftshader")' >> "$R/$M"
expect "a switch added with append() fails" 1 "not a literal list"

R="$(fresh)"; echo 'settings.extraSwitches.insert("enable-unsafe-swiftshader", at: 0)' >> "$R/$M"
expect "a switch added with insert() fails" 1 "not a literal list"

R="$(fresh)"; printf 'let more = ["enable-unsafe-swiftshader"]\nsettings.extraSwitches += more\n' >> "$R/$M"
expect "switches added from a variable fail" 1 "not a literal list"

R="$(fresh)"; echo 'settings.extraSwitches = loadSwitches()' >> "$R/$M"
expect "switches assigned from a call fail" 1 "not a literal list"

R="$(fresh)"; echo 'settings.extraSwitches += ["no-first-run", flag]' >> "$R/$M"
expect "a list element that is not a string literal fails" 1 "not a string literal"

R="$(fresh)"; echo 'func f(_ s: OACEngineSettings) { s.extraSwitches += ["no-first-run"] }' > "$R/App/Sources/OpenArch/Evil.swift"
expect "switches set outside main.swift fail" 1 "outside main.swift"

R="$(fresh)"; echo '// settings.extraSwitches.append("x") would not be read' >> "$R/$M"
expect "a comment about extraSwitches passes" 0 "0 failure(s)"

R="$(fresh)"; echo 'let s = ["no-sandbox"]' >> "$R/App/Sources/OpenArch/main.swift"
expect "a sandbox-disabling switch fails" 1 "'no-sandbox'"

R="$(fresh)"; echo 'let flag = "--ignore-certificate-errors"' > "$R/App/Sources/OpenArch/Evil.swift"
expect "a certificate bypass anywhere in the sources fails" 1 "ignore-certificate-errors"

R="$(fresh)"; echo '// we never pass --no-sandbox' >> "$R/App/Sources/OpenArch/main.swift"
expect "a comment naming a forbidden switch passes" 0 "0 failure(s)"

R="$(fresh)"; python3 -I - "$R/App/Resources/BuiltinExtensions/openarch/manifest.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p)); m["permissions"].append("cookies"); json.dump(m, open(p, "w"))
PY
expect "an unjustified extension permission fails" 1 "'cookies'"

R="$(fresh)"; python3 -I - "$R/App/Resources/BuiltinExtensions/openarch/manifest.json" <<'PY'
import json, sys
p = sys.argv[1]; m = json.load(open(p)); m["content_scripts"].append({"matches": ["<all_urls>"], "js": ["new.js"], "world": "MAIN"}); json.dump(m, open(p, "w"))
PY
expect "an unjustified content script fails" 1 "new.js"

R="$(fresh)"; echo 'let mcp = "npx -y some-tool@latest"' >> "$R/App/Sources/OpenArch/main.swift" # pin-check: allow (negative-test fixture)
expect "an @latest dependency fails" 1 "@latest"

R="$(fresh)"; sed -i.bak 's/SEC-AI-6/SEC-AI-X/g' "$R/sydora/security/STANDARD.md"
expect "a control missing from STANDARD.md fails" 1 "SEC-AI-6 is in controls.json but not in STANDARD.md"

R="$(fresh)"; printf '\n### T-NEWTHREAT — something new\n' >> "$R/sydora/security/THREAT-MODEL.md"
expect "a threat without a control fails" 1 "T-NEWTHREAT has no control"

R="$(fresh)"; rm "$R/sydora/dev/launch-guard-e2e.sh" 2>/dev/null || true; rm -f "$R/sydora/security/Tests/SydoraSecurityTests/AgentPolicyTests.swift"
expect "a verifier that does not exist fails" 1 "does not exist"

R="$(fresh)"; python3 -I - "$R/sydora/security/controls.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
for c in d["controls"]:
    if c["id"] == "SEC-NAV-1": c.pop("gap")
json.dump(d, open(p, "w"))
PY
expect "a control that is not enforced must name its gap" 1 "SEC-NAV-1: status inherited needs a gap"

R="$(fresh)"; python3 -I - "$R/sydora/security/controls.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
for c in d["controls"]:
    if c["id"] == "SEC-TEL-1": c["verifiers"] = []
json.dump(d, open(p, "w"))
PY
expect "an enforced control without a verifier fails" 1 "SEC-TEL-1: status enforced needs at least one verifier"

R="$(fresh)"; sed -i.bak 's#<key>SydoraFeatureSwitchesURL</key><string>off</string>#<key>SydoraFeatureSwitchesURL</key><string>https://example.com/switches.json</string>#' "$R/sydora/brand.env"
expect "remote feature switches on fails" 1 "telemetry-off"

R="$(fresh)"; echo '{' > "$R/sydora/security/controls.json"
expect "a broken registry exits 2" 2 "cannot read the registry"

echo "security-standard: $pass passed, $fail failed"
[[ $fail == 0 ]]
