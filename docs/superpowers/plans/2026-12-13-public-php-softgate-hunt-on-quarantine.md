# public PHP Soft-Gate + Hunt-on-Quarantine Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Soft-allow empty/non-PHP public creates (CRMEB `.thumb.php`), re-check on `close_write`, and after any successful quarantine asynchronously run `incident_method_hunt.sh` with a host-wide ≥2h interval shared with the daily timer.

**Architecture:** Extend `webshell_monitor.sh` with a shared “executable signal” helper used by create soft-gate and `handle_modify`. Add `launch_method_hunt_if_due` (flock + stamp file) called from `quarantine_file` and from the cross-site hunt systemd unit via a thin wrapper script that also alerts on non-zero hunt hits.

**Tech Stack:** Bash, systemd (`systemd-run --scope`, oneshot service/timer), existing `incident_method_hunt.sh` / `summary.json`.

**Spec:** `docs/superpowers/specs/2026-12-13-public-php-softgate-hunt-on-quarantine-design.md`

## Global Constraints

- No basename allowlist for `.thumb.php` / `.sess.php`.
- Soft-allow never triggers hunt; only successful `quarantine_file` does (plus the daily timer path through the same launcher).
- Host stamp `/var/lib/webshell/hunt.last_run` (Unix seconds); `HUNT_MIN_INTERVAL_SEC` default `7200`; flock before read/write.
- Stamp is shared with `webshell-cross-site-hunt.service` / timer.
- `PUBLIC_PHP_QUARANTINE_DELAY` default becomes `2` (self-tests may set `0`).
- Executable signal: non-empty AND (`<?php` OR `<?=` OR `<script language="php"` case-insensitive) OR existing `match_content_rules` PHP IOC hit.
- Whitelist still does not exempt `is_new_public_php`.
- Critical-file restore in `handle_modify` stays first after shared early-outs.
- Do not merge hunt output into incident timeline JSON.
- Existing `investigate.conf` is not rewritten on install; missing hunt keys use code defaults.
- Control plane API/UI unchanged.

## File map

| File | Responsibility |
|------|----------------|
| `scripts/webshell_monitor.sh` | `public_php_has_executable_signal`, soft-gate create, close_write public PHP, `launch_method_hunt_if_due`, hook in `quarantine_file`, extend `--self-test-public-php` |
| `scripts/webshell_method_hunt.sh` | flock launcher + run hunt + optional hit alert via `--send-alert-file` |
| `scripts/systemd/webshell-cross-site-hunt.service` | Call wrapper instead of raw hunt |
| `scripts/manage_sites.sh` | Install wrapper; optional commented defaults only when creating new `investigate.conf` |
| `scripts/README.md` | Document soft-gate + hunt-on-quarantine |
| `docs/HARDENING_FROM_INCIDENT_2026-12.md` | One-line note on quarantine-triggered hunt + 2h |

---

### Task 1: Executable-signal helper + soft-gate on create

**Files:**
- Modify: `scripts/webshell_monitor.sh` (`PUBLIC_PHP_QUARANTINE_DELAY` default, new helper near `is_new_public_php`, `handle_create` public-php branch, `run_self_test_public_php`)
- Test: `scripts/webshell_monitor.sh --self-test-public-php` (invoked as today)

**Interfaces:**
- Produces: `public_php_has_executable_signal <abs_path>` → exit 0 if quarantine-worthy content, 1 otherwise (missing/unreadable → 1).
- Consumes: `match_content_rules`, `is_new_public_php`, existing create alert dedupe.

- [ ] **Step 1: Extend the failing self-test cases first**

In `run_self_test_public_php`, after the existing `shell.php` with `<?php` case still expects quarantine, add:

