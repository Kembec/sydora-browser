#!/usr/bin/env bash
# Dependency integrity: no executable dependency is fetched unpinned.
#
#   sydora/scripts/check-dependency-pins.sh            this repository
#   sydora/scripts/check-dependency-pins.sh <dir>      another tree (tests)
#   … --all                                            include upstream-only paths
#
# Fails (exit 1, one "FAIL file:line: rule: why" per finding) on:
#   dist-tag      pkg@latest / @next / @canary anywhere in code: whatever is
#                 published next runs (npx, go install, bunx, …);
#   npx           npx/bunx/pnpx/pnpm dlx/yarn dlx of a package without an
#                 exact X.Y.Z version (`wrangler@3` is a range);
#   pipe-shell    curl|wget piped into a shell or interpreter, or
#                 sh -c "$(curl …)" / bash <(curl …);
#   pip           pip install of a package without ==version (unless
#                 --require-hashes or -r <file>);
#   install       go install without @vX, cargo install without --locked,
#                 gem install without --version;
#   docker        FROM image without an @sha256 digest;
#   lockfile      a manifest without its lockfile: Package.swift with remote
#                 packages (Package.resolved), an Xcode project with remote
#                 packages, Cargo.toml (Cargo.lock here or in a workspace
#                 parent), package.json with dependencies, pyproject.toml with
#                 dependencies, go.mod, Gemfile;
#   requirements  a requirements*.txt line without ==.
# A line that must stay as it is carries `pin-check: allow <reason>`.
# Not checked: Homebrew (no version pinning; doctor.sh only suggests it),
# GitHub Actions (check-actions.sh), the engine (SHA-256 in engine.lock).
#
# Scope: files git knows (tracked and untracked, not ignored). Without
# --all, paths that are upstream-only and neither built, shipped nor run by
# Sydora's CI/release are skipped: website/, docs-site/, relay/, fastlane/,
# iOS/, and workflows other than sydora-*.yml (disabled here). Markdown is
# documentation, not executed. Exit 2: usage error.
# Tests: sydora/tests/release-gate.test.sh.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
all=0; dir=""
for a in "$@"; do
  case "$a" in
    --all) all=1 ;;
    -h|--help) sed -n '2,33p' "$0"; exit 0 ;;
    -*) echo "check-dependency-pins: unknown option $a" >&2; exit 2 ;;
    *) dir="$a" ;;
  esac
done
dir="${dir:-$ROOT}"
[[ -d "$dir" ]] || { echo "check-dependency-pins: no such directory: $dir" >&2; exit 2; }
cd "$dir"

findings=0
finding() { printf 'FAIL %s\n' "$*"; findings=$((findings + 1)); }

