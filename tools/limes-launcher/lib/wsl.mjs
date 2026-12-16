// Everything that crosses the Windows -> WSL -> Kiri-socket boundary.
//
// wsl.exe is always called with --exec: that passes the argument vector straight
// to execve without the default Linux shell re-parsing it. The plain `--`
// form joins arguments into a shell command line and breaks on quotes/spaces.

import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { LauncherError } from "./errors.mjs";

const STATUS_MARKER_PREFIX = "__LIMES_LAUNCHER_HTTP_";

export function runProcess(file, args, { input, timeoutMs = 90_000, env } = {}) {
  return new Promise((resolve, reject) => {
    let child;
    try {
      child = spawn(file, args, { stdio: ["pipe", "pipe", "pipe"], windowsHide: true, env });
    } catch (error) {
      reject(error);
      return;
    }
    const stdout = [];
    const stderr = [];
    let settled = false;
    let timer = null;
    const settle = (fn, value) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      fn(value);
    };
    timer = setTimeout(() => {
      try {
        child.kill();
      } catch {
        // ignore
      }
      settle(reject, new LauncherError(`${file} did not finish within ${Math.ceil(timeoutMs / 1000)}s`));
    }, Math.max(1, timeoutMs));
    child.stdout.on("data", (chunk) => stdout.push(chunk));
    child.stderr.on("data", (chunk) => stderr.push(chunk));
    child.stdin.on("error", () => {
      // The child may exit before reading stdin (missing tool, early error).
    });
    child.on("error", (error) => settle(reject, error));
    child.on("close", (code, signal) => {
      settle(resolve, {
        code: code ?? -1,
        signal,
        stdout: Buffer.concat(stdout),
        stderr: Buffer.concat(stderr),
      });
    });
    try {
      child.stdin.end(input === undefined ? undefined : input);
    } catch {
      // ignore
    }
  });
}

// wsl.exe itself prints UTF-16LE for its own diagnostics and UTF-8 for the
// Linux command's output. Detect NUL bytes instead of assuming one encoding.
export function decodeWslText(buffer) {
  if (!buffer || buffer.length === 0) return "";
  let zeros = 0;
  for (let i = 0; i < Math.min(buffer.length, 512); i += 1) {
    if (buffer[i] === 0) zeros += 1;
  }
  const text = zeros > 10 ? buffer.toString("utf16le") : buffer.toString("utf8");
  return text.replace(/^\uFEFF/, "").replaceAll("\u0000", "").trim();
}

export function describeWslFailure(result) {
  const detail = decodeWslText(result.stderr) || decodeWslText(result.stdout);
  if (detail) return `exit ${result.code}: ${detail}`;
  return result.signal ? `signal ${result.signal}` : `exit ${result.code}`;
}

export async function runWsl(distro, argv, options = {}) {
  const args = [];
  if (distro) args.push("-d", distro);
  args.push("--exec", ...argv);
  try {
    return await runProcess("wsl.exe", args, { ...options, timeoutMs: options.timeoutMs ?? 90_000 });
  } catch (error) {
    if (error && error.code === "ENOENT") {
      throw new LauncherError(
        "wsl.exe was not found on PATH. This entry needs Windows Subsystem for Linux (WSL2) with Kiri running.",
        { cause: error },
      );
    }
    throw error;
  }
}

const PYTHON_TRANSPORT = [
  "import sys, socket, http.client",
  "sock_path, method, path, timeout = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4])",
  "body = sys.stdin.buffer.read()",
  "s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)",
  "s.settimeout(timeout)",
  "try:",
  "    s.connect(sock_path)",
  "except OSError as exc:",
  "    sys.stderr.write('connect %s: %s\\n' % (sock_path, exc))",
  "    sys.exit(7)",
  "conn = http.client.HTTPConnection('localhost', timeout=timeout)",
  "conn.sock = s",
  "headers = {}",
  "if body:",
  "    headers['Content-Type'] = 'application/json'",
  "try:",
  "    conn.request(method, path, body=body if body else None, headers=headers)",
  "    response = conn.getresponse()",
  "    data = response.read()",
  "    code = response.status",
  "finally:",
  "    conn.close()",
  "sys.stdout.buffer.write(('%d\\n' % code).encode('ascii'))",
  "sys.stdout.buffer.write(data)",
  "sys.stdout.buffer.flush()",
].join("\n");

function transportFailure(tool, result, socketPath) {
  const detail = decodeWslText(result.stderr) || decodeWslText(result.stdout) || `exit ${result.code}`;
  const hint = result.code === 7 || result.code === 28 ? " Is Kiri running? Try `kiri engine start`." : "";
  return new LauncherError(
    `could not reach the Kiri Docker API at ${socketPath} via ${tool} in WSL (${detail}).${hint}`,
  );
}

