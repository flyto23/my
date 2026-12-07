#!/usr/bin/env bash
# my —— mieru + Snell + NaiveProxy 三合一自建代理脚本
# 仅支持 Debian / Ubuntu（systemd），root 运行。
# 统一目录：/etc/my
# 统一命令：my

set -uo pipefail

MY_VERSION="1.0.4"

APP_DIR="/etc/my"
STATE_FILE="$APP_DIR/state.env"
YAML_FILE="$APP_DIR/client.yaml"
SINGBOX_FILE="$APP_DIR/sing-box.json"
MIERU_JSON_FILE="$APP_DIR/mieru.json"
LEGACY_JSON_FILE="$APP_DIR/client.json"
SHARE_FILE="$APP_DIR/share.txt"
SNELL_CONF="$APP_DIR/snell.conf"
CADDYFILE="$APP_DIR/Caddyfile"
WWW_DIR="$APP_DIR/www"
CMD_PATH="/usr/local/bin/my"

SNELL_BIN="/usr/local/bin/snell-server"
SNELL_UNIT="/etc/systemd/system/snell.service"
SNELL_USER="snell"
BBR_FILE="/etc/sysctl.d/99-my-bbr.conf"
CADDY_KEYRING="/etc/apt/keyrings/caddy-stable-archive-keyring.gpg"
CADDY_LIST="/etc/apt/sources.list.d/caddy-stable.list"
CADDY_FILE="/etc/caddy/Caddyfile"
CADDY_NAIVE_URL="https://github.com/klzgrad/forwardproxy/releases/download/v2.11.7-naive2/caddy-forwardproxy-naive.tar.xz"
UPDATE_URL="${MY_UPDATE_URL:-https://raw.githubusercontent.com/flyto23/my/main/my.sh}"
MIERU_FALLBACK="3.38.1"
SNELL_FALLBACK="v6.0.0"

RED='\033[31m'
GREEN='\033[32m'
YELLOW='\033[33m'
CYAN='\033[36m'
RESET='\033[0m'

red()   { printf '%b\n' "${RED}$*${RESET}"; }
green() { printf '%b\n' "${GREEN}$*${RESET}"; }
yellow(){ printf '%b\n' "${YELLOW}$*${RESET}"; }
cyan()  { printf '%b\n' "${CYAN}$*${RESET}"; }
info()  { printf '==> %s\n' "$*"; }
die()   { red "错误：$*"; exit 1; }

check_root() { [ "$(id -u)" = "0" ] || die "请用 root 运行"; }

check_os() {
    local os_id="" os_like=""
    if [ -f /etc/os-release ]; then
        os_id=$(. /etc/os-release; echo "${ID:-}")
        os_like=$(. /etc/os-release; echo "${ID_LIKE:-}")
    fi
    case " $os_id $os_like " in
        *" debian "*|*" ubuntu "*) ;;
        *) die "仅支持 Debian / Ubuntu（当前：${os_id:-未知}）" ;;
    esac
    command -v systemctl >/dev/null 2>&1 || die "需要 systemd 环境"
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo amd64 ;;
        aarch64|arm64) echo arm64 ;;
        *) die "不支持的 CPU 架构：$(uname -m)" ;;
    esac
}

# ── 交互 ──────────────────────────────────────────────────────────────────────

need_tty() {
    [ -r /dev/tty ] || [ -t 0 ] || die "需要交互终端，请下载脚本后执行：bash my.sh"
}

read_tty() {
    local prompt="$1" out=""
    if [ -r /dev/tty ]; then
        printf '%s' "$prompt" >/dev/tty
        IFS= read -r out </dev/tty || true
    elif [ -t 0 ]; then
        printf '%s' "$prompt" >&2
        IFS= read -r out || true
    fi
    printf '%s' "$out"
}

ask() {
    local prompt="$1" def="${2:-}" input
    input=$(read_tty "$prompt${def:+ [$def]}: ")
    printf '%s' "${input:-$def}"
}

pause() {
    read_tty "按回车继续..." >/dev/null
}

# ── 通用工具 ──────────────────────────────────────────────────────────────────

rand_str() {
    local n="$1"
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -base64 64 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c "$n"
    else
        head -c 512 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c1-"$n"
    fi
}

gen_psk() {
    local s
    s=$(rand_str 24)
    [ "${#s}" -ge 12 ] || s="my$(rand_str 22)"
    printf '%s' "$s"
}

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

yaml_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

caddy_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '%s' "$s"
}

urlencode() {
    if command -v jq >/dev/null 2>&1; then
        jq -rn --arg v "$1" '$v|@uri'
    else
        local s="$1" i c out="" LC_ALL=C
        for ((i=0; i<${#s}; i++)); do
            c="${s:i:1}"
            case "$c" in
                [a-zA-Z0-9.~_-]) out+="$c" ;;
                *) printf -v c '%%%02X' "'$c"; out+="$c" ;;
            esac
        done
        printf '%s' "$out"
    fi
}

port_in_use() {
    local p="$1" out
    command -v ss >/dev/null 2>&1 || return 1
    out=$(ss -Htln "sport = :$p" 2>/dev/null)
    [ -n "$out" ]
}

port_taken() {
    local p="$1" allow="${2:-}"
    [ "$p" = "$allow" ] && return 1
    [[ " ${USED_PORTS:-} " == *" $p "* ]] && return 0
    port_in_use "$p" && return 0
    return 1
}

pick_port() {
    local p i
    for i in $(seq 1 80); do
        p=$((11000 + RANDOM % 18902))
        port_taken "$p" || { echo "$p"; return; }
    done
    echo $((20000 + RANDOM % 20000))
}

ask_port() {
    local label="$1" def="$2" allow="${3:-}" p
    while true; do
        p=$(ask "$label" "$def")
        if ! [[ "$p" =~ ^[0-9]+$ ]] || [ "$p" -lt 1 ] || [ "$p" -gt 65535 ]; then
            red "  端口必须是 1-65535 之间的数字"
            continue
        fi
        if [ "$p" = "80" ]; then
            red "  80 端口不可用，请换一个"
            continue
        fi
        if port_taken "$p" "$allow"; then
            red "  端口 $p 已被占用，请换一个"
            continue
        fi
        printf '%s' "$p"
        return
    done
}

ask_user() {
    local label="$1" def="$2" v
    while true; do
        v=$(ask "$label" "$def")
        if [[ "$v" =~ ^[A-Za-z0-9_.@-]{1,64}$ ]]; then
            printf '%s' "$v"
            return
        fi
        red "  用户名仅支持字母、数字、_ . @ -（1-64 位）"
    done
}

ask_pass() {
    local label="$1" def="$2" v
    while true; do
        v=$(ask "$label" "$def")
        if [ "${#v}" -ge 6 ] && [ "${#v}" -le 128 ] && [[ "$v" != *$'\n'* && "$v" != *$'\r'* ]]; then
            printf '%s' "$v"
            return
        fi
        red "  密码需为 6-128 位且不能包含换行"
    done
}

ask_psk() {
    local label="$1" def="$2" v
    while true; do
        v=$(ask "$label" "$def")
        if [ "${#v}" -ge 12 ] && [ "${#v}" -le 255 ] && [[ "$v" =~ ^[A-Za-z0-9._~+/=@%^\&\*!\?-]+$ ]]; then
            printf '%s' "$v"
            return
        fi
        red "  PSK 需为 12-255 位，仅支持字母、数字和 . _ ~ + / = @ % ^ & * ! ? -"
    done
}

valid_domain() {
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] && [[ "$1" == *.* ]]
}

