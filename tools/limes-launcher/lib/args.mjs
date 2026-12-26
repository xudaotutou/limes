// Command line parsing, environment fallbacks and the help text.

import path from "node:path";
import { parseArgs } from "node:util";
import { UsageError } from "./errors.mjs";
import { parseOriginList } from "./bridge.mjs";
import {
  CONSOLE_IMAGE_DEFAULT,
  CONSOLE_RESTART_DEFAULT,
  CONTAINER_NAME_DEFAULT,
  DEFAULT_PORT,
  SESSION_IMAGE_DEFAULT,
  TOOLHOST_IMAGE_DEFAULT,
  parseRestartPolicy,
} from "./docker.mjs";

export const COMMANDS = ["up", "down", "status", "bridge"];

// Console settings forwarded from the host environment to the console container, matching
// Linux `limes-console start` (console/src/bootstrap.mbt). Omitted when unset so the console
// keeps its own defaults; values are validated by the console at startup.
export const FORWARDED_ENV_VARS = [
  "LIMES_MAX_SESSIONS_PER_OWNER",
  "LIMES_MAX_SPEND_USD_PER_OWNER",
  "LIMES_RETENTION_DAYS",
  "LIMES_MAX_UPLOAD_BYTES",
  "LIMES_MAX_SESSION_SOURCE_BYTES",
  "LIMES_MAX_SOURCES",
  "LIMES_MAX_ARTIFACT_BYTES",
  "LIMES_MAX_ARTIFACTS",
  "LIMES_UPLOAD_TTL_SECONDS",
  "LIMES_MAX_PREVIEW_BYTES",
  "LIMES_MAX_TREE_ENTRIES",
  "LIMES_MAX_TREE_DEPTH",
  "LIMES_TOOLHOST_URL",
  "LIMES_TOOL_AUTO_GLOBAL",
  "LIMES_TOOL_PROPOSALS",
];

export const DARWIN_STATE_VOLUME_DEFAULT = "limes-console-state";
export const DARWIN_DAEMON_SOCKET_DEFAULT = "/var/run/docker.sock";

