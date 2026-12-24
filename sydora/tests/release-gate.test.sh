#!/usr/bin/env bash
# Tests for the security release gate (RF-006): check-actions.sh,
# check-dependency-pins.sh, check-entitlements.sh, sbom.sh, and update.sh's
# refusals end to end (verify / install with a stubbed `gh`). No network, no
# real release key (a throwaway one is made here), nothing outside a temp
# folder: HOME points into it, the "installed" app is a fixture.
# Runs on macOS's bash 3.2 and in CI (Linux skips the codesign parts).
#
#   sydora/tests/release-gate.test.sh
# shellcheck disable=SC2016  # fixture text is single-quoted on purpose
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/../scripts"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
L=latest   # spelled out only at run time, so the repository scan stays clean

expect() {  # <ok|fail|usage|refused> <name> <command...>
  local want="$1" name="$2"; shift 2
  local out rc; out="$("$@" 2>&1)"; rc=$?
  if { [[ $want == ok && $rc == 0 ]]; } ||
     { [[ $want == fail && $rc == 1 && "$out" == *FAIL* ]]; } ||
     { [[ $want == usage && $rc == 2 ]]; } ||
     { [[ $want == refused && $rc != 0 && ( "$out" == *REFUSED* || "$out" == *update:* || "$out" == *sbom:* ) ]]; }; then
    pass=$((pass + 1)); printf 'ok    %s\n' "$name"
  else
    fail=$((fail + 1)); printf 'FAIL  %s (want %s, rc=%s)\n%s\n' "$name" "$want" "$rc" "$out"
  fi
}

# ---------------------------------------------------------------------------
echo "== check-actions"
W="$T/wf"; mkdir -p "$W"
SHA=0123456789abcdef0123456789abcdef01234567
wf() {  # <name> <body>
  printf '%s\n' "$2" > "$W/$1.yml"
}
wf pinned "name: x
on: [push]
permissions:
  contents: read
jobs:
  a:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@$SHA # v4.4.0
      - uses: \"someone/action@$SHA\"
      - uses: ./local/action
      - uses: docker://alpine@sha256:${SHA}000000000000000000000000
      # a comment about pull_request_target is fine"
wf unpinned-third "permissions: {}
jobs: {a: {steps: [{uses: x}]}}
steps:
  - uses: someone/action@v1"
wf unpinned-github "permissions:
  contents: read
steps:
  - uses: actions/checkout@v4"
wf short-sha "permissions: read-all
steps:
  - uses: someone/action@0123456"
wf branch "permissions: read-all
steps:
  - uses: someone/action@main"
wf reusable "permissions: read-all
jobs:
  a:
    uses: someone/repo/.github/workflows/x.yml@v2"
wf prt "on:
  pull_request_target:
permissions:
  contents: read"
wf prt-list "on: [push, pull_request_target]
permissions:
  contents: read"
wf noperm "on: [push]
jobs:
  a:
    permissions:
      contents: read
    runs-on: ubuntu-latest"
wf writeall "on: [push]
permissions: write-all"
wf docker "permissions: read-all
steps:
  - uses: docker://alpine:3.20"
expect ok    "all remote actions pinned to SHAs, local and digest-pinned docker"  "$S/check-actions.sh" "$W/pinned.yml"
expect fail  "third-party action on a tag"                   "$S/check-actions.sh" "$W/unpinned-third.yml"
expect fail  "GitHub's own action on a tag (actions/*)"      "$S/check-actions.sh" "$W/unpinned-github.yml"
expect fail  "abbreviated SHA"                               "$S/check-actions.sh" "$W/short-sha.yml"
expect fail  "branch ref"                                    "$S/check-actions.sh" "$W/branch.yml"
expect fail  "reusable workflow on a tag"                    "$S/check-actions.sh" "$W/reusable.yml"
expect fail  "pull_request_target trigger"                   "$S/check-actions.sh" "$W/prt.yml"
expect fail  "pull_request_target in a trigger list"         "$S/check-actions.sh" "$W/prt-list.yml"
expect fail  "no top-level permissions (job-level only)"     "$S/check-actions.sh" "$W/noperm.yml"
expect fail  "permissions: write-all"                        "$S/check-actions.sh" "$W/writeall.yml"
expect fail  "docker image without digest"                   "$S/check-actions.sh" "$W/docker.yml"
expect usage "missing workflow file"                         "$S/check-actions.sh" "$W/none.yml"
expect ok    "the security workflow passes its own check"    "$S/check-actions.sh" "$HERE/../../.github/workflows/sydora-security.yml"

