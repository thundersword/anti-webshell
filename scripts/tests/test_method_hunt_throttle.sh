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

# Timer layout: WEBSHELL_CONFIG_ROOT is .../sites and investigate.conf sits in
# the parent. A fresh stamp must skip using that file's interval (99999),
# which the built-in default of 7200 would not name.
mkdir -p "$TMP/sites"
cat > "$TMP/investigate.conf" << EOF
HUNT_ON_QUARANTINE=true
HUNT_MIN_INTERVAL_SEC=99999
HUNT_ALERT_ON_HITS=false
EOF
unset WEBSHELL_INVESTIGATE_CONF
export WEBSHELL_CONFIG_ROOT="$TMP/sites"
printf '%s\n' "$(date +%s)" >"$TMP/state/hunt.last_run"
skip_out=$(bash "$ROOT/scripts/webshell_method_hunt.sh")
printf '%s\n' "$skip_out" | grep -Eq 'hunt: skip \(interval [0-9]+s < 99999s\)' || {
  echo "FAIL: parent investigate.conf not applied: ${skip_out}"
  exit 1
}
count=$(wc -l <"$HUNT_TEST_LOG" | tr -d ' ')
test "$count" = "2" || { echo "FAIL: parent-conf skip still ran hunt (count=$count)"; exit 1; }

# Hit alerts use HUNT_ALERT_SITE_ID, then controlplane, then the first site conf.
cat > "$TMP/alert-investigate.conf" << EOF
HUNT_ON_QUARANTINE=true
HUNT_MIN_INTERVAL_SEC=7200
HUNT_ALERT_ON_HITS=true
EOF
export WEBSHELL_INVESTIGATE_CONF="$TMP/alert-investigate.conf"
export HUNT_ALERT_LOG="$TMP/alerts.log"
: >"$HUNT_ALERT_LOG"
cat > "$TMP/bin/incident_method_hunt.sh" << 'EOF'
#!/usr/bin/env bash
echo "ran $* " >>"${HUNT_TEST_LOG:?}"
mkdir -p "$2"
echo '{"suspect_php":1,"content_ioc":0,"cross_site_md5_groups":0}' >"$2/summary.json"
EOF
chmod +x "$TMP/bin/incident_method_hunt.sh"
cat > "$TMP/bin/webshell_monitor.sh" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${HUNT_ALERT_LOG:?}"
if [ "${HUNT_ALERT_FAIL:-}" = "1" ]; then
  exit 1
fi
exit 0
EOF
chmod +x "$TMP/bin/webshell_monitor.sh"
export PATH="$TMP/bin:${PATH}"

printf 'SITE_ID="blog"\n' >"$TMP/sites/blog.conf"
printf 'SITE_ID="controlplane"\n' >"$TMP/sites/controlplane.conf"
export HUNT_ALERT_SITE_ID=blog
bash "$ROOT/scripts/webshell_method_hunt.sh" --force
grep -q -- '--site blog --send-alert-file ' "$HUNT_ALERT_LOG" || {
  echo "FAIL: HUNT_ALERT_SITE_ID=blog was not used: $(cat "$HUNT_ALERT_LOG")"
  exit 1
}

: >"$HUNT_ALERT_LOG"
export HUNT_ALERT_SITE_ID=missing
bash "$ROOT/scripts/webshell_method_hunt.sh" --force
grep -q -- '--site controlplane --send-alert-file ' "$HUNT_ALERT_LOG" || {
  echo "FAIL: missing site id did not fall back to controlplane: $(cat "$HUNT_ALERT_LOG")"
  exit 1
}

rm -f "$TMP/sites"/*.conf
printf 'SITE_ID="zeta"\n' >"$TMP/sites/zeta.conf"
: >"$HUNT_ALERT_LOG"
unset HUNT_ALERT_SITE_ID
bash "$ROOT/scripts/webshell_method_hunt.sh" --force
grep -q -- '--site zeta --send-alert-file ' "$HUNT_ALERT_LOG" || {
  echo "FAIL: first site conf was not used: $(cat "$HUNT_ALERT_LOG")"
  exit 1
}

printf 'SITE_ID="blog"\n' >"$TMP/sites/blog.conf"
export HUNT_ALERT_SITE_ID=blog
export HUNT_ALERT_FAIL=1
set +e
bash "$ROOT/scripts/webshell_method_hunt.sh" --force >"$TMP/fail.out" 2>"$TMP/fail.err"
fail_status=$?
set -e
test "$fail_status" -ne 0 || { echo "FAIL: alert send failure exited 0"; exit 1; }
grep -q 'hunt: failed to send hit alert' "$TMP/fail.err" || {
  echo "FAIL: alert send failure missing stderr: $(cat "$TMP/fail.err")"
  exit 1
}
err_file=$(find "$TMP/log" -name hit_alert_error.txt -print | head -n 1)
test -n "$err_file" || { echo "FAIL: hit_alert_error.txt was not written"; exit 1; }
grep -q 'hunt: failed to send hit alert' "$err_file" || {
  echo "FAIL: hit_alert_error.txt missing failure note"
  exit 1
}

echo OK
