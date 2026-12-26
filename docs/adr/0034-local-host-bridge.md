# ADR 0034 — Local-only host bridge for folder snapshot and save-to-folder (P2)

Status: Accepted
Date: 2026-12-22
Supersedes: the P2 sketch in [ADR 0031](0031-session-file-io-sources-workspace-artifacts.md) §9 (the design is unchanged; this ADR fixes the protocol, limits, picker and lifecycle)
Related: [ADR 0031](0031-session-file-io-sources-workspace-artifacts.md), [ADR 0030](0030-containerized-console-and-socket-launcher.md)

## Context

ADR 0031 made files enter a session as an immutable uploaded snapshot and leave as
artifacts or a patch, with no host mounts and no live sync. Its P0/P0.1/P1a/P1b phases shipped
in v0.18.0. The one gap left in the file story is the **person's local folder**: the browser
cannot read a folder chosen through a native picker, the console container cannot see host
folders, and the console server must stay read-only (no HTTP client, no process spawn).

P2 closes that gap with a **local-only host bridge**: a small loopback HTTP service started
by the host entry (`limes-console` on Linux, `tools/limes-launcher` on Windows), reached
directly by the browser, with a random bearer token handed to the browser only through the
authenticated `GET /api/host`. K8s and remote consoles have no bridge and keep
`host_bridge: null`.

## Decision

### 1. Two host implementations, one protocol

- **Linux:** `console/src` (MoonBit, host entry) gains a `bridge` command and `start`/`down`
  lifecycle. The bridge is a detached child of `start` (`--detach` leaves it running for
  `down`; foreground `start` stops the bridge it started on exit/SIGINT/SIGTERM).
- **Windows:** `tools/limes-launcher` (Node) gains the same bridge as a detached child
  because `up` returns after `/api/health`; `down` stops it even when the console container
  is already absent.
- Both bind `127.0.0.1:<ephemeral port>` only, with a fresh 64-hex token per start and CORS
  restricted to the console origins. The token is never in argv, logs, DB, audit, session
  env, state files or URLs; it is passed to the console container as
  `LIMES_HOST_BRIDGE_TOKEN` (URL: `LIMES_HOST_BRIDGE_URL`) and returned only by
  authenticated `GET /api/host` as `host_bridge: {"url","token"}`. Console config rejects a
  non-loopback URL or partial pair at startup; its Debug output redacts the token.
- `GET /api/host` keeps `files`; `host_bridge` is `null` unless both env vars are set.
  `/api/health` never exposes it. The console server never calls the bridge, never spawns and
  never learns folder paths.

### 2. Browser ↔ bridge protocol (v1)

All non-health requests require `Authorization: Bearer <token>`, an allowed `Origin` when
present, and a loopback `Host`; responses are `no-store`, `nosniff`, JSON errors
`{"error":...}`. `OPTIONS` preflight is unauthenticated and origin-checked. The bridge never
accepts a path from the browser:

- `POST /grants` `{purpose:"snapshot"|"save"}` opens a **host-owned native folder picker**
  (Windows `FolderBrowserDialog`; Linux `zenity`/`kdialog` or the host-configured
  `LIMES_HOST_BRIDGE_PICKER` command for tests/headless). `{cancelled:true}` on cancel;
  `503` when no picker exists; one picker at a time; `path`/`root` fields are refused.
  Snapshot returns an opaque grant id, the folder's display name and a summary
  (`files`, `bytes`, `skipped`); the absolute path is never returned.
- Snapshot walk is deterministic: VCS/build directories (`.git`, `.hg`, `.svn`, `.jj`,
  `node_modules`, `target`, `_build`, `.mooncakes`, `__pycache__`, `.venv`, `venv`, `dist`)
  and known secret patterns (`.env*`, `id_rsa*`/`id_ed25519*`/`id_ecdsa*`/`id_dsa*`,
  `*.pem`/`*.key`/`*.p12`/`*.pfx`, `credentials*`, `.netrc`, `.npmrc`, `.git-credentials`,
  `.pgpass`, `.htpasswd`, `secrets.*`, `.ssh`, `.aws`, `.gnupg`, `.kube`) are skipped and
  listed; symlinks and non-regular files are never followed; unreadable entries are skipped.
  P2 has no secret-include override. Limits match the console source defaults (200 files,
  128 MiB total, 32 MiB per file, overridable with `LIMES_HOST_BRIDGE_MAX_*`); exceeding a
  limit fails the grant with `413` before any bytes move.
- `GET /grants/{id}` returns the manifest `[{path,size,sha256}]` (snapshot) or metadata
  (save); `GET /grants/{id}/files?path=<relpath>` streams one manifest file after
  re-verifying size/SHA-256, so a file changed since the snapshot is a `409` fact, not stale
  bytes. Snapshot reads never leave the grant root and never follow symlinks.
- `POST /grants/{id}/plan` `{paths:[...]}` checks a save destination without writing:
  returns `overwrites`, `changed_since_snapshot` (a destination that was a snapshot root in
  this bridge session and whose current file differs from that baseline) and
  `requires_confirmation`.
- `POST /grants/{id}/files?path=<relpath>&confirm=0|1` writes one file atomically (temp +
  rename) into the save grant's chosen folder. Existing files and changed-since-snapshot
  files require `confirm=1`; otherwise `409` with the conflicts. Paths are relative,
  normalized, and never traverse or pass through a symlink. Export does not apply snapshot
  skip rules — the person explicitly chose the files.
- Grants are in-memory (max 64, oldest evicted); a bridge restart drops them and the
  capability until the next `start`/`up`. No folder path or grant is persisted in
  `console.db`, audit or logs.

