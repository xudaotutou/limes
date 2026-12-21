# ADR 0031 — Session file I/O: sources, copy-on-write workspace, artifacts

Status: accepted
Date: 2026-12-21
Related: [ADR 0030](0030-containerized-console-and-socket-launcher.md) (containerized console
and socket launcher), [ADR 0029](0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)
(five imports and the tool bridge), [ADR 0017](0017-tool-artifacts-and-toolhost.md) (session
capability document, tool artifacts), [ADR 0023](0023-two-readers-one-contract.md) (session
readers), [ADR 0005](0005-security-posture.md), [ADR 0022](0022-moonbit-first-language-policy.md)

## Acceptance

Accepted by the person on **2026-12-21**: ADR 0031 is accepted and **all recommended answers**
to the questions at the end are accepted. **P0 — session file I/O: uploads as sources, the
copy-on-write workspace, `outputs/` and pinned artifacts, the `allow_shell` requirement, K8s
shared session storage and `GET /api/host` — is implemented in this change.** P1 (Git sources
and projects), P2 (the host bridge) and P3 (connectors) remain pending; the resolved questions
at the end record the answers. Where this ADR and the P0 implementation contract differ in
detail, the implementation follows the contract: the two-step upload (`POST /api/uploads` then
`PUT /api/uploads/{id}/content`), `fsWrite = allow_shell`, `outputs/` plus explicit pin, the
`/mcp` surface unchanged, the `LIMES_MAX_*` limits and `GET /api/host`'s `files` capability are
the P0 shapes.

**P0.1 (Freehand review fixes, 2026-12-21, task-18)** followed the first P0 cut: host file
facts (`sources.json`, `artifacts.json`, artifact snapshots) moved out of the session record
into the host-owned `<home>/files/<session>/`, and shell consent became explicit — attaching
files never selects `allow_shell`; the person ticks **Run commands** and Create is blocked
until they do. The update block and the Freehand check at the end record the details.

## Context

### What mainstream agent products converged on (2026-12)

The survey behind this ADR looked at Claude Code/Cowork, ChatGPT/Codex, Cursor/Grok Build,
Devin, OpenHands, Replit, Manus and Qwen Code, plus the OpenAI Agents API and MCP. The
consistent shape is **not** "give the agent a mounted host directory". It is four distinct
objects:

- **Sources** — read-only inputs: uploaded files, a Git repository, links/connectors, or a
  snapshot of a local folder. Adding a source makes it available; it does not inject its
  contents into the prompt (Qwen Code's design says this explicitly, and ChatGPT Project
  sources behave the same). Replit separates "Import a project" from "Upload a file"
  (context) for this reason.
- **Workspace** — the writable tree the agent edits. Local-first products pick a folder
  through a desktop app (Claude Desktop project folder, Codex local projects, Devin
  Desktop); cloud products start a clean repo checkout, a Git worktree, or a per-task
  workspace (Codex Local/Worktree/Cloud, Claude Code cloud, Cursor Cloud Agents); parallel
  tasks get independent worktrees/copies, not a shared directory.
- **Artifacts** — deliverables: generated documents, spreadsheets, decks, patches. They are
  previewed, downloaded individually or as a bundle, reviewed as a diff/PR, or saved back;
  several products snapshot them so they survive the disposable workspace (OpenAI publishes
  `/workspace/outputs` files as immutable artifacts; Manus restores attachments and
  artifacts after its sandbox is recycled; Devin keeps an artifacts rail).
- **Project** — an optional persistent container of repos/folders, instructions and memory
  across sessions (ChatGPT Projects, Codex local projects, Claude Projects, OpenHands
  Projects, Replit Projects).

Two more observations matter for Limes:

1. **Local folder access is a desktop/helper capability.** Browser `showDirectoryPicker`
   is Chromium-only (Firefox and Safari do not support it); real local-folder UX therefore
   comes from a host app or helper. Code input/output in cloud products is **repo-first**:
   GitHub/GitLab/Bitbucket/Azure checkout → branch/worktree → diff/PR. Local-to-cloud moves
   are explicit about what travels: Cursor's Move to Cloud drops uncommitted changes;
   Claude Code clones GitHub or uploads a local repository bundle and, on macOS/Linux/WSL,
   leaves `.env`, key files and other credentials out of the bundle.
2. **The unit of review is a diff, not a directory.** Every serious product lets a person
   review changes before they land (Codex review pane and worktree handoff, Claude Code
   diff/worktrees, Devin Review, Cursor PRs, OpenHands git overview). Live bidirectional
   mounts are the exception, not the pattern.

### What Limes already has, and what constrains a design

Limes is not a blank slate. These are the facts this design must fit (checked in the tree
at `6ea0b29`):

1. **The workspace lives inside the state root, and the launcher owns it.**
   `SocketLauncher` accepts only a workspace under `<home>` and defaults to
   `<home>/workspaces/<session>`; `K8sLauncher` gives the Pod an empty `workspace` volume
   at `/work` and a `state` volume at `/state`. `console/launcher` is the only package
   allowed to create the session/workspace/ephemeral/human directories.
2. **The host already implements copy-on-write and reviewable write-back.** Session
   processes are launched with `LIMES_EPHEMERAL=1` and `LIMES_WORKDIR=/work`. The host
   copies the read-only seed into `<home>/ephemeral/<session>/work`, runs there, writes
   `<home>/ephemeral/<session>/workspace.diff` at the end, and `limes run --apply` is a
   person's flag, never the model's. The socket launcher pre-seeds the copy so the host
   does not skip it. The `workspace` crate comment calls this the answer to irreversible
   actions: "copy the tree in, let the session work on the copy, and return a diff."
3. **Files are reachable from the guest only through shell commands.** The five imports
   (`work`, `control`, `memory`, `llm`, `state`) have no file APIs; `work.execute` runs
   `bash -lc`. The capability document has `fsRead`/`fsWrite`, but the host's permission
   matrix today enforces only shell/forge (`LIMES_ALLOW_SHELL`/`LIMES_ALLOW_FORGE`), and
   the console's New form does not expose `allow_shell` (it defaults to `false`, making
   console sessions tool-first). A file UX for normal console sessions is therefore also a
   **capability-grant UX**: either the session is explicitly granted shell, or the design
   needs a first-party tool path (not part of this proposal).
