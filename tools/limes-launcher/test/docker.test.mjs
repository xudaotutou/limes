import test from "node:test";
import assert from "node:assert/strict";
import {
  CONSOLE_LABELS,
  CONSOLE_RESTART_DEFAULT,
  DockerClient,
  TOOLHOST_CONTAINER_NAME_DEFAULT,
  TOOLHOST_LABELS,
  buildConsoleEnv,
  buildCreateBody,
  demuxDockerLogs,
  parseRestartPolicy,
  ownedConsoleLabelsProblem,
  ownedToolhostLabelsProblem,
  publishedHostPort,
  redactSecret,
  shortId,
} from "../lib/docker.mjs";
import { DockerApiError } from "../lib/errors.mjs";

const token = "0f".repeat(32);
const base = {
  image: "limes-console:dev",
  token,
  hostState: "/mnt/c/Users/tester/.limes",
  hostConfig: "/mnt/c/Users/tester/AppData/Roaming/limes",
  socketPath: "/mnt/wsl/kiri/sockets/Ubuntu-20.04/docker.sock",
  socketGid: 1001,
  sessionImage: "limes:dev",
  hostPort: 19100,
};

test("buildCreateBody: env, labels, binds, socket group and loopback port", () => {
  const body = buildCreateBody(base);
  assert.equal(body.Image, "limes-console:dev");
  assert.equal(body.Cmd, undefined, "the image entrypoint must not be overridden");
  assert.equal(body.User, undefined, "the image USER 1000 must stay in force");
  assert.deepEqual(body.Labels, CONSOLE_LABELS);
  assert.deepEqual(body.HostConfig.Binds, [
    "/mnt/c/Users/tester/.limes:/state:rw",
    "/mnt/c/Users/tester/AppData/Roaming/limes:/config:ro",
    "/mnt/c/Users/tester/AppData/Roaming/limes/secrets:/config/secrets:rw",
    "/mnt/wsl/kiri/sockets/Ubuntu-20.04/docker.sock:/var/run/docker.sock:ro",
  ]);
  assert.deepEqual(body.HostConfig.GroupAdd, ["1001", "0"]);
  // The console is the one long-running service in the Kiri stack; sessions stay one-shot.
  assert.deepEqual(body.HostConfig.RestartPolicy, { Name: "unless-stopped" });
  assert.equal(body.HostConfig.NetworkMode, "limes-console-net");
  assert.deepEqual(body.NetworkingConfig, {
    EndpointsConfig: { "limes-console-net": { Aliases: ["limes-console"] } },
  });
  assert.deepEqual(body.HostConfig.PortBindings, {
    "18991/tcp": [{ HostIp: "127.0.0.1", HostPort: "19100" }],
  });
  assert.deepEqual(body.ExposedPorts, { "18991/tcp": {} });

  const env = body.Env;
  assert.equal(env.length, 17);
  for (const expected of [
    "LIMES_HOME=/state",
    "LIMES_UI_DIST=/ui",
    "LIMES_CONSOLE_LISTEN=0.0.0.0:18991",
    "LIMES_CONSOLE_TOKEN=" + token,
    "LIMES_LAUNCHER=socket",
    "LIMES_LAUNCHER_PROFILE=kiri",
    "LIMES_LAUNCHER_SOCKET=/var/run/docker.sock",
    "LIMES_LAUNCHER_HOST_HOME=/mnt/c/Users/tester/.limes",
    "LIMES_LAUNCHER_PROVIDER_LEASE=1",
    "LIMES_CONSOLE_CONFIG_DIR=/config",
    "LIMES_CONSOLE_SECRETS_DIR=/config/secrets",
    "LIMES_TOOLHOST_IMAGE=limes-toolhost:dev",
    "LIMES_LAUNCHER_IMAGE=limes:dev",
    "LIMES_LAUNCHER_NETWORK=limes-console-net",
    "LIMES_LAUNCHER_MCP_INTERNAL_URL=http://limes-console:18991",
    "LIMES_AUDIT_FILE=/state/audit/usage.jsonl",
    "LIMES_LAUNCHER_SELINUX=off",
  ]) {
    assert.ok(env.includes(expected), "missing env " + expected);
  }
  // No provider.key path is handed to the console: providers are leased from the console
  // registry and the gateway; the person configures them in the console.
  assert.equal(env.some((line) => line.startsWith("LIMES_PROVIDER_KEY_FILE=")), false);
  // The person label is optional; absent leaves the console's own `person` default.
  assert.equal(env.some((line) => line.startsWith("LIMES_PERSON_LABEL=")), false);
  assert.equal(env.filter((x) => x.includes(token)).length, 1, "token appears in exactly one env var");
  assert.equal(buildConsoleEnv({ token, hostHome: base.hostState, sessionImage: base.sessionImage }).length, 17);
  const withApi = buildCreateBody({ ...base, apiBase: "http://host.docker.internal:3425/v1", apiStyle: "openai" });
  assert.ok(withApi.Env.includes("LIMES_LAUNCHER_API_BASE=http://host.docker.internal:3425/v1"));
  assert.ok(withApi.Env.includes("LIMES_LAUNCHER_API_STYLE=openai"));
  assert.equal(withApi.Env.length, 19);
  const personalised = buildCreateBody({
    ...base,
    personLabel: "alice",
    toolhostImage: "ghcr.io/xudaotutou/limes-toolhost:0.21.2",
  });
  assert.ok(personalised.Env.includes("LIMES_PERSON_LABEL=alice"));
  assert.ok(personalised.Env.includes("LIMES_TOOLHOST_IMAGE=ghcr.io/xudaotutou/limes-toolhost:0.21.2"));
  assert.equal(personalised.Env.length, 18);
  assert.throws(() => buildCreateBody({ ...base, socketGid: -1 }), /invalid Docker socket group id/);
  assert.throws(() => buildCreateBody({ ...base, personLabel: "   " }), /person label/);
  assert.throws(() => buildCreateBody({ ...base, toolhostImage: "" }), /toolhost image/);
});