### 3. Product flow (browser-orchestrated, reusing the existing console APIs)

- **Open a folder…** (New session, when `GET /api/host` reports a bridge and `files` is
  true): `POST /grants {purpose:"snapshot"}` → the picker opens on the host → the browser
  shows the summary and skipped entries and requires an explicit **Snapshot N files**
  confirmation → it reads the manifest and each file from the bridge, uploads each to the
  existing `POST /api/uploads` + `PUT /api/uploads/{id}/content` staging API under its
  relative name (sending the bridge SHA-256), and adds the uploads to the existing staged
  file list. Run-commands consent, session creation, limits and rollback are unchanged.
  Nothing is uploaded before the summary is confirmed and nothing runs automatically.
- **Save to folder…** (Files view, when a bridge is present): the person picks artifacts
  (default checked) and/or changed workspace files (from `/diff`, default unchecked), then
  chooses a destination through `POST /grants {purpose:"save"}`. The browser fetches the
  chosen bytes from the existing console download endpoints and calls `plan`, then either
  writes (no conflicts) or shows the overwrite / changed-since-snapshot facts and writes
  only after an explicit **Overwrite and save** confirmation. Paths are preserved relative
  to the destination (for example `outputs/report.md`). Failures keep the panel and report
  what was and was not written.
- No host mounts, no live sync, no mid-session source changes, no bridge in K8s/remote
  consoles, no Git through the bridge, no model-visible folder path/token, no SDK/API
  change to the console session contract.

### 4. Freehand check

- **The model decides the task.** The bridge adds no planner, prompt, tool or policy; it
  never surfaces folder paths, skipped secrets, destination names or bridge state to the
  model. Sources still enter only as ordinary files in the workspace; the agent reads them
  through `work.execute` as before.
- **The environment supplies facts and bounds.** The person's picker choice is the only
  authority on which folder is read or written; the browser cannot name a path; the native
  picker grant, skip/secret rules, size/count limits, SHA-256 verification, symlink/path
  checks, loopback+token+CORS+Host checks and overwrite/changed-since-snapshot confirmations
  are environment bounds and facts. A changed file is a `409` fact, not silent overwrite.
- **Host records are host-owned facts.** The snapshot is materialized through the existing
  console staging/session path (uploads, `sources` rows, audit `attach`); an export fetches
  artifacts through the existing audited download path. The bridge writes files the person
  selected into the person's chosen folder; it never writes into session state, never reads
  `console.db`, and holds no provider or console token.
- **What the model can see:** nothing new — the same workspace files, artifacts and diff as
  before. **What the person sees:** the folder summary and skipped entries before upload,
  the destination name, overwrite/changed-since-snapshot warnings before any overwrite, and
  a saved/failed result. No auto-upload, auto-export, auto-overwrite or hidden policy.

### 5. Alternatives rejected

- **Host bind mounts / live folder sync** — breaks the throwaway-workspace and host-owned
  facts model; explicitly out of scope in ADR 0031.
- **Console server reading/writing host folders** — puts host filesystem access and folder
  paths inside the server process, violating the read-only server and the container
  boundary; the browser-orchestrated bridge keeps the console container blind to host
  paths.
- **Browser-supplied path** — would let a page (or XSS) enumerate any folder on the host;
  the native picker + opaque grant keeps the person's choice as the authority.
- **Persisting grants/paths in `console.db`** — no operational need in P2, adds a sensitive
  location store; in-memory grants vanish with the bridge.
- **Bundling a zip or reusing Git for local folders** — snapshot is a plain file tree under
  the existing upload API; Git remains console-side for repositories.

## Update 2026-12-26: macOS and picker parity

The bridge protocol and state-file contract are unchanged. `tools/limes-launcher` now also runs
on macOS: the bridge is a detached Node child, `down` stops it before Docker even when the engine
is unreachable, and `--state-dir` (default `~/.limes`) is the host bridge-state directory (the
console state is a Docker volume). The default macOS picker is `osascript` (`choose folder`,
purpose-aware, cancel = non-zero exit); PowerShell remains the Windows default and
zenity/kdialog the generic Linux default; `--picker`/`LIMES_HOST_BRIDGE_PICKER` still win
everywhere. A WSL bridge-state path without a distro is now an error rather than a silent
`default` mapping.

## Consequences

- P2 adds a second long-lived local process (`limes-console bridge` / Node bridge child)
  and a `<home>/host-bridge.json` pid/state file (0600, no token). `down` stops it; a dead
  bridge simply removes the capability until the next `start`/`up`.
- Local Linux desktop folder picking depends on `zenity`/`kdialog` (or a configured picker
  command); headless hosts get `503` with a clear fact, and can still use uploads/Git.
- Windows native picking is a PowerShell `FolderBrowserDialog`; the protocol and walker are
  shared with Linux and covered by Node tests on every platform.
- K8s and remote consoles are unchanged (`host_bridge: null`); `files` is unchanged.
- No DB migration: `console.db` stays schema v4. No new console audit action: snapshot
  uploads/attach and artifact downloads use the existing audit path; export writes happen on
  the host bridge and are not console audit rows (documented).
- Verification: `console/src` bridge unit + loopback protocol tests and lifecycle tests;
  `console/server` `/api/host`/config tests; Node `bridge.test.mjs` + launcher tests;
  `tests/host_bridge_tests.sh` (built Linux bridge binary E2E with a scripted picker);
  container smoke asserts `host_bridge` on local `start`, bridge health/state, and `down`
  stopping it; UI js + wire tests for Open a folder / Save to folder; existing golden 43,
  tool-loop, deploy and security gates stay green.
