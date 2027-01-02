# Automation

Reusable setup, maintenance, backup, and verification tools. Every script reads
its configuration from the environment (see `../.env.example`) and has safe
defaults except where a value must be instance-specific (for example
`SERVER_DIR`). No script contains a hostname, IP, personal path, player name, or
individual instance id.

Every script is checked with `bash -n` and `shellcheck`, and the mock suites run
without Docker, network, or a live server.

## Scripts

| Script | Purpose |
|---|---|
| `backup.sh` | Live-safe backup: verifies the mount, locks, `save-off`/flush, archives the world, required server state (whitelist, ops, bans, Paper policy, and installed Floodgate/LuckPerms/CoreProtect data) and allowlisted plugin data, validates, publishes atomically, rotates 7 daily / 4 weekly. |
| `backup-verify.sh` | Offline integrity, allowlisted plugin-path safety, required-member and extraction check of one archive (or the newest). |
| `snapshot-live-state.py` / `verify-h2-snapshot.py` | Consistent copy of a live SQLite or H2 database; optional offline proof that an H2 copy opens. |
| `backup-scheduled.sh` | Phase gate around `backup.sh`: runs only in the active test/live phase, otherwise no-ops before touching Docker or storage. `BLUEMAP_BATCH=1` renders a BlueMap batch first; a failed batch never stops the backup. |
| `install-plugins.sh` | `--check`, dry run or `--apply` for the pinned jars: verifies each SHA-256, takes source-built jars from `artifacts/`, keeps replaced jars, and backs up and restarts a running server. |
| `build-chestcleaner.sh` | Builds chestcleaner from its pinned commit and verifies the jar against the manifest. |
| `build-bluemap-compass.sh` | Builds bluemap-compass from its pinned commit and verifies the jar. |
| `build-spawn-kit.sh` | Builds spawn-kit (test-only) from its pinned commit and verifies the jar. |
| `daily-reset.sh` | Guarded, date-limited world reset for a disposable test world, run by hand under the lifecycle lock. See `../docs/world-reset.md`. |
| `bluemap-spawn-view.py` | Points each BlueMap map at the fresh world spawn and enforces the inhabited-time policy after a reset (`--check` reports, `--apply` edits atomically). Reads `world/level.dat` (gzip NBT) and fails closed. See `../docs/bluemap.md`. |
| `bluemap-batch.sh` | Freezes the BlueMap maps (`--freeze-only`) or renders one bounded batch of changed terrain (`--apply`) under the lifecycle lock. A busy render queue is left alone; a batch that fails after it started freezes the maps again and warns about any it could not confirm. See `../docs/bluemap.md`. |
| `upgrade-check.py` | Read-only report for the weekly upgrade window: the pinned plugin versions and your Minecraft version against the newest upstream releases. Needs network; never downloads a jar or changes a pin. |
| `whitelist-check.sh` | Read-only verify that the mounted `server.properties` still enforces `white-list`/`enforce-whitelist`. Fails closed (exit 1 when off, 2 on bad input). See `../docs/whitelist.md`. |
| `mcsm-start.js` | Reopens a saved MCSManager instance through the panel's own lifecycle API (used by the reset and the installer). Never prints config values. |
| `recovery-gate.sh` | Toggles the marker that stops an automatic boot-recovery job from reopening an intentionally stopped server. |
| `maintenance-report.sh` / `maintenance-status.py` | Local, read-only health summary: backup privacy/coverage, systemd unit results, pinned plugin jars and the whitelist. Never sends anything. |
| `snapshot-policy.py` / `snapshot-to-git.sh` | Generates a sanitized, validated `policy.json` (allowlisted booleans/integers/enums only). Never stages, commits or pushes. |
| `season-end.sh` | Final verified backup + sanitized policy + permanent private archive + season README stamp. `--check` validates the settings and changes nothing. |
| `seeds.txt` | Curated seeds for the guarded reset (one literal integer per line; empty = random). |

Configuration source pins live in `../config/sources/*.env` (copy from the
`.env.example` files).

## Tests

