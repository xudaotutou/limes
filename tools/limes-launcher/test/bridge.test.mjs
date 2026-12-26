// P2 local host bridge protocol and lifecycle tests (ADR 0034 section 2/4).
//
// Everything here is offline and uses temporary directories, injected pickers and
// loopback sockets only. The last group spawns real detached `bridge` children with a
// scripted host picker command.

import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import fsp from "node:fs/promises";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { spawn, spawnSync } from "node:child_process";
import { EventEmitter } from "node:events";

import {
  BRIDGE_SERVICE,
  DEFAULT_LIMITS,
  MAX_GRANTS,
  MAX_PLAN_PATHS,
  MAX_SKIPPED_ENTRIES,
  PICKER_UNAVAILABLE_LINUX,
  PICKER_UNAVAILABLE_WINDOWS,
  WINDOWS_PICKER_SCRIPT,
  BridgeError,
  bearerTokenMatches,
  buildWindowsPickerInvocation,
  createBridge,
  createBridgeHandler,
  dirSkipReason,
  filterHostEnv,
  isAllowedHostHeader,
  isBuildDirName,
  isSecretDirName,
  isSecretFileName,
  isVcsDirName,
  normalizeOrigin,
  parseOriginList,
  pickerEnv,
  resolveBridgeLimits,
  resolveOrigins,
  resolvePickerDescriptor,
  runPicker,
  secretFileReason,
  sha256Hex,
  validateRelPath,
  walkFolder,
} from "../lib/bridge.mjs";
import {
  BRIDGE_START_TIMEOUT_MS,
  LAUNCHER_ENTRY,
  bridgeChildEnv,
  bridgeStateFileFor,
  buildBridgeSpawnSpec,
  isBridgeToken,
  probeBridgeHealth,
  readBridgeState,
  removeBridgeState,
  runBridgeCommand,
  spawnBridgeProcess,
  startHostBridge,
  stopHostBridge,
  writeBridgeState,
} from "../lib/bridge-main.mjs";

const TOKEN = "ab".repeat(32);
const WRONG_TOKEN = "cd".repeat(32);
const AGENT = "http://127.0.0.1:18991";
const WINDOWS = process.platform === "win32";

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

function tmpDir(t, prefix = "limes-bridge-") {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

function writeFile(root, rel, content) {
  const target = path.join(root, ...rel.split("/"));
  fs.mkdirSync(path.dirname(target), { recursive: true });
  fs.writeFileSync(target, content);
  return target;
}

function trySymlink(t, target, link, type) {
  try {
    fs.symlinkSync(target, link, type);
    return true;
  } catch (error) {
    t.skip(`symlinks unavailable on this host (${error.code})`);
    return false;
  }
}

// POSIX-only suites (Unix sockets, shell picker scripts, SIGTERM semantics) skip
// explicitly on Windows instead of failing with a platform-shaped error.
function skipOnWindows(t, reason) {
  if (!WINDOWS) return false;
  t.skip(reason);
  return true;
}

// Deterministic child-process stand-in for runPicker's injected spawn. No real
// picker (PowerShell, osascript, zenity) is ever started by these tests.
function scriptedSpawn({ stdout = "", stderr = "", code = 0, neverClose = false } = {}) {
  return () => {
    const child = new EventEmitter();
    child.stdout = new EventEmitter();
    child.stderr = new EventEmitter();
    child.kill = () => {};
    if (!neverClose) {
      queueMicrotask(() => {
        if (stdout) child.stdout.emit("data", Buffer.from(stdout));
        if (stderr) child.stderr.emit("data", Buffer.from(stderr));
        child.emit("close", code, null);
      });
    }
    return child;
  };
}

function enoentSpawn() {
  const error = Object.assign(new Error("spawn ENOENT"), { code: "ENOENT" });
  return () => {
    throw error;
  };
}

// Windows has ACLs, not POSIX mode bits; 0600 is a POSIX-host assertion.
function assertStateFileMode(filePath) {
  if (WINDOWS) return;
  assert.equal(fs.statSync(filePath).mode & 0o777, 0o600);
}

function request(baseUrl, { method = "GET", path: reqPath = "/", headers = {}, body = null } = {}) {
  const url = new URL(reqPath, baseUrl);
  return new Promise((resolve, reject) => {
    const req = http.request(
      {
        host: url.hostname,
        port: Number(url.port),
        path: url.pathname + url.search,
        method,
        headers: { ...headers },
        agent: false,
      },
      (res) => {
        const chunks = [];
        res.on("data", (chunk) => chunks.push(chunk));
        res.on("end", () => {
          const buffer = Buffer.concat(chunks);
          let json = null;
          if (String(res.headers["content-type"] ?? "").startsWith("application/json")) {
            try {
              json = JSON.parse(buffer.toString("utf8"));
            } catch {
              json = null;
            }
          }
          resolve({
            status: res.statusCode,
            headers: res.headers,
            body: buffer,
            text: buffer.toString("utf8"),
            json,
          });
        });
      },
    );
    req.on("error", reject);
    if (body !== null && body !== undefined) req.end(body);
    else req.end();
  });
}

async function api(baseUrl, token, method, reqPath, body, headers = {}) {
  const h = { ...(token ? { authorization: "Bearer " + token } : {}), ...headers };
  let payload = null;
  if (body !== undefined && body !== null) {
    payload = JSON.stringify(body);
    if (!h["content-type"]) h["content-type"] = "application/json";
  }
  return request(baseUrl, { method, path: reqPath, headers: h, body: payload });
}

async function raw(baseUrl, token, method, reqPath, body, headers = {}) {
  const h = { ...(token ? { authorization: "Bearer " + token } : {}), ...headers };
  return request(baseUrl, { method, path: reqPath, headers: h, body: body ?? null });
}

async function startBridge(
  t,
  { picker = null, limits, origins = [AGENT], token = TOKEN, env = {}, platform, pickerTimeoutMs, spawn } = {},
) {
  const bridge = await createBridge({
    token,
    origins,
    limits,
    picker,
    env,
    platform,
    pickerTimeoutMs,
    spawn,
  });
  t.after(async () => {
    await bridge.close();
  });
  return bridge;
}

function pickerFor(dirs, calls = null) {
  return async ({ purpose, env }) => {
    if (calls) calls.push({ purpose, env });
    const dir = dirs[purpose];
    if (dir === undefined || dir === null) return { status: "cancelled" };
    return { status: "selected", path: dir };
  };
}

function filePath(grantId, rel, extra = "") {
  return `/grants/${grantId}/files?path=${encodeURIComponent(rel)}${extra}`;
}

async function waitFor(condition, { timeoutMs = 5000, intervalMs = 10 } = {}) {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    if (await condition()) return;
    if (Date.now() > deadline) throw new Error("timed out waiting for condition");
    await new Promise((resolve) => setTimeout(resolve, intervalMs));
  }
}

function pidAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

// ---------------------------------------------------------------------------
// Pure helpers: skip predicates, paths, origins, host, bearer
// ---------------------------------------------------------------------------

test("skip predicates: VCS/build dirs are case-sensitive, secrets are case-insensitive", () => {
  assert.equal(dirSkipReason(".git"), "skipped VCS/build directory");
  assert.equal(dirSkipReason(".hg"), "skipped VCS/build directory");
  assert.equal(dirSkipReason(".svn"), "skipped VCS/build directory");
  assert.equal(dirSkipReason(".jj"), "skipped VCS/build directory");
  for (const name of ["node_modules", "target", "_build", ".mooncakes", "__pycache__", ".venv", "venv", "dist"]) {
    assert.equal(dirSkipReason(name), "skipped build directory", name);
  }
  // Directory names are case-sensitive: these are ordinary directories.
  for (const name of [".GIT", "Node_Modules", "Target", "DIST", "venv2", ".gitignore", "build"]) {
    assert.equal(dirSkipReason(name), null, name);
  }
  for (const name of [".ssh", ".aws", ".gnupg", ".kube", ".SSH", ".Aws"]) {
    assert.equal(dirSkipReason(name), "secret pattern (never snapshotted)", name);
    assert.equal(isSecretDirName(name), true);
  }
  assert.equal(isVcsDirName(".git"), true);
  assert.equal(isBuildDirName("target"), true);
  assert.equal(isVcsDirName(".gitignore"), false);
});

test("skip predicates: secret file patterns never get an override", () => {
  const secrets = [
    ".env",
    ".env.local",
    ".envrc",
    ".ENV",
    "id_rsa",
    "id_rsa.pub",
    "ID_ED25519",
    "id_ecdsa",
    "id_dsa",
    "tls.pem",
    "TLS.PEM",
    "server.key",
    "cert.p12",
    "cert.PFX",
    "credentials",
    "Credentials",
    "credentials.json",
    "credentials.aws",
    ".netrc",
    ".npmrc",
    ".git-credentials",
    ".pgpass",
    ".htpasswd",
    "secrets.yaml",
    "Secrets.json",
  ];
  for (const name of secrets) {
    assert.equal(isSecretFileName(name), true, name);
    assert.equal(secretFileReason(name), "secret pattern (never snapshotted)", name);
  }
  const ordinary = [
    "README.md",
    "env.txt",
    "environment.js",
    "my-key.txt",
    "public.pem.txt",
    "credentialsx",
    "secret.txt",
    "secrets",
    "config.json",
    ".gitignore",
  ];
  for (const name of ordinary) {
    assert.equal(isSecretFileName(name), false, name);
    assert.equal(secretFileReason(name), null, name);
  }
});

test("validateRelPath accepts normalized relative paths and rejects escapes/odd forms", () => {
  for (const good of ["a.txt", "dir/a.txt", "a/b/c/d.bin", "notes/my file.txt", ".hidden", "a..b", "...x"]) {
    assert.equal(validateRelPath(good), good);
  }
  const bad = [
    "",
    ".",
    "..",
    "../x",
    "a/../b",
    "a/./b",
    "a//b",
    "a/",
    "/abs",
    "/",
    "\\abs",
    "a\\b",
    "C:/x",
    "c:x",
    "a\u0000b",
    "a:b",
    123,
    null,
    undefined,
  ];
  for (const value of bad) {
    assert.throws(
      () => validateRelPath(value),
      (error) => error instanceof BridgeError && error.status === 400,
      JSON.stringify(value),
    );
  }
  // A snapshot read names an exact manifest entry: ":" is allowed there only.
  assert.equal(validateRelPath("a:b.txt", { allowColon: true }), "a:b.txt");
  assert.equal(validateRelPath("C:weird.txt", { allowColon: true }), "C:weird.txt");
  assert.throws(
    () => validateRelPath("name:stream"),
    (error) => error instanceof BridgeError && /must not contain `:`/.test(error.message),
  );
  assert.throws(
    () => validateRelPath("a:b.txt"),
    (error) => error instanceof BridgeError && /path must be relative/.test(error.message),
  );
});

test("validateBridgeLimits/resolveBridgeLimits: defaults, overrides and invalid env", async () => {
  assert.deepEqual(resolveBridgeLimits({}), { ...DEFAULT_LIMITS });
  assert.deepEqual(resolveBridgeLimits({ LIMES_HOST_BRIDGE_MAX_FILES: "" }), { ...DEFAULT_LIMITS });
  assert.deepEqual(
    resolveBridgeLimits({
      LIMES_HOST_BRIDGE_MAX_FILES: "3",
      LIMES_HOST_BRIDGE_MAX_BYTES: "1000",
      LIMES_HOST_BRIDGE_MAX_FILE_BYTES: "50",
    }),
    { maxFiles: 3, maxBytes: 1000, maxFileBytes: 50 },
  );
  // Limits are positive whole numbers (1..2147483647), like the Linux bridge.
  for (const [name, value] of [
    ["LIMES_HOST_BRIDGE_MAX_FILES", "abc"],
    ["LIMES_HOST_BRIDGE_MAX_BYTES", "-1"],
    ["LIMES_HOST_BRIDGE_MAX_FILE_BYTES", "1.5"],
    ["LIMES_HOST_BRIDGE_MAX_FILES", "0"],
    ["LIMES_HOST_BRIDGE_MAX_FILES", "99999999999999999999999"],
    ["LIMES_HOST_BRIDGE_MAX_BYTES", "2147483648"],
  ]) {
    assert.throws(() => resolveBridgeLimits({ [name]: value }), new RegExp(name), `${name}=${value}`);
  }
  assert.equal(resolveBridgeLimits({ LIMES_HOST_BRIDGE_MAX_FILES: "2147483647" }).maxFiles, 2147483647);
  await assert.rejects(() => createBridge({ token: TOKEN, limits: { maxFiles: -1 } }), /maxFiles/);
  await assert.rejects(() => createBridge({ token: "not-a-token" }), /64 lower-case hex/);
  await assert.rejects(() => createBridge({ token: TOKEN, origins: ["http://x/path"] }), /invalid origin/);
  assert.throws(() => createBridgeHandler({ token: "bad", origins: [], port: 1 }), /64 lower-case hex/);
  assert.throws(() => bridgeChildEnv({}, { token: "bad" }), /64 lower-case hex/);
});

