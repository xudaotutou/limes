import test from "node:test";
import assert from "node:assert/strict";
import { EventEmitter } from "node:events";
import {
  WslHost,
  createCurlTransport,
  createNamedPipeTransport,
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
    assert.equal(argv[4], "/mnt/wsl/kiri/sockets/Ubuntu-20.04/docker.sock");
    assert.equal(argv[5], "/run/kiri/docker.sock");
    return ok("/mnt/wsl/kiri/sockets/Ubuntu-20.04/docker.sock\n1001\nroots-present\n");
  });
  const host = new WslHost({ runner: run });
  const kiri = await host.resolveKiri({});
  assert.equal(kiri.distro, "Ubuntu-20.04");
  assert.equal(kiri.socketPath, "/mnt/wsl/kiri/sockets/Ubuntu-20.04/docker.sock");
  assert.equal(kiri.gid, 1001);
  assert.equal(kiri.rootsPrefix, "/mnt/wsl/kiri/roots/Ubuntu-20.04");
  assert.equal(kiri.rootsPresent, true);
  assert.equal(kiri.layout, "kiri-legacy-roots");
  assert.equal(kiri.pathMapping, "roots");
  assert.equal(kiri.socketBindSource, kiri.socketPath);
  assert.equal(calls.length, 2);
  assert.equal(calls[0].distro, null);
});

test("WslHost.resolveKiri: missing socket, several distros and explicit --wsl-distro", async () => {
  const empty = new WslHost({
    runner: fakeRun(async (distro) =>
      distro === "kiri" ? { code: 1, signal: null, stdout: Buffer.alloc(0), stderr: Buffer.alloc(0) } : ok("Ubuntu-20.04\n"),
    ).run,
  });
  await assert.rejects(() => empty.resolveKiri({}), /no Kiri Docker socket found/);

  const several = new WslHost({ runner: fakeRun(async () => ok("Ubuntu-20.04\nalpha\nbeta\n")).run });
  await assert.rejects(() => several.resolveKiri({}), /several WSL distros \(alpha, beta\)/);

  const explicitRun = fakeRun(async (distro, argv) => {
    assert.equal(distro, "Fedora");
    assert.equal(argv[4], "/mnt/wsl/kiri/sockets/Fedora/docker.sock");
    return ok("/mnt/wsl/kiri/sockets/Fedora/docker.sock\n1002\nroots-missing\n");
  });
  const explicit = new WslHost({ runner: explicitRun.run });
  const kiri = await explicit.resolveKiri({ distro: "Fedora" });
  assert.equal(kiri.distro, "Fedora");
  assert.equal(kiri.socketPath, "/mnt/wsl/kiri/sockets/Fedora/docker.sock");
  assert.equal(kiri.gid, 1002);
  assert.equal(kiri.rootsPresent, false);
  assert.equal(kiri.layout, "kiri-legacy-roots");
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
    return ok("/custom/docker.sock\n1001\nroots-present\n");
  });
  const host = new WslHost({ runner: run });
  const kiri = await host.resolveKiri({ socket: "/custom/docker.sock" });
  assert.equal(kiri.socketPath, "/custom/docker.sock");
  assert.equal(kiri.distro, "Ubuntu-20.04");
  assert.equal(kiri.gid, 1001);
  assert.equal(kiri.layout, "kiri-legacy-roots");
  assert.equal(calls.length, 2);
});

test("WslHost.resolveKiri detects Kiri 0.3.4 /run/kiri/docker.sock with no roots mount", async () => {
  const { run, calls } = fakeRun(async (distro, argv) => {
    if (distro === null) {
      assert.match(argv[2], /\/run\/kiri\/docker\.sock/);
      return ok("kiri\n__LIMES_KIRI_NATIVE__\n");
    }
    assert.equal(distro, "kiri");
    return ok("/run/kiri/docker.sock\n0\nroots-missing\n");
  });
  const host = new WslHost({ runner: run });
  const kiri = await host.resolveKiri({});
  assert.equal(kiri.distro, "kiri");
  assert.equal(kiri.socketPath, "/run/kiri/docker.sock");
  assert.equal(kiri.gid, 0);
  assert.equal(kiri.rootsPresent, false);
  assert.equal(kiri.rootsPrefix, null);
  assert.equal(kiri.layout, "kiri-native");
  assert.equal(kiri.pathMapping, "identity");
  assert.equal(kiri.socketBindSource, "/run/kiri/docker.sock");
  assert.equal(kiri.pipePath, "\\\\.\\pipe\\kiri");
  assert.equal(calls.length, 2);
});

test("WslHost.resolveKiri probes the kiri distro when the default distro has no socket", async () => {
  const { run, calls } = fakeRun(async (distro, argv) => {
    if (distro === null) return ok("Ubuntu-22.04\n");
    if (distro === "kiri") {
      // First call is the probe script; the second is the resolve script with target=$4.
      if (String(argv?.[2] ?? "").includes("target=$4")) {
        return ok("/run/kiri/docker.sock\n0\nroots-missing\n");
      }
      return ok("__LIMES_KIRI_NATIVE__\n");
    }
    assert.fail(`unexpected distro ${distro}`);
  });
  const host = new WslHost({ runner: run });
  const kiri = await host.resolveKiri({});
  assert.equal(kiri.distro, "kiri");
  assert.equal(kiri.socketPath, "/run/kiri/docker.sock");
  assert.equal(kiri.layout, "kiri-native");
  assert.equal(calls[1].distro, "kiri", "the fallback probes the kiri distro by name");
});

