#!/data/data/com.termux/files/usr/bin/bash
# Notify the user gently when no successful backup has completed in several days.
# Intended to run daily via termux-job-scheduler (Job 105, --network none).
# Requires no python3 or external packages beyond coreutils, awk, and termux-api.
set -euo pipefail

ENV_FILE="${YGG_CLIENT_ENV:-$HOME/.config/ygg_client.env}"
if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

ENABLED="${YGG_SYNC_REMINDER:-1}"
NOTIF_ID="${YGG_SYNC_REMINDER_ID:-yggsync-stale}"
AFTER_DAYS="${YGG_SYNC_REMINDER_AFTER_DAYS:-5}"
COOLDOWN_HOURS="${YGG_SYNC_REMINDER_COOLDOWN_HOURS:-72}"
NETWORK_HINT="${YGG_SYNC_REMINDER_NETWORK_HINT:-Wi-Fi/VPN}"
STATE_DIR="${YGG_CLIENT_STATE_DIR:-$HOME/.local/state/ygg_client}"
STATE_FILE="$STATE_DIR/stale-sync-reminder.state"
LOG_FILES="${YGG_SYNC_REMINDER_LOGS:-$HOME/.local/state/yggsync/bulk.log}"
NOW_EPOCH="${YGG_REMINDER_NOW_EPOCH:-$(date -u +%s)}"

mkdir -p "$STATE_DIR"

remove_notification() {
  if command -v termux-notification-remove >/dev/null 2>&1; then
    termux-notification-remove "$NOTIF_ID" >/dev/null 2>&1 || true
  fi
}

if [[ "$ENABLED" != "1" ]]; then
  remove_notification
  exit 0
fi

# Parse a Go duration string like "1h2m3.4s", "12m34s", "12.3s", "500ms" into integer seconds.
parse_duration_seconds() {
  local raw="${1:-}"
  if [[ -z "$raw" ]]; then
    echo 0
    return
  fi
  awk -v s="$raw" 'BEGIN {
    total = 0
    while (match(s, /[0-9]+(\.[0-9]+)?(h|m|s|ms|us|ns)/)) {
      tok = substr(s, RSTART, RLENGTH)
      s = substr(s, RSTART + RLENGTH)
      match(tok, /[a-z]+$/)
      val = substr(tok, 1, RSTART - 1) + 0
      unit = substr(tok, RSTART)
      if (unit == "h") total += val * 3600
      else if (unit == "m") total += val * 60
      else if (unit == "s") total += val
      else if (unit == "ms") total += val / 1000
    }
    printf "%d\n", (total > 0 && total < 1) ? 1 : int(total + 0.5)
  }'
}

# Read last successful sync timestamp (UTC) and duration from configured log files.
last_ok_epoch=0
last_ok_dur_s=0
for log_path in $LOG_FILES; do
  [[ -f "$log_path" ]] || continue
  line="$(awk '
    /^[0-9]{4}\/[0-9]{2}\/[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} summary ok=[1-9][0-9]* failed=0/ {
      last = $0
    }
    END { if (last != "") print last }
  ' "$log_path")"
  [[ -n "$line" ]] || continue

  ts_raw="$(printf '%s\n' "$line" | awk '{print $1 " " $2}' | tr '/' '-')"
  epoch="$(date -u -d "$ts_raw" +%s 2>/dev/null || echo 0)"
  if [[ "$epoch" -gt "$last_ok_epoch" ]]; then
    last_ok_epoch="$epoch"
    dur_raw="$(printf '%s\n' "$line" | sed -n 's/.*duration=\([^ ]*\).*/\1/p')"
    last_ok_dur_s="$(parse_duration_seconds "$dur_raw")"
  fi
done

# Load state: last_notified_epoch and first_seen_epoch.
last_notified_epoch=0
first_seen_epoch=0
if [[ -f "$STATE_FILE" ]]; then
  last_notified_epoch="$(awk -F= '/^last_notified_epoch=/{print $2}' "$STATE_FILE" | tail -n 1 || echo 0)"
  first_seen_epoch="$(awk -F= '/^first_seen_epoch=/{print $2}' "$STATE_FILE" | tail -n 1 || echo 0)"