# ---------------------------------------------------------------------------
echo "== check-gitleaks-ignore"
G="$T/gl"; mkdir -p "$G/repo"
git -C "$G/repo" init -q
git -C "$G/repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m root
mkdir -p "$G/repo/Old"; echo 'fixture' > "$G/repo/Old/File.swift"
git -C "$G/repo" add -A
git -C "$G/repo" -c user.name=t -c user.email=t@example.com commit -q -m add
C="$(git -C "$G/repo" rev-parse HEAD)"
git -C "$G/repo" mv Old New
git -C "$G/repo" -c user.name=t -c user.email=t@example.com commit -q -m rename
printf '# reviewed\n%s:Old/File.swift:generic-api-key:1\n' "$C" > "$G/ok.txt"
printf '%s:New/File.swift:generic-api-key:1\n' "$C" > "$G/renamed.txt"
printf 'not-a-fingerprint\n' > "$G/malformed.txt"
printf '%s:Old/File.swift:generic-api-key:1\n' "0123456789abcdef0123456789abcdef01234567" > "$G/unknown.txt"
GI="$S/check-gitleaks-ignore.sh"
expect ok    "a fingerprint with the path the file had in its commit"  "$GI" --repo "$G/repo" "$G/ok.txt"
expect fail  "a fingerprint renamed after its commit"                   "$GI" --repo "$G/repo" "$G/renamed.txt"
expect fail  "a malformed fingerprint"                                  "$GI" --repo "$G/repo" "$G/malformed.txt"
expect fail  "a fingerprint naming a commit that is not in history"    "$GI" --repo "$G/repo" "$G/unknown.txt"
git clone -q --depth 1 "file://$G/repo" "$G/shallow" 2>/dev/null
expect usage "a shallow clone cannot decide"                           "$GI" --repo "$G/shallow" "$G/ok.txt"
expect usage "a missing ignore file"                                   "$GI" --repo "$G/repo" "$G/none.txt"

