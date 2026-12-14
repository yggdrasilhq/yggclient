#!/data/data/com.termux/files/usr/bin/bash
# Daily auto-update, run by the Termux job scheduler (registered at boot by
# termux-boot-sync-jobs.sh). Pulls the yggclient checkout and installs the
# latest verified yggsync release. One run at a time; bounded in time.
set -euo pipefail
ENV_FILE="${YGG_CLIENT_ENV:-$HOME/.config/ygg_client.env}"
if [[ -f "$ENV_FILE" ]]; then
  set -a
  source "$ENV_FILE"
  set +a
fi
SCRIPT_DIR_SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCK="$HOME/.local/state/ygg_client/auto-update.lock"
mkdir -p "$(dirname "$LOCK")"
exec 9>"$LOCK"
flock -n 9 || exit 0
timeout 900 bash "$SCRIPT_DIR_SELF/update-public-stack.sh"
