#!/usr/bin/env bash

# ==========================================
# ss2022-exit - 基于 shadowsocks-rust 的 SS-2022 出口端一键部署脚本
# 仅部署服务端 (ssserver)，不依赖 sing-box
# 自动安装 shadowsocks-rust 最新正式版（静态链接的 musl 构建），并校验 sha256
# ==========================================

set -u

# --- 颜色定义 ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
WHITE='\033[1;37m'
NC='\033[0m'

# --- 全局变量 ---
REPO="shadowsocks/shadowsocks-rust"
FALLBACK_VERSION="v1.25.0"            # GitHub 不可达时使用的版本
BIN_PATH="/usr/local/bin/ssserver"
CONF_DIR="/etc/ss2022-exit"
CONF_FILE="$CONF_DIR/config.env"      # 脚本自身读取的键值 (root 600)
JSON_FILE="$CONF_DIR/config.json"     # ssserver 读取的配置 (root:服务用户 640)
SERVICE_NAME="ss2022-exit"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
SERVICE_USER="ss-rust"
SERVICE_GROUP=""
NODE_NAME="ss2022-exit"
DEFAULT_METHOD="2022-blake3-aes-128-gcm"
SUPPORTED_METHODS=(
    "2022-blake3-aes-128-gcm"
    "2022-blake3-aes-256-gcm"
    "2022-blake3-chacha20-poly1305"
)

TMP_DIR=""
TARGET=""
RELEASE_TAG=""
LISTEN_PORT=""
METHOD=""
PASSWORD=""

# --- 辅助函数 ---

print_info()    { echo -e "${CYAN}[INFO]${NC} $1" >&2; }
print_success() { echo -e "${GREEN}[SUCCESS]${NC} $1" >&2; }
print_error()   { echo -e "${RED}[ERROR]${NC} $1" >&2; }
print_warn()    { echo -e "${YELLOW}[WARN]${NC} $1" >&2; }

cleanup() { [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR"; }
trap cleanup EXIT

show_banner() {
    echo -e "${CYAN}=========================================================="
    echo -e "${WHITE}   SS-2022 Exit Server 一键部署 (基于 shadowsocks-rust)"
    echo -e "${CYAN}==========================================================${NC}\n"
}

print_card() {
    local title="$1"
    shift
    echo -e "\n${GREEN}╔════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}║${WHITE} $title${NC}"
    echo -e "${GREEN}╠════════════════════════════════════════╣${NC}"
    while [ $# -gt 0 ]; do
        echo -e "${GREEN}║${NC} $1"
        shift
    done
    echo -e "${GREEN}╚════════════════════════════════════════╝${NC}\n"
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        print_error "请使用 root 权限运行：sudo bash $0"
        exit 1
    fi
}

check_systemd() {
    if ! command -v systemctl &>/dev/null || [[ ! -d /run/systemd/system ]]; then
        print_error "当前系统未使用 systemd，本脚本无法注册服务"
        exit 1
    fi
}

# 使用 musl 静态构建：不依赖系统 glibc 版本，老系统也能直接运行
detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)  TARGET="x86_64-unknown-linux-musl" ;;
        aarch64|arm64) TARGET="aarch64-unknown-linux-musl" ;;
        *) print_error "不支持的 CPU 架构：$(uname -m)（仅支持 amd64 / arm64）"; exit 1 ;;
    esac
}

install_dependencies() {
    local missing=0 dep
    local -a deps=(curl tar xz ss sha256sum base64)
    for dep in "${deps[@]}"; do
        command -v "$dep" &>/dev/null || missing=1
    done
    if [[ $missing -eq 1 ]]; then
        print_info "安装依赖 (curl, tar, xz, iproute2)..."
        if command -v apt-get &>/dev/null; then
            apt-get update -qq && apt-get install -y -qq curl tar xz-utils iproute2 ca-certificates >/dev/null
        elif command -v dnf &>/dev/null; then
            dnf install -y -q curl tar xz iproute ca-certificates >/dev/null
        elif command -v yum &>/dev/null; then
            yum install -y -q curl tar xz iproute ca-certificates >/dev/null
        fi
    fi
    for dep in "${deps[@]}"; do
        if ! command -v "$dep" &>/dev/null; then
            print_error "缺少依赖：$dep，请手动安装后重试"
            exit 1
        fi
    done
}

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

