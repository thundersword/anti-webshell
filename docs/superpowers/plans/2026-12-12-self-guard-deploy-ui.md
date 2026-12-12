# Self-guard Deploy UI Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add Home-page「发版前解锁 / 发版后收尾」buttons that call JWT APIs to unlock controlplane and run install → ensure-self → restart monitors → lock-self → delayed API restart.

**Architecture:** Extend `LocalSystemdExecutor` with `self_guard_unlock` / `self_guard_finish_deploy` (routes never subprocess). Install runs from **repo** `scripts/manage_sites.sh`; unlock/ensure/lock prefer installed `/opt/webshell_monitor/manage_sites.sh` after install. Home.vue calls two global APIs and refreshes `/self-guard`.

**Tech Stack:** Flask + JWT, LocalSystemdExecutor, Vue 3 + Element Plus, pytest.

**Spec:** `docs/superpowers/specs/2026-12-12-self-guard-deploy-ui-design.md`

## Global Constraints

- JWT required; ignore `X-Site-Id` for these endpoints (same as `/api/self-guard`).
- Routes must not call `subprocess` directly — Executor only.
- Finish-deploy stops on first failed step; do not lock or schedule API restart after earlier failure.
- Install source is git checkout scripts, never self-copy from `$WEBSHELL_INSTALL_DIR` alone.
- Schedule API restart before returning HTTP 200; ~2s delay.
- Non-goals: git pull, pip/pnpm, rsync, disable-self, async job table.
- dry-run returns synthetic successful steps without executing.

---

### Task 1: Executor — repo scripts path + `self_guard_unlock`

**Files:**
- Modify: `backend/app/executor/local.py`
- Test: `backend/tests/test_api.py`

**Interfaces:**
- Produces: `LocalSystemdExecutor._repo_manage_sites() -> Path`
- Produces: `LocalSystemdExecutor._installed_manage_sites() -> Path`
- Produces: `LocalSystemdExecutor.self_guard_unlock() -> ExecResult` with `data["steps"]` list of `{name, ok, detail}`

- [ ] **Step 1: Write the failing test**

Add to `backend/tests/test_api.py`:

```python
def test_self_guard_unlock_dry_run(tmp_path):
    from app.executor.local import LocalSystemdExecutor

    scripts = Path(__file__).resolve().parents[2] / "scripts"
    exe = LocalSystemdExecutor(
        install_dir=str(scripts),
        config_root=str(tmp_path / "sites"),
        dry_run=True,
    )
    result = exe.self_guard_unlock()
    assert result.ok
    steps = (result.data or {}).get("steps") or []
    assert steps and steps[0]["name"] == "unlock-self"
    assert steps[0]["ok"] is True
```

- [ ] **Step 2: Run test to verify it fails**

Run: `cd backend && .venv/bin/pytest tests/test_api.py::test_self_guard_unlock_dry_run -q`

Expected: FAIL with `AttributeError: ... self_guard_unlock`

- [ ] **Step 3: Implement helpers + unlock**

In `backend/app/executor/local.py`, add methods on `LocalSystemdExecutor` (near lock helpers):

