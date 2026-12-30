#!/usr/bin/env bash
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/home/.local/state/yggsync" "$tmp/home/.local/state/ygg_client" "$tmp/home/.config"
cat > "$tmp/bin/termux-notification" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$HOME/notif.calls"
EOF
cat > "$tmp/bin/termux-notification-remove" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$HOME/notif.remove"
EOF
chmod +x "$tmp/bin/"* "$repo/android/scripts/stale-sync-reminder.sh"

export HOME="$tmp/home" PATH="$tmp/bin:$PATH"
script="$repo/android/scripts/stale-sync-reminder.sh"
log="$HOME/.local/state/yggsync/bulk.log"

# Anchor: 2026-12-30 06:00:00 UTC = 1798610400
base=1798610400

# 1. Brand-new install with no log: records first_seen, sends NO notification.
YGG_REMINDER_NOW_EPOCH="$base" bash "$script"
test ! -s "$HOME/notif.calls"
grep -q "^first_seen_epoch=$base$" "$HOME/.local/state/ygg_client/stale-sync-reminder.state"

# 2. Recent successful sync (2 days ago): sends NO notification, clears any old one.
printf '2026/12/28 06:00:00 summary ok=5 failed=0 duration=4m12s\n' > "$log"
YGG_REMINDER_NOW_EPOCH="$base" bash "$script"
test ! -s "$HOME/notif.calls"
grep -q '^yggsync-stale$' "$HOME/notif.remove"

# 3. Overdue sync (6 days ago): sends ONE low-priority notification with time & battery estimate.
: > "$HOME/notif.remove"
printf '2026/12/24 06:00:00 summary ok=5 failed=0 duration=4m12s\n' > "$log"
YGG_REMINDER_NOW_EPOCH="$base" bash "$script"
test "$(wc -l < "$HOME/notif.calls")" -eq 1
grep -q 'Backup overdue (6d since last sync)' "$HOME/notif.calls"
grep -q 'min, ~' "$HOME/notif.calls"
grep -q '% battery' "$HOME/notif.calls"
grep -q -- '--priority low' "$HOME/notif.calls"
grep -q -- '--alert-once' "$HOME/notif.calls"

# 4. Within 72h cooldown (1 day later): does NOT spam a second notification.
YGG_REMINDER_NOW_EPOCH=$(( base + 86400 )) bash "$script"
test "$(wc -l < "$HOME/notif.calls")" -eq 1

# 5. After 72h cooldown (3 days later = 9 days overdue): sends a repeat reminder.
YGG_REMINDER_NOW_EPOCH=$(( base + 259200 )) bash "$script"
test "$(wc -l < "$HOME/notif.calls")" -eq 2
grep -q 'Backup overdue (9d since last sync)' "$HOME/notif.calls"

# 6. After a fresh sync completes: clears notification and resets cooldown state.
printf '2026/12/30 05:50:00 summary ok=6 failed=0 duration=3m00s\n' >> "$log"
YGG_REMINDER_NOW_EPOCH=$(( base + 259200 )) bash "$script"
grep -q '^yggsync-stale$' "$HOME/notif.remove"
grep -q '^last_notified_epoch=0$' "$HOME/.local/state/ygg_client/stale-sync-reminder.state"

# 7. Opt-out disables notifications.
: > "$HOME/notif.calls"
printf 'YGG_SYNC_REMINDER=0\n' > "$HOME/.config/ygg_client.env"
YGG_REMINDER_NOW_EPOCH=$(( base + 864000 )) bash "$script"
test ! -s "$HOME/notif.calls"

echo 'Android stale-sync reminder tests passed'
