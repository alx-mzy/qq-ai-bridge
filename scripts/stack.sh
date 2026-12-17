#!/system/bin/sh
# stack.sh — QQ AI 栈的单一守护入口（Android root / KernelSU 模块内运行）。
#
# 为什么要有它：
#   1) /data 是 nodev 挂载，裸 chroot 里 /dev/null、/dev/urandom 不可用、/proc 为空；
#      必须在私有挂载命名空间里补 /dev /proc /sys /dev/shm，整套服务才有正常内核视图。
#   2) 这套栈原来靠 Eta 后台任务持有，Eta 一被回收全栈消失；守护器让它开机自启、崩了自愈。
#
# 用法: stack.sh check|status|selftest|vnc|vnc-off|fit|res|clip|type|key|guard|oom|up|down|restart|watch|logs|logs-clean|log-mode
#   check     只读：组件是否在跑、端口是否在听，不改任何东西
#   status    同上，输出 JSON
#   selftest  在一次性命名空间里验证 chroot 能拿到 /proc、/dev/urandom、/dev/null
#   up        幂等启动：守护进程不在就拉起，在跑的直接接管
#   down      停止本栈全部组件与守护进程
#   watch     守护主循环（由 up 派生，通常不手工调用）
set -u
PATH=/system/bin:/system/xbin:/data/adb/ksu/bin:/data/adb/magisk:/usr/bin:/bin
export PATH LC_ALL=C
unset ENV

MODDIR=${0%/*}
MODDIR=${MODDIR%/*}
DATA=${QQAI_DATA:-/data/adb/qq_ai_bridge}
CONF=$DATA/qqbridge.conf
STATE=$DATA/state
LOGDIR=$STATE/logs
NSPID=$STATE/stack.pid
SELF=$MODDIR/scripts/stack.sh

# 旧版把配置和 state 放在模块目录里；刷入更新会整目录替换，所以数据一律放模块外。
# 这里做一次性搬运，搬完模块目录里的副本下次刷入就随它消失，不影响已有数据。
migrate_legacy() {
    [ -d "$DATA" ] || mkdir -p "$DATA" 2>/dev/null
    if [ -f "$MODDIR/scripts/qqbridge.conf" ] && [ ! -f "$CONF" ]; then
        cp -p "$MODDIR/scripts/qqbridge.conf" "$CONF" 2>/dev/null && chmod 600 "$CONF" 2>/dev/null
    fi
    if [ -d "$MODDIR/state" ] && [ ! -d "$STATE" ]; then
        cp -a "$MODDIR/state" "$STATE" 2>/dev/null || cp -r "$MODDIR/state" "$STATE" 2>/dev/null
    fi
    [ -d "$STATE" ] || mkdir -p "$STATE" 2>/dev/null
    chmod 700 "$STATE" 2>/dev/null
}


ROOTFS=
WS=$DATA/workspace
GUEST_QQ=/workspace/openqq
GUEST_AB=/opt/astrbot
GUEST_WEB=/opt/qqbridge-web/vnc
GUEST_PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

load_conf() {
    [ -f "$CONF" ] && [ ! -L "$CONF" ] || return 0
    [ "$(wc -c < "$CONF" 2>/dev/null || echo 99999)" -le 2048 ] || return 0
    while IFS= read -r line; do
        case $line in ''|'#'*) continue;; esac
        k=${line%%=*}; v=${line#*=}
        case $k in
            rootfs) case $v in /*) ;; *) continue;; esac
                    case $v in */../*|*/..) continue;; esac
                    ROOTFS=$v ;;
            workspace) case $v in /*) WS=$v;; esac ;;
            openqq_dir) case $v in /*) GUEST_QQ=$v;; esac ;;
            astrbot_dir) case $v in /*) GUEST_AB=$v;; esac ;;
        esac
    done < "$CONF"
}

say() { printf '%s\n' "$*"; }
# 日志开关：$STATE/log-off 存在就完全不写（脚本自己的记录与组件输出都停）。
logging_on() { [ ! -f "$STATE/log-off" ]; }

# 组件输出要不要写文件：关日志时置空，命令里的 >> 目标为空会报错，所以用 /dev/null
guest_log() { if logging_on; then printf '/tmp/%s' "$1"; else printf '/dev/null'; fi; }

# 宿主侧日志目标：关日志时指向 /dev/null（供 daemon 这类重定向用）
host_log() { if logging_on; then printf '%s/%s' "$LOGDIR" "$1"; else printf '/dev/null'; fi; }

log() {
    logging_on || return 0
    [ -d "$LOGDIR" ] || mkdir -p "$LOGDIR" 2>/dev/null
    printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOGDIR/stack.log" 2>/dev/null
    sz=$(wc -c < "$LOGDIR/stack.log" 2>/dev/null || echo 0)
    [ "${sz:-0}" -gt 524288 ] && mv -f "$LOGDIR/stack.log" "$LOGDIR/stack.log.1" 2>/dev/null
    return 0
}

# ---------- 组件识别 ----------
# 逐进程读 /proc/<pid>/cmdline 要 fork 一次 tr；这台机器上千个进程，一次完整扫描要 14 秒，
# 而守护循环每 30 秒扫一次——那样光扫描就吃 5% CPU。改成一次 ps 取全量（约 50ms），
# 解析失败才回退到逐进程读。
XVFB_PIDS=; OPENQQ_PIDS=; QQ_PIDS=; AB_PIDS=; SUP_PIDS=; VNC_PIDS=; WSK_PIDS=

_scan_proc() {
    for d in /proc/[0-9]*; do
        [ -r "$d/cmdline" ] || continue
        _cl=$(tr '\0' ' ' < "$d/cmdline" 2>/dev/null) || continue
        [ -n "$_cl" ] || continue
        classify "${d##*/}" "$_cl"
    done
}

classify() { # classify <pid> <cmdline>
    case $2 in
        # 特征串用完整路径，避免把"命令行里只是提到 stack.sh"的进程（比如 grep、诊断脚本）误判成守护，
        # 之前用 "/stack.sh watch" 就因此把调用者自己强杀过。
        *"$SELF watch"*)              SUP_PIDS="$SUP_PIDS $1" ;;
        *"Xvfb :99"*)                XVFB_PIDS="$XVFB_PIDS $1" ;;
        *"src/main.mjs start"*)      OPENQQ_PIDS="$OPENQQ_PIDS $1" ;;
        *".venv/bin/astrbot run"*)   AB_PIDS="$AB_PIDS $1" ;;
        # Linux QQ 的 argv[0] 会被原生 bootstrap 改写成 "qq"，在不同命名空间里 ps 有时给全路径、
        # 有时只给 "qq --no-sandbox"；所以用子串 + /proc/<pid>/comm 双重确认，并排除 --type= 的子进程。
        *"qq --no-sandbox"*)
            case $2 in
                *"--type="*) ;;
                *) [ "$(cat "/proc/$1/comm" 2>/dev/null)" = "qq" ] && QQ_PIDS="$QQ_PIDS $1" ;;
            esac ;;
        *"x11vnc -display :99"*)     VNC_PIDS="$VNC_PIDS $1" ;;
        *"websockify"*"6080"*)       WSK_PIDS="$WSK_PIDS $1" ;;
    esac
}

