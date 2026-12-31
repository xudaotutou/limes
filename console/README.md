# limes-console (MoonBit)

The Limes control plane, written in MoonBit on [MoonBack 0.9.0](https://github.com/moonbitlang/moonback) and
`moonbitlang/x`. It replaced the earlier Rust console, which was the behaviour oracle during the port and has
since been removed. The Rust host, `crates/session` and the gateway remain; the gateway is still its own
MoonBit module (now two dynamic artifacts — see [gateway/README.md](../gateway/README.md)).

Person guide: [docs/local-first.md](../docs/local-first.md) (build, `limes-console setup` / `start` /
`serve`, flags, config/secret locations, runtime notes, troubleshooting and limits). Decision record:
[ADR 0010](../docs/adr/0010-moonbit-console.md); person registries, secret store, skills and console-managed
toolhost: [ADR 0035](../docs/adr/0035-person-console-registries-and-toolhost.md); storage layers (core off
`console/db` and filesystem-free, the audit/catalog/secret-read ports, layer gate, console
continuation, toolhost durable state, the `console/durable` read model + file adapters +
`GET /api/sessions/{id}/journal`, the wave-5 full secret store + tool artifact store in
`console/durable`, and the `console/repo` repository layer):
[ADR 0037](../docs/adr/0037-durable-and-sqlite-layers.md).

## Status

Feature-complete: the API (P0/P0.1/P1a/P1b file surface, Projects, patch export and person push, Phase 1
model-proposed tool control, the read-only durable-facts route `GET /api/sessions/{id}/journal`, and the
ADR 0035 person APIs for providers, MCP servers, write-only secrets, Git-imported skills and the toolhost),
the SQLite WAL store (schema v7; v7 adds the ADR 0037 Phase 4 transactional outbox) behind the
`console/repo` repository layer, the two-projection derived-projection outbox facts and person-triggered reconciler
(`GET,HEAD /api/outbox`, `POST /api/outbox/reconcile`; **MCP catalogs and tool active dirs**; Phase 4a/4b), production
`console/core` off `console/db` and filesystem-free (ports installed at composition; the durable file
adapters — including the full console secret store and the tool artifact store from wave 5 — live in
`console/durable`), the containerized
`setup`/`start`/`down` bootstrap with the **P2 local host bridge** and a **console-managed local
`limes-toolhost` container**, env-driven `serve` and the golden contract. `just console*` and the console Containerfiles build this module; the image carries `git` for P1b (a
console control-plane dependency, never an agent tool). The P2 bridge is host-side: the console only
validates/redacts `LIMES_HOST_BRIDGE_URL`/`_TOKEN` and reports `host_bridge` at `GET /api/host`; it never
calls or spawns it or learns a folder path (see [Local host bridge (P2)](#local-host-bridge-p2)).

The 43-case contract runs against a checked-in golden store: **all 43 cases are candidate-recorded** as of
ADR 0035 (the 18 originally oracle-captured and 25 candidate-recorded cases were re-recorded from the MoonBit
candidate; the store holds 0 oracle captures), and `--strict-runtime-protocol` passes 43/43 with 0 advisory
diffs. The manifest records each case's `recordedFrom`; `--record-golden` (explicit case selection) records
new or changed cases from the candidate ([ADR 0024](../docs/adr/0024-candidate-recorded-goldens.md)). Nothing
depends on the Rust console.

| package | owns | state |
|---|---|---|
| `console/src/` | executable: CLI/help (`cli.mbt`), path/config/UI rules (`paths.mbt`), host `setup`/`start`/`down` (no `provider.key`; creates the secret dir; mounts `/config/secrets`; `down` best-effort stops the owned `limes-toolhost`), banner, listener, signals, env-driven `serve`; **P2 bridge** (`bridge.mbt`) and lifecycle | complete |
| `console/server/` | **only package importing MoonBack**: adapter, routing, middleware, static files, bounded bodies, JSON responses; file handlers (`files.mbt`: upload streaming, sources/workspace/diff/artifacts, P1a `/human-files`, P1b `/export/patch`/`/push`, `/api/host`) and `projects.mbt` (`/api/projects`); `/mcp` (`tool.propose`), `/api/tool-proposals`, the schema-v6 audit read API `GET,HEAD /api/audit` (`audit.mbt`, which also installs the repository-backed audit sink for core's port), and the read-only durable-facts route `GET /api/sessions/{id}/journal` (`durable_facts.mbt`); the ADR 0037 Phase 4 derived-projection outbox facts (`GET,HEAD /api/outbox`) and strictly person-triggered reconciler (`POST /api/outbox/reconcile`) with the startup explicit-boundary refresh and unresolved-row warning (`outbox.mbt`; bounded/idempotent host-owned MCP catalog materialization and tool active-dir sync for `refresh_mcp_catalogs`/`sync_tool_active`, no audit row, no model route, no toolhost start/stop, no background/automatic reconciler); ADR 0035 person APIs (`registries.mbt`: `/api/providers`, `/api/mcp-servers`, `/api/secrets`, `/api/skills`, `/api/toolhost`; `GET,PUT /api/sessions/{id}/provider`); `mcp_registry.mbt` loads repository records and maps them to core `ProviderRecord`/`McpServerRecord`/`ActiveToolRecord`, materializes derived catalogs at explicit boundaries (including startup) when the effective control signature changed **or** an open `refresh_mcp_catalogs` outbox row exists, marking open rows done/failed through `console/repo` (signature advances only after success; a partial global/session write is possible and catalogs are non-authoritative), and (wave 6) adds `load_active_tool_specs`/`sync_tool_active_dirs`/`refresh_tool_active_dirs` for the derived `<home>/tools/active/` projection (full idempotent sync marked through `console/repo`, run at startup before the existing lazy toolhost rule, after activation/auto-activation and after DB-first revoke) plus the package-level process-local `tool_active_lock`; `tool_control.mbt` reads candidates through durable for grant, acquires `tool_active_lock` before the pending/live status check for grant/auto/revoke, pre-materializes before DB, rolls a failed DB activation back from the DB active set (other active tools preserved, pending orphan removed; no blind remove-by-name), runs the post-commit sync and revokes DB-first (concurrent second grant → one 200, one 409; old pre-DB `remove_active_tool` gone; stale-dir residual risk if removal keeps failing); composition root (`build_state` installs the audit sink, the durable MCP catalog sink and the durable secret read port; retention handlers use `@durable`; spend quota composes `@durable.read_usage_ledger` + `@core.sum_spend_text` and MCP code keeps calling core/`secret_*` through the installed ports; wave 5 calls `@durable` for secret write/delete/`is_secret_id` and the tool artifact store/`tools_active_nonempty`; wave 6 calls `@durable` for `read_tool_candidate_artifact`/`sync_active_tools`); reads from launcher/`repo`/`durable`, streams bytes into launcher, writes no files; DB rows via `console/repo` (outbox transitions too; enqueue is private to `console/db` in the fact's transaction), tool-artifact/secret-store writes via `console/durable/{tools,secrets}.mbt`, skill/toolhost work via `console/launcher/{skills,toolhost}.mbt`, retention sweep/catalog writes via `console/durable/{retention,mcp_catalog}.mbt`; never calls/spawns the P2 bridge or learns a path | complete |
| `console/core/` | config (incl. `LIMES_PERSON_LABEL`, `LIMES_CONSOLE_SECRETS_DIR`, `LIMES_TOOLHOST_*`, `LIMES_TOOL_*`; P2 `LIMES_HOST_BRIDGE_URL`/`_TOKEN` both-or-neither/loopback/64-hex validation, redacted Debug), ids, token auth, console audit (25 actions with optional schema-v6 `detail`, through the composition-installed `ConsoleAuditSink` port — **no `console/db` import and no filesystem I/O in production**), pure quota sum (`sum_spend`/`sum_spend_text`), pure `secret_id_is_valid`, the composition-installed `McpCatalogSink` (catalog shape/enable rule/session-id validation/rewrite set; no-sink failure) and `SecretReadPort` (read/health; no-port failure), provider/MCP control over core records + the secret store, effective control/catalog helpers; the file adapters (retention, usage-ledger read, catalog writes, the full secret store and the tool artifact store) live in `console/durable` | complete |
| `console/launcher/` | socket launcher (Engine API over a Unix socket; `kiri`/`docker`/`podman` profiles) + soft stop, **person-triggered continuation** (`continue_session` → `SessionSpec.resume` → `--resume`; K8s/local refuse), legacy host-CLI profiles, K8s, launch records/file-facts metadata (via `console/repo`, **0** direct `@db`), labels, probes, image policy, key passing; **remaining main file store** (`files.mbt` incl. `artifact_manifest.mbt`), **human files** (`human_files.mbt`), **P1b Git** (`git.mbt`), **Git-imported skills** (`skills.mbt`: clone, `SKILL.md` validation, safe copy, enable/disable via hidden `.disabled-<name>`, rollback-safe multi-skill import, staged atomic delete, manifest digest) and **managed local toolhost** (`toolhost.mbt`: inspect/start/stop/restart the owned `limes-toolhost` container, labels, external/unsupported modes, `<home>/tools/state:/state` rw + `LIMES_TOOLHOST_STATE=/state/idempotency.json`, launcher-user/keep-id ownership, reuse only when the durable config matches); wave 5 moved the tool artifact store and the console secret store to `console/durable/{tools,secrets}.mbt`, so this package has no `tools.mbt`/`secrets.mbt` and imports durable test-only (`tools_active_nonempty`) | complete |
| `console/session/` | session reader: meta, transcript, timeline, tasks, exec, human channel, soft stop | complete |
| `console/db/` | SQLite adapter: SQLite via `moonbit-community/sqlite3@0.2.5` (Apache-2.0; SQLite 3.49.1; native+wasm; transitive `moonbitlang/async` 0.22.7→0.22.11), schema v1–v7 + migrations, one-time legacy importer, launches/audit/file-facts/`human_files`/`artifacts`/`projects` APIs, `tools`/`tool_builds`/`capability_grants`/`control_events` (`tools.mbt`), the ADR 0035 registry APIs (`registry.mbt`: providers, MCP servers, skills, secret metadata, toolhost) and the schema-v7 outbox (`outbox.mbt`: table/enqueue inside the fact's transaction for six MCP/tool/toolhost facts — the four MCP/toolhost mutations enqueue one `refresh_mcp_catalogs` row, `activate_tool`/`revoke_tool` enqueue `refresh_mcp_catalogs` + `sync_tool_active` in one transaction, a failing insert rolls the fact and both rows back; conservative for upserts/allowlist re-sets/toolhost saves even when values are unchanged; missing deletes/rolled-back transactions enqueue nothing — list/filter/count/mark, bounded factual `last_error` in code units; never a secret/credential/value/argv); only SQLite caller; statically linked | complete |
| `console/repo/` | ADR 0037 Phase 3 repository layer: domain records and persistence functions over `console/db` — `files.mbt` (`SourceRecord`, `ArtifactRecord`), `human_files.mbt` (`HumanFileRecord`), `git.mbt`, `projects.mbt` (`ProjectRecord`), `records.mbt` (launch JSON), `audit.mbt` (`AuditEventRecord`/`AuditPageRecord`, `audit_sink()`), `registry.mbt` (`ProviderEntry`, `McpServerEntry`, `SecretRecord`, `ToolhostRecord`), `skills.mbt` (`SkillRecord`), `tools.mbt` (`ToolRecord`/`ToolBuildRecord`/`GrantRecord`/`ControlEventRecord`), `discovery.mbt`, `loaders.mbt`, `outbox.mbt` (`OutboxEntry`/`OutboxCounts`, outbox read/mark/count use cases + `refresh_mcp_catalogs`/`mcp/catalogs` and `sync_tool_active`/`tools/active` constants; no public enqueue API), marker `repo.mbt`; `audit_sink()` backs core's audit port; row mapping private to repo/db; no task policy/spawn/file-writes/secrets (only persistence guards + outbox read/mark); server/launcher call it (**0** direct `@db`; was 131/28) | complete (3 outbox tests in `outbox_wbtest.mbt`: constants/mapping/filtering/counts, mark-by-id, and tool two-row/per-action mark isolation; the rest covered through server/launcher/db tests) |
| `console/durable/` | ADR 0037 Phase 2 read-only facts model + Phase 3 core-filesystem closure file adapters: `sha256.mbt`/`journal.mbt` read host `journal.jsonl` / `checkpoints/latest.json` / `memory/transcript.json` — tolerant parse, SHA-256 chain (`verified`/`broken`/`absent`/`unreadable`), summary/unknown/waits/task counts, checkpoint `verified`/`stale`/`missing`/`invalid` (lagging stays verified + `events_after_checkpoint`; ahead is stale), newest 200 events with summary/checkpoint over all, warnings; no writes/repair/replay/advice; serves `GET /api/sessions/{id}/journal` via `console/server/durable_facts.mbt`; `retention.mbt` (moved sweep over `ephemeral/` only), `usage_ledger.mbt` (usage-ledger read), `mcp_catalog.mbt` (`<home>/mcp` catalog writes + raw session-id list; `mcp_catalog_sink()`; outbox-backed from wave 4 — the server materializes when the signature changed or an open outbox row exists and its reconciler retries those projections), `secrets.mbt` (the sole console secret store: read/health plus wave-5 write/delete via `@afs`/`x/fs`), `tools.mbt` (wave-5 model-proposed tool artifact store: manifest validation + candidates/active via `@afs`; explicit validated boundaries only; `tools_active_nonempty` drives the lazy-start rule; wave 6 adds `ToolActiveSpec`, validated `read_tool_candidate_artifact` and full idempotent `sync_active_tools` for the outbox-backed `<home>/tools/active/` projection, requiring each candidate manifest `name` to equal the desired active name); imports no core/repo, no DB, spawns nothing in production (`async/process` + launcher→durable test-only); **remaining main file-store home still pending** (`files.mbt`/`human_files.mbt`/`git.mbt`/`skills.mbt` remain in `console/launcher`) | complete for the read model + file adapters (42 tests; was 37 at wave 5 and 27 before wave 5 moved 6 tool + 4 secret tests here; wave 6 adds 5 tool-store tests); main file-store extraction pending |
| `console/tests/` | black-box 43-case harness (DB-backed: reads `console.db` for launches/audit; human files, projects, Git, push/patch are not golden cases), fixtures, fake runtimes, golden store | complete (golden mode; `--record-golden` for changes; oracle modes kept) |

Contract state at v0.21.2: **43/43 golden cases pass** in candidate-only golden mode, and
`--strict-runtime-protocol` also passes **43/43** (0 advisory diffs): ADR 0035 re-recorded all 43 cases
from the MoonBit candidate (the store holds 43 candidate-recorded transcripts, 0 oracle captures;
`recordedFrom` per manifest entry; provenance in [tests/README.md](tests/README.md)). API, filesystem and
semantic checks are strict and pass 43/43.
Package tests on main after v0.21.2: **560** (src 98, server **104**, core 66, launcher **148**, session 41,
db **58**, repo **3**, durable **42**; the v0.21.2 tag was 472); v0.20.0 was
436 (src 89, server 67, core 67, launcher 132, session 41, db 40). ADR 0035 adds registry/secret/skill/
toolhost tests across db/launcher/core/server/src; ADR 0037 wave 2 adds durable +13 and server +2
(`durable_facts_wbtest.mbt`); wave 3 adds durable +14 (retention +6, usage-ledger +3,
MCP-catalog +3, secret read/health +2) and moves core's retention (6), quota-file (2) and
FS-secret (1→2 port/validation) tests, so core is 66; wave 4 adds **+18** (db +9
`outbox_wbtest.mbt`, repo +2 `outbox_wbtest.mbt`, server +7 `outbox_wbtest.mbt`, including the
startup explicit-boundary restart test) — `console/repo` now has its own tests. **Wave 5 moves
10 tests with no net total change**: launcher −10 (tool artifacts −6, secret store −4) and
durable +10 (tool artifacts +6, secret write/delete +4; durable secrets total 6 including the 2
read/health tests), so launcher is **146** and durable **37**; `durable 37 + launcher 146 +
server 95 = 278` passed; the subsequent Windows-safe test port adds 2 launcher skill-symlink
tests (launcher **148**, MoonBit 833). **Wave 6 adds 16**: db +1 (`outbox_wbtest.mbt`),
repo +1 (`outbox_wbtest.mbt`), durable +5 (`tools_wbtest.mbt` 6→11: candidate read/symlink/sync/
last-good/candidate-manifest-name mismatch), server +9 (`outbox_wbtest.mbt` 7→13 and
`tool_control_wbtest.mbt` 6→9: candidate-through-durable, concurrent double grant, failed-grant
DB-derived rollback), taking
server to **104**, db **58**, repo **3**, durable **42** and the console total to **560**
(MoonBit total 849 at wave 6; native 622). The post-wave-6 **agent bash basics closure**
(2026-12-28), with its P0/P1 containment, residual-closure, nested-bwrap, Freehand-alignment,
timeout-fact, home==workdir private-state-hiding, agent-kernel Freehand-alignment
(memory/overflow) and agent-kernel edge follow-ups, changes no console
package test — console stays **560** — and adds **1** kernel prompt test (wasm only: wasm
116→117, MoonBit total **850**; native stays 622; the protocol test was updated, count
unchanged; prompt assertions extended with factual wording and no-workflow-advice checks),
**1** Rust host unit test (Rust **266**; the timeout test now asserts the exact marker output),
**31**
`tests/host_tests.sh` assertions (234 `ok` lines), **15** `tests/local_sandbox_tests.sh` bwrap
assertions (63 `ok` lines with bwrap) and **2** `tests/llm_tests.sh` checks (21→23: the
second-overflow scenario; protocol unknown-action expects `exec, task or done` with
`job`/`subagent` legacy aliases) — shell **1979**; Node **151**, production files **94**,
layer gate 7 `ok`/94/8 and security gate 6 ok/94 are unchanged. The bash contract (fresh
`bash -lc` per exec, `$LIMES_WORKDIR` matching `$PWD` on the local runtime, closed stdin,
`timeout_s` default 120 when unset clamped to 1–86400 (a default, not a fixed policy), 1 MiB
output cap, deadline partial output + exit 124,
local shell/agent task `workdir` contained inside the task workdir with `..`/symlinks refused,
remote shell task `workdir` a POSIX absolute sandbox path — trimmed, must start `/`; relative
and Windows-style paths refused; blank absent — passed as provider `cwd` with no local
containment/creation, bwrap refusing an in-session workdir or a symlinked workdir/session
directory, a nested `LIMES_HOME` hidden with a fresh tmpfs — whole home when strictly inside
the workdir with `memory/`, `log/tasks/`, `skills/` and catalogs bound back inside; when
`LIMES_HOME == workdir`, every existing private home tree (`sessions/`, `human/`, `audit/`,
`files/`, `uploads/`, `workspaces/`, `ephemeral/`, `mcp/`, `tools/`) hidden with tmpfs and
existing `console.db`/`console.db-wal`/`console.db-shm`/`host-bridge.json` replaced with a
read-only `/dev/null` bind, while the model's own workdir files stay visible; hidden dirs appear
as empty mountpoints, root files outside the known private list remain workdir content, and an
entry named like a private tree/file is treated as host state and hidden too — keep
`LIMES_WORKDIR` separate from `LIMES_HOME` for a clean model tree; the model's own workdir files
remain and host state is hidden regardless; nothing for an outside home — local task log paths
shown as `$LIMES_SESSION_DIR/log/tasks/<id>.out` and readable
with a normal command while a remote provider's path may be a URL, `task all` printing a
finished shell log once, a finished agent task with `$LIMES_SESSION_DIR/agents/agent-1`, and
running/cancelled tasks with `$LIMES_SESSION_DIR/log/tasks/1.out` (an all-background batch lists
both tasks), a local-only `[killed after Ns timeout]` marker on a timed-out
background task's log with no marker on an explicit cancel and a provider-side remote timeout
(OpenSandbox exit 124 → `Done`), the timeout also recorded as `"timed_out": true` in the task
ledger `log/tasks/index.jsonl` end event and journal `task.finished` when the local task's own
deadline fired (absent on cancel/person stop; replayed from the ledger on resume; observed
through poll/wait/cancel/all — `task all` records terminal `task.finished` facts for every
terminal local or remote task it observes through the same `journaled_tasks` seen set, so a
listing-only model still leaves the outcome in the journal and a remote task records status but
never `timed_out`; the wire state
stays `Cancelled`, the model sees only the marker/state, and the ledger/journal are host/person
facts with no auto-retry/auto-cancel decision), markers appended without blank lines
(plain/batch/watch, human
and pattern stops and task logs; a timed-out task log is `before-task-timeout` then
`[killed after 1s timeout]` with no blank line), strict typed rejection of unsupported
exec/batch/task/done
fields — including mixed background/foreground batches as `bad-batch-mix` (`mixed batches are
rejected`), non-spawn task
`workdir` as `bad-workdir`, `done` extras, and watch fields refused by presence while
`background:null`/`workdir:null` stay absent — and journal `task.requested` carrying the
requested `workdir` (null or string) with the resolved directory only in a local `exec_log` or
an agent task's child command facts when it runs commands; a rejected workdir starts no task
and creates no agent session; null stop fields on a single exec
still keep their typed rejections; the prompt states capabilities, defaults, bounds, paths and
wire shapes factually, without workflow advice — the Freehand check is
[architecture — Agent shell contract](../docs/architecture.md#agent-shell-contract)) and its
residual edges live in the host/kernel; see
[limitations](../docs/limitations.md#runtime-loop-and-sandbox) and
[verification](../docs/verification.md#offline-suites). `just moon-test` runs them;
`just console-test` runs all eight console packages (including `console/repo` and `console/durable`).

## Build and test

All commands go through `just` (the only build front-end; no Makefile):

```sh
just moon-check             # type-check the six-module MoonBit workspace (--deny-warn)
just moon-test              # every MoonBit module: kernel, gateway, UI, console, edge and forge
just console-check          # type-check all eight console packages (incl. console/repo, console/durable)
just console-test           # run all eight console packages' tests (incl. console/repo, console/durable)
just moon-console           # build build/console/limes-console (native); alias: just console
just moon-console-musl      # static Linux binary via scripts/mooncc; alias: just console-musl
just moon-console-smoke     # loopback smoke: fail-closed, port 0, auth, static, body, SIGTERM
just moon-console-golden    # 43-case contract harness against console/tests/golden/
just console-image          # runtime image: static MoonBit console + build/ui + kubectl
```

`just moon-console-smoke` and `just moon-console-golden` are **CI and release gates**, not in `just check`.
`console/tests/run.sh` defaults to golden mode when no oracle binary is present; oracle modes (`--oracle-bin`,
`--write-golden`, `--oracle-only`) remain for intentional contract changes with a supplied Rust console
binary. See [console/tests/README.md](tests/README.md). `scripts/check-console-security.sh` (in `just check`)
is the source gate described below.

## Containerized console: `setup`, `start`, `down`, `serve`

The console server always runs in a container in a deployment
([ADR 0030](../docs/adr/0030-containerized-console-and-socket-launcher.md)). On one host `limes-console`
bootstraps the console container and sessions are created through the **socket launcher** (Docker-compatible
Engine API over a Unix socket); Windows/Kiri uses [tools/limes-launcher](../tools/limes-launcher/README.md);
Kubernetes runs the same `limes-console:dev` image as a Deployment with `LIMES_LAUNCHER=k8s`. Flags and
errors: [docs/local-first.md](../docs/local-first.md); command contract: `console/src/cli.mbt` help.

- `limes-console setup` probes **kiri → docker → podman** (explicit `--runtime` never falls back), resolves the
  socket (`--socket` > `LIMES_CONSOLE_SOCKET` > Docker `/var/run/docker.sock`; Podman
  `$XDG_RUNTIME_DIR/podman/podman.sock` or root `/run/podman/podman.sock`; Kiri needs one explicitly —
  auto-detect skips it and explicit `--runtime kiri` errors), checks/pulls **both** images (`--image`
  `limes:dev`; `--console-image` `limes-console:dev`), checks whether the toolhost image exists (presence
  only; never pulled; a missing image is a warning, not a failure), records an optional UI dir (`--ui-dist`;
  else `/ui`), and writes:
  - config dir `$HOME/.config/limes` (Windows `%APPDATA%\limes`; `--config-dir` / `LIMES_CONSOLE_CONFIG_DIR`),
    created `0700` if absent (an existing dir is accepted);
  - `config.json` (`0600`): `{version:1, runtime, command, image, console_image, socket, ui_dist, listen}` — no
    token, key or key path; older v1 files without `console_image`/`socket` still load (defaults derived at
    start);
  - `<config>/secrets/` (`0700`): the console-owned secret store. **No `provider.key` is read or written**: the
    person configures providers, MCP servers, skills and secrets in the console after `start`. The config dir
    must be outside the console home (`$LIMES_HOME`, default `~/.limes`), and the home must not sit under the
    config dir; same-directory, inside-home and home-inside-config layouts are refused.
- `limes-console start [--no-open] [--detach]` is the **host bootstrap**, not a server. It reads `config.json`,
  re-checks layout/runtime/socket/images (no fallback, no pull; ensures `<config>/secrets` is `0700`; no
  provider key is required or read), mints a fresh 32-byte token (64 lower-case hex, printed once, never
  saved or in URL/argv/audit) and a fresh `LIMES_MCP_INTERNAL_TOKEN`, creates/reuses `limes-console-net` (created
  with label `limes/console-network=limes-launcher`; a same-named foreign network is refused), and
  starts `limes-console` with `--network limes-console-net --network-alias limes-console` and
  `-p 127.0.0.1:<config port>:18991`. It refuses `$HOME` itself, `/`, `/root` and `/tmp` as the state home. An owned
  container (labels `app.kubernetes.io/name=limes`, `limes/console-role=console`,
  `limes/console-managed-by=limes-console`) is replaced; a same-named foreign container is refused untouched. It
  runs as `--user 0:0` when root (no `--group-add`, no `--userns=keep-id`), else host `uid:gid`: Docker gets the
  socket group, Kiri gets the socket group and group `0`, and rootless Podman gets `--userns=keep-id` (no group);
  SELinux `:z` comes from
  `LIMES_LAUNCHER_SELINUX`; `LIMES_LAUNCHER_USER`, `LIMES_LAUNCHER_API_BASE` and `LIMES_LAUNCHER_API_STYLE` are
  forwarded. Mounts: state home → `/state` rw, config dir → `/config` ro, `<config>/secrets` →
  `/config/secrets` rw, socket → `/run/runtime.sock` ro. Environment adds `LIMES_LAUNCHER_PROVIDER_LEASE=1`,
  `LIMES_CONSOLE_SECRETS_DIR=/config/secrets`, `LIMES_CONSOLE_CONFIG_DIR=/config`, `LIMES_TOOLHOST_IMAGE` and
  `LIMES_PERSON_LABEL` (when set); `LIMES_TOOLHOST_URL` when set. It waits up to 30 s for `GET /api/health`,
  prints `URL: http://127.0.0.1:<port>/` and `Token: <token>`, opens the browser unless
  `--no-open`/`LIMES_NO_BROWSER=1`, and blocks (SIGINT/SIGTERM stops/removes the container; self-exit is an
  error); `--detach` returns after printing. **P2:** `start` mints a bridge token, starts the bridge (state
  file `<home>/host-bridge.json`), waits, and passes `LIMES_HOST_BRIDGE_URL`/`_TOKEN` only when healthy;
  failure warns and continues with `host_bridge: null`. Foreground `start` stops the bridge on exit; `--detach`
  leaves it for `down`. The console server itself starts the managed `limes-toolhost` container (a missing
  image is a soft failed status with a hint); `start` does not fail for it. Forwarded when set:
  `LIMES_PERSON_LABEL`, `LIMES_MAX_SESSIONS_PER_OWNER`, `LIMES_MAX_SPEND_USD_PER_OWNER`,
  `LIMES_RETENTION_DAYS`, file-limit vars (below), `LIMES_TOOLHOST_IMAGE`, `LIMES_TOOLHOST_URL`,
  `LIMES_TOOL_AUTO_GLOBAL`, `LIMES_TOOL_PROPOSALS`; the audit file is fixed to `/state/audit/usage.jsonl` (a
  host `LIMES_AUDIT_FILE` is ignored); `serve`/K8s honours its env's.
- `limes-console down [--config-dir DIR]` reads `config.json`, stops the recorded bridge (best-effort, even
  without the container: SIGTERM, a short wait, then SIGKILL; its state file is removed only when the process
  is gone, and kept with a warning if it survives), stops/removes the owned console container, refuses a
  foreign one, and treats an absent container as ok; then **best-effort stops/removes the owned
  `limes-toolhost` container** (only with matching toolhost labels; a foreign same-name container is never
  touched). Session containers and state are untouched. No Linux `status` subcommand; Windows/Kiri has one.
- `limes-console serve` (or no command) is the in-container env-driven mode: `LIMES_CONSOLE_TOKEN` required;
  `LIMES_PERSON_LABEL` (default `person`; `LIMES_CONSOLE_TOKEN_USER` is removed); `LIMES_CONSOLE_SECRETS_DIR`
  (default `<home>.secrets`; local `/config/secrets`); `LIMES_LAUNCHER=socket` (with
  `LIMES_LAUNCHER_PROFILE=kiri|docker|podman`, `LIMES_LAUNCHER_SOCKET`, `LIMES_LAUNCHER_HOST_HOME`,
  `LIMES_LAUNCHER_NETWORK`, `LIMES_LAUNCHER_MCP_INTERNAL_URL`, `LIMES_MCP_INTERNAL_TOKEN`) or
  `LIMES_LAUNCHER=k8s`; quota, retention and audit variables configure the rest;
  `LIMES_TOOLHOST_IMAGE`/`LIMES_TOOLHOST_URL`/`LIMES_TOOL_AUTO_GLOBAL`/`LIMES_TOOL_PROPOSALS` configure the
  tool plane ([docs/mcp.md](../docs/mcp.md#model-proposed-tools-adr-0033-phase-1)); each agent's
  `LIMES_MCP_CATALOG` is `/state/mcp/catalogs/<session>.json`; local/socket sessions get `<home>/skills`
  read-only at `/skills`. `serve` starts **without a provider**; lease requests fail clearly until the person
  configures one. Removed auth/registry variables are ignored.

For a socket session, `POST /api/sessions/{id}/stop` sends Engine API `kill?signal=SIGUSR1` to the agent
container (`limes` is PID 1); Kubernetes stays 501. The socket launcher creates sibling agent + gateway
containers on `limes-console-net`, derives binds from `LIMES_LAUNCHER_HOST_HOME`, and accepts only workspaces
under the state root and its existing labels; root applies the session/ephemeral/audit chown rules (failed
chown fails the start; non-root does not chown). K8s keeps its own `/audit` volume.

**Legacy.** `LIMES_LAUNCHER=local|kiri|docker|podman` (host-CLI launcher) and hand-run env-driven `serve` stay
for compatibility and tests, not as a deployment shape; `kiri-socket` remains an alias for `socket`.

## Local host bridge (P2)

Since v0.20.0 (**P2** of [ADR 0031](../docs/adr/0031-session-file-io-sources-workspace-artifacts.md);
protocol, limits and picker in [ADR 0034](../docs/adr/0034-local-host-bridge.md)) the Linux host entry ships a
**local-only loopback bridge** for **Open a folder…** and **Save to folder…**. Person guide:
[local-first](../docs/local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder); service view:
[operations](../docs/operations.md#local-host-bridge); Windows counterpart: `tools/limes-launcher`
(`lib/bridge.mjs`).

**What the console does — and does not do.** The console server is **read-only** toward the bridge: it never
calls it, never spawns it, never lists a host folder and never learns a folder path. It only (a) validates two
env values at startup, (b) reports them to the authenticated browser at `GET /api/host`, and (c) continues
serving upload/session/artifact/workspace routes. The token is never in `/api/health`, logs, errors, audit, DB
rows, launch records, session env or catalogs; the console token is never sent to the bridge.

**Env and validation (`console/core/config.mbt`).** `LIMES_HOST_BRIDGE_URL` and `LIMES_HOST_BRIDGE_TOKEN` are
both unset/empty (off) or both set (on). `start`/`up` mint a fresh token (32 random bytes → 64 lower-case
hex), pass both into the console container only when the bridge came up, and never print/persist it. A partial
pair, a non-loopback/`http://` URL, or an empty/non-hex token is a startup error **naming the variable**
(never the value); `Config` Debug redacts the token. `host_bridge_url`/`host_bridge_token` are the only new
config fields.

**`GET /api/host`.** Authenticated (`GET,HEAD` only, auth-before-404); keeps `files` and adds `host_bridge`:

```json
{"files": true, "host_bridge": {"url": "http://127.0.0.1:41234", "token": "<64 hex>"}}
{"files": true, "host_bridge": null}
```

`host_bridge` is `null` when both env vars are unset/empty — K8s, remote consoles, a hand-run `serve`, or a
local `start`/`up` whose bridge failed to start. It is never in `/api/health` or any other route. The UI calls
the bridge directly at `url` with `Authorization: Bearer <token>` (CORS is restricted by the bridge to the
console origins `start`/`up` pass).

**Linux `bridge` command and lifecycle (`console/src`).**

```sh
limes-console bridge [--listen ADDR] [--allow-origin URL[,URL...]] [--picker CMD]
                     [--state-file FILE]
```

- Binds `127.0.0.1:<port>` only (default `127.0.0.1:0`), requires `LIMES_HOST_BRIDGE_TOKEN` (64 lower-case hex;
  exit 2 if missing/invalid; never printed or in argv), writes an optional `0600` atomic state file
  `{pid,url,origins,started_at}` (never the token), prints
  `limes-host-bridge listening on http://127.0.0.1:<port>`, and removes the state file on clean SIGTERM.
  `--picker CMD` overrides `LIMES_HOST_BRIDGE_PICKER`; Linux auto-detects
  `zenity --file-selection --directory` then `kdialog --getexistingdirectory`; a custom picker runs host-owned
  (`/bin/sh -c`, filtered env + `LIMES_HOST_BRIDGE_PURPOSE`), first stdout line is the folder, cancel is
  non-zero/empty, no picker is `503`. Routes: `GET /health` (public), `POST /grants`, `GET /grants/{id}`,
  `GET /grants/{id}/files?path=…`, `POST /grants/{id}/plan` (save only),
  `POST /grants/{id}/files?path=…&confirm=0|1` (save only); protocol:
  [ADR 0034 §2](../docs/adr/0034-local-host-bridge.md#2-browser--bridge-protocol-v1).
- `start` stops any bridge recorded in `<home>/host-bridge.json` (SIGTERM, then SIGKILL; state kept and no
  replacement started if the old process survives), mints the token, launches `bridge` as a
  detached child, waits up to 5 s for the state file and `/health`, and passes
  `LIMES_HOST_BRIDGE_URL`/`_TOKEN` only when healthy; failure warns and continues with `host_bridge: null`.
  Foreground `start` stops the bridge on exit; `--detach` leaves it for `down`. `down` stops the recorded
  bridge (best-effort, even without the container) and removes the state file only when the process is gone
  (kept with a warning if it survives SIGKILL); session containers and state are untouched. `setup`/`serve` are unchanged.
- **No DB or audit work.** Grants live in bridge memory (max 64, oldest evicted; ids 32 hex; restart drops
  them); the bridge reads no `console.db`, writes no audit row and holds no console/provider token.
  the bridge adds no migration and no audit action (`console.db` is schema v7 since ADR 0037 wave 4; v6 audit detail since ADR 0036; v5 since ADR 0035; its 25
  `console_audit` actions are unchanged by P2). Open a folder enters
  through the existing upload/create path (`attach` audit on Create; staging uploads unaudited); Save to
  folder fetches artifacts through `GET /api/sessions/{id}/artifacts/{aid}` (`artifact_download` audit) and
  changed files through the workspace download route (unaudited); bridge writes into the chosen folder are not
  console audit rows.

**Tests.** `console/src` bridge tests (17 new; 72→89) cover protocol, walker/limits/grants/lifecycle;
`console/core` +7 (67); `console/server` `/api/host` (67); `tests/host_bridge_tests.sh` (`just bridge-test`,
382 checks); the Docker/CI-only smoke asserts `host_bridge` lifecycle and `null`; golden stays 43.

## Control-plane store: `console.db`

Phase 1 + P1a/P1b + Phase 1 tool sedimentation + ADR 0035 person registries + ADR 0037 storage layers
(Phase 4a/4b: schema-v7 outbox) — **schema v7** — of
[ADR 0032](../docs/adr/0032-sqlite-wal-control-plane-store.md),
[ADR 0033](../docs/adr/0033-model-proposed-tool-sedimentation.md),
[ADR 0035](../docs/adr/0035-person-console-registries-and-toolhost.md) and
[ADR 0037](../docs/adr/0037-durable-and-sqlite-layers.md) live in SQLite WAL. `console/db` (the
SQLite adapter package) calls SQLite through `moonbit-community/sqlite3@0.2.5` (Apache-2.0; SQLite 3.49.1;
native+wasm; transitive `moonbitlang/async`, declared 0.22.7 and resolved 0.22.11) and owns schema v1–v7,
migrations and the legacy importer; it is statically linked into the console binary. There are no C files or
hand-written SQLite bindings in `console/db`; `ffi.mbt` is a thin package-private helper over `@sqlite3` with
only two libc `extern "C"` calls (`chmod` for the `0600` DB file, a no-op on Windows; `rename` for
`.imported`). Control-plane persistence goes through **`console/repo`** (ADR 0037 Phase 3): `console/server`
and `console/launcher` call `@repo` and have **0** direct `@db` references (was 131/28), and `@db` appears only
in `console/db` and `console/repo` (server/launcher manifests keep `console/db` only in `for "wbtest"` blocks).
**`console/core` production code does not import `console/db` and does no filesystem I/O** — core owns
domain records and three composition-installed ports (`ConsoleAuditSink`, `McpCatalogSink`,
`SecretReadPort`); `console/server`'s `build_state` installs the repository-backed audit sink
(`repo.audit_sink()`), the durable MCP catalog sink and the durable secret read port, and maps repository
records to core records in `mcp_registry.mbt`. `console/server` writes no files
directly — its DB writes are project rows (`/api/projects`), tool/build/grant/control-event rows
(`/api/tool-proposals`, `/mcp`) and person registry rows (`/api/providers`, `/api/mcp-servers`, `/api/secrets`,
`/api/skills`, `/api/toolhost`) through `console/repo`, with tool artifact files + manifest validation written by
`console/durable/tools.mbt`, secret bytes by `console/durable/secrets.mbt`, skill bytes by
`console/launcher/skills.mbt`, the retention sweep and derived MCP catalogs by
`console/durable/{retention,mcp_catalog}.mbt`, and the managed
toolhost container by `console/launcher/toolhost.mbt`; wave 5 calls `@durable` for secret write/delete/`is_secret_id` and the tool store/`tools_active_nonempty`. The toolhost reads `<home>/tools/active` and its own state under `<home>/tools/state/idempotency.json`
(mounted at `/state`; `LIMES_TOOLHOST_STATE=/state/idempotency.json`), writes only that state, and
never reads/writes `console.db`. The layer gate `scripts/check-console-layers.sh` enforces the
SQLite/core/@db rules, core's no-`@fs` rule and holds the server/launcher direct `@db` ceilings at **0/0**
(7 `ok` lines, **94** production files / 8 manifests); `scripts/check-console-security.sh` is the source gate for key naming (`console/launcher/*`,
`console/src/*`, the provider/MCP control plane and registry/lease endpoints), process spawn
(only `console/launcher`/`console/src`), file-write allow-lists (`console/durable/{retention,mcp_catalog,secrets,tools}.mbt`
are the only durable writers and core writes no files; scan covers both `@fs.` and `@afs.` writes; `console/db/*`, `console/session/*`,
`console/src/*`, `console/launcher/*`), retention-only-ephemeral (checked on
`console/durable/retention.mbt`) and legacy `.imported` handling. Client tradeoffs and phases are in
[ADR 0032](../docs/adr/0032-sqlite-wal-control-plane-store.md),
[ADR 0037](../docs/adr/0037-durable-and-sqlite-layers.md) and
[docs/limitations.md](../docs/limitations.md).

**Storage layers ([ADR 0037](../docs/adr/0037-durable-and-sqlite-layers.md)).** **Phase 1** implements the
core-off-`console/db` split (domain records + `ConsoleAuditSink` port + row mapping), the
`scripts/check-console-layers.sh` gate, the socket launcher's person-triggered continuation (`--resume` on
the host's factual briefing + new task; K8s/legacy local refuse it), and the managed toolhost's durable
`<home>/tools/state` mount. **Phase 2 (wave 2)** adds `console/durable` and the read-only
`GET /api/sessions/{id}/journal` (journal/checkpoint/transcript facts: tolerant parse, hash chain, summary,
unknown starts, waits/task counts, checkpoint `verified`/`stale`/`missing`/`invalid`, newest 200 events,
warnings; GET-only, no writes/repair/audit/advice, no model route). **Phase 3 (wave 2)** adds `console/repo`,
driving the server/launcher direct-`@db` debt to **0/0** and confining `@db` to `console/db` + `console/repo`.
**Phase 3 wave 3** closes core's filesystem access: production `console/core` is filesystem-free and keeps
policy/validation/records behind `ConsoleAuditSink`, `McpCatalogSink` and `SecretReadPort`; `console/durable`
takes the file adapters (`retention.mbt` ephemeral-only sweep, `usage_ledger.mbt` read, `mcp_catalog.mbt`
`<home>/mcp` catalog writes, `secrets.mbt` read/health; at wave 3 secret write/delete was still in
`console/launcher`) and imports no core; `console/server`'s `build_state` installs all ports; the layer gate
is now **7 `ok`** lines / **94** production files / 8 manifests and the security gate scans both `@fs.` and
`@afs.` writes and allows durable writes only in `console/durable/{retention,mcp_catalog,secrets,tools}.mbt`.
**Wave 4 — Phase 4 first vertical slice (2026-12-27; wave 6 below adds the second projection and DB-first revoke):** schema **v7** adds the transactional `outbox`
table/index and the derived-projection reconciler for **MCP catalog projections** (only catalogs at wave 4). `console/db` enqueues
one `refresh_mcp_catalogs` row (`target="mcp/catalogs"`) in the same transaction as each of six facts
(`upsert_mcp_server`, `delete_mcp_server` only when a row was actually deleted, `set_mcp_server_allowlist`,
`activate_tool`, `revoke_tool`, `save_toolhost`); upserts, allowlist re-sets and toolhost saves enqueue
**conservatively** even when stored values are unchanged (materialization is idempotent; deleted-catalog
repair relies on it), a missing delete or rolled-back transaction enqueues nothing, a failed outbox insert
rolls the fact back, and server-level compensation around a failed request can leave a pending row from an
intermediate write (net unchanged; resolved at the next boundary). At wave 4 `refresh_mcp_catalogs` with target
`mcp/catalogs` is the only action produced; wave 6 adds `sync_tool_active` with target `tools/active` (two rows on
`activate_tool`/`revoke_tool`); arbitrary/unknown action rows exist only as manually
seeded DB rows/tests. `console/repo/outbox.mbt` exposes read/mark/count use cases (no public enqueue API).
`console/server/outbox.mbt` adds `GET,HEAD /api/outbox` (facts newest-first; `status` default `open`,
`limit` default 50/max 200; `summary` always covers every status; `detail` parsed tolerantly) and the
strictly person-triggered `POST /api/outbox/reconcile` (bounded open batch, `limit` default 20/max 100,
oldest first; groups by **action** — the handler key, not `target`/`fact_kind`; materializes the catalogs
once per batch; marks rows done/failed; unknown actions fail with the factual `no reconciler handler for
outbox action "<action>"` and remain failed for later passes; `200` facts even when rows failed; only
**outbox-table** read/mark/summary errors are `500` — an effective-control/registry load failure, catalog
write failure or unknown action is a failed fact with `200`; idempotent for the produced action; no
head-of-line guarantee for manually seeded unknown action rows). `refresh_mcp_registry` materializes when
the effective control signature changed **or** an open `refresh_mcp_catalogs` row exists (so an enqueued
change always forces an actual idempotent write and repairs a deleted/stale catalog); the signature
advances only after a successful materialization; a failed write warns and marks open rows failed. The
global and per-session catalog writes are both attempted and joined, so a partial failure can leave one new
file: catalogs are non-authoritative, the signature stays old and the rows stay failed, and the next explicit
boundary or person reconcile repairs them (no atomic rollback across catalog files is claimed). With an
unchanged signature and zero open rows there is no file I/O and no marking.
**Startup explicit boundaries; no background retry.** `initialize_registries` first runs the tool
active-directory explicit boundary `refresh_tool_active_dirs` — a full sync of `<home>/tools/active/`
from DB active tools + candidates (repairs missing/stale dirs and removes orphans/hidden entries),
resolving open `sync_tool_active` rows and warning on failure marks — **before** the existing managed
toolhost lazy-start/refresh check; sync itself never starts/stops a toolhost, but the existing lazy
rule may then start the managed toolhost when active dirs remain nonempty on the socket backend
(external override/Noop unaffected). Provider reload follows, then the existing startup
`refresh_mcp_registry` explicit boundary: a new process starts with no signature, so
startup materializes the catalogs and, on success, resolves open `refresh_mcp_catalogs` rows (a failed write
marks them failed; a later startup with the blocker gone marks them done — pinned by the restart test); then
`report_outbox_startup` **warns** when pending+failed > 0 (`N derived-projection outbox row(s) need reconciliation (pending P,
failed F); POST /api/outbox/reconcile retries host-owned projection writes (MCP catalogs, tool active dirs)`).
The startup explicit boundaries may resolve rows before the warning. There is no background loop, no
automatic reconciler and no UI panel; it never calls `POST /api/outbox/reconcile` and never retries a task,
tool call, LLM request or session. A fresh home records one `toolhost` row at startup, marked done by
startup refresh (the baseline is one `done` row) and creates no `tools/`/`tools/active` dirs. Rows are **never deleted/pruned** yet (`done` rows
accumulate; no outbox retention). The reconciler writes only the derived catalogs and syncs the derived tool active
dirs (idempotent projections, never authority; DB active rows decide the desired set; candidates are authority for artifact bytes),
and changes no DB facts
(MCP rows, allowlists, tools, grants, toolhost rows, secrets), enablement, policy, sessions or launches; it
never starts/stops a toolhost, never reads the journal/checkpoint and never retries a task/tool/LLM/session call;
it records no audit row (25 actions unchanged). No outbox row or `last_error` is exposed through a model
route, prompt, tool, capability or catalog; the outbox API is person-token only and adds no new mount.
Locally the agent gets `<home>` read-only at `/state`; `console.db` is `0600` on that bind, so its
readability follows the existing uid/permissions and mount boundary (ADR 0032), not an outbox-specific
gate. `last_error` is bounded factual text (≤1000 code units) with no secret/credential/value/argv; it may
name the failed catalog/active/candidate path and is visible only through the person-token API/console log.
**Wave 5 — Phase 2a (2026-12-28): console secret store + tool artifact store move to durable.**
`console/durable/secrets.mbt` becomes the sole owner of secret-value files: the existing sync
`secret_health`/`secret_read_sync` (mapped onto core's `SecretReadPort` by the server) plus moved
`secret_id_prefix`/`secret_id_length`/`is_secret_id`/`secret_write`/`secret_delete` (async `@afs`,
sync `x/fs`; exact bytes, private `0600` temp + atomic rename, dir `0700`, invalid-id/symlink/
non-dir refusals, idempotent delete that unlinks symlinks; no secret value appears in errors, and
the stable missing/invalid-id/symlink/non-regular/no-dir errors (and idempotent missing delete,
which returns `Ok`) omit the secret-file path — some underlying `x/fs` errors on read/write/chmod/
rename/delete may include the operation path, and secret-directory setup errors quote
`<secrets_dir>`). The tool
artifact store + manifest validation moves from `console/launcher/tools.mbt` to
`console/durable/tools.mbt` (same public API/type/constant names, behavior, error text,
`0755`/`0644` modes and `<home>/tools/` layout; private launcher helper copies kept; `@afs` for
async fs; hidden staging excluded from `tools_active_nonempty`). `console/launcher/{secrets,tools}.mbt`
and their tests are removed; the launcher's unused async `secret_read` is dropped. Server
`registries.mbt` calls `@durable.is_secret_id`/`secret_write`/`secret_delete`; `tool_control.mbt`
calls `@durable` for the moved symbols/types/constants (keeping `@launcher.now_seconds`/`random_id`/
`sha256_hex`); `mcp_registry.mbt` calls `@durable.tools_active_nonempty`; the launcher imports
durable test-only for `tools_active_nonempty` and keeps no secret/tool module. Production durable
imports no core/repo, no DB and spawns nothing (`async/process` is test-only for `stat -c %a`).
**Freehand:** durable is the only production secret-value reader/writer (writes only from the
person-authenticated registry API; reads only via core's `SecretReadPort` for leases/person-triggered
discovery; values never in DB/audit/logs/argv/catalog/errors; no new route/tool/capability); tool
candidates/active are host-owned derived files written only at explicit validated proposal/
activation/revoke boundaries (the model cannot write the store; the toolhost reads `active/` only;
no auto-capture/auto-grant/auto-activation change; validation is environment fact-checking;
capability policy/grants stay server/core). No schema/API/route/audit/WIT change; 10 tests move
with no net total (launcher **146**, durable **37**; MoonBit **831**, shell **1931** unchanged at
wave 5; the later Windows-safe test port adds 2 launcher skill-symlink tests → launcher 148 /
MoonBit 833). At wave 5 tool active dirs are not outbox-backed; **wave 6 adds
the `sync_tool_active` projection below**.
**Wave 6 — Phase 4b (2026-12-28): tool active-directory outbox + DB-first revoke.** The second
outbox-backed projection is `<home>/tools/active/` (`sync_tool_active`, target `tools/active`; new
constants `outbox_action_sync_tool_active`/`outbox_target_tool_active` in `console/db` and
`console/repo`; schema stays **v7**, no table/index/migration change). `activate_tool` and
`revoke_tool` enqueue **two rows each in one transaction** — `refresh_mcp_catalogs` first (lower
id), then `sync_tool_active`, same `created_at`/reason; failure of either insert rolls the
tool/grant/revocation and both rows back; the other four mutations still enqueue one refresh row;
a missing/failed/rolled-back mutation enqueues nothing. `console/durable/tools.mbt` adds
`ToolActiveSpec`, validated `read_tool_candidate_artifact` (id `tl_`+24 hex; lstat chain no
symlinks; candidates root/candidate dir real dirs; manifest regular ≤ cap valid UTF-8 parsed;
entry regular non-empty ≤ cap; wasm SHA-256 must match the manifest; writes nothing; operator
grant uses it instead of the server's removed direct candidate `@fs` reader) and
`sync_active_tools(home, specs)` (full idempotent sync: validate names and duplicate name/id up
front — tool-id format is checked when the candidate is read; remove every entry not in the
desired set first including revoked/stale/orphan files and hidden `.tmp-*`/`.old-*`, unlinking
symlinks never followed; materialize desired tools from candidates atomically `0755`/`0644`,
requiring each candidate manifest `name` to equal the desired active name (mismatch is a per-tool
error with last-good preserved and other tools proceeding);
per-tool failures joined as `could not materialize active tool "name": ...`; other tools
proceed; existing last-good active dir for a failed tool preserved; symlinked/non-directory roots
refused; empty specs create no `tools/`/`active`; no DB/toolhost/policy/candidate deletion).
`console/server/mcp_registry.mbt` adds `load_active_tool_specs`/`sync_tool_active_dirs`/
`refresh_tool_active_dirs` and the package-level **process-local** `@async.Mutex`
`tool_active_lock`; `console/server/tool_control.mbt` reads candidates through durable for
grant, pre-materializes before DB (candidate/materialize failure → 500, DB pending unchanged;
**DB failure rolls back through a DB-derived active-dir refresh — pending orphan removed, other
active tools preserved, no blind remove-by-name — and returns 500**), runs the post-commit sync
after activation/auto-activation
(a sync failure warns and leaves a failed fact, never a post-commit 500; a later control-event/DB-read
failure can still be 500) and revokes **DB-first** (`repo.revoke_tool` commits
first; DB failure leaves the active dir untouched and returns 500; committed revoke with sync
failure returns 200, keeps the DB revoked, still removes the tool from the catalog when its
refresh succeeds, leaves a failed `sync_tool_active` row retried at startup/reconcile; if removal
keeps failing, startup sync also fails and the lazy rule may still see the stale dir; the old
pre-DB `remove_active_tool` is gone). Grant, auto activation and revoke run in locked critical
sections that acquire `tool_active_lock` **before** the pending/live status check and hold it
across candidate read/pre-materialize, DB commit and active-dir sync + marks (a concurrent
second grant sees the committed state — one 200, one 409; a stale snapshot cannot re-materialize
a revoked tool or mark newer rows done). `console/server/outbox.mbt` handles `sync_tool_active` (load
DB active tools → durable sync → mark only that group's ids, under `tool_active_lock`; load/sync failure is a `200` failed
fact; only outbox-table read/mark/summary errors are 500; both actions at most once per batch;
unknown actions still failed factually; no DB facts/grants/toolhost/audit/journal changes, no
toolhost start/stop). Startup runs `refresh_tool_active_dirs` (self-locking) before the existing lazy
toolhost-start/refresh check, then provider reload, catalog refresh and the warning; fresh-home
baseline unchanged; warning text ends `retries host-owned projection writes (MCP catalogs, tool
active dirs)`. Freehand: DB active rows decide the desired set; candidates are authority; active
dirs are derived/non-authoritative; last-good preserved; missing candidate is a failed fact; no
secret/argv; the model cannot write the store; person-triggered reconcile only; no background
loop; a failed startup sync does not block the lazy rule. Compatibility: an older wave-5 v7 console treats `sync_tool_active` as an unknown action
failed fact and does not maintain active dirs (no data loss; keep the pre-upgrade backup). Residual
risks: a persistently failing revoked active-dir removal can leave a stale dir a hot-reloading
toolhost may still serve until a boundary/reconcile succeeds (catalog no longer advertises it;
failed fact visible; a person can retry); last-good active bytes can still be served while a
candidate read fails; `lstat` non-not-found errors are treated as `Unknown`/absent (EACCES/EIO
edge; a sync could mark done with inaccessible remnants); a failed startup sync does not block
the lazy rule; candidate read is lstat-then-read (TOCTOU); the toolhost scans hidden/symlinked
entries (pre-existing); the lock is process-local only (one console process per home; no
cross-process lock); the pre-existing toolhost start/stop-before-row gap remains. No schema/API/route/audit/WIT/interface/package change; 16 tests added (db +1, repo +1,
durable +5, server +9); console **560**, native **622**, MoonBit **849**; shell **1931**/Node
**151** unchanged; production files **94**, layer gate 7 `ok`/94/8, security gate 6 ok/94.
(Wave-6 figures; the agent bash basics closure and its P0/P1 containment, residual-closure,
nested-bwrap, Freehand-alignment, timeout-fact and home==workdir private-state-hiding
follow-ups after it add 1 kernel prompt test,
1 Rust host unit test, 31
`tests/host_tests.sh` assertions (the previous 29 plus 2 timeout-fact checks — `timed_out:
true` in journal and task ledger on a timeout, absent on an explicit cancel, with the host
timeout test observing the deadline through `task all` alone — and the earlier
29 added `task all` paths for a finished agent
task, running and cancelled tasks, an all-background batch's two tasks/logs and `task all`
entries, and a no-blank-line timed-out task log) and 15 `tests/local_sandbox_tests.sh` bwrap
assertions (the previous 9
plus six same-home assertions for `LIMES_HOME == workdir`; the bwrap unit test was extended and
the timeout-fact assertions extend the existing host tests, so no Rust test function was added;
the Rust timeout
test now asserts the exact output) and 2 `tests/llm_tests.sh` checks (21→23: the
second-overflow scenario) — current totals **850**
MoonBit / **266** Rust /
**1979** shell, console **560** unchanged. The agent-kernel Freehand-alignment
(memory/overflow) follow-up moves the LLM suite **21→23** (same 3 overflow checks plus the
second-overflow typed-error scenario, new labels; transcript kept and next request a bounded
view), and the loop's `[harness]` notes use the factual wire wording; the protocol
unknown-action message now names `exec, task or done` (`job`/`subagent` legacy aliases still
accepted).)
**Still pending:** the **remaining main** file/blob store (`files.mbt`, `human_files.mbt`,
`artifact_manifest.mbt`, `git.mbt`, `skills.mbt`) and toolhost lifecycle still live in `console/launcher`
(Phase 2 not complete; wave 5 moved the secret store and tool store); other cross-store projections still have no outbox row (file
seeds/uploads/workspaces/snapshot blobs, human files, Git seeds, skills bytes/enable state); the
pre-existing toolhost start/stop-before-row gap remains; a persistently failing revoke active-dir
removal is a stale-dir residual risk; no
browser journal UI (API only); the Postgres seam and target repository/runtime/durable ports for the remaining
file/store operations (Phase 3); the rest of Phase 4 — outbox rows for other cross-store projections, outbox pruning/retention, a person UI for outbox/reconciler and any
background/automatic reconciler; `session.db`/`usage.db` and Postgres stay ADR 0032 Phase 2/3. Two projections
(MCP catalogs and tool active dirs) are outbox-backed. K8s toolhost lifecycle/skill delivery stay parked.

Tables (schema `user_version = 7`):

- `meta(key, value)` — migration flags (`legacy_imported`).
- `launches(seq, ts, session, request_id, record_json)` — append-only (triggers reject `UPDATE`/`DELETE`);
  indexes on `(session, seq)` and `(request_id, seq) WHERE request_id IS NOT NULL`. `record_json` is the exact
  launch-record JSON; `request_id` is not unique (stop copies repeat it; replay selects the newest row).
- `console_audit(seq, ts, user, action, session, ok, detail)` — append-only; replaces `console-audit.jsonl`; **25**
  actions: launch, stop, message, `attach`, `artifact_pin`, `artifact_download`, `human_file`, `git_push`,
  `project_create`, `project_update`, `project_delete`, plus `provider_create`/`update`/`delete`,
  `mcp_server_create`/`update`/`delete`, `skill_import`/`update`/`delete`, `secret_set`/`delete`,
  `toolhost_start`/`stop`/`restart`; never a secret value. `detail` (schema v6, ADR 0036) is a JSON object
  target string: provider/MCP/skill/secret/toolhost names or ids (never values), `source:"discover"` for MCP
  discovery vs `source:"api"` for manual edits, `source:"default"` for a provider default change,
  `{"provider":...}` for a session override and `{"name","enabled"}` for `skill_update`; legacy/session rows
  carry `''` (or the override detail above). Inline credential failures and unknown secret deletes are
  audited false; failure-path coverage limits are in [docs/limitations.md](../docs/limitations.md). `secret_set` also covers an
  inline credential written by a provider/MCP create or update; console startup auto-starting the
  toolhost and host-entry `down` are not person actions and write no `toolhost_start`/`stop` row.
- `file_sessions(session, mode)` (`files`/`empty`/`repo`), `sources(... url, ref, commit)` (uploads or one Git
  row), `human_files(id, session, name, bytes, sha256, created_at; UNIQUE(session, name))`,
  `artifacts(... "from" IN ('outputs','pinned','declared'))`,
  `projects(id, name, repo_url, ref, instructions, created_at, updated_at)` — host-owned metadata; snapshot
  bytes stay files under `files/<session>/artifacts/`; human-file bytes stay on the human channel at
  `human/<session>/files/`; repo bytes (incl. `.git`) stay in the seed under `workspaces/<session>/`;
  `project.md` is on the human channel. No Git token is stored in any table.
- `tools(...)`, `tool_builds(...)`, `capability_grants(...)` (`auto` for empty-permission
  auto-activation, `person` for a person grant; one unrevoked per tool) and append-only
  `control_events(seq, ts, actor, action, tool_id, session_id, detail_json)` with six tool actions; artifact
  bytes stay under `<home>/tools/candidates/` and `<home>/tools/active/`. `control_events` is separate from
  `console_audit`.
- **ADR 0035 registry tables (v5):**
  - `providers(name, base_url, style, api_tags_json, anthropic_version, credential_ref, is_default, enabled,
    created_at, updated_at)` — `credential_ref` → `secrets(id)` `ON DELETE RESTRICT`; at most one default
    (`providers_one_default`); `provider_sessions(session PK, provider → providers(name) ON DELETE CASCADE)`.
  - `mcp_servers(name, url, auth_header, credential_ref, tools_json, artifact_json, enabled, created_at,
    updated_at)` — `tools_json` may be `[]`; `artifact_json` optional; `mcp_server_sessions(server, session)`
    allowlist (`ON DELETE CASCADE`; no row = all sessions).
  - `skills(name, description, source, source_url, source_ref, commit, manifest_sha256, enabled, created_at,
    updated_at)` — enabled bytes under `<home>/skills/<name>/`; disabled bytes under hidden
    `.disabled-<name>` (the host scan skips dot directories, so disabled skills are not mounted).
  - `secrets(id, kind, label, fingerprint, created_at, updated_at)` — metadata + SHA-256 fingerprint only;
    **never the value** (files under `<secrets_dir>/<id>`, `0600`).
  - `toolhost(id = 1, mode, url, image, status, detail, updated_at)` — singleton.
- **ADR 0037 Phase 4 outbox (v7; two actions):** `outbox(id INTEGER PRIMARY KEY AUTOINCREMENT, created_at, fact_kind,
  fact_id, action, target, attempts, status IN ('pending','done','failed'), last_error, detail_json)` with
  index `outbox_status_id(status, id)`. Actions: `refresh_mcp_catalogs` (target `mcp/catalogs`) and
  `sync_tool_active` (target `tools/active`). `open` = pending + failed; every done/failed mark increments
  `attempts`; `done` clears `last_error`; `failed` stores bounded factual text (≤1000 code units; may name the
  failed catalog/active/candidate path; never a secret/credential/value/argv); `detail_json` is fixed
  `{"reason":"<mutation>"}` and `fact_id` is its own column. Enqueued only by `console/db` in the fact's
  transaction: one `refresh_mcp_catalogs` row for `upsert_mcp_server`/`delete_mcp_server`/
  `set_mcp_server_allowlist`/`save_toolhost`; **two rows for `activate_tool`/`revoke_tool`** (`refresh_mcp_catalogs`
  first, then `sync_tool_active`; either insert failing rolls the tool/grant/revocation and both rows back);
  upserts/allowlist re-sets/toolhost saves enqueue conservatively even when
  values are unchanged, missing deletes/rolled-back transactions enqueue nothing, and a failed server
  request can leave a pending row from an intermediate write (resolved at the next boundary); rows are
  never deleted/pruned yet. Schema stays **v7** — wave 6 adds action values only.

The DB is `<home>/console.db` (`0600`), with `console.db-wal`/`-shm` beside it. On every open:
`journal_mode=WAL` verified (a filesystem that refuses WAL is a clear error; no fallback), `synchronous=FULL`,
`foreign_keys=ON`, `busy_timeout=5000`, `wal_autocheckpoint=1000`. WAL needs a local POSIX filesystem (no
NFS/SMB/RWX; Windows/Kiri state root on a WSL ext4/Kiri volume, not DrvFs), so the console is one replica and
K8s single-node in Phase 1; on K8s the DB is on the console's own `limes-console-state` PVC, not the shared
session-records claim. Backups: SQLite `.backup`/`VACUUM INTO`, or stop the console and copy DB **with**
`-wal`/`-shm`; **the console secret store (`<config>/secrets`) is separate and must be backed up and protected
with it** (the DB holds only `credential_ref` ids). Legacy `launches.jsonl`, `console-audit.jsonl` and
`files/<session>/{sources,artifacts}.json` are imported once on first open (`BEGIN IMMEDIATE`, torn/malformed
skipped) and renamed `.imported` best-effort (failure warns); the flag prevents re-import; a failed import
returns the error and leaves the DB unmarked; new sessions never write the legacy files. Rollback is manual
(restore a backup, or remove the DB and rename `.imported` files back, with the console stopped); no automatic
down-migration.

**Schema v2/v3/v4/v5/v6/v7 (P1a/P1b/tool sedimentation/ADR 0035/ADR 0036/ADR 0037 waves 4 and 6).** `user_version = 2` adds `human_files` and
rebuilds `artifacts` so `from` also allows `declared`; `3` adds nullable `sources.url/ref/commit`, rebuilds
`file_sessions` so `mode` also allows `repo`, and creates `projects`; `4` adds `tools`, `tool_builds`,
`capability_grants` and `control_events`; `5` adds `providers`, `provider_sessions`, `mcp_servers`,
`mcp_server_sessions`, `skills`, `secrets` and `toolhost` (all seven start empty; there is **no import from
the removed file registries**); `6` adds `console_audit.detail` (`TEXT NOT NULL DEFAULT ''`, ADR 0036) and
`GET,HEAD /api/audit` reads it; `7` adds the `outbox` table/index only (ADR 0037 Phase 4a/4b;
existing tables/rows/triggers untouched; outbox starts empty; rows never pruned yet; wave 6 adds two action
values with no table/index/migration change). All migrations run on
open inside one `BEGIN IMMEDIATE` transaction and
preserve rows (imported sources get `NULL` Git columns; existing audit rows read `''`). A fresh DB runs
v1 → … → v7 and ends at v7; an older
console refuses a newer DB (no downgrade), so keep a pre-upgrade backup if the old binary may be needed. The
legacy importer is unchanged and imports only `outputs`/`pinned` rows. `human_files` rows are in the DB on
the console PVC while bytes are on the human channel; `projects`, Git source rows, tool records and the person
registries are in the DB; repo seeds, `project.md`, `tools/candidates/` + `tools/active/` bytes, imported
`skills/` bytes and secret values are files; back up the DB with the secret store, human channel, repo seeds,
snapshots, `tools/`, `skills/` and session records (a pushed branch lives in the remote; `git.token` is a
separate secret).

**What stays files:** artifact snapshot blobs, upload staging, upload/repo seeds (incl. `.git`), `project.md`,
ephemeral/diff, `sessions/<id>/` records, `audit/usage.jsonl`, transcripts, the human channel (`inbox.jsonl`,
human files, `project.md`), pushed branches, MCP catalogs, the console **secret store**
(`<secrets_dir>/<sec_…>`; written/deleted only by `console/durable/secrets.mbt`), imported skill bytes under `<home>/skills/`, config/keys (`git.token`) and tool
bytes under `<home>/tools/` (written only by `console/durable/tools.mbt` at explicit validated boundaries); registry metadata, secret metadata and tool rows are DB rows. `session.db`/
`usage.db` are Phase 2; Postgres for multi-node/HA is Phase 3. Full rules and limits:
[local-first](../docs/local-first.md#console-state-store-sqlite-wal),
[operations](../docs/operations.md#console-state-store-sqlite-wal), [limitations](../docs/limitations.md).
`just moon-console-musl` proves the static SQLite link (8,702,400 bytes at v0.20.0, `not a dynamic executable`,
with the expected `unixDlOpen` warning); error text that used to name `launches.jsonl` now names
`console.db`.

## Session files: uploads, sources, artifacts

P0/P0.1/P1a/P1b of [ADR 0031](../docs/adr/0031-session-file-io-sources-workspace-artifacts.md) adds the
session file store. Writes stay in `console/launcher/files.mbt`, `human_files.mbt`, `artifact_manifest.mbt`
and `git.mbt`; `console/server` streams uploads into the launcher and reads everything else; `console/core`
config is unchanged (`FileLimits` parses the `LIMES_MAX_*`/`LIMES_UPLOAD_TTL_SECONDS` env vars in the
launcher). File-facts **metadata** is in `console.db` (`file_sessions`, `sources` incl. Git columns,
`human_files`, `artifacts`, `projects`; schema v7, `artifacts.from` may be `declared`, `mode` may be `repo`);
snapshot bytes remain files, human-file bytes and `project.md` stay on the human channel, repo seeds
(including `.git`) stay in `workspaces/`, and the legacy JSON files are import-only.

- **Write ownership.** `console/launcher/files.mbt` writes file-store bytes (upload staging, seeds, snapshot
  blobs, declared snapshots), `human_files.mbt` P1a human-file bytes, `git.mbt` P1b clones/`project.md`,
  `skills.mbt` imported skill bytes, `toolhost.mbt` the managed toolhost container; wave 5 moved tool artifacts
  to `console/durable/tools.mbt` (manifest validation + candidates/active, explicit validated boundaries) and
  the secret store to `console/durable/secrets.mbt` (sole value owner; person-authenticated writes; core-port
  reads). `console/db` writes the metadata rows
  (`file_sessions`, `sources`, `human_files`, `artifacts`, `projects`, tool tables and ADR 0035 registry
  tables), the only DB writer besides its legacy importer. Host-owned file facts live outside the agent-writable record (read-only `/state`; K8s console
  PVC). Human-file bytes are the exception: the human channel (`human/<session>/files/`), read-only at
  `/human` and the `limes-human-channels` claim on K8s; `human_files` rows and `project.md` stay there.
  `git.token` is read only by `git.mbt`. `sessions/<session>/` remains model-writable.
  `scripts/check-console-security.sh` scans `@fs.`/`@afs.` writes and allows durable writes only in
  `console/durable/{retention,mcp_catalog,secrets,tools}.mbt`; it also allow-lists `console/db` for
  `.imported`; no extra write exception, no new package.
- **Create with a pre-launch provider, files, a repository or a project.** `POST /api/sessions` accepts an optional `provider` (an enabled provider name; the console writes the session's `provider_sessions` row before starting it, so the gateway's first lease uses it; unknown 404, disabled 409, blank 400, and the override is removed if the start fails). It also accepts
  `sources: [{"kind":"upload","upload_id":"…"}]`, one `sources:[{"kind":"git", url, ref?}]`, or `project_id`;
  one source mode only (mixed → 400); repo/project creation requires `allow_shell: true` and the files
  capability (400 otherwise; tool-first refused). Shell consent is explicit (P0.1): attaching files never
  ticks/locks **Run commands**; the person ticks it, Create is disabled with a hint (Ctrl/⌘+Enter refused)
  until then, and removing the last file resets it. The handler resolves the session id, validates uploads,
  materializes the seed and saves `file_sessions` + `sources` **before** `launcher.start`, then cleans staging
  and audits `attach`; launch failure rolls back and keeps staging. `request_id` replay returns the original
  session from the newest launch row. Repo/project: calls
  `materialize_repo_source`/`materialize_project_source` (clone incl. `.git`, 40-hex commit, 128 MiB seed cap,
  120 s; instructions → `human/<session>/project.md`), saves `mode="repo"` + one `sources` Git row, then
  starts; clone/materialize failure rolls back, as does launch failure. `project_id` appears in launch record
  and session list/detail only for project sessions.
- **Repository sources and Projects (P1b).** `GET/POST /api/projects`, `GET/PUT/DELETE /api/projects/{id}`
  (exact routes; `Allow` `GET,POST` / `GET,PUT,DELETE`; body `{name, repo_url, ref?, instructions?}`; name
  1–100 bytes no control, URL/ref via validators, instructions ≤16,384 bytes; `PUT` full replace; unknown id
  404 `no project with id "<id>"`; audited). `DELETE` removes only the row. Git URLs `https`/`http`/`file`
  only (no SSH/userinfo/leading `-`); refs branch/tag (shallow `--depth 1`) or 7–40 hex commit; push branch
  1–200 bytes of `[A-Za-z0-9._/-]`, no traversal/`..`/`//`/`.lock`/`refs/`, default `limes/<session>`. Token:
  `LIMES_GIT_TOKEN` → `LIMES_GIT_TOKEN_FILE` → sibling `git.token` of `LIMES_PROVIDER_KEY_FILE` (config-dir
  `git.token`; absent → anonymous; unreadable → error); `LIMES_GIT_USERNAME` default `x-access-token`; passed
  only to the `git` child env, redacted, filtered from session children, never argv/logs/DB/sources/ launch
  records/gateway/agent env; 120 s timeout.
- **Export patch and push (P1b).** `GET/HEAD /api/sessions/{id}/export/patch` returns the host-written
  `workspace.diff` as `text/plain; charset=utf-8`,
  `Content-Disposition: attachment; filename="limes-<id>.patch"`, `nosniff`. **404 only when the host has not
  written `workspace.diff` yet** (`no diff has been written for session "<id>" yet`); a **finished session
  with no changes has an empty `workspace.diff`**, so `/diff` and `/export/patch` return **200 with an empty
  body** (empty attachment); 413 over the 16 MiB bound; unaudited. `POST /api/sessions/{id}/push {branch?}`
  (bad body/branch → 400) requires a repo session (409), not running (409
  `… is still running: stop it before pushing`), a working copy (409
  `the working copy … is gone; nothing to push`), and changes beyond the source commit (409
  `no changes to push: …`; **no remote branch created**). The launcher stages/commits in
  `ephemeral/<session>/work` (`Limes <agent@localhost>`, `limes: session <id>`) and pushes
  `HEAD:refs/heads/<branch>` without force (remote/auth failure → 409, redacted). Success
  `200 {session, branch, commit, pushed:true}`; `git_push` audits true/false; seed, diff and source row
  unchanged.
- **Human files (P1a).** `GET/POST /api/sessions/{id}/human-files` (exact path, `Allow: GET,POST`; trailing
  slash/extra segments 404). `GET` returns `{session, files:[{id, name, path, bytes, sha256, created_at}]}` in
  insertion order (`path` = `/human/files/<name>`), unaudited. `POST` takes `{upload_id}`, checks the files
  capability (400), session scope (404), the K8s human claim (501 when `human_claim` is missing/mismatched;
  local/socket no check), then `attach_human_file`: running session required (409 with the
  `human files need a running session: …` prefix), bad/expired upload → 400, nested names; same name 409,
  count/total 409, per-file/total bytes 413; writes the blob `0644` under `0755` dirs (pre-existing mode
  preserved; agent-readable, **not secret** unlike `0600` DB/staging), inserts the `human_files` row
  (`hf_<24 hex>`), consumes staging on success, rolls back on DB failure, keeps staging on failed attach.
  Success `201 {"file":{…}}`; attaching writes **no** inbox line, changes no source/seed/workspace, and has no
  delete/rename/overwrite endpoint. `GET /api/host` is unchanged; the composer's **Attach file** is enabled
  only when `send_message`, running and `files: true`.
- **Model-declared artifacts (P1a).** The optional `outputs/artifacts.json` is read at snapshot time; a declared
  path under `outputs/` replaces the convention `from: "outputs"` row (declared title wins), one elsewhere
  adds a `from: "declared"` row; malformed/invalid/duplicate/missing/non-regular/symlink/outside entries and
  the manifest itself are skipped; the manifest is capped at 256 KiB and entries at `LIMES_MAX_ARTIFACTS`;
  same-sha keeps the id and updates `from`/`title`, changed sha replaces, history is kept. Declared files over
  `LIMES_MAX_ARTIFACT_BYTES` fail with `too_large: artifact "<path>" …`; rows are saved transactionally. No
  MCP `record_artifact` tool or new binary (the toolhost has no workspace mount); the manifest is
  model-authored input and snapshot rows/bytes are host-owned facts.
- **Upload streaming exception.** `PUT /api/uploads/{id}/content` is the one request body that bypasses the 64
  KiB JSON reader: it streams raw bytes (`application/octet-stream` or absent; 415 for another content type)
  in chunks into `upload_append`, enforces the declared `size` and `LIMES_MAX_UPLOAD_BYTES` (413), verifies
  the hash on finish, and rejects an already-complete upload with 409. `POST /api/uploads` and
  `POST /api/sessions` still use the JSON reader.
- **Capability gate.** `GET /api/host` returns `{"files": <bool>, "host_bridge": null}` on K8s/remote/no bridge
  env, or `{"files": <bool>, "host_bridge": {"url":"http://127.0.0.1:<port>","token":"<64hex>"}}` when the P2
  bridge runs (`start`/`up`); `host_bridge` is never in `/api/health` or any other route. `files` is true for
  the `socket` launcher and for `k8s` with `LIMES_LAUNCHER_STATE_PVC`, false for `none`, legacy local or K8s
  without the claim. When `files` is false, uploads are 400 (capability message naming the missing shared
  state root/claim); create with `sources`/`project_id` is 400 on K8s without the claim and on legacy local,
  while read-only `none` keeps its **501** (`readonly_501`; its read-only check precedes JSON parsing, so even
  an invalid body is 501 there). `POST /human-files` is 400 when `files` is false (composer control disabled
  with a title); on K8s an unreachable human claim is 501.
- **Read surface.** Bounded `GET …/workspace` tree
  (`{session, root, running, diff, entries, skipped, truncated}`) and
  `GET …/workspace/file?path=…[&download=1]` (normalized path, no symlink following, 415 unsupported preview,
  413 over `LIMES_MAX_PREVIEW_BYTES`), `GET …/sources` (`{session, sources}` from `sources`; a Git entry adds
  `url`/`ref?`/`commit` with `path:""`, `bytes:0`, `sha256:""`; `…/sources/{sid}/content` for a Git source is
  400 `source "<sid>" is a git repository, not a downloadable file`), `GET/HEAD …/export/patch`, `GET …/diff`
  (`text/plain; charset=utf-8`; 404 JSON only before the diff; 200 empty for finished no-change),
  `GET/POST …/artifacts` (`{session, artifacts}`; rows from `console.db`, lazy snapshot of `outputs/` into
  `files/<id>/artifacts/` when not running; pin returns `201 {artifact, created:true}` /
  `200 {artifact, created:false}`), `GET …/artifacts/{aid}` and `…/preview`. **Not running** = launch row
  `stopped_at` or `sessions/<id>/meta.json` terminal (`done`, `failed`, `cancelled`, `interrupted`). Downloads
  are `Content-Disposition: attachment` (percent-encoded `filename*`) + `nosniff`; previews are
  `text/plain; charset=utf-8` or raster images only; HTML/SVG are source text, PDFs/Office download-only. IDs
  are `up_`/`src_`/`art_`/`hf_`/`prj_` + 24 lowercase hex (malformed → 400); `created_at`/`expires_at`/`mtime`
  are numeric Unix seconds.
- **Audit.** `console_audit` (append-only; legacy `console-audit.jsonl` imported once) holds **25** actions:
  the eleven session/file actions launch, stop, message, `attach`, `artifact_pin`, `artifact_download`,
  `human_file`, `git_push`, `project_create`, `project_update`, `project_delete` (session/project id +
  success; never bytes, instructions or tokens), plus the fourteen ADR 0035 person registry actions
  (`provider_create`/`update`/`delete`, `mcp_server_create`/`update`/`delete`, `skill_import`/`update`/`delete`,
  `secret_set`/`delete`, `toolhost_start`/`stop`/`restart`; session column empty except a per-session
  provider override; `skill_update` is the 25th action). Schema v6 (ADR 0036) adds a `detail` JSON object
  naming the target (provider/MCP/skill/secret/toolhost name or id; MCP discovery `source:"discover"` vs
  manual `source:"api"`, provider default `source:"default"`, override `{"provider":...}`, skill
  `{"name","enabled"}`; never a secret value), readable through `GET,HEAD /api/audit?limit=&before=` (newest first, default 100, max 500,
  exclusive seq cursor, `{"events":[...],"next_before":...}`); there is no browser Audit view yet. An
  artifact download `GET` audits `artifact_download` with `ok` true/false; `HEAD`
  is metadata only. `human_file` records `ok: true` on success and `ok: false` on a failed attach that reached
  the attach step (malformed body, files-off, unknown session or unreachable K8s human channel is refused
  before the attempt and not audited). `git_push` records `ok: false` for a failed push after auth/scope;
  project create/update/delete record `ok: false` on a failed store step or missing id after body validation.
  Source downloads, previews, `GET …/human-files` and `GET/HEAD …/export/patch` are not audited.
| method and path | handler notes |
|---|---|
| `POST /api/uploads` | JSON `{name, size, sha256?}` → 201 `{upload_id, name, size, expires_at}`; 400 when `files` is false |
| `PUT /api/uploads/{id}/content` | raw streamed bytes → 200 UploadInfo `{upload_id, name, size, bytes, state, sha256, created_at, expires_at}`; 413 over size/limit, 415 wrong content type, 409 already complete, 404 unknown id |
| `DELETE /api/uploads/{id}` | drop staging only (idempotent) → 204 empty |
| `GET /api/sessions/{id}/human-files` | `{session, files}` from `human_files` (`path` = `/human/files/<name>`); unaudited |
| `POST /api/sessions/{id}/human-files` | attach `{upload_id}` to a running session → 201 `{file}`; 409 not running/conflict, 413 too large, 400 bad upload/files off, 501 K8s human channel; audits `human_file` |
| `GET /api/sessions/{id}/sources` | `{session, sources}` from `sources`; no bytes; a Git entry adds `url`/`ref?`/`commit` |
| `GET /api/sessions/{id}/sources/{sid}/content` | attachment from the seed; not audited; a Git source is 400 (`… is a git repository, not a downloadable file`) |
| `GET /api/sessions/{id}/export/patch` | HEAD too: `workspace.diff` as `limes-<id>.patch` attachment, `text/plain; charset=utf-8`, `nosniff`; 404 only before the diff, **200 with an empty body** for a finished no-change session, 413 over bound; unaudited |
| `POST /api/sessions/{id}/push` | person action `{branch?}` → 200 `{session, branch, commit, pushed:true}`; 409 no repo/running/no work copy/no changes/remote failure, 400 bad body/branch; audits `git_push` |
| `GET /api/projects` | `{projects:[{id,name,repo_url,ref?,instructions,created_at,updated_at}]}` newest first |
| `POST /api/projects` | create `{name, repo_url, ref?, instructions?}` → 201 `{project}`; audits `project_create` |
| `GET /api/projects/{id}` | `{project}`; 404 `no project with id "<id>"` |
| `PUT /api/projects/{id}` | full replace (same body) → 200 `{project}`; audits `project_update` |
| `DELETE /api/projects/{id}` | delete only the project row → 204; audits `project_delete` |
| `GET /api/sessions/{id}/workspace` | `{session, root, running, diff, entries[], skipped[], truncated}` |
| `GET /api/sessions/{id}/workspace/file?path=…[&download=1]` | preview or attachment; GET/HEAD |
| `GET /api/sessions/{id}/diff` | `text/plain; charset=utf-8`; 404 JSON only before the host has written it; 200 with an empty body for a finished no-change session; bounded read |
| `GET /api/sessions/{id}/journal` | read-only durable facts (ADR 0037): GET only (other verbs incl. `HEAD` → 405 `Allow: GET`); auth 401 before 404/405; malformed/traversal id 400; unknown session 404 identical to `/events`; launch-only record 200 `{available:false}`; body `{session, available, events, summary, checkpoint, warnings}` — newest 200 valid journal events (`events_truncated` when bounded), summary/checkpoint over the whole journal, chain state, `unknown` starts, waits/task counts, checkpoint `verified`/`stale`/`missing`/`invalid` (lagging = verified + `events_after_checkpoint`; ahead = stale), warnings; no writes/repair/audit row/advice; token holder only (no model route) |
| `GET /api/sessions/{id}/artifacts` | `{session, artifacts}`; lazy `outputs/` + declared-manifest snapshot when not running |
| `POST /api/sessions/{id}/artifacts` | pin `{path, title?}`; 201 `{artifact, created:true}` / 200 `{artifact, created:false}`; audits `artifact_pin` |
| `GET /api/sessions/{id}/artifacts/{aid}` | attachment; GET audits `artifact_download` (ok true/false), HEAD does not audit |
| `GET /api/sessions/{id}/artifacts/{aid}/preview` | safe preview; 415/413 |
| `GET /api/host` | `{"files": <bool>, "host_bridge": null}` or, with the local bridge running, `{"files": <bool>, "host_bridge": {"url":"http://127.0.0.1:<port>","token":"<64hex>"}}`; K8s/remote stays `null` |
| `GET,POST /api/providers`; `PUT,DELETE /api/providers/{name}`; `POST /api/providers/{name}/default`; `GET,PUT /api/sessions/{id}/provider` | person provider registry: list/create/partial update/delete/default/per-session override (read/set/clear); inline `credential:{label?,value}` or `credential_ref` (mutually exclusive); response carries `has_credential` and `credential_health` (never the value); a disabled provider is refused as default/override (409), its overrides are cleared, and GET reports `null`; audits `provider_*` (inline secret also `secret_set`) |
| `GET,POST /api/mcp-servers`; `PUT,DELETE /api/mcp-servers/{name}`; `POST /api/mcp-servers/{name}/discover` | person MCP servers: `tools` optional/`[]`, `artifact?`, allowlist `sessions`, inline credential or `credential_ref`, `enabled`; reserved names and duplicate `artifact.name` across enabled servers refused; create/update make no network probe; **discover** runs a person-triggered bounded `initialize` → `tools/list` (JSON/SSE, `nextCursor` pages) with the stored credential and saves the tools (400 missing credential, 404 unknown, 409 concurrent URL/auth/credential change, 502 upstream, 500 credential-read/DB/save; failure keeps old tools); audits `mcp_server_*` and `mcp_server_update` for discovery (inline secret also `secret_set`) |
| `GET,POST /api/secrets`; `DELETE /api/secrets/{id}` | write-only secret store: metadata/fingerprint list plus `available`/`problem` for the value file; create `{kind,label,value}` → 201 metadata; delete 204, 409 while referenced; audits `secret_set`/`delete` with target `detail` (inline credentials also audit `secret_set`; cleanup after a failed owner write audits `secret_delete`) |
| `GET,HEAD /api/audit` | audit read API (ADR 0036): newest first, `limit` default 100/max 500, exclusive `before` seq cursor; `{"events":[{seq,ts,user,action,session,ok,detail}],"next_before":...}`; auth like every `/api/*` route; no browser view yet |
| `GET,HEAD /api/outbox` | ADR 0037 Phase 4a/4b derived-projection outbox facts (schema v7; two actions: `refresh_mcp_catalogs` → `mcp/catalogs`, `sync_tool_active` → `tools/active`): newest-first `{"summary":{pending,failed,done},"status":"...","limit":N,"rows":[{id,created_at,fact_kind,fact_id,action,target,attempts,status,last_error,detail:{...}}]}`; `status` default `open` (`open`/`pending`/`failed`/`done`/`all`), `limit` default 50/max 200 (400 invalid); `summary` covers every status; `detail` parsed tolerantly (empty/malformed → `{}`); reads only, no audit row, no model route; exact path, `Allow: GET,HEAD` |
| `POST /api/outbox/reconcile` | Strictly person-triggered reconciler: bounded open batch (`limit` default 20/max 100, 400 invalid) oldest first, grouped by action (the handler key); runs each group's handler at most once per batch in first-appearance action order (rows within a group are id order) — `refresh_mcp_catalogs` materializes the derived MCP catalogs, `sync_tool_active` loads DB active tools and syncs the derived active dirs under the process-local `tool_active_lock` — marks only that group's ids done/failed, fails unknown actions with the factual `no reconciler handler for outbox action "<action>"` and leaves them failed for later passes (no head-of-line guarantee for manually seeded unknown rows); 200 facts `{"processed":N,"done":N,"failed":N,"summary":{...},"results":[{id,action,fact_kind,fact_id,status,last_error}]}` even when rows failed — only outbox-table read/mark/summary errors are 500, while an effective-control/registry load failure, active-tool load/sync failure, catalog write failure or unknown action is a failed fact with 200; idempotent for the produced actions; no body required/any body ignored; no audit row, no fact/policy/enablement/grant/toolhost/session/launch change, no toolhost start/stop, no task/tool/LLM retry; `Allow: POST` |
| `GET /api/skills`; `POST /api/skills/import`; `PUT /api/skills/{name}`; `DELETE /api/skills/{name}` | Git-imported skills: list; import `{url, ref?, name?}` → 201 `{imported, skills}` (preflight + rollback on failure; re-import replaces/re-enables); `PUT {enabled}` moves bytes to/from `.disabled-<name>` and returns `{skill}`; delete stages dirs, deletes row, restores on DB failure and removes bytes after success; audits `skill_import`/`skill_update`/`skill_delete` |
| `GET /api/toolhost`; `POST /api/toolhost/start|stop|restart` | managed local toolhost or external override: `{mode,url,image,status,detail,updated_at}`; actions return the same object (200 even for a soft `failed`/`unsupported` + `detail`); audits `toolhost_*` |

The person guide for flow, limits and views is
[local-first#files-and-outputs](../docs/local-first.md#files-and-outputs); state-root/audit/K8s/backup story
is [operations#session-files-and-outputs](../docs/operations.md#session-files-and-outputs). `FileLimits`
defaults: `LIMES_MAX_UPLOAD_BYTES` 32 MiB, `LIMES_MAX_SESSION_SOURCE_BYTES` 128 MiB, `LIMES_MAX_SOURCES` 200,
`LIMES_MAX_ARTIFACT_BYTES` 32 MiB, `LIMES_MAX_ARTIFACTS` 200, `LIMES_UPLOAD_TTL_SECONDS` 3600,
`LIMES_MAX_PREVIEW_BYTES` 2 MiB, `LIMES_MAX_TREE_ENTRIES` 2000 and `LIMES_MAX_TREE_DEPTH` 8. Human files share
the source limits (per-file `LIMES_MAX_UPLOAD_BYTES`, count `LIMES_MAX_SOURCES`, total
`LIMES_MAX_SESSION_SOURCE_BYTES`); the manifest has a fixed 256 KiB cap and is bounded by
`LIMES_MAX_ARTIFACTS`; Git/project sessions reuse `LIMES_MAX_SESSION_SOURCE_BYTES` for the whole seed
(including `.git`) and add fixed bounds (URL 1–2048, ref/branch 200, project name 1–100, instructions 16,384
bytes, clone/push timeout 120 s). `limes-console start` forwards those nine from the host when set;
`serve`/Kubernetes read them from the console container env; the Windows/Kiri launcher does not forward them
yet.

## Hard contract (must not drift)

- HTTP routes, JSON field names, error shapes, status codes; `/api/health` and the static page shell are public;
  every other `/api/*` path authenticates before 404; static paths cannot escape `LIMES_UI_DIST`. API surface:
  `/api/health`, `/api/sessions*`, `/api/uploads*` (`POST /api/uploads`, `PUT /api/uploads/{id}/content`,
  `DELETE /api/uploads/{id}`), `/api/sessions/{id}/sources*`, `/api/sessions/{id}/workspace*`,
  `/api/sessions/{id}/diff`, `/api/sessions/{id}/journal` (GET only), `/api/sessions/{id}/artifacts*`,
  `/api/sessions/{id}/human-files`,
  `/api/sessions/{id}/export/patch`, `/api/sessions/{id}/push`, `/api/projects`, `/api/projects/{id}`,
  `/api/retention*`, `GET,HEAD /api/audit`, `GET,HEAD /api/outbox`, `POST /api/outbox/reconcile`, `GET /api/tools`, `GET,HEAD /api/tool-proposals`, `GET,HEAD /api/tool-proposals/{id}`,
  `POST /api/tool-proposals/{id}/grant|reject|revoke`, `GET /api/host`, and the ADR 0035 person APIs
  `/api/providers*`, `/api/mcp-servers*`, `/api/secrets*`, `/api/skills*`, `/api/toolhost*` (also `HEAD`
  where reads; a skill named literally `import` is addressed by `PUT`/`DELETE /api/skills/import`, while
  `POST /api/skills/import` remains the import endpoint; person bearer token for everything except health; `POST /api/uploads` allows `POST` only,
  `PUT` only for upload content). `POST /mcp` is the separate model-facing control endpoint: internal bearer
  `LIMES_MCP_INTERNAL_TOKEN` plus `x-limes-session-id`, not the person token; any non-POST gets 405
  `Allow: POST` after auth. The proposal POSTs return 200 `{"tool": view}`; `GET /api/tools` is the artifact
  view over DB `mcp_servers` rows with `artifact` metadata while DB tools use `/api/tool-proposals`.
- `POST /api/sessions` accepts an optional opaque `request_id` (1–128 bytes, refused with 400 when blank,
  oversized or not a string). It is stored verbatim with the launch record in `console.db`
  (`launches.request_id`; replay uses the newest row), so repeating the same request returns the first result
  — `201` with the original `session`/`backend`/`containers` plus `"replayed": true` — without starting
  anything, writing a second launch record or consulting quotas. A first-time response carries no `replayed`
  field; a new intent on the same session id is still a `409`. Deduplication covers sequential duplicates
  only: two simultaneous requests are not serialised (the console is single-person), and a reused key
  intentionally returns the first result
  ([ADR 0025](../docs/adr/0025-durable-facts-from-mainstream-engines.md)).
- `POST /api/sessions/{id}/messages` accepts the same optional `request_id` rule (1–128 bytes; 400 when blank,
  oversized or not a string). The key is recorded in `requests.jsonl` beside the session's resolved inbox
  (`human/inbox.jsonl`), one compact `{"request_id":"…"}` line per message; repeating it returns `200` with
  `{"ok": true, "replayed": true}` and appends nothing — no inbox line, continuation or audit row — while a
  first-time response stays `{"ok": true}`. The message is written (the inbox line, or the Kiri continuation
  task) before the sidecar line: if the sidecar write fails the response is a `500` saying the message was
  written but the key was not recorded, so a retry may duplicate it (at-least-once). Keys are per session,
  cover sequential duplicates only (no serialisation; single-person), and a reused key returns the first
  result ([ADR 0025](../docs/adr/0025-durable-facts-from-mainstream-engines.md)).
- `LIMES_*` variables, defaults and error text; the single shared bearer token (`LIMES_CONSOLE_TOKEN`) and
  person label (`LIMES_PERSON_LABEL`, default `person`; `LIMES_CONSOLE_TOKEN_USER` removed); secret-store,
  toolhost and tool-plane env; quotas, retention, audit and launcher variables; removed auth/registry
  variables are ignored.
- Session files and control-plane store: `sessions/<session>/` record files — `meta.json`,
  `memory/transcript.json`, `human/inbox.jsonl` (with sibling `requests.jsonl`), `log/tasks/index.jsonl`,
  `exec.jsonl`, `host.pid`/`.lock`; P1a human-file bytes under `human/<session>/files/<relpath>`
  (`0755`/`0644`; read-only `/human/files/<relpath>`; not secret); P1b `project.md` under
  `human/<session>/project.md` (`0644`, person-authored, read-only `/human/project.md`); `console.db` (+
  `-wal`/`-shm`; schema v7 tables `launches` (optional `project_id`), `console_audit` (25 actions),
  `file_sessions` (`files`/`empty`/`repo`), `sources` (uploads or one Git row with `url`/`ref`/`commit`),
  `projects`, `human_files`, `artifacts` (`from` ∈ `outputs`/`pinned`/`declared`),
  `tools`/`tool_builds`/`capability_grants`/append-only `control_events`, `providers`/`provider_sessions`,
  `mcp_servers`/`mcp_server_sessions`, `skills`, `secrets` (metadata only), `toolhost`, `outbox` (derived-projection
  work rows; never pruned yet), `meta`); snapshot
  blobs under `files/<session>/artifacts/<artifact-id>/…`; upload seeds under `workspaces/<session>/sources/`
  or a repo clone (including `.git`) at `workspaces/<session>/`; upload staging under `uploads/<upload-id>/`;
  tool artifacts under `tools/candidates/<tl_id>/` and `tools/active/<name>/`; imported skill bytes under
  `skills/<name>/` (enabled) and `skills/.disabled-<name>/` (disabled); plus `usage.jsonl`,
  `mcp/catalog.json` and per-session `mcp/catalogs/<session>.json`;
  secret values live in `<secrets_dir>/<sec_<24hex>>` (local `/config/secrets`), `git.token` in the config
  dir, never the state root or DB. Legacy-only (imported once, then `.imported`): `launches.jsonl`,
  `console-audit.jsonl`, `files/<session>/{sources,artifacts}.json` — never the live store for new sessions.
  `console.db` is `0600`, WAL verified, and errors that used to name `launches.jsonl` now name `console.db`.
  The loop never trims or deletes `memory/transcript.json`: on a provider `context-overflow` it adds one
  factual `[harness]` note and retries the next request with a bounded view (system + most recent 8
  messages) while the file stays as the model left it; a second overflow on that view exits 1 with
  `the model call failed: context-overflow`, keeps every transcript message and makes no third request.
  The console's read model only reads the transcript; model/environment split:
  [Freehand check (agent loop)](../docs/architecture.md#freehand-check-agent-loop). Wire actions are
  canonical `exec`, `task` and `done`; `job` and `subagent` remain accepted legacy aliases, and an unknown
  action is refused with `unknown-action: action must be exec, task or done, got: <x>`.
- Security: provider/MCP credential values live only in the console secret store (`0600` files in a `0700`
  dir, outside `$LIMES_HOME`, never mounted into a session), are owned solely by `console/durable/secrets.mbt`
  since wave 5 (writes only from the person-authenticated registry API; reads only via core's
  `SecretReadPort` for leases/person-triggered discovery; no secret value appears in errors, and
  the stable missing/invalid-id/symlink/non-regular/no-dir errors omit the secret-file path —
  some underlying `x/fs` errors may include the operation path and directory-setup errors quote
  `<secrets_dir>`), and leave
  the console only in an internal lease to a session's gateway; they never enter
  `config.json`, `console.db`, audit, catalogs, logs, argv or the agent environment; `GET /api/secrets` and
  create/rotation responses are metadata only. `serve` never prints the environment token, while `start`
  prints its freshly generated token exactly once and no token is written to disk; only allow-listed files are
  written; DB writes via `console/db` (`0600`, host-owned; server writes project/tool/registry rows, no
  files; toolhost never touches it); the declared manifest is model-authored input the snapshot reads
  tolerantly and never treats as instructions; the P1b Git token (also used by skill import) is read only by
  `console/launcher/git.mbt`/`skills.mbt`, enters only the `git` child env, is redacted from errors and never
  appears in argv/logs/DB/sources/launch records/the gateway/the agent; repo URLs reject credentials, SSH and a
  leading `-`; `project.md` is person-authored environment input, not prompt injection, and the agent mount is
  read-only; uploads stream raw bytes past the 64 KiB JSON cap, every other body stays capped; previews never
  execute uploaded content on the console origin (UTF-8 text as `text/plain; charset=utf-8`, raster images
  only; HTML/SVG as source text; everything else attachment download), no token appears in a URL, downloads
  carry `Content-Disposition: attachment` and `X-Content-Type-Options: nosniff`, and paths are normalized,
  workspace-relative, bounded and never follow symlinks; soft stop is explicit per launcher (socket: Engine
  API `kill?signal=SIGUSR1` where `limes` is PID 1; legacy `local`: `host.pid` + SIGUSR1; Kubernetes: 501);
  token comparisons are constant-time. Owner fields are attribution: no per-user visibility filter and no
  admin-only gate, so every session under the home is visible to the token holder.
- `SessionHandle.backend` and the launch record's `backend` (in `launches.record_json`) stay `local` or `k8s`;
  `LIMES_LAUNCHER=socket` (alias `kiri-socket`) is the single-host launcher backend, and
  `LIMES_LAUNCHER=kiri|docker|podman|local` is the legacy host-CLI local runtime profile.
- `scripts/check-console-security.sh` enforces the module boundaries: secret/provider-key names live only in
  `console/launcher`, `console/src`, `console/core/provider.mbt`/`mcp.mbt` and the internal lease/registry
  handlers (`console/server/mcp_internal.mbt`/`registries.mbt`); only launcher/setup spawn a process; writes
  are allow-listed per module (`console/launcher/*` owns the remaining file store, `skills/` and toolhost
  lifecycle; `console/durable/{retention,mcp_catalog,secrets,tools}.mbt` own the durable writes — the secret
  store and tool artifact store moved there in wave 5 — and the scan covers both `@fs.` and `@afs.` writes);
  MoonBack is imported only by `console/server`. No `provider.key` is required by the console. The durable
  secret store (`console/durable/secrets.mbt`) is the sole production secret-value reader/writer: writes only
  from the person-authenticated registry API, reads only via core's `SecretReadPort`/discovery, values never
  in DB/audit/logs/argv/catalog/errors.

### Tool artifact metadata

A person-configured MCP server (`mcp_servers` row) may carry an optional `artifact` object (supplied from
`tool.manifest.json`, through the **MCP** view or `POST /api/mcp-servers`); the console records name, version,
description, runtime, `inputSchema`, permissions, `sourceSha256`, `wasmSha256`, `visibility` on the server row
and serves it read-only at `GET /api/tools` (each artifact's `server` + effective `allowedSessions`:
`"shared"` = no allowlist means all; `"session"` requires a non-empty allowlist). The response is secret-free:
never server URLs, auth headers, credentials, secret ids, secret directories, file paths or the console token.
It records metadata only, never executes tools; the console-managed local toolhost serves active DB tools
([docs/mcp.md](../docs/mcp.md#artifact-metadata-and-get-apitools),
[ADR 0017](../docs/adr/0017-tool-artifacts-and-toolhost.md),
[ADR 0018](../docs/adr/0018-toolhost-lifecycle.md),
[ADR 0035](../docs/adr/0035-person-console-registries-and-toolhost.md)). `GET /api/tools` stays the artifact
view; DB tools are managed via `/api/tool-proposals` and never appear there. The UI's **Proposals** view
(`ui/src/proposals.mbt`, wired in `ui/src/main.mbt`) reads the list, posts grant/reject/revoke, shows facts
(including active `served`), and offers no ranking, auto-grant, edit form or bulk approval; it is separate
from the read-only **Tools artifacts** panel.

### Model-proposed tools (ADR 0033, Phase 1)

The console synthesizes `limes_control` (tool `tool.propose`) when `LIMES_TOOL_PROPOSALS` is on (default) and
`LIMES_LAUNCHER_MCP_INTERNAL_URL` is set; the gateway adds `x-limes-session-id` only for that lease.
`POST /mcp` authenticates with `LIMES_MCP_INTERNAL_TOKEN` + that header, accepts JSON-RPC
`tools/call tool.propose`, and validates/copies the artifact via `console/durable/tools.mbt` into
`<home>/tools/candidates/<tl_id>/` before writing DB rows (the dedicated store moved durable in wave 5;
policy/grants stay server/core). Pure-compute (`permissions_empty`) proposals
auto-activate (`session` scope; shared only with `LIMES_TOOL_AUTO_GLOBAL=1`); capability-bearing ones stay
pending. The person API lists and transitions them (`GET,HEAD /api/tool-proposals`,
`GET,HEAD /api/tool-proposals/{id}`, `POST .../{id}/grant|reject|revoke` → 200 `{"tool": view}`;
400/404/409/500 as elsewhere), with `control_events` (append-only, six actions) separate from `console_audit`.
Active tools are materialized to `<home>/tools/active/<name>/` as a derived outbox-backed projection (`sync_tool_active`, wave 6: DB active rows decide the desired set, candidates are authoritative bytes and the candidate manifest `name` must equal the desired active name, last-good dirs preserved on per-tool failure; grant/auto/revoke/reconcile/startup active-dir work serializes on the process-local `tool_active_lock`; revoke is DB-first, a failed activation rolls back from the DB active set (not blind remove-by-name), and a persistently failing removal leaves a stale dir a hot-reloading toolhost may still serve until a boundary/reconcile succeeds; last-good bytes can still be served while a candidate read fails; failed startup sync does not block the lazy rule); the managed local
`limes-toolhost` container (`LIMES_TOOLHOST_IMAGE`, default `limes-toolhost:dev`; released as
`ghcr.io/xudaotutou/limes-toolhost`) serves them as catalog servers `limes_tool_<name>` at
`http://limes-toolhost:19876/mcp/<name>` while it runs. `LIMES_TOOLHOST_URL` is only an external override
(mode `external`); when no toolhost serves them they are `served:false`, not listed/callable. Per-session
catalogs are `<home>/mcp/catalogs/<session>.json`, and the global file stays the default. The console starts
the managed toolhost itself and reports status at `GET /api/toolhost` / the **Toolhost** view; the toolhost
never reads `console.db`. Reserved names `limes_control`/`limes_tool_*` are rejected on person-created
`mcp_servers` rows. **Proposals** (v0.19.1) is the person capability UI; **Providers**, **MCP**,
**Secrets**, **Skills**, **Toolhost** and **Retention** are the ADR 0035/retention views, and the
session detail carries the per-session provider control (`GET,PUT /api/sessions/{id}/provider`).
**Skills** supports **Disable/Enable** (hidden `.disabled-<name>` bytes are not mounted) and
**Update** (prefilled re-import); multi-skill imports roll back earlier skills on failure and deletes
stage bytes hidden until the row is gone. There is no auto-capture/counter/implicit `reusable`, auto-deopt,
executor routing, workspace tools, partial narrowing, `value_ref` broker or automatic/background MCP server discovery (explicit **Discover tools** exists, as do OAuth refresh, resources/prompts and a stateful SSE client); the manual
`serve <manifest...>` path remains for external artifacts, and `limes-toolhost register` is a manifest-verifying
helper whose registry file is no longer a console input. See
[docs/mcp.md](../docs/mcp.md#model-proposed-tools-adr-0033-phase-1),
[ADR 0033](../docs/adr/0033-model-proposed-tool-sedimentation.md) and
[ADR 0035](../docs/adr/0035-person-console-registries-and-toolhost.md).

## Decisions

- **Home and config are separate.** Home is `$LIMES_HOME` else `~/.limes` (`%USERPROFILE%\.limes` on Windows);
  `config.json`, the console-owned `secrets/` store and optional `git.token` live in the platform config dir
  (outside the home; `secrets/` is mounted rw at `/config/secrets` into the console container only), so a
  read-only home mount never exposes credentials. Linux `start` also refuses `$HOME` itself, `/`, `/root`
  and `/tmp` as the state home; the normal dedicated `~/.limes` default keeps working.
- **Single-person auth**: `LIMES_CONSOLE_TOKEN` shared bearer; `LIMES_PERSON_LABEL` (default `person`;
  `LIMES_CONSOLE_TOKEN_USER` removed) labels owner/audit/ledger; constant-time compare. No per-user
  identities, roles, alternate modes or admin endpoints; owner is attribution and quota input, not access
  control; CLI/other-console sessions may be ownerless. Registries and the secret store are person-managed;
  the model has no write path.
- **One MoonBack contact point**: only `console/server` imports `moonbitlang/moonback`; config/launcher/session
  logic is framework-free.
- **Two session readers**: Rust `limes-session` (CLI, `limes watch`) and MoonBit `console/session`; golden
  harness + fixtures pin parity; unification is future work.
- **One environment parser**: `console/core` parses all `LIMES_*` (incl. launcher aliases,
  runtime/user/SELinux/pull); the launcher gets mapped settings.
- **Containerized console**: always a container in a deployment (`limes-console:dev` is the local slim image
  without `kubectl`; `limes-console-k8s:dev` / the published GHCR image is the full Kubernetes build). The host
  entry writes config + key outside the home, probes runtime/socket/images
  and starts the container on `limes-console-net` (no `provider.key`; `/config/secrets` rw; the console starts
  the managed `limes-toolhost` container); `start` prints the token once (never on disk or in a URL);
  `serve` is the in-container entry and starts without a provider; K8s runs the same image with
  `LIMES_LAUNCHER=k8s`: provider leasing is supported without a key Secret (lease-only validation; a
  configured key source is ignored with a startup warning), the console secret store is the
  `limes-console-secrets` PVC at `/config/secrets` (init container `limes-console-secrets-perms`), and
  only K8s toolhost lifecycle/skill delivery stay pre-v0.21 (out of scope, ADR 0035)
  ([ADR 0030](../docs/adr/0030-containerized-console-and-socket-launcher.md)).
- **Launcher backends**: socket launcher (`LIMES_LAUNCHER=socket`, alias `kiri-socket`) speaks the Engine API
  over a Unix socket (`LIMES_LAUNCHER_PROFILE=kiri|docker|podman`); shared `limes-console-net`;
  `LIMES_LAUNCHER_HOST_HOME` is the daemon-visible state root (only workspaces under it accepted); rootless Podman
  `keep-id` on the console and session agent + gateway (rootful Podman, Docker and Kiri omit it), SELinux `:z`
  profile-based; `k8s` creates Pods, `none` is read-only; legacy
  `local`/`kiri`/`docker`/`podman` stay for compatibility/tests.
- **Runtime profiles**: Kiri default, Docker fallback, Podman supported; all pass `--user <LIMES_LAUNCHER_USER>`
  (default `1000:1000`; verified on Kiri 0.3.3 with `1000:1000`/`0:0`); Kiri is root-equivalent and its agents
  are downweighted.
- **Remaining main file store in `console/launcher`; SQLite store is the adapter package behind `console/repo`.** Only
  `files.mbt` (+ `git.mbt` for P1b, `human_files.mbt`, `artifact_manifest.mbt`, `skills.mbt`, `toolhost.mbt`) writes
  bytes/containers in the launcher; the server streams uploads in and calls launcher modules for skill/toolhost side
  effects; `console/durable` writes derived `<home>/mcp` catalogs and removes old `ephemeral/` copies (plus, since
  wave 5, tool candidates/active under `<home>/tools/` and the full secret store, and reads the usage ledger);
  `console/core` writes no files. Materialization runs in
  `POST /api/sessions` before `launcher.start`; file/repo/project sessions need
  `allow_shell: true` from the person's **Run commands** tick (P0.1/P1b), with `fsWrite = allow_shell`
  ([ADR 0031](../docs/adr/0031-session-file-io-sources-workspace-artifacts.md)). `console/repo` owns the
  control-plane persistence use cases (server/launcher direct `@db` is 0/0), and `console/durable` owns the
  journal/checkpoint/transcript read model (`GET /api/sessions/{id}/journal`) plus the Phase 3/5 file adapters
  (retention, usage-ledger read, MCP catalogs, the full secret store, the tool artifact store); the **remaining
  main** file store (`files.mbt`, `human_files.mbt`, `artifact_manifest.mbt`, `git.mbt`, `skills.mbt`) still lives
  in `console/launcher` (Phase 2 not complete; wave 5 moved the secret store and tool store). Host file facts =
  `console.db` rows + `files/<session>/artifacts/` blobs; `GET /api/host` reports `files` + `host_bridge` (P3
  connectors pending).
- **P1a human files / declared artifacts (ADR 0031 P1a).** Separate data class (`human_files` rows + bytes under
  `human/<session>/files/`, read-only `/human/files/<name>`, `limes-human-channels`; not secret), written only
  for a running session; not sources, no auto message, source limits, nested names, overwrite 409, no delete;
  `human_file` seventh action. `record_artifact` is the optional model-written `outputs/artifacts.json`
  manifest (not an MCP tool; the toolhost has no workspace mount), validating to `from: "declared"` snapshots
  (a declared path under `outputs/` replaces the convention row; malformed/symlink/outside/duplicate entries
  and the manifest are skipped; 256 KiB / `LIMES_MAX_ARTIFACTS`); `outputs/` and pin unchanged; an MCP call is
  future.
- **P1b Git/Projects/patch/push (ADR 0031 P1b).** `git` is a console-image control-plane dependency; clone/push
  in `console/launcher/git.mbt` with a console-side token (`LIMES_GIT_TOKEN` → `_FILE` → config-dir
  `git.token` → anonymous, where config-dir `git.token` is found via the secret dir's parent or
  `LIMES_CONSOLE_CONFIG_DIR`; `LIMES_GIT_USERNAME`, redaction, env filtering). One source mode; seed at
  `workspaces/<session>/` incl. `.git` (excluded from `workspace.diff`); `sources` Git row (`url`/`ref`/40-hex
  `commit`); `mode="repo"`. Projects: `projects` rows (`prj_<24 hex>`) + `project_id` in launch record +
  `project.md` on the human channel (not prompt-injected; no live checkout; delete row only). Push is
  person-only (no force; 409s; `git_push` audit); no PR/`gh`, SSH, force, zip or model push.
- **SQLite WAL `console.db` (Phase 1 + schema v2/v3/v4/v5/v6/v7, ADR 0032/0033/0035/0036/0037).** `console/db` is the
  SQLite adapter (only SQLite caller) behind `console/repo`; schema v1–v7, migrations, importer; the v7 outbox
  and person-triggered reconciler (`GET,HEAD /api/outbox`, `POST /api/outbox/reconcile`) cover two derived
  projections, MCP catalogs and tool active dirs (Phase 4a/4b; rows never pruned yet; no auto retry or UI);
  WAL needs local
  POSIX FS and one writer (one replica; K8s single-node Phase 1); DB/snapshots on `limes-console-state`, human
  bytes/`project.md` on the human claim, seeds on the shared claim. Session records, usage ledger, human
  channel, seeds, remote branches, catalogs, secret values, skill bytes, config/keys and tool bytes stay
  files; the person registries are DB rows; `human_files` rows + human bytes + `tools/` + `skills/` + the
  secret store back up with the DB; `session.db`/`usage.db` Phase 2, Postgres Phase 3
  ([ADR 0032](../docs/adr/0032-sqlite-wal-control-plane-store.md),
  [ADR 0033](../docs/adr/0033-model-proposed-tool-sedimentation.md),
  [ADR 0035](../docs/adr/0035-person-console-registries-and-toolhost.md)).
- **Person registries in the console, not files (ADR 0035).** Providers, MCP servers, skills (metadata),
  secret metadata and toolhost live in `console.db` v5; secret values live in the console secret store
  (`LIMES_CONSOLE_SECRETS_DIR`, local `/config/secrets`), write-only and referenced by `credential_ref`; MCP
  `tools` may be `[]`; skills import from Git into `<home>/skills/` and mount read-only at `/skills` in
  local/socket sessions; the managed local `limes-toolhost` runs from `ghcr.io/xudaotutou/limes-toolhost`
  (dev tag `limes-toolhost:dev`) with `LIMES_TOOLHOST_URL` only as an external override. Old
  operator-role files/envs are deleted, not imported; K8s toolhost lifecycle and skill delivery are out of scope.

## MoonBack findings (0.9.0)

Verified against a real server over loopback; historical notes from the port, when the Rust/Axum console
defined the contract. The MoonBit adapter owns current behaviour; golden transcripts pin the contract.

- **Middleware runs on unmatched paths.** `App::dispatch_request` picks `default_handler` when no route matches
  and wraps it with the app middleware chain, so "authenticate every `/api/*` before 404" is enforceable at
  the app level.
- **Wrong methods are not 405.** The router returns `None` for a known path with an unmatched method, which
  reaches the default 404. A route-guard middleware (after auth) restores the 405/Allow semantics the original
  Axum console exposed; the golden transcripts pin the exact headers and ordering.
- **Catch-all is `/*name` and is method-specific.** The server does not route `POST` to a catch-all; the guard
  handles non-GET shell requests.
- **Request bodies are buffered by default.** `req.body.text()/json()/binary()` read everything. The console
  uses `req.body.reader(no_buffer=true)` with a 2 MiB raw bound and field limits: `text` and `task` at 64 KiB,
  so an exactly-64 KiB string is accepted and 65537 bytes is 413, matching the original contract.
- **Port 0 works**, and `server.local_addr()` reports the chosen port; startup lines are written and flushed so
  a container log sees the address before shutdown.
- **Graceful shutdown works**, but the MoonBit toolchain's global cancellation handler did not deliver `SIGTERM`
  reliably on Linux (exit 143). `console/src/shutdown.c` records SIGINT/SIGTERM and lets the MoonBit watcher
  cancel the serving task group; MoonBack drains connections. The runtime signal handler is disabled; Windows
  uses `SetConsoleCtrlHandler` in the same shim.
- **MoonBack's unstable static middleware was only the Phase 0 shortcut.** It percent-decodes and rejects
  traversal, but its 404/redirect/header details differ from Axum; the production adapter owns the
  contract-pinned resolver.

## Known gaps / limits

- **Session file I/O is P0/P0.1/P1a/P1b plus ADR 0032 metadata, covered offline and in the CI Docker smoke, not
  live-recorded.** Store, routes, uploads, previews, traversal, limits, audit, host layout, shell consent, K8s
  shapes, P1a files, declared manifest and P1b repo/Projects/patch/push are covered by console/UI tests and
  the Docker/CI-only `tests/console_container_tests.sh` files phase (DB, human file, declared artifact, repo,
  patch, push, project); no live Docker/Podman/K8s file run recorded.  Not built: host mounts, live sync,
  arbitrary browser paths, secret-include override, K8s/remote bridge, Git via bridge, zip, model folder
  access, persisted grants/paths, PR/`gh`, SSH, force push, live checkouts, multi-repo/GitHub App, P3
  connectors, mid-session source changes, rich/PDF previews, human-file delete/rename/overwrite, automated
  pruning (full list in [limitations](../docs/limitations.md)). Session records stay model-writable; file
  facts/human files do not. Windows/Kiri `tools/limes-launcher` does not forward file-limit env vars yet. See
  [docs/limitations.md](../docs/limitations.md).
- **The control-plane store is Phase 1 + schema v2/v3/v4/v5/v6/v7 (`console.db`).** Session records and the usage
  ledger are files (`session.db`/`usage.db` are Phase 2); Postgres and multi-node/HA are Phase 3; K8s is
  single-node with one console replica (the toolhost's RWO `limes-console-state` mount is single-node too).
  WAL needs local POSIX FS (no NFS/SMB/RWX; Windows/Kiri state root on WSL ext4/Kiri, not DrvFs). Legacy
  import is one-time and forward-only (`.imported`); migration is forward-only; an older console refuses a
  newer DB (keep a pre-upgrade backup). Backups of `console.db` (`.backup`/`VACUUM INTO`, or stop and copy DB
  + `-wal`/`-shm`) plus the console **secret store**, human channel, repo seeds, snapshots,
  `tools/candidates/` + `tools/active/`, imported `skills/` and session records are the person's job; a
  namespace/PVC delete loses the DB/tool history; pushed branches live in the remote and `git.token` is a
  separate secret. No automated DB pruning or inspect/backup command; no human-file delete in P1a.
  Eight console packages (`src`, `server`, `core`, `launcher`, `session`, `db`, `repo`, `durable`) / twenty
  tracked interfaces; `console/db` is the SQLite adapter behind `console/repo`
  (`moonbit-community/sqlite3@0.2.5`; SQLite 3.49.1, static link); production `console/core` is off
  `console/db` and filesystem-free (ports installed at composition); `console/durable` owns the read model
  (journal/checkpoint/transcript) with `GET /api/sessions/{id}/journal` plus the retention, usage-ledger
  read, MCP-catalog adapters and, since wave 5, the full console secret store (read/health + write/delete)
  and the tool artifact store (manifest validation + candidates/active) — no browser journal UI, and the
  **remaining** main file store (`files.mbt`, `human_files.mbt`, `artifact_manifest.mbt`, `git.mbt`,
  `skills.mbt`) and toolhost lifecycle remain in `console/launcher` (Phase 2 not complete; tool manifest
  validation now lives in durable rather than core). ADR 0037 Phase 4 is partial (Phase 4a/4b): the schema-v7 outbox and
  person-triggered reconciler cover two derived projections — MCP catalogs (`refresh_mcp_catalogs`) and
  tool active dirs (`sync_tool_active`) — while other cross-store projections, outbox
  pruning/retention, an outbox/reconciler UI and a background/automatic reconciler remain debt (rows are
  never pruned yet; startup explicit boundaries sync active dirs before the existing lazy toolhost rule,
  materialize the catalogs and may resolve open rows, then warn when pending+failed > 0). The old
  "tool revoke removes the active directory before the DB revoke" gap is replaced by DB-first revoke +
  visible pending repair: a persistently failing active-dir removal can leave a stale dir a hot-reloading
  toolhost may still serve until a boundary/reconcile succeeds (catalog no longer advertises it; failed
  fact visible; person can retry); if the catalog refresh also fails the old catalog stays; last-good active
  bytes can still be served while a candidate read fails; `lstat` non-not-found errors are treated as
  `Unknown`/absent (EACCES/EIO edge; a sync could mark done with inaccessible remnants); a failed startup
  sync does not block the lazy rule; candidate read is lstat-then-read (TOCTOU); the toolhost scans
  hidden/symlinked entries (pre-existing); active-dir work is serialized by a process-local lock only (one
  console process per home; no cross-process lock); a failed activation rolls back from the DB active set
  (not blind remove-by-name); the pre-existing
  toolhost start/stop-before-row gap remains and is not covered by the outbox. No outbox row or
  `last_error` is exposed through a model route, prompt, tool, capability or catalog; the outbox API is
  person-token only and adds no new mount (locally the agent gets `<home>` read-only at `/state`; `console.db`
  is `0600` there, so readability follows the existing uid/permissions and mount boundary, ADR 0032).
  Model-proposed tools have no auto-deopt/executor routing/workspace tools/partial narrowing
  (Proposals is the person capability UI); the toolhost image is published (`ghcr.io/xudaotutou/limes-toolhost`)
  and managed locally by the console. See [docs/limitations.md](../docs/limitations.md).
- **ADR 0035 registries on K8s are partial by plan.** `console.db` holds providers/MCP servers/skills/secret
  metadata wherever the console runs; K8s wires the console secret store (`limes-console-secrets` PVC at
  `/config/secrets`) and supports provider leasing without a key Secret, while K8s toolhost lifecycle and
  skill delivery remain out of scope (the manifests keep the toolhost-example and skills ConfigMap shape).
  Automatic/background MCP discovery, OAuth refresh-token
  custody, secret reveal/history, per-user RBAC, non-Git skill sources and migrating old v4 registry files are
  not implemented. The managed toolhost status is reported state (startup/actions), not a health supervisor.
  See [docs/limitations.md](../docs/limitations.md#runtime-loop-and-sandbox).
- **Real-runtime coverage predates the containerized console.** Recorded real-runtime evidence is the
  host-native AlmaLinux 9.9/Kiri 0.3.3 control plane and the Windows/Kiri socket E2E. The containerized
  bootstrap has fake-Engine tests and the Docker/CI-only smoke, not a live Docker/Podman run. Not run: a real
  model over HTTPS (mock used), a desktop browser, live Docker/Podman/kubectl runtimes, the Kiri k3s channel.
  See [docs/limitations.md](../docs/limitations.md).
- **Root-console ownership is Linux-only and assumes the image user.** Root bootstrap runs the console container
  as `0:0` and chowns writable dirs; a custom image whose gateway user is not `1000:1000` needs audit
  ownership adjusted out of band. Non-root runs as host uid:gid with the socket group (Kiri also gets group `0`)
  and never chowns, so its uid (or rootless Podman `keep-id`) must match what the container writes as.
- **`setup`/`start` browser opening is untested on a desktop.** Path containment, secret-dir creation, config/
  secret permissions, token generation, container argv/env/mounts and browser command selection have tests; the
  recorded AlmaLinux 9 run used `--no-open`. K8s stays the env-driven `serve` path.
- **Windows native and `.cmd`/`.bat` handling are implemented but not exercised** on this Linux host. Windows
  paths, `%APPDATA%`/`%USERPROFILE%`, browser and console-control branches are tested purely where possible;
  POSIX `0600`/`0700` modes are not enforced by the Windows branch.
- **Credential/user mapping on rootless Podman (`keep-id`) and non-1000 hosts is not proven.** Agents run as
  `LIMES_LAUNCHER_USER` (default `1000:1000`); rootless Podman adds `--userns=keep-id` to the console, agent and
  gateway, while rootful Podman (root bootstrap) omits it. Root bootstrap (including rootful Podman) chowns
  session/ephemeral/audit dirs; non-root does not, so home, session and human mounts must agree with the
  mapped uid. AlmaLinux 9 Kiri used user 1000; a non-1000 host user, rootless Podman `keep-id` and the Linux
  bootstrap's root/non-root paths are unit-tested, not live-verified.
- **The black-box contract harness runs in golden mode.** 43 cases with fake runtimes compare the MoonBit binary
  against `console/tests/golden/`; CI and release run it alongside the loopback smoke, but neither is in
  `just check`. Runtime-protocol differences are advisory unless `--strict-runtime-protocol`; Unix-only cases
  skip on non-POSIX. New or changed cases are recorded with `--record-golden` (explicit selection, manifest
  `recordedFrom`; [ADR 0024](../docs/adr/0024-candidate-recorded-goldens.md)); oracle modes remain for a
  supplied Rust binary.
- **Installers and signed binaries are out of scope.** The console is built from source or shipped as a
  container image; no host installer or signed binary is produced.

See [docs/limitations.md](../docs/limitations.md) for the tree-wide list and
[docs/local-first.md](../docs/local-first.md) for the person-facing version.
