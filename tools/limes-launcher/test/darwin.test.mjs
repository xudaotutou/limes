import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { EventEmitter } from "node:events";
import { parseCli } from "../lib/args.mjs";
import { DockerClient, buildConsoleEnv, buildCreateBody } from "../lib/docker.mjs";
import { runDarwinCli, macDirectoryProblem, assertSafeMacDirectories, DEFAULT_STATE_VOLUME } from "../lib/darwin.mjs";
import { createUnixTransport, detectDarwinEngine, darwinSocketCandidates } from "../lib/unix.mjs";
import {
  buildMacPickerInvocation,
  MACOS_PICKER_SCRIPT,
  PICKER_UNAVAILABLE_MACOS,
  resolvePickerDescriptor,
  runPicker,
} from "../lib/bridge.mjs";
import { bridgeStateFileFor } from "../lib/bridge-main.mjs";
import { FakeBridge, FakeDocker, TOKEN, collector, bridgeDeps, makeContainer } from "./helpers.mjs";

const WINDOWS = process.platform === "win32";

// Unix domain sockets and macOS absolute-path validation are POSIX-only.
function skipOnWindows(t, reason) {
  if (!WINDOWS) return false;
  t.skip(reason);
  return true;
}

function tmpDir(t, prefix) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function makeBridge(t) {
  const dir = tmpDir(t, "limes-darwin-bridge-");
  return new FakeBridge({ stateFile: path.join(dir, "host-bridge.json") });
}

// Minimal child-process stand-in for runPicker's injected spawn.
function fakeSpawn({ stdout = "", stderr = "", code = 0, error = null } = {}) {
  const calls = [];
  const spawn = (command, args, options) => {
    calls.push({ command, args, options });
    if (error) throw error;
    const child = new EventEmitter();
    child.stdout = new EventEmitter();
    child.stderr = new EventEmitter();
    child.kill = () => {};
    queueMicrotask(() => {
      if (stdout) child.stdout.emit("data", Buffer.from(stdout));
      if (stderr) child.stderr.emit("data", Buffer.from(stderr));
      child.emit("close", code, null);
    });
    return child;
  };
  spawn.calls = calls;
  return spawn;
}

test("unix transport: GET/POST/body/query/status over a real Unix socket, and a clear connect error", async (t) => {
  if (skipOnWindows(t, "Unix domain sockets are POSIX-only; Windows uses the named-pipe transport")) return;
  const dir = tmpDir(t, "limes-unix-");
  const socketPath = path.join(dir, "engine.sock");
  const seen = [];
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on("data", (chunk) => chunks.push(chunk));
    req.on("end", () => {
      seen.push({ method: req.method, url: req.url, body: Buffer.concat(chunks).toString("utf8"), contentType: req.headers["content-type"] });
      if (req.url === "/version") {
        res.writeHead(200, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ ApiVersion: "1.45" }));
      } else if (req.url === "/volumes/create" && req.method === "POST") {
        res.writeHead(201, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ Name: "limes-console-state", Mountpoint: "/var/lib/docker/volumes/limes-console-state/_data" }));
      } else {
        res.writeHead(404, { "Content-Type": "application/json" });
        res.end("{}");
      }
    });
  });
  await new Promise((resolve) => server.listen(socketPath, resolve));
  t.after(() => server.close());

  const transport = createUnixTransport({ socketPath });
  const version = await transport.request({ method: "GET", path: "/version" });
  assert.equal(version.status, 200);
  assert.equal(JSON.parse(version.body.toString("utf8")).ApiVersion, "1.45");
  const created = await transport.request({
    method: "POST",
    path: "/volumes/create",
    body: JSON.stringify({ Name: "limes-console-state" }),
  });
  assert.equal(created.status, 201);
  assert.equal(JSON.parse(created.body.toString("utf8")).Mountpoint, "/var/lib/docker/volumes/limes-console-state/_data");
  assert.equal(seen[1].contentType, "application/json");
  assert.equal(seen[1].body, '{"Name":"limes-console-state"}');

  const missing = createUnixTransport({ socketPath: path.join(dir, "nope.sock") });
  await assert.rejects(
    () => missing.request({ method: "GET", path: "/version", timeoutMs: 500 }),
    /could not reach the Docker Engine API at .*nope\.sock \(ENOENT\)/,
  );
});