test("origin/host/bearer helpers", () => {
  assert.equal(normalizeOrigin("http://127.0.0.1:18991"), "http://127.0.0.1:18991");
  assert.equal(normalizeOrigin("http://127.0.0.1:18991/"), "http://127.0.0.1:18991");
  assert.equal(normalizeOrigin("HTTP://LOCALHOST:18991"), "http://localhost:18991");
  for (const bad of ["http://x/path", "http://x?q=1", "http://x#f", "http://u:p@x", "ftp://x", "not a url", null]) {
    assert.equal(normalizeOrigin(bad), null, JSON.stringify(bad));
  }
  assert.deepEqual(parseOriginList("http://127.0.0.1:1, http://localhost:1/"), [
    "http://127.0.0.1:1",
    "http://localhost:1",
  ]);
  assert.deepEqual(parseOriginList(["http://127.0.0.1:1", "http://localhost:1"]), [
    "http://127.0.0.1:1",
    "http://localhost:1",
  ]);
  assert.throws(() => parseOriginList("http://x/path"), (e) => e instanceof BridgeError && e.status === 400);
  assert.deepEqual(resolveOrigins(null, 1234), ["http://127.0.0.1:1234", "http://localhost:1234"]);
  assert.deepEqual(resolveOrigins([AGENT], 1234), [AGENT]);

  assert.equal(isAllowedHostHeader("127.0.0.1:1234", 1234), true);
  assert.equal(isAllowedHostHeader("localhost:1234", 1234), true);
  assert.equal(isAllowedHostHeader("LOCALHOST:1234", 1234), true);
  assert.equal(isAllowedHostHeader("[::1]:1234", 1234), true);
  assert.equal(isAllowedHostHeader("127.0.0.1", 1234), true);
  assert.equal(isAllowedHostHeader("localhost", 1234), true);
  assert.equal(isAllowedHostHeader("127.0.0.1:9999", 1234), false);
  assert.equal(isAllowedHostHeader("evil.example:1234", 1234), false);
  assert.equal(isAllowedHostHeader("127.0.0.1.evil.example:1234", 1234), false);
  assert.equal(isAllowedHostHeader("", 1234), false);
  assert.equal(isAllowedHostHeader(undefined, 1234), false);

  assert.equal(bearerTokenMatches("Bearer " + TOKEN, TOKEN), true);
  assert.equal(bearerTokenMatches("bearer " + TOKEN, TOKEN), true);
  assert.equal(bearerTokenMatches("Bearer " + WRONG_TOKEN, TOKEN), false);
  assert.equal(bearerTokenMatches("Basic " + TOKEN, TOKEN), false);
  assert.equal(bearerTokenMatches("Bearer", TOKEN), false);
  assert.equal(bearerTokenMatches(undefined, TOKEN), false);
  assert.equal(isBridgeToken(TOKEN), true);
  assert.equal(isBridgeToken("abc"), false);
  assert.equal(isBridgeToken("AB".repeat(32)), false);
});

test("filterHostEnv/bridgeChildEnv/pickerEnv strip secrets and keep ordinary host env", () => {
  const hostEnv = {
    PATH: "/usr/bin",
    HOME: "/home/u",
    SystemRoot: "C:\\Windows",
    PSModulePath: "C:\\Modules",
    LIMES_HOST_BRIDGE_PICKER: "sh /opt/picker.sh",
    LIMES_HOST_BRIDGE_MAX_FILES: "3",
    LIMES_HOST_BRIDGE_MAX_BYTES: "100",
    LIMES_HOST_BRIDGE_MAX_FILE_BYTES: "10",
    LIMES_HOST_BRIDGE_TOKEN: "f".repeat(64),
    LIMES_CONSOLE_TOKEN: "console-secret",
    LIMES_API_KEY: "provider-secret",
    OPENAI_API_KEY: "openai-secret",
    LIMES_GIT_TOKEN: "git-secret",
    LIMES_GIT_TOKEN_FILE: "/secrets/git.token",
    LIMES_PROVIDER_KEY: "provider-key",
    LIMES_PROVIDER_KEY_FILE: "/secrets/provider.key",
    LIMES_MCP_INTERNAL_TOKEN: "mcp-secret",
    RANDOM_VAR: "random",
    PICKER_TARGET: "/some/folder",
    PORT: 1234,
  };
  const filtered = filterHostEnv(hostEnv);
  assert.equal(filtered.PATH, "/usr/bin");
  assert.equal(filtered.SystemRoot, "C:\\Windows");
  assert.equal(filtered.PSModulePath, "C:\\Modules");
  assert.equal(filtered.LIMES_HOST_BRIDGE_PICKER, "sh /opt/picker.sh");
  assert.equal(filtered.LIMES_HOST_BRIDGE_MAX_FILES, "3");
  // Ordinary host variables pass through so a host-owned picker command can use them;
  // non-string values are dropped.
  assert.equal(filtered.RANDOM_VAR, "random");
  assert.equal(filtered.PICKER_TARGET, "/some/folder");
  assert.equal(filtered.PORT, undefined);
  assert.equal(filtered.LIMES_HOST_BRIDGE_TOKEN, undefined);
  for (const forbidden of [
    "LIMES_CONSOLE_TOKEN",
    "LIMES_API_KEY",
    "OPENAI_API_KEY",
    "LIMES_GIT_TOKEN",
    "LIMES_GIT_TOKEN_FILE",
    "LIMES_PROVIDER_KEY",
    "LIMES_PROVIDER_KEY_FILE",
    "LIMES_MCP_INTERNAL_TOKEN",
    "LIMES_HOST_BRIDGE_TOKEN",
  ]) {
    assert.equal(filtered[forbidden], undefined, forbidden);
  }

  const child = bridgeChildEnv(hostEnv, { token: TOKEN });
  assert.equal(child.LIMES_HOST_BRIDGE_TOKEN, TOKEN);
  assert.equal(child.PATH, "/usr/bin");
  assert.equal(child.PICKER_TARGET, "/some/folder");
  assert.equal(child.LIMES_CONSOLE_TOKEN, undefined);
  assert.equal(child.LIMES_API_KEY, undefined);
  assert.equal(child.LIMES_PROVIDER_KEY_FILE, undefined);
  assert.notEqual(child.LIMES_HOST_BRIDGE_TOKEN, "f".repeat(64));

  const pEnv = pickerEnv(hostEnv, "save");
  assert.equal(pEnv.LIMES_HOST_BRIDGE_PURPOSE, "save");
  assert.equal(pEnv.PATH, "/usr/bin");
  assert.equal(pEnv.PICKER_TARGET, "/some/folder");
  assert.equal(pEnv.LIMES_HOST_BRIDGE_TOKEN, undefined);
  assert.equal(pEnv.LIMES_CONSOLE_TOKEN, undefined);
  assert.equal(pEnv.LIMES_API_KEY, undefined);
  assert.equal(pickerEnv(hostEnv, "snapshot").LIMES_HOST_BRIDGE_PURPOSE, "snapshot");
});

// ---------------------------------------------------------------------------
// Walker (direct)
// ---------------------------------------------------------------------------

test("walkFolder: deterministic manifest, skip reasons, secrets, symlinks and empty folder", async (t) => {
  const root = tmpDir(t, "limes-walk-");
  const folder = path.join(root, "project");
  writeFile(folder, "src/app.js", "console.log('hi');\n");
  writeFile(folder, "README.md", "# Demo\n");
  writeFile(folder, "notes/my file.txt", "hello");
  writeFile(folder, "src/deep/b.txt", "b");
  writeFile(folder, "emptydir/.keep", ""); // dotfile is not secret and not skipped
  fs.unlinkSync(path.join(folder, "emptydir/.keep"));
  fs.rmdirSync(path.join(folder, "emptydir")); // empty directories produce no entries
  writeFile(folder, ".env", "SECRET=1");
  writeFile(folder, ".git/config", "x");
  writeFile(folder, "node_modules/pkg/index.js", "module.exports = 1;");
  writeFile(folder, "dist/out.js", "built");
  writeFile(folder, ".ssh/id_rsa", "key");
  writeFile(folder, "id_rsa", "private");
  writeFile(folder, "certs/tls.pem", "pem");
  writeFile(folder, "credentials.json", "{}");
  writeFile(folder, "secrets.yaml", "x");
  if (!trySymlink(t, path.join(folder, "README.md"), path.join(folder, "link.md"))) return;

  const walked = await walkFolder(folder);
  assert.deepEqual(
    walked.manifest.map((entry) => entry.path),
    ["README.md", "notes/my file.txt", "src/app.js", "src/deep/b.txt"],
  );
  for (const entry of walked.manifest) {
    const content = fs.readFileSync(path.join(folder, ...entry.path.split("/")));
    assert.equal(entry.size, content.length, entry.path);
    assert.equal(entry.sha256, sha256Hex(content), entry.path);
  }
  const totalBytes = walked.manifest.reduce((sum, entry) => sum + entry.size, 0);
  assert.equal(walked.summary.files, 4);
  assert.equal(walked.summary.bytes, totalBytes);
  assert.equal(walked.summary.truncated, false);
  assert.deepEqual(walked.summary.skipped, [
    { path: ".env", kind: "file", reason: "secret pattern (never snapshotted)" },
    { path: ".git", kind: "dir", reason: "skipped VCS/build directory" },
    { path: ".ssh", kind: "dir", reason: "secret pattern (never snapshotted)" },
    { path: "certs/tls.pem", kind: "file", reason: "secret pattern (never snapshotted)" },
    { path: "credentials.json", kind: "file", reason: "secret pattern (never snapshotted)" },
    { path: "dist", kind: "dir", reason: "skipped build directory" },
    { path: "id_rsa", kind: "file", reason: "secret pattern (never snapshotted)" },
    { path: "link.md", kind: "file", reason: "symlink" },
    { path: "node_modules", kind: "dir", reason: "skipped build directory" },
    { path: "secrets.yaml", kind: "file", reason: "secret pattern (never snapshotted)" },
  ]);
  assert.equal(Object.getPrototypeOf(walked.baseline), null);
  assert.deepEqual(Object.keys(walked.baseline).sort(), walked.manifest.map((entry) => entry.path));

  const empty = path.join(root, "empty");
  fs.mkdirSync(empty);
  const walkedEmpty = await walkFolder(empty);
  assert.deepEqual(walkedEmpty.manifest, []);
  assert.deepEqual(walkedEmpty.summary, { files: 0, bytes: 0, skipped: [], truncated: false });
});

test("walkFolder: non-regular files are skipped, not followed", async (t) => {
  const root = tmpDir(t, "limes-walk-fifo-");
  writeFile(root, "ok.txt", "ok");
  const fifo = path.join(root, "pipe.fifo");
  const made = spawnSync("mkfifo", [fifo]);
  if (made.status !== 0) {
    t.skip("mkfifo is not available on this host");
    return;
  }
  const walked = await walkFolder(root);
  assert.deepEqual(walked.manifest.map((entry) => entry.path), ["ok.txt"]);
  assert.deepEqual(walked.summary.skipped, [{ path: "pipe.fifo", kind: "file", reason: "not a regular file" }]);
});

test("walkFolder: unreadable files and directories are skipped with reason unreadable", async (t) => {
  const root = tmpDir(t, "limes-walk-unreadable-");
  writeFile(root, "ok.txt", "ok");
  writeFile(root, "noread.txt", "hidden");
  writeFile(root, "locked/inside.txt", "hidden");
  const base = fsp;
  const io = {
    async readdir(dir) {
      if (dir === path.join(root, "locked")) {
        const error = new Error("EACCES: permission denied");
        error.code = "EACCES";
        throw error;
      }
      return base.readdir(dir);
    },
    async lstat(target) {
      return base.lstat(target);
    },
    async readFile(target) {
      if (target === path.join(root, "noread.txt")) {
        const error = new Error("EACCES: permission denied");
        error.code = "EACCES";
        throw error;
      }
      return base.readFile(target);
    },
  };
  const walked = await walkFolder(root, { io });
  assert.deepEqual(walked.manifest.map((entry) => entry.path), ["ok.txt"]);
  assert.deepEqual(walked.summary.skipped, [
    { path: "locked", kind: "dir", reason: "unreadable" },
    { path: "noread.txt", kind: "file", reason: "unreadable" },
  ]);
});

test("walkFolder: skipped entries are capped at 200; the last kept entry says truncated", async (t) => {
  const root = tmpDir(t, "limes-walk-skipcap-");
  writeFile(root, "a.txt", "a");
  for (let i = 0; i < 205; i += 1) writeFile(root, `.env${i}`, "x");
  const walked = await walkFolder(root);
  assert.deepEqual(walked.manifest.map((entry) => entry.path), ["a.txt"]);
  assert.equal(walked.summary.skipped.length, MAX_SKIPPED_ENTRIES);
  assert.equal(walked.summary.truncated, true);
  assert.equal(walked.summary.skipped[0].path, ".env0");
  assert.match(walked.summary.skipped[199].path, /^\.env\d+$/);
  assert.equal(walked.summary.skipped[199].reason, "truncated");
  for (const entry of walked.summary.skipped.slice(0, 199)) {
    assert.equal(entry.reason, "secret pattern (never snapshotted)", entry.path);
  }

  const exact = tmpDir(t, "limes-walk-skipexact-");
  for (let i = 0; i < 200; i += 1) writeFile(exact, `.env${i}`, "x");
  const walkedExact = await walkFolder(exact);
  assert.equal(walkedExact.summary.skipped.length, 200);
  assert.equal(walkedExact.summary.truncated, false);
  assert.equal(walkedExact.summary.skipped[199].reason, "secret pattern (never snapshotted)");
});

test("walkFolder: manifest and skipped paths sort in UTF-8 byte order, not UTF-16 order", async (t) => {
  const root = tmpDir(t, "limes-walk-order-");
  // U+FFFD encodes as EF BF BD; U+1F600 (emoji) as F0 9F 98 80. Byte order puts U+FFFD
  // first; JavaScript's default UTF-16 order would put the emoji (D83D...) first.
  writeFile(root, "\u{1F600}.txt", "emoji");
  writeFile(root, "\uFFFD.txt", "replacement");
  writeFile(root, "z.txt", "z");
  const walked = await walkFolder(root);
  assert.deepEqual(walked.manifest.map((entry) => entry.path), [
    "z.txt",
    "\uFFFD.txt",
    "\u{1F600}.txt",
  ]);
});

test("walkFolder: limits fail with the contract 413 message and count bytes/files", async (t) => {
  const root = tmpDir(t, "limes-walk-limits-");
  writeFile(root, "a.txt", "aaa"); // 3 bytes
  writeFile(root, "b.txt", "bbbbb"); // 5 bytes

  await assert.rejects(
    () => walkFolder(root, { limits: { maxFiles: 1, maxBytes: 1000, maxFileBytes: 100 } }),
    (error) =>
      error instanceof BridgeError &&
      error.status === 413 &&
      error.message ===
        "folder snapshot is too large: 2 files / 8 bytes (bridge limit 1 files, 1000 bytes; per file 100)",
  );
  await assert.rejects(
    () => walkFolder(root, { limits: { maxFiles: 10, maxBytes: 6, maxFileBytes: 100 } }),
    (error) =>
      error instanceof BridgeError &&
      error.status === 413 &&
      error.message ===
        "folder snapshot is too large: 2 files / 8 bytes (bridge limit 10 files, 6 bytes; per file 100)",
  );
  await assert.rejects(
    () => walkFolder(root, { limits: { maxFiles: 10, maxBytes: 1000, maxFileBytes: 3 } }),
    (error) =>
      error instanceof BridgeError &&
      error.status === 413 &&
      error.message ===
        "folder snapshot is too large: 2 files / 8 bytes (bridge limit 10 files, 1000 bytes; per file 3)",
  );
  // Exactly at the limits is allowed.
  const ok = await walkFolder(root, { limits: { maxFiles: 2, maxBytes: 8, maxFileBytes: 5 } });
  assert.equal(ok.summary.files, 2);
  assert.equal(ok.summary.bytes, 8);
});

