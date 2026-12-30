#!/usr/bin/env bash
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home/.local/bin" "$tmp/home/.config"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/sleep"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$HOME/scheduler.calls"\n' > "$tmp/bin/termux-job-scheduler"
printf '#!/bin/sh\nexit 0\n' > "$tmp/home/.local/bin/yggsync"
chmod +x "$tmp/bin/"* "$tmp/home/.local/bin/yggsync"
export HOME="$tmp/home" PATH="$tmp/bin:$PATH"

# Initial installation skips the immediate update, but must register jobs 103 and 105.
YGG_SKIP_UPDATE_ONCE=1 bash "$repo/android/scripts/termux-boot-sync-jobs.sh"
grep -q -- '--job-id 103 .*--period-ms 86400000' "$HOME/scheduler.calls"
grep -q -- '--job-id 105 .*--period-ms 86400000 --network none' "$HOME/scheduler.calls"
test "$(wc -l < "$HOME/scheduler.calls")" -eq 2

# A persistent opt-out removes the job; a configured ID is honored.
: > "$HOME/scheduler.calls"
printf 'YGG_AUTO_UPDATE=0\nYGG_SYNC_REMINDER=0\n' > "$HOME/.config/ygg_client.env"
YGG_SKIP_UPDATE_ONCE=1 bash "$repo/android/scripts/termux-boot-sync-jobs.sh"
grep -Eq '^--[[:alpha:]]+ --job-id 103$' "$HOME/scheduler.calls"
grep -Eq '^--[[:alpha:]]+ --job-id 105$' "$HOME/scheduler.calls"
: > "$HOME/scheduler.calls"
printf 'YGG_AUTO_UPDATE=1\nYGG_AUTO_UPDATE_JOB_ID=777\nYGG_SYNC_REMINDER=1\nYGG_SYNC_REMINDER_JOB_ID=778\n' > "$HOME/.config/ygg_client.env"
YGG_SKIP_UPDATE_ONCE=1 bash "$repo/android/scripts/termux-boot-sync-jobs.sh"
grep -q -- '--job-id 777 .*--period-ms 86400000' "$HOME/scheduler.calls"
grep -q -- '--job-id 778 .*--period-ms 86400000 --network none' "$HOME/scheduler.calls"
echo 'Android update job registration passed'
