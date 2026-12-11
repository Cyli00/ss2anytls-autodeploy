#!/usr/bin/env bash

# ==========================================
# anytls-exit - 基于 anytls-go 的出口端一键部署脚本
# 仅部署服务端 (anytls-server)，不依赖 sing-box
# 附带 padding scheme 定时轮换：服务端热加载 (SIGHUP)，客户端经协议自动同步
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
REPO="anytls/anytls-go"
FALLBACK_VERSION="v0.0.13"
BIN_PATH="/usr/local/bin/anytls-server"
CONF_DIR="/etc/anytls"
CONF_FILE="$CONF_DIR/config.env"
SERVICE_NAME="anytls-server"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
NODE_NAME="anytls-exit"
# 1 = 拒绝 UDP 443 (QUIC)，0 = 放行；未指定时沿用 config.env，默认 1。只有补丁版支持
REJECT_QUIC="${REJECT_QUIC:-}"

# padding scheme 轮换
SELF_REPO="Cyli00/ss2anytls-autodeploy"
PATCHED_RELEASE_TAG="anytls-go-v0.0.13-reload"   # 由 .github/workflows/build-anytls-reload.yml 构建
PADDING_TOOL="/usr/local/bin/anytls-padding"
PADDING_FILE="$CONF_DIR/padding.txt"
POOL_DIR="$CONF_DIR/padding-pool"
ROTATE_UNIT="anytls-padding-rotate"
ROTATE_SERVICE_FILE="/etc/systemd/system/${ROTATE_UNIT}.service"
ROTATE_TIMER_FILE="/etc/systemd/system/${ROTATE_UNIT}.timer"
# 轮换时间：未指定时沿用 config.env，再退回默认值
ROTATE_INTERVAL="${ROTATE_INTERVAL:-}"   # 每隔多少分钟轮换一次，优先于 ROTATE_TIMES
ROTATE_TIMES="${ROTATE_TIMES:-}"         # 固定时间点，空格分隔的 HH:MM
ROTATE_TZ="${ROTATE_TZ:-}"
DEFAULT_ROTATE_INTERVAL="30"
DEFAULT_ROTATE_TIMES="06:00 15:00"
DEFAULT_ROTATE_TZ="Asia/Shanghai"

TMP_DIR=""
ARCH=""
RELEASE_TAG=""
DOWNLOAD_URL=""
BINARY_KIND=""   # patched (支持热加载) / upstream (原版，只能 restart)

# --- 辅助函数 ---

print_info()    { echo -e "${CYAN}[INFO]${NC} $1" >&2; }
print_success() { echo -e "${GREEN}[SUCCESS]${NC} $1" >&2; }
print_error()   { echo -e "${RED}[ERROR]${NC} $1" >&2; }
print_warn()    { echo -e "${YELLOW}[WARN]${NC} $1" >&2; }

cleanup() { [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR"; }
trap cleanup EXIT

show_banner() {
    echo -e "${CYAN}=========================================================="
    echo -e "${WHITE}   AnyTLS Exit Server 一键部署 (基于 anytls-go)"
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

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)  ARCH="amd64" ;;
        aarch64|arm64) ARCH="arm64" ;;
        *) print_error "不支持的 CPU 架构：$(uname -m)（仅支持 amd64 / arm64）"; exit 1 ;;
    esac
}

install_dependencies() {
    local missing=0 dep
    for dep in curl unzip ss; do
        command -v "$dep" &>/dev/null || missing=1
    done
    if [[ $missing -eq 1 ]]; then
        print_info "安装依赖 (curl, unzip, iproute2)..."
        if command -v apt-get &>/dev/null; then
            apt-get update -qq && apt-get install -y -qq curl unzip iproute2 ca-certificates >/dev/null
        elif command -v dnf &>/dev/null; then
            dnf install -y -q curl unzip iproute ca-certificates >/dev/null
        elif command -v yum &>/dev/null; then
            yum install -y -q curl unzip iproute ca-certificates >/dev/null
        fi
    fi
    for dep in curl unzip ss; do
        if ! command -v "$dep" &>/dev/null; then
            print_error "缺少依赖：$dep，请手动安装后重试"
            exit 1
        fi
    done
}

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

port_in_use() {
    [[ -n "$(ss -lntuH "sport = :$1" 2>/dev/null)" ]]
}

gen_password() {
    head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 24
}