ask_domain() {
    local label="$1" def="$2" v
    while true; do
        v=$(ask "$label" "$def")
        v="${v#http://}"; v="${v#https://}"; v="${v%%/*}"
        if valid_domain "$v"; then
            printf '%s' "$v"
            return
        fi
        red "  请输入有效域名，例如 example.com"
    done
}

valid_ip() {
    [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ && "$1" != *" "* ]] && return 0
    [[ "$1" == *:*:* ]] && return 0
    return 1
}

ask_dns() {
    local label="$1" def="$2" v
    while true; do
        v=$(ask "$label" "$def")
        if valid_ip "$v"; then
            printf '%s' "$v"
            return
        fi
        red "  请输入有效的 DNS IP，例如 1.1.1.1 或 2606:4700:4700::1111"
    done
}

default_dns() {
    local d
    d=$(awk '/^nameserver[[:space:]]/{print $2; exit}' /etc/resolv.conf 2>/dev/null)
    [ -n "$d" ] && { printf '%s' "$d"; return; }
    printf '1.1.1.1'
}

# ── 网络 ──────────────────────────────────────────────────────────────────────

public_ipv4() {
    local ip u
    for u in https://api.ipify.org https://ifconfig.me https://ipinfo.io/ip https://ipv4.icanhazip.com; do
        ip=$(curl -4 -fsS --max-time 8 "$u" 2>/dev/null | tr -d '[:space:]') || true
        [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { printf '%s' "$ip"; return; }
    done
}

public_ipv6() {
    local ip u
    for u in https://api6.ipify.org https://ipv6.icanhazip.com https://ifconfig.co; do
        ip=$(curl -6 -fsS --max-time 8 "$u" 2>/dev/null | tr -d '[:space:]') || true
        if [[ "$ip" == *:*:* ]]; then
            case "$ip" in fe80:*|fc*|fd*) ;; *) printf '%s' "$ip"; return ;; esac
        fi
    done
    if command -v ip >/dev/null 2>&1; then
        ip=$(ip -6 addr show scope global 2>/dev/null | awk '/inet6 /{a=$2; sub(/\/.*/,"",a); if (a !~ /^(fe80|fc|fd)/) {print a; exit}}')
        [ -n "$ip" ] && printf '%s' "$ip"
    fi
}

latest_mieru_version() {
    local json v
    json=$(curl -fsSL --max-time 15 https://api.github.com/repos/enfein/mieru/releases/latest 2>/dev/null) || true
    v=$(printf '%s\n' "$json" | sed -n 's/.*"tag_name":[[:space:]]*"v\{0,1\}\([0-9][0-9.]*\)".*/\1/p' | sed -n '1p')
    [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && printf '%s' "$v" || printf '%s' "$MIERU_FALLBACK"
}

latest_snell_version() {
    local v
    v=$(curl -sL --max-time 20 "https://kb.nssurge.com/surge-knowledge-base/release-notes/snell" 2>/dev/null \
        | grep -oE "snell-server-v6\.[0-9]+\.[0-9]+[a-zA-Z0-9]*" \
        | sed 's/^snell-server-//' \
        | grep -viE 'rc|beta|alpha' \
        | sort -uV | tail -n 1) || true
    [ -n "$v" ] && printf '%s' "$v" || printf '%s' "$SNELL_FALLBACK"
}

snell_arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo amd64 ;;
        aarch64|arm64) echo aarch64 ;;
        *) return 1 ;;
    esac
}

# ── 防火墙 ────────────────────────────────────────────────────────────────────

open_port() {
    local p="$1"
    if command -v ufw >/dev/null 2>&1 && [ -n "$(ufw status 2>/dev/null | grep 'Status: active')" ]; then
        ufw allow "$p/tcp" >/dev/null 2>&1 || true
        FW_TYPE="ufw"
        echo "  ufw 已放行 TCP $p"
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --add-port="$p/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
        FW_TYPE="firewalld"
        echo "  firewalld 已放行 TCP $p"
    fi
    if [ "$p" = "80" ] && [ -d "$APP_DIR" ]; then
        : > "$APP_DIR/.port80" 2>/dev/null || true
    fi
}

close_port() {
    local p="$1"
    command -v ufw >/dev/null 2>&1 && ufw delete allow "$p/tcp" >/dev/null 2>&1 || true
    command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --permanent --remove-port="$p/tcp" >/dev/null 2>&1 || true
    command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1 || true
}

# ── 状态 ──────────────────────────────────────────────────────────────────────

save_state() {
    mkdir -p "$APP_DIR"
    chmod 755 "$APP_DIR"
    umask 077
    {
        printf 'MY_VERSION=%q\n' "$MY_VERSION"
        printf 'INSTALL_DONE=%q\n' "${INSTALL_DONE:-0}"
        printf 'SERVER_IP4=%q\n' "${SERVER_IP4:-}"
        printf 'SERVER_IP6=%q\n' "${SERVER_IP6:-}"
        printf 'MIERU_PORT=%q\n' "${MIERU_PORT:-}"
        printf 'MIERU_USER=%q\n' "${MIERU_USER:-}"
        printf 'MIERU_PASS=%q\n' "${MIERU_PASS:-}"
        printf 'SNELL_PORT=%q\n' "${SNELL_PORT:-}"
        printf 'SNELL_PSK=%q\n' "${SNELL_PSK:-}"
        printf 'SNELL_MODE=%q\n' "${SNELL_MODE:-default}"
        printf 'SNELL_DNS=%q\n' "${SNELL_DNS:-1.1.1.1}"
        printf 'SNELL_IPV6=%q\n' "${SNELL_IPV6:-false}"
        printf 'NAIVE_DOMAIN=%q\n' "${NAIVE_DOMAIN:-}"
        printf 'NAIVE_V4_DOMAIN=%q\n' "${NAIVE_V4_DOMAIN:-}"
        printf 'NAIVE_V6_DOMAIN=%q\n' "${NAIVE_V6_DOMAIN:-}"
        printf 'NAIVE_PORT=%q\n' "${NAIVE_PORT:-443}"
        printf 'NAIVE_USER=%q\n' "${NAIVE_USER:-}"
        printf 'NAIVE_PASS=%q\n' "${NAIVE_PASS:-}"
        printf 'FW_TYPE=%q\n' "${FW_TYPE:-none}"
        printf 'CADDY_INSTALLED=%q\n' "${CADDY_INSTALLED:-0}"
        printf 'SNELL_USER_CREATED=%q\n' "${SNELL_USER_CREATED:-0}"
    } > "$STATE_FILE.tmp"
    chmod 600 "$STATE_FILE.tmp"
    mv -f "$STATE_FILE.tmp" "$STATE_FILE"
}

