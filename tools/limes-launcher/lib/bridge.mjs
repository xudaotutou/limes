// Loopback host bridge for local folder snapshot and save-to-folder (P2, ADR 0034).
//
// Pure Node standard library only: http, fs, path, crypto, child_process. The bridge
// binds 127.0.0.1:<ephemeral> and never accepts a folder path from the browser: the
// only way a folder enters is the host-owned picker. Grants live in memory and are
// dropped when the process exits; no folder path is persisted or logged.
//
// The protocol is shared with the Linux host entry (docs/adr/0034-local-host-bridge.md
// section 2). Every response is `Cache-Control: no-store` + `X-Content-Type-Options:
// nosniff` (except a successful preflight), and errors are JSON `{"error": "..."}`
// without absolute host paths or the bearer token.

import crypto from "node:crypto";
import fs from "node:fs";
import fsp from "node:fs/promises";
import http from "node:http";
import path from "node:path";
import { spawn as spawnDefault } from "node:child_process";

export const BRIDGE_SERVICE = "limes-host-bridge";
export const MAX_GRANTS = 64;
export const MAX_SKIPPED_ENTRIES = 200;
export const MAX_PLAN_PATHS = 200;
export const JSON_BODY_LIMIT = 64 * 1024;
export const PICKER_TIMEOUT_MS = 10 * 60 * 1000;
export const MAX_LIMIT_VALUE = 2147483647;

export const DEFAULT_LIMITS = Object.freeze({
  maxFiles: 200,
  maxBytes: 128 * 1024 * 1024,
  maxFileBytes: 32 * 1024 * 1024,
});

export const LIMIT_ENV_VARS = Object.freeze({
  maxFiles: "LIMES_HOST_BRIDGE_MAX_FILES",
  maxBytes: "LIMES_HOST_BRIDGE_MAX_BYTES",
  maxFileBytes: "LIMES_HOST_BRIDGE_MAX_FILE_BYTES",
});

export const PICKER_UNAVAILABLE_LINUX =
  "no native folder picker available on this host (install zenity or kdialog, or set LIMES_HOST_BRIDGE_PICKER)";
export const PICKER_UNAVAILABLE_WINDOWS =
  "no native folder picker available on this host (PowerShell FolderBrowserDialog could not be started; set LIMES_HOST_BRIDGE_PICKER)";
export const PICKER_FAILED_LINUX =
  "the folder picker failed to run; install zenity or kdialog, or set a working LIMES_HOST_BRIDGE_PICKER";
export const PICKER_FAILED_WINDOWS =
  "the folder picker failed to run; set LIMES_HOST_BRIDGE_PICKER to a working picker command";
export const PICKER_UNAVAILABLE_MACOS =
  "no native folder picker available on this host (osascript could not be started; set LIMES_HOST_BRIDGE_PICKER)";
export const PICKER_FAILED_MACOS =
  "the folder picker failed to run; set LIMES_HOST_BRIDGE_PICKER to a working picker command";
const PICKER_FAILED = (platform) =>
  platform === "win32" ? PICKER_FAILED_WINDOWS : platform === "darwin" ? PICKER_FAILED_MACOS : PICKER_FAILED_LINUX;
const PICKER_UNAVAILABLE = (platform) =>
  platform === "win32" ? PICKER_UNAVAILABLE_WINDOWS : platform === "darwin" ? PICKER_UNAVAILABLE_MACOS : PICKER_UNAVAILABLE_LINUX;

const SECRET_REASON = "secret pattern (never snapshotted)";
const VCS_DIR_REASON = "skipped VCS/build directory";
const BUILD_DIR_REASON = "skipped build directory";

// Case-sensitive directory names (ADR 0034 section 2).
export const VCS_DIR_NAMES = Object.freeze([".git", ".hg", ".svn", ".jj"]);
export const BUILD_DIR_NAMES = Object.freeze([
  "node_modules",
  "target",
  "_build",
  ".mooncakes",
  "__pycache__",
  ".venv",
  "venv",
  "dist",
]);
export const SECRET_DIR_NAMES = Object.freeze([".ssh", ".aws", ".gnupg", ".kube"]);
export const SECRET_FILE_NAMES = Object.freeze([
  ".netrc",
  ".npmrc",
  ".git-credentials",
  ".pgpass",
  ".htpasswd",
]);

const VCS_DIR_SET = new Set(VCS_DIR_NAMES);
const BUILD_DIR_SET = new Set(BUILD_DIR_NAMES);
const SECRET_DIR_SET = new Set(SECRET_DIR_NAMES);
const SECRET_FILE_SET = new Set(SECRET_FILE_NAMES);
const SECRET_ID_PREFIXES = ["id_rsa", "id_ed25519", "id_ecdsa", "id_dsa"];
const SECRET_SUFFIXES = [".pem", ".key", ".p12", ".pfx"];

// Host environment variables a bridge child or folder picker must never inherit: the
// console token, provider keys and Git tokens. Like the Linux bridge's filtered env,
// ordinary variables (PATH, HOME, picker helper vars, ...) pass through so a host-owned
// picker command works; the list is matched case-insensitively.
const ENV_DENYLIST = new Set([
  "LIMES_API_KEY",
  "LIMES_CONSOLE_TOKEN",
  "LIMES_PROVIDER_KEY",
  "LIMES_PROVIDER_KEY_FILE",
  "LIMES_GIT_TOKEN",
  "LIMES_GIT_TOKEN_FILE",
  "LIMES_MCP_INTERNAL_TOKEN",
  "LIMES_HOST_BRIDGE_TOKEN",
  "OPENAI_API_KEY",
  "ANTHROPIC_API_KEY",
  "DEEPSEEK_API_KEY",
  "GEMINI_API_KEY",
  "AZURE_OPENAI_API_KEY",
]);

export class BridgeError extends Error {
  constructor(status, message, options = {}) {
    super(message);
    this.name = "BridgeError";
    this.status = status;
    this.extra = options.extra ?? null;
    this.headers = options.headers ?? null;
  }
}

// ---------------------------------------------------------------------------
// Environment filtering
// ---------------------------------------------------------------------------

// Copy the host environment minus secrets (console token, provider/Git/MCP tokens, and
// any inherited bridge token). Everything else, including LIMES_HOST_BRIDGE_PICKER and
// LIMES_HOST_BRIDGE_MAX_*, passes through; only string values are kept.
export function filterHostEnv(env = {}) {
  const out = {};
  if (!env || typeof env !== "object") return out;
  for (const [key, value] of Object.entries(env)) {
    if (typeof value !== "string") continue;
    if (ENV_DENYLIST.has(key.toUpperCase())) continue;
    out[key] = value;
  }
  return out;
}

// Environment for the host-owned picker command: filtered host environment plus the
// purpose, never the bridge token or any console/provider secret.
export function pickerEnv(env, purpose) {
  const filtered = filterHostEnv(env);
  delete filtered.LIMES_HOST_BRIDGE_TOKEN;
  filtered.LIMES_HOST_BRIDGE_PURPOSE = purpose;
  return filtered;
}

// ---------------------------------------------------------------------------
// Snapshot walker: skip predicates
// ---------------------------------------------------------------------------

export function isVcsDirName(name) {
  return VCS_DIR_SET.has(name);
}

export function isBuildDirName(name) {
  return BUILD_DIR_SET.has(name);
}

export function isSecretDirName(name) {
  return SECRET_DIR_SET.has(String(name).toLowerCase());
}

