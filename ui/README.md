# Limes console UI

The browser front end of the console control plane: a session list (with start and stop
session), a live timeline, a message box and a stop-command button, a read-only Tool artifacts
panel, and the operator **Proposals** view for model-proposed tools (ADR 0033 Phase 1, v0.19.1),
compiled from MoonBit with
[luna.mbt](https://github.com/mizchi/luna) to **one self-contained ES module**. No Node, no
bundler, no npm in production; the console service serves two static files:

```
build/ui/index.html   the page shell (public: a browser cannot send a header before it loads), 23,201 B
build/ui/app.js       one ES module, no imports, 1,109,975 B release (~1.11 MB)
```

Styles are static page CSS plus the v0.19.2 **Luna CSS Style API** pilot for the Proposals
view; see [CSS architecture](#css-architecture-v0192).

The page talks to the JSON API in [`console/`](../console/README.md):

| request | used for |
|---|---|
| `GET /api/sessions` | the session list on the left |
| `GET /api/sessions/{id}` | liveness, backend/capabilities, counters and the model's summary above the timeline |
| `GET /api/sessions/{id}/events?since=N` | the timeline on the right; `N` is the last `seq` already shown, polled every 1.5 s |
| `POST /api/sessions` `{"task":"…"}` or `{"task":"…","model":"…"}` | the **New session** form; the optional `model` key is sent only when non-empty (blank leaves the deployment default) |
| `DELETE /api/sessions/{id}` | the **Stop session** button (stop/remove a console-started session) |
| `POST /api/sessions/{id}/messages` `{"text":"…"}` | the Send button (one line into `human/inbox.jsonl`, read by the agent on its next turn) |
| `POST /api/sessions/{id}/stop` | the **Stop command** button (soft stop of the running command) |
| `GET /api/tools` | the read-only **Tool artifacts** view toggled from the sidebar: the console's registered tool artifact metadata (name, version, runtime, schemas, digests, visibility, MCP server, allowed sessions) |
| `GET /api/tool-proposals` | the **Proposals** view: model-proposed DB tools, newest first (`{"tools":[view...]}`), fetched lazily on open/refresh |
| `POST /api/tool-proposals/{id}/grant` `{"scope":"session"\|"shared"}` | **Grant capabilities** on a pending proposal (the view sends the selected scope explicitly) |
| `POST /api/tool-proposals/{id}/reject` `{"reason":"…"}` or `{}` | **Reject** a pending proposal (a non-blank reason is trimmed and sent; otherwise `{}`) |
| `POST /api/tool-proposals/{id}/revoke` `{}` | **Revoke** an active tool |

Every request carries `Authorization: Bearer <token>`. A `401` clears the token and returns
to the token form with *"invalid or expired token"* instead of retrying or white-screening.

Actions the selected session cannot take are disabled before any request is sent: Send needs
`capabilities.send_message`, Stop command needs `capabilities.stop_command` (and a running
session), and Stop session needs `capabilities.stop_session`; everything is disabled until the
session detail has loaded. When an older console omits `capabilities`, all three are treated as
enabled as before. A small hint beside the composer/detail and the button title say why an
action is unavailable (for example a Kubernetes session without a shared human channel, soft
stop on a Pod, a session not started by this console, or a session that is not running). The
page never decides policy: it only presents what the API says is possible.

Starting and stopping a session are the two actions that can be refused by policy, and each
refusal is shown in the console's own words rather than as a generic HTTP error: a `501` means
the deployment is read-only (`LIMES_LAUNCHER=none`; the New form stays open so the task can be
edited and retried elsewhere), while `400`/`403`/`409`/`404` show the server's `{"error":…}`
sentence. Stop session asks first: the button turns into *"Confirm stop session?"* and only a
second click within 3 s sends the request (a repaint, not `window.confirm`).

## Live UI behaviour

- **Refresh without reload.** The sidebar refreshes every 5 s (new sessions, status, turns,
  spend), the open session's facts every 3 s while it is running, and its timeline every
  1.5 s by `?since=` sequence. A refresh that changes nothing does not repaint; the timeline
  keeps the person's scroll position while they read older turns, and only follows the end
  when they were already at it. A failed background poll (non-401) raises a non-blocking
  "console unreachable — retrying" banner while keeping the current data and the action notice
  on screen; the next successful poll clears it. If the selected session disappears (404 from
  its detail/events or missing from a successful list refresh), the selection, detail and
  polling are cleared and a notice explains why.
- **Keyboard.** Enter connects from the token field; Enter or Space selects a session row; the
  New-session form focuses its task box and Ctrl/Command+Enter starts it. Focus and scroll
  survive background repaints; the sidebar and detail pane each keep their own position.
- **What the detail shows.** The task is the title, the session id the reference below it,
  then status/turns/spend, the recorded model endpoint for a console launch, the model's
  summary, delegated subtasks, and the bounded failure diagnostics (Pod phase, container
  states, recent events) when a launch failed. Nothing is retried or restarted from the page.
- **Selection and actions.** A notice appears above the detail (or inside the New form while
  it is open); success and refusal notices have different colours and `aria-live` announces
  them. A successful send says *"queued for the agent's next turn"* (with *"(session is not
  running)"* when the session is not running). Stop session still needs the two-step
  confirmation; on `200` the page refreshes the list and selected detail silently instead of
  removing the row locally, so a session the API still lists stays selected with its derived
  status (for example the `stopped` badge). Only when the refreshed list no longer contains it
  are the selection and polling cleared. The detail also knows the `backend` and
  `capabilities` the API sent, which is what gates the three actions.
- **Tool artifacts.** The sidebar's **Tools** button (after the session list, before the token
  link) swaps the right pane, keeping the session list and the connection/notice lines, for a
  read-only view of `GET /api/tools`: one card per registered artifact in registry order, with
  name, `v`-prefixed version, a `shared`/`session` visibility badge, the description when
  present, the owning MCP server, shortened wasm/source digests (the full SHA-256 in each
  span's title), requested permissions and the input schema as compact JSON in a collapsible
  `<details>`. `allowedSessions: null` reads as *every session*, `[]` as *none*, and a list as
  the joined session ids. Every field is rendered as a text node, never as HTML, and the API
  carries no URLs or credentials. The fetch is lazy on first open and a loaded view does not
  refetch when reopened; **Refresh** always asks again. An empty registry says so, a `404` is
  shown as an older console that does not expose tool artifacts (and resets the button label
  to `Tools`), any other failure shows the console's error sentence, and a `401` follows the
  same token-form rule as every other request. Selecting a session closes the view; the
  previous selection and any cached artifact list stay.

- **Proposals (ADR 0033 Phase 1, v0.19.1).** The sidebar's **Proposals** button
  (`#proposals-toggle`, after **Tools**/**Projects**) opens `#proposals-view`, titled
  **Tool proposals** — a separate view from the read-only Tools artifacts panel. Opening it
  closes Tools/Files/Projects (and opening any of those closes it; selecting a session closes
  it). It is lazy: nothing is fetched until the operator opens it, and there is no proposals
  polling or action on open. The header shows the count (`#proposals-count`), **Refresh**
  (`#proposals-refresh`) and **Close** (`#proposals-close`); states are `#proposals-loading`,
  `#proposals-empty` ("No tool proposals yet. A model in a builder session can propose one
  with limes_control/tool.propose."), `#proposals-error`, and the list `#proposals`. Each card
  is `#proposal-<i>` with `data-id`/`data-name`/`data-status` and shows name/version, status
  badge (`#proposal-status-<i>`), description, proposing session
  (`#proposal-session-<i>`; "no proposing session" when `session_id` is null), requested
  capabilities (`#proposal-permissions-<i>`: compact JSON, or "none (pure compute)" when
  effectively empty under the full manifest grammar; unknown keys are capability-bearing),
  validation presence (`#proposal-validation-<i>`: "validation recorded" / "no validation
  record"), created/activated/revoked times (`#proposal-times-<i>`, only what the API sent; no
  invented rejection time), and for active tools `#proposal-served-<i>` ("Served" or "Not
  served: set LIMES_TOOLHOST_URL and run the toolhost's --tools-dir (see docs)").
  **Pending** cards offer a scope select (`#proposal-scope-<i>`: `session (this session)`
  default when `session_id` is non-null, plus `shared (all sessions)`; forced shared without a
  session), an optional reason (`#proposal-reason-<i>`), **Grant capabilities**
  (`#proposal-grant-<i>`) and **Reject** (`#proposal-reject-<i>`). **Active** cards offer
  **Revoke** (`#proposal-revoke-<i>`). Rejected/revoked cards are read-only. Every action
  reloads the list, shows an ok notice and clears that card's draft; errors keep the card,
  chosen scope and reason, do not reload, re-enable the controls and show the API/network
  sentence; a 401 returns to the token form. While an action is in flight all card controls and
  **Refresh** are disabled and the clicked button reads **Granting…** / **Rejecting…** /
  **Revoking…**. Drafts are keyed by proposal id and survive Refresh, list reloads and
  background polling. The view is operator-only (same bearer token), shows facts and offers
  only grant/reject/revoke — no edit form, quality/ranking, auto-grant or bulk approval, and no
  tool is selected or injected automatically; its `#proposals-hint` states the Freehand
  boundary verbatim ("You grant capabilities and safety, not whether the abstraction is worth
  keeping. No tool is selected or injected automatically."). See
  [docs/releases/v0.19.1.md](../docs/releases/v0.19.1.md) and
  [docs/mcp.md](../docs/mcp.md#model-proposed-tools-adr-0033-phase-1).

## Token bootstrap

`/api/*` is deny-by-default, while the page shell is public. The page therefore asks for the
token once:

- the token is read from `sessionStorage["limesToken"]` on load;
- if it is absent, the page shows a password field and a **Connect** button;
- submitting stores it in `sessionStorage` and loads the data.

`sessionStorage` is deliberate: it is per-tab and disappears when the tab closes. The token
is **never** put in the URL (it would leak through history, request logs and `Referer`) and
**never** in `localStorage` (it would outlive the tab). "Use a different token" in the UI
clears it.

## Build

The MoonBit toolchain is pinned by `moon.mod` (`luna@0.26.2`, `mizchi/js*@0.13.1`,
`mizchi/js_web@0.13.2`); this dependency chain is pre-1.0 and sensitive to the `moonc`
version, so upgrade it deliberately rather than with `moon upgrade`. `ui/src/moon.pkg`
imports `mizchi/luna/x/css` (`@css`) for the Proposals Style API.

The root `moon.work` names this module, so one workspace build covers the kernel, the
gateway and the UI:

```sh
export PATH="$HOME/.moon/bin:$PATH"
moon build --release ui
mkdir -p build/ui
cp _build/js/release/build/limes/ui/src/src.js build/ui/app.js
cp ui/site/index.html build/ui/index.html
```

Or, from the repository root, `just ui` (the same steps). `build/ui/` is generated and
git-ignored, and it is what the console image COPYs and what the wire test reads.

## CSS architecture (v0.19.2)

The page's styling has two layers, both delivered without a CSS build step:

- **Static page CSS in `ui/site/index.html`.** The page shell (layout, sidebar, timeline,
  token form, Tools panel, notices, shared `.create`/`.delete` buttons, ...) plus one
  commented block of **106 rules** for files/Projects/human/git moved verbatim from the
  former `files_css()` in `ui/src/files.mbt`. It is in the HTML from first paint, before
  `app.js` runs. There are no `.proposal-*`/`proposals-view` selectors in the page shell and
  no runtime-injected legacy stylesheet.
- **Proposals: Luna CSS Style API.** The
  [Luna CSS docs](https://luna.mizchi.workers.dev/luna/css/) document the legacy string API;
  the pinned `mizchi/luna@0.26.2` supports the newer typed Style API used here.
  `ui/src/styles.mbt` declares **33 top-level immutable
  `@css.Style` values** (outside every render callback) for the whole Proposals view: layout,
  list/hint/notice, card and left-border status variants, head/name/version/status badge
  (+4 status variants)/description, facts/fact/permissions line+mono, scope row/label/
  select/reason, actions plus grant/reject/revoke extras, served ok/warn, the
  `max-width:900px` and `max-width:520px` media rules, and hover/focus-visible/disabled/
  placeholder states. `ui/src/moon.pkg` imports `mizchi/luna/x/css` (`@css`).
  - `ui/src/proposals.mbt` builds `class` through helpers that keep every marker class the
    DOM, tests and shared static rules depend on (`proposal-card proposal-card-<status>`,
    `proposal-status`, `proposal-head`, `create proposal-grant`, `delete proposal-reject`,
    ...) and append generated atomic classes. Dynamic variants (status colours, served
    ok/warn) use `.when(...)`; an unknown status keeps its markers plus the base rules.
  - `luna_css()` is `@css.stylesheet(luna_styles())` over **all** styles, including inactive
    variants. The sheet is deterministic, independent of the legacy global CSS registries,
    never needs re-injection on a status change, and uses neither `with_vars` nor inline
    `style` attributes.
  - `install_luna_styles()` (called once at startup from `ui/src/main.mbt`) injects
    `<style id="luna-css">` into `<head>` after the page stylesheet, and is a no-op on a
    second call. `render_to` owns `#app` only, so the style survives every repaint.
  - `files_css()`, `install_files_styles()` and `<style id="files-styles">` no longer exist;
    all legacy CSS is static from first paint.

### Migration guidance for new/future views

- Start with static page CSS in `ui/site/index.html` unless the view is the next migration
  target. Do not reintroduce a runtime-injected legacy `<style>` or a second stylesheet
  mechanism.
- To migrate a view to the Style API: declare its `@css.Style` values top-level in a
  `styles*.mbt` module (outside render callbacks); keep existing marker classes and DOM ids
  and append `@css.attrs(styles).class_name`; express dynamic variants with `.when(...)`;
  resolve the sheet once with `@css.stylesheet([...])` and inject it once into `<head>` (a
  new style id, or extend `#luna-css`); add whitebox tests for the generated rules and wire
  assertions for markers+atoms; remove the matching rules from `ui/site/index.html`.
- The current `luna_css()` intentionally includes inactive variants so one sheet covers the
  whole view; keep that property if you extend the Proposals styles.

### Tradeoff and test coverage

- **Bundle cost.** `build/ui/app.js` grew 991,433 → **1,109,975 B** (+118,542 B for the Style
  API runtime and styles code); `build/ui/index.html` grew 17,456 → **23,201 B** (+5,745 B:
  −3,700 proposal block, +9,315 moved file CSS); the generated `#luna-css` is **2,665 B** (90
  atomic rules + 5 media blocks). Static compilation (`luna css compile`, Node 24) is a
  future option, not adopted: a local experiment recovered only ~45 KB.
- **Tests.** `ui/src/styles_wbtest.mbt` (5 js tests) covers the deterministic sheet,
  layout/border/status-colour/hover/focus-visible/disabled/placeholder/`@media` declarations,
  marker-first + atoms, variant selection and class stability. `ui/test/wire.test.mjs`
  (+48 assertions) checks the single `#luna-css` (last head style, generated rules),
  marker+atoms on the Proposals DOM, Refresh not duplicating it, no `files-styles`, and the
  served `index.html` statically containing the moved selectors and `.create:hover`/
  `.delete:hover` with no proposal CSS. Totals: **67** js tests and **910** wire assertions.

## Run it against a real console

```sh
# from the repository root
export LIMES_CONSOLE_TOKEN="$(openssl rand -hex 32)"
export LIMES_HOME="$PWD/.limes"          # where session directories live
export LIMES_UI_DIST="$PWD/build/ui"
export LIMES_CONSOLE_LISTEN=127.0.0.1:18991
cargo run --release -p limes-console
# limes-console listening on http://127.0.0.1:18991
```

Open <http://127.0.0.1:18991/>, paste the token, press Connect (or Enter). A session appears
once `$LIMES_HOME/sessions/<id>/meta.json` exists, or for a session this console launched,
once its launch record exists (a failed Pod is then visible too); its timeline is the
session's `transcript.json` plus its task ledger. The console's own README has the full
environment and security model.

If the token is lost, restarting the console with a new `LIMES_CONSOLE_TOKEN` is enough — the
page notices the 401, drops the old token and asks again.

## Test

`node ui/test/wire.test.mjs` runs **910** assertions against jsdom with a stubbed `fetch`: the
token form (including Enter), focus management, `sessionStorage`, the `?since=` poll and
scroll preservation, background list/facts refresh, capability-gated Send/Stop command/Stop
session (including Kubernetes and CLI/foreign capabilities and explanations), the create flow
(with and without `model`) and stop-session flow (confirmation, retained record row with
`stopped` status, disappearance), the connection banner, vanished-session 404s, the status
badge, and every refusal the API can return. It also drives the Tool artifacts panel: the
lazy first load and bearer header, the card DOM (fields, digests, permissions JSON, allowlist
shapes, schema `<details>`), the no-URL/no-secret render, close/reopen without refetch,
Refresh against the populated/empty/500/404/401 answers, reconnect reset, and selecting a
session closing the view. It also drives the **Proposals** view (148 of the 862 prior assertions):
opening/view switching (closing Tools/Files/Projects and vice versa), lazy fetch, header
count/Refresh/Close, loading/empty/error/401, cards and every fact (including full-grammar
"none (pure compute)", validation presence and times), grant in `session` and `shared` scope,
reject with a trimmed reason and with a blank reason (`{}`), reject/revoke errors, revoke,
served/unserved, in-flight disable and button labels, drafts across refresh/reload and
background-poll preservation, and the Freehand copy/no auto-grant. It also covers the v0.19.2
styling work (48 of the 910 assertions): exactly one `#luna-css` as the last `<head>` style
with generated atomic rules, marker-plus-atom classes on the Proposals DOM, Refresh not
duplicating or rewriting it, no `files-styles`, and the served `index.html` statically
containing the moved file/Projects selectors and `.create:hover`/`.delete:hover` with no
proposal CSS or injection markers.

The pure helpers have whitebox tests in `src/tools_wbtest.mbt` (`parse_tools`,
`short_digest`, `allowlist_text`, `tools_label`), `src/proposals_wbtest.mbt` (copy,
status/served/validation/time text, permission display, scope choices and action bodies) and
`src/styles_wbtest.mbt` (the deterministic Luna sheet, generated declarations, marker-first +
atoms, variants and class stability); they run offline with the rest of the UI's **67**
js-target MoonBit tests in `just moon-test` (and `moon test -p limes/ui/src`).

**jsdom proves the DOM, not the browser.** Rendering, layout, focus and a real network stack
are not covered; a Playwright job would be the next step and belongs in CI (the development
container has no `libglib`/`nss`, so it cannot run a browser locally).


`test/wire.test.mjs` drives the compiled bundle in [jsdom](https://github.com/jsdom/jsdom)
with a stubbed `fetch` that returns the exact JSON shapes the console API documents. It
asserts the whole wiring: the no-token form, the bearer header, the rendered session list,
selection loading `/api/sessions/{id}` and `/events`, incremental polling (`?since=`), Send
POSTing `{"text":…}` and the queued notice, Stop command POSTing, the 401 path, token restore
from `sessionStorage`, and the session-management actions: New → inline form → `POST
/api/sessions` (the task-only body for a blank model, the body with `model`, the in-flight
double-submit guard, the `201` refresh/select/"started" path, and the `501` read-only and
`409` refusals shown verbatim with the form kept open), and Stop session → the 3 s
"Confirm stop session?" step → one `DELETE` → silent list/detail refresh, row retained and
selected when the list still carries it with its derived status, or cleared detail/polling
when it is gone, plus the `409`/`501` refusals leaving the list untouched and the 401 path
for both actions. It also covers capability-gated actions (Kubernetes message/soft-stop
explanations, Kubernetes Stop session still working, CLI/foreign `stop_session=false`), the
non-blocking connection banner and its clearing on a successful poll, a 404 clearing the
selected session, and the `stopped` status badge.

```sh
# from the repository root, after building build/ui
node ui/test/wire.test.mjs
```

jsdom is not a package dependency of this repository. The test looks for it next to the
repository first and then in `/tmp/domtest/node_modules`; if neither has it:

```sh
npm install --prefix /tmp/domtest jsdom
```

The test does not need a server, a network, or a real console. jsdom proves the DOM and the
request wiring, not real-browser rendering — a Playwright job for that belongs in CI (the
dev container here lacks `libglib`/`nss`).

## Implementation notes

- **HTTP.** The calls use `mizchi/js_web/http`'s `fetch` (the same function as the browser's
  `fetch`) driven by `@js.run_async`, rather than luna's `Window::fetch`: luna's wrapper
  needs a `RequestInit` from `mizchi/js_web/http` and is itself `async`, so using the `http`
  module directly takes a plain `Map` of headers and gives a `Response` with `status`/`ok`/
  `text()`. Every request is one async call whose continuation sets signals — no state
  machine in the rendering code. Both paths end in the global `fetch`, which is exactly what
  the test stubs.
- **One root effect.** Rendering is a single effect over a few signals (`token`, `phase`,
  `sessions`, `selected`, `events`, `detail`, `meta`, `notice`, `notice_ok`, `connection`,
  `show_tools`, `tools`, `tools_loaded`, `tools_loading`, `tools_error`, `tools_unsupported`,
  `show_proposals`, `proposals`, `proposals_loaded`, `proposals_loading`, `proposals_error`,
  and the per-card draft/action state), so a shape change (a new session appears, events are
  appended, the tools or proposals view opens) needs no separate `render_to` container
  machinery. Proposal drafts are keyed by proposal id, not row index, so they survive Refresh
  and reloads; an in-flight action sets a per-card acting flag that disables every control and
  Refresh.
  The panes are small enough that a re-render is cheaper than the plumbing. The focused element
  and the draft message survive a repaint (the input's value comes from a `Ref`, and focus is
  restored by id) so a poll does not interrupt typing. A repaint replaces the subtree, so the
  timeline is only carried to its newest event when it was already showing it (within
  `scroll_slack` = 40 px of the end, or on the first render): a person reading older turns keeps
  their place while the poll appends rows below. The sidebar, the detail pane and the Tool
  artifacts view keep their own scroll positions the same way across repaints.
- **Lazy metadata.** `connect()` never calls `/api/tools` or `/api/tool-proposals`; the first
  opening of the Tools or Proposals view does. The Proposals view has no polling and no action
  on open; only `Refresh` (or a successful action) reloads it. Tool metadata caches (`tools_loaded`)
  so a reopen does not refetch; a failed load leaves it retryable.
- **Styles.** Static page CSS (the shell and the 106 moved file/Projects/human/git rules) is
  in `ui/site/index.html`; the Proposals view is the Luna CSS Style API pilot in
  `ui/src/styles.mbt`, with one generated `<style id="luna-css">` injected into `<head>` at
  startup. There is no `files_css()`/`files-styles` runtime injection. See
  [CSS architecture](#css-architecture-v0192). The view's own code/state/helpers are in
  `ui/src/proposals.mbt`, wired into `ui/src/main.mbt`. The tools response is read with the
  same hand-rolled JSON helpers as the session rows (no serialization dependency); the
  `inputSchema`/`permissions` objects are kept as `Json` and shown with `stringify()`, and the
  digests/allowlist are pure formatting helpers (`short_digest`, `allowlist_text`,
  `tools_label`) covered by whitebox tests. The Proposals view reads the same hand-rolled JSON
  and reuses `stringify()` for permissions; its scope and action-body helpers are pure and
  whitebox-tested (`proposals_wbtest.mbt`), as are the generated styles
  (`styles_wbtest.mbt`).
- **Polling.** `since` is the absolute `seq` of the last event shown, so paging composes; a
  poll returns only new rows and an empty answer changes no signal, which means no repaint.
  A failed poll is retried on the next tick; a non-401 poll failure raises the separate
  connection-health banner while the current data stays on screen, and the next successful
  poll clears it. `seq` is the
  server's index in a list it renumbers on every request, so an answer that does not continue
  at the next `seq`, or that repeats a row already on screen, means the list was rebuilt under
  the cursor: the page then reloads the whole timeline instead of appending. (Stable ids on the
  server are the real fix; this is the client-side mitigation.)
- **Confirmations vs failures.** `notice` carries `notice_ok` beside its text: a confirmation
  (`queued for the agent's next turn`, `started <id>`, `stopped <id>`, `stop requested`)
  renders as `.notice.ok` (green) and everything else keeps the stylesheet's error red. The
  line is `aria-live="polite"` so it is announced, and the
  session rows are focusable buttons that select on Enter/Space, not mouse-only `<li>`s.
- **States, never a blank page.** no token → token form; loading → "Loading sessions…";
  request failure → message + Retry; no sessions → "No sessions yet"; no selection → "Select
  a session"; empty timeline → "No events yet."; failed timeline → message + Retry. A failed
  background poll is a non-blocking banner, not the loading/error view.
- **The luna gotchas that cost the most time**, in case the page is ever rewritten:
  element constructors take children positionally (`div(class="x") <| []`, not
  `div(class="x")`); a region whose *shape* changes needs `render_to` plus an `effect`, because
  a tree built by the constructors is built once; and `ref_?` has awkward inference, so finding
  the container by id is simpler than capturing it. `text_dyn` is for changing text only.
- **`ui/site/index.html` is the source page** (styles + `<div id="app">` + the module
  script). Serve `build/ui`, which `just ui` assembles; don't point the console at `ui/site`:
  the compiled module is only ever written next to a copy of the page in `build/ui`.
