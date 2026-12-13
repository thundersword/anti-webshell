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

# Quarantine-triggered residual scan embeds the incident timeline.
# Daily timer runs leave trigger unset. Zero hits must not raise an all-clear.
unset HUNT_ALERT_FAIL
: >"$HUNT_ALERT_LOG"
mkdir -p "$TMP/incidents/blog"
cat > "$TMP/incidents/blog/20261124T034211Z_ab12cd34.json" << 'EOF'
{
  "entry": "web_upload",
  "confidence": "high",
  "summary": "php-fpm 写入",
  "file_path": "/www/wwwroot/blog/public/uploads/a.php",
  "quarantine_path": "/var/quarantine/blog/a",
  "sha256": "abc",
  "reason": "临时规则",
  "actor": {"ip": "1.2.3.4"},
  "remediations": ["skip-me", {"id": "x", "text": "deny php"}, 1]
}
EOF
cat > "$TMP/bin/incident_method_hunt.sh" << 'EOF'
#!/usr/bin/env bash
echo "ran $* " >>"${HUNT_TEST_LOG:?}"
mkdir -p "$2"
echo '{"suspect_php":0,"content_ioc":0,"cross_site_md5_groups":0}' >"$2/summary.json"
printf '%s\n' '# original hunt' >"$2/REPORT.md"
EOF
chmod +x "$TMP/bin/incident_method_hunt.sh"
export HUNT_TRIGGER_INCIDENT_ID=20261124T034211Z_ab12cd34
export HUNT_TRIGGER_SITE_ID=blog
export WEBSHELL_INCIDENTS_DIR="$TMP/incidents"
export HUNT_OUT_SUFFIX=_trig
rm -f "$TMP/state/hunt.last_run"
mark=$(mktemp "$TMP/mark.XXXX")
bash "$ROOT/scripts/webshell_method_hunt.sh" --force
out=$(find "$TMP/log" -mindepth 1 -maxdepth 1 -type d -name '*_trig' -newer "$mark" | head -1)
test -n "$out" || { echo "FAIL: trigger hunt produced no output dir"; exit 1; }
python3 - "$out/summary.json" << 'PY'
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
assert d.get("purpose")=="residual_scan", d.get("purpose")
assert "活目录残留" in (d.get("purpose_note") or "")
assert "不含已隔离" in (d.get("residual_zero_note") or ""), d.get("residual_zero_note")
assert d["trigger"]["incident_id"]=="20261124T034211Z_ab12cd34"
assert d["trigger"]["site_id"]=="blog"
assert "timeline_path" in d["trigger"]
assert d["trigger"]["timeline_pending"] is False
assert d["trigger"]["incident_key"]["entry"]=="web_upload"
assert d["trigger"]["incident_key"]["remediations"]
print("trigger ok")
PY
grep -q '残留' "$out/REPORT.md"
grep -q '不含已隔离' "$out/REPORT.md"
grep -q '不代表本次无威胁' "$out/REPORT.md"
grep -q 'deny php' "$out/REPORT.md"
grep -q '# original hunt' "$out/REPORT.md"
test ! -f "$out/hit_alert.txt" || { echo "FAIL: zero residual scan sent an alert"; exit 1; }
test ! -s "$HUNT_ALERT_LOG" || { echo "FAIL: zero residual scan invoked monitor: $(cat "$HUNT_ALERT_LOG")"; exit 1; }

# Timer / no trigger env must not invent an incident.
unset HUNT_TRIGGER_INCIDENT_ID HUNT_TRIGGER_SITE_ID
export HUNT_OUT_SUFFIX=_timer
mark=$(mktemp "$TMP/mark.XXXX")
bash "$ROOT/scripts/webshell_method_hunt.sh" --force
out=$(find "$TMP/log" -mindepth 1 -maxdepth 1 -type d -name '*_timer' -newer "$mark" | head -1)
test -n "$out" || { echo "FAIL: timer hunt produced no output dir"; exit 1; }
python3 - "$out/summary.json" << 'PY'
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
assert d.get("purpose")=="residual_scan"
assert "trigger" not in d, d.get("trigger")
assert "不含已隔离" in (d.get("residual_zero_note") or "")
print("timer ok")
PY
grep -q '触发上下文' "$out/REPORT.md" && { echo "FAIL: timer report invented a trigger"; exit 1; }
test ! -f "$out/hit_alert.txt"

