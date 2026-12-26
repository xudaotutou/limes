import test from "node:test";
import assert from "node:assert/strict";
import { parseCli, USAGE } from "../lib/args.mjs";
import { UsageError } from "../lib/errors.mjs";

const winDeps = { env: {}, homedir: "C:\\Users\\tester", platform: "win32" };

test("parseCli: up defaults on Windows", () => {
  const result = parseCli(["up"], winDeps);
  assert.equal(result.help, false);
  assert.equal(result.command, "up");
  assert.deepEqual(result.options, {
    name: "limes-console",
    port: 18991,
    timeoutSeconds: 30,
    timeoutMs: 30000,
    restart: "unless-stopped",
    image: "limes-console:dev",
    sessionImage: "limes:dev",
    personLabel: null,
    toolhostImage: "limes-toolhost:dev",
    apiBase: null,
    apiStyle: null,
    stateDir: null,
    configDir: "C:\\Users\\tester\\.config\\limes",
    wslDistro: null,
    socket: null,
    stateVolume: "limes-console-state",
    daemonSocket: "/var/run/docker.sock",
    noOpen: false,
    launcherUser: null,
    forwardedEnv: [],
  });
});

test("parseCli: flags override environment; environment overrides defaults", () => {
  const env = {
    LIMES_HOME: "E:\\limes-state",
    LIMES_CONSOLE_CONFIG_DIR: "E:\\limes-config",
    LIMES_CONSOLE_IMAGE: "limes-console:env",
    LIMES_LAUNCHER_IMAGE: "limes:env",
    LIMES_CONSOLE_PORT: "19001",
    LIMES_CONSOLE_NAME: "env-name",
    LIMES_CONSOLE_TIMEOUT: "12.5",
    LIMES_CONSOLE_RESTART: "on-failure:2",
    LIMES_LAUNCHER_WSL_DISTRO: "Ubuntu-24.04",
    LIMES_CONSOLE_SOCKET: "/run/kiri.sock",
    LIMES_LAUNCHER_API_BASE: "http://host.docker.internal:3425/v1",
    LIMES_LAUNCHER_API_STYLE: "openai",
    LIMES_PERSON_LABEL: "alice",
    LIMES_TOOLHOST_IMAGE: "ghcr.io/xudaotutou/limes-toolhost:0.21.2",
    APPDATA: "D:\\Roaming",
  };
  const fromEnv = parseCli(["up"], { env, homedir: "C:\\Users\\tester", platform: "win32" });
  assert.equal(fromEnv.options.stateDir, "E:\\limes-state");
  assert.equal(fromEnv.options.configDir, "E:\\limes-config");
  assert.equal(fromEnv.options.image, "limes-console:env");
  assert.equal(fromEnv.options.sessionImage, "limes:env");
  assert.equal(fromEnv.options.personLabel, "alice");
  assert.equal(fromEnv.options.toolhostImage, "ghcr.io/xudaotutou/limes-toolhost:0.21.2");
  assert.equal(fromEnv.options.apiBase, "http://host.docker.internal:3425/v1");
  assert.equal(fromEnv.options.apiStyle, "openai");
  assert.equal(fromEnv.options.port, 19001);
  assert.equal(fromEnv.options.name, "env-name");
  assert.equal(fromEnv.options.timeoutSeconds, 12.5);
  assert.equal(fromEnv.options.timeoutMs, 12500);
  assert.equal(fromEnv.options.restart, "on-failure:2");
  assert.equal(fromEnv.options.wslDistro, "Ubuntu-24.04");
  assert.equal(fromEnv.options.socket, "/run/kiri.sock");

  const fromFlags = parseCli(
    [
      "up",
      "--image", "custom-console:1",
      "--name", "custom-name",
      "--port", "19002",
      "--state-dir", "E:\\state",
      "--config-dir", "E:\\config",
      "--session-image", "custom:1",
      "--api-base", "http://172.30.208.1:3425/v1",
      "--api-style", "auto",
      "--wsl-distro", "Debian",
      "--socket", "/mnt/wsl/kiri/sockets/Debian/docker.sock",
      "--timeout", "2",
      "--restart", "no",
    ],
    { env, homedir: "C:\\Users\\tester", platform: "win32" },
  );
  assert.equal(fromFlags.options.image, "custom-console:1");
  assert.equal(fromFlags.options.name, "custom-name");
  assert.equal(fromFlags.options.port, 19002);
  assert.equal(fromFlags.options.stateDir, "E:\\state");
  assert.equal(fromFlags.options.configDir, "E:\\config");
  assert.equal(fromFlags.options.sessionImage, "custom:1");
  assert.equal(fromFlags.options.apiBase, "http://172.30.208.1:3425/v1");
  assert.equal(fromFlags.options.apiStyle, "auto");
  assert.equal(fromFlags.options.wslDistro, "Debian");
  assert.equal(fromFlags.options.socket, "/mnt/wsl/kiri/sockets/Debian/docker.sock");
  assert.equal(fromFlags.options.timeoutMs, 2000);
  assert.equal(fromFlags.options.restart, "no");
});

