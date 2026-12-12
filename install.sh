#!/bin/sh
# Alpine/OpenRC and Debian 12+/systemd.
set -eu
umask 077
SERVICE=ss-alpine
DIR=/etc/ss-alpine
CONFIG=$DIR/config.json
RESTART_PENDING=$DIR/.restart-pending
MANAGER=$DIR/manage.sh
SHORTCUT=/usr/local/bin/ss
shortcut_temp='' cache_temp='' backup_temp=''
LAST_GOOD=$DIR/config.last-good.json
PENDING_DIR=$DIR/.pending-rollback
IP_CACHE=$DIR/.ip.cache
LOG_DIR=/var/log/ss-alpine
SCRIPT_URL=https://raw.githubusercontent.com/brian952700/alpine-shadowsocks/main/install.sh
operation='安装'
# User-facing output bypasses the detailed installation log.
exec 3>&1
cyan='' green='' yellow='' red='' reset=''
if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ] && [ -z "${NO_COLOR+x}" ]; then
    cyan=$(printf '\033[36m'); green=$(printf '\033[32m')
    yellow=$(printf '\033[33m'); red=$(printf '\033[31m'); reset=$(printf '\033[0m')
fi
log='' work='' temp='' unit_temp='' binary_temp='' restore_temp='' tty_hidden=0
lock_dir='' rollback_dir='' transaction=0
progress_pid=''
config_changed=0 unit_changed=0 binary_pending=0 binary_changed=0 enable_changed=0 service_touched=0
was_running=0 was_enabled=0
cleanup() {
    result=$?
    trap - EXIT
    stop_progress
    if [ "$tty_hidden" = 1 ]; then stty echo < /dev/tty || true; fi
    if [ "$transaction" = 1 ]; then
        if rollback >> "$log" 2>&1; then
            warn '已恢复上一次的配置和服务状态。'
        else
            warn "自动恢复未完成。备份目录：$rollback_dir"
            rollback_dir=''
        fi
    fi
    for staged_file in "$temp" "$unit_temp" "$binary_temp" "$restore_temp" "$shortcut_temp" "$cache_temp" "$backup_temp"; do
        if [ -n "$staged_file" ]; then rm -f "$staged_file" || true; fi
    done
    if [ -n "$rollback_dir" ]; then rm -rf "$rollback_dir" || true; fi
    if [ -n "$lock_dir" ]; then rmdir "$lock_dir" || true; fi
    if [ -n "$work" ]; then rm -rf "$work" || true; fi
    if [ "$result" -ne 0 ] && [ -n "$log" ]; then
        printf '\n%s  × %s未完成%s\n  详细日志：%s\n\n' "$red" "$operation" "$reset" "$log" >&3
        tail -n 15 "$log" >&3 || true
    fi
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' HUP TERM
fail() { printf '\n%s  × %s%s\n' "$red" "$*" "$reset" >&3; exit 1; }
line() { printf '\n  ────────────────────────────────────────\n\n' >&3; }
heading() {
    printf '\n  ────────────────────────────────────────\n\n%s  Shadowsocks 安装助手%s\n  Debian / Alpine · IPv4 + IPv6\n  系统       %s\n\n  ────────────────────────────────────────\n\n' \
        "$cyan" "$reset" "${PRETTY_NAME:-$ID}" >&3
}
step() { printf '%s  [%s/5] %s%s\n' "$cyan" "$1" "$2" "$reset" >&3; }
ok() { printf '%s        ✓ %s%s\n\n' "$green" "$*" "$reset" >&3; }
warn() { printf '%s  ! %s%s\n' "$yellow" "$*" "$reset" >&3; }
stop_progress() {
    if [ -n "$progress_pid" ]; then
        kill "$progress_pid" 2>/dev/null || true
        wait "$progress_pid" 2>/dev/null || true
        progress_pid=''
        printf '\r\033[K' >&3
    fi
}
progress_heartbeat() {
    # The installer owns cleanup. This subprocess only owns its sleep timer.
    trap - EXIT HUP INT
    timer=''
    trap 'if [ -n "$timer" ]; then kill "$timer" 2>/dev/null || true; fi; exit 0' TERM
    elapsed=0
    delay=3
    while :; do
        sleep "$delay" &
        timer=$!
        wait "$timer" || return
        timer=''
        elapsed=$((elapsed + delay))
        printf '\r\033[K        … 正在处理（已等待 %s 秒）' "$elapsed" >&3
        delay=1
    done
}
run_install_task() {
    task_label=$1
    shift
    task_started=$(date +%s)
    printf '        → %s\n' "$task_label" >&3
    if [ -t 3 ] && [ "${TERM:-dumb}" != dumb ] && [ "$original_action" != --non-interactive ]; then
        progress_heartbeat &
        progress_pid=$!
    fi
    task_status=0
    "$@" || task_status=$?
    stop_progress
    task_elapsed=$(($(date +%s) - task_started))
    if [ "$task_elapsed" -lt 0 ]; then task_elapsed=0; fi
    if [ "$task_status" -eq 0 ]; then
        printf '        %s✓ 完成%s（%s 秒）\n' "$green" "$reset" "$task_elapsed" >&3
    else
        printf '        %s× %s失败%s（退出码 %s，耗时 %s 秒）\n' \
            "$red" "$task_label" "$reset" "$task_status" "$task_elapsed" >&3
    fi
    return "$task_status"
}
verify_archive() {
    printf '%s  %s\n' "$1" "$2" | sha256sum -c -
}
prompt() {
    printf '  %s [%s]：' "$1" "$2" >&3
    read_answer
}
read_answer() {
    IFS= read -r answer < /dev/tty || fail "未读取到输入"
}
interactive_config() {
    if [ ! -t 0 ] || [ ! -t 1 ]; then fail "交互模式需要终端；自动安装请去掉 --interactive"; fi
    heading
    if [ -f "$CONFIG" ]; then
        printf '%s  ! 检测到已有配置，将保留端口、密码和加密方式。%s\n  保留配置并升级？y/N [N]：' "$yellow" "$reset" >&3
        read_answer
        case "$answer" in y|Y) ;; *) printf '  已取消，未修改安装。\n' >&3; exit 0;; esac
    else
        prompt '监听端口' "${SS_PORT:-22335}"; SS_PORT=${answer:-${SS_PORT:-22335}}
        prompt '加密方式' "${SS_METHOD:-aes-256-gcm}"; SS_METHOD=${answer:-${SS_METHOD:-aes-256-gcm}}
        prompt '监听地址（:: 双栈 / 0.0.0.0 IPv4）' "${SS_LISTEN:-::}"; SS_LISTEN=${answer:-${SS_LISTEN:-::}}
        if [ "${SS_PASSWORD+x}" ]; then
            printf '  密码 [回车使用 SS_PASSWORD，输入隐藏]：' >&3
        else
            printf '  密码 [回车随机生成，输入隐藏]：' >&3
        fi
        stty -echo < /dev/tty
        tty_hidden=1
        IFS= read -r answer < /dev/tty || fail "未读取到密码"
        stty echo < /dev/tty
        tty_hidden=0
        printf '\n' >&3
        if [ -n "$answer" ]; then SS_PASSWORD=$answer; fi
        prompt '公网域名或 IP（保存供菜单使用，留空自动查询）' "${SS_HOST:-自动}"
        SS_HOST=${answer:-${SS_HOST:-}}
        printf '\n  端口 %s · %s · 监听 %s\n  开始安装？Y/n [Y]：' "$SS_PORT" "$SS_METHOD" "$SS_LISTEN" >&3
        read_answer
        case "$answer" in n|N) printf '  已取消，未修改安装。\n' >&3; exit 0;; esac
    fi
}
usage() {
    cat <<'EOF'
用法：sh install.sh [install|menu|show|start|stop|restart|status|uninstall]
首次安装在终端中默认询问配置。--non-interactive 跳过询问，--interactive 强制交互。
SS_PORT / SS_PASSWORD / SS_METHOD 仅用于首次安装；其他选项见说明：
  SS_PORT=22335
  SS_PASSWORD=自定义密码（未设置则随机生成）
  SS_METHOD=aes-256-gcm（或 chacha20-ietf-poly1305 / aes-128-gcm）
  SS_HOST=公网IP或域名（首次安装保存，运行菜单或 show 时临时指定）
  SS_PUBLIC_PORT=首次安装的公网映射端口（默认与监听端口相同）
  SS_LISTEN=::（首次默认双栈；已有安装仅在显式设置时修改监听）
  SS_REFRESH=1（重新安装依赖和程序；平时复用已安装版本）
  SS_START=0（仅安装和启用服务，暂不启动；默认 1）
EOF
}
# Single quotes below preserve jq variables for jq, not the shell.
# Shared view of the original single-user format and both server array names.
# shellcheck disable=SC2016
user_filters='
    def entries_all:
        . as $base
        | [(. | del(.servers,.shadowsocks) | .display_name = (.ss_name // "admin")),
           ((.servers // .shadowsocks // [])[] |
             .display_name = (.remarks // .name // ("user-" + ((.server_port // .port) | tostring))))]
        | map(.server_port = (.server_port // .port)
            | .server = (.server // .address)
            | .mode = (.mode // $base.mode // "tcp_only")
            | .public_port = (.ss_public_port // .server_port));
    def users: entries_all | [.[0]] + (.[1:] | map(select(.disabled != true)));
    def normalize:
        if has("shadowsocks") then .servers = .shadowsocks | del(.shadowsocks) else . end;
    def port_ok: type == "number" and . == floor and . >= 1 and . <= 65535;
    def valid_address:
        type == "string" and length > 0 and length <= 253 and
        (if contains(":") then
            (split("::") | length <= 2) and
            (if contains("::") then
                (split("::") | map(select(length > 0) | split(":")) | add // []) as $parts
                | ($parts | length < 8) and all($parts[]; test("^[0-9a-fA-F]{1,4}$"))
             else test("^([0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}$") end)
         elif test("^[0-9.]+$") then
            split(".") | length == 4 and all(.[]; test("^(0|[1-9][0-9]{0,2})$") and tonumber <= 255)
         else rtrimstr(".") | split(".") | all(.[]; test("^[a-zA-Z0-9_]([a-zA-Z0-9_-]{0,61}[a-zA-Z0-9_])?$")) end);
'
config_jq() {
    filter=$1
    json_file=$2
    shift 2
    jq "$@" "$user_filters $filter" "$json_file"
}

valid_host() {
    case "$1" in ''|*[!a-zA-Z0-9.:_-]*) return 1;; esac
    jq -ne --arg host "$1" "$user_filters "'$host | valid_address' >/dev/null
}

resolve_link_host() {
    host=${SS_HOST:-$1}
    if [ -z "$host" ]; then
        now=$(date +%s)
        if [ -f "$IP_CACHE" ]; then
            read -r cached_at cached_ip < "$IP_CACHE" || cached_at=''
            case "$cached_at" in
                ''|*[!0-9]*) ;;
                *) if [ "$now" -ge "$cached_at" ] && [ "$((now - cached_at))" -lt 600 ]; then host=$cached_ip; fi;;
            esac
        fi
        if [ -z "$host" ]; then
            printf '  正在查询公网 IP…\n' >&3
            for family in 4 6; do
                if [ "$family" = 4 ]; then endpoint=api.ipify.org; else endpoint=api6.ipify.org; fi
                host=$(curl "-$family" -fsS --connect-timeout 3 --max-time 5 "https://$endpoint" 2>/dev/null) || host=''
                if valid_host "$host"; then break; fi
                host=''
            done
            [ -n "$host" ] || return 1
            cache_temp=$(mktemp "$DIR/.ip.XXXXXX") || return 1
            printf '%s %s\n' "$now" "$host" > "$cache_temp" && mv -f "$cache_temp" "$IP_CACHE" || return 1
            cache_temp=''
        fi
    fi
    valid_host "$host" || return 1
    case "$host" in *:*) host="[$host]";; esac
}

# Encode all SIP002 links in one jq invocation, including URL-safe Base64 and tags.
print_links() {
    # shellcheck disable=SC2016
    config_jq '
        def link:
            (.method + ":" + .password | @base64 | gsub("\\+";"-") | gsub("/";"_") | sub("=+$";"")) as $cred
            | "ss://\($cred)@\($host):\(.public_port)#\(.display_name | @uri)";
        users[] | select($port == 0 or .server_port == $port)
        | if $port == 0 then "  \(.display_name)  ·  \(.public_port)\n\(link)\n" else link end
    ' "$CONFIG" -er --arg host "$host" --argjson port "$1" >&3
}

show() {
    [ -f "$CONFIG" ] || fail '尚未安装'
    selected_port=${1:-$(jq -r .server_port "$CONFIG")}
    line
    # shellcheck disable=SC2016
    config_jq '
        users[] | select(.server_port == $port)
        | "  用户       \(.display_name)\n  监听地址   \(.server)\n  端口       \(.server_port) · \(.mode)\n"
          + (if .public_port != .server_port then "  公网端口   \(.public_port)\n" else "" end)
          + "  加密方式   \(.method)"
    ' "$CONFIG" -er --argjson port "$selected_port" >&3 || fail '未找到该用户'
    if resolve_link_host "$(jq -r '.ss_host // empty' "$CONFIG")"; then
        printf '\n%s  客户端导入链接（含密码）%s\n\n' "$green" "$reset" >&3
        print_links "$selected_port"
    else
        warn '公网地址查询失败，请在 ss 菜单第 9 项设置域名或 IP。'
    fi
}

interactive=0
case "${1:-install}" in -h|--help|help) usage; exit 0;; esac
[ "$#" -le 1 ] || { usage; exit 1; }
original_action=${1:-install}
action=$original_action
case "$action" in
    --interactive) interactive=1; action=install;;
    --non-interactive) action=install;;
    install)
        if [ ! -f "$CONFIG" ] && [ -t 0 ] && [ -t 1 ]; then interactive=1; fi;;
esac
case "$action" in install|menu|show|start|stop|restart|status|uninstall) ;; *) usage; exit 1;; esac
[ "$(id -u)" -eq 0 ] || fail "请以 root 运行"
[ -f /etc/os-release ] || fail "无法识别系统"
# shellcheck disable=SC1091
. /etc/os-release
case "$ID" in
    alpine) platform=alpine; binary=/usr/bin/ssserver;;
    debian)
        major=${VERSION_ID%%.*}
        case "$major" in ''|*[!0-9]*) fail "需要 Debian 12 或以上正式版本";; esac
        [ "$major" -ge 12 ] || fail "需要 Debian 12 或以上"
        platform=debian; binary=/usr/local/bin/ssserver;;
    *) fail "仅支持 Alpine Linux 和 Debian 12 及以上";;
