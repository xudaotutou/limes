// Lifecycle of the detached loopback host bridge child (P2, ADR 0034 section 4).
//
// `bridge` command: bind, write a 0600 state file {pid,url,origins,started_at} (never
// the token), serve until SIGTERM/SIGINT, remove the state file on a clean shutdown.
// `up` / `down` helpers: spawn the child detached, wait for state + `/health` (up to
// 5 s), and stop the process recorded in the state file.

import crypto from "node:crypto";
import fsp from "node:fs/promises";
import http from "node:http";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { spawn as spawnDefault } from "node:child_process";
import { setTimeout as sleepDefault } from "node:timers/promises";

import {
  createBridge,
  filterHostEnv,
  parseOriginList,
  resolveBridgeLimits,
  PICKER_TIMEOUT_MS,
} from "./bridge.mjs";

export const BRIDGE_STATE_FILENAME = "host-bridge.json";
export const BRIDGE_START_TIMEOUT_MS = 5000;

const HERE = path.dirname(fileURLToPath(import.meta.url));
export const LAUNCHER_ENTRY = path.resolve(HERE, "..", "limes-launcher.mjs");

const defaultKill = (pid, signal) => process.kill(pid, signal);

// The host bridge token shape: 32 random bytes as 64 lower-case hex.
export function isBridgeToken(value) {
  return typeof value === "string" && /^[0-9a-f]{64}$/.test(value);
}

// Where `<stateDir>/host-bridge.json` lives on the host. The launcher may be given a
// Windows drive path, a \\wsl.localhost path, or a WSL path (/home/...); a WSL path is
// mapped to its \\wsl.localhost\<distro>\... form so Windows Node can read and write it.
export function bridgeStateFileFor(
  stateDir,
  { distro = null, platform = process.platform } = {},
) {
  let hostDir = String(stateDir);
  if (platform === "win32" && /^\/(?!\/)/.test(hostDir)) {
    if (typeof distro !== "string" || distro.trim() === "") {
      throw new Error(
        `cannot map WSL state directory ${JSON.stringify(stateDir)} to a Windows host path without a WSL distro; pass --wsl-distro or set WSL_DISTRO_NAME`,
      );
    }
    const rel = hostDir.replace(/^\/+/, "").replaceAll("/", "\\");
    hostDir = `\\\\wsl.localhost\\${distro}\\${rel}`;
    return path.win32.join(hostDir, BRIDGE_STATE_FILENAME);
  }
  const join = platform === "win32" ? path.win32.join : path.posix.join;
  return join(hostDir, BRIDGE_STATE_FILENAME);
}

// Environment handed to the detached bridge child: filtered host env + the fresh
// token (the only place the token travels; never argv, logs or the state file).
export function bridgeChildEnv(hostEnv = {}, { token } = {}) {
  if (!isBridgeToken(token)) {
    throw new Error("bridge token must be 64 lower-case hex characters");
  }
  return { ...filterHostEnv(hostEnv), LIMES_HOST_BRIDGE_TOKEN: token };
}

// Read the state file; returns null when absent or unreadable/invalid.
export async function readBridgeState(stateFile) {
  if (!stateFile) return null;
  let text;
  try {
    text = await fsp.readFile(stateFile, "utf8");
  } catch {
    return null;
  }
  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return null;
  const pid = parsed.pid;
  if (!Number.isSafeInteger(pid) || pid <= 0) return null;
  // Same shape checks as the Linux bridge: loopback URL, string origins, numeric time.
  if (typeof parsed.url !== "string" || !parsed.url.startsWith("http://127.0.0.1:")) return null;
  if (
    !Array.isArray(parsed.origins) ||
    parsed.origins.some((origin) => typeof origin !== "string")
  ) {
    return null;
  }
  if (
    typeof parsed.started_at !== "number" ||
    !Number.isFinite(parsed.started_at) ||
    parsed.started_at < 0
  ) {
    return null;
  }
  return {
    pid,
    url: parsed.url,
    origins: [...parsed.origins],
    started_at: parsed.started_at,
  };
}

// Atomically write the state file with mode 0600.
export async function writeBridgeState(stateFile, { pid, url, origins, started_at }) {
  const dir = path.dirname(stateFile);
  await fsp.mkdir(dir, { recursive: true, mode: 0o700 });
  const tempPath = path.join(
    dir,
    `.host-bridge.${process.pid}.${crypto.randomBytes(6).toString("hex")}.tmp`,
  );
  const payload =
    JSON.stringify({
      pid,
      url,
      origins: Array.isArray(origins) ? origins : [],
      started_at,
    }) + "\n";
  try {
    await fsp.writeFile(tempPath, payload, { mode: 0o600 });
    await fsp.chmod(tempPath, 0o600).catch(() => {});
    await fsp.rename(tempPath, stateFile);
    await fsp.chmod(stateFile, 0o600).catch(() => {});
  } catch (error) {
    try {
      await fsp.unlink(tempPath);
    } catch {
      // Temp file may not exist.
    }
    throw error;
  }
}

