#!/usr/bin/env bash
# Does main need a Stable release because of Chrome's security fixes?
#
# Compares the Chrome of the newest version tag (its engine/chromium/VERSION)
# with the Chrome on this checkout. When this one is newer and Chrome fixed
# at least one CVE rated High or Critical in between
# (scripts/chrome-cves.py), the answer is the next patch version: v0.5.0 ->
# v0.5.1. Prints what it found. In GitHub Actions it sets the outputs
# "release" (true/false), "tag", "previous" and "notes" (a file with the
# release notes' first part, the CVEs).
#
# Needs the version tags (a checkout with fetch-depth: 0). Only looks: the
# tag is made by .github/workflows/security-release.yml. A version whose
# fixes Chrome has not listed yet gets its answer on a later day.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

output() {
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "$1" >> "$GITHUB_OUTPUT"; fi
}
nothing() {
  echo "$1"
  output "release=false"
  exit 0
}

previous="$(git tag --list 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | head -1)"
[[ -n "$previous" ]] || nothing "No version tag yet"
released="$(git show "$previous:engine/chromium/VERSION")"
current="$(cat engine/chromium/VERSION)"

newer="$(printf '%s\n%s\n' "$released" "$current" | sort -t. -k1,1n -k2,2n -k3,3n -k4,4n | tail -1)"
if [[ "$current" == "$released" || "$newer" != "$current" ]]; then
  nothing "$previous runs on Chrome $released, as main does"
fi

found="$(python3 -I scripts/chrome-cves.py "$released" "$current")"
serious="$(grep -E '^(Critical|High) ' <<< "$found" || true)"
if [[ -z "$serious" ]]; then
  nothing "Chrome $released -> $current: no CVE rated High or Critical listed${found:+ (only: $(wc -l <<< "$found" | tr -d ' ') lower)}"
fi

IFS=. read -r major minor patch <<< "${previous#v}"
tag="v$major.$minor.$((patch + 1))"
git rev-parse -q --verify "refs/tags/$tag" > /dev/null && nothing "$tag exists already"

count="$(wc -l <<< "$found" | tr -d ' ')"
notes="${RUNNER_TEMP:-$(mktemp -d)}/security-notes.md"
{
  echo "A security update: OpenArch moves from Chrome $released to Chrome $current, which fixes $count security bug$([[ $count == 1 ]] || echo s) of Chrome's."
  echo
  echo "## Fixed in Chrome"
  echo
  while IFS= read -r line; do
    severity="${line%% *}"
    rest="${line#* }"
    cve="${rest%%:*}"
    echo "- **$severity** [$cve](https://nvd.nist.gov/vuln/detail/$cve):${rest#*:}"
  done <<< "$found"
  echo
  echo "Chrome's release notes: https://chromereleases.googleblog.com/search/label/Stable%20updates"
  echo
} > "$notes"

echo "Chrome $released -> $current fixes:"
echo "$found"
echo "Next release: $tag"
output "release=true"
output "tag=$tag"
output "previous=$previous"
output "notes=$notes"
