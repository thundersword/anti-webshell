#!/usr/bin/env bash
#######################################
# incident_method_hunt.sh
#
# Ubuntu 主机：多站点入侵手法狩猎 / 追踪
# 基于 shhbsh+huchuan 真实案例 IOC，输出防护方案所需证据包。
#
# 能力：
#   1) 扫描 /www/wwwroot 下可疑 PHP/JS/INI/STML
#   2) 检测 access 日志「整日缺口」（防抹痕）
#   3) 跨站关联攻击 IP / webshell URL
#   4) 检查 Nginx「任意 PHP 可执行」风险片段
#   5) 汇总手法假说 + 建议加固项
#
# 用法（建议 root）：
#   sudo bash incident_method_hunt.sh
#   sudo bash incident_method_hunt.sh --wwwroot /www/wwwroot --logdir /www/wwwlogs
#   sudo bash incident_method_hunt.sh --since 2026-11-01 --out /tmp/hunt-report
#
# 依赖：bash, find, grep, awk, sed；可选 zgrep/gzip、sha256sum
#######################################

set -euo pipefail

WWWROOT="${WWWROOT:-/www/wwwroot}"
LOGDIR="${LOGDIR:-/www/wwwlogs}"
NGINX_VHOST_DIR="${NGINX_VHOST_DIR:-/www/server/panel/vhost/nginx}"
SINCE="${SINCE:-}"
OUT_DIR=""
MAX_FIND_DEPTH="${MAX_FIND_DEPTH:-6}"
SKIP_VENDOR=1

# Known IOC from 2026-11/12 incident (extend as needed)
IOC_GREP_PHP='I LOVE YOU EVERDAY|website_=bypassOpenBasedir|website_=guama|getBasicsInfo|MOVIEPROXY_VERSION|MovieProxy_|Viv, bebegim|32aba60c2ed9e348|goto [A-Za-z0-9_]+;.*eval|copy\s*\(\s*["'"'"']https?://|ygh-web\.yisenwangluo\.com|43\.229\.214\.188|aaa\.admin'
IOC_GREP_JS='isfirstvisited|88ayx\.cc|od686\.cc|sjbfa522\.com|seocx\.net|String\.fromCharCode\(60,115,99,114,105,112,116'
IOC_GREP_INI='open_basedir\s*=\s*/\s*$|auto_prepend_file|auto_append_file'
IOC_GREP_ACCESS='404\.php|nesswfile|newDir\.php|coublic\.php|copy_404|newssssfile|theme/123\.php|xvxvln|adminapi/crud|invokefunction|bypassOpenBasedir|fef8b98a0698|Controller\.php'
ATTACKER_IPS_HINT='223\.24\.241\.148|154\.92\.16\.88|114\.244\.130\.33|207\.57\.168\.10'

usage() {
  cat <<EOF
Usage: $0 [options]
  --wwwroot DIR     default: /www/wwwroot
  --logdir DIR      default: /www/wwwlogs
  --nginx-dir DIR   baota vhost dir (optional)
  --since YYYY-MM-DD
  --out DIR         report output directory
  --depth N         find maxdepth (default 6)
  --include-vendor  also scan vendor/ (slow)
  -h, --help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --wwwroot) WWWROOT=$2; shift 2 ;;
    --logdir) LOGDIR=$2; shift 2 ;;
    --nginx-dir) NGINX_VHOST_DIR=$2; shift 2 ;;
    --since) SINCE=$2; shift 2 ;;
    --out) OUT_DIR=$2; shift 2 ;;
    --depth) MAX_FIND_DEPTH=$2; shift 2 ;;
    --include-vendor) SKIP_VENDOR=0; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; usage; exit 1 ;;
  esac
done

ts_now=$(date '+%Y%m%d_%H%M%S')
OUT_DIR="${OUT_DIR:-/tmp/webshell-hunt-$ts_now}"
mkdir -p "$OUT_DIR"/{scan,logs,nginx,meta}
REPORT="$OUT_DIR/REPORT.md"
JSON="$OUT_DIR/summary.json"

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
section() { printf '\n## %s\n\n' "$1" >>"$REPORT"; }
bullet() { printf -- '- %s\n' "$1" >>"$REPORT"; }

cat >"$REPORT" <<EOF
# 入侵手法狩猎报告

