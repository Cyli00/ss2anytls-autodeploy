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
