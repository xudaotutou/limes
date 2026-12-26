// The Docker Engine API calls the host entry needs, plus the pure builders and
// parsers that tests exercise without a daemon.
//
// The container is the ONLY thing this tool creates or removes. Its ownership is
// proved by three labels: name limes-console is not enough on its own.

import { DockerApiError, LauncherError } from "./errors.mjs";

export const CONTAINER_PORT = 18991;
// The local console image: console + UI + curl + git, no kubectl (Containerfile.console
// defaults to WITH_KUBECTL=0). kubectl is only needed by the k8s launcher backend (51.8 MiB
// installed in Alpine 3.20), so the K8s image is `limes-console-k8s:dev` (or the published
// GHCR console image) and can be selected with `--image`.
export const CONSOLE_IMAGE_DEFAULT = "limes-console:dev";
export const CONTAINER_NAME_DEFAULT = "limes-console";
export const SESSION_IMAGE_DEFAULT = "limes:dev";
// A daemon-visible state root for runtimes whose VM filesystem cannot host a
// Windows/WSL bind (macOS and Kiri 0.3.4+). SQLite WAL lives on this volume.
export const STATE_VOLUME_DEFAULT = "limes-console-state";
export const CONFIG_VOLUME_DEFAULT = "limes-console-config";
export const SECRETS_VOLUME_DEFAULT = "limes-console-secrets";
// The console manages the local toolhost container on the console network from the
// dedicated toolhost image (ADR 0035); the launcher only passes the image name through.
export const TOOLHOST_IMAGE_DEFAULT = "limes-toolhost:dev";
export const DEFAULT_PORT = 18991;
export const DEFAULT_NETWORK = "limes-console-net";
export const CONSOLE_RESTART_DEFAULT = "unless-stopped";

// Docker's HostConfig.RestartPolicy. Only the console container gets one: the
// session pair is one-shot (`restart: "no"` / `restartPolicy: Never`), because a
// restarted task would repeat side effects and must not refresh its budget.
export function parseRestartPolicy(value) {
  const text = typeof value === "string" ? value.trim() : "";
  const match = /^(no|always|unless-stopped|on-failure)(?::([1-9][0-9]*))?$/.exec(text);
  if (!match) {
    throw new LauncherError(
      `invalid restart policy ${JSON.stringify(value)}; expected no, always, unless-stopped or on-failure[:N]`,
    );
  }
  if (match[1] === "on-failure" && match[2] !== undefined) {
    const retries = Number(match[2]);
    if (!Number.isSafeInteger(retries)) {
      throw new LauncherError(`invalid restart policy ${JSON.stringify(value)}: retry count is too large`);
    }
    return { Name: "on-failure", MaximumRetryCount: retries };
  }
  return { Name: match[1] };
}

export const NETWORK_LABELS = Object.freeze({
  "limes/console-network": "limes-launcher",
});

// Do not reuse the session labels (app.kubernetes.io/name + limes/session +
// limes/managed-by=console): these three mark the console container itself.
export const CONSOLE_LABELS = Object.freeze({
  "app.kubernetes.io/name": "limes",
  "limes/console-managed-by": "limes-launcher",
  "limes/console-role": "console",
});

// The console-managed local toolhost container (ADR 0035). The console's socket launcher
// creates it as `limes-toolhost` on the console network with these exact labels; the
// Windows/Kiri entry only cleans it up best-effort and never touches a foreign container
// that merely shares the name. `limes/console-managed-by` is `limes-console` here (the
// console container itself is marked `limes-launcher`), matching console/launcher/toolhost.mbt.
export const TOOLHOST_CONTAINER_NAME_DEFAULT = "limes-toolhost";
export const TOOLHOST_LABELS = Object.freeze({
  "app.kubernetes.io/name": "limes",
  "limes/console-managed-by": "limes-console",
  "limes/console-role": "toolhost",
});

