#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SHIFT_PRUNE="$REPO_ROOT/scripts/zfs/shift-prune.sh"

TMPDIR_TEST="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_TEST"' EXIT

FAKE_BIN="$TMPDIR_TEST/bin"
mkdir -p "$FAKE_BIN"

# Fake zfs for local calls: reads/writes snapshot files in $TEST_STATE/local/<dataset>.snaps
cat > "$FAKE_BIN/zfs" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state_dir="${SHIFT_TEST_STATE:?}/local"
mkdir -p "$state_dir"

cmd="$1"; shift
case "$cmd" in
  list)
    # Parse flags; last arg is dataset
    dataset="${*: -1}"
    snap_file="$state_dir/${dataset//\//_}.snaps"
    if [[ ! -f "$snap_file" ]]; then
      echo "cannot open '$dataset': dataset does not exist" >&2
      exit 1
    fi
    if [[ "$*" == *"-t snapshot"* ]]; then
      while IFS= read -r s; do
        [[ -n "$s" ]] && printf '%s@%s\n' "$dataset" "$s"
      done < "$snap_file"
    else
      printf '%s\n' "$dataset"
    fi
    ;;
  destroy)
    target="$1"
    dataset="${target%%@*}"
    snap="${target#*@}"
    snap_file="$state_dir/${dataset//\//_}.snaps"
    printf '%s\n' "$target" >> "${SHIFT_TEST_STATE}/local_destroyed.log"
    grep -vxF "$snap" "$snap_file" > "${snap_file}.tmp" || true
    mv "${snap_file}.tmp" "$snap_file"
    ;;
  *)
    echo "unexpected local zfs cmd: $cmd $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$FAKE_BIN/zfs"

# Fake ssh for remote calls: strips -n and remote host, then dispatches zfs commands
# against $TEST_STATE/remote/<dataset>.snaps with programmable failure injection.
cat > "$FAKE_BIN/ssh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state_dir="${SHIFT_TEST_STATE:?}/remote"
mkdir -p "$state_dir"

while [[ $# -gt 0 ]]; do
  case "$1" in
    -n) shift ;;
    *@*) shift; break ;;
    *) shift ;;
  esac
done

cmd="$1"; shift # zfs
sub="$1"; shift

fail_if_configured() {
  local key="$1"
  local fail_file="${SHIFT_TEST_STATE}/fail_${key}"
  if [[ -f "$fail_file" ]]; then
    local remaining
    remaining="$(cat "$fail_file")"
    if [[ "$remaining" == "always" ]]; then
      echo "ssh: connect to host example.invalid: Connection timed out" >&2
      exit 255
    elif (( remaining > 0 )); then
      printf '%s' "$((remaining - 1))" > "$fail_file"
      echo "ssh: connect to host example.invalid: Connection timed out" >&2
      exit 255
    fi
  fi
}

case "$sub" in
  list)
    dataset="${*: -1}"
    ds_key="${dataset//\//_}"
    if [[ "$*" == *"-t snapshot"* ]]; then
      fail_if_configured "list_${ds_key}"
      snap_file="$state_dir/${ds_key}.snaps"
      if [[ ! -f "$snap_file" ]]; then
        echo "cannot open '$dataset': dataset does not exist" >&2
        exit 1
      fi
      while IFS= read -r s; do
        [[ -n "$s" ]] && printf '%s@%s\n' "$dataset" "$s"
      done < "$snap_file"
    else
      fail_if_configured "exists_${ds_key}"
      snap_file="$state_dir/${ds_key}.snaps"
      if [[ ! -f "$snap_file" ]]; then
        echo "cannot open '$dataset': dataset does not exist" >&2
        exit 1
      fi
      printf '%s\n' "$dataset"
    fi
    ;;
  destroy)
    target="$1"
    dataset="${target%%@*}"
    snap="${target#*@}"
    ds_key="${dataset//\//_}"
    snap_file="$state_dir/${ds_key}.snaps"
    printf '%s\n' "$target" >> "${SHIFT_TEST_STATE}/remote_destroy_attempts.log"

    # Optional: simulate drop AFTER remote destroy already succeeded
    drop_after_file="${SHIFT_TEST_STATE}/drop_after_${ds_key}_${snap}"
    if [[ -f "$drop_after_file" ]]; then
      rm -f "$drop_after_file"
      grep -vxF "$snap" "$snap_file" > "${snap_file}.tmp" || true
      mv "${snap_file}.tmp" "$snap_file"
      echo "ssh: connection closed after command" >&2
      exit 255
    fi

    fail_if_configured "destroy_${ds_key}"
    grep -vxF "$snap" "$snap_file" > "${snap_file}.tmp" || true
    mv "${snap_file}.tmp" "$snap_file"
    ;;
  *)
    echo "unexpected remote zfs subcmd: $sub $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$FAKE_BIN/ssh"

