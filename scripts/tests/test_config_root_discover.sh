#!/usr/bin/env bash
# CLI lock/unlock must resolve CONFIG_ROOT from engine.env without the env var.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/scripts/webshell_monitor.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/engine" "$TMP/sites" "$TMP/site" "$TMP/backup" "$TMP/quarantine"
cp "$SCRIPT" "$TMP/engine/webshell_monitor.sh"
chmod +x "$TMP/engine/webshell_monitor.sh"

printf '%s\n' "$TMP/site/.env" > "$TMP/sites/yunsheng.critical"
printf 'SAFE=1\n' > "$TMP/site/.env"
: >"$TMP/monitor.log"
cat > "$TMP/sites/yunsheng.conf" << EOF
SITE_ID="yunsheng"
PROJECT_DIR="$TMP/site"
LOG_FILE="$TMP/monitor.log"
BACKUP_DIR="$TMP/backup"
QUARANTINE_DIR="$TMP/quarantine"
CRITICAL_FILES_FILE="$TMP/sites/yunsheng.critical"
WHITELIST_DIRS_FILE=""
LOCK_CRITICAL_FILES="false"
AUTO_RESTORE="true"
EOF

cat > "$TMP/engine/engine.env" << EOF
WEBSHELL_CONFIG_ROOT=$TMP/sites
EOF

# Must succeed without WEBSHELL_CONFIG_ROOT in the environment.
env -u WEBSHELL_CONFIG_ROOT WEBSHELL_RELEASE_FLAG="$TMP/release" \
  "$TMP/engine/webshell_monitor.sh" --site yunsheng --unlock >/dev/null
[ -f "$TMP/release" ]
[ "$(env -u WEBSHELL_CONFIG_ROOT WEBSHELL_RELEASE_FLAG="$TMP/release" \
  "$TMP/engine/webshell_monitor.sh" --site yunsheng --release-status)" = "release" ]

# Missing engine.env and env var → clear error
rm -f "$TMP/engine/engine.env"
if env -u WEBSHELL_CONFIG_ROOT WEBSHELL_RELEASE_FLAG="$TMP/release" \
  "$TMP/engine/webshell_monitor.sh" --site yunsheng --unlock >/dev/null 2>"$TMP/err"; then
  echo "FAIL: expected unlock to fail without CONFIG_ROOT" >&2
  exit 1
fi
grep -q 'WEBSHELL_CONFIG_ROOT' "$TMP/err"

echo OK
