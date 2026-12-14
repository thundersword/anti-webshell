#!/bin/bash
#######################################
# Multi-site management for webshell monitor
#
# Usage:
#   manage_sites.sh install
#   manage_sites.sh sync-audit
#   manage_sites.sh add-site <site_id> <project_dir> [profile]
#   manage_sites.sh remove-site <site_id>
#   manage_sites.sh list-sites
#   manage_sites.sh start|stop|restart|status <site_id>
#   manage_sites.sh migrate-legacy <site_id> <project_dir> [profile]
#   manage_sites.sh ensure-self [--no-lock]
#   manage_sites.sh lock-self | unlock-self | disable-self [--purge]
#######################################

set -euo pipefail

SCRIPT_HOME="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# No hardcoded /opt/... defaults: set WEBSHELL_INSTALL_DIR / WEBSHELL_CONFIG_ROOT,
# or run the installed copy (SCRIPT_HOME is then the install dir).
INSTALL_DIR="${WEBSHELL_INSTALL_DIR:-}"
CONFIG_ROOT="${WEBSHELL_CONFIG_ROOT:-}"
LOG_ROOT="${WEBSHELL_LOG_ROOT:-/var/log/webshell}"
SERVICE_TEMPLATE="webshell-monitor@.service"
# Copied for later add-site. cmd_install does not execute this script.
RENDER_SITE_CONFIG="$SCRIPT_HOME/render_site_config.sh"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

print_msg() { echo -e "${GREEN}[$(date '+%H:%M:%S')]${NC} $1"; }
print_error() { echo -e "${RED}[ERROR]${NC} $1"; }
print_warning() { echo -e "${YELLOW}[WARNING]${NC} $1"; }

require_root() {
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        print_error "请使用 root 权限运行"
        exit 1
    fi
}

resolve_install_paths() {
    if [ -z "$INSTALL_DIR" ]; then
        if [ -x "$SCRIPT_HOME/webshell_monitor.sh" ]; then
            INSTALL_DIR="$SCRIPT_HOME"
        else
            print_error "未设置 WEBSHELL_INSTALL_DIR（且当前目录不像已安装的引擎树）"
            exit 1
        fi
    fi
    if [ -z "$CONFIG_ROOT" ]; then
        local env_file="$INSTALL_DIR/engine.env" line val
        if [ -f "$env_file" ]; then
            while IFS= read -r line || [ -n "$line" ]; do
                case "$line" in
                    ''|\#*) continue ;;
                    WEBSHELL_CONFIG_ROOT=*)
                        val="${line#WEBSHELL_CONFIG_ROOT=}"
                        val="${val#\"}"
                        val="${val%\"}"
                        val="${val#\'}"
                        val="${val%\'}"
                        if [ -n "$val" ]; then
                            CONFIG_ROOT="$val"
                            break
                        fi
                        ;;
                esac
            done < "$env_file"
        fi
    fi
    if [ -z "$CONFIG_ROOT" ]; then
        local unit="/etc/systemd/system/webshell-monitor@.service" raw
        if [ -f "$unit" ]; then
            raw=$(grep -E '^Environment=WEBSHELL_CONFIG_ROOT=' "$unit" 2>/dev/null | head -1 || true)
            if [ -n "$raw" ]; then
                CONFIG_ROOT="${raw#Environment=WEBSHELL_CONFIG_ROOT=}"
            fi
        fi
    fi
    if [ -z "$CONFIG_ROOT" ]; then
        print_error "未设置 WEBSHELL_CONFIG_ROOT（站点 conf 目录，例如 …/webshell-monitor/sites）"
        exit 1
    fi
    export WEBSHELL_CONFIG_ROOT="$CONFIG_ROOT"
    export WEBSHELL_INSTALL_DIR="$INSTALL_DIR"
}

install_unit_template() {
    local src=$1
    local dest=$2
    if [ ! -f "$src" ]; then
        return 1
    fi
    sed -e "s|@WEBSHELL_INSTALL_DIR@|${INSTALL_DIR}|g" \
        -e "s|@WEBSHELL_CONFIG_ROOT@|${CONFIG_ROOT}|g" \
        "$src" > "$dest"
}

