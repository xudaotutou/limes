# AGENTS.md

Guidance for AI agents working here. This is a map, not the manual: every statement should
point at a file you can open. Limes v0.20.0, Apache-2.0 ([LICENSE](LICENSE), [NOTICE](NOTICE)).

## What this is

- **One human task, one session tree, one execution boundary.** `limes` runs one root session
  per process; a session tree lives in that process; several tasks are several deployments,
  never a built-in scheduler. A task is the agent container/Pod plus an **optional** sandbox
  container, Pod or provider sandbox — `LIMES_SANDBOX=local|auto|opensandbox` (default
  `local`, Tier 0), with the lightweight local form `LIMES_LOCAL_SANDBOX=none|auto|bwrap`
  (default `none`). Remote execution is a pluggable provider behind the `SandboxProvider` SPI:
  the OpenSandbox client is mock-tested and its **real integration is deferred for now**
  (2026-12-20). The **Wasm tools closed loop shipped its M1** on 2026-12-20 (`limes-forge` +
  `limes-toolhost` + console registry + `limes-mcp`; builder in the `limes:code-moonbit` image,
  `limes-toolhost:dev` service image, `limes-toolhost register`, console registry hot reload,
  containerized local MCP env wiring, `tests/tool_loop_tests.sh`; ADR 0017/0018/0029/0030,
  roadmap item 1).
  **There is no typed `tools` sixth import** — it was rejected as not a clean design; the
  constrained `limes-mcp` bridge is the call path and the five imports stay final (ADR 0029).
  The active runtime work is the **local sandbox** (`bwrap` + per-command user/PID
  namespaces). In-house **Wasm workloads are deferred**: adopt a mature open-source runtime
  when needed (ADR 0028, [docs/wasm-provider.md](docs/wasm-provider.md)). The old in-repo
  `sandboxd`/UDS backend (`LIMES_SANDBOX=uds`) was **removed** during v0.17 development
  (2026-12-13) — not frozen, not deprecated: `uds` and `tcp` are startup errors and the local
  and provider backends are the only implementations. [ADR 0009](docs/adr/0009-execution-sandbox-split.md).
- **The agent loop lives in a MoonBit WebAssembly component**
  (`limes-agent.component.wasm`): the loop, its memory policy, its time budget and its
  mid-command policy over a streaming command (pattern list, hang window, early drop) are
  guest code. The host streams chunks and records facts; it decides nothing about the task.
- **The Rust host supplies only capabilities** a component cannot have — processes, disk,
  sockets — plus persistence and metering, and decides nothing about the task.
- **The provider key lives in a gateway sidecar** sharing only the agent's network namespace,
  so the model's `bash -lc` commands cannot reach it.
- **Session file I/O (P0/P0.1/P1a/P1b, 2026-12-21)** ([ADR 0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md)):
  a console session can take uploaded files as **sources** (staged under `<home>/uploads/`,
  materialized read-only under `workspaces/<session>/sources/` before launch), work in the
  ephemeral copy, and keep **artifacts** (`outputs/` snapshotted lazily + explicitly pinned
  files + P1a model-declared files from the optional `outputs/artifacts.json` manifest,
  `from: "declared"`). **P1a human files**: a person attaches files to a *running* session on
  the human channel (`POST /api/sessions/{id}/human-files`; UI **Attach file** in the message
  composer); bytes live at `<home>/human/<session>/files/<relpath>` (dirs `0755`, files
  `0644` so a different-uid agent can read them under the root bootstrap; read-only at
  `/human/files/<relpath>` in the agent; not private/secret), metadata rows in `console.db`
  (`human_files`), no seed copy, no `sources` row, no restart, no auto message, no
  overwrite/delete, shared source limits. **P1b**: one source mode per session — uploads, one
  **Git repository** (`{kind:"git", url, ref?}`, cloned into the seed root
  `<home>/workspaces/<session>/` including `.git`) or a **Project** (`project_id`: saved
  `{name, repo_url, ref?, instructions}` in `projects`; non-empty instructions written to
  `<home>/human/<session>/project.md`, operator-authored, not prompt-injected). `git` is a
  console-image control-plane dependency (never the agent/toolhost), clone/push run in
  `console/launcher/git.mbt`; the Git token is console-side only (`LIMES_GIT_TOKEN` →
  `LIMES_GIT_TOKEN_FILE` → config-dir `git.token` beside `provider.key` → anonymous;
  `LIMES_GIT_USERNAME` default `x-access-token`) and never in argv/logs/DB/sources/launch
  records/gateway/agent env. URLs are `https`/`http`/`file` only (no SSH, no credentials in
  the URL); `.git` is copied to the work copy and excluded from `workspace.diff`; export is
  `GET /api/sessions/{id}/export/patch` (`limes-<id>.patch`; 404 only before the host has
  written `workspace.diff`, while a finished no-change session has an empty `workspace.diff`
  and returns 200 with an empty attachment, as does `/diff`); push is a **person** action
  (`POST /api/sessions/{id}/push`, default branch `limes/<session>`, no force, author
  `Limes <agent@localhost>`; 409 `no changes to push` creates no remote branch). Host-owned file facts: metadata rows in `<home>/console.db` (`file_sessions`,
  `sources`, `human_files`, `artifacts`, `projects`) and snapshot blobs under
  `<home>/files/<session>/artifacts/`, never in the agent-writable session record. The
  declared manifest is model-written input (`record_artifact` realized as a manifest, not an
  MCP tool/binary — the toolhost has no workspace mount); malformed entries are skipped
  tolerantly and the manifest itself is never an artifact. File sessions are shell sessions
  (`allow_shell: true`), granted by explicit consent — the person ticks **Run commands**;
  attaching files never ticks it, and Create is blocked with a hint until they do (P0.1). The
  launcher grant is `fsRead: true`, `fsWrite = allow_shell`. There are **no host mounts and no
  live folder sync**; P1b was the last ADR 0031 phase and **P2 (the local-only host bridge)
  shipped in v0.20.0** (next bullet, [ADR 0034](docs/adr/0034-local-host-bridge.md)) —
  PR creation/`gh`, SSH remotes, force push, a zip artifact bundle, live project checkouts and
  multi-repo/GitHub App flows remain future, as do the MCP `record_artifact` call form/
  workspace-files capability and P3 connectors; K8s file/repo/project sources need the shared
  claim (`LIMES_LAUNCHER_STATE_PVC`). Human-file attach and messages need the human claim
  (`LIMES_LAUNCHER_HUMAN_PVC`; 501 when the launch record's `human_claim` is
  missing/mismatched). Project instructions are written to `<home>/human/<session>/project.md`
  and reach the Pod only when the human claim is shared — there is no separate refusal;
  without it the session still starts and works, but the agent does not see the file.
  `console.db` and `files/` stay on the console's own `/state` PVC, and `GET /api/host`
  reports `{"files": <bool>, "host_bridge": null}` on K8s/remote (the `host_bridge` object is
  present only on a local host entry — P2 below).
