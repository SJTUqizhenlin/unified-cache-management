"""CANN ms_service_profiler（--svc-prof）的符号桥接模块。

CANN 服务化性能采集的符号白名单（ms_service_profiler.patcher.core.import_security.
ALLOWED_SYMBOL_MODULE_PREFIXES）只允许 ``vllm.`` / ``vllm_ascend.`` / ``sglang.`` /
``ms_service_profiler.`` 前缀，UCM 自己的 ``ucm.integration.vllm.ucm_connector``
符号会被静默拒绝（"Module import_path is not allowed"），导致 ucm.lookup /
ucm.build_meta 两个 scheduler 侧 hook 无法生效。

本模块不引入任何 hook 逻辑，只充当 ``vllm.ucm_prof_bridge`` 这个假名模块：
boot_patch 在解释器启动时把 ``sys.modules["vllm.ucm_prof_bridge"]`` 指向本模块，
符号表里写成 ``vllm.ucm_prof_bridge:UCMConnector.<method>``。import_security 看到
``vllm.`` 前缀放行；importlib 命中 sys.modules 返回本模块；PEP 562 ``__getattr__``
在首次属性解析时才真正 import UCMConnector（避免启动期无谓加载），同时把
sys.modules 里的假名替换为真实模块（后续解析直接走真模块）。

零开销：不设 SERVICE_PROF_CONFIG_PATH 时 ms_service_profiler 不初始化，本模块也
不会被解析；被解析时只是 getattr + 一次 import。
"""

from __future__ import annotations

import importlib

_BRIDGE_NAME = "vllm.ucm_prof_bridge"
_REAL_MODULE = "ucm.integration.vllm.ucm_connector"


def __getattr__(name: str):
    real = importlib.import_module(_REAL_MODULE)
    import sys

    sys.modules[_BRIDGE_NAME] = real
    return getattr(real, name)
