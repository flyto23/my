#!/usr/bin/env bash
# my —— mieru + Snell v6 + NaiveProxy 三合一自建代理脚本（Debian / Ubuntu x86_64 + systemd）

set -uo pipefail

MY_VERSION="1.2.6"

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

# 直接写控制终端：避免提示被 $(...) 捕获后在屏幕上看不到
tty_print() {
    printf '%s\n' "$*" >/dev/tty 2>/dev/null || printf '%s\n' "$*" >&2
}

# 校验失败的红色提示：这些函数都在 $(...) 里被调用，用 red 会被静默吞掉
tty_red() {
    local msg="${RED}$*${RESET}"
    printf '%b\n' "$msg" >/dev/tty 2>/dev/null || printf '%b\n' "$msg" >&2
}

ask() {
    local input def="${2:-}"
    input=$(read_tty "$1${def:+ [$def]}: ")
    # 直接回车时把真正生效的默认值回显，否则终端上只有一个空行，看起来像没采用默认值
    if [ -z "$input" ] && [ -n "$def" ]; then
        tty_print "  → 已采用默认值：$def"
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
        head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c1-"$n"
    fi
}

gen_psk() {
    local s
    s=$(rand_str 24)
    [ "${#s}" -ge 12 ] && printf '%s' "$s" || printf 'my%s' "$(rand_str 22)"
}