config_parent_dir() {
    local root="${CONFIG_ROOT%/}"
    if [ "$(basename "$root")" = "sites" ]; then
        dirname "$root"
    else
        printf '%s\n' "$root"
    fi
}

# Prefer a Baota/wwwlogs host log when HOST is known; else nginx/apache default.
guess_access_log() {
    local probe_root="${1:-/}"
    local host="${2:-}"
    local wwwlogs nginx apache candidate
    wwwlogs="${probe_root%/}/www/wwwlogs"
    if [ -n "$host" ]; then
        for candidate in \
            "$wwwlogs/${host}.log" \
            "$wwwlogs/${host}-access.log" \
            "$wwwlogs/access_${host}.log"; do
            if [ -f "$candidate" ]; then
                printf '%s\n' "$candidate"
                return 0
            fi
        done
    fi
    if [ -d "$wwwlogs" ]; then
        # Single unambiguous *.log under wwwlogs
        local matches=()
        while IFS= read -r candidate; do
            matches+=("$candidate")
        done < <(find "$wwwlogs" -maxdepth 1 -type f -name '*.log' 2>/dev/null | head -n 5)
        if [ "${#matches[@]}" -eq 1 ]; then
            printf '%s\n' "${matches[0]}"
            return 0
        fi
    fi
    nginx="${probe_root%/}/var/log/nginx/access.log"
    apache="${probe_root%/}/var/log/apache2/access.log"
    if [ -f "$nginx" ]; then
        printf '%s\n' "$nginx"
        return 0
    fi
    if [ -f "$apache" ]; then
        printf '%s\n' "$apache"
        return 0
    fi
    return 1
}

prepare_investigate_conf() {
    local dest="$1"
    local probe_root="${2:-/}"
    if [ -f "$dest" ]; then
        return 0
    fi
    local access=""
    access="$(guess_access_log "$probe_root" "")" || access=""
    mkdir -p "$(dirname "$dest")"
    cat > "$dest" << EOF
DEFAULT_ACCESS_LOG="$access"
AUTH_LOG="/var/log/auth.log"
AUDIT_LOG="/var/log/audit/audit.log"
HUNT_ON_QUARANTINE=true
HUNT_MIN_INTERVAL_SEC=7200
HUNT_ALERT_ON_HITS=true
EOF
}

