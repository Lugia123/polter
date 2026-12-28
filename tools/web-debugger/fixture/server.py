"""Serve the local Web Debugger P0 fixture using the Python standard library."""

import itertools
import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ADDRESS = ("127.0.0.1", 18765)
PAGE = Path(__file__).with_name("index.html").read_bytes()


class FixtureServer(ThreadingHTTPServer):
    def __init__(self):
        super().__init__(ADDRESS, FixtureHandler)
        self.request_ids = itertools.count(1)
        self.log_lock = threading.Lock()


class FixtureHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        # stdout is reserved for the JSONL records emitted by /save.
        pass

    def do_GET(self):
        if self.headers.get("Host") != "127.0.0.1:18765":
            self.send_error(404)
            return
        if self.path == "/":
            self.respond(200, "text/html; charset=utf-8", PAGE)
            return
        if self.path != "/save":
            self.send_error(404)
            return

        request_id = f"p0-{next(self.server.request_ids)}"
        record = {
            "requestId": request_id,
            "status": 422,
            "reason": "quantity_missing",
        }
        line = json.dumps(record, separators=(",", ":"))
        # Publish before the client can observe the response.
        with self.server.log_lock:
            sys.stdout.write(line + "\n")
            sys.stdout.flush()
        self.respond(422, "application/json", line.encode("utf-8"), request_id)

    def respond(self, status, content_type, body, request_id=None):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if request_id is not None:
            self.send_header("X-Request-Id", request_id)
        self.end_headers()
        self.wfile.write(body)


if __name__ == "__main__":
    with FixtureServer() as server:
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