test("parseCli: APPDATA is used for the default config dir", () => {
  const result = parseCli(["status"], {
    env: { APPDATA: "D:\\Roaming" },
    homedir: "C:\\Users\\tester",
    platform: "win32",
  });
  assert.equal(result.options.configDir, "D:\\Roaming\\limes");
});

test("parseCli: a blank person label is omitted and the toolhost image falls back to the dev tag", () => {
  const result = parseCli(["up"], {
    env: { LIMES_PERSON_LABEL: "   ", LIMES_TOOLHOST_IMAGE: "  " },
    homedir: "C:\\Users\\tester",
    platform: "win32",
  });
  assert.equal(result.options.personLabel, null);
  assert.equal(result.options.toolhostImage, "limes-toolhost:dev");
  // The help text names the new person/lease/secrets contract, not the old key file.
  assert.match(USAGE, /LIMES_PERSON_LABEL/);
  assert.match(USAGE, /LIMES_LAUNCHER_PROVIDER_LEASE=1/);
  assert.match(USAGE, /LIMES_CONSOLE_SECRETS_DIR=\/config\/secrets/);
  assert.match(USAGE, /LIMES_TOOLHOST_IMAGE/);
  assert.doesNotMatch(USAGE, /LIMES_PROVIDER_KEY_FILE/);
  assert.doesNotMatch(USAGE, /LIMES_CONSOLE_TOKEN_USER/);
});

test("parseCli: commands, help and usage errors", () => {
  assert.equal(parseCli(["down"], winDeps).command, "down");
  assert.equal(parseCli(["status"], winDeps).command, "status");
  const help = parseCli(["--help"], winDeps);
  assert.equal(help.help, true);
  assert.equal(help.command, null);
  assert.equal(parseCli(["up", "-h"], winDeps).help, true);
  assert.match(USAGE, /limes-launcher: run the Limes console/);
  assert.match(USAGE, /--state-dir/);

  assert.throws(() => parseCli([], winDeps), (e) => e instanceof UsageError && /missing command/.test(e.message));
  assert.throws(() => parseCli(["watch"], winDeps), (e) => e instanceof UsageError && /unknown command/.test(e.message));
  assert.throws(() => parseCli(["up", "extra"], winDeps), (e) => e instanceof UsageError && /unexpected argument/.test(e.message));
  assert.throws(() => parseCli(["up", "--nope"], winDeps), (e) => e instanceof UsageError);
  assert.throws(() => parseCli(["up", "--api-base", "not-a-url"], winDeps), (e) => e instanceof UsageError);
  assert.throws(() => parseCli(["up", "--api-style", "missing"], winDeps), (e) => e instanceof UsageError);
  assert.throws(
    () => parseCli(["up", "--restart", "sometimes"], winDeps),
    (e) => e instanceof UsageError && /--restart/.test(e.message),
  );
  assert.throws(
    () => parseCli(["up", "--restart", "on-failure:0"], winDeps),
    (e) => e instanceof UsageError && /--restart/.test(e.message),
  );
  assert.throws(
    () => parseCli(["up", "--restart", ""], winDeps),
    (e) => e instanceof UsageError && /--restart/.test(e.message),
  );
});

test("parseCli: numeric and name validation", () => {
  for (const port of ["0", "65536", "abc", "12.5", "-1", ""]) {
    assert.throws(
      () => parseCli(["up", "--port", port], winDeps),
      (e) => e instanceof UsageError,
      `port ${JSON.stringify(port)} must be refused`,
    );
  }
  assert.equal(parseCli(["up", "--port", "65535"], winDeps).options.port, 65535);
  for (const timeout of ["0", "-3", "nope", "Infinity"]) {
    assert.throws(
      () => parseCli(["up", "--timeout", timeout], winDeps),
      (e) => e instanceof UsageError && /timeout/.test(e.message),
      `timeout ${JSON.stringify(timeout)} must be refused`,
    );
  }
  for (const name of ["", "bad name", "../x", ".hidden", "-x", "a/b"]) {
    assert.throws(
      () => parseCli(["up", "--name", name], winDeps),
      (e) => e instanceof UsageError && /--name/.test(e.message),
      `name ${JSON.stringify(name)} must be refused`,
    );
  }
  assert.equal(parseCli(["up", "--name", "limes_console.1"], winDeps).options.name, "limes_console.1");
});

