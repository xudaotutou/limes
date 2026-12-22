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
   (and, P1b, `{ "kind": "git", "url": "…", "ref": "…" }`). P0 accepts only `kind: "upload"`;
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

**P0 accepts only `kind: "upload"`;** a `git` source (and `repos`/projects) is P1b and is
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
- **Git (P1b) adds a binary and a credential surface** (git in the console image, a token
  source, clone/push bounds); it is kept out of P0 so the files path can land without it. P1a
  (below) landed the human-file and model-declared-artifact increments first.
- **The host bridge (P2) is local-only and two implementations** (Linux MoonBit entry,
  Windows Node launcher); remote browsers and K8s do not get native folder access. P0's
  `GET /api/host` reports `host_bridge: null`.
- **No live folder editing**: users of local folders must snapshot in and export back;
  this is intentional and matches the diff-first model.
- **Preview support is deliberately narrow** (text, raster images; everything else is a
  download). Rich document preview is a later UI increment, not an API blocker.
- **Sources are still fixed at creation.** Adding files to a running session (or removing a
  source reference) is not in P0 and does **not** change the source list in P1a: the P1a
  increment adds mid-session **human files** on the human side (`/human/files`; the human is
  the source authority) with no seed copy, no `sources` row and no materialize step, not a
  model-writable source directory; the workspace copy stays untouched. Removing a source
  reference is not planned for P1a.

## Resolved questions

All eight questions were answered on **2026-12-21** by accepting ADR 0031 and every
recommended answer:

1. **Shell grant — accepted.** File sessions require `allow_shell: true` (the visible,
   explained "Run commands" toggle, ticked explicitly by the person; P0.1 removed the
   auto-check/lock). No non-shell file path in P0; a future tool-first file session would use
   an operator-installed workspace-files MCP capability (`fsRead`/`fsWrite` enforced), not a
   sixth import.
2. **P0 order — files/artifacts first.** Git and projects are P1/P1b; the host bridge is P2;
   connectors are P3.
3. **Source mutability — sources fixed at creation.** Mid-session add/remove is not in P0.
   P1a's mid-session human files are on the human channel (`/human/files`), not sources, and
   add no seed copy or `sources` row.
4. **Artifacts — `outputs/` convention plus explicit pin** (Keep/pin in the UI and
   `POST /api/sessions/{id}/artifacts`). `outputs/` is a display-only convention; no separate
   artifact-recording tool in P0. P1a realizes the optional model-declared `record_artifact`
   as a model-written `outputs/artifacts.json` manifest, not an MCP tool (see the P1a update
   block).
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
  `fsRead`/`fsWrite` (for example an operator-installed MCP workspace-files tool; P1a's
  `record_artifact` is a model-written manifest, not a capability), not a typed sixth import
  and not a per-harness loophole. Every harness gets the same capability or none.
- **The human is the source authority.** The person decides what enters as a source; the
  model cannot add or remove sources. P1a's mid-session human files belong on the human side
  (`/human/files`, `<home>/human/<session>/files/`), not in a model-writable path and not in
  the source list; attaching one sends **no** automatic message, and the person tells the
  model the path. The source list stays the provenance for sources; `human_files` rows and the
  human channel are the record for human files.
- **Model-declared artifacts are optional.** `outputs/` is a display-only convention a person
  can rely on; P1a's model-written `outputs/artifacts.json` manifest (`record_artifact`
  realized as a manifest, not an MCP tool or a call) is a convenience, never required and
  never a host policy. The manifest is model-authored; the snapshot rows/bytes remain
  host-owned residual facts, and a malformed or missing manifest is simply ignored. Files
  remain downloadable without it; the console does not auto-curate.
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


## Update (2026-12-21): P1a — mid-session human files and model-declared artifacts

The first P1 increment landed on 2026-12-21, alongside `console.db` schema v2 (ADR 0032
update block). It adds two things without changing the five imports, the gateway, the toolhost
or the sources rules: **human files on `/human/files`** and **model-declared artifacts via an
optional `outputs/artifacts.json` manifest**. Git sources, Projects, and push/branch/PR export
remain **P1b**; the Git image/token decisions are P1b, not part of P1a. P2 (host bridge) and P3
(connectors) are unchanged.

