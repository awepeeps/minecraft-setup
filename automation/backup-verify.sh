#!/usr/bin/env bash
# Offline integrity, path-safety, and extraction verification for a backup
# archive. Never contacts a live server or the Docker daemon. An archive that does
# not declare its required members is only inspected with --allow-legacy, which
# never reports it as verified.
#
# Usage: backup-verify.sh [--allow-legacy] [archive.tar.gz]
# With no argument the newest archive under "$BACKUP_ROOT/daily" is used.
set -euo pipefail
umask 077
BACKUP_ROOT="${BACKUP_ROOT:-/srv/minecraft/backups}"
PLUGIN_DATA_DIRS="${PLUGIN_DATA_DIRS:-plugins/AwepeepsBlueMapCompass plugins/AwepeepsSpawnKit}"
PLUGIN_DATA_PATHS="${PLUGIN_DATA_PATHS:-plugins/Essentials/config.yml plugins/Essentials/userdata plugins/Geyser-Spigot/config.yml plugins/Geyser-Spigot/nethernet plugins/BlueMapOfflinePlayerMarkers/config.yml}"
archive=''; allow_legacy=0
for arg in "$@"; do
  case "$arg" in
    --allow-legacy) allow_legacy=1 ;;
    -*) echo "backup-verify: unknown option: $arg" >&2; exit 2 ;;
    *)
      [[ -z "$archive" ]] || { echo 'backup-verify: only one archive may be given' >&2; exit 2; }
      archive="$arg"
      ;;
  esac
done
export MC_VERIFY_ALLOW_LEGACY="$allow_legacy"
if [[ -z "$archive" ]]; then
  [[ ! -L "$BACKUP_ROOT/daily" ]] || { echo 'daily directory is a symlink' >&2; exit 2; }
  archive="$(find "$BACKUP_ROOT/daily" -maxdepth 1 -type f -regextype posix-extended -regex '.*/world-[0-9]{8}-[0-9]{6}\.tar\.gz' -printf '%f\n' | sort -r | head -n1)"
  [[ -n "$archive" ]] && archive="$BACKUP_ROOT/daily/$archive"
fi
[[ -f "$archive" && ! -L "$archive" ]] || { echo 'archive must be a regular, non-symlink file' >&2; exit 2; }
PLUGIN_DATA_DIRS="$PLUGIN_DATA_DIRS" PLUGIN_DATA_PATHS="$PLUGIN_DATA_PATHS" python3 - "$archive" <<'PY'
import json, os, pathlib, re, sys, tarfile, tempfile

archive = pathlib.Path(sys.argv[1])
allow_legacy = os.environ.get("MC_VERIFY_ALLOW_LEGACY") == "1"
AUTH_FILES = ("whitelist.json", "ops.json", "banned-players.json", "banned-ips.json")
PAPER_POLICY = ("bukkit.yml", "spigot.yml", "commands.yml",
                "config/paper-global.yml", "config/paper-world-defaults.yml")
# backup.sh requires these unconditionally, so a declared archive must declare
# them too. Trusting a partial declaration would reopen the silent-omission hole.
BASELINE = set(AUTH_FILES) | set(PAPER_POLICY)
allowed = {"world", "world_nether", "world_the_end", "server.properties", "backup-metadata.txt",
           *AUTH_FILES, "bukkit.yml", "spigot.yml", "commands.yml"}
policy_files = {"config/paper-global.yml", "config/paper-world-defaults.yml"}
plugin_files = {"CoreProtect/config.yml", "CoreProtect/database.db",
                "floodgate/config.yml", "floodgate/key.pem",
                "LuckPerms/config.yml", "LuckPerms/contexts.json",
                "Geyser-Spigot/extensions/mcxboxbroadcast/config.yml",
                "Geyser-Spigot/extensions/mcxboxbroadcast/player_history.db"}
plugin_dirs = set()
# The configured plugin data, shared with backup.sh. Entries are relative to SERVER_DIR.
for variable, target in (("PLUGIN_DATA_DIRS", plugin_dirs), ("PLUGIN_DATA_PATHS", plugin_files)):
    for rel in os.environ.get(variable, "").split():
        path = pathlib.PurePosixPath(rel)
        outside = not path.parts or path.parts[0] != "plugins" or len(path.parts) < 2
        if path.is_absolute() or ".." in path.parts or not path.parts or (outside and variable == "PLUGIN_DATA_PATHS"):
            raise SystemExit(f"unsafe plugin data entry in verifier configuration: {rel!r}")
        if outside:
            allowed.add(path.parts[0])  # a data directory outside plugins/
        else:
            target.add("/".join(path.parts[1:]))
# A configured path may name a directory (for example Essentials/userdata).
plugin_dirs |= plugin_files
# backup.sh accepts any luckperms*.<ext> database of the configured local
# storage, so the allow-list must not hardcode today's file name.
LP_DB_RE = re.compile(r"(?:plugins/)?LuckPerms/luckperms[A-Za-z0-9._-]*(?:\.mv\.db|-sqlite\.db)\Z")


def is_luckperms_db(path: str) -> bool:
    return LP_DB_RE.fullmatch(path) is not None