test("macOS engine detection: explicit socket, DOCKER_HOST, candidate order and no-engine error", async () => {
  const candidates = darwinSocketCandidates({ homedir: "/Users/me", env: {} });
  assert.equal(candidates.explicit, false);
  assert.deepEqual(
    candidates.candidates.map((c) => [c.engine, c.socket]),
    [
      ["docker", "/var/run/docker.sock"],
      ["docker", "/Users/me/.docker/run/docker.sock"],
      ["orbstack", "/Users/me/.orbstack/run/docker.sock"],
      ["colima", "/Users/me/.colima/default/docker.sock"],
      ["colima", "/Users/me/.colima/docker.sock"],
    ],
  );
  assert.deepEqual(
    darwinSocketCandidates({ socket: "/custom/engine.sock", homedir: "/Users/me" }),
    { explicit: true, candidates: [{ socket: "/custom/engine.sock", engine: "explicit" }] },
  );
  assert.equal(
    darwinSocketCandidates({ env: { DOCKER_HOST: "unix:///run/user/docker.sock" }, homedir: "/Users/me" }).candidates[0].socket,
    "/run/user/docker.sock",
  );

  // Order: the first reachable candidate wins; Docker Desktop is preferred over OrbStack when
  // /var/run is absent.
  const probed = [];
  let engine = await detectDarwinEngine({
    homedir: "/Users/me",
    probe: async (socket) => {
      probed.push(socket);
      return socket === "/Users/me/.docker/run/docker.sock";
    },
  });
  assert.deepEqual(probed, ["/var/run/docker.sock", "/Users/me/.docker/run/docker.sock"]);
  assert.equal(engine.hostSocket, "/Users/me/.docker/run/docker.sock");
  assert.equal(engine.engine, "docker");

  // Explicit wins (and must answer); an unreachable explicit socket is a clear error.
  engine = await detectDarwinEngine({
    socket: "/explicit.sock",
    homedir: "/Users/me",
    probe: async (socket) => socket === "/explicit.sock",
  });
  assert.equal(engine.hostSocket, "/explicit.sock");
  assert.equal(engine.explicit, true);
  await assert.rejects(
    () => detectDarwinEngine({ socket: "/explicit.sock", homedir: "/Users/me", probe: async () => false }),
    /could not reach the Docker Engine API at \/explicit\.sock/,
  );
  await assert.rejects(
    () => detectDarwinEngine({ homedir: "/Users/me", probe: async () => false }),
    /no reachable Docker Engine socket found for macOS; tried \/var\/run\/docker\.sock, \/Users\/me\/\.docker\/run\/docker\.sock/,
  );
});

test("macOS directories: unsafe roots rejected, dedicated dirs allowed, state/config separation", () => {
  const homedir = "/Users/me";
  for (const bad of ["/", "/Users", "/Users/me", "/tmp", "/private/tmp", "/var", "/private/var", "/private/var/folders/ab"]) {
    assert.match(macDirectoryProblem(bad, { label: "state directory", homedir }) ?? "", /unsafe|home directory|temporary/, bad);
  }
  assert.equal(macDirectoryProblem("/Users/me/.limes", { label: "state directory", homedir }), null);
  assert.equal(macDirectoryProblem("/Users/me/.config/limes", { label: "config directory", homedir }), null);
  assert.match(macDirectoryProblem("relative/path", { label: "state directory", homedir }), /absolute macOS path/);

  const dir = "/tmp/limes-darwin-dirs";
  assert.doesNotThrow(() =>
    assertSafeMacDirectories({ stateDir: dir + "/state", configDir: dir + "/config", homedir: "/Users/me" }),
  );
  assert.throws(
    () => assertSafeMacDirectories({ stateDir: dir + "/same", configDir: dir + "/same", homedir: "/Users/me" }),
    /must be separate directories/,
  );
  assert.throws(
    () => assertSafeMacDirectories({ stateDir: dir + "/state", configDir: dir + "/state/config", homedir: "/Users/me" }),
    /must not contain one another/,
  );
});

