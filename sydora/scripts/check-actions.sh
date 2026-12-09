#!/usr/bin/env bash
# GitHub Actions hardening for Sydora's own workflows.
#
#   sydora/scripts/check-actions.sh                 .github/workflows/sydora-*.yml
#   sydora/scripts/check-actions.sh <workflow.yml>…
#
# Fails (exit 1, one "FAIL file:line: why" per finding) when a workflow:
#   - uses a remote action or reusable workflow not pinned to a full 40-hex
#     commit SHA. This includes GitHub's own actions/*: their tags move too
#     (v4 follows every v4.x release), so a tag is trust in whoever can move
#     it next. A SHA is reviewable and Dependabot can still bump it; keep the
#     version as a comment: `uses: actions/checkout@<sha> # v4.4.0`.
#     Local actions (./…) are fine; docker:// images need an @sha256 digest;
#   - is triggered by pull_request_target (runs untrusted PR code with a
#     write token and secrets);
#   - has no top-level `permissions:` (the default token may be read-write),
#     or sets it to write-all.
# Exit 2: usage error. Tests: sydora/tests/release-gate.test.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

files=("$@")
if [[ ${#files[@]} == 0 ]]; then
  for f in "$ROOT"/.github/workflows/sydora-*.yml "$ROOT"/.github/workflows/sydora-*.yaml; do
    if [[ -f "$f" ]]; then files+=("$f"); fi
  done
fi
[[ ${#files[@]} -gt 0 ]] || { echo "check-actions: no workflows to check" >&2; exit 2; }

findings=0
finding() { printf 'FAIL %s\n' "$*"; findings=$((findings + 1)); }

for f in "${files[@]}"; do
  [[ -f "$f" ]] || { echo "check-actions: no such file: $f" >&2; exit 2; }
  n=0; top_permissions=""
  while IFS= read -r raw || [[ -n "$raw" ]]; do
    n=$((n + 1))
    # YAML comments: a '#' at the start or after whitespace.
    line="$(sed -E 's/(^|[[:space:]])#.*$//' <<<"$raw")"
    [[ "$line" =~ [^[:space:]] ]] || continue
    if [[ "$line" =~ ^permissions:(.*)$ ]]; then
      top_permissions="set"
      if [[ "${BASH_REMATCH[1]}" =~ write-all ]]; then finding "$f:$n: top-level permissions: write-all"; fi
    fi
    if [[ "$line" =~ (^|[^A-Za-z0-9_])pull_request_target([^A-Za-z0-9_]|$) ]]; then
      finding "$f:$n: pull_request_target runs untrusted pull-request code with a write token and secrets"
    fi
    if [[ "$line" =~ ^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*(.*)$ ]]; then
      ref="${BASH_REMATCH[2]}"
      ref="${ref%"${ref##*[![:space:]]}"}"            # trailing spaces
      ref="${ref#\"}"; ref="${ref%\"}"; ref="${ref#\'}"; ref="${ref%\'}"
      case "$ref" in
        ./*) ;;                                          # local action: same commit
        docker://*@sha256:*)
          [[ "$ref" =~ @sha256:[0-9a-f]{64}$ ]] || finding "$f:$n: $ref: malformed image digest" ;;
        docker://*) finding "$f:$n: $ref: docker image not pinned by @sha256 digest" ;;
        *@*)
          [[ "${ref##*@}" =~ ^[0-9a-f]{40}$ ]] || finding "$f:$n: $ref: not pinned to a full commit SHA" ;;
        *) finding "$f:$n: $ref: no ref at all" ;;
      esac
    fi
  done < "$f"
  [[ -n "$top_permissions" ]] || finding "$f: no top-level permissions: (set the least the jobs need, e.g. contents: read)"
done

if [[ $findings -gt 0 ]]; then echo "check-actions: $findings finding(s) in ${#files[@]} workflow(s)"; exit 1; fi
echo "check-actions: OK (${#files[@]} workflow(s))"
