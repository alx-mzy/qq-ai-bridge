#!/system/bin/sh
# setup.sh — 环境安装向导（把模块装到一台陌生手机上时用它补齐环境）。
#
# 设计原则：
#   1) 只做加法：每一步都先检查"已经有了吗"，有就跳过，所以可以反复跑。
#   2) 不复用别的项目的 Linux：默认把 rootfs 装在自己的数据目录
#      $DATA/rootfs，卸载模块也不会带走它（除非用户手动删）。
#   3) 下载源全部可覆盖（state/env.conf 或环境变量），换国内镜像即可用。
#   4) 每一步都写日志并更新 $STATE/setup.state，界面按它显示进度。
#
# 用法（一般由 WebUI 通过 qqbridge setup-run 调起）：
#   setup.sh rootfs|deps|qq|astrbot|openqq|wire|link|all|status|qq-probe
set -u
PATH=/system/bin:/system/xbin:/data/adb/ksu/bin:/data/adb/magisk:/usr/bin:/bin
export PATH LC_ALL=C
unset ENV

# 支持相对/绝对路径调用：用 basename 反推模块根目录（直接 ${0%/*} 在 `sh setup.sh` 时会算成 "setup.sh"）
SELF=$0
case $SELF in
    */*) SELF=$(cd "${SELF%/*}" 2>/dev/null && pwd)/${SELF##*/} ;;
    *)   SELF=$(cd . 2>/dev/null && pwd)/${SELF##*/} ;;
esac
MODDIR=${SELF%/*}
MODDIR=${MODDIR%/*}
DATA=${QQAI_DATA:-/data/adb/qq_ai_bridge}
CONF=$DATA/qqbridge.conf
STATE=$DATA/state
LOG=$STATE/logs/setup.log
LOCK=$STATE/setup.lock
MARK=$STATE/setup.state
TMP=$DATA/tmp

mkdir -p "$STATE" "$STATE/logs" "$TMP" 2>/dev/null || { echo "无法创建 $DATA"; exit 1; }
chmod 700 "$STATE" 2>/dev/null

# ---------------- 可覆盖的安装参数 ----------------
ROOTFS_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/lxc-images
DEBIAN_SUITE=trixie
APT_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/debian
APT_SEC_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/debian-security
PIP_INDEX=https://pypi.tuna.tsinghua.edu.cn/simple
NPM_REGISTRY=https://registry.npmmirror.com
ASTRBOT_VERSION=4.29.4
GIT_REPO=https://github.com/feijx3/OpenQQ
# 这四项允许用环境变量临时覆盖（调试/试新包时方便）；env.conf 里的值优先级更高
# QQ 安装包来源。留空 = 自动解析腾讯官方的最新 arm64 安装包（见 find_qq_deb）。
QQ_DEB_URL=${QQ_DEB_URL:-}
# 腾讯的 Linux QQ 更新日志文档，页面里直接写着各平台安装包地址。
QQ_RELEASE_DOC=${QQ_RELEASE_DOC:-https://docs.qq.com/doc/DVXNoRlpKaWhEY015}
DOWNLOAD_PROXY=${DOWNLOAD_PROXY:-}
BROWSER_UA=${BROWSER_UA:-'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'}
# 旧值：状态文件里记的"上次安装过的 AstrBot 版本"，重装时沿用
[ -f "$STATE/astrbot.version" ] && ASTRBOT_VERSION=$(head -c 32 "$STATE/astrbot.version" | tr -dc '0-9.')
if [ ! -f "$STATE/env.conf" ]; then
    cat > "$STATE/env.conf" <<'ENVEOF'
# 安装向导的可选项。取消注释（并改成你要的值）后生效，改完重新点一次「一键准备环境」。
# 下载源都在国内镜像上；换网络环境时优先改这里。
# ROOTFS_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/lxc-images
# DEBIAN_SUITE=trixie
# APT_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/debian
# APT_SEC_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/debian-security
# PIP_INDEX=https://pypi.tuna.tsinghua.edu.cn/simple
# NPM_REGISTRY=https://registry.npmmirror.com
# ASTRBOT_VERSION=4.29.4
# GIT_REPO=https://github.com/feijx3/OpenQQ
# Linux QQ 安装包不随模块分发：安装时自动从腾讯官方渠道下载最新版 arm64 的 .deb。
# 想自己指定：把 arm64 的 .deb 放到 /sdcard/Download/ 会被自动找到；或者在这里写死链接：
# QQ_DEB_URL=https://qqdl.gtimg.cn/qqfile/QQNT/xxxxxxxx/linuxqq_3.x.y-xxxxx_arm64.deb
# 下载失败时可以给腾讯的下载服务器配一个代理出口：
# DOWNLOAD_PROXY=http://127.0.0.1:7890     （也支持 socks5h://127.0.0.1:1080）
# 想把 AstrBot 重装一遍就打开这一行：
# FORCE_AB=1
ENVEOF
    chmod 600 "$STATE/env.conf" 2>/dev/null
fi
[ -f "$STATE/env.conf" ] && . "$STATE/env.conf" 2>/dev/null
# env.conf 里显式写了 APT_MIRROR 才允许改别人环境的 apt 源
case $(sed -n 's/^[[:space:]]*APT_MIRROR=.*/set/p' "$STATE/env.conf" 2>/dev/null) in
    set) APT_MIRROR_SET=1 ;;
    *)   APT_MIRROR_SET=0 ;;
