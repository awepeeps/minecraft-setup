#!/usr/bin/env bash
# Keep BlueMap terrain frozen and render changed regions only in bounded batches.
#
#   bash automation/bluemap-batch.sh --freeze-only   # freeze every configured map
#   bash automation/bluemap-batch.sh --apply         # freeze, flush, update, wait for idle
#
# --apply refuses to start while the render queue is busy; --freeze-only cancels
# queued terrain work. A batch that fails after it started freezes the maps again and
# names every map it could not confirm. Live player and marker layers keep updating. See docs/bluemap.md for the schedule.
set -euo pipefail
umask 077

CONTAINER="${CONTAINER:-minecraft}"
SERVER_DIR="${SERVER_DIR:-}"
DATA_DEST="${DATA_DEST:-/data}"
STATE_DIR="${STATE_DIR:-/srv/minecraft/.reset-state}"
BACKUP_TIMEZONE="${BACKUP_TIMEZONE:-UTC}"
PROTECTED_PATHS="${PROTECTED_PATHS:-/ /home /root /srv /mnt /opt /usr /var /etc}"
BLUEMAP_MAPS="${BLUEMAP_MAPS:-world,world_the_nether,world_the_end}"
BLUEMAP_QUEUE_TIMEOUT="${BLUEMAP_QUEUE_TIMEOUT:-900}"
BLUEMAP_POLL_INTERVAL="${BLUEMAP_POLL_INTERVAL:-5}"
RCON_CALL_TIMEOUT="${RCON_CALL_TIMEOUT:-10}"
RCON_KILL_AFTER="${RCON_KILL_AFTER:-2}"

log() { printf '%s bluemap-batch: %s\n' "$(TZ="$BACKUP_TIMEZONE" date '+%Y-%m-%d %H:%M:%S %Z')" "$*"; }
die() { printf 'bluemap-batch: %s\n' "$*" >&2; exit 2; }

