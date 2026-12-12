# Incident Hardening Design (P0+P1) — 2026-12-12

基于 `docs/HARDENING_FROM_INCIDENT_2026-12.md` 与方案 1：在现有 per-site monitor / Profile / audit / 狩猎脚本上增量，堵住 jquery 盲区、可执行目录新建 PHP、`.user.ini`/`stml`、IOC、wwwlogs、跨站关联。不做 P2（Nginx/WAF/面板改生产）。

## Architecture

- **Realtime:** `webshell-monitor@<site>` — integrity restore、可执行 glob 隔离、危险后缀/点文件、PHP/HTML/JS IOC
- **Config:** Profile 增加 `INTEGRITY_REL_PATHS`、`WEB_EXECUTABLE_GLOBS`；`render_site_config.sh` 写入站点 conf / `.critical`
- **Audit:** `sync_audit.sh` 对 `/www/wwwlogs`、`/var/log/nginx` 增加删改可观测规则
- **Cross-site:** systemd timer 跑 `incident_method_hunt.sh`，报告落盘；不新建 DB

## Behaviors

1. Integrity paths merge into `.critical`; `AUTO_RESTORE` on modify; vendor exemption skipped for integrity paths; `.js` runs `js_ioc.rules`
2. Dangerous extensions include `stml|user.ini|ini|htaccess`; basename match for `.user.ini`/`.htaccess`; CRITICAL content for open_basedir=/ / auto_prepend_file / DirectoryIndex.*stml
3. `WEB_EXECUTABLE_GLOBS` extends `is_new_public_php` (create/moved_to only); default `*/public/*` retained
4. IOC merged into php/html rules; JS IOC separate file
5. `detect_profile` prefers `crmeb` before thinkphp6
6. ACCESS_LOG candidates include `/www/wwwlogs/<host>.log`; UI/API `timeline_available`
7. Log tamper audit key `webshell_log_tamper`
8. Daily cross-site hunt timer

## Out of scope

P2 Nginx deny PHP / WAF / panel locks; remote rsyslog; `chattr +a`; modify-scan of existing non-critical PHP.
