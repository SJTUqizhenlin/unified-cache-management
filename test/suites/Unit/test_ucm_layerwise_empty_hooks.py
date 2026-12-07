"""CPU-only tests of the ordinary Layerwise per-batch hook fast path."""

import ast
import time
from functools import wraps
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock

import pytest


@pytest.fixture
def connector_hooks():
    path = (
        Path(__file__).resolve().parents[3]
        / "ucm"
        / "integration"
        / "vllm"
        / "ucm_connector.py"
    )
    selected = {
        "UCMLayerWiseConnector": {
            "bind_connector_metadata",
            "clear_connector_metadata",
            "start_load_kv",
        },
        "UCMConnector": {"wait_for_layer_load", "save_kv_layer", "wait_for_save"},
    }

    class Base:
        def bind_connector_metadata(self, metadata):
            self._connector_metadata = metadata

        def clear_connector_metadata(self):
            self._connector_metadata = None

        def _get_connector_metadata(self):
            return self._connector_metadata

    trace = Mock()

    def traced(name):
        def decorator(func):
            @wraps(func)
            def wrapper(*args, **kwargs):
                trace(name)
                return func(*args, **kwargs)

            return wrapper

        return decorator

    nodes = []
    for node in ast.parse(path.read_text(encoding="utf-8")).body:
        if isinstance(node, ast.ClassDef) and node.name in selected:
            node.bases = [ast.Name(id="Base", ctx=ast.Load())]
            node.body = [
                item
                for item in node.body
                if getattr(item, "name", None) in selected[node.name]
            ]
            nodes.append(node)
        elif isinstance(node, ast.FunctionDef) and node.name in {
            "_record_connector_interface_duration",
            "_skip_empty_layerwise_hook",
        }:
            nodes.append(node)

    metrics = Mock()
    namespace = {
        "Base": Base,
        "KVConnectorMetadata": SimpleNamespace,
        "UCMConnectorMetadata": SimpleNamespace,
        "torch": SimpleNamespace(Tensor=object),
        "time": time,
        "traced": traced,
        "ucmmetrics": metrics,
        "wraps": wraps,
    }
    module = ast.fix_missing_locations(ast.Module(body=nodes, type_ignores=[]))
    exec(compile(module, str(path), "exec"), namespace)
    return namespace["UCMConnector"], namespace["UCMLayerWiseConnector"], metrics, trace


def test_layerwise_hooks_follow_current_batch_work(connector_hooks):
    outer_cls, layerwise_cls, metrics, trace = connector_hooks
    outer = outer_cls()
    inner = outer.connector = layerwise_cls()
    inner._dumped_layer_ids = set()
    inner.load_tasks = {}
    inner.request_data = []
    inner._failure_req_ids = set()
    inner._layerwise_load_start_by_layer = {}
    inner.tp_rank = 0
    inner.tp_size = 1
    inner.first_layer_id = 0
    inner.kv_cache_layout = Mock()
    inner._submit_request_load_tasks_for_layer = Mock()
    inner.wait_for_layer_load = Mock()
    inner.save_kv_layer = Mock()
    inner.wait_for_save = Mock()

    for load, dump in [(True, True), (False, False), (False, True), (True, False)]:
        request = SimpleNamespace(
            load_block_ids=([b"load"], [1]) if load else ([], []),
            dump_block_ids=([b"dump"], [2]) if dump else ([], []),
        )
        decode = SimpleNamespace(load_block_ids=([], []), dump_block_ids=([], []))
        inner.bind_connector_metadata(
            SimpleNamespace(request_meta={"decode": decode, "other": request})
        )
        inner.start_load_kv(None)
        outer.wait_for_layer_load("layer")
        outer.save_kv_layer("layer", None, None)

        assert inner._submit_request_load_tasks_for_layer.call_count == int(load)
        assert inner.wait_for_layer_load.call_count == int(load)
        assert inner.save_kv_layer.call_count == int(dump)
        assert trace.call_count == int(dump)
        assert [
            next(iter(call.args[0])) for call in metrics.update_stats.call_args_list
        ] == (
            ["connector_wait_for_layer_load_duration_ms"] * int(load)
            + ["connector_save_kv_layer_duration_ms"] * int(dump)
        )
        outer.wait_for_save()
        inner.wait_for_save.assert_called_once_with()

        inner.clear_connector_metadata()
        assert not inner.need_load
        assert not inner._has_layerwise_dump_work
        for spy in (
            inner._submit_request_load_tasks_for_layer,
            inner.wait_for_layer_load,
            inner.save_kv_layer,
            inner.wait_for_save,
            metrics,
            trace,
        ):
            spy.reset_mock()


def test_nonordinary_connector_keeps_both_hook_calls(connector_hooks):
    outer_cls, layerwise_cls, _, _ = connector_hooks

    class OtherLayerwise(layerwise_cls):
        need_load = False
        _has_layerwise_dump_work = False
        wait_for_layer_load = Mock()
        save_kv_layer = Mock()

    outer = outer_cls()
    outer.connector = OtherLayerwise()
    outer.wait_for_layer_load("layer")
    outer.save_kv_layer("layer", None, None)
    outer.connector.wait_for_layer_load.assert_called_once_with("layer")
    outer.connector.save_kv_layer.assert_called_once_with("layer", None, None)
