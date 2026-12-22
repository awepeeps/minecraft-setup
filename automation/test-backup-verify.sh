#!/usr/bin/env bash
# Fixture tests for backup-verify.sh. Builds synthetic archives only; it never
# reads a real backup or contacts Docker.
set -euo pipefail
root="$(cd -- "$(dirname -- "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
export root tmp

python3 - "$tmp" <<'PY'
import io
import json
import pathlib
import sys
import tarfile

root = pathlib.Path(sys.argv[1])
REQUIRED = [
    "whitelist.json", "ops.json", "banned-players.json", "banned-ips.json",
    "bukkit.yml", "spigot.yml", "commands.yml",
    "config/paper-global.yml", "config/paper-world-defaults.yml",
    "plugins/floodgate/config.yml", "plugins/floodgate/key.pem",
    "plugins/CoreProtect/config.yml", "plugins/CoreProtect/database.db",
    "plugins/LuckPerms/config.yml", "plugins/LuckPerms/contexts.json",
    "plugins/LuckPerms/luckperms-h2-v2.mv.db",
    "plugins/Geyser-Spigot/extensions/mcxboxbroadcast/config.yml",
    "plugins/Geyser-Spigot/extensions/mcxboxbroadcast/player_history.db",
]


def files() -> dict[str, bytes]:
    data = {
        "server.properties": b"level-name=world\n",
        "world/level.dat": b"level",
        "world/dimensions/minecraft/overworld/region/r.0.0.mca": b"region",
        "world/dimensions/minecraft/the_nether/region/r.0.0.mca": b"region",
        "world/dimensions/minecraft/the_end/region/r.0.0.mca": b"region",
        "whitelist.json": b"[]\n",
        "ops.json": b"[]\n",
        "banned-players.json": b"[]\n",
        "banned-ips.json": b"[]\n",
        "bukkit.yml": b"policy: {}\n",
        "spigot.yml": b"policy: {}\n",
        "commands.yml": b"policy: {}\n",
        "config/paper-global.yml": b"policy: {}\n",
        "config/paper-world-defaults.yml": b"policy: {}\n",
        "plugins/floodgate/config.yml": b"floodgate: {}\n",
        "plugins/floodgate/key.pem": b"fixture-identity-key\n",
        "plugins/CoreProtect/config.yml": b"database-type: sqlite\n",
        "plugins/CoreProtect/database.db": b"SQLite format 3\x00fixture\n",
        "plugins/LuckPerms/config.yml": b"storage-method: h2\n",
        "plugins/LuckPerms/contexts.json": b"{}\n",
        "plugins/LuckPerms/luckperms-h2-v2.mv.db": b"h2-mvstore-fixture\n",
        "plugins/Geyser-Spigot/extensions/mcxboxbroadcast/config.yml": b"broadcast: {}\n",
        "plugins/Geyser-Spigot/extensions/mcxboxbroadcast/player_history.db":
            b"SQLite format 3\x00fixture\n",
    }
    return data


def metadata(required: list[str], snapshot_verified: str | None = "no") -> str:
    lines = [
        "container=fixture",
        "paper_jar=unknown",
        "paper_jar_sha256=unknown",
        "docker_image_id=sha256:fixture",
        "required_members=" + ",".join(required),
        "auth_state=whitelist.json,ops.json,banned-players.json,banned-ips.json",
        "paper_policy=bukkit.yml,spigot.yml,commands.yml,config/paper-global.yml,config/paper-world-defaults.yml",
        "floodgate_key=plugins/floodgate/key.pem",
        "luckperms_storage=h2",
        "luckperms_db=plugins/LuckPerms/luckperms-h2-v2.mv.db",
        "mcxbox_config=plugins/Geyser-Spigot/extensions/mcxboxbroadcast/config.yml",
        "mcxbox_history_db=plugins/Geyser-Spigot/extensions/mcxboxbroadcast/player_history.db",
        "snapshots=luckperms_db=stable-copy,mcxbox_history_db=sqlite-backup",
    ]
    if snapshot_verified is not None:
        lines.append("snapshot_verified=" + snapshot_verified)
    return "\n".join(lines) + "\n"


def write(name: str, content: dict[str, bytes], meta: str | None) -> None:
    with tarfile.open(root / name, "w:gz") as archive:
        for member_name, data in content.items():
            info = tarfile.TarInfo(member_name)
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))
        if meta is not None:
            data = meta.encode()
            info = tarfile.TarInfo("backup-metadata.txt")
            info.size = len(data)
            archive.addfile(info, io.BytesIO(data))


