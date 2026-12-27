#!/usr/bin/env bash
# Isolated backup/restore mocks. Does not contact a Docker daemon.
set -euo pipefail
root="$(cd -- "$(dirname -- "$0")/.." && pwd)"; tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/server/world/dimensions/minecraft/overworld/region" "$tmp/server/world/dimensions/minecraft/the_nether/region" "$tmp/server/world/dimensions/minecraft/the_end/region" "$tmp/state" "$tmp/backups"
mkdir -p "$tmp/server/plugins/AwepeepsBlueMapCompass" "$tmp/server/plugins/AwepeepsSpawnKit" "$tmp/server/plugins/BlueMap" "$tmp/server/data"
mkdir -p "$tmp/server/plugins/Essentials/userdata" "$tmp/server/plugins/Essentials/kits"
mkdir -p "$tmp/server/plugins/Geyser-Spigot/nethernet"
mkdir -p "$tmp/server/plugins/BlueMapOfflinePlayerMarkers"
mkdir -p "$tmp/server/config" "$tmp/server/plugins/floodgate" "$tmp/server/plugins/LuckPerms"
mkdir -p "$tmp/server/plugins/Geyser-Spigot/extensions/mcxboxbroadcast" "$tmp/server/plugins/CoreProtect"
printf 'banner-markers: []\n' > "$tmp/server/plugins/AwepeepsBlueMapCompass/banner-markers.yml"
printf 'issued: true\n' > "$tmp/server/plugins/AwepeepsSpawnKit/issued-kits.yml"
printf 'nickname-prefix: ~\n' > "$tmp/server/plugins/Essentials/config.yml"
printf 'nickname: Sample\n' > "$tmp/server/plugins/Essentials/userdata/sample.yml"
printf 'sample kit data\n' > "$tmp/server/plugins/Essentials/kits/example.yml"
printf 'bedrock:\n  port: 19132\n' > "$tmp/server/plugins/Geyser-Spigot/config.yml"
printf 'operator-key\n' > "$tmp/server/plugins/Geyser-Spigot/nethernet/identity.pem"
printf 'ExpireTimeInHours: 0\n' > "$tmp/server/plugins/BlueMapOfflinePlayerMarkers/config.yml"
printf '{"derived-cache":true}\n' > "$tmp/server/plugins/BlueMapOfflinePlayerMarkers/cachedPlayerNames.json"
printf '{"maps":{"world":{"updateEnabled":false}}}\n' > "$tmp/server/data/pluginState.json"
printf '{"render-cache":true}\n' > "$tmp/server/data/tasks.dat"
printf '[]\n' > "$tmp/server/whitelist.json"
printf '[]\n' > "$tmp/server/ops.json"
printf '[]\n' > "$tmp/server/banned-players.json"
printf '[]\n' > "$tmp/server/banned-ips.json"
for policy in bukkit.yml spigot.yml commands.yml config/paper-global.yml config/paper-world-defaults.yml; do
  printf 'policy: {}\n' > "$tmp/server/$policy"
done
printf 'floodgate: {}\n' > "$tmp/server/plugins/floodgate/config.yml"
printf 'floodgate-identity-key-fixture' > "$tmp/server/plugins/floodgate/key.pem"
printf 'storage-method: h2\n' > "$tmp/server/plugins/LuckPerms/config.yml"
printf '{}\n' > "$tmp/server/plugins/LuckPerms/contexts.json"
printf 'h2-mvstore-fixture\n' > "$tmp/server/plugins/LuckPerms/luckperms-h2-v2.mv.db"
printf 'database-type: sqlite\n' > "$tmp/server/plugins/CoreProtect/config.yml"
printf 'broadcast: {}\n' > "$tmp/server/plugins/Geyser-Spigot/extensions/mcxboxbroadcast/config.yml"
printf '{"derived-cache":true}\n' > "$tmp/server/plugins/Geyser-Spigot/extensions/mcxboxbroadcast/cache.json"
python3 - "$tmp/server/plugins/CoreProtect/database.db" <<'PYCOREPROTECT'
import sqlite3
import sys

connection = sqlite3.connect(sys.argv[1])
connection.execute("CREATE TABLE co_blocks (row INTEGER PRIMARY KEY, user INTEGER, time INTEGER)")
connection.executemany("INSERT INTO co_blocks VALUES (?, ?, ?)", [(1, 1, 1), (2, 2, 2)])
connection.commit()
PYCOREPROTECT
python3 - "$tmp/server/plugins/Geyser-Spigot/extensions/mcxboxbroadcast/player_history.db" <<'PYFIXTURE'
import sqlite3
import sys