esac

ROOTFS=; WS=$DATA/workspace; OPENQQ_G=/workspace/openqq; AB_G=/opt/astrbot; QQ_G=/opt/QQ
load_conf() {
    [ -f "$CONF" ] && [ ! -L "$CONF" ] || return 0
    [ "$(wc -c < "$CONF" 2>/dev/null || echo 99999)" -le 2048 ] || return 0
    while IFS= read -r line; do
        case $line in ''|'#'*) continue;; esac
        k=${line%%=*}; v=${line#*=}
        case $v in /*) ;; *) continue;; esac
        case $v in */../*|*/..) continue;; esac
        case $k in
            rootfs) ROOTFS=$v ;;
            workspace) WS=$v ;;
            openqq_dir) OPENQQ_G=$v ;;
            astrbot_dir) AB_G=$v ;;
            qq_dir) QQ_G=$v ;;
        esac
    done < "$CONF"
}
load_conf
TARGET_ROOTFS=${ROOTFS:-$DATA/rootfs}

# ---------------- 日志与状态 ----------------
# 写 stderr：busybox 的 printf 写文件是块缓冲的，走 stdout 会让日志顺序乱掉
say() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
mark() { # mark <step> <status>
    printf 'step=%s status=%s ts=%s\n' "$1" "$2" "$(date +%s)" > "$MARK" 2>/dev/null
}
die() {
    say "失败：$*"
    mark "${CUR_STEP:-unknown}" failed
    rm -f "$LOCK" 2>/dev/null
    exit 1
}
finish() {
    say "$CUR_STEP 完成"
    mark "$CUR_STEP" done
    rm -f "$LOCK" 2>/dev/null
    exit 0
}

# ---------------- 通用工具 ----------------
have() { command -v "$1" >/dev/null 2>&1; }
free_kb() { df -Pk /data 2>/dev/null | awk 'NR>1 {print $4; exit}'; }

# guest_exec "<命令>"：在私有挂载命名空间里 chroot 进 rootfs 执行
# （/data 是 nodev，rootfs 里 /dev/null 不存在；apt/pip 都会因此失败）
guest_exec() {
    [ -n "$ROOTFS" ] && [ -d "$ROOTFS" ] || { say "没有可用的 rootfs"; return 1; }
    unshare -m /system/bin/sh -c '
        R=$1; W=$2; cmd=$3
        mkdir -p "$R/proc" "$R/dev" "$R/sys" "$R/dev/shm" "$R/tmp" "$R/workspace" 2>/dev/null
        mount -t proc proc "$R/proc" 2>/dev/null
        mount --bind /dev "$R/dev" 2>/dev/null
        mount --bind /sys "$R/sys" 2>/dev/null
        mkdir -p "$R/dev/shm" 2>/dev/null
        mount -t tmpfs -o size=512m tmpfs "$R/dev/shm" 2>/dev/null
        chmod 1777 "$R/dev/shm" 2>/dev/null
        if [ -n "$W" ] && [ -d "$W" ]; then mkdir -p "$R/workspace"; mount --bind "$W" "$R/workspace" 2>/dev/null; fi
        # 必须显式给 guest 的 PATH：宿主 Android 的 PATH 里没有 /usr/sbin，
        # useradd 这类工具会"找不到"（踩过：qqbot 建不出来）
        exec chroot "$R" /bin/sh -c "export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin; $cmd"
    ' sh "$ROOTFS" "$WS" "$1"
}

download() { # download <url> <目标文件>
    case $1 in https://*|http://*) ;; *) say "拒绝非 http(s) 地址：$1"; return 1 ;; esac
    _durl=$1 _ddst=$2
    mkdir -p "$(dirname "$_ddst")" 2>/dev/null
    say "下载 $(basename "$_ddst") ← $_durl"
    # 静默下载：curl 的进度条全是 \r，写进日志会糊成一行；改为自己报大小。
    # 不续传：残留的半截文件可能来自上一个版本，接着下会拼出一个坏包。
    rm -f "$_ddst"
    # 参数必须逐个整体传给 curl。UA 里有空格，不加引号拆开后会被 curl 当成一堆网址。
    set -- -fsSL --retry 2 -A "$BROWSER_UA" -o "$_ddst"
    case $_durl in *qq.com*|*gtimg.cn*) set -- "$@" -e https://im.qq.com/ ;; esac
    [ -n "${DOWNLOAD_PROXY:-}" ] && set -- "$@" -x "$DOWNLOAD_PROXY"
    curl "$@" "$_durl" >/dev/null 2>&1
    [ -s "$_ddst" ] || { say "下载失败（$_durl）"; return 1; }
    say "  完成 $(( $(wc -c < "$_ddst" 2>/dev/null || echo 0) / 1024 / 1024 ))MB"
}

fetch_text() { # fetch_text <url> —— 取一份网页/JSON 正文，带浏览器 UA 和可选代理
    if [ -n "${DOWNLOAD_PROXY:-}" ]; then
        curl -fsSL -m 30 -A "$BROWSER_UA" -x "$DOWNLOAD_PROXY" "$1" 2>/dev/null
    else
        curl -fsSL -m 30 -A "$BROWSER_UA" "$1" 2>/dev/null
    fi
}