// ---------------------------------------------------------------------------
// Picker pure helpers and runPicker
// ---------------------------------------------------------------------------

test("Windows picker invocation: PowerShell STA FolderBrowserDialog, purpose-aware, injectable", () => {
  const invocation = buildWindowsPickerInvocation();
  assert.equal(invocation.command, "powershell.exe");
  assert.deepEqual(invocation.args.slice(0, 5), [
    "-NoLogo",
    "-NoProfile",
    "-NonInteractive",
    "-STA",
    "-Command",
  ]);
  assert.equal(invocation.args[5], WINDOWS_PICKER_SCRIPT);
  assert.match(WINDOWS_PICKER_SCRIPT, /System\.Windows\.Forms/);
  assert.match(WINDOWS_PICKER_SCRIPT, /FolderBrowserDialog/);
  assert.match(WINDOWS_PICKER_SCRIPT, /LIMES_HOST_BRIDGE_PURPOSE/);
  assert.match(WINDOWS_PICKER_SCRIPT, /exit 2/);
  assert.equal(buildWindowsPickerInvocation({ powershell: "pwsh" }).command, "pwsh");

  assert.equal(resolvePickerDescriptor({ picker: null, platform: "win32" }).type, "windows");
  const linuxDefault = resolvePickerDescriptor({ picker: null, platform: "linux" });
  assert.equal(linuxDefault.type, "auto");
  assert.deepEqual(
    linuxDefault.candidates.map((candidate) => candidate.command),
    ["zenity", "kdialog"],
  );
  assert.deepEqual(resolvePickerDescriptor({ picker: "sh pick.sh", platform: "win32" }), {
    type: "command",
    command: "sh pick.sh",
  });
  const fn = async () => null;
  assert.equal(resolvePickerDescriptor({ picker: fn }).type, "function");
});

test("runPicker: command override uses /bin/sh, passes purpose and filtered env, takes first line", async (t) => {
  if (skipOnWindows(t, "the /bin/sh picker-script override is POSIX-only; Windows uses cmd.exe")) return;
  const dir = tmpDir(t, "limes-picker-");
  const picked = path.join(dir, "picked folder");
  fs.mkdirSync(picked);
  const log = path.join(dir, "picker.log");
  const script = path.join(dir, "picker.sh");
  fs.writeFileSync(
    script,
    [
      "#!/bin/sh",
      `printf '%s|%s|%s|%s\\n' "$LIMES_HOST_BRIDGE_PURPOSE" "\${LIMES_HOST_BRIDGE_TOKEN:+present}" "\${LIMES_CONSOLE_TOKEN:+present}" "\${LIMES_API_KEY:+present}" >> '${log}'`,
      `printf '  %s  \\nsecond line ignored\\n' '${picked}'`,
      "",
    ].join("\n"),
  );
  const env = {
    PATH: process.env.PATH,
    HOME: process.env.HOME,
    LIMES_HOST_BRIDGE_TOKEN: TOKEN,
    LIMES_CONSOLE_TOKEN: "console-secret",
    LIMES_API_KEY: "provider-secret",
  };
  const selected = await runPicker("sh " + script, { purpose: "save", env });
  assert.deepEqual(selected, { status: "selected", path: picked });
  assert.equal(fs.readFileSync(log, "utf8").trim(), "save|||");

  const snapshot = await runPicker("sh " + script, { purpose: "snapshot", env });
  assert.deepEqual(snapshot, { status: "selected", path: picked });
  assert.match(fs.readFileSync(log, "utf8"), /snapshot\|\|\|/);
});

test("runPicker: command cancel (non-zero or empty output), spawn failure and timeout", async () => {
  const pick = (spawn) => runPicker("scripted-picker", { platform: "linux", spawn });
  assert.deepEqual(await pick(scriptedSpawn({ code: 1 })), { status: "cancelled" });
  assert.deepEqual(await pick(scriptedSpawn({ code: 0, stdout: "" })), { status: "cancelled" });
  assert.deepEqual(await pick(scriptedSpawn({ code: 0, stdout: "   \r\n" })), { status: "cancelled" });
  // A non-zero exit is a cancellation even when stdout has a partial line.
  assert.deepEqual(await pick(scriptedSpawn({ code: 3, stdout: "partial\n" })), { status: "cancelled" });

  const unavailable = await pick(enoentSpawn());
  assert.equal(unavailable.status, "unavailable");
  assert.match(unavailable.message, /folder picker failed to run/);

  // Injected child that never closes: the timeout fires without starting a process.
  const timedOut = await runPicker("scripted-picker", {
    platform: "linux",
    spawn: scriptedSpawn({ neverClose: true }),
    timeoutMs: 20,
  });
  assert.equal(timedOut.status, "unavailable");
  assert.match(timedOut.message, /timed out/);
});

test("runPicker: default auto picker selects/cancels and reports 503 when no picker exists", async (t) => {
  const dir = tmpDir(t, "limes-picker-auto-");
  const auto = { type: "auto", candidates: [{ command: "scripted-picker", args: [] }] };
  const selected = await runPicker(auto, { platform: "linux", spawn: scriptedSpawn({ stdout: dir + "\n" }) });
  assert.deepEqual(selected, { status: "selected", path: dir });
  assert.deepEqual(
    await runPicker(auto, { platform: "linux", spawn: scriptedSpawn({ code: 1 }) }),
    { status: "cancelled" },
  );
  assert.deepEqual(
    await runPicker(auto, { platform: "linux", spawn: scriptedSpawn({ code: 0, stdout: "" }) }),
    { status: "cancelled" },
  );

  const missing = await runPicker(
    { type: "auto", candidates: [{ command: "limes-bridge-no-such-picker-xyz", args: [] }] },
    { platform: "linux", spawn: enoentSpawn() },
  );
  assert.deepEqual(missing, { status: "unavailable", message: PICKER_UNAVAILABLE_LINUX });

  // The Windows default cannot start PowerShell here: a clear 503-style fact.
  // Injected spawn guarantees no real FolderBrowserDialog is opened.
  const noWindows = await runPicker({ type: "windows" }, { platform: "win32", spawn: enoentSpawn() });
  assert.deepEqual(noWindows, { status: "unavailable", message: PICKER_UNAVAILABLE_WINDOWS });
});

test("runPicker: injected function gets purpose + filtered env, and failures become unavailable", async () => {
  let captured = null;
  const selected = await runPicker(
    async ({ purpose, env }) => {
      captured = { purpose, env };
      return "/tmp/chosen";
    },
    {
      purpose: "snapshot",
      env: { PATH: "/bin", LIMES_HOST_BRIDGE_TOKEN: TOKEN, LIMES_CONSOLE_TOKEN: "c" },
    },
  );
  assert.deepEqual(selected, { status: "selected", path: "/tmp/chosen" });
  assert.equal(captured.purpose, "snapshot");
  assert.equal(captured.env.LIMES_HOST_BRIDGE_PURPOSE, "snapshot");
  assert.equal(captured.env.LIMES_HOST_BRIDGE_TOKEN, undefined);
  assert.equal(captured.env.LIMES_CONSOLE_TOKEN, undefined);

  assert.deepEqual(await runPicker(async () => null), { status: "cancelled" });
  assert.deepEqual(await runPicker(async () => ({ status: "cancelled" })), { status: "cancelled" });
  assert.deepEqual(await runPicker(async () => "  /tmp/trimmed  "), {
    status: "selected",
    path: "/tmp/trimmed",
  });
  const failed = await runPicker(async () => {
    throw new Error("boom");
  });
  assert.equal(failed.status, "unavailable");
  assert.match(failed.message, /folder picker failed/);
});

// ---------------------------------------------------------------------------
// HTTP protocol: health, Host, Origin/CORS, auth, methods, unknown routes
// ---------------------------------------------------------------------------

test("GET /health: unauthenticated JSON with no-store/nosniff; CORS only for an allowed Origin", async (t) => {
  const bridge = await startBridge(t);
  const health = await request(bridge.url, { path: "/health" });
  assert.equal(health.status, 200);
  assert.deepEqual(health.json, { ok: true, service: BRIDGE_SERVICE });
  assert.equal(health.headers["content-type"], "application/json");
  assert.equal(health.headers["cache-control"], "no-store");
  assert.equal(health.headers["x-content-type-options"], "nosniff");
  assert.equal(health.headers["access-control-allow-origin"], undefined);
  assert.equal(health.headers.vary, undefined);

  const cors = await request(bridge.url, { path: "/health", headers: { origin: AGENT } });
  assert.equal(cors.status, 200);
  assert.equal(cors.headers["access-control-allow-origin"], AGENT);
  assert.match(cors.headers.vary, /Origin/);

  // Only GET /health is unauthenticated: a non-GET /health needs the bearer token,
  // then answers 405 with Allow: GET.
  const unauthPost = await request(bridge.url, { method: "POST", path: "/health" });
  assert.equal(unauthPost.status, 401);
  assert.equal(unauthPost.headers["www-authenticate"], "Bearer");
  const post = await api(bridge.url, TOKEN, "POST", "/health");
  assert.equal(post.status, 405);
  assert.equal(post.headers.allow, "GET");
  assert.match(post.json.error, /method not allowed/);
  assert.equal(post.headers["cache-control"], "no-store");
});

test("OPTIONS preflight: allowed Origin -> 204 headers, disallowed/no Origin -> 403, no auth needed", async (t) => {
  const bridge = await startBridge(t);
  const preflight = await request(bridge.url, {
    method: "OPTIONS",
    path: "/grants",
    headers: {
      origin: AGENT,
      "access-control-request-method": "POST",
      "access-control-request-headers": "authorization, content-type",
    },
  });
  assert.equal(preflight.status, 204);
  assert.equal(preflight.headers["access-control-allow-origin"], AGENT);
  assert.match(preflight.headers.vary, /Origin/);
  assert.equal(preflight.headers["access-control-allow-methods"], "GET, POST, OPTIONS");
  assert.equal(preflight.headers["access-control-allow-headers"], "authorization, content-type");
  assert.equal(preflight.headers["access-control-max-age"], "600");
  assert.equal(preflight.headers["access-control-allow-credentials"], undefined);
  assert.equal(preflight.headers["cache-control"], "no-store");
  assert.equal(preflight.headers["x-content-type-options"], "nosniff");
  assert.equal(preflight.text, "");

  // Preflight to any path is answered by the allowlist, not by routing.
  const anyPath = await request(bridge.url, { method: "OPTIONS", path: "/grants/x/files", headers: { origin: AGENT } });
  assert.equal(anyPath.status, 204);

  const disallowed = await request(bridge.url, {
    method: "OPTIONS",
    path: "/grants",
    headers: { origin: "http://evil.example" },
  });
  assert.equal(disallowed.status, 403);
  assert.deepEqual(disallowed.json, { error: "origin not allowed" });
  assert.equal(disallowed.headers["access-control-allow-origin"], undefined);

  const noOrigin = await request(bridge.url, { method: "OPTIONS", path: "/grants" });
  assert.equal(noOrigin.status, 403);
  assert.deepEqual(noOrigin.json, { error: "origin not allowed" });
});

test("Host header must be loopback; bad Host -> 403 before auth/route", async (t) => {
  const bridge = await startBridge(t);
  for (const host of [`localhost:${bridge.port}`, `LOCALHOST:${bridge.port}`, `[::1]:${bridge.port}`, "localhost", "127.0.0.1"]) {
    const response = await request(bridge.url, { path: "/health", headers: { host } });
    assert.equal(response.status, 200, host);
  }
  for (const host of [`evil.example:${bridge.port}`, `127.0.0.1:${bridge.port + 1}`, `127.0.0.1.evil.example:${bridge.port}`, " "]) {
    const response = await request(bridge.url, { path: "/health", headers: { host } });
    assert.equal(response.status, 403, host);
    assert.deepEqual(response.json, { error: "host not allowed" });
    assert.equal(response.headers["cache-control"], "no-store");
  }
  // Host is checked before auth and before routing. With an allowed Origin the 403
  // still carries CORS headers so the browser can read the error; OPTIONS preflight
  // is answered before the Host check (origin-checked only, like no DNS-rebinding
  // target is contacted by a preflight).
  const post = await request(bridge.url, {
    method: "POST",
    path: "/grants",
    headers: { host: "evil.example", "content-type": "application/json" },
    body: JSON.stringify({ purpose: "snapshot" }),
  });
  assert.equal(post.status, 403);
  assert.deepEqual(post.json, { error: "host not allowed" });
  const badHostWithOrigin = await request(bridge.url, {
    path: "/health",
    headers: { host: "evil.example", origin: AGENT },
  });
  assert.equal(badHostWithOrigin.status, 403);
  assert.deepEqual(badHostWithOrigin.json, { error: "host not allowed" });
  assert.equal(badHostWithOrigin.headers["access-control-allow-origin"], AGENT);
  const preflightBadHost = await request(bridge.url, {
    method: "OPTIONS",
    path: "/grants",
    headers: { host: "evil.example", origin: AGENT },
  });
  assert.equal(preflightBadHost.status, 204);
});