- 生成时间: $(date '+%Y-%m-%d %H:%M:%S %z')
- 主机: $(hostname)
- WWWROOT: \`$WWWROOT\`
- LOGDIR: \`$LOGDIR\`
- SINCE: \`${SINCE:-全部可读日志}\`

EOF

# Build find argv safely (empty prune must not become "() -prune")
find_under_wwwroot() {
  local -a cmd=(find "$WWWROOT" -maxdepth "$MAX_FIND_DEPTH")
  if [ "$SKIP_VENDOR" -eq 1 ]; then
    cmd+=( \( -path '*/vendor/*' -o -path '*/node_modules/*' -o -path '*/.git/*' \) -prune -o )
  fi
  cmd+=("$@")
  "${cmd[@]}"
}

#######################################
# 1. Filesystem IOC scan
#######################################
log "Scanning filesystem under $WWWROOT ..."
section "1. 文件系统 IOC / 可疑落点"

SCAN_HITS="$OUT_DIR/scan/content_hits.txt"
: >"$SCAN_HITS"

# Unexpected PHP under common web-exposed dirs
SUSPECT_PHP_LIST="$OUT_DIR/scan/suspect_php_paths.txt"
: >"$SUSPECT_PHP_LIST"
HASH_DUPES="$OUT_DIR/scan/same_md5_cross_site.txt"
: >"$HASH_DUPES"

if [ -d "$WWWROOT" ]; then
  while IFS= read -r -d '' f; do
    printf '%s\n' "$f" >>"$SUSPECT_PHP_LIST"
  done < <(
    find_under_wwwroot -type f \( \
        -name '*.php' -o -name '*.phtml' -o -name '*.php.*' -o -name '*.jpg.php' -o -name '*.png.php' \
      \) \( \
        -path '*/assets/*' -o -path '*/uploads/*' -o -path '*/caches/*' -o -path '*/static/*' \
        -o -path '*/theme/*' -o -path '*/data/*' -o -path '*/member/*' -o -path '*/style/*' \
        -o -name '404.php' -o -name 'nesswfile.php' -o -name 'newDir.php' -o -name 'article.php' \
        -o -name 'xvxvln.php' -o -name 'newssssfile.php' -o -name 'coublic.php' -o -name 'copy_404.php' \
      \) -print0 2>/dev/null
  )

  # Content IOC
  find_under_wwwroot -type f \( -name '*.php' -o -name '*.phtml' -o -name '*.html' -o -name '*.htm' -o -name '*.stml' -o -name '*.js' -o -name '.user.ini' -o -name '.htaccess' \) \
    -size -2M -print0 2>/dev/null \
  | while IFS= read -r -d '' f; do
      case "$f" in
        *.php|*.phtml)
          if grep -EIq "$IOC_GREP_PHP" "$f" 2>/dev/null; then
            echo "PHP_IOC|$f" >>"$SCAN_HITS"
          fi
          ;;
        *.js)
          if grep -EIq "$IOC_GREP_JS" "$f" 2>/dev/null; then
            echo "JS_IOC|$f" >>"$SCAN_HITS"
          fi
          ;;
        *.html|*.htm|*.stml)
          if grep -EIq "$IOC_GREP_JS|88ayx|sjbfa522|I LOVE YOU|<\?php" "$f" 2>/dev/null; then
            echo "HTML_IOC|$f" >>"$SCAN_HITS"
          fi
          ;;
        *.ini|.user.ini|.htaccess)
          if grep -EIq "$IOC_GREP_INI|DirectoryIndex" "$f" 2>/dev/null; then
            echo "INI_IOC|$f" >>"$SCAN_HITS"
          fi
          ;;
      esac
    done

  # Same-MD5 across different site roots → lateral movement signal
  if [ -s "$SUSPECT_PHP_LIST" ] && command -v md5sum >/dev/null 2>&1; then
    HASH_MAP="$OUT_DIR/scan/md5_map.txt"
    : >"$HASH_MAP"
    while IFS= read -r f; do
      [ -f "$f" ] || continue
      h=$(md5sum "$f" 2>/dev/null | awk '{print $1}')
      [ -n "$h" ] || continue
      printf '%s\t%s\n' "$h" "$f" >>"$HASH_MAP"
    done <"$SUSPECT_PHP_LIST"
    awk -F'\t' '
      {
        hash=$1; path=$2;
        n=split(path, a, "/");
        site="";
        for (i=1;i<=n;i++) if (a[i]=="wwwroot" && i<n) { site=a[i+1]; break }
        if (site=="") next;
        key=hash SUBSEP site;
        if (!(key in seen_site)) { seen_site[key]=1; sites[hash]=sites[hash] SUBSEP site; files[hash]=files[hash] "\n" path }
        count[hash]++
      }
      END {
        for (h in count) {
          split(sites[h], s, SUBSEP); delete uniq; nu=0;
          for (i in s) if (s[i]!="" && !(s[i] in uniq)) { uniq[s[i]]=1; nu++ }
          if (nu>=2) printf "MD5=%s sites=%d count=%d%s\n", h, nu, count[h], files[h]
        }
      }
    ' "$HASH_MAP" >"$HASH_DUPES" || true
  fi
fi
php_count=$(wc -l <"$SUSPECT_PHP_LIST" | tr -d ' ')
hit_count=$(wc -l <"$SCAN_HITS" | tr -d ' ')
dupe_blocks=$(grep -c '^MD5=' "$HASH_DUPES" 2>/dev/null || true)
dupe_blocks=${dupe_blocks:-0}
bullet "可疑路径 PHP 数量: **$php_count** （明细 \`scan/suspect_php_paths.txt\`）"
bullet "内容 IOC 命中: **$hit_count** （明细 \`scan/content_hits.txt\`）"
bullet "跨站同 MD5 组: **$dupe_blocks** （明细 \`scan/same_md5_cross_site.txt\`）"

if [ "$hit_count" -gt 0 ]; then
  echo >>"$REPORT"
  echo '### 内容命中（最多 40 条）' >>"$REPORT"
  echo >>"$REPORT"
  echo '```' >>"$REPORT"
  head -40 "$SCAN_HITS" >>"$REPORT"
  echo '```' >>"$REPORT"