test("buildCreateBody: restart policy is explicit, validated and defaults to unless-stopped", () => {
  assert.equal(CONSOLE_RESTART_DEFAULT, "unless-stopped");
  assert.deepEqual(parseRestartPolicy("unless-stopped"), { Name: "unless-stopped" });
  assert.deepEqual(parseRestartPolicy("no"), { Name: "no" });
  assert.deepEqual(parseRestartPolicy("always"), { Name: "always" });
  assert.deepEqual(parseRestartPolicy("on-failure"), { Name: "on-failure" });
  assert.deepEqual(parseRestartPolicy("on-failure:3"), { Name: "on-failure", MaximumRetryCount: 3 });
  for (const bad of ["sometimes", "on-failure:0", "on-failure:-1", "on-failure:abc", "", "no; rm -rf /"]) {
    assert.throws(() => parseRestartPolicy(bad), /invalid restart policy/);
  }
  assert.deepEqual(buildCreateBody({ ...base, restart: "no" }).HostConfig.RestartPolicy, { Name: "no" });
  assert.deepEqual(buildCreateBody({ ...base, restart: "on-failure:3" }).HostConfig.RestartPolicy, {
    Name: "on-failure",
    MaximumRetryCount: 3,
  });
  assert.throws(() => buildCreateBody({ ...base, restart: "sometimes" }), /invalid restart policy/);
});

test("labels: ownership needs all three exact labels", () => {
  assert.equal(ownedConsoleLabelsProblem({ ...CONSOLE_LABELS }), null);
  assert.match(ownedConsoleLabelsProblem(undefined), /no labels/);
  assert.match(ownedConsoleLabelsProblem({}), /does not carry/);
  assert.match(ownedConsoleLabelsProblem({ ...CONSOLE_LABELS, "limes/console-role": "other" }), /limes\/console-role=console/);
  assert.match(ownedConsoleLabelsProblem({ ...CONSOLE_LABELS, "limes/console-managed-by": "someone" }), /limes\/console-managed-by=limes-launcher/);
  // Session labels are not console-ownership labels.
  assert.notEqual(
    ownedConsoleLabelsProblem({
      "app.kubernetes.io/name": "limes",
      "limes/managed-by": "console",
      "limes/session": "abc",
    }),
    null,
  );
});

test("toolhost ownership: exact console-managed labels, never a console/session/foreign container", () => {
  assert.equal(TOOLHOST_CONTAINER_NAME_DEFAULT, "limes-toolhost");
  assert.deepEqual(TOOLHOST_LABELS, {
    "app.kubernetes.io/name": "limes",
    "limes/console-managed-by": "limes-console",
    "limes/console-role": "toolhost",
  });
  assert.equal(ownedToolhostLabelsProblem({ ...TOOLHOST_LABELS }), null);
  // The console container itself carries different ownership labels.
  assert.match(ownedToolhostLabelsProblem({ ...CONSOLE_LABELS }), /console-managed-by=limes-console/);
  assert.match(ownedToolhostLabelsProblem({ ...CONSOLE_LABELS }), /console-role=toolhost/);
  // A session container is not a toolhost.
  assert.match(
    ownedToolhostLabelsProblem({
      "app.kubernetes.io/name": "limes",
      "limes/managed-by": "console",
      "limes/session": "abc",
    }),
    /console-managed-by=limes-console/,
  );
  // One wrong label is enough to make it foreign.
  assert.match(
    ownedToolhostLabelsProblem({ ...TOOLHOST_LABELS, "limes/console-role": "console" }),
    /console-role=toolhost/,
  );
  assert.match(ownedToolhostLabelsProblem(undefined), /no labels/);
  assert.match(ownedToolhostLabelsProblem({}), /does not carry/);
  assert.match(ownedToolhostLabelsProblem([]), /no labels/);
});

