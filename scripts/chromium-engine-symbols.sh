#!/usr/bin/env bash
# Symbols for Sydora's engine (docs/chromium-engine.md, sydora/docs/ENGINE.md
# "Symbols and crash reports"): dSYMs for every Mach-O file in the shipped
# Chromium.app, matched to it by UUID, so a crash report that reads
# "Chromium Framework ChromeMain + <huge offset>" can be turned into function
# names.
#
#   scripts/chromium-engine-symbols.sh pack [out dir] [dest dir]
#       make the dSYMs and zip them (CI: after the engine is zipped)
#   scripts/chromium-engine-symbols.sh publish
#       upload them to the engine's release (CI only)
#   scripts/chromium-engine-symbols.sh fetch [tag] [dir]
#       download a release's dSYMs, check their SHA-256, unzip them
#       (default: the pinned engine, into Vendor/engine-symbols/<tag>)
#
# Where the symbols come from: an official build strips every binary it
# links, and because enable_dsyms is false (scripts/build-chromium.sh),
# Chromium keeps an unstripped copy of each one next to it,
# out/Sydora/<name>.unstripped (build/config/apple/symbols.gni:
# save_unstripped_output = enable_stripping && !enable_dsyms). Stripping does
# not change a binary's UUID, so a dSYM made from that copy matches the
# shipped binary. The build itself is not changed: this script is not one of
# the files the engine's key is made from (scripts/fetch-chromium-engine.sh),
# so adding or changing it starts no engine build. The build has
# symbol_level = 0, so the dSYMs hold the symbol table (function names), not
# line numbers.
#
# Settings: CHROMIUM_DIR (default ~/chromium), CHROMIUM_VERSION (default
# engine/chromium/VERSION), RUNNER_TEMP, GH_REPO / GITHUB_REPOSITORY (publish).
# Written for bash 3.2, the bash of the macOS runners.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"

fail() {
  echo "::error::$*" >&2
  exit 1
}

warn() {
  echo "::warning::$*" >&2
}

# The engine archive's name with -dSYMs before .zip.
symbols_name() {
  local archive
  archive="$("$ROOT/scripts/fetch-chromium-engine.sh" --archive)"
  echo "${archive%.zip}-dSYMs.zip"
}

# The UUIDs of a Mach-O file, one per line, upper case, sorted.
uuids_of() {
  dwarfdump --uuid "$1" 2> /dev/null | awk '$1 == "UUID:" { print toupper($2) }' | LC_ALL=C sort
}

is_macho() {
  [[ "$(file -b "$1")" == Mach-O* ]]
}

# pack [out dir] [dest dir]: one <name>.dSYM per Mach-O file of
# <out>/Chromium.app, from <out>/<name>.unstripped (or from the file itself
# when it was never stripped, as in a non-official build), checked by UUID,
# zipped with UUIDS.txt into <dest>/<symbols name>, with its SHA-256.
pack() {
  local out="${1:-${CHROMIUM_DIR:-$HOME/chromium}/src/out/Sydora}"
  local dest="${2:-${RUNNER_TEMP:-/tmp}/engine-symbols}"
  local app="$out/Chromium.app" name zip work dsyms list file base source want got made=0 missing=0
  [[ -d "$app" ]] || fail "No $app."
  name="$(symbols_name)"
  rm -rf "$dest"
  mkdir -p "$dest"
  work="$(mktemp -d "${RUNNER_TEMP:-/tmp}/engine-symbols-work.XXXXXX")"
  dsyms="$work/dSYMs"
  mkdir -p "$dsyms" "$work/link"
  list="$work/files"
  find -H "$app" -type f -print | LC_ALL=C sort > "$list"
  : > "$dsyms/UUIDS.txt"
  while IFS= read -r file; do
    is_macho "$file" || continue
    base="$(basename "$file")"
    source="$out/$base.unstripped"
    if [[ ! -f "$source" ]]; then
      # Never stripped (a non-official build) when it still has local symbols.
      # (awk reads it all: an early exit would make nm fail under pipefail.)
      if nm "$file" 2> /dev/null | awk '$2 == "t" { found = 1 } END { exit !found }'; then
        source="$file"
      else
        warn "No unstripped copy of ${file#"$out"/}; it gets no dSYM."
        missing=$((missing + 1))
        continue
      fi
    fi
    want="$(uuids_of "$file")"
    got="$(uuids_of "$source")"
    [[ -n "$want" ]] || fail "${file#"$out"/} has no UUID."
    [[ "$want" == "$got" ]] || fail "${source#"$out"/} (UUID $got) is not the unstripped ${file#"$out"/} (UUID $want)."
    if [[ -d "$dsyms/$base.dSYM" ]]; then
      warn "Two Mach-O files named $base; keeping the first one's dSYM."
      continue
    fi
    # dsymutil names the dSYM's DWARF file after its input: give it the
    # shipped name, not "<name>.unstripped".
    rm -f "$work/link/$base"
    ln "$source" "$work/link/$base" 2> /dev/null || cp "$source" "$work/link/$base"
    # Quiet: with symbol_level = 0 it would warn "no debug symbols" for each.
    xcrun dsymutil -q -o "$dsyms/$base.dSYM" "$work/link/$base"
    rm -f "$work/link/$base"
    got="$(uuids_of "$dsyms/$base.dSYM/Contents/Resources/DWARF/$base")"
    [[ "$want" == "$got" ]] || fail "The dSYM of $base has UUID $got, not $want."
    echo "$want ${file#"$out"/}" >> "$dsyms/UUIDS.txt"
    made=$((made + 1))
  done < "$list"
  [[ -d "$dsyms/Chromium Framework.dSYM" ]] || fail "No dSYM for Chromium Framework."
  echo "$made dSYMs, $missing Mach-O files without one"
  cat "$dsyms/UUIDS.txt"
  du -sh "$dsyms"
  zip="$dest/$name"
  (cd "$dsyms" && ditto -c -k --sequesterRsrc . "$zip")
  (cd "$dest" && shasum -a 256 "$name" > "$name.sha256")
  rm -rf "$work"
  ls -lh "$dest"
}