// Remove the state file. With `pid`, only when the file still records that pid (so a
// shutting-down bridge cannot delete a newer bridge's state).
export async function removeBridgeState(stateFile, { pid = null } = {}) {
  if (!stateFile) return false;
  if (pid !== null) {
    const state = await readBridgeState(stateFile);
    if (!state || state.pid !== pid) return false;
  }
  try {
    await fsp.unlink(stateFile);
    return true;
  } catch (error) {
    if (error && error.code === "ENOENT") return false;
    throw error;
  }
}

// Loopback `/health` probe for the bridge (`{"ok":true,"service":"limes-host-bridge"}`).
export function probeBridgeHealth(port, timeoutMs = 1500) {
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
        path: "/health",
        method: "GET",
        agent: false,
        timeout: timeoutMs,
        headers: { accept: "application/json" },
      },
      (response) => {
        let text = "";
        response.setEncoding("utf8");
        response.on("data", (chunk) => {
          if (text.length < 4096) text += chunk;
        });
        response.on("error", (error) => finish({ ok: false, error: error.code ?? error.message }));
        response.on("end", () => {
          if (response.statusCode !== 200) {
            finish({ ok: false, error: `HTTP ${response.statusCode}` });
            return;
          }
          try {
            const parsed = JSON.parse(text);
            if (parsed && parsed.ok === true && parsed.service === "limes-host-bridge") {
              finish({ ok: true });
            } else {
              finish({ ok: false, error: "unexpected /health body" });
            }
          } catch {
            finish({ ok: false, error: "non-JSON /health body" });
          }
        });
      },
    );
    request.on("timeout", () => request.destroy(new Error("timed out")));
    request.on("error", (error) => finish({ ok: false, error: error.code ?? error.message }));
    request.end();
  });
}

// Pure description of the detached child command: executable + argv + options. The
// token is never in argv; only in the child environment.
export function buildBridgeSpawnSpec({
  stateFile,
  allowOrigins,
  env,
  entry = LAUNCHER_ENTRY,
  executable = process.execPath,
}) {
  const origins = Array.isArray(allowOrigins) ? allowOrigins : parseOriginList(allowOrigins ?? []);
  return {
    command: executable,
    args: [
      entry,
      "bridge",
      "--state-file",
      stateFile,
      "--allow-origin",
      origins.join(","),
    ],
    options: { detached: true, stdio: "ignore", env, windowsHide: true },
  };
}

// Spawn `node limes-launcher.mjs bridge ...` detached and unref it, so it outlives
// `up`. Resolves `{pid, child, error}`; a spawn failure is returned, not thrown.
export function spawnBridgeProcess({
  stateFile,
  allowOrigins,
  env,
  entry = LAUNCHER_ENTRY,
  executable = process.execPath,
  spawn = spawnDefault,
}) {
  return new Promise((resolve) => {
    let spec;
    try {
      spec = buildBridgeSpawnSpec({ stateFile, allowOrigins, env, entry, executable });
    } catch (error) {
      resolve({ pid: null, child: null, error });
      return;
    }
    let child;
    try {
      child = spawn(spec.command, spec.args, spec.options);
    } catch (error) {
      resolve({ pid: null, child: null, error });
      return;
    }
    let settled = false;
    const finish = (value) => {
      if (settled) return;
      settled = true;
      resolve(value);
    };
    if (!child || typeof child.once !== "function") {
      finish({ pid: null, child: child ?? null, error: new Error("spawn did not return a process") });
      return;
    }
    child.once("error", (error) => finish({ pid: null, child, error }));
    child.once("spawn", () => {
      try {
        child.unref();
      } catch {
        // Best effort: the child is already detached.
      }
      finish({ pid: child.pid, child, error: null });
    });
  });
}