```bash
    : >"$LOG_FILE"
    : >"$self_test_alerts_log"
    empty="$PROJECT_DIR/public/statics/poster/.thumb.php"
    mkdir -p "$(dirname "$empty")"
    : >"$empty"
    handle_create "$empty"
    if [ ! -f "$empty" ]; then
        fail "empty public php was quarantined"
        return 1
    fi
    if ! grep -q "软放行" "$LOG_FILE"; then
        fail "empty public php missing soft-allow log"
        return 1
    fi
    if grep -q '^---ALERT---' "$self_test_alerts_log"; then
        fail "empty public php sent quarantine alert"
        return 1
    fi

    : >"$LOG_FILE"
    : >"$self_test_alerts_log"
    binaryish="$PROJECT_DIR/public/statics/poster/.sess.php"
    printf 'JFIF\x00\x01not-php\n' >"$binaryish"
    handle_create "$binaryish"
    if [ ! -f "$binaryish" ]; then
        fail "non-php-marker public file was quarantined"
        return 1
    fi
```

Keep all existing cases that write `<?php ...` expecting quarantine.

- [ ] **Step 2: Run self-test — expect FAIL on empty soft-allow**

Run:

```bash
bash scripts/webshell_monitor.sh --self-test-public-php
```

Expected: `FAIL: empty public php was quarantined` (or missing soft-allow log).

- [ ] **Step 3: Implement helper + soft-gate**

1. Change default near top of `webshell_monitor.sh`:

```bash
PUBLIC_PHP_QUARANTINE_DELAY="${PUBLIC_PHP_QUARANTINE_DELAY:-2}"
```

2. Add after `is_new_public_php`:

```bash
# Exit 0 when public-PHP temporary rule should quarantine based on content.
public_php_has_executable_signal() {
    local file=$1
    local sz
    [ -f "$file" ] || return 1
    [ -r "$file" ] || return 1
    sz=$(wc -c <"$file" | tr -d ' ')
    if [ "${sz:-0}" -gt 0 ] && grep -qiE '<\?php|<\?=|<script[[:space:]]+language=["'\'']?php["'\'']?' "$file" 2>/dev/null; then
        return 0
    fi
    if match_content_rules "$file"; then
        return 0
    fi
    return 1
}
```

3. Replace the quarantine-always body inside `handle_create`’s `is_new_public_php` block with:

```bash
    if is_new_public_php "$file"; then
        log_message "WARNING" "临时规则命中，public目录新增PHP: $file"
        sleep "$PUBLIC_PHP_QUARANTINE_DELAY"
        if [ ! -f "$file" ]; then
            return 0
        fi
        if ! public_php_has_executable_signal "$file"; then
            log_message "INFO" "public PHP 创建已软放行，等待写入再判: $file"
            return 0
        fi
        local reason="临时规则: public目录新增PHP文件"
        if should_send_create_alert "$file"; then
            quarantine_file "$file" "$reason"
            mark_create_alert_sent "$file"
        else
            quarantine_file "$file" "$reason" "no_alert"
        fi
        return 0
    fi
```

- [ ] **Step 4: Re-run self-test — expect PASS**

```bash
bash scripts/webshell_monitor.sh --self-test-public-php
```

Expected: `OK`

- [ ] **Step 5: Commit**

```bash
git add scripts/webshell_monitor.sh
git commit -m "$(cat <<'EOF'
feat: soft-allow empty public PHP creates until content appears

EOF
)"
```

---

### Task 2: close_write re-check for public PHP

**Files:**
- Modify: `scripts/webshell_monitor.sh` (`handle_modify`, `run_self_test_public_php`)

**Interfaces:**
- Consumes: `is_new_public_php` path predicates (reuse function on existing files — it only checks path+ext+flag, not create-ness), `public_php_has_executable_signal`, `quarantine_file`
- Produces: close_write quarantine reason `临时规则: public目录PHP写入含可执行内容`

- [ ] **Step 1: Add failing self-test for soft-allow then write**

Append inside `run_self_test_public_php` before `rm -rf "$tmp"`:

```bash
    : >"$LOG_FILE"
    : >"$self_test_alerts_log"
    QUARANTINE_PUBLIC_PHP="true"
    follow="$PROJECT_DIR/public/statics/poster/.thumb2.php"
    mkdir -p "$(dirname "$follow")"
    : >"$follow"
    handle_create "$follow"
    if [ ! -f "$follow" ]; then
        fail "follow-up setup: empty file was quarantined on create"
        return 1
    fi
    printf '<?php echo 1;\n' >"$follow"
    handle_modify "$follow"
    if [ -f "$follow" ]; then
        fail "public php write after soft-allow was not quarantined"
        return 1
    fi
    if ! grep -q "public目录PHP写入含可执行内容" "$LOG_FILE"; then
        fail "missing close_write quarantine reason"
        return 1
    fi
```