echo "== check-dependency-pins"
pins() {  # <case> <file> <content>: a fresh tree with one file
  rm -rf "$T/pins/$1"; mkdir -p "$T/pins/$1/$(dirname "$2")"; printf '%s\n' "$3" > "$T/pins/$1/$2"
}
P="$S/check-dependency-pins.sh"
pins tag App/a.swift "let c = \"npx -y chrome-devtools-mcp@$L --port 1\""
expect fail "@$L in app code"                      "$P" "$T/pins/tag"
pins json App/a.swift "{\"command\":\"npx\",\"args\":[\"-y\",\"tool@$L\"]}"
expect fail "@$L inside a JSON args array"          "$P" "$T/pins/json"
pins goinst sydora/x.sh "go install example.com/tool@$L"
expect fail "go install @$L"                         "$P" "$T/pins/goinst"
pins range sydora/x.sh 'npx --yes wrangler@3 deploy'
expect fail "npx with a major-version range"        "$P" "$T/pins/range"
pins bare sydora/x.sh 'npx -y some-tool --flag'
expect fail "npx without a version"                 "$P" "$T/pins/bare"
pins scoped sydora/x.sh 'bunx @scope/tool@2.1'
expect fail "bunx scoped package with a partial version" "$P" "$T/pins/scoped"
pins exact sydora/x.sh 'npx -y chrome-devtools-mcp@1.14.0 --port 1; pnpm dlx @scope/tool@2.1.0'
expect ok   "npx and pnpm dlx with exact versions"  "$P" "$T/pins/exact"
pins prose App/a.swift '/// where claude and npx (for the MCP server) usually live'
expect ok   "npx mentioned in prose"                "$P" "$T/pins/prose"
pins pipe sydora/x.sh 'curl -fsSL https://example.com/install.sh | sh'
expect fail "curl piped into sh"                    "$P" "$T/pins/pipe"
pins pipe2 sydora/x.sh 'curl -s https://example.com/x | sudo bash -s -- --yes'
expect fail "curl piped into sudo bash -s"          "$P" "$T/pins/pipe2"
pins subst sydora/x.sh 'bash -c "$(curl -fsSL https://example.com/install.sh)"'
expect fail "bash -c \"\$(curl …)\""                "$P" "$T/pins/subst"
pins procsub sydora/x.sh 'bash <(wget -qO- https://example.com/i.sh)'
expect fail "bash <(wget …)"                        "$P" "$T/pins/procsub"
pins data sydora/x.sh 'curl -s http://127.0.0.1:9222/json | python3 -I -c "import json,sys; print(1)"'
expect ok   "download piped as data into python -c" "$P" "$T/pins/data"
pins pip sydora/x.sh 'pip3 install requests'
expect fail "pip install without =="                "$P" "$T/pins/pip"
pins pipok sydora/x.sh 'pip install requests==2.32.3; pip install --require-hashes -r requirements.lock'
expect ok   "pip install pinned / with hashes"      "$P" "$T/pins/pipok"
pins cargo sydora/x.sh 'cargo install cargo-audit'
expect fail "cargo install without --locked"        "$P" "$T/pins/cargo"
pins gem sydora/x.sh 'gem install fastlane'
expect fail "gem install without --version"         "$P" "$T/pins/gem"
pins swift Pkg/Package.swift '    .package(url: "https://github.com/example/lib", from: "1.0.0"),'
expect fail "Package.swift with remote packages, no Package.resolved" "$P" "$T/pins/swift"
printf '{}\n' > "$T/pins/swift/Pkg/Package.resolved"
expect ok   "… with Package.resolved"               "$P" "$T/pins/swift"
pins swiftlocal Pkg/Package.swift '    .package(path: "../Shared"),'
expect ok   "Package.swift with local packages only" "$P" "$T/pins/swiftlocal"
pins xcode A.xcodeproj/project.pbxproj '/* XCRemoteSwiftPackageReference "lib" */'
expect fail "Xcode project with remote packages, no Package.resolved" "$P" "$T/pins/xcode"
pins cargo2 sydora/privacy/Cargo.toml '[package]
name = "x"'
expect fail "Cargo.toml without Cargo.lock"         "$P" "$T/pins/cargo2"
printf '# lock\n' > "$T/pins/cargo2/Cargo.lock"
expect ok   "… with Cargo.lock in a workspace parent" "$P" "$T/pins/cargo2"
pins npm tools/package.json '{"devDependencies": {"left-pad": "^1.0.0"}}'
expect fail "package.json dependencies without a lockfile" "$P" "$T/pins/npm"
printf '{}\n' > "$T/pins/npm/tools/package-lock.json"
expect ok   "… with package-lock.json"              "$P" "$T/pins/npm"
pins npm0 tools/package.json '{"name": "x", "scripts": {"test": "node --test"}}'
expect ok   "package.json without dependencies"     "$P" "$T/pins/npm0"
pins req tools/requirements.txt 'requests>=2
idna==3.7'
expect fail "requirements.txt with a range"         "$P" "$T/pins/req"
pins docker Dockerfile 'FROM alpine:3.20'
expect fail "Dockerfile FROM without a digest"      "$P" "$T/pins/docker"
pins allow sydora/x.sh "npx -y tool@$L   # pin-check: allow fixture for a test"
expect ok   "explicit pin-check: allow"             "$P" "$T/pins/allow"
pins docs sydora/docs/x.md "Run npx -y tool@$L"
expect ok   "Markdown is documentation"             "$P" "$T/pins/docs"
pins upstream website/index.html "<pre>npx -y tool@$L</pre>"
expect ok   "upstream-only path skipped by default" "$P" "$T/pins/upstream"
expect fail "… but not with --all"                  "$P" --all "$T/pins/upstream"
pins wfscope .github/workflows/sydora-x.yml "run: npx -y tool@$L"
expect fail "Sydora workflows are in scope"         "$P" "$T/pins/wfscope"
expect usage "unknown option"                       "$P" --bogus

