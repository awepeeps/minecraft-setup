#!/usr/bin/env bash
# Check or install the pinned plugin jars of a server.
#
#   bash automation/install-plugins.sh --check   # read-only; safe on a running server
#   bash automation/install-plugins.sh           # dry run: print the plan
#   bash automation/install-plugins.sh --apply   # install and replace jars
#
# Manifest format (pipe-separated): name|source|version|url|sha256[|jar]
# `jar` is the file name under plugins/ and defaults to <name>.jar. An entry whose
# url ends in .jar is downloaded; any other entry is built from source and taken
# from ARTIFACTS_DIR by its SHA-256 (see automation/build-*.sh). An entry without a
# real SHA-256 is skipped.
#
# --apply verifies every jar first. If the server container is running it then
# requires zero players, takes a backup with backup.sh, stops the server over RCON,
# swaps the jars and reopens the instance through MCSManager. If the swap fails, the
# old jars are put back and the instance is reopened. Every replaced jar is kept in
# a timestamped directory under STALE_BACKUP_DIR.
#
# Jars that no manifest names are only listed. MOVE_UNMANAGED=1 moves them to that
# directory too, unless an entry was skipped. An unlisted jar named like a pinned
# plugin (Name-1.2.jar) stops --apply, because the server would load it twice.
#
# Environment (see .env.example):
#   SERVER_DIR        required: instance data directory (contains plugins/)
#   PLUGIN_MANIFEST   default <repo>/plugins/plugins.list; colon-separated for more
#   PLUGINS_DIR_NAME  default plugins
#   ARTIFACTS_DIR     default <repo>/artifacts
#   STRICT            1 to fail when an entry is skipped
#   CONTAINER         default minecraft
#   DATA_DEST         default /data
#   STATE_DIR         default /srv/minecraft/.reset-state (shared lifecycle lock)
#   STALE_BACKUP_DIR  default <STATE_DIR>/plugin-backups
#   MOVE_UNMANAGED    1 to move jars that no manifest names (default 0)
#   MCSM_WEB_CONTAINER, MCSM_CONFIG, MCSM_NODE_ID, MCSM_INSTANCE_UUID
#                     needed by --apply when the server is running
#   SHUTDOWN_TIMEOUT, READINESS_TIMEOUT, RCON_TIMEOUT, RCON_KILL_AFTER
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
SERVER_DIR="${SERVER_DIR:-}"
PLUGIN_MANIFEST="${PLUGIN_MANIFEST:-$ROOT/plugins/plugins.list}"
PLUGINS_DIR_NAME="${PLUGINS_DIR_NAME:-plugins}"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-$ROOT/artifacts}"
STRICT="${STRICT:-0}"
CONTAINER="${CONTAINER:-minecraft}"
DATA_DEST="${DATA_DEST:-/data}"
STATE_DIR="${STATE_DIR:-/srv/minecraft/.reset-state}"
STALE_BACKUP_DIR="${STALE_BACKUP_DIR:-$STATE_DIR/plugin-backups}"
MOVE_UNMANAGED="${MOVE_UNMANAGED:-0}"
MCSM_WEB_CONTAINER="${MCSM_WEB_CONTAINER:-mcsm-web}"
MCSM_CONFIG="${MCSM_CONFIG:-/opt/mcsmanager/web/data/RemoteServiceConfig}"
MCSM_NODE_ID="${MCSM_NODE_ID:-}"
MCSM_INSTANCE_UUID="${MCSM_INSTANCE_UUID:-}"
SHUTDOWN_TIMEOUT="${SHUTDOWN_TIMEOUT:-150}"
READINESS_TIMEOUT="${READINESS_TIMEOUT:-150}"
RCON_TIMEOUT="${RCON_TIMEOUT:-20}"
RCON_KILL_AFTER="${RCON_KILL_AFTER:-2}"

die() { printf 'install-plugins: %s\n' "$*" >&2 || true; exit 2; }
log() { printf 'install-plugins: %s\n' "$*" || true; }

case "${1:-}" in
  '') mode=dry-run ;;
  --check) mode=check ;;
  --apply) mode=apply ;;
  *) die "unknown argument: $1 (use --check, --apply, or no argument for a dry run)" ;;
