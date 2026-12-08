#!/usr/bin/env bash
# Brings OpenArch's new commits into Sydora on a branch, for review.
# Never touches main directly and never pushes to upstream.
#
#   sydora/scripts/sync-upstream.sh [<upstream commit>]   (default upstream/main)
#
# 1. fast-forwards the local mirror branch upstream-main to the commit;
# 2. creates sync/upstream-<short> from main and merges upstream-main into it;
# 3. lists what upstream changed in places Sydora also changed (review first),
#    and whether engine/ changed (then the pinned engine must be re-pinned);
# 4. builds and runs the import self-test.
# Then: review the diff, push the branch, open a PR (CI builds it), merge.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
[[ -z "$(git status --porcelain)" ]] || { echo "Working tree not clean" >&2; exit 1; }
git fetch -q upstream main
# README.md is Sydora's own (.gitattributes: merge=ours).
git config merge.ours.driver true
target="$(git rev-parse "${1:-upstream/main}")"
git merge-base --is-ancestor upstream-main "$target" || { echo "upstream history was rewritten: inspect by hand" >&2; exit 1; }
short="$(git rev-parse --short "$target")"
old="$(git rev-parse upstream-main)"
git branch -f upstream-main "$target"
branch="sync/upstream-$short"
git switch -q -c "$branch" main

echo "== Upstream changes in files Sydora also changed (review these first):"
comm -12 <(git diff --name-only "$old" "$target" | sort) <(git diff --name-only "$old" main | sort) || true
if ! git diff --quiet "$old" "$target" -- engine scripts/build-chromium.sh scripts/chromium-engine-ci.sh; then
  echo "== engine/ changed upstream: a new engine release is needed. Update sydora/engine.lock"
  echo "   (tag + SHA-256 of the new OpenArch engine release, verified) in this branch."
fi

if ! git merge --no-ff -m "chore: merge OpenArch $short" upstream-main; then
  echo "Merge conflicts: resolve them on $branch, commit, then run App/build.sh and the self-test." >&2
  exit 2
fi
CONFIG=release App/build.sh
sydora/dev/selftest.sh --import-test || { echo "Import self-test failed on $branch" >&2; exit 3; }
echo "OK: $branch builds and passes the import self-test."
echo "Next: git push -u origin $branch upstream-main && gh pr create --base main --head $branch"