fi
[[ "$last_notified_epoch" =~ ^[0-9]+$ ]] || last_notified_epoch=0
[[ "$first_seen_epoch" =~ ^[0-9]+$ ]] || first_seen_epoch=0

save_state() {
  local ln="$1" fs="$2"
  cat > "$STATE_FILE" <<EOF
last_notified_epoch=$ln
first_seen_epoch=$fs
EOF
}

# On a brand-new install with no completed sync yet, start the clock now instead of alerting immediately.
if [[ "$last_ok_epoch" -eq 0 ]]; then
  if [[ "$first_seen_epoch" -eq 0 ]]; then
    save_state 0 "$NOW_EPOCH"
    exit 0
  fi
  ref_epoch="$first_seen_epoch"
  has_baseline=0
else
  ref_epoch="$last_ok_epoch"
  has_baseline=1
  if [[ "$first_seen_epoch" -ne 0 ]]; then
    first_seen_epoch=0
  fi
fi

age_s=$(( NOW_EPOCH - ref_epoch ))
if [[ "$age_s" -lt 0 ]]; then
  age_s=0
fi
threshold_s=$(( AFTER_DAYS * 86400 ))

# If synced within the threshold, clear any stale notification and reset cooldown.
if [[ "$age_s" -lt "$threshold_s" ]]; then
  remove_notification
  if [[ "$last_notified_epoch" -ne 0 || "$first_seen_epoch" -ne 0 ]]; then
    save_state 0 "$first_seen_epoch"
  fi
  exit 0
fi

# Respect repeat cooldown so reminders stay gentle and non-annoying.
cooldown_s=$(( COOLDOWN_HOURS * 3600 ))
if [[ "$last_notified_epoch" -gt 0 && $(( NOW_EPOCH - last_notified_epoch )) -lt "$cooldown_s" ]]; then
  exit 0
fi

days_overdue=$(( age_s / 86400 ))

# Estimate catch-up time (minutes) and battery drain (%).
# Baseline uses historical duration when known, plus ~2 min per day of backlog.
if [[ "$last_ok_dur_s" -gt 0 ]]; then
  base_min=$(( (last_ok_dur_s + 59) / 60 ))
  if [[ "$base_min" -lt 2 ]]; then base_min=2; fi
  if [[ "$base_min" -gt 20 ]]; then base_min=20; fi
else
  base_min=4
fi

est_min_low=$(( base_min + days_overdue ))
est_min_high=$(( base_min + days_overdue * 2 ))
if [[ "$est_min_low" -lt 5 ]]; then est_min_low=5; fi
if [[ "$est_min_high" -lt $(( est_min_low + 3 )) ]]; then est_min_high=$(( est_min_low + 3 )); fi
if [[ "$est_min_low" -gt 45 ]]; then est_min_low=45; fi
if [[ "$est_min_high" -gt 60 ]]; then est_min_high=60; fi

# Typical phone Wi-Fi/VPN backup drain: ~1% per 6 min (low) to ~1% per 4 min (high).
est_bat_low=$(( (est_min_low + 5) / 6 ))
est_bat_high=$(( (est_min_high + 3) / 4 ))
if [[ "$est_bat_low" -lt 1 ]]; then est_bat_low=1; fi
if [[ "$est_bat_high" -lt $(( est_bat_low + 1 )) ]]; then est_bat_high=$(( est_bat_low + 1 )); fi

if [[ "$has_baseline" -eq 1 ]]; then
  title="Backup overdue (${days_overdue}d since last sync)"
else
  title="Backup hasn't completed yet (${days_overdue}d)"
fi
content="Turn on ${NETWORK_HINT} when convenient to catch up. Est: ~${est_min_low}-${est_min_high} min, ~${est_bat_low}-${est_bat_high}% battery. You can turn it off once done."

if command -v termux-notification >/dev/null 2>&1; then
  termux-notification \
    --id "$NOTIF_ID" \
    --title "$title" \
    --content "$content" \
    --priority low \
    --alert-once >/dev/null 2>&1 || true
fi

printf '%s - Sent stale-sync reminder: %s | %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$title" "$content" >> "$STATE_DIR/termux-boot.log" 2>/dev/null || true
save_state "$NOW_EPOCH" "$first_seen_epoch"