connection = sqlite3.connect(sys.argv[1])
connection.execute("CREATE TABLE history (name TEXT PRIMARY KEY, seen INTEGER NOT NULL)")
connection.executemany("INSERT INTO history VALUES (?, ?)", [("sample", 1), ("second", 2)])
connection.commit()
connection.close()
PYFIXTURE
mkdir -p "$tmp/server/secrets"
printf 'sentinel-not-a-secret\n' > "$tmp/server/secrets/unselected-secret"
echo level-name=world > "$tmp/server/server.properties"; echo level > "$tmp/server/world/level.dat"; echo region > "$tmp/server/world/dimensions/minecraft/overworld/region/r.0.0.mca"; echo region > "$tmp/server/world/dimensions/minecraft/the_nether/region/r.0.0.mca"; echo region > "$tmp/server/world/dimensions/minecraft/the_end/region/r.0.0.mca"
cat > "$tmp/bin/docker" <<'SH'
#!/bin/bash
echo "$*" >> "$CALLS"
if [[ "$1 $2" == 'inspect --format' ]]; then
 case "$3" in *Mounts*) echo "bind $SERVER_DIR /data";; *Running*) echo true;; *Image*) echo sha256:mock;; esac; exit 0
fi
if [[ "$1 $2 $3" == 'exec minecraft rcon-cli' ]]; then
 [[ "${FAIL_RCON:-}" != "$4" ]] || exit 1
 [[ "$4" != save-off ]] || touch "$SAVE_OFF"
 [[ "$4" != save-on ]] || { [[ "${FAIL_RCON:-}" != save-on ]] && touch "$SAVE_ON"; }
