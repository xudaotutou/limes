import test from "node:test";
import assert from "node:assert/strict";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { runCli } from "../lib/cli.mjs";
import { FakeDocker, TOKEN, collector, makeContainer } from "./helpers.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ENTRY = path.resolve(HERE, "..", "limes-launcher.mjs");

class FakeWslHost {
  constructor({ keyStatus = "ok" } = {}) {
    this.keyStatus = keyStatus;
    this.calls = [];
  }

  async resolveKiri({ distro, socket } = {}) {
    this.calls.push(["resolveKiri", distro ?? null, socket ?? null]);
    return {
      distro: "Ubuntu-20.04",
      socketPath: "/mnt/wsl/kiri/sockets/Ubuntu-20.04/docker.sock",
      gid: 1001,
      rootsPrefix: "/mnt/wsl/kiri/roots/Ubuntu-20.04",
      rootsPresent: true,
      defaultDistro: "Ubuntu-20.04",
      socketDirs: ["Ubuntu-20.04"],
    };
  }

  async wslpath(_distro, winPath) {
    this.calls.push(["wslpath", winPath]);
    const match = /^([A-Za-z]):[\\/](.*)$/.exec(winPath);
    if (!match) throw new Error("fake wslpath cannot convert " + winPath);
    return "/mnt/" + match[1].toLowerCase() + "/" + match[2].replaceAll("\\", "/");
  }

  async mkdir(_distro, wslPath) {
    this.calls.push(["mkdir", wslPath]);
  }

  async providerKeyStatus(_distro, keyPath) {
    this.calls.push(["providerKeyStatus", keyPath]);
    return this.keyStatus;
  }
}

test("runCli up: maps paths, passes the Host HOME, and prints URL + token", async () => {
  const wsl = new FakeWslHost();
  const fake = new FakeDocker();
  const out = collector();
  const err = collector();
  const code = await runCli(
    ["up", "--state-dir", "E:\\limes-state", "--config-dir", "E:\\limes-config", "--port", "19010", "--restart", "on-failure:2"],
    {
      env: {},
      homedir: "C:\\Users\\tester",
      platform: "win32",
      wslHost: wsl,
      docker: fake,
      token: TOKEN,
      probeHealth: async () => ({ ok: true }),
      out,
      err,
    },
  );
  assert.equal(code, 0);
  assert.ok(wsl.calls.some((call) => call[0] === "mkdir" && call[1] === "/mnt/e/limes-state"));
  assert.ok(
    wsl.calls.some(
      (call) => call[0] === "providerKeyStatus" && call[1] === "/mnt/e/limes-config/provider.key",
    ),
  );
  const body = fake.calls.find((call) => call.name === "createContainer").args[1];
  assert.ok(body.Env.includes("LIMES_LAUNCHER_HOST_HOME=/mnt/e/limes-state"));
  assert.deepEqual(body.HostConfig.Binds, [
    "/mnt/e/limes-state:/state:rw",
    "/mnt/e/limes-config:/config:ro",
    "/mnt/wsl/kiri/sockets/Ubuntu-20.04/docker.sock:/var/run/docker.sock:ro",
  ]);
  assert.deepEqual(body.HostConfig.PortBindings["18991/tcp"], [
    { HostIp: "127.0.0.1", HostPort: "19010" },
  ]);
  assert.deepEqual(body.HostConfig.RestartPolicy, { Name: "on-failure", MaximumRetryCount: 2 });
  assert.ok(out.lines.includes("URL: http://127.0.0.1:19010/"));
  assert.ok(out.lines.includes("Token: " + TOKEN));
  assert.equal(out.text().split(TOKEN).length - 1, 1);
});

