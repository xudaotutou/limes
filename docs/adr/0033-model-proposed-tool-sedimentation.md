# ADR 0033 — Model-proposed tool sedimentation: proposals, validation and capability grants (Phase 1)

Status: Accepted for Phase 1
Date: 2026-12-22

## Context

The Wasm tools closed loop shipped its M1 on 2026-12-20 (ADR 0017, ADR 0018, ADR 0029): a
model in a forge-enabled builder session can write, build and test a tool artifact, and an
**operator** serves it with `limes-toolhost serve` and publishes it with
`limes-toolhost register`, after which other sessions can call it through the normal
`limes-mcp → gateway → toolhost` path. ADR 0029 deliberately kept publishing an operator
action: the model can build a tool, but the human decides what enters the shared tool plane,
and the toolhost is operator-managed.

Two pressures make the next step necessary:

1. **Freehand.** Deciding whether an implementation is worth keeping as a reusable tool is a
   task-level judgment. The model already makes it when it writes, tests and keeps a tool
   recipe; the operator currently also has to make it. That is the environment deciding
   strategy, not policy. Moving the *proposal* to the model — while keeping capability grants
   and safety enforcement in the environment — matches Freehand ("model proposes; policy
   writes; the capability boundary is the environment's").
2. **The operator is a capacity/tool authoring bottleneck.** Registering, serving and wiring
   each artifact by hand makes reuse expensive and keeps the tool plane a demo. Tool
   sedimentation should be something a model can do during a session, with the environment
   validating, auditing and (for anything that needs capabilities) asking the operator to
   grant them.

The design questions this phase had to answer, and the answers chosen:

- **Who decides to sediment?** The model, explicitly, through a model-callable primitive.
  Not a capability-gap counter, not a host-side capture of successful shell commands, not an
  implicit flag on ordinary tool calls.
- **Who decides whether it may run?** The environment: interface/digest validation, quota
  checks, and capability grants. Empty-permission (pure-compute) tools are pre-authorised by
  policy; anything requesting `fs`/`net`/`env`/`process` is pending until the operator grants
  those capabilities.
- **Where does it run?** Still the operator-managed Wasm toolhost. No new executor, no shell
  fallback, no auto-deopt, no session-workspace mount in Phase 1. The console owns the DB and
  the artifact store; the toolhost reads a materialized directory and never touches
  `console.db`.
- **Where is the authority?** `console.db` (schema v4) is the control-plane record for tools,
  builds, grants and control events. The operator registry file remains the operator's source
  for external MCP servers and manually registered artifacts; the effective catalog merges
  both. Artifacts are host-owned files under `<home>/tools/`.

This ADR is the Phase 1 contract; it updates ADR 0029's operator-publish step and ADR 0032's
schema (v4). It does not add a sixth typed import, change the five-import boundary, move the
provider/MCP credential boundary, or introduce an executor abstraction.

## Decision

### 1. Model-facing primitive

`tool.propose` is an **MCP tool** served by the console at `POST /mcp` (JSON-RPC), reached
through the normal `limes-mcp → gateway → console` path. It is **not** a WIT import, not a
new host function, and not a `reusable: true` flag on arbitrary tool calls.

- The console synthesizes a catalog server `limes_control` with the single tool `tool.propose`
  for every session (when proposals are enabled and the console knows its own URL from
  `LIMES_LAUNCHER_MCP_INTERNAL_URL`).
- Input: `{"manifest_path": "<relative path inside the session work copy>"}`. The model
  builds and tests the artifact in a builder session with the existing `limes-forge` flow;
  the console reads the manifest and Wasm from
  `<home>/ephemeral/<session>/work/<manifest_path>` (the host already owns that copy), validates
  them, and copies them to a host-owned candidate directory. Nothing is read from the
  agent-writable session record.
- Session identity comes from the gateway (`x-limes-session-id` header), added only for the
  control server's lease (`session_header: true`), never for external MCP servers; the console
  authenticates the call with `LIMES_MCP_INTERNAL_TOKEN`. The model cannot choose or spoof the
  session.
- Outcome: a clear JSON fact — candidate id/name/version/status/scope plus
  `auto_activated` and a message (`active` or "capabilities need an operator grant") — or a
  JSON-RPC error with the validation/policy/limit reason. The model can ignore the primitive,
  fix the tool and retry, or stop; the host never auto-proposes.

### 2. Artifact store, validation and limits

Host-owned layout:

```
<home>/tools/candidates/<tool_id>/tool.manifest.json + <entry>.wasm   (the proposal record)
<home>/tools/active/<name>/tool.manifest.json + <entry>.wasm          (materialized active set)
```

The active directory is what an operator pre-provisioned `limes-toolhost serve --tools-dir
<active dir>` reads. `tool_id` is `tl_<24 hex>`; the active directory is named by the tool name
(`[a-z0-9_.-]`). Dirs are `0755`, files `0644` so the toolhost (a different uid) can read them;
the agent sees `/state` read-only at most and cannot write `<home>/tools/`. Manifests and
artifacts carry no secrets.

Validation (all reject with a clear fact; nothing is truncated):

- Session, relative manifest path, no absolute/`..`/NUL, regular files and no symlinks, under
  the session's ephemeral work copy; manifest ≤ 256 KiB; Wasm 1 B–32 MiB.
- Manifest mirrors `schemas/tool-manifest.v1.json` exactly: only the known top-level keys;
  `schemaVersion=1`, `name` `^[a-z][a-z0-9_.-]{0,63}$`, non-empty `version` ≤ 64 chars,
  `description` ≤ 4096 chars, plain `.wasm` `entry` filename (no separators), `runtime:
  "moonrun-v1"`, object `inputSchema`, `permissions` object with only `fs`/`net`/`env`/`process`
  object values, `sourceSha256`/`wasmSha256` 64 lowercase hex, optional object `builder`;
  `sha256(wasm bytes) == wasmSha256`.
- `permissions_empty` is true only when every capability is empty using the full manifest
  grammar: `fs.read`/`fs.write`, `net.dns`/`net.connect`/`net.bind`,
  `env.from_host`/`env.required_from_host` absent or empty arrays, `env.set` absent or an empty
  object, `process.spawn` absent or false. `{}` and the full empty object `limes-forge` emits
  are empty. Any non-empty value or unknown key/subkey is non-empty and needs a grant;
  unexpected JSON types count as non-empty (no crash, never auto).
- Quotas: at most 200 live (pending+active) tools and 64 pending; one live tool per name; one
  row per `(name, version)`; duplicate/live collisions and quota exhaustion are rejected.
- Invalid proposals are not stored as tools; they append a `tool_propose_denied` control event
  with the reason and return the error to the model.

### 3. Grants, activation and scope

Three facts are kept separate:

| fact | who decides | where |
|---|---|---|
| the proposal (artifact, name, version, requested permissions) | model | `tools`, `tool_builds`, candidate files |
| the capability grant (requested permissions approved, or auto for empty) | environment policy / operator | `capability_grants` |
| the execution (Wasm in the operator toolhost) | environment | toolhost, per-materialized manifest |

- **Pure-compute tools** (`permissions_empty`) are auto-activated: a grant row with
  `grant_kind='auto'`, `granted_by='auto'`, `capabilities_json=requested_permissions` (`{}`),
  scope from operator policy. Default scope is **session**: only the proposing session sees
  the tool. `LIMES_TOOL_AUTO_GLOBAL=1` is the operator policy that pre-authorises
  empty-permission tools as **shared**; the model cannot choose or widen scope.
- **Tools with any requested capability** stay `pending` until the operator grants them
  through `POST /api/tool-proposals/{id}/grant` (default scope `session`; `shared` allowed).
  Phase 1 grants the requested set in full; partial narrowing / effective manifests are
  Phase 2. `granted_by` is the operator label; `grant_kind='operator'`.
- The operator can `reject` a pending proposal or `revoke` an active tool; revoke removes the
  active directory and marks the grant revoked. Model sessions cannot list/manage grants,
  reject, revoke, or edit rows; they see only the catalog and the tool result.
- The operator's action is **capability/safety grant**, not a judgment that the abstraction is
  worth keeping. The model's proposal is the abstraction decision.

### 4. Serving without a database in the toolhost

- The console materializes the active set into `<home>/tools/active/<name>/` on activation and
  removes it on revoke; it rewrites the active set atomically where practical.
- `limes-toolhost serve --tools-dir <DIR> --listen <ADDR>` is the operator's one-time
  pre-provisioned service. It scans the directory, verifies manifests/digests, serves each
  tool at `/mcp/<name>` (per-tool routing; `tools/list` returns that one tool; a `tools/call`
  for another name is rejected), and picks up additions/removals/replacements without a
  restart. Invalid/duplicate entries are skipped with a warning; it has no DB, no compiler and
  no key.
- Console env `LIMES_TOOLHOST_URL` is the base URL used for catalog entries
  (`<base>/mcp/<name>`). When it is unset, active DB tools are **not** listed or callable —
  `served: false` in the operator view. Auto-activation therefore means "registered and
  granted"; callability additionally needs the operator to have provisioned the toolhost and
  URL once. The operator runs the service; the operator does not make a per-tool decision.
- One catalog server per active DB tool: name `limes_tool_<name>`, one tool, URL
  `<toolhost>/mcp/<name>`, allowed sessions `[session_id]` (session scope) or all (shared),
  governed independently of the operator registry's `sessions` map. The operator registry
  keeps external MCP servers and manual toolhost artifacts; reserved names `limes_control`
  and `limes_tool_*` are rejected there.
- Per-session catalog: the console writes `<home>/mcp/catalogs/<session>.json` before a
  session launches and refreshes the existing sessions' catalogs on control changes; the
  agent's `LIMES_MCP_CATALOG` points at its own file. The global catalog stays as the default.
  The gateway's per-session lease/policy remains authoritative.

### 5. Gateway and control-plane boundary

- `POST /internal/mcp/lease` special-cases `limes_control`: returns the console's own
  `/mcp` URL, the internal bearer token, and `"session_header": true`. The gateway adds
  `x-limes-session-id` only when that flag is present; external MCP servers never see a
  session id. All other leases are unchanged.
- The console is still the only writer of `console.db`; the toolhost never reads or writes it;
  sessions and agents never write it. `console/server` new writes go through `console/db`
  (tool/build/grant/event rows) and host-owned artifact files through `console/launcher/tools`.
- `control_events` is append-only (triggers) and records `tool_propose_denied`,
  `tool_proposed`, `tool_activated`, `tool_granted`, `tool_rejected`, `tool_revoked` with actor,
  tool and session; per-call execution evidence stays in the gateway ledger / toolhost. No claim
  that the model "used" or "liked" a tool is stored.

### 6. Operator API

`GET /api/tool-proposals`, `GET /api/tool-proposals/{id}`,
`POST /api/tool-proposals/{id}/grant|reject|revoke` (operator bearer token, exact routes,
same auth/405/404/409/500 rules as other `/api` routes); grant body `{scope?:
"session"|"shared"}`. `GET /api/tools` remains the operator-registry artifact view. No UI in
Phase 1 (the operator uses the API; a Tools/approval view is Phase 2).

### 7. What Phase 1 explicitly does not do

No auto-deopt, no shell fallback, no executor routing; no session-workspace or filesystem
tools; no capability v2 grammar or per-capability narrowing; no `value_ref`/secret broker; no
UI; no tool version upgrade/rollback beyond one row per `(name, version)` and one live name;
no multi-node; no OCI signing/marketplace; no automatic tool use, recommendation, prompt
injection, usage claim or host-side sedimentation trigger.

## Freehand check

- **The model decides strategy.** Whether an implementation is worth keeping, what to propose,
  which tools to call, whether to retry after a rejection, and whether to use the tool plane at
  all stay with the model. There is no capability-gap counter, no "capture this successful
  command", no `reusable` flag on ordinary calls, no planner/compactor/scheduler, and no
  host-side auto-proposal.
- **The environment supplies facts and bounds.** Validation results, capability denials,
  quotas, pending/granted states and "not served" are facts returned to the model or shown to
  the operator; they are not hidden prompt policy. There is no per-command or per-file
  approval, and no host rewriting of the model's source or artifact.
- **Capability authority stays human/environment.** The operator grants/denies capabilities
  and may revoke; the model cannot grant itself, widen scope, or edit registry/grants. Pure
  compute is pre-authorised by explicit operator policy (`LIMES_TOOL_AUTO_GLOBAL`, default
  off); the operator's action is never a judgment on whether the abstraction is good.
- **Host records are host-owned facts.** Tool rows, builds, grants, control events and active
  artifacts live under the console's DB/state root, outside agent-writable paths; the
  toolhost reads a materialized directory and no DB; no secrets enter manifests, artifacts,
  the DB or the toolhost; the provider/MCP credential boundary is unchanged.
- **Harness-neutral, no sixth import.** `tool.propose` is an MCP tool over the existing
  `limes-mcp → gateway` bridge; the five typed imports and the no-typed-`tools` rule are
  untouched. Builder sessions can produce candidates because they have shell+forge; tool-first
  sessions can call active tools but cannot build (a capability fact, not a policy special case).
- **Model-facing visibility.** The catalog is discovery data (read-only; no recommendations or
  "you should use" nudges); per-session catalogs show only tools allowed to that session;
  the model is told which executor ran only to the extent Phase 1 has one (Wasm toolhost) —
  there is no hidden executor substitution or automatic escalation.
- **Evidence and limits.** All control transitions are audited; limits reject with clear errors
  and never truncate; artifacts are kept as proposed (digest-bound); rejected/revoked tools are
  facts, not silently deleted history.

## Consequences

- Positive: the model can decide what to keep and make it reusable without the operator
  hand-registering each artifact; pure-compute tools become callable after a one-time toolhost
  provisioning; capability-bearing tools still need an explicit operator grant; the control
  plane has a durable, auditable tool/build/grant record; the toolhost stays DB-free,
  key-free and executor-simple.
- Costs: `console.db` schema v4 + migration; new console routes (control MCP, operator API),
  per-session catalogs and config; gateway lease `session_header`; toolhost directory mode and
  hot reload; more tests and deployment wiring (`LIMES_TOOLHOST_URL`, toolhost `--tools-dir`
  mount, `LIMES_TOOL_AUTO_GLOBAL`, optional `LIMES_TOOL_PROPOSALS`); the operator must
  provision the toolhost service once for active tools to be callable.
- Risks / mitigations: a model can flood proposals (quotas, per-session limits, rejection
  facts, revoke); invalid or malicious artifacts (manifest schema, digest, permissions,
  Wasm-only toolhost, no secrets); session-id leakage (gateway adds the header only for the
  control lease); catalog/registry drift (per-session catalogs regenerated from the merged
  control; operator registry reserved names); orphan artifacts (candidate/active cleanup on
  failure and revoke; retention policy documented). No claim of sandbox escape resistance
  beyond the existing toolhost/container boundary.

## Verification (planned)

- `console/db` v4 tests (migration, constraints, triggers, transitions, counts, atomicity).
- Launcher validation/store tests (paths, manifest/sha, permissions-empty, limits, candidate/
  active materialization, rollback, modes).
- Server tests (`/mcp` control path incl. session header/disabled/errors, operator API
  statuses/audit, catalog merge, per-session catalogs, reserved names, served/not-served).
- Gateway tests (lease `session_header`, header added only for control, external unchanged).
- Toolhost tests (`--tools-dir`, per-tool routing, hot reload, invalid skip, wrong tool name).
- End-to-end shell test in `tests/tool_loop_tests.sh` (auto pure-compute → call through
  gateway/toolhost; pending → grant → call; reject/revoke; session vs shared; no URL fact).
- Existing gates: 43-case golden unchanged, loopback smoke, console/UI/deploy/security/docs/
  container smoke; counts re-measured by root.


## Update (2026-12-22): operator Proposals UI in v0.19.1

v0.19.0 shipped Phase 1 with the operator API only; **v0.19.1 adds the operator Proposals
view** in the console's browser UI, superseding the "No UI in Phase 1" statements in §6 and §7
for model-proposed tools. It is a UI over the same `GET,HEAD /api/tool-proposals` and
`POST /api/tool-proposals/{id}/grant|reject|revoke` endpoints with the same operator bearer
token, status/error rules and control events — **no schema, API, backend, env or toolhost
change** and `console.db` remains schema v4.

- **Sidebar and scope:** `#proposals-toggle` ("Proposals", after Tools/Projects) opens
  `#proposals-view` ("Tool proposals"), separate from the read-only Tools artifacts panel
  (`#tools-view` / `GET /api/tools`, unchanged). Opening it loads lazily, closes
  Tools/Files/Projects, and performs no action on open; there is no proposals polling.
- **Facts, not policy:** each card shows name/version, status, description, proposing session,
  requested capabilities (compact JSON, or "none (pure compute)" when effectively empty under
  the full grammar), validation presence, created/activated/revoked times (only what the API
  sent), and for active tools **Served** or **Not served: set LIMES_TOOLHOST_URL and run the
  toolhost's --tools-dir (see docs)**. Active-but-unserved is a fact, not an error; rejected
  and revoked cards are read-only.
- **Actions:** pending cards offer a scope select (`session (this session)` default when
  `session_id` is non-null; `shared (all sessions)`; forced shared when there is no session),
  an optional reject reason, **Grant capabilities** (`{"scope":...}`) and **Reject**
  (`{"reason": <trimmed>}` when non-blank, else `{}`); active cards offer **Revoke** (`{}`).
  There is no edit form, quality/ranking control, auto-grant, bulk approval or update-in-place.
- **Freehand unchanged:** the view's hint says the operator grants capabilities and safety,
  not whether the abstraction is worth keeping, and that no tool is selected or injected
  automatically. No recommendation, ranking, quality judgment or auto-selection; all
  transitions still go through the same audited API.
- **Verification:** UI js package tests cover the pure helpers and `ui/test/wire.test.mjs`
  covers loading/empty/error/refresh/401, grant (session/shared), reject (reason/blank/error),
  revoke, served/unserved, in-flight disable, drafts across refresh/reload, view switching and
  background-poll preservation. `just ui-check`/`ui-fmt-check` and `just ui` pass.
- Details: [v0.19.1 release notes](../releases/v0.19.1.md), [ui/README.md](../../ui/README.md).
