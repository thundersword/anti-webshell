#!/usr/bin/env bash
# Quiet hours hold the disguise queue. Outside them, one digest covers the burst.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/scripts/alert_digest.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

POLICY="$TMP/policy.conf"
printf '%s\n' 'QUIET_START="23:00"' 'QUIET_END="07:00"' >"$POLICY"

epoch_at() {
  python3 -c 'import sys; from datetime import datetime; y,mo,d,h,mi,s=map(int, sys.argv[1:]); print(int(datetime(y, mo, d, h, mi, s).timestamp()))' "$@"
}

write_spool() {
  local dest=$1
  shift
  python3 - "$dest" "$@" << 'PY'
import json, sys
dest = sys.argv[1]
rows = []
args = sys.argv[2:]
# triples: epoch path site
i = 0
while i < len(args):
    rows.append({
        "site_id": args[i + 2],
        "file_path": args[i + 1],
        "quarantine_path": "/var/quarantine/x",
        "time": "2026-12-05 00:00:00",
        "epoch": int(args[i]),
        "incident_id": f"inc-{i}",
    })
    i += 3
with open(dest, "w", encoding="utf-8") as handle:
    for row in rows:
        handle.write(json.dumps(row, ensure_ascii=False) + "\n")
PY
}

run_digest() {
  local now=$1
  WEBSHELL_DISGUISE_SPOOL="$SPOOL" \
    WEBSHELL_ALERT_POLICY="$POLICY" \
    WEBSHELL_DIGEST_NOW_EPOCH="$now" \
    WEBSHELL_DIGEST_BURST_SECS=60 \
    WEBSHELL_DIGEST_DRY_RUN=1 \
    WEBSHELL_DIGEST_OUT="$OUT" \
    bash "$SCRIPT"
}

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

SPOOL="$TMP/night.jsonl"
OUT="$TMP/night.out"
night_a=$(epoch_at 2026 12 5 2 0 0)
night_b=$(epoch_at 2026 12 5 2 10 0)
quiet_now=$(epoch_at 2026 12 5 3 30 0)
write_spool "$SPOOL" "$night_a" "/up/a.jpg" "blog" "$night_b" "/up/b.jpg" "blog"
rm -f "$OUT"
run_digest "$quiet_now"
if [ -s "$OUT" ]; then
  fail "quiet hours sent a digest"
fi
[ "$(grep -c . "$SPOOL")" = "2" ] || fail "quiet hours dropped spool lines"

morning=$(epoch_at 2026 12 5 8 0 0)
run_digest "$morning"
[ -s "$OUT" ] || fail "morning digest was empty"
grep -q '文件数: 2' "$OUT" || fail "morning digest file count"
grep -q '/up/a.jpg' "$OUT" || fail "morning digest missing a.jpg"
grep -q '/up/b.jpg' "$OUT" || fail "morning digest missing b.jpg"
if [ -s "$SPOOL" ]; then
  fail "morning digest left spool lines"
fi

SPOOL="$TMP/fresh.jsonl"
OUT="$TMP/fresh.out"
rm -f "$OUT"
fresh_now=$(epoch_at 2026 12 5 10 0 40)
fresh_a=$(epoch_at 2026 12 5 10 0 0)
fresh_b=$(epoch_at 2026 12 5 10 0 20)
write_spool "$SPOOL" "$fresh_a" "/up/c.jpg" "blog" "$fresh_b" "/up/d.jpg" "blog"
run_digest "$fresh_now"
if [ -s "$OUT" ]; then
  fail "fresh daytime burst was sent"
fi
[ "$(grep -c . "$SPOOL")" = "2" ] || fail "fresh burst dropped spool lines"

SPOOL="$TMP/settled.jsonl"
OUT="$TMP/settled.out"
rm -f "$OUT"
settled_now=$(epoch_at 2026 12 5 10 2 0)
old_a=$(epoch_at 2026 12 5 10 0 0)
old_b=$(epoch_at 2026 12 5 10 0 10)
write_spool "$SPOOL" "$old_a" "/up/e.jpg" "blog" "$old_b" "/up/f.jpg" "shop"
run_digest "$settled_now"
grep -q '文件数: 2' "$OUT" || fail "settled digest file count"
grep -q '站点数: 2' "$OUT" || fail "settled digest site count"
grep -q '/up/e.jpg' "$OUT" || fail "settled digest missing e.jpg"
grep -q '/up/f.jpg' "$OUT" || fail "settled digest missing f.jpg"
# one body, not two messages
[ "$(grep -c '白名单伪装文件已隔离' "$OUT")" = "1" ] || fail "settled digest was not a single message"
if [ -s "$SPOOL" ]; then
  fail "settled digest left spool lines"
fi

echo OK