### Human files (the person, mid-session)

- **What it is.** A person can add files to a **running** session on the human channel. They
  are **not sources**: no seed copy, no `sources`/`file_sessions` rows, no restart, and no
  model-writable path. The agent reads them read-only at `/human/files/<relpath>` inside the
  existing `/human` mount; the human remains the source authority and the model decides
  whether to read them.
- **Flow.** Two-step staging upload (`POST /api/uploads` → `PUT /api/uploads/{id}/content`),
  then `POST /api/sessions/{id}/human-files` with `{"upload_id":"…"}`. `GET
  /api/sessions/{id}/human-files` lists `{id, name, path, bytes, sha256, created_at}` in
  insertion order, where `path` is the agent-visible `/human/files/<name>`. Success is `201
  {"file":{…}}`. Attaching does **not** write to the inbox and does not auto-send a message:
  the UI shows the agent path, and the person tells the model where to look. The UI's
  message-composer **Attach file** control is enabled only when the session can receive human
  input and is running; it uploads each selected file, posts the attach, refreshes the list and
  keeps failed entries/errors visible.
- **Storage, permissions, persistence, and limits.** Bytes live at
  `<home>/human/<session>/files/<relpath>` (host-owned, nested relative names allowed) on the
  human channel, which the local/socket/K8s launcher already mounts read-only at `/human` in
  the session. Human-channel directories are created `0755` and files `0644` (a pre-existing
  human directory's mode is preserved), so the agent can read `/human/files/…` even when the
  root bootstrap runs it as a different uid — the sibling `inbox.jsonl` is `0644` for the same
  reason. Unlike the console's private state (`console.db` `0600`, upload staging in `0700`
  dirs), human files are **not secret**: anyone who can read `<home>/human/` (or the K8s human
  claim) can read them, and they are person input, untrusted content to the model. The channel
  is still mounted **read-only** in the agent, the launcher is the only writer, and there is no
  overwrite. A human file persists with the human channel; `down` and `DELETE` keep it;
  retention still prunes only `ephemeral/`. There is no delete in P1a; same name → `409`. Human files **share the source limits** (no new env vars): per
  file ≤ `LIMES_MAX_UPLOAD_BYTES`, per-session count ≤ `LIMES_MAX_SOURCES` (200), per-session
  total bytes ≤ `LIMES_MAX_SESSION_SOURCE_BYTES` (128 MiB). An unknown/expired/pending/bad
  upload reuses the source-upload validation statuses (400); not running → 409 with the
  launcher's `human files need a running session: …`; conflict → 409; too large → 413; bad
  path/name → 400.
- **Kubernetes and audit.** Human files live on the human claim (`limes-human-channels`), not
  the console state PVC: the console mounts it at `/state/human` and the Pod mounts its
  `<session>` subPath read-only at `/human`; `POST /human-files` needs the same reachable
  human-channel check as `POST /messages` (501 when the launch record's `human_claim` is
  missing/mismatched; local/socket have no such check). `console.db` schema v2 adds
  `human_files` rows; the seventh console audit action, `human_file`, records attach success
  and failed attempts in `console_audit` (no file bytes or tokens). `GET /api/host` is
  unchanged; `files` still means the file capability is on.
- **Shell sessions only in practice.** `/human/files/<name>` is a path, and the five imports
  have no file read: the agent can read it only through `work.execute` (`bash -lc`), so a
  tool-first session has no way to read human files. The UI hint says "(shell sessions)".

### Model-declared artifacts (`outputs/artifacts.json`)

- **Manifest, not a tool.** `record_artifact` is realized as a model-written manifest at
  `outputs/artifacts.json` in the workspace copy, not as an MCP tool and not as a new binary:
  the toolhost has no workspace mount, so a tool call could not read the files it declares.
  A call form remains future if a workspace tool/capability lands. The manifest is optional:
  `outputs/` convention and **Keep as output** (pin) still work without it.