# 容器镜像里的 /etc/resolv.conf 常常是指向 /run/systemd/resolve/... 的符号链接，
# 直接往里写会报 "nonexistent directory"（踩过），必须先删掉链接再写实体文件。
ensure_dns() {
    [ -n "$ROOTFS" ] && [ -d "$ROOTFS/etc" ] || return 1
    mkdir -p "$ROOTFS/etc" 2>/dev/null
    [ -L "$ROOTFS/etc/resolv.conf" ] && rm -f "$ROOTFS/etc/resolv.conf" 2>/dev/null
    printf 'nameserver 223.5.5.5\nnameserver 119.29.29.29\nnameserver 1.1.1.1\n' > "$ROOTFS/etc/resolv.conf" \
        || return 1
    chmod 644 "$ROOTFS/etc/resolv.conf" 2>/dev/null
    [ -L "$ROOTFS/etc/hosts" ] && rm -f "$ROOTFS/etc/hosts" 2>/dev/null
    [ -s "$ROOTFS/etc/hosts" ] || printf '127.0.0.1 localhost\n::1 localhost\n' > "$ROOTFS/etc/hosts" 2>/dev/null
    return 0
}

# 依赖齐了就不再跑 apt：复用用户自己的 Linux 时尤其重要，
# 否则"点一下一键准备"会去重装/升级别人正在用的环境（踩过）。
deps_ok() {
    [ -n "$ROOTFS" ] || return 1
    for t in usr/bin/jq usr/bin/curl usr/bin/Xvfb usr/bin/x11vnc usr/bin/xdotool usr/bin/python3; do
        [ -x "$ROOTFS/$t" ] || return 1
    done
    [ -x "$ROOTFS/usr/bin/node" ] || [ -x "$ROOTFS/usr/local/bin/node" ] || return 1
    return 0
}

pkg_install() { # pkg_install <必要包...>：失败即中止
    [ -n "$1" ] || return 0
    say "apt-get install $*"
    guest_exec "export DEBIAN_FRONTEND=noninteractive; apt-get install -y --no-install-recommends $*" || return 1
}

# ---------------- 步骤 1：Linux 环境 ----------------
step_rootfs() {
    # 已经有可用的 rootfs 就不动它（可能是用户自己的 Eta/Termux 环境）
    if [ -n "$ROOTFS" ] && [ -x "$ROOTFS/bin/sh" ]; then
        say "已有 Linux 环境：$ROOTFS（跳过）"
        return 0
    fi
    if [ -x "$TARGET_ROOTFS/bin/sh" ]; then
        say "发现已下载的 rootfs：$TARGET_ROOTFS"
        ROOTFS=$TARGET_ROOTFS
        write_conf
        return 0
    fi
    _kb=$(free_kb); case $_kb in ''|*[!0-9]*) _kb=0 ;; esac
    [ "$_kb" -ge 3145728 ] || die "/data 剩余空间不足 3GB（当前 $((_kb / 1024 / 1024))GB）"

    say "拉取 Debian $DEBIAN_SUITE arm64 精简 rootfs（约 95MB）"
    _base=$ROOTFS_MIRROR/images/debian/$DEBIAN_SUITE/arm64/default
    _index=$TMP/.index.html
    download "$_base/" "$_index" || die "拿不到镜像目录（$ROOTFS_MIRROR 是否可访问？）"
    # 目录里最新的构建目录形如 20261118_05%3A24/
    _build=$(grep -o 'href="[0-9]\{8\}_[0-9]*%3A[0-9]*/"' "$_index" | tail -1 | sed 's/href="//; s/"$//')
    [ -n "$_build" ] || die "镜像目录里没找到构建目录"
    _url=$_base/$_build/rootfs.tar.xz
    _tgz=$TMP/rootfs.tar.xz
    download "$_url" "$_tgz" || die "rootfs 下载失败"

    say "解压到 $TARGET_ROOTFS"
    mkdir -p "$TARGET_ROOTFS" || die "无法创建 $TARGET_ROOTFS"
    # 不用 `xz -dc | tar -x`：管线里 xz 与 tar 的退出时序不可靠（实测 tar 还没写完
    # 后面的命令就跑了，导致 /etc 还没解出来就去写 resolv.conf）。先落盘再解，确定性强。
    _tar=$TMP/rootfs.tar
    xz -dc "$_tgz" > "$_tar" || die "解压 rootfs.tar.xz 失败"
    [ -s "$_tar" ] || die "解压出空文件"
    tar -xf "$_tar" -C "$TARGET_ROOTFS" || die "tar 解包失败"
    rm -f "$_tar"
    [ -x "$TARGET_ROOTFS/bin/sh" ] || die "解压后没有 /bin/sh，包可能不完整"
    [ -d "$TARGET_ROOTFS/etc" ] || die "解压后没有 /etc，包可能不完整"
    rm -f "$_tgz" "$_index"

    ROOTFS=$TARGET_ROOTFS
    # 容器镜像默认没配 DNS（而且 resolv.conf 往往是 systemd 的符号链接），apt 会卡在解析
    ensure_dns || die "写 /etc/resolv.conf 失败"
    write_conf
    say "Linux 环境就绪：$ROOTFS"
}

