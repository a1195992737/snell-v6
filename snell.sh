#!/bin/sh
#===============================================================================
#  snell-lite · Snell v6 安装与管理脚本
#  支持 Alpine (OpenRC) / Debian / Ubuntu (systemd)
#
#  用法：sh snell.sh [install|info|port|restart|log [n]|update|network|ipv4|ipv4-on|ipv4-off|uninstall]
#        无参数：未安装则安装，已安装则进入管理菜单
#        安装后可用 `snell` 命令打开菜单
#
#  注意：本脚本不管理防火墙，请自行在系统防火墙与云厂商安全组放行 TCP 端口。
#
#  非交互安装：
#    SB_PORT=443 SB_PSK=xxx SB_NAME=HK SB_NETMODE=ipv4-only SB_NONINTERACTIVE=1 sh snell.sh
#  环境变量：
#    SB_VER=6.0.0        指定内核版本
#    SB_SCRIPT_URL=...   curl|sh 安装 snell 命令时的脚本直链
#    SB_HOST=...         自定义节点地址（IP 或 DDNS 域名，覆盖自动探测）
#    SB_MODE=default     default | unshaped | unsafe-raw（客户端必须一致）
#    SB_NETMODE=dual     dual | prefer-ipv4 | ipv4-only
#    SB_PORT=...         指定监听端口（1-65535）
#    SB_PSK=...          指定 PSK（16 位以上 [A-Za-z0-9._~-]）
#    SB_NAME=...         指定节点名称
#    SB_NONINTERACTIVE=1 非交互模式
#
#  系统级 IPv4 优先：glibc 写 gai.conf；musl(Alpine) 切 Snell 仅IPv4 + sysctl 关 IPv6
#  LXC 容器 /proc/sys 只读时仅能保证 Snell 侧仅 IPv4，系统栈需在宿主机关闭。
#===============================================================================

DIR='/etc/snell'
BIN="$DIR/snell-server"
CONF="$DIR/snell-server.conf"
NODE="$DIR/.node"
LOG="$DIR/snell.log"
CMD='/usr/local/bin/snell'
VER_DEF='6.0.0'
DEFAULT_SCRIPT_URL='https://raw.githubusercontent.com/a1195992737/snell-v6/main/snell.sh'
SCRIPT_URL="${SB_SCRIPT_URL:-$DEFAULT_SCRIPT_URL}"
SB_NONINTERACTIVE="${SB_NONINTERACTIVE:-0}"
SB_PORT="${SB_PORT:-}"
SB_PSK="${SB_PSK:-}"
SB_NAME="${SB_NAME:-}"
SB_HOST="${SB_HOST:-}"
SB_MODE="${SB_MODE:-default}"
SB_NETMODE="${SB_NETMODE:-}"
SB_VER="${SB_VER:-}"

INIT=''
NETMODE='dual'
PORT=''
PSK=''
MODE='default'
NAME=''
PUB_V4=''
PUB_V6=''
SERVER_ADDR=''
TMPDIR_WORK=''

GAI_CONF='/etc/gai.conf'
GAI_BAK="$DIR/gai.conf.bak"
GAI_MARK="$DIR/.gai.managed"
V6_SYSCTL_FILE='/etc/sysctl.d/99-snell-ipv4.conf'
V6_MARK="$DIR/.v6sysctl.managed"

# ---------- 输出样式 ----------
R=$(printf '\033[31;1m'); G=$(printf '\033[32;1m'); Y=$(printf '\033[33;1m')
B=$(printf '\033[36;1m'); W=$(printf '\033[37;1m'); N=$(printf '\033[0m')
info()  { printf '%s\n' "${G}[+]${N} $*"; }
hint()  { printf '%s\n' "${Y}[*]${N} $*"; }
warn()  { printf '%s\n' "${R}[!]${N} $*"; }
die()   { printf '%s\n' "${R}[x]${N} $*"; exit 1; }
hr()    { printf '%s\n' "${B}============================================================${N}"; }
hr2()   { printf '%s\n' "${B}------------------------------------------------------------${N}"; }
title() { printf '\n%s\n' "${B}  $*${N}"; hr2; }

cleanup_tmp() {
    if [ -n "${TMPDIR_WORK:-}" ] && [ -d "$TMPDIR_WORK" ]; then
        rm -rf "$TMPDIR_WORK"
    fi
    TMPDIR_WORK=''
}
trap cleanup_tmp EXIT
trap 'cleanup_tmp; printf "\n"; exit 130' INT TERM

# ---------- 安全与编码助手 ----------
set_var() {
    case "$1" in
        ''|[!A-Za-z_]*|*[!A-Za-z0-9_]*) die "内部错误：非法变量名 $1" ;;
    esac
    _sv_esc=$(printf '%s' "$2" | sed "s/'/'\\\\''/g")
    eval "$1='$_sv_esc'"
}

strip_ctrl() {
    printf '%s' "$1" | tr -d '\r\n'
}

json_escape() {
    printf '%s' "$1" | awk '
        BEGIN { ORS="" }
        {
            if (NR > 1) printf "\\n"
            s = $0
            gsub(/\\/, "\\\\", s)
            gsub(/"/, "\\\"", s)
            gsub(/\t/, "\\t", s)
            gsub(/\r/, "\\r", s)
            gsub(/\b/, "\\b", s)
            gsub(/\f/, "\\f", s)
            printf "%s", s
        }'
}