# 统一转义：JSON / YAML / Caddyfile 通用（用户名和密码已限制为不含换行）
esc() {
    local s="$1"
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"; s="${s//$'\r'/\\r}"; s="${s//$'\t'/\\t}"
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
    for i in $(seq 1 50); do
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
            tty_red "  端口必须是 1-65535 之间的数字"
        elif [ "$p" = "80" ]; then
            tty_red "  80 端口不可用，请换一个"
        elif port_taken "$p" "$allow"; then
            tty_red "  端口 $p 已被占用，请换一个"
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
        tty_red "  用户名仅支持字母、数字、_ . @ -（1-64 位）"
    done
}

ask_pass() {
    local v
    while true; do
        v=$(ask "$1" "$2")
        if [ "${#v}" -ge 6 ] && [ "${#v}" -le 128 ] && [[ "$v" != *$'\n'* && "$v" != *$'\r'* ]]; then
            printf '%s' "$v"; return
        fi
        tty_red "  密码需为 6-128 位且不能包含换行"
    done
}

ask_psk() {
    local v
    while true; do
        v=$(ask "$1" "$2")
        if [ "${#v}" -ge 12 ] && [ "${#v}" -le 255 ] && [[ "$v" =~ ^[A-Za-z0-9._~+/=@%^\&\*!\?-]+$ ]]; then
            printf '%s' "$v"; return
        fi
        tty_red "  PSK 需为 12-255 位，仅支持字母、数字和 . _ ~ + / = @ % ^ & * ! ? -"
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
        tty_red "  请输入有效域名，例如 example.com"
    done
}

ask_dns() {
    local v
    while true; do
        v=$(ask "$1" "$2")
        if [[ "$v" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ && "$v" != *" "* ]] || [[ "$v" == *:*:* ]]; then
            printf '%s' "$v"; return
        fi
        tty_red "  请输入有效的 DNS IP，例如 1.1.1.1 或 2606:4700:4700::1111"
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
    for u in https://api.ipify.org https://ifconfig.me https://ipv4.icanhazip.com; do
        ip=$(curl -4 -fsS --max-time 3 "$u" 2>/dev/null | tr -d '[:space:]') || true
        [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { printf '%s' "$ip"; return; }
    done
}

public_ipv6() {
    local ip u
    for u in https://api6.ipify.org https://ipv6.icanhazip.com https://ifconfig.co; do
        ip=$(curl -6 -fsS --max-time 3 "$u" 2>/dev/null | tr -d '[:space:]') || true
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
    json=$(curl -fsSL --max-time 8 https://api.github.com/repos/enfein/mieru/releases/latest 2>/dev/null) || true
    v=$(printf '%s\n' "$json" | sed -n 's/.*"tag_name":[[:space:]]*"v\{0,1\}\([0-9][0-9.]*\)".*/\1/p' | sed -n '1p')
    [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && printf '%s' "$v" || printf '%s' "$MIERU_FALLBACK"
}

latest_snell_version() {
    local v
    v=$(curl -sL --max-time 10 "https://kb.nssurge.com/surge-knowledge-base/release-notes/snell" 2>/dev/null \
        | grep -oE "snell-server-v6\.[0-9]+\.[0-9]+[a-zA-Z0-9]*" \
        | sed 's/^snell-server-//' \
        | grep -viE 'rc|beta|alpha' \
        | sort -uV | tail -n 1) || true
    printf '%s' "${v:-$SNELL_FALLBACK}"
}

# ── 防火墙与状态 ──────────────────────────────────────────────────────────────

open_port() {
    local p="$1"
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
        ufw allow "$p/tcp" >/dev/null 2>&1 || true
    elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        firewall-cmd --permanent --add-port="$p/tcp" >/dev/null 2>&1 || true
        firewall-cmd --reload >/dev/null 2>&1 || true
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
    NAIVE_DOMAIN NAIVE_PORT NAIVE_USER NAIVE_PASS
    CADDY_INSTALLED SNELL_USER_CREATED
)

init_defaults() {
    INSTALL_DONE="${INSTALL_DONE:-0}"
    SNELL_MODE="${SNELL_MODE:-default}"
    SNELL_DNS="${SNELL_DNS:-1.1.1.1}"
    SNELL_IPV6="${SNELL_IPV6:-false}"
    NAIVE_PORT="${NAIVE_PORT:-443}"
    CADDY_INSTALLED="${CADDY_INSTALLED:-0}"
    SNELL_USER_CREATED="${SNELL_USER_CREATED:-0}"
}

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
    # state.env 里也存了 MY_VERSION，不能让它覆盖当前脚本版本
    local saved_ver="$MY_VERSION"
    # shellcheck disable=SC1090
    . "$STATE_FILE"
    MY_VERSION="$saved_ver"
    init_defaults
}

# ── 安装准备与交互 ────────────────────────────────────────────────────────────

# 装包：先直接装，失败才 update 重试，省掉一次多余的 apt-get update
apt_install() {
    export DEBIAN_FRONTEND=noninteractive
    apt-get install -y -qq --no-install-recommends "$@" >/dev/null 2>&1 && return 0
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq --no-install-recommends "$@" >/dev/null 2>&1
}

# 开局只补马上要用的命令；unzip、gnupg 等到真正用到的那一步再装，缩短启动等待
apt_ensure_pkgs() {
    local miss=()
    command -v curl >/dev/null 2>&1 || miss+=(curl)
    command -v ss >/dev/null 2>&1 || miss+=(iproute2)
    [ -e /etc/ssl/certs/ca-certificates.crt ] || miss+=(ca-certificates)
    [ "${#miss[@]}" -eq 0 ] && return 0
    info "安装缺失依赖（${miss[*]}），请稍候…"
    apt_install "${miss[@]}"
    command -v curl >/dev/null 2>&1 || die "curl 不可用，请检查网络"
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
    local cur="${1:-default}" def="default" c
    case "$cur" in unshaped) def="unshaped" ;; unsafe-raw) def="unsafe-raw" ;; esac
    # 本函数在 $(...) 里被调用，echo 会被命令替换吞掉，必须写终端
    tty_print "  加密模式：1) default  2) unshaped  3) unsafe-raw"
    while true; do
        c=$(ask "  选择" "$def")
        case "$c" in
            1|default) printf 'default'; return ;;
            2|unshaped) printf 'unshaped'; return ;;
            3|unsafe-raw) printf 'unsafe-raw'; return ;;
            *) tty_red "  请输入 1-3" ;;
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
    echo "  域名需已解析到本机（Cloudflare 用「仅限 DNS / 灰云」），证书只签这一个域名"
    NAIVE_DOMAIN=$(ask_domain "  域名" "${NAIVE_DOMAIN:-}")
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
    # 关键：mieru_*.deb 是客户端（只提供 mieru 命令），mita_*.deb 才是服务端。
    # 先试 mieru_*.deb 会“下载/安装都成功”，但没有 mita 命令，整步静默失败。
    local latest file="" url tmp v
    tmp=$(mktemp -d) || { red "创建临时目录失败"; return 1; }
    latest=$(latest_mieru_version)
    for v in "$latest" "$MIERU_FALLBACK"; do
        [ -n "$v" ] || continue
        file="mita_${v}_amd64.deb"
        url="https://github.com/enfein/mieru/releases/download/v${v}/${file}"
        if curl -fsSL --retry 2 --connect-timeout 8 --max-time 90 -o "$tmp/$file" "$url"; then
            info "下载 mita v$v"
            break
        fi
        file=""
    done
    if [ -z "$file" ]; then
        rm -rf "$tmp"
        red "下载 mita 服务端安装包失败（已尝试：${latest:-未知} / $MIERU_FALLBACK）"
        return 1
    fi
    if curl -fsSL --retry 2 --connect-timeout 8 --max-time 30 -o "$tmp/$file.sha256.txt" "${url}.sha256.txt" 2>/dev/null; then
        if command -v sha256sum >/dev/null 2>&1; then
            ( cd "$tmp" && sha256sum -c "$file.sha256.txt" >/dev/null 2>&1 ) \
                || { rm -rf "$tmp"; red "mita 安装包校验失败：$file"; return 1; }
        fi
    fi
    if ! dpkg -i "$tmp/$file" >/dev/null 2>&1; then
        apt-get -f install -y -qq >/dev/null 2>&1 || true
        if ! dpkg -i "$tmp/$file" >/dev/null 2>&1; then
            rm -rf "$tmp"
            red "mita 安装失败：$file（手动执行 dpkg -i 可看详细原因）"
            return 1
        fi
    fi
    rm -rf "$tmp"
    if ! command -v mita >/dev/null 2>&1; then
        red "mita 包已安装但找不到 mita 命令（可用 dpkg -L mita 查看文件位置）"
        return 1
    fi
}

