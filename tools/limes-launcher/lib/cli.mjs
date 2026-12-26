// Wire the argument parser, WSL discovery and the three commands together.

import os from "node:os";
import path from "node:path";
import { parseCli, USAGE } from "./args.mjs";
import { LauncherError, UsageError } from "./errors.mjs";
import { WslHost } from "./wsl.mjs";
import { DEFAULT_NETWORK, DockerClient } from "./docker.mjs";
import { upCommand, downCommand, statusCommand } from "./entry.mjs";
import { runDarwinCli } from "./darwin.mjs";
import {
  bridgeStateFileFor,
  runBridgeCommand,
  stopHostBridge as defaultStopHostBridge,
} from "./bridge-main.mjs";
import {
  assertSafeDirectory,
  assertSeparateDirectories,
  daemonPathForWslPath,
  isWindowsDrivePath,
  normalizePosixPath,
  parseWslUnc,
  windowsDriveToWslFallback,
} from "./paths.mjs";

async function mapDirectory(hostPath, { label, kiri, wslHost }) {
  const unc = parseWslUnc(hostPath);
  if (unc) {
    if (unc.distro !== kiri.distro) {
      throw new LauncherError(
        `the ${label} "${hostPath}" is in WSL distro "${unc.distro}", but the Kiri socket was found for distro "${kiri.distro}". Pass --wsl-distro ${unc.distro} or use a Windows drive path such as E:\\... for the directory.`,
      );
    }
    return {
      kind: "unc",
      hostPath,
      distroPath: unc.wslPath,
      daemonPath: daemonPathForWslPath(unc.wslPath, kiri.rootsPrefix),
    };
  }
  if (isWindowsDrivePath(hostPath)) {
    let distroPath;
    try {
      distroPath = await wslHost.wslpath(kiri.distro, hostPath);
    } catch {
      distroPath = windowsDriveToWslFallback(hostPath);
    }
    distroPath = normalizePosixPath(distroPath);
    return {
      kind: "windows",
      hostPath,
      distroPath,
      daemonPath: daemonPathForWslPath(distroPath, kiri.rootsPrefix),
    };
  }
  if (hostPath.startsWith("/")) {
    const distroPath = normalizePosixPath(hostPath);
    return {
      kind: "wsl",
      hostPath,
      distroPath,
      daemonPath: daemonPathForWslPath(distroPath, kiri.rootsPrefix),
    };
  }
  throw new LauncherError(
    `the ${label} must be an absolute path: a Windows drive path (C:\\...) or a WSL path (/...), got "${hostPath}".`,
  );
}

export async function resolveUpDirectories({ options, kiri, wslHost }) {
  const state = await mapDirectory(options.stateDir, { label: "state directory", kiri, wslHost });
  const config = await mapDirectory(options.configDir, { label: "config directory", kiri, wslHost });

  for (const mapped of [state, config]) {
    if (mapped.kind !== "windows" && mapped.daemonPath !== mapped.distroPath && !kiri.rootsPresent) {
      throw new LauncherError(
        `Kiri has no host-visible rootfs for WSL distro "${kiri.distro}" at ${kiri.rootsPrefix}, so ${mapped.hostPath} cannot be used as a bind source. Use a Windows drive path for --state-dir/--config-dir (for example E:\\...) or run Kiri with a WSL distro that has a rootfs mount.`,
      );
    }
  }
  assertSafeDirectory({
    label: "state directory",
    hostPath: state.hostPath,
    distroPath: state.distroPath,
    daemonPath: state.daemonPath,
    rootsPrefix: kiri.rootsPrefix,
  });
  assertSafeDirectory({
    label: "config directory",
    hostPath: config.hostPath,
    distroPath: config.distroPath,
    daemonPath: config.daemonPath,
    rootsPrefix: kiri.rootsPrefix,
  });
  assertSeparateDirectories({
    stateHost: state.hostPath,
    stateDaemon: state.daemonPath,
    configHost: config.hostPath,
    configDaemon: config.daemonPath,
  });

  // console.db is SQLite WAL: a Windows drive (DrvFs under Kiri) cannot host it. Reject it
  // before creating anything instead of failing at /api/health after a 30 s wait.
  if (/^\/mnt\/[A-Za-z](?:\/|$)/.test(state.daemonPath)) {
    throw new LauncherError(
      `state directory "${state.hostPath}" is on a Windows drive (DrvFs under Kiri), which cannot host console.db (SQLite WAL). Use a WSL ext4 path under your WSL home (for example /home/you/.limes, the default when --state-dir is omitted) or a \\\\wsl.localhost\\<distro>\\... path.`,
    );
  }
  // The console no longer requires a provider.key (ADR 0035): the person configures
  // providers and secrets in the console, and the console owns `<config>/secrets`
  // (`LIMES_CONSOLE_SECRETS_DIR`, mounted read-write at /config/secrets). Create the
  // state directory, the config directory and its secrets directory before Docker binds
  // them, and make secrets 0700 now (the console also enforces it on write).
  const secretsDistroPath = path.posix.join(config.distroPath, "secrets");
  await wslHost.mkdir(kiri.distro, state.distroPath);
  await wslHost.mkdir(kiri.distro, config.distroPath);
  await wslHost.mkdir(kiri.distro, secretsDistroPath);
  const chmod = await wslHost.run(kiri.distro, ["chmod", "700", secretsDistroPath]);
  if (chmod.code !== 0) {
    throw new LauncherError(
      `could not set 0700 on the secrets directory ${secretsDistroPath} in WSL distro "${kiri.distro}" (exit ${chmod.code}). On a Windows drive (DrvFs) POSIX modes are not enforced; keep the config directory on WSL ext4 or protect it with Windows ACLs.`,
    );
  }
  return { state, config };
}