esac
if [ "$platform" = alpine ]; then unit="/etc/init.d/$SERVICE"; else unit="/etc/systemd/system/$SERVICE.service"; fi

service_action() {
    if [ "$platform" = alpine ]; then
        rc-service "$SERVICE" "$1"
    else
        systemctl --no-pager --full "$1" "$SERVICE.service"
    fi
}

service_running() {
    if [ "$platform" = debian ]; then
        systemctl is-active --quiet "$SERVICE.service"
    else
        service_action status >/dev/null 2>&1
    fi
}

config_drifted() {
    [ -f "$LAST_GOOD" ] && ! cmp -s "$CONFIG" "$LAST_GOOD"
}

# Keep one installer or service mutation active at a time.
acquire_lock() {
    mkdir -p /run/lock
    if mkdir /run/lock/ss-alpine.install 2>/dev/null; then
        lock_dir=/run/lock/ss-alpine.install
    else
        fail "已有安装或服务操作持有 /run/lock/ss-alpine.install；确认没有脚本运行后才能移除该目录"
    fi
}

service_enabled() {
    if [ "$platform" = alpine ]; then
        rc-update show default | awk -v service="$SERVICE" '$1 == service { found = 1 } END { exit !found }'
    else
        systemctl is-enabled --quiet "$SERVICE.service"
    fi
}

