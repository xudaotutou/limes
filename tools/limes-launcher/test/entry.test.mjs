import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import {
  downCommand,
  newToken,
  statusCommand,
  upCommand,
} from "../lib/entry.mjs";
import { FakeBridge, FakeDocker, TOKEN, collector, consoleLabels, makeContainer } from "./helpers.mjs";

const HOST_STATE = "/mnt/c/Users/tester/.limes";
const HOST_CONFIG = "/mnt/c/Users/tester/AppData/Roaming/limes";
const SOCKET = "/mnt/wsl/kiri/sockets/Ubuntu-20.04/docker.sock";

function makeBridge(t, options = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "limes-entry-bridge-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return new FakeBridge({ stateFile: path.join(dir, "host-bridge.json"), ...options });
}

function bridgeUpOptions(fake, bridge, extra = {}) {
  return upOptions(fake, {
    bridgeStateFile: bridge.stateFile,
    bridgeToken: bridge.token,
    bridgeEnv: {
      LIMES_HOST_BRIDGE_PICKER: "sh ./picker.sh",
      LIMES_HOST_BRIDGE_MAX_FILES: "7",
      LIMES_CONSOLE_TOKEN: "console-secret-must-not-leak",
      LIMES_API_KEY: "provider-secret-must-not-leak",
    },
    spawnBridge: bridge.spawn,
    probeBridgeHealth: bridge.probe,
    stopBridge: bridge.stop,
    bridgeTimeoutMs: 500,
    ...extra,
  });
}

function upOptions(fake, extra = {}) {
  const out = collector();
  const err = collector();
  return {
    docker: fake,
    out,
    err,
    name: "limes-console",
    image: "limes-console:dev",
    port: 18991,
    sessionImage: "limes:dev",
    timeoutMs: 200,
    hostState: HOST_STATE,
    hostConfig: HOST_CONFIG,
    socketPath: SOCKET,
    socketGid: 1001,
    token: TOKEN,
    probeHealth: async () => ({ ok: true }),
    sleep: async () => {},
    ...extra,
  };
}

test("newToken is 64 lower-case hex and fresh each call", () => {
  const a = newToken();
  const b = newToken();
  assert.match(a, /^[0-9a-f]{64}$/);
  assert.match(b, /^[0-9a-f]{64}$/);
  assert.notEqual(a, b);
});

test("up: happy path creates, starts, waits for health, prints URL and exactly one token", async () => {
  const fake = new FakeDocker();
  const opts = upOptions(fake);
  const result = await upCommand(opts);

  assert.deepEqual(fake.names(), [
    "inspectImage",
    "inspectNetwork",
    "createNetwork",
    "inspectContainer",
    "createContainer",
    "startContainer",
    "inspectContainer",
  ]);
  const create = fake.calls.find((c) => c.name === "createContainer");
  assert.equal(create.args[0], "limes-console");
  const body = create.args[1];
  assert.equal(body.Image, "limes-console:dev");
  assert.ok(body.Env.includes("LIMES_CONSOLE_TOKEN=" + TOKEN));
  assert.ok(body.Env.includes("LIMES_LAUNCHER_HOST_HOME=" + HOST_STATE));
  assert.ok(body.Env.includes("LIMES_LAUNCHER=socket"));
  assert.ok(body.Env.includes("LIMES_LAUNCHER_PROFILE=kiri"));
  assert.ok(body.Env.includes("LIMES_LAUNCHER_IMAGE=limes:dev"));
  // Only the HOME state directory is mapped to /state; config is read-only at /config.
  assert.deepEqual(body.HostConfig.Binds, [
    HOST_STATE + ":/state:rw",
    HOST_CONFIG + ":/config:ro",
    SOCKET + ":/var/run/docker.sock:ro",
  ]);
  assert.deepEqual(body.HostConfig.GroupAdd, ["1001", "0"]);
  assert.deepEqual(body.HostConfig.RestartPolicy, { Name: "unless-stopped" });
  assert.equal(body.HostConfig.NetworkMode, "limes-console-net");
  assert.ok(body.Env.includes("LIMES_LAUNCHER_NETWORK=limes-console-net"));
  assert.ok(body.Env.some((line) => line.startsWith("LIMES_MCP_INTERNAL_TOKEN=")));
  assert.ok(body.Env.includes("LIMES_LAUNCHER_MCP_INTERNAL_URL=http://limes-console:18991"));
  assert.deepEqual(body.HostConfig.PortBindings["18991/tcp"], [
    { HostIp: "127.0.0.1", HostPort: "18991" },
  ]);

  assert.equal(result.token, TOKEN);
  assert.equal(result.url, "http://127.0.0.1:18991/");
  assert.equal(opts.out.lines.filter((line) => line.startsWith("Token: ")).length, 1);
  assert.equal(opts.out.text().split(TOKEN).length - 1, 1, "the token is printed exactly once");
  assert.ok(opts.out.lines.includes("limes-console: running"));
  assert.ok(opts.out.lines.includes("URL: http://127.0.0.1:18991/"));
});