yaml_quote() {
    printf '%s' "$1" | tr -d '\r\n' | sed 's/\\/\\\\/g; s/"/\\"/g'
}

url_encode() {
    printf '%s' "$1" | LC_ALL=C od -An -tx1 -v | awk '
        BEGIN { ORS="" }
        function hex2dec(s,    n, j, c, idx) {
            n = 0
            for (j = 1; j <= length(s); j++) {
                c = substr(s, j, 1)
                idx = index("0123456789ABCDEF", c) - 1
                n = n * 16 + idx
            }
            return n
        }
        {
            for (i = 1; i <= NF; i++) {
                h = toupper($i)
                b = hex2dec(h)
                if ((b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 46 || b == 95 || b == 126) {
                    printf "%c", b
                } else {
                    printf "%%%s", h
                }
            }
        }'
}

b64_urlsafe() {
    if ! command -v base64 >/dev/null 2>&1; then
        return 1
    fi
    base64 | tr -d '\r\n' | tr '+/' '-_' | tr -d '='
}

# ---------- 环境与依赖 ----------
env_check() {
    [ "$(id -u)" -eq 0 ] || die '请用 root 运行'
    if [ -f /etc/alpine-release ]; then INIT=openrc
    elif command -v systemctl >/dev/null 2>&1; then INIT=systemd
    else die '仅支持 Alpine(OpenRC) 或 systemd (Debian/Ubuntu 等)'; fi
}

arch() {
    case "$(uname -m)" in
        x86_64|amd64)  echo amd64 ;;
        aarch64|arm64) echo aarch64 ;;
        i386|i686)     echo i386 ;;
        *) die "Snell v6 不提供该架构的服务端：$(uname -m)" ;;
    esac
}

get() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --max-time 120 -o "$2" "$1" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T 60 -O "$2" "$1" 2>/dev/null
    else
        return 1
    fi
}

get_text() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --max-time 5 "$1" 2>/dev/null
    elif command -v wget >/dev/null 2>&1; then
        wget -q -T 5 -O - "$1" 2>/dev/null
    else
        return 1
    fi
}

deps() {
    if ! command -v unzip >/dev/null 2>&1; then
        hint '安装 unzip'
        if command -v apk >/dev/null 2>&1; then apk add --no-cache unzip >/dev/null 2>&1
        elif command -v apt-get >/dev/null 2>&1; then
            apt-get update >/dev/null 2>&1
            DEBIAN_FRONTEND=noninteractive apt-get install -y unzip >/dev/null 2>&1
        elif command -v dnf >/dev/null 2>&1; then dnf install -y unzip >/dev/null 2>&1
        elif command -v yum >/dev/null 2>&1; then yum install -y unzip >/dev/null 2>&1
        fi
        command -v unzip >/dev/null 2>&1 || die 'unzip 安装失败'
    fi
    if [ "$INIT" = openrc ]; then
        _apk_need=''
        apk info -e gcompat >/dev/null 2>&1 || _apk_need="$_apk_need gcompat"
        apk info -e libstdc++ >/dev/null 2>&1 || _apk_need="$_apk_need libstdc++"
        if [ -n "$_apk_need" ]; then
            hint "安装 Alpine 运行库:$_apk_need"
            # shellcheck disable=SC2086
            apk add --no-cache $_apk_need >/dev/null 2>&1 || die "安装运行库失败:$_apk_need"
        fi
    fi
    return 0
}

# 下载并校验内核到指定目标路径，使用全局 TMPDIR_WORK 确保中断时自动清理
fetch_core_to() {
    _ver="$1"; _dst="$2"
    _u="https://dl.nssurge.com/snell/snell-server-v${_ver}-linux-$(arch).zip"
    cleanup_tmp
    TMPDIR_WORK=$(mktemp -d) || die 'mktemp 失败'
    hint "下载 $_u"
    get "$_u" "$TMPDIR_WORK/s.zip" || { cleanup_tmp; die '下载失败（版本号或网络问题）'; }
    [ -s "$TMPDIR_WORK/s.zip" ] || { cleanup_tmp; die '下载文件为空'; }
    unzip -tq "$TMPDIR_WORK/s.zip" >/dev/null 2>&1 || { cleanup_tmp; die '压缩包完整性校验失败'; }
    unzip -oq "$TMPDIR_WORK/s.zip" -d "$TMPDIR_WORK" || { cleanup_tmp; die '解压失败'; }
    [ -s "$TMPDIR_WORK/snell-server" ] || { cleanup_tmp; die '压缩包内没有 snell-server'; }
    chmod 755 "$TMPDIR_WORK/snell-server"
    # 烟雾测试：提前暴露缺 gcompat / 架构不匹配 / 无法执行问题
    _out=$("$TMPDIR_WORK/snell-server" --help 2>&1)
    _rc=$?
    if [ "$_rc" -eq 126 ] || [ "$_rc" -eq 127 ] || \
       printf '%s' "$_out" | grep -Eqi 'not found|cannot execute|Exec format error|Error loading shared library|GLIBC_'; then
        cleanup_tmp
        die "snell-server 无法在当前环境运行（$_out）"
    fi
    mv -f "$TMPDIR_WORK/snell-server" "$_dst" || { cleanup_tmp; die '写入内核文件失败'; }
    chmod 755 "$_dst"
    cleanup_tmp
}

