import io
import json
import unittest

from mcp_bridge import serve
from session import Access, Caller, Sessions, Target


SNAPSHOT = {
    "v": 1,
    "event": "diagnostic",
    "requestId": "p0-123",
    "errors": [{"code": "JS_ERROR"}],
    "dom": {"buttons": 3},
    "breakpoint": True,
    "service": {"match": "matched", "status": 422, "reason": "redacted"},
}


def request(method, id=None, **params):
    message = {"jsonrpc": "2.0", "method": method, "params": params}
    if id is not None:
        message["id"] = id
    return message


class BridgeTests(unittest.TestCase):
    def setUp(self):
        self.caller = Caller(42, "terminal")
        self.target = Target("browser", "page", "document")

    def exchange(self, *requests, caller=None, target=None, clock=(0, 0, 0),
                 revoke=False, snapshot=None):
        sessions = Sessions(clock=iter(clock).__next__)
        generation = sessions.authorize(target=self.target, task=self.caller.task)
        lease = sessions.grant(generation, caller=self.caller, access=Access.READ, ttl_ms=1)
        if revoke:
            sessions.revoke(generation)
        messages = (
            request("initialize", 1, protocolVersion="2025-03-26",
                    capabilities={}, clientInfo={"name": "test", "version": "1"}),
            request("notifications/initialized"),
            *requests,
        )
        stdin = io.BytesIO(b"".join(json.dumps(msg).encode() + b"\n" for msg in messages))
        stdout = io.BytesIO()
        serve(stdin, stdout, snapshot=json.dumps(SNAPSHOT if snapshot is None else snapshot).encode(),
              sessions=sessions, lease=lease, caller=caller or self.caller,
              target=target or self.target)
        return [json.loads(line) for line in stdout.getvalue().splitlines()]

    def test_stdio_lists_and_reads_only_two_tools(self):
        init, listed, status, diag = self.exchange(
            request("tools/list", 2),
            request("tools/call", 3, name="web_status"),
            request("tools/call", 4, name="web_diagnose", arguments={}),
            clock=(0, 0, 0, 0, 0),
        )
        self.assertEqual(init["result"]["protocolVersion"], "2025-03-26")
        self.assertEqual(init["result"]["capabilities"], {"tools": {}})
        self.assertEqual([row["id"] for row in (init, listed, status, diag)], [1, 2, 3, 4])
        self.assertEqual([tool["name"] for tool in listed["result"]["tools"]],
                         ["web_status", "web_diagnose"])
        self.assertEqual(json.loads(status["result"]["content"][0]["text"]),
                         {"state": "available"})
        self.assertEqual(json.loads(diag["result"]["content"][0]["text"]),
                         {key: SNAPSHOT[key] for key in ("errors", "dom", "breakpoint", "service")})

    def test_client_cannot_override_binding_or_call_write_tool(self):
        for params in (
            {"name": "web_status", "arguments": {"path": "/fake/file"}},
            {"name": "web_diagnose", "caller": "fake"},
            {"name": "web_diagnose", "arguments": {"lease": "fake"}},
            {"name": "web_evaluate"},
        ):
            with self.subTest(params=params):
                _, response = self.exchange(request("tools/call", 2, **params), clock=(0,))
                self.assertEqual(response["error"]["code"], -32602)

    def test_rejects_wrong_binding_revoked_and_expired_lease(self):
        for binding in (
            {"caller": Caller(42, "other-terminal")},
            {"target": Target("browser", "page", "other-document")},
            {"revoke": True},
            {"clock": (0, 1_000_000)},         # expired at dispatch
            {"clock": (0, 0, 1_000_000)},     # expired before delivery
        ):
            for tool in ("web_status", "web_diagnose"):
                with self.subTest(binding=binding, tool=tool):
                    _, response = self.exchange(request("tools/call", 2, name=tool), **binding)
                    self.assertTrue(response["result"]["isError"])
                    self.assertEqual(response["result"]["content"][0]["text"],
                                     "Access denied or lease expired.")

    def test_rejects_unredacted_snapshot(self):
        for snapshot in (
            {**SNAPSHOT, "url": "fake-secret"},
            {**SNAPSHOT, "requestId": "fake-secret"},
            {**SNAPSHOT, "errors": [{"code": "JS_ERROR", "message": "fake-secret"}]},
            {**SNAPSHOT, "service": {"match": "matched", "status": 422, "reason": "fake-secret"}},
        ):
            with self.subTest(snapshot=snapshot):
                with self.assertRaisesRegex(ValueError, "^invalid synthetic diagnostic snapshot$"):
                    self.exchange(snapshot=snapshot)


if __name__ == "__main__":
    unittest.main()
