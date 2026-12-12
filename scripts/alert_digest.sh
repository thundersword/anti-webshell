#!/usr/bin/env bash
# Send one combined alert for quarantined whitelist disguise files.
# Quiet hours hold the queue. Outside them, a night backlog flushes at once
# and a daytime burst waits until uploads have been idle for 60 seconds.
set -euo pipefail

SPOOL="${WEBSHELL_DISGUISE_SPOOL:-/var/lib/webshell/alert-spool/disguise.jsonl}"
# Derive from WEBSHELL_CONFIG_ROOT when explicit paths are unset (no hardcoded /etc layout).
_config_parent() {
  local root="${WEBSHELL_CONFIG_ROOT:-}"
  root="${root%/}"
  if [ -z "$root" ]; then
    return 1
  fi
  if [ "$(basename "$root")" = "sites" ]; then
    dirname "$root"
  else
    printf '%s\n' "$root"
  fi
}
if [ -z "${WEBSHELL_ALERT_POLICY:-}" ]; then
  _parent="$(_config_parent)" || { echo "错误: 设置 WEBSHELL_ALERT_POLICY 或 WEBSHELL_CONFIG_ROOT" >&2; exit 1; }
  POLICY="${_parent}/alert-policy.conf"
else
  POLICY="$WEBSHELL_ALERT_POLICY"
fi
if [ -z "${WEBSHELL_CONTROLPLANE_ENV:-}" ]; then
  _parent="$(_config_parent)" || { echo "错误: 设置 WEBSHELL_CONTROLPLANE_ENV 或 WEBSHELL_CONFIG_ROOT" >&2; exit 1; }
  ENV_FILE="${_parent}/controlplane.env"
else
  ENV_FILE="$WEBSHELL_CONTROLPLANE_ENV"
fi
BURST="${WEBSHELL_DIGEST_BURST_SECS:-60}"
NOW_EPOCH="${WEBSHELL_DIGEST_NOW_EPOCH:-}"
DRY_RUN="${WEBSHELL_DIGEST_DRY_RUN:-}"
DRY_OUT="${WEBSHELL_DIGEST_OUT:-}"

if [ ! -s "$SPOOL" ]; then
    exit 0
fi

RESULT="$(mktemp)"
trap 'rm -f "$RESULT"' EXIT

SPOOL_PATH="$SPOOL" \
POLICY_PATH="$POLICY" \
BURST_SECS="$BURST" \
NOW_EPOCH="$NOW_EPOCH" \
RESULT_PATH="$RESULT" \
python3 - << 'PY'
import json
import os
from datetime import datetime

spool = os.environ["SPOOL_PATH"]
policy_path = os.environ["POLICY_PATH"]
burst = int(os.environ.get("BURST_SECS") or "60")
now_text = os.environ.get("NOW_EPOCH") or ""
now = int(now_text) if now_text.strip() else int(datetime.now().timestamp())

def minutes(text, default):
    try:
        hour, minute = text.split(":", 1)
        hour, minute = int(hour), int(minute)
    except (TypeError, ValueError):
        return default
    if 0 <= hour <= 23 and 0 <= minute <= 59:
        return hour * 60 + minute
    return default

start, end = 23 * 60, 7 * 60
if os.path.isfile(policy_path):
    for raw in open(policy_path, encoding="utf-8", errors="replace"):
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        value = value.strip().strip("'\"")
        if key.strip() == "QUIET_START":
            start = minutes(value, start)
        elif key.strip() == "QUIET_END":
            end = minutes(value, end)

def in_quiet(epoch):
    if start == end:
        return False
    local = datetime.fromtimestamp(int(epoch))
    minute = local.hour * 60 + local.minute
    if start < end:
        return start <= minute < end
    return minute >= start or minute < end

rows = []
if os.path.isfile(spool):
    for raw in open(spool, encoding="utf-8", errors="replace"):
        text = raw.strip()
        if not text:
            continue
        try:
            row = json.loads(text)
        except json.JSONDecodeError:
            continue
        if not isinstance(row, dict) or "epoch" not in row:
            continue
        rows.append(row)

def row_key(row):
    return f"{row.get('epoch')}|{row.get('incident_id')}|{row.get('file_path')}"

action = "hold"
send_rows = []
if not in_quiet(now):
    night = [row for row in rows if in_quiet(int(row["epoch"]))]
    day = [row for row in rows if not in_quiet(int(row["epoch"]))]
    send_rows.extend(night)
    if day and now - max(int(row["epoch"]) for row in day) >= burst:
        send_rows.extend(day)
    if send_rows:
        action = "send"

sites = []
for row in send_rows:
    site = row.get("site_id") or "未知"
    if site not in sites:
        sites.append(site)