rand() { od -An -tx1 -N"$1" /dev/urandom | tr -d ' \n'; }

valid_port() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "$1" -ge 1 ] && [ "$1" -le 65535 ]
}

valid_psk() {
    case "$1" in ''|*[!A-Za-z0-9._~-]*) return 1 ;; esac
    [ ${#1} -ge 16 ] || return 1
}

valid_mode() {
    case "$1" in default|unshaped|unsafe-raw) return 0 ;; *) return 1 ;; esac
}

valid_pos_int() {
    case "$1" in ''|0|*[!0-9]*) return 1 ;; esac
    return 0
}

valid_ipv4() {
    case "$1" in ''|*[!0-9.]*) return 1 ;; esac
    printf '%s\n' "$1" | awk -F. '
        NF != 4 { exit 1 }
        {
            for (i = 1; i <= 4; i++) {
                if ($i == "" || $i + 0 < 0 || $i + 0 > 255) exit 1
                if (length($i) > 1 && substr($i, 1, 1) == "0") exit 1
            }
        }'
}

valid_ipv6() {
    case "$1" in ''|*:*:*) ;; *) return 1 ;; esac
    case "$1" in *[!0-9A-Fa-f:]*) return 1 ;; esac
    return 0
}

ip_for_uri() {
    case "$1" in
        \[*\]) printf '%s' "$1" ;;
        *:*)   printf '[%s]' "$1" ;;
        *)     printf '%s' "$1" ;;
    esac
}

detect_ip() {
    PUB_V4=''
    PUB_V6=''
    SERVER_ADDR=''
    if [ -n "$SB_HOST" ]; then
        SERVER_ADDR=$(strip_ctrl "$SB_HOST")
        SERVER_ADDR=$(printf '%s' "$SERVER_ADDR" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
    fi
    for _url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me; do
        _cand=$(get_text "$_url" | tr -d ' \t\r\n')
        if valid_ipv4 "$_cand"; then PUB_V4="$_cand"; break; fi
    done
    if [ "${NETMODE:-dual}" != 'ipv4-only' ]; then
        for _url in https://api64.ipify.org https://ipv6.icanhazip.com; do
            _cand=$(get_text "$_url" | tr -d ' \t\r\n')
            if valid_ipv6 "$_cand"; then PUB_V6="$_cand"; break; fi
        done
    fi
    if [ -z "$SERVER_ADDR" ]; then
        if [ -n "$PUB_V4" ]; then SERVER_ADDR="$PUB_V4"
        elif [ -n "$PUB_V6" ]; then SERVER_ADDR="$PUB_V6"
        else SERVER_ADDR='<服务器IP>'
        fi
    fi
}

port_in_use() {
    _tp="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -lntu 2>/dev/null | awk -v p="$_tp" '
            NR > 1 && NF >= 5 {
                addr = $5
                sub(/.*:/, "", addr)
                if (addr == p) { found = 1; exit }
            }
            END { exit !found }'
    elif command -v netstat >/dev/null 2>&1; then
        netstat -lntu 2>/dev/null | awk -v p="$_tp" '
            NR > 2 && NF >= 4 {
                addr = $4
                sub(/.*:/, "", addr)
                if (addr == p) { found = 1; exit }
            }
            END { exit !found }'
    else
        return 1
    fi
}

ask() {
    if [ "$SB_NONINTERACTIVE" = '1' ]; then
        set_var "$3" "$2"
        return 0
    fi
    _i=0
    while :; do
        printf '%s %s[%s]%s: ' "${W}$1${N}" "$Y" "$2" "$N"
        IFS= read -r _in <&3 || _in=''
        [ -z "$_in" ] && _in=$2
        if [ -z "$4" ] || "$4" "$_in"; then
            set_var "$3" "$_in"
            return 0
        fi
        _i=$((_i+1)); warn '输入无效，请重试'
        [ "$_i" -ge 5 ] && die '输入错误次数过多'
    done
}

input_params() {
    valid_port "$SB_PORT" || SB_PORT=$(( $(od -An -tu2 -N2 /dev/urandom | tr -d ' \n') % 40000 + 20000 ))
    valid_psk "$SB_PSK" || SB_PSK=$(rand 16)
    valid_mode "$SB_MODE" || SB_MODE='default'
    case "$SB_NETMODE" in dual|prefer-ipv4|ipv4-only) NETMODE="$SB_NETMODE" ;; *) NETMODE='dual' ;; esac
    _def_name="$SB_NAME"
    [ -z "$_def_name" ] && _def_name="Snell-$(hostname 2>/dev/null || echo node)"
    ask 'Snell 监听端口' "$SB_PORT" PORT valid_port
    ask 'Snell PSK(16位以上字母数字)' "$SB_PSK" PSK valid_psk
    ask '节点名称' "$_def_name" NAME ''
    MODE="$SB_MODE"
    port_in_use "$PORT" && warn "端口 $PORT 已被占用，请确认"
    return 0
}

