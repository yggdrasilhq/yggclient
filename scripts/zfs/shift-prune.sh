#!/usr/bin/env bash
set -euo pipefail

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

contains() {
  local needle="$1"; shift || true
  local v
  for v in "$@"; do [[ "$v" == "$needle" ]] && return 0; done
  return 1
}

expand_identity() {
  local value="$1"
  printf '%s\n' "${value//\{identity\}/$IDENTITY}"
}

run_cmd() {
  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[DRY-RUN] ' >&2
    printf '%q ' "$@" >&2
    printf '\n' >&2
    return 0
  fi
  "$@"
}

# Execute a remote command via ssh with retries and backoff.
# Outputs stdout of the successful attempt to stdout.
run_remote_retry() {
  local attempt=0
  local max_retries="${#RETRY_DELAYS[@]}"
  local out_file err_file rc delay
  out_file="$(mktemp)"
  err_file="$(mktemp)"

  while true; do
    : >"$out_file"
    : >"$err_file"
    rc=0
    ssh -n "${SSH_ARGS[@]}" "$REMOTE" "$@" >"$out_file" 2>"$err_file" || rc=$?
    if (( rc == 0 )); then
      cat "$out_file"
      rm -f "$out_file" "$err_file"
      return 0
    fi
    if (( attempt >= max_retries )); then
      cat "$err_file" >&2
      rm -f "$out_file" "$err_file"
      return "$rc"
    fi
    delay="${RETRY_DELAYS[$attempt]}"
    log "Remote command failed (exit ${rc}, attempt $((attempt + 1))/$((max_retries + 1))); retrying in ${delay}s: $*"
    sleep "$delay"
    attempt=$((attempt + 1))
  done
}

# Match an exact line in a file using grep -qxF.
# Returns 0 if present, 1 if absent, 2 on matcher error (exit >= 2, e.g. 127).
file_has_exact_line() {
  local needle="$1" file="$2" rc=0
  grep -qxF "$needle" "$file" || rc=$?
  if (( rc == 0 )); then
    return 0
  elif (( rc == 1 )); then
    return 1
  fi
  log "ERROR: Line match failed for '${needle}' (grep exit ${rc})"
  return 2
}

# Match an exact line in a string using grep -qxF.
# Returns 0 if present, 1 if absent, 2 on matcher error (exit >= 2, e.g. 127).
text_has_exact_line() {
  local needle="$1" text="$2" rc=0
  grep -qxF "$needle" <<<"$text" || rc=$?
  if (( rc == 0 )); then
    return 0
  elif (( rc == 1 )); then
    return 1
  fi
  log "ERROR: Line match failed for '${needle}' (grep exit ${rc})"
  return 2
}

