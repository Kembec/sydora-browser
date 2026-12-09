#!/usr/bin/env bash
# Tests of the engine's symbols (scripts/chromium-engine-symbols.sh,
# scripts/symbolicate-ips.py) on a tiny stand-in for Chromium.app: a stripped
# "Chromium Framework" whose crash reads "ChromeMain + <offset>", its
# unstripped copy as an official build leaves it, and a crash report.
# macOS only (clang, strip, dsymutil, atos); skipped elsewhere.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
if [[ "$(uname)" != Darwin ]] || ! xcrun --find dsymutil > /dev/null 2>&1; then
  echo "skip: needs macOS with Xcode's command line tools"
  exit 0
fi
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
pass=0 fail=0
check() {  # check <name> <expected exit> <command…>
  local name="$1" expected="$2"; shift 2
  "$@" > "$WORK/out" 2>&1; local got=$?
  if [[ "$got" == "$expected" ]]; then pass=$((pass + 1)); echo "ok   $name"
  else fail=$((fail + 1)); echo "FAIL $name (exit $got, expected $expected)"; sed 's/^/     /' "$WORK/out"; fi
}
contains() {  # contains <name> <text>: the last check's output has <text>
  if grep -qF -- "$2" "$WORK/out"; then pass=$((pass + 1)); echo "ok   $1"
  else fail=$((fail + 1)); echo "FAIL $1 (no \"$2\")"; sed 's/^/     /' "$WORK/out"; fi
}
symbols=("$ROOT/scripts/chromium-engine-symbols.sh")
symbolicate=(python3 -I "$ROOT/scripts/symbolicate-ips.py")
export CHROMIUM_VERSION=1.2.3 RUNNER_TEMP="$WORK"
NAME="sydora-engine-1.2.3-macos-arm64-dSYMs.zip"

# make_out <dir> <variant>: <dir>/Chromium.app with a stripped framework and
# helper, and <dir>/<name>.unstripped as the linker driver leaves them.
make_out() {
  local out="$1" variant="$2" fw
  fw="$out/Chromium.app/Contents/Frameworks/Chromium Framework.framework/Versions/A"
  mkdir -p "$fw" "$out/Chromium.app/Contents/MacOS" "$out/Chromium.app/Contents/Resources"
  cat > "$out/fw.c" << EOF
__attribute__((noinline)) static int crash_here(int *p) { return p[0x548 / 4] + $variant; }
__attribute__((noinline)) int sydora_hidden_middle(int *p) { return crash_here(p) + 1; }
__attribute__((visibility("default"))) int ChromeMain(int c) { return sydora_hidden_middle(c > 5 ? &c : 0); }
EOF
  clang -arch arm64 -O1 -fvisibility=hidden -dynamiclib -install_name "@rpath/Chromium Framework" \
    -o "$out/Chromium Framework.unstripped" "$out/fw.c" || return 1
  printf 'int main(void) { return %s; }\n' "$variant" > "$out/main.c"
  clang -arch arm64 -o "$out/Chromium.unstripped" "$out/main.c" || return 1
  cp "$out/Chromium Framework.unstripped" "$fw/Chromium Framework"
  cp "$out/Chromium.unstripped" "$out/Chromium.app/Contents/MacOS/Chromium"
  strip -x -S "$fw/Chromium Framework" "$out/Chromium.app/Contents/MacOS/Chromium"
  echo "not a binary" > "$out/Chromium.app/Contents/Resources/resources.pak"
}

# make_ips <framework> <file>: a crash report (.ips) with the framework at a
# made-up base address, crashed in crash_here, called from the middle function.
make_ips() {
  local fw="$1" uuid crash middle
  uuid="$(dwarfdump --uuid "$fw" | awk '{ print tolower($2); exit }')"
  crash="$(nm "$WORK/good/Chromium Framework.unstripped" | awk '$3 == "_crash_here" { print $1 }')"
  middle="$(nm "$WORK/good/Chromium Framework.unstripped" | awk '$3 == "_sydora_hidden_middle" { print $1 }')"
  python3 -I - "$uuid" "$crash" "$middle" > "$2" << 'EOF'
import json, sys
uuid, crash, middle = sys.argv[1], int(sys.argv[2], 16), int(sys.argv[3], 16)
print(json.dumps({"app_name": "Sydora", "app_version": "1.0", "build_version": "1"}))
print(json.dumps({
    "procName": "Sydora", "faultingThread": 0,
    "exception": {"type": "EXC_BAD_ACCESS", "subtype": "KERN_INVALID_ADDRESS at 0x548"},
    "usedImages": [
        {"name": "Sydora", "uuid": "00000000-0000-0000-0000-000000000001", "base": 4294967296, "arch": "arm64"},
        {"name": "Chromium Framework", "uuid": uuid, "base": 4666949632, "arch": "arm64"},
    ],
    "threads": [
        {"triggered": True, "name": "CrBrowserMain", "frames": [
            {"imageIndex": 1, "imageOffset": crash + 4, "symbol": "ChromeMain", "symbolLocation": 12345678},
            {"imageIndex": 1, "imageOffset": middle + 4, "symbol": "ChromeMain", "symbolLocation": 2345678},
            {"imageIndex": 0, "imageOffset": 4096, "symbol": "main", "symbolLocation": 16},
        ]},
        {"name": "other", "frames": [{"imageIndex": 0, "imageOffset": 8192, "symbol": "idle", "symbolLocation": 4}]},
    ],
}))
EOF
}

