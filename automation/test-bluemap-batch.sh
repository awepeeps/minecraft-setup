#!/usr/bin/env bash
# BlueMap scheduling wrapper tests use mocked Docker/RCON only.
set -euo pipefail
root="$(cd -- "$(dirname -- "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/server/plugins/BlueMap" "$tmp/server/bluemap" "$tmp/state"
printf 'fixture\n' > "$tmp/server/server.properties"
cat > "$tmp/bin/docker" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$CALLS"
if [[ "$1 $2" == 'inspect --format' ]]; then
  [[ "${INSPECT_HANG:-0}" == 0 ]] || exec sleep 20
  case "$3" in *Mounts*) echo "bind $SERVER_DIR /data";; *Running*) echo true;; esac
  exit 0
fi
if [[ "$1 $2 $3" == 'exec minecraft rcon-cli' ]]; then
  case "$4" in
    'save-all flush') [[ "${SAVE_FAIL:-0}" == 0 ]] || exit 1; echo 'Saved the game';;
    'bluemap freeze '*)
      map="${4#bluemap freeze }"
      [[ "${FREEZE_FAIL:-}" != "$map" ]] || exit 1
      # Freezes work until the updates are queued, then RCON stops answering.
      if [[ "${REFREEZE_FAIL:-0}" == 1 ]] && grep -q 'bluemap update' "$CALLS"; then exit 1; fi
      echo "Map $map is now frozen and will no longer automatically update";;
    'bluemap update '*)
      map="${4#bluemap update }"
      [[ "${UPDATE_FAIL:-}" != "$map" ]] || { echo 'Unknown map'; exit 0; }
      [[ "${UPDATE_RCON_FAIL:-}" != "$map" ]] || exit 1
      case "${UPDATE_ACK_SHAPE:-full}" in
        # Captured real isolated BlueMap 5.29 RCON response: only the
        # synchronous initiation line (with ANSI + legacy formatting codes).
        initiation-only) printf '\033[32m§xCreating update-tasks ...\\r\\n\\r\\n';;
        # Malformed-but-parseable response lacking the initiation ack.
        per-map-only) printf 'Created new update-task for map Display %s\\r\\n' "$map";;
        *) printf '\033[32mCreating update-tasks ...\\r\\nCreated new update-task for map Display %s\\r\\nUse /bluemap to see the progress\\r\\n' "$map";;
      esac;;
    'bluemap tasks')
      calls=0
      [[ ! -f "$TASKS_CALLS_FILE" ]] || read -r calls < "$TASKS_CALLS_FILE"
      calls=$((calls + 1)); printf '%s\n' "$calls" > "$TASKS_CALLS_FILE"
      if [[ "$calls" == 1 ]]; then
        [[ "${TASKS_INITIAL_FAIL:-0}" == 0 ]] || exit 1
        if [[ "${TASKS_INITIAL_BUSY:-0}" == 1 ]]; then
          echo 'Tasks: currently updating map world'
        else
          echo 'Tasks: §a✔ no pending tasks, all done'
        fi
        exit 0
      fi
      [[ "${TASKS_POLL_FAIL:-0}" == 0 ]] || exit 1
      if [[ -f "$PENDING_FILE" ]]; then read -r remaining < "$PENDING_FILE"; else remaining="${TASKS_PENDING:-0}"; fi
      if (( remaining > 0 )); then
        remaining=$((remaining - 1)); printf '%s\n' "$remaining" > "$PENDING_FILE"
        echo 'Tasks: currently updating map world'
      else
        echo 'Tasks: §a✔ no pending tasks, all done'
      fi;;
    *) exit 3;;
  esac
  exit 0
