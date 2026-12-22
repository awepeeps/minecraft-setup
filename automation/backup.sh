#!/usr/bin/env bash
# Portable, live-safe Minecraft backup. Run on the host that runs the server
# container, as the user that owns the instance data directory.
#
# Reads its configuration from the environment (see .env.example). Every value
# has a safe default except SERVER_DIR, which must point at the real instance
# data directory used as the container's /data bind-mount source.
set -euo pipefail
umask 077

CONTAINER="${CONTAINER:-minecraft}"
SERVER_DIR="${SERVER_DIR:-}"
DATA_DEST="${DATA_DEST:-/data}"
BACKUP_ROOT="${BACKUP_ROOT:-/srv/minecraft/backups}"
STATE_DIR="${STATE_DIR:-/srv/minecraft/.reset-state}"
BACKUP_TIMEZONE="${BACKUP_TIMEZONE:-UTC}"
KEEP_DAILY="${KEEP_DAILY:-7}"
KEEP_WEEKLY="${KEEP_WEEKLY:-4}"
RCON_TIMEOUT="${RCON_TIMEOUT:-20}"
RCON_KILL_AFTER="${RCON_KILL_AFTER:-2}"
SAVE_ON_RETRY_DELAY="${SAVE_ON_RETRY_DELAY:-2}"
SNAPSHOT_TIMEOUT="${SNAPSHOT_TIMEOUT:-120}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# Exact paths that must never be used as SERVER_DIR or BACKUP_ROOT.
PROTECTED_PATHS="${PROTECTED_PATHS:-/ /home /root /srv /mnt /opt /usr /var /etc}"
# Plugin data directories included in the archive when present (relative to SERVER_DIR).
PLUGIN_DATA_DIRS="${PLUGIN_DATA_DIRS:-plugins/AwepeepsBlueMapCompass plugins/AwepeepsSpawnKit}"
# Narrow plugin paths included in addition to those directories (relative to SERVER_DIR).
# Essentials includes its config and per-player userdata only (which may include
# balances and locations), not kits, logs, or other plugin files. Geyser includes
# its config and nethernet/ (the NetherNet identity.pem operator key) only.
PLUGIN_DATA_PATHS="${PLUGIN_DATA_PATHS:-plugins/Essentials/config.yml plugins/Essentials/userdata plugins/Geyser-Spigot/config.yml plugins/Geyser-Spigot/nethernet plugins/BlueMapOfflinePlayerMarkers/config.yml}"

