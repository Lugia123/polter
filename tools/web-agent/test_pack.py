"""Offline acceptance for the exact resource artifact, never invoking Chrome."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

import pack


class ResourceTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.artifact = Path(self.temp.name) / "web-agent"
        shutil.copytree(pack.SOURCE, self.artifact)
        self.trusted = pack.SOURCE / pack.MANIFEST

    def test_exact_source_inventory(self):
        pack.verify(self.artifact, self.trusted)
        self.assertEqual(len(pack.inventory(self.artifact)), len(pack.FILES) + 1)

    def test_extra_file_rejected(self):
        (self.artifact / "unexpected.txt").write_text("fixture")
        with self.assertRaisesRegex(ValueError, "unexpected/missing paths"):
            pack.verify(self.artifact, self.trusted)

    def test_stale_fixture_release_rejected(self):
        (self.artifact / "chrome-extension/test-page.html").write_text("stale fixture")
        with self.assertRaisesRegex(ValueError, "unexpected/missing paths"):
            pack.verify(self.artifact, self.trusted)

    def test_retired_workspace_rejected(self):
        (self.artifact / "chrome-extension/workspace.html").write_text("retired workflow")
        with self.assertRaisesRegex(ValueError, "unexpected/missing paths"):
            pack.verify(self.artifact, self.trusted)

    def test_missing_file_rejected(self):
        (self.artifact / "settings.json").unlink()
        with self.assertRaisesRegex(ValueError, "unexpected/missing paths"):
            pack.verify(self.artifact, self.trusted)

    def test_modified_payload_rejected(self):
        (self.artifact / "settings.json").write_text('{"enabled":true}')
        with self.assertRaisesRegex(ValueError, "bytes do not match"):
            pack.verify(self.artifact, self.trusted)

    def test_self_rehashed_tamper_rejected(self):
        (self.artifact / "settings.json").write_text('{"enabled":true}')
        (self.artifact / pack.MANIFEST).write_text(json.dumps(pack.metadata(self.artifact)))
        with self.assertRaisesRegex(ValueError, "manifest does not match"):
            pack.verify(self.artifact, self.trusted)

    def test_symlink_rejected(self):
        path = self.artifact / "settings.json"
        path.unlink()
        path.symlink_to(pack.SOURCE / "settings.json")
        with self.assertRaisesRegex(ValueError, "symlink prohibited"):
            pack.verify(self.artifact, self.trusted)

    def test_shipped_list_names_preview_once(self):
        text = (pack.ROOT / "src/build/GhosttyResources.zig").read_text()
        list_text = text.split("const shipped = [_][]const u8{", 1)[1].split("\n        };", 1)[0]
        self.assertEqual(list_text.count('"web-agent"'), 1)


class ResourceCliTests(unittest.TestCase):
    """Exercise the real command entry, not a direct call to pack.verify."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        self.artifact = root / "artifact"
        shutil.copytree(pack.SOURCE, self.artifact)
        # External trust root; the attacker can edit every artifact byte.
        self.trusted = root / "trusted.json"
        shutil.copyfile(pack.SOURCE / pack.MANIFEST, self.trusted)

    def command(self, verb, directory, trusted=None):
        args = [sys.executable, "-B", str(Path(pack.__file__).resolve()), verb, str(directory)]
        if trusted is not None:
            args.extend(["--trusted", str(trusted)])
        return subprocess.run(args, capture_output=True, text=True, check=False)

    def assertRejected(self, result, reason):
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(reason, result.stderr)
        self.assertNotIn("verified ", result.stdout)

    def test_cli_verify_valid_artifact(self):
        for trusted in (None, self.trusted):
            with self.subTest(trusted=trusted):
                result = self.command("verify", self.artifact, trusted)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"verified {len(pack.FILES)} SHA-256 files", result.stdout)

    def test_cli_create_then_verify(self):
        fresh = Path(self.temp.name) / "fresh"
        created = self.command("create", fresh, self.trusted)
        self.assertEqual(created.returncode, 0, created.stderr)
        verified = self.command("verify", fresh, self.trusted)
        self.assertEqual(verified.returncode, 0, verified.stderr)
        self.assertEqual(set(pack.inventory(fresh)), set(pack.FILES) | {pack.MANIFEST})

    def test_cli_verify_missing_directory(self):
        self.assertRejected(self.command("verify", self.artifact / "absent", self.trusted),
                            "artifact root must be a real directory")

    def test_cli_verify_missing_payload(self):
        (self.artifact / "settings.json").unlink()
        self.assertRejected(self.command("verify", self.artifact, self.trusted),
                            "unexpected/missing paths")

    def test_cli_verify_modified_payload(self):
        (self.artifact / "settings.json").write_text('{"enabled":true}')
        self.assertRejected(self.command("verify", self.artifact, self.trusted),
                            "bytes do not match")

    def test_cli_verify_self_rehashed_tamper(self):
        (self.artifact / "settings.json").write_text('{"enabled":true}')
        (self.artifact / pack.MANIFEST).write_text(json.dumps(pack.metadata(self.artifact)))
        self.assertRejected(self.command("verify", self.artifact, self.trusted),
                            "manifest does not match")

    def test_cli_verify_honors_explicit_trusted_path(self):
        self.trusted.write_text('{}')
        self.assertRejected(self.command("verify", self.artifact, self.trusted),
                            "manifest does not match")
