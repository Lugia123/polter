"""Pure ordinary byte fixtures; no host, Chrome, signature or executable runs."""

import contextlib
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import release_inventory as release


class InventoryTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        root = Path(self.temp.name)
        self.candidate = root / "candidate"
        self.candidate.mkdir()
        self.host = self.candidate / release.HOST_FILE
        self.host.write_bytes(b"ordinary inert fixture\n")
        self.trusted = root / "reference.json"
        self.trusted.write_text(release.encode(release.inventory(self.candidate)))

    def test_exact_inventory(self):
        value = release.verify(self.candidate, self.trusted)
        self.assertEqual(value["size"], len(b"ordinary inert fixture\n"))
        self.assertEqual(value["sha256"], "80f92c5d14a5aad45a91cd4b748c34b100024b1fd1c9f089e1ea610ad7726b45")

    def test_modified_bytes_refused(self):
        self.host.write_bytes(b"ordinary other fixture\n")
        with self.assertRaisesRegex(ValueError, "differs"):
            release.verify(self.candidate, self.trusted)

    def test_extra_file_refused(self):
        (self.candidate / "extra").touch()
        with self.assertRaisesRegex(ValueError, "exactly"):
            release.inventory(self.candidate)

    def test_missing_file_refused(self):
        self.host.unlink()
        with self.assertRaisesRegex(ValueError, "exactly"):
            release.inventory(self.candidate)

    def test_empty_file_refused(self):
        self.host.write_bytes(b"")
        with self.assertRaisesRegex(ValueError, "empty"):
            release.inventory(self.candidate)

    def test_hardlink_refused(self):
        os.link(self.host, self.trusted.parent / "another")
        with self.assertRaisesRegex(ValueError, "single-link"):
            release.inventory(self.candidate)

    def test_symlink_refused(self):
        self.host.unlink()
        self.host.symlink_to(self.trusted)
        with self.assertRaises(OSError):
            release.inventory(self.candidate)

    def test_root_symlink_refused(self):
        alias = self.trusted.parent / "alias"
        alias.symlink_to(self.candidate)
        with self.assertRaises(OSError):
            release.inventory(alias)

    def test_nonregular_refused(self):
        self.host.unlink()
        os.mkfifo(self.host)
        with self.assertRaisesRegex(ValueError, "regular"):
            release.inventory(self.candidate)

    def test_in_candidate_reference_refused(self):
        with self.assertRaisesRegex(ValueError, "outside"):
            release.verify(self.candidate, self.host)

    def test_duplicate_reference_refused(self):
        self.trusted.write_text('{"format":1,"format":1}')
        with self.assertRaisesRegex(ValueError, "duplicate"):
            release.verify(self.candidate, self.trusted)

    def test_false_metadata_refused(self):
        value = json.loads(self.trusted.read_text())
        value["format"] = True
        self.trusted.write_text(json.dumps(value))
        with self.assertRaisesRegex(ValueError, "differs"):
            release.verify(self.candidate, self.trusted)

    def test_signature_claim_not_recognized(self):
        value = json.loads(self.trusted.read_text())
        value["signature_verified"] = True
        self.trusted.write_text(json.dumps(value))
        with self.assertRaisesRegex(ValueError, "differs"):
            release.verify(self.candidate, self.trusted)

    def test_cli_reports_only_byte_match(self):
        output = io.StringIO()
        with patch("sys.argv", ["release_inventory.py", "verify",
                                str(self.candidate), str(self.trusted)]):
            with contextlib.redirect_stdout(output):
                release.main()
        self.assertIn("signature and publisher NOT verified", output.getvalue())

    def test_cli_modified_bytes_exit_nonzero(self):
        self.host.write_bytes(b"ordinary other fixture\n")
        output, errors = io.StringIO(), io.StringIO()
        with patch("sys.argv", ["release_inventory.py", "verify",
                                str(self.candidate), str(self.trusted)]):
            with contextlib.redirect_stdout(output), contextlib.redirect_stderr(errors):
                with self.assertRaises(SystemExit) as raised:
                    release.main()
        self.assertEqual(raised.exception.code, 1)
        self.assertEqual(output.getvalue(), "")
        self.assertIn("differs", errors.getvalue())

    def test_reference_link_refused(self):
        link = self.trusted.parent / "link.json"
        link.symlink_to(self.trusted)
        with self.assertRaises(OSError):
            release.verify(self.candidate, link)


if __name__ == "__main__":
    unittest.main()
