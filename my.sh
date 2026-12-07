#!/usr/bin/env bash
# my —— mieru + Snell v6 + NaiveProxy 三合一自建代理脚本（Debian / Ubuntu x86_64 + systemd）

set -uo pipefail

MY_VERSION="1.0.8"

APP_DIR="/etc/my"
STATE_FILE="$APP_DIR/state.env"
YAML_FILE="$APP_DIR/client.yaml"
SINGBOX_FILE="$APP_DIR/sing-box.json"
MIERU_JSON_FILE="$APP_DIR/mieru.json"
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

red()    { printf '%b\n' "${RED}$*${RESET}"; }
green()  { printf '%b\n' "${GREEN}$*${RESET}"; }
yellow() { printf '%b\n' "${YELLOW}$*${RESET}"; }
cyan()   { printf '%b\n' "${CYAN}$*${RESET}"; }
info()   { printf '==> %s\n' "$*"; }
die()    { red "错误：$*"; exit 1; }

check_env() {
    [ "$(id -u)" = "0" ] || die "请用 root 运行"
    case "$(uname -m)" in
        x86_64|amd64) ;;
        *) die "仅支持 x86_64 架构（当前：$(uname -m)）" ;;
    esac
    local os_id="" os_like=""
    if [ -f /etc/os-release ]; then
        os_id=$(. /etc/os-release; printf '%s' "${ID:-}")
        os_like=$(. /etc/os-release; printf '%s' "${ID_LIKE:-}")
    fi
    case " $os_id $os_like " in
        *" debian "*|*" ubuntu "*) ;;
        *) die "仅支持 Debian / Ubuntu（当前：${os_id:-未知}）" ;;
    esac
    command -v systemctl >/dev/null 2>&1 || die "需要 systemd 环境"
}

# ── 交互 ──────────────────────────────────────────────────────────────────────

need_tty() { [ -r /dev/tty ] || [ -t 0 ] || die "需要交互终端，请执行：bash my.sh"; }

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
    local input def="${2:-}"
    input=$(read_tty "$1${def:+ [$def]}: ")
    if [ -z "$input" ] && [ -n "$def" ]; then
        # 直接回车时把实际生效的默认值回显到终端，避免看起来“没使用默认值”
        printf '%s\n' "$def" >/dev/tty 2>/dev/null || true
    fi
    printf '%s' "${input:-$def}"
}

pause() { read_tty "按回车继续..." >/dev/null; }

# ── 工具与输入校验 ────────────────────────────────────────────────────────────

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
    [ "${#s}" -ge 12 ] && printf '%s' "$s" || printf 'my%s' "$(rand_str 22)"
}

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'
'/\\n}"; s="${s//$''/\\r}"; s="${s//$'	'/\\t}"
    printf '%s' "$s"
}

yaml_escape() {
    local s="$1"
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; s="${s//$'	'/\\t}"
    printf '%s' "$s"
}

caddy_escape() {
    local s="$1"
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
    printf '%s' "$s"
}