// Reason to skip a directory, or null when the walker should descend into it.
// VCS/build names are case-sensitive; secret dirs are matched as listed.
export function dirSkipReason(name) {
  if (VCS_DIR_SET.has(name)) return VCS_DIR_REASON;
  if (BUILD_DIR_SET.has(name)) return BUILD_DIR_REASON;
  // Secret dir names match case-insensitively, like the secret file patterns.
  if (SECRET_DIR_SET.has(String(name).toLowerCase())) return SECRET_REASON;
  return null;
}

// Secret files are matched case-insensitively (basename only).
export function isSecretFileName(name) {
  const lower = String(name).toLowerCase();
  if (lower.startsWith(".env")) return true;
  for (const prefix of SECRET_ID_PREFIXES) {
    if (lower.startsWith(prefix)) return true;
  }
  for (const suffix of SECRET_SUFFIXES) {
    if (lower.endsWith(suffix)) return true;
  }
  if (lower === "credentials" || lower.startsWith("credentials.")) return true;
  if (SECRET_FILE_SET.has(lower)) return true;
  if (lower.startsWith("secrets.")) return true;
  return false;
}

export function secretFileReason(name) {
  return isSecretFileName(name) ? SECRET_REASON : null;
}

// ---------------------------------------------------------------------------
// Limits
// ---------------------------------------------------------------------------

export function validateBridgeLimits(limits = {}) {
  const merged = { ...DEFAULT_LIMITS, ...(limits ?? {}) };
  for (const key of Object.keys(DEFAULT_LIMITS)) {
    const value = merged[key];
    if (!Number.isSafeInteger(value) || value < 1 || value > MAX_LIMIT_VALUE) {
      throw new Error(`bridge limit ${key} must be an integer between 1 and ${MAX_LIMIT_VALUE}`);
    }
  }
  return merged;
}

// Read LIMES_HOST_BRIDGE_MAX_FILES / MAX_BYTES / MAX_FILE_BYTES. Unset or blank uses
// the default; anything else that is not a positive whole number (1..2147483647) is
// a startup error naming the variable (the same limits the Linux bridge accepts).
export function resolveBridgeLimits(env = {}) {
  const overrides = {};
  for (const [key, name] of Object.entries(LIMIT_ENV_VARS)) {
    const raw = env?.[name];
    if (raw === undefined || raw === null) continue;
    const text = String(raw).trim();
    if (text === "") continue;
    if (!/^\d+$/.test(text)) {
      throw new Error(
        `${name} must be a positive whole number of bytes or files, got ${JSON.stringify(text)}`,
      );
    }
    const value = Number(text);
    if (!Number.isSafeInteger(value) || value < 1 || value > MAX_LIMIT_VALUE) {
      throw new Error(`${name} must be between 1 and ${MAX_LIMIT_VALUE}, got ${JSON.stringify(text)}`);
    }
    overrides[key] = value;
  }
  return validateBridgeLimits(overrides);
}

// ---------------------------------------------------------------------------
// Hashing and relative paths
// ---------------------------------------------------------------------------

export function sha256Buffer(data) {
  return crypto.createHash("sha256").update(data).digest("hex");
}

export function sha256Hex(data) {
  return crypto.createHash("sha256").update(data).digest("hex");
}

// SHA-256 of a regular file. Streams real files so hashing a large existing export
// target does not load it into memory; a test `io` may expose readFile instead.
export async function sha256File(filePath, io = fsp) {
  if (io === fsp || typeof io.createReadStream === "function") {
    const hash = crypto.createHash("sha256");
    await new Promise((resolve, reject) => {
      const stream = fs.createReadStream(filePath);
      stream.on("data", (chunk) => hash.update(chunk));
      stream.on("error", reject);
      stream.on("end", resolve);
    });
    return hash.digest("hex");
  }
  const data = await io.readFile(filePath);
  return sha256Hex(data);
}

// A bridge-relative path: POSIX "/" separators, no leading "/", no drive letter, no
// backslash, no NUL, no empty/./.. segment. Messages follow the Linux bridge.
// For write/plan targets ":" (Windows alternate data streams and drive-relative
// paths) is refused too; snapshot reads pass `{allowColon:true}` because they only
// ever name an exact manifest entry (and a Linux-picked folder may contain ":").
export function validateRelPath(value, { allowColon = false } = {}) {
  if (typeof value !== "string") {
    throw new BridgeError(400, "path must be a string");
  }
  if (value.length === 0) {
    throw new BridgeError(400, "path must not be empty");
  }
  if (value.length > 4096) {
    throw new BridgeError(400, "path is too long");
  }
  if (value.includes("\0")) {
    throw new BridgeError(400, "path must not contain a NUL byte");
  }
  if (value.includes("\\")) {
    throw new BridgeError(400, `path must use \`/\` separators: ${value}`);
  }
  if (value.startsWith("/") || (!allowColon && /^[A-Za-z]:/.test(value))) {
    throw new BridgeError(400, `path must be relative: ${value}`);
  }
  if (value.endsWith("/")) {
    throw new BridgeError(400, `path must not end with \`/\`: ${value}`);
  }
  for (const part of value.split("/")) {
    if (part === "") {
      throw new BridgeError(400, `path is not normalized: ${value}`);
    }
    if (part === "." || part === "..") {
      throw new BridgeError(400, `path must not contain \`.\` or \`..\` segments: ${value}`);
    }
    if (!allowColon && part.includes(":")) {
      throw new BridgeError(400, `path must not contain \`:\` characters: ${value}`);
    }
  }
  return value;
}

export function relSegments(rel) {
  return rel.split("/");
}

// ---------------------------------------------------------------------------
// Snapshot walker
// ---------------------------------------------------------------------------

// Byte-wise UTF-8 path order, matching the Linux bridge's sort and POSIX path order.
function utf8Compare(left, right) {
  return Buffer.compare(Buffer.from(String(left), "utf8"), Buffer.from(String(right), "utf8"));
}

function limitError(limits, files, bytes) {
  return new BridgeError(
    413,
    `folder snapshot is too large: ${files} files / ${bytes} bytes (bridge limit ${limits.maxFiles} files, ${limits.maxBytes} bytes; per file ${limits.maxFileBytes})`,
  );
}