- [ ] **Step 2: Run self-test — expect FAIL**

```bash
bash scripts/webshell_monitor.sh --self-test-public-php
```

Expected: `FAIL: public php write after soft-allow was not quarantined`

- [ ] **Step 3: Implement `handle_modify` branch**

After the critical-file loop in `handle_modify` (and after the same early-outs as today), before the function ends:

```bash
    if is_new_public_php "$file" && [ -f "$file" ] && public_php_has_executable_signal "$file"; then
        local reason="临时规则: public目录PHP写入含可执行内容"
        log_message "WARNING" "临时规则命中，public目录PHP写入: $file"
        if should_send_create_alert "$file"; then
            quarantine_file "$file" "$reason"
            mark_create_alert_sent "$file"
        else
            quarantine_file "$file" "$reason" "no_alert"
        fi
        return 0
    fi
```

Note: `is_new_public_php` already gates on `QUARANTINE_PUBLIC_PHP` and path/ext — reuse it for close_write without a second flag.

- [ ] **Step 4: Re-run self-test — expect PASS**

```bash
bash scripts/webshell_monitor.sh --self-test-public-php
```

Expected: `OK`

- [ ] **Step 5: Commit**

```bash
git add scripts/webshell_monitor.sh
git commit -m "$(cat <<'EOF'
feat: quarantine public PHP on close_write after soft-allow

EOF
)"
```

---

### Task 3: Host-wide hunt launcher with 2h interval

**Files:**
- Create: `scripts/webshell_method_hunt.sh`
- Create: `scripts/tests/test_method_hunt_throttle.sh`
- Modify: `scripts/webshell_monitor.sh` (`launch_method_hunt_if_due`, call from `quarantine_file`)
- Modify: `scripts/systemd/webshell-cross-site-hunt.service`
- Modify: `scripts/manage_sites.sh` (copy + chmod wrapper on install)

**Interfaces:**
- Produces:
  - `webshell_method_hunt.sh [--force]` — reads env/`investigate.conf` for `HUNT_ON_QUARANTINE`, `HUNT_MIN_INTERVAL_SEC`, `HUNT_ALERT_ON_HITS`; uses `WEBSHELL_HUNT_STATE_DIR` (default `/var/lib/webshell`), stamp `hunt.last_run`, lock `hunt.lock`; writes out under `/var/log/webshell/cross-site-hunt/<ts>_q` (or `_timer` when `HUNT_OUT_SUFFIX` set).
  - `launch_method_hunt_if_due` in monitor: if `HUNT_ON_QUARANTINE` is not `false`, `systemd-run` the wrapper (respect `WEBSHELL_INVESTIGATE_DRY_RUN` / command log like investigate).
- Consumes: `incident_method_hunt.sh`, optional `webshell_monitor.sh --send-alert-file` for hits.

- [ ] **Step 1: Write failing throttle test**

Create `scripts/tests/test_method_hunt_throttle.sh`:

```bash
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
echo OK
```

- [ ] **Step 2: Run test — expect FAIL (missing script)**

```bash
bash scripts/tests/test_method_hunt_throttle.sh
```

Expected: cannot find `webshell_method_hunt.sh` or FAIL first hunt.

- [ ] **Step 3: Implement `scripts/webshell_method_hunt.sh`**