urlencode() {
    local s="$1" i c out="" LC_ALL=C
    for ((i=0; i<${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
            [a-zA-Z0-9.~_-]) out+="$c" ;;
            *) printf -v c '%%%02X' "'$c"; out+="$c" ;;
        esac
    done
    printf '%s' "$out"
}

port_in_use() {
    command -v ss >/dev/null 2>&1 || return 1
    [ -n "$(ss -Htln "sport = :$1" 2>/dev/null)" ]
}

port_taken() {
    local p="$1" allow="${2:-}"
    [ "$p" = "$allow" ] && return 1
    [[ " ${USED_PORTS:-} " == *" $p "* ]] && return 0
    port_in_use "$p"
}

pick_port() {
    local p i
    for i in $(seq 1 80); do
        p=$((11000 + RANDOM % 18902))
        port_taken "$p" || { printf '%s' "$p"; return; }
    done
    printf '%s' $((20000 + RANDOM % 20000))
}

ask_port() {
    local label="$1" def="$2" allow="${3:-}" p
    while true; do
        p=$(ask "$label" "$def")
        if ! [[ "$p" =~ ^[0-9]+$ ]] || [ "$p" -lt 1 ] || [ "$p" -gt 65535 ]; then
            red "  端口必须是 1-65535 之间的数字"
        elif [ "$p" = "80" ]; then
            red "  80 端口不可用，请换一个"
        elif port_taken "$p" "$allow"; then
            red "  端口 $p 已被占用，请换一个"
        else
            printf '%s' "$p"; return
        fi
    done
}

ask_user() {
    local v
    while true; do
        v=$(ask "$1" "$2")
        [[ "$v" =~ ^[A-Za-z0-9_.@-]{1,64}$ ]] && { printf '%s' "$v"; return; }
        red "  用户名仅支持字母、数字、_ . @ -（1-64 位）"
    done
}

ask_pass() {
    local v
    while true; do
        v=$(ask "$1" "$2")
        if [ "${#v}" -ge 6 ] && [ "${#v}" -le 128 ] && [[ "$v" != *$'
'* && "$v" != *$''* ]]; then
            printf '%s' "$v"; return
        fi
        red "  密码需为 6-128 位且不能包含换行"
    done
}

ask_psk() {
    local v
    while true; do
        v=$(ask "$1" "$2")
        if [ "${#v}" -ge 12 ] && [ "${#v}" -le 255 ] && [[ "$v" =~ ^[A-Za-z0-9._~+/=@%^\&\*!\?-]+$ ]]; then
            printf '%s' "$v"; return
        fi
        red "  PSK 需为 12-255 位，仅支持字母、数字和 . _ ~ + / = @ % ^ & * ! ? -"
    done
}

ask_domain() {
    local v
    while true; do
        v=$(ask "$1" "$2")
        v="${v#http://}"; v="${v#https://}"; v="${v%%/*}"
        if [[ "$v" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] && [[ "$v" == *.* ]]; then
            printf '%s' "$v"; return
        fi
        red "  请输入有效域名，例如 example.com"
    done
}

ask_dns() {
    local v
    while true; do
        v=$(ask "$1" "$2")
        if [[ "$v" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ && "$v" != *" "* ]] || [[ "$v" == *:*:* ]]; then
            printf '%s' "$v"; return
        fi
        red "  请输入有效的 DNS IP，例如 1.1.1.1 或 2606:4700:4700::1111"
    done
}

default_dns() {
    local d
    d=$(awk '/^nameserver[[:space:]]/{print $2; exit}' /etc/resolv.conf 2>/dev/null || true)
    printf '%s' "${d:-1.1.1.1}"
}

# ── 网络与版本查询 ────────────────────────────────────────────────────────────

public_ipv4() {
    local ip u
    for u in https://api.ipify.org https://ifconfig.me https://ipinfo.io/ip https://ipv4.icanhazip.com; do
        ip=$(curl -4 -fsS --max-time 6 "$u" 2>/dev/null | tr -d '[:space:]') || true
        [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { printf '%s' "$ip"; return; }
    done
}

public_ipv6() {
    local ip u
    for u in https://api6.ipify.org https://ipv6.icanhazip.com https://ifconfig.co; do
        ip=$(curl -6 -fsS --max-time 6 "$u" 2>/dev/null | tr -d '[:space:]') || true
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
    json=$(curl -fsSL --max-time 12 https://api.github.com/repos/enfein/mieru/releases/latest 2>/dev/null) || true
    v=$(printf '%s\n' "$json" | sed -n 's/.*"tag_name":[[:space:]]*"v\{0,1\}\([0-9][0-9.]*\)".*/\1/p' | sed -n '1p')
    [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && printf '%s' "$v" || printf '%s' "$MIERU_FALLBACK"
}

latest_snell_version() {
    local v
    v=$(curl -sL --max-time 15 "https://kb.nssurge.com/surge-knowledge-base/release-notes/snell" 2>/dev/null \
        | grep -oE "snell-server-v6\.[0-9]+\.[0-9]+[a-zA-Z0-9]*" \
        | sed 's/^snell-server-//' \
        | grep -viE 'rc|beta|alpha' \
        | sort -uV | tail -n 1) || true
    printf '%s' "${v:-$SNELL_FALLBACK}"
}

# ── 防火墙与状态 ──────────────────────────────────────────────────────────────

open_port() {
    local p="$1"
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep 'Status: active' >/dev/null; then
        ufw allow "$p/tcp" >/dev/null 2>&1 || true
        FW_TYPE="ufw"
        echo "  ufw 已放行 TCP $p"
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --add-port="$p/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
        FW_TYPE="firewalld"
        echo "  firewalld 已放行 TCP $p"
    fi
    [ "$p" = "80" ] && [ -d "$APP_DIR" ] && : > "$APP_DIR/.port80"
}

close_port() {
    local p="$1"
    [ -z "$p" ] && return 0
    command -v ufw >/dev/null 2>&1 && ufw delete allow "$p/tcp" >/dev/null 2>&1 || true
    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --remove-port="$p/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
    fi
}

STATE_VARS=(
    MY_VERSION INSTALL_DONE SERVER_IP4 SERVER_IP6
    MIERU_PORT MIERU_USER MIERU_PASS
    SNELL_PORT SNELL_PSK SNELL_MODE SNELL_DNS SNELL_IPV6
    NAIVE_DOMAIN NAIVE_V4_DOMAIN NAIVE_V6_DOMAIN NAIVE_PORT NAIVE_USER NAIVE_PASS
    FW_TYPE CADDY_INSTALLED SNELL_USER_CREATED
)

save_state() {
    local k
    mkdir -p "$APP_DIR"
    chmod 755 "$APP_DIR"
    {
        for k in "${STATE_VARS[@]}"; do
            printf '%s=%q\n' "$k" "${!k:-}"
        done
    } > "$STATE_FILE.tmp"
    chmod 600 "$STATE_FILE.tmp"
    mv -f "$STATE_FILE.tmp" "$STATE_FILE"
}

load_state() {
    [ -f "$STATE_FILE" ] || return 1
    # state.env 里也保存了 MY_VERSION；旧的 state.env 不应覆盖当前脚本版本。
    local saved_ver="$MY_VERSION"
    # shellcheck disable=SC1090
    . "$STATE_FILE"
    MY_VERSION="$saved_ver"
    INSTALL_DONE="${INSTALL_DONE:-0}"
    SNELL_MODE="${SNELL_MODE:-default}"
    SNELL_DNS="${SNELL_DNS:-1.1.1.1}"
    SNELL_IPV6="${SNELL_IPV6:-false}"
    NAIVE_PORT="${NAIVE_PORT:-443}"
    FW_TYPE="${FW_TYPE:-none}"
    CADDY_INSTALLED="${CADDY_INSTALLED:-0}"
    SNELL_USER_CREATED="${SNELL_USER_CREATED:-0}"
}

# ── 安装准备与交互 ────────────────────────────────────────────────────────────

prepare_system() {
    info "安装基础依赖"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq curl ca-certificates unzip jq openssl gnupg iproute2 >/dev/null 2>&1 || true
    command -v curl >/dev/null 2>&1 || die "curl 安装失败，请检查网络"
}

check_conflicts() {
    [ -f "$STATE_FILE" ] && return 0
    local c
    for c in mita mieru caddy snell-server; do
        if command -v "$c" >/dev/null 2>&1 || dpkg -s "$c" >/dev/null 2>&1; then
            die "检测到系统已安装 $c。为避免破坏现有配置，请先手动卸载后再运行本脚本"
        fi
    done 2>/dev/null
    [ -f "$SNELL_UNIT" ] && die "检测到已有 Snell systemd 服务，请先手动卸载"
}

detect_ips() {
    info "检测公网 IP"
    SERVER_IP4=$(public_ipv4)
    SERVER_IP6=$(public_ipv6)
    [ -n "$SERVER_IP4" ] && echo "  IPv4: $SERVER_IP4"
    [ -n "$SERVER_IP6" ] && echo "  IPv6: $SERVER_IP6"
    [ -n "$SERVER_IP4$SERVER_IP6" ] || die "未能检测到公网 IP，请检查网络后重试"
}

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
    SNELL_MODE=$(choose_snell_mode "${SNELL_MODE:-default}")
    SNELL_DNS=$(ask_dns "  Snell DNS" "${SNELL_DNS:-$(default_dns)}")
    [ -n "$SERVER_IP6" ] && SNELL_IPV6="true" || SNELL_IPV6="false"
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

# ── 各协议安装与配置 ──────────────────────────────────────────────────────────

ensure_mita() {
    command -v mita >/dev/null 2>&1 && return 0
    # 注意：mieru_*.deb 是客户端（提供 mieru 命令），mita_*.deb 才是服务端。
    # 必须下载 mita_*，否则装完没有 mita 命令，安装会静默失败。
    local latest file="" url tmp v cand
    tmp=$(mktemp -d)
    latest=$(latest_mieru_version)
    for v in "$latest" "$MIERU_FALLBACK"; do
        [ -z "$v" ] && continue
        cand="mita_${v}_amd64.deb"
        url="https://github.com/enfein/mieru/releases/download/v${v}/${cand}"
        if curl -fsSL --retry 2 -o "$tmp/$cand" "$url"; then
            file="$cand"
            info "下载 mita v$v"
            break
        fi
        [ "$v" = "$MIERU_FALLBACK" ] && break
    done
    if [ -z "$file" ]; then
        rm -rf "$tmp"
        red "下载 mita 服务端安装包失败（尝试版本：${latest:-未知} / $MIERU_FALLBACK）"
        return 1
    fi
    if curl -fsSL --retry 2 -o "$tmp/$file.sha256.txt" "$url.sha256.txt" 2>/dev/null; then
        (cd "$tmp" && sha256sum -c "$file.sha256.txt" >/dev/null) || { rm -rf "$tmp"; red "mita 校验失败"; return 1; }
    fi
    if ! dpkg -i "$tmp/$file" >/dev/null 2>&1; then
        apt-get -f install -y -qq >/dev/null 2>&1 || true
        if ! dpkg -i "$tmp/$file" >/dev/null 2>&1; then
            rm -rf "$tmp"
            red "mita 安装失败：dpkg -i $file"
            return 1
        fi
    fi
    rm -rf "$tmp"
    if ! command -v mita >/dev/null 2>&1; then
        red "mita 已安装但找不到命令，请检查 /usr/bin/mita 是否存在"
        return 1
    fi
}

apply_mieru() {
    local cfg i st
    command -v mita >/dev/null 2>&1 || { red "未找到 mita 命令，请先安装 mieru 服务端"; return 1; }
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
        rm -f "$cfg"; red "mita 拒绝了配置"; return 1
    fi
    rm -f "$cfg"
    systemctl enable mita >/dev/null 2>&1 || true
    mita stop >/dev/null 2>&1 || true
    mita start >/dev/null 2>&1 || systemctl restart mita >/dev/null 2>&1 || true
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
    ensure_mita && apply_mieru || return 1
    open_port "$MIERU_PORT"
    green "mieru 已就绪"
}

ensure_snell_binary() {
    [ -x "$SNELL_BIN" ] && return 0
    local ver url tmp
    ver=$(latest_snell_version)
    url="https://dl.nssurge.com/snell/snell-server-${ver}-linux-amd64.zip"
    info "下载 Snell $ver"
    tmp=$(mktemp -d)
    curl -fL --retry 2 --connect-timeout 10 --max-time 120 -o "$tmp/snell.zip" "$url" \
        && unzip -t -q "$tmp/snell.zip" >/dev/null 2>&1 \
        && unzip -o -q "$tmp/snell.zip" -d "$tmp" \
        && install -m 755 "$tmp/snell-server" "$SNELL_BIN" \
        || { rm -rf "$tmp"; red "安装 Snell 失败"; return 1; }
    rm -rf "$tmp"
}

apply_snell() {
    local listen="0.0.0.0:${SNELL_PORT}" i
    [ "${SNELL_IPV6:-false}" = "true" ] && listen="0.0.0.0:${SNELL_PORT},[::]:${SNELL_PORT}"
    getent group "$SNELL_USER" >/dev/null 2>&1 || groupadd --system "$SNELL_USER" 2>/dev/null || true
    if ! getent passwd "$SNELL_USER" >/dev/null 2>&1; then
        useradd --system --gid "$SNELL_USER" --no-create-home --shell /usr/sbin/nologin "$SNELL_USER" 2>/dev/null || true
        SNELL_USER_CREATED="1"
    fi
    cat > "$SNELL_CONF" <<EOF
[snell-server]
listen = ${listen}
psk = ${SNELL_PSK}
mode = ${SNELL_MODE}
dns-ip-preference = default
dns = ${SNELL_DNS}
EOF
    chmod 600 "$SNELL_CONF"
    getent passwd "$SNELL_USER" >/dev/null 2>&1 && chown "$SNELL_USER:$SNELL_USER" "$SNELL_CONF" 2>/dev/null || true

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
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable snell >/dev/null 2>&1 || true
    systemctl restart snell >/dev/null 2>&1 || true
    for i in $(seq 1 10); do
        systemctl is-active --quiet snell && return 0
        sleep 1
    done
    red "Snell 服务启动失败，请查看：journalctl -u snell -n 50"
    return 1
}

install_snell() {
    info "安装 Snell"
    ensure_snell_binary && apply_snell || return 1
    open_port "$SNELL_PORT"
    green "Snell 已就绪"
}

ensure_caddy_pkg() {
    if command -v caddy >/dev/null 2>&1; then CADDY_INSTALLED="1"; return 0; fi
    info "安装 Caddy"
    install -d -m 0755 /etc/apt/keyrings
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
        | gpg --dearmor -o "$CADDY_KEYRING" --yes >/dev/null 2>&1 || true
    printf 'deb [signed-by=%s] https://dl.cloudsmith.io/public/caddy/stable/debian/deb any-version main\n' "$CADDY_KEYRING" > "$CADDY_LIST"
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq caddy >/dev/null 2>&1 || { red "Caddy 安装失败"; return 1; }
    command -v caddy >/dev/null 2>&1 && CADDY_INSTALLED="1"
}

ensure_naive_binary() {
    if command -v caddy >/dev/null 2>&1; then
        case "$(caddy list-modules 2>/dev/null)" in *http.handlers.forward_proxy*) return 0 ;; esac
    fi
    local tmp
    tmp=$(mktemp -d)
    info "下载 NaiveProxy Caddy"
    curl -fL --retry 2 --connect-timeout 10 --max-time 120 -o "$tmp/caddy.tar.xz" "$CADDY_NAIVE_URL" \
        && tar -xf "$tmp/caddy.tar.xz" -C "$tmp" \
        && [ -f "$tmp/caddy-forwardproxy-naive/caddy" ] \
        && install -m 755 "$tmp/caddy-forwardproxy-naive/caddy" /usr/bin/caddy \
        || { rm -rf "$tmp"; red "安装 NaiveProxy Caddy 失败"; return 1; }
    rm -rf "$tmp"
}

apply_naive() {
    local hosts=":${NAIVE_PORT}" d i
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
        chown root:caddy "$CADDYFILE" 2>/dev/null || true; chmod 640 "$CADDYFILE"
    else
        chmod 644 "$CADDYFILE"
    fi

    mkdir -p "$WWW_DIR" /etc/caddy
    [ -f "$WWW_DIR/index.html" ] || cat > "$WWW_DIR/index.html" <<'EOF'
<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Welcome</title></head>
<body style="font-family:system-ui,sans-serif;max-width:720px;margin:10vh auto;padding:0 20px;line-height:1.7"><h1>Hello</h1></body>
</html>
EOF
    chmod 755 "$WWW_DIR"; chmod 644 "$WWW_DIR/index.html"
    ln -sfn "$CADDYFILE" "$CADDY_FILE"

    if ! caddy validate --config "$CADDYFILE" --adapter caddyfile >/dev/null 2>&1; then
        red "Caddyfile 校验失败："
        caddy validate --config "$CADDYFILE" --adapter caddyfile 2>&1 | sed 's/^/  /'
        return 1
    fi
    systemctl enable caddy >/dev/null 2>&1 || true
    systemctl restart caddy >/dev/null 2>&1 || true
    for i in $(seq 1 10); do
        systemctl is-active --quiet caddy && return 0
        sleep 1
    done
    yellow "Caddy 未进入运行状态，通常是域名解析未生效或证书申请失败（查看：journalctl -u caddy -n 50）"
    return 1
}

install_naive() {
    info "安装 NaiveProxy"
    ensure_caddy_pkg && ensure_naive_binary || return 1
    open_port 80
    open_port "$NAIVE_PORT"
    apply_naive || return 1
    green "NaiveProxy 已就绪"
}

# ── 客户端配置与分享链接 ──────────────────────────────────────────────────────

add_nodes_for_stack() {
    local ver="$1" ip="$2" ndom="$3" emit_fn="$4"
    [ -n "$ip" ] || return 0
    "$emit_fn" "my-mieru-$ver" mieru "$ip"
    "$emit_fn" "my-snell-$ver" snell "$ip"
    "$emit_fn" "my-naive-$ver" naive "$ndom"
}

mihomo_emit() {
    local tag="$1" proto="$2" host="$3"
    MIHOMO_NAMES+=("$tag")
    case "$proto" in
        mieru)
            cat <<EOF
  - name: "$tag"
    type: mieru
    server: "$(yaml_escape "$host")"
    port: $MIERU_PORT
    transport: TCP
    username: "$(yaml_escape "$MIERU_USER")"
    password: "$(yaml_escape "$MIERU_PASS")"
    multiplexing: MULTIPLEXING_LOW
EOF
            ;;
        snell)
            cat <<EOF
  - name: "$tag"
    type: snell
    server: "$(yaml_escape "$host")"
    port: $SNELL_PORT
    psk: "$(yaml_escape "$SNELL_PSK")"
    version: 6
    mode: $(yaml_escape "$SNELL_MODE")
    udp: true
EOF
            ;;
        naive)
            cat <<EOF
  - name: "$tag"
    type: naive
    server: "$(yaml_escape "$host")"
    port: $NAIVE_PORT
    username: "$(yaml_escape "$NAIVE_USER")"
    password: "$(yaml_escape "$NAIVE_PASS")"
    sni: "$(yaml_escape "$host")"
    udp: true
EOF
            ;;
    esac
}

build_mihomo() {
    local d
    declare -ga MIHOMO_NAMES=()
    {
        cat <<'EOF'
# mihomo / Clash Meta 配置 —— 由 my 生成
# 本文件包含 mieru、Snell、NaiveProxy 三种协议的节点
# 兼容性：客户端需支持 mieru / naive；不支持时请注释掉对应节点，否则整份 YAML 校验会失败。
# Snell 需客户端支持 version 6；NaiveProxy 默认校验证书（sni），仅自签证书才考虑 skip-cert-verify。
mixed-port: 7890
allow-lan: false
mode: rule
log-level: info
ipv6: true

dns:
  enable: true
  enhanced-mode: fake-ip
  nameserver:
    - https://dns.alidns.com/dns-query
    - https://doh.pub/dns-query
  fake-ip-filter:
    - "+.lan"
    - "+.local"

proxies:
EOF
        add_nodes_for_stack v4 "$SERVER_IP4" "$NAIVE_V4_DOMAIN" mihomo_emit
        add_nodes_for_stack v6 "$SERVER_IP6" "$NAIVE_V6_DOMAIN" mihomo_emit

        printf '\nproxy-groups:\n  - name: PROXY\n    type: select\n    proxies:\n'
        for d in ${MIHOMO_NAMES+"${MIHOMO_NAMES[@]}"}; do printf '      - "%s"\n' "$d"; done
        printf '      - DIRECT\n\nrules:\n  - GEOIP,LAN,DIRECT,no-resolve\n  - GEOSITE,cn,DIRECT\n  - GEOIP,CN,DIRECT\n  - MATCH,PROXY\n'
    } > "$YAML_FILE"
    chmod 600 "$YAML_FILE"
}

singbox_emit() {
    local tag="$1" proto="$2" host="$3"
    [ "$SB_MODE" = "mieru" ] && [ "$proto" != "mieru" ] && return 0
    [ "$SB_MODE" = "main" ] && [ "$proto" = "mieru" ] && return 0
    [ "$SB_FIRST" = "direct" ] && SB_FIRST="$tag"
    SB_TAGS+=("\"$tag\"")
    case "$proto" in
        mieru)
            SB_OUTS+=("$(cat <<EOF
    {
      "type": "mieru",
      "tag": "$tag",
      "server": "$(json_escape "$host")",
      "server_port": $MIERU_PORT,
      "transport": "TCP",
      "username": "$(json_escape "$MIERU_USER")",
      "password": "$(json_escape "$MIERU_PASS")",
      "multiplexing": "MULTIPLEXING_LOW"
    }
EOF
)")
            ;;
        snell)
            SB_OUTS+=("$(cat <<EOF
    {
      "type": "snell",
      "tag": "$tag",
      "server": "$(json_escape "$host")",
      "server_port": $SNELL_PORT,
      "psk": "$(json_escape "$SNELL_PSK")",
      "version": 6,
      "mode": "$(json_escape "$SNELL_MODE")"
    }
EOF
)")
            ;;
        naive)
            SB_OUTS+=("$(cat <<EOF
    {
      "type": "naive",
      "tag": "$tag",
      "server": "$(json_escape "$host")",
      "server_port": $NAIVE_PORT,
      "username": "$(json_escape "$NAIVE_USER")",
      "password": "$(json_escape "$NAIVE_PASS")",
      "tls": { "enabled": true, "server_name": "$(json_escape "$host")" }
    }
EOF
)")
            ;;
    esac
}

