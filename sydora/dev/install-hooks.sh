#!/usr/bin/env bash
# Installs a pre-push hook that runs check-public.sh, so nothing personal or
# secret leaves this clone. In a private fork, set SYDORA_PRIVATE=1 in the
# hook's environment (the private fork's own install script does).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="$(git -C "$ROOT" rev-parse --git-path hooks)/pre-push"
cat > "$HOOK" <<HOOKEOF
#!/usr/bin/env bash
# Installed by sydora/dev/install-hooks.sh
exec "\$(git rev-parse --show-toplevel)/sydora/dev/check-public.sh"
HOOKEOF
chmod +x "$HOOK"
echo "Installed $HOOK"