# ---------- 状态读写 ----------
load_conf() {
    [ -s "$CONF" ] || return 1
    PORT=$(sed -n 's/^listen = [^,]*:\([0-9]*\).*/\1/p' "$CONF" | head -n1)
    PSK=$(sed -n 's/^psk = //p' "$CONF" | head -n1)
    MODE=$(sed -n 's/^mode = //p' "$CONF" | head -n1)
    valid_mode "$MODE" || MODE='default'
    return 0
}

# 安全解析 $NODE，不直接 source 执行文件内容
load_node() {
    NAME=''; NETMODE='dual'; _nport=''
    [ -s "$NODE" ] || return 1
    while IFS= read -r _line || [ -n "$_line" ]; do
        case "$_line" in
            NAME=\'*\')
                _val=${_line#NAME=\'}
                _val=${_val%\'}
                NAME=$(printf '%s' "$_val" | sed "s/'\\\\''/'/g")
                ;;
            NETMODE=\'*\')
                _val=${_line#NETMODE=\'}
                NETMODE=${_val%\'}
                ;;
            PORT=\'*\')
                _val=${_line#PORT=\'}
                _nport=${_val%\'}
                ;;
        esac
    done < "$NODE"
    case "$NETMODE" in dual|prefer-ipv4|ipv4-only) ;; *) NETMODE='dual' ;; esac
    [ -z "$PORT" ] && [ -n "$_nport" ] && PORT="$_nport"
    [ -z "$NAME" ] && NAME="Snell-$(hostname 2>/dev/null || echo node)"
    return 0
}

load_state() {
    load_conf || return 1
    load_node || true
    return 0
}

# ---------- 网络模式 ----------
netmode_label() {
    case "$1" in
        prefer-ipv4) printf 'IPv4 优先（双栈监听，出口优先 IPv4）' ;;
        ipv4-only)   printf '仅 IPv4（关闭 IPv6 监听与出口）' ;;
        *)           printf '双栈自动（默认）' ;;
    esac
}

netmode_listen() {
    _m="$1"; _p="$2"
    if [ "$_m" = 'ipv4-only' ]; then
        printf '0.0.0.0:%s' "$_p"
    elif [ -s /proc/net/if_inet6 ]; then
        printf '0.0.0.0:%s,[::]:%s' "$_p" "$_p"
    else
        printf '0.0.0.0:%s' "$_p"
    fi
}

netmode_pref() {
    case "$1" in
        prefer-ipv4) printf 'prefer-ipv4' ;;
        ipv4-only)   printf 'ipv4-only' ;;
        *)           printf 'default' ;;
    esac
}

# ---------- 系统级 IPv4 优先 ----------
# glibc : 写 /etc/gai.conf 的 precedence 规则（仅影响 getaddrinfo 排序）
# musl  : musl 不读 gai.conf，只能通过 sysctl 关闭 IPv6；LXC 容器 /proc/sys 多为只读，
#         此时退化为「仅把 Snell 切 ipv4-only」并明确告知限制，不静默失败。
_libc_is_musl() {
    [ -f /etc/alpine-release ] && return 0
    command -v ldd >/dev/null 2>&1 && ldd --version 2>&1 | grep -qi musl && return 0
    return 1
}

ipv6_is_off() {
    [ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 ] || return 1
    [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" = '1' ]
}

gai_rule_active() {
    [ -f "$GAI_CONF" ] || return 1
    grep -Eq '^[[:space:]]*precedence[[:space:]]+::ffff:0:0/96[[:space:]]+100[[:space:]]*$' "$GAI_CONF" 2>/dev/null
}

write_v6_mark() {
    printf 'prev_netmode=%s\nsysctl=%s\n' "$1" "$2" > "$V6_MARK"
}

# 把已安装的 Snell 强制切为仅 IPv4（关闭系统 IPv6 后 [::] 监听会失败）
_snell_force_ipv4only() {
    load_state || return 0
    NETMODE='ipv4-only'
    write_conf
    svc restart >/dev/null 2>&1
}

# musl 分支：sysctl 关闭系统 IPv6 + 联动 Snell
v6_off_apply() {
    mkdir -p "$DIR" || return 1
    _prev=''
    if [ -e "$V6_MARK" ]; then
        _prev=$(sed -n 's/^prev_netmode=//p' "$V6_MARK" 2>/dev/null | head -n1)
    fi
    if [ -z "$_prev" ]; then
        if [ -s "$NODE" ]; then
            load_node || true
            _prev="${NETMODE:-dual}"
        else
            _prev='dual'
        fi
    fi
    # 联动：Snell 先切仅 IPv4，保证即使系统 IPv6 关不掉，节点也走 IPv4
    _snell_force_ipv4only
    # 尝试关闭系统 IPv6
    _ok=1
    for _k in net.ipv6.conf.all.disable_ipv6 net.ipv6.conf.default.disable_ipv6; do
        sysctl -w "$_k=1" >/dev/null 2>&1 || _ok=0
    done
    write_v6_mark "$_prev" "$_ok"
    if [ "$_ok" -eq 1 ]; then
        mkdir -p "${V6_SYSCTL_FILE%/*}" || true
        cat > "$V6_SYSCTL_FILE" <<EOF
# Managed by snell.sh - musl ignores gai.conf; IPv4 preference via disabling IPv6
net.ipv6.conf.all.disable_ipv6 = 1
net.ipv6.conf.default.disable_ipv6 = 1
EOF
        info "已通过 sysctl 关闭系统 IPv6（$(ipv6_is_off && echo 已生效 || echo 待重启生效)）"
        hint "持久化配置：$V6_SYSCTL_FILE"
    else
        warn 'sysctl 写入失败：LXC 容器通常将 /proc/sys 挂为只读，无法在容器内关闭系统 IPv6。'
        hint 'Snell 已切为仅 IPv4，节点连接不受影响。'
        hint 'curl ip.sb 仍返回 IPv6 由宿主网络栈决定，容器内有解需在宿主机关闭 IPv6。'
    fi
    return 0
}

v6_off_restore() {
    [ -e "$V6_MARK" ] || { hint '系统 IPv6 设置未由本脚本修改'; return 0; }
    _prev=$(sed -n 's/^prev_netmode=//p' "$V6_MARK" 2>/dev/null | head -n1)
    # 兼容旧版脚本可能追加的多行 sysctl= 记录，取最后一条
    _sc=$(sed -n 's/^sysctl=//p' "$V6_MARK" 2>/dev/null | tail -n1)
    case "$_prev" in dual|prefer-ipv4|ipv4-only) ;; *) _prev='dual' ;; esac
    if [ "$_sc" = '1' ]; then
        rm -f "$V6_SYSCTL_FILE"
        for _k in net.ipv6.conf.all.disable_ipv6 net.ipv6.conf.default.disable_ipv6; do
            sysctl -w "$_k=0" >/dev/null 2>&1 || true
        done
        info '已恢复系统 IPv6'
    fi
    if load_state; then
        NETMODE="$_prev"
        write_conf
        svc restart >/dev/null 2>&1
        info "已恢复 Snell 网络模式：$(netmode_label "$NETMODE")"
    fi
    rm -f "$V6_MARK"
}