set_service_enabled() {
    if [ "$platform" = alpine ]; then
        rc-update "$2" "$SERVICE" default
    else
        systemctl "$1" "$SERVICE.service"
    fi
}

# Filenames are generated by mktemp under root-owned directories.
recent_files() {
    # shellcheck disable=SC2012
    ls -1t "$1".?????? 2>/dev/null || true
}

rotate_files() {
    recent_files "$1" | awk -v keep="$2" 'NR > keep' |
        while IFS= read -r old_file; do rm -f "$old_file" || warn "清理失败 $old_file"; done
}

open_log() {
    mkdir -p "$LOG_DIR"
    chmod 700 "$LOG_DIR"
    log=$(mktemp "$LOG_DIR/install.log.XXXXXX")
    printf '%s  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$operation" >> "$log"
    rotate_files "$LOG_DIR/install.log" 10
}

backup_config() {
    backup_temp=$(mktemp "$DIR/.backup.XXXXXX")
    cat "$1" > "$backup_temp"
    backup_path="$CONFIG.bak.${backup_temp##*.}"
    mv -f "$backup_temp" "$backup_path"
    backup_temp=''
    rotate_files "$CONFIG.bak" 5
}

mark_good() {
    if ! cmp -s "$CONFIG" "$LAST_GOOD"; then
        backup_temp=$(mktemp "$DIR/.good.XXXXXX")
        cat "$CONFIG" > "$backup_temp"
        mv -f "$backup_temp" "$LAST_GOOD"
        backup_temp=''
    fi
}

clear_pending() {
    rm -f "$RESTART_PENDING"
    if [ -d "$PENDING_DIR" ]; then rm -rf "$PENDING_DIR"; fi
}

# Keep the first pre-upgrade state across repeated prepare-only runs.
save_pending() {
    if [ ! -d "$PENDING_DIR" ] && [ -f "$rollback_dir/config" ] && [ -f "$rollback_dir/unit" ]; then
        mkdir "$rollback_dir/prior"
        cp -p "$rollback_dir/config" "$rollback_dir/unit" "$rollback_dir/prior/"
        if [ "$platform" = debian ] && [ -f "$binary" ]; then
            if [ "$binary_changed" = 1 ] && [ -f "$rollback_dir/binary" ]; then
                cp -p "$rollback_dir/binary" "$rollback_dir/prior/binary"
            else
                cp -p "$binary" "$rollback_dir/prior/binary"
            fi
        fi
        mv "$rollback_dir/prior" "$PENDING_DIR"
    fi
    : > "$RESTART_PENDING"
}

activate_service() {
    if [ "$was_running" = 0 ]; then
        service_touched=1
        service_action start
    elif [ "$1" = 1 ] || [ -f "$RESTART_PENDING" ]; then
        service_touched=1
        service_action restart
    fi
    wait_for_service || fail '服务未就绪，请检查监听地址、端口和日志。'
    mark_good
    clear_pending
    transaction=0
}

restore_file() {
    if [ -e "$1" ] || [ -L "$1" ]; then
        restore_temp=$(mktemp "${2}.restore.XXXXXX") || return 1
        cp -pP "$1" "$restore_temp" || return 1
        mv -f "$restore_temp" "$2" || return 1
        restore_temp=''
    else
        rm -f "$2"
    fi
}

rollback() {
    rollback_failed=0
    if [ "$service_touched" = 1 ]; then
        if ! service_action stop; then
            if service_running; then rollback_failed=1; fi
        fi
    fi
    if [ "$enable_changed" = 1 ] && [ "$was_enabled" = 0 ]; then
        if service_enabled; then set_service_enabled disable del || rollback_failed=1; fi
    fi
    if [ "$config_changed" = 1 ]; then
        restore_file "$rollback_dir/config" "$CONFIG" || rollback_failed=1
    fi
    if [ "$unit_changed" = 1 ]; then
        restore_file "$rollback_dir/unit" "$unit" || rollback_failed=1
        if [ "$platform" = debian ] && [ -d /run/systemd/system ]; then
            systemctl daemon-reload || rollback_failed=1
        fi
    fi
    if [ "$binary_changed" = 1 ]; then
        restore_file "$rollback_dir/binary" "$binary" || rollback_failed=1
    fi
    # A previous prepare-only run may already have overwritten the live files.
    if [ "$service_touched" = 1 ] && [ -f "$RESTART_PENDING" ] && [ -d "$PENDING_DIR" ]; then
        restore_file "$PENDING_DIR/config" "$CONFIG" || rollback_failed=1
        restore_file "$PENDING_DIR/unit" "$unit" || rollback_failed=1
        if [ "$platform" = debian ]; then
            if [ -f "$PENDING_DIR/binary" ]; then
                restore_file "$PENDING_DIR/binary" "$binary" || rollback_failed=1
            fi
            systemctl daemon-reload || rollback_failed=1
        fi
    elif [ "$service_touched" = 1 ] && [ -f "$LAST_GOOD" ] &&
         { [ -f "$RESTART_PENDING" ] || [ "$action" = restart ] || [ "$action" = start ] || config_drifted; }; then
        restore_temp=$(mktemp "$DIR/.restore.XXXXXX") || return 1
        install -m 640 -o root -g "$SERVICE" "$LAST_GOOD" "$restore_temp" || return 1
        mv -f "$restore_temp" "$CONFIG" || return 1
        restore_temp=''
    fi
    if [ "$service_touched" = 1 ] && [ "$was_running" = 1 ]; then
        if ! service_action start || ! wait_for_service; then rollback_failed=1; fi
    fi
    if [ "$rollback_failed" = 0 ] && [ "$service_touched" = 1 ] && [ -f "$RESTART_PENDING" ]; then
        clear_pending || return 1
    fi
    [ "$rollback_failed" = 0 ]
}

