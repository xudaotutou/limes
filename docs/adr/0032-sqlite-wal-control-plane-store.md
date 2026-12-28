# ADR 0032 — SQLite WAL as the structured store: per-trust-domain DBs (Phase 1: `console.db`)

Status: accepted
Date: 2026-12-21
Related: [ADR 0031](0031-session-file-io-sources-workspace-artifacts.md) (session file I/O,
host-owned facts), [ADR 0030](0030-containerized-console-and-socket-launcher.md) (containerized
console and socket launcher), [ADR 0017](0017-tool-artifacts-and-toolhost.md) (capability
document and tool artifacts), [ADR 0011](0011-single-operator-console.md) (single-operator
console), [ADR 0025](0025-durable-facts-from-mainstream-engines.md) (`request_id` idempotency),
[ADR 0024](0024-candidate-recorded-goldens.md) (candidate-recorded goldens),
[ADR 0005](0005-security-posture.md), [ADR 0022](0022-moonbit-first-language-policy.md)

## Acceptance

Approved by the person on **2026-12-21**: use **SQLite in WAL mode** as the structured store,
with **per-trust-domain databases plus file blobs**; implement **Phase 1 (`<home>/console.db`)
now**, covering launches, `request_id` idempotency, quota/retention inputs, the console audit
trail and file-facts metadata. Everything else (blobs, transcript, human inbox, usage ledger,
session records, MCP registry and catalog, config/keys, tool artifacts) stays files in Phase 1.

**Phase 2** (per-session `session.db` and gateway `usage.db`) and **Phase 3** (Postgres for
multi-node/HA) are deliberately **not** in this change; K8s stays local-first and single-node in
Phase 1. A DB file needs a local POSIX filesystem (WAL); the state root on Windows/Kiri must be
a WSL ext4/Kiri volume, not a Windows DrvFs bind mount. Legacy JSON/JSONL files are imported
once on first open and renamed `.imported`; new sessions do not write them. Counts are
measured by the release owner.

## Context

### Structured control-plane state was spread across append logs and JSON files

By the end of P0.1 the console's own structured state lived in several ad-hoc files:

- `<home>/launches.jsonl` — append-only launch records (including later stop-marked copies),
  scanned to answer "which sessions did this console start?", "what is the newest record?",
  "has this `request_id` already been accepted?", and "which sessions count toward the
  per-operator session quota?";
- `<home>/console-audit.jsonl` — append-only launch/message/stop and file-action audit rows;
- `<home>/files/<session>/sources.json` and `<home>/files/<session>/artifacts.json` — the
  attached-source and artifact metadata for a session, rewritten whole on each change
  (materialization, snapshot, pin).

That worked while the console was single-host and small, but it has real costs:

- **File sprawl and ad-hoc parsing.** Each fact class has its own reader, writer and error
  path; readers tolerate torn lines and split JSON differently, and every new query (idempotency,
  quota, retention, audit filtering, migration diagnostics) re-reads and re-parses a growing
  file.
- **No transactions across related facts.** `sources`/`artifacts` updates rewrite one JSON file
  whole; a save of several file facts, a rollback, or an import cannot be atomic with another
  fact class. Append-only intent is enforced only by convention (write only at the end), not by
  the store.
- **Trust mixing is a design question, not an accident.** The console's own record must not
  live in the agent-writable `sessions/<id>/` (P0.1 moved file facts to host-owned `files/`).
  The session record, the gateway's spend ledger and the console's control-plane facts have
  different writers, different lifetimes and different tamper properties. Putting them in one
  database would re-mix the trust domains the architecture deliberately separates.
- **Migration and growth are manual.** Adding a field means parsing old line formats; there is
  no schema version, no migration hook, no queryable index.

SQLite is already the natural fit for a single-host, single-operator control plane: one
library, no server process, ACID transactions, SQL indexes, and WAL for concurrent readers
with one writer. The open design question is **how many databases and which trust domain owns
each**, not whether SQLite is usable.

### What this decision must respect

- The **single-operator console** with one shared bearer token; no per-user identities or ACLs
  ([ADR 0011](0011-single-operator-console.md)).
- The **agent must not write the console's record**: the agent's local `/state` bind is
  read-only and the session directory it can write is only `sessions/<id>/` and
  `ephemeral/<id>/`; on Kubernetes the console's own `/state` PVC is separate from the shared
  session-storage claim.
- **No provider key or MCP secret** in any store; those stay in the config dir, outside the
  state home (ADR 0030).
- **Local-first and K8s parity of the console image**: the same static MoonBit console binary
  runs under Docker/Podman/Kiri and in the K8s Deployment.
- **Files remain the right tool for bytes and for independent readers/writers**: artifact
  snapshots, seed, ephemeral copies, transcripts, human inbox, session records, the gateway
  usage ledger, the MCP registry/catalog, config/keys and tool artifacts.

## Decision

### 1. Per-trust-domain SQLite WAL databases plus file blobs

Use **SQLite in WAL mode** as the structured store, one database per trust domain, with file
blobs where bytes or an independent writer belong on disk:

| phase | database | trust domain / owner | stores |
|---|---|---|---|
| **Phase 1 (this change)** | `<home>/console.db` | console control plane (console only; never agent-writable) | launches, `request_id` idempotency, quota/retention inputs, console audit, file-facts metadata |
| **Phase 2 (pending)** | per-session `session.db` | the session process (`limes`), the agent-writable boundary | session record facts |
| **Phase 2 (pending)** | gateway `usage.db` | the credential gateway, outside the agent | spend ledger facts |
| **Phase 3 (pending)** | Postgres | multi-node / HA deployments | the same domains behind a server DB where a shared local file cannot work |

Phase 1 implements **only `console.db`**. `session.db` and `usage.db` are Phase 2; Postgres is
Phase 3. Until then, `sessions/<id>/` (records), `audit/usage.jsonl` (gateway ledger),
`mcp/` (registry and catalog), `files/<session>/artifacts/` (snapshots) and the other files
listed below stay exactly as they are. K8s remains local-first and single-node; per-trust-domain
DBs make a later shared service possible without changing the API or table ownership.

### 2. What moves into `console.db`, and what stays a file