test("buildCreateBody macOS shape: state volume, daemon socket bind, root user, env parity", () => {
  const body = buildCreateBody({
    image: "limes-console:dev",
    token: TOKEN,
    hostState: "/var/lib/docker/volumes/limes-console-state/_data",
    hostConfig: "/Users/me/.config/limes",
    socketPath: "/var/run/docker.sock",
    socketBindSource: "/var/run/docker.sock",
    socketGid: 0,
    sessionImage: "limes:dev",
    stateVolume: "limes-console-state",
    profile: "docker",
    user: "0:0",
    groupAdd: ["0"],
    launcherUser: "1000:1000",
    extraEnv: ["LIMES_MAX_SOURCES=9", "LIMES_TOOL_PROPOSALS=0"],
    hostPort: 19020,
  });
  assert.equal(body.User, "0:0");
  assert.deepEqual(body.HostConfig.GroupAdd, ["0"]);
  assert.deepEqual(body.HostConfig.Binds, [
    "limes-console-state:/state:rw",
    "/Users/me/.config/limes:/config:ro",
    "/Users/me/.config/limes/secrets:/config/secrets:rw",
    "/var/run/docker.sock:/var/run/docker.sock:ro",
  ]);
  for (const expected of [
    "LIMES_LAUNCHER_PROFILE=docker",
    "LIMES_LAUNCHER_HOST_HOME=/var/lib/docker/volumes/limes-console-state/_data",
    "LIMES_AUDIT_FILE=/state/audit/usage.jsonl",
    "LIMES_LAUNCHER_SELINUX=off",
    "LIMES_LAUNCHER_USER=1000:1000",
    "LIMES_MAX_SOURCES=9",
    "LIMES_TOOL_PROPOSALS=0",
  ]) {
    assert.ok(body.Env.includes(expected), "missing env " + expected);
  }
  assert.throws(() => buildCreateBody({ ...body, user: "root" }), /invalid container user/);
  assert.throws(() => buildCreateBody({ ...body, profile: "k3s" }), /invalid launcher profile/);
});

test("runCli darwin up: creates volume/config/secrets, runs root with env parity, opens browser", async (t) => {
  if (skipOnWindows(t, "runDarwinCli validates macOS absolute paths and state directories")) return;
  const home = tmpDir(t, "limes-darwin-up-");
  const stateDir = path.join(home, "bridge-state");
  const configDir = path.join(home, "config");
  const parsed = parseCli(
    ["up", "--state-dir", stateDir, "--config-dir", configDir, "--state-volume", "limes-test-state", "--port", "19020"],
    { env: { LIMES_MAX_SOURCES: "9", LIMES_TOOL_PROPOSALS: "0" }, homedir: home, platform: "darwin" },
  );
  assert.equal(parsed.options.stateVolume, "limes-test-state");
  const fake = new FakeDocker();
  const bridge = makeBridge(t);
  const opened = [];
  const out = collector();
  const err = collector();
  const code = await runDarwinCli({
    options: parsed.options,
    env: { LIMES_MAX_SOURCES: "9", LIMES_TOOL_PROPOSALS: "0" },
    out,
    err,
    deps: {
      homedir: home,
      docker: fake,
      probeEngine: async () => true,
      bridge: bridgeDeps(bridge),
      token: TOKEN,
      probeHealth: async () => ({ ok: true }),
      openBrowser: async (url) => {
        opened.push(url);
        return { ok: true };
      },
    },
  });
  assert.equal(code, 0, err.text());
  assert.ok(fake.names().includes("createVolume"));
  const create = fake.calls.find((call) => call.name === "createContainer");
  const body = create.args[1];
  assert.equal(body.User, "0:0");
  assert.deepEqual(body.HostConfig.Binds, [
    "limes-test-state:/state:rw",
    configDir + ":/config:ro",
    configDir + "/secrets:/config/secrets:rw",
    "/var/run/docker.sock:/var/run/docker.sock:ro",
  ]);
  assert.ok(body.Env.includes("LIMES_LAUNCHER_HOST_HOME=/var/lib/docker/volumes/limes-test-state/_data"));
  assert.ok(body.Env.includes("LIMES_LAUNCHER_PROFILE=docker"));
  assert.ok(body.Env.includes("LIMES_LAUNCHER_USER=1000:1000"));
  assert.ok(body.Env.includes("LIMES_MAX_SOURCES=9"));
  assert.ok(body.Env.includes("LIMES_TOOL_PROPOSALS=0"));
  assert.equal(body.Env.some((line) => line.startsWith("LIMES_PROVIDER_KEY_FILE=")), false);
  assert.deepEqual(opened, ["http://127.0.0.1:19020/"]);
  assert.equal(fs.statSync(path.join(configDir, "secrets")).mode & 0o777, 0o700);
  assert.equal(fs.existsSync(stateDir), true);
  assert.equal(fs.existsSync(path.join(stateDir, "host-bridge.json")), false, "bridge state was cleaned up");
});