gai_apply() {
    if _libc_is_musl; then v6_off_apply; return $?; fi
    mkdir -p "$DIR" || return 1
    if [ ! -e "$GAI_MARK" ]; then
        if [ -f "$GAI_CONF" ]; then
            cp -p "$GAI_CONF" "$GAI_BAK" || return 1
            printf 'existed\n' > "$GAI_MARK"
        else
            rm -f "$GAI_BAK"
            printf 'created\n' > "$GAI_MARK"
        fi
    fi
    if grep -Eq '^[[:space:]]*#[[:space:]]*precedence[[:space:]]+::ffff:0:0/96' "$GAI_CONF" 2>/dev/null; then
        sed -i -E 's/^[[:space:]]*#[[:space:]]*(precedence[[:space:]]+::ffff:0:0\/96)/\1/' "$GAI_CONF"
    elif ! gai_rule_active; then
        printf '\n# snell.sh: prefer IPv4 over IPv6\nprecedence ::ffff:0:0/96  100\n' >> "$GAI_CONF"
    fi
    gai_rule_active && info "系统级 IPv4 优先已启用（$GAI_CONF）" || { warn '写入后校验失败，请手动检查 gai.conf'; return 1; }
}

gai_restore() {
    if _libc_is_musl; then v6_off_restore; return $?; fi
    [ -e "$GAI_MARK" ] || { hint '系统 IPv4 优先未由本脚本启用'; return 0; }
    if grep -q '^existed$' "$GAI_MARK" 2>/dev/null && [ -f "$GAI_BAK" ]; then
        cp -p "$GAI_BAK" "$GAI_CONF" || return 1
        info '已恢复原始 /etc/gai.conf'
    else
        rm -f "$GAI_CONF"
        info '已移除 IPv4 优先规则（删除本脚本创建的 gai.conf）'
    fi
    rm -f "$GAI_MARK" "$GAI_BAK"
}

gai_status_text() {
    if _libc_is_musl; then
        if ipv6_is_off; then
            printf '已启用（sysctl 关闭 IPv6）'
        elif [ -e "$V6_MARK" ]; then
            printf 'Snell 已切仅 IPv4；系统 IPv6 关不掉（容器只读）'
        else
            printf '未启用（musl 无 gai.conf，可 sysctl 关闭 IPv6）'
        fi
    elif gai_rule_active; then
        printf '已启用（gai.conf IPv4 优先）'
    else
        printf '未启用（系统默认）'
    fi
}

# ---------- 配置与服务 ----------
write_conf() {
    _l=$(netmode_listen "$NETMODE" "$PORT")
    _p=$(netmode_pref "$NETMODE")
    _safe_name=$(printf '%s' "$NAME" | tr -d '\r\n' | sed "s/'/'\\\\''/g")
    cat > "$CONF" <<EOF
[snell-server]
listen = $_l
psk = $PSK
mode = $MODE
dns-ip-preference = $_p
EOF
    chmod 600 "$CONF"
    {
        printf "NAME='%s'\n" "$_safe_name"
        printf "NETMODE='%s'\n" "$NETMODE"
        printf "PORT='%s'\n" "$PORT"
    } > "$NODE"
    chmod 600 "$NODE"
}

