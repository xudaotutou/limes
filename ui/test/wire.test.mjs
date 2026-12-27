// Wire test for the Limes console UI (luna.mbt compiled to one ES module).
//
// jsdom has no real network stack, so `fetch` is stubbed with the exact JSON shapes
// `crates/console/src/api.rs` returns. The test then drives the page the way a person does:
// paste a token, connect, pick a session, type a message, ask for a stop, and finally
// find out what a 401 does. Run it after the UI is built:
//
//   just ui-test                     # build + run; uses Bun (jsdom@26.1.0)
//   bun ui/test/wire.test.mjs       # or directly from the repository root
//
// `just ui` is the one build the page and the console image use: it writes
// `build/ui/app.js` + `build/ui/index.html`, and this test reads that directory. There is no
// second staging copy to keep in sync. A checkout that already has `ui/dist` (the older
// manual workflow) still works: `dist/` is tried first, then `build/ui`.
//
// jsdom resolution tries `/tmp/domtest/node_modules`, `ui/node_modules` and
// `ui/test/node_modules` before a bare require; use jsdom@26.1.0 under Bun (jsdom 31's
// undici interceptors are unavailable there).

import { createRequire } from "node:module";
import { pathToFileURL } from "node:url";
import fs from "node:fs";
import path from "node:path";
import http from "node:http";
import crypto from "node:crypto";

const here = import.meta.dirname; // ui/test
const uiDir = path.resolve(here, "..");
const repoRoot = path.resolve(uiDir, "..");
// The built bundle lives where `just ui` writes it: `build/ui/` at the repository root.
// `ui/dist/` is the older manual-workflow staging directory, kept as a fallback so a
// checkout that predates this change still runs.
const distDirs = [
  path.join(repoRoot, "build", "ui"),
  path.join(uiDir, "dist"),
];

const require = createRequire(import.meta.url);

function loadJsdom() {
  // Resolve from explicit candidate directories first. Bun auto-installs a missing bare
  // `jsdom` specifier (currently 31.x, whose undici interceptors it does not implement),
  // so a bare require first would shadow a working jsdom@26.1.0 in /tmp/domtest.
  const dirs = [
    "/tmp/domtest/node_modules",
    path.join(uiDir, "node_modules"),
    path.join(here, "node_modules"),
  ];
  for (const dir of dirs) {
    try {
      const fromDir = createRequire(path.join(dir, "noop.js"));
      return fromDir("jsdom");
    } catch {
      // try the next candidate
    }
  }
  try {
    return require("jsdom");
  } catch {
    // fall through to the actionable error
  }
  throw new Error(
    "jsdom is not installed. Try `npm install --prefix /tmp/domtest jsdom@26.1.0` " +
      "or `npm install --prefix ui jsdom@26.1.0`.",
  );
}

const { JSDOM } = loadJsdom();

const out = (line) => process.stdout.write(line + "\n");
let failures = 0;
function assert(condition, label, detail) {
  if (condition) {
    out("ok   - " + label);
  } else {
    failures += 1;
    out("FAIL - " + label + (detail ? "  [" + detail + "]" : ""));
  }
}

const distDir = distDirs.find((dir) => fs.existsSync(path.join(dir, "app.js"))) ??
  distDirs[0];
const htmlPath = fs.existsSync(path.join(distDir, "index.html"))
  ? path.join(distDir, "index.html")
  : path.join(uiDir, "site", "index.html");
const appPath = path.join(distDir, "app.js");
if (!fs.existsSync(appPath)) {
  out(
    "MISSING " + appPath + " — build the UI first: `just ui` (see the header of this file).",
  );
  process.exit(1);
}

// ---------------------------------------------------------------------------------------
// Fake console API: the JSON shapes crates/console/src/api.rs documents.
// ---------------------------------------------------------------------------------------

const sessions = [
  { session: "probe", status: "running", turns: 3, cost_usd: 0.25, task: "tidy the build" },
  { session: "bench", status: "done", turns: 7, cost_usd: 0.5, task: "benchmark it" },
];
const events = {
  probe: [
    { seq: 0, kind: "system", detail: "you are an agent" },
    { seq: 1, kind: "human", detail: "use make -j4" },
  ],
  bench: [
    { seq: 0, kind: "model", detail: '{"action":"exec","shell":"cargo build"}' },
    // A console that does not know a role sends no `kind` (the API is additive): the row still
    // has to say something in that column.
    { seq: 1, kind: "", detail: "a line with no kind" },
    { seq: 2, kind: "done", detail: "7 turns, $0.0003" },
  ],
};

// The mutable list the fake `GET /api/sessions` returns: a create appends to it and a delete
// removes from it, the same way the console's list follows the launcher. The restore test
// resets it to the original two rows before reloading.
const originalSessions = sessions.slice();
let sessionList = sessions.slice();

// What the fake `POST /api/sessions` and `DELETE /api/sessions/{id}` answer. The tests set
// these to reproduce the refusal statuses the console documents (501 read-only deployment,
// 409 not ours, 403 quota, 400 bad body) without needing a real launcher.
let createStatus = 201;
let createError = { error: "this deployment does not start sessions" };
let deleteStatus = 200;
let deleteError = { error: "not started by this console" };
// DELETE normally removes the row; a test can retain it (the console may still record a
// session whose Pod was removed, now reporting status "stopped") to prove the page does not
// filter the row out locally. `deferListAfterDelete` holds the post-DELETE list refresh open so
// the test can inspect the page before that refresh lands.
const retainAfterDelete = new Set();
let deferListAfterDelete = false;
let deferNextListGet = false;
let releaseListGet = null;
// A deferred detail response (GET /api/sessions/{id}) lets a test see the disabled-until-loaded
// action state before the capabilities arrive.
let deferNextDetail = false;
let releaseDetail = null;
// Sessions the fake should answer 404 for on GET detail/events, to test a vanished selection.
const missingSessions = new Set();
// Fail every background GET while true, to exercise the connection-health banner.
let failPolls = false;

// A timeline that renumbers, the way `crates/session/src/timeline.rs` does: `seq` is the index
// in the merged list, and the list is rebuilt with the transcript first, then `exec.jsonl`
// sorted by timestamp, then the task ledger. A background task that starts and finishes, or a
// sub-agent exec recorded late, therefore *inserts* rows in the middle of the list and pushes
// every later row's `seq` up. `since=N` then hides the rows that slid to `seq <= N` forever.
// `renumbered` is that library of events; `since` is answered from it exactly like the server.
let renumbered = null;
// The exact 501 body a real `LIMES_LAUNCHER=none` console returns (304 bytes, both POST and
// DELETE); the 501 test asserts the page shows it byte for byte under its read-only note.
const READ_ONLY_ERROR =
  "this deployment does not start sessions: LIMES_LAUNCHER=none is the read-only default. " +
  "Restart the console with LIMES_LAUNCHER=local (and a container runtime it may call) or " +
  "LIMES_LAUNCHER=k8s (and a kubectl it may call) to enable starting sessions. Everything " +
  "else on this API keeps working.";
// A deferred create response lets a test look at the page while the request is in flight.
let deferNextCreate = false;
let releaseCreate = null;
// Per-session detail fields a polling test can change while the page is open. Applied after
// the default detail object is built, so a facts refresh has something new to show.
let detailOverrides = {};

// Tool artifacts for the fake `GET /api/tools` (`docs/mcp.md`, "Artifact metadata and
// `GET /api/tools`"). `toolsList`, `toolsStatus` and `toolsError` are mutable so the tools
// section can drive the loaded, empty, 500 and 404 states; `unauthorized` above already
// answers 401 for every request. Three artifacts cover the three `allowedSessions` shapes:
// a list of session ids, `null` (every session) and `[]` (nobody). None of these values is a
// URL, a credential or a path — the API is secret-free and the page only renders fields.
const originalToolsList = [
  {
    name: "hello_tool",
    version: "0.1.0",
    description: "A tiny tool artifact used by the offline tests",
    runtime: "moonrun-v1",
    inputSchema: { type: "object", properties: {} },
    permissions: {
      fs: { read: ["."], write: [] },
      net: { connect: ["example.com:443"] },
      process: { spawn: false },
    },
    sourceSha256: "a".repeat(64),
    wasmSha256: "b".repeat(64),
    visibility: "shared",
    server: "limes_tools",
    allowedSessions: ["session-a"],
  },
  {
    name: "chat_tool",
    version: "0.2.0",
    description: "",
    runtime: "moonrun-v1",
    inputSchema: {},
    permissions: {},
    sourceSha256: "c".repeat(64),
    wasmSha256: "d".repeat(64),
    visibility: "session",
    server: "chat_srv",
    allowedSessions: null,
  },
  {
    name: "draft_tool",
    version: "0.3.0",
    description: "not registered for anyone yet",
    runtime: "moonrun-v1",
    inputSchema: {},
    permissions: {},
    sourceSha256: "e".repeat(64),
    wasmSha256: "f".repeat(64),
    visibility: "session",
    server: "draft_srv",
    allowedSessions: [],
  },
];
// A fresh copy so the section can point the fake at an emptied list and restore the fixture.
const freshToolsList = () => JSON.parse(JSON.stringify(originalToolsList));
let toolsList = freshToolsList();
let toolsStatus = 200;
let toolsError = { error: "tools registry unavailable" };
let deferNextToolsGet = false;
let releaseToolsGet = null;

// ---------------------------------------------------------------------------------------
// Session file I/O fake (ADR 0031). `hostFiles` drives `GET /api/host`; uploads stage through
// `POST /api/uploads` + `PUT /api/uploads/{id}/content`; sources/workspace/diff/artifacts are
// per-session fixtures that `reset2` restores. `uploadFailNames`/`putFailNames` fail the next
// staging call for that file name once, so a retry sees it succeed.
// ---------------------------------------------------------------------------------------
const UNAVAILABLE_FILES =
  "File sources are not available on this console; Kubernetes needs shared session storage.";
let hostFiles = true;
let deferNextSourcesGet = false;
let releaseSourcesGet = null;
let hostStatus = 200;
const uploads = new Map();
let uploadSeq = 0;
const uploadFailNames = new Set();
const putFailNames = new Set();
// P1a human files: `humanFilesBySession` holds attached rows; `humanFilesStatus` simulates an
// older console / files-off GET (400/404); `deferNextHumanFiles` holds the next GET open (stale
// response test); `deferNextUploadBegin` holds the next POST /api/uploads open (session switch
// while a batch is in flight).
const humanFilesBySession = {};
const humanAttachFailNames = new Set();
let humanFileSeq = 0;
let humanFilesStatus = 200;
let deferNextHumanFiles = false;
let releaseHumanFiles = null;
let deferNextUploadBegin = false;
let releaseUploadBegin = null;
// P1b: projects, patch export and push. `projectsList` is the saved-project store; the status
// switches simulate refusals; `patchBySession` holds a workspace diff for export (absent → 404);
// push answers come from `pushStatus`/`pushError` and default to branch `limes/<session>` at
// `pushCommit`.
let projectsList = [];
let projectSeq = 0;
let projectsStatus = 200;
let deferNextProjectsGet = false;
let releaseProjectsGet = null;
let projectCreateStatus = 201;
let projectCreateError = { error: "invalid project" };
let projectDeleteStatus = 204;
let projectDeleteError = { error: "could not delete the project" };
let deferNextProjectPost = false;
let releaseProjectPost = null;
const patchBySession = {};
let pushStatus = 200;
let pushError = { error: "push failed for branch" };
let pushCommit = "a".repeat(40);
// ADR 0033 Phase 1: tool proposals fake. `proposalsList` is what GET returns; the status
// switches simulate refusals; `proposalServedOnGrant` is an active row's `served` after a grant;
// `deferNextProposalsGet` holds the next list GET open so the loading state can be observed.
let proposalsList = [];
let proposalsStatus = 200;
let proposalGrantStatus = 200;
let proposalGrantError = { error: "could not grant the tool: store busy" };
let proposalRejectStatus = 200;
let proposalRejectError = { error: "could not reject the tool: store busy" };
let proposalRevokeStatus = 200;
let proposalRevokeError = { error: "could not remove the active tool: disk full" };
let proposalServedOnGrant = true;
let proposalServedFromToolhost = false;
let deferNextProposalsGet = false;
let releaseProposalsGet = null;
let deferNextProposalAction = false;
let releaseProposalAction = null;
let pinSeq = 0;
// ADR 0035 (v0.21.0): person-managed registries fake. `providersList`, `mcpServersList`,
// `skillsList` and `toolhostState` are the stores GET returns; the `*Status` switches (`0` =
// normal) simulate refusals; the defer flags hold one request open so an in-flight button
// label/disabled state can be observed. `failRegistryNetwork` throws once for a matching URL.
const providerFixture = (name, overrides = {}) => ({
  name,
  base_url: `https://${name}.example/v1`,
  style: "openai",
  api_tags: [],
  anthropic_version: null,
  has_credential: false,
  is_default: false,
  enabled: true,
  created_at: 1797812000,
  updated_at: 1797812000,
  ...overrides,
});
const mcpFixture = (name, overrides = {}) => ({
  name,
  url: `https://${name}.example/mcp`,
  auth_header: "authorization",
  has_credential: false,
  tools: [],
  artifact: null,
  enabled: true,
  sessions: null,
  created_at: 1797812000,
  updated_at: 1797812000,
  ...overrides,
});
const skillFixture = (name, overrides = {}) => ({
  name,
  description: `${name} skill`,
  source: "git",
  source_url: "https://git.example/skills.git",
  source_ref: null,
  commit: "abcdef0123456789abcdef0123456789abcdef01",
  manifest_sha256: "a".repeat(64),
  enabled: true,
  created_at: 1797812000,
  updated_at: 1797812000,
  ...overrides,
});
const managedToolhost = (status, detail = "") => ({
  mode: "managed",
  url: "http://limes-toolhost:19876/mcp",
  image: "limes-toolhost:dev",
  status,
  detail,
  updated_at: 1797812000,
});
let providersList = [];
let providerSeq = 0;
let providersStatus = 200;
let providerWriteStatus = 0; // 0 = normal (201 create / 200 update)
let providerWriteError = { error: "provider write refused" };
let providerDeleteStatus = 0; // 0 = normal (204)
let providerDeleteError = { error: "provider delete refused" };
let providerDefaultStatus = 0; // 0 = normal (200)
let providerDefaultError = { error: "default refused" };
let deferNextProvidersGet = false;
let releaseProvidersGet = null;
let deferNextProviderSave = false;
let releaseProviderSave = null;
let mcpServersList = [];
let mcpStatus = 200;
let mcpWriteStatus = 0;
let mcpWriteError = { error: "mcp write refused" };
let mcpDeleteStatus = 0;
let mcpDeleteError = { error: "mcp delete refused" };
let mcpDiscoverStatus = 0;
let mcpDiscoverError = { error: "mcp discovery refused" };
let mcpDiscoverTools = [
  { name: "echo", description: "Echo", inputSchema: { type: "object" } },
  { name: "search", description: "Search", inputSchema: { type: "object" } },
];
let deferNextMcpGet = false;
let releaseMcpGet = null;
let deferNextMcpSave = false;
let releaseMcpSave = null;
let skillsList = [];
let skillsStatus = 200;
let skillImportStatus = 0; // 0 = normal (201)
let skillImportError = { error: "skill import refused" };
let skillDeleteStatus = 0;
let skillDeleteError = { error: "skill delete refused" };
let skillUpdateStatus = 0;
let skillUpdateError = { error: "skill update refused" };
let deferNextSkillsGet = false;
let releaseSkillsGet = null;
let deferNextSkillImport = false;
let releaseSkillImport = null;
let toolhostState = managedToolhost("stopped");
let toolhostGetStatus = 200;
let toolhostPostStatus = 0; // 0 = normal (200)
let toolhostPostError = { error: "toolhost action refused" };
let toolhostSoftFailure = null; // {status, detail} answered as 200 by the next POST
let toolhostNextStatus = null; // explicit status for the next POST (e.g. "starting")
let deferNextToolhostGet = false;
let releaseToolhostGet = null;
let deferNextToolhostPost = false;
let releaseToolhostPost = null;
let failRegistryNetwork = null; // a URL prefix that throws once (simulated network outage)

// Secrets (write-only metadata): the fake stores no value, only what the API returns.
const secretFixture = (id, overrides = {}) => ({
  id,
  kind: "provider-api-key",
  label: "",
  fingerprint: "f".repeat(64),
  created_at: 1797812000,
  updated_at: 1797812000,
  ...overrides,
});
let secretsList = [];
let secretSeq = 0;
let secretsStatus = 200;
let secretCreateStatus = 0; // 0 = normal (201)
let secretCreateError = { error: "secret create refused" };
let secretDeleteStatus = 0; // 0 = normal (204)
let secretDeleteError = { error: "secret delete refused" };
let deferNextSecretsGet = false;
let releaseSecretsGet = null;
let deferNextSecretCreate = false;
let releaseSecretCreate = null;

// Per-session provider overrides: the fake answers GET/PUT /api/sessions/{id}/provider.
const sessionProviderOverrides = {};
let sessionProviderStatus = 200;
let sessionProviderPutStatus = 0;
let sessionProviderPutError = { error: "session provider refused" };
let deferNextSessionProviderGet = false;
let releaseSessionProviderGet = null;
let deferNextSessionProviderPut = false;
let releaseSessionProviderPut = null;

// Retention report/prune: candidates are pruned out of `retentionReport` by a successful POST.
const retentionFixtureReport = (overrides = {}) => ({
  candidates: [
    {
      session: "probe",
      path: "ephemeral/probe/work",
      last_modified: 1797800000,
      age_days: 15,
      bytes: 2048,
    },
    {
      session: "bench",
      path: "ephemeral/bench/work",
      last_modified: 1797790000,
      age_days: 16,
      bytes: 512,
    },
  ],
  cutoff: 1797810000,
  days: 14,
  enabled: true,
  root: "/state/ephemeral",
  ...overrides,
});
let retentionReport = retentionFixtureReport();
let retentionGetStatus = 200;
let retentionPruneStatus = 0;
let retentionPruneError = { error: "prune refused" };
let retentionNextPruneResult = null;
let deferNextRetentionGet = false;
let releaseRetentionGet = null;
let deferNextRetentionPrune = false;
let releaseRetentionPrune = null;
const chartBytes = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d]);
const fileTexts = {
  "notes.md": "# Notes\n<script>alert('x')</script>\nhello\n",
  "docs/spec.txt": "spec line one\nspec line two\n",
  "outputs/report.md": "# Report\nDone <b>now</b>\n",
  "outputs/huge.txt": "this file is too large to preview\n",
  "outputs/archive.bin": "\u0000\u0001binary",
  "src/app.py": "print('hi')\n",
};
const fileBytes = (path) =>
  path === "outputs/chart.png" ? chartBytes : fileTexts[path] ?? "missing";
const isImage = (path) => /\.(png|jpe?g|gif|webp)$/i.test(path);
const defaultSources = () => ({
  filed: [
    {
      id: "src_a",
      kind: "upload",
      title: "notes.md",
      path: "sources/notes.md",
      bytes: 30,
      sha256: "a".repeat(64),
      original_name: "notes.md",
      created_at: 1797811200,
    },
    {
      id: "src_b",
      kind: "upload",
      title: "docs/spec.txt",
      path: "sources/docs/spec.txt",
      bytes: 2048,
      sha256: "b".repeat(64),
      original_name: "docs/spec.txt",
      created_at: 1797811201,
    },
  ],
});
const defaultWorkspace = () => ({
  filed: {
    root: "work",
    running: false,
    diff: true,
    entries: [
      { path: "outputs", kind: "dir", bytes: 0 },
      { path: "outputs/report.md", kind: "file", bytes: 42 },
      { path: "outputs/chart.png", kind: "file", bytes: 12 },
      { path: "outputs/archive.bin", kind: "file", bytes: 9 },
      { path: "outputs/huge.txt", kind: "file", bytes: 33 },
      { path: "notes.md", kind: "file", bytes: 30 },
      { path: "src", kind: "dir", bytes: 0 },
      { path: "src/app.py", kind: "file", bytes: 12 },
    ],
    skipped: [".git", "node_modules"],
    truncated: true,
  },
  probe: {
    root: "work",
    running: true,
    diff: false,
    entries: [{ path: "notes.md", kind: "file", bytes: 30 }],
    skipped: [],
    truncated: false,
  },
});
const filedDiff =
  "--- a/notes.md\n+++ b/notes.md\n@@ -1 +1 @@\n-hello\n+hello world\n";
const defaultDiff = () => ({ filed: filedDiff });
const defaultArtifacts = () => ({
  filed: [
    {
      id: "art_report",
      title: "report.md",
      path: "outputs/report.md",
      bytes: 42,
      sha256: "c".repeat(64),
      from: "outputs",
      created_at: 1797811320,
    },
    {
      id: "art_chart",
      title: "chart.png",
      path: "outputs/chart.png",
      bytes: 12,
      from: "outputs",
      created_at: 1797811321,
    },
    {
      id: "art_bin",
      title: "archive.bin",
      path: "outputs/archive.bin",
      bytes: 9,
      from: "outputs",
      created_at: 1797811322,
    },
  ],
});
let sourcesBySession = defaultSources();
let workspaceBySession = defaultWorkspace();
let diffBySession = defaultDiff();
let artifactsBySession = defaultArtifacts();

// Downloads: the bundle creates a blob URL and clicks a temporary `<a download>`; this test
// stubs the anchor's click and records the created/revoked object URLs.
const downloads = [];
const objectUrls = [];
const revokedUrls = [];

const calls = [];
let unauthorized = false;

function respond(status, body, binary) {
  return {
    ok: status >= 200 && status < 300,
    status,
    async text() {
      return typeof body === "string" ? body : JSON.stringify(body);
    },
    async blob() {
      if (binary !== undefined) {
        return new Blob([binary], { type: "application/octet-stream" });
      }
      const text = typeof body === "string" ? body : JSON.stringify(body);
      return new Blob([text], { type: "text/plain" });
    },
  };
}

// The real fetch captured before the console stub: requests to the fake host bridge are
// forwarded to it so the bridge's HTTP behavior (bearer, CORS, raw bytes) is exercised for real.
const realFetch = globalThis.fetch.bind(globalThis);
let bridgeBase = "";
let hostBridgeInfo = null;

globalThis.fetch = async (url, init = {}) => {
  const method = init.method || "GET";
  calls.push({ url, method, init });
  const requestedUrl = String(url);
  if (bridgeBase && requestedUrl.startsWith(bridgeBase)) {
    // Like a browser, send the console origin on bridge requests so the fake bridge's CORS
    // allowlist runs; Node's fetch does not enforce CORS, so the server's headers are asserted
    // directly in the bridge section.
    const headers = { ...(init.headers || {}) };
    if (!("Origin" in headers) && !("origin" in headers)) {
      headers.Origin = "http://127.0.0.1:18991";
    }
    return realFetch(requestedUrl, { ...init, headers });
  }
  if (failRegistryNetwork && requestedUrl.startsWith(failRegistryNetwork)) {
    failRegistryNetwork = null;
    throw new Error("simulated network outage");
  }
  if (unauthorized) {
    return respond(401, { error: "missing or invalid bearer token" });
  }
  const u = requestedUrl;
  if (failPolls && method === "GET" && u.startsWith("/api/sessions")) {
    throw new Error("simulated console outage");
  }
  if (u === "/api/sessions" && method === "GET") {
    if (deferNextListGet) {
      deferNextListGet = false;
      return await new Promise((resolve) => {
        releaseListGet = () => resolve(respond(200, sessionList));
      });
    }
    return respond(200, sessionList);
  }
  if (u === "/api/sessions" && method === "POST") {
    let body = {};
    try {
      body = JSON.parse(init.body ?? "{}");
    } catch {
      // asserted by the test through calls[]
    }
    const reply = () => {
      if (createStatus !== 201) {
        return respond(createStatus, createError);
      }
      const id = "fresh";
      sessionList.push({
        session: id,
        status: "running",
        turns: 0,
        cost_usd: 0,
        task: body.task ?? "",
      });
      return respond(201, { session: id, backend: "local", containers: ["c1", "c2"] });
    };
    if (deferNextCreate) {
      deferNextCreate = false;
      return await new Promise((resolve) => {
        releaseCreate = () => resolve(reply());
      });
    }
    return reply();
  }
  const deleteMatch = u.match(/^\/api\/sessions\/([^/]+)$/);
  if (deleteMatch && method === "DELETE") {
    const id = decodeURIComponent(deleteMatch[1]);
    if (deleteStatus !== 200) {
      return respond(deleteStatus, deleteError);
    }
    if (retainAfterDelete.has(id)) {
      const row = sessionList.find((row) => row.session === id);
      if (row) {
        row.status = "stopped";
      }
      detailOverrides[id] = {
        ...(detailOverrides[id] || {}),
        running: false,
        status: "stopped",
      };
    } else {
      const index = sessionList.findIndex((row) => row.session === id);
      if (index >= 0) {
        sessionList.splice(index, 1);
      }
    }
    if (deferListAfterDelete) {
      deferListAfterDelete = false;
      deferNextListGet = true;
    }
    return respond(200, { ok: true, session: id, backend: "local", stopped: ["c1"] });
  }
  const detailMatch = u.match(/^\/api\/sessions\/([^/]+)$/);
  if (detailMatch && method === "GET") {
    const id = decodeURIComponent(detailMatch[1]);
    if (missingSessions.has(id)) {
      return respond(404, { error: "no session with id " + JSON.stringify(id) });
    }
    const detail = {
      session: id,
      task: id === "bench" ? "benchmark it" : id === "failed" ? "tidy the failed build" : "tidy the build",
      status: id === "bench" ? "done" : id === "failed" ? "failed" : "running",
      turns: id === "bench" ? 7 : id === "failed" ? 0 : 3,
      in_tokens: 100,
      out_tokens: 20,
      cached_tokens: 7,
      cost_usd: id === "bench" ? 0.5 : id === "failed" ? 0 : 0.25,
      started: "epoch:200",
      finished: id === "bench" ? "epoch:300" : null,
      summary: id === "bench" ? "all clean" : id === "failed" ? null : "still going",
      running: id !== "bench" && id !== "failed",
      harness: id === "failed" ? null : "minimal",
      component_sha256: "abc123",
      backend: "local",
      capabilities: { send_message: true, stop_command: true, stop_session: true },
      // The gateway upstream recorded at launch, as crates/console/src/api.rs sends it.
      model_endpoint: {
        api_base: "http://magpie.limes.svc.cluster.local:8080/v1",
        api_style: "openai",
      },
      subtasks:
        id === "bench"
          ? [
              { id: 1, kind: "agent", harness: "plan", at: "agents/agent-1", state: "done" },
              { id: 2, kind: "shell", harness: null, at: "log/tasks/2.out", state: "done" },
            ]
          : [],
    };
    Object.assign(detail, detailOverrides[id] || {});
    if (id === "failed") {
      // A failed Pod's bounded kubelet/API-server evidence: phase, both containers, events.
      detail.diagnostics = {
        phase: "Failed",
        exit_code: null,
        containers: [
          {
            name: "agent",
            state: "terminated",
            reason: "Error",
            exit_code: 1,
            message: "agent command failed",
          },
          {
            name: "gateway",
            state: "waiting",
            reason: "CrashLoopBackOff",
            exit_code: null,
            message: "back-off restarting failed container",
          },
        ],
        events: [
          { type: "Warning", reason: "Failed", message: "agent container exited with error" },
        ],
      };
    }
    if (deferNextDetail) {
      deferNextDetail = false;
      return await new Promise((resolve) => {
        releaseDetail = () => resolve(respond(200, detail));
      });
    }
    return respond(200, detail);
  }
  const sessionProviderMatch = u.match(/^\/api\/sessions\/([^/]+)\/provider$/);
  if (sessionProviderMatch) {
    const id = decodeURIComponent(sessionProviderMatch[1]);
    if (method === "GET") {
      const reply = () => {
        if (sessionProviderStatus !== 200) {
          return respond(sessionProviderStatus, { error: "session provider unavailable" });
        }
        const provider = Object.prototype.hasOwnProperty.call(sessionProviderOverrides, id)
          ? sessionProviderOverrides[id] ?? null
          : null;
        return respond(200, { session: id, provider });
      };
      if (deferNextSessionProviderGet) {
        deferNextSessionProviderGet = false;
        return await new Promise((resolve) => {
          releaseSessionProviderGet = () => resolve(reply());
        });
      }
      return reply();
    }
    if (method === "PUT") {
      let body = {};
      try {
        body = JSON.parse(init.body ?? "{}");
      } catch {}
      const reply = () => {
        if (sessionProviderPutStatus !== 0) {
          return respond(sessionProviderPutStatus, sessionProviderPutError);
        }
        const requested = body.provider;
        if (requested === null || requested === undefined) {
          sessionProviderOverrides[id] = null;
          return respond(200, { session: id, provider: null });
        }
        if (typeof requested !== "string" || requested.trim() === "") {
          return respond(400, { error: "session provider must be a provider name or null" });
        }
        if (!providersList.some((p) => p.name === requested)) {
          return respond(404, { error: `no provider named "${requested}"` });
        }
        sessionProviderOverrides[id] = requested;
        return respond(200, { session: id, provider: requested });
      };
      if (deferNextSessionProviderPut) {
        deferNextSessionProviderPut = false;
        return await new Promise((resolve) => {
          releaseSessionProviderPut = () => resolve(reply());
        });
      }
      return reply();
    }
  }
  const match = u.match(/^\/api\/sessions\/([^/]+)\/(events|messages|stop)(\?since=(-?\d+))?$/);
  if (match) {
    const id = decodeURIComponent(match[1]);
    const endpoint = match[2];
    const since = match[4];
    if (endpoint === "events") {
      if (method === "GET" && missingSessions.has(id)) {
        return respond(404, { error: "no session with id " + JSON.stringify(id) });
      }
      if (renumbered !== null && id === "shifty") {
        const all = renumbered.map((event, index) => ({ ...event, seq: index }));
        return respond(200, since === undefined ? all : all.filter((event) => event.seq > Number(since)));
      }
      if (since === undefined) {
        return respond(200, events[id] ?? []);
      }
      // Incremental poll: one event after the highest seq already seen. Its words are unique per
      // seq, as a real event is — the page re-reads the timeline if a poll hands back a row it is
      // already showing, so a constant `detail` here would look like a renumber on every tick.
      return respond(200, [
        { seq: Number(since) + 1, kind: "tool", detail: "polled " + id + " at " + (Number(since) + 1) },
      ]);
    }
    if (endpoint === "messages" && method === "POST") {
      return respond(200, { ok: true });
    }
    if (endpoint === "stop" && method === "POST") {
      return respond(200, { ok: true });
    }
  }
  // Tool artifact metadata: `{tools: [...]}` on 200, otherwise the configured status/body.
  // `unauthorized` above already intercepted the request with the API's 401.
  if (u === "/api/tools" && method === "GET") {
    const reply = () => {
      if (toolsStatus === 200) {
        return respond(200, { tools: toolsList });
      }
      return respond(toolsStatus, toolsError);
    };
    if (deferNextToolsGet) {
      deferNextToolsGet = false;
      return await new Promise((resolve) => {
        releaseToolsGet = () => resolve(reply());
      });
    }
    return reply();
  }

  // --- session file I/O (ADR 0031): /api/host, uploads and the per-session file views ---
  const pathOnly = u.split("?")[0];
  const query = new URLSearchParams(u.split("?")[1] ?? "");
  if (pathOnly === "/api/host" && method === "GET") {
    if (hostStatus !== 200) {
      return respond(hostStatus, { error: "host capability unavailable" });
    }
    return respond(200, { files: hostFiles, host_bridge: hostBridgeInfo });
  }
  if (pathOnly === "/api/uploads" && method === "POST") {
    let body = {};
    try {
      body = JSON.parse(init.body ?? "{}");
    } catch {}
    const reply = () => {
      if (uploadFailNames.has(body.name)) {
        uploadFailNames.delete(body.name);
        return respond(500, { error: "staging refused for " + body.name });
      }
      uploadSeq += 1;
      const upload_id = "up_" + String(uploadSeq).padStart(2, "0");
      uploads.set(upload_id, {
        name: body.name,
        size: body.size,
        state: "pending",
        bytes: 0,
        staged_sha256: body.sha256 || "",
        content: null,
      });
      return respond(201, {
        upload_id,
        name: body.name,
        size: body.size,
        expires_at: "2026-12-21T01:00:00Z",
      });
    };
    if (deferNextUploadBegin) {
      deferNextUploadBegin = false;
      return await new Promise((resolve) => {
        releaseUploadBegin = () => resolve(reply());
      });
    }
    return reply();
  }
  const uploadPut = pathOnly.match(/^\/api\/uploads\/([^/]+)\/content$/);
  if (uploadPut && method === "PUT") {
    const id = decodeURIComponent(uploadPut[1]);
    const entry = uploads.get(id);
    if (!entry) {
      return respond(404, { error: "no such upload " + id });
    }
    if (putFailNames.has(entry.name)) {
      putFailNames.delete(entry.name);
      uploads.delete(id);
      return respond(500, { error: "content refused for " + entry.name });
    }
    let content = Buffer.alloc(0);
    if (init.body && typeof init.body.arrayBuffer === "function") {
      try {
        content = Buffer.from(await init.body.arrayBuffer());
      } catch {}
    }
    entry.bytes =
      init.body && typeof init.body.size === "number" ? init.body.size : content.length;
    entry.content = content;
    entry.sha256 = crypto.createHash("sha256").update(content).digest("hex");
    entry.state = "complete";
    return respond(200, { upload_id: id, name: entry.name, state: "complete" });
  }
  const uploadDelete = pathOnly.match(/^\/api\/uploads\/([^/]+)$/);
  if (uploadDelete && method === "DELETE") {
    uploads.delete(decodeURIComponent(uploadDelete[1]));
    return respond(200, { ok: true });
  }
  // --- ADR 0033 Phase 1: model-proposed tools (person API) ---
  if (pathOnly === "/api/tool-proposals" && method === "GET") {
    const reply = () => {
      if (proposalsStatus !== 200) {
        return respond(proposalsStatus, { error: "tool proposals unavailable" });
      }
      if (proposalServedFromToolhost) {
        const running =
          toolhostState.mode === "external" ||
          (toolhostState.mode === "managed" && toolhostState.status === "running");
        return respond(200, {
          tools: proposalsList.map((row) => ({
            ...row,
            served: row.status === "active" ? running : false,
          })),
        });
      }
      return respond(200, { tools: proposalsList });
    };
    if (deferNextProposalsGet) {
      deferNextProposalsGet = false;
      return await new Promise((resolve) => {
        releaseProposalsGet = () => resolve(reply());
      });
    }
    return reply();
  }
  const proposalAction = pathOnly.match(
    /^\/api\/tool-proposals\/([^/]+)\/(grant|reject|revoke)$/,
  );
  if (proposalAction && method === "POST") {
    const id = decodeURIComponent(proposalAction[1]);
    const action = proposalAction[2];
    let body = {};
    try {
      body = JSON.parse(init.body ?? "{}");
    } catch {}
    const row = proposalsList.find((proposal) => proposal.id === id);
    if (!row) {
      return respond(404, { error: 'no tool with id "' + id + '"' });
    }
    const reply = () => {
      if (action === "grant") {
      if (proposalGrantStatus !== 200) {
        return respond(proposalGrantStatus, proposalGrantError);
      }
      if (row.status !== "pending") {
        return respond(409, {
          error:
            'tool "' +
            id +
            '" is not pending (status "' +
            row.status +
            '"); only a pending tool can be granted',
        });
      }
      row.status = "active";
      row.scope = body.scope || "session";
      row.activated_at = 1797812500;
      row.served = proposalServedOnGrant;
      return respond(200, { tool: row });
    }
    if (action === "reject") {
      if (proposalRejectStatus !== 200) {
        return respond(proposalRejectStatus, proposalRejectError);
      }
      if (row.status !== "pending") {
        return respond(409, {
          error:
            'tool "' +
            id +
            '" is not pending (status "' +
            row.status +
            '"); only a pending tool can be rejected',
        });
      }
      row.status = "rejected";
      return respond(200, { tool: row });
    }
    if (action === "revoke") {
      if (proposalRevokeStatus !== 200) {
        return respond(proposalRevokeStatus, proposalRevokeError);
      }
      if (row.status !== "active") {
        return respond(409, {
          error:
            'tool "' +
            id +
            '" is not active (status "' +
            row.status +
            '"); only an active tool can be revoked',
        });
      }
      row.status = "revoked";
      row.revoked_at = 1797812600;
      row.served = false;
      return respond(200, { tool: row });
    }
    };
    if (deferNextProposalAction) {
      deferNextProposalAction = false;
      return await new Promise((resolve) => {
        releaseProposalAction = () => resolve(reply());
      });
    }
    return reply();
  }
  // --- ADR 0035 (v0.21.0): person-managed registries — providers / MCP / skills / toolhost ---
  // Providers: GET/POST /api/providers, PUT/DELETE /api/providers/{name}, POST .../default.
  if (pathOnly === "/api/providers" && method === "GET") {
    const reply = () => {
      if (providersStatus !== 200) {
        return respond(providersStatus, { error: "providers unavailable" });
      }
      const def = providersList.find((p) => p.is_default)?.name ?? null;
      return respond(200, { providers: providersList, default: def });
    };
    if (deferNextProvidersGet) {
      deferNextProvidersGet = false;
      return await new Promise((resolve) => {
        releaseProvidersGet = () => resolve(reply());
      });
    }
    return reply();
  }
  if (pathOnly === "/api/providers" && method === "POST") {
    let body = {};
    try {
      body = JSON.parse(init.body ?? "{}");
    } catch {}
    const reply = () => {
      if (providerWriteStatus !== 0) {
        return respond(providerWriteStatus, providerWriteError);
      }
      if (!body.name || !body.base_url) {
        return respond(400, { error: "provider name and base_url are required" });
      }
      if (providersList.some((p) => p.name === body.name)) {
        return respond(409, { error: `provider "${body.name}" already exists` });
      }
      const makeDefault = body.make_default === true || providersList.length === 0;
      if (makeDefault) {
        for (const p of providersList) p.is_default = false;
      }
      providerSeq += 1;
      const provider = {
        name: body.name,
        base_url: body.base_url,
        style: body.style ?? "auto",
        api_tags: Array.isArray(body.api_tags) ? body.api_tags : [],
        anthropic_version: body.anthropic_version ?? null,
        has_credential: Boolean(
          (body.credential && body.credential.value) || body.credential_ref,
        ),
        credential_ref: body.credential_ref ?? null,
        is_default: makeDefault,
        enabled: body.enabled !== false,
        created_at: 1797812000 + providerSeq,
        updated_at: 1797812000 + providerSeq,
      };
      providersList.push(provider);
      return respond(201, { provider });
    };
    if (deferNextProviderSave) {
      deferNextProviderSave = false;
      return await new Promise((resolve) => {
        releaseProviderSave = () => resolve(reply());
      });
    }
    return reply();
  }
  const providerDefault = pathOnly.match(/^\/api\/providers\/([^/]+)\/default$/);
  if (providerDefault && method === "POST") {
    const name = decodeURIComponent(providerDefault[1]);
    if (providerDefaultStatus !== 0) {
      return respond(providerDefaultStatus, providerDefaultError);
    }
    const row = providersList.find((p) => p.name === name);
    if (!row) {
      return respond(404, { error: `no provider "${name}"` });
    }
    for (const p of providersList) p.is_default = p.name === name;
    return respond(200, { default: name });
  }
  const providerItem = pathOnly.match(/^\/api\/providers\/([^/]+)$/);
  if (providerItem) {
    const name = decodeURIComponent(providerItem[1]);
    const index = providersList.findIndex((p) => p.name === name);
    if (method === "PUT") {
      let body = {};
      try {
        body = JSON.parse(init.body ?? "{}");
      } catch {}
      const reply = () => {
        if (providerWriteStatus !== 0) {
          return respond(providerWriteStatus, providerWriteError);
        }
        if (index < 0) {
          return respond(404, { error: `no provider "${name}"` });
        }
        const row = providersList[index];
        if (body.base_url !== undefined) row.base_url = body.base_url;
        if (body.style !== undefined) row.style = body.style;
        if (Object.prototype.hasOwnProperty.call(body, "credential")) {
          if (body.credential === null) {
            row.has_credential = false;
            row.credential_ref = null;
          } else if (body.credential && body.credential.value) {
            row.has_credential = true;
            row.credential_ref = null;
          }
        }
        if (Object.prototype.hasOwnProperty.call(body, "credential_ref")) {
          row.has_credential = Boolean(body.credential_ref);
          row.credential_ref = body.credential_ref ?? null;
        }
        if (body.api_tags !== undefined) {
          row.api_tags = Array.isArray(body.api_tags) ? body.api_tags : [];
        }
        if (Object.prototype.hasOwnProperty.call(body, "anthropic_version")) {
          row.anthropic_version = body.anthropic_version ?? null;
        }
        if (body.enabled !== undefined) row.enabled = body.enabled === true;
        if (body.make_default === true) {
          for (const p of providersList) p.is_default = false;
          row.is_default = true;
        }
        row.updated_at += 1;
        return respond(200, { provider: row });
      };
      if (deferNextProviderSave) {
        deferNextProviderSave = false;
        return await new Promise((resolve) => {
          releaseProviderSave = () => resolve(reply());
        });
      }
      return reply();
    }
    if (method === "DELETE") {
      if (providerDeleteStatus !== 0) {
        return respond(providerDeleteStatus, providerDeleteError);
      }
      if (index < 0) {
        return respond(404, { error: `no provider "${name}"` });
      }
      const wasDefault = providersList[index].is_default;
      providersList.splice(index, 1);
      for (const sid of Object.keys(sessionProviderOverrides)) {
        if (sessionProviderOverrides[sid] === name) {
          delete sessionProviderOverrides[sid];
        }
      }
      if (wasDefault) {
        const next = providersList.find((p) => p.enabled) ?? null;
        for (const p of providersList) p.is_default = false;
        if (next) next.is_default = true;
      }
      return respond(204, "");
    }
  }
  // MCP servers: GET/POST /api/mcp-servers, PUT/DELETE /api/mcp-servers/{name}.
  if (pathOnly === "/api/mcp-servers" && method === "GET") {
    const reply = () => {
      if (mcpStatus !== 200) {
        return respond(mcpStatus, { error: "mcp servers unavailable" });
      }
      return respond(200, { servers: mcpServersList });
    };
    if (deferNextMcpGet) {
      deferNextMcpGet = false;
      return await new Promise((resolve) => {
        releaseMcpGet = () => resolve(reply());
      });
    }
    return reply();
  }
  if (pathOnly === "/api/mcp-servers" && method === "POST") {
    let body = {};
    try {
      body = JSON.parse(init.body ?? "{}");
    } catch {}
    const reply = () => {
      if (mcpWriteStatus !== 0) {
        return respond(mcpWriteStatus, mcpWriteError);
      }
      if (!body.name || !body.url) {
        return respond(400, { error: "MCP server name and url are required" });
      }
      if (body.name === "limes_control" || String(body.name).startsWith("limes_tool_")) {
        return respond(400, {
          error: `MCP server name "${body.name}" is reserved for console-managed tools`,
        });
      }
      if (!/^https?:\/\//.test(body.url)) {
        return respond(400, { error: "MCP server url must be http(s)" });
      }
      if (mcpServersList.some((s) => s.name === body.name)) {
        return respond(409, { error: `MCP server "${body.name}" already exists` });
      }
      const server = {
        name: body.name,
        url: body.url,
        auth_header:
          body.auth_header === undefined ? "authorization" : body.auth_header,
        has_credential: Boolean(
          (body.credential && body.credential.value) || body.credential_ref,
        ),
        credential_ref: body.credential_ref ?? null,
        tools: Array.isArray(body.tools) ? body.tools : [],
        artifact: body.artifact ?? null,
        enabled: body.enabled !== false,
        sessions:
          Array.isArray(body.sessions) && body.sessions.length > 0
            ? body.sessions
            : null,
        created_at: 1797812000,
        updated_at: 1797812000,
      };
      mcpServersList.push(server);
      return respond(201, { server });
    };
    if (deferNextMcpSave) {
      deferNextMcpSave = false;
      return await new Promise((resolve) => {
        releaseMcpSave = () => resolve(reply());
      });
    }
    return reply();
  }
  const mcpDiscover = pathOnly.match(/^\/api\/mcp-servers\/([^/]+)\/discover$/);
  if (mcpDiscover && method === "POST") {
    const name = decodeURIComponent(mcpDiscover[1]);
    const row = mcpServersList.find((s) => s.name === name);
    if (!row) {
      return respond(404, { error: `no MCP server "${name}"` });
    }
    if (mcpDiscoverStatus !== 0) {
      return respond(mcpDiscoverStatus, mcpDiscoverError);
    }
    row.tools = JSON.parse(JSON.stringify(mcpDiscoverTools));
    row.updated_at += 1;
    return respond(200, { server: row, discovered: row.tools.length });
  }
  const mcpItem = pathOnly.match(/^\/api\/mcp-servers\/([^/]+)$/);
  if (mcpItem) {
    const name = decodeURIComponent(mcpItem[1]);
    const index = mcpServersList.findIndex((s) => s.name === name);
    if (method === "PUT") {
      let body = {};
      try {
        body = JSON.parse(init.body ?? "{}");
      } catch {}
      if (mcpWriteStatus !== 0) {
        return respond(mcpWriteStatus, mcpWriteError);
      }
      if (index < 0) {
        return respond(404, { error: `no MCP server "${name}"` });
      }
      const row = mcpServersList[index];
      if (body.url !== undefined) {
        if (!/^https?:\/\//.test(body.url)) {
          return respond(400, { error: "MCP server url must be http(s)" });
        }
        row.url = body.url;
      }
      if (body.auth_header !== undefined) row.auth_header = body.auth_header;
      if (body.tools !== undefined) {
        row.tools = Array.isArray(body.tools) ? body.tools : [];
      }
      if (body.sessions !== undefined) {
        row.sessions =
          Array.isArray(body.sessions) && body.sessions.length > 0
            ? body.sessions
            : null;
      }
      if (body.enabled !== undefined) row.enabled = body.enabled === true;
      if (Object.prototype.hasOwnProperty.call(body, "artifact")) {
        row.artifact = body.artifact ?? null;
      }
      if (Object.prototype.hasOwnProperty.call(body, "credential")) {
        if (body.credential === null) {
          row.has_credential = false;
          row.credential_ref = null;
        } else if (body.credential && body.credential.value) {
          row.has_credential = true;
          row.credential_ref = null;
        }
      }
      if (Object.prototype.hasOwnProperty.call(body, "credential_ref")) {
        row.has_credential = Boolean(body.credential_ref);
        row.credential_ref = body.credential_ref ?? null;
      }
      row.updated_at += 1;
      return respond(200, { server: row });
    }
    if (method === "DELETE") {
      if (mcpDeleteStatus !== 0) {
        return respond(mcpDeleteStatus, mcpDeleteError);
      }
      if (index < 0) {
        return respond(404, { error: `no MCP server "${name}"` });
      }
      mcpServersList.splice(index, 1);
      return respond(204, "");
    }
  }
  // Skills: GET /api/skills, POST /api/skills/import, DELETE /api/skills/{name}.
  if (pathOnly === "/api/skills" && method === "GET") {
    const reply = () => {
      if (skillsStatus !== 200) {
        return respond(skillsStatus, { error: "skills unavailable" });
      }
      return respond(200, { skills: skillsList });
    };
    if (deferNextSkillsGet) {
      deferNextSkillsGet = false;
      return await new Promise((resolve) => {
        releaseSkillsGet = () => resolve(reply());
      });
    }
    return reply();
  }
  if (pathOnly === "/api/skills/import" && method === "POST") {
    let body = {};
    try {
      body = JSON.parse(init.body ?? "{}");
    } catch {}
    const reply = () => {
      if (skillImportStatus !== 0) {
        return respond(skillImportStatus, skillImportError);
      }
      if (!body.url) {
        return respond(400, { error: "skills import needs a url" });
      }
      const names = body.name ? [body.name] : ["analytics", "triage"];
      const imported = names.map((name) =>
        skillFixture(name, {
          description: `${name} skill imported from git`,
          source_url: body.url,
          source_ref: body.ref ?? null,
        }),
      );
      for (const skill of imported) {
        const existing = skillsList.findIndex((s) => s.name === skill.name);
        if (existing >= 0) {
          skillsList[existing] = skill;
        } else {
          skillsList.push(skill);
        }
      }
      return respond(201, { imported, skills: skillsList });
    };
    if (deferNextSkillImport) {
      deferNextSkillImport = false;
      return await new Promise((resolve) => {
        releaseSkillImport = () => resolve(reply());
      });
    }
    return reply();
  }
  const skillItem = pathOnly.match(/^\/api\/skills\/([^/]+)$/);
  if (skillItem && method === "PUT") {
    const name = decodeURIComponent(skillItem[1]);
    if (skillUpdateStatus !== 0) {
      return respond(skillUpdateStatus, skillUpdateError);
    }
    let body = {};
    try {
      body = JSON.parse(init.body ?? "{}");
    } catch {}
    if (typeof body.enabled !== "boolean") {
      return respond(400, { error: 'field "enabled" must be a boolean' });
    }
    const row = skillsList.find((s) => s.name === name);
    if (!row) {
      return respond(404, { error: `no skill "${name}"` });
    }
    row.enabled = body.enabled;
    row.updated_at += 1;
    return respond(200, { skill: row });
  }
  if (skillItem && method === "DELETE") {
    const name = decodeURIComponent(skillItem[1]);
    if (skillDeleteStatus !== 0) {
      return respond(skillDeleteStatus, skillDeleteError);
    }
    const index = skillsList.findIndex((s) => s.name === name);
    if (index < 0) {
      return respond(404, { error: `no skill "${name}"` });
    }
    skillsList.splice(index, 1);
    return respond(204, "");
  }
  // Toolhost: GET /api/toolhost, POST /api/toolhost/{start,stop,restart} -> direct object.
  if (pathOnly === "/api/toolhost" && method === "GET") {
    const reply = () => {
      if (toolhostGetStatus !== 200) {
        return respond(toolhostGetStatus, { error: "toolhost status unavailable" });
      }
      return respond(200, toolhostState);
    };
    if (deferNextToolhostGet) {
      deferNextToolhostGet = false;
      return await new Promise((resolve) => {
        releaseToolhostGet = () => resolve(reply());
      });
    }
    return reply();
  }
  const toolhostAction = pathOnly.match(/^\/api\/toolhost\/(start|stop|restart)$/);
  if (toolhostAction && method === "POST") {
    const action = toolhostAction[1];
    const reply = () => {
      if (toolhostPostStatus !== 0) {
        return respond(toolhostPostStatus, toolhostPostError);
      }
      if (toolhostSoftFailure) {
        toolhostState = { ...toolhostState, ...toolhostSoftFailure };
        toolhostSoftFailure = null;
        return respond(200, toolhostState);
      }
      if (action === "stop") {
        toolhostState = { ...toolhostState, status: "stopped", detail: "" };
      } else if (toolhostNextStatus) {
        toolhostState = { ...toolhostState, status: toolhostNextStatus, detail: "" };
        toolhostNextStatus = null;
      } else {
        toolhostState = { ...toolhostState, status: "running", detail: "" };
      }
      return respond(200, toolhostState);
    };
    if (deferNextToolhostPost) {
      deferNextToolhostPost = false;
      return await new Promise((resolve) => {
        releaseToolhostPost = () => resolve(reply());
      });
    }
    return reply();
  }
  // Secrets: GET /api/secrets, POST /api/secrets, DELETE /api/secrets/{id}.
  if (pathOnly === "/api/secrets" && method === "GET") {
    const reply = () => {
      if (secretsStatus !== 200) {
        return respond(secretsStatus, { error: "secrets unavailable" });
      }
      return respond(200, { secrets: secretsList });
    };
    if (deferNextSecretsGet) {
      deferNextSecretsGet = false;
      return await new Promise((resolve) => {
        releaseSecretsGet = () => resolve(reply());
      });
    }
    return reply();
  }
  if (pathOnly === "/api/secrets" && method === "POST") {
    let body = {};
    try {
      body = JSON.parse(init.body ?? "{}");
    } catch {}
    const reply = () => {
      if (secretCreateStatus !== 0) {
        return respond(secretCreateStatus, secretCreateError);
      }
      if (!body.kind || !String(body.kind).trim()) {
        return respond(400, { error: 'secret "kind" is required' });
      }
      if (typeof body.value !== "string" || body.value.trim() === "") {
        return respond(400, { error: 'secret "value" is required' });
      }
      secretSeq += 1;
      const id = "sec_" + secretSeq.toString(16).padStart(24, "0");
      const secret = secretFixture(id, {
        kind: body.kind,
        label: body.label ?? "",
        fingerprint: crypto.createHash("sha256").update(body.value).digest("hex"),
        created_at: 1797812000 + secretSeq,
        updated_at: 1797812000 + secretSeq,
      });
      secretsList.push(secret);
      return respond(201, { secret });
    };
    if (deferNextSecretCreate) {
      deferNextSecretCreate = false;
      return await new Promise((resolve) => {
        releaseSecretCreate = () => resolve(reply());
      });
    }
    return reply();
  }
  const secretItem = pathOnly.match(/^\/api\/secrets\/([^/]+)$/);
  if (secretItem && method === "DELETE") {
    const id = decodeURIComponent(secretItem[1]);
    if (secretDeleteStatus !== 0) {
      return respond(secretDeleteStatus, secretDeleteError);
    }
    const index = secretsList.findIndex((s) => s.id === id);
    if (index < 0) {
      return respond(404, { error: `no secret with id "${id}"` });
    }
    const refs = [
      ...providersList.filter((p) => p.credential_ref === id).map((p) => `provider "${p.name}"`),
      ...mcpServersList.filter((m) => m.credential_ref === id).map((m) => `MCP server "${m.name}"`),
    ];
    if (refs.length > 0) {
      return respond(409, {
        error:
          `secret "${id}" is still referenced by ${refs.join(", ")}; ` +
          "remove or change those credentials first",
      });
    }
    secretsList.splice(index, 1);
    return respond(204, "");
  }
  // Retention: GET /api/retention, POST /api/retention/prune.
  if (pathOnly === "/api/retention" && method === "GET") {
    const reply = () => {
      if (retentionGetStatus !== 200) {
        return respond(retentionGetStatus, { error: "retention unavailable" });
      }
      return respond(200, retentionReport);
    };
    if (deferNextRetentionGet) {
      deferNextRetentionGet = false;
      return await new Promise((resolve) => {
        releaseRetentionGet = () => resolve(reply());
      });
    }
    return reply();
  }
  if (pathOnly === "/api/retention/prune" && method === "POST") {
    const reply = () => {
      if (retentionPruneStatus !== 0) {
        return respond(retentionPruneStatus, retentionPruneError);
      }
      const before = retentionReport;
      let result;
      if (retentionNextPruneResult) {
        result = retentionNextPruneResult;
        retentionNextPruneResult = null;
      } else {
        const bytes = before.candidates.reduce((total, c) => total + (c.bytes ?? 0), 0);
        result = {
          bytes_freed: bytes,
          cutoff: before.cutoff,
          days: before.days,
          errors: [],
          removed: before.candidates.map((c) => c.path),
        };
      }
      if (result.errors.length === 0) {
        retentionReport = { ...before, candidates: [] };
      }
      return respond(200, result);
    };
    if (deferNextRetentionPrune) {
      deferNextRetentionPrune = false;
      return await new Promise((resolve) => {
        releaseRetentionPrune = () => resolve(reply());
      });
    }
    return reply();
  }

  // --- P1b: projects, patch export and push ---
  if (pathOnly === "/api/projects" && (method === "GET" || method === "POST")) {
    if (method === "GET") {
      const reply = () => {
        if (projectsStatus !== 200) {
          return respond(projectsStatus, { error: "projects unavailable" });
        }
        return respond(200, { projects: projectsList });
      };
      if (deferNextProjectsGet) {
        deferNextProjectsGet = false;
        return await new Promise((resolve) => {
          releaseProjectsGet = () => resolve(reply());
        });
      }
      return reply();
    }
    let body = {};
    try {
      body = JSON.parse(init.body ?? "{}");
    } catch {}
    const reply = () => {
      if (projectCreateStatus !== 201) {
        return respond(projectCreateStatus, projectCreateError);
      }
      projectSeq += 1;
      const project = {
        id: "prj_" + String(projectSeq).padStart(2, "0"),
        name: body.name ?? "",
        repo_url: body.repo_url ?? "",
        ref: body.ref ?? null,
        instructions: body.instructions ?? "",
        created_at: 1797812000 + projectSeq,
        updated_at: 1797812000 + projectSeq,
      };
      projectsList.push(project);
      return respond(201, { project });
    };
    if (deferNextProjectPost) {
      deferNextProjectPost = false;
      return await new Promise((resolve) => {
        releaseProjectPost = () => resolve(reply());
      });
    }
    return reply();
  }
  const projectItem = pathOnly.match(/^\/api\/projects\/([^/]+)$/);
  if (projectItem) {
    const pid = decodeURIComponent(projectItem[1]);
    const index = projectsList.findIndex((project) => project.id === pid);
    if (method === "GET") {
      if (index < 0) {
        return respond(404, { error: "no project " + pid });
      }
      return respond(200, { project: projectsList[index] });
    }
    if (method === "DELETE") {
      if (projectDeleteStatus !== 204 && projectDeleteStatus !== 200) {
        return respond(projectDeleteStatus, projectDeleteError);
      }
      if (index >= 0) {
        projectsList.splice(index, 1);
      }
      return respond(204, "");
    }
  }
  const patchExport = pathOnly.match(
    /^\/api\/sessions\/([^/]+)\/export\/patch$/,
  );
  if (patchExport && method === "GET") {
    const id = decodeURIComponent(patchExport[1]);
    if (!(id in patchBySession)) {
      return respond(404, {
        error: 'no diff has been written for session "' + id + '" yet',
      });
    }
    return respond(200, patchBySession[id]);
  }
  const pushBranch = pathOnly.match(/^\/api\/sessions\/([^/]+)\/push$/);
  if (pushBranch && method === "POST") {
    const id = decodeURIComponent(pushBranch[1]);
    if (pushStatus !== 200) {
      return respond(pushStatus, pushError);
    }
    let body = {};
    try {
      body = JSON.parse(init.body ?? "{}");
    } catch {}
    const branch = body.branch || "limes/" + id;
    return respond(200, {
      session: id,
      branch,
      commit: pushCommit,
      pushed: true,
    });
  }
  // P1a human files: GET lists the session's human channel; POST attaches a completed staging
  // upload by id (conflict on an existing name; success consumes the staging entry).
  const humanFiles = pathOnly.match(/^\/api\/sessions\/([^/]+)\/human-files$/);
  if (humanFiles) {
    const id = decodeURIComponent(humanFiles[1]);
    if (method === "GET") {
      if (humanFilesStatus !== 200) {
        return respond(humanFilesStatus, {
          error: "human files are not available on this console",
        });
      }
      const reply = () =>
        respond(200, { session: id, files: humanFilesBySession[id] ?? [] });
      if (deferNextHumanFiles) {
        deferNextHumanFiles = false;
        return await new Promise((resolve) => {
          releaseHumanFiles = () => resolve(reply());
        });
      }
      return reply();
    }
    if (method === "POST") {
      let body = {};
      try {
        body = JSON.parse(init.body ?? "{}");
      } catch {}
      const upload = uploads.get(body.upload_id);
      if (!upload || upload.state !== "complete") {
        return respond(400, {
          error:
            "no completed upload with id " + JSON.stringify(body.upload_id ?? ""),
        });
      }
      if (humanAttachFailNames.has(upload.name)) {
        humanAttachFailNames.delete(upload.name);
        return respond(500, { error: "human channel unavailable" });
      }
      const list = humanFilesBySession[id] ?? [];
      if (list.some((file) => file.name === upload.name)) {
        return respond(409, {
          error:
            'a human file named "' +
            upload.name +
            '" already exists in this session\'s human channel',
        });
      }
      humanFileSeq += 1;
      const file = {
        id: "hf_" + String(humanFileSeq).padStart(2, "0"),
        name: upload.name,
        path: "/human/files/" + upload.name,
        bytes: upload.size,
        sha256: "e".repeat(64),
        created_at: 1797811500 + humanFileSeq,
      };
      list.push(file);
      humanFilesBySession[id] = list;
      uploads.delete(body.upload_id);
      return respond(201, { file });
    }
  }
  const sessionFile = pathOnly.match(
    /^\/api\/sessions\/([^/]+)\/(sources|workspace|diff|artifacts)$/,
  );
  if (sessionFile) {
    const id = decodeURIComponent(sessionFile[1]);
    const kind = sessionFile[2];
    if (kind === "sources" && method === "GET") {
      const reply = () =>
        respond(200, { session: id, sources: sourcesBySession[id] ?? [] });
      if (deferNextSourcesGet) {
        deferNextSourcesGet = false;
        return await new Promise((resolve) => {
          releaseSourcesGet = () => resolve(reply());
        });
      }
      return reply();
    }
    if (kind === "workspace" && method === "GET") {
      const tree = workspaceBySession[id];
      if (!tree) {
        return respond(404, { error: "no workspace for session " + id });
      }
      return respond(200, { session: id, ...tree });
    }
    if (kind === "diff" && method === "GET") {
      const diff = diffBySession[id];
      if (diff === undefined || diff === null) {
        return respond(404, { error: "no diff has been written yet" });
      }
      return respond(200, diff);
    }
    if (kind === "artifacts" && method === "GET") {
      return respond(200, { session: id, artifacts: artifactsBySession[id] ?? [] });
    }
    if (kind === "artifacts" && method === "POST") {
      let body = {};
      try {
        body = JSON.parse(init.body ?? "{}");
      } catch {}
      const rel = body.path ?? "";
      if (!rel || rel.includes("..") || rel.startsWith("/")) {
        return respond(400, { error: "invalid path" });
      }
      const list = artifactsBySession[id] ?? [];
      const existing = list.find((a) => a.from === "pinned" && a.path === rel);
      if (existing) {
        return respond(200, { artifact: existing, created: false });
      }
      pinSeq += 1;
      const artifact = {
        id: "art_pin_" + pinSeq,
        title: rel.split("/").pop(),
        path: rel,
        bytes: fileBytes(rel).length,
        sha256: "d".repeat(64),
        from: "pinned",
        created_at: 1797811380,
      };
      list.push(artifact);
      artifactsBySession[id] = list;
      return respond(201, { artifact, created: true });
    }
  }
  const sourceContent = pathOnly.match(
    /^\/api\/sessions\/([^/]+)\/sources\/([^/]+)\/content$/,
  );
  if (sourceContent && method === "GET") {
    const sid = decodeURIComponent(sourceContent[2]);
    if (sid === "src_a") {
      return respond(200, { ok: true }, fileBytes("notes.md"));
    }
    if (sid === "src_b") {
      return respond(200, { ok: true }, fileBytes("docs/spec.txt"));
    }
    return respond(404, { error: "no such source" });
  }
  const workspaceFile = pathOnly.match(
    /^\/api\/sessions\/([^/]+)\/workspace\/file$/,
  );
  if (workspaceFile && method === "GET") {
    const id = decodeURIComponent(workspaceFile[1]);
    const rel = query.get("path") ?? "";
    const download =
      query.get("download") === "1" || query.get("download") === "true";
    if (!rel || rel.includes("..") || rel.startsWith("/")) {
      return respond(400, { error: "invalid path" });
    }
    const tree = workspaceBySession[id];
    if (
      !tree ||
      !tree.entries.some((entry) => entry.path === rel && entry.kind === "file")
    ) {
      return respond(404, { error: "no such file " + rel });
    }
    if (download) {
      return respond(200, { ok: true }, fileBytes(rel));
    }
    if (isImage(rel)) {
      return respond(200, { ok: true }, fileBytes(rel));
    }
    if (rel === "outputs/archive.bin") {
      return respond(415, {
        error: "preview is not available for this file type; use download",
      });
    }
    if (rel === "outputs/huge.txt") {
      return respond(413, { error: "file is too large to preview; download it" });
    }
    return respond(200, fileBytes(rel));
  }
  const artifactPreview = pathOnly.match(
    /^\/api\/sessions\/([^/]+)\/artifacts\/([^/]+)\/preview$/,
  );
  if (artifactPreview && method === "GET") {
    const id = decodeURIComponent(artifactPreview[1]);
    const aid = decodeURIComponent(artifactPreview[2]);
    const artifact = (artifactsBySession[id] ?? []).find((a) => a.id === aid);
    if (!artifact) {
      return respond(404, { error: "no such artifact " + aid });
    }
    if (isImage(artifact.path)) {
      return respond(200, { ok: true }, fileBytes(artifact.path));
    }
    if (artifact.path === "outputs/archive.bin") {
      return respond(415, {
        error: "preview is not available for this file type; use download",
      });
    }
    return respond(200, fileBytes(artifact.path));
  }
  const artifactDownload = pathOnly.match(
    /^\/api\/sessions\/([^/]+)\/artifacts\/([^/]+)$/,
  );
  if (artifactDownload && method === "GET") {
    const id = decodeURIComponent(artifactDownload[1]);
    const aid = decodeURIComponent(artifactDownload[2]);
    const artifact = (artifactsBySession[id] ?? []).find((a) => a.id === aid);
    if (!artifact) {
      return respond(404, { error: "no such artifact " + aid });
    }
    return respond(200, { ok: true }, fileBytes(artifact.path));
  }
  return respond(404, { error: "no such endpoint" });
};

// ---------------------------------------------------------------------------------------
// Fake P2 host bridge (ADR 0034): a real Node `http` server on 127.0.0.1:0. The console
// fetch stub forwards any request whose URL starts with `bridgeBase` to it through the real
// Node fetch, so the UI's bridge client is exercised over HTTP (bearer header, raw bytes,
// JSON errors, cancellation). The fake implements the contract's subset the browser uses:
// CORS + Origin allowlist, `POST /grants`, `GET /grants/{id}`, snapshot file reads (with
// changed-since-snapshot 409s), `POST /grants/{id}/plan` and `POST /grants/{id}/files` with
// `confirm=0|1`, forced 409s and injected per-file failures. All state is reset by
// `resetBridgeState()` from `reset2`.
// ---------------------------------------------------------------------------------------
const BRIDGE_TOKEN = "b".repeat(64);
const BRIDGE_ORIGIN = "http://127.0.0.1:18991";
const bridgeFiles = new Map([
  ["docs/plan.txt", Buffer.from("plan line one\nplan line two\n")],
  ["notes.md", Buffer.from("folder notes\n")],
]);
const bridgeManifest = () =>
  [...bridgeFiles.entries()]
    .sort((a, b) => (a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0))
    .map(([p, bytes]) => ({
      path: p,
      size: bytes.length,
      sha256: crypto.createHash("sha256").update(bytes).digest("hex"),
    }));
let bridgeSnapshotName = "project-notes";
let bridgeDestinationName = "exports";
let bridgeSnapshotCancelled = false;
let bridgeSaveCancelled = false;
let bridgeSnapshotEmpty = false;
let bridgeGrantErrorStatus = 0;
let bridgeGrantErrorBody = { error: "no native folder picker available on this host" };
let bridgeChangedSnapshotFiles = new Set();
let bridgeDestinationFiles = new Map();
let bridgeForce409Paths = new Set();
let bridgeFailPaths = new Map();
let bridgeGrants = new Map();
let bridgeGrantSeq = 0;
let bridgeRequests = [];
let bridgeFilesRead = [];
let bridgeWrites = [];
let bridgeWriteAttempts = [];
let bridgeCorsOk = false;

function resetBridgeState() {
  bridgeSnapshotName = "project-notes";
  bridgeDestinationName = "exports";
  bridgeSnapshotCancelled = false;
  bridgeSaveCancelled = false;
  bridgeSnapshotEmpty = false;
  bridgeGrantErrorStatus = 0;
  bridgeGrantErrorBody = { error: "no native folder picker available on this host" };
  bridgeChangedSnapshotFiles = new Set();
  bridgeDestinationFiles = new Map();
  bridgeForce409Paths = new Set();
  bridgeFailPaths = new Map();
  bridgeGrants = new Map();
  bridgeGrantSeq = 0;
  bridgeRequests = [];
  bridgeFilesRead = [];
  bridgeWrites = [];
  bridgeWriteAttempts = [];
  bridgeCorsOk = false;
}

async function handleBridgeRequest(req, res, body) {
  const parsed = new URL(req.url, "http://127.0.0.1");
  const pathname = parsed.pathname;
  const query = parsed.searchParams;
  const origin = req.headers.origin;
  const originAllowed =
    origin === BRIDGE_ORIGIN || origin === "http://localhost:18991";
  bridgeRequests.push({
    method: req.method,
    path: pathname,
    query: Object.fromEntries(query.entries()),
    headers: req.headers,
    body,
    origin,
  });
  const baseHeaders = {
    "Cache-Control": "no-store",
    "X-Content-Type-Options": "nosniff",
  };
  if (originAllowed) {
    baseHeaders["Access-Control-Allow-Origin"] = origin;
    baseHeaders["Vary"] = "Origin";
    bridgeCorsOk = true;
  }
  const json = (status, payload, extra = {}) => {
    res.writeHead(status, {
      ...baseHeaders,
      "Content-Type": "application/json",
      ...extra,
    });
    res.end(JSON.stringify(payload));
  };
  const raw = (status, buffer, filename) => {
    res.writeHead(status, {
      ...baseHeaders,
      "Content-Type": "application/octet-stream",
      "Content-Length": buffer.length,
      "Content-Disposition": 'attachment; filename="' + filename + '"',
    });
    res.end(buffer);
  };
  if (req.method === "OPTIONS") {
    if (!originAllowed) {
      json(403, { error: "origin not allowed" });
      return;
    }
    res.writeHead(204, {
      "Access-Control-Allow-Origin": origin,
      Vary: "Origin",
      "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
      "Access-Control-Allow-Headers": "authorization, content-type",
      "Access-Control-Max-Age": "600",
      "Cache-Control": "no-store",
    });
    res.end();
    return;
  }
  if (origin !== undefined && !originAllowed) {
    json(403, { error: "origin not allowed" });
    return;
  }
  if (pathname !== "/health") {
    if (req.headers.authorization !== "Bearer " + BRIDGE_TOKEN) {
      json(
        401,
        { error: "missing or invalid bearer token" },
        { "WWW-Authenticate": "Bearer" },
      );
      return;
    }
  }
  let jsonBody = {};
  try {
    jsonBody = JSON.parse(body.toString("utf8") || "{}");
  } catch {}
  if (pathname === "/health" && req.method === "GET") {
    json(200, { ok: true, service: "limes-host-bridge" });
    return;
  }
  if (pathname === "/grants" && req.method === "POST") {
    if (jsonBody.path || jsonBody.root || jsonBody.folder) {
      json(400, {
        error: "the bridge chooses folders only through the host picker",
      });
      return;
    }
    if (jsonBody.purpose !== "snapshot" && jsonBody.purpose !== "save") {
      json(400, { error: "invalid purpose" });
      return;
    }
    if (bridgeGrantErrorStatus) {
      json(bridgeGrantErrorStatus, bridgeGrantErrorBody);
      return;
    }
    if (jsonBody.purpose === "snapshot" && bridgeSnapshotCancelled) {
      json(200, { cancelled: true });
      return;
    }
    if (jsonBody.purpose === "save" && bridgeSaveCancelled) {
      json(200, { cancelled: true });
      return;
    }
    const id =
      (jsonBody.purpose === "snapshot" ? "snap_" : "save_") +
      String(++bridgeGrantSeq).padStart(2, "0");
    if (jsonBody.purpose === "snapshot") {
      const manifest = bridgeSnapshotEmpty ? [] : bridgeManifest();
      const skipped = bridgeSnapshotEmpty
        ? []
        : [
            {
              path: ".env",
              kind: "file",
              reason: "secret pattern (never snapshotted)",
            },
            {
              path: "node_modules",
              kind: "dir",
              reason: "skipped build directory",
            },
          ];
      bridgeGrants.set(id, {
        purpose: "snapshot",
        name: bridgeSnapshotName,
        manifest,
        skipped,
      });
      json(200, {
        grant_id: id,
        name: bridgeSnapshotName,
        purpose: "snapshot",
        summary: {
          files: manifest.length,
          bytes: manifest.reduce((n, row) => n + row.size, 0),
          skipped,
          truncated: false,
        },
      });
      return;
    }
    bridgeGrants.set(id, {
      purpose: "save",
      name: bridgeDestinationName,
      manifest: [],
      skipped: [],
    });
    json(200, {
      grant_id: id,
      name: bridgeDestinationName,
      purpose: "save",
      summary: {},
    });
    return;
  }
  const grantMatch = pathname.match(/^\/grants\/([^/]+)$/);
  if (grantMatch && req.method === "GET") {
    const grant = bridgeGrants.get(grantMatch[1]);
    if (!grant) {
      json(404, { error: "no such grant" });
      return;
    }
    if (grant.purpose === "snapshot") {
      json(200, {
        grant_id: grantMatch[1],
        name: grant.name,
        purpose: "snapshot",
        summary: {
          files: grant.manifest.length,
          bytes: grant.manifest.reduce((n, row) => n + row.size, 0),
          skipped: grant.skipped,
          truncated: false,
        },
        files: grant.manifest,
      });
    } else {
      json(200, {
        grant_id: grantMatch[1],
        name: grant.name,
        purpose: "save",
        summary: {},
      });
    }
    return;
  }
  const filesMatch = pathname.match(/^\/grants\/([^/]+)\/files$/);
  if (filesMatch) {
    const grant = bridgeGrants.get(filesMatch[1]);
    if (!grant) {
      json(404, { error: "no such grant" });
      return;
    }
    const rel = query.get("path") ?? "";
    if (grant.purpose === "snapshot") {
      if (req.method !== "GET") {
        json(405, { error: "method not allowed" }, { Allow: "GET" });
        return;
      }
      const row = grant.manifest.find((file) => file.path === rel);
      if (!row) {
        json(404, { error: "no such manifest file: " + rel });
        return;
      }
      if (bridgeChangedSnapshotFiles.has(rel)) {
        json(409, {
          error: "file changed since snapshot: " + rel + "; re-pick the folder",
        });
        return;
      }
      bridgeFilesRead.push(rel);
      raw(200, bridgeFiles.get(rel), rel.split("/").pop());
      return;
    }
    if (req.method !== "POST") {
      json(405, { error: "method not allowed" }, { Allow: "POST" });
      return;
    }
    const confirm = query.get("confirm") === "1";
    if (
      !rel ||
      rel.startsWith("/") ||
      rel.includes("..") ||
      rel.includes("\\")
    ) {
      json(400, { error: "invalid path" });
      return;
    }
    bridgeWriteAttempts.push({ path: rel, confirm, bytes: body });
    if (bridgeForce409Paths.has(rel) && !confirm) {
      bridgeForce409Paths.delete(rel);
      bridgeDestinationFiles.set(rel, Buffer.from("appeared before write"));
      json(409, {
        error: "file exists: " + rel + "; set confirm=1 to overwrite",
        conflicts: [rel],
        changed_since_snapshot: [],
      });
      return;
    }
    const existing = bridgeDestinationFiles.get(rel);
    const changed =
      existing !== undefined && bridgeChangedSnapshotFiles.has(rel);
    if (existing !== undefined && !confirm) {
      json(409, {
        error: "file exists: " + rel + "; set confirm=1 to overwrite",
        conflicts: [rel],
        changed_since_snapshot: changed ? [rel] : [],
      });
      return;
    }
    if (bridgeFailPaths.has(rel)) {
      const failure = bridgeFailPaths.get(rel);
      json(failure.status, { error: failure.error });
      return;
    }
    bridgeDestinationFiles.set(rel, Buffer.from(body));
    bridgeWrites.push({ path: rel, confirm, bytes: Buffer.from(body) });
    json(200, {
      path: rel,
      bytes: body.length,
      overwritten: existing !== undefined,
    });
    return;
  }
  const planMatch = pathname.match(/^\/grants\/([^/]+)\/plan$/);
  if (planMatch && req.method === "POST") {
    const grant = bridgeGrants.get(planMatch[1]);
    if (!grant) {
      json(404, { error: "no such grant" });
      return;
    }
    if (grant.purpose !== "save") {
      json(409, { error: "plan is for save grants only" });
      return;
    }
    const paths = Array.isArray(jsonBody.paths) ? jsonBody.paths : [];
    const rows = paths.map((p) => {
      const exists = bridgeDestinationFiles.has(p);
      const changed = exists && bridgeChangedSnapshotFiles.has(p);
      return { path: p, exists, changed_since_snapshot: changed };
    });
    const overwrites = rows.filter((row) => row.exists).map((row) => row.path);
    const changed = rows
      .filter((row) => row.changed_since_snapshot)
      .map((row) => row.path);
    json(200, {
      files: rows,
      overwrites,
      changed_since_snapshot: changed,
      requires_confirmation: overwrites.length > 0 || changed.length > 0,
    });
    return;
  }
  json(404, { error: "not found" });
}

// ---------------------------------------------------------------------------------------
// A DOM and the globals the compiled module reads: `document`, `sessionStorage`,
// `fetch`, timers. (luna reaches the host through the global object.)
// ---------------------------------------------------------------------------------------

const dom = new JSDOM(fs.readFileSync(htmlPath, "utf8"), {
  url: "http://127.0.0.1:18991/",
  runScripts: "outside-only",
});
globalThis.window = dom.window;
globalThis.document = dom.window.document;
globalThis.sessionStorage = dom.window.sessionStorage;
Object.defineProperty(globalThis, "navigator", {
  value: dom.window.navigator,
  configurable: true,
});
for (const name of [
  "HTMLElement",
  "HTMLInputElement",
  "Node",
  "Element",
  "Event",
  "MouseEvent",
  "KeyboardEvent",
  "InputEvent",
  "CustomEvent",
]) {
  if (dom.window[name]) {
    globalThis[name] = dom.window[name];
  }
}

const wait = (ms = 25) => new Promise((resolve) => setTimeout(resolve, ms));
const $ = (selector) => dom.window.document.querySelector(selector);
const $$ = (selector) => [...dom.window.document.querySelectorAll(selector)];
const click = (element) =>
  element.dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true }));
const typeInto = (element, value) => {
  element.value = value;
  element.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
};
// Fill the token form and press Connect (used again after a 401 has sent the page back).
async function connectWithToken(value = "devtoken") {
  const field = $("#token-input");
  field.value = value;
  field.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
  $("#connect").dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true }));
  await wait();
}
const sessionIds = () =>
  $$("#sessions li.session").map((row) => row.querySelector(".id")?.textContent);

// ---------------------------------------------------------------------------------------
// Scroll stand-in. jsdom does no layout: every element has `scrollHeight === clientHeight === 0`,
// so every `scrollTop = scrollHeight` a page does is an invisible write of 0. Reading the final
// `scrollTop` proves nothing either, because the root effect repaints by clearing `#app` and
// rebuilding the subtree: the element a repaint scrolls is gone before a test could look at it.
//
// What is observable is the *write*. Geometry is installed on `Element.prototype` (so it is
// already in place when a repaint creates its elements), giving every timeline a 400 px body in
// a 100 px viewport and recording each `scrollTop` write in `scrollWrites`. "Carried to the
// newest event" then means a write of 400 (the full height), and "left where the person put it"
// means no such write at all.
// ---------------------------------------------------------------------------------------
const TIMELINE_HEIGHT = 400;
const TIMELINE_VIEWPORT = 100;
const TIMELINE_BOTTOM = TIMELINE_HEIGHT - TIMELINE_VIEWPORT; // 300: "scrolled to the end"
// Every `scrollTop` written to the detail pane, in order (400 = "go to the end"). `.pane`
// owns the overflow; `#timeline` is just the list inside it, so this is the element the page
// reads before a repaint and sets afterwards.
let scrollWrites = [];
// Every detail pane the page has written a scroll to. The page reads the position of the
// element it is about to replace, so the test keeps this set at the position it means to test.
const liveTimelines = new Set();
const installScrollGeometry = () => {
  const proto = dom.window.Element.prototype;
  const realScrollHeight = Object.getOwnPropertyDescriptor(proto, "scrollHeight");
  const realClientHeight = Object.getOwnPropertyDescriptor(proto, "clientHeight");
  Object.defineProperty(proto, "scrollHeight", {
    configurable: true,
    get() {
      return this.id === "detail-body" ? TIMELINE_HEIGHT : realScrollHeight.get.call(this);
    },
  });
  Object.defineProperty(proto, "clientHeight", {
    configurable: true,
    get() {
      return this.id === "detail-body" ? TIMELINE_VIEWPORT : realClientHeight.get.call(this);
    },
  });
  Object.defineProperty(proto, "scrollTop", {
    configurable: true,
    get() {
      return this.__scrollTop ?? 0;
    },
    set(value) {
      if (this.id === "detail-body") {
        scrollWrites.push(value);
        liveTimelines.add(this);
      }
      this.__scrollTop = Math.max(0, Math.min(TIMELINE_BOTTOM, Math.trunc(value)));
    },
  });
};
// Did anything carry a timeline to its last row since the last call?
function tookWritesToTheEnd() {
  const took = scrollWrites.some((value) => value >= TIMELINE_HEIGHT);
  scrollWrites = [];
  return took;
}

// ---------------------------------------------------------------------------------------
// The test
// ---------------------------------------------------------------------------------------

// 1. No token: the page must ask for one instead of rendering a blank screen.
installScrollGeometry();
await import(pathToFileURL(appPath).href);
await wait();
assert($("#token-input") !== null, "no token: token input is shown");
assert($("#connect") !== null, "no token: Connect button is shown");
assert(
  $("#token-input")?.getAttribute("aria-label") === "Console bearer token",
  "a11y: the token field has a name a screen reader can read",
  "aria-label=" + $("#token-input")?.getAttribute("aria-label"),
);
assert($(".app") === null, "no token: the session panes are not shown");
assert(dom.window.sessionStorage.getItem("limesToken") === null, "no token: sessionStorage is empty");
assert(
  dom.window.document.activeElement?.id === "token-input",
  "a11y: the token field receives focus on the token screen",
  dom.window.document.activeElement?.id,
);

// 2. Connect with a pasted token: GET /api/sessions with the bearer header.
const tokenInput = $("#token-input");
tokenInput.value = "devtoken";
tokenInput.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
tokenInput.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
await wait();
assert($("#token-input") === null && $("#sessions") !== null, "connect: Enter on the token field connects without a click");

const listCalls = calls.filter((call) => call.url === "/api/sessions");
assert(listCalls.length === 1, "connect: GET /api/sessions was called once", "calls=" + listCalls.length);
assert(
  listCalls[0]?.init?.headers?.Authorization === "Bearer devtoken",
  "connect: Authorization: Bearer devtoken was sent",
  JSON.stringify(listCalls[0]?.init?.headers ?? null),
);
assert(dom.window.sessionStorage.getItem("limesToken") === "devtoken", "connect: token is kept in sessionStorage");
assert(
  dom.window.location.href.indexOf("devtoken") === -1,
  "connect: token never appears in the URL",
  dom.window.location.href,
);

const rows = $$("#sessions li.session");
assert(rows.length === 2, "sessions: two rows rendered", "rows=" + rows.length);
// The rows are the page's primary navigation, so they must be reachable and operable without a
// mouse: focusable (tabindex) and their role announced, not a bare <li> with a click handler.
assert(
  rows.every((row) => row.getAttribute("tabindex") === "0"),
  "sessions: every row is focusable from the keyboard",
  rows.map((row) => row.getAttribute("tabindex")).join(","),
);
assert(
  rows.every((row) => row.getAttribute("role") === "button"),
  "sessions: every row announces itself as a control",
  rows.map((row) => row.getAttribute("role")).join(","),
);
assert(
  rows.map((row) => row.querySelector(".id")?.textContent).join(",") === "probe,bench",
  "sessions: ids are probe and bench",
  rows.map((row) => row.textContent.trim()).join(" | "),
);
// The id alone says nothing about what the session is doing; the task is the readable title and
// the id stays next to it, so a person can still name the session in a bug report.
assert(
  rows.every((row) => row.getAttribute("title")?.includes("tidy the build") || row.getAttribute("title")?.includes("benchmark it")),
  "sessions: the row title carries the task",
  rows.map((row) => row.getAttribute("title")).join(" | "),
);
assert(
  rows[0]?.querySelector(".task")?.textContent === "tidy the build",
  "sessions: the task is shown, not only the id",
  rows[0]?.textContent,
);
assert($(".app") !== null, "sessions: main panes are shown");
assert($("#sessions li.empty") === null, "sessions: no empty-state row when sessions exist");

// 3. Pick the second session: GET /api/sessions/bench/events from the beginning.
//    A keyboard user presses Enter (or Space) on the focused row instead of clicking it.
const pressKey = (element, key) =>
  element.dispatchEvent(new dom.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true }));
pressKey($$("#sessions li.session")[1], "Enter");
await wait();
assert(
  $$("#sessions li.session")[1].classList.contains("selected"),
  "keyboard: Enter on a focused session row selects it",
  "classes=" + $$("#sessions li.session").map((row) => row.className).join(" | "),
);
assert(
  calls.some((call) => call.url === "/api/sessions/bench/events"),
  "keyboard: Enter loads the selected session's timeline",
  "urls=" + calls.map((call) => call.url).join(" "),
);
// Space is the other key a button-shaped control answers to; it must not scroll the page instead.
pressKey($$("#sessions li.session")[0], " ");
await wait();
assert(
  $$("#sessions li.session")[0].classList.contains("selected"),
  "keyboard: Space on a focused session row selects it",
  "classes=" + $$("#sessions li.session").map((row) => row.className).join(" | "),
);
// Back to bench through the mouse for the rest of the test.
const clicksMark = calls.length;
$$("#sessions li.session")[1].dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true }));
await wait();

const detailCalls = calls.slice(clicksMark).filter((call) => call.url.includes("/events"));
assert(detailCalls.length === 1, "select: GET /events was called once", "calls=" + detailCalls.length);
assert(
  detailCalls[0]?.url === "/api/sessions/bench/events",
  "select: the request is for bench and has no `since` on first load",
  detailCalls[0]?.url,
);
assert(
  detailCalls[0]?.init?.headers?.Authorization === "Bearer devtoken",
  "select: the events request carries the bearer header",
);
assert($(".detail-host") !== null, "select: the detail pane exists");
assert(
  $(".pane .meta")?.textContent.includes("loop minimal"),
  "select: the meta line names the harness that ran the session",
  $(".pane .meta")?.textContent,
);
const subtasks = $$(".pane .subtasks li").map((row) => row.textContent.trim());
assert(
  subtasks.length === 2 && subtasks[0] === "agent · plan · done" && subtasks[1] === "shell · done",
  "select: each delegated subtask is listed with the loop that ran it",
  "subtasks=" + JSON.stringify(subtasks),
);
assert($(".pane h2")?.textContent === "benchmark it", "select: the detail header names the task", $(".pane h2")?.textContent);
assert(
  $$("#sessions li.session")[1].classList.contains("selected"),
  "select: the bench row is highlighted",
);
const timeline = $$("#timeline li.ev");
assert(timeline.length === 3, "select: three events rendered", "rows=" + timeline.length);
assert(
  timeline[0]?.querySelector(".kind")?.textContent === "model" &&
    timeline[1]?.querySelector(".kind")?.textContent === "unknown" &&
    timeline[2]?.querySelector(".kind")?.textContent === "done",
  "select: event kinds are shown",
  timeline.map((row) => row.textContent.trim()).join(" | "),
);
assert(
  timeline[0]?.querySelector(".detail")?.textContent.includes("cargo build"),
  "select: event detail text is shown",
);
// An event whose `kind` the API did not send must not render an empty column: the class says
// "unknown", but a blank label looks like a rendering bug rather than a missing field.
assert(
  timeline.every((row) => (row.querySelector(".kind")?.textContent ?? "") !== ""),
  "timeline: every row labels its kind",
  timeline.map((row) => JSON.stringify(row.querySelector(".kind")?.textContent)).join(","),
);

// 3b. The session detail endpoint: GET /api/sessions/bench supplies liveness, counters and
//     the model's summary, rendered under the title.
const factCalls = calls.slice(clicksMark).filter((call) => call.url === "/api/sessions/bench");
assert(factCalls.length === 1, "detail: GET /api/sessions/bench was called once", "calls=" + factCalls.length);
assert(
  factCalls[0]?.init?.headers?.Authorization === "Bearer devtoken",
  "detail: the detail request carries the bearer header",
);
assert(
  $(".pane .meta")?.textContent.includes("done · 7 turns · $0.50"),
  "detail: liveness, turns and spend are shown",
  $(".pane .meta")?.textContent,
);
assert($(".pane .summary")?.textContent === "all clean", "detail: the model's summary is shown", $(".pane .summary")?.textContent);
assert(
  $(".pane .endpoint")?.textContent === "model: http://magpie.limes.svc.cluster.local:8080/v1 (openai)",
  "detail: the effective model endpoint recorded at launch is shown",
  $(".pane .endpoint")?.textContent,
);

// 4. The timeline polls by absolute seq instead of re-reading everything.
await wait(1700);
const pollCalls = calls.filter((call) => /\/events\?since=2$/.test(call.url));
assert(pollCalls.length >= 1, "poll: GET /events?since=2 was called", "urls=" + calls.map((c) => c.url).join(" "));
assert(
  pollCalls[0]?.init?.headers?.Authorization === "Bearer devtoken",
  "poll: the poll request carries the bearer header",
);
const polled = $$("#timeline li.ev");
assert(polled.length === 4, "poll: the new event was appended", "rows=" + polled.length);
assert(
  polled[3]?.querySelector(".detail")?.textContent === "polled bench at 3",
  "poll: the appended row is the polled event",
  polled[3]?.textContent,
);

// 4b. The poll repaints the whole page, and a repaint must not yank the timeline to the end:
//     a person reading an older turn would lose their place every 1.5 s. A repaint of a timeline
//     the person *is* at the end of still follows the newest event, which is the point of the
//     auto-scroll: both halves of the rule are asserted below.
// The page decides what to do from the position of the `#timeline` it is about to replace, so the
// test keeps the live element where the person would have left it: scrolled up (150, mid-history)
// or at the end (300).
const placeTimeline = (position) => {
  const current = $("#detail-body");
  if (current) {
    current.__scrollTop = position;
  }
  for (const element of liveTimelines) {
    element.__scrollTop = position;
  }
};
placeTimeline(TIMELINE_VIEWPORT * 1.5);
scrollWrites = [];
await wait(1700);
const repaints = calls.filter((call) => /\/api\/sessions\/bench\/events\?since=\d+$/.test(String(call.url)));
assert(repaints.length >= 2, "scroll: the timeline repainted at least once", "polls=" + repaints.length);
assert(
  $$("#timeline li.ev").length > 3,
  "scroll: the poll appended a row, so the assertion is about a real repaint",
  "rows=" + $$("#timeline li.ev").length,
);
assert(
  !tookWritesToTheEnd(),
  "scroll: a repaint does not carry a scrolled-up timeline to the end",
  "writes=" + JSON.stringify(scrollWrites),
);
assert(
  $("#detail-body")?.scrollTop === TIMELINE_VIEWPORT * 1.5,
  "scroll: the scrolled-up reading position is restored exactly",
  String($("#detail-body")?.scrollTop),
);

// The other half: a person already at the end must keep following new rows.
placeTimeline(TIMELINE_BOTTOM);
const before = calls.length;
await wait(1700);
assert(
  calls.length > before,
  "scroll: a second poll happened for the at-the-end case",
  "calls=" + (calls.length - before),
);
assert(
  tookWritesToTheEnd(),
  "scroll: a repaint carries a timeline at the end to the newest event",
  "writes=" + JSON.stringify(scrollWrites),
);
assert(
  $("#detail-body")?.scrollTop === TIMELINE_BOTTOM,
  "scroll: the pane ends at its last event",
  String($("#detail-body")?.scrollTop),
);

// 4c. `seq` is a position in the server's merged list, not a stable id, and the list is rebuilt
//     on every request (transcript first, then exec records by timestamp, then the ledger). A
//     background task or a late sub-agent exec therefore *inserts* rows in the middle and every
//     later row's `seq` moves up. Paging with `since=<last seq>` then hides the rows that slid
//     into `seq <= last`: the timeline silently loses events, forever. The page must notice that
//     the answer does not continue from where it was and reload the whole timeline instead.
renumbered = [
  { kind: "system", detail: "you are an agent" },
  { kind: "model", detail: "step one" },
];
sessionList = originalSessions.concat([
  { session: "shifty", status: "running", turns: 1, cost_usd: 0, task: "watch it" },
]);
// The page holds the list it fetched at Connect, so the fake's extra row only shows after a
// reload: "Use a different token" then connects again, which re-reads the list.
click($("#disconnect"));
await wait();
await connectWithToken();
click($$("#sessions li.session").find((row) => row.querySelector(".id")?.textContent === "shifty"));
await wait();
assert(
  $$("#timeline li.ev").length === 2,
  "resync: the session's timeline loads from the beginning",
  "rows=" + $$("#timeline li.ev").length,
);
const shiftyUrls = () => calls.filter((call) => String(call.url).startsWith("/api/sessions/shifty/events"));
assert(
  shiftyUrls().filter((call) => String(call.url) === "/api/sessions/shifty/events").length === 1,
  "resync: the timeline is loaded from the beginning once, before the first poll",
  "urls=" + shiftyUrls().map((call) => call.url).join(" "),
);
// Two rows appear at the *front* of the merged list (a task ledger row and a sub-agent exec that
// sort before the transcript). They take seq 0 and 1, so the two rows already shown move to 2 and
// 3; `?since=1` therefore answers with seq 2,3 — the rows already on screen, renamed — and the two
// new rows at seq 0,1 can never be returned at all. The page must notice that the answer repeats
// `seq` values it has already shown and re-read the whole timeline.
renumbered.unshift({ kind: "tool", detail: "[agent-1] $ ./run → exit 0" });
renumbered.unshift({ kind: "task", detail: "agent task 7 started" });
await wait(1700);
const kinds = $$("#timeline li.ev").map((row) => row.querySelector(".detail")?.textContent);
assert(
  shiftyUrls().some((call) => /since=1$/.test(String(call.url))),
  "resync: the page polls from the last seq it saw",
  "urls=" + shiftyUrls().map((call) => call.url).join(" "),
);
assert(
  shiftyUrls().filter((call) => String(call.url) === "/api/sessions/shifty/events").length === 2,
  "resync: a renumbered answer triggers one full reload of the timeline",
  "urls=" + shiftyUrls().map((call) => call.url).join(" "),
);
assert(
  kinds.includes("agent task 7 started") && kinds.includes("[agent-1] $ ./run → exit 0"),
  "resync: rows that slid in front of the cursor are not lost",
  "details=" + JSON.stringify(kinds),
);
assert(
  new Set(kinds).size === kinds.length,
  "resync: a renumbered answer does not append duplicate rows",
  "details=" + JSON.stringify(kinds),
);
assert(
  kinds[2] === "you are an agent" && kinds[3] === "step one",
  "resync: the reload keeps the timeline in the server's order",
  "details=" + JSON.stringify(kinds),
);
renumbered = null; // back to the plain fake for the rest of the test
// Back to the bench session the rest of the test drives, with the list the fake had before.
sessionList = originalSessions.slice();
click($("#disconnect"));
await wait();
await connectWithToken();
click($$("#sessions li.session").find((row) => row.querySelector(".id")?.textContent === "bench"));
await wait();
assert(
  $("#stop")?.textContent === "Stop command",
  "stop command: the composer button is labelled Stop command",
  $("#stop")?.textContent,
);
assert(
  $("#stop")?.disabled === true,
  "stop command: disabled for a session that is not running",
);
assert(
  $("#send")?.disabled === false && $("#delete-session")?.disabled === false,
  "local actions: Send and Stop session are enabled for a local session",
);

// 5. Send a message: POST /api/sessions/bench/messages with {"text": ...}.
const say = $("#say-input");
say.value = "use make -j4";
say.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
$("#send").dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true }));
await wait();

const sendCalls = calls.filter((call) => call.url === "/api/sessions/bench/messages");
assert(sendCalls.length === 1, "send: POST /messages was called once", "calls=" + sendCalls.length);
assert(sendCalls[0]?.method === "POST", "send: it is a POST", sendCalls[0]?.method);
assert(
  sendCalls[0]?.init?.headers?.Authorization === "Bearer devtoken",
  "send: the message request carries the bearer header",
);
let sentText = null;
try {
  sentText = JSON.parse(sendCalls[0]?.init?.body).text;
} catch {
  // asserted below
}
assert(sentText === "use make -j4", "send: the body is {\"text\":\"use make -j4\"}", String(sendCalls[0]?.init?.body));
assert(
  $("#notice")?.textContent === "queued for the agent's next turn (session is not running)",
  "send: the page says queued for the agent's next turn and notes a non-running session",
  $("#notice")?.textContent,
);
assert($("#say-input")?.value === "", "send: the input is cleared", $("#say-input")?.value);
// A sent line clears the box on its own, without waiting for some later repaint to come along
// and rebuild the input from `draft`: the box the person is typing in is the DOM's, and after
// a successful send nothing else may be scheduled to repaint it. Typing again immediately and
// pressing Send must post only the new line.
typeInto($("#say-input"), "and again");
assert(
  $("#say-input")?.value === "and again",
  "send: the cleared box accepts the next line",
  $("#say-input")?.value,
);
$("#say-input").value = "";
typeInto($("#say-input"), "second line");
click($("#send"));
await wait();
{
  const second = calls.filter((call) => call.url === "/api/sessions/bench/messages");
  let secondText = null;
  try {
    secondText = JSON.parse(second[1]?.init?.body).text;
  } catch {
    // asserted below
  }
  assert(
    second.length === 2 && secondText === "second line",
    "send: a second line sends exactly the new text, not the old line appended",
    "sent=" + secondText,
  );
  assert(
    $("#say-input")?.value === "",
    "send: the box is empty again after the second send",
    JSON.stringify($("#say-input")?.value),
  );
}
// A confirmation is not a failure: the notice carries a class the stylesheet colours green.
// (`index.html`: `.notice` is the red error colour, `.notice.ok` overrides it.)
assert(
  $("#notice")?.classList.contains("ok"),
  "send: a success notice is marked ok, not shown in the error colour",
  "class=" + $("#notice")?.className,
);
assert(
  !$("#notice")?.classList.contains("error"),
  "send: a success notice is not marked as an error",
  "class=" + $("#notice")?.className,
);
// The notice is a status line that appears and changes on its own, so a screen reader has to be
// told to announce it rather than a person having to go looking for it.
assert(
  $("#notice")?.getAttribute("aria-live") === "polite",
  "a11y: the notice is announced when it changes",
  "aria-live=" + $("#notice")?.getAttribute("aria-live"),
);
// Every text field needs a name a screen reader can read out.
for (const [selector, label] of [
  ["#say-input", "a label for the message box"],
  ["#token-input", "a label for the token field"],
]) {
  if ($(selector) === null) {
    continue;
  }
  const ariaLabel = $(selector)?.getAttribute("aria-label");
  const labelledBy = $(selector)?.getAttribute("aria-labelledby");
  const labelEl = labelledBy ? dom.window.document.getElementById(labelledBy) : null;
  const forLabel = dom.window.document.querySelector(`label[for="${selector.slice(1)}"]`);
  assert(
    (ariaLabel !== null && ariaLabel !== "") || labelEl !== null || forLabel !== null,
    "a11y: " + label,
    "aria-label=" + ariaLabel,
  );
}
// The class is only worth anything if the generated atoms separate the two colours: the ok
// notice carries the green atom and not the red one; the red atom still exists in #luna-css.
{
  const css = dom.window.document.querySelector("style#luna-css")?.textContent ?? "";
  const tokens = ($("#notice")?.getAttribute("class") ?? "").split(/\s+/).filter(Boolean);
  const okAtom = tokens.find((t) => t.startsWith("_") && css.includes("." + t + "{color:var(--ok)}"));
  const errorAtom = /\._[0-9a-z]+\{color:var\(--danger\)\}/.test(css);
  const hasErrorAtom = tokens.some((t) => t.startsWith("_") && css.includes("." + t + "{color:var(--danger)}"));
  assert(
    okAtom !== undefined && errorAtom && !hasErrorAtom,
    "styles: the ok notice atom is green while the error notice atom is red",
    "class=" + ($("#notice")?.className ?? ""),
  );
}

// 6. Stop command: POST /api/sessions/probe/stop. Probe is the running local session;
//    a not-running session's Stop command is disabled and explained (checked above).
click($$("#sessions li.session").find((row) => row.querySelector(".id")?.textContent === "probe"));
await wait();
assert(
  $("#stop")?.disabled === false,
  "stop command: enabled for a running local session",
);
$("#stop").dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true }));
await wait();
const stopCalls = calls.filter((call) => call.url === "/api/sessions/probe/stop");
assert(stopCalls.length === 1, "stop: POST /stop was called once", "calls=" + stopCalls.length);
assert(stopCalls[0]?.method === "POST", "stop: it is a POST", stopCalls[0]?.method);
assert($("#notice")?.textContent === "stop requested", "stop: the page says a stop was requested", $("#notice")?.textContent);
assert(
  $("#notice")?.classList.contains("ok"),
  "stop: a success notice is marked ok",
  "class=" + $("#notice")?.className,
);

// 7. New session: New opens an inline form; Create POSTs {"task":…} once, then refreshes the
//    list, selects the new session and says "started <id>".
let mark = calls.length;
click($("#new-session"));
await wait();
assert($("#new-task") !== null, "new: New opens the inline task form");
assert(
  dom.window.document.activeElement?.id === "new-task",
  "new: the task box receives focus when the form opens",
  dom.window.document.activeElement?.id,
);
assert($("#new-model") !== null, "new: the form has the optional model field");
assert(
  $("#new-model")?.getAttribute("placeholder") === "Model (blank = deployment default)",
  "new: the model field explains the blank default",
  $("#new-model")?.getAttribute("placeholder"),
);
assert(
  ($("#new-model")?.getAttribute("aria-label") ?? "") !== "",
  "a11y: the model field has a label a screen reader can read",
  $("#new-model")?.getAttribute("aria-label"),
);
assert($("#create-session") !== null && $("#cancel-new") !== null, "new: the form has Create and Cancel");
assert($("#new-session") === null, "new: the New button is replaced by the form");

deferNextCreate = true;
typeInto($("#new-task"), "rotate the logs");
click($("#create-session"));
await wait();
const postCalls = () =>
  calls.filter((call) => call.url === "/api/sessions" && call.method === "POST");
assert(postCalls().length === 1, "new: POST /api/sessions was called once", "calls=" + postCalls().length);
assert(
  postCalls()[0]?.init?.headers?.Authorization === "Bearer devtoken",
  "new: the create request carries the bearer header",
  JSON.stringify(postCalls()[0]?.init?.headers ?? null),
);
let createBody = null;
try {
  createBody = JSON.parse(postCalls()[0]?.init?.body);
} catch {
  // asserted below
}
assert(
  createBody !== null && Object.keys(createBody).join(",") === "task" && createBody.task === "rotate the logs",
  "new: the body is {\"task\":\"rotate the logs\"} and nothing else",
  String(postCalls()[0]?.init?.body),
);
assert($("#create-session")?.disabled === true, "new: Create is disabled while the request is in flight");
// A second click while the first request is in flight must not start a second session.
click($("#create-session"));
await wait();
assert(postCalls().length === 1, "new: a second click does not POST twice", "calls=" + postCalls().length);

releaseCreate();
await wait(80);
assert($("#new-task") === null && $("#new-session") !== null, "new: a 201 closes the form");
assert(
  sessionIds().includes("fresh"),
  "new: the refreshed list contains the new session",
  sessionIds().join(","),
);
const freshRow = $$("#sessions li.session").find(
  (row) => row.querySelector(".id")?.textContent === "fresh",
);
assert(freshRow?.classList.contains("selected"), "new: the new session is selected");
assert($("#notice")?.textContent === "started fresh", "new: the page says started <id>", $("#notice")?.textContent);
assert(
  $("#notice")?.classList.contains("ok"),
  "new: the started notice is marked ok",
  "class=" + $("#notice")?.className,
);
assert($(".pane h2")?.textContent === "rotate the logs", "new: the detail pane shows the new session's task", $(".pane h2")?.textContent);
const freshEventCalls = calls
  .slice(mark)
  .filter((call) => call.url === "/api/sessions/fresh/events");
assert(freshEventCalls.length === 1, "new: the new session's timeline is loaded", "calls=" + freshEventCalls.length);
assert(
  !calls.some((call) => /\/api\/sessions\/fresh\/events\?since=/.test(String(call.url))),
  "new: the first timeline load starts from an empty since",
);

// 8. A read-only deployment (501): the console's own sentence is shown, the form stays open
//    so the task can be edited and retried — this is not a network failure.
createStatus = 501;
createError = { error: READ_ONLY_ERROR };
click($("#new-session"));
await wait();
typeInto($("#new-task"), "try again");
$("#new-task").dispatchEvent(
  new dom.window.KeyboardEvent("keydown", { key: "Enter", ctrlKey: true, bubbles: true, cancelable: true }),
);
await wait();
assert(
  $("#notice")?.textContent === "read-only deployment: " + READ_ONLY_ERROR,
  "new 501: the server's error is shown verbatim under a read-only note",
  $("#notice")?.textContent,
);
assert(
  $("#notice")?.textContent.includes("does not start sessions"),
  "new 501: the refusal sentence is visible",
  $("#notice")?.textContent,
);
assert(
  $("#notice")?.textContent.includes("read-only deployment"),
  "new 501: the refusal is explained as a read-only deployment",
  $("#notice")?.textContent,
);
assert(
  !$("#notice")?.textContent.includes("could not reach the console"),
  "new 501: a 501 is not classified as a network error",
  $("#notice")?.textContent,
);
assert($("#new-task") !== null, "new 501: the form is still open for a retry");
assert($("#new-task")?.value === "try again", "new 501: the typed task is kept", $("#new-task")?.value);
// A refusal keeps the error colour: only the three confirmations are "ok".
assert(
  !$("#notice")?.classList.contains("ok"),
  "new 501: a refusal is not marked ok",
  "class=" + $("#notice")?.className,
);

// 9. A 409 (the console refuses the request for its own reason): show the error sentence.
createStatus = 409;
createError = { error: 'session "probe" already exists' };
typeInto($("#new-task"), "collide");
click($("#create-session"));
await wait();
assert(
  $("#notice")?.textContent === 'could not start a session (HTTP 409): session "probe" already exists',
  "new 409: the server's error is shown verbatim",
  $("#notice")?.textContent,
);
assert($("#new-task") !== null, "new 409: the form is still open");
click($("#cancel-new"));
await wait();
assert($("#new-task") === null && $("#new-session") !== null, "new: Cancel closes the form without creating anything");
assert(
  dom.window.document.activeElement?.id === "new-session",
  "new: Cancel returns focus to the New session button",
  dom.window.document.activeElement?.id,
);
createStatus = 201;

// 10. Delete: the first click only arms "Confirm delete?" (and reverts after 3 s); the second
//     click DELETEs exactly once; a 200 removes the row and clears the detail pane.
mark = calls.length;
click($$("#sessions li.session").find((row) => row.querySelector(".id")?.textContent === "probe"));
await wait();
assert($("#delete-session")?.textContent === "Stop session", "stop session: the button starts out as Stop session", $("#delete-session")?.textContent);
assert(
  $$("#sessions li.session").find((row) => row.querySelector(".id")?.textContent === "probe")?.classList.contains("selected"),
  "delete: the Delete button belongs to the selected session",
);
click($("#delete-session"));
await wait();
assert($("#delete-session")?.textContent === "Confirm stop session?", "stop session: the first click asks for confirmation", $("#delete-session")?.textContent);
assert(
  calls.filter((call) => call.method === "DELETE").length === 0,
  "delete: the first click sends no request",
);
await wait(3300);
assert(
  $("#delete-session")?.textContent === "Stop session",
  "stop session: the confirmation reverts after 3 s without a second click",
  $("#delete-session")?.textContent,
);
assert(calls.filter((call) => call.method === "DELETE").length === 0, "delete: the reverted confirmation sent nothing");
click($("#delete-session"));
await wait();
click($("#delete-session"));
await wait(120);
const deleteCalls = calls.slice(mark).filter((call) => call.method === "DELETE");
assert(deleteCalls.length === 1, "delete: one DELETE was sent", "calls=" + deleteCalls.length);
assert(deleteCalls[0]?.url === "/api/sessions/probe", "delete: the request names the selected session", deleteCalls[0]?.url);
assert(
  deleteCalls[0]?.init?.headers?.Authorization === "Bearer devtoken",
  "delete: the DELETE carries the bearer header",
);
assert(!sessionIds().includes("probe"), "delete: the row is gone from the list", sessionIds().join(","));
assert($(".pane h2") === null, "delete: the detail pane was cleared");
assert(
  $(".pane .hint")?.textContent === "Select a session on the left.",
  "delete: the pane asks for a selection",
  $(".pane .hint")?.textContent,
);
assert($("#notice")?.textContent === "stopped probe", "delete: the page says stopped <id>", $("#notice")?.textContent);
assert(
  $("#notice")?.classList.contains("ok"),
  "delete: the stopped notice is marked ok, not a failure",
  "class=" + $("#notice")?.className,
);

// 11. Deleting the selected session stops its timeline polling: no more events requests.
const pollsAfterDelete = calls.filter((call) =>
  String(call.url).startsWith("/api/sessions/probe/events?since="),
).length;
await wait(1700);
assert(
  calls.filter((call) => String(call.url).startsWith("/api/sessions/probe/events?since=")).length ===
    pollsAfterDelete,
  "delete: polling for the deleted session stopped",
);

// 12. A 409 from DELETE (started by someone else): show the error, leave the list alone.
mark = calls.length;
click($$("#sessions li.session").find((row) => row.querySelector(".id")?.textContent === "bench"));
await wait();
deleteStatus = 409;
deleteError = {
  error: 'session "bench" was not started by this console, so it cannot be stopped here',
};
click($("#delete-session"));
await wait();
assert($("#delete-session")?.textContent === "Confirm stop session?", "stop session 409: the confirmation still arms first");
click($("#delete-session"));
await wait();
assert(
  calls.slice(mark).filter((call) => call.method === "DELETE").length === 1,
  "delete 409: one DELETE was sent",
);
assert(
  $("#notice")?.textContent ===
    'could not stop the session (HTTP 409): session "bench" was not started by this console, so it cannot be stopped here',
  "stop session 409: the server's error is shown verbatim",
  $("#notice")?.textContent,
);
assert(sessionIds().includes("bench"), "delete 409: the row stays in the list", sessionIds().join(","));
assert($(".pane h2")?.textContent === "benchmark it", "delete 409: the session stays selected", $(".pane h2")?.textContent);

// 12b. DELETE on a read-only deployment is the same 501 sentence, again shown verbatim.
deleteStatus = 501;
deleteError = { error: READ_ONLY_ERROR };
click($("#delete-session"));
await wait();
click($("#delete-session"));
await wait();
assert(
  $("#notice")?.textContent === "could not stop the session (HTTP 501): " + READ_ONLY_ERROR,
  "stop session 501: the read-only refusal is shown verbatim",
  $("#notice")?.textContent,
);
assert(sessionIds().includes("bench"), "delete 501: the row stays in the list", sessionIds().join(","));
deleteStatus = 200;

// 12c. A failed launch with no meta.json is visible and selectable: the page shows the
//      recorded model endpoint and the bounded kubelet/API-server evidence, and it never
//      retries or restarts the session on its own.
sessionList = originalSessions.concat([
  { session: "failed", status: "failed", turns: 0, cost_usd: 0, task: "tidy the failed build" },
]);
click($("#disconnect"));
await wait();
await connectWithToken();
const failedMark = calls.length;
click($$("#sessions li.session").find((row) => row.querySelector(".id")?.textContent === "failed"));
await wait(120);
const failedRow = $$("#sessions li.session").find(
  (row) => row.querySelector(".id")?.textContent === "failed",
);
assert(
  failedRow?.classList.contains("selected") && failedRow?.querySelector(".status")?.textContent.trim() === "failed",
  "failed launch: the row is selectable and says failed",
  failedRow?.textContent,
);
assert($(".pane h2")?.textContent === "tidy the failed build", "failed launch: the detail pane opens on the task", $(".pane h2")?.textContent);
assert(
  $(".pane .endpoint")?.textContent === "model: http://magpie.limes.svc.cluster.local:8080/v1 (openai)",
  "failed launch: the endpoint recorded for the launch is shown",
  $(".pane .endpoint")?.textContent,
);
assert(
  $(".pane .failure .failure-head")?.textContent === "launch failed: Pod phase Failed",
  "failed launch: the failure block names the Pod phase",
  $(".pane .failure .failure-head")?.textContent,
);
const containerLines = $$(".pane .failure .diagnostics-containers li").map((row) => row.textContent);
assert(
  containerLines.length === 2 &&
    containerLines[0] === "agent: terminated · Error · exit 1 · agent command failed" &&
    containerLines[1] === "gateway: waiting · CrashLoopBackOff · back-off restarting failed container",
  "failed launch: each container's state, reason, exit code and message is shown",
  JSON.stringify(containerLines),
);
const eventLines = $$(".pane .failure .diagnostics-events li").map((row) => row.textContent);
assert(
  eventLines.length === 1 && eventLines[0] === "Warning · Failed · agent container exited with error",
  "failed launch: the recent Pod event is shown",
  JSON.stringify(eventLines),
);
const failedRequests = calls
  .slice(failedMark)
  .filter((call) => call.method === "POST" || call.method === "DELETE");
assert(
  failedRequests.length === 0,
  "failed launch: showing it does not retry or restart anything",
  "requests=" + failedRequests.map((call) => call.method + " " + call.url).join(" | "),
);
// Back to the two-session list the rest of the page-level assertions expect.
sessionList = originalSessions.slice();
click($("#disconnect"));
await wait();
await connectWithToken();

// 13. A 401 sends the page back to the token form and drops the stale token.
unauthorized = true;
$$("#sessions li.session")[0].dispatchEvent(new dom.window.MouseEvent("click", { bubbles: true }));
await wait();
assert($("#token-input") !== null, "401: the token form is shown again");
assert($("#auth-notice")?.textContent.includes("invalid or expired token"), "401: the page explains why", $("#auth-notice")?.textContent);
assert($(".app") === null, "401: the session panes are gone");
assert(dom.window.sessionStorage.getItem("limesToken") === null, "401: the stale token was removed");

// 14. The two new actions follow the same 401 rule: the page returns to the token form.
unauthorized = false;
await connectWithToken();
assert($(".app") !== null, "401: reconnecting restores the session list");
assert(sessionIds().length === 2, "401: the list is reloaded after reconnecting", sessionIds().join(","));

// POST /api/sessions -> 401 (opening the form reads the provider list while still
// authorized, so only the create request carries the stale token).
click($("#new-session"));
await wait();
unauthorized = true;
typeInto($("#new-task"), "will be refused");
click($("#create-session"));
await wait();
assert($("#token-input") !== null, "401: a create request sends the page back to the token form");
assert(
  $("#auth-notice")?.textContent.includes("invalid or expired token"),
  "401: the create 401 explains why",
  $("#auth-notice")?.textContent,
);
assert(dom.window.sessionStorage.getItem("limesToken") === null, "401: the create 401 dropped the token");

// DELETE /api/sessions/{id} -> 401
unauthorized = false;
await connectWithToken();
click($$("#sessions li.session")[0]);
await wait();
unauthorized = true;
click($("#delete-session"));
await wait();
assert($("#delete-session")?.textContent === "Confirm stop session?", "401: the stop session confirmation arms before the request");
click($("#delete-session"));
await wait();
assert($("#token-input") !== null, "401: a delete request sends the page back to the token form");
assert(dom.window.sessionStorage.getItem("limesToken") === null, "401: the delete 401 dropped the token");

// 15. A reload keeps the token: a page opened with sessionStorage already set must load
//    straight into the session list without asking again.
calls.length = 0;
unauthorized = false; // a fresh page with a still-valid token
sessionList = originalSessions.slice(); // the reload test expects the original two rows
const dom2 = new JSDOM(fs.readFileSync(htmlPath, "utf8"), {
  url: "http://127.0.0.1:18991/",
  runScripts: "outside-only",
});
dom2.window.sessionStorage.setItem("limesToken", "devtoken");
globalThis.window = dom2.window;
globalThis.document = dom2.window.document;
globalThis.sessionStorage = dom2.window.sessionStorage;
for (const name of ["HTMLElement", "HTMLInputElement", "Node", "Element", "Event", "MouseEvent", "InputEvent"]) {
  if (dom2.window[name]) {
    globalThis[name] = dom2.window[name];
  }
}
// Session-file tests observe downloads and object URLs without a real browser download:
// jsdom does not implement navigation from `<a download>`, so anchor clicks are recorded, and
// the object-URL calls are wrapped to see what the page creates and revokes.
dom2.window.HTMLAnchorElement.prototype.click = function () {
  downloads.push({
    href: this.getAttribute("href"),
    download: this.getAttribute("download"),
  });
};
const realCreateObjectURL = URL.createObjectURL.bind(URL);
const realRevokeObjectURL = URL.revokeObjectURL.bind(URL);
URL.createObjectURL = (blob) => {
  const url = realCreateObjectURL(blob);
  objectUrls.push(url);
  return url;
};
URL.revokeObjectURL = (url) => {
  revokedUrls.push(url);
  try {
    realRevokeObjectURL(url);
  } catch {}
};

// Node caches a file:// module by path (a query does not create a second instance), so the
// fresh "page load" is imported as a data: URL: same bundle, new module instance.
const bundle = fs.readFileSync(appPath, "utf8");
await import("data:text/javascript;base64," + Buffer.from(bundle).toString("base64"));
await wait();
assert(
  dom2.window.document.querySelector("#token-input") === null,
  "restore: token from sessionStorage skips the token form",
);
assert(
  dom2.window.document.querySelectorAll("#sessions li.session").length === 2,
  "restore: the session list is loaded after the reload",
);
assert(
  calls.some((call) => call.url === "/api/sessions"),
  "restore: the reload fetched /api/sessions",
);

// 16. Background refresh: the sidebar must notice a session started elsewhere and a row's
//     counters changing, without the person reloading the page. The facts timer refreshes a
//     running session's header/summary; a finished one is not polled again.
const benchRow = sessionList.find((row) => row.session === "bench");
if (benchRow) {
  benchRow.turns = 8;
}
sessionList.push({ session: "late", status: "running", turns: 0, cost_usd: 0, task: "appeared later" });
await wait(5200);
// The reloaded page lives in dom2; the shared `$`/`$$` helpers read the first DOM, whose page
// is still on the token form from the 401 tests.
const doc2 = dom2.window.document;
const rows2 = () => [...doc2.querySelectorAll("#sessions li.session")];
const refreshedIds = rows2().map((row) => row.querySelector(".id")?.textContent);
assert(
  refreshedIds.includes("late"),
  "refresh: a session created elsewhere appears in the sidebar",
  refreshedIds.join(","),
);
const refreshedBench = rows2().find((row) => row.querySelector(".id")?.textContent === "bench");
assert(
  refreshedBench?.querySelector(".turns")?.textContent.trim() === "8 turns",
  "refresh: a changed row is updated in the sidebar",
  refreshedBench?.textContent,
);
// Select the running probe and let its facts poll pick up a changed turn count and summary.
const probeRow = rows2().find((row) => row.querySelector(".id")?.textContent === "probe");
probeRow.dispatchEvent(new dom2.window.MouseEvent("click", { bubbles: true }));
await wait(120);
detailOverrides = { probe: { turns: 9, summary: "updated summary" } };
await wait(3200);
assert(
  doc2.querySelector(".pane .meta")?.textContent.includes("9 turns"),
  "refresh: the open session's facts are refreshed while it runs",
  doc2.querySelector(".pane .meta")?.textContent,
);
assert(
  doc2.querySelector(".pane .summary")?.textContent === "updated summary",
  "refresh: the open session's summary is refreshed with its facts",
  doc2.querySelector(".pane .summary")?.textContent,
);

// ---------------------------------------------------------------------------------------
// Console<->UI interaction changes: capability-gated actions, silent stop refresh, connection
// banner, vanished selection, optional model field, stopped badge.
// ---------------------------------------------------------------------------------------
const q2 = (selector) => doc2.querySelector(selector);
const qa2 = (selector) => [...doc2.querySelectorAll(selector)];
const click2 = (element) =>
  element.dispatchEvent(new dom2.window.MouseEvent("click", { bubbles: true }));
const type2 = (element, value) => {
  element.value = value;
  element.dispatchEvent(new dom2.window.Event("input", { bubbles: true }));
};
async function connect2(value = "devtoken") {
  type2(q2("#token-input"), value);
  click2(q2("#connect"));
  await wait();
}
const row2 = (id) =>
  qa2("#sessions li.session").find((row) => row.querySelector(".id")?.textContent === id);
const probeBase = () => ({
  session: "probe",
  status: "running",
  turns: 3,
  cost_usd: 0.25,
  task: "tidy the build",
});
const benchBase = () => ({
  session: "bench",
  status: "done",
  turns: 7,
  cost_usd: 0.5,
  task: "benchmark it",
});
const reset2 = async (list, overrides = {}, options = {}) => {
  sessionList = list;
  detailOverrides = overrides;
  hostFiles = options.hostFiles === undefined ? true : options.hostFiles;
  hostStatus = options.hostStatus === undefined ? 200 : options.hostStatus;
  hostBridgeInfo = options.hostBridge === undefined ? null : options.hostBridge;
  resetBridgeState();
  uploads.clear();
  uploadFailNames.clear();
  putFailNames.clear();
  uploadSeq = 0;
  for (const key of Object.keys(humanFilesBySession)) {
    delete humanFilesBySession[key];
  }
  humanFileSeq = 0;
  humanAttachFailNames.clear();
  humanFilesStatus = 200;
  deferNextHumanFiles = false;
  releaseHumanFiles = null;
  deferNextUploadBegin = false;
  releaseUploadBegin = null;
  projectsList = [];
  projectSeq = 0;
  projectsStatus = 200;
  deferNextProjectsGet = false;
  releaseProjectsGet = null;
  deferNextProjectPost = false;
  releaseProjectPost = null;
  deferNextSourcesGet = false;
  releaseSourcesGet = null;
  projectCreateStatus = 201;
  projectCreateError = { error: "invalid project" };
  projectDeleteStatus = 204;
  projectDeleteError = { error: "could not delete the project" };
  for (const key of Object.keys(patchBySession)) {
    delete patchBySession[key];
  }
  pushStatus = 200;
  pushError = { error: "push failed for branch" };
  pushCommit = "a".repeat(40);
  proposalsList = [];
  proposalsStatus = 200;
  proposalGrantStatus = 200;
  proposalGrantError = { error: "could not grant the tool: store busy" };
  proposalRejectStatus = 200;
  proposalRejectError = { error: "could not reject the tool: store busy" };
  proposalRevokeStatus = 200;
  proposalRevokeError = { error: "could not remove the active tool: disk full" };
  proposalServedOnGrant = true;
  proposalServedFromToolhost = false;
  deferNextProposalsGet = false;
  releaseProposalsGet = null;
  deferNextProposalAction = false;
  releaseProposalAction = null;
  providersList = [];
  providerSeq = 0;
  providersStatus = 200;
  providerWriteStatus = 0;
  providerWriteError = { error: "provider write refused" };
  providerDeleteStatus = 0;
  providerDeleteError = { error: "provider delete refused" };
  providerDefaultStatus = 0;
  providerDefaultError = { error: "default refused" };
  deferNextProvidersGet = false;
  releaseProvidersGet = null;
  deferNextProviderSave = false;
  releaseProviderSave = null;
  mcpServersList = [];
  mcpStatus = 200;
  mcpWriteStatus = 0;
  mcpWriteError = { error: "mcp write refused" };
  mcpDeleteStatus = 0;
  mcpDeleteError = { error: "mcp delete refused" };
  deferNextMcpGet = false;
  releaseMcpGet = null;
  deferNextMcpSave = false;
  releaseMcpSave = null;
  skillsList = [];
  skillsStatus = 200;
  skillImportStatus = 0;
  skillImportError = { error: "skill import refused" };
  skillDeleteStatus = 0;
  skillDeleteError = { error: "skill delete refused" };
  skillUpdateStatus = 0;
  skillUpdateError = { error: "skill update refused" };
  deferNextSkillsGet = false;
  releaseSkillsGet = null;
  deferNextSkillImport = false;
  releaseSkillImport = null;
  toolhostState = managedToolhost("stopped");
  toolhostGetStatus = 200;
  toolhostPostStatus = 0;
  toolhostPostError = { error: "toolhost action refused" };
  toolhostSoftFailure = null;
  toolhostNextStatus = null;
  deferNextToolhostGet = false;
  releaseToolhostGet = null;
  deferNextToolhostPost = false;
  releaseToolhostPost = null;
  failRegistryNetwork = null;
  secretsList = [];
  secretSeq = 0;
  secretsStatus = 200;
  secretCreateStatus = 0;
  secretCreateError = { error: "secret create refused" };
  secretDeleteStatus = 0;
  secretDeleteError = { error: "secret delete refused" };
  deferNextSecretsGet = false;
  releaseSecretsGet = null;
  deferNextSecretCreate = false;
  releaseSecretCreate = null;
  for (const key of Object.keys(sessionProviderOverrides)) {
    delete sessionProviderOverrides[key];
  }
  sessionProviderStatus = 200;
  sessionProviderPutStatus = 0;
  sessionProviderPutError = { error: "session provider refused" };
  deferNextSessionProviderGet = false;
  releaseSessionProviderGet = null;
  deferNextSessionProviderPut = false;
  releaseSessionProviderPut = null;
  retentionReport = retentionFixtureReport();
  retentionGetStatus = 200;
  retentionPruneStatus = 0;
  retentionPruneError = { error: "prune refused" };
  retentionNextPruneResult = null;
  deferNextRetentionGet = false;
  releaseRetentionGet = null;
  deferNextRetentionPrune = false;
  releaseRetentionPrune = null;
  pinSeq = 0;
  sourcesBySession = defaultSources();
  workspaceBySession = defaultWorkspace();
  diffBySession = defaultDiff();
  artifactsBySession = defaultArtifacts();
  downloads.length = 0;
  objectUrls.length = 0;
  revokedUrls.length = 0;
  toolsList = freshToolsList();
  toolsStatus = 200;
  deferNextToolsGet = false;
  releaseToolsGet = null;
  retainAfterDelete.clear();
  missingSessions.clear();
  failPolls = false;
  deferListAfterDelete = false;
  deferNextListGet = false;
  releaseListGet = null;
  deferNextDetail = false;
  releaseDetail = null;
  const disconnect = q2("#disconnect");
  if (disconnect) {
    click2(disconnect);
  }
  await wait();
  await connect2();
  // A test may have left the New form open (a failed create or a removed chip); close it so
  // the next one starts from the New button, and drop any staged chip it still held.
  const cancelNew = q2("#cancel-new");
  if (cancelNew) {
    click2(cancelNew);
    await wait(60);
  }
};

// 17. Until the selected session's detail has loaded, none of the three actions can be
//     clicked; once a local session's capabilities arrive, Send/Stop command/Stop session are
//     enabled, and a send to a running session says "queued for the agent's next turn".
await reset2([probeBase(), benchBase()]);
deferNextDetail = true;
click2(row2("probe"));
await wait();
assert(q2("#send")?.disabled === true, "actions: Send is disabled until the detail loads");
assert(q2("#stop")?.disabled === true, "actions: Stop command is disabled until the detail loads");
assert(
  q2("#delete-session")?.disabled === true,
  "actions: Stop session is disabled until the detail loads",
);
assert(typeof releaseDetail === "function", "actions: the detail request was pending for the test");
releaseDetail();
await wait(120);
assert(q2("#send")?.disabled === false, "local actions: Send is enabled for a local session");
assert(q2("#stop")?.disabled === false, "local actions: Stop command is enabled when running");
assert(
  q2("#delete-session")?.disabled === false,
  "local actions: Stop session is enabled for a console-launched session",
);
assert(q2("#stop")?.textContent === "Stop command", "labels: composer Stop is Stop command", q2("#stop")?.textContent);
assert(
  q2("#delete-session")?.textContent === "Stop session",
  "labels: detail button is Stop session",
  q2("#delete-session")?.textContent,
);
type2(q2("#say-input"), "status?");
click2(q2("#send"));
await wait();
assert(
  q2("#notice")?.textContent === "queued for the agent's next turn",
  "send: a running session's success notice has no not-running suffix",
  q2("#notice")?.textContent,
);

// 18. A Kubernetes session without the shared human channel / soft stop: Send and Stop
//     command are disabled with the exact explanations, while Stop session still works.
await reset2(
  [
    {
      session: "kube",
      status: "running",
      turns: 1,
      cost_usd: 0.1,
      task: "run in pod",
    },
    probeBase(),
  ],
  {
    kube: {
      backend: "k8s",
      capabilities: { send_message: false, stop_command: false, stop_session: true },
      running: true,
      status: "running",
    },
  },
);
click2(row2("kube"));
await wait(120);
assert(q2("#send")?.disabled === true, "k8s: Send is disabled when send_message is false");
assert(
  q2("#stop")?.disabled === true,
  "k8s: Stop command is disabled when stop_command is false",
);
assert(
  q2("#delete-session")?.disabled === false,
  "k8s: Stop session stays enabled when stop_session is true",
);
const kubeText = doc2.body.textContent;
assert(
  kubeText.includes(
    "No shared human channel for this Kubernetes session; configure LIMES_LAUNCHER_HUMAN_PVC to send messages.",
  ),
  "k8s: the missing human channel is explained near the composer",
);
assert(
  kubeText.includes(
    "Soft stop is unavailable for Kubernetes Pods; use Stop session to remove the Pod.",
  ),
  "k8s: soft stop unavailability is explained near the composer",
);
assert(
  (q2("#send")?.getAttribute("title") ?? "").includes("No shared human channel"),
  "k8s: the Send button title carries the explanation",
  q2("#send")?.getAttribute("title"),
);
assert(
  (q2("#stop")?.getAttribute("title") ?? "").includes("Soft stop is unavailable"),
  "k8s: the Stop command button title carries the explanation",
  q2("#stop")?.getAttribute("title"),
);
const k8sActionMark = calls.length;
click2(q2("#send"));
click2(q2("#stop"));
await wait();
assert(
  !calls.slice(k8sActionMark).some((call) => call.method === "POST"),
  "k8s: clicking the disabled actions sends no doomed requests",
);
click2(q2("#delete-session"));
await wait();
assert(
  q2("#delete-session")?.textContent === "Confirm stop session?",
  "k8s: Stop session still asks for confirmation",
  q2("#delete-session")?.textContent,
);
const k8sDeleteMark = calls.length;
click2(q2("#delete-session"));
await wait(150);
assert(
  calls.slice(k8sDeleteMark).filter((call) => call.method === "DELETE" && call.url === "/api/sessions/kube").length === 1,
  "k8s: confirming Stop session sends one DELETE",
);
assert(q2("#notice")?.textContent === "stopped kube", "k8s: Stop session success reports stopped <id>", q2("#notice")?.textContent);
assert(q2("#notice")?.classList.contains("ok"), "k8s: the stopped notice is a success");
assert(row2("kube") === undefined, "k8s: the removed row disappears after the silent refresh");
assert(q2(".pane h2") === null, "k8s: clearing the row also clears the ghost detail");

// 19. A session not started by this console has stop_session=false: Stop session is disabled
//     and explained, and clicking it sends no DELETE.
await reset2(
  [
    {
      session: "cli",
      status: "running",
      turns: 1,
      cost_usd: 0,
      task: "from the terminal",
    },
    probeBase(),
    benchBase(),
  ],
  {
    cli: {
      backend: null,
      capabilities: { send_message: true, stop_command: true, stop_session: false },
      running: true,
      status: "running",
    },
  },
);
click2(row2("cli"));
await wait(120);
assert(q2("#send")?.disabled === false, "cli: Send is enabled when the capability allows it");
assert(
  q2("#stop")?.disabled === false,
  "cli: Stop command is enabled for a running local session",
);
assert(
  q2("#delete-session")?.disabled === true,
  "cli: Stop session is disabled when stop_session is false",
);
assert(
  q2("#delete-session")?.textContent === "Stop session",
  "cli: the disabled Stop session button keeps its label",
  q2("#delete-session")?.textContent,
);
assert(
  q2("#stop-session-hint")?.textContent === "This session was not started by this console.",
  "cli: Stop session explains that the console did not start it",
  q2("#stop-session-hint")?.textContent,
);
assert(
  q2("#delete-session")?.getAttribute("title") ===
    "This session was not started by this console.",
  "cli: the disabled Stop session button carries the explanation as a title",
  q2("#delete-session")?.getAttribute("title"),
);
const cliDeletesBefore = calls.filter((call) => call.method === "DELETE").length;
click2(q2("#delete-session"));
await wait();
assert(
  calls.filter((call) => call.method === "DELETE").length === cliDeletesBefore,
  "cli: clicking disabled Stop session sends no DELETE",
);
assert(
  q2("#delete-session")?.textContent === "Stop session",
  "cli: the disabled button does not arm a confirmation",
  q2("#delete-session")?.textContent,
);

// 20. DELETE 200 on a session the fake list retains: the page must not remove the row
//     locally; after the silent list+detail refresh it stays selected with status stopped.
await reset2([probeBase(), benchBase()]);
click2(row2("probe"));
await wait(120);
retainAfterDelete.add("probe");
deferListAfterDelete = true;
click2(q2("#delete-session"));
await wait();
assert(
  q2("#delete-session")?.textContent === "Confirm stop session?",
  "retained stop: the first click asks for confirmation",
  q2("#delete-session")?.textContent,
);
click2(q2("#delete-session"));
await wait(100);
assert(
  q2("#notice")?.textContent === "stopped probe" && q2("#notice")?.classList.contains("ok"),
  "retained stop: DELETE 200 reports stopped <id> as success",
  q2("#notice")?.textContent,
);
assert(row2("probe") !== undefined, "retained stop: the row is not locally removed on DELETE 200");
assert(
  row2("probe")?.classList.contains("selected"),
  "retained stop: the row stays selected before the refresh lands",
);
assert(
  typeof releaseListGet === "function",
  "retained stop: the silent list refresh was pending for the test",
);
releaseListGet();
await wait(150);
const stoppedRow = row2("probe");
assert(stoppedRow !== undefined, "retained stop: the retained record row stays after refresh");
assert(stoppedRow?.classList.contains("selected"), "retained stop: the retained session stays selected");
assert(
  stoppedRow?.querySelector(".status")?.textContent === "stopped",
  "status: the retained row shows the API's derived stopped status",
  stoppedRow?.querySelector(".status")?.textContent,
);
assert(
  stoppedRow?.querySelector(".status")?.classList.contains("status-stopped"),
  "status: stopped uses its own badge class",
  stoppedRow?.querySelector(".status")?.className,
);
assert(
  q2(".pane .meta")?.textContent.includes("stopped"),
  "retained stop: the detail shows the refreshed derived status",
  q2(".pane .meta")?.textContent,
);
assert(
  q2("#notice")?.textContent === "stopped probe" && q2("#notice")?.classList.contains("ok"),
  "retained stop: the silent refresh keeps the success notice",
  q2("#notice")?.textContent,
);
{
  const css = dom2.window.document.querySelector("style#luna-css")?.textContent ?? "";
  const atoms = (stoppedRow?.querySelector(".status")?.getAttribute("class") ?? "").split(/\s+/).filter((t) => t.startsWith("_"));
  const hasWarn = atoms.some((t) => css.includes("." + t + "{color:var(--warn)}"));
  const hasBorder = atoms.some((t) => css.includes("." + t + "{border-color:var(--border-strong)}"));
  assert(hasWarn && hasBorder, "styles: the stopped badge carries its warn colour and border atoms from #luna-css", "atoms=" + atoms.join(","));
}

// 21. A failed background poll raises a non-blocking connection banner while keeping the
//     current data and the action notice on screen; the next successful poll clears it.
await reset2([probeBase(), benchBase()]);
click2(row2("probe"));
await wait(120);
type2(q2("#say-input"), "during outage");
click2(q2("#send"));
await wait();
const noticeBeforeOutage = q2("#notice")?.textContent;
assert(
  noticeBeforeOutage === "queued for the agent's next turn",
  "outage setup: probe send succeeded before the simulated outage",
  noticeBeforeOutage,
);
failPolls = true;
await wait(1900);
const bannerDown = q2("#connection-banner")?.textContent ?? "";
assert(
  bannerDown.includes("console unreachable") && bannerDown.includes("retrying"),
  "connection: a failed background poll shows the retrying banner",
  bannerDown,
);
assert(
  q2(".pane h2")?.textContent === "tidy the build",
  "connection: the current detail stays visible during the outage",
  q2(".pane h2")?.textContent,
);
assert(
  q2(".pane .meta")?.textContent.includes("running"),
  "connection: current facts stay visible during the outage",
  q2(".pane .meta")?.textContent,
);
assert(
  q2("#notice")?.textContent === noticeBeforeOutage,
  "connection: the banner is separate from the action notice",
  q2("#notice")?.textContent,
);
failPolls = false;
await wait(1900);
assert(
  (q2("#connection-banner")?.textContent ?? "") === "",
  "connection: the next successful poll clears the banner",
  q2("#connection-banner")?.textContent,
);

// 22. A 404 on the selected session's detail/events clears the selection, detail and polling
//     and says so, instead of keeping a ghost detail.
missingSessions.add("probe");
await wait(1900);
assert(
  !qa2("#sessions li.session").some((row) => row.classList.contains("selected")),
  "404 selected: the row is no longer selected",
);
assert(q2(".pane h2") === null, "404 selected: the ghost detail is cleared");
assert(
  q2(".pane .hint")?.textContent === "Select a session on the left.",
  "404 selected: the pane asks for another selection",
  q2(".pane .hint")?.textContent,
);
assert(
  (q2("#notice")?.textContent ?? "").includes("no longer available"),
  "404 selected: a notice explains the disappearance",
  q2("#notice")?.textContent,
);
assert(
  (q2("#connection-banner")?.textContent ?? "") === "",
  "404 selected: a reachable 404 does not raise the unreachable banner",
  q2("#connection-banner")?.textContent,
);
const pollsAt404 = calls.filter((call) =>
  String(call.url).startsWith("/api/sessions/probe/events?since="),
).length;
await wait(1700);
assert(
  calls.filter((call) => String(call.url).startsWith("/api/sessions/probe/events?since=")).length ===
    pollsAt404,
  "404 selected: polling for the vanished session stopped",
);
missingSessions.clear();

// 23. New session model field: the input is present and named, and a non-empty model is sent
//     with the task (the blank path is asserted exact in section 7 and the white-box tests).
await reset2([probeBase(), benchBase()]);
click2(q2("#new-session"));
await wait();
assert(q2("#new-model") !== null, "new model: the optional model input is shown");
assert(
  q2("#new-model")?.getAttribute("placeholder") === "Model (blank = deployment default)",
  "new model: the placeholder explains the blank default",
  q2("#new-model")?.getAttribute("placeholder"),
);
assert(
  (q2("#new-model")?.getAttribute("aria-label") ?? "") !== "",
  "a11y: the model input has a name",
  q2("#new-model")?.getAttribute("aria-label"),
);
type2(q2("#new-task"), "with a model");
type2(q2("#new-model"), "limes-7b");
const modelMark = calls.length;
click2(q2("#create-session"));
await wait(150);
const modelPosts = calls
  .slice(modelMark)
  .filter((call) => call.method === "POST" && call.url === "/api/sessions");
assert(modelPosts.length === 1, "new model: one POST /api/sessions", "calls=" + modelPosts.length);
let modelBody = null;
try {
  modelBody = JSON.parse(modelPosts[0]?.init?.body);
} catch {
  // asserted below
}
assert(
  modelBody?.task === "with a model" && modelBody?.model === "limes-7b",
  "new model: the body carries task and model",
  JSON.stringify(modelBody),
);
assert(
  Object.keys(modelBody || {}).sort().join(",") === "model,task",
  "new model: the non-empty model adds only the model key",
  JSON.stringify(modelBody),
);

// ---------------------------------------------------------------------------------------
// Tool artifacts panel (`GET /api/tools`): lazy load, the DOM contract, the empty/500/404/401
// states, and closing the view by selecting a session. The live page is `dom2` (connected,
// tools view closed); the fake's mutable `toolsList`/`toolsStatus`/`toolsError` and
// `unauthorized` drive the states, and the fixture/token/connection are restored before the
// final selection check.
// ---------------------------------------------------------------------------------------
const toolsGets = () =>
  calls.filter((call) => call.url === "/api/tools" && call.method === "GET");
const toolCards = () => qa2("#tools [data-tool]");
const hello = originalToolsList[0];
const chat = originalToolsList[1];
const draft = originalToolsList[2];
const shortDigest = (digest) => digest.slice(0, 12) + "…";

assert(q2("#tools-toggle") !== null, "tools: the sidebar has a Tools toggle");
assert(
  q2("#tools-toggle")?.classList.contains("tools-toggle"),
  "tools: the toggle carries the tools-toggle class",
  q2("#tools-toggle")?.className,
);
assert(
  q2("#tools-toggle")?.textContent === "Tools",
  "tools: the toggle is labelled Tools before the first load",
  q2("#tools-toggle")?.textContent,
);
assert(
  q2("#tools-toggle")?.getAttribute("aria-pressed") !== "true",
  "tools: the toggle is not pressed while the panel is closed",
  q2("#tools-toggle")?.getAttribute("aria-pressed"),
);
assert(
  q2("#sessions #tools-toggle") === null &&
    q2("#session-list")?.contains(q2("#tools-toggle")) === true &&
    ((q2("#sessions")?.compareDocumentPosition(q2("#tools-toggle")) ?? 0) &
      dom2.window.Node.DOCUMENT_POSITION_FOLLOWING) !==
      0 &&
    ((q2("#tools-toggle")?.compareDocumentPosition(q2("#disconnect")) ?? 0) &
      dom2.window.Node.DOCUMENT_POSITION_FOLLOWING) !==
      0,
  "tools: the toggle sits after the #sessions list and before #disconnect",
);
assert(q2("#tools-view") === null, "tools: the view is closed before the toggle is clicked");
// Work on a known session so closing the panel has a deterministic detail pane to return to.
click2(row2("bench"));
await wait(120);
assert(
  toolsGets().length === 0,
  "tools: connect and selecting a session do not fetch /api/tools (the load is lazy on first open)",
  "calls=" + toolsGets().length,
);

// 1. Open the panel: one authenticated GET /api/tools, the view with three cards, Tools (3).
const toolsOpenMark = calls.length;
click2(q2("#tools-toggle"));
await wait(120);
const firstToolsGets = calls.slice(toolsOpenMark).filter((call) => call.url === "/api/tools");
assert(
  firstToolsGets.length === 1 && firstToolsGets[0]?.method === "GET",
  "tools: opening the panel sends exactly one GET /api/tools",
  "calls=" + firstToolsGets.length,
);
assert(
  firstToolsGets[0]?.init?.headers?.Authorization === "Bearer devtoken",
  "tools: the /api/tools request carries the bearer token",
  JSON.stringify(firstToolsGets[0]?.init?.headers ?? null),
);
assert(q2("#tools-view") !== null, "tools: clicking the toggle opens #tools-view");
assert(
  q2(".detail-host #tools-view") !== null && q2("#session-list #tools-view") === null,
  "tools: the view lives in the right pane, not the sidebar",
);
assert(
  q2("#tools-view")?.classList.contains("tools-view"),
  "tools: the view carries the tools-view class",
  q2("#tools-view")?.className,
);
assert(
  q2("#tools-view .tools-head h2")?.textContent === "Tool artifacts",
  "tools: the view is headed Tool artifacts",
  q2("#tools-view .tools-head h2")?.textContent,
);
assert(
  q2("#tools-count")?.textContent === "3",
  "tools: #tools-count shows the artifact count",
  q2("#tools-count")?.textContent,
);
assert(
  q2("#tools-refresh") !== null && q2("#tools-refresh")?.disabled === false,
  "tools: the view has an enabled Refresh button",
);
assert(
  q2("#tools-toggle")?.textContent === "Tools (3)",
  "tools: the toggle label becomes Tools (3) once loaded",
  q2("#tools-toggle")?.textContent,
);
assert(
  q2("#tools-toggle")?.getAttribute("aria-pressed") === "true",
  "tools: the toggle is pressed while the tools view is open",
  q2("#tools-toggle")?.getAttribute("aria-pressed"),
);
assert(
  q2(".pane h2") === null && q2("#say-input") === null,
  "tools: the session detail and composer are replaced by the tools view",
);
assert(
  qa2("#sessions li.session").length >= 2,
  "tools: the session list stays visible while the tools view is open",
  "rows=" + qa2("#sessions li.session").length,
);

// 2. One card per artifact, in registry order, with the name and v-prefixed version.
const cards = toolCards();
assert(
  cards.length === 3 && cards.every((card) => card.tagName === "LI" && card.classList.contains("tool")),
  "tools: three li.tool cards are rendered",
  "cards=" + cards.length,
);
assert(
  cards.map((card) => card.getAttribute("data-tool")).join(",") === "hello_tool,chat_tool,draft_tool",
  "tools: [data-tool] names each artifact and cards keep registry order",
  cards.map((card) => card.getAttribute("data-tool")).join(","),
);
assert(
  cards.map((card) => card.querySelector(".tool-name")?.textContent).join(",") ===
    "hello_tool,chat_tool,draft_tool",
  "tools: each card shows the artifact name",
  cards.map((card) => card.querySelector(".tool-name")?.textContent).join(","),
);
assert(
  cards.map((card) => card.querySelector(".tool-version")?.textContent).join(",") ===
    "v0.1.0,v0.2.0,v0.3.0",
  "tools: each version is shown with a v prefix",
  cards.map((card) => card.querySelector(".tool-version")?.textContent).join(","),
);

// 3. Visibility text and class suffix.
assert(
  cards.map((card) => card.querySelector(".tool-visibility")?.textContent).join(",") ===
    "shared,session,session",
  "tools: the visibility text is shared or session, per artifact",
  cards.map((card) => card.querySelector(".tool-visibility")?.textContent).join(","),
);
assert(
  cards[0]?.querySelector(".tool-visibility")?.classList.contains("tool-visibility-shared") &&
    cards[1]?.querySelector(".tool-visibility")?.classList.contains("tool-visibility-session") &&
    cards[2]?.querySelector(".tool-visibility")?.classList.contains("tool-visibility-session"),
  "tools: the visibility class suffix names the visibility",
  cards.map((card) => card.querySelector(".tool-visibility")?.className).join(" | "),
);

// 4. Digests: full digest in title, first 12 characters + ellipsis in the text.
const digestRows = [hello, chat, draft].map((tool, index) => {
  const spans = [...(cards[index]?.querySelectorAll(".tool-digest") ?? [])];
  return {
    ok:
      spans.length === 2 &&
      spans[0]?.getAttribute("title") === tool.wasmSha256 &&
      spans[0]?.textContent === "wasm " + shortDigest(tool.wasmSha256) &&
      spans[1]?.getAttribute("title") === tool.sourceSha256 &&
      spans[1]?.textContent === "source " + shortDigest(tool.sourceSha256),
    seen: spans.map((span) => [span.getAttribute("title"), span.textContent]),
  };
});
assert(
  digestRows.every((row) => row.ok),
  "tools: each card shows wasm/source digests as first 12 chars + … with the full digest in title",
  JSON.stringify(digestRows),
);

// 5. Permissions are the compact JSON of the artifact's permissions object, as text.
assert(
  cards[0]?.querySelector(".tool-permissions")?.textContent ===
    "requested permissions: " + JSON.stringify(hello.permissions),
  "tools: requested permissions show the full compact JSON of hello_tool",
  cards[0]?.querySelector(".tool-permissions")?.textContent,
);
assert(
  cards[1]?.querySelector(".tool-permissions")?.textContent === "requested permissions: {}" &&
    cards[2]?.querySelector(".tool-permissions")?.textContent === "requested permissions: {}",
  "tools: empty permissions render as {}",
  cards[1]?.querySelector(".tool-permissions")?.textContent,
);

// 6. The three allowlist shapes: a list, null (every session), [] (nobody).
assert(
  cards[0]?.querySelector(".tool-allowlist")?.textContent === "allowed sessions: session-a",
  "tools: an allowedSessions list is joined for display",
  cards[0]?.querySelector(".tool-allowlist")?.textContent,
);
assert(
  cards[1]?.querySelector(".tool-allowlist")?.textContent === "allowed sessions: every session",
  "tools: allowedSessions null reads as every session",
  cards[1]?.querySelector(".tool-allowlist")?.textContent,
);
assert(
  cards[2]?.querySelector(".tool-allowlist")?.textContent === "allowed sessions: none",
  "tools: allowedSessions [] reads as none",
  cards[2]?.querySelector(".tool-allowlist")?.textContent,
);

// 7. Server, description (omitted when empty), and the input-schema <details>/<pre>.
assert(
  cards.map((card) => card.querySelector(".tool-server")?.textContent).join(" | ") ===
    "via MCP server limes_tools | via MCP server chat_srv | via MCP server draft_srv",
  "tools: each card names the owning MCP server",
  cards.map((card) => card.querySelector(".tool-server")?.textContent).join(" | "),
);
assert(
  cards[0]?.querySelector(".tool-description")?.textContent === hello.description &&
    cards[1]?.querySelector(".tool-description") === null &&
    cards[2]?.querySelector(".tool-description")?.textContent === draft.description,
  "tools: descriptions are shown, and an empty description omits the paragraph",
  cards.map((card) => card.querySelector(".tool-description")?.textContent ?? "<omitted>").join(" | "),
);
assert(
  cards.every(
    (card) =>
      card.querySelector("details.tool-schema") !== null &&
      card.querySelector("details.tool-schema summary")?.textContent === "input schema",
  ),
  "tools: each card has a <details class=tool-schema> with an input schema summary",
);
assert(
  cards[0]?.querySelector(".tool-schema-json")?.textContent === JSON.stringify(hello.inputSchema) &&
    cards[1]?.querySelector(".tool-schema-json")?.textContent === "{}" &&
    cards[2]?.querySelector(".tool-schema-json")?.textContent === "{}",
  "tools: the schema <pre> holds the compact JSON of inputSchema",
  cards.map((card) => card.querySelector(".tool-schema-json")?.textContent).join(" | "),
);

// 8. The panel renders only API fields: no URL, token, Authorization or secret-like text.
{
  const viewText = q2("#tools-view")?.textContent ?? "";
  const viewHtml = q2("#tools-view")?.innerHTML ?? "";
  assert(
    !/https?:\/\//.test(viewText) && !/https?:\/\//.test(viewHtml),
    "tools: the rendered view contains no http:// or https:// URL",
  );
  assert(
    !viewText.includes("Authorization") &&
      !/auth_header/i.test(viewText) &&
      !/credential/i.test(viewText) &&
      !viewText.includes("Bearer ") &&
      !viewText.includes("devtoken"),
    "tools: the rendered view carries no Authorization, auth_header, credential or token text",
    viewText.slice(0, 400),
  );
}

// 9. Closing and reopening does not refetch: a loaded panel keeps its list.
const closeMark = calls.length;
click2(q2("#tools-toggle"));
await wait(120);
assert(q2("#tools-view") === null, "tools: clicking the toggle again closes the view");
assert(
  q2(".pane h2")?.textContent === "benchmark it" && q2("#say-input") !== null,
  "tools: closing returns to the previously selected session's detail pane",
  q2(".pane h2")?.textContent,
);
assert(
  q2("#tools-toggle")?.textContent === "Tools (3)",
  "tools: closing keeps the loaded label",
  q2("#tools-toggle")?.textContent,
);
assert(
  q2("#tools-toggle")?.getAttribute("aria-pressed") !== "true",
  "tools: the toggle is no longer pressed after closing",
  q2("#tools-toggle")?.getAttribute("aria-pressed"),
);
click2(q2("#tools-toggle"));
await wait(120);
assert(
  q2("#tools-view") !== null && toolCards().length === 3,
  "tools: reopening the loaded view shows the three cards again",
);
assert(
  calls.slice(closeMark).filter((call) => call.url === "/api/tools").length === 0 &&
    toolsGets().length === 1,
  "tools: reopening does not refetch when already loaded",
  "calls=" + toolsGets().length,
);

// 10. Refresh always refetches; an empty registry shows the empty state and Tools (0).
toolsList = [];
const refreshMark = calls.length;
click2(q2("#tools-refresh"));
await wait(120);
const refreshGets = calls.slice(refreshMark).filter((call) => call.url === "/api/tools");
assert(
  refreshGets.length === 1 && refreshGets[0]?.method === "GET",
  "tools: Refresh sends a second GET /api/tools",
  "calls=" + refreshGets.length,
);
assert(
  toolsGets().length === 2,
  "tools: GET /api/tools was requested twice in total (open + refresh)",
  "calls=" + toolsGets().length,
);
assert(
  q2("#tools-empty")?.textContent ===
    "No tool artifacts are registered in this console's MCP registry.",
  "tools: an empty registry shows the empty-state sentence",
  q2("#tools-empty")?.textContent,
);
assert(
  q2("#tools-count")?.textContent === "0" && toolCards().length === 0,
  "tools: the empty list shows count 0 and no cards",
  "count=" + q2("#tools-count")?.textContent + " cards=" + toolCards().length,
);
assert(
  q2("#tools-toggle")?.textContent === "Tools (0)",
  "tools: the toggle label becomes Tools (0) for an empty list",
  q2("#tools-toggle")?.textContent,
);
assert(
  q2("#tools-error") === null && q2("#tools-loading") === null,
  "tools: the empty state is shown alone (no error or loading line)",
);

// 11. A 500 shows the server's error sentence; the panel stays usable and can retry.
toolsStatus = 500;
toolsError = { error: "registry exploded" };
const errorMark = calls.length;
click2(q2("#tools-refresh"));
await wait(120);
assert(
  calls.slice(errorMark).filter((call) => call.url === "/api/tools").length === 1,
  "tools 500: Refresh retried GET /api/tools once",
);
assert(
  q2("#tools-error")?.textContent === "could not load tool artifacts (HTTP 500): registry exploded",
  "tools 500: #tools-error names HTTP 500 and the server's error verbatim",
  q2("#tools-error")?.textContent,
);
assert(
  q2("#tools-empty") === null && q2("#tools-loading") === null && toolCards().length === 0,
  "tools 500: the error line replaces the empty/list state",
);
assert(
  q2("#tools-view") !== null && q2("#tools-refresh")?.disabled === false,
  "tools 500: the panel and its Refresh button stay usable",
);

// 12. A 404 means an older console: the unsupported sentence and the plain Tools label.
toolsStatus = 404;
toolsError = { error: "no such endpoint" };
const unsupportedMark = calls.length;
click2(q2("#tools-refresh"));
await wait(120);
assert(
  calls.slice(unsupportedMark).filter((call) => call.url === "/api/tools").length === 1,
  "tools 404: Refresh retried GET /api/tools once",
);
assert(
  q2("#tools-empty")?.textContent ===
    "This console does not expose tool artifacts (GET /api/tools returned 404).",
  "tools 404: the unsupported-console sentence is shown",
  q2("#tools-empty")?.textContent,
);
assert(
  q2("#tools-error") === null && toolCards().length === 0,
  "tools 404: no error line and no cards are shown",
);
assert(
  q2("#tools-toggle")?.textContent === "Tools",
  "tools 404: the toggle label drops the count when the endpoint is unsupported",
  q2("#tools-toggle")?.textContent,
);
assert(
  q2("#tools-count")?.textContent === "0",
  "tools 404: the count is 0",
  q2("#tools-count")?.textContent,
);

// 13. A 401 on Refresh follows the same rule as every other request: back to the token form.
toolsStatus = 200;
toolsList = freshToolsList();
unauthorized = true;
const unauthorizedMark = calls.length;
click2(q2("#tools-refresh"));
await wait(120);
assert(
  calls.slice(unauthorizedMark).some((call) => call.url === "/api/tools"),
  "tools 401: Refresh issued GET /api/tools",
);
assert(q2("#token-input") !== null, "tools 401: the token form is shown again");
assert(
  q2("#auth-notice")?.textContent.includes("invalid or expired token"),
  "tools 401: the page explains the token is invalid or expired",
  q2("#auth-notice")?.textContent,
);
assert(q2(".app") === null, "tools 401: the session panes and tools view are gone");
assert(
  dom2.window.sessionStorage.getItem("limesToken") === null,
  "tools 401: the stale token was removed",
);

// 14. Reconnect and reopen the tools view, then select a session: the detail pane returns.
unauthorized = false;
await connect2();
assert(
  q2("#tools-view") === null &&
    q2("#tools-toggle")?.textContent === "Tools" &&
    q2("#tools-toggle")?.getAttribute("aria-pressed") !== "true",
  "tools: reconnecting resets the panel to closed and unloaded",
  q2("#tools-toggle")?.textContent,
);
const reopenMark = calls.length;
click2(q2("#tools-toggle"));
await wait(120);
assert(
  calls.slice(reopenMark).filter((call) => call.url === "/api/tools").length === 1 &&
    toolCards().length === 3,
  "tools: reopening after reconnecting refetches the artifact list",
);
const selectMark = calls.length;
click2(row2("probe"));
await wait(120);
assert(q2("#tools-view") === null, "select: selecting a session closes the tools view");
assert(
  row2("probe")?.classList.contains("selected") && q2(".pane h2")?.textContent === "tidy the build",
  "select: the selected session's detail pane replaces the tools view",
  q2(".pane h2")?.textContent,
);
assert(
  q2("#say-input") !== null &&
    q2("#tools-toggle")?.getAttribute("aria-pressed") !== "true" &&
    q2("#tools-toggle")?.textContent === "Tools (3)",
  "select: the composer is back and the toggle is unpressed with its cache kept",
  q2("#tools-toggle")?.textContent,
);
assert(
  calls.slice(selectMark).filter((call) => call.url === "/api/tools").length === 0,
  "select: selecting a session does not refetch /api/tools",
);

// ---------------------------------------------------------------------------------------
// Session file I/O (ADR 0031, P0): `/api/host` gating, the New form's Attach files / Run
// commands controls and two-step upload, and the Files view (Sources | Workspace | Outputs |
// Diff) with previews, downloads and Keep as output. The fake's file fixtures and the
// `reset2` options (`hostFiles`, `hostStatus`) drive the capability states; `uploads`,
// `uploadFailNames`, `putFailNames`, `createStatus` drive the upload and create failures.
// ---------------------------------------------------------------------------------------
const filedBase = () => ({
  session: "filed",
  status: "done",
  turns: 2,
  cost_usd: 0.01,
  task: "write a report",
});
const fileOf = (name, text) =>
  new dom2.window.File([text], name, { type: "text/plain" });
const fileCalls = () =>
  calls.filter((call) =>
    /^\/api\/(uploads|sessions\/[^/]+\/(sources|workspace|diff|artifacts))/.test(
      String(call.url),
    ),
  );
const fileCallsFrom = (mark) => calls.slice(mark).filter((call) =>
  /^\/api\/(uploads|sessions\/[^/]+\/(sources|workspace|diff|artifacts))/.test(
    String(call.url),
  ),
);
const pickFiles = (files) => {
  const input = q2("#new-files");
  Object.defineProperty(input, "files", { value: files, configurable: true });
  input.dispatchEvent(new dom2.window.Event("change", { bubbles: true }));
};
const setCheckbox = (element, checked) => {
  element.checked = checked;
  element.dispatchEvent(new dom2.window.Event("change", { bubbles: true }));
};
const chipNames = () =>
  qa2("#new-files-list .staged-file").map((li) => li.getAttribute("data-file"));
const chipStates = () =>
  qa2("#new-files-list .staged-file").map((li) => li.getAttribute("data-state"));
const activeTab = () => qa2(".files-tab.active").map((tab) => tab.id);
const uploadPosts = (mark = 0) =>
  calls.slice(mark).filter((call) => call.url === "/api/uploads" && call.method === "POST");
const uploadPuts = (mark = 0) =>
  calls.slice(mark).filter(
    (call) =>
      call.method === "PUT" && /^\/api\/uploads\/[^/]+\/content$/.test(String(call.url)),
  );
const sessionPosts = (mark = 0) =>
  calls.slice(mark).filter((call) => call.url === "/api/sessions" && call.method === "POST");

// 1. `/api/host` files:false (and a failing host probe) disables every file control and no
//    file endpoint is called. The New form still has the Run commands checkbox, and the
//    explanation is shown in both places.
await reset2([probeBase(), benchBase(), filedBase()], {}, { hostFiles: false });
click2(row2("probe"));
await wait(120);
assert(q2("#files-toggle") !== null, "files gating: the detail still has a Files button (disabled)");
assert(q2("#files-toggle")?.disabled === true, "files gating: Files is disabled when /api/host says files:false");
assert(
  q2("#files-toggle")?.getAttribute("title") === UNAVAILABLE_FILES,
  "files gating: the disabled Files button carries the explanation as its title",
  q2("#files-toggle")?.getAttribute("title"),
);
assert(
  q2("#files-unavailable")?.textContent === UNAVAILABLE_FILES,
  "files gating: the detail pane explains why files are unavailable",
  q2("#files-unavailable")?.textContent,
);
const noFilesMark = calls.length;
click2(q2("#files-toggle"));
await wait(80);
assert(q2("#files-view") === null, "files gating: clicking the disabled Files button opens nothing");
click2(q2("#new-session"));
await wait(100);
assert(q2("#new-files") === null, "files gating: the attach input is hidden when files are unavailable");
assert(
  q2("#new-files-unavailable")?.textContent === UNAVAILABLE_FILES,
  "files gating: the New form shows the same one-line explanation",
  q2("#new-files-unavailable")?.textContent,
);
assert(
  q2("#new-allow-shell") !== null && q2("#new-allow-shell")?.disabled === false,
  "files gating: Run commands still exists without file sources (shell tasks work)",
);
assert(q2("#new-allow-shell")?.checked === false, "files gating: Run commands is off by default");
assert(fileCallsFrom(noFilesMark).length === 0, "files gating: no file endpoint is called while files are off", JSON.stringify(fileCallsFrom(noFilesMark).map((call) => call.url)));
click2(q2("#cancel-new"));
await wait(60);

// A host probe that is not 200 (an older console without /api/host, or a 500) is also off.
await reset2([probeBase(), benchBase(), filedBase()], {}, { hostStatus: 500 });
click2(row2("probe"));
await wait(120);
assert(
  q2("#files-toggle")?.disabled === true && q2("#files-unavailable")?.textContent === UNAVAILABLE_FILES,
  "files gating: a failed /api/host leaves file features off",
);

// 2. files:true shows the attach control and enables Files.
await reset2([probeBase(), benchBase(), filedBase()]);
click2(row2("probe"));
await wait(120);
assert(
  q2("#files-toggle")?.disabled === false && q2("#files-unavailable") === null,
  "files gating: Files is enabled when /api/host reports files:true",
);
assert(q2("#files-toggle")?.textContent === "Files", "files gating: the control is labelled Files");
click2(q2("#new-session"));
await wait(100);
assert(q2("#new-files") !== null && q2("#new-files-unavailable") === null, "attach: the file input is shown when files are available");
assert(q2("#new-files")?.getAttribute("multiple") !== null, "attach: the input allows multiple files");
assert(q2("#attach-files")?.textContent === "Attach files", "attach: the picker has an Attach files label");
click2(q2("#cancel-new"));
await wait(60);

// 3. Attach/remove chips: attaching files never ticks or locks Run commands. While files are
//    attached and the box is unticked, the hint asks for an explicit tick and Create is
//    disabled; ticking it enables Create; removing the last file resets it to off. Selecting
//    files uploads nothing yet; the two-step upload starts on Create.
await reset2([probeBase(), benchBase(), filedBase()]);
click2(q2("#new-session"));
await wait(100);
assert(
  q2("#new-allow-shell")?.checked === false && q2("#new-allow-shell")?.disabled === false,
  "attach: Run commands starts off and enabled",
);
assert(
  (q2("#new-shell-hint")?.textContent ?? "").includes("Off by default"),
  "attach: the unchecked shell toggle explains the tool-first default",
  q2("#new-shell-hint")?.textContent,
);
pickFiles([fileOf("notes.md", fileTexts["notes.md"]), fileOf("docs/spec.txt", fileTexts["docs/spec.txt"])]);
await wait(100);
assert(chipNames().join(",") === "notes.md,docs/spec.txt", "attach: picked files become staged chips in order", chipNames().join(","));
assert(chipStates().join(",") === "ready,ready", "attach: fresh chips are ready to upload", chipStates().join(","));
assert(q2("#staged-file-0")?.textContent.includes("42 B"), "attach: chips show the file size", q2("#staged-file-0")?.textContent);
assert(q2("#staged-file-1")?.textContent.includes("28 B"), "attach: chips show the size of the second file", q2("#staged-file-1")?.textContent);
assert(
  q2("#new-allow-shell")?.checked === false && q2("#new-allow-shell")?.disabled === false,
  "attach: attaching files leaves Run commands unchecked and enabled (explicit consent)",
);
assert(
  (q2("#new-shell-hint")?.textContent ?? "").includes("Files are read through shell commands") &&
    (q2("#new-shell-hint")?.textContent ?? "").includes("tick Run commands to continue"),
  "attach: the hint explains that files need shell and asks for a tick",
  q2("#new-shell-hint")?.textContent,
);
assert(
  q2("#create-session")?.disabled === true,
  "attach: Create is disabled while files are attached and Run commands is unticked",
);
assert(
  (q2("#create-session")?.getAttribute("title") ?? "").includes("tick Run commands to continue"),
  "attach: the disabled Create button's title gives the reason",
  q2("#create-session")?.getAttribute("title"),
);
assert(uploadPosts().length === 0 && uploadPuts().length === 0, "attach: picking files does not upload before Create");
setCheckbox(q2("#new-allow-shell"), true);
await wait(80);
assert(
  q2("#new-allow-shell")?.checked === true && q2("#new-allow-shell")?.disabled === false,
  "attach: the person can tick Run commands while files are attached",
);
assert(
  q2("#create-session")?.disabled === false,
  "attach: ticking Run commands enables Create for the attached files",
);
assert(
  (q2("#new-shell-hint")?.textContent ?? "").includes("Run commands is on"),
  "attach: the ticked state says shell is on for these files",
  q2("#new-shell-hint")?.textContent,
);
click2(q2("#staged-remove-1"));
await wait(80);
assert(chipNames().join(",") === "notes.md", "attach: Remove drops the chosen chip", chipNames().join(","));
assert(q2("#new-allow-shell")?.checked === true, "attach: removing one of two files keeps the person's tick");
assert(
  q2("#create-session")?.disabled === false,
  "attach: one file with the tick still allows Create",
);
pickFiles([fileOf("docs/spec.txt", fileTexts["docs/spec.txt"])]);
await wait(80);
assert(chipNames().join(",") === "notes.md,docs/spec.txt", "attach: another pick appends to the staged chips");
click2(q2("#staged-remove-1"));
await wait(60);
click2(q2("#staged-remove-0"));
await wait(80);
assert(q2("#new-files-list") === null, "attach: removing the last chip clears the list");
assert(
  q2("#new-allow-shell")?.checked === false && q2("#new-allow-shell")?.disabled === false,
  "attach: removing the last file resets Run commands to off (fail-closed)",
);
assert(
  q2("#create-session")?.disabled === false,
  "attach: with no files attached Create is enabled again",
);
assert(
  (q2("#new-shell-hint")?.textContent ?? "").includes("Off by default"),
  "attach: after the reset the toggle shows the default hint again",
  q2("#new-shell-hint")?.textContent,
);

// 4. Files + unticked Run commands never submit: Create is disabled and Ctrl/⌘+Enter is refused
//    with a form error, with no POST to uploads or sessions and the form state kept. Ticking
//    Run commands then lets Create upload sequentially; a failed staging POST keeps the form,
//    and the retry re-uploads the failed file while the successful one keeps its id.
await reset2([probeBase(), benchBase(), filedBase()]);
click2(q2("#new-session"));
await wait(100);
pickFiles([fileOf("notes.md", fileTexts["notes.md"]), fileOf("docs/spec.txt", fileTexts["docs/spec.txt"])]);
await wait(80);
type2(q2("#new-task"), "read the notes");
assert(q2("#create-session")?.disabled === true, "consent: Create is disabled for files with an unticked Run commands");
const blockedMark = calls.length;
click2(q2("#create-session"));
await wait(160);
assert(
  uploadPosts(blockedMark).length === 0 && uploadPuts(blockedMark).length === 0,
  "consent: clicking the disabled Create with files and no tick uploads nothing",
);
assert(sessionPosts(blockedMark).length === 0, "consent: a blocked click posts no session");
q2("#new-task").dispatchEvent(
  new dom2.window.KeyboardEvent("keydown", {
    key: "Enter",
    ctrlKey: true,
    bubbles: true,
    cancelable: true,
  }),
);
await wait(160);
assert(
  uploadPosts(blockedMark).length === 0 && uploadPuts(blockedMark).length === 0 && sessionPosts(blockedMark).length === 0,
  "consent: Ctrl+Enter with files and no tick uploads nothing and posts no session",
);
assert(
  (q2("#notice")?.textContent ?? "").includes("tick Run commands to continue"),
  "consent: a blocked submit (Ctrl+Enter) explains the missing tick",
  q2("#notice")?.textContent,
);
assert(
  q2("#new-task") !== null &&
    q2("#new-task")?.value === "read the notes" &&
    chipNames().join(",") === "notes.md,docs/spec.txt",
  "consent: a blocked submit keeps the form, task and staged chips",
);
assert(
  q2("#new-allow-shell")?.checked === false && q2("#create-session")?.disabled === true,
  "consent: the blocked form stays unticked and disabled until the person ticks",
  q2("#new-allow-shell")?.checked,
);
setCheckbox(q2("#new-allow-shell"), true);
await wait(80);
assert(
  q2("#new-allow-shell")?.checked === true && q2("#create-session")?.disabled === false,
  "consent: ticking Run commands enables Create",
);
assert(
  (q2("#new-shell-hint")?.textContent ?? "").includes("Run commands is on"),
  "consent: the ticked state says shell is on",
  q2("#new-shell-hint")?.textContent,
);
uploadFailNames.add("notes.md");
const uploadFailedMark = calls.length;
click2(q2("#create-session"));
await wait(250);
assert(
  (q2("#notice")?.textContent ?? "").includes("could not upload notes.md") &&
    (q2("#notice")?.textContent ?? "").includes("HTTP 500"),
  "upload: a failed staging POST is reported with its file name and status",
  q2("#notice")?.textContent,
);
assert(q2("#new-task") !== null && q2("#new-task")?.value === "read the notes", "upload: the form and task survive a failed upload");
assert(q2("#new-allow-shell")?.checked === true, "upload: the ticked Run commands survives a failed upload");
assert(chipStates().join(",") === "failed,ready", "upload: the failed chip is marked failed and later files stay ready", chipStates().join(","));
assert(q2("#create-session")?.disabled === false, "upload: Create is usable again after the failure");
assert(uploadPosts(uploadFailedMark).length === 1 && uploadPuts(uploadFailedMark).length === 0, "upload: the failure stopped before the failed file's PUT and before later files");
assert(sessionPosts(uploadFailedMark).length === 0, "upload: no session is created after a failed upload");
assert(q2("#new-upload-status") === null, "upload: the progress line clears after the failure");
const retryMark = calls.length;
click2(q2("#create-session"));
await wait(350);
const retryPosts = uploadPosts(retryMark);
const retryPuts = uploadPuts(retryMark);
assert(retryPosts.length === 2 && retryPuts.length === 2, "upload: retry re-uploads both files (one failed, one still pending)", "posts=" + retryPosts.length + " puts=" + retryPuts.length);
assert(retryPosts[0]?.init?.headers?.Authorization === "Bearer devtoken" && retryPosts[0]?.init?.headers?.["Content-Type"] === "application/json", "upload: the staging POST carries the bearer token and JSON content type");
assert(
  retryPuts[0]?.init?.headers?.Authorization === "Bearer devtoken" &&
    retryPuts[0]?.init?.headers?.["Content-Type"] === "application/octet-stream",
  "upload: the PUT carries the bearer token and application/octet-stream",
  JSON.stringify(retryPuts[0]?.init?.headers ?? null),
);
assert(retryPuts[0]?.init?.body?.name === "notes.md" && retryPuts[1]?.init?.body?.name === "docs/spec.txt", "upload: the PUT body is the browser File for each chip");
assert(retryPosts[0]?.url === "/api/uploads" && retryPuts[0]?.url === "/api/uploads/up_01/content" && retryPuts[1]?.url === "/api/uploads/up_02/content", "upload: the two-step URLs are POST /api/uploads then PUT /api/uploads/{id}/content", retryPuts.map((call) => call.url).join(","));
const createdCall = sessionPosts(retryMark)[0];
const createdBody = JSON.parse(createdCall?.init?.body ?? "{}");
assert(createdCall !== undefined, "upload: a successful upload is followed by POST /api/sessions");
assert(createdBody.task === "read the notes", "upload: the create body carries the task", createdBody.task);
assert(createdBody.allow_shell === true, "upload: the create body carries allow_shell:true with sources", JSON.stringify(createdBody));
assert(!("model" in createdBody), "upload: a blank model is omitted from the create body");
assert(
  Array.isArray(createdBody.sources) &&
    createdBody.sources.length === 2 &&
    createdBody.sources[0]?.kind === "upload" &&
    createdBody.sources[0]?.upload_id === "up_01" &&
    createdBody.sources[1]?.kind === "upload" &&
    createdBody.sources[1]?.upload_id === "up_02",
  "upload: sources are the two staged upload ids in chip order",
  JSON.stringify(createdBody.sources ?? null),
);
assert(q2("#new-task") === null && q2("#new-session") !== null, "upload: a 201 closes and resets the form");
assert(q2("#new-files-list") === null, "upload: the staged chips are cleared after a successful create");
assert(row2("fresh")?.classList.contains("selected") === true, "upload: the new session is selected after create");
assert(q2("#notice")?.textContent === "started fresh", "upload: the start confirmation is shown", q2("#notice")?.textContent);

// 5. A failed session create keeps every uploaded id: pressing Create again sends no new
//    uploads. A failed PUT drops only that staging id (the retry re-POSTs it).
await reset2([probeBase(), benchBase(), filedBase()], { filed: { running: false, status: "done" } });
click2(row2("filed"));
await wait(120);
click2(q2("#new-session"));
await wait(100);
pickFiles([fileOf("notes.md", fileTexts["notes.md"])]);
await wait(80);
type2(q2("#new-task"), "keep the staged file");
setCheckbox(q2("#new-allow-shell"), true);
await wait(60);
createStatus = 409;
createError = { error: "a source named notes.md already exists" };
const conflictMark = calls.length;
click2(q2("#create-session"));
await wait(300);
assert(
  (q2("#notice")?.textContent ?? "").includes("HTTP 409") &&
    (q2("#notice")?.textContent ?? "").includes("a source named notes.md already exists"),
  "create error: the console's sentence is shown verbatim with the status",
  q2("#notice")?.textContent,
);
assert(q2("#new-task") !== null && q2("#new-task")?.value === "keep the staged file", "create error: the form and task are kept");
assert(q2("#new-allow-shell")?.checked === true, "create error: the ticked Run commands is kept");
assert(chipStates().join(",") === "uploaded", "create error: the uploaded chip keeps its state", chipStates().join(","));
assert(uploadPosts(conflictMark).length === 1 && uploadPuts(conflictMark).length === 1, "create error: the upload completed before the create failed");
assert(sessionPosts(conflictMark).length === 1, "create error: the create was attempted once");
const reuseMark = calls.length;
createStatus = 201;
createError = { error: "unused" };
click2(q2("#create-session"));
await wait(300);
assert(uploadPosts(reuseMark).length === 0 && uploadPuts(reuseMark).length === 0, "create retry: an already-uploaded chip is not uploaded again");
assert(sessionPosts(reuseMark).length === 1, "create retry: the create is sent again");
assert(JSON.parse(sessionPosts(reuseMark)[0]?.init?.body ?? "{}").sources?.[0]?.upload_id === "up_01", "create retry: the reused upload id is sent in sources");
assert(q2("#new-task") === null, "create retry: the 201 finally closes the form");

// Removing an uploaded chip drops its staging entry (DELETE /api/uploads/{id}); removing the
// last file also resets Run commands to off.
await reset2([probeBase(), benchBase(), filedBase()]);
click2(q2("#new-session"));
await wait(100);
pickFiles([fileOf("notes.md", fileTexts["notes.md"])]);
await wait(80);
type2(q2("#new-task"), "remove the chip");
setCheckbox(q2("#new-allow-shell"), true);
await wait(60);
createStatus = 409;
click2(q2("#create-session"));
await wait(300);
assert(chipStates().join(",") === "uploaded", "remove: the chip is uploaded after the failed create");
assert(q2("#new-allow-shell")?.checked === true, "remove: the tick is still on while the file is attached");
const deleteMark = calls.length;
click2(q2("#staged-remove-0"));
await wait(200);
assert(q2("#new-files-list") === null, "remove: clicking Remove drops the uploaded chip");
assert(
  q2("#new-allow-shell")?.checked === false && q2("#new-allow-shell")?.disabled === false,
  "remove: removing the last file resets Run commands to off (fail-closed)",
);
assert(q2("#create-session")?.disabled === false, "remove: with no files left Create is enabled without a tick");
const uploadDeletes = calls.slice(deleteMark).filter((call) => call.method === "DELETE" && String(call.url).startsWith("/api/uploads/"));
assert(
  uploadDeletes.length === 1 && uploadDeletes[0]?.url === "/api/uploads/up_01",
  "remove: the staged upload is deleted best-effort",
  JSON.stringify(uploadDeletes.map((call) => call.url)),
);
createStatus = 201;

// 6. Run commands checked without files sends allow_shell:true and no sources, with no upload.
await reset2([probeBase(), benchBase(), filedBase()]);
click2(q2("#new-session"));
await wait(100);
type2(q2("#new-task"), "shell task");
setCheckbox(q2("#new-allow-shell"), true);
await wait(80);
assert(q2("#new-allow-shell")?.checked === true && q2("#new-allow-shell")?.disabled === false, "shell toggle: can be checked without files");
const shellMark = calls.length;
click2(q2("#create-session"));
await wait(250);
const shellBody = JSON.parse(sessionPosts(shellMark)[0]?.init?.body ?? "{}");
assert(sessionPosts(shellMark).length === 1 && shellBody.task === "shell task", "shell toggle: the create body carries the task");
assert(shellBody.allow_shell === true && !("sources" in shellBody), "shell toggle: allow_shell:true is sent without sources", JSON.stringify(shellBody));
assert(uploadPosts(shellMark).length === 0 && uploadPuts(shellMark).length === 0, "shell toggle: no upload happens without files");
assert(q2("#new-task") === null, "shell toggle: the session is created");

// 7. The Files view. Default tab is Sources when the session has sources.
await reset2([probeBase(), benchBase(), filedBase()], { filed: { running: false, status: "done", summary: "done" } });
click2(row2("filed"));
await wait(120);
click2(q2("#files-toggle"));
await wait(250);
assert(q2("#files-view") !== null, "files view: Files opens the view");
assert(q2("#files-session")?.textContent === "filed", "files view: the view names the selected session", q2("#files-session")?.textContent);
assert(
  qa2(".files-tab").map((tab) => tab.id).join(",") ===
    "files-tab-sources,files-tab-workspace,files-tab-outputs,files-tab-diff",
  "files view: the four tabs are Sources | Workspace | Outputs | Diff in order",
  qa2(".files-tab").map((tab) => tab.id).join(","),
);
assert(activeTab().join(",") === "files-tab-sources", "files view: Sources is the default tab when sources exist", activeTab().join(","));
assert(q2("#files-tab-sources")?.getAttribute("aria-selected") === "true" && q2("#files-tab-sources")?.getAttribute("role") === "tab", "files view: the active tab is marked with role=tab and aria-selected");
assert(q2("#sources") !== null && qa2("#sources .source-row").length === 2, "files view: Sources lists the attached sources");
const sourceA = q2("#sources [data-source='src_a']");
assert(
  (sourceA?.textContent ?? "").includes("notes.md") &&
    (sourceA?.textContent ?? "").includes("30 B") &&
    (sourceA?.textContent ?? "").includes("sources/notes.md"),
  "files view: a source row shows title, size and seeded path",
  sourceA?.textContent,
);
assert((q2("#sources [data-source='src_b']")?.textContent ?? "").includes("docs/spec.txt"), "files view: a nested source title is shown");
assert(q2("#files-error") === null, "files view: a healthy load shows no error line");
assert(q2("#files-refresh") !== null && q2("#files-close") !== null, "files view: Refresh and Close are in the header");

// Source Download: bearer header, blob object URL, anchor download, token never in the URL.
downloads.length = 0;
objectUrls.length = 0;
const srcDlMark = calls.length;
click2(q2("#source-download-src_a"));
await wait(180);
const srcDlCall = calls.slice(srcDlMark).find((call) => call.url === "/api/sessions/filed/sources/src_a/content");
assert(srcDlCall?.method === "GET", "download: a source download GETs the content endpoint");
assert(srcDlCall?.init?.headers?.Authorization === "Bearer devtoken", "download: the source content request carries the bearer token");
assert(!String(srcDlCall?.url).includes("devtoken"), "download: the token is never in the URL");
assert(downloads.length === 1 && downloads[0]?.download === "notes.md", "download: the anchor carries the file name", JSON.stringify(downloads[0] ?? null));
assert(String(downloads[0]?.href ?? "").startsWith("blob:") && objectUrls.includes(downloads[0]?.href), "download: the anchor points at a blob object URL, not the API", String(downloads[0]?.href ?? ""));

// Workspace: the tree, indicators, skipped/truncated notices and the preview pane.
const wsMark = calls.length;
click2(q2("#files-tab-workspace"));
await wait(250);
assert(activeTab().join(",") === "files-tab-workspace", "workspace: clicking the tab activates it");
assert(calls.slice(wsMark).some((call) => call.url === "/api/sessions/filed/workspace"), "workspace: opening the tab GETs /workspace");
assert(qa2("#workspace-tree .tree-entry").length === 8, "workspace: the tree lists every entry", String(qa2("#workspace-tree .tree-entry").length));
assert(q2('#workspace-tree [data-path="outputs"]')?.getAttribute("data-kind") === "dir", "workspace: directories are marked as dirs");
assert(q2('#workspace-tree [data-path="notes.md"]')?.getAttribute("data-kind") === "file", "workspace: files are marked as files");
assert((q2("#workspace-root")?.textContent ?? "").includes("working copy"), "workspace: the root indicator says working copy for a started session", q2("#workspace-root")?.textContent);
assert((q2("#workspace-root")?.textContent ?? "").includes("session is not running"), "workspace: a stopped session's working copy is marked not running", q2("#workspace-root")?.textContent);
assert(q2("#workspace-diff-state")?.textContent === "diff available", "workspace: diff availability is shown");
assert(q2("#workspace-count")?.textContent === "8 entries", "workspace: the entry count is shown", q2("#workspace-count")?.textContent);
assert((q2("#workspace-skipped")?.textContent ?? "").includes(".git, node_modules"), "workspace: skipped heavy dirs are named", q2("#workspace-skipped")?.textContent);
assert((q2("#workspace-truncated")?.textContent ?? "").includes("first 8 entries"), "workspace: a truncated tree says so", q2("#workspace-truncated")?.textContent);
assert(q2("#preview-empty") !== null && q2("#preview-download") === null, "workspace: no preview actions before a file is picked");

// Text preview: escaped into a <pre>, never HTML.
click2(q2('#workspace-tree [data-path="notes.md"]'));
await wait(200);
assert(q2("#preview-title")?.textContent === "notes.md", "preview: the preview names the picked file", q2("#preview-title")?.textContent);
assert(q2("#preview-origin")?.textContent === "workspace", "preview: a workspace file is marked as workspace");
assert(q2("#preview-text")?.textContent === fileTexts["notes.md"], "preview: the text is shown verbatim", q2("#preview-text")?.textContent);
assert(q2("#preview-text script") === null && q2("#preview-text b") === null, "preview: markup in the file is rendered as text, not HTML");
assert(q2("#preview-download") !== null && q2("#preview-pin") !== null, "preview: Download and Keep are shown for a workspace file");

// Image preview: a blob URL in an <img>, revoked when switching to another file.
objectUrls.length = 0;
revokedUrls.length = 0;
click2(q2('#workspace-tree [data-path="outputs/chart.png"]'));
await wait(250);
const previewImg = q2("#preview-image");
assert(previewImg !== null, "preview: a raster image renders an <img>");
const imageUrl = previewImg?.getAttribute("src") ?? "";
assert(imageUrl.startsWith("blob:") && objectUrls.includes(imageUrl), "preview: the image src is a blob object URL", imageUrl);
assert(previewImg?.getAttribute("alt") === "Preview of chart.png", "preview: the image has alt text", previewImg?.getAttribute("alt"));
click2(q2('#workspace-tree [data-path="notes.md"]'));
await wait(200);
assert(q2("#preview-text") !== null, "preview: switching from an image back to text works");
assert(revokedUrls.includes(imageUrl), "preview: the previous image blob URL is revoked on switch");

// Download from the preview: ?download=1, bearer header, blob anchor.
downloads.length = 0;
const wsDlMark = calls.length;
click2(q2("#preview-download"));
await wait(180);
const wsDlCall = calls.slice(wsDlMark).find((call) => String(call.url).startsWith("/api/sessions/filed/workspace/file?"));
assert(wsDlCall?.url === "/api/sessions/filed/workspace/file?path=notes.md&download=1", "download: workspace download uses the path query with download=1", String(wsDlCall?.url));
assert(wsDlCall?.init?.headers?.Authorization === "Bearer devtoken", "download: the workspace download carries the bearer token");
assert(!String(wsDlCall?.url).includes("devtoken"), "download: the workspace URL carries no token");
assert(downloads.length === 1 && downloads[0]?.download === "notes.md" && String(downloads[0]?.href ?? "").startsWith("blob:"), "download: the workspace file becomes a blob anchor download", JSON.stringify(downloads[0] ?? null));

// 415 and 413 preview answers are download-only notices; the actions stay.
click2(q2('#workspace-tree [data-path="outputs/archive.bin"]'));
await wait(200);
assert((q2("#preview-info")?.textContent ?? "").includes("Download only"), "preview 415: an unsupported type says download only", q2("#preview-info")?.textContent);
assert(q2("#preview-download") !== null && q2("#preview-pin") !== null, "preview 415: Download and Keep are still offered");
click2(q2('#workspace-tree [data-path="outputs/huge.txt"]'));
await wait(200);
assert((q2("#preview-info")?.textContent ?? "").includes("too large to preview"), "preview 413: a too-large file says to download it", q2("#preview-info")?.textContent);
assert(q2("#preview-download") !== null, "preview 413: Download is still offered");

// Keep as output: POST {path}, then the view switches to Outputs and lists the pinned artifact.
click2(q2('#workspace-tree [data-path="notes.md"]'));
await wait(180);
const pinMark = calls.length;
click2(q2("#preview-pin"));
await wait(300);
const pinCall = calls.slice(pinMark).find((call) => call.method === "POST" && call.url === "/api/sessions/filed/artifacts");
assert(pinCall !== undefined, "keep: Keep sends POST /api/sessions/{id}/artifacts");
assert(JSON.parse(pinCall?.init?.body ?? "{}").path === "notes.md", "keep: the pin body carries the workspace-relative path", pinCall?.init?.body);
assert(activeTab().join(",") === "files-tab-outputs", "keep: a successful Keep switches to the Outputs tab", activeTab().join(","));
assert(qa2("#artifacts .artifact-card").length === 4, "keep: the pinned file appears alongside the collected outputs", String(qa2("#artifacts .artifact-card").length));
const pinnedCard = q2('#artifacts [data-artifact="art_pin_1"]');
assert(pinnedCard?.getAttribute("data-from") === "pinned", "keep: the pinned card is marked as pinned");
assert((pinnedCard?.textContent ?? "").includes("kept from workspace") && (pinnedCard?.textContent ?? "").includes("notes.md"), "keep: the pinned card shows its origin and path", pinnedCard?.textContent);
assert((q2("#notice")?.textContent ?? "").includes("kept notes.md as art_pin_1"), "keep: the notice reports the kept artifact", q2("#notice")?.textContent);
assert(q2("#notice")?.classList.contains("ok") === true, "keep: the confirmation uses the success colour");
assert((q2("#outputs-note")?.textContent ?? "").includes("no longer running"), "outputs: the note explains when outputs are collected", q2("#outputs-note")?.textContent);

// Outputs: cards show title/size/origin/created; Preview handles text, image and 415; Download
// is a blob fetch of the artifact endpoint.
const reportCard = q2('#artifacts [data-artifact="art_report"]');
assert(
  (reportCard?.textContent ?? "").includes("report.md") &&
    (reportCard?.textContent ?? "").includes("42 B") &&
    (reportCard?.textContent ?? "").includes("from outputs/") &&
    (reportCard?.textContent ?? "").includes("2026-12-21 00:02 UTC"),
  "outputs: a card shows title, size, origin and created time",
  reportCard?.textContent,
);
click2(q2("#artifact-preview-art_report"));
await wait(200);
assert(q2("#preview-title")?.textContent === "report.md", "outputs preview: the preview names the artifact", q2("#preview-title")?.textContent);
assert(q2("#preview-origin")?.textContent === "artifact", "outputs preview: the preview is marked as an artifact");
assert(q2("#preview-text")?.textContent === fileTexts["outputs/report.md"], "outputs preview: text is shown verbatim", q2("#preview-text")?.textContent);
assert(q2("#preview-text b") === null, "outputs preview: markup in the artifact is text, not HTML");
assert(q2("#preview-pin") === null && q2("#preview-download") !== null, "outputs preview: Download is offered and Keep is not (already an artifact)");
click2(q2("#artifact-preview-art_chart"));
await wait(250);
const artImg = q2("#preview-image");
assert(artImg !== null && String(artImg.getAttribute("src") ?? "").startsWith("blob:"), "outputs preview: an image artifact renders a blob <img>", String(artImg?.getAttribute("src") ?? ""));
click2(q2("#artifact-preview-art_bin"));
await wait(200);
assert((q2("#preview-info")?.textContent ?? "").includes("Download only"), "outputs preview 415: an unsupported artifact is download-only", q2("#preview-info")?.textContent);
assert(q2("#preview-download") !== null, "outputs preview 415: Download stays available");
downloads.length = 0;
const artDlMark = calls.length;
click2(q2("#artifact-download-art_report"));
await wait(180);
const artDlCall = calls.slice(artDlMark).find((call) => call.url === "/api/sessions/filed/artifacts/art_report");
assert(artDlCall?.method === "GET" && artDlCall?.init?.headers?.Authorization === "Bearer devtoken", "download: an artifact download GETs its endpoint with the bearer token");
assert(!String(artDlCall?.url).includes("devtoken"), "download: the artifact URL carries no token");
assert(downloads.length === 1 && downloads[0]?.download === "report.md" && String(downloads[0]?.href ?? "").startsWith("blob:"), "download: the artifact becomes a blob anchor download", JSON.stringify(downloads[0] ?? null));

// Outputs empty state (and its note) after a reload with no artifacts.
artifactsBySession.filed = [];
click2(q2("#files-tab-outputs"));
await wait(250);
assert(
  q2("#outputs-empty")?.textContent === "No outputs yet. Ask the agent to write deliverables under outputs/.",
  "outputs empty: the empty state carries the exact sentence",
  q2("#outputs-empty")?.textContent,
);
assert(q2("#outputs-note") !== null && qa2("#artifacts .artifact-card").length === 0, "outputs empty: only the note and empty state are shown");
artifactsBySession.filed = defaultArtifacts().filed;

// Diff: text in a <pre>; a 404 is the normal "no diff yet" answer.
click2(q2("#files-tab-diff"));
await wait(220);
assert(activeTab().join(",") === "files-tab-diff", "diff: the tab activates");
assert(q2("#diff-text")?.textContent === filedDiff, "diff: the diff text is shown verbatim", q2("#diff-text")?.textContent);
diffBySession.filed = null;
click2(q2("#files-refresh"));
await wait(220);
assert(q2("#diff-empty")?.textContent === "No diff has been written yet.", "diff: a 404 shows the no-diff-yet sentence", q2("#diff-empty")?.textContent);
assert(q2("#diff-text") === null, "diff: the empty state replaces the pre");
diffBySession.filed = filedDiff;

// Close returns to the detail pane; selecting another session also closes Files.
click2(q2("#files-close"));
await wait(120);
assert(q2("#files-view") === null, "files view: Close closes the view");
assert(q2("#delete-session") !== null && q2("#files-toggle")?.disabled === false, "files view: the detail pane and Files control are back");
click2(q2("#files-toggle"));
await wait(220);
assert(q2("#files-view") !== null, "files view: Files reopens");
click2(row2("probe"));
await wait(150);
assert(q2("#files-view") === null && q2("#delete-session") !== null, "files view: selecting another session closes it");

// 8. A session without sources falls through to the Workspace tab; its diff is the 404 case;
//    the seed indicator is used when the console says the root is the seed.
click2(q2("#files-toggle"));
await wait(300);
assert(activeTab().join(",") === "files-tab-workspace", "default tab: empty Sources falls through to Workspace", activeTab().join(","));
assert(q2("#sources") === null, "default tab: the empty Sources list is not left on screen");
assert(q2('#workspace-tree [data-path="notes.md"]') !== null, "default tab: the workspace listing is loaded");
assert((q2("#workspace-root")?.textContent ?? "").includes("working copy — session is running"), "workspace: a running session's working copy is marked running", q2("#workspace-root")?.textContent);
assert(q2("#workspace-diff-state")?.textContent === "no diff yet", "workspace: a missing diff is shown as no diff yet");
assert(q2("#workspace-skipped") === null && q2("#workspace-truncated") === null, "workspace: no skipped/truncated notice when there is none");
click2(q2("#files-tab-diff"));
await wait(220);
assert(q2("#diff-empty")?.textContent === "No diff has been written yet.", "diff: a session without a diff shows the empty sentence");

// The seed indicator when the workspace answer names the seed root.
workspaceBySession.probe = {
  root: "seed",
  running: false,
  diff: false,
  entries: [{ path: "sources/notes.md", kind: "file", bytes: 30 }],
  skipped: [],
  truncated: false,
};
click2(q2("#files-tab-workspace"));
await wait(220);
assert((q2("#workspace-root")?.textContent ?? "").includes("seed copy — the session has not started yet"), "workspace: a seed root is labelled as the seed copy", q2("#workspace-root")?.textContent);

// Opening Tools closes the Files view (they share the right pane).
click2(q2("#tools-toggle"));
await wait(200);
assert(q2("#files-view") === null, "tools: opening Tools closes the Files view");
assert(q2("#tools-view") !== null, "tools: the Tools view opens from the Files view");
click2(q2("#tools-toggle"));
await wait(100);

// 9. A 401 from a Files request sends the page back to the token form; reconnecting restores
//    the normal (closed) state.
click2(q2("#files-toggle"));
await wait(250);
unauthorized = true;
click2(q2("#files-refresh"));
await wait(180);
assert(q2("#token-input") !== null, "files 401: a file request with a bad token returns to the token form");
assert(dom2.window.sessionStorage.getItem("limesToken") === null, "files 401: the stale token was removed");
unauthorized = false;
await connect2();
await wait(200);
assert(q2("#files-view") === null, "files 401: reconnecting starts with the Files view closed");
assert(q2("#token-input") === null, "files 401: the session list is back after reconnecting");


// ---------------------------------------------------------------------------------------
// P1a: human files in the message composer + model-declared artifacts. A person attaches files
// to a running session's human channel through the same two-step upload (`POST /api/uploads`
// then `PUT .../content`) and `POST /api/sessions/{id}/human-files {upload_id}`; the agent reads
// them at `/human/files/<name>`. Nothing is auto-sent. Declared artifacts carry `from:"declared"`
// and a declared title; the Outputs tab hints at the optional `outputs/artifacts.json` manifest.
// `reset2` clears `humanFilesBySession` and the deferral/failure switches; fixtures below set
// them per block.
// ---------------------------------------------------------------------------------------
const humanFileOf = (name, text) =>
  new dom2.window.File([text], name, { type: "text/plain" });
const pickHumanFiles = (files) => {
  const input = q2("#human-file-input");
  Object.defineProperty(input, "files", { value: files, configurable: true });
  input.dispatchEvent(new dom2.window.Event("change", { bubbles: true }));
};
const humanAttachPosts = (mark = 0) =>
  calls.slice(mark).filter(
    (call) =>
      call.method === "POST" && /^\/api\/sessions\/[^/]+\/human-files$/.test(String(call.url)),
  );
const humanFilesGets = (mark = 0) =>
  calls.slice(mark).filter(
    (call) =>
      call.method === "GET" && /^\/api\/sessions\/[^/]+\/human-files$/.test(String(call.url)),
  );
const humanStagedRows = () => qa2("#human-staged .human-staged");
const humanStagedStates = () =>
  humanStagedRows().map((li) => li.getAttribute("data-state"));
const humanListNames = () =>
  qa2("#human-files .human-file").map((li) => li.getAttribute("data-file"));

// 1. Composer controls and gating: Attach file is enabled only when the session can receive
//    human input and is running (and the console serves file sources); disabled states carry a
//    clear title. The hidden multi-file input is always present; an empty human-files list is
//    not rendered.
await reset2([probeBase(), benchBase()]);
click2(row2("probe"));
await wait(180);
assert(q2("#human-attach") !== null, "human attach: the composer has an Attach file button");
assert(q2("#human-attach")?.textContent === "Attach file", "human attach: the button is labelled Attach file", q2("#human-attach")?.textContent);
assert(
  q2("#human-file-input") !== null &&
    q2("#human-file-input")?.getAttribute("type") === "file" &&
    q2("#human-file-input")?.getAttribute("multiple") !== null,
  "human attach: a hidden multi-file input sits beside the button",
);
assert(q2("#human-attach")?.disabled === false, "human attach: enabled for a running, sendable local session");
assert(
  (q2("#human-attach")?.getAttribute("title") ?? "").includes("/human/files/"),
  "human attach: the enabled title names the agent path",
  q2("#human-attach")?.getAttribute("title"),
);
assert(q2("#human-file-input")?.disabled === false, "human attach: the file input is enabled with the button");
assert(q2("#human-files") === null && q2("#human-files-hint") === null, "human files: an empty list is hidden");
assert(q2("#human-zone") === null, "human files: no empty human-zone is rendered");
assert(humanFilesGets().length >= 1, "human files: GET /human-files is loaded on session select");

// A finished session: Attach file is disabled, with the running explanation.
click2(row2("bench"));
await wait(180);
assert(q2("#human-attach")?.disabled === true, "human attach: disabled for a session that is not running");
assert(
  (q2("#human-attach")?.getAttribute("title") ?? "").includes("Human files are read while the agent runs") &&
    (q2("#human-attach")?.getAttribute("title") ?? "").includes("not running"),
  "human attach: the disabled title says human files are read while the agent runs",
  q2("#human-attach")?.getAttribute("title"),
);
assert(q2("#human-file-input")?.disabled === true, "human attach: the file input is disabled with the button");

// A session without a human channel (k8s, send_message:false): disabled, Send's wording reused.
await reset2([probeBase(), benchBase()], {
  probe: {
    backend: "k8s",
    running: true,
    capabilities: { send_message: false, stop_command: false, stop_session: true },
  },
});
click2(row2("probe"));
await wait(180);
assert(q2("#human-attach")?.disabled === true, "human attach: disabled when the session cannot receive human input");
assert(
  (q2("#human-attach")?.getAttribute("title") ?? "").includes("No shared human channel"),
  "human attach: the disabled title names the missing human channel",
  q2("#human-attach")?.getAttribute("title"),
);

// Files off on this console: disabled with the capability explanation.
await reset2([probeBase(), benchBase()], {}, { hostFiles: false });
click2(row2("probe"));
await wait(180);
assert(q2("#human-attach")?.disabled === true, "human attach: disabled when /api/host reports files:false");
assert(
  q2("#human-attach")?.getAttribute("title") === UNAVAILABLE_FILES,
  "human attach: the disabled title explains the missing file capability",
  q2("#human-attach")?.getAttribute("title"),
);

// 2. One file: two-step upload -> POST human-files -> list reload + ok notice; never auto-sends
//    a message and never touches the draft.
await reset2([probeBase(), benchBase()]);
click2(row2("probe"));
await wait(180);
const humanNote = humanFileOf("human-note.txt", "human note from the person\n");
const oneMark = calls.length;
pickHumanFiles([humanNote]);
await wait(500);
const oneUploads = uploadPosts(oneMark);
const onePuts = uploadPuts(oneMark);
const oneAttaches = humanAttachPosts(oneMark);
assert(oneUploads.length === 1 && oneUploads[0]?.url === "/api/uploads", "human attach: POST /api/uploads begins the staging upload");
assert(
  onePuts.length === 1 &&
    onePuts[0]?.url === "/api/uploads/up_01/content" &&
    onePuts[0]?.init?.headers?.Authorization === "Bearer devtoken" &&
    onePuts[0]?.init?.headers?.["Content-Type"] === "application/octet-stream",
  "human attach: PUT /api/uploads/{id}/content sends the File bytes with the bearer header",
  JSON.stringify(onePuts[0]?.init?.headers ?? null),
);
assert(oneAttaches.length === 1 && oneAttaches[0]?.url === "/api/sessions/probe/human-files", "human attach: the bytes are attached through POST /api/sessions/{id}/human-files");
assert(oneAttaches[0]?.init?.headers?.Authorization === "Bearer devtoken", "human attach: the attach POST carries the bearer token");
assert(JSON.parse(oneAttaches[0]?.init?.body ?? "{}").upload_id === "up_01", "human attach: the attach body names the staged upload id", oneAttaches[0]?.init?.body);
assert(q2("#human-staged") === null, "human attach: the staged entry is cleared after success");
assert(humanListNames().join(",") === "human-note.txt", "human attach: the list reloads with the attached file", humanListNames().join(","));
const humanRow = q2('#human-files .human-file[data-file="human-note.txt"]');
assert(
  (humanRow?.textContent ?? "").includes("human-note.txt") &&
    (humanRow?.textContent ?? "").includes("/human/files/human-note.txt") &&
    (humanRow?.textContent ?? "").includes(humanNote.size + " B"),
  "human files: a row shows the name, the agent path and the size",
  humanRow?.textContent,
);
assert(
  (q2("#human-files-hint")?.textContent ?? "").includes("The agent can read these at /human/files/…") &&
    (q2("#human-files-hint")?.textContent ?? "").includes("shell sessions"),
  "human files: the hint says where the agent reads them",
  q2("#human-files-hint")?.textContent,
);
assert(q2("#notice")?.textContent === "attached at /human/files/human-note.txt", "human attach: the ok notice names the agent path", q2("#notice")?.textContent);
assert(q2("#notice")?.classList.contains("ok") === true, "human attach: the confirmation uses the success colour");
assert(humanFilesGets(oneMark).length >= 1, "human attach: the human-files list is reloaded after attaching");
assert(
  calls.slice(oneMark).filter((call) => call.method === "POST" && /\/messages$/.test(String(call.url))).length === 0,
  "human attach: no message is auto-sent",
);
assert(q2("#say-input")?.value === "", "human attach: the message draft is left untouched", q2("#say-input")?.value);

// 3. Several files on one selection: strictly sequential upload -> attach, list order kept.
await reset2([probeBase(), benchBase()]);
click2(row2("probe"));
await wait(180);
const seqMark = calls.length;
pickHumanFiles([
  humanFileOf("first.txt", "one\n"),
  humanFileOf("docs/second.txt", "two\n"),
]);
await wait(900);
const seqSteps = calls
  .slice(seqMark)
  .filter(
    (call) =>
      (call.method === "POST" || call.method === "PUT") &&
      (String(call.url) === "/api/uploads" ||
        /^\/api\/uploads\/[^/]+\/content$/.test(String(call.url)) ||
        /^\/api\/sessions\/[^/]+\/human-files$/.test(String(call.url))),
  )
  .map((call) => call.method + " " + call.url);
assert(
  seqSteps.join(" | ") ===
    "POST /api/uploads | PUT /api/uploads/up_01/content | POST /api/sessions/probe/human-files | " +
      "POST /api/uploads | PUT /api/uploads/up_02/content | POST /api/sessions/probe/human-files",
  "human attach: multiple files upload and attach one at a time, in selection order",
  seqSteps.join(" | "),
);
assert(humanListNames().join(",") === "first.txt,docs/second.txt", "human attach: both files appear in the list in attach order", humanListNames().join(","));
assert(
  q2("#notice")?.textContent === "attached 2 files; last at /human/files/docs/second.txt",
  "human attach: the multi-file notice counts them and names the last agent path",
  q2("#notice")?.textContent,
);
assert(q2("#human-staged") === null, "human attach: all staged entries clear after the batch");

// 4. A failed staging POST keeps the entry, shows the error and does not PUT/attach; Retry
//    re-runs it and the entry clears on success.
await reset2([probeBase(), benchBase()]);
click2(row2("probe"));
await wait(180);
uploadFailNames.add("fail.txt");
const failMark = calls.length;
pickHumanFiles([humanFileOf("fail.txt", "retry me\n")]);
await wait(350);
assert(
  (q2("#notice")?.textContent ?? "").includes("could not attach fail.txt") &&
    (q2("#notice")?.textContent ?? "").includes("HTTP 500") &&
    (q2("#notice")?.textContent ?? "").includes("staging refused for fail.txt"),
  "human attach: a failed staging POST is reported in the notice with the API error",
  q2("#notice")?.textContent,
);
assert(humanStagedStates().join(",") === "failed", "human attach: the failed entry stays staged", humanStagedStates().join(","));
assert(
  humanStagedRows().length === 1 && humanStagedRows()[0]?.getAttribute("data-file") === "fail.txt",
  "human attach: the failed entry keeps its file name",
);
assert(q2("#human-staged-retry-0") !== null && q2("#human-staged-remove-0") !== null, "human attach: a failed entry offers Retry and Remove");
assert(uploadPuts(failMark).length === 0 && humanAttachPosts(failMark).length === 0, "human attach: a failed staging POST stops before PUT and the attach POST");
assert(q2("#human-files") === null, "human attach: a failed attach adds no list row");
assert(q2("#human-attach")?.disabled === false, "human attach: the control is usable again after the failed batch");
const retryHumanMark = calls.length;
click2(q2("#human-staged-retry-0"));
await wait(550);
assert(
  uploadPosts(retryHumanMark).length === 1 &&
    uploadPuts(retryHumanMark).length === 1 &&
    humanAttachPosts(retryHumanMark).length === 1,
  "human attach: Retry re-runs the upload and attach for the failed entry",
);
assert(q2("#human-staged") === null, "human attach: a successful Retry clears the entry");
assert(humanListNames().join(",") === "fail.txt", "human attach: the retried file appears in the list");
assert(q2("#notice")?.textContent === "attached at /human/files/fail.txt", "human attach: the retry ends with the ok notice", q2("#notice")?.textContent);
assert(q2("#notice")?.classList.contains("ok") === true, "human attach: the retry confirmation uses the success colour");

// 5. A 409 name conflict keeps the staged entry and its staging id, shows the console's
//    sentence, and Remove drops the entry (with its retained staging upload best-effort).
await reset2([probeBase(), benchBase()]);
humanFilesBySession.probe = [
  {
    id: "hf_existing",
    name: "human-note.txt",
    path: "/human/files/human-note.txt",
    bytes: 5,
    sha256: "f".repeat(64),
    created_at: 1797811400,
  },
];
click2(row2("probe"));
await wait(180);
assert(humanListNames().join(",") === "human-note.txt", "human files: an already-attached file is listed on select", humanListNames().join(","));
const conflictHumanMark = calls.length;
pickHumanFiles([humanFileOf("human-note.txt", "different bytes\n")]);
await wait(500);
assert(
  (q2("#notice")?.textContent ?? "").includes("HTTP 409") &&
    (q2("#notice")?.textContent ?? "").includes("already exists in this session's human channel"),
  "human attach: a 409 conflict shows the server's sentence verbatim with the status",
  q2("#notice")?.textContent,
);
assert(humanStagedStates().join(",") === "failed", "human attach: a conflict keeps the failed entry", humanStagedStates().join(","));
assert(
  (humanStagedRows()[0]?.getAttribute("data-file") ?? "") === "human-note.txt" &&
    (humanStagedRows()[0]?.getAttribute("title") ?? "").includes("already exists"),
  "human attach: the kept entry names the file and carries the error in its title",
  humanStagedRows()[0]?.getAttribute("title"),
);
assert(humanAttachPosts(conflictHumanMark).length === 1, "human attach: the conflict came from the attach POST after the upload");
assert(humanListNames().join(",") === "human-note.txt", "human attach: a conflict does not add a second row", humanListNames().join(","));
assert(q2("#human-staged-retry-0") !== null && q2("#human-staged-remove-0") !== null, "human attach: a conflicted entry still offers Retry and Remove");
assert(q2("#human-attach")?.disabled === false, "human attach: the control is usable again after the conflict");
const removeHumanMark = calls.length;
click2(q2("#human-staged-remove-0"));
await wait(220);
assert(q2("#human-staged") === null, "human attach: Remove clears the failed entry");
const humanDeletes = calls.slice(removeHumanMark).filter((call) => call.method === "DELETE" && String(call.url).startsWith("/api/uploads/"));
assert(
  humanDeletes.length === 1 && humanDeletes[0]?.url === "/api/uploads/up_01",
  "human attach: removing an attach-failed entry drops its retained staging upload",
  JSON.stringify(humanDeletes.map((call) => call.url)),
);

// 5b. A transient attach failure keeps the staged entry *and* its upload id: Retry re-sends only
//     the attach POST for the same upload (no second staging upload).
await reset2([probeBase(), benchBase()]);
click2(row2("probe"));
await wait(180);
humanAttachFailNames.add("retry-attach.txt");
const attachRetryMark = calls.length;
pickHumanFiles([humanFileOf("retry-attach.txt", "attach retry\n")]);
await wait(500);
assert(
  uploadPosts(attachRetryMark).length === 1 &&
    uploadPuts(attachRetryMark).length === 1 &&
    humanAttachPosts(attachRetryMark).length === 1,
  "human attach retry: the upload completed before the attach failed",
);
assert(humanStagedStates().join(",") === "failed", "human attach retry: the failed entry is kept", humanStagedStates().join(","));
assert(
  (q2("#notice")?.textContent ?? "").includes("could not attach retry-attach.txt") &&
    (q2("#notice")?.textContent ?? "").includes("HTTP 500") &&
    (q2("#notice")?.textContent ?? "").includes("human channel unavailable"),
  "human attach retry: the attach failure keeps the entry and shows the API error",
  q2("#notice")?.textContent,
);
assert(q2("#human-files") === null, "human attach retry: nothing was added to the list");
const attachRetryRun = calls.length;
click2(q2("#human-staged-retry-0"));
await wait(500);
assert(
  uploadPosts(attachRetryRun).length === 0 && uploadPuts(attachRetryRun).length === 0,
  "human attach retry: Retry reuses the retained upload id instead of uploading again",
  "posts=" + uploadPosts(attachRetryRun).length + " puts=" + uploadPuts(attachRetryRun).length,
);
const attachRetryPosts = humanAttachPosts(attachRetryRun);
assert(
  attachRetryPosts.length === 1 &&
    JSON.parse(attachRetryPosts[0]?.init?.body ?? "{}").upload_id === "up_01",
  "human attach retry: Retry re-sends the attach for the same upload id",
  JSON.stringify(attachRetryPosts.map((call) => call.init?.body ?? null)),
);
assert(q2("#human-staged") === null && humanListNames().join(",") === "retry-attach.txt", "human attach retry: the retried attach clears the entry and lists the file");
assert(
  q2("#notice")?.textContent === "attached at /human/files/retry-attach.txt" &&
    q2("#notice")?.classList.contains("ok") === true,
  "human attach retry: the retry ends with the ok notice",
  q2("#notice")?.textContent,
);

// 5c. A failed PUT drops the staging id: Retry starts a fresh staging upload and attach.
await reset2([probeBase(), benchBase()]);
click2(row2("probe"));
await wait(180);
putFailNames.add("putfail.txt");
const putRetryMark = calls.length;
pickHumanFiles([humanFileOf("putfail.txt", "put retry\n")]);
await wait(500);
assert(
  uploadPosts(putRetryMark).length === 1 &&
    uploadPuts(putRetryMark).length === 1 &&
    humanAttachPosts(putRetryMark).length === 0,
  "human put retry: a failed PUT stops before the attach POST",
);
assert(humanStagedStates().join(",") === "failed", "human put retry: the failed entry is kept", humanStagedStates().join(","));
assert(
  (q2("#notice")?.textContent ?? "").includes("could not attach putfail.txt") &&
    (q2("#notice")?.textContent ?? "").includes("HTTP 500") &&
    (q2("#notice")?.textContent ?? "").includes("content refused for putfail.txt"),
  "human put retry: the PUT failure is reported with its status and message",
  q2("#notice")?.textContent,
);
const putRetryRun = calls.length;
click2(q2("#human-staged-retry-0"));
await wait(600);
assert(
  uploadPosts(putRetryRun).length === 1 &&
    uploadPuts(putRetryRun).length === 1 &&
    humanAttachPosts(putRetryRun).length === 1,
  "human put retry: Retry re-POSTs the staging upload, PUTs the bytes and attaches",
);
assert(humanListNames().join(",") === "putfail.txt", "human put retry: the retried file appears in the list");
assert(
  q2("#notice")?.textContent === "attached at /human/files/putfail.txt" &&
    q2("#notice")?.classList.contains("ok") === true,
  "human put retry: the retry ends with the ok notice",
  q2("#notice")?.textContent,
);

// 6. A mid-flight session switch must not attach to the wrong session: while POST /api/uploads
//    is still pending the person picks another session; the stale response neither PUTs the
//    content nor calls human-files, and the staged entry is cleared from the composer.
await reset2([probeBase(), benchBase()]);
click2(row2("probe"));
await wait(180);
deferNextUploadBegin = true;
const switchMark = calls.length;
pickHumanFiles([humanFileOf("switch.txt", "switch me\n")]);
await wait(160);
assert(
  q2("#human-staged") !== null && humanStagedStates().join(",") === "uploading",
  "human switch: the entry shows as uploading while the staging request is in flight",
  humanStagedStates().join(","),
);
assert(
  q2("#human-attach")?.disabled === true &&
    (q2("#human-attach")?.getAttribute("title") ?? "").includes("Attaching files"),
  "human switch: Attach file is disabled while a batch is in flight",
  q2("#human-attach")?.getAttribute("title"),
);
assert(typeof releaseUploadBegin === "function", "human switch: the upload-begin request is pending for the test");
click2(row2("bench"));
await wait(160);
assert(q2("#human-staged") === null && q2("#human-zone") === null, "human switch: changing sessions clears the staged human file");
assert(q2("#human-files") === null, "human switch: the newly selected session shows no human files");
releaseUploadBegin();
await wait(300);
assert(uploadPuts(switchMark).length === 0, "human switch: the stale batch never PUTs content after the selection changed");
assert(humanAttachPosts(switchMark).length === 0, "human switch: the stale batch never calls human-files after the selection changed");
assert(
  (humanFilesBySession.probe ?? []).length === 0 && (humanFilesBySession.bench ?? []).length === 0,
  "human switch: no file was attached to either session",
);
const staleUploadDeletes = calls.slice(switchMark).filter((call) => call.method === "DELETE" && String(call.url).startsWith("/api/uploads/"));
assert(
  staleUploadDeletes.length === 1 && staleUploadDeletes[0]?.url === "/api/uploads/up_01",
  "human switch: the staging upload reserved after the switch is dropped best-effort",
  JSON.stringify(staleUploadDeletes.map((call) => call.url)),
);

// 7. Human-files list: 400/404 (files off / older console) hide it quietly; a late list for the
//    previous session is ignored after switching.
await reset2([probeBase(), benchBase()]);
humanFilesStatus = 400;
click2(row2("probe"));
await wait(180);
assert(q2("#human-files") === null && q2("#human-files-hint") === null, "human files: a 400 hides the list");
assert(q2("#notice")?.textContent === "", "human files: a 400 raises no error notice", q2("#notice")?.textContent);
humanFilesStatus = 404;
click2(row2("bench"));
await wait(180);
assert(q2("#human-files") === null, "human files: a 404 hides the list");
humanFilesStatus = 200;
humanFilesBySession.bench = [
  {
    id: "hf_b",
    name: "bench-note.txt",
    path: "/human/files/bench-note.txt",
    bytes: 11,
    sha256: "f".repeat(64),
    created_at: 1797811400,
  },
];
click2(row2("bench"));
await wait(180);
assert(humanListNames().join(",") === "bench-note.txt", "human files: the list loads once the endpoint answers", humanListNames().join(","));
humanFilesBySession.probe = [
  {
    id: "hf_p",
    name: "probe-note.txt",
    path: "/human/files/probe-note.txt",
    bytes: 9,
    sha256: "f".repeat(64),
    created_at: 1797811401,
  },
];
deferNextHumanFiles = true;
click2(row2("probe"));
await wait(160);
assert(typeof releaseHumanFiles === "function", "human files: the probe list request is pending for the test");
click2(row2("bench"));
await wait(180);
assert(humanListNames().join(",") === "bench-note.txt", "human files: switching sessions loads the new session's list");
releaseHumanFiles();
await wait(220);
assert(humanListNames().join(",") === "bench-note.txt", "human files: a late list for the previous session is ignored", humanListNames().join(","));
assert(
  (q2("#human-files")?.textContent ?? "").includes("bench-note.txt") &&
    !(q2("#human-files")?.textContent ?? "").includes("probe-note.txt"),
  "human files: the stale list does not replace the current one",
  q2("#human-files")?.textContent,
);

// 8. Declared artifacts: `from:"declared"` gets the agent-declared label and shows its declared
//    title; the Outputs tab (including the empty state) points at the optional manifest.
await reset2([probeBase(), benchBase()]);
artifactsBySession.probe = [
  {
    id: "art_decl",
    title: "Final report",
    path: "analysis/report.md",
    bytes: 20,
    sha256: "a".repeat(64),
    from: "declared",
    created_at: 1797811320,
  },
  {
    id: "art_out",
    title: "outputs/report.md",
    path: "outputs/report.md",
    bytes: 42,
    sha256: "b".repeat(64),
    from: "outputs",
    created_at: 1797811321,
  },
];
click2(row2("probe"));
await wait(180);
click2(q2("#files-toggle"));
await wait(260);
click2(q2("#files-tab-outputs"));
await wait(260);
assert(qa2("#artifacts .artifact-card").length === 2, "declared: the Outputs tab lists declared and collected artifacts", String(qa2("#artifacts .artifact-card").length));
const declaredCard = q2('#artifacts [data-artifact="art_decl"]');
assert(declaredCard?.getAttribute("data-from") === "declared", "declared: the card carries data-from=declared");
assert(
  (declaredCard?.textContent ?? "").includes("Final report") &&
    (declaredCard?.textContent ?? "").includes("declared by the agent") &&
    (declaredCard?.textContent ?? "").includes("analysis/report.md"),
  "declared: the card shows the declared title, label and path",
  declaredCard?.textContent,
);
assert(
  (q2("#outputs-declared-hint")?.textContent ?? "").includes("outputs/artifacts.json"),
  "declared: the Outputs hint names the optional model manifest",
  q2("#outputs-declared-hint")?.textContent,
);
artifactsBySession.probe = [];
click2(q2("#files-tab-outputs"));
await wait(260);
assert(
  q2("#outputs-empty")?.textContent === "No outputs yet. Ask the agent to write deliverables under outputs/.",
  "declared empty: the empty sentence is unchanged",
  q2("#outputs-empty")?.textContent,
);
assert(
  (q2("#outputs-declared-hint")?.textContent ?? "").includes("outputs/artifacts.json"),
  "declared empty: the empty state still mentions the optional outputs/artifacts.json manifest",
  q2("#outputs-declared-hint")?.textContent,
);

// 9. A 401 during a human upload returns to the token form; reconnecting starts with no staged
//    or listed human files.
await reset2([probeBase(), benchBase()]);
click2(row2("probe"));
await wait(180);
unauthorized = true;
pickHumanFiles([humanFileOf("auth.txt", "x")]);
await wait(300);
assert(q2("#token-input") !== null, "human 401: a 401 during upload returns to the token form");
assert(dom2.window.sessionStorage.getItem("limesToken") === null, "human 401: the stale token was removed");
unauthorized = false;
await connect2();
await wait(220);
assert(q2("#human-staged") === null && q2("#human-zone") === null, "human 401: reconnecting starts with a clean composer");


// ---------------------------------------------------------------------------------------
// P1b: Git repository sources, Projects, patch export and push branch. The fake now serves
// `/api/projects` (CRUD), `/api/sessions/{id}/export/patch` and `/api/sessions/{id}/push`;
// `sourcesBySession` carries git source rows for the Sources tab; `detailOverrides` adds
// `project_id` for the detail tag. `reset2` clears the project store, patch fixtures and push
// status switches.
// ---------------------------------------------------------------------------------------
const projectFixture = (id, name, repo_url, ref, instructions) => ({
  id,
  name,
  repo_url,
  ref,
  instructions,
  created_at: 1797812000,
  updated_at: 1797812000,
});
const selectProject = (id) => {
  const select = q2("#new-project");
  select.value = id;
  select.dispatchEvent(new dom2.window.Event("change", { bubbles: true }));
};
// The Project select is filled from the projects loaded on connect / by the Projects view, so
// a test that changes `projectsList` after `reset2` refreshes it through the view first.
const loadProjectsFixture = async () => {
  click2(q2("#projects-toggle"));
  await wait(240);
  click2(q2("#projects-close"));
  await wait(120);
};
const projectPosts = (mark = 0) =>
  calls.slice(mark).filter((call) => call.url === "/api/projects" && call.method === "POST");
const projectDeletes = (mark = 0) =>
  calls.slice(mark).filter((call) => call.method === "DELETE" && /^\/api\/projects\//.test(String(call.url)));
const patchGets = (mark = 0) =>
  calls.slice(mark).filter((call) => call.method === "GET" && /\/export\/patch$/.test(String(call.url)));
const pushPosts = (mark = 0) =>
  calls.slice(mark).filter((call) => call.method === "POST" && /\/push$/.test(String(call.url)));
const gitSource = (overrides = {}) => ({
  id: "src_git",
  kind: "git",
  title: "owner/repo",
  path: "",
  bytes: 0,
  sha256: "",
  original_name: "https://example.com/o/r.git",
  url: "https://example.com/o/r.git",
  ref: "main",
  commit: "b".repeat(40),
  created_at: 1797811200,
  ...overrides,
});

// 1. New form: the repository fields and Project select render beside the file attach control.
//    A repository URL alone does not tick Run commands: the hint names the repository, Create
//    is disabled, a click and Ctrl/⌘+Enter post nothing, and the form state is kept. Ticking
//    enables Create and sends `allow_shell:true` + `sources:[{kind:"git",url}]` (ref omitted
//    when blank). With a ref, `ref` is included.
await reset2([probeBase(), benchBase()]);
click2(q2("#new-session"));
await wait(220);
assert(q2("#new-repo-url") !== null && q2("#new-repo-ref") !== null, "repo source: the New form has repository URL and ref inputs");
assert(q2("#new-repo-url")?.tagName === "INPUT" && q2("#new-repo-ref")?.tagName === "INPUT", "repo source: the repository fields are text inputs");
assert(q2("#new-project")?.tagName === "SELECT", "repo source: #new-project is a native select", q2("#new-project")?.tagName);
assert(q2("#new-repo-hint") !== null && (q2("#new-repo-hint")?.textContent ?? "").includes("git token"), "repo source: a hint explains the clone and where credentials come from", q2("#new-repo-hint")?.textContent);
assert((q2("#new-source-hint")?.textContent ?? "").includes("One source per session"), "repo source: the single-source hint is shown", q2("#new-source-hint")?.textContent);
assert(q2("#new-files") !== null && q2("#new-allow-shell")?.checked === false, "repo source: the file flow stays and Run commands is still off by default");
type2(q2("#new-task"), "fix the repo");
type2(q2("#new-repo-url"), "https://example.com/o/r.git");
await wait(140);
assert(q2("#create-session")?.disabled === true, "repo consent: Create is disabled for a repository with an unticked Run commands");
assert(
  (q2("#new-shell-hint")?.textContent ?? "").includes("A repository is read through shell commands") &&
    (q2("#new-shell-hint")?.textContent ?? "").includes("tick Run commands to continue") &&
    (q2("#new-shell-hint")?.textContent ?? "").includes("clear the repository"),
  "repo consent: the hint explains the repository needs shell and asks for the tick",
  q2("#new-shell-hint")?.textContent,
);
assert((q2("#create-session")?.getAttribute("title") ?? "").includes("clear the repository"), "repo consent: the disabled Create title gives the reason", q2("#create-session")?.getAttribute("title"));
const repoBlockedMark = calls.length;
click2(q2("#create-session"));
await wait(160);
assert(sessionPosts(repoBlockedMark).length === 0, "repo consent: clicking the disabled Create posts no session");
q2("#new-task").dispatchEvent(
  new dom2.window.KeyboardEvent("keydown", {
    key: "Enter",
    ctrlKey: true,
    bubbles: true,
    cancelable: true,
  }),
);
await wait(160);
assert(sessionPosts(repoBlockedMark).length === 0, "repo consent: Ctrl+Enter with an unticked Run commands posts no session");
assert(
  (q2("#notice")?.textContent ?? "").includes("A repository is read through shell commands") &&
    (q2("#notice")?.textContent ?? "").includes("tick Run commands to continue"),
  "repo consent: a blocked submit explains the missing tick for the repository",
  q2("#notice")?.textContent,
);
assert(q2("#new-task") !== null && q2("#new-task")?.value === "fix the repo" && q2("#new-repo-url")?.value === "https://example.com/o/r.git", "repo consent: the blocked submit keeps the form state");
setCheckbox(q2("#new-allow-shell"), true);
await wait(90);
assert(q2("#create-session")?.disabled === false, "repo consent: ticking Run commands enables Create for the repository");
assert((q2("#new-shell-hint")?.textContent ?? "").includes("Run commands is on"), "repo consent: the ticked hint says shell is on for the repository", q2("#new-shell-hint")?.textContent);
const repoCreateMark = calls.length;
click2(q2("#create-session"));
await wait(350);
const repoPosts = sessionPosts(repoCreateMark);
assert(repoPosts.length === 1, "repo create: a session POST is sent after the tick");
const repoBody = JSON.parse(repoPosts[0]?.init?.body ?? "{}");
assert(repoBody.task === "fix the repo" && repoBody.allow_shell === true, "repo create: body carries the task and allow_shell:true", JSON.stringify(repoBody));
assert(
  Array.isArray(repoBody.sources) &&
    repoBody.sources.length === 1 &&
    repoBody.sources[0]?.kind === "git" &&
    repoBody.sources[0]?.url === "https://example.com/o/r.git",
  "repo create: sources holds one git entry with the typed URL",
  JSON.stringify(repoBody.sources ?? null),
);
assert(!("ref" in (repoBody.sources?.[0] ?? {})) && !("project_id" in repoBody), "repo create: a blank ref and project_id are omitted", JSON.stringify(repoBody));
assert(q2("#new-task") === null && q2("#new-repo-url") === null, "repo create: a 201 closes and clears the form");
assert(q2("#notice")?.textContent === "started fresh", "repo create: the start confirmation is shown", q2("#notice")?.textContent);

// With a ref: the git source carries `ref`; verify the body (a separate form/open).
await reset2([probeBase(), benchBase()]);
click2(q2("#new-session"));
await wait(200);
type2(q2("#new-task"), "tagged repo");
type2(q2("#new-repo-url"), "file:///tmp/repo.git");
type2(q2("#new-repo-ref"), "v1.2.3");
await wait(120);
setCheckbox(q2("#new-allow-shell"), true);
await wait(90);
const refCreateMark = calls.length;
click2(q2("#create-session"));
await wait(350);
const refBody = JSON.parse(sessionPosts(refCreateMark)[0]?.init?.body ?? "{}");
assert(
  refBody.sources?.[0]?.kind === "git" &&
    refBody.sources[0].url === "file:///tmp/repo.git" &&
    refBody.sources[0].ref === "v1.2.3",
  "repo create: a typed ref is sent on the git source",
  JSON.stringify(refBody.sources ?? null),
);

// 2. Source modes are mutually exclusive and clearing a source returns Run commands to off:
//    attaching files clears a repository/project; typing a repository clears files and project;
//    selecting a project clears the repository and files; clearing the project/URL resets the
//    tick when no other source remains.
await reset2([probeBase(), benchBase()]);
projectsList = [
  projectFixture("prj_1", "Alpha", "https://example.com/o/a.git", "main", "Do alpha"),
];
await loadProjectsFixture();
click2(q2("#new-session"));
await wait(220);
assert(q2("#new-project")?.value === "", "mode: the project select starts on No project");
pickFiles([fileOf("notes.md", fileTexts["notes.md"])]);
await wait(100);
assert(chipNames().join(",") === "notes.md", "mode: a file can be staged");
type2(q2("#new-repo-url"), "https://example.com/o/r.git");
await wait(140);
assert(q2("#new-files-list") === null, "mode: typing a repository clears the attached files", String(q2("#new-files-list")));
assert(q2("#new-project")?.value === "", "mode: typing a repository leaves the project select on No project");
assert(q2("#new-allow-shell")?.checked === false && q2("#create-session")?.disabled === true, "mode: switching from files to a repository still needs the tick");
type2(q2("#new-repo-url"), "");
await wait(140);
assert(q2("#create-session")?.disabled === false && q2("#new-allow-shell")?.checked === false, "mode: clearing the repository with no other source returns to off and enables Create");
selectProject("prj_1");
await wait(140);
assert(q2("#new-project")?.value === "prj_1", "mode: a project can be selected");
assert(q2("#new-repo-url")?.value === "", "mode: selecting a project clears the repository URL");
assert(q2("#create-session")?.disabled === true && q2("#new-allow-shell")?.checked === false, "mode: selecting a project does not tick Run commands");
assert((q2("#new-shell-hint")?.textContent ?? "").includes("A project clones its repository") && (q2("#new-shell-hint")?.textContent ?? "").includes("tick Run commands to continue"), "mode: the project hint asks for the tick", q2("#new-shell-hint")?.textContent);
setCheckbox(q2("#new-allow-shell"), true);
await wait(90);
assert(q2("#new-allow-shell")?.checked === true, "mode: the person can tick Run commands for a project");
selectProject("");
await wait(140);
assert(q2("#new-allow-shell")?.checked === false && q2("#new-allow-shell")?.disabled === false, "mode: clearing the project with no other source resets Run commands to off");
assert(q2("#create-session")?.disabled === false, "mode: after clearing the project Create is enabled again");
selectProject("prj_1");
await wait(120);
type2(q2("#new-repo-url"), "https://example.com/o/r.git");
await wait(140);
assert(q2("#new-project")?.value === "", "mode: typing a repository clears a selected project");
assert(q2("#new-repo-url")?.value === "https://example.com/o/r.git", "mode: the typed repository stays after clearing the project");
pickFiles([fileOf("notes.md", fileTexts["notes.md"])]);
await wait(140);
assert(q2("#new-repo-url")?.value === "", "mode: attaching files clears the repository URL");
assert(q2("#new-project")?.value === "", "mode: attaching files keeps the project select empty");
assert(chipNames().join(",") === "notes.md" && q2("#new-files-list") !== null, "mode: the attached file is staged after clearing the repository");

// 3. Project session: the select lists the saved projects; choosing one shows the project hint,
//    keeps Run commands unticked and sends `{project_id}` with no `sources`.
await reset2([probeBase(), benchBase()]);
projectsList = [
  projectFixture("prj_1", "Alpha", "https://example.com/o/a.git", "main", "Read the docs"),
  projectFixture("prj_2", "Beta", "file:///tmp/b.git", null, ""),
];
await loadProjectsFixture();
click2(q2("#new-session"));
await wait(240);
const projectOptions = [...(q2("#new-project")?.options ?? [])].map((option) => ({
  value: option.value,
  text: option.textContent,
}));
assert(projectOptions.length === 3, "project source: the select lists No project plus the two saved projects", JSON.stringify(projectOptions));
assert(projectOptions[0]?.value === "", "project source: the first option is the plain-session default");
assert(
  projectOptions[1]?.value === "prj_1" &&
    projectOptions[1]?.text.includes("Alpha") &&
    projectOptions[1]?.text.includes("https://example.com/o/a.git"),
  "project source: an option shows the project name and repository",
  JSON.stringify(projectOptions[1] ?? null),
);
selectProject("prj_1");
await wait(140);
assert((q2("#new-project-hint")?.textContent ?? "").includes("Alpha") && (q2("#new-project-hint")?.textContent ?? "").includes("/human/project.md"), "project source: the hint names the project and project.md", q2("#new-project-hint")?.textContent);
assert(q2("#new-repo-url")?.value === "" && q2("#create-session")?.disabled === true, "project source: no repository URL and Create waits for the tick");
type2(q2("#new-task"), "run the project");
setCheckbox(q2("#new-allow-shell"), true);
await wait(90);
const projectCreateMark = calls.length;
click2(q2("#create-session"));
await wait(350);
const projectBody = JSON.parse(sessionPosts(projectCreateMark)[0]?.init?.body ?? "{}");
assert(projectBody.project_id === "prj_1" && projectBody.allow_shell === true, "project create: body carries project_id and allow_shell:true", JSON.stringify(projectBody));
assert(!("sources" in projectBody), "project create: no sources key for a project session", JSON.stringify(projectBody));
assert(q2("#new-task") === null, "project create: a 201 closes the form");

// 4. Projects view: list cards (name, repo_url, ref, instructions excerpt, timestamps),
//    "Use for new session" selects the project and opens New, and selecting a session closes it.
await reset2([probeBase(), benchBase()]);
projectsList = [
  projectFixture("prj_1", "Alpha", "https://example.com/o/a.git", "main", "Read the docs carefully"),
  projectFixture("prj_2", "Beta", "file:///tmp/b.git", null, ""),
];
assert(q2("#projects-toggle") !== null && q2("#projects-toggle")?.textContent === "Projects", "projects: the sidebar has a Projects toggle", q2("#projects-toggle")?.textContent);
click2(q2("#projects-toggle"));
await wait(280);
assert(q2("#projects-view") !== null, "projects: the toggle opens #projects-view");
assert(q2("#projects-toggle")?.getAttribute("aria-pressed") === "true", "projects: the toggle is pressed while open");
assert(qa2("#projects .project-card").length === 2, "projects: the list renders both saved projects", String(qa2("#projects .project-card").length));
assert(q2("#project-0")?.getAttribute("data-id") === "prj_1" && q2("#project-0")?.getAttribute("data-name") === "Alpha", "projects: a card carries its id and name");
const alphaCard = q2("#project-0")?.textContent ?? "";
assert(
  alphaCard.includes("Alpha") &&
    alphaCard.includes("https://example.com/o/a.git") &&
    alphaCard.includes("ref main") &&
    alphaCard.includes("Read the docs carefully") &&
    alphaCard.includes("created 2026-12-21") &&
    alphaCard.includes("updated 2026-12-21"),
  "projects: a card shows name, repo URL, ref, instructions excerpt and timestamps",
  alphaCard,
);
const betaCard = q2("#project-1")?.textContent ?? "";
assert(betaCard.includes("Beta") && betaCard.includes("default branch") && betaCard.includes("No instructions"), "projects: a project without ref/instructions shows the defaults", betaCard);
assert(q2("#project-use-0") !== null && q2("#project-delete-0") !== null, "projects: each card has Use and Delete actions");
click2(q2("#project-use-0"));
await wait(260);
assert(q2("#projects-view") === null && q2("#new-task") !== null, "projects use: Use for new session opens the New form");
assert(q2("#new-project")?.value === "prj_1", "projects use: the project is selected in the New form", q2("#new-project")?.value);
assert(q2("#new-repo-url")?.value === "", "projects use: the repository URL is left empty for a project session");
assert(q2("#create-session")?.disabled === true && q2("#new-allow-shell")?.checked === false, "projects use: Use does not tick Run commands");
assert((q2("#new-project-hint")?.textContent ?? "").includes("Alpha"), "projects use: the project hint is shown", q2("#new-project-hint")?.textContent);
click2(q2("#projects-toggle"));
await wait(240);
assert(q2("#projects-view") !== null, "projects: reopening while the New form is open still shows the view");
click2(row2("probe"));
await wait(160);
assert(q2("#projects-view") === null, "projects: selecting a session closes the Projects view");

// 5. Projects create/delete: Save posts `{name, repo_url, ref?, instructions}`; the list reloads;
//    the form clears on success and is kept on error; Delete removes the record and reloads;
//    deleting the project selected in the New form clears that selection and resets Run commands.
await reset2([probeBase(), benchBase()]);
projectsList = [];
click2(q2("#projects-toggle"));
await wait(240);
assert(q2("#projects-empty") !== null && (q2("#projects-empty")?.textContent ?? "").includes("No projects yet"), "projects empty: the empty state is shown", q2("#projects-empty")?.textContent);
assert(q2("#projects-error") === null && q2("#projects-loading") === null, "projects empty: no error/loading line");
type2(q2("#project-name"), "Gamma");
type2(q2("#project-url"), "https://example.com/o/g.git");
type2(q2("#project-ref"), "dev");
type2(q2("#project-instructions"), "Do gamma");
const projectSaveMark = calls.length;
click2(q2("#project-save"));
await wait(320);
const saveCall = projectPosts(projectSaveMark)[0];
assert(saveCall !== undefined, "projects create: Save sends POST /api/projects");
assert(saveCall?.init?.headers?.Authorization === "Bearer devtoken", "projects create: the request carries the bearer token");
const saveBody = JSON.parse(saveCall?.init?.body ?? "{}");
assert(
  saveBody.name === "Gamma" &&
    saveBody.repo_url === "https://example.com/o/g.git" &&
    saveBody.ref === "dev" &&
    saveBody.instructions === "Do gamma",
  "projects create: the body carries name, repo_url, ref and instructions",
  JSON.stringify(saveBody),
);
assert(qa2("#projects .project-card").length === 1 && (q2("#project-0")?.textContent ?? "").includes("Gamma"), "projects create: the list reloads with the new project");
assert(q2("#notice")?.textContent === 'project "Gamma" created' && q2("#notice")?.classList.contains("ok") === true, "projects create: an ok notice announces the new project", q2("#notice")?.textContent);
assert(
  q2("#project-name")?.value === "" &&
    q2("#project-url")?.value === "" &&
    q2("#project-ref")?.value === "" &&
    q2("#project-instructions")?.value === "",
  "projects create: the form clears after success",
);
// Blank ref/instructions: ref is omitted and instructions defaults to "".
type2(q2("#project-name"), "Delta");
type2(q2("#project-url"), "file:///tmp/d.git");
click2(q2("#project-save"));
await wait(320);
const secondBody = JSON.parse(projectPosts(projectSaveMark).slice(-1)[0]?.init?.body ?? "{}");
assert(!("ref" in secondBody) && secondBody.instructions === "", "projects create: a blank ref is omitted and instructions default to empty", JSON.stringify(secondBody));
assert(qa2("#projects .project-card").length === 2, "projects create: the second project is listed");
// Error: keep the typed values and show the console's sentence; the list is unchanged.
projectCreateStatus = 400;
projectCreateError = { error: "repository URL must use https://, http:// or file://" };
type2(q2("#project-name"), "Bad");
type2(q2("#project-url"), "ssh://host/r.git");
const projectErrMark = calls.length;
click2(q2("#project-save"));
await wait(280);
assert(projectPosts(projectErrMark).length === 1, "projects create error: the create was attempted once");
assert(
  (q2("#notice")?.textContent ?? "").includes("HTTP 400") &&
    (q2("#notice")?.textContent ?? "").includes("repository URL must use https://, http:// or file://"),
  "projects create error: the console's sentence is shown with the status",
  q2("#notice")?.textContent,
);
assert(qa2("#projects .project-card").length === 2, "projects create error: no card is added on a failed create");
assert(q2("#project-name")?.value === "Bad" && q2("#project-url")?.value === "ssh://host/r.git", "projects create error: the form keeps the typed values");
projectCreateStatus = 201;
projectCreateError = { error: "invalid project" };
// Delete the first project (Gamma): DELETE then reload.
const firstProjectId = q2("#project-0")?.getAttribute("data-id") ?? "";
const projectDeleteMark = calls.length;
click2(q2("#project-delete-0"));
await wait(320);
const projectDeleteCalls = projectDeletes(projectDeleteMark);
assert(
  projectDeleteCalls.length === 1 && projectDeleteCalls[0]?.url === "/api/projects/" + firstProjectId,
  "projects delete: DELETE /api/projects/{id} uses the card's project id",
  JSON.stringify(projectDeleteCalls.map((call) => call.url)),
);
assert(projectDeleteCalls[0]?.init?.headers?.Authorization === "Bearer devtoken", "projects delete: the request carries the bearer token");
assert(qa2("#projects .project-card").length === 1 && (q2("#project-0")?.textContent ?? "").includes("Delta"), "projects delete: the list reloads without the deleted project");
assert(q2("#notice")?.textContent === 'project "Gamma" deleted' && q2("#notice")?.classList.contains("ok") === true, "projects delete: an ok notice announces the deletion", q2("#notice")?.textContent);
// Deleting the project selected in the New form clears that selection and its Run commands tick.
const remainingId = q2("#project-0")?.getAttribute("data-id") ?? "";
click2(q2("#new-session"));
await wait(220);
selectProject(remainingId);
await wait(120);
setCheckbox(q2("#new-allow-shell"), true);
await wait(90);
assert(q2("#new-project")?.value === remainingId && q2("#new-allow-shell")?.checked === true, "projects delete selected: the project is selected and ticked before deleting");
// The Projects view stayed open while the New form opened in the sidebar; delete from it.
const selectedDeleteMark = calls.length;
click2(q2("#project-delete-0"));
await wait(320);
assert(projectDeletes(selectedDeleteMark).length === 1, "projects delete selected: the selected project is deleted");
assert(q2("#projects-empty") !== null, "projects delete selected: the list is empty after deleting the last project", q2("#projects-empty")?.textContent);
click2(q2("#projects-close"));
await wait(140);
assert(q2("#new-project")?.value === "", "projects delete selected: the New form's project selection is cleared", q2("#new-project")?.value);
assert(q2("#new-allow-shell")?.checked === false && q2("#new-allow-shell")?.disabled === false, "projects delete selected: Run commands resets to off when the only source is cleared");
assert(q2("#create-session")?.disabled === false, "projects delete selected: Create is enabled again with no source");

// 5c. Projects loading state: a pending GET shows the loading line while the header and create
//     form stay usable; the list replaces it when the answer arrives.
await reset2([probeBase(), benchBase()]);
projectsList = [projectFixture("prj_l", "Loading", "file:///tmp/l.git", null, "")];
deferNextProjectsGet = true;
click2(q2("#projects-toggle"));
await wait(160);
assert(typeof releaseProjectsGet === "function", "projects loading: the GET is pending for the test");
assert(q2("#projects-loading") !== null && q2("#projects") === null && q2("#projects-empty") === null, "projects loading: a pending GET shows the loading line");
assert(q2("#projects-close") !== null && q2("#project-form") !== null, "projects loading: the header and create form stay usable");
releaseProjectsGet();
await wait(260);
assert(q2("#projects-loading") === null && qa2("#projects .project-card").length === 1, "projects loading: the list replaces the loading line");
assert((q2("#project-0")?.textContent ?? "").includes("Loading"), "projects loading: the loaded card is shown");

// 6. Projects error/refresh and 401 handling.
await reset2([probeBase(), benchBase()]);
projectsStatus = 500;
click2(q2("#projects-toggle"));
await wait(240);
assert(
  (q2("#projects-error")?.textContent ?? "").includes("HTTP 500") &&
    (q2("#projects-error")?.textContent ?? "").includes("projects unavailable"),
  "projects error: the error line names the status and the console's sentence",
  q2("#projects-error")?.textContent,
);
assert(q2("#projects-loading") === null && q2("#projects") === null, "projects error: no loading line or stale list is shown");
projectsStatus = 200;
projectsList = [projectFixture("prj_9", "Zeta", "file:///tmp/z.git", null, "")];
click2(q2("#projects-refresh"));
await wait(280);
assert(q2("#projects-error") === null && qa2("#projects .project-card").length === 1, "projects refresh: Refresh clears the error and loads the list");
assert((q2("#project-0")?.textContent ?? "").includes("Zeta"), "projects refresh: the refreshed card is shown");
unauthorized = true;
click2(q2("#projects-refresh"));
await wait(220);
assert(q2("#token-input") !== null, "projects 401: a 401 on a Projects request returns to the token form");
assert(dom2.window.sessionStorage.getItem("limesToken") === null, "projects 401: the stale token was removed");
unauthorized = false;
await connect2();
await wait(220);
assert(q2("#projects-view") === null && q2("#token-input") === null, "projects 401: reconnecting starts clean with the Projects view closed");

// 7. Git sources in the Files view: the Sources tab shows the repository title, URL, ref and
//    resolved commit, with no download button (the clone is in the seed, not downloadable).
await reset2([probeBase(), benchBase()]);
sourcesBySession.probe = [gitSource()];
click2(row2("probe"));
await wait(160);
click2(q2("#files-toggle"));
await wait(280);
assert(activeTab().join(",") === "files-tab-sources", "git source: a non-empty source list opens on Sources");
const gitRow = q2('#sources [data-source="src_git"]');
assert(gitRow !== null && gitRow?.getAttribute("data-kind") === "git", "git source: the row carries data-kind=git");
assert(gitRow?.getAttribute("data-url") === "https://example.com/o/r.git", "git source: the row exposes the repository URL");
assert(gitRow?.getAttribute("data-ref") === "main", "git source: the row exposes the requested ref");
assert(gitRow?.getAttribute("data-commit") === "b".repeat(40), "git source: the row exposes the resolved commit");
const gitText = gitRow?.textContent ?? "";
assert(
  gitText.includes("owner/repo") &&
    gitText.includes("https://example.com/o/r.git") &&
    gitText.includes("ref main") &&
    gitText.includes("commit " + "b".repeat(40)),
  "git source: the card shows title, URL, ref and commit",
  gitText,
);
assert(q2("#source-download-src_git") === null && gitRow?.querySelector("button") === null, "git source: there is no download button for a repository");

// 8. Patch export: `GET /api/sessions/{id}/export/patch` with the bearer header becomes a blob
//    download named `limes-<session>.patch`; a 404 is a notice and no download.
await reset2([probeBase(), benchBase()]);
patchBySession.probe = "diff --git a/notes.md b/notes.md\n--- a/notes.md\n+++ b/notes.md\n@@ -1 +1 @@\n-hello\n+hello world\n";
click2(row2("probe"));
await wait(160);
click2(q2("#files-toggle"));
await wait(280);
assert(q2("#export-patch") !== null && q2("#push-branch") !== null && q2("#push-branch-input") !== null, "repo actions: patch and push controls are in the Files view");
downloads.length = 0;
objectUrls.length = 0;
const patchMark = calls.length;
click2(q2("#export-patch"));
await wait(280);
const patchCall = patchGets(patchMark)[0];
assert(patchCall !== undefined, "export patch: Download patch GETs /export/patch");
assert(patchCall?.init?.headers?.Authorization === "Bearer devtoken", "export patch: the request carries the bearer token");
assert(!String(patchCall?.url).includes("devtoken"), "export patch: the token is never in the URL");
assert(downloads.length === 1 && downloads[0]?.download === "limes-probe.patch", "export patch: the blob downloads as limes-<session>.patch", JSON.stringify(downloads[0] ?? null));
assert(String(downloads[0]?.href ?? "").startsWith("blob:") && objectUrls.includes(downloads[0]?.href), "export patch: the anchor points at a blob object URL");
assert(q2("#notice")?.textContent === "", "export patch: success needs no notice", q2("#notice")?.textContent);
delete patchBySession.probe;
downloads.length = 0;
const patch404Mark = calls.length;
click2(q2("#export-patch"));
await wait(260);
assert(patchGets(patch404Mark).length === 1, "export patch 404: the request is sent");
assert(downloads.length === 0, "export patch 404: no download is started");
assert(
  (q2("#notice")?.textContent ?? "").includes("no patch to export yet") &&
    (q2("#notice")?.textContent ?? "").includes("no diff has been written for this session"),
  "export patch 404: a notice explains there is no diff yet",
  q2("#notice")?.textContent,
);

// 9. Push branch: default branch sends `{}` and gets `limes/<session>` back; a typed branch is
//    sent; success shows the branch + commit and clears the input; a failure keeps the input
//    and shows the API error. Push is disabled while running and for non-repo sessions.
await reset2([probeBase(), benchBase()], { probe: { running: false, status: "done", summary: "done" } });
sourcesBySession.probe = [gitSource()];
click2(row2("probe"));
await wait(160);
click2(q2("#files-toggle"));
await wait(280);
assert(q2("#push-branch")?.disabled === false && q2("#push-branch-input")?.disabled === false, "push: enabled for a finished repo session");
assert(q2("#push-branch-input")?.getAttribute("placeholder") === "limes/<session>", "push: the branch input's placeholder is limes/<session>", q2("#push-branch-input")?.getAttribute("placeholder"));
const pushDefaultMark = calls.length;
click2(q2("#push-branch"));
await wait(320);
const pushDefault = pushPosts(pushDefaultMark)[0];
assert(pushDefault?.url === "/api/sessions/probe/push" && pushDefault?.method === "POST", "push default: POST /api/sessions/{id}/push");
assert(pushDefault?.init?.headers?.Authorization === "Bearer devtoken" && pushDefault?.init?.headers?.["Content-Type"] === "application/json", "push default: the request carries the bearer token and JSON content type");
assert(pushDefault?.init?.body === "{}", "push default: a blank input sends an empty JSON object", pushDefault?.init?.body);
assert(
  q2("#notice")?.textContent === "pushed limes/probe at " + "a".repeat(40) &&
    q2("#notice")?.classList.contains("ok") === true,
  "push default: the ok notice names the pushed branch and commit",
  q2("#notice")?.textContent,
);
assert(q2("#push-branch-input")?.value === "", "push default: the branch input clears on success", q2("#push-branch-input")?.value);
type2(q2("#push-branch-input"), "feature/x");
await wait(60);
const pushCustomMark = calls.length;
click2(q2("#push-branch"));
await wait(320);
const pushCustom = pushPosts(pushCustomMark)[0];
assert(pushCustom?.init?.body === "{\"branch\":\"feature/x\"}", "push custom: the typed branch is sent", pushCustom?.init?.body);
assert(q2("#notice")?.textContent === "pushed feature/x at " + "a".repeat(40), "push custom: the notice names the custom branch and commit", q2("#notice")?.textContent);
assert(q2("#push-branch-input")?.value === "", "push custom: the input clears on success");
pushStatus = 409;
pushError = { error: 'push failed for branch "feature/y": remote rejected the update' };
type2(q2("#push-branch-input"), "feature/y");
await wait(60);
const pushErrMark = calls.length;
click2(q2("#push-branch"));
await wait(320);
assert(pushPosts(pushErrMark).length === 1, "push error: the push was attempted once");
assert(
  (q2("#notice")?.textContent ?? "").includes("HTTP 409") &&
    (q2("#notice")?.textContent ?? "").includes("remote rejected the update"),
  "push error: the notice shows the status and the API error",
  q2("#notice")?.textContent,
);
assert(q2("#push-branch-input")?.value === "feature/y", "push error: the typed branch is kept for a retry", q2("#push-branch-input")?.value);
assert(q2("#push-branch")?.disabled === false, "push error: the button is usable again after the failure");
pushStatus = 200;
pushError = { error: "push failed for branch" };

// Running repo session: push disabled with the stop-first explanation, no request on click.
await reset2([probeBase(), benchBase()]);
sourcesBySession.probe = [gitSource()];
click2(row2("probe"));
await wait(160);
click2(q2("#files-toggle"));
await wait(280);
assert(q2("#push-branch")?.disabled === true && q2("#push-branch-input")?.disabled === true, "push running: disabled while the session is running");
assert((q2("#push-branch")?.getAttribute("title") ?? "").includes("still running") && (q2("#push-branch")?.getAttribute("title") ?? "").includes("stop it before pushing"), "push running: the title explains to stop the session first", q2("#push-branch")?.getAttribute("title"));
const runningPushMark = calls.length;
click2(q2("#push-branch"));
await wait(160);
assert(pushPosts(runningPushMark).length === 0, "push running: a click sends no push request");

// Non-repo finished session: push disabled with the no-repository explanation.
await reset2([probeBase(), benchBase()], { probe: { running: false, status: "done" } });
sourcesBySession.probe = [];
click2(row2("probe"));
await wait(160);
click2(q2("#files-toggle"));
await wait(300);
assert(q2("#push-branch")?.disabled === true, "push non-repo: disabled when the session has no git source");
assert((q2("#push-branch")?.getAttribute("title") ?? "").includes("no git repository source"), "push non-repo: the title explains there is no repository", q2("#push-branch")?.getAttribute("title"));
const nonRepoPushMark = calls.length;
click2(q2("#push-branch"));
await wait(160);
assert(pushPosts(nonRepoPushMark).length === 0, "push non-repo: a click sends no push request");

// 10. Session detail project tag: matches a loaded project by id, falls back to the id when the
//     project is not loaded, opens the Projects view on click, and is absent without project_id.
await reset2([probeBase(), benchBase()], {
  probe: { running: false, status: "done", project_id: "prj_1" },
  bench: { running: false, status: "done", project_id: "prj_gone" },
});
projectsList = [projectFixture("prj_1", "Alpha", "https://example.com/o/a.git", "main", "")];
click2(q2("#projects-toggle"));
await wait(260);
click2(q2("#projects-close"));
await wait(120);
click2(row2("probe"));
await wait(200);
assert(q2("#project-tag") !== null, "project tag: shown when the session carries project_id");
assert((q2("#project-tag")?.textContent ?? "") === "project: Alpha", "project tag: matches the loaded project name", q2("#project-tag")?.textContent);
assert(q2("#project-tag")?.getAttribute("data-project-id") === "prj_1", "project tag: carries the project id");
click2(q2("#project-tag"));
await wait(260);
assert(q2("#projects-view") !== null && q2("#project-0") !== null, "project tag: clicking the tag opens the Projects view");
assert((q2("#project-0")?.textContent ?? "").includes("Alpha"), "project tag: the Projects view lists the project");
click2(q2("#projects-close"));
await wait(120);
click2(row2("bench"));
await wait(200);
assert((q2("#project-tag")?.textContent ?? "") === "project: prj_gone", "project tag: falls back to the project id when it is not loaded", q2("#project-tag")?.textContent);
await reset2([probeBase(), benchBase()]);
click2(row2("probe"));
await wait(160);
assert(q2("#project-tag") === null, "project tag: hidden for a session without project_id");

// 11. Files off: the repository/project source controls are hidden with the attach control and
//     the explanation is shown; the Projects view still lists records but "Use for new session"
//     is disabled because a project session needs the files capability.
await reset2([probeBase(), benchBase()], {}, { hostFiles: false });
projectsList = [projectFixture("prj_1", "Alpha", "https://example.com/o/a.git", "main", "")];
click2(q2("#new-session"));
await wait(180);
assert(
  q2("#new-files") === null &&
    q2("#new-repo-url") === null &&
    q2("#new-repo-ref") === null &&
    q2("#new-project") === null,
  "files off: the attach, repository and project controls are hidden",
);
assert(q2("#new-files-unavailable") !== null, "files off: the New form shows the capability explanation");
click2(q2("#cancel-new"));
await wait(100);
click2(q2("#projects-toggle"));
await wait(280);
assert(q2("#projects-view") !== null && qa2("#projects .project-card").length === 1, "files off: the Projects view still lists saved records");
assert(q2("#project-use-0")?.disabled === true, "files off: Use for new session is disabled");
assert(q2("#project-use-0")?.getAttribute("title") === UNAVAILABLE_FILES, "files off: the Use button's title explains the missing file capability", q2("#project-use-0")?.getAttribute("title"));
assert(q2("#project-delete-0")?.disabled === false, "files off: project records can still be deleted");


// ---------------------------------------------------------------------------------------
// ADR 0033 Phase 1: the person Tool proposals view. The fake now serves
// `GET /api/tool-proposals` and `POST /api/tool-proposals/{id}/{grant,reject,revoke}`; actions
// mutate `proposalsList` so the reload reflects the new status/scope/served facts, and the
// status switches simulate refusals. `reset2` clears the list, the switches and the deferral.
// ---------------------------------------------------------------------------------------
const tlId = (hex) => "tl_" + hex.repeat(24);
const proposalFixture = (overrides = {}) => ({
  id: tlId("a"),
  name: "word_count",
  version: "0.1.0",
  description: "Counts words in a text.",
  status: "pending",
  scope: "session",
  session_id: "probe",
  requested_permissions: { fs: { read: ["/data/input.txt"], write: [] } },
  validation: { ok: true },
  created_at: 1797812000,
  activated_at: null,
  revoked_at: null,
  served: false,
  ...overrides,
});
const proposalGets = (mark = 0) =>
  calls.slice(mark).filter((call) => call.method === "GET" && String(call.url) === "/api/tool-proposals");
const proposalActionCalls = (mark = 0) =>
  calls
    .slice(mark)
    .filter(
      (call) =>
        call.method === "POST" &&
        /^\/api\/tool-proposals\/[^/]+\/(grant|reject|revoke)$/.test(String(call.url)),
    );
const proposalIds = () =>
  qa2("#proposals .proposal-card").map((card) => card.getAttribute("data-id"));
const setProposalScope = (index, value) => {
  const select = q2("#proposal-scope-" + index);
  select.value = value;
  select.dispatchEvent(new dom2.window.Event("change", { bubbles: true }));
};

// 1. Opening, empty state, Freehand hint, counts, Refresh, Close. The view is separate from
//    the read-only Tools artifacts panel (and opening it sends no /api/tools request).
await reset2([probeBase(), benchBase()]);
assert(q2("#proposals-toggle") !== null && q2("#proposals-toggle")?.textContent === "Proposals", "proposals: the sidebar has a Proposals toggle", q2("#proposals-toggle")?.textContent);
assert(q2("#proposals-view") === null, "proposals: the view is closed before the toggle is clicked");
assert(q2("#tools-toggle") !== null && q2("#projects-toggle") !== null, "proposals: Tools and Projects toggles stay present");
const openPropMark = calls.length;
click2(q2("#proposals-toggle"));
await wait(240);
assert(q2("#proposals-view") !== null, "proposals: the toggle opens #proposals-view");
assert(q2("#proposals-toggle")?.getAttribute("aria-pressed") === "true", "proposals: the toggle is pressed while open");
assert(q2("#proposals-count")?.textContent === "0", "proposals: the count shows zero on an empty list", q2("#proposals-count")?.textContent);
assert(q2("#proposals-refresh") !== null && q2("#proposals-close") !== null, "proposals: the header has Refresh and Close");
assert(
  proposalGets(openPropMark).length === 1 &&
    proposalGets(openPropMark)[0]?.init?.headers?.Authorization === "Bearer devtoken",
  "proposals: opening sends one authenticated GET /api/tool-proposals",
  "gets=" + proposalGets(openPropMark).length,
);
const hintText = q2("#proposals-hint")?.textContent ?? "";
assert(
  hintText.includes("Model-proposed tools") &&
    hintText.includes("Pure-compute tools with no capability requests auto-activate") &&
    hintText.includes("capability grant") &&
    hintText.includes("not whether the abstraction is worth keeping") &&
    hintText.includes("No tool is selected or injected automatically"),
  "proposals hint: explains Freehand in UX terms (facts + capability grant, no quality verdict)",
  hintText,
);
const hintLower = hintText.toLowerCase();
assert(
  !hintLower.includes("recommend") && !hintLower.includes("approve this tool") && !hintLower.includes("best tool"),
  "proposals hint: no recommendation or quality-approval language",
  hintText,
);
assert(
  q2("#proposals-empty")?.textContent === "No tool proposals yet. A model in a builder session can propose one with limes_control/tool.propose.",
  "proposals empty: the empty state names where proposals come from",
  q2("#proposals-empty")?.textContent,
);
assert(q2("#proposals-loading") === null && q2("#proposals-error") === null && q2("#proposals") === null, "proposals empty: no loading line, error or list is shown");
const refreshPropMark = calls.length;
click2(q2("#proposals-refresh"));
await wait(220);
assert(proposalGets(refreshPropMark).length === 1, "proposals: Refresh sends GET /api/tool-proposals again");
assert(q2("#proposals-empty") !== null, "proposals: Refresh keeps the empty state");

// 2. Loading state: a pending GET shows the loading line while the header/hint/Close stay
//    usable; the answer replaces it.
await reset2([probeBase(), benchBase()]);
deferNextProposalsGet = true;
click2(q2("#proposals-toggle"));
await wait(150);
assert(typeof releaseProposalsGet === "function", "proposals loading: the list GET is pending for the test");
assert(q2("#proposals-loading") !== null && q2("#proposals") === null && q2("#proposals-empty") === null, "proposals loading: a pending GET shows the loading line");
assert(q2("#proposals-hint") !== null && q2("#proposals-close") !== null && q2("#proposals-count")?.textContent === "0", "proposals loading: the hint, Close and count stay visible");
releaseProposalsGet();
await wait(240);
assert(q2("#proposals-loading") === null && q2("#proposals-empty") !== null, "proposals loading: the empty state replaces the loading line");

// 3. Error state, Refresh recovery, and 401 on the list.
await reset2([probeBase(), benchBase()]);
proposalsStatus = 500;
click2(q2("#proposals-toggle"));
await wait(240);
assert(
  (q2("#proposals-error")?.textContent ?? "").includes("HTTP 500") &&
    (q2("#proposals-error")?.textContent ?? "").includes("tool proposals unavailable"),
  "proposals error: the error line names the status and the console's sentence",
  q2("#proposals-error")?.textContent,
);
assert(q2("#proposals-loading") === null && q2("#proposals") === null && q2("#proposals-empty") === null, "proposals error: no loading line, list or empty state is shown");
assert(q2("#proposals-hint") !== null, "proposals error: the Freehand hint stays visible");
proposalsStatus = 200;
proposalsList = [proposalFixture()];
click2(q2("#proposals-refresh"));
await wait(260);
assert(q2("#proposals-error") === null && proposalIds().join(",") === tlId("a"), "proposals refresh: Refresh clears the error and loads the list", proposalIds().join(","));
unauthorized = true;
click2(q2("#proposals-refresh"));
await wait(220);
assert(q2("#token-input") !== null, "proposals 401: a 401 on the list returns to the token form");
assert(dom2.window.sessionStorage.getItem("limesToken") === null, "proposals 401: the stale token was removed");
unauthorized = false;
await connect2();
await wait(220);
assert(q2("#proposals-view") === null && q2("#token-input") === null, "proposals 401: reconnecting starts clean with the view closed");

// 4. Pending card: all facts (name/version/description, status, session, compact requested
//    capabilities, validation, created time), a session-default scope select, optional reject
//    reason, Grant capabilities/Reject (no Revoke/served). Granting with the default sends
//    `{scope:"session"}`, reloads, and the active card shows Revoke + Served + activated time.
await reset2([probeBase(), benchBase()]);
proposalsList = [proposalFixture()];
click2(q2("#proposals-toggle"));
await wait(260);
assert(proposalIds().join(",") === tlId("a") && q2("#proposals-count")?.textContent === "1", "proposals: the pending proposal is listed", proposalIds().join(","));
const pendingCard = q2("#proposal-0");
assert(
  pendingCard?.getAttribute("data-status") === "pending" &&
    pendingCard?.getAttribute("data-name") === "word_count",
  "proposals: a card carries data-status and data-name",
);
assert(q2("#proposal-status-0")?.textContent === "pending", "pending card: status is pending", q2("#proposal-status-0")?.textContent);
const pendingText = pendingCard?.textContent ?? "";
assert(
  pendingText.includes("word_count") &&
    pendingText.includes("v0.1.0") &&
    pendingText.includes("Counts words in a text."),
  "pending card: shows name, version and description",
  pendingText,
);
assert((q2("#proposal-session-0")?.textContent ?? "").includes("probe"), "pending card: shows the proposing session", q2("#proposal-session-0")?.textContent);
const pendingPerms = q2("#proposal-permissions-0")?.textContent ?? "";
assert(
  pendingPerms.includes("fs") && pendingPerms.includes("read") && pendingPerms.includes("/data/input.txt") && !pendingPerms.includes("[object Object]"),
  "pending card: requested capabilities are compact JSON, never [object Object]",
  pendingPerms,
);
assert(q2("#proposal-validation-0")?.textContent === "validation recorded", "pending card: validation presence is a fact", q2("#proposal-validation-0")?.textContent);
assert((pendingCard?.textContent ?? "").includes("created 2026-12-21 00:13 UTC"), "pending card: the created time is formatted", pendingCard?.textContent);
assert(q2("#proposal-scope-0")?.tagName === "SELECT", "pending card: #proposal-scope is a select");
assert([...(q2("#proposal-scope-0")?.options ?? [])].map((option) => option.value).join(",") === "session,shared", "pending card: session and shared grant scopes are offered when a session exists");
assert(q2("#proposal-scope-0")?.value === "session", "pending card: the grant scope defaults to session when the proposal names a session");
assert(q2("#proposal-reason-0") !== null && (q2("#proposal-reason-0")?.getAttribute("placeholder") ?? "").includes("reason"), "pending card: an optional reject reason input is shown");
assert(q2("#proposal-grant-0")?.textContent === "Grant capabilities", "pending card: the grant action is labelled Grant capabilities", q2("#proposal-grant-0")?.textContent);
assert(q2("#proposal-reject-0")?.textContent === "Reject", "pending card: the reject action is labelled Reject");
assert(q2("#proposal-revoke-0") === null && q2("#proposal-served-0") === null && q2("#proposal-scope-label-0") === null, "pending card: no Revoke, served fact or read-only scope label");
assert(q2("#proposal-grant-0")?.disabled === false && q2("#proposal-reject-0")?.disabled === false, "pending card: the actions are enabled");
const grantSessionMark = calls.length;
click2(q2("#proposal-grant-0"));
await wait(380);
const grantSessionCall = proposalActionCalls(grantSessionMark)[0];
assert(grantSessionCall !== undefined && grantSessionCall?.url === "/api/tool-proposals/" + tlId("a") + "/grant", "grant: clicking Grant capabilities POSTs to /grant");
assert(grantSessionCall?.init?.headers?.Authorization === "Bearer devtoken" && grantSessionCall?.init?.headers?.["Content-Type"] === "application/json", "grant: the request carries the bearer token and JSON content type");
assert(JSON.parse(grantSessionCall?.init?.body ?? "{}").scope === "session", "grant default: the body sends the default session scope", grantSessionCall?.init?.body);
assert(proposalGets(grantSessionMark).length >= 1, "grant: the list is reloaded after success");
assert(
  q2("#notice")?.textContent === "granted capabilities for word_count v0.1.0 (session scope)" &&
    q2("#notice")?.classList.contains("ok") === true,
  "grant: an ok notice names the tool and the granted scope",
  q2("#notice")?.textContent,
);
assert(q2("#proposal-status-0")?.textContent === "active", "grant: the reloaded card is active", q2("#proposal-status-0")?.textContent);
assert(
  q2("#proposal-revoke-0") !== null &&
    q2("#proposal-grant-0") === null &&
    q2("#proposal-reject-0") === null &&
    q2("#proposal-scope-0") === null &&
    q2("#proposal-reason-0") === null,
  "active card: only Revoke; the pending controls are gone",
);
assert(q2("#proposal-served-0")?.textContent === "Served", "active served: shows Served", q2("#proposal-served-0")?.textContent);
assert(q2("#proposal-scope-label-0")?.textContent === "scope: session probe", "active card: shows the granted scope and session", q2("#proposal-scope-label-0")?.textContent);
assert((q2("#proposal-times-0")?.textContent ?? "").includes("activated 2026-12-21 00:21 UTC"), "active card: shows the activated time", q2("#proposal-times-0")?.textContent);

// 5. Shared scope: a no-session proposal only offers shared and defaults to it; a session
//    proposal can be explicitly granted shared. Both send the chosen scope and reload.
await reset2([probeBase(), benchBase()]);
proposalsList = [
  proposalFixture({
    id: tlId("b"),
    name: "shared_tool",
    session_id: "probe",
    scope: "session",
    requested_permissions: { net: { connect: ["api.example.com:443"] } },
  }),
  proposalFixture({
    id: tlId("c"),
    name: "no_session",
    session_id: null,
    scope: "shared",
    requested_permissions: {},
  }),
];
click2(q2("#proposals-toggle"));
await wait(260);
assert(proposalIds().join(",") === tlId("b") + "," + tlId("c") && q2("#proposals-count")?.textContent === "2", "proposals: both proposals are listed, in API order", proposalIds().join(","));
assert([...(q2("#proposal-scope-0")?.options ?? [])].map((option) => option.value).join(",") === "session,shared", "shared scope: a session proposal offers session and shared");
assert(q2("#proposal-scope-0")?.value === "session", "shared scope: a session proposal defaults to session");
assert([...(q2("#proposal-scope-1")?.options ?? [])].map((option) => option.value).join(",") === "shared", "shared scope: a proposal without a session offers only shared");
assert(q2("#proposal-scope-1")?.value === "shared", "shared scope: a proposal without a session defaults to shared");
assert(q2("#proposal-session-1")?.textContent === "no proposing session", "shared scope: shows that there is no proposing session", q2("#proposal-session-1")?.textContent);
assert(q2("#proposal-permissions-1")?.textContent === "none (pure compute)", "pure compute: empty permissions read none (pure compute)", q2("#proposal-permissions-1")?.textContent);
const netPerms = q2("#proposal-permissions-0")?.textContent ?? "";
assert(netPerms.includes("api.example.com:443") && netPerms.includes("net") && !netPerms.includes("[object Object]"), "permissions: a network request is shown as compact JSON", netPerms);
setProposalScope(0, "shared");
type2(q2("#proposal-reason-1"), "keep across reloads");
await wait(80);
assert(q2("#proposal-scope-0")?.value === "shared", "shared scope: choosing shared updates the select");
// Refresh carries drafts by proposal id: card 0's chosen scope and card 1's typed reason stay
// with their cards, and new rows would start from defaults.
click2(q2("#proposals-refresh"));
await wait(280);
assert(q2("#proposal-scope-0")?.value === "shared", "proposals refresh: a chosen grant scope survives Refresh by proposal id", q2("#proposal-scope-0")?.value);
assert(q2("#proposal-reason-1")?.value === "keep across reloads", "proposals refresh: a typed reject reason survives Refresh by proposal id", q2("#proposal-reason-1")?.value);
const grantSharedMark = calls.length;
click2(q2("#proposal-grant-0"));
await wait(380);
const grantSharedCall = proposalActionCalls(grantSharedMark).find((call) => call.url === "/api/tool-proposals/" + tlId("b") + "/grant");
assert(JSON.parse(grantSharedCall?.init?.body ?? "{}").scope === "shared", "grant shared: the chosen shared scope is sent", grantSharedCall?.init?.body);
assert(q2("#proposal-reason-1")?.value === "keep across reloads", "grant reload: another pending card's typed reason is carried by proposal id", q2("#proposal-reason-1")?.value);
assert(q2("#proposal-status-1")?.textContent === "pending", "grant reload: the other card stays pending");
assert(q2("#notice")?.textContent === "granted capabilities for shared_tool v0.1.0 (shared scope)", "grant shared: the notice says shared scope", q2("#notice")?.textContent);
assert(q2("#proposal-status-0")?.textContent === "active" && q2("#proposal-scope-label-0")?.textContent === "scope: shared", "grant shared: the reloaded card is active and shared");
const grantNoSessionMark = calls.length;
click2(q2("#proposal-grant-1"));
await wait(380);
const grantNoSessionCall = proposalActionCalls(grantNoSessionMark).find((call) => call.url === "/api/tool-proposals/" + tlId("c") + "/grant");
assert(JSON.parse(grantNoSessionCall?.init?.body ?? "{}").scope === "shared", "grant no-session: a proposal without a session is granted shared", grantNoSessionCall?.init?.body);
assert(q2("#notice")?.textContent === "granted capabilities for no_session v0.1.0 (shared scope)", "grant no-session: the notice says shared scope", q2("#notice")?.textContent);
assert(q2("#proposal-status-1")?.textContent === "active", "grant no-session: the reloaded card is active");

// 6. Reject: a typed reason is sent; a blank reason sends {}; rejected cards are read-only
//    (status, facts, no actions); an error keeps the typed reason and does not reload.
await reset2([probeBase(), benchBase()]);
proposalsList = [
  proposalFixture({ id: tlId("d"), name: "reject_reason" }),
  proposalFixture({ id: tlId("e"), name: "reject_empty" }),
];
click2(q2("#proposals-toggle"));
await wait(260);
type2(q2("#proposal-reason-0"), "duplicate of an existing tool");
await wait(80);
const rejectReasonMark = calls.length;
click2(q2("#proposal-reject-0"));
await wait(380);
const rejectReasonCall = proposalActionCalls(rejectReasonMark)[0];
assert(rejectReasonCall !== undefined && rejectReasonCall?.url === "/api/tool-proposals/" + tlId("d") + "/reject", "reject: clicking Reject POSTs to /reject");
assert(rejectReasonCall?.init?.headers?.Authorization === "Bearer devtoken", "reject: the request carries the bearer token");
assert(JSON.parse(rejectReasonCall?.init?.body ?? "{}").reason === "duplicate of an existing tool", "reject: the typed reason is sent", rejectReasonCall?.init?.body);
assert(proposalGets(rejectReasonMark).length >= 1, "reject: the list is reloaded after success");
assert(q2("#notice")?.textContent === "rejected reject_reason v0.1.0" && q2("#notice")?.classList.contains("ok") === true, "reject: an ok notice names the rejected tool", q2("#notice")?.textContent);
assert(q2("#proposal-status-0")?.textContent === "rejected", "reject: the reloaded card is rejected");
assert(
  q2("#proposal-grant-0") === null &&
    q2("#proposal-reject-0") === null &&
    q2("#proposal-scope-0") === null &&
    q2("#proposal-reason-0") === null &&
    q2("#proposal-revoke-0") === null &&
    q2("#proposal-served-0") === null,
  "rejected card: read-only, no actions or pending controls",
);
assert(q2("#proposal-scope-label-0")?.textContent === "scope: session probe", "rejected card: shows the recorded scope and session", q2("#proposal-scope-label-0")?.textContent);
const rejectEmptyMark = calls.length;
click2(q2("#proposal-reject-1"));
await wait(380);
const rejectEmptyCall = proposalActionCalls(rejectEmptyMark).find((call) => call.url === "/api/tool-proposals/" + tlId("e") + "/reject");
assert(rejectEmptyCall?.init?.body === "{}", "reject: a blank reason sends an empty object", rejectEmptyCall?.init?.body);
assert(q2("#notice")?.textContent === "rejected reject_empty v0.1.0", "reject blank: the notice names the rejected tool", q2("#notice")?.textContent);
assert(q2("#proposal-status-1")?.textContent === "rejected", "reject blank: the reloaded card is rejected");
// Reject failure: the reason and the card stay; no reload happens on error.
proposalsList = [proposalFixture({ id: tlId("f"), name: "reject_fail" })];
click2(q2("#proposals-refresh"));
await wait(260);
type2(q2("#proposal-reason-0"), "keep this reason");
await wait(80);
proposalRejectStatus = 409;
proposalRejectError = {
  error:
    'tool "' +
    tlId("f") +
    '" is not pending (status "active"); only a pending tool can be rejected',
};
const rejectFailMark = calls.length;
click2(q2("#proposal-reject-0"));
await wait(340);
assert(
  (q2("#notice")?.textContent ?? "").includes("could not reject the proposal (HTTP 409)") &&
    (q2("#notice")?.textContent ?? "").includes("only a pending tool can be rejected"),
  "reject error: the notice shows the status and the API error",
  q2("#notice")?.textContent,
);
assert(proposalGets(rejectFailMark).length === 0, "reject error: the list is not reloaded, so the typed reason stays");
assert(q2("#proposal-status-0")?.textContent === "pending", "reject error: the card stays pending");
assert(q2("#proposal-reason-0")?.value === "keep this reason", "reject error: the typed reason is kept", q2("#proposal-reason-0")?.value);
assert(q2("#proposal-reject-0")?.disabled === false && q2("#proposal-grant-0")?.disabled === false, "reject error: the actions are usable again");
proposalRejectStatus = 200;

// 7. Active cards: Served vs Not served + setup hint; Revoke sends {} and reloads; a grant
//    error keeps the chosen scope and typed reason and does not reload; a revoke error keeps
//    the active card usable; a successful retry works.
await reset2([probeBase(), benchBase()]);
proposalsList = [
  proposalFixture({
    id: tlId("a"),
    name: "grant_fail",
    requested_permissions: { fs: { read: ["/data/a"] } },
  }),
  proposalFixture({
    id: tlId("b"),
    name: "active_served",
    status: "active",
    scope: "session",
    session_id: "probe",
    requested_permissions: {},
    activated_at: 1797812500,
    served: true,
  }),
  proposalFixture({
    id: tlId("c"),
    name: "active_unserved",
    status: "active",
    scope: "shared",
    session_id: "probe",
    requested_permissions: { net: { connect: ["h:1"] } },
    activated_at: 1797812500,
    served: false,
  }),
];
click2(q2("#proposals-toggle"));
await wait(280);
assert(qa2("#proposals .proposal-card").length === 3 && q2("#proposals-count")?.textContent === "3", "active cards: all three rows are listed", q2("#proposals-count")?.textContent);
assert(q2("#proposal-status-1")?.textContent === "active", "active card: status is active");
assert(q2("#proposal-served-1")?.textContent === "Served", "active served: shows Served", q2("#proposal-served-1")?.textContent);
assert(
  q2("#proposal-revoke-1") !== null &&
    q2("#proposal-grant-1") === null &&
    q2("#proposal-reject-1") === null &&
    q2("#proposal-scope-1") === null &&
    q2("#proposal-reason-1") === null,
  "active served: Revoke only, no pending controls",
);
assert(q2("#proposal-scope-label-1")?.textContent === "scope: session probe", "active served: shows the granted scope and session", q2("#proposal-scope-label-1")?.textContent);
assert(q2("#proposal-status-2")?.textContent === "active", "active unserved: status is active");
assert(
  q2("#proposal-served-2")?.textContent === "Not served: start the toolhost from the Toolhost view",
  "active not served: shows the not-served fact and the setup hint",
  q2("#proposal-served-2")?.textContent,
);
assert(q2("#proposal-revoke-2") !== null, "active not served: Revoke is still offered");
assert(q2("#proposal-permissions-2")?.textContent.includes("h:1"), "active unserved: requested capabilities stay visible", q2("#proposal-permissions-2")?.textContent);
// Grant error: chosen scope + typed reason stay; no reload; retry reuses them.
setProposalScope(0, "shared");
type2(q2("#proposal-reason-0"), "hold on");
await wait(80);
proposalGrantStatus = 500;
proposalGrantError = { error: "could not grant the tool: SQLite is busy" };
const grantErrMark = calls.length;
click2(q2("#proposal-grant-0"));
await wait(340);
assert(
  (q2("#notice")?.textContent ?? "").includes("could not grant capabilities (HTTP 500)") &&
    (q2("#notice")?.textContent ?? "").includes("SQLite is busy"),
  "grant error: the notice shows the status and the API error",
  q2("#notice")?.textContent,
);
assert(proposalGets(grantErrMark).length === 0, "grant error: the list is not reloaded, so the drafts stay");
assert(q2("#proposal-status-0")?.textContent === "pending", "grant error: the card stays pending");
assert(q2("#proposal-scope-0")?.value === "shared", "grant error: the chosen scope is kept", q2("#proposal-scope-0")?.value);
assert(q2("#proposal-reason-0")?.value === "hold on", "grant error: the typed reason is kept", q2("#proposal-reason-0")?.value);
assert(q2("#proposal-grant-0")?.disabled === false && q2("#proposal-reject-0")?.disabled === false, "grant error: the actions are usable again");
proposalGrantStatus = 200;
const grantRetryMark = calls.length;
click2(q2("#proposal-grant-0"));
await wait(380);
const grantRetryCall = proposalActionCalls(grantRetryMark).find((call) => call.url === "/api/tool-proposals/" + tlId("a") + "/grant");
assert(JSON.parse(grantRetryCall?.init?.body ?? "{}").scope === "shared", "grant retry: reuses the kept shared scope", grantRetryCall?.init?.body);
assert(q2("#proposal-status-0")?.textContent === "active" && q2("#proposal-scope-label-0")?.textContent === "scope: shared", "grant retry: the card activates with the shared scope");
// Revoke error keeps the active card; retry sends {} and reloads to revoked.
proposalRevokeStatus = 500;
proposalRevokeError = { error: "could not remove the active tool: disk full" };
const revokeErrMark = calls.length;
click2(q2("#proposal-revoke-1"));
await wait(340);
assert(
  (q2("#notice")?.textContent ?? "").includes("could not revoke the tool (HTTP 500)") &&
    (q2("#notice")?.textContent ?? "").includes("disk full"),
  "revoke error: the notice shows the status and the API error",
  q2("#notice")?.textContent,
);
assert(proposalGets(revokeErrMark).length === 0, "revoke error: the list is not reloaded");
assert(q2("#proposal-status-1")?.textContent === "active", "revoke error: the card stays active");
assert(q2("#proposal-revoke-1")?.disabled === false, "revoke error: the button is usable again");
assert(q2("#proposal-served-1")?.textContent === "Served", "revoke error: the served fact stays");
proposalRevokeStatus = 200;
const revokeMark = calls.length;
click2(q2("#proposal-revoke-1"));
await wait(380);
const revokeCall = proposalActionCalls(revokeMark).find((call) => call.url === "/api/tool-proposals/" + tlId("b") + "/revoke");
assert(revokeCall !== undefined && revokeCall?.init?.body === "{}", "revoke: sends an empty object body", revokeCall?.init?.body);
assert(revokeCall?.init?.headers?.Authorization === "Bearer devtoken", "revoke: the request carries the bearer token");
assert(proposalGets(revokeMark).length >= 1, "revoke: the list is reloaded after success");
assert(q2("#notice")?.textContent === "revoked active_served v0.1.0" && q2("#notice")?.classList.contains("ok") === true, "revoke: an ok notice names the revoked tool", q2("#notice")?.textContent);
assert(q2("#proposal-status-1")?.textContent === "revoked", "revoke: the reloaded card is revoked");
assert(
  q2("#proposal-revoke-1") === null &&
    q2("#proposal-grant-1") === null &&
    q2("#proposal-reject-1") === null &&
    q2("#proposal-served-1") === null &&
    q2("#proposal-scope-1") === null,
  "revoked card: read-only, no actions or served fact",
);
assert(q2("#proposal-scope-label-1")?.textContent === "scope: session probe", "revoked card: shows the recorded scope and session", q2("#proposal-scope-label-1")?.textContent);
const revokedTimes = q2("#proposal-times-1")?.textContent ?? "";
assert(
  revokedTimes.includes("activated 2026-12-21 00:21 UTC") && revokedTimes.includes("revoked 2026-12-21 00:23 UTC"),
  "revoked card: shows the activated and revoked times",
  revokedTimes,
);

// 7b. While an action is in flight the acting card's controls (and Refresh) are disabled and
//     the button says what it is doing; the result applies when the request completes.
await reset2([probeBase(), benchBase()]);
proposalsList = [proposalFixture()];
deferNextProposalAction = true;
click2(q2("#proposals-toggle"));
await wait(260);
const inflightMark = calls.length;
click2(q2("#proposal-grant-0"));
await wait(160);
assert(typeof releaseProposalAction === "function", "proposal in-flight: the action request is pending for the test");
assert(proposalActionCalls(inflightMark).length === 1, "proposal in-flight: the action was sent once");
assert(q2("#proposal-grant-0")?.disabled === true && q2("#proposal-reject-0")?.disabled === true, "proposal in-flight: the action buttons are disabled");
assert(q2("#proposal-scope-0")?.disabled === true && q2("#proposal-reason-0")?.disabled === true, "proposal in-flight: the scope select and reject reason input are disabled");
assert(q2("#proposal-grant-0")?.textContent === "Granting…", "proposal in-flight: the acting button says Granting…", q2("#proposal-grant-0")?.textContent);
assert(q2("#proposal-reject-0")?.textContent === "Reject", "proposal in-flight: the other action keeps its label", q2("#proposal-reject-0")?.textContent);
assert(q2("#proposals-refresh")?.disabled === true, "proposal in-flight: Refresh is disabled while the action runs");
releaseProposalAction();
await wait(400);
assert(q2("#proposal-status-0")?.textContent === "active", "proposal in-flight: the card activates when the action completes");
assert(q2("#proposal-grant-0") === null && q2("#proposal-revoke-0")?.disabled === false, "proposal in-flight: the controls return to their active-card state");

// 8. A 401 during an action returns to the token form; reconnecting starts with the view
//    closed and no stale list/in-flight state.
await reset2([probeBase(), benchBase()]);
proposalsList = [proposalFixture()];
click2(q2("#proposals-toggle"));
await wait(260);
unauthorized = true;
click2(q2("#proposal-grant-0"));
await wait(280);
assert(q2("#token-input") !== null, "proposals 401 on action: returns to the token form");
assert(dom2.window.sessionStorage.getItem("limesToken") === null, "proposals 401 on action: the stale token was removed");
unauthorized = false;
await connect2();
await wait(220);
assert(q2("#proposals-view") === null, "proposals 401 on action: reconnecting starts with the view closed");

// 9. View switching: Proposals shares the right pane with Tools, Projects and Files; opening
//    it closes the others and vice versa, selecting a session closes it, and Close unpresses
//    the toggle. The read-only Tools artifacts view is untouched.
await reset2([probeBase(), benchBase()]);
proposalsList = [proposalFixture()];
click2(q2("#tools-toggle"));
await wait(200);
assert(q2("#tools-view") !== null, "proposals switch: the Tools artifacts view opens");
const toolsViewMark = calls.length;
click2(q2("#proposals-toggle"));
await wait(260);
assert(q2("#proposals-view") !== null && q2("#tools-view") === null, "proposals switch: opening Proposals closes the Tools artifacts view");
assert(q2("#tools-toggle")?.getAttribute("aria-pressed") !== "true", "proposals switch: the Tools toggle is unpressed");
assert(calls.slice(toolsViewMark).filter((call) => call.url === "/api/tools").length === 0, "proposals switch: opening Proposals does not touch the Tools artifacts endpoint");
click2(q2("#projects-toggle"));
await wait(260);
assert(q2("#projects-view") !== null && q2("#proposals-view") === null, "proposals switch: opening Projects closes Proposals");
click2(q2("#projects-close"));
await wait(100);
click2(q2("#proposals-toggle"));
await wait(260);
assert(q2("#proposals-view") !== null, "proposals switch: Proposals opens from the sidebar");
click2(row2("probe"));
await wait(180);
assert(q2("#proposals-view") === null && q2(".pane h2") !== null, "proposals switch: selecting a session closes Proposals and shows its detail");
click2(q2("#files-toggle"));
await wait(260);
assert(q2("#files-view") !== null, "proposals switch: the Files view opens for the selected session");
click2(q2("#proposals-toggle"));
await wait(260);
assert(q2("#proposals-view") !== null && q2("#files-view") === null, "proposals switch: opening Proposals closes the Files view");
click2(q2("#tools-toggle"));
await wait(220);
assert(q2("#tools-view") !== null && q2("#proposals-view") === null, "proposals switch: opening Tools closes Proposals");
click2(q2("#tools-toggle"));
await wait(100);
click2(q2("#proposals-toggle"));
await wait(260);
assert(q2("#proposals-view") !== null, "proposals switch: Proposals reopens");
click2(q2("#proposals-close"));
await wait(120);
assert(q2("#proposals-view") === null && q2("#proposals-toggle")?.getAttribute("aria-pressed") === "false", "proposals switch: Close closes the view and unpresses the toggle");
assert(q2("#sessions") !== null && q2("#proposals-toggle") !== null, "proposals switch: the session list and Proposals toggle stay in the sidebar");

// 10. Background polling never resets the view or the drafts: with a running session selected
//     the events poll repaints the page; the chosen grant scope, the typed reject reason and
//     the view survive, and the proposal list is not refetched by polling.
await reset2([probeBase(), benchBase()]);
proposalsList = [proposalFixture()];
click2(row2("probe"));
await wait(180);
click2(q2("#proposals-toggle"));
await wait(260);
assert(q2("#proposals-view") !== null && proposalIds().join(",") === tlId("a"), "proposals poll: the view is open with the pending card");
setProposalScope(0, "shared");
type2(q2("#proposal-reason-0"), "hold on while polling");
await wait(80);
const pollGetsBefore = proposalGets().length;
const pollMark = calls.length;
await wait(2300);
assert(q2("#proposals-view") !== null, "proposals poll: the view stays open through background polling");
assert(q2("#proposal-scope-0")?.value === "shared", "proposals poll: the chosen grant scope survives the repaint", q2("#proposal-scope-0")?.value);
assert(q2("#proposal-reason-0")?.value === "hold on while polling", "proposals poll: the typed reject reason survives the repaint", q2("#proposal-reason-0")?.value);
assert(proposalGets(pollMark).length === 0 && proposalGets().length === pollGetsBefore, "proposals poll: polling never refetches the proposal list", "before=" + pollGetsBefore + " now=" + proposalGets().length);
assert(calls.slice(pollMark).some((call) => /\/events\?since=/.test(String(call.url))), "proposals poll: the session events poll ran during the wait");
assert(q2("#proposal-grant-0")?.disabled === false, "proposals poll: the action stays usable after the repaint");

// 11. Pending grants are discoverable while Proposals is closed: the list poll refreshes a
//     sidebar badge and aria-label; opening the view hides the badge, refreshes the toolhost
//     state before reading the list, and a grant that removes the last pending card clears the
//     badge when the view closes.
await reset2([probeBase()]);
proposalsList = [proposalFixture()];
await wait(5300);
assert(
  q2("#proposals-pending")?.textContent === "1" &&
    q2("#proposals-toggle")?.getAttribute("aria-label") === "Proposals (1 pending)" &&
    (q2("#proposals-toggle")?.textContent ?? "").includes("Proposals"),
  "proposals badge: a pending card found by the background poll shows the sidebar badge and count",
  q2("#proposals-toggle")?.textContent,
);
const badgeOpenMark = calls.length;
click2(q2("#proposals-toggle"));
await wait(320);
const badgeOpenCalls = calls.slice(badgeOpenMark);
const toolhostOpenIndex = badgeOpenCalls.findIndex(
  (call) => call.method === "GET" && call.url === "/api/toolhost",
);
const proposalsOpenIndex = badgeOpenCalls.findIndex(
  (call) => call.method === "GET" && call.url === "/api/tool-proposals",
);
assert(
  q2("#proposals-view") !== null &&
    q2("#proposals-pending") === null &&
    q2("#proposals-toggle")?.getAttribute("aria-label") === "Proposals" &&
    toolhostOpenIndex >= 0 &&
    proposalsOpenIndex > toolhostOpenIndex,
  "proposals badge: opening the view hides the badge and refreshes toolhost state before the list",
  JSON.stringify(badgeOpenCalls.map((call) => call.method + " " + call.url)),
);
const badgeGrantMark = calls.length;
click2(q2("#proposal-grant-0"));
await wait(360);
assert(
  proposalActionCalls(badgeGrantMark).length === 1 &&
    proposalGets(badgeGrantMark).length === 1,
  "proposals badge: granting reloads the list and updates the pending count",
);
click2(q2("#proposals-close"));
await wait(160);
assert(
  q2("#proposals-pending") === null &&
    q2("#proposals-toggle")?.getAttribute("aria-label") === "Proposals",
  "proposals badge: closing after granting the last pending card leaves no badge",
  q2("#proposals-toggle")?.textContent,
);
// 12. In-view Refresh refreshes toolhost state before reloading the list, so an active
//     card's served fact updates while Proposals stays open (the fake derives served from
//     toolhostState only when proposalServedFromToolhost is set).
await reset2([probeBase()]);
proposalServedFromToolhost = true;
proposalsList = [
  proposalFixture({
    status: "active",
    activated_at: 1797812100,
    served: false,
  }),
];
toolhostState = managedToolhost("stopped");
click2(q2("#proposals-toggle"));
await wait(300);
assert(
  q2("#proposal-served-0")?.textContent?.startsWith("Not served") === true,
  "proposals served refresh: the active card starts unserved while the toolhost is stopped",
  q2("#proposal-served-0")?.textContent,
);
toolhostState = managedToolhost("running");
const servedRefreshMark = calls.length;
click2(q2("#proposals-refresh"));
await wait(340);
const servedRefreshCalls = calls.slice(servedRefreshMark);
const servedToolhostIndex = servedRefreshCalls.findIndex(
  (call) => call.method === "GET" && call.url === "/api/toolhost",
);
const servedListIndex = servedRefreshCalls.findIndex(
  (call) => call.method === "GET" && call.url === "/api/tool-proposals",
);
assert(
  servedToolhostIndex >= 0 &&
    servedListIndex > servedToolhostIndex &&
    q2("#proposal-served-0")?.textContent === "Served" &&
    q2("#proposals-view") !== null,
  "proposals served refresh: in-view Refresh refreshes toolhost before the list and flips served to current",
  JSON.stringify(servedRefreshCalls.map((call) => call.method + " " + call.url)) +
    " served=" +
    q2("#proposal-served-0")?.textContent,
);
proposalServedFromToolhost = false;

// Restore the open pending-card state the CSS section below inspects.
await reset2([probeBase(), benchBase()]);
proposalsList = [proposalFixture()];
click2(q2("#proposals-toggle"));
await wait(280);

// ---------------------------------------------------------------------------------------
// Luna CSS Style API: every view (Proposals and the migrated shell/session/file/Projects/git
// views) is rendered with generated atomic classes beside its marker classes; one #luna-css
// stylesheet holds every generated rule and is never re-injected on repaint; index.html is the
// minimal page base/token layer only.
// ---------------------------------------------------------------------------------------
{
  const lunaStyleEls = qa2("style#luna-css");
  const lunaCss = lunaStyleEls[0]?.textContent ?? "";
  const servedHtml = fs.readFileSync(htmlPath, "utf8");
  const classTokens = (el) => (el?.getAttribute("class") ?? "").split(/\s+/).filter(Boolean);
  const inLunaSheet = (cls) =>
    lunaCss.includes("." + cls + "{") || lunaCss.includes("." + cls + ":");
  const assertMarkerAtomic = (el, markers, label) => {
    const tokens = classTokens(el);
    const missing = markers.filter((marker) => !tokens.includes(marker));
    const atoms = tokens.filter((token) => !markers.includes(token));
    const unwired = atoms.filter((token) => !inLunaSheet(token));
    assert(
      el !== null && missing.length === 0 && atoms.length > 0 && unwired.length === 0,
      label,
      el === null
        ? "element missing"
        : "class=" + (el.getAttribute("class") ?? "") + " missing=" + missing.join(",") + " unwired=" + unwired.join(","),
    );
  };
  const hasAtomRule = (el, markers, rule) =>
    classTokens(el).some((token) => !markers.includes(token) && lunaCss.includes("." + token + rule));

  // One generated stylesheet, injected into <head> after the static page CSS.
  assert(lunaStyleEls.length === 1, "luna css: #luna-css is injected exactly once", "count=" + lunaStyleEls.length);
  assert(lunaCss.length > 0, "luna css: the generated stylesheet is non-empty", "len=" + lunaCss.length);
  assert(
    /\._[0-9a-z]+\{display:flex\}/.test(lunaCss) && /\._[0-9a-z]+\{border-radius:10px\}/.test(lunaCss),
    "luna css: generated rules cover layout and rounded cards",
  );
  assert(
    /\._[0-9a-z]+:hover\{/.test(lunaCss) && /\._[0-9a-z]+:focus-visible\{/.test(lunaCss) && /\._[0-9a-z]+:disabled\{/.test(lunaCss) && /\._[0-9a-z]+::placeholder\{/.test(lunaCss),
    "luna css: hover, focus-visible, disabled and placeholder rules are generated",
  );
  assert(
    lunaCss.includes("@media(max-width:900px){") && lunaCss.includes("@media(max-width:520px){") && lunaCss.includes("flex:1 1 100%") && lunaCss.includes("padding:10px 11px") && lunaCss.includes("padding:7px 10px"),
    "luna css: 900px and 520px responsive rules are generated",
  );
  assert(
    ["var(--warn)", "var(--ok)", "var(--danger)", "var(--muted)"].every((color) => lunaCss.includes("border-left-color:" + color)) && lunaCss.includes("background:var(--ok-bg)") && lunaCss.includes("background:var(--danger-bg)"),
    "luna css: card left-border and status-badge variants are generated",
  );
  assert(
    !/\.proposal-[a-z0-9-]*\{/.test(lunaCss) && !/\.files-[a-z0-9-]*\{/.test(lunaCss) && !/\.project-[a-z0-9-]*\{/.test(lunaCss) && !lunaCss.includes("[object") && !lunaCss.includes("undefined"),
    "luna css: the generated sheet is atomic only (no marker, file, project or object artefacts)",
  );
  assert(
    doc2.head.lastElementChild?.id === "luna-css" && doc2.head.lastElementChild?.tagName === "STYLE",
    "luna css: the generated sheet is appended after the page CSS so its atoms win ties",
    doc2.head.lastElementChild?.id,
  );
  assert(
    qa2("style").length === 2 && doc2.querySelector("style#files-styles") === null,
    "static css: only the page stylesheet and #luna-css are in the document (no files-styles)",
    qa2("style").map((s) => s.id || "(static)").join(","),
  );

  // Pending card: marker classes first, then generated atomic classes carried by the sheet.
  assertMarkerAtomic(q2("#proposals-view"), ["files-view", "proposals-view"], "proposal css: the view keeps files-view/proposals-view markers plus atomic classes");
  assertMarkerAtomic(q2("#proposals-hint"), ["hint"], "proposal css: the hint keeps the hint marker plus its atomic margin");
  assertMarkerAtomic(q2("#proposals"), ["proposal-list"], "proposal css: the list keeps its marker plus atomic layout");
  assertMarkerAtomic(q2("#proposal-0"), ["proposal-card", "proposal-card-pending"], "proposal css: pending card keeps its marker classes plus atomic classes");
  assertMarkerAtomic(q2("#proposal-status-0"), ["proposal-status", "proposal-status-pending"], "proposal css: pending status badge keeps its marker classes plus atomic classes");
  assertMarkerAtomic(q2("#proposal-grant-0"), ["create", "proposal-grant"], "proposal css: Grant keeps create/proposal-grant markers plus atomic classes");
  assertMarkerAtomic(q2("#proposal-reject-0"), ["delete", "proposal-reject"], "proposal css: Reject keeps delete/proposal-reject markers plus atomic classes");
  assertMarkerAtomic(q2("#proposal-reason-0"), ["proposal-reason"], "proposal css: the reject reason input keeps its marker plus atomic classes");
  assertMarkerAtomic(q2("#proposal-scope-0"), ["proposal-scope"], "proposal css: the grant scope select keeps its marker plus atomic classes");
  assertMarkerAtomic(q2("#proposal-session-0"), ["proposal-fact"], "proposal css: fact spans keep the proposal-fact marker plus atomic classes");
  assertMarkerAtomic(q2("#proposal-permissions-0"), ["proposal-permissions"], "proposal css: the permissions span keeps its marker plus atomic classes");
  assert(hasAtomRule(q2("#proposal-0"), ["proposal-card", "proposal-card-pending"], "{border-left-color:var(--warn)}"), "proposal css: the pending card carries the warn left-border atom");
  assert(hasAtomRule(q2("#proposal-grant-0"), ["create", "proposal-grant"], ":hover{background:#21446f}"), "proposal css: Grant carries the generated create hover atom");
  assert(hasAtomRule(q2("#proposal-reject-0"), ["delete", "proposal-reject"], ":hover{background:var(--danger-bg)}"), "proposal css: Reject carries the generated danger hover atom");
  assert(hasAtomRule(q2("#proposal-reason-0"), ["proposal-reason"], "::placeholder{color:var(--faint)}"), "proposal css: the reject reason input carries the generated placeholder atom");
  // The shared .create/.delete look now lives in atomic classes too, so Grant/Reject carry the
  // same base and hover declarations as atoms (none of it is hand-written in index.html).
  const hasDecl = (el, markers, decl, pseudo = "") =>
    classTokens(el).some(
      (token) => !markers.includes(token) && lunaCss.includes("." + token + pseudo + "{" + decl + "}"),
    );
  const grantHas = (decl, pseudo = "") => hasDecl(q2("#proposal-grant-0"), ["create", "proposal-grant"], decl, pseudo);
  const rejectHas = (decl, pseudo = "") => hasDecl(q2("#proposal-reject-0"), ["delete", "proposal-reject"], decl, pseudo);
  assert(
    grantHas("background:#1b3557") && grantHas("border:1px solid #30598e") && grantHas("color:#d6e7ff") &&
      grantHas("background:#21446f", ":hover") && grantHas("border-color:#3d6da9", ":hover") &&
      rejectHas("background:transparent") && rejectHas("border:1px solid var(--border-strong)") && rejectHas("color:var(--text-soft)") &&
      rejectHas("background:var(--danger-bg)", ":hover") && rejectHas("border-color:var(--danger-border)", ":hover") && rejectHas("color:var(--danger)", ":hover") &&
      !servedHtml.includes(".create:hover") && !servedHtml.includes(".delete:hover"),
    "luna css: Grant/Reject carry the shared create/delete base and hover atoms; those rules are no longer static",
    "grant=" + (q2("#proposal-grant-0")?.getAttribute("class") ?? "") + " reject=" + (q2("#proposal-reject-0")?.getAttribute("class") ?? ""),
  );

  // A repaint rebuilds #app only: the head stylesheet stays exactly one, unchanged.
  click2(q2("#proposals-refresh"));
  await wait(280);
  assert(
    doc2.querySelectorAll("style#luna-css").length === 1 && doc2.querySelector("style#luna-css")?.textContent === lunaCss,
    "luna css: a repaint does not duplicate or rewrite #luna-css",
    "count=" + doc2.querySelectorAll("style#luna-css").length,
  );

  // Active + rejected cards: variant markers/atoms, Revoke and the served fact; read-only rows
  // carry no actions.
  proposalsList = [
    proposalFixture({ id: tlId("a"), status: "active", scope: "shared", activated_at: 1797812100, served: true }),
    proposalFixture({ id: tlId("b"), name: "net_tool", status: "rejected", session_id: null, scope: "shared" }),
  ];
  click2(q2("#proposals-refresh"));
  await wait(280);
  assertMarkerAtomic(q2("#proposal-0"), ["proposal-card", "proposal-card-active"], "proposal css: active card keeps its marker classes plus atomic classes");
  assertMarkerAtomic(q2("#proposal-status-0"), ["proposal-status", "proposal-status-active"], "proposal css: active status badge keeps its marker classes plus atomic classes");
  assertMarkerAtomic(q2("#proposal-revoke-0"), ["delete", "proposal-revoke"], "proposal css: Revoke keeps delete/proposal-revoke markers plus atomic classes");
  assertMarkerAtomic(q2("#proposal-served-0"), ["proposal-served", "proposal-served-ok"], "proposal css: Served keeps its marker classes plus its ok colour atom");
  assertMarkerAtomic(q2("#proposal-1"), ["proposal-card", "proposal-card-rejected"], "proposal css: rejected card keeps its marker classes plus atomic classes");
  assertMarkerAtomic(q2("#proposal-status-1"), ["proposal-status", "proposal-status-rejected"], "proposal css: rejected status badge keeps its marker classes plus atomic classes");
  assert(hasAtomRule(q2("#proposal-0"), ["proposal-card", "proposal-card-active"], "{border-left-color:var(--ok)}"), "proposal css: the active card carries the ok left-border atom");
  assert(hasAtomRule(q2("#proposal-1"), ["proposal-card", "proposal-card-rejected"], "{border-left-color:var(--danger)}"), "proposal css: the rejected card carries the danger left-border atom");
  assert(hasAtomRule(q2("#proposal-status-0"), ["proposal-status", "proposal-status-active"], "{background:var(--ok-bg)}"), "proposal css: the active badge carries the ok-bg atom");
  assert(q2("#proposal-grant-1") === null && q2("#proposal-reject-1") === null && q2("#proposal-revoke-1") === null, "proposal css: a rejected card has no action buttons");

  // Files view: its markup keeps its marker classes and relies on the static sheet; opening it
  // injects nothing and no #files-styles ever appears.
  click2(row2("probe"));
  await wait(180);
  click2(q2("#files-toggle"));
  await wait(320);
  assert(
    q2("#files-view")?.classList.contains("files-view") === true && q2("#files-view .files-head") !== null && q2("#files-view .files-tabs") !== null && qa2("#files-view .files-tab").length === 4 && q2("#files-body") !== null,
    "static css: the Files view keeps its files-view/files-head/files-tabs/files-body markers",
  );
  assert(qa2("#files-view .tree-entry").length >= 1, "static css: the workspace tree renders tree-entry marker rows", String(qa2("#files-view .tree-entry").length));
  assert(
    doc2.querySelector("style#files-styles") === null && qa2("style").length === 2,
    "static css: opening Files injects no <style id=\"files-styles\">",
    qa2("style").map((s) => s.id || "(static)").join(","),
  );

  // Projects view: marker classes stay in the DOM; the project card and form are styled by the
  // static sheet only.
  projectsList = [projectFixture("prj_1", "Alpha", "https://example.com/o/a.git", "main", "Do alpha")];
  click2(q2("#projects-toggle"));
  await wait(320);
  assert(
    q2("#projects-view")?.classList.contains("files-view") === true && q2("#projects-view")?.classList.contains("projects-view") === true,
    "static css: the Projects view keeps its files-view/projects-view markers",
  );
  assert(
    q2("#projects")?.classList.contains("project-list") === true && q2("#project-0")?.classList.contains("project-card") === true && q2("#projects-view .project-head") !== null && q2("#projects-view .project-name") !== null && q2("#projects-view .project-actions") !== null,
    "static css: project list/card/head/name/actions keep their marker classes",
  );
  assert(
    q2("#project-form")?.classList.contains("project-form") === true && q2("#project-name")?.classList.contains("project-field") === true,
    "static css: the project create form keeps project-form/project-field markers",
  );
  assert(
    doc2.querySelector("style#files-styles") === null && qa2("style#luna-css").length === 1,
    "static css: opening Projects injects no legacy stylesheet and keeps the single #luna-css",
    qa2("style").map((s) => s.id || "(static)").join(","),
  );

  // The old file/Projects/human/git rules are not in index.html any more: their declarations
  // are generated atoms in #luna-css, and the shared right-pane scroll declarations appear once.
  const migratedDecls = [
    "display:flex", "align-items:center", "gap:8px", "padding:6px 10px", "border:1px solid var(--border-strong)",
    "padding:12px 14px", "border-radius:10px", "background:var(--panel)", "padding:7px 12px",
    "border-bottom:none", "border-radius:8px 8px 0 0", "padding:10px 12px", "max-width:640px",
    "padding:9px 11px", "background:transparent", "padding:8px 9px", "flex:1 1 170px",
    "padding:5px 8px", "max-width:260px", "white-space:pre",
  ];
  const missingMigrated = migratedDecls.filter((decl) => !lunaCss.includes(decl));
  assert(missingMigrated.length === 0, "luna css: the old file/Projects/human/git declarations are generated in #luna-css", "missing=" + missingMigrated.join(","));
  const staticViewSelectors = [".attach-row{", ".staged-file{", ".files-view{", ".files-head{", ".files-tab{", ".project-card{", ".project-form{", ".human-attach{", ".new-repo-url{", ".push-input{"];
  const missingStatic = staticViewSelectors.filter((selector) => servedHtml.includes(selector));
  assert(missingStatic.length === 0, "static css: migrated file/Projects/human/git selectors are gone from index.html", "still=" + missingStatic.join(","));
  assert(
    !servedHtml.includes(".delete:hover") && !servedHtml.includes(".create:hover") && !servedHtml.includes(".notice") && !servedHtml.includes(".status-stopped"),
    "static css: shared create/delete/notice/status rules are no longer hand-written in index.html",
  );
  const paneOnce = ["scrollbar-gutter:stable", "padding-right:4px", "min-height:0", "overflow:auto"].every(
    (decl) => lunaCss.split(decl).length - 1 === 1,
  );
  assert(
    paneOnce && !servedHtml.includes(".files-view{"),
    "luna css: the shared right-pane declarations are generated once and absent from index.html",
    "paneOnce=" + paneOnce,
  );
  assert(
    !/\.proposal-[a-z0-9-]*/.test(servedHtml) && !servedHtml.includes("proposals-view"),
    "static css: index.html carries no proposal visual rules or proposal marker selectors",
  );
  assert(
    !servedHtml.includes("files-styles") && !servedHtml.includes("ensure_extra_styles"),
    "static css: index.html has no runtime-injection marker or legacy helper reference",
  );
}

// ---------------------------------------------------------------------------------------
// Luna CSS migration coverage: every view (auth, sidebar/New form, detail/timeline, say bar,
// Tools, Files tabs/tree/preview, Projects, human files, git actions, Proposals) keeps its
// marker classes first and carries generated atoms wired to the single #luna-css sheet. The
// served index.html is the base/token layer only; repaints never duplicate or rewrite the
// generated style; view switching, typing and drafts still behave as before.
// ---------------------------------------------------------------------------------------
{
  const servedHtml = fs.readFileSync(htmlPath, "utf8");
  const staticCss = (servedHtml.match(/<style>([\s\S]*?)<\/style>/) ?? [])[1] ?? "";
  const lunaCssAtStart = q2("style#luna-css")?.textContent ?? "";
  const classTokens = (el) =>
    (typeof el?.getAttribute === "function" ? el.getAttribute("class") : "")?.split(/\s+/).filter(Boolean) ?? [];
  const inLunaSheet = (cls) =>
    lunaCssAtStart.includes("." + cls + "{") || lunaCssAtStart.includes("." + cls + ":");
  const assertMarkersAtoms = (el, markers, label) => {
    const tokens = classTokens(el);
    const missing = markers.filter((m) => !tokens.includes(m));
    const atoms = tokens.filter((t) => t.startsWith("_"));
    const first = tokens.slice(0, markers.length);
    const orderOk = markers.every((m, i) => first[i] === m);
    const unwired = atoms.filter((t) => !inLunaSheet(t));
    assert(
      el !== null && missing.length === 0 && atoms.length > 0 && orderOk && unwired.length === 0,
      label,
      el === null
        ? "element missing"
        : "class=" + (el.getAttribute("class") ?? "") + " missing=" + missing.join(",") + " orderOk=" + orderOk + " unwired=" + unwired.join(","),
    );
  };
  const assertAtomsOnly = (el, label) => {
    const tokens = classTokens(el);
    const atoms = tokens.filter((t) => t.startsWith("_"));
    const markers = tokens.filter((t) => !t.startsWith("_"));
    const unwired = atoms.filter((t) => !inLunaSheet(t));
    assert(
      el !== null && atoms.length > 0 && markers.length === 0 && unwired.length === 0,
      label,
      el === null ? "element missing" : "class=" + (el.getAttribute("class") ?? "") + " unwired=" + unwired.join(","),
    );
  };
  const assertAtomsWired = (root, label) => {
    const bad = [];
    const nodes = root ? [root, ...root.querySelectorAll("[class]")] : [];
    for (const el of nodes) {
      for (const token of classTokens(el)) {
        if (token.startsWith("_") && !inLunaSheet(token)) bad.push(token);
        if (token.includes("[object") || token === "undefined") bad.push(token);
      }
    }
    assert(bad.length === 0, label, [...new Set(bad)].slice(0, 8).join(","));
  };

  // 1. The served page kept only the documented base layer: :root tokens, the element reset,
  //    #app, and the generic focus/selection pseudo rules; no view, media or keyframe CSS.
  const staticNoComments = staticCss.replace(/\/\*[\s\S]*?\*\//g, "");
  const staticSelectors = [...staticNoComments.matchAll(/([^{}]+)\{/g)].map((m) =>
    m[1].trim().replace(/\s+/g, ""),
  );
  const baseSelectors = new Set([
    ":root", "*", "html,body", "body", "button,input,textarea", "button", "button:disabled",
    ":focus-visible", "::selection", "#app", "ul",
  ]);
  const unexpectedSelectors = staticSelectors.filter((s) => !baseSelectors.has(s));
  assert(
    staticSelectors.length === baseSelectors.size && unexpectedSelectors.length === 0,
    "migration css: index.html holds only the base/token selectors",
    "selectors=" + staticSelectors.join(" | "),
  );
  assert(
    staticCss.includes("color-scheme:dark") && staticCss.includes("--bg:#0b0e14") &&
      staticCss.includes("--accent:#6aa7ff") && staticCss.includes("--mono:ui-monospace") &&
      staticCss.includes("box-sizing:border-box") && staticCss.includes("height:100dvh") &&
      staticCss.includes("outline:2px solid var(--accent)") && staticCss.includes("list-style:none") &&
      !staticCss.includes("@media") && !staticCss.includes("@keyframes") &&
      !staticCss.includes(".hint") && !staticCss.includes(".notice") && !staticCss.includes(".session"),
    "migration css: the base layer carries the tokens/reset/#app and no view rules or at-rules",
  );
  assert(
    (servedHtml.match(/<style>/g) ?? []).length === 1 && !servedHtml.includes('id="luna-css"'),
    "migration css: index.html has one static base style and no generated sheet",
  );
  // Full base-layer manifest: every declaration the old :root/reset/#app/focus/selection base
  // rules carried is still present in index.html (the base layer was moved, not rewritten).
  const baseDeclManifest = [
    "color-scheme:dark", "--bg:#0b0e14",
    "--panel:#10141c", "--panel-2:#151a24",
    "--panel-3:#1a2130", "--border:#232a36",
    "--border-strong:#2e3949", "--text:#e7ebf2",
    "--text-soft:#c6cdd9", "--muted:#8b95a7",
    "--faint:#7a8496", "--accent:#6aa7ff",
    "--accent-strong:#8bbaff", "--accent-soft:#14243b",
    "--ok:#82d99a", "--ok-bg:#13251a",
    "--danger:#f2a0a0", "--danger-bg:#2a1519",
    "--danger-border:#5a2932", "--warn:#e8c07d",
    "--mono:ui-monospace,SFMono-Regular,Menlo,Consolas,\"Liberation Mono\",monospace", "box-sizing:border-box",
    "height:100%", "margin:0",
    "background:var(--bg)", "color:var(--text)",
    "font:14px/1.5 ui-sans-serif,system-ui,-apple-system,BlinkMacSystemFont,\"Segoe UI\",sans-serif", "-webkit-font-smoothing:antialiased",
    "font:inherit", "color:inherit",
    "cursor:pointer", "cursor:default",
    "outline:2px solid var(--accent)", "outline-offset:2px",
    "background:#284a78", "height:100vh",
    "height:100dvh", "list-style:none",
    "padding:0",
  ];
  const missingBase = baseDeclManifest.filter((decl) => !staticCss.includes(decl));
  assert(missingBase.length === 0, "migration css: the base layer retains every old :root/reset/#app/focus/selection declaration", "missing=" + missingBase.join(","));

  // 2. Representative shell/session view: probe selected; human file, endpoint, project tag.
  await reset2(
    [probeBase(), benchBase(), filedBase()],
    { probe: { project_id: "prj_1", summary: "migrated summary" } },
  );
  projectsList = [projectFixture("prj_1", "Alpha", "https://example.com/o/a.git", "main", "Read the docs")];
  sourcesBySession.probe = [...defaultSources().filed, gitSource()];
  workspaceBySession.probe = defaultWorkspace().filed;
  diffBySession.probe = defaultDiff().filed;
  artifactsBySession.probe = defaultArtifacts().filed;
  humanFilesBySession.probe = [
    {
      id: "hf_existing",
      name: "human-note.txt",
      path: "/human/files/human-note.txt",
      bytes: 5,
      sha256: "f".repeat(64),
      created_at: 1797811400,
    },
  ];
  click2(row2("probe"));
  await wait(420);

  assertMarkersAtoms(q2(".app"), ["app"], "migration css: .app keeps its marker plus grid atoms");
  assertMarkersAtoms(q2("#session-list"), ["list"], "migration css: the sidebar keeps its list marker plus atoms");
  assertMarkersAtoms(q2(".list-head"), ["list-head"], "migration css: the sidebar heading row keeps its marker plus atoms");
  assertAtomsOnly(q2(".list-head h1"), "migration css: the Sessions h1 carries generated title atoms");
  assertMarkersAtoms(q2(".list-head .count"), ["count"], "migration css: the count badge keeps its marker plus atoms");
  assertAtomsOnly(q2("#sessions"), "migration css: #sessions carries its list-layout atoms");
  assertMarkersAtoms(q2("#sessions li.session.selected"), ["session", "selected"], "migration css: the selected session row keeps selected plus atoms");
  assertMarkersAtoms(qa2("#sessions li.session").find((row) => !row.classList.contains("selected")), ["session"], "migration css: an unselected session row keeps its marker plus atoms");
  assertMarkersAtoms(q2("#session-list .session-title"), ["session-title"], "migration css: session-title keeps its marker plus atoms");
  assertMarkersAtoms(q2("#session-list .session .task"), ["task"], "migration css: the sidebar task keeps its task marker plus atoms");
  assertMarkersAtoms(q2("#session-list .session-meta"), ["session-meta"], "migration css: session-meta keeps its marker plus atoms");
  assertMarkersAtoms(q2("#session-list .session .id"), ["id"], "migration css: the session id keeps its marker plus atoms");
  assertMarkersAtoms(q2("#session-list .session .status"), ["status", "status-running"], "migration css: a running status badge keeps status/status-running plus atoms");
  assertMarkersAtoms(q2("#session-list .session .turns"), ["turns"], "migration css: turns keeps its marker plus atoms");
  assertMarkersAtoms(q2("#session-list .session .cost"), ["cost"], "migration css: cost keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-session"), ["new"], "migration css: New session keeps its marker plus atoms");
  assertMarkersAtoms(q2(".new-zone"), ["new-zone"], "migration css: new-zone keeps its marker plus atoms");
  assertMarkersAtoms(q2("#tools-toggle"), ["tools-toggle"], "migration css: the Tools toggle keeps its marker plus atoms");
  assertMarkersAtoms(q2("#projects-toggle"), ["tools-toggle", "projects-toggle"], "migration css: the Projects toggle keeps its two markers plus atoms");
  assertMarkersAtoms(q2("#proposals-toggle"), ["tools-toggle", "proposals-toggle"], "migration css: the Proposals toggle keeps its two markers plus atoms");
  assertMarkersAtoms(q2("#disconnect"), ["link"], "migration css: the disconnect link keeps its marker plus atoms");

  assertMarkersAtoms(q2(".detail-host"), ["detail-host"], "migration css: detail-host keeps its marker plus atoms");
  assertMarkersAtoms(q2("#detail-body"), ["pane"], "migration css: the detail body keeps its pane marker plus scroll atoms");
  assertMarkersAtoms(q2(".detail-head"), ["detail-head"], "migration css: detail-head keeps its marker plus atoms");
  assertMarkersAtoms(q2(".detail-title"), ["detail-title"], "migration css: detail-title keeps its marker plus atoms");
  assertAtomsOnly(q2(".detail-head h2"), "migration css: the detail h2 carries its title atoms");
  assertMarkersAtoms(q2(".detail-head .session-ref"), ["session-ref"], "migration css: the detail session-ref keeps its marker plus atoms");
  assertMarkersAtoms(q2(".detail-actions"), ["detail-actions"], "migration css: detail-actions keeps its marker plus atoms");
  assertMarkersAtoms(q2("#files-toggle"), ["files-toggle"], "migration css: the Files button keeps its marker plus atoms");
  assertMarkersAtoms(q2("#delete-session"), ["delete"], "migration css: Stop session keeps its delete marker plus atoms");
  assertMarkersAtoms(q2(".pane .meta.endpoint"), ["meta", "endpoint"], "migration css: the endpoint keeps meta/endpoint markers plus atoms");
  assertMarkersAtoms(q2(".meta.project-tag"), ["meta", "project-tag"], "migration css: the project tag line keeps meta/project-tag plus atoms");
  assertMarkersAtoms(q2("#project-tag"), ["project-link"], "migration css: the project link keeps its marker plus atoms");
  assertMarkersAtoms(q2(".pane .summary"), ["summary"], "migration css: the summary keeps its marker plus atoms");
  assertAtomsOnly(q2("#timeline"), "migration css: #timeline carries its stack atoms");
  assertMarkersAtoms(q2("#timeline li.ev"), ["ev", "k-system"], "migration css: a timeline row keeps ev/k-system plus atoms");
  assertMarkersAtoms(q2("#timeline .seq"), ["seq"], "migration css: the sequence column keeps its marker plus atoms");
  assertMarkersAtoms(q2("#timeline .kind"), ["kind"], "migration css: the kind column keeps its marker plus atoms");
  assertMarkersAtoms(q2("#timeline .detail"), ["detail"], "migration css: the detail column keeps its marker plus atoms");
  assert(
    classTokens(q2("#timeline .kind")).some((t) => lunaCssAtStart.includes("." + t + "{color:var(--muted)}")),
    "migration css: the system kind carries its muted colour atom",
  );
  assertMarkersAtoms(q2(".say"), ["say"], "migration css: the say bar keeps its marker plus atoms");
  assertMarkersAtoms(q2("#say-input"), ["say-input"], "migration css: the say input keeps its marker plus atoms");
  assertMarkersAtoms(q2("#human-attach"), ["human-attach"], "migration css: Attach file keeps its marker plus atoms");
  assertMarkersAtoms(q2("#human-file-input"), ["human-file-input"], "migration css: the hidden human file input keeps its marker plus atoms");
  assertMarkersAtoms(q2("#send"), ["send"], "migration css: Send keeps its marker plus atoms");
  assertMarkersAtoms(q2("#stop"), ["stop"], "migration css: Stop command keeps its marker plus atoms");
  assertMarkersAtoms(q2("#human-zone"), ["human-zone"], "migration css: the human-file zone keeps its marker plus atoms");
  assertMarkersAtoms(q2("#human-files"), ["human-file-list"], "migration css: the human-file list keeps its marker plus atoms");
  assertMarkersAtoms(q2("#human-files .human-file"), ["source-row", "human-file"], "migration css: a human-file row keeps source-row/human-file plus atoms");
  assertMarkersAtoms(q2("#human-files .human-file .file-meta"), ["file-meta"], "migration css: a human-file meta line keeps its marker plus mono atoms");
  assertMarkersAtoms(q2("#human-files-hint"), ["hint"], "migration css: the human-files hint keeps its marker plus atoms");
  assertAtomsWired(doc2, "migration css: every atom rendered in the detail/sidebar view is in #luna-css");

  // 3. Failure diagnostics + subtasks: the descendant rules are atoms on the rows themselves.
  detailOverrides.probe = {
    ...(detailOverrides.probe || {}),
    diagnostics: {
      phase: "Failed",
      exit_code: null,
      containers: [
        { name: "agent", state: "terminated", reason: "Error", exit_code: 1, message: "agent command failed" },
      ],
      events: [],
    },
    subtasks: [{ id: 1, kind: "agent", harness: "plan", at: "agents/agent-1", state: "done" }],
  };
  click2(row2("bench"));
  await wait(160);
  click2(row2("probe"));
  await wait(320);
  assertMarkersAtoms(q2(".failure"), ["failure"], "migration css: the failure box keeps its marker plus atoms");
  assertMarkersAtoms(q2(".failure .failure-head"), ["notice", "failure-head"], "migration css: the failure headline keeps notice/failure-head plus atoms");
  assertMarkersAtoms(q2(".failure .subtasks-label"), ["subtasks-label"], "migration css: a subtasks label keeps its marker plus atoms");
  assertMarkersAtoms(q2(".failure .subtasks"), ["subtasks"], "migration css: a diagnostics list keeps its subtasks marker plus atoms");
  assertMarkersAtoms(q2(".failure li.subtask.diagnostic"), ["subtask", "diagnostic"], "migration css: a diagnostic row keeps subtask/diagnostic plus failure atoms");
  assertMarkersAtoms(q2(".failure .hint"), ["hint"], "migration css: the failure hint keeps its marker plus atoms");
  assertMarkersAtoms(q2(".pane > .subtasks"), ["subtasks"], "migration css: the subtask list keeps its marker plus atoms");
  assertMarkersAtoms(q2(".pane li.subtask"), ["subtask"], "migration css: a subtask row keeps its marker plus atoms");
  assertAtomsWired(doc2, "migration css: every atom rendered in the failure/subtask view is in #luna-css");

  // 4. New form: attachments, Run commands consent and repository/project source controls.
  click2(q2("#new-session"));
  await wait(220);
  assertMarkersAtoms(q2("#new-form"), ["new-form"], "migration css: the New form keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-task"), ["new-task"], "migration css: the task textarea keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-model"), ["new-model"], "migration css: the model input keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-form .new-actions"), ["new-actions"], "migration css: the new-actions row keeps its marker plus atoms");
  assertMarkersAtoms(q2("#create-session"), ["create"], "migration css: Create keeps its marker plus atoms");
  assertMarkersAtoms(q2("#cancel-new"), ["cancel"], "migration css: Cancel keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-form .form-hint"), ["hint", "form-hint"], "migration css: the form hint keeps hint/form-hint plus atoms");
  assertMarkersAtoms(q2(".attach-row"), ["attach-row"], "migration css: the attach row keeps its marker plus atoms");
  assertMarkersAtoms(q2("#attach-files"), ["attach-button"], "migration css: the attach button keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-files"), ["new-files"], "migration css: the file picker keeps its marker plus atoms");
  assertMarkersAtoms(q2(".attach-hint"), ["attach-hint"], "migration css: the attach hint keeps its marker plus atoms");
  assertMarkersAtoms(q2(".shell-toggle"), ["shell-toggle"], "migration css: the shell toggle row keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-allow-shell"), ["allow-shell"], "migration css: the Run commands box keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-form .shell-label"), ["shell-label"], "migration css: the Run commands label keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-shell-hint"), ["hint"], "migration css: the shell consent hint keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-source-hint"), ["hint", "new-source-hint"], "migration css: the single-source hint keeps hint/new-source-hint plus atoms");
  assertMarkersAtoms(q2(".new-repo-row"), ["new-repo-row"], "migration css: the repo row keeps its marker plus atoms");
  assertMarkersAtoms(q2(".new-repo-row .new-source-label"), ["new-source-label"], "migration css: the repo label keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-repo-url"), ["new-repo-url"], "migration css: the repo URL input keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-repo-ref"), ["new-repo-ref"], "migration css: the repo ref input keeps its marker plus atoms");
  assertMarkersAtoms(q2(".new-project-row"), ["new-project-row"], "migration css: the project row keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-project"), ["new-project"], "migration css: the project select keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-repo-hint"), ["hint"], "migration css: the repo hint keeps its marker plus atoms");
  assertAtomsWired(doc2, "migration css: every atom rendered in the New form is in #luna-css");

  // A staged file chip carries its state marker and atoms (the uploading/uploaded variants are
  // selected by the same helper and covered by the white-box helper checks).
  pickFiles([fileOf("notes.md", fileTexts["notes.md"])]);
  await wait(140);
  assertMarkersAtoms(q2("#new-files-list"), ["staged-files"], "migration css: the staged list keeps its marker plus atoms");
  const stagedChip = q2("#new-files-list .staged-file");
  assertMarkersAtoms(stagedChip, ["staged-file", "state-ready"], "migration css: a staged chip keeps staged-file/state-ready plus atoms");
  assertMarkersAtoms(q2("#new-files-list .staged-name"), ["staged-name"], "migration css: the chip name keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-files-list .staged-size"), ["staged-size"], "migration css: the chip size keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-files-list .staged-state"), ["staged-state"], "migration css: the chip state keeps its marker plus atoms");
  assertMarkersAtoms(q2("#new-files-list .staged-remove"), ["staged-remove"], "migration css: the chip Remove keeps its marker plus atoms");
  assert(
    classTokens(q2("#new-files-list .staged-state")).some((t) => lunaCssAtStart.includes("." + t + "{color:var(--muted)}")),
    "migration css: a ready chip's state carries the muted colour atom",
  );
  click2(q2("#new-files-list .staged-remove"));
  await wait(160);
  click2(q2("#cancel-new"));
  await wait(160);

  // 5. Files view: header/tabs, Sources (upload + git), Workspace tree + preview, Outputs
  //    artifacts, Diff, and the Git patch/push actions.
  click2(q2("#files-toggle"));
  await wait(420);
  click2(q2("#files-tab-sources"));
  await wait(320);
  assertMarkersAtoms(q2("#files-view"), ["files-view"], "migration css: the Files view keeps its marker plus scroll atoms");
  assertMarkersAtoms(q2("#files-view .files-head"), ["files-head"], "migration css: the Files head keeps its marker plus atoms");
  assertAtomsOnly(q2("#files-view .files-head h2"), "migration css: the Files h2 carries its title atoms");
  assertMarkersAtoms(q2("#files-session"), ["session-ref"], "migration css: the Files session ref keeps its marker plus atoms");
  assertMarkersAtoms(q2("#files-view .files-actions"), ["files-actions"], "migration css: the Files actions keep their marker plus atoms");
  assertMarkersAtoms(q2("#files-refresh"), ["cancel"], "migration css: Files Refresh keeps its cancel marker plus atoms");
  assertMarkersAtoms(q2("#files-close"), ["cancel"], "migration css: Files Close keeps its cancel marker plus atoms");
  assertMarkersAtoms(q2("#git-actions"), ["files-git-actions"], "migration css: the git actions row keeps its marker plus atoms");
  assertMarkersAtoms(q2("#export-patch"), ["download"], "migration css: Download patch keeps its download marker plus atoms");
  assertMarkersAtoms(q2("#push-branch-input"), ["push-input"], "migration css: the push branch input keeps its marker plus atoms");
  assertMarkersAtoms(q2("#push-branch"), ["download", "push"], "migration css: Push branch keeps download/push markers plus atoms");
  assertMarkersAtoms(q2("#files-view .files-tabs"), ["files-tabs"], "migration css: the tab strip keeps its marker plus atoms");
  assertMarkersAtoms(q2("#files-tab-sources"), ["files-tab", "active"], "migration css: the active tab keeps files-tab/active plus atoms");
  assertMarkersAtoms(q2("#files-tab-workspace"), ["files-tab"], "migration css: an inactive tab keeps its marker plus atoms");
  assertMarkersAtoms(q2("#files-body"), ["files-body"], "migration css: the files body keeps its marker plus atoms");
  assertMarkersAtoms(q2("#sources"), ["file-list"], "migration css: the sources list keeps its marker plus atoms");
  const sourceRows = qa2("#sources li.source-row");
  assertMarkersAtoms(sourceRows.find((row) => !row.classList.contains("source-git")), ["source-row"], "migration css: an upload source row keeps its marker plus atoms");
  assertMarkersAtoms(q2("#sources .source-git"), ["source-row", "source-git"], "migration css: a git source row keeps source-row/source-git plus atoms");
  assertMarkersAtoms(q2("#sources .source-git .file-main"), ["file-main"], "migration css: a source file-main keeps its marker plus atoms");
  assertMarkersAtoms(q2("#sources .source-git .file-name"), ["file-name"], "migration css: a source file-name keeps its marker plus atoms");
  assertMarkersAtoms(q2("#sources .source-git .git-url"), ["file-meta", "git-url"], "migration css: the git URL keeps file-meta/git-url plus mono atoms");
  assertMarkersAtoms(q2("#sources .source-git .git-ref"), ["file-meta", "git-ref"], "migration css: the git ref keeps file-meta/git-ref plus atoms");
  assertMarkersAtoms(q2("#sources .source-git .git-commit"), ["file-meta", "git-commit"], "migration css: the git commit keeps file-meta/git-commit plus atoms");
  assertMarkersAtoms(q2("#sources .download"), ["download"], "migration css: a source Download keeps its marker plus atoms");

  // Workspace: directories, files, selection and the preview panel.
  click2(q2("#files-tab-workspace"));
  await wait(340);
  assertMarkersAtoms(q2("#files-tab-workspace"), ["files-tab", "active"], "migration css: the Workspace tab becomes active with atoms");
  assertMarkersAtoms(q2("#workspace-tree"), ["file-list"], "migration css: the workspace tree keeps its marker plus atoms");
  assertMarkersAtoms(q2(".workspace-meta"), ["workspace-meta"], "migration css: the workspace meta row keeps its marker plus atoms");
  assertMarkersAtoms(q2("#workspace-root"), ["pill"], "migration css: the workspace root pill keeps its marker plus atoms");
  assertMarkersAtoms(q2("#workspace-diff-state"), ["pill"], "migration css: the diff-state pill keeps its marker plus atoms");
  assertMarkersAtoms(q2("#workspace-count"), ["count"], "migration css: the workspace count keeps its marker plus atoms");
  assertMarkersAtoms(q2("#workspace-truncated"), ["hint"], "migration css: the truncated-tree hint keeps its marker plus atoms");
  assertMarkersAtoms(q2("#workspace-skipped"), ["hint"], "migration css: the skipped hint keeps its marker plus atoms");
  assertMarkersAtoms(q2("#workspace-tree .tree-dir"), ["tree-entry", "tree-dir"], "migration css: a directory row keeps tree-entry/tree-dir plus atoms");
  assertMarkersAtoms(q2("#workspace-tree .tree-dir .file-name"), ["file-name"], "migration css: a directory name keeps its marker plus mono atoms");
  assertMarkersAtoms(q2("#workspace-tree .tree-file"), ["tree-entry", "tree-file"], "migration css: a file row keeps tree-entry/tree-file plus atoms");
  assertMarkersAtoms(q2("#workspace-tree .tree-dir .file-kind"), ["file-kind"], "migration css: the DIR kind keeps its marker plus atoms");
  click2(q2('#workspace-tree [data-path="notes.md"]'));
  await wait(380);
  assertMarkersAtoms(q2('#workspace-tree [data-path="notes.md"]'), ["tree-entry", "tree-file", "selected"], "migration css: the selected file row keeps selected plus atoms");
  assertMarkersAtoms(q2("#preview-panel"), ["preview"], "migration css: the preview panel keeps its marker plus atoms");
  assertMarkersAtoms(q2("#preview-panel .preview-head"), ["preview-head"], "migration css: the preview head keeps its marker plus atoms");
  assertMarkersAtoms(q2("#preview-title"), ["preview-title"], "migration css: the preview title keeps its marker plus atoms");
  assertMarkersAtoms(q2("#preview-origin"), ["file-meta"], "migration css: the preview origin keeps file-meta plus atoms");
  assertMarkersAtoms(q2("#preview-text"), ["preview-text"], "migration css: the text preview keeps its marker plus atoms");
  assertMarkersAtoms(q2("#preview-panel .preview-actions"), ["preview-actions"], "migration css: the preview actions keep their marker plus atoms");
  assertMarkersAtoms(q2("#preview-download"), ["download"], "migration css: preview Download keeps its marker plus atoms");
  assertMarkersAtoms(q2("#preview-pin"), ["download"], "migration css: Keep as output keeps its marker plus atoms");
  click2(q2('#workspace-tree [data-path="outputs/chart.png"]'));
  await wait(380);
  assertMarkersAtoms(q2("#preview-image"), ["preview-image"], "migration css: the image preview keeps its marker plus atoms");

  // Outputs: artifacts, meta layout and the preview message.
  click2(q2("#files-tab-outputs"));
  await wait(380);
  assertMarkersAtoms(q2("#outputs-note"), ["hint"], "migration css: the outputs note keeps its hint marker plus atoms");
  assertMarkersAtoms(q2("#outputs-declared-hint"), ["hint"], "migration css: the declared-artifacts hint keeps its marker plus atoms");
  assertMarkersAtoms(q2("#artifacts"), ["artifact-list"], "migration css: the artifact list keeps its marker plus atoms");
  assertMarkersAtoms(q2("#artifacts .artifact-card"), ["artifact-card"], "migration css: an artifact card keeps its marker plus atoms");
  assertMarkersAtoms(q2("#artifacts .artifact-head"), ["artifact-head"], "migration css: the artifact head keeps its marker plus atoms");
  assertMarkersAtoms(q2("#artifacts .artifact-title"), ["artifact-title"], "migration css: the artifact title keeps its marker plus atoms");
  assertMarkersAtoms(q2("#artifacts .artifact-from"), ["artifact-from"], "migration css: the artifact origin badge keeps its marker plus atoms");
  assertMarkersAtoms(q2("#artifacts .artifact-card .file-meta"), ["file-meta"], "migration css: the artifact meta keeps file-meta plus its full-row atom");
  assertMarkersAtoms(q2("#artifacts .artifact-actions"), ["artifact-actions"], "migration css: artifact actions keep their marker plus atoms");
  click2(q2("#artifact-preview-art_report"));
  await wait(320);
  assertMarkersAtoms(q2("#preview-text"), ["preview-text"], "migration css: an output artifact preview keeps its text atoms");
  click2(q2("#artifact-preview-art_chart"));
  await wait(320);
  assertMarkersAtoms(q2("#preview-image"), ["preview-image"], "migration css: an image artifact preview keeps its atoms");

  // Diff tab.
  click2(q2("#files-tab-diff"));
  await wait(320);
  assertMarkersAtoms(q2("#diff-text"), ["diff-text"], "migration css: the diff text keeps its marker plus atoms");
  assertAtomsWired(doc2, "migration css: every atom rendered in the Files view is in #luna-css");
  click2(q2("#files-close"));
  await wait(160);

  // 6. Tool artifacts view.
  click2(q2("#tools-toggle"));
  await wait(400);
  assertMarkersAtoms(q2("#tools-view"), ["tools-view"], "migration css: the Tools view keeps its marker plus scroll atoms");
  assertMarkersAtoms(q2("#tools-view .tools-head"), ["tools-head"], "migration css: the Tools head keeps its marker plus atoms");
  assertAtomsOnly(q2("#tools-view .tools-head h2"), "migration css: the Tools h2 carries its title atoms");
  assertMarkersAtoms(q2("#tools-count"), ["count"], "migration css: the Tools count keeps its marker plus atoms");
  assertMarkersAtoms(q2("#tools-refresh"), ["cancel"], "migration css: Tools Refresh keeps cancel plus the head atoms");
  assertMarkersAtoms(q2("#tools"), ["tools"], "migration css: the tool list keeps its marker plus atoms");
  assertMarkersAtoms(q2("#tools .tool"), ["tool"], "migration css: a tool card keeps its marker plus atoms");
  assertMarkersAtoms(q2("#tools .tool-head"), ["tool-head"], "migration css: the tool head keeps its marker plus atoms");
  assertMarkersAtoms(q2("#tools .tool-name"), ["tool-name"], "migration css: the tool name keeps its marker plus atoms");
  assertMarkersAtoms(q2("#tools .tool-version"), ["tool-version"], "migration css: the tool version keeps its marker plus atoms");
  assertMarkersAtoms(q2("#tools .tool-visibility"), ["tool-visibility", "tool-visibility-shared"], "migration css: a shared visibility badge keeps its markers plus atoms");
  assertMarkersAtoms(q2("#tools .tool-description"), ["tool-description"], "migration css: the tool description keeps its marker plus atoms");
  assertMarkersAtoms(q2("#tools .tool-server"), ["tool-server"], "migration css: the tool server line keeps its marker plus atoms");
  assertMarkersAtoms(q2("#tools .tool-digests"), ["tool-digests"], "migration css: the digest row keeps its marker plus atoms");
  assertMarkersAtoms(q2("#tools .tool-digest"), ["tool-digest"], "migration css: a digest keeps its marker plus atoms");
  assertMarkersAtoms(q2("#tools .tool-permissions"), ["tool-permissions"], "migration css: permissions keep their marker plus atoms");
  assertMarkersAtoms(q2("#tools .tool-allowlist"), ["tool-allowlist"], "migration css: the allowlist keeps its marker plus atoms");
  assertMarkersAtoms(q2("#tools .tool-schema"), ["tool-schema"], "migration css: the schema block keeps its marker plus atoms");
  assertAtomsOnly(q2("#tools .tool-schema summary"), "migration css: the schema summary carries its click/hover atoms");
  assertMarkersAtoms(q2("#tools .tool-schema-json"), ["tool-schema-json"], "migration css: the schema JSON keeps its marker plus atoms");
  assertAtomsWired(doc2, "migration css: every atom rendered in the Tools view is in #luna-css");
  click2(q2("#tools-toggle"));
  await wait(160);

  // 7. Projects view: cards, form fields and the project create/delete buttons.
  projectsList = [
    projectFixture("prj_1", "Alpha", "https://example.com/o/a.git", "main", "Read the docs carefully"),
    projectFixture("prj_2", "Beta", "file:///tmp/b.git", null, ""),
  ];
  click2(q2("#projects-toggle"));
  await wait(380);
  assertMarkersAtoms(q2("#projects-view"), ["files-view", "projects-view"], "migration css: the Projects view keeps files-view/projects-view plus atoms");
  assertMarkersAtoms(q2("#projects-view .files-head"), ["files-head"], "migration css: the Projects head keeps its marker plus atoms");
  assertMarkersAtoms(q2("#projects-view .files-actions"), ["files-actions"], "migration css: the Projects actions keep their marker plus atoms");
  assertMarkersAtoms(q2("#projects-refresh"), ["cancel"], "migration css: Projects Refresh keeps its cancel marker plus atoms");
  assertMarkersAtoms(q2("#projects"), ["project-list"], "migration css: the project list keeps its marker plus atoms");
  assertMarkersAtoms(q2("#projects .project-card"), ["project-card"], "migration css: a project card keeps its marker plus atoms");
  assertMarkersAtoms(q2("#projects .project-head"), ["project-head"], "migration css: the project head keeps its marker plus atoms");
  assertMarkersAtoms(q2("#projects .project-name"), ["project-name"], "migration css: the project name keeps its marker plus atoms");
  assertMarkersAtoms(q2("#projects .project-ref"), ["project-ref"], "migration css: the project ref keeps its marker plus atoms");
  assertMarkersAtoms(q2("#projects .project-url"), ["file-meta", "project-url"], "migration css: the project URL keeps file-meta/project-url plus atoms");
  assertMarkersAtoms(q2("#projects .project-instructions"), ["project-instructions"], "migration css: project instructions keep their marker plus atoms");
  assertMarkersAtoms(q2("#projects .project-times"), ["project-times"], "migration css: project times keep their marker plus atoms");
  assertMarkersAtoms(q2("#projects .project-actions"), ["project-actions"], "migration css: project actions keep their marker plus atoms");
  assertMarkersAtoms(q2("#project-use-0"), ["download"], "migration css: Use for new session keeps its download marker plus atoms");
  assertMarkersAtoms(q2("#project-delete-0"), ["delete"], "migration css: project Delete keeps its delete marker plus atoms");
  assertMarkersAtoms(q2("#project-form"), ["project-form"], "migration css: the project form keeps its marker plus atoms");
  assertMarkersAtoms(q2("#project-form .project-form-title"), ["project-form-title"], "migration css: the project form title keeps its marker plus atoms");
  assertMarkersAtoms(q2("#project-name"), ["project-field"], "migration css: a project field keeps its marker plus atoms");
  assertMarkersAtoms(q2("#project-instructions"), ["project-field", "project-instructions-input"], "migration css: the project instructions textarea keeps both markers plus atoms");
  assertMarkersAtoms(q2("#project-form .project-form-actions"), ["project-form-actions"], "migration css: the project form actions keep their marker plus atoms");
  assertMarkersAtoms(q2("#project-save"), ["create"], "migration css: Save project keeps its create marker plus atoms");
  assertMarkersAtoms(q2("#project-form .hint"), ["hint"], "migration css: the project form hint keeps its marker plus no-margin atoms");
  assertAtomsWired(doc2, "migration css: every atom rendered in the Projects view is in #luna-css");
  click2(q2("#projects-close"));
  await wait(160);

  // 8. Proposals view (the pilot) re-checked with the shared files-head/count/cancel helpers.
  proposalsList = [proposalFixture()];
  click2(q2("#proposals-toggle"));
  await wait(320);
  assertMarkersAtoms(q2("#proposals-view"), ["files-view", "proposals-view"], "migration css: the Proposals view keeps files-view/proposals-view plus atoms");
  assertMarkersAtoms(q2("#proposals-view .files-head"), ["files-head"], "migration css: the Proposals head keeps its marker plus atoms");
  assertMarkersAtoms(q2("#proposals-count"), ["count"], "migration css: the Proposals count keeps its marker plus atoms");
  assertMarkersAtoms(q2("#proposals-view .files-actions"), ["files-actions"], "migration css: the Proposals actions keep their marker plus atoms");
  assertMarkersAtoms(q2("#proposals-refresh"), ["cancel"], "migration css: Proposals Refresh keeps its cancel marker plus atoms");
  assertMarkersAtoms(q2("#proposal-0"), ["proposal-card", "proposal-card-pending"], "migration css: a pending proposal card keeps its markers plus atoms");
  assertMarkersAtoms(q2("#proposal-grant-0"), ["create", "proposal-grant"], "migration css: Grant keeps create/proposal-grant plus atoms");
  assertMarkersAtoms(q2("#proposal-reject-0"), ["delete", "proposal-reject"], "migration css: Reject keeps delete/proposal-reject plus atoms");
  assertAtomsWired(doc2, "migration css: every atom rendered in the Proposals view is in #luna-css");

  // 9. Auth screen (the first DOM is back on the token form after the 401 tests): base/auth
  //    layout atoms and marker classes on the token card, inputs and buttons.
  {
    const authDoc = dom.window.document;
    const authCss = authDoc.querySelector("style#luna-css")?.textContent ?? "";
    const tokens = (el) => (el?.getAttribute("class") ?? "").split(/\s+/).filter(Boolean);
    const sheetHas = (cls) => authCss.includes("." + cls + "{") || authCss.includes("." + cls + ":");
    const authOk = (el, markers, label) => {
      const ts = tokens(el);
      const first = ts.slice(0, markers.length);
      const atoms = ts.filter((t) => t.startsWith("_"));
      assert(
        el !== null && markers.every((m, i) => first[i] === m) && atoms.length > 0 && atoms.every(sheetHas),
        label,
        el === null ? "missing" : "class=" + (el.getAttribute("class") ?? ""),
      );
    };
    authOk(authDoc.querySelector(".auth"), ["auth"], "migration css: the auth card keeps its marker plus atoms");
    const authH1 = authDoc.querySelector(".auth h1");
    assert(
      authH1 !== null && tokens(authH1).length > 0 && tokens(authH1).every((t) => t.startsWith("_") && sheetHas(t)),
      "migration css: the auth h1 carries generated title atoms",
      authH1?.getAttribute("class"),
    );
    authOk(authDoc.querySelector(".auth .hint"), ["hint"], "migration css: the auth hint keeps its marker plus atoms");
    authOk(authDoc.querySelector(".auth .row"), ["row"], "migration css: the auth row keeps its marker plus atoms");
    authOk(authDoc.querySelector("#token-input"), ["token-input"], "migration css: the token input keeps its marker plus atoms");
    authOk(authDoc.querySelector("#connect"), ["connect"], "migration css: Connect keeps its marker plus atoms");
    authOk(authDoc.querySelector("#auth-notice"), ["notice"], "migration css: the auth notice keeps its marker plus atoms");
    const unwired = [...authDoc.querySelectorAll("[class]")].flatMap((el) =>
      tokens(el).filter((t) => t.startsWith("_") && !sheetHas(t)),
    );
    assert(unwired.length === 0, "migration css: every atom rendered on the auth screen is in its #luna-css", unwired.join(","));
  }

  // 10. Repaint/view switching does not rewrite or duplicate the sheet, and drafts/selection
  //     survive a round trip through the shared right pane.
  click2(row2("probe"));
  await wait(220);
  type2(q2("#say-input"), "draft across view switches");
  click2(q2("#tools-toggle"));
  await wait(260);
  click2(q2("#tools-toggle"));
  await wait(220);
  assert(
    q2("#say-input")?.value === "draft across view switches" && q2("#sessions li.session.selected .id")?.textContent === "probe",
    "migration css: the draft and selected session survive switching Tools and back",
    "draft=" + q2("#say-input")?.value + " selected=" + q2("#sessions li.session.selected .id")?.textContent,
  );
  assert(
    qa2("style#luna-css").length === 1 && q2("style#luna-css")?.textContent === lunaCssAtStart,
    "migration css: view switching and repaints keep exactly one unchanged #luna-css",
    "count=" + qa2("style#luna-css").length,
  );
  assert(
    doc2.head.lastElementChild?.id === "luna-css" && qa2("style").length === 2,
    "migration css: #luna-css stays the last head style beside the one static base style",
    qa2("style").map((s) => s.id || "(static)").join(","),
  );
  assertAtomsWired(doc2, "migration css: every atom rendered after the view round trip is in #luna-css");
}


// ---------------------------------------------------------------------------------------
// P2 local host bridge (ADR 0034): Open a folder… (New session) and Save to folder…
// (Files view). The fake bridge is a real Node http server; the console fetch stub forwards
// bridge URLs to it through the real Node fetch. `reset2` resets the bridge state and installs
// `hostBridgeInfo` in the fake `/api/host` (null unless `hostBridge` is passed).
// ---------------------------------------------------------------------------------------
const bridgeServer = http.createServer((req, res) => {
  const chunks = [];
  req.on("data", (chunk) => chunks.push(chunk));
  req.on("end", () => {
    handleBridgeRequest(req, res, Buffer.concat(chunks)).catch((error) => {
      res.writeHead(500, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ error: "fake bridge error: " + error.message }));
    });
  });
});
await new Promise((resolve) => bridgeServer.listen(0, "127.0.0.1", resolve));
bridgeBase = `http://127.0.0.1:${bridgeServer.address().port}`;
const bridgeFixture = () => ({ url: bridgeBase, token: BRIDGE_TOKEN });
const saveDiff =
  "diff --git a/notes.md b/notes.md\n--- a/notes.md\n+++ b/notes.md\n@@ -1 +1 @@\n-a\n+b\n" +
  "diff --git a/src/app.py b/src/app.py\n--- a/src/app.py\n+++ b/src/app.py\n@@ -1 +1 @@\n-a\n+b\n" +
  "diff --git a/outputs/report.md b/outputs/report.md\n--- a/outputs/report.md\n+++ b/outputs/report.md\n@@ -1 +1 @@\n-a\n+b\n";
const setCheck2 = (element, checked) => {
  const el = typeof element === "string" ? q2(element) : element;
  el.checked = checked;
  el.dispatchEvent(new dom2.window.Event("change", { bubbles: true }));
};
const savePaths = () =>
  qa2("#save-candidates .save-candidate").map((li) => li.getAttribute("data-path"));
const saveKinds = () =>
  qa2("#save-candidates .save-candidate").map((li) => li.getAttribute("data-kind"));
const saveChecked = () =>
  qa2("#save-candidates .save-check").map((el) => (el.checked ? "1" : "0")).join("");
const bridgePosts = (pathname) =>
  bridgeRequests.filter((r) => r.method === "POST" && r.path === pathname);
const bridgeGrantPosts = (purpose) =>
  bridgePosts("/grants").filter((r) => {
    try {
      return JSON.parse(r.body.toString("utf8") || "{}").purpose === purpose;
    } catch {
      return false;
    }
  });
const bridgeWriteAttemptsTo = () =>
  bridgeRequests.filter((r) => r.method === "POST" && /^\/grants\/[^/]+\/files$/.test(r.path));
const waitFor = async (predicate, timeout = 5000, step = 25) => {
  const start = Date.now();
  while (Date.now() - start < timeout) {
    if (predicate()) {
      return true;
    }
    await wait(step);
  }
  return false;
};
// Open the Files view on `filed` and the Save-to-folder panel. `setup` runs after reset2 and
// before the Files requests, so a test can seed a diff/destination/change set.
async function openSaveFolder(options = {}) {
  await reset2(
    [probeBase(), benchBase(), filedBase()],
    options.overrides || {},
    { hostBridge: bridgeFixture() },
  );
  diffBySession.filed = options.diff === undefined ? defaultDiff() : options.diff;
  if (options.setup) {
    options.setup();
  }
  click2(row2("filed"));
  await wait(180);
  click2(q2("#files-toggle"));
  await wait(320);
  assert(q2("#files-save-folder") !== null, "save folder: the Files view has Save to folder…");
  click2(q2("#files-save-folder"));
  await waitFor(() => q2("#save-candidates") !== null || q2("#save-empty") !== null);
  await wait(100);
}
async function openSnapshotFolder(options = {}) {
  await reset2(
    [probeBase(), benchBase(), filedBase()],
    options.overrides || {},
    { hostBridge: bridgeFixture() },
  );
  click2(q2("#new-session"));
  await wait(120);
  if (options.setup) {
    options.setup();
  }
  return q2("#open-folder");
}

// B0. The fake bridge is a real HTTP server: CORS preflight + Origin allowlist + bearer auth,
// and the UI's own bridge calls carry the Origin header and get CORS headers back.
{
  const pre = await realFetch(bridgeBase + "/grants", {
    method: "OPTIONS",
    headers: { Origin: BRIDGE_ORIGIN },
  });
  assert(
    pre.status === 204 &&
      pre.headers.get("access-control-allow-origin") === BRIDGE_ORIGIN &&
      (pre.headers.get("access-control-allow-methods") ?? "").includes("POST") &&
      (pre.headers.get("access-control-allow-headers") ?? "").includes("authorization"),
    "bridge http: OPTIONS preflight returns 204 with CORS allow headers",
    "status=" + pre.status + " origin=" + pre.headers.get("access-control-allow-origin"),
  );
  const preBad = await realFetch(bridgeBase + "/health", {
    method: "OPTIONS",
    headers: { Origin: "http://evil.example" },
  });
  assert(
    preBad.status === 403 && preBad.headers.get("access-control-allow-origin") === null,
    "bridge http: a disallowed Origin is refused without CORS headers",
  );
  const unauth = await realFetch(bridgeBase + "/grants", {
    method: "POST",
    headers: { "Content-Type": "application/json", Origin: BRIDGE_ORIGIN },
    body: JSON.stringify({ purpose: "save" }),
  });
  assert(
    unauth.status === 401 && unauth.headers.get("www-authenticate") === "Bearer",
    "bridge http: missing bearer token is 401 with WWW-Authenticate",
    "status=" + unauth.status,
  );
}

// B1. No bridge (host_bridge:null, the K8s/remote/older-console case) hides both folder
// controls, shows the fact, and never calls a bridge. A malformed host_bridge object is treated
// as no bridge with the invalid-bridge fact (and is never contacted).
await reset2([probeBase(), benchBase(), filedBase()]);
click2(row2("probe"));
await wait(160);
click2(q2("#files-toggle"));
await wait(320);
assert(q2("#files-save-folder") === null, "bridge gating: no bridge hides Save to folder");
assert(
  (q2("#save-folder-unavailable")?.textContent ?? "").includes("not available"),
  "bridge gating: the Files view shows the no-bridge fact",
  q2("#save-folder-unavailable")?.textContent,
);
click2(q2("#new-session"));
await wait(120);
assert(q2("#open-folder") === null, "bridge gating: no bridge hides Open a folder");
assert(
  (q2("#open-folder-unavailable")?.textContent ?? "").includes("not available"),
  "bridge gating: the New form shows the no-bridge fact",
  q2("#open-folder-unavailable")?.textContent,
);
assert(
  bridgeRequests.length === 0 && q2("#folder-snapshot") === null,
  "bridge gating: no bridge request is made on connect or form open",
  "requests=" + bridgeRequests.length,
);
click2(q2("#cancel-new"));
await wait(80);

await reset2([probeBase(), benchBase(), filedBase()], {}, {
  hostBridge: { url: "https://127.0.0.1:9", token: "not-a-loopback-bridge" },
});
click2(row2("probe"));
await wait(160);
click2(q2("#files-toggle"));
await wait(320);
assert(q2("#files-save-folder") === null, "invalid bridge: Save to folder is hidden");
assert(
  (q2("#save-folder-unavailable")?.textContent ?? "").includes("invalid local host bridge"),
  "invalid bridge: the Files view shows the invalid-bridge fact",
  q2("#save-folder-unavailable")?.textContent,
);
click2(q2("#new-session"));
await wait(120);
assert(q2("#open-folder") === null, "invalid bridge: Open a folder is hidden");
assert(
  (q2("#open-folder-unavailable")?.textContent ?? "").includes("invalid local host bridge"),
  "invalid bridge: the New form shows the invalid-bridge fact",
);
assert(bridgeRequests.length === 0, "invalid bridge: the bridge is never contacted");
click2(q2("#cancel-new"));
await wait(80);

// B2. Open a folder: picker cancel, picker 503 fact, summary with skipped entries (no upload
// or file read before confirm), confirm uploads every manifest file through the staging API
// with its SHA-256 and bytes, appends chips without a Run-commands tick, and Create then
// reuses the uploaded ids while uploading only the browser-picked file.
{
  const openButton = await openSnapshotFolder();
  assert(openButton !== null, "open folder: the control exists when the bridge is present");
  assert(openButton?.textContent === "Open a folder…", "open folder: the button label", openButton?.textContent);
  pickFiles([fileOf("local.txt", "local draft\n")]);
  await wait(80);
  assert(chipNames().join(",") === "local.txt", "open folder: a browser-picked chip is staged first");

  // Picker cancel: no change and no error.
  bridgeSnapshotCancelled = true;
  let mark = bridgeRequests.length;
  let callMark = calls.length;
  click2(q2("#open-folder"));
  await waitFor(() => bridgeRequests.length > mark);
  await wait(140);
  assert(q2("#folder-snapshot") === null, "open folder cancel: no summary panel");
  assert((q2("#folder-error")?.textContent ?? "") === "", "open folder cancel: no error");
  assert((q2("#notice")?.textContent ?? "") === "", "open folder cancel: no notice");
  assert(
    bridgeFilesRead.length === 0 && uploadPosts(callMark).length === 0 && uploadPuts(callMark).length === 0,
    "open folder cancel: nothing is read or uploaded",
  );

  // Picker failure (503, no native picker): a fact in the panel and notice, still no uploads.
  bridgeSnapshotCancelled = false;
  bridgeGrantErrorStatus = 503;
  callMark = calls.length;
  click2(q2("#open-folder"));
  await waitFor(() => (q2("#folder-error")?.textContent ?? "").length > 0);
  await wait(100);
  assert(
    (q2("#folder-error")?.textContent ?? "").includes("could not open the folder picker") &&
      (q2("#folder-error")?.textContent ?? "").includes("no native folder picker available"),
    "open folder error: the picker 503 is a fact in #folder-error",
    q2("#folder-error")?.textContent,
  );
  assert(
    q2("#folder-snapshot") !== null && q2("#folder-snapshot-confirm") === null,
    "open folder error: the panel shows the error without a confirm action",
  );
  assert(
    uploadPosts(callMark).length === 0 && bridgeFilesRead.length === 0,
    "open folder error: nothing is read or uploaded",
  );
  click2(q2("#folder-snapshot-cancel"));
  await wait(100);
  assert(q2("#folder-snapshot") === null, "open folder cancel: closes the error panel");
  assert((q2("#notice")?.textContent ?? "") === "", "open folder cancel: clears the picker error notice");

  // Summary: the grant's name, counts and skipped list; Freehand copy; no upload yet.
  bridgeGrantErrorStatus = 0;
  const grantMark = bridgeRequests.length;
  const summaryCallMark = calls.length;
  click2(q2("#open-folder"));
  await waitFor(() => q2("#folder-snapshot") !== null);
  await wait(100);
  assert(q2("#folder-name")?.textContent === "project-notes", "open folder summary: the folder name is shown", q2("#folder-name")?.textContent);
  assert(
    (q2("#folder-summary")?.textContent ?? "").includes("2 files") &&
      (q2("#folder-summary")?.textContent ?? "").includes("skipped 2 entries"),
    "open folder summary: counts and skipped entries are shown",
    q2("#folder-summary")?.textContent,
  );
  const skippedText = q2("#folder-skipped")?.textContent ?? "";
  assert(
    skippedText.includes(".env") &&
      skippedText.includes("secret pattern (never snapshotted)") &&
      skippedText.includes("node_modules") &&
      skippedText.includes("skipped build directory"),
    "open folder summary: skipped paths and reasons are listed",
    skippedText,
  );
  assert(q2("#folder-snapshot-confirm")?.textContent === "Snapshot 2 files", "open folder summary: the confirm label names the count", q2("#folder-snapshot-confirm")?.textContent);
  assert(q2("#folder-snapshot-confirm")?.disabled === false, "open folder summary: confirm is enabled");
  assert(
    (q2("#folder-snapshot")?.textContent ?? "").includes("nothing is run automatically") &&
      (q2("#folder-snapshot")?.textContent ?? "").includes("sources"),
    "open folder summary: Freehand copy says the folder is sources and nothing runs automatically",
  );
  assert(
    uploadPosts(summaryCallMark).length === 0 &&
      uploadPuts(summaryCallMark).length === 0 &&
      bridgeFilesRead.length === 0 &&
      !bridgeRequests.slice(grantMark).some((r) => r.method === "GET" && /^\/grants\/[^/]+$/.test(r.path)),
    "open folder summary: no manifest read, file read or upload happens before confirm",
  );
  const snapGrantReq = bridgeGrantPosts("snapshot").slice(-1)[0];
  assert(
    snapGrantReq &&
      snapGrantReq.headers.authorization === "Bearer " + BRIDGE_TOKEN &&
      !JSON.stringify(snapGrantReq.headers).includes("devtoken") &&
      !snapGrantReq.body.toString("utf8").includes("devtoken"),
    "open folder: the grant request carries the bridge token and never the console token",
  );
  assert(
    !String(snapGrantReq?.headers.host ?? "").includes("devtoken") &&
      !String(snapGrantReq?.headers.authorization ?? "").includes("devtoken"),
    "open folder: no bridge request carries the console token",
  );

  // Confirm: read the manifest + each file, stage each with {name,size,sha256}, PUT bytes.
  const confirmMark = calls.length;
  click2(q2("#folder-snapshot-confirm"));
  await waitFor(() => q2("#folder-snapshot") === null && chipNames().length === 3, 6000);
  await wait(160);
  assert(bridgeFilesRead.join(",") === "docs/plan.txt,notes.md", "open folder confirm: files are read in manifest order", bridgeFilesRead.join(","));
  assert(chipNames().join(",") === "local.txt,docs/plan.txt,notes.md", "open folder confirm: snapshot files append to the staged list as relative paths", chipNames().join(","));
  assert(chipStates().join(",") === "ready,uploaded,uploaded", "open folder confirm: snapshot chips are uploaded and the existing chip is kept", chipStates().join(","));
  assert(q2("#folder-progress") === null && q2("#folder-error") === null, "open folder confirm: the panel and progress are cleared on success");
  const snapPosts = uploadPosts(confirmMark);
  const snapPuts = uploadPuts(confirmMark);
  assert(snapPosts.length === 2 && snapPuts.length === 2, "open folder confirm: each file is staged and PUT", "posts=" + snapPosts.length + " puts=" + snapPuts.length);
  const manifest = bridgeManifest();
  const stagedByName = new Map();
  for (const entry of uploads.values()) {
    stagedByName.set(entry.name, entry);
  }
  for (const row of manifest) {
    const staging = snapPosts
      .map((call) => JSON.parse(call.init.body))
      .find((body) => body.name === row.path);
    assert(
      staging && staging.size === row.size && staging.sha256 === row.sha256,
      "open folder confirm: POST /api/uploads carries name, size and the manifest sha256 for " + row.path,
      JSON.stringify(staging ?? null),
    );
    const entry = stagedByName.get(row.path);
    assert(
      entry &&
        entry.state === "complete" &&
        entry.staged_sha256 === row.sha256 &&
        entry.sha256 === row.sha256 &&
        Buffer.compare(entry.content, bridgeFiles.get(row.path)) === 0,
      "open folder confirm: the console received the bridge bytes and sha256 for " + row.path,
      entry ? "staged=" + entry.staged_sha256 + " actual=" + entry.sha256 + " bytes=" + entry.content?.length : "missing",
    );
  }
  assert(
    snapPuts.every((call) => call.init.headers?.Authorization === "Bearer devtoken" && call.init.headers?.["Content-Type"] === "application/octet-stream"),
    "open folder confirm: PUT carries the console token and octet-stream",
  );
  assert(q2("#new-allow-shell")?.checked === false, "open folder confirm: Run commands is never ticked automatically");
  assert(q2("#create-session")?.disabled === true, "open folder confirm: Create stays blocked until Run commands is ticked");
  assert(
    !(q2("#app")?.textContent ?? "").includes(BRIDGE_TOKEN),
    "open folder: the bridge token is never rendered in the DOM",
  );
  assert(
    !calls
      .filter((call) => String(call.url).startsWith("/api/"))
      .some(
        (call) =>
          String(call.url).includes(BRIDGE_TOKEN) ||
          JSON.stringify(call.init?.headers ?? {}).includes(BRIDGE_TOKEN) ||
          (typeof call.init?.body === "string" && call.init.body.includes(BRIDGE_TOKEN)),
      ),
    "open folder: the bridge token is never sent to the console",
  );
  assert(
    bridgeRequests.every(
      (req) =>
        req.headers.authorization === "Bearer " + BRIDGE_TOKEN &&
        !JSON.stringify(req.headers).includes("devtoken") &&
        !req.body.toString("utf8").includes("devtoken"),
    ) && bridgeCorsOk,
    "open folder: every bridge request is bearer-authenticated and origin-allowed, and never carries the console token",
  );

  // Consent + Create: unchanged flow; only the browser-picked chip uploads now, the snapshot
  // ids are reused in chip order.
  setCheck2(q2("#new-allow-shell"), true);
  await wait(80);
  assert(q2("#create-session")?.disabled === false, "open folder consent: ticking Run commands enables Create");
  type2(q2("#new-task"), "use the folder");
  const createMark = calls.length;
  click2(q2("#create-session"));
  await waitFor(() => q2("#new-task") === null, 6000);
  await wait(120);
  const createPosts = uploadPosts(createMark);
  const created = sessionPosts(createMark);
  const createdBody = JSON.parse(created[0]?.init?.body ?? "{}");
  assert(
    createPosts.length === 1 && JSON.parse(createPosts[0].init.body).name === "local.txt",
    "open folder create: only the browser-picked file is uploaded at Create time",
    JSON.stringify(createPosts.map((call) => JSON.parse(call.init.body))),
  );
  assert(
    created.length === 1 &&
      createdBody.task === "use the folder" &&
      createdBody.allow_shell === true &&
      Array.isArray(createdBody.sources) &&
      createdBody.sources.length === 3 &&
      createdBody.sources[0]?.upload_id === "up_03" &&
      createdBody.sources[1]?.upload_id === "up_01" &&
      createdBody.sources[2]?.upload_id === "up_02",
    "open folder create: sources are the three staged ids in chip order with allow_shell:true",
    JSON.stringify(createdBody),
  );
  assert(row2("fresh")?.classList.contains("selected") === true, "open folder create: the new session is selected");
  assert(q2("#notice")?.textContent === "started fresh", "open folder create: the start confirmation is shown", q2("#notice")?.textContent);
}

// B3. Empty folder: summary + disabled confirm + "The folder is empty"; nothing is read.
{
  await openSnapshotFolder({ setup: () => { bridgeSnapshotEmpty = true; } });
  click2(q2("#open-folder"));
  await waitFor(() => q2("#folder-snapshot") !== null);
  await wait(100);
  assert(
    (q2("#folder-summary")?.textContent ?? "").includes("0 files"),
    "open folder empty: the summary shows 0 files",
    q2("#folder-summary")?.textContent,
  );
  assert(q2("#folder-empty")?.textContent === "The folder is empty", "open folder empty: the panel says the folder is empty");
  assert(q2("#folder-snapshot-confirm")?.disabled === true, "open folder empty: confirm is disabled");
  assert(q2("#folder-snapshot-confirm")?.textContent === "Snapshot 0 files", "open folder empty: the confirm label shows 0");
  const emptyMark = calls.length;
  click2(q2("#folder-snapshot-confirm"));
  await wait(150);
  assert(bridgeFilesRead.length === 0 && uploadPosts(emptyMark).length === 0, "open folder empty: nothing is read or uploaded");
  click2(q2("#folder-snapshot-cancel"));
  await wait(80);
}

// B4. Snapshot failure cleanup: a failed PUT deletes the uploads already staged, keeps the
// existing staged chips, keeps the grant/summary for a retry, and never adds a chip; the retry
// succeeds. A file changed since the snapshot is a 409 fact and also cleans up.
{
  await openSnapshotFolder();
  pickFiles([fileOf("keep.txt", "keep me\n")]);
  await wait(80);
  click2(q2("#open-folder"));
  await waitFor(() => q2("#folder-snapshot") !== null);
  await wait(80);
  putFailNames.add("notes.md");
  const failMark = calls.length;
  click2(q2("#folder-snapshot-confirm"));
  await waitFor(() => (q2("#folder-error")?.textContent ?? "").length > 0, 6000);
  await waitFor(() => uploads.size === 0, 3000);
  await wait(120);
  assert(
    (q2("#folder-error")?.textContent ?? "").includes("could not upload notes.md") &&
      (q2("#folder-error")?.textContent ?? "").includes("HTTP 500") &&
      (q2("#folder-error")?.textContent ?? "").includes("content refused for notes.md"),
    "snapshot failure: the error names the file, status and console sentence",
    q2("#folder-error")?.textContent,
  );
  assert(chipNames().join(",") === "keep.txt", "snapshot failure: existing staged chips are preserved and no snapshot chip is added", chipNames().join(","));
  assert(q2("#folder-snapshot") !== null && q2("#folder-snapshot-confirm")?.disabled === false, "snapshot failure: the summary stays and confirm is usable again");
  assert(bridgeGrants.size === 1, "snapshot failure: the bridge grant remains for the retry");
  const deleteCalls = calls.filter((call) => call.method === "DELETE" && String(call.url).startsWith("/api/uploads/"));
  assert(
    deleteCalls.some((call) => call.url === "/api/uploads/up_01") && deleteCalls.some((call) => call.url === "/api/uploads/up_02"),
    "snapshot failure: already-created uploads are deleted best-effort",
    JSON.stringify(deleteCalls.map((call) => call.url)),
  );
  assert(sessionPosts(failMark).length === 0, "snapshot failure: no session is created");
  // Retry the same grant: it succeeds without a new picker grant.
  click2(q2("#folder-snapshot-confirm"));
  await waitFor(() => q2("#folder-snapshot") === null && chipNames().length === 3, 6000);
  await wait(120);
  assert(bridgeGrants.size === 1, "snapshot retry: the same bridge grant is reused");
  assert(chipNames().join(",") === "keep.txt,docs/plan.txt,notes.md", "snapshot retry: chips are appended in manifest order", chipNames().join(","));
  click2(q2("#cancel-new"));
  await waitFor(() => uploads.size === 0, 3000);
  await wait(80);
  assert(q2("#new-session") !== null, "snapshot retry: cancelling the form closes it and drops its staging");
}
{
  await openSnapshotFolder();
  bridgeChangedSnapshotFiles.add("notes.md");
  click2(q2("#open-folder"));
  await waitFor(() => q2("#folder-snapshot") !== null);
  await wait(80);
  click2(q2("#folder-snapshot-confirm"));
  await waitFor(() => (q2("#folder-error")?.textContent ?? "").length > 0, 6000);
  await waitFor(() => uploads.size === 0, 3000);
  await wait(120);
  assert(
    (q2("#folder-error")?.textContent ?? "").includes("file changed since snapshot: notes.md") &&
      (q2("#folder-error")?.textContent ?? "").includes("re-pick the folder"),
    "snapshot changed file: the bridge's 409 sentence is a fact",
    q2("#folder-error")?.textContent,
  );
  assert(chipNames().length === 0 && uploads.size === 0, "snapshot changed file: earlier uploads are cleaned up and no chip is added");
  assert(q2("#folder-snapshot") !== null, "snapshot changed file: the summary stays for a retry/re-pick");
  click2(q2("#folder-snapshot-cancel"));
  await wait(80);
}

// B5. Save to folder: candidates (artifacts checked, changed unchecked, deduped), picker
// cancel/error/grant, background-poll preservation, and cancel forgetting the destination.
{
  await openSaveFolder({
    diff: saveDiff,
    overrides: { filed: { running: true, status: "running" } },
  });
  assert(
    q2("#save-folder-panel") !== null && q2("#save-panel-title")?.textContent === "Save to folder",
    "save folder: the inline panel is open with its title",
  );
  assert(
    savePaths().join(",") === "outputs/report.md,outputs/chart.png,outputs/archive.bin,notes.md,src/app.py",
    "save folder candidates: artifacts first then changed files, deduped by path",
    savePaths().join(","),
  );
  assert(
    saveKinds().join(",") === "artifact,artifact,artifact,changed,changed",
    "save folder candidates: artifact/changed kinds are marked",
    saveKinds().join(","),
  );
  assert(saveChecked() === "11100", "save folder candidates: artifacts checked, changed unchecked", saveChecked());
  assert(
    (q2('label[for="save-file-0"]')?.textContent ?? "").includes("outputs/report.md") &&
      (q2('label[for="save-file-0"]')?.textContent ?? "").includes("artifact"),
    "save folder candidates: the artifact label includes its path and kind",
    q2('label[for="save-file-0"]')?.textContent,
  );
  assert(
    (q2('label[for="save-file-3"]')?.textContent ?? "").includes("notes.md") &&
      (q2('label[for="save-file-3"]')?.textContent ?? "").includes("changed file"),
    "save folder candidates: the changed-file label includes its path and kind",
    q2('label[for="save-file-3"]')?.textContent,
  );
  assert(q2("#save-destination")?.textContent === "No folder chosen yet.", "save folder: no destination yet", q2("#save-destination")?.textContent);
  assert(q2("#save-confirm")?.disabled === true, "save folder: Save is disabled until a destination is chosen");
  assert(q2("#save-confirm")?.textContent === "Save 3 files", "save folder: the confirm label counts the checked files", q2("#save-confirm")?.textContent);
  assert(q2("#save-confirm-overwrite") === null && q2("#save-warning") === null, "save folder: no overwrite warning before a plan");
  assert(
    bridgeWriteAttempts.length === 0 && bridgeWrites.length === 0 && bridgePosts("/grants").length === 0,
    "save folder: opening the panel plans and writes nothing",
  );
  assert(
    !q2("#save-candidates")?.textContent.includes("[object Object]") && !q2("#app")?.textContent.includes(BRIDGE_TOKEN),
    "save folder: no object artefacts and no bridge token in the DOM",
  );

  // Picker cancel: no change, no error.
  bridgeSaveCancelled = true;
  const cancelMark = bridgeRequests.length;
  click2(q2("#save-pick-folder"));
  await waitFor(() => bridgeRequests.length > cancelMark);
  await wait(120);
  assert(q2("#save-destination")?.textContent === "No folder chosen yet.", "save picker cancel: the destination is unchanged");
  assert((q2("#save-error")?.textContent ?? "") === "", "save picker cancel: no error is shown");
  bridgeSaveCancelled = false;

  // Picker error 503: a fact, destination unchanged, no auto write.
  bridgeGrantErrorStatus = 503;
  click2(q2("#save-pick-folder"));
  await waitFor(() => (q2("#save-error")?.textContent ?? "").length > 0);
  await wait(80);
  assert(
    (q2("#save-error")?.textContent ?? "").includes("could not open the folder picker") &&
      (q2("#save-error")?.textContent ?? "").includes("no native folder picker available"),
    "save picker error: the 503 is a fact in #save-error",
    q2("#save-error")?.textContent,
  );
  assert(q2("#save-destination")?.textContent === "No folder chosen yet.", "save picker error: the destination is unchanged");
  bridgeGrantErrorStatus = 0;

  // Successful grant: the destination name appears and Save becomes usable.
  const pickMark = bridgeRequests.length;
  click2(q2("#save-pick-folder"));
  await waitFor(() => (q2("#save-destination")?.textContent ?? "").includes("exports"));
  await wait(80);
  assert(q2("#save-destination")?.textContent === "Destination: exports", "save picker: the destination name is shown", q2("#save-destination")?.textContent);
  assert(q2("#save-error") === null, "save picker: the previous picker error is cleared");
  assert(q2("#save-confirm")?.disabled === false, "save picker: Save is enabled with a destination and checked files");
  const saveGrantReq = bridgeGrantPosts("save").slice(-1)[0];
  assert(
    saveGrantReq &&
      saveGrantReq.headers.authorization === "Bearer " + BRIDGE_TOKEN &&
      JSON.parse(saveGrantReq.body.toString("utf8") || "{}").purpose === "save" &&
      !JSON.stringify(saveGrantReq.headers).includes("devtoken"),
    "save picker: POST /grants {purpose:'save'} carries only the bridge token",
  );
  assert(bridgeWriteAttempts.length === 0 && bridgeWrites.length === 0, "save picker: choosing a destination writes nothing");

  // Background polling must preserve the checks and the destination.
  setCheck2(q2("#save-file-2"), false);
  await wait(60);
  setCheck2(q2("#save-file-3"), true);
  await wait(80);
  assert(saveChecked() === "11010", "save folder: toggling checkboxes updates the selection", saveChecked());
  assert(q2("#save-confirm")?.textContent === "Save 3 files", "save folder: the label follows the checked count", q2("#save-confirm")?.textContent);
  await wait(1800);
  assert(
    q2("#save-folder-panel") !== null &&
      q2("#save-destination")?.textContent === "Destination: exports" &&
      saveChecked() === "11010",
    "save folder: background polling preserves the panel, destination and checkbox choices",
    "checked=" + saveChecked() + " dest=" + q2("#save-destination")?.textContent,
  );

  // Cancel closes the panel and forgets the destination/grant; reopening starts fresh.
  click2(q2("#save-cancel"));
  await wait(100);
  assert(q2("#save-folder-panel") === null, "save cancel: the panel closes");
  click2(q2("#files-save-folder"));
  await waitFor(() => q2("#save-folder-panel") !== null);
  await wait(80);
  assert(q2("#save-destination")?.textContent === "No folder chosen yet.", "save cancel: the destination is forgotten on reopen");
  assert(saveChecked() === "11100", "save cancel: the checks reset to artifact-checked defaults on reopen", saveChecked());
  assert(bridgeWriteAttempts.length === 0 && bridgeWrites.length === 0, "save cancel: nothing is written");
  click2(q2("#save-cancel"));
  await wait(80);
}

// B6. Save with no conflicts: fetch artifact bytes from the console, plan, write with
// confirm=0, preserve relative paths and bytes, close on success with the exact notice.
{
  await openSaveFolder({ diff: saveDiff });
  click2(q2("#save-pick-folder"));
  await waitFor(() => (q2("#save-destination")?.textContent ?? "").includes("exports"));
  await wait(80);
  assert(bridgeWrites.length === 0 && bridgeWriteAttempts.length === 0, "save success: nothing is written before Save is pressed");
  const saveMark = calls.length;
  click2(q2("#save-confirm"));
  await waitFor(() => q2("#save-folder-panel") === null, 6000);
  await wait(140);
  assert(bridgeWrites.length === 3, "save success: one write per selected artifact", "writes=" + bridgeWrites.length);
  assert(
    bridgeWrites.map((write) => write.path).join(",") === "outputs/report.md,outputs/chart.png,outputs/archive.bin",
    "save success: workspace-relative paths and order are preserved under the destination",
    bridgeWrites.map((write) => write.path).join(","),
  );
  assert(bridgeWrites.every((write) => write.confirm === false), "save success: no-conflict writes use confirm=0");
  assert(
    Buffer.compare(bridgeDestinationFiles.get("outputs/report.md"), Buffer.from(fileTexts["outputs/report.md"])) === 0 &&
      Buffer.compare(bridgeDestinationFiles.get("outputs/chart.png"), Buffer.from(chartBytes)) === 0 &&
      Buffer.compare(bridgeDestinationFiles.get("outputs/archive.bin"), Buffer.from(fileTexts["outputs/archive.bin"])) === 0,
    "save success: the destination received the console bytes verbatim",
  );
  const planReq = bridgePosts("/grants/save_01/plan");
  assert(
    planReq.length === 1 &&
      JSON.parse(planReq[0].body.toString("utf8") || "{}").paths.join(",") === "outputs/report.md,outputs/chart.png,outputs/archive.bin",
    "save success: plan receives the selected paths in order",
    planReq.length ? planReq[0].body.toString("utf8") : "no plan",
  );
  const artifactGets = calls
    .slice(saveMark)
    .filter((call) => call.method === "GET" && /^\/api\/sessions\/filed\/artifacts\/art_/.test(String(call.url)));
  assert(artifactGets.length === 3, "save success: bytes come from the console artifact download endpoint", "gets=" + artifactGets.length);
  assert(q2("#notice")?.textContent === "Saved 3 file(s) to exports", "save success: the exact confirmation notice is shown", q2("#notice")?.textContent);
  assert(q2("#notice")?.classList.contains("ok") === true, "save success: the notice is a confirming colour");
  assert(q2("#files-view") !== null, "save success: the Files view stays open");
  assert(
    !(q2("#app")?.textContent ?? "").includes(BRIDGE_TOKEN) &&
      !calls
        .filter((call) => String(call.url).startsWith("/api/"))
        .some(
          (call) =>
            String(call.url).includes(BRIDGE_TOKEN) ||
            JSON.stringify(call.init?.headers ?? {}).includes(BRIDGE_TOKEN) ||
            (typeof call.init?.body === "string" && call.init.body.includes(BRIDGE_TOKEN)),
        ),
    "save success: the bridge token never appears in the DOM or a console request",
  );
  assert(
    bridgeRequests.every(
      (req) =>
        req.headers.authorization === "Bearer " + BRIDGE_TOKEN &&
        !JSON.stringify(req.headers).includes("devtoken") &&
        !req.body.toString("utf8").includes("devtoken"),
    ) && bridgeCorsOk,
    "save success: every bridge request uses the bridge bearer and never the console token",
  );
}

// B7. Overwrite warning: an existing destination requires the explicit Overwrite and save;
// nothing is written or overwritten before that click, then confirm=1 writes the new bytes.
{
  await openSaveFolder({
    diff: saveDiff,
    setup: () => {
      bridgeDestinationFiles.set("outputs/report.md", Buffer.from("old report"));
    },
  });
  // Select only outputs/report.md.
  setCheck2(q2("#save-file-1"), false);
  await wait(50);
  setCheck2(q2("#save-file-2"), false);
  await wait(60);
  assert(q2("#save-confirm")?.textContent === "Save 1 file", "overwrite: the label counts one selected file", q2("#save-confirm")?.textContent);
  click2(q2("#save-pick-folder"));
  await waitFor(() => (q2("#save-destination")?.textContent ?? "").includes("exports"));
  await wait(80);
  click2(q2("#save-confirm"));
  await waitFor(() => q2("#save-confirm-overwrite") !== null, 5000);
  await wait(120);
  assert(bridgeWrites.length === 0 && bridgeWriteAttempts.length === 0, "overwrite: nothing is written while awaiting confirmation");
  assert(bridgeDestinationFiles.get("outputs/report.md").toString() === "old report", "overwrite: the existing file is untouched before confirmation");
  assert(
    (q2("#save-warning")?.textContent ?? "").includes("Overwrite: outputs/report.md"),
    "overwrite: the warning names the overwritten path as a fact",
    q2("#save-warning")?.textContent,
  );
  assert(q2("#save-confirm-overwrite")?.textContent === "Overwrite and save", "overwrite: the explicit confirmation button is shown", q2("#save-confirm-overwrite")?.textContent);
  assert(q2("#save-confirm")?.disabled === true, "overwrite: the normal Save is disabled while the warning is pending");
  assert(q2("#save-folder-panel") !== null && q2("#save-destination")?.textContent === "Destination: exports", "overwrite: the panel and destination stay open");
  assert((q2("#notice")?.textContent ?? "") === "", "overwrite: no success notice before confirmation");
  click2(q2("#save-confirm-overwrite"));
  await waitFor(() => q2("#save-folder-panel") === null, 6000);
  await wait(140);
  assert(
    bridgeWrites.length === 1 && bridgeWrites[0].confirm === true && bridgeWrites[0].path === "outputs/report.md",
    "overwrite: the explicit confirmation writes with confirm=1",
    JSON.stringify(bridgeWrites.map((write) => ({ path: write.path, confirm: write.confirm }))),
  );
  assert(Buffer.compare(bridgeDestinationFiles.get("outputs/report.md"), Buffer.from(fileTexts["outputs/report.md"])) === 0, "overwrite: the destination now holds the new bytes");
  assert(q2("#notice")?.textContent === "Saved 1 file(s) to exports", "overwrite: the success notice is shown", q2("#notice")?.textContent);
}

// B8. Changed since snapshot: the plan's changed-since-snapshot fact joins the warning and
// also requires explicit confirmation; confirm=1 writes the new bytes.
{
  await openSaveFolder({
    diff: saveDiff,
    setup: () => {
      bridgeDestinationFiles.set("notes.md", Buffer.from("old destination notes"));
      bridgeChangedSnapshotFiles.add("notes.md");
    },
  });
  for (const selector of ["#save-file-0", "#save-file-1", "#save-file-2"]) {
    setCheck2(q2(selector), false);
    await wait(50);
  }
  setCheck2(q2("#save-file-3"), true);
  await wait(80);
  assert(saveChecked() === "00010", "changed-since: only the changed file notes.md is selected", saveChecked());
  assert(q2("#save-confirm")?.textContent === "Save 1 file", "changed-since: the label counts one selected file");
  click2(q2("#save-pick-folder"));
  await waitFor(() => (q2("#save-destination")?.textContent ?? "").includes("exports"));
  await wait(80);
  click2(q2("#save-confirm"));
  await waitFor(() => q2("#save-confirm-overwrite") !== null, 5000);
  await wait(120);
  const warning = q2("#save-warning")?.textContent ?? "";
  assert(
    warning.includes("Overwrite: notes.md") && warning.includes("Changed since snapshot: notes.md"),
    "changed-since: the warning lists both the overwrite and the changed-since-snapshot facts",
    warning,
  );
  assert(bridgeWrites.length === 0, "changed-since: nothing is written before confirmation");
  assert(bridgeDestinationFiles.get("notes.md").toString() === "old destination notes", "changed-since: the destination file is untouched before confirmation");
  click2(q2("#save-confirm-overwrite"));
  await waitFor(() => q2("#save-folder-panel") === null, 6000);
  await wait(140);
  assert(
    bridgeWrites.length === 1 && bridgeWrites[0].confirm === true && bridgeWrites[0].path === "notes.md",
    "changed-since: the confirmation writes with confirm=1",
    JSON.stringify(bridgeWrites.map((write) => ({ path: write.path, confirm: write.confirm }))),
  );
  assert(Buffer.compare(bridgeDestinationFiles.get("notes.md"), Buffer.from(fileTexts["notes.md"])) === 0, "changed-since: the destination now holds the workspace file's bytes");
  assert(q2("#notice")?.textContent === "Saved 1 file(s) to exports", "changed-since: the success notice is shown", q2("#notice")?.textContent);
}

// B9. A 409 at write time (the target appeared between plan and write): the browser stops,
// re-plans, shows the warning, reports partial facts, and never retries without a click.
{
  await openSaveFolder({
    diff: saveDiff,
    setup: () => {
      bridgeForce409Paths.add("outputs/report.md");
    },
  });
  setCheck2(q2("#save-file-1"), false);
  await wait(50);
  setCheck2(q2("#save-file-2"), false);
  await wait(60);
  click2(q2("#save-pick-folder"));
  await waitFor(() => (q2("#save-destination")?.textContent ?? "").includes("exports"));
  await wait(80);
  click2(q2("#save-confirm"));
  await waitFor(() => q2("#save-confirm-overwrite") !== null, 6000);
  await wait(160);
  assert(bridgeWriteAttempts.length === 1 && bridgeWriteAttempts[0].confirm === false, "409: no automatic retry after the conflict", "attempts=" + bridgeWriteAttempts.length);
  assert(bridgeWrites.length === 0, "409: the conflicting write is not counted as written");
  assert(
    (q2("#save-warning")?.textContent ?? "").includes("Overwrite: outputs/report.md"),
    "409: re-planning shows the overwrite warning for the conflicting path",
    q2("#save-warning")?.textContent,
  );
  const err409 = q2("#save-error")?.textContent ?? "";
  assert(
    err409.includes("Failed: outputs/report.md") && err409.includes("file exists: outputs/report.md"),
    "409: the failure fact names the path and the bridge's conflict sentence",
    err409,
  );
  assert((q2("#save-result")?.textContent ?? "").includes("No files were written."), "409: the result reports that nothing was written", q2("#save-result")?.textContent);
  const plans = bridgePosts("/grants/save_01/plan");
  assert(plans.length >= 2, "409: the browser re-planned after the conflict", "plans=" + plans.length);
  assert(q2("#save-folder-panel") !== null && q2("#save-destination")?.textContent === "Destination: exports", "409: the panel and destination stay open");
  assert((q2("#notice")?.textContent ?? "") === "", "409: no success notice before the explicit confirmation");
  click2(q2("#save-confirm-overwrite"));
  await waitFor(() => q2("#save-folder-panel") === null, 6000);
  await wait(140);
  assert(
    bridgeWriteAttempts.length === 2 && bridgeWriteAttempts[1].confirm === true && bridgeWrites.length === 1 && bridgeWrites[0].confirm === true,
    "409: Overwrite and save retries with confirm=1 and succeeds",
    "attempts=" + bridgeWriteAttempts.length + " writes=" + bridgeWrites.length,
  );
  assert(Buffer.compare(bridgeDestinationFiles.get("outputs/report.md"), Buffer.from(fileTexts["outputs/report.md"])) === 0, "409: the destination holds the overwritten bytes");
  assert(q2("#notice")?.textContent === "Saved 1 file(s) to exports", "409: the success notice is shown after the overwrite", q2("#notice")?.textContent);
}

// B10. Partial failure: the first file is written, the second fails; the panel stays open with
// the destination, the written and failed files are reported, and there is no success notice.
{
  await openSaveFolder({
    diff: saveDiff,
    setup: () => {
      bridgeFailPaths.set("outputs/chart.png", {
        status: 500,
        error: "simulated write failure: outputs/chart.png",
      });
    },
  });
  setCheck2(q2("#save-file-2"), false);
  await wait(60);
  click2(q2("#save-pick-folder"));
  await waitFor(() => (q2("#save-destination")?.textContent ?? "").includes("exports"));
  await wait(80);
  click2(q2("#save-confirm"));
  await waitFor(() => (q2("#save-error")?.textContent ?? "").length > 0, 6000);
  await wait(140);
  assert(
    bridgeWrites.length === 1 && bridgeWrites[0].path === "outputs/report.md" && bridgeWrites[0].confirm === false,
    "partial failure: the successful file is written",
    JSON.stringify(bridgeWrites.map((write) => write.path)),
  );
  assert(
    bridgeWriteAttempts.length === 2 && bridgeWriteAttempts[1].path === "outputs/chart.png",
    "partial failure: the failed file was attempted after the successful one",
    JSON.stringify(bridgeWriteAttempts.map((attempt) => attempt.path)),
  );
  assert(q2("#save-folder-panel") !== null, "partial failure: the panel stays open");
  assert(q2("#save-destination")?.textContent === "Destination: exports", "partial failure: the destination is kept");
  assert(
    (q2("#save-result")?.textContent ?? "").includes("Written: outputs/report.md"),
    "partial failure: the result names the written file",
    q2("#save-result")?.textContent,
  );
  const partialErr = q2("#save-error")?.textContent ?? "";
  assert(
    partialErr.includes("Failed: outputs/chart.png") && partialErr.includes("simulated write failure: outputs/chart.png"),
    "partial failure: the error names the failed file and the bridge's sentence",
    partialErr,
  );
  assert((q2("#notice")?.textContent ?? "") === "", "partial failure: no success notice is shown");
  assert(q2("#save-confirm")?.disabled === false, "partial failure: Save is usable again for a retry");
  assert(q2("#files-view") !== null, "partial failure: the Files view stays open");
  assert(
    bridgeDestinationFiles.has("outputs/report.md") && !bridgeDestinationFiles.has("outputs/chart.png"),
    "partial failure: only the successful file reached the destination",
  );
}

// B11. A changed workspace file that has since been deleted (404 on the download) is skipped
// with a fact; when nothing remains there is no plan or write and the panel stays open.
{
  await openSaveFolder({
    diff: saveDiff,
    setup: () => {
      workspaceBySession.filed.entries = workspaceBySession.filed.entries.filter(
        (entry) => entry.path !== "notes.md",
      );
    },
  });
  for (const selector of ["#save-file-0", "#save-file-1", "#save-file-2"]) {
    setCheck2(q2(selector), false);
    await wait(50);
  }
  setCheck2(q2("#save-file-3"), true);
  await wait(80);
  click2(q2("#save-pick-folder"));
  await waitFor(() => (q2("#save-destination")?.textContent ?? "").includes("exports"));
  await wait(80);
  click2(q2("#save-confirm"));
  await waitFor(() => (q2("#save-result")?.textContent ?? "").length > 0, 5000);
  await wait(140);
  const skipResult = q2("#save-result")?.textContent ?? "";
  assert(
    skipResult.includes("Skipped (no longer in the workspace): notes.md") &&
      skipResult.includes("No files were written."),
    "deleted changed file: the skip is a fact in #save-result and nothing was written",
    skipResult,
  );
  assert(q2("#save-error") === null, "deleted changed file: a skip is a fact, not an error");
  assert(
    bridgeWriteAttempts.length === 0 && bridgeWrites.length === 0 && bridgePosts("/grants/save_01/plan").length === 0,
    "deleted changed file: no plan or write is sent for the skipped file",
  );
  assert(q2("#save-folder-panel") !== null && q2("#save-destination")?.textContent === "Destination: exports", "deleted changed file: the panel and destination stay open");
  assert((q2("#notice")?.textContent ?? "") === "", "deleted changed file: no success notice");
}

// B12. P2 panels are styled by the Luna CSS Style API, not by hand-written view CSS in
// index.html: the served page stays the v0.19.3 base/token layer, the P2 rules are generated
// atoms in the single #luna-css sheet, and the P2 DOM keeps its marker classes first plus
// wired atoms (including the snapshot panel and the selected candidate state).
{
  const servedHtml2 = fs.readFileSync(htmlPath, "utf8");
  const lunaCssNow = q2("style#luna-css")?.textContent ?? "";
  const tokensOf = (el) =>
    (el?.getAttribute("class") ?? "").split(/\s+/).filter(Boolean);
  const inSheet = (token) =>
    lunaCssNow.includes("." + token + "{") || lunaCssNow.includes("." + token + ":");
  const atomWired = (el, markers) => {
    const tokens = tokensOf(el);
    const missing = markers.filter((marker) => !tokens.includes(marker));
    const atoms = tokens.filter((token) => token.startsWith("_"));
    const unwired = atoms.filter((token) => !inSheet(token));
    return el !== null && missing.length === 0 && atoms.length > 0 && unwired.length === 0;
  };
  const p2StaticSelectors = [".open-folder{", ".snapshot-panel{", ".snapshot-skipped{", ".save-folder-panel{", ".save-candidates{", ".save-warning{", ".save-actions{"];
  const p2Decls = ["max-height:120px", "max-height:220px", "background:#241e12", "border:1px solid #5a4a29", "min-height:18px", "accent-color:var(--accent)", "border-radius:9px", "flex:1 1 auto"];
  assert(
    p2StaticSelectors.every((selector) => !servedHtml2.includes(selector)) &&
      !servedHtml2.includes("[object Object]") && q2("style#luna-css") !== null &&
      p2Decls.every((decl) => lunaCssNow.includes(decl)) &&
      /@media\(max-width:520px\)\{\._/.test(lunaCssNow) &&
      !lunaCssNow.includes("[object") && !lunaCssNow.includes("undefined"),
    "migration css: P2 panel CSS is generated atoms in #luna-css (P2 rules and 520px atoms), not hand-written in index.html",
    "static=" + p2StaticSelectors.filter((selector) => servedHtml2.includes(selector)).join(",") +
      " missingDecls=" + p2Decls.filter((decl) => !lunaCssNow.includes(decl)).join(","),
  );
  const saveChecks =
    atomWired(q2("#save-folder-panel"), ["save-folder-panel"]) &&
    atomWired(q2("#save-candidates"), ["save-candidates"]) &&
    atomWired(q2("#save-file-0"), ["save-check"]) &&
    atomWired(q2('label[for="save-file-0"]'), ["save-candidate-label"]) &&
    atomWired(q2("#save-candidates li.selected"), ["save-candidate", "selected"]) &&
    atomWired(q2("#save-result"), ["hint"]) &&
    tokensOf(q2("#save-result")).some((token) => token.startsWith("_") && lunaCssNow.includes("." + token + "{margin:0}"));
  click2(q2("#new-session"));
  await wait(140);
  click2(q2("#open-folder"));
  await waitFor(() => q2("#folder-snapshot") !== null, 4000);
  await wait(100);
  const snapshotChecks =
    atomWired(q2("#open-folder"), ["attach-button", "open-folder"]) &&
    tokensOf(q2("#open-folder")).some((token) => token.startsWith("_") && lunaCssNow.includes("." + token + "{flex:none}")) &&
    atomWired(q2("#folder-snapshot"), ["snapshot-panel"]) &&
    atomWired(q2("#folder-name"), ["snapshot-name"]) &&
    atomWired(q2("#folder-summary"), ["snapshot-summary"]) &&
    atomWired(q2("#folder-skipped"), ["snapshot-skipped"]) &&
    atomWired(q2("#folder-skipped li"), []) &&
    atomWired(q2("#folder-freehand"), ["hint"]) &&
    atomWired(q2("#folder-snapshot-confirm"), ["create"]) &&
    atomWired(q2("#folder-snapshot-cancel"), ["cancel"]);
  assert(
    saveChecks && snapshotChecks,
    "migration css: the P2 snapshot/save panels keep their marker classes first plus wired P2 atoms (selected candidate, panel hints, actions)",
    "panel=" + (q2("#folder-snapshot")?.getAttribute("class") ?? "") + " confirm=" + (q2("#folder-snapshot-confirm")?.getAttribute("class") ?? "") + " save=" + saveChecks,
  );
  click2(q2("#folder-snapshot-cancel"));
  await wait(80);
  click2(q2("#cancel-new"));
  await wait(80);
  assert(
    !(q2("#app")?.textContent ?? "").includes("[object Object]") &&
      qa2("style").length === 2 && doc2.querySelector("style#files-styles") === null &&
      doc2.head.lastElementChild?.id === "luna-css",
    "migration css: P2 panels inject no extra stylesheet, keep one #luna-css and render no [object Object]",
    qa2("style").map((s) => s.id || "(static)").join(","),
  );
}

// =======================================================================================
// ADR 0035 (v0.21.0): person-managed registries — Providers / MCP / Skills / Toolhost.
//
// The fake now serves /api/providers, /api/mcp-servers, /api/skills, /api/skills/import and
// /api/toolhost with the locked contract; actions mutate the fake stores so reloads reflect
// the result. These tests drive the views the way a person does: list, add, edit (credential
// keep vs rotate), set default, delete, MCP tools-JSON validation and allowlist, Git skill
// import, toolhost start/stop/restart + soft failure + external mode, view switching, error
// sentences and 401 handling. Secrets are write-only: the typed values are asserted on the
// request body and never in the rendered DOM afterwards.
// =======================================================================================
await reset2([probeBase(), benchBase()]);
const noticeText = () => q2("#notice")?.textContent ?? "";
const noticeIsOk = () => q2("#notice")?.classList.contains("ok") === true;
const cardIndex = (selector, name) =>
  qa2(selector).findIndex((card) => card.getAttribute("data-name") === name);
const setSelect = (element, value) => {
  element.value = value;
  element.dispatchEvent(new dom2.window.Event("change", { bubbles: true }));
};
const callsFor = (mark, method, path) =>
  calls.slice(mark).filter((call) => call.method === method && String(call.url) === path);
const callBody = (call) => {
  try {
    return JSON.parse(call?.init?.body ?? "null");
  } catch {
    return null;
  }
};
const bodyHasKey = (body, key) => Object.prototype.hasOwnProperty.call(body ?? {}, key);
const sameJson = (a, b) => JSON.stringify(a) === JSON.stringify(b);

// --- A. Sidebar toggles and the Providers view: empty, list, default, add, edit, delete -----

assert(
  q2("#providers-toggle") !== null &&
    q2("#mcp-toggle") !== null &&
    q2("#skills-toggle") !== null &&
    q2("#toolhost-toggle") !== null,
  "registries: the sidebar has Providers, MCP, Skills and Toolhost toggles",
);
assert(
  ["providers", "mcp", "skills", "toolhost"].every((name) => {
    const button = q2("#" + name + "-toggle");
    const tokens = (button?.getAttribute("class") ?? "").split(/\s+/);
    return (
      button.textContent ===
        { providers: "Providers", mcp: "MCP", skills: "Skills", toolhost: "Toolhost" }[name] &&
      tokens.includes("tools-toggle") &&
      tokens.includes(name + "-toggle")
    );
  }),
  "registries: each toggle carries the shared tools-toggle marker + its own marker and label",
);
assert(
  q2("#providers-view") === null &&
    q2("#mcp-view") === null &&
    q2("#skills-view") === null &&
    q2("#toolhost-view") === null,
  "registries: all four views are closed before a toggle is clicked",
);
assert(
  q2("#providers-toggle")?.getAttribute("aria-pressed") !== "true" &&
    q2("#mcp-toggle")?.getAttribute("aria-pressed") !== "true",
  "registries: the toggles start unpressed",
);

// Open Providers on an empty store: one authenticated GET, the empty fact, the write-only hint.
const providersOpenMark = calls.length;
click2(q2("#providers-toggle"));
await wait(260);
assert(
  q2("#providers-view") !== null &&
    q2("#providers-toggle")?.getAttribute("aria-pressed") === "true",
  "providers: the toggle opens #providers-view and presses the toggle",
);
assert(
  callsFor(providersOpenMark, "GET", "/api/providers").length === 1 &&
    callsFor(providersOpenMark, "GET", "/api/providers")[0]?.init?.headers?.Authorization ===
      "Bearer devtoken" &&
    callsFor(providersOpenMark, "GET", "/api/mcp-servers").length === 0 &&
    callsFor(providersOpenMark, "GET", "/api/skills").length === 0 &&
    callsFor(providersOpenMark, "GET", "/api/toolhost").length === 0,
  "providers: opening sends exactly one authenticated GET /api/providers (no other registry calls)",
);
assert(
  q2("#providers-count")?.textContent === "0" &&
    q2("#providers-empty") !== null &&
    q2("#providers-view")?.textContent.includes("No providers yet") &&
    q2("#providers-refresh") !== null &&
    q2("#providers-close") !== null &&
    q2("#provider-add") !== null,
  "providers empty: count 0, empty fact, Refresh/Close and Add provider controls",
);
const providersHint = q2("#providers-hint")?.textContent ?? "";
assert(
  providersHint.includes("write-only") &&
    providersHint.includes("never shows them again") &&
    providersHint.includes("default provider") &&
    !providersHint.toLowerCase().includes("operator"),
  "providers hint: explains the write-only key handling and the default lease in person copy",
  providersHint,
);

// A populated list: default marker, base URL, wire style, credential state (never the key).
providersList = [
  providerFixture("magpie", {
    is_default: true,
    has_credential: true,
    style: "openai",
    base_url: "https://magpie.example/v1",
  }),
  providerFixture("claude", {
    style: "anthropic",
    base_url: "https://claude.example/v1",
  }),
];
click2(q2("#providers-refresh"));
await wait(240);
assert(
  qa2("#providers .registry-card").length === 2 && q2("#providers-count")?.textContent === "2",
  "providers list: Refresh renders two cards and the count",
);
assert(
  q2("#provider-0")?.getAttribute("data-name") === "magpie" &&
    q2("#provider-0")?.getAttribute("data-default") === "true" &&
    q2("#provider-0")?.classList.contains("registry-card") === true &&
    q2("#provider-default-0")?.textContent === "default" &&
    q2("#provider-1")?.getAttribute("data-name") === "claude" &&
    q2("#provider-1")?.getAttribute("data-default") === "false" &&
    q2("#provider-default-1") === null,
  "providers list: the default provider carries the default marker and data-default; the other does not",
);
assert(
  q2("#provider-url-0")?.textContent === "https://magpie.example/v1" &&
    q2("#provider-style-0")?.textContent === "style: openai" &&
    q2("#provider-credential-0")?.textContent === "API key: set" &&
    q2("#provider-url-1")?.textContent === "https://claude.example/v1" &&
    q2("#provider-style-1")?.textContent === "style: anthropic" &&
    q2("#provider-credential-1")?.textContent === "API key: not set",
  "providers list: cards show base URL, wire style and has_credential (not the key)",
);
assert(
  q2("#provider-edit-0") !== null &&
    q2("#provider-delete-0") !== null &&
    q2("#provider-default-action-0")?.disabled === true &&
    q2("#provider-default-action-1")?.disabled === false,
  "providers list: Edit/Delete/Set default are present; Set default is disabled for the current default",
);

// Set default: POST /api/providers/{name}/default (no body), reload, badges move.
const providerDefaultMark = calls.length;
click2(q2("#provider-default-action-1"));
await wait(260);
const defaultCalls = callsFor(
  providerDefaultMark,
  "POST",
  "/api/providers/claude/default",
);
assert(
  defaultCalls.length === 1 &&
    defaultCalls[0]?.init?.body === undefined &&
    defaultCalls[0]?.init?.headers?.Authorization === "Bearer devtoken",
  "providers default: POST /api/providers/claude/default with no body and the bearer token",
  "calls=" + defaultCalls.length + " body=" + defaultCalls[0]?.init?.body,
);
assert(
  q2("#provider-default-0") === null &&
    q2("#provider-0")?.getAttribute("data-default") === "false" &&
    q2("#provider-default-1")?.textContent === "default" &&
    q2("#provider-1")?.getAttribute("data-default") === "true" &&
    q2("#provider-default-action-1")?.disabled === true &&
    q2("#provider-default-action-0")?.disabled === false,
  "providers default: the reload moves the default marker and the disabled Set default button",
);
assert(
  noticeText() === 'provider "claude" is now the default' && noticeIsOk(),
  "providers default: ok notice names the new default",
  noticeText(),
);

// Add provider: open form, cancel, reopen; write-only key + make default; in-flight state.
click2(q2("#provider-add"));
await wait(80);
assert(
  q2("#provider-form") !== null &&
    q2("#provider-add") === null &&
    q2("#provider-form-title")?.textContent === "Add provider" &&
    q2("#provider-style")?.value === "auto" &&
    q2("#provider-api-key")?.getAttribute("type") === "password" &&
    q2("#provider-api-key")?.value === "" &&
    q2("#provider-make-default")?.checked === false &&
    q2("#provider-credential-0") !== null,
  "providers add: the form opens blank with style auto, a password key field and Make default",
);
assert(
  (q2("#provider-api-key")?.getAttribute("placeholder") ?? "").includes("write-only") &&
    (q2("#provider-key-hint")?.textContent ?? "").includes("never returns or displays"),
  "providers add: the key field and hint say the key is write-only",
);
click2(q2("#provider-cancel"));
await wait(100);
assert(
  q2("#provider-form") === null && q2("#provider-add") !== null,
  "providers add: Cancel closes the form and brings Add provider back",
);
click2(q2("#provider-add"));
await wait(80);
type2(q2("#provider-name"), "local");
type2(q2("#provider-base-url"), "https://local.example/v1");
setSelect(q2("#provider-style"), "anthropic");
type2(q2("#provider-api-key"), "sk-super-secret");
setCheckbox(q2("#provider-make-default"), true);
deferNextProviderSave = true;
const providerSaveMark = calls.length;
click2(q2("#provider-save"));
await wait(80);
assert(
  q2("#provider-save")?.textContent === "Saving…" &&
    q2("#provider-save")?.disabled === true &&
    q2("#provider-cancel")?.disabled === true &&
    q2("#provider-name")?.disabled === true,
  "providers add: while saving, Save reads Saving… and the form controls disable",
  q2("#provider-save")?.textContent,
);
assert(typeof releaseProviderSave === "function", "providers add: the save request was deferred for the in-flight check");
releaseProviderSave();
await wait(300);
const providerCreateCall = callsFor(providerSaveMark, "POST", "/api/providers")[0];
const providerCreateBody = callBody(providerCreateCall);
assert(
  providerCreateCall !== undefined &&
    providerCreateBody?.name === "local" &&
    providerCreateBody?.base_url === "https://local.example/v1" &&
    providerCreateBody?.style === "anthropic" &&
    providerCreateBody?.make_default === true &&
    providerCreateBody?.credential?.label === "API key" &&
    providerCreateBody?.credential?.value === "sk-super-secret" &&
    !bodyHasKey(providerCreateBody, "api_key") &&
    !bodyHasKey(providerCreateBody, "secret"),
  "providers add: POST body carries name/base_url/style/make_default and the write-only credential {label,value} (no api_key field)",
  JSON.stringify(providerCreateBody),
);
assert(
  q2("#provider-form") === null &&
    q2("#provider-add") !== null &&
    noticeText() === 'provider "local" added' &&
    noticeIsOk(),
  "providers add: success closes the form, restores Add and shows an ok notice",
  noticeText(),
);
{
  const localIdx = cardIndex("#providers .registry-card", "local");
  const cards = qa2("#providers .registry-card")
    .map((card) => card.getAttribute("data-name") + ":" + card.getAttribute("data-default"))
    .join(",");
  assert(
    qa2("#providers .registry-card").length === 3 &&
      localIdx >= 0 &&
      q2("#provider-" + localIdx)?.getAttribute("data-default") === "true" &&
      q2("#provider-credential-" + localIdx)?.textContent === "API key: set",
    "providers add: the reloaded list shows local as the new default with a credential",
    "cards=" + cards + " localIdx=" + localIdx + " cred=" + q2("#provider-credential-" + localIdx)?.textContent,
  );
}
const providersTextAfterAdd = q2("#providers-view")?.textContent ?? "";
assert(
  !providersTextAfterAdd.includes("sk-super-secret") &&
    q2("#provider-api-key") === null,
  "providers add: the typed secret never appears in the rendered view or survives in a cleared field",
);

// Duplicate name: the console's 409 sentence is shown and the form keeps its values.
click2(q2("#provider-add"));
await wait(80);
type2(q2("#provider-name"), "magpie");
type2(q2("#provider-base-url"), "https://dup.example/v1");
const providerDupMark = calls.length;
click2(q2("#provider-save"));
await wait(240);
assert(
  callsFor(providerDupMark, "POST", "/api/providers").length === 1 &&
    noticeText() === 'could not save the provider (HTTP 409): provider "magpie" already exists' &&
    !noticeIsOk() &&
    q2("#provider-form") !== null &&
    q2("#provider-name")?.value === "magpie" &&
    q2("#provider-base-url")?.value === "https://dup.example/v1" &&
    qa2("#providers .registry-card").length === 3,
  "providers add error: a 409 shows the console sentence, keeps the form values and adds no card",
  noticeText(),
);
click2(q2("#provider-cancel"));
await wait(80);

// Edit: prefilled name (disabled)/base/style, blank write-only key; blank key = keep (omitted).
const magpieIndex = cardIndex("#providers .registry-card", "magpie");
click2(q2("#provider-edit-" + magpieIndex));
await wait(100);
assert(
  q2("#provider-form-title")?.textContent === "Edit provider" &&
    q2("#provider-name")?.disabled === true &&
    q2("#provider-name")?.value === "magpie" &&
    q2("#provider-base-url")?.value === "https://magpie.example/v1" &&
    q2("#provider-style")?.value === "openai" &&
    q2("#provider-api-key")?.value === "" &&
    (q2("#provider-api-key")?.getAttribute("placeholder") ?? "").includes("Leave blank to keep") &&
    q2("#provider-make-default") === null &&
    (q2("#provider-key-hint")?.textContent ?? "").includes("never shown"),
  "providers edit: the form prefills name/base/style, leaves the key blank (never read back) and hides Make default",
);
type2(q2("#provider-base-url"), "https://magpie2.example/v1");
setSelect(q2("#provider-style"), "openai");
const providerKeepMark = calls.length;
click2(q2("#provider-save"));
await wait(280);
const providerKeepCall = callsFor(providerKeepMark, "PUT", "/api/providers/magpie")[0];
const providerKeepBody = callBody(providerKeepCall);
assert(
  providerKeepCall !== undefined &&
    providerKeepBody?.base_url === "https://magpie2.example/v1" &&
    providerKeepBody?.style === "openai" &&
    !bodyHasKey(providerKeepBody, "credential") &&
    !bodyHasKey(providerKeepBody, "name"),
  "providers edit: a blank key omits credential (keep) and the PUT body carries only base_url/style",
  JSON.stringify(providerKeepBody),
);
assert(
  q2("#provider-form") === null &&
    noticeText() === 'provider "magpie" updated' &&
    noticeIsOk() &&
    q2("#provider-url-" + cardIndex("#providers .registry-card", "magpie"))?.textContent ===
      "https://magpie2.example/v1" &&
    q2("#provider-credential-" + cardIndex("#providers .registry-card", "magpie"))?.textContent ===
      "API key: set",
  "providers edit keep: success closes the form, reloads the new URL and keeps the stored key",
  noticeText(),
);

// Edit: key rotation sends credential.value and is never rendered.
const claudeIndex = cardIndex("#providers .registry-card", "claude");
click2(q2("#provider-edit-" + claudeIndex));
await wait(100);
type2(q2("#provider-api-key"), "sk-rotated");
const providerRotateMark = calls.length;
click2(q2("#provider-save"));
await wait(280);
const providerRotateCall = callsFor(providerRotateMark, "PUT", "/api/providers/claude")[0];
const providerRotateBody = callBody(providerRotateCall);
assert(
  providerRotateCall !== undefined &&
    providerRotateBody?.credential?.label === "API key" &&
    providerRotateBody?.credential?.value === "sk-rotated" &&
    !bodyHasKey(providerRotateBody, "api_key") &&
    providerRotateBody?.base_url === "https://claude.example/v1" &&
    providerRotateBody?.style === "anthropic",
  "providers edit rotate: PUT body rotates via credential.value and sends no api_key",
  JSON.stringify(providerRotateBody),
);
assert(
  q2("#provider-credential-" + cardIndex("#providers .registry-card", "claude"))?.textContent ===
    "API key: set" &&
    !(q2("#providers-view")?.textContent ?? "").includes("sk-rotated") &&
    q2("#provider-api-key") === null,
  "providers edit rotate: the list shows only has_credential and the rotated key is never rendered",
);

// Delete: DELETE /api/providers/{name}, ok notice, reload; the default moves to the next provider.
const localIndex = cardIndex("#providers .registry-card", "local");
const providerDeleteMark = calls.length;
click2(q2("#provider-delete-" + localIndex));
await wait(280);
assert(
  callsFor(providerDeleteMark, "DELETE", "/api/providers/local").length === 1 &&
    noticeText() === 'provider "local" deleted' &&
    noticeIsOk() &&
    qa2("#providers .registry-card").length === 2 &&
    cardIndex("#providers .registry-card", "local") === -1,
  "providers delete: DELETE /api/providers/local, ok notice and the reloaded list drops the card",
  noticeText(),
);
assert(
  q2("#provider-default-" + cardIndex("#providers .registry-card", "magpie"))?.textContent ===
    "default",
  "providers delete: deleting the default reassigns the marker from the reloaded list",
);

// Delete refusal: console sentence, card stays; a load failure shows the error line and Refresh retries.
providerDeleteStatus = 500;
providerDeleteError = { error: "provider store busy" };
const magpieIndexAfterDelete = cardIndex("#providers .registry-card", "magpie");
click2(q2("#provider-delete-" + magpieIndexAfterDelete));
await wait(240);
assert(
  noticeText() === 'could not delete provider "magpie" (HTTP 500): provider store busy' &&
    !noticeIsOk() &&
    qa2("#providers .registry-card").length === 2,
  "providers delete error: a refusal shows the console sentence and keeps the card",
  noticeText(),
);
providerDeleteStatus = 0;
providerDeleteError = { error: "provider delete refused" };
providersStatus = 500;
click2(q2("#providers-refresh"));
await wait(240);
assert(
  q2("#providers-error")?.textContent ===
    "could not load providers (HTTP 500): providers unavailable" &&
    q2("#providers") === null,
  "providers load error: a 500 shows the console sentence instead of a stale list",
  q2("#providers-error")?.textContent,
);
providersStatus = 200;
failRegistryNetwork = "/api/providers";
click2(q2("#providers-refresh"));
await wait(240);
assert(
  (q2("#providers-error")?.textContent ?? "").startsWith("could not load providers: "),
  "providers load error: a network failure is reported as a fact and stays retryable",
  q2("#providers-error")?.textContent,
);
click2(q2("#providers-refresh"));
await wait(240);
assert(
  q2("#providers-error") === null && qa2("#providers .registry-card").length === 2,
  "providers load error: Refresh recovers the list after the failure",
);

// --- B. MCP view: list, add (empty tools), edit (token/tools/allowlist), validation, delete ---

click2(q2("#providers-close"));
await wait(100);
assert(
  q2("#providers-view") === null &&
    q2("#providers-toggle")?.getAttribute("aria-pressed") === "false",
  "mcp: Close closes the Providers view and unpresses its toggle",
);
const mcpOpenMark = calls.length;
click2(q2("#mcp-toggle"));
await wait(260);
assert(
  q2("#mcp-view") !== null &&
    q2("#mcp-toggle")?.getAttribute("aria-pressed") === "true" &&
    callsFor(mcpOpenMark, "GET", "/api/mcp-servers").length === 1 &&
    callsFor(mcpOpenMark, "GET", "/api/providers").length === 0,
  "mcp: the toggle opens #mcp-view with exactly one authenticated GET /api/mcp-servers",
);
assert(
  q2("#mcp-count")?.textContent === "0" &&
    q2("#mcp-empty") !== null &&
    q2("#mcp-add") !== null &&
    q2("#mcp-refresh") !== null &&
    q2("#mcp-close") !== null,
  "mcp empty: count 0, empty fact and Add/Refresh/Close controls",
);
const mcpHint = q2("#mcp-hint")?.textContent ?? "";
assert(
  mcpHint.includes("without a network probe") &&
    mcpHint.includes("write-only") &&
    mcpHint.includes("session allowlist") &&
    !mcpHint.toLowerCase().includes("operator"),
  "mcp hint: explains stored-before-discovery, write-only tokens and allowlists in person copy",
  mcpHint,
);

mcpServersList = [
  mcpFixture("search", {
    tools: [
      { name: "search", description: "find things" },
      { name: "fetch", description: "fetch a page" },
    ],
    has_credential: true,
    auth_header: "authorization",
    sessions: ["s1", "s2"],
    enabled: true,
  }),
  mcpFixture("stored", {
    tools: [],
    auth_header: "x-api-key",
    sessions: null,
    enabled: false,
  }),
];
click2(q2("#mcp-refresh"));
await wait(240);
assert(
  qa2("#mcp-servers .registry-card").length === 2 && q2("#mcp-count")?.textContent === "2",
  "mcp list: Refresh renders both server cards and the count",
);
assert(
  q2("#mcp-0")?.getAttribute("data-name") === "search" &&
    q2("#mcp-0")?.getAttribute("data-enabled") === "true" &&
    q2("#mcp-enabled-0")?.textContent === "enabled" &&
    q2("#mcp-url-0")?.textContent === "https://search.example/mcp" &&
    q2("#mcp-auth-header-0")?.textContent === "auth header: authorization" &&
    q2("#mcp-credential-0")?.textContent === "credential: set" &&
    q2("#mcp-tools-count-0")?.textContent === "2 tools" &&
    q2("#mcp-tools-count-0")?.getAttribute("title") === "search, fetch" &&
    q2("#mcp-sessions-0")?.textContent === "sessions: s1, s2",
  "mcp list: the first card shows URL, auth header, credential state, tool count/names and allowlist",
);
assert(
  q2("#mcp-1")?.getAttribute("data-name") === "stored" &&
    q2("#mcp-1")?.getAttribute("data-enabled") === "false" &&
    q2("#mcp-enabled-1")?.textContent === "disabled" &&
    q2("#mcp-auth-header-1")?.textContent === "auth header: x-api-key" &&
    q2("#mcp-credential-1")?.textContent === "credential: not set" &&
    q2("#mcp-tools-count-1")?.textContent === "no tools" &&
    q2("#mcp-sessions-1")?.textContent === "all sessions" &&
    q2("#mcp-tools-count-1")?.getAttribute("title") === "",
  "mcp list: an empty tool list and no allowlist render as no tools / all sessions, and disabled as disabled",
);

// Add MCP server with empty tools: stored before discovery, no network probe; write-only token
// is not sent when blank. The form defaults to auth header authorization and enabled.
click2(q2("#mcp-add"));
await wait(100);
assert(
  q2("#mcp-form") !== null &&
    q2("#mcp-add") === null &&
    q2("#mcp-form-title")?.textContent === "Add MCP server" &&
    q2("#mcp-auth-header")?.value === "authorization" &&
    q2("#mcp-enabled")?.checked === true &&
    q2("#mcp-api-key")?.getAttribute("type") === "password" &&
    q2("#mcp-api-key")?.value === "" &&
    q2("#mcp-tools")?.value === "" &&
    q2("#mcp-sessions")?.value === "" &&
    (q2("#mcp-tools-hint")?.textContent ?? "").includes("without any network probe"),
  "mcp add: the form opens with blank fields, auth header authorization, enabled ticked and empty tools",
);
type2(q2("#mcp-name"), "empty");
type2(q2("#mcp-url"), "https://empty.example/mcp");
deferNextMcpSave = true;
const mcpSaveMark = calls.length;
click2(q2("#mcp-save"));
await wait(80);
assert(
  q2("#mcp-save")?.textContent === "Saving…" &&
    q2("#mcp-save")?.disabled === true &&
    q2("#mcp-cancel")?.disabled === true,
  "mcp add: while saving, Save reads Saving… and the controls disable",
  q2("#mcp-save")?.textContent,
);
assert(typeof releaseMcpSave === "function", "mcp add: the save request was deferred for the in-flight check");
releaseMcpSave();
await wait(300);
const mcpCreateCall = callsFor(mcpSaveMark, "POST", "/api/mcp-servers")[0];
const mcpCreateBody = callBody(mcpCreateCall);
assert(
  mcpCreateCall !== undefined &&
    mcpCreateBody?.name === "empty" &&
    mcpCreateBody?.url === "https://empty.example/mcp" &&
    mcpCreateBody?.auth_header === "authorization" &&
    sameJson(mcpCreateBody?.tools, []) &&
    mcpCreateBody?.sessions === null &&
    mcpCreateBody?.enabled === true &&
    !bodyHasKey(mcpCreateBody, "credential") &&
    !bodyHasKey(mcpCreateBody, "api_key"),
  "mcp add: POST carries tools: [] and sessions: null (all) with no credential when the token is blank",
  JSON.stringify(mcpCreateBody),
);
assert(
  q2("#mcp-form") === null &&
    q2("#mcp-add") !== null &&
    noticeText() === 'MCP server "empty" added' &&
    noticeIsOk() &&
    qa2("#mcp-servers .registry-card").length === 3 &&
    q2("#mcp-tools-count-" + cardIndex("#mcp-servers .registry-card", "empty"))?.textContent ===
      "no tools",
  "mcp add: success closes the form, shows the ok notice and reloads with the empty-tools card",
  noticeText(),
);

// Edit: prefill everything except the token; rotate token, add a tool and an allowlist.
const emptyIndex = cardIndex("#mcp-servers .registry-card", "empty");
click2(q2("#mcp-edit-" + emptyIndex));
await wait(100);
assert(
  q2("#mcp-form-title")?.textContent === "Edit MCP server" &&
    q2("#mcp-name")?.disabled === true &&
    q2("#mcp-name")?.value === "empty" &&
    q2("#mcp-url")?.value === "https://empty.example/mcp" &&
    q2("#mcp-auth-header")?.value === "authorization" &&
    q2("#mcp-api-key")?.value === "" &&
    (q2("#mcp-api-key")?.getAttribute("placeholder") ?? "").includes("Leave blank to keep") &&
    q2("#mcp-tools")?.value === "" &&
    q2("#mcp-sessions")?.value === "" &&
    q2("#mcp-enabled")?.checked === true,
  "mcp edit: the form prefills URL/auth/tools/allowlist/enabled and leaves the token blank (never read back)",
);
type2(q2("#mcp-api-key"), "mcp-secret");
type2(
  q2("#mcp-tools"),
  '[{"name":"lookup","description":"Look up a record"}]',
);
type2(q2("#mcp-sessions"), "s1, s2, s1");
const mcpUpdateMark = calls.length;
click2(q2("#mcp-save"));
await wait(280);
const mcpUpdateCall = callsFor(mcpUpdateMark, "PUT", "/api/mcp-servers/empty")[0];
const mcpUpdateBody = callBody(mcpUpdateCall);
assert(
  mcpUpdateCall !== undefined &&
    !bodyHasKey(mcpUpdateBody, "name") &&
    mcpUpdateBody?.url === "https://empty.example/mcp" &&
    mcpUpdateBody?.auth_header === "authorization" &&
    sameJson(mcpUpdateBody?.tools, [
      { name: "lookup", description: "Look up a record" },
    ]) &&
    sameJson(mcpUpdateBody?.sessions, ["s1", "s2"]) &&
    mcpUpdateBody?.enabled === true &&
    mcpUpdateBody?.credential?.label === "Token / credential" &&
    mcpUpdateBody?.credential?.value === "mcp-secret" &&
    !bodyHasKey(mcpUpdateBody, "api_key") &&
    !bodyHasKey(mcpUpdateBody, "secret"),
  "mcp edit: PUT carries tools/allowlist (deduped+trimmed), enabled and the write-only credential, without name or api_key",
  JSON.stringify(mcpUpdateBody),
);
const emptyIndexAfterEdit = cardIndex("#mcp-servers .registry-card", "empty");
assert(
  q2("#mcp-tools-count-" + emptyIndexAfterEdit)?.textContent === "1 tool" &&
    q2("#mcp-sessions-" + emptyIndexAfterEdit)?.textContent === "sessions: s1, s2" &&
    q2("#mcp-credential-" + emptyIndexAfterEdit)?.textContent === "credential: set" &&
    noticeText() === 'MCP server "empty" updated' &&
    noticeIsOk() &&
    !(q2("#mcp-view")?.textContent ?? "").includes("mcp-secret") &&
    q2("#mcp-api-key") === null,
  "mcp edit: the reloaded card shows the tool count, allowlist and credential state; the token is never rendered",
  noticeText(),
);

// Client-side tools JSON validation: malformed lists show the sentence, send nothing, keep the form.
click2(q2("#mcp-add"));
await wait(80);
type2(q2("#mcp-name"), "bad");
type2(q2("#mcp-url"), "https://bad.example/mcp");
type2(q2("#mcp-tools"), "{not json");
const mcpInvalidMark = calls.length;
click2(q2("#mcp-save"));
await wait(200);
const mcpToolsValidationError =
  'tools must be a JSON array of objects, each with a non-empty "name" (or leave the box blank)';
assert(
  noticeText() === mcpToolsValidationError &&
    !noticeIsOk() &&
    callsFor(mcpInvalidMark, "POST", "/api/mcp-servers").length === 0 &&
    q2("#mcp-form") !== null &&
    q2("#mcp-tools")?.value === "{not json",
  "mcp tools validation: invalid JSON shows the validation sentence, sends no POST and keeps the form",
  noticeText(),
);
type2(q2("#mcp-tools"), '[{"name":"  "}]');
click2(q2("#mcp-save"));
await wait(200);
assert(
  noticeText() === mcpToolsValidationError &&
    callsFor(mcpInvalidMark, "POST", "/api/mcp-servers").length === 0 &&
    q2("#mcp-form") !== null,
  "mcp tools validation: an entry with an empty name is rejected before any request",
  noticeText(),
);
type2(q2("#mcp-tools"), '[{"name":"ok","description":"fine"}]');
click2(q2("#mcp-save"));
await wait(280);
const mcpValidCall = callsFor(mcpInvalidMark, "POST", "/api/mcp-servers")[0];
assert(
  mcpValidCall !== undefined &&
    sameJson(callBody(mcpValidCall)?.tools, [{ name: "ok", description: "fine" }]) &&
    q2("#mcp-form") === null &&
    noticeText() === 'MCP server "bad" added',
  "mcp tools validation: a valid list is sent verbatim and the server is added",
  noticeText(),
);

// Edit "bad": blank auth header = public; disabled toggle; both persisted on PUT and rendered.
const badIndex = cardIndex("#mcp-servers .registry-card", "bad");
click2(q2("#mcp-edit-" + badIndex));
await wait(100);
type2(q2("#mcp-auth-header"), "");
setCheckbox(q2("#mcp-enabled"), false);
const mcpPublicMark = calls.length;
click2(q2("#mcp-save"));
await wait(280);
const mcpPublicBody = callBody(callsFor(mcpPublicMark, "PUT", "/api/mcp-servers/bad")[0]);
assert(
  mcpPublicBody?.auth_header === "" &&
    mcpPublicBody?.enabled === false &&
    sameJson(mcpPublicBody?.tools, [{ name: "ok", description: "fine" }]) &&
    mcpPublicBody?.sessions === null,
  "mcp edit: a blank auth header is sent as \"\" (public) and enabled false is sent explicitly",
  JSON.stringify(mcpPublicBody),
);
const badIndexAfter = cardIndex("#mcp-servers .registry-card", "bad");
assert(
  q2("#mcp-auth-header-" + badIndexAfter)?.textContent === "auth header: none (public)" &&
    q2("#mcp-enabled-" + badIndexAfter)?.textContent === "disabled" &&
    q2("#mcp-" + badIndexAfter)?.getAttribute("data-enabled") === "false",
  "mcp edit: the card renders the public auth header and disabled state from the reloaded row",
);

// Duplicate and reserved names: 409/400 sentences, no card added, form kept; Cancel closes.
click2(q2("#mcp-add"));
await wait(80);
type2(q2("#mcp-name"), "search");
type2(q2("#mcp-url"), "https://dup.example/mcp");
click2(q2("#mcp-save"));
await wait(240);
assert(
  noticeText() ===
    'could not save the MCP server (HTTP 409): MCP server "search" already exists' &&
    !noticeIsOk() &&
    q2("#mcp-form") !== null &&
    qa2("#mcp-servers .registry-card").length === 4,
  "mcp add error: a duplicate name shows the console 409 sentence and keeps the form",
  noticeText(),
);
type2(q2("#mcp-name"), "limes_control");
click2(q2("#mcp-save"));
await wait(240);
assert(
  noticeText() ===
    'could not save the MCP server (HTTP 400): MCP server name "limes_control" is reserved for console-managed tools' &&
    q2("#mcp-form") !== null &&
    q2("#mcp-name")?.value === "limes_control",
  "mcp add error: a reserved name shows the console 400 sentence and keeps the typed name",
  noticeText(),
);
click2(q2("#mcp-cancel"));
await wait(100);

// Delete + refusal + load error.
const mcpDeleteMark = calls.length;
click2(q2("#mcp-delete-" + cardIndex("#mcp-servers .registry-card", "empty")));
await wait(280);
assert(
  callsFor(mcpDeleteMark, "DELETE", "/api/mcp-servers/empty").length === 1 &&
    noticeText() === 'MCP server "empty" deleted' &&
    noticeIsOk() &&
    qa2("#mcp-servers .registry-card").length === 3 &&
    cardIndex("#mcp-servers .registry-card", "empty") === -1,
  "mcp delete: DELETE /api/mcp-servers/empty, ok notice and the reloaded list drops the card",
  noticeText(),
);
mcpDeleteStatus = 409;
mcpDeleteError = { error: 'MCP server "search" is referenced by an active tool' };
click2(q2("#mcp-delete-" + cardIndex("#mcp-servers .registry-card", "search")));
await wait(240);
assert(
  noticeText() ===
    'could not delete the MCP server "search" (HTTP 409): MCP server "search" is referenced by an active tool' &&
    !noticeIsOk() &&
    qa2("#mcp-servers .registry-card").length === 3,
  "mcp delete error: a refusal shows the console sentence and keeps the card",
  noticeText(),
);
mcpDeleteStatus = 0;
mcpDeleteError = { error: "mcp delete refused" };
mcpStatus = 500;
click2(q2("#mcp-refresh"));
await wait(240);
assert(
  q2("#mcp-error")?.textContent ===
    "could not load MCP servers (HTTP 500): mcp servers unavailable" &&
    q2("#mcp-servers") === null,
  "mcp load error: a 500 shows the console sentence instead of a stale list",
  q2("#mcp-error")?.textContent,
);
mcpStatus = 200;
click2(q2("#mcp-refresh"));
await wait(240);
assert(
  q2("#mcp-error") === null && qa2("#mcp-servers .registry-card").length === 3,
  "mcp load error: Refresh recovers the list",
);

// --- C. Skills view: empty, Git import (in-flight + error), delete, load error ---------------

click2(q2("#mcp-close"));
await wait(100);
assert(
  q2("#mcp-view") === null &&
    q2("#mcp-toggle")?.getAttribute("aria-pressed") === "false",
  "skills: Close closes the MCP view and unpresses its toggle",
);
const skillsOpenMark = calls.length;
click2(q2("#skills-toggle"));
await wait(260);
assert(
  q2("#skills-view") !== null &&
    q2("#skills-toggle")?.getAttribute("aria-pressed") === "true" &&
    callsFor(skillsOpenMark, "GET", "/api/skills").length === 1 &&
    callsFor(skillsOpenMark, "GET", "/api/providers").length === 0 &&
    callsFor(skillsOpenMark, "GET", "/api/mcp-servers").length === 0,
  "skills: the toggle opens #skills-view with exactly one authenticated GET /api/skills",
);
assert(
  q2("#skills-count")?.textContent === "0" &&
    q2("#skills-empty") !== null &&
    q2("#skills-refresh") !== null &&
    q2("#skills-close") !== null &&
    q2("#skill-import-form") !== null &&
    q2("#skill-url") !== null &&
    q2("#skill-ref") !== null &&
    q2("#skill-name") !== null &&
    q2("#skill-import") !== null,
  "skills empty: count 0, empty fact, import form (url/ref/name) and Refresh/Close controls",
);
const skillsHint = q2("#skills-hint")?.textContent ?? "";
assert(
  skillsHint.includes("read-only at /skills") &&
    skillsHint.includes("only points at that index") &&
    skillsHint.includes("decides it needs one") &&
    !skillsHint.toLowerCase().includes("operator"),
  "skills hint: says skills are read-only and that the model reads one only when it decides to",
  skillsHint,
);

// Client-side URL requirement: no request is sent for a blank URL.
const skillBlankMark = calls.length;
click2(q2("#skill-import"));
await wait(160);
assert(
  noticeText() === "Skills repository URL is required." &&
    !noticeIsOk() &&
    callsFor(skillBlankMark, "POST", "/api/skills/import").length === 0 &&
    q2("#skill-import-form") !== null,
  "skills import validation: a blank URL shows the sentence and sends no request",
  "notice=" + noticeText() + " ok=" + noticeIsOk() + " posts=" + callsFor(skillBlankMark, "POST", "/api/skills/import").length + " form=" + (q2("#skill-import-form") !== null),
);

// Import: in-flight state ("Importing…" + cloning hint), then success notice + reloaded cards.
type2(q2("#skill-url"), "https://git.example/skills.git");
type2(q2("#skill-ref"), "main");
deferNextSkillImport = true;
const skillImportMark = calls.length;
click2(q2("#skill-import"));
await wait(80);
assert(
  q2("#skill-import")?.textContent === "Importing…" &&
    q2("#skill-import")?.disabled === true &&
    q2("#skills-refresh")?.disabled === true &&
    q2("#skill-url")?.disabled === true &&
    q2("#skills-importing") !== null &&
    (q2("#skills-importing")?.textContent ?? "").includes("Cloning and importing skills from Git") &&
    (q2("#skills-importing")?.textContent ?? "").includes("few seconds"),
  "skills import: while cloning, the button reads Importing…, controls disable and the view explains the wait",
  q2("#skill-import")?.textContent,
);
assert(typeof releaseSkillImport === "function", "skills import: the request was deferred for the in-flight check");
releaseSkillImport();
await wait(340);
const skillImportCall = callsFor(skillImportMark, "POST", "/api/skills/import")[0];
const skillImportBody = callBody(skillImportCall);
assert(
  skillImportCall !== undefined &&
    skillImportBody?.url === "https://git.example/skills.git" &&
    skillImportBody?.ref === "main" &&
    !bodyHasKey(skillImportBody, "name") &&
    skillImportCall?.init?.headers?.Authorization === "Bearer devtoken",
  "skills import: POST /api/skills/import carries {url, ref} and omits a blank name",
  JSON.stringify(skillImportBody),
);
assert(
  noticeText() === "imported 2 skills: analytics, triage" &&
    noticeIsOk() &&
    q2("#skills-importing") === null &&
    q2("#skill-import")?.textContent === "Import skills" &&
    q2("#skill-url")?.value === "" &&
    q2("#skill-ref")?.value === "" &&
    qa2("#skills .registry-card").length === 2 &&
    q2("#skills-count")?.textContent === "2",
  "skills import: success clears the form, shows the imported names and reloads two cards",
  noticeText(),
);
assert(
  q2("#skill-0")?.getAttribute("data-name") === "analytics" &&
    q2("#skill-description-0")?.textContent === "analytics skill imported from git" &&
    q2("#skill-source-0")?.textContent === "git https://git.example/skills.git @ main" &&
    q2("#skill-commit-0")?.textContent === "commit abcdef01" &&
    q2("#skill-commit-0")?.getAttribute("title") ===
      "abcdef0123456789abcdef0123456789abcdef01" &&
    q2("#skill-delete-0") !== null &&
    q2("#skill-1")?.getAttribute("data-name") === "triage",
  "skills list: cards show description, source (git url @ ref), short commit with full title and Delete",
);
assert(
  !(q2("#skills-view")?.textContent ?? "").includes("[object Object]") &&
    q2("#skills-view")?.textContent.includes("triage"),
  "skills list: no [object Object] is rendered",
);

// Import refusal: the console's Git/validation sentence is shown and the form keeps its values.
skillImportStatus = 400;
skillImportError = { error: "no SKILL.md found in the repository" };
type2(q2("#skill-url"), "https://git.example/bad.git");
type2(q2("#skill-ref"), "dev");
type2(q2("#skill-name"), "analytics");
const skillErrorMark = calls.length;
click2(q2("#skill-import"));
await wait(240);
assert(
  noticeText() === "could not import skills (HTTP 400): no SKILL.md found in the repository" &&
    !noticeIsOk() &&
    q2("#skill-url")?.value === "https://git.example/bad.git" &&
    q2("#skill-ref")?.value === "dev" &&
    q2("#skill-name")?.value === "analytics" &&
    callsFor(skillErrorMark, "GET", "/api/skills").length === 0 &&
    qa2("#skills .registry-card").length === 2,
  "skills import error: the console sentence is shown, typed values are kept and the list is not reloaded",
  noticeText(),
);
skillImportStatus = 0;
skillImportError = { error: "skill import refused" };

// Name filter: only that skill is imported; the form clears and the list reflects the re-import.
const skillFilterMark = calls.length;
click2(q2("#skill-import"));
await wait(300);
const skillFilterBody = callBody(callsFor(skillFilterMark, "POST", "/api/skills/import")[0]);
assert(
  skillFilterBody?.name === "analytics" &&
    skillFilterBody?.ref === "dev" &&
    skillFilterBody?.url === "https://git.example/bad.git" &&
    noticeText() === "imported 1 skill: analytics" &&
    noticeIsOk() &&
    q2("#skill-url")?.value === "" &&
    q2("#skill-name")?.value === "" &&
    qa2("#skills .registry-card").length === 2 &&
    q2("#skill-source-0")?.textContent === "git https://git.example/bad.git @ dev",
  "skills import name filter: the body carries name and the re-imported skill replaces the matching row",
  JSON.stringify(skillFilterBody),
);

// Update prefill: the card's Update action fills the import form, changes its title/button
// and warns that the existing skill is replaced; Cancel restores a fresh import; submitting
// re-imports the same name and notices "updated".
assert(
  q2("#skill-update-1") !== null &&
    q2("#skill-toggle-0") !== null &&
    q2("#skill-toggle-0")?.textContent === "Disable",
  "skills cards: Update and Disable controls are present",
);
click2(q2("#skill-update-1"));
await wait(160);
assert(
  q2("#skill-url")?.value === "https://git.example/skills.git" &&
    q2("#skill-ref")?.value === "main" &&
    q2("#skill-name")?.value === "triage" &&
    q2("#skill-import")?.textContent === "Update skill" &&
    q2("#skill-cancel") !== null &&
    (q2("#skill-edit-hint")?.textContent ?? "").includes("replaces the existing skill") &&
    (q2("#skills-view")?.textContent ?? "").includes("Update skill from Git"),
  "skills update: Update prefills url/ref/name and switches the form to update mode",
  JSON.stringify({
    url: q2("#skill-url")?.value,
    ref: q2("#skill-ref")?.value,
    name: q2("#skill-name")?.value,
    button: q2("#skill-import")?.textContent,
    cancel: q2("#skill-cancel") !== null,
    hint: q2("#skill-edit-hint")?.textContent,
    title: q2("#skill-import-form")?.textContent?.slice(0, 40),
  }),
);
click2(q2("#skill-cancel"));
await wait(120);
assert(
  q2("#skill-url")?.value === "" &&
    q2("#skill-ref")?.value === "" &&
    q2("#skill-name")?.value === "" &&
    q2("#skill-import")?.textContent === "Import skills" &&
    q2("#skill-cancel") === null &&
    q2("#skill-edit-hint") === null,
  "skills update: Cancel clears the prefill and returns to import mode",
);
click2(q2("#skill-update-1"));
await wait(120);
const skillUpdateImportMark = calls.length;
click2(q2("#skill-import"));
await wait(300);
const skillUpdateImportBody = callBody(
  callsFor(skillUpdateImportMark, "POST", "/api/skills/import")[0],
);
assert(
  skillUpdateImportBody?.url === "https://git.example/skills.git" &&
    skillUpdateImportBody?.ref === "main" &&
    skillUpdateImportBody?.name === "triage" &&
    noticeText() === "updated 1 skill: triage" &&
    noticeIsOk() &&
    q2("#skill-import")?.textContent === "Import skills" &&
    q2("#skill-cancel") === null &&
    qa2("#skills .registry-card").length === 2,
  "skills update: submitting the prefilled form re-imports the same name and says updated",
  noticeText() + " body=" + JSON.stringify(skillUpdateImportBody),
);

// Enable/disable: PUT /api/skills/{name} {enabled}, in-place card update (no list reload),
// disabled badge + Enable button, then re-enable; errors keep the state and show the sentence.
const skillToggleMark = calls.length;
click2(q2("#skill-toggle-0"));
await wait(240);
const skillToggleCall = callsFor(skillToggleMark, "PUT", "/api/skills/analytics")[0];
assert(
  skillToggleCall !== undefined &&
    JSON.stringify(callBody(skillToggleCall)) === '{"enabled":false}' &&
    callsFor(skillToggleMark, "GET", "/api/skills").length === 0 &&
    noticeText() === 'skill "analytics" disabled' &&
    noticeIsOk() &&
    q2("#skill-0")?.getAttribute("data-enabled") === "false" &&
    (q2("#skill-0")?.textContent ?? "").includes("disabled") &&
    q2("#skill-toggle-0")?.textContent === "Enable",
  "skills toggle: disabling PUTs {enabled:false}, updates the card in place and shows the disabled badge",
  noticeText() + " enabled=" + q2("#skill-0")?.getAttribute("data-enabled"),
);
click2(q2("#skill-toggle-0"));
await wait(240);
assert(
  noticeText() === 'skill "analytics" enabled' &&
    noticeIsOk() &&
    q2("#skill-0")?.getAttribute("data-enabled") === "true" &&
    q2("#skill-toggle-0")?.textContent === "Disable",
  "skills toggle: enabling again restores the active card",
  noticeText(),
);
skillUpdateStatus = 409;
skillUpdateError = { error: "could not move the skill directory" };
click2(q2("#skill-toggle-0"));
await wait(220);
assert(
  noticeText() === 'could not disable skill "analytics" (HTTP 409): could not move the skill directory' &&
    !noticeIsOk() &&
    q2("#skill-0")?.getAttribute("data-enabled") === "true" &&
    q2("#skill-toggle-0")?.textContent === "Disable",
  "skills toggle error: the console sentence is shown and the card keeps its state",
  noticeText(),
);
skillUpdateStatus = 0;
skillUpdateError = { error: "skill update refused" };

// Network error: reported as a fact and retryable.
type2(q2("#skill-url"), "https://git.example/net.git");
failRegistryNetwork = "/api/skills/import";
click2(q2("#skill-import"));
await wait(240);
assert(
  (noticeText()).startsWith("could not import skills: ") &&
    !noticeIsOk() &&
    q2("#skill-url")?.value === "https://git.example/net.git" &&
    qa2("#skills .registry-card").length === 2,
  "skills import error: a network failure is reported and the URL stays for a retry",
  noticeText(),
);
type2(q2("#skill-url"), "");

// Delete: DELETE /api/skills/{name}, ok notice, reload; deleting the skill currently being
// updated clears update mode; a 404 keeps the card and shows the sentence.
click2(q2("#skill-update-0"));
await wait(140);
assert(
  q2("#skill-name")?.value === "analytics" &&
    q2("#skill-import")?.textContent === "Update skill",
  "skills delete while editing: Update mode is active for analytics before delete",
  q2("#skill-name")?.value,
);
const skillDeleteMark = calls.length;
click2(q2("#skill-delete-0"));
await wait(280);
assert(
  callsFor(skillDeleteMark, "DELETE", "/api/skills/analytics").length === 1 &&
    noticeText() === 'skill "analytics" deleted' &&
    noticeIsOk() &&
    qa2("#skills .registry-card").length === 1 &&
    q2("#skills-count")?.textContent === "1" &&
    q2("#skill-0")?.getAttribute("data-name") === "triage" &&
    q2("#skill-url")?.value === "" &&
    q2("#skill-ref")?.value === "" &&
    q2("#skill-name")?.value === "" &&
    q2("#skill-import")?.textContent === "Import skills" &&
    q2("#skill-cancel") === null,
  "skills delete: DELETE /api/skills/analytics, ok notice, reloaded list drops the card, and update mode is cleared",
  noticeText() +
    " form=" +
    JSON.stringify({
      url: q2("#skill-url")?.value,
      name: q2("#skill-name")?.value,
      button: q2("#skill-import")?.textContent,
    }),
);
skillDeleteStatus = 404;
skillDeleteError = { error: 'no skill "triage"' };
click2(q2("#skill-delete-0"));
await wait(240);
assert(
  noticeText() === 'could not delete skill "triage" (HTTP 404): no skill "triage"' &&
    !noticeIsOk() &&
    qa2("#skills .registry-card").length === 1,
  "skills delete error: a 404 shows the console sentence and keeps the card",
  noticeText(),
);
skillDeleteStatus = 0;
skillDeleteError = { error: "skill delete refused" };

// Load error, then Refresh recovers.
skillsStatus = 500;
click2(q2("#skills-refresh"));
await wait(240);
assert(
  q2("#skills-error")?.textContent === "could not load skills (HTTP 500): skills unavailable" &&
    q2("#skills") === null,
  "skills load error: a 500 shows the console sentence instead of a stale list",
  q2("#skills-error")?.textContent,
);
skillsStatus = 200;
click2(q2("#skills-refresh"));
await wait(240);
assert(
  q2("#skills-error") === null && qa2("#skills .registry-card").length === 1,
  "skills load error: Refresh recovers the list",
);

// --- D. Toolhost view: stopped -> start -> running -> stop -> restart -> soft failure -> external ----

click2(q2("#skills-close"));
await wait(100);
toolhostState = managedToolhost("stopped");
const toolhostOpenMark = calls.length;
click2(q2("#toolhost-toggle"));
await wait(260);
assert(
  q2("#toolhost-view") !== null &&
    q2("#toolhost-toggle")?.getAttribute("aria-pressed") === "true" &&
    callsFor(toolhostOpenMark, "GET", "/api/toolhost").length === 1 &&
    callsFor(toolhostOpenMark, "GET", "/api/skills").length === 0 &&
    callsFor(toolhostOpenMark, "GET", "/api/providers").length === 0,
  "toolhost: the toggle opens #toolhost-view with exactly one authenticated GET /api/toolhost",
);
const toolhostHint = q2("#toolhost-hint")?.textContent ?? "";
assert(
  toolhostHint.includes("The console manages the local toolhost container") &&
    toolhostHint.includes("at /mcp/<name>") &&
    toolhostHint.includes("served only while it runs") &&
    toolhostHint.includes("LIMES_TOOLHOST_URL") &&
    !toolhostHint.toLowerCase().includes("operator"),
  "toolhost hint: explains the managed container, serving-while-running and the external override",
  toolhostHint,
);
assert(
  q2("#toolhost-status")?.textContent === "stopped" &&
    q2("#toolhost-mode")?.textContent === "mode: managed" &&
    q2("#toolhost-url")?.textContent === "url: http://limes-toolhost:19876/mcp" &&
    q2("#toolhost-image")?.textContent === "image: limes-toolhost:dev" &&
    q2("#toolhost-detail") === null &&
    q2("#toolhost-start")?.disabled === false &&
    q2("#toolhost-stop")?.disabled === true &&
    q2("#toolhost-restart")?.disabled === false,
  "toolhost stopped: facts show mode/url/image/status; Start and Restart are enabled, Stop disabled",
);

// Start: in-flight label, POST with no body, running notice, reloaded status and button states.
deferNextToolhostPost = true;
const toolhostStartMark = calls.length;
click2(q2("#toolhost-start"));
await wait(80);
assert(
  q2("#toolhost-start")?.textContent === "Starting…" &&
    q2("#toolhost-start")?.disabled === true &&
    q2("#toolhost-stop")?.disabled === true &&
    q2("#toolhost-restart")?.disabled === true,
  "toolhost start: while the request runs, Start reads Starting… and all three buttons disable",
  q2("#toolhost-start")?.textContent,
);
assert(typeof releaseToolhostPost === "function", "toolhost start: the request was deferred for the in-flight check");
releaseToolhostPost();
await wait(340);
const toolhostStartCall = callsFor(toolhostStartMark, "POST", "/api/toolhost/start")[0];
assert(
  toolhostStartCall !== undefined &&
    toolhostStartCall?.init?.body === undefined &&
    callsFor(toolhostStartMark, "GET", "/api/toolhost").length === 1,
  "toolhost start: POST /api/toolhost/start has no body and success reloads GET /api/toolhost",
);
assert(
  q2("#toolhost-status")?.textContent === "running" &&
    q2("#toolhost-status")?.getAttribute("data-status") === "running" &&
    q2("#toolhost-status")?.classList.contains("registry-badge-ok") === true &&
    q2("#toolhost-start")?.disabled === true &&
    q2("#toolhost-stop")?.disabled === false &&
    q2("#toolhost-restart")?.disabled === false &&
    noticeText() === "toolhost is running" &&
    noticeIsOk(),
  "toolhost start: running status, ok notice and Start disabled / Stop enabled",
  noticeText(),
);

// Stop.
const toolhostStopMark = calls.length;
click2(q2("#toolhost-stop"));
await wait(340);
assert(
  callsFor(toolhostStopMark, "POST", "/api/toolhost/stop").length === 1 &&
    noticeText() === "toolhost stopped" &&
    noticeIsOk() &&
    q2("#toolhost-status")?.textContent === "stopped" &&
    q2("#toolhost-start")?.disabled === false &&
    q2("#toolhost-stop")?.disabled === true,
  "toolhost stop: POST /api/toolhost/stop, stopped notice and Start re-enabled / Stop disabled",
  noticeText(),
);

// Restart while the console reports "starting": notice + starting badge; then Refresh settles it.
toolhostNextStatus = "starting";
const toolhostRestartMark = calls.length;
click2(q2("#toolhost-restart"));
await wait(340);
assert(
  callsFor(toolhostRestartMark, "POST", "/api/toolhost/restart").length === 1 &&
    noticeText() === "toolhost is starting" &&
    noticeIsOk() &&
    q2("#toolhost-status")?.textContent === "starting" &&
    q2("#toolhost-status")?.classList.contains("registry-badge-warn") === true &&
    q2("#toolhost-start")?.disabled === true &&
    q2("#toolhost-stop")?.disabled === false &&
    q2("#toolhost-restart")?.disabled === false,
  "toolhost restart: a starting status shows the warn badge/notice and keeps Stop available",
  noticeText(),
);
toolhostState = managedToolhost("running", "container limes-toolhost is running");
click2(q2("#toolhost-refresh"));
await wait(280);
assert(
  q2("#toolhost-status")?.textContent === "running" &&
    q2("#toolhost-detail")?.textContent === "container limes-toolhost is running",
  "toolhost refresh: the detail sentence is shown as a fact when present",
  q2("#toolhost-detail")?.textContent,
);

// Soft failure: 200 with status failed + detail is an error notice (never success), the detail
// and failed badge are shown, and the reloaded status keeps Start/Restart available.
toolhostState = managedToolhost("stopped");
click2(q2("#toolhost-refresh"));
await wait(260);
toolhostSoftFailure = {
  status: "failed",
  detail: "container limes-toolhost exited 125: image not found",
};
const toolhostFailMark = calls.length;
click2(q2("#toolhost-start"));
await wait(340);
assert(
  callsFor(toolhostFailMark, "POST", "/api/toolhost/start").length === 1 &&
    callsFor(toolhostFailMark, "GET", "/api/toolhost").length === 1 &&
    noticeText() ===
      "start the toolhost did not succeed: container limes-toolhost exited 125: image not found" &&
    !noticeIsOk(),
  "toolhost soft failure: a 200 with status failed is announced as an error with the console's detail",
  noticeText(),
);
assert(
  q2("#toolhost-status")?.textContent === "failed" &&
    q2("#toolhost-status")?.classList.contains("registry-badge-danger") === true &&
    q2("#toolhost-detail")?.textContent === "container limes-toolhost exited 125: image not found" &&
    q2("#toolhost-start")?.disabled === false &&
    q2("#toolhost-stop")?.disabled === true &&
    q2("#toolhost-restart")?.disabled === false,
  "toolhost soft failure: failed badge + detail stay visible and Start/Restart remain available",
);

// External override: mode external, no managed actions (all disabled with explanations), no POST.
toolhostState = {
  mode: "external",
  url: "http://127.0.0.1:19876/mcp",
  image: null,
  status: "external",
  detail: "",
  updated_at: 1797812000,
};
click2(q2("#toolhost-refresh"));
await wait(280);
const toolhostExternalMark = calls.length;
assert(
  q2("#toolhost-mode")?.textContent === "mode: external" &&
    q2("#toolhost-url")?.textContent === "url: http://127.0.0.1:19876/mcp" &&
    q2("#toolhost-image")?.textContent === "image: not set" &&
    q2("#toolhost-status")?.textContent === "external" &&
    q2("#toolhost-start")?.disabled === true &&
    q2("#toolhost-stop")?.disabled === true &&
    q2("#toolhost-restart")?.disabled === true &&
    q2("#toolhost-start")?.getAttribute("title")?.includes("LIMES_TOOLHOST_URL") &&
    q2("#toolhost-stop")?.getAttribute("title")?.includes("does not manage") &&
    q2("#toolhost-restart")?.getAttribute("title")?.includes("does not manage") &&
    callsFor(toolhostExternalMark, "POST", "/api/toolhost/start").length === 0,
  "toolhost external: LIMES_TOOLHOST_URL mode shows external facts and disables Start/Stop/Restart with reasons",
  q2("#toolhost-start")?.getAttribute("title"),
);

// GET error keeps the last status on screen; POST error shows the console sentence and re-enables.
toolhostGetStatus = 500;
click2(q2("#toolhost-refresh"));
await wait(260);
assert(
  q2("#toolhost-error")?.textContent ===
    "could not load toolhost status (HTTP 500): toolhost status unavailable" &&
    q2("#toolhost-status")?.textContent === "external",
  "toolhost load error: the error line is shown while the last known status stays on screen",
  q2("#toolhost-error")?.textContent,
);
toolhostGetStatus = 200;
toolhostState = managedToolhost("stopped");
click2(q2("#toolhost-refresh"));
await wait(280);
assert(q2("#toolhost-status")?.textContent === "stopped", "toolhost load error: Refresh recovers the status");
toolhostPostStatus = 500;
toolhostPostError = { error: "container runtime unavailable" };
click2(q2("#toolhost-start"));
await wait(300);
assert(
  noticeText() === "could not start the toolhost (HTTP 500): container runtime unavailable" &&
    !noticeIsOk() &&
    q2("#toolhost-start")?.disabled === false &&
    q2("#toolhost-stop")?.disabled === true,
  "toolhost action error: a 500 shows the console sentence and re-enables the controls for a retry",
  noticeText(),
);
toolhostPostStatus = 0;
toolhostPostError = { error: "toolhost action refused" };
failRegistryNetwork = "/api/toolhost";
click2(q2("#toolhost-refresh"));
await wait(240);
assert(
  (q2("#toolhost-error")?.textContent ?? "").startsWith("could not load toolhost status: "),
  "toolhost load error: a network failure is reported and stays retryable",
  q2("#toolhost-error")?.textContent,
);
click2(q2("#toolhost-refresh"));
await wait(260);
assert(
  q2("#toolhost-error") === null && q2("#toolhost-status")?.textContent === "stopped",
  "toolhost load error: Refresh recovers after the network failure",
);

// --- E. View switching: one right-pane view at a time; selecting a session closes them --------

click2(q2("#providers-toggle"));
await wait(260);
assert(
  q2("#providers-view") !== null &&
    q2("#toolhost-view") === null &&
    q2("#toolhost-toggle")?.getAttribute("aria-pressed") === "false" &&
    q2("#providers-toggle")?.getAttribute("aria-pressed") === "true",
  "switching: opening Providers closes Toolhost and moves the pressed state",
);
click2(q2("#mcp-toggle"));
await wait(260);
assert(
  q2("#mcp-view") !== null && q2("#providers-view") === null,
  "switching: opening MCP closes Providers",
);
click2(q2("#skills-toggle"));
await wait(260);
assert(q2("#skills-view") !== null && q2("#mcp-view") === null, "switching: opening Skills closes MCP");
click2(q2("#toolhost-toggle"));
await wait(260);
assert(
  q2("#toolhost-view") !== null && q2("#skills-view") === null && q2("#skills-toggle")?.getAttribute("aria-pressed") === "false",
  "switching: opening Toolhost closes Skills",
);
click2(q2("#projects-toggle"));
await wait(280);
assert(
  q2("#projects-view") !== null &&
    q2("#toolhost-view") === null &&
    q2("#toolhost-toggle")?.getAttribute("aria-pressed") === "false",
  "switching: opening Projects closes Toolhost",
);
click2(q2("#proposals-toggle"));
await wait(280);
assert(q2("#proposals-view") !== null && q2("#projects-view") === null, "switching: opening Proposals closes Projects");
click2(q2("#tools-toggle"));
await wait(260);
assert(
  q2("#tools-view") !== null &&
    q2("#proposals-view") === null &&
    q2("#proposals-toggle")?.getAttribute("aria-pressed") === "false",
  "switching: opening Tools closes Proposals",
);
click2(q2("#providers-toggle"));
await wait(280);
assert(q2("#providers-view") !== null && q2("#tools-view") === null, "switching: opening Providers closes Tools");
click2(q2("#providers-close"));
await wait(120);
assert(
  q2("#providers-view") === null &&
    q2("#providers-toggle")?.getAttribute("aria-pressed") === "false" &&
    q2("#detail-body") !== null,
  "switching: Close closes the registry view and returns to the selected session's detail",
);
click2(q2("#providers-toggle"));
await wait(260);
click2(row2("probe"));
await wait(220);
assert(
  q2("#providers-view") === null &&
    q2("#providers-toggle")?.getAttribute("aria-pressed") === "false" &&
    q2("#detail-body") !== null &&
    q2("#sessions") !== null,
  "switching: selecting a session closes the registry view and shows the detail pane",
);

// --- F. 401 handling for registry views and actions: back to the token form; reconnect resets ---

providersList = [
  providerFixture("alpha", { is_default: true, has_credential: true }),
  providerFixture("beta"),
];
click2(q2("#providers-toggle"));
await wait(260);
assert(qa2("#providers .registry-card").length === 2, "401: Providers reloads the two fake providers");
unauthorized = true;
click2(q2("#provider-default-action-1"));
await wait(280);
assert(
  q2("#token-input") !== null &&
    q2("#providers-view") === null &&
    q2("#providers-toggle") === null &&
    dom2.window.sessionStorage.getItem("limesToken") === null,
  "401 during a provider action: the token is dropped and the page returns to the token form",
);
unauthorized = false;
await connect2();
await wait(240);
assert(
  q2("#sessions") !== null &&
    q2("#providers-view") === null &&
    q2("#providers-toggle") !== null &&
    q2("#providers-toggle")?.getAttribute("aria-pressed") === "false" &&
    q2("#mcp-toggle")?.getAttribute("aria-pressed") === "false" &&
    noticeText() === "",
  "401 reconnect: the main view returns, the registry view stays closed and unpressed, no stale notice",
);
click2(q2("#skills-toggle"));
await wait(260);
assert(q2("#skills-view") !== null, "401: Skills opens after reconnect");
unauthorized = true;
click2(q2("#skills-refresh"));
await wait(280);
assert(
  q2("#token-input") !== null &&
    q2("#skills-view") === null &&
    q2("#providers-toggle") === null &&
    dom2.window.sessionStorage.getItem("limesToken") === null,
  "401 on a registry load: the token is dropped and the page returns to the token form",
);
unauthorized = false;
await connect2();
await wait(240);
assert(
  q2("#sessions") !== null && q2("#skills-view") === null && q2("#providers-toggle") !== null,
  "401 reconnect: registry state is reset and the main view is usable again",
);

// --- G. Luna CSS Style API wiring for the registry views (one #luna-css, base-only index.html) ---

{
  providersList = [
    providerFixture("magpie", { is_default: true, has_credential: true, style: "openai" }),
    providerFixture("claude", { style: "anthropic", has_credential: true }),
  ];
  mcpServersList = [
    mcpFixture("search", {
      tools: [{ name: "search" }, { name: "fetch" }],
      has_credential: true,
      sessions: ["s1", "s2"],
    }),
    mcpFixture("stored", { auth_header: "x-api-key", enabled: false }),
  ];
  skillsList = [
    skillFixture("analytics"),
    skillFixture("triage", { description: "" }),
  ];
  toolhostState = managedToolhost("running", "container limes-toolhost is running");

  const servedHtml = fs.readFileSync(htmlPath, "utf8");
  const lunaCssBefore = q2("style#luna-css")?.textContent ?? "";
  const tokensOf = (el) =>
    (el?.getAttribute("class") ?? "").split(/\s+/).filter(Boolean);
  const inLunaSheet = (token) =>
    lunaCssBefore.includes("." + token + "{") || lunaCssBefore.includes("." + token + ":");
  const atomWired = (el) => {
    const atoms = tokensOf(el).filter((token) => token.startsWith("_"));
    return el !== null && atoms.length > 0 && atoms.every((token) => inLunaSheet(token));
  };
  const assertMarkerAtomic = (el, markers, label) => {
    const tokens = tokensOf(el);
    const missing = markers.filter((marker) => !tokens.includes(marker));
    const first = tokens.slice(0, markers.length);
    const orderOk = markers.every((marker, i) => first[i] === marker);
    const atoms = tokens.filter((token) => token.startsWith("_"));
    const unwired = atoms.filter((token) => !inLunaSheet(token));
    assert(
      el !== null && missing.length === 0 && orderOk && atoms.length > 0 && unwired.length === 0,
      label,
      el === null
        ? "element missing"
        : "class=" + (el.getAttribute("class") ?? "") + " missing=" + missing.join(",") + " orderOk=" + orderOk + " unwired=" + unwired.join(","),
    );
  };
  const hasAtomRule = (el, markers, rule) => {
    const decl = rule.replace(/^\{/, "").replace(/\}$/, "");
    return tokensOf(el).some((token) => {
      if (markers.includes(token) || !token.startsWith("_")) return false;
      const start = lunaCssBefore.indexOf("." + token + "{");
      if (start < 0) return false;
      const end = lunaCssBefore.indexOf("}", start);
      return end > start && lunaCssBefore.slice(start, end).includes(decl);
    });
  };

  // index.html is still the base/token layer only: no registry selector, under 2 KiB, and the
  // served copy is the source page byte for byte.
  assert(
    Buffer.byteLength(servedHtml) < 2048 &&
      servedHtml === fs.readFileSync(path.join(uiDir, "site", "index.html"), "utf8"),
    "registry css: index.html is still the base/token layer (< 2 KiB), byte-identical to ui/site",
    "bytes=" + Buffer.byteLength(servedHtml),
  );
  const registryMarkers = [
    ".registry-", ".provider-", ".mcp-", ".skill-", ".toolhost-",
    ".providers-view", ".mcp-view", ".skills-view", ".toolhost-view",
  ];
  assert(
    registryMarkers.every((marker) => !servedHtml.includes(marker)),
    "registry css: no registry view/card/form selector was hand-written into index.html",
    registryMarkers.filter((marker) => servedHtml.includes(marker)).join(","),
  );
  assert(
    qa2("style").length === 2 &&
      qa2("style#luna-css").length === 1 &&
      doc2.head.lastElementChild?.id === "luna-css" &&
      !lunaCssBefore.includes("[object") &&
      !lunaCssBefore.includes("undefined"),
    "registry css: one generated #luna-css sheet is still the last head style and nothing else is injected",
    qa2("style").map((s) => s.id || "(static)").join(","),
  );
  assert(
    lunaCssBefore.includes("gap:6px 12px") &&
      lunaCssBefore.includes("background:#16243a") &&
      lunaCssBefore.includes("border-color:#2c4f7d") &&
      !/\.(registry|provider|mcp|skill|toolhost)-[a-z0-9-]*\{/.test(lunaCssBefore),
    "registry css: registry cards/facts/badges are generated atoms only (no marker selectors in the sheet)",
  );

  // Providers view.
  click2(q2("#providers-toggle"));
  await wait(280);
  const providersPressed = q2("#providers-toggle");
  assertMarkerAtomic(q2("#providers-view"), ["files-view", "providers-view"], "registry css: #providers-view keeps files-view/providers-view markers plus atoms");
  assertMarkerAtomic(q2("#providers"), ["registry-list"], "registry css: #providers keeps registry-list plus atoms");
  assertMarkerAtomic(q2("#provider-0"), ["registry-card"], "registry css: the default provider card keeps registry-card plus atoms");
  assertMarkerAtomic(q2("#provider-1"), ["registry-card"], "registry css: the plain provider card keeps registry-card plus atoms");
  assertMarkerAtomic(q2("#providers-hint"), ["hint"], "registry css: the Providers hint keeps its marker plus atoms");
  assertMarkerAtomic(q2("#provider-url-0"), ["file-meta", "registry-url"], "registry css: the base URL keeps file-meta/registry-url markers");
  assertMarkerAtomic(q2("#provider-default-0"), ["registry-badge", "registry-badge-accent"], "registry css: the default badge keeps its tone markers");
  assertMarkerAtomic(q2("#provider-add"), ["create"], "registry css: Add provider keeps the create marker");
  assertMarkerAtomic(q2("#providers-refresh"), ["cancel"], "registry css: Refresh keeps the cancel marker");
  assertMarkerAtomic(q2("#provider-edit-0"), ["download"], "registry css: Edit keeps the download marker");
  assertMarkerAtomic(q2("#provider-delete-0"), ["delete"], "registry css: Delete keeps the delete marker");
  assert(
    hasAtomRule(q2("#provider-0"), ["registry-card"], "{border-color:#2c4f7d}") &&
      !hasAtomRule(q2("#provider-1"), ["registry-card"], "{border-color:#2c4f7d}") &&
      hasAtomRule(q2("#provider-default-0"), ["registry-badge", "registry-badge-accent"], "{background:#16243a}"),
    "registry css: only the default card carries the stronger border atom; the accent badge carries its colour",
  );
  assert(
    tokensOf(providersPressed).includes("tools-toggle") &&
      tokensOf(providersPressed).includes("providers-toggle") &&
      hasAtomRule(providersPressed, ["tools-toggle", "providers-toggle"], "{background:var(--accent-soft)}") &&
      !hasAtomRule(q2("#mcp-toggle"), ["tools-toggle", "mcp-toggle"], "{background:var(--accent-soft)}") &&
      tokensOf(q2("#mcp-toggle")).includes("tools-toggle") &&
      tokensOf(q2("#mcp-toggle")).includes("mcp-toggle"),
    "registry css: the pressed Providers toggle carries the pressed atom while an unpressed toggle does not",
  );
  assert(
    atomWired(q2("#provider-0")?.querySelector(".registry-facts")) &&
      tokensOf(q2("#provider-0")?.querySelector(".registry-facts")).includes("registry-facts") &&
      hasAtomRule(q2("#provider-0")?.querySelector(".registry-facts"), ["registry-facts"], "{gap:6px 12px}"),
    "registry css: the card facts row keeps its registry-facts marker plus wired atoms",
  );
  // Provider form: registry markers and wired atoms for fields/actions/check row.
  click2(q2("#provider-add"));
  await wait(100);
  assertMarkerAtomic(q2("#provider-form"), ["registry-form"], "registry css: the provider form keeps registry-form");
  assertMarkerAtomic(q2("#provider-name"), ["registry-field"], "registry css: provider fields keep registry-field");
  assertMarkerAtomic(q2("#provider-style"), ["registry-field"], "registry css: the wire-style select keeps registry-field");
  assertMarkerAtomic(q2("#provider-make-default"), ["registry-check"], "registry css: the Make default checkbox keeps registry-check");
  assertMarkerAtomic(q2("#provider-save"), ["create"], "registry css: the provider Save button keeps create");
  assertMarkerAtomic(q2("#provider-cancel"), ["cancel"], "registry css: the provider Cancel button keeps cancel");
  assert(
    tokensOf(q2("#provider-form-title")).includes("registry-form-title") &&
      tokensOf(q2('[for="provider-make-default"]')).includes("registry-check-label") &&
      (q2("#provider-form .registry-form-actions")?.getAttribute("class") ?? "").includes("registry-form-actions") &&
      (q2('[for="provider-style"]')?.getAttribute("class") ?? "").includes("registry-check-label"),
    "registry css: the provider form's title, check label and actions keep their markers",
  );
  click2(q2("#provider-cancel"));
  await wait(100);

  // MCP view + form.
  click2(q2("#mcp-toggle"));
  await wait(280);
  assertMarkerAtomic(q2("#mcp-view"), ["files-view", "mcp-view"], "registry css: #mcp-view keeps files-view/mcp-view markers plus atoms");
  assertMarkerAtomic(q2("#mcp-0"), ["registry-card"], "registry css: an MCP card keeps registry-card plus atoms");
  assertMarkerAtomic(q2("#mcp-enabled-0"), ["registry-badge", "registry-badge-ok"], "registry css: the enabled badge keeps ok-tone markers");
  assertMarkerAtomic(q2("#mcp-tools-count-0"), ["registry-fact"], "registry css: the tool count keeps registry-fact");
  assertMarkerAtomic(q2("#mcp-edit-0"), ["download"], "registry css: MCP Edit keeps the download marker");
  assertMarkerAtomic(q2("#mcp-delete-0"), ["delete"], "registry css: MCP Delete keeps the delete marker");
  assert(
    hasAtomRule(q2("#mcp-enabled-0"), ["registry-badge", "registry-badge-ok"], "{background:var(--ok-bg)}") &&
      tokensOf(q2("#mcp-enabled-1")).includes("registry-badge") &&
      !tokensOf(q2("#mcp-enabled-1")).includes("registry-badge-ok"),
    "registry css: enabled carries the ok badge atom; disabled keeps the muted base badge",
  );
  click2(q2("#mcp-add"));
  await wait(100);
  assertMarkerAtomic(q2("#mcp-form"), ["registry-form"], "registry css: the MCP form keeps registry-form");
  assertMarkerAtomic(q2("#mcp-tools"), ["registry-field", "registry-textarea"], "registry css: the tools textarea keeps registry-field/registry-textarea");
  assertMarkerAtomic(q2("#mcp-enabled"), ["registry-check"], "registry css: the enabled checkbox keeps registry-check");
  assertMarkerAtomic(q2("#mcp-save"), ["create"], "registry css: MCP Save keeps create");
  assertMarkerAtomic(q2("#mcp-cancel"), ["cancel"], "registry css: MCP Cancel keeps cancel");
  assert(
    (q2("#mcp-form .registry-form-title")?.getAttribute("class") ?? "").includes("registry-form-title") &&
      (q2("#mcp-form .registry-form-actions")?.getAttribute("class") ?? "").includes("registry-form-actions") &&
      (q2('[for="mcp-enabled"]')?.getAttribute("class") ?? "").includes("registry-check-label"),
    "registry css: the MCP form's title/actions/check label keep their markers",
  );
  click2(q2("#mcp-cancel"));
  await wait(100);

  // Skills view + import form.
  click2(q2("#skills-toggle"));
  await wait(280);
  assertMarkerAtomic(q2("#skills-view"), ["files-view", "skills-view"], "registry css: #skills-view keeps files-view/skills-view markers plus atoms");
  assertMarkerAtomic(q2("#skill-import-form"), ["registry-form"], "registry css: the skill import form keeps registry-form");
  assertMarkerAtomic(q2("#skill-url"), ["registry-field"], "registry css: the skill URL field keeps registry-field");
  assertMarkerAtomic(q2("#skill-import"), ["create"], "registry css: Import skills keeps create");
  assertMarkerAtomic(q2("#skill-0"), ["registry-card"], "registry css: a skill card keeps registry-card plus atoms");
  assertMarkerAtomic(q2("#skill-description-0"), ["registry-description"], "registry css: the skill description keeps registry-description");
  assertMarkerAtomic(q2("#skill-source-0"), ["registry-fact"], "registry css: the skill source keeps registry-fact");
  assertMarkerAtomic(q2("#skill-delete-0"), ["delete"], "registry css: skill Delete keeps the delete marker");
  assert(
    tokensOf(q2("#skill-commit-0")).includes("registry-fact") &&
      q2("#skill-commit-0")?.getAttribute("title") === "abcdef0123456789abcdef0123456789abcdef01",
    "registry css: the short commit keeps registry-fact and the full commit title",
  );

  // Toolhost view: running badge (ok tone), detail, actions row and buttons.
  click2(q2("#toolhost-toggle"));
  await wait(280);
  assertMarkerAtomic(q2("#toolhost-view"), ["files-view", "toolhost-view"], "registry css: #toolhost-view keeps files-view/toolhost-view markers plus atoms");
  assertMarkerAtomic(q2("#toolhost-status"), ["registry-badge", "registry-badge-ok"], "registry css: the running toolhost badge keeps ok-tone markers");
  assertMarkerAtomic(q2("#toolhost-detail"), ["toolhost-detail"], "registry css: the toolhost detail keeps toolhost-detail");
  assertMarkerAtomic(q2("#toolhost-actions"), ["registry-actions", "toolhost-actions"], "registry css: the toolhost actions row keeps registry-actions/toolhost-actions");
  assertMarkerAtomic(q2("#toolhost-start"), ["create"], "registry css: Toolhost Start keeps create");
  assertMarkerAtomic(q2("#toolhost-stop"), ["delete"], "registry css: Toolhost Stop keeps delete");
  assertMarkerAtomic(q2("#toolhost-restart"), ["download"], "registry css: Toolhost Restart keeps download");
  assertMarkerAtomic(q2("#toolhost-refresh"), ["cancel"], "registry css: Toolhost Refresh keeps cancel");
  assert(
    hasAtomRule(q2("#toolhost-status"), ["registry-badge", "registry-badge-ok"], "{background:var(--ok-bg)}") &&
      hasAtomRule(q2("#toolhost-detail"), ["toolhost-detail"], "{white-space:pre-wrap}") &&
      hasAtomRule(q2("#toolhost-actions"), ["registry-actions", "toolhost-actions"], "{margin-top:12px}"),
    "registry css: the running badge, detail and action row carry their generated atoms",
  );

  // One unchanged sheet across every open/close, and no secret value or [object Object] in the DOM.
  assert(
    qa2("style#luna-css").length === 1 &&
      q2("style#luna-css")?.textContent === lunaCssBefore &&
      qa2("style").length === 2,
    "registry css: switching across the four registry views never duplicates or rewrites #luna-css",
  );
  const bodyText = doc2.body.textContent ?? "";
  assert(
    !bodyText.includes("[object Object]") &&
      !bodyText.includes("sk-super-secret") &&
      !bodyText.includes("sk-rotated") &&
      !bodyText.includes("mcp-secret") &&
      !(q2("#app")?.textContent ?? "").includes("[object Object]"),
    "registry css/dom: no [object Object] and no typed secret value appears anywhere in the rendered page",
  );
}

// --- H. Fine-grained registry views: registry signal changes update in place -----------------

// The legacy views still render through the root effect, but the four registry views are
// built once per open and their data/loading/error/list regions are reactive nodes. A
// registry signal change must therefore keep the `#*-view` root element (same DOM object)
// while updating its dynamic text, attributes and error lines in place.
const waitForRelease = async (getter) => {
  for (let i = 0; i < 50 && typeof getter() !== "function"; i += 1) await wait(20);
};
const releaseAndWait = async (getter) => {
  await waitForRelease(getter);
  getter()();
  await wait(280);
};

providersList = [providerFixture("alpha", { is_default: true, has_credential: true })];
providersStatus = 200;
click2(q2("#providers-toggle"));
await wait(260);
const providersRoot = q2("#providers-view");
assert(
  providersRoot !== null && q2("#providers-count")?.textContent === "1",
  "in-place providers: the view opens with the fake provider",
);
providersList = [
  providerFixture("alpha", { is_default: true, has_credential: true }),
  providerFixture("beta"),
];
deferNextProvidersGet = true;
click2(q2("#providers-refresh"));
await waitForRelease(() => releaseProvidersGet);
assert(
  q2("#providers-view") === providersRoot &&
    q2("#providers-refresh")?.disabled === true &&
    q2("#providers-count")?.textContent === "1",
  "in-place providers: a deferred Refresh sets loading and disables Refresh without replacing #providers-view",
);
await releaseAndWait(() => releaseProvidersGet);
assert(
  q2("#providers-view") === providersRoot &&
    q2("#providers-count")?.textContent === "2" &&
    qa2("#providers .registry-card").length === 2,
  "in-place providers: the refreshed list and count update inside the same #providers-view root",
  "same=" + (q2("#providers-view") === providersRoot) +
    " count=" + q2("#providers-count")?.textContent +
    " cards=" + qa2("#providers .registry-card").length +
    " html=" + (q2("#providers-view")?.textContent ?? "").slice(0, 160),
);
providersStatus = 500;
click2(q2("#providers-refresh"));
await wait(240);
assert(
  q2("#providers-view") === providersRoot &&
    q2("#providers-error") !== null &&
    (q2("#providers-error")?.textContent ?? "").includes("providers unavailable") &&
    q2("#providers-empty") === null &&
    q2("#providers") === null,
  "in-place providers: the error line updates inside the same root and replaces the list/empty regions",
  "same=" + (q2("#providers-view") === providersRoot) +
    " err=" + (q2("#providers-error")?.textContent ?? "<none>") +
    " list=" + (q2("#providers") !== null) +
    " empty=" + (q2("#providers-empty") !== null) +
    " html=" + (q2("#providers-view")?.textContent ?? "").slice(0, 200),
);
providersStatus = 200;
providersList = [
  providerFixture("alpha", {
    is_default: true,
    has_credential: true,
    style: "openai",
    base_url: "https://alpha.example/v1",
  }),
  providerFixture("beta", {
    style: "anthropic",
    base_url: "https://beta.example/v1",
  }),
];
click2(q2("#providers-refresh"));
await wait(260);
click2(q2("#provider-edit-0"));
await wait(100);
assert(
  q2("#provider-form") !== null &&
    q2("#provider-name")?.value === "alpha" &&
    q2("#provider-base-url")?.value === "https://alpha.example/v1" &&
    q2("#provider-style")?.value === "openai",
  "in-place providers: editing the first card prefills its name/base/style",
);
click2(q2("#provider-edit-1"));
await wait(100);
assert(
  q2("#provider-form") !== null &&
    q2("#provider-form-title")?.textContent === "Edit provider" &&
    q2("#provider-name")?.value === "beta" &&
    q2("#provider-base-url")?.value === "https://beta.example/v1" &&
    q2("#provider-style")?.value === "anthropic" &&
    q2("#provider-api-key")?.value === "" &&
    (q2("#provider-api-key")?.getAttribute("placeholder") ?? "").includes("Leave blank to keep"),
  "in-place providers: editing another card while the form is open re-prefills it without closing the form",
);
click2(q2("#provider-cancel"));
await wait(100);

mcpServersList = [mcpFixture("search")];
mcpStatus = 200;
click2(q2("#mcp-toggle"));
await wait(260);
const mcpRoot = q2("#mcp-view");
mcpServersList = [mcpFixture("search"), mcpFixture("stored", { enabled: false })];
deferNextMcpGet = true;
click2(q2("#mcp-refresh"));
await waitForRelease(() => releaseMcpGet);
assert(
  q2("#mcp-view") === mcpRoot &&
    q2("#mcp-refresh")?.disabled === true &&
    q2("#mcp-edit-0")?.disabled === true,
  "in-place mcp: loading disables Refresh and the existing card actions without replacing #mcp-view",
);
await releaseAndWait(() => releaseMcpGet);
assert(
  q2("#mcp-view") === mcpRoot &&
    q2("#mcp-count")?.textContent === "2" &&
    qa2("#mcp-servers .registry-card").length === 2 &&
    q2("#mcp-edit-0")?.disabled === false,
  "in-place mcp: the refreshed count/cards and re-enabled card actions stay inside the same root",
  "same=" + (q2("#mcp-view") === mcpRoot) +
    " count=" + q2("#mcp-count")?.textContent +
    " cards=" + qa2("#mcp-servers .registry-card").length +
    " edit=" + q2("#mcp-edit-0")?.disabled +
    " html=" + (q2("#mcp-view")?.textContent ?? "").slice(0, 160),
);

skillsList = [skillFixture("analytics")];
skillsStatus = 200;
click2(q2("#skills-toggle"));
await wait(260);
const skillsRoot = q2("#skills-view");
skillsList = [skillFixture("analytics"), skillFixture("triage")];
deferNextSkillsGet = true;
click2(q2("#skills-refresh"));
await waitForRelease(() => releaseSkillsGet);
assert(
  q2("#skills-view") === skillsRoot &&
    q2("#skills-refresh")?.disabled === true &&
    q2("#skill-import")?.disabled === true,
  "in-place skills: loading disables Refresh and the always-visible import button without replacing #skills-view",
);
await releaseAndWait(() => releaseSkillsGet);
assert(
  q2("#skills-view") === skillsRoot &&
    q2("#skills-count")?.textContent === "2" &&
    qa2("#skills .registry-card").length === 2 &&
    q2("#skill-import")?.disabled === false,
  "in-place skills: the refreshed count/cards and re-enabled import button stay inside the same root",
  "same=" + (q2("#skills-view") === skillsRoot) +
    " count=" + q2("#skills-count")?.textContent +
    " cards=" + qa2("#skills .registry-card").length +
    " import=" + q2("#skill-import")?.disabled +
    " html=" + (q2("#skills-view")?.textContent ?? "").slice(0, 160),
);

toolhostState = managedToolhost("stopped");
toolhostGetStatus = 200;
click2(q2("#toolhost-toggle"));
await wait(260);
const toolhostRoot = q2("#toolhost-view");
assert(
  q2("#toolhost-status")?.textContent === "stopped" &&
    q2("#toolhost-start")?.disabled === false &&
    q2("#toolhost-stop")?.disabled === true &&
    q2("#toolhost-restart")?.disabled === false,
  "in-place toolhost: the stopped state enables Start/Restart and disables Stop",
);
toolhostState = managedToolhost("running", "container limes-toolhost is running");
deferNextToolhostGet = true;
click2(q2("#toolhost-refresh"));
await waitForRelease(() => releaseToolhostGet);
assert(
  q2("#toolhost-view") === toolhostRoot &&
    q2("#toolhost-refresh")?.disabled === true &&
    q2("#toolhost-start")?.disabled === true &&
    q2("#toolhost-stop")?.disabled === true &&
    q2("#toolhost-restart")?.disabled === true,
  "in-place toolhost: loading disables all three actions without replacing #toolhost-view",
);
await releaseAndWait(() => releaseToolhostGet);
assert(
  q2("#toolhost-view") === toolhostRoot &&
    q2("#toolhost-status")?.textContent === "running" &&
    q2("#toolhost-status")?.classList.contains("registry-badge-ok") === true &&
    q2("#toolhost-start")?.disabled === true &&
    q2("#toolhost-stop")?.disabled === false &&
    q2("#toolhost-restart")?.disabled === false,
  "in-place toolhost: the refreshed status badge class/text and action disabled states update inside the same root",
);

// --- I. Fine-grained Proposals and Tools artifacts views: updates stay inside the same root ---

// Proposals: the same #proposals-view root survives a deferred Refresh (loading), a
// reload/action (count/card/label changes) and an error; the drafts stay in their inputs.
await reset2([probeBase(), benchBase()]);
proposalsList = [proposalFixture()];
proposalsStatus = 200;
click2(q2("#proposals-toggle"));
await wait(260);
const proposalsRoot = q2("#proposals-view");
assert(
  proposalsRoot !== null &&
    q2("#proposals-count")?.textContent === "1" &&
    q2("#proposal-0") !== null,
  "in-place proposals: the view opens with the fake proposal",
);
setProposalScope(0, "shared");
type2(q2("#proposal-reason-0"), "hold while refreshing");
await wait(60);
proposalsList = [
  proposalFixture(),
  proposalFixture({ id: tlId("b"), name: "other_tool", session_id: "" }),
];
deferNextProposalsGet = true;
click2(q2("#proposals-refresh"));
await waitForRelease(() => releaseProposalsGet);
assert(
  q2("#proposals-view") === proposalsRoot &&
    q2("#proposals-refresh")?.disabled === true &&
    q2("#proposal-grant-0")?.disabled === true &&
    q2("#proposals-count")?.textContent === "1" &&
    q2("#proposal-scope-0")?.value === "shared" &&
    q2("#proposal-reason-0")?.value === "hold while refreshing",
  "in-place proposals: a deferred Refresh disables Refresh/card controls and keeps the typed drafts without replacing #proposals-view",
  "same=" + (q2("#proposals-view") === proposalsRoot) +
    " refresh=" + q2("#proposals-refresh")?.disabled +
    " grant=" + q2("#proposal-grant-0")?.disabled +
    " count=" + q2("#proposals-count")?.textContent +
    " scope=" + q2("#proposal-scope-0")?.value +
    " reason=" + q2("#proposal-reason-0")?.value,
);
await releaseAndWait(() => releaseProposalsGet);
assert(
  q2("#proposals-view") === proposalsRoot &&
    q2("#proposals-count")?.textContent === "2" &&
    qa2("#proposals .proposal-card").length === 2 &&
    q2("#proposal-scope-0")?.value === "shared" &&
    q2("#proposal-reason-0")?.value === "hold while refreshing" &&
    q2("#proposal-grant-0")?.disabled === false,
  "in-place proposals: the refreshed count/cards update inside the same root and the drafts re-prefill by proposal id",
  "same=" + (q2("#proposals-view") === proposalsRoot) +
    " count=" + q2("#proposals-count")?.textContent +
    " cards=" + qa2("#proposals .proposal-card").length +
    " scope=" + q2("#proposal-scope-0")?.value +
    " reason=" + q2("#proposal-reason-0")?.value,
);
proposalsList = [proposalFixture()];
proposalsStatus = 200;
click2(q2("#proposals-refresh"));
await wait(240);
deferNextProposalAction = true;
click2(q2("#proposal-grant-0"));
await waitForRelease(() => releaseProposalAction);
assert(
  q2("#proposals-view") === proposalsRoot &&
    q2("#proposal-grant-0")?.textContent === "Granting…" &&
    q2("#proposal-reject-0")?.textContent === "Reject" &&
    q2("#proposals-refresh")?.disabled === true &&
    q2("#proposal-status-0")?.textContent === "pending",
  "in-place proposals: an in-flight action updates the button labels/disabled state inside the same root",
  "same=" + (q2("#proposals-view") === proposalsRoot) +
    " grant=" + q2("#proposal-grant-0")?.textContent +
    " reject=" + q2("#proposal-reject-0")?.textContent,
);
await releaseAndWait(() => releaseProposalAction);
assert(
  q2("#proposals-view") !== null &&
    q2("#proposal-status-0")?.textContent === "active" &&
    q2("#proposal-revoke-0") !== null &&
    q2("#proposals-refresh")?.disabled === false,
  "in-place proposals: the action result shows the active card",
  "status=" + q2("#proposal-status-0")?.textContent,
);
// The success notice is still read by the root effect, so it repaints the shell once; the
// proposal state itself is still patched inside whichever root is current afterwards.
const proposalsAfterActionRoot = q2("#proposals-view");
proposalsStatus = 500;
click2(q2("#proposals-refresh"));
await wait(240);
assert(
  proposalsAfterActionRoot !== null &&
    q2("#proposals-view") === proposalsAfterActionRoot &&
    q2("#proposals-error") !== null &&
    (q2("#proposals-error")?.textContent ?? "").includes("tool proposals unavailable") &&
    q2("#proposals") === null &&
    q2("#proposals-count")?.textContent === "1",
  "in-place proposals: the error line updates inside the same root and replaces the list",
  "same=" + (q2("#proposals-view") === proposalsAfterActionRoot) +
    " err=" + (q2("#proposals-error")?.textContent ?? "<none>") +
    " list=" + (q2("#proposals") !== null),
);

// Tools artifacts: the sidebar label and #tools-view are reactive nodes now; a deferred load,
// a refreshed count, an empty list, a 500 and a 404 all patch them in place.
await reset2([probeBase(), benchBase()]);
toolsList = freshToolsList();
toolsStatus = 200;
click2(q2("#tools-toggle"));
await wait(260);
const toolsRoot = q2("#tools-view");
assert(
  toolsRoot !== null &&
    q2("#tools-count")?.textContent === "3" &&
    q2("#tools-toggle")?.textContent === "Tools (3)",
  "in-place tools: the view opens with the fake artifacts and the reactive label",
  q2("#tools-toggle")?.textContent,
);
toolsList = freshToolsList().slice(0, 2);
deferNextToolsGet = true;
click2(q2("#tools-refresh"));
await waitForRelease(() => releaseToolsGet);
assert(
  q2("#tools-view") === toolsRoot &&
    q2("#tools-refresh")?.disabled === true &&
    q2("#tools-loading") !== null &&
    q2("#tools") === null &&
    q2("#tools-count")?.textContent === "3" &&
    q2("#tools-toggle")?.textContent === "Tools (3)",
  "in-place tools: a deferred Refresh shows loading and disables Refresh without replacing #tools-view",
  "same=" + (q2("#tools-view") === toolsRoot) +
    " refresh=" + q2("#tools-refresh")?.disabled +
    " loading=" + (q2("#tools-loading") !== null) +
    " label=" + q2("#tools-toggle")?.textContent,
);
await releaseAndWait(() => releaseToolsGet);
assert(
  q2("#tools-view") === toolsRoot &&
    q2("#tools-count")?.textContent === "2" &&
    q2("#tools-refresh")?.disabled === false &&
    q2("#tools-toggle")?.textContent === "Tools (2)" &&
    toolCards().length === 2,
  "in-place tools: the refreshed count/cards and sidebar label update inside the same root",
  "same=" + (q2("#tools-view") === toolsRoot) +
    " count=" + q2("#tools-count")?.textContent +
    " label=" + q2("#tools-toggle")?.textContent +
    " cards=" + toolCards().length,
);
toolsList = [];
click2(q2("#tools-refresh"));
await wait(240);
assert(
  q2("#tools-view") === toolsRoot &&
    q2("#tools-count")?.textContent === "0" &&
    q2("#tools-toggle")?.textContent === "Tools (0)" &&
    q2("#tools-empty")?.textContent ===
      "No tool artifacts are registered in this console's MCP registry." &&
    toolCards().length === 0,
  "in-place tools: the empty state and count update inside the same root",
  "same=" + (q2("#tools-view") === toolsRoot) +
    " count=" + q2("#tools-count")?.textContent +
    " label=" + q2("#tools-toggle")?.textContent,
);
toolsStatus = 500;
toolsError = { error: "registry exploded" };
click2(q2("#tools-refresh"));
await wait(240);
assert(
  q2("#tools-view") === toolsRoot &&
    q2("#tools-error")?.textContent ===
      "could not load tool artifacts (HTTP 500): registry exploded" &&
    q2("#tools-empty") === null &&
    q2("#tools") === null &&
    q2("#tools-toggle")?.textContent === "Tools (0)",
  "in-place tools: the error line updates inside the same root and keeps the label",
  "same=" + (q2("#tools-view") === toolsRoot) +
    " err=" + (q2("#tools-error")?.textContent ?? "<none>") +
    " label=" + q2("#tools-toggle")?.textContent,
);
toolsStatus = 404;
toolsError = { error: "no such endpoint" };
click2(q2("#tools-refresh"));
await wait(240);
assert(
  q2("#tools-view") === toolsRoot &&
    q2("#tools-empty")?.textContent ===
      "This console does not expose tool artifacts (GET /api/tools returned 404)." &&
    q2("#tools-error") === null &&
    q2("#tools-toggle")?.textContent === "Tools",
  "in-place tools: the unsupported state updates inside the same root and drops the label count",
  "same=" + (q2("#tools-view") === toolsRoot) +
    " label=" + q2("#tools-toggle")?.textContent,
);

// --- J. Fine-grained Files and Projects views: updates stay inside the same root -------------

// Files: the view is built once per open. A deferred initial Sources load shows the loading
// state in the frame, a deferred Refresh keeps the old list while loading, a tab switch changes
// the tab class/aria and body in place, picking a preview updates the preview panel and tree
// selection in place, and the Save-to-folder panel opens/changes inside the same root.
await reset2(
  [probeBase(), benchBase(), filedBase()],
  { filed: { running: false, status: "done", summary: "done" } },
  { hostBridge: bridgeFixture() },
);
deferNextSourcesGet = true;
click2(row2("filed"));
await wait(120);
click2(q2("#files-toggle"));
await wait(120);
const filesRoot = q2("#files-view");
assert(
  filesRoot !== null &&
    q2("#sources-loading") !== null &&
    q2("#sources") === null &&
    q2("#files-refresh")?.disabled === true,
  "in-place files: a deferred initial Sources load shows loading inside #files-view",
  "root=" + (filesRoot !== null) +
    " loading=" + (q2("#sources-loading") !== null) +
    " refresh=" + q2("#files-refresh")?.disabled,
);
const sourcesTab = q2("#files-tab-sources");
await releaseAndWait(() => releaseSourcesGet);
assert(
  q2("#files-view") === filesRoot &&
    q2("#sources-loading") === null &&
    qa2("#sources .source-row").length === 2 &&
    q2("#files-tab-sources") === sourcesTab &&
    q2("#files-tab-sources")?.classList.contains("active") === true &&
    q2("#files-tab-sources")?.getAttribute("aria-selected") === "true",
  "in-place files: the Sources answer fills the list inside the same root and tab",
  "same=" + (q2("#files-view") === filesRoot) +
    " rows=" + qa2("#sources .source-row").length +
    " tab=" + (q2("#files-tab-sources") === sourcesTab),
);
sourcesBySession.filed = [
  ...sourcesBySession.filed,
  {
    ...sourcesBySession.filed[0],
    id: "src_c",
    title: "third.txt",
    path: "sources/third.txt",
  },
];
deferNextSourcesGet = true;
click2(q2("#files-refresh"));
await waitForRelease(() => releaseSourcesGet);
assert(
  q2("#files-view") === filesRoot &&
    q2("#files-refresh")?.disabled === true &&
    qa2("#sources .source-row").length === 2,
  "in-place files: a deferred Refresh disables Refresh and keeps the old rows without replacing #files-view",
  "same=" + (q2("#files-view") === filesRoot) +
    " refresh=" + q2("#files-refresh")?.disabled +
    " rows=" + qa2("#sources .source-row").length,
);
await releaseAndWait(() => releaseSourcesGet);
assert(
  q2("#files-view") === filesRoot &&
    q2("#files-refresh")?.disabled === false &&
    qa2("#sources .source-row").length === 3,
  "in-place files: the refreshed rows update inside the same #files-view root",
  "same=" + (q2("#files-view") === filesRoot) +
    " rows=" + qa2("#sources .source-row").length,
);
click2(q2("#files-tab-workspace"));
await wait(260);
assert(
  q2("#files-view") === filesRoot &&
    q2("#files-tab-sources") === sourcesTab &&
    q2("#files-tab-sources")?.classList.contains("active") === false &&
    q2("#files-tab-sources")?.getAttribute("aria-selected") === "false" &&
    q2("#files-tab-sources")?.getAttribute("aria-current") === "false" &&
    q2("#files-tab-workspace")?.classList.contains("active") === true &&
    q2("#files-tab-workspace")?.getAttribute("aria-selected") === "true" &&
    q2("#workspace-tree") !== null &&
    q2("#sources") === null,
  "in-place files: switching tabs updates the same tab buttons/classes/aria and body inside the same root",
  "same=" + (q2("#files-view") === filesRoot) +
    " srcActive=" + q2("#files-tab-sources")?.classList.contains("active") +
    " wsActive=" + q2("#files-tab-workspace")?.classList.contains("active"),
);
const notesRow = q2('#workspace-tree [data-path="notes.md"]');
click2(notesRow);
await wait(220);
assert(
  q2("#files-view") === filesRoot &&
    q2('#workspace-tree [data-path="notes.md"]') === notesRow &&
    q2('#workspace-tree [data-path="notes.md"]')?.classList.contains("selected") === true &&
    q2('#workspace-tree [data-path="notes.md"]')?.getAttribute("aria-current") === "true" &&
    q2("#preview-title")?.textContent === "notes.md" &&
    q2("#preview-origin")?.textContent === "workspace" &&
    q2("#preview-text") !== null,
  "in-place files: picking a workspace file updates the tree row class/aria and preview inside the same root",
  "same=" + (q2("#files-view") === filesRoot) +
    " row=" + (q2('#workspace-tree [data-path="notes.md"]') === notesRow) +
    " title=" + q2("#preview-title")?.textContent,
);
click2(q2("#files-save-folder"));
await waitFor(() => q2("#save-candidates") !== null || q2("#save-empty") !== null);
await wait(80);
const savePanel = q2("#save-folder-panel");
const saveLabelBefore = q2("#save-confirm")?.textContent ?? "";
assert(
  q2("#files-view") === filesRoot &&
    savePanel !== null &&
    q2("#save-confirm")?.textContent === "Save 3 files",
  "in-place files: Save to folder opens its panel inside the same root with the checked artifacts",
  "same=" + (q2("#files-view") === filesRoot) +
    " panel=" + (savePanel !== null) +
    " label=" + q2("#save-confirm")?.textContent,
);
setCheck2(q2("#save-file-0"), false);
await wait(80);
assert(
  q2("#files-view") === filesRoot &&
    q2("#save-folder-panel") === savePanel &&
    q2("#save-confirm")?.textContent === "Save 2 files" &&
    saveLabelBefore === "Save 3 files" &&
    qa2("#save-candidates .save-candidate")[0]?.classList.contains("selected") === false,
  "in-place files: toggling a save candidate updates its class and the confirm count inside the same panel/root",
  "same=" + (q2("#files-view") === filesRoot) +
    " panel=" + (q2("#save-folder-panel") === savePanel) +
    " label=" + q2("#save-confirm")?.textContent,
);

// Projects: the frame survives a deferred Refresh (loading), the refreshed count/cards, and an
// in-flight create that keeps the typed form values and updates the Save button in place.
await reset2([probeBase(), benchBase()]);
projectsList = [projectFixture("prj_1", "Alpha", "https://example.com/o/a.git", "main", "Read the docs")];
click2(q2("#projects-toggle"));
await wait(260);
const projectsRoot = q2("#projects-view");
assert(
  projectsRoot !== null &&
    q2("#projects-count")?.textContent === "1" &&
    qa2("#projects .project-card").length === 1,
  "in-place projects: the view opens with the saved project",
  "count=" + q2("#projects-count")?.textContent,
);
projectsList = [
  projectFixture("prj_1", "Alpha", "https://example.com/o/a.git", "main", "Read the docs"),
  projectFixture("prj_2", "Beta", "file:///tmp/b.git", null, ""),
];
deferNextProjectsGet = true;
click2(q2("#projects-refresh"));
await waitForRelease(() => releaseProjectsGet);
assert(
  q2("#projects-view") === projectsRoot &&
    q2("#projects-refresh")?.disabled === true &&
    q2("#projects-count")?.textContent === "1" &&
    qa2("#projects .project-card").length === 1,
  "in-place projects: a deferred Refresh disables Refresh and keeps the old list without replacing #projects-view",
  "same=" + (q2("#projects-view") === projectsRoot) +
    " refresh=" + q2("#projects-refresh")?.disabled +
    " count=" + q2("#projects-count")?.textContent,
);
await releaseAndWait(() => releaseProjectsGet);
assert(
  q2("#projects-view") === projectsRoot &&
    q2("#projects-count")?.textContent === "2" &&
    qa2("#projects .project-card").length === 2 &&
    q2("#projects-refresh")?.disabled === false,
  "in-place projects: the refreshed count/cards update inside the same #projects-view root",
  "same=" + (q2("#projects-view") === projectsRoot) +
    " count=" + q2("#projects-count")?.textContent +
    " cards=" + qa2("#projects .project-card").length,
);
type2(q2("#project-name"), "Gamma");
type2(q2("#project-url"), "https://example.com/o/g.git");
type2(q2("#project-ref"), "dev");
type2(q2("#project-instructions"), "Do gamma");
deferNextProjectPost = true;
click2(q2("#project-save"));
await waitForRelease(() => releaseProjectPost);
assert(
  q2("#projects-view") === projectsRoot &&
    q2("#project-save")?.disabled === true &&
    q2("#project-save")?.textContent === "Saving…" &&
    q2("#project-name")?.value === "Gamma" &&
    q2("#project-url")?.value === "https://example.com/o/g.git" &&
    q2("#project-ref")?.value === "dev" &&
    q2("#project-instructions")?.value === "Do gamma",
  "in-place projects: an in-flight create disables and relabels Save while keeping the typed values",
  "same=" + (q2("#projects-view") === projectsRoot) +
    " save=" + q2("#project-save")?.textContent +
    " name=" + q2("#project-name")?.value,
);
await releaseAndWait(() => releaseProjectPost);
assert(
  q2("#project-name")?.value === "" &&
    q2("#project-url")?.value === "" &&
    q2("#project-ref")?.value === "" &&
    q2("#project-instructions")?.value === "" &&
    qa2("#projects .project-card").length === 3,
  "in-place projects: a successful create clears the form and reloads the list",
  "cards=" + qa2("#projects .project-card").length +
    " name=" + q2("#project-name")?.value,
);

// ---------------------------------------------------------------------------------------
// Fine-grained shell: the page mounts once and every remaining region updates in place.
// Capture stable DOM elements, then drive session/timeline/notice/banner/composer/auth
// changes and assert the same elements survive (no root repaint).
// ---------------------------------------------------------------------------------------
await reset2([probeBase(), benchBase()]);
click2(row2("probe"));
await wait(320);
const shellRootEl = q2(".app");
const shellProbeRow = row2("probe");
const shellBenchRow = row2("bench");
const shellDetailBody = q2("#detail-body");
const shellComposerInput = q2("#say-input");
const shellSendButton = q2("#send");
const shellNoticeElement = q2("#notice");
const shellBannerElement = q2("#connection-banner");
const authBefore = q2(".auth");
assert(
  shellRootEl !== null &&
    shellProbeRow !== null &&
    shellBenchRow !== null &&
    shellDetailBody !== null &&
    shellComposerInput !== null &&
    shellSendButton !== null &&
    shellNoticeElement !== null &&
    shellBannerElement !== null,
  "in-place shell: the session pane, composer, notice and connection banner exist with stable roots",
);
const shellFirstTimelineRow = qa2("#timeline li.ev")[0];
assert(
  shellFirstTimelineRow !== undefined &&
    qa2("#timeline li.ev").length >= 2,
  "in-place shell: the selected session's timeline loaded",
  "rows=" + qa2("#timeline li.ev").length,
);
// A list poll changes a row's text/status class; the row element itself must survive.
sessionList[0].status = "done";
sessionList[0].turns = 99;
await waitFor(
  () =>
    q2("#session-probe .turns")?.textContent === "99 turns" &&
    q2("#session-probe .status")?.textContent === "done",
  7500,
);
assert(
  row2("probe") === shellProbeRow &&
    q2("#session-probe .status")?.classList.contains("status-done") &&
    q2("#session-probe .turns")?.textContent === "99 turns",
  "in-place sessions: a row keeps its element while its status class/turns text update",
  "same=" + (row2("probe") === shellProbeRow) +
    " status=" + q2("#session-probe .status")?.className,
);
// The timeline poll appends rows; the existing row and the scrolling pane survive.
await waitFor(
  () => qa2("#timeline li.ev").length > 2,
  3500,
);
assert(
  qa2("#timeline li.ev")[0] === shellFirstTimelineRow &&
    q2("#detail-body") === shellDetailBody &&
    q2(".app") === shellRootEl,
  "in-place timeline: an appended event keeps the existing row, #detail-body and the app root",
  "sameRow=" + (qa2("#timeline li.ev")[0] === shellFirstTimelineRow) +
    " samePane=" + (q2("#detail-body") === shellDetailBody),
);
// Selecting another session updates the row classes and detail content in place; the
// composer's disabled state follows the newly loading capabilities without replacing inputs.
click2(row2("bench"));
assert(
  shellSendButton === q2("#send") &&
    shellComposerInput === q2("#say-input") &&
    shellSendButton.disabled === true &&
    shellNoticeElement === q2("#notice") &&
    shellDetailBody === q2("#detail-body"),
  "in-place selection: the composer/notice/detail elements survive and Send disables while facts load",
  "sameSend=" + (shellSendButton === q2("#send")) +
    " disabled=" + shellSendButton.disabled,
);
await waitFor(
  () =>
    q2("#send")?.disabled === false &&
    q2("#bench") !== null,
  2500,
);
assert(
  row2("probe") === shellProbeRow &&
    row2("bench") === shellBenchRow &&
    row2("probe")?.classList.contains("selected") === false &&
    row2("bench")?.classList.contains("selected") === true &&
    q2("#detail-body") === shellDetailBody,
  "in-place selection: the same row elements switch their selected class and #detail-body survives",
  "probeSelected=" + row2("probe")?.classList.contains("selected") +
    " benchSelected=" + row2("bench")?.classList.contains("selected"),
);
// The composer keeps its element across a send; the notice element updates text and class.
type2(shellComposerInput, "ping the agent");
click2(shellSendButton);
await waitFor(
  () => q2("#notice")?.textContent === "queued for the agent's next turn",
  2000,
);
assert(
  q2("#notice") === shellNoticeElement &&
    q2("#notice")?.classList.contains("ok") &&
    q2("#say-input") === shellComposerInput &&
    q2(".app") === shellRootEl,
  "in-place notice: sending updates the same notice element's text/ok class and keeps the composer",
  "sameNotice=" + (q2("#notice") === shellNoticeElement) +
    " class=" + q2("#notice")?.className,
);
// A failed poll raises the same connection-banner element; a successful reload clears it in
// place without replacing the shell or the composer.
failPolls = true;
click2(row2("bench"));
await waitFor(
  () => (q2("#connection-banner")?.textContent ?? "").includes("unreachable"),
  2500,
);
assert(
  q2("#connection-banner") === shellBannerElement &&
    q2("#say-input") === shellComposerInput,
  "in-place connection banner: a failed poll updates the same banner element",
  "sameBanner=" + (q2("#connection-banner") === shellBannerElement) +
    " text=" + q2("#connection-banner")?.textContent,
);
failPolls = false;
click2(row2("bench"));
await waitFor(
  () => q2("#connection-banner")?.textContent === "",
  2500,
);
assert(
  q2("#connection-banner") === shellBannerElement &&
    q2("#detail-body") === shellDetailBody &&
    q2(".app") === shellRootEl,
  "in-place connection banner: recovery clears the same banner and keeps the shell",
  "sameBanner=" + (q2("#connection-banner") === shellBannerElement),
);
// Auth phase: a notice change inside the token form keeps the panel, input and notice
// elements; phase switching mounts the auth subtree only.
click2(q2("#disconnect"));
await wait(120);
const authPanel = q2(".auth");
const tokenField = q2("#token-input");
const authNotice = q2("#auth-notice");
assert(
  authPanel !== null &&
    tokenField !== null &&
    authNotice !== null &&
    q2(".app") === null &&
    authPanel !== authBefore,
  "in-place auth: the token panel mounts on the auth phase and the main shell is unmounted",
);
type2(tokenField, "");
click2(q2("#connect"));
await wait(80);
assert(
  q2(".auth") === authPanel &&
    q2("#token-input") === tokenField &&
    q2("#auth-notice") === authNotice &&
    q2("#auth-notice")?.textContent === "Paste the console token first.",
  "in-place auth: a token refusal updates the same panel/input/notice elements",
  "samePanel=" + (q2(".auth") === authPanel) +
    " text=" + q2("#auth-notice")?.textContent,
);
await connect2();
await wait(180);
assert(
  q2(".app") !== null && q2(".auth") === null,
  "in-place auth: reconnecting remounts the main shell and unmounts the auth panel",
);

// =======================================================================================
// UI feature completion: provider fields + shared credential modes, Secrets view, session
// provider override and Retention view. The fakes above serve the widened contracts.
// =======================================================================================

// --- E. Providers: api_tags/anthropic_version/enabled, credential modes, shared secret picker ---

await reset2([probeBase(), benchBase()]);
providersList = [
  providerFixture("magpie", {
    is_default: true,
    has_credential: true,
    style: "openai",
    api_tags: ["fast", "long-context"],
    anthropic_version: "2023-06-01",
    enabled: true,
  }),
  providerFixture("claude", {
    style: "anthropic",
    has_credential: false,
    api_tags: [],
    anthropic_version: null,
    enabled: false,
  }),
];
click2(q2("#providers-toggle"));
await wait(260);
assert(
  q2("#provider-tags-0")?.textContent === "api tags: fast, long-context" &&
    q2("#provider-anthropic-version-0")?.textContent ===
      "anthropic version: 2023-06-01" &&
    q2("#provider-0")?.getAttribute("data-enabled") === "true" &&
    q2("#provider-1")?.getAttribute("data-enabled") === "false" &&
    q2("#provider-disabled-1")?.textContent === "disabled" &&
    q2("#provider-tags-1")?.textContent === "api tags: none" &&
    q2("#provider-anthropic-version-1")?.textContent ===
      "anthropic version: not set",
  "providers completion: cards display api_tags, anthropic_version and enabled state",
);

// Add: enabled, comma/JSON api_tags and anthropic_version are parsed and sent; the default
// credential mode is a new (write-only) key.
click2(q2("#provider-add"));
await wait(80);
assert(
  q2("#provider-enabled")?.checked === true &&
    q2("#provider-cred-mode")?.value === "new" &&
    [...qa2("#provider-cred-mode option")].map((o) => o.value).join(",") ===
      "new,existing" &&
    q2("#provider-api-tags")?.value === "" &&
    q2("#provider-anthropic-version")?.value === "" &&
    q2("#provider-api-key") !== null &&
    q2("#provider-secret") === null,
  "providers form: the new fields open with enabled ticked, credential mode new and no stored-secret picker",
);
type2(q2("#provider-name"), "tagged");
type2(q2("#provider-base-url"), "https://tagged.example/v1");
type2(q2("#provider-api-key"), "sk-tagged");
type2(q2("#provider-api-tags"), '["fast", "long-context"]');
type2(q2("#provider-anthropic-version"), "2024-01-01");
setCheckbox(q2("#provider-enabled"), false);
const providerCompleteSaveMark = calls.length;
click2(q2("#provider-save"));
await wait(300);
const providerCompleteBody = callBody(
  callsFor(providerCompleteSaveMark, "POST", "/api/providers")[0],
);
assert(
  providerCompleteBody?.api_tags?.join(",") === "fast,long-context" &&
    providerCompleteBody?.anthropic_version === "2024-01-01" &&
    providerCompleteBody?.enabled === false &&
    providerCompleteBody?.credential?.value === "sk-tagged" &&
    !bodyHasKey(providerCompleteBody, "api_key"),
  "providers add completion: POST carries api_tags, anthropic_version, enabled and the write-only credential",
  JSON.stringify(providerCompleteBody),
);
{
  const taggedIndex = cardIndex("#providers .registry-card", "tagged");
  assert(
    taggedIndex >= 0 &&
      q2("#provider-tags-" + taggedIndex)?.textContent ===
        "api tags: fast, long-context" &&
      q2("#provider-anthropic-version-" + taggedIndex)?.textContent ===
        "anthropic version: 2024-01-01" &&
      q2("#provider-" + taggedIndex)?.getAttribute("data-enabled") === "false" &&
      q2("#provider-disabled-" + taggedIndex)?.textContent === "disabled",
    "providers add completion: the reloaded card shows the stored tags/version and disabled badge",
  );
}

// Invalid api_tags: validated client-side; nothing is sent and the form stays.
click2(q2("#provider-add"));
await wait(80);
type2(q2("#provider-name"), "bad-tags");
type2(q2("#provider-base-url"), "https://bad.example/v1");
type2(q2("#provider-api-tags"), '["ok", 5]');
const providerBadTagsMark = calls.length;
click2(q2("#provider-save"));
await wait(120);
assert(
  callsFor(providerBadTagsMark, "POST", "/api/providers").length === 0 &&
    noticeText().startsWith("api_tags must be") &&
    !noticeIsOk() &&
    q2("#provider-form") !== null &&
    q2("#provider-api-tags")?.value === '["ok", 5]',
  "providers tags validation: a malformed JSON tag list shows the sentence, sends nothing and keeps the form",
  noticeText(),
);
click2(q2("#provider-cancel"));
await wait(80);

// Edit magpie: prefilled tags/version/enabled; comma tags round-trip, a blank anthropic version
// clears with null, and a blank key keeps the stored credential.
{
  const magpieIdx = cardIndex("#providers .registry-card", "magpie");
  click2(q2("#provider-edit-" + magpieIdx));
  await wait(100);
  assert(
    q2("#provider-api-tags")?.value === "fast, long-context" &&
      q2("#provider-anthropic-version")?.value === "2023-06-01" &&
      q2("#provider-enabled")?.checked === true &&
      q2("#provider-cred-mode")?.value === "keep" &&
      [...qa2("#provider-cred-mode option")].map((o) => o.value).join(",") ===
        "keep,new,existing,clear",
    "providers edit completion: tags/version/enabled and the keep/new/existing/clear modes prefill",
  );
  type2(q2("#provider-api-tags"), "a, b");
  type2(q2("#provider-anthropic-version"), "");
  const providerEditFieldsMark = calls.length;
  click2(q2("#provider-save"));
  await wait(300);
  const editBody = callBody(
    callsFor(providerEditFieldsMark, "PUT", "/api/providers/magpie")[0],
  );
  assert(
    editBody?.api_tags?.join(",") === "a,b" &&
      bodyHasKey(editBody, "anthropic_version") &&
      editBody?.anthropic_version === null &&
      editBody?.enabled === true &&
      !bodyHasKey(editBody, "credential") &&
      !bodyHasKey(editBody, "credential_ref") &&
      !bodyHasKey(editBody, "name"),
    "providers edit completion: blank anthropic_version clears with null, tags/enabled are sent and a blank key omits credential",
    JSON.stringify(editBody),
  );
  const afterEditIdx = cardIndex("#providers .registry-card", "magpie");
  assert(
    q2("#provider-tags-" + afterEditIdx)?.textContent === "api tags: a, b" &&
      q2("#provider-anthropic-version-" + afterEditIdx)?.textContent ===
        "anthropic version: not set",
    "providers edit completion: the reloaded card reflects the new tags and cleared version",
  );
}

// Credential mode "existing": loads GET /api/secrets, selects by id, sends credential_ref only.
const sharedSecretId = "sec_000000000000000000000001";
secretsList = [
  secretFixture(sharedSecretId, { kind: "provider-api-key", label: "shared" }),
];
{
  const magpieIdx = cardIndex("#providers .registry-card", "magpie");
  click2(q2("#provider-edit-" + magpieIdx));
  await wait(100);
  const existingSecretMark = calls.length;
  setSelect(q2("#provider-cred-mode"), "existing");
  await wait(260);
  assert(
    callsFor(existingSecretMark, "GET", "/api/secrets").length === 1 &&
      q2("#provider-secret") !== null &&
      q2("#provider-api-key") === null &&
      [...qa2("#provider-secret option")].some(
        (o) => o.value === sharedSecretId && o.textContent.includes("shared"),
      ),
    "providers credential existing: choosing it loads GET /api/secrets and offers the stored secret by id",
  );
  setSelect(q2("#provider-secret"), sharedSecretId);
  const providerRefMark = calls.length;
  click2(q2("#provider-save"));
  await wait(300);
  const refBody = callBody(
    callsFor(providerRefMark, "PUT", "/api/providers/magpie")[0],
  );
  assert(
    refBody?.credential_ref === sharedSecretId &&
      !bodyHasKey(refBody, "credential") &&
      !bodyHasKey(refBody, "api_key"),
    "providers credential existing: PUT sends credential_ref only (mutually exclusive with credential)",
    JSON.stringify(refBody),
  );
  const refIdx = cardIndex("#providers .registry-card", "magpie");
  assert(
    q2("#provider-credential-" + refIdx)?.textContent === "API key: set" &&
      !(q2("#providers-view")?.textContent ?? "").includes(sharedSecretId),
    "providers credential existing: the card shows only has_credential, never the secret id or value",
  );
}

// Clear: only offered when a credential is stored; PUT sends credential: null.
{
  const magpieIdx = cardIndex("#providers .registry-card", "magpie");
  click2(q2("#provider-edit-" + magpieIdx));
  await wait(100);
  setSelect(q2("#provider-cred-mode"), "clear");
  await wait(60);
  assert(
    q2("#provider-api-key") === null && q2("#provider-secret") === null,
    "providers credential clear: neither the key field nor the secret picker is shown",
  );
  const providerClearMark = calls.length;
  click2(q2("#provider-save"));
  await wait(300);
  const clearBody = callBody(
    callsFor(providerClearMark, "PUT", "/api/providers/magpie")[0],
  );
  assert(
    bodyHasKey(clearBody, "credential") &&
      clearBody?.credential === null &&
      !bodyHasKey(clearBody, "credential_ref") &&
      q2("#provider-credential-" + cardIndex("#providers .registry-card", "magpie"))
        ?.textContent === "API key: not set",
    "providers credential clear: PUT sends credential null and the reloaded card is not set",
    JSON.stringify(clearBody),
  );
  // Editing a provider with no stored credential omits the clear option.
  const claudeIdx = cardIndex("#providers .registry-card", "claude");
  click2(q2("#provider-edit-" + claudeIdx));
  await wait(100);
  assert(
    ![...qa2("#provider-cred-mode option")].some((o) => o.value === "clear"),
    "providers credential clear: the option is absent when has_credential is false",
  );
  click2(q2("#provider-cancel"));
  await wait(80);
}

// MCP shares the same credential-mode UI (existing secret and clear).
click2(q2("#providers-close"));
await wait(100);
mcpServersList = [mcpFixture("search", { has_credential: true })];
click2(q2("#mcp-toggle"));
await wait(260);
click2(q2("#mcp-edit-0"));
await wait(100);
setSelect(q2("#mcp-cred-mode"), "existing");
await wait(260);
assert(
  q2("#mcp-secret") !== null &&
    q2("#mcp-api-key") === null &&
    [...qa2("#mcp-secret option")].some((o) => o.value === sharedSecretId),
  "mcp credential existing: the shared picker loads the same stored secrets",
);
setSelect(q2("#mcp-secret"), sharedSecretId);
const mcpRefMark = calls.length;
click2(q2("#mcp-save"));
await wait(300);
const mcpRefBody = callBody(
  callsFor(mcpRefMark, "PUT", "/api/mcp-servers/search")[0],
);
assert(
  mcpRefBody?.credential_ref === sharedSecretId &&
    !bodyHasKey(mcpRefBody, "credential"),
  "mcp credential existing: PUT sends credential_ref only",
  JSON.stringify(mcpRefBody),
);
click2(q2("#mcp-edit-0"));
await wait(100);
setSelect(q2("#mcp-cred-mode"), "clear");
await wait(60);
const mcpClearMark = calls.length;
click2(q2("#mcp-save"));
await wait(300);
const mcpClearBody = callBody(
  callsFor(mcpClearMark, "PUT", "/api/mcp-servers/search")[0],
);
assert(
  bodyHasKey(mcpClearBody, "credential") &&
    mcpClearBody?.credential === null &&
    !bodyHasKey(mcpClearBody, "credential_ref"),
  "mcp credential clear: PUT sends credential null",
  JSON.stringify(mcpClearBody),
);
click2(q2("#mcp-close"));
await wait(100);

// --- F. Secrets view: metadata list, write-only create, delete, 409 reference refusal ------

await reset2([probeBase(), benchBase()]);
const secretsOpenMark = calls.length;
click2(q2("#secrets-toggle"));
await wait(260);
assert(
  q2("#secrets-view") !== null &&
    q2("#secrets-toggle")?.getAttribute("aria-pressed") === "true" &&
    callsFor(secretsOpenMark, "GET", "/api/secrets").length === 1 &&
    callsFor(secretsOpenMark, "GET", "/api/secrets")[0]?.init?.headers
      ?.Authorization === "Bearer devtoken" &&
    callsFor(secretsOpenMark, "GET", "/api/providers").length === 0,
  "secrets: the toggle opens #secrets-view with exactly one authenticated GET /api/secrets",
);
assert(
  q2("#secrets-count")?.textContent === "0" &&
    q2("#secrets-empty") !== null &&
    q2("#secrets-refresh") !== null &&
    q2("#secrets-close") !== null &&
    q2("#secret-kind") !== null &&
    q2("#secret-label") !== null &&
    q2("#secret-value")?.getAttribute("type") === "password" &&
    q2("#secret-save") !== null &&
    (q2("#secret-key-hint")?.textContent ?? "").includes("write-only"),
  "secrets empty: count 0, empty fact, Refresh/Close and the write-only create form",
);
const secretsRoot = q2("#secrets-view");
type2(q2("#secret-kind"), "git-token");
type2(q2("#secret-label"), "repo");
type2(q2("#secret-value"), "tok-super-secret");
const secretCreateMark = calls.length;
click2(q2("#secret-save"));
await wait(320);
const secretCreateCall = callsFor(secretCreateMark, "POST", "/api/secrets")[0];
const secretCreateBody = callBody(secretCreateCall);
assert(
  secretCreateCall !== undefined &&
    sameJson(secretCreateBody, {
      kind: "git-token",
      label: "repo",
      value: "tok-super-secret",
    }),
  "secrets create: POST body is exactly {kind,label,value} with the write-only value",
  JSON.stringify(secretCreateBody),
);
assert(
  q2("#secrets-view") === secretsRoot &&
    q2("#secret-value")?.value === "" &&
    q2("#secret-kind")?.value === "" &&
    q2("#secrets-count")?.textContent === "1" &&
    q2("#secrets-empty") === null &&
    q2("#secret-0") !== null &&
    q2("#secret-kind-0")?.textContent === "kind: git-token" &&
    q2("#secret-label-0")?.textContent === "label: repo" &&
    (q2("#secret-fingerprint-0")?.textContent ?? "").startsWith("fingerprint: ") &&
    (q2("#secret-fingerprint-0")?.textContent ?? "").length > 40 &&
    (q2("#secret-times-0")?.textContent ?? "").includes("created ") &&
    noticeText().startsWith('secret "sec_') &&
    noticeText().endsWith('" created') &&
    noticeIsOk() &&
    !(q2(".app")?.textContent ?? "").includes("tok-super-secret"),
  "secrets create: the same view updates keyed by id, clears the value field and never renders the value",
  noticeText(),
);
const createdSecretId = q2("#secret-0")?.getAttribute("data-name") ?? "";
// Referenced secret: DELETE -> 409; the console sentence is shown and the card stays.
providersList = [
  providerFixture("uses-secret", {
    has_credential: true,
    credential_ref: createdSecretId,
  }),
];
const secretRefDeleteMark = calls.length;
click2(q2("#secret-delete-0"));
await wait(320);
const secretRefDeleteCall = callsFor(
  secretRefDeleteMark,
  "DELETE",
  "/api/secrets/" + createdSecretId,
)[0];
assert(
  secretRefDeleteCall !== undefined &&
    noticeText().includes("is still referenced by provider") &&
    noticeText().includes("HTTP 409") &&
    !noticeIsOk() &&
    q2("#secret-0") !== null &&
    q2("#secrets-count")?.textContent === "1",
  "secrets delete referenced: the 409 sentence names the reference and the card stays",
  noticeText(),
);
// Unreferenced: DELETE -> 204, in-place removal and reloaded empty state.
providersList = [];
const secretDeleteMark = calls.length;
click2(q2("#secret-delete-0"));
await wait(320);
assert(
  callsFor(secretDeleteMark, "DELETE", "/api/secrets/" + createdSecretId).length ===
    1 &&
    q2("#secrets-view") === secretsRoot &&
    q2("#secret-0") === null &&
    q2("#secrets-count")?.textContent === "0" &&
    q2("#secrets-empty") !== null &&
    noticeText() === 'secret "' + createdSecretId + '" deleted' &&
    noticeIsOk(),
  "secrets delete: DELETE removes the card in the same view, shows the empty state and an ok notice",
  noticeText(),
);
// Load error line and Refresh recovery.
secretsStatus = 500;
click2(q2("#secrets-refresh"));
await wait(240);
assert(
  q2("#secrets-error")?.textContent ===
    "could not load secrets (HTTP 500): secrets unavailable" &&
    q2("#secrets") === null,
  "secrets load error: a 500 shows the console sentence instead of a stale list",
  q2("#secrets-error")?.textContent,
);
secretsStatus = 200;
click2(q2("#secrets-refresh"));
await wait(240);
assert(
  q2("#secrets-error") === null &&
    q2("#secrets-empty") !== null &&
    q2("#secrets-view") === secretsRoot,
  "secrets load error: Refresh recovers in the same view after the failure",
);
click2(q2("#secrets-close"));
await wait(80);

// --- G. Session provider override in the detail pane ---------------------------------------

await reset2([probeBase(), benchBase()]);
providersList = [
  providerFixture("magpie", { is_default: true }),
  providerFixture("claude"),
];
sessionProviderOverrides.probe = "claude";
const sessionProviderMark = calls.length;
click2(row2("probe"));
await wait(320);
assert(
  callsFor(sessionProviderMark, "GET", "/api/sessions/probe/provider").length === 1 &&
    callsFor(sessionProviderMark, "GET", "/api/providers").length === 1 &&
    q2("#session-provider-control") !== null &&
    q2("#session-provider-current")?.textContent === "Provider: claude" &&
    q2("#session-provider")?.value === "claude" &&
    [...qa2("#session-provider option")].map((o) => o.value).join(",") ===
      ",magpie,claude" &&
    q2("#session-provider-save") !== null &&
    q2("#session-provider-clear") !== null,
  "session provider: selecting a session reads GET /provider and GET /providers and shows the current override",
  JSON.stringify({
    providerGets: callsFor(sessionProviderMark, "GET", "/api/sessions/probe/provider").length,
    providerListGets: callsFor(sessionProviderMark, "GET", "/api/providers").length,
    current: q2("#session-provider-current")?.textContent,
    value: q2("#session-provider")?.value,
    options: [...qa2("#session-provider option")].map((o) => o.value).join(","),
    hasControl: q2("#session-provider-control") !== null,
  }),
);
const sessionProviderControl = q2("#session-provider-control");
setSelect(q2("#session-provider"), "magpie");
const sessionProviderSaveMark = calls.length;
click2(q2("#session-provider-save"));
await wait(260);
const sessionProviderSaveCall = callsFor(
  sessionProviderSaveMark,
  "PUT",
  "/api/sessions/probe/provider",
)[0];
assert(
  sameJson(callBody(sessionProviderSaveCall), { provider: "magpie" }) &&
    sessionProviderSaveCall?.init?.headers?.Authorization === "Bearer devtoken" &&
    q2("#session-provider-control") === sessionProviderControl &&
    q2("#session-provider-current")?.textContent === "Provider: magpie" &&
    q2("#session-provider")?.value === "magpie" &&
    noticeText() === 'session provider set to "magpie"' &&
    noticeIsOk(),
  "session provider save: PUT {provider: name} updates the same control in place with an ok notice",
  JSON.stringify({
    body: callBody(sessionProviderSaveCall),
    sameControl: q2("#session-provider-control") === sessionProviderControl,
    current: q2("#session-provider-current")?.textContent,
    value: q2("#session-provider")?.value,
    notice: noticeText(),
  }),
);
const sessionProviderClearMark = calls.length;
click2(q2("#session-provider-clear"));
await wait(260);
const sessionProviderClearCall = callsFor(
  sessionProviderClearMark,
  "PUT",
  "/api/sessions/probe/provider",
)[0];
assert(
  sameJson(callBody(sessionProviderClearCall), { provider: null }) &&
    q2("#session-provider-control") === sessionProviderControl &&
    q2("#session-provider-current")?.textContent === "Provider: default" &&
    q2("#session-provider")?.value === "" &&
    noticeText() === "session provider cleared (uses the default provider)" &&
    noticeIsOk(),
  "session provider clear: PUT {provider: null} updates the same control to the default",
  JSON.stringify({
    body: callBody(sessionProviderClearCall),
    sameControl: q2("#session-provider-control") === sessionProviderControl,
    current: q2("#session-provider-current")?.textContent,
    value: q2("#session-provider")?.value,
    notice: noticeText(),
  }),
);
// Provider names are cached across selections; each selection still reads its own override.
const providerGetsBeforeBench = calls
  .slice(sessionProviderMark)
  .filter((call) => call.method === "GET" && call.url === "/api/providers").length;
const sessionProviderBenchMark = calls.length;
click2(row2("bench"));
await wait(320);
assert(
  callsFor(sessionProviderBenchMark, "GET", "/api/sessions/bench/provider").length ===
    1 &&
    calls
      .slice(sessionProviderMark)
      .filter((call) => call.method === "GET" && call.url === "/api/providers").length ===
      providerGetsBeforeBench &&
    q2("#session-provider-current")?.textContent === "Provider: default" &&
    q2("#session-provider")?.value === "",
  "session provider: the provider names are cached across selections while each selection reads its override",
);
// Action refusal: the console sentence is shown and the old override stays.
setSelect(q2("#session-provider"), "magpie");
sessionProviderPutStatus = 500;
sessionProviderPutError = { error: "override store busy" };
const sessionProviderErrMark = calls.length;
click2(q2("#session-provider-save"));
await wait(260);
assert(
  callsFor(sessionProviderErrMark, "PUT", "/api/sessions/bench/provider").length === 1 &&
    noticeText() ===
      "could not set the session provider (HTTP 500): override store busy" &&
    !noticeIsOk() &&
    q2("#session-provider-current")?.textContent === "Provider: default",
  "session provider error: a refusal shows the console sentence and keeps the current override",
  noticeText(),
);
sessionProviderPutStatus = 0;
sessionProviderPutError = { error: "session provider refused" };
// Loading state: a deferred GET disables the control and says it is loading.
await reset2([probeBase()]);
deferNextSessionProviderGet = true;
click2(row2("probe"));
await wait(100);
assert(
  q2("#session-provider-loading") !== null &&
    q2("#session-provider")?.disabled === true &&
    q2("#session-provider-save")?.disabled === true &&
    q2("#session-provider-clear")?.disabled === true &&
    typeof releaseSessionProviderGet === "function",
  "session provider loading: the control disables and shows the loading line until the override read lands",
);
releaseSessionProviderGet();
await wait(260);
assert(
  q2("#session-provider-loading") === null &&
    q2("#session-provider")?.disabled === false &&
    q2("#session-provider-current")?.textContent === "Provider: default",
  "session provider loading: the override read fills the control in place",
  JSON.stringify({
    loading: q2("#session-provider-loading")?.textContent,
    disabled: q2("#session-provider")?.disabled,
    current: q2("#session-provider-current")?.textContent,
  }),
);

// Disabled providers are not offered as session overrides; deleting the provider serving
// an override re-reads the selected session and shows the default / no-provider state.
await reset2([probeBase()]);
providersList = [
  providerFixture("magpie", { is_default: true }),
  providerFixture("claude", { enabled: false }),
];
sessionProviderOverrides.probe = "magpie";
click2(row2("probe"));
await wait(320);
assert(
  [...qa2("#session-provider option")].map((o) => o.value).join(",") === ",magpie" &&
    q2("#session-provider-current")?.textContent === "Provider: magpie" &&
    q2("#session-provider-none") === null,
  "session provider: disabled providers are not offered as override choices",
  JSON.stringify({
    options: [...qa2("#session-provider option")].map((o) => o.value).join(","),
    current: q2("#session-provider-current")?.textContent,
  }),
);
click2(q2("#providers-toggle"));
await wait(260);
const providerDeleteIndex = cardIndex("#providers .registry-card", "magpie");
click2(q2("#provider-delete-" + providerDeleteIndex));
await wait(300);
click2(row2("probe"));
await wait(320);
assert(
  q2("#session-provider-current")?.textContent === "Provider: default" &&
    [...qa2("#session-provider option")].map((o) => o.value).join(",") === "" &&
    q2("#session-provider-none") !== null,
  "session provider: deleting the provider clears the shown override and shows the no-provider hint",
  JSON.stringify({
    current: q2("#session-provider-current")?.textContent,
    options: [...qa2("#session-provider option")].map((o) => o.value).join(","),
    none: q2("#session-provider-none")?.textContent,
  }),
);

// A failed override read leaves a retry control instead of a dead control.
await reset2([probeBase()]);
sessionProviderStatus = 500;
click2(row2("probe"));
await wait(320);
assert(
  q2("#session-provider-error") !== null &&
    q2("#session-provider-retry") !== null &&
    q2("#session-provider")?.disabled === true,
  "session provider error: a failed read offers Retry instead of dead controls",
);
sessionProviderStatus = 200;
click2(q2("#session-provider-retry"));
await wait(320);
assert(
  q2("#session-provider-error") === null &&
    q2("#session-provider")?.disabled === false &&
    q2("#session-provider-current")?.textContent === "Provider: default",
  "session provider retry: a successful Retry fills the control in place",
  JSON.stringify({
    error: q2("#session-provider-error")?.textContent,
    disabled: q2("#session-provider")?.disabled,
    current: q2("#session-provider-current")?.textContent,
  }),
);

// MCP artifact metadata is editable from the UI (not API-only): create sends it, edit
// prefills it, and a blank edit sends artifact: null to clear it.
await reset2([probeBase()]);
click2(q2("#mcp-toggle"));
await wait(280);
click2(q2("#mcp-add"));
await wait(100);
type2(q2("#mcp-name"), "artifact-srv");
type2(q2("#mcp-url"), "https://artifact.example/mcp");
type2(
  q2("#mcp-artifact"),
  JSON.stringify({
    name: "hello_tool",
    version: "1.0.0",
    description: "artifact through the UI",
    runtime: "moonrun-v1",
    sourceSha256: "a".repeat(64),
    wasmSha256: "b".repeat(64),
  }),
);
const mcpArtifactMark = calls.length;
click2(q2("#mcp-save"));
await wait(300);
const mcpArtifactBody = callBody(
  callsFor(mcpArtifactMark, "POST", "/api/mcp-servers")[0],
);
assert(
  mcpArtifactBody?.artifact?.name === "hello_tool" &&
    mcpArtifactBody?.artifact?.version === "1.0.0" &&
    q2("#mcp-form") === null,
  "mcp artifact: POST carries the artifact JSON object",
  JSON.stringify(mcpArtifactBody),
);
const mcpArtifactIndex = cardIndex("#mcp-servers .registry-card", "artifact-srv");
click2(q2("#mcp-edit-" + mcpArtifactIndex));
await wait(120);
assert(
  (q2("#mcp-artifact")?.value ?? "").includes('"hello_tool"') &&
    q2("#mcp-artifact-hint") !== null,
  "mcp artifact edit: the form prefills the stored artifact JSON",
  q2("#mcp-artifact")?.value,
);
type2(q2("#mcp-artifact"), "");
const mcpArtifactClearMark = calls.length;
click2(q2("#mcp-save"));
await wait(300);
const mcpArtifactClearBody = callBody(
  callsFor(mcpArtifactClearMark, "PUT", "/api/mcp-servers/artifact-srv")[0],
);
assert(
  mcpArtifactClearBody?.artifact === null &&
    Object.prototype.hasOwnProperty.call(mcpArtifactClearBody ?? {}, "artifact"),
  "mcp artifact edit: a blank artifact box sends artifact: null to clear it",
  JSON.stringify(mcpArtifactClearBody),
);

// MCP discovery: a failed probe keeps the stored tools and shows the console sentence; a
// successful Discover tools updates the card in place (no list reload) and announces the count.
await reset2([probeBase()]);
mcpServersList = [mcpFixture("discover-srv", { has_credential: true })];
click2(q2("#mcp-toggle"));
await wait(300);
mcpDiscoverStatus = 502;
mcpDiscoverError = { error: "tools/list refused" };
const discoverIndex = cardIndex("#mcp-servers .registry-card", "discover-srv");
assert(
  q2("#mcp-discover-" + discoverIndex)?.textContent === "Discover tools" &&
    q2("#mcp-tools-count-" + discoverIndex)?.textContent === "no tools",
  "mcp discover: the card has a Discover tools button and no tools yet",
  q2("#mcp-discover-" + discoverIndex)?.textContent,
);
const discoverFailMark = calls.length;
click2(q2("#mcp-discover-" + discoverIndex));
await wait(320);
assert(
  callsFor(discoverFailMark, "POST", "/api/mcp-servers/discover-srv/discover").length === 1 &&
    noticeText().includes("tools/list refused") &&
    q2("#mcp-tools-count-" + discoverIndex)?.textContent === "no tools",
  "mcp discover: a refused probe shows the console sentence and keeps the old tools",
  noticeText(),
);
mcpDiscoverStatus = 0;
const discoverOkMark = calls.length;
click2(q2("#mcp-discover-" + discoverIndex));
await wait(320);
assert(
  callsFor(discoverOkMark, "POST", "/api/mcp-servers/discover-srv/discover").length === 1 &&
    noticeText().includes("discovered 2 tool(s)") &&
    q2("#mcp-tools-count-" + discoverIndex)?.textContent === "2 tools" &&
    q2("#mcp-tools-count-" + discoverIndex)?.getAttribute("title") === "echo, search",
  "mcp discover: success updates the card tools in place and announces the count",
  noticeText() + " | " + q2("#mcp-tools-count-" + discoverIndex)?.textContent,
);
assert(
  callsFor(discoverOkMark, "GET", "/api/mcp-servers").length === 0,
  "mcp discover: success updates in place without reloading the MCP list",
);

// Missing secret value files are visible in the UI: a DB-only restore leaves has_credential
// true and a metadata row, but the cards must say the value file is missing instead of "set".
await reset2([probeBase()]);
providersList = [
  providerFixture("missing-key", {
    has_credential: true,
    credential_health: "missing",
  }),
];
mcpServersList = [
  mcpFixture("missing-mcp", {
    has_credential: true,
    credential_health: "missing",
  }),
];
secretsList = [
  {
    id: "sec_" + "ab".repeat(12),
    kind: "generic",
    label: "lost value",
    fingerprint: "f".repeat(64),
    available: false,
    problem: "missing",
    created_at: 1797812000,
    updated_at: 1797812000,
  },
];
click2(q2("#providers-toggle"));
await wait(300);
assert(
  q2("#provider-credential-0")?.textContent === "API key: set (value file missing)",
  "secret health: the provider card warns when the value file is missing",
  q2("#provider-credential-0")?.textContent,
);
click2(q2("#mcp-toggle"));
await wait(300);
assert(
  q2("#mcp-credential-0")?.textContent === "credential: set (value file missing)",
  "secret health: the MCP card warns when the value file is missing",
  q2("#mcp-credential-0")?.textContent,
);
click2(q2("#secrets-toggle"));
await wait(300);
assert(
  q2("#secret-store-0")?.textContent === "value file: missing",
  "secret health: the Secrets card says the value file is missing",
  q2("#secret-store-0")?.textContent,
);

// New session: the optional Provider select offers only enabled providers, defaults to
// "Use default provider", and sends `provider` when one is chosen.
await reset2([probeBase()]);
providersList = [
  providerFixture("magpie", { is_default: true }),
  providerFixture("claude", { enabled: false }),
];
click2(q2("#new-session"));
await wait(320);
assert(
  q2("#new-provider") !== null &&
    [...qa2("#new-provider option")].map((o) => o.value).join(",") ===
      ",magpie" &&
    q2("#new-provider")?.value === "" &&
    q2("#new-provider-loading") === null &&
    q2("#new-provider-empty") === null,
  "new session provider: only enabled providers are offered and the default is selected",
  JSON.stringify({
    options: [...qa2("#new-provider option")].map((o) => o.value).join(","),
    value: q2("#new-provider")?.value,
  }),
);
type2(q2("#new-task"), "provider picked");
setSelect(q2("#new-provider"), "magpie");
const newProviderCreateMark = calls.length;
click2(q2("#create-session"));
await wait(420);
const newProviderBody = callBody(
  callsFor(newProviderCreateMark, "POST", "/api/sessions")[0],
);
assert(
  newProviderBody?.task === "provider picked" &&
    newProviderBody?.provider === "magpie" &&
    q2("#new-form") === null,
  "new session provider: Create sends the chosen provider with the task",
  JSON.stringify(newProviderBody),
);
// With no enabled providers, the form says so and still sends no provider key.
await reset2([probeBase()]);
click2(q2("#new-session"));
await wait(320);
assert(
  q2("#new-provider-empty") !== null &&
    [...qa2("#new-provider option")].map((o) => o.value).join(",") === "",
  "new session provider: no enabled providers shows the empty hint and only Use default",
  q2("#new-provider-empty")?.textContent,
);

// --- H. Retention view: report, two-step prune, result/errors, disabled state --------------

await reset2([probeBase(), benchBase()]);
const retentionOpenMark = calls.length;
click2(q2("#retention-toggle"));
await wait(280);
assert(
  q2("#retention-view") !== null &&
    q2("#retention-toggle")?.getAttribute("aria-pressed") === "true" &&
    callsFor(retentionOpenMark, "GET", "/api/retention").length === 1 &&
    callsFor(retentionOpenMark, "GET", "/api/retention")[0]?.init?.headers
      ?.Authorization === "Bearer devtoken",
  "retention: the toggle opens #retention-view with one authenticated GET /api/retention",
);
assert(
  q2("#retention-count")?.textContent === "2" &&
    q2("#retention-days")?.textContent === "days: 14" &&
    q2("#retention-enabled")?.textContent === "enabled: yes" &&
    (q2("#retention-cutoff")?.textContent ?? "").startsWith("cutoff: 20") &&
    q2("#retention-root")?.textContent === "root: /state/ephemeral" &&
    qa2("#retention-candidates .registry-card").length === 2 &&
    q2("#retention-session-0")?.textContent === "session: probe" &&
    q2("#retention-path-0")?.textContent === "ephemeral/probe/work" &&
    q2("#retention-age-0")?.textContent === "age: 15 days" &&
    q2("#retention-bytes-0")?.textContent === "bytes: 2.0 KB" &&
    (q2("#retention-modified-0")?.textContent ?? "").startsWith("modified: 20") &&
    q2("#retention-prune")?.disabled === false &&
    q2("#retention-prune")?.textContent === "Prune expired data",
  "retention report: summary facts and the for_each candidates render with a usable Prune button",
);
const retentionRoot = q2("#retention-view");
// First click only arms the confirmation; it sends no POST.
const retentionPruneMark = calls.length;
click2(q2("#retention-prune"));
await wait(100);
assert(
  callsFor(retentionPruneMark, "POST", "/api/retention/prune").length === 0 &&
    q2("#retention-prune")?.textContent === "Confirm prune…" &&
    q2("#retention-prune")?.disabled === false,
  "retention prune: the first click only asks Confirm prune… and sends nothing",
);
deferNextRetentionPrune = true;
click2(q2("#retention-prune"));
await wait(100);
assert(
  callsFor(retentionPruneMark, "POST", "/api/retention/prune").length === 1 &&
    q2("#retention-prune")?.textContent === "Pruning…" &&
    q2("#retention-prune")?.disabled === true &&
    typeof releaseRetentionPrune === "function",
  "retention prune: the second click POSTs once, disables the button and reads Pruning…",
);
releaseRetentionPrune();
await wait(340);
assert(
  q2("#retention-view") === retentionRoot &&
    q2("#retention-result") !== null &&
    q2("#retention-result-summary")?.textContent ===
      "removed 2 item(s), freed 2.5 KB" &&
    q2("#retention-removed")?.textContent ===
      "removed: ephemeral/probe/work, ephemeral/bench/work" &&
    q2("#retention-errors")?.textContent === "errors: none" &&
    q2("#retention-count")?.textContent === "0" &&
    q2("#retention-empty") !== null &&
    q2("#retention-candidates") === null &&
    noticeText() === "retention prune removed 2 item(s), freed 2.5 KB" &&
    noticeIsOk(),
  "retention prune result: the same view shows removed names/bytes, reloads the report and empties the list",
  noticeText(),
);
// Loading state with a deferred GET.
await reset2([probeBase(), benchBase()]);
deferNextRetentionGet = true;
click2(q2("#retention-toggle"));
await wait(100);
assert(
  q2("#retention-loading") !== null &&
    q2("#retention-prune")?.disabled === true &&
    typeof releaseRetentionGet === "function",
  "retention loading: a deferred report shows the loading line and disables Prune",
);
releaseRetentionGet();
await wait(260);
assert(
  q2("#retention-loading") === null &&
    q2("#retention-prune")?.disabled === false &&
    q2("#retention-count")?.textContent === "2",
  "retention loading: the deferred report fills the same view",
);
click2(q2("#retention-close"));
await wait(80);
// Disabled retention: Prune is disabled and sends nothing.
await reset2([probeBase(), benchBase()]);
retentionReport = retentionFixtureReport({
  enabled: false,
  days: 0,
  candidates: [],
});
click2(q2("#retention-toggle"));
await wait(260);
const retentionDisabledMark = calls.length;
click2(q2("#retention-prune"));
await wait(100);
assert(
  q2("#retention-enabled")?.textContent === "enabled: no (retention is off)" &&
    q2("#retention-days")?.textContent === "days: 0" &&
    q2("#retention-empty") !== null &&
    q2("#retention-prune")?.disabled === true &&
    (q2("#retention-prune")?.getAttribute("title") ?? "").includes(
      "Retention is disabled",
    ) &&
    callsFor(retentionDisabledMark, "POST", "/api/retention/prune").length === 0,
  "retention disabled: enabled=false shows the off fact, disables Prune and the click sends nothing",
);
click2(q2("#retention-close"));
await wait(80);
// Prune result with per-entry errors: error notice, result/errors facts, report not emptied.
await reset2([probeBase(), benchBase()]);
click2(q2("#retention-toggle"));
await wait(260);
retentionNextPruneResult = {
  bytes_freed: 0,
  cutoff: 1797810000,
  days: 14,
  errors: ["could not remove ephemeral/probe/work: permission denied"],
  removed: [],
};
click2(q2("#retention-prune"));
await wait(80);
click2(q2("#retention-prune"));
await wait(320);
assert(
  q2("#retention-result-summary")?.textContent === "removed 0 item(s), freed 0 B" &&
    q2("#retention-removed")?.textContent === "removed: none" &&
    (q2("#retention-errors")?.textContent ?? "").includes(
      "permission denied",
    ) &&
    q2("#retention-candidates") !== null &&
    q2("#retention-count")?.textContent === "2" &&
    noticeText().startsWith("retention prune finished with errors:") &&
    !noticeIsOk(),
  "retention prune errors: the result names the errors, announces an error and keeps the unremoved report",
  noticeText(),
);
// Load error line and recovery.
retentionGetStatus = 500;
click2(q2("#retention-refresh"));
await wait(240);
assert(
  q2("#retention-error")?.textContent ===
    "could not load retention (HTTP 500): retention unavailable" &&
    q2("#retention-candidates") !== null,
  "retention load error: a failed Refresh shows the console sentence and keeps the last report",
  q2("#retention-error")?.textContent,
);
retentionGetStatus = 200;
click2(q2("#retention-refresh"));
await wait(240);
assert(
  q2("#retention-error") === null && q2("#retention-count")?.textContent === "2",
  "retention load error: Refresh recovers the report in place",
);
click2(q2("#retention-close"));
await wait(80);

await new Promise((resolve) => bridgeServer.close(resolve));



out("");
if (failures === 0) {
  out("PASS — all wire assertions held");
  process.exit(0);
} else {
  out("FAIL — " + failures + " assertion(s) failed");
  process.exit(1);
}