fi

if [ -s "$HASH_DUPES" ]; then
  echo >>"$REPORT"
  echo '### 跨站同 MD5（横向移动强信号）' >>"$REPORT"
  echo >>"$REPORT"
  echo '```' >>"$REPORT"
  head -60 "$HASH_DUPES" >>"$REPORT"
  echo '```' >>"$REPORT"
fi
#######################################
# 2. Log gap detection (same-day missing across hosts)
#######################################
log "Checking access log gaps under $LOGDIR ..."
section "2. Access 日志缺口（抹痕信号）"

GAP_FILE="$OUT_DIR/logs/gaps.txt"
: >"$GAP_FILE"

if [ -d "$LOGDIR" ]; then
  # Baota style: <host>/<host>_access_YYYY-MM-DD_*.log.gz OR flat
  for hostdir in "$LOGDIR"/*; do
    [ -e "$hostdir" ] || continue
    name=$(basename "$hostdir")
    # Collect dated rotated access archives
    mapfile -t dates < <(
      {
        find "$LOGDIR" -maxdepth 2 -type f -name '*_access_20*.log.gz' 2>/dev/null
        find "$hostdir" -maxdepth 1 -type f -name '*_access_20*.log.gz' 2>/dev/null
      } | sed -n 's/.*_access_\(20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]\).*/\1/p' | sort -u
    )
    [ "${#dates[@]}" -gt 5 ] || continue
    # Find holes of 1 day inside min..max
    python3 - "$name" "$GAP_FILE" "${dates[@]}" <<'PY' 2>/dev/null || true
import sys
from datetime import datetime, timedelta
name, out = sys.argv[1], sys.argv[2]
dates = sorted(set(sys.argv[3:]))
if len(dates) < 3:
    raise SystemExit
fmt = "%Y-%m-%d"
cur = datetime.strptime(dates[0], fmt)
end = datetime.strptime(dates[-1], fmt)
have = set(dates)
gaps = []
while cur <= end:
    s = cur.strftime(fmt)
    if s not in have:
        gaps.append(s)
    cur += timedelta(days=1)
# only report gaps that are isolated or short streaks (<=3) inside range
if gaps:
    with open(out, "a") as f:
        f.write(f"{name}: missing {', '.join(gaps[:30])}" + (" ..." if len(gaps)>30 else "") + "\n")