apply_mieru() {
    local cfg i st
    command -v mita >/dev/null 2>&1 || { red "未找到 mita 命令，mieru 服务端没有装好"; return 1; }
    cfg=$(mktemp) || { red "创建临时文件失败"; return 1; }
    cat > "$cfg" <<EOF
{
  "portBindings": [ { "port": $MIERU_PORT, "protocol": "TCP" } ],
  "users": [ { "name": "$(esc "$MIERU_USER")", "password": "$(esc "$MIERU_PASS")" } ],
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
    for i in $(seq 1 12); do
        st=$(mita status 2>/dev/null)
        case "$st" in *RUNNING*) return 0 ;; esac
        sleep 1
    done
    red "mita 未能启动（当前状态：${st:-未知}），请查看：journalctl -u mita -n 50"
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
    command -v unzip >/dev/null 2>&1 || { info "安装 unzip"; apt_install unzip || { red "unzip 安装失败"; return 1; }; }
    ver=$(latest_snell_version)
    url="https://dl.nssurge.com/snell/snell-server-${ver}-linux-amd64.zip"
    info "下载 Snell $ver"
    tmp=$(mktemp -d)
    curl -fL --retry 2 --connect-timeout 8 --max-time 90 -o "$tmp/snell.zip" "$url" \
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
    for i in $(seq 1 8); do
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
    # 系统里已有 caddy 就直接用：不接管，卸载时也不动它（只有本脚本装的才记 CADDY_INSTALLED=1）
    command -v caddy >/dev/null 2>&1 && return 0
    info "安装 Caddy"
    # 先用发行版源：不用 gnupg、不用额外 apt update，最快
    if apt_install caddy && command -v caddy >/dev/null 2>&1; then
        CADDY_INSTALLED="1"
        return 0
    fi
    # 发行版源里没有 caddy 时，才加官方 apt 源
    command -v gpg >/dev/null 2>&1 || { info "安装 gnupg"; apt_install gnupg || { red "gnupg 安装失败"; return 1; }; }
    info "添加 Caddy 官方 apt 源"
    install -d -m 0755 /etc/apt/keyrings
    curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' \
        | gpg --dearmor -o "$CADDY_KEYRING" --yes >/dev/null 2>&1 || true
    printf 'deb [signed-by=%s] https://dl.cloudsmith.io/public/caddy/stable/debian/deb any-version main\n' "$CADDY_KEYRING" > "$CADDY_LIST"
    apt_install caddy && command -v caddy >/dev/null 2>&1 || { red "Caddy 安装失败"; return 1; }
    CADDY_INSTALLED="1"
}