# Returns 0 if remote dataset exists, 1 if missing, 2 if remote check failed (uncertain).
remote_dataset_exists() {
  local dataset="$1"
  local attempt=0
  local max_retries="${#RETRY_DELAYS[@]}"
  local out_file err_file rc delay
  local -a list_cmd=(zfs list -H -o name)
  if [[ "$dataset" == */* ]]; then
    list_cmd+=(-d 1 "${dataset%/*}")
  else
    list_cmd+=(-d 0)
  fi
  out_file="$(mktemp)"
  err_file="$(mktemp)"

  while true; do
    : >"$out_file"
    : >"$err_file"
    rc=0
    ssh -n "${SSH_ARGS[@]}" "$REMOTE" "${list_cmd[@]}" >"$out_file" 2>"$err_file" || rc=$?
    if (( rc == 0 )); then
      local match_rc=0
      file_has_exact_line "$dataset" "$out_file" || match_rc=$?
      rm -f "$out_file" "$err_file"
      if (( match_rc == 0 )); then
        return 0
      elif (( match_rc == 1 )); then
        return 1
      fi
      log "ERROR: Remote dataset ${dataset}: presence uncertain (matcher failed)"
      return 2
    fi
    if (( attempt >= max_retries )); then
      cat "$err_file" >&2
      rm -f "$out_file" "$err_file"
      log "ERROR: Remote dataset ${dataset}: presence uncertain after exit ${rc}"
      return 2
    fi
    delay="${RETRY_DELAYS[$attempt]}"
    log "Remote dataset check failed for ${dataset} (exit ${rc}, attempt $((attempt + 1))/$((max_retries + 1))); retrying in ${delay}s"
    sleep "$delay"
    attempt=$((attempt + 1))
  done
}

# Build a remote shell command serialized under a per-pool flock.
# The lock lives on the remote host that owns the pool; every executor reaches
# that pool via ssh to that host, so a host-local lock at
# /run/lock/shift-prune.<pool>.lock is shared by all executors and no
# cross-host locking is needed.
_remote_flock_wrap() {
  local timeout="$1" pool="$2"
  shift 2
  local cmd_q="" arg
  for arg in "$@"; do
    printf -v cmd_q '%s%s%q' "$cmd_q" "${cmd_q:+ }" "$arg"
  done
  printf 'if [ ! -d /run/lock ] || [ ! -w /run/lock ]; then echo "shift-prune: /run/lock missing or not writable on remote" >&2; exit 1; fi; exec flock -w %q /run/lock/shift-prune.%s.lock %s' \
    "$timeout" "$pool" "$cmd_q"
}

remote_flock_cmd() {
  local timeout="$1" pool="$2"
  shift 2
  local cmd_q="" arg
  for arg in "$@"; do
    printf -v cmd_q '%s%s%q' "$cmd_q" "${cmd_q:+ }" "$arg"
  done
  _remote_flock_wrap "$timeout" "$pool" sh -c "echo SHIFT_PRUNE_LOCKED; exec ${cmd_q}"
}

remote_destroy_flock_cmd() {
  local timeout="$1" pool="$2" dataset="$3" full="$4"
  local inner_script='echo SHIFT_PRUNE_LOCKED; if list_out=$(zfs list -H -o name -t snapshot -d 1 "$1"); then if printf "%s\n" "$list_out" | { while IFS= read -r l; do [ "$l" = "$2" ] && exit 0; done; exit 1; }; then exec zfs destroy "$2"; fi; echo SHIFT_PRUNE_ALREADY_GONE; exit 0; fi; exit 1'
  _remote_flock_wrap "$timeout" "$pool" sh -c "$inner_script" _ "$dataset" "$full"
}

# Returns 0 if snapshot exists, 1 if absent, 2 if remote check failed.
remote_snapshot_exists() {
  local dataset="$1" snap="$2"
  local list_out
  if ! list_out="$(run_remote_retry zfs list -H -o name -t snapshot -d 1 "$dataset")"; then
    return 2
  fi
  local match_rc=0
  text_has_exact_line "${dataset}@${snap}" "$list_out" || match_rc=$?
  if (( match_rc == 0 )); then
    return 0
  elif (( match_rc == 1 )); then
    return 1
  fi
  log "ERROR: Remote ${dataset}@${snap}: snapshot presence uncertain (matcher failed)"
  return 2
}

# Re-check snapshot existence under the same per-pool remote flock.
# Returns 0 if snapshot exists, 1 if absent, 2 if lock not acquired or check failed.
remote_snapshot_exists_locked() {
  local dataset="$1" snap="$2"
  local pool="${dataset%%/*}"
  local remote_cmd
  remote_cmd="$(remote_flock_cmd "$REMOTE_LOCK_TIMEOUT" "$pool" zfs list -H -o name -t snapshot -d 1 "$dataset")"

  local attempt=0
  local max_retries="${#RETRY_DELAYS[@]}"
  local out_file err_file rc delay
  out_file="$(mktemp)"
  err_file="$(mktemp)"

  while true; do
    : >"$out_file"
    : >"$err_file"
    rc=0
    ssh -n "${SSH_ARGS[@]}" "$REMOTE" "$remote_cmd" >"$out_file" 2>"$err_file" || rc=$?
    if (( rc == 0 )); then
      local match_rc=0
      file_has_exact_line "${dataset}@${snap}" "$out_file" || match_rc=$?
      rm -f "$out_file" "$err_file"
      if (( match_rc == 0 )); then
        return 0
      elif (( match_rc == 1 )); then
        return 1
      fi
      log "ERROR: Remote ${dataset}@${snap}: locked existence check uncertain (matcher failed)"
      return 2
    fi
    if (( rc != 255 )) && ! grep -qxF 'SHIFT_PRUNE_LOCKED' "$out_file"; then
      cat "$err_file" >&2
      rm -f "$out_file" "$err_file"
      return 2
    fi
    if (( attempt >= max_retries )); then
      cat "$err_file" >&2
      rm -f "$out_file" "$err_file"
      return 2
    fi
    delay="${RETRY_DELAYS[$attempt]}"
    log "Remote locked existence check failed for ${dataset}@${snap} (exit ${rc}, attempt $((attempt + 1))/$((max_retries + 1))); retrying in ${delay}s"
    sleep "$delay"
    attempt=$((attempt + 1))
  done
}

# Destroy a remote snapshot with per-pool remote flock serialization and retries.
# On ssh disconnect (exit 255), re-checks existence under the pool lock and retries
# with backoff if still present, failing closed if uncertain or budget exhausted.
# Return codes:
#   0: destroyed (or confirmed already absent)
#   1: failed after retries
#   2: completion uncertain after ssh disconnect or lock timeout (skip dataset)
remote_destroy_snapshot() {
  local dataset="$1" snap="$2"
  local full="${dataset}@${snap}"
  local pool="${dataset%%/*}"
  local remote_cmd
  remote_cmd="$(remote_destroy_flock_cmd "$REMOTE_LOCK_TIMEOUT" "$pool" "$dataset" "$full")"

  if [[ "$DRY_RUN" == "1" ]]; then
    printf '[DRY-RUN] ' >&2
    printf '%q ' ssh -n "${SSH_ARGS[@]}" "$REMOTE" "$remote_cmd" >&2
    printf '\n' >&2
    return 0
  fi

  local exists_rc
  if contains "$full" "${UNCERTAIN_SNAPSHOTS[@]}"; then
    if remote_snapshot_exists_locked "$dataset" "$snap"; then
      exists_rc=0
    else
      exists_rc=$?
    fi
    if (( exists_rc == 1 )); then
      log "Remote ${full}: snapshot no longer exists under pool lock; treating as destroyed"
      return 0
    fi
    log "ERROR: Remote ${full}: previously uncertain in this run and still not confirmed absent; refusing duplicate destroy"
    return 2
  fi

  local attempt=0
  local max_retries="${#RETRY_DELAYS[@]}"
  local out_file rc delay
  out_file="$(mktemp)"

  while true; do
    : >"$out_file"
    rc=0
    ssh -n "${SSH_ARGS[@]}" "$REMOTE" "$remote_cmd" >"$out_file" || rc=$?
    if (( rc == 0 )); then
      if grep -qxF 'SHIFT_PRUNE_ALREADY_GONE' "$out_file"; then
        log "Remote ${full}: snapshot already gone under pool lock; treating as destroyed"
      fi
      rm -f "$out_file"
      return 0
    fi

    # SSH exit 255 indicates a transport/connection drop where the remote
    # `zfs destroy` may still be running. Re-check existence under the same
    # per-pool lock: treat as done if confirmed absent, retry under lock if
    # still present and budget remains, or fail closed if uncertain/exhausted.
    if (( rc == 255 )); then
      if remote_snapshot_exists_locked "$dataset" "$snap"; then
        exists_rc=0
      else
        exists_rc=$?
      fi
      if (( exists_rc == 1 )); then
        rm -f "$out_file"
        log "Remote ${full}: snapshot no longer exists after ssh disconnect; treating as destroyed"
        return 0
      elif (( exists_rc != 0 )); then
        rm -f "$out_file"
        log "ERROR: Remote ${full}: ssh disconnect during destroy (exit ${rc}); completion uncertain (recording as uncertain and skipping rest of ${dataset})"
        return 2
      fi
      if (( attempt >= max_retries )); then
        rm -f "$out_file"
        log "ERROR: Remote ${full}: ssh disconnect during destroy (exit ${rc}) and retry budget exhausted; completion uncertain (recording as uncertain and skipping rest of ${dataset})"
        return 2
      fi
      delay="${RETRY_DELAYS[$attempt]}"
      log "Remote destroy hit ssh disconnect for ${full} (exit ${rc}, attempt $((attempt + 1))/$((max_retries + 1))); snapshot still present under lock, retrying in ${delay}s"
      sleep "$delay"
      attempt=$((attempt + 1))
      continue
    fi

    if ! grep -qxF 'SHIFT_PRUNE_LOCKED' "$out_file"; then
      rm -f "$out_file"
      log "ERROR: Remote ${full}: failed to acquire pool lock (${pool}) (exit ${rc}); completion uncertain (recording as uncertain and skipping rest of ${dataset})"
      return 2
    fi

    if (( attempt >= max_retries )); then
      rm -f "$out_file"
      return "$rc"
    fi
    delay="${RETRY_DELAYS[$attempt]}"
    log "Remote destroy failed for ${full} (exit ${rc}, attempt $((attempt + 1))/$((max_retries + 1))); checking existence in ${delay}s before retry"
    sleep "$delay"
    attempt=$((attempt + 1))

    if remote_snapshot_exists_locked "$dataset" "$snap"; then
      exists_rc=0
    else
      exists_rc=$?
    fi
    if (( exists_rc == 1 )); then
      rm -f "$out_file"
      log "Remote ${full}: snapshot no longer exists after failed destroy; treating as destroyed"
      return 0
    elif (( exists_rc != 0 )); then
      rm -f "$out_file"
      log "ERROR: Remote ${full}: could not verify snapshot existence before retry (exit ${rc}); completion uncertain (recording as uncertain and skipping rest of ${dataset})"
      return 2
    fi
  done
}

# Returns 0 if local dataset exists, 1 if missing, 2 if local check failed (uncertain).
local_dataset_exists() {
  local dataset="$1"
  local out_file err_file rc=0
  local -a list_cmd=(zfs list -H -o name)
  if [[ "$dataset" == */* ]]; then
    list_cmd+=(-d 1 "${dataset%/*}")
  else
    list_cmd+=(-d 0)
  fi
  out_file="$(mktemp)"
  err_file="$(mktemp)"
  "${list_cmd[@]}" >"$out_file" 2>"$err_file" || rc=$?
  if (( rc == 0 )); then
    local match_rc=0
    file_has_exact_line "$dataset" "$out_file" || match_rc=$?
    rm -f "$out_file" "$err_file"
    if (( match_rc == 0 )); then
      return 0
    elif (( match_rc == 1 )); then
      return 1
    fi
    log "ERROR: Local dataset ${dataset}: presence uncertain (matcher failed)"
    return 2
  fi
  cat "$err_file" >&2
  rm -f "$out_file" "$err_file"
  log "ERROR: Local dataset ${dataset}: presence uncertain after exit ${rc}"
  return 2
}