```python
def _repo_root(self) -> Path:
    env = os.environ.get("WEBSHELL_REPO_ROOT")
    if env:
        return Path(env)
    backend_dir = os.environ.get("WEBSHELL_BACKEND_DIR")
    if backend_dir:
        return Path(backend_dir).resolve().parent
    # Dev default: backend/ sibling is repo root
    return Path(__file__).resolve().parents[2]


def _repo_manage_sites(self) -> Path:
    return self._repo_root() / "scripts" / "manage_sites.sh"


def _installed_manage_sites(self) -> Path:
    return self.install_dir / "manage_sites.sh"


def _run_manage(self, script: Path, *args: str, timeout: int = 180) -> ExecResult:
    if self.dry_run:
        return ExecResult(
            ok=True,
            message="dry-run",
            stdout=" ".join([str(script), *args]),
            data={"command": [str(script), *args]},
        )
    if not script.is_file():
        return ExecResult(ok=False, message=f"缺少脚本: {script}")
    try:
        proc = subprocess.run(
            [str(script), *args],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except Exception as exc:  # noqa: BLE001
        return ExecResult(ok=False, message=str(exc))
    ok = proc.returncode == 0
    detail = ((proc.stdout or "") + (proc.stderr or "")).strip()
    return ExecResult(
        ok=ok,
        message="ok" if ok else f"exit {proc.returncode}",
        stdout=proc.stdout or "",
        stderr=proc.stderr or "",
        data={"detail": detail},
    )


def self_guard_unlock(self) -> ExecResult:
    script = self._installed_manage_sites()
    if not script.is_file():
        script = self._repo_manage_sites()
    result = self._run_manage(script, "unlock-self")
    step = {
        "name": "unlock-self",
        "ok": result.ok,
        "detail": (result.data or {}).get("detail")
        or result.message
        or result.stdout
        or "",
    }
    return ExecResult(
        ok=result.ok,
        message="unlocked" if result.ok else (result.message or "unlock failed"),
        stdout=result.stdout,
        stderr=result.stderr,
        data={"steps": [step]},
    )
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd backend && .venv/bin/pytest tests/test_api.py::test_self_guard_unlock_dry_run -q`

Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add backend/app/executor/local.py backend/tests/test_api.py
git commit -m "Add self_guard_unlock executor path for controlplane deploy."
```

---

### Task 2: Executor — `self_guard_finish_deploy`

**Files:**
- Modify: `backend/app/executor/local.py`
- Test: `backend/tests/test_api.py`

**Interfaces:**
- Consumes: `_repo_manage_sites`, `_installed_manage_sites`, `_run_manage` from Task 1
- Produces: `LocalSystemdExecutor.self_guard_finish_deploy() -> ExecResult`
- Produces: `LocalSystemdExecutor._schedule_api_restart() -> ExecResult`
- Step names (exact): `install`, `ensure-self`, `restart-monitors`, `lock-self`, `restart-api`

- [ ] **Step 1: Write failing tests**

```python
def test_self_guard_finish_deploy_dry_run_step_order(tmp_path):
    from app.executor.local import LocalSystemdExecutor

    scripts = Path(__file__).resolve().parents[2] / "scripts"
    exe = LocalSystemdExecutor(
        install_dir=str(scripts),
        config_root=str(tmp_path / "sites"),
        dry_run=True,
    )
    result = exe.self_guard_finish_deploy()
    assert result.ok, result.message
    names = [s["name"] for s in (result.data or {}).get("steps") or []]
    assert names == [
        "install",
        "ensure-self",
        "restart-monitors",
        "lock-self",
        "restart-api",
    ]
    assert all(s["ok"] for s in result.data["steps"])


def test_self_guard_finish_deploy_stops_on_install_failure(tmp_path, monkeypatch):
    from app.executor.base import ExecResult
    from app.executor.local import LocalSystemdExecutor

    scripts = Path(__file__).resolve().parents[2] / "scripts"
    exe = LocalSystemdExecutor(
        install_dir=str(scripts),
        config_root=str(tmp_path / "sites"),
        dry_run=False,
    )

    def boom(script, *args, timeout=180):
        return ExecResult(ok=False, message="install failed", data={"detail": "boom"})

    monkeypatch.setattr(exe, "_run_manage", boom)
    result = exe.self_guard_finish_deploy()
    assert not result.ok
    steps = (result.data or {}).get("steps") or []
    assert [s["name"] for s in steps] == ["install"]
    assert steps[0]["ok"] is False
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `cd backend && .venv/bin/pytest tests/test_api.py::test_self_guard_finish_deploy_dry_run_step_order tests/test_api.py::test_self_guard_finish_deploy_stops_on_install_failure -q`

Expected: FAIL (`self_guard_finish_deploy` missing)

- [ ] **Step 3: Implement finish-deploy + delayed restart**

