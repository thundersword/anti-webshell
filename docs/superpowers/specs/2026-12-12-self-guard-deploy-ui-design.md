# 控制面发版快捷操作（UI）— Design

Date: 2026-12-12  
Status: approved for implementation planning  
Related: `docs/superpowers/specs/2026-11-19-controlplane-self-guard-design.md`, `backend/README.md` 生产发版命令

## 1. Problem

控制面自身升级目前依赖手工串命令（`unlock-self` → 更新代码/前端 → `install` → 重启监控 → `lock-self` → 重启 API）。首页「控制面自保」卡片只读，无法缩短这条路径；站点配置里的解锁/锁定只作用当前站点，不能替代 `manage_sites.sh` 自保收口。

## 2. Goals

1. 首页自保卡片提供**两段式**快捷按钮：发版前解锁、发版后收尾。
2. 收尾固定编排引擎安装、自保 ensure、重启监控、加锁，并安全重启 API。
3. 副作用只走 Executor；JWT 保护；dry-run 可测。

## 3. Non-goals

- `git pull`、`pip install`、`pnpm build`、`rsync` 前端（仍在服务器手工完成后再点收尾）。
- GUI 执行 `disable-self` / 关闭自保。
- 异步 job 表、步骤可勾选向导、多机 Agent。

## 4. UX

Location: `frontend/src/views/Home.vue` 控制面自保卡片。

| Control | Behavior |
|---------|----------|
| **发版前解锁** | Confirm → `POST /api/self-guard/unlock` → toast → refresh `/self-guard` |
| **发版后收尾** | Confirm（文案标明会改引擎与 systemd）→ `POST /api/self-guard/finish-deploy` → loading「收尾中…」→ toast / 失败步骤 → refresh |

Rules:

- 两按钮互斥 loading/disabled。
- 客户端超时 ≥ 120s（install 可能较慢）。
- 失败不自动重试；展示失败步骤名与 `detail`。
- 保留「关闭自保请用 CLI disable-self」次要提示。

## 5. API

Both require JWT. Ignore `X-Site-Id` / `site_id`（与现有 `/api/self-guard` 一致）。

### 5.1 `POST /api/self-guard/unlock`

Runs controlplane unlock (release mode + chattr -i).

Response `200`:

```json
{
  "message": "unlocked",
  "steps": [{ "name": "unlock-self", "ok": true, "detail": "..." }]
}
```

Failure: `500` with `error` and partial `steps` when available.

### 5.2 `POST /api/self-guard/finish-deploy`

Ordered steps; **stop on first failure** (do not lock or restart API after a failed earlier step):

| # | name | Action |
|---|------|--------|
| 1 | `install` | Run **repo** `scripts/manage_sites.sh install` (see §6) |
| 2 | `ensure-self` | `manage_sites.sh ensure-self --no-lock`（加锁统一在步骤 4） |
| 3 | `restart-monitors` | `systemctl restart 'webshell-monitor@*'` |
| 4 | `lock-self` | `manage_sites.sh lock-self` |
| 5 | `restart-api` | Schedule delayed `systemctl restart webshell-api`（§7） |

Response `200` when steps 1–4 succeed and step 5 is scheduled:

```json
{
  "message": "finish-deploy ok",
  "steps": [
    { "name": "install", "ok": true, "detail": "..." },
    { "name": "ensure-self", "ok": true, "detail": "..." },
    { "name": "restart-monitors", "ok": true, "detail": "..." },
    { "name": "lock-self", "ok": true, "detail": "..." },
    { "name": "restart-api", "ok": true, "detail": "scheduled in 2s" }
  ]
}
```

## 6. Executor & paths

Add `LocalSystemdExecutor` methods (names indicative):

- `self_guard_unlock() -> ExecResult`
- `self_guard_finish_deploy() -> ExecResult` with `data.steps`

Conventions:

- Routes do not call `subprocess` directly.
- Prefer invoking `/opt/webshell_monitor/manage_sites.sh` for unlock/ensure/lock **after** install has refreshed that tree.
- **Install source:** must run from the **git checkout** scripts directory, not from `$WEBSHELL_INSTALL_DIR` alone (self-copy would be a no-op upgrade). Resolve:

  1. `WEBSHELL_REPO_ROOT` if set → `$WEBSHELL_REPO_ROOT/scripts/manage_sites.sh`
  2. Else parent of `WEBSHELL_BACKEND_DIR` (default `/opt/anti-webshell/backend`) → `../scripts/manage_sites.sh`
  3. Else sibling of configured install/scripts used in dev: repo `scripts/` next to `backend/`

- dry-run: return synthetic successful `steps` without executing.

## 7. Delayed API restart

Restarting `webshell-api` inside the same request worker aborts the HTTP response. After steps 1–4 succeed:

1. **First** schedule restart ~2s later via `systemd-run --on-active=2s … systemctl restart webshell-api` (or equivalent one-shot). If `systemd-run` is unavailable, fall back to a detached `sleep 2 && systemctl restart webshell-api`.
2. If scheduling fails: mark `restart-api` `ok: false` and return `500` with partial `steps`（此时 lock 可能已完成，需人工 `systemctl restart webshell-api`）.
3. If scheduling succeeds: return `200` with `restart-api` detail like `scheduled in 2s`（实际重启在响应返回之后发生）.

## 8. Frontend

- Extend Home self-guard card with the two buttons and confirm dialogs.
- Call new endpoints (add paths to `frontend/src/api/index.js` skip-site list if needed, same as `/self-guard`).
- On settle, `loadSelfGuard()` again.

## 9. Tests & docs

- Backend: dry-run tests for unlock and finish-deploy step list shape; optional monkeypatch asserting command order / stop-on-failure.
- Docs: one short note in `backend/README.md` and/or `docs/DEPLOY.md` — GUI 两段式按钮；git/前端仍手工。

## 10. Out of scope reminders

Operator sequence remains:

1. UI **发版前解锁**（或等价 CLI）
2. `git pull` / 依赖安装 / 前端 build+rsync（手工）
3. UI **发版后收尾**