ensure_naive_binary() {
    if command -v caddy >/dev/null 2>&1; then
        case "$(caddy list-modules 2>/dev/null)" in *http.handlers.forward_proxy*) return 0 ;; esac
    fi
    local tmp
    tmp=$(mktemp -d)
    info "下载 NaiveProxy Caddy"
    curl -fL --retry 2 --connect-timeout 8 --max-time 90 -o "$tmp/caddy.tar.xz" "$CADDY_NAIVE_URL" \
        && tar -xf "$tmp/caddy.tar.xz" -C "$tmp" \
        && [ -f "$tmp/caddy-forwardproxy-naive/caddy" ] \
        && install -m 755 "$tmp/caddy-forwardproxy-naive/caddy" /usr/bin/caddy \
        || { rm -rf "$tmp"; red "安装 NaiveProxy Caddy 失败"; return 1; }
    rm -rf "$tmp"
    # 装完再确认一次：发行版的 caddy 没有 forward_proxy，装错了一定要立刻报出来
    case "$(caddy list-modules 2>/dev/null)" in
        *http.handlers.forward_proxy*) return 0 ;;
    esac
    red "当前 caddy 里没有 forward_proxy 模块，naive 无法工作（/usr/bin/caddy 是否被覆盖失败？）"
    return 1
}

# 本机自测：Caddy 在听且证书有效，客户端才可能连上。
# 证书没签下来时这里直接暴露，不再出现“脚本说已就绪、客户端却连不上”。
naive_selftest() {
    local i
    [ -n "${NAIVE_DOMAIN:-}" ] || return 0
    for i in 1 2 3 4 5 6; do
        curl -sS -o /dev/null --connect-timeout 3 --max-time 8 \
            --resolve "${NAIVE_DOMAIN}:${NAIVE_PORT}:127.0.0.1" \
            "https://${NAIVE_DOMAIN}:${NAIVE_PORT}/" >/dev/null 2>&1 && return 0
        sleep 3
    done
    return 1
}

apply_naive() {
    local hosts=":${NAIVE_PORT}" i
    # 只给这一个域名签证书；V6 节点用地址直连、SNI 复用这张证书
    [ -n "${NAIVE_DOMAIN:-}" ] && hosts="$hosts, ${NAIVE_DOMAIN}:${NAIVE_PORT}"
    cat > "$CADDYFILE" <<EOF
{
  order forward_proxy first
}

$hosts {
  forward_proxy {
    basic_auth "$(esc "$NAIVE_USER")" "$(esc "$NAIVE_PASS")"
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
        systemctl is-active --quiet caddy && break
        sleep 1
    done
    if ! systemctl is-active --quiet caddy; then
        red "Caddy 未能启动，请查看：journalctl -u caddy -n 50"
        return 1
    fi
    # 进程在跑还不够：证书没签下来时客户端一样连不上
    if naive_selftest; then
        NAIVE_TLS_OK=1
        return 0
    fi
    NAIVE_TLS_OK=0
    red "  证书未生效：https://${NAIVE_DOMAIN}:${NAIVE_PORT} 本机自测失败，客户端会连不上"
    local ra
    ra=$(journalctl -u caddy -n 200 --no-pager 2>/dev/null | grep -o 'retry after [0-9-]* [0-9:]* UTC' | tail -n1)
    if [ -n "$ra" ]; then
        red "  Let's Encrypt 限流（同一域名 7 天内最多 5 张证书）：$ra 之后才能再签这张"
        red "  想立刻用：换一个新子域名（新域名不在限流范围），重跑一次 3 → 3 即可"
    else
        red "  常见原因：80/443 不通（Let's Encrypt 无法验证）/ 域名没解析到本机 / 签发次数超限"
    fi
    red "  排查：journalctl -u caddy -n 50 | grep -iE 'acme|certificate|error'"
    return 0
}

install_naive() {
    info "安装 NaiveProxy"
    ensure_caddy_pkg && ensure_naive_binary || return 1
    open_port 80
    open_port "$NAIVE_PORT"
    NAIVE_TLS_OK=1
    apply_naive || return 1
    if [ "$NAIVE_TLS_OK" = "1" ]; then
        green "NaiveProxy 已就绪"
    else
        yellow "NaiveProxy 配置已写入，但证书尚未生效，客户端暂时连不上（见上方红字）"
    fi
}

# ── 客户端配置与分享链接 ──────────────────────────────────────────────────────

# 决定 naive 每个栈的“连接地址 + SNI”。
# v4 用域名；v6 用 IPv6 字面地址直连、SNI 用同一个域名：
#   只有一个域名/一张证书，证书签下来了两种连法就都能过 TLS 校验。
build_naive_targets() {
    NAIVE_V4_HOST="${NAIVE_DOMAIN:-}"
    NAIVE_V4_SNI="$NAIVE_V4_HOST"
    NAIVE_V6_HOST="${SERVER_IP6:-}"
    NAIVE_V6_SNI="${NAIVE_DOMAIN:-}"
    [ -n "$NAIVE_V6_HOST" ] || return 0
    info "V6 节点：[$NAIVE_V6_HOST]:$NAIVE_PORT 地址直连，SNI=$NAIVE_V6_SNI（复用该域名的证书）"
}

add_nodes_for_stack() {
    local ver="$1" ip="$2" emit_fn="$3" nhost="$4" nsni="$5"
    [ -n "$ip" ] || return 0
    "$emit_fn" "my-mieru-$ver" mieru "$ip"
    "$emit_fn" "my-snell-$ver" snell "$ip"
    "$emit_fn" "my-naive-$ver" naive "$nhost" "$nsni"
}

mihomo_emit() {
    local tag="$1" proto="$2" host="$3" sni="${4:-$3}"
    MIHOMO_NAMES+=("$tag")
    case "$proto" in
        mieru)
            cat <<EOF
  - name: "$tag"
    type: mieru
    server: "$(esc "$host")"
    port: $MIERU_PORT
    transport: TCP
    username: "$(esc "$MIERU_USER")"
    password: "$(esc "$MIERU_PASS")"
    multiplexing: MULTIPLEXING_LOW
EOF
            ;;
        snell)
            cat <<EOF
  - name: "$tag"
    type: snell
    server: "$(esc "$host")"
    port: $SNELL_PORT
    psk: "$(esc "$SNELL_PSK")"
    version: 6
    mode: $(esc "$SNELL_MODE")
    udp: true
EOF
            ;;
        naive)
            cat <<EOF
  - name: "$tag"
    type: naive
    server: "$(esc "$host")"
    port: $NAIVE_PORT
    username: "$(esc "$NAIVE_USER")"
    password: "$(esc "$NAIVE_PASS")"
    sni: "$(esc "$sni")"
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
        add_nodes_for_stack v4 "$SERVER_IP4" mihomo_emit "$NAIVE_V4_HOST" "$NAIVE_V4_SNI"
        add_nodes_for_stack v6 "$SERVER_IP6" mihomo_emit "$NAIVE_V6_HOST" "$NAIVE_V6_SNI"

        printf '\nproxy-groups:\n  - name: PROXY\n    type: select\n    proxies:\n'
        for d in ${MIHOMO_NAMES+"${MIHOMO_NAMES[@]}"}; do printf '      - "%s"\n' "$d"; done
        printf '      - DIRECT\n\nrules:\n  - GEOIP,LAN,DIRECT,no-resolve\n  - GEOSITE,cn,DIRECT\n  - GEOIP,CN,DIRECT\n  - MATCH,PROXY\n'
    } > "$YAML_FILE"
    chmod 600 "$YAML_FILE"
}