base = files()
write("good.tar.gz", base, metadata(REQUIRED))
write("no-metadata.tar.gz", base, None)
write("empty-required.tar.gz", base, metadata([]))
write("partial-required.tar.gz", base, metadata(["ops.json"]))
missing = dict(base)
missing.pop("whitelist.json")
write("missing-declared.tar.gz", missing, metadata(REQUIRED))
empty_whitelist = dict(base, **{"whitelist.json": b""})
write("empty-whitelist.tar.gz", empty_whitelist, metadata(REQUIRED))
bad_json = dict(base, **{"ops.json": b"{not json"})
write("bad-json.tar.gz", bad_json, metadata(REQUIRED))
empty_key = dict(base, **{"plugins/floodgate/key.pem": b""})
write("empty-key.tar.gz", empty_key, metadata(REQUIRED))
empty_db = dict(base, **{"plugins/LuckPerms/luckperms-h2-v2.mv.db": b""})
empty_cp = dict(base, **{"plugins/CoreProtect/database.db": b""})
write("empty-db.tar.gz", empty_db, metadata(REQUIRED))
write("empty-coreprotect.tar.gz", empty_cp, metadata(REQUIRED))
renamed = dict(base)
renamed.pop("plugins/LuckPerms/luckperms-h2-v2.mv.db")
renamed["plugins/LuckPerms/luckperms-v3.mv.db"] = b"h2-mvstore-fixture\n"
renamed_required = [name for name in REQUIRED if not name.endswith("luckperms-h2-v2.mv.db")]
renamed_required.append("plugins/LuckPerms/luckperms-v3.mv.db")
write("renamed-db.tar.gz", renamed, metadata(renamed_required))
unverified = dict(base)
write("snapshot-unverified.tar.gz", unverified, metadata(REQUIRED, snapshot_verified=None))
PY

failures=0
check() {
  local name="$1"; shift
  if "$@"; then
    printf 'ok - %s\n' "$name"
  else
    printf 'not ok - %s\n' "$name"
    failures=$((failures + 1))
  fi
}
check good_archive_verifies bash -c 'out=$(bash "$root/automation/backup-verify.sh" "$tmp/good.tar.gz"); grep -q "declared members verified" <<<"$out"'
check good_archive_accepts_allow_legacy bash -c 'out=$(bash "$root/automation/backup-verify.sh" --allow-legacy "$tmp/good.tar.gz"); grep -q "declared members verified" <<<"$out"'
check no_metadata_refused bash -c '! bash "$root/automation/backup-verify.sh" "$tmp/no-metadata.tar.gz" 2>"$tmp/err" && grep -q "coverage is NOT verified" "$tmp/err"'
check empty_required_refused bash -c '! bash "$root/automation/backup-verify.sh" "$tmp/empty-required.tar.gz" 2>"$tmp/err" && grep -q "empty required_members" "$tmp/err"'
check partial_declaration_refused bash -c '! bash "$root/automation/backup-verify.sh" "$tmp/partial-required.tar.gz" 2>"$tmp/err" && grep -q "does not declare authentication/Paper coverage" "$tmp/err"'
check missing_declared_member_refused bash -c '! bash "$root/automation/backup-verify.sh" "$tmp/missing-declared.tar.gz" 2>"$tmp/err" && grep -q "required member missing" "$tmp/err"'
check allow_legacy_no_metadata bash -c 'bash "$root/automation/backup-verify.sh" --allow-legacy "$tmp/no-metadata.tar.gz" >"$tmp/out" 2>"$tmp/err" && grep -q "legacy inspection mode" "$tmp/err" && grep -q "declared coverage NOT verified (legacy inspection only)" "$tmp/out"'
check allow_legacy_empty_required bash -c 'bash "$root/automation/backup-verify.sh" --allow-legacy "$tmp/empty-required.tar.gz" >"$tmp/out" 2>"$tmp/err" && grep -q "legacy inspection mode" "$tmp/err" && grep -q "declared coverage NOT verified (legacy inspection only)" "$tmp/out"'
check empty_whitelist_refused bash -c '! bash "$root/automation/backup-verify.sh" "$tmp/empty-whitelist.tar.gz" 2>"$tmp/err" && grep -q "whitelist.json is empty" "$tmp/err"'
check invalid_json_refused bash -c '! bash "$root/automation/backup-verify.sh" "$tmp/bad-json.tar.gz" 2>"$tmp/err" && grep -q "ops.json is not valid JSON" "$tmp/err"'
check empty_key_refused bash -c '! bash "$root/automation/backup-verify.sh" "$tmp/empty-key.tar.gz" 2>"$tmp/err" && grep -q "key.pem is empty" "$tmp/err"'
check empty_database_refused bash -c '! bash "$root/automation/backup-verify.sh" "$tmp/empty-db.tar.gz" 2>"$tmp/err" && grep -q "is empty" "$tmp/err"'
check empty_coreprotect_database_refused bash -c '! bash "$root/automation/backup-verify.sh" "$tmp/empty-coreprotect.tar.gz" 2>"$tmp/err" && grep -q "CoreProtect/database.db is empty" "$tmp/err"'
check renamed_database_allowed bash -c 'out=$(bash "$root/automation/backup-verify.sh" "$tmp/renamed-db.tar.gz"); grep -q "declared members verified" <<<"$out"'
check unverified_snapshot_notice bash -c 'bash "$root/automation/backup-verify.sh" "$tmp/snapshot-unverified.tar.gz" >"$tmp/out" 2>"$tmp/err" && grep -q "not verified at the H2 level" "$tmp/err"'
check unknown_option_refused bash -c 'bash "$root/automation/backup-verify.sh" --bogus "$tmp/good.tar.gz" >/dev/null 2>&1; [[ $? == 2 ]]'
check two_archives_refused bash -c 'bash "$root/automation/backup-verify.sh" "$tmp/good.tar.gz" "$tmp/good.tar.gz" >/dev/null 2>&1; [[ $? == 2 ]]'

if (( failures )); then
  printf '%d test(s) failed\n' "$failures" >&2
  exit 1
fi
printf 'all verifier tests passed\n'