| old store | Phase 1 destination | notes |
|---|---|---|
| `launches.jsonl` (append log, including stop-marked copies) | `launches` table | append-only. `record_json` holds the exact launch-record JSON (round-trips through the existing `parse_launch_record`); `ts`, `session`, `request_id` are extracted for indexes. `request_id` is **not unique** (stop copies repeat it; replay returns the newest row). |
| `console-audit.jsonl` | `console_audit` table | append-only: `ts, user, action, session, ok`. |
| `files/<session>/sources.json`, `files/<session>/artifacts.json` | `file_sessions`, `sources`, `artifacts` tables | metadata only. Artifact snapshot bytes stay in `files/<session>/artifacts/<artifact-id>/<relpath>`; the seed stays in `workspaces/<session>/sources/`. New sessions do **not** write `sources.json`/`artifacts.json`; existing files are imported once and renamed `.imported`. |

**Deliberately still files (not in `console.db`):**

- **Artifact snapshot bytes**, upload staging (`uploads/`), the materialized seed
  (`workspaces/<session>/sources/`), the working copy and diff (`ephemeral/<session>/`).
- **Session records** (`sessions/<id>/`: `meta.json`, `memory/transcript.json`, logs,
  `exec.jsonl`, `human/`, `host.pid`, `.lock`) — the session process owns and writes them, and
  the agent may write its own record. They are a different trust domain (Phase 2 `session.db`).
- **The gateway usage ledger** (`audit/usage.jsonl`, hash-chained, written only by the gateway)
  — a different trust domain and evidence chain (Phase 2 `usage.db`).
