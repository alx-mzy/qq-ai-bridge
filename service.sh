#!/system/bin/sh
# service.sh — KernelSU 模块开机自启入口（late_start 阶段）。
# 只做一件事：等系统起来后，把守护循环放到后台，然后立刻返回，不阻塞开机。
set -u
PATH=/system/bin:/system/xbin:/data/adb/ksu/bin:/data/adb/magisk:/usr/bin:/bin
export PATH LC_ALL=C

MODDIR=${0%/*}
STACK=$MODDIR/scripts/stack.sh
# 日志跟数据放一起（模块目录会被刷入整目录替换，写在那儿等于丢）
DATA=${QQAI_DATA:-/data/adb/qq_ai_bridge}
LOGDIR=$DATA/state/logs

[ -f "$STACK" ] || exit 0
# 日志开关：$DATA/state/log-off 存在就完全不写
LOG_TARGET=/dev/null
[ -f "$DATA/state/log-off" ] || { mkdir -p "$LOGDIR" 2>/dev/null; LOG_TARGET="$LOGDIR/service.log"; }

exec 9>>"$LOG_TARGET"
printf '%s service.sh: 等待开机完成\n' "$(date '+%Y-%m-%d %H:%M:%S')" >&9

# 等 sys.boot_completed，再给用户解锁后的 /data/user/0 一点时间（chroot rootfs 在那下面）
i=0
while [ "$i" -lt 180 ]; do
    [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] && break
    sleep 2; i=$((i + 1))
done
sleep 20

# 用 up 而不是 watch：up 会自己 unshare -m 派生私有挂载命名空间里的守护进程，
# 直接在 service.sh 里跑 watch 会让挂载发生在全局命名空间，影响整个系统。
( setsid /system/bin/sh "$STACK" up >> "$LOG_TARGET" 2>&1 & ) >/dev/null 2>&1
printf '%s service.sh: 已派发守护循环\n' "$(date '+%Y-%m-%d %H:%M:%S')" >&9
exit 0