export function createCurlTransport({ distro, socketPath, run }) {
  return {
    mode: "curl",
    async request({ method, path, body, timeoutMs = 60_000 }) {
      const marker = STATUS_MARKER_PREFIX + randomBytes(8).toString("hex") + "__";
      const args = [
        "curl",
        "-sS",
        "--max-time",
        String(Math.max(1, Math.ceil(timeoutMs / 1000))),
        "--unix-socket",
        socketPath,
        "-X",
        method,
        "-w",
        marker + ":%{http_code}",
        "http://localhost" + path,
      ];
      let input;
      if (body !== undefined) {
        args.push("-H", "Content-Type: application/json", "--data-binary", "@-");
        input = typeof body === "string" || Buffer.isBuffer(body) ? body : JSON.stringify(body);
      }
      const result = await run(distro, args, { input, timeoutMs: timeoutMs + 5000 });
      if (result.code !== 0) throw transportFailure("curl", result, socketPath);
      const at = result.stdout.lastIndexOf(marker);
      if (at < 0) {
        throw new LauncherError(
          `unexpected reply from curl in WSL while calling ${method} ${path} (no status marker).`,
        );
      }
      const status = Number(result.stdout.subarray(at + marker.length + 1).toString("utf8").trim());
      if (!Number.isInteger(status)) throw new LauncherError(`unexpected HTTP status from curl while calling ${method} ${path}`);
      return { status, body: result.stdout.subarray(0, at) };
    },
  };
}

export function createPythonTransport({ distro, socketPath, run }) {
  return {
    mode: "python3",
    async request({ method, path, body, timeoutMs = 60_000 }) {
      const seconds = Math.max(1, Math.ceil(timeoutMs / 1000));
      const input = body === undefined ? Buffer.alloc(0) : Buffer.isBuffer(body) ? body : Buffer.from(body);
      const result = await run(
        distro,
        ["python3", "-c", PYTHON_TRANSPORT, socketPath, method, path, String(seconds)],
        { input, timeoutMs: timeoutMs + 5000 },
      );
      if (result.code !== 0) throw transportFailure("python3", result, socketPath);
      const newline = result.stdout.indexOf(0x0a);
      if (newline < 0) {
        throw new LauncherError(`unexpected reply from python3 in WSL while calling ${method} ${path}`);
      }
      const status = Number(result.stdout.subarray(0, newline).toString("utf8").trim());
      if (!Number.isInteger(status)) throw new LauncherError(`unexpected HTTP status from python3 while calling ${method} ${path}`);
      return { status, body: result.stdout.subarray(newline + 1) };
    },
  };
}

export class WslHost {
  constructor({ runner = runWsl } = {}) {
    this.runner = runner;
  }

  run(distro, argv, options) {
    return this.runner(distro, argv, options);
  }

  // Run in the default WSL distro and report its name plus every Kiri socket
  // directory visible under the shared /mnt/wsl mount.
  async probeSockets() {
    const script =
      'printf "%s\\n" "${WSL_DISTRO_NAME:-}"; ' +
      "for d in /mnt/wsl/kiri/sockets/*; do " +
      'if [ -S "$d/docker.sock" ]; then basename "$d"; fi; done; exit 0';
    const result = await this.run(null, ["sh", "-c", script]);
    if (result.code !== 0) {
      throw new LauncherError(
        `could not probe WSL for Kiri sockets (${describeWslFailure(result)}). Is WSL set up with a default distro? Pass --wsl-distro <name> to choose one.`,
      );
    }
    const lines = result.stdout.toString("utf8").split(/\r?\n/);
    return {
      defaultDistro: (lines[0] ?? "").trim() || null,
      socketDirs: lines.slice(1).map((s) => s.trim()).filter(Boolean),
    };
  }