write_service() {
    if [ "$INIT" = openrc ]; then
        [ -f "$LOG" ] || { touch "$LOG" && chmod 600 "$LOG"; }
        cat > /etc/init.d/snell <<EOF
#!/sbin/openrc-run
description="snell v6"
command="$BIN"
command_args="-c $CONF"
command_background="yes"
pidfile="/run/snell.pid"
output_log="$LOG"
error_log="$LOG"
rc_ulimit="-n 65535"
depend() { need net; }
EOF
        chmod +x /etc/init.d/snell
        rc-update add snell default >/dev/null 2>&1
    else
        cat > /etc/systemd/system/snell.service <<EOF
[Unit]
Description=snell v6
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=$BIN -c $CONF
Restart=always
RestartSec=5
LimitNOFILE=65535
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable snell >/dev/null 2>&1
    fi
}

svc() {
    if [ "$INIT" = openrc ]; then rc-service snell "$1" >/dev/null 2>&1
    else systemctl "$1" snell >/dev/null 2>&1; fi
}

running() {
    if [ "$INIT" = openrc ]; then rc-service snell status >/dev/null 2>&1
    else systemctl is-active --quiet snell; fi
}

# ---------- 客户端配置输出 ----------
print_clients() {
    _c_name="$1"; _c_ip="$2"; _c_port="$3"; _c_psk="$4"; _c_mode="$5"
    _uri_ip=$(ip_for_uri "$_c_ip")
    _y_name=$(yaml_quote "$_c_name")
    _y_psk=$(yaml_quote "$_c_psk")
    _j_name=$(json_escape "$_c_name")
    _j_ip=$(json_escape "$_c_ip")
    _j_psk=$(json_escape "$_c_psk")
    _u_name=$(url_encode "$_c_name")

    _surge_extra=''
    [ "$_c_mode" != 'default' ] && _surge_extra=", mode=$_c_mode"

    printf '  %s\n' "${W}Surge（需支持 Snell v6）${N}"
    printf '  %s = snell, %s, %s, psk=%s, version=6%s\n' "$_c_name" "$_c_ip" "$_c_port" "$_c_psk" "$_surge_extra"
    printf '\n  %s\n' "${W}Clash / Mihomo${N}"
    printf '  - {name: "%s", type: snell, server: %s, port: %s, psk: "%s", version: 6, mode: %s, udp: true, reuse: true}\n' \
        "$_y_name" "$_c_ip" "$_c_port" "$_y_psk" "$_c_mode"
    printf '\n  %s\n' "${W}Throne${N}"
    printf '  snell://%s@%s:%s?version=6&mode=%s&reuse=1#%s\n' \
        "$_c_psk" "$_uri_ip" "$_c_port" "$_c_mode" "$_u_name"
    _sb_json=$(printf '{"type":"snell","tag":"%s","server":"%s","server_port":%s,"version":6,"psk":"%s","mode":"%s","reuse":true}' \
        "$_j_name" "$_j_ip" "$_c_port" "$_j_psk" "$_c_mode")
    _v2_json=$(printf '{"ConfigType":13,"CoreType":24,"ConfigVersion":4,"Remarks":"%s","CustomOutboundObj":%s}' \
        "$_j_name" "$_sb_json")
    printf '\n  %s\n' "${W}V2rayN${N}"
    if _v2_b64=$(printf '%s' "$_v2_json" | b64_urlsafe); then
        printf '  v2rayn://snell/%s\n' "$_v2_b64"
    else
        warn '未找到 base64 命令，跳过 V2rayN 链接生成'
    fi
    printf '\n  %s\n' "${W}sing-box（outbound JSON）${N}"
    printf '  %s\n' "$_sb_json"
}

# ---------- 信息展示 ----------
show_info() {
    load_state || { warn '尚未安装'; return 0; }
    detect_ip
    _st='未运行'; running && _st='运行中'
    hr
    printf '  %s\n' "${B}节点概览${N}"
    hr2
    printf '  服务状态 : %s\n' "$_st"
    printf '  监听端口 : %s\n' "$PORT"
    printf '  PSK      : %s\n' "$PSK"
    printf '  协议模式 : %s\n' "$MODE"
    printf '  网络模式 : %s\n' "$(netmode_label "$NETMODE")"
    printf '  IPv4优先 : %s\n' "$(gai_status_text)"
    [ -n "$PUB_V4" ] && printf '  公网 IPv4: %s\n' "$PUB_V4"
    [ -n "$PUB_V6" ] && printf '  公网 IPv6: %s\n' "$PUB_V6"
    [ -n "$SB_HOST" ] && printf '  指定地址 : %s\n' "$SERVER_ADDR"
    hr2
    print_clients "$NAME" "$SERVER_ADDR" "$PORT" "$PSK" "$MODE"
    hr
    hint "请确认系统防火墙与云厂商安全组已放行 TCP $PORT"
}