# 从已有配置中读取单个键值，避免直接 source 配置文件
read_conf() {
    [[ -f "$CONF_FILE" ]] || return 0
    grep -m1 "^$1=" "$CONF_FILE" | cut -d= -f2-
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

# 确定要安装的版本与下载地址：
# 优先通过 GitHub API 取得 release 中真实的资源链接；
# API 不可用（限流/网络问题）时，回退到按命名规则拼接的直链
resolve_release() {
    local endpoint json tag url
    if [[ -n "${ANYTLS_VERSION:-}" ]]; then
        tag="${ANYTLS_VERSION}"
        [[ "$tag" == v* ]] || tag="v$tag"
        endpoint="https://api.github.com/repos/${REPO}/releases/tags/${tag}"
    else
        endpoint="https://api.github.com/repos/${REPO}/releases/latest"
    fi

    json=$(curl -fsSL --max-time 15 "$endpoint" 2>/dev/null || true)
    if [[ -n "$json" ]]; then
        tag=$(printf '%s' "$json" | grep -m1 '"tag_name"' | sed -E 's/.*"tag_name": *"([^"]+)".*/\1/')
        url=$(printf '%s' "$json" | grep -o '"browser_download_url": *"[^"]*"' \
            | grep "linux_${ARCH}\.zip" | head -n1 | sed -E 's/.*"(https[^"]+)"$/\1/')
    fi

    if [[ -z "${tag:-}" ]]; then
        print_warn "无法获取最新版本，回退到 ${FALLBACK_VERSION}"
        tag="$FALLBACK_VERSION"
    fi
    if [[ -z "${url:-}" ]]; then
        url="https://github.com/${REPO}/releases/download/${tag}/anytls_${tag#v}_linux_${ARCH}.zip"
    fi

    RELEASE_TAG="$tag"
    DOWNLOAD_URL="$url"
}

# 下载本仓库 CI 构建的、带 SIGHUP 热加载补丁的 anytls-server，并校验 sha256
install_patched_binary() {
    local base="https://github.com/${SELF_REPO}/releases/download/${PATCHED_RELEASE_TAG}"
    local asset="anytls-server-linux-${ARCH}" expected actual

    print_info "下载带热加载补丁的 anytls-server (${PATCHED_RELEASE_TAG}, linux/${ARCH})..."
    if ! curl -fsSL --retry 3 --max-time 120 -o "$TMP_DIR/$asset" "$base/$asset" \
        || ! curl -fsSL --retry 3 --max-time 30 -o "$TMP_DIR/sha256sums.txt" "$base/sha256sums.txt"; then
        print_warn "补丁版下载失败"
        return 1
    fi
    expected=$(awk -v f="$asset" '$2 == f || $2 == "*"f {print $1}' "$TMP_DIR/sha256sums.txt")
    actual=$(sha256sum "$TMP_DIR/$asset" | cut -d' ' -f1)
    if [[ -z "$expected" || "$expected" != "$actual" ]]; then
        print_warn "补丁版 sha256 校验失败"
        return 1
    fi

    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    install -m 755 "$TMP_DIR/$asset" "$BIN_PATH"
    BINARY_KIND="patched"
    print_success "anytls-server (热加载版) 已安装到 $BIN_PATH"
}

install_binary() {
    TMP_DIR=$(mktemp -d) || { print_error "创建临时目录失败"; exit 1; }

    # 显式指定 ANYTLS_VERSION 时按原逻辑安装上游原版
    if [[ -z "${ANYTLS_VERSION:-}" ]] && install_patched_binary; then
        return 0
    fi
    if [[ -z "${ANYTLS_VERSION:-}" ]]; then
        print_warn "改用上游原版：padding 轮换将以 restart 方式生效，轮换时现有连接会断开"
    fi

    resolve_release
    print_info "下载 anytls-go ${RELEASE_TAG} (linux/${ARCH})..."
    if ! curl -fsSL --retry 3 --max-time 120 -o "$TMP_DIR/anytls.zip" "$DOWNLOAD_URL"; then
        print_error "下载失败：$DOWNLOAD_URL"
        print_error "请检查网络，或通过 ANYTLS_VERSION=v0.0.xx 指定其他版本"
        exit 1
    fi

    if ! unzip -qo "$TMP_DIR/anytls.zip" -d "$TMP_DIR/pkg"; then
        print_error "解压失败，下载文件可能已损坏"
        exit 1
    fi

    local server_bin
    server_bin=$(find "$TMP_DIR/pkg" -type f -name 'anytls-server' | head -n1)
    if [[ -z "$server_bin" ]]; then
        print_error "压缩包内未找到 anytls-server"
        exit 1
    fi

    # 升级时需先停止服务，否则覆盖运行中的二进制会报 Text file busy
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    install -m 755 "$server_bin" "$BIN_PATH"
    BINARY_KIND="upstream"
    print_success "anytls-server 已安装到 $BIN_PATH"
}

prompt_config() {
    local old_port old_pass
    old_port=$(read_conf LISTEN_PORT)
    old_pass=$(read_conf PASSWORD)

    LISTEN_PORT="${PORT:-}"
    PASSWORD="${PASSWORD:-}"

    if [[ -z "$LISTEN_PORT" ]]; then
        local def_port="${old_port:-8443}"
        while true; do
            read -rp "   监听端口 [默认 ${def_port}]: " LISTEN_PORT
            LISTEN_PORT="${LISTEN_PORT:-$def_port}"
            if ! valid_port "$LISTEN_PORT"; then
                print_error "端口无效：$LISTEN_PORT"
                continue
            fi
            # 重装时端口沿用旧值属于正常情况，此时不做占用检查
            if [[ "$LISTEN_PORT" != "$old_port" ]] && port_in_use "$LISTEN_PORT"; then
                print_error "端口 $LISTEN_PORT 已被占用，请更换"
                continue
            fi
            break
        done
    elif ! valid_port "$LISTEN_PORT"; then
        print_error "端口无效：$LISTEN_PORT"
        exit 1
    fi

    if [[ -z "$PASSWORD" ]]; then
        local def_pass="${old_pass:-$(gen_password)}"
        while true; do
            read -rp "   连接密码 [默认 ${def_pass}]: " PASSWORD
            PASSWORD="${PASSWORD:-$def_pass}"
            # 限制为 URL 非保留字符，保证 systemd 环境文件与 URI 中都无需转义
            if [[ ! "$PASSWORD" =~ ^[A-Za-z0-9._~-]{8,}$ ]]; then
                print_error "密码需 ≥8 位，且仅含字母、数字或 . _ ~ -"
                continue
            fi
            break
        done
    elif [[ ! "$PASSWORD" =~ ^[A-Za-z0-9._~-]{8,}$ ]]; then
        print_error "密码需 ≥8 位，且仅含字母、数字或 . _ ~ -"
        exit 1
    fi

    # 服务端从环境变量读取 REJECT_QUIC，由 systemd 的 EnvironmentFile 传入
    REJECT_QUIC="${REJECT_QUIC:-$(read_conf REJECT_QUIC)}"
    REJECT_QUIC="${REJECT_QUIC:-1}"
    if [[ ! "$REJECT_QUIC" =~ ^[01]$ ]]; then
        print_error "REJECT_QUIC 只能是 1（拒绝 UDP 443）或 0（放行）"
        exit 1
    fi

    resolve_rotate_settings
    prompt_padding_mode
}

# 是否按间隔轮换。上游原版不支持热加载，每次轮换都要 restart、断开所有连接，
# 所以原版一律按固定时间点轮换；config.env 里的间隔设置保留，装回补丁版后自动恢复
use_interval() {
    [[ -n "$ROTATE_INTERVAL" && "$BINARY_KIND" == "patched" ]]
}

rotate_desc() {
    if use_interval; then
        echo "每 ${ROTATE_INTERVAL} 分钟"
    else
        echo "每天 ${ROTATE_TIMES// /、} ${ROTATE_TZ}"
    fi
}

# 轮换时间与时区：环境变量 > config.env 中的旧值 > 默认值，并做严格校验
resolve_rotate_settings() {
    local -a times
    local t old_interval old_times
    old_interval=$(read_conf ROTATE_INTERVAL | tr -d '"')
    old_times=$(read_conf ROTATE_TIMES | tr -d '"')

    # 只传 ROTATE_TIMES 表示改回固定时间点；都没传就沿用旧设置，从未设置过才用默认间隔
    if [[ -z "$ROTATE_INTERVAL" && -z "$ROTATE_TIMES" ]]; then
        ROTATE_INTERVAL="$old_interval"
        [[ -z "$old_interval" && -z "$old_times" ]] && ROTATE_INTERVAL="$DEFAULT_ROTATE_INTERVAL"
    fi
    ROTATE_TIMES="${ROTATE_TIMES:-${old_times:-$DEFAULT_ROTATE_TIMES}}"
    ROTATE_TZ="${ROTATE_TZ:-$(read_conf ROTATE_TZ | tr -d '"')}"
    ROTATE_TZ="${ROTATE_TZ:-$DEFAULT_ROTATE_TZ}"

    if [[ -n "$ROTATE_INTERVAL" ]]; then
        if [[ ! "$ROTATE_INTERVAL" =~ ^[1-9][0-9]{0,3}$ ]] || (( ROTATE_INTERVAL < 5 || ROTATE_INTERVAL > 1440 )); then
            print_error "ROTATE_INTERVAL 无效：'${ROTATE_INTERVAL}'（单位为分钟，5 ~ 1440 的整数）"
            exit 1
        fi
        if ! use_interval; then
            print_warn "上游原版每次轮换都会断开现有连接，改为固定时间点轮换（装上补丁版后恢复每 ${ROTATE_INTERVAL} 分钟）"
        fi
    fi

    read -ra times <<< "$ROTATE_TIMES"
    if (( ${#times[@]} == 0 )); then
        print_error "ROTATE_TIMES 不能为空"
        exit 1
    fi
    for t in "${times[@]}"; do
        if [[ ! "$t" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
            print_error "ROTATE_TIMES 中的时间无效：'$t'（格式为空格分隔的 HH:MM，例如 \"06:00 15:00\"）"
            exit 1
        fi
    done
    ROTATE_TIMES="${times[*]}"

    # 按间隔轮换用不到时区
    use_interval && return 0
    # 拼错的时区（如 Asia/ShangHai）或缺少 tzdata 时，GNU date 会静默按 UTC 计算，必须在这里拦住
    if [[ "$ROTATE_TZ" != "UTC" ]]; then
        if [[ ! "$ROTATE_TZ" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$ ]] \
            || [[ ! -f "/usr/share/zoneinfo/${ROTATE_TZ}" ]]; then
            print_error "无效的时区：'${ROTATE_TZ}'（/usr/share/zoneinfo/${ROTATE_TZ} 不存在；请检查拼写，或先安装 tzdata）"
            exit 1
        fi
    fi
}

# random: 每次轮换现场随机生成一份新 scheme
# pool:   安装时在本机随机生成 5 份固定 scheme，之后按顺序轮流使用
prompt_padding_mode() {
    local old_mode choice def
    old_mode=$(read_conf PADDING_MODE)
    PADDING_MODE="${PADDING_MODE:-}"

    if [[ -z "$PADDING_MODE" ]]; then
        [[ "$old_mode" == "pool" ]] && def=2 || def=1
        echo -e "   Padding scheme 轮换模式 ($(rotate_desc))："
        echo -e "     [1] random - 每次随机生成新 scheme"
        echo -e "     [2] pool   - 本机生成 5 份固定 scheme 轮流使用"
        read -rp "   请选择 [默认 ${def}]: " choice
        case "${choice:-$def}" in
            2) PADDING_MODE="pool" ;;
            *) PADDING_MODE="random" ;;
        esac
    fi
    if [[ "$PADDING_MODE" != "random" && "$PADDING_MODE" != "pool" ]]; then
        print_error "PADDING_MODE 只能是 random 或 pool"
        exit 1
    fi
}

write_config() {
    mkdir -p "$CONF_DIR"
    # 服务以 nobody 运行，需要能进入目录读取 padding.txt；调用方 umask 可能是 077
    chmod 755 "$CONF_DIR"
    umask 077
    cat > "$CONF_FILE" <<EOF
LISTEN_PORT=${LISTEN_PORT}
PASSWORD=${PASSWORD}
REJECT_QUIC=${REJECT_QUIC}
PADDING_MODE=${PADDING_MODE}
ROTATE_INTERVAL=${ROTATE_INTERVAL}
ROTATE_TIMES="${ROTATE_TIMES}"
ROTATE_TZ="${ROTATE_TZ}"
EOF
    chmod 600 "$CONF_FILE"
    umask 022
}

# mode=restricted: 以 nobody 运行，仅保留绑定特权端口的能力
# mode=root: 兜底方案，用于不支持能力/用户切换的容器环境
# 刻意不使用 DynamicUser / ProtectSystem / PrivateTmp 等指令，
# 它们依赖挂载命名空间，在 LXC/OpenVZ 容器中会以 226/NAMESPACE 失败
write_service() {
    local mode="$1" sec_block="" reload_line=""
    if [[ "$mode" == "restricted" ]]; then
        sec_block=$'User=nobody\nAmbientCapabilities=CAP_NET_BIND_SERVICE\nCapabilityBoundingSet=CAP_NET_BIND_SERVICE\nNoNewPrivileges=yes'
    fi
    # 只有补丁版处理 SIGHUP；原版收到 SIGHUP 会退出，且 systemd 视其为正常退出、不会自动拉起
    if [[ "$BINARY_KIND" == "patched" ]]; then
        reload_line='ExecReload=/bin/kill -HUP $MAINPID'
    fi

    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=AnyTLS Server (anytls-go)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
EnvironmentFile=${CONF_FILE}
ExecStart=${BIN_PATH} -l :\${LISTEN_PORT} -p \${PASSWORD} -padding-scheme ${PADDING_FILE}
${reload_line}
Restart=on-failure
# systemd 把 SIGHUP 退出视为正常退出，Restart=on-failure 不会拉起；这里强制重启
RestartForceExitStatus=SIGHUP
RestartSec=3
LimitNOFILE=1048576
${sec_block}

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
}

# 安装 padding 工具（内容与仓库中的 anytls-padding.sh 相同）
install_padding_tool() {
    cat > "$PADDING_TOOL" <<'PADDING_TOOL_EOF'
#!/usr/bin/env bash
# anytls-padding - AnyTLS padding scheme 生成 / 校验 / 轮换工具
# 由 anytls-exit.sh 安装到 /usr/local/bin/anytls-padding，由 systemd timer 定时调用
#
# 用法:
#   anytls-padding gen                 输出一份随机 scheme 到 stdout
#   anytls-padding validate <file>     严格校验 scheme 文件
#   anytls-padding pool [N]            重新生成 N 份(默认 5)固定 scheme 到池中
#   anytls-padding rotate              按 PADDING_MODE 换一份 scheme 并热加载
#   anytls-padding show                显示当前 scheme 与 md5

set -u

CONF_DIR="/etc/anytls"
CONF_FILE="$CONF_DIR/config.env"
PADDING_FILE="$CONF_DIR/padding.txt"
POOL_DIR="$CONF_DIR/padding-pool"
SERVICE_NAME="anytls-server"
BIN_PATH="/usr/local/bin/anytls-server"

# 每个分片的上限：TLS record 明文 1400 + 加密开销约 22 < 常见 MSS 1448，
# 保证一个 padding 分片在线路上就是一个 TCP 包，scheme 才真正决定包长
MAX_RECORD=1400

# 服务启动后至少运行这么多秒才发送 SIGHUP：进程注册信号处理器之前收到 SIGHUP 会直接退出
SETTLE_SECONDS=3

log() { echo "[anytls-padding] $*" >&2; }

read_conf() {
    [[ -r "$CONF_FILE" ]] || return 0
    grep -m1 "^$1=" "$CONF_FILE" | cut -d= -f2-
}

# 串行化 rotate / pool，避免定时任务与手动执行同时写文件或重复推进池
acquire_lock() {
    local dir="/run/lock"
    if ! command -v flock >/dev/null 2>&1; then
        log "未找到 flock，跳过加锁"
        return 0
    fi
    [[ -d "$dir" && -w "$dir" ]] || dir="$CONF_DIR"
    exec 9>"$dir/anytls-padding.lock" || return 1
    flock -w 60 9 || { log "等待轮换锁超时（另一个轮换仍在进行）"; return 1; }
}

# 闭区间 [lo, hi] 内的随机整数（/dev/urandom，偏差可忽略）
rand_int() {
    local lo=$1 hi=$2 r
    r=$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')
    echo $(( lo + r % (hi - lo + 1) ))
}

# 生成 "lo-hi"：lo 在 [lo_min, lo_max]，宽度在 [w_min, w_max]，hi 不超过 MAX_RECORD
rand_range() {
    local lo w hi
    lo=$(rand_int "$1" "$2")
    w=$(rand_int "$3" "$4")
    hi=$(( lo + w ))
    (( hi > MAX_RECORD )) && hi=$MAX_RECORD
    (( hi <= lo )) && lo=$(( hi - 50 ))
    echo "${lo}-${hi}"
}

# 随机 scheme 的约束（对照 anytls 协议中各包的含义）：
#   pkt0  认证包 = sha256(32) + 长度(2) + padding0，只能是单一范围；用范围而非定值，避免首包恒定长度
#   pkt1  cmdSettings + SYN + 目标地址，实测约 115~170 字节（长域名可到 ~350）
#   pkt2  用户第一个数据包（通常是内层 TLS ClientHello，带 ML-KEM 时约 1.7~2KB），
#         拆成 4~6 片，各片最小值之和 >= 2000，保证整个 ClientHello 都被切碎；片间用 c 提前结束
#   pkt3+ 单一范围，或 "小片,大片" 两段式（第二段无 c，会额外发出填充包）
#   stop  6~10
gen_scheme() {
    local stop i n seg line min_sum lo
    stop=$(rand_int 6 10)
    echo "stop=${stop}"
    echo "0=$(rand_range 30 260 40 300)"
    echo "1=$(rand_range 120 260 150 350)"

    while true; do
        n=$(rand_int 3 5)
        seg=$(rand_range 250 550 80 250)
        line="$seg"
        min_sum=${seg%-*}
        for (( i = 0; i < n; i++ )); do
            seg=$(rand_range 450 800 200 500)
            line+=",c,${seg}"
            min_sum=$(( min_sum + ${seg%-*} ))
        done
        (( min_sum >= 2000 )) && break
    done
    echo "2=${line}"

    for (( i = 3; i < stop; i++ )); do
        if (( $(rand_int 1 100) <= 30 )); then
            lo=$(rand_int 20 200)
            echo "${i}=${lo}-$(( lo + $(rand_int 20 100) )),$(rand_range 300 700 150 500)"
        else
            echo "${i}=$(rand_range 300 700 150 500)"
        fi
    done
}

# 严格校验。anytls-go / sing-anytls 的解析器都很宽松：写错的行会被静默跳过，
# 所以在这里拦住所有“能加载但不是你想要的”情况。
# 数字一律按十进制处理（与 Go strconv.Atoi 一致），并拒绝前导零。
validate_scheme() {
    local file="$1" size stop="" line key val item prev lo hi errs=0
    local -a items
    local -A seen=()

    [[ -f "$file" ]] || { log "不是普通文件：$file"; return 1; }
    [[ -s "$file" ]] || { log "文件为空：$file"; return 1; }
    size=$(wc -c < "$file")
    (( size <= 65535 )) || { log "scheme 超过 65535 字节，无法放进一个帧下发"; return 1; }
    if grep -q $'\r' "$file"; then
        log "包含 CR (Windows 换行)，stop 会解析失败"; return 1
    fi

    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -z "$line" ]] && continue
        if [[ ! "$line" =~ ^(stop|0|[1-9][0-9]*)=([^[:space:]]+)$ ]]; then
            log "无法识别的行：'$line'"; errs=1; continue
        fi
        key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
        if [[ -n "${seen[$key]:-}" ]]; then
            log "重复的键：$key"; errs=1; continue
        fi
        seen[$key]=1
        if [[ "$key" == "stop" ]]; then
            if [[ "$val" =~ ^[1-9][0-9]*$ ]] && (( 10#$val <= 32 )); then
                stop=$(( 10#$val ))
            else
                log "stop 必须是 1~32 的十进制整数（不能有前导零）：$val"; errs=1
            fi
            continue
        fi
        if [[ "$val" == ,* || "$val" == *, || "$val" == *,,* ]]; then
            log "$key: 存在空分片（首尾逗号或连续逗号）：$val"; errs=1; continue
        fi
        IFS=',' read -ra items <<< "$val"
        if [[ "$key" == "0" && ( ${#items[@]} -ne 1 || "${items[0]}" == "c" ) ]]; then
            log "0 (认证包) 只能是单一范围：$val"; errs=1; continue
        fi
        [[ "${items[0]}" == "c" ]] && { log "$key: 不能以 c 开头"; errs=1; }
        [[ "${items[-1]}" == "c" ]] && { log "$key: 不能以 c 结尾"; errs=1; }
        prev=""
        for item in "${items[@]}"; do
            if [[ "$item" == "c" ]]; then
                [[ "$prev" == "c" ]] && { log "$key: 不能出现连续的 c"; errs=1; }
                prev="c"
                continue
            fi
            prev="$item"
            if [[ ! "$item" =~ ^(0|[1-9][0-9]*)-(0|[1-9][0-9]*)$ ]]; then
                log "$key: 非法分片 '$item'"; errs=1; continue
            fi
            lo=$(( 10#${BASH_REMATCH[1]} )); hi=$(( 10#${BASH_REMATCH[2]} ))
            if (( lo < 1 || hi < lo || hi > 16384 )); then
                log "$key: 范围需满足 1 <= lo <= hi <= 16384：$item"; errs=1
                continue
            fi
            if (( hi > MAX_RECORD )); then
                log "$key: 警告 $item 超过 ${MAX_RECORD}，会被 TCP 拆成多个包"
            fi
            if (( lo == hi )); then
                log "$key: 警告 $item 是固定长度，容易形成特征"
            fi
        done
    done < "$file"

    if [[ -z "$stop" ]]; then
        log "缺少 stop 或 stop 非法"; return 1
    fi
    [[ -n "${seen[0]:-}" ]] || { log "缺少 0 (认证包 padding)"; errs=1; }
    for key in "${!seen[@]}"; do
        [[ "$key" == "stop" ]] && continue
        if (( 10#$key >= stop )); then
            log "键 $key >= stop($stop)，不会生效"; errs=1
        fi
    done
    return $errs
}

md5_of() { md5sum "$1" | cut -d' ' -f1; }

pool_files() {
    local -a files
    shopt -s nullglob
    files=("$POOL_DIR"/scheme-*.txt)
    shopt -u nullglob
    (( ${#files[@]} )) && printf '%s\n' "${files[@]}"
}

# 先在临时目录生成并校验全部 N 份，全部通过后再替换旧池
regen_pool() {
    local n="${1:-5}" i tmpdir f
    if ! [[ "$n" =~ ^[1-9][0-9]*$ ]] || (( 10#$n < 2 || 10#$n > 20 )); then
        log "池大小需为 2~20 的十进制整数"; return 1
    fi
    n=$(( 10#$n ))
    mkdir -p "$POOL_DIR" && chmod 755 "$POOL_DIR"
    tmpdir=$(mktemp -d "$CONF_DIR/.pool.XXXXXX") || return 1

    for (( i = 1; i <= n; i++ )); do
        # 两位补零，保证 glob 的字典序与数字顺序一致
        f="$tmpdir/scheme-$(printf '%02d' "$i").txt"
        gen_scheme > "$f"
        if ! validate_scheme "$f"; then
            log "生成的 scheme 校验失败，保留旧池"
            rm -rf "$tmpdir"
            return 1
        fi
        chmod 644 "$f"
    done

    rm -f "$POOL_DIR"/scheme-*.txt
    mv "$tmpdir"/scheme-*.txt "$POOL_DIR"/
    rm -rf "$tmpdir"
    log "已生成 $n 份 scheme 到 $POOL_DIR"
}

# 池模式：按文件名顺序轮到当前 scheme 的下一份
next_from_pool() {
    local cur_md5="" i
    local -a files
    [[ -f "$PADDING_FILE" ]] && cur_md5=$(md5_of "$PADDING_FILE")
    mapfile -t files < <(pool_files)
    (( ${#files[@]} >= 2 )) || { log "池中少于 2 份 scheme，请先执行：anytls-padding pool"; return 1; }
    for (( i = 0; i < ${#files[@]}; i++ )); do
        if [[ "$(md5_of "${files[$i]}")" == "$cur_md5" ]]; then
            echo "${files[$(( (i + 1) % ${#files[@]} ))]}"
            return 0
        fi
    done
    echo "${files[0]}"
}

# 打过 SIGHUP 补丁的 anytls-server 才支持热加载；
# 原版收到 SIGHUP 会直接退出，因此原版只能 restart
binary_supports_reload() {
    grep -qa 'nothing to reload' "$BIN_PATH" 2>/dev/null
}

# 等服务进程至少运行 SETTLE_SECONDS 秒再发 SIGHUP。
# 开机补跑 (Persistent=true) 时 timer 可能与 anytls-server 几乎同时启动，
# Type=simple 的服务一 exec 就算 active，此时 Go 进程可能还没注册信号处理器
wait_server_settled() {
    local pid age try
    for (( try = 0; try < 10; try++ )); do
        pid=$(systemctl show -p MainPID "$SERVICE_NAME" 2>/dev/null | cut -d= -f2)
        age=""
        if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
            age=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d '[:space:]')
        fi
        if ! [[ "$age" =~ ^[0-9]+$ ]]; then
            sleep "$SETTLE_SECONDS"
            return 0
        fi
        (( age >= SETTLE_SECONDS )) && return 0
        sleep $(( SETTLE_SECONDS - age ))
    done
}

do_rotate() {
    local mode tmp src
    mode=$(read_conf PADDING_MODE)
    mode="${mode:-random}"
    tmp=$(mktemp "$CONF_DIR/.padding.XXXXXX") || return 1

    case "$mode" in
        random) gen_scheme > "$tmp" ;;
        pool)
            src=$(next_from_pool) || { rm -f "$tmp"; return 1; }
            cat "$src" > "$tmp"
            ;;
        *) log "未知 PADDING_MODE：$mode"; rm -f "$tmp"; return 1 ;;
    esac

    if ! validate_scheme "$tmp"; then
        log "新 scheme 未通过校验，保留当前 scheme"
        rm -f "$tmp"
        return 1
    fi
    chmod 644 "$tmp"
    [[ -f "$PADDING_FILE" ]] && cp -p "$PADDING_FILE" "$CONF_DIR/padding.prev.txt"
    mv -f "$tmp" "$PADDING_FILE"
    log "新 scheme 已写入 (mode=$mode, md5=$(md5_of "$PADDING_FILE"))"

    if ! systemctl is-active --quiet "$SERVICE_NAME"; then
        log "$SERVICE_NAME 未运行，下次启动时生效"
        return 0
    fi
    if binary_supports_reload; then
        wait_server_settled
        systemctl reload "$SERVICE_NAME" && log "已热加载，现有连接不受影响"
    else
        log "警告：当前 anytls-server 不支持热加载，改为 restart（现有连接会断开）"
        systemctl restart "$SERVICE_NAME"
    fi
}

do_show() {
    local mode
    if [[ ! -f "$PADDING_FILE" ]]; then
        log "尚未生成 scheme"; return 1
    fi
    if [[ -r "$CONF_FILE" ]]; then
        mode=$(read_conf PADDING_MODE)
        mode="${mode:-random}"
    else
        mode="unknown (需要 root 读取 config.env)"
    fi
    echo "# $PADDING_FILE  md5=$(md5_of "$PADDING_FILE")  mode=$mode"
    cat "$PADDING_FILE"
    echo
}

case "${1:-}" in
    gen)      gen_scheme ;;
    validate) [[ -n "${2:-}" ]] || { log "用法：anytls-padding validate <file>"; exit 1; }
              validate_scheme "$2" && log "OK" ;;
    pool)     acquire_lock || exit 1; regen_pool "${2:-5}" ;;
    rotate)   acquire_lock || exit 1; do_rotate ;;
    show)     do_show ;;
    *)        echo "用法: anytls-padding {gen|validate <file>|pool [N]|rotate|show}"; exit 1 ;;
esac
PADDING_TOOL_EOF
    chmod 755 "$PADDING_TOOL"
}

# 首次安装时生成初始 scheme；重装时保留仍然有效的现有 scheme
init_padding() {
    local -a pool=()
    if [[ "$PADDING_MODE" == "pool" ]]; then
        shopt -s nullglob
        pool=("$POOL_DIR"/scheme-*.txt)
        shopt -u nullglob
        # 与轮换时的门槛一致：少于 2 份无法轮换
        if (( ${#pool[@]} < 2 )); then
            "$PADDING_TOOL" pool 5 || { print_error "生成 scheme 池失败"; exit 1; }
        fi
        chmod 755 "$POOL_DIR"
    fi
    if [[ -f "$PADDING_FILE" ]] && "$PADDING_TOOL" validate "$PADDING_FILE" 2>/dev/null; then
        chmod 644 "$PADDING_FILE"
        print_info "沿用现有 padding scheme"
        return 0
    fi
    # 服务此时未运行，rotate 只会写入文件
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    "$PADDING_TOOL" rotate || { print_error "生成初始 padding scheme 失败"; exit 1; }
}

# 生成 OnCalendar 行。systemd 新版本支持在表达式后写时区；
# 老版本不支持时，把时间换算成服务器本地时区（遇夏令时切换需重新运行安装）
# ROTATE_TIMES / ROTATE_TZ 已在 resolve_rotate_settings 中校验过
build_on_calendar() {
    local -a times
    local t spec local_t
    read -ra times <<< "$ROTATE_TIMES"
    for t in "${times[@]}"; do
        spec="*-*-* ${t}:00 ${ROTATE_TZ}"
        if systemd-analyze calendar "$spec" &>/dev/null; then
            echo "OnCalendar=${spec}"
        elif local_t=$(date -d "TZ=\"${ROTATE_TZ}\" ${t}" +%H:%M 2>/dev/null); then
            print_warn "systemd 不支持时区写法，已换算为本机时间 ${local_t}（对应 ${ROTATE_TZ} ${t}）"
            echo "OnCalendar=*-*-* ${local_t}:00"
        else
            print_error "无法把 ${ROTATE_TZ} ${t} 换算为本机时间"
            return 1
        fi
    done
}

write_rotate_timer() {
    local schedule label
    if use_interval; then
        # 从 timer 启动起计时，与整点和时区无关；开机后先等满一个间隔，不需要补跑
        schedule="OnActiveSec=${ROTATE_INTERVAL}min"$'\n'"OnUnitActiveSec=${ROTATE_INTERVAL}min"
        label="every ${ROTATE_INTERVAL}min"
    else
        schedule=$(build_on_calendar) || exit 1
        schedule+=$'\nPersistent=true'
        label="${ROTATE_TIMES} ${ROTATE_TZ}"
    fi

    cat > "$ROTATE_SERVICE_FILE" <<EOF
[Unit]
Description=Rotate AnyTLS padding scheme
After=${SERVICE_NAME}.service

[Service]
Type=oneshot
ExecStart=${PADDING_TOOL} rotate
EOF

    cat > "$ROTATE_TIMER_FILE" <<EOF
[Unit]
Description=Rotate AnyTLS padding scheme (${label})

[Timer]
${schedule}

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload
    # restart 而不是 enable --now：重装时已运行的 timer 也会立即采用新时间表
    if systemctl enable "${ROTATE_UNIT}.timer" >/dev/null 2>&1 \
        && systemctl restart "${ROTATE_UNIT}.timer" >/dev/null 2>&1; then
        print_success "padding 轮换定时器已启用 ($(rotate_desc))"
    else
        print_warn "padding 轮换定时器启用失败，请检查：systemctl status ${ROTATE_UNIT}.timer"
    fi
}

show_padding() {
    [[ -x "$PADDING_TOOL" ]] || { print_error "未安装 padding 工具，请先执行安装"; exit 1; }
    "$PADDING_TOOL" show
    if grep -qa 'nothing to reload' "$BIN_PATH" 2>/dev/null; then
        print_info "anytls-server 支持热加载：轮换不会中断现有连接"
    else
        print_warn "anytls-server 为上游原版：轮换时会 restart，现有连接会断开"
    fi
    if systemctl is-active --quiet "${ROTATE_UNIT}.timer"; then
        systemctl list-timers --all "${ROTATE_UNIT}.timer" --no-pager 2>/dev/null | head -n 2
    else
        print_warn "轮换定时器 ${ROTATE_UNIT}.timer 未运行，请检查：systemctl status ${ROTATE_UNIT}.timer"
    fi
}

open_firewall() {
    local port="$1"
    if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "${port}/tcp" >/dev/null 2>&1 && print_info "已在 ufw 放行 ${port}/tcp"
    fi
    if command -v firewall-cmd &>/dev/null && firewall-cmd --state &>/dev/null; then
        firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null 2>&1 \
            && firewall-cmd --reload >/dev/null 2>&1 \
            && print_info "已在 firewalld 放行 ${port}/tcp"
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

show_info() {
    if [[ ! -f "$CONF_FILE" ]]; then
        print_error "未找到配置，请先执行安装"
        exit 1
    fi

    local port pass host uri
    port=$(read_conf LISTEN_PORT)
    pass=$(read_conf PASSWORD)
    host=$(prompt_public_host)
    uri="anytls://${pass}@${host}:${port}?insecure=1#${NODE_NAME}"

    print_card "Exit Server 信息 (复制到中转 B 端)" \
        "IP       : $host" \
        "Port     : $port" \
        "Password : $pass" \
        "证书     : 服务端自签，客户端需开启 insecure"

    echo -e "${CYAN}AnyTLS URI (一键导入链接):${NC}"
    echo -e "${GREEN}${uri}${NC}\n"

    echo -e "${CYAN}sing-box outbound 配置片段:${NC}"
    cat <<EOF
{
  "type": "anytls",
  "tag": "${NODE_NAME}",
  "server": "${host}",
  "server_port": ${port},
  "password": "${pass}",
  "tls": {
    "enabled": true,
    "insecure": true
  }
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
    write_config
    install_padding_tool
    init_padding
    write_service restricted
    open_firewall "$LISTEN_PORT"
    start_service
    write_rotate_timer

    print_success "AnyTLS 出口服务已启动！"
    show_info
    if [[ "$BINARY_KIND" == "upstream" ]]; then
        print_warn "当前为上游原版 anytls-server：padding 轮换时会 restart，现有连接会断开"
    fi
    if [[ "$REJECT_QUIC" == "1" ]]; then
        if grep -qa 'REJECT_QUIC' "$BIN_PATH" 2>/dev/null; then
            print_info "已拒绝 UDP 443 (QUIC)，浏览器会改用 TCP；需要放行时运行：REJECT_QUIC=0 bash $0"
        else
            print_warn "当前 anytls-server 不支持拒绝 UDP 443，QUIC 会照常转发"
        fi
    fi
    print_warn "云厂商的安全组/防火墙也需放行 TCP ${LISTEN_PORT}"
    print_warn "管理命令：bash $0 {info|status|log|padding|rotate|uninstall}"
}

do_uninstall() {
    check_root
    read -rp "确认卸载 anytls-server 及其配置? [y/N]: " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        print_info "已取消"
        exit 0
    fi
    systemctl disable --now "${ROTATE_UNIT}.timer" >/dev/null 2>&1
    systemctl stop "${ROTATE_UNIT}.service" >/dev/null 2>&1 || true
    systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1
    rm -f "$SERVICE_FILE" "$BIN_PATH" "$ROTATE_SERVICE_FILE" "$ROTATE_TIMER_FILE" "$PADDING_TOOL"
    # Persistent=true 的时间戳，不删的话日后重装会立即补跑一次
    rm -f "/var/lib/systemd/timers/stamp-${ROTATE_UNIT}.timer"
    rm -rf "$CONF_DIR"
    systemctl daemon-reload
    print_success "已卸载"
}

case "${1:-install}" in
    install)   do_install ;;
    info)      check_root; show_info ;;
    status)    systemctl status "$SERVICE_NAME" --no-pager ;;
    log)       shift; journalctl -u "$SERVICE_NAME" -u "$ROTATE_UNIT" --no-pager "${@:--n50}" ;;
    padding)   check_root; show_padding ;;
    rotate)    check_root
               [[ -x "$PADDING_TOOL" ]] || { print_error "未安装 padding 工具，请先执行安装"; exit 1; }
               "$PADDING_TOOL" rotate ;;
    uninstall) do_uninstall ;;
    *)         echo "用法: bash $0 {install|info|status|log|padding|rotate|uninstall}"; exit 1 ;;
esac