const USAGE_LINES = [
  "limes-launcher: run the Limes console on Windows (Kiri/WSL) or macOS (Docker Desktop,",
  "",
  "Usage:",
  "  node tools/limes-launcher/limes-launcher.mjs up [options]",
  "  node tools/limes-launcher/limes-launcher.mjs down [options]",
  "  node tools/limes-launcher/limes-launcher.mjs status [options]",
  "  node tools/limes-launcher/limes-launcher.mjs bridge --state-file FILE --allow-origin LIST [--picker CMD]",
  "  node tools/limes-launcher/limes-launcher.mjs --help",
  "",
  "Commands:",
  "  up      replace our console container with a fresh one, wait for /api/health,",
  "          then print its URL and a one-time token (a fresh token every time);",
  "          also starts the detached loopback host bridge for local folders and",
  "          removes a stale console-managed limes-toolhost container first",
  "  down    stop the host bridge, remove only the console container this launcher owns,",
  "          and best-effort remove a console-managed limes-toolhost container (a foreign",
  "          container is never touched); session containers and other state stay untouched",
  "  status  print whether the console container is running",
  "  bridge  internal: run the loopback host bridge that 'up' starts detached for local",
  "          folder snapshot/save; the token comes from LIMES_HOST_BRIDGE_TOKEN, never argv",
  "",
  "Options:",
  "  --image IMAGE          console image (default: " + CONSOLE_IMAGE_DEFAULT + "; env LIMES_CONSOLE_IMAGE);",
  "                         local default is the slim image (no kubectl); K8s uses limes-console-k8s:dev",
  "  --name NAME            console container name (default: " + CONTAINER_NAME_DEFAULT + "; env LIMES_CONSOLE_NAME)",
  "  --port PORT            loopback host port to publish (default: " + DEFAULT_PORT + "; env LIMES_CONSOLE_PORT)",
  "  --state-dir DIR        host state directory -> /state on Windows/Kiri (default: <WSL home>/.limes;",
  "                         env LIMES_HOME). On macOS this is the host bridge-state dir only (the console",
  "                         state lives in --state-volume).",
  "  --config-dir DIR       config directory (git.token, console-owned secrets) -> /config",
  "                         read-only, with <config>/secrets mounted read-write at",
  "                         /config/secrets (default: %APPDATA%\\limes; env LIMES_CONSOLE_CONFIG_DIR)",
  "  --session-image IMAGE  image for sessions the console launches (default: " + SESSION_IMAGE_DEFAULT + ";",
  "                         env LIMES_LAUNCHER_IMAGE)",
  "  --api-base URL         provider API base for launched sessions (env LIMES_LAUNCHER_API_BASE);",
  "                         include the /v1 suffix, e.g. http://host.docker.internal:3425/v1",
  "  --api-style STYLE      provider wire style: openai, anthropic or auto",
  "                         (env LIMES_LAUNCHER_API_STYLE; gateway default if omitted)",
  "  --wsl-distro NAME      (Windows) WSL distro whose Kiri socket to use (default: auto-detect;",
  "                         env LIMES_LAUNCHER_WSL_DISTRO)",
  "  --socket PATH          (Windows) Docker socket path inside WSL; (macOS) Docker Engine host Unix",
  "                         socket (default: auto-detect docker/OrbStack/Colima; env LIMES_CONSOLE_SOCKET)",
  "  --state-volume NAME    (macOS) named Docker volume mounted at /state; keeps SQLite WAL on the",
  "                         VM filesystem (default: limes-console-state; env LIMES_CONSOLE_STATE_VOLUME)",
  "  --daemon-socket PATH   (macOS) socket path inside the engine VM that the console container",
  "                         binds at /var/run/docker.sock (default: /var/run/docker.sock;",
  "                         env LIMES_CONSOLE_DAEMON_SOCKET)",
  "  --no-open              (macOS) do not open the browser after 'up' (env LIMES_NO_BROWSER=1)",
  "  --timeout SECONDS      how long 'up' waits for /api/health (default: 30; env LIMES_CONSOLE_TIMEOUT)",
  "  --restart POLICY       restart policy for the console container: no, always, unless-stopped or",
  "                         on-failure[:N] (default: " + CONSOLE_RESTART_DEFAULT + "; env LIMES_CONSOLE_RESTART)",
  "  --state-file FILE      (bridge) write {pid,url,origins,started_at} here (0600); removed on clean SIGTERM",
  "  --allow-origin LIST    (bridge) comma-separated browser origins allowed to call the bridge",
  "                         (default: http://127.0.0.1:<port> and http://localhost:<port>)",
  "  --picker CMD           (bridge) host-owned folder picker command for tests/headless",
  "                         (env LIMES_HOST_BRIDGE_PICKER; default: PowerShell folder dialog on",
  "                         Windows, osascript on macOS, zenity/kdialog on Linux)",
  "  -h, --help             show this help",
  "",
  "Windows paths may be absolute Windows paths (C:\\..., E:\\...), paths in the selected WSL",
  "distro (/home/you/...), or \\\\wsl.localhost\\<distro>\\... paths. Legacy Kiri maps a WSL path",
  "to /mnt/wsl/kiri/roots/<distro>/... for bind mounts; Kiri 0.3.4 serves /run/kiri/docker.sock",
  "and binds WSL paths directly. On macOS use host absolute paths (/Users/you/...); --state-dir",
  "is only the host bridge-state directory.",
  "",
  "Environment inside the console container (set by 'up'):",
  "  LIMES_CONSOLE_TOKEN, LIMES_CONSOLE_LISTEN, LIMES_HOME=/state, LIMES_UI_DIST=/ui,",
  "  LIMES_LAUNCHER=socket, LIMES_LAUNCHER_PROFILE=kiri,",
  "  LIMES_LAUNCHER_SOCKET=/var/run/docker.sock,",
  "  LIMES_LAUNCHER_HOST_HOME=<daemon-visible state dir>,",
  "  LIMES_LAUNCHER_PROVIDER_LEASE=1, LIMES_CONSOLE_CONFIG_DIR=/config,",
  "  LIMES_CONSOLE_SECRETS_DIR=/config/secrets,",
  "  LIMES_TOOLHOST_IMAGE=<toolhost image, default " + TOOLHOST_IMAGE_DEFAULT + "; env LIMES_TOOLHOST_IMAGE>,",
  "  LIMES_LAUNCHER_IMAGE=<session image>.",
  "  Optional: LIMES_PERSON_LABEL (env; the console defaults to person),",
  "  LIMES_LAUNCHER_API_BASE, LIMES_LAUNCHER_API_STYLE, LIMES_LAUNCHER_USER (validated uid:gid),",
  "  LIMES_AUDIT_FILE=/state/audit/usage.jsonl, LIMES_LAUNCHER_SELINUX=off, and the forwarded",
  "  quota/retention/file-limit/toolhost knobs: LIMES_MAX_SESSIONS_PER_OWNER,",
  "  LIMES_MAX_SPEND_USD_PER_OWNER, LIMES_RETENTION_DAYS, LIMES_MAX_UPLOAD_BYTES,",
  "  LIMES_MAX_SESSION_SOURCE_BYTES, LIMES_MAX_SOURCES, LIMES_MAX_ARTIFACT_BYTES,",
  "  LIMES_MAX_ARTIFACTS, LIMES_UPLOAD_TTL_SECONDS, LIMES_MAX_PREVIEW_BYTES,",
  "  LIMES_MAX_TREE_ENTRIES, LIMES_MAX_TREE_DEPTH, LIMES_TOOLHOST_URL, LIMES_TOOL_AUTO_GLOBAL,",
  "  LIMES_TOOL_PROPOSALS.",
  "  When the host bridge starts: LIMES_HOST_BRIDGE_URL, LIMES_HOST_BRIDGE_TOKEN (fresh per 'up',",
  "  never printed; both unset when the bridge could not start, so GET /api/host reports null).",
  "  Host-side bridge environment forwarded: LIMES_HOST_BRIDGE_PICKER,",
  "  LIMES_HOST_BRIDGE_MAX_FILES, LIMES_HOST_BRIDGE_MAX_BYTES, LIMES_HOST_BRIDGE_MAX_FILE_BYTES.",
  "",
  "Exit codes:",
  "  up: 0 running and healthy; 2 error (a failed start is rolled back)",
  "  down: 0 removed or already absent; 2 error (including a foreign container with that name)",
  "  status: 0 running; 1 not running/absent; 2 error or a same-named foreign container",
].join("\n");

