#!/usr/bin/env bash
# Isolated mocks for install-plugins.sh. Never contacts Docker, the network or a
# server: curl, docker and backup.sh are replaced by local stubs.
set -euo pipefail
root="$(cd -- "$(dirname -- "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/repo/automation" "$tmp/serve" "$tmp/artifacts"
# Run a copy of the script, so its backup.sh and mcsm-start.js can be stubbed.
cp "$root/automation/install-plugins.sh" "$root/automation/mcsm-start.js" "$tmp/repo/automation/"
printf '#!/usr/bin/env bash\necho "backup lock=${BACKUP_LOCK_HELD:-unset}" >> "$CALLS"\n[[ "${BACKUP_FAIL:-0}" == 0 ]]\n' \
  > "$tmp/repo/automation/backup.sh"

printf 'PK\003\004one\n' > "$tmp/serve/one.jar"
printf 'PK\003\004built\n' > "$tmp/artifacts/Built-2.0.jar"
one_sha="$(sha256sum "$tmp/serve/one.jar" | cut -d' ' -f1)"
built_sha="$(sha256sum "$tmp/artifacts/Built-2.0.jar" | cut -d' ' -f1)"

cat > "$tmp/bin/curl" <<'SH'
#!/usr/bin/env bash
out=''; url=''
while (($#)); do case "$1" in -o) out="$2"; shift 2;; --retry) shift 2;; -*) shift;; *) url="$1"; shift;; esac; done
cp -- "$SERVE/${url##*/}" "$out"
SH
cat > "$tmp/bin/docker" <<'SH'
#!/usr/bin/env bash
echo "docker $*" >> "$CALLS"
case "$*" in
  'ps --format'*) [[ -z "${RUNNING:-}" || ( -f "$STOPPED" && -z "${RESTARTS:-}" ) ]] || echo "$RUNNING" ;;
  inspect*RestartPolicy*) echo "${POLICY:-no}" ;;
  inspect*Destination*) echo "$SERVER_DIR /data" ;;
  inspect*Source*) echo "$SERVER_DIR" ;;
  wait*) while [[ ! -f "$STOPPED" ]]; do sleep 0.1; done; echo "${EXIT_CODE:-0}" ;;
  *'rcon-cli stop')
    if [[ -n "${SLOW_STOP:-}" ]]; then (sleep "$SLOW_STOP"; : > "$STOPPED") >/dev/null 2>&1 &
    else : > "$STOPPED"; fi ;;
  *'rcon-cli minecraft:list') echo "There are ${PLAYERS:-0} of a max of 20 players online:" ;;
  'exec -i '*) cat >/dev/null; rm -f "$STOPPED" ;;
esac
SH
# Fails for the file named in FAIL_INSTALL, to break a swap half way.
cat > "$tmp/bin/install" <<'SH'
#!/usr/bin/env bash
[[ -z "${FAIL_INSTALL:-}" || "${!#}" != */"$FAIL_INSTALL" ]] || exit 1
exec /usr/bin/install "$@"
SH
chmod +x "$tmp/bin/curl" "$tmp/bin/docker" "$tmp/bin/install"

printf 'One|fixture|1.0|https://example.invalid/one.jar|%s\nBuilt|source commit|2.0|https://example.invalid/tree/abc|%s\n' \
  "$one_sha" "$built_sha" > "$tmp/good.list"
printf 'One|fixture|1.0|https://example.invalid/one.jar|%s\nLater|x|1.0|TODO_URL|TODO_64_HEX_SHA256\n' \
  "$one_sha" > "$tmp/partial.list"
printf 'One|fixture|1.0|https://example.invalid/one.jar|%s\n' "$built_sha" > "$tmp/badsha.list"

export PATH="$tmp/bin:$PATH" CALLS="$tmp/calls" SERVE="$tmp/serve" STOPPED="$tmp/stopped"
export SERVER_DIR="$tmp/server" STATE_DIR="$tmp/state" ARTIFACTS_DIR="$tmp/artifacts" PLUGIN_MANIFEST="$tmp/good.list"
export SHUTDOWN_TIMEOUT=5 READINESS_TIMEOUT=5
export MCSM_NODE_ID=0123456789abcdef MCSM_INSTANCE_UUID=abcdef0123456789abcdef0123456789

reset() { rm -rf "$SERVER_DIR" "$STATE_DIR" "$STOPPED"; mkdir -p "$SERVER_DIR/plugins"; : > "$CALLS"; }
run() { local args=(); [[ -z "$1" ]] || args=("$1"); shift; env "$@" bash "$tmp/repo/automation/install-plugins.sh" "${args[@]}" > "$tmp/out" 2>&1; }
failures=0
ok() { if "$@"; then echo "ok - $name"; else echo "not ok - $name"; sed 's/^/    /' "$tmp/out"; failures=$((failures + 1)); fi; }
said() { grep -Fq -- "$1" "$tmp/out"; }
called() { grep -Fq -- "$1" "$CALLS"; }
jar() { [[ -f "$SERVER_DIR/plugins/$1" ]]; }

