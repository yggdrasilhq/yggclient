#!/usr/bin/env bash
# shift-sync.sh against stand-in zfs and ssh commands: what it sends and, above
# all, what it deletes when the remote answers, answers "nothing", or does not answer.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"

cat > "$tmp/bin/zfs" <<'S'
#!/usr/bin/env bash
side="${SIDE:-local}"
echo "$side $*" >> "$T/calls"
case "$1" in
  list)
    ds="${!#}"
    if [[ "$*" != *snapshot* ]]; then
      [[ "$side" == remote && -e "$T/no-pool" ]] && { echo "cannot open '$ds': no such pool" >&2; exit 1; }
      echo "$ds"; exit 0
    fi
    [[ -e "$T/$side.snaps" ]] || { echo "cannot open '$ds': dataset does not exist" >&2; exit 1; }
    sed "s#^#$ds@#" "$T/$side.snaps" ;;
  send) echo stream ;;
  recv) cat > /dev/null ;;
esac
S
cat > "$tmp/bin/ssh" <<'S'
#!/usr/bin/env bash
while [[ "$1" == -* ]]; do shift; done
shift
[[ -e "$T/down" ]] && { echo "ssh: connection timed out" >&2; exit 255; }
[[ -e "$T/list-fails" && "$*" == *snapshot* ]] && { echo "cannot open: I/O error" >&2; exit 1; }
SIDE=remote exec "$@"
S
chmod +x "$tmp/bin/"*

fails=0
sync() { # $@ = local snapshots, then --, then remote ones ("none" = no such dataset)
  rm -f "$tmp"/{calls,local.snaps,remote.snaps}; : > "$tmp/calls"; : > "$tmp/local.snaps"
  while [[ "$1" != -- ]]; do echo "$1" >> "$tmp/local.snaps"; shift; done; shift
  [[ "${1:-}" == none ]] || { : > "$tmp/remote.snaps"; for s in "$@"; do echo "$s" >> "$tmp/remote.snaps"; done; }
  T="$tmp" PATH="$tmp/bin:$PATH" SHIFT_AUTO_RECONCILE="${RECONCILE:-1}" SHIFT_SEND_FLAGS=-c SHIFT_RECV_FLAGS=-u \
    "$here/scripts/zfs/shift-sync.sh" push --remote h --src p/src --dst q/dst --no-recursive > "$tmp/out" 2>&1
}
check() { # description, then a command
  local what="$1"; shift
  if "$@"; then echo "ok   $what"; else echo "FAIL $what"; sed 's/^/     /' "$tmp/out" "$tmp/calls"; fails=$((fails + 1)); fi
}
called() { grep -qE -- "$1" "$tmp/calls"; }
not() { ! "$@"; }

check "a shared snapshot is used as the base" sync shift-1 shift-2 -- shift-1 shift-2
check "  the newest one" called 'send -c -I @shift-2 '
check "  and nothing is deleted" not called destroy

touch "$tmp/down"
check "a remote that does not answer fails the run" not sync shift-1 -- shift-1
check "  nothing is sent" not called send
check "  nothing is deleted" not called destroy
rm "$tmp/down"

touch "$tmp/list-fails"
check "a listing that fails on the remote fails the run" not sync shift-1 -- shift-1
check "  nothing is sent or deleted" not called 'send|destroy'
rm "$tmp/list-fails"

touch "$tmp/no-pool"
check "a remote without its pool fails the run" not sync shift-1 -- none
check "  nothing is sent" not called send
rm "$tmp/no-pool"

check "a first run sends everything" sync shift-1 -- none
check "  as a full stream" called 'send -c p/src@'

check "a snapshot made by hand on both sides is a base too" sync by-hand shift-9 -- by-hand shift-1
check "  so the remote keeps its history" called 'send -c -I @by-hand '
check "  and nothing is deleted" not called destroy

check "with nothing shared, reconciling still clears the remote" sync shift-9 -- shift-1 shift-2
check "  every stale one" called 'remote destroy q/dst@shift-2'
RECONCILE=0
check "without reconciling it stops instead" not sync shift-9 -- shift-1
check "  and deletes nothing" not called destroy

((fails == 0)) && echo "all passed" || { echo "$fails failed"; exit 1; }