test("runCli darwin up: a missing session image fails before creating anything; noOpen skips the browser", async (t) => {
  if (skipOnWindows(t, "runDarwinCli validates macOS absolute paths and state directories")) return;
  const home = tmpDir(t, "limes-darwin-session-");
  const fake = new FakeDocker({
    image: (name) => (name === "limes:dev" ? null : { Id: "console-image" }),
  });
  const out = collector();
  const err = collector();
  let opened = 0;
  const options = {
    command: "up",
    name: "limes-console",
    port: 19021,
    timeoutMs: 1000,
    restart: "unless-stopped",
    image: "limes-console:dev",
    sessionImage: "limes:dev",
    personLabel: null,
    toolhostImage: "limes-toolhost:dev",
    apiBase: null,
    apiStyle: null,
    stateDir: path.join(home, "state"),
    configDir: path.join(home, "config"),
    wslDistro: null,
    socket: null,
    stateVolume: "limes-console-state",
    daemonSocket: "/var/run/docker.sock",
    noOpen: true,
    launcherUser: null,
    forwardedEnv: [],
  };
  const code = await runDarwinCli({
    options,
    env: {},
    out,
    err,
    deps: {
      homedir: home,
      docker: fake,
      probeEngine: async () => true,
      token: TOKEN,
      openBrowser: async () => {
        opened += 1;
      },
    },
  });
  assert.equal(code, 2);
  assert.match(err.text(), /session image "limes:dev" is not present/);
  assert.equal(fake.calls.some((call) => call.name === "createContainer"), false);
  assert.equal(opened, 0);

  // noOpen on success also skips the browser.
  const goodHome = tmpDir(t, "limes-darwin-noopen-");
  const goodFake = new FakeDocker();
  const bridge = makeBridge(t);
  const goodOptions = { ...options, stateDir: path.join(goodHome, "state"), configDir: path.join(goodHome, "config"), port: 19022 };
  const goodErr = collector();
  const goodCode = await runDarwinCli({
    options: goodOptions,
    env: {},
    out: collector(),
    err: goodErr,
    deps: {
      homedir: goodHome,
      docker: goodFake,
      probeEngine: async () => true,
      bridge: bridgeDeps(bridge),
      token: TOKEN,
      probeHealth: async () => ({ ok: true }),
      openBrowser: async () => {
        opened += 1;
      },
    },
  });
  assert.equal(goodCode, 0, goodErr.text());
  assert.equal(opened, 0);
});

test("runCli darwin down: stops the host bridge before Docker, even when the engine is unreachable", async (t) => {
  if (skipOnWindows(t, "runDarwinCli validates macOS absolute paths and state directories")) return;
  const home = tmpDir(t, "limes-darwin-down-");
  const bridge = makeBridge(t);
  bridge.running = true;
  bridge.writeState();
  const options = {
    command: "down",
    name: "limes-console",
    stateDir: path.join(home, "state"),
    configDir: path.join(home, "config"),
  };
  const out = collector();
  const err = collector();
  let stopped = 0;
  const code = await runDarwinCli({
    options,
    env: {},
    out,
    err,
    deps: {
      homedir: home,
      probeEngine: async () => false,
      bridge: {
        ...bridgeDeps(bridge),
        stop: async ({ stateFile }) => {
          stopped += 1;
          bridge.running = false;
          if (fs.existsSync(stateFile)) fs.unlinkSync(stateFile);
          return { stopped: true, pid: 4242 };
        },
      },
    },
  });
  assert.equal(code, 2);
  assert.equal(stopped, 1);
  assert.equal(bridge.running, false);
  assert.match(out.text(), /host bridge: stopped \(pid 4242\)/);
  assert.match(err.text(), /no reachable Docker Engine socket found/);
});