name='check reports missing jars and changes nothing'
reset; ok eval '! run --check && said missing && ! jar One.jar && [[ ! -s $CALLS ]]'
name='dry run prints the plan and changes nothing'
reset; ok eval 'run "" && said "install One" && ! jar One.jar'
name='apply on a stopped server installs downloads and artifacts'
reset; ok eval 'run --apply && jar One.jar && jar Built.jar && ! called "rcon-cli stop" && ! called backup && run --check'
name='unmanaged jars are only listed by default'
reset; echo x > "$SERVER_DIR/plugins/Old.jar"
ok eval 'run --apply && jar Old.jar && said unmanaged'
name='MOVE_UNMANAGED=1 moves stale jars aside'
reset; echo x > "$SERVER_DIR/plugins/Old.jar"
ok eval 'run --apply MOVE_UNMANAGED=1 && ! jar Old.jar && compgen -G "$STATE_DIR/plugin-backups/*/Old.jar" >/dev/null'
name='unmanaged jars stay while an entry is unpinned'
reset; echo x > "$SERVER_DIR/plugins/Later.jar"
ok eval 'run --apply MOVE_UNMANAGED=1 PLUGIN_MANIFEST="$tmp/partial.list" && jar Later.jar && jar One.jar'
name='STRICT fails on an unpinned entry'
reset; ok eval '! run --apply STRICT=1 PLUGIN_MANIFEST="$tmp/partial.list" && ! jar One.jar'
name='hash mismatch stops before the server is touched'
reset; ok eval '! run --apply RUNNING=minecraft PLUGIN_MANIFEST="$tmp/badsha.list" && said mismatch && ! called "rcon-cli stop"'
name='running server is backed up, stopped, updated and reopened'
reset; ok eval 'run --apply RUNNING=minecraft && jar One.jar && called "backup lock=1" && called "rcon-cli stop" && called "exec -i mcsm-web"'
name='players online block the install'
reset; ok eval '! run --apply RUNNING=minecraft PLAYERS=2 && ! jar One.jar && ! called "rcon-cli stop"'
name='failed backup blocks the install'
reset; ok eval '! run --apply RUNNING=minecraft BACKUP_FAIL=1 && ! jar One.jar && ! called "rcon-cli stop"'
name='a restart policy blocks the install'
reset; ok eval '! run --apply RUNNING=minecraft POLICY=unless-stopped && said "restart policy" && ! jar One.jar'
name='missing panel ids block the install before the stop'
reset; ok eval '! run --apply RUNNING=minecraft MCSM_NODE_ID= && ! called "rcon-cli stop"'
name='another container running from SERVER_DIR blocks the install'
reset; ok eval '! run --apply RUNNING=other && said "set CONTAINER" && ! jar One.jar'
name='an empty manifest moves nothing'
reset; echo x > "$SERVER_DIR/plugins/Keep.jar"; echo '# nothing' > "$tmp/empty.list"
ok eval '! run --apply MOVE_UNMANAGED=1 PLUGIN_MANIFEST="$tmp/empty.list" && jar Keep.jar'
name='a versioned copy of a pinned plugin blocks the install'
reset; echo x > "$SERVER_DIR/plugins/One-0.9.jar"
ok eval '! run --apply && said duplicate && ! jar One.jar'
name='a replaced jar is kept'
reset; echo old > "$SERVER_DIR/plugins/One.jar"
ok eval 'run --apply && grep -qx old "$STATE_DIR"/plugin-backups/*/One.jar'
name='a symlinked jar is refused before the stop'
reset; ln -s /nonexistent "$SERVER_DIR/plugins/One.jar"
ok eval '! run --apply RUNNING=minecraft && ! called "rcon-cli stop"'
name='an unclean stop changes nothing and reopens'
reset; ok eval '! run --apply RUNNING=minecraft EXIT_CODE=1 && ! jar One.jar && called "exec -i mcsm-web"'
name='a server that restarts by itself is left alone'
reset; ok eval '! run --apply RUNNING=minecraft RESTARTS=1 && ! jar One.jar && said "running again"'
name='a failed swap restores the old jars and reopens'
reset; echo old > "$SERVER_DIR/plugins/One.jar"
ok eval '! run --apply RUNNING=minecraft FAIL_INSTALL=Built.jar && grep -qx old "$SERVER_DIR/plugins/One.jar" && ! jar Built.jar && called "exec -i mcsm-web"'
name='a slow stop still ends with the server reopened'
reset; ok eval '! run --apply RUNNING=minecraft SHUTDOWN_TIMEOUT=3 SLOW_STOP=3.5 && called "exec -i mcsm-web" && ! jar One.jar'
name='a failed restore keeps the server stopped'
reset; echo old > "$SERVER_DIR/plugins/One.jar"
ok eval '! run --apply RUNNING=minecraft FAIL_INSTALL=One.jar && said "stays stopped" && ! called "exec -i mcsm-web"'
name='check tolerates an unlisted jar while an entry is unpinned'
reset; run --apply PLUGIN_MANIFEST="$tmp/partial.list"; echo x > "$SERVER_DIR/plugins/Later.jar"
ok eval 'run --check PLUGIN_MANIFEST="$tmp/partial.list" && said unmanaged'
name='an unreadable jar is an error, not a difference'
reset; echo x > "$SERVER_DIR/plugins/One.jar"; chmod 000 "$SERVER_DIR/plugins/One.jar"
status=0; run --check || status=$?
ok test "$status" = 2
name='unsafe jar name is rejected'
reset; printf 'One|f|1|https://example.invalid/one.jar|%s|../x.jar\n' "$one_sha" > "$tmp/evil.list"
ok eval '! run --check PLUGIN_MANIFEST="$tmp/evil.list" && said "unsafe jar"'
name='plain http is rejected'
reset; printf 'One|f|1|http://example.invalid/one.jar|%s\n' "$one_sha" > "$tmp/http.list"
ok eval '! run --check PLUGIN_MANIFEST="$tmp/http.list" && said "not https"'

if (( failures )); then printf '%d install-plugins test(s) failed\n' "$failures" >&2; exit 1; fi
printf 'all install-plugins mock tests passed\n'