singbox_emit() {
    local tag="$1" proto="$2" host="$3" sni="${4:-$3}"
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
      "server": "$(esc "$host")",
      "server_port": $MIERU_PORT,
      "transport": "TCP",
      "username": "$(esc "$MIERU_USER")",
      "password": "$(esc "$MIERU_PASS")",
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
      "server": "$(esc "$host")",
      "server_port": $SNELL_PORT,
      "psk": "$(esc "$SNELL_PSK")",
      "version": 6,
      "mode": "$(esc "$SNELL_MODE")"
    }
EOF
)")
            ;;
        naive)
            SB_OUTS+=("$(cat <<EOF
    {
      "type": "naive",
      "tag": "$tag",
      "server": "$(esc "$host")",
      "server_port": $NAIVE_PORT,
      "username": "$(esc "$NAIVE_USER")",
      "password": "$(esc "$NAIVE_PASS")",
      "tls": { "enabled": true, "server_name": "$(esc "$sni")" }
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

    add_nodes_for_stack v4 "$SERVER_IP4" singbox_emit "$NAIVE_V4_HOST" "$NAIVE_V4_SNI"
    add_nodes_for_stack v6 "$SERVER_IP6" singbox_emit "$NAIVE_V6_HOST" "$NAIVE_V6_SNI"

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
}

share_stack_block() {
    local stack="$1" tag_s="$2" bracket_host="$3" nhost="$4" nsni="$5" mu mp sp sm nu np lbl nb
    mu=$(urlencode "$MIERU_USER"); mp=$(urlencode "$MIERU_PASS")
    sp=$(urlencode "$SNELL_PSK"); sm=$(urlencode "$SNELL_MODE")
    nu=$(urlencode "$NAIVE_USER"); np=$(urlencode "$NAIVE_PASS")
    lbl=$(urlencode "my-naive-$tag_s")
    case "$nhost" in *:*) nb="[$nhost]" ;; *) nb="$nhost" ;; esac   # IPv6 字面地址在链接里必须加方括号

    echo "# $stack"
    echo "mierus://$mu:$mp@$bracket_host?profile=my-mieru-$tag_s&port=$MIERU_PORT&protocol=TCP&multiplexing=MULTIPLEXING_LOW#my-mieru-$tag_s"
    echo "snell://$sp@$bracket_host:$SNELL_PORT?version=6&mode=$sm#my-snell-$tag_s"
    # naive 的分享链接必须是 naive+https://（Throne / NekoBox / Hiddify 只认这个 scheme，
    # 写成 naive:// 会被判为“不支持的链接类型”直接跳过，所以这里不能再用 naive://）
    echo "naive+https://$nu:$np@$nb:$NAIVE_PORT?sni=$nsni#$lbl"
}