test("up: passes an explicit restart policy through to the create body", async () => {
  const fake = new FakeDocker();
  const opts = upOptions(fake, { restart: "on-failure:3" });
  await upCommand(opts);
  const body = fake.calls.find((c) => c.name === "createContainer").args[1];
  assert.deepEqual(body.HostConfig.RestartPolicy, { Name: "on-failure", MaximumRetryCount: 3 });
});

test("up: a fresh random token is generated and printed once when none is injected", async () => {
  const fake = new FakeDocker();
  const opts = upOptions(fake, { token: undefined });
  const result = await upCommand(opts);
  assert.match(result.token, /^[0-9a-f]{64}$/);
  const body = fake.calls.find((c) => c.name === "createContainer").args[1];
  assert.ok(body.Env.includes("LIMES_CONSOLE_TOKEN=" + result.token));
  assert.equal(opts.out.text().split(result.token).length - 1, 1);
});

test("up: missing image fails before any container is created; no pull is attempted", async () => {
  const fake = new FakeDocker({ image: null });
  const opts = upOptions(fake);
  await assert.rejects(() => upCommand(opts), /not present in Kiri's image store/);
  assert.deepEqual(fake.names(), ["inspectImage"]);
  assert.deepEqual(opts.out.lines, []);
});

test("up: refuses to replace a same-named container without our labels", async () => {
  const foreign = makeContainer({ labels: { "app.kubernetes.io/name": "limes", "limes/managed-by": "console", "limes/session": "x" } });
  const fake = new FakeDocker({ containers: [foreign] });
  const opts = upOptions(fake);
  await assert.rejects(() => upCommand(opts), /not managed by limes-launcher/);
  assert.deepEqual(fake.names(), ["inspectImage", "inspectNetwork", "createNetwork", "inspectContainer"]);
  assert.equal(fake.byId(foreign.Id).State.Running, true, "the foreign container is untouched");
  assert.ok(fake.containers.has("limes-console"), "the foreign container still owns the name");
});

test("up: replaces only an owned console, stopping/removing it before creating the new one", async () => {
  const old = makeContainer({ id: "d".repeat(64), running: true, port: 18991 });
  const fake = new FakeDocker({ containers: [old] });
  const opts = upOptions(fake);
  const result = await upCommand(opts);

  const names = fake.names();
  assert.ok(names.indexOf("stopContainer") < names.indexOf("createContainer"));
  assert.ok(names.indexOf("removeContainer") < names.indexOf("createContainer"));
  const stop = fake.calls.find((c) => c.name === "stopContainer");
  const remove = fake.calls.find((c) => c.name === "removeContainer");
  assert.deepEqual(stop.args, [old.Id, 10]);
  assert.deepEqual(remove.args, [old.Id, { force: true }]);
  assert.equal(fake.byId(old.Id), null);
  assert.equal(result.id, "b".repeat(64));
  assert.equal(opts.out.text().split(TOKEN).length - 1, 1);
  assert.ok(opts.err.text().includes("replacing existing console container"));
});

test("up: timeout fails, redacts the token from logs, removes the created container and prints no token", async () => {
  let clock = 0;
  const now = () => clock;
  const sleep = async (ms) => {
    clock += ms;
  };
  const fake = new FakeDocker({ logs: "fatal: bad config\nAuthorization: Bearer " + TOKEN + "\nmore" });
  const opts = upOptions(fake, {
    timeoutMs: 5,
    now,
    sleep,
    probeHealth: async () => ({ ok: false, error: "ECONNREFUSED" }),
  });
  await assert.rejects(
    () => upCommand(opts),
    (error) => {
      assert.match(error.message, /did not answer \/api\/health/);
      assert.match(error.message, /\[redacted\]/);
      assert.equal(error.message.includes(TOKEN), false);
      assert.match(error.message, /last container logs/);
      return true;
    },
  );
  assert.ok(fake.calls.some((c) => c.name === "removeContainer" && c.args[1].force === true));
  assert.ok(fake.calls.some((c) => c.name === "logs"));
  assert.equal(opts.out.text().includes("Token:"), false);
  assert.equal(opts.out.text().includes(TOKEN), false);
  assert.equal(opts.err.text().includes(TOKEN), false);
  assert.equal(fake.containers.size, 0, "the failed container is rolled back");
});

test("up: a container that exits before health is detected early, logged and removed", async () => {
  const fake = new FakeDocker({
    stateAfterStart: { Running: false, Status: "exited", ExitCode: 1 },
    logs: "console: boom with token " + TOKEN,
  });
  const opts = upOptions(fake, { probeHealth: async () => ({ ok: false, error: "ECONNREFUSED" }) });
  await assert.rejects(
    () => upCommand(opts),
    (error) => {
      assert.match(error.message, /exited before \/api\/health became ready/);
      assert.match(error.message, /exit code 1/);
      assert.equal(error.message.includes(TOKEN), false);
      assert.match(error.message, /\[redacted\]/);
      return true;
    },
  );
  assert.equal(fake.containers.size, 0);
  assert.equal(opts.out.text().includes(TOKEN), false);
});

test("up: a failed start is cleaned up", async () => {
  const fake = new FakeDocker({ startError: new Error("port is already allocated") });
  const opts = upOptions(fake);
  await assert.rejects(() => upCommand(opts), /port is already allocated/);
  assert.ok(fake.calls.some((c) => c.name === "removeContainer"));
  assert.equal(fake.containers.size, 0);
  assert.equal(opts.out.text().includes(TOKEN), false);
});

test("down: absent is a no-op; owned is stopped and removed; foreign is refused", async () => {
  const absent = new FakeDocker();
  let out = collector();
  assert.equal(await downCommand({ docker: absent, name: "limes-console", out }), 0);
  assert.match(out.text(), /not running \(no such container\)/);
  assert.deepEqual(absent.names(), ["inspectContainer"]);

  const owned = makeContainer();
  const fake = new FakeDocker({ containers: [owned] });
  out = collector();
  assert.equal(await downCommand({ docker: fake, name: "limes-console", out }), 0);
  assert.match(out.text(), /removed/);
  assert.deepEqual(fake.names(), ["inspectContainer", "stopContainer", "removeContainer"]);
  assert.equal(fake.containers.size, 0);

  const foreign = makeContainer({ labels: { "app.kubernetes.io/name": "something-else" } });
  const guarded = new FakeDocker({ containers: [foreign] });
  out = collector();
  await assert.rejects(
    () => downCommand({ docker: guarded, name: "limes-console", out }),
    /refusing to remove container/,
  );
  assert.deepEqual(guarded.names(), ["inspectContainer"]);
  assert.equal(guarded.byId(foreign.Id).State.Running, true);
});

test("down: an already-stopped owned container is removed without a stop call", async () => {
  const stopped = makeContainer({ running: false, exitCode: 137 });
  const fake = new FakeDocker({ containers: [stopped] });
  const out = collector();
  assert.equal(await downCommand({ docker: fake, name: "limes-console", out }), 0);
  assert.deepEqual(fake.names(), ["inspectContainer", "removeContainer"]);
  assert.deepEqual(fake.calls[1].args, [stopped.Id, { force: true }]);
});

test("status: absent (1), foreign (2), stopped (1), running + healthy (0)", async () => {
  let out = collector();
  assert.equal(await statusCommand({ docker: new FakeDocker(), name: "limes-console", out }), 1);
  assert.match(out.text(), /not running \(no such container\)/);

  const foreign = makeContainer({ labels: {} });
  out = collector();
  assert.equal(
    await statusCommand({ docker: new FakeDocker({ containers: [foreign] }), name: "limes-console", out }),
    2,
  );
  assert.match(out.text(), /not managed by limes-launcher/);

  const stopped = makeContainer({ running: false, exitCode: 3 });
  out = collector();
  assert.equal(
    await statusCommand({ docker: new FakeDocker({ containers: [stopped] }), name: "limes-console", out }),
    1,
  );
  assert.match(out.text(), /not running .*exit code 3/);

  const running = makeContainer({ port: 19005 });
  out = collector();
  const probed = [];
  const code = await statusCommand({
    docker: new FakeDocker({ containers: [running] }),
    name: "limes-console",
    out,
    probeHealth: async (port, timeout) => {
      probed.push([port, timeout]);
      return { ok: true };
    },
  });
  assert.equal(code, 0);
  assert.match(out.text(), /limes-console: running/);
  assert.match(out.text(), /URL: http:\/\/127\.0\.0\.1:19005\//);
  assert.match(out.text(), /Health: ok/);
  assert.deepEqual(probed, [[19005, 1500]]);
});

test("status: a running container with an unreachable health probe still reports running", async () => {
  const running = makeContainer();
  const out = collector();
  const code = await statusCommand({
    docker: new FakeDocker({ containers: [running] }),
    name: "limes-console",
    out,
    probeHealth: async () => ({ ok: false, error: "ECONNREFUSED" }),
  });
  assert.equal(code, 0);
  assert.match(out.text(), /limes-console: running/);
  assert.match(out.text(), /Health: unreachable \(ECONNREFUSED\)/);
});

test("up: forwards optional provider API base and style to the console", async () => {
  const fake = new FakeDocker();
  const opts = upOptions(fake, {
    apiBase: "http://host.docker.internal:3425/v1",
    apiStyle: "openai",
  });
  await upCommand(opts);
  const body = fake.calls.find((c) => c.name === "createContainer").args[1];
  assert.ok(body.Env.includes("LIMES_LAUNCHER_API_BASE=http://host.docker.internal:3425/v1"));
  assert.ok(body.Env.includes("LIMES_LAUNCHER_API_STYLE=openai"));
});

// ---------------------------------------------------------------------------
// P2 local host bridge lifecycle
// ---------------------------------------------------------------------------

test("up: starts the detached host bridge, forwards picker/limits, and passes URL/token only to the console", async (t) => {
  const fake = new FakeDocker();
  const bridge = makeBridge(t);
  const opts = bridgeUpOptions(fake, bridge);
  const result = await upCommand(opts);

  // Stale stop first, then spawn, then health; all before the container is created.
  assert.deepEqual(bridge.names().slice(0, 2), ["stop", "spawn"]);
  assert.ok(bridge.names().includes("probe"));
  assert.ok(bridge.names().indexOf("spawn") < fake.names().indexOf("createContainer"));
  const spawn = bridge.calls.find((c) => c.name === "spawn").args[0];
  assert.equal(spawn.stateFile, bridge.stateFile);
  assert.deepEqual(spawn.allowOrigins, ["http://127.0.0.1:18991", "http://localhost:18991"]);
  assert.equal(spawn.env.LIMES_HOST_BRIDGE_TOKEN, bridge.token);
  assert.equal(spawn.env.LIMES_HOST_BRIDGE_PICKER, "sh ./picker.sh");
  assert.equal(spawn.env.LIMES_HOST_BRIDGE_MAX_FILES, "7");
  // Secrets from the host environment are filtered out of the bridge child env.
  assert.equal(spawn.env.LIMES_CONSOLE_TOKEN, undefined);
  assert.equal(spawn.env.LIMES_API_KEY, undefined);
  assert.equal(spawn.env.TOKEN, undefined);

  const body = fake.calls.find((c) => c.name === "createContainer").args[1];
  assert.ok(body.Env.includes("LIMES_HOST_BRIDGE_URL=http://127.0.0.1:34567"));
  assert.ok(body.Env.includes("LIMES_HOST_BRIDGE_TOKEN=" + bridge.token));

  // The console token is printed once; neither the bridge token nor bridge env leak.
  assert.equal(opts.out.lines.filter((line) => line.startsWith("Token: ")).length, 1);
  assert.equal(opts.out.text().split(TOKEN).length - 1, 1);
  assert.equal(opts.out.text().includes(bridge.token), false);
  assert.equal(opts.err.text().includes(bridge.token), false);
  assert.equal(opts.out.text().includes("home"), false);
  assert.equal(result.url, "http://127.0.0.1:18991/");
  assert.equal(result.token, TOKEN);
  assert.equal(Object.hasOwn(result, "hostBridge"), false, "up returns the same shape as before");
});

test("up: a stale bridge from the previous run is stopped before the new one starts", async (t) => {
  const fake = new FakeDocker();
  const bridge = makeBridge(t);
  const events = [];
  let staleStopped = false;
  const stopBridge = async ({ stateFile }) => {
    events.push("stop");
    if (!staleStopped) {
      staleStopped = true;
      return { stopped: true, pid: 111 };
    }
    return { stopped: false };
  };
  const spawnBridge = async (spec) => {
    events.push("spawn");
    bridge.spawned = spec;
    bridge.writeState();
    return { pid: bridge.pid, child: { kill() {} }, error: null };
  };
  const opts = bridgeUpOptions(fake, bridge, { stopBridge, spawnBridge });
  await upCommand(opts);
  assert.deepEqual(events, ["stop", "spawn"]);
  assert.match(opts.err.text(), /stopped stale host bridge \(pid 111\)/);
  const body = fake.calls.find((c) => c.name === "createContainer").args[1];
  assert.ok(body.Env.includes("LIMES_HOST_BRIDGE_URL=http://127.0.0.1:34567"));
});

test("up: a stale bridge stop failure warns but does not stop the new bridge attempt", async (t) => {
  const fake = new FakeDocker();
  const bridge = makeBridge(t);
  let calls = 0;
  const stopBridge = async () => {
    calls += 1;
    if (calls === 1) throw new Error("EPERM: not allowed");
    return { stopped: false };
  };
  const opts = bridgeUpOptions(fake, bridge, { stopBridge });
  const result = await upCommand(opts);
  assert.equal(result.port, 18991);
  assert.match(opts.err.text(), /warning: could not stop the stale host bridge/);
  assert.ok(bridge.names().includes("spawn"));
});

test("up: when the bridge cannot spawn, warns and continues without bridge env", async (t) => {
  const fake = new FakeDocker();
  const bridge = makeBridge(t, { spawnError: Object.assign(new Error("spawn ENOENT"), { code: "ENOENT" }) });
  const opts = bridgeUpOptions(fake, bridge);
  const result = await upCommand(opts);
  assert.equal(result.port, 18991);
  assert.deepEqual(bridge.names(), ["stop", "spawn"], "no health probe after a failed spawn");
  const body = fake.calls.find((c) => c.name === "createContainer").args[1];
  assert.equal(body.Env.some((line) => line.startsWith("LIMES_HOST_BRIDGE_")), false);
  assert.match(opts.err.text(), /warning: the host bridge could not start; continuing without local folder access/);
  assert.match(opts.err.text(), /ENOENT/);
  assert.equal(opts.err.text().includes(bridge.token), false);
  assert.equal(opts.out.text().includes("Token:"), true);
});

test("up: an unhealthy bridge is cleaned up and up continues without bridge env", async (t) => {
  let clock = 0;
  const now = () => clock;
  const sleep = async (ms) => {
    clock += ms;
  };
  const fake = new FakeDocker();
  const bridge = makeBridge(t, { healthy: false });
  const opts = bridgeUpOptions(fake, bridge, {
    now,
    sleep,
    bridgeTimeoutMs: 40,
    timeoutMs: 500,
    probeHealth: async () => ({ ok: true }),
  });
  const result = await upCommand(opts);
  assert.equal(result.port, 18991);
  assert.equal(bridge.childKilled, true, "the half-started bridge child is killed");
  assert.equal(fs.existsSync(bridge.stateFile), false, "the stale state file is removed");
  const body = fake.calls.find((c) => c.name === "createContainer").args[1];
  assert.equal(body.Env.some((line) => line.startsWith("LIMES_HOST_BRIDGE_")), false);
  assert.match(opts.err.text(), /warning: the host bridge could not start; continuing without local folder access/);
  assert.match(opts.err.text(), /did not become healthy/);
  assert.equal(opts.err.text().includes(bridge.token), false);
});

test("up: a failed container start rolls back the bridge just started", async (t) => {
  const fake = new FakeDocker({ startError: new Error("port is already allocated") });
  const bridge = makeBridge(t);
  const opts = bridgeUpOptions(fake, bridge);
  await assert.rejects(() => upCommand(opts), /port is already allocated/);
  assert.equal(bridge.running, false);
  assert.equal(fs.existsSync(bridge.stateFile), false, "the bridge state file is removed on rollback");
  assert.equal(bridge.names().filter((name) => name === "stop").length, 2, "stale stop + rollback stop");
  assert.equal(fake.containers.size, 0);
  assert.equal(opts.out.text().includes(bridge.token), false);
});

test("up: a console health timeout rolls back the bridge and redacts both tokens", async (t) => {
  let clock = 0;
  const now = () => clock;
  const sleep = async (ms) => {
    clock += ms;
  };
  const fake = new FakeDocker({
    logs: "fatal\nAuthorization: Bearer " + TOKEN + "\nbridge " + "b2".repeat(32),
  });
  const bridge = makeBridge(t);
  const opts = bridgeUpOptions(fake, bridge, {
    now,
    sleep,
    timeoutMs: 5,
    probeHealth: async () => ({ ok: false, error: "ECONNREFUSED" }),
  });
  await assert.rejects(
    () => upCommand(opts),
    (error) => {
      assert.match(error.message, /did not answer \/api\/health/);
      assert.equal(error.message.includes(TOKEN), false);
      assert.equal(error.message.includes(bridge.token), false);
      assert.equal(error.message.includes("b2".repeat(32)), false);
      return true;
    },
  );
  assert.equal(bridge.running, false);
  assert.equal(fs.existsSync(bridge.stateFile), false);
  assert.equal(bridge.names().filter((name) => name === "stop").length, 2);
  assert.equal(fake.containers.size, 0);
});

test("up: the bridge is not touched when the image is missing or the container is foreign", async (t) => {
  const missing = new FakeDocker({ image: null });
  const bridge = makeBridge(t);
  await assert.rejects(() => upCommand(bridgeUpOptions(missing, bridge)), /not present in Kiri's image store/);
  assert.equal(bridge.calls.length, 0);

  const foreign = makeContainer({
    labels: { "app.kubernetes.io/name": "limes", "limes/managed-by": "console", "limes/session": "x" },
  });
  const fake = new FakeDocker({ containers: [foreign] });
  const bridge2 = makeBridge(t);
  await assert.rejects(() => upCommand(bridgeUpOptions(fake, bridge2)), /not managed by limes-launcher/);
  assert.equal(bridge2.calls.length, 0);
  assert.equal(fake.byId(foreign.Id).State.Running, true);
});

test("down: stops the bridge first, even when the console container is absent", async () => {
  const events = [];
  const docker = {
    async inspectContainer(ref) {
      events.push(["inspect", ref]);
      return null;
    },
  };
  const out = collector();
  const err = collector();
  const code = await downCommand({
    docker,
    name: "limes-console",
    out,
    err,
    bridgeStateFile: "/tmp/host-bridge.json",
    stopBridge: async ({ stateFile }) => {
      events.push(["stop", stateFile]);
      return { stopped: true, pid: 777 };
    },
  });
  assert.equal(code, 0);
  assert.deepEqual(events, [["stop", "/tmp/host-bridge.json"], ["inspect", "limes-console"]]);
  assert.match(out.text(), /host bridge: stopped \(pid 777\)/);
  assert.match(out.text(), /not running \(no such container\)/);
  assert.equal(err.text(), "");
});

test("down: a bridge that is already gone is not an error; a stop error warns and continues", async () => {
  const docker = { async inspectContainer() { return null; } };

  let out = collector();
  let err = collector();
  let code = await downCommand({
    docker,
    name: "limes-console",
    out,
    err,
    bridgeStateFile: "/tmp/host-bridge.json",
    stopBridge: async () => ({ stopped: false, reason: "not-running", removed: true }),
  });
  assert.equal(code, 0);
  assert.match(out.text(), /not running \(no such container\)/);
  assert.equal(out.text().includes("host bridge"), false);
  assert.equal(err.text(), "");

  const owned = makeContainer({ id: "f".repeat(64) });
  const fake = new FakeDocker({ containers: [owned] });
  out = collector();
  err = collector();
  code = await downCommand({
    docker: fake,
    name: "limes-console",
    out,
    err,
    bridgeStateFile: "/tmp/host-bridge.json",
    stopBridge: async () => ({ stopped: false, pid: 9, error: "EPERM" }),
  });
  assert.equal(code, 0);
  assert.match(out.text(), /limes-console: removed/);
  assert.match(err.text(), /warning: could not stop the host bridge: EPERM/);
  assert.equal(fake.containers.size, 0);
});

test("down: a bridge stop that throws also warns and still removes the container", async () => {
  const owned = makeContainer({ id: "9".repeat(64) });
  const fake = new FakeDocker({ containers: [owned] });
  const out = collector();
  const err = collector();
  const code = await downCommand({
    docker: fake,
    name: "limes-console",
    out,
    err,
    bridgeStateFile: "/tmp/host-bridge.json",
    stopBridge: async () => {
      throw new Error("boom");
    },
  });
  assert.equal(code, 0);
  assert.match(out.text(), /limes-console: removed/);
  assert.match(err.text(), /warning: could not stop the host bridge: boom/);
  assert.equal(fake.containers.size, 0);
});