scan_pids() {
    XVFB_PIDS=; OPENQQ_PIDS=; QQ_PIDS=; AB_PIDS=; SUP_PIDS=; VNC_PIDS=; WSK_PIDS=
    _ps=$(ps -A -o pid=,args= 2>/dev/null)
    if [ -z "$_ps" ]; then _scan_proc; return 0; fi
    _tmp=$STATE/.ps.$$
    printf '%s\n' "$_ps" > "$_tmp" 2>/dev/null || { _scan_proc; return 0; }
    while read -r _p _rest; do
        case $_p in ''|*[!0-9]*) continue;; esac
        [ -n "$_rest" ] || continue
        # 调用者自己的命令行里也可能出现特征串（比如 ps|grep），绝不能把自己算成守护进程
        case $_p in "$$"|"$PPID") continue;; esac
        classify "$_p" "$_rest"
    done < "$_tmp"
    rm -f "$_tmp" 2>/dev/null
}
# 内存占用：先用一次 ps 挑出各组件（含 QQ 的渲染/zygote 子进程）的 pid，
# 再逐个读 /proc/<pid>/statm 换成 KB——ps 的 rss 列会被玩具箱写成 "201m" 这种，不能直接算。
_PAGE_KB=$(getconf PAGESIZE 2>/dev/null)
case $_PAGE_KB in ''|*[!0-9]*) _PAGE_KB=4096 ;; esac
_PAGE_KB=$((_PAGE_KB / 1024))
# 内存：以已知的四个主进程为根，沿 /proc/<pid>/stat 的 ppid 找所有子进程，
# 逐个读 /proc/<pid>/statm 的常驻页数。/root 由 MEM_ROOTS 传入（"q:pid a:pid ..."）。
mem_all() {
    awk -v pg="$_PAGE_KB" -v roots="$MEM_ROOTS" '
        BEGIN {
            n = split(roots, rr, " ")
            for (i = 1; i <= n; i++) {
                split(rr[i], pp, ":")
                if (pp[2] != "") kind_of[pp[2]] = pp[1]
            }
        }
        {
            pid = $1
            z = index($0, ") ")
            if (z == 0) next
            split(substr($0, z + 2), a, " ")
            par[pid] = a[2]
            seen[pid] = 1
        }
        END {
            for (pid in seen) {
                k = ""; p = pid
                for (lv = 0; lv < 8 && p != "" && p != 0; lv++) {
                    if (p in kind_of) { k = kind_of[p]; break }
                    p = par[p]
                }
                if (k == "") continue
                f = "/proc/" pid "/statm"
                if ((getline ln < f) > 0) {
                    split(ln, a, " ")
                    s[k] += int(a[2] * pg)
                }
                close(f)
            }
            printf "%d %d %d %d\n", s["q"], s["a"], s["o"], s["x"]
        }
    ' /proc/[0-9]*/stat 2>/dev/null
}

pid_xvfb()    { printf '%s' "${XVFB_PIDS# }"; }
pid_openqq()  { printf '%s' "${OPENQQ_PIDS# }"; }
pid_qq()      { printf '%s' "${QQ_PIDS# }"; }
pid_astrbot() { printf '%s' "${AB_PIDS# }"; }
pid_super()   { printf '%s' "${SUP_PIDS# }"; }
pid_vnc()     { printf '%s' "${VNC_PIDS# }"; }
pid_wsk()     { printf '%s' "${WSK_PIDS# }"; }

# ---------- 端口：/proc/net/tcp{,6} 的 0x 十六进制，状态 0A=LISTEN ----------
# 6185=0x1829  6199=0x1837  3001=0x0BB9  3425=0x0D61  5900=0x170C  17860=0x45C4
listening() {
    _p=$1
    for f in /proc/net/tcp /proc/net/tcp6; do
        [ -r "$f" ] || continue
        while read -r _sl _local _rem _st _rest; do
            case $_local in *":$_p") [ "$_st" = "0A" ] && return 0;; esac
        done < "$f"
    done
    return 1
}
port_openqq_ws()   { listening 0BB9; }
port_astrbot_ws()  { listening 1837; }
port_astrbot_web() { listening 1829; }
port_vnc()         { listening 170C; }

st() { [ -n "$1" ] && printf running || printf stopped; }

report() {
    scan_pids
    xvfb=$(pid_xvfb); oq=$(pid_openqq); qq=$(pid_qq); ab=$(pid_astrbot)
    # 结果先写文件再用一条 read 读回来：busybox ash 里 $(...) 直接吃管道输出
    # 偶发丢首字段（踩了很久），文件 IO 不受影响
    _arg=${1:-text}
    MEM_ROOTS=
    for _p in $xvfb; do MEM_ROOTS="$MEM_ROOTS x:$_p"; done
    for _p in $oq;   do MEM_ROOTS="$MEM_ROOTS o:$_p"; done
    for _p in $qq;   do MEM_ROOTS="$MEM_ROOTS q:$_p"; done
    for _p in $ab;   do MEM_ROOTS="$MEM_ROOTS a:$_p"; done
    _mf=$STATE/.mem.$$
    mem_all > "$_mf" 2>/dev/null
    IFS=' ' read -r _mqq _mab _moq _mxv < "$_mf"
    rm -f "$_mf" 2>/dev/null
    case $_mqq in ''|*[!0-9]*) _mqq=0 ;; esac
    case $_mab in ''|*[!0-9]*) _mab=0 ;; esac
    case $_moq in ''|*[!0-9]*) _moq=0 ;; esac
    case $_mxv in ''|*[!0-9]*) _mxv=0 ;; esac
    if [ "$_arg" = json ]; then
        printf '{"rootfs_configured":%s,"supervisor":%s,"components":{' \
            "$([ -n "$ROOTFS" ] && [ -d "$ROOTFS" ] && echo true || echo false)" \
            "$([ -n "$(pid_super)" ] && echo true || echo false)"
        printf '"xvfb":"%s","openqq":"%s","qq":"%s","astrbot":"%s"},' \
            "$(st "$xvfb")" "$(st "$oq")" "$(st "$qq")" "$(st "$ab")"
        printf '"ports":{"openqq_ws":%s,"astrbot_ws":%s,"astrbot_web":%s,"vnc":%s},' \
            "$(port_openqq_ws && echo true || echo false)" "$(port_astrbot_ws && echo true || echo false)" \
            "$(port_astrbot_web && echo true || echo false)" \
            "$(port_vnc && echo true || echo false)"
        printf '"pids":{"xvfb":"%s","openqq":"%s","qq":"%s","astrbot":"%s"},' "$xvfb" "$oq" "$qq" "$ab"
        printf '"mem":{"total_kb":%s,"qq_kb":%s,"astrbot_kb":%s,"openqq_kb":%s,"xvfb_kb":%s},' \
            "$((_mqq + _mab + _moq + _mxv))" "$_mqq" "$_mab" "$_moq" "$_mxv"
        printf '"desk":"%s"}\n' "$(desk_res)"
        return 0
    fi
    say "rootfs      ${ROOTFS:-<未配置>}"
    say "守护进程    $([ -n "$(pid_super)" ] && echo running || echo stopped)"
    say "Xvfb        $(st "$xvfb")  ${xvfb:-(pid -)}"
    say "OpenQQ      $(st "$oq")  ${oq:-(pid -)}"
    say "Linux QQ    $(st "$qq")  ${qq:-(pid -)}"
    say "AstrBot     $(st "$ab")  ${ab:-(pid -)}"
    port_openqq_ws   && say "端口 3001   ws 就绪" || say "端口 3001   ws 未监听"
    port_astrbot_ws  && say "端口 6199   反向 ws 就绪" || say "端口 6199   反向 ws 未监听"
    port_astrbot_web && say "端口 6185   WebUI 就绪" || say "端口 6185   WebUI 未监听"
    say "内存 RSS    约 $(((_mqq + _mab + _moq + _mxv) / 1024))MB（QQ $((_mqq / 1024))MB / AstrBot $((_mab / 1024))MB / OpenQQ $((_moq / 1024))MB）"
}

