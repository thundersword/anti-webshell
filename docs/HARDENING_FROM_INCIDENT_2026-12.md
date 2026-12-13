# 强化建议（基于 2026-11/12 shhbsh + huchuan 入侵取证）

> 对照真实链路：同机横向 → `/404.php` 文件马 → 改 jQuery 跳转 → 删跨站 access 日志 → CRMEB `adminapi/crud` 二次 RCE。  
> 目的：指出当前 anti-webshell 引擎的**覆盖缺口**与优先改法，便于排期进产品。

**落地状态（2026-12-12）:** 引擎 P0 + P1 已按 `docs/superpowers/specs/2026-12-12-incident-hardening-design.md` 进仓库。P2（Nginx/WAF/面板）仍为运维配套。

---

## 0. 这次攻击暴露的系统盲区（对照现有实现）

| # | 真实手法 | 现有能力 | 缺口 |
|---|----------|----------|------|
| 1 | 污染 `jquery.min.js` 植入 `isfirstvisited` / `88ayx.cc` | `INTEGRITY_REL_PATHS` + `js_ioc.rules`；CRITICAL 路径不豁免 vendor | 已进引擎 |
| 2 | `public/assets/**/*.php`、`caches/*.php`、`theme/*.php` | `QUARANTINE_PUBLIC_PHP` + `WEB_EXECUTABLE_GLOBS` | 已进引擎：create 软放行（无标记）+ close_write 有信号隔离；非该规则路径的已有 PHP 改写仍靠 IOC |
| 3 | `.user.ini` 写 `open_basedir=/` | 点文件匹配 + HTML CRITICAL 规则 | 已进引擎 |
| 4 | `index.stml` / SEO HTML + `sjbfa522.com/ky.js` | `stml` 扩展名 + IOC | 已进引擎 |
| 5 | 同款马 `I LOVE YOU EVERDAY` / `website_=bypassOpenBasedir` | 已并入 `php_webshell.rules` | 已进引擎 |
| 6 | 冰蝎 `goto`+XOR / `getBasicsInfo` | `getBasicsInfo` / `php://input` 已入库 | 混淆变种仍需持续加规则 |
| 7 | 同机 `/www/wwwroot` 横向 | 日跑 timer，另加隔离成功后狩猎（2h 上限） | 报告型，非 DB incident |
| 8 | 两站同时删 `access_2026-11-09` | audit `webshell_log_tamper` 盯 wwwlogs/nginx | 建议另做远程副本 |
| 9 | CRMEB `/adminapi/crud/?0=<?php` | 纯文件监控 | **HTTP 层仍属 P2** |
| 10 | Nginx `enable-php-74.conf` 任意路径可执行 PHP | 不负责 Web 配置 hardening | **P2 配套** |

---

## 1. 引擎强化（建议按优先级落地）

### P0 — 立刻该做（防再发同类跳转/挂马） — 已落地

1. **关键前端资源完整性** — Profile `INTEGRITY_REL_PATHS` 并入 `.critical`；`js_ioc.rules` 对 `.js` 常开。  
2. **危险后缀补全** — `stml|ini` + `.user.ini` / `.htaccess`；`open_basedir=/` 等 CRITICAL。  
3. **`WEB_EXECUTABLE_GLOBS`** — 扩展新建 PHP 隔离（CRMEB theme/static/uploads 等）。  
4. **宝塔 access 日志默认探测** — `guess_access_log`；控制面 `timeline_available` 标红。  
5. **日志防删除** — `sync_audit.sh` 对 `/www/wwwlogs`、`/var/log/nginx` 写 `-w … -k webshell_log_tamper`。

### P1 — 规则与 Profile — 已落地

6. **IOC 入库** — `php_webshell.rules` / `html_malware.rules` / `js_ioc.rules`。  
7. **`crmeb.conf` + `detect_profile` 优先识别 CRMEB。**  
8. **跨站狩猎 timer** — `webshell-cross-site-hunt.{service,timer}`。

### P2 — HTTP / 面板层（引擎外，但同机必做）

9. Nginx：去掉「全局 enable-php」；仅 `index.php`/`admin.php` 进 FPM；`uploads|assets|theme|caches|static` deny PHP。  
10. WAF/Nginx map：拦截 `invokefunction`、`adminapi/crud` 带 `<?php` / `file_put_contents` 的 query。  
11. 面板：禁 FTP 匿名、改默认端口、二次验证；PHP 禁用 `putenv`/`proc_open` 等按业务裁剪；`open_basedir` 收紧且禁止站点自写 `.user.ini` 覆盖（面板层锁）。

---

## 2. 与本次 incident 对应的落地检查清单

- [ ] shhbsh、huchuan、sanyou 均已 `add-site` 且 `systemctl is-active webshell-monitor@*`  
- [ ] 各站 `ACCESS_LOG=/www/wwwlogs/<host>.log` 已配置并做过一次 `--report` / 手动 investigate  
- [ ] `QUARANTINE_PUBLIC_PHP=true`；发版流程有 unlock/lock  
- [x] jquery 等关键 JS 已进 INTEGRITY / CRITICAL 并支持 `--lock`（crmeb Profile）  
- [x] `.user.ini` / `.htaccess` / `*.stml` 在监控范围内  
- [x] `/www/wwwlogs` 删除事件有 audit key（`webshell_log_tamper`）  
- [ ] CRMEB 已升级/补丁，`adminapi/crud` 不可未授权执行代码（P2）  
- [ ] 跑一遍 `scripts/incident_method_hunt.sh`（或 timer，或隔离触发的 `webshell_method_hunt.sh`）并保留报告  

---

## 3. 推荐配套脚本

仓库内：`scripts/incident_method_hunt.sh`

用途：在 Ubuntu 生产机上**狩猎 + 追踪手法**（静态 IOC、跨站日志关联、日志缺口、Nginx 风险、时间线线索），输出可直接用于制定防护方案的 Markdown/JSON 报告。  
**不替代** inotify 实时引擎，而是「取证/巡检/补盲」层。安装后由 `webshell-cross-site-hunt.timer` 每日触发，报告目录：`/var/log/webshell/cross-site-hunt/`。隔离成功后会另起一次 `webshell_method_hunt.sh`（与 timer 共用 2 小时时间戳，不是 timer 同一进程），替代原先仅靠手工或 timer 的事后排查。