build_share() {
    {
        [ -n "$SERVER_IP4" ] && share_stack_block "V4" "v4" "$SERVER_IP4" "$NAIVE_V4_HOST" "$NAIVE_V4_SNI"
        [ -n "$SERVER_IP6" ] && share_stack_block "V6" "v6" "[$SERVER_IP6]" "$NAIVE_V6_HOST" "$NAIVE_V6_SNI"
    } > "$SHARE_FILE"
    chmod 600 "$SHARE_FILE"
}

generate_client_files() {
    load_state || return 1
    build_naive_targets
    build_mihomo
    build_singbox main
    build_singbox mieru
    build_share
}

show_info() {
    if [ ! -f "$SHARE_FILE" ]; then
        yellow "尚未生成客户端配置，请选择 4 重新生成"
        return 1
    fi
    echo
    cat "$SHARE_FILE"
    echo
    green "==================== 配置文件存放位置 ===================="
    echo "  mihomo（三协议）          : $YAML_FILE"
    echo "  sing-box（Snell + Naive） : $SINGBOX_FILE"
    echo "  支持 mieru 的 sing-box    : $MIERU_JSON_FILE"
    echo "  分享链接汇总              : $SHARE_FILE"
    echo "  服务端配置目录            : $APP_DIR"
    green "=========================================================="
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
        generate_client_files || yellow "客户端配置生成失败，可稍后用菜单 4 重试"
        install_command || yellow "创建 my 命令失败"
        green "全部安装完成"
        show_info
        return 0
    fi
    save_state
    red "安装失败：${failed[*]}"
    red "请查看上方红字说明，修复后重新运行 my 可重试"
    return 1
}

first_install() {
    init_defaults
    apt_ensure_pkgs
    check_conflicts
    need_tty
    detect_ips
    echo
    USED_PORTS=""
    prompt_mieru; prompt_snell; prompt_naive
    CADDY_INSTALLED="0"; SNELL_USER_CREATED="0"; INSTALL_DONE="0"
    save_state
    install_command >/dev/null 2>&1 || true
    install_all
}

update_script() {
    info "检查脚本更新"
    local tmp newver
    tmp=$(mktemp) || return 1
    curl -fsSL --retry 2 --connect-timeout 8 --max-time 60 "$UPDATE_URL" -o "$tmp" 2>/dev/null \
        || { rm -f "$tmp"; red "下载新版本失败"; return 1; }
    bash -n "$tmp" 2>/dev/null || { rm -f "$tmp"; red "新版本语法检查失败"; return 1; }
    newver=$(grep -m1 '^MY_VERSION=' "$tmp" | cut -d'"' -f2)
    # 远端版本不高于本地时不覆盖，避免把本地修补版本“更新”成更旧的版本
    if [ -z "$newver" ] || [ "$(printf '%s\n%s\n' "$MY_VERSION" "$newver" | sort -V | tail -n1)" = "$MY_VERSION" ]; then
        rm -f "$tmp"; green "当前版本（$MY_VERSION）已不低于远端（${newver:-未知}），无需更新"; return 0
    fi
    cp -f "$tmp" "$CMD_PATH.new" && chmod 755 "$CMD_PATH.new" && mv -f "$CMD_PATH.new" "$CMD_PATH" \
        || { rm -f "$tmp" "$CMD_PATH.new"; red "写入 $CMD_PATH 失败"; return 1; }
    rm -f "$tmp"
    green "已更新到 ${newver:-新版本}，请重新运行 my"
}