# ---------- 命名空间与挂载 ----------
# 判断"挂好了没有"不能用挂载表的路径文本：/data/user/0/<pkg> 是 /data/data/<pkg> 的软链，
# 表里记的是解析后的路径，按原字符串 grep 永远查不到。改成看实际效果。
ns_proc_ok()    { _n=$(ls "$ROOTFS/proc" 2>/dev/null | wc -l); [ "${_n:-0}" -gt 100 ]; }
ns_devnull_ok() { chroot "$ROOTFS" /bin/sh -c 'PATH=/usr/bin:/bin; : > /dev/null' 2>/dev/null; }
ns_sys_ok()     { chroot "$ROOTFS" /bin/sh -c 'PATH=/usr/bin:/bin; [ -d /sys/class ]' 2>/dev/null; }
ns_shm_ok()     { [ "$(stat -c %a "$ROOTFS/dev/shm" 2>/dev/null)" = "1777" ]; }
ns_ws_ok()      { chroot "$ROOTFS" /bin/sh -c 'PATH=/usr/bin:/bin; [ -x /workspace/openqq/src/main.mjs ] || [ -f /workspace/openqq/package.json ]' 2>/dev/null; }

ns_dir_mounted() { chroot "$ROOTFS" /bin/sh -c "PATH=/usr/bin:/bin; [ -d $1 ]" 2>/dev/null; }

setup_ns() { # 只在私有挂载命名空间里调用
    [ -n "$ROOTFS" ] && [ -d "$ROOTFS" ] || { log "error: rootfs 未配置"; return 1; }
    for d in proc sys dev dev/shm tmp; do mkdir -p "$ROOTFS/$d" 2>/dev/null; done
    ns_proc_ok || mount -t proc proc "$ROOTFS/proc" 2>/dev/null
    ns_sys_ok  || mount --bind /sys "$ROOTFS/sys" 2>/dev/null
    ns_devnull_ok || mount --bind /dev "$ROOTFS/dev" 2>/dev/null
    # Chromium 内核（Linux QQ）强依赖 /dev/shm，缺了直接 FATAL 退出。
    # 这台的宿主 /dev/shm 全看运气：开机时可能压根没有这个目录，而 bind /dev 之后
    # 我们之前在 rootfs 里建的 dev/shm 会被遮住。所以不依赖宿主，直接挂一份私有 tmpfs。
    # bind /dev 会把先前在 rootfs 里建好的 dev/shm 目录"遮住"（宿主可能压根没有这个目录），
    # 所以绑定之后必须重新建一次挂载点，否则 mount/chmod 全是 ENOENT。
    mkdir -p "$ROOTFS/dev/shm" 2>/dev/null
    if mount -t tmpfs -o size=512m tmpfs "$ROOTFS/dev/shm" 2>/dev/null; then
        :
    else
        log "warn: /dev/shm tmpfs 挂载失败"
    fi
    chmod 1777 "$ROOTFS/dev/shm" 2>/dev/null
    [ "$(stat -c %a "$ROOTFS/dev/shm" 2>/dev/null)" = "1777" ] || chmod 1777 "$ROOTFS/dev/shm" 2>/dev/null
    log "dev/shm 就绪：权限 $(stat -c %a "$ROOTFS/dev/shm" 2>/dev/null || echo unknown)（每轮会复查）"
    # /workspace 是宿主目录的 bind mount（不在 rootfs 本体里）：不挂进来 OpenQQ 根本没有代码。
    mkdir -p "$ROOTFS/workspace" "$ROOTFS/data/local/tmp" 2>/dev/null
    if [ -n "$WS" ] && [ -d "$WS" ] && ! ns_ws_ok; then
        mount --bind "$WS" "$ROOTFS/workspace" 2>/dev/null
    fi
    # WebUI 的桌面页（noVNC）在模块目录里，chroot 看不到，挂到固定路径给 websockify 用
    mkdir -p "$ROOTFS/opt/qqbridge-web" 2>/dev/null
    if [ -d "$MODDIR/webroot" ]; then
        mount --bind "$MODDIR/webroot" "$ROOTFS/opt/qqbridge-web" 2>/dev/null
    fi
    ns_dir_mounted /data/local/tmp || mount --bind /data/local/tmp "$ROOTFS/data/local/tmp" 2>/dev/null
    if ns_proc_ok && ns_devnull_ok && ns_sys_ok && ns_ws_ok && ns_shm_ok; then
        log "命名空间就绪：/proc $(ls "$ROOTFS/proc" 2>/dev/null | wc -l) 项、/dev/null 可写、/dev/shm 可写、/workspace 已挂"
        return 0
    fi
    log "error: 命名空间准备失败（proc=$(ns_proc_ok && echo ok || echo bad) devnull=$(ns_devnull_ok && echo ok || echo bad) shm=$(ns_shm_ok && echo ok || echo bad) workspace=$(ns_ws_ok && echo ok || echo bad)）"
    return 1
}