join_csv() { local IFS=,; printf '%s' "$*"; }

build_singbox() {
    SB_MODE="${1:-main}"
    SB_FIRST="direct"
    declare -ga SB_OUTS=() SB_TAGS=()
    local outfile="$SINGBOX_FILE"
    [ "$SB_MODE" = "mieru" ] && outfile="$MIERU_JSON_FILE"

    add_nodes_for_stack v4 "$SERVER_IP4" "$NAIVE_V4_DOMAIN" singbox_emit
    add_nodes_for_stack v6 "$SERVER_IP6" "$NAIVE_V6_DOMAIN" singbox_emit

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
      "outbounds": [$(join_csv ${SB_TAGS+"${SB_TAGS[@]}"})],
      "default": "$SB_FIRST"
    },
$(join_csv ${SB_OUTS+"${SB_OUTS[@]}"}),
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
    if command -v jq >/dev/null 2>&1 && jq . "$outfile" > "$outfile.tmp" 2>/dev/null; then
        chmod 600 "$outfile.tmp"; mv -f "$outfile.tmp" "$outfile"
    else
        rm -f "$outfile.tmp"
    fi
}

singbox_single_outbound_json() {
    local tag="$1" proto="$2" host="$3"
    case "$proto" in
        mieru)
            printf '{"type":"mieru","tag":"%s","server":"%s","server_port":%s,"transport":"TCP","username":"%s","password":"%s","multiplexing":"MULTIPLEXING_LOW"}' \
                "$(json_escape "$tag")" "$(json_escape "$host")" "$MIERU_PORT" "$(json_escape "$MIERU_USER")" "$(json_escape "$MIERU_PASS")"
            ;;
        snell)
            printf '{"type":"snell","tag":"%s","server":"%s","server_port":%s,"psk":"%s","version":6,"mode":"%s"}' \
                "$(json_escape "$tag")" "$(json_escape "$host")" "$SNELL_PORT" "$(json_escape "$SNELL_PSK")" "$(json_escape "$SNELL_MODE")"
            ;;
        naive)
            printf '{"type":"naive","tag":"%s","server":"%s","server_port":%s,"username":"%s","password":"%s","tls":{"enabled":true,"server_name":"%s"}}' \
                "$(json_escape "$tag")" "$(json_escape "$host")" "$NAIVE_PORT" "$(json_escape "$NAIVE_USER")" "$(json_escape "$NAIVE_PASS")" "$(json_escape "$host")"
            ;;
    esac
}