# Timeline not ready yet: pending, no invented key. Wait is configurable.
export HUNT_TRIGGER_INCIDENT_ID=missing_timeline
export HUNT_TRIGGER_SITE_ID=blog
export HUNT_TIMELINE_WAIT_SEC=0
export HUNT_OUT_SUFFIX=_pend
mark=$(mktemp "$TMP/mark.XXXX")
bash "$ROOT/scripts/webshell_method_hunt.sh" --force
out=$(find "$TMP/log" -mindepth 1 -maxdepth 1 -type d -name '*_pend' -newer "$mark" | head -1)
test -n "$out" || { echo "FAIL: pending hunt produced no output dir"; exit 1; }
python3 - "$out/summary.json" << 'PY'
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
assert d["trigger"]["timeline_pending"] is True, d["trigger"]
assert d["trigger"]["incident_key"] == {}
assert d["trigger"]["incident_id"]=="missing_timeline"
print("pending ok")
PY
grep -q '时间线生成后见 timeline_path' "$out/REPORT.md" || {
  echo "FAIL: pending report missing timeline hint: $(cat "$out/REPORT.md")"
  exit 1
}
unset HUNT_TIMELINE_WAIT_SEC

# Hit alerts are residual hits and name the triggering incident when present.
cat > "$TMP/bin/incident_method_hunt.sh" << 'EOF'
#!/usr/bin/env bash
echo "ran $* " >>"${HUNT_TEST_LOG:?}"
mkdir -p "$2"
echo '{"suspect_php":1,"content_ioc":0,"cross_site_md5_groups":0}' >"$2/summary.json"
printf '%s\n' '# original hunt' >"$2/REPORT.md"
EOF
chmod +x "$TMP/bin/incident_method_hunt.sh"
export HUNT_TRIGGER_INCIDENT_ID=20261124T034211Z_ab12cd34
export HUNT_TRIGGER_SITE_ID=blog
: >"$HUNT_ALERT_LOG"
export HUNT_OUT_SUFFIX=_hit
mark=$(mktemp "$TMP/mark.XXXX")
bash "$ROOT/scripts/webshell_method_hunt.sh" --force
out=$(find "$TMP/log" -mindepth 1 -maxdepth 1 -type d -name '*_hit' -newer "$mark" | head -1)
test -n "$out" || { echo "FAIL: hit hunt produced no output dir"; exit 1; }
grep -q '残留命中' "$out/hit_alert.txt" || {
  echo "FAIL: hit alert missing 残留命中: $(cat "$out/hit_alert.txt")"
  exit 1
}
grep -q '20261124T034211Z_ab12cd34' "$out/hit_alert.txt" || {
  echo "FAIL: hit alert missing incident_id: $(cat "$out/hit_alert.txt")"
  exit 1
}
python3 - "$out/summary.json" << 'PY'
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
assert d.get("residual_zero_note") in ("", None)
print("hits note ok")
PY
grep -q -- '--site blog --send-alert-file ' "$HUNT_ALERT_LOG"
grep -q 'skip-me' "$out/REPORT.md" && { echo "FAIL: non-dict remediation was rendered"; exit 1; }

# A non-object timeline must not abort enrich before residual hit alerts.
printf '%s\n' '[]' > "$TMP/incidents/blog/bad_timeline.json"
export HUNT_TRIGGER_INCIDENT_ID=bad_timeline
export HUNT_TRIGGER_SITE_ID=blog
export HUNT_OUT_SUFFIX=_badtl
: >"$HUNT_ALERT_LOG"
mark=$(mktemp "$TMP/mark.XXXX")
bash "$ROOT/scripts/webshell_method_hunt.sh" --force >"$TMP/badtl.out" 2>"$TMP/badtl.err"
out=$(find "$TMP/log" -mindepth 1 -maxdepth 1 -type d -name '*_badtl' -newer "$mark" | head -1)
test -n "$out" || { echo "FAIL: non-object timeline hunt produced no output dir"; exit 1; }
grep -q 'hunt: enrich failed' "$TMP/badtl.err" && {
  echo "FAIL: non-object timeline aborted enrich: $(cat "$TMP/badtl.err")"
  exit 1
}
grep -q '残留命中' "$out/hit_alert.txt" || {
  echo "FAIL: non-object timeline skipped hit alert: $(cat "$TMP/badtl.err") $(ls -la "$out")"
  exit 1
}
python3 - "$out/summary.json" << 'PY'
import json,sys
d=json.load(open(sys.argv[1],encoding="utf-8"))
assert d["trigger"]["timeline_pending"] is True, d["trigger"]
assert d["trigger"]["incident_key"] == {}, d["trigger"]
assert d.get("suspect_php")==1
print("non-object timeline ok")
PY
grep -q '时间线尚未就绪' "$out/REPORT.md" || {
  echo "FAIL: non-object timeline report not pending: $(cat "$out/REPORT.md")"
  exit 1
}
grep -q -- '--site blog --send-alert-file ' "$HUNT_ALERT_LOG" || {
  echo "FAIL: non-object timeline did not send residual hit alert: $(cat "$HUNT_ALERT_LOG")"
  exit 1
}

echo OK