load_state() {
    [ -f "$STATE_FILE" ] || return 1
    # shellcheck disable=SC1090
    . "$STATE_FILE"
    INSTALL_DONE="${INSTALL_DONE:-0}"
    SERVER_IP4="${SERVER_IP4:-}"
    SERVER_IP6="${SERVER_IP6:-}"
    MIERU_PORT="${MIERU_PORT:-}"
    MIERU_USER="${MIERU_USER:-}"
    MIERU_PASS="${MIERU_PASS:-}"
    SNELL_PORT="${SNELL_PORT:-}"
    SNELL_PSK="${SNELL_PSK:-}"
    SNELL_MODE="${SNELL_MODE:-default}"
    SNELL_DNS="${SNELL_DNS:-1.1.1.1}"
    SNELL_IPV6="${SNELL_IPV6:-false}"
    NAIVE_DOMAIN="${NAIVE_DOMAIN:-}"
    NAIVE_V4_DOMAIN="${NAIVE_V4_DOMAIN:-}"
    NAIVE_V6_DOMAIN="${NAIVE_V6_DOMAIN:-}"
    NAIVE_PORT="${NAIVE_PORT:-443}"
    NAIVE_USER="${NAIVE_USER:-}"
    NAIVE_PASS="${NAIVE_PASS:-}"
    FW_TYPE="${FW_TYPE:-none}"
    CADDY_INSTALLED="${CADDY_INSTALLED:-0}"
    SNELL_USER_CREATED="${SNELL_USER_CREATED:-0}"
    return 0
}

# ── 安装准备 ──────────────────────────────────────────────────────────────────

prepare_system() {
    info "安装基础依赖"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq curl ca-certificates wget unzip xz-utils jq openssl gnupg iproute2 procps >/dev/null 2>&1 || true
    command -v curl >/dev/null 2>&1 || die "curl 安装失败，请检查网络"
}

check_conflicts() {
    [ -f "$STATE_FILE" ] && return 0
    local c
    for c in mita caddy snell-server; do
        if command -v "$c" >/dev/null 2>&1 || dpkg -s "$c" >/dev/null 2>&1; then
            die "检测到系统已安装 $c。为避免破坏现有配置，请先手动卸载后再运行本脚本"
        fi
    done 2>/dev/null
    [ -f "$SNELL_UNIT" ] && die "检测到已有 Snell systemd 服务，请先手动卸载"
    return 0
}

detect_ips() {
    info "检测公网 IP"
    SERVER_IP4=$(public_ipv4)
    SERVER_IP6=$(public_ipv6)
    [ -n "$SERVER_IP4" ] && echo "  IPv4: $SERVER_IP4"
    [ -n "$SERVER_IP6" ] && echo "  IPv6: $SERVER_IP6"
    [ -n "$SERVER_IP4$SERVER_IP6" ] || die "未能检测到公网 IP，请检查网络后重试"
}

# ── 交互配置 ──────────────────────────────────────────────────────────────────

prompt_mieru() {
    cyan "1/3 配置 mieru"
    MIERU_PORT=$(ask_port "  mieru 端口" "${MIERU_PORT:-$(pick_port)}" "${MIERU_PORT:-}")
    USED_PORTS="${USED_PORTS:-} $MIERU_PORT"
    MIERU_USER=$(ask_user "  mieru 用户名" "${MIERU_USER:-u$(rand_str 7)}")
    MIERU_PASS=$(ask_pass "  mieru 密码" "${MIERU_PASS:-$(rand_str 24)}")
    echo
}

choose_snell_mode() {
    local cur="${1:-default}" def="1" c
    case "$cur" in unshaped) def="2" ;; unsafe-raw) def="3" ;; esac
    echo "  加密模式：1) default  2) unshaped  3) unsafe-raw"
    while true; do
        c=$(ask "  选择" "$def")
        case "$c" in
            1|default) printf 'default'; return ;;
            2|unshaped) printf 'unshaped'; return ;;
            3|unsafe-raw) printf 'unsafe-raw'; return ;;
            *) red "  请输入 1-3" ;;
        esac
    done
}

prompt_snell() {
    cyan "2/3 配置 Snell"
    SNELL_PORT=$(ask_port "  Snell 端口" "${SNELL_PORT:-$(pick_port)}" "${SNELL_PORT:-}")
    USED_PORTS="${USED_PORTS:-} $SNELL_PORT"
    SNELL_PSK=$(ask_psk "  Snell PSK" "${SNELL_PSK:-$(gen_psk)}")
    SNELL_MODE=$(choose_snell_mode "$SNELL_MODE")
    SNELL_DNS=$(ask_dns "  Snell DNS" "${SNELL_DNS:-$(default_dns)}")
    if [ -n "$SERVER_IP6" ] || [ -f /proc/net/if_inet6 ]; then SNELL_IPV6="true"; else SNELL_IPV6="false"; fi
    echo
}

prompt_naive() {
    cyan "3/3 配置 NaiveProxy"
    echo "  需要域名已解析到本机；Cloudflare 请使用「仅限 DNS / 灰云」"
    NAIVE_DOMAIN=$(ask_domain "  主域名" "${NAIVE_DOMAIN:-}")
    NAIVE_V4_DOMAIN=$(ask_domain "  IPv4 节点域名" "${NAIVE_V4_DOMAIN:-$NAIVE_DOMAIN}")
    NAIVE_V6_DOMAIN=$(ask_domain "  IPv6 节点域名" "${NAIVE_V6_DOMAIN:-$NAIVE_DOMAIN}")
    local def="${NAIVE_PORT:-443}"
    if [ -z "${NAIVE_PORT:-}" ] && port_in_use "$def"; then def=$(pick_port); fi
    NAIVE_PORT=$(ask_port "  Naive 端口" "$def" "${NAIVE_PORT:-}")
    USED_PORTS="${USED_PORTS:-} $NAIVE_PORT"
    NAIVE_USER=$(ask_user "  Naive 用户名" "${NAIVE_USER:-$(rand_str 12)}")
    NAIVE_PASS=$(ask_pass "  Naive 密码" "${NAIVE_PASS:-$(rand_str 24)}")
    echo
}

# ── mieru ─────────────────────────────────────────────────────────────────────

ensure_mita() {
    command -v mita >/dev/null 2>&1 && return 0
    local ver arch file url tmp cand v
    arch=$(detect_arch)
    tmp=$(mktemp -d)
    for v in "$(latest_mieru_version)" "$MIERU_FALLBACK"; do
        ver="$v"
        file=""
        for cand in "mieru_${ver}_${arch}.deb" "mita_${ver}_${arch}.deb"; do
            url="https://github.com/enfein/mieru/releases/download/v${ver}/${cand}"
            if curl -fsSL --retry 3 -o "$tmp/$cand" "$url"; then
                file="$cand"
                break
            fi
        done
        [ -n "$file" ] && break
    done
    if [ -z "$file" ]; then
        rm -rf "$tmp"
        red "下载 mita 失败"
        return 1
    fi
    info "下载 mita v$ver"
    if curl -fsSL --retry 3 -o "$tmp/$file.sha256.txt" "$url.sha256.txt" 2>/dev/null; then
        (cd "$tmp" && sha256sum -c "$file.sha256.txt" >/dev/null) || { rm -rf "$tmp"; red "mita 校验失败"; return 1; }
    fi
    dpkg -i "$tmp/$file" >/dev/null 2>&1 || apt-get -f install -y -qq >/dev/null 2>&1 || true
    dpkg -i "$tmp/$file" >/dev/null 2>&1 || { rm -rf "$tmp"; red "mita 安装失败"; return 1; }
    rm -rf "$tmp"
    command -v mita >/dev/null 2>&1 || return 1
}

