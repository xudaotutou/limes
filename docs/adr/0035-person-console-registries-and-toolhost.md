# ADR 0035 — Person, not operator: console-managed registries, secrets, skills and toolhost

Status: accepted
Date: 2026-12-23
Related: [ADR 0016](0016-console-provider-management.md) (provider registry/lease),
[ADR 0017](0017-tool-artifacts-and-toolhost.md) (tool artifacts/toolhost),
[ADR 0022](0022-moonbit-first-language-policy.md) (language policy),
[ADR 0029](0029-wasm-tools-closed-loop-and-no-typed-tools-import.md) (no typed `tools`
import), [ADR 0030](0030-containerized-console-and-socket-launcher.md) (containerized
console and launcher), [ADR 0032](0032-sqlite-wal-control-plane-store.md) (`console.db`),
[ADR 0033](0033-model-proposed-tool-sedimentation.md) (model-proposed tools),
[ADR 0034](0034-local-host-bridge.md) (P2 host bridge)

## Acceptance

Approved by the person on **2026-12-23**, in a rapid-iteration phase with **no migration or
compatibility layer** (fresh state; old operator files/envs are deleted, not imported):

1. **Console manages secrets; the DB references them.** Person enters provider/MCP secrets
   in the console (or sets them via the API); values live in a console-owned secret store
   outside `console.db` and outside the agent's reach; `console.db` stores only secret
   metadata and references. Secrets never enter the DB, audit, logs, argv, agent env or
   session records.
2. **Toolhost runs from a new dedicated image, managed by console** (local/socket first).
   **Kubernetes is explicitly out of scope for this iteration.** The operator-provisioned
   toolhost instruction disappears; `LIMES_TOOLHOST_URL` remains only as an external
   override for tests/advanced deployments.
3. **Skills are imported from Git** by the person through the console. Skill bytes are
   host-owned files under `<home>/skills/`; the DB stores metadata; the host keeps indexing
   `/skills` per run; sessions receive `/skills` read-only from the local launcher.
4. **`console_audit` grows** with person registry actions (providers, MCP servers, skills,
   secrets, toolhost); it remains the one append-only person-action audit log.
5. **MCP servers can be stored before discovery.** Adding a server stores its URL/auth/tools
   (tools may be empty); the person supplies the tool list, and later discovery can fill it.
   No console-side network probe is required in this iteration.
6. **Delete the old operator paths**: `LIMES_PROVIDER_CONFIG_FILE`,
   `LIMES_PROVIDER_SECRETS_DIR`, `LIMES_PROVIDER_KEY_FILE`/`provider.key` requirement,
   `LIMES_MCP_CONFIG_FILE`, `LIMES_MCP_SECRETS_DIR`, `LIMES_LAUNCHER_SKILLS_CONFIGMAP`
   operator mounting and the file-registry fallbacks. `serve`/`start` work without a
   pre-provisioned key; the person configures providers in the console.
7. **Immediate terminology change**: `operator` becomes **person** everywhere current
   (env `LIMES_PERSON_LABEL`, default `person`, docs, UI, audit labels); historical ADRs and
   release notes keep their dates and wording, and this ADR records the change.
8. This single ADR covers the change; implementation follows in v0.21.0.

## Context

v0.20.0 split "operator" into three unrelated things: the single person (audit label), the
person who edits provider/MCP/skills files and pre-provisions a toolhost, and the person who
grants tool capabilities. The second is not a real role in a single-person runtime, and it
caused platform divergence: Linux `start` mounted MCP registry/secrets and forwarded tool
env but not skills; the Windows/Kiri launcher mounted neither registry/secrets nor skills and
forwarded no tool env/quotas/limits; K8s used ConfigMaps/Secrets; every new platform needed
a new mount/path mapping. The registries themselves were not durable in SQLite: ADR 0032
kept MCP registry/catalog, provider registry/keys, skills and toolhost configuration as
files, so the new tools/grants rows in `console.db` were only part of the picture.