PY
  done
fi

if [ -s "$GAP_FILE" ]; then
  bullet "**发现日志日期缺口（需人工确认是否攻击者删除）**"
  echo >>"$REPORT"
  echo '```' >>"$REPORT"
  cat "$GAP_FILE" >>"$REPORT"
  echo '```' >>"$REPORT"
  # Highlight shared gaps
  if grep -q '2026-11-09' "$GAP_FILE" 2>/dev/null; then
    bullet "注意: 多站出现 **2026-11-09** 缺口时，与已知植入窗口高度吻合。"
  fi
else
  bullet "未发现明显的按日轮转缺口（或日志命名非宝塔风格）。"
fi

#######################################
# 3. Cross-site attacker IP / shell URL correlation
#######################################
log "Correlating attack patterns in access logs ..."
section "3. 跨站访问关联（手法追踪）"

CORR="$OUT_DIR/logs/correlation.txt"
: >"$CORR"

zgrep_or_grep() {
  local pat=$1
  shift
  if command -v zgrep >/dev/null 2>&1; then
    zgrep -hE "$pat" "$@" 2>/dev/null || true
  else
    grep -hE "$pat" "$@" 2>/dev/null || true
  fi
}

LOG_FILES=()
if [ -d "$LOGDIR" ]; then
  while IFS= read -r f; do
    LOG_FILES+=("$f")
  done < <(find "$LOGDIR" -type f \( -name '*.log' -o -name '*access*.log.gz' \) 2>/dev/null | head -400)
fi

if [ "${#LOG_FILES[@]}" -gt 0 ]; then
  # Shell URL hits
  zgrep_or_grep "$IOC_GREP_ACCESS" "${LOG_FILES[@]}" \
    | awk '{print $1}' | sort | uniq -c | sort -nr | head -30 >"$OUT_DIR/logs/top_ips_shell_urls.txt" || true

  zgrep_or_grep "$ATTACKER_IPS_HINT" "${LOG_FILES[@]}" \
    | head -200 >"$OUT_DIR/logs/hint_ip_hits.txt" || true

  # Extract unique shell paths
  zgrep_or_grep "$IOC_GREP_ACCESS" "${LOG_FILES[@]}" \
    | sed -n 's/.*"\(GET\|POST\|HEAD\) \([^ ]*\) HTTP.*/\2/p' \
    | sed 's/\?.*//' | sort | uniq -c | sort -nr | head -40 >"$OUT_DIR/logs/top_shell_paths.txt" || true

  bullet "Shell URL 相关 Top IP → \`logs/top_ips_shell_urls.txt\`"
  bullet "已知攻击 IP 命中样例 → \`logs/hint_ip_hits.txt\`"
  bullet "高频可疑路径 → \`logs/top_shell_paths.txt\`"

  echo >>"$REPORT"
  echo '### Top 可疑路径' >>"$REPORT"
  echo >>"$REPORT"
  echo '```' >>"$REPORT"
  head -20 "$OUT_DIR/logs/top_shell_paths.txt" >>"$REPORT" 2>/dev/null || echo '(无)' >>"$REPORT"
  echo '```' >>"$REPORT"

  echo >>"$REPORT"
  echo '### Top IP（命中 webshell/RCE URL）' >>"$REPORT"
  echo >>"$REPORT"
  echo '```' >>"$REPORT"
  head -15 "$OUT_DIR/logs/top_ips_shell_urls.txt" >>"$REPORT" 2>/dev/null || echo '(无)' >>"$REPORT"
  echo '```' >>"$REPORT"
else
  bullet "未找到可读 access 日志；请用 \`--logdir\` 指向宝塔 \`/www/wwwlogs\`。"
fi

#######################################
# 4. Nginx risk: enable-php for all
#######################################
log "Checking Nginx vhost PHP exposure ..."
section "4. Nginx / 面板风险片段"