write_conf() {
    [ -n "$ROOTFS" ] || return 1
    [ -f "$CONF" ] && [ ! -L "$CONF" ] && cp -p "$CONF" "$CONF.bak" 2>/dev/null
    {
        printf '# qqbridge 配置（由安装向导生成，可手改）：只接受 KEY=/绝对路径\n'
        printf 'rootfs=%s\n' "$ROOTFS"
        printf 'workspace=%s\n' "$WS"
        printf 'openqq_dir=%s\n' "$OPENQQ_G"
        printf 'astrbot_dir=%s\n' "$AB_G"
        printf 'qq_dir=%s\n' "$QQ_G"
    } > "$CONF.tmp" 2>/dev/null || die "写不了 $CONF"
    chmod 600 "$CONF.tmp" 2>/dev/null
    mv -f "$CONF.tmp" "$CONF" 2>/dev/null || die "替换 $CONF 失败"
    chmod 600 "$CONF" 2>/dev/null
    say "已写入配置 $CONF"
    load_conf
}

# ---------------- 步骤 2：系统依赖 ----------------
step_deps() {
    [ -n "$ROOTFS" ] && [ -x "$ROOTFS/bin/sh" ] || die "先完成 rootfs 步骤"
    if deps_ok && [ "${FORCE_DEPS:-0}" != 1 ]; then
        say "依赖已经齐全（jq/curl/Xvfb/x11vnc/xdotool/python3/node），跳过 apt"
        return 0
    fi
    ensure_dns || say "提示：/etc/resolv.conf 写不进去，apt 可能解析失败"

    # apt 源换国内镜像（容器镜像默认指向 deb.debian.org，国内常超时）
    _suite=$DEBIAN_SUITE
    if [ -f "$ROOTFS/etc/os-release" ]; then
        _v=$(sed -n 's/^VERSION_CODENAME=//p' "$ROOTFS/etc/os-release" 2>/dev/null | head -1 | tr -dc 'a-z')
        [ -n "$_v" ] && _suite=$_v
    fi
    # 别人的 Linux 不动它的源：只有"装在模块自己目录下的 rootfs"或用户显式指定
    # APT_MIRROR 时才改，避免把用户现有环境换成别的镜像（可能是他自己配的）。
    if [ "$ROOTFS" = "$DATA/rootfs" ] || [ "$APT_MIRROR_SET" = 1 ]; then
        say "配置 apt 源（$_suite，$APT_MIRROR）"
        mkdir -p "$ROOTFS/etc/apt"
        {
            printf 'deb %s %s main contrib non-free non-free-firmware\n' "$APT_MIRROR" "$_suite"
            printf 'deb %s %s-updates main contrib non-free non-free-firmware\n' "$APT_MIRROR" "$_suite"
            printf 'deb %s %s-security main contrib non-free non-free-firmware\n' "$APT_SEC_MIRROR" "$_suite"
        } > "$ROOTFS/etc/apt/sources.list"
        # 子源文件（deb822 格式）会盖掉上面的单行写法的效果，直接停用
        if [ -d "$ROOTFS/etc/apt/sources.list.d" ]; then
            for f in "$ROOTFS"/etc/apt/sources.list.d/*.sources; do [ -e "$f" ] && rm -f "$f"; done
        fi
    else
        say "复用外部 Linux：保留它原有的 apt 源（要强制换成镜像就在 env.conf 里写 APT_MIRROR）"
    fi

    say "apt-get update（首次可能要一两分钟）"
    guest_exec "export DEBIAN_FRONTEND=noninteractive; apt-get update -y" || die "apt-get update 失败（网络或镜像不可用）"

    # 必需依赖：缺任何一个后面都跑不起来
    pkg_install ca-certificates curl jq xz-utils unzip procps tzdata \
                xvfb x11vnc xdotool xauth dbus-x11 \
                fonts-noto-cjk fontconfig \
                python3 python3-venv python3-pip passwd \
                nodejs npm git \
        || die "装必需依赖失败"

    # 可选依赖：Debian 版本间包名会变（t64 迁移），逐个装，装不上只提示
    _opt="libnss3 libatk1.0-0 libatk-bridge2.0-0 libcups2 libdrm2 libgtk-3-0 libgbm1
          libasound2 libxkbcommon0 libxcomposite1 libxdamage1 libxfixes3 libxrandr2
          libxss1 libxtst6 libpango-1.0-0 libcairo2 libglib2.0-0 libgl1 libegl1 libx11-xcb1"
    say "补装 QQ 需要的图形/音频库"
    for _p in $_opt; do
        guest_exec "apt-get install -y --no-install-recommends $_p" >/dev/null 2>&1 \
            || say "  · $_p 装不上（可能这个版本叫别的名字），继续"
    done

    # QQ 需要普通用户跑（当前栈用 qqbot）
    guest_exec "id qqbot >/dev/null 2>&1 || useradd -m -s /bin/bash qqbot" \
        || say "提示：没能创建 qqbot 用户（不影响其它步骤，进桌面登录前需要它）"
    mkdir -p "$ROOTFS/tmp/runtime-qqbot" 2>/dev/null
    chown qqbot:qqbot "$ROOTFS/tmp/runtime-qqbot" 2>/dev/null
    chmod 700 "$ROOTFS/tmp/runtime-qqbot" 2>/dev/null

    say "清理 apt 缓存"
    guest_exec "apt-get clean" >/dev/null 2>&1
    _miss=
    for t in usr/bin/jq usr/bin/curl usr/bin/Xvfb usr/bin/x11vnc usr/bin/xdotool usr/bin/python3; do
        [ -x "$ROOTFS/$t" ] || _miss="$_miss ${t##*/}"
    done
    [ -z "$_miss" ] || die "依赖装完仍缺:$_miss"
}