- **The human inbox** (`human/<session>/inbox.jsonl`, people-side, read-only in the agent) and
  the transcript (`memory/transcript.json`, the model's own memory).
- **The MCP registry** (`LIMES_MCP_CONFIG_FILE`, operator-edited input with per-server secrets)
  and its derived **catalog** (`mcp/catalog.json`, agent-read, rewritten on hot reload) — two
  different writers/consumers, an operator-edited file plus an agent-visible derived file; not
  DB rows in Phase 1.
- **Config and keys** (`config.json`, `provider.key`, MCP secrets) — outside the state home
  and never in a database.
- **Tool artifacts** (`limes-forge` output, manifests, Wasm, the operator registry) — the tool
  plane's own files.

`files/` therefore keeps only **snapshot blobs** (and legacy `.imported` markers) in Phase 1;
the host-owned file-facts metadata lives in `console.db`. The agent still cannot write either:
the DB is `0600` under `<home>`, the agent's local `/state` bind is read-only, and on
Kubernetes the DB is on the console's own `limes-console-state` PVC, not on the shared
session-records claim. Session Pods never see `console.db`.

### 3. `console.db`: file, pragmas, durability and filesystem requirements

- **Location and mode:** `<home>/console.db`, created `0600` (with `<home>` writable). SQLite
  creates `console.db-wal` and `console.db-shm` beside it; treat all three as the database
  (same sensitivity, backed up together — see §6).
- **Pragmas on every open:** `journal_mode=WAL` (the result MUST be verified as `wal`; if the
  filesystem refuses WAL, fail with a clear error — **no silent fallback** to another journal
  mode), `synchronous=FULL`, `foreign_keys=ON`, `busy_timeout=5000`,
  `wal_autocheckpoint=1000`.
- **WAL is a local-filesystem feature.** SQLite WAL relies on shared-memory mapping and POSIX
  file locking; the state root must be on a **local POSIX filesystem**. Do not place
  `console.db` on NFS, SMB, a Kubernetes RWX volume or another network filesystem.
- **Single writer, single console replica.** WAL allows concurrent readers with one writer;
  the console remains **one replica**, and two consoles must not share one DB file. Multiple
  replicas are Phase 3 (Postgres), not a WAL trick.
- **Kubernetes:** `console.db` lives on the console Deployment's own `/state` PVC
  (`limes-console-state`), which stays node-local in the single-node shape. It is **not** on
  the shared `limes-session-records` claim: that claim carries `sessions/`, `workspaces/` and
  `ephemeral/`, is mounted into session Pods, and may be RWX on multi-node — all wrong for a
  WAL database. With the DB kept off the shared claim, K8s Phase 1 is single-node; multi-node
  and HA wait for Phase 3.
- **Windows/Kiri:** the state root must be on a WSL ext4 / Kiri volume that supports WAL, not
  a Windows DrvFs bind mount (`/mnt/c/...`). If WAL is refused the console fails at startup
  with a clear error naming the path; the operator moves `--state-dir`/`LIMES_HOME` to a
  supported volume.
- **Backups:** never copy only `console.db` while the console runs. Use SQLite's backup
  mechanism (`sqlite3 console.db ".backup /path/console.db"` or `VACUUM INTO '…'`), or stop the
  console and copy `console.db` together with `console.db-wal` and `console.db-shm`. Restore by
  putting the backup and (if copied) its `-wal`/`-shm` back with the console stopped. Treat the
  DB like the session records and snapshots: it holds launches, audit history and file facts.

### 4. Schema v1

> **Update:** schema v2 (2026-12-21) adds `human_files` and widens `artifacts.from` to include
> `declared`; schema v3 (2026-12-21) adds Git source columns, `file_sessions.mode='repo'` and
> the `projects` table. See the schema v2 and v3 update blocks at the end; the v1 shape below
> is the baseline those migrations preserve.

`schema v1` is owned by `console/db` and versioned by `PRAGMA user_version = 1`; later
migrations are by version, never by reinterpreting an existing table. It contains:

- `meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)` — migration flags (`legacy_imported`).
- `launches(seq INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER NOT NULL, session TEXT NOT NULL,
  request_id TEXT, record_json TEXT NOT NULL)` with indexes on `(session, seq)` and
  `(request_id, seq) WHERE request_id IS NOT NULL`; append-only (`BEFORE UPDATE`/`BEFORE
  DELETE` triggers `RAISE(ABORT, … is append-only)`). `record_json` is the exact launch-record
  JSON line; replay selects the newest row for a `request_id`.
- `console_audit(seq INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER NOT NULL, user TEXT NOT NULL,
  action TEXT NOT NULL, session TEXT NOT NULL, ok INTEGER NOT NULL CHECK (ok IN (0,1)))`;
  append-only triggers as above.
- `file_sessions(session TEXT PRIMARY KEY, mode TEXT NOT NULL CHECK (mode IN
  ('files','empty')))`.
- `sources(id TEXT PRIMARY KEY, session TEXT NOT NULL, kind TEXT NOT NULL, title TEXT NOT NULL,
  path TEXT NOT NULL, bytes INTEGER NOT NULL, sha256 TEXT NOT NULL, original_name TEXT NOT
  NULL, created_at INTEGER NOT NULL, UNIQUE(session, path))` with an index on `session`.
- `artifacts(id TEXT PRIMARY KEY, session TEXT NOT NULL, title TEXT NOT NULL, path TEXT NOT
  NULL, bytes INTEGER NOT NULL, sha256 TEXT NOT NULL, "from" TEXT NOT NULL CHECK ("from" IN
  ('outputs','pinned')), created_at INTEGER NOT NULL)` with an index on `session`.

`sources`/`artifacts`/`file_sessions` are mutable: materialization saves a session's sources in
one transaction, snapshot/pin replaces a session's artifact rows in one transaction, and
rollback deletes the session's sources and `file_sessions` row without touching artifacts.
`request_id` is deliberately not unique; `ts`, `session`, `request_id` are indexed columns, and
`record_json` is the source of truth for the full record.

### 5. Ownership, package boundary and static build

- **New sixth console package: `console/db`** (`limes/console/db`), the only package that
  touches SQLite. It owns the vendored SQLite 3.55.0 amalgamation (`sqlite3.c`, `sqlite3.h`
  and its licence notice), the C shim (`native.c`, compiled as the package `native-stub` from a
  single translation unit with `SQLITE_THREADSAFE 1`, `SQLITE_OMIT_LOAD_EXTENSION 1` and
  `SQLITE_DQS 0`), the schema, migrations and legacy importer. The C helpers use `moonbit.h`
  (`moonbit_bytes_t`, `moonbit_make_bytes`, `MOONBIT_FFI_EXPORT`); MoonBit FFI uses `#borrow`
  and `@utf8.encode`. The amalgamation is pinned (zip sha256
  `c3408626159420e3096ff78825648787eb92e3e1250ecbae1ea096cfeb1fd782`).
- **All writes go through `console/db`** (C SQLite) or its legacy importer. `console/launcher`
  (launch records, file facts) and `console/core` (console audit) call it; `console/server`
  stays read-only and streams upload bytes to the launcher. `console/db/*` joins the
  `scripts/check-console-security.sh` write allow-list for the legacy `.imported` renames; the
  vendored `sqlite3.c` is excluded from the source scan. No other module opens or writes the DB.
- **Six console packages, eighteen tracked interfaces.** The package list becomes `src`,
  `server`, `core`, `launcher`, `session`, `db`; `console/db/pkg.generated.mbti` is the
  eighteenth tracked interface (`INTERFACES` in the justfile, `just moon-info`). The five
  original packages keep their ownership: `server` is the only MoonBack importer; `core` owns
  audited facts; `launcher` owns launch/file stores; `session` reads the session directory.
- **Static build.** The console binary links SQLite statically through the vendored
  amalgamation (single TU, no `-lpthread` needed); the image remains runtime-only (static
  console + UI), and the same static binary source builds for Docker/Podman/Kiri and K8s. The
  release owner measures the binary/build cost; build and CI must keep `just moon-console-musl`
  and the console images working. No system SQLite library is required at runtime.
- **Ownership of the facts:** the DB is host-owned and outside the agent. Local: the console
  container mounts `<home>` at `/state` read-write, while the session container binds it
  read-only and adds only `sessions/<id>/` and `ephemeral/<id>/` read-write — so the agent can
  read `console.db` read-only but cannot write it or its WAL files. K8s: the DB is on the
  console's own PVC and absent from the session Pod. `DELETE`/stop/rollback/import code paths
  in the launcher and server keep their existing user-facing errors, now naming
  `<home>/console.db` where they named `launches.jsonl`.

### 6. Legacy import (once) and rollback

- On first open, a fresh `console.db` runs a **one-time import** of the legacy files inside a
  single `BEGIN IMMEDIATE` transaction, so concurrent first opens serialize. A
  `meta['legacy_imported']='1'` flag prevents re-import. A fresh DB with no legacy files just
  sets the flag.
- **What is imported:** `launches.jsonl` (each non-empty line parsed for `ts`/`session`/
  `request_id`; torn or malformed lines skipped like the old reader; raw line stored as
  `record_json`; `request_id` extracted when a string; session-id format is not validated here
  — readers filter as before), `console-audit.jsonl` (each line's `ts`, `user`, `action`,
  `session`, `ok`; malformed skipped), and each `files/<session>/sources.json` /
  `artifacts.json` (version 1; `file_sessions` mode + `sources` rows; `artifacts` rows;
  malformed entries and invalid session names skipped; snapshot directories left untouched;
  missing files are fine).
- **After success**, each consumed legacy file is best-effort renamed to `<name>.imported`
  (`launches.jsonl.imported`, `console-audit.jsonl.imported`, `files/<s>/sources.json.imported`,
  `files/<s>/artifacts.json.imported`). A rename failure is a warning, never an import failure;
  the flag still prevents re-import. The `.imported` files are inert and never read again.
- **On failure:** if a legacy file exists but the import fails, its error is returned and the
  DB is not marked imported (the transaction rolls back). Malformed individual lines/entries
  are skipped, not fatal. The operator may fix the input and retry on the next open.
- **Rollback / downgrade is manual and one-time.** The DB is authoritative after import; there
  is no automatic down-migration. To return to the file-based console: stop the console,
  preserve `console.db` (and `-wal`/`-shm`) for inspection, restore the pre-migration state
  (a backup of the old files, or remove the DB and rename the `.imported` files back to their
  original names), then start the old binary. Keeping the DB plus `.imported` files preserves
  both sides for review. If `.imported` files were deleted, do not delete the DB; restore a
  backup instead.

### 7. Kubernetes, Windows and multi-node

- **Kubernetes Phase 1 is single-node.** The console's own `/state` PVC (`limes-console-state`,
  1Gi in `deploy/console.yaml`) holds `console.db` (+ `-wal`/`-shm`), `files/<session>/`
  snapshot blobs and the other console state; the shared `limes-session-records` claim still
  carries only `sessions/`, `workspaces/` and `ephemeral/` for session Pods. The console is one
  replica; two replicas or a shared DB on RWX/NFS is out of scope.
- **Multi-node/HA is Phase 3** (Postgres or another server DB). Nothing in Phase 1 claims
  shared-DB K8s: the schema is versioned and the DB access is behind `console/db`, so a later
  store swap does not change the API or table ownership.
- **Windows/Kiri:** the host entry maps its state directory into the console container. Because
  SQLite WAL needs a local POSIX filesystem, the state root must be on a WSL ext4/Kiri volume,
  not a Windows DrvFs path; the launcher/console fails loudly if WAL is refused, and the
  operator moves the state directory. Windows native DrvFs behaviour is untested; the
  documented path is a WSL/Kiri volume.