test("publishedHostPort reads NetworkSettings, then HostConfig, loopback first", () => {
  assert.equal(
    publishedHostPort({ NetworkSettings: { Ports: { "18991/tcp": [{ HostIp: "127.0.0.1", HostPort: "19001" }] } } }),
    19001,
  );
  assert.equal(
    publishedHostPort({ NetworkSettings: { Ports: {} }, HostConfig: { PortBindings: { "18991/tcp": [{ HostIp: "", HostPort: "19002" }] } } }),
    19002,
  );
  assert.equal(
    publishedHostPort({ NetworkSettings: { Ports: { "18991/tcp": [{ HostIp: "0.0.0.0", HostPort: "19003" }, { HostIp: "127.0.0.1", HostPort: "19004" }] } } }),
    19004,
  );
  assert.equal(publishedHostPort({}), null);
  assert.equal(publishedHostPort({ NetworkSettings: { Ports: { "80/tcp": [{ HostPort: "80" }] } } }), null);
});

test("redaction and short ids", () => {
  assert.equal(redactSecret("before " + token + " after", token), "before [redacted] after");
  assert.equal(redactSecret("before " + token, token).includes(token), false);
  assert.equal(redactSecret("text", ""), "text");
  assert.equal(shortId("sha256:abcdef0123456789"), "abcdef012345");
  assert.equal(shortId("1234567890abcdef"), "1234567890ab");
});

function frame(stream, text) {
  const payload = Buffer.from(text, "utf8");
  const header = Buffer.alloc(8);
  header[0] = stream;
  header.writeUInt32BE(payload.length, 4);
  return Buffer.concat([header, payload]);
}

test("demuxDockerLogs handles frames, plain text and empty input", () => {
  const frames = Buffer.concat([frame(1, "hello\n"), frame(2, "a warning\n")]);
  assert.equal(demuxDockerLogs(frames), "hello\na warning\n");
  assert.equal(demuxDockerLogs(Buffer.from("plain text without headers")), "plain text without headers");
  assert.equal(demuxDockerLogs(Buffer.alloc(0)), "");
  assert.equal(demuxDockerLogs(Buffer.from([1, 2, 3])), "\u0001\u0002\u0003");
});

function fakeTransport(responses) {
  const calls = [];
  const queue = [...responses];
  return {
    calls,
    async request(request) {
      calls.push(request);
      const next = queue.shift();
      if (!next) throw new Error("unexpected extra request: " + request.method + " " + request.path);
      return { status: next.status, body: Buffer.from(next.body ?? "", "utf8") };
    },
  };
}

test("DockerClient: paths, encoding, statuses and JSON errors", async () => {
  const transport = fakeTransport([
    { status: 404, body: '{"message":"No such image"}' },
    { status: 200, body: JSON.stringify({ Id: "sha256:abc" }) },
    { status: 500, body: '{"message":"boom"}' },
    { status: 200, body: JSON.stringify({ Id: "conv", Config: { Labels: { a: "b" } } }) },
    { status: 404, body: '{"message":"gone"}' },
    { status: 201, body: '{"Id":"created-id"}' },
    { status: 204, body: "" },
    { status: 304, body: "" },
    { status: 204, body: "" },
    { status: 404, body: '{"message":"gone"}' },
  ]);
  const client = new DockerClient(transport);
  assert.equal(await client.inspectImage("ghcr.io/x/limes-console:dev"), null);
  assert.equal(transport.calls[0].method, "GET");
  assert.equal(transport.calls[0].path, "/images/ghcr.io%2Fx%2Flimes-console%3Adev/json");

  assert.deepEqual(await client.inspectImage("limes-console:dev"), { Id: "sha256:abc" });
  await assert.rejects(() => client.inspectImage("other:1"), (error) => {
    assert.ok(error instanceof DockerApiError);
    assert.match(error.message, /inspect image "other:1" failed with HTTP 500: boom/);
    return true;
  });
  const inspected = await client.inspectContainer("limes-console");
  assert.equal(inspected.Config.Labels.a, "b");
  assert.equal(transport.calls[3].path, "/containers/limes-console/json");
  assert.equal(await client.inspectContainer("missing"), null);

  const created = await client.createContainer("limes-console", { Image: "x" });
  assert.equal(created, "created-id");
  assert.deepEqual(transport.calls[5], {
    method: "POST",
    path: "/containers/create?name=limes-console",
    body: JSON.stringify({ Image: "x" }),
    timeoutMs: undefined,
  });
  await client.startContainer("created-id"); // 204
  await client.startContainer("created-id"); // 304 already started is accepted
  await client.stopContainer("created-id", 10);
  assert.equal(transport.calls[8].path, "/containers/created-id/stop?t=10");
  await client.removeContainer("created-id", { force: true }); // 404 tolerated
  assert.equal(transport.calls[9].method, "DELETE");
  assert.equal(transport.calls[9].path, "/containers/created-id?force=1");
});

test("DockerClient: logs are demuxed and tail-limited", async () => {
  const body = Buffer.concat([frame(1, "one\n"), frame(2, "two\n")]);
  const transport = {
    calls: [],
    async request(request) {
      this.calls.push(request);
      return { status: 200, body };
    },
  };
  const client = new DockerClient(transport);
  assert.equal(await client.logs("cid", { tail: 40 }), "one\ntwo\n");
  assert.equal(transport.calls[0].path, "/containers/cid/logs?stdout=1&stderr=1&tail=40");
});
