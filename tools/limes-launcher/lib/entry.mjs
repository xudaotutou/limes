// The commands. Pure orchestration over an injected Docker client and health probe
// so the flow can be tested without a daemon or a container.

import { randomBytes } from "node:crypto";
import { setTimeout as sleepDefault } from "node:timers/promises";
import { LauncherError } from "./errors.mjs";
import {
  buildCreateBody,
  ownedConsoleLabelsProblem,
  ownedToolhostLabelsProblem,
  CONSOLE_RESTART_DEFAULT,
  TOOLHOST_CONTAINER_NAME_DEFAULT,
  publishedHostPort,
  redactSecret,
  shortId,
  CONTAINER_PORT,
  DEFAULT_NETWORK,
  NETWORK_LABELS,
} from "./docker.mjs";
import { probeHealth as defaultProbeHealth } from "./probe.mjs";
import {
  startHostBridge as defaultStartHostBridge,
  stopHostBridge as defaultStopHostBridge,
  BRIDGE_START_TIMEOUT_MS,
} from "./bridge-main.mjs";

export { CONTAINER_PORT };

export function newToken() {
  // 32 random bytes -> 64 lower-case hex, the shape limes-console start uses.
  return randomBytes(32).toString("hex");
}

function redactedError(error, token, extraSecrets = []) {
  let message = error && error.message ? error.message : String(error);
  for (const secret of [token, ...extraSecrets]) {
    if (secret) message = redactSecret(message, secret);
  }
  return new LauncherError(message, { exitCode: error?.exitCode ?? 2, cause: error });
}

function warningLine(prefix, error, secrets = []) {
  let message = error && error.message ? error.message : String(error);
  for (const secret of secrets) {
    if (secret) message = redactSecret(message, secret);
  }
  return `limes-launcher: warning: ${prefix}: ${message}`;
}

export async function waitForHealthy({
  docker,
  id,
  port,
  timeoutMs,
  probeHealth = defaultProbeHealth,
  sleep = sleepDefault,
  now = Date.now,
}) {
  const deadline = now() + timeoutMs;
  let lastError = "no response";
  let lastInspect = 0;
  for (;;) {
    const remaining = deadline - now();
    const probe = await probeHealth(port, Math.max(250, Math.min(1500, remaining)));
    if (probe.ok) return;
    lastError = probe.error ?? "not ready";
    if (now() >= deadline) break;
    if (now() - lastInspect >= 1000) {
      lastInspect = now();
      const info = await docker.inspectContainer(id);
      if (!info) {
        throw new LauncherError("the console container disappeared while waiting for /api/health");
      }
      if (info.State?.Running !== true) {
        const exit = info.State?.ExitCode;
        const exitText = exit !== undefined && exit !== 0 ? `, exit code ${exit}` : "";
        throw new LauncherError(
          `the console container exited before /api/health became ready (status ${info.State?.Status ?? "unknown"}${exitText})`,
        );
      }
    }
    await sleep(Math.max(50, Math.min(300, deadline - now())));
  }
  throw new LauncherError(
    `the console did not answer /api/health at http://127.0.0.1:${port}/ within ${Math.round(timeoutMs / 1000)}s (last error: ${lastError})`,
  );
}

async function ensureNetwork(docker, name) {
  const existing = await docker.inspectNetwork(name);
  if (existing) {
    const labels = existing.Labels ?? {};
    if (labels["limes/console-network"] !== NETWORK_LABELS["limes/console-network"]) {
      throw new LauncherError(
        `network "${name}" already exists but is not managed by limes-launcher; choose another network name`,
      );
    }
    return;
  }
  await docker.createNetwork(name);
}

async function safeLogs(docker, id, token) {
  try {
    const text = await docker.logs(id, { tail: 60 });
    if (!text) return "";
    const clean = redactSecret(text, token).trimEnd();
    if (!clean) return "";
    return clean.length > 4000 ? clean.slice(-4000) : clean;
  } catch {
    return "";
  }
}

async function safeRemove(docker, id, err) {
  try {
    await docker.removeContainer(id, { force: true });
  } catch (error) {
    err(`limes-launcher: warning: could not remove container ${shortId(id)}: ${error.message}`);
  }
}