share_stack_lines() {
    local stack="$1" tag_s="$2" raw_ip="$3" bracket_host="$4" ndom="$5" mu mp sp sm nu np lbl
    mu=$(urlencode "$MIERU_USER"); mp=$(urlencode "$MIERU_PASS")
    sp=$(urlencode "$SNELL_PSK"); sm=$(urlencode "$SNELL_MODE")
    nu=$(urlencode "$NAIVE_USER"); np=$(urlencode "$NAIVE_PASS")
    lbl=$(urlencode "my-naive-$tag_s")

    echo "[mieru $stack] mierus://$mu:$mp@$bracket_host?profile=my-mieru-$tag_s&port=$MIERU_PORT&protocol=TCP&multiplexing=MULTIPLEXING_LOW#my-mieru-$tag_s"
    echo "[snell $stack] snell://$sp@$bracket_host:$SNELL_PORT?version=6&mode=$sm#my-snell-$tag_s"
    echo "[naive $stack] naive://$nu:$np@$ndom:$NAIVE_PORT?sni=$ndom#$lbl"
    echo "[naive $stack] naive+https://$nu:$np@$ndom:$NAIVE_PORT?sni=$ndom#$lbl"

    echo "[Throne JSON - mieru $stack] $(singbox_single_outbound_json "my-mieru-$tag_s" mieru "$raw_ip")"
    echo "[Throne JSON - snell $stack] $(singbox_single_outbound_json "my-snell-$tag_s" snell "$raw_ip")"
    echo "[Throne JSON - naive $stack] $(singbox_single_outbound_json "my-naive-$tag_s" naive "$ndom")"
}

