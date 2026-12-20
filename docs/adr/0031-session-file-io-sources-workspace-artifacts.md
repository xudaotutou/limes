# ADR 0031 — Session file I/O: sources, copy-on-write workspace, artifacts

Status: proposed
Date: 2026-12-21
Related: [ADR 0030](0030-containerized-console-and-socket-launcher.md) (containerized console
and socket launcher), [ADR 0029](0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)
(five imports and the tool bridge), [ADR 0017](0017-tool-artifacts-and-toolhost.md) (session
capability document, tool artifacts), [ADR 0023](0023-two-readers-one-contract.md) (session
readers), [ADR 0005](0005-security-posture.md), [ADR 0022](0022-moonbit-first-language-policy.md)

This is a design proposal for review. It records no accepted decision yet; the open
questions at the end are the parts that still need a person's answer before P0 starts.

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

## Decision (proposed)

### 1. Product model: Sources → Workspace → Artifacts (+ optional Project)

| Object | What it is | Where it lives | Who may write |
|---|---|---|---|
| **Sources** | Immutable inputs attached at session creation: uploaded files/folder trees, or (P1) a Git repository | bytes in `<home>/workspaces/<session>/sources/...` (or repo at the seed root); metadata in `<home>/sessions/<session>/sources.json` | console `launcher` workspace helper; never the agent |
| **Workspace** | The writable copy the agent edits, and its diff against the seed | `<home>/ephemeral/<session>/work/`, with `workspace.diff` next to it | the host (`limes`) and, through the host, the agent; console reads only |
| **Artifacts** | Files the person is meant to keep: `outputs/` deliverables plus pinned files, snapshotted so they survive `ephemeral/` pruning | `<home>/sessions/<session>/artifacts/<artifact-id>/<name>` + `artifacts.json` | console `launcher` workspace helper (copies from the work copy); agent writes the originals in the work copy |
| **Project** (P1) | A persistent repo/folder + instructions + sources shared by several sessions | `<home>/projects/<project-id>/` + per-session worktrees/seed | console launcher |

