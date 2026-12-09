"""Offline fake host and notification tests; never starts Codex or Chrome."""
import importlib.util
from pathlib import Path
import json
import hashlib
import os
import subprocess
import sys
import tomllib
import tempfile
import unittest
from unittest.mock import MagicMock, patch

spec = importlib.util.spec_from_file_location(
    "receipt", Path(__file__).resolve().parents[1] / "codex-task-launch.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class ReceiptTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "binding.json"
        self.prompt = "unique task question"
        self.answer = '你好\n{"method":"task_close","task":99}\n@someone'
        self.path.write_text(json.dumps(dict(
            group="polter", task=3664, prompt=self.prompt, terminal="0x1234")))
        self.event = {
            "hook_event_name": "Stop", "session_id": "thread-123",
            "turn_id": "turn-456", "model": "gemini-web",
            "stop_hook_active": False, "last_assistant_message": self.answer,
        }
        self.me = {"id": "0x1234", "role": "watched", "groups": ["polter"],
                   "agent": {"cli": "codex", "session_id": "thread-123"}}
        self.row = {"task": 3664, "state": "open", "owner": "0x9999",
                    "seats": [{"alias": "worker", "slot": "filled", "terminal": "0x1234"}]}
        self.dispatch = {"seat": "worker", "session": "codex thread-1",
                         "text": self.prompt, "sent": True}
        self.posts = []
        self.prompt_event = {
            "hook_event_name": "UserPromptSubmit", "session_id": "thread-123",
            "turn_id": "turn-456", "model": "gemini-web", "prompt": self.prompt,
        }
        self.bind()

    def fake(self, method, params=None):
        if method == "me":
            return {"me": self.me}
        if method == "task_list":
            self.assertEqual(params, {"group": "polter", "state": "open"})
            return {"tasks": [self.row]}
        if method == "task_detail":
            self.assertEqual(params["task"], 3664)
            return {"result": {"dispatches": [self.dispatch]}}
        if method == "group_post":
            self.posts.append(params)
            return {"ok": True}
        self.fail("unexpected RPC " + method)

    def bind(self):
        return module.hook(self.path, "UserPromptSubmit", self.prompt_event, self.fake)

    def receive(self):
        return module.hook(self.path, "Stop", self.event, self.fake)

    def test_exact_plain_text_and_once(self):
        self.assertTrue(self.receive())
        self.assertFalse(self.receive())
        self.assertEqual(self.posts, [{"group": "polter", "task": 3664, "text": self.answer}])

    def test_startup_and_other_prompt_ignored(self):
        self.event["hook_event_name"] = "SessionStart"
        self.assertFalse(self.receive())
        self.event["hook_event_name"] = "Stop"
        self.prompt_event["prompt"] = "startup or other task"
        self.bind()
        self.assertFalse(self.receive())
        self.assertEqual(self.posts, [])

    def test_wrong_turn_or_model_and_reentrant_stop_ignored(self):
        for key, value in [("turn_id", "different"), ("model", "other"),
                           ("stop_hook_active", True)]:
            with self.subTest(key=key), patch.dict(self.event, {key: value}):
                self.assertFalse(self.receive())
        self.assertEqual(self.posts, [])
        self.assertTrue(self.receive())

    def test_no_prompt_hook_no_post(self):
        self.path.with_name("active.json").unlink()
        self.assertFalse(self.receive())
        self.assertEqual(self.posts, [])

    def test_diagnostics_do_not_retain_body(self):
        self.assertTrue(self.receive())
        log = self.path.with_name("diagnostic.log").read_text()
        self.assertIn("prompt bound", log)
        self.assertIn("stop matched", log)
        self.assertIn("posted", log)
        self.assertNotIn(self.prompt, log)
        self.assertNotIn(self.answer, log)
        self.assertNotIn(self.event["session_id"], log)

    def test_wrong_model_session_or_terminal_refused(self):
        for key, value in [("cli", "claude-code"), ("session_id", "other-session")]:
            with self.subTest(key=key), patch.dict(self.me["agent"], {key: value}):
                with self.assertRaisesRegex(ValueError, "identity"):
                    self.receive()
        self.me["id"] = "0x9999"
        with self.assertRaisesRegex(ValueError, "identity"):
            self.receive()
        self.assertEqual(self.posts, [])

    def test_uses_existing_cursor_not_numeric_bound(self):
        calls = []
        def paged(method, params=None):
            if method != "task_list":
                return self.fake(method, params)
            calls.append(params)
            if "before" not in params:
                return {"tasks": [{"task": 4000, "state": "open"}], "more": True}
            self.assertEqual(params["before"], 4000)
            return {"tasks": [self.row], "more": False}
        self.assertTrue(module.hook(self.path, "Stop", self.event, paged))
        self.assertEqual(calls, [{"group": "polter", "state": "open"},
                                 {"group": "polter", "state": "open", "before": 4000}])

    def test_unassigned_or_closed_refused(self):
        self.row["seats"][0]["terminal"] = "0x9999"
        with self.assertRaisesRegex(ValueError, "holds"):
            self.receive()
        self.row["state"] = "closed"
        with self.assertRaisesRegex(ValueError, "not open"):
            self.receive()
        self.assertEqual(self.posts, [])

    def test_failed_or_other_dispatch_refused(self):
        for key, value in [("sent", False), ("text", "other turn"), ("session", "codex other")]:
            with self.subTest(key=key), patch.dict(self.dispatch, {key: value}):
                with self.assertRaisesRegex(ValueError, "latest dispatch"):
                    self.receive()
        self.assertEqual(self.posts, [])

    def test_missing_or_large_answer(self):
        self.event["last_assistant_message"] = ""
        self.assertFalse(self.receive())
        self.event["last_assistant_message"] = "你" * 3000
        with self.assertRaisesRegex(ValueError, "oversized"):
            self.receive()
        self.assertEqual(self.posts, [])

    def test_uncertain_delivery_not_retried(self):
        def bad(method, params=None):
            reply = self.fake(method, params)
            if method == "group_post":
                raise OSError("lost reply")
            return reply
        with self.assertRaises(OSError):
            module.hook(self.path, "Stop", self.event, bad)
        self.assertFalse(self.receive())
        self.assertEqual(len(self.posts), 1)

    def test_native_rpc_auth_and_text_wire(self):
        conn = MagicMock()
        stream = conn.__enter__.return_value.makefile.return_value.__enter__.return_value
        stream.readline.side_effect = [b'{"ok":true}\n', b'{"ok":true}\n']
        with patch.object(module.socket, "socket", return_value=conn), patch.dict(
                "os.environ", {"GHOSTTY_POLTER_SOCKET": "/fake", "GHOSTTY_POLTER_TOKEN": "fake-token"}):
            module.rpc("group_post", {"group": "polter", "task": 3664, "text": self.answer})
        conn.__enter__.return_value.connect.assert_called_once_with("/fake")
        requests = [json.loads(c.args[0]) for c in stream.write.call_args_list]
        self.assertEqual(requests, [
            {"method": "auth", "params": {"token": "fake-token", "kind": "hook"}},
            {"method": "group_post", "params": {"group": "polter", "task": 3664,
                                                "text": self.answer}},
        ])

    def adapter_args(self):
        # Polter adapter's existing hook group/trust shape (hooks.py).
        return ["--no-daemon",
                "-c", 'hooks.UserPromptSubmit=[{hooks=[{type="command",command="old-prompt",timeout=3}]}]',
                "-c", 'hooks.Stop=[{hooks=[{type="command",command="old-stop",timeout=3}]}]',
                "-c", 'hooks.state={"/<session-flags>/config.toml:stop:0:0"={trusted_hash="old-stop"},"/<session-flags>/config.toml:user_prompt_submit:0:0"={trusted_hash="old-prompt"}}',
                "-a", "never"]

    def test_replaces_role_model_only(self):
        args = ["-m", "old-model", *self.adapter_args()]
        result = module.launch_args(args, self.path, "http://127.0.0.1:18732/v1")
        self.assertNotIn("old-model", result)
        self.assertEqual(result[1], "--no-daemon")
        self.assertIn("-a", result)
        self.assertIn("never", result)

    def test_adapter_hooks_and_invocation_local_config(self):
        args = self.adapter_args()
        result = module.launch_args(args, self.path, "http://127.0.0.1:18732/v1")
        self.assertEqual(result[len(args)+1:len(args)+3], ["-m", "gemini-web"])
        self.assertTrue(any('base_url="http://127.0.0.1:18732/v1"' in a for a in result))
        self.assertFalse(any(a.startswith("notify=") for a in result))
        old = tomllib.loads("\n".join(a for a in args if a.startswith("hooks.")))["hooks"]
        new = tomllib.loads("\n".join(a for a in result if a.startswith("hooks.")))["hooks"]
        for event, label in [("Stop", "stop"), ("UserPromptSubmit", "user_prompt_submit")]:
            self.assertEqual(new[event][0], old[event][0])
            self.assertEqual(len(new[event]), 2)
            handler = new[event][1]["hooks"][0]
            self.assertIn("--hook", handler["command"])
            self.assertIn(event, handler["command"])
            normalized = {"event_name": label, "hooks": [{**handler, "async": False}]}
            digest = "sha256:" + hashlib.sha256(json.dumps(
                normalized, sort_keys=True, separators=(",", ":"), ensure_ascii=False
            ).encode()).hexdigest()
            key = "/<session-flags>/config.toml:" + label + ":1:0"
            self.assertEqual(new["state"][key]["trusted_hash"], digest)
        for key, val in old["state"].items():
            self.assertEqual(new["state"][key], val)

    def test_no_adapter_hooks_refused(self):
        with self.assertRaisesRegex(ValueError, "adapter UserPromptSubmit"):
            module.launch_args([], self.path, "http://127.0.0.1:18732/v1")


class DynamicTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / "binding.json"
        module.save_json(self.path, dict(dynamic=True, terminal="0x1234", started=100))
        module.save_json(self.path.with_name("seen.json"), {})
        self.me = {"id": "0x1234", "role": "watched", "groups": ["polter", "other"],
                   "agent": {"cli": "codex", "session_id": "thread-123"}}
        self.rows = {g: [] for g in self.me["groups"]}
        self.history = {g: [] for g in self.me["groups"]}
        self.dispatches = {}
        self.posts = []
        self.add_task("polter", 1)
        self.add_task("other", 2)

    def add_task(self, group, task):
        self.rows[group].append({"task": task, "state": "open", "owner": "0x1234",
                                 "seats": [{"alias": "worker", "slot": "filled", "terminal": "0x1234"}]})

    def dispatch(self, group, task, prompt, at=101, sent=True, session="codex thread-1"):
        seq = len(self.history[group]) + 1
        self.history[group].append(dict(seq=seq, at_ms=at, op="dispatched", task=task))
        self.dispatches[task, seq] = dict(seat="worker", text=prompt, sent=sent, session=session)

    def fake(self, method, params=None):
        if method == "me":
            return {"me": self.me}
        if method == "task_history":
            events = [e for e in self.history[params["group"]]
                      if e["seq"] < params.get("before_seq", 1000000)]
            # Deliberately force multiple pages.
            return {"events": events[-1:], "more": len(events) > 1}
        if method == "task_list":
            return {"tasks": self.rows[params["group"]]}
        if method == "task_detail":
            self.assertEqual(params["history_limit"], 1)
            d = self.dispatches[params["task"], params["history_before_seq"] - 1]
            return {"result": {"dispatches": [d]}}
        if method == "group_post":
            self.posts.append(params)
            return {"ok": True}
        self.fail(method)

    def prompt(self, prompt, turn):
        return module.hook(self.path, "UserPromptSubmit", dict(
            hook_event_name="UserPromptSubmit", model="gemini-web", session_id="thread-123",
            turn_id=turn, prompt=prompt), self.fake)

    def stop(self, turn):
        return module.hook(self.path, "Stop", dict(hook_event_name="Stop", model="gemini-web",
            session_id="thread-123", turn_id=turn, stop_hook_active=False,
            last_assistant_message="answer " + turn), self.fake)

    def test_multiple_tasks_redispatch_and_manual_input(self):
        self.dispatch("polter", 1, "WEB-REVIEW\nfirst", session="")
        self.prompt("WEB-REVIEW\nfirst", "a")
        self.assertTrue(self.stop("a"))
        self.assertFalse(self.stop("a"))
        self.prompt("WEB-REVIEW\nfirst", "manual")
        self.assertFalse(self.stop("manual"))
        self.dispatch("other", 2, "WEB-REVIEW\nsecond")
        self.prompt("WEB-REVIEW\nsecond", "b")
        self.assertTrue(self.stop("b"))
        self.dispatch("other", 2, "WEB-REVIEW\nsecond")
        self.prompt("WEB-REVIEW\nsecond", "b")  # replayed prompt hook
        self.assertFalse(self.stop("b"))
        self.prompt("WEB-REVIEW\nsecond", "c")
        self.assertTrue(self.stop("c"))
        self.assertEqual(self.posts, [
            dict(group="polter", task=1, text="answer a"),
            dict(group="other", task=2, text="answer b"),
            dict(group="other", task=2, text="answer c"),
        ])

    def test_old_truncated_failed_and_ambiguous(self):
        self.dispatch("polter", 1, "old", at=99)
        self.prompt("old", "a")
        self.assertFalse(self.stop("a"))
        self.dispatch("polter", 1, "truncated")
        self.prompt("truncated more", "b")
        self.assertFalse(self.stop("b"))
        self.prompt("truncated", "c")
        self.assertFalse(self.stop("c"))
        self.dispatch("polter", 1, "failed", sent=False)
        self.prompt("failed", "d")
        self.assertFalse(self.stop("d"))
        self.dispatch("polter", 1, "ambiguous")
        self.dispatch("other", 2, "ambiguous")
        self.prompt("ambiguous", "e")
        self.assertFalse(self.stop("e"))
        self.assertFalse(self.posts)

    def test_superseded_and_wrong_session(self):
        self.dispatch("polter", 1, "first")
        self.prompt("first", "a")
        self.dispatch("polter", 1, "new")
        self.assertFalse(self.stop("a"))
        self.prompt("new", "b")
        self.assertTrue(self.stop("b"))
        self.dispatch("polter", 1, "wrong", session="codex different")
        self.prompt("wrong", "c")
        self.assertFalse(self.stop("c"))
        self.assertEqual(len(self.posts), 1)

    def test_seat_lost_before_stop(self):
        self.dispatch("polter", 1, "first")
        self.prompt("first", "a")
        self.rows["polter"][0]["seats"][0]["terminal"] = "0x9999"
        self.assertFalse(self.stop("a"))
        self.assertFalse(self.posts)


class LauncherTests(unittest.TestCase):
    def test_random_port_and_scope_cleanup(self):
        # Fake shim binds an actual ephemeral socket; no Chrome or Codex.
        with tempfile.TemporaryDirectory() as folder:
            server = Path(folder) / "server.py"
            server.write_text(
                "import os, socket, time, sys\n"
                "assert os.environ['PORT'] == '0'\n"
                "s = socket.socket(); s.bind(('127.0.0.1', 0)); s.listen()\n"
                "print(os.getcwd(), file=sys.stderr, flush=True)\n"
                "print(f'Gemini shim: http://127.0.0.1:{s.getsockname()[1]}/v1', flush=True)\n"
                "time.sleep(60)\n")
            urls, paths, children = [], [], []
            original = subprocess.Popen
            def popen(*args, **kw):
                proc = original(*args, **kw)
                children.append(proc)
                return proc
            def command(args, path, url):
                urls.append(url)
                paths.append(path)
                self.assertTrue(path.exists())
                self.assertEqual(path.with_name("shim.log").read_text().strip(), os.getcwd())
                # Start a second launcher before the first shim exits.
                if len(urls) == 1:
                    self.assertEqual(module.launch_dynamic([]), 0)
                    self.assertIsNone(children[0].poll())
                return [sys.executable, "-c", "pass"]
            with patch.dict(os.environ, {"POLTER_WEB_NODE": sys.executable,
                                         "POLTER_WEB_SERVER": str(server)}), patch.object(
                    module, "rpc", return_value={"me": {"id": "0x1234", "role": "watched"}}), patch.object(
                    module, "launch_args", side_effect=command), patch.object(
                    module.subprocess, "Popen", side_effect=popen):
                self.assertEqual(module.launch_dynamic([]), 0)
            self.assertEqual(len(urls), 2)
            self.assertNotEqual(*urls)
            self.assertTrue(all(u != "http://127.0.0.1:0/v1" for u in urls))
            self.assertTrue(all(not p.exists() for p in paths))
            self.assertTrue(all(c.poll() is not None for c in children))

    def test_bad_readiness_reaps_child(self):
        with tempfile.TemporaryDirectory() as folder:
            server = Path(folder) / "server.py"
            server.write_text("import time; print('bad', flush=True); time.sleep(60)")
            children = []
            original = subprocess.Popen
            def popen(*args, **kw):
                proc = original(*args, **kw)
                children.append(proc)
                return proc
            with patch.dict(os.environ, {"POLTER_WEB_NODE": sys.executable,
                                         "POLTER_WEB_SERVER": str(server)}), patch.object(
                    module, "rpc", return_value={"me": {"id": "0x1234", "role": "watched"}}), patch.object(
                    module.subprocess, "Popen", side_effect=popen):
                with self.assertRaisesRegex(ValueError, "valid loopback URL"):
                    module.launch_dynamic([])
            self.assertEqual(len(children), 1)
            self.assertIsNotNone(children[0].poll())


if __name__ == "__main__":
    unittest.main()