build_share() {
    {
        echo "# my 分享链接与 Throne 可用 sing-box 出站 JSON"
        echo "# 说明：标准链接可直接导入支持的客户端；Throne 若无法识别部分协议链接，可直接复制 [Throne JSON ...] 后的单行 JSON 导入"
        echo
        [ -n "$SERVER_IP4" ] && share_stack_lines "IPv4" "v4" "$SERVER_IP4" "$SERVER_IP4" "$NAIVE_V4_DOMAIN"
        [ -n "$SERVER_IP6" ] && share_stack_lines "IPv6" "v6" "$SERVER_IP6" "[$SERVER_IP6]" "$NAIVE_V6_DOMAIN"
    } > "$SHARE_FILE"
    chmod 600 "$SHARE_FILE"
}

generate_client_files() {
    load_state || return 1
    build_mihomo
    build_singbox main
    build_singbox mieru
    build_share
}

show_info() {
    local f missing="" c
    for f in "$SHARE_FILE" "$YAML_FILE" "$SINGBOX_FILE" "$MIERU_JSON_FILE"; do
        [ -f "$f" ] || missing="$missing $f"
    done
    if [ -n "$missing" ]; then
        yellow "检测到以下配置文件缺失：$missing"
        c=$(read_tty "是否现在生成？[Y/n]: ")
        case "$c" in
            n|N|no|NO) yellow "已跳过生成，仅显示现有信息" ;;
            *) generate_client_files || { red "生成失败，请检查 state.env 或重新安装"; return 1; } ;;
        esac
    fi
    echo
    green "==================== 分享链接 ===================="
    [ -f "$SHARE_FILE" ] && cat "$SHARE_FILE" || yellow "  暂无 $SHARE_FILE"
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