fi
exit 3
SH
chmod +x "$tmp/bin/docker"
export PATH="$tmp/bin:$PATH" CALLS="$tmp/calls" SERVER_DIR="$tmp/server" STATE_DIR="$tmp/state"
export CONTAINER=minecraft DATA_DEST=/data BLUEMAP_MAPS=world,world_the_nether,world_the_end
export BLUEMAP_QUEUE_TIMEOUT=4 BLUEMAP_POLL_INTERVAL=1 RCON_CALL_TIMEOUT=2
export PENDING_FILE="$tmp/pending" TASKS_CALLS_FILE="$tmp/tasks-calls"
script="$root/automation/bluemap-batch.sh"
run() {
  local mode=--apply arg
  local -a env_args=()
  for arg in "$@"; do
    if [[ "$arg" == RUN_MODE=* ]]; then mode="${arg#RUN_MODE=}"; else env_args+=("$arg"); fi
  done
  : > "$CALLS"
  rm -f "$PENDING_FILE" "$TASKS_CALLS_FILE"
  env "${env_args[@]}" bash "$script" "$mode" >"$tmp/out" 2>"$tmp/err"
}
has() { grep -Fq -- "$1" "$CALLS"; }
check() { local name="$1"; shift; if "$@"; then echo "ok - $name"; else echo "not ok - $name"; cat "$tmp/err" 2>/dev/null || true; exit 1; fi; }
export -f run has
export script tmp

check freeze_only_freezes_all bash -c 'run RUN_MODE=--freeze-only && [[ $(grep -c "bluemap freeze" "$CALLS") == 3 ]] && ! grep -q "bluemap update\|save-all flush" "$CALLS"'
check apply_queues_all_maps_and_waits_idle bash -c 'run TASKS_PENDING=1 && [[ $(grep -c "bluemap freeze" "$CALLS") == 3 ]] && [[ $(grep -c "bluemap update" "$CALLS") == 3 ]] && has "save-all flush" && grep -q "render queue is idle" "$tmp/out"'
check initiation_only_ack_completes_without_cleanup_freeze bash -c 'export UPDATE_ACK_SHAPE=initiation-only; run TASKS_PENDING=1 && [[ $(grep -c "bluemap update" "$CALLS") == 3 ]] && [[ $(grep -c "bluemap freeze" "$CALLS") == 3 ]] && has "save-all flush" && grep -q "render queue is idle" "$tmp/out"'
check update_without_initiation_ack_fails bash -c 'export UPDATE_ACK_SHAPE=per-map-only; rm -f "$PENDING_FILE"; ! run && [[ $(grep -c "bluemap update" "$CALLS") == 1 ]] && [[ $(grep -c "bluemap freeze" "$CALLS") -ge 4 ]]'
check update_ack_failure_freezes_cancels_partial_batch bash -c 'rm -f "$PENDING_FILE"; ! run UPDATE_RCON_FAIL=world_the_nether && [[ $(grep -c "bluemap update" "$CALLS") == 2 ]] && [[ $(grep -c "bluemap freeze" "$CALLS") -ge 6 ]]'
check malformed_ack_refuses_completion bash -c '! run UPDATE_FAIL=world && [[ $(grep -c "bluemap update" "$CALLS") == 1 ]] && [[ $(grep -c "bluemap freeze" "$CALLS") -ge 4 ]]'
check queue_timeout_freezes_all bash -c '! run TASKS_PENDING=99 BLUEMAP_QUEUE_TIMEOUT=1 && grep -q "did not empty" "$tmp/err" && [[ $(grep -c "bluemap freeze" "$CALLS") -ge 6 ]]'
check unconfirmed_cleanup_freeze_is_reported bash -c '! run REFREEZE_FAIL=1 TASKS_PENDING=99 BLUEMAP_QUEUE_TIMEOUT=1 && [[ $(grep -c "may still be rendering" "$tmp/err") == 3 ]]'
check stuck_docker_inspect_is_bounded bash -c '! run INSPECT_HANG=1 RCON_CALL_TIMEOUT=1 && grep -q "could not inspect" "$tmp/err"'
check initial_busy_preserves_queue bash -c '! run TASKS_INITIAL_BUSY=1 && [[ $(grep -c "bluemap tasks" "$CALLS") == 1 ]] && ! grep -q "bluemap freeze\|bluemap update\|save-all flush" "$CALLS"'
check initial_queue_error_preserves_state bash -c '! run TASKS_INITIAL_FAIL=1 && [[ $(grep -c "bluemap tasks" "$CALLS") == 1 ]] && ! grep -q "bluemap freeze\|bluemap update\|save-all flush" "$CALLS"'
check post_enqueue_queue_error_freezes_batch bash -c '! run TASKS_POLL_FAIL=1 && [[ $(grep -c "bluemap update" "$CALLS") == 3 ]] && [[ $(grep -c "bluemap freeze" "$CALLS") -ge 6 ]]'
check invalid_ids_refuse_before_rcon bash -c ': > "$CALLS"; ! run BLUEMAP_MAPS="world,../other" && ! grep -q "exec minecraft" "$CALLS"'
check symlink_lock_refuses_before_rcon bash -c 'rm -f "$STATE_DIR/lifecycle.lock"; ln -s "$tmp/out" "$STATE_DIR/lifecycle.lock"; : > "$CALLS"; ! run && ! grep -q "exec minecraft" "$CALLS"; rc=$?; rm "$STATE_DIR/lifecycle.lock"; exit "$rc"'