test("auth: Bearer token required for everything except GET /health; no token echo", async (t) => {
  const bridge = await startBridge(t, { picker: pickerFor({ snapshot: "/nonexistent" }) });
  for (const [method, reqPath] of [
    ["GET", "/grants/does-not-exist"],
    ["GET", "/unknown-route"],
    ["POST", "/grants"],
    ["GET", "/grants/x/files"],
  ]) {
    const response = await request(bridge.url, {
      method,
      path: reqPath,
      headers: method === "POST" ? { "content-type": "application/json" } : {},
      body: method === "POST" ? JSON.stringify({ purpose: "snapshot" }) : null,
    });
    assert.equal(response.status, 401, `${method} ${reqPath}`);
    assert.equal(response.headers["www-authenticate"], "Bearer");
    assert.equal(response.headers["cache-control"], "no-store");
    assert.match(response.json.error, /bearer token/);
    assert.equal(response.text.includes(TOKEN), false);
  }

  const wrong = await api(bridge.url, WRONG_TOKEN, "GET", "/grants/x");
  assert.equal(wrong.status, 401);
  assert.equal(wrong.text.includes(WRONG_TOKEN), false);
  assert.equal(wrong.text.includes(TOKEN), false);
  const basic = await raw(bridge.url, null, "GET", "/grants/x", null, { authorization: "Basic " + TOKEN });
  assert.equal(basic.status, 401);

  // Allowed Origin still gets CORS headers on a 401 so the browser can read the error.
  const cors401 = await request(bridge.url, { path: "/grants/x", headers: { origin: AGENT } });
  assert.equal(cors401.status, 401);
  assert.equal(cors401.headers["access-control-allow-origin"], AGENT);
  assert.equal(cors401.headers["www-authenticate"], "Bearer");

  // Disallowed Origin is checked before auth.
  const badOrigin = await request(bridge.url, { path: "/grants/x", headers: { origin: "http://evil.example" } });
  assert.equal(badOrigin.status, 403);
  assert.deepEqual(badOrigin.json, { error: "origin not allowed" });
  const badOriginHealth = await request(bridge.url, { path: "/health", headers: { origin: "http://evil.example" } });
  assert.equal(badOriginHealth.status, 403);
  assert.deepEqual(badOriginHealth.json, { error: "origin not allowed" });
  assert.equal(badOriginHealth.headers["access-control-allow-origin"], undefined);

  // Unknown routes authenticate first: 401 without a token, 404 with one.
  const unauthUnknown = await request(bridge.url, { path: "/nope" });
  assert.equal(unauthUnknown.status, 401);
  const unknown = await api(bridge.url, TOKEN, "GET", "/nope");
  assert.equal(unknown.status, 404);
  assert.deepEqual(unknown.json, { error: "not found" });
  assert.equal(unknown.headers["access-control-allow-origin"], undefined);
  const unknownCors = await api(bridge.url, TOKEN, "GET", "/nope", null, { origin: AGENT });
  assert.equal(unknownCors.status, 404);
  assert.equal(unknownCors.headers["access-control-allow-origin"], AGENT);
});

test("405 wrong methods carry Allow on the known routes", async (t) => {
  const bridge = await startBridge(t, { picker: pickerFor({ snapshot: "/nonexistent" }) });
  const cases = [
    ["GET", "/grants", "POST"],
    ["PUT", "/grants", "POST"],
    ["POST", "/grants/abc", "GET"],
    ["DELETE", "/grants/abc", "GET"],
    ["PUT", `/grants/${"0".repeat(32)}/files`, "GET, POST"],
    ["DELETE", `/grants/${"0".repeat(32)}/files`, "GET, POST"],
    ["GET", `/grants/${"0".repeat(32)}/plan`, "POST"],
    ["PUT", `/grants/${"0".repeat(32)}/plan`, "POST"],
  ];
  for (const [method, reqPath, allow] of cases) {
    const response = await api(bridge.url, TOKEN, method, reqPath);
    assert.equal(response.status, 405, `${method} ${reqPath}`);
    assert.equal(response.headers.allow, allow, `${method} ${reqPath}`);
    assert.match(response.json.error, /method not allowed/);
    assert.equal(response.headers["cache-control"], "no-store");
  }
  // Unknown grant ids are 404 once the method/path shape is valid.
  const missing = await api(bridge.url, TOKEN, "GET", `/grants/${"0".repeat(32)}`);
  assert.equal(missing.status, 404);
  assert.deepEqual(missing.json, { error: "unknown grant" });
  const badId = await api(bridge.url, TOKEN, "GET", "/grants/not-an-id");
  assert.equal(badId.status, 404);
});

// ---------------------------------------------------------------------------
// POST /grants: validation, picker lifecycle, snapshot summary/read
// ---------------------------------------------------------------------------

test("POST /grants: bad JSON/fields and browser-supplied paths are refused", async (t) => {
  let pickerCalls = 0;
  const bridge = await startBridge(t, {
    picker: async () => {
      pickerCalls += 1;
      return { status: "cancelled" };
    },
  });
  const cases = [
    ["not json", /valid JSON/],
    ["[]", /JSON object/],
    ["null", /JSON object/],
    ["{}", /purpose/],
    [JSON.stringify({ purpose: "other" }), /purpose/],
    [JSON.stringify({ purpose: "snapshot", path: "/etc" }), /bridge chooses folders only through the host picker/],
    [JSON.stringify({ purpose: "snapshot", root: "/etc" }), /bridge chooses folders only through the host picker/],
    [JSON.stringify({ purpose: "save", folder: "/etc" }), /bridge chooses folders only through the host picker/],
    [JSON.stringify({ purpose: "snapshot", folder: null }), /bridge chooses folders only through the host picker/],
    [JSON.stringify({ purpose: "snapshot", path: "/etc", note: 1 }), /bridge chooses folders only through the host picker/],
  ];
  for (const [body, pattern] of cases) {
    const response = await raw(bridge.url, TOKEN, "POST", "/grants", body, { "content-type": "application/json" });
    assert.equal(response.status, 400, body);
    assert.match(response.json.error, pattern, body);
    assert.equal(response.headers["cache-control"], "no-store");
  }
  assert.equal(pickerCalls, 0, "the picker is never opened for an invalid request");

  // JSON bodies are capped at 64 KiB (like the Linux bridge): 413, no picker.
  const huge = await raw(
    bridge.url,
    TOKEN,
    "POST",
    "/grants",
    JSON.stringify({ purpose: "snapshot", pad: "x".repeat(70 * 1024) }),
    { "content-type": "application/json" },
  );
  assert.equal(huge.status, 413);
  assert.deepEqual(huge.json, { error: "request body is too large" });
  assert.equal(pickerCalls, 0);
});

test("POST /grants: unknown extra fields are ignored; cancel is 200 {cancelled:true}; no grant", async (t) => {
  const root = tmpDir(t, "limes-grants-");
  const empty = path.join(root, "empty");
  fs.mkdirSync(empty);
  const bridge = await startBridge(t, { picker: pickerFor({ snapshot: empty }) });

  const cancelledPicker = await startBridge(t, {
    picker: async () => ({ status: "cancelled" }),
  });
  const cancelled = await api(cancelledPicker.url, TOKEN, "POST", "/grants", { purpose: "snapshot" });
  assert.equal(cancelled.status, 200);
  assert.deepEqual(cancelled.json, { cancelled: true });
  assert.equal(cancelledPicker.grantCount(), 0);

  const withExtra = await api(bridge.url, TOKEN, "POST", "/grants", {
    purpose: "snapshot",
    arbitrary: "ignored",
  });
  assert.equal(withExtra.status, 200);
  assert.equal(withExtra.json.purpose, "snapshot");
  assert.equal(withExtra.json.name, "empty");
  assert.deepEqual(withExtra.json.summary, { files: 0, bytes: 0, skipped: [], truncated: false });
  assert.match(withExtra.json.grant_id, /^[0-9a-f]{32}$/);
  assert.equal(withExtra.text.includes(root), false, "no absolute path in the response");
});

test("POST /grants: picker unavailable -> 503; selected path must be an existing absolute directory", async (t) => {
  const unavailable = await startBridge(t, {
    picker: async () => ({ status: "unavailable", message: "no picker here" }),
  });
  const unavailableResponse = await api(unavailable.url, TOKEN, "POST", "/grants", { purpose: "snapshot" });
  assert.equal(unavailableResponse.status, 503);
  assert.deepEqual(unavailableResponse.json, { error: "no picker here" });

  const autoMissing = await startBridge(t, {
    picker: { type: "auto", candidates: [{ command: "limes-bridge-no-such-picker-xyz", args: [] }] },
    platform: "linux",
  });
  const autoResponse = await api(autoMissing.url, TOKEN, "POST", "/grants", { purpose: "snapshot" });
  assert.equal(autoResponse.status, 503);
  assert.deepEqual(autoResponse.json, { error: PICKER_UNAVAILABLE_LINUX });

  const windowsMissing = await startBridge(t, {
    picker: { type: "windows" },
    platform: "win32",
    spawn: enoentSpawn(),
  });
  const windowsResponse = await api(windowsMissing.url, TOKEN, "POST", "/grants", { purpose: "save" });
  assert.equal(windowsResponse.status, 503);
  assert.deepEqual(windowsResponse.json, { error: PICKER_UNAVAILABLE_WINDOWS });

  const root = tmpDir(t, "limes-grants-paths-");
  const file = writeFile(root, "plain.txt", "x");
  const missingDir = path.join(root, "nope");
  for (const picked of [missingDir, file, "relative/dir"]) {
    const bridge = await startBridge(t, { picker: async () => ({ status: "selected", path: picked }) });
    const response = await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "snapshot" });
    assert.equal(response.status, 400, picked);
    assert.deepEqual(response.json, { error: "the picker did not return an existing folder" });
    assert.equal(response.text.includes(root), false, "no absolute path in the error");
    assert.equal(bridge.grantCount(), 0);
  }
});

test("POST /grants: only one picker at a time; a second request gets 409", async (t) => {
  const root = tmpDir(t, "limes-grants-busy-");
  fs.mkdirSync(path.join(root, "folder"));
  let pickerCalls = 0;
  let release;
  const gate = new Promise((resolve) => {
    release = resolve;
  });
  const bridge = await startBridge(t, {
    picker: async () => {
      pickerCalls += 1;
      await gate;
      return { status: "selected", path: path.join(root, "folder") };
    },
  });
  const firstPromise = api(bridge.url, TOKEN, "POST", "/grants", { purpose: "snapshot" });
  await waitFor(() => pickerCalls === 1);
  const second = await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "save" });
  assert.equal(second.status, 409);
  assert.deepEqual(second.json, { error: "a folder picker is already open" });
  assert.equal(pickerCalls, 1, "the picker is not called a second time");
  release();
  const first = await firstPromise;
  assert.equal(first.status, 200);
  assert.equal(first.json.purpose, "snapshot");
  const third = await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "save" });
  assert.equal(third.status, 200);
  assert.equal(pickerCalls, 2, "the picker is free again after the first request finishes");
});

test("snapshot grant: summary, manifest, file read headers, no absolute path leak", async (t) => {
  const base = tmpDir(t, "limes-snapshot-");
  const folder = path.join(base, "project");
  writeFile(folder, "src/app.js", "console.log('hi');\n");
  writeFile(folder, "README.md", "# Demo\n");
  writeFile(folder, "notes/my file.txt", "hello");
  writeFile(folder, "src/deep/b.txt", "b");
  writeFile(folder, ".env", "SECRET=1");
  writeFile(folder, ".git/config", "x");
  writeFile(folder, "node_modules/pkg/index.js", "module.exports = 1;");
  writeFile(folder, "dist/out.js", "built");
  writeFile(folder, ".ssh/id_rsa", "key");
  writeFile(folder, "certs/tls.pem", "pem");
  writeFile(folder, "credentials.json", "{}");
  writeFile(folder, "secrets.yaml", "x");
  writeFile(folder, "id_rsa", "private");
  if (!trySymlink(t, path.join(folder, "README.md"), path.join(folder, "link.md"))) return;

  const bridge = await startBridge(t, { picker: pickerFor({ snapshot: folder }) });
  const created = await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "snapshot" });
  assert.equal(created.status, 200);
  assert.equal(created.headers["content-type"], "application/json");
  assert.equal(created.headers["cache-control"], "no-store");
  assert.equal(created.json.name, "project");
  assert.equal(created.json.purpose, "snapshot");
  assert.match(created.json.grant_id, /^[0-9a-f]{32}$/);
  assert.equal(created.json.summary.files, 4);
  assert.equal(created.json.summary.skipped.length, 10);
  assert.equal(created.json.summary.truncated, false);
  assert.equal(created.text.includes(base), false, "no absolute path in the grant response");

  const grantId = created.json.grant_id;
  const got = await api(bridge.url, TOKEN, "GET", `/grants/${grantId}`);
  assert.equal(got.status, 200);
  assert.equal(got.json.grant_id, grantId);
  assert.equal(got.json.name, "project");
  assert.equal(got.json.purpose, "snapshot");
  assert.deepEqual(got.json.summary, created.json.summary);
  assert.deepEqual(
    got.json.files.map((entry) => entry.path),
    ["README.md", "notes/my file.txt", "src/app.js", "src/deep/b.txt"],
  );
  for (const entry of got.json.files) {
    const content = fs.readFileSync(path.join(folder, ...entry.path.split("/")));
    assert.equal(entry.size, content.length);
    assert.equal(entry.sha256, sha256Hex(content));
  }
  assert.equal(got.text.includes(base), false, "no absolute path in the manifest");

  const read = await raw(bridge.url, TOKEN, "GET", filePath(grantId, "notes/my file.txt"));
  assert.equal(read.status, 200);
  assert.equal(read.text, "hello");
  assert.equal(read.headers["content-type"], "application/octet-stream");
  assert.equal(read.headers["content-length"], "5");
  assert.equal(read.headers["content-disposition"], 'attachment; filename="my file.txt"');
  assert.equal(read.headers["cache-control"], "no-store");
  assert.equal(read.headers["x-content-type-options"], "nosniff");
  assert.equal(read.headers["access-control-allow-origin"], undefined);

  const readCors = await raw(bridge.url, TOKEN, "GET", filePath(grantId, "src/deep/b.txt"), null, {
    origin: AGENT,
  });
  assert.equal(readCors.status, 200);
  assert.equal(readCors.text, "b");
  assert.equal(readCors.headers["content-disposition"], 'attachment; filename="b.txt"');
  assert.equal(readCors.headers["access-control-allow-origin"], AGENT);

  // The summary is stable when the same grant is fetched again.
  const again = await api(bridge.url, TOKEN, "GET", `/grants/${grantId}`);
  assert.deepEqual(again.json.summary, got.json.summary);
});