show_system_ipv4() {
    hr
    printf '  %s\n' "${B}系统级 IPv4 优先${N}"
    hr2
    printf '  当前状态 : %s\n' "$(gai_status_text)"
    if _libc_is_musl; then
        printf '  sysctl   : %s\n' "$V6_SYSCTL_FILE"
    else
        printf '  配置文件 : %s\n' "$GAI_CONF"
    fi
    hr2
    if _libc_is_musl; then
        hint 'musl 不读 gai.conf；启用时会把 Snell 切为仅 IPv4，并尝试 sysctl 关闭系统 IPv6。'
        if ! ipv6_is_off; then
            warn '若处于 LXC 容器，/proc/sys 多为只读，系统 IPv6 可能关不掉。'
            hint '此时 Snell 已仅 IPv4，节点不受影响；curl ip.sb 返回 IPv6 需在宿主机关闭 IPv6。'
        fi
    elif gai_rule_active; then
        hint '已生效：系统会优先用 IPv4 连接同时具备 A/AAAA 记录的域名。'
        hint '验证：curl ip.sb 应返回 IPv4；curl -6 ip.sb 可强制 IPv6 作对照。'
    else
        hint '当前使用系统默认地址选择（多数 glibc 系统 IPv6 优先）。'
    fi
}

# ---------- 安装 / 配置 ----------
do_install() {
    env_check; deps
    input_params
    mkdir -p "$DIR"; chmod 700 "$DIR"
    fetch_core_to "${SB_VER:-$VER_DEF}" "$BIN"
    write_conf; write_service
    svc stop; sleep 1; svc start; sleep 2
    running || { tail -n 20 "$LOG" 2>/dev/null; die '启动失败；可运行 snell-server --help 核对 v6 配置项'; }
    install_cmd
    info '安装完成'
    show_info
}

do_port() {
    env_check; load_state || die '尚未安装'
    _oldp="$PORT"
    SB_PSK="$PSK"
    ask 'Snell 监听端口' "$_oldp" PORT valid_port
    ask 'Snell PSK' "$SB_PSK" PSK valid_psk
    port_in_use "$PORT" && [ "$PORT" != "$_oldp" ] && warn "端口 $PORT 已被占用，请确认"
    write_conf
    svc restart; sleep 2
    running && info '已应用新配置' || die '重启失败，查看 snell log'
    show_info
}

do_network() {
    env_check; load_state || { warn '尚未安装'; return 0; }
    title '网络模式设置'
    printf '  当前模式 : %s\n\n' "$(netmode_label "$NETMODE")"
    printf '  %s1%s) 双栈自动（同时监听 IPv4 + IPv6）\n' "$Y" "$N"
    printf '  %s2%s) IPv4 优先（双栈监听，出口优先 IPv4）\n' "$Y" "$N"
    printf '  %s3%s) 仅 IPv4（关闭 IPv6 监听与出口）\n' "$Y" "$N"
    printf '  %s0%s) 返回\n' "$Y" "$N"
    hr2
    printf '选择: '
    IFS= read -r _c <&3 || _c=0
    case "$_c" in
        1) _new='dual' ;;
        2) _new='prefer-ipv4' ;;
        3) _new='ipv4-only' ;;
        0|'') return 0 ;;
        *) warn '无效选项'; return 1 ;;
    esac
    [ "$_new" = "$NETMODE" ] && { info '模式未变化'; return 0; }
    if [ -e "$V6_MARK" ] && [ "$_new" != 'ipv4-only' ] && ipv6_is_off; then
        warn '当前系统级 IPv6 仍由 snell ipv4-on 关闭，切回双栈前建议先执行 snell ipv4-off'
    fi
    NETMODE="$_new"
    if [ -e "$V6_MARK" ]; then
        _sc=$(sed -n 's/^sysctl=//p' "$V6_MARK" 2>/dev/null | tail -n1)
        write_v6_mark "$NETMODE" "${_sc:-0}"
    fi
    write_conf
    svc restart; sleep 2
    running && info "已切换为: $(netmode_label "$NETMODE")" || warn '重启失败，请查看日志'
}

do_system_ipv4() {
    env_check
    title '系统级 IPv4 优先'
    printf '  当前状态 : %s\n\n' "$(gai_status_text)"
    if _libc_is_musl; then
        printf '  %s1%s) 启用（Snell 切仅IPv4 + sysctl 关闭 IPv6）\n' "$Y" "$N"
        printf '  %s2%s) 恢复原状\n' "$Y" "$N"
    else
        printf '  %s1%s) 启用 IPv4 优先（写入 /etc/gai.conf）\n' "$Y" "$N"
        printf '  %s2%s) 恢复系统默认\n' "$Y" "$N"
    fi
    printf '  %s0%s) 返回\n' "$Y" "$N"
    hr2
    printf '选择: '
    IFS= read -r _c <&3 || _c=0
    case "$_c" in
        1) gai_apply ;;
        2) gai_restore ;;
        0|'') return 0 ;;
        *) warn '无效选项'; return 1 ;;
    esac
    show_system_ipv4
}

do_restart() {
    env_check; [ -s "$CONF" ] || die '尚未安装'
    svc restart; sleep 2
    running && info '已重启' || die '重启失败，查看 snell log'
}

do_log() {
    env_check
    _n="${1:-40}"
    valid_pos_int "$_n" || _n=40
    if [ "$INIT" = openrc ]; then tail -n "$_n" "$LOG" 2>/dev/null || warn '暂无日志'
    else journalctl -u snell -n "$_n" --no-pager; fi
}