test("macOS picker: descriptor, osascript invocation, selected/cancel/ENOENT", async () => {
  assert.deepEqual(resolvePickerDescriptor({ picker: null, platform: "darwin" }), { type: "macos" });
  const invocation = buildMacPickerInvocation();
  assert.equal(invocation.command, "osascript");
  assert.deepEqual(invocation.args, ["-e", MACOS_PICKER_SCRIPT]);
  assert.match(MACOS_PICKER_SCRIPT, /choose folder/);
  assert.match(MACOS_PICKER_SCRIPT, /LIMES_HOST_BRIDGE_PURPOSE/);
  assert.match(MACOS_PICKER_SCRIPT, /POSIX path/);
  assert.equal(buildMacPickerInvocation({ osascript: "/opt/osascript" }).command, "/opt/osascript");

  const selected = fakeSpawn({ stdout: "/Users/me/Pictures\n" });
  assert.deepEqual(
    await runPicker(null, {
      platform: "darwin",
      purpose: "save",
      env: { LIMES_HOST_BRIDGE_TOKEN: TOKEN, LIMES_CONSOLE_TOKEN: "console-secret" },
      spawn: selected,
    }),
    { status: "selected", path: "/Users/me/Pictures" },
  );
  assert.equal(selected.calls[0].command, "osascript");
  assert.deepEqual(selected.calls[0].args, ["-e", MACOS_PICKER_SCRIPT]);
  assert.equal(selected.calls[0].options.env.LIMES_HOST_BRIDGE_PURPOSE, "save");
  assert.equal(selected.calls[0].options.env.LIMES_HOST_BRIDGE_TOKEN, undefined);
  assert.equal(selected.calls[0].options.env.LIMES_CONSOLE_TOKEN, undefined);

  // osascript cancel is a non-zero exit.
  assert.deepEqual(
    await runPicker(null, { platform: "darwin", spawn: fakeSpawn({ code: 1, stderr: "User canceled. (-128)" }) }),
    { status: "cancelled" },
  );
  // Missing osascript -> unavailable with the macOS message.
  const enoent = Object.assign(new Error("spawn osascript ENOENT"), { code: "ENOENT" });
  assert.deepEqual(
    await runPicker(null, { platform: "darwin", spawn: () => { throw enoent; } }),
    { status: "unavailable", message: PICKER_UNAVAILABLE_MACOS },
  );
  // Explicit --picker/override still wins on macOS.
  const override = fakeSpawn({ stdout: "/picked\n" });
  assert.deepEqual(
    await runPicker("/custom/picker", { platform: "darwin", spawn: override }),
    { status: "selected", path: "/picked" },
  );
  assert.equal(override.calls[0].command, "/bin/sh");
  assert.deepEqual(override.calls[0].args, ["-c", "/custom/picker"]);
});

test("Windows picker: PowerShell branch and cmd.exe override run through injection", async () => {
  const selected = fakeSpawn({ stdout: "C:\\Users\\me\\Pictures\r\n" });
  assert.deepEqual(
    await runPicker(null, {
      platform: "win32",
      purpose: "snapshot",
      env: { LIMES_HOST_BRIDGE_TOKEN: TOKEN, LIMES_API_KEY: "provider-secret", ComSpec: "C:\\Windows\\System32\\cmd.exe" },
      spawn: selected,
    }),
    { status: "selected", path: "C:\\Users\\me\\Pictures" },
  );
  assert.equal(selected.calls[0].command, "powershell.exe");
  assert.deepEqual(selected.calls[0].args.slice(0, 5), [
    "-NoLogo",
    "-NoProfile",
    "-NonInteractive",
    "-STA",
    "-Command",
  ]);
  assert.equal(selected.calls[0].options.env.LIMES_HOST_BRIDGE_PURPOSE, "snapshot");
  assert.equal(selected.calls[0].options.env.LIMES_API_KEY, undefined);

  assert.deepEqual(
    await runPicker(null, { platform: "win32", spawn: fakeSpawn({ code: 0, stdout: "" }) }),
    { status: "cancelled" },
  );
  const enoent = Object.assign(new Error("spawn ENOENT"), { code: "ENOENT" });
  assert.deepEqual(
    await runPicker(null, { platform: "win32", spawn: () => { throw enoent; } }),
    { status: "unavailable", message: expectUnavailableWindows() },
  );

  const custom = fakeSpawn({ stdout: "D:\\dest\n" });
  assert.deepEqual(
    await runPicker("my-picker --flag", { platform: "win32", env: { ComSpec: "C:\\Windows\\System32\\cmd.exe" }, spawn: custom }),
    { status: "selected", path: "D:\\dest" },
  );
  assert.equal(custom.calls[0].command, "C:\\Windows\\System32\\cmd.exe");
  assert.deepEqual(custom.calls[0].args, ["/d", "/s", "/c", "my-picker --flag"]);
});

function expectUnavailableWindows() {
  return "no native folder picker available on this host (PowerShell FolderBrowserDialog could not be started; set LIMES_HOST_BRIDGE_PICKER)";
}

test("bridgeStateFileFor: a WSL state dir requires a distro, never a silent default", () => {
  assert.throws(
    () => bridgeStateFileFor("/home/me/.limes", { distro: null, platform: "win32" }),
    /without a WSL distro/,
  );
  assert.equal(
    bridgeStateFileFor("/home/me/.limes", { distro: "Ubuntu-20.04", platform: "win32" }),
    "\\\\wsl.localhost\\Ubuntu-20.04\\home\\me\\.limes\\host-bridge.json",
  );
  assert.equal(
    bridgeStateFileFor("/Users/me/.limes", { platform: "darwin" }),
    "/Users/me/.limes/host-bridge.json",
  );
});