NGINX_HITS="$OUT_DIR/nginx/enable_php_hits.txt"
: >"$NGINX_HITS"
if [ -d "$NGINX_VHOST_DIR" ]; then
  grep -RIn 'enable-php\|location ~ \\\.php' "$NGINX_VHOST_DIR" 2>/dev/null | head -80 >>"$NGINX_HITS" || true
  bullet "扫描目录: \`$NGINX_VHOST_DIR\`"
  if grep -q 'enable-php' "$NGINX_HITS" 2>/dev/null; then
    bullet "**发现 enable-php 引用：任意路径 .php 可能被执行（与本次 assets/uploads 挂马直接相关）**"
  fi
  echo >>"$REPORT"
  echo '```' >>"$REPORT"
  head -30 "$NGINX_HITS" >>"$REPORT"
  echo '```' >>"$REPORT"
else
  bullet "未找到 \`NGINX_VHOST_DIR=$NGINX_VHOST_DIR\`（可 \`--nginx-dir\` 指定）。"
fi

#######################################
# 5. Method hypotheses (decision tree)
#######################################
section "5. 手法假说（自动推断，需人工确认）"

{
  echo
  echo '根据扫描结果，按优先级检查：'
  echo
  echo '1. **同机横向**：若多个站点出现同 MD5 / 同款 `I LOVE YOU` / 同一 IP 操作 `path=/www/wwwroot`，优先认定面板用户共享写权限 + 兄弟站先陷。'
  echo '2. **文件马立足点**：根目录 `404.php`、`theme/123.php`、`caches/nesswfile.php` 等 → 先清马再追「谁在植入窗口写入」。'
  echo '3. **跳转挂马**：`jquery.min.js` / `index.stml` / `index.html` 含 `isfirstvisited` 或博彩域 → 流量劫持层，不是第一口。'
  echo '4. **框架 RCE**：access 中 `invokefunction` 响应体若为 32 字节 md5 才算打穿；CRMEB 更关注 `adminapi/crud` + `<?php`。'
  echo '5. **抹痕**：多站同一天 access 轮转缺失 → 查 audit/面板操作，补远程日志。'
  echo
} >>"$REPORT"

#######################################
# 6. Concrete hardening actions for anti-webshell
#######################################
section "6. 对本机 anti-webshell / 防护方案的具体动作"

cat >>"$REPORT" <<'EOF'
1. 确认每个站点已 `webshell-monitor@<id>` active，且 `ACCESS_LOG` 指向本站 `/www/wwwlogs/<host>.log`。
2. 打开 `QUARANTINE_PUBLIC_PHP=true`；为 CRMEB 增加 `theme/`、`static/images/` 监视根。
3. **修复 jquery 盲区**：对关键 JS 做 SHA256 baseline，禁止 `is_frontend_vendor_asset` 豁免修改检测。
4. 监控 `.user.ini` / `.htaccess` / `*.stml`；禁止站点写 `open_basedir=/`。
5. Nginx 收敛为「仅入口 PHP」；uploads/assets/theme/caches deny `.php`。
6. 规则库追加本次 IOC（见 `docs/HARDENING_FROM_INCIDENT_2026-12.md`）。
7. `/www/wwwlogs` 删除/清空走 audit 告警或远程 syslog。
8. 全机扫描后，对命中文件先隔离再做 `webshell_investigate` 时间线。

EOF

#######################################
# JSON summary
#######################################
python3 - <<PY
import json, os, pathlib
out = {
  "host": os.uname().nodename,
  "wwwroot": "$WWWROOT",
  "logdir": "$LOGDIR",
  "suspect_php": sum(1 for _ in open("$SUSPECT_PHP_LIST") if _.strip()),
  "content_ioc": sum(1 for _ in open("$SCAN_HITS") if _.strip()),
  "cross_site_md5_groups": sum(1 for _ in open("$HASH_DUPES") if _.startswith("MD5=")) if os.path.isfile("$HASH_DUPES") else 0,
  "gap_lines": sum(1 for _ in open("$GAP_FILE") if _.strip()) if os.path.isfile("$GAP_FILE") else 0,
  "report": "$REPORT",
}
pathlib.Path("$JSON").write_text(json.dumps(out, ensure_ascii=False, indent=2), encoding="utf-8")
print(json.dumps(out, ensure_ascii=False))
PY

section "7. 输出文件"
bullet "报告: \`$REPORT\`"
bullet "摘要 JSON: \`$JSON\`"
bullet "目录: \`$OUT_DIR\`"

log "Done. Report: $REPORT"
echo
echo "==== SUMMARY ===="
cat "$JSON"
echo
echo "Full report: $REPORT"
