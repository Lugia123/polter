#!/usr/bin/env python3
"""Directed fixtures for the import-only managed Codex launch generator."""

import importlib.util
from contextlib import ExitStack
import json
import os
from pathlib import Path
import shutil
import subprocess
import unittest
from unittest.mock import patch


def load(name):
    path = Path(__file__).resolve().parents[2] / "plugins" / "codex" / (name + ".py")
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


POLTER = "/Applications/Polter.app/Contents/MacOS/polter"


def request():
    return {
        "version": 1,
        "cwd": "/work",
        "home": "/account",
        "polter": POLTER,
        "params": {},
        "session": None,
        "role": {"key": "worker", "name": "Worker", "instructions": '任务 😀\n"seat"\x7f'},
        "cli": {
            "skills": {"default": True, "except": []},
            "mcp": {"default": True, "except": []},
            "model": None,
            "args": [],
            "options": {},
        },
    }


class ManagedLaunchTests(unittest.TestCase):
    def setUp(self):
        intercept = ExitStack()
        self.addCleanup(intercept.close)
        failure = AssertionError("managed preparation entered an ordinary discovery path")
        original_get = os.environ.get

        def no_path_lookup(key, default=None):
            if key == "PATH":
                raise failure
            return original_get(key, default)

        for module, name in ((subprocess, "run"), (subprocess, "Popen"),
                             (shutil, "which"), (os, "system"), (os, "execv")):
            intercept.enter_context(patch.object(module, name, side_effect=failure))
        intercept.enter_context(patch.object(os.environ, "get", side_effect=no_path_lookup))
        self.adapter = load("adapter")
        self.hooks = load("hooks")
        for name in ("gather", "on_path"):
            intercept.enter_context(patch.object(self.adapter, name, side_effect=failure))

    def generate(self, raw, hook_args, polter=POLTER):
        with patch.object(self.adapter.sys, "platform", "darwin"):
            return self.adapter.managed_launch(raw, polter_executable=polter, reviewed_hook_args=hook_args)

    def test_exact_reply_without_process_or_configuration_discovery(self):
        result = self.generate(json.dumps(request()).encode(), self.hooks.hook_args)
        self.assertEqual(result, {
            "version": 1,
            "argv": ["codex", "--no-daemon", "-c", 'developer_instructions="任务 😀\\n\\"seat\\"\\u007f"',
                     *self.hooks.hook_args(POLTER)],
            "env": {},
            "summary": "0 skill(s) and 0 MCP server(s) switched off",
            "notes": [],
            "hooks": True,
            "hooks_heard": "first_turn",
        })

    def test_refuses_extra_claims_overrides_and_duplicate_keys_before_hooks(self):
        variants = (
            (None, "verified", True),
            (None, "polter", "/tmp/polter"),
            ("role", "codex_mcp_auto_approve", True),
            ("cli", "args", ["--approve-for-me"]),
            ("cli", "model", "another-model"),
            ("cli", "mcp", {"default": True, "except": ["server"]}),
            (None, "version", True),
        )
        with patch.object(self.hooks, "hook_args",
                          side_effect=AssertionError("unvalidated request reached hooks")) as hook_args:
            for parent, field, value in variants:
                with self.subTest(field=field):
                    data = request()
                    (data if parent is None else data[parent])[field] = value
                    with self.assertRaises(self.adapter.Refused):
                        self.generate(json.dumps(data), hook_args)
            duplicate = json.dumps(request()).replace('"version": 1', '"version": 1, "version": 1')
            with self.assertRaises(self.adapter.Refused):
                self.generate(duplicate, hook_args)
            hook_args.assert_not_called()

    def test_missing_or_incomplete_reviewed_hooks_fail_closed(self):
        for hook_args in (None, lambda *_args, **_kwargs: []):
            with self.subTest(hook_args=hook_args):
                with self.assertRaises(self.adapter.Refused):
                    self.generate(json.dumps(request()), hook_args)

    def test_del_in_managed_paths_is_rejected_before_hooks(self):
        with patch.object(self.hooks, "hook_args",
                          side_effect=AssertionError("DEL path reached hooks")) as hook_args:
            for field in ("cwd", "home", "polter"):
                with self.subTest(field=field):
                    data = request()
                    data[field] += "\x7f"
                    # A matching verified argument still cannot authorize a
                    # path the reviewed hook encoder cannot express in TOML.
                    with self.assertRaises(self.adapter.Refused):
                        self.generate(json.dumps(data), hook_args, polter=data["polter"])
            hook_args.assert_not_called()


if __name__ == "__main__":
    unittest.main()
