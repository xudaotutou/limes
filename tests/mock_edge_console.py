#!/usr/bin/env python3
"""A tiny console stand-in for the edge tests: one finished session and a task recorder."""
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

port = int(sys.argv[1])
root = sys.argv[2]

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def _send(self, status, value):
        payload = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def do_POST(self):
        length = int(self.headers.get("content-length", "0"))
        body = self.rfile.read(length).decode()
        if self.path == "/api/sessions":
            with open(root + "/create.json", "w", encoding="utf-8") as handle:
                handle.write(body)
            self._send(201, {"session": "edge-session-1", "backend": "mock", "containers": []})
            return
        self._send(404, {"error": "no such mock endpoint"})

    def do_GET(self):
        if self.path == "/api/sessions/edge-session-1":
            self._send(200, {
                "session": "edge-session-1",
                "task": "recorded",
                "status": "done",
                "summary": "hello from limes",
                "in_tokens": 12,
                "out_tokens": 3,
                "cached_tokens": 0,
                "cost_usd": 0.0001,
                "running": False,
            })
            return
        if self.path.startswith("/api/sessions/edge-session-1/events"):
            self._send(200, [])
            return
        self._send(404, {"error": "no such mock endpoint"})

ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
