import test from "node:test";
import assert from "node:assert/strict";
import http from "node:http";
import { probeHealth } from "../lib/probe.mjs";

function withServer(handler) {
  return new Promise((resolve) => {
    const server = http.createServer(handler);
    server.listen(0, "127.0.0.1", () => {
      resolve({
        port: server.address().port,
        close: () => new Promise((done) => server.close(() => done())),
      });
    });
  });
}

test("probeHealth: 200 {ok:true} is healthy", async () => {
  const server = await withServer((req, res) => {
    assert.equal(req.url, "/api/health");
    assert.equal(req.method, "GET");
    res.writeHead(200, { "content-type": "application/json" });
    res.end('{"ok":true}');
  });
  try {
    assert.deepEqual(await probeHealth(server.port, 1000), { ok: true });
  } finally {
    await server.close();
  }
});

test("probeHealth: non-200, wrong body, non-JSON are not healthy", async () => {
  for (const [status, body, pattern] of [
    [503, "unavailable", /HTTP 503/],
    [200, '{"ok":false}', /unexpected/],
    [200, "not json", /non-JSON/],
  ]) {
    const server = await withServer((req, res) => {
      res.writeHead(status, { "content-type": "application/json" });
      res.end(body);
    });
    try {
      const result = await probeHealth(server.port, 1000);
      assert.equal(result.ok, false);
      assert.match(result.error, pattern);
    } finally {
      await server.close();
    }
  }
});

test("probeHealth: connection refused and a silent server become errors, not throws", async () => {
  const server = await withServer((req, res) => {
    // Never respond: the probe must time out.
  });
  try {
    const timeout = await probeHealth(server.port, 150);
    assert.equal(timeout.ok, false);
    assert.match(timeout.error, /timed out|socket hang up/);
  } finally {
    await server.close();
  }

  const closed = await withServer((req, res) => res.end('{"ok":true}'));
  const port = closed.port;
  await closed.close();
  const refused = await probeHealth(port, 500);
  assert.equal(refused.ok, false);
  assert.match(refused.error, /ECONNREFUSED|ECONNRESET|socket hang up/);
});