// Start the detached bridge and wait up to `timeoutMs` for its state file and
// `/health`. On failure the child/state are cleaned up and `{ok:false, error}` is
// returned (callers warn and continue without the bridge). The token is passed only
// in the child's environment.
export async function startHostBridge({
  stateFile,
  allowOrigins,
  token,
  hostEnv = process.env,
  spawnBridge = spawnBridgeProcess,
  probe = probeBridgeHealth,
  timeoutMs = BRIDGE_START_TIMEOUT_MS,
  sleep = sleepDefault,
  now = Date.now,
  pollMs = 100,
} = {}) {
  if (!stateFile) return { ok: false, error: "no bridge state file configured" };
  let origins;
  try {
    origins = parseOriginList(allowOrigins ?? []);
  } catch (error) {
    return { ok: false, error: error?.message ?? "invalid bridge allowlist" };
  }
  let env;
  try {
    env = bridgeChildEnv(hostEnv, { token });
  } catch (error) {
    return { ok: false, error: error?.message ?? "invalid bridge token" };
  }
  try {
    await fsp.mkdir(path.dirname(stateFile), { recursive: true, mode: 0o700 });
    await fsp.unlink(stateFile);
  } catch {
    // A missing state file is the normal case; a directory error surfaces on spawn.
  }

  let spawned;
  try {
    spawned = await spawnBridge({ stateFile, allowOrigins: origins, env });
  } catch (error) {
    spawned = { pid: null, child: null, error };
  }
  if (!spawned || spawned.error || !Number.isSafeInteger(spawned.pid) || spawned.pid <= 0) {
    const detail =
      spawned?.error?.code ?? spawned?.error?.message ?? "the bridge process did not start";
    return { ok: false, error: `could not start the host bridge (${redactBridgeText(String(detail), token)})` };
  }
  const pid = spawned.pid;
  const deadline = now() + timeoutMs;
  let lastError = "state file not written";

  for (;;) {
    const state = await readBridgeState(stateFile);
    if (state && state.pid === pid && typeof state.url === "string") {
      let port = null;
      try {
        const url = new URL(state.url);
        if (url.protocol === "http:" && url.hostname === "127.0.0.1" && url.port) {
          port = Number(url.port);
        }
      } catch {
        port = null;
      }
      if (port !== null && Number.isSafeInteger(port) && port > 0) {
        const budget = Math.max(100, Math.min(750, deadline - now()));
        const health = await probe(port, budget);
        if (health && health.ok) {
          return {
            ok: true,
            pid,
            url: state.url,
            origins: state.origins && state.origins.length > 0 ? state.origins : origins,
            token,
          };
        }
        lastError = health?.error ?? "health probe failed";
      } else {
        lastError = "invalid bridge URL in state file";
      }
    }
    if (now() >= deadline) break;
    await sleep(Math.max(10, Math.min(pollMs, deadline - now())));
  }

  // Never leave a half-started bridge or state file behind.
  try {
    if (spawned.child && typeof spawned.child.kill === "function") {
      spawned.child.kill("SIGTERM");
    }
  } catch {
    // Child already gone.
  }
  try {
    await fsp.unlink(stateFile);
  } catch {
    // Already removed.
  }
  return {
    ok: false,
    error: redactBridgeText(
      `the host bridge did not become healthy within ${Math.round(timeoutMs / 1000)}s (${lastError})`,
      token,
    ),
  };
}

function redactBridgeText(text, token) {
  const value = String(text ?? "");
  if (!isBridgeToken(token)) return value;
  return value.split(token).join("[redacted]");
}

// Stop the bridge recorded in the state file: SIGTERM the pid, wait briefly, remove
// the state file. Never throws for a missing/dead bridge; returns
// `{stopped, pid?, reason?, error?}`. `down` always calls this before touching the
// container, so a bridge is stopped even when the console container is absent.
export async function stopHostBridge({
  stateFile,
  kill = defaultKill,
  sleep = sleepDefault,
  now = Date.now,
  timeoutMs = 2000,
  pollMs = 50,
} = {}) {
  if (!stateFile) return { stopped: false, reason: "no-state-file" };
  let exists = true;
  try {
    await fsp.access(stateFile);
  } catch {
    exists = false;
  }
  if (!exists) return { stopped: false, reason: "absent" };

  const state = await readBridgeState(stateFile);
  if (!state) {
    try {
      await fsp.unlink(stateFile);
    } catch {
      // Already gone.
    }
    return { stopped: false, reason: "invalid-state", removed: true };
  }
  const pid = state.pid;
  if (pid === process.pid) {
    // Never signal ourselves; remove the bogus state instead (Linux does the same).
    try {
      await fsp.unlink(stateFile);
    } catch {
      // Already gone.
    }
    return { stopped: false, pid, reason: "self", removed: true };
  }
  const alive = () => {
    try {
      kill(pid, 0);
      return true;
    } catch (error) {
      return error?.code === "EPERM";
    }
  };
  if (!alive()) {
    try {
      await fsp.unlink(stateFile);
    } catch {
      // Already gone.
    }
    return { stopped: false, pid, reason: "not-running", removed: true };
  }
  try {
    kill(pid, "SIGTERM");
  } catch (error) {
    if (error?.code === "ESRCH") {
      try {
        await fsp.unlink(stateFile);
      } catch {
        // Already gone.
      }
      return { stopped: false, pid, reason: "not-running", removed: true };
    }
    return { stopped: false, pid, error: error?.code ?? "could not signal the host bridge" };
  }
  const deadline = now() + timeoutMs;
  while (alive() && now() < deadline) {
    await sleep(Math.max(10, Math.min(pollMs, deadline - now())));
  }
  let stillAlive = alive();
  if (stillAlive && process.platform !== "win32") {
    try {
      kill(pid, "SIGKILL");
    } catch {
      // Already gone.
    }
    const killDeadline = now() + 500;
    while (alive() && now() < killDeadline) await sleep(25);
    stillAlive = alive();
  }
  if (stillAlive) {
    return { stopped: false, pid, error: "the host bridge did not exit after SIGTERM" };
  }
  try {
    await fsp.unlink(stateFile);
  } catch {
    // Already gone.
  }
  return { stopped: true, pid };
}