check held_lock_refuses_before_rcon bash -c 'exec 7>>"$STATE_DIR/lifecycle.lock"; flock -n 7; ! run && grep -q "another lifecycle job" "$tmp/err" && ! grep -q "exec minecraft" "$CALLS"'
check protected_server_dir_refused bash -c '! run "PROTECTED_PATHS=$SERVER_DIR" && [[ ! -s "$CALLS" ]]'
check usage_is_required bash -c '! run RUN_MODE=--bogus && [[ ! -s "$CALLS" ]]'

# backup-scheduled.sh runs the batch first only when asked, and always backs up.
mkdir "$tmp/scripts"
cp "$root/automation/backup-scheduled.sh" "$tmp/scripts/"
printf '#!/bin/bash\necho "batch $*" >> "$EVENTS"\nexit "${BATCH_RC:-0}"\n' > "$tmp/scripts/bluemap-batch.sh"
printf '#!/bin/bash\necho backup >> "$EVENTS"\nexit "${BACKUP_RC:-0}"\n' > "$tmp/scripts/backup.sh"
export EVENTS="$tmp/events" RESET_UNTIL=2000-01-01 BACKUP_PHASE=live
scheduled() { : > "$EVENTS"; env "$@" bash "$tmp/scripts/backup-scheduled.sh" >"$tmp/out" 2>"$tmp/err"; }
export -f scheduled
check scheduled_default_skips_batch bash -c 'scheduled && [[ "$(<"$EVENTS")" == backup ]]'
check scheduled_runs_batch_before_backup bash -c 'scheduled BLUEMAP_BATCH=1 && [[ "$(<"$EVENTS")" == $'"'"'batch --apply\nbackup'"'"' ]]'
check scheduled_failed_batch_still_backs_up bash -c 'scheduled BLUEMAP_BATCH=1 BATCH_RC=2 && [[ "$(tail -n1 "$EVENTS")" == backup ]] && grep -q "WARNING: BlueMap batch failed" "$tmp/err"'
check scheduled_bad_value_still_backs_up bash -c 'scheduled BLUEMAP_BATCH=yes && [[ "$(<"$EVENTS")" == backup ]] && grep -q "must be 0 or 1" "$tmp/err"'
check scheduled_keeps_backup_failure bash -c '! scheduled BLUEMAP_BATCH=1 BACKUP_RC=3'
check scheduled_inactive_phase_runs_nothing bash -c 'scheduled BLUEMAP_BATCH=1 BACKUP_PHASE=test && [[ ! -s "$EVENTS" ]]'

echo 'BlueMap batch tests passed.'