# ---------------------------------------------------------------------------
echo "== check-entitlements"
E="$S/check-entitlements.sh"
ent() {  # <file> <key>... (each true; "key=false" for false)
  local f="$1" k; shift
  { echo '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict>'
    for k in "$@"; do
      if [[ "$k" == *=false ]]; then printf '<key>%s</key><false/>\n' "${k%=false}"; else printf '<key>%s</key><true/>\n' "$k"; fi
    done
    echo '</dict></plist>'; } > "$f"
}
printf '# nothing allowed\n' > "$T/allow-none.txt"
printf '%s\n' 'com.apple.security.cs.allow-jit | */Helper.entitlements | V8 JIT (test)' \
  'com.apple.security.get-task-allow | */Debug.entitlements | test fixture only' > "$T/allow.txt"
printf '%s\n' 'com.apple.security.cs.allow-jit | */Helper.entitlements |' > "$T/allow-nowhy.txt"
ent "$T/Debug.entitlements" com.apple.security.get-task-allow
ent "$T/Helper.entitlements" com.apple.security.cs.allow-jit com.apple.security.network.client
ent "$T/Dyld.entitlements" com.apple.security.cs.allow-dyld-environment-variables
ent "$T/Lib.entitlements" com.apple.security.cs.disable-library-validation
ent "$T/Mem.entitlements" com.apple.security.cs.allow-unsigned-executable-memory
ent "$T/Private.entitlements" com.apple.private.security.no-sandbox
ent "$T/Off.entitlements" com.apple.security.get-task-allow=false com.apple.security.device.camera
expect fail  "get-task-allow without allowlist"           "$E" --allowlist "$T/allow-none.txt" "$T/Debug.entitlements"
expect ok    "get-task-allow allowed for that file only"  "$E" --allowlist "$T/allow.txt" "$T/Debug.entitlements"
expect fail  "allow-jit not allowlisted"                  "$E" --allowlist "$T/allow-none.txt" "$T/Helper.entitlements"
expect ok    "allow-jit allowlisted with a reason"        "$E" --allowlist "$T/allow.txt" "$T/Helper.entitlements"
expect fail  "allow-jit allowed for another subject only" "$E" --allowlist "$T/allow.txt" "$T/Mem.entitlements"
expect fail  "allow-dyld-environment-variables"           "$E" --allowlist "$T/allow.txt" "$T/Dyld.entitlements"
expect fail  "disable-library-validation"                 "$E" --allowlist "$T/allow.txt" "$T/Lib.entitlements"
expect fail  "allow-unsigned-executable-memory"           "$E" --allowlist "$T/allow.txt" "$T/Mem.entitlements"
expect fail  "com.apple.private.*"                        "$E" --allowlist "$T/allow.txt" "$T/Private.entitlements"
expect ok    "watched key set to false; ordinary keys"    "$E" --allowlist "$T/allow-none.txt" "$T/Off.entitlements"
expect usage "allowlist entry without a justification"    "$E" --allowlist "$T/allow-nowhy.txt" "$T/Helper.entitlements"
expect usage "no allowlist"                               "$E" --allowlist "$T/missing.txt" "$T/Helper.entitlements"
printf 'not a plist' > "$T/Broken.entitlements"
expect fail  "unreadable entitlements"                    "$E" --allowlist "$T/allow.txt" "$T/Broken.entitlements"
expect ok    "the repository's entitlements and allowlist" "$E"
if command -v codesign >/dev/null 2>&1; then
  sapp() {  # <app> [entitlements]: a tiny ad-hoc-signed bundle around /usr/bin/true
    mkdir -p "$1/Contents/MacOS"; cp /usr/bin/true "$1/Contents/MacOS/X"
    printf '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>com.example.sydora</string><key>CFBundleExecutable</key><string>X</string></dict></plist>' > "$1/Contents/Info.plist"
    if [[ -n "${2:-}" ]]; then codesign --force -s - --entitlements "$2" "$1" 2>/dev/null; else codesign --force -s - "$1" 2>/dev/null; fi
  }
  sapp "$T/dbg/Dev.app" "$T/Debug.entitlements"
  sapp "$T/clean/Clean.app"
  printf '%s\n' 'com.apple.security.get-task-allow | Dev.app | test fixture only' > "$T/allow-app.txt"
  expect fail "built app with get-task-allow (codesign)"     "$E" --allowlist "$T/allow-none.txt" "$T/dbg/Dev.app"
  expect ok   "built app, allowlisted by bundle subject"     "$E" --allowlist "$T/allow-app.txt" "$T/dbg/Dev.app"
  expect ok   "built app without entitlements"               "$E" --allowlist "$T/allow-none.txt" "$T/clean/Clean.app"
  mkdir -p "$T/clean/Clean.app/Contents/Helpers/Inner.app/Contents/MacOS"
  cp /usr/bin/true "$T/clean/Clean.app/Contents/Helpers/Inner.app/Contents/MacOS/Inner"
  codesign --remove-signature "$T/clean/Clean.app/Contents/Helpers/Inner.app/Contents/MacOS/Inner"
  expect fail "nested bundle that is not signed"             "$E" --allowlist "$T/allow-none.txt" "$T/clean/Clean.app"