apply_mieru() {
    local cfg
    cfg=$(mktemp)
    cat > "$cfg" <<EOF
{
  "portBindings": [ { "port": $MIERU_PORT, "protocol": "TCP" } ],
  "users": [ { "name": "$(json_escape "$MIERU_USER")", "password": "$(json_escape "$MIERU_PASS")" } ],
  "loggingLevel": "INFO",
  "dns": { "dualStack": "USE_FIRST_IP" }
}
EOF
    if ! mita replace config "$cfg" >/dev/null 2>&1; then
        rm -f "$cfg"
        red "mita 拒绝了配置"
        return 1
    fi
    rm -f "$cfg"
    systemctl enable mita >/dev/null 2>&1 || true
    mita stop >/dev/null 2>&1 || true
    mita start >/dev/null 2>&1 || systemctl restart mita >/dev/null 2>&1 || true
    local i st
    for i in $(seq 1 15); do
        st=$(mita status 2>/dev/null)
        case "$st" in *RUNNING*) return 0 ;; esac
        sleep 1
    done
    red "mita 未能启动，请查看：journalctl -u mita -n 50"
    return 1
}

install_mieru() {
    info "安装 mieru"
    ensure_mita || return 1
    apply_mieru || return 1
    open_port "$MIERU_PORT"
    green "mieru 已就绪"
}

# ── Snell ─────────────────────────────────────────────────────────────────────

write_snell_conf() {
    local listen="0.0.0.0:${SNELL_PORT}"
    [ "$SNELL_IPV6" = "true" ] && listen="0.0.0.0:${SNELL_PORT},[::]:${SNELL_PORT}"
    {
        echo "[snell-server]"
        echo "listen = ${listen}"
        echo "psk = ${SNELL_PSK}"
        echo "mode = ${SNELL_MODE}"
        echo "dns-ip-preference = default"
        echo "dns = ${SNELL_DNS}"
    } > "$SNELL_CONF"
    chmod 600 "$SNELL_CONF"
    if getent passwd "$SNELL_USER" >/dev/null 2>&1; then
        chown "$SNELL_USER:$SNELL_USER" "$SNELL_CONF" 2>/dev/null || true
    fi
}

write_snell_unit() {
    cat > "$SNELL_UNIT" <<EOF
[Unit]
Description=Snell v6 Proxy (my)
After=network.target

[Service]
Type=simple
User=$SNELL_USER
Group=$SNELL_USER
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ReadOnlyPaths=$APP_DIR
LimitNOFILE=32768
ExecStart=$SNELL_BIN -c $SNELL_CONF
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
Restart=on-failure
RestartSec=2s
StandardOutput=journal
StandardError=journal
SyslogIdentifier=snell-server

[Install]
WantedBy=multi-user.target
EOF
}

ensure_snell_user() {
    getent group "$SNELL_USER" >/dev/null 2>&1 || groupadd --system "$SNELL_USER" 2>/dev/null || true
    if ! getent passwd "$SNELL_USER" >/dev/null 2>&1; then
        useradd --system --gid "$SNELL_USER" --no-create-home --shell /usr/sbin/nologin "$SNELL_USER" 2>/dev/null || true
        SNELL_USER_CREATED="1"
    fi
}

ensure_snell_binary() {
    [ -x "$SNELL_BIN" ] && return 0
    local ver arch url tmp
    ver=$(latest_snell_version)
    arch=$(snell_arch) || { red "Snell v6 不支持当前架构"; return 1; }
    url="https://dl.nssurge.com/snell/snell-server-${ver}-linux-${arch}.zip"
    info "下载 Snell $ver"
    tmp=$(mktemp -d)
    curl -fL --retry 3 --connect-timeout 10 --max-time 180 -o "$tmp/snell-server.zip" "$url" || { rm -rf "$tmp"; red "下载 Snell 失败"; return 1; }
    unzip -t -q "$tmp/snell-server.zip" >/dev/null 2>&1 || { rm -rf "$tmp"; red "Snell 压缩包损坏"; return 1; }
    unzip -o -q "$tmp/snell-server.zip" -d "$tmp" || { rm -rf "$tmp"; red "解压 Snell 失败"; return 1; }
    install -m 755 "$tmp/snell-server" "$SNELL_BIN" || { rm -rf "$tmp"; return 1; }
    rm -rf "$tmp"
}

apply_snell() {
    ensure_snell_user
    write_snell_conf
    write_snell_unit
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable snell >/dev/null 2>&1 || true
    systemctl restart snell >/dev/null 2>&1 || true
    local i
    for i in $(seq 1 10); do
        systemctl is-active --quiet snell && return 0
        sleep 1
    done
    red "Snell 服务启动失败，请查看：journalctl -u snell -n 50"
    return 1
}

install_snell() {
    info "安装 Snell"
    ensure_snell_binary || return 1
    apply_snell || return 1
    open_port "$SNELL_PORT"
    green "Snell 已就绪"
}

# ── NaiveProxy / Caddy ────────────────────────────────────────────────────────

ensure_caddy_pkg() {
    command -v caddy >/dev/null 2>&1 && { CADDY_INSTALLED="1"; return 0; }
    info "安装 Caddy"
    install -d -m 0755 /etc/apt/keyrings
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
        | gpg --dearmor -o "$CADDY_KEYRING" --yes >/dev/null 2>&1 || true
    echo "deb [signed-by=$CADDY_KEYRING] https://dl.cloudsmith.io/public/caddy/stable/debian/deb any-version main" \
        > "$CADDY_LIST"
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq caddy >/dev/null 2>&1 || { red "Caddy 安装失败"; return 1; }
    command -v caddy >/dev/null 2>&1 || return 1
    CADDY_INSTALLED="1"
}

ensure_naive_binary() {
    local arch tmp modules
    if command -v caddy >/dev/null 2>&1; then
        modules=$(caddy list-modules 2>/dev/null)
        case "$modules" in *http.handlers.forward_proxy*) return 0 ;; esac
    fi
    arch=$(detect_arch)
    tmp=$(mktemp -d)
    if [ "$arch" = "amd64" ]; then
        info "下载 NaiveProxy Caddy"
        curl -fL --retry 3 --connect-timeout 10 --max-time 180 -o "$tmp/caddy.tar.xz" "$CADDY_NAIVE_URL" \
            || { rm -rf "$tmp"; red "下载 NaiveProxy Caddy 失败"; return 1; }
        tar -xf "$tmp/caddy.tar.xz" -C "$tmp" \
            || { rm -rf "$tmp"; red "解压 NaiveProxy Caddy 失败"; return 1; }
        [ -f "$tmp/caddy-forwardproxy-naive/caddy" ] \
            || { rm -rf "$tmp"; red "压缩包中未找到 caddy"; return 1; }
        install -m 755 "$tmp/caddy-forwardproxy-naive/caddy" /usr/bin/caddy || { rm -rf "$tmp"; return 1; }
    else
        info "当前架构为 arm64，使用 Go 编译 NaiveProxy Caddy（较慢）"
        apt-get install -y -qq golang-go >/dev/null 2>&1 || { rm -rf "$tmp"; red "安装 Go 失败"; return 1; }
        ( cd "$tmp" && GOBIN="$tmp/bin" go install github.com/caddyserver/xcaddy/cmd/xcaddy@latest \
            && "$tmp/bin/xcaddy" build --with github.com/caddyserver/forwardproxy=github.com/klzgrad/forwardproxy@naive ) \
            || { rm -rf "$tmp"; red "编译 NaiveProxy Caddy 失败"; return 1; }
        install -m 755 "$tmp/caddy" /usr/bin/caddy || { rm -rf "$tmp"; return 1; }
    fi
    rm -rf "$tmp"
}