test("snapshot read: 400 for bad/traversal paths, 404 for unknown files/grants, 409 for save grants", async (t) => {
  const folder = tmpDir(t, "limes-snap-paths-");
  writeFile(folder, "a.txt", "a");
  const bridge = await startBridge(t, { picker: pickerFor({ snapshot: folder, save: folder }) });
  const snapshot = (await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "snapshot" })).json;
  const save = (await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "save" })).json;

  for (const bad of ["../outside", "/etc/passwd", "a\\b", "a\u0000b", "a//b", "./a.txt", "a/../a.txt", ""]) {
    const encoded = encodeURIComponent(bad);
    const response = await api(bridge.url, TOKEN, "GET", `/grants/${snapshot.grant_id}/files?path=${encoded}`);
    assert.ok([400, 404].includes(response.status), `${JSON.stringify(bad)} -> ${response.status}`);
    assert.equal(response.headers["content-type"], "application/json");
    assert.equal(response.status, 400, `${JSON.stringify(bad)} should be a 400`);
  }
  const noPath = await api(bridge.url, TOKEN, "GET", `/grants/${snapshot.grant_id}/files`);
  assert.equal(noPath.status, 400);
  const notInManifest = await api(bridge.url, TOKEN, "GET", filePath(snapshot.grant_id, "missing.txt"));
  assert.equal(notInManifest.status, 404);
  assert.deepEqual(notInManifest.json, { error: "file not found in this snapshot: missing.txt" });
  const unknownGrant = await api(bridge.url, TOKEN, "GET", filePath("f".repeat(32), "a.txt"));
  assert.equal(unknownGrant.status, 404);
  assert.deepEqual(unknownGrant.json, { error: "unknown grant" });
  const saveRead = await api(bridge.url, TOKEN, "GET", filePath(save.grant_id, "a.txt"));
  assert.equal(saveRead.status, 409);
  assert.deepEqual(saveRead.json, {
    error: "this grant is a save grant; file reads need a snapshot grant",
  });

  const saveMeta = await api(bridge.url, TOKEN, "GET", `/grants/${save.grant_id}`);
  assert.equal(saveMeta.status, 200);
  assert.deepEqual(saveMeta.json, {
    grant_id: save.grant_id,
    name: path.basename(folder),
    purpose: "save",
    summary: {},
  });
});

test("snapshot read: a file changed since the snapshot is a 409 fact, never stale bytes", async (t) => {
  const base = tmpDir(t, "limes-snap-changed-");
  const folder = path.join(base, "folder");
  writeFile(folder, "app.js", "original");
  writeFile(folder, "size.txt", "1234");
  writeFile(folder, "gone.txt", "gone");
  writeFile(folder, "linked.txt", "same content");
  const outside = writeFile(base, "outside.txt", "same content");
  const bridge = await startBridge(t, { picker: pickerFor({ snapshot: folder }) });
  const grant = (await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "snapshot" })).json;
  const id = grant.grant_id;

  // Unchanged file still reads.
  assert.equal((await raw(bridge.url, TOKEN, "GET", filePath(id, "app.js"))).text, "original");

  // Same-size content change.
  writeFile(folder, "app.js", "MODIFIED");
  let changed = await api(bridge.url, TOKEN, "GET", filePath(id, "app.js"));
  assert.equal(changed.status, 409);
  assert.deepEqual(changed.json, {
    error: "file changed since snapshot: app.js; re-pick the folder",
  });
  assert.equal(changed.headers["cache-control"], "no-store");
  assert.equal(changed.body.includes("MODIFIED"), false);

  // Size change.
  writeFile(folder, "size.txt", "123456789");
  changed = await api(bridge.url, TOKEN, "GET", filePath(id, "size.txt"));
  assert.equal(changed.status, 409);
  assert.equal(changed.json.error, "file changed since snapshot: size.txt; re-pick the folder");

  // Deleted file.
  fs.unlinkSync(path.join(folder, "gone.txt"));
  changed = await api(bridge.url, TOKEN, "GET", filePath(id, "gone.txt"));
  assert.equal(changed.status, 409);
  assert.equal(changed.json.error, "file changed since snapshot: gone.txt; re-pick the folder");

  // Replaced with a symlink to an identical outside file: rejected by lstat, not followed.
  fs.unlinkSync(path.join(folder, "linked.txt"));
  if (!trySymlink(t, outside, path.join(folder, "linked.txt"))) return;
  changed = await api(bridge.url, TOKEN, "GET", filePath(id, "linked.txt"));
  assert.equal(changed.status, 409);
  assert.equal(changed.json.error, "file changed since snapshot: linked.txt; re-pick the folder");
  assert.equal(changed.body.includes("same content"), false, "bytes outside the grant are never returned");

  // Restoring the original content makes it readable again.
  writeFile(folder, "app.js", "original");
  const restored = await raw(bridge.url, TOKEN, "GET", filePath(id, "app.js"));
  assert.equal(restored.status, 200);
  assert.equal(restored.text, "original");
});

test("snapshot limits: 413 before any grant is created, with the exact limit message", async (t) => {
  const base = tmpDir(t, "limes-snap-limits-");
  const folder = path.join(base, "folder");
  writeFile(folder, "a.txt", "aaa");
  writeFile(folder, "b.txt", "bbbbb");

  const countBridge = await startBridge(t, {
    picker: pickerFor({ snapshot: folder }),
    limits: { maxFiles: 1 },
  });
  const tooMany = await api(countBridge.url, TOKEN, "POST", "/grants", { purpose: "snapshot" });
  assert.equal(tooMany.status, 413);
  assert.equal(
    tooMany.json.error,
    "folder snapshot is too large: 2 files / 8 bytes (bridge limit 1 files, 134217728 bytes; per file 33554432)",
  );
  assert.equal(countBridge.grantCount(), 0, "no grant is created on 413");

  const bytesBridge = await startBridge(t, {
    picker: pickerFor({ snapshot: folder }),
    limits: { maxBytes: 6 },
  });
  const tooBig = await api(bytesBridge.url, TOKEN, "POST", "/grants", { purpose: "snapshot" });
  assert.equal(tooBig.status, 413);
  assert.equal(
    tooBig.json.error,
    "folder snapshot is too large: 2 files / 8 bytes (bridge limit 200 files, 6 bytes; per file 33554432)",
  );
  assert.equal(bytesBridge.grantCount(), 0);

  const perFileBridge = await startBridge(t, {
    picker: pickerFor({ snapshot: folder }),
    limits: { maxFileBytes: 3 },
  });
  const tooLargeFile = await api(perFileBridge.url, TOKEN, "POST", "/grants", { purpose: "snapshot" });
  assert.equal(tooLargeFile.status, 413);
  assert.equal(
    tooLargeFile.json.error,
    "folder snapshot is too large: 2 files / 8 bytes (bridge limit 200 files, 134217728 bytes; per file 3)",
  );
  assert.equal(perFileBridge.grantCount(), 0);
});

test("grants are in-memory and capped at 64 (oldest evicted)", async (t) => {
  const folder = tmpDir(t, "limes-grants-64-");
  const bridge = await startBridge(t, { picker: pickerFor({ save: folder }) });
  const ids = [];
  for (let i = 0; i < MAX_GRANTS + 1; i += 1) {
    const response = await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "save" });
    assert.equal(response.status, 200);
    ids.push(response.json.grant_id);
  }
  assert.equal(new Set(ids).size, ids.length, "grant ids are unique");
  assert.equal(bridge.grantCount(), MAX_GRANTS);
  const evicted = await api(bridge.url, TOKEN, "GET", `/grants/${ids[0]}`);
  assert.equal(evicted.status, 404);
  const secondOldest = await api(bridge.url, TOKEN, "GET", `/grants/${ids[1]}`);
  assert.equal(secondOldest.status, 200);
  const newest = await api(bridge.url, TOKEN, "GET", `/grants/${ids[ids.length - 1]}`);
  assert.equal(newest.status, 200);
});

// ---------------------------------------------------------------------------
// Save: plan and write
// ---------------------------------------------------------------------------

test("plan: validates paths, reports overwrites/changed-since-snapshot and writes nothing", async (t) => {
  const base = tmpDir(t, "limes-plan-");
  const dest = path.join(base, "dest");
  fs.mkdirSync(dest);
  writeFile(dest, "existing.txt", "old");
  writeFile(dest, "same.txt", "AAA");
  writeFile(dest, "changed.txt", "BBB");
  writeFile(dest, "keep.txt", "K");
  const alias = path.join(base, "alias");
  if (!trySymlink(t, dest, alias, "dir")) return;

  let pickerDir = dest;
  const bridge = await startBridge(t, {
    picker: async () => ({ status: "selected", path: pickerDir }),
  });
  const snapshot = (await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "snapshot" })).json;
  assert.equal(snapshot.name, "dest");

  // Mutate the destination after the snapshot; go through a symlink alias for the save
  // grant so root realpath matching is exercised.
  writeFile(dest, "changed.txt", "BBB2");
  writeFile(dest, "newfile.txt", "NEW");
  pickerDir = alias;
  const save = (await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "save" })).json;
  assert.equal(save.purpose, "save");
  assert.equal(save.name, "dest", "name is the real destination basename, not the alias");
  assert.deepEqual(save.summary, {});
  assert.equal(JSON.stringify(save).includes(base), false);

  const paths = [
    "same.txt",
    "changed.txt",
    "existing.txt",
    "keep.txt",
    "newfile.txt",
    "outputs/report.md",
    "missing.txt",
  ];
  const plan = await api(bridge.url, TOKEN, "POST", `/grants/${save.grant_id}/plan`, { paths });
  assert.equal(plan.status, 200);
  assert.deepEqual(plan.json, {
    files: [
      { path: "same.txt", exists: true, changed_since_snapshot: false },
      { path: "changed.txt", exists: true, changed_since_snapshot: true },
      { path: "existing.txt", exists: true, changed_since_snapshot: false },
      { path: "keep.txt", exists: true, changed_since_snapshot: false },
      { path: "newfile.txt", exists: true, changed_since_snapshot: false },
      { path: "outputs/report.md", exists: false, changed_since_snapshot: false },
      { path: "missing.txt", exists: false, changed_since_snapshot: false },
    ],
    overwrites: ["same.txt", "changed.txt", "existing.txt", "keep.txt", "newfile.txt"],
    changed_since_snapshot: ["changed.txt"],
    requires_confirmation: true,
  });
  assert.equal(fs.existsSync(path.join(dest, "outputs")), false, "plan writes nothing");
  assert.equal(fs.existsSync(path.join(dest, "missing.txt")), false);

  // No conflicts: no confirmation required and nothing written.
  const cleanPlan = await api(bridge.url, TOKEN, "POST", `/grants/${save.grant_id}/plan`, {
    paths: ["outputs/a.txt", "outputs/deep/b.txt"],
  });
  assert.equal(cleanPlan.status, 200);
  assert.deepEqual(cleanPlan.json, {
    files: [
      { path: "outputs/a.txt", exists: false, changed_since_snapshot: false },
      { path: "outputs/deep/b.txt", exists: false, changed_since_snapshot: false },
    ],
    overwrites: [],
    changed_since_snapshot: [],
    requires_confirmation: false,
  });
  assert.equal(fs.existsSync(path.join(dest, "outputs")), false);

  // Writing a baseline-identical file back clears changed_since_snapshot (overwrite is
  // still a required confirmation).
  const writeBack = await raw(bridge.url, TOKEN, "POST", filePath(save.grant_id, "same.txt", "&confirm=1"), "AAA", {
    "content-type": "application/octet-stream",
  });
  assert.equal(writeBack.status, 200);
  assert.equal(writeBack.json.overwritten, true);
  const afterWriteBack = await api(bridge.url, TOKEN, "POST", `/grants/${save.grant_id}/plan`, {
    paths: ["same.txt"],
  });
  assert.deepEqual(afterWriteBack.json, {
    files: [{ path: "same.txt", exists: true, changed_since_snapshot: false }],
    overwrites: ["same.txt"],
    changed_since_snapshot: [],
    requires_confirmation: true,
  });
});

test("plan: rejected inputs (empty/duplicate/traversal/too many paths) and symlink/dir/file targets", async (t) => {
  const base = tmpDir(t, "limes-plan-bad-");
  const dest = path.join(base, "dest");
  fs.mkdirSync(dest);
  writeFile(dest, "existing.txt", "old");
  fs.mkdirSync(path.join(dest, "adir"));
  const outside = writeFile(base, "outside.txt", "OUT");
  const outsideDir = path.join(base, "outside-dir");
  fs.mkdirSync(outsideDir);
  if (!trySymlink(t, outside, path.join(dest, "slink.txt"))) return;
  if (!trySymlink(t, outsideDir, path.join(dest, "sdir"), "dir")) return;

  const bridge = await startBridge(t, { picker: pickerFor({ save: dest, snapshot: dest }) });
  const save = (await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "save" })).json;
  const plan = (body) => api(bridge.url, TOKEN, "POST", `/grants/${save.grant_id}/plan`, body);

  const tooMany = Array.from({ length: MAX_PLAN_PATHS + 1 }, (_, i) => `f${i}.txt`);
  for (const [body, status, pattern] of [
    [{}, 400, /paths must be an array/],
    [{ paths: "a.txt" }, 400, /paths must be an array/],
    [{ paths: [] }, 400, /paths must not be empty/],
    [{ paths: [""] }, 400, /path must not be empty/],
    [{ paths: [1] }, 400, /paths must be an array of strings/],
    [{ paths: ["a.txt", "a.txt"] }, 400, /duplicate path: a\.txt/],
    [{ paths: ["../x"] }, 400, /must not contain `\.` or `\.\.` segments/],
    [{ paths: ["/abs"] }, 400, /path must be relative/],
    [{ paths: ["a\\b"] }, 400, /path must use `\/` separators/],
    [{ paths: ["a/./b"] }, 400, /must not contain `\.` or `\.\.` segments/],
    [{ paths: ["a//b"] }, 400, /not normalized/],
    [{ paths: ["name:stream"] }, 400, /must not contain `:` characters/],
    [{ paths: ["c:x"] }, 400, /path must be relative/],
    [{ paths: tooMany }, 400, /too many paths: at most 200 paths per plan or write/],
  ]) {
    const response = await plan(body);
    assert.equal(response.status, status, JSON.stringify(body));
    assert.match(response.json.error, pattern, JSON.stringify(body));
  }

  for (const [paths, status, pattern] of [
    [["slink.txt"], 400, /refusing to write through a symlink: slink\.txt/],
    [["sdir/escape.txt"], 400, /refusing to write through a symlink: sdir\/escape\.txt/],
    [["adir"], 409, /destination path is an existing directory: adir/],
    [["existing.txt/child.txt"], 400, /a parent of this path is not a directory: existing\.txt\/child\.txt/],
  ]) {
    const response = await plan({ paths });
    assert.equal(response.status, status, paths.join(","));
    assert.match(response.json.error, pattern, paths.join(","));
  }
  // The rejected plan never created the symlinked target.
  assert.equal(fs.existsSync(path.join(outsideDir, "escape.txt")), false);

  // Snapshot grants cannot be planned; unknown grants are 404.
  const snapshot = (await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "snapshot" })).json;
  const snapshotPlan = await api(bridge.url, TOKEN, "POST", `/grants/${snapshot.grant_id}/plan`, {
    paths: ["a.txt"],
  });
  assert.equal(snapshotPlan.status, 409);
  assert.deepEqual(snapshotPlan.json, {
    error: "this grant is a snapshot grant; the export plan needs a save grant",
  });
  const unknown = await api(bridge.url, TOKEN, "POST", `/grants/${"e".repeat(32)}/plan`, { paths: ["a.txt"] });
  assert.equal(unknown.status, 404);
  assert.deepEqual(unknown.json, { error: "unknown grant" });

  // Writing a snapshot grant is also a 409.
  const snapshotWrite = await raw(bridge.url, TOKEN, "POST", filePath(snapshot.grant_id, "a.txt"), "a");
  assert.equal(snapshotWrite.status, 409);
  assert.deepEqual(snapshotWrite.json, {
    error: "this grant is a snapshot grant; writes need a save grant",
  });
});