## Decision

### 1. One principal: person

- `LIMES_PERSON_LABEL` (default `person`) labels the one authenticated principal in owner,
  audit and gateway ledger fields. Single bearer token; no RBAC; no operator role.
- `LIMES_CONSOLE_TOKEN_USER`/`operator` are removed. UI copy, help and current docs say
  person; historical ADRs/release notes remain as written.

### 2. Console owns registries in `console.db` schema v5

`PRAGMA user_version = 5`. v4 is the last file-backed registry schema.

| table | holds |
|---|---|
| `providers` | LLM provider metadata: `name` PK, `base_url`, `style`, `api_tags_json`, `anthropic_version`, `credential_ref`, `is_default`, `enabled`, timestamps |
| `provider_sessions` | per-session provider override (`session` PK, `provider`) |
| `mcp_servers` | MCP server metadata: `name` PK, `url`, `auth_header`, `credential_ref`, `tools_json`, `artifact_json`, `enabled`, timestamps |
| `mcp_server_sessions` | per-server allowlist rows; no row = all sessions |
| `skills` | skill metadata: `name` PK, `description`, `source` (`git`), `source_url`, `source_ref`, `commit`, `manifest_sha256`, `enabled`, timestamps |
| `secrets` | secret metadata only: `id` (`sec_<24 hex>`), `kind`, `label`, `fingerprint`, timestamps; **never the value** |
| `toolhost` | singleton (`id=1`): `mode` (`managed`/`external`), `url`, `image`, `status`, `detail`, `updated_at` |

- `secrets` values live in `<secrets_dir>/<id>` (`0600`, dir `0700`), where `secrets_dir` is
  `LIMES_CONSOLE_SECRETS_DIR` (the containerised local path is `/config/secrets`, outside
  `$LIMES_HOME`). The console is the only writer; the agent never mounts it. The DB, audit
  and catalogs only ever carry `credential_ref = <secret id>`.
- Tool artifact bytes stay under `<home>/tools/`; skill bytes under `<home>/skills/`;
  catalogs remain derived files `<home>/mcp/catalog.json` and
  `<home>/mcp/catalogs/<session>.json`.
- The v4→v5 migration also rebuilds `capability_grants` so `grant_kind` is
  `auto|person`; legacy `operator` values are rewritten to `person` (the
  v4-only constraint is not kept).

### 3. Provider and MCP control

- Provider lease (`POST /internal/provider/lease`) and MCP lease/policy
  (`POST /internal/mcp/lease`, `/policy`) keep their existing wire shapes; they read
  `providers`/`provider_sessions` and `mcp_servers`/`mcp_server_sessions` from `console.db`,
  and resolve a referenced secret file. A lease is still the only place a plaintext
  credential leaves the console.
- Effective MCP control is still: DB MCP servers + active DB tools (`limes_tool_<name>`) +
  synthesized `limes_control`; reserved names `limes_control`/`limes_tool_*` are refused on
  person-created servers. The gateway remains the lease/policy authority; catalogs stay
  derived and agent-read-only.
- Person APIs: `/api/providers`, `/api/providers/{name}`, `/api/providers/{name}/default`,
  `/api/sessions/{id}/provider`, `/api/mcp-servers`, `/api/mcp-servers/{name}`,
  `/api/secrets`, `/api/secrets/{id}`, `/api/skills`, `/api/skills/import`,
  `/api/skills/{name}`, `/api/toolhost`, `/api/toolhost/start|stop|restart`. Existing
  `/api/tools` remains the read-only artifact view over MCP entries carrying `artifact`
  metadata; DB tools stay on `/api/tool-proposals`.
- MCP servers can be created with no tools (`tools: []`); the person may supply
  `{name, description?, inputSchema?}` entries, and discovery can be added later.

### 4. Skills from Git

