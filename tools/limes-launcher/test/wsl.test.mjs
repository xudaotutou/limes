import test from "node:test";
import assert from "node:assert/strict";
import {
  WslHost,
  createCurlTransport,
  createPythonTransport,
  decodeWslText,
  describeWslFailure,
} from "../lib/wsl.mjs";

test("decodeWslText handles UTF-8 Linux output and UTF-16LE wsl.exe diagnostics", () => {
  assert.equal(decodeWslText(Buffer.from("plain text\n")), "plain text");
  const utf16 = Buffer.from("WSL error", "utf16le");
  assert.equal(decodeWslText(utf16), "WSL error");
  assert.equal(decodeWslText(Buffer.alloc(0)), "");
  assert.match(describeWslFailure({ code: 1, signal: null, stdout: Buffer.alloc(0), stderr: Buffer.from("bad", "utf16le") }), /exit 1: bad/);
});

function fakeRun(handler) {
  const calls = [];
  const run = async (distro, argv, options) => {
    calls.push({ distro, argv, options });
    return handler(distro, argv, options);
  };
  return { run, calls };
}

const ok = (stdout, code = 0) => ({ code, signal: null, stdout: Buffer.from(stdout), stderr: Buffer.alloc(0) });

test("curl transport: arguments, stdin body, status marker parsing", async () => {
  const { run, calls } = fakeRun(async (distro, argv, options) => {
    const writeOut = argv[argv.indexOf("-w") + 1];
    const marker = writeOut.slice(0, writeOut.indexOf(":"));
    assert.equal(options.input, JSON.stringify({ Name: "x" }));
    assert.ok(argv.includes("--data-binary"));
    return ok(JSON.stringify({ Id: "abc" }) + marker + ":201");
  });
  const transport = createCurlTransport({ distro: "Ubuntu-20.04", socketPath: "/sock", run });
  const response = await transport.request({
    method: "POST",
    path: "/containers/create?name=x",
    body: JSON.stringify({ Name: "x" }),
  });
  assert.equal(response.status, 201);
  assert.equal(response.body.toString("utf8"), JSON.stringify({ Id: "abc" }));
  assert.equal(calls[0].distro, "Ubuntu-20.04");
  const argv = calls[0].argv;
  assert.equal(argv[0], "curl");
  assert.equal(argv[argv.indexOf("--unix-socket") + 1], "/sock");
  assert.equal(argv[argv.indexOf("-X") + 1], "POST");
  assert.ok(argv.includes("http://localhost/containers/create?name=x"));
  assert.equal(argv[argv.indexOf("-H") + 1], "Content-Type: application/json");

  // GET without a body must not add a data argument.
  const getRun = fakeRun(async (distro, argv) => {
    const writeOut = argv[argv.indexOf("-w") + 1];
    return ok("{}" + writeOut.slice(0, writeOut.indexOf(":")) + ":200");
  });
  const getTransport = createCurlTransport({ distro: "d", socketPath: "/s", run: getRun.run });
  await getTransport.request({ method: "GET", path: "/version" });
  assert.equal(getRun.calls[0].options.input, undefined);
  assert.equal(getRun.calls[0].argv.includes("--data-binary"), false);
});

test("curl transport: a failed connect names the socket and the hint", async () => {
  const { run } = fakeRun(async () => ({ code: 7, signal: null, stdout: Buffer.alloc(0), stderr: Buffer.from("Failed to connect") }));
  const transport = createCurlTransport({ distro: "d", socketPath: "/missing.sock", run });
  await assert.rejects(
    () => transport.request({ method: "GET", path: "/version" }),
    (error) => /\/missing\.sock/.test(error.message) && /kiri engine start/.test(error.message) && /Failed to connect/.test(error.message),
  );
});

test("python3 transport: argv, stdin and status line parsing", async () => {
  const { run, calls } = fakeRun(async (distro, argv, options) => {
    assert.equal(argv[0], "python3");
    assert.equal(argv[1], "-c");
    assert.equal(argv[3], "/sock");
    assert.equal(argv[4], "GET");
    assert.equal(argv[5], "/version");
    assert.equal(options.input.length, 0);
    return ok("200\n{\"ApiVersion\":\"1.47\"}");
  });
  const transport = createPythonTransport({ distro: "d", socketPath: "/sock", run });
  const response = await transport.request({ method: "GET", path: "/version" });
  assert.equal(response.status, 200);
  assert.equal(response.body.toString("utf8"), '{"ApiVersion":"1.47"}');
  assert.equal(calls.length, 1);
});

