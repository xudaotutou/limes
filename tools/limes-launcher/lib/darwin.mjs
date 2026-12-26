// macOS local-first host entry (Docker Desktop / OrbStack / Colima).
//
// The console state is a named Docker volume (`limes-console-state` -> /state), not a
// host bind: console.db is SQLite WAL and must stay on the VM's local filesystem, not
// VirtioFS. The config dir (git.token + secrets/) stays a host bind under the user's
// home. The console runs as root inside the container so the existing root ownership
// handoff works against the volume; session containers still run as LIMES_LAUNCHER_USER
// (default 1000:1000). The host socket Node talks to and the daemon socket the console
// binds are separate values (see unix.mjs).

import fs from "node:fs";
import path from "node:path";
import { spawn } from "node:child_process";
import { LauncherError, UsageError } from "./errors.mjs";
import { DEFAULT_NETWORK, DockerClient } from "./docker.mjs";
import { upCommand, downCommand, statusCommand } from "./entry.mjs";
import { createUnixTransport, detectDarwinEngine } from "./unix.mjs";
import {
  stopHostBridge as defaultStopHostBridge,
  startHostBridge as defaultStartHostBridge,
} from "./bridge-main.mjs";

export const DEFAULT_DAEMON_SOCKET = "/var/run/docker.sock";
export const DEFAULT_STATE_VOLUME = "limes-console-state";
export const DEFAULT_LAUNCHER_USER = "1000:1000";

const UNSAFE_EXACT = new Set(["/", "/Users", "/tmp", "/private/tmp", "/var", "/private/var"]);

function normalizedHostPath(value) {
  const p = path.posix.normalize(String(value));
  return p.length > 1 ? p.replace(/\/+$/, "") : p;
}

export function macDirectoryProblem(dir, { label = "directory", homedir = "" } = {}) {
  if (typeof dir !== "string" || !dir.startsWith("/")) {
    return `the ${label} must be an absolute macOS path, got ${JSON.stringify(dir)}`;
  }
  const norm = normalizedHostPath(dir);
  const home = homedir ? normalizedHostPath(homedir) : "";
  if (UNSAFE_EXACT.has(norm)) {
    return `the ${label} ${JSON.stringify(dir)} is an unsafe mount root; choose a dedicated directory such as ~/.limes or ~/.config/limes`;
  }
  if (home && norm === home) {
    return `the ${label} ${JSON.stringify(dir)} must not be the home directory itself; choose a dedicated subdirectory`;
  }
  if (norm === "/private/var/folders" || norm.startsWith("/private/var/folders/")) {
    return `the ${label} ${JSON.stringify(dir)} is a temporary system directory; choose a persistent directory under your home`;
  }
  return null;
}

export function assertSafeMacDirectories({ stateDir, configDir, homedir }) {
  for (const [label, dir] of [
    ["host bridge state directory", stateDir],
    ["config directory", configDir],
  ]) {
    const problem = macDirectoryProblem(dir, { label, homedir });
    if (problem) throw new LauncherError(problem);
  }
  const state = normalizedHostPath(stateDir);
  const config = normalizedHostPath(configDir);
  if (state === config) {
    throw new LauncherError(
      `--state-dir and --config-dir must be separate directories (both are ${state}). The config dir holds git.token and secrets; the state dir holds only host-bridge.json on macOS.`,
    );
  }
  if (config.startsWith(state + "/") || state.startsWith(config + "/")) {
    throw new LauncherError(
      `--state-dir (${state}) and --config-dir (${config}) must not contain one another.`,
    );
  }
}

export function ensureHostDir(dir, mode = null) {
  fs.mkdirSync(dir, { recursive: true });
  if (mode !== null) {
    try {
      fs.chmodSync(dir, mode);
    } catch {
      // Best effort; the console still enforces secrets 0700 when it writes them.
    }
  }
}

export function defaultOpenBrowser(url) {
  return new Promise((resolve) => {
    try {
      const child = spawn("open", [url], { detached: true, stdio: "ignore" });
      child.on("error", (error) => resolve({ ok: false, error: error?.message ?? String(error) }));
      child.unref();
      resolve({ ok: true });
    } catch (error) {
      resolve({ ok: false, error: error?.message ?? String(error) });
    }
  });
}

function bridgeWarn(err, message) {
  err(`limes-launcher: warning: ${message}`);
}

async function prefixedStopBridge(stopBridge, bridgeStateFile, out, err) {
  let preStopped = false;
  if (!bridgeStateFile) return preStopped;
  try {
    const result = await stopBridge({ stateFile: bridgeStateFile });
    if (result?.stopped) {
      out(`host bridge: stopped (pid ${result.pid})`);
      preStopped = true;
    } else if (result?.error) {
      bridgeWarn(err, `could not stop the host bridge: ${result.error}`);
    } else if (result?.reason === "absent" || result?.reason === "not-running") {
      preStopped = true;
    }
  } catch (error) {
    bridgeWarn(err, `could not stop the host bridge: ${error?.message ?? error}`);
  }
  return preStopped;
}

