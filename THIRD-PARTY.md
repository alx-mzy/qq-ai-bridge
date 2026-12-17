# 随附的第三方组件

本仓库自身的代码采用 CC BY-NC-SA 4.0（见 LICENSE）；`payload/hot_plugin/` 单独采用 AGPL-3.0（见 `payload/hot_plugin/LICENSE`）。下面这些文件来自第三方，按各自的许可证分发，原始版权与许可声明都保留在源文件里。

| 组件 | 位置 | 许可证 | 上游 |
| --- | --- | --- | --- |
| noVNC | `webroot/vnc/core/`、`webroot/vnc/vendor/pako/`、`webroot/vnc/index.html`、`webroot/vnc/vnc_lite.html` | MPL-2.0 | <https://github.com/novnc/noVNC> |
| pako（noVNC 自带的 ES module 版本，1.0.3） | `webroot/vnc/vendor/pako/` | MIT 与 Zlib 双许可 | <https://github.com/nodeca/pako> |

安装时由 `scripts/setup.sh` 从上游获取、但不随本仓库分发的软件：

- Linux QQ（腾讯）— 安装包只从腾讯官方服务器下载
- [OpenQQ](https://github.com/feijx3/OpenQQ)（AGPL-3.0）
- [AstrBot](https://github.com/AstrBotDevs/AstrBot)（通过 PyPI 安装）
- Debian rootfs 镜像与 apt 软件包（各自的许可证）