// Walk a folder deterministically. `io` is injectable for tests (readdir / lstat /
// readFile); the default is node:fs/promises. Returns
// `{manifest, baseline, summary}` where manifest is sorted `[{path,size,sha256}]`,
// baseline is a null-prototype `{path: {size, sha256}}` and summary is
// `{files, bytes, skipped, truncated}`.
export async function walkFolder(
  root,
  { limits = DEFAULT_LIMITS, io = fsp, maxSkipped = MAX_SKIPPED_ENTRIES } = {},
) {
  const lim = validateBridgeLimits(limits);
  const files = [];
  const skipped = [];
  let bytes = 0;

  async function visit(rel) {
    const dirPath = rel === "" ? root : path.join(root, ...relSegments(rel));
    let names;
    try {
      names = await io.readdir(dirPath);
    } catch {
      if (rel === "") {
        throw new BridgeError(400, "the selected folder could not be read");
      }
      skipped.push({ path: rel, kind: "dir", reason: "unreadable" });
      return;
    }
    names.sort(utf8Compare);
    for (const name of names) {
      const childRel = rel === "" ? name : rel + "/" + name;
      const childPath = path.join(root, ...relSegments(childRel));
      let stats;
      try {
        stats = await io.lstat(childPath);
      } catch {
        skipped.push({ path: childRel, kind: "file", reason: "unreadable" });
        continue;
      }
      if (stats.isSymbolicLink()) {
        skipped.push({ path: childRel, kind: "file", reason: "symlink" });
        continue;
      }
      if (stats.isDirectory()) {
        const reason = dirSkipReason(name);
        if (reason) {
          skipped.push({ path: childRel, kind: "dir", reason });
          continue;
        }
        await visit(childRel);
        continue;
      }
      if (!stats.isFile()) {
        skipped.push({ path: childRel, kind: "file", reason: "not a regular file" });
        continue;
      }
      if (isSecretFileName(name)) {
        skipped.push({ path: childRel, kind: "file", reason: SECRET_REASON });
        continue;
      }
      const declaredSize = stats.size;
      if (declaredSize > lim.maxFileBytes) {
        throw limitError(lim, files.length + 1, bytes + declaredSize);
      }
      if (files.length + 1 > lim.maxFiles) {
        throw limitError(lim, files.length + 1, bytes + declaredSize);
      }
      if (bytes + declaredSize > lim.maxBytes) {
        throw limitError(lim, files.length + 1, bytes + declaredSize);
      }
      let data;
      try {
        data = await io.readFile(childPath);
      } catch {
        skipped.push({ path: childRel, kind: "file", reason: "unreadable" });
        continue;
      }
      const size = data.length;
      if (size > lim.maxFileBytes) {
        throw limitError(lim, files.length + 1, bytes + size);
      }
      if (files.length + 1 > lim.maxFiles) {
        throw limitError(lim, files.length + 1, bytes + size);
      }
      if (bytes + size > lim.maxBytes) {
        throw limitError(lim, files.length + 1, bytes + size);
      }
      files.push({ path: childRel, size, sha256: sha256Hex(data) });
      bytes += size;
    }
  }

  await visit("");

  const compare = (a, b) => utf8Compare(a.path, b.path);
  files.sort(compare);
  skipped.sort(compare);

  // Up to 200 skipped entries are listed; when more exist the list is cut to 200
  // and the last kept entry's reason becomes "truncated" (same rule as Linux).
  let truncated = false;
  let keptSkipped = skipped;
  if (skipped.length > maxSkipped) {
    truncated = true;
    keptSkipped = skipped.slice(0, maxSkipped);
    if (keptSkipped.length > 0) {
      keptSkipped[keptSkipped.length - 1] = {
        ...keptSkipped[keptSkipped.length - 1],
        reason: "truncated",
      };
    }
  }

  const baseline = Object.create(null);
  for (const file of files) baseline[file.path] = { size: file.size, sha256: file.sha256 };
  return {
    manifest: files,
    baseline,
    summary: { files: files.length, bytes, skipped: keptSkipped, truncated },
  };
}

// ---------------------------------------------------------------------------
// Origins, Host, bearer token
// ---------------------------------------------------------------------------

