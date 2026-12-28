# console/launcher

The console's launcher package in MoonBit: the socket launcher over the Docker-compatible
Engine API (Kiri, Docker and Podman profiles), the legacy host-CLI local container runtimes
(podman, Docker, Kiri profiles), Kubernetes Pods through `kubectl`, launch records in
`<home>/console.db`, the per-session owner file, the human channel (messages, P1a human files
and P1b `project.md`), the remaining session file store (including the model-declared artifact
manifest), P1b Git repository sources/Projects/push, Git-imported skills, the managed local
toolhost container, runtime probes, and failure diagnostics. The console secret store and the
tool artifact store moved to `console/durable` in ADR 0037 wave 5 (Phase 2a), so this package
no longer owns a secret or tool store.
The removed Rust console's `crates/console/src/launcher.rs` and `crates/console/tests/launcher.rs`
were the historical behavior oracle; this package ports that behavior and adds the runtime-profile
requirements (aliases, `--user`, SELinux, Windows path handling, image policy, probes, the
local gateway's usage-ledger mount and root-console directory ownership).

It is a single package `limes/console/launcher` (folder `console/launcher/`) with no dependency on
`console/core`, `console/server` or `console/session` (it calls `limes/console/repo` for launch
records and file-fact metadata; **0** direct `@db` since ADR 0037 Phase 3, with
`limes/console/db` only in its test-only manifest block), so it can be tested and used on its
own. `console/server` is the only MoonBack contact; this package uses MoonBit core
(`async/process`, `async/fs`, `json`, `env`) plus `limes/console/repo`.
The **remaining main** session/file bytes store (`files`/`human_files`/`artifact_manifest`/`git`/
`skills` writes + toolhost lifecycle) still lives in this package; moving it is the remaining
ADR 0037 Phase 2 work, and the target repository/runtime/durable ports for the remaining
file/store operations are retained Phase 3 debt. `console/durable` owns the
journal/checkpoint/transcript read model, the Phase 3 file adapters (retention sweep,
usage-ledger read, MCP catalogs) and, since wave 5, the full console secret store
(read/health + write/delete) and the tool artifact store (manifest validation + candidates/
active); production `console/core` is filesystem-free. `console/launcher` imports `@durable`
only in tests (`tools_active_nonempty` in `toolhost_wbtest.mbt`).

## Files

| file | what it holds |
|---|---|
| `types.mbt` | constants (including `LIMES_AUDIT_FILE` and `gateway_default_user`), enums (runtime profile, SELinux mode, pull policy, backend), `SessionSpec` (incl. `resume : Bool`, default false — person-triggered continuation only)/`SessionHandle`/`SessionStatus`, `AuditMount`, launch record, diagnostics, env types, JSON shapes |
| `inspect.mbt` | local runtime `inspect` parsing: id/labels/state/image/network plus `user`, `env` and bind `mounts` (`InspectInfo`, `InspectMount`), used to verify the managed toolhost's durable state bind/env/user before reuse |
| `config.mbt` | `LauncherSettings::from_env` (the launcher-local parser for every `LIMES_LAUNCHER*` variable) |
| `util.mbt` | paths (including absolute/ancestor checks for the audit mount), env filtering, JSON accessors, boundary-safe truncation, debug quoting, timestamps |
| `process.mbt` | child-process runner: no inherited environment, optional stdin, timeout, Windows `.cmd` handling, `ETXTBSY` retry |
| `argv.mbt` | pure argv/environment builders (agent/gateway, mounts, labels, hardening, image inspect/pull), `audit_mount` mapping |
| `types.mbt` / `argv.mbt` | SELinux pure resolution and bind-mount rendering |
| `inspect.mbt` | parsing one local runtime's JSON inspect (ID, labels, state, exit code) |
| `local.mbt` | `LocalLauncher`: start/preflight/rollback/status/stop/diagnose, audit-directory preparation and root-console ownership handoff |
| `socket.mbt` | `SocketLauncher`: the socket-first local backend (Kiri/Docker/Podman Engine API). Docker Engine API over a Unix socket via the launcher's bounded `curl --unix-socket` exchange (body on stdin); creates/starts agent + gateway siblings, applies the profile (`UsernsMode: keep-id` on both agent and gateway only for rootless Podman; rootful Podman, Docker and Kiri omit it), validates labels and captured IDs before `DELETE`, maps console state paths through `LIMES_LAUNCHER_HOST_HOME`, and soft-stops the agent with `kill?signal=SIGUSR1`. |
| `k8s_names.mbt` | deterministic DNS-1123 Pod names, session label values, label verification |
| `k8s_manifest.mbt` | the Pod manifest JSON (agent + gateway, claims, ConfigMaps, human PVC) |
| `pod_diagnostics.mbt` | Pod status mapping, container diagnostics, bounded event parsing |
| `k8s.mbt` | `K8sLauncher`: kubectl create/get/delete/events, key source, human PVC |
| `files.mbt` | session file store: upload staging, source materialization (seed), workspace tree/read/preview, diff read, `FileLimits`, and host-owned file facts — metadata rows in `console.db` (`file_sessions`/`sources`/`artifacts`, `from` ∈ `outputs`/`pinned`/`declared`) plus artifact snapshot blobs under `files/<session>/artifacts/<artifact-id>/<relpath>`; never writes the legacy JSON facts |
| `human_files.mbt` | P1a human files: `attach_human_file` (running session, staged upload reuse, normalized nested name, no overwrite, shared source limits, `0644` blob in `0755` human dirs so the agent can read it, pre-existing human-dir mode preserved, `human_files` row, staging consumed on success, rollback on DB failure), `list_human_files`, `HumanFile`/JSON, `hf_<24 hex>` ids, `human_files_dir` |
| `artifact_manifest.mbt` | P1a model-declared artifacts: tolerant reader for the optional `outputs/artifacts.json` (256 KiB cap, `version`/`artifacts` shape, declared titles, duplicate/missing/symlink/outside/self skips, `LIMES_MAX_ARTIFACTS` entry cap) consumed by `snapshot_outputs` |
| `git.mbt` | P1b Git: token resolution/redaction (`LIMES_GIT_TOKEN` → `LIMES_GIT_TOKEN_FILE` → config-dir `git.token` (parent of `LIMES_CONSOLE_SECRETS_DIR`, then `LIMES_CONSOLE_CONFIG_DIR`, then a legacy `LIMES_PROVIDER_KEY_FILE` sibling) → anonymous; `LIMES_GIT_USERNAME`), URL/ref/branch validation (`https`/`http`/`file` only), `materialize_repo_source` (clone, commit resolve, seed-size/timeout, rollback), `materialize_project_source`/`project.md`, `push_session_branch` (stage/commit/push without force), `rollback_repo_source`, `GitSource`/`PushResult` and error predicates |
| `skills.mbt` | ADR 0035 Git-imported skills: `import_skill_repo` (clone with the Git token rules, `https`/`http`/`file`; discover `SKILL.md` at root and `skills/*/`; validate frontmatter `name`/`description`; safe lowercase names ≤64 bytes; limits 4 MiB/file, 16 MiB/skill, 256 files/skill; no symlinks/special files; copy under `<home>/skills/<name>/` with backup + multi-skill rollback; manifest SHA-256 over commit + sorted files), `skill_set_enabled` (`.disabled-<name>` rename + row update with rollback), `skill_delete` (staged dirs + DB row + restore on DB failure), `skills_dir` |
| `toolhost.mbt` | ADR 0035 managed local toolhost: `limes-toolhost` container on `limes-console-net` from `LIMES_TOOLHOST_IMAGE`, `<host_home>/tools/active:/tools:ro`, `<host_home>/tools/state:/state` rw + `LIMES_TOOLHOST_STATE=/state/idempotency.json` (ADR 0037 durable idempotency), `serve --tools-dir /tools --listen 0.0.0.0:19876`, no host port, ownership labels, launcher-user/keep-id rules and durable-config reuse check; inspect/start (idempotent)/stop/restart seeing only owned containers; external `LIMES_TOOLHOST_URL` mode and K8s `unsupported`; status/detail and `toolhost` singleton row |
| `records.mbt` | launch records in `console.db` (`launches`: append/read/stop/`request_id` queries, via `console/repo` — **0** direct `@db`), owner file, human channel; legacy `launches.jsonl` is import-only |
| `probe.mbt` | `probe` / `probe_runtime`: 10 s timeout, version/info/image matrix, Kiri fallback |
| `launcher.mbt` | `Launcher` enum seam, `launcher_from_config`, `soft_stop`, Noop, `no_launcher_message` |
| `*_wbtest.mbt` | whitebox tests (**146** on main; v0.20.0 had 67; pure logic, fake podman/kubectl/docker/kiri shell scripts, probes, fake Engine API exchanges; ADR 0035 adds skill-import, toolhost-lifecycle and registry-call tests; wave 5 moves the secret-store and tool-artifact tests to `console/durable`, launcher 156→146) |
| `support_wbtest.mbt` | test-only fake runtime scripts and invocation parsing |

## Public API (see `pkg.generated.mbti`)

### The seam

```moonbit
pub(all) enum Launcher { Noop; Local(LocalLauncher); Socket(SocketLauncher); K8s(K8sLauncher) }
pub async fn launcher_from_config(settings : LauncherSettings, home : String) -> Result[Launcher, String]
pub async fn Launcher::start(self, spec : SessionSpec) -> Result[SessionHandle, String]
pub async fn Launcher::status(self, handle : SessionHandle) -> Result[SessionStatus, String]
pub async fn Launcher::stop(self, handle : SessionHandle) -> Result[Unit, String]
pub async fn Launcher::continue_session(self, handle : SessionHandle, message : String, owner : String?, project_id~ : String? = None) -> Result[SessionHandle, String]
pub async fn Launcher::diagnose(self, handle : SessionHandle) -> Result[SessionDiagnostics?, String]
pub async fn Launcher::soft_stop(self, handle : SessionHandle) -> Result[Unit, String]
```

`launcher_from_config` maps `LauncherBackend::Disabled` to `Noop`, `Local` to `LocalLauncher`
(no validation: like Rust, a missing runtime fails the first start), `Socket` to
`SocketLauncher::new` (it validates the backend-specific settings on `start`), and `K8s` to
`K8sLauncher::new`, which validates the Kubernetes settings and that `kubectl` is executable
**at startup**. `Noop` refuses a start with `noop_refusal`, reports `Unknown`, stops nothing and has
no diagnostics. The server's 501 text is `no_launcher_message()`.

`LauncherBackend` variants are `Disabled | Local | Socket | K8s`. `Socket.as_str() == "socket"`;
the variant is not called `None` because that would shadow `Option::None` in MoonBit.

### Socket backend (primary single-host path)

`LIMES_LAUNCHER=socket` (alias `kiri-socket`) is the single-host Engine API mode. It does **not**
spawn a runtime CLI: a `SocketLauncher` holds a `SocketRequest -> Result[SocketResponse, String]`
exchange; the production exchange calls `curl` (already in the console image) with `--unix-socket`,
a bounded timeout, JSON body on stdin and a final HTTP status marker. Tests inject a fake exchange.
`LIMES_LAUNCHER_PROFILE=kiri|docker|podman` selects the runtime profile (default `kiri` for
backwards compatibility); rootless Podman (console process non-root) sets `UsernsMode: "keep-id"`
on both the agent and gateway `HostConfig`, while rootful Podman (console running as root),
Docker and Kiri omit it; SELinux defaults follow the profile.

Settings: `LIMES_LAUNCHER_SOCKET` (inside the console container, default `/var/run/docker.sock`)
and `LIMES_LAUNCHER_HOST_HOME` (the daemon-visible directory the console sees as `home`). Bind
sources are derived only from that mapping; a session workspace outside the state root or an audit
directory that cannot be mapped is refused. The flow creates the agent, starts it, then creates
and starts the gateway in the agent's network namespace, with labels and key/audit mounts matching
`LocalLauncher`. On any later failure only the IDs captured in this run are force-deleted; a
startup name collision is refused, never adopted. `status`/`diagnose` call `GET /containers/...`.
`stop` checks all three labels and the captured full ID for each container, then removes the
gateway before the agent (reverse discovery order). `soft_stop` signals the agent container with
Engine API `POST /containers/<agent>/kill?signal=SIGUSR1` (200/204/304 accepted; 404/409 become a
clear "not running ... use DELETE" error); because `limes` is PID 1 in the agent container, the
host's human-stop listener fires and the session finishes normally.

Before the agent starts, `start` seeds `ephemeral/<session>/work` from the read-only
workspace, recursively copying subdirectories (symlinks and special files are skipped). The
console pre-creates the bind-mount source directory, and the host treats an existing session
directory as a resumed run without creating its missing `work` directory; seeding first makes
the agent's `bash -lc` work and keeps the workspace copy semantics. A root-run console then
hands the ephemeral tree recursively to `LIMES_LAUNCHER_USER`, so the seeded files are writable
by the agent; the recursive walk uses `chown -R -h` so a symlink can never aim it outside the
ephemeral tree.

A finished socket session can be continued: `continue_session` inspects the old agent container
(which must still exist), recovers `LIMES_MODEL` from its environment, verifies and removes the
exited gateway and agent by labels and captured ID, and calls `start` with the same session id,
the new message as the task and `SessionSpec.resume = true` (the only place it is set; create
requests and `SessionSpec::new`/`Default` leave it false). The socket agent `Cmd` then appends
`--resume` before the new task, so the host builds its factual recovery briefing and includes the
new task (ADR 0037); the legacy local argv helper mirrors `--resume` when `spec.resume` is true,
but `Launcher::continue_session` is socket-only — `Local`/`K8s` return "not supported", and the
K8s Pod manifest refuses `spec.resume = true` with "continuing a finished session is not
supported by the Kubernetes launcher". Nothing sets `resume` automatically after a crash,
restart or container exit. The host's `--session` path keeps the transcript, counters and
ephemeral work copy; `socket_seed_ephemeral_workspace` skips an existing `work` directory so a
resume does not overwrite prior edits. The server triggers this only for a socket session whose
host lock is free; running sessions still append to the inbox.

Soft stop is available on the socket backend: `POST /api/sessions/{id}/stop` calls
`soft_stop`, which sends Engine API `POST /containers/<agent>/kill?signal=SIGUSR1`. `limes` is
PID 1 in the agent container (`deploy/container/entry.sh` ends with `exec limes`), so the host's
human-stop listener fires and the session finishes normally; 404/409 mean no running agent
container and become a 409 telling the caller to use `DELETE /api/sessions/{id}`. The capability
`stop_command` is true for a running socket session with a local session directory. K8s stays
501. The console depends on `curl` in the image; K8s keeps its existing `kubectl` path and the
legacy `local`/`kiri`/`docker`/`podman` aliases retain their CLI backends and `host.pid` stop.

The handle is passed by value. `status` returns `Result[SessionStatus, String]` (Rust parity; callers
may `unwrap_or(SessionStatus::Unknown)`). `diagnose` is best effort on Kubernetes: a
kubectl that cannot run/answer, a missing Pod or a foreign Pod returns `Ok(None)`.

### Launch records, owner, human channel

Launch records are **sync** `console/repo` calls (they append to/read the `launches` table in
`<home>/console.db`; the launcher has no direct `@db`); the owner-file and human-channel helpers
are **async** fs functions.
Call these instead of hand-writing `launches.jsonl` (legacy-only: imported once on first open
and renamed `launches.jsonl.imported`; new sessions never write it):

```moonbit
pub fn append_launch(home, record : LaunchRecord) -> Result[Unit, String]
pub fn read_launch(home, session) -> Result[LaunchRecord?, String]
pub fn find_by_request_id(home, request_id) -> Result[LaunchRecord?, String]
pub fn read_launches(home) -> Result[Map[String, LaunchRecord], String]
pub fn record_stop(home, record) -> Result[Unit, String]
pub async fn read_owner_file(state_dir) -> String?
pub async fn write_owner_if_absent(state_dir, owner) -> Result[Unit, String]
pub async fn append_human(dir, text) -> Result[Unit, String]
pub async fn ensure_human_dir(home, session) -> Result[String, String]
pub fn human_dir(home, session) -> String
```

`LaunchRecord` fields: `ts : Int64`, `session`, `backend`, `task`, `containers`,
`owner?`, `model_endpoint?` (`api_base?`, `api_style?`), `human_claim?`, `stopped_at?`,
`runtime?`, `request_id?`. In `launches.record_json` this package writes the **Rust serde
shape and order**: `ts`, `session`, `backend`, `task`, `containers`, then optional fields in
the order `owner`, `model_endpoint` (`api_base` then `api_style`, nulls preserved),
`human_claim`, `stopped_at`, `request_id`. `runtime` is parsed if a record carries it but is
**not written** by a launch, so the stored record matches the Rust oracle; the local profile
lives in the in-memory `SessionHandle.runtime` only. `request_id` is the client's intake key,
recorded verbatim only when it supplied one (ADR 0025); the `launches.request_id` column is
indexed but **not unique** (a stop-marked copy repeats it), and `find_by_request_id` reads the
newest row (`ORDER BY seq DESC`) for the replay path. The table is append-only (triggers reject
`UPDATE`/`DELETE`), records are validated before insert, and legacy torn/non-JSON lines are
skipped by the one-time import; a missing DB means no records. `SessionHandle::to_json` emits
`{session, backend, containers}` (Rust shape); `runtime` stays an in-memory field.
`ModelEndpoint::to_json`/`LaunchRecord::to_json` are also available for callers that build
their own JSON.

`human_dir(home, session)` is `<home>/human/<session>`; `append_human` writes one line to
`inbox.jsonl`, creating the directory. `write_owner_if_absent` creates `<session>/owner`
once with `create_new`: the same owner is a no-op, another owner is an error, control
characters are refused before any file exists.

### Human files and declared artifacts (P1a)

```moonbit
pub(all) struct HumanFile { id, name, path, bytes, sha256, created_at }  // path = "/human/files/" + name
pub fn HumanFile::to_json(self) -> Json
pub async fn attach_human_file(home, session, upload_id, limits : FileLimits) -> Result[HumanFile, String]
pub fn list_human_files(home, session) -> Result[Array[HumanFile], String]
pub fn is_human_file_not_running(error : String) -> Bool
pub fn human_files_dir(home, session) -> String
pub let human_file_id_prefix : String          // "hf_"
pub let human_file_not_running_prefix : String // "human files need a running session: "
pub let max_artifact_manifest_bytes : Int64    // 262144 (256 KiB)
```

`attach_human_file` requires a **running** session (launch record without `stopped_at`, meta
not terminal), loads the completed staging upload with the same validation as a source
(`load_attach_upload`/`verified_staged_bytes`, shared error messages), normalizes the upload's
name (nested relative names allowed), enforces the **shared source limits** (per-file
`max_upload_bytes`, count `max_sources`, total `max_session_source_bytes`; a duplicate name is
`conflict: a human file named "<name>" already exists in this session's human channel…`, count
`conflict: this session's human channel already holds N files; the limit is M`, total
`too_large: this session's human channel would hold N bytes; the limit is M`), writes the blob
`0644` under `0755` directories at `<home>/human/<session>/files/<name>` (a pre-existing
human-directory mode is left alone; no overwrite or symlink following), inserts the
`human_files` row (`hf_<24 hex>`), and consumes the staging upload only after success (a
cleanup failure is a warning). The `0755`/`0644` modes are deliberate: the session's agent may
run as a different uid under the root bootstrap and must be able to read `/human/files/…`
(the sibling `inbox.jsonl` is `0644` for the same reason). Unlike the console's private
`0700`/`0600` state, human files are **not secret**; the `/human` mount is read-only in the
agent and the launcher is the only writer, so readability never grants write access. On a DB failure it removes the
written blob and only the directories it created; a failed attach keeps staging for retry. It
never writes the inbox, sources, seed or workspace copy. `list_human_files` returns rows in
insertion order; a missing DB/rows is `[]`. `HumanFile.path` is the agent-visible
`/human/files/<name>` (the launcher already mounts `<home>/human/<session>` read-only at
`/human` for socket/local/K8s).

`snapshot_outputs` reads the optional model-written `outputs/artifacts.json` (see
`artifact_manifest.mbt`): valid declarations become `from: "declared"` artifacts; a declared
path under `outputs/` replaces the convention `from: "outputs"` entry (declared title wins, no
duplicate); a declared path elsewhere is an additional artifact. Malformed entries, the
manifest itself, missing/non-regular/symlink/outside paths and duplicate paths are skipped
tolerantly; the manifest is capped at 256 KiB and declared entries at `max_artifacts`; the
final artifact count limit and per-file `max_artifact_bytes` apply (`too_large: artifact
"<path>" is N bytes; the artifact limit is M bytes` for declared, the existing outputs message
for convention outputs). Same-sha reuse keeps the id and updates `from`/`title`, a changed sha
gets a new id and removes the old snapshot, and paths no longer output/declared keep their
artifact as history; pinned artifacts are always kept. Snapshot bytes remain under
`files/<session>/artifacts/<artifact-id>/<workspace-relative path>`; there is no MCP
`record_artifact` tool or new binary (the toolhost has no workspace mount).

### Git sources, Projects and push (P1b)

```moonbit
pub async fn materialize_repo_source(home, session, url, ref?, limits : FileLimits) -> Result[GitSource, String]
pub async fn materialize_project_source(home, session, project_id, limits : FileLimits) -> Result[(GitSource, @db.ProjectRow), String]
pub async fn rollback_repo_source(home, session) -> Result[Unit, String]
pub async fn push_session_branch(home, session, branch?) -> Result[PushResult, String]
pub fn validate_git_url(url) -> Result[String, String]
pub fn validate_git_ref(ref) -> Result[String?, String]
pub fn is_git_clone_failure / is_git_input_error / is_git_no_source / is_git_no_changes /
       is_git_push_running / is_git_workdir_gone / is_git_push_failure(String) -> Bool
pub let git_token_var / git_token_file_var / git_username_var / git_username_default /
        git_timeout_ms / git_not_available_message
```

**Token and child env.** `resolve_git_token` (private) reads `LIMES_GIT_TOKEN` (non-empty,
trimmed), then `LIMES_GIT_TOKEN_FILE` (explicit; missing/unreadable/empty → error), then the
config-directory `git.token`: the parent of `LIMES_CONSOLE_SECRETS_DIR`, then
`LIMES_CONSOLE_CONFIG_DIR`, then a legacy `LIMES_PROVIDER_KEY_FILE` sibling (absent →
anonymous; unreadable → error), else anonymous. Skill import uses the same resolver. `LIMES_GIT_USERNAME` defaults to `x-access-token`. `run_git` calls `git` with
a filtered environment (plus the token/username, `GIT_TERMINAL_PROMPT=0`,
`GIT_CONFIG_NOSYSTEM=1`, `GIT_CONFIG_GLOBAL=/dev/null`, a static credential helper reading
`LIMES_GIT_TOKEN` from the child env); `filtered_env` excludes `LIMES_GIT_TOKEN` and
`LIMES_GIT_TOKEN_FILE` from every session child env, and all error/stderr details are redacted
(`<redacted>`). The token is never in argv, logs, `console.db`, source rows, launch records,
the gateway or the agent env. `git` is a console-image dependency;
`ensure_git_available` fails with `git is not available in this console image; repository
sources need git` when missing.

**Clone (`materialize_repo_source`).** Validates session/url/ref; requires a fresh
`file_facts` state (no existing source mode) and empty seed; a commit-like ref (`7–40` hex) does
`git clone --no-checkout` then detached checkout of the resolved commit, any other ref does
`git clone --depth 1` with optional `--branch`; `rev-parse HEAD` must yield a 40-lowercase-hex
commit; the whole seed (including `.git`) must fit `limits.max_session_source_bytes`; one
`file_sessions.mode="repo"` + `sources` Git row (`url`, `ref?`, `commit`, `path=""`,
`bytes=0`, `sha256=""`, `original_name=url`) is saved. Timeout is `git_timeout_ms` (120 s).
Failures remove the seed and rows; a clone/input/auth failure is an input/clone error (server
maps to 400), a size failure is `too_large`, a non-empty seed/mode is a conflict (409).

**Projects (`materialize_project_source`).** Looks up the project (missing → `not found:
project "<id>"`), clones its `repo_url`/`ref` through `materialize_repo_source`, and, when
`instructions` is non-empty, writes it verbatim to `<home>/human/<session>/project.md` via a
temp file + rename (`0644`, human dirs `0755`, a pre-existing human-dir mode preserved) before
launch. A `project.md` write failure rolls the seed/source row back. There is no live shared
checkout; the session seeds its own clone.

**Push (`push_session_branch`).** Requires a finished repo session with a working copy
(`ephemeral/<session>/work`); loads the Git source row (URL + base commit) and resolves the
branch (default `limes/<session>`; 1–200 bytes of `[A-Za-z0-9._/-]`, no leading `-`/`/`, no
`..`/`//`, no `.lock` or `refs/` prefix). It stages all changes (`git add -A`), commits if
staged (author `Limes <agent@localhost>`, message `limes: session <id>`), refuses when `HEAD`
equals the base commit (`no changes to push: session "<id>" has no commits or working-tree
changes beyond <base>`), and runs `git push <url> HEAD:refs/heads/<branch>` **without force**
with the same token/env/redaction/timeout. The seed, `workspace.diff` and source row are not
changed. Errors: no repo, running, missing work copy, no changes, or a redacted `push failed for
branch "<branch>": …`; `PushResult { session, branch, commit, pushed }`. No PR/`gh`, SSH,
force push or model push.

### Skills and managed toolhost (ADR 0035)

> The console secret store and the model-proposed tool artifact store moved to
> `console/durable` in ADR 0037 wave 5 (Phase 2a): `secrets.mbt` (read/health + write/delete)
> and `tools.mbt` (manifest validation + candidates/active) are no longer in this package, and
> `console/launcher`'s public API has no `secret_*`/`is_secret_id`/tool-artifact symbols. The
> server calls `@durable` for those; the launcher keeps `now_seconds`/`random_id`/`sha256_hex`
> for its own use and imports durable test-only. `secrets_dir` still comes from
> `LIMES_CONSOLE_SECRETS_DIR` (local container `/config/secrets`); the local `start`/`up` entry
> mounts `<config>/secrets` rw at `/config/secrets`, the agent never mounts it, and `down`
> removes nothing from the store. Wave 6 adds the derived tool active-dir projection
> (`sync_tool_active`) in `console/durable/tools.mbt` + `console/server`, with DB-first revoke;
> no launcher API changes — the managed toolhost still reads `<home>/tools/active` read-only and
> the console starts/stops its container.

```moonbit
pub async fn import_skill_repo(home, url, ref?, name?, limits?) -> Result[Array[SkillImportResult], String]
pub async fn skill_set_enabled(home, name, enabled) -> Result[Unit, String]
pub async fn skill_delete(home, name) -> Result[Unit, String]
pub async fn toolhost_status / toolhost_start / toolhost_stop / toolhost_restart(...) -> ...
```
- **Skills (`skills.mbt`):** `import_skill_repo` clones one repository with the console Git
  token rules and timeout, finds skill directories at the root and under `skills/*/`
  (`SKILL.md` frontmatter must carry non-empty `name`/`description` ≤2000 bytes), enforces
  the name rule (`[a-z0-9][a-z0-9_-]*`, ≤64 bytes), file-count/byte/per-file limits and no symlinks or special files, copies
  each under `<home>/skills/<name>/` (backup + replace, with rollback of every earlier skill
  if a later placement or DB upsert fails), and returns metadata including the resolved commit
  and manifest SHA-256. `skill_set_enabled` moves bytes between `<home>/skills/<name>` and the
  hidden `.disabled-<name>` (host scan skips dot directories) and updates the row, rolling the
  rename back if the DB write fails. `skill_delete` stages the enabled/disabled directories as
  hidden `.deleting-*`, deletes the DB row, restores on DB failure and removes the staged bytes
  only after success. There is no model write path. The local/socket launcher
  mounts `<home>/skills` read-only at `/skills` in every session and sets `LIMES_SKILLS=/skills`
  (legacy local uses `<home>/skills`); the host still scans once per run into
  `<session>/skills/index.json`.
- **Managed local toolhost (`toolhost.mbt`):** the console's socket launcher starts/keeps one
  container named `limes-toolhost` on `limes-console-net` from `LIMES_TOOLHOST_IMAGE`
  (default `limes-toolhost:dev`; a published tag works), mounts `<host_home>/tools/active`
  read-only at `/tools` **and `<host_home>/tools/state` read-write at `/state`**, sets
  `LIMES_TOOLHOST_STATE=/state/idempotency.json`, runs as the launcher user (root bootstrap
  hands the state dir/file to that user; rootless Podman gets `keep-id`; rootful
  Podman/Docker/Kiri omit it), runs `serve --tools-dir /tools --listen 0.0.0.0:19876`, publishes
  no host port and carries `app.kubernetes.io/name=limes`, `limes/console-role=toolhost`,
  `limes/console-managed-by=limes-console`. Pure builders:
  `toolhost_create_body(settings, host_tools_active, host_state_dir, image, network, selinux,
  userns_keep_id)` and `toolhost_local_run_arguments(settings, host_tools_active, host_state_dir,
  image, network, selinux, userns_keep_id)`. Start is idempotent per labels; a running owned
  container is reused only when image, network and durable state bind (source/dest/rw), env
  `LIMES_TOOLHOST_STATE` and `Config.User` all match — otherwise it is replaced, so a
  pre-durable running container from before the upgrade is replaced automatically; a foreign
  same-name container is never replaced, stopped or adopted. A root-run console chowns
  `<home>/tools/state` (and an existing regular `idempotency.json`) to `settings.user`; a failed
  chown is a soft `failed` status. `LIMES_TOOLHOST_URL` set → mode
  `external` (no lifecycle); Kubernetes → mode `managed`/`unsupported`; a missing image is a
  soft `failed` with a build hint, never a throw.
  Status/detail is persisted in the `toolhost` singleton row. `down` on Linux best-effort
  removes the owned container; the Windows launcher's `up`/`down` also replace/remove a stale
  owned `limes-toolhost` with the same exact labels (foreign containers untouched).

### Probes (shared with setup)

```moonbit
pub let probe_timeout_ms : Int32 = 10_000
pub(all) struct ProbeResult {
  ok : Bool; profile : RuntimeProfile; version : String
  engine_ready : Bool; image_present : Bool?; message : String
}
pub async fn probe(settings : LauncherSettings, timeout_ms? : Int32) -> ProbeResult
pub async fn probe_runtime(profile, command, image : String?, timeout_ms? : Int32) -> ProbeResult
```

The whole probe (`version`, `info`, `image inspect`) is bounded by `@async.with_timeout`
(10 s default; children are hard-cancelled on timeout). Matrix:

| profile | version | engine | image |
|---|---|---|---|
| Podman | `<cmd> version` | `<cmd> info` | `<cmd> image inspect <image>` |
| Docker | `<cmd> version` | `<cmd> info` | `<cmd> image inspect <image>` |
| Kiri | `kiri version` | `kiri info`, falling back to `kiri engine status` | `kiri image inspect <image>` |

`ok` = version ran (exit 0) and engine is ready and (when checked) the image is present.
The result reports the profile it was given; the probe never falls back to another
runtime (setup enforces "explicit `--runtime` must not fall back"). `image_present` is `None`
when no image was requested.

### Pure helpers useful to setup/tests

`profile_from_command`, `resolve_local_profile`, `resolve_selinux`, `selinux_mount_suffix`,
`bind_mount`, `profile_supports_user`, `hardening_arguments`,
`local_agent_arguments`/`local_gateway_arguments`/`local_label_arguments`
(`local_gateway_arguments` takes the `AuditMount` and resolved SELinux flag),
`gateway_environment`, `agent_environment`, `podman_env_arguments`, `pod_manifest`,
`audit_mount`, `default_audit_file`, `resolve_local_audit_file`,
`resolve_local_audit_path`, `audit_dir_allowed`, `path_is_same_or_ancestor`,
`is_absolute_path`, `path_parent`, `path_basename`, `is_root_path`,
`pod_name`, `session_label_value`, `valid_dns1123_label`/`valid_dns1123_subdomain`,
`validate_session_id`, `generate_session_id`, `container_names`, `handle_for_session`,
`handle_for_backend`, `parse_inspect`, `parse_launch_record`, `status_from_pod`,
`diagnostics_from_pod`, `parse_pod_events`, `public_endpoint_base`.

## Adapter: core.LauncherSettings -> launcher.LauncherSettings

@@BT@@console/core@@BT@@ owns the deployment config, and its @@BT@@LauncherSettings@@BT@@ (in
@@BT@@console/core/config.mbt@@BT@@) now mirrors this package's fields and enum variants. The two
types are deliberately separate packages (the launcher has no core dependency), so
@@BT@@console/server@@BT@@ (or a small adapter module) maps them once, field by field. Both
structs have the same mutable field names and an inherent @@BT@@LauncherSettings::default()@@BT@@;
the only name differences are:

| core | launcher | why |
|---|---|---|
| @@BT@@LauncherBackend::NoLauncher@@BT@@ | @@BT@@LauncherBackend::Disabled@@BT@@ | MoonBit's @@BT@@Option::None@@BT@@ would be shadowed by a variant named @@BT@@None@@BT@@; @@BT@@as_str()@@BT@@ is still @@BT@@none@@BT@@ |
| @@BT@@namespace : String?@@BT@@ | @@BT@@kube_namespace : String?@@BT@@ | @@BT@@namespace@@BT@@ is a reserved word in MoonBit |
| @@BT@@core.RuntimeProfile@@BT@@ / @@BT@@SelinuxMode@@BT@@ / @@BT@@PullPolicy@@BT@@ | launcher enums of the same names | same variants (@@BT@@Podman/Docker/Kiri@@BT@@, @@BT@@Auto/On/Off@@BT@@, @@BT@@IfMissing/Always/Never@@BT@@) |

Everything else @@BT@@(backend, profile, command, image, provider_key_file, key_secret,
image_pull_policy, api_base, api_style, cpu_request, cpu_limit, memory_request,
memory_limit, skills_config_map, mcp_config_map, state_pvc, audit_pvc, human_pvc,
user, selinux, pull)@@BT@@ maps one to one. The adapter is then:

@@BT@@@@BT@@@@BT@@moonbit
fn launcher_settings_from_core(core : @core.LauncherSettings) -> @launcher.LauncherSettings {
  let settings = @launcher.LauncherSettings::default()
  settings.backend = match core.backend {
    @core.LauncherBackend::NoLauncher => @launcher.LauncherBackend::Disabled
    @core.LauncherBackend::Local => @launcher.LauncherBackend::Local
    @core.LauncherBackend::K8s => @launcher.LauncherBackend::K8s
  }
  settings.profile = match core.profile {
    @core.RuntimeProfile::Podman => @launcher.RuntimeProfile::Podman
    @core.RuntimeProfile::Docker => @launcher.RuntimeProfile::Docker
    @core.RuntimeProfile::Kiri => @launcher.RuntimeProfile::Kiri
  }
  settings.command = core.command
  settings.image = core.image
  settings.provider_key_file = core.provider_key_file
  settings.kube_namespace = core.namespace
  settings.key_secret = core.key_secret
  settings.image_pull_policy = core.image_pull_policy
  settings.api_base = core.api_base
  settings.api_style = core.api_style
  settings.cpu_request = core.cpu_request
  settings.cpu_limit = core.cpu_limit
  settings.memory_request = core.memory_request
  settings.memory_limit = core.memory_limit
  settings.skills_config_map = core.skills_config_map
  settings.mcp_config_map = core.mcp_config_map
  settings.state_pvc = core.state_pvc
  settings.audit_pvc = core.audit_pvc
  settings.human_pvc = core.human_pvc
  settings.user = core.user
  settings.selinux = match core.selinux {
    @core.SelinuxMode::Auto => @launcher.SelinuxMode::Auto
    @core.SelinuxMode::On => @launcher.SelinuxMode::On
    @core.SelinuxMode::Off => @launcher.SelinuxMode::Off
  }
  settings.pull = match core.pull {
    @core.PullPolicy::IfMissing => @launcher.PullPolicy::IfMissing
    @core.PullPolicy::Always => @launcher.PullPolicy::Always
    @core.PullPolicy::Never => @launcher.PullPolicy::Never
  }
  settings
}
@@BT@@@@BT@@@@BT@@

Then call @@BT@@@launcher.launcher_from_config(settings, config.home)@@BT@@ once at startup.
The audit ledger path is **not** a `LauncherSettings` field (it lives on core's
`Config.audit_file`): `LocalLauncher::new(settings, home)` resolves the same rule the
console does — `LIMES_AUDIT_FILE` when set and non-blank, otherwise
`<home>/audit/usage.jsonl` — so the gateway writes the file the spend quota reads without
changing the adapter. An adapter that already holds `config.audit_file` can call
`LocalLauncher::new_with_audit_file(settings, home, config.audit_file)` to pass the exact
path.
@@BT@@LauncherSettings::from_env(get)@@BT@@ in this package mirrors the core parser's defaults, aliases
(@@BT@@kiri@@BT@@/@@BT@@docker@@BT@@/@@BT@@podman@@BT@@ -> local + profile + default command), the
@@BT@@socket@@BT@@/@@BT@@kiri-socket@@BT@@ backend and @@BT@@LIMES_LAUNCHER_PROFILE@@BT@@, validation and
messages for every @@BT@@LIMES_LAUNCHER*@@BT@@ variable, including @@BT@@LIMES_LAUNCHER_USER@@BT@@,
@@BT@@LIMES_LAUNCHER_SELINUX@@BT@@ and @@BT@@LIMES_LAUNCHER_PULL@@BT@@; it exists so the launcher is
testable without core. Prefer the adapter above when core has already parsed the
environment, so there is one config source of truth.

## Runtime profiles, argv and the new knobs

- `SessionHandle.backend` and the launch record's `backend` (in `launches.record_json`) stay
  exactly `local` or `k8s`.
- Hardening (both containers): `--cap-drop=ALL`, `--security-opt`, `--pids-limit=256`,
  `--memory=1g`, `--cpus=1`, `--read-only`, `--tmpfs /tmp:rw,size=64m`.
  In the legacy host-CLI argv builder, Podman adds `--userns=keep-id` and uses
  `no-new-privileges`; Docker/Kiri omit `keep-id` and use `no-new-privileges:true`. (The socket
  launcher applies keep-id only for rootless Podman on both agent and gateway; see above.)
- `LIMES_LAUNCHER_USER` (default `1000:1000`): Podman, Docker **and Kiri** pass
  `--user <spec>` to the **agent** container on Linux and Windows; `profile_supports_user`
  is true for all three. Kiri 0.3.3 accepts `--user 0:0` and `--user 1000:1000` (real run on
  AlmaLinux 9.9: both succeed); setting `LIMES_LAUNCHER_USER=0:0` makes the agent image run
  as root. The gateway keeps the image user (the shipped `limes:dev` image runs as
  uid/gid 1000, `gateway_default_user`). Kiri remains a **root-equivalent runtime**: passing
  `--user` chooses the process uid inside a container Kiri does not isolate strongly, so
  treat Kiri-launched agents as downweighted.
- **Local usage ledger**: the console reads `LIMES_AUDIT_FILE` or
  `<home>/audit/usage.jsonl` (the file read is `console/durable/usage_ledger.mbt`, composed with
  `@core.sum_spend_text` by the server; the launcher only creates/mounts the directory). A local
  start creates that ledger's host directory, mounts it
  read-write at `/audit` in the **gateway container only**, and passes the gateway
  `LIMES_AUDIT_FILE=/audit/<basename>`; the agent gets neither the mount nor the variable.
  For the default path that is `-v <home>/audit:/audit` and
  `LIMES_AUDIT_FILE=/audit/usage.jsonl`. A custom `LIMES_AUDIT_FILE` mounts its parent
  directory at `/audit` and uses its basename under `/audit`. Inside `LIMES_HOME` only
  `<home>/audit` and its subdirectories are allowed; every other in-home location
  (`sessions`, `ephemeral`, `human`, `workspaces`, the home itself) and every ancestor of
  the home is refused, so the gateway can never mount session records rw. A directory
  outside `LIMES_HOME` is allowed as a dedicated ledger location. The path must be absolute
  (relative paths are resolved against the console's working directory). K8s already sets
  `LIMES_AUDIT_FILE=/audit/usage.jsonl` and mounts its audit volume.
- **Root console ownership (Linux)**: a root-run console creates host directories owned by
  root, while the agent runs as `LIMES_LAUNCHER_USER` and the gateway as the image user, so
  both would fail to write. When the console process is root (checked with `id -u` on Linux),
  after creating the session/ephemeral/audit directories the launcher chowns the session
  directory and the whole ephemeral tree to `LIMES_LAUNCHER_USER` (for example `1000:1000`, or
  `0:0` for a root-run agent) and the audit directory (and an existing regular ledger file) to
  `gateway_default_user` (`1000:1000`). The ephemeral tree is recursive because the socket
  launcher seeds `ephemeral/<session>/work` as root before the handoff; the walk is `chown -R
  -h` so agent-created symlinks are never followed. The session directory stays non-recursive.
  Non-root consoles do nothing: their uid already owns the directories. A root console with a
  non-numeric `LIMES_LAUNCHER_USER` that `chown` cannot resolve fails before any container runs
  with a clear message.
- SELinux: `On` adds `:z` (or `ro,z`) to **bind mounts only**; `Off` never does; `Auto`
  enables it for Podman on Linux and, for Docker/Kiri, when the host reports SELinux
  (`/sys/fs/selinux/enforce` or `getenforce`). Windows and macOS never append it.
  `resolve_selinux(profile, mode, platform, host_selinux)` is the pure decision used by both
  runtime code and tests.
- Windows: profile detection strips a trailing `.exe`; a `.cmd`/`.bat` command is run through
  `cmd.exe /C` instead of being exec'd directly; `\\\\?\\` prefixes are stripped from bind-mount
  sources. `--user` uses the same default.
- Image policy on local starts: `IfMissing` runs `<cmd> image inspect <image>` first and runs
  `<cmd> pull <image>` only when missing (never on every start); `Always` pulls;
  `Never` skips both.
- K8s `imagePullPolicy` stays the Rust knob (Pod field).

## High-risk behavior

- **Preflight**: before starting or pulling, both deterministic container names are
  inspected; if either exists the start is refused (external same-name containers are
  never adopted). `inspect <name>` is the full-JSON form.
- **Capture and rollback**: `run -d` stdout gives the actual container ID (fallback to the
  deterministic name only if the runtime prints none). If the gateway start fails, only
  the captured agent ID is removed; if the launch-record append fails, the captured agent
  and gateway IDs are removed. Rollback never addresses a container by name and never
  touches an external same-name container.
- **Stop**: each container is inspected; all three labels must match
  (`app.kubernetes.io/name=limes`, `limes/managed-by=console`, `limes/session=<DNS-safe id>`).
  The container is then removed by its **captured ID** (`rm -f <ids>`). A missing container
  is already stopped (idempotent); a container without the labels (old or foreign) is
  refused with a manual `rm -f <name>` hint and is never removed; a runtime error during
  inspect (not a "no such" error) or `rm` is an error, not silent success.
- **Credentials**: local/socket sessions are **lease-only** — the gateway gets
  `LIMES_PROVIDER_LEASE=1` plus the internal URL/token and no key; the console leases the
  provider/MCP credential from its DB rows + secret store. The legacy key path (reading
  `LIMES_PROVIDER_KEY_FILE`/`LIMES_LAUNCHER_KEY_SECRET`) remains only for the legacy
  host-CLI/K8s launchers and console-less Compose: there the key goes only into the gateway
  runtime child's environment (`-e LIMES_API_KEY` names the variable without the value) or
  the gateway Pod env inline / `secretKeyRef`. It is never on argv, in kubectl's environment,
  in logs, in a launch record, or in diagnostics. Every child is built with
  `inherit_env=false` and a filtered environment that strips `LIMES_API_KEY`,
  `LIMES_CONSOLE_TOKEN`, `LIMES_PROVIDER_KEY_FILE`, the Git token vars and the secret-store/
  config-dir variables from the agent; only the gateway lease config or legacy key is added.
  The audit mount adds only a host directory path and `LIMES_AUDIT_FILE=/audit/<basename>` to
  the gateway argv, never a key. The secret store and config dir never enter a session bind.
- **Audit mount is gateway-only**: the agent argv contains no audit mount and no
  `LIMES_AUDIT_FILE`; the gateway argv gets exactly one rw bind mount, the ledger's host
  directory at `/audit`, and the matching env. The mount source's directory must be outside
  `LIMES_HOME` or be `<home>/audit` / a subdirectory of it; the home itself, its ancestors,
  and every other in-home subdirectory (sessions, ephemeral, human, workspaces, ...) are
  refused. A custom `LIMES_AUDIT_FILE` therefore can never hand the gateway read-write
  access to session records. An audit path whose host directory cannot be created fails the
  start before any runtime command; the container runtime is never asked to create the
  ledger directory.
- **Root console ownership**: only when the console process is root on Linux does the
  launcher chown the writable host directories (session + ephemeral to
  `LIMES_LAUNCHER_USER`; audit directory and an existing ledger file to
  `gateway_default_user = 1000:1000`). It uses `id -u` to detect root and `chown` with an
  argv array (never a shell); a failed `chown` fails the start before any container runs,
  naming the path, owner and how to fix it. On Windows/macOS nothing changes, and a non-root
  console never chowns. A custom image whose gateway default user is not `1000:1000` needs
  its audit directory ownership adjusted out of band.
- **ETXTBSY retry**: exec'ing a runtime that is momentarily open for writing retries up
  to 10 times at 10 ms (the Rust launcher's busy-binary behavior), so concurrent test
  scripts or an in-place runtime upgrade do not turn into bogus failures.
- **P1b repository/Projects/push**: repo seeds (including `.git`) are cloned into
  `<home>/workspaces/<session>/`; `project.md` is written to
  `<home>/human/<session>/project.md` (`0644`/`0755`); push commits/stages only the ephemeral
  work copy and pushes to the source row's remote with the console-side token. The launcher
  never logs or returns the token; the token is filtered out of session child envs.
- **Human channel**: local sessions create `<home>/human/<session>` and mount it read-only
  at `/human`; K8s with `LIMES_LAUNCHER_HUMAN_PVC` creates the subPath directory before
  `kubectl create` and mounts the claim read-only at `/human` with `subPath: <session>`; the
  record carries `human_claim` and the gateway never mounts it. P1a human files are written by
  the console under `<home>/human/<session>/files/` (`0755` dirs/`0644` files so a
  different-uid agent can read them; a pre-existing human-dir mode is preserved; not secret)
  and read by the agent at `/human/files/<relpath>` on the same read-only mount; the launcher
  creates the `files` directory chain and rolls back only what it created.
- **Diagnostics**: local reports only a non-zero exit code. K8s reports phase,
  `agent`/`gateway` container states, and at most 10 newest events scoped to the Pod,
  with a `--request-timeout=5s` and an outer 5 s child bound; only status fields are
  copied, never spec/env/Secret material. Events are queried only after a failure was
  found; an events failure keeps the Pod evidence.

## Tests

Command: `moon test --target native console/launcher` (from the repository root; add
`/root/.moon/bin` to PATH if moon is not on it). **146** tests (was 156 before wave 5 moved the
6 tool-artifact and 4 secret-store tests to `console/durable`), all passing, with
`--deny-warn` too:

- `logic_wbtest.mbt`: ids, handles, profiles, Windows path/@BT@@.cmd` handling, SELinux, argv and
  user/SELinux/profile differences (including Kiri `--user` with `1000:1000` and `0:0`),
  audit-mount mapping (default, custom basename, Windows drive path, refusals),
  audit-directory policy (only `<home>/audit` and its subdirectories, or outside home),
  gateway-only audit env/mount, path resolution/ancestor guard, root owner specs, env
  isolation, `from_env`, endpoint redaction, launch-record parse/serialize, Pod
  names/labels, manifest shape (inline/Secret, claims, human PVC, API override),
  diagnostics, events, inspect parsing.
- `local_wbtest.mbt`: fake podman/docker/kiri scripts covering start ordering, key
  isolation, mounts, audit directory creation and gateway-only `/audit` mount/env, custom
  audit path mapping, in-home audit refusals (sessions/ephemeral/human/workspaces) with
  `<home>/audit/sub` allowed, audit refusal/failure before any run, root-console ownership handoff
  (and failed handoff), preflight refusal, rollback on gateway/record failure, label-checked
  stop by ID, idempotent second stop, foreign/old container refusal, inspect/`rm` error
  reporting, status Running/Exited/Unknown, diagnostics, image policy, invalid input
  refusals, profile argv shapes, and `ETXTBSY` retry. The two root-only ownership
  assertions are skipped when the test runner is not root; they ran under root in this
  environment.
- `socket_wbtest.mbt`: injected Engine API exchanges covering host path mapping, curl
  status parsing, start (labels, mounts, key only in gateway, recursive ephemeral seed),
  root ownership handoff of the seeded ephemeral tree and its no-follow symlink walk, status,
  label-checked stop by ID, all three profiles (rootful/rootless keep-id matrix for agent and
  gateway with a non-1000 user, `start` computing keep-id from `host_is_root()`), and soft stop
  (`kill?signal=SIGUSR1`, 200/204/304 accepted, 404/409 and unexpected statuses rejected).
- `k8s_wbtest.mbt`: fake kubectl covering manifest on stdin, Secret precedence, create
  failure, startup validation, phase mapping, label-checked stop, diagnostics with
  bounded events and best-effort behavior, human PVC.
- `probe_wbtest.mbt`: Podman probe, missing image, Kiri info fallback, engine/version
  failures, missing command, timeout.
- `records_wbtest.mbt`: append-only `launches` rows in `console.db` (newest-wins, stop
  markers, `request_id` replay ordering, invalid-record rejection, legacy import), Rust serde
  order, owner file, human channel.
- `files_wbtest.mbt`/`human_files_wbtest.mbt`/`declared_artifacts_wbtest.mbt`: upload lifecycle,
  source materialization and rollback, host-owned layout, snapshot/pin, **P1a human files**
  (running-session/conflict/limit/staging/rollback/no-message/`0755`-dirs/`0644`-files checks) and
  the **declared-manifest snapshot** (tolerant parse, title/duplicate/path rules,
  replace/add/history/limits).
- `skills_wbtest.mbt`: Git skill import (clone, frontmatter, limits, rollback), enable/disable
  renames, staged delete/restore; `toolhost_wbtest.mbt`: labels/pure builders, managed container
  create/reuse/replace/stop/status (state bind/env/user, keep-id, missing-image soft failure) and
  `@durable.tools_active_nonempty` for the lazy-start rule.
- `git_wbtest.mbt` (and related): token resolution order (`LIMES_GIT_TOKEN`, `_FILE`
  missing/unreadable/empty, config-dir sibling, anonymous) and redaction/session-env filtering,
  URL/ref/branch validation (allowed schemes, SSH/userinfo/leading `-`, traversal/`..`/`//`/
  `.lock`), commit-like ref full clone vs branch/tag shallow clone, seed size/rollback,
  project materialization and `project.md` (content/mode/rollback), push defaults/no-changes/
  running/missing work copy/no-force/failure, and `git` unavailable.
- `launcher_wbtest.mbt`: Noop, `launcher_from_config` for Local/K8s, 501 text.

### Contract harness (black-box golden contract)

Run the full golden suite against a rebuilt candidate (`just moon-console` -> `build/console/limes-console`):

```sh
console/tests/run.sh --golden --candidate-bin build/console/limes-console
# or: just moon-console-golden
```

- Full golden suite (`console/tests/run.sh --golden --candidate-bin build/console/limes-console`):
  **43/43 pass, 0 runtime-protocol advisory, 0 failed** on 2026-12-21 after the DB-backed
  re-record, and `--strict-runtime-protocol` passes 43/43 (the 2026-12-19 run passed 43/43
  with 12 advisory diffs; re-recording the 22 cases affected by `console.db` refreshed those
  baselines to the current candidate). The launcher group is 10/10 and the
  `@@BT@@k8s@@BT@@` group 8/8. The golden store holds 43 cases: 18 oracle-captured and 25
  candidate-recorded — the eight earlier candidate cases plus the 17 oracle-captured cases
  re-recorded on 2026-12-21 for the `console.db` launch/audit rows and error text
  ([ADR 0024](../../docs/adr/0024-candidate-recorded-goldens.md)); the four K8s goldens were
  re-recorded a second time after the harness began normalising the random K8s MCP session
  token env value. See `console/README.md` and `console/tests/README.md` for the composition
  and the DB snapshot representation.

The harness was built as a black-box oracle comparison by the contract-tests task; the
filesystem/API parity includes DB-backed launch and audit rows (`console.db`), owner files,
human inboxes and error shapes (legacy `launches.jsonl`/`console-audit.jsonl` are import-only
and `.imported` markers are inert). @@BT@@rust_io_detail@@BT@@ maps MoonBit OS errors to Rust's @@BT@@No such file or directory (os error 2)@@BT@@
and @@BT@@Not a directory (os error 20)@@BT@@ wording for the error details both consoles surface.

## Known gaps / limits

- **P1a human files and declared artifacts are P1a-only**: human files need a running session,
  have no delete/rename/overwrite, and are reachable by the agent only through shell (the five
  imports have no file read); `record_artifact` is a model-written manifest, not an MCP tool
  (a call form remains future). **P1b Git/Projects/push** are also deliberately narrow: no SSH
  remotes, PR creation/`gh`, force push, zip bundle, live project checkouts or multi-repo
  sessions; push is a person action on a finished repo session's work copy; `git` is in the
  console image and needs egress + a console-side token; `project.md` is person input, not
  prompt-injected. Real K8s human-file/project/repo runs rely on the human/shared claims and
  console PVC; no live Docker/Podman/K8s run is recorded from this tree.
- **ADR 0035 limits (secrets/skills/toolhost):** the console secret store is files (`0600` in a
  `0700` dir) outside `$LIMES_HOME`, owned solely by `console/durable/secrets.mbt` since wave 5
  (writes only from the person-authenticated registry API; reads only via core's
  `SecretReadPort`/discovery); a DB restored without it leaves providers/MCP servers
  without credentials. Skills are Git-imported only (one repository per import, no editor, no
  rename/other source kind); bytes live under `<home>/skills/` (disabled ones under hidden
  `.disabled-<name>`, which the host scan skips). The managed toolhost is local/ socket
  only: K8s reports `unsupported` (its Deployment/Service is separately applied and unchanged),
  `LIMES_TOOLHOST_URL` external mode has no lifecycle, status is reported state rather than a
  health loop, and a missing image is a soft `failed`. Its `<home>/tools/state` mount keeps
  started/finished idempotency facts across recreate (ADR 0037) and it still never auto-retries
  an unknown outcome. Windows `up`/`down` clean up a stale
  owned `limes-toolhost` (exact labels; foreign containers untouched). No MCP server-side
  MCP discovery is person-triggered only (no automatic/background discovery), and there is no secret reveal.
- **Storage-layer debt (ADR 0037):** the **remaining main** durable file/blob store still lives in this
  package (`files` incl. `artifact_manifest`, `human_files`, `git`, `skills`, plus `toolhost` lifecycle)
  — moving it to `console/durable` is the remaining Phase 2 work; wave 5 moved the console secret store
  (`secrets.mbt`, read/write/delete/health) and the tool artifact store (`tools.mbt`, manifest validation
  + candidates/active) to `console/durable`, wave 6 moves the active-dir projection there too
  (`sync_active_tools`/`read_tool_candidate_artifact`, `sync_tool_active` outbox rows; DB-first revoke in
  server), and the package imports durable test-only
  (`tools_active_nonempty`). The journal/checkpoint/transcript read model and the Phase 3 file adapters
  (retention sweep, usage-ledger read, MCP catalog writes, active-dir sync) are in `console/durable`. `console/launcher`
  production code has **0** direct `@db` references (it calls `console/repo`); production `console/core`
  is filesystem-free and the layer gate prints 7 `ok` lines / **94** production files (core/durable off
  `@db`; server/launcher 0/0; wave 6 adds no file). Tool manifest validation now lives with the durable store rather than core
  (target-placement debt). The Postgres seam and the target repository/runtime/durable ports for the
  remaining file/store operations remain Phase 3. ADR 0037 Phase 4 is partial (Phase 4a/4b): the
  schema-v7 outbox and person-triggered reconciler live in `console/db`/`console/repo`/`console/server`
  and cover two derived projections — MCP catalogs and tool active dirs; other cross-store writes
  (including this package's file seeds, uploads, workspaces, snapshot blobs, human files, Git seeds,
  skill bytes) still use explicit-boundary materialization with rollback-on-known-error. The old
  "tool revoke removes the active directory before the DB revoke" gap is replaced by DB-first revoke +
  visible pending repair: a persistently failing removal can leave a stale dir a hot-reloading
  toolhost may still serve until a boundary/reconcile succeeds (catalog no longer advertises it; failed
  fact visible); active-dir mutations/syncs serialize on the server's process-local
  `tool_active_lock` (one console process per home; no cross-process lock), a failed activation rolls
  back from the DB active set (not blind remove-by-name), and the candidate manifest `name` must
  equal the desired active name; last-good bytes can still be served while a candidate read fails;
  `lstat` non-not-found errors are treated as `Unknown`/absent (EACCES/EIO edge); a failed startup
  sync does not block the lazy rule; candidate read is lstat-then-read (TOCTOU); the toolhost scans
  hidden/symlinked entries (pre-existing); the pre-existing toolhost start/stop-before-row gap
  remains and is not covered by the outbox. Outbox
  pruning, a UI and a background/automatic reconciler remain debt (startup explicit boundaries sync
  active dirs before the existing lazy toolhost rule, materialize catalogs and may resolve open rows,
  then warn). Continuation stays person-triggered only (no auto-resume/retry/replay).
- **Real runtime coverage**: this package's unit tests use fake runtime scripts and pure
  logic. Real Kiri 0.3.3 runs were exercised on AlmaLinux 9.9 (non-root console with
  Kiri; `--user 0:0` and `--user 1000:1000`; root-console launch and usage ledger); real
  Docker/Podman/kubectl smoke on that host is still the remaining gap.
- **Kiri is root-equivalent**: its profile now passes `--user`, so the agent runs as
  `LIMES_LAUNCHER_USER` inside the container, but Kiri's container boundary is not a strong
  security boundary. Treat agents launched through Kiri as downweighted.
- **Root console ownership is Linux-only and numeric-user friendly**: when the console runs
  as root, it detects root with `id -u` and chowns writable host directories with `chown`.
  The session/ephemeral owner is `LIMES_LAUNCHER_USER` (use a numeric `uid:gid` such as
  `1000:1000` or `0:0`; a name only works if the host resolves it); the audit directory is
  given to `gateway_default_user = 1000:1000`, matching the shipped image's default user.
  A custom gateway image running as another uid needs the audit directory ownership adjusted
  out of band. A non-root console whose uid differs from `LIMES_LAUNCHER_USER` still needs
  the person to arrange directory ownership (or use `LIMES_LAUNCHER_USER` matching).
- **Audit ledger mount granularity**: the local launcher mounts the ledger's parent directory
  at `/audit`, not a single file, so the gateway can create the ledger under a read-only
  root. A custom `LIMES_AUDIT_FILE` must therefore live in a dedicated directory: either
  outside `LIMES_HOME`, or `<home>/audit` / a subdirectory of it. The home itself, any
  ancestor of it, and every other in-home directory (`sessions`, `ephemeral`, `human`,
  `workspaces`, ...) are refused because mounting them rw would expose console state to the
  gateway. The supported default is `<home>/audit/usage.jsonl`; `<home>/audit/custom.jsonl`
  or `<home>/audit/sub/custom.jsonl` are allowed. K8s keeps its own `/audit` volume and
  `LIMES_AUDIT_FILE=/audit/usage.jsonl`.
- **Windows `.cmd` execution** is implemented as `cmd.exe /C` in `program_for_command` and
  covered by a pure test, but was not executed on a Windows host here.
- **Id validation** is duplicated from the removed Rust console's `crates/console/src/ids.rs`
  inside this package (`validate_session_id`) so the launcher does not depend on `console/core`.
  The rules match that historical implementation; when core exports its own validator, dedupe
  (the launcher accepts any validator with the same contract).
- **Stop inspects by name to obtain the ID and labels, then deletes by ID** (the handle
  is rebuilt from the session id and carries names, not IDs). External same-name
  containers are still never removed; this is the closest faithful reading of "validate
  labels, inspect by ID, delete by ID" with the Rust handle shape.
- **`runtime` is in-memory only on the launch record path** (see above). If the console later
  wants the profile persisted for UI/debugging, set `record.runtime = Some(profile)` in
  `LocalLauncher::start`; `to_json_string` already serializes it in Rust's optional-field
  position, at the cost of one extra key versus the Rust oracle.
- **`LIMES_LAUNCHER_PULL`** is a plan-added variable with values `auto`/`missing`/`if-missing`
  (default), `always`, `never`. It is parsed by the launcher; `core` must pass it
  through (or call `LauncherSettings::from_env`).
- The `K8sLauncher::new` command check uses `@fs.kind` + `can_execute` and PATH
  lookup; a Windows `.cmd` kubectl wrapper may need `PATHEXT`-aware checking that was not
  exercised here.
