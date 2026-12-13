#!/usr/bin/env bash
# Host-wide method hunt. Quarantine launches and the daily timer share
# hunt.last_run so any two runs stay at least HUNT_MIN_INTERVAL_SEC apart.
set -euo pipefail
FORCE=0
[ "${1:-}" = "--force" ] && FORCE=1

SCRIPT_HOME="$(cd "$(dirname "$0")" && pwd)"
STATE_DIR="${WEBSHELL_HUNT_STATE_DIR:-/var/lib/webshell}"
STAMP="$STATE_DIR/hunt.last_run"
LOCK="$STATE_DIR/hunt.lock"
LOG_ROOT="${HUNT_LOG_ROOT:-/var/log/webshell/cross-site-hunt}"
INSTALL_DIR="${WEBSHELL_INSTALL_DIR:-$SCRIPT_HOME}"
DEFAULT_SITES_DIR="/etc/webshell-monitor/sites"

# Same layout as load_investigate_settings / config_parent_dir: the timer sets
# WEBSHELL_CONFIG_ROOT to the sites directory, and install writes investigate.conf
# in that directory's parent when the root is named "sites".
resolve_investigate_conf() {
  if [ -n "${WEBSHELL_INVESTIGATE_CONF:-}" ]; then
    printf '%s\n' "$WEBSHELL_INVESTIGATE_CONF"
    return 0
  fi
  if [ -n "${WEBSHELL_CONFIG_ROOT:-}" ]; then
    local root="${WEBSHELL_CONFIG_ROOT%/}"
    if [ "$(basename "$root")" = "sites" ]; then
      printf '%s\n' "$(dirname "$root")/investigate.conf"
    else
      printf '%s\n' "${root}/investigate.conf"
    fi
    return 0
  fi
  printf '%s\n' "/etc/webshell-monitor/investigate.conf"
}

sites_config_root() {
  if [ -n "${WEBSHELL_CONFIG_ROOT:-}" ]; then
    printf '%s\n' "${WEBSHELL_CONFIG_ROOT%/}"
  else
    printf '%s\n' "$DEFAULT_SITES_DIR"
  fi
}