write_caddyfile() {
    local hosts=":${NAIVE_PORT}" d
    for d in "$NAIVE_DOMAIN" "$NAIVE_V4_DOMAIN" "$NAIVE_V6_DOMAIN"; do
        [ -n "$d" ] || continue
        case ",$hosts," in *",${d}:${NAIVE_PORT},"*) ;; *) hosts="$hosts, ${d}:${NAIVE_PORT}" ;; esac
    done

    cat > "$CADDYFILE" <<EOF
{
  order forward_proxy first
}

$hosts {
  tls
  forward_proxy {
    basic_auth "$(caddy_escape "$NAIVE_USER")" "$(caddy_escape "$NAIVE_PASS")"
    hide_ip
    hide_via
    probe_resistance
  }
  file_server {
    root $WWW_DIR
  }
}
EOF
    if getent group caddy >/dev/null 2>&1; then
        chown root:caddy "$CADDYFILE" 2>/dev/null || true
        chmod 640 "$CADDYFILE"
    else
        chmod 644 "$CADDYFILE"
    fi
}

write_www() {
    mkdir -p "$WWW_DIR"
    if [ ! -f "$WWW_DIR/index.html" ]; then
        cat > "$WWW_DIR/index.html" <<'EOF'
<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Welcome</title></head>
<body style="font-family:system-ui,sans-serif;max-width:720px;margin:10vh auto;padding:0 20px;line-height:1.7">
<h1>Hello</h1>
<p>This is a personal web server.</p>
</body>
</html>
EOF
    fi
    chmod 755 "$WWW_DIR"
    chmod 644 "$WWW_DIR/index.html"
}

apply_naive() {
    write_caddyfile
    write_www
    mkdir -p /etc/caddy
    ln -sfn "$CADDYFILE" "$CADDY_FILE"
    if ! caddy validate --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1; then
        red "Caddyfile 校验失败："
        caddy validate --config "$CADDYFILE" --adapter caddyfile 2>&1 | sed 's/^/  /'
        return 1
    fi
    systemctl enable caddy >/dev/null 2>&1 || true
    systemctl restart caddy >/dev/null 2>&1 || true
    local i
    for i in $(seq 1 10); do
        systemctl is-active --quiet caddy && return 0
        sleep 1
    done
    yellow "Caddy 未进入运行状态，通常是域名解析未生效或证书申请失败"
    echo "  查看日志：journalctl -u caddy -n 50"
    return 1
}

install_naive() {
    info "安装 NaiveProxy"
    ensure_caddy_pkg || return 1
    ensure_naive_binary || return 1
    open_port 80
    open_port "$NAIVE_PORT"
    apply_naive || return 1
    green "NaiveProxy 已就绪"
}

# ── 统一客户端配置 ────────────────────────────────────────────────────────────

build_mihomo() {
    local have_v4="$SERVER_IP4" have_v6="$SERVER_IP6" d
    local -a names=()

    {
        echo "# mihomo / Clash Meta 配置 —— 由 my 生成"
        echo "# 本文件包含 mieru、Snell、NaiveProxy 三种协议的节点"
        echo "# 兼容性：客户端需支持 mieru / naive；不支持时请注释掉对应节点，否则整份 YAML 校验会失败。"
        echo "# Snell 需客户端支持 version 6；NaiveProxy 默认校验证书（sni），仅自签证书才考虑 skip-cert-verify。"
        echo "mixed-port: 7890"
        echo "allow-lan: false"
        echo "mode: rule"
        echo "log-level: info"
        echo "ipv6: true"
        echo
        echo "dns:"
        echo "  enable: true"
        echo "  enhanced-mode: fake-ip"
        echo "  nameserver:"
        echo "    - https://dns.alidns.com/dns-query"
        echo "    - https://doh.pub/dns-query"
        echo "  fake-ip-filter:"
        echo "    - \"+.lan\""
        echo "    - \"+.local\""
        echo
        echo "proxies:"

        if [ -n "$have_v4" ]; then
            cat <<EOF
  - name: "my-mieru-v4"
    type: mieru
    server: "$(yaml_escape "$SERVER_IP4")"
    port: $MIERU_PORT
    transport: TCP
    username: "$(yaml_escape "$MIERU_USER")"
    password: "$(yaml_escape "$MIERU_PASS")"
    multiplexing: MULTIPLEXING_LOW
EOF
            names+=("my-mieru-v4")
        fi
        if [ -n "$have_v6" ]; then
            cat <<EOF
  - name: "my-mieru-v6"
    type: mieru
    server: "$(yaml_escape "$SERVER_IP6")"
    port: $MIERU_PORT
    transport: TCP
    username: "$(yaml_escape "$MIERU_USER")"
    password: "$(yaml_escape "$MIERU_PASS")"
    multiplexing: MULTIPLEXING_LOW
EOF
            names+=("my-mieru-v6")
        fi

        if [ -n "$have_v4" ]; then
            cat <<EOF
  - name: "my-snell-v4"
    type: snell
    server: "$(yaml_escape "$SERVER_IP4")"
    port: $SNELL_PORT
    psk: "$(yaml_escape "$SNELL_PSK")"
    version: 6
    mode: $(yaml_escape "$SNELL_MODE")
    udp: true
EOF
            names+=("my-snell-v4")
        fi
        if [ -n "$have_v6" ]; then
            cat <<EOF
  - name: "my-snell-v6"
    type: snell
    server: "$(yaml_escape "$SERVER_IP6")"
    port: $SNELL_PORT
    psk: "$(yaml_escape "$SNELL_PSK")"
    version: 6
    mode: $(yaml_escape "$SNELL_MODE")
    udp: true
EOF
            names+=("my-snell-v6")
        fi

        if [ -n "$have_v4" ]; then
            cat <<EOF
  - name: "my-naive-v4"
    type: naive
    server: "$(yaml_escape "$NAIVE_V4_DOMAIN")"
    port: $NAIVE_PORT
    username: "$(yaml_escape "$NAIVE_USER")"
    password: "$(yaml_escape "$NAIVE_PASS")"
    sni: "$(yaml_escape "$NAIVE_V4_DOMAIN")"
    udp: true
EOF
            names+=("my-naive-v4")
        fi
        if [ -n "$have_v6" ]; then
            cat <<EOF
  - name: "my-naive-v6"
    type: naive
    server: "$(yaml_escape "$NAIVE_V6_DOMAIN")"
    port: $NAIVE_PORT
    username: "$(yaml_escape "$NAIVE_USER")"
    password: "$(yaml_escape "$NAIVE_PASS")"
    sni: "$(yaml_escape "$NAIVE_V6_DOMAIN")"
    udp: true
EOF
            names+=("my-naive-v6")
        fi

        echo
        echo "proxy-groups:"
        echo "  - name: PROXY"
        echo "    type: select"
        echo "    proxies:"
        for d in "${names[@]}"; do echo "      - \"$d\""; done
        echo "      - DIRECT"
        echo
        echo "rules:"
        echo "  - GEOIP,LAN,DIRECT,no-resolve"
        echo "  - GEOSITE,cn,DIRECT"
        echo "  - GEOIP,CN,DIRECT"
        echo "  - MATCH,PROXY"
    } > "$YAML_FILE"
    chmod 600 "$YAML_FILE"
}