- `POST /api/skills/import {url, ref?, name?}` clones a repository (https/http/file; token
  rules of the console's Git support), validates skill directories (`SKILL.md` with
  `name`/`description`), copies them under `<home>/skills/<name>/` (safe paths, limits, no
  symlinks), and writes/updates `skills` rows. Names are unique; a re-import replaces the
  same name. `DELETE /api/skills/{name}` removes row and directory. No model write path.
- The local launcher mounts `<home>/skills` read-only at `/skills` in every session; the
  host still scans it once per run into `<session>/skills/index.json` and the prompt only
  points at that index. No prompt injection, no auto-selection.
- Compose keeps its own `SKILLS_DIR` bind for console-less single-session runs; K8s skills
  delivery is out of scope this iteration.

### 5. Secret store

- `POST /api/secrets {kind, label, value}` writes `<secrets_dir>/<id>` (0600), stores
  metadata + fingerprint in `secrets`, returns metadata only. `GET /api/secrets` returns
  metadata only; `DELETE /api/secrets/{id}` refuses while referenced. Providers/MCP servers
  reference secrets by id via `credential_ref`; their create/update APIs accept either an
  inline `credential: {label?, value}` (auto-creates/rotates a secret) or an existing
  `credential_ref` id (mutually exclusive), omitted = keep, `null` = clear.
- `setup`/`start` no longer require or write `provider.key`; the local gateway always gets
  the console lease configuration (`LIMES_LAUNCHER_PROVIDER_LEASE=1` + internal URL/token).
  `serve` starts without a provider; lease requests fail clearly until a provider exists.
  Legacy gateway env keys remain only for console-less Compose/manual gateway deployments.

### 6. Toolhost: managed local container from a dedicated image

- Keep the separate toolhost process boundary: `limes-toolhost` still has no DB, compiler,
  provider/Git/MCP key and still verifies manifest/Wasm digests; it reads only the
  materialized `<home>/tools/active` directory.
- A dedicated published image, `ghcr.io/xudaotutou/limes-toolhost` (built from
  `deploy/container/Containerfile.toolhost`; local dev tag `limes-toolhost:dev`), runs it.
- The console's socket launcher manages the local container: name `limes-toolhost` on
  `limes-console-net`, read-only `<host_home>/tools/active:/tools`, no host port, labels
  owned by the console, `serve --tools-dir /tools --listen 0.0.0.0:19876`. It starts it
  (idempotently) when the console starts or on `POST /api/toolhost/start`, reports status
  at `GET /api/toolhost`, and `down` stops it. `LIMES_TOOLHOST_URL` overrides the URL for
  tests/hand-run toolhosts and sets `mode=external`.
- K8s toolhost management, sidecars and manifests are **out of scope** for this iteration;
  existing K8s manifests/docs are unchanged or marked not updated.
- Active DB tools are served at `http://limes-toolhost:19876/mcp/<name>` on the socket
  network; when the managed toolhost is unavailable (e.g. missing image) the status says
  so and active tools remain unserved until it starts.

### 7. Audit

`console_audit` gains person actions (the full set is fixed in `console/core/audit.mbt` and
docs): provider create/update/delete; MCP server create/update/delete; skill import/delete;
secret set/delete; toolhost start/stop/restart. Existing eleven actions are unchanged;
`launches`/`control_events` are unchanged.

### 8. Deleted operator files/envs

Removed without compatibility: provider registry file/env, provider secrets dir, MCP
registry file/secrets dir, `LIMES_PROVIDER_KEY_FILE`/`provider.key` requirement for the
console, `LIMES_LAUNCHER_SKILLS_CONFIGMAP` in local flows, and the operator copy in UI,
help, current docs and tests. `git.token` remains a config-dir secret for Git operations
(and `LIMES_GIT_TOKEN[_FILE]` for `serve`/K8s). The legacy gateway `LIMES_API_KEY`/
`LIMES_GATEWAY_KEY_FILE` path remains only for console-less Compose/manual gateway use.

## Freehand check

