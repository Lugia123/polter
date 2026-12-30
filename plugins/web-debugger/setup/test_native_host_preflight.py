import base64
import json
from pathlib import Path
import shutil
import sys
import tempfile
import unittest

import extension
import native_host_preflight as preflight
import native_host_registration as registration


class RegistrationPreflightTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name).resolve()
        self.app = root / "Polter.app"
        self.home = root / "account"
        self.system = root / "system"
        source = Path(__file__).resolve().parents[1]
        key = json.loads((source / extension.DIRECTORY / "manifest.json").read_text())["key"]
        self.policy = preflight._PublisherPolicy(
            extension.MAC_EXTENSION_ID,
            key,
            Path("Contents/Resources/web-debugger"),
            Path("Contents/Helpers") / preflight.HOST_BINARY,
            Path("Contents/Helpers") / preflight.HOSTS["debug"][1],
            Path("Contents/Helpers") / preflight.HOSTS["attach"][1],
        )
        self.plugin = self.app / self.policy.plugin_subpath
        self.manifest = self.plugin / extension.DIRECTORY / "manifest.json"
        shutil.copytree(source / extension.DIRECTORY, self.manifest.parent)
        # Host registration fixtures do not execute extension code.
        for asset in extension.PAYLOAD:
            path = self.manifest.parent / asset
            if not path.exists() and asset.endswith(".js"):
                path.write_text("// fixture asset\n", encoding="utf-8")
        shutil.copyfile(source / "plugin.json", self.plugin / "plugin.json")
        host = self.app / self.policy.host_subpath
        host.parent.mkdir(parents=True)
        for path in (host, self.app / self.policy.debug_host_subpath, self.app / self.policy.attach_host_subpath):
            path.write_bytes(b"fixture host bytes; never executed")
            path.chmod(0o700)
        self.inventory = extension.bundle(self.plugin, macos=True)

    def plan(self, verified):
        return preflight._plan(self.app, self.policy, verified, self.home, self.system)

    def test_checked_in_entry_only_returns_missing_trust_inputs(self):
        result = preflight.preflight(self.app)
        self.assertEqual(result["status"], "blocked")
        self.assertIn("approved_release_policy", result["missing"])
        self.assertIn("offline_release_signature_verifier", result["missing"])
        self.assertNotIn("manifest", result)

    def test_signature_failure_never_returns_a_registration(self):
        self.assertEqual(self.plan(lambda *_: None), {
            "status": "blocked", "missing": ["verified_publisher_signature"],
        })

    def test_verified_fixture_generates_a_plan_without_creating_registration(self):
        result = self.plan(lambda *_: self.inventory)
        self.assertEqual(result["status"], "plan")
        self.assertEqual(result["manifest"]["allowed_origins"], [f"chrome-extension://{self.policy.extension_id}/"])
        self.assertEqual(Path(result["manifest"]["path"]), self.app / self.policy.host_subpath)
        self.assertFalse(self.home.exists())
        self.assertFalse(self.system.exists())

    def test_candidate_key_cannot_override_the_pinned_origin(self):
        manifest = json.loads(self.manifest.read_text())
        manifest["key"] = base64.b64encode(b"candidate replacement key").decode("ascii")
        self.manifest.write_text(json.dumps(manifest))
        changed_inventory = extension.bundle(self.plugin, macos=False)
        self.assertEqual(self.plan(lambda *_: changed_inventory), {
            "status": "refused", "reason": "extension_origin_mismatch",
        })

    def test_same_name_system_registration_is_a_conflict(self):
        self.system.mkdir()
        existing = self.system / (preflight.HOST_NAME.upper() + ".JSON")
        existing.write_bytes(b"existing bytes")
        self.assertEqual(self.plan(lambda *_: self.inventory), {
            "status": "refused", "reason": "system_registration_conflict",
        })
        self.assertEqual(existing.read_bytes(), b"existing bytes")
        self.assertFalse(self.home.exists())


    def registration(self, command, apply, verifier=None):
        return registration._run(command, apply, self.app, self.policy,
                                 verifier or (lambda *_: self.inventory),
                                 self.home, self.system)

    def test_signature_failure_with_apply_leaves_no_registration_directory(self):
        result = self.registration("register", True, lambda *_: None)
        self.assertEqual(result, {"status": "blocked", "missing": ["verified_publisher_signature"]})
        self.assertFalse(self.home.exists())

    @unittest.skipUnless(sys.platform == "darwin", "macOS registration fixture")
    def test_explicit_apply_and_rollback_touch_only_managed_fixture_bytes(self):
        result = self.registration("register", False)
        self.assertEqual(result["status"], "register_available")
        path = Path(result["registration_path"])
        self.assertFalse(self.home.exists())

        self.assertEqual(self.registration("register", True)["status"], "registered")
        self.assertEqual(json.loads(path.read_text()), result["manifest"])
        self.assertEqual(self.registration("register", True)["status"], "already_registered")
        self.assertEqual(self.registration("rollback", False)["status"], "rollback_available")
        self.assertTrue(path.is_file())

        original = path.read_bytes()
        path.write_bytes(original + b" ")
        self.assertEqual(self.registration("rollback", True), {
            "status": "refused", "reason": "user_registration_conflict",
        })
        self.assertEqual(path.read_bytes(), original + b" ")

        path.write_bytes(original)
        self.assertEqual(self.registration("rollback", True)["status"], "rolled_back")
        self.assertFalse(path.exists())
        self.assertEqual(self.registration("rollback", True)["status"], "already_absent")

        path.write_bytes(original)
        self.assertEqual(self.registration("rollback", True), {
            "status": "refused", "reason": "user_registration_conflict",
        })
        self.assertEqual(path.read_bytes(), original)


    def test_debug_and_attach_use_distinct_verified_binaries_and_registrations(self):
        self.system.mkdir()
        count = self.system / (preflight.HOST_NAME + ".json")
        count.write_text("count registration", encoding="utf-8")
        for role in ("debug", "attach"):
            with self.subTest(role=role):
                name, binary, _, layout_field = preflight.HOSTS[role]
                verified_hosts = []

                def verify(_, host, __):
                    verified_hosts.append(host)
                    return self.inventory

                result = registration._run("register", False, self.app, self.policy,
                                           verify, self.home, self.system, role)
                self.assertEqual(result["status"], "register_available")
                self.assertEqual(result["manifest"]["name"], name)
                self.assertEqual(Path(result["manifest"]["path"]).name, binary)
                self.assertEqual(verified_hosts, [self.app / getattr(self.policy, layout_field)])
        self.assertFalse(self.home.exists())
