// Wire test for the Limes console UI (luna.mbt compiled to one ES module).
//
// jsdom has no real network stack, so `fetch` is stubbed with the exact JSON shapes
// `crates/console/src/api.rs` returns. The test then drives the page the way a person does:
// paste a token, connect, pick a session, type a message, ask for a stop, and finally
// find out what a 401 does. Run it after the UI is built:
//
//   just ui
//   node ui/test/wire.test.mjs        # from the repository root
//
// `just ui` is the one build the page and the console image use: it writes
// `build/ui/app.js` + `build/ui/index.html`, and this test reads that directory. There is no
// second staging copy to keep in sync. A checkout that already has `ui/dist` (the older
// manual workflow) still works: `dist/` is tried first, then `build/ui`.
//
// If `jsdom` is not installed next to this repository, a copy in /tmp/domtest is used.

import { createRequire } from "node:module";
import { pathToFileURL } from "node:url";
import fs from "node:fs";
import path from "node:path";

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
  const candidates = [
    null, // normal resolution from this directory / its parents
    "/tmp/domtest/node_modules",
    path.join(uiDir, "node_modules"),
    path.join(here, "node_modules"),
  ];
  for (const dir of candidates) {
    try {
      const resolved = dir
        ? require.resolve("jsdom", { paths: [dir] })
        : require.resolve("jsdom");
      return require(resolved);
    } catch {
      // try the next candidate
    }
  }
  throw new Error(
    "jsdom is not installed. Try `npm install --prefix /tmp/domtest jsdom` " +
      "or `npm install --prefix ui jsdom`.",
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

const calls = [];
let unauthorized = false;

function respond(status, body) {
  return {
    ok: status >= 200 && status < 300,
    status,
    async text() {
      return typeof body === "string" ? body : JSON.stringify(body);
    },
  };
}

globalThis.fetch = async (url, init = {}) => {
  const method = init.method || "GET";
  calls.push({ url, method, init });
  if (unauthorized) {
    return respond(401, { error: "missing or invalid bearer token" });
  }
  const u = String(url);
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
    if (toolsStatus === 200) {
      return respond(200, { tools: toolsList });
    }
    return respond(toolsStatus, toolsError);
  }
  return respond(404, { error: "no such endpoint" });
};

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
// The class is only worth anything if the stylesheet separates the two colours.
{
  const css = fs.readFileSync(htmlPath, "utf8");
  const notice = css.match(/\.notice\s*\{[^}]*color\s*:\s*([^;]+);/)?.[1]?.trim();
  const ok = css.match(/\.notice\.ok\s*\{[^}]*color\s*:\s*([^;]+);/)?.[1]?.trim();
  assert(
    notice !== undefined && ok !== undefined && notice !== ok,
    "styles: .notice.ok is a different colour from the error .notice",
    "notice=" + notice + " ok=" + ok,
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

// POST /api/sessions -> 401
unauthorized = true;
click($("#new-session"));
await wait();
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
const reset2 = async (list, overrides = {}) => {
  sessionList = list;
  detailOverrides = overrides;
  retainAfterDelete.clear();
  missingSessions.clear();
  failPolls = false;
  deferListAfterDelete = false;
  deferNextListGet = false;
  releaseListGet = null;
  deferNextDetail = false;
  releaseDetail = null;
  click2(q2("#disconnect"));
  await wait();
  await connect2();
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
  const css = fs.readFileSync(htmlPath, "utf8");
  assert(/\.status-stopped\s*\{/.test(css), "styles: .status-stopped badge rule exists");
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

out("");
if (failures === 0) {
  out("PASS — all wire assertions held");
  process.exit(0);
} else {
  out("FAIL — " + failures + " assertion(s) failed");
  process.exit(1);
}
