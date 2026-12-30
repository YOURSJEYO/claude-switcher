#!/bin/bash
# Claude 保镖 (参考模板) —— 安装程序会把 __HOME__ / __PROXY_MODE__ 替换为实际值后安装
# 作用: 代理(内核或TUN)离线时,自动关闭 Claude(桌面版与 Claude Code CLI),杜绝裸连重试
LOG="__HOME__/Library/Logs/claude-bodyguard.log"
MODE="__PROXY_MODE__"
HOME_DIR="__HOME__"

# 安装用户 UID: root 守护从 __HOME__ 属主推导,只处理该用户的 CLI 进程。
# 推导失败宁可不杀,也不按进程名全系统扫描(避免误伤其他用户与 claude-switcher 自身)。
if [ "$(id -u)" -eq 0 ]; then
    INSTALL_UID=$(stat -f %u "$HOME_DIR" 2>/dev/null || id -u "${HOME_DIR##*/}" 2>/dev/null)
else
    INSTALL_UID=$(id -u)
fi

ok=1

# ClashX / Pro / Meta 共用 .../Contents/MacOS/ClashX 主进程路径。
clashx_alive() {
    pgrep -f '/Contents/MacOS/ClashX' >/dev/null 2>&1 \
        || pgrep -x ClashX >/dev/null 2>&1 \
        || pgrep -x 'ClashX Pro' >/dev/null 2>&1 \
        || pgrep -x 'ClashX Meta' >/dev/null 2>&1
}

# Clash Party(原 Mihomo Party)通过 Contents/Resources/sidecar/mihomo* 拉起内核;
# 不匹配常驻 root helper party.mihomo.helper,避免退出客户端后误判在线。
clash_party_alive() {
    pgrep -f '/Contents/Resources/sidecar/mihomo' >/dev/null 2>&1 \
        || pgrep -f '/tmp/mihomo-party-.*\.sock' >/dev/null 2>&1 \
        || pgrep -f '/Application Support/mihomo-party/work' >/dev/null 2>&1
}

# sing-box 的 TUN 地址与 DNS Fake-IP 池相互独立。仅查询系统状态，不发探测包。
# 与另一份同名函数保持一致，root 保镖不能 source 用户可写的核心脚本。
sing_box_tun() {
    local interfaces="$1" pids sockets dev dst route_info
    [[ "$interfaces" == *utun* ]] || return 1
    pids=$(pgrep -x sing-box 2>/dev/null) || return 1
    [ -n "$pids" ] || return 1
    # Darwin 的 utunN 对应内核控制套接字 unit N+1。兼容 pid 和 process:pid 两种列名。
    sockets=$(netstat -anv -f systm 2>/dev/null) || return 1
    dev=$(awk -v pids="$pids" '
        BEGIN { n=split(pids, ids, "\n"); for (i=1; i<=n; i++) owner[ids[i]]=1 }
        $1=="Proto" {
            pid=0
            for (i=1; i<=NF; i++) if ($i=="pid" || $i=="process:pid") pid=i
        }
        $1=="kctl" && pid && $NF=="com.apple.net.utun_control" {
            id=$pid; sub(/^.*:/, "", id)
            unit=$(NF-2)
            if (id ~ /^[1-9][0-9]*$/ && (id in owner) && unit ~ /^[1-9][0-9]*$/)
                print "utun" (unit-1)
        }' <<< "$sockets")
    [[ "$dev" =~ ^utun[0-9]+$ ]] || return 1
    awk -v dev="$dev:" '
        /^[^[:space:]]/ {
            up=($1==dev && /[<,]UP[,>]/ && /[<,]POINTOPOINT[,>]/ && /[<,]RUNNING[,>]/)
        }
        up && $1=="inet" && $2!="0.0.0.0" { found=1 }
        END { exit !found }' <<< "$interfaces" || return 1
    # 两个 IPv4 半区都要走同一接口，避免把空闲的 utun 当成接管默认路由。
    for dst in 9.9.9.9 149.112.112.112; do
        route_info=$(route -n get -inet "$dst" 2>/dev/null) || return 1
        awk -v dev="$dev" '
            $1=="interface:" { iface=$2 }
            $1=="flags:" { up=($0 ~ /[<,]UP[,>]/ && $0 !~ /REJECT|BLACKHOLE/) }
            END { exit !(iface==dev && up) }' <<< "$route_info" || return 1
    done
    printf '%s\n' "$dev"
}

interfaces=$(ifconfig 2>/dev/null) || ok=0
if ! grep -q 'inet 198\.18\.' <<< "$interfaces"; then
    [ "$MODE" = "sing-box" ] && sing_box_tun "$interfaces" >/dev/null || ok=0
fi

# 内核在线判定:按安装时识别的客户端分派
case "$MODE" in
    clash-verge)
        pgrep -f verge-mihomo >/dev/null 2>&1 || ok=0 ;;
    clash-party)
        clash_party_alive || ok=0 ;;
    flclash)
        { pgrep -f FlClashCore >/dev/null 2>&1 || pgrep -x FlClash >/dev/null 2>&1; } || ok=0 ;;
    bettbox)
        { pgrep -f BettboxCore >/dev/null 2>&1 || pgrep -x Bettbox >/dev/null 2>&1; } || ok=0 ;;
    shadowrocket)
        # launchd 环境下 scutil 可能查不到 VPN 行,查不到时以 TUN 判定为准(避免误杀)
        nc=$(scutil --nc list 2>/dev/null)
        if echo "$nc" | grep -q 'com.liguangming.Shadowrocket'; then
            echo "$nc" | grep 'com.liguangming.Shadowrocket' | grep -q '(Connected)' || ok=0
        fi ;;
    sing-box)
        pgrep -f sing-box >/dev/null 2>&1 || ok=0 ;;
    clashx)
        clashx_alive || ok=0 ;;
    surge)
        pgrep -f Surge >/dev/null 2>&1 || ok=0 ;;
    auto)
        : ;;  # auto 模式只查 TUN
    *)
        pgrep -f verge-mihomo >/dev/null 2>&1 || ok=0 ;;
esac

# Claude Code CLI 进程: native claude/claude.exe 与 npm/bun 的 @anthropic-ai/claude-code。
# 过滤思路与 core/claude-switch.sh 的 cli_pids 一致: 先按安装用户 UID 圈定,再看进程名/CLI 入口参数。
cli_pids() {
    [ -n "$INSTALL_UID" ] || return 0
    ps -axo pid=,uid=,comm=,args= | awk -v uid="$INSTALL_UID" '
        $2 == uid && ($3 ~ /(^|\/)(claude|claude\.exe)$/ ||
        ($3 ~ /(^|\/)(node|bun)$/ && $5 ~ /(^|\/)@anthropic-ai\/claude-code\/(bin\/claude(\.exe)?|cli\.js)$/)) { print $1 }'
}

if [ "$ok" -eq 0 ]; then
    if pgrep -f '/Applications/Claude.app/Contents/MacOS/Claude' >/dev/null 2>&1; then
        pkill -f '/Applications/Claude.app/Contents/MacOS/Claude'
        echo "$(date '+%Y-%m-%d %H:%M:%S') 代理离线(内核或TUN丢失),已自动关闭 Claude" >>"$LOG"
    fi
    pids=$(cli_pids)
    if [ -n "$pids" ]; then
        kill -TERM $pids 2>/dev/null
        echo "$(date '+%Y-%m-%d %H:%M:%S') 代理离线(内核或TUN丢失),已自动关闭 Claude Code CLI" >>"$LOG"
    fi
fi