# TCP 和 UDP 都要检查：服务以 tcp_and_udp 模式监听
port_in_use() {
    [[ -n "$(ss -lntuH "sport = :$1" 2>/dev/null)" ]]
}

# 从已有配置中读取单个键值，避免直接 source 配置文件
read_conf() {
    [[ -f "$CONF_FILE" ]] || return 0
    grep -m1 "^$1=" "$CONF_FILE" | cut -d= -f2-
}

# SS-2022 的密码就是密钥本身：标准 base64 编码，解码后长度必须等于加密方式的密钥长度
key_len_of() {
    case "$1" in
        2022-blake3-aes-128-gcm)       echo 16 ;;
        2022-blake3-aes-256-gcm)       echo 32 ;;
        2022-blake3-chacha20-poly1305) echo 32 ;;
        *) return 1 ;;
    esac
}

gen_key() {
    head -c "$1" /dev/urandom | base64 | tr -d '\n'
}

valid_key() {
    local key="$1" len="$2" decoded_len
    [[ "$key" =~ ^[A-Za-z0-9+/]+={0,2}$ ]] || return 1
    (( ${#key} % 4 == 0 )) || return 1
    decoded_len=$(printf '%s' "$key" | base64 -d 2>/dev/null | wc -c) || return 1
    (( decoded_len == len ))
}

url_encode() {
    local value="$1" encoded="" char hex i
    local LC_ALL=C
    for (( i = 0; i < ${#value}; i++ )); do
        char="${value:i:1}"
        case "$char" in
            [a-zA-Z0-9.~_-]) encoded+="$char" ;;
            *) printf -v hex '%%%02X' "'$char"; encoded+="$hex" ;;
        esac
    done
    printf '%s' "$encoded"
}

get_public_ipv4() {
    local endpoint ip
    for endpoint in https://api.ipify.org https://ifconfig.me https://icanhazip.com; do
        ip=$(curl -4 -fsS --max-time 5 "$endpoint" 2>/dev/null | tr -d '[:space:]')
        if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    return 1
}

prompt_public_host() {
    local host
    if host=$(get_public_ipv4); then
        echo "$host"
        return 0
    fi
    print_warn "无法自动获取公网 IP"
    read -rp "   请手动输入公网 Host/IP: " host
    if [[ -z "$host" ]]; then
        print_error "公网地址为空，无法生成连接信息"
        exit 1
    fi
    echo "$host"
}

installed_version() {
    [[ -x "$BIN_PATH" ]] || return 1
    "$BIN_PATH" --version 2>/dev/null | awk 'NR == 1 {print $2}'
}

# 确定要安装的版本：
#   SS_VERSION 指定时直接使用；
#   否则先查 GitHub API 的 latest release（只含正式版），
#   API 限流时改从 github.com/.../releases/latest 的跳转地址解析 tag，
#   都失败时回退到 FALLBACK_VERSION
resolve_release() {
    local tag="" json loc
    if [[ -n "${SS_VERSION:-}" ]]; then
        tag="$SS_VERSION"
        [[ "$tag" == v* ]] || tag="v$tag"
        if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]]; then
            print_error "SS_VERSION 格式无效：${SS_VERSION}（示例：v1.25.0）"
            exit 1
        fi
        RELEASE_TAG="$tag"
        return 0
    fi

    json=$(curl -fsSL --max-time 15 "https://api.github.com/repos/${REPO}/releases/latest" 2>/dev/null || true)
    if [[ -n "$json" ]]; then
        tag=$(printf '%s' "$json" | grep -m1 '"tag_name"' | sed -E 's/.*"tag_name": *"([^"]+)".*/\1/')
    fi
    if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        loc=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --max-time 15 \
            "https://github.com/${REPO}/releases/latest" 2>/dev/null || true)
        tag=""
        [[ "$loc" == */releases/tag/* ]] && tag="${loc##*/releases/tag/}"
    fi
    if [[ ! "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        print_warn "无法获取最新版本，回退到 ${FALLBACK_VERSION}"
        tag="$FALLBACK_VERSION"
    fi
    RELEASE_TAG="$tag"
}

# 下载 release 中的 tar.xz 与同名 .sha256，校验后只解出 ssserver
install_binary() {
    local force="${1:-}" current asset base expected actual new_bin
    resolve_release

    current=$(installed_version || true)
    if [[ -z "$force" && -n "$current" && "v${current}" == "$RELEASE_TAG" ]]; then
        print_success "ssserver 已是 ${RELEASE_TAG}，跳过下载"
        return 0
    fi

    TMP_DIR=$(mktemp -d) || { print_error "创建临时目录失败"; exit 1; }
    asset="shadowsocks-${RELEASE_TAG}.${TARGET}.tar.xz"
    base="https://github.com/${REPO}/releases/download/${RELEASE_TAG}"

    print_info "下载 shadowsocks-rust ${RELEASE_TAG} (${TARGET})..."
    if ! curl -fsSL --retry 3 --max-time 300 -o "$TMP_DIR/$asset" "$base/$asset"; then
        print_error "下载失败：$base/$asset"
        print_error "请检查网络，或通过 SS_VERSION=v1.x.y 指定其他版本"
        exit 1
    fi
    if ! curl -fsSL --retry 3 --max-time 30 -o "$TMP_DIR/$asset.sha256" "$base/$asset.sha256"; then
        print_error "下载校验文件失败：$base/$asset.sha256"
        exit 1
    fi

    expected=$(awk 'NR == 1 {print tolower($1)}' "$TMP_DIR/$asset.sha256")
    actual=$(sha256sum "$TMP_DIR/$asset" | cut -d' ' -f1)
    if [[ ! "$expected" =~ ^[0-9a-f]{64}$ || "$expected" != "$actual" ]]; then
        print_error "sha256 校验失败（期望 ${expected:-空}，实际 ${actual}）"
        exit 1
    fi

    mkdir -p "$TMP_DIR/pkg"
    if ! tar -xJf "$TMP_DIR/$asset" -C "$TMP_DIR/pkg" ssserver; then
        print_error "解压失败，压缩包内未找到 ssserver"
        exit 1
    fi
    new_bin="$TMP_DIR/pkg/ssserver"
    chmod 755 "$new_bin"
    if ! "$new_bin" --version &>/dev/null; then
        print_error "下载的 ssserver 无法在本机运行"
        exit 1
    fi

    # 升级时需先停止服务，否则覆盖运行中的二进制会报 Text file busy
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    install -m 755 "$new_bin" "$BIN_PATH"
    print_success "ssserver ${RELEASE_TAG} 已安装到 $BIN_PATH"
}

is_supported_method() {
    local m
    for m in "${SUPPORTED_METHODS[@]}"; do
        [[ "$1" == "$m" ]] && return 0
    done
    return 1
}

prompt_method() {
    local old_method="$1" def choice i
    METHOD="${METHOD:-}"
    if [[ -n "$METHOD" ]]; then
        if ! is_supported_method "$METHOD"; then
            print_error "不支持的加密方式：$METHOD（可选：${SUPPORTED_METHODS[*]}）"
            exit 1
        fi
        return 0
    fi

    def=1
    for i in "${!SUPPORTED_METHODS[@]}"; do
        [[ "${SUPPORTED_METHODS[$i]}" == "${old_method:-$DEFAULT_METHOD}" ]] && def=$(( i + 1 ))
    done
    echo -e "   加密方式："
    for i in "${!SUPPORTED_METHODS[@]}"; do
        echo -e "     [$(( i + 1 ))] ${SUPPORTED_METHODS[$i]}"
    done
    while true; do
        read -rp "   请选择 [默认 ${def}]: " choice
        choice="${choice:-$def}"
        if [[ "$choice" =~ ^[1-9]$ ]] && (( choice <= ${#SUPPORTED_METHODS[@]} )); then
            METHOD="${SUPPORTED_METHODS[$(( choice - 1 ))]}"
            break
        fi
        print_error "无效选择：$choice"
    done
}

prompt_config() {
    local old_port old_method old_pass key_len def_pass
    old_port=$(read_conf LISTEN_PORT)
    old_method=$(read_conf METHOD)
    old_pass=$(read_conf PASSWORD)

    LISTEN_PORT="${PORT:-}"
    PASSWORD="${PASSWORD:-}"

    if [[ -z "$LISTEN_PORT" ]]; then
        local def_port="${old_port:-$(shuf -i 20000-60000 -n 1)}"
        while true; do
            read -rp "   监听端口 (TCP+UDP) [默认 ${def_port}]: " LISTEN_PORT
            LISTEN_PORT="${LISTEN_PORT:-$def_port}"
            if ! valid_port "$LISTEN_PORT"; then
                print_error "端口无效：$LISTEN_PORT"
                continue
            fi
            # 重装时端口沿用旧值属于正常情况（被本服务自己占用），此时不做占用检查
            if [[ "$LISTEN_PORT" != "$old_port" ]] && port_in_use "$LISTEN_PORT"; then
                print_error "端口 $LISTEN_PORT 已被占用，请更换"
                continue
            fi
            break
        done
    elif ! valid_port "$LISTEN_PORT"; then
        print_error "端口无效：$LISTEN_PORT"
        exit 1
    elif [[ "$LISTEN_PORT" != "$old_port" ]] && port_in_use "$LISTEN_PORT"; then
        print_error "端口 $LISTEN_PORT 已被占用"
        exit 1
    fi

    prompt_method "$old_method"
    key_len=$(key_len_of "$METHOD")

    if [[ -z "$PASSWORD" ]]; then
        # 旧密钥只有在加密方式未变且长度匹配时才沿用
        if [[ -n "$old_pass" && "$old_method" == "$METHOD" ]] && valid_key "$old_pass" "$key_len"; then
            def_pass="$old_pass"
        else
            def_pass=$(gen_key "$key_len")
        fi
        while true; do
            read -rp "   密钥 (base64, ${key_len} 字节) [默认 ${def_pass}]: " PASSWORD
            PASSWORD="${PASSWORD:-$def_pass}"
            if ! valid_key "$PASSWORD" "$key_len"; then
                print_error "密钥需为 base64 编码、解码后恰好 ${key_len} 字节（可直接回车使用随机密钥）"
                continue
            fi
            break
        done
    elif ! valid_key "$PASSWORD" "$key_len"; then
        print_error "PASSWORD 需为 base64 编码、解码后恰好 ${key_len} 字节（${METHOD}）"
        print_error "可用以下命令生成：head -c ${key_len} /dev/urandom | base64"
        exit 1
    fi
}

# 以专用的无登录系统用户运行；创建失败时退回 nobody
ensure_service_user() {
    local shell_path p
    if ! id -u "$SERVICE_USER" &>/dev/null; then
        shell_path="/bin/false"
        for p in /usr/sbin/nologin /sbin/nologin; do
            [[ -x "$p" ]] && { shell_path="$p"; break; }
        done
        if ! useradd --system --no-create-home --home-dir /nonexistent \
            --shell "$shell_path" "$SERVICE_USER" &>/dev/null; then
            print_warn "创建系统用户 ${SERVICE_USER} 失败，改用 nobody 运行"
            SERVICE_USER="nobody"
        fi
    fi
    SERVICE_GROUP=$(id -gn "$SERVICE_USER" 2>/dev/null || echo "$SERVICE_USER")
}

write_config() {
    local listen="::"
    # 内核未启用 IPv6 时无法绑定 ::；启用时 ssserver 会关闭 IPV6_V6ONLY，同时接受 IPv4
    [[ -f /proc/net/if_inet6 ]] || listen="0.0.0.0"

    mkdir -p "$CONF_DIR"
    chmod 755 "$CONF_DIR"
    umask 077
    cat > "$CONF_FILE" <<EOF
LISTEN_PORT=${LISTEN_PORT}
METHOD=${METHOD}
PASSWORD=${PASSWORD}
EOF
    chmod 600 "$CONF_FILE"

    # base64 字符集不含 JSON 需要转义的字符，可直接写入
    cat > "$JSON_FILE" <<EOF
{
    "server": "${listen}",
    "server_port": ${LISTEN_PORT},
    "method": "${METHOD}",
    "password": "${PASSWORD}",
    "mode": "tcp_and_udp",
    "no_delay": true,
    "keep_alive": 15
}
EOF
    chown "root:${SERVICE_GROUP}" "$JSON_FILE" 2>/dev/null || true
    chmod 640 "$JSON_FILE"
    umask 022
}

# mode=restricted: 以专用用户运行，仅保留绑定特权端口的能力
# mode=root: 兜底方案，用于不支持能力/用户切换的容器环境
# 刻意不使用 DynamicUser / ProtectSystem / PrivateTmp 等指令，
# 它们依赖挂载命名空间，在 LXC/OpenVZ 容器中会以 226/NAMESPACE 失败
write_service() {
    local mode="$1" sec_block=""
    if [[ "$mode" == "restricted" ]]; then
        sec_block="User=${SERVICE_USER}
Group=${SERVICE_GROUP}
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=yes"
    fi

    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Shadowsocks-2022 Exit Server (shadowsocks-rust)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BIN_PATH} -c ${JSON_FILE} --log-without-time
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
${sec_block}

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
}

open_firewall() {
    local port="$1" proto
    if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
        for proto in tcp udp; do
            ufw allow "${port}/${proto}" >/dev/null 2>&1
        done
        print_info "已在 ufw 放行 ${port}/tcp 与 ${port}/udp"
    fi
    if command -v firewall-cmd &>/dev/null && firewall-cmd --state &>/dev/null; then
        firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null 2>&1
        firewall-cmd --permanent --add-port="${port}/udp" >/dev/null 2>&1
        firewall-cmd --reload >/dev/null 2>&1 \
            && print_info "已在 firewalld 放行 ${port}/tcp 与 ${port}/udp"
    fi
}

service_ok() {
    systemctl is-active --quiet "$SERVICE_NAME" && port_in_use "$LISTEN_PORT"
}

start_service() {
    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
    systemctl restart "$SERVICE_NAME" 2>/dev/null
    sleep 2

    if ! service_ok; then
        print_warn "受限模式启动失败（常见于容器类 VPS），改用 root 模式重试..."
        write_service root
        systemctl restart "$SERVICE_NAME" 2>/dev/null
        sleep 2
    fi

    if ! service_ok; then
        print_error "服务启动失败，最近日志如下："
        journalctl -u "$SERVICE_NAME" -n 20 --no-pager >&2
        exit 1
    fi
}

# SIP002：AEAD-2022 的 userinfo 不做 base64，而是 "method:密码" 并对密码做百分号编码
# （与 shadowsocks-rust 自身 ServerConfig::to_url 的输出一致）
gen_ss_uri() {
    local method="$1" password="$2" host="$3" port="$4" name="$5"
    [[ "$host" == *:* ]] && host="[${host}]"
    echo "ss://${method}:$(url_encode "$password")@${host}:${port}#$(url_encode "$name")"
}

show_info() {
    if [[ ! -f "$CONF_FILE" ]]; then
        print_error "未找到配置，请先执行安装"
        exit 1
    fi

    local port method pass host uri
    port=$(read_conf LISTEN_PORT)
    method=$(read_conf METHOD)
    pass=$(read_conf PASSWORD)
    host=$(prompt_public_host)
    uri=$(gen_ss_uri "$method" "$pass" "$host" "$port" "$NODE_NAME")

    print_card "Exit Server 信息 (复制到中转 B 端)" \
        "IP       : $host" \
        "Port     : $port (TCP + UDP)" \
        "Method   : $method" \
        "Password : $pass"

    echo -e "${CYAN}Shadowsocks URI (一键导入链接):${NC}"
    echo -e "${GREEN}${uri}${NC}\n"

    echo -e "${CYAN}sing-box outbound 配置片段 (B 端):${NC}"
    cat <<EOF
{
  "type": "shadowsocks",
  "tag": "${NODE_NAME}",
  "server": "${host}",
  "server_port": ${port},
  "method": "${method}",
  "password": "${pass}"
}
EOF
    echo ""
}

do_install() {
    show_banner
    check_root
    check_systemd
    detect_arch
    install_dependencies
    install_binary

    echo -e "\n${YELLOW}? 服务端配置${NC}"
    prompt_config
    ensure_service_user
    write_config
    write_service restricted
    open_firewall "$LISTEN_PORT"
    start_service

    print_success "SS-2022 出口服务已启动！(shadowsocks-rust $(installed_version))"
    show_info
    print_warn "云厂商的安全组/防火墙也需放行 TCP 与 UDP ${LISTEN_PORT}"
    print_warn "管理命令：bash $0 {info|status|log|update|uninstall}"
}

# 只升级二进制，保留现有配置
do_update() {
    local before after
    check_root
    check_systemd
    detect_arch
    install_dependencies
    before=$(installed_version || true)
    install_binary "${FORCE:-}"
    after=$(installed_version || true)
    [[ -n "$before" && "$before" == "$after" && -z "${FORCE:-}" ]] && return 0

    if [[ -f "$SERVICE_FILE" ]]; then
        LISTEN_PORT=$(read_conf LISTEN_PORT)
        systemctl restart "$SERVICE_NAME" 2>/dev/null
        sleep 2
        if ! service_ok; then
            print_error "服务重启失败，最近日志如下："
            journalctl -u "$SERVICE_NAME" -n 20 --no-pager >&2
            exit 1
        fi
    fi
    if [[ -n "$before" && "$before" != "$after" ]]; then
        print_success "已从 v${before} 升级到 v${after}"
    fi
}

do_uninstall() {
    check_root
    read -rp "确认卸载 ssserver 及其配置? [y/N]: " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        print_info "已取消"
        exit 0
    fi
    systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1
    rm -f "$SERVICE_FILE" "$BIN_PATH"
    rm -rf "$CONF_DIR"
    systemctl daemon-reload
    if id -u "$SERVICE_USER" &>/dev/null; then
        userdel "$SERVICE_USER" >/dev/null 2>&1 || print_warn "删除用户 ${SERVICE_USER} 失败，可手动执行 userdel ${SERVICE_USER}"
    fi
    print_success "已卸载"
}

case "${1:-install}" in
    install)   do_install ;;
    info)      check_root; show_info ;;
    status)    systemctl status "$SERVICE_NAME" --no-pager ;;
    log)       shift; journalctl -u "$SERVICE_NAME" --no-pager "${@:--n50}" ;;
    update)    do_update ;;
    version)   installed_version || { print_error "ssserver 未安装"; exit 1; } ;;
    uninstall) do_uninstall ;;
    *)         echo "用法: bash $0 {install|info|status|log|update|version|uninstall}"; exit 1 ;;
esac
