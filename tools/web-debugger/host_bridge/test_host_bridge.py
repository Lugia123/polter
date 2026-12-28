import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from host_bridge import __main__ as bridge
from session import Sessions


REQUEST_ID = "p0-42"
SNAPSHOT = (
    b'{"v":1,"event":"diagnostic","requestId":"p0-42","errors":[{"code":"HTTP_422"}],'
    b'"dom":{"buttons":1},"breakpoint":true,'
    b'"service":{"match":"matched","status":422,"reason":"quantity_missing"}}\n'
)
LAUNCH = [
    "--request-id", REQUEST_ID, "--task", "3909", "--terminal", "terminal",
    "--browser", "browser", "--page", "page", "--document", "document",
    "--ttl-ms", "1000",
]
INITIALIZE = (
    b'{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}\n'
    b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n'
)
DIAGNOSE = b'{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"web_diagnose"}}\n'


class HostBridgeTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.snapshot = Path(directory.name, "snapshot.jsonl")
        self.snapshot.write_bytes(SNAPSHOT)

    def run_bridge(self, *, binding=LAUNCH, source=None, requests=INITIALIZE + DIAGNOSE):
        if source is None:
            source = ["--snapshot-file", str(self.snapshot)]
        stdout, stderr = io.BytesIO(), io.StringIO()
        with patch.multiple(
            sys, stdin=SimpleNamespace(buffer=io.BytesIO(requests)),
            stdout=SimpleNamespace(buffer=stdout), stderr=stderr,
        ):
            status = bridge.main([*source, *binding])
        return status, stdout.getvalue(), stderr.getvalue()

    def diagnostic(self, result, request_id):
        status, stdout, stderr = result
        self.assertEqual(status, 0)
        self.assertEqual(stderr, "")
        self.assertFalse(request_id.encode() in stdout, "Host request ID escaped into MCP")
        replies = [json.loads(line) for line in stdout.splitlines()]
        self.assertEqual(len(replies), 2)
        response = replies[1]["result"]
        self.assertFalse(response["isError"])
        return json.loads(response["content"][0]["text"])

    def test_preopened_fd_and_redaction(self):
        with self.snapshot.open("rb") as source:
            diagnostic = self.diagnostic(
                self.run_bridge(source=["--snapshot-fd", str(os.dup(source.fileno()))]),
                REQUEST_ID,
            )
        self.assertEqual(diagnostic, {
            "errors": [{"code": "HTTP_422"}],
            "dom": {"buttons": 1},
            "breakpoint": True,
            "service": {"match": "matched", "status": 422, "reason": "quantity_missing"},
        })

    def test_wrong_request_id_is_rejected(self):
        binding = ["--request-id", "p0-43", *LAUNCH[2:]]
        status, stdout, stderr = self.run_bridge(binding=binding)
        self.assertEqual(status, 2)
        self.assertEqual(stdout, b"")
        self.assertEqual(stderr, "host_bridge: invalid snapshot source or launch binding\n")

    def test_invalid_snapshots_are_rejected_without_raw_input(self):
        marker = b"__raw_input__"
        for name, payload in (
            ("malformed", b"{" + marker),
            ("oversized", SNAPSHOT + b" " * bridge.MAX_LINE),
            ("multiple", SNAPSHOT + SNAPSHOT),
            ("duplicate", SNAPSHOT.replace(b'"requestId":', b'"requestId":"p0-42","requestId":')),
            ("unknown field", SNAPSHOT.replace(b'"v":', b'"secret":"' + marker + b'","v":')),
        ):
            with self.subTest(name=name):
                self.snapshot.write_bytes(payload)
                status, stdout, stderr = self.run_bridge()
                self.assertEqual(status, 2)
                self.assertEqual(stdout, b"")
                self.assertEqual(stderr, (
                    "host_bridge: invalid diagnostic snapshot\n"
                    if name in ("duplicate", "unknown field")
                    else "host_bridge: invalid snapshot source or launch binding\n"
                ))

    def test_client_cannot_override_binding(self):
        for field in ("path", "requestId", "task", "terminal", "target", "ttl_ms"):
            with self.subTest(field=field):
                request = json.loads(DIAGNOSE)
                request["params"]["arguments"] = {field: "override"}
                status, stdout, stderr = self.run_bridge(
                    requests=INITIALIZE + json.dumps(request).encode() + b"\n",
                )
                self.assertEqual((status, stderr), (0, ""))
                self.assertEqual(json.loads(stdout.splitlines()[-1])["error"]["code"], -32602)

    def test_invalid_sources_and_lease_lengths(self):
        read_fd, write_fd = os.pipe()
        try:
            for name, source, binding in (
                ("stdio", ["--snapshot-fd", "0"], LAUNCH),
                ("pipe", ["--snapshot-fd", str(read_fd)], LAUNCH),
                ("missing", ["--snapshot-file", str(self.snapshot.with_suffix(".missing"))], LAUNCH),
                ("zero lease", None, [*LAUNCH[:-1], "0"]),
                ("oversized lease", None, [*LAUNCH[:-1], "300001"]),
            ):
                with self.subTest(name=name):
                    self.assertEqual(self.run_bridge(source=source, binding=binding), (
                        2, b"", "host_bridge: invalid snapshot source or launch binding\n",
                    ))
        finally:
            os.close(write_fd)

    def test_lease_expires_before_delivery_and_generation_is_revoked(self):
        clock = iter((0, 0, 1_000_000_000)).__next__
        sessions = Sessions(clock=clock)
        revoke_generation = patch.object(sessions, "revoke", wraps=sessions.revoke)
        with patch.object(bridge, "Sessions", return_value=sessions), revoke_generation as revoke:
            status, stdout, stderr = self.run_bridge()
        self.assertEqual((status, stderr), (0, ""))
        response = json.loads(stdout.splitlines()[-1])["result"]
        self.assertTrue(response["isError"])
        self.assertEqual(response["content"][0]["text"], "Access denied or lease expired.")
        revoke.assert_called_once()

    def test_real_host_capture_via_cli(self):
        capture = os.environ.get("POLTER_HOST_EVENT_CAPTURE")
        if not capture:
            self.skipTest("set POLTER_HOST_EVENT_CAPTURE to the existing Host capture")
        prefix = b"host_event "
        with open(capture, "rb") as stream:
            records = [line[len(prefix):] for line in stream if line.startswith(prefix)]
        self.assertEqual(len(records), 1)
        self.snapshot.write_bytes(records[0])
        result = subprocess.run(
            [sys.executable, "-B", "-m", "host_bridge", "--snapshot-file", str(self.snapshot),
             "--request-id", "p0-1", *LAUNCH[2:]],
            input=INITIALIZE + DIAGNOSE, capture_output=True, timeout=10,
        )
        diagnostic = self.diagnostic(
            (result.returncode, result.stdout, result.stderr.decode()), "p0-1",
        )
        self.assertEqual(diagnostic, {
            "errors": [{"code": "HTTP_422"}, {"code": "JS_ERROR"}],
            "dom": {"buttons": 1},
            "breakpoint": True,
            "service": {"match": "matched", "status": 422, "reason": "quantity_missing"},
        })
