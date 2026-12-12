"""Global alert channels (email / wechat / dingtalk)."""

from __future__ import annotations

import os
import re
from pathlib import Path

from ..models import AlertConfig, Site, db
from .site_sync import sync_site

CHANNEL_TYPES = ("email", "wechat", "dingtalk")
_HHMM = re.compile(r"^([01]\d|2[0-3]):([0-5]\d)$")
DEFAULT_QUIET_START = "23:00"
DEFAULT_QUIET_END = "07:00"


def ensure_global_alert_rows() -> list[AlertConfig]:
    rows = {
        r.type: r
        for r in AlertConfig.query.filter(AlertConfig.site_pk.is_(None)).all()
        if r.type in CHANNEL_TYPES
    }
    if len(rows) == 3:
        return [rows[t] for t in CHANNEL_TYPES]

    # Seed each channel from the first site that has that channel (scan all sites).
    email = wechat = dingtalk = ""
    for site in Site.query.order_by(Site.id.asc()).all():
        if not email and site.alert_email:
            email = site.alert_email or ""
        if not wechat and site.wechat_webhook:
            wechat = site.wechat_webhook or ""
        if not dingtalk and site.dingtalk_webhook:
            dingtalk = site.dingtalk_webhook or ""
        if email and wechat and dingtalk:
            break

    seeds_data = {
        "email": ("alert_email", email),
        "wechat": ("webhook_url", wechat),
        "dingtalk": ("webhook_url", dingtalk),
    }
    out = []
    for typ in CHANNEL_TYPES:
        if typ in rows:
            out.append(rows[typ])
            continue
        field, value = seeds_data[typ]
        kwargs = {"site_pk": None, "type": typ, "enabled": bool(value)}
        kwargs[field] = value or None
        row = AlertConfig(**kwargs)
        db.session.add(row)
        out.append(row)
    # Drop legacy per-site alert_config rows from consideration (delete)
    AlertConfig.query.filter(AlertConfig.site_pk.isnot(None)).delete(
        synchronize_session=False
    )
    db.session.commit()
    return out


def get_global_alert_values() -> dict[str, str]:
    ensure_global_alert_rows()
    values = {"alert_email": "", "wechat_webhook": "", "dingtalk_webhook": ""}
    for row in AlertConfig.query.filter(AlertConfig.site_pk.is_(None)).all():
        if row.type == "email":
            values["alert_email"] = (row.alert_email or "") if row.enabled else ""
        elif row.type == "wechat":
            values["wechat_webhook"] = (row.webhook_url or "") if row.enabled else ""
        elif row.type == "dingtalk":
            values["dingtalk_webhook"] = (row.webhook_url or "") if row.enabled else ""
    return values


def _controlplane_env_path() -> Path | None:
    explicit = os.environ.get("WEBSHELL_CONTROLPLANE_ENV", "").strip()
    if explicit:
        return Path(explicit)
    config_root = os.environ.get("WEBSHELL_CONFIG_ROOT", "").strip()
    if not config_root:
        try:
            from flask import current_app

            config_root = (current_app.config.get("WEBSHELL_CONFIG_ROOT") or "").strip()
        except Exception:  # noqa: BLE001
            config_root = ""
    if not config_root:
        return None
    root = Path(config_root)
    parent = root.parent if root.name == "sites" else root
    return parent / "controlplane.env"


def _patch_controlplane_env(values: dict[str, str]) -> bool:
    env_path = _controlplane_env_path()
    if env_path is None:
        return False
    # In dry-run / missing parent, skip
    if not env_path.parent.exists() and not os.environ.get("WEBSHELL_DRY_RUN"):
        try:
            env_path.parent.mkdir(parents=True, exist_ok=True)
        except OSError:
            return False
    if os.environ.get("WEBSHELL_DRY_RUN") and not env_path.parent.exists():
        return False
    lines = []
    if env_path.exists():
        lines = env_path.read_text(encoding="utf-8", errors="replace").splitlines()
    mapping = {
        "CONTROLPLANE_ALERT_EMAIL": values["alert_email"],
        "CONTROLPLANE_WECHAT_WEBHOOK": values["wechat_webhook"],
        "CONTROLPLANE_DINGTALK_WEBHOOK": values["dingtalk_webhook"],
    }
    keys = set(mapping)
    out = []
    for line in lines:
        key = line.split("=", 1)[0].strip() if "=" in line and not line.strip().startswith("#") else ""
        if key in keys:
            out.append(f'{key}="{mapping[key]}"')
            keys.discard(key)
        else:
            out.append(line)
    for key in keys:
        out.append(f'{key}="{mapping[key]}"')
    try:
        env_path.write_text("\n".join(out) + "\n", encoding="utf-8")
        return True
    except OSError:
        return False


