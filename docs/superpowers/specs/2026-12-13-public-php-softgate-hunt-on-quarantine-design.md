# public PHP 软判定 + 隔离后狩猎 — 设计

Date: 2026-12-13  
Status: approved for implementation planning

## 1. 问题

CRMEB 生成海报时会 `touch` 出 `public/.../.thumb.php`（及类似 `.sess.php`）空文件。现有临时规则 `QUARANTINE_PUBLIC_PHP` 对 `public/` 下**新建** PHP 一律隔离，产生误报，并可能打断业务。

同时，`incident_method_hunt.sh` 已安装且有每日 timer，但隔离事件不会触发狩猎；运维希望在真正隔离后异步补一次全机手法扫描，又要避免连环隔离打满 CPU。

## 2. 目标

1. 创建瞬间的空 / 无 PHP 标记文件先软放行，避免 CRMEB 海报类误隔离。
2. 对 `public/`（及 `WEB_EXECUTABLE_GLOBS`）下 PHP 的后续写入继续判定；出现可执行迹象或 IOC 再隔离。
3. 任意成功隔离后异步启动狩猎；主机级两次狩猎间隔 ≥ 2 小时（与每日 timer 共用限流）。
4. 不引入按文件名的永久白名单（`.thumb.php` / `.sess.php` 不单独豁免）。

## 3. 非目标

- 不为软放行路径写永久豁免列表。
- 不把狩猎结果并入单次 `incident` 时间线 JSON。
- 不为「仅软放行」触发狩猎或告警风暴。
- 不改 Nginx / 面板（P2 仍见既有 hardening 文档）。

## 4. 方案概览

采用方案 **A**：

| 阶段 | 行为 |
|------|------|
| create + `is_new_public_php` | 延时后按内容软判定：无可执行迹象 → 日志放行；有 → 隔离 |
| close_write | 对仍满足 public/glob + php 后缀的文件再判；有迹象或 IOC → 隔离 |
| quarantine 成功 | 现有时间线分析不变；另尝试异步狩猎（2h 主机锁） |

## 5. public PHP 软判定

### 5.1 可执行迹象（create 与 close_write 共用）

文件视为「有可执行迹象」当且仅当满足任一：

- 非空，且内容匹配 `<?php` 或 `<?=` 或 `<script language="php"`（大小写不敏感），或
- 命中现有 PHP IOC 规则（与引擎当前 IOC 检测一致）。

空文件、纯二进制/图片且无上述标记 → 无可执行迹象。

### 5.2 create（`handle_create`）

在现有 `is_new_public_php` 分支内：

1. `sleep`：`PUBLIC_PHP_QUARANTINE_DELAY` 默认改为 **2** 秒（conf 可调；自测可仍为 0）。
2. 文件已不存在 → 结束。
3. 无可执行迹象 → `log_message` INFO/WARNING（文案含「public PHP 创建已软放行，等待写入再判」），**不**调用 `quarantine_file`，不发隔离告警。
4. 有可执行迹象 → 保持现有隔离 + 告警去重逻辑；原因字符串可细化为含「含PHP标记/IOC」，或保留「临时规则: public目录新增PHP文件」。

白名单仍不豁免本规则（与现状一致）；仅内容门槛变化。

### 5.3 close_write（`handle_modify`）

当前 `handle_modify` 几乎只处理关键文件恢复。扩展顺序：

1. 发版 / noisy / config_write 等既有早退不变。
2. **关键文件**分支优先，逻辑不变。
3. 新增：若路径满足与 `is_new_public_php` 相同的目录/后缀条件（文件已存在，不要求「新建」语义），且有可执行迹象或 PHP IOC → `quarantine_file`，原因如「临时规则: public目录PHP写入含可执行内容」。
4. 无可执行迹象 → 静默返回（海报最终写成无 PHP 标记的内容则不隔离）。

监听事件集保持 `create,close_write,moved_to`；不改为全量 `modify`。

### 5.4 刻意不做