test("runCli up: missing provider.key is an actionable error and no container is created", async () => {
  const wsl = new FakeWslHost({ keyStatus: "missing" });
  const fake = new FakeDocker();
  const out = collector();
  const err = collector();
  const code = await runCli(
    ["up", "--state-dir", "E:\\limes-state", "--config-dir", "E:\\limes-config"],
    {
      env: {},
      homedir: "C:\\Users\\tester",
      platform: "win32",
      wslHost: wsl,
      docker: fake,
      out,
      err,
    },
  );
  assert.equal(code, 2);
  assert.match(err.text(), /provider\.key is missing: E:\\limes-config\\provider\.key/);
  assert.match(err.text(), /\/config\/provider\.key/);
  assert.match(err.text(), /--config-dir/);
  assert.equal(fake.calls.length, 0, "no Docker call happens before the key preflight");
  assert.equal(out.lines.length, 0);
});

test("runCli up: an empty key and a state/config overlap are refused before Docker", async () => {
  const fake = new FakeDocker();
  let err = collector();
  let code = await runCli(
    ["up", "--state-dir", "E:\\limes-state", "--config-dir", "E:\\limes-config"],
    {
      env: {}, homedir: "C:\\Users\\tester", platform: "win32",
      wslHost: new FakeWslHost({ keyStatus: "empty" }),
      docker: fake, out: collector(), err,
    },
  );
  assert.equal(code, 2);
  assert.match(err.text(), /provider\.key is empty/);
  assert.equal(fake.calls.length, 0);

  err = collector();
  code = await runCli(
    ["up", "--state-dir", "E:\\limes", "--config-dir", "E:\\limes\\config"],
    {
      env: {}, homedir: "C:\\Users\\tester", platform: "win32",
      wslHost: new FakeWslHost(), docker: fake, out: collector(), err,
    },
  );
  assert.equal(code, 2);
  assert.match(err.text(), /config directory .* is inside the state directory/);
  assert.equal(fake.calls.length, 0);
});

test("runCli down and status use the injected Docker client and exit codes", async () => {
  const wsl = new FakeWslHost();
  const fake = new FakeDocker({ containers: [makeContainer({ id: "e".repeat(64) })] });
  let out = collector();
  let err = collector();
  let code = await runCli(["status"], {
    env: {}, homedir: "C:\\Users\\tester", platform: "win32",
    wslHost: wsl, docker: fake, probeHealth: async () => ({ ok: true }), out, err,
  });
  assert.equal(code, 0);
  assert.match(out.text(), /limes-console: running/);
  assert.match(out.text(), /Health: ok/);

  out = collector();
  err = collector();
  code = await runCli(["down"], {
    env: {}, homedir: "C:\\Users\\tester", platform: "win32",
    wslHost: wsl, docker: fake, out, err,
  });
  assert.equal(code, 0);
  assert.match(out.text(), /removed/);
  assert.equal(fake.containers.size, 0);

  out = collector();
  code = await runCli(["status"], {
    env: {}, homedir: "C:\\Users\\tester", platform: "win32",
    wslHost: wsl, docker: fake, probeHealth: async () => ({ ok: true }), out, err: collector(),
  });
  assert.equal(code, 1);
});

test("runCli: usage errors and the non-Windows guard return exit 2 with a hint", async () => {
  let err = collector();
  let code = await runCli(["up", "--port", "not-a-port"], { env: {}, homedir: "C:\\Users\\x", platform: "win32", out: collector(), err });
  assert.equal(code, 2);
  assert.match(err.text(), /--port must be an integer/);
  assert.match(err.text(), /--help/);

  err = collector();
  code = await runCli(["status"], { env: {}, homedir: "/home/x", platform: "linux", out: collector(), err });
  assert.equal(code, 2);
  assert.match(err.text(), /targets Windows/);
});

test("the actual entrypoint runs --help with exit 0 and prints the usage", () => {
  const result = spawnSync(process.execPath, [ENTRY, "--help"], { encoding: "utf8" });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /limes-launcher: run the Limes console on Windows/);
  assert.match(result.stdout, /--state-dir DIR/);
  assert.equal(result.stderr, "");
});