validate_config() {
    config_jq '
        def require_ok(condition; message): if condition then . else error(message) end;
        require_ok(length == 1; "只允许一份 JSON 配置") | .[0]
        | require_ok(type == "object"; "配置必须是一个 JSON 对象")
        | require_ok((has("servers") and has("shadowsocks") | not); "不能同时使用两种用户数组")
        | require_ok((if has("servers") then .servers elif has("shadowsocks") then .shadowsocks else [] end | type == "array"); "用户列表格式有误")
        | require_ok((.ss_host == null or (.ss_host | valid_address)); "公网地址无效")
        | require_ok((.ipv6_only == null or (.ipv6_only | type == "boolean")); "ipv6_only 格式有误")
        | require_ok(.server != null and .server_port != null; "缺少主用户监听地址或端口")
        | require_ok(all(., (.servers // .shadowsocks // [])[];
            type == "object" and .server != false and .server_port != false
            and .mode != false and .ss_public_port != false
            and (.disabled == null or (.disabled | type == "boolean"))); "用户配置字段类型错误")
        | entries_all
        | map(
            require_ok((.server_port | port_ok and . >= 1024); "监听端口必须为 1024–65535")
            | require_ok((.public_port | port_ok); "公网端口必须为 1–65535")
            | require_ok((.server | valid_address); "端口 \(.server_port) 的监听地址无效")
            | require_ok((.method | IN("aes-128-gcm","aes-256-gcm","chacha20-ietf-poly1305")); "端口 \(.server_port) 的加密方式无效")
            | require_ok((.password | type == "string" and length > 0); "端口 \(.server_port) 的密码无效")
            | require_ok((.mode | IN("tcp_only","udp_only","tcp_and_udp")); "端口 \(.server_port) 的传输模式无效")
            | require_ok((.display_name | type == "string" and length > 0 and (test("[[:cntrl:]]") | not)); "用户名无效")
        )
        | require_ok((map(.server_port) | unique | length) == length; "监听端口重复")
        | require_ok((map(.public_port) | unique | length) == length; "公网端口重复")
        | require_ok((map(.display_name) | unique | length) == length; "用户名重复")
        | require_ok(all(.[1:][]; .display_name != "admin"); "admin 为主用户保留")
        | true
    ' "$1" -se >/dev/null 2>> "$log" || fail '配置检查失败，请查看下方日志。'
}

# OpenRC's supervisor pidfile and child_pid refer to different processes.
service_pid() {
    if [ "$platform" = alpine ]; then
        cat "/run/openrc/options/$SERVICE/child_pid"
    else
        systemctl show --property=MainPID --value "$SERVICE.service"
    fi
}

as_service_user() {
    setpriv --reuid "$SERVICE" --regid "$SERVICE" --clear-groups -- "$@"
}

# Sample all sockets once per poll. Only accept sockets owned by the service PID.
all_listeners_ready() {
    socket_rows=$(as_service_user ss -H -O -lntup) || return 1
    missing=$(printf '%s\n' "$socket_rows" | awk -v pid="$1" -v expected="$ready_listeners" '
        index($0, "pid=" pid ",") {
            port = $5
            sub(/^.*:/, "", port)
            if ($1 == "tcp" && $2 == "LISTEN") tcp[port] = 1
            if ($1 == "udp" && $2 == "UNCONN") udp[port] = 1
        }
        END {
            n = split(expected, checks, "\n")
            for (i = 1; i <= n; ++i) {
                split(checks[i], item, " ")
                p = item[1]
                if (item[2] != "udp_only" && !tcp[p]) print p "/TCP"
                if (item[2] != "tcp_only" && !udp[p]) print p "/UDP"
            }
        }') || return 1
    [ -z "$missing" ]
}

wait_for_service() (
    ready_listeners=$(config_jq 'users[] | [.server_port, .mode] | join(" ")' "$CONFIG" -er) || return 1
    missing='未取得服务进程或套接字信息'
    ready_binary=$(readlink -f "$binary") || return 1
    ready_uid=$(id -u "$SERVICE") || return 1
    attempt=0
    while [ "$attempt" -le 20 ]; do
        ready_pid=$(service_pid 2>/dev/null) || ready_pid=
        case "$ready_pid" in
            ''|0|*[!0-9]*) ;;
            *)
                if service_running &&
                    [ "$(as_service_user readlink "/proc/$ready_pid/exe" 2>/dev/null)" = "$ready_binary" ] &&
                    awk -v uid="$ready_uid" '$1 == "Uid:" && $3 == uid { found = 1 } END { exit !found }' "/proc/$ready_pid/status" 2>/dev/null &&
                    tr '\000' '\n' 2>/dev/null < "/proc/$ready_pid/cmdline" | awk -v config="$CONFIG" '
                        (previous == "-c" || previous == "--config") && $0 == config { found = 1 }
                        $0 == "--config=" config { found = 1 }
                        { previous = $0 }
                        END { exit !found }
                    ' &&
                    all_listeners_ready "$ready_pid" &&
                    [ "$(service_pid 2>/dev/null)" = "$ready_pid" ]; then
                    return 0
                fi
                ;;
        esac
        [ "$attempt" -lt 20 ] || break
        sleep 0.25
        attempt=$((attempt + 1))
    done
    printf '服务就绪检查超时，未确认的监听项\n%s\n' "$missing" >&2
    service_action status >&2 || true
    if [ "$platform" = debian ]; then
        journalctl --no-pager --unit "$SERVICE.service" --lines 15 >&2 || true
    fi
    return 1
)
managed_shortcut() {
    [ ! -L "$SHORTCUT" ] && [ -f "$SHORTCUT" ] &&
        grep -Fxq '# ss-alpine managed shortcut' "$SHORTCUT"
}