  async resolveKiri({ distro = null, socket = null } = {}) {
    let defaultDistro = null;
    let socketDirs = [];
    let chosen = distro;
    if (!chosen) {
      const probed = await this.probeSockets();
      defaultDistro = probed.defaultDistro;
      socketDirs = probed.socketDirs;
      if (socket) {
        // An explicit --socket is authoritative: use the default distro even
        // when the standard socket directories are absent.
        chosen = defaultDistro ?? socketDirs[0] ?? null;
        if (!chosen) {
          throw new LauncherError(
            "--socket was given, but the default WSL distro could not be determined; pass --wsl-distro <name> as well.",
          );
        }
      } else if (defaultDistro && socketDirs.includes(defaultDistro)) chosen = defaultDistro;
      else if (socketDirs.length === 1) chosen = socketDirs[0];
      else if (socketDirs.length === 0) {
        throw new LauncherError(
          `no Kiri Docker socket found (default WSL distro: ${defaultDistro ?? "unknown"}; looked for /mnt/wsl/kiri/sockets/*/docker.sock inside WSL). Start Kiri (for example \`kiri engine start\`) and retry, or pass --wsl-distro <name>.`,
        );
      } else {
        throw new LauncherError(
          `Kiri sockets exist for several WSL distros (${socketDirs.join(", ")}) and the default distro is ${defaultDistro ?? "unknown"}; pass --wsl-distro <name>.`,
        );
      }
    }
    const socketPath = socket || `/mnt/wsl/kiri/sockets/${chosen}/docker.sock`;
    if (!socketPath.startsWith("/")) {
      throw new LauncherError(`--socket must be an absolute path inside WSL, got "${socketPath}".`);
    }
    const rootsPrefix = `/mnt/wsl/kiri/roots/${chosen}`;
    const script =
      'gid=$(stat -c %g "$1" 2>/dev/null) || { echo missing; exit 3; }; ' +
      'printf "%s\\n" "$gid"; ' +
      'if [ -d "$2" ]; then echo roots-present; else echo roots-missing; fi';
    const result = await this.run(chosen, ["sh", "-c", script, "sh", socketPath, rootsPrefix]);
    if (result.code === 3) {
      throw new LauncherError(
        `Kiri Docker socket is missing at ${socketPath} in WSL distro "${chosen}". Is Kiri running? Try \`kiri engine start\`, or pass --wsl-distro / --socket.`,
      );
    }
    if (result.code !== 0) {
      throw new LauncherError(
        `could not check the Kiri socket in WSL distro "${chosen}" (${describeWslFailure(result)}).`,
      );
    }
    const lines = result.stdout.toString("utf8").trim().split(/\r?\n/);
    const gid = Number(lines[0]);
    if (!Number.isInteger(gid) || gid < 0) {
      throw new LauncherError(`could not read the group id of Kiri socket ${socketPath} in WSL distro "${chosen}".`);
    }
    return {
      distro: chosen,
      socketPath,
      gid,
      rootsPrefix,
      rootsPresent: lines[1] === "roots-present",
      defaultDistro,
      socketDirs,
    };
  }

  async wslpath(distro, windowsPath) {
    const result = await this.run(distro, ["wslpath", "-u", windowsPath]);
    if (result.code !== 0) {
      throw new LauncherError(
        `wslpath could not convert "${windowsPath}" in WSL distro "${distro}" (${describeWslFailure(result)}).`,
      );
    }
    const converted = result.stdout.toString("utf8").trim();
    if (!converted.startsWith("/")) {
      throw new LauncherError(`wslpath returned an unexpected path for "${windowsPath}": "${converted}".`);
    }
    return converted;
  }

  async mkdir(distro, wslPath) {
    const result = await this.run(distro, ["mkdir", "-p", wslPath]);
    if (result.code !== 0) {
      throw new LauncherError(
        `could not create directory ${wslPath} in WSL distro "${distro}" (${describeWslFailure(result)}).`,
      );
    }
  }

  // "ok" | "missing" | "empty" | "notfile"
  async providerKeyStatus(distro, keyWslPath) {
    const script =
      'if [ ! -e "$1" ]; then echo missing; ' +
      'elif [ ! -f "$1" ]; then echo notfile; ' +
      'elif [ ! -s "$1" ]; then echo empty; ' +
      "else echo ok; fi";
    const result = await this.run(distro, ["sh", "-c", script, "sh", keyWslPath]);
    if (result.code !== 0) {
      throw new LauncherError(
        `could not check provider.key at ${keyWslPath} in WSL distro "${distro}" (${describeWslFailure(result)}).`,
      );
    }
    const status = result.stdout.toString("utf8").trim();
    if (!["ok", "missing", "empty", "notfile"].includes(status)) {
      throw new LauncherError(`unexpected reply while checking provider.key at ${keyWslPath} in WSL: "${status}".`);
    }
    return status;
  }

  async createDockerTransport(distro, socketPath) {
    const curl = await this.run(distro, ["curl", "--version"]);
    let mode = null;
    if (curl.code === 0 && curl.stdout.toString("utf8").includes("curl")) {
      mode = "curl";
    } else {
      const python = await this.run(distro, ["python3", "--version"]);
      const version = python.stdout.toString("utf8") + python.stderr.toString("utf8");
      if (python.code === 0 && /Python 3\./.test(version)) mode = "python3";
    }
    if (!mode) {
      throw new LauncherError(
        `WSL distro "${distro}" has neither curl nor Python 3, which the host entry uses to reach the Kiri Docker socket. Install one in that distro (for example: sudo apt-get install curl) and retry.`,
      );
    }
    const run = (d, argv, options) => this.runner(d, argv, options);
    return mode === "curl"
      ? createCurlTransport({ distro, socketPath, run })
      : createPythonTransport({ distro, socketPath, run });
  }
}