# ---------------- 步骤 3：Linux QQ ----------------
# Linux QQ 是腾讯的闭源软件，安装包不能随模块再分发，所以模块里不内置它。
# 安装时按 find_qq_deb 的顺序找到安装包，全部来自腾讯官方服务器或用户自己的文件。
#
# 来源一：腾讯的 Linux QQ 更新日志文档。页面是服务端渲染的，HTML 里直接写着各平台
# 安装包地址，走 qqfile/QQNT/ 路径，不需要签名，直连就能下。
qq_url_from_doc() {
    _doc=$(fetch_text "$QQ_RELEASE_DOC") || return 1
    _u=$(printf '%s' "$_doc" | grep -oE 'https://qqdl\.gtimg\.cn/qqfile/QQNT/[^"\\ <]+_arm64\.deb' | head -n 1)
    [ -n "$_u" ] || return 1
    printf '%s' "$_u"
}

# 来源二：官网下载页的配置 JSON（SPA 用它渲染下载按钮）。它给的 QQNTV2 直链
# 自 3.2.31 起带时间签名，不带签名访问多半是 403，所以排在最后，能下就下。
qq_url_from_config() {
    _c1=https://qq-web.cdn-go.cn/im.qq.com_new/latest/rainbow/pcConfig.json
    _c2=https://im.qq.com/proxy/domain/qq-web.cdn-go.cn/im.qq.com_new/latest/rainbow/pcConfig.json
    _json=
    for _c in $_c1 $_c2; do
        _json=$(fetch_text "$_c") && break
    done
    [ -n "${_json:-}" ] || return 1
    _u=$(printf '%s' "$_json" | tr ',' '\n' | grep -o 'https://[^"]*arm64[^"]*\.deb' | head -n 1)
    [ -n "$_u" ] || return 1
    _v=$(printf '%s' "$_json" | sed -n 's/.*"Linux": *{[^}]*"version": *"\([^"]*\)".*/\1/p' | head -n 1)
    say "  官方配置：Linux 版 ${_v:-未知}"
    printf '%s' "$_u"
}

find_qq_deb() {
    # 1) 用户自己放好的包（文件名里要带 arm64/aarch64）
    for f in "$TMP"/linuxqq_*arm64*.deb "$TMP"/linuxqq_*aarch64*.deb \
             /sdcard/Download/linuxqq_*arm64*.deb /sdcard/Download/linuxqq_*aarch64*.deb \
             /data/local/tmp/linuxqq_*arm64*.deb; do
        [ -f "$f" ] && { printf '%s' "$f"; return 0; }
    done
    # 2) env.conf 里写死的链接
    [ -n "${QQ_DEB_URL:-}" ] && { printf 'url:%s' "$QQ_DEB_URL"; return 0; }
    # 3) 腾讯官方渠道：更新日志文档，其次官网配置
    for _fn in qq_url_from_doc qq_url_from_config; do
        _u=$($_fn) && [ -n "${_u:-}" ] && { printf 'url:%s' "$_u"; return 0; }
        say "  $_fn 没拿到下载地址，换下一个来源"
    done
    return 1
}