guest_run() { # guest_run <工作目录> <命令>
    # 不能把宿主环境原样带进 guest：TMPDIR 会指到 Android 的应用缓存目录，
    # 在 chroot 里根本不存在，node 的 mkdtemp 会 ENOENT 直接起不来。
    chroot "$ROOTFS" /bin/sh -c "export PATH=$GUEST_PATH TMPDIR=/tmp; unset TEMP TMP; cd $1 || exit 1; exec $2" >/dev/null 2>&1 &
}

prep_qq_runtime() {
    mkdir -p "$ROOTFS/tmp/runtime-qqbot" 2>/dev/null
    chown qqbot:qqbot "$ROOTFS/tmp/runtime-qqbot" 2>/dev/null
    chmod 700 "$ROOTFS/tmp/runtime-qqbot" 2>/dev/null
}

# 自动算桌面尺寸：目标是"桌面比例 = 手机竖屏比例"，这样整块缩放进手机后没有大留白。
# 宽度取约 2× dp 宽（缩放因子 0.5，字够大又不糊）；换台手机也能自己算出来。
# 失败就退回 1280x800，绝不因为探测不到就不启动。
detect_desk_res() {
    _size=
    _sz=$(wm size 2>/dev/null)
    _ov=$(printf '%s\n' "$_sz" | sed -n 's/.*Override size: *\([0-9]\{3,\}\)x\([0-9]\{3,\}\).*/\1x\2/p' | head -1)
    _ph=$(printf '%s\n' "$_sz" | sed -n 's/.*Physical size: *\([0-9]\{3,\}\)x\([0-9]\{3,\}\).*/\1x\2/p' | head -1)
    _size=${_ov:-$_ph}
    [ -n "$_size" ] || { printf '1280x800'; return 0; }
    _w=${_size%x*}; _h=${_size#*x}
    # 统一成竖屏（宽 < 高）：横屏报告出的尺寸也要能算
    if [ "$_w" -gt "$_h" ]; then _t=$_w; _w=$_h; _h=$_t; fi
    _d=$(wm density 2>/dev/null | sed -n 's/.*Override density: *\([0-9]\{2,\}\).*/\1/p' | head -1)
    [ -n "$_d" ] || _d=$(wm density 2>/dev/null | sed -n 's/.*Physical density: *\([0-9]\{2,\}\).*/\1/p' | head -1)
    [ -n "$_d" ] && [ "$_d" -ge 120 ] || _d=480
    _dp=$(( _w * 160 / _d ))
    [ "$_dp" -ge 320 ] || _dp=320
    _tw=$(( _dp * 2 ))
    [ "$_tw" -ge 640 ] || _tw=640
    [ "$_tw" -le 1200 ] || _tw=1200
    # 比例要贴合"面板里真正留给画面的那块"，不是整块屏幕：
    # 顶栏工具条 + 状态栏/安全区大约吃掉 100dp 高，不减掉它画面就按高度缩放，
    # 左右各留一条，或者反过来把 QQ 内容裁掉。100 是估算，差几十 dp 只是几十像素留白。
    _avail=$(( _h - 100 * _d / 160 ))
    [ "$_avail" -ge 320 ] || _avail=320
    _th=$(( _tw * _avail / _w ))
    [ "$_th" -ge 320 ] || _th=320
    [ "$_th" -le 2400 ] || _th=2400
    printf '%sx%s' "$_tw" "$_th"
}

# 桌面尺寸（state/desk-res，形如 720x1560）。有手写值就用它，否则按手机自动算。默认 1280x800。
# 手机竖屏视口约 0.45:1，1280x800（1.6:1）按宽度缩放只占屏高 1/3，看着就是"一大块空的"。
# 把桌面起成手机同比例就没有这块空——代价是横屏反过来会空，且本轮旋转比例对不上。
# Xvfb 运行中改不了尺寸，所以改它必然要重启 Xvfb 与 QQ（会触发一次自动登录）。
desk_res() {
    _r=$(detect_desk_res)
    if [ -f "$STATE/desk-res" ]; then
        _v=$(head -c 16 "$STATE/desk-res" 2>/dev/null | tr -dc '0-9x')
        case $_v in
            [0-9]*x[0-9]*)
                _w=${_v%x*}; _h=${_v#*x}
                case $_w:$_h in *[!0-9:]*|:'') return 0 ;; esac
                if [ "$_w" -ge 320 ] && [ "$_w" -le 2048 ] && [ "$_h" -ge 320 ] && [ "$_h" -le 2400 ]; then
                    _r=$_v
                fi ;;
        esac
    fi
    printf '%s' "$_r"
}

start_xvfb() {
    # rootfs/tmp 是磁盘目录，重启后 /tmp/.X99-lock 还在，Xvfb 会直接拒绝启动
    # （Fatal server error: Server is already active for display 99），
    # 于是 QQ 没 DISPLAY、OpenQQ 也跟着起不来。确认没有 Xvfb 在跑才清锁。
    if [ -z "$(pid_xvfb)" ]; then
        rm -f "$ROOTFS/tmp/.X99-lock" "$ROOTFS/tmp/.X11-unix/X99" 2>/dev/null
    fi
    _res=$(desk_res)
    guest_run /tmp "setsid Xvfb :99 -screen 0 ${_res}x24 -ac -nolisten tcp >> $(guest_log xvfb.log) 2>&1"
    log "start xvfb ${_res}（已清理陈旧 X 锁）"
}
start_astrbot() {
    mkdir -p "$ROOTFS$GUEST_AB/logs" 2>/dev/null
    if logging_on; then ABLOG=logs/stack-run.log; else ABLOG=/dev/null; fi
    guest_run "$GUEST_AB" "setsid .venv/bin/astrbot run >> $ABLOG 2>&1"
    log "start astrbot"
}
start_openqq() {
    prep_qq_runtime
    guest_run "$GUEST_QQ" "setsid runuser -u qqbot -- env HOME=/home/qqbot DISPLAY=:99 XDG_RUNTIME_DIR=/tmp/runtime-qqbot /usr/local/bin/node src/main.mjs start --no-sandbox >> $(guest_log openqq.out) 2>&1"
    log "start openqq（含 Linux QQ）"
}