setup_snaps() {
  local state="$1" side="$2" ds="$3"
  shift 3
  mkdir -p "$state/$side"
  printf '%s\n' "$@" > "$state/$side/${ds//\//_}.snaps"
}

assert_eq() {
  local actual="$1" expected="$2" msg="$3"
  if [[ "$actual" != "$expected" ]]; then
    echo "FAIL: $msg (expected '$expected', got '$actual')" >&2
    exit 1
  fi
}

# --- Test 1: Transient list/destroy failures recover, and drop-after-destroy is not retried ---
S1="$TMPDIR_TEST/case1"
mkdir -p "$S1"
setup_snaps "$S1" local "tank/app" shift-1 shift-2 shift-3 shift-4
setup_snaps "$S1" remote "backup/app" shift-1 shift-2 shift-3 shift-4
printf '1' > "$S1/fail_list_backup_app"
printf '1' > "$S1/fail_destroy_backup_app"
touch "$S1/drop_after_backup_app_shift-1"

PATH="$FAKE_BIN:$PATH" \
SHIFT_TEST_STATE="$S1" \
SHIFT_RETRY_DELAYS="0 0 0" \
SHIFT_REMOTE="root@backup.example.invalid" \
SHIFT_DATASET_MAPS="tank/app=backup/app" \
bash "$SHIFT_PRUNE" push --keep-local 2 --keep-remote 2

assert_eq "$(tr '\n' ' ' < "$S1/local/tank_app.snaps" | sed 's/ $//')" "shift-3 shift-4" "case1 local keeps 2"
assert_eq "$(tr '\n' ' ' < "$S1/remote/backup_app.snaps" | sed 's/ $//')" "shift-3 shift-4" "case1 remote keeps 2"
# shift-1 had 1 attempt (dropped after succeeding, not retried); shift-2 had 2 attempts (1 fail + 1 retry)
shift1_attempts="$(grep -c '^backup/app@shift-1$' "$S1/remote_destroy_attempts.log")"
shift2_attempts="$(grep -c '^backup/app@shift-2$' "$S1/remote_destroy_attempts.log")"
assert_eq "$shift1_attempts" "1" "case1 shift-1 must not be retried after already destroyed"
assert_eq "$shift2_attempts" "2" "case1 shift-2 retried once and succeeded"

# --- Test 2: One dataset always fails, second dataset still pruned, exits non-zero with summary ---
S2="$TMPDIR_TEST/case2"
mkdir -p "$S2"
setup_snaps "$S2" local "tank/a" shift-1 shift-2 shift-3
setup_snaps "$S2" remote "backup/a" shift-1 shift-2 shift-3
setup_snaps "$S2" local "tank/b" shift-1 shift-2 shift-3
setup_snaps "$S2" remote "backup/b" shift-1 shift-2 shift-3
printf 'always' > "$S2/fail_exists_backup_a"

set +e
err2=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S2" \
  SHIFT_RETRY_DELAYS="0 0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/a=backup/a,tank/b=backup/b" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc2=$?
set -e
if [[ "$rc2" -eq 0 ]]; then
  echo "FAIL: case2 expected non-zero exit when dataset fails" >&2
  exit 1
fi
assert_eq "$(tr '\n' ' ' < "$S2/remote/backup_b.snaps" | sed 's/ $//')" "shift-3" "case2 second dataset still pruned"
if ! printf '%s' "$err2" | grep -qF "backup/a"; then
  echo "FAIL: case2 summary should mention failed dataset backup/a" >&2
  exit 1
fi

# --- Test 3: Never prune source past destination's newest snapshot ---
S3="$TMPDIR_TEST/case3"
mkdir -p "$S3"
setup_snaps "$S3" local "tank/c" shift-1 shift-2 shift-3 shift-4 shift-5
setup_snaps "$S3" remote "backup/c" shift-1 shift-2

PATH="$FAKE_BIN:$PATH" \
SHIFT_TEST_STATE="$S3" \
SHIFT_RETRY_DELAYS="0 0 0" \
SHIFT_REMOTE="root@backup.example.invalid" \
SHIFT_DATASET_MAPS="tank/c=backup/c" \
bash "$SHIFT_PRUNE" push --keep-local 2 --keep-remote 2

assert_eq "$(tr '\n' ' ' < "$S3/local/tank_c.snaps" | sed 's/ $//')" "shift-2 shift-3 shift-4 shift-5" "case3 preserves destination newest snapshot shift-2 on source"

echo "PASS: all shift-prune tests passed"