- **Local host bridge (P2, 2026-12-22; v0.20.0)**
  ([ADR 0034](docs/adr/0034-local-host-bridge.md),
  [v0.20.0 release notes](docs/releases/v0.20.0.md)): the **local-only loopback bridge** that
  powers **Open a folder…** (New session) and **Save to folder…** (Files view). Linux
  `limes-console` gains the host-owned `bridge` command and `start`/`down` lifecycle; Windows
  `tools/limes-launcher` runs the same protocol (Node, standard library) as a detached child
  because `up` returns after health. Both bind `127.0.0.1:<ephemeral>` with a fresh 64-hex
  token, a `0600` `<home>/host-bridge.json` (`{pid,url,origins,started_at}`, never the token)
  and CORS/Origin/Host/Bearer checks; `start`/`up` pass `LIMES_HOST_BRIDGE_URL`/`_TOKEN` to
  the console container only when the bridge is up, and authenticated `GET /api/host` returns
  `host_bridge: {"url":"http://127.0.0.1:<port>","token":"<64hex>"}` (`null` on K8s, remote,
  `serve` without env, or a failed local bridge). **The browser talks to the bridge directly;
  the console server stays read-only, never calls the bridge, never spawns and never learns a
  folder path.** `POST /grants` opens a **host-owned native picker** (Linux
  `zenity`/`kdialog` or `--picker`/`LIMES_HOST_BRIDGE_PICKER`; Windows PowerShell
  `FolderBrowserDialog`; `503` when no picker exists; `409` one at a time); a `path`/`root`
  field is refused and the browser only receives an opaque grant, a display name and a
  summary. Snapshot walk skips VCS/build dirs and **secret patterns (no override)**, never
  follows symlinks, lists skipped entries, enforces `LIMES_HOST_BRIDGE_MAX_FILES` 200 /
  `_MAX_BYTES` 128 MiB / `_MAX_FILE_BYTES` 32 MiB (`413` before a grant), and records a
  SHA-256 manifest; reads re-verify and return `409` when a file changed since snapshot.
  **Save to folder** calls `plan` (overwrites / changed-since-snapshot / confirmation) and
  writes atomically with relative paths preserved, symlink/traversal refusal and explicit
  `confirm=1` for overwrites; export does not apply snapshot skip rules. Grants are in memory
  (max 64, oldest evicted); **no folder path, grant or token enters `console.db`, audit or
  logs**; `console.db` stays schema v4 and the eleven audit actions are unchanged (snapshot
  uploads use existing `attach` on create; artifact downloads use `artifact_download`; bridge
  export writes are not console audit rows). Freehand: the picker is the person's authority;
  no model tool/prompt/policy, no model-visible folder path/skipped secrets/destination, no
  auto-upload/auto-export/auto-overwrite, no host mounts, no live sync, no arbitrary path, no
  secret-include override, no Git via bridge, no zip, no bridge in K8s/remote, no persisted
  grants, no Windows CI picker test
  ([limitations](docs/limitations.md#local-host-bridge-p2)).
- **Control-plane store: SQLite WAL `console.db` (Phase 1, 2026-12-21)**
  ([ADR 0032](docs/adr/0032-sqlite-wal-control-plane-store.md)): launches, `request_id`
  idempotency, quota/retention inputs, the console audit trail and file-facts metadata live in
  `<home>/console.db` (`launches` with optional `project_id`/`console_audit` append-only;
  `file_sessions` (`files`/`empty`/`repo`), `sources` (uploads or one Git row with
  `url`/`ref`/`commit`), `human_files`, `artifacts`, `projects`; `meta`; schema
  `user_version=4`: P1a adds `human_files`/`artifacts.from = 'declared'`, P1b adds Git columns,
  `mode='repo'` and `projects`, and Phase 1 tool sedimentation (ADR 0033) adds `tools`,
  `tool_builds`, `capability_grants` and append-only `control_events`). `console/db` is the
  sixth console package and the
  only package that calls SQLite — through `moonbit-community/sqlite3@0.2.5` (Apache-2.0;
  vendored SQLite 3.49.1; native+wasm; transitive `moonbitlang/async`, declared 0.22.7 and resolved 0.22.11; statically
  linked; WAL verified, `synchronous=FULL`, `0600`). `console/db` has no C files or
  hand-written SQLite bindings; `ffi.mbt` is a thin helper over `@sqlite3` with only libc
  `chmod`/`rename` externs. New sessions no longer write `launches.jsonl`,
  `console-audit.jsonl`, `files/<session>/{sources,artifacts}.json`; that legacy set is
  imported once on first open and renamed `.imported`; the v1→v2, v2→v3 and v3→v4 schema
  migrations preserve rows and leave the importer unchanged. Session records, the gateway usage
  ledger, transcripts, the human channel (`inbox.jsonl`, P1a `files/`, P1b `project.md`), repo
  seeds (`.git`), pushed remote branches, snapshot blobs, MCP registry/catalogs, config/keys
  (`git.token`) and tool artifact bytes under `<home>/tools/` stay files/secrets; tool
  proposal/build/grant/control-event rows live in `console.db` (v4). Phase 2 (`session.db`,
  `usage.db`) and Phase 3 (Postgres for multi-node/HA) are pending; WAL needs a local POSIX
  filesystem (no NFS/SMB/RWX; Windows/Kiri WSL ext4/Kiri volume), so the console is one
  replica and K8s is single-node in Phase 1.
- **Model-proposed tool sedimentation (Phase 1, 2026-12-22; shipped in v0.19.0; operator
  Proposals view in v0.19.1)**
  ([ADR 0033](docs/adr/0033-model-proposed-tool-sedimentation.md),
  [v0.19.0 release notes](docs/releases/v0.19.0.md),
  [v0.19.1 release notes](docs/releases/v0.19.1.md)): a model in a builder
  session can explicitly propose a tool artifact it built and tested with `limes-forge`
  through `limes_control`/`tool.propose` — an MCP tool on the console at `POST /mcp`, reached
  through `limes-mcp → gateway → console`; no sixth import, no automatic capture and no
  `reusable` flag. The console validates the manifest/Wasm and copies it to host-owned
  `<home>/tools/candidates/<tl_id>/`; empty-permission pure-compute tools auto-activate
  (the full manifest grammar is empty — empty/absent arrays for `fs.read`/`write`,
  `net.dns`/`connect`/`bind`, `env.from_host`/`required_from_host`; empty/absent object for
  `env.set`; `process.spawn` false; no unknown keys; `{}` counts; forge emits the full empty
  object; `session` scope by default; operator policy
  `LIMES_TOOL_AUTO_GLOBAL=1` allows `shared`), while any non-empty capability or unknown
  key/subkey stays pending until the operator
  grants the requested capabilities via the console's **Proposals** view (v0.19.1; sidebar
  after Tools/Projects, separate from the read-only Tools artifacts panel) or
  `GET/POST /api/tool-proposals` (`grant`/`reject`/`revoke`; grant body
  `{scope?:"session"|"shared"}`). The view shows facts (status, session, requested
  capabilities, validation, times, active **Served**/**Not served**) and offers only
  grant/reject/revoke; it does not rank, recommend, auto-grant or edit, and opening it performs
  no action. The operator's action is a capability grant, not a judgment on whether the
  abstraction is worth keeping. Active
  tools are materialized to `<home>/tools/active/<name>/`; the operator pre-provisions the
  toolhost **once** with `limes-toolhost serve --tools-dir <active dir>`, and it serves each
  at `/mcp/<name>` and hot-reloads, never reading `console.db`. `LIMES_TOOLHOST_URL` makes
  active DB tools visible/callable as catalog servers `limes_tool_<name>` (unset =
  `served:false`, not listed/callable); `LIMES_TOOL_PROPOSALS` (default on) gates
  `limes_control`; the gateway adds `x-limes-session-id` only for the `limes_control` lease.
  Per-session catalogs live at `<home>/mcp/catalogs/<session>.json`; `limes_control` and
  `limes_tool_*` are reserved in the operator registry. The manual
  `limes-toolhost register`/registry path remains for external MCP servers and manually
  served artifacts. `console.db` schema v4 holds `tools`, `tool_builds`, `capability_grants`
  and append-only `control_events` (six actions, separate from the eleven `console_audit`
  actions); the console is still the single DB writer. Phase 1 has no auto-deopt, executor
  routing, workspace tools, partial capability narrowing, `value_ref`/secret broker,
  multi-node or marketplace; see
  [docs/mcp.md](docs/mcp.md#model-proposed-tools-adr-0033-phase-1) and the Freehand rule.
- **The console is a MoonBit control plane on MoonBack 0.9.0** (`console/`): it serves the
  browser UI, reads session files through `console/session`, starts sessions through
  `console/launcher` and owns the session file store there; it holds no provider key. **The
  console server always runs in a container** ([ADR 0030](docs/adr/0030-containerized-console-and-socket-launcher.md)): on
  Linux `limes-console setup`/`start`/`down` and on Windows `tools/limes-launcher
  up`/`down`/`status` start the `limes-console:dev` container on `limes-console-net`; `serve`
  is the env-driven in-container entry. Single-host sessions go only through the **socket
  launcher** (`LIMES_LAUNCHER=socket`, alias `kiri-socket`; profiles
  `kiri|docker|podman`) over the Docker-compatible Engine API, or through the Kubernetes API
  (`LIMES_LAUNCHER=k8s`) on a cluster. The legacy host-CLI launcher
  (`LIMES_LAUNCHER=local|kiri|docker|podman`) stays for compatibility only. The console
  replaced the earlier Rust console, which served as the behaviour oracle during the port and
  is no longer in the tree. [ADR 0010](docs/adr/0010-moonbit-console.md),
  [docs/local-first.md](docs/local-first.md).
- Read [README.md](README.md), then [docs/architecture.md](docs/architecture.md) for the four
  boundaries; [docs/development.md](docs/development.md) has the detailed layout.

## Repository map

| path | what it is |
|---|---|
| `crates/` | the six Rust crates, one Cargo workspace: root `Cargo.toml`, one `Cargo.lock`, one `target/`. `host/`, `session/`, `mcp/`, `audit/`, `tool-contract/` and `toolhost/` live under it, so every cargo command runs from the repository root. Rust is the exception, not the default — see [Choosing a language](#choosing-a-language). |
| `crates/host/` | `limes`: Rust binary embedding wasmtime 51; serves the component's imports, persists sessions, calls the model, meters spend. CLI in `crates/host/src/main.rs` and `crates/host/src/cli.rs`; capability implementations in `crates/host/src/agent_host.rs`; tasks/sub-agents in `crates/host/src/tasks.rs`; the executor seam and provider SPI in `crates/host/src/sandbox.rs`, the OpenSandbox client in `crates/host/src/sandbox_opensandbox.rs`, local bubblewrap planning/probes in `crates/host/src/bwrap.rs`. |
| `kernel/` | the MoonBit components: `loop/` the one loop implementation (entries in `agent/` for the `minimal` harness and `harnesses/plan/` for the `plan` one), `src/` protocol and prompt, `interface/` the import packages, `wit/` + `wit-agent/` the contracts, `gen/` + `gen-agent/` + `gen-agent-plan/` committed wit-bindgen output, `async-core/` the vendored MoonBit async runtime (own Apache-2.0 headers). |
| `gateway/` | the credential gateway: a MoonBit module (`gateway/src/main.mbt`, `preferred_target = "native"`) that holds the key, forwards HTTP, runs no command, optionally masks secrets in model requests and restores them in replies (`LIMES_GATEWAY_REDACT`, `gateway/src/redact.mbt`), and appends only its usage ledger. Built twice: `build/gateway/limes-llm-gateway` (dynamic glibc, for the host and `just check`) and `build/gateway/limes-llm-gateway-musl` (dynamic musl, what the Alpine image copies). Its TLS client dlopens `libssl.so.3`, so the image installs `libssl3` and the two artifacts are not interchangeable. [gateway/README.md](gateway/README.md), [ADR 0003](docs/adr/0003-isolation-gateway.md). |
| `console/` | the MoonBit console module (`preferred_target = "native"`, MoonBack 0.9.0 + `moonbitlang/x`), **six packages**: `src/` executable and the host `setup`/`start`/`down` bootstrap plus `serve` (flags and help in `console/src/cli.mbt`), **P2 local host bridge** (`bridge.mbt`: loopback protocol, walker/hash, native picker, grants, `bridge` command; start/down lifecycle in `start.mbt`/`bootstrap.mbt`), `server/` the only package that imports MoonBack, `core/` config (incl. `LIMES_HOST_BRIDGE_URL`/`_TOKEN` validation/redaction), ids, token authentication, console audit (via `console/db`)/quota/retention, `launcher/` the socket launcher (Engine API; `kiri`/`docker`/`podman` profiles, soft stop) + legacy host-CLI local profiles + K8s Pods + launch records (via `console/db`)/probes + the session file store (`files.mbt`: upload staging, source materialization, workspace tree/read, snapshot blobs, `FileLimits`), **P1a human files** (`human_files.mbt`: attach/list, running-session/conflict/limit checks, staging consumption), the **declared-artifact manifest reader** (`artifact_manifest.mbt`: `outputs/artifacts.json`) and **P1b Git** (`git.mbt`: token resolution/redaction, URL/ref/branch validation, clone, push, project materialization/`project.md`; `git` is in the console image, not the agent); `server/` also owns `/api/projects`, `/export/patch`, `/push`, the model-facing `/mcp` control endpoint and `/api/tool-proposals` (Phase 1 tool sedimentation); `session/` the MoonBit session reader, **`db/` the sixth package**: calls SQLite through `moonbit-community/sqlite3@0.2.5` (SQLite 3.49.1, native+wasm, Apache-2.0; transitive `moonbitlang/async`, declared 0.22.7 and resolved 0.22.11), schema v1/v2/v3/v4 + migrations, legacy importer and the only SQLite calls (`control_db_path`, launches/audit/file-facts/`human_files`/`projects`/Git-source APIs, and the `tools`/`tool_builds`/`capability_grants`/`control_events` APIs in `tools.mbt`); `tests/` the 43-case black-box contract harness (DB-backed) and golden store. `console/server`, `core`, `session` and `db` never name a provider key or spawn a process; only `launcher` and `src` do. `server/` streams upload bytes into `launcher` and reads everything else from launcher/`db`; DB writes go only through `console/db` (allow-listed for the `.imported` renames; there is no vendored SQLite C source to exclude), host file writes stay in `launcher` (including `<home>/tools/` artifacts), no sixth *guest* import. [console/README.md](console/README.md), [ADR 0010](docs/adr/0010-moonbit-console.md), [ADR 0030](docs/adr/0030-containerized-console-and-socket-launcher.md), [ADR 0032](docs/adr/0032-sqlite-wal-control-plane-store.md). |
| `crates/session/` | `limes-session`: the Rust reader of a session directory used by the CLI and `limes watch`. The MoonBit console reads through `console/session`; both are exercised by the golden black-box harness and shared fixtures. |
| `crates/mcp/`, `crates/audit/` | `limes-mcp` (JSON-RPC client through the gateway, no credential); `limes-audit` (independent verifier for hash-chained ledgers and exec records). |
| `crates/tool-contract/`, `crates/toolhost/` | the verifier side of the tool plane: the manifest/digest/policy contract and the digest-verifying runner (`limes-toolhost`), which also carries the `register` operator helper and shells out to `moonrun`. It serves either explicit manifests (`serve <manifest...>`, manual/operator path) or a console-materialized directory (`serve --tools-dir <DIR>`, one tool per `/mcp/<name>`, hot reload; Phase 1 model-proposed path) with no DB, compiler or key. Not in the runtime image; it ships in `limes:code-moonbit` and the `limes-toolhost:dev` service image, and the operator runs the toolhost ([ADR 0017](docs/adr/0017-tool-artifacts-and-toolhost.md), [ADR 0018](docs/adr/0018-toolhost-lifecycle.md), [ADR 0029](docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md), [ADR 0033](docs/adr/0033-model-proposed-tool-sedimentation.md)). |
| `forge/` | the builder side: `limes-forge` as a MoonBit module (`native`): `build` a `.mbtx` through `moon`, digest the source and the Wasm, write `dist/tool.manifest.json`, and `test` the artifact through toolhost. In the `limes:code-moonbit` builder image, not in the runtime image, never holds a credential. ADR 0022 §3, ADR 0029. |
| `edge/` | optional MoonBit ASGI process: OpenAI/Anthropic, ACP, A2A and Agent Skills adapters over the console's session API. Holds the console bearer token, no provider key, no loop policy. Not deployed by default. |
| `schemas/` | the cross-language JSON Schemas: `session-capabilities.v1.json` (operator-granted capabilities) and `tool-manifest.v1.json` (the tool artifact manifest; the schema, not a language's parser, is the truth). `limes-forge` compiles the manifest schema in (`just schemas`, gated by `just schemas-check`) and applies it to what it writes; the Rust verifier keeps its own parser, and both sides are pinned to `tests/fixtures/schemas/tool-manifest/` (see [schemas/README.md](schemas/README.md)). |
| `tools/limes-launcher/` | Windows host entry: starts the `limes-console:dev` container through Kiri's WSL Docker socket with `LIMES_LAUNCHER=socket` + `LIMES_LAUNCHER_PROFILE=kiri` (`up`/`down`/`status`); the Linux counterpart is `limes-console setup`/`start`/`down` ([docs/kiri-local.md](docs/kiri-local.md)). **P2 host bridge**: `lib/bridge.mjs` (same loopback protocol as the Linux bridge; pure Node stdlib) + `lib/bridge-main.mjs` (internal `bridge` command, token env, state file, detached child/spawn/health, `up`/`down` start/stop), state file `<stateDir>/host-bridge.json` (`0600`, no token), PowerShell `FolderBrowserDialog` picker (injectable; `LIMES_HOST_BRIDGE_PICKER` override), `test/bridge.test.mjs` + `entry`/`args` lifecycle tests. |
| `ui/` | browser UI: MoonBit + luna, one static ES module served by the console; includes the operator **Proposals** view (`ui/src/proposals.mbt`, v0.19.1; separate from the read-only Tools artifacts panel) and its js/wire tests. **P2** (`ui/src/bridge.mbt`, wired in `main.mbt`/`files.mbt`): `GET /api/host` host-capability parsing, bridge client (CORS bearer token; never the console token), New-session **Open a folder…** (`#open-folder`, `#folder-snapshot`, `#folder-name`/`#folder-summary`/`#folder-skipped`/`#folder-snapshot-confirm`/`#folder-snapshot-cancel`, `#folder-progress`) and Files-view **Save to folder…** (`#files-save-folder`, `#save-folder-panel`, `#save-file-<i>`, `#save-pick-folder`, `#save-destination`, `#save-confirm`, `#save-warning`, `#save-confirm-overwrite`, `#save-refresh`, `#save-cancel`) flows/helpers in `ui/src/`, fake-bridge jsdom tests. CSS (v0.19.3 all views migrated, plus v0.20.0 P2 panels): `ui/site/index.html` is a **1,831 B** base/token layer only (11 selectors / 39 declarations; no view selector, `@media` or keyframe); every view — including P2's snapshot/save panels — is declared through the **Luna CSS Style API** in `ui/src/styles.mbt` (shared primitives + Proposals + `luna_styles()`/`luna_css()`/`install_luna_styles()`), `ui/src/shell_styles.mbt`, `ui/src/files_styles.mbt` and `ui/src/bridge_styles.mbt` (P2: 447 lines, 24 styles / 27 helpers; totals 249 / 226) — marker classes first + atoms, `.when` variants, one generated `#luna-css` sheet (**8,625 B** / **290 atomic selector rules** / **22 media blocks**; v0.19.3: 8,219 B / 276 / 19); `ui/src/moon.pkg` imports `mizchi/luna/x/css`; `styles_wbtest.mbt` (5) + `styles_migration_wbtest.mbt` (6, extended in place with P2 declarations/negative list/28 helper cases/state+media atoms/purity) assert the sheet, old-declaration manifest, helper→atom wiring, variants and purity; **84** js tests / **1,297** wire assertions (v0.19.3: 73/1,131; P2 adds 11 tests / 166 assertions); no runtime-injected legacy style. |
| `skills/`, `human/` | the read-only skill catalog; the one file a person writes (`inbox.jsonl`, mounted read-only). |
| `k8s/` | Kustomize install overlays for K3s: `magpie-in-cluster` and `magpie-external`. They reference `deploy/kustomization.yaml` as the base (the base references `deploy/kubernetes.yaml` + `deploy/console.yaml`, no copies), set both GHCR images, the console launcher API base/style, and remove the one-off session Pod. The shared `session-storage-single-node` component adds the hostPath PVs/PVCs (`limes-session-records`, `limes-usage-ledger`, `limes-human-channels`) plus the console env/mounts so session records, the usage ledger and the human channel (messages + P1a human files + P1b `project.md`) outlive the Pod; for session file/repo sources it mounts the session-records claim at `/state/workspaces` and `/state/ephemeral` in the console and sets `LIMES_LAUNCHER_STATE_PVC`, so the session Pod's `/work` is that claim's `workspaces/<session>` subPath (single-node; replace with RWX on multi-node); repo seeds (including `.git`) live there too; `console.db` (+`-wal`/`-shm`; schema v4) and the `files/<session>/artifacts/` snapshot blobs stay on the console's own `limes-console-state` PVC, not the shared claim (WAL needs a local POSIX filesystem, so not on an RWX/NFS claim), while human-file bytes and `project.md` live under `<home>/human/` (on the human claim when configured; the Pod sees them only when the human claim is shared) and `human_files`/`projects`/Git rows live in `console.db`. Secrets are created out of band; file/repo/project sources need the session-records claim — without it they are off; human-file attach and messages need the human claim — without it they are unavailable (501 when the launch record's `human_claim` is missing/mismatched); a project session is still created without the human claim, but its `project.md` never reaches the Pod (no separate refusal). `tools/candidates/` and `tools/active/` and the MCP catalogs also live on `limes-console-state`; the optional operator-provisioned toolhost example (`deploy/toolhost-k8s.example.yaml`) mounts that PVC read-only for `--tools-dir`, and the console env sets `LIMES_TOOLHOST_URL` (plus optional `LIMES_TOOL_AUTO_GLOBAL` / `LIMES_TOOL_PROPOSALS`). The console image carries `git`, and the Git token comes from a Secret file/env on K8s (or `/config/git.token` beside `provider.key` on the local bootstrap), never a manifest/DB/source. See `k8s/README.md`. |
| `deploy/` | Compose/Kubernetes/ephemeral manifests and, in `deploy/container/`, the images: `Containerfile` (runtime: Alpine + `libssl3` + static `limes`/`limes-mcp`/`limes-audit`, the dynamic-musl gateway and components; + `.toolbox`), `Containerfile.code-moonbit` (the **builder image**: Debian bookworm + MoonBit + static `limes-forge` + static `limes-toolhost`; copies the host glibc gateway artifact), `Containerfile.toolhost` (the **toolhost service image**: static `limes-toolhost` + `moonrun` on Debian slim, no compiler, no key; `limes-toolhost:dev`), `Containerfile.console` (runtime-only: static MoonBit console + `build/ui` + curl + `git` for P1b repository sources, plus kubectl unless `WITH_KUBECTL=0`; copies `build/console/limes-console`), `Containerfile.console-image` (builds the static MoonBit console in a builder stage for hosts without a local static link), `Containerfile.sandbox` (the sandbox image the OpenSandbox provider runs: Alpine + toolchain, no `limes`, no key, no daemon entrypoint; `limes-sandbox:dev`), `entry.sh`, hardened two-container `run.sh`. `deploy/opensandbox/` holds the provider profiles (Docker Compose for a single host, Kubernetes with PVC/NetworkPolicy/RuntimeClass notes); `deploy/toolhost-k8s.example.yaml` is the optional Phase 1 operator-provisioned toolhost Deployment/Service that mounts `limes-console-state` read-only for `--tools-dir` (not part of the Kustomize base); the old `deploy/compose.sandbox.yaml` split-executor profile was removed with `sandboxd`. |
| `tests/`, `bench/` | offline shell suites, mocks and fixtures (`tests/harness_conformance.sh` runs the same contract against every harness; `tests/local_sandbox_tests.sh` covers bwrap; `tests/tool_artifact_tests.sh` covers forge/toolhost/MCP; `tests/tool_loop_tests.sh` is the closed-loop E2E suite in `just check`; `crates/host/tests/provider_conformance.rs` is the provider contract); `tests/console_container_tests.sh` (`just console-container-test`) is the **CI-only** Docker smoke of the containerized console + socket launcher — including a **files phase** for ADR 0031 (upload, shell session with sources, `outputs/` artifact, pin, preview, traversal; now asserting `console.db` rows, 0600/WAL and host-only snapshot blobs, plus P1a: attach a human file, mock agent reads `/human/files/…` and writes `outputs/artifacts.json`, declared `from`/title, `human_file` audit and persistence after `down`; plus P1b: bare-repo fixture, repo session, patch export, push to the bare remote, project session with `project.md`, DB v4 and `git_push`/`project_*` audit; not in `just check`; skips cleanly without Docker); deterministic benchmark tasks and the harness-arms runner (`bench/harness-arms.sh`, the numbers in [docs/benchmarks.md](docs/benchmarks.md)). |
| `scripts/` | `check_imports.sh`, `check-docs.sh`, `check-deploy-state.sh`, `check-console-security.sh` (console source gate: key naming, process spawning, write allow-list, MoonBack confinement), `check-names.sh`, `workspace-scan.sh`, `gen-abi-shim.sh`, `console-moon-smoke.sh`, the C-compiler wrappers `mooncc` (static, console only), `mooncc-host` (gateway dynamic glibc) and `mooncc-musl` (gateway dynamic musl), and the target-machine PoC script `opensandbox-poc.sh` (the removed `sandboxd` smoke script is gone with the backend). |
| `docs/` | prose docs and `docs/adr/`; indexed by the Documentation table in README.md. |
| `build/` | build output, git-ignored: `build/components/` (the harness components), `build/fixtures/` (the kernel fixture), `build/gateway/` (both native gateway artifacts: host glibc and musl), `build/ui/` (the console's static UI bundle), `build/console/limes-console` (the MoonBit console binary), `build/forge/` (`limes-forge`, `limes-forge-static`) and `build/toolhost/` (`limes-toolhost`, `limes-toolhost-musl`). |
| `.github/workflows/` | **Tags run only `release.yml`**; `ci.yml` triggers on `main` pushes, PRs and manual dispatches, with four parallel jobs: `test` (build, `just bindings`, MoonBit checks/tests, console smoke + golden, full `just check`, edge, launcher, import audit), `ui` (`just ui-check`, `just ui`, `just ui-test`), `integration` (`just kernel`, Rust `concurrency` + `provider_conformance`, cache `shared-key: test`) and `packaging` (smokes `limes-toolhost:dev` + `limes:code-moonbit`, builds `limes:dev` + both console variants once via `just console-images` and checks Kiri-slim/full contents, runs `just console-container-test`). `release.yml` (main, `v*` tags, dispatch) has four jobs: `verify` (full `just check` + bubblewrap, console smoke + golden), `artifacts` (Rust musl + MoonBit chain incl. static console + UI, `just ui-test`, uploads `image-artifacts`), `integration` (Rust integration, edge, launcher), and `publish` (`needs` all three; rebuilds both `:release` images, image smokes + `just console-container-test` against `:release`, then pushes/attests). Dev-only images, the Kiri-slim variant and `just bindings` stay on main/PR CI; release relies on main CI at the same commit and does not publish the builder/toolhost images. Branch/tag-protection contexts change (`ci` no longer runs on tags). |

There is no `tui/`: the full-screen TUI was removed in v0.14; `limes watch` / `say` / `stop`
are the terminal door now.

## Choosing a language

**MoonBit is the default for new work.** A new process, library, adapter or component is
MoonBit unless it needs one of four named things, and the commit says which
([ADR 0022](docs/adr/0022-moonbit-first-language-policy.md)):

| exception | here | why Rust is the answer |
|---|---|---|
| the agent host | `crates/host` | wasmtime has no MoonBit binding, and the OS layer is exactly what the guest cannot have |
| an independent second implementation | `crates/audit` | one language would let one bug pass both sides of a hash chain |
| an existing sandbox CLI | `crates/mcp` | a 748 KB static binary in the agent image; a rewrite buys churn, not safety |
| the digest-verifying tool runner | `crates/toolhost` | counterpart of the MoonBit control plane's artifact metadata |

"The Rust host is next door" and "the author was already in that crate" are not exceptions.
Existing Rust is **not** ported for its language: a crate moves when it is reworked for another
reason. The reason is measured, not stylistic — on 2026-12-18 a one-file `crates/host` change
cost a **5m12s** release relink and the root `target/` stood at **11 GB**, against ~2 minutes
and **816 MB** of `_build/` for a MoonBit module on the same machine. The tool plane follows
the rule: `schemas/tool-manifest.v1.json` is the cross-language truth, `limes-forge` is MoonBit
(`forge/`), and `limes-toolhost` stays Rust while it is the verifier. The Wasm runtime family
is `wasmtime` (pinned 51.0.2), in two instantiations that must stay apart: embedded in the host
for the agent loop (five imports, async component model — not a sandbox) and separate for
tools (WASI-only via `moonrun`, own engine/linker at the tool boundary). Wasm **workloads** are
deferred for a mature open-source runtime (ADR 0028); when adopted they must keep the same
separation — own engine/linker, its own container, never the agent's linker. Wasm is not a
kernel boundary; see [docs/wasm-provider.md](docs/wasm-provider.md).

## Build and test

The justfile runs every recipe through `sh` (`set shell := ["sh", "-c"]`), so the usual
toolchain locations on PATH (MoonBit, `~/.cargo/bin`, `~/.local/bin`) resolve as they do in
your shell. CI and release pin versions in `.github/workflows/ci.yml` and
`.github/workflows/release.yml` (`MOONBIT_VERSION: 1.0.0-rc2+ca74ebe6d` in both).

**Every entry point is a recipe** ([ADR 0022](docs/adr/0022-moonbit-first-language-policy.md)
§4): run `just <recipe>` and document that, never `sh path/to/script.sh`. `just --list` is the
entry surface; `scripts/` and `tests/` are what a recipe calls. The justfile is the only file
that names `sh`, and it still needs a POSIX `sh` on PATH (Git Bash on Windows) — the image and
the container entrypoint are the only places that invoke a script directly.

| command | does | needs |
|---|---|---|
| `just check` | every offline shell suite (including the gateway HTTPS loopback smoke) + the Rust crates' tests + the MoonBit tests (including the console packages) + the console security gate | a previous `just host`; moon, wasm-tools, cargo, python3, node, curl, openssl |
| `just host` | builds `limes` for local work (builds the kernel first) | cargo; wasmtime is slow on first build |
| `just kernel` | MoonBit → core wasm → the `minimal` component, the `plan` harness component and the kernel fixture (`build/components/`, `build/fixtures/`) | moon, wasm-tools |
| `just bindings` | regenerates `kernel/gen*` from the WIT, then re-applies the shim | wit-bindgen |
| `just moon-check` | `moon check --deny-warn` over the six-member `moon.work` workspace (each module on its own `preferred_target`) | moon |
| `just moon-test` | `moon test` over the workspace: the kernel's wasm, the gateway's native, the UI's js and the console's, edge's and forge's native tests | moon, node, a C toolchain |
| `just moon-fmt` / `just moon-fmt-check` | format / check first-party MoonBit sources (including the console packages); the check runs in `just check` (see Tests) | moon |
| `just moon-info` / `just moon-info-check` | write / verify the eighteen tracked first-party `pkg.generated.mbti` files (eight kernel packages, gateway, UI, the six console packages `src`/`server`/`core`/`launcher`/`session`/`db`, the optional edge and forge; the list is `INTERFACES` in the justfile); the check runs in `just check` | moon |
| `just moon-info-update` | refresh those tracked interfaces after an intentional public-API change | moon + git |
| `just schemas` / `just schemas-check` | regenerate / verify the schema constants compiled into `limes-forge`; the check runs in `just check` | python3 |
| `just moon-console` | builds `build/console/limes-console` (native); alias `just console` | moon, a C toolchain |
| `just moon-console-musl` | static Linux console binary at `build/console/limes-console`, via `scripts/mooncc`; alias `just console-musl` | moon, static C link (`-static`) |
| `just console-check`, `console-dev`, `console-test` | console packages only: type-check, debug binary, package tests | moon, a C toolchain |
| `just moon-console-smoke` | loopback smoke of the built console: fail-closed startup, port 0, auth-before-404, static/traversal, 64 KiB body, SIGTERM drain | moon, curl, sh |
| `just moon-console-golden` | the 43-case black-box contract harness in candidate-only golden mode against `console/tests/golden/` (CI and release run it; not in `just check`); new cases are recorded from the candidate with `run.sh --record-golden` ([ADR 0024](docs/adr/0024-candidate-recorded-goldens.md)) | moon, a C toolchain, python3 ≥ 3.10 |
| `just session-test`, `just mcp-test`, `just audit-test` | one Rust crate's tests | cargo (+ moon for the gateway) |
| `just forge` | `build/forge/limes-forge`, the tool artifact builder (MoonBit); `just tool-test` drives it | moon, a C toolchain |
| `just forge-static`, `toolhost`, `toolhost-musl` | the static forge binary copied into `limes:code-moonbit`, and the toolhost binary (release / static musl) copied into the builder and toolhost images | moon + static C link; cargo (+ musl target for `toolhost-musl`) |
| `just tool-test`, `tool-loop-test` | the tool artifact suite (`limes-forge` → `limes-toolhost` → MCP) and the closed-loop E2E suite (build → register → serve → hot add → tool-first call; `tool-loop-test` is in `just check`) | gateway, mcp, console-dev, forge, toolhost, moon/moonrun |
| `just bridge-test` | P2: built Linux host bridge E2E (`tests/host_bridge_tests.sh`) with a scripted `LIMES_HOST_BRIDGE_PICKER` (in `just check`) | console-dev, curl, python3 |
| `just image-toolhost` | `limes-toolhost:dev`: static toolhost + `moonrun`, no compiler, no key; `just image-code-moonbit` builds the builder image | podman, `toolhost-musl`, network for the base image |
| `just ui` / `just ui-check` / `just ui-test` | builds / type-checks the browser bundle, then runs its jsdom wire test | moon (JS target), node + jsdom |
| `just gateway` | `build/gateway/limes-llm-gateway`, the dynamic-glibc gateway for the host and `just check` | moon (native) + host C toolchain (gcc/ar) |
| `just gateway-musl` | `build/gateway/limes-llm-gateway-musl`, the dynamic-musl gateway the Alpine image copies; `just image` depends on it | moon (native) + a musl C toolchain (`musl-gcc` / `x86_64-linux-musl-gcc`) |
| `just gateway-tls-test`, `gateway-test` | the offline HTTPS loopback smoke for the host gateway (`gateway/tests/tls_smoke.sh`); also run by `just check` | gateway binary, python3, openssl, curl |
| `just host-musl`, `mcp-musl`, `audit-musl` | static Linux binaries for the runtime image | rustup musl target + musl-gcc |
| `just image` / `just image-toolbox` | the Alpine image / the shipped image + jj; `just run-hardened` runs it | podman, all musl builds (including `gateway-musl`), network for the base image |
| `just console-image` / `just console-image-kiri` / `just console-images` | the console image: static MoonBit console + `build/ui` + curl; the full `limes-console:dev` adds kubectl and is the **unified local + K8s image**, the Kiri-slim `limes-console-kiri:dev` does not (optional local slim build); `console-images` builds both from one static console build (CI does this) | podman (or `PODMAN=docker`), `just moon-console-musl`, `just ui` |
| `just host-agent "..." [session] [workdir]` | one real session | a host build; optionally a real key |
| `just smoke-model` | one task against a real endpoint; skips without a key | `LIMES_API_KEY` + `LIMES_MODEL` |

`just check` and the crate test targets are offline and key-free. The console's loopback
smoke and golden contract harness are not inside `just check`; CI and release run
`just moon-console-smoke` and `just moon-console-golden` (`console/tests/run.sh --golden`).
To run a session offline, use a scripted model:
`LIMES_MOCK=/tmp/mock.txt LIMES_AGENT_COMPONENT=$PWD/build/components/limes-agent.component.wasm limes run "..."`.

## Changing the WIT contract

The contract is `kernel/wit-agent/world.wit` (`kernel/wit/world.wit` for the pure kernel
fixture). Change it in this order:

1. edit the WIT;
2. `just bindings` — wit-bindgen regenerates `kernel/gen-agent/` and
   `kernel/gen-agent-plan/`, then `scripts/gen-abi-shim.sh` re-applies the hand-written
   shims; `just kernel` builds both components. Its output ordering is not stable between
   runs, so reorder-only churn in `kernel/gen*` is expected: validate, do not chase the diff;
3. update the guest (`kernel/agent/agent.mbt`, `kernel/src/`);
4. implement the host side in `crates/host/src/`;
5. extend the tests (`tests/host_tests.sh`, crate test modules) and run `just check`;
6. update the docs (`docs/architecture.md`, `docs/development.md`, README) and, if the shape
   changed, add an ADR update rather than rewriting an old ADR.

`just check-imports` is the gate: the shipped agent component
must import **exactly the five typed capabilities** — `work` (execution, including pattern/hang
stops and streaming commands, and background tasks), `control`, `memory`, `llm`, `state`
(operator bounds and the meter) — and **zero WASI**. The expected list lives in that script.
Adding an import is a security decision, not plumbing: the list and the docs change together,
deliberately. Streaming was added inside `work` (`execute-stream`) without a sixth import.
**There is no typed `tools` import and none is planned:** it was rejected as not a clean design
([ADR 0029](docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)); the
constrained `limes-mcp` bridge is the call path and the five imports are final. Do not add a
`tools` interface to the WIT.

The contract is versioned: `kernel/wit-agent/world.wit` is `package limes:agent@0.3.0`. A change
that moves or removes a method is a version bump, and every prebuilt harness component must be
rebuilt against the new world. `0.3.0` added `execute-until`'s pattern list + hang window and
`execute-stream` with `exec-event` (five imports, `exec-result` unchanged); a component built
for `0.2.0` cannot be loaded by a `0.3.0` host, and `0.1.0` was already refused by `0.2.0`.
The streaming change is [ADR 0027](docs/adr/0027-streaming-observations-implemented.md).

## Hard invariants — never break these

- **Five typed imports, no WASI in every agent component.** The deployment rests on the guest
  being unable to spawn processes, open sockets or read the key. A harness is a policy over
  the same loop, never an extra capability: `crates/host/` loads `LIMES_HARNESSES` components with
  the same linker, and `work.spawn(kind=agent)` must name one of them.
- **No typed `tools` import; the constrained `limes-mcp` bridge is the call path.** The sixth
  import was rejected as not a clean design ([ADR 0029](docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)).
  Tool-first sessions (`shell: false`) permit only a `limes-mcp` invocation and reject
  metacharacters, arbitrary binaries and background shell work. Tool artifacts are served by
  the operator-managed `limes-toolhost` and registered through the console's MCP registry;
  the builder image (`limes:code-moonbit`) and `forge` grant (`LIMES_ALLOW_FORGE`, best-effort)
  are the build side. A model can now propose a tool explicitly through the console's
  `limes_control` MCP server (`tool.propose`, ADR 0033); this stays inside the same
  `limes-mcp` bridge, adds no import and never flips tool-first into a shell. Do not add a
  `tools` WIT interface or host MCP protocol implementation.
- **Model-proposed tools: explicit proposal, capability grants, and an operator-provisioned
  DB-free toolhost.** The model decides what to propose; the environment validates and the
  operator grants/denies capabilities (pure-compute tools auto-activate only under explicit
  operator policy — `session` scope by default, `LIMES_TOOL_AUTO_GLOBAL=1` allows `shared`).
  No auto-capture, capability-gap counter or implicit `reusable` flag; no auto-deopt, executor
  routing or workspace tools. The console remains the only `console.db` writer (schema v4:
  `tools`/`tool_builds`/`capability_grants`/append-only `control_events`); the toolhost reads
  the materialized `<home>/tools/active` directory (`serve --tools-dir`) and never touches the
  DB. `limes_control` and `limes_tool_*` are reserved; `x-limes-session-id` is sent only for
  the `limes_control` lease. The operator pre-provisions the toolhost once; unset
  `LIMES_TOOLHOST_URL` leaves active DB tools unserved (`served:false`). The operator
  **Proposals** view (v0.19.1) is a facts-and-capability UI over the same API (grant/reject/
  revoke only; no ranking, recommendation, auto-grant or automatic selection/injection). See
  [ADR 0033](docs/adr/0033-model-proposed-tool-sedimentation.md).
- **One root session per process; one human task is one agent boundary plus an optional
  sandbox.** No scheduler, no session multiplexer, no global budget shared across processes.
  Parallelism inside a task is the model's business. The invariant is that one host process
  owns one session directory and one root session — not that everything lives in one
  container: `local` (Tier 0) is one container, a deployment may add a sandbox
  container/Pod (`LIMES_SANDBOX=opensandbox`) or run the lightweight bwrap form, and a task
  never spans two hosts. Remote backends implement the `SandboxProvider` SPI; `LIMES_SANDBOX`
  accepts `local`, `auto` or `opensandbox` and anything else (including the removed `uds`) is
  a startup error.
- **The model owns `memory/transcript.json`** (the old `<session>/transcript.json` is a
  symlink kept for older readers). The host reads it fresh and writes back exactly what
  `memory.write` was given (atomic rename); it never re-serialises its own copy over the model's
  edits. It is memory, not evidence.
- **The provider key never enters the agent container.** It lives in the gateway sidecar, which
  runs no command and makes no decision.
- **The console holds no provider key, and only its launcher/setup spawn or name one.**
  `console/server`, `console/core` and `console/session` neither name a provider key nor spawn
  a process; `console/launcher` (launch preflight/argv) and `console/src` (setup reading the key
  file once, start's browser opener) are the only modules that do.
  `scripts/check-console-security.sh` is the source gate and runs in `just check`. `setup` writes
  `provider.key` (0600) in the config dir, outside `$LIMES_HOME` (0700 config dir); a launched
  agent gets the home read-only, never the key directory. P1b's **Git token** is a separate
  console-side secret (`LIMES_GIT_TOKEN`/`LIMES_GIT_TOKEN_FILE`/config-dir `git.token`): only
  `console/launcher/git.mbt` reads it, only into the `git` child env, never argv/logs/DB/
  sources/launch records/gateway/agent env, and errors are redacted; `LIMES_GIT_TOKEN[_FILE]`
  are filtered from every session child env. The console token is generated at
  `start`, printed once and never persisted. **Kiri is root-equivalent**, but its launcher
  profile passes `--user <LIMES_LAUNCHER_USER>` (verified on Kiri 0.3.3 with `1000:1000` and
  `0:0`; the default stays `1000:1000`); agents launched through it are still downweighted,
  not trusted. A local launch creates the console's usage-ledger directory and mounts it
  read-write at `/audit` in the **gateway** container only (never the agent), with
  `LIMES_AUDIT_FILE=/audit/<basename>` on the gateway. On the containerized local path
  `start` fixes the console's `LIMES_AUDIT_FILE=/state/audit/usage.jsonl` (a host
  `LIMES_AUDIT_FILE` is ignored, so the ledger stays under the state root); a hand-run
  `serve`, legacy host-CLI launch or K8s honours its env's `LIMES_AUDIT_FILE`. Inside
  `LIMES_HOME` only `<home>/audit` and its subdirectories are allowed; the home itself, its
  ancestors and every other in-home location (`sessions`, `ephemeral`, `human`, `workspaces`,
  `audit2`, ...) are refused, while a directory outside the home is allowed. K8s keeps its
  own `/audit` volume. When the host
  bootstrap runs as root on Linux it runs the console container as `0:0` and chowns
  `sessions/<id>` and `ephemeral/<id>` to `LIMES_LAUNCHER_USER`, and the audit directory plus
  an existing regular ledger to the image user `1000:1000`; a non-root bootstrap runs the
  console container as the host `uid:gid` with the socket group and does no chown, and a
  failed chown fails the start before any container runs.
- **The console server always runs in a container; single-host sessions go only through the
  socket launcher.** One image, `limes-console:dev` (`limes-console-kiri:dev` is an optional
  no-`kubectl` slim build), runs as the K8s Deployment (`LIMES_LAUNCHER=k8s`) and as the
  local console container (`LIMES_LAUNCHER=socket`, alias `kiri-socket`;
  `LIMES_LAUNCHER_PROFILE=kiri|docker|podman`). The console and every session's agent +
  gateway containers share `limes-console-net` (console alias `limes-console`); the gateway
  reaches the console at `http://limes-console:18991`; the operator-run toolhost is a
  container on that network (`http://limes-toolhost:19876/mcp`). `LIMES_LAUNCHER_HOST_HOME`
  is the daemon-visible state root and only workspaces under it are accepted. Soft stop for
  a socket session is Engine API `kill?signal=SIGUSR1` to the agent container (`limes` is
  PID 1); K8s stays 501; the legacy host-CLI `local` backend keeps `host.pid` + `SIGUSR1`.
  The host entry (`limes-console setup`/`start`/`down` on Linux, `tools/limes-launcher` on
  Windows) only bootstraps the container and never serves the console. The legacy
  host-CLI launcher and host-run `serve` stay for compatibility and tests, not as a
  deployment shape. The console container is root-equivalent through the mounted socket and
  its token is in the container environment; there is no TLS in the console process.
- **The console is single-operator.** One shared bearer token (`LIMES_CONSOLE_TOKEN`)
  authenticates every `/api/*` request (except the public `/api/health` probe);
  `LIMES_CONSOLE_TOKEN_USER` (default `operator`) labels the operator on owner and audit
  fields. There are no per-user identities, alternate authentication modes, or
  administrator-only endpoints; owner fields are attribution, not access control, and every
  session under the console's home is visible to the token holder. Quotas
  (`LIMES_MAX_SESSIONS_PER_OWNER`, `LIMES_MAX_SPEND_USD_PER_OWNER`) apply to that operator,
  and retention report/prune are available to the token holder.
- **Session files: the store lives in `console/launcher`; `console/server` writes no files; its only DB writes are project rows (`/api/projects`) and tool/build/grant/control-event rows (`/api/tool-proposals` and `/mcp`) through `console/db`; host file facts are host-owned; no host mounts.** Upload staging, source materialization, seed
  writes, snapshot blobs, repo clones, `project.md`, push staging and file-store helpers are
  written only by `console/launcher/files.mbt`, `human_files.mbt`, `artifact_manifest.mbt` and
  `git.mbt` under the state root; the launch/audit/file-fact/human-file **metadata** rows are written only by
  `console/db` (below). `console/server` streams upload bytes in and reads everything else
  out; its tool-plane artifact writes go through `console/launcher/tools.mbt` and its DB rows
  through `console/db`; no extra write allow-list exception and no *guest* import. **Host file facts** =
  `file_sessions`/`sources`/`artifacts` rows in `console.db` plus snapshot blobs under
  `<home>/files/<session>/artifacts/`, outside the agent-writable `sessions/<session>/`
  record: on the local socket path the agent's `/state` bind is read-only (it can read them,
  not modify them); on K8s both are on the console's own `/state` PVC, not on the shared
  claim, so the Pod does not see them. **Human files** (P1a) are a separate data class:
  `human_files` rows in `console.db` and bytes at `<home>/human/<session>/files/<relpath>` on
  the human channel (dirs `0755`, files `0644` so an agent running as a different uid under
  the root bootstrap can read them; read-only `/human/files/<relpath>` in the agent; K8s human
  claim `limes-human-channels`; not private/secret), written only by the console's attach for
  a running session, no overwrite/delete, no auto message, never a source. **Declared artifacts** come from the
  model-written optional `outputs/artifacts.json` manifest (model-authored input, tolerant
  parse; snapshot rows/bytes host-owned); `record_artifact` is a manifest, not an MCP tool or
  capability. **P1b repository sources** clone one repo into the seed root
  (`workspaces/<session>/` incl. `.git`; `.git` copied to the work copy and excluded from
  `workspace.diff`) and save one `sources` Git row (`url`/`ref`/40-hex `commit`) with
  `file_sessions.mode="repo"`; **Projects** are operator-authored `projects` rows and
  `project.md` on the human channel (not prompt-injected, not a DB blob); export is the
  `workspace.diff` attachment, and push is a person action (`HEAD:refs/heads/<branch>`, default
  `limes/<session>`, no force) from the ephemeral work copy — never the seed, diff or source
  row. No SSH, PR/`gh`, force push, zip bundle or live project checkout in P1b. Session records remain model-writable as
  before (the existing `meta.json`/`exec.jsonl` caveat). File sessions require
  `allow_shell: true`, granted by **explicit consent** (the person ticks **Run commands**;
  attaching files never ticks it and Create is blocked until they do; the API still refuses
  tool-first + sources) and the launcher grant is `fsRead: true`, `fsWrite = allow_shell`;
  sources are fixed at creation and are never injected into the model's prompt (Freehand — the
  agent reads them only through `work.execute`). Preview policy is safe by construction: UTF-8
  text as `text/plain; charset=utf-8` and raster images only; HTML/SVG as source text;
  everything else download-only with `Content-Disposition: attachment` and `nosniff`; no token
  in URLs, no symlink following, normalized workspace-relative paths. K8s file sources need the
  shared claim (`LIMES_LAUNCHER_STATE_PVC`, console `/state/workspaces` + `/state/ephemeral`,
  Pod `/work` from `workspaces/<session>`), and `GET /api/host` reports `{"files": <bool>,
  "host_bridge": null}` on K8s/remote — no host mounts and no live sync. (P2's local host
  bridge is the next invariant.) Retention prunes only
  `ephemeral/`; `DELETE` keeps the files (including human files and repo seeds) and DB rows;
  the eleven audit actions are launch/stop/message/attach/artifact_pin/artifact_download/
  `human_file`/`git_push`/`project_create`/`project_update`/`project_delete`
  ([ADR 0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md)).
- **Local host bridge (P2): local-only, person-picked, browser-orchestrated; the console stays
  read-only/no-spawn and never learns a host path.** ([ADR 0034](docs/adr/0034-local-host-bridge.md).)
  The bridge is a loopback HTTP service started by the **local host entry only**
  (`limes-console start`/`down` on Linux, `tools/limes-launcher up`/`down` on Windows; `bridge`
  is the host-owned subcommand/child); K8s, remote consoles and `serve` without bridge env
  report `host_bridge: null` and there is no K8s bridge manifest/Service/volume/new env. The
  bridge token/URL reach the console container only as `LIMES_HOST_BRIDGE_URL`/`_TOKEN` and
  are exposed only by authenticated `GET /api/host` as `host_bridge: {"url","token"}` — never
  in `/api/health`, `/api/tools`, errors, audit, DB rows, launch records, session env, URLs or
  logs; `console/server`/`core`/`session`/`db` never import an HTTP client for the bridge and
  never spawn it. **The browser calls the bridge directly**; the bridge never accepts a path
  from the browser (`POST /grants` refuses `path`/`root`/`folder`): **only the host-owned
  native picker** creates an opaque grant (Linux `zenity`/`kdialog` or
  `--picker`/`LIMES_HOST_BRIDGE_PICKER`; Windows PowerShell `FolderBrowserDialog`; `503` no
  picker, `409` one at a time). Snapshot walk skips VCS/build dirs and **secret patterns with
  no override**, never follows symlinks, lists skipped entries and enforces
  `LIMES_HOST_BRIDGE_MAX_FILES`/`_MAX_BYTES`/`_MAX_FILE_BYTES` (200 / 128 MiB / 32 MiB;
  `413` before a grant); manifest reads re-verify size/SHA-256 (`409` when changed since
  snapshot). Save-to-folder `plan`s, requires explicit confirmation for overwrites and
  changed-since-snapshot (a bridge-session snapshot-root fact only), preserves relative paths
  and refuses symlink/traversal targets. **Grants are in memory (max 64, oldest evicted); no
  folder path, grant or token enters `console.db`, audit or logs; `<home>/host-bridge.json`
  (`0600`) holds only `{pid,url,origins,started_at}`.** `console.db` stays schema v4 and there
  is no new audit action: snapshot uploads use the existing `attach` audit on create, artifact
  downloads use `artifact_download`, and bridge export writes are host-side and **not** console
  audit rows. Freehand: the host picker and local folder snapshot are a **person** action; no model
  tool, prompt, policy, auto-upload/auto-export/auto-overwrite or model-visible folder
  path/skipped secret/destination; **no host mounts, no live sync, no mid-session source
  change, no arbitrary path, no secret-include override, no Git via bridge, no zip, no
  persisted grants, no Windows CI picker test**
  ([limitations](docs/limitations.md#local-host-bridge-p2)).
- **Control-plane DB: SQLite WAL `console.db` is host-owned, single-replica, and local-FS only
  (ADR 0032 Phase 1).** Launches, `request_id` idempotency, quota/retention inputs, console
  audit and file-facts/human-file metadata live in `<home>/console.db`
  (`launches`/`console_audit` append-only triggers; `file_sessions` (`files`/`empty`/`repo`),
  `sources` (uploads or one Git row with `url`/`ref`/`commit`), `human_files`, `artifacts`,
  `projects`, and Phase 1 tool sedimentation's `tools`, `tool_builds`, `capability_grants`,
  `control_events` (append-only; separate from the eleven `console_audit` actions); `meta`;
  `user_version=4`; `artifacts.from` ∈ `outputs`/`pinned`/`declared`).
  `console/db` is the only package that calls SQLite, through
  `moonbit-community/sqlite3@0.2.5` (SQLite 3.49.1, native+wasm, Apache-2.0; transitive
  `moonbitlang/async`, declared 0.22.7 and resolved 0.22.11); the only DB writers are `console/db` (plus its one-time legacy
  importer), `console/launcher`/`console/core` (which call it), and `console/server` through
  `console/db` for project rows (`/api/projects`) and tool/build/grant/control-event rows
  (`/mcp`, `/api/tool-proposals`); the server writes no files (tool artifact files are written
  by `console/launcher/tools.mbt`); the toolhost never reads or writes `console.db`; with the
  community client there is no vendored SQLite C source to exclude from the scan, and
  `console/db/*` is still allow-listed for the `.imported` renames.
  The DB is `0600` under `<home>`, host-owned/outside the agent, and on K8s on the console's
  own `/state` PVC (not the shared claim). WAL must be verified on open with a clear error (no
  fallback); `synchronous=FULL`, `foreign_keys=ON`, `busy_timeout=5000`,
  `wal_autocheckpoint=1000`; no NFS/SMB/RWX; Windows/Kiri state root on a WSL ext4/Kiri volume
  (not DrvFs). One console replica; K8s single-node in Phase 1 (multi-node/HA is Phase 3
  Postgres). A v1/v2/v3 DB migrates to v4 on open inside one `BEGIN IMMEDIATE` transaction
  with rows preserved (v2 adds `human_files`/`artifacts.from='declared'`; v3 adds Git columns,
  `mode='repo'` and `projects`; v4 adds `tools`, `tool_builds`, `capability_grants` and
  `control_events`); a fresh DB ends at v4; an older console refuses a newer DB (no
  downgrade), so keep a pre-upgrade backup if the old binary may be needed. Legacy `launches.jsonl`,
  `console-audit.jsonl` and `files/<session>/{sources,artifacts}.json` are imported once and
  renamed `.imported`; new sessions never write them, and the importer still imports only
  `outputs`/`pinned` rows. Session records, `audit/usage.jsonl`, transcript, the human channel
  (`inbox.jsonl`, human files, `project.md`), repo seeds (`.git`), pushed remote branches,
  MCP registry/catalogs, config/keys (`git.token`) and tool artifact bytes under
  `<home>/tools/` stay files; tool/build/grant/control-event rows are in the DB (v4);
  `human_files` rows and human-channel bytes must be backed up/restored together,
  `projects`/Git rows and tool records are in the DB, and `git.token`/remote branches are
  separate; `session.db`/`usage.db` are Phase 2
  and Postgres is Phase 3
  ([ADR 0032](docs/adr/0032-sqlite-wal-control-plane-store.md)).
- **Spend evidence is the gateway's hash-chained `usage.jsonl`**, outside the sandbox's reach.
  `meta.json` is a display convenience; the transcript is the model's draft.
- **The host decides nothing about the task.** No per-command approval, fixed timeout or policy
  in the gateway; refusals belong in the environment (no credential, no route, a throwaway
  workspace). A host-side compactor that rewrites the model's memory is a bug.
- **The exec record (`exec.jsonl`) is the host's word, not proof against a hostile model.**
- **Freehand: the model decides the task; the environment supplies facts and bounds.** No
  planner, compactor, per-command approval, hidden prompt policy, automatic capture of model
  behaviour (for example "this command worked, make it a tool"), or auto-curated
  source/tool choice. Host records are host-owned facts; model-visible feedback (errors,
  limits, capability denials, validation results) is fact, not task policy. Every new
  capability, route, UI control, tool-plane change or ADR carries a **Freehand check** in
  its design/PR: what stays with the model, what the environment enforces, what is a fact
  versus policy, and what the model can see; a proposal that cannot state this is not
  ready. The durable file-I/O rules are in
  [ADR 0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md#freehand-check).

## Tests

- Shell suites live in `tests/<area>_tests.sh` and are invoked through `just` (`just check`
  runs them; a suite that is a documented entry point gets its own recipe — never
  `sh tests/x.sh`). They use the `ok` / `bad` / `check` helpers, count failures and exit
  non-zero; `tests/tmp.sh` and
  `tests/ports.sh` give temp dirs and free ports. A new suite must be wired into the `check`
  recipe in the justfile (the lead owns it — ask, don't edit it).
- Offline and deterministic: no model API, no network, no container. Scripted model via
  `LIMES_MOCK`; local mock servers (`tests/mock_llm.py`, `tests/mock_mcp.py`,
  `tests/mock_upstream.py`); fixtures built by `just kernel`.
- **CI and release job map (v0.19.3).** Tags run only `release.yml`; `ci.yml` runs on
  `main`/PR/dispatch with parallel `test`, `ui`, `integration`, `packaging`; `release.yml`
  runs `verify`, `artifacts`, `integration`, `publish` (`publish` needs the first three;
  nothing publishes until they pass). Coverage: full offline suite/MoonBit/shell/bwrap/
  security/docs/tool-loop in CI `test` + release `verify`; console smoke/golden in `test` +
  `verify`; UI bundle+wire in CI `ui` + release `artifacts`; Rust integration/edge/launcher
  in CI `integration`/`test` + release `integration`; images + container smoke in CI
  `packaging` (dev images) + release `publish` (`:release` images, via
  `just console-container-test`'s `CONSOLE_BIN`/`CONSOLE_IMAGE`/`SESSION_IMAGE` overrides;
  defaults unchanged). Dev-only images (`limes-toolhost:dev`, `limes:code-moonbit`), the
  Kiri-slim variant and `just bindings` run on main/PR CI only; a tag relies on main CI at
  the same commit for those. Branch/tag-protection required checks must use the new job
  names (`ci` no longer runs on tags). The Rust concurrency test's overlap margin is 2.5 s
  commands / 4.5 s ceiling (queued >5 s, overlapping ~3.1–3.3 s; property unchanged). Full
  maps: [docs/development.md](docs/development.md#ci-and-release-workflows) and
  [docs/verification.md](docs/verification.md).
- **Tool loop**: `tests/tool_artifact_tests.sh` (`just tool-test`) covers forge → manifest →
  digest → toolhost → MCP; `tests/tool_loop_tests.sh` (`just tool-loop-test`, in `just check`)
  walks the manual loop (session A builds/tests, operator registers/serves, hot-add, session B
  tool-first call, forge refusal, ledger line) **and** the Phase 1 model-proposed flow
  (pure-compute auto-activation → catalog → call through the gateway/toolhost, pending
  elevated permissions → operator grant → call, reject/revoke, session versus shared, and the
  no-`LIMES_TOOLHOST_URL` fact). `limes-toolhost` tests cover directory mode (`--tools-dir`
  routing, hot add/remove/replace, invalid/duplicate skip, wrong-name rejection, usage
  errors), `register` and the tool-contract; the console package tests cover registry hot
  reload, the control MCP path, operator API, catalog merge/per-session catalogs, reserved
  names and the gateway `session_header`; CI's `packaging` job smokes `limes-toolhost:dev` and
  `limes:code-moonbit` (the dev container has no container runtime). Tool artifacts and the
  tool plane are documented in [docs/mcp.md](docs/mcp.md#the-tool-loop-closed) and
  [docs/local-first.md](docs/local-first.md#tools-wasm-tool-artifacts); the decisions are
  [ADR 0029](docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md) and
  [ADR 0033](docs/adr/0033-model-proposed-tool-sedimentation.md).
- **Model-proposed tool sedimentation (ADR 0033 Phase 1)**: `console/db` tests cover schema
  v4, the v3→v4 migration (rows preserved; fresh DB ends at v4; newer version refused), the
  new tables/constraints (scope/session, one live name, unique `(name, version)`, one live
  grant), append-only `control_events`, tool/build/grant/event APIs, status transitions,
  counts and failure atomicity; `console/launcher/tools` tests cover path/symlink/manifest/
  digest validation, `permissions_empty`, quotas, candidate/active materialization, atomic
  replace, remove-on-revoke and rollback; server tests cover `POST /mcp` (auth, session
  header, disabled/unknown/error cases, JSON-RPC replies), the operator API statuses and
  control events, catalog merge, per-session catalogs, reserved names and `served`; gateway
  tests cover `session_header` (control lease only, external unchanged); toolhost tests cover
  directory mode; the UI's js package tests and `ui/test/wire.test.mjs` cover the **Proposals**
  view (view switching, lazy list, facts, grant/reject/revoke, served/unserved, errors/401,
  in-flight disable, drafts across refresh, Freehand copy/no auto-grant) and, since
  v0.19.2/v0.19.3, the Luna CSS Style API migration of every view: `styles_wbtest.mbt` (sheet,
  declarations, markers+atoms, variants), `styles_migration_wbtest.mbt` (+6 tests: full
  old-declaration manifest, helper→atom wiring for shared/shell/Files/Proposals and the P2
  `bridge_styles.mbt` helpers, state variants, purity), and wire assertions for the base layer (`index.html` 1,831 B, 11
  selectors, 39 declarations), exactly one `#luna-css` as the last `<head>` style (8,219 B,
  276 atomic rules, 19 media blocks at v0.19.3; the P2 panels add their rules to the same
  sheet), every rendered atom wired per view, marker-plus-atom classes across views, one
  unchanged sheet across view switching, no runtime-injected legacy style; **84** js tests
  and **1,297** wire assertions (v0.19.3: 73/1,131; P2 adds 11 bridge-helper tests and 166
  bridge wire assertions, the existing checks stay green)). The golden harness stays 43
  cases.
- **Local host bridge (P2)** (ADR 0034; v0.20.0): `console/src` tests (17 new; package
  72→89) cover the bridge command and protocol (in-process loopback server with fake picker
  dirs: health, CORS/Origin/Host/Bearer, picker cancel/`503`/concurrent `409`, walk with
  skip/secret rules and no override, symlinks/non-regular/unreadable, sorted POSIX paths +
  SHA-256 manifest, limits/`413`, path validation, grant operations/eviction, read
  re-verification/`409` changed-since-snapshot, `plan`, atomic write/overwrite
  confirmation/symlink refusal), the `bridge` CLI/help/state file, and the
  `start`/`down`/`--detach`/`--no-open` bootstrap (bridge spawn, env forwarded only when
  healthy, state-file wait, old-bridge replacement, bridge-failure "continue without
  bridge", `down` stops it/removes state even without the container); `console/core` tests
  (67 total; +7) cover both-or-neither `LIMES_HOST_BRIDGE_*` env, loopback URL, 64-hex
  token, variable-naming errors and token redaction; `console/server` tests (67 total; +1)
  cover `GET /api/host` (`host_bridge: null` and the `{url,token}` object, auth-before-404,
  never in `/api/health`); console package total **436** (src 89, server 67, core 67,
  launcher 132, session 41, db 40). The Node suite (`node --test
  tools/limes-launcher/test/*.test.mjs`, **114** tests in CI `test` + release `integration`)
  covers `bridge.test.mjs` (same protocol/walk/read/plan/write/changed-since-snapshot/
  traversal/limits with a fake picker + a real detached `bridge` child smoke) and
  `entry`/`args` (bridge spawn/health/rollback, env only when healthy, `down` without
  container, state file, PowerShell picker command construction/injection).
  `tests/host_bridge_tests.sh` (`just bridge-test`, **382** checks, in `just check`, so CI
  `test` + release `verify`) drives the built Linux bridge binary with a scripted
  `LIMES_HOST_BRIDGE_PICKER`; the container smoke asserts `host_bridge` non-null on local
  `start`, bridge `/health`, state file `0600`, `down` stops/removes, and `host_bridge: null`
  where no bridge. UI js tests cover the host-capability/skipped/changed-path/save-candidate/
  plan-warning/error helpers and P2 panel styles; the wire test's fake bridge covers Open a
  folder (pick/cancel/error/summary/confirm/uploads/cleanup/consent) and Save to folder
  (candidates/pick/plan warning/overwrite/changed/success/error, no-bridge facts) plus the
  existing assertions. No Windows CI runner: the Node bridge runs on Linux with a scripted
  picker; the PowerShell picker is unit-tested/injectable.
- **A session record has two readers** (Rust `crates/session` for the terminal, MoonBit
  `console/session` for the console). `tests/fixtures/sessions/` is the shared corpus: one
  session directory per semantic case plus a golden record, and both readers assert it, so a
  drift fails `just check`. Regenerate goldens only after deciding which reader is right
  ([ADR 0023](docs/adr/0023-two-readers-one-contract.md)).
- **Session file I/O** (ADR 0031, P0 + P0.1 + P1a + P1b; ADR 0032 for metadata): the console
  package tests cover the `console/launcher/files.mbt` store (path normalization, `FileLimits`,
  upload lifecycle, source validation/materialization/rollback, workspace tree/read/preview,
  diff, artifact snapshot/pin) and the **host-owned layout** (metadata rows in `console.db`
  `file_sessions`/`sources`/`artifacts`, snapshot blobs under `files/<session>/artifacts/`,
  never under the agent-writable `sessions/<session>/`; decoys in the session dir are ignored;
  the session record/launch record resolves the session first, and snapshotting requires the
  session record directory), the **P1a human-file helpers** (`human_files.mbt`: running
  session, staged-upload reuse, normalized nested names, conflict/count/total errors, `0755`
  human dirs/`0644` files (agent-readable; pre-existing dir mode preserved), DB-failure
  rollback, staging consumed only on success, no
  message/seed/workspace change, list order) and the **declared-manifest snapshot**
  (`artifact_manifest.mbt`: valid/invalid/oversize manifests, titles, duplicates,
  missing/symlink/outside paths, manifest excluded, declared-under-`outputs/` replacement,
  declared-elsewhere addition, same-sha id reuse/updates, changed-sha replacement, history,
  per-file/count limits, transactional rows) and the `console/server` routes/handlers
  (auth/405, streamed upload past the 64 KiB JSON cap, create-with-sources grant refusal and
  rollback, sources/workspace/diff/artifacts, `/api/host`, audit rows in `console_audit`,
  `console.db` path text in errors, and the P1a `/human-files` GET/POST statuses, K8s
  human-claim 501 and `human_file` audit rule); the UI wire/unit tests cover the file controls,
  **explicit shell consent** (attaching files never ticks/locks **Run commands**; Create is
  disabled and Ctrl/⌘+Enter refused until ticked; removing the last file resets it; the
  request is never sent without the tick), the composer **Attach file** flow/`#human-files`
  list, and the declared label/title; the K8s manifest's workspace volume is tested with and
  without `state_pvc`, with deploy parity covering the console mounts. The container smoke's
  **files phase** (`tests/console_container_tests.sh`, CI Docker only) uploads a file, starts a
  shell session with `sources`, attaches a human file and waits for the mock agent to read
  `/human/files/human-note.txt` and declare `outputs/report.md`; it checks the seed,
  `console.db` rows (including `human_files`), the host human file and snapshot blobs (and no
  legacy JSON in `sessions/<id>/`), the `outputs/`/declared artifacts, pin, preview,
  traversal, `human_file` audit and the tool-first refusal. **P1b coverage**: launcher tests
  for token resolution/redaction/env filtering, URL/ref/branch validation, clone
  (branch/tag shallow vs commit full), seed cap/rollback, push (defaults/no changes/no
  force/failure) and project materialization/`project.md`; server tests for Git/project create
  extensions, `/api/projects` CRUD, `/export/patch` (404 pre-write vs 200 empty for a
  finished no-change session; `/diff` empty there too), `/push` statuses (no-change 409
  creates no remote branch) and all eleven audit actions; UI tests for Repository/Project
  modes and consent/mixing, the Projects view, the Git source row, Download patch, Push
  branch and the project tag button; the container smoke adds the bare-repo fixture, repo
  session, patch export, no-changes empty diff/patch and 409/no-branch push, push to the
  bare remote, project session
  with `project.md`, DB v4 and `git_push`/`project_*` audit. The 43-case golden harness stays
  43 cases (human files, Projects, Git and push/patch are not golden cases; `project_id` is
  omitted when absent so existing transcripts stay identical; the tool-first
  `launcher/local_create_idempotent` case keeps `fsWrite: false`). The file limits are the nine
  `LIMES_MAX_*`/`LIMES_UPLOAD_TTL_SECONDS` variables read by `FileLimits` (forwarded by
  `start`; read from env by `serve`/K8s; the Windows launcher does not forward them yet);
  human files share the source limits; the manifest has a fixed 256 KiB cap; Git adds URL
  1–2048, ref/branch 200, project name 1–100, instructions 16,384 bytes and 120 s clone/push
  timeouts; `git` is in the console image.
- **SQLite control-plane store** (ADR 0032 Phase 1 + P1a/P1b schema v2/v3 + Phase 1 tool
  sedimentation schema v4, plus the SQLite client change): `console/db` tests (run through
  `moonbit-community/sqlite3@0.2.5`) cover schema v1/v2/v3/v4/`user_version`, the `meta` flag,
  WAL verification/refusal error, append-only triggers, launch append/current/all/find-by-
  `request_id`/log ordering (stop-copy repeats, newest row), audit append/list, transactional
  `file_sessions`/`sources`/`artifacts` save/list/delete/get, `human_files` insert/list/get/
  duplicates, `projects` CRUD/order/update timestamps, Git rows/`mode='repo'` validation, the
  v1→v2 migration (rows preserved, `artifacts.from` accepts `declared`), the v2→v3 migration
  (Git columns, `mode='repo'`, `projects`), the v3→v4 migration (`tools`, `tool_builds`,
  `capability_grants`, `control_events`; rows preserved; fresh DB ends at v4; newer version
  refused), the tool/build/grant/control-event APIs and their status/constraint checks, and
  the one-time legacy import (torn/malformed skipped, `.imported` rename/warning, flag
  prevents re-import, fresh DB sets flag, failure leaves it unmarked, importer never creates
  `declared` rows). Caller/server tests cover DB-backed audit/launches/file facts/human files,
  rollback/retry, `console.db` error text; the golden harness reads `launches`/`console_audit`
  through the DB (43 cases, DB-backed store diffs); the container smoke asserts `console.db`
  exists at `0600` with WAL active, rows present (including `human_files`, `projects`,
  `mode='repo'` and Git source rows), no legacy JSON written for new sessions, snapshots still
  under `files/<id>/artifacts/` (including the declared artifact), and `down` leaving DB +
  human-file bytes + repo seed + snapshots; `just moon-console-musl` builds the 7,454,320-byte
  static binary (`not a dynamic executable`) against `moonbit-community/sqlite3`; the link
  emits `libffi.a(sqlite3.o): unixDlOpen: Using 'dlopen' in statically linked applications…`
  (extension loading compiled in but unreachable through the public API) plus the
  pre-existing MoonBit core `statx`/`getaddrinfo` warnings; the old
  `SQLITE_DQS=0`/`SQLITE_OMIT_LOAD_EXTENSION` compile flags are gone; deploy parity covers the console's own
  `limes-console-state` volume and the shared-claim mounts, and the manifests/README pin
  `console.db` to the own PVC (not the shared claim) and human-file bytes to the human claim.
- Rust unit tests live in each crate; integration tests in `crates/host/tests/`. The UI wire
  test (`just ui-test`, node + jsdom) runs in CI's `ui` job and release's `artifacts` job,
  not `just check`; `just smoke-model` is the only path that touches a real key — never make
  a test require one.
- MoonBit tests live next to the code in `*_test.mbt` (blackbox: the package's public API) and
  `*_wbtest.mbt` (whitebox: the package's private members) and run with `moon test`. The
  MoonBit side is six modules, each declaring its backend in `moon.mod` with
  `preferred_target`: `kernel/` (wasm), `gateway/` (native), `ui/` (js), `console/`
  (native; packages `src`, `server`, `core`, `launcher`, `session`, `db`), `edge/` (native,
  optional) and `forge/` (native, the tool artifact builder). The root `moon.work`
  names all six, so one `moon test` runs every backend (each module's `preferred_target` picks
  its own) and writes one root `_build/`; `just moon-test` is that one command,
  `just moon-check` is `moon check --deny-warn` for the same workspace, and `just check` runs
  both before the shell suites so a broken module fails first. A fresh checkout needs network
  once for the UI's pre-1.0 dependencies (needs node) and the gateway needs a C toolchain;
  `console/` resolves MoonBack and `moonbitlang/x` from the registry. The gateway's 41 tests
  live in `gateway/src/*_wbtest.mbt` (config, auth/tags, route, ledger, MCP), split out of
  `main.mbt` so the implementation file stays implementation. The HTTPS loopback smoke
  `gateway/tests/tls_smoke.sh` (python3 + openssl + curl, no network) runs in `just check` and
  `just gateway-test`; it catches the TLS dlopen/loader mismatch the old static build hid.
  The console's package tests run in `just moon-test` (or `just console-test` for the console
  packages only); its outer contract is tested by the black-box harness in `console/tests/`
  (43 cases over real loopback with fake runtimes, candidate-only golden mode against
  `console/tests/golden/`: `just moon-console-golden` / `console/tests/run.sh --golden`; the
  manifest records each case's `recordedFrom` provenance, and new or intentionally changed
  cases are recorded from the candidate with `run.sh --record-golden --case/--group`,
  [ADR 0024](docs/adr/0024-candidate-recorded-goldens.md)), the
  loopback smoke (`just moon-console-smoke`), and the source gate
  `scripts/check-console-security.sh` (in `just check`). CI and release run the smoke and
  golden suite; neither is in `just check`. CI's `packaging` job and release's `publish` job
  run the containerized-console smoke (`just console-container-test`, i.e.
  `tests/console_container_tests.sh`, Docker only; not in `just check`): CI uses the dev
  images (`limes:dev` and `limes-console:dev`), release points it at the `:release` images it
  just built via `CONSOLE_IMAGE`/`SESSION_IMAGE`; it runs `limes-console setup`/`start --detach`,
  checks the container's labels/env/mounts/network, creates and deletes a session through the
  API, and removes the console with `down`; soft stop is exercised against a host mock LLM
  (`CONSOLE_CONTAINER_TESTS_REQUIRE=1`, so the step cannot skip). The console package
  tests cover the socket launcher's Engine-API argv, profiles, `kill SIGUSR1` soft stop and
  the bootstrap's container argv/env/user rules with fake exchanges.
  `console/tests/README.md` is the harness manual.
  Formatting is gated: `just moon-fmt-check` runs in `just check` (and CI), scoped to
  first-party sources; generated `kernel/gen*`, vendored `kernel/async-core` and the
  `kernel/interface` / `kernel/world` bindings are excluded. The canonical form was applied
  in one migration commit, so the check is whitespace-only from now on.
  Public interfaces are gated too: the eighteen first-party `pkg.generated.mbti` files are
  tracked (each console package tracks its own), `just moon-info-check` runs in `just check`
  and fails when they drift from the sources, and `just moon-info-update` refreshes them after
  an intentional API change.

## Documentation

- Docs are indexed in README's **Documentation** table; a new `docs/*.md` page needs a row.
  (`docs/adr/` is exempt: the ADR row is enough.)
- Gateway build/TLS notes: [gateway/README.md](gateway/README.md) records the two artifacts,
  the libc/OpenSSL constraint and the offline HTTPS smoke.
- Console docs: [docs/local-first.md](docs/local-first.md) is the operator guide (build,
  containerized `setup`/`start`/`down`, `serve`, flags, config/key, socket, mounts, MCP recipe,
  troubleshooting, limits); [docs/kiri-local.md](docs/kiri-local.md) is the Windows/Kiri host
  entry; [console/README.md](console/README.md) is the module map and contract;
  [console/tests/README.md](console/tests/README.md) is the harness manual;
  [console/src/cli.mbt](console/src/cli.mbt) help text is the CLI contract; ADR 0010 records the
  MoonBit rewrite, [ADR 0011](docs/adr/0011-single-operator-console.md) the single-operator
  console, [ADR 0012](docs/adr/0012-kiri-socket-first.md) the Kiri socket origin and
  [ADR 0030](docs/adr/0030-containerized-console-and-socket-launcher.md) the unified
  containerized console + socket launcher (ADR 0006/0010/0012 update blocks keep the earlier
  history).
- Session file I/O (P0/P0.1/P1a/P1b, 2026-12-21): [docs/local-first.md](docs/local-first.md#files-and-outputs)
  is the operator guide (attach flow with explicit **Run commands** consent, Git repository
  sources + token setup, Projects/`project.md`, P1a human files on `/human/files`, declared
  artifacts via `outputs/artifacts.json`, patch export, person-initiated push, host-owned
  facts, `outputs/`/Keep, views, safe previews, limits, storage, shell requirement, K8s
  shared/human claims, `/api/host`); [docs/operations.md](docs/operations.md#session-files-and-outputs)
  has the state-root layout, Git sources/Projects/`human_files`, eleven audit actions, token
  setup, K8s prerequisites, backup/growth and deletion;
  [docs/architecture.md](docs/architecture.md#session-files-sources-workspace-artifacts) has
  the write-ownership, human-channel, repo-mode and declared-manifest model;
  [docs/limitations.md](docs/limitations.md) has what P0/P0.1/P1a/P1b do not cover;
  [ADR 0031](docs/adr/0031-session-file-io-sources-workspace-artifacts.md) is accepted (P0.1,
  P1a, P1b and P2 update blocks + durable **Freehand check**; P3 connectors and PR/SSH/force/
  zip remain future); [k8s/README.md](k8s/README.md) has the claim/mount detail (host facts on
  the console's own PVC; human files/`project.md` on the human claim; repo seeds on the shared
  claim; console image git + token secret; `host_bridge: null`) and
  [tools/limes-launcher/README.md](tools/limes-launcher/README.md) documents the Windows P2
  bridge child, lifecycle/state file, PowerShell picker and its limit-forwarding gap.
- Local host bridge (P2, 2026-12-22; v0.20.0):
  [docs/local-first.md](docs/local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder)
  is the operator guide (Open a folder… flow/summary/skipped/confirm/upload/consent, Save to
  folder… candidates/plan/overwrite/changed-since-snapshot, native picker
  `zenity`/`kdialog`/`LIMES_HOST_BRIDGE_PICKER`/PowerShell, skip/secret rules, SHA-256
  re-verification, limits, bridge env, K8s `null`); [docs/operations.md](docs/operations.md#local-host-bridge)
  is the service view (lifecycle/state file/pid/`down`, env/config, no DB/audit rows,
  troubleshooting 503/409, K8s `null`); [docs/architecture.md](docs/architecture.md#session-files-sources-workspace-artifacts)
  has the browser-orchestrated/read-only-console/no-mount model;
  [docs/development.md](docs/development.md#local-host-bridge-development-p2) has the file map
  and how to run bridge tests/picker; [docs/limitations.md](docs/limitations.md#local-host-bridge-p2)
  has the P2 limits; [docs/verification.md](docs/verification.md#the-local-host-bridge-p2) has
  the coverage; [docs/releases/v0.20.0.md](docs/releases/v0.20.0.md) is the release notes;
  [ADR 0034](docs/adr/0034-local-host-bridge.md) is the contract (protocol, picker, limits,
  grants, plan/write, Freehand check);
  [console/README.md](console/README.md), [ui/README.md](ui/README.md) and
  [tools/limes-launcher/README.md](tools/limes-launcher/README.md) document the host/UI pieces.
- `just docs-check` gates links, page indexing, ADR headers, README version and aggregate
  counts (`EXPECTED_CHECKS=1825`/`EXPECTED_MOON_TESTS=698`); P2 update note: ADR 0034 is the
  34th ADR and ADR 0031 carries the P2 update block. v0.20.0 is built on **v0.19.3** (tags
  run only `release.yml`; all views on the Luna CSS Style API; the P2 panels are
  `ui/src/bridge_styles.mbt`). v0.20.0 counts: **1825** shell checks (v0.19.3's 1441 + 382
  bridge-test + 2 deploy; deploy 122, tool-loop 289), **252** Rust tests, **698** MoonBit tests
  (wasm 116 / js **84** / native **498**; v0.19.3: 116/73/473; console **436** = src 89,
  server 67, core 67, launcher 132, session 41, db 40), **84** UI js tests, **1,297** wire
  assertions, **114** Node bridge/launcher tests, golden **43/43**, **34** ADRs; `build/ui/app.js`
  **1,423,796 B**; version **0.20.0**.
- SQLite control-plane store (Phase 1 + P1a/P1b schema v2/v3 + Phase 1 tool sedimentation
  schema v4, 2026-12-21): [docs/local-first.md](docs/local-first.md#console-state-store-sqlite-wal)
  and [docs/operations.md](docs/operations.md#console-state-store-sqlite-wal) are the operator
  guides (`console.db` tables, schema v4/migration, WAL/SHM, local-FS requirement, legacy
  import/`.imported`, backups/restore with the human channel, repo seeds and `<home>/tools/`,
  single replica, K8s own PVC, Windows/Kiri volume); [docs/architecture.md](docs/architecture.md#storage-and-trust-domains-sqlite-wal-plus-files)
  has the per-trust-domain model and ownership; [docs/limitations.md](docs/limitations.md) has
  the Phase 1/P1a/P1b/tool-sedimentation scope/limits;
  [ADR 0032](docs/adr/0032-sqlite-wal-control-plane-store.md) is accepted (schema v2/v3/v4 and
  SQLite-client updates; Phase 2 `session.db`/`usage.db`, Phase 3 Postgres pending);
  [k8s/README.md](k8s/README.md) has the K8s PVC/backup/toolhost detail (console PVC + human
  claim + shared claim + optional toolhost example).
- Model-proposed tools (Phase 1, 2026-12-22): [docs/mcp.md](docs/mcp.md#model-proposed-tools-adr-0033-phase-1)
  is the protocol/operator reference (`limes_control`/`tool.propose`, validation/limits,
  candidate/active layout, auto/pending, `/api/tool-proposals` grant/reject/revoke, toolhost
  `--tools-dir` and per-tool URLs, per-session catalogs, reserved names, env, gateway
  `session_header`, control events and Freehand check);
  [docs/local-first.md](docs/local-first.md#tools-wasm-tool-artifacts) and
  [docs/operations.md](docs/operations.md#the-wasm-tool-loop-build-serve-register-call) are the
  operator recipes (build, propose, grant, one-time toolhost provisioning, call);
  [docs/architecture.md](docs/architecture.md#mcp-tool-capability-after-the-proxy) has the
  trust/write model; [docs/limitations.md](docs/limitations.md) has the Phase 1 limits;
  [docs/verification.md](docs/verification.md) has the test coverage;
  [ADR 0033](docs/adr/0033-model-proposed-tool-sedimentation.md) is the Phase 1 contract
  (updates [ADR 0029](docs/adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md) and
  [ADR 0032](docs/adr/0032-sqlite-wal-control-plane-store.md)).
- ADRs live in `docs/adr/NNNN-slug.md` and carry `Status:` and `Date:` lines. They record a
  decision at a date: do not rewrite their history or update their numbers — add an update
  block or a new ADR.
- **Do not sprinkle counts.** The aggregate `just check` total is published in README,
  `docs/verification.md` and `EXPECTED_CHECKS` in `scripts/check-docs.sh` — bump them together.
  The MoonBit test total is its own number: it is published in README and `EXPECTED_MOON_TESTS`
  in the same script, and the prose carries a `%%MOON_TESTS%%` placeholder until it is measured
  (a leftover placeholder fails the docs check). Per-suite counts are not published in prose at
  all: the suites print their own `ok` lines, and a number in a paragraph rots faster than the
  total. The version in README must match `crates/host/Cargo.toml` and the component's version line;
  `check-docs.sh` fails otherwise. When tests are added or removed (as in the console
  cutover), re-measure and bump README, `docs/verification.md` and both `EXPECTED_*` constants
  together.
- Run `just docs-check`: relative links, page indexing,
  ADR headers, stale aggregate and MoonBit test counts (including a leftover
  `%%MOON_TESTS%%` placeholder). Fix the docs, don't weaken the check.
- Claims must be measurable: benchmark numbers come from `bench/`, and what is unsolved is
  stated in [docs/limitations.md](docs/limitations.md), not implied to be fixed.