step_qq() {
    [ -n "$ROOTFS" ] && [ -x "$ROOTFS/bin/sh" ] || die "先完成 rootfs 步骤"
    if [ -x "$ROOTFS$QQ_G/qq" ] || [ -x "$ROOTFS$QQ_G/QQ" ]; then
        say "Linux QQ 已安装（$QQ_G），跳过"
        return 0
    fi
    _src=$(find_qq_deb) || die "没找到 QQ 安装包，也没有自动解析到下载地址。用浏览器打开 im.qq.com/linuxqq 下载 arm64 的 .deb 放到 /sdcard/Download/ 后重试；或在 state/env.conf 设 QQ_DEB_URL / DOWNLOAD_PROXY"
    case $_src in
        url:*)
            _deb=$TMP/linuxqq.deb
            download "${_src#url:}" "$_deb" || die "QQ 安装包下载失败"
            ;;
        *)  _deb=$_src ; say "使用本地安装包：$_deb" ;;
    esac
    _name=$(basename "$_deb")
    case $_name in *arm64*|*aarch64*|linuxqq.deb) ;; *) die "$_name 看起来不是 arm64 包" ;; esac
    # .deb 是 ar 归档，先确认拿到的不是一页 403/404 之类的错误正文
    [ "$(head -c 8 "$_deb" 2>/dev/null)" = '!<arch>' ] || die "$_name 不是有效的 .deb 文件（开头不是 ar 归档）"

    # 拷进 rootfs 再装：dpkg 要在 guest 里跑
    say "安装 $_name"
    cp -f "$_deb" "$ROOTFS/tmp/linuxqq.deb" || die "拷进 rootfs 失败"
    # 在 guest 里读包元数据，确认确实是 arm64 的 linuxqq，再交给 dpkg
    _info=$(guest_exec "dpkg-deb -f /tmp/linuxqq.deb Package Architecture 2>/dev/null") || _info=
    case $_info in *linuxqq*arm64*) ;; *) die "安装包校验未通过：期望 linuxqq/arm64，实际「${_info:-读取失败}」" ;; esac
    guest_exec "export DEBIAN_FRONTEND=noninteractive; dpkg -i /tmp/linuxqq.deb || true; apt-get -f install -y" \
        || say "提示：安装过程有报错，继续检查结果"
    if [ -x "$ROOTFS$QQ_G/qq" ] || [ -x "$ROOTFS$QQ_G/QQ" ]; then
        ln -sf "$QQ_G/qq" "$ROOTFS/usr/bin/qq" 2>/dev/null
        say "QQ 已安装到 $QQ_G"
        rm -f "$ROOTFS/tmp/linuxqq.deb"
    else
        die "装完仍找不到 $QQ_G/qq"
    fi
}

# ---------------- 步骤 4：AstrBot ----------------
step_astrbot() {
    [ -n "$ROOTFS" ] && [ -x "$ROOTFS/bin/sh" ] || die "先完成 rootfs 步骤"
    [ -x "$ROOTFS/usr/bin/python3" ] || die "缺 python3，先跑 deps 步骤"
    if [ -x "$ROOTFS$AB_G/.venv/bin/astrbot" ] && [ "${FORCE_AB:-0}" != 1 ]; then
        say "AstrBot 已安装（$AB_G），跳过（要重装就在 env.conf 里写 FORCE_AB=1）"
        return 0
    fi
    mkdir -p "$ROOTFS$AB_G" || die "无法创建 $AB_G"
    if [ ! -x "$ROOTFS$AB_G/.venv/bin/python3" ]; then
        say "创建虚拟环境"
        guest_exec "python3 -m venv $AB_G/.venv" || die "创建 venv 失败（python3-venv 装了吗）"
    fi
    say "安装 AstrBot $ASTRBOT_VERSION（PyPI，镜像 $PIP_INDEX）"
    guest_exec "$AB_G/.venv/bin/pip install -q --upgrade pip" >/dev/null 2>&1
    guest_exec "$AB_G/.venv/bin/pip install -q -i $PIP_INDEX 'AstrBot==$ASTRBOT_VERSION'" \
        || die "pip 安装 AstrBot 失败（换 PIP_INDEX 或改版本再试）"
    [ -x "$ROOTFS$AB_G/.venv/bin/astrbot" ] || die "装完没有 astrbot 命令"
    printf '%s' "$ASTRBOT_VERSION" > "$STATE/astrbot.version" 2>/dev/null
    mkdir -p "$ROOTFS$AB_G/data" "$ROOTFS$AB_G/logs" 2>/dev/null
    # 预生成默认配置：这样同一次"一键准备"里的 wire 步骤就能把平台接好，
    # 不用用户先启动一次再点第二次（init -y 免交互，卡住就超时跳过）
    if [ ! -f "$ROOTFS$AB_G/data/cmd_config.json" ]; then
        say "生成 AstrBot 默认配置"
        guest_exec "cd $AB_G && timeout 90 .venv/bin/astrbot init -y" </dev/null \
            || say "提示：init 没跑成，启动一次栈之后再跑 wire 步骤也一样"
    fi
    say "AstrBot $ASTRBOT_VERSION 已安装"
}

# ---------------- 步骤 5：OpenQQ ----------------
step_openqq() {
    [ -n "$ROOTFS" ] && [ -x "$ROOTFS/bin/sh" ] || die "先完成 rootfs 步骤"
    [ -x "$ROOTFS/usr/bin/node" ] || [ -x "$ROOTFS/usr/local/bin/node" ] || die "缺 node，先跑 deps 步骤"
    mkdir -p "$WS" || die "无法创建 $WS"
    if [ -f "$WS/openqq/package.json" ]; then
        say "OpenQQ 代码已在 $WS/openqq"
    else
        say "克隆 OpenQQ（$GIT_REPO）"
        guest_exec "git clone --depth 1 $GIT_REPO /workspace/openqq" || die "git clone 失败（网络挡了 GitHub？可在 env.conf 改 GIT_REPO）"
    fi
    # 已经装过依赖就别再跑 npm install：npm 会 prune，可能把正在跑的环境删掉一批包。
    # 要重装依赖在 env.conf 里写 FORCE_OPENQQ=1。
    if [ -d "$WS/openqq/node_modules" ] && [ "${FORCE_OPENQQ:-0}" != 1 ]; then
        say "node_modules 已存在，跳过 npm install"
        [ -f "$WS/openqq/package.json" ] || die "OpenQQ 目录不完整"
        say "OpenQQ 就绪：$WS/openqq"
        return 0
    fi
    say "安装 Node 依赖（registry $NPM_REGISTRY）"
    guest_exec "cd /workspace/openqq && (npm install --omit=dev --registry=$NPM_REGISTRY --no-audit --no-fund || npm install --no-audit --no-fund)" \
        || say "提示：npm install 有报错，继续尝试构建"
    # 原生 bootstrap 是可选加速项：编不出来也能跑（有 JS 回退）
    say "尝试构建原生引导（失败不影响主流程）"
    guest_exec "cd /workspace/openqq && npm run build" >/dev/null 2>&1 \
        || say "  · 构建跳过：原生引导没编出来（缺 g++/python3-dev）。基本运行走 JS 回退；"
    [ -x "$WS/openqq/native/bin/openqq-launch" ] \
        || say "    如果 OpenQQ 起不来：apt-get install -y build-essential python3-dev，再设 FORCE_OPENQQ=1 重跑这一步"
    [ -f "$WS/openqq/package.json" ] || die "OpenQQ 目录不完整"
    say "OpenQQ 就绪：$WS/openqq"
}

