#!/usr/bin/env bash
# Installs a pre-push hook that runs sydora/dev/check-public.sh, so nothing
# personal or secret leaves this clone. One hook serves every worktree.
#
#   sydora/dev/install-hooks.sh                   public check (default)
#   SYDORA_PRIVATE=1 sydora/dev/install-hooks.sh  secrets only, for a
#                                                 private fork that commits
#                                                 its own identity
#
# The hook uses the checked-out branch's check-public.sh, or main's when the
# branch is older than sydora/dev/ (e.g. one started before a fork split).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$(cd "$ROOT" && cd "$(git rev-parse --git-common-dir)" && pwd)/hooks/pre-push"
PRIVATE="${SYDORA_PRIVATE:-0}"
mkdir -p "$(dirname "$HOOK")"
cat > "$HOOK" <<HOOKEOF
#!/usr/bin/env bash
# Installed by sydora/dev/install-hooks.sh (SYDORA_PRIVATE=$PRIVATE).
root="\$(git rev-parse --show-toplevel)"
script="\$root/sydora/dev/check-public.sh"
if [[ ! -f "\$script" ]]; then
  script="\$(mktemp)"; trap 'rm -f "\$script"' EXIT
  git show main:sydora/dev/check-public.sh > "\$script" ||
    { echo "pre-push: no sydora/dev/check-public.sh here or on main" >&2; exit 1; }
fi
SYDORA_PRIVATE=$PRIVATE bash "\$script"
HOOKEOF
chmod +x "$HOOK"
echo "Installed $HOOK ($([[ $PRIVATE == 1 ]] && echo "secrets only" || echo "public check"))"