else
  echo "skip  built-app entitlement tests (no codesign: not macOS)"
fi

# ---------------------------------------------------------------------------
echo "== sbom"
mkdir -p "$T/sbin"
printf '#!/usr/bin/env bash\necho "Version: 0.0.1"\n' > "$T/sbin/syft"                 # wrong version: must download
printf '#!/usr/bin/env bash\nwhile [[ $# -gt 0 ]]; do [[ $1 == -o ]] && { echo tampered > "$2"; shift; }; shift; done\n' > "$T/sbin/curl"
chmod +x "$T/sbin/syft" "$T/sbin/curl"
expect usage   "unknown SBOM format"                        "$S/sbom.sh" --format xml
expect refused "downloaded syft with the wrong SHA-256 never runs" env PATH="$T/sbin:$PATH" "$S/sbom.sh" --tools "$T/sbom-tools" --out "$T/sbom.json"
[[ ! -e "$T/sbom.json" ]] || { fail=$((fail + 1)); echo "FAIL  an SBOM was written by an unverified syft"; }
pinned="$(grep -cE '^[[:space:]]+(linux|darwin)_(amd64|arm64)\)[[:space:]]+echo [0-9a-f]{64} ;;$' "$S/sbom.sh")"
if [[ "$pinned" == 4 ]]; then pass=$((pass + 1)); echo "ok    syft pinned by SHA-256 for 4 platforms"
else fail=$((fail + 1)); echo "FAIL  syft pins: $pinned of 4"; fi

# ---------------------------------------------------------------------------
echo "== fetch-privacy-lists"
FPL="$S/fetch-privacy-lists.sh"
fpl() {  # <name> <want: ok|refused> <lock json> [expected stdout: folder|empty]
  local name="$1" want="$2" out rc
  printf '%s' "$3" > "$T/lists-lock.json"
  out="$(SYDORA_PRIVACY_LISTS_LOCK="$T/lists-lock.json" SYDORA_PRIVACY_LISTS_VENDOR="$T/lists-vendor" \
         SYDORA_LISTS_MIRROR=invalid.invalid/none "$FPL" 2>/dev/null)"; rc=$?
  if { [[ $want == ok && $rc == 0 && "$out" == "${4:-}" ]]; } || { [[ $want == refused && $rc != 0 && -z "$out" ]]; }; then
    pass=$((pass + 1)); printf 'ok    %s\n' "$name"
  else
    fail=$((fail + 1)); printf 'FAIL  %s (want %s, rc=%s, out=%s)\n' "$name" "$want" "$rc" "$out"
  fi
}
LIST_SHA="$(printf 'list' | shasum -a 256 | cut -d' ' -f1)"
ENTRY='{"id":"a","file":"a.txt","sequence":1,"sha256":"'"$LIST_SHA"'","bytes":4}'
fpl "no lists pinned: nothing, no error" ok '{"tag":"","lists":[]}' ""
fpl "lists without a tag" refused '{"tag":"","lists":['"$ENTRY"']}'
fpl "a tag that isn't privacy-lists-*" refused '{"tag":"engine-1","lists":['"$ENTRY"']}'
fpl "a file name with a path" refused '{"tag":"privacy-lists-1","lists":[{"id":"a","file":"../a.txt","sequence":1,"sha256":"'"$LIST_SHA"'","bytes":4}]}'
fpl "a list over 16 MiB" refused '{"tag":"privacy-lists-1","lists":[{"id":"a","file":"a.txt","sequence":1,"sha256":"'"$LIST_SHA"'","bytes":20000000}]}'
mkdir -p "$T/lists-vendor/privacy-lists-1"
printf 'list' > "$T/lists-vendor/privacy-lists-1/a.txt"
fpl "a verified list already here: used, no download" ok '{"tag":"privacy-lists-1","lists":['"$ENTRY"']}' "$T/lists-vendor/privacy-lists-1"
printf 'lisT' > "$T/lists-vendor/privacy-lists-1/a.txt"
fpl "a tampered list is never used" refused '{"tag":"privacy-lists-1","lists":['"$ENTRY"']}'

