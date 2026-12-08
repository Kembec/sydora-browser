#!/usr/bin/env bash
# Builds Sydora (debug, ad hoc unless your identity signs) and runs it with a
# data folder of its own, so a development build never opens, migrates or
# writes your everyday profile.
#
#   sydora/dev/run.sh                 build and run
#   sydora/dev/run.sh --no-build      run the last build
#   sydora/dev/run.sh --fresh         start from an empty data folder
#   sydora/dev/run.sh -- <app args>   pass arguments to the app
#
# Data: ${SYDORA_DEV_DATA:-~/Library/Application Support/Sydora Dev Data}
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
build=1; fresh=0; args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-build) build=0 ;;
    --fresh) fresh=1 ;;
    --) shift; args=("$@"); break ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done
# shellcheck source=../identity.env
source "$ROOT/sydora/identity.env"
DATA="${SYDORA_DEV_DATA:-$HOME/Library/Application Support/Sydora Dev Data}"
[[ "$DATA" != "$HOME/Library/Application Support/$NAME" ]] ||
  { echo "SYDORA_DEV_DATA points at the everyday data folder; refusing" >&2; exit 1; }
if [[ $build == 1 ]]; then CONFIG="${CONFIG:-debug}" "$ROOT/App/build.sh" >/dev/null; fi
APP="$ROOT/App/build/$NAME.app"
[[ -x "$APP/Contents/MacOS/$NAME" ]] || { echo "No build at $APP" >&2; exit 1; }
if [[ $fresh == 1 ]]; then rm -rf "$DATA"; fi
mkdir -p "$DATA"
echo "Running $APP"
echo "Data:   $DATA"
OPENARCH_DATA_DIR="$DATA" exec "$APP/Contents/MacOS/$NAME" ${args[@]+"${args[@]}"}
