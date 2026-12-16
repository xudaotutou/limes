#!/usr/bin/env python3
"""Loopback HTTPS mock provider for gateway/tests/tls_smoke.sh.

Serves one endpoint (POST /v1/chat/completions) over TLS with a throwaway certificate and
echoes what it received back in the response, so the smoke test can assert what the
gateway actually sent upstream.
"""

import http.server
import json
import ssl
import sys


def read_request_body(handler):
    """Read the body whether the gateway used Content-Length or chunked encoding.

    The MoonBit HTTP client sends non-empty bodies with Transfer-Encoding: chunked, so a
    mock that only reads Content-Length would see an empty body.
    """
    if handler.headers.get("transfer-encoding", "").lower() == "chunked":
        chunks = []
        while True:
            line = handler.rfile.readline().strip()
            if not line:
                continue
            size = int(line.split(b";")[0], 16)
            if size == 0:
                handler.rfile.readline()  # trailing CRLF after the last chunk
                break
            chunks.append(handler.rfile.read(size))
            handler.rfile.read(2)  # CRLF after each chunk
        return b"".join(chunks).decode("utf-8")
    length = int(handler.headers.get("content-length") or 0)
    if length <= 0:
        return ""
    return handler.rfile.read(length).decode("utf-8")


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        raw = read_request_body(self)
        try:
            body = json.loads(raw)
        except Exception:
            body = None
        payload = {
            "id": "tls-smoke",
            "choices": [{"message": {"role": "assistant", "content": "tls-ok"}}],
            "usage": {"prompt_tokens": 1, "completion_tokens": 1},
            "received": {
                "authorization": self.headers.get("authorization", ""),
                "path": self.path,
                "body": body,
            },
        }
        data = json.dumps(payload).encode("utf-8")
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


def main():
    port = int(sys.argv[1])
    cert, key = sys.argv[2], sys.argv[3]
    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