For v1 a session has **one source mode**: `files` (uploads/folder snapshot under
`sources/`), `repo` (P1; a checkout at the seed root), or `empty` (today's behaviour).
Git + uploads mixed in one seed is a P2 extension. This keeps prompts, paths and export
semantics unambiguous.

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
  sessions/<session>/
    ...existing record files...
    sources.json                           attached sources (metadata + provenance)
    artifacts.json                         published artifact metadata (immutable entries)
    artifacts/<artifact-id>/<relpath>      snapshots copied from the work copy
  workspaces/<session>/                    seed (read-only to the agent)
    sources/<relpath>                      files mode
    <repo files>                           repo mode (incl. .git), P1
  ephemeral/<session>/work/                working copy (rw for the agent; pruned)
  ephemeral/<session>/workspace.diff       host-written diff vs the seed
  projects/<project-id>/                   P1
```

`<home>/sessions/<session>/sources.json` (v1):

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
      "created_at": "2026-12-21T…Z"
    }
  ]
}
```

For `repo` mode (P1) the entry carries `kind: "git"`, the sanitized clone URL (no
credentials), ref, resolved commit, and the workspace path; a folder snapshot is stored as
uploads with their relative names and an `origin: "host-folder"` marker (the grant id never
leaves the host bridge). `artifacts.json` holds `id`, `session`, `path`, `title`, `bytes`,
`sha256`, `created_at`, `from` (`outputs` or `pinned`). Artifacts are immutable; a re-written
file gets a new artifact id rather than mutating the old one.

`uploads/<id>/meta.json` holds `name`, `size`, `sha256?`, `state`
(`pending`/`complete`), `created_at`, `expires_at`. The blob is written to a temp file and
renamed on completion; an expired or abandoned staging directory is removed by a cheap
opportunistic sweep (on upload/list/create, and in the retention task).

### 4. Materialization: who does what, and when

The console creates a session in one request; there is no draft-session lifecycle.

1. The browser (or host bridge) uploads each file to staging (`POST /api/uploads` then
   `PUT /api/uploads/{id}/content`), getting upload ids.
2. `POST /api/sessions` carries `sources: [{ "kind": "upload", "upload_id": "…" }, …]`
   (and, P1, `{ "kind": "git", "url": "…", "ref": "…" }`). The handler validates the
   request, quota, and that `allow_shell` is true when sources are present (see §6).
3. `Launcher::start` resolves/validates the session id (as today), then the shared
   workspace helper **materializes the seed before any container is created**:
   - uploads: normalize/validate each relative name, copy the blob into
     `<home>/workspaces/<session>/sources/<name>`, write `sources.json` and refuse duplicate
     target paths (409, the UI renames) rather than silently overwriting;
   - git (P1): run the clone/checkout in `console/launcher` (the allowed spawn point) into
     the seed, with the token in the child environment only; the workspace helper or
     `git.mbt` writes the sanitized metadata;
   - then the existing `SocketLauncher`/`K8sLauncher` path continues unchanged (it already
     seeds `ephemeral/<session>/work` from the workspace).
   On success the consumed staging blobs are deleted; on a launch failure they stay for a
   retry until TTL. Materialization is idempotent for the same source set.
4. **K8s** materialization needs the shared session-state claim (see §8). Where no claim is
   configured, the capability is reported off and a request with `sources` is refused with
   a clear message, instead of writing a seed the Pod cannot see.

Git is P1, not P0: it needs `git` in the console image (or a host helper), a credential
source, clone bounds, and an export story. P0's files/folder path needs none of that and
covers documents, data and small archives.

### 5. HTTP surface (new routes; all under the existing bearer auth)

| Method & path | Purpose | Notes |
|---|---|---|
| `POST /api/uploads` | Begin staging: `{name, size, sha256?}` → `{upload_id, expires_at}` | validates relative path/size/count before bytes; streaming route, not the 64 KiB JSON reader |
| `PUT /api/uploads/{id}/content` | Stream bytes (`application/octet-stream`), exact `size`, optional hash | chunked write to temp; 413 on overflow; atomic finish; 409 if already complete |
| `DELETE /api/uploads/{id}` | Drop a staged upload before create | no-op/204 if gone; only staging |
| `POST /api/sessions` | Existing body + optional `sources` array | response shape unchanged; `request_id` idempotency unchanged; sources fixed for the session |
| `GET /api/sessions/{id}/sources` | List attached sources | from `sources.json`; no bytes |
| `GET /api/sessions/{id}/sources/{sid}/content` | Download a source | `Content-Disposition: attachment`; served from the seed |
| `GET /api/sessions/{id}/workspace` | Bounded workspace tree (seed or work copy) + `diff` availability | skip `.git` contents, heavy dirs; bounds on entries/depth |
| `GET /api/sessions/{id}/workspace/file?path=…[&download=1]` | Read/preview/download one file | normalized relative path; no symlink following; safe content types (§7) |
| `GET /api/sessions/{id}/diff` | `workspace.diff` as text | 404 before the host has written it |
| `GET /api/sessions/{id}/artifacts` | List deliverables (`outputs/` + pinned) | lazily snapshots `outputs/` once the session is no longer running |
| `POST /api/sessions/{id}/artifacts` | Pin one file `{path, title?}` into the artifact store | copies from the work copy/seed; immutable snapshot |
| `GET /api/sessions/{id}/artifacts/{aid}` | Download an artifact | `Content-Disposition: attachment` |
| `GET /api/sessions/{id}/artifacts/{aid}/preview` | Safe preview | same policy as workspace preview |
| `GET /api/host` | Host-bridge capability (P2) | authenticated; never in public `/api/health`; carries loopback URL + token only when the host entry started a bridge |

No existing response shape changes. Uploads are deliberately **two-step** so path/size
validation and quota checks happen before bytes move, and each file can stream with its own
progress; no multipart parser and no archive extractor are needed for the base protocol.

### 6. Capability grants: a file session is a shell session

The guest can only touch files through `work.execute` (`bash -lc`). Therefore, in v1, a
session with sources must be created with `allow_shell: true`. The console's New form gains
a visible **"Run commands"** toggle (off by default, with the existing explanation that
shell is a deliberate privilege escalation and the workspace is a throwaway copy); when the
person attaches sources, the form requires/auto-selects it and says why. A tool-first
session (`allow_shell: false`) cannot read the workspace through the five imports — it can
still call MCP tools — so attaching sources to it is refused with that explanation rather
than silently doing nothing.

This also fixes an existing honesty gap in the recorded capability document: today a
shell-granted session can write its workspace while the grant says `fsWrite: false`. The
launcher should set `fsRead: true` and `fsWrite = allow_shell` when it builds
`LIMES_TOOL_GRANTS` (and golden launcher cases updated deliberately). Write access is safe
by construction because it targets the ephemeral copy, not the seed or a host folder.

### 7. Preview, download and security

- **Previews never execute untrusted content on the console origin.** Previewable inline:
  UTF-8 text/code/markdown/JSON/YAML/CSV (served as `text/plain; charset=utf-8`, escaped by
  the UI), and raster images (`image/png`, `image/jpeg`, `image/gif`, `image/webp`). HTML
  and SVG are shown as source text; PDFs and everything else are download-only in v1.
  Downloads always carry `Content-Disposition: attachment`, `X-Content-Type-Options:
  nosniff`, and no token in URLs; the UI fetches with the bearer header and turns the blob
  into a download. This is stricter than the target products and matches the console's
  same-origin token model.
- **Paths**: relative to the workspace/source root; reject absolute paths, `..`, NUL,
  drive/UNC forms, over-long names and over-deep trees; resolve and confirm the real path
  stays under the root; never follow symlinks when listing, previewing or downloading
  (symlinks inside a seed are copied as links by the host and are never resolved by the
  console).
- **Limits** (config env, enforced before and while streaming): per-file bytes (default
  32 MiB), per-session source bytes (default 128 MiB), source count (default 200), artifact
  bytes, tree entries/depth. Upload timeouts and bounded chunks; a failed/aborted upload
  leaves no partial blob. These are operator knobs under `LIMES_*`, documented next to the
  existing quotas.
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
- **Console audit**: record attach/pin/export/download actions in `console-audit.jsonl`
  (`ACTION_SOURCE_ATTACH`, `ACTION_ARTIFACT_*`) with the session id and success, like
  stop/delete; never file bytes or tokens.
- **Single-operator**: no per-user ACL. K8s multi-tenancy stays at namespace/PVC level;
  the console's shared token already means one trust domain.

### 8. Kubernetes and storage parity

- **File sources on K8s require the shared session-storage claim.** With
  `LIMES_LAUNCHER_STATE_PVC` set (the single-node component and the k3s overlays already
  do), the console mounts that claim at `/state/workspaces` (subPath `workspaces`) and
  `/state/ephemeral` (subPath `ephemeral`), so `sources.json`/seed and the work
  copy/diff/artifacts are on the same volume the session Pod sees. The session Pod's
  `workspace` volume becomes that claim's `workspaces/<session>` subPath (read-only at
  `/work`); everything else (the host copy to `/state/ephemeral/<session>/work`) is
  unchanged. This is a manifest + overlay patch change, plus candidate-recorded golden
  updates for the cases that carry a state PVC.