install_shortcut() {
    if [ ! -f "$0" ]; then
        warn '请先将安装脚本下载到文件再运行，以安装 ss 管理命令。'
        return
    fi
    shortcut_temp=$(mktemp "$DIR/.manage.XXXXXX")
    install -m 700 "$0" "$shortcut_temp"
    mv -f "$shortcut_temp" "$MANAGER"
    shortcut_temp=''
    mkdir -p /usr/local/bin
    if { [ -e "$SHORTCUT" ] || [ -L "$SHORTCUT" ]; } && ! managed_shortcut; then
        warn "已有 $SHORTCUT。菜单入口：sh $MANAGER menu"
        return
    fi
    shortcut_temp=$(mktemp /usr/local/bin/.ss-alpine.XXXXXX)
    cat > "$shortcut_temp" <<'EOF'
#!/bin/sh
# ss-alpine managed shortcut
if [ "$#" -eq 0 ] && [ -t 0 ] && [ -t 1 ] && [ "$(id -u)" = 0 ]; then
    exec /bin/sh /etc/ss-alpine/manage.sh menu
fi
for socket_tool in /usr/bin/ss /usr/sbin/ss /bin/ss /sbin/ss; do
    if [ -x "$socket_tool" ]; then exec "$socket_tool" "$@"; fi
done
printf '%s\n' '找不到系统 ss 命令。' >&2
exit 127
EOF
    chmod 755 "$shortcut_temp"
    mv -f "$shortcut_temp" "$SHORTCUT"
    shortcut_temp=''
    menu_cmd=ss
}

list_users() {
    config_jq '
        users | to_entries[]
        | "  \(.key+1). \(.value.display_name)  ·  \(.value.server_port)"
          + (if .value.public_port != .value.server_port then " → 公网 \(.value.public_port)" else "" end)
    ' "$CONFIG" -r >&3
}

list_user_links() {
    if ! resolve_link_host "$saved_host"; then
        list_users
        warn '公网 IP 查询失败，请通过第 9 项设置公网地址。'
        return
    fi
    printf '\n%s  用户及导入链接（含密码）%s\n\n' "$cyan" "$reset" >&3
    print_links 0
}

generate_password() {
    random_password=$(od -An -N 24 -tx1 /dev/urandom | tr -d ' \n')
    [ "${#random_password}" = 48 ] || fail '生成随机密码失败'
    printf '%s\n' "$random_password"
}

change_user_password() {
    printf '  新密码（留空随机生成，输入隐藏）：' >&3
    stty -echo < /dev/tty
    tty_hidden=1
    read_answer
    stty echo < /dev/tty
    tty_hidden=0
    printf '\n' >&3
    user_password=$answer
    if [ -z "$user_password" ]; then
        user_password=$(generate_password)
    fi
}

menu_header() {
    if service_running; then
        state="${green}运行中${reset}"
    else
        state="${yellow}未运行${reset}"
    fi
    if [ -f "$RESTART_PENDING" ]; then state="$state · 有待应用的配置"; fi
    if summary=$(config_jq '
        "\(users | length) 个用户  ·  监听 \(.server)" +
        (if .server == "::" and .ipv6_only != true then "（双栈）" else "" end)
        + "|" + (.ss_host // "")
    ' "$CONFIG" -er 2>/dev/null); then
        saved_host=${summary#*|}
        summary=${summary%%|*}
    else
        summary='配置无法读取，请用第 11 项恢复备份'
        saved_host=''
    fi
    printf '\n%s  ────────────────────────────────────────\n  Shadowsocks  ·  %s%s\n  %s  ·  %s\n  %s\n  公网地址  %s\n\n%s  用户管理%s\n  1. 查看所有用户及链接\n  2. 新增用户       3. 修改用户       4. 删除用户\n\n%s  服务管理%s\n  5. 启动服务       6. 停止服务       7. 重启服务\n  8. 查看日志\n\n%s  系统管理%s\n  9. 公网地址      10. 检查更新      11. 备份与恢复\n 12. 卸载服务       0. 退出\n\n  请选择：' \
        "$cyan" "$menu_version" "$reset" "$state" "${PRETTY_NAME:-$ID}" "$summary" "${SS_HOST:-${saved_host:-自动查询}}" \
        "$cyan" "$reset" "$cyan" "$reset" "$cyan" "$reset" >&3
}

confirm_action() {
    printf '  %s [y/N]：' "$1" >&3
    read_answer
    case "$answer" in y|Y) ;; *) exit 0;; esac
}

select_user() {
    list_users
    printf '\n  请选择用户编号 [0 返回]：' >&3
    read_answer
    case "$answer" in
        0|'') exit 0;;
        0*|*[!0-9]*|???????*) fail '请输入列表中的编号。';;
    esac
    # shellcheck disable=SC2016
    user_port=$(config_jq 'users[$index - 1].server_port // empty' "$CONFIG" -er --argjson index "$answer") || fail '未找到该编号。'
    # shellcheck disable=SC2016
    user_name=$(config_jq 'users[] | select(.server_port == $port) | .display_name' "$CONFIG" -r --argjson port "$user_port")
}

read_user_name() {
    printf '  用户名称（字母、数字、下划线或连字符）：' >&3
    read_answer
    case "$answer" in
        '') exit 0;;
        *[!a-zA-Z0-9_-]*) fail '用户名称格式有误。';;
    esac
    new_name=$answer
}

check_port() {
    case "$1" in ''|0*|*[!0-9]*|??????*) fail "端口必须为 $2–65535。";; esac
    if [ "$1" -lt "$2" ] || [ "$1" -gt 65535 ]; then fail "端口必须为 $2–65535。"; fi
}

recommend_port() {
    registered=$(config_jq 'entries_all[] | .server_port,.public_port' "$CONFIG" -r)
    listening=$(ss -H -lnut) || fail '无法查询已用端口。'
    printf '%s\n%s\n' "$registered" "$listening" | awk '
        NR == 1 { start = $1 }
        NF == 1 { used[$1] = 1; next }
        NF >= 5 { sub(/^.*:/, "", $5); used[$5] = 1 }
        END {
            for (i = 1; i <= 64512; i++) {
                port = 1024 + (start - 1024 + i) % 64512
                if (!(port in used)) { print port; exit }
            }
        }'
}

read_new_port() {
    suggested=$(recommend_port)
    [ -n "$suggested" ] || fail '未找到可用端口。'
    prompt '监听端口' "$suggested"
    new_port=${answer:-$suggested}
    check_port "$new_port" 1024
}

# Do not hold the service lock while the operator is typing.
lock_snapshot() {
    acquire_lock
    [ "$snapshot" = "$(sha256sum "$CONFIG")" ] || fail '配置已被其他操作更新，请重新选择。'
    open_log
}

apply_candidate() {
    validate_config "$temp"
    if cmp -s "$temp" "$CONFIG"; then ok '配置相同，已跳过'; return; fi
    if [ "$change" = add ] || { [ "$change" = port ] && [ "$new_port" != "$user_port" ]; }; then
        occupied=$(ss -H -lnut "sport = :$new_port") || fail '无法检查端口。'
        [ -z "$occupied" ] || fail "端口 $new_port 正在使用，请重新选择。"
    fi
    chown root:ss-alpine "$temp"
    chmod 640 "$temp"
    rollback_dir=$(mktemp -d "$DIR/.rollback.XXXXXX")
    cp -p "$CONFIG" "$rollback_dir/config"
    if service_running; then was_running=1; fi
    backup_config "$CONFIG"
    transaction=1
    config_changed=1
    mv -f "$temp" "$CONFIG"
    temp=''
    case "$change" in
        name|public|host)
            if cmp -s "$rollback_dir/config" "$LAST_GOOD"; then mark_good; fi
            ok '显示信息已保存'
            ;;
        *)
            if [ "$was_running" = 1 ]; then
                activate_service 1 >> "$log" 2>&1
                ok '新配置已生效'
            else
                if [ -f "$unit" ]; then cp -p "$unit" "$rollback_dir/unit"; fi
                save_pending
                warn '配置已保存，启动服务后生效。'
            fi
            ;;
    esac
    transaction=0
    printf '%s\n' '操作成功' >> "$log"
    rmdir "$lock_dir"
    lock_dir=''
}