// null when every ownership label matches; otherwise a human explanation. A same-named
// container without these labels is foreign and must not be stopped or removed.
export function ownedToolhostLabelsProblem(labels) {
  if (!labels || typeof labels !== "object" || Array.isArray(labels)) {
    return "the container has no labels";
  }
  const missing = [];
  for (const [key, value] of Object.entries(TOOLHOST_LABELS)) {
    if (labels[key] !== value) missing.push(`${key}=${value}`);
  }
  if (missing.length === 0) return null;
  return `it does not carry the console toolhost labels (${missing.join(", ")})`;
}

export function shortId(id) {
  return String(id ?? "").replace(/^sha256:/, "").slice(0, 12);
}

export function buildConsoleEnv({
  token,
  hostHome,
  sessionImage,
  personLabel = null,
  toolhostImage = TOOLHOST_IMAGE_DEFAULT,
  apiBase = null,
  apiStyle = null,
  network = DEFAULT_NETWORK,
  mcpInternalToken = null,
  consoleName = CONTAINER_NAME_DEFAULT,
  hostBridgeUrl = null,
  hostBridgeToken = null,
  profile = "kiri",
  auditFile = "/state/audit/usage.jsonl",
  selinux = "off",
  launcherUser = null,
  extraEnv = [],
}) {
  if ((hostBridgeUrl && !hostBridgeToken) || (!hostBridgeUrl && hostBridgeToken)) {
    throw new LauncherError("host bridge URL and token must be provided together");
  }
  if (personLabel !== null && (typeof personLabel !== "string" || personLabel.trim().length === 0)) {
    throw new LauncherError("person label must be a non-empty string when provided");
  }
  if (typeof toolhostImage !== "string" || toolhostImage.trim().length === 0) {
    throw new LauncherError("toolhost image must be a non-empty string");
  }
  const env = [
    "LIMES_HOME=/state",
    "LIMES_UI_DIST=/ui",
    "LIMES_CONSOLE_LISTEN=0.0.0.0:18991",
    "LIMES_CONSOLE_TOKEN=" + token,
    // The socket launcher (Docker Engine API over the bind-mounted socket). Windows/Kiri
    // uses the Kiri runtime profile; the macOS Docker/OrbStack/Colima entry uses `docker`.
    "LIMES_LAUNCHER=socket",
    "LIMES_LAUNCHER_PROFILE=" + profile,
    "LIMES_LAUNCHER_SOCKET=/var/run/docker.sock",
    "LIMES_LAUNCHER_HOST_HOME=" + hostHome,
    // Provider credentials are leased from the console (ADR 0035): the gateway starts
    // without a key and the console owns the provider registry and secret store.
    "LIMES_LAUNCHER_PROVIDER_LEASE=1",
    "LIMES_CONSOLE_CONFIG_DIR=/config",
    "LIMES_CONSOLE_SECRETS_DIR=/config/secrets",
    // The console manages the local toolhost container from this image (default dev tag).
    "LIMES_TOOLHOST_IMAGE=" + toolhostImage,
    "LIMES_LAUNCHER_IMAGE=" + sessionImage,
    "LIMES_LAUNCHER_NETWORK=" + network,
    "LIMES_LAUNCHER_MCP_INTERNAL_URL=http://" + consoleName + ":18991",
    // Explicit on both host entries (Linux start fixes the same path under /state).
    "LIMES_AUDIT_FILE=" + auditFile,
    // Kiri and the macOS Docker entry have no SELinux; Linux `start` resolves on/off.
    "LIMES_LAUNCHER_SELINUX=" + selinux,
  ];
  if (mcpInternalToken) env.push("LIMES_MCP_INTERNAL_TOKEN=" + mcpInternalToken);
  // The single person label; omitted lets the console use its own `person` default.
  if (personLabel) env.push("LIMES_PERSON_LABEL=" + personLabel);
  if (apiBase) env.push("LIMES_LAUNCHER_API_BASE=" + apiBase);
  if (apiStyle) env.push("LIMES_LAUNCHER_API_STYLE=" + apiStyle);
  if (launcherUser) env.push("LIMES_LAUNCHER_USER=" + launcherUser);
  for (const entry of extraEnv) {
    if (typeof entry !== "string" || !entry.includes("=")) {
      throw new LauncherError(`invalid forwarded environment entry ${JSON.stringify(entry)}`);
    }
    env.push(entry);
  }
  // P2 local host bridge: both are present only when the bridge started; the console
  // reads them at startup and exposes them solely through authenticated GET /api/host.
  if (hostBridgeUrl && hostBridgeToken) {
    env.push("LIMES_HOST_BRIDGE_URL=" + hostBridgeUrl);
    env.push("LIMES_HOST_BRIDGE_TOKEN=" + hostBridgeToken);
  }
  return env;
}

