"""In-process loader for the macOS managed Codex preparation worker.

Start a fixed, independently verified Python interpreter with -I -B -S.
The trusted parent must verify the interpreter, this loader and both scripts,
then deliver the exact immutable adapter.py and hooks.py bytes through its
private worker boundary. This function executes those bytes as Python code.
Isolation flags do not make unverified code safe.

Call prepare_frame with the frozen request bytes and the independently
verified Polter executable (also bound to that request). The parent separately
verifies the native Codex executable, its capabilities and effective config,
binds that executable at exec, and supplies the Zig verifier's independent
expected hooks. No argument to this module constitutes that evidence.

This module has no CLI or path-based script resolver. Frames are exactly
one UTF-8 JSON payload, without an appended newline. The parent owns framing,
bounded reads and the worker deadline, and must also enforce the frame limit
at the transport boundary.
"""

import json
import sys
from types import ModuleType


MAX_FRAME_BYTES = 64 * 1024


class Refused(Exception):
    """The worker must fail the preparation without sending a launch reply."""


def _load_source(name, source):
    # Fixed synthetic names leave __file__ absent and do not use the import
    # resolver, filesystem or sys.modules to locate the supplied scripts.
    module = ModuleType(name)
    code = compile(source.decode("utf-8"), f"<managed Codex {name}>", "exec", dont_inherit=True)
    exec(code, module.__dict__)
    return module


def prepare_frame(request_frame, *, adapter_source, hooks_source, polter_executable):
    """Return bounded reply bytes or raise Refused, using only verified inputs."""
    if sys.platform != "darwin" or not (
        sys.flags.isolated and sys.flags.dont_write_bytecode and sys.flags.no_site
    ):
        raise Refused("Managed Codex worker requires macOS and Python -I -B -S.")
    if type(request_frame) is not bytes or len(request_frame) > MAX_FRAME_BYTES:
        raise Refused("Invalid size or type for managed Codex request frame.")
    if type(adapter_source) is not bytes or type(hooks_source) is not bytes:
        raise Refused("Managed Codex worker requires immutable script bytes.")

    try:
        request_frame.decode("utf-8")
        adapter = _load_source("_polter_managed_adapter", adapter_source)
        hooks = _load_source("_polter_managed_hooks", hooks_source)
        reply = adapter.managed_launch(
            request_frame, polter_executable=polter_executable, reviewed_hook_args=hooks.hook_args,
        )
        if type(reply) is not dict:
            raise Refused("Managed Codex reply must be a JSON object.")
        payload = json.dumps(reply, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8")
    except Refused:
        raise
    except Exception:
        # Do not forward interpreter exceptions or raw task text on the wire.
        raise Refused("Managed Codex preparation refused the supplied frame.") from None

    if len(payload) > MAX_FRAME_BYTES:
        raise Refused("Managed Codex reply exceeds the UTF-8 frame limit.")
    return payload
