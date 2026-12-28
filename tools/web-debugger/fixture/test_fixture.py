"""Browser-free checks of the HTTP fixture and its page wiring."""

import contextlib
import http.client
import io
import json
import threading
import unittest
from html.parser import HTMLParser

from server import ADDRESS, FixtureServer


class ButtonCounter(HTMLParser):
    def __init__(self):
        super().__init__()
        self.buttons = []

    def handle_starttag(self, tag, attrs):
        if tag == "button":
            self.buttons.append(dict(attrs).get("id"))


class FixtureTest(unittest.TestCase):
    def setUp(self):
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        self.log = stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
        server = stack.enter_context(FixtureServer())
        worker = threading.Thread(
            target=server.serve_forever, kwargs={"poll_interval": 0.01},
        )
        worker.start()
        stack.callback(worker.join)
        stack.callback(server.shutdown)

    def fetch(self, path, method="GET", headers=None):
        client = http.client.HTTPConnection(*ADDRESS, timeout=2)
        try:
            client.request(method, path, headers=headers or {})
            response = client.getresponse()
            return response.status, response.headers, response.read()
        finally:
            client.close()

    def test_page_wires_one_save_button(self):
        status, headers, body = self.fetch("/")
        self.assertEqual(status, 200)
        self.assertEqual(headers["Content-Type"], "text/html; charset=utf-8")
        page = body.decode("utf-8")
        parser = ButtonCounter()
        parser.feed(page)
        self.assertEqual(parser.buttons, ["save"])
        for source in (
            'querySelector("#save").addEventListener("click"',
            'fetch("/save", { method: "GET"',
            'response.status !== 422',
            'response.headers.get("X-Request-Id")',
            'console.error("HTTP_422", requestId);',
            'debugger;',
        ):
            self.assertIn(source, page)
        self.assertEqual(self.log.getvalue(), "")

    def test_save_correlates_response_and_log(self):
        expected_records = []
        for _ in range(2):
            status, headers, body = self.fetch("/save")
            self.assertEqual(status, 422)
            request_id = headers["X-Request-Id"]
            self.assertRegex(request_id, r"\Ap0-[0-9]{1,12}\Z")
            self.assertEqual(headers["Cache-Control"], "no-store")
            expected = {
                "requestId": request_id,
                "status": 422,
                "reason": "quantity_missing",
            }
            self.assertEqual(json.loads(body), expected)
            expected_records.append(expected)

        self.assertNotEqual(expected_records[0]["requestId"], expected_records[1]["requestId"])
        self.assertEqual(
            [json.loads(line) for line in self.log.getvalue().splitlines()],
            expected_records,
        )

    def test_other_routes_and_hosts_do_not_log_a_save(self):
        self.assertEqual(self.fetch("/missing")[0], 404)
        self.assertEqual(self.fetch("/save?quantity=1")[0], 404)
        self.assertEqual(self.fetch("/save", headers={"Host": "localhost:18765"})[0], 404)
        self.assertEqual(self.fetch("/save", method="POST")[0], 501)
        self.assertEqual(self.log.getvalue(), "")


if __name__ == "__main__":
    unittest.main()
