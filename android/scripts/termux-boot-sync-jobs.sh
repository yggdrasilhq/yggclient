#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail

ENV_FILE="${YGG_CLIENT_ENV:-$HOME/.config/ygg_client.env}"
if [[ -f "$ENV_FILE" ]]; then
  set -a
  source "$ENV_FILE"
  set +a
fi

# This script is intended to be run by Termux:Boot
# It re-registers the periodic sync job(s) through yggsync itself.

# Location of the main yggclient repository.
SCRIPT_DIR_SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
YGG_CLIENT_DIR_DEFAULT="$(cd "$SCRIPT_DIR_SELF/../.." && pwd)"
YGG_CLIENT_DIR="${YGG_CLIENT_DIR:-$YGG_CLIENT_DIR_DEFAULT}"
YGG_BIN="${YGG_BIN:-$HOME/.local/bin/yggsync}"
CONFIG="${YGG_SYNC_CONFIG:-$HOME/.config/ygg_sync.toml}"
RUNTIME="${YGG_SYNC_RUNTIME:-$HOME/.config/yggsync.runtime.toml}"

# Log file for boot script actions
BOOT_LOG="$HOME/.local/state/ygg_client/termux-boot.log"
mkdir -p "$(dirname "$BOOT_LOG")"
echo "$(date '+%Y-%m-%d %H:%M:%S') - Termux:Boot script started." >> "$BOOT_LOG"

AUTO_UPDATE="${YGG_AUTO_UPDATE:-1}"
UPDATE_SCRIPT="$YGG_CLIENT_DIR/android/scripts/update-public-stack.sh"

# Wait a bit for network connectivity and Termux API to potentially establish
sleep 30

if [[ "$AUTO_UPDATE" == "1" && "${YGG_SKIP_UPDATE_ONCE:-0}" != "1" && -x "$UPDATE_SCRIPT" ]]; then
  echo "$(date '+%Y-%m-%d %H:%M:%S') - Running auto-update step..." >> "$BOOT_LOG"
  bash "$YGG_CLIENT_DIR/android/scripts/auto-update-job.sh" || echo "$(date '+%Y-%m-%d %H:%M:%S') - Auto-update step failed." >> "$BOOT_LOG"
fi

OBSIDIAN_PERIOD_MS="${YGG_OBSIDIAN_PERIOD_MS:-${YGG_FAST_PERIOD_MS:-10800000}}"
BULK_PERIOD_MS="${YGG_BULK_PERIOD_MS:-43200000}"
if [ ! -x "$YGG_BIN" ]; then
  echo "$(date '+%Y-%m-%d %H:%M:%S') - yggsync binary missing at $YGG_BIN" >> "$BOOT_LOG"
  exit 1
fi
echo "$(date '+%Y-%m-%d %H:%M:%S') - Reinstalling scheduled yggsync jobs..." >> "$BOOT_LOG"
"$YGG_BIN" android install-jobs \
  -config "$CONFIG" \
  -runtime "$RUNTIME" \
  -obsidian-period-ms "$OBSIDIAN_PERIOD_MS" \
  -bulk-period-ms "$BULK_PERIOD_MS" >> "$BOOT_LOG" 2>&1

echo "$(date '+%Y-%m-%d %H:%M:%S') - Sync jobs registration finished." >> "$BOOT_LOG"

# Keep the device current between reboots: a daily job (unmetered network)
# pulls this checkout and installs the latest verified yggsync release.
# Set YGG_AUTO_UPDATE=0 to opt out; the job is then cancelled.
AUTO_UPDATE_JOB_ID="${YGG_AUTO_UPDATE_JOB_ID:-103}"
if [[ "$AUTO_UPDATE" == "1" ]]; then
  timeout 30 termux-job-scheduler --job-id "$AUTO_UPDATE_JOB_ID" \
    --script "$YGG_CLIENT_DIR/android/scripts/auto-update-job.sh" \
    --period-ms 86400000 --network unmetered --persisted true >> "$BOOT_LOG" 2>&1 \
    || echo "$(date '+%Y-%m-%d %H:%M:%S') - Auto-update job registration failed." >> "$BOOT_LOG"
else
  timeout 30 termux-job-scheduler --cancel --job-id "$AUTO_UPDATE_JOB_ID" >> "$BOOT_LOG" 2>&1 || true
fi

# Gentle offline reminder when no successful backup has completed in N days
# (default: 5 days, repeat cooldown 72h). Uses --network none so it still fires
# while VPN / backup network is turned off to save battery.
SYNC_REMINDER="${YGG_SYNC_REMINDER:-1}"
SYNC_REMINDER_JOB_ID="${YGG_SYNC_REMINDER_JOB_ID:-105}"
if [[ "$SYNC_REMINDER" == "1" ]]; then
  timeout 30 termux-job-scheduler --job-id "$SYNC_REMINDER_JOB_ID" \
    --script "$YGG_CLIENT_DIR/android/scripts/stale-sync-reminder.sh" \
    --period-ms 86400000 --network none --persisted true >> "$BOOT_LOG" 2>&1 \
    || echo "$(date '+%Y-%m-%d %H:%M:%S') - Stale-sync reminder job registration failed." >> "$BOOT_LOG"
else
  timeout 30 termux-job-scheduler --cancel --job-id "$SYNC_REMINDER_JOB_ID" >> "$BOOT_LOG" 2>&1 || true
fi
