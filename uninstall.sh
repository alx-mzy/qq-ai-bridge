#!/system/bin/sh
# uninstall.sh — 模块被移除时运行。
# 只清运行期文件，**不删用户数据**：角色卡、偏好、rootfs 配置都在 /data/adb/qq_ai_bridge。
# 想彻底清干净，手动 rm -rf /data/adb/qq_ai_bridge。
DATA=/data/adb/qq_ai_bridge

rm -f "$DATA/state/stack.pid" 2>/dev/null
rmdir "$DATA/state/stack.lock" 2>/dev/null
exit 0
