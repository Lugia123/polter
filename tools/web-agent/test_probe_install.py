"""Temporary home fixtures only: never invoke installer main or Chrome."""
import json
import os
import subprocess
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import probe_install as installer


class InstallationTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name).resolve()
        self.target = installer.Installation(self.home)

    def test_install_update_uninstall_idempotent(self):
        t = self.target
        self.assertIsNone(t.inspect())
        t.change(b"fixture v1")
        self.assertEqual(t.inspect(), b"fixture v1")
        self.assertEqual(json.loads(t.manifest.read_bytes()), {
            "name": installer.HOST,
            "description": installer.DESCRIPTION,
            "path": str(self.home / "Library/Application Support/Polter Web Agent Probe" / installer.BINARY),
            "type": "stdio",
            "allowed_origins": ["chrome-extension://kfncngcfohmfhebnnpfickijiefheieb/"],
        })
        self.assertEqual(t.manifest, self.home / "Library/Application Support/Google/Chrome/NativeMessagingHosts/com.polter.gemini_web.probe.json")
        inode = t.binary.stat().st_ino
        t.change(b"fixture v1")
        self.assertEqual(t.binary.stat().st_ino, inode)
        t.change(b"fixture v2")
        self.assertEqual(t.inspect(), b"fixture v2")
        other = t.registration / "unrelated.json"
        other.write_bytes(b"unrelated")
        t.change(None)
        t.change(None)
        self.assertEqual(other.read_bytes(), b"unrelated")
        self.assertIsNone(t.inspect())

    def test_foreign_manifest_refused(self):
        t = self.target
        t.registration.mkdir(parents=True)
        t.manifest.write_bytes(b"foreign")
        for payload in (b"fixture", None):
            with self.assertRaisesRegex(ValueError, "partial or foreign"):
                t.change(payload)
            self.assertEqual(t.manifest.read_bytes(), b"foreign")
            self.assertFalse(t.directory.exists())

    def test_foreign_directory_refused(self):
        t = self.target
        t.directory.mkdir(parents=True)
        t.binary.write_bytes(b"foreign")
        with self.assertRaisesRegex(ValueError, "partial or foreign"):
            t.change(b"fixture")
        self.assertEqual(t.binary.read_bytes(), b"foreign")

    def test_symlink_component_refused(self):
        target = self.home / "unrelated"
        target.mkdir()
        (self.home / "Library").symlink_to(target)
        with self.assertRaisesRegex(ValueError, "unsafe path"):
            self.target.change(b"fixture")
        self.assertEqual(list(target.iterdir()), [])

    def test_case_alias_refused(self):
        (self.home / "library").mkdir()
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            self.target.change(b"fixture")

    def test_symlink_manifest_refused(self):
        t = self.target
        t.registration.mkdir(parents=True)
        other = self.home / "other"
        other.write_bytes(b"foreign")
        t.manifest.symlink_to(other)
        with self.assertRaisesRegex(ValueError, "unsafe path"):
            t.change(b"fixture")
        self.assertEqual(other.read_bytes(), b"foreign")

    def test_writable_parent_refused(self):
        parent = self.home / "Library"
        parent.mkdir()
        parent.chmod(0o777)
        with self.assertRaisesRegex(ValueError, "unsafe ownership or permissions"):
            self.target.change(b"fixture")
        self.assertEqual(list(parent.iterdir()), [])

    def test_writable_home_refused(self):
        self.home.chmod(0o777)
        with self.assertRaisesRegex(ValueError, "unsafe ownership or permissions"):
            self.target.change(b"fixture")
        self.assertEqual(list(self.home.iterdir()), [])

    def test_foreign_home_owner_refused(self):
        original = os.fstat
        home_inode = self.home.stat().st_ino

        def fstat(fd):
            result = original(fd)
            if result.st_ino == home_inode:
                fields = list(result)
                fields[4] = 0 if os.getuid() != 0 else 1
                return os.stat_result(fields)
            return result

        with patch.object(os, "fstat", side_effect=fstat):
            with self.assertRaisesRegex(ValueError, "unsafe ownership or permissions"):
                self.target.change(b"fixture")
        self.assertEqual(list(self.home.iterdir()), [])

    def test_writable_ancestor_refused(self):
        ancestor = self.home / "ancestor"
        home = ancestor / "home"
        home.mkdir(parents=True)
        ancestor.chmod(0o777)
        with self.assertRaisesRegex(ValueError, "unsafe ownership or permissions"):
            installer.Installation(home).change(b"fixture")
        self.assertEqual(list(home.iterdir()), [])

    def test_symlink_home_refused(self):
        actual = self.home / "actual"
        actual.mkdir()
        link = self.home / "link"
        link.symlink_to(actual)
        with self.assertRaisesRegex(ValueError, "unsafe path"):
            installer.Installation(link).change(b"fixture")
        self.assertEqual(list(actual.iterdir()), [])

    def acl(self, path, rule):
        subprocess.run(["/bin/chmod", "+a", rule, str(path)], check=True)
        self.addCleanup(subprocess.run, ["/bin/chmod", "-N", str(path)], check=True)

    def test_home_acl_write_grant_refused(self):
        self.acl(self.home, "everyone allow add_file")
        self.assertEqual(self.home.stat().st_mode & 0o022, 0)
        with self.assertRaisesRegex(ValueError, "unsafe macOS ACL"):
            self.target.change(b"fixture")
        self.assertEqual(list(self.home.iterdir()), [])

    def test_ancestor_acl_inherited_write_grant_refused(self):
        ancestor = self.home / "ancestor"
        home = ancestor / "home"
        home.mkdir(parents=True)
        self.acl(ancestor, "everyone allow add_file,file_inherit,directory_inherit")
        with self.assertRaisesRegex(ValueError, "unsafe macOS ACL"):
            installer.Installation(home).change(b"fixture")
        self.assertEqual(list(home.iterdir()), [])

    def test_home_deny_only_acl_allowed(self):
        self.acl(self.home, "everyone deny delete")
        self.target.change(b"fixture")
        self.assertEqual(self.target.inspect(), b"fixture")

    def test_owned_file_acl_write_grant_refused(self):
        t = self.target
        t.change(b"fixture")
        self.acl(t.binary, "everyone allow write")
        with self.assertRaisesRegex(ValueError, "unsafe macOS ACL"):
            t.change(None)
        self.assertEqual(t.binary.read_bytes(), b"fixture")

    def test_modified_binary_refused(self):
        t = self.target
        t.change(b"fixture")
        t.binary.write_bytes(b"unknown")
        with self.assertRaisesRegex(ValueError, "foreign or modified"):
            t.change(None)
        self.assertEqual(t.binary.read_bytes(), b"unknown")

    def test_added_file_refused(self):
        t = self.target
        t.change(b"fixture")
        extra = t.directory / "unknown"
        extra.write_bytes(b"other")
        with self.assertRaisesRegex(ValueError, "foreign or ambiguous"):
            t.change(None)
        self.assertEqual(extra.read_bytes(), b"other")

    def test_hardlinked_binary_refused(self):
        t = self.target
        t.change(b"fixture")
        other = self.home / "other"
        os.link(t.binary, other)
        with self.assertRaisesRegex(ValueError, "unsafe path"):
            t.change(None)
        self.assertEqual(other.read_bytes(), b"fixture")

    def fail_write(self, path):
        original = installer.atomic_write
        def write(destination, data, mode, **kwargs):
            if destination == path:
                raise OSError("fixture failure")
            original(destination, data, mode, **kwargs)
        return patch.object(installer, "atomic_write", side_effect=write)

    def test_atomic_publication_does_not_clobber(self):
        destination = self.home / "foreign"
        destination.write_bytes(b"foreign")
        with self.assertRaises(FileExistsError):
            installer.atomic_write(destination, b"probe", 0o600, replace=False)
        self.assertEqual(destination.read_bytes(), b"foreign")
        self.assertEqual(list(self.home.iterdir()), [destination])

    def test_initial_install_rolls_back(self):
        t = self.target
        with self.fail_write(t.manifest):
            with self.assertRaisesRegex(OSError, "fixture failure"):
                t.change(b"fixture")
        self.assertEqual(list(self.home.iterdir()), [])
        self.assertIsNone(t.inspect())

    def test_update_rolls_back(self):
        t = self.target
        t.change(b"old")
        with self.fail_write(t.receipt):
            with self.assertRaisesRegex(OSError, "fixture failure"):
                t.change(b"new")
        self.assertEqual(t.inspect(), b"old")

    def test_uninstall_rolls_back(self):
        t = self.target
        t.change(b"old")
        original = Path.unlink
        def unlink(path, *args, **kwargs):
            if path == t.binary:
                raise OSError("fixture failure")
            return original(path, *args, **kwargs)
        with patch.object(Path, "unlink", unlink):
            with self.assertRaisesRegex(OSError, "fixture failure"):
                t.change(None)
        self.assertEqual(t.inspect(), b"old")

    def test_post_publication_temp_cleanup_failure_rolls_back(self):
        t = self.target
        original = Path.unlink
        failed = []

        def unlink(path, *args, **kwargs):
            if (path.name.startswith(".polter-probe-") and
                    path.parent == t.registration and not failed):
                # Publication precedes cleanup: the destination exists now.
                self.assertTrue(t.manifest.is_file())
                failed.append(path)
                raise OSError("post-publication cleanup failure")
            return original(path, *args, **kwargs)

        with patch.object(Path, "unlink", unlink):
            with self.assertRaisesRegex(OSError, "post-publication cleanup failure"):
                t.change(b"fixture")
        self.assertEqual(len(failed), 1)
        self.assertEqual(list(self.home.iterdir()), [])
        self.assertIsNone(t.inspect())

    def test_multiple_restore_failures_still_attempt_all(self):
        t = self.target
        t.change(b"old")
        original = installer.atomic_write
        attempts = []

        def write(path, data, mode, **kwargs):
            if kwargs.get("published") is not None:
                original(path, data, mode, **kwargs)
                if path == t.manifest:
                    raise OSError("operation failed after publication")
            else:
                attempts.append(path)
                if path in (t.manifest, t.receipt):
                    raise OSError(f"restore failed {path.name}")
                original(path, data, mode, **kwargs)

        with patch.object(installer, "atomic_write", side_effect=write):
            with self.assertRaisesRegex(OSError, "rollback incomplete") as error:
                t.change(b"new")
        self.assertEqual(attempts, [t.manifest, t.receipt, t.binary])
        self.assertIn("operation failed after publication", str(error.exception))
        self.assertIn("restore failed " + t.manifest.name, str(error.exception))
        self.assertIn("restore failed " + t.receipt.name, str(error.exception))
        self.assertEqual(t.binary.read_bytes(), b"old")
        self.assertEqual(t.receipt.read_bytes(), t.receipt_data(b"new"))
        with self.assertRaisesRegex(ValueError, "foreign or modified"):
            t.inspect()
