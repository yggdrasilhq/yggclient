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
    ds_key="${dataset//\//_}"
    if [[ "$*" == *"-t snapshot"* ]]; then
      if [[ -f "${SHIFT_TEST_STATE}/fail_local_list_${ds_key}" ]]; then
        echo "cannot list snapshots on '$dataset': I/O error" >&2
        exit 1
      fi
      snap_file="$state_dir/${ds_key}.snaps"
      if [[ ! -f "$snap_file" ]]; then
        echo "cannot open '$dataset': dataset does not exist" >&2
        exit 1
      fi
      while IFS= read -r s; do
        [[ -n "$s" ]] && printf '%s@%s\n' "$dataset" "$s"
      done < "$snap_file"
      # Optional: complete a delayed in-flight destroy right after list observed it
      for late_file in "${SHIFT_TEST_STATE}/late_complete_on_list_${ds_key}_"*; do
        [[ -e "$late_file" ]] || continue
        late_snap="${late_file##*/late_complete_on_list_${ds_key}_}"
        rm -f "$late_file"
        grep -vxF "$late_snap" "$snap_file" > "${snap_file}.tmp" || true
        mv "${snap_file}.tmp" "$snap_file"
      done
    elif [[ "$*" == *"-d 1"* ]]; then
      if [[ -f "${SHIFT_TEST_STATE}/fail_local_exists_${ds_key}" ]]; then
        echo "cannot open '$dataset': I/O error" >&2
        exit 1
      fi
      if [[ ! -f "$state_dir/${ds_key}.snaps" ]] && [[ ! -f "$state_dir/${ds_key}.pool" ]] && ! compgen -G "$state_dir/${ds_key}_*.snaps" >/dev/null; then
        echo "cannot open '$dataset': dataset does not exist" >&2
        exit 1
      fi
      [[ -f "$state_dir/${ds_key}.snaps" ]] && printf '%s\n' "$dataset"
      for f in "$state_dir/${ds_key}_"*.snaps; do
        [[ -e "$f" ]] || continue
        child="${f##*/${ds_key}_}"
        child="${child%.snaps}"
        [[ "$child" != *_* ]] && printf '%s/%s\n' "$dataset" "$child"
      done
    elif [[ "$*" == *"-d 0"* ]]; then
      for f in "$state_dir/"*.pool; do
        [[ -e "$f" ]] || continue
        printf '%s\n' "${f##*/}" | sed 's/\.pool$//'
      done
    else
      if [[ -f "${SHIFT_TEST_STATE}/fail_local_exists_${ds_key}" ]]; then
        echo "cannot open '$dataset': I/O error" >&2
        exit 1
      fi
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
    printf '%s\n' "$target" >> "${SHIFT_TEST_STATE}/local_destroyed.log"
    if [[ -f "${SHIFT_TEST_STATE}/fail_local_destroy_${ds_key}_${snap}" ]] || [[ -f "${SHIFT_TEST_STATE}/fail_local_destroy_${ds_key}" ]]; then
      echo "cannot destroy '$target': dataset is busy" >&2
      exit 1
    fi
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

# Fake ssh for remote calls: strips -n and remote host, then dispatches either
# direct `zfs ...` commands or shell-wrapped `flock ... zfs ...` commands against
# $TMPDIR_TEST/remote_bin with programmable failure injection.
REMOTE_FAKE_BIN="$TMPDIR_TEST/remote_bin"
mkdir -p "$REMOTE_FAKE_BIN"

cat > "$REMOTE_FAKE_BIN/flock" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

conflict_rc=1
timeout=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -E) conflict_rc="$2"; shift 2 ;;
    -w) timeout="$2"; shift 2 ;;
    --) shift; break ;;
    -*) shift ;;
    *) break ;;
  esac
done

lock_path="$1"; shift
lock_name="${lock_path##*/}"

printf '%s timeout=%s cmd=%s\n' "$lock_name" "$timeout" "$*" >> "${SHIFT_TEST_STATE}/flock.log"

exec /usr/bin/flock -E "$conflict_rc" -w "${timeout:-30}" "$lock_path" "$@"
EOF
chmod +x "$REMOTE_FAKE_BIN/flock"

cat > "$REMOTE_FAKE_BIN/zfs" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
state_dir="${SHIFT_TEST_STATE:?}/remote"
mkdir -p "$state_dir"

sub="$1"; shift

fail_if_configured() {
  local key="$1"
  local exit_code="${2:-255}"
  local err_msg="${3:-ssh: connect to host example.invalid: Connection timed out}"
  local fail_file="${SHIFT_TEST_STATE}/fail_${key}"
  local rc_file="${SHIFT_TEST_STATE}/fail_rc_${key}"
  local msg_file="${SHIFT_TEST_STATE}/fail_msg_${key}"
  if [[ -f "$rc_file" ]]; then
    exit_code="$(cat "$rc_file")"
  fi
  if [[ -f "$msg_file" ]]; then
    err_msg="$(cat "$msg_file")"
  fi
  if [[ -f "$fail_file" ]]; then
    local remaining
    remaining="$(cat "$fail_file")"
    if [[ "$remaining" == "always" ]]; then
      printf '%b\n' "$err_msg" >&2
      exit "$exit_code"
    elif (( remaining > 0 )); then
      printf '%s' "$((remaining - 1))" > "$fail_file"
      printf '%b\n' "$err_msg" >&2
      exit "$exit_code"
    fi
  fi
}