# ── 系统优化、安装、更新、修改、卸载 ──────────────────────────────────────────

enable_bbr() {
    if modprobe tcp_bbr 2>/dev/null || grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
        printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' > "$BBR_FILE"
        sysctl -p "$BBR_FILE" >/dev/null 2>&1 || true
    fi
}

sync_time() {
    command -v timedatectl >/dev/null 2>&1 || return 0
    timedatectl set-ntp true >/dev/null 2>&1 || true
    sleep 1
    [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = yes ] || \
        yellow "服务器时间未同步，mieru 等协议可能连不上"
}

install_command() {
    local src="${BASH_SOURCE[0]:-$0}" real
    real=$(readlink -f "$src" 2>/dev/null || printf '%s' "$src")
    if [ "$real" != "$CMD_PATH" ]; then
        install -m 755 "$real" "$CMD_PATH" 2>/dev/null || install -m 755 "$src" "$CMD_PATH" 2>/dev/null || return 1
    else
        chmod 755 "$CMD_PATH" 2>/dev/null || true
    fi
    hash -r 2>/dev/null || true
}

install_all() {
    INSTALL_DONE=0
    local failed=()
    install_mieru || failed+=("mieru")
    install_snell || failed+=("Snell")
    install_naive || failed+=("NaiveProxy")
    if [ "${#failed[@]}" -eq 0 ]; then
        enable_bbr
        sync_time
        INSTALL_DONE=1
        save_state
        generate_client_files
        install_command || yellow "创建 my 命令失败"
        green "全部安装完成"
        show_info
        return 0
    fi
    save_state
    red "安装失败：${failed[*]}"
    red "请查看上方错误信息，修复后重新运行 my 可重试"
    return 1
}