# 目标桌面几何（state/desk-geom，形如 1280x533）。存在的意义：
# 手机横过来时视口是 2.2:1，而桌面是按竖屏比例起的，noVNC 按高度适配就会左右两条大黑边。
# Xvfb 的 RANDR 只能在启动尺寸内缩、不能改比例，所以改成"把 QQ 窗口摆成视口比例 + x11vnc 只截这块"。
desk_geom() {
    [ -f "$STATE/desk-geom" ] || return 0
    _g=$(head -c 16 "$STATE/desk-geom" 2>/dev/null | tr -dc '0-9x')
    case $_g in
        [0-9]*x[0-9]*)
            _w=${_g%x*}; _h=${_g#*x}
            _sr=$(desk_res); _sw=${_sr%x*}; _sh=${_sr#*x}
            [ "$_w" -ge 320 ] && [ "$_w" -le "$_sw" ] && [ "$_h" -ge 320 ] && [ "$_h" -le "$_sh" ] || return 0
            printf '%s' "$_g" ;;
    esac
}

start_vnc() {
    # 开机时这块是最早跑的一批：必须等 Xvfb 把 socket 建出来，否则 x11vnc 一上来就退出。
    _i=0
    while [ "$_i" -lt 10 ]; do
        [ -S "$ROOTFS/tmp/.X11-unix/X99" ] && break
        sleep 1; _i=$((_i + 1))
    done
    # 注意：x11vnc 的 -gone 是"断连后执行某条命令"的带参选项，不是开关，别当成自动退出用。
    # 这里就是常驻到显式 vnc-off；-nopw + -localhost 只允许本机免密。
    _g=$(desk_geom)
    if [ -n "$_g" ]; then
        # -clip 只把这块区域发给客户端：x11vnc 自己处理指针坐标偏移，host 侧不用换算
        guest_run /tmp "setsid x11vnc -display :99 -forever -shared -rfbport 5900 -localhost -nopw -noshm -noxdamage -noxfixes -clip ${_g}+0+0 >> $(guest_log x11vnc.log) 2>&1"
        log "start x11vnc（裁剪 ${_g}）"
    else
        guest_run /tmp "setsid x11vnc -display :99 -forever -shared -rfbport 5900 -localhost -nopw -noshm -noxdamage -noxfixes >> $(guest_log x11vnc.log) 2>&1"
        log "start x11vnc（按需启动，显式关闭）"
    fi
}
start_wsk() {
    # websockify 一个端口同时提供：静态页面（模块 webroot/vnc）+ WS→VNC 代理。
    # 这样 WebUI 里点开就能看，不用额外开静态服务器，也不依赖外部 App。
    _web=$ROOTFS$GUEST_WEB
    guest_run /tmp "setsid websockify --web=$GUEST_WEB 127.0.0.1:6080 127.0.0.1:5900 >> $(guest_log websockify.log) 2>&1"
    log "start websockify（6080：页面 + WS 代理）"
}
stop_wsk() {
    _w=$(pid_wsk)
    [ -z "$_w" ] && return 0
    for p in $_w; do kill -TERM "$p" 2>/dev/null; done
    sleep 1
    for p in $_w; do [ -d "/proc/$p" ] && kill -KILL "$p" 2>/dev/null; done
    log "stop websockify"
}

stop_vnc() {
    _v=$(pid_vnc)
    [ -z "$_v" ] && return 0
    for p in $_v; do kill -TERM "$p" 2>/dev/null; done
    _i=0
    while [ "$_i" -lt 4 ]; do
        _alive=
        for p in $_v; do [ -d "/proc/$p" ] && _alive="$_alive $p"; done
        [ -z "$_alive" ] && break
        sleep 1; _i=$((_i + 1))
    done
    for p in $_v; do [ -d "/proc/$p" ] && kill -KILL "$p" 2>/dev/null; done
    log "stop x11vnc"
}

# QQ 桌面画面本身：Xvfb 里没有窗口管理器，Electron 会按自己的 960x640 贴在 (160,80)，
# 手机上看到的就是"QQ 缩在黑色角落里"，不像一张 QQ 界面。开桌面时用 xdotool 把它铺满整屏。
# 只在几何尺寸和当前桌面尺寸不一致时动手，避免每轮都去挪正在用的窗口；xdotool 缺失就安静跳过。
fit_qq_window() {
    [ -n "$(pid_xvfb)" ] || return 0
    _g=$(desk_geom)
    if [ -n "$_g" ]; then
        _tw=${_g%x*}; _th=${_g#*x}
    else
        _r=$(desk_res); _tw=${_r%x*}; _th=${_r#*x}
    fi
    chroot "$ROOTFS" /bin/sh -c '
        export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        export TMPDIR=/tmp DISPLAY=:99
        command -v xdotool >/dev/null 2>&1 || exit 0
        ids=$(xdotool search --onlyvisible --classname qq 2>/dev/null)
        for w in $ids; do
            name=$(xdotool getwindowname "$w" 2>/dev/null)
            [ -n "$name" ] || continue
            geo=$(xdotool getwindowgeometry "$w" 2>/dev/null)
            case $geo in *"'"$_tw"'x'"$_th"'"*) continue ;; esac
            # 只处理像主窗口的那一个（登录小窗、气泡窗不动）
            wd=$(printf "%s" "$geo" | sed -n "s/.*Geometry: \([0-9]*\)x\([0-9]*\).*/\1/p")
            ht=$(printf "%s" "$geo" | sed -n "s/.*Geometry: \([0-9]*\)x\([0-9]*\).*/\2/p")
            [ "${wd:-0}" -ge 640 ] 2>/dev/null || continue
            [ "${ht:-0}" -ge 480 ] 2>/dev/null || continue
            xdotool windowmove "$w" 0 0 2>/dev/null
            xdotool windowsize "$w" '"$_tw"' '"$_th"' 2>/dev/null
            xdotool windowraise "$w" 2>/dev/null
        done
    ' >/dev/null 2>&1
}

# 手机上没法用输入法往 Xvfb 里打字（soft keyboard 只发 keyCode 229，noVNC 的 keydown 通道收不到），
# 所以文字从面板走：WebUI 把 UTF-8 文本 base64 传进来，这里在 guest 里用 xdotool 打到当前焦点窗口。
# 用 XTEST（不带 --window）而不是 XSendEvent：Electron/Chromium 会忽略 send_event 的按键。
guest_qq_window() {
    chroot "$ROOTFS" /bin/sh -c '
        export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin TMPDIR=/tmp DISPLAY=:99
        command -v xdotool >/dev/null 2>&1 || exit 3
        ids=$(xdotool search --onlyvisible --classname qq 2>/dev/null)
        [ -n "$ids" ] || exit 6
        cur=$(xdotool getwindowfocus 2>/dev/null)
        case " $ids " in *" $cur "*) printf "%s" "$cur"; exit 0 ;; esac
        for w in $ids; do
            geo=$(xdotool getwindowgeometry "$w" 2>/dev/null) || continue
            wd=$(printf "%s" "$geo" | sed -n "s/.*Geometry: \([0-9]*\)x\([0-9]*\).*/\1/p")
            ht=$(printf "%s" "$geo" | sed -n "s/.*Geometry: \([0-9]*\)x\([0-9]*\).*/\2/p")
            [ "${wd:-0}" -ge 640 ] 2>/dev/null || continue
            [ "${ht:-0}" -ge 480 ] 2>/dev/null || continue
            printf "%s" "$w"; exit 0
        done
        exit 6
    ' 2>/dev/null
}

do_type() { # do_type <base64 文本>
    _b64=${1:-}
    [ -n "$_b64" ] || { say '{"error":"arguments"}'; return 2; }
    [ -n "$(pid_xvfb)" ] || { say '{"error":"xvfb_down"}'; return 1; }
    _tf=/tmp/.qqtype.$$
    if ! printf '%s' "$_b64" | base64 -d > "$ROOTFS$_tf" 2>/dev/null; then
        rm -f "$ROOTFS$_tf" 2>/dev/null
        say '{"error":"decode"}'; return 1
    fi
    _w=$(guest_qq_window)
    if [ -z "$_w" ]; then
        rm -f "$ROOTFS$_tf" 2>/dev/null
        say '{"error":"qq_window"}'; return 1
    fi
    chroot "$ROOTFS" /bin/sh -c '
        export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        export TMPDIR=/tmp DISPLAY=:99
        # 必须显式给 UTF-8 locale：否则 xdotool 按单字节解析，中文直接报
        # "Invalid multi-byte sequence encountered"（rc=1），ASCII 也一样打不进去。
        export LC_ALL=C.UTF-8 LANG=C.UTF-8
        xdotool windowfocus '"$_w"' 2>/dev/null
        t=$(cat '"$_tf"' 2>/dev/null)
        [ -n "$t" ] || exit 4
        xdotool type --delay 25 --clearmodifiers -- "$t"
    ' >/dev/null 2>&1
    _rc=$?
    rm -f "$ROOTFS$_tf" 2>/dev/null
    [ "$_rc" = 0 ] || { say '{"error":"xdotool","rc":'$_rc'}'; return 1; }
    say '{"ok":true}'
}

do_key() { # do_key <姓名>：只让固定的几个键过，避免变成任意按键注入
    case ${1:-} in
        enter) _k=Return ;;
        esc)   _k=Escape ;;
        tab)   _k=Tab ;;
        bs)    _k=BackSpace ;;
        *) say '{"error":"arguments"}'; return 2 ;;
    esac
    _w=$(guest_qq_window)
    [ -n "$_w" ] || { say '{"error":"qq_window"}'; return 1; }
    chroot "$ROOTFS" /bin/sh -c '
        export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin TMPDIR=/tmp DISPLAY=:99
        xdotool windowfocus '"$_w"' 2>/dev/null
        xdotool key --clearmodifiers '"$_k"'
    ' >/dev/null 2>&1 || { say '{"error":"xdotool"}'; return 1; }
    say '{"ok":true}'
}

