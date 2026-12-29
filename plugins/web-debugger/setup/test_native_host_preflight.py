import base64
import json
from pathlib import Path
import tempfile
import unittest

import extension
import native_host_preflight as preflight


class RegistrationPreflightTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name).resolve()
        self.app = root / "Polter.app"
        self.home = root / "account"
        self.system = root / "system"
        key = base64.b64encode(b"fixture Web Debugger public key").decode("ascii")
        self.policy = preflight._PublisherPolicy(
            preflight._extension_id(key),
            key,
            Path("Contents/Resources/web-debugger"),
            Path("Contents/Helpers") / preflight.HOST_BINARY,
        )
        self.plugin = self.app / self.policy.plugin_subpath
        chrome = self.plugin / extension.DIRECTORY
        chrome.mkdir(parents=True)
        (self.plugin / "plugin.json").write_text(json.dumps({"key": "web-debugger", "version": "0.2.0"}))
        self.manifest = chrome / "manifest.json"
        self.manifest.write_text(json.dumps({
            "manifest_version": 3,
            "name": extension.NAME,
            "version": "0.2.0",
            "key": key,
            "permissions": ["activeTab", "scripting"],
            "optional_permissions": ["nativeMessaging"],
            "action": {"default_popup": "popup.html"},
            "background": {"service_worker": "worker.js"},
        }))
        (chrome / "popup.html").write_text('<link rel="stylesheet" href="popup.css"><script src="popup.js"></script>')
        for name in ("popup.css", "popup.js", "worker.js"):
            (chrome / name).write_text("")
        host = self.app / self.policy.host_subpath
        host.parent.mkdir(parents=True)
        host.write_bytes(b"fixture host bytes; never executed")
        host.chmod(0o700)
        self.inventory = extension.bundle(self.plugin)

    def plan(self, verified):
        return preflight._plan(self.app, self.policy, verified, self.home, self.system)

    def test_checked_in_entry_only_returns_missing_trust_inputs(self):
        result = preflight.preflight(self.app)
        self.assertEqual(result["status"], "blocked")
        self.assertIn("authoritative_extension_origin", result["missing"])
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
        changed_inventory = extension.bundle(self.plugin)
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