- **Model keeps**: task, tool proposals, choosing tools/skills from the derived catalog and
  index, reading skill files it decides it needs.
- **Environment enforces**: person-owned registries and secret store; console validation and
  catalog derivation; gateway credential leases; toolhost digest verification and
  capability grants; agent has no DB, no secrets, no host path.
- **Facts over policy**: console shows real provider/MCP/skill/toolhost state and errors; no
  ranking, recommendation, auto-registration, auto-grant or auto-capture. Pure-compute
  auto-activation policy is unchanged; person grants capabilities and confirms overwrites,
  folder picks and pushes.
- **Model visibility**: derived catalog and skills index only; never secrets, other
  sessions' allowlists or host paths.

## Consequences and limits

- The console owns more state and writes secrets; its secret dir and `console.db` backups
  must be protected alike. Secret material remains outside the DB.
- Local launchers shrink to state/config/socket/bridge; Windows/Kiri parity improves because
  registries, skills and toolhost no longer depend on host mounts/env forwarding.
- K8s is not updated in this iteration: registries are DB-managed on the console PVC, but
  toolhost lifecycle and K8s skill delivery keep their prior/limited shape until a later
  ADR. No multi-node/HA; SQLite WAL still needs local POSIX storage.
- No OAuth refresh-token custody, marketplace, auto-discovery, auto-capture, model
  self-approval, per-user RBAC, or secret values in the DB.
- No migration from v4 file registries (rapid-iteration decision); old files/envs are
  deleted. `console.db` fresh at v5 (a v4 DB adds the new empty tables; no registry import).

## Update 2026-12-25 — K8s console secret store and provider lease

K8s secret-store wiring is no longer out of scope: `deploy/console.yaml` adds a dedicated
`limes-console-secrets` RWO PVC mounted at `/config/secrets` (env
`LIMES_CONSOLE_SECRETS_DIR=/config/secrets`) and an init container that owns/chmods the mount
to `1000:1000` `0700` before the non-root console starts. A console provider lease no longer
requires a provider-key source on K8s (`validate_k8s_settings` accepts lease-only config);
when a key source is still configured under lease, startup warns once that it is ignored.
K8s toolhost lifecycle and skill delivery remain out of scope. See
[ADR 0036](0036-console-audit-detail.md) for the schema-v6 audit detail/read API.

## Update 2026-12-26 — lazy optional toolhost, slim local image, archived K3s and legacy docs

The toolhost is now **optional and lazy** on the local socket path: with no materialized tool
under `<home>/tools/active/`, console startup starts no toolhost container and reports
`stopped`; it starts on demand when a tool is activated (auto-activation or a person grant),
on explicit `POST /api/toolhost/start`, or at startup only if active tools already exist
(wave 6: startup syncs derived active dirs from DB active tools + candidates before this lazy
rule, so a DB-active tool whose dir was missing can satisfy it; the sync itself starts/stops
no container). A
previously started owned toolhost keeps running until `stop`/`down`. A missing toolhost image
remains a soft `failed` with a build hint. `GET /api/toolhost`, the `start`/`stop`/`restart`
actions, labels, mounts, network and DB row are unchanged; `served` follows the running
state as before. This makes a minimal local install two images (`limes:dev` +
`limes-console:dev`); `just image-toolhost` is optional.

`Containerfile.console` now defaults to the **slim local** image (`WITH_KUBECTL=0`):
`just console-image` builds `limes-console:dev` without `kubectl`, `just console-image-k8s`
builds the full `limes-console-k8s:dev`, and the release pipeline still builds/publishes the
full `ghcr.io/xudaotutou/limes-console` with `WITH_KUBECTL=1` for K8s. The Kiri/K3s single-node
channel (scripts, overlays, guide) is parked under `archive/k3s/` and out of `just check`; the
K8s manifests and full console image remain. Legacy host-CLI docs are archived under
`archive/legacy-host-cli/`; the code remains compatibility/test-only.
