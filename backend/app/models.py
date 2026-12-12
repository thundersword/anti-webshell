from datetime import datetime, timezone

from flask_sqlalchemy import SQLAlchemy
from werkzeug.security import check_password_hash, generate_password_hash

db = SQLAlchemy()


def utcnow():
    return datetime.now(timezone.utc).replace(tzinfo=None)


class User(db.Model):
    __tablename__ = "users"

    id = db.Column(db.Integer, primary_key=True)
    username = db.Column(db.String(50), unique=True, nullable=False)
    password_hash = db.Column(db.String(255), nullable=False)
    role = db.Column(db.String(20), default="operator", nullable=False)
    created_at = db.Column(db.DateTime, default=utcnow)

    def set_password(self, password: str) -> None:
        # pbkdf2 for broader OpenSSL / older macOS Python compatibility
        self.password_hash = generate_password_hash(password, method="pbkdf2:sha256")

    def check_password(self, password: str) -> bool:
        return check_password_hash(self.password_hash, password)

    def to_dict(self):
        return {
            "id": self.id,
            "username": self.username,
            "role": self.role,
        }


class Node(db.Model):
    """Execution node. Default local; reserved for multi-host agents."""

    __tablename__ = "nodes"

    id = db.Column(db.String(64), primary_key=True)  # e.g. local
    name = db.Column(db.String(100), nullable=False)
    kind = db.Column(db.String(20), default="local")  # local | agent
    endpoint = db.Column(db.String(500))
    token_hint = db.Column(db.String(64))
    created_at = db.Column(db.DateTime, default=utcnow)

    def to_dict(self):
        return {
            "id": self.id,
            "name": self.name,
            "kind": self.kind,
            "endpoint": self.endpoint,
        }


class Site(db.Model):
    __tablename__ = "sites"

    id = db.Column(db.Integer, primary_key=True)
    site_id = db.Column(db.String(64), unique=True, nullable=False)
    name = db.Column(db.String(100), nullable=False)
    project_dir = db.Column(db.String(500), nullable=False)
    profile = db.Column(db.String(50), default="thinkphp", nullable=False)
    node_id = db.Column(db.String(64), db.ForeignKey("nodes.id"), default="local")
    auto_restore = db.Column(db.Boolean, default=True)
    lock_critical_files = db.Column(db.Boolean, default=True)
    track_whitelist = db.Column(db.Boolean, default=False)
    alert_email = db.Column(db.String(200))
    wechat_webhook = db.Column(db.String(500))
    dingtalk_webhook = db.Column(db.String(500))
    access_log = db.Column(db.String(500))
    site_hosts = db.Column(db.String(500))
    enabled = db.Column(db.Boolean, default=True)
    sync_status = db.Column(db.String(20), default="pending")  # pending|synced|error
    sync_message = db.Column(db.Text)
    created_at = db.Column(db.DateTime, default=utcnow)
    updated_at = db.Column(db.DateTime, default=utcnow, onupdate=utcnow)

    critical_files = db.relationship(
        "CriticalFile", backref="site", cascade="all, delete-orphan", lazy="dynamic"
    )
    whitelist_dirs = db.relationship(
        "WhitelistDir", backref="site", cascade="all, delete-orphan", lazy="dynamic"
    )

    @staticmethod
    def _is_global_shared_access_log(path: str) -> bool:
        p = (path or "").rstrip("/")
        if not p:
            return False
        if p in ("/var/log/nginx/access.log", "/var/log/apache2/access.log"):
            return True
        # Bare access.log under nginx/apache trees (not /www/wwwlogs/<host>.log)
        if p.endswith("/access.log") and "/www/wwwlogs/" not in p:
            return True
        return False

    def timeline_available(self) -> bool:
        access = (self.access_log or "").strip()
        if not access:
            return False
        hosts = (self.site_hosts or "").strip()
        if self._is_global_shared_access_log(access) and not hosts:
            return False
        return True

    def to_dict(self, include_lists=False):
        data = {
            "id": self.id,
            "site_id": self.site_id,
            "name": self.name,
            "project_dir": self.project_dir,
            "profile": self.profile,
            "node_id": self.node_id,
            "auto_restore": self.auto_restore,
            "lock_critical_files": bool(self.lock_critical_files),
            "track_whitelist": bool(self.track_whitelist),
            "alert_email": self.alert_email,
            "wechat_webhook": self.wechat_webhook,
            "dingtalk_webhook": self.dingtalk_webhook,
            "access_log": self.access_log,
            "site_hosts": self.site_hosts,
            "timeline_available": self.timeline_available(),
            "enabled": self.enabled,
            "sync_status": self.sync_status,
            "sync_message": self.sync_message,
            "created_at": self.created_at.isoformat() if self.created_at else None,
            "updated_at": self.updated_at.isoformat() if self.updated_at else None,
        }
        if include_lists:
            data["critical_files"] = [c.to_dict() for c in self.critical_files]
            data["whitelist_dirs"] = [w.to_dict() for w in self.whitelist_dirs]
        return data


class CriticalFile(db.Model):
    __tablename__ = "critical_files"

    id = db.Column(db.Integer, primary_key=True)
    site_pk = db.Column(db.Integer, db.ForeignKey("sites.id"), nullable=False)
    file_path = db.Column(db.String(500), nullable=False)
    enabled = db.Column(db.Boolean, default=True)
    created_at = db.Column(db.DateTime, default=utcnow)

    def to_dict(self):
        return {
            "id": self.id,
            "site_id": self.site.site_id if self.site else None,
            "file_path": self.file_path,
            "enabled": self.enabled,
        }


