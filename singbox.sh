#!/bin/bash

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"

# 配置、元数据、私钥和临时文件默认仅 root 可读写。
umask 077

# 基础路径定义
export SCRIPT_VERSION="39"
export DEFAULT_SNI="www.analog.com"
export WS_EARLY_DATA_SIZE="2560"
export WS_EARLY_DATA_HEADER="Sec-WebSocket-Protocol"
SELF_SCRIPT_PATH="$(readlink -f "$0")"
SCRIPT_DIR="$(dirname "$SELF_SCRIPT_PATH")"
SINGBOX_DIR="/usr/local/etc/sing-box"
# 官方锁定目标：SagerNet/sing-box 当前最新稳定版。不要与 Biao-Box 产品号混用。
SINGBOX_FIXED_VERSION="1.14.7"
# Biao-Box 产品版本从 1.0.0 起算，不能与官方 sing-box 版本号直接比较。
# [9]→[3] 始终从自维护仓库拉取最新稳定版，不锁定某一产品号。
# BIAO_BOX_VERSION 只是脚本编写时已知的发布，不是安装目标，也不写入官方锁。
BIAO_BOX_VERSION="1.0.1"
# 功能门槛（例如 Snell v6 等上游特性）使用其所基于的上游版本。
BIAO_BOX_UPSTREAM_VERSION="1.14.7"
BIAO_BOX_REPO="0xdabiaoge/sblite-core"
OFFICIAL_SINGBOX_REPO="SagerNet/sing-box"
SINGBOX_CORE_LOCK_FILE="${SINGBOX_DIR}/core-version.lock"
# 个人 GitHub 仓库（推送到你自己的仓库后修改此处，或运行时传入 SB_GITHUB_REPO=user/repo）
GITHUB_REPO="${SB_GITHUB_REPO:-wangsh2002/singbox-lite}"
GITHUB_BRANCH="${SB_GITHUB_BRANCH:-main}"
GITHUB_RAW_BASE="https://raw.githubusercontent.com/${GITHUB_REPO}/${GITHUB_BRANCH}"
SCRIPT_UPDATE_URL="${GITHUB_RAW_BASE}/singbox.sh"

# --- 核心工具函数 ---

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
NC='\033[0m'
ORANGE='\033[0;33m'

# 打印消息函数
_info() { echo -e "${CYAN}[信息] $1${NC}" >&2; }
_success() { echo -e "${GREEN}[成功] $1${NC}" >&2; }
_warn() { echo -e "${YELLOW}[注意] $1${NC}" >&2; }
_warning() { _warn "$1"; } # 别名兼容
_error() { echo -e "${RED}[错误] $1${NC}" >&2; }

# 暂停等待确认时必须读完整行（含换行）。
# 若使用 read -n 1，用户随后按下的回车会留在缓冲区，
# 下一个 read（例如 Argo 节点名称）会读到空行并落入默认值。
_read_continue_key() {
    local prompt="${1:-按回车继续...}"
    read -r -p "$prompt"
}

# 容器名称只用于调整可选依赖；端口转发能力由 advanced_relay.sh 实测。
# 精简 Podman 容器跳过部分非必要安装，避免低内存环境解包时触发 OOM。
_is_podman_environment() {
    [ -f /run/.containerenv ] && return 0
    grep -qaE 'libpod|podman' /proc/1/cgroup /proc/1/environ 2>/dev/null
}

# BusyBox flock 不支持 util-linux 的 -w 参数；两者都支持 -n。
# 使用短间隔轮询实现有界等待，保证 Alpine 与 Debian 共用同一套锁语义。
_flock_wait() {
    local fd="$1" timeout="${2:-30}" attempts i
    [[ "$fd" =~ ^[0-9]+$ && "$timeout" =~ ^[0-9]+$ ]] || return 1
    attempts=$((timeout * 10))
    for ((i = 0; i <= attempts; i++)); do
        flock -n "$fd" 2>/dev/null && return 0
        ((i < attempts)) && sleep 0.1
    done
    return 1
}

# 所有脚本组件约定使用同一把状态锁。外层事务持锁时会导出
# SINGBOXLITE_LOCK_HELD=1，避免原子写函数重复加锁造成父子死锁。
_with_state_lock() {
    if [ "${SINGBOXLITE_LOCK_HELD:-0}" = "1" ]; then
        "$@"
        return $?
    fi
    if ! command -v flock &>/dev/null; then
        _error "缺少 flock，拒绝在无共享锁保护下修改配置；请先安装 util-linux。"
        return 1
    fi

    (
        mkdir -p "$SINGBOX_DIR" 2>/dev/null || exit 1
        exec 9>"${SINGBOX_DIR}/.singboxlite.lock" || exit 1
        if ! _flock_wait 9 30; then
            _error "等待 singbox-lite 状态锁超时，请稍后重试。"
            exit 1
        fi
        export SINGBOXLITE_LOCK_HELD=1
        "$@"
    )
}

_secure_state_permissions() {
    [ -d "$SINGBOX_DIR" ] && chmod 700 "$SINGBOX_DIR" 2>/dev/null || true
    local path
    for path in \
        "$CONFIG_FILE" "$CLASH_JSON_FILE" "$CLASH_YAML_FILE" "$METADATA_FILE" \
        "$SINGBOX_CORE_LOCK_FILE"; do
        [ -f "$path" ] && chmod 600 "$path" 2>/dev/null || true
    done
    for path in "$SINGBOX_DIR"/*.key; do
        [ -f "$path" ] && chmod 600 "$path" 2>/dev/null || true
    done
}

# 检查 root 权限
_check_root() {
    if [[ $EUID -ne 0 ]]; then
        _error "此脚本必须以 root 权限运行。"
        exit 1
    fi
}

# URL 编码 (使用 jq 内建 @uri 过滤器，完美处理 UTF-8 多字节字符)
_url_encode() {
    printf '%s' "$1" | jq -sRr @uri
}

_cert_sha256_hex() {
    local cert_path="$1"
    [ -f "$cert_path" ] || return 1
    openssl x509 -in "$cert_path" -noout -fingerprint -sha256 2>/dev/null | \
        awk -F= 'NR==1 { gsub(":", "", $2); print tolower($2) }'
}

_tls_insecure_params() {
    local skip_verify="$1"
    local cert_path="$2"
    local insecure_param=""
    if [[ "$skip_verify" == "true" ]]; then
        local cert_pcs=$(_cert_sha256_hex "$cert_path")
        # Xray 已在 2026-06-01 后移除 allowInsecure；同时携带
        # insecure=1 与 pcs 会让新核心直接拒绝配置。能固定自签叶证书
        # 时只使用证书指纹，无法计算时才保留旧参数作为兼容兜底。
        if [ -n "$cert_pcs" ]; then
            insecure_param="&pcs=${cert_pcs}"
        else
            insecure_param="&insecure=1"
        fi
    fi
    printf '%s' "$insecure_param"
}

# 公网 IP 获取 (带全局缓存)
_get_public_ip() {
    [ -n "$server_ip" ] && [ "$server_ip" != "null" ] && { echo "$server_ip"; return; }
    local ip=$(timeout 5 curl -fsS4 --max-time 2 https://icanhazip.com 2>/dev/null || timeout 5 curl -fsS4 --max-time 2 https://ipinfo.io/ip 2>/dev/null)
    [ -z "$ip" ] && ip=$(timeout 5 curl -fsS6 --max-time 2 https://icanhazip.com 2>/dev/null || timeout 5 curl -fsS6 --max-time 2 https://ipinfo.io/ip 2>/dev/null)
    server_ip="$ip"
    echo "$ip"
}
_get_ip() { _get_public_ip; } # 别名兼容

# 系统环境检测
_detect_init_system() {
    if [ -f /sbin/openrc-run ] || command -v rc-service &>/dev/null; then
        export INIT_SYSTEM="openrc"
        export SERVICE_FILE="/etc/init.d/sing-box"
    elif command -v systemctl &>/dev/null && [ -d /run/systemd/system ]; then
        export INIT_SYSTEM="systemd"
        export SERVICE_FILE="/etc/systemd/system/sing-box.service"
    else
        export INIT_SYSTEM="direct"
        export SERVICE_FILE=""
    fi
}

# 端口占用检查（支持 ss / netstat / 纯 /proc/net 回退，无需强装 iproute2）
_check_port_occupied() {
    local port=$1
    local proto=${2:-tcp}
    if [[ "$proto" == "tcp" ]]; then
        if command -v ss &>/dev/null; then
            ss -lnpt 2>/dev/null | grep -q ":${port} " && return 0
        elif command -v netstat &>/dev/null; then
            netstat -lnpt 2>/dev/null | grep -q ":${port} " && return 0
        else
            local hex_port
            hex_port=$(printf '%04X' "$port")
            awk -v hp=":${hex_port}" 'FNR>1 && $4=="0A" && toupper(substr($2, length($2)-4))==hp {found=1; exit} END{exit !found}' \
                /proc/net/tcp /proc/net/tcp6 2>/dev/null && return 0
        fi
    else
        if command -v ss &>/dev/null; then
            ss -lnpu 2>/dev/null | grep -q ":${port} " && return 0
        elif command -v netstat &>/dev/null; then
            netstat -lnpu 2>/dev/null | grep -q ":${port} " && return 0
        else
            local hex_port
            hex_port=$(printf '%04X' "$port")
            awk -v hp=":${hex_port}" 'FNR>1 && ($4=="07" || $4=="01") && toupper(substr($2, length($2)-4))==hp {found=1; exit} END{exit !found}' \
                /proc/net/udp /proc/net/udp6 2>/dev/null && return 0
        fi
    fi
    return 1
}

_is_pid_running_cmd() {
    local pid="$1"
    local pattern="$2"
    [[ "$pid" =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    if [ -r "/proc/${pid}/cmdline" ]; then
        tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null | grep -Fq "$pattern"
    else
        ps -p "$pid" -o args= 2>/dev/null | grep -Fq "$pattern"
    fi
}

_is_pid_file_running_cmd() {
    local pid_file="$1"
    local pattern="$2"
    local pid
    [ -s "$pid_file" ] || return 1
    pid=$(cat "$pid_file" 2>/dev/null)
    _is_pid_running_cmd "$pid" "$pattern"
}

_prepare_singbox_runtime_pid() {
    local legacy_pid_file="/tmp/sing-box.pid"
    mkdir -p "$RUNTIME_DIR" || return 1
    chmod 700 "$RUNTIME_DIR" 2>/dev/null || return 1

    if _is_pid_file_running_cmd "$PID_FILE" "$SINGBOX_BIN"; then
        rm -f -- "$legacy_pid_file"
        return 0
    fi
    rm -f -- "$PID_FILE"

    # 仅迁移能通过 cmdline 校验的旧 PID，绝不盲信 /tmp 中的内容。
    if _is_pid_file_running_cmd "$legacy_pid_file" "$SINGBOX_BIN"; then
        local legacy_pid
        legacy_pid=$(cat "$legacy_pid_file" 2>/dev/null)
        printf '%s\n' "$legacy_pid" > "$PID_FILE" || return 1
        chmod 600 "$PID_FILE" 2>/dev/null || return 1
    fi
    rm -f -- "$legacy_pid_file"
}

# 根据 inbound 类型判断其实际监听的传输层，并允许在改端口时排除自身
# 及自身的 HY2 原生 hop 子节点。
_check_port_in_singbox_file() {
    local file="$1" port="$2" proto="${3:-tcp}" exclude_tag="${4:-}"
    [ -s "$file" ] || return 1
    jq -e --argjson port "$port" --arg proto "$proto" --arg exclude "$exclude_tag" '
        def transports:
            if (.type == "hysteria2" or .type == "tuic") then ["udp"]
            elif (.type == "shadowsocks" or .type == "mixed") then ["tcp", "udp"]
            elif .type == "direct" then
                ((.network // "tcp") | if . == "tcp+udp" then ["tcp", "udp"] else [.] end)
            else ["tcp"] end;
        .inbounds[]?
        | select((.listen_port | tonumber?) == $port)
        | select($exclude == "" or (.tag != $exclude and ((.tag // "") | startswith($exclude + "-hop-") | not)))
        | select(transports | index($proto) != null)
    ' "$file" >/dev/null 2>&1
}

# 综合端口碰撞检测：系统监听、主配置与 HY2 跳跃范围统一检查；TCP/UDP 分开判断。
_check_port_conflict() {
    local port="$1" requested_proto="${2:-tcp}" silent="${3:-false}" exclude_tag="${4:-}" skip_system="${5:-false}"
    if [[ ! "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        [ "$silent" != "true" ] && _error "端口 ${port} 无效，应为 1-65535。"
        return 0
    fi

    local protocols=""
    case "$requested_proto" in
        tcp) protocols="tcp" ;;
        udp) protocols="udp" ;;
        tcp+udp|udp+tcp|both) protocols="tcp udp" ;;
        *) protocols="$requested_proto" ;;
    esac

    local proto source
    for proto in $protocols; do
        source=""
        if _check_port_in_singbox_file "$CONFIG_FILE" "$port" "$proto" "$exclude_tag"; then
            source="sing-box 配置"
        elif [ "$skip_system" != "true" ] && _check_port_occupied "$port" "$proto"; then
            source="系统监听"
        fi
        if [ -n "$source" ]; then
            [ "$silent" != "true" ] && _error "${proto^^} 端口 ${port} 已被${source}占用。"
            return 0
        fi

        if [ "$proto" = "udp" ]; then
            local hop_conflict
            hop_conflict=$(_find_udp_hop_conflict_in_range "$port" "$port" "$exclude_tag")
            if [ -n "$hop_conflict" ]; then
                local c_tag c_name c_range c_mode
                IFS=$'\t' read -r c_tag c_name c_range c_mode <<< "$hop_conflict"
                [ "$silent" != "true" ] && _error "UDP 端口 ${port} 落在已有 HY2 端口跳跃范围 ${c_range} 内（${c_name}, ${c_tag}, ${c_mode}）。"
                return 0
            fi
        fi
    done
    return 1
}

_find_udp_hop_conflict_in_range() {
    local start="$1" end="$2" exclude_tag="${3:-}"
    local conflict=""
    if [ -f "$METADATA_FILE" ]; then
        conflict=$(jq -r --argjson start "$start" --argjson end "$end" --arg exclude "$exclude_tag" '
            to_entries[]
            | select(.key != $exclude)
            | select(.value.portHopping)
            | (.value.portHopping | capture("^(?<start>[0-9]+)-(?<end>[0-9]+)$")?) as $range
            | select($range != null)
            | ($range.start | tonumber) as $other_start
            | ($range.end | tonumber) as $other_end
            | select($start <= $other_end and $end >= $other_start)
            | [
                .key,
                (.value.name // .key),
                .value.portHopping,
                ("主HY2/" + (.value.portHoppingMode // "unknown"))
              ]
            | @tsv
        ' "$METADATA_FILE" 2>/dev/null | head -n 1)
        [ -n "$conflict" ] && { echo "$conflict"; return 0; }
    fi

    local relay_links="${SINGBOX_DIR}/relay_links.json"
    if [ -f "$relay_links" ]; then
        conflict=$(jq -r --argjson start "$start" --argjson end "$end" --arg exclude "$exclude_tag" '
            to_entries[]
            | select(.key != $exclude)
            | select(.value.port_hopping)
            | (.value.port_hopping | capture("^(?<start>[0-9]+)-(?<end>[0-9]+)$")?) as $range
            | select($range != null)
            | ($range.start | tonumber) as $other_start
            | ($range.end | tonumber) as $other_end
            | select($start <= $other_end and $end >= $other_start)
            | [
                .key,
                (.value.node_name // .key),
                .value.port_hopping,
                "中转HY2/nftables"
              ]
            | @tsv
        ' "$relay_links" 2>/dev/null | head -n 1)
        [ -n "$conflict" ] && { echo "$conflict"; return 0; }
    fi

    return 1
}

# nftables 规则管理 (独立表，避免污染系统其他防火墙规则)
export NFT_TABLE="singboxlite"
export NFT_PERSIST_FILE="/etc/nftables.d/singboxlite.nft"

_nft_ensure_base() {
    command -v nft &>/dev/null || return 1
    nft list table inet "$NFT_TABLE" >/dev/null 2>&1 || nft add table inet "$NFT_TABLE" >/dev/null 2>&1 || return 1
    nft list chain inet "$NFT_TABLE" prerouting >/dev/null 2>&1 || nft add chain inet "$NFT_TABLE" prerouting '{ type nat hook prerouting priority -100; policy accept; }' >/dev/null 2>&1 || return 1
    nft list chain inet "$NFT_TABLE" output >/dev/null 2>&1 || nft add chain inet "$NFT_TABLE" output '{ type nat hook output priority -100; policy accept; }' >/dev/null 2>&1 || return 1
    nft list chain inet "$NFT_TABLE" postrouting >/dev/null 2>&1 || nft add chain inet "$NFT_TABLE" postrouting '{ type nat hook postrouting priority 100; policy accept; }' >/dev/null 2>&1 || return 1
    nft list chain inet "$NFT_TABLE" forward >/dev/null 2>&1 || nft add chain inet "$NFT_TABLE" forward '{ type filter hook forward priority 0; policy accept; }' >/dev/null 2>&1 || return 1
}

_nft_delete_rules_by_comment() {
    local comment="$1"
    local table_dump tables entries chain handle delete_failed=0
    command -v nft &>/dev/null || return 0
    if ! table_dump=$(nft -a list table inet "$NFT_TABLE" 2>/dev/null); then
        tables=$(nft list tables 2>/dev/null) || return 1
        if ! printf '%s\n' "$tables" | grep -Eq "^[[:space:]]*table[[:space:]]+inet[[:space:]]+${NFT_TABLE}[[:space:]]*$"; then
            return 0
        fi
        return 1
    fi
    entries=$(printf '%s\n' "$table_dump" | awk -v c="comment \"$comment\"" '
        /^[[:space:]]*chain / { chain=$2 }
        index($0, c) && /# handle / { print chain, $NF }
    ') || return 1
    [ -z "$entries" ] && return 0
    while read -r chain handle; do
        [ -n "$chain" ] && [ -n "$handle" ] || continue
        nft delete rule inet "$NFT_TABLE" "$chain" handle "$handle" >/dev/null 2>&1 || delete_failed=1
    done <<< "$entries"
    [ "$delete_failed" -eq 0 ]
}

_nft_port_expr() {
    local start="$1" end="$2"
    if [ "$start" = "$end" ]; then
        echo "$start"
    else
        echo "${start}-${end}"
    fi
}

_nft_apply_redirect_rule() {
    local action="$1" start_port="$2" end_port="$3" target_port="$4" comment="$5"
    if [ "${MAIN_CREATE_TX_ACTIVE:-0}" = "1" ] && [ "${MAIN_CREATE_TX_NFT_SNAPSHOT_AVAILABLE:-0}" != "1" ]; then
        return 1
    fi
    if [ "$action" = "delete" ]; then
        command -v nft >/dev/null 2>&1 || return 1
        _nft_delete_rules_by_comment "$comment"
        return $?
    fi
    _nft_ensure_base || return 1
    _nft_delete_rules_by_comment "$comment" || return 1
    nft add rule inet "$NFT_TABLE" prerouting udp dport "$(_nft_port_expr "$start_port" "$end_port")" redirect to ":${target_port}" comment "$comment" >/dev/null 2>&1
}

_nft_can_redirect() {
    local test_port="${1:-65530}" target_port="${2:-65531}" comment="singboxlite-test-redirect-$$"
    _nft_apply_redirect_rule add "$test_port" "$test_port" "$target_port" "$comment" || return 1
    _nft_apply_redirect_rule delete "$test_port" "$test_port" "$target_port" "$comment" || return 1
    return 0
}

_save_nftables_rules() {
    command -v nft &>/dev/null || return 0
    mkdir -p /etc/nftables.d || return 1
    local persist_tmp
    persist_tmp=$(mktemp "${NFT_PERSIST_FILE}.tmp.XXXXXX") || return 1
    if ! nft list table inet "$NFT_TABLE" > "$persist_tmp" 2>/dev/null; then
        rm -f -- "$persist_tmp"
        return 1
    fi
    chmod 600 "$persist_tmp" 2>/dev/null || true
    mv -f "$persist_tmp" "$NFT_PERSIST_FILE" || { rm -f -- "$persist_tmp"; return 1; }

    if [ ! -f /etc/nftables.conf ]; then
        {
            echo '#!/usr/sbin/nft -f'
            echo 'include "/etc/nftables.d/*.nft"'
        } > /etc/nftables.conf || return 1
    elif ! grep -q 'singboxlite\.nft\|/etc/nftables\.d/\*\.nft' /etc/nftables.conf 2>/dev/null; then
        echo 'include "/etc/nftables.d/singboxlite.nft"' >> /etc/nftables.conf || return 1
    fi
    if command -v systemctl &>/dev/null; then
        systemctl enable nftables >/dev/null 2>&1 || true
    fi
    if command -v rc-update &>/dev/null; then
        rc-update add nftables default >/dev/null 2>&1 || true
    fi
    return 0
}

_remove_nftables_rules() {
    if command -v nft &>/dev/null; then
        nft delete table inet "$NFT_TABLE" >/dev/null 2>&1 || true
    fi
    rm -f "$NFT_PERSIST_FILE"
    if [ -f /etc/nftables.conf ]; then
        sed -i '\|/etc/nftables.d/singboxlite.nft|d' /etc/nftables.conf 2>/dev/null || true
    fi
}

# 公网 IP 初始化
_init_server_ip() {
    _info "正在获取服务器公网 IP..."
    server_ip=$(_get_public_ip)
    if [ -z "$server_ip" ] || [ "$server_ip" == "null" ]; then
        _warn "自动获取 IP 失败，将回退到 127.0.0.1"
        server_ip="127.0.0.1"
    else
        _success "当前服务器公网 IP: ${server_ip}"
    fi
}

# 统一服务管理
_manage_service() {
    local action="$1"

    # 复用已保存的 NTP 设置，并确保零日志配置已生效。
    if [[ "$action" == "restart" || "$action" == "start" ]]; then
        _ensure_zero_log_config >/dev/null 2>&1 || true
        _time_prepare_ntp_config || return 1
        local preflight_result
        if ! preflight_result=$(_check_combined_config_files "$SINGBOX_BIN" "$CONFIG_FILE" 2>&1); then
            _error "拒绝启动：config.json 配置无效。"
            echo "$preflight_result"
            return 1
        fi
        _secure_state_permissions
    fi

    [ -z "$INIT_SYSTEM" ] && _detect_init_system
    # 全新 systemd/OpenRC 主机若从未生成服务文件，start/restart 会 Unit not found，
    # 进而导致节点创建事务回滚。缺失时在启动前补齐，已有文件不重写。
    if [[ "$action" == "restart" || "$action" == "start" ]]; then
        _ensure_service_files || return 1
    fi
    [ "$action" == "status" ] || _info "正在使用 ${INIT_SYSTEM} 执行: $action..."
    case "$INIT_SYSTEM" in
        systemd)
            if [ "$action" == "status" ]; then systemctl status sing-box --no-pager -l; return; fi
            # Containers and rapid successive management operations can exhaust
            # systemd's start-rate counter even when the configuration is valid.
            # Clear the counter before an explicit operator start/restart.
            if [ "$action" == "start" ] || [ "$action" == "restart" ]; then
                systemctl reset-failed sing-box >/dev/null 2>&1 || true
            fi
            systemctl "$action" sing-box 8>&- 9>&- 219>&- ;;
        openrc)
            if [ "$action" == "status" ]; then rc-service sing-box status; return; fi
            rc-service sing-box "$action" 8>&- 9>&- 219>&- ;;
        direct)
            if ! _prepare_singbox_runtime_pid; then
                _error "无法准备受保护的运行目录: ${RUNTIME_DIR}"
                return 1
            fi
            case "$action" in
                start)
                    if _is_pid_file_running_cmd "$PID_FILE" "$SINGBOX_BIN"; then
                        _success "sing-box 已在 direct 模式运行。"
                        return 0
                    fi
                    rm -f "$PID_FILE"
                    local maxprocs
                    maxprocs=$(_get_gomaxprocs)
                    if [ -n "$maxprocs" ]; then
                        nohup env GOMEMLIMIT="$(_get_mem_limit)MiB" GOGC="$(_get_gogc)" GOMAXPROCS="$maxprocs" \
                            "$SINGBOX_BIN" run -c "$CONFIG_FILE" \
                            >/dev/null 2>&1 8>&- 9>&- 219>&- &
                    else
                        nohup env GOMEMLIMIT="$(_get_mem_limit)MiB" GOGC="$(_get_gogc)" \
                            "$SINGBOX_BIN" run -c "$CONFIG_FILE" \
                            >/dev/null 2>&1 8>&- 9>&- 219>&- &
                    fi
                    echo $! > "$PID_FILE"
                    chmod 600 "$PID_FILE" 2>/dev/null || true
                    [ -w "/proc/$!/oom_score_adj" ] && printf '500\n' > "/proc/$!/oom_score_adj" 2>/dev/null || true
                    sleep 1
                    if ! _is_pid_file_running_cmd "$PID_FILE" "$SINGBOX_BIN"; then
                        _error "sing-box 启动后立即退出，请运行「检查配置文件」排查。"
                        rm -f "$PID_FILE"
                        return 1
                    fi
                    _success "sing-box 已以 direct 后台模式启动（零日志）。"
                    ;;
                stop)
                    if [ -s "$PID_FILE" ]; then
                        local pid
                        pid=$(cat "$PID_FILE" 2>/dev/null)
                        if _is_pid_running_cmd "$pid" "$SINGBOX_BIN"; then
                            kill "$pid" 2>/dev/null
                        fi
                    fi
                    rm -f "$PID_FILE"
                    _success "sing-box direct 后台进程已停止。"
                    ;;
                restart)
                    _manage_service stop
                    sleep 1
                    _manage_service start
                    ;;
                status)
                    if _is_pid_file_running_cmd "$PID_FILE" "$SINGBOX_BIN"; then
                        _success "sing-box direct 后台模式运行中 (PID: $(cat "$PID_FILE"))"
                    else
                        rm -f "$PID_FILE"
                        _warn "sing-box direct 后台模式未运行。"
                        return 1
                    fi
                    ;;
                *) _error "direct 模式不支持的服务操作: $action"; return 1 ;;
            esac
            ;;
        *) _error "不支持的服务管理系统" ;;
    esac
}

# 清理包管理器缓存，避免在低磁盘小鸡上残留几十至数百 MB 缓存
_cleanup_pkg_cache() {
    if command -v apt-get &>/dev/null; then
        apt-get clean >/dev/null 2>&1 || true
        rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb /var/cache/apt/archives/partial/* 2>/dev/null || true
    elif command -v dnf &>/dev/null; then
        dnf clean all >/dev/null 2>&1 || true
    elif command -v yum &>/dev/null; then
        yum clean all >/dev/null 2>&1 || true
    fi
}

# 智能包管理（低内存逐包 + 禁止 recommends + 安装后立即清缓存）
_pkg_install() {
    local pkgs="$*"
    [ -z "$pkgs" ] && return 0
    local rc=0
    if command -v apk &>/dev/null; then
        apk add --no-cache $pkgs >/dev/null 2>&1 || rc=$?
    elif command -v apt-get &>/dev/null; then
        local total_mem_mb
        total_mem_mb=$(_get_total_mem_mb 2>/dev/null || echo 128)
        if [ ! -d "/var/lib/apt/lists" ] || [ "$(ls -A /var/lib/apt/lists/ 2>/dev/null | wc -l)" -le 1 ]; then
            apt-get update -qq -o Acquire::Languages=none >/dev/null 2>&1 || true
        fi
        # 低内存（<=256MB）或容器环境逐包安装，彻底避免 apt 批量解包 OOM
        if _is_podman_environment || [ "${total_mem_mb:-128}" -le 256 ]; then
            local pkg
            for pkg in $pkgs; do
                if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q 'install ok installed'; then
                    continue
                fi
                if ! DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
                    -o Dpkg::Use-Pty=0 -o Acquire::Languages=none "$pkg" >/dev/null 2>&1; then
                    apt-get update -qq -o Acquire::Languages=none >/dev/null 2>&1 || { rc=1; break; }
                    if ! DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
                        -o Dpkg::Use-Pty=0 -o Acquire::Languages=none "$pkg" >/dev/null 2>&1; then
                        rc=1
                        break
                    fi
                fi
            done
        else
            DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
                -o Dpkg::Use-Pty=0 -o Acquire::Languages=none $pkgs >/dev/null 2>&1 || {
                apt-get update -qq -o Acquire::Languages=none >/dev/null 2>&1
                DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
                    -o Dpkg::Use-Pty=0 -o Acquire::Languages=none $pkgs >/dev/null 2>&1 || rc=$?
            }
        fi
        _cleanup_pkg_cache
    elif command -v yum &>/dev/null; then
        yum install -y $pkgs >/dev/null 2>&1 || rc=$?
        _cleanup_pkg_cache
    elif command -v dnf &>/dev/null; then
        dnf install -y --setopt=install_weak_deps=False $pkgs >/dev/null 2>&1 || rc=$?
        _cleanup_pkg_cache
    else
        return 1
    fi
    return "$rc"
}

# 原子修改 JSON/YAML 文件
_atomic_modify_json() {
    local file="$1" filter="$2"
    shift 2
    [ ! -f "$file" ] && return 1
    _with_state_lock _atomic_modify_json_locked "$file" "$filter" "$@"
}
_atomic_modify_json_locked() {
    local file="$1" filter="$2"
    shift 2
    local tmp
    tmp=$(mktemp "${file}.tmp.XXXXXX") || return 1
    if jq "$@" "$filter" "$file" > "$tmp" && jq empty "$tmp" >/dev/null 2>&1; then
        chmod 600 "$tmp" 2>/dev/null || true
        if ! mv -f "$tmp" "$file"; then
            _error "替换 JSON 失败: $file"
            rm -f "$tmp"
            return 1
        fi
    else
        _error "修改 JSON 失败: $file"
        rm -f "$tmp"
        return 1
    fi
}
# 纯 jq JSON -> 标准 Clash/Mihomo YAML 渲染器（彻底免除 11MB yq 二进制依赖）
_json_to_yaml() {
    jq -r '
def yaml_scalar:
  if type == "null" then "null"
  elif type == "boolean" or type == "number" then tostring
  elif type == "array" then "[]"
  elif type == "object" then "{}"
  elif type == "string" then
    if length == 0
      or test("^[[:space:]]|[[:space:]]$|[\\r\\n\\t:#\\[\\]{},&*!|>'\''\"%@`?\\\\]|^[-?+.]")
      or test("^(true|false|yes|no|on|off|null|~)$"; "i")
      or test("^[-+]?([0-9]+(\\.[0-9]*)?([eE][-+]?[0-9]+)?|0x[0-9a-fA-F]+|0o[0-7]+)$")
    then tojson
    else .
    end
  else tojson end;

def yaml_key:
  if test("^[A-Za-z0-9_.-]+$") and (test("^(true|false|yes|no|on|off|null|~|[0-9].*)$"; "i") | not)
  then .
  else tojson end;

def is_inline:
  (type != "object" and type != "array") or (length == 0);

def to_yaml($indent):
  (" " * $indent) as $pad |
  if is_inline then
    $pad + yaml_scalar
  elif type == "object" then
    to_entries | map(
      if (.value | is_inline) then
        "\($pad)\(.key | yaml_key): \(.value | yaml_scalar)"
      else
        "\($pad)\(.key | yaml_key):\n\(.value | to_yaml($indent + 2))"
      end
    ) | join("\n")
  elif type == "array" then
    map(
      if is_inline then
        "\($pad)- \(yaml_scalar)"
      elif type == "object" then
        (to_entries) as $e |
        (if ($e[0].value | is_inline) then
          "\($pad)- \($e[0].key | yaml_key): \($e[0].value | yaml_scalar)"
        else
          "\($pad)- \($e[0].key | yaml_key):\n\($e[0].value | to_yaml($indent + 4))"
        end) as $first |
        (if ($e | length) > 1 then
          "\n" + ($e[1:] | map(
            if (.value | is_inline) then
              "\($pad)  \(.key | yaml_key): \(.value | yaml_scalar)"
            else
              "\($pad)  \(.key | yaml_key):\n\(.value | to_yaml($indent + 4))"
            end
          ) | join("\n"))
        else "" end) as $rest |
        $first + $rest
      else
        "\($pad)-\n\(to_yaml($indent + 2))"
      end
    ) | join("\n")
  else
    $pad + tojson
  end;

to_yaml(0)
'
}

_render_clash_yaml_locked() {
    [ -s "$CLASH_JSON_FILE" ] || return 1
    local tmp
    tmp=$(mktemp "${CLASH_YAML_FILE}.tmp.XXXXXX") || return 1
    if _json_to_yaml < "$CLASH_JSON_FILE" > "$tmp" && [ -s "$tmp" ]; then
        chmod 600 "$tmp" 2>/dev/null || true
        mv -f "$tmp" "$CLASH_YAML_FILE" || { rm -f "$tmp"; return 1; }
    else
        rm -f "$tmp"
        return 1
    fi
}

_atomic_modify_yaml() {
    local file="$1" filter="$2"
    shift 2
    [ -s "$CLASH_JSON_FILE" ] || return 1
    _with_state_lock _atomic_modify_yaml_locked "$file" "$filter" "$@"
}

_atomic_modify_yaml_locked() {
    local _unused_file="$1" filter="$2"
    shift 2
    [ -s "$CLASH_JSON_FILE" ] || return 1
    local tmp
    tmp=$(mktemp "${CLASH_JSON_FILE}.tmp.XXXXXX") || return 1
    if jq "$@" "$filter" "$CLASH_JSON_FILE" > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        chmod 600 "$tmp" 2>/dev/null || true
        if mv -f "$tmp" "$CLASH_JSON_FILE" && _render_clash_yaml_locked; then
            return 0
        fi
        _error "渲染 Clash YAML 失败: $CLASH_YAML_FILE"
        return 1
    else
        _error "修改 Clash 配置失败: $CLASH_JSON_FILE"
        rm -f "$tmp"
        return 1
    fi
}

# 单文件配置校验：复现 sing-box 真实启动参数 (-c config.json)
_check_combined_config_files() {
    local binary="${1:-$SINGBOX_BIN}" main_config="${2:-$CONFIG_FILE}"
    [ -x "$binary" ] || { _error "sing-box 核心不可执行: $binary"; return 1; }
    [ -s "$main_config" ] || { _error "主配置不存在或为空: $main_config"; return 1; }
    "$binary" check -c "$main_config"
}

# 将菜单中的传统 DNS 地址表示转换为 sing-box 1.12+ typed server。
# 1.14 已移除 legacy address 字段；域名上游额外使用本地 bootstrap，避免自解析循环。
_build_dns_config_json() {
    local address="$1" strategy="$2" type server port path resolver="" server_json
    case "$strategy" in
        prefer_ipv4|prefer_ipv6|ipv4_only|ipv6_only) ;;
        *) return 1 ;;
    esac

    if [ "$address" = "local" ]; then
        jq -cn --arg strategy "$strategy" '{servers:[{type:"local",tag:"dns-local",prefer_go:true}],final:"dns-local",strategy:$strategy}'
        return $?
    elif [[ "$address" =~ ^https://(\[[^]]+\]|[^/:]+)(:([0-9]+))?(/.*)?$ ]]; then
        type="https"; server="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[3]:-443}"; path="${BASH_REMATCH[4]:-/dns-query}"
    elif [[ "$address" =~ ^tls://(\[[^]]+\]|[^/:]+)(:([0-9]+))?/?$ ]]; then
        type="tls"; server="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[3]:-853}"; path=""
    elif [[ "$address" =~ ^tcp://(\[[^]]+\]|[^/:]+)(:([0-9]+))?/?$ ]]; then
        type="tcp"; server="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[3]:-53}"; path=""
    elif [[ "$address" =~ ^udp://(\[[^]]+\]|[^/:]+)(:([0-9]+))?/?$ ]]; then
        type="udp"; server="${BASH_REMATCH[1]}"; port="${BASH_REMATCH[3]:-53}"; path=""
    elif [[ "$address" != *"://"* && "$address" != *[[:space:]]* ]]; then
        type="udp"; server="$address"; port="53"; path=""
    else
        return 1
    fi

    server="${server#[}"; server="${server%]}"
    [ -n "$server" ] && [[ "$port" =~ ^[0-9]+$ ]] && ((10#$port >= 1 && 10#$port <= 65535)) || return 1
    [[ "$server" =~ ^[0-9.]+$ || "$server" == *:* ]] || resolver="dns-bootstrap"

    server_json=$(jq -cn \
        --arg type "$type" --arg server "$server" --argjson port "$((10#$port))" \
        --arg path "$path" --arg resolver "$resolver" '
        {type:$type,tag:"dns-local",server:$server,server_port:$port}
        + (if $type == "https" then {path:$path} else {} end)
        + (if $resolver != "" then {domain_resolver:$resolver} else {} end)
    ') || return 1

    if [ -n "$resolver" ]; then
        jq -cn --argjson server "$server_json" --arg strategy "$strategy" \
            '{servers:[{type:"local",tag:"dns-bootstrap",prefer_go:true},$server],final:"dns-local",strategy:$strategy}'
    else
        jq -cn --argjson server "$server_json" --arg strategy "$strategy" \
            '{servers:[$server],final:"dns-local",strategy:$strategy}'
    fi
}

# --- 资源与环境管理 ---

# 时间管理：不放宽 SS2022 的 30 秒防重放校验，不要求容器修改系统时间。
_time_is_container() {
    # Incus 虚拟机也可能提供 /dev/lxd；不能仅凭该接口判定为容器。
    [ -e /run/.containerenv ] || [ -e /.dockerenv ] || [ -s /run/systemd/container ] && return 0
    if command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --container --quiet 2>/dev/null; then
        return 0
    fi
    grep -qaE 'container=|lxc|libpod|podman|docker' /proc/1/environ /proc/1/cgroup 2>/dev/null
}

# 只发起 SNTP 查询；Bash UDP + dd/od，避免为低内存容器安装 Python/守护进程。
# 随机 transmit nonce 必须被原样回显；检查服务器模式、闰秒状态及 stratum。
_time_probe_ntp() {
    local server="$1" port="${2:-123}" nonce escaped="" raw started finished i octet
    local -a bytes
    TIME_PROBE_EPOCH="" TIME_PROBE_OFFSET="" TIME_PROBE_SOURCE=""
    [[ "$port" =~ ^[0-9]+$ ]] && ((port > 0 && port <= 65535)) || return 1
    for i in timeout bash openssl dd od date; do command -v "$i" >/dev/null 2>&1 || return 1; done
    nonce=$(openssl rand -hex 8) || return 1
    [[ "$nonce" =~ ^[0-9a-f]{16}$ ]] || return 1
    for ((i=0; i<16; i+=2)); do escaped+="\\x${nonce:i:2}"; done
    started=$(date +%s) || return 1
    raw=$(timeout -s KILL 3 bash -c '
        exec 3<>"/dev/udp/$1/$2" || exit 1
        # UDP 必须一次写出完整的 48 字节；分次 printf/dd 会产生多个报文。
        packet="\\043"
        for ((i=0; i<39; i++)); do packet+="\\000"; done
        printf "%b" "$packet$3" >&3 || exit 1
        # BusyBox timeout 不保证杀掉整棵进程树；直接约束阻塞读取者。
        timeout -s KILL 2 dd bs=512 count=1 <&3 2>/dev/null | od -An -v -tu1
    ' bash "$server" "$port" "$escaped" 2>/dev/null) || return 1
    finished=$(date +%s) || return 1
    raw=${raw//$'\n'/ }
    read -r -a bytes <<< "$raw"
    [ "${#bytes[@]}" -ge 48 ] || return 1
    for octet in "${bytes[@]}"; do [[ "$octet" =~ ^[0-9]+$ ]] && ((octet <= 255)) || return 1; done
    (( (bytes[0] & 7) == 4 && (bytes[0] >> 6) != 3 && bytes[1] > 0 && bytes[1] < 16 )) || return 1
    for ((i=0; i<8; i++)); do
        (( bytes[24+i] == 16#${nonce:i*2:2} )) || return 1
    done
    TIME_PROBE_EPOCH=$((bytes[40]*16777216 + bytes[41]*65536 + bytes[42]*256 + bytes[43] - 2208988800))
    ((TIME_PROBE_EPOCH >= 1577836800 && finished >= started && finished-started <= 5)) || return 1
    TIME_PROBE_OFFSET=$((TIME_PROBE_EPOCH - (started+finished)/2))
    TIME_PROBE_SOURCE="$server:$port"
}

_time_has_ss2022() {
    [ -s "$CONFIG_FILE" ] || return 1
    jq -e '[.inbounds[]?, .outbounds[]?] | any(.type == "shadowsocks" and ((.method // "") | startswith("2022-")))' "$CONFIG_FILE" >/dev/null 2>&1
}

_time_prepare_ntp_config() {
    _with_state_lock _time_prepare_ntp_config_locked "$@"
}

_time_prepare_ntp_config_locked() {
    [ -s "$CONFIG_FILE" ] || return 0
    local current managed="" wanted server state_file="${SINGBOX_DIR}/time-sync.json"
    local status="unreachable" previous_status="" tmp old_present
    current=$(jq -cS '.ntp // null' "$CONFIG_FILE") || return 1
    [ ! -s "$state_file" ] || managed=$(jq -cS '.managed_ntp // null' "$state_file" 2>/dev/null)
    [ ! -s "$state_file" ] || previous_status=$(jq -r '.last_probe_status // empty' "$state_file" 2>/dev/null)
    # 首次结果可为已选源或全部不可达。普通操作复用两种结果，修复菜单可强制重选。
    if [[ "${1:-}" != --force && "$current" != null && "$current" == "$managed" ]] \
        && [[ "$previous_status" == reachable || "$previous_status" == unreachable ]]; then
        return 0
    fi

    # 仅迁移无配置、历史默认项或与 sidecar 完全一致的脚本管理项。
    # 用户自定义服务器、间隔、detour 和显式 enabled:false 不被覆盖。
    if [ "$current" != null ] && [ "$current" != "$managed" ] && ! jq -e '
        .ntp == {enabled:true,server:"time.apple.com",server_port:123,interval:"30m"}
        or .ntp == {enabled:true,server:"time.apple.com",server_port:123,interval:"30m",write_to_system:false,connect_timeout:"3s"}
        or .ntp == {enabled:true,server:"time.apple.com",server_port:123,interval:"1m",write_to_system:false,connect_timeout:"3s"}
    ' "$CONFIG_FILE" >/dev/null; then
        if _time_has_ss2022; then
            _info "保留用户自定义 NTP 配置；SS2022 需确认校时成功，主菜单 [12] 可诊断。"
            if ! jq -e '.ntp.enabled == true' "$CONFIG_FILE" >/dev/null; then
                _warn "内置 NTP 已由用户关闭：SS2022 仍依赖系统时间，不能自动补偿宿主机偏差。"
            fi
        fi
        return 0
    fi

    old_present=$(jq -r 'has("ntp")' "$CONFIG_FILE") || return 1
    wanted='{"enabled":false}'
    for server in time.apple.com time.cloudflare.com time.google.com; do
        if _time_probe_ntp "$server" 123; then
            wanted=$(jq -cn --arg s "$server" '{enabled:true,server:$s,server_port:123,interval:"30m",write_to_system:false,connect_timeout:"3s"}') || return 1
            status="reachable"
            break
        fi
    done
    tmp=$(mktemp "${state_file}.tmp.XXXXXX") || return 1
    if ! jq -n --argjson ntp "$wanted" --arg status "$status" --arg offset "${TIME_PROBE_OFFSET:-}" --arg source "${TIME_PROBE_SOURCE:-}" --arg checked "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
        '{managed_ntp:$ntp,last_probe_status:$status,system_offset_seconds:$offset,source:$source,checked_at_system_utc:$checked}' > "$tmp" || ! chmod 600 "$tmp"; then
        rm -f -- "$tmp"
        return 1
    fi
    if [ "$current" != "$(printf '%s' "$wanted" | jq -cS .)" ]; then
        if ! _atomic_modify_json "$CONFIG_FILE" '.ntp = $ntp' --argjson ntp "$wanted"; then
            rm -f -- "$tmp"
            return 1
        fi
    fi
    if ! mv -f "$tmp" "$state_file"; then
        _atomic_modify_json "$CONFIG_FILE" 'if $present then .ntp=$ntp else del(.ntp) end' --argjson ntp "$current" --argjson present "$old_present" || _error "恢复原 NTP 配置失败"
        rm -f -- "$tmp"
        return 1
    fi
    if [ "$status" = reachable ]; then
        _info "NTP 探测 ${TIME_PROBE_SOURCE} 可达；已配置 sing-box 每 30 分钟补偿协议时钟；系统偏差约 ${TIME_PROBE_OFFSET} 秒，未修改系统时钟。"
    else
        _warn "三个 NTP 时间源均未通过有界探测，暂不启用脚本管理的内置 NTP，避免拖延其他节点启动。"
        _warn "时间源可达后，请通过主菜单 [12] → [2] 重新探测并修复；SS2022 仍依赖系统时间。"
        _time_has_ss2022 && _warn "检测到 SS2022：系统偏差超过 30 秒时将被拒绝；请使用可达时间源或联系宿主机管理员。"
    fi
    return 0
}

_time_diagnostics() {
    local server port offset found=false
    _info "系统 UTC: $(date -u '+%Y-%m-%d %H:%M:%S')"
    if _time_is_container; then
        _info "容器模式：不修改系统/宿主机时间；sing-box 内置 NTP 仅补偿其协议时钟。"
    fi
    if [ -s "$CONFIG_FILE" ]; then
        jq -r '"核心 NTP: enabled=\(.ntp.enabled // false), server=\(.ntp.server // "未配置"), interval=\(.ntp.interval // "默认"), write_to_system=\(.ntp.write_to_system // false)"' "$CONFIG_FILE"
        server=$(jq -r '.ntp.server // "time.apple.com"' "$CONFIG_FILE")
        port=$(jq -r '.ntp.server_port // 123' "$CONFIG_FILE")
    else
        server=time.apple.com port=123
    fi
    if _time_probe_ntp "$server" "$port"; then
        found=true
    else
        _warn "配置时间源的直连探测失败。"
        for server in time.cloudflare.com time.google.com; do
            if _time_probe_ntp "$server" 123; then found=true; break; fi
        done
    fi
    if [ "$found" = true ]; then
        offset=$TIME_PROBE_OFFSET
        _info "NTP 参考: $TIME_PROBE_SOURCE；参考时间减系统时间约 ${offset} 秒（正值表示系统落后）。"
        if ((offset > 20 || offset < -20)); then
            _warn "系统时间偏差较大：未启用核心校时的 SS2022 有失败风险。"
        fi
    else
        _warn "无可用 NTP 应答，不能确认时间准确或 SS2022 可用。"
    fi
    _info "当前为零日志模式，不读取核心日志文件；客户端同样需保持时间准确。"
    [ "$found" = true ]
}

# 自动调用（如 Argo）在容器内只提示，不安装校时软件、更不修改宿主机时间。
_sync_system_time() {
    if _time_is_container; then
        _warn "容器不执行系统校时；SS2022 使用 sing-box 内置 NTP，其他进程仍依赖宿主机时间。"
        return 0
    fi
    local caps sync_ok=false
    caps=$(awk '/^CapEff:/ {print $2}' /proc/self/status)
    if ! [[ "$caps" =~ ^[0-9a-fA-F]+$ ]] || (( (16#$caps & (1 << 25)) == 0 )); then
        _warn "缺少 CAP_SYS_TIME，不尝试修改系统时间。"
        return 1
    fi
    # 先复用运行中的持续校时服务；仅在需要时使用已有依赖安装路径。
    if command -v chronyc >/dev/null 2>&1 && timeout 5 chronyc tracking >/dev/null 2>&1; then
        timeout 8 chronyc makestep >/dev/null 2>&1 && sync_ok=true
    elif _pkg_install ntpdate >/dev/null 2>&1 && command -v ntpdate >/dev/null 2>&1; then
        timeout 10 ntpdate -u time.cloudflare.com >/dev/null 2>&1 && sync_ok=true
    elif [ "${INIT_SYSTEM:-}" = openrc ] && _pkg_install chrony >/dev/null 2>&1; then
        timeout 10 chronyd -q 'server time.cloudflare.com iburst' >/dev/null 2>&1 && sync_ok=true
    fi
    if [ "$sync_ok" != true ]; then
        _error "系统校时失败，不能宣称已同步；请检查权限、时间源及网络。"
        return 1
    fi
    if _time_probe_ntp time.cloudflare.com 123 && ((TIME_PROBE_OFFSET <= 5 && TIME_PROBE_OFFSET >= -5)); then
        _success "系统校时后复核通过：偏差约 ${TIME_PROBE_OFFSET} 秒。"
    else
        _warn "校时命令已执行，但复核未通过；建议配置持续校时服务并排查底层时钟。"
        return 1
    fi
}

_time_menu() {
    local choice confirm
    echo "1) 时间诊断（只读）"
    echo "2) 修复核心时间补偿并重启 sing-box"
    echo "3) 同步系统时间（非容器且有权限时）"
    echo "0) 返回"
    read -r -p "请选择 [0-3]: " choice
    case "$choice" in
        1) _time_diagnostics ;;
        2)
            [ -x "$SINGBOX_BIN" ] && [ -s "$CONFIG_FILE" ] || { _error "请先安装 sing-box 核心及配置"; return 1; }
            read -r -p "会短暂重启 sing-box；保留自定义/显式关闭的 NTP 配置，继续？(y/N): " confirm
            [[ "$confirm" = y || "$confirm" = Y ]] || return 0
            _time_prepare_ntp_config --force || return 1
            _manage_service restart || return 1
            _time_diagnostics
            ;;
        3) _sync_system_time ;;
        0) return 0 ;;
        *) _error "无效选项"; return 1 ;;
    esac
}

# Clash 节点管理（纯 jq 维护 clash.json 并自动渲染标准 clash.yaml）
_get_proxy_field() {
    local proxy_name="$1" field="$2"
    [ -s "$CLASH_JSON_FILE" ] || return 0
    jq -r --arg name "$proxy_name" '.proxies[]? | select(.name == $name) | ('"$field"') | if . == null then empty else . end' "$CLASH_JSON_FILE" 2>/dev/null | head -n 1
}

_clash_proxy_name_exists() {
    local proxy_name="$1"
    [ -s "$CLASH_JSON_FILE" ] && jq -e --arg name "$proxy_name" 'any(.proxies[]?; .name == $name)' "$CLASH_JSON_FILE" >/dev/null 2>&1
}

_add_node_to_yaml() {
    local proxy_json="$1"
    _with_state_lock _add_node_to_yaml_locked "$proxy_json"
}

_add_node_to_yaml_locked() {
    local proxy_json="$1"
    local proxy_name
    proxy_name=$(printf '%s' "$proxy_json" | jq -r '.name // empty')
    [ -n "$proxy_name" ] && [ "$proxy_name" != "null" ] || { _error "节点名称为空，拒绝写入 Clash 配置。"; return 1; }
    if _clash_proxy_name_exists "$proxy_name"; then
        _error "Clash 配置已存在同名节点 [$proxy_name]，请更换名称。"
        return 1
    fi
    if ! jq -e 'any(.["proxy-groups"][]?; .name == "节点选择")' "$CLASH_JSON_FILE" >/dev/null 2>&1; then
        _error "Clash 配置缺少 [节点选择] 分组，拒绝写入孤立代理。"
        return 1
    fi
    _atomic_modify_yaml_locked "$CLASH_YAML_FILE" '
        .proxies = ((.proxies // []) + [$proxy])
        | (.["proxy-groups"][] | select(.name == "节点选择") | .proxies) |= (((. // []) + [$name]) | unique)
    ' --argjson proxy "$proxy_json" --arg name "$proxy_name"
}

_remove_node_from_yaml() {
    local proxy_name="$1"
    _with_state_lock _remove_node_from_yaml_locked "$proxy_name"
}

_remove_node_from_yaml_locked() {
    local proxy_name="$1"
    _atomic_modify_yaml_locked "$CLASH_YAML_FILE" '
        .proxies = ((.proxies // []) | map(select(.name != $name)))
        | (.["proxy-groups"][] | .proxies) |= ((. // []) | map(select(. != $name)))
    ' --arg name "$proxy_name"
}

_find_proxy_name() {
    local port="$1" type="$2" tag="$3" proxy_name=""
    if [ -n "$tag" ] && [ -f "$METADATA_FILE" ]; then
        local yaml_enabled
        yaml_enabled=$(jq -r --arg t "$tag" '.[$t].yaml // empty' "$METADATA_FILE" 2>/dev/null)
        [ "$yaml_enabled" = "false" ] && return 0
        proxy_name=$(jq -r --arg t "$tag" '.[$t].name // empty' "$METADATA_FILE" 2>/dev/null)
        [ -n "$proxy_name" ] && { echo "$proxy_name"; return 0; }
    fi
    local yaml_type="$type"
    case "$type" in
        shadowtls|shadowsocks) yaml_type="ss" ;;
    esac
    if [ -s "$CLASH_JSON_FILE" ]; then
        proxy_name=$(jq -r --argjson port "$port" --arg type "$yaml_type" '
            [.proxies[]? | select((.port | tonumber?) == $port and .type == $type) | .name][0]
            // [.proxies[]? | select((.port | tonumber?) == $port) | .name][0]
            // empty
        ' "$CLASH_JSON_FILE" 2>/dev/null)
    fi
    echo "$proxy_name"
}

_is_argo_inbound_tag() {
    local tag="$1"
    [[ "$tag" == argo-* ]]
}

_is_shadowtls_inner_tag() {
    local tag="$1"
    [ -s "$CONFIG_FILE" ] || return 1
    jq -e --arg tag "$tag" '.inbounds[]? | select(.type == "shadowtls" and .detour == $tag)' "$CONFIG_FILE" >/dev/null 2>&1
}

# 仅列出主脚本可管理的外层节点：排除 HY2 hop 以及 ShadowTLS 内层。
_list_main_primary_inbounds() {
    [ -s "$CONFIG_FILE" ] || return 0
    local node tag port
    while IFS= read -r node; do
        [ -n "$node" ] || continue
        tag=$(printf '%s' "$node" | jq -r '.tag // empty')
        port=$(printf '%s' "$node" | jq -r '.listen_port // empty')
        [ -n "$tag" ] && [ -n "$port" ] || continue
        [[ "$tag" == *"-hop-"* ]] && continue
        _is_shadowtls_inner_tag "$tag" && continue
        printf '%s\n' "$node"
    done < <(jq -c '.inbounds[]?' "$CONFIG_FILE" 2>/dev/null)
}

_is_protected_yaml_name() {
    return 1
}

_validate_protected_yaml_metadata() {
    return 0
}

_safe_remove_main_credential() {
    local path="$1" resolved resolved_dir trusted_dir
    [ -f "$path" ] || return 0
    resolved=$(readlink -f "$path" 2>/dev/null) || return 1
    trusted_dir=$(readlink -f "$SINGBOX_DIR" 2>/dev/null) || return 1
    resolved_dir=$(dirname "$resolved")
    if [ "$resolved_dir" != "$trusted_dir" ]; then
        _warn "拒绝删除 sing-box 配置目录顶层以外的证书或私钥: $resolved"
        return 1
    fi
    case "${resolved##*/}" in
        *.pem|*.key) ;;
        *) _warn "拒绝删除非证书/私钥文件: $resolved"; return 1 ;;
    esac
    if grep -Fq -- "$resolved" "$CONFIG_FILE" 2>/dev/null; then
        _warn "证书仍被保留节点引用，跳过删除: $resolved"
        return 0
    fi
    rm -f -- "$resolved"
}

_rollback_main_node_creation() {
    local tag="$1"
    [ -n "$tag" ] || return 1
    local node detour cert key hop hop_mode port
    node=$(jq -c --arg tag "$tag" '.inbounds[]? | select(.tag == $tag)' "$CONFIG_FILE" 2>/dev/null | head -n 1)
    detour=$(printf '%s' "$node" | jq -r '.detour // empty' 2>/dev/null)
    cert=$(printf '%s' "$node" | jq -r '.tls.certificate_path // empty' 2>/dev/null)
    key=$(printf '%s' "$node" | jq -r '.tls.key_path // empty' 2>/dev/null)
    port=$(printf '%s' "$node" | jq -r '.listen_port // empty' 2>/dev/null)
    hop=$(jq -r --arg tag "$tag" '.[$tag].portHopping // empty' "$METADATA_FILE" 2>/dev/null)
    hop_mode=$(jq -r --arg tag "$tag" '.[$tag].portHoppingMode // empty' "$METADATA_FILE" 2>/dev/null)
    _atomic_modify_json "$CONFIG_FILE" '
        .inbounds |= map(select(.tag != $tag and .tag != $detour and (((.tag // "") | startswith($tag + "-hop-")) | not)))
    ' --arg tag "$tag" --arg detour "$detour" >/dev/null 2>&1 || true
    _atomic_modify_json "$METADATA_FILE" 'del(.[$tag], .[$detour])' --arg tag "$tag" --arg detour "$detour" >/dev/null 2>&1 || true
    if [ -n "$hop" ] && [ "$hop_mode" != "native" ]; then
        _nft_apply_redirect_rule delete "${hop%-*}" "${hop#*-}" "$port" "singboxlite-hy2-hop-${tag}" \
            || _warn "局部回滚未能删除端口跳跃规则，将由外层完整事务恢复。"
        _save_nftables_rules \
            || _warn "局部回滚未能持久化 nftables，将由外层完整事务恢复。"
    fi
    # 外层创建事务会按完整凭据快照统一恢复；局部回滚不得提前删除用户文件。
    if [ "${MAIN_CREATE_TX_ACTIVE:-0}" != "1" ]; then
        _safe_remove_main_credential "$cert"
        _safe_remove_main_credential "$key"
    fi
    _error "共享 YAML 写入失败，已回滚刚创建的运行配置。"
}

# 检测有效可用总内存（兼容 cgroup v1/v2 容器上限）
_get_total_mem_mb() {
    local total_mem_mb=0 cgroup_limit="" candidate_mb=0 limit_file

    total_mem_mb=$(awk '/^MemTotal:/{print int($2 / 1024); exit}' /proc/meminfo 2>/dev/null)
    [[ "$total_mem_mb" =~ ^[0-9]+$ ]] || total_mem_mb=0

    # cgroup v2 的 memory.high 也可能比 memory.max 更早触发回收；取系统
    # 可见内存、memory.max 和 memory.high 中最小的有效值，兼容嵌套容器。
    if [ -r /sys/fs/cgroup/memory.max ]; then
        for limit_file in /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory.high; do
            [ -r "$limit_file" ] || continue
            cgroup_limit=$(cat "$limit_file" 2>/dev/null)
            if [[ "$cgroup_limit" =~ ^[0-9]+$ ]] && [ "$cgroup_limit" -lt 9223372036854771712 ] 2>/dev/null; then
                candidate_mb=$((cgroup_limit / 1024 / 1024))
                if [ "$candidate_mb" -gt 0 ] && { [ "$total_mem_mb" -eq 0 ] || [ "$candidate_mb" -lt "$total_mem_mb" ]; }; then
                    total_mem_mb=$candidate_mb
                fi
            fi
        done
    elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ]; then
        cgroup_limit=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null)
        if [[ "$cgroup_limit" =~ ^[0-9]+$ ]] && [ "$cgroup_limit" -lt 9223372036854771712 ] 2>/dev/null; then
            candidate_mb=$((cgroup_limit / 1024 / 1024))
            if [ "$candidate_mb" -gt 0 ] && { [ "$total_mem_mb" -eq 0 ] || [ "$candidate_mb" -lt "$total_mem_mb" ]; }; then
                total_mem_mb=$candidate_mb
            fi
        fi
    fi

    [ "$total_mem_mb" -gt 0 ] || total_mem_mb=128
    echo "$total_mem_mb"
}

# Go 运行时软内存限额（适配 64MB / 128MB / 256MB / 512MB 低内存小鸡）
_get_mem_limit() {
    local total_mem_mb limit
    total_mem_mb=$(_get_total_mem_mb)

    if [ "$total_mem_mb" -le 128 ]; then
        # 64MB-128MB 极小内存机器保留充足余量给内核、TLS 与 socket 缓冲
        limit=$((total_mem_mb * 5 / 16))
    elif [ "$total_mem_mb" -le 256 ]; then
        limit=$((total_mem_mb * 45 / 100))
    elif [ "$total_mem_mb" -le 512 ]; then
        limit=$((total_mem_mb * 60 / 100))
    else
        limit=$((total_mem_mb * 75 / 100))
    fi

    [ "$limit" -lt 24 ] && limit=24
    echo "$limit"
}

# Go GC 回收积极度：已配置 GOMEMLIMIT 兜底控内存，GOGC 不宜过低（如 20），
# 否则低内存/带 Swap 容器会陷入高频 GC 扫描与换入换出死循环，导致 CPU 100% 或整机假死。
_get_gogc() {
    local total_mem_mb
    total_mem_mb=$(_get_total_mem_mb)
    if [ "$total_mem_mb" -le 256 ]; then
        echo "80"
    elif [ "$total_mem_mb" -le 512 ]; then
        echo "90"
    else
        echo "100"
    fi
}

# 获取当前已用内存 MB（容器内优先读 cgroup v2/v1 实际用量，避免显示宿主机 /proc/meminfo）
_get_mem_used_mb() {
    local val=""
    if [ -r /sys/fs/cgroup/memory.max ] && [ -r /sys/fs/cgroup/memory.current ]; then
        local max_v
        max_v=$(cat /sys/fs/cgroup/memory.max 2>/dev/null)
        if [[ "$max_v" =~ ^[0-9]+$ ]] && [ "$max_v" -lt 9223372036854771712 ] 2>/dev/null; then
            val=$(cat /sys/fs/cgroup/memory.current 2>/dev/null)
            if [[ "$val" =~ ^[0-9]+$ ]]; then
                echo $((val / 1024 / 1024))
                return 0
            fi
        fi
    elif [ -r /sys/fs/cgroup/memory/memory.limit_in_bytes ] && [ -r /sys/fs/cgroup/memory/memory.usage_in_bytes ]; then
        local max_v
        max_v=$(cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null)
        if [[ "$max_v" =~ ^[0-9]+$ ]] && [ "$max_v" -lt 9223372036854771712 ] 2>/dev/null; then
            val=$(cat /sys/fs/cgroup/memory/memory.usage_in_bytes 2>/dev/null)
            if [[ "$val" =~ ^[0-9]+$ ]]; then
                echo $((val / 1024 / 1024))
                return 0
            fi
        fi
    fi

    awk '
        /^MemTotal:/ { t=$2 }
        /^MemAvailable:/ { a=$2; has_a=1 }
        /^MemFree:/ { f=$2 }
        /^Buffers:/ { b=$2 }
        /^Cached:/ { c=$2 }
        END {
            if (t <= 0) { print "?"; exit }
            avail = has_a ? a : (f + b + c)
            used = int((t - avail) / 1024)
            if (used < 0) used = 0
            print used
        }
    ' /proc/meminfo 2>/dev/null || echo "?"
}

# 低内存多核小鸡限制 GOMAXPROCS 为 2（避免锁死为 1 导致 GC 与转发争抢单核卡顿）
_get_gomaxprocs() {
    local total_mem_mb
    total_mem_mb=$(_get_total_mem_mb)
    if [ "$total_mem_mb" -le 256 ]; then
        echo "2"
    else
        echo ""
    fi
}

# 检查目标路径所在分区的可用空间（单位 MB）
_check_disk_space_mb() {
    local target_dir="${1:-/usr/local/bin}" min_mb="${2:-45}" avail_mb=""
    mkdir -p "$target_dir" 2>/dev/null || target_dir="/"
    avail_mb=$(df -Pm "$target_dir" 2>/dev/null | awk 'NR==2 {print $4}')
    if [[ "$avail_mb" =~ ^[0-9]+$ ]] && [ "$avail_mb" -lt "$min_mb" ]; then
        _error "磁盘可用空间不足（${target_dir} 仅剩 ${avail_mb}MB，至少建议 ${min_mb}MB），已取消操作防止写爆磁盘。"
        _info "可先进入主菜单 [13] 清理系统日志与缓存释放空间。"
        return 1
    fi
    return 0
}

# 页缓存由内核按内存压力自动回收。容器中 /proc/sys/vm/drop_caches 可能
# 意外映射到宿主机全局开关，主动写入会影响整台宿主机，甚至触发容器重启。
_release_install_cache() {
    sync 2>/dev/null || true
    return 0
}

# --- 核心变量定义 ---
export SINGBOX_DIR="/usr/local/etc/sing-box"
export SINGBOX_BIN="/usr/local/bin/sing-box"
export SINGBOX_FIXED_VERSION
export BIAO_BOX_VERSION
export BIAO_BOX_UPSTREAM_VERSION
export BIAO_BOX_REPO
export OFFICIAL_SINGBOX_REPO
export SINGBOX_CORE_LOCK_FILE="${SINGBOX_DIR}/core-version.lock"
export CONFIG_FILE="${SINGBOX_DIR}/config.json"
export CLASH_JSON_FILE="${SINGBOX_DIR}/clash.json"
export CLASH_YAML_FILE="${SINGBOX_DIR}/clash.yaml"
export METADATA_FILE="${SINGBOX_DIR}/metadata.json"
export RUNTIME_DIR="/run/singboxlite"
export PID_FILE="${RUNTIME_DIR}/sing-box.pid"
export DEP_STATE_FILE="${SINGBOX_DIR}/dependencies.ok"
export DEP_STATE_VERSION="20261216-lowmem-nolog-noyq-1"
_detect_init_system
case "$INIT_SYSTEM" in
    openrc) export SERVICE_FILE="/etc/init.d/sing-box" ;;
    systemd) export SERVICE_FILE="/etc/systemd/system/sing-box.service" ;;
    *) export SERVICE_FILE="" ;;
esac

server_ip=""
BATCH_MODE=false
VIEW_LINKS_TMP=""
_cleanup_main_temp_files() {
    [ -z "${VIEW_LINKS_TMP:-}" ] || rm -f -- "$VIEW_LINKS_TMP"
}
trap _cleanup_main_temp_files EXIT
# 极简依赖安装（纯 curl + jq，免 yq/wget/cron/socat/lsof/unzip/procps/nftables，nftables 仅 HY2 跳跃按需装）
_install_dependencies() {
    local force="${1:-false}"
    if [ "$force" != "true" ] && [ -s "$DEP_STATE_FILE" ] && grep -qx "$DEP_STATE_VERSION" "$DEP_STATE_FILE" 2>/dev/null; then
        local missing_cached=""
        for cmd in bash jq curl openssl tar flock; do
            if ! command -v "$cmd" &>/dev/null; then
                missing_cached="$missing_cached $cmd"
            fi
        done
        if [ -z "$missing_cached" ]; then
            return 0
        fi
        _warn "依赖缓存存在，但关键工具缺失:${missing_cached}，将执行一次修复安装。"
    fi

    # 核心依赖：极简集合（已去除 wget 与 yq，最大限度省磁盘）
    local lock_pkg="util-linux"
    command -v apk &>/dev/null && lock_pkg="util-linux-misc"
    local core_pkgs="bash curl jq openssl tar ca-certificates ${lock_pkg}"
    local need_pkgs="" cmd
    for cmd in bash curl jq openssl tar flock; do
        if ! command -v "$cmd" &>/dev/null; then
            need_pkgs="$core_pkgs"
            break
        fi
    done

    if [ -n "$need_pkgs" ]; then
        _info "正在安装精简核心依赖..."
        _pkg_install $need_pkgs
        if ! command -v flock &>/dev/null; then
            _pkg_install util-linux 2>/dev/null || true
        fi
    fi

    # 关键依赖验证：如果核心工具缺失则无法继续
    local missing=""
    for cmd in bash jq curl openssl tar flock; do
        if ! command -v "$cmd" &>/dev/null; then
            missing="$missing $cmd"
        fi
    done
    if [ -n "$missing" ]; then
        _error "以下关键依赖安装失败:${missing}"
        _error "请使用系统包管理器手动安装这些工具（如 apk add / apt-get install / yum install）"
        exit 1
    fi

    mkdir -p "$SINGBOX_DIR"
    printf '%s\n' "$DEP_STATE_VERSION" > "$DEP_STATE_FILE"
}

# 未装 sing-box 时主菜单只准备最小通用工具；免 yq/wget/nftables/cron/iproute2/unzip
_install_menu_dependencies() {
    local lock_pkg="util-linux" missing="" cmd
    command -v apk >/dev/null 2>&1 && lock_pkg="util-linux-misc"
    for cmd in bash jq curl openssl tar flock timeout; do
        command -v "$cmd" >/dev/null 2>&1 || missing="$missing $cmd"
    done
    if [ -n "$missing" ]; then
        _info "正在补齐基础依赖:${missing}"
        _pkg_install bash jq curl openssl tar ca-certificates "$lock_pkg" || return 1
    fi
    for cmd in bash jq curl openssl tar flock timeout; do
        command -v "$cmd" >/dev/null 2>&1 || { _error "缺少基础依赖: $cmd"; return 1; }
    done
}

# 确保 nftables 可用，并检测实际 netfilter 写入能力
_ensure_nftables() {
    if ! command -v nft &>/dev/null; then
        _info "未检测到 nftables，尝试安装..."
        _pkg_install nftables
        if ! command -v nft &>/dev/null; then
            _error "nftables 安装失败。"
            return 1
        fi
        _success "nftables 安装成功。"
    fi

    if ! _nft_can_redirect 65530 65531; then
        _warn "nftables 命令存在，但当前环境无 netfilter 写权限（容器/LXC 无特权模式）。"
        _warn "Hysteria2 端口跳跃将自动降级为 sing-box 原生监听。"
        return 2
    fi

    return 0
}

_singbox_official_lock_version() {
    local ver=""
    [ -s "$SINGBOX_CORE_LOCK_FILE" ] || return 1
    ver=$(tr -d ' \t\r\n' < "$SINGBOX_CORE_LOCK_FILE")
    # 旧脚本曾把 Biao-Box 产品号写入此锁；那不是官方锁定，不能挡住官方升级。
    case "$ver" in
        1.0.0|*-biaobox.*|*-sblite.*) return 1 ;;
    esac
    [[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    printf '%s\n' "$ver"
}

_singbox_core_is_locked() {
    _singbox_official_lock_version >/dev/null
}

_write_singbox_core_lock() {
    local tmp
    mkdir -p "$SINGBOX_DIR" || return 1
    tmp=$(mktemp "${SINGBOX_CORE_LOCK_FILE}.tmp.XXXXXX") || return 1
    if ! printf '%s\n' "$SINGBOX_FIXED_VERSION" > "$tmp" \
        || ! chmod 600 "$tmp" \
        || ! mv -f "$tmp" "$SINGBOX_CORE_LOCK_FILE"; then
        rm -f -- "$tmp"
        return 1
    fi
}

# 官方 sing-box：latest 跟随 SagerNet 最新稳定版；否则按官方锁定 tag 安装。
_install_official_sing_box() {
    local requested_version="${1:-latest}"
    local api_url requested_label
    # 必须在下载和替换二进制之前拦截，避免留下官方核心跑不动的配置。
    _refuse_official_core_if_xhttp_present || return 1
    case "$requested_version" in
        latest)
            api_url="https://api.github.com/repos/${OFFICIAL_SINGBOX_REPO}/releases/latest"
            requested_label="官方最新稳定版"
            ;;
        "$SINGBOX_FIXED_VERSION")
            api_url="https://api.github.com/repos/${OFFICIAL_SINGBOX_REPO}/releases/tags/v${SINGBOX_FIXED_VERSION}"
            requested_label="官方锁定版 v${SINGBOX_FIXED_VERSION}"
            ;;
        *)
            _error "不允许安装未授权的官方 sing-box 版本: ${requested_version}"
            return 1
            ;;
    esac
    _info "正在安装 ${requested_label}（来自 ${OFFICIAL_SINGBOX_REPO}）..."
    local arch=$(uname -m)
    local arch_tag
    case $arch in
        x86_64|amd64) arch_tag='amd64' ;;
        aarch64|arm64) arch_tag='arm64' ;;
        armv7l) arch_tag='armv7' ;;
        *) _error "不支持的架构：$arch"; return 1 ;;
    esac

    local libc_suffix=""
    if ldd --version 2>&1 | grep -qi musl || [ -f /etc/alpine-release ]; then
        _info "检测到 musl libc (Alpine 等系统)，将下载 musl 版本..."
        libc_suffix="-musl"
    fi

    local search_pattern="linux-${arch_tag}${libc_suffix}.tar.gz"
    local asset_info release_tag release_draft release_prerelease
    local asset_count asset_name download_url asset_digest release_version expected_asset_name
    if ! asset_info=$(curl -fsSL --retry 3 --connect-timeout 10 "$api_url" | jq -r --arg pattern "$search_pattern" '
        [.assets[] | select(.name | endswith($pattern))] as $matches
        | [(.tag_name // ""),
           (if (.draft | type) == "boolean" then .draft else true end),
           (if (.prerelease | type) == "boolean" then .prerelease else true end),
           ($matches | length), ($matches[0].name // ""),
           ($matches[0].browser_download_url // ""), ($matches[0].digest // "")]
        | @tsv
    '); then
        _error "无法读取 sing-box 官方发布信息。"
        return 1
    fi
    IFS=$'\t' read -r release_tag release_draft release_prerelease asset_count asset_name download_url asset_digest <<< "$asset_info"
    if [[ ! "$release_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || [ "$release_draft" != "false" ] || [ "$release_prerelease" != "false" ]; then
        _error "sing-box 官方发布元数据无效或不是稳定版，已拒绝安装。"
        return 1
    fi
    release_version="${release_tag#v}"
    if [ "$requested_version" != "latest" ] && [ "$release_version" != "$requested_version" ]; then
        _error "官方锁定版响应不匹配：请求 v${requested_version}，实际为 ${release_tag}。"
        return 1
    fi
    if [ "$asset_count" != "1" ]; then
        _error "sing-box 官方发布中目标资产数量异常 (${asset_count:-无法解析})，已拒绝安装。"
        return 1
    fi
    expected_asset_name="sing-box-${release_version}-linux-${arch_tag}${libc_suffix}.tar.gz"
    if [ "$asset_name" != "$expected_asset_name" ] || [ -z "$download_url" ] \
        || [[ "$download_url" != "https://github.com/${OFFICIAL_SINGBOX_REPO}/releases/download/${release_tag}/${expected_asset_name}" ]]; then
        _error "无法获取可信的官方 sing-box 下载链接 (搜索: ${search_pattern})。"
        return 1
    fi
    if [[ ! "$asset_digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
        _error "sing-box 官方资产缺少有效的 API SHA-256 摘要，已拒绝替换核心。"
        return 1
    fi

    _check_disk_space_mb "$(dirname "$SINGBOX_BIN")" 45 || return 1
    local temp_dir extracted_bin expected actual staged_bin digest_file extracted_version
    mkdir -p /var/tmp || { _error "创建安装临时目录失败。"; return 1; }
    local stale_dir stale_pid
    for stale_dir in /var/tmp/.singbox-install.*; do
        [ -d "$stale_dir" ] || continue
        stale_pid=""
        [ -s "${stale_dir}/.active" ] && stale_pid=$(cat "${stale_dir}/.active" 2>/dev/null)
        if [ -n "$stale_pid" ] && kill -0 "$stale_pid" 2>/dev/null; then
            continue
        fi
        rm -rf -- "$stale_dir"
    done
    temp_dir=$(mktemp -d /var/tmp/.singbox-install.XXXXXX) || { _error "创建临时目录失败。"; return 1; }
    printf '%s\n' "$$" > "${temp_dir}/.active"
    digest_file="${temp_dir}/.archive.sha256"

    _info "正在下载并校验官方 sing-box 安装包..."
    if command -v sha256sum &>/dev/null; then
        curl -fsSL --retry 3 --connect-timeout 15 "$download_url" | tee >(sha256sum > "$digest_file") | tar -xzf - -C "$temp_dir"
    else
        curl -fsSL --retry 3 --connect-timeout 15 "$download_url" | tee >(openssl dgst -sha256 > "$digest_file") | tar -xzf - -C "$temp_dir"
    fi
    local -a stream_status=("${PIPESTATUS[@]}")
    if [ "${stream_status[0]:-1}" -ne 0 ] || [ "${stream_status[2]:-1}" -ne 0 ]; then
        _error "官方 sing-box 安装包下载失败。"
        rm -rf "$temp_dir"
        return 1
    fi
    local digest_wait=0
    while [ ! -s "$digest_file" ] && [ "$digest_wait" -lt 50 ]; do
        sleep 0.1
        digest_wait=$((digest_wait + 1))
    done
    expected="${asset_digest#sha256:}"
    if command -v sha256sum &>/dev/null; then
        actual=$(awk '{print $1}' "$digest_file" 2>/dev/null)
    else
        actual=$(awk '{print $NF}' "$digest_file" 2>/dev/null)
    fi
    if [ -z "$expected" ] || [ -z "$actual" ] || [ "${expected,,}" != "${actual,,}" ]; then
        _error "官方 sing-box 安装包 SHA-256 校验失败，已拒绝替换核心。"
        rm -rf "$temp_dir"
        return 1
    fi

    extracted_bin=$(find "$temp_dir" -name sing-box -type f 2>/dev/null | head -n 1)
    if [ -z "$extracted_bin" ]; then
        _error "解压后未找到 sing-box 二进制文件。"
        rm -rf "$temp_dir"
        return 1
    fi
    chmod 755 "$extracted_bin" || { rm -rf "$temp_dir"; return 1; }
    if ! "$extracted_bin" version >/dev/null 2>&1; then
        _error "下载的官方 sing-box 核心无法执行，已拒绝安装。"
        rm -rf "$temp_dir"
        return 1
    fi
    local ver_line
    ver_line=$("$extracted_bin" version 2>/dev/null | head -n 1)
    if printf '%s' "$ver_line" | grep -Eqi 'Biao-Box|biao-box|sblite-core'; then
        _error "下载的核心带有 Biao-Box 产品名，已拒绝当作官方 sing-box 安装。"
        rm -rf "$temp_dir"
        return 1
    fi
    extracted_version=$(printf '%s' "$ver_line" | sed -n 's/^sing-box version \([^[:space:]]*\).*/\1/p' | head -n 1)
    if [ "$extracted_version" != "$release_version" ]; then
        _error "下载核心版本与官方发布不匹配：期望 v${release_version}，实际 v${extracted_version:-未知}。"
        rm -rf "$temp_dir"
        return 1
    fi

    if [ -s "$CONFIG_FILE" ]; then
        local validation_result
        if ! validation_result=$(_check_combined_config_files "$extracted_bin" "$CONFIG_FILE" 2>&1); then
            _error "新核心无法加载当前 config.json，已取消更新："
            echo "$validation_result"
            rm -rf "$temp_dir"
            return 1
        fi
    fi

    mkdir -p "$(dirname "$SINGBOX_BIN")" || { rm -rf "$temp_dir"; return 1; }
    staged_bin=$(mktemp "$(dirname "$SINGBOX_BIN")/.sing-box.new.XXXXXX") || { rm -rf "$temp_dir"; return 1; }
    rm -f -- "$staged_bin"
    if ! mv -f -- "$extracted_bin" "$staged_bin"; then
        if ! cp -- "$extracted_bin" "$staged_bin"; then
            rm -f -- "$staged_bin"; rm -rf -- "$temp_dir"; return 1
        fi
    fi
    chmod 755 "$staged_bin" || { rm -f -- "$staged_bin"; rm -rf -- "$temp_dir"; return 1; }

    SINGBOX_UPDATE_BACKUP=""
    SINGBOX_UPDATE_HAD_OLD="false"
    if [ -f "$SINGBOX_BIN" ]; then
        SINGBOX_UPDATE_HAD_OLD="true"
        SINGBOX_UPDATE_BACKUP="$(dirname "$SINGBOX_BIN")/.sing-box.rollback.$$"
        # 优先同目录硬链接回滚：0 字节额外磁盘与页缓存开销，失败再回退 cp
        ln -f "$SINGBOX_BIN" "$SINGBOX_UPDATE_BACKUP" 2>/dev/null || cp -p "$SINGBOX_BIN" "$SINGBOX_UPDATE_BACKUP" || {
            rm -f "$staged_bin"; rm -rf "$temp_dir"; return 1;
        }
    fi
    if ! mv -f "$staged_bin" "$SINGBOX_BIN"; then
        rm -f "$staged_bin" "$SINGBOX_UPDATE_BACKUP"
        rm -rf "$temp_dir"
        return 1
    fi

    rm -rf "$temp_dir"
    _release_install_cache
    SINGBOX_STAGED_VERSION="$release_version"
    # 官方核心不应再保留指向自身的 biao-box 名称，以免与自维护版混淆。
    if [ -L /usr/local/bin/biao-box ]; then
        rm -f /usr/local/bin/biao-box
    fi
    _success "官方 sing-box v${release_version} 已安全暂存: ${SINGBOX_BIN}"
}

# 统一入口：latest / official-locked 走 SagerNet；biaobox 走自维护仓库。
_install_sing_box() {
    local requested_version="${1:-latest}"
    case "$requested_version" in
        latest|official-latest)
            _install_official_sing_box latest
            ;;
        official-locked|"$SINGBOX_FIXED_VERSION")
            _install_official_sing_box "$SINGBOX_FIXED_VERSION"
            ;;
        biaobox)
            _install_biaobox_core
            ;;
        *)
            _error "不允许安装未授权的核心目标: ${requested_version}"
            return 1
            ;;
    esac
}

_biaobox_semver_gt() {
    local a1 a2 a3 b1 b2 b3
    IFS=. read -r a1 a2 a3 _ <<EOF
${1}.0.0.0
EOF
    IFS=. read -r b1 b2 b3 _ <<EOF
${2}.0.0.0
EOF
    a1=${a1:-0}; a2=${a2:-0}; a3=${a3:-0}
    b1=${b1:-0}; b2=${b2:-0}; b3=${b3:-0}
    [ "$a1" -gt "$b1" ] && return 0
    [ "$a1" -lt "$b1" ] && return 1
    [ "$a2" -gt "$b2" ] && return 0
    [ "$a2" -lt "$b2" ] && return 1
    [ "$a3" -gt "$b3" ] && return 0
    return 1
}

# 从同标签的 sha256sums.txt 读取指定资产的 SHA-256。成功时打印 sha256:<hex>。
_biaobox_digest_from_sums() {
    local release_tag="$1" asset_name="$2" sums_url sums line hash name
    sums_url="https://github.com/${BIAO_BOX_REPO}/releases/download/${release_tag}/sha256sums.txt"
    sums=$(curl -fsSL --retry 3 --connect-timeout 10 "$sums_url") || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        hash=$(printf '%s' "$line" | awk '{print $1}')
        name=$(printf '%s' "$line" | awk '{print $2}')
        name="${name#\*}"
        name="${name##*/}"
        if [ "$name" = "$asset_name" ] && [[ "$hash" =~ ^[0-9a-fA-F]{64}$ ]]; then
            printf 'sha256:%s\n' "${hash,,}"
            return 0
        fi
    done <<< "$sums"
    return 1
}

# 从一次 GitHub Release JSON 中取出匹配的 linux 资产。成功时打印：
# tag<TAB>draft<TAB>prerelease<TAB>count<TAB>name<TAB>url<TAB>digest
_biaobox_extract_release_asset() {
    local json="$1" pattern="$2"
    printf '%s' "$json" | jq -r --arg pattern "$pattern" '
        (. // {}) as $rel
        | [.assets[]? | select(.name == $pattern)] as $matches
        | [($rel.tag_name // ""),
           (if ($rel.draft | type) == "boolean" then $rel.draft else true end),
           (if ($rel.prerelease | type) == "boolean" then $rel.prerelease else true end),
           ($matches | length), ($matches[0].name // ""),
           ($matches[0].browser_download_url // ""), ($matches[0].digest // "")]
        | @tsv
    '
}

# 校验并规范化一次发布记录。成功时打印：tag<TAB>version<TAB>url<TAB>digest
_biaobox_accept_release_fields() {
    local release_tag="$1" release_draft="$2" release_prerelease="$3"
    local asset_count="$4" asset_name="$5" download_url="$6" asset_digest="$7"
    local arch_tag="$8"
    local expected_asset_name="biao-box-linux-${arch_tag}.tar.gz"
    local release_version digest
    if [[ ! "$release_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || [ "$release_draft" != "false" ] || [ "$release_prerelease" != "false" ]; then
        return 1
    fi
    release_version="${release_tag#v}"
    if [ "$asset_count" != "1" ]; then
        return 1
    fi
    if [ "$asset_name" != "$expected_asset_name" ] || [ -z "$download_url" ] \
        || [[ "$download_url" != "https://github.com/${BIAO_BOX_REPO}/releases/download/${release_tag}/${expected_asset_name}" ]]; then
        return 1
    fi
    digest="$asset_digest"
    if [[ ! "$digest" =~ ^sha256:[0-9a-fA-F]{64}$ ]]; then
        digest=$(_biaobox_digest_from_sums "$release_tag" "$expected_asset_name") || return 1
    fi
    printf '%s\t%s\t%s\t%s\n' "$release_tag" "$release_version" "$download_url" "sha256:${digest#sha256:}"
}

_biaobox_try_release_json() {
    local json="$1" arch_tag="$2"
    local asset_info release_tag release_draft release_prerelease asset_count asset_name download_url asset_digest
    [ -n "$json" ] || return 1
    if printf '%s' "$json" | jq -e 'type == "object" and has("tag_name")' >/dev/null 2>&1; then
        :
    else
        return 1
    fi
    asset_info=$(_biaobox_extract_release_asset "$json" "biao-box-linux-${arch_tag}.tar.gz") || return 1
    IFS=$'\t' read -r release_tag release_draft release_prerelease asset_count asset_name download_url asset_digest <<< "$asset_info"
    _biaobox_accept_release_fields "$release_tag" "$release_draft" "$release_prerelease" \
        "$asset_count" "$asset_name" "$download_url" "$asset_digest" "$arch_tag"
}

_biaobox_fetch_json() {
    local url="$1"
    curl -fsSL --retry 3 --connect-timeout 10 -H "Accept: application/vnd.github+json" "$url"
}

# 走文档约定的直链与 sha256sums.txt，用于 Releases 列表/详情 API 为空但仍有标签资产的情况。
_biaobox_probe_documented_release() {
    local release_tag="$1" arch_tag="$2"
    local expected_asset_name="biao-box-linux-${arch_tag}.tar.gz"
    local download_url="https://github.com/${BIAO_BOX_REPO}/releases/download/${release_tag}/${expected_asset_name}"
    local code digest
    [[ "$release_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    code=$(curl -sS -L -o /dev/null -w '%{http_code}' --retry 3 --connect-timeout 10 -I "$download_url" || true)
    [ "$code" = "200" ] || return 1
    digest=$(_biaobox_digest_from_sums "$release_tag" "$expected_asset_name") || return 1
    printf '%s\t%s\t%s\t%s\n' "$release_tag" "${release_tag#v}" "$download_url" "$digest"
}

# 从 /releases 列表中选出最高版本、且带 Biao-Box 资产的稳定发布。
_biaobox_try_releases_list() {
    local arch_tag="$1" json entry resolved tag ver best="" best_tag=""
    json=$(_biaobox_fetch_json "https://api.github.com/repos/${BIAO_BOX_REPO}/releases?per_page=100") || return 1
    if [ -z "$json" ] || [ "$json" = "[]" ]; then
        return 1
    fi
    if ! printf '%s' "$json" | jq -e 'type == "array"' >/dev/null 2>&1; then
        return 1
    fi
    while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        if ! resolved=$(_biaobox_try_release_json "$entry" "$arch_tag"); then
            continue
        fi
        IFS=$'\t' read -r tag ver _ _ <<< "$resolved"
        if [ -z "$best_tag" ] || _biaobox_semver_gt "$ver" "${best_tag#v}"; then
            best="$resolved"
            best_tag="$tag"
        fi
    done < <(printf '%s' "$json" | jq -c '.[]')
    [ -n "$best" ] || return 1
    printf '%s\n' "$best"
}

_biaobox_try_release_endpoint() {
    local url="$1" arch_tag="$2" json
    json=$(_biaobox_fetch_json "$url") || return 1
    _biaobox_try_release_json "$json" "$arch_tag"
}

# 列出远程 vX.Y.Z 稳定标签（不含 pre-release 后缀）。不把上游遗留标签直接当产品版，
# 调用方必须再确认该标签具有 biao-box 资产。
_biaobox_list_stable_tags() {
    local json refs
    json=$(_biaobox_fetch_json "https://api.github.com/repos/${BIAO_BOX_REPO}/git/matching-refs/tags/v") || json=""
    if [ -z "$json" ] || [ "$json" = "[]" ] || ! printf '%s' "$json" | jq -e 'type == "array"' >/dev/null 2>&1; then
        json=$(_biaobox_fetch_json "https://api.github.com/repos/${BIAO_BOX_REPO}/tags?per_page=100") || return 1
    fi
    refs=$(printf '%s' "$json" | jq -r '.[] | ((.ref // empty) | sub("^refs/tags/"; "")) // .name // empty') || return 1
    printf '%s\n' "$refs" | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sed 's/^v//' \
        | sort -t. -k1,1nr -k2,2nr -k3,3nr | sed 's/^/v/'
}

# 发现自维护仓库最新稳定版：优先 Releases 列表中的最高版本，其次 /releases/latest，
# 若列表 API 仍返回空，则按标签从高到低尝试 /releases/tags/<tag> 和文档约定直链。
# 成功时打印：tag<TAB>version<TAB>url<TAB>digest
_resolve_latest_biaobox_release() {
    local arch_tag="$1" resolved tag
    if resolved=$(_biaobox_try_releases_list "$arch_tag"); then
        printf '%s\n' "$resolved"
        return 0
    fi
    if resolved=$(_biaobox_try_release_endpoint "https://api.github.com/repos/${BIAO_BOX_REPO}/releases/latest" "$arch_tag"); then
        printf '%s\n' "$resolved"
        return 0
    fi
    while IFS= read -r tag; do
        [ -n "$tag" ] || continue
        if resolved=$(_biaobox_try_release_endpoint "https://api.github.com/repos/${BIAO_BOX_REPO}/releases/tags/${tag}" "$arch_tag"); then
            printf '%s\n' "$resolved"
            return 0
        fi
        if resolved=$(_biaobox_probe_documented_release "$tag" "$arch_tag"); then
            printf '%s\n' "$resolved"
            return 0
        fi
    done < <(_biaobox_list_stable_tags)
    return 1
}

_install_biaobox_core() {
    local requested_label="自维护版 Biao-Box（最新稳定版）"
    _info "正在安装 ${requested_label}（来自 ${BIAO_BOX_REPO}；官方 sing-box 不能运行 VLESS + XHTTP + Reality）..."
    local arch=$(uname -m)
    local arch_tag
    case $arch in
        x86_64|amd64) arch_tag='amd64' ;;
        aarch64|arm64) arch_tag='arm64' ;;
        *) _error "当前 Biao-Box 发布仅提供 linux-amd64 / linux-arm64。不支持的架构：$arch"; return 1 ;;
    esac

    # 发布资产为 CGO_ENABLED=0 构建，Alpine/musl 与 glibc 使用同一包。
    if ldd --version 2>&1 | grep -qi musl || [ -f /etc/alpine-release ]; then
        _info "检测到 musl libc，将使用 Biao-Box 的便携构建（无单独 musl 包）。"
    fi

    local search_pattern="biao-box-linux-${arch_tag}.tar.gz"
    local resolved release_tag release_version download_url asset_digest expected_asset_name
    expected_asset_name="$search_pattern"
    if ! resolved=$(_resolve_latest_biaobox_release "$arch_tag"); then
        _error "无法发现 ${BIAO_BOX_REPO} 的最新稳定版（已尝试 Releases 列表、latest、标签与文档直链）。"
        return 1
    fi
    IFS=$'\t' read -r release_tag release_version download_url asset_digest <<< "$resolved"
    if [[ ! "$release_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] \
        || [ "$release_version" != "${release_tag#v}" ] \
        || [ "$download_url" != "https://github.com/${BIAO_BOX_REPO}/releases/download/${release_tag}/${expected_asset_name}" ] \
        || [[ ! "$asset_digest" =~ ^sha256:[0-9a-fA-F]{64}$ ]]; then
        _error "Biao-Box 最新稳定版元数据无效或不是 vX.Y.Z 稳定版，已拒绝安装。"
        return 1
    fi
    _info "将安装 Biao-Box ${release_tag}（仓库最新稳定版，非锁定产品号）。"

    local temp_dir extracted_bin expected actual staged_bin digest_file extracted_version
    _check_disk_space_mb "$(dirname "$SINGBOX_BIN")" 45 || return 1
    mkdir -p /var/tmp || { _error "创建安装临时目录失败。"; return 1; }
    # 上一次安装若被 OOM/SIGKILL 终止，退出清理不会执行。只清理本脚本
    # 使用的精确目录，避免残留的 90MB 二进制继续挤占容器内存配额。
    local stale_dir stale_pid
    for stale_dir in /var/tmp/.singbox-install.*; do
        [ -d "$stale_dir" ] || continue
        stale_pid=""
        [ -s "${stale_dir}/.active" ] && stale_pid=$(cat "${stale_dir}/.active" 2>/dev/null)
        if [ -n "$stale_pid" ] && kill -0 "$stale_pid" 2>/dev/null; then
            continue
        fi
        rm -rf -- "$stale_dir"
    done
    temp_dir=$(mktemp -d /var/tmp/.singbox-install.XXXXXX) || { _error "创建临时目录失败。"; return 1; }
    printf '%s\n' "$$" > "${temp_dir}/.active"
    digest_file="${temp_dir}/.archive.sha256"

    _info "正在下载并校验 Biao-Box 安装包..."
    if command -v sha256sum &>/dev/null; then
        curl -fsSL --retry 3 --connect-timeout 15 "$download_url" | tee >(sha256sum > "$digest_file") | tar -xzf - -C "$temp_dir"
    else
        curl -fsSL --retry 3 --connect-timeout 15 "$download_url" | tee >(openssl dgst -sha256 > "$digest_file") | tar -xzf - -C "$temp_dir"
    fi
    local -a stream_status=("${PIPESTATUS[@]}")
    if [ "${stream_status[0]:-1}" -ne 0 ] || [ "${stream_status[2]:-1}" -ne 0 ]; then
        _error "Biao-Box 安装包下载失败。"
        rm -rf "$temp_dir"
        return 1
    fi
    local digest_wait=0
    while [ ! -s "$digest_file" ] && [ "$digest_wait" -lt 50 ]; do
        sleep 0.1
        digest_wait=$((digest_wait + 1))
    done
    expected="${asset_digest#sha256:}"
    if command -v sha256sum &>/dev/null; then
        actual=$(awk '{print $1}' "$digest_file" 2>/dev/null)
    else
        actual=$(awk '{print $NF}' "$digest_file" 2>/dev/null)
    fi
    if [ -z "$expected" ] || [ -z "$actual" ] || [ "${expected,,}" != "${actual,,}" ]; then
        _error "Biao-Box 安装包 SHA-256 校验失败，已拒绝替换核心。"
        rm -rf "$temp_dir"
        return 1
    fi

    extracted_bin=$(find "$temp_dir" -name biao-box -type f 2>/dev/null | head -n 1)
    if [ -z "$extracted_bin" ]; then
        extracted_bin=$(find "$temp_dir" -name sing-box -type f 2>/dev/null | head -n 1)
    fi
    if [ -z "$extracted_bin" ]; then
        _error "解压后未找到 Biao-Box 二进制文件。"
        rm -rf "$temp_dir"
        return 1
    fi
    chmod 755 "$extracted_bin" || { rm -rf "$temp_dir"; return 1; }
    if ! "$extracted_bin" version >/dev/null 2>&1; then
        _error "下载的 Biao-Box 核心无法执行，已拒绝安装。"
        rm -rf "$temp_dir"
        return 1
    fi
    extracted_version=$("$extracted_bin" version 2>/dev/null | sed -n -E 's/^(Biao-Box|biao-box|sblite-core) version ([^[:space:]]+).*/\2/p' | head -n 1)
    if [ -z "$extracted_version" ]; then
        _error "下载的核心不是 Biao-Box（version 输出缺少产品名），已拒绝安装，以免与官方 sing-box 混淆。"
        rm -rf "$temp_dir"
        return 1
    fi
    if [ "$extracted_version" != "$release_version" ]; then
        _error "下载核心版本与发布不匹配：期望 v${release_version}，实际 v${extracted_version:-未知}。"
        rm -rf "$temp_dir"
        return 1
    fi

    # 在触碰旧核心之前，用新核心校验真实的双配置组合。
    if [ -s "$CONFIG_FILE" ]; then
        local validation_result
        if ! validation_result=$(_check_combined_config_files "$extracted_bin" "$CONFIG_FILE" 2>&1); then
            _error "新核心无法加载当前 config.json，已取消更新："
            echo "$validation_result"
            rm -rf "$temp_dir"
            return 1
        fi
    fi

    mkdir -p "$(dirname "$SINGBOX_BIN")" || { rm -rf "$temp_dir"; return 1; }
    staged_bin=$(mktemp "$(dirname "$SINGBOX_BIN")/.sing-box.new.XXXXXX") || { rm -rf "$temp_dir"; return 1; }
    rm -f -- "$staged_bin"
    if ! mv -f -- "$extracted_bin" "$staged_bin"; then
        # /var/tmp 与安装目录通常位于同一文件系统；跨文件系统时再退回
        # cp，保证原子替换流程仍可用。
        if ! cp -- "$extracted_bin" "$staged_bin"; then
            rm -f -- "$staged_bin"; rm -rf -- "$temp_dir"; return 1
        fi
    fi
    chmod 755 "$staged_bin" || { rm -f -- "$staged_bin"; rm -rf -- "$temp_dir"; return 1; }

    SINGBOX_UPDATE_BACKUP=""
    SINGBOX_UPDATE_HAD_OLD="false"
    if [ -f "$SINGBOX_BIN" ]; then
        SINGBOX_UPDATE_HAD_OLD="true"
        SINGBOX_UPDATE_BACKUP="$(dirname "$SINGBOX_BIN")/.sing-box.rollback.$$"
        # 优先同目录硬链接回滚：0 字节额外磁盘与页缓存开销，失败再回退 cp
        ln -f "$SINGBOX_BIN" "$SINGBOX_UPDATE_BACKUP" 2>/dev/null || cp -p "$SINGBOX_BIN" "$SINGBOX_UPDATE_BACKUP" || {
            rm -f "$staged_bin"; rm -rf "$temp_dir"; return 1;
        }
    fi
    if ! mv -f "$staged_bin" "$SINGBOX_BIN"; then
        rm -f "$staged_bin" "$SINGBOX_UPDATE_BACKUP"
        rm -rf "$temp_dir"
        return 1
    fi

    rm -rf "$temp_dir"
    _release_install_cache
    SINGBOX_STAGED_VERSION="$release_version"
    # 脚本其余部分仍通过 /usr/local/bin/sing-box 调用；同时提供 biao-box 名称以免与官方核心混淆。
    ln -sfn "$SINGBOX_BIN" /usr/local/bin/biao-box 2>/dev/null || true
    _success "Biao-Box v${release_version} 已安全暂存: ${SINGBOX_BIN}"
}

_rollback_singbox_binary() {
    if [ "${SINGBOX_UPDATE_HAD_OLD:-false}" = "true" ] && [ -s "${SINGBOX_UPDATE_BACKUP:-}" ]; then
        mv -f "$SINGBOX_UPDATE_BACKUP" "$SINGBOX_BIN" && chmod 755 "$SINGBOX_BIN"
    elif [ "${SINGBOX_UPDATE_HAD_OLD:-false}" != "true" ]; then
        rm -f "$SINGBOX_BIN"
    fi
    SINGBOX_UPDATE_BACKUP=""
}

_commit_singbox_binary() {
    [ -n "${SINGBOX_UPDATE_BACKUP:-}" ] && rm -f "$SINGBOX_UPDATE_BACKUP"
    SINGBOX_UPDATE_BACKUP=""
}

# --- 服务与配置管理 ---

_create_systemd_service() {
    local mem_limit_mb gogc maxprocs maxprocs_line=""
    mem_limit_mb=$(_get_mem_limit)
    gogc=$(_get_gogc)
    maxprocs=$(_get_gomaxprocs)
    [ -n "$maxprocs" ] && maxprocs_line=$'\n'"Environment=\"GOMAXPROCS=${maxprocs}\""
    
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=sing-box service (low-mem zero-log)
Documentation=https://sing-box.sagernet.org
After=network.target nss-lookup.target

[Service]
Environment="GOMEMLIMIT=${mem_limit_mb}MiB"
Environment="GOGC=${gogc}"${maxprocs_line}
ExecStart=${SINGBOX_BIN} run -c ${CONFIG_FILE}
StandardOutput=null
StandardError=null
OOMScoreAdjust=500
Restart=on-failure
RestartSec=3s
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
}

_create_openrc_service() {
    local mem_limit_mb gogc maxprocs maxprocs_line=""
    mem_limit_mb=$(_get_mem_limit)
    gogc=$(_get_gogc)
    maxprocs=$(_get_gomaxprocs)
    [ -n "$maxprocs" ] && maxprocs_line=$'\n'"export GOMAXPROCS=\"${maxprocs}\""
    
    cat > "$SERVICE_FILE" <<EOF
#!/sbin/openrc-run

description="sing-box service (low-mem zero-log)"
export GOMEMLIMIT="${mem_limit_mb}MiB"
export GOGC="${gogc}"${maxprocs_line}
command="${SINGBOX_BIN}"
command_args="run -c ${CONFIG_FILE}"
# 使用 supervise-daemon 实现守护和重启
supervisor="supervise-daemon"
respawn_delay=3
respawn_max=0

pidfile="${PID_FILE}"
output_log="/dev/null"
error_log="/dev/null"

start_pre() {
    checkpath -d -m 0700 ${RUNTIME_DIR}
}

start_post() {
    # 提高 sing-box 的 OOM 优先级，内存顶满时优先重启 sing-box 而不卡死 sshd/容器
    local p=""
    [ -r "${PID_FILE}" ] && p=$(cat "${PID_FILE}" 2>/dev/null)
    [ -n "$p" ] && [ -w "/proc/${p}/oom_score_adj" ] && printf '500\n' > "/proc/${p}/oom_score_adj" 2>/dev/null || true
}

depend() {
    need net
    after firewall
}
EOF
    chmod +x "$SERVICE_FILE"
}

_create_service_files() {
    _info "正在创建 ${INIT_SYSTEM} 服务文件（低内存零日志模式）..."
    if [ "$INIT_SYSTEM" == "systemd" ]; then
        _create_systemd_service
        systemctl daemon-reload
        systemctl enable sing-box
    elif [ "$INIT_SYSTEM" == "openrc" ]; then
        _create_openrc_service
        rc-update add sing-box default
    elif [ "$INIT_SYSTEM" == "direct" ]; then
        _info "当前容器没有 systemd/openrc，将使用 direct 后台模式管理 sing-box（零日志）。"
        return 0
    fi
    _success "${INIT_SYSTEM} 服务创建并启用成功。"
}

# 若当前 init 应有服务定义但文件不存在，则创建并启用；已存在则保持不动。
_ensure_service_files() {
    [ -z "$INIT_SYSTEM" ] && _detect_init_system
    case "$INIT_SYSTEM" in
        systemd|openrc)
            if [ -z "$SERVICE_FILE" ]; then
                _detect_init_system
            fi
            if [ -z "$SERVICE_FILE" ]; then
                _error "无法确定服务文件路径，无法创建 ${INIT_SYSTEM} 服务。"
                return 1
            fi
            if [ ! -f "$SERVICE_FILE" ]; then
                _create_service_files || return 1
                if [ ! -f "$SERVICE_FILE" ]; then
                    _error "服务文件创建失败: ${SERVICE_FILE}"
                    return 1
                fi
            fi
            ;;
        direct)
            mkdir -p "$RUNTIME_DIR" 2>/dev/null || true
            ;;
    esac
    return 0
}

# 强制保证 sing-box config.json 禁用日志（零落盘）；返回 0 表示发生变更需重启，1 表示已符合
_ensure_zero_log_config() {
    [ -s "$CONFIG_FILE" ] || return 1
    if jq -e '(.log | type == "object") and (.log.disabled == true) and (has("log") and ((.log | keys) == ["disabled"]))' "$CONFIG_FILE" >/dev/null 2>&1; then
        return 1
    fi
    _atomic_modify_json "$CONFIG_FILE" '.log = {"disabled": true}' >/dev/null 2>&1 || return 1
    return 0
}

# 清理旧版脚本可能遗留的日志定时任务、运行日志和历史备份文件
_purge_legacy_logs() {
    local tag="# sing-box-log-cleanup"
    if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -Fq "$tag"; then
        crontab -l 2>/dev/null | grep -Fv "$tag" | crontab - 2>/dev/null || true
    fi
    rm -f /var/log/sing-box.log /var/log/singbox_argo.log /var/log/singbox_argo_*.log \
        /var/log/xray.log /tmp/singbox_argo_*.log \
        "${SINGBOX_DIR}/.last_log_cleanup" "${SINGBOX_DIR}/relay_operations.log" \
        "${CONFIG_FILE}.bak_legacy" "${CONFIG_FILE}".bak_dns_* 2>/dev/null || true
}

# 系统低空间/无日志优化菜单（可选，不会在未经确认时改动系统级日志或内核配置）
_system_lowmem_optimize_menu() {
    local journald_dropin_dir="/etc/systemd/journald.conf.d"
    local journald_dropin="${journald_dropin_dir}/99-singbox-nolog.conf"
    local sysctl_lowmem="/etc/sysctl.d/99-singbox-lowmem.conf"

    while true; do
        clear
        echo -e "${CYAN}"
        echo '  ╔═══════════════════════════════════════╗'
        echo '  ║       系统低空间 / 无日志优化         ║'
        echo '  ╚═══════════════════════════════════════╝'
        echo -e "${NC}"
        echo ""
        local disk_line mem_total_mb mem_used_mb varlog_size journal_usage="N/A" journal_mode="默认"
        local rsyslog_state="未安装" apt_daily_state="未安装" bbr_state="未知"
        disk_line=$(df -h / 2>/dev/null | awk 'NR==2 {printf "%s / %s (已用 %s，可用 %s)", $3, $2, $5, $4}')
        mem_total_mb=$(_get_total_mem_mb)
        mem_used_mb=$(_get_mem_used_mb)
        varlog_size=$(du -sh /var/log 2>/dev/null | awk '{print $1}')
        if [ "$INIT_SYSTEM" == "systemd" ] && command -v journalctl >/dev/null 2>&1; then
            journal_usage=$(journalctl --disk-usage 2>/dev/null | sed -nE 's/.*take up ([^.]+).*/\1/p' | head -n 1)
            [ -z "$journal_usage" ] && journal_usage="0B"
            [ -f "$journald_dropin" ] && journal_mode="${GREEN}已优化 (纯内存 <=4MB)${NC}" || journal_mode="${YELLOW}系统默认${NC}"
            if systemctl list-unit-files rsyslog.service 2>/dev/null | grep -q '^rsyslog\.service'; then
                if systemctl is-active --quiet rsyslog 2>/dev/null; then
                    rsyslog_state="${YELLOW}运行中 (会写 /var/log)${NC}"
                else
                    rsyslog_state="${GREEN}已停用${NC}"
                fi
            fi
            if systemctl list-unit-files apt-daily.timer 2>/dev/null | grep -q '^apt-daily\.timer'; then
                if systemctl is-enabled --quiet apt-daily.timer 2>/dev/null || systemctl is-enabled --quiet apt-daily-upgrade.timer 2>/dev/null; then
                    apt_daily_state="${YELLOW}已启用 (夜间可能 OOM/回涨缓存)${NC}"
                else
                    apt_daily_state="${GREEN}已停用${NC}"
                fi
            fi
        elif [ "$INIT_SYSTEM" == "openrc" ]; then
            journal_mode="OpenRC 环境"
            if [ -x /etc/init.d/syslog ] || [ -x /etc/init.d/rsyslog ]; then
                if rc-service syslog status >/dev/null 2>&1 || rc-service rsyslog status >/dev/null 2>&1; then
                    rsyslog_state="${YELLOW}运行中 (会写 /var/log)${NC}"
                else
                    rsyslog_state="${GREEN}已停用${NC}"
                fi
            fi
        else
            journal_mode="非 systemd 环境"
        fi

        local cur_cc=""
        [ -r /proc/sys/net/ipv4/tcp_congestion_control ] && cur_cc=$(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null)
        if _time_is_container; then
            bbr_state="容器环境 (${cur_cc:-宿主机管理})"
        elif [ -f "$sysctl_lowmem" ]; then
            bbr_state="${GREEN}已优化 (${cur_cc:-bbr} + 低内存 TCP 缓冲)${NC}"
        else
            bbr_state="${YELLOW}默认 (${cur_cc:-未知})${NC}"
        fi

        echo -e "  根分区空间:    ${CYAN}${disk_line:-未知}${NC}"
        echo -e "  当前内存:      ${CYAN}${mem_used_mb}MB / ${mem_total_mb}MB${NC}"
        echo -e "  /var/log 占用: ${YELLOW}${varlog_size:-未知}${NC}  |  journald 占用: ${YELLOW}${journal_usage}${NC}"
        echo -e "  journald:      ${journal_mode}  |  rsyslog: ${rsyslog_state}"
        echo -e "  apt-daily:     ${apt_daily_state}"
        echo -e "  网络/BBR:      ${bbr_state}"
        echo -e "  sing-box 日志: ${GREEN}已彻底禁用 (config disabled=true + /dev/null)${NC}"
        if [ -d /var/log ]; then
            local top_logs
            # 使用 du -k | sort -rn，100% 兼容精简 Alpine BusyBox（不依赖 sort -h）
            top_logs=$(find /var/log -type f -size +0c -exec du -k {} + 2>/dev/null | sort -rn | head -n 5 | awk '{if($1>=1024) printf "%.1fM\t%s\n",$1/1024,$2; else printf "%dK\t%s\n",$1,$2}')
            if [ -n "$top_logs" ]; then
                echo ""
                echo -e "  ${CYAN}【/var/log 占用 Top 5】${NC}"
                while IFS= read -r line; do
                    echo "    $line"
                done <<< "$top_logs"
            fi
        fi
        echo ""
        echo -e "    ${GREEN}[1]${NC} 限制 systemd-journald 为纯内存极小上限 (4MB) 并清空磁盘日志"
        echo -e "    ${GREEN}[2]${NC} 一键清理系统历史日志、包缓存 (可选移除 /var/log/btmp)"
        echo -e "    ${GREEN}[3]${NC} 停用 / 恢复 rsyslog 系统日志服务 (防 syslog/auth.log 爆盘)"
        echo -e "    ${GREEN}[4]${NC} 停用 / 恢复 apt-daily 后台自动更新 (防夜间 OOM 与缓存回涨)"
        echo -e "    ${GREEN}[5]${NC} 开启 / 恢复 BBR + 低内存 TCP 缓冲调优 (仅 KVM)"
        echo -e "    ${GREEN}[6]${NC} 恢复 systemd-journald 默认配置"
        echo -e "    ${YELLOW}[0]${NC} 返回主菜单"
        echo ""
        local opt confirm btmp_confirm
        read -r -p "  请选择 [0-6]: " opt
        case "$opt" in
            1)
                if [ "$INIT_SYSTEM" != "systemd" ]; then
                    _warn "当前系统不是 systemd (${INIT_SYSTEM})，无需配置 journald。"
                else
                    _warn "此操作会写入 ${journald_dropin}，将 journald 设为纯内存 Storage=volatile（上限 4MB）并删除 /var/log/journal 历史日志。"
                    read -r -p "  确认执行？(y/N): " confirm
                    if [[ "$confirm" =~ ^[Yy]$ ]]; then
                        mkdir -p "$journald_dropin_dir" || { _error "无法创建 ${journald_dropin_dir}"; continue; }
                        cat > "$journald_dropin" <<'EOF'
[Journal]
Storage=volatile
Compress=yes
RuntimeMaxUse=4M
RuntimeMaxFileSize=1M
SystemMaxUse=0
ForwardToSyslog=no
ForwardToWall=no
EOF
                        chmod 644 "$journald_dropin" 2>/dev/null || true
                        systemctl restart systemd-journald 2>/dev/null || true
                        rm -rf /var/log/journal/* 2>/dev/null || true
                        _success "systemd-journald 已切换为纯内存极小上限（<=4MB），不再向磁盘写日志。"
                    else
                        _info "已取消。"
                    fi
                fi
                ;;
            2)
                _warn "将清理：脚本残留日志、apt/yum/dnf 缓存、journald 历史日志，并截断 /var/log 下的常见大日志文件（不删除文件句柄）。"
                read -r -p "  确认清理？(y/N): " confirm
                if [[ "$confirm" =~ ^[Yy]$ ]]; then
                    local before_avail after_avail
                    before_avail=$(df -h / 2>/dev/null | awk 'NR==2 {print $4}')
                    _purge_legacy_logs
                    _cleanup_pkg_cache
                    if command -v journalctl >/dev/null 2>&1; then
                        journalctl --rotate >/dev/null 2>&1 || true
                        journalctl --vacuum-size=1M >/dev/null 2>&1 || true
                    fi
                    local lf
                    for lf in /var/log/syslog /var/log/messages /var/log/kern.log /var/log/auth.log \
                        /var/log/daemon.log /var/log/dpkg.log /var/log/apt/term.log /var/log/apt/history.log \
                        /var/log/btmp /var/log/wtmp /var/log/lastlog /var/log/*.log; do
                        [ -f "$lf" ] && [ ! -L "$lf" ] && : > "$lf" 2>/dev/null || true
                    done
                    rm -f /var/log/*.gz /var/log/*.1 /var/log/*.old /var/log/*.[0-9] 2>/dev/null || true
                    rm -rf /tmp/.singbox-* /var/tmp/.singbox-install.* 2>/dev/null || true
                    if [ -f /var/log/btmp ]; then
                        read -r -p "  是否删除 /var/log/btmp（SSH 爆破失败日志，删后 sshd 不再持续写盘）？(y/N): " btmp_confirm
                        if [[ "$btmp_confirm" =~ ^[Yy]$ ]]; then
                            rm -f /var/log/btmp 2>/dev/null || true
                            _info "已删除 /var/log/btmp。"
                        fi
                    fi
                    after_avail=$(df -h / 2>/dev/null | awk 'NR==2 {print $4}')
                    _success "清理完成！根分区可用空间: ${before_avail:-?} -> ${after_avail:-?}"
                else
                    _info "已取消。"
                fi
                ;;
            3)
                if [ "$INIT_SYSTEM" == "systemd" ]; then
                    if ! systemctl list-unit-files rsyslog.service 2>/dev/null | grep -q '^rsyslog\.service'; then
                        _info "系统未安装 rsyslog 服务，无需处理。"
                    elif systemctl is-active --quiet rsyslog 2>/dev/null; then
                        _warn "停用 rsyslog 后系统不再向 /var/log/syslog、auth.log 等文件写入磁盘日志。"
                        read -r -p "  确认停用并禁用 rsyslog 开机自启？(y/N): " confirm
                        if [[ "$confirm" =~ ^[Yy]$ ]]; then
                            systemctl disable --now rsyslog.service syslog.socket >/dev/null 2>&1 || systemctl disable --now rsyslog.service >/dev/null 2>&1 || true
                            _success "已停用 rsyslog 服务。"
                        else
                            _info "已取消。"
                        fi
                    else
                        read -r -p "  rsyslog 当前已停用，是否恢复启用？(y/N): " confirm
                        if [[ "$confirm" =~ ^[Yy]$ ]]; then
                            systemctl enable --now syslog.socket rsyslog.service >/dev/null 2>&1 || systemctl enable --now rsyslog.service >/dev/null 2>&1 || true
                            _success "已恢复启用 rsyslog 服务。"
                        else
                            _info "已取消。"
                        fi
                    fi
                elif [ "$INIT_SYSTEM" == "openrc" ]; then
                    local svc=""
                    [ -x /etc/init.d/rsyslog ] && svc="rsyslog"
                    [ -z "$svc" ] && [ -x /etc/init.d/syslog ] && svc="syslog"
                    if [ -z "$svc" ]; then
                        _info "系统未安装 syslog/rsyslog 服务，无需处理。"
                    elif rc-service "$svc" status >/dev/null 2>&1; then
                        read -r -p "  确认停用并禁用 ${svc} 开机自启？(y/N): " confirm
                        if [[ "$confirm" =~ ^[Yy]$ ]]; then
                            rc-service "$svc" stop >/dev/null 2>&1 || true
                            rc-update del "$svc" default >/dev/null 2>&1 || true
                            rc-update del "$svc" boot >/dev/null 2>&1 || true
                            _success "已停用 ${svc} 服务。"
                        fi
                    else
                        read -r -p "  ${svc} 当前已停用，是否恢复启用？(y/N): " confirm
                        if [[ "$confirm" =~ ^[Yy]$ ]]; then
                            rc-update add "$svc" default >/dev/null 2>&1 || true
                            rc-service "$svc" start >/dev/null 2>&1 || true
                            _success "已恢复启用 ${svc} 服务。"
                        fi
                    fi
                else
                    _info "当前为 ${INIT_SYSTEM} 环境，无需管理 rsyslog。"
                fi
                ;;
            4)
                if [ "$INIT_SYSTEM" != "systemd" ] || ! systemctl list-unit-files apt-daily.timer 2>/dev/null | grep -q '^apt-daily\.timer'; then
                    _info "当前系统未检测到 apt-daily.timer，无需处理。"
                elif systemctl is-enabled --quiet apt-daily.timer 2>/dev/null || systemctl is-enabled --quiet apt-daily-upgrade.timer 2>/dev/null; then
                    _warn "停用 apt-daily.timer 与 apt-daily-upgrade.timer 可避免 Debian/Ubuntu 夜间后台自动 apt update 造成小鸡 OOM 及 /var/lib/apt/lists 回涨 60~150MB（仍可随时手动 apt update）。"
                    read -r -p "  确认停用？(y/N): " confirm
                    if [[ "$confirm" =~ ^[Yy]$ ]]; then
                        systemctl disable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
                        _cleanup_pkg_cache
                        _success "已停用 apt-daily 后台定时器并清理 apt 缓存。"
                    else
                        _info "已取消。"
                    fi
                else
                    read -r -p "  apt-daily 定时器当前已停用，是否恢复启用？(y/N): " confirm
                    if [[ "$confirm" =~ ^[Yy]$ ]]; then
                        systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
                        _success "已恢复启用 apt-daily 定时器。"
                    else
                        _info "已取消。"
                    fi
                fi
                ;;
            5)
                if _time_is_container; then
                    _warn "检测到容器环境，内核网络参数由宿主机控制，已跳过 sysctl 修改。"
                elif [ -f "$sysctl_lowmem" ]; then
                    read -r -p "  当前已启用低内存 BBR/TCP 调优 (${sysctl_lowmem})，是否移除并恢复默认？(y/N): " confirm
                    if [[ "$confirm" =~ ^[Yy]$ ]]; then
                        rm -f "$sysctl_lowmem"
                        sysctl --system >/dev/null 2>&1 || true
                        _success "已移除 ${sysctl_lowmem}（完全恢复默认 TCP 缓冲需重启生效）。"
                    fi
                else
                    local rmem_max=4194304 wmem_max=4194304 tcp_rmem="4096 65536 4194304" tcp_wmem="4096 65536 4194304"
                    if [ "$mem_total_mb" -le 256 ]; then
                        rmem_max=2097152 wmem_max=2097152
                        tcp_rmem="4096 65536 2097152"
                        tcp_wmem="4096 65536 2097152"
                    fi
                    _warn "将写入 ${sysctl_lowmem}：开启 fq + bbr（若内核支持），并将单连接 TCP 读写缓冲上限控制在 $((rmem_max / 1024 / 1024))MB 以防小内存内核 OOM。"
                    read -r -p "  确认应用？(y/N): " confirm
                    if [[ "$confirm" =~ ^[Yy]$ ]]; then
                        mkdir -p /etc/sysctl.d 2>/dev/null || true
                        modprobe tcp_bbr >/dev/null 2>&1 || true
                        local bbr_lines=""
                        if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
                            bbr_lines=$'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n'
                        else
                            _warn "当前内核未提供 BBR 模块，仅应用低内存 TCP 缓冲调优。"
                        fi
                        cat > "$sysctl_lowmem" <<EOF
# singbox-lite low-memory network tuning
${bbr_lines}net.core.rmem_max = ${rmem_max}
net.core.wmem_max = ${wmem_max}
net.ipv4.tcp_rmem = ${tcp_rmem}
net.ipv4.tcp_wmem = ${tcp_wmem}
net.ipv4.tcp_fastopen = 3
EOF
                        chmod 644 "$sysctl_lowmem" 2>/dev/null || true
                        if command -v sysctl >/dev/null 2>&1; then
                            sysctl -p "$sysctl_lowmem" >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
                        elif [ -x /lib/systemd/systemd-sysctl ]; then
                            /lib/systemd/systemd-sysctl "$sysctl_lowmem" >/dev/null 2>&1 || true
                        elif [ -x /usr/lib/systemd/systemd-sysctl ]; then
                            /usr/lib/systemd/systemd-sysctl "$sysctl_lowmem" >/dev/null 2>&1 || true
                        else
                            local sk sv
                            while IFS='=' read -r sk sv; do
                                sk=$(printf '%s' "$sk" | xargs)
                                sv=$(printf '%s' "$sv" | xargs)
                                [ -n "$sk" ] && [[ "$sk" != \#* ]] && [ -n "$sv" ] || continue
                                [ -w "/proc/sys/${sk//./\/}" ] && printf '%s\n' "$sv" > "/proc/sys/${sk//./\/}" 2>/dev/null || true
                            done < "$sysctl_lowmem"
                        fi
                        _success "网络与低内存 TCP 缓冲调优已生效（当前拥塞控制: $(cat /proc/sys/net/ipv4/tcp_congestion_control 2>/dev/null || echo 未知)）。"
                    else
                        _info "已取消。"
                    fi
                fi
                ;;
            6)
                if [ -f "$journald_dropin" ]; then
                    rm -f "$journald_dropin"
                    systemctl restart systemd-journald 2>/dev/null || true
                    _success "已删除 ${journald_dropin} 并恢复 systemd-journald 默认配置。"
                else
                    _info "未检测到自定义 journald 限制文件，当前已是默认配置。"
                fi
                ;;
            0) return 0 ;;
            *) _error "无效选项。" ;;
        esac
        echo ""
        _read_continue_key "按回车继续..."
    done
}

_remove_scheduled_restart_components() {
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        systemctl disable --now sing-box-restart.timer >/dev/null 2>&1 || true
    fi
    if command -v rc-service >/dev/null 2>&1; then
        rc-service sing-box-timer stop >/dev/null 2>&1 || true
    fi
    if command -v rc-update >/dev/null 2>&1; then
        rc-update del sing-box-timer default >/dev/null 2>&1 || true
    fi

    rm -f /etc/systemd/system/sing-box-restart.timer \
        /etc/systemd/system/sing-box-restart.service \
        /etc/init.d/sing-box-timer /usr/local/bin/sb-timer.sh

    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl reset-failed sing-box-restart.service sing-box-restart.timer >/dev/null 2>&1 || true
    fi
}

_uninstall() {
    _warning "！！！警告！！！"
    _warning "本操作将停止并禁用 sing-box 服务，"
    _warning "删除所有相关文件 (包括二进制、别名及配置文件)。"
    
    echo ""
    echo "即将删除以下内容："
    echo -e "  ${RED}-${NC} 配置目录: ${SINGBOX_DIR}"
    echo -e "  ${RED}-${NC} sing-box 二进制: ${SINGBOX_BIN}"
    echo -e "  ${RED}-${NC} 系统别名: /usr/local/bin/sb"
    echo -e "  ${RED}-${NC} 管理脚本: ${SELF_SCRIPT_PATH}"
    echo ""
    
    read -p "$(echo -e ${YELLOW}"确定要执行卸载吗? (y/N): "${NC})" confirm_main
    [[ "$confirm_main" != "y" && "$confirm_main" != "Y" ]] && _info "卸载已取消。" && return

    # 1. 停止主服务，并清理服务定义与定时重启组件。
    _manage_service "stop" >/dev/null 2>&1 || true
    _remove_scheduled_restart_components
    if [ "$INIT_SYSTEM" == "systemd" ]; then
        systemctl disable --now sing-box >/dev/null 2>&1 || true
    elif [ "$INIT_SYSTEM" == "openrc" ]; then
        rc-service sing-box stop >/dev/null 2>&1 || true
        rc-update del sing-box default >/dev/null 2>&1 || true
    fi
    rm -f /etc/systemd/system/sing-box.service /etc/init.d/sing-box "$PID_FILE"
    if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl reset-failed sing-box.service >/dev/null 2>&1 || true
    fi

    # 2. 清理历史日志残留与 nftables 规则。
    _info "正在清理运行规则与配置文件..."
    _purge_legacy_logs
    _remove_nftables_rules

    rm -rf "${SINGBOX_DIR}"
    rm -f "/usr/local/bin/sb" "/usr/local/bin/biao-box"
    rm -f "${SINGBOX_BIN}"
    rmdir "$RUNTIME_DIR" >/dev/null 2>&1 || true

    _success "清理完成。脚本已自毁。再见！"
    [ -f "${SELF_SCRIPT_PATH}" ] && rm -f "${SELF_SCRIPT_PATH}"
    exit 0
}

_initialize_config_files() {
    mkdir -p "${SINGBOX_DIR}"
    if [ ! -s "$CONFIG_FILE" ]; then
        # 初始化低内存零日志基础配置
        cat > "$CONFIG_FILE" << 'EOF'
{
  "log": {
    "disabled": true
  },
  "ntp": {
    "enabled": true,
    "server": "time.apple.com",
    "server_port": 123,
    "interval": "30m",
    "write_to_system": false,
    "connect_timeout": "3s"
  },
  "dns": {
    "servers": [
      {
        "type": "local",
        "tag": "dns-local",
        "prefer_go": true
      }
    ],
    "final": "dns-local",
    "strategy": "prefer_ipv4"
  },
  "inbounds": [],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ],
  "route": {
    "rules": [],
    "final": "direct",
    "default_domain_resolver": {
      "server": "dns-local",
      "strategy": "prefer_ipv4"
    }
  }
}
EOF
    fi
    [ -s "$METADATA_FILE" ] || echo "{}" > "$METADATA_FILE"
    if [ ! -s "$CLASH_JSON_FILE" ]; then
        # 兼容从旧版（带 yq）平滑迁移已有 clash.yaml
        if [ -s "$CLASH_YAML_FILE" ] && [ -x "/usr/local/bin/yq" ] \
            && /usr/local/bin/yq eval -o=json '.' "$CLASH_YAML_FILE" > "${CLASH_JSON_FILE}.mig" 2>/dev/null \
            && jq empty "${CLASH_JSON_FILE}.mig" >/dev/null 2>&1; then
            chmod 600 "${CLASH_JSON_FILE}.mig" 2>/dev/null || true
            mv -f "${CLASH_JSON_FILE}.mig" "$CLASH_JSON_FILE"
            _info "已将旧版 clash.yaml 迁移为纯 jq 管理格式。"
        else
            rm -f "${CLASH_JSON_FILE}.mig" 2>/dev/null || true
            _info "正在创建全新的 Clash/Mihomo 配置文件..."
            cat > "$CLASH_JSON_FILE" << 'EOF'
{
  "port": 7890,
  "socks-port": 7891,
  "mixed-port": 7892,
  "allow-lan": false,
  "bind-address": "*",
  "mode": "rule",
  "log-level": "warning",
  "ipv6": true,
  "find-process-mode": "strict",
  "external-controller": "127.0.0.1:9090",
  "profile": {
    "store-selected": true,
    "store-fake-ip": true
  },
  "unified-delay": true,
  "tcp-concurrent": true,
  "ntp": {
    "enable": true,
    "write-to-system": false,
    "server": "ntp.aliyun.com",
    "port": 123,
    "interval": 30
  },
  "dns": {
    "enable": true,
    "respect-rules": true,
    "use-system-hosts": true,
    "prefer-h3": false,
    "listen": "0.0.0.0:1053",
    "ipv6": true,
    "enhanced-mode": "fake-ip",
    "fake-ip-range": "198.18.0.1/16",
    "use-hosts": true,
    "fake-ip-filter": [
      "+.lan",
      "+.local",
      "localhost.ptlogin2.qq.com",
      "+.msftconnecttest.com",
      "+.msftncsi.com"
    ],
    "nameserver": [
      "1.1.1.1",
      "8.8.8.8",
      "https://1.1.1.1/dns-query",
      "https://dns.quad9.net/dns-query"
    ],
    "default-nameserver": [
      "1.1.1.1",
      "8.8.8.8"
    ],
    "proxy-server-nameserver": [
      "223.5.5.5",
      "119.29.29.29"
    ],
    "fallback": [
      "https://1.0.0.1/dns-query",
      "https://9.9.9.10/dns-query"
    ],
    "fallback-filter": {
      "geoip": true,
      "geoip-code": "CN",
      "ipcidr": [
        "240.0.0.0/4"
      ]
    }
  },
  "tun": {
    "enable": true,
    "stack": "system",
    "auto-route": true,
    "auto-detect-interface": true,
    "strict-route": false,
    "dns-hijack": [
      "any:53"
    ],
    "device": "Mihomo",
    "endpoint-independent-nat": true
  },
  "proxies": [],
  "proxy-groups": [
    {
      "name": "节点选择",
      "type": "select",
      "proxies": []
    }
  ],
  "rules": [
    "GEOIP,PRIVATE,DIRECT,no-resolve",
    "GEOIP,CN,DIRECT",
    "MATCH,节点选择"
  ]
}
EOF
            chmod 600 "$CLASH_JSON_FILE" 2>/dev/null || true
        fi
    fi
    if [ ! -s "$CLASH_YAML_FILE" ]; then
        _render_clash_yaml_locked || return 1
    fi
}

_cleanup_legacy_config() {
    local needs_restart=false
    
    if jq -e '.outbounds[] | select(.tag | startswith("relay-out-"))' "$CONFIG_FILE" >/dev/null 2>&1; then
        _warn "检测到旧版中转残留配置，正在清理..."
        _atomic_modify_json "$CONFIG_FILE" '
            .outbounds = ((.outbounds // []) | map(select(((.tag // "") | startswith("relay-out-")) | not)))
            | .route = (.route // {"rules":[]})
            | .route.rules = ((.route.rules // []) | map(select(((.outbound // "") | startswith("relay-out-")) | not)))
            | if any(.outbounds[]?; .tag == "direct") then . else .outbounds = [{"type":"direct","tag":"direct"}] + .outbounds end
        ' || return 1
        _success "旧版中转残留已清理。"
        needs_restart=true
    fi
    
    if ! jq -e '.route.final == "direct"' "$CONFIG_FILE" >/dev/null 2>&1; then
        _warn "检测到 route.final 未设置或不正确，正在修复..."
        _atomic_modify_json "$CONFIG_FILE" 'if .route then .route.final = "direct" else .route = {"rules":[],"final":"direct"} end' || return 1
        _success "route.final 已设置为 direct。"
        needs_restart=true
    fi
    
    if [ "$needs_restart" = true ]; then
        return 0
    fi
    return 1
}

_check_and_fix_dns() {
    # 热修复：1.补充缺失的 DNS 模块，2.将容易引起出站路由绑定死循环（连接被秒重置）的 auto_detect_interface 清除
    # 3. 为未设置策略的旧配置补充 prefer_ipv4，4.让 local DNS 避开 Linux 上可能阻塞的 systemd-resolved D-Bus 路径
    # 保留用户在 DNS 菜单中明确选择的地址和解析策略。
    if [ ! -f "$CONFIG_FILE" ]; then return; fi
    
    local has_dns legacy_dns has_auto_detect dns_strategy has_default_resolver local_dns_needs_prefer_go
    has_dns=$(jq 'has("dns")' "$CONFIG_FILE" 2>/dev/null)
    legacy_dns=$(jq 'any(.dns.servers[]?; has("address") or ((.type // "") == "")) or any(.dns.rules[]?; has("outbound"))' "$CONFIG_FILE" 2>/dev/null)
    has_auto_detect=$(jq 'try .route.auto_detect_interface catch false' "$CONFIG_FILE" 2>/dev/null)
    dns_strategy=$(jq -r '.dns.strategy // ""' "$CONFIG_FILE" 2>/dev/null)
    has_default_resolver=$(jq '(.route.default_domain_resolver // null) != null' "$CONFIG_FILE" 2>/dev/null)
    local_dns_needs_prefer_go=$(jq 'any(.dns.servers[]?; ((.type // "") == "local") and ((.prefer_go // false) != true))' "$CONFIG_FILE" 2>/dev/null)
    local needs_restart=false
    
    if [ "$has_dns" == "false" ] || [ "$legacy_dns" == "true" ] || [ "$has_auto_detect" == "true" ] || [ -z "$dns_strategy" ] || [ "$has_default_resolver" != "true" ] || [ "$local_dns_needs_prefer_go" == "true" ]; then
        _warn "检测到 DNS/路由配置需要兼容性修复，正在自动处理..."
        
        local backup_file
        backup_file=$(mktemp "${CONFIG_FILE}.dnsfix.backup.XXXXXX") || return 1
        cp -p "$CONFIG_FILE" "$backup_file" || { rm -f "$backup_file"; return 1; }
        local legacy_address="local" new_dns replace_dns="false"
        if [ "$legacy_dns" = "true" ]; then
            legacy_address=$(jq -r '.dns.servers[0].address // "local"' "$CONFIG_FILE" 2>/dev/null)
            replace_dns="true"
        elif [ "$has_dns" = "false" ]; then
            replace_dns="true"
        fi
        case "$dns_strategy" in prefer_ipv4|prefer_ipv6|ipv4_only|ipv6_only) ;; *) dns_strategy="prefer_ipv4" ;; esac
        new_dns=$(_build_dns_config_json "$legacy_address" "$dns_strategy") || {
            _error "无法迁移旧 DNS 地址：${legacy_address}"
            rm -f "$backup_file"
            return 1
        }
        if _atomic_modify_json "$CONFIG_FILE" '
            if $replace_dns then .dns = $dns else . end
            | .dns.servers |= map(if ((.type // "") == "local") then . + {prefer_go:true} else . end)
            | .route = (.route // {"rules":[]})
            | .route.default_domain_resolver = {"server":"dns-local","strategy":$strategy}
            | del(.route.auto_detect_interface)
        ' --argjson replace_dns "$replace_dns" --argjson dns "$new_dns" --arg strategy "$dns_strategy"; then
            local check_result
            if ! check_result=$(_check_combined_config_files "$SINGBOX_BIN" "$CONFIG_FILE" 2>&1); then
                _error "DNS 热修复未通过配置校验，已回滚："
                echo "$check_result"
                mv -f "$backup_file" "$CONFIG_FILE"
                return 1
            fi
            rm -f "$backup_file"
            _success "DNS 与路由参数热修复完成！"
            needs_restart=true
        else
            _error "高级修复应用失败，已恢复原配置。"
            mv -f "$backup_file" "$CONFIG_FILE"
        fi
    fi

    if [ -s "$CLASH_JSON_FILE" ]; then
        local clash_ipv6 clash_dns_ipv6
        clash_ipv6=$(jq -r '.ipv6 // false' "$CLASH_JSON_FILE" 2>/dev/null)
        clash_dns_ipv6=$(jq -r '.dns.ipv6 // false' "$CLASH_JSON_FILE" 2>/dev/null)
        if [ "$clash_ipv6" != "true" ] || [ "$clash_dns_ipv6" != "true" ]; then
            if _atomic_modify_yaml "$CLASH_YAML_FILE" '.ipv6 = true | .dns.ipv6 = true' >/dev/null 2>&1; then
                _success "已开启 clash.yaml 的 IPv6 与 DNS IPv6 支持。"
            else
                _warn "clash.yaml IPv6 自动修复失败，请手动检查配置。"
            fi
        fi
    fi
    
    if [ "$needs_restart" == "true" ]; then
        return 0
    fi
    return 1
}

_generate_self_signed_cert() {
    local domain="$1"
    local cert_path="$2"
    local key_path="$3"

    _info "正在为 ${domain} 生成支持 SAN 的高级自签名证书..."
    
    # 创建临时配置文件用于生成 SAN
    local openssl_config=$(mktemp)
    cat > "$openssl_config" <<EOF
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_req
prompt = no
[req_distinguished_name]
CN = ${domain}
[v3_req]
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = @alt_names
[alt_names]
DNS.1 = ${domain}
DNS.2 = *.${domain}
EOF

    # 使用 RSA 2048 生成证书 (CF 回源兼容性更佳)
    openssl req -x509 -newkey rsa:2048 -sha256 -nodes -days 3650 \
        -keyout "$key_path" -out "$cert_path" \
        -config "$openssl_config" >/dev/null 2>&1
    
    local status=$?
    rm -f "$openssl_config"

    if [ $status -ne 0 ]; then
        _error "为 ${domain} 生成证书失败！"
        rm -f "$cert_path" "$key_path"
        return 1
    fi
    _success "证书 ${cert_path} (含 SAN) 已成功生成。"
    return 0
}

# 注意: _atomic_modify_json, _atomic_modify_yaml, _get_proxy_field, _add_node_to_yaml, _remove_node_from_yaml
# 均在上方统一定义，此处不再重复定义以避免不一致

# 显示节点分享链接（在添加节点后调用）
# 参数: $1=协议类型, $2=节点名称, $3=服务器IP(用于链接), $4=端口, $5=节点TAG, 其他参数根据协议不同
_show_node_link() {
    local type="$1"
    local name="$2"
    local link_ip="$3"
    local port="$4"
    local tag="$5"
    local metadata_ip="$link_ip"
    metadata_ip="${metadata_ip#[}"
    metadata_ip="${metadata_ip%]}"
    # [关键修复] 处理 IPv6 括号包裹逻辑
    if [[ "$link_ip" == *":"* ]] && [[ "$link_ip" != "["* ]]; then
        link_ip="[${link_ip}]"
    fi

    shift 5
    
    local url=""
    
    case "$type" in
        "vless-reality")
            # 参数: uuid, sni, public_key, short_id, flow
            local uuid="$1" pk="$3" sid="$4" flow="${5:-xtls-rprx-vision}"
            # 对 SNI 执行终极保底与净化
            local sni=$(echo "$2" | xargs)
            [[ -z "$sni" ]] && sni="$DEFAULT_SNI"
            
            url="vless://${uuid}@${link_ip}:${port}?security=reality&encryption=none&pbk=$(_url_encode "${pk}")&fp=chrome&type=tcp&flow=${flow}&sni=${sni}&sid=${sid}&support-x25519mlkem768=true#$(_url_encode "$name")"
            ;;
        "vless-xhttp-reality")
            # 参数: uuid, sni, public_key, short_id, path
            local uuid="$1" pk="$3" sid="$4" xhttp_path="${5:-/}"
            local sni=$(echo "$2" | xargs)
            [[ -z "$sni" ]] && sni="$DEFAULT_SNI"
            url="vless://${uuid}@${link_ip}:${port}?security=reality&encryption=none&pbk=$(_url_encode "${pk}")&fp=chrome&type=xhttp&mode=stream-one&path=$(_url_encode "$xhttp_path")&sni=$(_url_encode "$sni")&sid=${sid}&support-x25519mlkem768=true#$(_url_encode "$name")"
            ;;
        "vless-xhttp-tls")
            # 参数: uuid, sni, xhttp_path, skip_verify, cert_path
            local uuid="$1" sni="${2:-$DEFAULT_SNI}" xhttp_path="${3:-/}" skip_verify="$4" cert_path="$5"
            local insecure_param=$(_tls_insecure_params "$skip_verify" "$cert_path")
            url="vless://${uuid}@${link_ip}:${port}?security=tls&encryption=none&type=xhttp&mode=stream-one&path=$(_url_encode "$xhttp_path")&host=$(_url_encode "$sni")&sni=$(_url_encode "$sni")&fp=chrome&alpn=h2${insecure_param}#$(_url_encode "$name")"
            ;;
        "vless-ws-tls")
            # 参数: uuid, sni, ws_path, skip_verify
            local uuid="$1" sni="${2:-$DEFAULT_SNI}" ws_path="$3" skip_verify="$4" cert_path="$5"
            local insecure_param=$(_tls_insecure_params "$skip_verify" "$cert_path")
            url="vless://${uuid}@${link_ip}:${port}?security=tls&encryption=none&type=ws&host=${sni}&path=$(_url_encode "$ws_path")&sni=${sni}${insecure_param}#$(_url_encode "$name")"
            ;;
        "vless-grpc-tls")
            # 参数: uuid, sni, service_name, skip_verify, cert_path
            local uuid="$1" sni="${2:-$DEFAULT_SNI}" service_name="$3" skip_verify="$4" cert_path="$5"
            local insecure_param=$(_tls_insecure_params "$skip_verify" "$cert_path")
            url="vless://${uuid}@${link_ip}:${port}?security=tls&encryption=none&type=grpc&serviceName=$(_url_encode "$service_name")&authority=${sni}&sni=${sni}${insecure_param}#$(_url_encode "$name")"
            ;;
        "trojan-ws-tls")
            # 参数: password, sni, ws_path, skip_verify
            local password="$1" sni="${2:-$DEFAULT_SNI}" ws_path="$3" skip_verify="$4" cert_path="$5"
            local insecure_param=$(_tls_insecure_params "$skip_verify" "$cert_path")
            url="trojan://${password}@${link_ip}:${port}?security=tls&type=ws&host=${sni}&path=$(_url_encode "$ws_path")&sni=${sni}${insecure_param}#$(_url_encode "$name")"
            ;;
        "hysteria2")
            # 参数: password, sni, obfs_password(可选), port_hopping(可选)
            local password="$1" sni="${2:-$DEFAULT_SNI}" obfs_password="$3" port_hopping="$4"
            local obfs_param=""; [[ -n "$obfs_password" ]] && obfs_param="&obfs=salamander&obfs-password=$(_url_encode "${obfs_password}")"
            local hop_param=""; [[ -n "$port_hopping" ]] && hop_param="&mport=${port_hopping}&ports=${port_hopping}"
            local cert_path="${SINGBOX_DIR}/${tag}.pem"
            local pin_param=""
            local cert_pcs=$(_cert_sha256_hex "$cert_path")
            [ -n "$cert_pcs" ] && pin_param="&pinSHA256=${cert_pcs}"
            url="hysteria2://${password}@${link_ip}:${port}?sni=${sni}&insecure=1${obfs_param}${hop_param}${pin_param}#$(_url_encode "$name")"
            ;;
        "tuic")
            # 参数: uuid, password, sni
            local uuid="$1" password="$2" sni="${3:-$DEFAULT_SNI}"
            url="tuic://${uuid}:${password}@${link_ip}:${port}?sni=${sni}&alpn=h3&congestion_control=bbr&udp_relay_mode=native&allow_insecure=1#$(_url_encode "$name")"
            ;;
        "anytls")
            # v2rayN 使用 sing-box 运行 AnyTLS；其 sing-box 出站不会应用链接中的 pcs。
            # 自签证书必须显式传递 insecure=1，与 clash.yaml 的 skip-cert-verify 一致。
            local password="$1" sni="${2:-$DEFAULT_SNI}" skip_verify="$3"
            local insecure_param=""
            [ "$skip_verify" = "true" ] && insecure_param="&insecure=1"
            url="anytls://${password}@${link_ip}:${port}?security=tls&sni=${sni}${insecure_param}&type=tcp#$(_url_encode "$name")"
            ;;
        "shadowsocks")
            # 参数: method, password
            local method="$1" password="$2"
            local userinfo=$(printf '%s' "${method}:${password}" | base64 | tr -d '\n\r ' | tr '+/' '-_' | tr -d '=')
            url="ss://${userinfo}@${link_ip}:${port}#$(_url_encode "$name")"
            ;;
        "shadowsocks-shadowtls")
            # 参数: method, pw, spw, sni
            local method="$1" pw="$2" spw="$3" sni="$4"
            url=""
            echo -e "${YELLOW}====== [客户端配置参考片段 (Clash Meta / Mihomo)] ======${NC}"
            echo -e "  - name: \"${name}\""
            echo -e "    type: ss"
            echo -e "    server: ${link_ip}"
            echo -e "    port: ${port}"
            echo -e "    cipher: ${method}"
            echo -e "    password: ${pw}"
            echo -e "    plugin: shadow-tls"
            echo -e "    plugin-opts:"
            echo -e "      host: ${sni}"
            echo -e "      password: ${spw}"
            echo -e "      version: 3"
            echo -e "${YELLOW}========================================================${NC}"
            echo -e "${CYAN}[提示] ShadowTLS 需要特定的客户端配置。${NC}"
            echo -e "${CYAN}您也可以直接打开本机位于 ${YELLOW}/usr/local/etc/sing-box/clash.yaml${CYAN} 的配置文件，${NC}"
            echo -e "${CYAN}找到对应节点的 YAML 代码块，并复制到您的客户端中使用！${NC}"
            ;;
    esac
    
    if [ -n "$url" ]; then
        echo ""
        local clean_url=$(echo "$url" | sed 's/&insecure=1//g' | sed 's/&pcs=[a-fA-F0-9]*//g')
        if [ "$clean_url" != "$url" ] && [[ "$type" != "anytls" ]] && [[ "$type" != "hysteria2" ]] && [[ "$type" != "tuic" ]] && [[ "$type" != "vless-reality" ]] && [[ "$type" != "vless-xhttp-reality" ]]; then
            echo -e "${YELLOW}═══════════════ 🔗 直连分享链接 (含防劫持指纹) ═══════════════${NC}"
            echo -e "${CYAN}${url}${NC}"
            echo -e "${YELLOW}══════════════════════════════════════════════════════════════${NC}"
            echo ""
            echo -e "${YELLOW}═════════════ 🔗 CF优选专用链接 (纯净版，无指纹冲突) ═════════════${NC}"
            echo -e "${CYAN}${clean_url}${NC}"
            echo -e "${YELLOW}══════════════════════════════════════════════════════════════${NC}"
            echo -e "${CYAN}[提示] 如果您套用了 Cloudflare，请导入 ${YELLOW}CF优选专用链接${CYAN} 以避免握手失败！${NC}"
        else
            echo -e "${YELLOW}═══════════════════ 分享链接 ═══════════════════${NC}"
            echo -e "${CYAN}${url}${NC}"
            echo -e "${YELLOW}═════════════════════════════════════════════════${NC}"
        fi
        
        # [持久化] 将生成的链接存入元数据，防止查看时由于动态提取导致的 SNI 丢失
        if [ -n "$tag" ] && [ "$tag" != "null" ]; then
            _atomic_modify_json "$METADATA_FILE" '
                . + {($tag): ((.[$tag] // {}) + {
                    share_link:$url,
                    name:$name,
                    owner:"singbox-main",
                    variant:$variant,
                    clientServer:$server
                } | if has("yaml") then . else .yaml = true end)}
            ' --arg tag "$tag" --arg url "$url" --arg name "$name" --arg variant "$type" --arg server "$metadata_ip" || return 1
        fi
    fi
    # ShadowTLS 等无单行分享链接协议同样保存规范化元数据，
    # 使“修改节点”不需要从 YAML 或备注名称猜测连接地址和具体变种。
    if [ -n "$tag" ] && [ "$tag" != "null" ]; then
        _atomic_modify_json "$METADATA_FILE" '
            . + {($tag): ((.[$tag] // {}) + {
                name:$name,
                owner:"singbox-main",
                variant:$variant,
                clientServer:$server
            } | if has("yaml") then . else .yaml = true end)}
        ' --arg tag "$tag" --arg name "$name" --arg variant "$type" --arg server "$metadata_ip" || return 1
    fi
    return 0
}

_show_cdn_guidance() {
    local domain="$1"
    local port="$2"
    echo ""
    echo -e "${YELLOW}══════════════════ 🔧 如何开启 Cloudflare CDN 优选 ══════════════════${NC}"
    _info "如果您希望开启 CDN 并在之后使用优选域名/IP，请按照以下步骤配置："
    _info "1. ${CYAN}【CF 后台】${NC}将该域名的解析记录开启小黄云 (${ORANGE}Proxied${NC})。"
    _info "2. ${CYAN}【CF 后台】${NC}在 [SSL/TLS] 菜单中，将加密模式设为: ${GREEN}Full (完全)${NC}。"
    if [ "$port" != "443" ]; then
        _warn "3. 您的服务器监听的是 ${port} 端口。请在 [Rules] -> [Origin Rules] 中配置："
        _warn "   - 主机名 包含 \"${domain}\" -> 重写到端口: ${port}"
    else
        _info "3. 您的服务器已监听 443 端口，无需设置 Origin Rules。"
    fi
    _info "4. ${CYAN}【客户端】${NC}修改配置：地址改为优选域名/IP，端口改为 ${GREEN}443${NC}。"
    _info "   (注：Host/SNI 必须保持为您的域名 ${domain})"
    echo -e "${YELLOW}══════════════════════════════════════════════════════════════════════${NC}"
}

_show_grpc_cdn_guidance() {
    local domain="$1"
    local port="$2"
    echo ""
    echo -e "${YELLOW}══════════════════ 🔧 VLESS gRPC + Cloudflare 配置提示 ══════════════════${NC}"
    _info "1. ${CYAN}【CF 后台】${NC}将该域名的解析记录开启小黄云 (${ORANGE}Proxied${NC})。"
    _info "2. ${CYAN}【CF 后台】${NC}在 [SSL/TLS] 菜单中，将加密模式设为: ${GREEN}Full (完全)${NC}。"
    _info "3. ${CYAN}【CF 后台】${NC}在 [Network] 菜单中确认 gRPC 已开启。"
    if [ "$port" != "443" ]; then
        _warn "4. 您的服务器监听的是 ${port} 端口。请在 [Rules] -> [Origin Rules] 中配置："
        _warn "   - 主机名 包含 \"${domain}\" -> 重写到端口: ${port}"
    else
        _info "4. 您的服务器已监听 443 端口，无需设置 Origin Rules。"
    fi
    _info "5. ${CYAN}【客户端】${NC}地址可改为优选域名/IP，端口改为 ${GREEN}443${NC}。"
    _info "   (注：SNI 必须保持为您的域名 ${domain}，gRPC serviceName 必须保持一致)"
    echo -e "${YELLOW}══════════════════════════════════════════════════════════════════════${NC}"
}


_add_vless_ws_tls() {
    local camouflage_domain=""
    local port=""
    local client_server_addr="${server_ip}"

    if [ "$BATCH_MODE" = "true" ]; then
        [[ -n "$BATCH_IP" ]] && client_server_addr="$BATCH_IP"
        port="$BATCH_PORT"
        camouflage_domain="${BATCH_WS_TLS_DOMAIN:-$BATCH_SNI}"
    else
        _info "--- VLESS (WebSocket+TLS) 设置向导 ---"
        _info "请输入客户端用于“连接”的地址:"
        _info "  - (推荐) 直接回车, 使用VPS的公网 IP: ${server_ip}"
        _info "  - (其他) 您也可以手动输入一个IP或域名"
        read -p "请输入连接地址 (默认: ${server_ip}): " connection_address
        client_server_addr=${connection_address:-$server_ip}
        
        # IPv6 处理
        if [[ "$client_server_addr" == *":"* ]] && [[ "$client_server_addr" != "["* ]]; then
             client_server_addr="[${client_server_addr}]"
        fi

        _info "请输入您的“伪装域名”，这个域名必须是您证书对应的域名。"
        _info " (例如: xxx.741865.xyz)"
        read -p "请输入伪装域名: " camouflage_domain
        [[ -z "$camouflage_domain" ]] && _error "伪装域名不能为空" && return 1

        while true; do
            read -p "请输入监听端口 (直连模式下首推 443 端口): " port
            [[ -z "$port" ]] && _error "端口不能为空" && continue
            _check_port_conflict "$port" "tcp" && continue
            break
        done
    fi

    # 客户端连接端口默认与监听端口一致 (直连模式)
    local client_port="$port"

    # --- 步骤 4: 路径 ---
    local ws_path=""
    if [ "$BATCH_MODE" = "true" ]; then
        ws_path="/"$(${SINGBOX_BIN} generate rand --hex 8)
    else
        read -p "请输入 WebSocket 路径 (回车则随机生成): " input_ws_path
        if [ -z "$input_ws_path" ]; then
            ws_path="/"$(${SINGBOX_BIN} generate rand --hex 8)
            _info "已为您生成随机 WebSocket 路径: ${ws_path}"
        else
            ws_path="$input_ws_path"
            [[ ! "$ws_path" == /* ]] && ws_path="/${ws_path}"
        fi
    fi

    # 提前定义 tag，用于证书文件命名
    local tag="vless-ws-in-${port}"
    local cert_path=""
    local key_path=""
    local skip_verify=false

    # --- 步骤 5: 证书选择 ---
    local cert_choice="1"
    if [ "$BATCH_MODE" = "true" ]; then
        cert_choice="1"
    else
        echo ""
        echo "请选择证书类型:"
        echo "  1) 自动生成自签名证书 (适合CF回源/直连跳过验证)"
        echo "  2) 手动上传证书文件 (acme.sh签发/Cloudflare源证书等)"
        read -p "请选择 [1-2] (默认: 1): " cert_choice
        cert_choice=${cert_choice:-1}
    fi

    if [ "$cert_choice" == "1" ]; then
        # 自签名证书
        cert_path="${SINGBOX_DIR}/${tag}.pem"
        key_path="${SINGBOX_DIR}/${tag}.key"
        _generate_self_signed_cert "$camouflage_domain" "$cert_path" "$key_path" || return 1
        skip_verify=true
        _info "已生成自签名证书，客户端将跳过证书验证。"
    else
        # 手动上传证书
        _info "请输入 ${camouflage_domain} 对应的证书文件路径。"
        _info "  - (推荐) 使用 acme.sh 签发的 fullchain.pem"
        _info "  - (或)   使用 Cloudflare 源服务器证书"
        read -p "请输入证书文件 .pem/.crt 的完整路径: " cert_path
        [[ ! -f "$cert_path" ]] && _error "证书文件不存在: ${cert_path}" && return 1

        read -p "请输入私钥文件 .key 的完整路径: " key_path
        [[ ! -f "$key_path" ]] && _error "私钥文件不存在: ${key_path}" && return 1
        
        # 询问是否跳过验证
        read -p "$(echo -e ${YELLOW}"您是否正在使用 Cloudflare 源服务器证书 (或自签名证书)? (y/N): "${NC})" use_origin_cert
        if [[ "$use_origin_cert" == "y" || "$use_origin_cert" == "Y" ]]; then
            skip_verify=true
            _warning "已启用 'skip-cert-verify: true'。这将跳过证书验证。"
        fi
    fi
    
    # [!] 自定义名称
    local name=""
    if [ "$BATCH_MODE" = "true" ]; then
        name="Batch-VLESS-WS-${port}"
    else
        local default_name="VLESS-WS-${port}"
        read -p "请输入节点名称 (默认: ${default_name}): " custom_name
        name=${custom_name:-$default_name}
    fi

    local uuid=$(${SINGBOX_BIN} generate uuid)
    
    # Inbound (服务器端) 配置
    local inbound_json=$(jq -n \
        --arg t "$tag" \
        --arg p "$port" \
        --arg u "$uuid" \
        --arg cp "$cert_path" \
        --arg kp "$key_path" \
        --arg sn "$camouflage_domain" \
        --arg wsp "$ws_path" \
        '{
            "type": "vless",
            "tag": $t,
            "listen": "::",
            "listen_port": ($p|tonumber),
            "users": [{"uuid": $u, "flow": ""}],
            "tls": {
                "enabled": true,
                "server_name": $sn,
                "certificate_path": $cp,
                "key_path": $kp
            },
            "transport": {
                "type": "ws",
                "path": $wsp
            }
        }')
    _atomic_modify_json "$CONFIG_FILE" ".inbounds += [$inbound_json] | .inbounds |= unique_by(.tag)" || return 1

    # Proxy (客户端) 配置
    local proxy_json=$(jq -n \
            --arg n "$name" \
            --arg s "$client_server_addr" \
            --arg p "$client_port" \
            --arg u "$uuid" \
            --arg sn "$camouflage_domain" \
            --arg wsp "$ws_path" \
            --arg skip_verify_bool "$skip_verify" \
            --arg host_header "$camouflage_domain" \
            '{
                "name": $n,
                "type": "vless",
                "server": $s,
                "port": ($p|tonumber),
                "uuid": $u,
                "encryption": "none",
                "tls": true,
                "udp": true,
                "skip-cert-verify": ($skip_verify_bool == "true"),
                "network": "ws",
                "sni": $sn,
                "ws-opts": {
                    "path": $wsp,
                    "headers": {
                        "Host": $host_header
                    }
                }
            }')
            
    _add_node_to_yaml "$proxy_json" || { _rollback_main_node_creation "$tag"; return 1; }
    _success "VLESS (WebSocket+TLS) 节点 [${name}] 添加成功!"
    _success "客户端连接地址 (server): ${client_server_addr}"
    _success "客户端连接端口 (port): ${client_port}"
    _success "客户端伪装域名 (sni/Host): ${camouflage_domain}"
    
    # CDN 指引 (仅在非批量模式下详细显示)
    [ "$BATCH_MODE" != "true" ] && _show_cdn_guidance "${camouflage_domain}" "${port}"

    # IPv6 处理用于链接
    local link_ip="$client_server_addr"
    _show_node_link "vless-ws-tls" "$name" "$link_ip" "$client_port" "$tag" "$uuid" "$camouflage_domain" "$ws_path" "$skip_verify" "$cert_path" || return 1
}

_add_vless_grpc_tls() {
    local camouflage_domain=""
    local port=""
    local client_server_addr="${server_ip}"

    if [ "$BATCH_MODE" = "true" ]; then
        [[ -n "$BATCH_IP" ]] && client_server_addr="$BATCH_IP"
        port="$BATCH_PORT"
        camouflage_domain="${BATCH_GRPC_TLS_DOMAIN:-$BATCH_SNI}"
    else
        _info "--- VLESS (gRPC+TLS) 设置向导 ---"
        _info "请输入客户端用于“连接”的地址:"
        _info "  - (推荐) 直接回车, 使用VPS的公网 IP: ${server_ip}"
        _info "  - (其他) 您也可以手动输入一个IP或域名"
        read -p "请输入连接地址 (默认: ${server_ip}): " connection_address
        client_server_addr=${connection_address:-$server_ip}

        # IPv6 处理
        if [[ "$client_server_addr" == *":"* ]] && [[ "$client_server_addr" != "["* ]]; then
             client_server_addr="[${client_server_addr}]"
        fi

        _info "请输入您的“伪装域名”，这个域名必须是您证书对应的域名。"
        _info " (例如: xxx.741865.xyz)"
        read -p "请输入伪装域名: " camouflage_domain
        [[ -z "$camouflage_domain" ]] && _error "伪装域名不能为空" && return 1

        while true; do
            read -p "请输入监听端口 (直连模式下首推 443 端口): " port
            [[ -z "$port" ]] && _error "端口不能为空" && continue
            _check_port_conflict "$port" "tcp" && continue
            break
        done
    fi

    local client_port="$port"

    local generated_service_name="grpc-$(${SINGBOX_BIN} generate rand --hex 4)"
    local service_name=""
    if [ "$BATCH_MODE" = "true" ]; then
        service_name="${BATCH_GRPC_SERVICE_NAME:-$generated_service_name}"
    else
        read -p "请输入 gRPC serviceName (回车则随机生成: ${generated_service_name}): " input_service_name
        service_name=${input_service_name:-$generated_service_name}
        service_name=$(echo "$service_name" | xargs)
        [[ -z "$service_name" ]] && _error "gRPC serviceName 不能为空" && return 1
        _info "gRPC serviceName: ${service_name}"
    fi

    local tag="vless-grpc-in-${port}"
    local cert_path=""
    local key_path=""
    local skip_verify=false

    local cert_choice="1"
    if [ "$BATCH_MODE" = "true" ]; then
        cert_choice="1"
    else
        echo ""
        echo "请选择证书类型:"
        echo "  1) 自动生成自签名证书 (适合CF回源/直连跳过验证)"
        echo "  2) 手动上传证书文件 (acme.sh签发/Cloudflare源证书等)"
        read -p "请选择 [1-2] (默认: 1): " cert_choice
        cert_choice=${cert_choice:-1}
    fi

    if [ "$cert_choice" == "1" ]; then
        cert_path="${SINGBOX_DIR}/${tag}.pem"
        key_path="${SINGBOX_DIR}/${tag}.key"
        _generate_self_signed_cert "$camouflage_domain" "$cert_path" "$key_path" || return 1
        skip_verify=true
        _info "已生成自签名证书，客户端将跳过证书验证。"
    else
        _info "请输入 ${camouflage_domain} 对应的证书文件路径。"
        _info "  - (推荐) 使用 acme.sh 签发的 fullchain.pem"
        _info "  - (或)   使用 Cloudflare 源服务器证书"
        read -p "请输入证书文件 .pem/.crt 的完整路径: " cert_path
        [[ ! -f "$cert_path" ]] && _error "证书文件不存在: ${cert_path}" && return 1

        read -p "请输入私钥文件 .key 的完整路径: " key_path
        [[ ! -f "$key_path" ]] && _error "私钥文件不存在: ${key_path}" && return 1

        read -p "$(echo -e ${YELLOW}"您是否正在使用 Cloudflare 源服务器证书 (或自签名证书)? (y/N): "${NC})" use_origin_cert
        if [[ "$use_origin_cert" == "y" || "$use_origin_cert" == "Y" ]]; then
            skip_verify=true
            _warning "已启用 'skip-cert-verify: true'。这将跳过证书验证。"
        fi
    fi

    local name=""
    if [ "$BATCH_MODE" = "true" ]; then
        name="Batch-VLESS-gRPC-${port}"
    else
        local default_name="VLESS-gRPC-${port}"
        read -p "请输入节点名称 (默认: ${default_name}): " custom_name
        name=${custom_name:-$default_name}
    fi

    local uuid=$(${SINGBOX_BIN} generate uuid)

    local inbound_json=$(jq -n \
        --arg t "$tag" \
        --arg p "$port" \
        --arg u "$uuid" \
        --arg cp "$cert_path" \
        --arg kp "$key_path" \
        --arg sn "$camouflage_domain" \
        --arg svc "$service_name" \
        '{
            "type": "vless",
            "tag": $t,
            "listen": "::",
            "listen_port": ($p|tonumber),
            "users": [{"uuid": $u, "flow": ""}],
            "tls": {
                "enabled": true,
                "server_name": $sn,
                "alpn": ["h2"],
                "certificate_path": $cp,
                "key_path": $kp
            },
            "transport": {
                "type": "grpc",
                "service_name": $svc
            }
        }')
    _atomic_modify_json "$CONFIG_FILE" ".inbounds += [$inbound_json] | .inbounds |= unique_by(.tag)" || return 1

    local proxy_json=$(jq -n \
            --arg n "$name" \
            --arg s "$client_server_addr" \
            --arg p "$client_port" \
            --arg u "$uuid" \
            --arg sn "$camouflage_domain" \
            --arg svc "$service_name" \
            --arg skip_verify_bool "$skip_verify" \
            '{
                "name": $n,
                "type": "vless",
                "server": $s,
                "port": ($p|tonumber),
                "uuid": $u,
                "encryption": "none",
                "tls": true,
                "udp": true,
                "skip-cert-verify": ($skip_verify_bool == "true"),
                "network": "grpc",
                "servername": $sn,
                "grpc-opts": {
                    "grpc-service-name": $svc
                }
            }')

    _add_node_to_yaml "$proxy_json" || { _rollback_main_node_creation "$tag"; return 1; }
    _success "VLESS (gRPC+TLS) 节点 [${name}] 添加成功!"
    _success "客户端连接地址 (server): ${client_server_addr}"
    _success "客户端连接端口 (port): ${client_port}"
    _success "客户端伪装域名 (sni): ${camouflage_domain}"
    _success "gRPC serviceName: ${service_name}"

    [ "$BATCH_MODE" != "true" ] && _show_grpc_cdn_guidance "${camouflage_domain}" "${port}"

    local link_ip="$client_server_addr"
    _show_node_link "vless-grpc-tls" "$name" "$link_ip" "$client_port" "$tag" "$uuid" "$camouflage_domain" "$service_name" "$skip_verify" "$cert_path" || return 1
}

_add_trojan_ws_tls() {
    local camouflage_domain=""
    local port=""
    local client_server_addr="${server_ip}"

    if [ "$BATCH_MODE" = "true" ]; then
        [[ -n "$BATCH_IP" ]] && client_server_addr="$BATCH_IP"
        port="$BATCH_PORT"
        camouflage_domain="${BATCH_WS_TLS_DOMAIN:-$BATCH_SNI}"
    else
        _info "--- Trojan (WebSocket+TLS) 设置向导 ---"
        _info "请输入客户端用于“连接”的地址:"
        _info "  - (推荐) 直接回车, 使用VPS的公网 IP: ${server_ip}"
        _info "  - (其他) 您也可以手动输入一个IP或域名"
        read -p "请输入连接地址 (默认: ${server_ip}): " connection_address
        client_server_addr=${connection_address:-$server_ip}
        
        # IPv6 处理
        if [[ "$client_server_addr" == *":"* ]] && [[ "$client_server_addr" != "["* ]]; then
             client_server_addr="[${client_server_addr}]"
        fi

        _info "请输入您的“伪装域名”，这个域名必须是您证书对应的域名。"
        read -p "请输入伪装域名: " camouflage_domain
        [[ -z "$camouflage_domain" ]] && _error "伪装域名不能为空" && return 1

        while true; do
            read -p "请输入监听端口 (直连模式下首推 443 端口): " port
            [[ -z "$port" ]] && _error "端口不能为空" && continue
            _check_port_conflict "$port" "tcp" && continue
            break
        done
    fi

    # 客户端连接端口默认与监听端口一致 (直连模式)
    local client_port="$port"

    # --- 步骤 4: 路径 ---
    local ws_path=""
    if [ "$BATCH_MODE" = "true" ]; then
        ws_path="/"$(${SINGBOX_BIN} generate rand --hex 8)
    else
        read -p "请输入 WebSocket 路径 (回车则随机生成): " input_ws_path
        if [ -z "$input_ws_path" ]; then
            ws_path="/"$(${SINGBOX_BIN} generate rand --hex 8)
            _info "已为您生成随机 WebSocket 路径: ${ws_path}"
        else
            ws_path="$input_ws_path"
            [[ ! "$ws_path" == /* ]] && ws_path="/${ws_path}"
        fi
    fi

    # 提前定义 tag，用于证书文件命名
    local tag="trojan-ws-in-${port}"
    local cert_path=""
    local key_path=""
    local skip_verify=false

    # --- 步骤 5: 证书选择 ---
    if [ "$BATCH_MODE" = "true" ]; then
        cert_path="${SINGBOX_DIR}/${tag}.pem"
        key_path="${SINGBOX_DIR}/${tag}.key"
        _generate_self_signed_cert "$camouflage_domain" "$cert_path" "$key_path" || return 1
        skip_verify=true
    else
        echo ""
        echo "请选择证书类型:"
        echo "  1) 自动生成自签名证书 (适合CF回源/直连跳过验证)"
        echo "  2) 手动上传证书文件 (acme.sh签发/Cloudflare源证书等)"
        read -p "请选择 [1-2] (默认: 1): " cert_choice
        cert_choice=${cert_choice:-1}
        if [ "$cert_choice" == "1" ]; then
            cert_path="${SINGBOX_DIR}/${tag}.pem"
            key_path="${SINGBOX_DIR}/${tag}.key"
            _generate_self_signed_cert "$camouflage_domain" "$cert_path" "$key_path" || return 1
            skip_verify=true
            _info "已生成自签名证书，客户端将跳过证书验证。"
        else
            # 手动上传证书
            _info "请输入 ${camouflage_domain} 对应的证书文件路径。"
            _info "  - (推荐) 使用 acme.sh 签发的 fullchain.pem"
            _info "  - (或)   使用 Cloudflare 源服务器证书"
            read -p "请输入证书文件 .pem/.crt 的完整路径: " cert_path
            [[ ! -f "$cert_path" ]] && _error "证书文件不存在: ${cert_path}" && return 1

            read -p "请输入私钥文件 .key 的完整路径: " key_path
            [[ ! -f "$key_path" ]] && _error "私钥文件不存在: ${key_path}" && return 1
            
            # 询问是否跳过验证
            read -p "$(echo -e ${YELLOW}"您是否正在使用 Cloudflare 源服务器证书 (或自签名证书)? (y/N): "${NC})" use_origin_cert
            if [[ "$use_origin_cert" == "y" || "$use_origin_cert" == "Y" ]]; then
                skip_verify=true
                _warning "已启用 'skip-cert-verify: true'。这将跳过证书验证。"
            fi
        fi
    fi

    # [!] Trojan: 使用密码
    local password=""
    if [ "$BATCH_MODE" = "true" ]; then
        password=$(${SINGBOX_BIN} generate rand --hex 16)
    else
        read -p "请输入 Trojan 密码 (回车则随机生成): " input_pw
        if [ -z "$input_pw" ]; then
            password=$(${SINGBOX_BIN} generate rand --hex 16)
            _info "已为您生成随机密码: ${password}"
        else
            password="$input_pw"
        fi
    fi

    # [!] 自定义名称
    local name=""
    if [ "$BATCH_MODE" = "true" ]; then
        name="Batch-Trojan-WS-${port}"
    else
        local default_name="Trojan-WS-${port}"
        read -p "请输入节点名称 (默认: ${default_name}): " custom_name
        name=${custom_name:-$default_name}
    fi

    # Inbound (服务器端) 配置
    local inbound_json=$(jq -n \
        --arg t "$tag" \
        --arg p "$port" \
        --arg pw "$password" \
        --arg cp "$cert_path" \
        --arg kp "$key_path" \
        --arg sn "$camouflage_domain" \
        --arg wsp "$ws_path" \
        '{
            "type": "trojan",
            "tag": $t,
            "listen": "::",
            "listen_port": ($p|tonumber),
            "users": [{"password": $pw}],
            "tls": {
                "enabled": true,
                "server_name": $sn,
                "certificate_path": $cp,
                "key_path": $kp
            },
            "transport": {
                "type": "ws",
                "path": $wsp
            }
        }')
    _atomic_modify_json "$CONFIG_FILE" ".inbounds += [$inbound_json] | .inbounds |= unique_by(.tag)" || return 1

    # Proxy (客户端) 配置
    local proxy_json=$(jq -n \
            --arg n "$name" \
            --arg s "$client_server_addr" \
            --arg p "$client_port" \
            --arg pw "$password" \
            --arg sn "$camouflage_domain" \
            --arg wsp "$ws_path" \
            --arg skip_verify_bool "$skip_verify" \
            --arg host_header "$camouflage_domain" \
            '{
                "name": $n,
                "type": "trojan",
                "server": $s,
                "port": ($p|tonumber),
                "password": $pw,
                "udp": true,
                "skip-cert-verify": ($skip_verify_bool == "true"),
                "network": "ws",
                "sni": $sn,
                "ws-opts": {
                    "path": $wsp,
                    "headers": {
                        "Host": $host_header
                    }
                }
            }')
            
    _add_node_to_yaml "$proxy_json" || { _rollback_main_node_creation "$tag"; return 1; }
    _success "Trojan (WebSocket+TLS) 节点 [${name}] 添加成功!"
    _success "客户端连接地址 (server): ${client_server_addr}"
    _success "客户端连接端口 (port): ${client_port}"
    _success "客户端伪装域名 (sni/Host): ${camouflage_domain}"
    
    # CDN 指引 (仅在非批量模式下详细显示)
    [ "$BATCH_MODE" != "true" ] && _show_cdn_guidance "${camouflage_domain}" "${port}"

    # IPv6 处理用于链接
    local link_ip="$client_server_addr"
    _show_node_link "trojan-ws-tls" "$name" "$link_ip" "$client_port" "$tag" "$password" "$camouflage_domain" "$ws_path" "$skip_verify" "$cert_path" || return 1
}

_create_anytls_tls_node() {
    local node_ip="$1"
    local port="$2"
    local server_name="$3"
    local password="$4"
    local name="$5"

    # --- 步骤 4: 证书选择 ---
    local cert_choice="1"
    if [ "$BATCH_MODE" = "true" ]; then
        cert_choice="1"
    else
        echo ""
        echo "请选择证书类型:"
        echo "  1) 自动生成自签名证书 (推荐)"
        echo "  2) 手动上传证书文件 (Cloudflare源证书等)"
        read -p "请选择 [1-2] (默认: 1): " cert_choice
        cert_choice=${cert_choice:-1}
    fi
    
    local cert_path=""
    local key_path=""
    local skip_verify=true  # 默认跳过验证 (自签证书需要)
    local tag="anytls-in-${port}"
    
    if [ "$cert_choice" == "1" ]; then
        # 自签名证书
        cert_path="${SINGBOX_DIR}/${tag}.pem"
        key_path="${SINGBOX_DIR}/${tag}.key"
        _generate_self_signed_cert "$server_name" "$cert_path" "$key_path" || return 1
        _info "已生成自签名证书，客户端将跳过证书验证。"
    else
        # 手动上传证书
        _info "请输入 ${server_name} 对应的证书文件路径。"
        read -p "请输入证书文件 .pem/.crt 的完整路径: " cert_path
        [[ ! -f "$cert_path" ]] && _error "证书文件不存在: ${cert_path}" && return 1
        
        read -p "请输入私钥文件 .key 的完整路径: " key_path
        [[ ! -f "$key_path" ]] && _error "私钥文件不存在: ${key_path}" && return 1
        
        # 询问是否跳过验证
        read -p "$(echo -e ${YELLOW}"您是否正在使用自签名证书或Cloudflare源证书? (y/N): "${NC})" use_self_signed
        if [[ "$use_self_signed" == "y" || "$use_self_signed" == "Y" ]]; then
            skip_verify=true
            _warning "已启用 'skip-cert-verify: true'，客户端将跳过证书验证。"
        else
            skip_verify=false
        fi
    fi
    
    # IPv6 处理
    local yaml_ip="$node_ip"
    local link_ip="$node_ip"
    [[ "$node_ip" == *":"* ]] && link_ip="[$node_ip]"
    
    # --- 生成 Inbound 配置 (包含 padding_scheme) ---
    # padding_scheme 是 AnyTLS 的核心功能，用于流量填充对抗检测
    local inbound_json=$(jq -n \
        --arg t "$tag" \
        --arg p "$port" \
        --arg pw "$password" \
        --arg sn "$server_name" \
        --arg cp "$cert_path" \
        --arg kp "$key_path" \
        '{
            "type": "anytls",
            "tag": $t,
            "listen": "::",
            "listen_port": ($p|tonumber),
            "users": [{"name": "default", "password": $pw}],
            "padding_scheme": [
                "stop=2",
                "0=100-200",
                "1=100-200"
            ],
            "tls": {
                "enabled": true,
                "alpn": ["http/1.1"],
                "certificate_path": $cp,
                "key_path": $kp
            }
        }')
    
    _atomic_modify_json "$CONFIG_FILE" ".inbounds += [$inbound_json] | .inbounds |= unique_by(.tag)" || return 1
    
    # --- 生成 Clash YAML 配置 ---
    # 根据用户提供的格式：包含 client-fingerprint, udp, alpn
    local proxy_json=$(jq -n \
        --arg n "$name" \
        --arg s "$yaml_ip" \
        --arg p "$port" \
        --arg pw "$password" \
        --arg sn "$server_name" \
        --arg skip_verify_bool "$skip_verify" \
        '{
            "name": $n,
            "type": "anytls",
            "server": $s,
            "port": ($p|tonumber),
            "password": $pw,
            "client-fingerprint": "chrome",
            "udp": true,
            "idle-session-check-interval": 30,
            "idle-session-timeout": 30,
            "min-idle-session": 0,
            "sni": $sn,
            "alpn": ["h2", "http/1.1"],
            "skip-cert-verify": ($skip_verify_bool == "true")
        }')
    
    _add_node_to_yaml "$proxy_json" || { _rollback_main_node_creation "$tag"; return 1; }
    
    # --- 保存元数据 ---
    local meta_json
    meta_json=$(jq -n --arg n "$name" --arg sn "$server_name" '{name:$n, server_name:$sn, yaml:true}')
    _atomic_modify_json "$METADATA_FILE" ". + {\"$tag\": $meta_json}" || return 1
    
    # _show_node_link 负责输出并保存最终分享链接。
    _success "AnyTLS 节点 [${name}] 添加成功!"
    _show_node_link "anytls" "$name" "$link_ip" "$port" "$tag" "$password" "$server_name" "$skip_verify" "$cert_path" || return 1
}

_add_anytls() {
    local node_ip="${server_ip}"
    [[ "$BATCH_MODE" == "true" && -n "$BATCH_IP" ]] && node_ip="$BATCH_IP"
    local port=""
    local server_name="www.analog.com"

    if [ "$BATCH_MODE" = "true" ]; then
        port="$BATCH_PORT"
        server_name="${BATCH_SNI:-www.analog.com}"
    else
        _info "--- 添加 AnyTLS 节点 (Clash/Mihomo 兼容) ---"
        read -p "请输入服务器IP地址 (默认: ${server_ip}): " custom_ip
        node_ip=${custom_ip:-$server_ip}
        while true; do
            read -p "请输入监听端口: " port
            [[ -z "$port" ]] && _error "端口不能为空" && continue
            _check_port_conflict "$port" "tcp" && continue
            break
        done
        read -p "请输入伪装域名/SNI (默认: www.analog.com): " camouflage_domain
        server_name=${camouflage_domain:-"www.analog.com"}
    fi

    local password=""
    if [ "$BATCH_MODE" = "true" ]; then
        password=$(${SINGBOX_BIN} generate uuid)
    else
        read -p "请输入密码/UUID (回车则随机生成): " input_pw
        password=${input_pw:-$(${SINGBOX_BIN} generate uuid)}
    fi

    local name
    if [ "$BATCH_MODE" = "true" ]; then
        name="Batch-AnyTLS-${port}"
    else
        local default_name="AnyTLS-${port}"
        read -p "请输入 AnyTLS 节点名称 (默认: ${default_name}): " custom_name
        name=${custom_name:-$default_name}
    fi
    _create_anytls_tls_node "$node_ip" "$port" "$server_name" "$password" "$name" || return 1
}

_add_vless_reality() {
    [ -z "$server_ip" ] && server_ip=$(_get_ip)
    local node_ip="${server_ip}"
    [[ "$BATCH_MODE" == "true" && -n "$BATCH_IP" ]] && node_ip="$BATCH_IP"
    local server_name="www.analog.com"
    local port=""
    local name=""

    if [ "$BATCH_MODE" = "true" ]; then
        port="$BATCH_PORT"
        # 批量模式变量预加载，增加多层保底，防止变量泄露
        server_name=$(echo "${BATCH_SNI}" | xargs)
        [[ -z "$server_name" ]] && server_name="$DEFAULT_SNI"
        name="Batch-VLESS-TCP-Reality-Vision-${port}"
        # 批量模式下如果不显式指定，可能丢失 IP，此处进行双重保险
        [ -z "$node_ip" ] && node_ip="$server_ip"
    else
        read -p "请输入服务器IP地址 (默认: ${server_ip}): " custom_ip
        node_ip=${custom_ip:-$server_ip}
        read -p "请输入伪装域名 (默认: www.analog.com): " camouflage_domain
        server_name=${camouflage_domain:-"www.analog.com"}
        while true; do
            read -p "请输入监听端口: " port
            [[ -z "$port" ]] && _error "端口不能为空" && continue
            _check_port_conflict "$port" "tcp" && continue
            break
        done
        local default_name="VLESS-TCP-REALITY-VISION-${port}"
        read -p "请输入节点名称 (默认: ${default_name}): " custom_name
        name=${custom_name:-$default_name}
    fi

    local uuid=$(${SINGBOX_BIN} generate uuid)
    local keypair=$(${SINGBOX_BIN} generate reality-keypair)
    local private_key=$(echo "$keypair" | awk '/PrivateKey/ {print $2}')
    local public_key=$(echo "$keypair" | awk '/PublicKey/ {print $2}')
    local short_id=$(${SINGBOX_BIN} generate rand --hex 8)
    local tag="vless-in-${port}"
    # IPv6处理：YAML用原始IP，链接用带[]的IP
    local yaml_ip="$node_ip"
    local link_ip="$node_ip"; [[ "$node_ip" == *":"* ]] && link_ip="[$node_ip]"
    
    local inbound_json=$(jq -n --arg t "$tag" --arg p "$port" --arg u "$uuid" --arg sn "$server_name" --arg pk "$private_key" --arg sid "$short_id" \
        '{"type":"vless","tag":$t,"listen":"::","listen_port":($p|tonumber),"users":[{"uuid":$u,"flow":"xtls-rprx-vision"}],"tls":{"enabled":true,"server_name":$sn,"reality":{"enabled":true,"handshake":{"server":$sn,"server_port":443},"private_key":$pk,"short_id":[$sid]}}}')
    _atomic_modify_json "$CONFIG_FILE" ".inbounds += [$inbound_json] | .inbounds |= unique_by(.tag)" || return 1
    _atomic_modify_json "$METADATA_FILE" ". + {\"$tag\": {\"publicKey\": \"$public_key\", \"shortId\": \"$short_id\"}}" || return 1
    
    local proxy_json=$(jq -n --arg n "$name" --arg s "$yaml_ip" --arg p "$port" --arg u "$uuid" --arg sn "$server_name" --arg pbk "$public_key" --arg sid "$short_id" \
        '{"name":$n,"type":"vless","server":$s,"port":($p|tonumber),"uuid":$u,"tls":true,"network":"tcp","flow":"xtls-rprx-vision","servername":$sn,"client-fingerprint":"chrome","reality-opts":{"public-key":$pbk,"short-id":$sid,"support-x25519mlkem768":true}}')
    _add_node_to_yaml "$proxy_json" || { _rollback_main_node_creation "$tag"; return 1; }
    _success "VLESS + TCP + Reality + Vision 节点 [${name}] 添加成功!"
    _show_node_link "vless-reality" "$name" "$link_ip" "$port" "$tag" "$uuid" "$server_name" "$public_key" "$short_id" || return 1
}


_add_vless_xhttp_reality() {
    _require_biaobox_core || return 1
    [ -z "$server_ip" ] && server_ip=$(_get_ip)
    local node_ip="${server_ip}"
    [[ "$BATCH_MODE" == "true" && -n "$BATCH_IP" ]] && node_ip="$BATCH_IP"
    local server_name="www.analog.com"
    local port=""
    local name=""
    local path=""

    if [ "$BATCH_MODE" = "true" ]; then
        port="$BATCH_PORT"
        server_name=$(echo "${BATCH_SNI}" | xargs)
        [[ -z "$server_name" ]] && server_name="$DEFAULT_SNI"
        path="/$(${SINGBOX_BIN} generate rand --hex 6)"
        name="Batch-VLESS-XHTTP-Reality-${port}"
        [ -z "$node_ip" ] && node_ip="$server_ip"
    else
        read -p "请输入服务器IP地址 (默认: ${server_ip}): " custom_ip
        node_ip=${custom_ip:-$server_ip}
        read -p "请输入伪装域名 (默认: www.analog.com): " camouflage_domain
        server_name=${camouflage_domain:-"www.analog.com"}
        while true; do
            read -p "请输入监听端口: " port
            [[ -z "$port" ]] && _error "端口不能为空" && continue
            _check_port_conflict "$port" "tcp" && continue
            break
        done
        path="/$(${SINGBOX_BIN} generate rand --hex 6)"
        read -p "请输入 XHTTP 路径 (默认: ${path}): " custom_path
        path=${custom_path:-$path}
        if [[ "$path" != /* || "$path" == *[[:space:]?#]* ]]; then
            _error "XHTTP 路径须以 / 开头，且不能包含空白、? 或 #。"
            return 1
        fi
        local default_name="VLESS-XHTTP-REALITY-${port}"
        read -p "请输入节点名称 (默认: ${default_name}): " custom_name
        name=${custom_name:-$default_name}
    fi

    local uuid=$(${SINGBOX_BIN} generate uuid)
    local keypair=$(${SINGBOX_BIN} generate reality-keypair)
    local private_key=$(echo "$keypair" | awk '/PrivateKey/ {print $2}')
    local public_key=$(echo "$keypair" | awk '/PublicKey/ {print $2}')
    local short_id=$(${SINGBOX_BIN} generate rand --hex 8)
    local tag="vless-xhttp-reality-in-${port}"
    local yaml_ip="$node_ip"
    local link_ip="$node_ip"; [[ "$node_ip" == *":"* ]] && link_ip="[$node_ip]"

    local inbound_json=$(jq -n --arg t "$tag" --arg p "$port" --arg u "$uuid" --arg sn "$server_name" --arg pk "$private_key" --arg sid "$short_id" --arg pa "$path" \
        '{"type":"vless","tag":$t,"listen":"::","listen_port":($p|tonumber),"users":[{"uuid":$u,"flow":""}],"tls":{"enabled":true,"server_name":$sn,"alpn":["h2"],"reality":{"enabled":true,"handshake":{"server":$sn,"server_port":443},"private_key":$pk,"short_id":[$sid]}},"transport":{"type":"xhttp","path":$pa,"mode":"auto"}}')
    _atomic_modify_json "$CONFIG_FILE" ".inbounds += [$inbound_json] | .inbounds |= unique_by(.tag)" || return 1
    _atomic_modify_json "$METADATA_FILE" ". + {\"$tag\": {\"publicKey\": \"$public_key\", \"shortId\": \"$short_id\"}}" || return 1

    local proxy_json=$(jq -n --arg n "$name" --arg s "$yaml_ip" --arg p "$port" --arg u "$uuid" --arg sn "$server_name" --arg pbk "$public_key" --arg sid "$short_id" --arg pa "$path" \
        '{"name":$n,"type":"vless","server":$s,"port":($p|tonumber),"uuid":$u,"tls":true,"network":"xhttp","servername":$sn,"alpn":["h2"],"client-fingerprint":"chrome","reality-opts":{"public-key":$pbk,"short-id":$sid,"support-x25519mlkem768":true},"xhttp-opts":{"path":$pa,"mode":"stream-one"}}')
    _add_node_to_yaml "$proxy_json" || { _rollback_main_node_creation "$tag"; return 1; }
    _success "VLESS + XHTTP + Reality 节点 [${name}] 添加成功!"
    _info "服务端 mode=auto，客户端分享链接与 Clash/Mihomo YAML 使用 mode=stream-one；flow 为空；默认导出 support-x25519mlkem768。需要 Biao-Box 核心，官方 sing-box 无法启动该入站。"
    _show_node_link "vless-xhttp-reality" "$name" "$link_ip" "$port" "$tag" "$uuid" "$server_name" "$public_key" "$short_id" "$path" || return 1
}

_add_vless_xhttp_tls() {
    _require_biaobox_core || return 1
    [ -z "$server_ip" ] && server_ip=$(_get_ip)
    local client_server_addr="${server_ip}"
    local camouflage_domain=""
    local port=""
    local path=""

    _info "--- VLESS + XHTTP + TLS 设置向导 ---"
    _info "请输入客户端用于“连接”的地址:"
    _info "  - (推荐) 直接回车, 使用VPS的公网 IP: ${server_ip}"
    _info "  - (其他) 您也可以手动输入一个IP或域名"
    read -p "请输入连接地址 (默认: ${server_ip}): " connection_address
    client_server_addr=${connection_address:-$server_ip}

    _info "请输入您的“域名/SNI”，这个域名必须是您证书对应的域名。"
    _info " (例如: xxx.741865.xyz；经 Cloudflare 回源时填绑定的域名)"
    read -p "请输入域名/SNI: " camouflage_domain
    [[ -z "$camouflage_domain" ]] && _error "域名/SNI 不能为空" && return 1

    while true; do
        read -p "请输入监听端口 (直连模式下首推 443 端口): " port
        [[ -z "$port" ]] && _error "端口不能为空" && continue
        _check_port_conflict "$port" "tcp" && continue
        break
    done

    path="/$(${SINGBOX_BIN} generate rand --hex 6)"
    read -p "请输入 XHTTP 路径 (默认: ${path}): " custom_path
    path=${custom_path:-$path}
    if [[ "$path" != /* || "$path" == *[[:space:]?#]* ]]; then
        _error "XHTTP 路径须以 / 开头，且不能包含空白、? 或 #。"
        return 1
    fi

    # 提前定义 tag，用于证书文件命名
    local tag="vless-xhttp-tls-in-${port}"
    local cert_path=""
    local key_path=""
    local skip_verify=false

    # --- 证书选择（与 VLESS + WS + TLS 一致）---
    local cert_choice="1"
    echo ""
    echo "请选择证书类型:"
    echo "  1) 自动生成自签名证书 (适合CF回源/直连跳过验证)"
    echo "  2) 手动上传证书文件 (acme.sh签发/Cloudflare源证书等)"
    read -p "请选择 [1-2] (默认: 1): " cert_choice
    cert_choice=${cert_choice:-1}

    if [ "$cert_choice" == "1" ]; then
        cert_path="${SINGBOX_DIR}/${tag}.pem"
        key_path="${SINGBOX_DIR}/${tag}.key"
        _generate_self_signed_cert "$camouflage_domain" "$cert_path" "$key_path" || return 1
        skip_verify=true
        _info "已生成自签名证书，客户端将跳过证书验证。"
    else
        _info "请输入 ${camouflage_domain} 对应的证书文件路径。"
        _info "  - (推荐) 使用 acme.sh 签发的 fullchain.pem"
        _info "  - (或)   使用 Cloudflare 源服务器证书"
        read -p "请输入证书文件 .pem/.crt 的完整路径: " cert_path
        [[ ! -f "$cert_path" ]] && _error "证书文件不存在: ${cert_path}" && return 1

        read -p "请输入私钥文件 .key 的完整路径: " key_path
        [[ ! -f "$key_path" ]] && _error "私钥文件不存在: ${key_path}" && return 1

        read -p "$(echo -e ${YELLOW}"您是否正在使用 Cloudflare 源服务器证书 (或自签名证书)? (y/N): "${NC})" use_origin_cert
        if [[ "$use_origin_cert" == "y" || "$use_origin_cert" == "Y" ]]; then
            skip_verify=true
            _warning "已启用 'skip-cert-verify: true'。这将跳过证书验证。"
        fi
    fi

    local default_name="VLESS-XHTTP-TLS-${port}"
    read -p "请输入节点名称 (默认: ${default_name}): " custom_name
    local name=${custom_name:-$default_name}

    local uuid=$(${SINGBOX_BIN} generate uuid)
    local yaml_ip="$client_server_addr"
    yaml_ip="${yaml_ip#[}"; yaml_ip="${yaml_ip%]}"

    local inbound_json=$(jq -n --arg t "$tag" --arg p "$port" --arg u "$uuid" --arg sn "$camouflage_domain" \
        --arg cp "$cert_path" --arg kp "$key_path" --arg pa "$path" \
        '{"type":"vless","tag":$t,"listen":"::","listen_port":($p|tonumber),"users":[{"uuid":$u,"flow":""}],"tls":{"enabled":true,"server_name":$sn,"alpn":["h2"],"certificate_path":$cp,"key_path":$kp},"transport":{"type":"xhttp","path":$pa,"mode":"auto"}}')
    _atomic_modify_json "$CONFIG_FILE" ".inbounds += [$inbound_json] | .inbounds |= unique_by(.tag)" || return 1

    local proxy_json=$(jq -n --arg n "$name" --arg s "$yaml_ip" --arg p "$port" --arg u "$uuid" --arg sn "$camouflage_domain" \
        --arg pa "$path" --arg skip_verify_bool "$skip_verify" \
        '{"name":$n,"type":"vless","server":$s,"port":($p|tonumber),"uuid":$u,"tls":true,"network":"xhttp","servername":$sn,"alpn":["h2"],"client-fingerprint":"chrome","skip-cert-verify":($skip_verify_bool == "true"),"xhttp-opts":{"path":$pa,"mode":"stream-one","host":$sn}}')
    _add_node_to_yaml "$proxy_json" || { _rollback_main_node_creation "$tag"; return 1; }
    _success "VLESS + XHTTP + TLS 节点 [${name}] 添加成功!"
    _info "服务端 mode=auto，客户端分享链接与 Clash/Mihomo YAML 使用 mode=stream-one；flow 为空；ALPN 仅 h2。需要 Biao-Box 核心，官方 sing-box 无法启动该入站。"
    _show_cdn_guidance "${camouflage_domain}" "${port}"

    _show_node_link "vless-xhttp-tls" "$name" "$client_server_addr" "$port" "$tag" "$uuid" "$camouflage_domain" "$path" "$skip_verify" "$cert_path" || return 1
}

_add_hysteria2() {
    [ -z "$server_ip" ] && server_ip=$(_get_ip)
    local node_ip="${server_ip}"
    [[ "$BATCH_MODE" == "true" && -n "$BATCH_IP" ]] && node_ip="$BATCH_IP"
    local port=""
    local server_name="www.analog.com"
    local obfs_password=""
    local port_hopping=""
    local use_multiport="false"

    if [ "$BATCH_MODE" = "true" ]; then
        port="$BATCH_PORT"
        if [ -z "$port" ]; then
            _error "批量创建错误: BATCH_PORT 为空，跳过 Hysteria2 安装。"
            return 1
        fi
        server_name="$BATCH_SNI"
        # 批量模式 double check
        [ -z "$node_ip" ] && node_ip="$server_ip"
        [ "$BATCH_HY2_OBFS" != "none" ] && obfs_password=$(${SINGBOX_BIN} generate rand --hex 16)
        port_hopping="$BATCH_HY2_HOP"
        if [ -n "$port_hopping" ]; then
            local port_range_start=$(echo $port_hopping | cut -d'-' -f1)
            local port_range_end=$(echo $port_hopping | cut -d'-' -f2)
            if [ "$port_range_start" -lt 1 ] || [ "$port_range_end" -gt 65535 ] || [ "$port_range_start" -gt "$port_range_end" ]; then
                _error "批量创建错误: HY2 端口跳跃范围 ${port_hopping} 无效。"
                return 1
            fi
            local hop_conflict
            hop_conflict=$(_find_udp_hop_conflict_in_range "$port_range_start" "$port_range_end" "hy2-in-${port}")
            if [ -n "$hop_conflict" ]; then
                local c_tag c_name c_range c_mode
                IFS=$'\t' read -r c_tag c_name c_range c_mode <<< "$hop_conflict"
                _error "批量创建错误: HY2 端口跳跃范围 ${port_hopping} 与已有跳跃范围 ${c_range} 重叠。"
                _error "冲突节点: ${c_name} (${c_tag}, ${c_mode})。"
                return 1
            fi
            use_multiport="true"
        fi
    else
        read -p "请输入服务器IP地址 (默认: ${server_ip}): " custom_ip
        node_ip=${custom_ip:-$server_ip}
        while true; do
            read -p "请输入监听端口: " port
            [[ -z "$port" ]] && _error "端口不能为空" && continue
            _check_port_conflict "$port" "udp" && continue
            break
        done
        read -p "请输入伪装域名 (默认: www.analog.com): " camouflage_domain
        server_name=${camouflage_domain:-"www.analog.com"}
    fi

    local tag="hy2-in-${port}"
    local cert_path="${SINGBOX_DIR}/${tag}.pem"
    local key_path="${SINGBOX_DIR}/${tag}.key"
    _generate_self_signed_cert "$server_name" "$cert_path" "$key_path" || return 1

    local password=""
    if [ "$BATCH_MODE" = "true" ]; then
        password=$(${SINGBOX_BIN} generate rand --hex 16)
    else
        read -p "请输入密码 (默认随机): " password; password=${password:-$(${SINGBOX_BIN} generate rand --hex 16)}
        read -p "是否开启 QUIC 流量混淆 (salamander)? (y/N): " h_choice
        if [[ "$h_choice" == "y" ]]; then
            obfs_password=$(${SINGBOX_BIN} generate rand --hex 16)
        fi
        read -p "是否开启端口跳跃? (y/N): " hop_choice
        if [[ "$hop_choice" == "y" ]]; then
            read -p "请输入端口范围 (如 20000-30000): " port_range
            if [[ "$port_range" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                port_range_start="${BASH_REMATCH[1]}"
                port_range_end="${BASH_REMATCH[2]}"
                if [ "$port_range_start" -lt 1 ] || [ "$port_range_end" -gt 65535 ] || [ "$port_range_start" -gt "$port_range_end" ]; then
                    _error "端口跳跃范围无效。"
                    return 1
                fi
                local hop_conflict
                hop_conflict=$(_find_udp_hop_conflict_in_range "$port_range_start" "$port_range_end" "$tag")
                if [ -n "$hop_conflict" ]; then
                    local c_tag c_name c_range c_mode
                    IFS=$'\t' read -r c_tag c_name c_range c_mode <<< "$hop_conflict"
                    _error "端口跳跃范围 ${port_range} 与已有跳跃范围 ${c_range} 重叠。"
                    _error "冲突节点: ${c_name} (${c_tag}, ${c_mode})。请调整跳跃范围。"
                    return 1
                fi
                port_hopping="$port_range"
                use_multiport="true"
            fi
        fi
    fi
    
    # [!] 自定义名称
    local name=""
    if [ "$BATCH_MODE" = "true" ]; then
        name="Batch-Hysteria2-${port}"
    else
        local default_name="Hysteria2-${port}"
        read -p "请输入节点名称 (默认: ${default_name}): " custom_name
        name=${custom_name:-$default_name}
    fi
    
    local yaml_ip="$node_ip"
    local link_ip="$node_ip"; [[ "$node_ip" == *":"* ]] && link_ip="[$node_ip]"

    local up="${up_speed:-100}"
    local down="${down_speed:-100}"

    local inbound_json=$(jq -n --arg t "$tag" --arg p "$port" --arg pw "$password" --arg op "$obfs_password" --arg cert "$cert_path" --arg key "$key_path" \
        '{"type":"hysteria2","tag":$t,"listen":"::","listen_port":($p|tonumber),"users":[{"password":$pw}],"tls":{"enabled":true,"alpn":["h3"],"certificate_path":$cert,"key_path":$key}} | if $op != "" then .obfs={"type":"salamander","password":$op} else . end')
    _atomic_modify_json "$CONFIG_FILE" ".inbounds += [$inbound_json] | .inbounds |= unique_by(.tag)" || return 1

    # [!] 多端口监听模式逻辑：优先按需安装并使用 nftables，失败则降级到 JSON Inbound (带数量保护)
    local port_hopping_mode=""
    if [ "$use_multiport" == "true" ] && [ -n "$port_hopping" ]; then
        command -v nft &>/dev/null || _ensure_nftables >/dev/null 2>&1 || true
        if _nft_apply_redirect_rule add "$port_range_start" "$port_range_end" "$port" "singboxlite-hy2-hop-${tag}"; then
            if ! _save_nftables_rules; then
                _error "端口跳跃 nftables 规则持久化失败。"
                return 1
            fi
            port_hopping_mode="nftables"
            _success "已启动底层 nftables 高效 UDP 端口跳跃范围映射: ${port_hopping} -> ${port}"
        fi

        if [ "$port_hopping_mode" != "nftables" ]; then
            _warn "发现防火墙受限 (无 nftables redirect 写权限)，准备降级至 Sing-box 原生多实例监听方案..."
            local hop_count=$((port_range_end - port_range_start + 1))
            if [ "$hop_count" -le 1000 ]; then
                _info "正在生成原生大量监听配置块 (${port_range_start}-${port_range_end})..."
                local batch_array="[]"
                local skipped=0
                for ((p=port_range_start; p<=port_range_end; p++)); do
                    if [ "$p" -eq "$port" ]; then continue; fi
                    if _check_port_conflict "$p" "udp" "true"; then ((skipped++)); continue; fi
                    local hop_tag="${tag}-hop-${p}"
                    batch_array=$(echo "$batch_array" | jq --arg t "$hop_tag" --arg p "$p" --arg pw "$password" --arg cert "$cert_path" --arg key "$key_path" --arg op "$obfs_password" \
                        '. += [{"type":"hysteria2","tag":$t,"listen":"::","listen_port":($p|tonumber),"users":[{"password":$pw}],"tls":{"enabled":true,"alpn":["h3"],"certificate_path":$cert,"key_path":$key}} | if $op != "" then .obfs={"type":"salamander","password":$op} else . end]')
                done
                _atomic_modify_json "$CONFIG_FILE" ".inbounds += $batch_array | .inbounds |= unique_by(.tag)" || return 1
                local added_count=$(echo "$batch_array" | jq 'length')
                port_hopping_mode="native"
                _success "安全降级成功：已硬编码 ${added_count} 个原生辅助监听节点 (跳过 ${skipped} 个冲突端口)。"
            else
                _error "降级失败：目标跳跃端口数量 (${hop_count}) 超出低配原生环境的内存承载安全阈值 (1000)！"
                _warn "鉴于当前系统容器不支持内核级 nftables 重定向，且端口数量超配，已自动取消该节点的跳跃设定。"
                port_hopping=""
                port_hopping_mode=""
            fi
        fi
    fi
    
    # 保存元数据（包含端口跳跃信息）
    local meta_json=$(jq -n --arg up "$up" --arg down "$down" --arg op "$obfs_password" --arg hop "$port_hopping" --arg hop_mode "$port_hopping_mode" \
        '{ "up": $up, "down": $down } | if $op != "" then .obfsPassword = $op else . end | if $hop != "" then .portHopping = $hop else . end | if $hop_mode != "" then .portHoppingMode = $hop_mode else . end')
    _atomic_modify_json "$METADATA_FILE" ". + {\"$tag\": $meta_json}" || return 1

    # Clash 配置中的端口（如果有端口跳跃，使用范围格式）
    local clash_ports="$port"
    if [ -n "$port_hopping" ]; then
        clash_ports="$port_hopping"
    fi
    
    local proxy_json=$(jq -n --arg n "$name" --arg s "$yaml_ip" --arg p "$port" --arg ports "$clash_ports" --arg pw "$password" --arg sn "$server_name" --arg up "$up" --arg down "$down" --arg op "$obfs_password" --arg hop "$port_hopping" \
        '{
            "name": $n,
            "type": "hysteria2",
            "server": $s,
            "port": ($p|tonumber),
            "password": $pw,
            "sni": $sn,
            "skip-cert-verify": true,
            "alpn": ["h3"],
            "up": ($up|tonumber),
            "down": ($down|tonumber)
        } | if $op != "" then .obfs = "salamander" | .["obfs-password"] = $op else . end | if $hop != "" then .ports = $hop else . end')
    _add_node_to_yaml "$proxy_json" || { _rollback_main_node_creation "$tag"; return 1; }
    
    _success "Hysteria2 节点 [${name}] 添加成功!"
    
    # 显示端口跳跃信息
    if [ -n "$port_hopping" ]; then
        _info "端口跳跃范围: ${port_hopping}"
    fi
    
    _show_node_link "hysteria2" "$name" "$link_ip" "$port" "$tag" "$password" "$server_name" "$obfs_password" "$port_hopping" || return 1
}

_add_tuic() {
    local node_ip="${server_ip}"
    [[ "$BATCH_MODE" == "true" && -n "$BATCH_IP" ]] && node_ip="$BATCH_IP"
    local port=""
    local server_name="www.analog.com"

    if [ "$BATCH_MODE" = "true" ]; then
        port="$BATCH_PORT"
        server_name="${BATCH_SNI:-www.analog.com}"
    else
        read -p "请输入服务器IP地址 (默认: ${server_ip}): " custom_ip
        node_ip=${custom_ip:-$server_ip}
        while true; do
            read -p "请输入监听端口: " port
            [[ -z "$port" ]] && _error "端口不能为空" && continue
            _check_port_conflict "$port" "udp" && continue
            break
        done
        read -p "请输入伪装域名 (默认: www.analog.com): " camouflage_domain
        server_name=${camouflage_domain:-"www.analog.com"}
    fi

    local tag="tuic-in-${port}"
    local cert_path="${SINGBOX_DIR}/${tag}.pem"
    local key_path="${SINGBOX_DIR}/${tag}.key"
    
    _generate_self_signed_cert "$server_name" "$cert_path" "$key_path" || return 1

    local uuid=$(${SINGBOX_BIN} generate uuid); local password=$(${SINGBOX_BIN} generate rand --hex 16)
    
    # [!] 自主生成与名称分配
    local name=""
    if [ "$BATCH_MODE" = "true" ]; then
        name="Batch-TUICv5-${port}"
    else
        local default_name="TUICv5-${port}"
        read -p "请输入节点名称 (默认: ${default_name}): " custom_name
        name=${custom_name:-$default_name}
    fi

    local yaml_ip="$node_ip"
    local link_ip="$node_ip"; [[ "$node_ip" == *":"* ]] && link_ip="[$node_ip]"

    local inbound_json=$(jq -n --arg t "$tag" --arg p "$port" --arg u "$uuid" --arg pw "$password" --arg cert "$cert_path" --arg key "$key_path" \
        '{"type":"tuic","tag":$t,"listen":"::","listen_port":($p|tonumber),"users":[{"uuid":$u,"password":$pw}],"congestion_control":"bbr","tls":{"enabled":true,"alpn":["h3"],"certificate_path":$cert,"key_path":$key}}')
    _atomic_modify_json "$CONFIG_FILE" ".inbounds += [$inbound_json] | .inbounds |= unique_by(.tag)" || return 1
    
    local proxy_json=$(jq -n --arg n "$name" --arg s "$yaml_ip" --arg p "$port" --arg u "$uuid" --arg pw "$password" --arg sn "$server_name" \
        '{"name":$n,"type":"tuic","server":$s,"port":($p|tonumber),"uuid":$u,"password":$pw,"sni":$sn,"skip-cert-verify":true,"alpn":["h3"],"udp-relay-mode":"native","congestion-controller":"bbr"}')
    _add_node_to_yaml "$proxy_json" || { _rollback_main_node_creation "$tag"; return 1; }
    _success "TUICv5 节点 [${name}] 添加成功!"
    _show_node_link "tuic" "$name" "$link_ip" "$port" "$tag" "$uuid" "$password" "$server_name" || return 1
}

_generate_shadowsocks_password() {
    local method="$1" key_length
    case "$method" in
        2022-blake3-aes-128-gcm) key_length=16 ;;
        2022-blake3-aes-256-gcm|2022-blake3-chacha20-poly1305) key_length=32 ;;
        aes-128-gcm|aes-256-gcm|chacha20-ietf-poly1305|xchacha20-ietf-poly1305)
            ${SINGBOX_BIN} generate rand --hex 16
            return
            ;;
        *) _error "不支持的 Shadowsocks 加密方式: ${method}"; return 1 ;;
    esac
    ${SINGBOX_BIN} generate rand --base64 "$key_length"
}

_add_shadowsocks_menu() {
    local choice=""
    if [ "$BATCH_MODE" = "true" ]; then
        choice="$BATCH_SS_VARIANT"
    else
        clear
        echo "========================================"
        _info "          添加 Shadowsocks 节点"
        echo "========================================"
        echo " [经典 SS]"
        echo " 1) aes-128-gcm"
        echo " 2) aes-256-gcm"
        echo " 3) chacha20-ietf-poly1305"
        echo " 4) xchacha20-ietf-poly1305"
        echo " [SS-2022 (强抗重放保护)]"
        echo " 5) 2022-blake3-aes-128-gcm"
        echo " 6) 2022-blake3-aes-256-gcm"
        echo " 7) 2022-blake3-chacha20-poly1305"
        echo " 8) 2022-blake3-aes-256-gcm (带 Padding)"
        echo " [SS-2022 + ShadowTLS (完美伪装组合)]"
        echo " 9) 2022-blake3-aes-256-gcm + ShadowTLS v3"
        echo " 0) 返回"
        echo "========================================"
        read -r -p "请选择加密方式 [0-9]: " choice
    fi

    local method="" password="" name_prefix="" use_multiplex=false use_shadowtls=false
    case $choice in
        1)
            method="aes-128-gcm"
            name_prefix="SS-aes128"
            ;;
        2)
            method="aes-256-gcm"
            name_prefix="SS-aes256"
            ;;
        3)
            method="chacha20-ietf-poly1305"
            name_prefix="SS-chacha20"
            ;;
        4)
            method="xchacha20-ietf-poly1305"
            name_prefix="SS-xchacha20"
            ;;
        5)
            method="2022-blake3-aes-128-gcm"
            name_prefix="SS-2022-aes128"
            ;;
        6)
            method="2022-blake3-aes-256-gcm"
            name_prefix="SS-2022-aes256"
            ;;
        7)
            method="2022-blake3-chacha20-poly1305"
            name_prefix="SS-2022-chacha20"
            ;;
        8)
            method="2022-blake3-aes-256-gcm"
            name_prefix="SS-2022-Padding"
            use_multiplex=true
            _info "已启用 Multiplex + Padding 模式"
            _warning "注意：客户端也必须启用 Multiplex + Padding 才能连接！"
            ;;
        9)
            method="2022-blake3-aes-256-gcm"
            name_prefix="SS-ShadowTLS"
            use_shadowtls=true
            ;;
        0) return 1 ;;
        *) _error "无效输入"; return 1 ;;
    esac
    password=$(_generate_shadowsocks_password "$method") || return 1

    local node_ip="${server_ip}"
    [[ "$BATCH_MODE" == "true" && -n "$BATCH_IP" ]] && node_ip="$BATCH_IP"
    local port=""
    if [ "$BATCH_MODE" = "true" ]; then
        port="$BATCH_PORT"
    else
        read -p "请输入服务器IP地址 (默认: ${server_ip}): " custom_ip
        node_ip=${custom_ip:-$server_ip}
        read -p "请输入监听端口: " port; [[ -z "$port" ]] && _error "端口不能为空" && return 1
    fi
    
    # [!] 新增：自定义名称
    local name=""
    if [ "$BATCH_MODE" = "true" ]; then
        name="Batch-${name_prefix}-${port}"
    else
        local default_name="${name_prefix}-${port}"
        read -p "请输入节点名称 (默认: ${default_name}): " custom_name
        name=${custom_name:-$default_name}
    fi
    
    local shadowtls_password=""
    local shadowtls_sni="www.analog.com"
    if [ "$use_shadowtls" == "true" ]; then
        shadowtls_password=$(${SINGBOX_BIN} generate rand --hex 16)
        read -p "请输入 ShadowTLS 伪装白名单域名 (默认: www.analog.com): " custom_sni
        shadowtls_sni=${custom_sni:-www.analog.com}
    fi

    local tag="${name_prefix}-in-${port}"
    local yaml_ip="$node_ip"
    local link_ip="$node_ip"; [[ "$node_ip" == *":"* ]] && link_ip="[$node_ip]"

    # 根据是否启用 Multiplex 或 ShadowTLS 生成不同配置
    local inbound_json=""
    local shadowtls_inner_tag=""
    local jq_modify_expr=".inbounds += [$inbound_json] | .inbounds |= unique_by(.tag)"
    
    if [ "$use_shadowtls" == "true" ]; then
        local ss_tag="${tag}-ss"
        shadowtls_inner_tag="$ss_tag"
        inbound_json=$(jq -n --arg t "$tag" --arg st "$ss_tag" --arg p "$port" --arg m "$method" --arg pw "$password" --arg spw "$shadowtls_password" --arg sni "$shadowtls_sni" \
            '[
                {
                    "type": "shadowtls",
                    "tag": $t,
                    "listen": "::",
                    "listen_port": ($p|tonumber),
                    "version": 3,
                    "users": [
                        {
                            "password": $spw
                        }
                    ],
                    "handshake": {
                        "server": $sni,
                        "server_port": 443
                    },
                    "detour": $st
                },
                {
                    "type": "shadowsocks",
                    "tag": $st,
                    "method": $m,
                    "password": $pw
                }
            ]')
        jq_modify_expr=".inbounds += $inbound_json | .inbounds |= unique_by(.tag)"
    elif [ "$use_multiplex" == "true" ]; then
        # 带 Multiplex + Padding 的配置
        inbound_json=$(jq -n --arg t "$tag" --arg p "$port" --arg m "$method" --arg pw "$password" \
            '{
                "type": "shadowsocks",
                "tag": $t,
                "listen": "::",
                "listen_port": ($p|tonumber),
                "method": $m,
                "password": $pw,
                "multiplex": {
                    "enabled": true,
                    "padding": true
                }
            }')
        jq_modify_expr=".inbounds += [$inbound_json] | .inbounds |= unique_by(.tag)"
    else
        # 标准配置
        inbound_json=$(jq -n --arg t "$tag" --arg p "$port" --arg m "$method" --arg pw "$password" \
            '{
                "type": "shadowsocks",
                "tag": $t,
                "listen": "::",
                "listen_port": ($p|tonumber),
                "method": $m,
                "password": $pw
            }')
        jq_modify_expr=".inbounds += [$inbound_json] | .inbounds |= unique_by(.tag)"
    fi
    _atomic_modify_json "$CONFIG_FILE" "$jq_modify_expr" || return 1

    # YAML 配置也需要根据特定状态生成
    local proxy_json=""
    if [ "$use_shadowtls" == "true" ]; then
        proxy_json=$(jq -n --arg n "$name" --arg s "$yaml_ip" --arg p "$port" --arg m "$method" --arg pw "$password" --arg spw "$shadowtls_password" --arg sni "$shadowtls_sni" \
            '{
                "name": $n,
                "type": "ss",
                "server": $s,
                "port": ($p|tonumber),
                "cipher": $m,
                "password": $pw,
                "plugin": "shadow-tls",
                "plugin-opts": {
                    "host": $sni,
                    "password": $spw,
                    "version": 3
                }
            }')
    elif [ "$use_multiplex" == "true" ]; then
        proxy_json=$(jq -n --arg n "$name" --arg s "$yaml_ip" --arg p "$port" --arg m "$method" --arg pw "$password" \
            '{
                "name": $n,
                "type": "ss",
                "server": $s,
                "port": ($p|tonumber),
                "cipher": $m,
                "password": $pw,
                "smux": {
                    "enabled": true,
                    "padding": true
                }
            }')
    else
        proxy_json=$(jq -n --arg n "$name" --arg s "$yaml_ip" --arg p "$port" --arg m "$method" --arg pw "$password" \
            '{
                "name": $n,
                "type": "ss",
                "server": $s,
                "port": ($p|tonumber),
                "cipher": $m,
                "password": $pw
            }')
    fi
    _add_node_to_yaml "$proxy_json" || { _rollback_main_node_creation "$tag"; return 1; }

    # ShadowTLS 没有标准单行分享链接，仍需记录归属和内外层关系，供
    # 查看、删除、改端口及“删除全部”进行精准管理。
    if [ "$use_shadowtls" = "true" ]; then
        _atomic_modify_json "$METADATA_FILE" '. + {($tag): ((.[$tag] // {}) + {name:$name, owner:"singbox-main", yaml:true, composite:"shadowtls", inner_tag:$inner})}' \
            --arg tag "$tag" --arg name "$name" --arg inner "$shadowtls_inner_tag" || return 1
    fi

    _success "Shadowsocks (${method}) 节点 [${name}] 添加成功!"
    if [ "$use_multiplex" == "true" ]; then
        _info "Multiplex + Padding 已启用，客户端需配置对应选项"
    fi
    if [ "$use_shadowtls" == "true" ]; then
        _show_node_link "shadowsocks-shadowtls" "$name" "$link_ip" "$port" "$tag" "$method" "$password" "$shadowtls_password" "$shadowtls_sni" || return 1
    else
        _show_node_link "shadowsocks" "$name" "$link_ip" "$port" "$tag" "$method" "$password" || return 1
    fi
    return 0
}

_view_nodes() {
    local primary_nodes
    primary_nodes=$(_list_main_primary_inbounds)
    if [ -z "$primary_nodes" ]; then _warning "当前还没有任何节点，请先通过主菜单 [1] 添加节点。"; return; fi

    local node_count
    node_count=$(printf '%s\n' "$primary_nodes" | awk 'NF {count++} END {print count+0}')
    _info "--- 当前 Clash/Mihomo 节点列表 (共 ${node_count} 个) ---"
    _info "Clash 完整配置文件路径: ${CLASH_YAML_FILE}"
    local scp_ip
    scp_ip=$(_get_public_ip)
    if [ -n "$scp_ip" ]; then
        local scp_host="$scp_ip"
        [[ "$scp_ip" == *":"* ]] && scp_host="[${scp_ip}]"
        _info "本机直接拉取命令: scp root@${scp_host}:${CLASH_YAML_FILE} ./clash.yaml"
    fi

    # 每个进程使用独立临时文件，避免并发查看互相覆盖。
    local links_tmp
    links_tmp=$(mktemp /tmp/singbox_links.XXXXXX) || { _error "无法创建临时订阅文件。"; return 1; }
    VIEW_LINKS_TMP="$links_tmp"
    
    # [资源优化] 传递紧凑 JSON，循环内用单次 jq 提取 tag/type/port (3次→1次)
    while IFS= read -r node; do
        local _base_fields
        _base_fields=$(echo "$node" | jq -r '[.tag, .type, (.listen_port|tostring)] | @tsv')
        local tag type port
        IFS=$'\t' read -r tag type port <<< "$_base_fields"
        
        local proxy_name_to_find=$(_find_proxy_name "$port" "$type" "$tag")
        local meta_name=$(jq -r --arg t "$tag" '.[$t].name // empty' "$METADATA_FILE" 2>/dev/null)
        local display_name=${proxy_name_to_find:-${meta_name:-$tag}}

        local display_server=$(_get_proxy_field "$proxy_name_to_find" ".server")
        local display_ip=$(echo "$display_server" | tr -d '[]')
        local link_ip="$display_ip"; [[ "$display_ip" == *":"* ]] && link_ip="[$display_ip]"
        
        echo "-------------------------------------"
        _info " 节点: ${display_name}"
        local url=""
        url=$(jq -r --arg t "$tag" '.[$t].share_link // empty' "$METADATA_FILE")
        
        if [ -n "$url" ] && [ "$url" != "null" ]; then
            : # 直接使用持久化链接
        else
            case "$type" in
            "vless")
                local _vless_fields
                _vless_fields=$(echo "$node" | jq -r '[.users[0].uuid, (.users[0].flow // ""), (.tls.reality.enabled // false | tostring), (.transport.type // ""), (.tls.enabled // false | tostring), (.tls.server_name // .tls.reality.handshake.server // "www.analog.com"), (.tls.certificate_path // ""), (.transport.path // ""), (.transport.service_name // "")] | join("\u001f")')
                IFS=$'\x1f' read -r uuid flow is_reality transport_type tls_enabled tls_sn cert_path ws_path grpc_service_name <<< "$_vless_fields"
                
                if [ "$is_reality" == "true" ] && [ "$transport_type" != "xhttp" ] && [ -z "$flow" ]; then
                    flow="xtls-rprx-vision"
                fi
                
                if [ "$is_reality" == "true" ] && [ "$transport_type" == "xhttp" ]; then
                    local pk=$(jq -r --arg t "$tag" '.[$t].publicKey // empty' "$METADATA_FILE")
                    local sid=$(jq -r --arg t "$tag" '.[$t].shortId // empty' "$METADATA_FILE")
                    local sn="$tls_sn"
                    local xhttp_path="$ws_path"
                    [ -n "$xhttp_path" ] || xhttp_path="/"
                    url="vless://${uuid}@${link_ip}:${port}?security=reality&encryption=none&pbk=$(_url_encode "${pk}")&fp=chrome&type=xhttp&mode=stream-one&path=$(_url_encode "$xhttp_path")&sni=$(_url_encode "$sn")&sid=${sid}&support-x25519mlkem768=true#$(_url_encode "$display_name")"
                elif [ "$is_reality" == "true" ]; then
                    local pk=$(jq -r --arg t "$tag" '.[$t].publicKey // empty' "$METADATA_FILE")
                    local sid=$(jq -r --arg t "$tag" '.[$t].shortId // empty' "$METADATA_FILE")
                    local sn="$tls_sn"
                    local fp="chrome"
                    url="vless://${uuid}@${link_ip}:${port}?security=reality&encryption=none&pbk=$(_url_encode "${pk}")&fp=${fp}&type=tcp&flow=${flow}&sni=${sn}&sid=${sid}&support-x25519mlkem768=true#$(_url_encode "$display_name")"
                elif [ "$transport_type" == "xhttp" ] && [ "$tls_enabled" == "true" ]; then
                    local sn="$tls_sn"
                    local xhttp_path="$ws_path"
                    [ -n "$xhttp_path" ] || xhttp_path="/"
                    local skip_verify=$(_get_proxy_field "$proxy_name_to_find" '."skip-cert-verify"')
                    local insecure_param=$(_tls_insecure_params "$skip_verify" "$cert_path")
                    url="vless://${uuid}@${link_ip}:${port}?security=tls&encryption=none&type=xhttp&mode=stream-one&path=$(_url_encode "$xhttp_path")&host=$(_url_encode "$sn")&sni=$(_url_encode "$sn")&fp=chrome&alpn=h2${insecure_param}#$(_url_encode "$display_name")"
                elif [ "$transport_type" == "ws" ]; then
                    local sn="$tls_sn"
                    [ -z "$sn" ] || [ "$sn" == "null" ] && sn=$(_get_proxy_field "$proxy_name_to_find" ".servername")
                    url="vless://${uuid}@${link_ip}:${port}?security=tls&encryption=none&type=ws&host=${sn}&path=$(_url_encode "$ws_path")&sni=${sn}#$(_url_encode "$display_name")"
                elif [ "$transport_type" == "grpc" ]; then
                    local sn="$tls_sn"
                    [ -z "$sn" ] || [ "$sn" == "null" ] && sn=$(_get_proxy_field "$proxy_name_to_find" ".servername")
                    [ -z "$sn" ] || [ "$sn" == "null" ] && sn="$DEFAULT_SNI"
                    local svc="$grpc_service_name"
                    if [ -z "$svc" ] || [ "$svc" == "null" ]; then
                        svc=$(_get_proxy_field "$proxy_name_to_find" '.["grpc-opts"]["grpc-service-name"]')
                    fi
                    [ -z "$svc" ] || [ "$svc" == "null" ] && svc="grpc"
                    local skip_verify=$(_get_proxy_field "$proxy_name_to_find" '.["skip-cert-verify"]')
                    local insecure_param=$(_tls_insecure_params "$skip_verify" "$cert_path")
                    url="vless://${uuid}@${link_ip}:${port}?security=tls&encryption=none&type=grpc&serviceName=$(_url_encode "$svc")&sni=${sn}${insecure_param}#$(_url_encode "$display_name")"
                elif [ "$tls_enabled" == "true" ]; then
                    local sn="$tls_sn"
                    url="vless://${uuid}@${link_ip}:${port}?security=tls&encryption=none&type=tcp&sni=${sn}#$(_url_encode "$display_name")"
                else
                    url="vless://${uuid}@${link_ip}:${port}?encryption=none&type=tcp#$(_url_encode "$display_name")"
                fi
                ;;
            "trojan")
                local _trojan_fields
                _trojan_fields=$(echo "$node" | jq -r '[.users[0].password, (.transport.type // ""), (.transport.path // "")] | @tsv')
                local password transport_type ws_path
                IFS=$'\t' read -r password transport_type ws_path <<< "$_trojan_fields"
                
                if [ "$transport_type" == "ws" ]; then
                    local sn=$(_get_proxy_field "$proxy_name_to_find" ".sni")
                    url="trojan://${password}@${link_ip}:${port}?security=tls&type=ws&host=${sn}&path=$(_url_encode "$ws_path")&sni=${sn}#$(_url_encode "$display_name")"
                else
                    local sn=$(_get_proxy_field "$proxy_name_to_find" ".sni")
                    url="trojan://${password}@${link_ip}:${port}?security=tls&type=tcp&sni=${sn}#$(_url_encode "$display_name")"
                fi
                ;;
            "hysteria2")
                local pw sn
                IFS=$'\t' read -r pw sn <<< "$(echo "$node" | jq -r '[.users[0].password, (.tls.server_name // "")] | @tsv')"
                [ -z "$sn" ] || [ "$sn" == "null" ] && sn=$(_get_proxy_field "$proxy_name_to_find" ".sni")
                local op=$(jq -r --arg t "$tag" '.[$t].obfsPassword // empty' "$METADATA_FILE")
                local hop=$(jq -r --arg t "$tag" '.[$t].portHopping // empty' "$METADATA_FILE")
                local obfs_param=""; [[ -n "$op" && "$op" != "null" ]] && obfs_param="&obfs=salamander&obfs-password=$(_url_encode "${op}")"
                local hop_param=""; [[ -n "$hop" && "$hop" != "null" ]] && hop_param="&mport=${hop}&ports=${hop}"
                url="hysteria2://${pw}@${link_ip}:${port}?sni=${sn}&insecure=1${obfs_param}${hop_param}#$(_url_encode "$display_name")"
                ;;
            "tuic")
                local uuid pw
                IFS=$'\t' read -r uuid pw <<< "$(echo "$node" | jq -r '[.users[0].uuid, .users[0].password] | @tsv')"
                local sn=$(_get_proxy_field "$proxy_name_to_find" ".sni")
                url="tuic://${uuid}:${pw}@${link_ip}:${port}?sni=${sn}&alpn=h3&congestion_control=bbr&udp_relay_mode=native&allow_insecure=1#$(_url_encode "$display_name")"
                ;;
            "anytls")
                local pw sn
                IFS=$'\t' read -r pw sn <<< "$(echo "$node" | jq -r '[.users[0].password, (.tls.server_name // "www.analog.com")] | @tsv')"
                local skip_verify=$(_get_proxy_field "$proxy_name_to_find" '."skip-cert-verify"')
                local insecure_param=""
                if [ "$skip_verify" == "true" ]; then
                    insecure_param="&insecure=1"
                fi
                url="anytls://${pw}@${link_ip}:${port}?security=tls&sni=${sn}${insecure_param}&type=tcp#$(_url_encode "$display_name")"
                ;;
            "shadowsocks")
                local method password
                IFS=$'\t' read -r method password <<< "$(echo "$node" | jq -r '[.method, .password] | @tsv')"
                url="ss://$(_url_encode "${method}:${password}")@${link_ip}:${port}#$(_url_encode "$display_name")"
                ;;
        esac
        fi
        [ -n "$url" ] && echo -e "  ${YELLOW}分享链接:${NC} ${url}"
        [ -n "$url" ] && echo "$url" >> "$links_tmp"
    done <<< "$primary_nodes"
    echo "-------------------------------------"
    echo ""
    echo -e "  ${CYAN}【导出 Clash / 订阅选项】${NC}"
    echo -e "    ${GREEN}[1]${NC} 输出 Clash/Mihomo 节点片段 (仅 proxies，方便粘贴到自定义模板)"
    echo -e "    ${GREEN}[2]${NC} 输出完整 Clash/Mihomo 配置 (clash.yaml)"
    echo -e "    ${GREEN}[3]${NC} 输出聚合 Base64 订阅链接"
    echo -e "    ${YELLOW}[0]${NC} 返回"
    local export_opt
    read -r -p "  请选择 [0-3] (默认 0): " export_opt
    case "${export_opt:-0}" in
        1)
            echo ""
            _info "=== Clash/Mihomo proxies 节点片段 ==="
            if [ -s "$CLASH_JSON_FILE" ]; then
                jq '{proxies: (.proxies // [])}' "$CLASH_JSON_FILE" | _json_to_yaml
            else
                _error "未找到有效的 ${CLASH_JSON_FILE}。"
            fi
            ;;
        2)
            echo ""
            _info "=== 完整 Clash/Mihomo 配置 (${CLASH_YAML_FILE}) ==="
            if [ -s "$CLASH_YAML_FILE" ]; then
                cat "$CLASH_YAML_FILE"
            else
                _error "未找到 ${CLASH_YAML_FILE}。"
            fi
            ;;
        3)
            if [ -s "$links_tmp" ]; then
                echo ""
                _info "=== 聚合 Base64 订阅 ==="
                local base64_result
                base64_result=$(base64 < "$links_tmp" | tr -d '\n')
                echo -e "${CYAN}${base64_result}${NC}"
                echo ""
                _success "可直接复制上方内容导入客户端"
            else
                _warn "当前没有可编码的分享链接。"
            fi
            ;;
    esac
    rm -f -- "$links_tmp"
    VIEW_LINKS_TMP=""
}

_restore_full_transaction_snapshot() {
    local backup_dir="$1" restart_required="$2" context="$3"
    local restore_rc=0
    if ! _main_create_tx_restore "$backup_dir" "$restart_required"; then
        restore_rc=1
    fi
    if [ "$restore_rc" -eq 0 ]; then
        rm -rf -- "$backup_dir" || _warn "事务已恢复，但快照目录清理失败: $backup_dir"
        _error "${context}未提交，已恢复操作前的配置、凭据与 nftables 状态。"
    else
        _error "${context}失败且回滚不完整，请立即检查配置、凭据、服务与 nftables。"
        _error "为便于人工恢复，事务快照已保留: $backup_dir"
    fi
    return "$restore_rc"
}

_rollback_port_modify_state() {
    local backup_dir="$1" restart_required="$2"
    _restore_full_transaction_snapshot "$backup_dir" "$restart_required" "端口修改"
}

_delete_one_main_node_locked() (
    local tag="$1" type="$2" port="$3" display_name="$4" proxy_name="$5"
    _is_argo_inbound_tag "$tag" && { _error "Argo 内部节点受保护，请使用 Argo 菜单管理。"; return 1; }
    _validate_protected_yaml_metadata || return 1

    local node_count node_json node_fields
    node_count=$(jq -r --arg tag "$tag" '[.inbounds[]? | select(.tag == $tag)] | length' "$CONFIG_FILE" 2>/dev/null) || return 1
    [ "$node_count" = "1" ] || { _error "节点已不存在或 tag 不唯一，可能已被其他操作修改。"; return 1; }
    node_json=$(jq -c --arg tag "$tag" '.inbounds[]? | select(.tag == $tag)' "$CONFIG_FILE" 2>/dev/null) || return 1
    local actual_type actual_port
    node_fields=$(printf '%s' "$node_json" | jq -r '[.type // "", (.listen_port // "" | tostring)] | @tsv') || return 1
    IFS=$'\t' read -r actual_type actual_port <<< "$node_fields"
    if [ "$actual_type" != "$type" ] || [ "$actual_port" != "$port" ]; then
        _error "节点状态在选择后已变化，已取消删除，请重新选择。"
        return 1
    fi
    proxy_name=$(_find_proxy_name "$actual_port" "$actual_type" "$tag")

    local detour cert_path key_path node_metadata node_type outbound_tag
    detour=$(printf '%s' "$node_json" | jq -r 'if .type == "shadowtls" then (.detour // "") else "" end')
    if [ "$actual_type" = "shadowtls" ]; then
        [ -n "$detour" ] || { _error "ShadowTLS 外层缺少 detour，拒绝删除。"; return 1; }
        [ "$(jq -r --arg tag "$detour" '[.inbounds[]? | select(.tag == $tag)] | length' "$CONFIG_FILE" 2>/dev/null)" = "1" ] || {
            _error "ShadowTLS 内层状态异常，拒绝删除以避免误伤。"
            return 1
        }
    fi
    cert_path=$(printf '%s' "$node_json" | jq -r '.tls.certificate_path // empty')
    key_path=$(printf '%s' "$node_json" | jq -r '.tls.key_path // empty')
    node_metadata=$(jq -c --arg tag "$tag" '.[$tag] // {}' "$METADATA_FILE" 2>/dev/null) || return 1
    node_type=$(printf '%s' "$node_metadata" | jq -r '.type // empty') || return 1
    outbound_tag=$(jq -r --arg inbound "$tag" '[.route.rules[]? | select(.inbound == $inbound) | .outbound // empty][0] // empty' "$CONFIG_FILE" 2>/dev/null) || return 1

    local backup_dir
    backup_dir=$(mktemp -d /tmp/.singbox-delete.XXXXXX) || return 1
    if ! _main_create_tx_snapshot "$backup_dir"; then
        _error "无法完整创建删除事务快照，操作尚未开始。"
        rm -rf -- "$backup_dir"
        return 1
    fi
    local delete_committed=0 delete_restart_attempted=0
    trap 'delete_rc=$?; trap - EXIT INT TERM; if [ "$delete_committed" -ne 1 ]; then if ! _restore_full_transaction_snapshot "$backup_dir" "$delete_restart_attempted" "节点删除"; then delete_rc=1; fi; fi; exit "$delete_rc"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if ! _atomic_modify_json "$CONFIG_FILE" '
        .inbounds |= map(select(
            .tag != $tag and .tag != $detour and (((.tag // "") | startswith($tag + "-hop-")) | not)
        ))
        | .route = (.route // {"rules":[]})
        | .route.rules = ((.route.rules // []) | map(select(.inbound != $tag)))
        | if $remove_outbound and $outbound != "" then .outbounds = ((.outbounds // []) | map(select(.tag != $outbound))) else . end
    ' --arg tag "$tag" --arg detour "$detour" --arg outbound "$outbound_tag" --argjson remove_outbound "$([ "$node_type" = "third-party-adapter" ] && echo true || echo false)"; then
        return 1
    fi
    _atomic_modify_json "$METADATA_FILE" 'del(.[$tag], .[$detour])' --arg tag "$tag" --arg detour "$detour" || {
        return 1
    }

    if [ -n "$proxy_name" ] && ! _is_protected_yaml_name "$proxy_name"; then
        _remove_node_from_yaml "$proxy_name" || {
            return 1
        }
    elif [ -n "$proxy_name" ]; then
        _warn "同名代理仍被 Argo/Xray/中转引用，已保留共享 YAML 条目: $proxy_name"
    fi

    local check_result
    if ! check_result=$(_check_combined_config_files "$SINGBOX_BIN" "$CONFIG_FILE" 2>&1); then
        _error "删除后的配置校验失败，已回滚："
        echo "$check_result"
        return 1
    fi
    local port_hopping port_hopping_mode
    port_hopping=$(printf '%s' "$node_metadata" | jq -r '.portHopping // empty')
    port_hopping_mode=$(printf '%s' "$node_metadata" | jq -r '.portHoppingMode // empty')
    if [ -n "$port_hopping" ] && [ "$port_hopping_mode" != "native" ]; then
        if [ ! -f "${backup_dir}/nft.available" ]; then
            _error "无法快照 nftables 状态，拒绝删除使用 nftables 端口跳跃的节点。"
            return 1
        fi
        if ! _nft_apply_redirect_rule delete "${port_hopping%-*}" "${port_hopping#*-}" "$port" "singboxlite-hy2-hop-${tag}" \
            || ! _save_nftables_rules; then
            _error "删除节点的 nftables 跳跃规则失败，正在回滚完整删除事务。"
            return 1
        fi
    fi
    delete_restart_attempted=1
    if ! _manage_service restart; then
        _error "服务重启失败，正在恢复删除前状态。"
        return 1
    fi
    _safe_remove_main_credential "$cert_path"
    _safe_remove_main_credential "$key_path"
    delete_committed=1
    trap - EXIT INT TERM
    rm -rf -- "$backup_dir" || _warn "删除事务快照目录清理失败: $backup_dir"
    _success "节点 ${display_name} 已删除！"
)

_delete_all_main_nodes_locked() (
    _validate_protected_yaml_metadata || return 1
    local primary_nodes
    primary_nodes=$(_list_main_primary_inbounds)
    [ -n "$primary_nodes" ] || { _warning "没有可删除的主 sing-box 节点。"; return 0; }

    local backup_dir names_file credential_paths_file hop_file
    backup_dir=$(mktemp -d /tmp/.singbox-delete-all.XXXXXX) || return 1
    if ! _main_create_tx_snapshot "$backup_dir"; then
        _error "无法完整创建批量删除事务快照，操作尚未开始。"
        rm -rf -- "$backup_dir"
        return 1
    fi
    local delete_all_committed=0 delete_all_restart_attempted=0
    trap 'delete_all_rc=$?; trap - EXIT INT TERM; if [ "$delete_all_committed" -ne 1 ]; then if ! _restore_full_transaction_snapshot "$backup_dir" "$delete_all_restart_attempted" "批量删除"; then delete_all_rc=1; fi; fi; exit "$delete_all_rc"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    names_file="$backup_dir/names"
    credential_paths_file="$backup_dir/credential-paths"
    hop_file="$backup_dir/hops"
    if ! : > "$names_file" || ! : > "$credential_paths_file" || ! : > "$hop_file"; then
        return 1
    fi

    local node node_fields tag type port proxy_name cert key
    while IFS= read -r node; do
        [ -n "$node" ] || continue
        node_fields=$(printf '%s' "$node" | jq -r '[.tag,.type,(.listen_port|tostring),(.tls.certificate_path // ""),(.tls.key_path // "")] | @tsv') || return 1
        IFS=$'\t' read -r tag type port cert key <<< "$node_fields"
        proxy_name=$(_find_proxy_name "$port" "$type" "$tag")
        if [ -n "$proxy_name" ]; then printf '%s\n' "$proxy_name" >> "$names_file" || return 1; fi
        if [ -n "$cert" ]; then printf '%s\n' "$cert" >> "$credential_paths_file" || return 1; fi
        if [ -n "$key" ]; then printf '%s\n' "$key" >> "$credential_paths_file" || return 1; fi
    done <<< "$primary_nodes"
    if ! jq -r 'to_entries[]? | select(.value.portHopping) | [.key,.value.portHopping,(.value.portHoppingMode // "")] | @tsv' "$METADATA_FILE" 2>/dev/null > "$hop_file"; then
        return 1
    fi

    if ! _atomic_modify_json "$CONFIG_FILE" '
        .inbounds = []
        | .route = (.route // {"rules":[],"final":"direct"})
        | .route.rules = []
    '; then
        return 1
    fi
    _atomic_modify_json "$METADATA_FILE" '{}' || {
        return 1
    }

    sort -u "$names_file" | while IFS= read -r proxy_name; do
        [ -n "$proxy_name" ] || continue
        _remove_node_from_yaml "$proxy_name" || exit 1
    done
    local yaml_pipeline_status=("${PIPESTATUS[@]}")
    if [ "${yaml_pipeline_status[0]:-1}" -ne 0 ] || [ "${yaml_pipeline_status[1]:-1}" -ne 0 ]; then
        return 1
    fi

    local check_result
    if ! check_result=$(_check_combined_config_files "$SINGBOX_BIN" "$CONFIG_FILE" 2>&1); then
        _error "批量删除后的配置校验失败，已回滚："
        echo "$check_result"
        return 1
    fi

    local nft_cleanup_needed=0 nft_cleanup_failed=0
    while IFS=$'\t' read -r tag hop hop_mode; do
        [ -n "$tag" ] && [ -n "$hop" ] || continue
        if [ "$hop_mode" != "native" ]; then
            local target_port
            target_port=$(printf '%s' "$tag" | grep -oE '[0-9]+$')
            nft_cleanup_needed=1
            if [ ! -f "${backup_dir}/nft.available" ]; then
                nft_cleanup_failed=1
                break
            fi
            _nft_apply_redirect_rule delete "${hop%-*}" "${hop#*-}" "$target_port" "singboxlite-hy2-hop-${tag}" || {
                nft_cleanup_failed=1
                break
            }
        fi
    done < "$hop_file"
    if [ "$nft_cleanup_failed" -ne 0 ] || { [ "$nft_cleanup_needed" -eq 1 ] && ! _save_nftables_rules; }; then
        _error "批量删除 nftables 跳跃规则失败，正在回滚完整事务。"
        return 1
    fi

    delete_all_restart_attempted=1
    if ! _manage_service restart; then
        _error "服务重启失败，已恢复删除前状态。"
        return 1
    fi

    sort -u "$credential_paths_file" | while IFS= read -r path; do _safe_remove_main_credential "$path"; done
    delete_all_committed=1
    trap - EXIT INT TERM
    rm -rf -- "$backup_dir" || _warn "批量删除事务快照目录清理失败: $backup_dir"
    _success "所有节点已全部删除。"
)

_delete_node() {
    local primary_nodes
    primary_nodes=$(_list_main_primary_inbounds)
    if [ -z "$primary_nodes" ]; then _warning "当前没有可由主节点菜单删除的节点。"; return; fi
    _info "--- 节点删除 ---"

    local inbound_tags=() inbound_ports=() inbound_types=() display_names=() proxy_names=()
    local i=1 node tag type port proxy_name meta_name display_name
    while IFS= read -r node; do
        [ -n "$node" ] || continue
        IFS=$'\t' read -r tag type port <<< "$(printf '%s' "$node" | jq -r '[.tag,.type,(.listen_port|tostring)] | @tsv')"
        proxy_name=$(_find_proxy_name "$port" "$type" "$tag")
        meta_name=$(jq -r --arg tag "$tag" '.[$tag].name // empty' "$METADATA_FILE" 2>/dev/null)
        display_name=${proxy_name:-${meta_name:-$tag}}
        inbound_tags+=("$tag"); inbound_ports+=("$port"); inbound_types+=("$type")
        display_names+=("$display_name"); proxy_names+=("$proxy_name")
        echo -e "  ${CYAN}$i)${NC} ${display_name} (${YELLOW}${type}${NC}) @ ${port}"
        ((i++))
    done <<< "$primary_nodes"

    echo ""
    echo -e "  ${RED}99)${NC} 删除所有节点"
    local num
    read -p "请输入要删除的节点编号 (输入 0 返回): " num
    [[ "$num" =~ ^[0-9]+$ ]] || return
    [ "$num" -eq 0 ] && return
    if [ "$num" -eq 99 ]; then
        local confirm_all
        read -p "$(echo -e ${RED}"确定删除所有主 sing-box 节点? 输入 yes 确认: "${NC})" confirm_all
        [ "$confirm_all" = "yes" ] || { _info "删除已取消。"; return; }
        _with_state_lock _delete_all_main_nodes_locked
        return
    fi
    local count=${#inbound_tags[@]}
    [ "$num" -le "$count" ] || { _error "编号超出范围。"; return; }
    local index=$((num - 1)) confirm
    read -p "$(echo -e ${YELLOW}"确定要删除节点 ${display_names[$index]} 吗? (y/N): "${NC})" confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || { _info "删除已取消。"; return; }
    _with_state_lock _delete_one_main_node_locked \
        "${inbound_tags[$index]}" "${inbound_types[$index]}" "${inbound_ports[$index]}" \
        "${display_names[$index]}" "${proxy_names[$index]}"
}

_check_config() {
    _info "正在检查 config.json..."
    local result
    if result=$(_check_combined_config_files "$SINGBOX_BIN" "$CONFIG_FILE" 2>&1); then
        _success "config.json 配置校验通过。"
        return 0
    else
        _error "配置检查失败:"
        echo "$result"
        return 1
    fi
}

_apply_dns_config() {
    _with_state_lock _apply_dns_config_locked "$@"
}

_apply_dns_config_locked() {
    local dns_address="$1"
    local dns_strategy="$2"
    local tmp_file backup_file check_result
    tmp_file=$(mktemp "${CONFIG_FILE}.dns.tmp.XXXXXX") || return 1
    backup_file=$(mktemp "${CONFIG_FILE}.dns.bak.XXXXXX") || { rm -f "$tmp_file"; return 1; }

    local new_dns
    new_dns=$(_build_dns_config_json "$dns_address" "$dns_strategy") || {
        _error "DNS 地址格式不受支持。"
        rm -f "$tmp_file" "$backup_file"
        return 1
    }
    if ! jq --argjson dns "$new_dns" --arg strategy "$dns_strategy" '
        .dns = $dns
        | .route = (.route // {"rules":[]})
        | .route.default_domain_resolver = {"server":"dns-local","strategy":$strategy}
    ' "$CONFIG_FILE" > "$tmp_file"; then
        _error "生成 DNS 配置失败。"
        rm -f "$tmp_file" "$backup_file"
        return 1
    fi

    if ! check_result=$(_check_combined_config_files "$SINGBOX_BIN" "$tmp_file" 2>&1); then
        _error "新的 DNS 配置未通过校验，原配置未修改："
        echo "$check_result"
        rm -f "$tmp_file" "$backup_file"
        return 1
    fi

    chmod 600 "$tmp_file" 2>/dev/null || true
    if ! cp -p "$CONFIG_FILE" "$backup_file" || ! mv -f "$tmp_file" "$CONFIG_FILE"; then
        _error "保存 DNS 配置失败。"
        rm -f "$tmp_file" "$backup_file"
        return 1
    fi
    chmod 600 "$CONFIG_FILE" 2>/dev/null || true

    if ! _manage_service restart; then
        _error "DNS 修改后服务重启失败，正在回滚。"
        mv -f "$backup_file" "$CONFIG_FILE"
        _manage_service restart >/dev/null 2>&1 || true
        return 1
    fi
    rm -f "$backup_file"
    _success "DNS 配置已保存并通过校验（临时备份已清理）。"
}

_dns_config_menu() {
    local current_address current_strategy choice dns_address dns_strategy

    while true; do
        current_address=$(jq -r '
            (.dns.servers[]? | select(.tag == "dns-local")) as $s
            | if $s.type == "local" then "local"
              elif $s.type == "https" then "https://" + $s.server + (if ($s.server_port // 443) == 443 then "" else ":" + ($s.server_port|tostring) end) + ($s.path // "/dns-query")
              elif $s.type == "tls" then "tls://" + $s.server + (if ($s.server_port // 853) == 853 then "" else ":" + ($s.server_port|tostring) end)
              elif ($s.type == "tcp" or $s.type == "udp") then $s.type + "://" + $s.server + (if ($s.server_port // 53) == 53 then "" else ":" + ($s.server_port|tostring) end)
              else "未设置" end
        ' "$CONFIG_FILE" 2>/dev/null)
        current_strategy=$(jq -r '.dns.strategy // "prefer_ipv4"' "$CONFIG_FILE" 2>/dev/null)
        [ -z "$current_address" ] || [ "$current_address" = "null" ] && current_address="未设置"
        [ -z "$current_strategy" ] || [ "$current_strategy" = "null" ] && current_strategy="prefer_ipv4"

        clear
        echo -e "${CYAN}"
        echo "  ╔═══════════════════════════════════════╗"
        echo "  ║          sing-box DNS 设置            ║"
        echo "  ╚═══════════════════════════════════════╝"
        echo -e "${NC}"
        echo -e "  当前 DNS:  ${GREEN}${current_address}${NC}"
        echo -e "  当前策略:  ${GREEN}${current_strategy}${NC}"
        echo ""
        echo -e "    ${GREEN}[1]${NC} 系统 DNS（local）"
        echo -e "    ${GREEN}[2]${NC} 阿里 DNS（DoH）"
        echo -e "    ${GREEN}[3]${NC} 腾讯 DNSPod（DoH）"
        echo -e "    ${GREEN}[4]${NC} Cloudflare（DoH）"
        echo -e "    ${GREEN}[5]${NC} Google（DoH）"
        echo -e "    ${GREEN}[6]${NC} 自定义 DNS 地址"
        echo -e "    ${GREEN}[7]${NC} 修改域名解析策略"
        echo -e "    ${GREEN}[8]${NC} 查看完整 DNS 配置"
        echo ""
        echo -e "    ${YELLOW}[0]${NC} 返回主菜单"
        echo ""
        read -p "  请输入选项 [0-8]: " choice

        dns_address=""
        dns_strategy="$current_strategy"
        case "$choice" in
            1) dns_address="local" ;;
            2) dns_address="https://dns.alidns.com/dns-query" ;;
            3) dns_address="https://doh.pub/dns-query" ;;
            4) dns_address="https://1.1.1.1/dns-query" ;;
            5) dns_address="https://dns.google/dns-query" ;;
            6)
                echo ""
                echo "  支持 local、IP、udp://、tcp://、tls://、https:// 等 sing-box DNS 地址。"
                read -r -p "  请输入 DNS 地址（留空取消）: " dns_address
                [ -z "$dns_address" ] && continue
                if [[ "$dns_address" =~ [[:space:]] ]]; then
                    _error "DNS 地址不能包含空白字符。"
                    _read_continue_key "按回车继续..."
                    continue
                fi
                ;;
            7)
                echo ""
                echo "    1) prefer_ipv4（推荐，IPv4 优先）"
                echo "    2) prefer_ipv6（IPv6 优先）"
                echo "    3) ipv4_only（仅 IPv4）"
                echo "    4) ipv6_only（仅 IPv6）"
                read -p "  请选择解析策略 [1-4]: " strategy_choice
                case "$strategy_choice" in
                    1) dns_strategy="prefer_ipv4" ;;
                    2) dns_strategy="prefer_ipv6" ;;
                    3) dns_strategy="ipv4_only" ;;
                    4) dns_strategy="ipv6_only" ;;
                    *) _error "无效输入。"; _read_continue_key "按回车继续..."; continue ;;
                esac
                dns_address="$current_address"
                if [ "$dns_address" = "未设置" ]; then
                    dns_address="local"
                fi
                ;;
            8)
                echo ""
                jq '.dns' "$CONFIG_FILE" 2>/dev/null || _error "无法读取 DNS 配置。"
                echo ""
                _read_continue_key "按回车继续..."
                continue
                ;;
            0) return ;;
            *) _error "无效输入，请重试。"; _read_continue_key "按回车继续..."; continue ;;
        esac

        echo ""
        _info "准备设置 DNS 为 ${dns_address}，解析策略为 ${dns_strategy}。"
        read -r -p "  确认保存并重启 sing-box？[Y/n]: " confirm
        if [[ "$confirm" =~ ^[Nn]$ ]]; then
            continue
        fi
        _apply_dns_config "$dns_address" "$dns_strategy"
        echo ""
        _read_continue_key "按回车继续..."
    done
}

_detect_main_node_variant() {
    local tag="$1"
    jq -r --arg tag "$tag" '
        .inbounds[]? | select(.tag == $tag) |
        if .type == "vless" and (.tls.reality.enabled // false) and .transport.type == "xhttp" then "vless-xhttp-reality"
        elif .type == "vless" and (.tls.reality.enabled // false) then "vless-reality"
        elif .type == "vless" and (.tls.enabled // false) and .transport.type == "xhttp" then "vless-xhttp-tls"
        elif .type == "vless" and .transport.type == "ws" then "vless-ws-tls"
        elif .type == "vless" and .transport.type == "grpc" then "vless-grpc-tls"
        elif .type == "trojan" and .transport.type == "ws" then "trojan-ws-tls"
        elif .type == "anytls" then "anytls"
        elif .type == "hysteria2" then "hysteria2"
        elif .type == "tuic" then "tuic"
        elif .type == "shadowtls" then "shadowsocks-shadowtls"
        elif .type == "shadowsocks" then "shadowsocks"
        else "unsupported"
        end
    ' "$CONFIG_FILE" 2>/dev/null | head -n 1
}

_normalize_client_server() {
    local value="$1"
    value="${value#[}"
    value="${value%]}"
    printf '%s' "$value"
}

_legacy_link_server() {
    local link="$1" authority
    [ -n "$link" ] || return 1
    authority="${link#*://}"
    authority="${authority%%[/?#]*}"
    authority="${authority##*@}"
    if [[ "$authority" == \[*\]:* ]]; then
        authority="${authority#\[}"
        authority="${authority%%\]*}"
    else
        authority="${authority%:*}"
    fi
    [ -n "$authority" ] || return 1
    printf '%s' "$authority"
}

_validate_tls_key_pair() {
    local cert_path="$1" key_path="$2" cert_pub key_pub
    # ACME 客户端通常用符号链接指向续签后的实际证书；只要链接当前可解析为
    # 普通文件就应保留原路径，让后续续签无需再次修改节点。
    [ -f "$cert_path" ] || { _error "证书文件不存在或链接失效: $cert_path"; return 1; }
    [ -f "$key_path" ] || { _error "私钥文件不存在或链接失效: $key_path"; return 1; }
    openssl x509 -in "$cert_path" -noout >/dev/null 2>&1 || { _error "证书格式无效。"; return 1; }
    openssl pkey -in "$key_path" -noout >/dev/null 2>&1 || { _error "私钥格式无效或需要交互密码。"; return 1; }
    cert_pub=$(openssl x509 -in "$cert_path" -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null | openssl dgst -sha256 2>/dev/null) || return 1
    key_pub=$(openssl pkey -in "$key_path" -pubout -outform DER 2>/dev/null | openssl dgst -sha256 2>/dev/null) || return 1
    [ -n "$cert_pub" ] && [ "$cert_pub" = "$key_pub" ] || { _error "证书与私钥不匹配。"; return 1; }
}

# 以服务器配置和规范化元数据为唯一事实源，完整重建客户端 YAML 与分享链接。
_refresh_modified_node_artifacts() {
    local tag="$1" old_proxy_name="$2"
    local node variant port metadata name client_server share_link proxy_name
    node=$(jq -c --arg tag "$tag" '.inbounds[]? | select(.tag == $tag)' "$CONFIG_FILE" 2>/dev/null | head -n 1) || return 1
    [ -n "$node" ] || { _error "无法重建节点产物：节点不存在。"; return 1; }
    variant=$(_detect_main_node_variant "$tag")
    [ "$variant" != "unsupported" ] || { _error "暂不支持修改该节点类型。"; return 1; }
    port=$(printf '%s' "$node" | jq -r '.listen_port') || return 1
    metadata=$(jq -c --arg tag "$tag" '.[$tag] // {}' "$METADATA_FILE" 2>/dev/null) || return 1
    name=$(printf '%s' "$metadata" | jq -r '.name // empty')
    proxy_name="$old_proxy_name"
    if [ -z "$proxy_name" ]; then
        proxy_name=$(_find_proxy_name "$port" "$(printf '%s' "$node" | jq -r '.type')" "$tag")
    fi
    [ -n "$name" ] || name="$proxy_name"
    [ -n "$name" ] || name="$tag"
    client_server=$(printf '%s' "$metadata" | jq -r '.clientServer // empty')
    if [ -z "$client_server" ] && [ -n "$proxy_name" ]; then
        client_server=$(_get_proxy_field "$proxy_name" '.server // ""')
    fi
    if [ -z "$client_server" ]; then
        share_link=$(printf '%s' "$metadata" | jq -r '.share_link // empty')
        client_server=$(_legacy_link_server "$share_link" 2>/dev/null || true)
    fi
    [ -n "$client_server" ] || client_server=$(_get_public_ip)
    client_server=$(_normalize_client_server "$client_server")
    [ -n "$client_server" ] || { _error "无法确定客户端连接地址。"; return 1; }

    _atomic_modify_json "$METADATA_FILE" '
        . + {($tag): ((.[$tag] // {}) + {
            name:$name, owner:"singbox-main", variant:$variant, clientServer:$server
        } | if has("yaml") then . else .yaml = true end)}
    ' --arg tag "$tag" --arg name "$name" --arg variant "$variant" --arg server "$client_server" || return 1

    local yaml_enabled
    yaml_enabled=$(jq -r --arg tag "$tag" '.[$tag].yaml // true' "$METADATA_FILE" 2>/dev/null)
    if [ "$yaml_enabled" = "true" ]; then
        [ -n "$proxy_name" ] || { _error "找不到节点对应的 Clash 配置条目。"; return 1; }
        export OLD_NAME="$proxy_name" NEW_NAME="$name" NODE_SERVER="$client_server" NODE_PORT="$port"
        _atomic_modify_yaml "$CLASH_YAML_FILE" '
            (.proxies[] | select(.name == $ENV.OLD_NAME)) |=
                (.name = $ENV.NEW_NAME | .server = $ENV.NODE_SERVER | .port = ($ENV.NODE_PORT | tonumber))
            | (.["proxy-groups"][].proxies[] | select(. == $ENV.OLD_NAME)) = $ENV.NEW_NAME
        ' || return 1
        proxy_name="$name"
    fi

    local uuid password method sni public_key short_id cert_path key_path skip_verify
    local path service_name obfs_password hop up down inner_tag shadow_password
    case "$variant" in
        vless-reality)
            uuid=$(printf '%s' "$node" | jq -r '.users[0].uuid')
            sni=$(printf '%s' "$node" | jq -r '.tls.reality.handshake.server // .tls.server_name // empty')
            public_key=$(jq -r --arg tag "$tag" '.[$tag].publicKey // empty' "$METADATA_FILE")
            short_id=$(printf '%s' "$node" | jq -r '.tls.reality.short_id[0] // empty')
            [ -n "$public_key" ] || { _error "Reality 公钥元数据缺失，无法安全重建客户端配置。"; return 1; }
            if [ "$yaml_enabled" = "true" ]; then
                export NODE_UUID="$uuid" NODE_SNI="$sni" NODE_PUBLIC_KEY="$public_key" NODE_SHORT_ID="$short_id"
                _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= (.uuid = $ENV.NODE_UUID | .servername = $ENV.NODE_SNI | .["reality-opts"]["public-key"] = $ENV.NODE_PUBLIC_KEY | .["reality-opts"]["short-id"] = $ENV.NODE_SHORT_ID | .["reality-opts"]["support-x25519mlkem768"] = true)' || return 1
            fi
            _show_node_link "$variant" "$name" "$client_server" "$port" "$tag" "$uuid" "$sni" "$public_key" "$short_id" "xtls-rprx-vision" || return 1
            ;;
        vless-xhttp-reality)
            uuid=$(printf '%s' "$node" | jq -r '.users[0].uuid')
            sni=$(printf '%s' "$node" | jq -r '.tls.reality.handshake.server // .tls.server_name // empty')
            public_key=$(jq -r --arg tag "$tag" '.[$tag].publicKey // empty' "$METADATA_FILE")
            short_id=$(printf '%s' "$node" | jq -r '.tls.reality.short_id[0] // empty')
            path=$(printf '%s' "$node" | jq -r '.transport.path // "/"')
            [ -n "$public_key" ] || { _error "Reality 公钥元数据缺失，无法安全重建客户端配置。"; return 1; }
            if [ "$yaml_enabled" = "true" ]; then
                export NODE_UUID="$uuid" NODE_SNI="$sni" NODE_PUBLIC_KEY="$public_key" NODE_SHORT_ID="$short_id" NODE_PATH="$path"
                _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= (.uuid = $ENV.NODE_UUID | .servername = $ENV.NODE_SNI | .network = "xhttp" | .alpn = ["h2"] | .["client-fingerprint"] = "chrome" | del(.flow) | .["reality-opts"]["public-key"] = $ENV.NODE_PUBLIC_KEY | .["reality-opts"]["short-id"] = $ENV.NODE_SHORT_ID | .["reality-opts"]["support-x25519mlkem768"] = true | .["xhttp-opts"].path = $ENV.NODE_PATH | .["xhttp-opts"].mode = "stream-one")' || return 1
            fi
            _show_node_link "$variant" "$name" "$client_server" "$port" "$tag" "$uuid" "$sni" "$public_key" "$short_id" "$path" || return 1
            ;;
        vless-xhttp-tls)
            uuid=$(printf '%s' "$node" | jq -r '.users[0].uuid')
            sni=$(printf '%s' "$node" | jq -r '.tls.server_name // empty')
            cert_path=$(printf '%s' "$node" | jq -r '.tls.certificate_path // empty')
            key_path=$(printf '%s' "$node" | jq -r '.tls.key_path // empty')
            path=$(printf '%s' "$node" | jq -r '.transport.path // "/"')
            skip_verify=$(_get_proxy_field "$name" '."skip-cert-verify" // false')
            if [ "$yaml_enabled" = "true" ]; then
                export NODE_UUID="$uuid" NODE_SNI="$sni" NODE_PATH="$path" NODE_SKIP_VERIFY="$skip_verify"
                _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= (.uuid = $ENV.NODE_UUID | .servername = $ENV.NODE_SNI | .tls = true | .network = "xhttp" | .alpn = ["h2"] | .["client-fingerprint"] = "chrome" | ."skip-cert-verify" = ($ENV.NODE_SKIP_VERIFY == "true") | del(.flow) | del(.["reality-opts"]) | .["xhttp-opts"].path = $ENV.NODE_PATH | .["xhttp-opts"].mode = "stream-one" | .["xhttp-opts"].host = $ENV.NODE_SNI)' || return 1
            fi
            _show_node_link "$variant" "$name" "$client_server" "$port" "$tag" "$uuid" "$sni" "$path" "$skip_verify" "$cert_path" || return 1
            ;;
        vless-ws-tls|vless-grpc-tls)
            uuid=$(printf '%s' "$node" | jq -r '.users[0].uuid')
            sni=$(printf '%s' "$node" | jq -r '.tls.server_name // empty')
            cert_path=$(printf '%s' "$node" | jq -r '.tls.certificate_path // empty')
            key_path=$(printf '%s' "$node" | jq -r '.tls.key_path // empty')
            skip_verify=$(_get_proxy_field "$name" '.["skip-cert-verify"] // false')
            export NODE_UUID="$uuid" NODE_SNI="$sni" NODE_SKIP_VERIFY="$skip_verify"
            if [ "$variant" = "vless-ws-tls" ]; then
                path=$(printf '%s' "$node" | jq -r '.transport.path // "/"')
                export NODE_PATH="$path"
                _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= (.uuid = $ENV.NODE_UUID | .sni = $ENV.NODE_SNI | ."skip-cert-verify" = ($ENV.NODE_SKIP_VERIFY == "true") | .["ws-opts"].path = $ENV.NODE_PATH | .["ws-opts"].headers.Host = $ENV.NODE_SNI)' || return 1
                _show_node_link "$variant" "$name" "$client_server" "$port" "$tag" "$uuid" "$sni" "$path" "$skip_verify" "$cert_path" || return 1
            else
                service_name=$(printf '%s' "$node" | jq -r '.transport.service_name // empty')
                export NODE_SERVICE="$service_name"
                _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= (.uuid = $ENV.NODE_UUID | .servername = $ENV.NODE_SNI | ."skip-cert-verify" = ($ENV.NODE_SKIP_VERIFY == "true") | .["grpc-opts"]["grpc-service-name"] = $ENV.NODE_SERVICE)' || return 1
                _show_node_link "$variant" "$name" "$client_server" "$port" "$tag" "$uuid" "$sni" "$service_name" "$skip_verify" "$cert_path" || return 1
            fi
            ;;
        trojan-ws-tls)
            password=$(printf '%s' "$node" | jq -r '.users[0].password')
            sni=$(printf '%s' "$node" | jq -r '.tls.server_name // empty')
            path=$(printf '%s' "$node" | jq -r '.transport.path // "/"')
            cert_path=$(printf '%s' "$node" | jq -r '.tls.certificate_path // empty')
            key_path=$(printf '%s' "$node" | jq -r '.tls.key_path // empty')
            skip_verify=$(_get_proxy_field "$name" '.["skip-cert-verify"] // false')
            export NODE_PASSWORD="$password" NODE_SNI="$sni" NODE_PATH="$path" NODE_SKIP_VERIFY="$skip_verify"
            _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= (.password = $ENV.NODE_PASSWORD | .sni = $ENV.NODE_SNI | ."skip-cert-verify" = ($ENV.NODE_SKIP_VERIFY == "true") | .["ws-opts"].path = $ENV.NODE_PATH | .["ws-opts"].headers.Host = $ENV.NODE_SNI)' || return 1
            _show_node_link "$variant" "$name" "$client_server" "$port" "$tag" "$password" "$sni" "$path" "$skip_verify" "$cert_path" || return 1
            ;;
        anytls)
            password=$(printf '%s' "$node" | jq -r '.users[0].password')
            sni=$(printf '%s' "$node" | jq -r '.tls.server_name // empty')
            [ -n "$sni" ] || sni=$(_get_proxy_field "$name" '.sni // ""')
            cert_path=$(printf '%s' "$node" | jq -r '.tls.certificate_path // empty')
            key_path=$(printf '%s' "$node" | jq -r '.tls.key_path // empty')
            skip_verify=$(_get_proxy_field "$name" '.["skip-cert-verify"] // false')
            export NODE_PASSWORD="$password" NODE_SNI="$sni" NODE_SKIP_VERIFY="$skip_verify"
            _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= (.password = $ENV.NODE_PASSWORD | .sni = $ENV.NODE_SNI | ."skip-cert-verify" = ($ENV.NODE_SKIP_VERIFY == "true"))' || return 1
            _show_node_link "$variant" "$name" "$client_server" "$port" "$tag" "$password" "$sni" "$skip_verify" "$cert_path" || return 1
            ;;
        hysteria2)
            password=$(printf '%s' "$node" | jq -r '.users[0].password')
            sni=$(printf '%s' "$node" | jq -r '.tls.server_name // empty')
            [ -n "$sni" ] || sni=$(_get_proxy_field "$name" '.sni // ""')
            obfs_password=$(printf '%s' "$node" | jq -r '.obfs.password // empty')
            hop=$(jq -r --arg tag "$tag" '.[$tag].portHopping // empty' "$METADATA_FILE")
            up=$(jq -r --arg tag "$tag" '.[$tag].up // "100"' "$METADATA_FILE")
            down=$(jq -r --arg tag "$tag" '.[$tag].down // "100"' "$METADATA_FILE")
            cert_path=$(printf '%s' "$node" | jq -r '.tls.certificate_path // empty')
            key_path=$(printf '%s' "$node" | jq -r '.tls.key_path // empty')
            export NODE_PASSWORD="$password" NODE_SNI="$sni" NODE_OBFS="$obfs_password" NODE_HOP="$hop" NODE_UP="$up" NODE_DOWN="$down"
            _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= (.password = $ENV.NODE_PASSWORD | .sni = $ENV.NODE_SNI | .up = ($ENV.NODE_UP | tonumber) | .down = ($ENV.NODE_DOWN | tonumber))' || return 1
            if [ -n "$obfs_password" ]; then
                _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= (.obfs = "salamander" | ."obfs-password" = $ENV.NODE_OBFS)' || return 1
            else
                _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= del(.obfs, ."obfs-password")' || return 1
            fi
            if [ -n "$hop" ]; then
                _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)).ports = $ENV.NODE_HOP' || return 1
            else
                _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= del(.ports)' || return 1
            fi
            _show_node_link "$variant" "$name" "$client_server" "$port" "$tag" "$password" "$sni" "$obfs_password" "$hop" || return 1
            ;;
        tuic)
            uuid=$(printf '%s' "$node" | jq -r '.users[0].uuid')
            password=$(printf '%s' "$node" | jq -r '.users[0].password')
            sni=$(printf '%s' "$node" | jq -r '.tls.server_name // empty')
            [ -n "$sni" ] || sni=$(_get_proxy_field "$name" '.sni // ""')
            cert_path=$(printf '%s' "$node" | jq -r '.tls.certificate_path // empty')
            key_path=$(printf '%s' "$node" | jq -r '.tls.key_path // empty')
            export NODE_UUID="$uuid" NODE_PASSWORD="$password" NODE_SNI="$sni"
            _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= (.uuid = $ENV.NODE_UUID | .password = $ENV.NODE_PASSWORD | .sni = $ENV.NODE_SNI)' || return 1
            _show_node_link "$variant" "$name" "$client_server" "$port" "$tag" "$uuid" "$password" "$sni" || return 1
            ;;
        shadowsocks)
            method=$(printf '%s' "$node" | jq -r '.method')
            password=$(printf '%s' "$node" | jq -r '.password')
            export NODE_METHOD="$method" NODE_PASSWORD="$password"
            _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= (.cipher = $ENV.NODE_METHOD | .password = $ENV.NODE_PASSWORD)' || return 1
            _show_node_link "$variant" "$name" "$client_server" "$port" "$tag" "$method" "$password" || return 1
            ;;
        shadowsocks-shadowtls)
            inner_tag=$(printf '%s' "$node" | jq -r '.detour // empty')
            shadow_password=$(printf '%s' "$node" | jq -r '.users[0].password')
            sni=$(printf '%s' "$node" | jq -r '.handshake.server // empty')
            method=$(jq -r --arg tag "$inner_tag" '.inbounds[]? | select(.tag == $tag) | .method // empty' "$CONFIG_FILE")
            password=$(jq -r --arg tag "$inner_tag" '.inbounds[]? | select(.tag == $tag) | .password // empty' "$CONFIG_FILE")
            export NODE_METHOD="$method" NODE_PASSWORD="$password" NODE_SHADOW_PASSWORD="$shadow_password" NODE_SNI="$sni"
            _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= (.cipher = $ENV.NODE_METHOD | .password = $ENV.NODE_PASSWORD | .["plugin-opts"].host = $ENV.NODE_SNI | .["plugin-opts"].password = $ENV.NODE_SHADOW_PASSWORD)' || return 1
            _show_node_link "$variant" "$name" "$client_server" "$port" "$tag" "$method" "$password" "$shadow_password" "$sni" || return 1
            ;;
    esac

    if [ -n "${cert_path:-}" ] && [ -n "${key_path:-}" ]; then
        local cert_mode="custom" cert_sha
        [[ "$cert_path" == "$SINGBOX_DIR/"* && "$key_path" == "$SINGBOX_DIR/"* ]] && cert_mode="self_signed"
        cert_sha=$(_cert_sha256_hex "$cert_path" 2>/dev/null || true)
        _atomic_modify_json "$METADATA_FILE" '.[$tag] += {serverName:$sni,certMode:$mode,certificatePath:$cert,keyPath:$key,certSha256:$sha,skipVerify:($skip == "true")}' \
            --arg tag "$tag" --arg sni "${sni:-}" --arg mode "$cert_mode" --arg cert "$cert_path" --arg key "$key_path" --arg sha "$cert_sha" --arg skip "${skip_verify:-false}" || return 1
    elif [ -n "${sni:-}" ]; then
        _atomic_modify_json "$METADATA_FILE" '.[$tag].serverName = $sni' --arg tag "$tag" --arg sni "$sni" || return 1
    fi
}

_modify_port() (
    local preset_tag="${1:-}"
    local primary_nodes
    primary_nodes=$(_list_main_primary_inbounds)
    if [ -z "$primary_nodes" ]; then
        _warning "当前没有可修改的节点。"
        return
    fi
    
    _info "--- 修改节点端口 ---"
    
    # 列出所有节点
    local inbound_tags=()
    local inbound_ports=()
    local inbound_types=()
    local display_names=()
    
    local i=1 preset_num=""
    # [资源优化] 合并3次jq为1次 + 使用公共函数 _find_proxy_name 替代内联查找
    local node
    while IFS= read -r node; do
        [ -n "$node" ] || continue
        local tag type port
        IFS=$'\t' read -r tag type port <<< "$(printf '%s' "$node" | jq -r '[.tag,.type,(.listen_port|tostring)] | @tsv')"

        inbound_tags+=("$tag")
        inbound_ports+=("$port")
        inbound_types+=("$type")
        
        # [M1] 使用公共函数替代内联重复的代理名查找逻辑
        local proxy_name_to_find=$(_find_proxy_name "$port" "$type" "$tag")
        
        local meta_name=$(jq -r --arg t "$tag" '.[$t].name // empty' "$METADATA_FILE" 2>/dev/null)
        local display_name=${proxy_name_to_find:-${meta_name:-$tag}}
        display_names+=("$display_name")
        [ -n "$preset_tag" ] && [ "$tag" = "$preset_tag" ] && preset_num="$i"
        
        echo -e "  ${CYAN}$i)${NC} ${display_name} (${YELLOW}${type}${NC}) @ ${GREEN}${port}${NC}"
        ((i++))
    done <<< "$primary_nodes"
    
    local num=""
    if [ -n "$preset_tag" ]; then
        [ -n "$preset_num" ] || { _error "指定的节点不存在或不可修改。"; return 1; }
        num="$preset_num"
    else
        read -p "请输入要修改端口的节点编号 (输入 0 返回): " num
    fi
    
    [[ ! "$num" =~ ^[0-9]+$ ]] || [ "$num" -eq 0 ] && return
    
    local count=${#inbound_tags[@]}
    if [ "$num" -gt "$count" ]; then
        _error "编号超出范围。"
        return
    fi
    
    local index=$((num - 1))
    local tag_to_modify=${inbound_tags[$index]}
    local type_to_modify=${inbound_types[$index]}
    local old_port=${inbound_ports[$index]}
    local display_name_to_modify=${display_names[$index]}
    local selected_detour selected_metadata
    if ! selected_detour=$(jq -r --arg tag "$tag_to_modify" '.inbounds[]? | select(.tag == $tag) | .detour // empty' "$CONFIG_FILE" 2>/dev/null); then
        _error "无法读取所选节点的 detour 信息。"
        return 1
    fi
    selected_metadata=$(jq -cS --arg tag "$tag_to_modify" '.[$tag] // {}' "$METADATA_FILE" 2>/dev/null) || {
        _error "无法读取所选节点元数据。"
        return 1
    }
    local shadowtls_inner_tag=""
    if [ "$type_to_modify" = "shadowtls" ]; then
        shadowtls_inner_tag="$selected_detour"
        [ -n "$shadowtls_inner_tag" ] || { _error "ShadowTLS 外层缺少 detour，拒绝修改以避免产生孤儿节点。"; return 1; }
    fi
    local hop_info=""
    local hop_mode=""
    local hop_range_input=""
    local final_hop_info=""
    local final_hop_start=""
    local final_hop_end=""
    
    _info "当前节点: ${display_name_to_modify} (${type_to_modify})"
    _info "当前端口: ${old_port}"
    
    if [ "$type_to_modify" = "hysteria2" ] && [ -f "$METADATA_FILE" ] && jq -e ".\"$tag_to_modify\"" "$METADATA_FILE" >/dev/null 2>&1; then
        hop_info=$(jq -r ".\"$tag_to_modify\".portHopping // \"\"" "$METADATA_FILE" 2>/dev/null)
        hop_mode=$(jq -r ".\"$tag_to_modify\".portHoppingMode // \"\"" "$METADATA_FILE" 2>/dev/null)
        if [ -n "$hop_info" ] && [ -z "$hop_mode" ]; then
            if jq -e --arg prefix "${tag_to_modify}-hop-" '.inbounds[] | select(.tag | startswith($prefix))' "$CONFIG_FILE" >/dev/null 2>&1; then
                hop_mode="native"
            else
                hop_mode="nftables"
            fi
        fi
    fi
    
    read -p "请输入新的端口号: " new_port
    
    # 验证端口
    if [[ ! "$new_port" =~ ^[0-9]+$ ]] || [ "$new_port" -lt 1 ] || [ "$new_port" -gt 65535 ]; then
        _error "无效的端口号！"
        return
    fi
    
    if [ "$new_port" -eq "$old_port" ]; then
        _warning "新端口与当前端口相同，无需修改。"
        return
    fi
    
    local listen_proto="tcp"
    [[ "$type_to_modify" == "hysteria2" || "$type_to_modify" == "tuic" ]] && listen_proto="udp"
    [ "$type_to_modify" = "shadowsocks" ] && listen_proto="tcp+udp"
    if _check_port_conflict "$new_port" "$listen_proto" "false" "$tag_to_modify"; then return; fi

    if [[ "$type_to_modify" == "hysteria2" || "$type_to_modify" == "tuic" ]]; then
        local new_port_hop_conflict
        new_port_hop_conflict=$(_find_udp_hop_conflict_in_range "$new_port" "$new_port" "$tag_to_modify")
        if [ -n "$new_port_hop_conflict" ]; then
            local c_tag c_name c_range c_mode
            IFS=$'\t' read -r c_tag c_name c_range c_mode <<< "$new_port_hop_conflict"
            _error "新端口 ${new_port} 落在已有 HY2 端口跳跃范围 ${c_range} 内。"
            _error "冲突节点: ${c_name} (${c_tag}, ${c_mode})。请换端口。"
            return
        fi
    fi
    
    if [ -n "$hop_info" ]; then
        _info "检测到当前 HY2 节点启用了端口跳跃 (${hop_mode:-unknown}): ${hop_info}"
        read -p "请输入新的端口跳跃范围（直接回车保留原范围，输入 none 关闭）: " hop_range_input
        if [ -z "$hop_range_input" ]; then
            final_hop_info="$hop_info"
        elif [ "$hop_range_input" = "none" ]; then
            final_hop_info=""
        else
            if [[ ! "$hop_range_input" =~ ^[0-9]+-[0-9]+$ ]]; then
                _error "端口跳跃范围格式无效，应为 start-end。"
                return
            fi
            final_hop_start="${hop_range_input%-*}"
            final_hop_end="${hop_range_input#*-}"
            if [ "$final_hop_start" -lt 1 ] || [ "$final_hop_end" -gt 65535 ] || [ "$final_hop_start" -gt "$final_hop_end" ]; then
                _error "端口跳跃范围无效。"
                return
            fi
            local hop_conflict
            hop_conflict=$(_find_udp_hop_conflict_in_range "$final_hop_start" "$final_hop_end" "$tag_to_modify")
            if [ -n "$hop_conflict" ]; then
                local c_tag c_name c_range c_mode
                IFS=$'\t' read -r c_tag c_name c_range c_mode <<< "$hop_conflict"
                _error "端口跳跃范围 ${hop_range_input} 与已有跳跃范围 ${c_range} 重叠。"
                _error "冲突节点: ${c_name} (${c_tag}, ${c_mode})。请调整跳跃范围。"
                return
            fi
            final_hop_info="$hop_range_input"
        fi
    fi
    
    if [ -n "$final_hop_info" ]; then
        final_hop_start="${final_hop_info%-*}"
        final_hop_end="${final_hop_info#*-}"
        if [ "$hop_mode" = "native" ] && [ $((final_hop_end - final_hop_start + 1)) -gt 1000 ]; then
            _error "原生 HY2 跳跃最多允许 1000 个端口；当前范围包含 $((final_hop_end - final_hop_start + 1)) 个。"
            return 1
        fi
    fi

    local modify_lock_owned="false"
    if [ "${SINGBOXLITE_LOCK_HELD:-0}" != "1" ]; then
        if ! command -v flock &>/dev/null; then
            _error "缺少 flock，拒绝无锁修改节点端口。"
            return 1
        fi
        exec 8>"${SINGBOX_DIR}/.singboxlite.lock" || return 1
        if ! _flock_wait 8 30; then exec 8>&-; _error "等待状态锁超时。"; return 1; fi
        export SINGBOXLITE_LOCK_HELD=1
        modify_lock_owned="true"
    fi

    local modify_backup_dir modify_restart_attempted=0
    modify_backup_dir=$(mktemp -d /tmp/.singbox-modify-port.XXXXXX) || {
        if [ "$modify_lock_owned" = "true" ]; then export SINGBOXLITE_LOCK_HELD=0; flock -u 8; exec 8>&-; fi
        return 1
    }
    if ! _main_create_tx_snapshot "$modify_backup_dir"; then
        _error "无法完整创建改端口事务快照，操作尚未开始。"
        rm -rf -- "$modify_backup_dir"
        if [ "$modify_lock_owned" = "true" ]; then export SINGBOXLITE_LOCK_HELD=0; flock -u 8; exec 8>&-; fi
        return 1
    fi
    local modify_committed=0
    trap 'modify_rc=$?; trap - EXIT INT TERM; if [ "$modify_committed" -ne 1 ]; then if ! _rollback_port_modify_state "$modify_backup_dir" "$modify_restart_attempted"; then modify_rc=1; fi; fi; if [ "$modify_lock_owned" = "true" ]; then export SINGBOXLITE_LOCK_HELD=0; flock -u 8; exec 8>&-; fi; exit "$modify_rc"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    _validate_protected_yaml_metadata || return 1

    # 用户交互留在锁外；持锁后必须重新读取并严格比对所选对象，拒绝基于旧状态提交。
    local locked_count locked_node locked_type locked_port locked_detour locked_metadata locked_fields
    local locked_hop_info="" locked_hop_mode=""
    locked_count=$(jq -r --arg tag "$tag_to_modify" '[.inbounds[]? | select(.tag == $tag)] | length' "$CONFIG_FILE" 2>/dev/null) || return 1
    [ "$locked_count" = "1" ] || { _error "目标节点在选择后已删除或 tag 不唯一，请重新操作。"; return 1; }
    locked_node=$(jq -c --arg tag "$tag_to_modify" '.inbounds[]? | select(.tag == $tag)' "$CONFIG_FILE" 2>/dev/null) || return 1
    locked_fields=$(printf '%s' "$locked_node" | jq -r '[.type // "", (.listen_port // "" | tostring), (.detour // "")] | @tsv') || return 1
    IFS=$'\t' read -r locked_type locked_port locked_detour <<< "$locked_fields"
    if [ "$locked_type" != "$type_to_modify" ] || [ "$locked_port" != "$old_port" ] || [ "$locked_detour" != "$selected_detour" ]; then
        _error "目标节点的类型、旧端口或 detour 在选择后已变化，请重新操作。"
        return 1
    fi
    _is_argo_inbound_tag "$tag_to_modify" && { _error "目标已变为 Argo 受保护节点，拒绝修改。"; return 1; }
    [[ "$tag_to_modify" == *"-hop-"* ]] && { _error "端口跳跃辅助节点不能单独修改。"; return 1; }
    _is_shadowtls_inner_tag "$tag_to_modify" && { _error "ShadowTLS 内层节点不能单独修改。"; return 1; }
    if [ "$type_to_modify" = "shadowtls" ]; then
        [ "$(jq -r --arg tag "$shadowtls_inner_tag" '[.inbounds[]? | select(.tag == $tag)] | length' "$CONFIG_FILE" 2>/dev/null)" = "1" ] || {
            _error "ShadowTLS 内层节点在选择后发生变化，拒绝修改。"
            return 1
        }
    fi
    locked_metadata=$(jq -cS --arg tag "$tag_to_modify" '.[$tag] // {}' "$METADATA_FILE" 2>/dev/null) || return 1
    if [ "$locked_metadata" != "$selected_metadata" ]; then
        _error "目标节点元数据在选择后已变化，请重新操作。"
        return 1
    fi
    if [ "$type_to_modify" = "hysteria2" ]; then
        locked_hop_info=$(printf '%s' "$locked_metadata" | jq -r '.portHopping // empty') || return 1
        locked_hop_mode=$(printf '%s' "$locked_metadata" | jq -r '.portHoppingMode // empty') || return 1
        if [ -n "$locked_hop_info" ] && [ -z "$locked_hop_mode" ]; then
            if jq -e --arg prefix "${tag_to_modify}-hop-" '.inbounds[]? | select((.tag // "") | startswith($prefix))' "$CONFIG_FILE" >/dev/null 2>&1; then
                locked_hop_mode="native"
            else
                locked_hop_mode="nftables"
            fi
        fi
        if [ "$locked_hop_info" != "$hop_info" ] || [ "$locked_hop_mode" != "$hop_mode" ]; then
            _error "目标节点的端口跳跃状态在选择后已变化，请重新操作。"
            return 1
        fi
    fi

    # 锁内重新执行所有端口和跳跃范围冲突检查，消除交互期间的 TOCTOU。
    if _check_port_conflict "$new_port" "$listen_proto" "false" "$tag_to_modify"; then
        _error "新端口在等待锁期间出现冲突，已取消修改。"
        return 1
    fi
    if [[ "$type_to_modify" == "hysteria2" || "$type_to_modify" == "tuic" ]]; then
        local locked_new_port_hop_conflict
        locked_new_port_hop_conflict=$(_find_udp_hop_conflict_in_range "$new_port" "$new_port" "$tag_to_modify")
        [ -z "$locked_new_port_hop_conflict" ] || { _error "新端口在等待锁期间落入其他 HY2 跳跃范围，已取消修改。"; return 1; }
    fi
    if [ -n "$final_hop_info" ]; then
        local locked_hop_conflict
        locked_hop_conflict=$(_find_udp_hop_conflict_in_range "$final_hop_start" "$final_hop_end" "$tag_to_modify")
        [ -z "$locked_hop_conflict" ] || { _error "新跳跃范围在等待锁期间与其他节点冲突，已取消修改。"; return 1; }
    fi

    local proposed_new_tag proposed_new_inner proposed_old_proxy_name proposed_new_proxy_name
    proposed_new_tag=$(echo "$tag_to_modify" | sed "s/${old_port}/${new_port}/g")
    if [ "$proposed_new_tag" != "$tag_to_modify" ] && jq -e --arg tag "$proposed_new_tag" '.inbounds[]? | select(.tag == $tag)' "$CONFIG_FILE" >/dev/null 2>&1; then
        _error "新 tag 已被其他节点占用: $proposed_new_tag"
        return 1
    fi
    if [ "$proposed_new_tag" != "$tag_to_modify" ] && jq -e --arg tag "$proposed_new_tag" 'has($tag)' "$METADATA_FILE" >/dev/null 2>&1; then
        _error "新 tag 已被其他元数据占用: $proposed_new_tag"
        return 1
    fi
    if [ "$type_to_modify" = "shadowtls" ]; then
        if [[ "$shadowtls_inner_tag" == "$tag_to_modify"* ]]; then
            proposed_new_inner="${proposed_new_tag}${shadowtls_inner_tag#${tag_to_modify}}"
        else
            proposed_new_inner=$(echo "$shadowtls_inner_tag" | sed "s/${old_port}/${new_port}/g")
        fi
        if [ "$proposed_new_inner" != "$shadowtls_inner_tag" ] && jq -e --arg tag "$proposed_new_inner" '.inbounds[]? | select(.tag == $tag)' "$CONFIG_FILE" >/dev/null 2>&1; then
            _error "新的 ShadowTLS 内层 tag 已被占用: $proposed_new_inner"
            return 1
        fi
    fi

    if [ "$proposed_new_tag" != "$tag_to_modify" ] \
        && [[ "$type_to_modify" == "hysteria2" || "$type_to_modify" == "tuic" || "$type_to_modify" == "anytls" ]]; then
        local proposed_old_cert="${SINGBOX_DIR}/${tag_to_modify}.pem"
        local proposed_old_key="${SINGBOX_DIR}/${tag_to_modify}.key"
        local proposed_new_cert="${SINGBOX_DIR}/${proposed_new_tag}.pem"
        local proposed_new_key="${SINGBOX_DIR}/${proposed_new_tag}.key"
        local old_cert_present=0 old_key_present=0
        { [ -e "$proposed_old_cert" ] || [ -L "$proposed_old_cert" ]; } && old_cert_present=1
        { [ -e "$proposed_old_key" ] || [ -L "$proposed_old_key" ]; } && old_key_present=1
        if [ "$old_cert_present" -ne "$old_key_present" ]; then
            _error "旧证书与私钥不成对，拒绝修改端口。"
            return 1
        fi
        if [ "$old_cert_present" -eq 1 ] && { [ ! -f "$proposed_old_cert" ] || [ -L "$proposed_old_cert" ] || [ ! -f "$proposed_old_key" ] || [ -L "$proposed_old_key" ]; }; then
            _error "旧证书或私钥不是可安全迁移的普通文件，拒绝修改端口。"
            return 1
        fi
        if [ -e "$proposed_new_cert" ] || [ -L "$proposed_new_cert" ] || [ -e "$proposed_new_key" ] || [ -L "$proposed_new_key" ]; then
            _error "新 tag 对应的证书或私钥路径已存在，拒绝覆盖。"
            return 1
        fi
    fi

    proposed_old_proxy_name=$(_find_proxy_name "$old_port" "$type_to_modify" "$tag_to_modify")
    if [ -n "$proposed_old_proxy_name" ]; then
        if _is_protected_yaml_name "$proposed_old_proxy_name"; then
            _error "该 Clash 节点名仍被 Argo/Xray/中转共享引用，拒绝原地改名或改端口: $proposed_old_proxy_name"
            return 1
        fi
        proposed_new_proxy_name=$(echo "$proposed_old_proxy_name" | sed "s/${old_port}/${new_port}/g")
        if [ "$proposed_new_proxy_name" != "$proposed_old_proxy_name" ]; then
            if _clash_proxy_name_exists "$proposed_new_proxy_name"; then
                _error "Clash 配置已存在目标节点名: $proposed_new_proxy_name"
                return 1
            fi
        fi
    fi

    # 在完整 nft 快照之后执行探针；探针清理失败也必须触发整表回滚。
    if [ "$hop_mode" = "nftables" ] && [ -n "$hop_info" ] && [ ! -f "${modify_backup_dir}/nft.available" ]; then
        _error "无法快照 nftables 状态，拒绝修改使用 nftables 端口跳跃的节点。"
        return 1
    fi
    if [ "$hop_mode" = "nftables" ] && [ -n "$final_hop_info" ]; then
        local nft_probe_comment="singboxlite-hy2-hop-probe-$$"
        if ! _nft_apply_redirect_rule add "$final_hop_start" "$final_hop_end" "$new_port" "$nft_probe_comment" \
            || ! _nft_apply_redirect_rule delete "$final_hop_start" "$final_hop_end" "$new_port" "$nft_probe_comment"; then
            _error "新的 HY2 nftables 跳跃规则探针未能完整创建并清理。"
            return 1
        fi
    fi
    
    _info "正在修改端口: ${old_port} -> ${new_port}"
    
    # 1. 修改 config.json 主节点端口（按 tag 精确匹配，避免过滤 hop 子节点后索引错位）
    _atomic_modify_json "$CONFIG_FILE" "(.inbounds[] | select(.tag == \"$tag_to_modify\") | .listen_port) = $new_port" || return
    
    # 2. 修改 clash.yaml (全链路同步模式)
    local old_proxy_name="$proposed_old_proxy_name"
    if [ -n "$old_proxy_name" ]; then
        # 生成新名字：将名字中的旧端口替换为新端口
        local new_proxy_name="$proposed_new_proxy_name"
        
        export OLD_NAME="$old_proxy_name"
        export NEW_NAME="$new_proxy_name"
        export NEW_PORT_VAL="$new_port"
        
        # 原子改名、改端口并同步更新所有分组引用
        _atomic_modify_yaml "$CLASH_YAML_FILE" '
            (.proxies[] | select(.name == $ENV.OLD_NAME)) |= (.name = $ENV.NEW_NAME | .port = ($ENV.NEW_PORT_VAL | tonumber))
            | (.["proxy-groups"][].proxies[] | select(. == $ENV.OLD_NAME)) = $ENV.NEW_NAME
        ' || return 1
        
        if [ -n "$final_hop_info" ]; then
            export NEW_PORTS_VAL="$final_hop_info"
            _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)).ports = $ENV.NEW_PORTS_VAL' || return 1
        elif [ -n "$hop_info" ]; then
            _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.NEW_NAME)) |= del(.ports)' || return 1
        fi
        
        _info "Clash 节点名同步: ${old_proxy_name} -> ${new_proxy_name}"
    fi
    
    # 3. 同步更新元数据中的备注名与 HY2 跳跃状态。分享链接在所有
    # 服务端、YAML 和 tag 变更完成后由统一构建器重新生成。
    if [ -f "$METADATA_FILE" ]; then
        if jq -e ".\"$tag_to_modify\"" "$METADATA_FILE" >/dev/null 2>&1; then
            local current_meta_name
            current_meta_name=$(jq -r ".\"$tag_to_modify\".name // \"\"" "$METADATA_FILE")
            if [ -n "$current_meta_name" ]; then
                local new_meta_name
                new_meta_name=$(echo "$current_meta_name" | sed "s/${old_port}/${new_port}/g")
                if [ "$new_meta_name" != "$current_meta_name" ]; then
                    _atomic_modify_json "$METADATA_FILE" ".\"$tag_to_modify\".name = \"$new_meta_name\"" || return
                fi
            fi
            if [ -n "$hop_info" ]; then
                if [ -n "$final_hop_info" ]; then
                    _atomic_modify_json "$METADATA_FILE" ".\"$tag_to_modify\".portHopping = \"$final_hop_info\"" || return
                    if [ -n "$hop_mode" ]; then
                        _atomic_modify_json "$METADATA_FILE" ".\"$tag_to_modify\".portHoppingMode = \"$hop_mode\"" || return
                    fi
                else
                    _atomic_modify_json "$METADATA_FILE" "del(.\"$tag_to_modify\".portHopping, .\"$tag_to_modify\".portHoppingMode)" || return
                fi
            fi
        fi
    fi

    # 4. 通用 tag 重命名（所有含端口的 tag 都可能需要更新）
    local new_tag=$(echo "$tag_to_modify" | sed "s/${old_port}/${new_port}/g")
    if [ "$new_tag" != "$tag_to_modify" ]; then
        # 4a. 处理证书文件重命名（仅 Hysteria2, TUIC, AnyTLS 有独立证书）
        if [ "$type_to_modify" == "hysteria2" ] || [ "$type_to_modify" == "tuic" ] || [ "$type_to_modify" == "anytls" ]; then
            local old_cert="${SINGBOX_DIR}/${tag_to_modify}.pem"
            local old_key="${SINGBOX_DIR}/${tag_to_modify}.key"
            local new_cert="${SINGBOX_DIR}/${new_tag}.pem"
            local new_key="${SINGBOX_DIR}/${new_tag}.key"
            if [ -f "$old_cert" ] && [ -f "$old_key" ]; then
                mv -- "$old_cert" "$new_cert" || return 1
                mv -- "$old_key" "$new_key" || return 1
                _atomic_modify_json "$CONFIG_FILE" "(.inbounds[] | select(.tag == \"$tag_to_modify\") | .tls.certificate_path) = \"$new_cert\"" || return
                _atomic_modify_json "$CONFIG_FILE" "(.inbounds[] | select(.tag == \"$tag_to_modify\") | .tls.key_path) = \"$new_key\"" || return
            fi
        fi
        
        # 4b. 更新 config.json 中主节点的 tag；ShadowTLS 同步迁移内层 tag 和 detour。
        local new_shadowtls_inner_tag="$shadowtls_inner_tag"
        if [ "$type_to_modify" = "shadowtls" ]; then
            if [[ "$shadowtls_inner_tag" == "$tag_to_modify"* ]]; then
                new_shadowtls_inner_tag="${new_tag}${shadowtls_inner_tag#${tag_to_modify}}"
            else
                new_shadowtls_inner_tag=$(echo "$shadowtls_inner_tag" | sed "s/${old_port}/${new_port}/g")
            fi
            _atomic_modify_json "$CONFIG_FILE" '
                (.inbounds[] | select(.tag == $outer) | .tag) = $new_outer
                | (.inbounds[] | select(.tag == $new_outer) | .detour) = $new_inner
                | (.inbounds[] | select(.tag == $old_inner) | .tag) = $new_inner
                | .route = (.route // {"rules":[]})
                | .route.rules = ((.route.rules // []) | map(
                    if .inbound == $outer then .inbound = $new_outer
                    elif .inbound == $old_inner then .inbound = $new_inner
                    elif ((.inbound // null) | type) == "array" then
                        .inbound |= map(if . == $outer then $new_outer elif . == $old_inner then $new_inner else . end)
                    else . end
                  ))
            ' --arg outer "$tag_to_modify" --arg new_outer "$new_tag" --arg old_inner "$shadowtls_inner_tag" --arg new_inner "$new_shadowtls_inner_tag" || return
        else
            _atomic_modify_json "$CONFIG_FILE" '
                (.inbounds[] | select(.tag == $old) | .tag) = $new
                | .route = (.route // {"rules":[]})
                | .route.rules = ((.route.rules // []) | map(
                    if .inbound == $old then .inbound = $new
                    elif ((.inbound // null) | type) == "array" then .inbound |= map(if . == $old then $new else . end)
                    else . end
                  ))
            ' \
                --arg old "$tag_to_modify" --arg new "$new_tag" || return
        fi
        
        # 4c. 迁移 metadata.json 中的 key (旧tag -> 新tag)
        if [ -f "$METADATA_FILE" ] && jq -e ".\"$tag_to_modify\"" "$METADATA_FILE" >/dev/null 2>&1; then
            local meta_content=$(jq --arg tag "$tag_to_modify" '.[$tag]' "$METADATA_FILE")
            if [ "$type_to_modify" = "shadowtls" ]; then
                meta_content=$(printf '%s' "$meta_content" | jq --arg inner "$new_shadowtls_inner_tag" '.inner_tag = $inner')
            fi
            _atomic_modify_json "$METADATA_FILE" 'del(.[$old]) | . + {($new):$meta}' \
                --arg old "$tag_to_modify" --arg new "$new_tag" --argjson meta "$meta_content" || return
        fi
        
        _info "Tag 同步: ${tag_to_modify} -> ${new_tag}"
    fi
    
    # 5. 联动更新端口跳跃规则
    local final_tag="${new_tag:-$tag_to_modify}"
    if [ -n "$hop_info" ]; then
        if [ "$hop_mode" = "nftables" ]; then
            local old_hop_start="${hop_info%-*}"
            local old_hop_end="${hop_info#*-}"

            if [ -n "$final_hop_info" ]; then
                if [ "$final_tag" != "$tag_to_modify" ]; then
                    # 新注释先创建成功，再删除旧规则，始终保留一条可用映射。
                    _nft_apply_redirect_rule add "$final_hop_start" "$final_hop_end" "$new_port" "singboxlite-hy2-hop-${final_tag}" || {
                        _error "创建新的端口跳跃 nftables 规则失败。"
                        return 1
                    }
                    _nft_apply_redirect_rule delete "$old_hop_start" "$old_hop_end" "$old_port" "singboxlite-hy2-hop-${tag_to_modify}" || {
                        _error "删除旧的端口跳跃 nftables 规则失败。"
                        return 1
                    }
                else
                    _nft_apply_redirect_rule delete "$old_hop_start" "$old_hop_end" "$old_port" "singboxlite-hy2-hop-${tag_to_modify}" || {
                        _error "删除旧的端口跳跃 nftables 规则失败。"
                        return 1
                    }
                    if ! _nft_apply_redirect_rule add "$final_hop_start" "$final_hop_end" "$new_port" "singboxlite-hy2-hop-${final_tag}"; then
                        _error "创建新的端口跳跃 nftables 规则失败。"
                        return 1
                    fi
                fi
                _save_nftables_rules || {
                    _error "持久化端口跳跃 nftables 规则失败。"
                    return 1
                }
                _info "已将端口跳跃映射从 ${old_port} 联动更新到 ${new_port}，范围: ${final_hop_info}"
            else
                # === 无新跳跃范围：仅删除旧规则 ===
                _nft_apply_redirect_rule delete "$old_hop_start" "$old_hop_end" "$old_port" "singboxlite-hy2-hop-${tag_to_modify}" || {
                    _error "删除端口跳跃 nftables 规则失败。"
                    return 1
                }
                _save_nftables_rules || {
                    _error "持久化端口跳跃 nftables 规则失败。"
                    return 1
                }
                _info "已移除端口跳跃映射。"
            fi
        elif [ "$hop_mode" = "native" ]; then
            _atomic_modify_json "$CONFIG_FILE" ".inbounds |= map(select(.tag | startswith(\"${tag_to_modify}-hop-\") | not))" || return
            if [ -n "$new_tag" ] && [ "$new_tag" != "$tag_to_modify" ]; then
                _atomic_modify_json "$CONFIG_FILE" ".inbounds |= map(select(.tag | startswith(\"${new_tag}-hop-\") | not))" || return
            fi
            if [ -n "$final_hop_info" ]; then
                local cert_path="${SINGBOX_DIR}/${final_tag}.pem"
                local key_path="${SINGBOX_DIR}/${final_tag}.key"
                local hy2_password=$(jq -r --arg t "$final_tag" '.inbounds[] | select(.tag == $t) | .users[0].password // ""' "$CONFIG_FILE")
                local hy2_obfs_password=$(jq -r --arg t "$final_tag" '.inbounds[] | select(.tag == $t) | .obfs.password // ""' "$CONFIG_FILE")
                local batch_array="[]"
                local skipped=0
                local p
                for ((p=final_hop_start; p<=final_hop_end; p++)); do
                    if [ "$p" -eq "$new_port" ]; then continue; fi
                    local skip_live="false"
                    if [ "$p" -ge "${hop_info%-*}" ] && [ "$p" -le "${hop_info#*-}" ]; then skip_live="true"; fi
                    # metadata key 已在上方迁移为 final_tag；排除旧 tag 会把节点
                    # 自己的跳跃范围误判为冲突，导致所有原生子入站被跳过。
                    if _check_port_conflict "$p" "udp" "true" "$final_tag" "$skip_live"; then ((skipped++)); continue; fi
                    local hop_tag="${final_tag}-hop-${p}"
                    batch_array=$(echo "$batch_array" | jq --arg t "$hop_tag" --arg p "$p" --arg pw "$hy2_password" --arg cert "$cert_path" --arg key "$key_path" --arg op "$hy2_obfs_password" '. += [{"type":"hysteria2","tag":$t,"listen":"::","listen_port":($p|tonumber),"users":[{"password":$pw}],"tls":{"enabled":true,"alpn":["h3"],"certificate_path":$cert,"key_path":$key}} | if $op != "" then .obfs={"type":"salamander","password":$op} else . end]')
                done
                if [ "$(echo "$batch_array" | jq 'length')" -gt 0 ]; then
                    _atomic_modify_json "$CONFIG_FILE" ".inbounds += $batch_array" || return
                fi
                _info "已重建原生端口跳跃子节点，范围: ${final_hop_info}"
                if [ "$skipped" -gt 0 ]; then
                    _warning "有 ${skipped} 个跳跃端口因冲突被跳过。"
                fi
            else
                _info "已移除原生端口跳跃子节点。"
            fi
        fi
    fi

    # 不再对旧链接做字符串替换；从最终配置和元数据完整重建，避免端口数字
    # 误伤密码/UUID，也确保证书指纹、SNI、认证信息与 HY2 跳跃参数一致。
    local final_proxy_name="${proposed_new_proxy_name:-$proposed_old_proxy_name}"
    _refresh_modified_node_artifacts "$final_tag" "$final_proxy_name" || return 1
    
    local modify_check_result
    if ! modify_check_result=$(_check_combined_config_files "$SINGBOX_BIN" "$CONFIG_FILE" 2>&1); then
        _error "端口修改后的配置校验失败："
        echo "$modify_check_result"
        return 1
    fi
    modify_restart_attempted=1
    if ! _manage_service restart; then
        _error "端口修改后服务重启失败。"
        return 1
    fi
    modify_committed=1
    trap - EXIT INT TERM
    rm -rf -- "$modify_backup_dir" || _warn "端口修改事务快照目录清理失败: $modify_backup_dir"
    if [ "$modify_lock_owned" = "true" ]; then
        export SINGBOXLITE_LOCK_HELD=0
        flock -u 8
        exec 8>&-
    fi
    _success "端口修改成功: ${old_port} -> ${new_port}"
)

_modify_node_apply() (
    local tag="$1" expected_node="$2" expected_metadata="$3" old_proxy_name="$4" action="$5"
    shift 5
    local arg1="${1:-}" arg2="${2:-}" arg3="${3:-}" arg4="${4:-}" arg5="${5:-}"
    local lock_owned="false"
    if [ "${SINGBOXLITE_LOCK_HELD:-0}" != "1" ]; then
        command -v flock >/dev/null 2>&1 || { _error "缺少 flock，拒绝无锁修改节点。"; return 1; }
        exec 8>"${SINGBOX_DIR}/.singboxlite.lock" || return 1
        if ! _flock_wait 8 30; then exec 8>&-; _error "等待状态锁超时。"; return 1; fi
        export SINGBOXLITE_LOCK_HELD=1
        lock_owned="true"
    fi

    local backup_dir restart_attempted=0 restart_needed=0 committed=0
    backup_dir=$(mktemp -d /tmp/.singbox-modify-node.XXXXXX) || return 1
    if ! _main_create_tx_snapshot "$backup_dir"; then
        _error "无法完整创建节点修改事务快照，操作尚未开始。"
        rm -rf -- "$backup_dir"
        if [ "$lock_owned" = "true" ]; then export SINGBOXLITE_LOCK_HELD=0; flock -u 8; exec 8>&-; fi
        return 1
    fi
    export MAIN_CREATE_TX_ACTIVE=1
    if [ -f "${backup_dir}/nft.available" ]; then
        export MAIN_CREATE_TX_NFT_SNAPSHOT_AVAILABLE=1
    else
        export MAIN_CREATE_TX_NFT_SNAPSHOT_AVAILABLE=0
    fi
    trap 'modify_rc=$?; trap - EXIT INT TERM; if [ "$committed" -ne 1 ]; then if ! _restore_full_transaction_snapshot "$backup_dir" "$restart_attempted" "节点修改"; then modify_rc=1; fi; fi; export MAIN_CREATE_TX_ACTIVE=0 MAIN_CREATE_TX_NFT_SNAPSHOT_AVAILABLE=0; if [ "$lock_owned" = "true" ]; then export SINGBOXLITE_LOCK_HELD=0; flock -u 8; exec 8>&-; fi; exit "$modify_rc"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    _validate_protected_yaml_metadata || return 1
    _is_argo_inbound_tag "$tag" && { _error "Argo 节点只能在 Argo 菜单修改。"; return 1; }
    [[ "$tag" == *"-hop-"* ]] && { _error "HY2 跳跃辅助入站不能单独修改。"; return 1; }
    _is_shadowtls_inner_tag "$tag" && { _error "ShadowTLS 内层不能单独修改。"; return 1; }

    local current_node current_metadata variant type port
    current_node=$(jq -cS --arg tag "$tag" '.inbounds[]? | select(.tag == $tag)' "$CONFIG_FILE" 2>/dev/null | head -n 1) || return 1
    current_metadata=$(jq -cS --arg tag "$tag" '.[$tag] // {}' "$METADATA_FILE" 2>/dev/null) || return 1
    if [ "$current_node" != "$expected_node" ] || [ "$current_metadata" != "$expected_metadata" ]; then
        _error "节点在选择后已被其他操作修改，请重新进入菜单。"
        return 1
    fi
    variant=$(_detect_main_node_variant "$tag")
    type=$(printf '%s' "$current_node" | jq -r '.type')
    port=$(printf '%s' "$current_node" | jq -r '.listen_port')
    [ "$variant" != "unsupported" ] || { _error "暂不支持修改该节点类型。"; return 1; }

    case "$action" in
        name)
            if [ -n "$old_proxy_name" ] && [ "$arg1" != "$old_proxy_name" ]; then
                if _clash_proxy_name_exists "$arg1"; then
                    _error "Clash 配置已存在同名节点: $arg1"
                    return 1
                fi
            fi
            _atomic_modify_json "$METADATA_FILE" '.[$tag].name = $value' --arg tag "$tag" --arg value "$arg1" || return 1
            ;;
        address)
            _atomic_modify_json "$METADATA_FILE" '.[$tag].clientServer = $value' --arg tag "$tag" --arg value "$arg1" || return 1
            ;;
        auth)
            case "$variant" in
                vless-*) _atomic_modify_json "$CONFIG_FILE" '(.inbounds[] | select(.tag == $tag) | .users[0].uuid) = $value' --arg tag "$tag" --arg value "$arg1" || return 1 ;;
                trojan-ws-tls|hysteria2|anytls)
                    _atomic_modify_json "$CONFIG_FILE" '(.inbounds[] | select(.tag == $tag) | .users[0].password) = $value' --arg tag "$tag" --arg value "$arg1" || return 1 ;;
                tuic)
                    _atomic_modify_json "$CONFIG_FILE" '(.inbounds[] | select(.tag == $tag) | .users[0]) |= (.uuid = $uuid | .password = $password)' --arg tag "$tag" --arg uuid "$arg1" --arg password "$arg2" || return 1 ;;
                shadowsocks)
                    _atomic_modify_json "$CONFIG_FILE" '(.inbounds[] | select(.tag == $tag) | .password) = $value' --arg tag "$tag" --arg value "$arg1" || return 1 ;;
                shadowsocks-shadowtls)
                    local inner_tag
                    inner_tag=$(printf '%s' "$current_node" | jq -r '.detour // empty')
                    [ -n "$inner_tag" ] || { _error "ShadowTLS 内层 tag 缺失。"; return 1; }
                    _atomic_modify_json "$CONFIG_FILE" '
                        (.inbounds[] | select(.tag == $tag) | .users[0].password) = $outer
                        | (.inbounds[] | select(.tag == $inner) | .password) = $inner_password
                    ' --arg tag "$tag" --arg inner "$inner_tag" --arg outer "$arg1" --arg inner_password "$arg2" || return 1
                    ;;
            esac
            restart_needed=1
            ;;
        identity)
            case "$variant" in
                vless-reality|vless-xhttp-reality)
                    _atomic_modify_json "$CONFIG_FILE" '
                        (.inbounds[] | select(.tag == $tag) | .tls.server_name) = $sni
                        | (.inbounds[] | select(.tag == $tag) | .tls.reality.handshake.server) = $sni
                    ' --arg tag "$tag" --arg sni "$arg1" || return 1
                    ;;
                shadowsocks-shadowtls)
                    _atomic_modify_json "$CONFIG_FILE" '(.inbounds[] | select(.tag == $tag) | .handshake.server) = $sni' --arg tag "$tag" --arg sni "$arg1" || return 1
                    ;;
                vless-ws-tls|vless-grpc-tls|vless-xhttp-tls|trojan-ws-tls|anytls|hysteria2|tuic)
                    local cert_path key_path skip_verify
                    if [ "$arg2" = "self_signed" ]; then
                        cert_path="${SINGBOX_DIR}/${tag}.pem"
                        key_path="${SINGBOX_DIR}/${tag}.key"
                        _generate_self_signed_cert "$arg1" "$cert_path" "$key_path" || return 1
                        skip_verify="true"
                    else
                        cert_path="$arg3"
                        key_path="$arg4"
                        skip_verify="$arg5"
                        _validate_tls_key_pair "$cert_path" "$key_path" || return 1
                    fi
                    _atomic_modify_json "$CONFIG_FILE" '
                        (.inbounds[] | select(.tag == $tag) | .tls) |=
                            (.server_name = $sni | .certificate_path = $cert | .key_path = $key)
                    ' --arg tag "$tag" --arg sni "$arg1" --arg cert "$cert_path" --arg key "$key_path" || return 1
                    if [ -n "$old_proxy_name" ]; then
                        export OLD_NAME="$old_proxy_name" NODE_SKIP_VERIFY="$skip_verify"
                        _atomic_modify_yaml "$CLASH_YAML_FILE" '(.proxies[] | select(.name == $ENV.OLD_NAME))."skip-cert-verify" = ($ENV.NODE_SKIP_VERIFY == "true")' || return 1
                    fi
                    ;;
            esac
            restart_needed=1
            ;;
        transport)
            case "$variant" in
                vless-ws-tls|trojan-ws-tls|vless-xhttp-reality|vless-xhttp-tls)
                    _atomic_modify_json "$CONFIG_FILE" '(.inbounds[] | select(.tag == $tag) | .transport.path) = $value' --arg tag "$tag" --arg value "$arg1" || return 1 ;;
                vless-grpc-tls)
                    _atomic_modify_json "$CONFIG_FILE" '(.inbounds[] | select(.tag == $tag) | .transport.service_name) = $value' --arg tag "$tag" --arg value "$arg1" || return 1 ;;
                *) _error "该节点没有可修改的传输路径。"; return 1 ;;
            esac
            restart_needed=1
            ;;
        reality_keys)
            [[ "$variant" == "vless-reality" || "$variant" == "vless-xhttp-reality" ]] || return 1
            local keypair private_key public_key short_id
            keypair=$(${SINGBOX_BIN} generate reality-keypair) || return 1
            private_key=$(printf '%s\n' "$keypair" | awk '/PrivateKey/ {print $2; exit}')
            public_key=$(printf '%s\n' "$keypair" | awk '/PublicKey/ {print $2; exit}')
            short_id=$(${SINGBOX_BIN} generate rand --hex 8) || return 1
            [ -n "$private_key" ] && [ -n "$public_key" ] && [ -n "$short_id" ] || { _error "Reality 密钥生成失败。"; return 1; }
            _atomic_modify_json "$CONFIG_FILE" '
                (.inbounds[] | select(.tag == $tag) | .tls.reality.private_key) = $private
                | (.inbounds[] | select(.tag == $tag) | .tls.reality.short_id) = [$sid]
            ' --arg tag "$tag" --arg private "$private_key" --arg sid "$short_id" || return 1
            _atomic_modify_json "$METADATA_FILE" '.[$tag] |= (. + {publicKey:$public,shortId:$sid})' --arg tag "$tag" --arg public "$public_key" --arg sid "$short_id" || return 1
            restart_needed=1
            ;;
        hy2_obfs)
            [ "$variant" = "hysteria2" ] || return 1
            if [ -n "$arg1" ]; then
                _atomic_modify_json "$CONFIG_FILE" '(.inbounds[] | select(.tag == $tag) | .obfs) = {type:"salamander",password:$password}' --arg tag "$tag" --arg password "$arg1" || return 1
                _atomic_modify_json "$METADATA_FILE" '.[$tag].obfsPassword = $password' --arg tag "$tag" --arg password "$arg1" || return 1
            else
                _atomic_modify_json "$CONFIG_FILE" '(.inbounds[] | select(.tag == $tag)) |= del(.obfs)' --arg tag "$tag" || return 1
                _atomic_modify_json "$METADATA_FILE" 'del(.[$tag].obfsPassword)' --arg tag "$tag" || return 1
            fi
            restart_needed=1
            ;;
        hy2_bandwidth)
            [ "$variant" = "hysteria2" ] || return 1
            _atomic_modify_json "$METADATA_FILE" '.[$tag] |= (. + {up:$up,down:$down})' --arg tag "$tag" --arg up "$arg1" --arg down "$arg2" || return 1
            ;;
        hy2_hop)
            [ "$variant" = "hysteria2" ] || return 1
            local old_hop old_mode start end count hop_conflict new_mode=""
            old_hop=$(printf '%s' "$current_metadata" | jq -r '.portHopping // empty')
            old_mode=$(printf '%s' "$current_metadata" | jq -r '.portHoppingMode // empty')
            if [ -n "$old_hop" ] && [ -z "$old_mode" ]; then
                if jq -e --arg prefix "${tag}-hop-" '.inbounds[]? | select((.tag // "") | startswith($prefix))' "$CONFIG_FILE" >/dev/null 2>&1; then old_mode="native"; else old_mode="nftables"; fi
            fi
            if [ -n "$arg1" ]; then
                start="${arg1%-*}"; end="${arg1#*-}"; count=$((end - start + 1))
                hop_conflict=$(_find_udp_hop_conflict_in_range "$start" "$end" "$tag" || true)
                [ -z "$hop_conflict" ] || { _error "跳跃范围与其他 HY2 节点冲突。"; return 1; }
            fi
            _atomic_modify_json "$CONFIG_FILE" '.inbounds |= map(select((((.tag // "") | startswith($prefix))) | not))' --arg prefix "${tag}-hop-" || return 1
            if [ "$old_mode" = "nftables" ] && [ -n "$old_hop" ]; then
                _nft_apply_redirect_rule delete "${old_hop%-*}" "${old_hop#*-}" "$port" "singboxlite-hy2-hop-${tag}" || return 1
            fi
            if [ -n "$arg1" ]; then
                command -v nft &>/dev/null || _ensure_nftables >/dev/null 2>&1 || true
                if _nft_apply_redirect_rule add "$start" "$end" "$port" "singboxlite-hy2-hop-${tag}" && _save_nftables_rules; then
                    new_mode="nftables"
                else
                    _nft_delete_rules_by_comment "singboxlite-hy2-hop-${tag}" >/dev/null 2>&1 || true
                    [ "$count" -le 1000 ] || { _error "当前环境不能使用 nftables，原生跳跃最多允许 1000 个端口。"; return 1; }
                    local main_node password obfs_password cert_path key_path batch_array="[]" p hop_tag
                    main_node=$(jq -c --arg tag "$tag" '.inbounds[] | select(.tag == $tag)' "$CONFIG_FILE")
                    password=$(printf '%s' "$main_node" | jq -r '.users[0].password')
                    obfs_password=$(printf '%s' "$main_node" | jq -r '.obfs.password // empty')
                    cert_path=$(printf '%s' "$main_node" | jq -r '.tls.certificate_path')
                    key_path=$(printf '%s' "$main_node" | jq -r '.tls.key_path')
                    for ((p=start; p<=end; p++)); do
                        [ "$p" -eq "$port" ] && continue
                        _check_port_conflict "$p" "udp" "true" "$tag" && continue
                        hop_tag="${tag}-hop-${p}"
                        batch_array=$(printf '%s' "$batch_array" | jq --arg t "$hop_tag" --argjson p "$p" --arg pw "$password" --arg cert "$cert_path" --arg key "$key_path" --arg op "$obfs_password" '. += [{type:"hysteria2",tag:$t,listen:"::",listen_port:$p,users:[{password:$pw}],tls:{enabled:true,alpn:["h3"],certificate_path:$cert,key_path:$key}} | if $op != "" then .obfs={type:"salamander",password:$op} else . end]') || return 1
                    done
                    _atomic_modify_json "$CONFIG_FILE" '.inbounds += $nodes' --argjson nodes "$batch_array" || return 1
                    new_mode="native"
                fi
                _atomic_modify_json "$METADATA_FILE" '.[$tag] |= (. + {portHopping:$hop,portHoppingMode:$mode})' --arg tag "$tag" --arg hop "$arg1" --arg mode "$new_mode" || return 1
            else
                [ "$old_mode" != "nftables" ] || _save_nftables_rules || return 1
                _atomic_modify_json "$METADATA_FILE" 'del(.[$tag].portHopping, .[$tag].portHoppingMode)' --arg tag "$tag" || return 1
            fi
            restart_needed=1
            ;;
        *) _error "未知节点修改动作。"; return 1 ;;
    esac

    # HY2 原生跳跃的所有子入站必须跟随主节点的密码、混淆和证书变化。
    if [ "$variant" = "hysteria2" ]; then
        local main_after hy2_password hy2_obfs cert_after key_after sni_after
        main_after=$(jq -c --arg tag "$tag" '.inbounds[] | select(.tag == $tag)' "$CONFIG_FILE") || return 1
        hy2_password=$(printf '%s' "$main_after" | jq -r '.users[0].password')
        hy2_obfs=$(printf '%s' "$main_after" | jq -r '.obfs.password // empty')
        cert_after=$(printf '%s' "$main_after" | jq -r '.tls.certificate_path')
        key_after=$(printf '%s' "$main_after" | jq -r '.tls.key_path')
        sni_after=$(printf '%s' "$main_after" | jq -r '.tls.server_name // empty')
        _atomic_modify_json "$CONFIG_FILE" '
            .inbounds |= map(
                if ((.tag // "") | startswith($prefix)) then
                    .users = [{password:$password}]
                    | .tls.certificate_path = $cert | .tls.key_path = $key
                    | if $sni != "" then .tls.server_name = $sni else . end
                    | if $obfs != "" then .obfs = {type:"salamander",password:$obfs} else del(.obfs) end
                else . end)
        ' --arg prefix "${tag}-hop-" --arg password "$hy2_password" --arg obfs "$hy2_obfs" --arg cert "$cert_after" --arg key "$key_after" --arg sni "$sni_after" || return 1
    fi

    _refresh_modified_node_artifacts "$tag" "$old_proxy_name" || return 1
    local check_result
    if ! check_result=$(_check_combined_config_files "$SINGBOX_BIN" "$CONFIG_FILE" 2>&1); then
        _error "节点修改后的配置校验失败："
        echo "$check_result"
        return 1
    fi
    if [ "$restart_needed" -eq 1 ]; then
        restart_attempted=1
        _manage_service restart || { _error "节点修改后服务重启失败。"; return 1; }
    fi
    committed=1
    trap - EXIT INT TERM
    rm -rf -- "$backup_dir" || _warn "节点修改事务快照清理失败: $backup_dir"
    export MAIN_CREATE_TX_ACTIVE=0 MAIN_CREATE_TX_NFT_SNAPSHOT_AVAILABLE=0
    if [ "$lock_owned" = "true" ]; then export SINGBOXLITE_LOCK_HELD=0; flock -u 8; exec 8>&-; fi
    _success "节点修改已保存并通过配置校验。"
)

_confirm_node_change() {
    local confirm
    read -r -p "确认保存并应用本次修改？[Y/n]: " confirm
    [[ "$confirm" =~ ^[Nn]$ ]] && return 1
    _modify_node_apply "$@"
}

_modify_node() {
    local primary_nodes node i=1 num count index tag type port display_name proxy_name variant
    local tags=() types=() ports=() names=()
    primary_nodes=$(_list_main_primary_inbounds)
    [ -n "$primary_nodes" ] || { _warning "当前没有可修改的主节点。"; return; }
    _info "--- 修改节点 ---"
    while IFS= read -r node; do
        [ -n "$node" ] || continue
        IFS=$'\t' read -r tag type port <<< "$(printf '%s' "$node" | jq -r '[.tag,.type,(.listen_port|tostring)] | @tsv')"
        proxy_name=$(_find_proxy_name "$port" "$type" "$tag")
        display_name=$(jq -r --arg tag "$tag" '.[$tag].name // empty' "$METADATA_FILE" 2>/dev/null)
        display_name=${display_name:-${proxy_name:-$tag}}
        tags+=("$tag"); types+=("$type"); ports+=("$port"); names+=("$display_name")
        variant=$(_detect_main_node_variant "$tag")
        echo -e "  ${CYAN}${i})${NC} ${display_name} (${YELLOW}${variant}${NC}) @ ${GREEN}${port}${NC}"
        ((i++))
    done <<< "$primary_nodes"
    read -r -p "请输入要修改的节点编号 (输入 0 返回): " num
    [[ "$num" =~ ^[0-9]+$ ]] || { _error "请输入有效编号。"; return 1; }
    [ "$num" -ne 0 ] || return
    count=${#tags[@]}; [ "$num" -le "$count" ] || { _error "编号超出范围。"; return 1; }
    index=$((num - 1)); tag=${tags[$index]}; type=${types[$index]}; port=${ports[$index]}; display_name=${names[$index]}
    variant=$(_detect_main_node_variant "$tag")
    proxy_name=$(_find_proxy_name "$port" "$type" "$tag")
    local expected_node expected_metadata choice
    expected_node=$(jq -cS --arg tag "$tag" '.inbounds[]? | select(.tag == $tag)' "$CONFIG_FILE") || return 1
    expected_metadata=$(jq -cS --arg tag "$tag" '.[$tag] // {}' "$METADATA_FILE") || return 1

    echo ""
    _info "当前节点: ${display_name} (${variant})"
    echo "  1) 修改节点名称"
    echo "  2) 修改客户端连接地址"
    echo "  3) 修改监听端口"
    case "$variant" in
        tuic) echo "  4) 修改 UUID 和密码" ;;
        shadowsocks-shadowtls) echo "  4) 修改 ShadowTLS 与内部 SS 密码" ;;
        *) echo "  4) 修改认证信息" ;;
    esac
    case "$variant" in
        vless-reality|vless-xhttp-reality|shadowsocks-shadowtls) echo "  5) 修改伪装域名/SNI" ;;
        vless-ws-tls|vless-grpc-tls|vless-xhttp-tls|trojan-ws-tls|anytls|hysteria2|tuic) echo "  5) 修改 SNI 与证书" ;;
    esac
    case "$variant" in
        vless-xhttp-reality) echo "  6) 重新生成 Reality 密钥和 Short ID"; echo "  7) 修改 XHTTP 路径" ;;
        vless-xhttp-tls) echo "  6) 修改 XHTTP 路径" ;;
        vless-reality) echo "  6) 重新生成 Reality 密钥和 Short ID" ;;
        vless-ws-tls|trojan-ws-tls) echo "  6) 修改 WebSocket 路径" ;;
        vless-grpc-tls) echo "  6) 修改 gRPC serviceName" ;;
        hysteria2) echo "  6) 修改 Salamander 混淆"; echo "  7) 修改端口跳跃"; echo "  8) 修改客户端带宽参数" ;;
    esac
    echo "  0) 返回"
    read -r -p "请选择修改项: " choice

    local value value2 current method cert_choice cert_path key_path skip_verify confirm
    case "$choice" in
        1)
            read -r -p "请输入新节点名称: " value
            [ -n "$value" ] && [[ "$value" != *$'\n'* ]] || { _error "节点名称不能为空或包含换行。"; return 1; }
            _info "节点名称: ${display_name} -> ${value}"
            _confirm_node_change "$tag" "$expected_node" "$expected_metadata" "$proxy_name" name "$value"
            ;;
        2)
            current=$(jq -r --arg tag "$tag" '.[$tag].clientServer // empty' "$METADATA_FILE")
            [ -n "$current" ] || current=$(_get_proxy_field "$proxy_name" '.server // ""')
            read -r -p "请输入新的客户端连接地址 (当前: ${current}): " value
            value=$(_normalize_client_server "$value")
            [ -n "$value" ] && [[ "$value" != *[[:space:]]* ]] && [[ "$value" != *"://"* ]] || { _error "连接地址格式无效，请只输入 IP 或域名。"; return 1; }
            _info "客户端连接地址: ${current} -> ${value}"
            _confirm_node_change "$tag" "$expected_node" "$expected_metadata" "$proxy_name" address "$value"
            ;;
        3) _modify_port "$tag" ;;
        4)
            case "$variant" in
                vless-*)
                    read -r -p "请输入新 UUID (回车随机生成): " value; value=${value:-$(${SINGBOX_BIN} generate uuid)}
                    [[ "$value" =~ ^[0-9A-Fa-f-]{36}$ ]] || { _error "UUID 格式无效。"; return 1; }
                    ;;
                trojan-ws-tls|hysteria2|anytls)
                    read -r -s -p "请输入新密码 (回车随机生成): " value; echo ""; value=${value:-$(${SINGBOX_BIN} generate rand --hex 16)}
                    ;;
                tuic)
                    read -r -p "请输入新 UUID (回车随机生成): " value; value=${value:-$(${SINGBOX_BIN} generate uuid)}
                    [[ "$value" =~ ^[0-9A-Fa-f-]{36}$ ]] || { _error "UUID 格式无效。"; return 1; }
                    read -r -s -p "请输入新密码 (回车随机生成): " value2; echo ""; value2=${value2:-$(${SINGBOX_BIN} generate rand --hex 16)}
                    ;;
                shadowsocks)
                    method=$(printf '%s' "$expected_node" | jq -r '.method')
                    read -r -s -p "请输入新密钥/密码 (回车按当前算法随机生成): " value; echo ""
                    [ -n "$value" ] || value=$(_generate_shadowsocks_password "$method") || return 1
                    ;;
                shadowsocks-shadowtls)
                    read -r -s -p "请输入新 ShadowTLS 密码 (回车随机生成): " value; echo ""; value=${value:-$(${SINGBOX_BIN} generate rand --hex 16)}
                    read -r -s -p "请输入新内部 SS 密钥 (回车随机生成): " value2; echo ""; value2=${value2:-$(${SINGBOX_BIN} generate rand --base64 32)}
                    ;;
            esac
            [ -n "$value" ] || { _error "认证信息不能为空。"; return 1; }
            _info "认证信息将被更新（新凭据不会在确认信息中显示）。"
            _confirm_node_change "$tag" "$expected_node" "$expected_metadata" "$proxy_name" auth "$value" "$value2"
            ;;
        5)
            case "$variant" in
                vless-reality|vless-xhttp-reality)
                    current=$(printf '%s' "$expected_node" | jq -r '.tls.reality.handshake.server // .tls.server_name // empty')
                    read -r -p "请输入新伪装域名/SNI (当前: ${current}): " value
                    [[ "$value" =~ ^[A-Za-z0-9._-]+$ ]] || { _error "域名/SNI 格式无效。"; return 1; }
                    _confirm_node_change "$tag" "$expected_node" "$expected_metadata" "$proxy_name" identity "$value"
                    ;;
                shadowsocks-shadowtls)
                    current=$(printf '%s' "$expected_node" | jq -r '.handshake.server // empty')
                    read -r -p "请输入新伪装域名 (当前: ${current}): " value
                    [[ "$value" =~ ^[A-Za-z0-9._-]+$ ]] || { _error "伪装域名格式无效。"; return 1; }
                    _confirm_node_change "$tag" "$expected_node" "$expected_metadata" "$proxy_name" identity "$value"
                    ;;
                vless-ws-tls|vless-grpc-tls|vless-xhttp-tls|trojan-ws-tls|anytls|hysteria2|tuic)
                    current=$(printf '%s' "$expected_node" | jq -r '.tls.server_name // empty')
                    [ -n "$current" ] || current=$(_get_proxy_field "$proxy_name" '.sni // .servername // ""')
                    read -r -p "请输入新 SNI/证书域名 (当前: ${current}): " value
                    [[ "$value" =~ ^[A-Za-z0-9._-]+$ ]] || { _error "域名/SNI 格式无效。"; return 1; }
                    echo "  1) 重新生成脚本管理的自签证书"
                    echo "  2) 使用自定义证书和私钥"
                    read -r -p "请选择证书方式 [1-2] (默认: 1): " cert_choice; cert_choice=${cert_choice:-1}
                    if [ "$cert_choice" = "1" ]; then
                        _confirm_node_change "$tag" "$expected_node" "$expected_metadata" "$proxy_name" identity "$value" self_signed
                    elif [ "$cert_choice" = "2" ]; then
                        read -r -p "请输入证书完整路径: " cert_path
                        read -r -p "请输入私钥完整路径: " key_path
                        _validate_tls_key_pair "$cert_path" "$key_path" || return 1
                        read -r -p "客户端是否跳过证书链验证？[y/N]: " confirm
                        skip_verify=false; [[ "$confirm" =~ ^[Yy]$ ]] && skip_verify=true
                        _confirm_node_change "$tag" "$expected_node" "$expected_metadata" "$proxy_name" identity "$value" custom "$cert_path" "$key_path" "$skip_verify"
                    else
                        _error "无效选择。"; return 1
                    fi
                    ;;
                *) _error "该节点没有 SNI/证书修改项。"; return 1 ;;
            esac
            ;;
        6)
            case "$variant" in
                vless-reality|vless-xhttp-reality)
                    read -r -p "重新生成后旧客户端将立即失效，确认继续？[y/N]: " confirm
                    [[ "$confirm" =~ ^[Yy]$ ]] || return
                    _modify_node_apply "$tag" "$expected_node" "$expected_metadata" "$proxy_name" reality_keys
                    ;;
                vless-xhttp-tls)
                    current=$(printf '%s' "$expected_node" | jq -r '.transport.path // "/"')
                    read -r -p "请输入新 XHTTP 路径 (当前: ${current}): " value
                    if [[ "$value" != /* || "$value" == *[[:space:]?#]* ]]; then
                        _error "XHTTP 路径须以 / 开头，且不能包含空白、? 或 #。"
                        return 1
                    fi
                    _confirm_node_change "$tag" "$expected_node" "$expected_metadata" "$proxy_name" transport "$value"
                    ;;
                vless-ws-tls|trojan-ws-tls)
                    current=$(printf '%s' "$expected_node" | jq -r '.transport.path // "/"')
                    read -r -p "请输入新 WebSocket 路径 (当前: ${current}): " value
                    [ -n "$value" ] || { _error "路径不能为空。"; return 1; }; [[ "$value" == /* ]] || value="/$value"
                    _confirm_node_change "$tag" "$expected_node" "$expected_metadata" "$proxy_name" transport "$value"
                    ;;
                vless-grpc-tls)
                    current=$(printf '%s' "$expected_node" | jq -r '.transport.service_name // empty')
                    read -r -p "请输入新 gRPC serviceName (当前: ${current}): " value
                    [ -n "$value" ] && [[ "$value" != *[[:space:]]* ]] || { _error "serviceName 不能为空或包含空白。"; return 1; }
                    _confirm_node_change "$tag" "$expected_node" "$expected_metadata" "$proxy_name" transport "$value"
                    ;;
                hysteria2)
                    echo "  1) 开启/重新生成 Salamander 密码"; echo "  2) 关闭混淆"
                    read -r -p "请选择 [1-2]: " value2
                    if [ "$value2" = "1" ]; then read -r -s -p "请输入混淆密码 (回车随机): " value; echo ""; value=${value:-$(${SINGBOX_BIN} generate rand --hex 16)}; elif [ "$value2" = "2" ]; then value=""; else _error "无效选择。"; return 1; fi
                    _confirm_node_change "$tag" "$expected_node" "$expected_metadata" "$proxy_name" hy2_obfs "$value"
                    ;;
                *) _error "该节点没有此修改项。"; return 1 ;;
            esac
            ;;
        7)
            if [ "$variant" = "vless-xhttp-reality" ]; then
                current=$(printf '%s' "$expected_node" | jq -r '.transport.path // "/"')
                read -r -p "请输入新 XHTTP 路径 (当前: ${current}): " value
                if [[ "$value" != /* || "$value" == *[[:space:]?#]* ]]; then
                    _error "XHTTP 路径须以 / 开头，且不能包含空白、? 或 #。"
                    return 1
                fi
                _confirm_node_change "$tag" "$expected_node" "$expected_metadata" "$proxy_name" transport "$value"
            else
            [ "$variant" = "hysteria2" ] || { _error "该节点没有端口跳跃。"; return 1; }
            current=$(jq -r --arg tag "$tag" '.[$tag].portHopping // "未启用"' "$METADATA_FILE")
            read -r -p "请输入新跳跃范围 start-end，输入 none 关闭 (当前: ${current}): " value
            if [ "$value" = "none" ]; then value=""; else
                [[ "$value" =~ ^([0-9]+)-([0-9]+)$ ]] || { _error "范围格式无效。"; return 1; }
                [ "${BASH_REMATCH[1]}" -ge 1 ] && [ "${BASH_REMATCH[2]}" -le 65535 ] && [ "${BASH_REMATCH[1]}" -le "${BASH_REMATCH[2]}" ] || { _error "跳跃范围无效。"; return 1; }
            fi
            _confirm_node_change "$tag" "$expected_node" "$expected_metadata" "$proxy_name" hy2_hop "$value"
            fi
            ;;
        8)
            [ "$variant" = "hysteria2" ] || { _error "该节点没有带宽参数。"; return 1; }
            read -r -p "请输入客户端上行 Mbps: " value
            read -r -p "请输入客户端下行 Mbps: " value2
            [[ "$value" =~ ^[0-9]+$ && "$value2" =~ ^[0-9]+$ ]] && [ "$value" -ge 1 ] && [ "$value2" -ge 1 ] || { _error "带宽必须是正整数。"; return 1; }
            _confirm_node_change "$tag" "$expected_node" "$expected_metadata" "$proxy_name" hy2_bandwidth "$value" "$value2"
            ;;
        0) return ;;
        *) _error "无效选择。"; return 1 ;;
    esac
}

# --- 更新管理脚本 ---
_download_bash_script_atomic() {
    local url="$1" target="$2" label="${3:-脚本}"
    [[ "$url" == https://* ]] || { _error "拒绝从非 HTTPS 地址下载 ${label}。"; return 1; }
    mkdir -p "$(dirname "$target")" || return 1
    local tmp
    tmp=$(mktemp "$(dirname "$target")/.${label}.new.XXXXXX") || return 1
    if ! curl -fsSL --retry 3 --connect-timeout 15 -o "$tmp" "$url" || [ ! -s "$tmp" ]; then
        rm -f "$tmp"
        _error "${label} 下载失败或内容为空。"
        return 1
    fi
    if ! head -n 1 "$tmp" | grep -q '^#!/bin/bash' || ! bash -n "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        _error "${label} 未通过 Bash 脚本格式/语法校验，已拒绝覆盖。"
        return 1
    fi
    chmod 755 "$tmp" || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$target" || { rm -f "$tmp"; return 1; }
}

_update_script_locked() {
    _info "--- 更新脚本 (来源: ${GITHUB_REPO}@${GITHUB_BRANCH}) ---"

    if [ -z "$SCRIPT_UPDATE_URL" ] || [[ "$SCRIPT_UPDATE_URL" == *"YOUR_GITHUB"* ]]; then
        _error "尚未配置有效的 GitHub 仓库地址（GITHUB_REPO / SB_GITHUB_REPO）。"
        return 1
    fi

    local cache_bust downloaded_version stage backup
    cache_bust=$(date +%s)
    mkdir -p "$(dirname "$SELF_SCRIPT_PATH")" || return 1
    stage=$(mktemp "$(dirname "$SELF_SCRIPT_PATH")/.singbox.sh.stage.XXXXXX") || return 1
    rm -f -- "$stage"

    _info "正在下载并校验 singbox.sh..."
    if ! _download_bash_script_atomic "${SCRIPT_UPDATE_URL}?v=${cache_bust}" "$stage" "singbox.sh"; then
        rm -f -- "$stage"
        _error "脚本下载或语法校验失败；本地文件未修改。"
        return 1
    fi

    downloaded_version=$(sed -n 's/^export SCRIPT_VERSION="\([^"]*\)".*/\1/p' "$stage" | head -n 1)
    if [ -z "$downloaded_version" ]; then
        rm -f -- "$stage"
        _error "下载的主脚本缺少 SCRIPT_VERSION，已拒绝更新。"
        return 1
    fi
    if [[ "$SCRIPT_VERSION" =~ ^[0-9]+$ && "$downloaded_version" =~ ^[0-9]+$ ]] \
        && [ "$((10#$downloaded_version))" -lt "$((10#$SCRIPT_VERSION))" ]; then
        rm -f -- "$stage"
        _error "仓库版本 v${downloaded_version} 低于本地 v${SCRIPT_VERSION}，已拒绝自动降级。"
        return 1
    fi

    if [ -x "$SELF_SCRIPT_PATH" ] && cmp -s -- "$stage" "$SELF_SCRIPT_PATH"; then
        rm -f -- "$stage"
        _info "脚本内容无变化（当前已是最新 v${downloaded_version}）。"
        return 0
    fi

    backup=$(mktemp "$(dirname "$SELF_SCRIPT_PATH")/.singbox.sh.rollback.XXXXXX") || { rm -f -- "$stage"; return 1; }
    if ! cp -p -- "$SELF_SCRIPT_PATH" "$backup"; then
        rm -f -- "$stage" "$backup"
        return 1
    fi

    if ! chmod 755 "$stage" || ! mv -f -- "$stage" "$SELF_SCRIPT_PATH"; then
        mv -f -- "$backup" "$SELF_SCRIPT_PATH" 2>/dev/null || true
        rm -f -- "$stage" "$backup"
        _error "脚本替换失败，已恢复原脚本。"
        return 1
    fi

    rm -f -- "$backup"
    _success "脚本已完成更新：v${SCRIPT_VERSION} -> v${downloaded_version}"
    _info "请重新运行脚本以应用更新："
    echo -e "${YELLOW}bash ${SELF_SCRIPT_PATH}${NC}"
    return 0
}

_update_script() {
    _with_state_lock _update_script_locked
    local rc=$?
    [ "$rc" -eq 0 ] && exit 0
    return "$rc"
}

# 守卫函数：检查 sing-box 核心是否已安装
_require_singbox() {
    if [ ! -f "${SINGBOX_BIN}" ]; then
        _error "此功能需要先安装官方 sing-box 或自维护 Biao-Box 核心。请前往主菜单【服务与核心】-> [9] 进行安装。"
        return 1
    fi
    return 0
}

# 当前 /usr/local/bin/sing-box 是否为自维护 Biao-Box。
_singbox_core_is_biaobox() {
    [ -x "${SINGBOX_BIN}" ] || return 1
    local ver
    ver=$(${SINGBOX_BIN} version 2>/dev/null | head -n 1)
    printf '%s' "$ver" | grep -Eqi 'biaobox|Biao-Box'
}

# 列出主配置中已部署的 XHTTP 入站标签（去重）。
_singbox_xhttp_inbound_tags() {
    local file seen="" tag
    for file in "${CONFIG_FILE:-}" "${SINGBOX_DIR}/config.json"; do
        [ -n "$file" ] && [ -f "$file" ] || continue
        case " ${seen} " in
            *" ${file} "*) continue ;;
        esac
        seen="${seen} ${file}"
        while IFS= read -r tag; do
            [ -n "$tag" ] && printf '%s\n' "$tag"
        done < <(jq -r '.inbounds[]? | select((.transport.type // "") == "xhttp") | .tag // empty' "$file" 2>/dev/null)
    done | awk 'NF && !seen[$0]++'
}

# 已部署 XHTTP 入站时禁止安装/切换到官方核心，且必须在替换二进制之前返回。
_refuse_official_core_if_xhttp_present() {
    local tags tag_list
    tags=$(_singbox_xhttp_inbound_tags) || tags=""
    [ -n "$tags" ] || return 0
    tag_list=$(printf '%s\n' "$tags" | paste -sd ', ' -)
    _error "当前配置已部署 XHTTP 入站（${tag_list}），官方 sing-box 无法启动这些入站，已禁止切换到官方核心。"
    _info "请先删除这些 XHTTP 入站，或继续使用主菜单 [9] → [3] 自维护 Biao-Box。"
    return 1
}

# XHTTP 入站只能由本仓库维护的 Biao-Box 运行。
_require_biaobox_core() {
    _require_singbox || return 1
    if ! _singbox_core_is_biaobox; then
        local ver
        ver=$(${SINGBOX_BIN} version 2>/dev/null | head -n 1)
        _error "当前核心不是 Biao-Box（${ver:-未知}）。官方 sing-box 无法启动 XHTTP 入站（VLESS + XHTTP + Reality / VLESS + XHTTP + TLS）。"
        _info "请前往主菜单 [9] → [3] 安装自维护版 Biao-Box。"
        return 1
    fi
    return 0
}

# [安装/更新核心] — 官方最新稳定版、自维护版、官方锁定版
_install_or_update_singbox() {
    local current_ver="未安装" current_label="未安装" choice confirm lock_ver ver_line
    if [ -f "${SINGBOX_BIN}" ]; then
        ver_line=$(${SINGBOX_BIN} version 2>/dev/null | head -n1)
        current_ver=$(printf '%s' "$ver_line" | awk '{print $3}')
        [ -n "$current_ver" ] || current_ver="未知"
        if printf '%s' "$ver_line" | grep -Eqi 'Biao-Box|biao-box|sblite-core'; then
            current_label="自维护 Biao-Box v${current_ver}"
        else
            current_label="官方 sing-box v${current_ver}"
        fi
    fi

    clear
    echo -e "${CYAN}"
    echo '  ╔═══════════════════════════════════════╗'
    echo '  ║           安装/更新核心               ║'
    echo '  ╚═══════════════════════════════════════╝'
    echo -e "${NC}"
    _info "官方核心来自 SagerNet/sing-box；自维护版来自 ${BIAO_BOX_REPO}。"
    _warn "VLESS + XHTTP + Reality 必须使用自维护 Biao-Box；官方 sing-box 无法启动该入站。"
    if [ "$current_ver" = "未安装" ]; then
        echo -e "  当前核心: ${YELLOW}未安装${NC}"
    else
        echo -e "  当前核心: ${GREEN}${current_label}${NC}"
    fi

    if lock_ver=$(_singbox_official_lock_version); then
        if [ "$lock_ver" = "$SINGBOX_FIXED_VERSION" ]; then
            echo -e "  版本策略: ${YELLOW}官方锁定（目标 v${SINGBOX_FIXED_VERSION}）${NC}"
        else
            echo -e "  版本策略: ${YELLOW}官方锁定（锁文件 v${lock_ver}，脚本目标 v${SINGBOX_FIXED_VERSION}）${NC}"
            _warn "可用 [2] 安装并更新为官方锁定版 v${SINGBOX_FIXED_VERSION}；[1] 官方升级仍被拒绝，[3] 仍可改装自维护版。"
        fi
    else
        echo -e "  版本策略: ${GREEN}未锁定（[1] 跟随官方最新稳定版）${NC}"
    fi
    echo ""
    echo -e "    ${GREEN}[1]${NC} 安装/更新官方最新稳定版（SagerNet/sing-box，跟随 latest）"
    echo -e "    ${GREEN}[2]${NC} 安装官方锁定版 v${SINGBOX_FIXED_VERSION}（安装后禁止官方升级）"
    echo -e "    ${GREEN}[3]${NC} 安装自维护版（Biao-Box，${BIAO_BOX_REPO} 最新稳定版）"
    echo -e "    ${YELLOW}[0]${NC} 返回主菜单"
    echo ""
    read -r -p "  请选择 [0-3]: " choice
    case "$choice" in
        1)
            if _singbox_core_is_locked; then
                _error "官方锁定已启用，无法通过 [1] 升级官方核心。"
                _info "可用 [2] 重装官方锁定版 v${SINGBOX_FIXED_VERSION}，或选择 [3] 改装自维护版。"
                return 1
            fi
            _do_update_singbox latest
            ;;
        2)
            if ! _singbox_core_is_locked; then
                _warn "安装完成后将锁定官方 sing-box v${SINGBOX_FIXED_VERSION}，之后不能通过 [1] 升级官方核心。仍可改装 [3] 自维护版。"
                read -r -p "  确认安装并锁定官方 v${SINGBOX_FIXED_VERSION}？(y/N): " confirm
                [[ "$confirm" =~ ^[Yy]$ ]] || { _info "已取消官方锁定版安装。"; return 0; }
            fi
            _do_update_singbox official-locked
            ;;
        3)
            if _singbox_core_is_locked; then
                _warn "当前已启用官方锁定。改装自维护版不会解除官方锁，之后仍不能通过 [1] 升级官方核心。"
                read -r -p "  确认改装自维护版 Biao-Box？(y/N): " confirm
                [[ "$confirm" =~ ^[Yy]$ ]] || { _info "已取消自维护版安装。"; return 0; }
            fi
            _do_update_singbox biaobox
            ;;
        0) return 0 ;;
        *) _error "无效输入，请选择 [0-3]。"; return 1 ;;
    esac
}

# 执行官方 / 自维护核心的安装或更新。
# 目标：latest（官方最新稳定版）、official-locked（官方锁定版）、biaobox（自维护版）。
_do_update_singbox() {
    local install_target="${1:-latest}" family="official"
    case "$install_target" in
        latest|official-latest)
            install_target="latest"
            if _singbox_core_is_locked; then
                _error "官方锁定已启用，拒绝执行官方核心升级。"
                _info "可用 [9] → [2] 重装官方锁定版，或 [9] → [3] 改装自维护版。"
                return 1
            fi
            ;;
        official-locked|"$SINGBOX_FIXED_VERSION")
            install_target="official-locked"
            ;;
        biaobox)
            family="biaobox"
            ;;
        *)
            _error "无效的核心安装目标: ${install_target}"
            return 1
            ;;
    esac

    if [ "$family" != "biaobox" ]; then
        # 在安装依赖和替换官方二进制之前拦截已部署的 XHTTP 入站。
        _refuse_official_core_if_xhttp_present || return 1
    fi

    if [ "$family" = "biaobox" ]; then
        _info "--- 安装/更新自维护版 Biao-Box ---"
    elif [ "$install_target" = "official-locked" ]; then
        _info "--- 安装官方锁定版 sing-box v${SINGBOX_FIXED_VERSION} ---"
    else
        _info "--- 安装/更新官方最新稳定版 sing-box ---"
    fi
    # 更新核心时复用已验证的依赖缓存，避免在 128M 容器中再次触发 apk
    # 的高峰内存占用；缓存缺项时 _install_dependencies 仍会自愈安装。
    _install_dependencies
    if ! _install_sing_box "$install_target"; then
        _error "核心安装/更新失败。"
        return 1
    fi

    _success "核心已暂存，正在执行配置和服务验证。"
    if [ ! -f "${CONFIG_FILE}" ] || [ ! -f "${CLASH_JSON_FILE}" ] || [ ! -f "${CLASH_YAML_FILE}" ]; then
        _info "检测到主配置文件缺失，正在初始化..."
        _initialize_config_files || { _rollback_singbox_binary; return 1; }
    fi
    _ensure_zero_log_config >/dev/null 2>&1 || true
    _secure_state_permissions

    local check_result
    if ! check_result=$(_check_combined_config_files "$SINGBOX_BIN" "$CONFIG_FILE" 2>&1); then
        _error "新核心未通过 config.json 校验，正在恢复旧核心："
        echo "$check_result"
        _rollback_singbox_binary
        return 1
    fi

    _create_service_files
    _purge_legacy_logs
    _info "正在启动/重启 sing-box 服务（低内存零日志）..."
    if ! _manage_service restart; then
        _error "新核心启动失败，正在恢复旧核心。"
        _rollback_singbox_binary
        if [ -x "$SINGBOX_BIN" ]; then _manage_service restart >/dev/null 2>&1 || true; fi
        return 1
    fi

    if [ "$install_target" = "official-locked" ]; then
        if ! _write_singbox_core_lock; then
            _error "官方锁定写入失败，正在恢复旧核心。"
            _manage_service stop >/dev/null 2>&1 || true
            _rollback_singbox_binary
            if [ -x "$SINGBOX_BIN" ]; then _manage_service restart >/dev/null 2>&1 || true; fi
            return 1
        fi
        _secure_state_permissions
    fi
    _commit_singbox_binary
    if [ "$install_target" = "official-locked" ]; then
        _success "[主] 服务已使用官方锁定核心 v${SINGBOX_FIXED_VERSION} 启动，官方升级锁已生效（仍可改装自维护版）。"
    elif [ "$family" = "biaobox" ]; then
        _success "[主] 服务已使用自维护 Biao-Box v${SINGBOX_STAGED_VERSION:-未知} 启动，更新已提交。"
    else
        _success "[主] 服务已使用官方最新稳定核心 v${SINGBOX_STAGED_VERSION:-未知} 启动，更新已提交。"
    fi
}

_main_menu() {
    while true; do
        clear
        # ASCII Logo
        echo -e "${CYAN}"
        echo '  ____  _             ____            '
        echo ' / ___|(_)_ __   __ _| __ )  _____  __'
        echo ' \___ \| | '\''_ \ / _` |  _ \ / _ \ \/ /'
        echo '  ___) | | | | | (_| | |_) | (_) >  < '
        echo ' |____/|_|_| |_|\__, |____/ \___/_/\_\'
        echo '                |___/  LowMem · ZeroLog'
        echo -e "${NC}"
        
        echo -e "${CYAN}"
        echo "  ╔═══════════════════════════════════════╗"
        echo "  ║   sing-box 低内存无日志脚本 v${SCRIPT_VERSION}       ║"
        echo "  ╚═══════════════════════════════════════╝"
        echo -e "${NC}"
        echo ""
        
        # 获取系统信息
        local os_info="未知"
        if [ -f /etc/os-release ]; then
            os_info=$(grep -E "^PRETTY_NAME=" /etc/os-release 2>/dev/null | cut -d'"' -f2 | head -1)
            [ -z "$os_info" ] && os_info=$(grep -E "^NAME=" /etc/os-release 2>/dev/null | cut -d'"' -f2 | head -1)
        fi
        [ -z "$os_info" ] && os_info=$(uname -s)

        local total_mem_mb mem_limit_mb gogc_val maxprocs_val maxprocs_display="" disk_avail mem_used_mb
        total_mem_mb=$(_get_total_mem_mb)
        mem_limit_mb=$(_get_mem_limit)
        gogc_val=$(_get_gogc)
        maxprocs_val=$(_get_gomaxprocs)
        [ -n "$maxprocs_val" ] && maxprocs_display=", P=${maxprocs_val}"
        mem_used_mb=$(_get_mem_used_mb)
        disk_avail=$(df -h / 2>/dev/null | awk 'NR==2 {print $4}')
        
        # 获取 Sing-box 版本和状态
        local sb_version=""
        local service_status="○ 未知"
        local node_count="0"
        if [ -f "$SINGBOX_BIN" ]; then
            sb_version=" v$($SINGBOX_BIN version 2>/dev/null | head -n1 | awk '{print $3}')"
            if _singbox_core_is_locked; then
                sb_version="${sb_version} [官方锁定]"
            fi
            if [ "$INIT_SYSTEM" == "systemd" ]; then
                if systemctl is-active --quiet sing-box 2>/dev/null; then
                    service_status="${GREEN}● 运行中${NC}"
                else
                    service_status="${RED}○ 已停止${NC}"
                fi
            elif [ "$INIT_SYSTEM" == "openrc" ]; then
                if rc-service sing-box status 2>/dev/null | grep -q "started"; then
                    service_status="${GREEN}● 运行中${NC}"
                else
                    service_status="${RED}○ 已停止${NC}"
                fi
            elif [ "$INIT_SYSTEM" == "direct" ]; then
                if _is_pid_file_running_cmd "$PID_FILE" "$SINGBOX_BIN"; then
                    service_status="${GREEN}● 运行中${NC}"
                else
                    service_status="${RED}○ 已停止${NC}"
                fi
            fi
            if [ -s "$CONFIG_FILE" ]; then
                node_count=$(_list_main_primary_inbounds | awk 'NF {c++} END {print c+0}')
            fi
        else
            service_status="${RED}○ 未安装${NC}"
        fi
        
        echo -e "  系统: ${CYAN}${os_info}${NC}  |  模式: ${CYAN}${INIT_SYSTEM}${NC}"
        echo -e "  内存: ${CYAN}${mem_used_mb:-?}/${total_mem_mb}MB${NC} (软限 ${mem_limit_mb}MiB, GOGC=${gogc_val}${maxprocs_display})  |  磁盘可用: ${CYAN}${disk_avail:-?}${NC}"
        echo -e "  Sing-box${CYAN}${sb_version}${NC}: ${service_status} (${node_count}节点)  |  日志: ${GREEN}已禁用(零落盘)${NC}"
        echo ""
        
        echo -e "  ${CYAN}【节点与 Clash 订阅】${NC}"
        echo -e "    ${GREEN}[1]${NC} 添加节点 (Clash/Mihomo)   ${GREEN}[2]${NC} 查看节点 / 导出 Clash 配置"
        echo -e "    ${GREEN}[3]${NC} 修改节点                  ${GREEN}[4]${NC} 删除节点"
        echo ""
        
        echo -e "  ${CYAN}【服务与核心】${NC}"
        echo -e "    ${GREEN}[5]${NC} 重启服务                  ${GREEN}[6]${NC} 停止服务"
        echo -e "    ${GREEN}[7]${NC} 查看运行状态              ${GREEN}[8]${NC} 检查配置文件"
        echo -e "    ${GREEN}[9]${NC} 安装/更新 sing-box 核心   ${GREEN}[10]${NC} 定时重启设置"
        echo ""
        
        echo -e "  ${CYAN}【系统与维护】${NC}"
        echo -e "    ${GREEN}[11]${NC} DNS 设置                 ${GREEN}[12]${NC} 时间诊断/校时"
        echo -e "    ${GREEN}[13]${NC} 系统低空间/无日志优化    ${GREEN}[14]${NC} 更新脚本"
        echo -e "    ${RED}[15]${NC} 卸载脚本"
        echo ""
        
        echo -e "  ─────────────────────────────────────────────────"
        echo -e "    ${YELLOW}[0]${NC} 退出脚本"
        echo ""
        
        read -p "  请输入选项 [0-15]: " choice
 
        case $choice in
            1) _require_singbox && _show_add_node_menu ;;
            2) _require_singbox && _view_nodes ;;
            3) _require_singbox && _modify_node ;;
            4) _require_singbox && _delete_node ;;
            5) _require_singbox && _manage_service "restart" ;;
            6) _require_singbox && _manage_service "stop" ;;
            7) _require_singbox && _manage_service "status" ;;
            8) _require_singbox && _check_config ;;
            9) _install_or_update_singbox ;;
            10) _require_singbox && _scheduled_restart_menu ;;
            11) _require_singbox && _dns_config_menu ;;
            12) _time_menu ;;
            13) _system_lowmem_optimize_menu ;;
            14) _update_script ;;
            15) _uninstall ;;
            0) exit 0 ;;
            *) _error "无效输入，请重试。" ;;
        esac
        echo
        _read_continue_key "按回车返回主菜单..."
    done
}

    # 定时重启功能 - 零依赖版本 (Systemd Timer & OpenRC Logic)
    _scheduled_restart_menu() {
        clear
        echo -e "${CYAN}"
        echo '  ╔═══════════════════════════════════════╗'
        echo '  ║         定时重启 sing-box             ║'
        echo '  ╚═══════════════════════════════════════╝'
        echo -e "${NC}"
        echo ""
        
        # [!] 零依赖策略：不再安装 cron
        # 仅简单的环境预判
        if [ "$INIT_SYSTEM" == "direct" ]; then
            _error "未能识别系统初始化环境 (systemd/openrc)，定时重启功能暂不可用。"
            _read_continue_key "按回车返回..."
            return
        fi

    
    # 获取服务器时间信息
    local server_time=$(date '+%Y-%m-%d %H:%M:%S')
    local server_tz_offset=$(date +%z)  # 如: +0800, +0000, -0500
    local server_tz_name=$(date +%Z 2>/dev/null || echo "Unknown")  # 如: CST, UTC
    
    # 解析时区偏移 (格式: +0800 或 -0500)
    local offset_sign="${server_tz_offset:0:1}"
    local offset_hours="${server_tz_offset:1:2}"
    local offset_mins="${server_tz_offset:3:2}"
    
    # 去除前导零
    offset_hours=$((10#$offset_hours))
    offset_mins=$((10#$offset_mins))
    
    # 计算总偏移分钟数
    local server_offset_mins=$((offset_hours * 60 + offset_mins))
    if [ "$offset_sign" == "-" ]; then
        server_offset_mins=$((-server_offset_mins))
    fi
    
    # 北京时间 = UTC+8 = +480 分钟
    local beijing_offset_mins=480
    local diff_mins=$((beijing_offset_mins - server_offset_mins))
    local diff_hours=$((diff_mins / 60))
    local diff_remaining_mins=$((diff_mins % 60))
    
    # 格式化显示
    local diff_display=""
    if [ $diff_mins -gt 0 ]; then
        diff_display="北京时间比服务器快 ${diff_hours} 小时"
        if [ $diff_remaining_mins -ne 0 ]; then
            diff_display="${diff_display} ${diff_remaining_mins} 分钟"
        fi
    elif [ $diff_mins -lt 0 ]; then
        diff_display="北京时间比服务器慢 $((-diff_hours)) 小时"
        if [ $diff_remaining_mins -ne 0 ]; then
            diff_display="${diff_display} $((-diff_remaining_mins)) 分钟"
        fi
    else
        diff_display="服务器与北京时间同步"
    fi
    
    # 检查当前定时任务状态
    local cron_status="未设置"
    local cron_time=""
    
    if [ "$INIT_SYSTEM" == "systemd" ]; then
        if [ -f "/etc/systemd/system/sing-box-restart.timer" ]; then
            cron_time=$(grep "OnCalendar" /etc/systemd/system/sing-box-restart.timer | cut -d' ' -f2 | cut -d: -f1,2)
            cron_status="已启用 (每天 ${cron_time} 重启 - Systemd)"
        fi
    elif [ "$INIT_SYSTEM" == "openrc" ]; then
        if [ -f "/etc/init.d/sing-box-timer" ] && rc-service sing-box-timer status &>/dev/null; then
            cron_time=$(grep "RESTART_TIME=" /etc/init.d/sing-box-timer | cut -d'"' -f2)
            cron_status="已启用 (每天 ${cron_time} 重启 - OpenRC)"
        fi
    fi
    
    echo -e "  ${CYAN}【服务器时间信息】${NC}"
    echo -e "    当前时间: ${GREEN}${server_time}${NC}"
    echo -e "    时区: ${GREEN}${server_tz_name} (UTC${server_tz_offset})${NC}"
    echo -e "    与北京时间: ${YELLOW}${diff_display}${NC}"
    echo ""
    echo -e "  ${CYAN}【定时重启状态】${NC}"
    if [ "$cron_status" != "未设置" ]; then
        echo -e "    状态: ${GREEN}${cron_status}${NC}"
    else
        echo -e "    状态: ${YELLOW}${cron_status}${NC}"
    fi
    echo ""
    echo -e "  ─────────────────────────────────────────"
    echo -e "    ${GREEN}[1]${NC} 设置定时重启"
    echo -e "    ${GREEN}[2]${NC} 查看当前设置"
    echo -e "    ${RED}[3]${NC} 取消定时重启"
    echo ""
    echo -e "    ${YELLOW}[0]${NC} 返回主菜单"
    echo ""
    
    read -p "  请输入选项 [0-3]: " choice
    
    case $choice in
        1)
            echo ""
            echo -e "  ${CYAN}设置定时重启时间${NC}"
            echo -e "  提示: 输入服务器时区的时间 (24小时制)"
            echo ""
            read -p "  请输入重启时间 (格式 HH:MM, 如 04:30): " restart_time
            
            # 验证时间格式
            if [[ ! "$restart_time" =~ ^([0-1]?[0-9]|2[0-3]):([0-5][0-9])$ ]]; then
                _error "时间格式错误！请使用 HH:MM 格式 (如 04:30)"
                return
            fi
            
            local hour=$(echo "$restart_time" | cut -d: -f1)
            local min=$(echo "$restart_time" | cut -d: -f2)
            local time_str=$(printf "%02d:%02d" "$((10#$hour))" "$((10#$min))")

            if [ "$INIT_SYSTEM" == "systemd" ]; then
                # Systemd Timer 方案（零日志）
                cat > /etc/systemd/system/sing-box-restart.service <<EOF
[Unit]
Description=Sing-box Scheduled Restart
[Service]
Type=oneshot
ExecStart=/usr/bin/systemctl restart sing-box
StandardOutput=null
StandardError=null
EOF
                cat > /etc/systemd/system/sing-box-restart.timer <<EOF
[Unit]
Description=Sing-box Scheduled Restart Timer
[Timer]
OnCalendar=*-*-* ${time_str}:00
Persistent=true
[Install]
WantedBy=timers.target
EOF
                systemctl daemon-reload
                systemctl enable --now sing-box-restart.timer
            elif [ "$INIT_SYSTEM" == "openrc" ]; then
                # OpenRC 调度服务方案（使用 /bin/sh 极省内存，仅约 0.4MB，零日志）
                cat > /usr/local/bin/sb-timer.sh <<EOF
#!/bin/sh
TARGET_TIME="\$1"
while true; do
    [ "\$(date +%H:%M)" = "\$TARGET_TIME" ] && rc-service sing-box restart >/dev/null 2>&1 && sleep 61
    sleep 30
done
EOF
                chmod +x /usr/local/bin/sb-timer.sh
                cat > /etc/init.d/sing-box-timer <<EOF
#!/sbin/openrc-run
description="Sing-box Scheduled Restart Timer"
command="/usr/local/bin/sb-timer.sh"
command_args="${time_str}"
pidfile="/run/sing-box-timer.pid"
command_background=true
output_log="/dev/null"
error_log="/dev/null"
RESTART_TIME="${time_str}"
EOF
                chmod +x /etc/init.d/sing-box-timer
                rc-service sing-box-timer restart 2>/dev/null
                rc-update add sing-box-timer default 2>/dev/null
            fi
            
            _success "定时重启已通过 ${INIT_SYSTEM} 原生组件设置完成！"
            echo ""
            echo -e "  重启时间: ${GREEN}每天 ${time_str}${NC} (服务器时区)"
                
                # 计算对应的北京时间
                local beijing_hour=$((hour + diff_hours))
                local beijing_min=$((min + diff_remaining_mins))
                
                # 处理分钟溢出
                if [ $beijing_min -ge 60 ]; then
                    beijing_min=$((beijing_min - 60))
                    beijing_hour=$((beijing_hour + 1))
                elif [ $beijing_min -lt 0 ]; then
                    beijing_min=$((beijing_min + 60))
                    beijing_hour=$((beijing_hour - 1))
                fi
                
                # 处理小时溢出
                if [ $beijing_hour -ge 24 ]; then
                    beijing_hour=$((beijing_hour - 24))
                elif [ $beijing_hour -lt 0 ]; then
                    beijing_hour=$((beijing_hour + 24))
                fi
                
                echo -e "  对应北京时间: ${YELLOW}$(printf "%02d:%02d" "$beijing_hour" "$beijing_min")${NC}"
            ;;
        2)
            echo ""
            echo -e "  ${CYAN}当前定时任务详情:${NC}"
            if [ "$INIT_SYSTEM" == "systemd" ]; then
                systemctl list-timers sing-box-restart.timer --no-pager
            elif [ "$INIT_SYSTEM" == "openrc" ]; then
                rc-service sing-box-timer status
            fi
            ;;
        3)
            echo ""
            if [ "$cron_status" == "未设置" ]; then
                _warning "当前没有设置定时重启"
            else
                read -p "$(echo -e ${YELLOW}"  确定取消定时重启? (y/N): "${NC})" confirm
                if [[ "$confirm" == "y" || "$confirm" == "Y" ]]; then
                    _remove_scheduled_restart_components
                    _success "定时重启已取消，相关系统组件已清理。"
                else
                    _info "已取消操作"
                fi
            fi
            ;;
        0)
            return
            ;;
        *)
            _error "无效输入"
            ;;
    esac
    
    echo ""
    _read_continue_key "按回车继续..."
}

# 主节点创建必须作为一个整体提交：协议生成器会依次修改 JSON、YAML、
# 凭据和 nftables；任一步失败都恢复创建前状态，且只在组合校验通过后重启一次。
_main_create_tx_snapshot_file() {
    local tx_dir="$1" label="$2" source_file="$3"
    if [ -e "$source_file" ] || [ -L "$source_file" ]; then
        [ -f "$source_file" ] || { _error "事务快照目标不是普通文件: $source_file"; return 1; }
        cp -p "$source_file" "${tx_dir}/${label}" || return 1
        : > "${tx_dir}/${label}.present" || return 1
    fi
}

_main_create_tx_restore_file() {
    local tx_dir="$1" label="$2" target_file="$3"
    if [ -f "${tx_dir}/${label}.present" ]; then
        mkdir -p "$(dirname "$target_file")" || return 1
        cp -p "${tx_dir}/${label}" "$target_file" || return 1
    else
        rm -f -- "$target_file" || return 1
    fi
}

_main_create_tx_snapshot() {
    local tx_dir="$1" credential credential_name nft_tables
    mkdir -p "${tx_dir}/credentials" || return 1

    _main_create_tx_snapshot_file "$tx_dir" config.json "$CONFIG_FILE" || return 1
    _main_create_tx_snapshot_file "$tx_dir" metadata.json "$METADATA_FILE" || return 1
    _main_create_tx_snapshot_file "$tx_dir" clash.json "$CLASH_JSON_FILE" || return 1
    _main_create_tx_snapshot_file "$tx_dir" clash.yaml "$CLASH_YAML_FILE" || return 1
    _main_create_tx_snapshot_file "$tx_dir" nft-persist.nft "$NFT_PERSIST_FILE" || return 1
    _main_create_tx_snapshot_file "$tx_dir" nftables.conf /etc/nftables.conf || return 1

    for credential in "$SINGBOX_DIR"/*.pem "$SINGBOX_DIR"/*.key; do
        [ -f "$credential" ] && [ ! -L "$credential" ] || continue
        credential_name="${credential##*/}"
        cp -p "$credential" "${tx_dir}/credentials/${credential_name}" || return 1
    done

    # 该表只归 singboxlite 使用。能够枚举 nftables 时保存完整可回放快照；
    # 不支持 nftables 的容器会由 HY2 自身安全降级为原生多监听。
    if command -v nft >/dev/null 2>&1 && nft_tables=$(nft list tables 2>/dev/null); then
        : > "${tx_dir}/nft.available" || return 1
        if printf '%s\n' "$nft_tables" | grep -Eq "^[[:space:]]*table[[:space:]]+inet[[:space:]]+${NFT_TABLE}[[:space:]]*$"; then
            nft list table inet "$NFT_TABLE" > "${tx_dir}/nft-table.nft" 2>/dev/null || return 1
            : > "${tx_dir}/nft.present" || return 1
        fi
    else
        : > "${tx_dir}/nft.unavailable" || return 1
    fi
}

_main_create_tx_restore_credentials() {
    local tx_dir="$1" credential credential_name restore_failed=0
    while IFS= read -r -d '' credential; do
        credential_name="${credential##*/}"
        if [ ! -f "${tx_dir}/credentials/${credential_name}" ]; then
            rm -f -- "$credential" || restore_failed=1
        fi
    done < <(find "$SINGBOX_DIR" -maxdepth 1 -type f \( -name '*.pem' -o -name '*.key' \) -print0 2>/dev/null)

    for credential in "${tx_dir}/credentials"/*.pem "${tx_dir}/credentials"/*.key; do
        [ -f "$credential" ] || continue
        cp -p "$credential" "${SINGBOX_DIR}/${credential##*/}" || restore_failed=1
    done
    [ "$restore_failed" -eq 0 ]
}

_main_create_tx_remove_new_nft_comments() {
    local tx_dir="$1" tag cleanup_failed=0
    [ -s "$CONFIG_FILE" ] || return 0

    if [ -f "${tx_dir}/config.json.present" ]; then
        while IFS= read -r tag; do
            [ -n "$tag" ] || continue
            _nft_delete_rules_by_comment "singboxlite-hy2-hop-${tag}" || cleanup_failed=1
        done < <(jq -r --slurpfile before "${tx_dir}/config.json" '
            ($before[0].inbounds // [] | map(.tag // "")) as $old
            | .inbounds[]? | (.tag // "") as $tag
            | select($tag != "" and (($old | index($tag)) == null)) | $tag
        ' "$CONFIG_FILE" 2>/dev/null)
    else
        while IFS= read -r tag; do
            [ -n "$tag" ] || continue
            _nft_delete_rules_by_comment "singboxlite-hy2-hop-${tag}" || cleanup_failed=1
        done < <(jq -r '.inbounds[]?.tag // empty' "$CONFIG_FILE" 2>/dev/null)
    fi
    [ "$cleanup_failed" -eq 0 ]
}

_main_create_tx_restore() {
    local tx_dir="$1" restart_required="$2" restore_failed=0

    # nft 可枚举时以整表快照恢复；否则按新增 tag 精确清理可能创建的 HY2 规则。
    if [ -f "${tx_dir}/nft.available" ]; then
        if nft list table inet "$NFT_TABLE" >/dev/null 2>&1; then
            nft delete table inet "$NFT_TABLE" >/dev/null 2>&1 || restore_failed=1
        fi
        if [ -f "${tx_dir}/nft.present" ]; then
            nft -f "${tx_dir}/nft-table.nft" >/dev/null 2>&1 || restore_failed=1
        fi
    elif [ ! -f "${tx_dir}/nft.unavailable" ]; then
        _main_create_tx_remove_new_nft_comments "$tx_dir" || restore_failed=1
    fi

    _main_create_tx_restore_file "$tx_dir" config.json "$CONFIG_FILE" || restore_failed=1
    _main_create_tx_restore_file "$tx_dir" metadata.json "$METADATA_FILE" || restore_failed=1
    _main_create_tx_restore_file "$tx_dir" clash.json "$CLASH_JSON_FILE" || restore_failed=1
    _main_create_tx_restore_file "$tx_dir" clash.yaml "$CLASH_YAML_FILE" || restore_failed=1
    _main_create_tx_restore_file "$tx_dir" nft-persist.nft "$NFT_PERSIST_FILE" || restore_failed=1
    _main_create_tx_restore_file "$tx_dir" nftables.conf /etc/nftables.conf || restore_failed=1
    _main_create_tx_restore_credentials "$tx_dir" || restore_failed=1
    _secure_state_permissions

    if [ "$restart_required" -eq 1 ]; then
        _manage_service restart >/dev/null 2>&1 || restore_failed=1
    fi
    [ "$restore_failed" -eq 0 ]
}

_run_main_create_transaction_locked() (
    local tx_dir committed=0 restart_attempted=0 target_rc=0 check_result
    tx_dir=$(mktemp -d /tmp/.singbox-create.XXXXXX) || return 1
    if ! _main_create_tx_snapshot "$tx_dir"; then
        _error "无法完整创建主节点事务快照，操作尚未开始。"
        rm -rf -- "$tx_dir"
        return 1
    fi

    export MAIN_CREATE_TX_ACTIVE=1
    if [ -f "${tx_dir}/nft.available" ]; then
        export MAIN_CREATE_TX_NFT_SNAPSHOT_AVAILABLE=1
    else
        export MAIN_CREATE_TX_NFT_SNAPSHOT_AVAILABLE=0
    fi
    trap 'tx_exit_rc=$?; trap - EXIT INT TERM; if [ "$committed" -ne 1 ]; then if _main_create_tx_restore "$tx_dir" "$restart_attempted"; then _error "主节点创建未提交，已恢复创建前状态。"; rm -rf -- "$tx_dir" || _warn "创建事务已恢复，但快照目录清理失败: $tx_dir"; else _error "主节点创建失败且回滚不完整，请立即检查配置、凭据与 nftables。"; _error "为便于人工恢复，事务快照已保留: $tx_dir"; tx_exit_rc=1; fi; fi; exit "$tx_exit_rc"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    "$@"
    target_rc=$?
    if [ "$target_rc" -ne 0 ]; then
        _error "节点生成步骤失败，正在回滚本次创建事务。"
        return "$target_rc"
    fi

    if ! check_result=$(_check_combined_config_files "$SINGBOX_BIN" "$CONFIG_FILE" 2>&1); then
        _error "新节点未通过 config.json 校验："
        echo "$check_result"
        return 1
    fi

    restart_attempted=1
    if ! _manage_service restart; then
        _error "新节点配置重启失败，正在恢复创建前运行状态。"
        return 1
    fi

    committed=1
    trap - EXIT INT TERM
    rm -rf -- "$tx_dir"
    unset MAIN_CREATE_TX_ACTIVE MAIN_CREATE_TX_NFT_SNAPSHOT_AVAILABLE
    _success "节点创建事务已通过校验并提交。"
    return 0
)

_run_main_create_transaction() {
    _with_state_lock _run_main_create_transaction_locked "$@"
}

# 批量创建节点 (Clash/Mihomo 精简版)
_batch_create_nodes() {
    local input_str="$1"
    if [ -z "$input_str" ]; then
        _info "请输入协议编号 (空格或逗号分隔，如: 1,5,6,8)"
        _warn "注：批量部署不支持含有域名/CDN 证书交互的协议 (2, 3, 4, 10)"
        read -p "协议列表: " input_str
    fi
    [ -z "$input_str" ] && return 1

    # 1. 解析协议列表
    local proto_ids
    proto_ids=$(printf '%s' "$input_str" | tr ',' ' ' | xargs)
    local proto_count=0
    local has_complex=false 
    local has_sni_req=false 
    local has_hy2=false     
    local has_ss=false      
    local ss_occurences=0

    for pid in $proto_ids; do
        if [[ ! "$pid" =~ ^(1|2|3|4|5|6|7|8|9|10)$ ]]; then
            _error "协议 ID $pid 无效，请输入 1-10 的协议编号。"
            return 1
        fi
        if [[ "$pid" =~ ^(2|3|4|10)$ ]]; then
            _error "协议 ID $pid (WebSocket/gRPC/XHTTP+TLS) 不支持批量创建，请使用单节点模式单独创建。"
            return 1
        fi
        ((proto_count++))
        if [[ "$pid" == "8" ]]; then
            has_ss=true
            ((ss_occurences++))
        fi
        [[ "$pid" =~ ^(6|8)$ ]] && has_complex=true
        [[ "$pid" =~ ^(1|5|6|7|9)$ ]] && has_sni_req=true
        [[ "$pid" == "6" ]] && has_hy2=true
    done

    [ $proto_count -eq 0 ] && { _error "未选择任何协议"; return 1; }

    # 2. 引导向导
    _info "--- 批量部署引导向导 ---"
    
    # [修复] 强制初始化服务器 IP，防止各协议函数因变量未定义生成空配置
    [ -z "$server_ip" ] && server_ip=$(_get_ip)
    local batch_ip="${server_ip}"
    read -p "请输入批量节点绑定的IP地址 (回车默认: ${server_ip}): " custom_batch_ip
    batch_ip=${custom_batch_ip:-$server_ip}
    export BATCH_IP="$batch_ip"
    
    # 2.1 SNI 收集 (强制净化处理)
    export BATCH_SNI="$DEFAULT_SNI"
    if [ "$has_sni_req" = true ]; then
        read -p "请输入统一伪装域名 (SNI) [默认: $BATCH_SNI]: " input_sni
        input_sni=$(echo "$input_sni" | xargs)
        [ -n "$input_sni" ] && BATCH_SNI="$input_sni"
    fi

    # 2.2 Hy2 专项
    local hy2_obfs="none"
    local hy2_hop="false"
    local hy2_hop_range=""
    if [ "$has_hy2" = true ]; then
        read -p "是否开启 Hysteria2 QUIC 混淆? (y/N): " hy2_q_choice
        [[ "$hy2_q_choice" == "y" ]] && hy2_obfs="salamander"
        read -p "是否开启 Hysteria2 端口跳跃? (y/N): " hy2_h_choice
        if [[ "$hy2_h_choice" == "y" ]]; then
            hy2_hop="true"
            read -p "请输入端口跳跃范围 (如 20000-30000): " hy2_hop_range
        fi
    fi

    # 2.4 SS 专项 (支持多选)
    local ss_variant="1"
    if [ "$has_ss" = true ]; then
        echo "选择 Shadowsocks 批量加密方式 (支持多选，如 1,2,5,6):"
        echo " 1) aes-128-gcm"
        echo " 2) aes-256-gcm"
        echo " 3) chacha20-ietf-poly1305"
        echo " 4) xchacha20-ietf-poly1305"
        echo " 5) 2022-blake3-aes-128-gcm"
        echo " 6) 2022-blake3-aes-256-gcm"
        echo " 7) 2022-blake3-chacha20-poly1305"
        echo " 8) 2022-blake3-aes-256-gcm (带 Padding)"
        read -r -p "选择 [1-8] (默认1): " ss_choice
        ss_variant=${ss_choice:-1}
        local normalized_ss variant
        normalized_ss=$(printf '%s' "$ss_variant" | tr ',' ' ' | xargs)
        for variant in $normalized_ss; do
            [[ "$variant" =~ ^[1-8]$ ]] || { _error "Shadowsocks 加密方式无效，请选择 1-8。"; return 1; }
        done
        [ -n "$normalized_ss" ] || { _error "未选择 Shadowsocks 加密方式。"; return 1; }
        ss_variant=$(printf '%s' "$normalized_ss" | tr ' ' ',')
        # 计算 SS 实际需要的端口数
        local ss_needed
        ss_needed=$(printf '%s' "$normalized_ss" | wc -w)
        # 每个 Shadowsocks 协议 ID (8) 额外需要 (ss_needed - 1) 个端口
        proto_count=$((proto_count + (ss_needed - 1) * ss_occurences))
    fi

    # 与实际创建顺序一一对应，避免此前把 HY2/TUIC 误按 TCP 检查。
    local planned_protocols=()
    local planned_pid planned_variant
    for planned_pid in $proto_ids; do
        case "$planned_pid" in
            6|7) planned_protocols+=("udp") ;;
            8)
                for planned_variant in $(echo "$ss_variant" | tr ',' ' '); do
                    planned_protocols+=("tcp+udp")
                done
                ;;
            *) planned_protocols+=("tcp") ;;
        esac
    done

    # 3. 端口规划
    local ports_list=()
    _info "共需规划 $proto_count 个批量监听端口。"
    while true; do
        read -p "请输入端口号 (范围如 10001-10010 或空格分隔): " p_input
        local current_p_list=()
        local invalid_port=false
        local duplicate_port=false
        local occupied_port=false
        local seen_ports=" "
        p_input=$(printf '%s' "$p_input" | tr ',' ' ' | xargs)
        [ -z "$p_input" ] && { _error "端口不能为空，请重新输入。"; continue; }
        if [[ "$p_input" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            local start_p=$((10#${BASH_REMATCH[1]}))
            local end_p=$((10#${BASH_REMATCH[2]}))
            if [ "$start_p" -lt 1 ] || [ "$end_p" -gt 65535 ] || [ "$start_p" -gt "$end_p" ]; then
                _error "端口范围无效，应为 1-65535 内的 start-end。"
                continue
            fi
            for ((p=start_p; p<=end_p; p++)); do current_p_list+=("$p"); done
        elif [[ "$p_input" == *"-"* ]]; then
            _error "端口范围格式无效，应使用单一的 start-end。"
            continue
        else
            read -r -a current_p_list <<< "$p_input"
        fi

        local p port_index=0
        for p in "${current_p_list[@]}"; do
            if [[ ! "$p" =~ ^[0-9]+$ ]] || [ "$p" -lt 1 ] || [ "$p" -gt 65535 ]; then
                _error "端口 ${p} 无效，应为 1-65535。"
                invalid_port=true
                break
            fi
            if [[ "$seen_ports" == *" $p "* ]]; then
                _error "端口 ${p} 重复，请重新输入。"
                duplicate_port=true
                break
            fi
            seen_ports="${seen_ports}${p} "
            # 多余端口不会被使用；仅按计划中的协议检查前 proto_count 个。
            if [ "$port_index" -ge "$proto_count" ]; then break; fi
            local planned_proto="${planned_protocols[$port_index]:-tcp}"
            if _check_port_conflict "$p" "$planned_proto" "true"; then
                _error "端口 ${p} 已被占用，请重新输入。"
                occupied_port=true
                break
            fi
            ((port_index++))
        done
        if [ "$invalid_port" = true ] || [ "$duplicate_port" = true ] || [ "$occupied_port" = true ]; then
            continue
        fi
        
        if [ "${#current_p_list[@]}" -lt "$proto_count" ]; then
            _error "输入端口数量不足（仅 ${#current_p_list[@]} 个），请重新输入。"
        else
            ports_list=("${current_p_list[@]}")
            break
        fi
    done

    # 4. 执行安装循环
    local bulk_idx=0
    local proto_array=()
    read -r -a proto_array <<< "$proto_ids"
    local batch_failed=false
    for i in "${!proto_array[@]}"; do
        local pid=${proto_array[$i]}
        
        if [ "$pid" == "8" ]; then
            local ss_variants=$(echo "$ss_variant" | tr ',' ' ')
            for v in $ss_variants; do
                local current_port=${ports_list[$bulk_idx]}
                _info "正在安装 Shadowsocks (变体 $v) 到端口 $current_port..."
                export BATCH_MODE="true"
                export BATCH_PORT="$current_port"
                export BATCH_SS_VARIANT="$v"
                if ! _add_shadowsocks_menu; then
                    batch_failed=true
                    break
                fi
                ((bulk_idx++))
            done
            [ "$batch_failed" = false ] || break
        else
            local current_port=${ports_list[$bulk_idx]}
            _info "正在安装协议 [$pid] 到端口 $current_port..."
            
            export BATCH_MODE="true"
            export BATCH_PORT="$current_port"
            export BATCH_HY2_OBFS="$hy2_obfs"
            export BATCH_HY2_HOP="$hy2_hop_range"

            case $pid in
                1) _add_vless_reality || batch_failed=true ;;
                2) _add_vless_ws_tls || batch_failed=true ;;
                3) _add_trojan_ws_tls || batch_failed=true ;;
                4) _add_vless_grpc_tls || batch_failed=true ;;
                5) _add_anytls || batch_failed=true ;;
                6) _add_hysteria2 || batch_failed=true ;;
                7) _add_tuic || batch_failed=true ;;
                9) _add_vless_xhttp_reality || batch_failed=true ;;
            esac
            [ "$batch_failed" = false ] || break
            ((bulk_idx++))
        fi
    done

    unset BATCH_MODE BATCH_PORT BATCH_SNI BATCH_HY2_OBFS BATCH_HY2_HOP BATCH_SS_VARIANT BATCH_ANYTLS_MODE BATCH_IP BATCH_GRPC_TLS_DOMAIN BATCH_GRPC_SERVICE_NAME

    if [ "$batch_failed" != false ]; then
        _error "批量创建在第 $((bulk_idx + 1)) 个节点失败，整批操作将回滚。"
        return 1
    fi
    
    echo ""
    echo -e "${YELLOW}══════════════════ 批量创建完成提示 ══════════════════${NC}"
    _success "所有节点已按直连模式部署完毕。"
    _info "所有批量节点已就绪，您可以运行 sb 查看具体配置。"
    echo -e "${YELLOW}══════════════════════════════════════════════════════${NC}"

    _success "批量创建任务已全部完成。"
    return 0
}

_show_add_node_menu() {
    [ -z "$server_ip" ] && _init_server_ip
    clear
    echo -e "${CYAN}"
    echo '  ╔═══════════════════════════════════════╗'
    echo '  ║     添加节点 (Clash / Mihomo 兼容)    ║'
    echo '  ╚═══════════════════════════════════════╝'
    echo -e "${NC}"
    echo ""
    
    echo -e "  ${CYAN}【协议选择】${NC}"
    echo -e "    ${GREEN}[1]${NC} VLESS + TCP + Reality + Vision  (主力推荐)"
    echo -e "    ${GREEN}[2]${NC} VLESS + WebSocket + TLS"
    echo -e "    ${GREEN}[3]${NC} Trojan + WebSocket + TLS"
    echo -e "    ${GREEN}[4]${NC} VLESS + gRPC + TLS"
    echo -e "    ${GREEN}[5]${NC} AnyTLS"
    echo -e "    ${GREEN}[6]${NC} Hysteria2"
    echo -e "    ${GREEN}[7]${NC} TUIC v5"
    echo -e "    ${GREEN}[8]${NC} Shadowsocks (经典 / SS2022 / ShadowTLS)"
    echo -e "    ${GREEN}[9]${NC} VLESS + XHTTP + Reality  (需 Biao-Box)"
    echo -e "    ${GREEN}[10]${NC} VLESS + XHTTP + TLS     (需 Biao-Box)"
    echo ""
    
    echo -e "  ${CYAN}【快捷功能】${NC}"
    echo -e "    ${GREEN}[11]${NC} 批量创建节点"
    echo ""
    
    echo -e "  ─────────────────────────────────────────"
    echo -e "    ${YELLOW}[0]${NC} 返回主菜单"
    echo ""
    
    read -p "  请输入选项 [0-11]: " choice

    # 如果输入包含逗号或空格，自动进入批量处理模式
    if [[ "$choice" == *","* ]] || [[ "$choice" == *" "* ]]; then
        _run_main_create_transaction _batch_create_nodes "$choice"
        return $?
    fi

    case $choice in
        1) _run_main_create_transaction _add_vless_reality ;;
        2) _run_main_create_transaction _add_vless_ws_tls ;;
        3) _run_main_create_transaction _add_trojan_ws_tls ;;
        4) _run_main_create_transaction _add_vless_grpc_tls ;;
        5) _run_main_create_transaction _add_anytls ;;
        6) _run_main_create_transaction _add_hysteria2 ;;
        7) _run_main_create_transaction _add_tuic ;;
        8) _run_main_create_transaction _add_shadowsocks_menu ;;
        9) _run_main_create_transaction _add_vless_xhttp_reality ;;
        10) _run_main_create_transaction _add_vless_xhttp_tls ;;
        11) _run_main_create_transaction _batch_create_nodes ;;
        0) return ;;
        *) _error "无效输入，请重试。"; return 1 ;;
    esac
}

# --- 脚本入口 ---

main() {
    _check_root
    _detect_init_system
    
    mkdir -p "${SINGBOX_DIR}" 2>/dev/null
    chmod 700 "${SINGBOX_DIR}" 2>/dev/null || true
    
    # 1. 首次安装或依赖状态失效时才完整检查，避免每次 sb 进入菜单都触发包管理器
    if [ -x "$SINGBOX_BIN" ]; then
        _install_dependencies
    else
        _install_menu_dependencies || return 1
    fi
    
    # 2. 根据核心安装状态决定初始化路径
    if [ -f "${SINGBOX_BIN}" ]; then
        # 3. 检查配置文件
        if [ ! -f "${CONFIG_FILE}" ] || [ ! -f "${CLASH_JSON_FILE}" ] || [ ! -f "${CLASH_YAML_FILE}" ]; then
             _info "检测到主配置文件缺失，正在初始化..."
             _initialize_config_files
        fi

        local config_updated=false
        # 3.1 强制零日志配置（确保 log.disabled=true）
        if _ensure_zero_log_config; then
            _info "已将 config.json 日志设为 disabled=true（零落盘）。"
            config_updated=true
        fi
        # 3.2 清理旧版残留配置
        if _cleanup_legacy_config; then
            config_updated=true
        fi
        # 3.3 检测并补充 DNS 模块
        if _check_and_fix_dns; then
            config_updated=true
        fi

        # 3.4 兼容旧版默认配置：缺少初始化记录时补做一次 NTP 探测。
        local ntp_before ntp_after
        ntp_before=$(jq -cS '.ntp // null' "$CONFIG_FILE")
        _time_prepare_ntp_config || { _error "时间补偿配置准备失败"; return 1; }
        ntp_after=$(jq -cS '.ntp // null' "$CONFIG_FILE")
        [ "$ntp_before" = "$ntp_after" ] || config_updated=true
        
        if [ "$config_updated" = true ]; then
            _manage_service restart
        fi
        
        # 4. 自动升级旧版服务文件（移除 relay.json、补齐零日志与 GOGC 低内存参数）
        if [ -f "$SERVICE_FILE" ]; then
            local need_update=false
            if grep -qE '(-C |relay\.json|ENABLE_DEPRECATED_|/var/log/)' "$SERVICE_FILE" 2>/dev/null; then
                _warn "检测到旧版服务配置，正在升级为单文件低内存零日志配置..."
                need_update=true
            fi
            if ! grep -q "GOGC=" "$SERVICE_FILE" 2>/dev/null; then
                need_update=true
            fi
            if grep -qE 'GOGC="?20"?|GOGC="?30"?|GOMAXPROCS="?1"?' "$SERVICE_FILE" 2>/dev/null; then
                _warn "检测到旧版过激 GC/单核参数，正在升级为防卡死低内存配置..."
                need_update=true
            fi
            if [ -n "$(_get_gomaxprocs)" ] && ! grep -q "GOMAXPROCS=" "$SERVICE_FILE" 2>/dev/null; then
                need_update=true
            fi
            if [ "$INIT_SYSTEM" == "systemd" ] && { ! grep -q "StandardOutput=null" "$SERVICE_FILE" 2>/dev/null || ! grep -q "OOMScoreAdjust=" "$SERVICE_FILE" 2>/dev/null; }; then
                need_update=true
            fi
            if [ "$INIT_SYSTEM" == "openrc" ] && { ! grep -q "supervisor=" "$SERVICE_FILE" 2>/dev/null || ! grep -Fq 'output_log="/dev/null"' "$SERVICE_FILE" 2>/dev/null || ! grep -Fq "pidfile=\"${PID_FILE}\"" "$SERVICE_FILE" 2>/dev/null || ! grep -q "oom_score_adj" "$SERVICE_FILE" 2>/dev/null; }; then
                need_update=true
            fi
            if [ "$need_update" = true ]; then
                if [ "$INIT_SYSTEM" == "systemd" ]; then
                     _create_systemd_service
                     systemctl daemon-reload
                elif [ "$INIT_SYSTEM" == "openrc" ]; then
                     _create_openrc_service
                fi
                if { [ "$INIT_SYSTEM" == "systemd" ] && systemctl is-active sing-box >/dev/null 2>&1; } || { [ "$INIT_SYSTEM" == "openrc" ] && rc-service sing-box status >/dev/null 2>&1; }; then
                    _manage_service restart
                fi
                _success "服务配置已升级为低内存零日志模式。"
            fi
        fi

        # 5. 首次安装或服务文件缺失时创建
        if [ -n "$SERVICE_FILE" ] && [ ! -f "$SERVICE_FILE" ]; then
            _create_service_files
        fi
        _purge_legacy_logs
        _secure_state_permissions
    else
        _purge_legacy_logs
        _warn "sing-box 核心未安装。请通过主菜单【服务与核心】-> [9] 进行安装。"
    fi
    
    _main_menu
}

# 免菜单快捷命令行入口：支持 sb clash / sb proxies / sb status / sb restart / sb stop / sb help
_dispatch_cli() {
    case "${1:-}" in
        "")
            main
            ;;
        clash)
            _check_root
            if [ -s "$CLASH_YAML_FILE" ]; then
                cat "$CLASH_YAML_FILE"
            elif [ -s "$CLASH_JSON_FILE" ] && command -v jq >/dev/null 2>&1; then
                _json_to_yaml < "$CLASH_JSON_FILE"
            else
                _error "未找到 ${CLASH_YAML_FILE}，请先运行 sb 安装核心并添加节点。"
                exit 1
            fi
            ;;
        proxies)
            _check_root
            if [ -s "$CLASH_JSON_FILE" ] && command -v jq >/dev/null 2>&1; then
                jq '{proxies: (.proxies // [])}' "$CLASH_JSON_FILE" | _json_to_yaml
            else
                _error "未找到 ${CLASH_JSON_FILE} 或缺少 jq，请先运行 sb 初始化配置。"
                exit 1
            fi
            ;;
        status|restart|stop|start)
            _check_root
            _detect_init_system
            _require_singbox || exit 1
            _manage_service "$1"
            ;;
        -h|--help|help)
            cat <<'EOF'
用法: sb [子命令]

无参数       进入交互式管理菜单
clash        直接输出完整 Clash/Mihomo 配置 (clash.yaml) 到标准输出
proxies      仅输出 Clash/Mihomo proxies 节点片段到标准输出
status       查看 sing-box 运行状态
start        启动 sing-box 服务
restart      重启 sing-box 服务
stop         停止 sing-box 服务

示例（本机一键拉取小鸡 Clash 配置）:
  ssh root@你的小鸡 "sb clash" > clash.yaml
  ssh root@你的小鸡 "sb proxies" > proxies.yaml
EOF
            ;;
        *)
            _error "未知参数: $1（运行 sb help 查看可用命令）"
            exit 1
            ;;
    esac
}

_dispatch_cli "$@"