export function buildCreateBody({
  image,
  token,
  hostState,
  hostConfig,
  socketPath,
  socketGid = null,
  socketBindSource = null,
  sessionImage,
  personLabel = null,
  toolhostImage = TOOLHOST_IMAGE_DEFAULT,
  apiBase = null,
  apiStyle = null,
  hostPort = DEFAULT_PORT,
  containerPort = CONTAINER_PORT,
  network = DEFAULT_NETWORK,
  mcpInternalToken = null,
  consoleName = CONTAINER_NAME_DEFAULT,
  restart = CONSOLE_RESTART_DEFAULT,
  hostBridgeUrl = null,
  hostBridgeToken = null,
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
}) {
  if (socketGid !== null && (!Number.isInteger(socketGid) || socketGid < 0)) {
    throw new LauncherError(`invalid Docker socket group id: ${socketGid}`);
  }
  if (user !== null && (typeof user !== "string" || !/^\d+:\d+$/.test(user))) {
    throw new LauncherError(`invalid container user ${JSON.stringify(user)}; expected uid:gid`);
  }
  if (profile !== "kiri" && profile !== "docker" && profile !== "podman") {
    throw new LauncherError(`invalid launcher profile ${JSON.stringify(profile)}`);
  }
  if (stateVolume !== null && (typeof stateVolume !== "string" || stateVolume.trim() === "")) {
    throw new LauncherError("state volume must be a non-empty volume name");
  }
  if (configVolume !== null && (typeof configVolume !== "string" || configVolume.trim() === "")) {
    throw new LauncherError("config volume must be a non-empty volume name");
  }
  if (secretsVolume !== null && (typeof secretsVolume !== "string" || secretsVolume.trim() === "")) {
    throw new LauncherError("secrets volume must be a non-empty volume name");
  }
  if ((configVolume === null) !== (secretsVolume === null)) {
    throw new LauncherError("config and secrets volumes must be provided together");
  }
  const portKey = `${containerPort}/tcp`;
  const effectiveSocketGid = socketGid ?? 0;
  const configBinds =
    configVolume !== null
      ? [`${configVolume}:/config:ro`, `${secretsVolume}:/config/secrets:rw`]
      : [`${hostConfig}:/config:ro`, `${hostConfig}/secrets:/config/secrets:rw`];
  const binds = [
    stateVolume !== null ? `${stateVolume}:/state:rw` : `${hostState}:/state:rw`,
    // The config dir holds git.token and the console-owned secret store: read-only at
    // /config, with the nested `<config>/secrets` mounted read-write so only the secret
    // store is writable by the console. It never enters session containers. On a
    // Kiri 0.3.4 layout the config (and secrets) are named volumes instead, because
    // a WSL ext4 bind is not daemon-visible.
    ...configBinds,
    `${socketBindSource ?? socketPath}:/var/run/docker.sock:ro`,
  ];
  const body = {
    Image: image,
    Env: buildConsoleEnv({
      token,
      hostHome: hostState,
      sessionImage,
      personLabel,
      toolhostImage,
      apiBase,
      apiStyle,
      network,
      mcpInternalToken,
      consoleName,
      hostBridgeUrl,
      hostBridgeToken,
      profile,
      auditFile,
      selinux,
      launcherUser,
      extraEnv,
    }),
    Labels: { ...CONSOLE_LABELS },
    NetworkingConfig: {
      EndpointsConfig: {
        [network]: { Aliases: [consoleName] },
      },
    },
    ExposedPorts: { [portKey]: {} },
    HostConfig: {
      NetworkMode: network,
      Binds: binds,
      // Kiri creates the container from the image's USER 1000; the socket is
      // root:<gid> 0660 on the WSL filesystem, but Kiri's bind mount inside the
      // container reports root:root 0660. Include both the host socket gid and
      // root's group so the non-root console can open the socket. GroupAdd was
      // verified to take effect; root group membership does not change the UID.
      // The macOS entry runs as root (user 0:0) and passes groupAdd ["0"] explicitly.
      GroupAdd:
        groupAdd !== null
          ? [...new Set(groupAdd.map(String))]
          : [...new Set([String(effectiveSocketGid), "0"])],
      // If the console process dies, the runtime restarts it (`unless-stopped`:
      // an explicit stop or `down` does not restart it). This is the one
      // long-running service in the Kiri stack; sessions stay one-shot.
      RestartPolicy: parseRestartPolicy(restart),
      PortBindings: {
        [portKey]: [{ HostIp: "127.0.0.1", HostPort: String(hostPort) }],
      },
    },
  };
  if (user !== null) body.User = user;
  return body;
}