cmd_install() {
    require_root
    if [ -z "${WEBSHELL_INSTALL_DIR:-}" ]; then
        print_error "install 必须设置 WEBSHELL_INSTALL_DIR（引擎安装目标目录）"
        exit 1
    fi
    if [ -z "${WEBSHELL_CONFIG_ROOT:-}" ]; then
        print_error "install 必须设置 WEBSHELL_CONFIG_ROOT（站点 conf 目录）"
        exit 1
    fi
    INSTALL_DIR="$WEBSHELL_INSTALL_DIR"
    CONFIG_ROOT="$WEBSHELL_CONFIG_ROOT"
    print_msg "安装 webshell monitor 引擎与 systemd 模板..."
    print_msg "INSTALL_DIR=$INSTALL_DIR CONFIG_ROOT=$CONFIG_ROOT"

    mkdir -p "$INSTALL_DIR" "$CONFIG_ROOT" "$LOG_ROOT" \
        /var/quarantine /var/webshell_backup

    # 自保可能已对 INSTALL_DIR 下脚本 chattr +i，覆盖前先去掉
    if command -v chattr >/dev/null 2>&1; then
        find "$INSTALL_DIR" -maxdepth 1 -type f \( -name '*.sh' -o -name '*.py' \) \
            -exec chattr -i {} + 2>/dev/null || true
    fi

    # CLI / sudo 无 -E 时仍能找到站点 conf（webshell_monitor.sh 会读此文件）
    cat > "$INSTALL_DIR/engine.env" << EOF
WEBSHELL_INSTALL_DIR=$INSTALL_DIR
WEBSHELL_CONFIG_ROOT=$CONFIG_ROOT
EOF
    chmod 600 "$INSTALL_DIR/engine.env" 2>/dev/null || true

    cp "$SCRIPT_HOME/webshell_monitor.sh" "$INSTALL_DIR/"
    cp "$RENDER_SITE_CONFIG" "$INSTALL_DIR/"
    cp "$SCRIPT_HOME/render_controlplane.sh" "$INSTALL_DIR/"
    cp "$SCRIPT_HOME/manage_sites.sh" "$INSTALL_DIR/"
    cp "$SCRIPT_HOME/sync_audit.sh" "$INSTALL_DIR/"
    cp "$SCRIPT_HOME/webshell_investigate.sh" "$INSTALL_DIR/"
    cp "$SCRIPT_HOME/webshell_investigate.py" "$INSTALL_DIR/"
    cp "$SCRIPT_HOME/alert_digest.sh" "$INSTALL_DIR/"
    cp "$SCRIPT_HOME/incident_method_hunt.sh" "$INSTALL_DIR/"
    cp "$SCRIPT_HOME/webshell_method_hunt.sh" "$INSTALL_DIR/"
    chmod +x "$INSTALL_DIR"/*.sh
    chmod +x "$INSTALL_DIR/sync_audit.sh"
    chmod +x "$INSTALL_DIR/webshell_investigate.sh"
    chmod +x "$INSTALL_DIR/incident_method_hunt.sh"
    chmod +x "$INSTALL_DIR/webshell_method_hunt.sh"

    mkdir -p "$INSTALL_DIR/profiles" "$INSTALL_DIR/rules"
    cp -a "$SCRIPT_HOME/profiles/." "$INSTALL_DIR/profiles/"
    cp -a "$SCRIPT_HOME/rules/." "$INSTALL_DIR/rules/"
    mkdir -p "$LOG_ROOT/cross-site-hunt"

    if ! install_unit_template "$SCRIPT_HOME/systemd/$SERVICE_TEMPLATE" \
        "/etc/systemd/system/$SERVICE_TEMPLATE"; then
        cat > "/etc/systemd/system/$SERVICE_TEMPLATE" << EOF
[Unit]
Description=Webshell Real-time Monitor for site %i
After=network.target

[Service]
Type=simple
User=root
WorkingDirectory=$INSTALL_DIR
Environment=WEBSHELL_CONFIG_ROOT=$CONFIG_ROOT
ExecStart=$INSTALL_DIR/webshell_monitor.sh --site %i
Restart=always
RestartSec=10
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
    fi

    # logrotate for per-site logs
    cat > /etc/logrotate.d/webshell-monitor << EOF
$LOG_ROOT/*.log {
    daily
    rotate 30
    compress
    delaycompress
    notifempty
    create 0644 root root
    sharedscripts
    postrotate
        systemctl reload 'webshell-monitor@*' > /dev/null 2>&1 || true
    endscript
}
EOF

    if ! grep -q "fs.inotify.max_user_watches" /etc/sysctl.conf 2>/dev/null; then
        echo "fs.inotify.max_user_watches=524288" >> /etc/sysctl.conf
        sysctl -p >/dev/null 2>&1 || true
    fi

    if ! command -v inotifywait &>/dev/null; then
        if command -v apt-get &>/dev/null; then
            apt-get update -qq
            apt-get install -y inotify-tools
        else
            print_warning "请手动安装 inotify-tools"
        fi
    fi

    # Disable legacy single-unit if present
    if systemctl list-unit-files | grep -q '^webshell-monitor.service'; then
        print_warning "检测到旧版 webshell-monitor.service，将禁用（请用 add-site 迁移）"
        systemctl stop webshell-monitor.service 2>/dev/null || true
        systemctl disable webshell-monitor.service 2>/dev/null || true
    fi

    if [ -f "$SCRIPT_HOME/systemd/webshell-alert-digest.service" ]; then
        install_unit_template "$SCRIPT_HOME/systemd/webshell-alert-digest.service" \
            /etc/systemd/system/webshell-alert-digest.service
        cp "$SCRIPT_HOME/systemd/webshell-alert-digest.timer" /etc/systemd/system/
    fi
    if [ -f "$SCRIPT_HOME/systemd/webshell-cross-site-hunt.service" ]; then
        install_unit_template "$SCRIPT_HOME/systemd/webshell-cross-site-hunt.service" \
            /etc/systemd/system/webshell-cross-site-hunt.service
        cp "$SCRIPT_HOME/systemd/webshell-cross-site-hunt.timer" /etc/systemd/system/
    fi

    systemctl daemon-reload
    systemctl enable --now webshell-alert-digest.timer >/dev/null 2>&1 || true
    systemctl enable --now webshell-cross-site-hunt.timer >/dev/null 2>&1 || true

    prepare_investigate_conf "$(config_parent_dir)/investigate.conf" /
    if command -v apt-get >/dev/null 2>&1 && ! command -v auditctl >/dev/null 2>&1; then
        apt-get update -qq || true
        apt-get install -y auditd || print_warning "auditd 未装上，时间线将缺少进程记录"
    fi
    CONFIG_ROOT="$CONFIG_ROOT" "$INSTALL_DIR/sync_audit.sh" || print_warning "审计规则未加载"
    systemctl restart 'webshell-monitor@*' || true

    print_msg "安装完成。下一步: $0 add-site <site_id> <project_dir> [profile]"
    echo ""
    echo "建议: 配置 WEBSHELL_UI_ROOT / WEBSHELL_BACKEND_DIR 后执行 $0 ensure-self"
    echo "发布流程: unlock-self → 更新 → lock-self"
}

cmd_add_site() {
    require_root
    local site_id="${1:-}"
    shift || true
    local project_dir="${1:-}"
    shift || true
    local profile="thinkphp"
    if [ $# -gt 0 ] && [[ "${1:-}" != --* ]]; then
        profile="$1"
        shift
    fi
    local extra_args=("$@")

    if [ -z "$site_id" ] || [ -z "$project_dir" ]; then
        print_error "用法: $0 add-site <site_id> <project_dir> [profile] [--alert-email ...]"
        exit 1
    fi

    if [ ! -x "$INSTALL_DIR/render_site_config.sh" ]; then
        print_error "未安装引擎，请先: $0 install"
        exit 1
    fi

    # If caller did not pass --access-log, try Baota /www/wwwlogs/<host>.log
    local has_access_log=0
    local arg host_guess="" access_guess=""
    for arg in "${extra_args[@]+"${extra_args[@]}"}"; do
        if [ "$arg" = "--access-log" ] || [[ "$arg" == --access-log=* ]]; then
            has_access_log=1
        fi
        if [ "$arg" = "--site-hosts" ]; then
            continue
        fi
    done
    local i=0
    while [ "$i" -lt "${#extra_args[@]}" ]; do
        if [ "${extra_args[$i]}" = "--site-hosts" ] && [ $((i + 1)) -lt "${#extra_args[@]}" ]; then
            host_guess="${extra_args[$((i + 1))]}"
            host_guess="${host_guess%% *}"
        elif [[ "${extra_args[$i]}" == --site-hosts=* ]]; then
            host_guess="${extra_args[$i]#--site-hosts=}"
            host_guess="${host_guess%% *}"
        fi
        i=$((i + 1))
    done
    if [ "$has_access_log" -eq 0 ]; then
        [ -n "$host_guess" ] || host_guess="$site_id"
        if access_guess="$(guess_access_log / "$host_guess")"; then
            extra_args+=(--access-log "$access_guess")
            print_msg "探测到访问日志: $access_guess"
        else
            print_warning "未配置 ACCESS_LOG，时间线不可用；请设置 --access-log /www/wwwlogs/<host>.log"
        fi
    fi

    PROFILES_DIR="$INSTALL_DIR/profiles" \
        "$INSTALL_DIR/render_site_config.sh" "$site_id" "$project_dir" "$profile" \
        --output-dir "$CONFIG_ROOT" "${extra_args[@]+"${extra_args[@]}"}"

    systemctl enable "webshell-monitor@${site_id}.service"
    systemctl restart "webshell-monitor@${site_id}.service"
    print_msg "站点已添加并启动: $site_id (profile=$profile)"
    systemctl --no-pager status "webshell-monitor@${site_id}.service" || true
    CONFIG_ROOT="$CONFIG_ROOT" "$INSTALL_DIR/sync_audit.sh" || print_warning "审计规则未加载"
}

cmd_remove_site() {
    require_root
    local site_id="${1:-}"
    if [ -z "$site_id" ]; then
        print_error "用法: $0 remove-site <site_id>"
        exit 1
    fi

    if [ "$site_id" = "controlplane" ]; then
        print_error "controlplane 只能用: $0 disable-self"
        exit 1
    fi

    systemctl stop "webshell-monitor@${site_id}.service" 2>/dev/null || true
    systemctl disable "webshell-monitor@${site_id}.service" 2>/dev/null || true

    rm -f "$CONFIG_ROOT/${site_id}.conf" \
          "$CONFIG_ROOT/${site_id}.critical" \
          "$CONFIG_ROOT/${site_id}.whitelist" \
          "$CONFIG_ROOT/${site_id}.watch"

    print_msg "已移除站点服务与配置: $site_id"
    print_warning "隔离区/备份未删除: /var/quarantine/$site_id /var/webshell_backup/$site_id"
    CONFIG_ROOT="$CONFIG_ROOT" "$INSTALL_DIR/sync_audit.sh" || print_warning "审计规则未加载"
}

cmd_sync_audit() {
    require_root
    CONFIG_ROOT="$CONFIG_ROOT" "$INSTALL_DIR/sync_audit.sh" || {
        print_warning "审计规则未加载"
        exit 1
    }
    if command -v systemctl >/dev/null 2>&1; then
        if ! systemctl is-active --quiet auditd; then
            print_warning "auditd 未运行"
            exit 1
        fi
    fi
}

cmd_ensure_self() {
    require_root
    local no_lock=0
    [[ "${1:-}" == "--no-lock" ]] && no_lock=1

    if [ ! -x "$INSTALL_DIR/webshell_monitor.sh" ]; then
        print_error "未安装引擎，请先: $0 install"
        exit 1
    fi

    # INSTALL_DIR 下 *.sh 会被 controlplane 标为关键文件（chattr +i）；更新前必须先去掉。
    clear_file_immutable() {
        command -v chattr >/dev/null 2>&1 || return 0
        local f
        for f in "$@"; do
            [ -e "$f" ] || continue
            chattr -i "$f" 2>/dev/null || true
        done
    }

    # 从仓库 scripts 调用时同步到 INSTALL_DIR；从已安装树调用时 SCRIPT_HOME==INSTALL_DIR，勿自拷。
    if [ -x "$SCRIPT_HOME/render_controlplane.sh" ]; then
        clear_file_immutable "$INSTALL_DIR/render_controlplane.sh"
        if [ "$(cd "$SCRIPT_HOME" && pwd)" != "$(cd "$INSTALL_DIR" && pwd)" ]; then
            cp "$SCRIPT_HOME/render_controlplane.sh" "$INSTALL_DIR/"
            chmod +x "$INSTALL_DIR/render_controlplane.sh"
        fi
    fi

    if [ ! -x "$INSTALL_DIR/render_controlplane.sh" ]; then
        print_error "缺少 render_controlplane.sh，请先: $0 install"
        exit 1
    fi
    chmod +x "$INSTALL_DIR/render_controlplane.sh" 2>/dev/null || true

    # install 不写 controlplane.conf；此处才渲染。显式传路径，便于找到 controlplane.env。
    export WEBSHELL_INSTALL_DIR="$INSTALL_DIR"
    export WEBSHELL_CONFIG_ROOT="$CONFIG_ROOT"
    # 渲染会重写 sites/controlplane.*，若仍带 +i 会失败
    clear_file_immutable \
        "$CONFIG_ROOT/controlplane.conf" \
        "$CONFIG_ROOT/controlplane.critical" \
        "$CONFIG_ROOT/controlplane.watch" \
        "$CONFIG_ROOT/controlplane.whitelist"
    print_msg "渲染 controlplane（CONFIG_ROOT=$CONFIG_ROOT）…"
    "$INSTALL_DIR/render_controlplane.sh"
    systemctl enable "webshell-monitor@controlplane.service"
    systemctl restart "webshell-monitor@controlplane.service"
    if [ "$no_lock" -eq 0 ]; then
        cmd_lock_self
    fi
    print_warning "请确认 Nginx 对 UI 根目录未启用 PHP（见 docs/DEPLOY.md）"
    print_msg "控制面自保已启用: controlplane"
}

cmd_lock_self() {
    require_root
    if [ ! -x "$INSTALL_DIR/webshell_monitor.sh" ]; then
        print_error "未安装引擎，请先: $0 install"
        exit 1
    fi
    WEBSHELL_CONFIG_ROOT="$CONFIG_ROOT" \
        "$INSTALL_DIR/webshell_monitor.sh" --site controlplane --lock
    print_msg "已锁定 controlplane 自保路径，当前文件已记为备份"
}

cmd_unlock_self() {
    require_root
    if [ ! -x "$INSTALL_DIR/webshell_monitor.sh" ]; then
        print_error "未安装引擎，请先: $0 install"
        exit 1
    fi
    WEBSHELL_CONFIG_ROOT="$CONFIG_ROOT" \
        "$INSTALL_DIR/webshell_monitor.sh" --site controlplane --unlock
    print_msg "已解锁 controlplane。发版放行到 lock-self 为止，期间 git pull 不会被隔离"
}

cmd_disable_self() {
    require_root
    local purge=0
    [[ "${1:-}" == "--purge" ]] && purge=1

    read -r -p "确认禁用控制面自保 controlplane? 输入 YES: " ans
    [[ "$ans" == "YES" ]] || { print_error "已取消"; exit 1; }

    cmd_unlock_self || true
    rm -f /run/webshell-monitor/release-controlplane
    systemctl stop "webshell-monitor@controlplane.service" 2>/dev/null || true
    systemctl disable "webshell-monitor@controlplane.service" 2>/dev/null || true

    if [ "$purge" -eq 1 ]; then
        # unlock 失败时 conf 可能仍带 chattr +i，强制去掉再删
        if command -v chattr >/dev/null 2>&1; then
            chattr -i \
                "$CONFIG_ROOT/controlplane.conf" \
                "$CONFIG_ROOT/controlplane.critical" \
                "$CONFIG_ROOT/controlplane.whitelist" \
                "$CONFIG_ROOT/controlplane.watch" 2>/dev/null || true
            if [ -f "$CONFIG_ROOT/controlplane.critical" ]; then
                while IFS= read -r f || [ -n "$f" ]; do
                    case "$f" in ''|\#*) continue ;; esac
                    chattr -i "$f" 2>/dev/null || true
                done < "$CONFIG_ROOT/controlplane.critical"
            fi
        fi
        rm -f "$CONFIG_ROOT/controlplane.conf" \
              "$CONFIG_ROOT/controlplane.critical" \
              "$CONFIG_ROOT/controlplane.whitelist" \
              "$CONFIG_ROOT/controlplane.watch"
        print_msg "已停用并清除 controlplane 配置"
    else
        print_msg "已停用 controlplane 服务（配置保留，可用 ensure-self 恢复）"
    fi
}

cmd_list_sites() {
    echo "已配置站点 ($CONFIG_ROOT):"
    echo "----------------------------------------"
    if [ ! -d "$CONFIG_ROOT" ] || [ -z "$(ls -A "$CONFIG_ROOT"/*.conf 2>/dev/null)" ]; then
        echo "(无)"
        return
    fi
    local conf site status
    for conf in "$CONFIG_ROOT"/*.conf; do
        site="$(basename "$conf" .conf)"
        status="$(systemctl is-active "webshell-monitor@${site}.service" 2>/dev/null || echo unknown)"
        # shellcheck source=/dev/null
        source "$conf"
        echo "  $site  status=$status  profile=${PROFILE:-?}  dir=${PROJECT_DIR:-?}"
    done
}

cmd_svc() {
    require_root
    local action="$1"
    local site_id="${2:-}"
    if [ -z "$site_id" ]; then
        print_error "用法: $0 $action <site_id>"
        exit 1
    fi
    systemctl "$action" "webshell-monitor@${site_id}.service"
}

cmd_migrate_legacy() {
    require_root
    local site_id="${1:-}"
    local project_dir="${2:-}"
    local profile="${3:-thinkphp}"

    if [ -z "$site_id" ] || [ -z "$project_dir" ]; then
        print_error "用法: $0 migrate-legacy <site_id> <project_dir> [profile]"
        exit 1
    fi

    print_msg "迁移旧版单站部署 -> 多站 site=$site_id ..."
    cmd_install
    cmd_add_site "$site_id" "$project_dir" "$profile"
    print_msg "迁移完成。旧备份若在 /var/webshell_backup/*.backup，请按相对路径重命名迁移到 /var/webshell_backup/$site_id/"
}

usage() {
    cat <<EOF
用法:
  $0 install
  $0 sync-audit
  $0 add-site <site_id> <project_dir> [profile] [render options...]
  $0 remove-site <site_id>
  $0 list-sites
  $0 start|stop|restart|status <site_id>
  $0 migrate-legacy <site_id> <project_dir> [profile]
  $0 ensure-self [--no-lock]
  $0 lock-self
  $0 unlock-self
  $0 disable-self [--purge]

  add-site 的 --alert-email / --wechat-webhook / --dingtalk-webhook 仅用于 render；
  全局告警请在 GUI「配置 → 告警配置」维护。

  路径（无代码内写死的 /opt/anti-webshell 等默认值）:
  export WEBSHELL_INSTALL_DIR=…   # install 必填；其它命令也可依赖已安装树
  export WEBSHELL_CONFIG_ROOT=…   # 站点 conf 目录（…/sites）
  ensure-self 还需 WEBSHELL_UI_ROOT、WEBSHELL_BACKEND_DIR（或 controlplane.env）

  sync-audit 按站点配置重写审计规则并加载。手工规则写
  \$WEBSHELL_CONFIG_PARENT/audit.local.rules（与 CONFIG_ROOT 同级）。

示例:
  export WEBSHELL_INSTALL_DIR=/path/to/engine WEBSHELL_CONFIG_ROOT=/path/to/sites
  $0 install
  $0 sync-audit
  $0 add-site blog /var/www/blog thinkphp --alert-email admin@example.com
  $0 list-sites
  $0 ensure-self
  $0 unlock-self
  $0 disable-self
EOF
}

main() {
    local cmd="${1:-}"
    shift || true
    case "$cmd" in
        ""|-h|--help|help) usage; exit 0 ;;
    esac
    if [ "$cmd" != "install" ]; then
        resolve_install_paths
    fi
    case "$cmd" in
        install) cmd_install ;;
        sync-audit) cmd_sync_audit ;;
        add-site) cmd_add_site "$@" ;;
        remove-site) cmd_remove_site "$@" ;;
        list-sites) cmd_list_sites ;;
        start|stop|restart|status) cmd_svc "$cmd" "$@" ;;
        migrate-legacy) cmd_migrate_legacy "$@" ;;
        ensure-self) cmd_ensure_self "$@" ;;
        lock-self) cmd_lock_self ;;
        unlock-self) cmd_unlock_self ;;
        disable-self) cmd_disable_self "$@" ;;
        -h|--help|help|"") usage ;;
        *) print_error "未知命令: $cmd"; usage; exit 1 ;;
    esac
}

main "$@"