- 不为 `.thumb.php` / `.sess.php` 增加 basename 白名单。
- 不因曾经软放行而永久跳过该路径。

## 6. 隔离后异步狩猎

### 6.1 触发

`quarantine_file` 在成功落盘并删除源文件、且已 `launch_investigation`（或等价成功路径）之后，调用 `launch_method_hunt_if_due`（名称可调整）。  
适用：IOC 隔离、public PHP 硬隔离、手动隔离等一切成功隔离。

不触发：软放行、关键文件恢复、隔离失败。

### 6.2 执行方式

与时间线相同：`systemd-run --scope --collect` 后台执行，不阻塞监控循环。

```text
incident_method_hunt.sh --out /var/log/webshell/cross-site-hunt/<timestamp>_q
```

`_q` 后缀区分隔离触发与每日 timer 目录。

### 6.3 主机级限流（≥ 2 小时）

- 戳记：`/var/lib/webshell/hunt.last_run`（Unix 秒）。
- 锁：`flock` 包一层（同目录 `hunt.lock` 或对戳记文件加锁），防止多站同时隔离各起一份。
- 逻辑：持锁后读戳记；若 `now - last < HUNT_MIN_INTERVAL_SEC`（默认 **7200**）→ INFO「狩猎跳过（距上次不足 2h）」并返回；否则先写新戳记再启动狩猎（先占坑，避免并发双启）。
- **与** `webshell-cross-site-hunt.timer` / `.service` **共用戳记**：每日狩猎启动时也走同一 `launch_method_hunt_if_due`（或 service 内同等检查），保证任意两次狩猎间隔 ≥ 2h。

### 6.4 告警

- 仅因「触发/跳过狩猎」不发告警。
- 狩猎结束后若 `summary.json` 中 `suspect_php`、`content_ioc`、`cross_site_md5_groups` 任一 > 0，且 `HUNT_ALERT_ON_HITS=true`（默认 true）→ 发一条短告警（命中计数 + 报告路径）。空结果静默。
- 告警发送可放在狩猎 wrapper / hunt 脚本尾部，不进入 monitor 热路径。

### 6.5 配置

建议放在 `/etc/webshell-monitor/investigate.conf`（或安装级全局 conf，控制面可不暴露 UI）：

| 键 | 默认 | 含义 |
|----|------|------|
| `HUNT_ON_QUARANTINE` | `true` | 隔离成功后尝试狩猎 |
| `HUNT_MIN_INTERVAL_SEC` | `7200` | 主机级最小间隔 |
| `HUNT_ALERT_ON_HITS` | `true` | 有命中才告警 |

站点 conf 可继续调 `PUBLIC_PHP_QUARANTINE_DELAY`、`QUARANTINE_PUBLIC_PHP`。

## 7. 测试要点

1. **空 `.thumb.php` create**：延时后软放行，文件仍在，无隔离告警。  
2. **软放行后 close_write 写入 `<?php`**：隔离成功，启动时间线；若距上次狩猎 ≥ 2h 则启动狩猎。  
3. **create 时已有 `<?php`**：行为与现网硬隔离一致。  
4. **2h 内第二次隔离**：时间线仍启，狩猎跳过并打 INFO。  
5. **每日 timer 与隔离狩猎共用戳记**：一方刚跑完，另一方在窗口内跳过。  
6. **自测**：扩展 `--self-test-public-php`（或新用例）覆盖软放行 + close_write 跟进；狩猎用 dry-run/假 systemd-run 断言限流。

## 8. 文档

- 更新 `scripts/README.md` 临时规则说明（软判定 + close_write）。  
- 部署/hardening 文档提及隔离后狩猎与 2h 间隔。

## 9. 实现边界

主要改动：`scripts/webshell_monitor.sh`（判定、`handle_modify`、`quarantine_file` 钩子）、薄封装狩猎启动（可同文件或小脚本）、`webshell-cross-site-hunt.service` 接入同一限流、相关 `scripts/tests/*` 与 README。  
控制面 API/UI 可不改（无新事件类型硬性要求；现有日志 ingest 即可）。