first_install() {
    prepare_system
    check_conflicts
    need_tty
    detect_ips
    echo
    USED_PORTS=""
    prompt_mieru; prompt_snell; prompt_naive
    CADDY_INSTALLED="0"; SNELL_USER_CREATED="0"; FW_TYPE="none"; INSTALL_DONE="0"
    save_state
    install_command >/dev/null 2>&1 || true
    install_all
}

update_script() {
    info "检查脚本更新"
    local tmp newver
    tmp=$(mktemp) || return 1
    curl -fsSL --retry 2 --connect-timeout 10 --max-time 60 "$UPDATE_URL" -o "$tmp" 2>/dev/null \
        || { rm -f "$tmp"; red "下载新版本失败"; return 1; }
    bash -n "$tmp" 2>/dev/null || { rm -f "$tmp"; red "新版本语法检查失败"; return 1; }
    newver=$(grep -m1 '^MY_VERSION=' "$tmp" | cut -d'"' -f2)
    if [ "$newver" = "$MY_VERSION" ]; then
        rm -f "$tmp"; green "当前已是最新版本（$MY_VERSION）"; return 0
    fi
    cp -f "$tmp" "$CMD_PATH.new" && chmod 755 "$CMD_PATH.new" && mv -f "$CMD_PATH.new" "$CMD_PATH" \
        || { rm -f "$tmp" "$CMD_PATH.new"; red "写入 $CMD_PATH 失败"; return 1; }
    rm -f "$tmp"
    green "已更新到 ${newver:-新版本}，请重新运行 my"
}