- **Format.** Top-level JSON object:
  `{"version":1,"artifacts":[{"path":"outputs/report.md","title":"Final report"},{"path":"analysis/data.csv"}]}`.
  `version`, when present, must be integer `1` (otherwise the manifest is ignored); `artifacts`
  must be an array (else ignored); each entry is an object with a string `path` and optional
  string `title` (trimmed; empty/default → basename; longer than 200 UTF-8 bytes → that entry
  is skipped). Invalid or malformed entries are skipped tolerantly — they never fail a
  snapshot; a missing, non-regular, symlinked or outside-workdir path is skipped; duplicate
  declared paths keep the first; `outputs/artifacts.json` itself is never an artifact and is
  not collected as an output. The manifest is capped at 256 KiB (larger → declarations
  ignored, no error) and declared entries at `LIMES_MAX_ARTIFACTS` (the final artifact count
  limit still applies). Paths are workspace-relative, normalized, no traversal/symlink, and
  may be under `outputs/` or elsewhere in the workspace copy.
- **Snapshot semantics (`from: "declared"`).** The snapshot (still only when the session is
  not running) takes declared paths: a declared path under `outputs/` replaces the convention
  `from: "outputs"` entry for that path (the declared title wins; no duplicate), and a declared
  path elsewhere is an additional artifact with `from: "declared"`. Declared titles/defaults
  are used. Same-sha reuse keeps the artifact id and updates `from`/`title` if they changed;
  a changed sha gets a new id and removes the old snapshot. Artifacts for paths no longer
  output/declared are kept as history (like removed outputs), and pinned artifacts are always
  kept. Snapshot bytes still live at
  `<home>/files/<session>/artifacts/<artifact-id>/<workspace-relative path>`; rows are saved
  transactionally in `console.db` with `from` in `outputs|pinned|declared`. A declared file
  over `LIMES_MAX_ARTIFACT_BYTES` fails with
  `too_large: artifact "<path>" is N bytes; the artifact limit is M bytes` (the existing
  outputs message is kept for convention outputs); the count limit keeps its conflict message.
  History entries are inserted with `created_at` and ordered by `created_at, id` as before.
- **UI.** The Outputs tab/card shows the declared title and the label **declared by the
  agent** for `from: "declared"`; the Outputs tab notes the optional model manifest
  `outputs/artifacts.json` (including when the list is empty), and the Files view's empty
  state mentions it.

### Freehand check still holds

- **Human authority.** The person decides what to attach and what to keep; the model cannot
  add sources, cannot write the human channel, and cannot pin or declare away host facts.
  Attaching a human file does not amend the prompt and sends no message; the model decides
  whether to read `/human/files/…`.
- **Host records facts, host facts are host-owned.** `human_files` rows, artifact rows and
  snapshot bytes are console-owned (`console.db`, human channel, `files/<session>/artifacts/`),
  outside the agent-writable `sessions/<id>/`. Human-file bytes are `0644` under `0755` human
  directories so a different-uid agent can read them, but the agent's `/human` mount is
  read-only: ownership is enforced by the mount and the console's single writer, not by file
  secrecy. The manifest is **model-authored** input: the
  console treats it as data, never as instructions, skips what is malformed or unsafe, and
  records the snapshot; the snapshot row/bytes remain host-owned residual facts. The console
  never treats the manifest as authoritative over what exists and never claims the person
  kept a file merely because the model declared it (the person still decides what to keep;
  declared rows are history until downloaded/pinned).
- **Limits are bounds, not policy.** Byte/count/manifest-size limits reject with clear errors
  or ignore declarations; they never silently rewrite content. Previews are unchanged.
- **No approval/planner/compactor/scheduler.** The host does not choose which files the model
  reads or declares; there is no auto-message, auto-pin or auto-curation.
- **Credential boundary unchanged.** Human files and declared snapshots never enter the
  gateway; no provider key or MCP secret is involved. A P1b Git token remains a P1b decision.

### Evidence and what remains

- Package tests cover `console/db` schema v2/migration and `human_files` APIs, the launcher's
  human-file attach/list and declared-manifest snapshot semantics, and the server's
  `/human-files` routes, statuses and `human_file` audit rows; the UI wire/unit tests cover the
  composer attach flow, `/human/files` list, the declared label/title and the manifest hint.
  The **43-case golden harness stays 43 cases** (human files and the manifest are not golden
  cases); the container smoke's files phase attaches a human file, waits for the mock agent to
  read `/human/files/human-note.txt` and write `outputs/artifacts.json`, and asserts the
  `human_files` row/file, the `from: "declared"` report title, the `human_file` audit row and
  persistence after `down`. The container smoke now has a **P1a files phase** in CI Docker;
  no live Docker/Podman/Kubernetes run is recorded from this tree.