with tarfile.open(archive, "r:gz") as tf:
    members = tf.getmembers()
    if not members:
        raise SystemExit("empty archive")
    roots = set()
    for m in members:
        p = pathlib.PurePosixPath(m.name)
        if p.is_absolute() or ".." in p.parts or not p.parts:
            raise SystemExit(f"unsafe archive path: {m.name!r}")
        root = p.parts[0]
        if p.as_posix() in policy_files:
            pass
        elif p.as_posix() == "data/pluginState.json":
            pass
        elif root not in allowed and not (root.startswith("paper-") and root.endswith(".jar") and len(p.parts) == 1):
            plugin_path = "/".join(p.parts[1:]) if root == "plugins" else ""
            plugin_allowed = plugin_path in plugin_files or is_luckperms_db(plugin_path) or any(
                plugin_path == name or plugin_path.startswith(name + "/") for name in plugin_dirs
            )
            if root != "plugins" or not (plugin_allowed or (m.isdir() and any(n.startswith(plugin_path + "/") for n in plugin_dirs))):
                raise SystemExit(f"unexpected archive path: {m.name!r}")
        if not (m.isfile() or m.isdir()):
            raise SystemExit(f"links and special files are forbidden: {m.name!r}")
        roots.add(root)
    if not {"world", "server.properties"}.issubset(roots):
        raise SystemExit("required world or server.properties data missing")
    names = {pathlib.PurePosixPath(m.name).as_posix(): m for m in members if m.isfile()}
    # The archive declares its own irreplaceable members. Cross-check them so a
    # backup that silently dropped authentication, permission or Paper policy
    # state cannot pass verification. An archive that declares nothing is not
    # verified: a pre-coverage backup is exactly the silent loss this gate is
    # for, and trusting it is how an operator restores access control that is
    # not in the archive.
    metadata_member = names.get("backup-metadata.txt")
    metadata = {}
    required = []
    if metadata_member is None:
        if not allow_legacy:
            raise SystemExit("archive has no backup-metadata.txt: authentication, permission and "
                             "Paper policy coverage is NOT verified (use --allow-legacy to inspect "
                             "it read-only)")
    else:
        if metadata_member.size <= 0:
            raise SystemExit("backup-metadata.txt is empty")
        with tf.extractfile(metadata_member) as stream:
            metadata_text = stream.read().decode("utf-8", "replace")
        for line in metadata_text.splitlines():
            key, separator, value = line.partition("=")
            if not separator:
                continue
            if key in metadata:
                raise SystemExit(f"duplicate metadata key: {key!r}")
            metadata[key] = value
        declared = metadata.get("required_members", "")
        required = [item.strip() for item in declared.split(",") if item.strip()]
        if not required:
            if not allow_legacy:
                raise SystemExit("archive declares an empty required_members list: authentication, "
                                 "permission and Paper policy coverage is NOT verified (use "
                                 "--allow-legacy to inspect it read-only)")
        else:
            missing_baseline = sorted(BASELINE - set(required))
            if missing_baseline:
                raise SystemExit("required_members does not declare authentication/Paper coverage: "
                                 + ", ".join(missing_baseline))
            for name in required:
                if name not in names:
                    raise SystemExit(f"required member missing from archive: {name!r}")
    if not required:
        print("NOTICE: legacy inspection mode: authentication/permission/Paper coverage NOT "
              "verified in this archive", file=sys.stderr)
    elif metadata.get("snapshot_verified") != "yes":
        print("NOTICE: database snapshot is not verified at the H2 level "
              f"(snapshot_verified={metadata.get('snapshot_verified', 'absent')})", file=sys.stderr)
    # Presence is not enough: an empty key or database, or a truncated JSON file,
    # must not pass an offline gate that also runs on archives built elsewhere.
    for name in AUTH_FILES:
        member = names.get(name)
        if member is None:
            continue
        if member.size <= 0:
            raise SystemExit(f"{name} is empty")
        with tf.extractfile(member) as stream:
            try:
                json.loads(stream.read().decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError) as error:
                raise SystemExit(f"{name} is not valid JSON: {error}")
    for name in ("plugins/floodgate/key.pem",
                 "plugins/Geyser-Spigot/extensions/mcxboxbroadcast/player_history.db",
                 "plugins/CoreProtect/database.db",
                 "plugins/CoreProtect/config.yml"):
        member = names.get(name)
        if member is not None and member.size <= 0:
            raise SystemExit(f"{name} is empty")
    for name, member in names.items():
        if is_luckperms_db(name) and member.size <= 0:
            raise SystemExit(f"{name} is empty")
    level = names.get("world/level.dat")
    if level is None or level.size <= 0:
        raise SystemExit("world/level.dat is missing or empty")
    modern = "world/dimensions/minecraft/overworld" in {"/".join(pathlib.PurePosixPath(m.name).parts[:4]) for m in members}
    if modern:
        for dimension in ("overworld", "the_nether", "the_end"):
            prefix = f"world/dimensions/minecraft/{dimension}/region/"
            if not any(name.startswith(prefix) and name.endswith(".mca") and item.size > 0 for name, item in names.items()):
                raise SystemExit(f"missing non-empty region data for {dimension}")
    else:
        for root in ("world", "world_nether", "world_the_end"):
            if not any(name.startswith(root + "/region/") and name.endswith(".mca") and item.size > 0 for name, item in names.items()):
                raise SystemExit(f"missing non-empty legacy region data for {root}")
    with tempfile.TemporaryDirectory(prefix="mc-restore-verify-") as d:
        for m in members:
            target = pathlib.Path(d, *pathlib.PurePosixPath(m.name).parts)
            if m.isdir():
                target.mkdir(parents=True, exist_ok=True)
            else:
                target.parent.mkdir(parents=True, exist_ok=True)
                src = tf.extractfile(m)
                if src is None:
                    raise SystemExit(f"cannot read member: {m.name}")
                with src, target.open("xb") as out:
                    while chunk := src.read(1024 * 1024):
                        out.write(chunk)
coverage = "declared members verified" if required else "declared coverage NOT verified (legacy inspection only)"
print(f"integrity and safe extraction: OK ({len(members)} entries); {coverage}")
PY