```python
def _schedule_api_restart(self, delay_sec: int = 2) -> ExecResult:
    if self.dry_run:
        return ExecResult(
            ok=True,
            message="dry-run",
            data={"detail": f"scheduled in {delay_sec}s"},
        )
    unit = f"webshell-api-redeploy-{os.getpid()}"
    systemd_run = shutil.which("systemd-run")
    try:
        if systemd_run:
            proc = subprocess.run(
                [
                    systemd_run,
                    f"--on-active={delay_sec}s",
                    f"--unit={unit}",
                    "systemctl",
                    "restart",
                    "webshell-api",
                ],
                capture_output=True,
                text=True,
                timeout=30,
                check=False,
            )
            if proc.returncode == 0:
                return ExecResult(
                    ok=True,
                    message="scheduled",
                    stdout=proc.stdout or "",
                    data={"detail": f"scheduled in {delay_sec}s via systemd-run"},
                )
        # Fallback: detach sleep + restart
        subprocess.Popen(
            ["bash", "-c", f"sleep {delay_sec} && systemctl restart webshell-api"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        return ExecResult(
            ok=True,
            message="scheduled",
            data={"detail": f"scheduled in {delay_sec}s via sleep"},
        )
    except Exception as exc:  # noqa: BLE001
        return ExecResult(ok=False, message=str(exc), data={"detail": str(exc)})


def self_guard_finish_deploy(self) -> ExecResult:
    steps = []

    def add(name: str, result: ExecResult) -> bool:
        detail = (result.data or {}).get("detail") or result.message or result.stdout or ""
        steps.append({"name": name, "ok": result.ok, "detail": detail})
        return result.ok

    install = self._run_manage(self._repo_manage_sites(), "install", timeout=300)
    if not add("install", install):
        return ExecResult(ok=False, message="install failed", data={"steps": steps})

    manage = self._installed_manage_sites()
    if not manage.is_file():
        manage = self._repo_manage_sites()

    ensure = self._run_manage(manage, "ensure-self", "--no-lock", timeout=180)
    if not add("ensure-self", ensure):
        return ExecResult(ok=False, message="ensure-self failed", data={"steps": steps})

    if self.dry_run:
        restart_mon = ExecResult(ok=True, message="dry-run", data={"detail": "dry-run restart monitors"})
    else:
        restart_mon = self._run(
            ["systemctl", "restart", "webshell-monitor@*"],
            timeout=120,
        )
        restart_mon = ExecResult(
            ok=restart_mon.ok,
            message=restart_mon.message,
            stdout=restart_mon.stdout,
            stderr=restart_mon.stderr,
            data={"detail": (restart_mon.stdout or restart_mon.stderr or restart_mon.message)},
        )
    if not add("restart-monitors", restart_mon):
        return ExecResult(ok=False, message="restart-monitors failed", data={"steps": steps})

    lock = self._run_manage(manage, "lock-self", timeout=180)
    if not add("lock-self", lock):
        return ExecResult(ok=False, message="lock-self failed", data={"steps": steps})

    sched = self._schedule_api_restart(2)
    if not add("restart-api", sched):
        return ExecResult(
            ok=False,
            message="restart-api schedule failed",
            data={"steps": steps},
        )

    return ExecResult(
        ok=True,
        message="finish-deploy ok",
        data={"steps": steps},
    )
```

Note: `systemctl restart 'webshell-monitor@*'` — pass the pattern as a single argv element `webshell-monitor@*` (no shell glob). If that fails on some systems, use `bash -c "systemctl restart 'webshell-monitor@*'"` inside `_run` only for this step.

- [ ] **Step 4: Run tests to verify they pass**

Run: `cd backend && .venv/bin/pytest tests/test_api.py::test_self_guard_finish_deploy_dry_run_step_order tests/test_api.py::test_self_guard_finish_deploy_stops_on_install_failure -q`

Expected: PASS

- [ ] **Step 5: Commit**

```bash
git add backend/app/executor/local.py backend/tests/test_api.py
git commit -m "Add self_guard_finish_deploy orchestration with delayed API restart."
```

---

### Task 3: API routes for unlock + finish-deploy

**Files:**
- Modify: `backend/app/api/service.py` (self-guard routes live here alongside `_self_guard_payload`)
- Test: `backend/tests/test_api.py`

**Interfaces:**
- Consumes: `executor.self_guard_unlock()`, `executor.self_guard_finish_deploy()`
- Produces: `POST /api/self-guard/unlock`, `POST /api/self-guard/finish-deploy`

- [ ] **Step 1: Write failing API tests**