modify_component() {
    local target="$1" old_var="${target}_PORT" old="${!old_var:-}"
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


# ── 卸载 ─────────────────────────────────────────────────────────────────────

stop_service() {
    systemctl stop "$1" >/dev/null 2>&1 || true
    systemctl disable "$1" >/dev/null 2>&1 || true
    systemctl reset-failed "$1" >/dev/null 2>&1 || true
}

purge_pkgs() {
    local p list=() left=()
    for p in "$@"; do
        dpkg -s "$p" >/dev/null 2>&1 && list+=("$p")
    done
    [ "${#list[@]}" -eq 0 ] && return 0
    apt-get purge -y "${list[@]}" >/dev/null 2>&1 || true
    # 还登记着就逐包硬删一次（忽略依赖与脚本报错），删完再核对
    for p in "${list[@]}"; do
        if dpkg -s "$p" >/dev/null 2>&1; then
            dpkg -P --force-all "$p" >/dev/null 2>&1 || true
        fi
        dpkg -s "$p" >/dev/null 2>&1 && left+=("$p")
    done
    if [ "${#left[@]}" -gt 0 ]; then
        red "  软件包没卸掉：${left[*]}（可手动执行 apt-get purge -y ${left[*]}）"
        return 1
    fi
}

remove_self() {
    local self p
    self=$(readlink -f "${BASH_SOURCE[0]:-$0}" 2>/dev/null || printf '%s' "${BASH_SOURCE[0]:-$0}")
    for p in "$self" "$CMD_PATH" "$CMD_PATH.new" "$CMD_PATH.backup" "$PWD/my.sh" /root/my.sh /tmp/my.sh; do
        [ -n "$p" ] || continue
        case "$p" in /bin/*|/usr/bin/bash|/usr/bin/sh|/dev/*|/proc/*|/) continue ;; esac
        rm -f "$p" 2>/dev/null || true
    done
}

uninstall_all() {
    echo
    yellow "将彻底卸载 my 安装的全部内容："
    echo "  · 服务与进程：mita / snell / caddy"
    echo "  · 软件包：mita、caddy（含误装的 mieru 客户端）"
    echo "  · 文件：$APP_DIR、$SNELL_BIN、$SNELL_UNIT、$BBR_FILE、Caddy 配置与数据、Caddy apt 源"
    echo "  · 防火墙放行：mieru / Snell / Naive 端口与 80"
    echo "  · 用户与用户组：snell / caddy / mita"
    echo "  · 脚本自身：$CMD_PATH 和当前 my.sh"
    local c
    c=$(read_tty "确认卸载？输入 y 确认 [y/N]: ")
    case "$c" in y|Y|yes|YES) ;; *) yellow "已取消"; return 0 ;; esac

    # state.env 可能已被删除：能读到就复用端口/标记，读不到也照样清干净
    load_state 2>/dev/null || true
    local purge_caddy=0 u p left=()
    if [ "${CADDY_INSTALLED:-0}" = "1" ] || [ -L "$CADDY_FILE" ]; then
        purge_caddy=1
    fi

    info "1/6 停止服务与进程"
    command -v mita >/dev/null 2>&1 && mita stop >/dev/null 2>&1
    stop_service mita
    stop_service snell
    stop_service caddy
    pkill -x snell-server >/dev/null 2>&1 || true
    [ "$purge_caddy" = "1" ] && pkill -x caddy >/dev/null 2>&1

    info "2/6 关闭防火墙放行"
    close_port "${MIERU_PORT:-}"
    close_port "${SNELL_PORT:-}"
    close_port "${NAIVE_PORT:-}"
    [ -f "$APP_DIR/.port80" ] && close_port 80

    info "3/6 卸载软件包"
    purge_pkgs mita mieru
    [ "$purge_caddy" = "1" ] && purge_pkgs caddy
    # 包卸掉了、二进制却还在（包状态异常或有人手工装过）时兜底
    local b
    for b in /usr/bin/mita /usr/local/bin/mita /usr/bin/mieru /usr/local/bin/mieru; do
        [ -e "$b" ] || continue
        if dpkg -S "$b" >/dev/null 2>&1; then
            yellow "  $b 仍被软件包占用，未删除"
        else
            rm -f "$b" && echo "  已删除残留文件：$b"
        fi
    done

    info "4/6 删除文件与配置"
    rm -f "$SNELL_UNIT" /etc/systemd/system/multi-user.target.wants/snell.service
    rm -rf /etc/systemd/system/snell.service.d
    rm -f "$SNELL_BIN"
    if [ "$purge_caddy" = "1" ]; then
        rm -rf /etc/caddy /var/lib/caddy /var/log/caddy /root/.local/share/caddy /root/.config/caddy
        rm -f /usr/bin/caddy /usr/local/bin/caddy
    fi
    # 只删本脚本加的那条 Caddy 源
    if [ -f "$CADDY_LIST" ] && grep -q 'caddy-stable-archive-keyring' "$CADDY_LIST" 2>/dev/null; then
        rm -f "$CADDY_LIST"
    fi
    rm -f "$CADDY_KEYRING" /usr/share/keyrings/caddy-stable-archive-keyring.gpg
    rm -f /var/lib/apt/lists/*caddy* 2>/dev/null
    rm -rf /etc/mita /var/lib/mita /var/run/mita /var/log/mita
    rm -rf "$APP_DIR"
    rm -f "$BBR_FILE"
    systemctl daemon-reload >/dev/null 2>&1 || true

    info "5/6 删除用户与用户组"
    for u in snell mita; do
        if getent passwd "$u" >/dev/null 2>&1; then
            pkill -u "$u" >/dev/null 2>&1 || true
            userdel "$u" >/dev/null 2>&1 || true
        fi
        getent group "$u" >/dev/null 2>&1 && groupdel "$u" >/dev/null 2>&1 || true
    done
    if [ "$purge_caddy" = "1" ]; then
        getent passwd caddy >/dev/null 2>&1 && userdel caddy >/dev/null 2>&1 || true
        getent group caddy >/dev/null 2>&1 && groupdel caddy >/dev/null 2>&1 || true
    fi

    info "6/6 删除脚本自身"
    remove_self
    hash -r 2>/dev/null || true

    # 收尾检查：还有没有漏网的
    for p in "$APP_DIR" "$SNELL_BIN" "$SNELL_UNIT" "$BBR_FILE" "$CMD_PATH"; do
        if [ -e "$p" ] || [ -L "$p" ]; then left+=("$p"); fi
    done
    for u in mita mieru caddy snell-server; do
        command -v "$u" >/dev/null 2>&1 && left+=("命令 $u 仍在：$(command -v "$u")")
    done
    for p in "${MIERU_PORT:-}" "${SNELL_PORT:-}" "${NAIVE_PORT:-}"; do
        [ -n "$p" ] || continue
        port_in_use "$p" && left+=("端口 $p 仍被监听")
    done

    echo
    if [ "${#left[@]}" -eq 0 ]; then
        green "卸载完成，已无残留"
    else
        yellow "卸载完成，但以下内容仍在，需手动处理："
        printf '  - %s\n' "${left[@]}"
    fi
    yellow "提示：证书缓存 /var/lib/caddy 已一并删除，重装时会重新向 Let's Encrypt 申请（同域名 7 天限 5 张）"
    exit 0
}

# 脚本升级后分享链接/客户端配置文件不会自动重写，用这个入口按现有 state.env 重新生成
regenerate_outputs() {
    generate_client_files || { red "生成失败：请确认 $STATE_FILE 存在且可读"; return 1; }
    install_command >/dev/null 2>&1 || true   # 顺便把 /usr/local/bin/my 同步成当前脚本
    green "已按现有配置重新生成客户端文件"
    show_info
}

main_menu() {
    local c
    while true; do
        clear 2>/dev/null || true
        cyan "=============== my 管理菜单 v$MY_VERSION ==============="
        echo "  1. 更新脚本"
        echo "  2. 配置信息"
        echo "  3. 修改配置"
        echo "  4. 重新生成客户端配置"
        echo "  88. 卸载脚本"
        echo "  0. 退出脚本"
        cyan "========================================================"
        c=$(read_tty "请选择: ")
        case "$c" in
            1) update_script; pause ;;
            2) show_info; pause ;;
            3) modify_menu ;;
            4) regenerate_outputs; pause ;;
            88) uninstall_all ;;
            0|"") green "再见"; exit 0 ;;
            *) red "请输入 0-4、88" ;;
        esac
    done
}

main() {
    check_env
    if [ -f "$STATE_FILE" ]; then
        load_state
        if [ "${INSTALL_DONE:-0}" != "1" ]; then
            apt_ensure_pkgs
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