echo "== update.sh end to end (verify / install refusals)"
# shellcheck source=../identity.env
source "$HERE/../identity.env"
if ! command -v codesign >/dev/null 2>&1 || [[ ! -x /usr/libexec/PlistBuddy ]]; then
  echo "skip  update.sh tests (no codesign/PlistBuddy: not macOS)"
elif [[ -n "$TEAM_ID" ]]; then
  echo "skip  update.sh tests (TEAM_ID is set: the fixtures are ad-hoc signed)"
else
  U="$HERE/../scripts/update.sh"
  mkdir -p "$T/home" "$T/ghbin"
  ssh-keygen -q -t ed25519 -N '' -C test-release -f "$T/rel"
  echo "$RELEASE_PRINCIPAL $(cat "$T/rel.pub")" > "$T/signers"
  app() {  # <dir/NAME.app> <build> <channel>
    local a="$1"; mkdir -p "$a/Contents/MacOS"; cp /usr/bin/true "$a/Contents/MacOS/$NAME"
    python3 -I -c 'import plistlib,sys
plistlib.dump({"CFBundleIdentifier": sys.argv[2], "CFBundleExecutable": sys.argv[3], "CFBundleVersion": sys.argv[4],
  "CFBundleShortVersionString": "1.2.3", "SydoraChannel": sys.argv[5]}, open(sys.argv[1] + "/Contents/Info.plist", "wb"))' \
      "$a" "$BUNDLE_ID" "$NAME" "$2" "$3"
    codesign --force -s - "$a" 2>/dev/null
  }
  release() {  # <dir> <build> <app channel> [manifest overrides as key=json…]
    local d="$1" b="$2" ch="$3"; shift 3
    mkdir -p "$d/src"; app "$d/src/$NAME.app" "$b" "$ch"
    (cd "$d/src" && ditto -c -k --keepParent "$NAME.app" "../$NAME-1.2.3.zip")
    python3 -I - "$d" "$NAME" "$BUNDLE_ID" "${DISTRIBUTION:-community}" "$REPOSITORY" "$b" "$@" <<'PY'
import hashlib, json, os, sys, time
d, name, bid, dist, repo, build = sys.argv[1:7]
z = os.path.join(d, name + "-1.2.3.zip"); data = open(z, "rb").read(); now = int(time.time())
m = {"product": name, "distribution": dist, "repository": repo, "bundleID": bid, "version": "1.2.3",
     "build": int(build), "channel": "stable", "issuedAt": now - 60, "expiresAt": now + 30 * 86400,
     "archive": name + "-1.2.3.zip", "sha256": hashlib.sha256(data).hexdigest(), "size": len(data)}
for kv in sys.argv[7:]:
    k, v = kv.split("=", 1); m[k] = json.loads(v)
json.dump(m, open(os.path.join(d, "manifest.json"), "w"), indent=2)
PY
    ssh-keygen -q -Y sign -f "$T/rel" -n sydora-release "$d/manifest.json"
  }
  # gh stub: "release download <tag> … --pattern p … --dir D" copies from $FAKE_RELEASES/<tag>.
  cat > "$T/ghbin/gh" <<'GH'