test("parseCli: bridge command options, validation and help", () => {
  const parsed = parseCli(
    [
      "bridge",
      "--state-file", "C:\\state\\host-bridge.json",
      "--allow-origin", "http://127.0.0.1:18991,http://localhost:18991",
      "--picker", "sh picker.sh",
    ],
    winDeps,
  );
  assert.equal(parsed.help, false);
  assert.equal(parsed.command, "bridge");
  assert.deepEqual(parsed.options, {
    stateFile: "C:\\state\\host-bridge.json",
    allowOrigins: ["http://127.0.0.1:18991", "http://localhost:18991"],
    picker: "sh picker.sh",
  });

  const minimal = parseCli(["bridge"], winDeps);
  assert.deepEqual(minimal.options, { stateFile: null, allowOrigins: [], picker: null });

  // Repeated --allow-origin flags are merged; origins normalize (no trailing slash).
  const repeated = parseCli(
    [
      "bridge",
      "--allow-origin", "http://127.0.0.1:1/",
      "--allow-origin", "http://localhost:1",
    ],
    winDeps,
  );
  assert.deepEqual(repeated.options.allowOrigins, ["http://127.0.0.1:1", "http://localhost:1"]);

  // The bridge subcommand reads none of the up/down/status environment, so a bad
  // up-only env value does not break it; it also runs on non-Windows hosts.
  const fromEnv = parseCli(["bridge"], {
    env: { LIMES_CONSOLE_PORT: "not-a-port", LIMES_LAUNCHER_API_BASE: "bad", LIMES_HOME: "E:\\x" },
    homedir: "C:\\Users\\tester",
    platform: "win32",
  });
  assert.equal(fromEnv.command, "bridge");
  assert.deepEqual(fromEnv.options, { stateFile: null, allowOrigins: [], picker: null });
  assert.equal(parseCli(["bridge"], { env: {}, homedir: "/home/x", platform: "linux" }).command, "bridge");

  assert.throws(
    () => parseCli(["bridge", "--allow-origin", "http://example.test/path"], winDeps),
    (e) => e instanceof UsageError && /--allow-origin/.test(e.message),
  );
  assert.throws(
    () => parseCli(["bridge", "--allow-origin", "not-an-origin"], winDeps),
    (e) => e instanceof UsageError && /--allow-origin/.test(e.message),
  );
  assert.throws(
    () => parseCli(["bridge", "--allow-origin", ""], winDeps),
    (e) => e instanceof UsageError && /--allow-origin/.test(e.message),
  );
  assert.throws(
    () => parseCli(["bridge", "--state-file", ""], winDeps),
    (e) => e instanceof UsageError && /--state-file/.test(e.message),
  );
  assert.throws(
    () => parseCli(["bridge", "--picker", ""], winDeps),
    (e) => e instanceof UsageError && /--picker/.test(e.message),
  );

  // Bridge-only flags are refused on the operator commands.
  for (const argv of [
    ["up", "--picker", "x"],
    ["up", "--state-file", "x"],
    ["up", "--allow-origin", "http://127.0.0.1:1"],
    ["down", "--state-file", "x"],
  ]) {
    assert.throws(
      () => parseCli(argv, winDeps),
      (e) => e instanceof UsageError && /only valid with the bridge command/.test(e.message),
      argv.join(" "),
    );
  }

  assert.match(USAGE, /bridge --state-file FILE --allow-origin LIST/);
  assert.match(USAGE, /LIMES_HOST_BRIDGE_URL, LIMES_HOST_BRIDGE_TOKEN/);
  assert.match(USAGE, /LIMES_HOST_BRIDGE_PICKER/);
});