- **Existing local shapes** (Docker/Podman/Kiri socket) use a host directory bind-mounted at
  `/state`; a local POSIX filesystem there satisfies WAL, and `WAL` + `0600` are checked at
  open. Compose single-task shapes do not run the console and are unaffected.

## Alternatives considered

- **Keep JSON/JSONL files (do nothing).** Rejected: the file sprawl, per-reader parsing,
  missing transactions and absent indexes are the problem being solved; the P0.1 file-fact
  files had already needed a host-owned directory and a manual rename story. Files remain right
  for blobs and independent writers, not for the console's relational, queryable facts.
- **One physical database for all console/session/gateway state.** Rejected: it mixes trust
  domains (console-owned, agent-writable session record, gateway ledger), re-creates the
  agent-write question the P0.1 host-owned facts solved, couples the console's schema to the
  session and gateway writers, and would make a single file a cross-process lock/contention
  point. Per-trust-domain DBs keep each writer's boundary honest; `session.db` and `usage.db`
  are Phase 2.
- **A database service (Postgres/MySQL) now.** Rejected for Phase 1: a server process, network
  dependency, credentials and operations are disproportionate for a local-first, single-operator
  console, and the console must start with only a container runtime. Postgres is the Phase 3
  answer when multi-node/HA actually needs it.
- **SQLite via a system library or an ORM/FFI wrapper.** Rejected: the console image is
  runtime-only and static; a vendored, pinned amalgamation compiled into the binary keeps the
  build self-contained and reproducible. A full ORM adds a dependency and hides the SQL that
  the schema/triggers rely on; a small typed `console/db` module is enough.
- **Put file facts in SQLite but leave `launches.jsonl`/`console-audit.jsonl`.** Rejected: the
  control-plane facts that need queries, transactions, idempotency and audit filtering are
  exactly those logs; importing them once into `console.db` is the migration.
- **Use SQLite for everything, including blob snapshots and transcripts.** Rejected: SQLite is
  a poor blob store at these sizes (large writes bloat the WAL/DB, backups copy every
  snapshot), the transcript is the model's memory with a different reader/writer rule, and the
  agent must not write the console's DB. Files stay for bytes and independent writers.
- **Keep `files/<session>/sources.json`/`artifacts.json` as a second source of truth next to
  the DB.** Rejected: two sources drift. The DB is the only metadata store; legacy JSON is
  imported once and renamed `.imported`.

## Update 2026-12-26: state roots on Windows/Kiri and macOS

No schema or WAL-setting change. The host entries now enforce the local-FS requirement:
Windows/Kiri defaults the state root to `<WSL home>/.limes` on ext4 and refuses a Windows-drive
(DrvFs) state dir before creating anything; macOS keeps console state in the named Docker volume
`limes-console-state` mounted at `/state` (never a host VirtioFS bind). Back up the volume (stop
the console first) together with `<config>/secrets` and `git.token`. Live WAL-on-volume and
WAL-on-WSL-ext4 runs remain unverified in this tree.

## Consequences and limits

- **WAL requires a local POSIX filesystem.** The state root cannot be NFS/SMB/RWX, and the
  Windows/Kiri state root must be a WSL ext4/Kiri volume; WAL refusal is a clear startup error,
  not a fallback. This is a real deployment constraint, documented in the operator guides.
- **Single writer / single console replica.** WAL supports concurrent readers but one writer;
  two consoles must not share a DB. Multi-node/HA is Phase 3 (Postgres), not Phase 1.
- **K8s remains local-first and single-node for the console DB.** The DB is on the console's
  own `/state` PVC, not the shared session-storage claim; the shared claim still serves
  `sessions/`, `workspaces/` and `ephemeral/`.
- **Backups are the operator's responsibility.** Use `.backup`/`VACUUM INTO` or stop and copy
  DB + `-wal`/`-shm` together; copying only `console.db` while running can lose committed
  transactions. `limes-console-state` is deleted with its namespace/PVC; the hostPath
  session-records directories survive on the node, the DB does not.
- **The migration is one-time and forward-only.** Legacy files are imported on first open and
  renamed `.imported`; the flag stops re-import. Rollback is restoring a pre-migration backup
  (and renaming `.imported` files back) with the old binary; there is no automatic
  down-migration, and an old binary cannot read a DB-only state.
- **The `.imported` files are clutter.** They are inert and may be archived/deleted once the
  operator is satisfied with the DB; deleting them also removes the easy rollback path while
  keeping the DB.
- **New test/tooling dependencies are explicit.** Tests, the golden harness and the container
  smoke read the DB directly through `sqlite3`/Python's `sqlite3`; error strings user-visible in
  the API/goldens now name `console.db` instead of `launches.jsonl`, and golden transcripts
  that observed the legacy JSONL store are re-recorded for the `console.db` representation
  (case count remains 43).
- **A vendored native library and a sixth console package.** `console/db` carries a pinned
  SQLite amalgamation (single TU, static link) and is allow-listed for the legacy `.imported`
  renames; the tracked interface count becomes eighteen and the console package count six. The
  static console binary grows by the linked SQLite code and its build must keep working under
  `just moon-console-musl` and both console images.
- **What was already file remains file in Phase 1:** artifact snapshots, upload staging, seed,
  ephemeral/diff, transcript, human inbox, session records, gateway usage ledger, MCP
  registry+catalog (operator input and derived agent-readable catalog), config/keys and tool
  artifacts. MCP config/catalog stay files deliberately; no MCP secrets or provider keys enter
  the DB.
- **Security posture is unchanged in kind.** The DB is `0600` under `<home>`, host-owned and
  outside the agent's write reach; append-only triggers make the audit/launch logs harder to
  edit in place, but a root-equivalent console or runtime can still do so. There are no
  per-user ACLs: the token holder sees every launch, audit row and file fact. Backups of
  `console.db` are sensitive like the session records and audit ledger.
- **Phase 2/3 remain open work:** per-session `session.db`, gateway `usage.db`, a store
  abstraction/Postgres for multi-node/HA, shared-DB backups, and a query/admin surface are not
  part of Phase 1.
- **`scripts/check-console-security.sh`** is updated by its owner: allow-list `console/db/*`
  for legacy `.imported` renames, keep `console/server` read-only, and exclude vendored
  `sqlite3.c` from the source scan; `console/core/audit.mbt` no longer needs a file-write
  exception.

