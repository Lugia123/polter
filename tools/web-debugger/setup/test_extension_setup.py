import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[3]
PLUGIN = ROOT / "plugins" / "web-debugger"
SCRIPT = PLUGIN / "setup" / "extension.py"
SPEC = importlib.util.spec_from_file_location("extension_setup", SCRIPT)
setup = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(setup)


class ExtensionSetupTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.plugin = root / "bundle"
        self.plugin.mkdir()
        shutil.copyfile(PLUGIN / "plugin.json", self.plugin / "plugin.json")
        self.payload = self.plugin / setup.DIRECTORY
        shutil.copytree(PLUGIN / setup.DIRECTORY, self.payload)
        self.live = root / "user" / setup.DIRECTORY

    def command(self, command="check", apply=False):
        result = {}
        status = setup.run(command, apply, self.plugin, self.live, result,
                           accept_debugger=command in {"prepare", "update"})
        return status, result

    def release(self, version):
        for file in (self.plugin / "plugin.json", self.payload / "manifest.json"):
            data = json.loads(file.read_text(encoding="utf-8"))
            data["version"] = version
            file.write_text(json.dumps(data), encoding="utf-8")

    def version(self, path=None):
        return setup.owned(path or self.live)["version"]

    def test_flags_are_explicit_and_plan_creates_nothing(self):
        self.assertEqual(self.command("prepare")[0], "prepare_available")
        self.assertFalse(self.live.parent.exists())
        result = subprocess.run([sys.executable, "-B", str(SCRIPT), "prepare", "--a"],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 2)
        self.assertEqual(json.loads(result.stdout)["status"], "invalid_arguments")

    def test_apply_requires_debugger_confirmation_before_writing(self):
        result = {}
        with self.assertRaisesRegex(setup.Refusal, "requires Chrome debugger permission"):
            setup.run("prepare", True, self.plugin, self.live, result)
        self.assertIn("debugger_permission_notice", result)
        self.assertFalse(self.live.parent.exists())

    def test_macos_bundle_requires_the_fixed_chrome_id(self):
        self.assertEqual(setup.bundle(self.plugin, macos=True)["version"], "0.2.1")
        path = self.payload / "manifest.json"
        manifest = json.loads(path.read_text(encoding="utf-8"))
        del manifest["key"]
        path.write_text(json.dumps(manifest), encoding="utf-8")
        with self.assertRaisesRegex(setup.Refusal, "wrong fixed extension ID"):
            setup.bundle(self.plugin, macos=True)

    def test_incomplete_payload_does_not_replace_active_version(self):
        self.command("prepare", True)
        self.release("0.3.0")
        for filename in sorted(setup.PAYLOAD):
            with self.subTest(filename=filename):
                path = self.payload / filename
                contents = path.read_bytes()
                path.unlink()
                try:
                    with self.assertRaisesRegex(setup.Refusal, "Missing bundled files"):
                        self.command("update", True)
                    self.assertEqual(self.version(), "0.2.1")
                finally:
                    path.write_bytes(contents)
        popup = self.payload / "popup.html"
        popup.write_text(popup.read_text(encoding="utf-8").replace("popup.js", "absent.js"),
                         encoding="utf-8")
        with self.assertRaisesRegex(setup.Refusal, "popup does not load"):
            self.command("update", True)

    def test_refuses_unowned_files_before_overwriting(self):
        self.command("prepare", True)
        self.release("0.3.0")
        user_file = self.live / "my-notes.txt"
        user_file.write_text("keep", encoding="utf-8")
        with self.assertRaisesRegex(setup.Refusal, "differ from the install receipt"):
            self.command("update", True)
        self.assertEqual(user_file.read_text(encoding="utf-8"), "keep")

    def test_refuses_broader_chrome_permissions(self):
        path = self.payload / "manifest.json"
        manifest = json.loads(path.read_text(encoding="utf-8"))
        for change in (
            {"permissions": ["activeTab", "scripting", "debugger", "nativeMessaging"]},
            {"permissions": ["activeTab", "scripting"],
             "optional_permissions": ["nativeMessaging", "debugger"]},
            {"optional_permissions": ["nativeMessaging", "tabs"]},
            {"host_permissions": ["<all_urls>"]},
            {"optional_host_permissions": ["<all_urls>"]},
        ):
            with self.subTest(change=change):
                path.write_text(json.dumps(manifest | change), encoding="utf-8")
                with self.assertRaisesRegex(setup.Refusal, "Chrome permissions"):
                    self.command()

    def test_upgrade_and_rollback_the_shipped_0_1_0_payload(self):
        # This fixture preserves the bytes shipped in 346ba07d7.
        fixture = Path(__file__).resolve().parent / "fixtures" / "extension-0.1.0"
        shutil.copytree(fixture, self.live)
        files = setup.inventory(self.live)
        receipt = {"format": 1, "plugin": "web-debugger", "version": "0.1.0", "files": files}
        (self.live / setup.RECEIPT).write_text(json.dumps(receipt), encoding="utf-8")
        legacy_manifest = json.loads((self.live / "manifest.json").read_text(encoding="utf-8"))
        self.assertNotIn("optional_permissions", legacy_manifest)
        self.assertEqual(self.command()[0], "update_available")
        self.assertEqual(self.command("update", True)[0], "updated")
        self.assertEqual(self.version(), "0.2.1")
        self.assertEqual(self.command()[0], "up_to_date")
        self.assertEqual(self.command("rollback")[0], "rollback_available")
        self.assertEqual(self.command("rollback", True)[0], "rolled_back")
        self.assertEqual(setup.owned(self.live), receipt)
        self.assertEqual(self.command()[0], "update_available")

    def test_publish_failure_keeps_earlier_backup_and_retries_update(self):
        self.command("prepare", True)
        self.release("0.3.0")
        self.command("update", True)
        older = self.live.with_name(".backup-0.2.1")
        self.release("0.4.0")
        original = setup.rename

        def fail_publish(source, target, **options):
            if source.name == "staged" and target == self.live:
                raise OSError("cannot publish")
            return original(source, target, **options)

        with patch.object(setup, "rename", side_effect=fail_publish):
            with self.assertRaisesRegex(OSError, "cannot publish"):
                self.command("update", True)
        self.assertEqual(self.version(older), "0.2.1")
        self.assertEqual(self.version(), "0.3.0")
        self.assertEqual(self.command("update")[0], "resume_available")
        self.assertEqual(self.command("update", True)[0], "updated")
        self.assertEqual(self.version(), "0.4.0")
        self.assertEqual(self.version(older), "0.2.1")

    def test_rollback_retry_never_exchanges_the_newer_version_back(self):
        self.command("prepare", True)
        self.release("0.3.0")
        self.command("update", True)
        with patch.object(setup, "finish_transaction", side_effect=OSError("interrupted")):
            with self.assertRaisesRegex(OSError, "interrupted"):
                self.command("rollback", True)
        self.assertEqual(self.version(), "0.2.1")
        self.assertEqual(self.command("rollback", True)[0], "rolled_back")
        self.assertEqual(self.version(), "0.2.1")
        with self.assertRaisesRegex(setup.Refusal, "No older extension"):
            self.command("rollback", True)
        self.assertEqual(self.version(), "0.2.1")

    def test_changes_to_live_during_copy_are_preserved(self):
        self.command("prepare", True)
        self.release("0.3.0")
        original = setup.shutil.copytree
        user_file = self.live / "changed-during-copy"

        def change_after_copy(source, target, *args, **options):
            result = original(source, target, *args, **options)
            if Path(source) == self.payload:
                user_file.write_text("keep", encoding="utf-8")
            return result

        with patch.object(setup.shutil, "copytree", side_effect=change_after_copy):
            with self.assertRaisesRegex(setup.Refusal, "differ from the install receipt"):
                self.command("update", True)
        self.assertEqual(user_file.read_text(encoding="utf-8"), "keep")

    def test_changes_to_live_during_move_are_reverified_and_preserved(self):
        self.command("prepare", True)
        self.release("0.3.0")
        original = setup.rename

        def change_during_move(source, target, **options):
            if (source == self.live and target.name == "displaced"
                    or target == self.live and options.get("exchange")):
                (self.live / "changed-during-move").write_text("keep", encoding="utf-8")
            return original(source, target, **options)

        with patch.object(setup, "rename", side_effect=change_during_move):
            with self.assertRaisesRegex(setup.Refusal, "differ from the install receipt"):
                self.command("update", True)
        self.assertEqual((self.live / "changed-during-move").read_text(encoding="utf-8"), "keep")
        saved = self.live.with_name(".backup-0.2.1")
        self.assertEqual(self.version(saved), "0.2.1")


if __name__ == "__main__":
    unittest.main()
