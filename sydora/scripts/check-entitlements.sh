#!/usr/bin/env bash
# Entitlement gate: no code-signing exception ships without a written reason.
#
#   sydora/scripts/check-entitlements.sh                   App/Signing/*.entitlements
#   sydora/scripts/check-entitlements.sh <file.entitlements>…
#   sydora/scripts/check-entitlements.sh <Sydora.app>      every signed object in a
#                                                          built app (macOS: codesign)
#   … --allowlist <file>       default sydora/security/entitlements-allowlist.txt
#
# A watched entitlement that is true must be allowed for that subject in the
# allowlist, else "FAIL subject: entitlement" and exit 1. Watched:
#   com.apple.security.get-task-allow         (debuggers may attach: dev builds only)
#   com.apple.security.cs.*                    every hardened-runtime exception, e.g.
#     disable-library-validation, allow-dyld-environment-variables,
#     allow-unsigned-executable-memory, disable-executable-page-protection,
#     debugger, allow-jit
#   com.apple.private.*                        Apple-private, never for us
# Allowlist lines:  <entitlement> | <subject glob> | <justification>
# Subjects: a plist file's path relative to the repository (App/Signing/x.entitlements);
# in an app, "<App>.app" and "<App>.app/<path of the nested bundle or helper>".
# Globs are bash patterns ('*' crosses '/'). An entry without a justification
# makes the allowlist invalid (exit 2). Tests: sydora/tests/release-gate.test.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
ALLOW="$ROOT/sydora/security/entitlements-allowlist.txt"
targets=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --allowlist) ALLOW="${2:?--allowlist needs a file}"; shift ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    -*) echo "check-entitlements: unknown option $1" >&2; exit 2 ;;
    *) targets+=("$1") ;;
  esac
  shift
done
if [[ ${#targets[@]} == 0 ]]; then
  for f in "$ROOT"/App/Signing/*.entitlements; do if [[ -f "$f" ]]; then targets+=("$f"); fi; done
fi
[[ ${#targets[@]} -gt 0 ]] || { echo "check-entitlements: nothing to check" >&2; exit 2; }
[[ -f "$ALLOW" ]] || { echo "check-entitlements: no allowlist at $ALLOW" >&2; exit 2; }

# The allowlist, validated: three fields, none empty.
trim() { sed -E 's/^[[:space:]]+|[[:space:]]+$//g' <<<"$1"; }
A_ENT=(); A_GLOB=(); n=0
while IFS= read -r line || [[ -n "$line" ]]; do
  n=$((n + 1))
  [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
  IFS='|' read -r ent glob why extra <<<"$line"
  ent="$(trim "$ent")"; glob="$(trim "${glob:-}")"; why="$(trim "${why:-}")"
  if [[ -z "$ent" || -z "$glob" || -z "$why" || -n "${extra:-}" ]]; then
    echo "check-entitlements: $ALLOW:$n: expected '<entitlement> | <subject glob> | <justification>'" >&2; exit 2
  fi
  A_ENT+=("$ent"); A_GLOB+=("$glob")
done < "$ALLOW"

allowed() {  # <entitlement> <subject>
  local i
  for ((i = 0; i < ${#A_ENT[@]}; i++)); do
    # shellcheck disable=SC2053  # the glob is a pattern on purpose
    if [[ "${A_ENT[$i]}" == "$1" && "$2" == ${A_GLOB[$i]} ]]; then return 0; fi
  done
  return 1
}

# Keys set to true in a plist read from stdin (empty input: none).
true_keys() {
  python3 -I -c 'import plistlib,sys
data = sys.stdin.buffer.read()
d = plistlib.loads(data) if data.strip() else {}
for k, v in sorted(d.items()):
    if v is not False and v is not None: print(k)'
}

findings=0; checked=0
check_subject() {  # <subject>  (plist on stdin)
  local keys key
  keys="$(true_keys)" || { echo "FAIL $1: entitlements are not a readable plist"; findings=$((findings + 1)); return; }
  checked=$((checked + 1))
  while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    case "$key" in
      com.apple.security.get-task-allow|com.apple.security.cs.*|com.apple.private.*) ;;
      *) continue ;;
    esac
    allowed "$key" "$1" || { echo "FAIL $1: $key is not in the allowlist with a justification"; findings=$((findings + 1)); }
  done <<<"$keys"
}

check_app() {  # <app>
  command -v codesign >/dev/null || { echo "check-entitlements: codesign is needed to read a built app (macOS)" >&2; exit 2; }
  local app parent obj rel ents
  app="$(cd "$1" && pwd)"; parent="$(dirname "$app")"
  { echo "$app"
    find "$app" -mindepth 1 -type d \( -name '*.app' -o -name '*.appex' -o -name '*.xpc' -o -name '*.framework' -o -name '*.systemextension' \)
    find "$app" -type f -perm -u+x -path '*/Helpers/*' | while IFS= read -r f; do
      if [[ "$(basename "$(dirname "$f")")" == Helpers ]]; then echo "$f"; fi; done
  } > "$WORK/objects"
  while IFS= read -r obj; do
    rel="${obj#"$parent"/}"
    ents="$(codesign -d --entitlements - --xml "$obj" 2>/dev/null)" \
      || ents="$(codesign -d --entitlements :- "$obj" 2>/dev/null)" \
      || { echo "FAIL $rel: not signed or unreadable (codesign -d)"; findings=$((findings + 1)); continue; }
    check_subject "$rel" <<<"$ents"
  done < "$WORK/objects"
}

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
for t in "${targets[@]}"; do
  if [[ -d "$t" && ( "$t" == *.app || "$t" == *.app/ ) ]]; then
    check_app "${t%/}"
  elif [[ -f "$t" ]]; then
    abs="$(cd "$(dirname "$t")" && pwd)/$(basename "$t")"
    subject="${abs#"$ROOT"/}"
    check_subject "$subject" < "$t"
  else
    echo "check-entitlements: no such file or app: $t" >&2; exit 2
  fi
done

if [[ $findings -gt 0 ]]; then echo "check-entitlements: $findings finding(s) in $checked signed object(s)/file(s)"; exit 1; fi
echo "check-entitlements: OK ($checked signed object(s)/file(s); allowlist $(basename "$ALLOW"))"