case "$sub" in
  list)
    dataset="${*: -1}"
    ds_key="${dataset//\//_}"
    if [[ "$*" == *"-t snapshot"* ]]; then
      if [[ "$*" == *"-d 1"* ]]; then
        fail_if_configured "snap_exists_${ds_key}" 1 "cannot open '${dataset}': I/O error"
      fi
      fail_if_configured "list_${ds_key}"
      snap_file="$state_dir/${ds_key}.snaps"
      if [[ ! -f "$snap_file" ]]; then
        echo "cannot open '$dataset': dataset does not exist" >&2
        exit 1
      fi
      while IFS= read -r s; do
        [[ -n "$s" ]] && printf '%s@%s\n' "$dataset" "$s"
      done < "$snap_file"
      # Optional: complete a delayed in-flight destroy right after list observed it
      for late_file in "${SHIFT_TEST_STATE}/late_complete_on_list_${ds_key}_"*; do
        [[ -e "$late_file" ]] || continue
        late_snap="${late_file##*/late_complete_on_list_${ds_key}_}"
        rm -f "$late_file"
        grep -vxF "$late_snap" "$snap_file" > "${snap_file}.tmp" || true
        mv "${snap_file}.tmp" "$snap_file"
      done
    else
      target="${*: -1}"
      if [[ "$target" == *"@"* ]]; then
        dataset="${target%%@*}"
        snap="${target#*@}"
        ds_key="${dataset//\//_}"
        fail_if_configured "snap_exists_${ds_key}" 1 "cannot open '${target}': I/O error"
        snap_file="$state_dir/${ds_key}.snaps"
        if [[ ! -f "$snap_file" ]] || ! grep -qxF "$snap" "$snap_file"; then
          echo "cannot open '$target': dataset does not exist" >&2
          exit 1
        fi
        printf '%s\n' "$target"
      elif [[ "$*" == *"-d 1"* ]]; then
        fail_if_configured "exists_${ds_key}"
        if [[ ! -f "$state_dir/${ds_key}.snaps" ]] && [[ ! -f "$state_dir/${ds_key}.pool" ]] && ! compgen -G "$state_dir/${ds_key}_*.snaps" >/dev/null; then
          echo "cannot open '$dataset': dataset does not exist" >&2
          exit 1
        fi
        [[ -f "$state_dir/${ds_key}.snaps" ]] && printf '%s\n' "$dataset"
        for f in "$state_dir/${ds_key}_"*.snaps; do
          [[ -e "$f" ]] || continue
          child="${f##*/${ds_key}_}"
          child="${child%.snaps}"
          [[ "$child" != *_* ]] && printf '%s/%s\n' "$dataset" "$child"
        done
      elif [[ "$*" == *"-d 0"* ]]; then
        fail_if_configured "exists_root"
        for f in "$state_dir/"*.pool; do
          [[ -e "$f" ]] || continue
          printf '%s\n' "${f##*/}" | sed 's/\.pool$//'
        done
      else
        fail_if_configured "exists_${ds_key}"
        snap_file="$state_dir/${ds_key}.snaps"
        if [[ ! -f "$snap_file" ]]; then
          echo "cannot open '$dataset': dataset does not exist" >&2
          exit 1
        fi
        printf '%s\n' "$dataset"
      fi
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

    # Optional: simulate non-255 failure AFTER remote destroy already removed snapshot
    drop_after_non255_file="${SHIFT_TEST_STATE}/drop_after_non255_${ds_key}_${snap}"
    if [[ -f "$drop_after_non255_file" ]]; then
      rm -f "$drop_after_non255_file"
      grep -vxF "$snap" "$snap_file" > "${snap_file}.tmp" || true
      mv "${snap_file}.tmp" "$snap_file"
      echo "cannot destroy '${target}': transient error after removal" >&2
      exit 1
    fi

    # Optional: simulate ssh disconnect while remote destroy is still in flight
    # and completes late (after the subsequent existence check).
    delayed_file="${SHIFT_TEST_STATE}/delayed_destroy_${ds_key}_${snap}"
    if [[ -f "$delayed_file" ]]; then
      rm -f "$delayed_file"
      touch "${SHIFT_TEST_STATE}/late_complete_on_list_${ds_key}_${snap}"
      echo "ssh: connection closed while remote destroy still running" >&2
      exit 255
    fi

    if [[ -f "${SHIFT_TEST_STATE}/arm_fail_list_on_destroy_${ds_key}" ]]; then
      rm -f "${SHIFT_TEST_STATE}/arm_fail_list_on_destroy_${ds_key}"
      printf 'always' > "${SHIFT_TEST_STATE}/fail_list_${ds_key}"
    fi

    fail_if_configured "destroy_${ds_key}" 1 "cannot destroy '${target}': dataset is busy"
    grep -vxF "$snap" "$snap_file" > "${snap_file}.tmp" || true
    mv "${snap_file}.tmp" "$snap_file"
    ;;
  *)
    echo "unexpected remote zfs subcmd: $sub $*" >&2
    exit 1
    ;;
esac
EOF
chmod +x "$REMOTE_FAKE_BIN/zfs"

cat > "$FAKE_BIN/ssh" <<EOF
#!/usr/bin/env bash
set -euo pipefail

while [[ \$# -gt 0 ]]; do
  case "\$1" in
    -n) shift ;;
    *@*) shift; break ;;
    *) shift ;;
  esac
done

if [[ -f "\${SHIFT_TEST_STATE}/fail_ssh" ]]; then
  remaining="\$(cat "\${SHIFT_TEST_STATE}/fail_ssh")"
  ssh_rc="\$(cat "\${SHIFT_TEST_STATE}/fail_ssh_rc" 2>/dev/null || echo 255)"
  ssh_msg="\$(cat "\${SHIFT_TEST_STATE}/fail_ssh_msg" 2>/dev/null || echo "ssh: connect to host example.invalid: Connection refused")"
  if [[ "\$remaining" == "always" ]]; then
    printf '%b\n' "\$ssh_msg" >&2
    exit "\$ssh_rc"
  elif (( remaining > 0 )); then
    printf '%s' "\$((remaining - 1))" > "\${SHIFT_TEST_STATE}/fail_ssh"
    printf '%b\n' "\$ssh_msg" >&2
    exit "\$ssh_rc"
  fi
fi