// Best-effort stop and removal of the console-managed `limes-toolhost` container (ADR
// 0035). Only a container carrying the console's three toolhost ownership labels is
// touched; a same-named foreign container is left alone with a warning. An absent
// container or any inspect/stop/remove failure is reported as a warning and swallowed, so
// `up`/`down` never turn a toolhost problem into their own failure.
export async function cleanupOwnedToolhost(
  docker,
  { name = TOOLHOST_CONTAINER_NAME_DEFAULT, err = () => {} } = {},
) {
  let info;
  try {
    info = await docker.inspectContainer(name);
  } catch (error) {
    err(
      warningLine(`could not inspect toolhost container "${name}"`, error),
    );
    return { removed: false, reason: "inspect-failed" };
  }
  if (!info) return { removed: false, reason: "absent" };
  const labelProblem = ownedToolhostLabelsProblem(info.Config?.Labels ?? {});
  if (labelProblem) {
    err(
      `limes-launcher: warning: leaving container "${name}" untouched: ${labelProblem}. Only a console-managed toolhost container is removed; foreign containers are never touched.`,
    );
    return { removed: false, reason: "foreign" };
  }
  const id = info.Id ?? name;
  try {
    if (info.State?.Running === true) {
      try {
        await docker.stopContainer(id, 10);
      } catch {
        // Continue to a forced remove: a stuck toolhost must not keep the stale container.
      }
    }
    await docker.removeContainer(id, { force: true });
    return { removed: true, id };
  } catch (error) {
    err(
      warningLine(`could not remove toolhost container ${shortId(id)}`, error),
    );
    return { removed: false, reason: "remove-failed" };
  }
}

// Stop and remove a container, checking the ownership labels again first.
export async function removeOwnedConsole(docker, info, nameForMessage) {
  const labelProblem = ownedConsoleLabelsProblem(info.Config?.Labels ?? {});
  if (labelProblem) {
    throw new LauncherError(
      `refusing to remove container "${nameForMessage ?? shortId(info.Id)}": ${labelProblem}. Only containers labelled app.kubernetes.io/name=limes, limes/console-managed-by=limes-launcher and limes/console-role=console are removed by this launcher.`,
    );
  }
  if (info.State?.Running === true) {
    try {
      await docker.stopContainer(info.Id, 10);
    } catch {
      // Continue to a forced remove below: down must not leave a stuck console.
    }
  }
  await docker.removeContainer(info.Id, { force: true });
}

