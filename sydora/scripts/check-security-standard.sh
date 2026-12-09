#!/usr/bin/env bash
# Checks that the security standard (sydora/security/STANDARD.md) is
# enforced by the code: registries, threats, Chromium exceptions, forbidden
# switches, the built-in extension's privileges, pinned dependencies and
# telemetry (sydora/tools/security_standard.py has the rules).
#   sydora/scripts/check-security-standard.sh [--root DIR]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
exec python3 -I "$ROOT/sydora/tools/security_standard.py" --root "$ROOT" "$@"
