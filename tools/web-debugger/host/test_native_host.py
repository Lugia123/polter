"""Offline tests using real subprocess pipes and synthetic service logs."""

import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest


HOST = Path(__file__).resolve().with_name("native_host.py")
HEADER = struct.Struct("=I")
ORIGIN = "chrome-extension://abcdefghijklmnopabcdefghijklmnop/"
REPORT = {
    "v": 1,
    "type": "report",
    "requestId": "p0-42",
    "errors": [{"code": "HTTP_422"}, {"code": "JS_ERROR"}],
    "dom": {"buttons": 1},
    "breakpoint": True,
}
ROW = {"requestId": "p0-42", "status": 422, "reason": "quantity_missing"}


def frame(payload):
    return HEADER.pack(len(payload)) + payload


class NativeHostTests(unittest.TestCase):
    def setUp(self):
        temp = self.enterContext(tempfile.TemporaryDirectory(dir=Path.cwd()))
        self.service_log = Path(temp) / "service.jsonl"

    def write_log(self, *rows):
        self.service_log.write_text("".join(json.dumps(row) + "\n" for row in rows),
                                    encoding="utf-8")

    def command(self, *args):
        return [sys.executable, "-B", str(HOST), "--service-log", str(self.service_log), *args]

    def run_host(self, wire=None, args=()):
        if wire is None:
            wire = frame(json.dumps(REPORT).encode())
        return subprocess.run(self.command(*args), input=wire, capture_output=True, timeout=5)

    def assert_reply(self, stdout):
        length, = HEADER.unpack_from(stdout)
        payload = stdout[HEADER.size:]
        self.assertEqual(len(payload), length)
        self.assertEqual(json.loads(payload), {"v": 1, "ok": True, "requestId": "p0-42"})

    def assert_rejected(self, result, reason):
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, b"")
        self.assertEqual(json.loads(result.stderr), {"v": 1, "event": "rejected", "reason": reason})

    def test_exact_join_and_ack(self):
        self.write_log(dict(ROW, requestId="p0-420"), ROW, dict(ROW, requestId="p0-4"))
        result = self.run_host()
        self.assertEqual(result.returncode, 0)
        self.assert_reply(result.stdout)
        self.assertEqual(json.loads(result.stderr), {
            "v": 1, "event": "diagnostic", "requestId": "p0-42", "errors": REPORT["errors"],
            "dom": {"buttons": 1}, "breakpoint": True,
            "service": {"match": "matched", "status": 422, "reason": "quantity_missing"},
        })

    def test_redacts_service_text_and_extras(self):
        self.write_log(dict(ROW, reason="Bearer FAKE_SECRET", cookie="FAKE_COOKIE"))
        result = self.run_host()
        self.assertEqual(result.returncode, 0)
        self.assert_reply(result.stdout)
        self.assertEqual(json.loads(result.stderr)["service"], {
            "match": "matched", "status": 422, "reason": "redacted",
        })
        self.assertNotIn(b"FAKE_", result.stdout + result.stderr)

    def test_join_states(self):
        for rows, match in [([], "missing"), ([ROW, ROW], "ambiguous"),
                            ([dict(ROW, status="422")], "invalid"),
                            ([dict(ROW, status="x" * (1024 * 1024))], "unavailable")]:
            with self.subTest(match=match):
                self.write_log(*rows)
                result = self.run_host()
                self.assertEqual(result.returncode, 0)
                self.assert_reply(result.stdout)
                self.assertEqual(json.loads(result.stderr)["service"], {"match": match})
        self.service_log.unlink()
        result = self.run_host()
        self.assertEqual(result.returncode, 0)
        self.assertEqual(json.loads(result.stderr)["service"], {"match": "unavailable"})

    def test_rejects_trailing_frame(self):
        valid = frame(json.dumps(REPORT).encode())
        for args in [(), ("--extension-origin", ORIGIN, ORIGIN)]:
            with self.subTest(args=args):
                self.assert_rejected(self.run_host(valid + valid, args), "trailing_input")
                self.assert_rejected(self.run_host(valid + b"\n", args), "trailing_input")

    def test_rejects_malformed_frames(self):
        for wire, reason in [
            (b"", "truncated_frame"),
            (b"\x00\x00", "truncated_frame"),
            (HEADER.pack(0), "frame_size"),
            (HEADER.pack(4097), "frame_size"),
            (HEADER.pack(4) + b"{}", "truncated_frame"),
            (frame(b"\xff"), "invalid_json"),
            (frame(b"{\"x\":NaN}"), "invalid_json"),
            (frame(b"{\"x\":1,\"x\":2}"), "invalid_json"),
            (frame(b"{}{}"), "invalid_json"),
        ]:
            with self.subTest(reason=reason, wire=wire):
                self.assert_rejected(self.run_host(wire), reason)

    def test_rejects_out_of_schema_data(self):
        for extra in [
            {"v": True}, {"v": 1.0}, {"v": 2}, {"type": "other"}, {"url": "http://localhost/"},
            {"requestId": "p0-42\n"}, {"requestId": "p0-٤٢"}, {"requestId": "p0-1234567890123"},
            {"errors": [{"code": "HTTP_500"}]}, {"errors": [{"code": ["JS_ERROR"]}]},
            {"errors": [{"code": "JS_ERROR", "message": "FAKE_SECRET"}]},
            {"dom": {"buttons": True}}, {"dom": {"buttons": -1}},
            {"dom": {"buttons": 1, "html": "FAKE_SECRET"}},
            {"breakpoint": 1}, {"screenshot": "FAKE_SCREENSHOT"},
        ]:
            with self.subTest(extra=extra):
                wire = frame(json.dumps(dict(REPORT, **extra)).encode())
                self.assert_rejected(self.run_host(wire), "report_schema")

    def test_requires_exact_caller_in_chrome_mode(self):
        wrong = ORIGIN.replace("abcd", "bcde")
        for args in [(ORIGIN,), ("--extension-origin", ORIGIN),
                     ("--extension-origin", ORIGIN, wrong)]:
            with self.subTest(args=args):
                self.assert_rejected(self.run_host(args=args), "caller_origin")

    def test_chunked_chrome_input_can_reply_before_eof(self):
        self.write_log(ROW)
        wire = frame(json.dumps(REPORT).encode())
        with subprocess.Popen(self.command("--extension-origin", ORIGIN, ORIGIN),
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as child:
            try:
                for chunk in (wire[:2], wire[2:7], wire[7:]):
                    child.stdin.write(chunk)
                    child.stdin.flush()
                self.assertEqual(child.wait(timeout=5), 0)
                self.assert_reply(child.stdout.read())
                self.assertEqual(json.loads(child.stderr.read())["service"]["match"], "matched")
            finally:
                if child.poll() is None:
                    child.kill()


if __name__ == "__main__":
    unittest.main()
