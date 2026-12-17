# QQ AI 桥（qq-ai-bridge）

一个 KernelSU 模块：在手机上用一块面板管理 **Linux QQ + OpenQQ + AstrBot**，让 QQ 机器人跟着一台 arm64 Android 设备跑。

- 守护器一键启停，开机自启；服务跑在带完整 `/dev /proc /sys` 的私有挂载命名空间里
- 环境自检 + 一键准备：Debian rootfs、系统依赖、Linux QQ、AstrBot、OpenQQ 一次装齐
- 模型接入、人格（角色卡）写入、热更新插件
- 三路日志（QQ / OpenQQ / AstrBot）、AstrBot 面板入口
- 浏览器里的 QQ 桌面（Xvfb + x11vnc + noVNC），按需启动
- 所有数据放在 `/data/adb/qq_ai_bridge`，刷新版模块、卸载模块都不丢

## 环境

- arm64 的 Android 设备，已 Root（KernelSU；面板用 KernelSU 的 WebUI，脚本通过 `ksu exec` 调用）
- 网络能访问国内镜像（默认清华源）和腾讯的下载服务器；下载源都可以在 `state/env.conf` 里换
- 首次「一键准备」要下载 rootfs、系统依赖、Linux QQ（约 200 MB）和 AstrBot，请留在流量充足的网络上

## 安装

1. 在 Releases 下载 `qq-ai-bridge-<版本>.zip`，用 KernelSU 管理器刷入。
2. 打开模块的 WebUI，进「环境自检」点「一键准备」，等它跑完。
3. 点「启动」，然后到 AstrBot 面板里配置模型和平台。

## Linux QQ 安装包从哪来

本模块**不内置、也不再分发 Linux QQ 安装包**。Linux QQ 是腾讯的闭源软件，随模块打包分发没有得到授权。

「一键准备」安装 QQ 时按下面的顺序找包：

1. 你自己放进 `/sdcard/Download/`、`/data/local/tmp/` 或 `/data/adb/qq_ai_bridge/tmp/` 的 `.deb`（文件名要带 `arm64` 或 `aarch64`）
2. `state/env.conf` 里写死的 `QQ_DEB_URL`
3. 自动解析腾讯官方的 Linux QQ 更新日志文档，取最新版 arm64 `.deb` 的官方直链
4. 自动读取官网下载页的配置 JSON（这条链接需要时间签名，通常 403，仅作兜底）

下载在安装时直接从腾讯的 `qqdl.gtimg.cn` 进行，装之前会在 rootfs 里用 `dpkg-deb -f` 确认包是 `linuxqq / arm64`。

自动下载失败时：用浏览器打开 <https://im.qq.com/linuxqq> 下载 arm64 的 `.deb`，放进 `/sdcard/Download/` 后重新点「一键准备」；或者在 `state/env.conf` 里配置：

```sh
# 指定安装包地址
QQ_DEB_URL=https://qqdl.gtimg.cn/qqfile/QQNT/xxxxxxxx/linuxqq_3.x.y-xxxxx_arm64.deb
# 下载走代理（也支持 socks5h://127.0.0.1:1080）
DOWNLOAD_PROXY=http://127.0.0.1:7890
```

## 目录

```
module.prop / customize.sh / service.sh / uninstall.sh   KernelSU 模块脚本
bin/qqbridge            面板后端：启停、配置、VNC、日志
bin/ab-env              环境自检
bin/ab-config, ab-persona* , ab-provider-hot   AstrBot 配置 / 人格 / 模型热更新
scripts/setup.sh        环境安装向导（rootfs | deps | qq | astrbot | openqq | wire | link | all）
scripts/stack.sh        守护器：在 chroot 里拉起并看护各进程
webroot/                面板页面（含 noVNC）
payload/hot_plugin/     装进 AstrBot 的热更新插件
```

## 说明

- 本项目与腾讯无关。QQ 及相关商标归腾讯所有；Linux QQ 客户端只能从腾讯官方渠道获取。
- 通过 OpenQQ 这类第三方桥接登录 QQ，可能违反腾讯的服务协议并有账号风控风险，请自行评估，建议使用小号。
- OpenQQ（AGPL-3.0）和 AstrBot 在安装时从各自的仓库获取，不包含在本仓库里。
- 随附的第三方组件见 [THIRD-PARTY.md](THIRD-PARTY.md)。

## 许可证

本仓库自身的代码采用 [CC BY-NC-SA 4.0](https://creativecommons.org/licenses/by-nc-sa/4.0/deed.zh-hans)（署名-非商业性使用-相同方式共享 4.0 国际许可协议，全文见 [LICENSE](LICENSE)）授权：

- 可以自由使用、修改和分发，但只能用于非商业目的；商业使用需要先取得作者授权。
- 分发或公开这个作品时需要署名，并附上许可证链接。
- 修改后发布时，修改版必须采用相同的许可证。

`payload/hot_plugin/` 是一个 AstrBot 插件，在 AGPL-3.0 的 AstrBot 进程内运行，所以这一个目录单独采用 AGPL-3.0（全文见 `payload/hot_plugin/LICENSE`）。随附的第三方组件仍按各自的许可证分发，见 THIRD-PARTY.md。
