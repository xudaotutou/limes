// Polling the console's public health probe from the Windows side.

import http from "node:http";

// -> { ok: true } | { ok: false, error: string }
export function probeHealth(port, timeoutMs = 1500) {
  return new Promise((resolve) => {
    let settled = false;
    const finish = (value) => {
      if (settled) return;
      settled = true;
      resolve(value);
    };
    const request = http.request(
      {
        host: "127.0.0.1",
        port,
        path: "/api/health",
        method: "GET",
        agent: false,
        timeout: timeoutMs,
        headers: { accept: "application/json" },
      },
      (response) => {
        let text = "";
        response.setEncoding("utf8");
        response.on("data", (chunk) => {
          text += chunk;
          if (text.length > 4096) text = text.slice(0, 4096);
        });
        response.on("error", (error) => finish({ ok: false, error: error.code ?? error.message }));
        response.on("end", () => {
          if (response.statusCode !== 200) {
            finish({ ok: false, error: `HTTP ${response.statusCode}` });
            return;
          }
          try {
            const parsed = JSON.parse(text);
            if (parsed && parsed.ok === true) finish({ ok: true });
            else finish({ ok: false, error: "unexpected /api/health body" });
          } catch {
            finish({ ok: false, error: "non-JSON /api/health body" });
          }
        });
      },
    );
    request.on("timeout", () => {
      request.destroy(new Error("timed out"));
    });
    request.on("error", (error) => finish({ ok: false, error: error.code ?? error.message }));
    request.end();
  });
}