join_json() {
    local IFS=,
    printf '%s' "$*"
}

build_singbox() {
    # main：sing-box 主线可用的 Snell + NaiveProxy 配置
    # mieru：sing-box 主线不支持 mieru，单独生成给 Hiddify / mbox 等支持 mieru 的分支使用
    local mode="${1:-main}"
    local -a outs=() tags=()
    local first="direct"
    local outfile="$SINGBOX_FILE"

    if [ "$mode" = "mieru" ]; then
        outfile="$MIERU_JSON_FILE"
        if [ -n "$SERVER_IP4" ]; then
            outs+=("$(cat <<EOF
    {
      "type": "mieru",
      "tag": "my-mieru-v4",
      "server": "$(json_escape "$SERVER_IP4")",
      "server_port": $MIERU_PORT,
      "transport": "TCP",
      "username": "$(json_escape "$MIERU_USER")",
      "password": "$(json_escape "$MIERU_PASS")",
      "multiplexing": "MULTIPLEXING_LOW"
    }
EOF
)")
            tags+=("\"my-mieru-v4\"")
            [ "$first" = "direct" ] && first="my-mieru-v4"
        fi
        if [ -n "$SERVER_IP6" ]; then
            outs+=("$(cat <<EOF
    {
      "type": "mieru",
      "tag": "my-mieru-v6",
      "server": "$(json_escape "$SERVER_IP6")",
      "server_port": $MIERU_PORT,
      "transport": "TCP",
      "username": "$(json_escape "$MIERU_USER")",
      "password": "$(json_escape "$MIERU_PASS")",
      "multiplexing": "MULTIPLEXING_LOW"
    }
EOF
)")
            tags+=("\"my-mieru-v6\"")
            [ "$first" = "direct" ] && first="my-mieru-v6"
        fi
    else
        if [ -n "$SERVER_IP4" ]; then
            outs+=("$(cat <<EOF
    {
      "type": "snell",
      "tag": "my-snell-v4",
      "server": "$(json_escape "$SERVER_IP4")",
      "server_port": $SNELL_PORT,
      "psk": "$(json_escape "$SNELL_PSK")",
      "version": 6,
      "mode": "$(json_escape "$SNELL_MODE")"
    }
EOF
)")
            tags+=("\"my-snell-v4\"")
            [ "$first" = "direct" ] && first="my-snell-v4"
        fi
        if [ -n "$SERVER_IP6" ]; then
            outs+=("$(cat <<EOF
    {
      "type": "snell",
      "tag": "my-snell-v6",
      "server": "$(json_escape "$SERVER_IP6")",
      "server_port": $SNELL_PORT,
      "psk": "$(json_escape "$SNELL_PSK")",
      "version": 6,
      "mode": "$(json_escape "$SNELL_MODE")"
    }
EOF
)")
            tags+=("\"my-snell-v6\"")
            [ "$first" = "direct" ] && first="my-snell-v6"
        fi
        if [ -n "$SERVER_IP4" ]; then
            outs+=("$(cat <<EOF
    {
      "type": "naive",
      "tag": "my-naive-v4",
      "server": "$(json_escape "$NAIVE_V4_DOMAIN")",
      "server_port": $NAIVE_PORT,
      "username": "$(json_escape "$NAIVE_USER")",
      "password": "$(json_escape "$NAIVE_PASS")",
      "tls": { "enabled": true, "server_name": "$(json_escape "$NAIVE_V4_DOMAIN")" }
    }
EOF
)")
            tags+=("\"my-naive-v4\"")
            [ "$first" = "direct" ] && first="my-naive-v4"
        fi
        if [ -n "$SERVER_IP6" ]; then
            outs+=("$(cat <<EOF
    {
      "type": "naive",
      "tag": "my-naive-v6",
      "server": "$(json_escape "$NAIVE_V6_DOMAIN")",
      "server_port": $NAIVE_PORT,
      "username": "$(json_escape "$NAIVE_USER")",
      "password": "$(json_escape "$NAIVE_PASS")",
      "tls": { "enabled": true, "server_name": "$(json_escape "$NAIVE_V6_DOMAIN")" }
    }
EOF
)")
            tags+=("\"my-naive-v6\"")
            [ "$first" = "direct" ] && first="my-naive-v6"
        fi
    fi

    cat > "$outfile" <<EOF
{
  "log": { "level": "info", "timestamp": true },
  "dns": {
    "servers": [
      { "tag": "remote", "type": "tls", "server": "8.8.8.8" },
      { "tag": "local", "type": "udp", "server": "223.5.5.5" }
    ],
    "final": "remote"
  },
  "inbounds": [
    { "type": "mixed", "tag": "mixed-in", "listen": "127.0.0.1", "listen_port": 7890 }
  ],
  "outbounds": [
    {
      "type": "selector",
      "tag": "PROXY",
      "outbounds": [$(join_json "${tags[@]}")],
      "default": "$first"
    },
$(join_json "${outs[@]}"),
    { "type": "direct", "tag": "direct" }
  ],
  "route": {
    "rules": [
      { "action": "sniff" },
      { "protocol": "dns", "action": "hijack-dns" },
      { "ip_is_private": true, "outbound": "direct" }
    ],
    "final": "PROXY",
    "auto_detect_interface": true,
    "default_domain_resolver": "local"
  }
}
EOF
    chmod 600 "$outfile"
    if command -v jq >/dev/null 2>&1; then
        if jq . "$outfile" > "$outfile.tmp" 2>/dev/null; then
            chmod 600 "$outfile.tmp"
            mv -f "$outfile.tmp" "$outfile"
        else
            rm -f "$outfile.tmp"
        fi
    fi
}

build_share() {
    local u p host q label
    {
        echo "# my 分享链接（可直接导入支持的客户端）"
        echo

        if [ -n "$SERVER_IP4" ]; then
            host="$SERVER_IP4"
            u=$(urlencode "$MIERU_USER"); p=$(urlencode "$MIERU_PASS")
            echo "[mieru IPv4] mierus://$u:$p@$host?profile=my-mieru-v4&port=$MIERU_PORT&protocol=TCP&multiplexing=MULTIPLEXING_LOW#my-mieru-v4"
        fi
        if [ -n "$SERVER_IP6" ]; then
            host="[$SERVER_IP6]"
            u=$(urlencode "$MIERU_USER"); p=$(urlencode "$MIERU_PASS")
            echo "[mieru IPv6] mierus://$u:$p@$host?profile=my-mieru-v6&port=$MIERU_PORT&protocol=TCP&multiplexing=MULTIPLEXING_LOW#my-mieru-v6"
        fi

        if [ -n "$SERVER_IP4" ]; then
            host="$SERVER_IP4"; p=$(urlencode "$SNELL_PSK"); q=$(urlencode "$SNELL_MODE")
            echo "[snell IPv4] snell://$p@$host:$SNELL_PORT?version=6&mode=$q#my-snell-v4"
        fi
        if [ -n "$SERVER_IP6" ]; then
            host="[$SERVER_IP6]"; p=$(urlencode "$SNELL_PSK"); q=$(urlencode "$SNELL_MODE")
            echo "[snell IPv6] snell://$p@$host:$SNELL_PORT?version=6&mode=$q#my-snell-v6"
        fi

        if [ -n "$SERVER_IP4" ]; then
            u=$(urlencode "$NAIVE_USER"); p=$(urlencode "$NAIVE_PASS")
            label=$(urlencode "my-naive-v4")
            echo "[naive IPv4] naive://$u:$p@$NAIVE_V4_DOMAIN:$NAIVE_PORT?sni=$NAIVE_V4_DOMAIN#$label"
            echo "[naive IPv4] naive+https://$u:$p@$NAIVE_V4_DOMAIN:$NAIVE_PORT?sni=$NAIVE_V4_DOMAIN#$label"
        fi
        if [ -n "$SERVER_IP6" ]; then
            u=$(urlencode "$NAIVE_USER"); p=$(urlencode "$NAIVE_PASS")
            label=$(urlencode "my-naive-v6")
            echo "[naive IPv6] naive://$u:$p@$NAIVE_V6_DOMAIN:$NAIVE_PORT?sni=$NAIVE_V6_DOMAIN#$label"
            echo "[naive IPv6] naive+https://$u:$p@$NAIVE_V6_DOMAIN:$NAIVE_PORT?sni=$NAIVE_V6_DOMAIN#$label"
        fi
    } > "$SHARE_FILE"
    chmod 600 "$SHARE_FILE"
}

