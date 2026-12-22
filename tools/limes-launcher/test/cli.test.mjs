import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { runCli } from "../lib/cli.mjs";
import { FakeBridge, FakeDocker, TOKEN, bridgeDeps, collector, makeContainer } from "./helpers.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ENTRY = path.resolve(HERE, "..", "limes-launcher.mjs");

function makeFakeBridge(t, options = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "limes-cli-bridge-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return new FakeBridge({ stateFile: path.join(dir, "host-bridge.json"), ...options });
}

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

test("runCli up: maps paths, passes the Host HOME, and prints URL + token", async (t) => {
  const wsl = new FakeWslHost();
  const fake = new FakeDocker();
  const bridge = makeFakeBridge(t);
  const out = collector();
  const err = collector();
  const code = await runCli(
    ["up", "--state-dir", "E:\\limes-state", "--config-dir", "E:\\limes-config", "--port", "19010", "--restart", "on-failure:2"],
    {
      env: { LIMES_HOST_BRIDGE_PICKER: "sh ./picker.sh", LIMES_HOST_BRIDGE_MAX_FILES: "7" },
      homedir: "C:\\Users\\tester",
      platform: "win32",
      wslHost: wsl,
      docker: fake,
      bridge: bridgeDeps(bridge),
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

  // P2: the bridge spawned detached before the container, with host bridge env
  // forwarded (picker/limits), the fresh bridge token only in env, and its URL/token
  // forwarded into the console container.
  assert.ok(bridge.names().includes("spawn"));
  const spawn = bridge.calls.find((call) => call.name === "spawn").args[0];
  assert.equal(spawn.stateFile, bridge.stateFile);
  assert.deepEqual(spawn.allowOrigins, ["http://127.0.0.1:19010", "http://localhost:19010"]);
  assert.equal(spawn.env.LIMES_HOST_BRIDGE_TOKEN, bridge.token);
  assert.equal(spawn.env.LIMES_HOST_BRIDGE_PICKER, "sh ./picker.sh");
  assert.equal(spawn.env.LIMES_HOST_BRIDGE_MAX_FILES, "7");
  assert.equal(spawn.env.LIMES_CONSOLE_TOKEN, undefined);
  assert.ok(body.Env.includes("LIMES_HOST_BRIDGE_URL=http://127.0.0.1:34567"));
  assert.ok(body.Env.includes("LIMES_HOST_BRIDGE_TOKEN=" + bridge.token));
  assert.equal(out.text().includes(bridge.token), false, "the bridge token is never printed");
  assert.equal(err.text().includes(bridge.token), false);
  assert.ok(bridge.names().indexOf("spawn") < fake.names().indexOf("createContainer"));
});

test("runCli up: missing provider.key is an actionable error and no container is created", async (t) => {
  const wsl = new FakeWslHost({ keyStatus: "missing" });
  const fake = new FakeDocker();
  const bridge = makeFakeBridge(t);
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
      bridge: bridgeDeps(bridge),
      out,
      err,
    },
  );
  assert.equal(code, 2);
  assert.match(err.text(), /provider\.key is missing: E:\\limes-config\\provider\.key/);
  assert.match(err.text(), /\/config\/provider\.key/);
  assert.match(err.text(), /--config-dir/);
  assert.equal(fake.calls.length, 0, "no Docker call happens before the key preflight");
  assert.equal(bridge.calls.length, 0, "the bridge is not touched before the preflight");
  assert.equal(out.lines.length, 0);
});

test("runCli up: an empty key and a state/config overlap are refused before Docker", async (t) => {
  const fake = new FakeDocker();
  const bridge = makeFakeBridge(t);
  let err = collector();
  let code = await runCli(
    ["up", "--state-dir", "E:\\limes-state", "--config-dir", "E:\\limes-config"],
    {
      env: {}, homedir: "C:\\Users\\tester", platform: "win32",
      wslHost: new FakeWslHost({ keyStatus: "empty" }),
      docker: fake, bridge: bridgeDeps(bridge), out: collector(), err,
    },
  );
  assert.equal(code, 2);
  assert.match(err.text(), /provider\.key is empty/);
  assert.equal(fake.calls.length, 0);
  assert.equal(bridge.calls.length, 0);

  err = collector();
  code = await runCli(
    ["up", "--state-dir", "E:\\limes", "--config-dir", "E:\\limes\\config"],
    {
      env: {}, homedir: "C:\\Users\\tester", platform: "win32",
      wslHost: new FakeWslHost(), docker: fake, bridge: bridgeDeps(bridge), out: collector(), err,
    },
  );
  assert.equal(code, 2);
  assert.match(err.text(), /config directory .* is inside the state directory/);
  assert.equal(fake.calls.length, 0);
  assert.equal(bridge.calls.length, 0);
});

