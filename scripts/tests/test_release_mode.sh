#!/usr/bin/env bash
# unlock keeps sites from restoring/quarantining during deploy; lock records the new files.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/scripts/webshell_monitor.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/repo/backend" "$TMP/project" "$TMP/backup" "$TMP/sites"
printf '%s\n' "$TMP/repo" > "$TMP/watch"
printf '%s\n' "$TMP/repo/backend/app.py" > "$TMP/critical"
printf 'OLD\n' > "$TMP/repo/backend/app.py"
printf 'OLD\n' > "$TMP/backup/backend__app.py.backup"
cat > "$TMP/sites/controlplane.conf" << EOF
SITE_ID="controlplane"
PROJECT_DIR="$TMP/project"
LOG_FILE="$TMP/monitor.log"
BACKUP_DIR="$TMP/backup"
QUARANTINE_DIR="$TMP/quarantine"
WATCH_DIRS_FILE="$TMP/watch"
CRITICAL_FILES_FILE="$TMP/critical"
WHITELIST_DIRS_FILE="$TMP/empty"
LOCK_CRITICAL_FILES="false"
AUTO_RESTORE="true"
EOF

run_monitor() {
  WEBSHELL_CONFIG_ROOT="$TMP/sites" \
  WEBSHELL_RELEASE_FLAG="$TMP/release" \
    "$SCRIPT" --site controlplane "$@"
}

[ "$(run_monitor --release-status)" = "enforce" ]
run_monitor --unlock >/dev/null
[ -f "$TMP/release" ]
[ "$(run_monitor --release-status)" = "release" ]
printf 'NEW\n' > "$TMP/repo/backend/app.py"
run_monitor --lock >/dev/null
grep -q 'NEW' "$TMP/backup/backend__app.py.backup"
grep -q 'NEW' "$TMP/repo/backend/app.py"
[ ! -f "$TMP/release" ]
[ "$(run_monitor --release-status)" = "enforce" ]

# Regular site: unlock must enter release mode and skip AUTO_RESTORE on critical modify.
mkdir -p "$TMP/blog" "$TMP/blog_backup" "$TMP/blog_quarantine" "$TMP/blog_sites"
printf '%s\n' "$TMP/blog" > "$TMP/blog_watch"
printf '%s\n' "$TMP/blog/index.php" > "$TMP/blog_critical"
printf 'OLD\n' > "$TMP/blog/index.php"
printf 'OLD\n' > "$TMP/blog_backup/index.php.backup"
: > "$TMP/blog_monitor.log"
cat > "$TMP/blog_sites/blog.conf" << EOF
SITE_ID="blog"
PROJECT_DIR="$TMP/blog"
LOG_FILE="$TMP/blog_monitor.log"
BACKUP_DIR="$TMP/blog_backup"
QUARANTINE_DIR="$TMP/blog_quarantine"
WATCH_DIRS_FILE="$TMP/blog_watch"
CRITICAL_FILES_FILE="$TMP/blog_critical"
WHITELIST_DIRS_FILE="$TMP/empty"
LOCK_CRITICAL_FILES="false"
AUTO_RESTORE="true"
EOF

run_blog() {
  WEBSHELL_CONFIG_ROOT="$TMP/blog_sites" \
  WEBSHELL_RELEASE_FLAG="$TMP/blog_release" \
    "$SCRIPT" --site blog "$@"
}

[ "$(run_blog --release-status)" = "enforce" ]
run_blog --unlock >/dev/null
[ -f "$TMP/blog_release" ]
[ "$(run_blog --release-status)" = "release" ]

# Simulate inotify close_write during unlock: critical file must keep NEW content.
printf 'NEW\n' > "$TMP/blog/index.php"
WEBSHELL_CONFIG_ROOT="$TMP/blog_sites" \
WEBSHELL_RELEASE_FLAG="$TMP/blog_release" \
  "$SCRIPT" --site blog --self-test-release-modify "$TMP/blog/index.php" >/dev/null
grep -q 'NEW' "$TMP/blog/index.php"
grep -q 'OLD' "$TMP/blog_backup/index.php.backup"

run_blog --lock >/dev/null
grep -q 'NEW' "$TMP/blog_backup/index.php.backup"
[ ! -f "$TMP/blog_release" ]
[ "$(run_blog --release-status)" = "enforce" ]

echo OK