export async function runDarwinCli({
  options,
  env = process.env,
  out = (line) => process.stdout.write(line + "\n"),
  err = (line) => process.stderr.write(line + "\n"),
  deps = {},
} = {}) {
  const homedir = deps.homedir ?? env.HOME ?? "";
  const stateDir = options.stateDir ?? path.posix.join(homedir, ".limes");
  const configDir = options.configDir;
  const bridgeDeps = deps.bridge ?? {};
  const bridgeStateFile =
    bridgeDeps.stateFile ?? path.posix.join(stateDir, "host-bridge.json");
  const stopBridge = bridgeDeps.stop ?? defaultStopHostBridge;

  try {
    // The state directory is only the host bridge-state location on macOS; the console
    // state volume is created after the engine is known.
    assertSafeMacDirectories({ stateDir, configDir, homedir });

    // `down` stops the bridge recorded in the host state file before touching Docker, so
    // it works even when the engine is down (same contract as Linux start's down).
    if (options.command === "down") {
      await prefixedStopBridge(stopBridge, bridgeStateFile, out, err);
      const engine = await detectDarwinEngine({
        socket: options.socket,
        env,
        homedir,
        probe: deps.probeEngine,
      });
      const docker =
        deps.docker ??
        new DockerClient(createUnixTransport({ socketPath: engine.hostSocket }));
      return await downCommand({
        docker,
        name: options.name,
        out,
        err,
        bridgeStateFile: null,
        stopBridge,
      });
    }

    const engine = await detectDarwinEngine({
      socket: options.socket,
      env,
      homedir,
      probe: deps.probeEngine,
    });
    const docker =
      deps.docker ??
      new DockerClient(createUnixTransport({ socketPath: engine.hostSocket }));

    if (options.command === "status") {
      return await statusCommand({
        docker,
        name: options.name,
        out,
        probeHealth: deps.probeHealth,
      });
    }

    // up: host dirs first (config/secrets + bridge-state), then the state volume.
    ensureHostDir(stateDir, 0o700);
    ensureHostDir(configDir, 0o700);
    ensureHostDir(path.posix.join(configDir, "secrets"), 0o700);

    let volume = await docker.inspectVolume(options.stateVolume);
    if (!volume) {
      try {
        volume = await docker.createVolume(options.stateVolume);
      } catch (error) {
        // Another writer may have created it between inspect and create.
        volume = await docker.inspectVolume(options.stateVolume);
        if (!volume) throw error;
      }
    }
    const mountpoint = volume?.Mountpoint;
    if (typeof mountpoint !== "string" || !mountpoint.startsWith("/")) {
      throw new LauncherError(
        `the Docker volume "${options.stateVolume}" has no usable Mountpoint (got ${JSON.stringify(mountpoint)}); the console's session binds need a daemon-visible state root.`,
      );
    }

    const launcherUser =
      options.launcherUser ?? (typeof env.LIMES_LAUNCHER_USER === "string" && env.LIMES_LAUNCHER_USER.trim() !== ""
        ? env.LIMES_LAUNCHER_USER.trim()
        : DEFAULT_LAUNCHER_USER);
    const bridge = {
      stateFile: bridgeStateFile,
      env,
      stop: stopBridge,
      spawn: bridgeDeps.spawn,
      probe: bridgeDeps.probe,
      token: bridgeDeps.token,
      timeoutMs: bridgeDeps.timeoutMs,
    };
    await upCommand({
      docker,
      out,
      err,
      name: options.name,
      image: options.image,
      port: options.port,
      sessionImage: options.sessionImage,
      personLabel: options.personLabel,
      toolhostImage: options.toolhostImage,
      apiBase: options.apiBase,
      apiStyle: options.apiStyle,
      timeoutMs: options.timeoutMs,
      restart: options.restart,
      hostState: mountpoint,
      hostConfig: configDir,
      socketPath: options.daemonSocket,
      socketBindSource: options.daemonSocket,
      socketGid: 0,
      stateVolume: options.stateVolume,
      profile: "docker",
      user: "0:0",
      groupAdd: ["0"],
      auditFile: "/state/audit/usage.jsonl",
      selinux: "off",
      launcherUser,
      extraEnv: options.forwardedEnv ?? [],
      network: env.LIMES_LAUNCHER_NETWORK || DEFAULT_NETWORK,
      token: deps.token,
      probeHealth: deps.probeHealth,
      sleep: deps.sleep,
      now: deps.now,
      bridgeStateFile,
      bridgeEnv: env,
      bridgeToken: bridge.token,
      bridgeTimeoutMs: bridge.timeoutMs,
      spawnBridge: bridge.spawn,
      probeBridgeHealth: bridge.probe,
      stopBridge,
      openBrowser: deps.openBrowser ?? defaultOpenBrowser,
      noOpen: options.noOpen,
    });
    return 0;
  } catch (error) {
    const message = error && error.message ? error.message : String(error);
    err(`limes-launcher: ${message}`);
    return typeof error?.exitCode === "number" ? error.exitCode : 2;
  }
}

export { defaultStartHostBridge, defaultStopHostBridge };