4. **The HTTP server is deliberately read-only, and has a 64 KiB JSON body cap.** Writes
   are allow-listed to `console/launcher`, `console/session`, `console/src`, audit/retention
   and setup by `scripts/check-console-security.sh`; only launcher/src may spawn processes.
   Routes are hand-matched exact paths (`console/server/routes.mbt`), and the JSON body cap
   is `max_body_bytes = 64 KiB`. MoonBack does expose streaming request bodies
   (`req.body.reader`) and streamed responses (`res.respond` + `writer.write`), so uploads
   and downloads need a streaming path that bypasses the JSON reader.
5. **The console browser surface is same-origin with the bearer token.** The UI keeps the
   token in `sessionStorage`. Serving an uploaded HTML/SVG/PDF as same-origin inline content
   would be an XSS path to that token; previews must be safe by construction.
6. **Retention prunes only `ephemeral/`.** `workspaces/`, `sessions/` and `human/` persist.
   Anything that must outlive the working copy (sources, artifact snapshots) cannot live
   only in `ephemeral/`; anything large that lives elsewhere in the state root changes the
   storage story and must be documented.
7. **Local and K8s share one console image and one API, but not one filesystem.** In the
   local shape the console container sees host `$LIMES_HOME` at `/state` and the socket
   launcher maps it through `LIMES_LAUNCHER_HOST_HOME`. In K8s the console has its own PVC,
   and a session Pod's `state` volume is a shared claim only when
   `LIMES_LAUNCHER_STATE_PVC` is set; the Kustomize single-node component mounts that claim
   into the console at `/state/sessions` only. Without the shared claim a Pod's volumes are
   emptyDir and the console cannot put bytes into them.
8. **Host entries already exist on both client OSes.** Linux bootstraps the console with
   `console/src/bootstrap.mbt`; Windows/Kiri uses the Node `tools/limes-launcher`. A native
   folder picker and host-side read/write belong to these entries, not to the console
   container or the session API.

The current console has no file surface at all: `POST /api/sessions` accepts `task`,
`session`, `model`, `allow_shell`, `allow_forge`, `request_id`; session views read the
record and the UI only has the transcript/timeline and the read-only tool-artifacts panel.
The only way to give a session a non-empty workspace today is to write into
`<home>/workspaces/<session>` in the state root by hand, or to call the API with a workspace
the launcher accepts — which, on a remote K8s console, is not a product path at all.

### Problem

Give a person a product-grade way to bring files into a session and take results out,
that works in the local shape **and** the K8s shape, without turning arbitrary host mounts
into the product surface, without breaking the workspace-under-state-root invariant, and
without inventing a second execution or credential path.

## Decision

### 1. Product model: Sources → Workspace → Artifacts (+ optional Project)

| Object | What it is | Where it lives | Who may write |
|---|---|---|---|
| **Sources** | Immutable inputs attached at session creation: uploaded files/folder trees, or (P1) a Git repository | bytes in `<home>/workspaces/<session>/sources/...` (or repo at the seed root); metadata in host-owned `<home>/files/<session>/sources.json` | console `launcher` workspace helper for the seed and the file facts; never the agent (host-owned — §3) |
| **Workspace** | The writable copy the agent edits, and its diff against the seed | `<home>/ephemeral/<session>/work/`, with `workspace.diff` next to it | the host (`limes`) and, through the host, the agent; console reads only |
| **Artifacts** | Files the person is meant to keep: `outputs/` deliverables plus pinned files, snapshotted so they survive `ephemeral/` pruning | host-owned `<home>/files/<session>/artifacts/<artifact-id>/<name>` + `<home>/files/<session>/artifacts.json` | console `launcher` workspace helper (copies from the work copy); agent writes the originals in the work copy; the snapshot and metadata are host-owned (never agent-writable — §3) |
| **Project** (P1) | A persistent repo/folder + instructions + sources shared by several sessions | `<home>/projects/<project-id>/` + per-session worktrees/seed | console launcher |

