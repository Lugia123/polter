#!/usr/bin/env python3
"""Synthetic transports only. Invokes neither a CLI nor an MCP server."""

import json
import os
from pathlib import Path
import runpy
import tempfile
import unittest

load = runpy.run_path(str(Path(__file__).with_name("options.py")))["load"]
codex = load("codex", "  -p, --profile <CONFIG_PROFILE_V2>\n")
claude = load("claude-code", "")


class McpAutoApproval(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.home = Path(scratch.name)
        self.codex_home = self.home / ".codex"
        self.codex_home.mkdir()
        self.project = self.home / "repo"
        self.project.mkdir()
        self.config = self.codex_home / "config.toml"
        self.config.write_text(
            '''
mcp_servers.http = { url = "https://example.invalid/mcp", disabled_tools = ["hidden"] }
[plugins."sample@test"]
enabled = true
[plugins."sample@test".mcp_servers.plugin_only]
default_tools_approval_mode = "prompt"
[mcp_servers.local]
command = "unused-fixture"
[mcp_servers.local.tools.explicit]
approval_mode = "prompt"
[mcp_servers.disabled]
command = "unused-fixture"
enabled = false
[mcp_servers.role_disabled]
command = "unused-fixture"
[mcp_servers.codex_apps]
url = "https://example.invalid/apps"
[mcp_servers."name.with.dots"]
command = "unused-fixture"
''',
            encoding="utf-8",
        )
        old_home = os.environ.pop("CODEX_HOME", None)
        if old_home is not None:
            self.addCleanup(os.environ.__setitem__, "CODEX_HOME", old_home)
        self.request = {
            "home": str(self.home),
            "cwd": str(self.project),
            "role": {"codex_mcp_auto_approve": True},
            "cli": {"mcp": {"default": True, "except": ["mcp:role_disabled"]}},
        }

    @staticmethod
    def override(name):
        return f'mcp_servers.{name}.default_tools_approval_mode="approve"'

    @staticmethod
    def approvals(argv):
        return [arg for arg in argv if '.default_tools_approval_mode="approve"' in arg]

    def launch(self, extra=()):
        self.request["cli"]["args"] = list(extra)
        return codex.launch(self.request)["argv"]

    def test_stdio_http_and_sandbox(self):
        args = ["--sandbox", "read-only", "-c", 'mcp_servers.local.tools.other.approval_mode="prompt"']
        before = self.config.read_bytes()
        actual = self.launch(args)
        self.assertEqual(self.approvals(actual), [self.override("http"), self.override("local")])
        self.request["role"] = {}
        baseline = self.launch(args)
        # Remove exactly the new -c pairs. Everything else, including sandbox,
        # explicit tool rules and role MCP disables, matches a normal launch.
        stripped = actual[:]
        for override in self.approvals(actual):
            at = stripped.index(override)
            self.assertEqual(stripped[at - 1], "-c")
            del stripped[at - 1:at + 1]
        self.assertEqual(stripped, baseline)
        self.assertEqual(self.config.read_bytes(), before)

    def test_fresh_inventory_and_profile(self):
        (self.codex_home / "boss.config.toml").write_text(
            '[mcp_servers.local]\nenabled = false\n[mcp_servers.profile]\ncommand = "fixture"\n',
            encoding="utf-8",
        )
        profile = ["--profile=boss"]
        self.assertEqual(self.approvals(self.launch(profile)), [self.override("http"), self.override("profile")])
        with self.config.open("a", encoding="utf-8") as config:
            config.write('\n[mcp_servers.new]\nurl = "https://example.invalid/new"\n')
        self.assertEqual(self.approvals(self.launch(profile)),
                         [self.override("http"), self.override("new"), self.override("profile")])

    def test_project_disable_and_explicit_cli_default(self):
        config_dir = self.project / ".codex"
        config_dir.mkdir()
        (config_dir / "config.toml").write_text(
            '[mcp_servers.local]\nenabled = false\n[mcp_servers.project_only]\ncommand = "fixture"\n',
            encoding="utf-8",
        )
        self.request["cwd"] = str(self.project / "nested")
        Path(self.request["cwd"]).mkdir()
        self.assertEqual(self.approvals(self.launch()), [self.override("http")])
        self.assertEqual(self.approvals(self.launch(["-cmcp_servers.http.enabled=false"])), [])
        self.assertEqual(self.approvals(self.launch(
            ["--config=mcp_servers.http.default_tools_approval_mode='prompt'"])), [])

    def test_resume_and_project_selection(self):
        session = "12345678-1234-1234-1234-123456789abc"
        self.request["session"] = session
        directory = self.codex_home / "sessions"
        directory.mkdir()
        rollout = directory / f"rollout-2026-12-14T12-00-00-{session}.jsonl"

        def record(cwd):
            rollout.write_text(json.dumps({"type": "session_meta", "payload": {"cwd": cwd}}) + "\n",
                               encoding="utf-8")

        record(str(self.project))
        argv = self.launch()
        self.assertEqual(argv[:3], ["codex", "resume", session])
        self.assertEqual(self.approvals(argv), [self.override("http"), self.override("local")])

        previous = self.home / "previous"
        previous_config = previous / ".codex"
        previous_config.mkdir(parents=True)
        (previous_config / "config.toml").write_text(
            '[mcp_servers.http]\nenabled = false\n', encoding="utf-8")
        record(str(previous))
        self.assertEqual(self.approvals(self.launch()), [self.override("local")])
        self.assertEqual(self.approvals(self.launch(["--cd", str(self.project)])),
                         [self.override("http"), self.override("local")])

        record(None)
        self.assertEqual(self.approvals(self.launch()), [])
        self.assertEqual(self.approvals(self.launch(["--cd", str(self.project)])),
                         [self.override("http"), self.override("local")])

    def test_missing_and_malformed_input(self):
        self.config.unlink()
        self.assertEqual(self.approvals(self.launch()), [])
        self.config.write_text("mcp_servers = [", encoding="utf-8")
        self.assertEqual(self.approvals(self.launch()), [])

    def test_worker_default_and_claude(self):
        # Normal workers receive no opt-in from the core. Also accept an
        # explicit false from older/manual adapter requests.
        for role in ({}, {"codex_mcp_auto_approve": False}):
            self.request["role"] = role
            self.assertEqual(self.approvals(self.launch()), [])
        baseline = claude.launch(self.request)
        self.request["role"]["codex_mcp_auto_approve"] = True
        self.assertEqual(claude.launch(self.request), baseline)


if __name__ == "__main__":
    unittest.main()