export const USAGE = USAGE_LINES;

function nonEmpty(value) {
  if (typeof value !== "string") return null;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : null;
}

function defaultDirs({ env, homedir, platform }) {
  const win = platform === "win32";
  const join = win ? path.win32.join : path.posix.join;
  const state = join(homedir, ".limes");
  let config;
  if (win) {
    config = nonEmpty(env.APPDATA)
      ? join(env.APPDATA, "limes")
      : join(homedir, ".config", "limes");
  } else {
    const xdg = nonEmpty(env.XDG_CONFIG_HOME) ?? join(homedir, ".config");
    config = join(xdg, "limes");
  }
  return { state, config };
}

function mustNonEmpty(value, flag) {
  const trimmed = String(value).trim();
  if (trimmed.length === 0) throw new UsageError(`--${flag} must not be empty.`);
  return trimmed;
}

function parseInteger(value, name, { min, max }) {
  if (!/^\d+$/.test(value)) {
    throw new UsageError(`--${name} must be an integer between ${min} and ${max}, got ${JSON.stringify(value)}.`);
  }
  const parsed = Number(value);
  if (!Number.isSafeInteger(parsed) || parsed < min || parsed > max) {
    throw new UsageError(`--${name} must be an integer between ${min} and ${max}, got ${JSON.stringify(value)}.`);
  }
  return parsed;
}

function parsePositiveSeconds(value) {
  const parsed = Number(value);
  if (!Number.isFinite(parsed) || parsed <= 0) {
    throw new UsageError(`--timeout must be a positive number of seconds, got ${JSON.stringify(value)}.`);
  }
  return parsed;
}