fi
SH
chmod +x "$tmp/bin/docker"
export PATH="$tmp/bin:$PATH" SERVER_DIR="$tmp/server" CONTAINER=minecraft BACKUP_ROOT="$tmp/backups" STATE_DIR="$tmp/state" CALLS="$tmp/calls" SAVE_OFF="$tmp/off" SAVE_ON="$tmp/on" SAVE_ON_RETRY_DELAY=0
# Archive names have one-second resolution: wait only while this second is taken.
run() { while compgen -G "$BACKUP_ROOT/*/world-$(TZ="${BACKUP_TIMEZONE:-UTC}" date +%Y%m%d-%H%M%S).tar.gz" >/dev/null; do sleep 0.05; done; rm -f "$SAVE_OFF" "$SAVE_ON"; : > "$CALLS"; env "$@" bash "$root/automation/backup.sh" >/dev/null || { cat "$tmp/error" 2>/dev/null; return 1; } }
export root tmp
export -f run
check() { name="$1"; shift; if "$@"; then echo "ok - $name"; else echo "not ok - $name"; exit 1; fi; }
check successful_archive run
archive=("$BACKUP_ROOT"/daily/world-*.tar.gz); [[ -f "${archive[0]}" && -f "$SAVE_ON" && "$(stat -c %a "${archive[0]}")" == 600 ]] || exit 1
export ARCHIVE="${archive[0]}"
check nested_dimensions_and_verify bash -c 'tar -tzf "$ARCHIVE" | grep -q world/dimensions/minecraft/the_end/region/ && bash "$root/automation/backup-verify.sh" "$ARCHIVE" >/dev/null'
check compass_plugin_data_included bash -c 'tar -tzf "$ARCHIVE" | grep -q plugins/AwepeepsBlueMapCompass/banner-markers.yml'
check spawn_kit_state_included bash -c 'tar -tzf "$ARCHIVE" | grep -q plugins/AwepeepsSpawnKit/issued-kits.yml'
check essentials_config_included bash -c 'tar -tzf "$ARCHIVE" | grep -q plugins/Essentials/config.yml'
check essentials_userdata_included bash -c 'tar -tzf "$ARCHIVE" | grep -q plugins/Essentials/userdata/sample.yml'
check essentials_unselected_data_excluded bash -c '! tar -tzf "$ARCHIVE" | grep -q plugins/Essentials/kits/'
check geyser_config_included bash -c 'tar -tzf "$ARCHIVE" | grep -q plugins/Geyser-Spigot/config.yml'
check geyser_identity_included bash -c 'tar -tzf "$ARCHIVE" | grep -q plugins/Geyser-Spigot/nethernet/identity.pem'
check offline_marker_config_included bash -c 'tar -tzf "$ARCHIVE" | grep -qx plugins/BlueMapOfflinePlayerMarkers/config.yml'
check offline_marker_name_cache_excluded bash -c '! tar -tzf "$ARCHIVE" | grep -q plugins/BlueMapOfflinePlayerMarkers/cachedPlayerNames.json'
check coreprotect_config_included bash -c 'tar -tzf "$ARCHIVE" | grep -qx plugins/CoreProtect/config.yml'
check coreprotect_database_included bash -c 'tar -tzf "$ARCHIVE" | grep -qx plugins/CoreProtect/database.db'
check coreprotect_snapshot_method bash -c 'tar -xzf "$ARCHIVE" -O backup-metadata.txt | grep -qx "coreprotect_snapshot=sqlite-backup"'
check coreprotect_database_snapshot bash -c 'mkdir -p "$tmp/cp" && tar -xzf "$ARCHIVE" -C "$tmp/cp" plugins/CoreProtect/database.db && python3 -c "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print(c.execute(\"select count(*) from co_blocks\").fetchone()[0])" "$tmp/cp/plugins/CoreProtect/database.db" | grep -qx 2'
check bluemap_freeze_state_included bash -c 'tar -tzf "$ARCHIVE" | grep -qx data/pluginState.json && mkdir -p "$tmp/frozen-state" && tar -xzf "$ARCHIVE" -C "$tmp/frozen-state" data/pluginState.json && cmp -s "$SERVER_DIR/data/pluginState.json" "$tmp/frozen-state/data/pluginState.json"'
check bluemap_other_runtime_data_excluded bash -c '! tar -tzf "$ARCHIVE" | grep -qx data/tasks.dat'
check bluemap_state_symlink_rejected bash -c 'mv "$SERVER_DIR/data/pluginState.json" "$tmp/plugin-state"; ln -s "$tmp/plugin-state" "$SERVER_DIR/data/pluginState.json"; ! run && ! grep -q "exec minecraft" "$CALLS"; rc=$?; rm -f "$SERVER_DIR/data/pluginState.json"; mv "$tmp/plugin-state" "$SERVER_DIR/data/pluginState.json"; exit "$rc"'
check bluemap_missing_state_keeps_primary_backup bash -c 'mv "$SERVER_DIR/data/pluginState.json" "$tmp/plugin-state"; rc=1; if run; then latest=$(ls -t "$BACKUP_ROOT"/daily/world-*.tar.gz | head -n1); [[ -f "$latest" ]] && ! tar -tzf "$latest" | grep -qx data/pluginState.json && rc=0; fi; mv "$tmp/plugin-state" "$SERVER_DIR/data/pluginState.json"; exit "$rc"'
archive=("$BACKUP_ROOT"/daily/world-*.tar.gz); ARCHIVE="${archive[0]}"; export ARCHIVE
check secrets_directory_excluded bash -c '! tar -tzf "$ARCHIVE" | grep -q "^secrets/"'
check auth_state_included bash -c 'for f in whitelist.json ops.json banned-players.json banned-ips.json; do tar -tzf "$ARCHIVE" | grep -qx "$f" || exit 1; done'
check paper_policy_included bash -c 'for f in bukkit.yml spigot.yml commands.yml config/paper-global.yml config/paper-world-defaults.yml; do tar -tzf "$ARCHIVE" | grep -qx "$f" || exit 1; done'
check floodgate_identity_included bash -c 'mkdir -p "$tmp/floodgate" && tar -xzf "$ARCHIVE" -C "$tmp/floodgate" plugins/floodgate/key.pem plugins/floodgate/config.yml && cmp -s "$SERVER_DIR/plugins/floodgate/key.pem" "$tmp/floodgate/plugins/floodgate/key.pem"'
check luckperms_state_included bash -c 'tar -tzf "$ARCHIVE" | grep -qx plugins/LuckPerms/config.yml && tar -tzf "$ARCHIVE" | grep -qx plugins/LuckPerms/contexts.json && tar -tzf "$ARCHIVE" | grep -qx plugins/LuckPerms/luckperms-h2-v2.mv.db'
check luckperms_database_snapshot_matches_source bash -c 'mkdir -p "$tmp/lp" && tar -xzf "$ARCHIVE" -C "$tmp/lp" plugins/LuckPerms/luckperms-h2-v2.mv.db && cmp -s "$SERVER_DIR/plugins/LuckPerms/luckperms-h2-v2.mv.db" "$tmp/lp/plugins/LuckPerms/luckperms-h2-v2.mv.db"'
check mcxbox_config_included bash -c 'tar -tzf "$ARCHIVE" | grep -qx plugins/Geyser-Spigot/extensions/mcxboxbroadcast/config.yml'
check mcxbox_history_db_is_a_consistent_copy bash -c 'mkdir -p "$tmp/mcxbox" && tar -xzf "$ARCHIVE" -C "$tmp/mcxbox" plugins/Geyser-Spigot/extensions/mcxboxbroadcast/player_history.db && python3 - "$tmp/mcxbox/plugins/Geyser-Spigot/extensions/mcxboxbroadcast/player_history.db" <<"PY"
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
assert c.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
assert c.execute("SELECT count(*) FROM history").fetchone()[0] == 2
PY'
check mcxbox_derived_cache_excluded bash -c '! tar -tzf "$ARCHIVE" | grep -q "mcxboxbroadcast/cache.json"'
check required_members_declared bash -c 'mkdir -p "$tmp/meta" && tar -xzf "$ARCHIVE" -C "$tmp/meta" backup-metadata.txt && grep -q "^required_members=.*whitelist.json.*ops.json.*banned-players.json.*banned-ips.json" "$tmp/meta/backup-metadata.txt" && grep -q "luckperms_db=stable-copy" "$tmp/meta/backup-metadata.txt" && grep -q "mcxbox_history_db=sqlite-backup" "$tmp/meta/backup-metadata.txt" && grep -q "luckperms_db=plugins/LuckPerms/luckperms-h2-v2.mv.db" "$tmp/meta/backup-metadata.txt"'
check extension_state_is_gitignored bash -c 'git -C "$root" check-ignore --no-index -q plugins/Geyser-Spigot/extensions/mcxboxbroadcast/cache.json'
check retention_deduplicates_same_day bash -c 'stamp=$(basename "$ARCHIVE" .tar.gz); day=${stamp#world-}; day=${day%-*}; cp "$ARCHIVE" "$BACKUP_ROOT/daily/world-${day}-000001.tar.gz"; sleep 1; run && [[ $(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l) == 1 ]]'
archive=("$BACKUP_ROOT"/daily/world-*.tar.gz); ARCHIVE="${archive[0]}"; export ARCHIVE
check save_off_failure_attempts_restore bash -c '! run FAIL_RCON=save-off && [[ -f "$SAVE_ON" ]] && [[ ! -e "$STATE_DIR/backup-save-off.flag" ]]'
check save_on_cleanup_failure_fails_backup bash -c '! run FAIL_RCON=save-on && [[ ! -f "$SAVE_ON" ]]'
check save_on_failure_keeps_saveoff_marker bash -c '! run FAIL_RCON=save-on && [[ -f "$STATE_DIR/backup-save-off.flag" ]]'
# A run killed between save-off and save-on leaves the marker behind. The next
# run must restore saving before it touches Docker or the archive directories.
check stale_saveoff_marker_restores_saving_first bash -c ': > "$STATE_DIR/backup-save-off.flag"; run && [[ ! -e "$STATE_DIR/backup-save-off.flag" ]] && [[ $(grep -n "rcon-cli save-on" "$CALLS" | head -1 | cut -d: -f1) -lt $(grep -n "rcon-cli save-off" "$CALLS" | head -1 | cut -d: -f1) ]]'
check missing_auth_state_refuses_before_rcon bash -c 'mv "$SERVER_DIR/whitelist.json" "$tmp/whitelist.json"; : > "$CALLS"; ! run && ! grep -q "exec minecraft" "$CALLS"; rc=$?; mv "$tmp/whitelist.json" "$SERVER_DIR/whitelist.json"; exit "$rc"'
check empty_floodgate_key_refused bash -c 'cp "$SERVER_DIR/plugins/floodgate/key.pem" "$tmp/key.pem.backup"; : > "$SERVER_DIR/plugins/floodgate/key.pem"; : > "$CALLS"; ! run && ! grep -q "exec minecraft" "$CALLS"; rc=$?; cp "$tmp/key.pem.backup" "$SERVER_DIR/plugins/floodgate/key.pem"; exit "$rc"'
check missing_luckperms_database_refused bash -c 'mv "$SERVER_DIR/plugins/LuckPerms/luckperms-h2-v2.mv.db" "$tmp/lp.db"; : > "$CALLS"; ! run && ! grep -q "exec minecraft" "$CALLS"; rc=$?; mv "$tmp/lp.db" "$SERVER_DIR/plugins/LuckPerms/luckperms-h2-v2.mv.db"; exit "$rc"'
check corrupted_sqlite_aborts_without_publishing bash -c 'db="$SERVER_DIR/plugins/Geyser-Spigot/extensions/mcxboxbroadcast/player_history.db"; cp "$db" "$tmp/history.db"; printf "SQLite format 3\000broken" > "$db"; before=$(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l); ! run && [[ $(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l) == "$before" ]] && [[ -f "$SAVE_ON" ]] && [[ ! -e "$STATE_DIR/backup-save-off.flag" ]] && ! compgen -G "$BACKUP_ROOT/.backup-stage.*"; rc=$?; cp "$tmp/history.db" "$db"; exit "$rc"'
check partial_archive_failure_save_on bash -c 'mkdir -p "$tmp/bin"; printf "#!/bin/sh\\nexit 1\\n" > "$tmp/bin/tar"; chmod +x "$tmp/bin/tar"; ! run && [[ -f "$SAVE_ON" ]] && ! compgen -G "$BACKUP_ROOT/daily/.world-*.partial.*"; rm "$tmp/bin/tar"'
check symlink_world_rejected bash -c 'mv "$SERVER_DIR/world" "$tmp/world-real"; ln -s "$tmp/world-real" "$SERVER_DIR/world"; ! run && ! grep -q "exec minecraft" "$CALLS"; rm "$SERVER_DIR/world"; mv "$tmp/world-real" "$SERVER_DIR/world"'
check spawn_kit_symlink_rejected bash -c 'rm -rf "$SERVER_DIR/plugins/AwepeepsSpawnKit"; ln -s "$tmp/outside" "$SERVER_DIR/plugins/AwepeepsSpawnKit"; ! run && ! grep -q "exec minecraft" "$CALLS"; rm "$SERVER_DIR/plugins/AwepeepsSpawnKit"'
check essentials_userdata_symlink_rejected bash -c 'rm -rf "$SERVER_DIR/plugins/Essentials/userdata"; ln -s "$tmp/outside" "$SERVER_DIR/plugins/Essentials/userdata"; ! run && ! grep -q "exec minecraft" "$CALLS"; rm "$SERVER_DIR/plugins/Essentials/userdata"; mkdir "$SERVER_DIR/plugins/Essentials/userdata"'
check geyser_nethernet_symlink_rejected bash -c 'rm -rf "$SERVER_DIR/plugins/Geyser-Spigot/nethernet"; ln -s "$tmp/outside" "$SERVER_DIR/plugins/Geyser-Spigot/nethernet"; ! run && ! grep -q "exec minecraft" "$CALLS"; rm "$SERVER_DIR/plugins/Geyser-Spigot/nethernet"; mkdir "$SERVER_DIR/plugins/Geyser-Spigot/nethernet"'
check geyser_nethernet_absent_fresh_install bash -c 'rm -rf "$SERVER_DIR/plugins/Geyser-Spigot/nethernet"; rc=1; if run; then a=("$BACKUP_ROOT"/daily/world-*.tar.gz); bash "$root/automation/backup-verify.sh" "${a[0]}" >/dev/null && ! tar -tzf "${a[0]}" | grep -q plugins/Geyser-Spigot/nethernet/ && rc=0; fi; mkdir -p "$SERVER_DIR/plugins/Geyser-Spigot/nethernet"; exit $rc'
check offline_marker_config_symlink_rejected bash -c 'rm "$SERVER_DIR/plugins/BlueMapOfflinePlayerMarkers/config.yml"; ln -s "$tmp/outside" "$SERVER_DIR/plugins/BlueMapOfflinePlayerMarkers/config.yml"; ! run && ! grep -q "exec minecraft" "$CALLS"; rm "$SERVER_DIR/plugins/BlueMapOfflinePlayerMarkers/config.yml"; printf "ExpireTimeInHours: 0\\n" > "$SERVER_DIR/plugins/BlueMapOfflinePlayerMarkers/config.yml"'
archive=("$BACKUP_ROOT"/daily/world-*.tar.gz); ARCHIVE="${archive[0]}"; export ARCHIVE
check malformed_retention_rejected bash -c '! run KEEP_DAILY=1x'
check verify_traversal_rejected bash -c 'python3 - "$ARCHIVE" "$tmp/bad.tar.gz" <<"PY"
import sys,tarfile
with tarfile.open(sys.argv[2],"w:gz") as t:
 import io
 b=b"x"; i=tarfile.TarInfo("../escape"); i.size=len(b); t.addfile(i,io.BytesIO(b))