// Normalize an Origin/allowlist entry to `scheme://host[:port]`, or null.
export function normalizeOrigin(value) {
  if (typeof value !== "string") return null;
  const text = value.trim();
  if (!/^https?:\/\//i.test(text)) return null;
  let url;
  try {
    url = new URL(text);
  } catch {
    return null;
  }
  if (url.protocol !== "http:" && url.protocol !== "https:") return null;
  if (url.username || url.password) return null;
  if (url.search || url.hash) return null;
  if (url.pathname !== "/" && url.pathname !== "") return null;
  if (text.replace(/\/+$/, "").toLowerCase() !== url.origin.toLowerCase()) return null;
  return url.origin;
}

// Parse a comma-separated string or an array of origins. Empty entries are ignored;
// an invalid entry throws BridgeError(400). Callers decide whether an empty result
// means "use defaults" or an error.
export function parseOriginList(input) {
  const entries = [];
  const raw = Array.isArray(input) ? input : typeof input === "string" ? [input] : [];
  for (const item of raw) {
    if (typeof item !== "string") {
      throw new BridgeError(400, "invalid origin in the allowlist");
    }
    for (const part of item.split(",")) {
      const text = part.trim();
      if (text !== "") entries.push(text);
    }
  }
  const origins = [];
  for (const entry of entries) {
    const normalized = normalizeOrigin(entry);
    if (normalized === null) {
      throw new BridgeError(
        400,
        `invalid origin ${JSON.stringify(entry)}; expected scheme://host[:port]`,
      );
    }
    if (!origins.includes(normalized)) origins.push(normalized);
  }
  return origins;
}

// Resolve the CORS allowlist, defaulting to the console loopback origins when none
// were configured (`{port}` is the bridge's actual ephemeral port).
export function resolveOrigins(origins, port) {
  let list = [];
  if (origins !== null && origins !== undefined) {
    if (typeof origins !== "string" && !Array.isArray(origins)) {
      throw new Error("bridge origins must be a comma-separated string or an array");
    }
    list = parseOriginList(origins);
  }
  if (list.length === 0) {
    list = [`http://127.0.0.1:${port}`, `http://localhost:${port}`];
  }
  return list;
}

// Host header must name loopback; the port is optional but, when present, must be
// the bridge's actual port (DNS-rebinding defence).
export function isAllowedHostHeader(hostHeader, port) {
  if (typeof hostHeader !== "string") return false;
  const host = hostHeader.trim().toLowerCase();
  if (host === "") return false;
  for (const name of ["127.0.0.1", "localhost", "[::1]"]) {
    if (host === name || host === `${name}:${port}`) return true;
  }
  return false;
}

// Constant-time bearer check; never echoes either value.
export function bearerTokenMatches(headerValue, token) {
  if (typeof headerValue !== "string" || typeof token !== "string") return false;
  const match = /^Bearer\s+(\S+)\s*$/i.exec(headerValue.trim());
  if (!match) return false;
  const given = Buffer.from(match[1], "utf8");
  const expected = Buffer.from(token, "utf8");
  if (given.length !== expected.length) return false;
  return crypto.timingSafeEqual(given, expected);
}

// ---------------------------------------------------------------------------
// Host picker
// ---------------------------------------------------------------------------

// Windows native folder picker: PowerShell STA FolderBrowserDialog. The script
// prints the chosen directory (UTF-8) and exits 0, prints nothing and exits 0 on
// cancel, and exits 2 on a real picker failure.
export const WINDOWS_PICKER_SCRIPT = [
  "$ErrorActionPreference = 'Stop'",
  "try {",
  "  Add-Type -AssemblyName System.Windows.Forms",
  "  [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)",
  "  $dialog = New-Object System.Windows.Forms.FolderBrowserDialog",
  "  if ($env:LIMES_HOST_BRIDGE_PURPOSE -eq 'save') { $dialog.Description = 'Choose a destination folder for Limes files' } else { $dialog.Description = 'Choose a folder to snapshot for Limes' }",
  "  $dialog.ShowNewFolderButton = $true",
  "  if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { [Console]::Out.WriteLine($dialog.SelectedPath) }",
  "  exit 0",
  "} catch {",
  "  [Console]::Error.WriteLine($_.Exception.Message)",
  "  exit 2",
  "}",
].join("\n");

export function buildWindowsPickerInvocation({ powershell = "powershell.exe" } = {}) {
  return {
    command: powershell,
    args: ["-NoLogo", "-NoProfile", "-NonInteractive", "-STA", "-Command", WINDOWS_PICKER_SCRIPT],
  };
}

// macOS native folder picker: osascript's choose folder, returning a POSIX path. The
// purpose comes from LIMES_HOST_BRIDGE_PURPOSE (set by the bridge for each picker call);
// a cancel makes osascript exit non-zero, which runPicker treats as a cancellation.
export const MACOS_PICKER_SCRIPT = [
  'set p to system attribute "LIMES_HOST_BRIDGE_PURPOSE"',
  'if p is "save" then',
  '  set f to choose folder with prompt "Choose a destination folder for Limes files"',
  "else",
  '  set f to choose folder with prompt "Choose a folder to snapshot for Limes"',
  "end if",
  "return POSIX path of f",
].join("\n");

export function buildMacPickerInvocation({ osascript = "osascript" } = {}) {
  return { command: osascript, args: ["-e", MACOS_PICKER_SCRIPT] };
}

// Turn a `--picker` / LIMES_HOST_BRIDGE_PICKER override, an injected function or an
// explicit descriptor into the picker descriptor the bridge invokes.
export function resolvePickerDescriptor({ picker = null, platform = process.platform } = {}) {
  if (typeof picker === "function") return { type: "function", run: picker };
  if (picker && typeof picker === "object") {
    if (picker.type === "command" && typeof picker.command === "string" && picker.command.trim() !== "") {
      return { type: "command", command: picker.command.trim() };
    }
    if (picker.type === "windows" || picker.type === "auto") return picker;
    if (typeof picker.run === "function") return { type: "function", run: picker.run };
  }
  if (typeof picker === "string" && picker.trim() !== "") {
    return { type: "command", command: picker.trim() };
  }
  if (platform === "win32") return { type: "windows" };
  if (platform === "darwin") return { type: "macos" };
  return {
    type: "auto",
    candidates: [
      { command: "zenity", args: ["--file-selection", "--directory"] },
      { command: "kdialog", args: ["--getexistingdirectory"] },
    ],
  };
}

function firstLine(text) {
  return String(text ?? "").split(/\r?\n/)[0].trim();
}

function normalizePickerResult(result) {
  if (result === null || result === undefined) return { status: "cancelled" };
  if (typeof result === "string") {
    const text = result.trim();
    return text === "" ? { status: "cancelled" } : { status: "selected", path: text };
  }
  if (typeof result === "object") {
    if (result.status === "selected" && typeof result.path === "string" && result.path.trim() !== "") {
      return { status: "selected", path: result.path.trim() };
    }
    if (result.status === "cancelled") return { status: "cancelled" };
    if (result.status === "unavailable") {
      return {
        status: "unavailable",
        message:
          typeof result.message === "string" && result.message !== ""
            ? result.message
            : "the folder picker is unavailable",
      };
    }
  }
  return { status: "cancelled" };
}

function runSubprocess({ command, args, env, timeoutMs, spawn, onSpawn }) {
  return new Promise((resolve) => {
    let settled = false;
    let child = null;
    let timer = null;
    const chunks = [];
    let stdoutLen = 0;
    const finish = (result) => {
      if (settled) return;
      settled = true;
      if (timer) clearTimeout(timer);
      resolve(result);
    };
    try {
      child = spawn(command, args, {
        env,
        stdio: ["ignore", "pipe", "pipe"],
        windowsHide: true,
      });
    } catch (error) {
      finish({ error, code: null, stdout: "", timedOut: false });
      return;
    }
    if (!child || typeof child.on !== "function") {
      finish({ error: new Error("spawn did not return a process"), code: null, stdout: "", timedOut: false });
      return;
    }
    if (typeof onSpawn === "function") {
      try {
        onSpawn(child);
      } catch {
        // Best effort: cancellation bookkeeping must not break the picker.
      }
    }
    if (child.stdout && typeof child.stdout.on === "function") {
      child.stdout.on("data", (chunk) => {
        if (stdoutLen >= 65536) return;
        const text = chunk.toString("utf8");
        chunks.push(text);
        stdoutLen += text.length;
      });
    }
    if (child.stderr && typeof child.stderr.on === "function") {
      child.stderr.on("data", () => {});
    }
    child.on("error", (error) => {
      finish({ error, code: null, stdout: chunks.join(""), timedOut: false });
    });
    child.on("close", (code) => {
      finish({ error: null, code, stdout: chunks.join(""), timedOut: false });
    });
    timer = setTimeout(() => {
      try {
        child.kill("SIGTERM");
      } catch {
        // Already gone.
      }
      finish({ error: null, code: null, stdout: chunks.join(""), timedOut: true });
    }, Math.max(1, timeoutMs));
    if (timer && typeof timer.unref === "function") timer.unref();
  });
}

// Run the configured picker. Returns one of:
//   {status:"selected", path}
//   {status:"cancelled"}
//   {status:"unavailable", message}
// `picker` may be an injected function, a descriptor (`{type:"command"|"windows"|
// "auto"}`), a command string, or null/undefined for the platform default.
export async function runPicker(
  picker,
  {
    purpose = "snapshot",
    env = {},
    platform = process.platform,
    timeoutMs = PICKER_TIMEOUT_MS,
    spawn = spawnDefault,
    onSpawn = null,
  } = {},
) {
  const descriptor = resolvePickerDescriptor({ picker, platform });
  const childEnv = pickerEnv(env, purpose);

  if (descriptor.type === "function") {
    try {
      return normalizePickerResult(await descriptor.run({ purpose, env: childEnv, platform }));
    } catch {
      return {
        status: "unavailable",
        message: PICKER_FAILED(platform),
      };
    }
  }

  if (descriptor.type === "command") {
    let command;
    let args;
    if (platform === "win32") {
      command = env.ComSpec || env.COMSPEC || "cmd.exe";
      args = ["/d", "/s", "/c", descriptor.command];
    } else {
      command = "/bin/sh";
      args = ["-c", descriptor.command];
    }
    const result = await runSubprocess({ command, args, env: childEnv, timeoutMs, spawn, onSpawn });
    if (result.timedOut) return { status: "unavailable", message: "the folder picker timed out" };
    if (result.error) {
      if (platform === "win32" || platform === "darwin") {
        return {
          status: "unavailable",
          message: result.error.code === "ENOENT" ? PICKER_UNAVAILABLE(platform) : PICKER_FAILED(platform),
        };
      }
      // Linux command overrides historically report a failed picker for any spawn error.
      return { status: "unavailable", message: PICKER_FAILED_LINUX };
    }
    // A custom picker command follows the Linux rule: non-zero or empty output is a
    // cancellation; the first line of stdout is the chosen directory.
    if (result.code !== 0) return { status: "cancelled" };
    const line = firstLine(result.stdout);
    return line === "" ? { status: "cancelled" } : { status: "selected", path: line };
  }

  if (descriptor.type === "macos") {
    const invocation = buildMacPickerInvocation(
      descriptor.osascript ? { osascript: descriptor.osascript } : {},
    );
    const result = await runSubprocess({
      command: invocation.command,
      args: invocation.args,
      env: childEnv,
      timeoutMs,
      spawn,
      onSpawn,
    });
    if (result.timedOut) return { status: "unavailable", message: "the native folder picker timed out" };
    if (result.error) return { status: "unavailable", message: PICKER_UNAVAILABLE_MACOS };
    if (result.code === 0) {
      const line = firstLine(result.stdout);
      return line === "" ? { status: "cancelled" } : { status: "selected", path: line };
    }
    // osascript exits non-zero when the person cancels (-128); treat it as cancellation.
    return { status: "cancelled" };
  }

  if (descriptor.type === "windows") {
    const invocation = buildWindowsPickerInvocation(
      descriptor.powershell ? { powershell: descriptor.powershell } : {},
    );
    const result = await runSubprocess({
      command: invocation.command,
      args: invocation.args,
      env: childEnv,
      timeoutMs,
      spawn,
      onSpawn,
    });
    if (result.timedOut) return { status: "unavailable", message: "the native folder picker timed out" };
    if (result.error) return { status: "unavailable", message: PICKER_UNAVAILABLE_WINDOWS };
    if (result.code === 0) {
      const line = firstLine(result.stdout);
      return line === "" ? { status: "cancelled" } : { status: "selected", path: line };
    }
    return { status: "unavailable", message: PICKER_FAILED_WINDOWS };
  }

  if (descriptor.type === "auto") {
    const candidates =
      Array.isArray(descriptor.candidates) && descriptor.candidates.length > 0
        ? descriptor.candidates
        : resolvePickerDescriptor({ picker: null, platform: "linux" }).candidates;
    for (const candidate of candidates) {
      if (!candidate || typeof candidate.command !== "string") continue;
      const result = await runSubprocess({
        command: candidate.command,
        args: Array.isArray(candidate.args) ? candidate.args : [],
        env: childEnv,
        timeoutMs,
        spawn,
        onSpawn,
      });
      if (result.error && result.error.code === "ENOENT") continue;
      if (result.timedOut) return { status: "unavailable", message: "the native folder picker timed out" };
      if (result.error) continue;
      if (result.code === 0) {
        const line = firstLine(result.stdout);
        return line === "" ? { status: "cancelled" } : { status: "selected", path: line };
      }
      // zenity/kdialog exit non-zero on cancel.
      return { status: "cancelled" };
    }
    return { status: "unavailable", message: PICKER_UNAVAILABLE(platform) };
  }

  return { status: "unavailable", message: PICKER_UNAVAILABLE(platform) };
}

// ---------------------------------------------------------------------------
// Filesystem helpers for grants
// ---------------------------------------------------------------------------

function folderName(root) {
  const base = path.basename(root);
  if (!base || base === "/" || base === "\\" || base === ".") return "folder";
  return base;
}

function contentDispositionFilename(rel) {
  const base = String(rel).split("/").pop() ?? "file";
  const safe = base.replace(/[^\x20-\x7e]/g, "_").replace(/["\\]/g, "_");
  return safe.length > 0 ? safe : "file";
}

const DESTINATION_GONE = "the destination folder is no longer available; re-pick the folder";

async function ensureDestinationRoot(root, io) {
  let stats;
  try {
    stats = await io.lstat(root);
  } catch {
    throw new BridgeError(409, DESTINATION_GONE);
  }
  if (stats.isSymbolicLink() || !stats.isDirectory()) {
    throw new BridgeError(409, DESTINATION_GONE);
  }
}

// Inspect a save destination path beneath root without following symlinks. Returns
// `{exists:false}` when the target (or a parent) is missing, or
// `{exists:true, stats, target}` for an existing regular file. Throws (same facts
// and sentences as the Linux bridge):
//   400 refusing to write through a symlink (target, parent or component)
//   400 a parent of this path is not a directory
//   409 target is a directory / not a regular file / root gone
async function inspectDestination(root, rel, io) {
  await ensureDestinationRoot(root, io);
  const parts = relSegments(rel);
  let current = root;
  for (let i = 0; i < parts.length - 1; i++) {
    current = path.join(current, parts[i]);
    let stats;
    try {
      stats = await io.lstat(current);
    } catch (error) {
      if (error && error.code === "ENOENT") return { exists: false, stats: null, target: null };
      throw new BridgeError(409, DESTINATION_GONE);
    }
    if (stats.isSymbolicLink()) {
      throw new BridgeError(400, `refusing to write through a symlink: ${rel}`);
    }
    if (!stats.isDirectory()) {
      throw new BridgeError(400, `a parent of this path is not a directory: ${rel}`);
    }
  }
  const target = path.join(root, ...parts);
  let stats;
  try {
    stats = await io.lstat(target);
  } catch (error) {
    if (error && error.code === "ENOENT") return { exists: false, stats: null, target };
    throw new BridgeError(409, DESTINATION_GONE);
  }
  if (stats.isSymbolicLink()) {
    throw new BridgeError(400, `refusing to write through a symlink: ${rel}`);
  }
  if (stats.isDirectory()) {
    throw new BridgeError(409, `destination path is an existing directory: ${rel}`);
  }
  if (!stats.isFile()) {
    throw new BridgeError(409, `destination path is not a regular file: ${rel}`);
  }
  return { exists: true, stats, target };
}

// Snapshot read: follow nothing. Returns the absolute path of the regular file, or
// null when the file is missing, a symlink, a directory, or a parent is not a
// directory (all "changed since snapshot" facts for the caller).
async function inspectSnapshotTarget(root, rel, io) {
  let stats;
  try {
    stats = await io.lstat(root);
  } catch {
    return null;
  }
  if (stats.isSymbolicLink() || !stats.isDirectory()) return null;
  const parts = relSegments(rel);
  let current = root;
  for (let i = 0; i < parts.length; i++) {
    current = path.join(current, parts[i]);
    try {
      stats = await io.lstat(current);
    } catch {
      return null;
    }
    if (stats.isSymbolicLink()) return null;
    if (i === parts.length - 1) return stats.isFile() ? current : null;
    if (!stats.isDirectory()) return null;
  }
  return null;
}

async function writeFileAtomic(root, rel, data, io) {
  const parts = relSegments(rel);
  let dir = root;
  // Every missing parent directory is created only after the conflict check, and
  // every existing component is re-checked so a symlink can never be traversed.
  for (let i = 0; i < parts.length - 1; i++) {
    dir = path.join(dir, parts[i]);
    let stats;
    try {
      stats = await io.lstat(dir);
    } catch (error) {
      if (!error || error.code !== "ENOENT") {
        throw new BridgeError(409, DESTINATION_GONE);
      }
      try {
        await io.mkdir(dir);
      } catch (mkdirError) {
        if (!mkdirError || mkdirError.code !== "EEXIST") {
          throw new BridgeError(400, `a parent of this path is not a directory: ${rel}`);
        }
      }
      try {
        stats = await io.lstat(dir);
      } catch {
        throw new BridgeError(400, `a parent of this path is not a directory: ${rel}`);
      }
    }
    if (stats.isSymbolicLink()) {
      throw new BridgeError(400, `refusing to write through a symlink: ${rel}`);
    }
    if (!stats.isDirectory()) {
      throw new BridgeError(400, `a parent of this path is not a directory: ${rel}`);
    }
  }

  const target = path.join(root, ...parts);
  // Re-check the target right before writing so a symlink or directory swapped in
  // after the plan cannot redirect the write.
  try {
    const targetStats = await io.lstat(target);
    if (targetStats.isSymbolicLink()) {
      throw new BridgeError(400, `refusing to write through a symlink: ${rel}`);
    }
    if (targetStats.isDirectory()) {
      throw new BridgeError(409, `destination path is an existing directory: ${rel}`);
    }
    if (!targetStats.isFile()) {
      throw new BridgeError(409, `destination path is not a regular file: ${rel}`);
    }
  } catch (error) {
    if (error instanceof BridgeError) throw error;
    if (!error || error.code !== "ENOENT") {
      throw new BridgeError(409, DESTINATION_GONE);
    }
  }

  const tempName = `.limes-bridge-tmp-${crypto.randomBytes(8).toString("hex")}`;
  const tempPath = path.join(dir, tempName);
  let handle = null;
  try {
    // 0644 like the Linux bridge (umask applies), so a saved file is a normal file.
    handle = await io.open(tempPath, "wx", 0o644);
    await handle.writeFile(data);
    try {
      await handle.sync();
    } catch {
      // fsync is best-effort on filesystems that do not support it.
    }
    await handle.close();
    handle = null;
    await io.rename(tempPath, target);
  } catch (error) {
    if (handle) {
      try {
        await handle.close();
      } catch {
        // Ignore a close failure while cleaning up.
      }
    }
    try {
      await io.unlink(tempPath);
    } catch {
      // The temp file may never have been created.
    }
    if (error instanceof BridgeError) throw error;
    throw new BridgeError(500, "could not write the file");
  }
  // Best-effort directory fsync (not available on Windows).
  try {
    const dirHandle = await io.open(dir, "r");
    try {
      await dirHandle.sync();
    } finally {
      await dirHandle.close();
    }
  } catch {
    // Ignore: the file rename itself is already durable on platforms that matter.
  }
}

// ---------------------------------------------------------------------------
// Request helpers
// ---------------------------------------------------------------------------

function readBody(req, maxBytes, tooLargeMessage = "request body is too large") {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    let done = false;
    const onData = (chunk) => {
      if (done) return;
      total += chunk.length;
      if (total > maxBytes) {
        done = true;
        req.removeListener("data", onData);
        req.resume();
        reject(new BridgeError(413, tooLargeMessage));
        return;
      }
      chunks.push(chunk);
    };
    const finish = (fn, value) => {
      if (done) return;
      done = true;
      req.removeListener("data", onData);
      fn(value);
    };
    req.on("data", onData);
    req.on("end", () => finish(resolve, Buffer.concat(chunks)));
    req.on("error", () => finish(reject, new BridgeError(400, "could not read request body")));
    req.on("aborted", () => finish(reject, new BridgeError(400, "could not read request body")));
    const contentLength = Number(req.headers["content-length"]);
    if (Number.isFinite(contentLength) && contentLength > maxBytes) {
      done = true;
      req.removeListener("data", onData);
      req.resume();
      reject(new BridgeError(413, tooLargeMessage));
    }
  });
}

function parseJsonObject(buffer) {
  let parsed;
  try {
    parsed = JSON.parse(buffer.toString("utf8"));
  } catch {
    throw new BridgeError(400, "request body is not valid JSON");
  }
  if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new BridgeError(400, "request body must be a JSON object");
  }
  return parsed;
}