cleanup_logs() {
    # 用截断（> file）而不是 rm：进程可能还持有句柄，rm 会造成"文件消失但空间不释放"。
    _n=0; _b=0
    _trunc() {
        [ -f "$1" ] || return 0
        _sz=$(wc -c < "$1" 2>/dev/null || echo 0)
        [ "${_sz:-0}" -gt 0 ] || return 0
        _b=$((_b + _sz))
        : > "$1" 2>/dev/null && _n=$((_n + 1))
    }
    # 模块数据目录
    for f in "$LOGDIR"/*; do _trunc "$f"; done
    # 模块在 guest 里的输出
    for g in xvfb.log x11vnc.log websockify.log openqq.out novnc.log astrbot-run.log; do
        _trunc "$ROOTFS/tmp/$g"
        _trunc "$ROOTFS$GUEST_AB/logs/$g"
    done
    # AstrBot 自己的日志：分布在两处，都要覆盖
    #   $GUEST_AB/logs/             — 我们重定向的 stack-run.log + astrbot.log*
    #   $GUEST_AB/data/logs/        — AstrBot 自己写的（event_loop_watchdog.log 等）
    for f in "$ROOTFS$GUEST_AB/logs/"*.log "$ROOTFS$GUEST_AB/logs/"*.log.* ; do _trunc "$f"; done
    for f in "$ROOTFS$GUEST_AB/data/logs/"*.log "$ROOTFS$GUEST_AB/data/logs/"*.log.* ; do _trunc "$f"; done
    # OpenQQ 自己的运行日志
    _trunc "$ROOTFS/workspace/openqq/run.log"
    for f in "$ROOTFS/workspace/openqq/.runtime/"*.log; do _trunc "$f"; done
    log "清理日志：清空 $_n 个，释放 $((_b / 1024)) KB"
    printf '{"ok":true,"removed":%s,"bytes":%s}\n' "$_n" "$_b"
}

# 统计所有日志占用（与清理范围保持一致）
logs_total_bytes() {
    _t=0
    for f in "$LOGDIR"/*; do [ -f "$f" ] && _t=$((_t + $(wc -c < "$f" 2>/dev/null || echo 0))); done
    for g in xvfb.log x11vnc.log websockify.log openqq.out novnc.log astrbot-run.log; do
        [ -f "$ROOTFS/tmp/$g" ] && _t=$((_t + $(wc -c < "$ROOTFS/tmp/$g" 2>/dev/null || echo 0)))
        [ -f "$ROOTFS$GUEST_AB/logs/$g" ] && _t=$((_t + $(wc -c < "$ROOTFS$GUEST_AB/logs/$g" 2>/dev/null || echo 0)))
    done
    for f in "$ROOTFS$GUEST_AB/logs/"*.log "$ROOTFS$GUEST_AB/data/logs/"*.log \
             "$ROOTFS/workspace/openqq/run.log" "$ROOTFS/workspace/openqq/.runtime/"*.log; do
        [ -f "$f" ] && _t=$((_t + $(wc -c < "$f" 2>/dev/null || echo 0)))
    done
    printf '%s' "$_t"
}

wait_port() { _i=0; while [ "$_i" -lt "$2" ]; do listening "$1" && return 0; sleep 1; _i=$((_i + 1)); done; return 1; }

# ---------- 防杀：把本栈进程钉在 -900 ----------
# lmkd 按 oom_score_adj 从高往低杀；普通后台 App 在 100~900，系统关键服务在 -1000。
# 本栈取 -900：比所有 App 都靠后被杀，但不像 Magpie 那样到 -1000 抢关键服务的位置。
# 子进程（QQ 的 zygote、AstrBot 的线程）fork 时继承父进程的分值，所以钉主进程即可。
oom_guard() {
    _ok=0; _fail=0
    for p in "$@"; do
        case $p in ''|*[!0-9]*) continue;; esac
        [ -d "/proc/$p" ] || continue
        if echo -900 > "/proc/$p/oom_score_adj" 2>/dev/null; then _ok=$((_ok + 1)); else _fail=$((_fail + 1)); fi
    done
    [ "$_fail" -gt 0 ] && log "warn: $_fail 个进程无法设置 oom_score_adj（缺少 CAP_SYS_RESOURCE？）"
    return 0
}

show_oom() {
    scan_pids
    say "组件            oom_score_adj   pid"
    for pair in "Xvfb:$(pid_xvfb)" "OpenQQ:$(pid_openqq)" "LinuxQQ:$(pid_qq)" "AstrBot:$(pid_astrbot)"; do
        k=${pair%%:*}; pl=${pair#*:}
        for p in $pl; do
            [ -r "/proc/$p/oom_score_adj" ] && say "$k$(printf '%*s' $((12 - ${#k})) '')$(cat /proc/$p/oom_score_adj 2>/dev/null)  ($p)"
        done
    done
}

# ---------- 启动 / 停止 ----------
do_up() {
    [ -n "$ROOTFS" ] && [ -d "$ROOTFS" ] || { say "未配置 rootfs，见 $CONF"; exit 1; }
    scan_pids
    if [ -z "$(pid_super)" ]; then
        # 必须 unshare -m：守护进程要在私有挂载命名空间里给 rootfs 补 /dev /proc /sys，
        # 直接在全局命名空间挂会把整个系统一起改掉。
        ( setsid unshare -m env QQAI_NS=1 /system/bin/sh "$SELF" watch >> "$(host_log daemon.log)" 2>&1 & ) >/dev/null 2>&1
        log "supervisor 已派生（私有挂载命名空间）"
        wait_port 1837 40 || log "warn: 6199 未在 40s 内监听"
        wait_port 0BB9 40 || log "warn: 3001 未在 40s 内监听"
    else
        say "守护进程已在运行，接管现有实例"
    fi
    report text
}

do_down() {
    scan_pids
    for pair in "astrbot:$AB_PIDS" "openqq:$OPENQQ_PIDS" "qq:$QQ_PIDS" "xvfb:$XVFB_PIDS" "vnc:$VNC_PIDS" "wsk:$WSK_PIDS"; do
        pat=${pair%%:*}; pl=${pair#*:}; [ -z "$pl" ] && continue
        # 排除调用者自己：它的命令行里可能只是"提到"了组件名
        # （例如调试时在终端里敲了 chroot … Xvfb :99 …，结果被 down 一起杀掉）。
        _keep=
        for p in $pl; do case $p in "$$"|"$PPID") ;; *) _keep="$_keep $p";; esac; done
        pl=$_keep; [ -z "$pl" ] && continue
        for p in $pl; do kill -TERM "$p" 2>/dev/null; done
        i=0
        while [ "$i" -lt 10 ]; do
            alive=
            for p in $pl; do [ -d "/proc/$p" ] && alive="$alive $p"; done
            [ -z "$alive" ] && break
            sleep 1; i=$((i + 1))
        done
        for p in $pl; do [ -d "/proc/$p" ] && kill -KILL "$p" 2>/dev/null; done
        log "stop $pat"
    done
    # 停守护进程：pidfile + 扫描双保险，TERM 不奏效就 KILL。
    # 守护可能正卡在长退避的 sleep 里，只发 TERM 有时不生效，必须验证。
    _sp=$(cat "$NSPID" 2>/dev/null || echo '')
    for p in $_sp $SUP_PIDS; do
        case $p in ''|"$$"|"$PPID") continue;; esac
        [ -d "/proc/$p" ] && kill -TERM "$p" 2>/dev/null
    done
    sleep 2
    scan_pids
    for p in $_sp $SUP_PIDS; do
        case $p in ''|"$$"|"$PPID") continue;; esac
        if [ -d "/proc/$p" ]; then kill -KILL "$p" 2>/dev/null; log "kill -9 残留守护 $p"; fi
    done
    rm -f "$NSPID" 2>/dev/null
    rm -f "$NSPID" 2>/dev/null
    report text
}

do_watch() {
    # 保险：只接受由 up 派生（带 QQAI_NS=1 标记）的进程。
    # 不能靠比较 /proc/1/ns/mnt 判断：Android 上 su 自己就在独立命名空间里，比了也不准。
    # 没有标记就直接拒绝，避免挂载落在全局命名空间影响整个系统。
    if [ "${QQAI_NS:-}" != "1" ]; then
        say "请用 stack.sh up 启动（它会 unshare -m 并带上 QQAI_NS=1），不要直接跑 watch"
        log "error: watch 缺少 QQAI_NS 标记，已拒绝"
        return 1
    fi
    if ! setup_ns; then say "命名空间准备失败，守护退出"; return 1; fi
    printf '%s' "$$" > "$NSPID" 2>/dev/null
    log "watch 启动 pid=$$（私有挂载命名空间就绪）"
    backoff=15
    while :; do
        scan_pids
        # 兜底：/dev/shm 必须是 1777，否则 QQ 的 Chromium 内核起不来。
        # 挂载完成后权限可能被重置，每轮校正一次（成本可忽略）。
        _sm=$(stat -c %a "$ROOTFS/dev/shm" 2>/dev/null)
        [ "${_sm:-}" = "1777" ] || { chmod 1777 "$ROOTFS/dev/shm" 2>/dev/null; log "修正 /dev/shm 权限（原 ${_sm:-unknown}）"; }
        # 模型网关是可选中转，不可用不代表故障，不记告警
        started_this_round=0
        [ -n "$(pid_xvfb)" ] || { start_xvfb; started_this_round=1; sleep 2; }
        # 桌面常驻开关：$STATE/vnc-on 存在就一直保持 x11vnc（AVNC 随连随用）
        # 方案 B：平时不跑 VNC/websockify（省 ~56MB 与 2 个端口），
        # 只有显式要求（vnc-on 标记）时才维持。用完 vnc-off 就彻底停掉。
        if [ -f "$STATE/vnc-on" ]; then
            [ -n "$(pid_vnc)" ] || { start_vnc; started_this_round=1; }
            [ -n "$(pid_wsk)" ] || { start_wsk; started_this_round=1; }
            # QQ 重启或换分辨率后可能又缩回小窗：每轮复查一次（几何正确时 xdotool 不会动手）
            [ -n "$(pid_qq)" ] && fit_qq_window
        fi
        [ -n "$(pid_astrbot)" ] || { start_astrbot; started_this_round=1; }
        [ -n "$(pid_openqq)" ] || { start_openqq; started_this_round=1; }
        # 注意不要加引号：组件可能有多个 pid（sh 包装 + runuser + 真实进程），
        # 加了引号会被当成一个参数，数值校验直接跳过，等于没钉。
        oom_guard $$ $(pid_xvfb) $(pid_astrbot) $(pid_openqq) $(pid_qq)
        sleep 30
        # 必须重扫：上面的变量是"启动之前"的快照，启动的组件那时还不存在。
        scan_pids
        if [ -n "$(pid_openqq)" ] && [ -n "$(pid_astrbot)" ] && [ -n "$(pid_qq)" ]; then
            backoff=15
        else
            log "warn: 组件缺失 xvfb=[$(pid_xvfb)] openqq=[$(pid_openqq)] qq=[$(pid_qq)] astrbot=[$(pid_astrbot)]"
            # 只在"启动后仍然缺失"时才退避；第一次发现缺失应该尽快重启，别让退避把恢复时间拖长。
            if [ "${started_this_round:-0}" = 1 ]; then
                sleep "$backoff"; backoff=$((backoff * 2)); [ "$backoff" -gt 300 ] && backoff=300
            else
                sleep 2
            fi
        fi
    done
}

# ---------- 自检：一次性命名空间里验证内核视图 ----------
do_selftest() {
    [ -n "$ROOTFS" ] && [ -d "$ROOTFS" ] || { say "未配置 rootfs"; exit 1; }
    unshare -m /system/bin/sh -c '
        R="$1"
        mkdir -p "$R/proc" "$R/dev" "$R/sys" "$R/dev/shm"
        mount -t proc proc "$R/proc" 2>/dev/null
        mount --bind /dev "$R/dev" 2>/dev/null
        mount --bind /sys "$R/sys" 2>/dev/null
        mount --bind /dev/shm "$R/dev/shm" 2>/dev/null
        chroot "$R" /bin/sh -c "
            export PATH=$2
            printf %-12s /dev/null   ; : > /dev/null && echo ok || echo FAIL
            printf %-12s /dev/urandom; head -c 4 /dev/urandom > /dev/null && echo ok || echo FAIL
            printf %-12s /proc       ; n=\$(ls /proc | wc -l); [ \"\$n\" -gt 100 ] && echo \"ok (\$n 项)\" || echo \"FAIL (\$n)\"
            printf %-12s /sys        ; [ -d /sys/class ] && echo ok || echo FAIL
            printf %-12s python      ; done=0; for p in /opt/astrbot/.venv/bin/python3 /usr/bin/python3; do [ -x \"\$p\" ] && \"\$p\" -c \"import sqlite3;open('/proc/self/stat').read();print('ok')\" 2>/dev/null && { done=1; break; }; done; [ \"\$done\" = 1 ] || echo 跳过
        " 2>/dev/null
    ' sh "$ROOTFS" "$GUEST_PATH"
}

main() {
    migrate_legacy
    load_conf
    cmd=${1:-check}
    case $cmd in
        check)  report text ;;
        status) report json ;;
        selftest) do_selftest ;;
        vnc)
            scan_pids
            [ -n "$(pid_xvfb)" ] || { start_xvfb; sleep 3; }
            [ -n "$(pid_vnc)" ] || { start_vnc; wait_port 170C 10 || log "warn: 5900 未在 10s 内监听"; }
            [ -n "$(pid_wsk)" ] || { start_wsk; wait_port 17C0 10 || log "warn: 6080 未在 10s 内监听"; }
            _fi=0
            while [ "$_fi" -lt 5 ]; do
                fit_qq_window; sleep 1; _fi=$((_fi + 1))
            done
            scan_pids; report text ;;
        logs-size)
            scan_pids
            printf '{"bytes":%s}\n' "$(logs_total_bytes)" ;;
        logs-clean)
            scan_pids
            cleanup_logs ;;
        log-mode)
            case ${2:-} in
                on)  rm -f "$STATE/log-off" 2>/dev/null ;;
                off) : > "$STATE/log-off" 2>/dev/null ;;
                *) say "用法: stack.sh log-mode on|off"; exit 2 ;;
            esac
            if logging_on; then say '{"logging":true}'; else say '{"logging":false}'; fi ;;
        vnc-off)
            scan_pids; stop_wsk; stop_vnc; report text ;;
        fit)    scan_pids; fit_qq_window; report text ;;
        res)    # res <WxH>|default：改桌面尺寸。Xvfb 改不了尺寸，只能整体重启
            _v=${2:-}
            if [ "$_v" = default ]; then
                rm -f "$STATE/desk-res" 2>/dev/null
            else
                case $_v in
                    [0-9]*x[0-9]*) ;;
                    *) say '{"error":"arguments"}'; exit 2 ;;
                esac
                _cw=${_v%x*}; _ch=${_v#*x}
                case $_cw:$_ch in *[!0-9:]*|:'') say '{"error":"arguments"}'; exit 2 ;; esac
                { [ "$_cw" -ge 320 ] && [ "$_cw" -le 2048 ] && [ "$_ch" -ge 320 ] && [ "$_ch" -le 2400 ]; } \
                    || { say '{"error":"arguments"}'; exit 2; }
                mkdir -p "$STATE" 2>/dev/null
                printf '%s' "$_v" > "$STATE/desk-res" 2>/dev/null \
                    || { say '{"error":"write"}'; exit 1; }
            fi
            printf '{"ok":true,"geom":"%s","restarting":true}\n' "$(desk_res)"; exit 0 ;;
        clip)   # clip <WxH>|off：改裁剪区 + 摆正 QQ 窗口；x11vnc 单独重启，不动 QQ/websockify
            _v=${2:-}
            scan_pids
            case $_v in
                off)
                    rm -f "$STATE/desk-geom" 2>/dev/null ;;
                [0-9]*x[0-9]*)
                    _cw=${_v%x*}; _ch=${_v#*x}
                    case $_cw:$_ch in *[!0-9:]*|:'') say '{"error":"arguments"}'; exit 2 ;; esac
                    _sr=$(desk_res); _sw=${_sr%x*}; _sh=${_sr#*x}
                    { [ "$_cw" -ge 320 ] && [ "$_cw" -le "$_sw" ] && [ "$_ch" -ge 320 ] && [ "$_ch" -le "$_sh" ]; } \
                        || { say '{"error":"arguments"}'; exit 2; }
                    mkdir -p "$STATE" 2>/dev/null
                    printf '%s' "$_v" > "$STATE/desk-geom" 2>/dev/null \
                        || { say '{"error":"write"}'; exit 1; } ;;
                *) say '{"error":"arguments"}'; exit 2 ;;
            esac
            stop_vnc
            start_vnc
            wait_port 170C 10 || log "warn: 5900 未在 10s 内监听"
            fit_qq_window
            printf '{"ok":true,"clip":"%s"}\n' "$(desk_geom)"; exit 0 ;;
        type)   scan_pids; do_type "${2:-}" ;;
        key)    scan_pids; do_key "${2:-}" ;;
        guard)  scan_pids; oom_guard $(pid_super) $(pid_xvfb) $(pid_astrbot) $(pid_openqq) $(pid_qq); show_oom ;;
        oom)    show_oom ;;
        up)     do_up ;;
        down)   do_down ;;
        restart) do_down; do_up ;;
        logs)   tail -n 60 "$LOGDIR/stack.log" 2>/dev/null ;;
        watch)  do_watch ;;
        *) say "用法: stack.sh check|status|selftest|vnc|vnc-off|fit|res|clip|type|key|guard|oom|up|down|restart|watch|logs"; exit 2 ;;
    esac
}
main "$@"