// null when the labels are exactly ours; otherwise a human explanation.
export function ownedConsoleLabelsProblem(labels) {
  if (!labels || typeof labels !== "object" || Array.isArray(labels)) {
    return "the container has no labels";
  }
  const missing = [];
  for (const [key, value] of Object.entries(CONSOLE_LABELS)) {
    if (labels[key] !== value) missing.push(`${key}=${value}`);
  }
  if (missing.length === 0) return null;
  return `it does not carry this launcher's labels (${missing.join(", ")})`;
}

export function publishedHostPort(info, containerPort = CONTAINER_PORT) {
  const key = `${containerPort}/tcp`;
  const outputs = [
    info?.NetworkSettings?.Ports?.[key],
    info?.HostConfig?.PortBindings?.[key],
  ];
  for (const bindings of outputs) {
    if (!Array.isArray(bindings)) continue;
    const loopback = bindings.find(
      (b) => b && b.HostPort && (b.HostIp === "127.0.0.1" || !b.HostIp),
    );
    const chosen = loopback ?? bindings.find((b) => b && b.HostPort);
    if (chosen) {
      const port = Number(chosen.HostPort);
      if (Number.isInteger(port) && port > 0) return port;
    }
  }
  return null;
}

export function redactSecret(text, secret) {
  const value = String(text ?? "");
  if (!secret) return value;
  return value.split(secret).join("[redacted]");
}

// Docker's non-TTY log stream is framed: [stream,0,0,0,size(4 BE)] + payload.
// Tolerate a plain/empty stream instead of throwing.
export function demuxDockerLogs(buffer) {
  if (!buffer || buffer.length === 0) return "";
  const chunks = [];
  let offset = 0;
  let framed = true;
  while (offset < buffer.length) {
    if (offset + 8 > buffer.length) {
      framed = false;
      break;
    }
    const stream = buffer[offset];
    const size = buffer.readUInt32BE(offset + 4);
    if (
      stream > 2 ||
      buffer[offset + 1] !== 0 ||
      buffer[offset + 2] !== 0 ||
      buffer[offset + 3] !== 0 ||
      size > buffer.length - offset - 8
    ) {
      framed = false;
      break;
    }
    chunks.push(buffer.subarray(offset + 8, offset + 8 + size));
    offset += 8 + size;
  }
  if (framed && offset === buffer.length) return Buffer.concat(chunks).toString("utf8");
  return buffer.toString("utf8");
}

export class DockerClient {
  constructor(transport) {
    this.transport = transport;
  }

  async request(method, path, { body, timeoutMs } = {}) {
    const serialized = body === undefined ? undefined : JSON.stringify(body);
    return this.transport.request({ method, path, body: serialized, timeoutMs });
  }

  parseJson(response, action) {
    try {
      return JSON.parse(response.body.toString("utf8"));
    } catch {
      throw new LauncherError(
        `unexpected non-JSON response from the Kiri Docker API while trying to ${action} (HTTP ${response.status}).`,
      );
    }
  }

