#!/usr/bin/env bash
# CLI lock/unlock must resolve CONFIG_ROOT from engine.env / backend .env
# without the env var, and prefer a root that actually has the site conf.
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

# Stale engine.env (/etc-like empty dir) + real conf only in backend/.env path.
mkdir -p "$TMP/stale" "$TMP/real_sites" "$TMP/backend"
cp "$TMP/sites/yunsheng.conf" "$TMP/real_sites/yunsheng.conf"
cp "$TMP/sites/yunsheng.critical" "$TMP/real_sites/yunsheng.critical"
# Point critical file path inside the real conf copy
sed -i.bak "s|$TMP/sites/yunsheng.critical|$TMP/real_sites/yunsheng.critical|" \
  "$TMP/real_sites/yunsheng.conf"
rm -f "$TMP/real_sites/yunsheng.conf.bak"

cat > "$TMP/engine/engine.env" << EOF
WEBSHELL_CONFIG_ROOT=$TMP/stale
EOF
cat > "$TMP/backend/.env" << EOF
WEBSHELL_CONFIG_ROOT=$TMP/real_sites
EOF

env -u WEBSHELL_CONFIG_ROOT \
  WEBSHELL_BACKEND_DIR="$TMP/backend" \
  WEBSHELL_RELEASE_FLAG="$TMP/release2" \
  "$TMP/engine/webshell_monitor.sh" --site yunsheng --unlock >/dev/null
[ -f "$TMP/release2" ]

# Missing every candidate that contains the conf → clear error
rm -f "$TMP/engine/engine.env" "$TMP/backend/.env"
if env -u WEBSHELL_CONFIG_ROOT WEBSHELL_BACKEND_DIR= WEBSHELL_RELEASE_FLAG="$TMP/release" \
  "$TMP/engine/webshell_monitor.sh" --site yunsheng --unlock >/dev/null 2>"$TMP/err"; then
  echo "FAIL: expected unlock to fail without CONFIG_ROOT" >&2
  exit 1
fi
grep -q 'WEBSHELL_CONFIG_ROOT\|站点配置不存在' "$TMP/err"

echo OK