export PATH="$REMOTE_FAKE_BIN:\$PATH"
if [[ \$# -eq 1 && "\$1" != zfs* ]]; then
  remote_cmd="\${1//\\/run\\/lock/\${SHIFT_TEST_STATE}/run_lock}"
  exec bash -c "\$remote_cmd"
fi
exec "\$@"
EOF
chmod +x "$FAKE_BIN/ssh"

setup_snaps() {
  local state="$1" side="$2" ds="$3"
  shift 3
  mkdir -p "$state/$side" "$state/run_lock"
  printf '%s\n' "$@" > "$state/$side/${ds//\//_}.snaps"
  if [[ "$ds" == */* ]]; then
    : > "$state/$side/${ds%%/*}.pool"
  fi
}

setup_pool() {
  local state="$1" side="$2" pool="$3"
  mkdir -p "$state/$side" "$state/run_lock"
  : > "$state/$side/${pool}.pool"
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
printf 'always' > "$S2/fail_list_backup_a"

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

# --- Test 4: Pull mode - failed local destination listing is an error and prunes nothing on remote ---
S4="$TMPDIR_TEST/case4"
mkdir -p "$S4"
setup_snaps "$S4" remote "backup/d" shift-1 shift-2 shift-3 shift-4
setup_snaps "$S4" local "tank/d" shift-1 shift-2
touch "$S4/fail_local_list_tank_d"

set +e
err4=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S4" \
  SHIFT_RETRY_DELAYS="0 0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="backup/d=tank/d" \
  bash "$SHIFT_PRUNE" pull --keep-local 1 --keep-remote 1 2>&1
)
rc4=$?
set -e
if [[ "$rc4" -eq 0 ]]; then
  echo "FAIL: case4 expected non-zero exit when local destination listing fails in pull mode" >&2
  exit 1
fi
assert_eq "$(tr '\n' ' ' < "$S4/remote/backup_d.snaps" | sed 's/ $//')" "shift-1 shift-2 shift-3 shift-4" "case4 remote source must not be pruned when local destination listing fails"
if ! printf '%s' "$err4" | grep -qF "backup/d"; then
  echo "FAIL: case4 summary should mention failed dataset backup/d" >&2
  exit 1
fi

# --- Test 5: Divergent histories - destination anchor missing from source list prunes nothing ---
S5="$TMPDIR_TEST/case5"
mkdir -p "$S5"
setup_snaps "$S5" local "tank/e" shift-1 shift-2 shift-3 shift-4
setup_snaps "$S5" remote "backup/e" shift-99

PATH="$FAKE_BIN:$PATH" \
SHIFT_TEST_STATE="$S5" \
SHIFT_RETRY_DELAYS="0 0 0" \
SHIFT_REMOTE="root@backup.example.invalid" \
SHIFT_DATASET_MAPS="tank/e=backup/e" \
bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1

assert_eq "$(tr '\n' ' ' < "$S5/local/tank_e.snaps" | sed 's/ $//')" "shift-1 shift-2 shift-3 shift-4" "case5 divergent anchor must fail closed and prune nothing"

# --- Test 6: Failed local destroy stops that dataset and appears in final summary ---
S6="$TMPDIR_TEST/case6"
mkdir -p "$S6"
setup_snaps "$S6" local "tank/f" shift-1 shift-2 shift-3 shift-4
setup_snaps "$S6" remote "backup/f" shift-1 shift-2 shift-3 shift-4
touch "$S6/fail_local_destroy_tank_f_shift-1"

set +e
err6=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S6" \
  SHIFT_RETRY_DELAYS="0 0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/f=backup/f" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc6=$?
set -e
if [[ "$rc6" -eq 0 ]]; then
  echo "FAIL: case6 expected non-zero exit when local destroy fails" >&2
  exit 1
fi
assert_eq "$(tr '\n' ' ' < "$S6/local/tank_f.snaps" | sed 's/ $//')" "shift-1 shift-2 shift-3 shift-4" "case6 failed local destroy must stop before destroying shift-2/shift-3"
if ! printf '%s' "$err6" | grep -qF "tank/f"; then
  echo "FAIL: case6 summary should mention failed dataset tank/f" >&2
  exit 1
fi

# --- Test 7: SSH disconnect during in-flight destroy that completes late is resolved on locked retry without duplicate destroy ---
S7="$TMPDIR_TEST/case7"
mkdir -p "$S7"
setup_snaps "$S7" local "tank/g" shift-1 shift-2 shift-3
setup_snaps "$S7" remote "backup/g" shift-1 shift-2 shift-3
setup_snaps "$S7" local "tank/h" shift-1 shift-2
setup_snaps "$S7" remote "backup/h" shift-1 shift-2
touch "$S7/delayed_destroy_backup_g_shift-1"

err7=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S7" \
  SHIFT_RETRY_DELAYS="0 0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/g=backup/g,tank/h=backup/h" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
g_shift1_attempts="$(grep -c '^backup/g@shift-1$' "$S7/remote_destroy_attempts.log" || true)"
g_shift2_attempts="$(grep -c '^backup/g@shift-2$' "$S7/remote_destroy_attempts.log" || true)"
assert_eq "$g_shift1_attempts" "1" "case7 must not issue a second zfs destroy when locked retry sees snapshot already gone"
assert_eq "$g_shift2_attempts" "1" "case7 must continue pruning shift-2 after locked retry confirms shift-1 is gone"
assert_eq "$(tr '\n' ' ' < "$S7/remote/backup_g.snaps" | sed 's/ $//')" "shift-3" "case7 late-completing first destroy and shift-2 both removed"
assert_eq "$(tr '\n' ' ' < "$S7/remote/backup_h.snaps" | sed 's/ $//')" "shift-2" "case7 other dataset backup/h still pruned"
if ! printf '%s' "$err7" | grep -qF "already gone under pool lock"; then
  echo "FAIL: case7 should report shift-1 already gone under pool lock on retry" >&2
  exit 1
fi

# --- Test 8: Non-255 destroy failure checks existence before retrying and succeeds on retry ---
S8="$TMPDIR_TEST/case8"
mkdir -p "$S8"
setup_snaps "$S8" local "tank/i" shift-1 shift-2 shift-3
setup_snaps "$S8" remote "backup/i" shift-1 shift-2 shift-3
printf '1' > "$S8/fail_destroy_backup_i"

PATH="$FAKE_BIN:$PATH" \
SHIFT_TEST_STATE="$S8" \
SHIFT_RETRY_DELAYS="0 0 0" \
SHIFT_REMOTE="root@backup.example.invalid" \
SHIFT_DATASET_MAPS="tank/i=backup/i" \
bash "$SHIFT_PRUNE" push --keep-local 2 --keep-remote 2

assert_eq "$(tr '\n' ' ' < "$S8/remote/backup_i.snaps" | sed 's/ $//')" "shift-2 shift-3" "case8 non-255 failure retried and pruned shift-1"
i_shift1_attempts="$(grep -c '^backup/i@shift-1$' "$S8/remote_destroy_attempts.log" || true)"
assert_eq "$i_shift1_attempts" "2" "case8 shift-1 should have 1 failed destroy + 1 retry"

# --- Test 9: Non-255 destroy failure where snapshot is already gone counts as destroyed without retry ---
S9="$TMPDIR_TEST/case9"
mkdir -p "$S9"
setup_snaps "$S9" local "tank/j" shift-1 shift-2 shift-3
setup_snaps "$S9" remote "backup/j" shift-1 shift-2 shift-3
touch "$S9/drop_after_non255_backup_j_shift-1"

PATH="$FAKE_BIN:$PATH" \
SHIFT_TEST_STATE="$S9" \
SHIFT_RETRY_DELAYS="0 0 0" \
SHIFT_REMOTE="root@backup.example.invalid" \
SHIFT_DATASET_MAPS="tank/j=backup/j" \
bash "$SHIFT_PRUNE" push --keep-local 2 --keep-remote 2

assert_eq "$(tr '\n' ' ' < "$S9/remote/backup_j.snaps" | sed 's/ $//')" "shift-2 shift-3" "case9 remote keeps 2"
j_shift1_attempts="$(grep -c '^backup/j@shift-1$' "$S9/remote_destroy_attempts.log" || true)"
assert_eq "$j_shift1_attempts" "1" "case9 shift-1 must not be retried when existence check shows it is already gone"

# --- Test 10: Non-255 destroy failure where existence check fails -> fail closed, no retry, uncertain summary ---
S10="$TMPDIR_TEST/case10"
mkdir -p "$S10"
setup_snaps "$S10" local "tank/k" shift-1 shift-2 shift-3
setup_snaps "$S10" remote "backup/k" shift-1 shift-2 shift-3
printf '1' > "$S10/fail_destroy_backup_k"
touch "$S10/arm_fail_list_on_destroy_backup_k"

set +e
err10=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S10" \
  SHIFT_RETRY_DELAYS="0 0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/k=backup/k" \
  bash "$SHIFT_PRUNE" push --keep-local 2 --keep-remote 2 2>&1
)
rc10=$?
set -e
if [[ "$rc10" -eq 0 ]]; then
  echo "FAIL: case10 expected non-zero exit when existence check fails before retry" >&2
  exit 1
fi
k_shift1_attempts="$(grep -c '^backup/k@shift-1$' "$S10/remote_destroy_attempts.log" || true)"
assert_eq "$k_shift1_attempts" "1" "case10 must not retry destroy when existence check fails"
if ! printf '%s' "$err10" | grep -qi "uncertain"; then
  echo "FAIL: case10 summary should record snapshot as uncertain" >&2
  exit 1
fi
if ! printf '%s' "$err10" | grep -qF "backup/k"; then
  echo "FAIL: case10 summary should name dataset backup/k" >&2
  exit 1
fi

# --- Test 11: Repeated mapping in one run does not issue a second destroy after uncertain result ---
S11="$TMPDIR_TEST/case11"
mkdir -p "$S11"
setup_snaps "$S11" local "tank/m" shift-1 shift-2 shift-3
setup_snaps "$S11" remote "backup/m" shift-1 shift-2 shift-3
touch "$S11/fail_destroy_backup_m"
printf 'always' > "$S11/fail_destroy_backup_m"
printf '255' > "$S11/fail_rc_destroy_backup_m"

set +e
err11=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S11" \
  SHIFT_RETRY_DELAYS="0 0 0" \
  SHIFT_REMOTE_LOCK_TIMEOUT="1" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/m=backup/m,tank/m=backup/m" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc11=$?
set -e
if [[ "$rc11" -eq 0 ]]; then
  echo "FAIL: case11 expected non-zero exit when repeated mapping hits uncertain destroy" >&2
  exit 1
fi
m_shift1_attempts="$(grep -c '^backup/m@shift-1$' "$S11/remote_destroy_attempts.log" || true)"
assert_eq "$m_shift1_attempts" "4" "case11 repeated mapping must not issue another destroy after uncertain result"
if ! grep -q '^shift-prune\.backup\.lock ' "$S11/flock.log"; then
  echo "FAIL: case11 expected per-pool flock to be used" >&2
  exit 1
fi

# --- Test 12: Second run while first destroy holds pool lock (a) times out as uncertain, (b) waits and never destroys concurrently ---
S12A="$TMPDIR_TEST/case12a"
mkdir -p "$S12A/run_lock"
setup_snaps "$S12A" local "tank/n" shift-1 shift-2 shift-3
setup_snaps "$S12A" remote "backup/n" shift-1 shift-2 shift-3

# Simulate an in-flight first destroy holding the pool lock longer than SHIFT_REMOTE_LOCK_TIMEOUT
/usr/bin/flock -x "$S12A/run_lock/shift-prune.backup.lock" sleep 2 &
holder_pid=$!
sleep 0.1

set +e
err12a=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S12A" \
  SHIFT_RETRY_DELAYS="0 0 0" \
  SHIFT_REMOTE_LOCK_TIMEOUT="0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/n=backup/n" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc12a=$?
set -e
wait "$holder_pid" || true

if [[ "$rc12a" -eq 0 ]]; then
  echo "FAIL: case12a expected non-zero exit when pool lock times out" >&2
  exit 1
fi
n_attempts_12a=0
if [[ -f "$S12A/remote_destroy_attempts.log" ]]; then
  n_attempts_12a="$(wc -l < "$S12A/remote_destroy_attempts.log")"
  n_attempts_12a="${n_attempts_12a// /}"
fi
assert_eq "$n_attempts_12a" "0" "case12a lock timeout must not invoke zfs destroy"
if ! printf '%s' "$err12a" | grep -qi "uncertain"; then
  echo "FAIL: case12a lock timeout must be reported as uncertain" >&2
  exit 1
fi

S12B="$TMPDIR_TEST/case12b"
mkdir -p "$S12B/run_lock"
setup_snaps "$S12B" local "tank/p" shift-1 shift-2 shift-3
setup_snaps "$S12B" remote "backup/p" shift-1 shift-2 shift-3

# Hold the lock briefly, finish destroying shift-1 under the lock, then release it
(
  /usr/bin/flock -x "$S12B/run_lock/shift-prune.backup.lock" bash -c '
    sleep 0.3
    printf "%s\n" "shift-2" "shift-3" > "$1/remote/backup_p.snaps"
  ' _ "$S12B"
) &
holder_pid_b=$!
sleep 0.05

out12b=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S12B" \
  SHIFT_RETRY_DELAYS="0 0 0" \
  SHIFT_REMOTE_LOCK_TIMEOUT="5" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/p=backup/p" \
  bash "$SHIFT_PRUNE" push --keep-local 2 --keep-remote 2 2>&1
)

wait "$holder_pid_b"
assert_eq "$(tr '\n' ' ' < "$S12B/remote/backup_p.snaps" | sed 's/ $//')" "shift-2 shift-3" "case12b second run waited for lock and left shift-2 shift-3 intact"
p_attempts_12b=0
if [[ -f "$S12B/remote_destroy_attempts.log" ]]; then
  p_attempts_12b="$(wc -l < "$S12B/remote_destroy_attempts.log")"
  p_attempts_12b="${p_attempts_12b// /}"
fi
assert_eq "$p_attempts_12b" "0" "case12b second run must issue no second zfs destroy when snapshot is already gone under lock"
if ! printf '%s' "$out12b" | grep -qi "already gone"; then
  echo "FAIL: case12b expected output to report snapshot already gone" >&2
  exit 1
fi

# --- Test 13: /run/lock absent on remote -> fail closed, no destroy, reported uncertain ---
S13="$TMPDIR_TEST/case13"
mkdir -p "$S13"
setup_snaps "$S13" local "tank/q" shift-1 shift-2 shift-3
setup_snaps "$S13" remote "backup/q" shift-1 shift-2 shift-3
rmdir "$S13/run_lock"

set +e
err13=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S13" \
  SHIFT_RETRY_DELAYS="0 0" \
  SHIFT_REMOTE_LOCK_TIMEOUT="1" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/q=backup/q" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc13=$?
set -e
if [[ "$rc13" -eq 0 ]]; then
  echo "FAIL: case13 expected non-zero exit when /run/lock is absent on remote" >&2
  exit 1
fi
q_attempts_13=0
if [[ -f "$S13/remote_destroy_attempts.log" ]]; then
  q_attempts_13="$(wc -l < "$S13/remote_destroy_attempts.log")"
  q_attempts_13="${q_attempts_13// /}"
fi
assert_eq "$q_attempts_13" "0" "case13 missing /run/lock must not invoke zfs destroy"
if [[ -f "$S13/flock.log" ]]; then
  echo "FAIL: case13 missing /run/lock must fail before invoking flock" >&2
  exit 1
fi
if ! printf '%s' "$err13" | grep -qi "uncertain"; then
  echo "FAIL: case13 missing /run/lock must be reported as uncertain" >&2
  exit 1
fi
assert_eq "$(tr '\n' ' ' < "$S13/remote/backup_q.snaps" | sed 's/ $//')" "shift-1 shift-2 shift-3" "case13 remote snapshots left intact"

# --- Test 14: Lock marker printed then zfs destroy fails with exit 75 -> treated as destroy failure, not lock timeout ---
S14="$TMPDIR_TEST/case14"
mkdir -p "$S14"
setup_snaps "$S14" local "tank/r" shift-1 shift-2 shift-3
setup_snaps "$S14" remote "backup/r" shift-1 shift-2 shift-3
printf 'always' > "$S14/fail_destroy_backup_r"
printf '75' > "$S14/fail_rc_destroy_backup_r"

set +e
err14=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S14" \
  SHIFT_RETRY_DELAYS="0 0" \
  SHIFT_REMOTE_LOCK_TIMEOUT="1" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/r=backup/r" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc14=$?
set -e
if [[ "$rc14" -eq 0 ]]; then
  echo "FAIL: case14 expected non-zero exit when zfs destroy exits 75" >&2
  exit 1
fi
r_attempts_14="$(grep -c '^backup/r@shift-1$' "$S14/remote_destroy_attempts.log" || true)"
assert_eq "$r_attempts_14" "3" "case14 zfs destroy exit 75 with marker must retry as a destroy failure"
if printf '%s' "$err14" | grep -qi "uncertain"; then
  echo "FAIL: case14 zfs destroy exit 75 with marker must not be reported as uncertain" >&2
  exit 1
fi
if ! printf '%s' "$err14" | grep -q "failed to destroy backup/r@shift-1"; then
  echo "FAIL: case14 expected destroy failure message for backup/r@shift-1" >&2
  exit 1
fi

# --- Test 15: ALREADY_GONE is counted as destroyed and pruning continues to next snapshot ---
S15="$TMPDIR_TEST/case15"
mkdir -p "$S15/run_lock"
setup_snaps "$S15" local "tank/s" shift-1 shift-2 shift-3
setup_snaps "$S15" remote "backup/s" shift-1 shift-2 shift-3

(
  /usr/bin/flock -x "$S15/run_lock/shift-prune.backup.lock" bash -c '
    sleep 0.3
    printf "%s\n" "shift-2" "shift-3" > "$1/remote/backup_s.snaps"
  ' _ "$S15"
) &
holder_pid_15=$!
sleep 0.05

out15=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S15" \
  SHIFT_RETRY_DELAYS="0 0 0" \
  SHIFT_REMOTE_LOCK_TIMEOUT="5" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/s=backup/s" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)

wait "$holder_pid_15"
assert_eq "$(tr '\n' ' ' < "$S15/remote/backup_s.snaps" | sed 's/ $//')" "shift-3" "case15 keeps shift-3 after shift-1 already gone and shift-2 destroyed"
s_shift1_attempts="$(grep -c '^backup/s@shift-1$' "$S15/remote_destroy_attempts.log" || true)"
s_shift2_attempts="$(grep -c '^backup/s@shift-2$' "$S15/remote_destroy_attempts.log" || true)"
assert_eq "$s_shift1_attempts" "0" "case15 shift-1 must not issue zfs destroy when already gone"
assert_eq "$s_shift2_attempts" "1" "case15 shift-2 must still be destroyed after shift-1 counted as destroyed"
if ! printf '%s' "$out15" | grep -qi "already gone"; then
  echo "FAIL: case15 expected output to report shift-1 already gone" >&2
  exit 1
fi

# --- Test 16: Locked existence check error (not 'does not exist') fails closed with no destroy ---
S16="$TMPDIR_TEST/case16"
mkdir -p "$S16"
setup_snaps "$S16" local "tank/t" shift-1 shift-2 shift-3
setup_snaps "$S16" remote "backup/t" shift-1 shift-2 shift-3
printf 'always' > "$S16/fail_snap_exists_backup_t"

set +e
err16=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S16" \
  SHIFT_RETRY_DELAYS="0 0" \
  SHIFT_REMOTE_LOCK_TIMEOUT="1" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/t=backup/t" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc16=$?
set -e
if [[ "$rc16" -eq 0 ]]; then
  echo "FAIL: case16 expected non-zero exit when locked existence check errors" >&2
  exit 1
fi
t_attempts_16=0
if [[ -f "$S16/remote_destroy_attempts.log" ]]; then
  t_attempts_16="$(wc -l < "$S16/remote_destroy_attempts.log")"
  t_attempts_16="${t_attempts_16// /}"
fi
assert_eq "$t_attempts_16" "0" "case16 existence check error must not invoke zfs destroy"
if printf '%s' "$err16" | grep -qi "already gone"; then
  echo "FAIL: case16 existence check error must not report already gone" >&2
  exit 1
fi
assert_eq "$(tr '\n' ' ' < "$S16/remote/backup_t.snaps" | sed 's/ $//')" "shift-1 shift-2 shift-3" "case16 remote snapshots left intact"

# --- Test 17: Unrelated error containing 'does not exist' under the lock -> no destroy, uncertain ---
S17="$TMPDIR_TEST/case17"
mkdir -p "$S17"
setup_snaps "$S17" local "tank/u" shift-1 shift-2 shift-3
setup_snaps "$S17" remote "backup/u" shift-1 shift-2 shift-3
printf 'always' > "$S17/fail_snap_exists_backup_u"
printf '%s' "cannot open 'backup/u': auxiliary plugin does not exist" > "$S17/fail_msg_snap_exists_backup_u"

set +e
err17=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S17" \
  SHIFT_RETRY_DELAYS="0 0" \
  SHIFT_REMOTE_LOCK_TIMEOUT="1" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/u=backup/u" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc17=$?
set -e
if [[ "$rc17" -eq 0 ]]; then
  echo "FAIL: case17 expected non-zero exit when locked listing errors with 'does not exist'" >&2
  exit 1
fi
u_attempts_17=0
if [[ -f "$S17/remote_destroy_attempts.log" ]]; then
  u_attempts_17="$(wc -l < "$S17/remote_destroy_attempts.log")"
  u_attempts_17="${u_attempts_17// /}"
fi
assert_eq "$u_attempts_17" "0" "case17 locked listing error containing 'does not exist' must not invoke zfs destroy"
if ! printf '%s' "$err17" | grep -qi "uncertain"; then
  echo "FAIL: case17 locked listing error containing 'does not exist' must be reported uncertain" >&2
  exit 1
fi
if printf '%s' "$err17" | grep -qi "already gone"; then
  echo "FAIL: case17 locked listing error containing 'does not exist' must not report already gone" >&2
  exit 1
fi
assert_eq "$(tr '\n' ' ' < "$S17/remote/backup_u.snaps" | sed 's/ $//')" "shift-1 shift-2 shift-3" "case17 remote snapshots left intact"

# --- Test 18: SSH failure (exit 255) with 'does not exist' in stderr in push mode -> local source NOT pruned, uncertain ---
S18="$TMPDIR_TEST/case18"
mkdir -p "$S18"
setup_snaps "$S18" local "tank/v" shift-1 shift-2 shift-3
setup_snaps "$S18" remote "backup/v" shift-1 shift-2 shift-3
printf 'always' > "$S18/fail_ssh"
printf '255' > "$S18/fail_ssh_rc"
printf '%s' 'Warning: Identity file /nonexistent/id_ed25519 does not exist\nssh: connect to host backup.example.invalid: Connection refused' > "$S18/fail_ssh_msg"

set +e
err18=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S18" \
  SHIFT_RETRY_DELAYS="0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/v=backup/v" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc18=$?
set -e
if [[ "$rc18" -eq 0 ]]; then
  echo "FAIL: case18 expected non-zero exit when ssh fails with 'does not exist'" >&2
  exit 1
fi
assert_eq "$(tr '\n' ' ' < "$S18/local/tank_v.snaps" | sed 's/ $//')" "shift-1 shift-2 shift-3" "case18 local source must NOT be pruned when remote ssh fails"
if ! printf '%s' "$err18" | grep -qi "uncertain"; then
  echo "FAIL: case18 ssh failure with 'does not exist' must be reported uncertain" >&2
  exit 1
fi

# --- Test 19: Genuine absence via successful parent listing -> push mode prunes local source and skips missing remote ---
S19="$TMPDIR_TEST/case19"
mkdir -p "$S19"
setup_snaps "$S19" local "tank/w" shift-1 shift-2 shift-3
setup_pool "$S19" remote "backup"

out19=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S19" \
  SHIFT_RETRY_DELAYS="0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/w=backup/w" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
assert_eq "$(tr '\n' ' ' < "$S19/local/tank_w.snaps" | sed 's/ $//')" "shift-3" "case19 local source pruned when remote destination is genuinely absent"
if ! printf '%s' "$out19" | grep -qi "dataset missing, skipping"; then
  echo "FAIL: case19 expected missing remote dataset to be skipped" >&2
  exit 1
fi

# --- Test 20: SSH disconnect (exit 255) during destroy, locked check finds snapshot still present -> retries under lock and succeeds ---
S20="$TMPDIR_TEST/case20"
mkdir -p "$S20"
setup_snaps "$S20" local "tank/x" shift-1 shift-2 shift-3
setup_snaps "$S20" remote "backup/x" shift-1 shift-2 shift-3
printf '1' > "$S20/fail_destroy_backup_x"
printf '255' > "$S20/fail_rc_destroy_backup_x"
printf '%s' 'ssh: connection closed during destroy' > "$S20/fail_msg_destroy_backup_x"

out20=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S20" \
  SHIFT_RETRY_DELAYS="0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/x=backup/x" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
x_shift1_attempts="$(grep -c '^backup/x@shift-1$' "$S20/remote_destroy_attempts.log" || true)"
x_shift2_attempts="$(grep -c '^backup/x@shift-2$' "$S20/remote_destroy_attempts.log" || true)"
assert_eq "$x_shift1_attempts" "2" "case20 expected initial attempt plus one retry after ssh disconnect when snapshot still present"
assert_eq "$x_shift2_attempts" "1" "case20 expected shift-2 to be pruned after shift-1 retry succeeded"
assert_eq "$(tr '\n' ' ' < "$S20/remote/backup_x.snaps" | sed 's/ $//')" "shift-3" "case20 remote snapshots should be pruned to shift-3"
if ! printf '%s' "$out20" | grep -qF "snapshot still present under lock, retrying"; then
  echo "FAIL: case20 expected retry log after ssh disconnect with snapshot still present" >&2
  exit 1
fi
if ! grep -q '^shift-prune\.backup\.lock ' "$S20/flock.log"; then
  echo "FAIL: case20 expected per-pool flock to be used" >&2
  exit 1
fi

# --- Test 21: SSH disconnect (exit 255) on every attempt -> uncertain after retry budget, dataset stops, no concurrent destroy ---
S21="$TMPDIR_TEST/case21"
mkdir -p "$S21"
setup_snaps "$S21" local "tank/y" shift-1 shift-2 shift-3
setup_snaps "$S21" remote "backup/y" shift-1 shift-2 shift-3
printf 'always' > "$S21/fail_destroy_backup_y"
printf '255' > "$S21/fail_rc_destroy_backup_y"
printf '%s' 'ssh: connection closed during destroy' > "$S21/fail_msg_destroy_backup_y"

set +e
err21=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S21" \
  SHIFT_RETRY_DELAYS="0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/y=backup/y" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc21=$?
set -e
if [[ "$rc21" -eq 0 ]]; then
  echo "FAIL: case21 expected non-zero exit when ssh disconnect exhausts retry budget" >&2
  exit 1
fi
y_shift1_attempts="$(grep -c '^backup/y@shift-1$' "$S21/remote_destroy_attempts.log" || true)"
y_shift2_attempts="$(grep -c '^backup/y@shift-2$' "$S21/remote_destroy_attempts.log" || true)"
assert_eq "$y_shift1_attempts" "3" "case21 expected 1 initial attempt plus 2 retries (SHIFT_RETRY_DELAYS='0 0')"
assert_eq "$y_shift2_attempts" "0" "case21 must stop dataset after uncertain result"
assert_eq "$(tr '\n' ' ' < "$S21/remote/backup_y.snaps" | sed 's/ $//')" "shift-1 shift-2 shift-3" "case21 remote snapshots must remain intact"
if ! printf '%s' "$err21" | grep -qi "uncertain"; then
  echo "FAIL: case21 expected uncertain failure to be reported" >&2
  exit 1
fi
if ! printf '%s' "$err21" | grep -qF "backup/y"; then
  echo "FAIL: case21 expected dataset backup/y in error output" >&2
  exit 1
fi
if ! grep -q '^shift-prune\.backup\.lock ' "$S21/flock.log"; then
  echo "FAIL: case21 expected per-pool flock to be used" >&2
  exit 1
fi

# Helper: build a PATH directory with standard tools except grep (forces exit 127).
NO_GREP_BIN="$TMPDIR_TEST/no_grep_bin"
mkdir -p "$NO_GREP_BIN"
for tool_dir in /usr/bin /bin; do
  [[ -d "$tool_dir" ]] || continue
  for bin_path in "$tool_dir"/*; do
    [[ -e "$bin_path" ]] || continue
    bin_name="${bin_path##*/}"
    [[ "$bin_name" == "grep" ]] && continue
    [[ -e "$NO_GREP_BIN/$bin_name" ]] || ln -s "$bin_path" "$NO_GREP_BIN/$bin_name"
  done
done

# Helper: directory with a fake grep that exits with a configured code on demand.
FAIL_GREP_BIN="$TMPDIR_TEST/fail_grep_bin"
mkdir -p "$FAIL_GREP_BIN"
cat > "$FAIL_GREP_BIN/grep" <<'EOF'
#!/usr/bin/env bash
if [[ -f "${SHIFT_TEST_STATE:-}/fail_grep_rc" ]]; then
  if [[ -f "${SHIFT_TEST_STATE:-}/fail_grep_pattern" ]]; then
    pat="$(cat "${SHIFT_TEST_STATE}/fail_grep_pattern")"
    if [[ "$*" == *"$pat"* ]]; then
      exit "$(cat "${SHIFT_TEST_STATE}/fail_grep_rc")"
    fi
  else
    exit "$(cat "${SHIFT_TEST_STATE}/fail_grep_rc")"
  fi
fi
exec /usr/bin/grep "$@"
EOF
chmod +x "$FAIL_GREP_BIN/grep"

# --- Test 22: Locked recheck with grep exiting 2 -> no retry destroy, uncertain ---
S22="$TMPDIR_TEST/case22"
mkdir -p "$S22"
setup_snaps "$S22" local "tank/z1" shift-1 shift-2 shift-3
setup_snaps "$S22" remote "backup/z1" shift-1 shift-2 shift-3
printf '1' > "$S22/fail_destroy_backup_z1"
printf '255' > "$S22/fail_rc_destroy_backup_z1"
printf '%s' 'ssh: connection closed during destroy' > "$S22/fail_msg_destroy_backup_z1"
printf '2' > "$S22/fail_grep_rc"
printf 'backup/z1@shift-1' > "$S22/fail_grep_pattern"

set +e
err22=$(
  PATH="$FAKE_BIN:$FAIL_GREP_BIN:$PATH" \
  SHIFT_TEST_STATE="$S22" \
  SHIFT_RETRY_DELAYS="0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/z1=backup/z1" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc22=$?
set -e
if [[ "$rc22" -eq 0 ]]; then
  echo "FAIL: case22 expected non-zero exit when locked recheck grep exits 2" >&2
  exit 1
fi
z1_attempts="$(grep -c '^backup/z1@shift-1$' "$S22/remote_destroy_attempts.log" || true)"
assert_eq "$z1_attempts" "1" "case22 must not retry destroy when locked recheck grep exits 2"
assert_eq "$(tr '\n' ' ' < "$S22/remote/backup_z1.snaps" | sed 's/ $//')" "shift-1 shift-2 shift-3" "case22 remote snapshots must remain intact"
if ! printf '%s' "$err22" | grep -qi "uncertain"; then
  echo "FAIL: case22 expected uncertain failure to be reported" >&2
  exit 1
fi

# --- Test 23: Locked recheck with grep exiting 127 (missing) -> no retry destroy, uncertain ---
S23="$TMPDIR_TEST/case23"
mkdir -p "$S23"
setup_snaps "$S23" local "tank/z2" shift-1 shift-2 shift-3
setup_snaps "$S23" remote "backup/z2" shift-1 shift-2 shift-3
printf '1' > "$S23/fail_destroy_backup_z2"
printf '255' > "$S23/fail_rc_destroy_backup_z2"
printf '%s' 'ssh: connection closed during destroy' > "$S23/fail_msg_destroy_backup_z2"
printf '127' > "$S23/fail_grep_rc"
printf 'backup/z2@shift-1' > "$S23/fail_grep_pattern"

set +e
err23=$(
  PATH="$FAKE_BIN:$FAIL_GREP_BIN:$PATH" \
  SHIFT_TEST_STATE="$S23" \
  SHIFT_RETRY_DELAYS="0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/z2=backup/z2" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc23=$?
set -e
if [[ "$rc23" -eq 0 ]]; then
  echo "FAIL: case23 expected non-zero exit when grep is missing (127) in locked recheck" >&2
  exit 1
fi
z2_attempts="$(grep -c '^backup/z2@shift-1$' "$S23/remote_destroy_attempts.log" || true)"
assert_eq "$z2_attempts" "1" "case23 must not retry destroy when grep is missing (127)"
assert_eq "$(tr '\n' ' ' < "$S23/remote/backup_z2.snaps" | sed 's/ $//')" "shift-1 shift-2 shift-3" "case23 remote snapshots must remain intact"
if ! printf '%s' "$err23" | grep -qi "uncertain"; then
  echo "FAIL: case23 expected uncertain failure to be reported" >&2
  exit 1
fi

# --- Test 24: Push-mode destination check with grep exiting 2 -> local source NOT pruned, uncertain ---
S24="$TMPDIR_TEST/case24"
mkdir -p "$S24"
setup_snaps "$S24" local "tank/z3" shift-1 shift-2 shift-3
setup_snaps "$S24" remote "backup/z3" shift-1 shift-2 shift-3
printf '2' > "$S24/fail_grep_rc"

set +e
err24=$(
  PATH="$FAKE_BIN:$FAIL_GREP_BIN:$PATH" \
  SHIFT_TEST_STATE="$S24" \
  SHIFT_RETRY_DELAYS="0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/z3=backup/z3" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc24=$?
set -e
if [[ "$rc24" -eq 0 ]]; then
  echo "FAIL: case24 expected non-zero exit when destination check grep exits 2" >&2
  exit 1
fi
assert_eq "$(tr '\n' ' ' < "$S24/local/tank_z3.snaps" | sed 's/ $//')" "shift-1 shift-2 shift-3" "case24 local source must NOT be pruned when grep exits 2"
if ! printf '%s' "$err24" | grep -qi "uncertain"; then
  echo "FAIL: case24 expected uncertain failure to be reported" >&2
  exit 1
fi

# --- Test 25: Push-mode destination check with grep missing (exit 127) -> local source NOT pruned, uncertain ---
S25="$TMPDIR_TEST/case25"
mkdir -p "$S25"
setup_snaps "$S25" local "tank/z4" shift-1 shift-2 shift-3
setup_snaps "$S25" remote "backup/z4" shift-1 shift-2 shift-3

set +e
err25=$(
  PATH="$FAKE_BIN:$NO_GREP_BIN" \
  SHIFT_TEST_STATE="$S25" \
  SHIFT_RETRY_DELAYS="0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/z4=backup/z4" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc25=$?
set -e
if [[ "$rc25" -eq 0 ]]; then
  echo "FAIL: case25 expected non-zero exit when grep is missing (127) in destination check" >&2
  exit 1
fi
assert_eq "$(tr '\n' ' ' < "$S25/local/tank_z4.snaps" | sed 's/ $//')" "shift-1 shift-2 shift-3" "case25 local source must NOT be pruned when grep is missing (127)"
if ! printf '%s' "$err25" | grep -qi "uncertain"; then
  echo "FAIL: case25 expected uncertain failure to be reported" >&2
  exit 1
fi

# --- Test 26: Remote locked check-and-destroy works even when remote grep is broken (exit 2) ---
S26="$TMPDIR_TEST/case26"
mkdir -p "$S26"
setup_snaps "$S26" local "tank/z5" shift-1 shift-2 shift-3
setup_snaps "$S26" remote "backup/z5" shift-1 shift-2 shift-3
cat > "$REMOTE_FAKE_BIN/grep" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *"-vxF"* ]]; then
  exec /usr/bin/grep "$@"
fi
exit 2
EOF
chmod +x "$REMOTE_FAKE_BIN/grep"

out26=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S26" \
  SHIFT_RETRY_DELAYS="0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/z5=backup/z5" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rm -f "$REMOTE_FAKE_BIN/grep"
assert_eq "$(tr '\n' ' ' < "$S26/local/tank_z5.snaps" | sed 's/ $//')" "shift-3" "case26 local snapshots pruned"
assert_eq "$(tr '\n' ' ' < "$S26/remote/backup_z5.snaps" | sed 's/ $//')" "shift-3" "case26 remote snapshots pruned without remote grep"

# --- Test 27: Remote matching step failure after listing -> no ALREADY_GONE, no destroy, uncertain ---
S27="$TMPDIR_TEST/case27"
mkdir -p "$S27"
setup_snaps "$S27" local "tank/z6" shift-1 shift-2 shift-3
setup_snaps "$S27" remote "backup/z6" shift-1 shift-2 shift-3
cat > "$REMOTE_FAKE_BIN/sh" <<'EOF'
#!/usr/bin/env bash
echo "SHIFT_PRUNE_LOCKED"
if [[ "$*" == *"zfs destroy"* ]]; then
  zfs list -H -o name -t snapshot -d 1 "$4" >/dev/null
  exit 1
fi
zfs list -H -o name -t snapshot -d 1 "${2##* }" >/dev/null
exit 1
EOF
chmod +x "$REMOTE_FAKE_BIN/sh"

set +e
err27=$(
  PATH="$FAKE_BIN:$PATH" \
  SHIFT_TEST_STATE="$S27" \
  SHIFT_RETRY_DELAYS="0 0" \
  SHIFT_REMOTE="root@backup.example.invalid" \
  SHIFT_DATASET_MAPS="tank/z6=backup/z6" \
  bash "$SHIFT_PRUNE" push --keep-local 1 --keep-remote 1 2>&1
)
rc27=$?
set -e
rm -f "$REMOTE_FAKE_BIN/sh"
if [[ "$rc27" -eq 0 ]]; then
  echo "FAIL: case27 expected non-zero exit when remote matching step fails after listing" >&2
  exit 1
fi
z6_attempts=0
if [[ -f "$S27/remote_destroy_attempts.log" ]]; then
  z6_attempts="$(wc -l < "$S27/remote_destroy_attempts.log")"
  z6_attempts="${z6_attempts// /}"
fi
assert_eq "$z6_attempts" "0" "case27 must not issue zfs destroy when remote matching step fails"
assert_eq "$(tr '\n' ' ' < "$S27/remote/backup_z6.snaps" | sed 's/ $//')" "shift-1 shift-2 shift-3" "case27 remote snapshots must remain intact"
if printf '%s' "$err27" | grep -qiE "ALREADY_GONE|already gone"; then
  echo "FAIL: case27 must not report ALREADY_GONE when remote matching step fails" >&2
  exit 1
fi
if ! printf '%s' "$err27" | grep -qi "uncertain"; then
  echo "FAIL: case27 expected uncertain failure to be reported" >&2
  exit 1
fi

echo "PASS: all shift-prune tests passed"
