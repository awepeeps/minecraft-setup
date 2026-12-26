# Backups and restore

Backups are private data: they contain `server.properties` (and therefore the
RCON secret), plugin data, and EssentialsX per-player userdata. That userdata
may include nicknames, balances, homes, and locations. Keep `BACKUP_ROOT`
outside Git, outside the server data directory, and with owner-only permissions.
The scripts use `umask 077`,
create archives as mode 0600, and expect private directories (0700). Never copy
an archive into a public repository.

## Taking a backup

`automation/backup.sh` is live-safe: it never stops the server. It:

1. confirms the exact host directory is bind-mounted into the container at
   `DATA_DEST` (`/data`) and that the container is running,
2. acquires the shared lifecycle lock (so it cannot overlap a reset),
3. broadcasts, runs `save-off`, flushes saves, takes consistent copies of the
   live plugin databases, and archives the world, the required server state and
   the explicitly allowlisted plugin data,
4. always attempts `save-on` again on every exit path (three tries), and leaves a
   marker so the next run repairs world saving if this one was killed,
5. validates the archive and only then publishes it atomically,
6. rotates daily and weekly archives.

```bash
SERVER_DIR=/srv/minecraft/instances/<instance-data> \
BACKUP_ROOT=/srv/minecraft/backups \
  bash automation/backup.sh
```

Retention keeps the newest archive from each of `KEEP_DAILY` (default 7) distinct
dates and `KEEP_WEEKLY` (default 4) distinct ISO weeks. The timestamp uses
`BACKUP_TIMEZONE`.

## Required state

A backup fails, rather than silently leaving something out, when any of these is
missing: `whitelist.json`, `ops.json`, `banned-players.json`,
`banned-ips.json`, `bukkit.yml`, `spigot.yml`, `commands.yml`,
`config/paper-global.yml` and `config/paper-world-defaults.yml`. When the plugin
is installed, the same applies to the Floodgate key and config, the LuckPerms
config and its H2 or SQLite database, and the CoreProtect config and SQLite
database. MCXboxBroadcast config and history are included when present, as is
BlueMap's `data/pluginState.json`. The archive's `backup-metadata.txt` lists what
is required.

Databases are copied while the server runs by `snapshot-live-state.py`
(`python3` is required). A stable copy of an H2 file is not proof that it opens,
so the metadata records `snapshot_verified=no`; run `verify-h2-snapshot.py` on an
extracted copy to prove it (it needs Docker, a local Java image and an H2 jar). `SNAPSHOT_TIMEOUT` (default 120 seconds) bounds each
copy, so allow a scheduled unit enough stop time for it and the `save-on` retries.

## Verifying an archive

`automation/backup-verify.sh` validates integrity and path safety offline and
extracts into a temporary directory. It never touches the live server.

```bash
BACKUP_ROOT=/srv/minecraft/backups bash automation/backup-verify.sh
# or a specific archive:
bash automation/backup-verify.sh /srv/minecraft/backups/daily/world-YYYYMMDD-HHMMSS.tar.gz
```

It rejects traversal, links and special files, requires `world/level.dat` and
non-empty region data for every dimension, and then extracts. This proves archive
integrity and safe extraction; it is **not** a boot test. It also checks that
every required member the archive declares is present. An archive made before
those declarations fails; `--allow-legacy` inspects it without calling it
verified.

The default plugin-data scope includes the BlueMap Compass and Spawn Kit data
directories, plus only `plugins/Essentials/config.yml`,
`plugins/Essentials/userdata/`, Geyser's `plugins/Geyser-Spigot/config.yml`, and
Geyser's `plugins/Geyser-Spigot/nethernet/` directory. The main EssentialsX
config is included; other EssentialsX files and directories such as kits, logs,
and other configuration files are excluded. Per-player state may still contain
economy or location data. Geyser's `nethernet/identity.pem` operator key is a
private key: keep it in the backup (losing it re-prompts every Bedrock player)
but never in Git. Keep `.env`'s `PLUGIN_DATA_DIRS` and `PLUGIN_DATA_PATHS` aligned
with `backup-verify.sh`; the verifier refuses unexpected plugin files.

The default scope also includes BlueMap Offline Player Markers' `config.yml`.
Its `cachedPlayerNames.json` is derived data and is not backed up. Player
identities and positions are private. BlueMap's freeze state is captured only
from `<SERVER_DIR>/data/pluginState.json` (`core.data: "data"`); with another
`core.data` value, preserve that file yourself.

## Scheduling

Use one scheduler. A systemd **user** timer is recommended, with an explicit
timezone and `Persistent=false` (a missed run must not replay later and capture a
surprising world). The script talks to the running container only; it never
starts or stops it.

Example unit values:

```ini
[Service]
Environment=SERVER_DIR=/srv/minecraft/instances/<instance-data>
Environment=CONTAINER=minecraft
Environment=BACKUP_ROOT=/srv/minecraft/backups
Environment=BACKUP_TIMEZONE=Etc/UTC
Environment=BACKUP_PHASE=test
Environment=RESET_UNTIL=2030-01-01
ExecStart=/usr/bin/bash /srv/minecraft/setup/automation/backup-scheduled.sh
```

Set `BACKUP_PHASE=test` before your cutoff date and `BACKUP_PHASE=live` on/after
it; the phase wrapper runs only the matching timer and does nothing while its
phase is inactive. Do **not** schedule backups as an MCSManager task: the panel's
managed lifecycle may remove the Docker container after it exits.

## Restore

1. Stop the instance from the panel.
2. Preserve the current data directory (copy it aside) before changing anything.
3. Verify the archive with `backup-verify.sh`, then extract it into a separate
   staging directory and check that the worlds, `server.properties`, and
   expected plugin state are present.
4. Move the restored files into the instance data path.
5. Reopen the instance **from the panel's lifecycle** — never `docker start` an
   MCSManager-managed container, because the panel may remove it after exit.

For a boot rehearsal, use a separate, isolated test server with the exact recorded
Paper build and Java version, **no published ports and no live data mount**, in a
temporary scratch directory. Remove the test container and scratch data afterward.

## Reading local status

`automation/maintenance-report.sh` prints a local, aggregate health summary: it
reads backup privacy/coverage and the last result of the configured systemd units
(`MAINTENANCE_UNITS`). With `SERVER_DIR` set it also compares the installed jars
with the pinned manifest and checks that the whitelist is enforced. It never
changes the server or sends anything externally.

```bash
BACKUP_ROOT=/srv/minecraft/backups MAINTENANCE_UNITS="mc-backup-test mc-backup-live" \
SERVER_DIR=/srv/minecraft/instances/<instance-data> \
  bash automation/maintenance-report.sh
```

Recovery coverage accumulates over time; an incomplete count is a note for
follow-up, not necessarily an error. A successful backup alone does not prove
seven days of history or a successful restore.