test("runCli down and status use the injected Docker client and exit codes", async (t) => {
  const wsl = new FakeWslHost();
  const fake = new FakeDocker({ containers: [makeContainer({ id: "e".repeat(64) })] });
  const bridge = makeFakeBridge(t);
  let out = collector();
  let err = collector();
  let code = await runCli(["status"], {
    env: {}, homedir: "C:\\Users\\tester", platform: "win32",
    wslHost: wsl, docker: fake, probeHealth: async () => ({ ok: true }), out, err,
  });
  assert.equal(code, 0);
  assert.match(out.text(), /limes-console: running/);
  assert.match(out.text(), /Health: ok/);
  assert.equal(bridge.calls.length, 0, "status does not touch the bridge");

  // A bridge from a previous `up` is stopped even though the container is removed.
  bridge.running = true;
  bridge.writeState();
  out = collector();
  err = collector();
  code = await runCli(["down"], {
    env: {}, homedir: "C:\\Users\\tester", platform: "win32",
    wslHost: wsl, docker: fake, bridge: bridgeDeps(bridge), out, err,
  });
  assert.equal(code, 0);
  assert.match(out.text(), /host bridge: stopped \(pid 4242\)/);
  assert.match(out.text(), /removed/);
  assert.equal(fake.containers.size, 0);
  assert.equal(bridge.running, false);
  assert.equal(fs.existsSync(bridge.stateFile), false);

  out = collector();
  code = await runCli(["status"], {
    env: {}, homedir: "C:\\Users\\tester", platform: "win32",
    wslHost: wsl, docker: fake, probeHealth: async () => ({ ok: true }), out, err: collector(),
  });
  assert.equal(code, 1);
});

test("runCli down stops the bridge even when the console container is already absent", async (t) => {
  const wsl = new FakeWslHost();
  const fake = new FakeDocker();
  const bridge = makeFakeBridge(t);
  bridge.running = true;
  bridge.writeState();
  const out = collector();
  const err = collector();
  const code = await runCli(["down"], {
    env: {}, homedir: "C:\\Users\\tester", platform: "win32",
    wslHost: wsl, docker: fake, bridge: bridgeDeps(bridge), out, err,
  });
  assert.equal(code, 0);
  assert.match(out.text(), /host bridge: stopped \(pid 4242\)/);
  assert.match(out.text(), /not running \(no such container\)/);
  assert.equal(fake.containers.size, 0);
  assert.equal(bridge.running, false);
  assert.equal(fs.existsSync(bridge.stateFile), false);

  // Idempotent: a second down finds no bridge and no container and still exits 0.
  const out2 = collector();
  const bridgeCallsBefore = bridge.calls.length;
  const code2 = await runCli(["down"], {
    env: {}, homedir: "C:\\Users\\tester", platform: "win32",
    wslHost: wsl, docker: fake, bridge: bridgeDeps(bridge), out: out2, err: collector(),
  });
  assert.equal(code2, 0);
  assert.match(out2.text(), /not running \(no such container\)/);
  assert.equal(out2.text().includes("host bridge"), false);
  assert.equal(bridge.calls.length, bridgeCallsBefore + 1, "only the stop attempt was added");
});

test("runCli down: stops the bridge even when Kiri/WSL cannot be resolved", async (t) => {
  const bridge = makeFakeBridge(t);
  bridge.running = true;
  bridge.writeState();
  const wsl = {
    async resolveKiri() {
      throw new Error("Kiri is not running");
    },
  };
  const out = collector();
  const err = collector();
  const code = await runCli(["down"], {
    env: { WSL_DISTRO_NAME: "Ubuntu-20.04" },
    homedir: "C:\\Users\\tester",
    platform: "win32",
    wslHost: wsl,
    bridge: bridgeDeps(bridge),
    out,
    err,
  });
  assert.equal(code, 2);
  assert.match(out.text(), /host bridge: stopped \(pid 4242\)/);
  assert.match(err.text(), /Kiri is not running/);
  assert.equal(bridge.running, false);
  assert.equal(fs.existsSync(bridge.stateFile), false);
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