#!/usr/bin/env bash
[[ "$1 $2" == "release download" ]] || { echo "gh stub: unexpected $*" >&2; exit 1; }
tag="$3"; shift 3; dir=.; pats=()
while [[ $# -gt 0 ]]; do case "$1" in --pattern) pats+=("$2"); shift;; --dir) dir="$2"; shift;; esac; shift; done
for p in "${pats[@]}"; do cp "$FAKE_RELEASES/$tag/$p" "$dir/" || exit 1; done
GH
  chmod +x "$T/ghbin/gh"
  up() {  # update.sh with everything pointed into the temp folder
    env HOME="$T/home" PATH="$T/ghbin:$PATH" FAKE_RELEASES="$T/rel-store" SYDORA_ALLOWED_SIGNERS="$T/signers" \
      SYDORA_REVOKED_KEYS="$T/none.krl" SYDORA_APP="$T/installed/$NAME.app" bash "$U" "$@"
  }
  R="$T/rel-store/sydora-v1.2.3"
  release "$R" 120 stable
  expect ok      "verify: signed stable release"                   up verify "$R"
  cp -R "$R" "$T/r-zip"; printf 'x' >> "$T/r-zip/$NAME-1.2.3.zip"
  expect refused "verify: zip swapped after signing"               up verify "$T/r-zip"
  cp -R "$R" "$T/r-man"; sed -i.bak 's/"build": 120/"build": 121/' "$T/r-man/manifest.json"
  expect refused "verify: manifest edited after signing"           up verify "$T/r-man"
  release "$T/r-dev" 120 nightly
  expect refused "verify: a development build in a stable release" up verify "$T/r-dev"
  release "$T/r-old" 120 stable "issuedAt=$(( $(date -u +%s) - 100 * 86400 ))"
  expect refused "verify: manifest older than 90 days"             up verify "$T/r-old"
  release "$T/r-exp" 120 stable "expiresAt=$(( $(date -u +%s) - 10 ))"
  expect refused "verify: expired manifest"                        up verify "$T/r-exp"
  release "$T/r-b" 121 stable "build=120"
  expect refused "verify: app build differs from the manifest"     up verify "$T/r-b"
  cp -R "$R" "$T/r-krl"; ssh-keygen -q -k -f "$T/revoked.krl" "$T/rel.pub"
  expect refused "verify: release key revoked" env SYDORA_REVOKED_KEYS="$T/revoked.krl" HOME="$T/home" SYDORA_ALLOWED_SIGNERS="$T/signers" bash "$U" verify "$T/r-krl"
  app "$T/installed/$NAME.app" 200 stable
  expect refused "install: older release over a newer build (downgrade)" up install sydora-v1.2.3
  expect refused "install: --allow-downgrade is gone"               up install --allow-downgrade sydora-v1.2.3
  expect refused "install: --allow-downgrade after the tag"         up install sydora-v1.2.3 --allow-downgrade
  cp -R "$R" "$T/rel-store/sydora-v9.9.9"
  expect refused "install: tag that carries another version's manifest" up install sydora-v9.9.9
  rm -rf "$T/installed"; app "$T/installed/$NAME.app" 0 nightly
  expect refused "install: release over a development install (channel)" up install sydora-v1.2.3
  [[ ! -d "$T/home/Library" ]] && { pass=$((pass + 1)); echo "ok    no snapshot was taken before any refusal"; } \
    || { fail=$((fail + 1)); echo "FAIL  a snapshot was taken before a refusal"; }
  [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' "$T/installed/$NAME.app/Contents/Info.plist")" == 0 ]] \
    && { pass=$((pass + 1)); echo "ok    the installed app is untouched"; } || { fail=$((fail + 1)); echo "FAIL  the installed app changed"; }
fi

echo
echo "release-gate: $pass passed, $fail failed"
[[ $fail == 0 ]]