do_update() {
    env_check; [ -x "$BIN" ] || die '尚未安装'
    _new_bin="$DIR/snell-server.new.$$"
    fetch_core_to "${SB_VER:-$VER_DEF}" "$_new_bin"
    cp -f "$BIN" "$BIN.bak" || { rm -f "$_new_bin"; die '备份旧内核失败'; }
    mv -f "$_new_bin" "$BIN" || { rm -f "$_new_bin"; die '替换内核失败'; }
    chmod 755 "$BIN"
    svc restart; sleep 2
    if running; then
        rm -f "$BIN.bak"
        info '内核已更新'
    else
        mv -f "$BIN.bak" "$BIN"
        svc restart
        die '新版本启动失败，已回滚'
    fi
}

do_uninstall() {
    env_check
    if [ "$SB_NONINTERACTIVE" != '1' ]; then
        printf '%s' "${R}确认卸载 snell 及全部配置？[y/N]: ${N}"
        IFS= read -r _c <&3 || _c=''
        case "$_c" in y|Y|yes) ;; *) info '已取消'; return 0 ;; esac
    fi
    # 全程离线卸载，不发起网络请求
    gai_restore || true
    svc stop
    if [ "$INIT" = openrc ]; then
        rc-update del snell default >/dev/null 2>&1
        rm -f /etc/init.d/snell
    else
        systemctl disable snell >/dev/null 2>&1
        rm -f /etc/systemd/system/snell.service
        systemctl daemon-reload
    fi
    rm -rf "$DIR"
    info '卸载完成（系统 IPv4 优先设置已清理；防火墙未由本脚本修改）'
    _rm_hint="$CMD"
    [ -e /usr/bin/snell ] && _rm_hint="$_rm_hint /usr/bin/snell"
    hint "快捷命令保留；彻底删除：rm -f $_rm_hint"
}

# ---------- 快捷命令 ----------
install_cmd() {
    _r=$(readlink -f "$0" 2>/dev/null)
    [ "$_r" = "$CMD" ] && return 0
    _t="$CMD.tmp.$$"
    mkdir -p "${CMD%/*}"
    rm -f "$_t"
    if [ -f "$_r" ] && head -n1 "$_r" 2>/dev/null | grep -q '^#!'; then
        cp -f "$_r" "$_t"
    elif [ -n "$SCRIPT_URL" ]; then
        get "$SCRIPT_URL" "$_t"
    fi
    if head -n1 "$_t" 2>/dev/null | grep -q '^#!'; then
        [ -L "$CMD" ] && rm -f "$CMD"
        mv -f "$_t" "$CMD" && chmod 755 "$CMD"
        command -v snell >/dev/null 2>&1 || { cp -f "$CMD" /usr/bin/snell && chmod 755 /usr/bin/snell; }
        info '已安装快捷命令：snell'
    else
        rm -f "$_t"
        warn '未能安装 snell 命令：请先保存脚本再执行 sh snell.sh，或设置 SB_SCRIPT_URL'
    fi
}

selfheal() {
    [ "$(id -u)" -eq 0 ] && [ ! -x "$CMD" ] && [ -s "$CONF" ] && install_cmd >/dev/null 2>&1
    return 0
}

menu() {
    while :; do
        printf '\n'
        hr
        printf '  %sSnell v6 管理菜单%s\n' "${B}${W}" "$N"
        hr2
        printf '  %s1%s) 查看节点       %s2%s) 改端口/PSK    %s3%s) 重启服务\n' "$Y" "$N" "$Y" "$N" "$Y" "$N"
        printf '  %s4%s) 查看日志       %s5%s) 更新内核      %s6%s) 网络模式\n' "$Y" "$N" "$Y" "$N" "$Y" "$N"
        printf '  %s7%s) IPv4优先       %s8%s) 卸载          %s0%s) 退出\n' "$Y" "$N" "$Y" "$N" "$Y" "$N"
        hr2
        printf '选择: '
        IFS= read -r _c <&3 || _c=0
        case "$_c" in
            1) show_info ;;
            2) do_port ;;
            3) do_restart ;;
            4) do_log ;;
            5) do_update ;;
            6) do_network ;;
            7) do_system_ipv4 ;;
            8) do_uninstall; exit 0 ;;
            0|'') exit 0 ;;
            *) warn '无效选项' ;;
        esac
    done
}

# ---------- 入口 ----------
if ( : </dev/tty ) 2>/dev/null; then exec 3</dev/tty; else exec 3<&0; fi

A=${1:-auto}
env_check
[ "$A" = install ] || [ "$A" = uninstall ] || selfheal
case "$A" in
    install)   do_install ;;
    info)      show_info ;;
    port)      do_port ;;
    restart)   do_restart ;;
    log)       do_log "$2" ;;
    update)    do_update ;;
    network)   do_network ;;
    ipv4)      do_system_ipv4 ;;
    ipv4-on)   env_check; gai_apply; show_system_ipv4 ;;
    ipv4-off)  env_check; gai_restore; show_system_ipv4 ;;
    uninstall) do_uninstall ;;
    auto)
        if [ -s "$CONF" ]; then env_check; show_info
        else do_install; fi
        [ "$SB_NONINTERACTIVE" = '1' ] || menu
        ;;
    *) echo "用法: snell [install|info|port|restart|log [n]|update|network|ipv4|ipv4-on|ipv4-off|uninstall]"; exit 1 ;;
esac
