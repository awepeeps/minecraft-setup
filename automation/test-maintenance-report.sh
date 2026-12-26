#!/usr/bin/env bash
# Mock tests for the plugin check in maintenance-report.sh. The other checks are
# stubbed; nothing contacts Docker, the network or a server.
set -euo pipefail
root="$(cd -- "$(dirname -- "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT
cp "$root/automation/maintenance-report.sh" "$tmp/"
: > "$tmp/maintenance-status.py"
echo 'exit 0' > "$tmp/whitelist-check.sh"
echo 'exit "${PLUGIN_RESULT:-0}"' > "$tmp/install-plugins.sh"
export STATE_DIR="$tmp/state"

failures=0
# expect <name> <plugin exit> <report exit> <text or empty>
expect() {
  local got=0
  SERVER_DIR="$tmp" PLUGIN_RESULT="$2" bash "$tmp/maintenance-report.sh" > "$tmp/out" 2>&1 || got=$?
  if [[ "$got" == "$3" ]] && grep -q -- "${4:-.*}" "$tmp/out"; then echo "ok - $1"; else echo "not ok - $1"; failures=$((failures + 1)); fi
}
expect 'matching jars pass' 0 0
expect 'differing jars raise attention' 1 1 'ATTENTION: installed plugin jars'
expect 'a check that cannot run only warns' 2 0 'WARNING: the plugin check'

if (( failures )); then exit 1; fi
printf 'all maintenance-report mock tests passed\n'