def alert_policy_path() -> Path:
    explicit = os.environ.get("WEBSHELL_ALERT_POLICY", "").strip()
    if explicit:
        return Path(explicit)
    config_root = os.environ.get("WEBSHELL_CONFIG_ROOT", "").strip()
    if not config_root:
        try:
            from flask import current_app

            config_root = (current_app.config.get("WEBSHELL_CONFIG_ROOT") or "").strip()
        except Exception:  # noqa: BLE001
            config_root = ""
    if not config_root:
        raise RuntimeError("WEBSHELL_ALERT_POLICY or WEBSHELL_CONFIG_ROOT is required")
    root = Path(config_root)
    parent = root.parent if root.name == "sites" else root
    return parent / "alert-policy.conf"


def _hhmm(value: str) -> str | None:
    text = (value or "").strip()
    if not _HHMM.match(text):
        return None
    return text


def validate_quiet_window(start: str, end: str) -> tuple[str, str] | None:
    parsed_start = _hhmm(start)
    parsed_end = _hhmm(end)
    if not parsed_start or not parsed_end or parsed_start == parsed_end:
        return None
    return parsed_start, parsed_end


def read_alert_policy() -> dict[str, str]:
    start, end = DEFAULT_QUIET_START, DEFAULT_QUIET_END
    path = alert_policy_path()
    if path.is_file():
        for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            parsed = _hhmm(value.strip().strip("'\""))
            if key.strip() == "QUIET_START" and parsed:
                start = parsed
            elif key.strip() == "QUIET_END" and parsed:
                end = parsed
    if start == end:
        return {"quiet_start": DEFAULT_QUIET_START, "quiet_end": DEFAULT_QUIET_END}
    return {"quiet_start": start, "quiet_end": end}


def write_alert_policy(start: str, end: str) -> bool:
    window = validate_quiet_window(start, end)
    if window is None:
        return False
    path = alert_policy_path()
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(
            f'QUIET_START="{window[0]}"\nQUIET_END="{window[1]}"\n',
            encoding="utf-8",
        )
        return True
    except OSError:
        return False


def apply_global_alerts() -> dict:
    values = get_global_alert_values()
    sites_ok = 0
    for site in Site.query.order_by(Site.id.asc()).all():
        site.alert_email = values["alert_email"]
        site.wechat_webhook = values["wechat_webhook"]
        site.dingtalk_webhook = values["dingtalk_webhook"]
        db.session.commit()
        ok, _ = sync_site(site, restart=True)
        if ok:
            sites_ok += 1
    cp = _patch_controlplane_env(values)
    # Re-render controlplane if renderer exists (best-effort)
    from ..executor import get_executor_for_node
    import shutil
    import subprocess

    install_dir = os.environ.get("WEBSHELL_INSTALL_DIR", "").strip()
    if not install_dir:
        try:
            from flask import current_app

            install_dir = (current_app.config.get("WEBSHELL_INSTALL_DIR") or "").strip()
        except Exception:  # noqa: BLE001
            install_dir = ""
    render = Path(install_dir) / "render_controlplane.sh" if install_dir else Path()
    if cp and render.exists() and not os.environ.get("WEBSHELL_DRY_RUN"):
        subprocess.run([str(render)], check=False, capture_output=True, text=True)
        get_executor_for_node("local").restart_site("controlplane")
    return {"sites_updated": sites_ok, "controlplane_env": cp}