# This script holds the rules' patterns and its test holds their fixtures:
# both are skipped when scanning this repository.
SELF="sydora/scripts/check-dependency-pins.sh"; FIXTURES="sydora/tests/release-gate.test.sh"
in_scope() {  # <relative path>
  case "$1" in
    *.md|*.markdown) return 1 ;;
  esac
  [[ "$PWD/$1" == "$ROOT/$SELF" || "$PWD/$1" == "$ROOT/$FIXTURES" ]] && return 1
  [[ $all == 1 ]] && return 0
  case "$1" in
    website/*|docs-site/*|relay/*|fastlane/*|iOS/*) return 1 ;;
    .github/workflows/sydora-*) return 0 ;;
    .github/workflows/*) return 1 ;;
  esac
  return 0
}

list_files() {
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git ls-files -co --exclude-standard
  else
    find . -type f ! -path './.git/*' | sed 's#^\./##'
  fi
}

files=()
while IFS= read -r f; do
  if [[ -f "$f" ]] && in_scope "$f"; then files+=("$f"); fi
done < <(list_files | LC_ALL=C sort)
[[ ${#files[@]} -gt 0 ]] || { echo "check-dependency-pins: OK (no files)"; exit 0; }

# grep -n over all files; prints file:line:text, skips binaries and allowed lines.
scan() {  # <ERE>
  printf '%s\0' "${files[@]}" | xargs -0 grep -nHIE -e "$1" -- 2>/dev/null | grep -v 'pin-check: allow' || true
}

# --- line rules -------------------------------------------------------------
while IFS= read -r hit; do
  [[ -n "$hit" ]] && finding "${hit%%:*}:$(cut -d: -f2 <<<"$hit"): dist-tag: $(grep -oE '[A-Za-z0-9_./-]+@(latest|next|canary)' <<<"$hit" | head -1) follows whatever is published next; pin an exact version"
done < <(scan '[A-Za-z0-9_./-]@(latest|next|canary)([^A-Za-z0-9_.-]|$)')

# npx-style runners: the first argument that is not an option must be name@X.Y.Z.
while IFS= read -r hit; do
  [[ -n "$hit" ]] || continue
  [[ "$hit" =~ @(latest|next|canary)([^A-Za-z0-9_.-]|$) ]] && continue   # reported above
  pkg="$(sed -E 's/.*(^|[^A-Za-z0-9_-])(npx|bunx|pnpx|pnpm[[:space:]]+dlx|yarn[[:space:]]+dlx)[[:space:]]+//' <<<"${hit#*:*:}" \
         | awk '{for (i = 1; i <= NF; i++) if ($i !~ /^-/) { print $i; exit }}' \
         | sed -E 's/^["'"'"'`]+//; s/["'"'"'`,;)}]+$//; s/\]+$//')"
  # Only something that looks like a package (not prose such as "npx (for …").
  [[ "$pkg" =~ ^(@[a-z0-9._-]+/)?[a-z0-9][a-z0-9._-]*(@[^[:space:]]+)?$ ]] || continue
  version=""; if [[ "$pkg" == ?*@* ]]; then version="${pkg##*@}"; fi
  [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?$ ]] \
    || finding "$(cut -d: -f1,2 <<<"$hit"): npx: $pkg is not pinned to an exact version (name@X.Y.Z)"
done < <(scan '(^|[^A-Za-z0-9_-])(npx|bunx|pnpx|pnpm[[:space:]]+dlx|yarn[[:space:]]+dlx)[[:space:]]+[^[:space:]]')

RE_SUBST_SHELL='(sh|bash|zsh)[[:space:]]+(-c[[:space:]]+)?["'"'"']?(\$\(|<\()[[:space:]]*(curl|wget)'
# Piping a download into an interpreter runs it unless the interpreter gets
# its program elsewhere (-c/-e inline code, a script file): then it is data.
while IFS= read -r hit; do
  [[ -n "$hit" ]] || continue
  text="${hit#*:*:}"
  if ! [[ "$text" =~ $RE_SUBST_SHELL ]]; then
    args="$(sed -E 's/.*(curl|wget)[^|]*\|[[:space:]]*(sudo[[:space:]]+)?(sh|bash|zsh|dash|ksh|python3?|perl|ruby|node)//' <<<"$text" | sed -E 's/[;&|)].*$//')"
    code="$(awk '{for (i = 1; i <= NF; i++) { if ($i == "--") exit; if ($i == "-c" || $i == "-e" || $i !~ /^-/) { print "elsewhere"; exit } }}' <<<"$args")"
    [[ -z "$code" ]] || continue
  fi
  finding "$(cut -d: -f1,2 <<<"$hit"): pipe-shell: downloaded code runs without a pinned checksum"
done < <(scan '(curl|wget)[^|]*\|[[:space:]]*(sudo[[:space:]]+)?(sh|bash|zsh|dash|ksh|python3?|perl|ruby|node)([^A-Za-z0-9_-]|$)|(sh|bash|zsh)[[:space:]]+(-c[[:space:]]+)?["'"'"']?(\$\(|<\()[[:space:]]*(curl|wget)')

while IFS= read -r hit; do
  [[ -n "$hit" ]] || continue
  rest="$(sed -E 's/.*pip3?[[:space:]]+install[[:space:]]*//' <<<"${hit#*:*:}")"
  [[ "$rest" =~ --require-hashes|(^|[[:space:]])(-r|--requirement)([[:space:]]|=) ]] && continue
  bad="$(sed -E 's/["'"'"'`;&|)]/ /g' <<<"$rest" | awk '{for (i = 1; i <= NF; i++) if ($i !~ /^-/ && $i !~ /^[.\/]/ && $i !~ /==/ && $i !~ /^\$/) { print $i; exit }}')"
  [[ -z "$bad" ]] || finding "$(cut -d: -f1,2 <<<"$hit"): pip: $bad is not pinned (name==X.Y.Z, better with --require-hashes)"
done < <(scan '(^|[^A-Za-z0-9_-])pip3?[[:space:]]+install([[:space:]]|$)')