# ---------------- 步骤 6：把 OpenQQ 和 AstrBot 接起来 ----------------
# 新机器上两个组件各自能跑，不等于能回话：还需要两边用同一个 token 对接
#   OpenQQ（反向 WS 客户端） → ws://127.0.0.1:6199/ws → AstrBot（aiocqhttp 平台）
# 这一步生成/校准这两份配置；已经对好的不动它（沿用已有 token）。
gen_token() {
    _t=$(head -c 64 /dev/urandom 2>/dev/null | od -An -tx1 2>/dev/null | tr -d ' \n' | head -c 32)
    [ -n "$_t" ] || _t=$(date +%s)$$
    printf '%s' "$_t"
}

step_wire() {
    [ -n "$ROOTFS" ] && [ -x "$ROOTFS/bin/sh" ] || die "先完成 rootfs 步骤"
    _ab_cfg=$ROOTFS$AB_G/data/cmd_config.json
    _oq_dir=$WS/openqq/config
    _oq_cfg=$_oq_dir/openqq.json
    [ -d "$WS/openqq" ] || die "OpenQQ 还没下载，先跑 openqq 步骤"

    _tok=
    if [ -f "$_ab_cfg" ]; then
        _tok=$(chroot "$ROOTFS" /usr/bin/jq -r 'first((.platform // [])[] | select(.id=="openqq") | .ws_reverse_token // empty) // empty' "$AB_G/data/cmd_config.json" 2>/dev/null)
    fi
    if [ -z "$_tok" ] && [ -f "$_oq_cfg" ]; then
        _tok=$(sed -n 's/.*"token": *"\([^"]*\)".*/\1/p' "$_oq_cfg" | head -n 1)
    fi
    case $_tok in
        *'{{SECRET_'*)
            # AstrBot 配置里是密钥引用而不是明文：不能拿它去覆盖 OpenQQ 的真实 token
            say "检测到 AstrBot 用的是密钥引用，跳过改写 OpenQQ token（只补平台字段）"
            _tok=
            ;;
    esac
    [ -n "$_tok" ] || _tok=$(gen_token)
    say "对接 token：$(printf '%s' "$_tok" | cut -c1-4)…"

    if [ -f "$_ab_cfg" ]; then
        cp -p "$_ab_cfg" "$_ab_cfg.bak-wire" 2>/dev/null
        cat > "$WS/.wire-ab.jq" <<'JQEOF'