## Open questions

No open question blocks Phase 1. Deliberately deferred, not silently decided:

- **Phase 2 schema and split:** what moves into per-session `session.db` and gateway
  `usage.db`, their migration/import from the existing files, and how the gateway's hash-chain
  ledger is represented in `usage.db`.
- **Phase 3 topology:** the Postgres schema/access seam, multi-node K8s/HA, backup and
  failover story, and whether `console.db`/`session.db`/`usage.db` all move or only the
  control plane.
- **Windows native/DrvFs:** WAL on DrvFs is unsupported in Phase 1 and untested; only the
  WSL ext4/Kiri volume path is documented.
- **Operational tooling:** a first-party `limes-console db` inspect/backup command, automated
  pruning of old `console.db`/audit rows, and automated backups are future work; Phase 1 uses
  SQLite's own `.backup`/`VACUUM INTO` and the documented copy procedure.

## Update (2026-12-21): schema v2 — `human_files` and model-declared artifacts

P1a of [ADR 0031](0031-session-file-io-sources-workspace-artifacts.md) adds two structured
facts to the same control-plane store and bumps `console.db` to **schema v2**
(`PRAGMA user_version = 2`). It is an additive migration, not a new database: existing rows are
preserved and the legacy importer is unchanged.

**What v2 adds.**

- `human_files(id TEXT PRIMARY KEY, session TEXT NOT NULL, name TEXT NOT NULL, bytes INTEGER
  NOT NULL, sha256 TEXT NOT NULL, created_at INTEGER NOT NULL, UNIQUE(session, name))` with
  `human_files_session` on `(session)`. It records files a person attaches to a **running**
  session through the human channel; the bytes are at
  `<home>/human/<session>/files/<relpath>` and the agent reads them read-only at
  `/human/files/<relpath>`. `id` is `hf_<24 lowercase hex>`; `name` is the normalized relative
  path; `created_at` is Unix seconds. No overwrite (the `UNIQUE(session, name)` constraint) and
  no delete in P1a.
- `artifacts.from` now allows `outputs`, `pinned` and `declared` (`CHECK ("from" IN
  ('outputs','pinned','declared'))`). `declared` rows come from the model-written
  `outputs/artifacts.json` manifest (ADR 0031 P1a); the manifest is model-authored, but the
  snapshot row and bytes are still host-owned facts the console records. Declared paths under
  `outputs/` replace the convention `from: "outputs"` entry for the same path; declared paths
  elsewhere are additional `from: "declared"` artifacts.

**Migration v1 → v2 (on open, forward-only).** `console/db` runs the migration inside one
`BEGIN IMMEDIATE` transaction: rebuild the `artifacts` table (drop `artifacts_session`, rename
the old table, create the new one with the wider CHECK, copy rows, drop the old table,
recreate the index), create `human_files` and its index, and set `user_version = 2`. A crash
or error rolls the whole step back and leaves `user_version` at 1. A fresh DB runs v1 then v2 and ends at
v2. Existing v1 rows (launches, audit, file sessions, sources, outputs/pinned artifacts) are
copied unchanged. A DB written by an older console is never downgraded: a v1 binary refuses
`user_version = 2` (the existing "newer schema version is refused and left untouched" rule).
Opening a v1 DB with the v2 binary migrates it; there is no automatic down-migration, so keep a
pre-migration backup if you may need to run the old binary afterwards (restore the backup with
the console stopped). The legacy importer still imports only `outputs`/`pinned` artifact rows
from `files/<session>/artifacts.json`; a legacy entry claiming `from: "declared"` is skipped
as malformed legacy input, and the importer never invents `declared` rows.

