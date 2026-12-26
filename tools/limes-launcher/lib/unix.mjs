// Local Unix-socket Docker Engine transport and macOS engine detection.
//
// Docker Desktop, OrbStack and Colima run dockerd inside a Linux VM. Their host socket
// (for example ~/.docker/run/docker.sock) is a forwarder on macOS; Node can talk to it
// directly with http.request({socketPath}), while the console container binds the
// daemon-side socket (/var/run/docker.sock inside the VM). These two paths are kept
// separate on purpose.

import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import { LauncherError } from "./errors.mjs";

export const DARWIN_ENGINE_CANDIDATES = [
  "/var/run/docker.sock",
  ["docker", ".docker/run/docker.sock"],
  ["orbstack", ".orbstack/run/docker.sock"],
  ["colima", ".colima/default/docker.sock"],
  ["colima", ".colima/docker.sock"],
];

export function createUnixTransport({ socketPath, defaultTimeoutMs = 60_000 } = {}) {
  if (typeof socketPath !== "string" || !socketPath.startsWith("/")) {
    throw new LauncherError(`Unix socket path must be absolute, got ${JSON.stringify(socketPath)}`);
  }
  return {
    mode: "unix",
    socketPath,
    request({ method, path: requestPath, body, timeoutMs = defaultTimeoutMs }) {
      return new Promise((resolve, reject) => {
        const payload =
          body === undefined
            ? null
            : Buffer.isBuffer(body)
              ? body
              : Buffer.from(typeof body === "string" ? body : JSON.stringify(body));
        const headers = {};
        if (payload) {
          headers["Content-Type"] = "application/json";
          headers["Content-Length"] = String(payload.length);
        }
        let settled = false;
        const fail = (error) => {
          if (settled) return;
          settled = true;
          reject(
            new LauncherError(
              `could not reach the Docker Engine API at ${socketPath} (${error?.code ?? error?.message ?? "error"}). Is Docker running?`,
              { cause: error },
            ),
          );
        };
        let request;
        try {
          request = http.request(
            { socketPath, path: requestPath, method, headers, timeout: Math.max(1, timeoutMs) },
            (response) => {
              const chunks = [];
              response.on("data", (chunk) => chunks.push(chunk));
              response.on("end", () => {
                if (settled) return;
                settled = true;
                resolve({ status: response.statusCode, body: Buffer.concat(chunks) });
              });
              response.on("error", fail);
            },
          );
        } catch (error) {
          fail(error);
          return;
        }
        request.on("error", fail);
        request.on("timeout", () => request.destroy(Object.assign(new Error("request timed out"), { code: "ETIMEDOUT" })));
        if (payload) request.write(payload);
        request.end();
      });
    },
  };
}

export function darwinSocketCandidates({ socket = null, env = {}, homedir } = {}) {
  if (typeof socket === "string" && socket.trim() !== "") {
    return { explicit: true, candidates: [{ socket: socket.trim(), engine: "explicit" }] };
  }
  const dockerHost = env.DOCKER_HOST;
  if (typeof dockerHost === "string" && dockerHost.startsWith("unix://")) {
    const socketPath = dockerHost.slice("unix://".length);
    if (socketPath.startsWith("/")) {
      return { explicit: true, candidates: [{ socket: socketPath, engine: "docker-host" }] };
    }
  }
  const home = homedir ?? env.HOME ?? "";
  const candidates = [];
  for (const entry of DARWIN_ENGINE_CANDIDATES) {
    if (Array.isArray(entry)) {
      const [engine, rel] = entry;
      candidates.push({ socket: path.posix.join(home, rel), engine });
    } else {
      candidates.push({ socket: entry, engine: "docker" });
    }
  }
  return { explicit: false, candidates };
}

export async function probeEngineSocket(socketPath, { timeoutMs = 2500 } = {}) {
  try {
    const transport = createUnixTransport({ socketPath, defaultTimeoutMs: timeoutMs });
    const response = await transport.request({ method: "GET", path: "/version", timeoutMs });
    return response.status === 200;
  } catch {
    return false;
  }
}

// Pick the host-side Unix socket the Node launcher talks to. Explicit `--socket` /
// LIMES_CONSOLE_SOCKET always wins (and must answer), then $DOCKER_HOST=unix://...,
// then the first reachable Docker Desktop / OrbStack / Colima candidate.
export async function detectDarwinEngine({
  socket = null,
  env = {},
  homedir,
  probe = probeEngineSocket,
} = {}) {
  const { explicit, candidates } = darwinSocketCandidates({ socket, env, homedir });
  const tried = [];
  for (const candidate of candidates) {
    tried.push(candidate.socket);
    let ok = false;
    try {
      ok = await probe(candidate.socket);
    } catch {
      ok = false;
    }
    if (ok) {
      return { hostSocket: candidate.socket, engine: candidate.engine, explicit };
    }
    if (explicit) break;
  }
  if (explicit) {
    throw new LauncherError(
      `could not reach the Docker Engine API at ${tried[0]} (explicit --socket / LIMES_CONSOLE_SOCKET / DOCKER_HOST). Is Docker Desktop, OrbStack or Colima running?`,
    );
  }
  throw new LauncherError(
    `no reachable Docker Engine socket found for macOS; tried ${tried.join(", ")}. Start Docker Desktop, OrbStack or Colima, or pass --socket PATH (the host socket, not the daemon bind path).`,
  );
}