generate_client_files() {
    load_state || return 1
    build_mihomo
    build_singbox main
    build_singbox mieru
    rm -f "$LEGACY_JSON_FILE"
    build_share
}

show_info() {
    local f missing=""
    for f in "$SHARE_FILE" "$YAML_FILE" "$SINGBOX_FILE" "$MIERU_JSON_FILE"; do
        [ -f "$f" ] || missing="$missing $f"
    done

    if [ -n "$missing" ]; then
        yellow "检测到以下配置文件缺失：$missing"
        local c
        c=$(read_tty "是否现在生成？[Y/n]: ")
        case "$c" in
            n|N|no|NO) yellow "已跳过生成，仅显示现有信息" ;;
            *) generate_client_files || { red "生成失败，请检查 state.env 或重新安装"; return 1; } ;;
        esac
    fi

    echo
    green "==================== 分享链接 ===================="
    if [ -f "$SHARE_FILE" ]; then
        cat "$SHARE_FILE"
    else
        yellow "  暂无 $SHARE_FILE"
    fi
    echo
    green "================ 配置文件存放位置 ================"
    echo "  mihomo（三协议）          : $YAML_FILE"
    echo "  sing-box（Snell + Naive） : $SINGBOX_FILE"
    echo "  支持 mieru 的 sing-box    : $MIERU_JSON_FILE"
    echo "  分享链接汇总              : $SHARE_FILE"
    echo "  服务端配置目录            : $APP_DIR"
    green "=================================================="
    yellow "提示：配置文件中含密码，请勿公开分享；云厂商安全组需自行放行对应 TCP 端口。"
    yellow "      mihomo 客户端版本过旧时，缺少 mieru/naive 支持会导致整份 YAML 校验失败，"
    yellow "      可先注释掉对应节点；Snell 需 version 6，Naive 默认校验证书（sni）。"
    echo
}

# ── 系统优化 ──────────────────────────────────────────────────────────────────

enable_bbr() {
    if modprobe tcp_bbr 2>/dev/null || grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' > "$BBR_FILE"
        sysctl -p "$BBR_FILE" >/dev/null 2>&1 || yellow "BBR 写入失败（容器类 VPS 常见），不影响使用"
    fi
}

sync_time() {
    command -v timedatectl >/dev/null 2>&1 || return 0
    timedatectl set-ntp true >/dev/null 2>&1 || true
    sleep 1
    [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ] || \
        yellow "服务器时间未同步，mieru 等协议可能连不上，请安装 chrony 或开启 NTP"
}

# ── 安装 / 更新 ───────────────────────────────────────────────────────────────

install_command() {
    local src="${BASH_SOURCE[0]:-$0}" real
    real=$(readlink -f "$src" 2>/dev/null || printf '%s' "$src")
    if [ "$real" != "$CMD_PATH" ]; then
        install -m 755 "$real" "$CMD_PATH" 2>/dev/null || \
            install -m 755 "$src" "$CMD_PATH" 2>/dev/null || return 1
    else
        chmod 755 "$CMD_PATH" 2>/dev/null || true
    fi
    rm -f /usr/local/bin/my-snell /usr/local/bin/my-mieru /usr/local/bin/my-naive
    hash -r 2>/dev/null || true
}

install_all() {
    INSTALL_DONE=0
    local ok=0

    install_mieru || ok=1
    install_snell || ok=1
    install_naive || ok=1

    enable_bbr
    sync_time

    if [ "$ok" -eq 0 ]; then
        INSTALL_DONE=1
        save_state
        generate_client_files
        install_command || yellow "创建 my 命令失败，请检查 /usr/local/bin 权限"
        green "全部安装完成"
        show_info
        green "以后在终端输入 my 即可打开管理菜单。"
        return 0
    fi

    save_state
    red "有组件安装失败，已安装的部分会保留。重新运行 my 会自动重试。"
    return 1
}

first_install() {
    prepare_system
    check_conflicts
    need_tty
    detect_ips
    echo

    USED_PORTS=""
    prompt_mieru
    prompt_snell
    prompt_naive

    CADDY_INSTALLED="0"
    SNELL_USER_CREATED="0"
    FW_TYPE="none"
    INSTALL_DONE="0"
    save_state
    install_command >/dev/null 2>&1 || true
    install_all
}

update_script() {
    info "检查脚本更新"
    local tmp newver
    tmp=$(mktemp) || return 1
    if ! curl -fsSL --retry 2 --connect-timeout 10 --max-time 60 "$UPDATE_URL" -o "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        red "下载新版本失败，请检查网络"
        return 1
    fi
    if ! bash -n "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        red "新版本脚本语法检查失败，已取消更新"
        return 1
    fi
    newver=$(grep -m1 '^MY_VERSION=' "$tmp" | cut -d'"' -f2)
    if [ "$newver" = "$MY_VERSION" ]; then
        rm -f "$tmp"
        green "当前已是最新版本（$MY_VERSION）"
        return 0
    fi
    cp -f "$tmp" "$CMD_PATH.new" && chmod 755 "$CMD_PATH.new" && mv -f "$CMD_PATH.new" "$CMD_PATH" \
        || { rm -f "$tmp" "$CMD_PATH.new"; red "写入 $CMD_PATH 失败"; return 1; }
    rm -f "$tmp"
    green "已更新到 ${newver:-新版本}，请重新运行 my；如缺少客户端配置文件，菜单 2 会提示生成"
}

# ── 修改配置 ──────────────────────────────────────────────────────────────────

modify_mieru() {
    local old="$MIERU_PORT"
    USED_PORTS=""
    prompt_mieru
    apply_mieru || return 1
    [ "$old" != "$MIERU_PORT" ] && close_port "$old"
    open_port "$MIERU_PORT"
    save_state
    generate_client_files
    green "mieru 配置已更新"
}

modify_snell() {
    local old="$SNELL_PORT"
    USED_PORTS=""
    prompt_snell
    apply_snell || return 1
    [ "$old" != "$SNELL_PORT" ] && close_port "$old"
    open_port "$SNELL_PORT"
    save_state
    generate_client_files
    green "Snell 配置已更新"
}