// ---------------------------------------------------------------------------
// Bridge handler (exported for direct tests; createBridge wraps it in http.Server)
// ---------------------------------------------------------------------------

export function createBridgeHandler({
  token,
  origins,
  port,
  limits = DEFAULT_LIMITS,
  picker = null,
  platform = process.platform,
  env = {},
  spawn = spawnDefault,
  pickerTimeoutMs = PICKER_TIMEOUT_MS,
  log = () => {},
  io = fsp,
} = {}) {
  if (typeof token !== "string" || !/^[0-9a-f]{64}$/.test(token)) {
    throw new Error("bridge token must be 64 lower-case hex characters");
  }
  if (!Number.isSafeInteger(port) || port <= 0 || port > 65535) {
    throw new Error("bridge port must be a positive integer");
  }
  const allowedOrigins = new Set(Array.isArray(origins) ? origins : []);
  const lim = validateBridgeLimits(limits);
  const pickerDescriptor = resolvePickerDescriptor({ picker, platform });

  const grants = new Map();
  let nextSeq = 1;
  let pickerBusy = false;
  let activePickerChild = null;

  const snapshotBaselineFor = (root, rel) => {
    let best = null;
    for (const grant of grants.values()) {
      if (grant.purpose !== "snapshot" || grant.root !== root) continue;
      if (!Object.hasOwn(grant.baseline, rel)) continue;
      if (best === null || grant.seq > best.seq) best = grant;
    }
    return best ? best.baseline[rel] : null;
  };

  const targetChangedSince = async (targetPath, stats, baseline) => {
    if (baseline.size !== stats.size) return true;
    let digest;
    try {
      digest = await sha256File(targetPath, io);
    } catch {
      return true;
    }
    return digest !== baseline.sha256;
  };

  const addGrant = ({ purpose, root, name, summary, manifest, baseline }) => {
    while (grants.size >= MAX_GRANTS) {
      const oldest = grants.keys().next().value;
      grants.delete(oldest);
    }
    let id;
    do {
      id = crypto.randomBytes(16).toString("hex");
    } while (grants.has(id));
    const grant = {
      id,
      seq: nextSeq++,
      purpose,
      root,
      name,
      summary,
      manifest,
      baseline,
    };
    grants.set(id, grant);
    return grant;
  };

  const applyCommonHeaders = (res, corsOrigin) => {
    res.setHeader("Cache-Control", "no-store");
    res.setHeader("X-Content-Type-Options", "nosniff");
    if (corsOrigin) {
      res.setHeader("Access-Control-Allow-Origin", corsOrigin);
      res.setHeader("Vary", "Origin");
    }
  };

  const sendJson = (res, status, body, { origin = null, headers = {} } = {}) => {
    applyCommonHeaders(res, origin);
    for (const [key, value] of Object.entries(headers)) res.setHeader(key, value);
    const payload = Buffer.from(JSON.stringify(body), "utf8");
    res.statusCode = status;
    res.setHeader("Content-Type", "application/json");
    res.setHeader("Content-Length", String(payload.length));
    res.end(payload);
  };

  const sendError = (res, status, message, { origin = null, headers = {}, extra = null } = {}) => {
    const body = { error: message };
    if (extra && typeof extra === "object") Object.assign(body, extra);
    sendJson(res, status, body, { origin, headers });
  };

  const runPickerOnce = async (purpose) => {
    pickerBusy = true;
    try {
      return await runPicker(pickerDescriptor, {
        purpose,
        env,
        platform,
        timeoutMs: pickerTimeoutMs,
        spawn,
        onSpawn: (child) => {
          activePickerChild = child;
          if (child && typeof child.once === "function") {
            child.once("close", () => {
              if (activePickerChild === child) activePickerChild = null;
            });
          }
        },
      });
    } finally {
      pickerBusy = false;
      activePickerChild = null;
    }
  };

  const handleCreateGrant = async (req, res, origin) => {
    const body = parseJsonObject(await readBody(req, JSON_BODY_LIMIT));
    if (
      Object.hasOwn(body, "path") ||
      Object.hasOwn(body, "root") ||
      Object.hasOwn(body, "folder")
    ) {
      throw new BridgeError(400, "the bridge chooses folders only through the host picker");
    }
    const purpose = body.purpose;
    if (purpose !== "snapshot" && purpose !== "save") {
      throw new BridgeError(400, 'purpose must be "snapshot" or "save"');
    }
    if (pickerBusy) {
      throw new BridgeError(409, "a folder picker is already open");
    }
    const picked = await runPickerOnce(purpose);
    if (picked.status === "cancelled") {
      sendJson(res, 200, { cancelled: true }, { origin });
      return;
    }
    if (picked.status === "unavailable") {
      throw new BridgeError(503, picked.message);
    }

    let root;
    try {
      if (!path.isAbsolute(picked.path)) {
        throw new BridgeError(400, "the picker did not return an existing folder");
      }
      root = await io.realpath(picked.path);
      const stats = await io.lstat(root);
      if (stats.isSymbolicLink() || !stats.isDirectory()) {
        throw new BridgeError(400, "the picker did not return an existing folder");
      }
    } catch (error) {
      if (error instanceof BridgeError) throw error;
      throw new BridgeError(400, "the picker did not return an existing folder");
    }
    const name = folderName(root);

    if (purpose === "snapshot") {
      const walked = await walkFolder(root, { limits: lim, io });
      const grant = addGrant({
        purpose: "snapshot",
        root,
        name,
        summary: walked.summary,
        manifest: walked.manifest,
        baseline: walked.baseline,
      });
      sendJson(
        res,
        200,
        { grant_id: grant.id, name: grant.name, purpose: grant.purpose, summary: grant.summary },
        { origin },
      );
      return;
    }
    const grant = addGrant({
      purpose: "save",
      root,
      name,
      summary: {},
      manifest: [],
      baseline: Object.create(null),
    });
    sendJson(
      res,
      200,
      { grant_id: grant.id, name: grant.name, purpose: grant.purpose, summary: {} },
      { origin },
    );
  };

  const handleGetGrant = (res, grant, origin) => {
    if (grant.purpose === "snapshot") {
      sendJson(
        res,
        200,
        {
          grant_id: grant.id,
          name: grant.name,
          purpose: "snapshot",
          summary: grant.summary,
          files: grant.manifest,
        },
        { origin },
      );
      return;
    }
    sendJson(
      res,
      200,
      { grant_id: grant.id, name: grant.name, purpose: "save", summary: {} },
      { origin },
    );
  };

  const handleReadSnapshotFile = async (req, res, url, grant, origin) => {
    if (grant.purpose !== "snapshot") {
      throw new BridgeError(409, "this grant is a save grant; file reads need a snapshot grant");
    }
    const rawPath = url.searchParams.get("path");
    if (rawPath === null) throw new BridgeError(400, "missing path query parameter");
    // Reads name an exact manifest entry; a Linux-picked folder may contain ":".
    const rel = validateRelPath(rawPath, { allowColon: true });
    if (!Object.hasOwn(grant.baseline, rel)) {
      throw new BridgeError(404, `file not found in this snapshot: ${rel}`);
    }
    const expected = grant.baseline[rel];
    const changedMessage = `file changed since snapshot: ${rel}; re-pick the folder`;

    const target = await inspectSnapshotTarget(grant.root, rel, io);
    if (target === null) throw new BridgeError(409, changedMessage);

    const noFollow = fs.constants.O_NOFOLLOW ?? 0;
    let handle = null;
    let data;
    try {
      handle = await io.open(target, fs.constants.O_RDONLY | noFollow);
      const stats = await handle.stat();
      if (!stats.isFile()) throw new BridgeError(409, changedMessage);
      // A size mismatch is a changed-since-snapshot fact (and avoids reading a file
      // that grew); only a manifest entry itself over the per-file limit is a 413.
      if (stats.size !== expected.size) throw new BridgeError(409, changedMessage);
      if (stats.size > lim.maxFileBytes) {
        throw new BridgeError(413, `file is too large: ${rel}`);
      }
      data = await handle.readFile();
    } catch (error) {
      if (error instanceof BridgeError) throw error;
      throw new BridgeError(409, changedMessage);
    } finally {
      if (handle) {
        try {
          await handle.close();
        } catch {
          // Ignore a close failure; the response below is already decided.
        }
      }
    }
    if (data.length !== expected.size || sha256Buffer(data) !== expected.sha256) {
      throw new BridgeError(409, changedMessage);
    }

    const filename = contentDispositionFilename(rel);
    applyCommonHeaders(res, origin);
    res.statusCode = 200;
    res.setHeader("Content-Type", "application/octet-stream");
    res.setHeader("Content-Length", String(data.length));
    res.setHeader("Content-Disposition", `attachment; filename="${filename}"`);
    res.end(data);
  };

  const handlePlan = async (req, res, grant, origin) => {
    if (grant.purpose !== "save") {
      throw new BridgeError(409, "this grant is a snapshot grant; the export plan needs a save grant");
    }
    const body = parseJsonObject(await readBody(req, JSON_BODY_LIMIT));
    const paths = body.paths;
    if (!Array.isArray(paths)) {
      throw new BridgeError(400, "paths must be an array of relative paths");
    }
    if (paths.length === 0) {
      throw new BridgeError(400, "paths must not be empty");
    }
    if (paths.length > MAX_PLAN_PATHS) {
      throw new BridgeError(400, `too many paths: at most ${MAX_PLAN_PATHS} paths per plan or write`);
    }
    const seen = new Set();
    const validated = [];
    for (const raw of paths) {
      if (typeof raw !== "string") throw new BridgeError(400, "paths must be an array of strings");
      const rel = validateRelPath(raw);
      if (seen.has(rel)) throw new BridgeError(400, `duplicate path: ${rel}`);
      seen.add(rel);
      validated.push(rel);
    }

    const files = [];
    const overwrites = [];
    const changedList = [];
    for (const rel of validated) {
      const info = await inspectDestination(grant.root, rel, io);
      let changed = false;
      if (info.exists) {
        overwrites.push(rel);
        const baseline = snapshotBaselineFor(grant.root, rel);
        if (baseline !== null) {
          changed = await targetChangedSince(info.target, info.stats, baseline);
        }
        if (changed) changedList.push(rel);
      }
      files.push({ path: rel, exists: info.exists, changed_since_snapshot: changed });
    }
    sendJson(
      res,
      200,
      {
        files,
        overwrites,
        changed_since_snapshot: changedList,
        requires_confirmation: overwrites.length > 0 || changedList.length > 0,
      },
      { origin },
    );
  };

  const handleWriteFile = async (req, res, url, grant, origin) => {
    if (grant.purpose !== "save") {
      throw new BridgeError(409, "this grant is a snapshot grant; writes need a save grant");
    }
    const rawPath = url.searchParams.get("path");
    if (rawPath === null) throw new BridgeError(400, "missing path query parameter");
    const rel = validateRelPath(rawPath);
    const confirm = url.searchParams.get("confirm") ?? "0";
    if (confirm !== "0" && confirm !== "1") {
      throw new BridgeError(400, "confirm must be 0 or 1");
    }
    const contentType = req.headers["content-type"];
    if (contentType !== undefined && String(contentType).trim() !== "") {
      const media = String(contentType).split(";")[0].trim().toLowerCase();
      if (media !== "application/octet-stream") {
        throw new BridgeError(415, "expected application/octet-stream for a raw file upload");
      }
    }
    const data = await readBody(req, lim.maxFileBytes, "file is too large");

    const info = await inspectDestination(grant.root, rel, io);
    const exists = info.exists;
    let changed = false;
    if (exists) {
      const baseline = snapshotBaselineFor(grant.root, rel);
      if (baseline !== null) {
        changed = await targetChangedSince(info.target, info.stats, baseline);
      }
    }
    if (confirm !== "1" && (exists || changed)) {
      // Same 409 shape and sentence as Linux: an existing target (even one that also
      // changed since a snapshot baseline) needs confirm=1; changed files are listed
      // in changed_since_snapshot so the person sees the fact before overwriting.
      const conflicts = [rel];
      const changedPaths = changed ? [rel] : [];
      throw new BridgeError(409, `file exists: ${rel}; set confirm=1 to overwrite`, {
        extra: { conflicts, changed_since_snapshot: changedPaths },
      });
    }
    await writeFileAtomic(grant.root, rel, data, io);
    sendJson(res, 200, { path: rel, bytes: data.length, overwritten: exists }, { origin });
  };

  const handler = async (req, res) => {
    let corsOrigin = null;
    // A shutdown can destroy a socket while a picker/response is still in flight.
    res.on("error", () => {});
    try {
      // Origin allowlist first: OPTIONS preflight is origin-checked and unauthenticated,
      // and a disallowed Origin is refused before auth or routing.
      const rawOrigin = req.headers.origin;
      if (rawOrigin !== undefined) {
        const normalized = normalizeOrigin(rawOrigin);
        if (normalized === null || !allowedOrigins.has(normalized)) {
          throw new BridgeError(403, "origin not allowed");
        }
        corsOrigin = String(rawOrigin).trim();
      }
      const method = String(req.method ?? "GET").toUpperCase();
      if (method === "OPTIONS") {
        if (rawOrigin === undefined) throw new BridgeError(403, "origin not allowed");
        res.writeHead(204, {
          "Access-Control-Allow-Origin": corsOrigin,
          Vary: "Origin",
          "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
          "Access-Control-Allow-Headers": "authorization, content-type",
          "Access-Control-Max-Age": "600",
          "Cache-Control": "no-store",
          "X-Content-Type-Options": "nosniff",
        });
        res.end();
        return;
      }
      // DNS-rebinding defence: Host must name loopback (actual port when present).
      if (!isAllowedHostHeader(req.headers.host, port)) {
        throw new BridgeError(403, "host not allowed");
      }

      const url = new URL(req.url ?? "/", "http://127.0.0.1");
      const pathname = url.pathname;

      // GET /health is the only unauthenticated route.
      if (method === "GET" && pathname === "/health") {
        sendJson(res, 200, { ok: true, service: BRIDGE_SERVICE }, { origin: corsOrigin });
        return;
      }
      // Everything else (including non-GET /health and unknown routes) needs the
      // bearer token; unknown routes therefore answer 401 without a token, 404 with one.
      if (!bearerTokenMatches(req.headers.authorization, token)) {
        throw new BridgeError(401, "missing or invalid bearer token", {
          headers: { "WWW-Authenticate": "Bearer" },
        });
      }

      if (pathname === "/health") {
        throw new BridgeError(405, "method not allowed", { headers: { Allow: "GET" } });
      }

      const parts = pathname === "/" ? [] : pathname.slice(1).split("/");

      if (parts.length === 1 && parts[0] === "grants") {
        if (method !== "POST") {
          throw new BridgeError(405, "method not allowed", { headers: { Allow: "POST" } });
        }
        await handleCreateGrant(req, res, corsOrigin);
        return;
      }

      if (parts.length === 2 && parts[0] === "grants" && parts[1] !== "") {
        if (method !== "GET") {
          throw new BridgeError(405, "method not allowed", { headers: { Allow: "GET" } });
        }
        const grant = grants.get(parts[1]) ?? null;
        if (grant === null) throw new BridgeError(404, "unknown grant");
        handleGetGrant(res, grant, corsOrigin);
        return;
      }

      if (parts.length === 3 && parts[0] === "grants" && parts[1] !== "") {
        const grant = grants.get(parts[1]) ?? null;
        if (parts[2] === "files") {
          if (method === "GET") {
            if (grant === null) throw new BridgeError(404, "unknown grant");
            await handleReadSnapshotFile(req, res, url, grant, corsOrigin);
            return;
          }
          if (method === "POST") {
            if (grant === null) throw new BridgeError(404, "unknown grant");
            await handleWriteFile(req, res, url, grant, corsOrigin);
            return;
          }
          throw new BridgeError(405, "method not allowed", {
            headers: { Allow: "GET, POST" },
          });
        }
        if (parts[2] === "plan") {
          if (method !== "POST") {
            throw new BridgeError(405, "method not allowed", { headers: { Allow: "POST" } });
          }
          if (grant === null) throw new BridgeError(404, "unknown grant");
          await handlePlan(req, res, grant, corsOrigin);
          return;
        }
      }

      throw new BridgeError(404, "not found");
    } catch (error) {
      if (res.headersSent) {
        res.destroy();
        return;
      }
      if (error instanceof BridgeError) {
        sendError(res, error.status, error.message, {
          origin: corsOrigin,
          headers: error.headers ?? {},
          extra: error.extra ?? null,
        });
        return;
      }
      // Do not log filesystem paths or request data; the code/name is enough to debug.
      log(`internal error (${error?.code ?? error?.name ?? "unknown"})`);
      sendError(res, 500, "internal bridge error", { origin: corsOrigin });
    }
  };

  return {
    handler,
    grantCount: () => grants.size,
    cancelPicker: () => {
      if (activePickerChild && typeof activePickerChild.kill === "function") {
        try {
          activePickerChild.kill("SIGTERM");
        } catch {
          // Already gone.
        }
      }
    },
  };
}

