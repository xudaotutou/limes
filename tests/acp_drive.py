#!/usr/bin/env python3
"""Drive one ACP turn over the edge's HTTP/SSE transport.

Usage: acp_drive.py <host> <port> <bearer-token>

The helper is intentionally narrow: initialize, session/new, prompt, and check the streamed
agent message plus the end_turn answer. It is the black-box proof that the ACP adapter calls
the same limes task runner as the OpenAI adapter.
"""
import http.client
import json
import queue
import sys
import threading

host, port, token = sys.argv[1], int(sys.argv[2]), sys.argv[3]
auth = {"Authorization": "Bearer " + token}

def post(path, body, extra=None):
    headers = {"Content-Type": "application/json", "Authorization": "Bearer " + token}
    if extra:
        headers.update(extra)
    conn = http.client.HTTPConnection(host, port, timeout=15)
    conn.request("POST", path, json.dumps(body), headers)
    response = conn.getresponse()
    payload = response.read()
    conn.close()
    return response.status, dict(response.getheaders()), payload

class SseReader(threading.Thread):
    def __init__(self, headers):
        super().__init__(daemon=True)
        self.headers = headers
        self.events = queue.Queue()
        self.error = None

    def run(self):
        try:
            conn = http.client.HTTPConnection(host, port, timeout=30)
            headers = {"Accept": "text/event-stream", "Authorization": "Bearer " + token}
            headers.update(self.headers)
            conn.request("GET", "/acp", headers=headers)
            response = conn.getresponse()
            if response.status != 200:
                self.error = "GET /acp answered %s" % response.status
                return
            while True:
                line = response.readline()
                if not line:
                    break
                text = line.decode("utf-8", "replace").strip()
                if text.startswith("data:"):
                    data = text[5:].strip()
                    if data:
                        try:
                            self.events.put(json.loads(data))
                        except json.JSONDecodeError:
                            pass
        except Exception as exc:  # pragma: no cover - diagnostic path
            self.error = str(exc)

    def next(self, timeout=15):
        try:
            return self.events.get(timeout=timeout)
        except queue.Empty:
            raise AssertionError(self.error or "timed out waiting for an ACP frame")

status, headers, body = post("/acp", {
    "jsonrpc": "2.0", "id": 1, "method": "initialize",
    "params": {"protocolVersion": 1},
})
assert status == 200, (status, body)
connection = headers.get("acp-connection-id") or headers.get("Acp-Connection-Id")
assert connection, headers

common = SseReader({"acp-connection-id": connection})
common.start()

status, _, body = post("/acp", {
    "jsonrpc": "2.0", "id": 2, "method": "session/new",
    "params": {"cwd": "/work", "mcpServers": []},
}, {"acp-connection-id": connection})
assert status == 202, (status, body)
new_session = common.next()
assert new_session.get("id") == 2, new_session
session_id = new_session["result"]["sessionId"]

turn = SseReader({"acp-connection-id": connection, "acp-session-id": session_id})
turn.start()

status, _, body = post("/acp", {
    "jsonrpc": "2.0", "id": 3, "method": "session/prompt",
    "params": {
        "sessionId": session_id,
        "prompt": [{"type": "text", "text": "say hi"}],
    },
}, {"acp-connection-id": connection, "acp-session-id": session_id})
assert status == 202, (status, body)

update = turn.next()
answer = turn.next()
serialized = json.dumps([update, answer])
assert "agent_message_chunk" in serialized, serialized
assert "hello from limes" in serialized, serialized
assert "end_turn" in serialized, serialized
print("acp initialize/session-new/prompt ok")
