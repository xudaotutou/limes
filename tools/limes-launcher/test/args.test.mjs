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
    image: "limes-console-kiri:dev",
    sessionImage: "limes:dev",
    apiBase: null,
    apiStyle: null,
    stateDir: "C:\\Users\\tester\\.limes",
    configDir: "C:\\Users\\tester\\AppData\\Roaming\\limes",
    wslDistro: null,
    socket: null,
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
    APPDATA: "D:\\Roaming",
  };
  const fromEnv = parseCli(["up"], { env, homedir: "C:\\Users\\tester", platform: "win32" });
  assert.equal(fromEnv.options.stateDir, "E:\\limes-state");
  assert.equal(fromEnv.options.configDir, "E:\\limes-config");
  assert.equal(fromEnv.options.image, "limes-console:env");
  assert.equal(fromEnv.options.sessionImage, "limes:env");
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
