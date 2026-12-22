// Wire the argument parser, WSL discovery and the three commands together.

import os from "node:os";
import path from "node:path";
import { parseCli, USAGE } from "./args.mjs";
import { LauncherError, UsageError } from "./errors.mjs";
import { WslHost } from "./wsl.mjs";
import { DEFAULT_NETWORK, DockerClient } from "./docker.mjs";
import { upCommand, downCommand, statusCommand } from "./entry.mjs";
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
  providerKeyHostPath,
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
    daemonPath: state.daemonPath,
    rootsPrefix: kiri.rootsPrefix,
  });
  assertSafeDirectory({
    label: "config directory",
    hostPath: config.hostPath,
    daemonPath: config.daemonPath,
    rootsPrefix: kiri.rootsPrefix,
  });
  assertSeparateDirectories({
    stateHost: state.hostPath,
    stateDaemon: state.daemonPath,
    configHost: config.hostPath,
    configDaemon: config.daemonPath,
  });

  const keyDistroPath = path.posix.join(config.distroPath, "provider.key");
  const keyHostPath = providerKeyHostPath(config.hostPath);
  const status = await wslHost.providerKeyStatus(kiri.distro, keyDistroPath);
  if (status !== "ok") {
    const what = status === "missing" ? "is missing" : status === "empty" ? "is empty" : "is not a regular file";
    throw new LauncherError(
      `provider.key ${what}: ${keyHostPath}\n\n` +
        "The console image runs `limes-console serve` and needs the provider key mounted read-only at /config/provider.key. " +
        "Put your provider key, and only the key, in that file (the same layout `limes-console setup` writes), or pass --config-dir pointing at an existing config directory. " +
        "The config directory is mounted only into the console container (/config, read-only); it never enters session containers.\n\n" +
        "PowerShell example:\n" +
        '  New-Item -ItemType Directory -Force "$env:APPDATA\\limes" | Out-Null\n' +
        '  Set-Content -NoNewline -Encoding ascii "$env:APPDATA\\limes\\provider.key" "YOUR_PROVIDER_KEY"',
    );
  }
  // Only after the preflight has passed: the state directory must exist before
  // Docker creates the bind mount.
  await wslHost.mkdir(kiri.distro, state.distroPath);
  return { state, config };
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
  if (platform !== "win32") {
    err(
      "limes-launcher: this host entry targets Windows: it drives Kiri through wsl.exe. Run it with Windows Node.js from the repository checkout.",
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
      const distroHint = options.wslDistro ?? (env.WSL_DISTRO_NAME || null);
      const wslStateDir = /^\/(?!\/)/.test(options.stateDir);
      let bridgeStateFile = bridgeDeps.stateFile ?? null;
      if (!bridgeStateFile && (!wslStateDir || distroHint)) {
        bridgeStateFile = bridgeStateFileFor(options.stateDir, {
          distro: distroHint,
          platform,
        });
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
      const remainingStateFile = preStopped
        ? null
        : (bridgeStateFile ?? bridgeStateFileFor(options.stateDir, { distro: kiri.distro, platform }));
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

    // P2: the host bridge state file lives beside the console state. Tests may inject
    // `deps.bridge.stateFile` (so they never write at a Windows-looking path on Linux);
    // otherwise it is `<stateDir>/host-bridge.json` on the host side.
    const bridgeStateFile =
      bridgeDeps.stateFile ??
      bridgeStateFileFor(options.stateDir, { distro: kiri.distro, platform });
    const stopBridge = bridgeDeps.stop;

    if (parsed.command === "status") {
      return await statusCommand({
        docker,
        name: options.name,
        out,
        probeHealth: deps.probeHealth,
      });
    }

    const dirs = await resolveUpDirectories({ options, kiri, wslHost });
    await upCommand({
      docker,
      out,
      err,
      name: options.name,
      image: options.image,
      port: options.port,
      sessionImage: options.sessionImage,
      apiBase: options.apiBase,
      apiStyle: options.apiStyle,
      timeoutMs: options.timeoutMs,
      restart: options.restart,
      hostState: dirs.state.daemonPath,
      hostConfig: dirs.config.daemonPath,
      socketPath: kiri.socketPath,
      socketGid: kiri.gid,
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