- **Without the shared claim**, K8s sessions keep today's emptyDir workspace/state and the
  console reports file sources as unavailable. Git-only flows could later fetch inside the
  Pod, but that needs a token path inside the session boundary and is not proposed here.
- Multi-node clusters need an RWX storage class for this claim; the existing single-node
  overlays use hostPath and are documented as single-node (unchanged).
- Compose/`run.sh` direct shapes are not the console product path; they already pass a
  host directory as the workdir and are unaffected.

### 9. Host bridge for local folders (P2, local-only)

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

- Staging uploads: TTL (default 1 h), cleaned opportunistically and by retention.
- Seeds and `sources.json`: persist with the session (not pruned by today's retention).
- `ephemeral/`: unchanged — pruned by retention; holds the working copy and diff.
- Artifacts: snapshotted into `sessions/<session>/artifacts/` when listing a finished
  session, when a file is pinned, before `DELETE` stops a running session (best-effort),
  and before retention prunes `ephemeral/`. They outlive the working copy.
- `DELETE /api/sessions/{id}` keeps today's meaning: remove containers, keep files. Disk
  usage is the operator's responsibility; a future retention extension may prune
  sources/artifacts with explicit reporting.
- Failures: upload interrupted → no completed blob; materialization failure → no container
  starts and a clear error; K8s without shared claim → explicit refusal; missing
  `workspace.diff` → empty diff view, not an error; a file that grew beyond a preview limit
  → download only.

### 12. What changes where (implementation map, P0)

| Area | Change |
|---|---|
| `console/server/routes.mbt`, `dispatch.mbt` | route kinds for uploads, sources, workspace, diff, artifacts, host; streaming upload path bypassing the 64 KiB JSON reader |
| `console/server/handlers.mbt` (or new `files.mbt`) | handlers; create-with-sources; preview content policy; auth on every route; audit records |
| `console/launcher/files.mbt` (new in the existing package) | staging store, path validation, seed materialization, bounded tree/read, artifact snapshot/list/read; writes only under the state root |
| `console/launcher/socket.mbt`, `k8s.mbt` | call the shared materializer after session-id resolution, before container/Pod creation |
| `console/launcher/k8s_manifest.mbt` + `k8s/components/session-storage-single-node/*` + `deploy/console-k3s-*` | workspace seed from the shared claim; console mounts `/state/workspaces` and `/state/ephemeral`; tests/deploy parity |
| `console/core/config.mbt` | limits (`LIMES_MAX_UPLOAD_BYTES`, `LIMES_MAX_SESSION_SOURCE_BYTES`, `LIMES_MAX_SOURCES`, upload TTL); `LIMES_HOST_BRIDGE_*` (P2); capability reporting |
| `console/launcher/argv.mbt` / grants | `fsWrite = allow_shell`; golden updates; capability doc alignment |
| `ui/src/main.mbt` | New form: attach files/folder, source list, "Run commands" toggle; session view: Sources / Workspace / Outputs / Diff; upload progress; safe preview; download; pin artifact |
| `console/tests`, `tests/console_container_tests.sh`, package tests | upload/source/artifact routes, path traversal, limits, previews; container smoke uploads a file, starts a shell session with a mock model that reads/writes it, downloads the artifact; K8s manifest golden cases |
| docs | ADR 0031 (this), update ADR 0017 (grants), 0029/0030 cross-refs, local-first/operations/architecture/limitations/verification; README/AGENTS map |

P0 deliberately does **not** touch the guest, WIT, gateway, toolhost, provider leasing,
session reader, or launch-record schemas.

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
  constrained MCP tool (operator-installed toolhost), not a new import.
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
- **Storage grows with sessions**: seeds and artifact snapshots are in the state root and
  are not pruned by today's retention; only ephemeral copies are. Operators get limits and
  a documented layout; automated pruning of sources/artifacts is future work.
- **Git (P1) adds a binary and a credential surface** (git in the console image, a token
  source, clone/push bounds); it is kept out of P0 so the files path can land without it.
- **The host bridge (P2) is local-only and two implementations** (Linux MoonBit entry,
  Windows Node launcher); remote browsers and K8s do not get native folder access.
- **No live folder editing**: users of local folders must snapshot in and export back;
  this is intentional and matches the diff-first model.
- **Preview support is deliberately narrow** (text, raster images; everything else is a
  download). Rich document preview is a later UI increment, not an API blocker.
- **The session is still one task.** Sources are attached at creation; adding files to a
  running session (or removing a source reference) is not in P0. If needed, a P1 extension
  can place new files in `<home>/sessions/<session>/sources/` (the agent already has that
  directory writable at `/state/sessions/<session>`) and tell the person to mention them;
  the workspace copy stays untouched.

## Open questions for the person

1. **Shell grant**: accept that file sessions require `allow_shell: true` (visible toggle,
   explained), or should there also be a non-shell file path (which would need an
   operator-installed MCP file tool)?
2. **P0 order**: files/artifacts first (this proposal) then Git, or Git first because the
   primary use is code?
3. **Source mutability**: sources fixed at creation (recommended), or must mid-session
   add/remove be in P0?
4. **Artifacts**: `outputs/` convention + explicit pin (recommended), or an explicit
   artifact-recording tool/API only?
5. **Host bridge**: accept a local-only loopback bridge started by the host entry (Linux
   MoonBit, Windows Node) for native folder pick/save; K8s hides the capability?
6. **K8s storage**: accept that file sources need the shared session-storage claim, with
   the default emptyDir manifest reporting the capability off?
7. **Git (P1)**: console image carries `git` and clones host-side with a console secret, or
   should local Git go through the host bridge and K8s stay patch/bundle-only?
8. **This ADR**: accept as ADR 0031, or revise before P0?