while IFS= read -r hit; do
  [[ -n "$hit" ]] || continue
  text="${hit#*:*:}"
  if [[ "$text" =~ go[[:space:]]+install ]] && ! [[ "$text" =~ go[[:space:]]+install[[:space:]]+[^[:space:]]+@v[0-9] ]]; then
    finding "$(cut -d: -f1,2 <<<"$hit"): install: go install without @vX.Y.Z"
  elif [[ "$text" =~ cargo[[:space:]]+install ]] && ! [[ "$text" =~ --locked ]]; then
    finding "$(cut -d: -f1,2 <<<"$hit"): install: cargo install without --locked (and --version)"
  elif [[ "$text" =~ gem[[:space:]]+install ]] && ! [[ "$text" =~ (-v|--version)[[:space:]=] ]]; then
    finding "$(cut -d: -f1,2 <<<"$hit"): install: gem install without --version"
  fi
done < <(scan '(^|[^A-Za-z0-9_-])(go|cargo|gem)[[:space:]]+install[[:space:]]+[^[:space:]]')

# --- files ------------------------------------------------------------------
has_lock_up() {  # <dir> <lockfile names…>: here or in a parent within the tree
  local d="$1"; shift
  while :; do
    for l in "$@"; do [[ -f "$d/$l" ]] && return 0; done
    [[ "$d" == . ]] && return 1
    d="$(dirname "$d")"
  done
}

for f in "${files[@]}"; do
  d="$(dirname "$f")"; b="$(basename "$f")"
  case "$b" in
    Package.swift)
      if grep -qE '\.package\([[:space:]]*(name:[^,]*,[[:space:]]*)?url:' "$f" && [[ ! -f "$d/Package.resolved" ]]; then
        finding "$f: lockfile: remote Swift packages without Package.resolved next to it"; fi ;;
    project.pbxproj)
      if grep -q XCRemoteSwiftPackageReference "$f" && [[ ! -f "$d/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" ]]; then
        finding "$f: lockfile: remote Swift packages without project.xcworkspace/xcshareddata/swiftpm/Package.resolved"; fi ;;
    Cargo.toml)
      has_lock_up "$d" Cargo.lock || finding "$f: lockfile: no Cargo.lock (here or in its workspace)" ;;
    package.json)
      if python3 -I -c 'import json,sys
d = json.load(open(sys.argv[1]))
sys.exit(0 if any(d.get(k) for k in ("dependencies", "devDependencies", "optionalDependencies")) else 1)' "$f" 2>/dev/null; then
        has_lock_up "$d" package-lock.json npm-shrinkwrap.json yarn.lock pnpm-lock.yaml bun.lock bun.lockb \
          || finding "$f: lockfile: dependencies without package-lock.json/yarn.lock/pnpm-lock.yaml/bun.lock"
      fi ;;
    pyproject.toml)
      if grep -qE '^[[:space:]]*dependencies[[:space:]]*=[[:space:]]*\[[[:space:]]*[^][:space:]]' "$f" || grep -qE '^\[tool\.poetry\.dependencies\]' "$f"; then
        has_lock_up "$d" uv.lock poetry.lock pdm.lock pylock.toml || finding "$f: lockfile: dependencies without uv.lock/poetry.lock/pdm.lock/pylock.toml"
      fi ;;
    go.mod)
      if grep -qE '^require' "$f" && [[ ! -f "$d/go.sum" ]]; then finding "$f: lockfile: go.mod without go.sum"; fi ;;
    Gemfile)
      [[ -f "$d/Gemfile.lock" ]] || finding "$f: lockfile: Gemfile without Gemfile.lock" ;;
    requirements*.txt)
      n=0
      while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1)); line="${line%%#*}"
        [[ "$line" =~ [^[:space:]] ]] || continue
        [[ "$line" =~ ^[[:space:]]*(-|--) ]] && continue            # options, -r includes, --hash lines
        [[ "$line" =~ == ]] || finding "$f:$n: requirements: '${line//[[:space:]]/}' is not pinned with =="
      done < "$f" ;;
    Dockerfile|Dockerfile.*|*.Dockerfile|Containerfile)
      n=0
      while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n + 1))
        if [[ "$line" =~ ^[[:space:]]*[Ff][Rr][Oo][Mm][[:space:]] ]] && ! [[ "$line" =~ @sha256:[0-9a-f]{64} ]] && ! [[ "$line" =~ [Ff][Rr][Oo][Mm][[:space:]]+scratch ]]; then
          finding "$f:$n: docker: base image not pinned by @sha256 digest"
        fi
      done < "$f" ;;
  esac
done

if [[ $findings -gt 0 ]]; then echo "check-dependency-pins: $findings finding(s) in ${#files[@]} file(s)"; exit 1; fi
echo "check-dependency-pins: OK (${#files[@]} file(s))"
