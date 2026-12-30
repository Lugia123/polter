"""Exercise the loopback fixture and the one-shot host without Chrome."""

import contextlib
import http.client
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import threading
import unittest

from fixture.server import FixtureServer


HOST = Path(__file__).resolve().parent / "host" / "native_host.py"
HEADER = struct.Struct("=I")


class IntegrationTest(unittest.TestCase):
    def save(self):
        with contextlib.closing(http.client.HTTPConnection(
            "127.0.0.1", 18765, timeout=5,
        )) as client:
            client.request("GET", "/save")
            response = client.getresponse()
            self.assertEqual(response.status, 422)
            ids = response.headers.get_all("X-Request-Id", [])
            self.assertEqual(len(ids), 1)
            request_id = ids[0]
            self.assertRegex(request_id, r"\Ap0-[0-9]{1,12}\Z")
            self.assertEqual(json.loads(response.read()), {
                "requestId": request_id, "status": 422, "reason": "quantity_missing",
            })
            return request_id

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.directory = Path(temp.name)
        self.log = self.directory / "service.jsonl"
        # Keep an authentic first-request snapshot for the wrong-ID case.
        self.first_log = self.directory / "first.jsonl"
        with self.log.open("w", encoding="utf-8") as output, \
                contextlib.redirect_stdout(output), FixtureServer() as server:
            worker = threading.Thread(target=server.serve_forever, args=(0.05,))
            worker.start()
            try:
                self.first = self.save()
                self.first_log.write_bytes(self.log.read_bytes())
                self.second = self.save()
            finally:
                server.shutdown()
                worker.join()
        self.assertNotEqual(self.first, self.second)
        records = [
            {"requestId": rid, "status": 422, "reason": "quantity_missing"}
            for rid in (self.first, self.second)
        ]
        for path, expected in ((self.first_log, records[:1]), (self.log, records)):
            lines = path.read_text(encoding="utf-8").splitlines()
            self.assertEqual([json.loads(line) for line in lines], expected)

    def report(self, request_id, log, service):
        # Only the ID comes from the HTTP response. No browser events are run.
        report = {
            "v": 1, "type": "report", "requestId": request_id,
            "errors": [{"code": "HTTP_422"}], "dom": {"buttons": 1},
            "breakpoint": True,
        }
        payload = json.dumps(report).encode("utf-8")
        result = subprocess.run(
            [sys.executable, "-B", str(HOST), "--service-log", str(log)],
            cwd=self.directory, input=HEADER.pack(len(payload)) + payload,
            capture_output=True, timeout=5,
        )
        self.assertTrue(result.stderr.endswith(b"\n"), result.stderr)
        lines = result.stderr.splitlines()
        self.assertEqual(len(lines), 1, result.stderr)
        event = json.loads(lines[0])
        if service is None:
            self.assertEqual(result.returncode, 1)
            self.assertEqual(result.stdout, b"")
            self.assertEqual(event, {
                "v": 1, "event": "rejected", "reason": "report_schema",
            })
            return

        self.assertEqual(result.returncode, 0, event)
        self.assertEqual(event, {
            "v": 1, "event": "diagnostic", "requestId": request_id,
            "errors": report["errors"], "dom": report["dom"],
            "breakpoint": True, "service": service,
        })
        self.assertGreaterEqual(len(result.stdout), HEADER.size)
        size, = HEADER.unpack_from(result.stdout)
        body = result.stdout[HEADER.size:]
        self.assertEqual(size, len(body))
        ack = json.loads(body.decode("utf-8"))
        self.assertEqual(ack, {"v": 1, "ok": True, "requestId": request_id})
        self.assertIs(ack["ok"], True)
        self.assertIs(type(ack["v"]), int)

    def test_matches_second_response_and_ack(self):
        self.report(self.second, self.log, {
            "match": "matched", "status": 422, "reason": "quantity_missing",
        })

    def test_wrong_id_refuses_correlation_but_acks_receipt(self):
        self.report(self.second, self.first_log, {"match": "missing"})

    def test_malformed_id_rejected_without_ack(self):
        self.report(self.second + "-invalid", self.log, None)


if __name__ == "__main__":
    unittest.main()
