// The three commands. Pure orchestration over an injected Docker client and
// health probe so the flow can be tested without a daemon or a container.

import { randomBytes } from "node:crypto";
import { setTimeout as sleepDefault } from "node:timers/promises";
import { LauncherError } from "./errors.mjs";
import {
  buildCreateBody,
  ownedConsoleLabelsProblem,
  CONSOLE_RESTART_DEFAULT,
  publishedHostPort,
  redactSecret,
  shortId,
  CONTAINER_PORT,
  DEFAULT_NETWORK,
  NETWORK_LABELS,
} from "./docker.mjs";
import { probeHealth as defaultProbeHealth } from "./probe.mjs";

export { CONTAINER_PORT };

export function newToken() {
  // 32 random bytes -> 64 lower-case hex, the shape limes-console start uses.
  return randomBytes(32).toString("hex");
}

function redactedError(error, token) {
  const message = redactSecret(error && error.message ? error.message : String(error), token);
  return new LauncherError(message, { exitCode: error?.exitCode ?? 2, cause: error });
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
    apiBase,
    apiStyle,
    timeoutMs,
    hostState,
    hostConfig,
    socketPath,
    socketGid,
    network = DEFAULT_NETWORK,
    restart = CONSOLE_RESTART_DEFAULT,
    mcpInternalToken = newToken(),
  } = opts;
  const token = opts.token ?? newToken();
  const probeHealth = opts.probeHealth ?? defaultProbeHealth;
  const sleep = opts.sleep ?? sleepDefault;
  const now = opts.now ?? Date.now;

  try {
    const imageInfo = await docker.inspectImage(image);
    if (!imageInfo) {
      throw new LauncherError(
        `image "${image}" is not present in Kiri's image store. Build it first (for example \`just console-image\` / \`limes-console:dev\`; the no-kubectl slim image is \`just console-image-kiri\` / \`limes-console-kiri:dev\`) or pass --image; this entry never pulls images.`,
      );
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
      err(`limes-launcher: replacing existing console container ${name} (${shortId(existing.Id)})`);
      await removeOwnedConsole(docker, existing, name);
    }

    const body = buildCreateBody({
      image,
      token,
      hostState,
      hostConfig,
      socketPath,
      socketGid,
      sessionImage,
      apiBase,
      apiStyle,
      hostPort: port,
      network,
      restart,
      mcpInternalToken,
      consoleName: name,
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
    return { id, token, port, url: `http://127.0.0.1:${port}/` };
  } catch (error) {
    throw redactedError(error, token);
  }
}

export async function downCommand({ docker, name, out }) {
  const existing = await docker.inspectContainer(name);
  if (!existing) {
    out(`${name}: not running (no such container)`);
    return 0;
  }
  const labelProblem = ownedConsoleLabelsProblem(existing.Config?.Labels ?? {});
  if (labelProblem) {
    throw new LauncherError(
      `refusing to remove container "${name}": ${labelProblem}. Only a console container created by this launcher is removed; session containers and foreign containers are never touched.`,
    );
  }
  await removeOwnedConsole(docker, existing, name);
  out(`${name}: removed`);
  out("Session containers and state files were left untouched.");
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