# HUNT_ALERT_SITE_ID (quarantine launcher) if that conf exists; else
# controlplane; else the first *.conf in the sites directory.
resolve_hunt_alert_site() {
  local root=$1
  local conf
  if [ -n "${HUNT_ALERT_SITE_ID:-}" ] && [ -f "${root}/${HUNT_ALERT_SITE_ID}.conf" ]; then
    printf '%s\n' "$HUNT_ALERT_SITE_ID"
    return 0
  fi
  if [ -f "${root}/controlplane.conf" ]; then
    printf '%s\n' "controlplane"
    return 0
  fi
  for conf in "$root"/*.conf; do
    if [ -f "$conf" ]; then
      basename "$conf" .conf
      return 0
    fi
  done
  return 1
}

note_hit_alert_failure() {
  local msg=$1
  local dest=$2
  echo "$msg" >&2
  printf '%s\n' "$msg" >>"$dest" || true
}

CONF="$(resolve_investigate_conf)"

HUNT_ON_QUARANTINE=true
HUNT_MIN_INTERVAL_SEC=7200
HUNT_ALERT_ON_HITS=true
if [ -f "$CONF" ]; then
  # shellcheck disable=SC1090
  set -a
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      \#*|'') continue ;;
      HUNT_ON_QUARANTINE=*|HUNT_MIN_INTERVAL_SEC=*|HUNT_ALERT_ON_HITS=*)
        key=${line%%=*}; val=${line#*=}; val=${val%\"}; val=${val#\"}; val=${val%\'}; val=${val#\'}
        printf -v "$key" '%s' "$val"
        ;;
    esac
  done <"$CONF"
  set +a
fi
# Interval and hit alerts live here. The monitor decides whether quarantine
# should call us (HUNT_ON_QUARANTINE); the daily timer always calls us.
: "${HUNT_ON_QUARANTINE:=true}"

mkdir -p "$STATE_DIR" "$LOG_ROOT"
exec 9>"$LOCK"
if command -v flock >/dev/null 2>&1; then
  if ! flock -n 9; then
    echo "hunt: another hunt launcher holds the lock; skip"
    exit 0
  fi
elif command -v python3 >/dev/null 2>&1; then
  # Darwin has no util-linux flock. Lock the same fd; it stays held because
  # this shell keeps fd 9 open after python exits.
  if ! python3 -c 'import fcntl, sys
try:
    fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
except OSError:
    sys.exit(1)
' 9>&9; then
    echo "hunt: another hunt launcher holds the lock; skip"
    exit 0
  fi
else
  echo "hunt: flock unavailable; continuing without a lock" >&2
fi

now=$(date +%s)
if [ "$FORCE" != "1" ] && [ -f "$STAMP" ]; then
  last=$(tr -d ' \n' <"$STAMP" || true)
  if [[ "${last:-}" =~ ^[0-9]+$ ]] && [ $((now - last)) -lt "${HUNT_MIN_INTERVAL_SEC}" ]; then
    echo "hunt: skip (interval $((now - last))s < ${HUNT_MIN_INTERVAL_SEC}s)"
    exit 0
  fi
fi

# Occupy the interval before the long scan
printf '%s\n' "$now" >"$STAMP"

suffix="${HUNT_OUT_SUFFIX:-_q}"
ts=$(date +%Y%m%d_%H%M%S)
out="$LOG_ROOT/${ts}${suffix}"
"$INSTALL_DIR/incident_method_hunt.sh" --out "$out"

# Purpose and optional quarantine trigger are hunt metadata, not scan results.
# A failure here must not skip residual hit alerts that follow.
python3 - "$out" <<'PY' || echo "hunt: enrich failed" >&2
import json, os, sys, time
from pathlib import Path

out = Path(sys.argv[1])
summary_path = out / "summary.json"
report_path = out / "REPORT.md"
data = {}
if summary_path.is_file():
    loaded = json.loads(summary_path.read_text(encoding="utf-8"))
    if isinstance(loaded, dict):
        data = loaded
data["purpose"] = "residual_scan"
data["purpose_note"] = (
    "活目录残留/横向巡检，不是本次手法分析。"
    "手法与基础加固以 incident 时间线为准。"
)
zero = (
    int(data.get("suspect_php") or 0)
    + int(data.get("content_ioc") or 0)
    + int(data.get("cross_site_md5_groups") or 0)
) == 0
data["residual_zero_note"] = (
    "扫描不含已隔离文件；全 0 不代表本次无威胁。" if zero else ""
)

inc = os.environ.get("HUNT_TRIGGER_INCIDENT_ID") or ""
site = os.environ.get("HUNT_TRIGGER_SITE_ID") or ""
if inc and site:
    root = Path(os.environ.get("WEBSHELL_INCIDENTS_DIR") or "/var/lib/webshell/incidents")
    tpath = root / site / f"{inc}.json"
    try:
        wait_sec = int(os.environ.get("HUNT_TIMELINE_WAIT_SEC") or "8")
    except ValueError:
        wait_sec = 8
    if wait_sec < 0:
        wait_sec = 0
    pending = True
    key = {}
    deadline = time.monotonic() + wait_sec
    while True:
        if tpath.is_file():
            try:
                tl = json.loads(tpath.read_text(encoding="utf-8"))
                if not isinstance(tl, dict):
                    # Present but not a timeline object: pending, empty key.
                    break
                pending = False
                actor = tl.get("actor") or {}
                rems = tl.get("remediations") or []
                key = {
                    "entry": tl.get("entry"),
                    "confidence": tl.get("confidence"),
                    "summary": tl.get("summary"),
                    "file_path": tl.get("file_path"),
                    "quarantine_path": tl.get("quarantine_path"),
                    "sha256": tl.get("sha256"),
                    "reason": tl.get("reason"),
                    "actor": actor if isinstance(actor, dict) else {},
                    "remediations": rems if isinstance(rems, list) else [],
                }
                break
            except (OSError, json.JSONDecodeError):
                pass
        if time.monotonic() >= deadline:
            break
        time.sleep(min(1.0, max(0.0, deadline - time.monotonic())))
    data["trigger"] = {
        "incident_id": inc,
        "site_id": site,
        "timeline_path": str(tpath),
        "timeline_pending": pending,
        "incident_key": key,
    }
else:
    data.pop("trigger", None)

summary_path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")

extra = ["\n## 0. 报告定位\n", f"\n- purpose: `{data['purpose']}`\n", f"- {data['purpose_note']}\n"]
if data.get("residual_zero_note"):
    extra.append(f"- **{data['residual_zero_note']}**\n")
if data.get("trigger"):
    tr = data["trigger"]
    extra += [
        "\n## 触发上下文（手法见时间线）\n",
        f"\n- incident_id: `{tr['incident_id']}`\n",
        f"- timeline_path: `{tr['timeline_path']}`\n",
    ]
    if tr.get("timeline_pending"):
        extra.append("- 时间线尚未就绪（pending）；时间线生成后见 timeline_path\n")
    else:
        ik = tr.get("incident_key") or {}
        extra.append(f"- entry: `{ik.get('entry')}` confidence: `{ik.get('confidence')}`\n")
        extra.append(f"- summary: {ik.get('summary')}\n")
        extra.append("\n### 基础加固（来自时间线）\n\n")
        rems = ik.get("remediations") or []
        if isinstance(rems, list):
            for item in rems:
                if not isinstance(item, dict):
                    continue
                text = item.get("text") or ""
                if text:
                    extra.append(f"- {text}\n")
text = report_path.read_text(encoding="utf-8") if report_path.is_file() else ""
report_path.write_text("".join(extra) + "\n" + text, encoding="utf-8")
PY

if [ "${HUNT_ALERT_ON_HITS}" = "true" ] && [ -f "$out/summary.json" ]; then
  python3 - "$out/summary.json" "$out" <<'PY' || true
import json, sys, pathlib
p = pathlib.Path(sys.argv[1])
data = json.loads(p.read_text(encoding="utf-8"))
hits = int(data.get("suspect_php") or 0) + int(data.get("content_ioc") or 0) + int(data.get("cross_site_md5_groups") or 0)
if hits <= 0:
    raise SystemExit(0)
trigger = data.get("trigger") or {}
incident_id = trigger.get("incident_id") if isinstance(trigger, dict) else ""
body = (
    f"跨站狩猎残留命中\n"
    f"suspect_php={data.get('suspect_php')}\n"
    f"content_ioc={data.get('content_ioc')}\n"
    f"cross_site_md5_groups={data.get('cross_site_md5_groups')}\n"
)
if incident_id:
    body += f"incident_id={incident_id}\n"
body += f"报告: {sys.argv[2]}\n"
alert = pathlib.Path(sys.argv[2]) / "hit_alert.txt"
alert.write_text("🚨 跨站狩猎残留命中\n" + body, encoding="utf-8")
print(alert)
PY
  alert_file="$out/hit_alert.txt"
  if [ -f "$alert_file" ]; then
    # Prefer PATH so a test can stub the monitor. Installed units are not on
    # PATH and keep using the sibling script. --site is required. The monitor
    # invocation has no incident-id argument; a quarantine trigger puts
    # incident_id in the alert body. Quarantine passes HUNT_ALERT_SITE_ID;
    # otherwise use controlplane, then whichever site conf exists.
    sites_root="$(sites_config_root)"
    if ! resolved="$(resolve_hunt_alert_site "$sites_root")"; then
      note_hit_alert_failure \
        "hunt: no site conf for hit alert under ${sites_root} (HUNT_ALERT_SITE_ID=${HUNT_ALERT_SITE_ID:-unset})" \
        "$out/hit_alert_error.txt"
      exit 1
    fi
    monitor="$INSTALL_DIR/webshell_monitor.sh"
    if monitor_on_path=$(command -v webshell_monitor.sh 2>/dev/null); then
      monitor="$monitor_on_path"
    fi
    if ! WEBSHELL_CONFIG_ROOT="$sites_root" \
        "$monitor" --site "$resolved" --send-alert-file "$alert_file"; then
      note_hit_alert_failure \
        "hunt: failed to send hit alert via site ${resolved} (${alert_file})" \
        "$out/hit_alert_error.txt"
      exit 1
    fi
  fi
fi
