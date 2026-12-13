import importlib.util
import json
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "webshell_investigate", ROOT / "webshell_investigate.py"
)
mod = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(mod)
investigate = mod.investigate
alert_text = mod.alert_text
read_log_tail = mod.read_log_tail

FILE = "/www/wwwroot/blog/public/x.php"
T = datetime(2026, 11, 24, 3, 42, 11, tzinfo=timezone.utc)

_MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
           "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]


def _access_stamp(ts):
    if ts.tzinfo is None:
        ts = ts.replace(tzinfo=timezone.utc)
    offset = ts.utcoffset() or timedelta(0)
    total = int(offset.total_seconds())
    sign = "+" if total >= 0 else "-"
    total = abs(total)
    hours, minutes = divmod(total // 60, 60)
    return (
        f"{ts.day:02d}/{_MONTHS[ts.month - 1]}/{ts.year}:"
        f"{ts.strftime('%H:%M:%S')} {sign}{hours:02d}{minutes:02d}"
    )


def anchor():
    quarantine = T + timedelta(seconds=1)
    return {
        "incident_id": "20261124T034211Z_ab12cd34",
        "site_id": "blog",
        "file_path": FILE,
        "quarantine_path": "/var/quarantine/blog/x.php",
        "reason": "包含Webshell特征代码",
        "event_time": quarantine.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "project_dir": "/www/wwwroot/blog",
        "access_log": "/var/log/nginx/blog.access.log",
        "site_hosts": ["blog.example"],
        "access_is_global": False,
    }


def combined(ts, method, url, ip, status, host):
    stamp = _access_stamp(ts)
    return (
        f'{ip} - - [{stamp}] "{method} {url} HTTP/1.1" '
        f'{status} 100 "-" "ua" {host}'
    )


def audit_write(ts, exe, comm, uid, path, auid=None):
    msg = f"msg=audit({int(ts.timestamp())}.0:1)"
    auid_token = auid if auid is not None else "unset"
    syscall = (
        f'type=SYSCALL {msg}: success=yes exit=0 '
        f'auid={auid_token} uid={uid} comm="{comm}" exe="{exe}" '
        f'key="webshell_write"'
    )
    path_line = f'type=PATH {msg}: item=1 name="{path}" nametype=CREATE'
    return syscall + "\n" + path_line + "\n"


def auth_accepted(ts, user, ip):
    stamp = ts.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    return (
        f"{stamp} host sshd[1]: Accepted password for {user} "
        f"from {ip} port 22 ssh2"
    )


def auth_syslog(ts, user, ip):
    """Traditional syslog stamp: host-local wall clock, no timezone."""
    local = ts.astimezone()
    stamp = f"{_MONTHS[local.month - 1]} {local.day:2d} {local.strftime('%H:%M:%S')}"
    return (
        f"{stamp} host sshd[1]: Accepted password for {user} "
        f"from {ip} port 22 ssh2"
    )


def test_web_upload_high():
    timeline = investigate(anchor(), {
        "audit": audit_write(ts=T, exe="/usr/sbin/php-fpm", comm="php-fpm", uid="www-data", path=FILE),
        "access": combined(T, "POST", "/upload.php?x=1", "1.2.3.4", 200, "blog.example"),
        "auth": "",
    })
    assert timeline["entry"] == "web_upload"
    assert timeline["confidence"] == "high"
    assert timeline["actor"]["ip"] == "1.2.3.4"
    assert timeline["status"] == "ok"

def test_web_rce_prior_invokefunction():
    timeline = investigate(anchor(), {
        "audit": audit_write(ts=T, exe="/usr/sbin/php-fpm", comm="php-fpm", uid="www-data", path=FILE),
        "access": "\n".join([
            combined(T - timedelta(minutes=10), "GET", "/index.php?s=invokefunction", "1.2.3.4", 200, "blog.example"),
            combined(T, "POST", "/public/x.php", "1.2.3.4", 200, "blog.example"),
        ]),
    })
    assert timeline["entry"] == "web_rce"

def test_ssh_when_shell_and_accepted():
    timeline = investigate(anchor(), {
        "audit": audit_write(ts=T, exe="/bin/bash", comm="bash", uid="root", auid="root", path=FILE),
        "access": "",
        "auth": auth_accepted(T - timedelta(minutes=5), user="root", ip="9.9.9.9"),
    })
    assert timeline["entry"] == "ssh"
    assert timeline["confidence"] == "high"

def test_missing_audit_unique_post_is_medium_with_gap():
    timeline = investigate(anchor(), {
        "audit": None,
        "access": combined(T, "POST", "/up.php", "1.2.3.4", 200, "blog.example"),
        "auth": "",
    })
    assert any("审计" in g for g in timeline["gaps"])
    assert timeline["confidence"] == "medium"
    assert timeline["actor"]["ip"] == "1.2.3.4"

def test_bad_access_format_keeps_audit():
    timeline = investigate(anchor(), {
        "audit": audit_write(ts=T, exe="/usr/sbin/php-fpm", comm="php-fpm", uid="www-data", path=FILE),
        "access": "this is not a combined log\n",
        "auth": "",
    })
    assert any("无法解析" in g for g in timeline["gaps"])
    assert timeline["actor"]["exe"] == "/usr/sbin/php-fpm"

def test_alert_truncates_query_json_keeps_full_url():
    long_q = "a" * 400
    timeline = investigate(anchor(), {
        "audit": audit_write(ts=T, exe="/usr/sbin/php-fpm", comm="php-fpm", uid="www-data", path=FILE),
        "access": combined(T, "POST", f"/up.php?{long_q}", "1.2.3.4", 200, "blog.example"),
        "auth": "",
    })
    assert long_q in timeline["actor"]["url"]
    body = alert_text(timeline)
    assert "a" * 201 not in body
    assert "置信度: 高" in body

def test_relative_log_path_rejected(tmp_path):
    with pytest.raises(ValueError):
        read_log_tail("relative.log")

def test_global_log_without_hosts_marks_http_gap():
    anc = anchor()
    anc["access_is_global"] = True
    anc["site_hosts"] = []
    timeline = investigate(anc, {
        "audit": audit_write(ts=T, exe="/usr/sbin/php-fpm", comm="php-fpm", uid="www-data", path=FILE),
        "access": combined(T, "POST", "/up.php", "1.2.3.4", 200, "blog.example"),
        "auth": "",
    })
    assert any("无法区分站点" in g for g in timeline["gaps"])
    assert timeline["entry"] == "unknown"
    assert timeline["confidence"] == "low"
    assert timeline["actor"]["ip"] == ""


def test_syslog_local_accepted_is_ssh():
    when = T - timedelta(minutes=5)
    timeline = investigate(anchor(), {
        "audit": audit_write(ts=T, exe="/bin/bash", comm="bash", uid="root", auid="root", path=FILE),
        "access": "",
        "auth": auth_syslog(when, user="root", ip="9.9.9.9"),
    })
    assert timeline["entry"] == "ssh"
    assert timeline["actor"]["ip"] == "9.9.9.9"


def test_syslog_year_hint_uses_local_new_year():
    """Jan 1 local while UTC is still Dec 31 must stay inside the ssh window."""
    zone = timezone(timedelta(hours=8))
    local = datetime(2026, 1, 1, 0, 25, 0, tzinfo=zone)
    hint = local.astimezone(timezone.utc)
    line = (
        "Jan  1 00:25:00 host sshd[1]: Accepted password for root "
        "from 9.9.9.9 port 22 ssh2"
    )
    stamp = mod._parse_auth_time(line, hint, zone)
    write_at = hint
    assert write_at - timedelta(minutes=30) <= stamp <= write_at + timedelta(minutes=5)
    record = {"exe": "/bin/bash", "comm": "bash", "uid": "root", "auid": "root"}
    accepts = mod._matching_accepts(
        [{
            "ts": stamp,
            "user": "root",
            "ip": "9.9.9.9",
            "kind": "accepted",
            "summary": "",
        }],
        record,
        write_at,
    )
    assert mod._entry(record, accepts, [], [], False, True) == "ssh"


def test_two_gets_with_audit_hit_is_medium():
    timeline = investigate(anchor(), {
        "audit": audit_write(ts=T, exe="/usr/sbin/php-fpm", comm="php-fpm", uid="www-data", path=FILE),
        "access": "\n".join([
            combined(T - timedelta(seconds=5), "GET", "/a.php", "1.2.3.4", 200, "blog.example"),
            combined(T, "GET", "/b.php", "1.2.3.4", 200, "blog.example"),
        ]),
        "auth": "",
    })
    assert timeline["confidence"] == "medium"


def _timeline_for_access_file(directory: Path, earliest):
    directory.mkdir(parents=True, exist_ok=True)
    log_path = directory / "access.log"
    log_path.write_text(
        combined(earliest, "GET", "/a.php", "1.2.3.4", 200, "blog.example") + "\n",
        encoding="utf-8",
    )
    (directory / "access.log.1").write_text("rotated\n", encoding="utf-8")
    anc = anchor()
    anc["access_log"] = str(log_path)
    anchor_path = directory / "incident.anchor.json"
    output_path = directory / "timeline.json"
    anchor_path.write_text(json.dumps(anc), encoding="utf-8")
    code = mod.main(["--anchor", str(anchor_path), "--output", str(output_path)])
    body = output_path.read_text(encoding="utf-8") if output_path.exists() else ""
    assert code == 0, body
    return json.loads(body)


def test_rotated_gap_only_when_earliest_line_misses_lookback(tmp_path, monkeypatch):
    monkeypatch.setenv("WEBSHELL_INVESTIGATE_CONF", str(tmp_path / "investigate.conf"))
    (tmp_path / "investigate.conf").write_text("", encoding="utf-8")
    # Earliest line sits on the lookback start, so the retained file covers it.
    covered = _timeline_for_access_file(tmp_path / "covered", T - timedelta(minutes=30))
    assert "未读取已轮转日志" not in covered["gaps"]
    # Earliest line is after T-30min, so the retained file does not cover the window.
    missed = _timeline_for_access_file(tmp_path / "missed", T - timedelta(minutes=10))
    assert "未读取已轮转日志" in missed["gaps"]


def test_whitelist_track_summary_is_not_a_quarantine():
    data = anchor()
    data["reason"] = "白名单追踪"
    data["file_path"] = "/www/wwwroot/blog/public/uploads/a.jpg"
    data["quarantine_path"] = data["file_path"]
    timeline = investigate(data, {"audit": "", "access": "", "auth": ""})
    summaries = [
        event["summary"]
        for event in timeline["events"]
        if event["kind"] == "quarantine"
    ]
    assert summaries == ["白名单追踪 /www/wwwroot/blog/public/uploads/a.jpg"]

    manual = anchor()
    manual["reason"] = "手动追踪"
    manual["quarantine_path"] = manual["file_path"]
    manual_timeline = investigate(manual, {"audit": "", "access": "", "auth": ""})
    manual_summaries = [
        event["summary"]
        for event in manual_timeline["events"]
        if event["kind"] == "quarantine"
    ]
    assert manual_summaries == ["手动追踪 /www/wwwroot/blog/public/x.php"]


def test_remediations_web_upload_includes_nginx_deny():
    items = mod._remediations("web_upload", "/www/wwwroot/blog/public/uploads/a.php")
    ids = [x["id"] for x in items]
    assert "nginx_deny_upload_php" in ids
    assert "nginx_deny_prefix_php" in ids
    assert len(items) <= 6
    assert all("id" in x and "text" in x for x in items)


def test_remediations_ssh_cron_existing_shell_ids():
    ssh_ids = [x["id"] for x in mod._remediations("ssh", FILE)]
    assert "review_ssh_accept" in ssh_ids
    assert "review_write_privs" in ssh_ids

    cron_ids = [x["id"] for x in mod._remediations("cron", FILE)]
    assert "review_crontab" in cron_ids
    assert "nginx_deny_upload_php" in cron_ids

    shell_ids = [x["id"] for x in mod._remediations("existing_shell", FILE)]
    assert "hunt_existing_shell" in shell_ids
    assert "nginx_deny_upload_php" in shell_ids


def _suggestion_lines(body):
    lines = body.splitlines()
    start = lines.index("建议:")
    return lines[start + 1:]


def test_alert_text_includes_remediations():
    text = "Nginx：对可写目录 deny .php"
    body = alert_text({
        "status": "ok",
        "site_id": "blog",
        "file_path": FILE,
        "confidence": "high",
        "entry": "web_upload",
        "summary": "php-fpm 写入",
        "actor": {"ip": "1.2.3.4", "method": "POST", "url": "/up.php", "exe": "/usr/sbin/php-fpm", "uid": "www"},
        "gaps": [],
        "remediations": [{"id": "nginx_deny_upload_php", "text": text}],
    })
    assert _suggestion_lines(body) == [f"- {text}"]


def test_investigate_ok_timeline_has_remediations(tmp_path):
    timeline = investigate(anchor(), {
        "audit": audit_write(ts=T, exe="/usr/sbin/php-fpm", comm="php-fpm", uid="www-data", path=FILE),
        "access": combined(T, "POST", "/upload.php?x=1", "1.2.3.4", 200, "blog.example"),
        "auth": "",
    })
    assert timeline["status"] == "ok"
    assert "remediations" in timeline
    assert len(timeline["remediations"]) >= 1


def test_failed_timeline_has_generic_remediations():
    timeline = mod._failed_timeline(anchor(), "分析失败")
    ids = [item["id"] for item in timeline["remediations"]]
    assert "keep_quarantine_copy" in ids
    assert "nginx_entry_only_php" in ids
    assert "monitor_active" in ids
    assert len(timeline["remediations"]) <= 6


def test_failed_alert_text_includes_remediations():
    timeline = mod._failed_timeline(anchor(), "分析失败")
    body = alert_text(timeline)
    assert body.startswith("未能生成入侵时间线 [blog]\n")
    texts = [item["text"] for item in timeline["remediations"]]
    assert texts
    assert _suggestion_lines(body) == [f"- {text}" for text in texts]
    assert any("保留隔离副本" in text for text in texts)