```python
def test_self_guard_unlock_and_finish_api(client):
    headers = _login(client)
    unlock = client.post("/api/self-guard/unlock", headers=headers)
    assert unlock.status_code == 200, unlock.get_data(as_text=True)
    body = unlock.get_json()
    assert body["message"] == "unlocked"
    assert body["steps"][0]["name"] == "unlock-self"

    finish = client.post("/api/self-guard/finish-deploy", headers=headers)
    assert finish.status_code == 200, finish.get_data(as_text=True)
    fbody = finish.get_json()
    assert fbody["message"] == "finish-deploy ok"
    assert [s["name"] for s in fbody["steps"]] == [
        "install",
        "ensure-self",
        "restart-monitors",
        "lock-self",
        "restart-api",
    ]
```

(Uses existing `client` fixture with `WEBSHELL_DRY_RUN=1`.)

- [ ] **Step 2: Run test to verify it fails**

Run: `cd backend && .venv/bin/pytest tests/test_api.py::test_self_guard_unlock_and_finish_api -q`

Expected: FAIL `404` or similar

- [ ] **Step 3: Add routes**

In `backend/app/api/service.py`, after `self_guard_status`:

```python
def _local_executor_for_self_guard():
    site = Site.query.filter_by(site_id=CONTROLPLANE_ID).first()
    return get_executor_for_node(site.node_id if site else "local")


@api_bp.post("/self-guard/unlock")
@jwt_required()
def self_guard_unlock():
    executor = _local_executor_for_self_guard()
    fn = getattr(executor, "self_guard_unlock", None)
    if not callable(fn):
        return jsonify(error="executor does not support self-guard unlock"), 500
    result = fn()
    payload = {"message": result.message or ("unlocked" if result.ok else "failed"), "steps": (result.data or {}).get("steps") or []}
    if not result.ok:
        return jsonify(error=result.message or "unlock failed", **payload), 500
    return jsonify(payload)


@api_bp.post("/self-guard/finish-deploy")
@jwt_required()
def self_guard_finish_deploy():
    executor = _local_executor_for_self_guard()
    fn = getattr(executor, "self_guard_finish_deploy", None)
    if not callable(fn):
        return jsonify(error="executor does not support finish-deploy"), 500
    result = fn()
    payload = {
        "message": result.message or ("finish-deploy ok" if result.ok else "failed"),
        "steps": (result.data or {}).get("steps") or [],
    }
    if not result.ok:
        return jsonify(error=result.message or "finish-deploy failed", **payload), 500
    return jsonify(payload)
```

- [ ] **Step 4: Run test to verify it passes**

Run: `cd backend && .venv/bin/pytest tests/test_api.py::test_self_guard_unlock_and_finish_api -q`

Expected: PASS

Also run: `cd backend && .venv/bin/pytest tests/test_api.py -q`

Expected: all previously passing tests still PASS

- [ ] **Step 5: Commit**

```bash
git add backend/app/api/service.py backend/tests/test_api.py
git commit -m "Expose self-guard unlock and finish-deploy API endpoints."
```

---

### Task 4: Home UI buttons

**Files:**
- Modify: `frontend/src/api/index.js` — add `/self-guard/unlock` and `/self-guard/finish-deploy` to `GLOBAL_API_PATHS` (prefix `/self-guard` already covers them if matching is `startsWith`; verify — current list has `'/self-guard'` which already matches. **No change required** if `isGlobalApiPath` uses `startsWith('/self-guard')`. Confirm and skip edit if true.)
- Modify: `frontend/src/views/Home.vue`

**Interfaces:**
- Consumes: `POST /api/self-guard/unlock`, `POST /api/self-guard/finish-deploy`

- [ ] **Step 1: Extend Home self-guard card template**

Replace the hint-only footer with actions (keep disable-self hint):

```vue
      <div class="self-guard-actions">
        <el-button
          :loading="deployBusy === 'unlock'"
          :disabled="!!deployBusy"
          @click="unlockSelf"
        >
          发版前解锁
        </el-button>
        <el-button
          type="primary"
          :loading="deployBusy === 'finish'"
          :disabled="!!deployBusy"
          @click="finishDeploy"
        >
          发版后收尾
        </el-button>
      </div>
      <p class="self-guard-hint">关闭自保请在服务器执行 manage_sites.sh disable-self。收尾前请先完成 git pull / 前端 rsync。</p>
```

- [ ] **Step 2: Wire script logic**

Import `ElMessage`, `ElMessageBox`. Add:

