import importlib.util
import sys
from importlib.abc import Loader, MetaPathFinder


class VllmPatchLoader(Loader):
    def __init__(self, real_loader):
        self.real_loader = real_loader

    def create_module(self, spec):
        return self.real_loader.create_module(spec)

    def exec_module(self, module):
        self.real_loader.exec_module(module)

        try:
            from ucm.integration.vllm.patch.apply_patch import apply_all_patches

            apply_all_patches()
        except Exception as e:
            raise


class VllmImportTrigger(MetaPathFinder):
    def find_spec(self, fullname, path, target=None):
        if fullname != "vllm":
            return None

        meta_path = sys.meta_path[:]
        try:
            sys.meta_path = [
                x for x in sys.meta_path if not isinstance(x, VllmImportTrigger)
            ]

            real_spec = importlib.util.find_spec(fullname, path)

            if real_spec and real_spec.loader:
                real_spec.loader = VllmPatchLoader(real_spec.loader)
                return real_spec
        finally:
            sys.meta_path = meta_path

        return None


def install_hook():
    if not any(isinstance(x, VllmImportTrigger) for x in sys.meta_path):
        sys.meta_path.insert(0, VllmImportTrigger())
    _install_svc_prof_bridge()


def _install_svc_prof_bridge():
    """把 vllm.ucm_prof_bridge 假名指向 svc_prof_bridge 模块（PEP 562 懒解析）。

    CANN ms_service_profiler 的符号白名单只认 vllm./vllm_ascend. 前缀，
    ucm.integration.vllm.ucm_connector 会被静默拒绝；符号表里写
    vllm.ucm_prof_bridge:UCMConnector.<method> 即可绕过白名单并 hook 到真实类。
    详见 ucm/integration/vllm/svc_prof_bridge.py。setdefault：不要覆盖已有条目。
    """
    try:
        from ucm.integration.vllm import svc_prof_bridge as _bridge

        sys.modules.setdefault("vllm.ucm_prof_bridge", _bridge)
    except Exception:
        # 服务化采集是可选路径，boot 失败不影响常规启动
        pass