PY
! bash "$root/automation/backup-verify.sh" "$tmp/bad.tar.gz" >/dev/null 2>&1'
check verify_missing_world_rejected bash -c 'python3 - "$ARCHIVE" "$tmp/no-world.tar.gz" <<"PY"
import sys,tarfile
with tarfile.open(sys.argv[1],"r:gz") as src, tarfile.open(sys.argv[2],"w:gz") as dst:
 for m in src:
  if m.name != "world/level.dat": dst.addfile(m,src.extractfile(m) if m.isfile() else None)
PY
! bash "$root/automation/backup-verify.sh" "$tmp/no-world.tar.gz" >/dev/null 2>&1'
check verify_rejects_missing_declared_member bash -c 'python3 - "$ARCHIVE" "$tmp/no-ops.tar.gz" <<"PY"
import sys,tarfile
with tarfile.open(sys.argv[1],"r:gz") as src, tarfile.open(sys.argv[2],"w:gz") as dst:
 for m in src:
  if m.name == "ops.json": continue
  dst.addfile(m,src.extractfile(m) if m.isfile() else None)
PY
! bash "$root/automation/backup-verify.sh" "$tmp/no-ops.tar.gz" >/dev/null 2>&1'
check verify_rejects_undeclared_path bash -c 'python3 - "$ARCHIVE" "$tmp/stray.tar.gz" <<"PY"
import io,sys,tarfile
with tarfile.open(sys.argv[1],"r:gz") as src, tarfile.open(sys.argv[2],"w:gz") as dst:
 for m in src: dst.addfile(m,src.extractfile(m) if m.isfile() else None)
 b=b"stray"; i=tarfile.TarInfo("plugins/LuckPerms/libs/extra.jar"); i.size=len(b); dst.addfile(i,io.BytesIO(b))
