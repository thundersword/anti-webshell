import threading

from flask import current_app, jsonify, request
from flask_jwt_extended import get_jwt_identity, jwt_required

from ..executor import get_executor_for_node
from ..models import ScanFinding, ScanJob, User, db, utcnow
from . import api_bp
from .sites import _current_site


def _job_query(site_id: str):
    return ScanJob.query.filter_by(site_id=site_id)


def _finding_for_site(finding_id: int, site_id: str):
    return ScanFinding.query.filter_by(id=finding_id, site_id=site_id).first()


def _run_scan_job(app, job_id: int, site_id: str, node_id: str):
    with app.app_context():
        job = ScanJob.query.get(job_id)
        if not job:
            return
        job.status = "running"
        job.started_at = utcnow()
        db.session.commit()
        try:
            executor = get_executor_for_node(node_id)
            if (job.kind or "content") == "public_php":
                result = executor.list_public_php(site_id)
            else:
                result = executor.scan_site(site_id)
            job = ScanJob.query.get(job_id)
            if not job:
                return
            if not result.ok:
                job.status = "failed"
                job.error_message = (result.message or "扫描失败")[:2000]
                job.finished_at = utcnow()
                data = result.data or {}
                job.files_scanned = int(data.get("files_scanned") or 0)
                job.findings_count = int(data.get("findings_count") or 0)
                db.session.commit()
                return

            data = result.data or {}
            findings = data.get("findings") or []
            job.files_scanned = int(data.get("files_scanned") or 0)
            saved = 0
            for item in findings:
                if not isinstance(item, dict):
                    continue
                path = (item.get("file_path") or "").strip()
                if not path.startswith("/"):
                    continue
                finding = ScanFinding(
                    job_id=job.id,
                    site_id=site_id,
                    file_path=path[:500],
                    rule_id=(item.get("rule_id") or "")[:200],
                    severity=(item.get("severity") or "CRITICAL")[:20],
                    detail=(item.get("detail") or "")[:2000],
                    status="pending",
                )
                db.session.add(finding)
                saved += 1
            job.findings_count = saved
            job.status = "done"
            job.finished_at = utcnow()
            if data.get("truncated"):
                job.error_message = (result.message or "结果已截断")[:2000]
            db.session.commit()
        except Exception as exc:  # noqa: BLE001
            db.session.rollback()
            job = ScanJob.query.get(job_id)
            if not job:
                return
            job.status = "failed"
            job.error_message = str(exc)[:2000]
            job.finished_at = utcnow()
            db.session.commit()


def _quarantine_finding(site, finding: ScanFinding):
    if finding.status == "quarantined":
        return True, finding.incident_id or ""
    if finding.status == "dismissed":
        return False, "已忽略的命中不能隔离"
    path = finding.file_path or ""
    if not path.startswith("/"):
        return False, "无效文件路径"
    result = get_executor_for_node(site.node_id).investigate_path(
        site.site_id, path, quarantine=True
    )
    if not result.ok:
        return False, result.message or "隔离失败"
    incident_id = (result.data or {}).get("incident_id") or ""
    finding.status = "quarantined"
    finding.incident_id = incident_id or None
    finding.resolved_at = utcnow()
    return True, incident_id


def _dismiss_finding(finding: ScanFinding):
    if finding.status == "quarantined":
        return False, "已隔离的命中不能忽略"
    if finding.status != "dismissed":
        finding.status = "dismissed"
        finding.resolved_at = utcnow()
    return True, ""