**Data class and ownership of `human_files`.** A `human_files` row is console-owned metadata in
`console.db` (on the console's own `limes-console-state` PVC on K8s), while the file bytes are on
the **human channel** at `<home>/human/<session>/files/<relpath>` — the same channel as
`inbox.jsonl`. That is a different trust domain from the host file facts: `sources` and
`artifacts` metadata point at bytes under `<home>/workspaces/` and `<home>/files/` (console
state PVC, not shared with the Pod), whereas human-file bytes must be visible to the agent at
`/human`, so they live on the human claim (`limes-human-channels` on K8s; the launcher mounts
`<home>/human/<session>` read-only at `/human` for socket/local/K8s). Human-channel directories
are created `0755` and files `0644` (a pre-existing human directory's mode is preserved), so
the agent can read them even when the root bootstrap runs it as a different uid; the sibling
`inbox.jsonl` is `0644` for the same reason. Human files are **not secret** (unlike the
`0600` DB or upload staging): anyone who can read the human channel/claim can read them, and
they are person input, untrusted content to the model. The console writes both the row and the
bytes; the agent reads the bytes read-only (the mount is read-only) and cannot write, overwrite
or delete them; the model cannot add or remove sources. The P1a audit action `human_file` (the seventh
console action, alongside launch/stop/message/attach/artifact_pin/artifact_download) records
attach success/failure in `console_audit`.

**Retention, backup, compatibility.** `human_files` rows and human-file bytes persist with the
human channel across `down`/`DELETE`; retention still prunes only `ephemeral/`, and there is no
human-file delete in P1a. A backup set must include `console.db` (which now carries
`human_files`) and the human channel directory (`<home>/human/`, or on K8s the
`limes-human-channels` claim) beside the existing `files/`, `workspaces/` and `sessions/`
entries; restoring `console.db` without the human channel leaves rows pointing at missing bytes
(and vice versa). The DB remains `0600`, host-owned and outside the agent's write reach; the
human channel is mounted read-only into the agent and must be treated as trusted person input
(untrusted content to the model), like uploads. Human-file bytes are `0644` under `0755` human
directories so a different-uid agent can read them — not private like the DB; the read-only
mount, not file mode, is what keeps the agent from writing them.

**Evidence (P1a).** `console/db` tests cover the v1→v2 migration (rows preserved),
fresh-v2 creation and the `human_files` APIs; launcher/server tests cover the human-files
attach/list path, running-session/limit/conflict errors, the declared-manifest snapshot
semantics and `human_file` audit rows; the 43-case golden harness stays 43 cases (the new
routes/manifest are not golden cases); the container smoke's files phase attaches a human file,
waits for the mock agent to read it and declare an artifact, and asserts `human_files` rows,
the host file, `from: "declared"`, `human_file` audit and persistence after `down`. Phase 2
(`session.db`/`usage.db`) and Phase 3 (Postgres) remain pending; Git/Projects/export are P1b,
not part of this schema change.

## Update (2026-12-21): schema v3 — Git sources, Projects and repository mode

P1b of [ADR 0031](0031-session-file-io-sources-workspace-artifacts.md) adds repository sources,
Projects and person-initiated push, and bumps `console.db` to **schema v3**
(`PRAGMA user_version = 3`). It is an additive migration on the same database: v2 rows are
preserved, the legacy importer is unchanged, and a fresh DB runs v1 → v2 → v3 and ends at v3.

**What v3 adds.**

- `sources` gains nullable `url TEXT`, `ref TEXT`, `commit TEXT` (`ALTER TABLE sources ADD
  COLUMN`). Upload rows keep them `NULL`; a Git row is `kind = 'git'`, `path = ''`,
  `bytes = 0`, `sha256 = ''`, `original_name = url`, `url` = the sanitized repository URL,
  `ref` = the requested ref or `NULL`, `commit` = the resolved 40-lowercase-hex commit, id
  `src_<24 hex>`; exactly one row for a repository session. `save_sources` validates the
  invariant: mode `files` → uploads only; `empty` → no rows; `repo` → exactly one Git row with
  a non-empty URL, 40-hex lowercase commit and no upload-only fields, while uploads carry no
  Git columns. `UNIQUE(session, path)` still holds (`path = ''` is unique per session).
- `file_sessions` is rebuilt so `mode` is `CHECK (mode IN ('files','empty','repo'))`; rows are
  copied. One source mode per session: `files` (uploads), `repo` (one Git repository) or
  `empty`.
- `projects(id TEXT PRIMARY KEY, name TEXT NOT NULL, repo_url TEXT NOT NULL, ref TEXT,
  instructions TEXT NOT NULL, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL)`.
  `id` is `prj_<24 hex>`; `ref` is `NULL` when none; `instructions` may be empty; timestamps are
  Unix seconds. There is **no foreign key** from sessions: a session's `project_id` lives in
  its launch record (`launches.record_json`), so deleting a project never rewrites or orphans
  historical sessions — they keep their own repo source, seed and launch record.
- Four new audit actions bring `console_audit` to **eleven**: `launch`, `stop`, `message`,
  `attach`, `artifact_pin`, `artifact_download`, `human_file`, `git_push`, `project_create`,
  `project_update`, `project_delete`. `git_push` records success/failure (never the token or
  URL credentials); project actions record create/update/delete success and failures after
  validation, as the table's other store actions do.

**Migration v2 → v3 (on open, forward-only).** `console/db` applies it inside the same
`BEGIN IMMEDIATE` migration runner: `ALTER TABLE sources` adds the three nullable columns,
`file_sessions` is rebuilt with the wider mode CHECK (rows copied), `projects` is created, and
`user_version = 3` is recorded together with the step. A crash or error rolls the step back and
leaves the DB at v2. Existing v2 rows (launches, audit, file sessions, sources, human files,
artifacts) are kept; legacy imports get `NULL` Git columns. A v2 DB migrates on first open by
the v3 binary; a fresh DB ends at v3; a DB written by a newer console is refused as before, and
an older console (v2 or v1) refuses a v3 DB (no downgrade). Keep a pre-upgrade backup if you
may need to run an older binary; restore it with the console stopped.

**Data classes and ownership.**

- `projects` are operator-authored records in `console.db`: the name, repository URL, optional
  ref and instructions. They are console-owned (on the console's own `limes-console-state`
  PVC on K8s, `0600` DB) and outside the agent's write reach. The `/api/projects` handlers in
  `console/server` are the one place the server writes the DB: project rows through
  `console/db` (and their audit rows through `console/core`); the server still writes no files
  and no launch/audit/file-fact/human-file rows.
- A Git source row is host-owned metadata; the repository bytes (including `.git`) live in the
  session seed at `<home>/workspaces/<session>/` (on the shared `limes-session-records` claim
  on K8s, like file seeds), not in the DB. The resolved `commit` is evidence of what was
  cloned; a push never changes the row or the seed.
- `project.md` is written unconditionally to `<home>/human/<session>/project.md` (`0644` in
  `0755` dirs, like human files); on K8s it is on the human claim only when that claim is
  configured, and the Pod sees it at `/human/project.md` only when the claim is shared — a
  project session still starts and works without it (no separate refusal; instructions are
  silently not delivered). It is operator-authored environment input, not a prompt
  injection and not a DB row; deleting the project does not remove it from existing sessions.
- The Git token never enters `console.db`, launch records, sources, the gateway or the agent
  environment. It lives in the console's secret path (`LIMES_GIT_TOKEN`, `LIMES_GIT_TOKEN_FILE`,
  or the config-dir `git.token` sibling of `provider.key`); only the launcher reads it, only
  into the `git` child environment, and error strings are redacted.

**Retention, backup and audit.** `projects` rows and Git source rows are part of `console.db`:
back them up with the DB (SQLite `.backup`/`VACUUM INTO`, or stop and copy DB + `-wal`/`-shm`).
The seed (including `.git`), `workspace.diff` and remote branches are **not** in the DB: back up
`workspaces/` with the rest of the state, and remember a pushed branch lives in the remote.
`DELETE /api/sessions/{id}` keeps the seed and DB rows; `DELETE /api/projects/{id}` removes only
the project row and touches no session, seed, `project.md` or remote branch. Retention still
prunes only `ephemeral/`; no new automated pruning is added.

**Evidence (P1b).** `console/db` tests cover the v2→v3 migration (rows preserved, `mode='repo'`,
Git columns, `projects` table), fresh-v3 creation, Git/source validation and Projects CRUD;
launcher tests cover token resolution/redaction, URL/ref/branch validation, clone (branch/tag
shallow vs commit full), push, project materialization and rollback; server tests cover the
Git/project create extensions, `/api/projects` CRUD, `/export/patch`, `/push` statuses and the
eleven audit actions; the 43-case golden harness stays 43 cases (Projects/Git/push/patch are not
golden cases); the container smoke creates a repo session from a local bare repository, exports
a patch, pushes a branch, creates a project session and asserts DB v3 rows, `project.md`,
`.git`, audit rows and persistence after `down`. An older console refuses v3; schema
compatibility is forward-only. P2 host bridge, P3 connectors, SSH remotes, PR creation and a zip
artifact bundle remain future (ADR 0031 P1b update).

## Update (2026-12-21): SQLite client dependency changed

Before v0.18.0 shipped, the hand-written SQLite integration described above was replaced:
`console/db` now calls SQLite through the community package
**`moonbit-community/sqlite3@0.2.5`** (Apache-2.0; vendored **SQLite 3.49.1**; native and wasm
targets). The transitive **`moonbitlang/async`** dependency is declared 0.22.7 and resolved 0.22.11
by the workspace (already present through other packages), and
`console/moon.mod` adds only `moonbit-community/sqlite3@0.2.5` with no conflict. The in-repo
SQLite 3.55.0 amalgamation (`sqlite3.c`/`sqlite3.h`), `native.c` and `LICENSE.sqlite` were
removed (10.5 MB / 291,588 lines of C). This update supersedes the parts of the original ADR
and its earlier updates that specify a vendored amalgamation, a `native-stub` C shim,
hand-written SQLite bindings, the `SQLITE_DQS=0` / `SQLITE_OMIT_LOAD_EXTENSION` compile flags,
or a source-scan exclusion for `console/db/sqlite3.c`. The rest of the ADR stands.

**Why.** The hand-written C shim and vendored amalgamation were the repository's only native C
integration and a maintained-by-hand SQLite boundary. A community-maintained binding — an
official `moonbit-community` package, Apache-2.0, with native and wasm targets — removes that
in-repo SQLite C source/build while keeping SQLite embedded in the console binary. Static
linking is still verified: `just moon-console-musl` builds the console against the package and
links the static musl binary (7,454,320 bytes; `not a dynamic executable`). The static link
emits the expected warning `libffi.a(sqlite3.o): unixDlOpen: Using 'dlopen' in statically linked
applications…` from the extension loader, which is unreachable through the binding's public
API, alongside the pre-existing MoonBit core `statx`/`getaddrinfo` warnings. The dependency is
pinned to `moonbit-community/sqlite3@0.2.5`, not a floating range.

**What `console/db` looks like now.** There are no C files and no hand-written SQLite bindings
under `console/db`; `ffi.mbt` is a thin, package-private helper over `@sqlite3`. It still has
exactly two libc `extern "C"` calls — `chmod` (keep/pre-create `console.db` at `0600`; a no-op
on Windows) and `rename` (the legacy importer's atomic `.imported` markers) — plus the
statement glue: nested/multi-statement SQL is split with `prepare_next`, nullable columns are
read as `@sqlite3.Value` so SQL NULL is not confused with `""`, `changes()` is read through
`SELECT changes()` where needed, and `Statement::finalize` errors are swallowed so they cannot
mask the original step error. SQLite diagnostics (`SqliteError.msg`) are kept as the error
text, so downstream messages and tests are unchanged.

**Tradeoffs.** The moved-off engine is the first thing to know about:

- **SQLite 3.55.0 → 3.49.1.** The vendored engine is older than the amalgamation it replaces.
  The schema, migrations and queries use features present in 3.49.1 and rely on no
  3.55-only behavior; the on-disk file format and `user_version = 3` are unchanged, so no
  database migration is added.
- **Compile-time hardening flags.** The previous build set `SQLITE_DQS=0` (rejecting
  double-quoted string literals) and `SQLITE_OMIT_LOAD_EXTENSION`; neither is set by the
  community package. SQLite's default DQS behavior therefore applies, and the extension loader
  is compiled into the binary — but no API in the binding exposes extension loading, and the
  static-link `dlopen` warning is for code that cannot be reached through that API.
- **No public `exec` / `last_insert_rowid` helpers.** The binding does not expose those
  helpers; `console/db` uses prepared statements and SQL (`prepare`/`prepare_next`) for DDL,
  the schema/migrations and last-insert-id paths.
- **A transitive `moonbitlang/async` dependency** (declared 0.22.7 and resolved 0.22.11) joins
  the console build graph.
- **The static link is still the proof.** `just moon-console-musl` and the console image builds
  remain required; the warning above is expected, not suppressed.

**What does not change.** `console/db` remains the sixth console package (eighteen tracked
interfaces) and the only package that calls SQLite; all DB writes go through it, and
`console/server`'s `/api/projects` handlers remain the one server DB write (project rows only;
audited). `console/db` is still allow-listed for the legacy `.imported` renames; it has no C
files, and `ffi.mbt` (with the two libc externs above) is scanned like the rest of the source.
The security gate's source walk covers the repository's production sources with no
`sqlite3.c` exclusion; `native.c` is gone too. The guarantees are unchanged: `console.db` is
`0600`, host-owned, on a local POSIX filesystem (WAL verified on open, no fallback),
`synchronous=FULL`, `foreign_keys=ON`, `busy_timeout=5000`, `wal_autocheckpoint=1000`, one
console writer with `BEGIN IMMEDIATE` transactions, append-only `launches`/`console_audit`
triggers, schema v3 with the v1→v2→v3 migrations, the one-time legacy import and `.imported`
renames, the no-downgrade refusal of newer schemas, and the backup/restore procedure. There is
still no DB service; Phase 2 (`session.db`, `usage.db`) and Phase 3 (Postgres) remain
trigger-based and deferred. The console package/interface counts and the test counts do not
change with the client.

**Evidence.** `console/db` tests exercise schema, migrations, triggers, WAL verification and
the control-plane APIs through the community binding; `just moon-console-musl` builds the
static binary (7,454,320 bytes; `not a dynamic executable`) with the expected extension-loader
`dlopen` warning; the 43-case golden harness, the loopback smoke and the container smoke remain
unchanged. The migration landed and is green locally (`console-test`, golden, smoke, security
gate, static musl); **v0.18.0 tags are cut only after CI `test` + `packaging` and the release
job pass on the release commit.**

## Update (2026-12-22): schema v4 — model-proposed tools, capability grants and control events

[ADR 0033](0033-model-proposed-tool-sedimentation.md) adds Phase 1 model-proposed tool
sedimentation and moves `console.db` to **schema v4** (`PRAGMA user_version = 4`). The
existing tables are unchanged; four new tables hold the tool-plane control record, and the
v3→v4 migration runs inside one `BEGIN IMMEDIATE` transaction on first open with existing
rows preserved. A fresh DB ends at v4; a v3 DB migrates to v4; an older console refuses a v4
DB (no downgrade), so keep the pre-upgrade backup.

- `tools` — one row per proposal: `id` (`tl_<24 lowercase hex>`), `name`, `version`,
  `description`, `manifest_json` (exact manifest bytes), `manifest_sha256`, `wasm_sha256`,
  `entry` (plain `.wasm` filename), `requested_permissions` (canonical JSON), `status`
  (`pending`/`active`/`rejected`/`revoked`), `scope` (`session`/`shared`), `session_id`
  (non-null iff `scope='session'`), `created_by`, `created_at`, `activated_at`, `revoked_at`.
  One live (pending or active) name per `name`; one row per `(name, version)`; status and
  scope/session constraints are database checks.
- `tool_builds` — one row per stored proposal's build: `id` (`tb_<24 lowercase hex>`),
  `tool_id`, `session_id`, `source_sha256`, `wasm_sha256`, `artifact_dir` (relative under
  `<home>/tools/`), `validation_json`, `validation_status` (`valid`/`invalid` in the schema;
  invalid proposals are not stored, so stored rows are `valid`), `created_at`.
- `capability_grants` — the grant record: `id` (`tg_<24 lowercase hex>`), `tool_id`,
  `capabilities_json` (the requested set granted in full), `granted_by` (`auto` or operator
  label), `grant_kind` (`auto`/`operator`), `scope`, `granted_at`, `revoked_at`; one live
  (unrevoked) grant per tool.
- `control_events` — append-only (triggers refuse `UPDATE`/`DELETE`): `seq`
  (autoincrement), `ts`, `actor`, `action`, `tool_id`, `session_id`, `detail_json`. Phase 1
  actions are `tool_propose_denied`, `tool_proposed`, `tool_activated`, `tool_granted`,
  `tool_rejected` and `tool_revoked`. **`control_events` is separate from the eleven
  `console_audit` actions** (launch/stop/message/attach/artifact pin/download/human file/Git
  push/project create/update/delete), which are unchanged.

**Ownership is unchanged: the console is the single writer of `console.db`.** `console/db`
owns schema v4, migrations, constraints, append-only triggers and the tool/build/grant/event
APIs; `console/launcher/tools.mbt` owns the host-owned artifact store under `<home>/tools/`
(candidates and the materialized active set); `console/server`'s new `/mcp` control path and
`/api/tool-proposals` operators write through `console/db` and `console/launcher/tools`,
never directly. The toolhost reads only the materialized `<home>/tools/active` directory via
`--tools-dir` and **never reads or writes `console.db`**; sessions/agents never write the DB
either. No new database, table for files/artifacts bytes, or DB service is added. Session
catalog files stay derived files under `<home>/mcp/catalogs/<session>.json` (and the global
`<home>/mcp/catalog.json`), not DB rows.

**Quotas/constraints and retention.** At most 200 live (pending+active) tools and 64 pending;
the unique indexes and scope/session checks are enforced in SQLite. Artifacts (manifest bytes
in `tools.manifest_json`, candidate files under `<home>/tools/candidates/`, active files under
`<home>/tools/active/`) are host-owned; reject/revoke are recorded facts, not silent deletion.
Back up `console.db` together with `<home>/tools/` (candidates + active) and the rest of the
state root; per-session catalogs are regenerated from the merged control and do not need a
separate backup. There is no automated tool/control-event pruning in Phase 1; the retention
procedure is manual.

**Phase 1 only.** Schema v4 carries tools, builds, grants and control events only — no
auto-deopt/executor routing/workspace tools, no capability-grammar v2 or partial narrowing, no
`value_ref`/secret broker, no multi-node; the v0.19.1 operator Proposals UI is a UI over the
same tool API and needs no additional DB surface. Phase 2 (`session.db`, `usage.db`) and Phase 3
(Postgres) remain trigger-based. The SQLite client, WAL/pragmas/0600/single-writer
rules/backup procedure and the rest of ADR 0032 are unchanged. The v3→v4 migration, the new
tables/constraints/triggers/APIs and the control-event actions are covered by `console/db`
tests.

## Update 2026-12-25 — schema v6

[ADR 0036](0036-console-audit-detail.md) adds `console_audit.detail` (schema **v6**): a v5 DB
migrates on open in one transaction; fresh DBs end at v6; older consoles refuse a v6 DB.

## Update 2026-12-27 — schema v7 (outbox)

[ADR 0037](0037-durable-and-sqlite-layers.md) wave 4 adds the transactional **outbox** table
and its `(status, id)` index as **schema v7** (first vertical slice of ADR 0037 Phase 4): a v6
DB migrates on open in one transaction (table/index only; all existing rows and triggers are
preserved); fresh DBs end at v7; older consoles refuse a v7 DB. `console/db` enqueues a
`refresh_mcp_catalogs` row inside the same transaction as the six MCP/tool/toolhost fact
mutations; `console/repo/outbox.mbt` exposes read/mark/count use cases; `console/server` owns
`GET,HEAD /api/outbox`, the person-triggered `POST /api/outbox/reconcile`, explicit-boundary
materialization and a startup report. Other cross-store writes, outbox pruning and automatic
retry remain pending; the v1–v6 history above is unchanged.

## Update 2026-12-28 — no schema change (wave 5)

[ADR 0037](0037-durable-and-sqlite-layers.md) wave 5 moves the console secret store
(read/write/delete/health) and the tool artifact store (manifest validation + candidates/active)
from `console/launcher` to `console/durable`. Nothing in this ADR's DB schema, migrations,
WAL/pragmas, backup set or single-writer rule changes; schema is still **v7** and no new table
is added. The v4 ownership note above that named `console/launcher/tools.mbt` as the artifact
store (and the later launcher secret-write ownership) is historical: `console/durable/tools.mbt`
and `console/durable/secrets.mbt` are the current writers, with `console/server` calling
`@durable` for those stores.

## Update 2026-12-28 — no schema change (wave 6)

[ADR 0037](0037-durable-and-sqlite-layers.md) wave 6 adds a second outbox **action**
(`sync_tool_active`, target `tools/active`) for the derived tool active directories. Schema is
still **v7** and nothing in this ADR's tables, columns, indexes, migrations, WAL/pragmas, backup
set or single-writer rule changes; only action values in the existing `outbox` table grow.
`activate_tool` and `revoke_tool` enqueue two rows (refresh + sync) in the same transaction;
other mutations still enqueue one refresh row. Revoke is DB-first, so the tool row/grant commit
before the active directory is touched; a failed active-dir sync is a failed outbox fact, not a
DB rollback. The server serializes active-directory DB commits, syncs and marks with a
process-local mutex (single console process; no schema/table/index change). An older wave-5 v7 console treats `sync_tool_active` as an unknown action failed
fact and does not maintain active dirs.