edit_user() {
    change=$1
    new_port=0
    user_port=0
    new_name=''
    user_password=''
    if [ "$change" = add ]; then
        read_user_name
        read_new_port
        change_user_password
    else
        select_user
        if [ "$change" = delete ]; then
            [ "$user_port" != "$(jq -r .server_port "$CONFIG")" ] || fail '主用户不能删除。'
            confirm_action "确认删除 $user_name（端口 $user_port）？"
        else
            printf '\n  %s · %s\n  1. 修改用户名     2. 修改密码\n  3. 修改监听端口   4. 设置公网映射端口\n  5. 查看链接       0. 返回\n\n  请选择：' "$user_name" "$user_port" >&3
            read_answer
            case "$answer" in
                0|'') return;;
                1) change=name; read_user_name;;
                2) change=password; change_user_password;;
                3) change=port; read_new_port;;
                4)
                    change=public
                    prompt '公网端口（回车恢复为监听端口）' "$user_port"
                    new_port=${answer:-$user_port}
                    check_port "$new_port" 1
                    ;;
                5) show "$user_port"; return;;
                *) fail '请输入有效编号。';;
            esac
        fi
    fi
    operation="用户操作 $change"
    lock_snapshot
    temp=$(mktemp "$DIR/.config.XXXXXX")
    printf '%s' "$user_password" | jq -Rs --arg op "$change" --argjson port "$user_port" \
        --argjson new "$new_port" --arg name "$new_name" --slurpfile current "$CONFIG" "$user_filters"'
        . as $password
        | def update_user:
            if $op == "password" then .password = $password
            elif $op == "name" then del(.name) | .remarks = $name
            elif $op == "port" then del(.port) | .server_port = $new
            elif $op == "public" then
                if $new == $port then del(.ss_public_port) else .ss_public_port = $new end
            else error("无效操作") end;
        $current[0] | normalize
        | if $op == "add" then
            . as $base | .servers += [{
                server:$base.server, server_port:$new, method:$base.method,
                mode:($base.mode // "tcp_only"), password:$password, remarks:$name
            }]
          elif $op == "delete" then .servers |= map(select((.server_port // .port) != $port))
          elif .server_port == $port then
            if $op == "name" then .ss_name = $name else update_user end
          else (.servers[] | select((.server_port // .port) == $port)) |= update_user
          end
    ' > "$temp"
    apply_candidate
    case "$change" in
        delete) return;;
        add|port)
            user_port=$new_port
            warn "请确认防火墙和安全组已放行监听端口 $user_port。"
            ;;
    esac
    show "$user_port"
}

edit_host() {
    printf '\n  1. 设置公网域名或 IP\n  2. 恢复自动查询并刷新缓存\n  0. 返回\n\n  请选择：' >&3
    read_answer
    case "$answer" in
        0|'') return;;
        1)
            printf '  公网域名或 IP（IPv6 无需方括号）：' >&3
            read_answer
            valid_host "$answer" || fail '公网地址格式有误。'
            new_host=$answer
            ;;
        2) new_host='';;
        *) fail '请输入有效编号。';;
    esac
    operation='设置公网地址'
    change=host
    lock_snapshot
    temp=$(mktemp "$DIR/.config.XXXXXX")
    jq --arg host "$new_host" 'if $host == "" then del(.ss_host) else .ss_host = $host end' "$CONFIG" > "$temp"
    apply_candidate
    rm -f "$IP_CACHE"
    unset SS_HOST
    if resolve_link_host "$new_host"; then ok "公网地址 $host"; else warn '暂时无法获取公网 IP。'; fi
}

manage_backups() {
    printf '\n  1. 备份当前配置   2. 恢复历史备份   0. 返回\n\n  请选择：' >&3
    read_answer
    case "$answer" in
        0|'') return;;
        1)
            operation='手动备份'
            lock_snapshot
            backup_config "$CONFIG"
            ok "已备份到 $backup_path"
            return
            ;;
        2) ;;
        *) fail '请输入有效编号。';;
    esac
    backups=$(recent_files "$CONFIG.bak")
    if [ -f "$LAST_GOOD" ]; then backups=$(printf '%s\n%s' "$LAST_GOOD" "$backups"); fi
    [ -n "$backups" ] || fail '暂无备份。'
    index=0
    while IFS= read -r file; do
        index=$((index + 1))
        printf '  %s. %s  %s\n' "$index" "$(date -r "$file" '+%Y-%m-%d %H:%M:%S')" "${file##*/}" >&3
    done <<EOF
$backups
EOF
    printf '  选择备份编号 [0 返回]：' >&3
    read_answer
    case "$answer" in 0|'') return;; [1-6]) ;; *) fail '无效编号。';; esac
    source_file=$(printf '%s\n' "$backups" | sed -n "${answer}p")
    [ -f "$source_file" ] || fail '未找到备份。'
    source_hash=$(sha256sum "$source_file")
    confirm_action '恢复会替换全部用户配置和密码，继续？'
    operation='恢复备份'
    change=restore
    lock_snapshot
    [ "$source_hash" = "$(sha256sum "$source_file")" ] || fail '备份已更新，请重新选择。'
    temp=$(mktemp "$DIR/.config.XXXXXX")
    cat "$source_file" > "$temp"
    apply_candidate
}

check_update() {
    work=$(mktemp -d)
    printf '  正在检查安装脚本版本…\n' >&3
    curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 4 --max-time 15 \
        "$SCRIPT_URL" -o "$work/install.sh" || fail '无法读取仓库版本。'
    if cmp -s "$work/install.sh" "$MANAGER"; then
        ok '管理脚本与仓库 main 一致'
    else
        # Print a command for the operator without running it here.
        # shellcheck disable=SC2016
        printf '  仓库版本与本机不同。需要更新时运行\n  f=$(mktemp) && wget -O "$f" %s && sh "$f"\n' "$SCRIPT_URL" >&3
    fi
}

show_logs() {
    latest=$(recent_files "$LOG_DIR/install.log" | head -n 1)
    if [ -n "$latest" ]; then
        printf '\n  最近操作  %s\n' "$latest" >&3
        tail -n 15 "$latest" >&3
    fi
    if [ "$platform" = debian ]; then
        journalctl --no-pager --unit "$SERVICE.service" --lines 25 >&3
    elif [ -r /var/log/messages ]; then
        grep -E 'ss-alpine|ssserver' /var/log/messages | tail -n 25 >&3
    else
        service_action status >&3 || warn 'OpenRC 暂无可用的系统日志。'
    fi
}