.platform = ((.platform // [])
  | if any(.id == "openqq") then
      map(if .id == "openqq" then
            . + {type:"aiocqhttp", enable:true, ws_reverse_host:"127.0.0.1", ws_reverse_port:6199,
                 ws_reverse_token:(if ((.ws_reverse_token // "") == "") then $tok else .ws_reverse_token end)}
          else . end)
    else
      . + [{id:"openqq", type:"aiocqhttp", enable:true,
            ws_reverse_host:"127.0.0.1", ws_reverse_port:6199, ws_reverse_token:$tok}]
    end)
| .dashboard = ((.dashboard // {}) + {enable:true, host:(.dashboard.host // "127.0.0.1")})
JQEOF
        if guest_exec "jq --arg tok '$_tok' -f /workspace/.wire-ab.jq $AB_G/data/cmd_config.json > /tmp/wire-ab.json && cp /tmp/wire-ab.json $AB_G/data/cmd_config.json && rm -f /tmp/wire-ab.json"; then
            say "AstrBot 平台已指向 127.0.0.1:6199"
        else
            say "提示：AstrBot 配置写入失败（先启动一次让它生成配置，再重跑这一步）"
        fi
    else
        say "提示：AstrBot 还没有 cmd_config.json（先启动一次栈，再跑这一步）"
    fi

    mkdir -p "$_oq_dir" 2>/dev/null
    if [ -f "$_oq_cfg" ]; then
        cat > "$WS/.wire-oq.jq" <<'JQEOF'
.qqRoot = (.qqRoot // "/opt/QQ")
| .reverseWs = ((.reverseWs // []) | map(select(.url != "ws://127.0.0.1:6199/ws")))
    + [{enabled:true, url:"ws://127.0.0.1:6199/ws",
        token:(if $tok == "" then ((.reverseWs // [])[0].token // "") else $tok end)}]
| .webEnabled = false
JQEOF
        if guest_exec "jq --arg tok '$_tok' -f /workspace/.wire-oq.jq /workspace/openqq/config/openqq.json > /tmp/wire-oq.json && cp /tmp/wire-oq.json /workspace/openqq/config/openqq.json && rm -f /tmp/wire-oq.json"; then
            say "OpenQQ 反向 WS 已指向 127.0.0.1:6199"
        else
            say "提示：OpenQQ 配置写入失败，检查 $WS/openqq/config 权限"
        fi
    else
        cat > "$_oq_cfg" <<EOF
{
  "version": 1,
  "qqRoot": "$QQ_G",
  "webPort": 17860,
  "webEnabled": false,
  "accessToken": "$_tok",
  "ws": { "enabled": true, "host": "127.0.0.1", "port": 3001 },
  "reverseWs": [
    { "enabled": true, "url": "ws://127.0.0.1:6199/ws", "token": "$_tok" }
  ],
  "http": { "enabled": false, "host": "127.0.0.1", "port": 5700 },
  "httpPost": []
}
EOF
        chmod 600 "$_oq_cfg" 2>/dev/null
        say "已生成 OpenQQ 配置（含反向 WS 与 token）"
    fi
    rm -f "$WS/.wire-ab.jq" "$WS/.wire-oq.jq" 2>/dev/null
    say "对接完成：OpenQQ → 127.0.0.1:6199 → AstrBot"

    # 改模型热加载插件：放进 AstrBot 的 plugins 目录，下次启动自动加载。
    # 不装它的话，切模型只能退回「写盘 + 需要重启」。
    _pdst=$ROOTFS/opt/astrbot/data/plugins/qq_ai_bridge_hot
    if [ -d "$MODDIR/payload/hot_plugin" ]; then
        mkdir -p "$_pdst" 2>/dev/null
        cp -f "$MODDIR"/payload/hot_plugin/main.py "$MODDIR"/payload/hot_plugin/metadata.yaml "$_pdst"/ 2>/dev/null \
            && say "已安装热加载插件（改模型不用重启）" \
            || say "提示：热加载插件复制失败，改模型会退回重启方式"
    fi
}

# ---------------- 步骤 7：把配置接到环境上 ----------------
step_link() {
    [ -n "$ROOTFS" ] && [ -x "$ROOTFS/bin/sh" ] || die "没有可用的 Linux 环境"
    write_conf
    mkdir -p "$STATE/logs" 2>/dev/null
    # 默认按需启桌面：不点开就不占端口和内存
    [ -f "$STATE/vnc-on" ] || rm -f "$STATE/vnc-on" 2>/dev/null
    say "配置已指向：rootfs=$ROOTFS workspace=$WS"
    say "下一步：在面板里点「启动」，或让守护器开机自启"
}

# ---------------- 组装 ----------------
run_step() {
    CUR_STEP=$1
    case $1 in
        rootfs)  step_rootfs ;;
        deps)    step_deps ;;
        qq)      step_qq ;;
        astrbot) step_astrbot ;;
        openqq)  step_openqq ;;
        wire)    step_wire ;;
        link)    step_link ;;
        *)       die "未知步骤 $1" ;;
    esac
}

steps_all() {
    # 顺序有依赖：先有 Linux，再有依赖，再装组件，最后写配置
    for s in rootfs deps qq astrbot openqq wire link; do
        CUR_STEP=$s
        mark "$s" running
        say "===== 步骤 $s ====="
        case $s in
            rootfs)  step_rootfs ;;
            deps)    step_deps ;;
            qq)      step_qq ;;
            astrbot) step_astrbot ;;
            openqq)  step_openqq ;;
            wire)    step_wire ;;
            link)    step_link ;;
        esac || die "步骤 $s 失败（日志：$LOG）"
        mark "$s" done
    done
    say "全部完成。回面板点「启动」即可。"
    mark all done
    rm -f "$LOCK" 2>/dev/null
}

case ${1:-status} in
    qq-probe)
        # 只读：打印 QQ 包会从哪来，不安装
        if _src=$(find_qq_deb); then
            say "QQ 包来源：$_src"
            case $_src in
                url:*) say "（安装时从腾讯官方服务器下载，带浏览器 UA/Referer）" ;;
                *) say "（本地文件，直接 dpkg -i）" ;;
            esac
            exit 0
        fi
        say "没有可用来源：Download/ 没有本地包，腾讯官方渠道也解析不到下载地址"
        exit 1 ;;
    status)
        exec /system/bin/sh "$MODDIR/bin/ab-env" check
        ;;
    rootfs|deps|qq|astrbot|openqq|wire|link|all)
        CUR_STEP=$1
        : > "$LOCK" 2>/dev/null
        mark "$1" running
        say "开始：$1（$DATA）"
        if [ "$1" = all ]; then
            steps_all
        else
            run_step "$1"
            finish
        fi
        ;;
    *)
        printf '用法：setup.sh rootfs|deps|qq|astrbot|openqq|wire|link|all|status|qq-probe\n'
        exit 2
        ;;
esac