export async function upCommand(opts) {
  const {
    docker,
    out,
    err,
    name,
    image,
    port,
    sessionImage,
    personLabel = null,
    toolhostImage,
    apiBase,
    apiStyle,
    timeoutMs,
    hostState,
    hostConfig,
    socketPath,
    socketGid = null,
    socketBindSource = null,
    network = DEFAULT_NETWORK,
    restart = CONSOLE_RESTART_DEFAULT,
    mcpInternalToken = newToken(),
    profile = "kiri",
    user = null,
    groupAdd = null,
    stateVolume = null,
    configVolume = null,
    secretsVolume = null,
    auditFile = "/state/audit/usage.jsonl",
    selinux = "off",
    launcherUser = null,
    extraEnv = [],
    openBrowser = null,
    noOpen = false,
    // P2 host bridge lifecycle. `bridgeStateFile` enables the bridge; when it is
    // absent (direct unit callers) no bridge is started and no bridge env is sent.
    bridgeStateFile = null,
    bridgeEnv = process.env,
    bridgeToken = null,
    bridgeTimeoutMs = BRIDGE_START_TIMEOUT_MS,
    bridgeAllowOrigins = null,
    startBridge = defaultStartHostBridge,
    stopBridge = defaultStopHostBridge,
    spawnBridge = undefined,
    probeBridgeHealth = undefined,
  } = opts;
  const token = opts.token ?? newToken();
  const probeHealth = opts.probeHealth ?? defaultProbeHealth;
  const sleep = opts.sleep ?? sleepDefault;
  const now = opts.now ?? Date.now;

  const bridge = bridgeStateFile
    ? { stateFile: bridgeStateFile, token: bridgeToken ?? newToken() }
    : null;
  let bridgeStarted = null;

  try {
    const imageInfo = await docker.inspectImage(image);
    if (!imageInfo) {
      throw new LauncherError(
        `image "${image}" is not present in the container runtime's image store. Build it first (for example \`just console-image\` / \`limes-console:dev\`; the Kubernetes image is \`just console-image-k8s\` / \`limes-console-k8s:dev\`) or pass --image; this entry never pulls images.`,
      );
    }
    // Linux `start` probes both images before creating anything. Do the same here so a
    // missing session image fails now instead of surfacing as the first session's launch
    // error after a healthy console.
    if (sessionImage !== image) {
      const sessionInfo = await docker.inspectImage(sessionImage);
      if (!sessionInfo) {
        throw new LauncherError(
          `session image "${sessionImage}" is not present in the container runtime's image store. Build it first (for example \`just image\` / \`limes:dev\`) or pass --session-image; this entry never pulls images.`,
        );
      }
    }

    await ensureNetwork(docker, network);
    const existing = await docker.inspectContainer(name);
    if (existing) {
      const labelProblem = ownedConsoleLabelsProblem(existing.Config?.Labels ?? {});
      if (labelProblem) {
        throw new LauncherError(
          `refusing to replace container "${name}": ${labelProblem}. It is not managed by limes-launcher; choose another --name or remove it yourself.`,
        );
      }
    }

    // P2: stop any stale bridge from a previous run, then start a fresh detached
    // bridge before the console container is created. A bridge failure is a warning:
    // `up` still starts the console without folder access (GET /api/host -> null).
    if (bridge) {
      try {
        const stale = await stopBridge({ stateFile: bridge.stateFile });
        if (stale?.stopped) {
          err(`limes-launcher: stopped stale host bridge (pid ${stale.pid})`);
        } else if (stale?.error) {
          err(
            warningLine(
              "could not stop the stale host bridge",
              stale.error,
              [token, bridge.token],
            ),
          );
        }
      } catch (error) {
        err(warningLine("could not stop the stale host bridge", error, [token, bridge.token]));
      }

      const origins =
        bridgeAllowOrigins ?? [`http://127.0.0.1:${port}`, `http://localhost:${port}`];
      let started;
      try {
        started = await startBridge({
          stateFile: bridge.stateFile,
          allowOrigins: origins,
          token: bridge.token,
          hostEnv: bridgeEnv,
          spawnBridge,
          probe: probeBridgeHealth,
          timeoutMs: bridgeTimeoutMs,
          sleep,
          now,
        });
      } catch (error) {
        started = { ok: false, error: error?.message ?? String(error) };
      }
      if (started?.ok) {
        bridgeStarted = {
          stateFile: bridge.stateFile,
          pid: started.pid,
          url: started.url,
          token: bridge.token,
        };
      } else {
        const detail = started?.error ?? "the host bridge did not start";
        err(warningLine(
          "the host bridge could not start; continuing without local folder access",
          detail,
          [token, bridge.token],
        ));
      }
    }

    if (existing) {
      err(`limes-launcher: replacing existing console container ${name} (${shortId(existing.Id)})`);
      await removeOwnedConsole(docker, existing, name);
    }

    // A stale console-managed toolhost from a previous run would be reused by the new
    // console (holding its old state bind/image), so remove an owned one best-effort
    // before the console is created; the new console starts a fresh one. A same-named
    // foreign container is never touched and is reported by the console.
    const staleToolhost = await cleanupOwnedToolhost(docker, { err });
    if (staleToolhost.removed) {
      err(
        `limes-launcher: removed stale console-managed toolhost container (${shortId(staleToolhost.id)})`,
      );
    }

    const body = buildCreateBody({
      image,
      token,
      hostState,
      hostConfig,
      socketPath,
      socketGid,
      sessionImage,
      personLabel,
      toolhostImage,
      apiBase,
      apiStyle,
      hostPort: port,
      network,
      restart,
      mcpInternalToken,
      consoleName: name,
      hostBridgeUrl: bridgeStarted?.url ?? null,
      hostBridgeToken: bridgeStarted?.token ?? null,
      profile,
      user,
      groupAdd,
      stateVolume,
      configVolume,
      secretsVolume,
      socketBindSource,
      auditFile,
      selinux,
      launcherUser,
      extraEnv,
    });
    const id = await docker.createContainer(name, body);
    err(`limes-launcher: created container ${name} (${shortId(id)})`);

    try {
      await docker.startContainer(id);
    } catch (error) {
      await safeRemove(docker, id, err);
      throw error;
    }

    err(`limes-launcher: waiting for http://127.0.0.1:${port}/api/health (up to ${Math.round(timeoutMs / 1000)}s)`);
    try {
      await waitForHealthy({ docker, id, port, timeoutMs, probeHealth, sleep, now });
    } catch (error) {
      const logs = await safeLogs(docker, id, token);
      await safeRemove(docker, id, err);
      const message =
        redactSecret(error.message, token) +
        (logs ? `\n--- last container logs (token redacted) ---\n${logs}` : "");
      throw new LauncherError(message, { exitCode: error.exitCode ?? 2, cause: error });
    }

    const info = await docker.inspectContainer(id);
    if (!info || info.State?.Running !== true) {
      const logs = await safeLogs(docker, id, token);
      await safeRemove(docker, id, err);
      throw new LauncherError(
        `the console container stopped before it could be reported healthy.${logs ? `\n--- last container logs (token redacted) ---\n${logs}` : ""}`,
      );
    }

    out(`${name}: running`);
    out(`URL: http://127.0.0.1:${port}/`);
    out(`Token: ${token}`);
    out("The token is shown once and is not written to disk; paste it into the console page.");
    const url = `http://127.0.0.1:${port}/`;
    if (openBrowser && !noOpen) {
      try {
        const opened = await openBrowser(url);
        if (opened && opened.ok === false) {
          err(warningLine("could not open the browser", opened.error ?? "unknown error"));
        }
      } catch (error) {
        err(warningLine("could not open the browser", error));
      }
    }
    return { id, token, port, url };
  } catch (error) {
    // A failed console start rolls back the bridge started for this run; the
    // previous bridge (if any) was already stopped, so no bridge is left behind.
    if (bridgeStarted) {
      try {
        const result = await stopBridge({ stateFile: bridgeStarted.stateFile });
        if (result?.error) {
          err(
            warningLine(
              "could not stop the host bridge after a failed start",
              result.error,
              [token, bridgeStarted.token],
            ),
          );
        }
      } catch (stopError) {
        err(
          warningLine(
            "could not stop the host bridge after a failed start",
            stopError,
            [token, bridgeStarted.token],
          ),
        );
      }
      bridgeStarted = null;
    }
    throw redactedError(error, token, bridge ? [bridge.token] : []);
  }
}