control_service() {
    action=$1
    acquire_lock
    operation="服务操作 $1"
    open_log
    if [ "$1" = stop ]; then
        service_action stop >> "$log" 2>&1
        ok '服务已停止'
        return
    fi
    validate_config "$CONFIG"
    if service_running; then was_running=1; fi
    rollback_dir=$(mktemp -d "$DIR/.rollback.XXXXXX")
    cp -p "$CONFIG" "$rollback_dir/config"
    if [ "$1" = restart ] || config_drifted; then restart_needed=1; else restart_needed=0; fi
    transaction=1
    activate_service "$restart_needed" >> "$log" 2>&1
    ok '服务正在运行，已验证监听端口'
}

uninstall_service() {
    acquire_lock
    if service_running; then service_action stop; fi
    if [ "$platform" = alpine ]; then
        rc-update del "$SERVICE" default || true
        rm -f "$unit"
    else
        systemctl disable "$SERVICE.service" || true
        rm -f "$unit"
        systemctl daemon-reload
    fi
    if managed_shortcut; then rm -f "$SHORTCUT"; fi
    rm -f "$MANAGER" "$IP_CACHE"
    clear_pending
    ok "服务和菜单已移除，配置及备份保存在 $DIR"
}

menu_action() {
    snapshot=$(sha256sum "$CONFIG")
    case "$choice" in
        1) list_user_links;;
        2) edit_user add;;
        3) edit_user modify;;
        4) edit_user delete;;
        5) control_service start;;
        6) confirm_action '确认停止所有用户的服务？'; control_service stop;;
        7) control_service restart;;
        8) show_logs;;
        9) edit_host;;
        10) check_update;;
        11) manage_backups;;
        12) confirm_action '确认卸载服务和菜单并保留用户配置？'; uninstall_service;;
        *) warn '请输入 0–12 的菜单编号。';;
    esac
}

manage_users() {
    [ -t 0 ] && [ -t 1 ] || fail '菜单需要交互式终端。'
    [ -f "$CONFIG" ] || fail '请先安装 Shadowsocks。'
    menu_version=$("$binary" --version 2>/dev/null) || menu_version='未检测到程序'
    while :; do
        menu_header
        read_answer
        choice=$answer
        case "$choice" in 0|'') return 0;; esac
        # Keep errexit and rollback active for the operation, but return to the menu on failure.
        set +e
        (set -e; trap cleanup EXIT; trap 'exit 130' INT; trap 'exit 143' HUP TERM; menu_action)
        edit_status=$?
        set -e
        case "$edit_status" in 130|143) return "$edit_status";; esac
        if [ "$choice" = 12 ] && [ ! -f "$unit" ]; then return 0; fi
    done
}

case "$action" in
    menu) manage_users; exit;;
    show) show; exit;;
    status) service_action status; exit;;
    start|stop|restart) control_service "$action"; exit;;
    uninstall) uninstall_service; exit;;
esac
if [ "$interactive" = 1 ]; then interactive_config; else heading; fi
acquire_lock
open_log
for old_backup in "$CONFIG".bak.??????; do
    if [ -f "$old_backup" ] && [ ! -L "$old_backup" ]; then chmod 600 "$old_backup"; fi
done
rotate_files "$CONFIG.bak" 5
printf '  安装日志   %s\n\n' "$log" >&3
install_main() {
step 1 '检查系统与运行环境'
if [ "${SS_START:-1}" != 0 ]; then
    if [ "$platform" = alpine ]; then
        command -v rc-service >/dev/null 2>&1 || fail "需要 OpenRC"
        [ -d /run/openrc ] || fail "OpenRC 尚未运行"
    else
        [ -d /run/systemd/system ] || fail "需要运行中的 systemd；仅准备文件可设置 SS_START=0"
    fi
fi
port=${SS_PORT:-22335}
method=${SS_METHOD:-aes-256-gcm}
if [ ! -f "$CONFIG" ]; then
    check_port "$port" 1024
    check_port "${SS_PUBLIC_PORT:-$port}" 1
    case "$method" in chacha20-ietf-poly1305|aes-256-gcm|aes-128-gcm) ;; *) fail "不支持的加密方式";; esac
    if [ "${SS_PASSWORD+x}" ]; then
        password=$SS_PASSWORD
    else
        password=$(generate_password)
    fi
    unset SS_PASSWORD
    [ -n "$password" ] || fail "密码不能为空"
fi
ok '系统与配置参数检查完成'
step 2 '安装程序和依赖（详细输出写入日志）'
package_changed=0
if [ "$platform" = alpine ]; then
    # Use the matching stable release's community repository.
    release=$(cut -d. -f1,2 /etc/alpine-release)
    case "$release" in 3.[0-9]*) ;; *) fail "需要 Alpine 稳定版";; esac
    repo="https://dl-cdn.alpinelinux.org/alpine/v$release/community"
    if [ "${SS_REFRESH:-0}" = 1 ]; then
        package_changed=1
        run_install_task '更新 Alpine 软件包' apk add --no-cache --repository "$repo" --upgrade shadowsocks-rust-ssserver jq curl ca-certificates iproute2-ss setpriv
    elif ! apk info -e shadowsocks-rust-ssserver jq curl ca-certificates iproute2-ss setpriv >/dev/null; then
        run_install_task '安装 Alpine 软件包' apk add --no-cache --repository "$repo" shadowsocks-rust-ssserver jq curl ca-certificates iproute2-ss setpriv
    fi
    [ -x "$binary" ] || fail "未找到 ssserver"
else
    version=v1.25.0
    # Archive digests from the upstream GitHub release assets page.
    # https://github.com/shadowsocks/shadowsocks-rust/releases/expanded_assets/v1.25.0
    case "$(dpkg --print-architecture)" in
        amd64)
            target=x86_64-unknown-linux-musl
            checksum=8439bf43c324b0fc273e663d0b1f8926fd8f666cbd1e0fd59b35096f0e778e92;;
        arm64)
            target=aarch64-unknown-linux-musl
            checksum=2c24915b56a05effdab5898848bacfbcb625bc277b18febafc7a3aa45f87f3b0;;
        *) fail "Debian 当前支持 amd64 和 arm64";;
    esac

    missing_dependencies=0
    packages=$(dpkg-query -W -f='${db:Status-Status}\n' ca-certificates curl jq xz-utils systemd adduser iproute2 util-linux 2>/dev/null) || missing_dependencies=1
    if [ "$(printf '%s\n' "$packages" | grep -cx installed)" -ne 8 ]; then missing_dependencies=1; fi
    if [ "$missing_dependencies" = 1 ] || [ "${SS_REFRESH:-0}" = 1 ]; then
        run_install_task '刷新 Debian 软件包索引' apt-get -o Acquire::Retries=2 -o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20 update
        run_install_task '安装 Debian 依赖' env DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=2 -o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20 \
            install -y --no-install-recommends ca-certificates curl jq xz-utils systemd adduser iproute2 util-linux
    fi

    installed_version=''
    if [ -x "$binary" ]; then
        installed_version=$("$binary" --version 2>/dev/null) || installed_version=''
    fi
    if [ "$installed_version" != "shadowsocks ${version#v}" ] || [ "${SS_REFRESH:-0}" = 1 ]; then
        asset="shadowsocks-$version.$target.tar.xz"
        if [ -z "$work" ]; then work=$(mktemp -d); fi
        run_install_task '下载 Shadowsocks' curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
            --connect-timeout 10 --max-time 90 --retry 3 --retry-max-time 120 \
            "https://github.com/shadowsocks/shadowsocks-rust/releases/download/$version/$asset" \
            -o "$work/archive.tar.xz"
        run_install_task '校验下载文件 SHA-256' verify_archive "$checksum" "$work/archive.tar.xz"
        run_install_task '解压 Shadowsocks' tar --no-same-owner --no-same-permissions -xJf "$work/archive.tar.xz" -C "$work" ssserver
        [ "$("$work/ssserver" --version)" = "shadowsocks ${version#v}" ] || fail "下载的 ssserver 版本不符"
        binary_pending=1
    fi