Run everything (Docker/network not required):

```bash
bash automation/run-tests.sh
```

- `test-backup.sh` — backup, verify, retention and phase-gate mocks.
- `test-backup-verify.sh`, `test-snapshot-live-state.py`, `test-verify-h2-snapshot.py` — verifier and database-copy checks (the H2 cases skip unless Docker, `H2_TEST_IMAGE` and `H2_TEST_JAR` are available).
- `test-install-plugins.sh` — stubbed `curl`, `docker` and backup; checks the
  check, dry-run and apply modes and the guards around a running server.
- `test-daily-reset.sh` — reset safety gates: date limit, pre-wipe backup, lock,
  symlink/hardlink refusal, seed rotation, Spawn Kit preloading, BlueMap purge
  acknowledgment, the warn-only spawn-view step, whitelist enforcement, and
  MCSManager reopen.
- `test-whitelist-check.sh` — whitelist enforcement: true/false/missing/empty,
  case and CRLF handling, last-occurrence wins, `ONLINE_MODE_REQUIRED`, and
  symlink/protected-path refusal.
- `test-maintenance-status.py`, `test-snapshot-policy.py`, `test-season-end.py`.
- `test-bluemap-spawn-view.py` — BlueMap spawn-view NBT layouts, line edits, and
  fail-closed apply.
- `test-bluemap-batch.sh` — batch order, busy queue, failures and timeouts that
  freeze again, lock and path refusal, and the batch-then-backup wrapper.
- `test-upgrade-check.py` — canned API answers: supported versions, pins, failed
  queries and bad input.

## Not ported (lives in the private deployment)

The following were deliberately left in the private deployment repository
because they are entangled with one host's panel internals and network:

- **Cold-start / reboot recovery** (`recover-minecraft.sh` and its
  `recover-mcsm-host.js` / `recover-mcsm-preflight.js` helpers). It validates the
  saved MCSManager instance schema, reopens the instance through the panel, and
  rewrites the panel's saved node address when a WSL2 guest IP changes. The node
  address refresh and WSL-specific `ip`/panel-restart logic are specific to that
  host layout. This repo keeps the generic pieces it depends on
  (`mcsm-start.js`, `recovery-gate.sh`) and documents the behavior here. A Linux
  host without WSL2 does not need the IP refresh at all.
- **The private Mineflayer test harness** and its owner-protection / whitelist
  denial checks. Public workflow and safety gates are described in
  `../docs/testing.md`; the implementation is private.
- **The Windows UDP relay** for Bedrock on WSL2. The limitation and the two fixes
  are described in `../docs/bedrock.md`; the forwarder itself is host-specific.
- **The Windows firewall installer** (`install-minecraft-firewall.ps1`; six named
  rules plus `-Uninstall`). This template ships no firewall script on purpose: the
  inbound rules are documented generically for `ufw` (Linux host) and as manual
  `New-NetFirewallRule` commands (Windows/WSL2 host) in `../docs/bedrock.md`.
  Revisit only if a specific installer becomes necessary.

- **Plugin config and permission pins** (`apply-plugin-config.py`,
  `apply-permissions.sh`). They enforce one server's chosen values and groups;
  here the templates in `../config/plugins/` and the guides in `../docs/` are
  applied by hand.
- **The restore rehearsal** (`restore-rehearsal.py`). It boots one server's exact
  plugin set and checks that set's own records. Rehearse by hand
  on an isolated copy with the restore steps in `../docs/backups.md`.
- **Log configuration and its drift check** (`check-paper-log4j.py`). It guards a
  customized log file this template does not ship.
- **Geyser extensions in the installer.** Only needed with an extension pinned.

Scripts that exist in both repositories differ on purpose: paths, time zone, unit
names, backed-up plugin data and the protected-path list are settings here and
fixed values there, and exact plugin pins stay private. The installer here refuses
a container with a restart policy; the private one pauses that policy.

If you need one of these, port it from the private deployment the same way these
scripts were: replace every path, hostname, identifier and name with an
environment variable and a safe default, then add a mock test.