class WhitelistDir(db.Model):
    __tablename__ = "whitelist_dirs"

    id = db.Column(db.Integer, primary_key=True)
    site_pk = db.Column(db.Integer, db.ForeignKey("sites.id"), nullable=False)
    dir_path = db.Column(db.String(500), nullable=False)
    enabled = db.Column(db.Boolean, default=True)
    created_at = db.Column(db.DateTime, default=utcnow)

    def to_dict(self):
        return {
            "id": self.id,
            "site_id": self.site.site_id if self.site else None,
            "dir_path": self.dir_path,
            "enabled": self.enabled,
        }


class AlertConfig(db.Model):
    __tablename__ = "alert_config"

    id = db.Column(db.Integer, primary_key=True)
    site_pk = db.Column(db.Integer, db.ForeignKey("sites.id"), nullable=True)
    type = db.Column(db.String(20), nullable=False)  # email|wechat|dingtalk
    enabled = db.Column(db.Boolean, default=False)
    webhook_url = db.Column(db.String(500))
    alert_email = db.Column(db.String(100))
    created_at = db.Column(db.DateTime, default=utcnow)
    updated_at = db.Column(db.DateTime, default=utcnow, onupdate=utcnow)

    def to_dict(self):
        return {
            "id": self.id,
            "site_pk": self.site_pk,
            "type": self.type,
            "enabled": self.enabled,
            "webhook_url": self.webhook_url,
            "alert_email": self.alert_email,
        }


class MonitorEvent(db.Model):
    __tablename__ = "monitor_events"

    id = db.Column(db.Integer, primary_key=True)
    site_id = db.Column(db.String(64), index=True)
    event_type = db.Column(db.String(50))
    file_path = db.Column(db.String(500))
    severity = db.Column(db.String(20), index=True)
    message = db.Column(db.Text)
    action_taken = db.Column(db.String(100))
    incident_id = db.Column(db.String(64), index=True)
    created_at = db.Column(db.DateTime, default=utcnow, index=True)

    def to_dict(self):
        return {
            "id": self.id,
            "site_id": self.site_id,
            "event_type": self.event_type,
            "file_path": self.file_path,
            "severity": self.severity,
            "message": self.message,
            "action_taken": self.action_taken,
            "incident_id": self.incident_id,
            "created_at": self.created_at.isoformat() if self.created_at else None,
        }


class AuditLog(db.Model):
    __tablename__ = "audit_logs"

    id = db.Column(db.Integer, primary_key=True)
    username = db.Column(db.String(50))
    action = db.Column(db.String(100))
    detail = db.Column(db.Text)
    created_at = db.Column(db.DateTime, default=utcnow)


class ScanJob(db.Model):
    __tablename__ = "scan_jobs"

    id = db.Column(db.Integer, primary_key=True)
    site_id = db.Column(db.String(64), index=True, nullable=False)
    status = db.Column(db.String(20), default="pending", index=True)  # pending|running|done|failed
    kind = db.Column(db.String(20), default="content", index=True)  # content|public_php
    files_scanned = db.Column(db.Integer, default=0)
    findings_count = db.Column(db.Integer, default=0)
    error_message = db.Column(db.Text)
    created_by = db.Column(db.String(50))
    started_at = db.Column(db.DateTime)
    finished_at = db.Column(db.DateTime)
    created_at = db.Column(db.DateTime, default=utcnow, index=True)

    findings = db.relationship(
        "ScanFinding", backref="job", cascade="all, delete-orphan", lazy="dynamic"
    )

    def to_dict(self, include_findings=False, finding_status=None):
        data = {
            "id": self.id,
            "site_id": self.site_id,
            "status": self.status,
            "kind": self.kind or "content",
            "files_scanned": self.files_scanned or 0,
            "findings_count": self.findings_count or 0,
            "error_message": self.error_message,
            "created_by": self.created_by,
            "started_at": self.started_at.isoformat() if self.started_at else None,
            "finished_at": self.finished_at.isoformat() if self.finished_at else None,
            "created_at": self.created_at.isoformat() if self.created_at else None,
        }
        if include_findings:
            q = self.findings.order_by(ScanFinding.id.asc())
            if finding_status:
                q = q.filter_by(status=finding_status)
            data["findings"] = [f.to_dict() for f in q.all()]
        return data


class ScanFinding(db.Model):
    __tablename__ = "scan_findings"

    id = db.Column(db.Integer, primary_key=True)
    job_id = db.Column(db.Integer, db.ForeignKey("scan_jobs.id"), nullable=False, index=True)
    site_id = db.Column(db.String(64), index=True, nullable=False)
    file_path = db.Column(db.String(500), nullable=False)
    rule_id = db.Column(db.String(200))
    severity = db.Column(db.String(20), default="CRITICAL")
    detail = db.Column(db.Text)
    status = db.Column(db.String(20), default="pending", index=True)  # pending|quarantined|dismissed
    incident_id = db.Column(db.String(64))
    created_at = db.Column(db.DateTime, default=utcnow)
    resolved_at = db.Column(db.DateTime)

    def to_dict(self):
        return {
            "id": self.id,
            "job_id": self.job_id,
            "site_id": self.site_id,
            "file_path": self.file_path,
            "rule_id": self.rule_id,
            "severity": self.severity,
            "detail": self.detail,
            "status": self.status,
            "incident_id": self.incident_id,
            "created_at": self.created_at.isoformat() if self.created_at else None,
            "resolved_at": self.resolved_at.isoformat() if self.resolved_at else None,
        }