- **P1b shipped as the next increment** (see the P1b update block below): Git repository
  sources, Projects, patch export and person-initiated push, with git in the console image and
  schema v3. **P2** host bridge, **P3** connectors, PR creation/SSH/force push/a zip bundle,
  and a tool-first workspace-files capability / MCP `record_artifact` call form remain future.
  Phase 2 (`session.db`/`usage.db`) and Phase 3 (Postgres) are unchanged.


## Update (2026-12-21): P1b — Git repository sources, Projects, patch export and push

P1b shipped on 2026-12-21 as the **last ADR 0031 phase** for file I/O: repository sources,
Projects, patch download and person-initiated push. P2 (the local-only host bridge) and P3
(connectors) remain; PR creation, SSH remotes, force push and a zip artifact bundle are future
increments, not part of P1b. It also bumps `console.db` to schema v3 (ADR 0032 v3 update).

### Git as a source: a console control-plane dependency

- **`git` lives in the console image, not in the agent or the toolhost.** It is a
  control-plane dependency used by `console/launcher` to clone a seed and push a branch — not a
  model tool, not a Wasm tool, not a sixth import, and not a new agent binary. The host, WIT,
  gateway and toolhost are unchanged; this is why the earlier "git in the console image"
  decision was taken (recommended Git path).
- **One source mode per session.** A session is `files` (uploaded sources), `repo` (exactly
  one Git repository) or `empty`. Mixing uploads with a Git source, or using a project with
  explicit sources, is refused with 400. A repository session requires `allow_shell: true`
  (it is still a shell session — the agent reads the seed through `work.execute`), the file
  capability and the same K8s shared-claim rule as file sources. The seed is the repository at
  `<home>/workspaces/<session>/` (the repo root, not `sources/`); `.git` is copied by the host
  into the ephemeral copy and **excluded from `workspace.diff`** (already true in
  `crates/host/src/workspace.rs`), so the diff is the reviewable change set, not git metadata.
  There is no live shared checkout; every session gets its own seed.
- **Clone path and bounds.** `materialize_repo_source` validates the session/URL/ref, refuses an
  existing file-facts mode or non-empty seed, clones with a 120 s timeout, resolves `HEAD` to a
  40-lowercase-hex commit, verifies the whole seed (all files including `.git`) is within
  `LIMES_MAX_SESSION_SOURCE_BYTES` (128 MiB default), and saves the row in `console.db`. A
  commit-like ref (`7–40` hex) does a full `--no-checkout` clone and detached checkout of that
  commit; any other ref does a shallow `--depth 1` clone (`--branch <ref>` when given). A clone,
  auth, remote or size failure rolls back the seed and staging; a DB failure removes the seed;
  a launch failure rolls the repo seed/DB row back best-effort. There is no `.git` size
  exemption. The HTTP mapping is: invalid URL/ref and clone/auth/remote/missing-project errors
  are **400**, a seed-size overrun is **413**, a non-empty seed or existing mode is **409**, and
  missing `git`, a configured token-file error or a DB/human-channel failure is **500**.
- **URLs and refs.** URLs are trimmed, 1–2048 bytes, no control/whitespace, and only
  `https://`, `http://` (local/dev) or `file://` (local/offline/tests) are accepted. `ssh://`,
  `git@host:path` and other schemes are rejected; there are no SSH keys in the image.
  Credentials in the URL (`userinfo`/`@` in the authority) and a leading `-` are rejected; the
  error points at the console-side token secret instead. A ref is optional (≤200 bytes): a
  7–40 hex commit means full clone + checkout, otherwise a branch/tag name (`refs/heads/...`
  allowed; no whitespace/control, no leading `-`, no `..`, no `//`, not ending `.lock`) means
  shallow clone. A push branch is 1–200 bytes of `[A-Za-z0-9._/-]` with the same traversal and
  `.lock`/`refs/` rules (default `limes/<session>`).