fi
ok "程序已就绪"
step 3 '写入配置与服务账户'
if [ "$platform" = alpine ]; then
    if ! grep -q '^ss-alpine:' /etc/group; then addgroup -S ss-alpine; fi
fi
if ! id ss-alpine >/dev/null 2>&1; then
    if [ "$platform" = alpine ]; then
        adduser -S -D -H -G ss-alpine -s /sbin/nologin ss-alpine
    else
        adduser --system --group --no-create-home --home /nonexistent --shell /usr/sbin/nologin ss-alpine
    fi
fi
mkdir -p "$DIR"
chown root:ss-alpine "$DIR"
chmod 750 "$DIR"
candidate=$CONFIG
if [ ! -f "$CONFIG" ] || [ -n "${SS_LISTEN:-}" ]; then
    temp=$(mktemp "$DIR/.config.XXXXXX")
    candidate=$temp
    if [ ! -f "$CONFIG" ]; then
        printf '%s' "$password" | jq -Rs --arg method "$method" --argjson port "$port" --arg listen "${SS_LISTEN:-::}" \
            --arg host "${SS_HOST:-}" --argjson public "${SS_PUBLIC_PORT:-$port}" '
            {server:$listen,server_port:$port,password:.,method:$method,mode:"tcp_and_udp",timeout:300,ipv6_only:false}
            | if $host != "" then .ss_host = $host else . end
            | if $public != $port then .ss_public_port = $public else . end
        ' > "$temp"
        unset password
    else
        # shellcheck disable=SC2016
        config_jq '
            normalize | .server = $listen
            | if has("servers") then .servers |= map(del(.address) | .server = $listen) else . end
            | if $listen == "::" then .ipv6_only = false else . end
        ' "$CONFIG" --arg listen "$SS_LISTEN" > "$temp"
    fi
    chown root:ss-alpine "$temp"
    chmod 640 "$temp"
fi
validate_config "$candidate"
ok '配置检查完成'
step 4 '设置服务与开机启动'
if [ "$platform" = alpine ]; then
unit_temp=$(mktemp "${unit}.XXXXXX")
cat > "$unit_temp" <<'EOF'
#!/sbin/openrc-run
description="Shadowsocks Rust server"
command="/usr/bin/ssserver"
command_args="-c /etc/ss-alpine/config.json"
command_user="ss-alpine:ss-alpine"
supervisor="supervise-daemon"
respawn_delay=5
respawn_max=5
respawn_period=60
depend() {
    use net
    after firewall
}
EOF
chmod 755 "$unit_temp"
else
mkdir -p /etc/systemd/system
unit_temp=$(mktemp "${unit}.XXXXXX")
cat > "$unit_temp" <<'EOF'
[Unit]
Description=Shadowsocks Rust server
Wants=network-online.target
After=network-online.target

[Service]
Type=exec
User=ss-alpine
Group=ss-alpine
ExecStart=/usr/local/bin/ssserver -c /etc/ss-alpine/config.json
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
PrivateTmp=true
ProtectHome=true
ProtectSystem=strict

[Install]
WantedBy=multi-user.target
EOF
chmod 644 "$unit_temp"
fi

if [ "${SS_START:-1}" != 0 ] && service_running; then was_running=1; fi
if service_enabled; then was_enabled=1; fi

rollback_dir=$(mktemp -d "$DIR/.rollback.XXXXXX")
if [ "$binary_pending" = 1 ]; then
    if [ -e "$binary" ] || [ -L "$binary" ]; then cp -pP "$binary" "$rollback_dir/binary"; fi
    binary_temp=$(mktemp "${binary}.XXXXXX")
    install -m 755 "$work/ssserver" "$binary_temp"
fi
if [ -f "$CONFIG" ]; then cp -pP "$CONFIG" "$rollback_dir/config"; fi
if [ -e "$unit" ] || [ -L "$unit" ]; then cp -pP "$unit" "$rollback_dir/unit"; fi

transaction=1
if [ "$binary_pending" = 1 ] && ! cmp -s "$binary_temp" "$binary"; then
    binary_changed=1
    mv -f "$binary_temp" "$binary"
fi
if [ "$candidate" != "$CONFIG" ] && ! cmp -s "$candidate" "$CONFIG"; then
    config_changed=1
    mv -f "$temp" "$CONFIG"
fi
if ! cmp -s "$unit_temp" "$unit"; then
    unit_changed=1
    mv -f "$unit_temp" "$unit"
fi
if [ "$platform" = debian ] && [ "$unit_changed" = 1 ] && [ -d /run/systemd/system ]; then
    systemctl daemon-reload
fi
if [ "$was_enabled" = 0 ]; then
    enable_changed=1
    set_service_enabled enable add
fi
ok '开机启动已启用'
step 5 '检查服务状态'
restart_needed=0
if [ "$config_changed$unit_changed$binary_changed$package_changed" != 0000 ] || [ -f "$RESTART_PENDING" ] || config_drifted; then
    restart_needed=1
fi
if [ "$config_changed" = 1 ] && [ -f "$rollback_dir/config" ]; then
    backup_config "$rollback_dir/config"
fi
if [ "${SS_START:-1}" != 0 ]; then
    activate_service "$restart_needed"
    ok '服务正在运行'
elif [ "$restart_needed" = 1 ]; then
    save_pending
    ok '文件已准备，等待启动服务'
fi
transaction=0
}
install_main >> "$log" 2>&1
menu_cmd="sh $MANAGER menu"
install_shortcut >> "$log" 2>&1
rmdir "$lock_dir"
lock_dir=''
line
if [ "${SS_START:-1}" = 0 ]; then
    warn '仅准备模式。下一次正常安装或启动时应用变更。'
else
    ok '安装完成，服务正在运行'
fi
show
line
printf '  管理菜单   %s\n  安装日志   %s\n\n' "$menu_cmd" "$log" >&3
warn '请在云安全组和主机防火墙放行所配置端口的 TCP 与 UDP。'
