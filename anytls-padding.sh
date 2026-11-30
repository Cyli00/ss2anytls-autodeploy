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

log() { echo "[anytls-padding] $*" >&2; }

read_conf() {
    [[ -f "$CONF_FILE" ]] || return 0
    grep -m1 "^$1=" "$CONF_FILE" | cut -d= -f2-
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
# 所以在这里拦住所有“能加载但不是你想要的”情况
validate_scheme() {
    local file="$1" size stop="" line key val item lo hi errs=0
    local -A seen=()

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
            if [[ "$val" =~ ^[0-9]+$ ]] && (( val >= 1 && val <= 32 )); then
                stop=$val
            else
                log "stop 必须是 1~32 的整数：$val"; errs=1
            fi
            continue
        fi
        IFS=',' read -ra items <<< "$val"
        if [[ "$key" == "0" && ( ${#items[@]} -ne 1 || "${items[0]}" == "c" ) ]]; then
            log "0 (认证包) 只能是单一范围：$val"; errs=1; continue
        fi
        [[ "${items[0]}" == "c" ]] && { log "$key: 不能以 c 开头"; errs=1; }
        for item in "${items[@]}"; do
            [[ "$item" == "c" ]] && continue
            if [[ ! "$item" =~ ^([0-9]+)-([0-9]+)$ ]]; then
                log "$key: 非法分片 '$item'"; errs=1; continue
            fi
            lo=$((10#${BASH_REMATCH[1]})); hi=$((10#${BASH_REMATCH[2]}))
            if (( lo < 1 || hi < lo || hi > 16384 )); then
                log "$key: 范围需满足 1 <= lo <= hi <= 16384：$item"; errs=1
            elif (( hi > MAX_RECORD )); then
                log "$key: 警告 $item 超过 ${MAX_RECORD}，会被 TCP 拆成多个包"
            elif (( lo == hi )); then
                log "$key: 警告 $item 是固定长度，容易形成特征"
            fi
        done
    done < "$file"

    if [[ -z "$stop" ]]; then
        log "缺少 stop"; return 1
    fi
    [[ -n "${seen[0]:-}" ]] || { log "缺少 0 (认证包 padding)"; errs=1; }
    for key in "${!seen[@]}"; do
        [[ "$key" == "stop" ]] && continue
        if (( key >= stop )); then
            log "键 $key >= stop($stop)，不会生效"; errs=1
        fi
    done
    return $errs
}

md5_of() { md5sum "$1" | cut -d' ' -f1; }

regen_pool() {
    local n="${1:-5}" i tmp
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 2 && n <= 20 )) || { log "池大小需为 2~20"; return 1; }
    mkdir -p "$POOL_DIR"
    rm -f "$POOL_DIR"/scheme-*.txt
    for (( i = 1; i <= n; i++ )); do
        tmp="$POOL_DIR/scheme-${i}.txt"
        gen_scheme > "$tmp"
        validate_scheme "$tmp" || { log "生成的 scheme 校验失败：$tmp"; return 1; }
        chmod 644 "$tmp"
    done
    log "已生成 $n 份 scheme 到 $POOL_DIR"
}

# 池模式：按文件名顺序轮到当前 scheme 的下一份
next_from_pool() {
    local cur_md5="" files=() i
    [[ -f "$PADDING_FILE" ]] && cur_md5=$(md5_of "$PADDING_FILE")
    shopt -s nullglob
    files=("$POOL_DIR"/scheme-*.txt)
    shopt -u nullglob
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
        systemctl reload "$SERVICE_NAME" && log "已热加载，现有连接不受影响"
    else
        log "警告：当前 anytls-server 不支持热加载，改为 restart（现有连接会断开）"
        systemctl restart "$SERVICE_NAME"
    fi
}

do_show() {
    if [[ ! -f "$PADDING_FILE" ]]; then
        log "尚未生成 scheme"; return 1
    fi
    echo "# $PADDING_FILE  md5=$(md5_of "$PADDING_FILE")  mode=$(read_conf PADDING_MODE)"
    cat "$PADDING_FILE"
    echo
}

case "${1:-}" in
    gen)      gen_scheme ;;
    validate) [[ -n "${2:-}" ]] || { log "用法：anytls-padding validate <file>"; exit 1; }
              validate_scheme "$2" && log "OK" ;;
    pool)     regen_pool "${2:-5}" ;;
    rotate)   do_rotate ;;
    show)     do_show ;;
    *)        echo "用法: anytls-padding {gen|validate <file>|pool [N]|rotate|show}"; exit 1 ;;
esac