- **Token resolution and the credential boundary (unchanged in kind).** The token is
  console-side only and is never in argv, logs, `console.db`, source rows, launch records, the
  gateway or the agent environment. Resolution order:
  1. `LIMES_GIT_TOKEN` (non-empty, trimmed);
  2. `LIMES_GIT_TOKEN_FILE` (explicit file; missing/unreadable/empty → clear error);
  3. when `LIMES_PROVIDER_KEY_FILE` is set, the sibling `git.token` in its directory (for the
     local bootstrap, `/config/git.token` beside `/config/provider.key`); absent → anonymous;
     unreadable → error;
  4. otherwise anonymous (public clone).
  `LIMES_GIT_USERNAME` defaults to `x-access-token` (override for GitLab `oauth2`, etc.). On
  the containerized local bootstrap `start` mounts the config dir read-only at `/config` and
  does not forward `LIMES_GIT_TOKEN`, `LIMES_GIT_TOKEN_FILE` or `LIMES_GIT_USERNAME` from the
  host env, so `/config/git.token` is the local default and the default username applies; the
  env/file forms and a custom username are for `serve`, Kubernetes or a hand-run console. The
  git child gets a filtered environment plus the token/username (`GIT_TERMINAL_PROMPT=0`,
  `GIT_CONFIG_NOSYSTEM=1`, `GIT_CONFIG_GLOBAL=/dev/null`), with a static `credential.helper`
  that reads the token from the child environment only; `LIMES_GIT_TOKEN`/`LIMES_GIT_TOKEN_FILE`
  are excluded from every filtered child env (so no session container inherits them), and the
  token is redacted (`<redacted>`) from any stderr/error string. No provider key or MCP secret is
  involved; the gateway is unchanged (ADR 0003).
- **Sources API.** `GET /api/sessions/{id}/sources` includes a Git entry
  `{id, kind:"git", title, path:"", bytes:0, sha256:"", original_name:url, url, ref?, commit,
  created_at}` (uploads are unchanged, without the Git keys). `…/sources/{sid}/content` for a
  Git source is 400 `source "<sid>" is a git repository, not a downloadable file`; there is no
  file download for a repository. The source row's `commit` is the resolved commit; the row has
  no token.

### Projects: a repo plus operator instructions

- **Record.** A project is a persistent `{id, name, repo_url, ref?, instructions}` row in
  `console.db` (`projects`, schema v3), created/updated/deleted through `/api/projects`
  (`GET/POST /api/projects`, `GET/PUT/DELETE /api/projects/{id}`, exact routes, token auth,
  405/401 as elsewhere). `name` is trimmed, 1–100 bytes, no control; `repo_url` follows the Git
  URL rules; `ref` follows the ref rules; `instructions` is an optional string up to 16,384
  bytes (empty allowed, default empty). `id` is `prj_<24 hex>`; `created_at`/`updated_at` are
  Unix seconds. A project is not a live checkout or a shared workspace: it is a template.
- **Use.** `POST /api/sessions` accepts `project_id` (mutually exclusive with `sources`; an
  unknown id is 400 `project "<id>" does not exist`). The session's repo source comes from the
  project's `repo_url`/`ref`; `project_id` is recorded in the launch record (and shown in
  session list/detail JSON) but **not as a DB foreign key**; the session clones its own seed.
  When the project's `instructions` are non-empty they are written verbatim to
  `<home>/human/<session>/project.md` (`0644` in `0755` dirs) on the console state root, or
  on the human claim when it is configured; the Pod sees the file only when the human claim is
  shared (a project session still starts and works without it; no separate refusal —
  instructions are silently not delivered). The agent reads them read-only at
  `/human/project.md`. Instructions are **operator-authored
  environment input**, not injected into the model's prompt and not a model-writable file; the
  human remains the source authority and the model decides whether to read the file.
- **Delete semantics.** `DELETE /api/projects/{id}` removes only the project row; existing
  sessions keep their repo source, seed, launch record `project_id` and `project.md`; remote
  branches are untouched. Deleting a project does not cancel or rewrite history.
- **Audit.** `project_create`, `project_update`, `project_delete` are actions 9–11 (with
  `git_push`), each recording success/failure with the actor and (where applicable) the project
  id; never a token or instruction contents.