modify_component() {
    local target="$1"
    local old_var="${target}_PORT"
    local old="${!old_var:-}"
    USED_PORTS=""
    case "$target" in
        MIERU)
            prompt_mieru
            apply_mieru || return 1
            [ "$old" != "$MIERU_PORT" ] && close_port "$old"
            open_port "$MIERU_PORT"
            ;;
        SNELL)
            prompt_snell
            apply_snell || return 1
            [ "$old" != "$SNELL_PORT" ] && close_port "$old"
            open_port "$SNELL_PORT"
            ;;
        NAIVE)
            prompt_naive
            open_port 80
            [ "$old" != "$NAIVE_PORT" ] && open_port "$NAIVE_PORT"
            if ! apply_naive; then
                [ "$old" != "$NAIVE_PORT" ] && { close_port "$NAIVE_PORT"; open_port "$old"; }
                return 1
            fi
            [ "$old" != "$NAIVE_PORT" ] && close_port "$old"
            ;;
    esac
    save_state
    generate_client_files
    green "配置已更新"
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
            1) modify_component MIERU; pause ;;
            2) modify_component SNELL; pause ;;
            3) modify_component NAIVE; pause ;;
            0|"") return ;;
            *) red "请输入 0-3" ;;
        esac
    done
}

purge_self() {
    local p self
    self=$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]:-$0}")
    for p in "$self" "$CMD_PATH" "$PWD/my.sh" "${HOME:-/root}/my.sh" /root/my.sh /tmp/my.sh; do
        [ -n "$p" ] || continue
        case "$p" in /bin/bash|/usr/bin/bash|/bin/sh|/usr/bin/sh|/dev/*|/proc/*) continue ;; esac
        rm -f "$p" "$p.backup" "$p.new" 2>/dev/null || true
    done
}

uninstall_all() {
    load_state 2>/dev/null || true
    echo
    yellow "将卸载 my 安装的全部服务、配置、防火墙端口及脚本自身。"
    local c
    c=$(read_tty "确认卸载？输入 y 确认 [y/N]: ")
    case "$c" in y|Y|yes|YES) ;; *) yellow "已取消"; return 0 ;; esac

    info "停止服务与关闭端口"
    systemctl stop snell caddy >/dev/null 2>&1 || true
    systemctl disable snell caddy >/dev/null 2>&1 || true
    if command -v mita >/dev/null 2>&1; then
        mita stop >/dev/null 2>&1 || true
        systemctl stop mita >/dev/null 2>&1 || true
        systemctl disable mita >/dev/null 2>&1 || true
    fi
    close_port "${MIERU_PORT:-}"
    close_port "${SNELL_PORT:-}"
    close_port "${NAIVE_PORT:-}"
    [ -f "$APP_DIR/.port80" ] && close_port 80

    info "卸载软件包与清理文件"
    dpkg -P mita mieru >/dev/null 2>&1 || apt-get purge -y mita mieru >/dev/null 2>&1 || true
    [ "${CADDY_INSTALLED:-0}" = "1" ] && dpkg -s caddy >/dev/null 2>&1 && { apt-get purge -y caddy >/dev/null 2>&1 || true; }
    rm -f "$CADDY_LIST" "$CADDY_KEYRING" /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    systemctl daemon-reload >/dev/null 2>&1 || true
    rm -f "$SNELL_UNIT" /etc/systemd/system/multi-user.target.wants/snell.service "$SNELL_BIN" "$CADDY_FILE" "$BBR_FILE"
    rm -rf "$APP_DIR" /etc/caddy /var/lib/caddy /var/lib/mita /var/log/mita
    systemctl reset-failed snell caddy mita >/dev/null 2>&1 || true

    if [ "${SNELL_USER_CREATED:-0}" = "1" ] && getent passwd "$SNELL_USER" >/dev/null 2>&1; then
        pkill -u "$SNELL_USER" 2>/dev/null || true
        userdel "$SNELL_USER" >/dev/null 2>&1 || true
        groupdel "$SNELL_USER" >/dev/null 2>&1 || true
    fi
    if [ "${CADDY_INSTALLED:-0}" = "1" ]; then
        userdel caddy >/dev/null 2>&1 || true
        groupdel caddy >/dev/null 2>&1 || true
    fi

    purge_self
    green "卸载完成"
    exit 0
}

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

main() {
    check_env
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