test("save write: new nested file, zero bytes, absent/octet-stream content type, atomic (no temp leftovers)", async (t) => {
  const base = tmpDir(t, "limes-write-");
  const dest = path.join(base, "dest");
  fs.mkdirSync(dest);
  const bridge = await startBridge(t, { picker: pickerFor({ save: dest }) });
  const save = (await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "save" })).json;

  const nested = await raw(
    bridge.url,
    TOKEN,
    "POST",
    filePath(save.grant_id, "outputs/deep/report.md"),
    "REPORT",
    { "content-type": "application/octet-stream" },
  );
  assert.equal(nested.status, 200);
  assert.deepEqual(nested.json, { path: "outputs/deep/report.md", bytes: 6, overwritten: false });
  assert.equal(fs.readFileSync(path.join(dest, "outputs", "deep", "report.md"), "utf8"), "REPORT");

  // Zero-byte export is allowed (no content-type: absent is accepted).
  const empty = await raw(bridge.url, TOKEN, "POST", filePath(save.grant_id, "empty.bin"), Buffer.alloc(0));
  assert.equal(empty.status, 200);
  assert.deepEqual(empty.json, { path: "empty.bin", bytes: 0, overwritten: false });
  assert.equal(fs.statSync(path.join(dest, "empty.bin")).size, 0);

  // A second new file with an absent content type also works.
  const noType = await raw(bridge.url, TOKEN, "POST", filePath(save.grant_id, "plain.txt"), "plain");
  assert.equal(noType.status, 200);
  assert.equal(fs.readFileSync(path.join(dest, "plain.txt"), "utf8"), "plain");

  // No temp files are left behind.
  const leftovers = fs.readdirSync(dest).filter((name) => name.startsWith(".limes-bridge-"));
  assert.deepEqual(leftovers, []);
  const deepLeftovers = fs
    .readdirSync(path.join(dest, "outputs", "deep"))
    .filter((name) => name.startsWith(".limes-bridge-"));
  assert.deepEqual(deepLeftovers, []);
});

test("save write: overwrite/changed/dir/symlink/parent conflicts and confirm=1", async (t) => {
  const base = tmpDir(t, "limes-write-conflict-");
  const dest = path.join(base, "dest");
  fs.mkdirSync(dest);
  writeFile(dest, "existing.txt", "old");
  writeFile(dest, "changed.txt", "BBB");
  writeFile(dest, "same.txt", "AAA");
  fs.mkdirSync(path.join(dest, "adir"));
  const outside = writeFile(base, "outside.txt", "OUTSIDE");
  const outsideDir = path.join(base, "outside-dir");
  fs.mkdirSync(outsideDir);
  if (!trySymlink(t, outside, path.join(dest, "slink.txt"))) return;
  if (!trySymlink(t, outsideDir, path.join(dest, "sdir"), "dir")) return;

  const bridge = await startBridge(t, { picker: pickerFor({ snapshot: dest, save: dest }) });
  const snapshot = (await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "snapshot" })).json;
  writeFile(dest, "changed.txt", "BBB2");
  const save = (await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "save" })).json;
  const write = (rel, body, headers = {}) =>
    raw(bridge.url, TOKEN, "POST", filePath(save.grant_id, rel), body, headers);

  // Existing file: 409 with the overwrite facts, no write, unless confirm=1.
  const overwriteConflict = await write("existing.txt", "NEW", { "content-type": "application/octet-stream" });
  assert.equal(overwriteConflict.status, 409);
  assert.deepEqual(overwriteConflict.json, {
    error: "file exists: existing.txt; set confirm=1 to overwrite",
    conflicts: ["existing.txt"],
    changed_since_snapshot: [],
  });
  assert.equal(fs.readFileSync(path.join(dest, "existing.txt"), "utf8"), "old");
  const overwriteExplicit0 = await raw(
    bridge.url,
    TOKEN,
    "POST",
    filePath(save.grant_id, "existing.txt", "&confirm=0"),
    "NEW",
  );
  assert.equal(overwriteExplicit0.status, 409);
  const overwriteConfirmed = await raw(
    bridge.url,
    TOKEN,
    "POST",
    filePath(save.grant_id, "existing.txt", "&confirm=1"),
    "NEW",
  );
  assert.equal(overwriteConfirmed.status, 200);
  assert.deepEqual(overwriteConfirmed.json, { path: "existing.txt", bytes: 3, overwritten: true });
  assert.equal(fs.readFileSync(path.join(dest, "existing.txt"), "utf8"), "NEW");

  // Changed since snapshot: the same 409 overwrite answer, with the changed path in
  // changed_since_snapshot (identical to the Linux bridge).
  const changedConflict = await write("changed.txt", "C", { "content-type": "application/octet-stream" });
  assert.equal(changedConflict.status, 409);
  assert.deepEqual(changedConflict.json, {
    error: "file exists: changed.txt; set confirm=1 to overwrite",
    conflicts: ["changed.txt"],
    changed_since_snapshot: ["changed.txt"],
  });
  assert.equal(fs.readFileSync(path.join(dest, "changed.txt"), "utf8"), "BBB2");
  const changedConfirmed = await raw(
    bridge.url,
    TOKEN,
    "POST",
    filePath(save.grant_id, "changed.txt", "&confirm=1"),
    "C",
  );
  assert.equal(changedConfirmed.status, 200);
  assert.deepEqual(changedConfirmed.json, { path: "changed.txt", bytes: 1, overwritten: true });
  assert.equal(fs.readFileSync(path.join(dest, "changed.txt"), "utf8"), "C");

  // Unchanged baseline file: still an overwrite (changed_since_snapshot is empty).
  const sameConflict = await write("same.txt", "X");
  assert.equal(sameConflict.status, 409);
  assert.deepEqual(sameConflict.json, {
    error: "file exists: same.txt; set confirm=1 to overwrite",
    conflicts: ["same.txt"],
    changed_since_snapshot: [],
  });

  // Existing directory target.
  const dirWrite = await write("adir", "x");
  assert.equal(dirWrite.status, 409);
  assert.deepEqual(dirWrite.json, { error: "destination path is an existing directory: adir" });

  // Symlink target and symlink parent: refused, and the outside files are untouched.
  const symlinkTarget = await write("slink.txt", "PWN");
  assert.equal(symlinkTarget.status, 400);
  assert.deepEqual(symlinkTarget.json, { error: "refusing to write through a symlink: slink.txt" });
  assert.equal(fs.readFileSync(outside, "utf8"), "OUTSIDE");
  const symlinkParent = await write("sdir/escape.txt", "PWN");
  assert.equal(symlinkParent.status, 400);
  assert.deepEqual(symlinkParent.json, { error: "refusing to write through a symlink: sdir/escape.txt" });
  assert.equal(fs.existsSync(path.join(outsideDir, "escape.txt")), false);

  // Parent component is a regular file.
  const fileParent = await write("existing.txt/child.txt", "x");
  assert.equal(fileParent.status, 400);
  assert.deepEqual(fileParent.json, {
    error: "a parent of this path is not a directory: existing.txt/child.txt",
  });

  // confirm must be 0 or 1; bad paths are validated before anything else.
  const badConfirm = await raw(
    bridge.url,
    TOKEN,
    "POST",
    filePath(save.grant_id, "new.txt", "&confirm=2"),
    "x",
  );
  assert.equal(badConfirm.status, 400);
  assert.match(badConfirm.json.error, /confirm must be 0 or 1/);
  const traversal = await write("../escape.txt", "x");
  assert.equal(traversal.status, 400);
  assert.match(traversal.json.error, /must not contain `\.` or `\.\.` segments/);
  const backslash = await write("a\\b.txt", "x");
  assert.equal(backslash.status, 400);
  assert.match(backslash.json.error, /path must use `\/` separators/);
  assert.equal(fs.existsSync(path.join(base, "escape.txt")), false);
});

test("save write: raw upload content types (415) and size limit (413), unknown/missing path errors", async (t) => {
  const base = tmpDir(t, "limes-write-ct-");
  const dest = path.join(base, "dest");
  fs.mkdirSync(dest);
  const bridge = await startBridge(t, { picker: pickerFor({ save: dest }) });
  const save = (await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "save" })).json;

  const write = (rel, body, headers) =>
    raw(bridge.url, TOKEN, "POST", filePath(save.grant_id, rel), body, headers);

  const jsonType = await write("a.bin", "{}", { "content-type": "application/json" });
  assert.equal(jsonType.status, 415);
  assert.deepEqual(jsonType.json, {
    error: "expected application/octet-stream for a raw file upload",
  });
  const textType = await write("a.bin", "text", { "content-type": "text/plain" });
  assert.equal(textType.status, 415);
  assert.equal(fs.existsSync(path.join(dest, "a.bin")), false);

  const missingPath = await raw(bridge.url, TOKEN, "POST", `/grants/${save.grant_id}/files`, "x");
  assert.equal(missingPath.status, 400);
  assert.match(missingPath.json.error, /missing path/);
  const unknownGrant = await raw(bridge.url, TOKEN, "POST", filePath("d".repeat(32), "a.bin"), "x");
  assert.equal(unknownGrant.status, 404);

  // Per-file limit: 413 before any write; an exactly-at-limit body succeeds.
  const small = await startBridge(t, {
    picker: pickerFor({ save: dest }),
    limits: { maxFileBytes: 8 },
  });
  const smallSave = (await api(small.url, TOKEN, "POST", "/grants", { purpose: "save" })).json;
  const tooBig = await raw(
    small.url,
    TOKEN,
    "POST",
    filePath(smallSave.grant_id, "big.bin"),
    "123456789",
    { "content-type": "application/octet-stream" },
  );
  assert.equal(tooBig.status, 413);
  assert.deepEqual(tooBig.json, { error: "file is too large" });
  assert.equal(fs.existsSync(path.join(dest, "big.bin")), false);
  const atLimit = await raw(
    small.url,
    TOKEN,
    "POST",
    filePath(smallSave.grant_id, "exact.bin"),
    "12345678",
    { "content-type": "application/octet-stream" },
  );
  assert.equal(atLimit.status, 200);
  assert.equal(atLimit.json.bytes, 8);
});

test("changed_since_snapshot: most recent snapshot baseline wins and snapshots work after save grants", async (t) => {
  const base = tmpDir(t, "limes-baseline-");
  const dest = path.join(base, "dest");
  fs.mkdirSync(dest);
  writeFile(dest, "changed.txt", "v1");
  const bridge = await startBridge(t, { picker: pickerFor({ snapshot: dest, save: dest }) });
  const save = (await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "save" })).json;

  // No snapshot grant has this root yet: an existing file is an overwrite, not a
  // changed-since-snapshot fact.
  writeFile(dest, "changed.txt", "v2");
  let plan = await api(bridge.url, TOKEN, "POST", `/grants/${save.grant_id}/plan`, {
    paths: ["changed.txt"],
  });
  assert.deepEqual(plan.json, {
    files: [{ path: "changed.txt", exists: true, changed_since_snapshot: false }],
    overwrites: ["changed.txt"],
    changed_since_snapshot: [],
    requires_confirmation: true,
  });

  // Snapshot v2: now the current v2 matches the baseline.
  const snap1 = (await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "snapshot" })).json;
  plan = await api(bridge.url, TOKEN, "POST", `/grants/${save.grant_id}/plan`, {
    paths: ["changed.txt"],
  });
  assert.deepEqual(plan.json.files, [{ path: "changed.txt", exists: true, changed_since_snapshot: false }]);

  // Change to v3: differs from snapshot v2 -> changed.
  writeFile(dest, "changed.txt", "v3");
  plan = await api(bridge.url, TOKEN, "POST", `/grants/${save.grant_id}/plan`, {
    paths: ["changed.txt"],
  });
  assert.deepEqual(plan.json, {
    files: [{ path: "changed.txt", exists: true, changed_since_snapshot: true }],
    overwrites: ["changed.txt"],
    changed_since_snapshot: ["changed.txt"],
    requires_confirmation: true,
  });

  // A second snapshot of v3 becomes the most recent baseline: current v3 matches it.
  const snap2 = (await api(bridge.url, TOKEN, "POST", "/grants", { purpose: "snapshot" })).json;
  assert.notEqual(snap1.grant_id, snap2.grant_id);
  plan = await api(bridge.url, TOKEN, "POST", `/grants/${save.grant_id}/plan`, {
    paths: ["changed.txt"],
  });
  assert.deepEqual(plan.json.files, [{ path: "changed.txt", exists: true, changed_since_snapshot: false }]);

  // And the second snapshot's manifest has the v3 hash.
  const manifest = (await api(bridge.url, TOKEN, "GET", `/grants/${snap2.grant_id}`)).json;
  assert.equal(manifest.files[0].sha256, sha256Hex(Buffer.from("v3")));
});