async function wslHomeDir(wslHost, distro) {
  const result = await wslHost.run(distro, ["sh", "-c", 'printf %s "$HOME"']);
  if (result.code !== 0) {
    throw new LauncherError(
      `could not read $HOME in WSL distro "${distro}" (exit ${result.code}); pass --state-dir /home/<you>/.limes explicitly.`,
    );
  }
  const home = result.stdout.toString("utf8").trim();
  if (!home.startsWith("/")) {
    throw new LauncherError(
      `WSL distro "${distro}" reported an unexpected home directory ${JSON.stringify(home)}; pass --state-dir /home/<you>/.limes explicitly.`,
    );
  }
  return home;
}

async function defaultWslStateDir(wslHost, { options, env }) {
  let distro = options.wslDistro ?? (env.WSL_DISTRO_NAME || null);
  if (!distro) {
    try {
      const probed = await wslHost.probeSockets();
      distro = probed.defaultDistro;
    } catch {
      distro = null;
    }
  }
  if (!distro) return { stateDir: null, distro: null };
  try {
    const home = await wslHomeDir(wslHost, distro);
    return { stateDir: path.posix.join(home, ".limes"), distro };
  } catch {
    return { stateDir: null, distro };
  }
}

export async function runCli(argv, deps = {}) {
  const env = deps.env ?? process.env;
  const homedir = deps.homedir ?? os.homedir();
  const platform = deps.platform ?? process.platform;
  const out = deps.out ?? ((line) => process.stdout.write(line + "\n"));
  const err = deps.err ?? ((line) => process.stderr.write(line + "\n"));

  let parsed;
  try {
    parsed = parseCli(argv, { env, homedir, platform });
  } catch (error) {
    if (error instanceof UsageError) {
      err(`limes-launcher: ${error.message}`);
      err("Run: node tools/limes-launcher/limes-launcher.mjs --help");
      return 2;
    }
    throw error;
  }
  if (parsed.help) {
    out(USAGE);
    return 0;
  }
  // The bridge subcommand is the loopback folder bridge that `up` starts detached. It
  // is pure Node and cross-platform, so it does not require Windows or WSL/Kiri.
  if (parsed.command === "bridge") {
    return await runBridgeCommand(parsed.options, {
      env,
      out,
      err,
      platform,
      pickerSpawn: deps.pickerSpawn,
      pickerTimeoutMs: deps.pickerTimeoutMs,
    });
  }
  if (platform === "darwin") {
    return await runDarwinCli({
      options: parsed.options,
      env,
      out,
      err,
      deps: {
        homedir,
        bridge: deps.bridge,
        docker: deps.docker,
        probeEngine: deps.probeEngine,
        probeHealth: deps.probeHealth,
        openBrowser: deps.openBrowser,
        sleep: deps.sleep,
        now: deps.now,
        token: deps.token,
      },
    });
  }
  if (platform !== "win32") {
    err(
      "limes-launcher: this host entry supports Windows (Kiri/WSL) and macOS (Docker Desktop/OrbStack/Colima). On Linux use limes-console setup/start/down; the bridge subcommand works on any platform.",
    );
    return 2;
  }

  const options = parsed.options;
  const bridgeDeps = deps.bridge ?? {};
  try {
    const wslHost = deps.wslHost ?? new WslHost();

    // P2: `down` stops the host bridge recorded in the state file first, even when the
    // console container (or Kiri/WSL itself) is unavailable. For a Windows drive, UNC or
    // POSIX `--state-dir` the state path needs no Kiri lookup; a WSL-path state dir uses
    // `--wsl-distro`/`WSL_DISTRO_NAME` when present, otherwise it is resolved after Kiri.
    if (parsed.command === "down") {
      // Resolve the host bridge state file without needing Kiri: an explicit state dir
      // (drive/UNC or WSL path with a distro hint) or the default WSL home (probed via
      // wsl.exe) all work while Kiri is down; only a bare WSL path with no distro hint
      // waits for the probe. A bridge is stopped before Docker is touched.
      let stateDir = options.stateDir;
      let distroHint = options.wslDistro ?? (env.WSL_DISTRO_NAME || null);
      if (stateDir === null) {
        const resolved = await defaultWslStateDir(wslHost, { options, env });
        stateDir = resolved.stateDir;
        distroHint = distroHint ?? resolved.distro;
      }
      const wslStateDir = typeof stateDir === "string" && /^\/(?!\/)/.test(stateDir);
      if (wslStateDir && !distroHint) {
        try {
          const probed = await wslHost.probeSockets();
          distroHint = probed.defaultDistro;
        } catch {
          // No WSL/default distro: cannot locate the host bridge state file; continue to
          // Kiri resolution (which will report WSL/Kiri unavailability).
        }
      }
      let bridgeStateFile = bridgeDeps.stateFile ?? null;
      if (!bridgeStateFile && stateDir !== null && (!wslStateDir || distroHint)) {
        try {
          bridgeStateFile = bridgeStateFileFor(stateDir, { distro: distroHint, platform });
        } catch {
          bridgeStateFile = null;
        }
      }
      let preStopped = false;
      if (bridgeStateFile) {
        preStopped = true;
        const stopBridge = bridgeDeps.stop ?? defaultStopHostBridge;
        try {
          const result = await stopBridge({ stateFile: bridgeStateFile });
          if (result?.stopped) {
            out(`host bridge: stopped (pid ${result.pid})`);
          } else if (result?.error) {
            err(`limes-launcher: warning: could not stop the host bridge: ${result.error}`);
          }
        } catch (error) {
          err(`limes-launcher: warning: could not stop the host bridge: ${error?.message ?? error}`);
        }
      }
      const kiri = await wslHost.resolveKiri({ distro: options.wslDistro, socket: options.socket });
      const docker =
        deps.docker ??
        new DockerClient(await wslHost.createDockerTransport(kiri.distro, kiri.socketPath));
      if (stateDir === null) {
        stateDir = path.posix.join(await wslHomeDir(wslHost, kiri.distro), ".limes");
      }
      const remainingStateFile = preStopped
        ? null
        : (bridgeDeps.stateFile ??
          (wslStateDir && !distroHint
            ? bridgeStateFileFor(stateDir, { distro: kiri.distro, platform })
            : bridgeStateFileFor(stateDir, { distro: kiri.distro, platform })));
      return await downCommand({
        docker,
        name: options.name,
        out,
        err,
        bridgeStateFile: remainingStateFile,
        stopBridge: bridgeDeps.stop,
      });
    }

    const kiri = await wslHost.resolveKiri({ distro: options.wslDistro, socket: options.socket });
    const docker =
      deps.docker ??
      new DockerClient(await wslHost.createDockerTransport(kiri.distro, kiri.socketPath));

    // Default state dir: `<WSL home>/.limes` on the distro's ext4 (never the Windows
    // profile/DrvFs, which cannot host SQLite WAL). An explicit --state-dir/LIMES_HOME
    // wins; resolveUpDirectories rejects a drive path before creating anything.
    let stateDir = options.stateDir;
    if (stateDir === null) {
      stateDir = path.posix.join(await wslHomeDir(wslHost, kiri.distro), ".limes");
    }

    // P2: the host bridge state file lives beside the console state. Tests may inject
    // `deps.bridge.stateFile` (so they never write at a Windows-looking path on Linux);
    // otherwise it is `<stateDir>/host-bridge.json` on the host side.
    const bridgeStateFile =
      bridgeDeps.stateFile ??
      bridgeStateFileFor(stateDir, { distro: kiri.distro, platform });
    const stopBridge = bridgeDeps.stop;

    if (parsed.command === "status") {
      return await statusCommand({
        docker,
        name: options.name,
        out,
        probeHealth: deps.probeHealth,
      });
    }

    const dirs = await resolveUpDirectories({
      options: { ...options, stateDir },
      kiri,
      wslHost,
    });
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
      hostState: dirs.state.daemonPath,
      hostConfig: dirs.config.daemonPath,
      socketPath: kiri.socketPath,
      socketGid: kiri.gid,
      profile: "kiri",
      auditFile: "/state/audit/usage.jsonl",
      selinux: "off",
      launcherUser: options.launcherUser,
      extraEnv: options.forwardedEnv ?? [],
      network: env.LIMES_LAUNCHER_NETWORK || DEFAULT_NETWORK,
      token: deps.token,
      probeHealth: deps.probeHealth,
      sleep: deps.sleep,
      now: deps.now,
      bridgeStateFile,
      bridgeEnv: bridgeDeps.env ?? env,
      bridgeToken: bridgeDeps.token,
      bridgeTimeoutMs: bridgeDeps.timeoutMs,
      spawnBridge: bridgeDeps.spawn,
      probeBridgeHealth: bridgeDeps.probe,
      stopBridge,
    });
    return 0;
  } catch (error) {
    const message = error && error.message ? error.message : String(error);
    err(`limes-launcher: ${message}`);
    return typeof error?.exitCode === "number" ? error.exitCode : 2;
  }
}