**The one write exception:** `/api/projects` is the only place `console/server` writes the DB —
project rows through `console/db`, with project audit rows through `console/core`. The server
still writes no files and no launch/audit/file-fact/human-file rows; its other routes remain
read-only. (P0's "HTTP server is read-only" rule stays for every other surface.) `git.mbt`
remains the only code that writes repo seeds/`project.md`/pushes.

### Export: the patch

`workspace.diff` is the reviewable unit. `GET/HEAD /api/sessions/{id}/export/patch` returns the
host-written diff as an attachment: `Content-Type: text/plain; charset=utf-8`,
`Content-Disposition: attachment; filename="limes-<id>.patch"`, `X-Content-Type-Options:
nosniff`; **404 only when the host has not written `workspace.diff` yet**
(`no diff has been written for session "<id>" yet`, e.g. a running session or one with no
record). A **finished session with no changes has an empty `workspace.diff`**: both
`GET …/diff` and `GET/HEAD …/export/patch` return **200 with an empty body** (the patch is an
empty attachment), not 404; 413 when the stored diff exceeds the 16 MiB diff read bound; HEAD
is metadata only; both are unaudited. It is the same diff the Diff tab shows, not
a git patch (`git diff` output); the artifact bundle stays individual artifact downloads — a
zip bundle is future. The UI exposes **Download patch** (bearer fetch → blob download).

### Push: a person action

- **What it does.** `POST /api/sessions/{id}/push` with optional `{"branch":"…"}` is a
  person-initiated action on a finished repo session. The launcher reads the session's Git
  source row (remote URL + base commit), requires the session record and working copy
  (`ephemeral/<session>/work`), verifies the session is not running, and — in that work copy —
  stages all changes (`git add -A`); if anything is staged it commits with author
  `Limes <agent@localhost>` and message `limes: session <id>`. It then pushes
  `HEAD:refs/heads/<branch>` to the repo source's remote URL **without force**, with the same
  token/env/timeout rules as clone. It does not touch the seed, `workspace.diff` or the source
  row; a commit in the disposable work copy is allowed.
- **Defaults and errors.** Default branch `limes/<session>`; default commit message
  `limes: session <id>`. If `HEAD` equals the source row's base commit (no commits or staged
  changes beyond the base), it refuses with 409 `no changes to push: session "<id>" has no
  commits or working-tree changes beyond <base>` and **creates no remote branch** (nothing is
  pushed); an empty `workspace.diff` on the finished no-change session is therefore not a
  pushable change. A non-repo session is 409 `session "<id>" has
  no git repository source`; a running session is 409 `session "<id>" is still running: stop it
  before pushing`; a missing working copy is 409 `the working copy for session "<id>" is gone;
  nothing to push`; a remote/auth/push failure is **409** with redacted detail
  (`push failed for branch "<branch>": …`), not a 500. Invalid body/branch is 400; missing
  `git`, a configured token-file error or an internal failure is 500. Success is
  `200 {session, branch, commit, pushed:true}`. `git_push` is one of the eleven audit actions
  (P1b adds four; true on success, false after auth/scope on failed attempts, never the token).
- **Not in P1b.** No force push, no PR creation (`gh`/provider APIs), no GitHub App or
  multi-provider auth, no SSH, no branch protection/base-branch selection beyond `HEAD` and the
  `limes/<session>` default, no push of artifacts/human files, no automatic push. The push is
  always a person action; the model cannot push.

### Freehand check and evidence

- **The human is the authority for what enters and what leaves.** The person chooses a repo,
  ref or project and a token; the model cannot add a repo, change the remote or push. Project
  instructions are an operator-authored environment file at `/human/project.md` (like the human
  channel), not prompt injection, not policy in the host, and not authoritative over the repo
  or task. The model decides what to read and what to change; the person reviews the patch and
  pushes.
- **Host records facts are host-owned.** Git source rows, project rows and the launch record's
  `project_id` live in `console.db`; the seed/repo bytes live under `workspaces/`; the resolved
  commit is recorded. The token is not a fact the DB or sources ever hold. The work copy is
  disposable; the remote branch is the export.
- **Limits are bounds, not policy.** URL/ref/branch/length/seed/timeout limits reject with
  clear errors and redacted detail; they never silently truncate a repo or push a partial
  state; no force.