// Bind 127.0.0.1:<port 0> and serve the bridge protocol. Returns
// `{url, port, origins, server, close(), grantCount(), handler}`.
export async function createBridge({
  token,
  origins = null,
  limits = undefined,
  picker = null,
  platform = process.platform,
  env = {},
  spawn = spawnDefault,
  pickerTimeoutMs = PICKER_TIMEOUT_MS,
  log = () => {},
  port: requestedPort = 0,
  io = fsp,
} = {}) {
  if (typeof token !== "string" || !/^[0-9a-f]{64}$/.test(token)) {
    throw new Error("bridge token must be 64 lower-case hex characters");
  }
  const lim = validateBridgeLimits(limits);
  if (!Number.isSafeInteger(requestedPort) || requestedPort < 0 || requestedPort > 65535) {
    throw new Error("bridge port must be an integer between 0 and 65535");
  }
  // Validate explicit origins before binding so a bad allowlist never leaks a listener.
  let explicitOrigins = null;
  if (origins !== null && origins !== undefined) {
    if (typeof origins !== "string" && !Array.isArray(origins)) {
      throw new Error("bridge origins must be a comma-separated string or an array");
    }
    explicitOrigins = parseOriginList(origins);
  }
  const server = http.createServer();
  await new Promise((resolve, reject) => {
    const onError = (error) => {
      server.removeListener("listening", onListening);
      reject(error);
    };
    const onListening = () => {
      server.removeListener("error", onError);
      resolve();
    };
    server.once("error", onError);
    server.once("listening", onListening);
    server.listen({ host: "127.0.0.1", port: requestedPort });
  });
  const address = server.address();
  const actualPort = typeof address === "object" && address ? address.port : requestedPort;
  const resolvedOrigins =
    explicitOrigins !== null && explicitOrigins.length > 0
      ? explicitOrigins
      : resolveOrigins(null, actualPort);
  const core = createBridgeHandler({
    token,
    origins: resolvedOrigins,
    port: actualPort,
    limits: lim,
    picker,
    platform,
    env,
    spawn,
    pickerTimeoutMs,
    log,
    io,
  });
  server.on("request", core.handler);

  let closing = false;
  async function close() {
    if (closing) return;
    closing = true;
    core.cancelPicker();
    await new Promise((resolve) => {
      server.close(() => resolve());
      if (typeof server.closeIdleConnections === "function") server.closeIdleConnections();
      if (typeof server.closeAllConnections === "function") server.closeAllConnections();
    });
  }

  return {
    url: `http://127.0.0.1:${actualPort}`,
    port: actualPort,
    origins: resolvedOrigins,
    server,
    close,
    grantCount: core.grantCount,
    handler: core.handler,
  };
}