test("parseCli: forwards quota/retention/file-limit/toolhost envs and validates LIMES_LAUNCHER_USER", () => {
  const env = {
    LIMES_MAX_SESSIONS_PER_OWNER: "4",
    LIMES_MAX_SPEND_USD_PER_OWNER: "12.5",
    LIMES_RETENTION_DAYS: "30",
    LIMES_MAX_UPLOAD_BYTES: "1000",
    LIMES_MAX_SESSION_SOURCE_BYTES: "2000",
    LIMES_MAX_SOURCES: "8",
    LIMES_MAX_ARTIFACT_BYTES: "3000",
    LIMES_MAX_ARTIFACTS: "9",
    LIMES_UPLOAD_TTL_SECONDS: "600",
    LIMES_MAX_PREVIEW_BYTES: "4000",
    LIMES_MAX_TREE_ENTRIES: "500",
    LIMES_MAX_TREE_DEPTH: "12",
    LIMES_TOOLHOST_URL: "http://toolhost:19876",
    LIMES_TOOL_AUTO_GLOBAL: "1",
    LIMES_TOOL_PROPOSALS: "0",
    LIMES_LAUNCHER_USER: "1000:1000",
    LIMES_AUDIT_FILE: "/tmp/ignored-audit",
  };
  const parsed = parseCli(["up"], { env, homedir: "C:\\Users\\tester", platform: "win32" });
  assert.equal(parsed.options.launcherUser, "1000:1000");
  assert.deepEqual(parsed.options.forwardedEnv, [
    "LIMES_MAX_SESSIONS_PER_OWNER=4",
    "LIMES_MAX_SPEND_USD_PER_OWNER=12.5",
    "LIMES_RETENTION_DAYS=30",
    "LIMES_MAX_UPLOAD_BYTES=1000",
    "LIMES_MAX_SESSION_SOURCE_BYTES=2000",
    "LIMES_MAX_SOURCES=8",
    "LIMES_MAX_ARTIFACT_BYTES=3000",
    "LIMES_MAX_ARTIFACTS=9",
    "LIMES_UPLOAD_TTL_SECONDS=600",
    "LIMES_MAX_PREVIEW_BYTES=4000",
    "LIMES_MAX_TREE_ENTRIES=500",
    "LIMES_MAX_TREE_DEPTH=12",
    "LIMES_TOOLHOST_URL=http://toolhost:19876",
    "LIMES_TOOL_AUTO_GLOBAL=1",
    "LIMES_TOOL_PROPOSALS=0",
  ]);
  // LIMES_AUDIT_FILE is fixed by the entry to /state/audit/usage.jsonl, never host-controlled.
  assert.equal(parsed.options.forwardedEnv.some((line) => line.startsWith("LIMES_AUDIT_FILE=")), false);
  assert.throws(
    () => parseCli(["up"], { env: { LIMES_LAUNCHER_USER: "root" }, homedir: "C:\\Users\\tester", platform: "win32" }),
    /LIMES_LAUNCHER_USER must be uid:gid/,
  );
});

test("parseCli: macOS defaults, options and platform guards", () => {
  const parsed = parseCli(["up"], { env: {}, homedir: "/Users/me", platform: "darwin" });
  assert.equal(parsed.options.stateDir, "/Users/me/.limes");
  assert.equal(parsed.options.configDir, "/Users/me/.config/limes");
  assert.equal(parsed.options.stateVolume, "limes-console-state");
  assert.equal(parsed.options.daemonSocket, "/var/run/docker.sock");
  assert.equal(parsed.options.noOpen, false);
  assert.equal(parsed.options.socket, null);

  const flags = parseCli(
    ["up", "--state-dir", "/Users/me/bridge", "--config-dir", "/Users/me/cfg", "--state-volume", "my-state", "--daemon-socket", "/run/docker.sock", "--no-open"],
    { env: {}, homedir: "/Users/me", platform: "darwin" },
  );
  assert.equal(flags.options.stateDir, "/Users/me/bridge");
  assert.equal(flags.options.configDir, "/Users/me/cfg");
  assert.equal(flags.options.stateVolume, "my-state");
  assert.equal(flags.options.daemonSocket, "/run/docker.sock");
  assert.equal(flags.options.noOpen, true);
  assert.equal(parseCli(["up"], { env: { LIMES_NO_BROWSER: "1" }, homedir: "/Users/me", platform: "darwin" }).options.noOpen, true);

  assert.throws(
    () => parseCli(["up", "--wsl-distro", "Ubuntu"], { env: {}, homedir: "/Users/me", platform: "darwin" }),
    /--wsl-distro is only valid on Windows/,
  );
  assert.throws(
    () => parseCli(["up", "--state-volume", "x"], { env: {}, homedir: "C:\\Users\\tester", platform: "win32" }),
    /--state-volume is only valid on macOS/,
  );
  assert.throws(
    () => parseCli(["up", "--state-volume", "bad name"], { env: {}, homedir: "/Users/me", platform: "darwin" }),
    /--state-volume must be a Docker volume name/,
  );
  assert.throws(
    () => parseCli(["up", "--daemon-socket", "relative.sock"], { env: {}, homedir: "/Users/me", platform: "darwin" }),
    /--daemon-socket must be an absolute path/,
  );
});