PY
! bash "$root/automation/backup-verify.sh" "$tmp/stray.tar.gz" >/dev/null 2>&1'
for dimension in overworld the_nether the_end; do
 check "verify_missing_${dimension}_rejected" env MISSING_DIM="$dimension" bash -c 'python3 - "$ARCHIVE" "$tmp/no-$MISSING_DIM.tar.gz" "$MISSING_DIM" <<"PY"
import sys,tarfile
missing="world/dimensions/minecraft/"+sys.argv[3]
with tarfile.open(sys.argv[1],"r:gz") as src, tarfile.open(sys.argv[2],"w:gz") as dst:
 for m in src:
  if not m.name.startswith(missing+"/"): dst.addfile(m,src.extractfile(m) if m.isfile() else None)
PY
! bash "$root/automation/backup-verify.sh" "$tmp/no-$MISSING_DIM.tar.gz" >/dev/null 2>&1'
done
check backup_lock_hardlink_refused_without_truncation bash -c 'printf sentinel > "$STATE_DIR/lifecycle.lock"; ln "$STATE_DIR/lifecycle.lock" "$tmp/lock-alias"; ! run && [[ $(cat "$tmp/lock-alias") == sentinel ]] && ! grep -q "exec minecraft" "$CALLS"; rm -f "$STATE_DIR/lifecycle.lock" "$tmp/lock-alias"'
check daily_retention_keeps_seven_distinct_dates bash -c 'for d in 20260101 20260102 20260103 20260104 20260105 20260106 20260107 20260108 20260109; do cp "$ARCHIVE" "$BACKUP_ROOT/daily/world-$d-120000.tar.gz"; done; run && [[ $(find "$BACKUP_ROOT/daily" -maxdepth 1 -type f -name "world-*.tar.gz" | wc -l) == 7 ]]'
archive=("$BACKUP_ROOT"/daily/world-*.tar.gz); ARCHIVE="${archive[0]}"; export ARCHIVE
check weekly_retention_keeps_four_distinct_weeks bash -c '[[ $(TZ=UTC date +%u) == 7 ]] || exit 0; for d in 20260830 20260906 20260913 20260920 20260927 20261004; do cp "$ARCHIVE" "$BACKUP_ROOT/weekly/world-$d-120000.tar.gz"; done; run && [[ $(find "$BACKUP_ROOT/weekly" -maxdepth 1 -type f -name "world-*.tar.gz" | wc -l) == 4 ]]'