modify_naive() {
    local old="$NAIVE_PORT"
    USED_PORTS=""
    prompt_naive
    open_port 80
    [ "$old" != "$NAIVE_PORT" ] && open_port "$NAIVE_PORT"
    if ! apply_naive; then
        if [ "$old" != "$NAIVE_PORT" ]; then
            close_port "$NAIVE_PORT"
            open_port "$old"
        fi
        return 1
    fi
    [ "$old" != "$NAIVE_PORT" ] && close_port "$old"
    save_state
    generate_client_files
    green "NaiveProxy 配置已更新"
}

modify_menu() {
    local c
    while true; do
        echo
        cyan "============== 修改配置 =============="
        echo "  1. 修改 mieru"
        echo "  2. 修改 Snell"
        echo "  3. 修改 NaiveProxy"
        echo "  0. 返回"
        cyan "======================================"
        c=$(read_tty "请选择: ")
        case "$c" in
            1) modify_mieru; pause ;;
            2) modify_snell; pause ;;
            3) modify_naive; pause ;;
            0|"") return ;;
            *) red "请输入 0-3" ;;
        esac
    done
}

# ── 卸载 ──────────────────────────────────────────────────────────────────────

purge_self() {
    local p self
    self=$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]:-$0}")
    for p in "$self" "${BASH_SOURCE[0]:-$0}" "$0" "$CMD_PATH" \
             "$PWD/my.sh" "${HOME:-/root}/my.sh" /root/my.sh /tmp/my.sh /usr/local/bin/my.sh; do
        [ -n "$p" ] || continue
        case "$p" in
            /bin/bash|/usr/bin/bash|/bin/sh|/usr/bin/sh|/dev/*|/proc/*) continue ;;
        esac
        rm -f "$p" "$p.backup" "$p.new" 2>/dev/null || true
    done
}

uninstall_all() {
    load_state 2>/dev/null || true
    echo
    yellow "将卸载 my 安装的全部内容："
    echo "  - mieru(mita)、Snell、NaiveProxy(Caddy) 服务与程序"
    echo "  - /etc/my 下所有配置、分享链接和客户端文件"
    echo "  - my 命令与本脚本，以及防火墙中放行的端口"
    echo
    local c
    c=$(read_tty "确认卸载？输入 y 确认 [y/N]: ")
    case "$c" in y|Y|yes|YES) ;; *) yellow "已取消"; return 0 ;; esac

    info "停止服务"
    systemctl stop snell >/dev/null 2>&1 || true
    systemctl disable snell >/dev/null 2>&1 || true
    systemctl stop caddy >/dev/null 2>&1 || true
    systemctl disable caddy >/dev/null 2>&1 || true
    if command -v mita >/dev/null 2>&1; then
        mita stop >/dev/null 2>&1 || true
        systemctl stop mita >/dev/null 2>&1 || true
        systemctl disable mita >/dev/null 2>&1 || true
    fi

    info "关闭防火墙端口"
    [ -n "${MIERU_PORT:-}" ] && close_port "$MIERU_PORT"
    [ -n "${SNELL_PORT:-}" ] && close_port "$SNELL_PORT"
    [ -n "${NAIVE_PORT:-}" ] && close_port "$NAIVE_PORT"
    [ -f "$APP_DIR/.port80" ] && close_port 80

    info "卸载软件包"
    if command -v mita >/dev/null 2>&1 || dpkg -s mita >/dev/null 2>&1; then
        dpkg -P mita >/dev/null 2>&1 || apt-get purge -y mita >/dev/null 2>&1 || true
    fi
    if [ "${CADDY_INSTALLED:-0}" = "1" ] && dpkg -s caddy >/dev/null 2>&1; then
        apt-get purge -y caddy >/dev/null 2>&1 || true
    fi
    rm -f "$CADDY_LIST" "$CADDY_KEYRING" /usr/share/keyrings/caddy-stable-archive-keyring.gpg

    info "删除文件"
    systemctl daemon-reload >/dev/null 2>&1 || true
    rm -f "$SNELL_UNIT" /etc/systemd/system/multi-user.target.wants/snell.service
    rm -f /etc/systemd/system/snell-*.service /etc/systemd/system/multi-user.target.wants/snell-*.service
    rm -rf /etc/systemd/system/snell.service.d /etc/systemd/system/snell-*.service.d /etc/systemd/system/caddy.service.d
    rm -f "$SNELL_BIN" /usr/local/bin/snell-server /usr/local/bin/snell-server-v6
    rm -rf "$APP_DIR" /etc/snell /etc/mita /etc/caddy /var/lib/caddy /var/lib/mita /var/log/mita
    rm -f "$CADDY_FILE" /etc/sysctl.d/99-my-bbr.conf /etc/sysctl.d/99-mieru-bbr.conf
    rm -rf /var/www/xkcdpw-html /etc/naive-client /etc/mieru-selfhost
    rm -f /root/mieru-client.yaml /root/mieru-singbox.json /root/_naive_url_
    rm -f /usr/local/bin/my-snell /usr/local/bin/my-mieru /usr/local/bin/my-naive
    rm -f /usr/local/bin/snell /usr/local/bin/snell-debian /usr/local/bin/snell.sh
    rm -f /root/my-snell.sh /root/my-mieru.sh /root/my-naive.sh
    rm -rf /tmp/caddy-forwardproxy-naive /tmp/caddy-forwardproxy-naive.tar.xz /tmp/caddy_naive_config.txt /tmp/go_naive_caddy
    rm -rf /tmp/my-snell.* 2>/dev/null || true
    systemctl reset-failed snell caddy mita >/dev/null 2>&1 || true

    info "删除服务用户"
    if [ "${SNELL_USER_CREATED:-0}" = "1" ]; then
        if getent passwd "$SNELL_USER" >/dev/null 2>&1; then
            pkill -u "$SNELL_USER" 2>/dev/null || true
            userdel "$SNELL_USER" >/dev/null 2>&1 || true
        fi
        getent group "$SNELL_USER" >/dev/null 2>&1 && groupdel "$SNELL_USER" >/dev/null 2>&1 || true
    fi
    if [ "${CADDY_INSTALLED:-0}" = "1" ]; then
        getent passwd caddy >/dev/null 2>&1 && userdel caddy >/dev/null 2>&1 || true
        getent group caddy >/dev/null 2>&1 && groupdel caddy >/dev/null 2>&1 || true
    fi

    info "删除脚本自身"
    purge_self
    green "卸载完成，相关文件已清理"
    exit 0
}

# ── 主菜单 ────────────────────────────────────────────────────────────────────

main_menu() {
    local c
    while true; do
        clear 2>/dev/null || true
        cyan "=============== my 管理菜单 v$MY_VERSION ==============="
        echo "  1. 更新脚本"
        echo "  2. 配置信息"
        echo "  3. 修改配置"
        echo "  4. 卸载脚本"
        echo "  0. 退出脚本"
        cyan "========================================================"
        c=$(read_tty "请选择: ")
        case "$c" in
            1) update_script; pause ;;
            2) show_info; pause ;;
            3) modify_menu ;;
            4) uninstall_all ;;
            0|"") green "再见"; exit 0 ;;
            *) red "请输入 0-4" ;;
        esac
    done
}

# ── 入口 ──────────────────────────────────────────────────────────────────────

main() {
    check_root
    check_os

    if [ -f "$STATE_FILE" ]; then
        load_state
        if [ "${INSTALL_DONE:-0}" != "1" ]; then
            prepare_system
            install_all || true
        fi
        main_menu
    else
        first_install
    fi
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
    main "$@"
fi
