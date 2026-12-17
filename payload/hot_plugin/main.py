# SPDX-License-Identifier: AGPL-3.0-only
# 在 AGPL-3.0 的 AstrBot 进程内运行，本插件按 AGPL-3.0 授权，全文见同目录 LICENSE。
"""QQ AI 桥配套插件：改模型时原地切换，不重启、不重建 provider 实例。

为什么不走面板 API：PUT /api/v1/providers/by-id 会调 provider_manager.reload()，
实测重建一次约 100 秒，期间面板 API 全部排队，比直接重启（约 30 秒）还糟。
而 openai 适配器每次请求用 self.get_model()（返回 self.model_name），
所以只要调实例上的 set_model()，下一轮对话立刻用新模型。

模块侧（ab-provider-hot）写盘后往 REQ_PATH 丢一个请求文件，本插件每秒扫一次，
改完写 ACK，模块读 ACK 后返回。插件未安装/未加载时模块会如实回退为「需重启」。
"""
import asyncio
import json
import os

from astrbot.api import logger
from astrbot.api.star import Context, Star

# chroot 内路径；宿主对应 <rootfs>/opt/astrbot/data/...
REQ_PATH = "/opt/astrbot/data/qqai_hot.req"
ACK_PATH = "/opt/astrbot/data/qqai_hot.ack"


class HotBridgePlugin(Star):
    def __init__(self, context: Context, config=None):
        super().__init__(context)
        # 不能在 __init__ 里 create_task：插件实例化可能早于事件循环（框架源码明确警告）。
        # 后台任务放到 initialize() 生命周期钩子里启动。
        self._task = None
        try:
            with open("/opt/astrbot/data/qqai_hot.ready", "w") as f:
                f.write("init-ok")
        except Exception:  # noqa: BLE001
            pass

    async def initialize(self):
        """框架生命周期钩子：此时事件循环一定在运行。"""
        if self._task is None:
            try:
                self._task = asyncio.create_task(self._watch(), name="qq_ai_bridge_hot")
                logger.info("[qq_ai_bridge_hot] 热加载桥已启动")
            except RuntimeError as e:  # noqa: BLE001
                logger.warning(f"[qq_ai_bridge_hot] 事件循环不可用，后台任务未启动: {e}")

    async def _watch(self):
        while True:
            try:
                if os.path.exists(REQ_PATH):
                    with open(REQ_PATH, encoding="utf-8") as f:
                        data = json.load(f)
                    ok, detail = self._apply(data.get("id"), data.get("model"))
                    with open(ACK_PATH, "w", encoding="utf-8") as f:
                        json.dump({"ok": ok, "detail": detail}, f, ensure_ascii=False)
                    try:
                        os.remove(REQ_PATH)
                    except OSError:
                        pass
            except Exception as e:  # noqa: BLE001
                logger.warning(f"[qq_ai_bridge_hot] 处理请求失败: {e}")
            await asyncio.sleep(1)

    def _apply(self, sid, model):
        pm = getattr(self.context, "provider_manager", None)
        if pm is None:
            return False, "no_provider_manager"
        configs = getattr(pm, "providers_config", None) or []
        pid = None
        for p in configs:
            if isinstance(p, dict) and p.get("provider_source_id") == sid:
                pid = p.get("id")
                break
        if not pid:
            return False, "provider_not_found"
        inst = (getattr(pm, "inst_map", None) or {}).get(pid)
        if inst is None:
            return False, "instance_not_found"
        if not model:
            return False, "empty_model"
        try:
            inst.set_model(model)
        except Exception as e:  # noqa: BLE001
            return False, "set_model:" + str(e)[:80]
        # 同步内存配置对象，让 meta / 后续读配置也看到新值；磁盘由模块侧写好了
        try:
            inst.provider_config["model"] = model
        except Exception:  # noqa: BLE001
            pass
        for p in configs:
            if isinstance(p, dict) and p.get("id") == pid:
                p["model"] = model
                break
        logger.info(f"[qq_ai_bridge_hot] 已热切换 {pid} -> {model}")
        return True, pid

    async def terminate(self):
        if getattr(self, "_task", None):
            self._task.cancel()
            self._task = None