export function parseCli(argv, { env = {}, homedir, platform = process.platform } = {}) {
  const directoryDefaults = defaultDirs({
    env,
    homedir: homedir ?? process.env.USERPROFILE ?? "C:\\Users\\unknown",
    platform,
  });
  let parsed;
  try {
    parsed = parseArgs({
      args: argv,
      allowPositionals: true,
      strict: true,
      options: {
        image: { type: "string" },
        name: { type: "string" },
        port: { type: "string" },
        "state-dir": { type: "string" },
        "config-dir": { type: "string" },
        "session-image": { type: "string" },
        "api-base": { type: "string" },
        "api-style": { type: "string" },
        "wsl-distro": { type: "string" },
        socket: { type: "string" },
        "state-volume": { type: "string" },
        "daemon-socket": { type: "string" },
        "no-open": { type: "boolean" },
        timeout: { type: "string" },
        restart: { type: "string" },
        "state-file": { type: "string" },
        "allow-origin": { type: "string", multiple: true },
        picker: { type: "string" },
        help: { type: "boolean", short: "h" },
      },
    });
  } catch (error) {
    throw new UsageError(error && error.message ? error.message : String(error));
  }
  if (parsed.values.help) return { help: true, command: parsed.positionals[0] ?? null, options: null };

  const command = parsed.positionals[0];
  if (command === undefined) {
    throw new UsageError("missing command (expected: up, down, status or bridge). Run with --help for usage.");
  }
  if (parsed.positionals.length > 1) {
    throw new UsageError(`unexpected argument ${JSON.stringify(parsed.positionals[1])}; one command only (up, down, status or bridge).`);
  }
  if (!COMMANDS.includes(command)) {
    throw new UsageError(`unknown command ${JSON.stringify(command)}; expected up, down, status or bridge.`);
  }

  const values = parsed.values;

  // The bridge subcommand is the detached child `up` starts; it has its own small
  // option set and deliberately reads no up/down/status environment.
  if (command === "bridge") {
    const stateFile =
      values["state-file"] !== undefined ? mustNonEmpty(values["state-file"], "state-file") : null;
    let allowOrigins = [];
    if (values["allow-origin"] !== undefined) {
      try {
        allowOrigins = parseOriginList(values["allow-origin"]);
      } catch (error) {
        throw new UsageError(`--allow-origin: ${error.message}.`);
      }
      if (allowOrigins.length === 0) {
        throw new UsageError("--allow-origin must be a comma-separated list of http(s) origins.");
      }
    }
    const picker = values.picker !== undefined ? mustNonEmpty(values.picker, "picker") : null;
    return { help: false, command: "bridge", options: { stateFile, allowOrigins, picker } };
  }

  if (
    values["state-file"] !== undefined ||
    values["allow-origin"] !== undefined ||
    values.picker !== undefined
  ) {
    throw new UsageError(
      "--state-file, --allow-origin and --picker are only valid with the bridge command.",
    );
  }
  const name =
    values.name !== undefined
      ? mustNonEmpty(values.name, "name")
      : (nonEmpty(env.LIMES_CONSOLE_NAME) ?? CONTAINER_NAME_DEFAULT);
  if (!/^[A-Za-z0-9][A-Za-z0-9_.-]*$/.test(name)) {
    throw new UsageError(
      `--name must be a Docker container name (letters, digits, '_', '.', '-'; starting with a letter or digit), got ${JSON.stringify(name)}.`,
    );
  }
  const portRaw =
    values.port !== undefined
      ? values.port
      : (nonEmpty(env.LIMES_CONSOLE_PORT) ?? String(DEFAULT_PORT));
  const port = parseInteger(portRaw, "port", { min: 1, max: 65535 });
  const timeoutRaw =
    values.timeout !== undefined
      ? values.timeout
      : (nonEmpty(env.LIMES_CONSOLE_TIMEOUT) ?? "30");
  const timeoutSeconds = parsePositiveSeconds(timeoutRaw);
  const image =
    values.image !== undefined
      ? mustNonEmpty(values.image, "image")
      : (nonEmpty(env.LIMES_CONSOLE_IMAGE) ?? CONSOLE_IMAGE_DEFAULT);
  const sessionImage =
    values["session-image"] !== undefined
      ? mustNonEmpty(values["session-image"], "session-image")
      : (nonEmpty(env.LIMES_LAUNCHER_IMAGE) ?? SESSION_IMAGE_DEFAULT);
  // The console's single-person label is optional: absent leaves the console's own
  // `person` default. The toolhost image the console starts is passed through so a host
  // override (e.g. a published image) works the same way as on the Linux entry.
  const personLabel = nonEmpty(env.LIMES_PERSON_LABEL);
  const toolhostImage = nonEmpty(env.LIMES_TOOLHOST_IMAGE) ?? TOOLHOST_IMAGE_DEFAULT;
  const apiBase =
    values["api-base"] !== undefined
      ? mustNonEmpty(values["api-base"], "api-base")
      : (nonEmpty(env.LIMES_LAUNCHER_API_BASE) ?? null);
  if (apiBase !== null && !/^https?:\/\//i.test(apiBase)) {
    throw new UsageError(`--api-base must be an http:// or https:// URL (include /v1), got ${JSON.stringify(apiBase)}.`);
  }
  const apiStyle =
    values["api-style"] !== undefined
      ? mustNonEmpty(values["api-style"], "api-style")
      : (nonEmpty(env.LIMES_LAUNCHER_API_STYLE) ?? null);
  if (apiStyle !== null && !["openai", "anthropic", "auto"].includes(apiStyle)) {
    throw new UsageError(`--api-style must be one of openai, anthropic, auto, got ${JSON.stringify(apiStyle)}.`);
  }
  // On Windows the default state dir is resolved after WSL/Kiri is known (`<WSL home>/.limes`,
  // an ext4 path); a Windows-drive default would put SQLite WAL on DrvFs. On macOS it is
  // only the host bridge-state directory; the console state is a Docker volume.
  const stateDir =
    values["state-dir"] !== undefined
      ? mustNonEmpty(values["state-dir"], "state-dir")
      : (nonEmpty(env.LIMES_HOME) ??
        (platform === "win32" ? null : directoryDefaults.state));
  const configDir =
    values["config-dir"] !== undefined
      ? mustNonEmpty(values["config-dir"], "config-dir")
      : (nonEmpty(env.LIMES_CONSOLE_CONFIG_DIR) ?? directoryDefaults.config);
  const wslDistro =
    values["wsl-distro"] !== undefined
      ? mustNonEmpty(values["wsl-distro"], "wsl-distro")
      : (nonEmpty(env.LIMES_LAUNCHER_WSL_DISTRO) ?? null);
  const socket =
    values.socket !== undefined
      ? mustNonEmpty(values.socket, "socket")
      : (nonEmpty(env.LIMES_CONSOLE_SOCKET) ?? null);
  const restart =
    values.restart !== undefined
      ? mustNonEmpty(values.restart, "restart")
      : (nonEmpty(env.LIMES_CONSOLE_RESTART) ?? CONSOLE_RESTART_DEFAULT);
  const stateVolume =
    values["state-volume"] !== undefined
      ? mustNonEmpty(values["state-volume"], "state-volume")
      : (nonEmpty(env.LIMES_CONSOLE_STATE_VOLUME) ?? DARWIN_STATE_VOLUME_DEFAULT);
  if (!/^[A-Za-z0-9][A-Za-z0-9_.-]*$/.test(stateVolume)) {
    throw new UsageError(
      `--state-volume must be a Docker volume name (letters, digits, '_', '.', '-'; starting with a letter or digit), got ${JSON.stringify(stateVolume)}.`,
    );
  }
  const daemonSocket =
    values["daemon-socket"] !== undefined
      ? mustNonEmpty(values["daemon-socket"], "daemon-socket")
      : (nonEmpty(env.LIMES_CONSOLE_DAEMON_SOCKET) ?? DARWIN_DAEMON_SOCKET_DEFAULT);
  if (!daemonSocket.startsWith("/")) {
    throw new UsageError(`--daemon-socket must be an absolute path, got ${JSON.stringify(daemonSocket)}.`);
  }
  const noOpen =
    values["no-open"] === true ||
    /^(1|true|yes|on)$/i.test(nonEmpty(env.LIMES_NO_BROWSER) ?? "");
  const launcherUser = nonEmpty(env.LIMES_LAUNCHER_USER);
  if (launcherUser !== null && !/^\d+:\d+$/.test(launcherUser)) {
    throw new UsageError(
      `LIMES_LAUNCHER_USER must be uid:gid (for example 1000:1000 or 0:0), got ${JSON.stringify(launcherUser)}.`,
    );
  }
  const forwardedEnv = [];
  for (const name of FORWARDED_ENV_VARS) {
    const value = nonEmpty(env[name]);
    if (value !== null) forwardedEnv.push(name + "=" + value);
  }
  if (platform !== "darwin") {
    if (values["state-volume"] !== undefined) {
      throw new UsageError("--state-volume is only valid on macOS (darwin).");
    }
    if (values["daemon-socket"] !== undefined) {
      throw new UsageError("--daemon-socket is only valid on macOS (darwin).");
    }
    if (values["no-open"] === true) {
      throw new UsageError("--no-open is only valid on macOS (darwin).");
    }
  }
  if (platform !== "win32" && wslDistro !== null) {
    throw new UsageError("--wsl-distro is only valid on Windows (Kiri/WSL).");
  }
  try {
    parseRestartPolicy(restart);
  } catch {
    throw new UsageError(
      `--restart must be no, always, unless-stopped or on-failure[:N] (N a positive integer), got ${JSON.stringify(restart)}.`,
    );
  }

  return {
    help: false,
    command,
    options: {
      name,
      port,
      timeoutSeconds,
      timeoutMs: Math.round(timeoutSeconds * 1000),
      restart,
      image,
      sessionImage,
      personLabel,
      toolhostImage,
      apiBase,
      apiStyle,
      stateDir,
      configDir,
      wslDistro,
      socket,
      stateVolume,
      daemonSocket,
      noOpen,
      launcherUser,
      forwardedEnv,
    },
  };
}