- **The credential boundary is unchanged.** The Git token is console-side, enters only the
  `git` child env, is excluded from every filtered child env, and never reaches the agent,
  gateway, logs, DB or sources. SSH keys are not added to the image. The gateway remains the
  only model-credential holder.
- **Evidence.** `console/db` tests cover v2→v3 migration, `repo` mode, Git columns, Projects
  CRUD/order/validation; launcher tests cover token resolution/redaction, URL/ref/branch
  validation, branch-shallow vs commit-full clone, seed size/rollback, push (default branch,
  no-changes, failure, no force) and project materialization/`project.md`; server tests cover
  Git/project create, `/api/projects` CRUD, `/export/patch`, `/push` statuses and all eleven
  audit actions; the UI wire/unit tests cover New-form repository/project modes and consent,
  Projects view, git source row, Download patch, Push branch and the project tag button. The
  **43-case golden harness stays 43 cases** (repository/Projects/push/patch are not golden
  cases; `project_id` is omitted when absent so existing transcripts stay identical). The
  container smoke creates a bare repo, runs a repo session, exports and pushes a branch,
  creates a project-backed session with `project.md`, and asserts DB v3/audit/persistence;
  `git` is in the console image (size note in deploy/README). No live Docker/Podman/K8s run is
  recorded from this tree.
- **What remains:** P2 host bridge, P3 connectors; PR creation/`gh`, SSH remotes, force push,
  a zip artifact bundle, project live/shared checkouts, multi-repo sessions, GitHub App/token
  rotation, and a workspace-files MCP capability remain future. Phase 2 (`session.db`/
  `usage.db`) and Phase 3 (Postgres) are unchanged.

## Update (2026-12-22): P2 host bridge shipped (ADR 0034)

P2 of this ADR — the local-only host bridge in §9 — shipped in **v0.20.0** (2026-12-22). The
§9 design is implemented and its protocol, limits, picker and lifecycle are fixed in
[ADR 0034](0034-local-host-bridge.md) (which supersedes the §9 sketch; the design is
unchanged):

- **`GET /api/host`** keeps `files` and now returns
  `host_bridge: {"url":"http://127.0.0.1:<port>","token":"<64hex>"}` when the local host entry
  started a bridge for this console, and `null` otherwise (K8s, remote, `serve` with no bridge
  env, or a local `start`/`up` whose bridge failed). The bridge URL/token reach the console
  container only as `LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` and are never in
  `/api/health`, logs, DB, audit, session env or URLs.
- **Linux `limes-console start`/`down`** and **Windows `tools/limes-launcher up`/`down`** start
  and stop the loopback bridge (`limes-console bridge` / Node `bridge` child). The browser talks
  to it directly with a host-entry-minted bearer token; the person chooses folders only through
  a host-owned native picker (Linux `zenity`/`kdialog` or `LIMES_HOST_BRIDGE_PICKER`; Windows
  PowerShell `FolderBrowserDialog`). The browser never names a path and receives opaque grants.
- **Open a folder… / Save to folder…** are browser-orchestrated flows over the existing
  upload/staging/session/download APIs: snapshot walk with skip/secret rules (no override),
  SHA-256 manifest and re-verified reads (`409` when changed since snapshot), export `plan`
  and atomic writes with explicit overwrite/changed-since-snapshot confirmation and
  path/symlink safety. There are no host mounts and no live folder sync or mid-session source
  changes.
- **P0/P0.1/P1a/P1b are unchanged.** Grants are in memory; no folder path or grant is
  persisted. `console.db` stays schema v4; there is no new console audit action (snapshot
  uploads use the existing `attach` audit on create, artifact downloads use the existing
  `artifact_download` audit, and bridge export writes are not console audit rows). The 43-case
  golden harness is unchanged.
- **P2 non-goals** (also in [ADR 0034](0034-local-host-bridge.md) and
  [limitations](../limitations.md#local-host-bridge-p2)): no live sync/mounts, no arbitrary
  path access, no bridge in K8s or remote consoles, no Git via the bridge, no secret-include
  override, no zip bundle, no model tool/folder access, no Windows CI picker test, and no
  folder-path persistence.
- **P3 connectors**, PR creation/`gh`, SSH remotes, force push, a zip bundle, live project
  checkouts, multi-repo sessions and a workspace-files MCP capability remain future.
