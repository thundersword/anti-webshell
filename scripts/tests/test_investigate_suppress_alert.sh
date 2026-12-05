#!/usr/bin/env bash
# A disguise anchor must log the timeline and must not push send_alert.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/scripts/webshell_investigate.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

HIDE="$TMP/bin"
mkdir -p "$HIDE"
for cmd in dirname pwd mktemp rm sed cat head cp python3; do
  src="$(command -v "$cmd")"
  ln -s "$src" "$HIDE/$cmd"
done
if command -v timeout >/dev/null 2>&1; then
  ln -s "$(command -v timeout)" "$HIDE/timeout"
fi

cat > "$HIDE/webshell_monitor.sh" << 'EOF'
#!/bin/sh
out="${ALERT_CAPTURE:?}"
mode="missing"
while [ $# -gt 0 ]; do
  case "$1" in
    --send-alert-file) mode="send"; shift 2 ;;
    --log-alert-file) mode="log"; shift 2 ;;
    *) shift ;;
  esac
done
printf '%s\n' "$mode" > "$out"
exit 0
EOF
chmod +x "$HIDE/webshell_monitor.sh"

printf '%s\n' 'DEFAULT_ACCESS_LOG=""' 'AUTH_LOG=""' 'AUDIT_LOG=""' > "$TMP/investigate.conf"

write_anchor() {
  local suppress=$1
  python3 - "$TMP/incident.anchor.json" "$suppress" << 'PY'
import json, sys
suppress = sys.argv[2] == "1"
payload = {
    "incident_id": "20261205T030000Z_abcd1234",
    "site_id": "blog",
    "file_path": "/www/wwwroot/blog/uploads/a.jpg",
    "quarantine_path": "/var/quarantine/a.jpg",
    "reason": "白名单伪装文件",
    "event_time": "2026-12-05T03:00:00Z",
    "access_log": "",
    "audit_log": "",
    "auth_log": "",
    "access_is_global": False,
    "site_hosts": [],
}
if suppress:
    payload["suppress_alert"] = True
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(payload, handle, ensure_ascii=False, indent=2)
    handle.write("\n")
PY
}

run_one() {
  local capture=$1
  ALERT_CAPTURE="$capture" \
    WEBSHELL_INVESTIGATE_CONF="$TMP/investigate.conf" \
    PATH="$HIDE:$PATH" \
    bash "$SCRIPT" --site blog --anchor "$TMP/incident.anchor.json"
}

write_anchor 1
run_one "$TMP/suppressed.txt"
[ "$(cat "$TMP/suppressed.txt")" = "log" ] || {
  echo "FAIL: suppress_alert mode=$(cat "$TMP/suppressed.txt")" >&2
  exit 1
}

write_anchor 0
run_one "$TMP/normal.txt"
[ "$(cat "$TMP/normal.txt")" = "send" ] || {
  echo "FAIL: normal mode=$(cat "$TMP/normal.txt")" >&2
  exit 1
}

echo OK
