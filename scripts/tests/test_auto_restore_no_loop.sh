#!/usr/bin/env bash
# AUTO_RESTORE must alert once; the restore cp must not re-trigger another alert.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

OUT="$("$ROOT/scripts/webshell_monitor.sh" --self-test-auto-restore-loop 2>&1)" || {
  echo "FAIL: --self-test-auto-restore-loop exited non-zero"
  echo "$OUT"
  exit 1
}

echo "$OUT" | grep -q "OK" || {
  echo "FAIL: expected OK in output"
  echo "$OUT"
  exit 1
}

echo "OK"
