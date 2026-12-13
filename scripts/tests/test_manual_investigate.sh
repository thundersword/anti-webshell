#!/usr/bin/env bash
# Manual --investigate leaves the file in place; --quarantine isolates quietly.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/scripts/webshell_monitor.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/sites" "$TMP/www/uploads" "$TMP/outside" "$TMP/quarantine" "$TMP/backup" "$TMP/incidents"
printf 'x\n' > "$TMP/www/uploads/a.jpg"
printf 'y\n' > "$TMP/www/uploads/b.jpg"
printf 'z\n' > "$TMP/outside/c.jpg"
cat > "$TMP/sites/blog.conf" << EOF
SITE_ID="blog"
PROJECT_DIR="$TMP/www"
LOG_FILE="$TMP/blog.log"
QUARANTINE_DIR="$TMP/quarantine"
BACKUP_DIR="$TMP/backup"
ALERT_EMAIL=""
WECHAT_WEBHOOK=""
DINGTALK_WEBHOOK=""
send_alert() {
    {
        echo '---ALERT---'
        echo "\$1"
        echo "\$2"
    } >> "$TMP/alerts.log"
}
EOF

run_investigate() {
  WEBSHELL_CONFIG_ROOT="$TMP/sites" \
  WEBSHELL_INVESTIGATE_DRY_RUN=1 \
  WEBSHELL_INCIDENTS_DIR="$TMP/incidents" \
  WEBSHELL_INVESTIGATE_COMMAND_LOG="$TMP/commands.log" \
    "$SCRIPT" --site blog "$@"
}

OUT="$(run_investigate --investigate "$TMP/www/uploads/a.jpg")"
printf '%s\n' "$OUT" > "$TMP/track.out"
grep -q "手动追踪: $TMP/www/uploads/a.jpg incident=" "$TMP/track.out"
grep -q '^incident=' "$TMP/track.out"
[ -f "$TMP/www/uploads/a.jpg" ]
INCIDENT="$(sed -n 's/^incident=//p' "$TMP/track.out" | head -n 1)"
ANCHOR="$TMP/incidents/blog/${INCIDENT}.anchor.json"
grep -q "$TMP/www/uploads/a.jpg" "$ANCHOR"
python3 - "$ANCHOR" "$TMP/www/uploads/a.jpg" << 'PY'
import json, sys
anchor = json.load(open(sys.argv[1], encoding="utf-8"))
assert anchor["file_path"] == sys.argv[2]
assert anchor["quarantine_path"] == sys.argv[2]
assert anchor["reason"] == "手动追踪"
PY
grep -q 'systemd-run' "$TMP/commands.log" && { echo "FAIL: dry-run called systemd-run"; exit 1; }
grep -q 'dry-run' "$TMP/commands.log"
grep -q 'webshell_method_hunt.sh' "$TMP/commands.log" && { echo "FAIL: track-only launched method hunt"; exit 1; }

if run_investigate --investigate "$TMP/outside/c.jpg" >"$TMP/outside.out" 2>"$TMP/outside.err"; then
  echo "FAIL: path outside the site was accepted" >&2
  exit 1
fi
grep -q '文件不在监控目录内' "$TMP/outside.err"

if run_investigate --investigate uploads/a.jpg >/dev/null 2>"$TMP/rel.err"; then
  echo "FAIL: relative path was accepted" >&2
  exit 1
fi
grep -q '必须是绝对路径' "$TMP/rel.err"

: >"$TMP/alerts.log"
BEFORE="$(wc -l < "$TMP/commands.log" | tr -d ' ')"
OUT="$(run_investigate --investigate "$TMP/www/uploads/b.jpg" --quarantine)"
printf '%s\n' "$OUT" > "$TMP/quarantine.out"
grep -q "文件已隔离: $TMP/www/uploads/b.jpg" "$TMP/quarantine.out"
grep -q '^incident=' "$TMP/quarantine.out"
[ ! -f "$TMP/www/uploads/b.jpg" ]
[ "$(find "$TMP/quarantine" -type f | wc -l | tr -d ' ')" -ge 1 ]
AFTER="$(wc -l < "$TMP/commands.log" | tr -d ' ')"
[ "$((AFTER - BEFORE))" -eq 2 ]
tail -n +"$((BEFORE + 1))" "$TMP/commands.log" | grep -q 'webshell_investigate.sh'
tail -n +"$((BEFORE + 1))" "$TMP/commands.log" | grep -q 'webshell_method_hunt.sh'
grep -q 'systemd-run' "$TMP/commands.log" && { echo "FAIL: dry-run called systemd-run"; exit 1; }
if [ -s "$TMP/alerts.log" ]; then
  echo "FAIL: manual quarantine should not send_alert" >&2
  cat "$TMP/alerts.log" >&2
  exit 1
fi
Q_INCIDENT="$(sed -n 's/^incident=//p' "$TMP/quarantine.out" | head -n 1)"
tail -n +"$((BEFORE + 1))" "$TMP/commands.log" | grep -q "HUNT_TRIGGER_INCIDENT_ID=${Q_INCIDENT}" || {
  echo "FAIL: dry-run hunt log missing trigger incident id" >&2
  tail -n +"$((BEFORE + 1))" "$TMP/commands.log" >&2
  exit 1
}
Q_ANCHOR="$TMP/incidents/blog/${Q_INCIDENT}.anchor.json"
python3 - "$Q_ANCHOR" << 'PY'
import json, sys
anchor = json.load(open(sys.argv[1], encoding="utf-8"))
assert anchor.get("suppress_alert") is True, anchor
assert anchor["reason"] == "手动隔离并追踪"
PY

echo OK
