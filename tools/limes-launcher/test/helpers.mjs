import { CONSOLE_LABELS } from "../lib/docker.mjs";

export function consoleLabels(extra = {}) {
  return { ...CONSOLE_LABELS, ...extra };
}

export function makeContainer({
  id = "a".repeat(64),
  name = "/limes-console",
  labels = consoleLabels(),
  running = true,
  status = running ? "running" : "exited",
  exitCode = 0,
  image = "limes-console:dev",
  port = 18991,
  ports = true,
} = {}) {
  const portKey = "18991/tcp";
  const bindings = ports && port ? [{ HostIp: "127.0.0.1", HostPort: String(port) }] : [];
  return {
    Id: id,
    Name: name,
    Config: { Image: image, Labels: { ...labels } },
    State: { Running: running, Status: status, ExitCode: exitCode },
    HostConfig: { PortBindings: { [portKey]: bindings } },
    NetworkSettings: { Ports: { [portKey]: bindings } },
  };
}

// In-memory stand-in for the DockerClient methods the commands use. It records
// every call, so tests can assert ordering, arguments and cleanup.
export class FakeDocker {
  constructor({ image = { Id: "image-id" }, containers = [], logs = "", stateAfterStart = null, startError = null, createError = null } = {}) {
    this.image = image;
    this.logsText = logs;
    this.stateAfterStart = stateAfterStart;
    this.startError = startError;
    this.createError = createError;
    this.calls = [];
    this.containers = new Map();
    this.networks = new Map();
    this.nextId = "b".repeat(64);
    for (const container of containers) this.add(container);
  }

  add(container) {
    this.containers.set(container.Id, container);
    this.containers.set(String(container.Name).replace(/^\//, ""), container);
  }

  drop(container) {
    this.containers.delete(container.Id);
    this.containers.delete(String(container.Name).replace(/^\//, ""));
  }

  byId(id) {
    return this.containers.get(id) ?? null;
  }

  names(call) {
    return this.calls.map((entry) => entry.name);
  }

  async inspectNetwork(name) {
    this.calls.push({ name: "inspectNetwork", args: [name] });
    return this.networks.get(name) ?? null;
  }

  async createNetwork(name) {
    this.calls.push({ name: "createNetwork", args: [name] });
    const network = { Name: name, Labels: { "limes/console-network": "limes-launcher" } };
    this.networks.set(name, network);
    return { Id: "network-" + name };
  }

  async inspectImage(image) {
    this.calls.push({ name: "inspectImage", args: [image] });
    return this.image;
  }

  async inspectContainer(ref) {
    this.calls.push({ name: "inspectContainer", args: [ref] });
    return this.containers.get(ref) ?? null;
  }

  async createContainer(name, body) {
    this.calls.push({ name: "createContainer", args: [name, body] });
    if (this.createError) throw this.createError;
    const id = this.nextId;
    this.nextId = "c".repeat(64);
    this.add({
      Id: id,
      Name: "/" + name,
      Config: { Image: body.Image, Labels: { ...(body.Labels ?? {}) } },
      State: { Running: false, Status: "created", ExitCode: 0 },
      HostConfig: { PortBindings: body.HostConfig?.PortBindings ?? {} },
      NetworkSettings: { Ports: {} },
    });
    return id;
  }

  async startContainer(id) {
    this.calls.push({ name: "startContainer", args: [id] });
    if (this.startError) throw this.startError;
    const container = this.byId(id);
    if (!container) throw new Error("fake: no such container " + id);
    const next = this.stateAfterStart ?? { Running: true, Status: "running", ExitCode: 0 };
    container.State = { ...container.State, ...next };
  }

  async stopContainer(id, timeoutSeconds) {
    this.calls.push({ name: "stopContainer", args: [id, timeoutSeconds] });
    const container = this.byId(id);
    if (container) container.State = { Running: false, Status: "exited", ExitCode: 0 };
  }

  async removeContainer(id, options = {}) {
    this.calls.push({ name: "removeContainer", args: [id, options] });
    const container = this.byId(id);
    if (container) this.drop(container);
  }

  async logs(id, options = {}) {
    this.calls.push({ name: "logs", args: [id, options] });
    return this.logsText;
  }
}

export function collector() {
  const lines = [];
  const fn = (line) => lines.push(line);
  fn.lines = lines;
  fn.text = () => lines.join("\n");
  return fn;
}

export const TOKEN = "a1".repeat(32);