test("WslHost.resolveKiri auto-detects the default distro socket and its gid", async () => {
  const { run, calls } = fakeRun(async (distro, argv) => {
    if (distro === null) {
      assert.match(argv[2], /WSL_DISTRO_NAME/);
      return ok("Ubuntu-20.04\nUbuntu-20.04\n");
    }
    assert.equal(distro, "Ubuntu-20.04");
    assert.equal(argv[0], "sh");
    assert.match(argv[2], /stat -c %g/);
    return ok("1001\nroots-present\n");
  });
  const host = new WslHost({ runner: run });
  const kiri = await host.resolveKiri({});
  assert.equal(kiri.distro, "Ubuntu-20.04");
  assert.equal(kiri.socketPath, "/mnt/wsl/kiri/sockets/Ubuntu-20.04/docker.sock");
  assert.equal(kiri.gid, 1001);
  assert.equal(kiri.rootsPrefix, "/mnt/wsl/kiri/roots/Ubuntu-20.04");
  assert.equal(kiri.rootsPresent, true);
  assert.equal(calls.length, 2);
  assert.equal(calls[0].distro, null);
});

test("WslHost.resolveKiri: missing socket, several distros and explicit --wsl-distro", async () => {
  const empty = new WslHost({ runner: fakeRun(async () => ok("Ubuntu-20.04\n")).run });
  await assert.rejects(() => empty.resolveKiri({}), /no Kiri Docker socket found/);

  const several = new WslHost({ runner: fakeRun(async () => ok("Ubuntu-20.04\nalpha\nbeta\n")).run });
  await assert.rejects(() => several.resolveKiri({}), /several WSL distros \(alpha, beta\)/);

  const explicitRun = fakeRun(async (distro, argv) => {
    assert.equal(distro, "Fedora");
    return ok("1002\nroots-missing\n");
  });
  const explicit = new WslHost({ runner: explicitRun.run });
  const kiri = await explicit.resolveKiri({ distro: "Fedora" });
  assert.equal(kiri.distro, "Fedora");
  assert.equal(kiri.socketPath, "/mnt/wsl/kiri/sockets/Fedora/docker.sock");
  assert.equal(kiri.gid, 1002);
  assert.equal(kiri.rootsPresent, false);
  assert.equal(explicitRun.calls.length, 1, "an explicit distro skips the default probe");
});

test("WslHost.createDockerTransport prefers curl and falls back to python3", async () => {
  const curlRun = fakeRun(async (distro, argv) => {
    assert.deepEqual(argv, ["curl", "--version"]);
    return ok("curl 8.10.1 (x86_64-pc-linux-gnu)\n");
  });
  const curlHost = new WslHost({ runner: curlRun.run });
  assert.equal((await curlHost.createDockerTransport("d", "/sock")).mode, "curl");

  const pyRun = fakeRun(async (distro, argv) => {
    if (argv[0] === "curl") return { code: 127, signal: null, stdout: Buffer.alloc(0), stderr: Buffer.from("curl: not found") };
    return ok("Python 3.8.10\n");
  });
  const pyHost = new WslHost({ runner: pyRun.run });
  assert.equal((await pyHost.createDockerTransport("d", "/sock")).mode, "python3");

  const noneRun = fakeRun(async () => ({ code: 127, signal: null, stdout: Buffer.alloc(0), stderr: Buffer.alloc(0) }));
  const noneHost = new WslHost({ runner: noneRun.run });
  await assert.rejects(() => noneHost.createDockerTransport("d", "/sock"), /neither curl nor Python 3/);
});

test("WslHost.resolveKiri: --socket uses the default distro even when no socket dir was listed", async () => {
  const { run, calls } = fakeRun(async (distro) => {
    if (distro === null) return ok("Ubuntu-20.04\n");
    assert.equal(distro, "Ubuntu-20.04");
    return ok("1001\nroots-present\n");
  });
  const host = new WslHost({ runner: run });
  const kiri = await host.resolveKiri({ socket: "/custom/docker.sock" });
  assert.equal(kiri.socketPath, "/custom/docker.sock");
  assert.equal(kiri.distro, "Ubuntu-20.04");
  assert.equal(kiri.gid, 1001);
  assert.equal(calls.length, 2);
});

test("WslHost.providerKeyStatus and wslpath/mkdir surface command failures", async () => {
  const okRun = fakeRun(async (distro, argv) => {
    if (argv[0] === "sh") return ok("ok\n");
    if (argv[0] === "wslpath") return ok("/mnt/e/state\n");
    return ok("");
  });
  const host = new WslHost({ runner: okRun.run });
  assert.equal(await host.providerKeyStatus("d", "/mnt/e/cfg/provider.key"), "ok");
  assert.equal(await host.wslpath("d", "E:\\state"), "/mnt/e/state");
  await host.mkdir("d", "/mnt/e/state");

  const failRun = fakeRun(async () => ({ code: 1, signal: null, stdout: Buffer.alloc(0), stderr: Buffer.from("nope") }));
  const failing = new WslHost({ runner: failRun.run });
  await assert.rejects(() => failing.providerKeyStatus("d", "/x"), /could not check provider\.key/);
  await assert.rejects(() => failing.mkdir("d", "/x"), /could not create directory/);
  await assert.rejects(() => failing.wslpath("d", "E:\\x"), /wslpath could not convert/);
});