```bash
#!/usr/bin/env bash
set -euo pipefail
FORCE=0
[ "${1:-}" = "--force" ] && FORCE=1

SCRIPT_HOME="$(cd "$(dirname "$0")" && pwd)"
STATE_DIR="${WEBSHELL_HUNT_STATE_DIR:-/var/lib/webshell}"
STAMP="$STATE_DIR/hunt.last_run"
LOCK="$STATE_DIR/hunt.lock"
LOG_ROOT="${HUNT_LOG_ROOT:-/var/log/webshell/cross-site-hunt}"
INSTALL_DIR="${WEBSHELL_INSTALL_DIR:-$SCRIPT_HOME}"
CONF="${WEBSHELL_INVESTIGATE_CONF:-/etc/webshell-monitor/investigate.conf}"

HUNT_ON_QUARANTINE=true
HUNT_MIN_INTERVAL_SEC=7200
HUNT_ALERT_ON_HITS=true
if [ -f "$CONF" ]; then
  # shellcheck disable=SC1090
  set -a
  # parse KEY=VAL lines only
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

mkdir -p "$STATE_DIR" "$LOG_ROOT"
exec 9>"$LOCK"
if ! flock -n 9; then
  echo "hunt: another hunt launcher holds the lock; skip"
  exit 0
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

if [ "${HUNT_ALERT_ON_HITS}" = "true" ] && [ -f "$out/summary.json" ]; then
  python3 - "$out/summary.json" "$out" <<'PY' || true
import json, sys, pathlib
p = pathlib.Path(sys.argv[1])
data = json.loads(p.read_text(encoding="utf-8"))
hits = int(data.get("suspect_php") or 0) + int(data.get("content_ioc") or 0) + int(data.get("cross_site_md5_groups") or 0)
if hits <= 0:
    raise SystemExit(0)
body = (
    f"跨站狩猎发现命中\n"
    f"suspect_php={data.get('suspect_php')}\n"
    f"content_ioc={data.get('content_ioc')}\n"
    f"cross_site_md5_groups={data.get('cross_site_md5_groups')}\n"
    f"报告: {sys.argv[2]}\n"
)
alert = pathlib.Path(sys.argv[2]) / "hit_alert.txt"
alert.write_text("🚨 跨站狩猎命中\n" + body, encoding="utf-8")
print(alert)
PY
  alert_file="$out/hit_alert.txt"
  if [ -f "$alert_file" ] && [ -x "$INSTALL_DIR/webshell_monitor.sh" ]; then
    # Prefer controlplane site if present; else skip site-bound send
    "$INSTALL_DIR/webshell_monitor.sh" --site controlplane --send-alert-file "$alert_file" 2>/dev/null \
      || "$INSTALL_DIR/webshell_monitor.sh" --send-alert-file "$alert_file" 2>/dev/null \
      || true
  fi
fi
```

Adjust `--send-alert-file` invocation to match the real CLI (`--site` may be required — copy the pattern from `webshell_investigate.sh`).

- [ ] **Step 4: Wire monitor + systemd + install**

In `webshell_monitor.sh`:

```bash
launch_method_hunt_if_due() {
    [ "${HUNT_ON_QUARANTINE:-true}" = "false" ] && return 0
    if [ "${WEBSHELL_INVESTIGATE_DRY_RUN:-}" = "1" ]; then
        record_investigate_command "dry-run ${SCRIPT_HOME}/webshell_method_hunt.sh"
        log_message "INFO" "方法狩猎 dry-run"
        return 0
    fi
    log_message "INFO" "尝试启动方法狩猎（主机级≥2h限流）"
    systemd-run --scope --collect \
        --unit="webshell-method-hunt-$(date +%s)" \
        "$SCRIPT_HOME/webshell_method_hunt.sh" &
    return 0
}
```

At end of successful path in `quarantine_file` (after `launch_investigation`), call `launch_method_hunt_if_due || true`.

Load `HUNT_ON_QUARANTINE` from investigate conf inside `load_investigate_settings` or read defaults in the launcher only (wrapper is source of truth for interval; monitor only gates with `HUNT_ON_QUARANTINE`).

Update `scripts/systemd/webshell-cross-site-hunt.service`:

```ini
ExecStart=/bin/bash -c 'export HUNT_OUT_SUFFIX=_timer; exec @WEBSHELL_INSTALL_DIR@/webshell_method_hunt.sh --force'
```

Wait — daily timer must also respect 2h vs quarantine-triggered runs. Spec: **shared stamp, interval applies**. So the **timer must NOT use `--force`**. Use:

```ini
ExecStart=@WEBSHELL_INSTALL_DIR@/webshell_method_hunt.sh
Environment=HUNT_OUT_SUFFIX=_timer
```

(`install_unit_template` must still substitute `@WEBSHELL_INSTALL_DIR@`. If Environment line needs install-time rewrite, keep `ExecStart=/bin/bash -c 'export HUNT_OUT_SUFFIX=_timer; exec @WEBSHELL_INSTALL_DIR@/webshell_method_hunt.sh'` without `--force`.)

In `manage_sites.sh` `cmd_install`, next to `incident_method_hunt.sh`:

```bash
cp "$SCRIPT_HOME/webshell_method_hunt.sh" "$INSTALL_DIR/"
chmod +x "$INSTALL_DIR/webshell_method_hunt.sh"
```

Optional: when `prepare_investigate_conf` creates a **new** file, append:

```bash
HUNT_ON_QUARANTINE=true
HUNT_MIN_INTERVAL_SEC=7200
HUNT_ALERT_ON_HITS=true
```

Do not modify existing conf files.

- [ ] **Step 5: Run throttle test — expect PASS**

```bash
bash scripts/tests/test_method_hunt_throttle.sh
```

Expected: `OK`

Add a monitor dry-run assertion in `run_self_test_public_php` (or a tiny new self-test): after quarantining a `<?php` public file with `WEBSHELL_INVESTIGATE_DRY_RUN=1`, `commands.log` contains `webshell_method_hunt.sh`.

- [ ] **Step 6: Commit**

```bash
git add scripts/webshell_method_hunt.sh scripts/tests/test_method_hunt_throttle.sh \
  scripts/webshell_monitor.sh scripts/systemd/webshell-cross-site-hunt.service \
  scripts/manage_sites.sh
git commit -m "$(cat <<'EOF'
feat: run method hunt after quarantine with 2h host throttle

EOF
)"
```

---

### Task 4: Docs

**Files:**
- Modify: `scripts/README.md` (临时规则 paragraph ~line 149)
- Modify: `docs/HARDENING_FROM_INCIDENT_2026-12.md` (checklist / hunt bullet)

- [ ] **Step 1: Update README temporary-rule text**

Replace the temporary-rule paragraph so it states:

- create: delay (default 2s) then soft-allow if no PHP open tag / IOC; quarantine if signal present
- close_write: same signal → quarantine
- whitelist does not exempt
- `QUARANTINE_PUBLIC_PHP=false` still disables the whole rule

Add a short subsection: quarantine成功后异步 `webshell_method_hunt.sh`，与每日 timer 共用 `/var/lib/webshell/hunt.last_run`，默认间隔 7200s；命中才告警。

- [ ] **Step 2: Hardening doc one-liner**

Note that hunt-on-quarantine replaces “only manual/timer hunt” for post-isolation sweeps, still 2h-capped.

- [ ] **Step 3: Commit**

```bash
git add scripts/README.md docs/HARDENING_FROM_INCIDENT_2026-12.md
git commit -m "$(cat <<'EOF'
docs: describe public PHP soft-gate and hunt-on-quarantine

EOF
)"
```

---

## Spec coverage (self-review)

| Spec item | Task |
|-----------|------|
| Soft-gate create empty / no PHP marker | Task 1 |
| Default delay 2s | Task 1 |
| close_write follow-up quarantine | Task 2 |
| No basename allowlist | Tasks 1–2 (not added) |
| Hunt after successful quarantine | Task 3 |
| ≥2h host stamp + flock | Task 3 |
| Share stamp with daily timer | Task 3 (no `--force` on timer) |
| Alert only on hunt hits | Task 3 |
| Conf keys + defaults without rewriting existing conf | Task 3 |
| Docs | Task 4 |
| Self-tests | Tasks 1–3 |

**Placeholder scan:** none intentional.  
**Consistency:** stamp path `/var/lib/webshell/hunt.last_run`, wrapper `webshell_method_hunt.sh`, reason strings fixed in Tasks 1–2.