For v1 a session has **one source mode**: `files` (uploads/folder snapshot under
`sources/`), `repo` (P1; a checkout at the seed root), or `empty` (today's behaviour).
P0 implements `files` (uploads only) and `empty`; `repo` arrives with P1, and Git + uploads
mixed in one seed is a later extension. This keeps prompts, paths and export semantics
unambiguous.

The agent never sees the difference between "a local folder", "an upload" and "a repo
checkout" in its runtime contract: it still runs in `/state/ephemeral/<session>/work`,
with the seed copied there, and `/work` still holds the read-only seed. **No WIT, guest,
gateway or toolhost change is needed.**

### 2. Invariants this design keeps

- **No host mounts as UX.** A session's seed is always under `<home>/workspaces/<session>`;
  the launcher's "workspace inside the state root" check stays. Local folders enter as a
  copied snapshot (P2), not as a live bind mount. An optional live-folder mode is out of
  scope and would need its own ADR.
- **The console server and core stay read-only.** New byte-writes live in the existing
  `console/launcher` package (already the owner of workspace/state directories, spawns and
  launch records), behind a small workspace/file-store module. `console/server` streams
  request bytes into that module and reads from it; `scripts/check-console-security.sh`
  needs no new write exception, and no sixth console package (which would change the
  seventeen-interface list and the five-package docs).
- **The provider key and the gateway are untouched.** File bytes never enter the gateway;
  `sources`/`artifacts` never carry a provider key. A Git token (P1) is a separate secret,
  lives only in the console/launcher host process (env or config-dir file), never in the
  agent environment or `sources.json`, and is never printed.
- **Freehand holds.** Sources are made available; their contents are not injected into the
  model's context by the host. The person's task text (or the model's own commands) decides
  what to read. The console records what was attached, when, and from where; it records no
  claim that the model used it.
- **Host file facts are host-owned.** `sources.json`, `artifacts.json` and artifact snapshots
  live under `<home>/files/<session>/`, never in the agent-writable session record or the
  workspace. The agent can at most read `files/` read-only where the mount allows it (the
  local socket path; not on the K8s shared claim); it cannot modify the console's record.
- **The workspace is disposable; the original is untouched.** Agents edit the ephemeral
  copy; `workspace.diff` is the record; applying changes back to a host folder or pushing a
  branch is an explicit person action (P2/P1), never automatic.
- **One root session per process.** "Project" groups sessions; it does not multiplex one
  workspace across parallel processes. Parallel code sessions use independent seeds/worktrees.
- **Single-operator console.** No sharing links, no multi-user ACL. Files belong to the
  operator who holds the token; that is stated in the UI and limits.

### 3. Layout and data contracts

```text
<home>/
  uploads/<upload-id>/meta.json            staging while the person composes a session
  uploads/<upload-id>/blob                 streamed bytes, size/hash checked, TTL-cleaned
  files/<session>/                         host-owned file facts (never agent-writable)
    sources.json                           attached sources (metadata + provenance)
    artifacts.json                         published artifact metadata (immutable entries)
    artifacts/<artifact-id>/<relpath>      snapshots copied from the work copy
  sessions/<session>/                      session record (`meta.json`, memory, logs, exec, human)
  workspaces/<session>/                    seed (read-only to the agent)
    sources/<relpath>                      files mode
    <repo files>                           repo mode (incl. .git), P1
  ephemeral/<session>/work/                working copy (rw for the agent; pruned)
  ephemeral/<session>/workspace.diff       host-written diff vs the seed
  projects/<project-id>/                   P1
```

`<home>/files/<session>/sources.json` (v1):

```json
{
  "version": 1,
  "session": "…",
  "mode": "files",
  "sources": [
    {
      "id": "src_…",
      "kind": "upload",
      "title": "requirements.pdf",
      "path": "sources/docs/requirements.pdf",
      "bytes": 18422,
      "sha256": "…",
      "original_name": "docs/requirements.pdf",
      "created_at": 1797811200
    }
  ]
}
```

`created_at` and `expires_at` are Unix seconds (integers) in `sources.json`, `artifacts.json`,
`uploads/*/meta.json` and the JSON API; the UI formats them as `YYYY-MM-DD HH:MM UTC` (and
tolerates an ISO string).

For `repo` mode (P1) the entry carries `kind: "git"`, the sanitized clone URL (no
credentials), ref, resolved commit, and the workspace path; a folder snapshot (P2) is stored as
uploads with their relative names and an `origin: "host-folder"` marker (the grant id never
leaves the host bridge). `artifacts.json` holds `id`, `session`, `path`, `title`, `bytes`,
`sha256`, `created_at`, `from` (`outputs` or `pinned`); `path` is workspace-relative (`outputs/…`
for outputs, the pinned file's workspace-relative path for pinned entries). Artifacts are
immutable snapshots: a re-written file gets a new artifact id and replaces the old entry for the
same `from` + `path` (the old snapshot directory is removed), rather than mutating the old
snapshot; an output removed from `outputs/` keeps its existing artifact.

`uploads/<id>/meta.json` holds `version`, `upload_id`, `name`, `size`, `sha256?`, `state`
(`pending`/`complete`), `bytes`, `created_at`, `expires_at`; `blob` is the append-only bytes
file written while pending and verified on `upload_finish` (size, and the hash when supplied).
An expired or abandoned staging directory is removed by the upload TTL sweep
(`prune_uploads`, run opportunistically when a new upload begins; `LIMES_UPLOAD_TTL_SECONDS`,
default one hour); bytes in staging are never a source until the session is created.

**Host file facts are host-owned (P0.1).** `sources.json`, `artifacts.json` and
`artifacts/<id>/…` live under `<home>/files/<session>/`, outside the agent-writable session
record (`<home>/sessions/<session>/`). On the single-host socket path the agent's `/state` bind
is read-only, so it can find and read `files/` but cannot modify it; on Kubernetes `files/`
stays on the console's own `/state` PVC (the `limes-console-state` claim) and is **not** on the
shared session-storage claim the session Pod mounts, so the Pod does not see it at all.
`<home>/sessions/<session>/` remains the session record and is model-writable as before (the
existing `meta.json`/`exec.jsonl` caveat; see [limitations](../limitations.md)); the console
never treats model-writable files as its record, and the launcher still re-validates every
stored path (under `sources/` or `artifacts/<id>/`; normalized, no symlinks) before reading.

### 4. Materialization: who does what, and when

The console creates a session in one request; there is no draft-session lifecycle.

1. The browser (or host bridge) uploads each file to staging (`POST /api/uploads` then
   `PUT /api/uploads/{id}/content`), getting upload ids.
2. `POST /api/sessions` carries `sources: [{ "kind": "upload", "upload_id": "…" }, …]`
   (and, P1, `{ "kind": "git", "url": "…", "ref": "…" }`). P0 accepts only `kind: "upload"`;
   an unknown kind (including `git`) is refused with 400 naming P1. The handler validates the
   request, quota, and that `allow_shell` is true when sources are present (see §6).
3. The handler resolves the session id (the requested one, else a fresh id) and calls the
   shared workspace helper to **materialize the seed before `launcher.start` creates any
   container or Pod**:
   - uploads: normalize/validate each relative name, copy the blob into
     `<home>/workspaces/<session>/sources/<name>`, write `<home>/files/<session>/sources.json`,
     and refuse duplicate
     target paths (409, the UI renames) rather than silently overwriting;
   - git (P1): run the clone/checkout in `console/launcher` (the allowed spawn point) into
     the seed, with the token in the child environment only; the workspace helper or
     `git.mbt` writes the sanitized metadata;
   - then `launcher.start` receives the explicit session id (`session: Some(id)`) and the
     existing `SocketLauncher`/`K8sLauncher` path continues unchanged (it already seeds
     `ephemeral/<session>/work` from the workspace and mounts the seed read-only).
   On success the consumed staging blobs are deleted and an `attach` audit row records the
   session; on a launch failure the materialized seed and `files/<session>/sources.json` are
   rolled back
   best-effort and the staging blobs stay for a retry until TTL. A duplicate `request_id`
   replays the original session without materializing again; a fresh request naming an already
   materialized target is a conflict, not an overwrite.
4. **K8s** materialization needs the shared session-state claim (see §8). Where no claim is
   configured, the capability is reported off (`GET /api/host` reports `files: false`), and
   uploads and a request with `sources` are refused with 400 on K8s without the claim and on the
   legacy local launcher, while the read-only `none` launcher keeps its 501 for create, instead
   of writing a seed the Pod cannot see.

Git is P1, not P0: it needs `git` in the console image (or a host helper), a credential
source, clone bounds, and an export story. P0's files/folder path needs none of that and
covers documents, data and small archives.

### 5. HTTP surface (new routes; all under the existing bearer auth)

| Method & path | Purpose | Notes |
|---|---|---|
| `POST /api/uploads` | Begin staging: `{name, size, sha256?}` → `{upload_id, name, size, expires_at}` | validates relative path/size/count before bytes; JSON request, refused with 400 when file sources are off |
| `PUT /api/uploads/{id}/content` | Stream bytes (`application/octet-stream` or absent), exact `size`, optional hash | chunked write appended to the staging blob; 413 on overflow; 415 for another content type; finish verifies size/hash; 409 if already complete |
| `DELETE /api/uploads/{id}` | Drop a staged upload before create | no-op/204 if gone; only staging |
| `POST /api/sessions` | Existing body + optional `sources` array | response shape unchanged; `request_id` idempotency unchanged; sources fixed for the session; sources require `allow_shell: true`; P0 accepts only `kind: "upload"` |
| `GET /api/sessions/{id}/sources` | List attached sources | from `sources.json`; no bytes |
| `GET /api/sessions/{id}/sources/{sid}/content` | Download a source | `Content-Disposition: attachment`; served from the seed; not audited |
| `GET /api/sessions/{id}/workspace` | Bounded workspace tree (work copy if present, else seed) + `running` and `diff` indicators | skips `.git`, heavy dirs and symlinks; bounds on entries/depth; reports skipped dirs and truncation |
| `GET /api/sessions/{id}/workspace/file?path=…[&download=1]` | Read/preview/download one file | normalized relative path; no symlink following; safe content types (§7); `HEAD` sends headers only |
| `GET /api/sessions/{id}/diff` | `workspace.diff` as text | 404 before the host has written it; bounded read |
| `GET /api/sessions/{id}/artifacts` | List deliverables (`outputs/` + pinned) | lazily snapshots `outputs/` once the session is no longer running; returns current entries while running |
| `POST /api/sessions/{id}/artifacts` | Pin one file `{path, title?}` into the artifact store | copies from the work copy/seed; immutable snapshot; 201 created, 200 already present |
| `GET /api/sessions/{id}/artifacts/{aid}` | Download an artifact | `Content-Disposition: attachment`; audited (`artifact_download`) |
| `GET /api/sessions/{id}/artifacts/{aid}/preview` | Safe preview | same policy as workspace preview; 415 unsupported, 413 too large |
| `GET /api/host` | Capability report for the browser | authenticated; never in public `/api/health`; P0 returns `{"files": <bool>, "host_bridge": null}`; `files` is true for the socket launcher and for K8s with `LIMES_LAUNCHER_STATE_PVC`, false otherwise; the loopback bridge URL/token arrive only with P2 |

No existing response shape changes. Uploads are deliberately **two-step** so path/size
validation and quota checks happen before bytes move, and each file can stream with its own
progress; no multipart parser and no archive extractor are needed for the base protocol. The
upload `PUT` is the one request body that bypasses the 64 KiB JSON reader: it streams raw bytes
into the staging store. Every new `/api/*` route keeps the existing bearer authentication and
auth-before-404/405 semantics (`POST /api/uploads` allows `POST` only; wrong methods get
405/`Allow`).

### 6. Capability grants: a file session is a shell session

The guest can only touch files through `work.execute` (`bash -lc`). Therefore, in v1, a
session with sources must be created with `allow_shell: true`. The console's New form has a
visible **"Run commands"** toggle (off by default, with the existing explanation that shell
is a deliberate privilege escalation and the workspace is a throwaway copy). Attaching files
never selects or locks the toggle: the person must tick **Run commands** themselves, Create is
blocked with a short hint naming the toggle until they do, and removing the last file resets
it to off (P0.1). A tool-first session (`allow_shell: false`) cannot read the workspace
through the five imports — it can still call MCP tools — so attaching sources to it is
refused with that explanation rather than silently doing nothing; the API returns 400 naming
`allow_shell` (the UI's "Run commands" toggle). Shell access to attached files is therefore a
person's explicit consent, never an automatic consequence of attaching a file.

This also fixes an existing honesty gap in the recorded capability document: a
shell-granted session can write its workspace while the grant said `fsWrite: false`. The
launcher now sets `fsRead: true` and `fsWrite = allow_shell` when it builds
`LIMES_TOOL_GRANTS`; the default tool-first session still records `fsWrite: false`, so the
existing golden launcher cases are unchanged (see the
[ADR 0017](0017-tool-artifacts-and-toolhost.md) update block). Write access is safe by
construction because it targets the ephemeral copy, not the seed or a host folder.

### 7. Preview, download and security

- **Previews never execute untrusted content on the console origin.** Previewable inline:
  UTF-8 text/code/markdown/JSON/YAML/CSV (served as `text/plain; charset=utf-8`, escaped by
  the UI), and raster images (`image/png`, `image/jpeg`, `image/gif`, `image/webp`). HTML
  and SVG are shown as source text; PDFs and everything else are download-only in v1.
  Downloads always carry `Content-Disposition: attachment`, `X-Content-Type-Options:
  nosniff`, and no token in URLs; the UI fetches with the bearer header and turns the blob
  into a download. This is stricter than the target products and matches the console's
  same-origin token model.
- **Paths**: relative to the workspace/source root; reject empty paths, leading/trailing `/`,
  `//`, `.`/`..` segments, `\`, `:`, NUL/control characters, over-long names and over-deep
  trees (each segment ≤ 255 bytes, whole path ≤ 1024 bytes, depth ≤ 16); resolve and confirm
  the real path stays under the root; never follow symlinks when listing, previewing or
  downloading (symlinks inside a seed are copied as links by the host and are never resolved
  by the console). The workspace tree skips `.git`, `target`, `node_modules`, `_build`,
  `.mooncakes`, `__pycache__` and `.jj`, reporting them in `skipped`, and reports
  `truncated` when the entry or depth bound is hit.
- **Limits** (config env, enforced before and while streaming; parsed by the launcher's
  `FileLimits`): per-file upload `LIMES_MAX_UPLOAD_BYTES` (32 MiB), per-session source bytes
  `LIMES_MAX_SESSION_SOURCE_BYTES` (128 MiB), source count `LIMES_MAX_SOURCES` (200), artifact
  bytes `LIMES_MAX_ARTIFACT_BYTES` (32 MiB), artifact count `LIMES_MAX_ARTIFACTS` (200),
  upload TTL `LIMES_UPLOAD_TTL_SECONDS` (3600 s), preview `LIMES_MAX_PREVIEW_BYTES` (2 MiB),
  tree entries `LIMES_MAX_TREE_ENTRIES` (2000) and tree depth `LIMES_MAX_TREE_DEPTH` (8).
  Values must be positive integers; a bad value is a startup error naming the variable.
  Workspace downloads are capped at `max(256 MiB, LIMES_MAX_UPLOAD_BYTES)`; source and
  artifact downloads at 512 MiB; the diff read at 16 MiB;
  over the cap is a clear error, not a truncated file. Uploads stream in chunks; a
  failed/aborted upload leaves either a pending staging directory (removed by TTL or
  `DELETE`) or no staging, never a complete blob. These are operator knobs under `LIMES_*`,
  documented next to the existing quotas in [operations](../operations.md) and
  [local-first](../local-first.md).
- **Snapshot/export hygiene**: a folder snapshot (P2) defaults to skipping VCS/build output
  (`.git` only when the folder is not a repo snapshot? — the grant UI lists what is
  skipped) and always skips known secret patterns (`.env*`, `id_rsa*`, `*.pem`, credential
  files) unless the person explicitly includes them; it shows a summary of what will be
  uploaded before bytes move. For Git, credentials are never part of `sources.json` or the
  agent environment.
- **Untrusted content**: uploaded files and repo content are untrusted input to the model
  (prompt injection, malicious scripts). The workspace is a throwaway copy and the agent
  holds no provider key; running uploaded code is the same risk class as any model-run
  command. The upload UI records provenance and never auto-runs anything.
- **Console audit**: `console-audit.jsonl` records `attach` (session created with sources),
  `artifact_pin` (a file pinned) and `artifact_download` (artifact downloaded) with the
  session id and success, like stop/delete; never file bytes or tokens. Source downloads are
  not audited in P0 (`GET …/sources/{sid}/content` is a read of already-attached bytes);
  previews and workspace reads are not audited.
- **Single-operator**: no per-user ACL. K8s multi-tenancy stays at namespace/PVC level;
  the console's shared token already means one trust domain, so uploaded sources and
  artifact snapshots are readable by anyone holding the token.

### 8. Kubernetes and storage parity

- **File sources on K8s require the shared session-storage claim.** With
  `LIMES_LAUNCHER_STATE_PVC` set (the single-node component and the k3s overlays), the console
  mounts that claim at `/state/workspaces` (subPath `workspaces`) and `/state/ephemeral`
  (subPath `ephemeral`), alongside its existing `/state/sessions` mount, so the seed and the
  work copy/diff are on the same volume the session Pod sees. The host file facts
  (`files/<session>/sources.json`, `artifacts.json`, snapshots) stay on the console's **own**
  `/state` PVC (`limes-console-state`), not on the shared claim; the session Pod has no
  `files/` directory. The session Pod's `workspace` volume becomes a `persistentVolumeClaim`
  for the shared claim and the agent's `/work` mount gets `subPath: workspaces/<session>`
  (still `readOnly: true`); without the claim the Pod keeps today's `emptyDir` and plain
  `/work`. Everything else (the host copy to `/state/ephemeral/<session>/work`) is unchanged.
  This is a manifest + overlay patch change
  (`k8s/components/session-storage-single-node/console-patch.yaml` and the matching
  `deploy/console-k3s-*` patches); no golden case carries `state_pvc`, so the shapes are
  covered by package tests rather than a recorded golden.
- **Without the shared claim**, K8s sessions keep today's emptyDir workspace/state, the
  console reports file sources as unavailable (`GET /api/host` → `files: false`), and uploads
  or a create with `sources` are refused with 400 and a clear message. Git-only flows could later
  fetch inside the Pod, but that needs a token path inside the session boundary and is not
  proposed here.
- Multi-node clusters need an RWX storage class for this claim; the existing single-node
  overlays use hostPath and are documented as single-node (unchanged).
- Compose/`run.sh` direct shapes are not the console product path; they already pass a
  host directory as the workdir and are unaffected.

### 9. Host bridge for local folders (P2, local-only)

**P0 exposes no host bridge:** `GET /api/host` returns `{"files": <bool>, "host_bridge": null}`
and the UI has no "Open a folder"/"Save to folder" controls. The design below is P2.

Native folder pick / save-to-folder cannot come from the console container or from a
browser API across browsers. The host entry already runs on the host, so it owns a small
loopback bridge:

- **Where**: Linux `limes-console` gains a bridge subcommand (or `start` launches it);
  Windows `tools/limes-launcher` starts the equivalent. Each host entry generates a random
  loopback token, passes `LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` to the console
  container, and exposes them only through the authenticated `GET /api/host`. K8s and
  remote consoles have no bridge; the UI hides "Open a folder" there.
- **Protocol**: browser ↔ bridge directly over `127.0.0.1:<port>` (CORS restricted to the
  console origin, bearer token, no cookies). The bridge never accepts an arbitrary path
  from the console: the person picks a folder in a native dialog and receives an opaque
  grant id; snapshot reads and export writes are scoped to that grant.
- **Flow**: pick folder → bridge walks it (with skip/secret rules and a summary) → the
  browser uploads the files to the console's normal staging API under relative names →
  session created with `sources` (mode `files`) → work happens in the ephemeral copy →
  the person reviews the diff/artifacts → "Save to folder…" asks the bridge to write the
  chosen outputs/changed files into a chosen folder (overwrite only after explicit
  confirmation; a changed-since-snapshot check warns before overwriting). Default is
  snapshot + explicit export; no live sync.
- **Lifecycle**: `start`/`up` starts the bridge; `--detach`/`down` leave/stop it (pid file in
  the state root); a dead bridge simply removes the capability until restart.
- **Why browser-orchestrated**: the console server stays read-only and needs no HTTP client
  or process spawn; the bridge never needs the console token; large files move once through
  the existing upload API.

### 10. Git as a first-class source (P1)

**P0 accepts only `kind: "upload"`;** a `git` source (and `repos`/projects) is P1 and is
refused with a 400 naming P1. The resolved answer keeps Git on the console side: `git` ships
in the console image and the clone runs in the launcher, with the token from a console-side
secret on the host, never in argv, logs, `sources.json` or the agent environment; local Git
does not go through the P2 host bridge.

- **Source**: `POST /api/sessions` with `{"kind":"git","url":…,"ref":…}`; the launcher
  clones into the seed root (shallow by default, full clone for refs that need it) using
  `git` in the console image (or the host bridge's git in local mode — decide at P1).
  Tokens come from a console-side secret (`LIMES_GIT_TOKEN`/a config-dir file), stay out
  of argv/logs/`sources.json`, and never enter the agent env.
- **Work**: unchanged copy-on-write; `.git` is copied so the model can inspect history and
  commit in the copy; `workspace.diff` still excludes `.git`.
- **Export**: the diff is the reviewable unit. P1 exports a patch/artifact bundle; push/
  branch/PR is a person action that applies the diff to a branch (or pushes the session
  branch) through the launcher's git path. Credentials remain host-side. PR creation via a
  provider API/`gh` is a later increment.
- **Projects**: P1 groups a repo (and optionally a folder grant) with instructions and
  shared sources; each session gets its own seed/worktree. No live shared checkout between
  sessions.

### 11. Lifecycle, retention and failure

- Staging uploads: TTL (default 1 h, `LIMES_UPLOAD_TTL_SECONDS`), removed by the upload TTL
  sweep (`prune_uploads`, opportunistic on the next upload); P0 does not extend retention for
  them. Consumed staging is deleted
  after a successful launch; failed launches keep it for retry until TTL.
- Seeds and the host-owned file facts (`files/<session>/sources.json`, `artifacts.json`,
  snapshots): persist with the session (not pruned by today's retention).
- `ephemeral/`: unchanged — pruned by retention; holds the working copy and diff.
- Artifacts: `outputs/` is snapshotted lazily into host-owned
  `<home>/files/<session>/artifacts/` when the artifacts list is read for a session that is no
  longer running, and a pinned file is snapshotted when pinned. Snapshots outlive the working copy; an output removed from
  `outputs/` keeps its existing artifact. A running session's `outputs/` is not snapshotted
  (the list returns current artifacts). Listing/pinning before `DELETE` is how a deliverable
  is kept before retention prunes `ephemeral/`; automatic snapshotting on delete or before
  retention is future work.
- `DELETE /api/sessions/{id}` keeps today's meaning: remove containers, keep files (seed,
  `files/<session>/sources.json`, `files/<session>/artifacts.json`, snapshots; `ephemeral/` is
  pruned by retention). Disk
  usage is the operator's responsibility; a future retention extension may prune
  sources/artifacts with explicit reporting — P0 does not.
- Failures: upload interrupted → no completed blob; materialization failure → no container
  starts and a clear error; launch failure → seed rolled back and staging kept; K8s without
  shared claim → explicit refusal; missing `workspace.diff` → 404 and the UI's empty state,
  not an error; a file beyond a preview limit → 413/download only; unsupported type → 415
  with download guidance.

### 12. What changes where (implementation map, P0)

| Area | Change |
|---|---|
| `console/server/routes.mbt`, `dispatch.mbt` | route kinds for uploads, sources, workspace, diff, artifacts, host; `PUT` method; streaming upload path bypassing the 64 KiB JSON reader |
| `console/server/handlers.mbt`, new `console/server/files.mbt` | handlers; create-with-sources (early session-id resolution, materialize before `launcher.start`, rollback/cleanup); preview content policy; auth on every route; audit records; `/api/host` |
| `console/launcher/files.mbt` (new in the existing package) | `FileLimits` (env), path normalizer, upload staging lifecycle, seed materialization and rollback, bounded tree/read/stat, diff read, artifact snapshot/list/pin/preview/download; host file facts under `<home>/files/<session>/` (host-owned, never in the agent-writable `sessions/<id>/`); writes only under the state root |
| `console/launcher/socket.mbt`, `k8s.mbt` | unchanged seam: `launcher.start` receives the resolved `session: Some(id)` and seeds `ephemeral/<session>/work` from the workspace as before |
| `console/launcher/k8s_manifest.mbt` + `k8s/components/session-storage-single-node/*` + `deploy/console-k3s-*` | workspace seed from the shared claim (`persistentVolumeClaim`, `/work` `subPath: workspaces/<session>`, read-only); console mounts `/state/workspaces` and `/state/ephemeral`; `files/<session>/` stays on the console's own `/state` PVC, not the shared claim; tests/deploy parity |
| `console/core/config.mbt` | **unchanged**: file limits are parsed by `FileLimits` in `console/launcher/files.mbt`; `LIMES_LAUNCHER_STATE_PVC` is already the launcher's setting; `LIMES_HOST_BRIDGE_*` is P2 |
| `console/launcher/` grants (`argv.mbt` / session spec) | `fsWrite = allow_shell` with `fsRead = true`; the tool-first golden case keeps `fsWrite: false`, so the 43-case golden harness is unchanged; capability doc alignment ([ADR 0017](0017-tool-artifacts-and-toolhost.md) update) |
| `console/core/audit.mbt` | action constants `attach`, `artifact_pin`, `artifact_download` |
| `ui/src/main.mbt`, `ui/src/files.mbt` | New form: attach files (multi-select), **explicit** "Run commands" consent (attaching never ticks or locks it; Create is blocked with a hint until ticked; removing the last file resets it); session view: Sources / Workspace / Outputs / Diff; upload progress; safe preview; download; Keep/pin; `/api/host` gating |
| `console/tests`, `tests/console_container_tests.sh`, package tests | upload/source/artifact routes, path traversal, limits, previews; host-owned `files/<session>/` layout (not in the agent-writable session record) and explicit shell consent (P0.1); the 43 golden cases are unchanged; container smoke files phase: upload a file, start a shell session with a mock model that reads/writes it, outputs/artifacts/pin/preview, traversal refusal, tool-first with sources refused; K8s manifest shapes with/without `state_pvc` |
| docs | ADR 0031 (this), update ADR 0017 (grants), 0029/0030 cross-refs, local-first/operations/architecture/limitations/roadmap/verification; README/AGENTS/console README; `k8s/README.md` (Owner D) |

P0 deliberately does **not** touch the guest, WIT, gateway, toolhost, provider leasing,
session reader, launch-record schemas, or the `/mcp` surface; it adds no new write allow-list
exception and no sixth console package. `console/core/config.mbt` is unchanged: the file limits
are read from the console process environment by `FileLimits` in `console/launcher/files.mbt`.

## Alternatives considered

- **Make host bind mounts the primary UX** (bind the person's folder into the console and
  session containers). Rejected: breaks the workspace-under-state-root invariant, is
  unavailable on K8s, needs daemon path mapping per runtime/OS, cannot express per-folder
  grants/revocation, and offers no review/apply story. It is technically easy and
  product-wrong.
- **Browser File System Access API for folder editing.** Rejected as the base: directory
  pickers are Chromium-only; permission prompts and background limits make it unreliable.
  It could be a progressive enhancement for "Save as" only.
- **Live bidirectional sync** (host folder ↔ workspace). Deferred: conflicts, deletion
  protection, and credentials make it a separate product. Copy-on-write + diff + explicit
  export reuses what the host already does and is the default in comparable products.
- **A new typed `files`/`fs` import or a first-party file tool in the guest.** Rejected:
  the five imports are final (ADR 0029); files are already reachable through shell on the
  throwaway copy. If tool-first file sessions become a requirement, the right place is a
  constrained **workspace-files MCP capability** (operator-installed toolhost, with
  `fsRead`/`fsWrite` enforced), not a new import and not a harness-specific loophole.
- **A new sixth console package (`console/files`).** Rejected for now: the write allow-list
  and the seventeen-interface list would change for one feature; `console/launcher` already
  owns workspace/state writes and is the only spawn point. If the file store grows beyond
  launch/workspace concerns, split it later with a deliberate gate update.
- **In-Pod init container fetching a bundle from the console.** Deferred: it makes Pod
  startup depend on the console network/token and duplicates the transfer path; shared
  session storage is the simpler K8s story where file sources matter.
- **S3/object storage as the primary artifact store.** Later (P3); the session directory
  keeps artifacts small and works in both shapes.

## Consequences and limits

- **Only shell-granted sessions can use sources/artifacts.** Tool-first sessions remain
  tool-only; the UI refuses sources for them with an explanation. This is the honest
  consequence of the five-import design.
- **K8s file sources require shared session storage**; the default manifest (emptyDir) has
  the capability off. The single-node overlays already provide hostPath claims; multi-node
  needs RWX.
- **The console remains single-operator**: files are readable by anyone holding the token;
  there are no per-file ACLs or share links.
- **Storage grows with sessions**: seeds (`workspaces/<session>/sources/`) and the host file
  facts (`files/<session>/sources.json`, `artifacts.json`, artifact snapshots) are in the
  state root and are not pruned by today's retention; only `ephemeral/` copies are, and upload
  staging is removed by the upload TTL sweep. Operators get limits and a documented layout;
  automated pruning of sources/artifacts is future work.
- **Git (P1) adds a binary and a credential surface** (git in the console image, a token
  source, clone/push bounds); it is kept out of P0 so the files path can land without it.
- **The host bridge (P2) is local-only and two implementations** (Linux MoonBit entry,
  Windows Node launcher); remote browsers and K8s do not get native folder access. P0's
  `GET /api/host` reports `host_bridge: null`.
- **No live folder editing**: users of local folders must snapshot in and export back;
  this is intentional and matches the diff-first model.
- **Preview support is deliberately narrow** (text, raster images; everything else is a
  download). Rich document preview is a later UI increment, not an API blocker.
- **The session is still one task.** Sources are attached at creation; adding files to a
  running session (or removing a source reference) is not in P0. If needed, P1 adds
  mid-session human files on the human side (`/human/files`; the human is the source
  authority) and a materialize step, not a model-writable source directory; the workspace copy
  stays untouched.

## Resolved questions

All eight questions were answered on **2026-12-21** by accepting ADR 0031 and every
recommended answer:

1. **Shell grant — accepted.** File sessions require `allow_shell: true` (the visible,
   explained "Run commands" toggle, ticked explicitly by the person; P0.1 removed the
   auto-check/lock). No non-shell file path in P0; a future tool-first file session would use
   an operator-installed workspace-files MCP capability (`fsRead`/`fsWrite` enforced), not a
   sixth import.
2. **P0 order — files/artifacts first.** Git and projects are P1; the host bridge is P2;
   connectors are P3.
3. **Source mutability — sources fixed at creation.** Mid-session add/remove is not in P0.
4. **Artifacts — `outputs/` convention plus explicit pin** (Keep/pin in the UI and
   `POST /api/sessions/{id}/artifacts`). `outputs/` is a display-only convention; no separate
   artifact-recording tool in P0 (an optional model-declared `record_artifact` is P1).
5. **Host bridge — accepted as local-only loopback**, started by the host entry (Linux
   MoonBit `limes-console`, Windows Node `tools/limes-launcher`) for native folder pick/save;
   K8s and remote consoles hide the capability. P2; P0 reports `host_bridge: null`.
6. **K8s storage — accepted.** File sources need the shared session-storage claim
   (`LIMES_LAUNCHER_STATE_PVC`) and the console's `/state/workspaces` + `/state/ephemeral`
   mounts; the host file facts (`files/<session>/`) stay on the console's own `/state` PVC and
   are not shared with the Pod. Without the claim the capability is off (`GET /api/host` →
   `files: false`), uploads and a create with `sources` are refused with 400 (the read-only
   `none` launcher keeps its 501 for create), and the default emptyDir manifest keeps it off.
7. **Git (P1) — console-side clone.** `git` in the console image, cloned by the console
   launcher, with the token from a console-side secret on the host; the token never appears
   in argv, logs, `sources.json` or the agent environment. Local Git goes through the console,
   not the P2 host bridge.
8. **This ADR — accepted** as ADR 0031 on 2026-12-21, with P0 implemented in this change.

## Update (2026-12-21): P0.1 — host-owned file facts and explicit shell consent

Two Freehand-review fixes landed right after P0 (task-18):

1. **Host file facts are host-only.** `sources.json`, `artifacts.json` and
   `artifacts/<artifact-id>/<relpath>` moved from `<home>/sessions/<session>/` to
   `<home>/files/<session>/`. The agent can write its session record
   (`/state/sessions/<session>`) and the ephemeral copy, so facts the console treats as its
   record cannot live there. Under the local launcher the agent's `/state` bind is read-only,
   so it can read `files/<session>/` but not modify it; on Kubernetes `files/<session>/`
   stays on the console's own `/state` PVC and is not on the shared session-storage claim the
   Pod mounts, so the Pod does not see it at all. `sessions/<session>/` keeps the session
   record (`meta.json`, memory/transcript, launch-related files, logs/exec) and remains
   model-writable as before. The console resolves the session first (its `sessions/<id>`
   directory or a launch record) before serving file routes; `files/` is not a standalone
   store, and snapshotting `outputs/` also requires the `sessions/<id>` directory.
2. **Shell consent is explicit.** The New form no longer auto-checks or locks **Run
   commands** when files are attached: the person must tick it, Create is blocked with a hint
   until they do, and removing the last file resets it to off. The API still refuses
   `sources` with `allow_shell: false` (400 naming the grant). `fsRead: true` and
   `fsWrite = allow_shell` are unchanged; the tool-first golden case still has `fsWrite:
   false`.

`workspaces/`, `ephemeral/` and `uploads/` are unchanged, as are the routes, wire shapes and
audit actions. The durable rules this review produced are the **Freehand check** below.

## Freehand check

Durable rules for any future file-I/O proposal in Limes (a proposal that cannot pass this
check is not ready):

- **Files are environment facts, never task policy.** A source, a workspace, an artifact, a
  preview or a limit is something the environment supplies or enforces. The host and console
  never read file bytes as instructions to the model and never decide what the model should
  read, write, keep or summarise.
- **Sources are available, not injected, and no "used" claim.** Attaching a source makes it
  reachable in the workspace; the prompt is not amended with its content. The console records
  what was attached and its provenance, never a claim that the model read it.
- **Host records facts, and host facts must be host-owned.** Anything the console treats as
  its record (sources, artifacts, pins, audit actions, the ledger) lives outside every
  agent-writable directory. `sessions/<id>/` stays the model-writable session record;
  `files/<id>/` is the console's record. The console never treats a model-writable file as
  authoritative.
- **Limits are resource bounds, not policy.** Byte, count and time limits reject with a clear
  error; they never silently truncate, summarise, replace or rewrite content. Previews are a
  display bound and say "download" beyond it; the stored and served bytes are unchanged.
- **Capability should be harness-neutral where possible.** The five imports have no file API.
  Shell (`work.execute`) is P0's only file path, so a file session is a shell session; a
  future tool-first path must be a real workspace-files capability with enforced
  `fsRead`/`fsWrite` (for example an operator-installed MCP workspace-files tool, or
  `record_artifact`), not a typed sixth import and not a per-harness loophole. Every harness
  gets the same capability or none.
- **The human is the source authority.** The person decides what enters as a source; the
  model cannot add or remove sources. Mid-session human files belong on the human side
  (`/human/files`, P1), not in a model-writable path; the source list is the provenance.
- **Model-declared artifacts are optional.** `outputs/` is a display-only convention a person
  can rely on; an explicit `record_artifact` call is a P1 convenience, never required and
  never a host policy. Files remain downloadable without it; the console does not auto-curate.
- **No approval, planner, compactor or scheduler.** No per-file or per-command approval, no
  planner choosing which files to read or keep, no compactor rewriting source or workspace
  content, no scheduler. The model decides what to read and write; the person decides what to
  keep; the environment sets the bounds.
- **The original is untouched; work in a copy; review the diff.** Seeds and sources are
  read-only; edits target the ephemeral copy; `workspace.diff` and explicit artifacts are the
  units of review; applying changes back to a host folder or pushing a branch is a person
  action (P2/P1).
- **The credential boundary is unchanged.** File bytes never enter the gateway and
  sources/artifacts carry no provider key; a Git token (P1) stays in the console/host secret
  path and never appears in argv, logs, `sources.json` or the agent environment. File I/O
  grants no new network or secret reach.

## Update (2026-12-21): Phase 1 — file-facts metadata moves into `console.db`

The storage of the host-owned file facts changed after ADR 0032 (Phase 1 of the SQLite WAL
control-plane store) without changing the product model, routes, wire shapes or the Freehand
check above:

- `sources` and `artifacts` **metadata** now live in `<home>/console.db` (`file_sessions`,
  `sources`, `artifacts` tables), not in `files/<session>/sources.json` / `artifacts.json`.
  New sessions write no such JSON files; existing `files/<session>/{sources,artifacts}.json`
  are imported once into the DB on first open and renamed `.imported`.
- **Artifact snapshot bytes** still live in `files/<session>/artifacts/<artifact-id>/<relpath>`,
  and the seed still lives in `workspaces/<session>/sources/`; `files/` keeps only snapshot
  blobs (and `.imported` markers) in Phase 1.
- The DB is host-owned like the facts were: `0600` under `<home>`, outside the agent's write
  reach (local `/state` read-only; K8s the console's own `/state` PVC, not the shared claim);
  session Pods never see it. Session records under `sessions/<id>/` remain files and
  model-writable as before.
- This is the deliberate **sixth console package** (`console/db`, eighteen tracked interfaces):
  the P0 "no sixth package" choice applied to the file-store module, which stays in
  `console/launcher/files.mbt`; SQLite FFI, schema, migration and legacy import live in
  `console/db`. `console/server` remains read-only.
- WAL/pragmas, backups, K8s single-node, Windows/Kiri volume and Phase 2/3 limits are in
  [ADR 0032](0032-sqlite-wal-control-plane-store.md). The Freehand check and the P0.1
  host-owned principle stand unchanged.