@api_bp.post("/scans")
@jwt_required()
def start_scan():
    site = _current_site()
    if not site:
        return jsonify(error="站点不存在"), 404
    running = (
        _job_query(site.site_id)
        .filter(ScanJob.status.in_(("pending", "running")))
        .order_by(ScanJob.id.desc())
        .first()
    )
    if running:
        return jsonify(error="该站点已有扫描任务在进行中", job=running.to_dict()), 409

    body = request.get_json(silent=True) or {}
    kind = (body.get("kind") or "content").strip()
    if kind not in ("content", "public_php"):
        return jsonify(error="kind 必须是 content 或 public_php"), 400

    identity = get_jwt_identity()
    created_by = None
    if identity is not None:
        try:
            user = User.query.get(int(identity))
            created_by = user.username if user else str(identity)
        except (TypeError, ValueError):
            created_by = str(identity)
    job = ScanJob(
        site_id=site.site_id,
        status="pending",
        kind=kind,
        created_by=created_by,
    )
    db.session.add(job)
    db.session.commit()

    app = current_app._get_current_object()
    thread = threading.Thread(
        target=_run_scan_job,
        args=(app, job.id, site.site_id, site.node_id or "local"),
        daemon=True,
    )
    thread.start()
    return jsonify(job.to_dict()), 201


@api_bp.get("/scans")
@jwt_required()
def list_scans():
    site = _current_site()
    if not site:
        return jsonify(error="站点不存在"), 404
    limit = min(int(request.args.get("limit") or 20), 100)
    jobs = (
        _job_query(site.site_id)
        .order_by(ScanJob.id.desc())
        .limit(limit)
        .all()
    )
    return jsonify([j.to_dict() for j in jobs])


@api_bp.get("/scans/<int:job_id>")
@jwt_required()
def get_scan(job_id):
    site = _current_site()
    if not site:
        return jsonify(error="站点不存在"), 404
    job = _job_query(site.site_id).filter_by(id=job_id).first()
    if not job:
        return jsonify(error="扫描任务不存在"), 404
    finding_status = (request.args.get("finding_status") or "").strip() or None
    return jsonify(job.to_dict(include_findings=True, finding_status=finding_status))


@api_bp.post("/scans/findings/<int:finding_id>/quarantine")
@jwt_required()
def quarantine_finding(finding_id):
    site = _current_site()
    if not site:
        return jsonify(error="站点不存在"), 404
    finding = _finding_for_site(finding_id, site.site_id)
    if not finding:
        return jsonify(error="命中记录不存在"), 404
    ok, message = _quarantine_finding(site, finding)
    if not ok:
        return jsonify(error=message), 400
    db.session.commit()
    return jsonify(finding.to_dict())


@api_bp.post("/scans/findings/<int:finding_id>/dismiss")
@jwt_required()
def dismiss_finding(finding_id):
    site = _current_site()
    if not site:
        return jsonify(error="站点不存在"), 404
    finding = _finding_for_site(finding_id, site.site_id)
    if not finding:
        return jsonify(error="命中记录不存在"), 404
    ok, message = _dismiss_finding(finding)
    if not ok:
        return jsonify(error=message), 400
    db.session.commit()
    return jsonify(finding.to_dict())


@api_bp.post("/scans/findings/batch")
@jwt_required()
def batch_findings():
    site = _current_site()
    if not site:
        return jsonify(error="站点不存在"), 404
    body = request.get_json(silent=True) or {}
    action = (body.get("action") or "").strip()
    ids = body.get("ids") or []
    if action not in ("quarantine", "dismiss"):
        return jsonify(error="action 必须是 quarantine 或 dismiss"), 400
    if not isinstance(ids, list) or not ids:
        return jsonify(error="ids 不能为空"), 400

    results = []
    errors = []
    for raw_id in ids:
        try:
            finding_id = int(raw_id)
        except (TypeError, ValueError):
            errors.append({"id": raw_id, "error": "无效 id"})
            continue
        finding = _finding_for_site(finding_id, site.site_id)
        if not finding:
            errors.append({"id": finding_id, "error": "命中记录不存在"})
            continue
        if action == "quarantine":
            ok, message = _quarantine_finding(site, finding)
        else:
            ok, message = _dismiss_finding(finding)
        if not ok:
            errors.append({"id": finding_id, "error": message})
            continue
        results.append(finding.to_dict())

    db.session.commit()
    return jsonify({"ok": results, "errors": errors})