```javascript
const deployBusy = ref('')

const unlockSelf = async () => {
  try {
    await ElMessageBox.confirm(
      '将解锁控制面自保关键文件并进入发版放行，确认继续？',
      '发版前解锁',
      { type: 'warning', confirmButtonText: '解锁', cancelButtonText: '取消' }
    )
  } catch {
    return
  }
  deployBusy.value = 'unlock'
  try {
    await api.post('/self-guard/unlock', null, { timeout: 60000 })
    ElMessage.success('已解锁，可以更新代码')
    await loadSelfGuard()
  } catch (error) {
    console.error(error)
  } finally {
    deployBusy.value = ''
  }
}

const finishDeploy = async () => {
  try {
    await ElMessageBox.confirm(
      '将执行引擎 install、ensure-self、重启监控、加锁，并延迟重启 API。请确认代码与前端已更新到本机。',
      '发版后收尾',
      { type: 'warning', confirmButtonText: '开始收尾', cancelButtonText: '取消' }
    )
  } catch {
    return
  }
  deployBusy.value = 'finish'
  try {
    const data = await api.post('/self-guard/finish-deploy', null, { timeout: 180000 })
    const failed = (data.steps || []).find((s) => !s.ok)
    if (failed) {
      ElMessage.error(`步骤失败: ${failed.name}`)
    } else {
      ElMessage.success('收尾完成，API 即将重启')
    }
    await loadSelfGuard()
  } catch (error) {
    const steps = error?.response?.data?.steps
    if (Array.isArray(steps)) {
      const failed = steps.find((s) => !s.ok) || steps[steps.length - 1]
      if (failed?.name) {
        ElMessage.error(`收尾失败于: ${failed.name}`)
      }
    }
    console.error(error)
  } finally {
    deployBusy.value = ''
  }
}
```

Export `deployBusy`, `unlockSelf`, `finishDeploy` from `setup()`.

Add CSS:

```css
.self-guard-actions {
  display: flex;
  flex-wrap: wrap;
  gap: 8px;
  margin-top: 4px;
}
```

- [ ] **Step 3: Manual smoke (dev)**

Run API with `WEBSHELL_DRY_RUN=1`, open Home, click both buttons — confirms + success toasts; no real systemctl.

- [ ] **Step 4: Commit**

```bash
git add frontend/src/views/Home.vue frontend/src/api/index.js
git commit -m "Add Home self-guard unlock and finish-deploy buttons."
```

---

### Task 5: Docs

**Files:**
- Modify: `backend/README.md` (production section around lines 31–48)
- Modify: `docs/DEPLOY.md` (update section around「更新代码后」)

- [ ] **Step 1: Update backend README**

Replace the long sudo command list with:

```markdown
发版（控制面自保已启用时）推荐 GUI：

1. 首页「控制面自保」→ **发版前解锁**
2. 服务器上 `git pull`、后端依赖、前端 `build` + `rsync`（仍手工）
3. 首页 → **发版后收尾**（install / ensure-self / 重启监控 / lock / 延迟重启 API）

等价 CLI 见 [docs/DEPLOY.md](../docs/DEPLOY.md)。
```

Keep a short CLI fallback block if useful.

- [ ] **Step 2: Update DEPLOY.md upgrade section**

Above the bash block at「更新代码后」, add:

```markdown
也可在登录 GUI 后使用首页「发版前解锁」与「发版后收尾」代替 unlock/install/ensure/lock/重启 API；
`git pull`、pip、前端 build/rsync 仍须在服务器执行。
```

- [ ] **Step 3: Commit**

```bash
git add backend/README.md docs/DEPLOY.md
git commit -m "Document GUI self-guard deploy shortcuts."
```

---

## Self-review (plan vs spec)

| Spec section | Task |
|--------------|------|
| §4 UX two buttons + confirm + refresh | Task 4 |
| §5.1 unlock API | Task 3 (+ Task 1) |
| §5.2 finish-deploy step order + stop-on-fail | Task 2–3 |
| §6 repo install path | Task 1–2 |
| §7 delayed API restart before 200 | Task 2 |
| §8 frontend global API | Task 4 |
| §9 tests + docs | Tasks 1–3, 5 |
| Non-goals (no git/pip/disable) | respected |

No TBD placeholders. Step names consistent across tasks.
