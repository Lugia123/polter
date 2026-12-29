#!/usr/bin/env python3
"""Isolated worker fixtures. Run with python3 -I -B -S on the test account."""

import importlib.util
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch


PLUGIN = Path(__file__).resolve().parents[2] / "plugins" / "codex"
SPEC = importlib.util.spec_from_file_location("managed_loader", PLUGIN / "managed_loader.py")
loader = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(loader)
POLTER = "/Applications/Polter.app/Contents/MacOS/polter"

HOOKS = b"def hook_args(*args, **kwargs): return []\n"
REPLY = (
    'def managed_launch(raw, *, polter_executable, reviewed_hook_args):\n'
    '    return {"text": "é" * (int(raw) // 2)}\n'
).encode("utf-8")


class ManagedLoaderTests(unittest.TestCase):
    def prepare(self, frame, adapter=REPLY, hooks=HOOKS):
        with patch.object(sys, "platform", "darwin"):
            return loader.prepare_frame(
                frame, adapter_source=adapter, hooks_source=hooks, polter_executable=POLTER,
            )

    def test_actual_reviewed_script_shapes_produce_utf8_reply(self):
        request = {
            "version": 1, "cwd": "/work", "home": "/account", "polter": POLTER,
            "params": {}, "session": None,
            "role": {"key": "worker", "name": "Worker", "instructions": "任务 😀"},
            "cli": {
                "skills": {"default": True, "except": []},
                "mcp": {"default": True, "except": []},
                "model": None, "args": [], "options": {},
            },
        }
        adapter = (PLUGIN / "adapter.py").read_bytes()
        hooks = (PLUGIN / "hooks.py").read_bytes()
        payload = self.prepare(json.dumps(request, ensure_ascii=False).encode("utf-8"), adapter, hooks)
        self.assertIn("任务 😀".encode("utf-8"), payload)
        self.assertEqual(json.loads(payload)["argv"][:4], [
            "codex", "--no-daemon", "-c", 'developer_instructions="任务 😀"',
        ])
        self.assertFalse(payload.endswith(b"\n"))
        request["verified"] = True
        with self.assertRaises(loader.Refused):
            self.prepare(json.dumps(request).encode("utf-8"), adapter, hooks)

    def test_request_and_reply_limits_are_bytes(self):
        limit = loader.MAX_FRAME_BYTES
        with self.assertRaisesRegex(loader.Refused, "request frame"):
            self.prepare(("é" * (limit // 2 + 1)).encode("utf-8"))
        with self.assertRaises(loader.Refused):
            self.prepare(b"\xff")
        # Compact {"text":""} is 11 bytes. The generated text uses two bytes
        # for each character, so these are the nearest lengths either side.
        self.assertEqual(len(self.prepare(str(limit - 12).encode())), limit - 1)
        with self.assertRaisesRegex(loader.Refused, "reply exceeds"):
            self.prepare(str(limit - 10).encode())

    def test_paths_and_mutable_buffers_are_not_script_sources(self):
        for candidate in (str(PLUGIN / "adapter.py"), bytearray(REPLY)):
            with self.subTest(candidate=type(candidate)), self.assertRaisesRegex(loader.Refused, "script bytes"):
                self.prepare(b"1", adapter=candidate)


if __name__ == "__main__":
    unittest.main()
