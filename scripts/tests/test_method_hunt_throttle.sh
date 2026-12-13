#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/state" "$TMP/log" "$TMP/bin"
cat > "$TMP/investigate.conf" << EOF
HUNT_ON_QUARANTINE=true
HUNT_MIN_INTERVAL_SEC=7200
HUNT_ALERT_ON_HITS=false
EOF

# Fake hunt that records invocations
cat > "$TMP/bin/incident_method_hunt.sh" << 'EOF'
#!/usr/bin/env bash
echo "ran $* " >>"${HUNT_TEST_LOG:?}"
mkdir -p "$2"
echo '{"suspect_php":0,"content_ioc":0,"cross_site_md5_groups":0}' >"$2/summary.json"
EOF
chmod +x "$TMP/bin/incident_method_hunt.sh"

export WEBSHELL_HUNT_STATE_DIR="$TMP/state"
export WEBSHELL_INVESTIGATE_CONF="$TMP/investigate.conf"
export WEBSHELL_INSTALL_DIR="$TMP/bin"
export HUNT_TEST_LOG="$TMP/runs.log"
export HUNT_LOG_ROOT="$TMP/log"
: >"$HUNT_TEST_LOG"

# First run should execute
bash "$ROOT/scripts/webshell_method_hunt.sh"
test -s "$HUNT_TEST_LOG" || { echo "FAIL: first hunt did not run"; exit 1; }
# Second within window should skip
bash "$ROOT/scripts/webshell_method_hunt.sh"
count=$(wc -l <"$HUNT_TEST_LOG" | tr -d ' ')
test "$count" = "1" || { echo "FAIL: expected 1 run, got $count"; exit 1; }
# Force bypass
bash "$ROOT/scripts/webshell_method_hunt.sh" --force
count=$(wc -l <"$HUNT_TEST_LOG" | tr -d ' ')
test "$count" = "2" || { echo "FAIL: --force did not run"; exit 1; }
echo OK