check luckperms_quoted_storage_accepted bash -c 'cp -- "$SERVER_DIR/plugins/LuckPerms/config.yml" "$tmp/lp-config"; printf "storage-method: \"h2\" # quoted value\n" > "$SERVER_DIR/plugins/LuckPerms/config.yml"; status=1; if run 2>/dev/null; then latest=$(ls -t "$BACKUP_ROOT"/daily/world-*.tar.gz | head -n1); tar -tzf "$latest" | grep -qx plugins/LuckPerms/luckperms-h2-v2.mv.db && status=0; fi; cp -- "$tmp/lp-config" "$SERVER_DIR/plugins/LuckPerms/config.yml"; exit "$status"'
check luckperms_single_quoted_storage_accepted bash -c 'cp -- "$SERVER_DIR/plugins/LuckPerms/config.yml" "$tmp/lp-config"; printf "storage-method: '"'"'h2'"'"' # quoted value\n" > "$SERVER_DIR/plugins/LuckPerms/config.yml"; status=1; if run 2>/dev/null; then latest=$(ls -t "$BACKUP_ROOT"/daily/world-*.tar.gz | head -n1); tar -tzf "$latest" | grep -qx plugins/LuckPerms/luckperms-h2-v2.mv.db && status=0; fi; cp -- "$tmp/lp-config" "$SERVER_DIR/plugins/LuckPerms/config.yml"; exit "$status"'
check luckperms_missing_storage_refused bash -c 'cp -- "$SERVER_DIR/plugins/LuckPerms/config.yml" "$tmp/lp-config"; printf "storage-method:\n" > "$SERVER_DIR/plugins/LuckPerms/config.yml"; before=$(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l); : > "$CALLS"; status=1; if ! run 2>/dev/null && [[ $(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l) == "$before" ]] && ! grep -q "exec minecraft" "$CALLS"; then status=0; fi; cp -- "$tmp/lp-config" "$SERVER_DIR/plugins/LuckPerms/config.yml"; exit "$status"'
check coreprotect_duckdb_refused bash -c '
  before=$(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l); : > "$CALLS"
  sed -i "s/^database-type: sqlite/database-type: duckdb/" "$SERVER_DIR/plugins/CoreProtect/config.yml"
  status=1
  if ! run 2>/dev/null && [[ $(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l) == "$before" ]] && [[ $(grep -c "exec minecraft" "$CALLS") == 0 ]]; then status=0; fi
  sed -i "s/^database-type: duckdb/database-type: sqlite/" "$SERVER_DIR/plugins/CoreProtect/config.yml"
  exit "$status"'