esac
(( $# <= 1 )) || die 'too many arguments'
for n in SHUTDOWN_TIMEOUT READINESS_TIMEOUT RCON_TIMEOUT RCON_KILL_AFTER; do
  [[ "${!n}" =~ ^[0-9]+$ ]] || die "$n must be a whole number of seconds"
done

[[ -n "$SERVER_DIR" && "$SERVER_DIR" != / && ! -L "$SERVER_DIR" && -d "$SERVER_DIR" ]] \
  || die 'SERVER_DIR must be an existing real instance directory'
server_dir="$(realpath -e -- "$SERVER_DIR")"
[[ "$PLUGINS_DIR_NAME" =~ ^[A-Za-z0-9._-]+$ && "$PLUGINS_DIR_NAME" != .* ]] \
  || die 'PLUGINS_DIR_NAME must be a simple directory name'
plugins_dir="$server_dir/$PLUGINS_DIR_NAME"
[[ ! -L "$plugins_dir" ]] || die "$PLUGINS_DIR_NAME must not be a symlink"
[[ ! -e "$plugins_dir" || -d "$plugins_dir" ]] || die "$PLUGINS_DIR_NAME must be a directory"
command -v sha256sum >/dev/null || die 'sha256sum is required'

# --- Manifests -----------------------------------------------------------------
names=(); versions=(); urls=(); shas=(); jars=(); skipped=0
declare -A seen_name=() seen_jar=()
IFS=':' read -r -a manifests <<< "$PLUGIN_MANIFEST"
for manifest in "${manifests[@]}"; do
  [[ -f "$manifest" && ! -L "$manifest" && -r "$manifest" ]] || die "manifest not found: $manifest"
  # Read fields explicitly; never eval manifest content.
  while IFS='|' read -r name source version url sha jar || [[ -n "$name" ]]; do
    [[ -z "${name//[[:space:]]/}" || "$name" == \#* ]] && continue
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || die "unsafe plugin name in $manifest: $name"
    version="${version//[[:space:]]/}"; url="${url//[[:space:]]/}"
    sha="${sha//[[:space:]]/}"; jar="${jar//[[:space:]]/}"
    jar="${jar:-$name.jar}"
    [[ "$jar" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*\.jar$ ]] || die "unsafe jar file name for $name: $jar"
    if [[ ! "$sha" =~ ^[0-9a-f]{64}$ ]]; then
      log "skip $name ($version): source=$source; pin its SHA-256 first"
      skipped=$((skipped + 1))
      continue
    fi
    if [[ "$url" == *.jar && "$url" != https://* && "$url" != http://localhost* ]]; then
      die "artifact URL of $name is not https"
    fi
    if [[ -n "${seen_name[$name]:-}" ]]; then
      [[ "${seen_name[$name]}" == "$sha $jar" ]] || die "conflicting entries for $name"
      continue
    fi
    [[ -z "${seen_jar[$jar]:-}" ]] || die "two entries use the jar name $jar"
    seen_name[$name]="$sha $jar"; seen_jar[$jar]=1
    names+=("$name"); versions+=("$version"); urls+=("$url"); shas+=("$sha"); jars+=("$jar")
  done < "$manifest"
done
(( ${#names[@]} > 0 )) || die 'no pinned entries in the manifest; nothing to check or install'
(( skipped == 0 )) || [[ "$STRICT" != 1 ]] || die "STRICT=1 and $skipped manifest entries were skipped"

# --- Compare -------------------------------------------------------------------
installed_sha() {
  local file="$plugins_dir/$1"
  [[ -f "$file" && ! -L "$file" ]] || return 0
  sha256sum "$file" | cut -d' ' -f1 || die "cannot read $1"
}
changed=(); stale=(); unmanaged=()
for i in "${!names[@]}"; do
  actual="$(installed_sha "${jars[$i]}")"
  if [[ "$actual" == "${shas[$i]}" ]]; then
    status=match
  else
    status=mismatch; [[ -n "$actual" ]] || status=missing
    changed+=("$i")
  fi
  printf '%-8s %-28s %s\n' "$status" "${names[$i]}" "${jars[$i]}"
done
if [[ -d "$plugins_dir" ]]; then
  while IFS= read -r file; do
    base="${file##*/}"
    [[ -z "${seen_jar[$base]:-}" ]] || continue
    unmanaged+=("$base")
    printf '%-8s %-28s %s\n' unmanaged - "$base"
  done < <(find "$plugins_dir" -maxdepth 1 -type f -name '*.jar' | sort)
fi
if [[ "$MOVE_UNMANAGED" == 1 ]]; then
  if (( skipped == 0 )); then
    stale=("${unmanaged[@]}")
  else
    log "keeping unmanaged jars: $skipped manifest entries are not pinned yet"
  fi
fi
duplicates=()
for base in "${unmanaged[@]}"; do
  [[ " ${stale[*]} " != *" $base "* ]] || continue
  for name in "${!seen_name[@]}"; do
    [[ "${base,,}" != "${name,,}"[-_.]* ]] || duplicates+=("$base")
  done
done
(( ${#duplicates[@]} == 0 )) || log "possible duplicate of a pinned plugin: ${duplicates[*]}"

if [[ "$mode" == check ]]; then
  # With unpinned entries, an unlisted jar may belong to one of them.
  (( ${#changed[@]} == 0 && (skipped > 0 || ${#unmanaged[@]} == 0) )) || exit 1
  exit 0
fi
if [[ "$mode" == dry-run ]]; then
  log 'plan (dry run; nothing changed):'
  for i in "${changed[@]}"; do printf '  install %s -> %s/%s\n' "${names[$i]}" "$PLUGINS_DIR_NAME" "${jars[$i]}"; done
  for base in "${stale[@]}"; do printf '  move    %s/%s -> %s/\n' "$PLUGINS_DIR_NAME" "$base" "$STALE_BACKUP_DIR"; done
  (( ${#changed[@]} + ${#stale[@]} > 0 )) || printf '  nothing to do\n'
  exit 0
fi

# --- Apply ---------------------------------------------------------------------
if (( ${#changed[@]} + ${#stale[@]} == 0 )); then
  log 'nothing to do'
  exit 0
fi
(( ${#duplicates[@]} == 0 )) || die 'remove the duplicate jars first, or set MOVE_UNMANAGED=1 with every entry pinned'
for i in "${changed[@]}"; do
  [[ ! -L "$plugins_dir/${jars[$i]}" ]] || die "refusing to replace symlinked ${jars[$i]}"
  [[ ! -e "$plugins_dir/${jars[$i]}" || -f "$plugins_dir/${jars[$i]}" ]] || die "${jars[$i]} is not a regular file"
done
[[ ! -e "$plugins_dir" || -w "$plugins_dir" ]] || die "$PLUGINS_DIR_NAME is not writable"
[[ ! -L "$STALE_BACKUP_DIR" ]] || die 'STALE_BACKUP_DIR must not be a symlink'

stage="$(mktemp -d "${TMPDIR:-/tmp}/install-plugins.XXXXXX")"
wait_pid=''; saved=''; live=0; stop_sent=0; stopped=0; swapping=0; added=(); moved=()

reopen() {
  docker exec -i "$MCSM_WEB_CONTAINER" node - "$MCSM_CONFIG/$MCSM_NODE_ID.json" "$MCSM_INSTANCE_UUID" \
    < "$SCRIPT_DIR/mcsm-start.js"
}
is_running() {
  local list
  list="$(docker ps --format '{{.Names}}')" || return 0
  grep -Fqx -- "$CONTAINER" <<< "$list"
}
# Runs on every exit: undo a half-done swap, and never leave a stopped server down.
cleanup() {
  local status=$? base file start broken=0
  trap '' INT TERM HUP PIPE  # a second interrupt must not cut the recovery short
  set +e
  [[ -z "$wait_pid" ]] || kill "$wait_pid" 2>/dev/null
  if (( swapping )); then
    log 'the install failed; putting the old jars back'
    for base in "${added[@]}"; do rm -f -- "$plugins_dir/$base" || broken=1; done
    for base in "${moved[@]}"; do mv -f -- "$saved/$base" "$plugins_dir/$base" || broken=1; done
    for file in "$saved"/*.jar; do
      [[ ! -f "$file" ]] || install -m 0644 -- "$file" "$plugins_dir/${file##*/}" || broken=1
    done
  fi
  # Interrupted after "stop" was sent: let the server finish stopping, then reopen.
  if (( stop_sent && ! stopped )); then
    start=$SECONDS
    while is_running && (( SECONDS - start < SHUTDOWN_TIMEOUT )); do sleep 1; done
    if is_running; then
      log "$CONTAINER is still running; check it in the panel"
    else
      stopped=1
    fi
  fi
  if (( broken )); then
    log "could not restore every jar, so the instance stays stopped; the old jars are in $saved"
  elif (( stopped )); then
    reopen || log 'could not reopen the instance; start it from the panel'
  fi
  rm -rf -- "$stage"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP
trap '' PIPE

# Verify every jar before anything is stopped.
for i in "${changed[@]}"; do
  dest="$stage/${jars[$i]}"
  if [[ "${urls[$i]}" == *.jar ]]; then
    if command -v curl >/dev/null; then
      curl -fsSL --retry 3 -o "$dest" "${urls[$i]}" || die "download failed for ${names[$i]}"
    else
      wget -q -O "$dest" "${urls[$i]}" || die "download failed for ${names[$i]}"
    fi
  else
    for file in "$ARTIFACTS_DIR"/*.jar; do
      [[ -f "$file" && "$(sha256sum "$file" | cut -d' ' -f1)" == "${shas[$i]}" ]] || continue
      cp -- "$file" "$dest"
      break
    done
    [[ -f "$dest" ]] || die "no artifact for ${names[$i]} in $ARTIFACTS_DIR; build it with automation/build-*.sh first"
  fi
  actual="$(sha256sum "$dest" | cut -d' ' -f1)"
  [[ "$actual" == "${shas[$i]}" ]] || die "SHA-256 mismatch for ${names[$i]} (expected ${shas[$i]}, got $actual)"
  [[ "$(head -c 2 "$dest")" == PK ]] || die "${names[$i]} is not a Java archive"
done

# The lifecycle lock shared with the backup, reset and season-end scripts.
[[ ! -L "$STATE_DIR" ]] || die 'STATE_DIR must not be a symlink'
mkdir -p -- "$STATE_DIR"
[[ ! -L "$STATE_DIR/lifecycle.lock" ]] || die 'lock file must not be a symlink'
exec 9>>"$STATE_DIR/lifecycle.lock"
flock -n 9 || die 'a backup, reset or install is already running'

command -v docker >/dev/null || die 'Docker CLI is unavailable'
rcon() { timeout --kill-after="${RCON_KILL_AFTER}s" "${RCON_TIMEOUT}s" docker exec "$CONTAINER" rcon-cli "$1"; }
running="$(docker ps --format '{{.Names}}')" || die 'could not list running containers'
if grep -Fqx -- "$CONTAINER" <<< "$running"; then
  live=1
else
  # A wrong CONTAINER name must not lead to swapping jars under a running server.
  for other in $running; do
    mounts="$(docker inspect --format '{{range .Mounts}}{{println .Source}}{{end}}' "$other")" \
      || die "could not inspect $other"
    ! grep -Fqx -- "$server_dir" <<< "$mounts" \
      || die "container $other is running from SERVER_DIR; set CONTAINER to it"
  done
fi

require_empty() {
  local list
  list="$(rcon minecraft:list)" || die 'could not ask for the player count over RCON'
  [[ "$list" =~ There\ are\ ([0-9]+)\ of\ a\ max ]] || die 'RCON list reply was not understood'
  [[ "${BASH_REMATCH[1]}" == 0 ]] || die "${BASH_REMATCH[1]} player(s) online; not replacing jars"
}

if (( live )); then
  mounts="$(docker inspect --format '{{range .Mounts}}{{println .Source .Destination}}{{end}}' "$CONTAINER")" \
    || die "could not inspect $CONTAINER"
  grep -Fqx -- "$server_dir $DATA_DEST" <<< "$mounts" || die "$CONTAINER does not mount SERVER_DIR at $DATA_DEST"
  policy="$(docker inspect --format '{{.HostConfig.RestartPolicy.Name}}' "$CONTAINER")" \
    || die "could not inspect $CONTAINER"
  [[ -z "$policy" || "$policy" == no ]] \
    || die "$CONTAINER has restart policy '$policy' and would restart mid-swap; run: docker update --restart=no $CONTAINER"
  # Check the panel settings now, so a stopped server can always be reopened.
  [[ "$MCSM_NODE_ID" =~ ^[A-Fa-f0-9]{1,64}$ ]] || die 'MCSM_NODE_ID must be set to the panel node id'
  [[ "$MCSM_INSTANCE_UUID" =~ ^[a-f0-9]{32}$ ]] || die 'MCSM_INSTANCE_UUID must be a 32-character hex instance id'
  [[ "$MCSM_WEB_CONTAINER" =~ ^[A-Za-z0-9_.-]+$ ]] || die 'MCSM_WEB_CONTAINER is invalid'
  docker exec "$MCSM_WEB_CONTAINER" test -r "$MCSM_CONFIG/$MCSM_NODE_ID.json" \
    || die 'the panel node settings are not readable in MCSM_WEB_CONTAINER'
  require_empty
  log 'taking a backup'
  BACKUP_LOCK_HELD=1 SERVER_DIR="$server_dir" STATE_DIR="$STATE_DIR" CONTAINER="$CONTAINER" DATA_DEST="$DATA_DEST" \
    bash "$SCRIPT_DIR/backup.sh" >/dev/null || die 'backup failed; no jars were changed'
  require_empty  # someone may have joined during the backup
  log "stopping $CONTAINER"
  docker wait "$CONTAINER" >"$stage/exit-code" 2>/dev/null &
  wait_pid=$!
  rcon 'save-all flush' >/dev/null || die 'RCON save-all failed; no jars were changed'
  stop_sent=1
  rcon stop >/dev/null || die 'RCON stop failed; no jars were changed'
  start=$SECONDS
  while kill -0 "$wait_pid" 2>/dev/null && (( SECONDS - start < SHUTDOWN_TIMEOUT )); do sleep 1; done
  ! kill -0 "$wait_pid" 2>/dev/null || die "server did not stop in ${SHUTDOWN_TIMEOUT}s; no jars were changed"
  wait "$wait_pid" || die 'docker wait failed; no jars were changed'
  wait_pid=''
  stopped=1
  [[ "$(cat "$stage/exit-code")" == 0 ]] || die 'server did not stop cleanly; no jars were changed'
  running="$(docker ps --format '{{.Names}}')" || die 'could not list running containers'
  if grep -Fqx -- "$CONTAINER" <<< "$running"; then
    stopped=0; stop_sent=0
    die "$CONTAINER is running again; no jars were changed"
  fi
fi

(umask 022; mkdir -p -- "$plugins_dir")
mkdir -p -- "$STALE_BACKUP_DIR"
saved="$(mktemp -d "$STALE_BACKUP_DIR/$(date +%Y%m%d-%H%M%S).XXXXXX")"
for i in "${changed[@]}"; do
  if [[ -f "$plugins_dir/${jars[$i]}" ]]; then
    cp -- "$plugins_dir/${jars[$i]}" "$saved/${jars[$i]}"
  else
    added+=("${jars[$i]}")
  fi
done
swapping=1
for i in "${changed[@]}"; do
  # The jar must stay readable for the server user.
  install -m 0644 -- "$stage/${jars[$i]}" "$plugins_dir/${jars[$i]}"
  log "installed $PLUGINS_DIR_NAME/${jars[$i]} (${names[$i]} ${versions[$i]})"
done
for base in "${stale[@]}"; do
  mv -- "$plugins_dir/$base" "$saved/$base"
  moved+=("$base")
  log "moved $PLUGINS_DIR_NAME/$base to $saved/"
done
swapping=0
log "previous jars are in $saved"

if (( ! live )); then
  log 'done; the server was not running, start it from the panel'
  exit 0
fi
log 'reopening the instance'
# Cleared only after a confirmed reopen, so an interrupt here is retried on exit.
reopen || { stopped=0; stop_sent=0; die 'MCSManager did not confirm the start; start the instance from the panel'; }
stopped=0; stop_sent=0
start=$SECONDS
until rcon minecraft:list >/dev/null 2>&1; do
  (( SECONDS - start < READINESS_TIMEOUT )) || die "server not ready over RCON in ${READINESS_TIMEOUT}s"
  sleep 5
done
log 'done'
