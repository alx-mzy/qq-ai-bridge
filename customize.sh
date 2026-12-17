#!/system/bin/sh
# qq_ai_bridge installer. Sourced by the KernelSU installer: use $MODPATH and abort.
# 数据一律放模块目录之外：刷入更新会整目录替换 $MODPATH，模块内的 state 留不住。
DATA=/data/adb/qq_ai_bridge
LEGACY=/data/adb/modules/qq_ai_bridge

ui_print "- QQ AI 桥：设置文件权限"
set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/bin/qqbridge" 0 0 0755
set_perm "$MODPATH/bin/ab-config" 0 0 0755
set_perm "$MODPATH/bin/ab-persona" 0 0 0755
set_perm "$MODPATH/bin/ab-persona-hot" 0 0 0755
set_perm "$MODPATH/bin/ab-provider-hot" 0 0 0755
set_perm "$MODPATH/bin/ab-env" 0 0 0755
set_perm "$MODPATH/scripts/stack.sh" 0 0 0755
set_perm "$MODPATH/scripts/setup.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755

ui_print "- QQ AI 桥：准备数据目录 $DATA"
mkdir -p "$DATA/state" || abort "! 无法创建 $DATA"
chmod 700 "$DATA" "$DATA/state"

# 从旧布局（数据在模块目录里）搬一次。MODPATH 是这次解压的临时目录，
# LEGACY 是升级前正在生效的模块目录，两个都看一眼。
if [ ! -f "$DATA/qqbridge.conf" ]; then
    for s in "$MODPATH/scripts/qqbridge.conf" "$LEGACY/scripts/qqbridge.conf"; do
        if [ -f "$s" ] && [ ! -L "$s" ]; then
            cp -p "$s" "$DATA/qqbridge.conf" && ui_print "- 已迁移旧配置" && break
        fi
    done
fi

if [ ! -d "$DATA/state/personas" ]; then
    for s in "$MODPATH/state" "$LEGACY/state"; do
        if [ -d "$s" ] && [ ! -L "$s" ]; then
            cp -a "$s/." "$DATA/state/" 2>/dev/null || cp -r "$s/." "$DATA/state/" 2>/dev/null
            ui_print "- 已迁移旧数据（角色卡/偏好/日志）"
            break
        fi
    done
fi

if [ ! -f "$DATA/qqbridge.conf" ]; then
    cat > "$DATA/qqbridge.conf" <<'EOF'
# qqbridge 配置：仅接受 KEY=/绝对路径，不支持 shell 语法。
# rootfs 指向已有 Linux 环境；留空时界面显示未就绪并说明原因。
# rootfs=/data/local/tmp/qq-ai/rootfs
# entry=
# openqq_dir=/workspace/openqq
# astrbot_dir=/opt/astrbot
# workspace=/data/adb/qq_ai_bridge/workspace
EOF
    ui_print "- 已写入默认配置（还没指向环境，界面会显示未就绪）"
else
    ui_print "- 保留已有配置"
fi
chmod 600 "$DATA/qqbridge.conf"
# 桌面默认按需：不点「打开 QQ 桌面」就不起 x11vnc/websockify（省 56MB 与两个端口）。
# 想让它常驻，在面板里开一次（写 $DATA/state/vnc-on）即可，别在这里写死。
rm -rf "$MODPATH/state" 2>/dev/null

ui_print "- Linux QQ 安装包不随模块分发：「一键准备」会从腾讯官方服务器下载"
ui_print "- 开机自启：service.sh 等开机完成后派生守护循环"
ui_print "- 守护器在私有挂载命名空间里补 /dev /proc /sys 再拉起服务"
ui_print "- 数据目录 $DATA 在卸载后保留（含角色卡与偏好）"
ui_print "- 打开管理器里的模块 WebUI 查看与管理"