// The `bridge` command: validate environment, bind loopback, write state 0600, print
// the listen line, and serve until SIGTERM/SIGINT. The token is read from
// LIMES_HOST_BRIDGE_TOKEN only; it is never accepted in argv and never printed.
// Resolves with the process exit code.
export async function runBridgeCommand(options = {}, deps = {}) {
  const env = deps.env ?? process.env;
  const out = deps.out ?? ((line) => process.stdout.write(line + "\n"));
  const err = deps.err ?? ((line) => process.stderr.write(line + "\n"));
  const platform = deps.platform ?? process.platform;
  const spawnPicker = deps.pickerSpawn ?? spawnDefault;

  const token = typeof env.LIMES_HOST_BRIDGE_TOKEN === "string" ? env.LIMES_HOST_BRIDGE_TOKEN.trim() : "";
  if (!isBridgeToken(token)) {
    err(
      "limes-launcher: host bridge: LIMES_HOST_BRIDGE_TOKEN must be set to a 64-character lower-case hex token (the bridge reads it from the environment, never from argv)",
    );
    return 2;
  }

  let origins;
  try {
    origins = parseOriginList(options.allowOrigins ?? []);
  } catch (error) {
    err(`limes-launcher: host bridge: ${error.message}`);
    return 2;
  }

  let limits;
  try {
    limits = resolveBridgeLimits(env);
  } catch (error) {
    err(`limes-launcher: host bridge: ${error.message}`);
    return 2;
  }

  const pickerOverride =
    options.picker !== undefined && options.picker !== null
      ? options.picker
      : env.LIMES_HOST_BRIDGE_PICKER;
  const picker =
    typeof pickerOverride === "string" && pickerOverride.trim() !== ""
      ? pickerOverride.trim()
      : null;

  let bridge;
  try {
    bridge = await createBridge({
      token,
      origins: origins.length > 0 ? origins : null,
      limits,
      picker,
      platform,
      env,
      spawn: spawnPicker,
      pickerTimeoutMs: deps.pickerTimeoutMs ?? PICKER_TIMEOUT_MS,
      log: (message) => err(`limes-launcher: host bridge: ${message}`),
    });
  } catch (error) {
    const detail = error?.code ?? error?.message ?? "unknown error";
    err(`limes-launcher: host bridge: could not listen on 127.0.0.1: ${redactBridgeText(String(detail), token)}`);
    return 2;
  }

  const stateFile = options.stateFile ?? null;
  let shuttingDown = false;
  let finish;
  const done = new Promise((resolve) => {
    finish = resolve;
  });
  const shutdown = async () => {
    if (shuttingDown) return;
    shuttingDown = true;
    try {
      await bridge.close();
    } catch {
      // Closing is best effort; the process is exiting.
    }
    if (stateFile) {
      try {
        await removeBridgeState(stateFile, { pid: process.pid });
      } catch {
        // The state file may already be gone.
      }
    }
    finish(0);
  };
  const onSignal = () => {
    void shutdown();
  };
  process.once("SIGTERM", onSignal);
  process.once("SIGINT", onSignal);

  if (stateFile) {
    try {
      await writeBridgeState(stateFile, {
        pid: process.pid,
        url: bridge.url,
        origins: bridge.origins,
        started_at: Math.floor(Date.now() / 1000),
      });
    } catch (error) {
      err(
        `limes-launcher: host bridge: could not write the state file: ${redactBridgeText(
          String(error?.code ?? error?.message ?? "error"),
          token,
        )}`,
      );
      process.removeListener("SIGTERM", onSignal);
      process.removeListener("SIGINT", onSignal);
      try {
        await bridge.close();
      } catch {
        // Already closing.
      }
      return 2;
    }
  }

  out(`limes-host-bridge listening on ${bridge.url}`);
  const code = await done;
  process.removeListener("SIGTERM", onSignal);
  process.removeListener("SIGINT", onSignal);
  return code;
}