// ---------------------------------------------------------------------------
// bridge-main helpers: state file, env, spawn spec, probes
// ---------------------------------------------------------------------------

test("bridgeStateFileFor maps Windows, WSL and POSIX state dirs", () => {
  assert.equal(
    bridgeStateFileFor("C:\\Users\\u\\.limes", { platform: "win32" }),
    "C:\\Users\\u\\.limes\\host-bridge.json",
  );
  assert.equal(
    bridgeStateFileFor("E:\\limes-state\\", { platform: "win32" }),
    "E:\\limes-state\\host-bridge.json",
  );
  assert.equal(
    bridgeStateFileFor("/home/u/.limes", { platform: "win32", distro: "Ubuntu-20.04" }),
    "\\\\wsl.localhost\\Ubuntu-20.04\\home\\u\\.limes\\host-bridge.json",
  );
  assert.equal(
    bridgeStateFileFor("\\\\wsl.localhost\\Ubuntu-20.04\\home\\u\\.limes", { platform: "win32" }),
    "\\\\wsl.localhost\\Ubuntu-20.04\\home\\u\\.limes\\host-bridge.json",
  );
  assert.equal(
    bridgeStateFileFor("/tmp/limes-state", { platform: "linux" }),
    "/tmp/limes-state/host-bridge.json",
  );
  assert.equal(
    bridgeStateFileFor("/tmp/limes-state", { platform: "win32", distro: "Debian" }),
    "\\\\wsl.localhost\\Debian\\tmp\\limes-state\\host-bridge.json",
  );
});

test("state file: atomic 0600 {pid,url,origins,started_at}, never the token; read/remove", async (t) => {
  const dir = tmpDir(t, "limes-state-");
  const stateFile = path.join(dir, "state", "host-bridge.json");
  const state = { pid: 4321, url: "http://127.0.0.1:45678", origins: [AGENT], started_at: 1766370000 };
  await writeBridgeState(stateFile, state);
  const raw = fs.readFileSync(stateFile, "utf8");
  assert.equal(raw.includes(TOKEN), false);
  assert.deepEqual(JSON.parse(raw), state);
  assertStateFileMode(stateFile);
  assert.deepEqual(await readBridgeState(stateFile), state);
  assert.deepEqual(fs.readdirSync(path.dirname(stateFile)), ["host-bridge.json"], "no temp file left");

  // Missing/corrupt state reads as null.
  assert.equal(await readBridgeState(path.join(dir, "absent.json")), null);
  const corrupt = path.join(dir, "corrupt.json");
  fs.writeFileSync(corrupt, "{not json");
  assert.equal(await readBridgeState(corrupt), null);
  const badPid = path.join(dir, "badpid.json");
  fs.writeFileSync(badPid, JSON.stringify({ pid: "x", url: "http://127.0.0.1:1" }));
  assert.equal(await readBridgeState(badPid), null);
  for (const badState of [
    { pid: 1, url: "http://evil.example:1", origins: [], started_at: 1 },
    { pid: 1, url: "http://127.0.0.1:1", origins: [1], started_at: 1 },
    { pid: 1, url: "http://127.0.0.1:1", origins: [], started_at: "now" },
    { pid: 1, url: "http://127.0.0.1:1" },
  ]) {
    const file = path.join(dir, "badstate.json");
    fs.writeFileSync(file, JSON.stringify(badState));
    assert.equal(await readBridgeState(file), null, JSON.stringify(badState));
  }

  // removeBridgeState with a pid never deletes another process's state.
  assert.equal(await removeBridgeState(stateFile, { pid: 1 }), false);
  assert.equal(fs.existsSync(stateFile), true);
  assert.equal(await removeBridgeState(stateFile, { pid: 4321 }), true);
  assert.equal(fs.existsSync(stateFile), false);
  assert.equal(await removeBridgeState(stateFile), false);
});

test("buildBridgeSpawnSpec: detached child argv has no token; token only in env", () => {
  const env = bridgeChildEnv({ PATH: "/bin", LIMES_HOST_BRIDGE_PICKER: "sh p.sh" }, { token: TOKEN });
  const spec = buildBridgeSpawnSpec({
    stateFile: "/tmp/state/host-bridge.json",
    allowOrigins: [AGENT, "http://localhost:18991"],
    env,
    entry: "/repo/limes-launcher.mjs",
    executable: "/usr/bin/node",
  });
  assert.equal(spec.command, "/usr/bin/node");
  assert.deepEqual(spec.args, [
    "/repo/limes-launcher.mjs",
    "bridge",
    "--state-file",
    "/tmp/state/host-bridge.json",
    "--allow-origin",
    `${AGENT},http://localhost:18991`,
  ]);
  assert.equal(spec.args.some((arg) => arg.includes(TOKEN)), false);
  assert.equal(spec.args.includes("LIMES_HOST_BRIDGE_TOKEN"), false);
  assert.equal(spec.options.detached, true);
  assert.equal(spec.options.stdio, "ignore");
  assert.equal(spec.options.windowsHide, true);
  assert.equal(spec.options.env.LIMES_HOST_BRIDGE_TOKEN, TOKEN);
  assert.equal(spec.options.env.LIMES_HOST_BRIDGE_PICKER, "sh p.sh");
  assert.equal(LAUNCHER_ENTRY.endsWith(path.join("tools", "limes-launcher", "limes-launcher.mjs")), true);
});

test("probeBridgeHealth: real bridge healthy, closed port unhealthy, wrong body unhealthy", async (t) => {
  const bridge = await startBridge(t);
  assert.deepEqual(await probeBridgeHealth(bridge.port, 1000), { ok: true });
  await bridge.close();
  const closed = await probeBridgeHealth(bridge.port, 500);
  assert.equal(closed.ok, false);

  const wrongBody = http.createServer((req, res) => {
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify({ ok: true }));
  });
  await new Promise((resolve) => wrongBody.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise((resolve) => wrongBody.close(resolve)));
  const wrong = await probeBridgeHealth(wrongBody.address().port, 500);
  assert.equal(wrong.ok, false);
  assert.match(wrong.error, /unexpected \/health body/);

  const nonJson = http.createServer((req, res) => {
    res.writeHead(200, { "content-type": "text/plain" });
    res.end("ok");
  });
  await new Promise((resolve) => nonJson.listen(0, "127.0.0.1", resolve));
  t.after(() => new Promise((resolve) => nonJson.close(resolve)));
  const bad = await probeBridgeHealth(nonJson.address().port, 500);
  assert.equal(bad.ok, false);
  assert.match(bad.error, /non-JSON/);
});

test("startHostBridge: failure modes return {ok:false} and never leave state behind", async (t) => {
  const dir = tmpDir(t, "limes-start-fail-");
  const stateFile = path.join(dir, "host-bridge.json");

  const badToken = await startHostBridge({ stateFile, allowOrigins: [AGENT], token: "bad" });
  assert.equal(badToken.ok, false);
  assert.match(badToken.error, /64 lower-case hex/);

  const badOrigin = await startHostBridge({ stateFile, allowOrigins: ["http://x/path"], token: TOKEN });
  assert.equal(badOrigin.ok, false);
  assert.match(badOrigin.error, /invalid origin/);

  const spawnFailed = await startHostBridge({
    stateFile,
    allowOrigins: [AGENT],
    token: TOKEN,
    spawnBridge: async () => ({ pid: null, child: null, error: Object.assign(new Error("spawn ENOENT"), { code: "ENOENT" }) }),
  });
  assert.equal(spawnFailed.ok, false);
  assert.match(spawnFailed.error, /could not start the host bridge \(ENOENT\)/);
  assert.equal(fs.existsSync(stateFile), false);

  const noPid = await startHostBridge({
    stateFile,
    allowOrigins: [AGENT],
    token: TOKEN,
    spawnBridge: async () => ({ pid: null, child: null, error: null }),
  });
  assert.equal(noPid.ok, false);

  // Spawn writes state but health never answers: timeout kills the child and removes state.
  let clock = 0;
  const now = () => clock;
  const sleep = async (ms) => {
    clock += ms;
  };
  let killed = false;
  let probes = 0;
  const unhealthy = await startHostBridge({
    stateFile,
    allowOrigins: [AGENT],
    token: TOKEN,
    now,
    sleep,
    timeoutMs: 30,
    probe: async () => {
      probes += 1;
      return { ok: false, error: "ECONNREFUSED" };
    },
    spawnBridge: async () => {
      fs.mkdirSync(path.dirname(stateFile), { recursive: true });
      fs.writeFileSync(
        stateFile,
        JSON.stringify({ pid: 9876, url: "http://127.0.0.1:54321", origins: [AGENT], started_at: 1 }),
      );
      return { pid: 9876, child: { kill: () => { killed = true; } }, error: null };
    },
  });
  assert.equal(unhealthy.ok, false);
  assert.match(unhealthy.error, /did not become healthy within 0s/);
  assert.equal(killed, true);
  assert.equal(fs.existsSync(stateFile), false);
  assert.ok(probes >= 1);

  // A healthy child is accepted and its state is left in place.
  let pid = 7000 + (process.pid % 500);
  const healthy = await startHostBridge({
    stateFile,
    allowOrigins: [AGENT],
    token: TOKEN,
    probe: async (port) => (port === 5555 ? { ok: true } : { ok: false, error: "bad port" }),
    spawnBridge: async () => {
      fs.writeFileSync(
        stateFile,
        JSON.stringify({ pid, url: "http://127.0.0.1:5555", origins: [AGENT], started_at: 1 }),
      );
      return { pid, child: { kill() {} }, error: null };
    },
  });
  assert.equal(healthy.ok, true);
  assert.equal(healthy.pid, pid);
  assert.equal(healthy.url, "http://127.0.0.1:5555");
  assert.equal(healthy.token, TOKEN);
  assert.equal(fs.existsSync(stateFile), true);
  fs.unlinkSync(stateFile);
});

test("stopHostBridge: missing/invalid/stale states, fake graceful/ignoring/EPERM kills, idempotence", async (t) => {
  const dir = tmpDir(t, "limes-stop-");
  const stateFile = path.join(dir, "host-bridge.json");

  assert.deepEqual(await stopHostBridge({ stateFile }), { stopped: false, reason: "absent" });

  fs.writeFileSync(stateFile, "{bad");
  const invalid = await stopHostBridge({ stateFile });
  assert.equal(invalid.stopped, false);
  assert.equal(invalid.reason, "invalid-state");
  assert.equal(fs.existsSync(stateFile), false);

  const writeState = (pid) =>
    fs.writeFileSync(
      stateFile,
      JSON.stringify({ pid, url: "http://127.0.0.1:4444", origins: [AGENT], started_at: 1 }),
    );

  // Stale pid: SIGTERM probe says ESRCH -> state removed, no error.
  writeState(60001);
  const esrch = Object.assign(new Error("ESRCH"), { code: "ESRCH" });
  const stale = await stopHostBridge({
    stateFile,
    kill: () => {
      throw esrch;
    },
  });
  assert.equal(stale.stopped, false);
  assert.equal(stale.reason, "not-running");
  assert.equal(fs.existsSync(stateFile), false);

  // Graceful: SIGTERM makes the fake process exit; state is removed.
  writeState(60002);
  let alive = true;
  const signals = [];
  const graceful = await stopHostBridge({
    stateFile,
    kill: (pid, signal) => {
      if (signal === 0) {
        if (alive) return true;
        throw esrch;
      }
      signals.push(signal);
      if (signal === "SIGTERM") alive = false;
    },
  });
  assert.deepEqual(graceful, { stopped: true, pid: 60002 });
  assert.deepEqual(signals, ["SIGTERM"]);
  assert.equal(fs.existsSync(stateFile), false);

  // EPERM on the probe means "alive": SIGTERM fails -> error, state kept.
  writeState(60003);
  const eperm = Object.assign(new Error("EPERM"), { code: "EPERM" });
  const denied = await stopHostBridge({
    stateFile,
    kill: (pid, signal) => {
      if (signal === 0) throw eperm;
      throw eperm;
    },
  });
  assert.equal(denied.stopped, false);
  assert.equal(denied.pid, 60003);
  assert.equal(denied.error, "EPERM");
  assert.equal(fs.existsSync(stateFile), true);

  // A process that ignores SIGTERM (and SIGKILL here) times out with an error and
  // keeps the state file for a later `down`.
  writeState(60004);
  let clock = 0;
  const now = () => clock;
  const sleep = async (ms) => {
    clock += ms;
  };
  const stubbornSignals = [];
  const stubborn = await stopHostBridge({
    stateFile,
    now,
    sleep,
    timeoutMs: 25,
    kill: (pid, signal) => {
      if (signal === 0) return true;
      stubbornSignals.push(signal);
    },
  });
  assert.equal(stubborn.stopped, false);
  assert.equal(stubborn.pid, 60004);
  assert.match(stubborn.error, /did not exit after SIGTERM/);
  assert.ok(stubbornSignals.includes("SIGTERM"));
  assert.equal(fs.existsSync(stateFile), true);
  fs.unlinkSync(stateFile);
});