  fail(action, response) {
    throw new DockerApiError(action, response.status, response.body?.toString("utf8") ?? "");
  }

  async inspectImage(image) {
    const response = await this.request("GET", `/images/${encodeURIComponent(image)}/json`);
    if (response.status === 404) return null;
    if (response.status !== 200) this.fail(`inspect image "${image}"`, response);
    return this.parseJson(response, `inspect image "${image}"`);
  }

  async inspectContainer(nameOrId) {
    const response = await this.request("GET", `/containers/${encodeURIComponent(nameOrId)}/json`);
    if (response.status === 404) return null;
    if (response.status !== 200) this.fail(`inspect container "${nameOrId}"`, response);
    return this.parseJson(response, `inspect container "${nameOrId}"`);
  }

  async inspectVolume(name) {
    const response = await this.request("GET", `/volumes/${encodeURIComponent(name)}`);
    if (response.status === 404) return null;
    if (response.status !== 200) this.fail(`inspect volume "${name}"`, response);
    return this.parseJson(response, `inspect volume "${name}"`);
  }

  async createVolume(name) {
    const response = await this.request("POST", "/volumes/create", {
      body: { Name: name, Labels: { ...NETWORK_LABELS } },
    });
    if (response.status !== 201 && response.status !== 409) {
      this.fail(`create volume "${name}"`, response);
    }
    return this.parseJson(response, `create volume "${name}"`);
  }

  async inspectNetwork(name) {
    const response = await this.request("GET", `/networks/${encodeURIComponent(name)}`);
    if (response.status === 404) return null;
    if (response.status !== 200) this.fail(`inspect network "${name}"`, response);
    return this.parseJson(response, `inspect network "${name}"`);
  }

  async createNetwork(name) {
    const response = await this.request("POST", "/networks/create", {
      body: { Name: name, CheckDuplicate: true, Labels: { ...NETWORK_LABELS } },
    });
    if (response.status !== 201 && response.status !== 409) {
      this.fail(`create network "${name}"`, response);
    }
    return this.parseJson(response, `create network "${name}"`);
  }

  async createContainer(name, body) {
    const response = await this.request(
      "POST",
      `/containers/create?name=${encodeURIComponent(name)}`,
      { body },
    );
    if (response.status !== 201) this.fail(`create container "${name}"`, response);
    const parsed = this.parseJson(response, `create container "${name}"`);
    if (!parsed || typeof parsed.Id !== "string" || parsed.Id.length === 0) {
      throw new LauncherError("the Kiri Docker API created a container but returned no Id.");
    }
    return parsed.Id;
  }

  async startContainer(id) {
    const response = await this.request("POST", `/containers/${encodeURIComponent(id)}/start`);
    if (response.status !== 204 && response.status !== 304) {
      this.fail(`start container ${shortId(id)}`, response);
    }
  }

  async stopContainer(id, timeoutSeconds = 10) {
    const response = await this.request(
      "POST",
      `/containers/${encodeURIComponent(id)}/stop?t=${timeoutSeconds}`,
    );
    if (response.status !== 204 && response.status !== 304) {
      this.fail(`stop container ${shortId(id)}`, response);
    }
  }

  async removeContainer(id, { force = false } = {}) {
    const response = await this.request(
      "DELETE",
      `/containers/${encodeURIComponent(id)}?force=${force ? 1 : 0}`,
    );
    if (response.status !== 204 && response.status !== 200 && response.status !== 404) {
      this.fail(`remove container ${shortId(id)}`, response);
    }
  }

  async logs(id, { tail = 80 } = {}) {
    const response = await this.request(
      "GET",
      `/containers/${encodeURIComponent(id)}/logs?stdout=1&stderr=1&tail=${tail}`,
    );
    if (response.status === 404) return null;
    if (response.status !== 200) this.fail(`read logs of container ${shortId(id)}`, response);
    return demuxDockerLogs(response.body);
  }
}