mode="${1:-}"
[[ $# == 1 && ( "$mode" == --apply || "$mode" == --freeze-only ) ]] || die 'usage: bluemap-batch.sh --apply|--freeze-only'

[[ -n "$SERVER_DIR" && ! -L "$SERVER_DIR" && -d "$SERVER_DIR" ]] \
  || die 'SERVER_DIR must be an existing real instance directory'
server_dir="$(realpath -e -- "$SERVER_DIR")"
for protected in $PROTECTED_PATHS; do
  [[ "$server_dir" != "$protected" ]] || die 'SERVER_DIR resolves to a protected parent'
done
[[ "$server_dir" != *$'\n'* ]] || die 'SERVER_DIR may not contain a newline'
[[ "$DATA_DEST" == /* && "$DATA_DEST" != / ]] || die 'DATA_DEST must be an absolute container path such as /data'
[[ -n "$CONTAINER" && "$CONTAINER" != -* ]] || die 'CONTAINER must be a non-empty container name'
[[ ! -L "$server_dir/plugins" && -d "$server_dir/plugins" && "$(realpath -e -- "$server_dir/plugins")" == "$server_dir/plugins" ]] \
  || die 'plugins must be a real directory inside SERVER_DIR'
bluemap_dir="$server_dir/plugins/BlueMap"
[[ ! -L "$bluemap_dir" && -d "$bluemap_dir" && "$(realpath -e -- "$bluemap_dir")" == "$bluemap_dir" ]] \
  || die 'BlueMap must be installed in SERVER_DIR/plugins/BlueMap'

[[ "$BLUEMAP_QUEUE_TIMEOUT" =~ ^[0-9]+$ ]] && (( BLUEMAP_QUEUE_TIMEOUT > 0 )) || die 'BLUEMAP_QUEUE_TIMEOUT must be a positive integer'
[[ "$BLUEMAP_POLL_INTERVAL" =~ ^[0-9]+$ ]] && (( BLUEMAP_POLL_INTERVAL > 0 )) || die 'BLUEMAP_POLL_INTERVAL must be a positive integer'
[[ "$RCON_CALL_TIMEOUT" =~ ^[0-9]+$ ]] && (( RCON_CALL_TIMEOUT > 0 )) || die 'RCON_CALL_TIMEOUT must be a positive integer'
[[ "$RCON_KILL_AFTER" =~ ^[0-9]+$ ]] || die 'RCON_KILL_AFTER must be a non-negative integer'
command -v timeout >/dev/null 2>&1 || die 'GNU timeout is required to bound RCON calls'

IFS=, read -r -a map_ids <<< "$BLUEMAP_MAPS"
((${#map_ids[@]} > 0)) || die 'BLUEMAP_MAPS must contain at least one map ID'
declare -A seen_maps=()
for map_id in "${map_ids[@]}"; do
  [[ "$map_id" =~ ^[A-Za-z0-9_-]+$ ]] || die 'BLUEMAP_MAPS must contain simple map IDs'
  [[ -z "${seen_maps[$map_id]:-}" ]] || die 'BLUEMAP_MAPS must not contain duplicate map IDs'
  seen_maps[$map_id]=1
done

[[ ! -L "$STATE_DIR" ]] || die 'STATE_DIR must not be a symlink'
mkdir -p -- "$STATE_DIR"
lockfile="$STATE_DIR/lifecycle.lock"
[[ ! -L "$lockfile" ]] || die 'lifecycle lock cannot be a symlink'
[[ ! -e "$lockfile" || ( -f "$lockfile" && "$(stat -c %h -- "$lockfile")" == 1 ) ]] \
  || die 'lifecycle lock must be a single-link regular file'
exec 9>>"$lockfile"
[[ -f "$lockfile" && ! -L "$lockfile" && "$(stat -c %h -- "$lockfile")" == 1 ]] || die 'lifecycle lock changed or is hard-linked'
flock -n 9 || die 'another lifecycle job (reset, backup or BlueMap batch) is running'

# Every Docker call is bounded, so a stuck daemon cannot hold the lifecycle lock.
bounded() { timeout --signal=TERM --kill-after="${RCON_KILL_AFTER}s" "${RCON_CALL_TIMEOUT}s" "$@"; }

mounts="$(bounded docker inspect --format '{{range .Mounts}}{{println .Type .Source .Destination}}{{end}}' "$CONTAINER")" \
  || die 'could not inspect Docker container'
grep -Fqx -- "bind $server_dir $DATA_DEST" <<<"$mounts" \
  || die 'container bind mount does not exactly match SERVER_DIR and DATA_DEST'
running="$(bounded docker inspect --format '{{.State.Running}}' "$CONTAINER")" || die 'could not read Docker container state'
[[ "$running" == true ]] || die 'Minecraft container is not running'

rcon() {
  bounded docker exec "$CONTAINER" rcon-cli "$@"
}

clean_output() {
  # Remove ANSI terminal sequences, CR, and Minecraft formatting codes without
  # printing untrusted server output into the host journal.
  sed -E $'s/\\x1B\\[[0-9;]*[[:alpha:]]//g; s/§[0-9A-FK-ORa-fk-orxX]//g; s/\\r//g'
}

freeze_map() {  # succeeds only when BlueMap confirms it
  local output
  output="$(rcon "bluemap freeze $1" 2>/dev/null | clean_output)" || return 1
  grep -Fq 'will no longer automatically update' <<<"$output"
}

freeze_maps() {
  local map_id
  for map_id in "${map_ids[@]}"; do
    freeze_map "$map_id" || die "BlueMap did not confirm that map $map_id was frozen"
  done
  log 'all configured terrain maps are frozen; live player and marker layers remain enabled'
}

batch_cleanup() {
  local rc=$?
  trap - EXIT INT TERM
  if (( rc != 0 )); then
    # Do not leave earlier map tasks running if a later enqueue or status call
    # fails. Freeze cancels queued render work and keeps automatic updates off.
    for map_id in "${map_ids[@]}"; do
      freeze_map "$map_id" || printf 'bluemap-batch: WARNING: map %s may still be rendering; run: bluemap freeze %s\n' "$map_id" "$map_id" >&2
    done
  fi
  exit "$rc"
}
if [[ "$mode" == --freeze-only ]]; then
  trap batch_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  freeze_maps
  exit 0
fi

# Preserve work already queued by an operator or another BlueMap task. The
# following freeze cancels map render tasks, so only proceed from a known-idle
# queue; a failed check never freezes or flushes the server.
output="$(rcon 'bluemap tasks' 2>/dev/null | clean_output)" || die 'could not read BlueMap task queue before batch'
grep -Fq 'no pending tasks, all done' <<<"$output" \
  || die 'BlueMap render queue is busy; preserving existing tasks'

trap batch_cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Freeze first so no new file event can publish fresh terrain while this batch
# establishes the save-flush boundary.
freeze_maps
# Flush generated chunk data before asking BlueMap to inspect region files.
rcon 'save-all flush' >/dev/null 2>&1 || die 'save-all flush failed'

for map_id in "${map_ids[@]}"; do
  output="$(rcon "bluemap update $map_id" 2>/dev/null | clean_output)" \
    || die "BlueMap update command failed for map $map_id"
  # In the isolated BlueMap 5.29 capture, the RCON response contains the native
  # "Creating update-tasks ..." acknowledgement but not the per-map
  # "Created new update-task for map" line. Treat that acknowledgement only as
  # proof that the command was accepted; completion is established by the
  # bounded idle-queue check below. BlueMap does not emit this acknowledgement
  # for an unknown map or parse error, so keep those failures hard.
  grep -Fq 'Creating update-tasks' <<<"$output" \
    || die "BlueMap did not acknowledge an update task for map $map_id"
done

log 'update tasks queued; waiting for the BlueMap render queue to empty'
started=$SECONDS
while (( SECONDS - started < BLUEMAP_QUEUE_TIMEOUT )); do
  output="$(rcon 'bluemap tasks' 2>/dev/null | clean_output)" \
    || die 'could not read BlueMap task queue'
  if grep -Fq 'no pending tasks, all done' <<<"$output"; then
    log 'BlueMap render queue is idle'
    exit 0
  fi
  sleep "$BLUEMAP_POLL_INTERVAL"
done

die "BlueMap render queue did not empty within ${BLUEMAP_QUEUE_TIMEOUT}s"
