#!/usr/bin/env bash
# Fails if the tracked files contain secrets or personal data. Run by CI and
# by the pre-push hook (install-hooks.sh).
#
# Two lists of patterns (extended regular expressions, one per line):
#   - built in below: keys, certificates, tokens, browser data, home paths;
#   - personal, NEVER committed: ~/.config/sydora/leak-patterns.txt
#     (your email, Apple team id, certificate name, employer, profile names…).
# A private fork that is allowed to contain them runs with SYDORA_PRIVATE=1,
# which checks secrets only.
set -uo pipefail
# The repository this script lives in; for a copy run by the pre-push hook
# (from main, on a branch that predates sydora/dev/), the current one.
ROOT="$(git -C "$(dirname "$0")" rev-parse --show-toplevel 2>/dev/null || git rev-parse --show-toplevel)"
cd "$ROOT" || exit 1
PERSONAL="${SYDORA_LEAK_PATTERNS:-$HOME/.config/sydora/leak-patterns.txt}"
found=0
report() { printf '\033[31mleak\033[0m %s\n' "$*"; found=1; }

# Files that must never be tracked (a private fork may track its identity).
never='(\.p12$|\.pem$|\.key$|\.mobileprovision$|\.cer$|_ed25519$|_rsa$|id_ecdsa$|\.env\.local$|identity\.local\.env$|/Cookies$|Login Data|Web Data|History\.sqlite|Library\.json$|\.sqlite3?$)'
while IFS= read -r f; do
  [[ "${SYDORA_PRIVATE:-0}" == 1 && "$f" == sydora/identity.local.env ]] && continue
  report "file: $f"
done < <(git ls-files | grep -E -i "$never" || true)

# Secret-looking content in tracked text files.
secrets='(-----BEGIN [A-Z ]*PRIVATE KEY-----|gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{40,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,}|sk-ant-[A-Za-z0-9_-]{20,}|sk-[A-Za-z0-9]{32,})'
while IFS= read -r hit; do report "secret: $hit"; done < <(git grep -I -n -E "$secrets" -- . ':!*.lock' 2>/dev/null | cut -c1-160 || true)

if [[ "${SYDORA_PRIVATE:-0}" != 1 ]]; then
  # Absolute home paths of a real user (examples use /Users/someone).
  while IFS= read -r hit; do report "home path: $hit"; done < <(git grep -I -n -E '/Users/[a-z][a-z0-9_.-]+/' -- . 2>/dev/null \
    | grep -v -E '/Users/(someone|you|me|example|runner|USER|<[a-z]+>)/' | cut -c1-160 || true)
  if [[ -f "$PERSONAL" ]]; then
    while IFS= read -r pattern; do
      [[ -z "$pattern" || "$pattern" == \#* ]] && continue
      while IFS= read -r hit; do report "personal ($pattern): $hit"; done < <(git grep -I -n -i -E -e "$pattern" -- . 2>/dev/null | cut -c1-160 || true)
      while IFS= read -r hit; do report "personal ($pattern) in history: $hit"; done < <(git log --all --format='%h %an <%ae> %cn <%ce>' | grep -i -E -e "$pattern" | head -3 || true)
    done < "$PERSONAL"
  else
    echo "note: no $PERSONAL; only built-in patterns checked" >&2
  fi
fi

if [[ $found == 1 ]]; then echo "check-public: FAILED"; exit 1; fi
echo "check-public: clean"
