#!/usr/bin/env bash
# Run every portable mock test suite. No Docker daemon, network, or live server
# is contacted. Suitable for CI.
set -euo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
status=0
# Keep Python from leaving __pycache__ directories behind.
export PYTHONDONTWRITEBYTECODE=1

# The suites use their own temporary folders, so they run at the same time.
# Each one's output is held back and printed whole, in the order listed below.
logs="$(mktemp -d)"
trap 'rm -rf "$logs"' EXIT
pids=()
names=()

# Background jobs ignore Ctrl-C, so stop the suites by their own process ids.
stop() {
  local pid
  for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
  exit 130
}
trap stop INT TERM

run() {
  "$@" >"$logs/${#pids[@]}" 2>&1 &
  pids+=($!)
  names+=("$*")
}

run bash "$HERE/test-backup.sh"
run bash "$HERE/test-backup-verify.sh"
run python3 "$HERE/test-snapshot-live-state.py"
run python3 "$HERE/test-verify-h2-snapshot.py"
run bash "$HERE/test-install-plugins.sh"
run bash "$HERE/test-daily-reset.sh"
run bash "$HERE/test-whitelist-check.sh"
run bash "$HERE/test-maintenance-report.sh"
run python3 "$HERE/test-maintenance-status.py"
run python3 "$HERE/test-snapshot-policy.py"
run python3 "$HERE/test-season-end.py"
run python3 "$HERE/test-bluemap-spawn-view.py"
run bash "$HERE/test-bluemap-batch.sh"
run python3 "$HERE/test-upgrade-check.py"

for i in "${!pids[@]}"; do
  wait "${pids[$i]}" || status=1
  printf '\n== %s ==\n' "${names[$i]}"
  cat "$logs/$i"
done

if (( status != 0 )); then
  printf '\nOne or more test suites failed.\n' >&2
  exit 1
fi
printf '\nAll portable mock test suites passed.\n'