check coreprotect_quoted_engine_accepted bash -c '
  cp "$SERVER_DIR/plugins/CoreProtect/config.yml" "$tmp/cp-config-backup"
  sed -i "s/^database-type: sqlite/database-type: \"sqlite\"  # pinned/" "$SERVER_DIR/plugins/CoreProtect/config.yml"
  status=1; run 2>/dev/null && status=0
  cp "$tmp/cp-config-backup" "$SERVER_DIR/plugins/CoreProtect/config.yml"
  exit "$status"'
check coreprotect_missing_database_refused bash -c '
  before=$(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l); : > "$CALLS"
  mv "$SERVER_DIR/plugins/CoreProtect/database.db" "$tmp/coreprotect-db-away"
  status=1
  if ! run 2>/dev/null && [[ $(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l) == "$before" ]] && [[ $(grep -c "exec minecraft" "$CALLS") == 0 ]]; then status=0; fi
  mv "$tmp/coreprotect-db-away" "$SERVER_DIR/plugins/CoreProtect/database.db"
  exit "$status"'
check luckperms_unknown_storage_refused bash -c 'cp -- "$SERVER_DIR/plugins/LuckPerms/config.yml" "$tmp/lp-config"; printf "storage-method: mysql\n" > "$SERVER_DIR/plugins/LuckPerms/config.yml"; before=$(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l); : > "$CALLS"; status=1; if ! run 2>/dev/null && [[ $(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l) == "$before" ]] && ! grep -q "exec minecraft" "$CALLS"; then status=0; fi; cp -- "$tmp/lp-config" "$SERVER_DIR/plugins/LuckPerms/config.yml"; exit "$status"'
check luckperms_unreadable_config_refused bash -c '[[ $(id -u) -ne 0 ]] || exit 0; cp -- "$SERVER_DIR/plugins/LuckPerms/config.yml" "$tmp/lp-config"; chmod 000 "$SERVER_DIR/plugins/LuckPerms/config.yml"; before=$(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l); : > "$CALLS"; status=1; if ! run 2>/dev/null && [[ $(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l) == "$before" ]] && ! grep -q "exec minecraft" "$CALLS"; then status=0; fi; chmod 644 "$SERVER_DIR/plugins/LuckPerms/config.yml"; cp -- "$tmp/lp-config" "$SERVER_DIR/plugins/LuckPerms/config.yml"; exit "$status"'