list_prefixed_snaps_local() {
  local dataset="$1"
  local raw
  raw="$(zfs list -H -t snapshot -o name -s creation -r "$dataset")" || return $?
  printf '%s\n' "$raw" \
    | awk -F'@' -v ds="$dataset" -v p="$SNAPSHOT_PREFIX" '$1==ds && index($2,p"-")==1 {print $2}'
}

list_prefixed_snaps_remote() {
  local dataset="$1"
  local raw
  raw="$(run_remote_retry zfs list -H -t snapshot -o name -s creation -r "$dataset")" || return $?
  printf '%s\n' "$raw" \
    | awk -F'@' -v ds="$dataset" -v p="$SNAPSHOT_PREFIX" '$1==ds && index($2,p"-")==1 {print $2}'
}

newest_snap_local() {
  local dataset="$1"
  local exists_rc
  if local_dataset_exists "$dataset"; then
    exists_rc=0
  else
    exists_rc=$?
  fi
  if (( exists_rc == 1 )); then
    return 0
  elif (( exists_rc != 0 )); then
    return 1
  fi
  local -a snaps=()
  local snap_out
  if ! snap_out="$(list_prefixed_snaps_local "$dataset")"; then
    return 1
  fi
  if [[ -n "$snap_out" ]]; then
    mapfile -t snaps <<< "$snap_out"
  fi
  if (( ${#snaps[@]} > 0 )); then
    printf '%s\n' "${snaps[-1]}"
  fi
}

newest_snap_remote() {
  local dataset="$1"
  local exists_rc
  if remote_dataset_exists "$dataset"; then
    exists_rc=0
  else
    exists_rc=$?
  fi
  if (( exists_rc == 1 )); then
    return 0
  elif (( exists_rc != 0 )); then
    return 1
  fi
  local -a snaps=()
  local snap_out
  if ! snap_out="$(list_prefixed_snaps_remote "$dataset")"; then
    return 1
  fi
  if [[ -n "$snap_out" ]]; then
    mapfile -t snaps <<< "$snap_out"
  fi
  if (( ${#snaps[@]} > 0 )); then
    printf '%s\n' "${snaps[-1]}"
  fi
}

cap_remove_count_by_anchor() {
  local remove_count="$1" anchor="$2"
  shift 2
  local -a snaps=("$@")
  [[ -z "$anchor" ]] && { printf '%s\n' "$remove_count"; return 0; }
  local i
  for ((i=0; i<${#snaps[@]}; i++)); do
    if [[ "${snaps[$i]}" == "$anchor" ]]; then
      if (( remove_count > i )); then
        log "Capping prune count from ${remove_count} to ${i} to preserve destination's newest snapshot (${anchor})"
        remove_count="$i"
      fi
      printf '%s\n' "$remove_count"
      return 0
    fi
  done
  log "WARNING: Destination anchor (${anchor}) not found in source snapshot list; refusing to prune"
  printf '0\n'
}

prune_local_dataset() {
  local dataset="$1" keep="$2" dest_anchor="${3:-}"
  local -a snaps=()
  local s exists_rc
  if local_dataset_exists "$dataset"; then
    exists_rc=0
  else
    exists_rc=$?
  fi
  if (( exists_rc == 1 )); then
    log "Local ${dataset}: dataset missing, skipping"
    return 0
  elif (( exists_rc != 0 )); then
    log "ERROR: Local ${dataset}: dataset presence uncertain; skipping prune"
    return 1
  fi

  local snap_out
  if ! snap_out="$(list_prefixed_snaps_local "$dataset")"; then
    log "ERROR: Local ${dataset}: failed to list snapshots"
    return 1
  fi
  if [[ -n "$snap_out" ]]; then
    mapfile -t snaps <<< "$snap_out"
  fi
  local count="${#snaps[@]}"
  if (( count <= keep )); then
    log "Local ${dataset}: ${count} snapshots <= keep(${keep}), nothing to prune"
    return 0
  fi
  local remove_count=$((count - keep))
  remove_count="$(cap_remove_count_by_anchor "$remove_count" "$dest_anchor" "${snaps[@]}")"
  if (( remove_count <= 0 )); then
    log "Local ${dataset}: nothing to prune after preserving destination anchor"
    return 0
  fi
  log "Local ${dataset}: pruning ${remove_count} old snapshots (keep ${keep})"
  local i
  for ((i=0; i<remove_count; i++)); do
    s="${snaps[$i]}"
    if ! run_cmd zfs destroy "${dataset}@${s}"; then
      log "ERROR: Local ${dataset}: failed to destroy ${dataset}@${s}"
      return 1
    fi
  done
}

prune_remote_dataset() {
  local dataset="$1" keep="$2" dest_anchor="${3:-}"
  local -a snaps=()
  local s exists_rc
  if remote_dataset_exists "$dataset"; then
    exists_rc=0
  else
    exists_rc=$?
  fi
  if (( exists_rc == 1 )); then
    log "Remote ${dataset}: dataset missing, skipping"
    return 0
  elif (( exists_rc != 0 )); then
    log "ERROR: Remote ${dataset}: dataset presence uncertain; skipping prune"
    return 1
  fi

  local snap_out
  if ! snap_out="$(list_prefixed_snaps_remote "$dataset")"; then
    log "ERROR: Remote ${dataset}: failed to list snapshots"
    return 1
  fi
  if [[ -n "$snap_out" ]]; then
    mapfile -t snaps <<< "$snap_out"
  fi
  local count="${#snaps[@]}"
  if (( count <= keep )); then
    log "Remote ${dataset}: ${count} snapshots <= keep(${keep}), nothing to prune"
    return 0
  fi
  local remove_count=$((count - keep))
  remove_count="$(cap_remove_count_by_anchor "$remove_count" "$dest_anchor" "${snaps[@]}")"
  if (( remove_count <= 0 )); then
    log "Remote ${dataset}: nothing to prune after preserving destination anchor"
    return 0
  fi
  log "Remote ${dataset}: pruning ${remove_count} old snapshots (keep ${keep})"
  local i destroy_rc
  for ((i=0; i<remove_count; i++)); do
    s="${snaps[$i]}"
    destroy_rc=0
    remote_destroy_snapshot "$dataset" "$s" || destroy_rc=$?
    if (( destroy_rc == 2 )); then
      UNCERTAIN_SNAPSHOTS+=("${dataset}@${s}")
      log "ERROR: Remote ${dataset}: destroy of ${dataset}@${s} is uncertain; skipping remaining snapshots for ${dataset}"
      return 1
    elif (( destroy_rc != 0 )); then
      log "ERROR: Remote ${dataset}: failed to destroy ${dataset}@${s}"
      return 1
    fi
  done
}

ACTION="${SHIFT_ACTION:-push}"
REMOTE="${SHIFT_REMOTE:-root@build-host.example}"
IDENTITY="${SHIFT_IDENTITY:-$(hostname -s)}"
DATASET_MAPS="${SHIFT_DATASET_MAPS:-}"
SRC_DATASET="${SHIFT_SRC_DATASET:-}"
DST_DATASET="${SHIFT_DST_DATASET:-}"
SNAPSHOT_PREFIX="${SHIFT_SNAPSHOT_PREFIX:-shift}"
SSH_OPTS="${SHIFT_SSH_OPTS:-}"
PRUNE_KEEP_LOCAL="${SHIFT_PRUNE_KEEP_LOCAL:-48}"
PRUNE_KEEP_REMOTE="${SHIFT_PRUNE_KEEP_REMOTE:-48}"
PRUNE_LOCAL="${SHIFT_PRUNE_LOCAL:-1}"
PRUNE_REMOTE="${SHIFT_PRUNE_REMOTE:-1}"
DRY_RUN="${SHIFT_DRY_RUN:-0}"
RETRY_DELAYS_STR="${SHIFT_RETRY_DELAYS:-2 5 10}"
REMOTE_LOCK_TIMEOUT="${SHIFT_REMOTE_LOCK_TIMEOUT:-30}"

read -r -a RETRY_DELAYS <<< "$RETRY_DELAYS_STR"

while [[ $# -gt 0 ]]; do
  case "$1" in
    push|pull) ACTION="$1"; shift ;;
    --keep-local) PRUNE_KEEP_LOCAL="$2"; shift 2 ;;
    --keep-remote) PRUNE_KEEP_REMOTE="$2"; shift 2 ;;
    --no-local) PRUNE_LOCAL=0; shift ;;
    --no-remote) PRUNE_REMOTE=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    *) die "Unknown argument: $1" ;;
  esac
done

contains "$ACTION" push pull || die "Action must be push or pull"

if [[ -z "$DATASET_MAPS" ]]; then
  if [[ -n "$SRC_DATASET" && -n "$DST_DATASET" ]]; then
    DATASET_MAPS="${SRC_DATASET}=${DST_DATASET}"
  else
    die "Set SHIFT_DATASET_MAPS (or SHIFT_SRC_DATASET + SHIFT_DST_DATASET)"
  fi
fi

declare -a SSH_ARGS=()
if [[ -n "$SSH_OPTS" ]]; then
  read -r -a SSH_ARGS <<< "$SSH_OPTS"
fi

declare -a FAILED_DATASETS=()
declare -a UNCERTAIN_SNAPSHOTS=()

NL=$'\n'
MAP_INPUT=${DATASET_MAPS//,/$NL}
while IFS= read -r map_line; do
  map_line="${map_line#"${map_line%%[![:space:]]*}"}"
  map_line="${map_line%"${map_line##*[![:space:]]}"}"
  [[ -z "$map_line" ]] && continue
  [[ "$map_line" == \#* ]] && continue
  [[ "$map_line" == *"="* ]] || die "Invalid map entry '${map_line}'"

  src="${map_line%%=*}"
  dst="${map_line#*=}"
  src="$(expand_identity "$src")"
  dst="$(expand_identity "$dst")"

  if [[ "$ACTION" == "push" ]]; then
    local_ds="$src"
    remote_ds="$dst"
    local_anchor=""
    if [[ "$PRUNE_LOCAL" == "1" ]]; then
      if ! local_anchor="$(newest_snap_remote "$remote_ds")"; then
        log "ERROR: Skipping local prune for ${local_ds} because remote destination ${remote_ds} presence is uncertain (could not be queried)"
        FAILED_DATASETS+=("$local_ds")
        local_anchor="__SKIP__"
      fi
    fi
    if [[ "$PRUNE_LOCAL" == "1" && "$local_anchor" != "__SKIP__" ]]; then
      if ! prune_local_dataset "$local_ds" "$PRUNE_KEEP_LOCAL" "$local_anchor"; then
        log "ERROR: Local prune failed for ${local_ds}"
        FAILED_DATASETS+=("$local_ds")
      fi
    fi
    if [[ "$PRUNE_REMOTE" == "1" ]]; then
      if ! prune_remote_dataset "$remote_ds" "$PRUNE_KEEP_REMOTE"; then
        log "ERROR: Remote prune failed for ${remote_ds}"
        FAILED_DATASETS+=("$remote_ds")
      fi
    fi
  else
    local_ds="$dst"
    remote_ds="$src"
    remote_anchor=""
    if [[ "$PRUNE_REMOTE" == "1" ]]; then
      if ! remote_anchor="$(newest_snap_local "$local_ds")"; then
        log "ERROR: Skipping remote prune for ${remote_ds} because local destination ${local_ds} presence is uncertain (could not be queried)"
        FAILED_DATASETS+=("$remote_ds")
        remote_anchor="__SKIP__"
      fi
    fi
    if [[ "$PRUNE_LOCAL" == "1" ]]; then
      if ! prune_local_dataset "$local_ds" "$PRUNE_KEEP_LOCAL"; then
        log "ERROR: Local prune failed for ${local_ds}"
        FAILED_DATASETS+=("$local_ds")
      fi
    fi
    if [[ "$PRUNE_REMOTE" == "1" && "$remote_anchor" != "__SKIP__" ]]; then
      if ! prune_remote_dataset "$remote_ds" "$PRUNE_KEEP_REMOTE" "$remote_anchor"; then
        log "ERROR: Remote prune failed for ${remote_ds}"
        FAILED_DATASETS+=("$remote_ds")
      fi
    fi
  fi

done <<< "$MAP_INPUT"

if (( ${#UNCERTAIN_SNAPSHOTS[@]} > 0 )); then
  log "ERROR: Uncertain remote destroys (not retried; next run will re-evaluate): ${UNCERTAIN_SNAPSHOTS[*]}"
fi

if (( ${#FAILED_DATASETS[@]} > 0 )); then
  log "ERROR: Prune finished with failures for ${#FAILED_DATASETS[@]} dataset(s): ${FAILED_DATASETS[*]}"
  exit 1
fi

log "Prune complete"