# publish: uploads what pack made to the engine's release (the one
# chromium-engine-ci.sh publish just created or updated), in CI only.
publish() {
  local dir="${RUNNER_TEMP:-/tmp}/engine-symbols" name tag assets repo="${GH_REPO:-${GITHUB_REPOSITORY:-}}"
  [[ "${GITHUB_ACTIONS:-}" == true && -n "$repo" && "$repo" == "${GITHUB_REPOSITORY:-}" ]] ||
    fail "publish runs only in the engine workflow, to its own repository; see sydora/docs/ENGINE.md for a local build."
  name="$(symbols_name)"
  tag="$("$ROOT/scripts/fetch-chromium-engine.sh" --tag)"
  (cd "$dir" && shasum -a 256 -c "$name.sha256")
  gh release view "$tag" --repo "$repo" > /dev/null || fail "No release $tag to add the symbols to."
  gh release upload "$tag" "$dir/$name" "$dir/$name.sha256" --repo "$repo" --clobber
  assets="$(gh release view "$tag" --repo "$repo" --json assets --jq '.assets[].name')"
  grep -qxF "$name" <<< "$assets" || fail "The release has no asset named $name."
  echo "Published $name to $tag"
}

# fetch [tag] [dir]: the dSYMs of an engine release, checked against their
# .sha256, unzipped into <dir> (default Vendor/engine-symbols/<tag>).
fetch() {
  local tag="${1:-}" dir="${2:-}" repo version name base expected
  # shellcheck source=/dev/null
  source "$ROOT/sydora/engine.lock"
  repo="${ENGINE_REPO:?sydora/engine.lock has no ENGINE_REPO}"
  tag="${tag:-$ENGINE_TAG}"
  [[ "$tag" =~ ^engine-([0-9.]+)-[0-9a-f]+$ ]] || fail "Not an engine tag: $tag"
  version="${BASH_REMATCH[1]}"
  name="$(CHROMIUM_VERSION="$version" symbols_name)"
  dir="${dir:-$ROOT/Vendor/engine-symbols/$tag}"
  base="https://github.com/$repo/releases/download/$tag"
  mkdir -p "$dir"
  echo "Downloading $base/$name"
  if ! curl -fL --progress-bar -o "$dir/$name.part" "$base/$name"; then
    rm -f "$dir/$name.part"
    fail "Release $tag has no $name: engines built before the symbols were published have none."
  fi
  mv "$dir/$name.part" "$dir/$name"
  expected="$(curl -fsSL "$base/$name.sha256" | awk '{ print $1 }')"
  [[ "$expected" =~ ^[0-9a-f]{64}$ ]] || fail "No SHA-256 for $name"
  echo "$expected  $dir/$name" | shasum -a 256 -c -
  ditto -x -k "$dir/$name" "$dir"
  rm -f "$dir/$name"
  cat "$dir/UUIDS.txt"
  echo "dSYMs of $tag in $dir"
}

case "${1:-}" in
  pack) pack "${2:-}" "${3:-}" ;;
  publish) publish ;;
  fetch) fetch "${2:-}" "${3:-}" ;;
  *)
    echo "usage: $0 pack [out dir] [dest dir] | publish | fetch [tag] [dir]" >&2
    exit 2
    ;;
esac