check snapshot_timeout_bounds_refused bash -c ': > "$CALLS"; status=1; if ! run SNAPSHOT_TIMEOUT=0 2>/dev/null && ! run SNAPSHOT_TIMEOUT=901 2>/dev/null && ! run SNAPSHOT_TIMEOUT=x 2>/dev/null && ! grep -q "exec minecraft" "$CALLS"; then status=0; fi; exit "$status"'
check snapshot_deadline_aborts_without_publishing bash -c 'mkdir -p "$tmp/slow-bin"; printf "#!/bin/sh\nsleep 30\n" > "$tmp/slow-bin/python3"; chmod +x "$tmp/slow-bin/python3"; before=$(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l); rm -f "$SAVE_ON" "$SAVE_OFF"; : > "$CALLS"; started=$(date +%s); PATH="$tmp/slow-bin:$PATH" run SNAPSHOT_TIMEOUT=1 2>/dev/null; rc=$?; elapsed=$(( $(date +%s) - started )); status=1; if [[ $rc -ne 0 && $elapsed -le 10 && -f "$SAVE_ON" && ! -e "$STATE_DIR/backup-save-off.flag" && $(find "$BACKUP_ROOT/daily" -maxdepth 1 -name "world-*.tar.gz" | wc -l) == "$before" ]]; then status=0; fi; rm -rf "$tmp/slow-bin"; exit "$status"'
check cleanup_failure_still_restores_saving bash -c 'mkdir -p "$tmp/bad-rm" "$tmp/bad-tar"; cat > "$tmp/bad-rm/rm" <<"EOS"
#!/bin/bash
for a in "$@"; do case "$a" in */.backup-stage.*) exit 1;; esac; done
exec /bin/rm "$@"
EOS
cat > "$tmp/bad-tar/tar" <<"EOS"
#!/bin/bash
case " $* " in *" -czf "*) exit 1;; esac
exec /usr/bin/tar "$@"
EOS
chmod +x "$tmp/bad-rm/rm" "$tmp/bad-tar/tar"; rm -f "$SAVE_ON" "$SAVE_OFF"; : > "$CALLS"; PATH="$tmp/bad-rm:$tmp/bad-tar:$PATH" bash "$root/automation/backup.sh" >/dev/null 2>&1; rc=$?; status=1; if [[ $rc -ne 0 && -f "$SAVE_ON" && ! -e "$STATE_DIR/backup-save-off.flag" ]]; then status=0; fi; rm -rf "$tmp/bad-rm" "$tmp/bad-tar"; exit "$status"'
check scheduled_inactive_phase_noops bash -c ': > "$CALLS"; RESET_UNTIL=2000-01-01 BACKUP_PHASE=test bash "$root/automation/backup-scheduled.sh" >/dev/null && [[ ! -s "$CALLS" ]]; : > "$CALLS"; RESET_UNTIL=9999-01-01 BACKUP_PHASE=live bash "$root/automation/backup-scheduled.sh" >/dev/null && [[ ! -s "$CALLS" ]]'
check scheduled_active_phase_runs_backup bash -c 'sleep 1; : > "$CALLS"; RESET_UNTIL=9999-01-01 BACKUP_PHASE=test bash "$root/automation/backup-scheduled.sh" >/dev/null && grep -q "exec minecraft rcon-cli save-off" "$CALLS"'
check metadata_marks_snapshot_unverified bash -c 'status=1; if run 2>/dev/null; then latest=$(ls -t "$BACKUP_ROOT"/daily/world-*.tar.gz | head -n1); mkdir -p "$tmp/meta-check"; tar -xzf "$latest" -C "$tmp/meta-check" backup-metadata.txt; grep -qx "snapshot_verified=no" "$tmp/meta-check/backup-metadata.txt" && status=0; fi; exit "$status"'
check floodgate_key_recorded_in_metadata bash -c 'run && latest=$(ls -t "$BACKUP_ROOT"/daily/world-*.tar.gz | head -n 1) && tar -xzOf "$latest" backup-metadata.txt | grep -qx floodgate_key=plugins/floodgate/key.pem'
check geyser_unselected_data_excluded bash -c 'mkdir -p "$SERVER_DIR/plugins/Geyser-Spigot/logs"; printf log > "$SERVER_DIR/plugins/Geyser-Spigot/logs/geyser.log"; run && latest=$(ls -t "$BACKUP_ROOT"/daily/world-*.tar.gz | head -n 1) && ! tar -tzf "$latest" | grep -q Geyser-Spigot/logs'
check entry_covering_live_database_refused bash -c ': > "$CALLS"; ! run PLUGIN_DATA_DIRS=plugins/LuckPerms 2>/dev/null && ! grep -q "rcon-cli save-off" "$CALLS"'
check data_directory_outside_plugins_verifies bash -c 'mkdir -p "$SERVER_DIR/datapacks"; printf pack > "$SERVER_DIR/datapacks/pack.mcmeta"; run PLUGIN_DATA_DIRS=datapacks && latest=$(ls -t "$BACKUP_ROOT"/daily/world-*.tar.gz | head -n 1) && tar -tzf "$latest" | grep -q datapacks/pack.mcmeta'
check luckperms_sqlite_database_included bash -c 'lp="$SERVER_DIR/plugins/LuckPerms"; mv "$lp" "$tmp/lp-h2"; mkdir -p "$lp"; printf "storage-method: sqlite\n" > "$lp/config.yml"; python3 -c "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute(\"create table t(x)\"); c.commit()" "$lp/luckperms-sqlite.db"; status=1; if run; then latest=$(ls -t "$BACKUP_ROOT"/daily/world-*.tar.gz | head -n 1); tar -tzf "$latest" | grep -q plugins/LuckPerms/luckperms-sqlite.db && status=0; fi; rm -rf "$lp"; mv "$tmp/lp-h2" "$lp"; exit $status'
check server_without_optional_plugins_backs_up bash -c 'mv "$SERVER_DIR/plugins" "$tmp/plugins-full"; status=1; if run; then latest=$(ls -t "$BACKUP_ROOT"/daily/world-*.tar.gz | head -n 1); bash "$root/automation/backup-verify.sh" "$latest" >/dev/null && status=0; fi; mv "$tmp/plugins-full" "$SERVER_DIR/plugins"; exit $status'