lines = [
    "白名单伪装文件已隔离",
    f"文件数: {len(send_rows)}",
    f"站点数: {len(sites)}",
    "文件已隔离，请在事件列表查看详情。",
    "示例:",
]
for row in send_rows[:10]:
    lines.append(f"- {row.get('site_id') or '未知'} {row.get('file_path') or ''}")
extra = len(send_rows) - 10
if extra > 0:
    lines.append(f"另有 {extra} 个未列出")

payload = {
    "action": action,
    "body": "\n".join(lines) + ("\n" if lines else ""),
    "sent_keys": [row_key(row) for row in send_rows],
}
with open(os.environ["RESULT_PATH"], "w", encoding="utf-8") as handle:
    json.dump(payload, handle, ensure_ascii=False)
PY

action=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["action"])' "$RESULT")
if [ "$action" != "send" ]; then
    exit 0
fi

read_env_value() {
    local file=$1 key=$2 line k v
    [ -f "$file" ] || return 0
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            ''|\#*) continue ;;
        esac
        case "$line" in
            *=*) ;;
            *) continue ;;
        esac
        k="${line%%=*}"
        k="${k%"${k##*[![:space:]]}"}"
        k="${k#"${k%%[![:space:]]*}"}"
        if [ "$k" != "$key" ]; then
            continue
        fi
        v="${line#*=}"
        v="${v#"${v%%[![:space:]]*}"}"
        v="${v%"${v##*[![:space:]]}"}"
        case "$v" in
            \"*\") v="${v#\"}"; v="${v%\"}" ;;
            \'*\') v="${v#\'}"; v="${v%\'}" ;;
        esac
        printf '%s' "$v"
        return 0
    done < "$file"
}

EMAIL=$(read_env_value "$ENV_FILE" CONTROLPLANE_ALERT_EMAIL || true)
WECHAT=$(read_env_value "$ENV_FILE" CONTROLPLANE_WECHAT_WEBHOOK || true)
DINGTALK=$(read_env_value "$ENV_FILE" CONTROLPLANE_DINGTALK_WEBHOOK || true)
BODY=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["body"], end="")' "$RESULT")

send_ok=0
if [ "$DRY_RUN" = "1" ]; then
    if [ -n "$DRY_OUT" ]; then
        printf '%s' "$BODY" >"$DRY_OUT"
    else
        printf '%s' "$BODY"
    fi
    send_ok=1
else
    if [ -z "$EMAIL" ] && [ -z "$WECHAT" ] && [ -z "$DINGTALK" ]; then
        echo "伪装文件队列未发送：控制面未配置告警通道" >&2
        exit 0
    fi
    if [ -n "$EMAIL" ] && command -v mail >/dev/null 2>&1; then
        printf '%s' "$BODY" | mail -s "白名单伪装文件已隔离" "$EMAIL" && send_ok=1 || true
    fi
    if [ -n "$WECHAT" ]; then
        if curl -fsS "$WECHAT" \
            -H 'Content-Type: application/json' \
            -d "$(python3 -c 'import json,sys; print(json.dumps({"msgtype":"text","text":{"content":sys.stdin.read()}}))' <<<"$BODY")" \
            >/dev/null; then
            send_ok=1
        fi
    fi
    if [ -n "$DINGTALK" ]; then
        if curl -fsS "$DINGTALK" \
            -H 'Content-Type: application/json' \
            -d "$(python3 -c 'import json,sys; print(json.dumps({"msgtype":"text","text":{"content":sys.stdin.read()}}))' <<<"$BODY")" \
            >/dev/null; then
            send_ok=1
        fi
    fi
fi

if [ "$send_ok" != "1" ]; then
    echo "伪装文件汇总发送失败，队列保留" >&2
    exit 1
fi

SPOOL_PATH="$SPOOL" RESULT_PATH="$RESULT" python3 - << 'PY'
import fcntl
import json
import os

spool = os.environ["SPOOL_PATH"]
sent = set(json.load(open(os.environ["RESULT_PATH"], encoding="utf-8")).get("sent_keys") or [])
lock_path = spool + ".lock"
os.makedirs(os.path.dirname(spool) or ".", exist_ok=True)
with open(lock_path, "a", encoding="utf-8") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    kept = []
    if os.path.isfile(spool):
        for raw in open(spool, encoding="utf-8", errors="replace"):
            text = raw.strip()
            if not text:
                continue
            try:
                row = json.loads(text)
            except json.JSONDecodeError:
                kept.append(text)
                continue
            if not isinstance(row, dict):
                kept.append(text)
                continue
            key = f"{row.get('epoch')}|{row.get('incident_id')}|{row.get('file_path')}"
            if key in sent:
                continue
            kept.append(json.dumps(row, ensure_ascii=False))
    with open(spool, "w", encoding="utf-8") as handle:
        if kept:
            handle.write("\n".join(kept) + "\n")
    fcntl.flock(lock, fcntl.LOCK_UN)
PY