export async function downCommand({
  docker,
  name,
  out,
  err = () => {},
  bridgeStateFile = null,
  stopBridge = defaultStopHostBridge,
}) {
  // P2: stop the host bridge recorded in the state file first, even when the
  // console container is already absent. A bridge that is already gone is not an
  // error; `down` still removes the container below.
  if (bridgeStateFile) {
    try {
      const result = await stopBridge({ stateFile: bridgeStateFile });
      if (result?.stopped) {
        out(`host bridge: stopped (pid ${result.pid})`);
      } else if (result?.error) {
        err(`limes-launcher: warning: could not stop the host bridge: ${result.error}`);
      }
    } catch (error) {
      err(warningLine("could not stop the host bridge", error));
    }
  }

  let consoleOutcome;
  try {
    const existing = await docker.inspectContainer(name);
    if (!existing) {
      out(`${name}: not running (no such container)`);
      consoleOutcome = "absent";
    } else {
      const labelProblem = ownedConsoleLabelsProblem(existing.Config?.Labels ?? {});
      if (labelProblem) {
        throw new LauncherError(
          `refusing to remove container "${name}": ${labelProblem}. Only a console container created by this launcher is removed; session containers and foreign containers are never touched.`,
        );
      }
      await removeOwnedConsole(docker, existing, name);
      out(`${name}: removed`);
      consoleOutcome = "removed";
    }
  } finally {
    // The console's managed toolhost is cleaned up best-effort even when the console
    // container was absent (or its removal failed, as on Linux). A foreign same-named
    // container is never touched and a toolhost/daemon error never changes down's result.
    const toolhost = await cleanupOwnedToolhost(docker, { err });
    if (toolhost.removed) out(`${TOOLHOST_CONTAINER_NAME_DEFAULT}: removed`);
  }
  if (consoleOutcome === "removed") {
    out("Session containers and state files were left untouched.");
  }
  return 0;
}

export async function statusCommand({
  docker,
  name,
  out,
  probeHealth = defaultProbeHealth,
}) {
  const info = await docker.inspectContainer(name);
  if (!info) {
    out(`${name}: not running (no such container)`);
    return 1;
  }
  const labelProblem = ownedConsoleLabelsProblem(info.Config?.Labels ?? {});
  if (labelProblem) {
    out(`${name}: present, but not managed by limes-launcher (${info.State?.Status ?? "unknown"})`);
    out(`Ownership: ${labelProblem}`);
    return 2;
  }

  const running = info.State?.Running === true;
  if (!running) {
    const exit = info.State?.ExitCode;
    out(
      `${name}: not running (${info.State?.Status ?? "unknown"}${exit !== undefined && exit !== 0 ? `, exit code ${exit}` : ""})`,
    );
    out(`Container: ${shortId(info.Id)}`);
    return 1;
  }

  const port = publishedHostPort(info, CONTAINER_PORT);
  out(`${name}: running`);
  out(`Container: ${shortId(info.Id)}`);
  out(`Image: ${info.Config?.Image ?? "unknown"}`);
  if (port === null) {
    out("URL: (no loopback port published)");
    return 0;
  }
  out(`URL: http://127.0.0.1:${port}/`);
  const health = await probeHealth(port, 1500);
  out(health.ok ? "Health: ok" : `Health: unreachable (${health.error})`);
  return 0;
}