test("WslHost.resolveKiri: explicit --wsl-distro still checks the native socket there", async () => {
  const { run } = fakeRun(async (distro) => {
    assert.equal(distro, "kiri");
    return ok("/run/kiri/docker.sock\n0\nroots-missing\n");
  });
  const host = new WslHost({ runner: run });
  const kiri = await host.resolveKiri({ distro: "kiri" });
  assert.equal(kiri.layout, "kiri-native");
  assert.equal(kiri.socketPath, "/run/kiri/docker.sock");
});

function fakePipeRequest({ statusCode = 200, chunks = [], error = null } = {}) {
  const calls = [];
  const request = (options, callback) => {
    calls.push(options);
    const req = new EventEmitter();
    req.written = Buffer.alloc(0);
    req.write = (chunk) => {
      req.written = Buffer.concat([req.written, Buffer.from(chunk)]);
    };
    req.end = () => {
      setImmediate(() => {
        if (error) {
          req.emit("error", error);
          return;
        }
        const response = new EventEmitter();
        response.statusCode = statusCode;
        callback(response);
        for (const chunk of chunks) response.emit("data", Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
        response.emit("end");
      });
    };
    req.destroy = () => req.emit("error", error ?? new Error("destroyed"));
    return req;
  };
  return { request, calls };
}

test("named-pipe transport speaks HTTP over \\\\.\\pipe\\kiri", async () => {
  const { request, calls } = fakePipeRequest({ chunks: [Buffer.from('{"ApiVersion":"1.48"}')] });
  const transport = createNamedPipeTransport({ request });
  assert.equal(transport.mode, "npipe");
  const response = await transport.request({
    method: "POST",
    path: "/containers/create?name=x",
    body: JSON.stringify({ Name: "x" }),
  });
  assert.equal(response.status, 200);
  assert.equal(response.body.toString("utf8"), '{"ApiVersion":"1.48"}');
  assert.equal(calls[0].socketPath, "\\\\.\\pipe\\kiri");
  assert.equal(calls[0].path, "/containers/create?name=x");
  assert.equal(calls[0].method, "POST");
  assert.equal(calls[0].headers["content-type"], "application/json");
  assert.equal(calls[0].headers["content-length"], String(Buffer.byteLength('{"Name":"x"}')));
});

test("named-pipe transport reports a missing pipe with the Kiri hint", async () => {
  const error = Object.assign(new Error("ENOENT"), { code: "ENOENT" });
  const { request } = fakePipeRequest({ error });
  const transport = createNamedPipeTransport({ request });
  await assert.rejects(
    () => transport.request({ method: "GET", path: "/version" }),
    (failure) => /\\\\\.\\pipe\\kiri/.test(failure.message) && /kiri engine start/.test(failure.message) && /ENOENT/.test(failure.message),
  );
});

test("createDockerTransport prefers the named pipe on Windows and falls back to curl", async () => {
  const okPipe = fakePipeRequest({ chunks: [Buffer.from("{}")] });
  const pipeHost = new WslHost({
    runner: fakeRun(async () => {
      throw new Error("WSL must not be consulted when the named pipe works");
    }).run,
  });
  const transport = await pipeHost.createDockerTransport("kiri", "/run/kiri/docker.sock", {
    platform: "win32",
    pipePath: "\\\\.\\pipe\\kiri",
    httpRequest: okPipe.request,
  });
  assert.equal(transport.mode, "npipe");

  const failingPipe = fakePipeRequest({ error: Object.assign(new Error("ENOENT"), { code: "ENOENT" }) });
  const curlRun = fakeRun(async (distro, argv) => {
    assert.deepEqual(argv, ["curl", "--version"]);
    return ok("curl 8.10.1\n");
  });
  const fallback = await new WslHost({ runner: curlRun.run }).createDockerTransport(
    "kiri",
    "/run/kiri/docker.sock",
    { platform: "win32", pipePath: "\\\\.\\pipe\\kiri", httpRequest: failingPipe.request },
  );
  assert.equal(fallback.mode, "curl");
  assert.equal(curlRun.calls.length, 1);
});

test("WslHost.wslpath/mkdir surface command failures", async () => {
  const okRun = fakeRun(async (distro, argv) => {
    if (argv[0] === "wslpath") return ok("/mnt/e/state\n");
    return ok("");
  });
  const host = new WslHost({ runner: okRun.run });
  assert.equal(await host.wslpath("d", "E:\\state"), "/mnt/e/state");
  await host.mkdir("d", "/mnt/e/state");
  assert.equal(typeof host.providerKeyStatus, "undefined", "no provider.key preflight remains");

  const failRun = fakeRun(async () => ({ code: 1, signal: null, stdout: Buffer.alloc(0), stderr: Buffer.from("nope") }));
  const failing = new WslHost({ runner: failRun.run });
  await assert.rejects(() => failing.mkdir("d", "/x"), /could not create directory/);
  await assert.rejects(() => failing.wslpath("d", "E:\\x"), /wslpath could not convert/);
});
