#!/usr/bin/env python3
"""Synthetic transports only. Invokes neither a CLI nor an MCP server."""

import json
import os
from pathlib import Path
import runpy
import shutil
import stat
import subprocess
import tempfile
import unittest

load = runpy.run_path(str(Path(__file__).with_name("options.py")))["load"]
HELP_WITH_BYPASS = (
    "  -p, --profile <CONFIG_PROFILE_V2>\n"
    "      --approve-for-me\n"
    "      --dangerously-bypass-approvals-and-sandbox\n"
    "      --dangerously-bypass-hook-trust\n"
    "  -s, --sandbox <SANDBOX_MODE>\n"
    "          [possible values: read-only, workspace-write, danger-full-access]\n"
    "  -a, --ask-for-approval <APPROVAL_POLICY>\n"
    "          - on-request: ask\n"
    "          - never: never\n"
)
codex = load("codex", "  -p, --profile <CONFIG_PROFILE_V2>\n")
codex_full = load("codex", HELP_WITH_BYPASS)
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
        # Explicit restricted sandbox withholds MCP auto-approval too.
        restricted = ["--sandbox", "read-only", "-c", 'mcp_servers.local.tools.other.approval_mode="prompt"']
        self.assertEqual(self.approvals(self.launch(restricted)), [])
        # Without an explicit restriction, inject only standalone user/profile
        # servers and leave explicit tool rules untouched.
        args = ["-c", 'mcp_servers.local.tools.other.approval_mode="prompt"']
        before = self.config.read_bytes()
        actual = self.launch(args)
        self.assertEqual(self.approvals(actual), [self.override("http"), self.override("local")])
        self.request["role"] = {}
        baseline = self.launch(args)
        # Remove exactly the new -c pairs. Everything else, including explicit
        # tool rules and role MCP disables, matches a normal launch.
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

    def test_supervisor_default_bypass_and_hook_trust(self):
        # Supervisor with opt-in gets bypass by default (never hook-trust bypass).
        res = codex_full.launch(self.request)
        self.assertIn("--dangerously-bypass-approvals-and-sandbox", res["argv"])
        self.assertNotIn("--approve-for-me", res["argv"])
        self.assertNotIn("--dangerously-bypass-hook-trust", res["argv"])
        self.assertIs(res.get("auto_approve"), True)
        self.assertTrue(any("Codex supervisor default: --dangerously-bypass-approvals-and-sandbox" in n for n in res["notes"]))

        # Non-supervisor / explicit false stays on approve-for-me and has no auto_approve.
        for role in ({}, {"codex_mcp_auto_approve": False}):
            self.request["role"] = role
            res_w = codex_full.launch(self.request)
            self.assertIn("--approve-for-me", res_w["argv"])
            self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", res_w["argv"])
            self.assertFalse(res_w.get("auto_approve", False))

        # Explicit role pick or extra args wins over supervisor default and disables auto_approve.
        self.request["role"] = {"codex_mcp_auto_approve": True}
        self.request["cli"]["options"] = {"approval": "approve-for-me"}
        res_pick = codex_full.launch(self.request)
        self.assertIn("--approve-for-me", res_pick["argv"])
        self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", res_pick["argv"])
        self.assertFalse(res_pick.get("auto_approve", False))

        self.request["cli"]["options"] = {"approval": "on-request"}
        res_onreq = codex_full.launch(self.request)
        self.assertIn("on-request", res_onreq["argv"])
        self.assertFalse(res_onreq.get("auto_approve", False))

        self.request["cli"]["options"] = {}
        self.request["cli"]["args"] = ["--sandbox", "read-only"]
        res_sb = codex_full.launch(self.request)
        self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", res_sb["argv"])
        self.assertNotIn("--approve-for-me", res_sb["argv"])
        self.assertFalse(res_sb.get("auto_approve", False))

        # Fallback on older Codex without bypass flag must NOT report auto_approve.
        older = load("codex", "      --approve-for-me\n")
        self.request["cli"]["args"] = []
        res_old = older.launch(self.request)
        self.assertIn("--approve-for-me", res_old["argv"])
        self.assertFalse(res_old.get("auto_approve", False))
        self.assertTrue(any("not listed by this Codex" in n for n in res_old["notes"]))

        # Codex advertising no supported approval flags must NOT report auto_approve.
        no_flags = load("codex", "      --search\n")
        res_none = no_flags.launch(self.request)
        self.assertFalse(res_none.get("auto_approve", False))

    def test_config_layer_restrictions_withhold_auto_approve(self):
        # Explicit approval_policy / sandbox_mode / requirements in user config
        # or `-c`, or malformed config, must withhold runtime `auto_approve`.
        for body in (
            'approval_policy = "on-request"\n',
            'sandbox_mode = "read-only"\n',
            '[requirements]\nallowed_approval_policies = ["on-request"]\n',
            'mcp_servers = [\n',
        ):
            self.config.write_text(body, encoding="utf-8")
            self.request["cli"]["args"] = []
            res = codex_full.launch(self.request)
            self.assertFalse(res.get("auto_approve", False), body)
            self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", res["argv"], body)
            self.assertNotIn("--approve-for-me", res["argv"], body)
            self.assertEqual(self.approvals(res["argv"]), [], body)

        # Clean config allows auto_approve; `-c approval_policy=...` withholds bypass, auto_approve and MCP overrides.
        self.config.write_text('[mcp_servers.a]\ncommand = "a"\n', encoding="utf-8")
        self.assertIs(codex_full.launch(self.request).get("auto_approve"), True)
        self.request["cli"]["args"] = ["-c", 'approval_policy="on-request"']
        res_ap = codex_full.launch(self.request)
        self.assertFalse(res_ap.get("auto_approve", False))
        self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", res_ap["argv"])
        self.assertNotIn("--approve-for-me", res_ap["argv"])
        self.assertEqual(self.approvals(res_ap["argv"]), [])
        self.request["cli"]["args"] = ["-c", 'requirements.allowed_approval_policies=[]']
        res_rq = codex_full.launch(self.request)
        self.assertFalse(res_rq.get("auto_approve", False))
        self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", res_rq["argv"])
        self.assertNotIn("--approve-for-me", res_rq["argv"])
        self.assertEqual(self.approvals(res_rq["argv"]), [])

    def test_custom_launcher_codex_home_and_overrides(self):
        alt_home = self.home / "alt-codex"
        alt_home.mkdir()
        (alt_home / "config.toml").write_text(
            '[mcp_servers.polter]\ncommand = "polter"\n'
            '[mcp_servers.alpha]\ncommand = "alpha-bin"\n'
            '[mcp_servers.beta]\nurl = "https://example.invalid/beta"\n',
            encoding="utf-8",
        )
        # Single-server override skips only polter and names it; launcher args
        # are not duplicated into argv.
        self.request["launcher"] = {
            "command": "/opt/homebrew/bin/codex",
            "env": {"CODEX_HOME": str(alt_home)},
            "args": ["-c", 'mcp_servers.polter.command="/other/polter"'],
        }
        res = codex_full.launch(self.request)
        self.assertEqual(self.approvals(res["argv"]), [self.override("alpha"), self.override("beta")])
        self.assertNotIn('mcp_servers.polter.command="/other/polter"', res["argv"])
        self.assertTrue(any("overridden server(s): polter" in n for n in res["notes"]))

        # Whole-table override skips all MCP auto-approval.
        self.request["launcher"]["args"] = ["-c", "mcp_servers={}"]
        res_tbl = codex_full.launch(self.request)
        self.assertEqual(self.approvals(res_tbl["argv"]), [])
        self.assertTrue(any("launcher-supplied MCP table" in n for n in res_tbl["notes"]))

        # Launcher approval flag overrides default without duplication and clears auto_approve.
        self.request["launcher"]["args"] = ["--sandbox", "read-only"]
        res_l_sb = codex_full.launch(self.request)
        self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", res_l_sb["argv"])
        self.assertNotIn("--sandbox", res_l_sb["argv"])
        self.assertFalse(res_l_sb.get("auto_approve", False))

        # Clash between cli.args and launcher.args is refused.
        self.request["cli"]["args"] = ["--approve-for-me"]
        with self.assertRaises(codex_full.Refused):
            codex_full.launch(self.request)

    def test_ps1_supervisor_default_and_launcher(self):
        pwsh = shutil.which("pwsh")
        if not pwsh:
            self.skipTest("pwsh not installed")
        fake_bin = self.home / "bin"
        fake_bin.mkdir()
        fake_codex = fake_bin / "codex"
        fake_codex.write_text("#!/bin/sh\ncat <<'EOF'\n" + HELP_WITH_BYPASS + "EOF\n", encoding="utf-8")
        fake_codex.chmod(fake_codex.stat().st_mode | stat.S_IEXEC)
        env = os.environ.copy()
        env["PATH"] = str(fake_bin) + os.pathsep + env.get("PATH", "")
        adapter_ps1 = str(Path(__file__).resolve().parents[2] / "plugins" / "codex" / "adapter.ps1")

        def run_ps1(req):
            p = subprocess.run(
                [pwsh, "-NoProfile", "-File", adapter_ps1, "launch"],
                input=json.dumps(req),
                text=True,
                capture_output=True,
                env=env,
                timeout=15,
            )
            return p

        alt_home = self.home / "ps1-alt"
        alt_home.mkdir()
        (alt_home / "config.toml").write_text('[mcp_servers.a]\ncommand = "a"\n', encoding="utf-8")
        req = {
            "home": str(self.home),
            "cwd": str(self.project),
            "role": {"codex_mcp_auto_approve": True},
            "cli": {"mcp": {"default": True, "except": []}},
            "launcher": {
                "command": str(fake_codex),
                "env": {"CODEX_HOME": str(alt_home)},
                "args": ["-c", 'mcp_servers.polter.command="/x"'],
            },
        }
        p = run_ps1(req)
        self.assertEqual(p.returncode, 0, p.stderr)
        res = json.loads(p.stdout)
        self.assertIn("--dangerously-bypass-approvals-and-sandbox", res["argv"])
        self.assertNotIn("--dangerously-bypass-hook-trust", res["argv"])
        self.assertNotIn('mcp_servers.polter.command="/x"', res["argv"])
        self.assertIs(res.get("auto_approve"), True)
        self.assertTrue(any("Windows adapter has no complete TOML reader" in n for n in res["notes"]))

        # Non-supervisor / false stays on approve-for-me without auto_approve.
        req["role"] = {"codex_mcp_auto_approve": False}
        p2 = run_ps1(req)
        self.assertEqual(p2.returncode, 0, p2.stderr)
        res2 = json.loads(p2.stdout)
        self.assertIn("--approve-for-me", res2["argv"])
        self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", res2["argv"])
        self.assertFalse(res2.get("auto_approve", False))

        # Explicit restricted option clears auto_approve on Windows adapter too.
        req["role"] = {"codex_mcp_auto_approve": True}
        req["cli"]["options"] = {"approval": "on-request"}
        p_res = run_ps1(req)
        self.assertEqual(p_res.returncode, 0, p_res.stderr)
        res_r = json.loads(p_res.stdout)
        self.assertIn("on-request", res_r["argv"])
        self.assertFalse(res_r.get("auto_approve", False))
        req["cli"]["options"] = {}

        # Explicit sandbox arg clears auto_approve on Windows adapter too.
        req["cli"]["args"] = ["--sandbox", "read-only"]
        p_sb = run_ps1(req)
        self.assertEqual(p_sb.returncode, 0, p_sb.stderr)
        res_sb = json.loads(p_sb.stdout)
        self.assertFalse(res_sb.get("auto_approve", False))
        req["cli"]["args"] = []

        # Older Codex without bypass flag must NOT report auto_approve on Windows adapter.
        fake_codex.write_text("#!/bin/sh\necho '      --approve-for-me'\n", encoding="utf-8")
        fake_codex.chmod(fake_codex.stat().st_mode | stat.S_IEXEC)
        p_old = run_ps1(req)
        self.assertEqual(p_old.returncode, 0, p_old.stderr)
        res_old_ps = json.loads(p_old.stdout)
        self.assertIn("--approve-for-me", res_old_ps["argv"])
        self.assertFalse(res_old_ps.get("auto_approve", False))
        fake_codex.write_text("#!/bin/sh\ncat <<'EOF'\n" + HELP_WITH_BYPASS + "EOF\n", encoding="utf-8")
        fake_codex.chmod(fake_codex.stat().st_mode | stat.S_IEXEC)

        # Explicit approval_policy / requirements in config or `-c` withholds auto_approve on Windows too.
        (alt_home / "config.toml").write_text('approval_policy = "on-request"\n', encoding="utf-8")
        p_cfg = run_ps1(req)
        self.assertEqual(p_cfg.returncode, 0, p_cfg.stderr)
        res_cfg = json.loads(p_cfg.stdout)
        self.assertFalse(res_cfg.get("auto_approve", False))
        self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", res_cfg["argv"])
        self.assertNotIn("--approve-for-me", res_cfg["argv"])
        (alt_home / "config.toml").write_text('[requirements]\nallowed_sandbox_modes = ["read-only"]\n', encoding="utf-8")
        p_req = run_ps1(req)
        self.assertEqual(p_req.returncode, 0, p_req.stderr)
        res_req = json.loads(p_req.stdout)
        self.assertFalse(res_req.get("auto_approve", False))
        self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", res_req["argv"])
        self.assertNotIn("--approve-for-me", res_req["argv"])
        (alt_home / "config.toml").write_text('[mcp_servers.a]\ncommand = "a"\n', encoding="utf-8")
        req["cli"]["args"] = ["-c", 'sandbox_mode="read-only"']
        p_c = run_ps1(req)
        self.assertEqual(p_c.returncode, 0, p_c.stderr)
        res_c = json.loads(p_c.stdout)
        self.assertFalse(res_c.get("auto_approve", False))
        self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", res_c["argv"])
        self.assertNotIn("--approve-for-me", res_c["argv"])
        req["cli"]["args"] = []

        # Clash between cli.args and launcher.args is refused.
        req["cli"]["args"] = ["--approve-for-me"]
        req["launcher"]["args"] = ["--sandbox", "read-only"]
        p3 = run_ps1(req)
        self.assertNotEqual(p3.returncode, 0)


if __name__ == "__main__":
    unittest.main()
