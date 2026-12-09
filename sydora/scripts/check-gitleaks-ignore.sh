#!/usr/bin/env bash
# Every reviewed gitleaks finding in sydora/security/gitleaks-ignore.txt
# must still name a file that exists in its commit.
#
#   sydora/scripts/check-gitleaks-ignore.sh [--repo DIR] [IGNORE_FILE]
#
# A fingerprint is commit:file:rule:line, and `file` is the path the file
# had IN THAT COMMIT. gitleaks scans the whole history, so a finding in an
# old commit keeps its old path forever: renaming the path in the ignore
# file (e.g. after moving a folder) silently un-ignores the finding and
# fails the secret scan with no hint why. This check names such a line.
#
# Exit 1: a line is malformed or names a commit:file that does not exist
# (one "FAIL line N: why" each). Exit 2: usage error, or a shallow clone
# that cannot decide (run it with the full history, fetch-depth: 0).
# Tests: sydora/tests/release-gate.test.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

repo="$ROOT"
if [[ "${1:-}" == "--repo" ]]; then
  [[ $# -ge 2 ]] || { echo "check-gitleaks-ignore: --repo needs a folder" >&2; exit 2; }
  repo="$2"; shift 2
fi
file="${1:-$ROOT/sydora/security/gitleaks-ignore.txt}"
[[ -f "$file" ]] || { echo "check-gitleaks-ignore: no such file: $file" >&2; exit 2; }
git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 ||
  { echo "check-gitleaks-ignore: not a git repository: $repo" >&2; exit 2; }
if [[ "$(git -C "$repo" rev-parse --is-shallow-repository)" == "true" ]]; then
  echo "check-gitleaks-ignore: $repo is a shallow clone; the history is needed (fetch-depth: 0)" >&2
  exit 2
fi

findings=0
n=0
while IFS= read -r line || [[ -n "$line" ]]; do
  n=$((n + 1))
  [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
  if [[ ! "$line" =~ ^([0-9a-f]{40}):(.+):([a-z0-9-]+):([0-9]+)$ ]]; then
    printf 'FAIL line %d: not commit:file:rule:line\n' "$n"
    findings=$((findings + 1))
    continue
  fi
  commit="${BASH_REMATCH[1]}" path="${BASH_REMATCH[2]}"
  if ! git -C "$repo" cat-file -e "$commit^{commit}" 2>/dev/null; then
    printf 'FAIL line %d: commit %s is not in the history\n' "$n" "${commit:0:12}"
    findings=$((findings + 1))
  elif ! git -C "$repo" cat-file -e "$commit:$path" 2>/dev/null; then
    printf 'FAIL line %d: %s has no %s; a fingerprint keeps the path the file had in that commit\n' \
      "$n" "${commit:0:12}" "$path"
    findings=$((findings + 1))
  fi
done < "$file"

if [[ $findings -gt 0 ]]; then
  echo "check-gitleaks-ignore: $findings finding(s)"
  exit 1
fi
echo "check-gitleaks-ignore: OK"