make_out "$WORK/good" 1 || { echo "FAIL could not build the stand-in (clang)"; exit 1; }
FW="$WORK/good/Chromium.app/Contents/Frameworks/Chromium Framework.framework/Versions/A/Chromium Framework"

check "pack makes dSYMs from the unstripped copies" 0 "${symbols[@]}" pack "$WORK/good" "$WORK/dist"
check "the zip and its SHA-256 are there" 0 bash -c "cd '$WORK/dist' && shasum -a 256 -c '$NAME.sha256'"
mkdir -p "$WORK/unzipped"
ditto -x -k "$WORK/dist/$NAME" "$WORK/unzipped"
check "the dSYM's DWARF file has the shipped name" 0 test -f "$WORK/unzipped/Chromium Framework.dSYM/Contents/Resources/DWARF/Chromium Framework"
check "UUIDS.txt lists the framework with its UUID" 0 grep -qi "^$(dwarfdump --uuid "$FW" | awk '{ print $2; exit }') .*Chromium Framework$" "$WORK/unzipped/UUIDS.txt"
check "the executable gets a dSYM too" 0 test -d "$WORK/unzipped/Chromium.dSYM"

make_ips "$FW" "$WORK/crash.ips"
check "symbolicate finds the function the stripped framework hides" 0 "${symbolicate[@]}" "$WORK/crash.ips" "$WORK/unzipped"
contains "  the crashing frame is crash_here" "crash_here (in Chromium Framework)"
contains "  its caller is named" "sydora_hidden_middle (in Chromium Framework)"
contains "  frames of other images keep the report's symbol" "main + 16"
check "  only the crashed thread by default" 1 grep -q "idle + 4" "$WORK/out"
check "--all-threads shows the others" 0 "${symbolicate[@]}" "$WORK/crash.ips" "$WORK/unzipped" --all-threads
contains "  the other thread is there" "idle + 4"

make_out "$WORK/other" 2 || exit 1
check "dSYMs of another build do not match the report" 1 "${symbolicate[@]}" "$WORK/crash.ips" "$WORK/other"
check "a report that is not JSON is refused" 2 "${symbolicate[@]}" "$ROOT/README.md" "$WORK/unzipped"
check "symbolicate without a dSYM folder is refused" 2 "${symbolicate[@]}" "$WORK/crash.ips"

# The unstripped copy of another link (another UUID) must never be packed.
make_out "$WORK/mismatch" 3 || exit 1
cp "$WORK/other/Chromium Framework.unstripped" "$WORK/mismatch/Chromium Framework.unstripped"
check "pack refuses an unstripped copy with another UUID" 1 "${symbols[@]}" pack "$WORK/mismatch" "$WORK/dist-mismatch"
contains "  and says why" "is not the unstripped"

make_out "$WORK/nocopy" 4 || exit 1
rm "$WORK/nocopy/Chromium Framework.unstripped"
check "pack fails without the framework's unstripped copy" 1 "${symbols[@]}" pack "$WORK/nocopy" "$WORK/dist-nocopy"
contains "  and names it" "No dSYM for Chromium Framework"

# A non-official build is never stripped: its own binaries give the dSYMs.
make_out "$WORK/plain" 5 || exit 1
cp "$WORK/plain/Chromium Framework.unstripped" "$WORK/plain/Chromium.app/Contents/Frameworks/Chromium Framework.framework/Versions/A/Chromium Framework"
rm "$WORK/plain/Chromium Framework.unstripped"
check "pack takes an unstripped framework as it is" 0 "${symbols[@]}" pack "$WORK/plain" "$WORK/dist-plain"

check "pack fails without Chromium.app" 1 "${symbols[@]}" pack "$WORK/none" "$WORK/dist-none"
check "publish is refused outside the engine workflow" 1 env -u GITHUB_ACTIONS "${symbols[@]}" publish
check "publish is refused for another repository" 1 env GITHUB_ACTIONS=true GITHUB_REPOSITORY=example/sydora GH_REPO=someone/else "${symbols[@]}" publish
check "fetch refuses a tag that is not an engine's" 1 "${symbols[@]}" fetch "v1.0;rm" "$WORK/fetched"
check "an unknown command is refused" 2 "${symbols[@]}" frobnicate

echo "DONE pass=$pass failures=$fail"
[[ "$fail" == 0 ]]