test("runBridgeCommand validates token/limits/origins before binding; CLI exits 2 with facts", async (t) => {
  const dir = tmpDir(t, "limes-bridge-cli-");
  const stateFile = path.join(dir, "host-bridge.json");
  const baseEnv = { PATH: process.env.PATH, HOME: process.env.HOME };

  // In-process validation (no server bound).
  const out = [];
  const err = [];
  const missingToken = await runBridgeCommand(
    { stateFile, allowOrigins: [], picker: null },
    { env: {}, out: (line) => out.push(line), err: (line) => err.push(line), platform: "linux" },
  );
  assert.equal(missingToken, 2);
  assert.match(err.join("\n"), /LIMES_HOST_BRIDGE_TOKEN must be set/);
  assert.equal(out.length, 0);
  assert.equal(fs.existsSync(stateFile), false);

  err.length = 0;
  const badLimits = await runBridgeCommand(
    { stateFile, allowOrigins: [], picker: null },
    {
      env: { LIMES_HOST_BRIDGE_TOKEN: TOKEN, LIMES_HOST_BRIDGE_MAX_FILES: "abc" },
      out: () => {},
      err: (line) => err.push(line),
      platform: "linux",
    },
  );
  assert.equal(badLimits, 2);
  assert.match(err.join("\n"), /LIMES_HOST_BRIDGE_MAX_FILES/);
  assert.equal(err.join("\n").includes(TOKEN), false);

  err.length = 0;
  const badOrigins = await runBridgeCommand(
    { stateFile, allowOrigins: ["http://x/path"], picker: null },
    { env: { LIMES_HOST_BRIDGE_TOKEN: TOKEN }, out: () => {}, err: (line) => err.push(line), platform: "linux" },
  );
  assert.equal(badOrigins, 2);
  assert.match(err.join("\n"), /invalid origin/);

  // Real CLI: missing/invalid token and bad limits exit 2 without state or stdout.
  const cli = (args, env) =>
    spawnSync(process.execPath, [LAUNCHER_ENTRY, ...args], {
      env: { ...baseEnv, ...env },
      encoding: "utf8",
      timeout: 10000,
    });
  const noToken = cli(["bridge", "--state-file", stateFile, "--allow-origin", AGENT], {});
  assert.equal(noToken.status, 2);
  assert.match(noToken.stderr, /LIMES_HOST_BRIDGE_TOKEN must be set/);
  assert.equal(noToken.stdout, "");
  assert.equal(fs.existsSync(stateFile), false);

  const shortToken = cli(["bridge", "--state-file", stateFile, "--allow-origin", AGENT], {
    LIMES_HOST_BRIDGE_TOKEN: "abc",
  });
  assert.equal(shortToken.status, 2);
  assert.match(shortToken.stderr, /64-character lower-case hex token/);
  assert.equal(shortToken.stderr.includes("abc"), false);
  assert.equal(fs.existsSync(stateFile), false);

  const invalidLimits = cli(["bridge", "--state-file", stateFile, "--allow-origin", AGENT], {
    LIMES_HOST_BRIDGE_TOKEN: TOKEN,
    LIMES_HOST_BRIDGE_MAX_FILE_BYTES: "-5",
  });
  assert.equal(invalidLimits.status, 2);
  assert.match(invalidLimits.stderr, /LIMES_HOST_BRIDGE_MAX_FILE_BYTES/);
  assert.equal(fs.existsSync(stateFile), false);

  const invalidOrigin = cli(["bridge", "--allow-origin", "http://x/path"], { LIMES_HOST_BRIDGE_TOKEN: TOKEN });
  assert.equal(invalidOrigin.status, 2);
  assert.match(invalidOrigin.stderr, /--allow-origin/);

  const help = cli(["--help"], {});
  assert.equal(help.status, 0);
  assert.match(help.stdout, /bridge --state-file FILE --allow-origin LIST/);
});

// ---------------------------------------------------------------------------
// Real detached bridge child smoke on loopback with a scripted picker
// ---------------------------------------------------------------------------

function writePickerScript(base, pickFile) {
  const script = path.join(base, "picker.sh");
  const log = path.join(base, "picker.log");
  fs.writeFileSync(
    script,
    [
      "#!/bin/sh",
      `printf '%s|%s|%s\\n' "$LIMES_HOST_BRIDGE_PURPOSE" "\${LIMES_HOST_BRIDGE_TOKEN:+present}" "\${LIMES_CONSOLE_TOKEN:+present}" >> '${log}'`,
      `cat '${pickFile}'`,
      "",
    ].join("\n"),
  );
  return { script, log };
}

test("detached bridge child smoke: startHostBridge -> protocol -> stopHostBridge", async (t) => {
  const base = tmpDir(t, "limes-e2e-");
  const snap = path.join(base, "snap");
  writeFile(snap, "notes/readme.txt", "from the host folder\n");
  writeFile(snap, ".env", "SECRET=1");
  const dest = path.join(base, "dest");
  fs.mkdirSync(dest);
  const pickFile = path.join(base, "picked.txt");
  fs.writeFileSync(pickFile, "");
  const { script, log } = writePickerScript(base, pickFile);
  const stateFile = path.join(base, "state", "host-bridge.json");

  const hostEnv = {
    ...process.env,
    LIMES_HOST_BRIDGE_PICKER: "sh " + script,
    LIMES_HOST_BRIDGE_MAX_FILES: "5",
    LIMES_CONSOLE_TOKEN: "must-not-reach-bridge",
  };
  const started = await startHostBridge({
    stateFile,
    allowOrigins: [AGENT],
    token: TOKEN,
    hostEnv,
    timeoutMs: BRIDGE_START_TIMEOUT_MS,
  });
  t.after(async () => {
    if (fs.existsSync(stateFile)) {
      try {
        await stopHostBridge({ stateFile });
      } catch {
        // Best effort cleanup.
      }
    }
    if (started.ok && pidAlive(started.pid)) {
      try {
        process.kill(started.pid, "SIGKILL");
      } catch {
        // Already gone.
      }
    }
  });
  assert.equal(started.ok, true, started.error);
  assert.equal(started.token, TOKEN);
  assert.match(started.url, /^http:\/\/127\.0\.0\.1:\d+$/);
  assert.ok(started.origins.includes(AGENT));

  const stateText = fs.readFileSync(stateFile, "utf8");
  const state = JSON.parse(stateText);
  assert.equal(state.pid, started.pid);
  assert.equal(state.url, started.url);
  assert.deepEqual(state.origins, [AGENT]);
  assert.equal(typeof state.started_at, "number");
  assert.equal(stateText.includes(TOKEN), false, "the state file never contains the token");
  assertStateFileMode(stateFile);
  assert.deepEqual(await readBridgeState(stateFile), state);
  assert.deepEqual(await probeBridgeHealth(Number(new URL(started.url).port), 1500), { ok: true });

  // CORS preflight with the console origin; snapshot picker returns the host folder.
  const preflight = await request(started.url, {
    method: "OPTIONS",
    path: "/grants",
    headers: { origin: AGENT },
  });
  assert.equal(preflight.status, 204);
  assert.equal(preflight.headers["access-control-allow-origin"], AGENT);
  fs.writeFileSync(pickFile, snap + "\n");
  const snapshot = await api(started.url, TOKEN, "POST", "/grants", { purpose: "snapshot" });
  assert.equal(snapshot.status, 200);
  assert.equal(snapshot.json.name, "snap");
  assert.equal(snapshot.json.summary.files, 1);
  assert.deepEqual(snapshot.json.summary.skipped, [
    { path: ".env", kind: "file", reason: "secret pattern (never snapshotted)" },
  ]);
  const manifest = (await api(started.url, TOKEN, "GET", `/grants/${snapshot.json.grant_id}`)).json;
  assert.deepEqual(manifest.files.map((entry) => entry.path), ["notes/readme.txt"]);
  const bytes = await raw(started.url, TOKEN, "GET", filePath(snapshot.json.grant_id, "notes/readme.txt"));
  assert.equal(bytes.status, 200);
  assert.equal(bytes.text, "from the host folder\n");
  assert.equal(bytes.headers["content-disposition"], 'attachment; filename="readme.txt"');

  // Save flow: pick the destination, plan and write through the real child.
  fs.writeFileSync(pickFile, dest + "\n");
  const save = await api(started.url, TOKEN, "POST", "/grants", { purpose: "save" });
  assert.equal(save.status, 200);
  assert.equal(save.json.name, "dest");
  const plan = await api(started.url, TOKEN, "POST", `/grants/${save.json.grant_id}/plan`, {
    paths: ["outputs/report.md"],
  });
  assert.deepEqual(plan.json, {
    files: [{ path: "outputs/report.md", exists: false, changed_since_snapshot: false }],
    overwrites: [],
    changed_since_snapshot: [],
    requires_confirmation: false,
  });
  const written = await raw(
    started.url,
    TOKEN,
    "POST",
    filePath(save.json.grant_id, "outputs/report.md"),
    "saved by the bridge\n",
    { "content-type": "application/octet-stream" },
  );
  assert.equal(written.status, 200);
  assert.equal(fs.readFileSync(path.join(dest, "outputs", "report.md"), "utf8"), "saved by the bridge\n");

  // The scripted picker saw the purpose and never the token or console token.
  const logLines = fs.readFileSync(log, "utf8").trim().split("\n");
  assert.deepEqual(logLines, ["snapshot||", "save||"]);

  // stopHostBridge kills the child, removes the state file and leaves the port closed.
  const stopped = await stopHostBridge({ stateFile });
  assert.deepEqual(stopped, { stopped: true, pid: started.pid });
  await waitFor(() => !pidAlive(started.pid));
  assert.equal(fs.existsSync(stateFile), false);
  const after = await probeBridgeHealth(Number(new URL(started.url).port), 500);
  assert.equal(after.ok, false);

  // Idempotent second stop: nothing left to stop.
  const again = await stopHostBridge({ stateFile });
  assert.equal(again.stopped, false);
  assert.equal(again.reason, "absent");
});

test("detached bridge child smoke: clean SIGTERM removes its state file and exits 0", async (t) => {
  if (skipOnWindows(t, "POSIX SIGTERM semantics are unavailable on Windows")) return;
  const base = tmpDir(t, "limes-e2e-sigterm-");
  const snap = path.join(base, "snap");
  fs.mkdirSync(snap);
  writeFile(snap, "a.txt", "a");
  const pickFile = path.join(base, "picked.txt");
  fs.writeFileSync(pickFile, snap + "\n");
  const { script } = writePickerScript(base, pickFile);
  const stateFile = path.join(base, "state", "host-bridge.json");

  const child = spawn(
    process.execPath,
    [
      LAUNCHER_ENTRY,
      "bridge",
      "--state-file",
      stateFile,
      "--allow-origin",
      AGENT,
      "--picker",
      "sh " + script,
    ],
    {
      env: {
        PATH: process.env.PATH,
        HOME: process.env.HOME,
        LIMES_HOST_BRIDGE_TOKEN: TOKEN,
        LIMES_CONSOLE_TOKEN: "console-secret-must-not-leak",
      },
      stdio: ["ignore", "pipe", "pipe"],
      detached: true,
    },
  );
  let stdout = "";
  let stderr = "";
  child.stdout.on("data", (chunk) => {
    stdout += chunk;
  });
  child.stderr.on("data", (chunk) => {
    stderr += chunk;
  });
  const exited = new Promise((resolve) => child.once("exit", (code, signal) => resolve({ code, signal })));
  child.unref();
  t.after(() => {
    if (pidAlive(child.pid)) {
      try {
        process.kill(child.pid, "SIGKILL");
      } catch {
        // Already gone.
      }
    }
  });

  await waitFor(() => fs.existsSync(stateFile));
  const state = JSON.parse(fs.readFileSync(stateFile, "utf8"));
  assert.equal(state.pid, child.pid);
  assert.match(state.url, /^http:\/\/127\.0\.0\.1:\d+$/);
  assert.deepEqual(state.origins, [AGENT]);
  assert.equal(state.url.includes(TOKEN), false);

  await waitFor(() => stdout.includes(`limes-host-bridge listening on ${state.url}`));
  assert.equal(stdout.includes(TOKEN), false, "the token is never printed");
  assert.equal(stderr.includes(TOKEN), false);
  const health = await request(state.url, { path: "/health" });
  assert.equal(health.status, 200);
  assert.deepEqual(health.json, { ok: true, service: BRIDGE_SERVICE });

  // A clean SIGTERM lets the bridge shut down, remove its state file and exit 0.
  process.kill(child.pid, "SIGTERM");
  const exit = await Promise.race([
    exited,
    new Promise((_, reject) => setTimeout(() => reject(new Error("bridge did not exit after SIGTERM")), 5000)),
  ]);
  assert.equal(exit.code, 0);
  assert.equal(exit.signal, null);
  await waitFor(() => !fs.existsSync(stateFile), { timeoutMs: 2000 });
  assert.equal(fs.existsSync(stateFile), false);
  assert.equal(pidAlive(child.pid), false);
  assert.equal(stdout.includes(TOKEN), false);
  assert.equal(stderr.includes(TOKEN), false);
});

test("detached bridge child smoke: LIMES_HOST_BRIDGE_PICKER env override and limit env are honored", async (t) => {
  const base = tmpDir(t, "limes-e2e-env-");
  const snap = path.join(base, "snap");
  writeFile(snap, "a.txt", "aaa");
  writeFile(snap, "b.txt", "bbb");
  const pickFile = path.join(base, "picked.txt");
  fs.writeFileSync(pickFile, snap + "\n");
  const { script } = writePickerScript(base, pickFile);
  const stateFile = path.join(base, "state", "host-bridge.json");

  // The env override (no --picker flag) and the limit env are forwarded by up.
  const started = await startHostBridge({
    stateFile,
    allowOrigins: [AGENT],
    token: TOKEN,
    hostEnv: {
      ...process.env,
      LIMES_HOST_BRIDGE_PICKER: "sh " + script,
      LIMES_HOST_BRIDGE_MAX_FILES: "1",
    },
    timeoutMs: BRIDGE_START_TIMEOUT_MS,
  });
  t.after(async () => {
    if (fs.existsSync(stateFile)) {
      try {
        await stopHostBridge({ stateFile });
      } catch {
        // Best effort.
      }
    }
    if (started.ok && pidAlive(started.pid)) {
      try {
        process.kill(started.pid, "SIGKILL");
      } catch {
        // Already gone.
      }
    }
  });
  assert.equal(started.ok, true, started.error);
  const tooMany = await api(started.url, TOKEN, "POST", "/grants", { purpose: "snapshot" });
  assert.equal(tooMany.status, 413);
  assert.equal(
    tooMany.json.error,
    "folder snapshot is too large: 2 files / 6 bytes (bridge limit 1 files, 134217728 bytes; per file 33554432)",
  );
  const stopped = await stopHostBridge({ stateFile });
  assert.equal(stopped.stopped, true);
  await waitFor(() => !pidAlive(started.pid));
});
