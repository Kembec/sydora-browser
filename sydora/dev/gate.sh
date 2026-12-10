#!/usr/bin/env bash
# Fast quality gate: tier 1 of sydora/docs/QUALITY.md. The self-test suites
# that are deterministic and need no window focus, each in its own launch,
# against the last build (App/build.sh first). Every suite runs even after a
# failure, so one run shows all of them; the gate passes only when every
# suite ends "DONE failures=0". CI runs exactly this.
#
#   sydora/dev/gate.sh             every gate suite
#   sydora/dev/gate.sh --list      print the suites
#   TIMEOUT=300 sydora/dev/gate.sh seconds per suite (default 300)
#
# A suite belongs here only if it passes on a shared CI runner without focus,
# dedicated hardware or long runs. Focus-dependent and long checks belong to
# tiers 2-4 (QUALITY.md); never add one here behind an exception.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

SUITES=(
  # Migration, per-profile isolation (separate user data, re-encrypted
  # cookies), Library.json across a restart, Chromium session files.
  --import-test
  # Tab identity per profile and space; no duplicate tabs at launch.
  --identity-test
  # Live Folders lifecycle, sharing and limits against a fake GitHub
  # (sydora/docs/PERFORMANCE-CONSTITUTION.md rules 1, 2, 13, 14).
  --livefolders-test
)

if [[ "${1:-}" == "--list" ]]; then
  printf '%s\n' "${SUITES[@]}"
  exit 0
fi

failed=()
for suite in "${SUITES[@]}"; do
  echo "== gate: $suite"
  log="$ROOT/App/build/gate${suite}.log"
  if LOG="$log" TIMEOUT="${TIMEOUT:-300}" "$ROOT/sydora/dev/selftest.sh" "$suite"; then
    echo "== gate: $suite PASS"
  else
    echo "== gate: $suite FAIL (log: $log)"
    # The self-test's data folder is the same for every checkout: a second
    # self-test hands its launch to the one already running and tests nothing.
    if grep -q "Opening in existing browser session" "$log" 2>/dev/null; then
      echo "   another self-test was already running; run the gate again when it ends"
    fi
    failed+=("$suite")
  fi
done

if ((${#failed[@]})); then
  echo "Fast quality gate: FAIL (${failed[*]})"
  exit 1
fi
echo "Fast quality gate: PASS (${#SUITES[@]} suites)"