die() { echo "backup: $*" >&2; exit 2; }
log() { printf '%s %s\n' "$(TZ="$BACKUP_TIMEZONE" date '+%Y-%m-%d %H:%M:%S %Z')" "$*"; }
path_is_protected() {
  local probe="$1" parent
  for parent in $PROTECTED_PATHS; do [[ "$probe" == "$parent" ]] && return 0; done
  return 1
}
for n in KEEP_DAILY KEEP_WEEKLY RCON_TIMEOUT RCON_KILL_AFTER SNAPSHOT_TIMEOUT; do v="${!n}"; [[ "$v" =~ ^[0-9]{1,4}$ ]] || die "$n must be a bounded non-negative integer"; done
(( KEEP_DAILY > 0 && KEEP_DAILY <= 365 && KEEP_WEEKLY > 0 && KEEP_WEEKLY <= 104 && RCON_TIMEOUT > 0 && RCON_KILL_AFTER <= 60 && SNAPSHOT_TIMEOUT > 0 && SNAPSHOT_TIMEOUT <= 900 )) || die 'retention or timeout is outside safe bounds'
[[ "$SAVE_ON_RETRY_DELAY" =~ ^[0-9]$ ]] || die 'SAVE_ON_RETRY_DELAY must be a single digit between 0 and 9'
[[ -n "$SERVER_DIR" && "$SERVER_DIR" != / && ! -L "$SERVER_DIR" && -d "$SERVER_DIR" ]] || die 'SERVER_DIR must be an existing real instance directory'
server_dir="$(realpath -e -- "$SERVER_DIR")"
path_is_protected "$server_dir" && die 'SERVER_DIR resolves to a protected parent'
[[ -f "$server_dir/server.properties" && ! -L "$server_dir/server.properties" ]] || die 'server.properties must be a regular file'
[[ ! -L "$BACKUP_ROOT" ]] || die 'BACKUP_ROOT cannot be a symlink'
backup_root="$(realpath -m -- "$BACKUP_ROOT")"
path_is_protected "$backup_root" && die 'BACKUP_ROOT resolves to a protected parent'
[[ "$backup_root" != "$server_dir" && "$backup_root" != "$server_dir"/* && "$server_dir" != "$backup_root"/* ]] || die 'BACKUP_ROOT and SERVER_DIR must be separate trees'
BACKUP_ROOT="$backup_root"
[[ "$DATA_DEST" == /* && "$DATA_DEST" != / && "$CONTAINER" != -* ]] || die 'invalid DATA_DEST or CONTAINER'
[[ -d "$server_dir/world" && ! -L "$server_dir/world" && "$(realpath -e -- "$server_dir/world")" == "$server_dir/world" ]] || die 'world must be a real directory inside SERVER_DIR'
worlds=(world)
# Modern Paper stores dimensions beneath world/. Older layouts may use siblings.
for w in world_nether world_the_end; do
  [[ ! -L "$server_dir/$w" ]] || die "$w is a symlink"
  if [[ -e "$server_dir/$w" ]]; then
    [[ -d "$server_dir/$w" && "$(realpath -e -- "$server_dir/$w")" == "$server_dir/$w" ]] || die "$w is not contained in SERVER_DIR"
    worlds+=("$w")
  fi
done
[[ ! -L "$server_dir/plugins" ]] || die 'plugins directory is a symlink'
if [[ -e "$server_dir/plugins" ]]; then [[ -d "$server_dir/plugins" && "$(realpath -e -- "$server_dir/plugins")" == "$server_dir/plugins" ]] || die 'plugins resolves outside SERVER_DIR'; fi
plugin_data=()
for rel in $PLUGIN_DATA_DIRS; do
  target="$server_dir/$rel"
  [[ "$rel" != /* && "$rel" != *..* ]] || die "PLUGIN_DATA_DIRS entries must be relative paths inside SERVER_DIR: $rel"
  [[ ! -L "$target" ]] || die "plugin data directory is a symlink: $rel"
  if [[ -e "$target" ]]; then
    [[ -d "$target" && "$(realpath -e -- "$target")" == "$target" ]] || die "plugin data directory must be contained in SERVER_DIR: $rel"
    plugin_data+=("$rel")
  fi
done
for rel in $PLUGIN_DATA_PATHS; do
  target="$server_dir/$rel"
  [[ "$rel" != /* && "$rel" != *..* ]] || die "PLUGIN_DATA_PATHS entries must be relative paths inside SERVER_DIR: $rel"
  [[ ! -L "$target" ]] || die "plugin data path is a symlink: $rel"
  if [[ -e "$target" ]]; then
    [[ ( -d "$target" || -f "$target" ) && "$(realpath -e -- "$target")" == "$target" ]] || die "plugin data path must be a contained regular file or directory: $rel"
    plugin_data+=("$rel")
  fi
done
# If BlueMap is configured with core.data set to "data", preserve only its native
# pluginState.json so a verified restore retains frozen-map state; never archive
# the rest of core.data or any rendered terrain tiles.
bluemap_state_dir="$server_dir/data"
bluemap_plugin_state="$bluemap_state_dir/pluginState.json"
[[ ! -L "$bluemap_state_dir" ]] || die 'BlueMap state directory cannot be a symlink'
if [[ -e "$bluemap_state_dir" ]]; then
  [[ -d "$bluemap_state_dir" && "$(realpath -e -- "$bluemap_state_dir")" == "$bluemap_state_dir" ]] \
    || die 'BlueMap state directory must be a real directory inside SERVER_DIR'
fi
[[ ! -L "$bluemap_plugin_state" ]] || die 'BlueMap plugin state cannot be a symlink'
if [[ -e "$bluemap_plugin_state" ]]; then
  [[ -f "$bluemap_plugin_state" && "$(realpath -e -- "$bluemap_plugin_state")" == "$bluemap_plugin_state" ]] \
    || die 'BlueMap plugin state must be a regular file inside SERVER_DIR'
fi
if [[ -d "$server_dir/plugins/BlueMap" && ! -f "$bluemap_plugin_state" ]]; then
  printf '%s backup: WARNING: BlueMap freeze state is missing; continuing the primary world backup\n' \
    "$(TZ="$BACKUP_TIMEZONE" date '+%Y-%m-%d %H:%M:%S %Z')" >&2
fi

# Irreplaceable authentication, permission and server-policy state. Paper
# regenerates none of it: losing these files loses operator access, the player
# allow-list, Bedrock identity continuity or hand-tuned Paper policy. Each is a
# required member, not an optional extra, so a silent omission fails the backup.
auth_state_files=(whitelist.json ops.json banned-players.json banned-ips.json)
paper_policy_files=(bukkit.yml spigot.yml commands.yml config/paper-global.yml config/paper-world-defaults.yml)
require_state_file() {
  local rel="$1" label="$2"
  [[ ! -L "$server_dir/$rel" ]] || die "$label must not be a symlink: $rel"
  [[ -f "$server_dir/$rel" ]] || die "$label is missing: $rel"
  [[ "$(realpath -e -- "$server_dir/$rel")" == "$server_dir/$rel" ]] || die "$label resolves outside SERVER_DIR: $rel"
}
for rel in "${auth_state_files[@]}"; do require_state_file "$rel" 'authentication state file'; done
for rel in "${paper_policy_files[@]}"; do require_state_file "$rel" 'Paper policy file'; done

# Floodgate's identity key is the Bedrock/Xbox identity root. It cannot be
# regenerated without re-linking every Bedrock player, so a Floodgate install
# without a non-empty key is an error rather than a skipped optional file.
floodgate_config=''; floodgate_pem=''
floodgate_dir="$server_dir/plugins/floodgate"
[[ ! -L "$floodgate_dir" ]] || die 'Floodgate data directory must not be a symlink'
if [[ -e "$floodgate_dir" ]]; then
  [[ -d "$floodgate_dir" && "$(realpath -e -- "$floodgate_dir")" == "$floodgate_dir" ]] \
    || die 'Floodgate data directory must be a real directory inside SERVER_DIR'
  require_state_file plugins/floodgate/config.yml 'Floodgate config'
  require_state_file plugins/floodgate/key.pem 'Floodgate identity key'
  [[ -s "$server_dir/plugins/floodgate/key.pem" ]] || die 'Floodgate identity key is empty'
  floodgate_config=plugins/floodgate/config.yml
  floodgate_pem=plugins/floodgate/key.pem
fi

# CoreProtect's change log is the only copy of block and container history. It is
# archived as a consistent SQLite snapshot, never a raw copy, so the plugin must
# run its SQLite engine; DuckDB cannot be snapshotted safely while the server is
# up. Fail closed when the engine is anything else, so the log cannot be skipped
# silently.
coreprotect_config=''; coreprotect_db=''; coreprotect_engine=''
coreprotect_dir="$server_dir/plugins/CoreProtect"
[[ ! -L "$coreprotect_dir" ]] || die 'CoreProtect data directory must not be a symlink'
if [[ -e "$coreprotect_dir" ]]; then
  [[ -d "$coreprotect_dir" && "$(realpath -e -- "$coreprotect_dir")" == "$coreprotect_dir" ]] \
    || die 'CoreProtect data directory must be a real directory inside SERVER_DIR'
  require_state_file plugins/CoreProtect/config.yml 'CoreProtect config'
  coreprotect_config=plugins/CoreProtect/config.yml
  coreprotect_engine="$(sed -n 's/^database-type:[[:space:]]*//p' "$coreprotect_dir/config.yml" | head -n 1 | tr -d '\r')"
  # The apply tool keeps a trailing comment when it rewrites a pinned line, and a
  # hand edit may quote the value; both still mean sqlite.
  coreprotect_engine="${coreprotect_engine%%#*}"
  coreprotect_engine="${coreprotect_engine#"${coreprotect_engine%%[![:space:]]*}"}"
  coreprotect_engine="${coreprotect_engine%"${coreprotect_engine##*[![:space:]]}"}"
  coreprotect_engine="${coreprotect_engine#\"}"
  coreprotect_engine="${coreprotect_engine%\"}"
  coreprotect_engine="${coreprotect_engine#\'}"
  coreprotect_engine="${coreprotect_engine%\'}"
  [[ "$coreprotect_engine" == sqlite ]] \
    || die "CoreProtect database-type is '${coreprotect_engine:-unset}'; pin it to sqlite so the log can be snapshotted"
  require_state_file plugins/CoreProtect/database.db 'CoreProtect database'
  coreprotect_db=plugins/CoreProtect/database.db
fi
# LuckPerms stores groups, tracks and per-player permissions in a live database.
# Read-only copies of an open database can be torn, so the database is staged by
# snapshot-live-state.py; only the small configuration files are read directly.
lp_config=''; lp_contexts=''; lp_db=''; lp_storage=''
luckperms_dir="$server_dir/plugins/LuckPerms"
[[ ! -L "$luckperms_dir" ]] || die 'LuckPerms data directory must not be a symlink'
if [[ -e "$luckperms_dir" ]]; then
  [[ -d "$luckperms_dir" && "$(realpath -e -- "$luckperms_dir")" == "$luckperms_dir" ]] \
    || die 'LuckPerms data directory must be a real directory inside SERVER_DIR'
  require_state_file plugins/LuckPerms/config.yml 'LuckPerms config'
  lp_config=plugins/LuckPerms/config.yml
  if [[ -e "$luckperms_dir/contexts.json" ]]; then
    require_state_file plugins/LuckPerms/contexts.json 'LuckPerms contexts'
    lp_contexts=plugins/LuckPerms/contexts.json
  fi
  lp_config_path="$server_dir/plugins/LuckPerms/config.yml"
  [[ -r "$lp_config_path" ]] \
    || die 'plugins/LuckPerms/config.yml is not readable; refusing to back up without the permission database'
  lp_storage="$(awk '$1 == "storage-method:" { print $2; exit }' "$lp_config_path")" \
    || die 'could not read storage-method from plugins/LuckPerms/config.yml'
  # A quoted or commented value is still the same YAML scalar. Anything that is
  # not exactly h2/sqlite after trimming is refused: treating an unparsed value
  # as "no database" would publish an archive without the permission state.
  lp_storage="${lp_storage%%#*}"
  lp_storage="${lp_storage#"${lp_storage%%[![:space:]]*}"}"
  lp_storage="${lp_storage%"${lp_storage##*[![:space:]]}"}"
  if [[ "$lp_storage" == \"*\" ]]; then
    ((${#lp_storage} >= 2)) || die 'unterminated quoted LuckPerms storage-method'
    lp_storage="${lp_storage:1:${#lp_storage}-2}"
  elif [[ "$lp_storage" == \'*\' ]]; then
    ((${#lp_storage} >= 2)) || die 'unterminated quoted LuckPerms storage-method'
    lp_storage="${lp_storage:1:${#lp_storage}-2}"
  fi
  case "$lp_storage" in
    h2) lp_pattern='luckperms*.mv.db' ;;
    sqlite) lp_pattern='luckperms*-sqlite.db' ;;
    '') die 'plugins/LuckPerms/config.yml has no readable storage-method; refusing to back up without the permission database' ;;
    *) die "unsupported LuckPerms storage-method '$lp_storage'; this backup can only stage local h2/sqlite databases" ;;
  esac
  lp_candidates=()
  while IFS= read -r candidate; do
    [[ -n "$candidate" ]] && lp_candidates+=("$candidate")
  done < <(compgen -G "$luckperms_dir/$lp_pattern" || true)
  ((${#lp_candidates[@]} == 1)) \
    || die "expected exactly one LuckPerms $lp_storage database inside plugins/LuckPerms, found ${#lp_candidates[@]}"
  lp_candidate="${lp_candidates[0]}"
  lp_name="$(basename -- "$lp_candidate")"
  [[ "$lp_name" =~ ^[A-Za-z0-9._-]+$ ]] || die 'LuckPerms database name is unsafe'
  [[ ! -L "$lp_candidate" && -f "$lp_candidate" && "$(realpath -e -- "$lp_candidate")" == "$lp_candidate" ]] \
    || die 'LuckPerms database must be a regular file inside plugins/LuckPerms'
  lp_db="plugins/LuckPerms/$lp_name"
fi

# Xbox/Microsoft broadcast tokens are authentication state: they cannot be
# re-created without re-authenticating the account. The extension's SQLite
# player history is snapshotted rather than copied raw.
mcxbox_config=''; mcxbox_db=''
mcxbox_dir="$server_dir/plugins/Geyser-Spigot/extensions/mcxboxbroadcast"
[[ ! -L "$mcxbox_dir" ]] || die 'MCXboxBroadcast extension directory must not be a symlink'
if [[ -e "$mcxbox_dir" ]]; then
  [[ -d "$mcxbox_dir" && "$(realpath -e -- "$mcxbox_dir")" == "$mcxbox_dir" ]] \
    || die 'MCXboxBroadcast extension directory must be a real directory inside SERVER_DIR'
  if [[ -e "$mcxbox_dir/config.yml" ]]; then
    require_state_file plugins/Geyser-Spigot/extensions/mcxboxbroadcast/config.yml 'MCXboxBroadcast config'
    mcxbox_config=plugins/Geyser-Spigot/extensions/mcxboxbroadcast/config.yml
  fi
  if [[ -e "$mcxbox_dir/player_history.db" ]]; then
    require_state_file plugins/Geyser-Spigot/extensions/mcxboxbroadcast/player_history.db 'MCXboxBroadcast player history'
    mcxbox_db=plugins/Geyser-Spigot/extensions/mcxboxbroadcast/player_history.db
  fi
fi

[[ ! -L "$STATE_DIR" ]] || die 'STATE_DIR must not be a symlink'
mkdir -p -- "$STATE_DIR" "$BACKUP_ROOT/daily" "$BACKUP_ROOT/weekly"
[[ ! -L "$BACKUP_ROOT" && ! -L "$BACKUP_ROOT/daily" && ! -L "$BACKUP_ROOT/weekly" ]] || die 'backup directories cannot be symlinks'
chmod 700 "$BACKUP_ROOT" "$BACKUP_ROOT/daily" "$BACKUP_ROOT/weekly"
# A configured directory that contains a live database would archive the open file
# next to its consistent copy, and the archive would fail verification.
for rel in "${plugin_data[@]}"; do
  for live_db in "$lp_db" "$mcxbox_db" "$coreprotect_db"; do
    [[ -z "$live_db" || ( "$live_db" != "$rel" && "$live_db" != "${rel%/}"/* ) ]] \
      || die "plugin data entry '$rel' covers the live database $live_db; list narrower paths"
  done
done

[[ ! -L "$STATE_DIR/lifecycle.lock" ]] || die 'lifecycle lock cannot be a symlink'
if [[ "${BACKUP_LOCK_HELD:-0}" != 1 ]]; then
  lockfile="$STATE_DIR/lifecycle.lock"
  [[ ! -e "$lockfile" || ( -f "$lockfile" && ! -L "$lockfile" && "$(stat -c %h -- "$lockfile")" == 1 ) ]] || die 'lifecycle lock must be a single-link regular file'
  exec 9>>"$lockfile"
  [[ -f "$lockfile" && ! -L "$lockfile" && "$(stat -c %h -- "$lockfile")" == 1 ]] || die 'lifecycle lock changed or is hard-linked'
  flock -n 9 || die 'another lifecycle job (reset or backup) is running'
fi
mounts="$(docker inspect --format '{{range .Mounts}}{{println .Type .Source .Destination}}{{end}}' "$CONTAINER")" || die 'could not inspect container'
grep -Fqx -- "bind $server_dir $DATA_DEST" <<<"$mounts" || die 'container bind mount does not exactly match SERVER_DIR and DATA_DEST'
[[ "$(docker inspect --format '{{.State.Running}}' "$CONTAINER")" == true ]] || die 'container is not running'
command -v timeout >/dev/null || die 'GNU timeout is required'
command -v python3 >/dev/null || die 'python3 is required to snapshot live databases consistently'
mc() { timeout --signal=TERM --kill-after="${RCON_KILL_AFTER}s" "${RCON_TIMEOUT}s" docker exec "$CONTAINER" rcon-cli "$@"; }
save_off=false; partial=''; meta_dir=''; stage_dir=''; weekly_tmp=''
saveoff_marker="$STATE_DIR/backup-save-off.flag"
[[ ! -L "$saveoff_marker" ]] || die 'save-off marker must not be a symlink'
restore_save() {
  local rc=$? restored
  set +e
  trap - EXIT
  # Restore world saving before any cleanup. A failing rm must not abort this
  # trap and leave saving disabled. The retry budget below must stay inside the
  # service's TimeoutStopSec (docs/backups.md).
  if [[ "$save_off" == true ]]; then
    restored=false
    for _attempt in 1 2 3; do
      if mc save-on >/dev/null 2>&1; then restored=true; break; fi
      sleep "$SAVE_ON_RETRY_DELAY"
    done
    if [[ "$restored" == true ]]; then
      rm -f -- "$saveoff_marker"
      save_off=false
    else
      log 'ERROR: save-on cleanup failed after 3 attempts; world saving may still be disabled'
      log "ERROR: manual action required - $saveoff_marker is kept and the next backup restores save-on first"
      (( rc != 0 )) || rc=1
    fi
  fi
  [[ -z "$partial" ]] || rm -f -- "$partial"
  [[ -z "$meta_dir" ]] || rm -rf -- "$meta_dir"
  [[ -z "$stage_dir" ]] || rm -rf -- "$stage_dir"
  [[ -z "$weekly_tmp" ]] || rm -f -- "$weekly_tmp"
  exit "$rc"
}
trap restore_save EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
# A previous run killed between save-off and save-on leaves this marker. Never
# start another backup while world saving may still be off; repair it first.
if [[ -e "$saveoff_marker" ]]; then
  [[ -f "$saveoff_marker" && ! -L "$saveoff_marker" && "$(stat -c %h -- "$saveoff_marker")" == 1 ]] \
    || die 'save-off marker must be a single-link regular file'
  mc save-on >/dev/null 2>&1 \
    || die 'an earlier backup left world saving disabled and save-on failed; refusing to continue'
  rm -f -- "$saveoff_marker" || die 'could not clear the save-off marker'
  log 'restored world saving left disabled by an interrupted backup'
fi
mc 'say Private backup starting'
# The marker is written before save-off so a crash in that window is repaired by
# the next run rather than silently leaving the world unsaved.
( umask 077; : > "$saveoff_marker" ) || die 'could not create the save-off marker'
save_off=true
mc save-off
mc 'save-all flush'
stamp="$(TZ="$BACKUP_TIMEZONE" date +%Y%m%d-%H%M%S)"
daily="$BACKUP_ROOT/daily/world-$stamp.tar.gz"
[[ ! -e "$daily" && ! -L "$daily" ]] || die 'timestamp collision'
partial="$(mktemp "$BACKUP_ROOT/daily/.world-$stamp.partial.XXXXXX")"
stage_dir="$(mktemp -d "$BACKUP_ROOT/.backup-stage.XXXXXX")"
[[ ! -L "$stage_dir" && -d "$stage_dir" ]] || die 'staging directory is unsafe'
chmod 700 "$stage_dir"
staged=(); snapshot_meta=()
snapshot_live_file() {
  local rel="$1" kind="$2" dest result
  dest="$stage_dir/$rel"
  mkdir -p -- "$(dirname -- "$dest")" || die "could not create the staging directory for $rel"
  [[ ! -L "$dest" && ! -e "$dest" ]] || die "staged snapshot path is unsafe: $rel"
  # Bound the whole snapshot, not just each retry: the H2/SQLite helper must not
  # hold the save-off window open indefinitely. The helper enforces the same
  # deadline itself; timeout is the backstop for a wedged interpreter.
  result="$(timeout --signal=TERM --kill-after=5s "${SNAPSHOT_TIMEOUT}s" \
    python3 "$SCRIPT_DIR/snapshot-live-state.py" --src "$server_dir/$rel" --dst "$dest" \
      --deadline-seconds "$SNAPSHOT_TIMEOUT")" \
    || die "could not take a consistent snapshot of $rel within ${SNAPSHOT_TIMEOUT}s"
  [[ "$result" =~ ^method=(sqlite-backup|stable-copy)\ bytes=[1-9][0-9]*$ ]] \
    || die "snapshot helper returned unexpected metadata for $rel"
  snapshot_meta+=("$kind=${result#method=}")
  staged+=("$rel")
}
[[ -z "$lp_db" ]] || snapshot_live_file "$lp_db" luckperms_db
[[ -z "$mcxbox_db" ]] || snapshot_live_file "$mcxbox_db" mcxbox_history_db
[[ -z "$coreprotect_db" ]] || snapshot_live_file "$coreprotect_db" coreprotect_db
if [[ -n "$coreprotect_db" ]]; then
  printf '%s\n' "${snapshot_meta[@]}" | grep -q '^coreprotect_db=sqlite-backup' \
    || die 'CoreProtect database was not snapshotted with the SQLite backup API'
fi
items=("${worlds[@]}" server.properties "${auth_state_files[@]}" "${paper_policy_files[@]}")
[[ -z "$floodgate_config" ]] || items+=("$floodgate_config" "$floodgate_pem")
[[ -z "$lp_config" ]] || items+=("$lp_config")
[[ -z "$lp_contexts" ]] || items+=("$lp_contexts")
[[ -z "$mcxbox_config" ]] || items+=("$mcxbox_config")
[[ -z "$coreprotect_config" ]] || items+=("$coreprotect_config")
for rel in "${plugin_data[@]}"; do
  # Required state above already lists some of these files.
  [[ " ${items[*]} " == *" $rel "* ]] || items+=("$rel")
done
[[ ! -f "$bluemap_plugin_state" ]] || items+=(data/pluginState.json)
paper_jar=''
for candidate in "$server_dir"/paper-*.jar; do
  [[ -e "$candidate" ]] || continue
  [[ -f "$candidate" && ! -L "$candidate" && "$(basename -- "$candidate")" =~ ^paper-[A-Za-z0-9._-]+\.jar$ ]] || die 'unexpected or unsafe Paper jar in SERVER_DIR'
  [[ -z "$paper_jar" ]] || die 'multiple Paper jars found; cannot identify exact runtime'
  paper_jar="$(basename -- "$candidate")"
done
[[ -z "$paper_jar" ]] || items+=("$paper_jar")
image_id="$(docker inspect --format '{{.Image}}' "$CONTAINER")" || die 'could not inspect container image ID'
meta_dir="$(mktemp -d "$BACKUP_ROOT/.backup-meta.XXXXXX")"
paper_jar_sha='unknown'
[[ -z "$paper_jar" ]] || paper_jar_sha="$(sha256sum "$server_dir/$paper_jar" | cut -d' ' -f1)"
required_members=("${auth_state_files[@]}" "${paper_policy_files[@]}")
[[ -z "$floodgate_config" ]] || required_members+=("$floodgate_config" "$floodgate_pem")
[[ -z "$lp_config" ]] || required_members+=("$lp_config")
[[ -z "$lp_contexts" ]] || required_members+=("$lp_contexts")
[[ -z "$lp_db" ]] || required_members+=("$lp_db")
[[ -z "$mcxbox_config" ]] || required_members+=("$mcxbox_config")
[[ -z "$mcxbox_db" ]] || required_members+=("$mcxbox_db")
[[ -z "$coreprotect_config" ]] || required_members+=("$coreprotect_config")
[[ -z "$coreprotect_db" ]] || required_members+=("$coreprotect_db")
{
  printf 'container=%s\npaper_jar=%s\npaper_jar_sha256=%s\ndocker_image_id=%s\n' \
    "$CONTAINER" "${paper_jar:-unknown}" "$paper_jar_sha" "$image_id"
  printf 'required_members=%s\n' "$(IFS=,; printf '%s' "${required_members[*]}")"
  printf 'auth_state=%s\n' "$(IFS=,; printf '%s' "${auth_state_files[*]}")"
  printf 'paper_policy=%s\n' "$(IFS=,; printf '%s' "${paper_policy_files[*]}")"
  printf 'floodgate_key=%s\n' "${floodgate_pem:-absent}"
  printf 'luckperms_storage=%s\n' "${lp_storage:-absent}"
  printf 'luckperms_db=%s\n' "${lp_db:-none}"
  printf 'mcxbox_config=%s\n' "${mcxbox_config:-absent}"
  printf 'coreprotect_config=%s\n' "${coreprotect_config:-absent}"
  printf 'coreprotect_db=%s\n' "${coreprotect_db:-absent}"
  printf 'coreprotect_snapshot=%s\n' "$(printf '%s\n' "${snapshot_meta[@]}" | sed -n 's/^coreprotect_db=\([a-z-]*\).*/\1/p')"
  printf 'mcxbox_history_db=%s\n' "${mcxbox_db:-absent}"
  printf 'snapshots=%s\n' "$(IFS=,; printf '%s' "${snapshot_meta[*]}")"
  # A stable copy is not an H2-level consistency proof. Record that plainly so an
  # operator cannot read the archive as verified database state. Run
  # automation/verify-h2-snapshot.py on an extracted copy to test recoverability.
  printf 'snapshot_verified=no\n'
} > "$meta_dir/backup-metadata.txt"
chmod 600 "$meta_dir/backup-metadata.txt"
tar -C "$server_dir" -czf "$partial" "${items[@]}" -C "$stage_dir" "${staged[@]}" -C "$meta_dir" backup-metadata.txt
rm -rf -- "$meta_dir"; meta_dir=''
rm -rf -- "$stage_dir"; stage_dir=''
bash "$SCRIPT_DIR/backup-verify.sh" "$partial"
chmod 600 "$partial"
[[ ! -e "$daily" && ! -L "$daily" ]] || die 'final archive path appeared before publish'
ln -- "$partial" "$daily" || die 'could not atomically publish archive without overwrite'
rm -f -- "$partial"; partial=''
mc save-on || die 'save-on failed after the archive was written; the save-off marker is kept for the next run'
rm -f -- "$saveoff_marker" || die 'could not clear the save-off marker'
save_off=false
if [[ "$(TZ="$BACKUP_TIMEZONE" date +%u)" == 7 ]]; then
  weekly_final="$BACKUP_ROOT/weekly/world-$stamp.tar.gz"
  [[ ! -e "$weekly_final" && ! -L "$weekly_final" ]] || die 'weekly archive path already exists'
  weekly_tmp="$(mktemp "$BACKUP_ROOT/weekly/.world-$stamp.partial.XXXXXX")"
  cp -- "$daily" "$weekly_tmp" && chmod 600 "$weekly_tmp"
  [[ ! -e "$weekly_final" && ! -L "$weekly_final" ]] || die 'weekly archive path appeared before publish'
  ln -- "$weekly_tmp" "$weekly_final" || die 'could not atomically publish weekly archive without overwrite'
  rm -f -- "$weekly_tmp"
fi
rotate() {
  local dir="$1" keep="$2" mode="$3" file stamp key
  local -A seen=(); local -a remove=(); local count=0
  mapfile -t files < <(find "$dir" -maxdepth 1 -type f -regextype posix-extended -regex '.*/world-[0-9]{8}-[0-9]{6}\.tar\.gz' -printf '%f\n' | sort -r)
  for file in "${files[@]}"; do
    stamp="${file#world-}"; stamp="${stamp%.tar.gz}"
    if [[ "$mode" == daily ]]; then key="${stamp:0:8}"; else key="$(TZ="$BACKUP_TIMEZONE" date -d "${stamp:0:8} ${stamp:9:2}:${stamp:11:2}:00" +%G-%V)"; fi
    if [[ -n "${seen[$key]:-}" ]]; then remove+=("$file"); continue; fi
    seen[$key]=1; ((count+=1)); (( count > keep )) && remove+=("$file")
  done
  for file in "${remove[@]}"; do rm -f -- "$dir/$file"; done
}
rotate "$BACKUP_ROOT/daily" "$KEEP_DAILY" daily; rotate "$BACKUP_ROOT/weekly" "$KEEP_WEEKLY" weekly
log "backup complete: $daily"
