#!/usr/bin/env bash
# Software bill of materials of the repository (SPDX JSON by default), made
# with syft. syft is used only at the pinned version below: from PATH when it
# is exactly that version, else downloaded from anchore/syft's release and
# checked against the SHA-256 pinned here before it runs.
#
#   sydora/scripts/sbom.sh [--out FILE] [--format spdx-json|cyclonedx-json]
#                          [--tools DIR] [--dir SOURCE]
#
#   --out      default sbom.spdx.json (or sbom.cdx.json)
#   --tools    where to put the downloaded syft (default: a temporary folder)
#   --dir      what to scan (default: the repository)
# Exit 1: download, checksum or scan failed; 2: usage.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

# Pin: version and SHA-256 of each release archive. Taken from the release's
# syft_<v>_checksums.txt and cross-checked with GitHub's asset digests.
SYFT_VERSION="1.57.2"
syft_sha256() {  # <os_arch>
  case "$1" in
    linux_amd64)  echo ad92bd3ec1b94a3df01d4d0aec199afa9c42b72e86da436ff5f837914d32706b ;;
    linux_arm64)  echo 8efe605309c98798e1ee0cffdcf8c05ca26819b4cd44c0b03650f1e963e9bdb6 ;;
    darwin_amd64) echo 73c6100bc43fbcc1c99aed3428d859c6289c4076be7e296dde7e427324c15908 ;;
    darwin_arm64) echo 38afbcc03a9d9afac2d7572432fd2c435e051e03930582ea90f4710ffb515224 ;;
    *) return 1 ;;
  esac
}

format="spdx-json"; out=""; tools=""; src="$ROOT"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --out) out="${2:?}"; shift ;;
    --format) format="${2:?}"; shift ;;
    --tools) tools="${2:?}"; shift ;;
    --dir) src="${2:?}"; shift ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) echo "sbom: unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
case "$format" in
  spdx-json) out="${out:-sbom.spdx.json}" ;;
  cyclonedx-json) out="${out:-sbom.cdx.json}" ;;
  *) echo "sbom: format is spdx-json or cyclonedx-json" >&2; exit 2 ;;
esac
[[ -d "$src" ]] || { echo "sbom: no such directory: $src" >&2; exit 2; }

sha256_of() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | awk '{print $1}'; }

syft_bin=""
if command -v syft >/dev/null 2>&1 && [[ "$(syft version 2>/dev/null | awk '/^Version:/ {print $2}')" == "$SYFT_VERSION" ]]; then
  syft_bin="$(command -v syft)"
else
  case "$(uname -s)" in Linux) os=linux ;; Darwin) os=darwin ;; *) echo "sbom: unsupported OS" >&2; exit 1 ;; esac
  case "$(uname -m)" in x86_64|amd64) arch=amd64 ;; arm64|aarch64) arch=arm64 ;; *) echo "sbom: unsupported CPU" >&2; exit 1 ;; esac
  want="$(syft_sha256 "${os}_$arch")" || { echo "sbom: no pinned syft for ${os}_$arch" >&2; exit 1; }
  cleanup=""
  if [[ -z "$tools" ]]; then tools="$(mktemp -d)"; cleanup="$tools"; fi
  # Removed on exit only when this script made the folder.
  trap '[[ -z "$cleanup" ]] || rm -rf "$cleanup"' EXIT
  mkdir -p "$tools/dl"
  archive="syft_${SYFT_VERSION}_${os}_$arch.tar.gz"
  curl -fsSL --proto '=https' --tlsv1.2 -o "$tools/dl/$archive" \
    "https://github.com/anchore/syft/releases/download/v$SYFT_VERSION/$archive"
  got="$(sha256_of "$tools/dl/$archive")"
  [[ "$got" == "$want" ]] || { echo "sbom: SHA-256 of $archive is $got, pinned $want: not running it" >&2; exit 1; }
  tar -xzf "$tools/dl/$archive" -C "$tools/dl" syft
  syft_bin="$tools/dl/syft"
fi

# The repository's own content (no build output, no other agents' scratch).
"$syft_bin" scan "dir:$src" --quiet \
  --exclude './**/.build/**' --exclude './**/build/**' --exclude './**/target/**' \
  --exclude './Vendor/**' --exclude './**/node_modules/**' --exclude './.git/**' \
  --source-name "$(basename "$src")" \
  -o "$format=$out"
echo "sbom: $out ($format, syft $SYFT_VERSION)"
