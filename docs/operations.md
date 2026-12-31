# Operations: running, steering, moving

**On this page.** [Running in a container](#running-in-a-container) · [The console container](#the-console-container-setup-start-down) ·
[Local host bridge](#local-host-bridge) · [Where the session lives](#where-the-session-lives) · [The published image](#the-published-image) ·
[What the limits are for](#what-the-limits-are-for) · [Session ids](#session-ids) · [The credential gateway](#the-credential-gateway) ·
[Watching and steering](#watching-and-steering-a-run) ([terminal door](#the-terminal-door-watch-say-stop)) ·
[Moving sessions](#sessions-and-moving-them-between-nodes) · [Session files and outputs](#session-files-and-outputs) ·
[Console state store](#console-state-store-sqlite-wal) · [Harnesses](#harnesses-what-a-run-may-load-and-what-it-records) ·
[Commands](#commands) ([ephemeral workspace](#a-workspace-the-session-may-destroy)) · [Version control](#version-control-in-a-session) ·
[Durable sessions](#durable-sessions-and-external-supervisors) · [The Wasm tool loop](#the-wasm-tool-loop-build-serve-register-call)

## Running in a container

For Compose, Kubernetes or podman without a cluster see [deploy](deploy.md).

## The console container: setup, start, down

The console server always runs in a container ([ADR 0030](adr/0030-containerized-console-and-socket-launcher.md));
a single host uses the **socket launcher**, Kubernetes the same `limes-console:dev` Deployment.

| host entry | commands | what it does |
|---|---|---|
| Linux (Docker / Podman / Kiri) | `limes-console setup`, `start [--detach]`, `down`, `bridge` | `setup` probes kiri → docker → podman, resolves the socket, checks/pulls the session and console images, checks the toolhost image (presence only), creates the config dir + `0700` `secrets/` store and writes `config.json` (no provider key); `start` creates/starts `limes-console` on `limes-console-net`, waits for health, prints URL + one-time token, opens the browser and blocks (or `--detach`), and starts the local host bridge (P2); the console itself starts the managed `limes-toolhost` container; `down` stops the recorded bridge, removes the owned console container and best-effort stops the owned `limes-toolhost` container |
| Windows / Kiri | `node tools/limes-launcher/limes-launcher.mjs up`, `status`, `down`, `bridge` | same container through Kiri's WSL socket with `LIMES_LAUNCHER=socket` + `LIMES_LAUNCHER_PROFILE=kiri`, mounting the state (default `<WSL home>/.limes`; DrvFs refused) and `<config>/secrets` rw at `/config/secrets`; forwards `LIMES_PERSON_LABEL`/`LIMES_TOOLHOST_IMAGE`/`LIMES_LAUNCHER_USER`, the quota/retention/file-limit/toolhost knobs, `LIMES_AUDIT_FILE=/state/audit/usage.jsonl` and `LIMES_LAUNCHER_SELINUX=off` (no `provider.key` preflight; registries, skills and the managed toolhost are console-side); `up` probes console + session images, replaces the owned container and rotates the token, starts the detached bridge child, and removes any stale owned `limes-toolhost`; `down` stops the bridge (even when Kiri is down), removes the console container and best-effort removes the owned `limes-toolhost` (exact labels; foreign same-name containers untouched) |
| macOS (Docker Desktop / OrbStack / Colima) | `node tools/limes-launcher/limes-launcher.mjs up`, `status`, `down`, `bridge` | same container with profile `docker`; console state is the named volume `limes-console-state` → `/state` (WAL on the VM filesystem), config/secrets are host binds under `~/.config/limes`, console runs as `0:0`, Node talks to the host engine socket and the container binds `--daemon-socket` (`/var/run/docker.sock`); same env forwarding as Windows/Kiri and the same bridge/cleanup; `up` opens the browser unless `--no-open`; Podman machine is unsupported |
| Kubernetes | `deploy/console.yaml` / Kustomize overlays | `limes-console:dev` Deployment runs `serve` with `LIMES_LAUNCHER=k8s`; the console Service is the internal lease URL; **no host bridge** (`host_bridge: null`) |

The host entry does not serve the console and does not touch session containers beyond what the console's launcher does. Keystones (flags, mounts,
config schema and troubleshooting are in [local-first](local-first.md)):

- **Runtime and socket.** `LIMES_LAUNCHER_PROFILE=kiri|docker|podman` selects the profile; `LIMES_LAUNCHER_SOCKET` on the host and `/run/runtime.sock`
  in the container is the Engine API socket. Docker defaults to `/var/run/docker.sock`, Podman to `$XDG_RUNTIME_DIR/podman/podman.sock` (or
  `/run/podman/podman.sock`); Kiri on Linux needs an explicit `--socket`/`LIMES_CONSOLE_SOCKET` (Windows/Kiri is `limes-launcher`'s job).
- **State home.** Linux `start` refuses `$HOME` itself, `/`, `/root` and `/tmp` as `LIMES_HOME` (the state home is mounted read-write at `/state`,
  holds sessions and `console.db`, and must be a dedicated directory such as `~/.limes`); config/home overlap is refused separately.
- **Network.** Console on `limes-console-net` as `limes-console`; every session's agent + gateway pair joins it; the gateway reaches the console at
  `http://limes-console:18991` and the managed toolhost at `http://limes-toolhost:19876/mcp` (keep it on that private network). The network is created
  with the label `limes/console-network=limes-launcher`; an existing same-named network with a missing or different label is foreign and refused
  (naming the label), matching the Windows entry.
- **Mounts and user.** State home `/state` rw, config dir (`config.json`, `git.token`) `/config` ro, `<config>/secrets` `/config/secrets` rw, socket
  `/run/runtime.sock` ro. Root bootstrap (rootful Podman, Docker or Kiri) runs the console as `0:0` with no `--group-add` and no `--userns=keep-id`,
  and applies the root chown rules (session/ephemeral dirs to `LIMES_LAUNCHER_USER`, audit dir + existing ledger to `1000:1000`); rootful Podman omits
  keep-id because it rejects it. A non-root bootstrap runs the console as host uid:gid with no chown: Docker gets the socket's numeric group, Kiri gets
  the socket's numeric group **and** group `0` (its bind-mounted socket appears `root:root` `0660`), and rootless Podman gets `--userns=keep-id` (no
  `--group-add`). Session agents and gateways get `UsernsMode: keep-id` only on rootless Podman (agent keeps `User: LIMES_LAUNCHER_USER`; gateway keeps
  the image default user); rootful Podman, Docker and Kiri omit it. Running the bootstrap non-root against a rootful Podman daemon is not auto-detected —
  use the root bootstrap or explicit user/socket setup. SELinux uses `auto|on|off`; `LIMES_LAUNCHER_USER` selects the agent uid (default `1000:1000`,
  `0:0` root). `LIMES_AUDIT_FILE` is fixed to `/state/audit/usage.jsonl` inside the container; person label, quotas and retention
  (`LIMES_PERSON_LABEL`, `LIMES_MAX_SESSIONS_PER_OWNER`, `LIMES_MAX_SPEND_USD_PER_OWNER`, `LIMES_RETENTION_DAYS`) are forwarded when set.
- **Soft stop.** Socket session `POST /api/sessions/{id}/stop` sends `POST /containers/<agent>/kill?signal=SIGUSR1`; PID 1 is `limes`, so the
  human-stop listener fires and the in-flight command's process group exits 130; `stop_command` is true. K8s stays **501** (delete the Pod); legacy
  host-CLI `local` keeps `host.pid` + `SIGUSR1`. API contract: [the console](../console/README.md); flags/mounts/config/troubleshooting:
  [local-first](local-first.md).
- **MCP and toolhost (ADR 0035).** The console owns the MCP servers and their credentials in `console.db` + the secret store (`LIMES_CONSOLE_SECRETS_DIR`,
  local `/config/secrets`), and gives the gateway the internal URL/token and `LIMES_MCP_SESSION_TOKEN`; catalogs and derived tool active directories are
  rewritten/synced when DB state changes or an open outbox row exists (`refresh_mcp_catalogs`/`sync_tool_active`; schema v7 unchanged; `POST
  /api/outbox/reconcile` is the person-triggered repair; see [Console state store](#console-state-store-sqlite-wal)). Tool activation/revoke enqueues
  both projection rows in one transaction; active-dir mutations/syncs serialize on the process-local `tool_active_lock` (one console
  process per home; no cross-process lock); revoke is DB-first (a failed active-dir removal stays a failed fact repaired when a
  boundary/reconcile succeeds and can leave a stale dir until then; if removal keeps failing, startup sync also fails and the lazy
  rule may still see the stale dir). Locally the console's socket launcher manages the optional `limes-toolhost` container (`LIMES_TOOLHOST_IMAGE`, default
  `limes-toolhost:dev`; released as `ghcr.io/xudaotutou/limes-toolhost`) on `limes-console-net` and reports status at `GET /api/toolhost`; it is
  **lazy**: no Wasm tool → no container, start on first active tool or `POST /api/toolhost/start`, and `stop`/`down` remove it. `LIMES_TOOLHOST_URL`
  is only an external override. K8s toolhost lifecycle and skill delivery stay out of scope; K8s console leasing accepts lease-only config (ignored key source warns once) and the console secret store is the `limes-console-secrets` PVC at `/config/secrets` (init container owns it for uid 1000; back it up with `console.db`).

`serve` remains the env-driven in-container entry; `setup`/`start` are the host bootstrap. The legacy `LIMES_LAUNCHER=local|kiri|docker|podman`
host-CLI launcher and host-run `serve` still work for compatibility and tests but are not a deployment shape; the old documentation is archived at
[archive/legacy-host-cli/README.md](../archive/legacy-host-cli/README.md).

## Local host bridge

Since v0.20.0 (**P2** of [ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md), protocol and limits in [ADR
0034](adr/0034-local-host-bridge.md)) the **local host entries** start a small loopback HTTP service — the **host bridge** — that lets a person pick a
local folder in a host-owned native picker, snapshot it into a session as uploads, and save chosen artifacts/changed files back into a chosen folder.
The person flow (Open a folder… / Save to folder…, skip/secret rules, changed-since-snapshot) is in
[local-first](local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder); this section is the service, lifecycle and env view.

**Lifecycle and state.** The bridge is host-owned and local-only:

- **Linux:** `limes-console start` (and `--detach`) mints a fresh token, launches `limes-console bridge` detached, waits up to 5 s for
  `<home>/host-bridge.json` and `/health`, and passes `LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` into the console only when up. Foreground
  `start` stops the bridge it started on exit/SIGINT/SIGTERM; `--detach` leaves it for `down`; a previously recorded bridge is stopped before a new one
  starts; `down` stops the recorded bridge (best-effort, even if the container is absent) before removing the console. Stopping sends SIGTERM, waits
  briefly, then escalates to SIGKILL with a short wait. The state file is removed **only when the process is gone**: if it survives SIGKILL, `start`/`down`
  keep `<home>/host-bridge.json` and print a warning naming the pid (a replacement bridge is not started over it; `down` still removes the container).
  There is no pid-reuse check, so keep the state file in the state root. A bridge that fails to start only warns (`host_bridge: null`).
- **Windows/Kiri and macOS:** `up` returns after `/api/health`, so the bridge is a detached child outliving `up` (internal `bridge` command, stdlib
  Node); `down` stops the bridge **before** the container, even when the container, Kiri or the engine is unavailable; `status` is unchanged; a stale
  recorded bridge is stopped and a bridge started for a rolled-back container start is stopped. A WSL-path `--state-dir` maps to
  `\\wsl.localhost\<distro>\...\host-bridge.json` for the Node child; a WSL path without a distro is an error. On macOS the state file lives in the
  host `--state-dir` (default `~/.limes`) and `up`/`down`/`status` run there with Docker Desktop/OrbStack/Colima; the default picker is `osascript`.
  `up`/`down`/`status` run on Windows/Kiri and macOS; on Linux they are the native `limes-console` entry. `bridge` is pure Node and cross-platform.
- **State file:** `<home>/host-bridge.json` (`0600`, written atomically by the host entry),
  `{"pid":<int>,"url":"http://127.0.0.1:<port>","origins":[...],"started_at":<sec>}`. It contains **no token**, no folder path and no grant. `down`
  removes it once the bridge process is gone; a dead bridge with a stale state file is cleaned up on the next `start`/`up`/`down`; a bridge that
  survives SIGTERM and SIGKILL keeps the state file (with the warning above) so it can be inspected or stopped manually. It is process state, not
  session data.
- **`bridge` directly:** run it only for diagnosis/tests (`bridge` flags, token env and state file in [local-first](local-first.md#bridge)); `start`
  supplies the flags.

**Console env and `/api/host`.** The bridge URL/token reach the console container **only** as `LIMES_HOST_BRIDGE_URL` (`http://127.0.0.1:<port>`) and
`LIMES_HOST_BRIDGE_TOKEN` (64 lower-case hex). Both empty → bridge off; both set → on; a partial pair, non-loopback URL or malformed token is a
startup error naming the variable (never the value), and config Debug output redacts the token. Authenticated `GET /api/host` returns `{"files":
<bool>, "host_bridge": null}` or `{"files": <bool>, "host_bridge": {"url":"http://127.0.0.1:<port>","token":"<64hex>"}}`; it is never in
`/api/health`, logs, errors, audit, DB rows, launch records, session env or catalogs. **K8s, remote consoles and `serve` without the env stay
`host_bridge: null`** — no Kubernetes manifest, Secret, env or volume is added. `start`/`up` do not pass the bridge token to sessions.

**Picker and limits (host-side).** The bridge asks its host picker for a directory; the browser never supplies a path (`POST /grants` refuses
`path`/`root`/`folder`). On Linux the default is `zenity --file-selection --directory`, then `kdialog --getexistingdirectory`; on Windows a PowerShell
`FolderBrowserDialog`. Override with `LIMES_HOST_BRIDGE_PICKER` (or `--picker CMD`); the picker command receives `LIMES_HOST_BRIDGE_PURPOSE` (`snapshot`/`save`), and without a picker `POST /grants` returns `503` naming the missing picker. A grant response carries only an opaque grant id (32 lower-case hex), the folder display `name` and a summary — never an absolute path.

**No DB rows, no audit action, no folder paths.** Grants are in memory only (at most 64 live, oldest evicted; ids 32 lower-case hex; restart loses
them). The bridge never reads or writes `console.db`, never touches `audit/`, and holds no console token or provider key; no folder path, destination
name, grant or bridge token is stored in the DB, audit, logs or launch records. The bridge adds no DB migration and no audit action (`console.db` is
schema v7 since ADR 0037 wave 4 [v6 audit detail since ADR 0036; v5 registries since ADR 0035]; its 25 audit actions are unchanged by P2): **Open a folder** enters through the existing upload/create path (the `attach` audit is recorded by Create; staging
uploads themselves are not audited); **Save to folder** fetches artifacts through `GET /api/sessions/{id}/artifacts/{aid}` (audited
`artifact_download`) and changed files through the workspace download route (unaudited); the bridge's writes into the person's chosen folder happen on
the host and are **not console audit rows**. The console server remains read-only/no-spawn and never calls the bridge. See [Session files and
outputs](#session-files-and-outputs) and [limitations](limitations.md#local-host-bridge-p2).

**Write and read facts.** `POST /grants/{id}/plan` writes nothing; max 200 paths per plan; on Linux `overwrites` includes any existing target, including a
changed-since-snapshot one (also listed in `changed_since_snapshot`). Writes are atomic (temp file in the destination dir, fsync, rename), create
missing parent directories under the destination, preserve the relative path, and refuse a target that is a directory, a symlink, or has a
symlink/file parent; the destination root must still exist and be a directory; zero-byte files are allowed; a relative, normalized path only (no `..`, absolute path, backslash, NUL, or — on Windows/Node — `:`/drive prefix). Snapshot
reads allow `:` only when it is exactly a manifest entry. The skipped list is the first 200 entries in byte-sorted order, with `truncated: true` and a
final `{path:"…", kind:"file", reason:"truncated"}` when more exist. A manifest file that was removed or replaced by a symlink is the same `409`
changed fact on read. Non-ASCII characters in a downloaded file's `Content-Disposition` filename become `_`.

**Troubleshooting.**

| symptom | what it means / what to do |
|---|---|
| `POST /grants` / the UI says `no native folder picker available on this host` (503) | Linux has no `zenity`/`kdialog` on the host entry's `PATH`, or the configured picker command failed. Install one, or set `LIMES_HOST_BRIDGE_PICKER` (or `--picker`) to a host-owned command whose first stdout line is the chosen directory. Uploads/Git/Projects still work. |
| `host_bridge` is `null` on a local host | The bridge did not start (check the `start`/`up` warning and `<home>/host-bridge.json`), was stopped, or the console has no bridge env (hand-run `serve`). Re-run `start`/`up`; `GET http://127.0.0.1:<port>/health` on the recorded URL should answer `{"ok":true,"service":"limes-host-bridge"}`. K8s/remote consoles are always `null`. |
| `LIMES_HOST_BRIDGE_MAX_FILES`/`_MAX_BYTES`/`_MAX_FILE_BYTES` startup error | A bridge limit value is not an integer in `1..2147483647`. Unset/blank uses the default (200 files / 128 MiB / 32 MiB); fix or unset the variable. The error names the variable. |
| `file changed since snapshot: <path>; re-pick the folder` (409) | The host file changed, was removed, or was replaced by a symlink after the snapshot; re-pick the folder or drop that file. The bridge re-verifies size/SHA-256 on read and never returns stale bytes. |
| `file exists: <path>; set confirm=1 to overwrite` / changed-since-snapshot `409` | An overwrite or a changed-since-snapshot destination needs the person's explicit confirmation in the UI (`Overwrite and save`); the API must pass `confirm=1`. A `409` creates no file; re-plan after a conflict. |
| `a folder picker is already open` (409) / `a directory` (409) / `refusing to write through a symlink` (400) | Finish or cancel the other picker dialog. A destination that is a directory, symlink or has a symlink/file parent is refused; fix the destination on the host. |
| `LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` startup error | Both or neither; loopback URL; 64 lower-case hex token. The error names the variable, never the value. Fix the env or unset both; `start`/`up` normally set them. |
| `start` warns about the bridge and continues | The console runs with `host_bridge: null`; folder pick/save is off until the next `start`/`up`. Check the warning, the picker command and `<home>` write access. `setup` is unaffected. |
| `the local host bridge (pid …) did not exit after SIGTERM and SIGKILL; keeping …/host-bridge.json` | The recorded bridge ignored SIGTERM and SIGKILL (or could not be signalled). Its state file is kept so the pid is not forgotten; stop that pid manually (or fix its permissions), then rerun `start`/`down`. `down` still removed the console container it could; no replacement bridge was started over the surviving one. |
| Bridge is running but the page shows no Open a folder / Save to folder | Confirm `GET /api/host` reports both `files: true` and a `host_bridge` object (the controls need both), reload the page after `start`/`up`, and check the browser console for a CORS/Origin refusal (the bridge only allows the console origins `start`/`up` passed). |

## Where the session lives

The shipped manifests give the session its own volume: the agent's `LIMES_HOME` is `/state` (the `limes_state` named volume in Compose, an `emptyDir`
in the K8s Pod), while the project tree is `/work`. That split is the point — commands can write the workspace, so a record under `/work` could be
rewritten or deleted with it. Deleting `workspace/` therefore keeps session records: `limes sessions`, `show`, `ship` and `adopt` read that volume,
and a record can be read from the host with `LIMES_HOME=<the mounted state volume>` and `limes sessions` (then `limes show <id>`), or followed live
with `limes watch`. The manual `podman run` below and `deploy/container/run.sh` keep state inside the mounted workspace.

### The published image

Every `v*` tag is built by [release.yml](../.github/workflows/release.yml), smoke-tested, and pushed to GitHub Container Registry with `:<version>`,
`:<major.minor>`, `:latest` and `:sha-<short>`; a manual run publishes `:edge`. A pre-release tag gets only its own version, so `latest` and the
`major.minor` alias always point at a stable release. The workflow attests provenance for the push, so the digest can be verified rather than trusted:

```bash
docker pull ghcr.io/xudaotutou/limes:latest
cosign verify-attestation --type slsaprovenance \
  --certificate-identity-regexp '^https://github.com/xudaotutou/limes/' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/xudaotutou/limes@sha256:<digest>
```

The image is amd64 only (musl cross-build + native gateway via the C compiler; arm64 needs its own toolchain job).

**How publishing works.** `build-push-action` builds/pushes, `metadata-action` derives tags and labels from the ref, `login-action` authenticates. The
image carries `org.opencontainers.image.source`, the label GHCR uses to link the package to this repository; a package pushed without it is not
linked, and `GITHUB_TOKEN` may only write a linked package — the usual reason a first tag publish is refused with `denied` while the token is fine.

If a package with this name exists and belongs elsewhere, the label cannot re-link it: delete it (the next publish recreates it linked) or add a
repository secret `GHCR_TOKEN` holding a PAT with `write:packages`, which the workflow prefers over `GITHUB_TOKEN`.

In a rootless container, with the credential outside the sandbox:

```bash
just image
LIMES_API_KEY=... ./deploy/container/run.sh "inspect this repository"
# WORKDIR=/srv/project SESSION=nightly LIMES_MODEL=... ./deploy/container/run.sh "..."
```

`deploy/container/run.sh` starts two containers that share a network namespace and nothing else: the agent (`uid 1000`, `--cap-drop=ALL`,
`--security-opt no-new-privileges`, read-only root filesystem with a 64 MB `/tmp`, and the availability ceilings below) and the gateway holding the
key. Before starting, it scans the mounted directory with `scripts/workspace-scan.sh` and warns about credentials it finds; `STRICT=1` refuses to
start instead. The agent gets `LIMES_LLM_PROXY=1` and no key at all; the gateway answers on `127.0.0.1:18990` and forwards to the provider. Both are
the same image, started with different entry points.

The manual equivalent, if you would rather see the flags:

```bash
podman run --rm -it --userns=keep-id \
  --cap-drop=ALL --security-opt no-new-privileges \
  --pids-limit=256 --memory=1g --cpus=1 \
  --read-only --tmpfs /tmp:rw,size=64m \
  -v "$PWD:/work:z" \
  -e LIMES_LLM_PROXY=1 -e LIMES_API_BASE=http://127.0.0.1:18990/v1 \
  limes:dev run "inspect this repository"          # note: no LIMES_API_KEY here
```

Passing `-e LIMES_API_KEY` to the agent container still works and is **discouraged**: the model's own commands run as the same uid, so they read that
variable either way — inherited, or from `/proc/<pid>/environ` of the host process. Clearing the child's environment does not help, because the
parent's is still readable (measured; see [ADR 0003](adr/0003-isolation-gateway.md)). Where the key is must be verifiable, not assumed: `limes doctor`
prints `credential: no key here (credential gateway)` when a gateway holds it, and `credential: key in this process` plus a warning naming both routes
to it when it is in the run's own environment.

`limes doctor` also says how much of the process table a command can see: the line after `processes:` is `commands:  own PID namespace` when the host
permits nested namespaces, and `commands:  shared PID namespace` when it does not. Each `bash -lc` is wrapped in its own user+PID namespace with the
busybox applet the image already carries (`busybox unshare -U -p -f --mount-proc`): `ps` shows only that command, `kill -0` on a process outside it
returns `No such process`, and the files it writes are still owned by uid 1000 (inside the namespace `id` reports `nobody`, because the uid is
unmapped). The process-group semantics do not change — the wrapper is the group leader, so a deadline still kills the whole group, and an escapee dies
with its command's namespace instead of being swept later. It costs +1.38 ms per command (300 × `bash -lc "echo hi"`: 6.85 → 8.23 ms on AlmaLinux 9 +
podman 5.8.2), it separates process visibility only (the filesystem and the network stay shared), and a host that forbids nested namespaces degrades
to the shared namespace instead of failing — [ADR 0004](adr/0004-execution-boundary.md) records the process-isolation revision. Which mode is active
is reported, not assumed; `LIMES_ISOLATE_COMMANDS` is described under [Commands](#commands). The prompt now qualifies the process-namespace
claim with "When the host allows it", so the model is not promised a namespace the host may not grant.

The image is Alpine + three **statically linked** Rust binaries (`limes`, `limes-mcp`, `limes-audit`) + the dynamic-musl MoonBit gateway (installs
`libssl3`, dlopened at the first `https://` request; [gateway/README.md](../gateway/README.md)) + both harness components. It runs as UID 1000 with no
daemon; `limes` embeds wasmtime (no `wasmtime` CLI), and `git`, `curl`, `jq` and the MoonBit toolchain are absent (host uses `ureq`/`serde_json`).
Version control uses the manual `limes:toolbox` image (`just image-toolbox`: Alpine + bash + `jj` 0.48.0, no git; [Version
control](#version-control-in-a-session)); not part of `just image`, `just check` or release. `bash` stays. Measured on AlmaLinux 9 + podman 5.8.2:
`version`, `doctor`, a scripted session, a background task, a keyless gateway session and the hardened flags all run in the container; the image was
also run with Kiri 0.3.3 for the console flow and HTTPS smoke ([verification](verification.md)).

Licence: Apache-2.0; the root `LICENSE` is the licence text, `NOTICE` carries attribution and bundled third-party licences (vendored
`kernel/async-core`, and wasmtime with the LLVM exception). Keep `LICENSE` and `NOTICE` with the image when mirrored or redistributed.

## What the limits are for

Three different things get called "hardening". They are not the same, and only one of them is about keeping data in:

| class | flags | what it does | what it does not do |
|---|---|---|---|
| **availability** | `--memory`, `--cpus`, `--pids-limit`, tmpfs size | keeps the host up when a command misbehaves | does not stop exfiltration; a leak needs no memory |
| **blast radius** | `LIMES_MAX_TASKS` (8), `LIMES_MAX_SUBAGENTS` (4), `LIMES_MAX_SUBAGENT_DEPTH` (2) | bounds how many independent actors one session can create, and keeps it observable | does not bound what they spend — the tree budget does |
| **economic** | `LIMES_MAX_COST`, `LIMES_PRICE_*` | bounds what one **session tree** may spend: every agent in it charges one counter (`crates/host/src/budget.rs`), and `meter.cost-micros` reports the tree's spend | does not price a call before it is made, so the tree can overshoot by at most one in-flight call per agent |

The security properties come from the layers above these: no credential in the sandbox (the gateway), and a workspace with nothing secret in it (the
scanner).
## Session ids

A session id is a single path component: no `/`, no `..`, no leading dot, at most 128 bytes. `run --session`, `show`, `ship` and `adopt` all refuse
anything else, and `adopt` refuses it *after* reading the bundle's manifest, because that id came from another machine.

This is a boundary, not pedantry: `adopt` deletes the destination first, so an unchecked id from a hand-written bundle is an arbitrary write and a
worse delete (`sessions::validate_id`; a test proves a `../../` bundle leaves the target intact).

## The credential gateway

The model runs `bash -lc` in the sandbox, so anything that process can reach, the model can reach — including its environment: with `LIMES_API_KEY` in
it, `env | grep LIMES_API_KEY` reads the key. Dropping the variable does not fix it (a same-uid process can read another's environment via `/proc`),
so the key must leave the sandbox. Commands no longer inherit key variables (`crates/host/src/agent_host.rs::command_env`, measured by
`tests/capability_tests.sh`); a same-uid process can still read `/proc` of the host — the deployment form, not the runtime, is the boundary.

So it does. `limes-llm-gateway` is a second, small process that receives a short-lived provider lease (or the legacy configured key) and shares only
the agent's network namespace:

| | agent container | gateway container |
|---|---|---|
| runs | `limes` (the loop, commands, sessions) | `limes-llm-gateway` (HTTP forwarding) |
| holds | processes, disk, budget | the provider credential for one request (a console lease, or legacy config) |
| credentials | none (`LIMES_LLM_PROXY=1`) | a per-session lease from the console, or (console-less Compose/manual gateway only) the legacy `LIMES_API_KEY`/`LIMES_GATEWAY_KEY_FILE` |
| talks to the model | `POST 127.0.0.1:18990/v1/...` | the provider |

The gateway is not in the action path. It adds `Authorization` (or `x-api-key` and `anthropic-version`), optionally injects `LIMES_API_TAGS`, forwards
the request, and returns the provider's status and body unchanged — a 429 stays a 429 (retrying is the agent's job). It has no allowlist, rewriting or
approval step; it never runs a command or reads the transcript/workspace, and writes only its own usage ledger. In console-leased mode it holds no key
at rest; the legacy console-less mode may read a gateway key file or env value.

For HTTPS the MoonBit runtime calls `dlopen("libssl.so.3")` at the first request, so the gateway binary must match the target's libc/OpenSSL:
`build/gateway/limes-llm-gateway` is the dynamic-glibc artifact for host/tests and `build/gateway/limes-llm-gateway-musl` the dynamic-musl artifact
the Alpine image copies (`libssl3`). A static glibc gateway crashed in the loader; see [gateway/README.md](../gateway/README.md) for details and the
offline HTTPS smoke.

Settings live where they belong: model, base, retries and context limit are the agent's (`LIMES_MODEL`, `LIMES_LLM_PROXY`, `LIMES_API_BASE`); the
credential, style and tags are the gateway's.

**What this does not fix.** The gateway shares the network namespace, so the same transport that reaches the provider also reaches the internet:
command egress is still open. Closing it needs either a per-command network namespace (`unshare -n` is denied inside the container, measured) or a
microVM platform that supplies egress control. It is listed as a limitation rather than implied to be solved.

Gateway checks run in `just check`; decisions, measurements and rejected alternatives are in [ADR 0003](adr/0003-isolation-gateway.md), and suite
coverage in [verification](verification.md).

## Watching and steering a run

`limes run` writes progress to stderr while it works, and every session keeps its state on disk. The console and the terminal commands read that same
session directory and add the one thing a reader cannot do: talk back. **stdout carries the summary and nothing else**, so `limes run "…" >
summary.txt` is scriptable; **stderr carries what is happening**, one line per event:

```
limes: turn 1 · ctx 2.4k/128.0k · 2.4k in / 39 out · $0.0004
limes: $ sleep 0.5; echo built
limes: turn 2 · ctx 2.4k/128.0k · 4.8k in / 78 out · $0.0008
limes: $ echo a   (2 commands, concurrent)
```

Commands are folded onto one line and bounded, so a heredoc shows what it builds. `LIMES_QUIET=1` silences progress; in a container the same lines
arrive in `podman logs`.

Two writers, one surface each:

| who | file | why |
|---|---|---|
| the model | `memory/transcript.json` | it reads the file at the top of a turn and writes it back after the reply, so a second writer would be silently overwritten |
| a person | `human/inbox.jsonl` | append-only; the guest drains it at a turn boundary and the lines arrive as `[human] ...` |
| a person | `human/files/<relpath>` | P1a human files attached through the console to a running session; read-only at `/human/files/<relpath>` in the agent; never written by the model |
| a person | `<session>/host.pid` (SIGUSR1) | the running host publishes its pid there; `limes stop` and the legacy local console signal it; the socket launcher sends the same signal through the Engine API (`kill?signal=SIGUSR1` to the agent container, where `limes` is PID 1). The host kills the command's process group and returns exit 130 as a normal tool result, so the run continues |
| the host | `<session>/log/live-command.txt` | a transient tail for `limes watch`: created at command start with `$ <shell>`, appended as output arrives, removed when the command ends; best-effort display state, not evidence |

**Memory and context overflow.** The model owns `memory/transcript.json`; the loop reads it fresh at the top of every turn and writes back what the model left, so the model's edits win. There is no threshold compaction, automatic summariser or old-message deletion. On a provider `context-overflow`, the loop appends one factual `[harness]` note ("the request was too large for this model; the oldest messages were omitted from this request only. Your transcript file is unchanged and is yours to edit.") and sends the next request as a bounded view (system + the most recent 8 messages) for that request only; the transcript keeps every message. If the bounded request overflows again, the run exits 1 with `the model call failed: context-overflow` rather than deleting memory; the transcript still keeps every message (including the early output and the one `[harness]` note), the recovery request omits the oldest messages, and no third request is made. The model edits its own memory if it wants future calls smaller; the loop does not act on its behalf. Wire actions are canonical `exec`, `task` and `done`; `job` and `subagent` remain accepted legacy aliases, and an unknown action is refused with `unknown-action: action must be exec, task or done, got: <x>` (`retry` is the rejection envelope). Full model/environment split: [architecture — Freehand check (agent loop)](architecture.md#freehand-check-agent-loop).

The console's message endpoint and `limes say` append to the inbox; both accept an optional `request_id` (`limes say <id> <text> --request-id KEY`,
`POST /api/sessions/{id}/messages {"text": …, "request_id": …}`). The key is recorded in `requests.jsonl` beside the inbox (one `{"request_id":"…"}`
line per key, per session); a repeated key returns the first result without appending (`{"ok": true, "replayed": true}` on the API; `already recorded
for <id> (request_id KEY); nothing appended` on the CLI). Keys are opaque, 1–128 bytes, and cover sequential retries only; a new intent needs a new
key. A line a person writes by hand into `inbox.jsonl` carries no key and is never deduplicated.

The brake is a signal, not a file: a model's command runs with the same uid and can write anywhere in its session directory, so a writable `stop` file
let it forge the person's brake (exit 130 plus `[stopped by the human]`); writing a file named `stop` now does nothing. `limes stop` and the legacy host-CLI `local` launcher use the pid in
`<session>/host.pid` and need sender and host to share a PID namespace (true for a host run and `deploy/container/run.sh`). A single host's **socket
launcher** does not share one: the agent container runs `limes` as PID 1, so the console sends `POST /containers/<agent>/kill?signal=SIGUSR1` through
the Engine API and the same listener fires ([architecture](architecture.md#soft-stop-by-launcher)). A Kubernetes Pod is its own namespace, so soft
stop stays 501 there and `DELETE /api/sessions/{id}` is the stop. No reader writes a transcript, and a session is started only by a person (`limes
run`, or the console through its configured launcher).

### The terminal door: watch, say, stop

The console needs a browser and a token. For a run over SSH, in a script, or where only files and `limes` exist, the same three things are small
commands:

```bash
limes watch <id>          # the timeline plus live command output; exits when the session ends
limes watch <id> --json   # one JSON object per row or live read, for a pipe
limes say <id> "use make -j4"    # append one line to the person's side
limes stop <id>           # ask the host to stop the command in flight
```

`watch` prints what the host saw — model steps, commands and exit codes from `exec.jsonl`, turn status — then polls every 300 ms, tailing
`<session>/log/live-command.txt` while a foreground command runs (created with `$ <shell>`, removed at end; background tasks write their own
`log/tasks/<id>.out`; concurrent batch commands do not share one live tail) with an offset that resets if the file is truncated/removed. Text mode
prints new bytes raw; `--json` prints one `{"kind":"live","detail":"<text>"}` per read (several chunks may arrive between polls). Timeline rows still
print, so the final command row repeats the live tail. `watch` returns when the session is no longer running and two consecutive polls bring nothing;
`say` writes through `limes_session::send_human`, `stop` calls `limes_session::Session::request_stop`, and the MoonBit console API applies the same
rules in `console/session`.

## Sessions and moving them between nodes

A session is a plain directory, so a run can be moved and continued elsewhere:

```bash
limes run --session night-1 "…"      # on node A
limes ship night-1 night-1.limespack
limes adopt night-1.limespack         # on node B
limes run --session night-1 "continue"
```

```
$LIMES_HOME/sessions/<id>/memory/transcript.json   the messages sent to the model
$LIMES_HOME/sessions/<id>/transcript.json        compatibility symlink to the above
                                            (exposed to commands as $LIMES_TRANSCRIPT;
                                             the model may rewrite it — edits stick)
$LIMES_HOME/sessions/<id>/meta.json         turns, tokens, cost, status, summary,
                                            started, finished
$LIMES_HOME/sessions/<id>/log/              tool output, last command, live-command.txt while
                                            a command runs, tasks/<id>.out,
                                            tasks/index.jsonl (what each task did)
$LIMES_HOME/sessions/<id>/.lock             flock: one owner at a time
```

A resumed session keeps its record: `started` never moves, and turns, tokens and cost accumulate across runs instead of being reset. A run stopped
with Ctrl-C is recorded as `interrupted` (exit code 130) after the host kills whatever was running — the in-flight command's process group and every
background job — so the record never says `running` for something that is gone.

What travels is **session state**; the project tree is a different volume. In the shipped deployments the two are separate mounts (`/state` for the
session, `/work` for the tree), so deleting/replacing the workspace leaves the record, and the record is what a bundle moves to the next node. A
bundle carries a manifest with a sha256 per file, and `adopt` refuses a bundle that does not match. There is no scheduler or service discovery —
several sessions are several processes.

## Session files and outputs

A console session can be created with uploaded files, a **Git repository** or a **Project**, receive **human files** while running, keep
**artifacts**, export a patch and push a branch — P0/P0.1, **P1a**, **P1b** and **P2** of [ADR
0031](adr/0031-session-file-io-sources-workspace-artifacts.md). Person walkthrough, UI, limits, API and troubleshooting:
[local-first](local-first.md#files-and-outputs); write ownership/trust domains:
[architecture](architecture.md#session-files-sources-workspace-artifacts). The files live in the session state root:

```text
$LIMES_HOME/
  console.db (+ -wal, -shm)                        SQLite WAL (schema v7): launches, console_audit,
                                                   file_sessions/sources/human_files/artifacts metadata,
                                                   projects, Git source columns (url/ref/commit),
                                                   tools/tool_builds/capability_grants/control_events,
                                                   providers/provider_sessions, mcp_servers/
                                                   mcp_server_sessions, skills, secrets metadata, toolhost,
                                                   outbox (derived-projection work rows: refresh_mcp_catalogs,
                                                   sync_tool_active; never pruned yet)
  tools/candidates/<tl_id>/                        proposed tool manifest + entry (host-owned; 0755/0644;
                                                   authoritative artifact bytes)
  tools/active/<name>/                             derived active DB tool dirs, outbox-backed projection synced
                                                   from DB active tools + candidates (read-only for the toolhost;
                                                   removed on revoke/repair; last-good preserved on per-tool failure)
  tools/state/idempotency.json                     managed toolhost idempotency facts (started/finished/unknown;
                                                   mounted rw at /state, host-owned, never in console.db)
  skills/<name>/                                   Git-imported skill bytes (host-owned; read-only at /skills)
  skills/.disabled-<name>/                         Disabled skill bytes (hidden; skipped by the host scan)
  mcp/catalog.json, mcp/catalogs/<session>.json    global and per-session MCP catalogs (derived from DB
                                                   mcp_servers + active DB tools + limes_control)
  uploads/<upload-id>/meta.json, blob              staging before create or human-file attach (TTL, 1 h)
  files/<session>/artifacts/<artifact-id>/<relpath>  snapshot blobs of outputs/, declared and pinned files
  files/<session>/*.json.imported                  legacy metadata imported once (inert)
  human/<session>/inbox.jsonl                      the human channel (messages)
  human/<session>/files/<relpath>                  human files (0755 dirs, 0644 files, readable by
                                                   the agent at /human/files/…; mount read-only; not secret)
  human/<session>/project.md                       P1b project instructions (person-authored; read-only
                                                   at /human/project.md when the human claim is shared;
                                                   not prompt-injected; no separate refusal without the claim)
  sessions/<session>/                              the session record (meta, memory, logs, exec, human)
  workspaces/<session>/sources/<relpath>           materialized read-only upload seed
  workspaces/<session>/<repo files> + .git/         cloned Git seed (repo mode; `.git` copied to the work
                                                   copy but excluded from workspace.diff)
  ephemeral/<session>/work/                        working copy (retention-pruned; push commits from here)
  ephemeral/<session>/workspace.diff               host-written diff
```

The config dir (outside `<home>`) holds `config.json`, the console-owned **`secrets/`** store (`0600` files in a `0700` dir; local `/config/secrets`)
and optional **`git.token`** (`0600`); none of it is in the state root, DB, sources or a session.

**File facts: metadata in `console.db`, snapshot bytes in `files/`, repo bytes in the seed.** File metadata (`file_sessions`, `sources`,
`human_files`, `artifacts`, `projects`) is in `console.db`; snapshot blobs under `<home>/files/<session>/artifacts/`; a repo seed (including `.git`)
under `workspaces/<session>/` with only `url`/`ref`/`commit` in the `sources` row; `project.md` on the human channel. File-fact rows and snapshots are
host-owned (local agent `/state` read-only; K8s on the console's own `limes-console-state` PVC), while `sessions/<session>/` stays the model-writable
record. **Human-file bytes** are a separate class on the human channel (`human/<session>/files/`, read-only at `/human`, K8s `limes-human-channels`,
rows in `console.db`). The DB is `0600`; the agent cannot write it or its `-wal`/`-shm`. The console resolves the session first (its `sessions/<id>`
directory or a launch row) before serving file routes; snapshotting `outputs/` also needs `sessions/<id>`. Legacy `launches.jsonl`,
`console-audit.jsonl` and `files/<session>/{sources,artifacts}.json` are imported once and renamed `.imported`. Detail:
[architecture](architecture.md#session-files-sources-workspace-artifacts).

- **Create with files.** `POST /api/uploads` (`{name, size, sha256?}`), `PUT /api/uploads/{id}/content` (raw `application/octet-stream`, streamed in
  chunks — the one upload path that bypasses the 64 KiB JSON reader), then `POST /api/sessions` with `sources: [{"kind":"upload","upload_id":"…"}]` and
  `allow_shell: true`. The handler materializes the seed and `file_sessions` + `sources` **before** the launcher creates any container/Pod, deletes
  consumed staging on success and rolls seed/DB back on launch failure. One source mode only (mixing uploads with Git or `project_id` with `sources` is
  400). On a local host the **P2 bridge** fills the same uploads from a picked folder (**Open a folder…**); `GET /api/host` reports `{"files": <bool>,
  "host_bridge": {"url","token"}}` locally and `host_bridge: null` on K8s/remote.
- **Repository sources and Projects (P1b).** `POST /api/sessions` with `sources:[{"kind":"git","url":"https://…","ref":"…"?}]` or
  `{"project_id":"prj_…"}` clones into the seed root `<home>/workspaces/<session>/` (including `.git`, excluded from `workspace.diff`) and saves one Git
  row (`url`, `ref?`, 40-hex `commit`; `path=""`, `bytes=0`, `sha256=""`) with `file_sessions.mode="repo"` **before** launch; failure rolls the seed/row
  back. URL/ref validation, clone timeout (120 s), the 128 MiB seed cap, Projects CRUD and `project.md` are in
  [local-first](local-first.md#repository-sources-git-p1b) and [Projects](local-first.md#projects): a Project row is `{id, name, repo_url, ref?,
  instructions}` in `console.db` (`projects`), `project_id` lives in the launch record (not a DB FK), deleting a project removes only its row, and there
  is no live shared checkout.
- **Human files (P1a).** For a **running** session: two-step upload, then `POST /api/sessions/{id}/human-files` with `{"upload_id":"…"}` → `201
  {"file":{id,name,path,bytes,sha256,created_at}}` (`path` = `/human/files/<name>`); `GET /api/sessions/{id}/human-files` lists them **in insertion
  order** (`{session, files}`). Attaching writes `<human>/files/<relpath>` and the `human_files` row (`hf_<24 hex>`), consumes staging (stays for retry
  on failure before success), requires a running session (409), refuses an existing name (409), enforces shared source limits (count/total 409; bytes
  413), and on K8s needs a reachable human claim (501 when `human_claim` is missing/mismatched). No message, no source/seed/workspace change, no
  delete/rename/overwrite in P1a. Full behavior/UI: [local-first](local-first.md#human-files-in-a-running-session-humanfiles).
- **Audit actions.** `console_audit` in `console.db` is append-only (the old `console-audit.jsonl` is imported once). There are **25** actions: the
  eleven session/file actions `launch`, `stop`, `message`, `attach` (session created with sources or a repo/project), `artifact_pin`, `artifact_download`,
  `human_file`, `git_push`, `project_create`, `project_update`, `project_delete`, plus the fourteen ADR 0035 person registry actions
  `provider_create`/`update`/`delete`, `mcp_server_create`/`update`/`delete`, `skill_import`/`update`/`delete`, `secret_set`/`delete`,
  `toolhost_start`/`stop`/`restart`; each records the acting person and success, never file bytes, secret values, instructions or tokens. Registry rows
  use an empty session (a per-session provider override uses the session id); read/set/clear it with `GET,PUT /api/sessions/{id}/provider` or the session detail control.
  Schema v6 adds `detail` (JSON object): provider/MCP/skill/secret/toolhost target names or ids; `source:"discover"` for MCP discovery vs `source:"api"`
  for manual edits, `source:"default"` for `POST /provider/default`, `{"provider":name|null}` for a session override, `{"name","enabled"}` for
  `skill_update`; never a secret value. Inline credential failures and unknown secret deletes are audited false; remaining failure-path limits are in
  [limitations](limitations.md).
  `human_file` records `ok: false` for a failed attach after auth/scope; `git_push` likewise for a failed push; project create/update/delete record `ok:
  false` on a failed store step or missing id after body validation (validation refusals are not audited). Source downloads, previews, `GET
  …/human-files`, `GET/HEAD …/export/patch` and `GET /api/projects[/{id}]` are not audited. **P2 adds no audit action:** Open a folder enters through
  upload/create (`attach` on Create; staging unaudited), Save to folder reads artifacts through audited `artifact_download` (changed-file downloads
  unaudited), and bridge writes into the person's folder are host-side and **not** console audit rows ([Local host bridge](#local-host-bridge)).
- **Shell requirement.** File, repository and project sessions require `allow_shell: true` (tool-first + sources/`project_id` is 400 naming the
  grant). Consent is explicit in the UI: attaching files or choosing a repo/project never ticks **Run commands**; the person ticks it and Create stays
  blocked with a hint until then, and clearing the last source resets it to off. `git` is a console control-plane dependency; the launcher grant is
  `fsRead: true`, `fsWrite = allow_shell` ([ADR 0017](adr/0017-tool-artifacts-and-toolhost.md) update), with writes targeting the ephemeral copy, not
  the seed. Limits and API routes: [local-first](local-first.md#limits-and-environment).
- **Kubernetes prerequisite.** File sources and P1b repo seeds need **`LIMES_LAUNCHER_STATE_PVC`** set to the shared session-records claim (the
  single-node Kustomize component mounts it at `/state/workspaces` and `/state/ephemeral` alongside `/state/sessions`); the Pod's `workspace` volume
  becomes that claim with `/work` from `subPath: workspaces/<session>` (read-only). `console.db` (+`-wal`/`-shm`) and snapshots stay on the console's
  own `limes-console-state` PVC; the WAL needs a local POSIX
  filesystem (never NFS/RWX); K8s is single-node in Phase 1; multi-node needs an RWX storage class for the session-records claim (overlays use
  hostPath), while DB multi-node/HA is Phase 3 of ADR 0032. Without the claim the Pod keeps `emptyDir`, the console reports `files: false`, and uploads
  or a create with `sources` are refused 400 (`LIMES_LAUNCHER=none` keeps its 501). **Human files** need the human claim (`LIMES_LAUNCHER_HUMAN_PVC`,
  `limes-human-channels`), mounted at `/state/human` in the console and read-only at `/human` (`subPath: <session>`) in the Pod; rows stay in
  `console.db`. Without it messages and human-file attach are 501, while a project session still starts and writes `project.md` under `<home>/human/` on
  the console state root — unseen by the Pod (no separate refusal). `git` is in the console image; clone/push need remote egress and a token via a
  Secret file/env or `/config/git.token` (`0600`). Full detail: [k8s/README.md](../k8s/README.md) and [architecture](architecture.md#kubernetes).
- **Backup, deletion and visibility.** `console.db`, snapshots, seeds, the human channel and
  session records grow with sessions; **retention prunes only `ephemeral/`** — sources, repo
  seeds, snapshots, human files and project files are not pruned; staging is TTL-swept or
  `DELETE /api/uploads/{id}`. Back up `console.db` (`.backup`/`VACUUM INTO`, or stop and copy DB
  + `-wal`/`-shm`), the secret store (`<config>/secrets` locally; `limes-console-secrets` on K8s), `files/`, `skills/`, `tools/`, `workspaces/`, `human/` and `sessions/` together; on K8s: the
  console's `/state` PVC, the secret-store PVC, the human claim and the shared session-records claim. `DELETE /api/sessions/{id}` removes
  containers/Pods and keeps files and DB rows; `DELETE /api/projects/{id}` removes only the
  project row; deleting a session never deletes a pushed remote branch. A `human_files` row and
  its bytes are a pair — restore both or the row is dangling. Automated pruning of sources/artifacts/tool records is future work; P1a has no human-file delete. **Visibility:**
  single-person — the token holder can read every launch/audit row, project, Git source row, registry row,
  source, human file, `project.md` and artifact; no per-file ACLs or share links. `project.md`
  is person input, not secret to anyone who can read the home; the Git token is a separate
  console secret never displayed or stored in the DB; the secret store is protected like the DB and audit ledger. Human files are **not secret** (`0644`
  under `0755` dirs) and are untrusted model input; backups are as sensitive as session records
  and the audit ledger.

## Console state store: SQLite WAL

Since 2026-12-21 (Phase 1 of [ADR 0032](adr/0032-sqlite-wal-control-plane-store.md)) the console's structured control-plane facts live in
`<home>/console.db` (SQLite WAL), created `0600`. The person walkthrough, backup/restore, legacy import and `console.db` troubleshooting are
[local-first](local-first.md#console-state-store-sqlite-wal); the trust-domain model is
[architecture](architecture.md#storage-and-trust-domains-sqlite-wal-plus-files). Per-table schema:

| table | holds | notes |
|---|---|---|
| `launches` | launch records, newest launch per session, `request_id` idempotency, quota/retention inputs | append-only (`seq`, `ts`, `session`, `request_id`, `record_json`); `request_id` is not unique (stop copies repeat it; replay uses the newest row); `record_json` is the exact launch-record JSON |
| `console_audit` | console audit rows (`seq, ts, user, action, session, ok, detail`; v6 `detail` is the target JSON) | append-only; 25 actions: the eleven session/file actions (`launch`, `stop`, `message`, `attach`, `artifact_pin`, `artifact_download`, `human_file`, `git_push`, `project_create`, `project_update`, `project_delete`) plus `provider_create`/`update`/`delete`, `mcp_server_create`/`update`/`delete`, `skill_import`/`update`/`delete`, `secret_set`/`delete`, `toolhost_start`/`stop`/`restart`; never a secret value |
| `file_sessions`, `sources`, `artifacts` | file-facts metadata (attached sources, artifact entries) | mutable, replaced transactionally; `file_sessions.mode` is `files`/`empty`/`repo`; `sources` upload rows or one Git row (`url`/`ref`/`commit`); `artifacts.from` is `outputs`/`pinned`/`declared`; snapshot bytes are files under `files/<session>/artifacts/`; repo bytes are in the seed |
| `projects` | P1b project templates (`id`, `name`, `repo_url`, `ref`, `instructions`, `created_at`, `updated_at`) | person-authored rows; created/updated/deleted via `/api/projects`; no FK from sessions (`project_id` lives in the launch record) |
| `human_files` | human-file metadata (`id`, `session`, `name`, `bytes`, `sha256`, `created_at`; unique per session+name) | inserted per attach; bytes are on the human channel (`human/<session>/files/…`), not in the DB; no overwrite/delete in P1a |
| `tools`, `tool_builds` | ADR 0033 proposals and validated builds | `tools`: `tl_…`, name/version/description, exact manifest/sha, wasm sha/entry, requested permissions, status (`pending`/`active`/`rejected`/`revoked`), scope (`session`/`shared`), session, timestamps; one live name, one row per `(name, version)`. `tool_builds`: `tb_…`, tool, source/wasm digests, relative artifact dir, validation JSON/status (valid/invalid) |
| `capability_grants` | ADR 0033 grants | `tg_…`, tool, granted capabilities JSON, `granted_by`, `grant_kind` (`auto`/`person`; a v4→v5 migration rewrites legacy `operator` values to `person`), scope, timestamps; one unrevoked grant per tool |
| `control_events` | ADR 0033 control transitions | append-only (`seq`, `ts`, `actor`, `action`, `tool_id`, `session_id`, `detail_json`); six actions: `tool_propose_denied`, `tool_proposed`, `tool_activated`, `tool_granted`, `tool_rejected`, `tool_revoked` — separate from `console_audit` |
| `providers`, `provider_sessions` | ADR 0035 provider metadata and per-session overrides | `providers`: `name` PK, `base_url`, `style`, `api_tags_json`, `anthropic_version`, `credential_ref` → `secrets(id)` `ON DELETE RESTRICT`, `is_default` (one default via partial unique index), `enabled`, timestamps; `provider_sessions`: `session` PK, `provider` → `providers(name)` `ON DELETE CASCADE` |
| `mcp_servers`, `mcp_server_sessions` | ADR 0035 MCP server metadata, optional tools/artifact and allowlists | `mcp_servers`: `name` PK, `url`, `auth_header`, `credential_ref`, `tools_json` (array, may be `[]`), `artifact_json?`, `enabled`, timestamps; `mcp_server_sessions`: `(server, session)` PK, cascade on server delete; no row = all sessions |
| `skills` | ADR 0035 Git-imported skill metadata | `name` PK, `description`, `source` (`git`), `source_url`, `source_ref?`, `commit`, `manifest_sha256`, `enabled`, timestamps; enabled bytes under `<home>/skills/<name>/`, disabled bytes under the hidden `.disabled-<name>` (not mounted/indexed by the host) |
| `secrets` | ADR 0035 secret **metadata only** | `id` (`sec_<24 hex>`) PK, `kind`, `label`, `fingerprint` (SHA-256 of the value), timestamps; **never the value** (files under `<secrets_dir>/<id>`, `0600`) |
| `toolhost` | ADR 0035 managed-toolhost singleton | `id = 1`, `mode` (`managed`/`external`), `url`, `image`, `status`, `detail`, `updated_at` |
| `outbox` | ADR 0037 Phase 4 derived-projection work rows (schema v7; two actions: `refresh_mcp_catalogs` → `mcp/catalogs` and `sync_tool_active` → `tools/active`) | `id` AUTOINCREMENT, `created_at`, `fact_kind`/`fact_id`, `action`/`target`, `attempts`, `status` (`pending`/`done`/`failed`), bounded `last_error` (factual; may name the failed catalog/active/candidate path, never a secret/credential/value/argv), fixed `detail_json` (`{"reason":"<mutation>"}`); index `outbox_status_id(status,id)`; enqueued in the fact's own transaction for six MCP/tool/toolhost mutations — the four MCP/toolhost mutations enqueue one refresh row, `activate_tool`/`revoke_tool` enqueue two rows (refresh then sync; a failed insert rolls the fact and both rows back); open = pending+failed; every mark increments `attempts`, done clears `last_error`; **never deleted/pruned yet** |
| `meta` | migration flags (`legacy_imported`) | schema version is `PRAGMA user_version = 7` |

`console_audit` is `(seq, ts, user, action, session, ok, detail)`: schema v6 (ADR 0036) adds `detail`, a JSON object string naming the registry target (provider/MCP/skill/secret/toolhost name or id; MCP discovery `source:"discover"` vs manual `source:"api"`) and never a secret value; legacy/session rows keep `''`. `GET,HEAD /api/audit?limit=&before=` reads it newest-first (default 100, max 500, exclusive seq cursor, `next_before`), authenticated like every `/api/*` route; there is no browser Audit view yet.

On every open the console sets `journal_mode=WAL` (verified; WAL refusal is a clear error, no fallback), `synchronous=FULL`, `foreign_keys=ON`,
`busy_timeout=5000`, `wal_autocheckpoint=1000`. `launches`, `console_audit` and `control_events` reject `UPDATE`/`DELETE` via triggers;
`console.db-wal`/`-shm` live beside the DB and are part of its state. **Schema v2/v3/v4/v5/v6/v7:** v2 added `human_files` and widened `artifacts.from`
to `declared`; v3 (P1b) adds nullable `sources.url/ref/commit`, rebuilds `file_sessions` for `mode='repo'` and creates `projects` (rows copied;
imported sources get `NULL` Git columns); v4 (ADR 0033) adds `tools`, `tool_builds`, `capability_grants` and `control_events` with unique indexes,
checks and append-only triggers (existing tables untouched; tool tables start empty); v5 (ADR 0035) adds `providers`, `provider_sessions`,
`mcp_servers`, `mcp_server_sessions`, `skills`, `secrets` and `toolhost` (existing tables untouched; all seven start empty — no file-registry import);
v6 (ADR 0036) adds `console_audit.detail` (`TEXT NOT NULL DEFAULT ''`; existing rows read `''`, append-only triggers unchanged) and the audit read
API; v7 (ADR 0037 Phase 4a/4b) adds the `outbox` table/index only (existing tables, rows and triggers untouched; outbox starts empty; wave 6 adds
two action values, no table/index/migration change; never pruned yet). All steps run in one `BEGIN IMMEDIATE` runner: fresh DB ends at v7; a v1–v6 DB migrates on first open; an **older console
refuses a newer DB** (no downgrade) — back up before upgrading. The legacy importer is
unchanged (only `outputs`/`pinned` rows; never creates `declared` rows) and is covered by
[local-first](local-first.md#legacy-files-imported-once-then-imported).

**Derived-projection outbox (ADR 0037 Phase 4a/4b).** The schema-v7 `outbox` records derived-projection
work enqueued in the same SQLite transaction as the fact. **Two actions/projections are outbox-backed:**
`refresh_mcp_catalogs` (`target="mcp/catalogs"`) and `sync_tool_active` (`target="tools/active"`; wave 6). The four MCP/toolhost mutations
(`upsert_mcp_server`, `delete_mcp_server` only when a row was actually deleted, `set_mcp_server_allowlist`,
`save_toolhost`) enqueue one `refresh_mcp_catalogs` row each; `activate_tool` and `revoke_tool` enqueue
**two rows each in one transaction** — `refresh_mcp_catalogs` first (lower id), then `sync_tool_active`,
same `created_at`/reason (`activate_tool`/`revoke_tool`), `fact_kind="tool"`, `fact_id`=tool id. Only these two actions are produced; arbitrary/unknown
action rows exist only as manually seeded DB rows/tests. Upserts, allowlist re-sets and toolhost saves enqueue **conservatively**
even when the stored values are unchanged (materialization is idempotent, and deleted-catalog repair relies
on the row); a missing delete or a rolled-back DB transaction enqueues nothing; a failed insert of either row rolls the tool/grant/revocation and both rows
back; server-level compensation around a failed request can leave a pending refresh row from an intermediate write when the net stored
state is unchanged (harmless and idempotent). **Other cross-store projections are not outbox-backed:** file
seeds/uploads/workspaces/snapshot blobs, human files, Git seeds and skills staging/index still use
explicit-boundary materialization + rollback-on-known-error without outbox rows. For tool active dirs,
DB active tool rows decide the desired set and candidates are authority for artifact bytes; the active
dirs are derived/non-authoritative. **Revoke is DB-first:** `repo.revoke_tool` commits (tool+grant revoked
and both outbox rows) before the active directory is touched; a DB failure leaves the active dir untouched
and returns `500`; a committed revoke whose sync fails warns, keeps the DB fact revoked, still removes the
tool from the catalog, leaves a `sync_tool_active` row failed and returns `200` — repaired at the next
startup boundary or the person-triggered reconcile. The old pre-DB `remove_active_tool` gap ("active dir
removed before DB revoke") is therefore replaced by DB-first + visible repair, **not** by an atomic
filesystem transaction: if removal keeps failing, a stale revoked directory can remain on disk and a
hot-reloading toolhost may still serve it until a boundary/reconcile succeeds (the catalog no longer
advertises it; `GET /api/outbox` shows the failed fact; a person can retry). The pre-existing toolhost
start/stop-before-row gap remains and is **not** covered by the outbox. There is **no background loop and
no automatic reconciler**: startup explicit boundaries sync the active dirs (before the existing lazy
toolhost rule) and materialize the catalogs, and may resolve open rows for both actions (below); the
person triggers `POST /api/outbox/reconcile`, and the next explicit boundary retries failed rows. Nothing
here retries a task, tool call, LLM request or session.

- **Inspect unresolved rows (person token only).**
  `curl -s -H "Authorization: Bearer $LIMES_CONSOLE_TOKEN" http://<console>/api/outbox` lists the *open*
  set (pending + failed), newest first, with `summary:{pending,failed,done}`, `status`, `limit` and
  `rows:[{id,created_at,fact_kind,fact_id,action,target,attempts,status,last_error,detail}]`; it defaults
  to `status=open`, `limit=50`, clamps the limit to 200, and accepts `status=open|pending|failed|done|all`
  (400 otherwise). `detail` is `{"reason":"<mutation>"}`; `last_error` is bounded factual failure text
  (≤1000 code units) that may name the failed catalog, active-directory or candidate path and never holds a secret/credential/value/argv.
  Read-only: it records no audit row, repairs nothing and has no model route. For a read-only SQL view:
  `sqlite3 <home>/console.db "SELECT id,fact_kind,fact_id,status,attempts,last_error FROM outbox WHERE status!='done' ORDER BY id"`.
- **Trigger reconciliation.** `curl -s -X POST -H "Authorization: Bearer $LIMES_CONSOLE_TOKEN" http://<console>/api/outbox/reconcile`
  drains up to 20 open rows (`limit` default 20, clamped to 100, 400 invalid) in `id` order, groups by
  action (the handler key; `target`/`fact_kind` are not part of it), and runs each group's handler at most
  once per batch in first-appearance action order (rows within a group are id order): `refresh_mcp_catalogs` loads the effective control and
  materializes the derived MCP catalogs; `sync_tool_active` loads the DB active tools and syncs the
  derived active directories (no DB fact/grant/toolhost/session writes — only that group's outbox
  marks — no toolhost start/stop, no audit, no journal/checkpoint).
  Rows are marked done/failed by **only that group's ids** with the factual error; unknown actions fail
  with `no reconciler handler for outbox action "<action>"`. The response
  is `200` facts `{processed, done, failed, summary, results:[{id,action,fact_kind,fact_id,status,last_error}]}`
  even when rows failed; only **outbox-table** read/mark (and summary/outbox-list) errors are `500` — an
  effective-control/registry load failure, active-tool load/sync failure, catalog write failure or unknown action is recorded as a failed
  fact with `200`. A clean second pass returns `processed:0` (idempotent for the produced actions). Neither
  route adds an audit row (the 25 actions are unchanged) or changes DB facts (MCP servers, allowlists,
  tools, grants, toolhost rows, secrets, sessions), enablement, policy or launches.
- **Unknown actions and the handler key.** The console enqueues only `refresh_mcp_catalogs` (target `mcp/catalogs`) and `sync_tool_active` (target `tools/active`); arbitrary/unknown action rows exist only as manually seeded DB rows/tests (an older wave-5 v7 console sees a wave-6 `sync_tool_active` row as an unknown action failed fact and does not maintain active dirs). An unknown action is marked failed with the factual error and remains failed; later reconcile passes
  retry it, and there is no head-of-line guarantee for manually seeded unknown rows.
- **Startup explicit boundaries and warning.** `initialize_registries` runs the tool active-directory
  explicit boundary **first** (`refresh_tool_active_dirs`, self-locking `tool_active_lock`): it repairs missing/stale active dirs for
  DB-active tools and removes orphans/hidden entries before the existing lazy-start/refresh check;
  resolves open `sync_tool_active` rows (a failed sync marks them failed; a later startup with the blocker
  gone syncs and marks them done); warns on failure marks; and never starts/stops a toolhost or calls the
  reconcile API. The existing managed-toolhost lazy-start/refresh block then runs on the synced directory
  (if active dirs remain nonempty on the socket backend, the existing lazy rule may start the managed
  toolhost; sync itself does not; external override/Noop unaffected); **a failed startup sync does not block
  this lazy rule**, so stale/inaccessible dirs may still keep or start the toolhost. Then provider reload, and the
  existing startup MCP refresh — the other explicit boundary: a new process starts with no signature, so
  startup materializes the derived catalogs (idempotent host-owned writes) and, on success, resolves open
  `refresh_mcp_catalogs` rows; a failed write marks them failed, and a later startup with the blocker gone
  materializes and marks them done (attempts increments; pinned by the restart test). The signature
  advances only after a successful materialization. The global and per-session writes are both attempted
  and their errors joined, so a partial failure can leave one new catalog file; catalogs are
  non-authoritative and there is no atomic rollback across catalog files — the signature stays old and rows
  stay failed, and the next explicit boundary or person-triggered reconcile repairs them. Finally
  `report_outbox_startup` prints `N derived-projection outbox row(s) need reconciliation (pending P,
  failed F); POST /api/outbox/reconcile retries host-owned projection writes (MCP catalogs, tool active
  dirs)` when pending+failed > 0 (e.g. the blocker persists, or an unknown action remains); the startup
  explicit boundaries may already have resolved rows before this report reads the summary. It never calls
  `POST /api/outbox/reconcile`, and never retries a task, tool call, LLM request or session. A fresh home
  records one `toolhost` row at startup (`save_toolhost`), which startup refresh materializes and marks
  done — the baseline is one `done` row — and creates no `tools/`/`tools/active` directories.
- **Incident: tool revoke returned 200 but a `sync_tool_active` row is failed.** The DB revoke is
  authoritative and the catalog no longer advertises the tool (when its refresh succeeded); the active directory may still exist
  (stale-dir residual risk) and a hot-reloading toolhost may still serve it. Inspect
  `GET /api/outbox` (or the SQL query above), fix the cause (e.g. an unwritable/blocked active root,
  symlinked root), then trigger `POST /api/outbox/reconcile` or restart the console so the startup
  explicit boundary re-syncs `<home>/tools/active/` and marks the row done. If removal keeps failing,
  startup sync also fails and the existing lazy rule may still start/keep a toolhost over the stale
  dir — fix the cause first; nothing auto-retries. A failed revoke request that never committed is a
  `500` and leaves the active dir untouched. Grant/activation incidents follow the same model: a failed
  DB activation is rolled back from the DB active set (other active tools preserved, pending orphan
  removed), never by blind name removal; a concurrent second grant returns `409` and leaves one winner.
  Related residuals: last-good active bytes may still be served while a candidate read fails; `lstat`
  errors other than not-found are treated as `Unknown`/absent (EACCES/EIO edge); candidate read is
  lstat-then-read (TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing); there is no
  cross-process lock (one console process per home).
- **Backup and migration.** Outbox rows live in `console.db` (schema v7 unchanged since wave 4 — wave 6 adds action values only) and need no separate backup
  item: back them up/restore them with the DB (`v6→v7` only adds the table/index; rows/triggers
  preserved; older console refuses v7; an older wave-5 v7 console treats `sync_tool_active` as unknown failed fact). Rows are **never deleted/pruned** yet — `done` rows
  accumulate, and there is no outbox retention; deleting `console.db` discards them with the rest of the
  DB. `GET /api/outbox` and the reconciler are the only console interfaces (plus read-only SQLite).
  Backups are unchanged by wave 6: `tools/candidates/` and `tools/active/` may be backed up as before, and
  active dirs regenerate from DB active tools + candidates at the next explicit boundary, startup sync or
  person-triggered reconcile (restoring a DB without its active dirs leaves the desired set derivable and
  open outbox rows to reconcile, not lost facts).
- **Freehand.** Outbox/reconciler is host-owned storage maintenance only: `pending`/`failed`/`done`,
  `attempts`, `served` and bounded `last_error` are facts with no advice, ranking, auto-resolution or retry
  classification; the reconciler writes only the derived MCP catalogs and syncs the derived tool active
  directories (never authority — the gateway lease/policy stays authoritative; DB active rows decide the
  desired set; candidates are authority for artifact bytes), never changes DB facts/grants/enablement/policy/sessions/toolhost
  state/launches, never starts/stops a toolhost, never reads the journal/checkpoint, and never retries tasks,
  tool calls, LLM requests or sessions. There is no background loop, automatic reconciler or UI panel;
  startup may run the explicit-boundary active-dir sync and catalog refresh and resolve open rows, and the
  existing lazy rule may then start the managed toolhost (a failed startup sync does not block it). Revoke is DB-first; active-dir
  mutations/syncs serialize on the process-local `tool_active_lock` (one console process per home; no cross-process lock);
  a candidate manifest `name` must equal the desired active name (mismatch is a per-tool error, last-good preserved); failed DB
  activation rolls back from the DB active set (other active tools preserved, pending orphan removed); last-good active dirs are
  preserved on per-tool failure and missing/invalid candidates are failed facts; last-good bytes can still be served while a
  candidate read fails, `lstat` non-not-found errors are treated as `Unknown`/absent (EACCES/EIO edge), candidate read is
  lstat-then-read (TOCTOU), and the toolhost scans hidden/symlinked entries (pre-existing); the model cannot write the
  tool store or edit grants and gets no outbox route, prompt, tool or capability; no outbox row or `last_error` is exposed through a
  model route, prompt, tool, capability or catalog. The outbox API is person-token only and adds no new
  mount: locally the agent gets `<home>` read-only at `/state`; `console.db` is `0600` on that bind, so
  its readability follows the existing uid/permissions and mount boundary (ADR 0032), not an
  outbox-specific gate. `last_error` holds no secret/credential/value/argv; it may name the failed catalog,
  active-directory or candidate path and is visible only to the person-token API and the console log. Details:
  [mcp.md](mcp.md#derived-projections-outbox-and-reconciler-adr-0037-phase-4a4b),
  [ADR 0037](adr/0037-durable-and-sqlite-layers.md#update--2026-12-28-wave-6-phase-4b--tool-active-directory-outbox-projection-db-first-revoke-startup-sync).

**What stays a file:** `sessions/<id>/` records (including `journal.jsonl`/`checkpoints/`), `audit/usage.jsonl` (gateway ledger), `memory/transcript.json`, the human channel (`inbox.jsonl`,
`files/`, `project.md`), `workspaces/` seeds (including `.git`), `ephemeral/`, snapshot blobs, `tools/candidates/` + `tools/active/` + `tools/state/` (managed-toolhost idempotency facts; candidates are authoritative artifact bytes, active dirs are a derived outbox-backed projection (`sync_tool_active`), and both are written only by `console/durable/tools.mbt`), imported skill
bytes under `skills/`, pushed remote branches, MCP catalogs, the console **secret store** (`<secrets_dir>/<sec_…>`; written/deleted only by `console/durable/secrets.mbt`), config/keys (`config.json`,
`git.token`), and (P2, local only) transient `host-bridge.json` (not part of a backup). Tool proposals/builds/grants/control events and the person
registries and the outbox are DB rows (v7); no secret value, provider key or Git token enters the DB. `human_files` rows are in the DB but bytes are on the human channel (K8s `limes-human-channels`, read-only at `/human`). Full path map:
[local-first](local-first.md#data-sessions-and-stopping).

**Ownership and security.** `console/db` is the only SQLite caller; it reaches SQLite through `moonbit-community/sqlite3@0.2.5`
(Apache-2.0, SQLite 3.49.1, native+wasm, transitive `moonbitlang/async` 0.22.7/0.22.11), statically linked, and owns the schema, migrations and
one-time legacy importer. Control-plane persistence goes through `console/repo` (ADR 0037 Phase 3): `console/server` and `console/launcher`
call `@repo` and have **0** direct `@db` references (was 131/28); `@db` appears only in `console/db` and `console/repo`. `console/server` writes no
files and no launch/file-fact rows directly — its DB writes are project rows (`/api/projects`), tool/build/grant/control-event rows
(`/api/tool-proposals`, `/mcp`) and person registry rows (`/api/providers`, `/api/mcp-servers`, `/api/secrets`, `/api/skills`, `/api/toolhost`)
through `console/repo` → `console/db`, with tool artifact files + manifest validation and the derived tool active-dir projection (wave 6 `sync_active_tools`) written by
`console/durable/tools.mbt`, secret bytes by `console/durable/secrets.mbt`, skill bytes by
`console/launcher/skills.mbt`, the retention sweep and derived MCP catalogs by
`console/durable/{retention,mcp_catalog}.mbt`, and the managed toolhost container by
`console/launcher/toolhost.mbt`. `console/core` production code imports no `console/db` and does
no filesystem I/O: it owns domain records (`ProviderRecord`/`McpServerRecord`/`ActiveToolRecord`),
the pure quota sum and secret-id validation, an audit sink port installed by the server
(`repo.audit_sink()`), and the `McpCatalogSink`/`SecretReadPort` ports installed by
`console/server`'s `build_state`; the same append-only `console_audit` rows (detail included) are
still written through `console/db`, catalog file I/O and the full secret store (read/health +
write/delete) and the tool artifact store live in `console/durable` (which imports no core, repo
or DB and spawns nothing), and `console/server/registries.mbt` calls `@durable` for secret
write/delete/`is_secret_id` while `tool_control.mbt`/`mcp_registry.mbt` call `@durable` for the
tool store/`tools_active_nonempty` and (wave 6) `read_tool_candidate_artifact`/`sync_active_tools`. The
toolhost reads `<home>/tools/active` (a derived, outbox-backed projection) and its own state under `<home>/tools/state/idempotency.json`, writes only that state, and never reads or writes `console.db`. The DB
is host-owned and outside the agent's write reach (local `/state` read-only; on K8s on the console's own PVC); it is not encrypted and has no per-user
ACLs — the token holder can read every row, and backups must be protected like session records and the audit ledger. `DELETE`/stop/rollback errors and
warnings name `<home>/console.db` where they used to name `launches.jsonl`.

**Durable-fact read model.** `console/durable` (ADR 0037 Phase 2) reads `<home>/sessions/<id>/journal.jsonl`, `checkpoints/latest.json` and
`memory/transcript.json` read-only and serves `GET /api/sessions/{id}/journal` (GET-only; `405 Allow: GET` for other verbs; auth before
404/405; malformed id 400; the same 404 as `/events`; launch-only record 200 `available:false`; body `{session, available, events, summary,
checkpoint, warnings}`). The newest 200 valid events are returned (`events_truncated` when bounded); the summary and checkpoint cover the whole
journal. The hash chain is `verified`/`broken`/`absent`/`unreadable`; a checkpoint is `verified` (a lagging checkpoint with a matching digest
stays verified with `events_after_checkpoint`), `stale` (digest mismatch or `journalSeq` ahead of the journal), `missing` or `invalid`. The
route writes nothing, repairs nothing, records no audit row and returns no token; `unknown` starts and stale checkpoints are facts, never
advice or a retry signal. There is no browser view for the facts yet. The same package also
holds the Phase 3/5 file adapters — `retention.mbt` (ephemeral-only sweep), `usage_ledger.mbt`
(usage-ledger read; core keeps the pure sum), `mcp_catalog.mbt` (catalog writes through core's
`McpCatalogSink`), `secrets.mbt` (the sole console secret store: read/health through core's
`SecretReadPort` plus wave-5 write/delete from the person-authenticated registry API; async
`@afs`) and `tools.mbt` (wave-5 model-proposed tool artifact validation + candidates/active
store; wave-6 `read_tool_candidate_artifact` and `sync_active_tools` for the active-dir outbox
projection; async `@afs`; explicit validated boundaries only) — while the journal/checkpoint/transcript
read model remains read-only; the `console/durable` package imports no core or repo, does no DB
work and spawns nothing in production.

**Storage layers and remaining debt (ADR 0037).** [ADR 0037](adr/0037-durable-and-sqlite-layers.md) sets the **target** layering
(interfaces → core/ports → durable adapter `console/durable`, repository layer `console/repo`, SQLite adapter `console/db`, runtime adapter
`console/launcher`) and one writer per fact; core now holds three composition-installed ports
(`ConsoleAuditSink`, `McpCatalogSink`, `SecretReadPort`) and does no filesystem I/O, while `console/server` calls `console/repo`/`console/durable` and `console/launcher` calls `console/repo`
directly (target vs implemented diagram in [architecture](architecture.md#storage-layers-durable-facts-and-the-sqlite-control-plane)). The matrix is in
[architecture](architecture.md#storage-layers-durable-facts-and-the-sqlite-control-plane). Implemented: Phase 1 (core off `@db` with domain
records + audit sink port; console continuation via host `--resume`; managed toolhost `tools/state` mount); Phase 2 read model
(`console/durable` + read-only `GET /api/sessions/{id}/journal`, described above); Phase 3 repository layer (`console/repo`; server/launcher
direct `@db` **0/0**, `@db` only in `console/db` and `console/repo`) and core filesystem closure (production core filesystem-free;
retention, usage-ledger read, MCP catalog writes, the full secret store and the tool artifact store in `console/durable` behind core
ports or at explicit boundaries; the layer gate's **7** `ok` lines / **94** production files / 8 manifests add core's no-`@fs` rule;
wave 4 added the three outbox files `console/db/outbox.mbt`, `console/repo/outbox.mbt`, `console/server/outbox.mbt`; wave 5 removes
`console/launcher/{secrets,tools}.mbt` and adds `console/durable/tools.mbt`, net −1; wave 6 adds no file). The security gate
`scripts/check-console-security.sh` scans both `@fs.` and `@afs.` writes and allows durable writes only in
`console/durable/{retention,mcp_catalog,secrets,tools}.mbt` (beyond launcher/session/src/db). **Phase 2a (2026-12-28, wave 5):**
the console secret store (`secrets.mbt`, sole value owner; async `@afs`) and the tool artifact store (`tools.mbt`; manifest
validation + candidates/active; async `@afs`) moved out of `console/launcher`; server `registries.mbt` calls `@durable` for secret
write/delete/`is_secret_id` and `tool_control.mbt`/`mcp_registry.mbt` call `@durable` for the tool store/`tools_active_nonempty`;
launcher imports durable test-only and keeps no secret-store/tool-artifact module; no schema/API/route/audit/WIT change; 10 tests
move (launcher 146, durable 37; MoonBit 831 unchanged at wave 5; the later Windows-safe test
port adds 2 launcher skill-symlink tests → launcher 148 / MoonBit 833). **Freehand (secret store + tool artifacts):** durable is the only
production secret-value reader/writer (writes only from the person-authenticated registry API; reads only through core's
`SecretReadPort` for leases and person-triggered discovery; values never in DB/audit/logs/argv/catalog/errors; the stable
missing/invalid-id/symlink/non-regular/no-dir errors omit the secret-file path, while some underlying `x/fs` errors may include the
operation path and secret-directory setup errors quote `<secrets_dir>`; the model can't call
it; no new route); tool candidates/active are host-owned derived files written only at explicit validated proposal/activation/revoke
boundaries (the model cannot write the store; the toolhost reads `active/` read-only; no auto-capture/auto-grant/auto-activation
change; validation/digest/size/symlink checks are environment facts; capability policy/grants stay server/core; at wave 5 active dirs were not outbox-backed — **wave 6 adds the `sync_tool_active` projection** below). **Phase 4 first vertical slice (2026-12-27, wave 4; superseded on the projection list by wave 6 below):** schema **v7** adds the
`outbox` table and the explicit, person-triggered reconciler for **derived MCP catalog projections only**: same-transaction enqueue for the
six MCP/tool/toolhost mutations, forced idempotent materialization when the signature changed **or** an open row exists,
`GET,HEAD /api/outbox` facts, `POST /api/outbox/reconcile` (bounded, idempotent for the produced action, `200` facts, `500` only
outbox-table read/mark/summary errors; an effective-control/registry load failure, catalog write failure or unknown action is a failed
fact with `200`), and a startup explicit boundary that materializes the catalogs and may resolve open refresh rows, then warns about
remaining pending/failed rows (no background loop or automatic reconciler; rows never pruned). Outbox/reconciler is host-owned storage
maintenance, not policy: no outbox row or `last_error` is exposed through a model route, prompt, tool, capability or catalog; the outbox
API is person-token only and adds no new mount; locally `console.db` under `/state` is read-only and `0600`, so readability follows the
existing uid/permissions and mount boundary (ADR 0032); `last_error` is bounded factual text with no secret/credential/value/argv, may
name the failed catalog path and is visible only through the person-token API/console log; the reconciler changes no DB facts,
grants, enablement, policy, sessions, toolhost state or launches, never starts a toolhost, never reads the journal/checkpoint, and never
retries a task/tool/LLM/session call. `console/db` enqueues conservatively for upserts/allowlist re-sets/toolhost saves even when values
are unchanged; a missing delete or rolled-back transaction enqueues nothing; a failed server request can leave a pending row from an
intermediate write (resolved at the next boundary); global/session catalog writes are both attempted and joined, so a partial failure may
leave one new file — catalogs are non-authoritative and the signature/rows stay failed until repaired. **Phase 4b (2026-12-28, wave 6):** the second outbox-backed projection is the derived tool active directories (`<home>/tools/active/`; `sync_tool_active`, target `tools/active`; schema stays **v7**, no table/index/migration change; new constants in `console/db` and `console/repo`). `activate_tool` and `revoke_tool` enqueue **two rows each in one transaction** — `refresh_mcp_catalogs` first (lower id), then `sync_tool_active`, same `created_at`/reason; failure of either insert rolls the tool/grant/revocation and both rows back; the other four mutations still enqueue one refresh row; a missing/failed/rolled-back mutation enqueues nothing. `console/durable/tools.mbt` adds validated candidate read (`read_tool_candidate_artifact`; operator grant uses it instead of the server's direct `@fs` reader) and `sync_active_tools` (full idempotent sync: validate names and duplicate names/ids up front — tool-id format is checked when its candidate is read; remove non-desired entries first including stale/orphan/hidden `.tmp-*`/`.old-*`, unlinking symlinks without following; materialize desired tools from candidates atomically `0755`/`0644`, **requiring each candidate manifest `name` to equal the desired active name** — a mismatch is a per-tool error with the last-good dir preserved and other tools proceeding; join per-tool failures as `could not materialize active tool "name": ...`; preserve last-good active dirs; refuse symlinked/non-directory roots; empty specs create no `tools/`/`active` dirs; no DB/toolhost/policy/candidate deletion). `console/server/mcp_registry.mbt` adds `load_active_tool_specs`/`sync_tool_active_dirs`/`refresh_tool_active_dirs` and the package-level **process-local** `@async.Mutex` `tool_active_lock`; `tool_control.mbt` runs grant, auto activation and revoke in locked critical sections (the lock is acquired **before** the pending/live status check and held across candidate read/pre-materialize, the DB commit with its two rows, and the active-dir sync + `sync_tool_active` marks; a concurrent second grant observes the committed state — one `200`, one `409`), runs the sync after committed activation/auto-activation (warn/failed fact on failure, never a post-commit `500`) and **revokes DB-first** (DB failure leaves the dir untouched and returns `500`; committed revoke with sync failure returns `200`, DB revoked, the catalog still removes the tool when its refresh succeeds, failed `sync_tool_active` row retried at startup/reconcile; a sync failure never becomes a post-commit `500`, while a control-event/DB-read failure after commit can still be a `500`; the old pre-DB `remove_active_tool` is gone). A failed DB activation is rolled back by a **DB-derived active-dir refresh** (not a blind remove-by-name): the pending tool's pre-materialized directory is removed as an orphan while every other active tool's directory is preserved/rebuilt. `outbox.mbt` handles `sync_tool_active` (load active tools → durable sync → mark only the group's ids, with the load+sync+mark sequence under `tool_active_lock`; load/sync failure is a `200` failed fact; only outbox-table read/mark/summary errors are `500`; both actions at most once per batch; unknown actions still failed factually; no DB facts/grants/toolhost/audit/journal changes, no toolhost start/stop). Startup runs `refresh_tool_active_dirs` (self-locking) **before** the existing lazy-start/refresh check (repairing DB-active dirs and removing orphans first; the existing lazy rule may then start the managed toolhost when active dirs remain nonempty; sync itself never starts/stops), then provider reload, catalog refresh and the startup report; fresh-home baseline stays one done `toolhost` row and no `tools/`/`tools/active` dirs; warning text now ends `retries host-owned projection writes (MCP catalogs, tool active dirs)`. **Compatibility:** no schema bump, so no DB downgrade is needed for compatibility — an older wave-5 v7 console opens the same DB, but treats `sync_tool_active` as an unknown action failed fact and does not maintain active dirs (no data loss; keep the pre-upgrade backup). **Concurrency scope:** the mutex is process-local, one console process per home; there is **no cross-process lock** (single replica, ADR 0032). **Residual risks:** a persistently failing revoke active-dir removal can leave a stale directory a hot-reloading toolhost may still serve until a boundary/reconcile succeeds (catalog no longer advertises it; failed fact visible; a person can retry); last-good active bytes for a DB-active tool can still be served while its candidate read fails until repair; `lstat` errors other than not-found are treated as `Unknown`/absent (host-FS EACCES/EIO edge; a sync could mark done with inaccessible remnants); a failed startup sync does not block the lazy toolhost rule (stale dirs may keep/start it); candidate read is lstat-then-read (host-tamper TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing). **Not implemented / debt:** other cross-store projections still have no outbox row (file seeds/uploads/workspaces/snapshot blobs, human files, Git seeds, skills bytes/enable state) and still use explicit-boundary materialization + rollback-on-known-error; the pre-existing toolhost start/stop-before-row gap remains (toolhost start/stop acts before persisting the row); there is no outbox
pruning/retention, no UI panel for outbox/reconciler (API, startup explicit boundary + warning only) and no background loop/automatic reconciler. The
**remaining main** file/blob store (`files.mbt`, `human_files.mbt`, `artifact_manifest.mbt`, `git.mbt`, `skills.mbt`) and
toolhost lifecycle still live in `console/launcher` (Phase 2 is not complete) and there is no journal UI; tool manifest validation
moved to durable rather than core (core policy/validation target debt); the target repository/runtime/durable ports for the
remaining file/store operations and the Postgres seam remain Phase 3/ADR 0032; nothing auto-adopts, auto-repairs, auto-retries or
auto-resumes, and `unknown` stays unknown. Catalog writes, active-dir sync and retention are explicit-boundary durable maintenance (catalogs/active dirs also
driven by open outbox rows and the person-triggered reconciler), not policy/advice/automatic retry; the durable secret store is the
sole production value reader/writer (writes only from the person-authenticated registry API, reads only through core's
`SecretReadPort`/discovery) and never logs, stores values in DB or passes them in argv; nothing writes the journal/checkpoint.
Console continuation is person-triggered only;
no auto-resume/retry/replay; a missing-journal legacy session runs the new task and states that no journal exists; empty `--resume` with no
journal still errors. `session.db`/`usage.db` (ADR 0032 Phase 2) and Postgres (Phase 3) remain separate.

**Backup and restore** ([local-first](local-first.md#backup-and-restore)): online `.backup`/`VACUUM INTO`, or stop and copy DB + `-wal`/`-shm`
together; restore stopped at `<home>/console.db`. Keep snapshots, `tools/candidates/` (authoritative artifact bytes) + `tools/active/` (derived outbox-backed projection; no automatic rematerialization outside the explicit boundaries/startup/reconcile; restore it or let the next boundary sync it from DB active tools + candidates) + `tools/state/` (managed-toolhost idempotency facts; restore with `tools/`), imported skills (`skills/`), **the secret store
(`<config>/secrets`; written/deleted only by `console/durable/secrets.mbt`)** and the matching DB, seeds, the human channel and session records in the same backup set; `human_files` rows and human bytes must
be restored together. Schema-v7 `outbox` rows are part of `console.db` and need no separate backup item; derived MCP catalogs and active dirs regenerate at the next
explicit boundary, startup sync, or person-triggered reconcile (restoring a DB without its catalogs/active dirs leaves open outbox rows to reconcile, not lost facts). The backup set is unchanged by wave 6. Rows are
never pruned yet, so the `outbox` table grows with mutations until outbox retention is built. The journal/checkpoint/transcript facts served by `GET /api/sessions/{id}/journal` are the existing `sessions/<id>/` files
(the read model is read-only and adds no backup item); a restored session missing them reads as `available:false`/warnings. A DB restored without the
secret store leaves providers/MCP servers without credentials (clear lease failure, not silent loss). On K8s: `console.db`,
snapshots, `tools/` and catalogs on `limes-console-state`; human bytes/`project.md` on `limes-human-channels`; repo seeds/session records on the
shared claim. Pushed branches live in the remote; `git.token` is a separate secret.

**Retention, quotas and deletion.** Quotas and retention inputs come from `launches`; the audit view from `console_audit`. The **Retention** view shows the report (`GET /api/retention`) and runs the two-step confirmed prune (`POST /api/retention/prune`); the same endpoints are the automation path. The sweep lives in `console/durable/retention.mbt` (startup/timer from `console/src` and the API handlers). Retention prunes only
`ephemeral/`. `DELETE /api/sessions/{id}` removes containers/Pods and keeps files and DB rows; `DELETE /api/projects/{id}` removes only the project
row; staging is TTL-swept; sources, repo seeds, artifacts and human files are not pruned. Tool proposals/builds/grants/control events are not pruned
in Phase 1 (reject/revoke keeps rows and candidate artifacts; revoke is DB-first and removes the active directory through the derived sync, with the stale-dir residual risk above); quotas cap 200 live and 64 pending. Schema-v7
outbox rows are likewise **never deleted/pruned** yet (no outbox retention; `done` rows accumulate). Automated DB
pruning is future; P1a has no human-file delete.

**Kubernetes and Windows/Kiri.** K8s: DB (+`-wal`/`-shm`) on the console's own `/state` PVC, not the shared session-records claim (which carries
`sessions/`, `workspaces/` incl. repo seeds and `ephemeral/`); the human claim carries `inbox.jsonl`, human files and `project.md` when configured
(without it a project session still starts and writes `project.md` under the console state root, unseen by the Pod — no separate refusal). WAL needs a
local POSIX filesystem (never NFS/SMB/RWX); K8s single-node in Phase 1, multi-node/HA is Phase 3 (Postgres). On Windows/Kiri the state root must be a
WSL ext4/Kiri volume, not DrvFs; WAL refusal is a clear startup error. The P2 bridge runs on local host entries only; K8s/remote have `host_bridge:
null` and no bridge manifest/env/volume.

## Harnesses: what a run may load, and what it records

A session tree runs one loop per agent, chosen by whoever delegated. The person decides *which* loops exist, never which one is used:

| variable | what it does | default |
|---|---|---|
| `LIMES_AGENT_COMPONENT` | the component the run itself starts with | `build/components/limes-agent.component.wasm` |
| `LIMES_HARNESS_NAME` | the name that component is offered under | `minimal` |
| `LIMES_HARNESSES` | extra harnesses, `name=path` separated by commas | none |

```bash
# one run, two loops: the model may delegate a subtask to `plan`
LIMES_HARNESSES="plan=$PWD/build/components/limes-harness-plan.component.wasm" \
  limes run --allow-subagents "migrate the config loader; split it if that helps"
```

A malformed list is a startup error, not a silently smaller set. `limes doctor` prints what a run offers and what it was started with:

```
component: build/components/limes-agent.component.wasm
  sha256:  bdf3545a…
harnesses: minimal, plan (default: minimal)
```

An `agent` task must name one of those names; a missing/unknown name is a refused turn listing the set, and a `shell` task may not name one. The
choice is recorded three times: `meta.json` (`harness`, `component_sha256`), the task ledger (`log/tasks/index.jsonl`, one `harness` per delegated
task), and the console session detail (`harness` plus `subtasks`). Recorded is not pinned — only `LIMES_AGENT_SHA256` pins the run's own component,
and the set is a launch-time list of files, not a registry. The image ships both components (`/opt/limes/limes-agent.component.wasm`,
`limes-harness-plan.component.wasm`), so a container deployment opts in with `-e LIMES_HARNESSES=plan=/opt/limes/limes-harness-plan.component.wasm`.

## Commands

```
limes run [--session <id>] [--task-file <f>] [--allow-subagents] [--resume]
           [--ephemeral [--apply]] <task>               run one session (--resume with no task:
                                                       recovery briefing; --resume <task>: briefing
                                                       + new task, no auto-retry; --ephemeral works
                                                       in a copy and returns a diff; --apply writes it)
limes sessions [--json]                                list sessions
limes show <id>                                        a session's record and result
limes journal <id> [--json] [--summary]                durable journal facts / derived read model
limes ship <id> [file]                                 bundle a session for another node
limes adopt <file>                                     unpack and verify a bundle
limes models                                           what the endpoint offers (context, price)
limes watch [<id>] [--json]                            follow a session's timeline and live command output
limes say <id> <text> [--request-id KEY]               append a line to the human channel (KEY makes a retry a no-op)
limes stop <id>                                        stop the command in flight
limes prompt [--allow-subagents]                       the model-facing prompt
limes version                                          driver and component versions
limes doctor                                           what this process can do
limes kernel prompt|version|step …                      the kernel test fixture

limes-console setup|start|down|bridge|serve|version        host bootstrap + env-driven console
                                                       flags, config, mounts: [local-first](local-first.md#commands-and-flags)

limes-toolhost serve <manifest...> --listen 127.0.0.1:PORT   serve tool artifact(s) as HTTP MCP
limes-toolhost mcp <manifest...>                        serve tool artifact(s) over stdio MCP
limes-toolhost run <manifest>                           run one artifact once (JSON on stdin)
limes-toolhost register <manifest...> --url <url> [--registry <file>] [--server <name>]
                          [--session <id>]... [--visibility shared|session] [--print]
                                                        verify manifests; print/write a server entry
                                                        (legacy helper; not a console input)
limes-forge build|test|inspect <tool-dir>               build/digest/test a MoonBit tool artifact
```

`limes` is the runtime; `limes-console` is the MoonBit control plane on MoonBack (`console/`), `limes-audit` verifies chained files, `limes-mcp` is
the model's tool client. The Rust `limes-session` reader serves the CLI and `limes watch`; the console reads through `console/session`.
Endpoints/launchers: [console/README.md](../console/README.md); `setup`/`start`/`down` flags, config, mounts and troubleshooting:
[local-first](local-first.md). The console owns provider management/leases; its token is generated by the host entry at `start`/`up`, passed in the
container env, printed once and never written to disk by the console.

`run` takes one task. Several tasks are several processes:

```bash
limes run "task A" & limes run "task B" & wait
```

Environment, grouped by what it changes. Anything unset keeps the value in the last column.

| variable(s) | what it changes | default |
|---|---|---|
| `LIMES_HOME` | where sessions live; the shipped manifests set `/state`; Linux `start` refuses `$HOME` itself, `/`, `/root` and `/tmp` as the state home | `~/.limes` (`%USERPROFILE%\.limes` on Windows) |
| `LIMES_WORKDIR` | the session workdir; each local command sees its actual absolute directory in `$LIMES_WORKDIR` (and `$PWD`), including a shell task with a `workdir` and agent children (a remote provider may keep its own value) | `.` |
| `LIMES_AGENT_COMPONENT` | the component this run starts with | `build/components/limes-agent.component.wasm` |
| `LIMES_AGENT_SHA256` | pin that component: different bytes refuse to start | unset (accept) |
| `LIMES_JOURNAL` | durable journal path: absolute, or relative to the session directory | `<session>/journal.jsonl` |
| `LIMES_MAX_OUTPUT` | per-command output cap in bytes; the command still runs and the returned text carries a `[output truncated at N bytes]` marker before `[exit N]` | `1048576` (1 MiB) |
| `LIMES_HARNESSES`, `LIMES_HARNESS_NAME` | the extra loops a delegated task may name, and the name of the run's own | unset, `minimal` ([harnesses](#harnesses-what-a-run-may-load-and-what-it-records)) |
| `LIMES_MAX_COST`, `LIMES_PRICE_IN/OUT/CACHED` | the tree's spend ceiling in USD and the per-1M-token prices that make it real; reported tokens without a reported cost use the default prices, an estimated call with no `usage` is priced at 0 unless these are set | unset, `0.15/0.60` (reported usage without cost) |
| `LIMES_MAX_TURNS`, `LIMES_CTX_LIMIT` | the turn ceiling, and a context window override (default: the model's own) | `40`, from the endpoint |
| `LIMES_MAX_TASKS`, `LIMES_MAX_SUBAGENTS`, `LIMES_MAX_SUBAGENT_DEPTH` | how many background tasks and sub-agents one session may create, and how deep they nest | `8`, `4`, `2` |
| `LIMES_MAX_COMMAND_TIMEOUT`, `LIMES_ISOLATE_COMMANDS` | a deployment cap on a model-chosen timeout, and a force-off for command namespaces | unset, on |
| `LIMES_SANDBOX` | where commands run: `local` (in the agent container), `auto` (OpenSandbox only when `OPENSANDBOX_ENDPOINT` is set) or `opensandbox`; `uds`/`tcp` are startup errors | `local` |
| `LIMES_LOCAL_SANDBOX`, `LIMES_LOCAL_SANDBOX_NET`, `LIMES_BWRAP` | the local bubblewrap form (`none`/`auto`/`bwrap`), its network mode (`share`/`isolate`), and the binary to use | `none`, `share`, `bwrap` in `PATH` |
| `OPENSANDBOX_*` | the provider client's endpoint, image and volume configuration ([deploy](deploy.md#opensandbox-experimental-provider-profile-real-integration-deferred)) | unset |
| `LIMES_ALLOW_SHELL`, `LIMES_ALLOW_FORGE`, `LIMES_ALLOW_NETWORK`, `LIMES_TOOL_GRANTS` | session capability grants set by the console/launcher (`allow_shell`/`allow_forge`; the console defaults both to false, bare CLI/legacy unset allows). `LIMES_ALLOW_SHELL=0` keeps a tool-first session to the constrained `limes-mcp` bridge; `LIMES_ALLOW_FORGE=0` refuses commands whose first token is `limes-forge`; both accept `0`/`false`/`no`/`off` | unset (allowed) |
| `LIMES_MODEL`, `LIMES_API_BASE`, `LIMES_API_STYLE` | which model and endpoint, and `openai`/`anthropic`/`auto` | endpoint's first model / provider default / `auto` |
| `LIMES_API_KEY`, `LIMES_GATEWAY_KEY_FILE`, `LIMES_PROVIDER_LEASE` | legacy console-less gateway credential, or "lease the provider from the console; no key in this process" | unset |
| `LIMES_PERSON_LABEL`, `LIMES_CONSOLE_SECRETS_DIR` | console principal label and the console-owned secret-store directory (values only; DB holds refs) | `person`, `<home>.secrets` (local container `/config/secrets`) |
| `LIMES_TOOLHOST_URL`, `LIMES_TOOLHOST_IMAGE` | external toolhost override, or the image for the console-managed local `limes-toolhost` container | unset (managed `http://limes-toolhost:19876`), `limes-toolhost:dev` |
| `LIMES_API_TAGS`, `LIMES_ANTHROPIC_VERSION` | gateway-side request tags, and the Anthropic version header | unset |
| `LIMES_GATEWAY_REDACT`, `LIMES_GATEWAY_REDACT_PII` | gateway-side request masking: replace secrets (and optionally personal data) in model requests with placeholders, restore them in the reply | off |
| `LIMES_LLM_RETRIES`, `LIMES_LLM_MIN_INTERVAL_MS` | retries for 429/5xx, and a floor between calls | `3`, unset |
| `LIMES_MAX_TOKENS`, `LIMES_TEMPERATURE`, `LIMES_RESPONSE_FORMAT` | sampling knobs forwarded to the provider | provider defaults |
| `LIMES_EPHEMERAL`, `LIMES_EXEC_LOG`, `LIMES_HUMAN_DIR`, `LIMES_SKILLS` | copy-in workspace, the command record's path, the human's directory, the skill catalog | off, `<session>/exec.jsonl`, `<session>/human`, `/skills` |
| `LIMES_MAX_UPLOAD_BYTES`, `LIMES_MAX_SESSION_SOURCE_BYTES`, `LIMES_MAX_SOURCES`, `LIMES_MAX_ARTIFACT_BYTES`, `LIMES_MAX_ARTIFACTS`, `LIMES_UPLOAD_TTL_SECONDS`, `LIMES_MAX_PREVIEW_BYTES`, `LIMES_MAX_TREE_ENTRIES`, `LIMES_MAX_TREE_DEPTH` | session file-I/O limits read by the console's `FileLimits` (uploads, sources, artifacts, previews, workspace tree); not used by a bare `limes run` | `33554432`, `134217728`, `200`, `33554432`, `200`, `3600`, `2097152`, `2000`, `8` |
| `LIMES_QUIET` | silence the stderr progress lines | unset |
| `LIMES_MOCK`, `LIMES_MOCK_USAGE`, `LIMES_KERNEL` | scripted model and scripted usage (tests), and the kernel fixture path | unset |
| `LIMES_DEBUG_INBOX`, `LIMES_SWEEP_DEBUG` | debug tracing of the human channel and the subreaper sweep | unset |

The console's variables — `LIMES_CONSOLE_*` (`LIMES_CONSOLE_TOKEN`, `LIMES_PERSON_LABEL`, `LIMES_CONSOLE_SECRETS_DIR`, `LIMES_CONSOLE_CONFIG_DIR`,
listener, quotas, retention, audit), the file-I/O limits, `LIMES_LAUNCHER*` (including `LIMES_LAUNCHER_STATE_PVC`), `LIMES_PROVIDER_KEY_FILE`
(K8s/legacy only), `LIMES_LAUNCHER_KEY_SECRET`, `LIMES_CONSOLE_INTERNAL_URL`, `LIMES_MCP_INTERNAL_TOKEN`, `LIMES_TOOLHOST_IMAGE`,
`LIMES_TOOL_AUTO_GLOBAL`, `LIMES_TOOL_PROPOSALS` and `LIMES_NO_BROWSER` — are documented in [the console](../console/README.md) and
[local-first](local-first.md); they configure the control plane, not a `limes run`. `LIMES_CONSOLE_TOKEN_USER` and the old registry envs
(`LIMES_PROVIDER_CONFIG_FILE`, `LIMES_PROVIDER_SECRETS_DIR`, `LIMES_MCP_CONFIG_FILE`, `LIMES_MCP_SECRETS_DIR`) are removed; `LIMES_CONSOLE_TOKEN` is
still required.

MCP (DB registries, DB tools, local wiring): providers, MCP servers, skills and secret metadata live in `console.db`; values live in the console
secret store (`LIMES_CONSOLE_SECRETS_DIR`). `LIMES_LAUNCHER_MCP_INTERNAL_URL` + `LIMES_MCP_INTERNAL_TOKEN` are the console-internal URL/token the
launcher hands the gateway (also enabling provider leasing and `limes_control`). Locally: URL `http://limes-console:18991` on `limes-console-net`;
the managed `limes-toolhost` container serves active DB tools at `http://limes-toolhost:19876/mcp/<name>` and explicit manifests at `/mcp`; an external
`LIMES_TOOLHOST_URL` overrides the managed toolhost. `LIMES_MCP_SESSION_TOKEN` is the per-session capability token; `LIMES_MCP_CATALOG` is the
agent's read-only per-session catalog (`/state/mcp/catalogs/<session>.json`, with `/state/mcp/catalog.json` the global default).
`LIMES_TOOLHOST_STATE` is the toolhost's persistent idempotency file (or `LIMES_TOOLHOST_STATE_DIR`, which uses `<dir>/idempotency.json`).
`LIMES_TOOL_AUTO_GLOBAL` and `LIMES_TOOL_PROPOSALS` configure DB tools and proposals (`start` forwards them); `LIMES_TOOL_PROPOSALS=0` removes
`limes_control` and `/mcp` proposals while existing DB tools serve. Catalogs are rewritten on the next MCP-touching request / DB change; tool
grants/revokes sync the derived active directory (outbox-backed `sync_tool_active`; revoke is DB-first, with a stale-dir residual risk if removal keeps failing) and the `--tools-dir` toolhost hot-reloads it. See
[MCP](mcp.md#model-proposed-tools-adr-0033-phase-1) and [local-first](local-first.md#tools-wasm-tool-artifacts); the local toolhost is started and
reported by the console from the dedicated image, and `LIMES_TOOLHOST_URL` is only an external override (K8s toolhost lifecycle is out of scope this
iteration).

`LIMES_SUBAGENTS` is deliberately **ignored**: a second model loop has to be asked for with `--allow-subagents`, so an inherited environment cannot
start one. Commands see `LIMES_TRANSCRIPT` and `LIMES_SESSION_DIR`; the host strips the human-channel variables and the credential variables from
their environment before it runs them.

`LIMES_EXEC_LOG` (default `<session>/exec.jsonl`) is the host's record of every command it started: one chained line with the shell, cwd, exit code,
duration, `truncated` and `stopped_early`. A plain/batch deadline kill keeps the partial output in the result and records exit 124 (see
[bash basics](#what-one-command-is-agent-bash-basics-closed-2026-12-28)). Streaming (`execute-stream`), pattern/hang stops (`execute-until`), human stops and plain `execute` all
write one `kind: "exec"` row; `stopped_early` is true when a `stop_on` pattern matched, the command hung, the human stopped it, or the guest stopped
reading. The console and `limes watch` show these commands, and `limes-audit verify` checks the file. Raw live output of a running foreground command
is in `<session>/log/live-command.txt` while it runs (a best-effort display tail, not evidence).

`LIMES_HUMAN_DIR` (default `<session>/human`) is where the host reads the human side from; it is **not** passed to the model's commands (the human
channel has one writer: a person).

`LIMES_MAX_COMMAND_TIMEOUT` caps the timeout the model asks for (a smaller model timeout is kept) — the enforced half of a fixed-cutoff harness (the
benchmark's `fixed30` arm). `LIMES_LLM_MIN_INTERVAL_MS` spaces model requests apart inside one process.

`LIMES_ISOLATE_COMMANDS=auto|0|1` (default `auto`) controls the per-command user+PID namespace ([The published image](#the-published-image)):
`auto`/`1` probe once at the first command; `0` forces the shared namespace (the subreaper sweep fallback). A host forbidding nested namespaces falls
back to shared rather than failing, and `limes doctor` prints the active mode.

### What one command is: agent bash basics (closed 2026-12-28)

The prompt now states what the host enforces, and tests pin both sides
([limitations](limitations.md#runtime-loop-and-sandbox)); the **P0/P1 containment follow-up** (task `workdir`
containment for shell and agent tasks, bwrap guardrails, `$LIMES_WORKDIR` parity, the qualified prompt) and the
**residual-closure follow-up** (strict unsupported-field rejection including mixed batches, non-spawn task
`workdir` and `done` extras; watch fields refused by presence; the local-only background-task timeout log marker
and explicit-cancel distinction; a POSIX absolute-only remote workdir; `task all` printing a finished shell log
once; the requested `workdir` in the journal and the qualified resolved-directory facts; and the prompt's batch
all-or-nothing background rule), the **nested-bwrap follow-up** (a nested `LIMES_HOME` hidden with a fresh
tmpfs — whole home when strictly inside the workdir) and the **home==workdir private-state-hiding follow-up**
(when `LIMES_HOME` *is* the workdir, private home trees get tmpfs and `console.db*`/`host-bridge.json` get a
read-only `/dev/null` bind; the model's own workdir files stay visible) and the
**Freehand-alignment follow-up** (factual prompt and wire wording, markers appended without blank lines, `task
all` paths for agent/running/cancelled/all-background-batch tasks) and the **timeout-fact follow-up** (a local
task timeout recorded as `"timed_out": true` in the task ledger and journal `task.finished`, absent on cancel/person
stop, while the wire state stays `Cancelled`) are included below; the Freehand boundary is
[architecture — Agent shell contract](architecture.md#agent-shell-contract): the prompt states capabilities,
defaults, bounds and facts, never workflow advice, and nothing auto-retries, approves, compacts or auto-captures.

- **Fresh shell per exec.** Each `exec` is a new `bash -lc` in the task workdir (`$PWD`, and `$LIMES_WORKDIR` on the local runtime); `cd`
  and environment exports do not persist to the next command. The prompt states that as a capability ("Each exec is a fresh shell in the
  task workdir: cd and environment exports do not persist to the next command"; "a command changes directory or environment with cd or
  inline assignments"), not as a workflow instruction — no "combine them in one line", "use the task action…", "rather than polling" or
  "send two replies" advice. `work.execute` and batch commands take no per-command `workdir` or `env` — sending either is rejected
  (`bad-workdir`/`bad-env`), not ignored. `command_env` sets `LIMES_WORKDIR` to the command's actual absolute workdir for local plain
  exec, shell tasks with a `workdir`, and the child commands of an agent task, so it matches `$PWD`; a remote provider may keep its own
  environment values (only `$LIMES_TRANSCRIPT` is injected by the provider).
- **Closed stdin.** Plain and batch commands run with stdin `/dev/null` (they previously inherited the host's stdin; watched/background
  commands already closed it). A command waiting for input hangs until its timeout — pass input as arguments, files or a heredoc.
- **Timeout and output.** `timeout_s` defaults to 120 when unset and is clamped to 1–86400; 120 is a default the model may raise or
  lower, not a fixed command policy. Combined stdout+stderr is capped at `LIMES_MAX_OUTPUT` (default 1 MiB) with an
  `[output truncated at N bytes]` marker and the result ends with `[exit N]`. A plain or batch command that hits its deadline keeps the
  output printed before it and appends `[killed after Ns timeout]`, exit 124 — the same shape as `execute-until` and OpenSandbox, instead
  of discarding the partial output. Markers are appended as facts without doubling a trailing newline or adding a leading newline on empty
  output (`before` → `before\n[marker]`, `before\n` → `before\n[marker]`, empty → `[marker]`); the same rule covers plain/batch/watch,
  human and pattern stops and task logs, so a timed-out task log is `before-task-timeout` then `[killed after 1s timeout]` on the next
  line with no blank line (`wc -l` = 1; the Rust timeout test asserts the exact output).
- **Task `workdir` stays inside the task workdir (local); remote shell tasks take an absolute POSIX path.** Both local shell and agent
  tasks resolve `workdir` relative to the session workdir, accept an absolute path only when it is already inside it, create missing
  directories, and refuse `..`, root/prefix components and symlinked components; agent tasks resolve it synchronously before the task is
  recorded, so a rejected task has no meta/ledger row, task directory, log or file. This closes the bwrap escape where a model-chosen
  shell-task workdir could bind the session root (with `meta.json`/`exec.jsonl`) or an arbitrary host directory read-write. A local shell
  task runs there. A remote shell task's `workdir` is validated as a POSIX sandbox path: the value is trimmed, `None`/blank means absent,
  and anything not starting with `/` — a relative path or a Windows-style `C:\work` — is refused (`a remote shell task's workdir must be
  an absolute path in the sandbox`); there is no local containment or creation check, and the absolute path is passed to the provider as
  `cwd` (OpenSandbox; provider-defined, a provider that ignores `cwd` keeps its session workdir).
- **Background task timeout (local runtime).** A **local** background shell task that reaches its own `timeout_s` still ends `Cancelled`
  on the WIT wire (the lifecycle is unchanged; WIT has no timeout state), but the timeout is a durable host fact in three layers:
  (1) its log keeps the partial output and ends with `[killed after Ns timeout]` on the next line with no
  blank line; (2) the **task ledger** `log/tasks/index.jsonl` end event gets `"timed_out": true` when the task's own deadline fired
  (absent for an explicit cancel or person stop; replayed from the ledger on resume); (3) the **session journal** `task.finished` gets
  `"timed_out": true` when the terminal is observed (poll/wait/cancel/all), with `status` remaining `cancelled` and detail empty (absent
  otherwise); `Tasks::timed_out(id)` feeds it. `task all` records terminal `task.finished` facts for every terminal local or remote task
  it observes, through the same `journaled_tasks` seen set as poll/wait/cancel (whichever call observes a terminal first writes it, so a
  listing-only model still leaves the outcome in the journal; a remote task observed through `task all` records its status but never
  `timed_out`). An explicit cancel leaves **no** timeout marker (pinned by a host test) and no `timed_out`
  in the journal or task ledger (pinned by a host test), and the prompt states "A local shell task timing out ends cancelled like a
  cancel; its log ends with `[killed after Ns timeout]`". The model still sees only its log marker and `Cancelled` state; the
  ledger/journal `timed_out` facts are host/person facts — the model acts on the marker/state, the host records the fact and makes no
  auto-retry, auto-cancel or stop decision (Freehand: [architecture — Agent shell contract](architecture.md#agent-shell-contract)). A
  remote provider's timeout state/log is provider-side: OpenSandbox maps exit 124 to `Done` and the host appends no marker, `timed_out`
  or URL log.
- **Strict fields: nothing silently dropped.** Unsupported or inapplicable fields are refused with typed reasons instead of being ignored:
  exec/batch `workdir`/`env` → `bad-workdir`/`bad-env` (per-command batch reasons name the command); batch top-level or per-command
  `stop_on`/`hang_s`/`stream` → `bad-batch-watch`; batch top-level `background` → `bad-batch-background: a batch has no top-level
  background: background belongs on each command` (per-command `background` is still
  accepted); a batch mixing background and foreground commands → `bad-batch-mix: a batch is either all background or all foreground;
  mixed batches are rejected` (homogeneous all-background and all-foreground batches are accepted, and the prompt states the all-or-nothing
  wire rule factually); task/job/subagent `background` → `bad-background`, stop fields → `bad-task-watch`, `env` → `bad-env`; a
  non-spawn task op (`poll`/`wait`/`cancel`/`all`) with non-null `workdir` → `bad-workdir: workdir belongs on a task spawn, not on
  op <op>`; `done` extras → `bad-workdir: done has no workdir field`, `bad-env: done has no env field`, `bad-background: done has no background field`,
  `bad-watch: done has no output watcher; stop_on, hang_s and stream belong on an exec`; non-boolean
  `background` on an exec or batch command → `bad-background: background must be true or false`; non-string task `workdir` →
  `bad-workdir: workdir must be a string path`. Watch fields (`stop_on`/`hang_s`/`stream`) on a batch, task, background exec or `done`
  are refused **by presence**, including `null`/`false`/empty (`bad-batch-watch`/`bad-task-watch`/`bad-background`/`bad-watch`);
  `background:null`/`workdir:null` still count as absent; on an exec or batch command `background:false`/`null` is still foreground,
  while a task rejects any non-null `background`; a single `exec` with `"background":true` plus `stop_on`/`hang_s`/`stream` is rejected
  `bad-background: background work is a plain shell task: stop_on, hang_s and stream apply only to a single foreground exec`, and null stop
  fields on a single exec keep their typed rejections (`bad-stop-on`/`bad-hang`/`bad-stream`). A rejected reply runs no command. The
  prompt states the batch/exec/task field rules factually (including the all-or-nothing batch background rule) and qualifies the
  process-namespace claim with "When the host allows it", matching the host's probe-and-degrade behaviour; the Freehand boundary (no
  workflow advice in the prompt or errors; no auto-retry/approval/compaction/auto-capture) is
  [architecture — Agent shell contract](architecture.md#agent-shell-contract).
- **Task list, journal and bwrap.** `task all` prints a finished shell task's line as `#1 exited with code 0; log
  $LIMES_SESSION_DIR/log/tasks/1.out` once, a finished agent task as `#1 finished: <summary> at $LIMES_SESSION_DIR/agents/agent-1`, and
  running/cancelled tasks with their log paths (`#1 running at $LIMES_SESSION_DIR/log/tasks/1.out`, `#1 cancelled at
  $LIMES_SESSION_DIR/log/tasks/1.out`); an all-background batch lists both tasks with their log paths, and its start lines show
  `[task N] at $LIMES_SESSION_DIR/...`. `task all` also records terminal `task.finished` facts (with `"timed_out": true` for a local
  timeout) for every terminal local or remote task it observes, through the same `journaled_tasks` seen set as poll/wait/cancel
  (whichever call observes a terminal first writes it; a remote task observed through `task all` records status but never
  `timed_out`). `spawn`/`wait`/`all` render a local task's `at`/log path as
  `$LIMES_SESSION_DIR/log/tasks/<id>.out` so the model's shell can read it with a normal command
  (absolute paths/URLs stay as given; the prompt says a remote provider's path may be a URL). Journal `task.finished` carries
  `"timed_out": true` when a local task's own deadline ended it (absent for a cancel/person stop; `status` stays `cancelled`, detail
  empty); `task.requested` carries the
  requested `workdir` as null or a string (the `jq` path is `.data.workdir`); the resolved actual directory is recorded in a local shell
  task's `exec_log` and in an agent task's child command facts only when the child runs commands; `task.started` has no `workdir`, and a
  remote shell task's provider `cwd` is not recorded. `BwrapPlan::build` also refuses a workdir equal to/inside the session directory or a
  symlinked workdir/session directory: the "session root unmounted" guarantee assumes the session directory is outside the bound workdir
  (the deployment's separate `/state` and `/work`). The CLI's nested `LIMES_HOME=$work/.limes` layout is now hidden instead of exposed:
  `hidden_paths(workdir, session)` mounts a fresh `--tmpfs <home>` after the workdir bind when the home is strictly inside the workdir,
  then binds back only `memory/`, `log/tasks/`, `skills/` and read-only catalogs. When `LIMES_HOME` *is* the workdir (the workdir itself
  cannot be hidden), every existing private host home tree — `sessions/`, `human/`, `audit/`, `files/`, `uploads/`, `workspaces/`,
  `ephemeral/`, `mcp/`, `tools/` — is hidden with a fresh tmpfs, and existing host home files `console.db`, `console.db-wal`,
  `console.db-shm` and `host-bridge.json` are replaced with a read-only `/dev/null` bind (`--ro-bind /dev/null <path>`); the model's own
  files in the workdir (e.g. `keep.txt`) stay visible and writable. The current session's `memory/`, `log/tasks/` and `skills/` are bound
  back inside the hidden `sessions/` tmpfs, and MCP catalog/skills read-only binds under hidden trees still rebind. A home outside the
  workdir (deployment `/state` vs `/work`) or a workdir inside the home needs no hiding. `BwrapOptions.hide_paths`/`hide_files` carry the
  paths, and `Layout` tracks hidden roots (and `hide_file`'s `/dev/null` ro-bind) so binds/`--dir` inside the tmpfs are emitted correctly
  and the session root itself is never bound. **Residuals:** hidden directories appear as empty mountpoints (contents hidden); root files
  not in the known private list remain workdir content; and entries in the workdir named like those private home trees or host home files
  are treated as host state and hidden, so a model file with one of those names is hidden too — keep `LIMES_WORKDIR` separate from
  `LIMES_HOME` for a clean model tree. Under the Freehand check the model's own workdir files remain, and host state is hidden
  regardless.

Remaining edges: exec/batch still take no per-command `workdir`/`env` (sending either is rejected), and batch/task stop fields are not
supported (rejected); remote shell `workdir` is provider-defined and POSIX absolute-only, with no local containment/creation, and the
local containment check does not apply to the provider's sandbox path; remote `$LIMES_WORKDIR`/`$LIMES_SESSION_DIR` may differ from the
host's values; a local background shell task that reaches its own `timeout_s` stays `Cancelled` on the wire while its log marker,
task-ledger end event and journal `task.finished` record the timeout (`timed_out: true`; absent for a cancel/person stop), while a
remote provider's timeout state/log is provider-side (OpenSandbox maps exit 124 to `Done`; no host marker or `timed_out` is appended); a nested
`LIMES_HOME` is hidden with a fresh tmpfs (whole home when strictly inside the workdir; when `LIMES_HOME == workdir`, existing private home
trees get tmpfs and existing `console.db`/`console.db-wal`/`console.db-shm`/`host-bridge.json` get a read-only `/dev/null` bind, while the
model's own workdir files stay visible; hidden dirs appear as empty mountpoints, root files outside the known private list remain workdir
content, and a model entry named like one of those private trees/files is treated as host state and hidden too — keep `LIMES_WORKDIR`
separate from `LIMES_HOME` for a clean model tree; the model's own workdir files remain and host state is hidden regardless); a remote
`Task.at` is the provider's URL, not a local path; output truncation keeps head and tail for
plain/batch commands and only the tail for streaming ones; no PTY or interactive stdin; `&` backgrounding is still not a lifecycle.
Tests: `tests/host_tests.sh` +31 host-test assertions (234 `ok` lines: the earlier stdin/timeout/workdir/`$LIMES_WORKDIR`/escape/log/
background checks, a rejected workdir starting no task and creating no agent session, unsupported fields including a mixed batch and a
non-spawn task `workdir` rejected with no command run, batch stdin EOF + timeout partial output/marker, timed-out task log partial output
+ deadline marker with no blank line (`wc -l` = 1), an explicit cancel leaving no timeout marker, a timed-out task recording
`timed_out: true` in journal and task ledger (`true|true`), an explicit cancel recording no `timed_out` in journal or task ledger
(`absent|absent`), the host timeout test observing the deadline through `task all` alone (`a job deadline cancels it on its own
(observed through task all)`) with `#1 cancelled at ...` and the same journal/ledger `timed_out` facts, journal `task.requested`
carrying the
requested `workdir`, `task all` paths for a finished shell task plus a finished agent task (`$LIMES_SESSION_DIR/agents/agent-1`), a
running task and a cancelled task, an all-background batch starting both commands as `[task N] at $LIMES_SESSION_DIR/...` with both logs
and both `task all` entries), `tests/local_sandbox_tests.sh` +15 bwrap assertions (63 `ok` lines with bwrap: task workdir runs in its
subdirectory, session root hidden, escaping workdir rejected without touching the session root, six nested-`LIMES_HOME` assertions: the
nested CLI run/summary, workdir cwd, hidden session records and home state, readable `$LIMES_TRANSCRIPT` inside the hidden home,
writable workdir; and six same-home assertions: the workdir=home run/summary/cwd, session records + private home trees + `console.db`
hidden, `$LIMES_TRANSCRIPT` readable, and the model's own `keep.txt` writable), `tests/llm_tests.sh` +2 test cases (21→23: the
second-overflow scenario — `a second context overflow fails the run with the typed error`, `1|yes`, and `a second overflow keeps
memory and makes no third request`, `yes|yes|no|7`; the protocol unknown-action test now expects `exec, task or done` while
`job`/`subagent` stay accepted legacy aliases), the host stop test waiting for `host.pid` before
`limes stop` (load-robust), Rust unit test
`plain_exec_deadline_timeout_keeps_partial_output` (asserting the exact `before\n[killed after 1s timeout]` output), bwrap unit tests
(including the extended `a_session_inside_the_workdir_is_bound_after_the_workdir`, which pins the `LIMES_HOME == workdir` private-tree
cases, the `--ro-bind /dev/null` file bind, and that `keep.txt` is not hidden), the kernel prompt test
(`prompt: bash basics are stated honestly`, assertions extended with the factual wording and no-workflow-advice checks) and the replaced
protocol rejection/acceptance test (with the factual `bad-batch-mix`/`bad-background`/`bad-batch-background` strings); the
timeout-fact assertions extend the existing host tests and the bwrap unit test adds no new test function, so Rust stays 266; current suite
totals **850** MoonBit (wasm 117 / js 111 / native 622), **266** Rust, **1979** shell checks.

### A workspace the session may destroy

`limes run --ephemeral` copies the workspace into the session's state directory, runs there, and writes a unified diff next to the session record:

```bash
limes run --ephemeral "refactor the parser"      # edits happen in a copy
limes run --ephemeral --apply "refactor the parser"   # a person applies them afterwards
```

The real tree is untouched without `--apply`, so `rm -rf` in the workspace costs the copy. `LIMES_EPHEMERAL=1` does the same for a container (the
entrypoint passes no flags). The diff is at `$LIMES_HOME/ephemeral/<session>/workspace.diff` (the console shows it). Copying skips `target/`,
`node_modules/`, `.mooncakes/`, `_build/` and `__pycache__/`, and reproduces symlinks instead of following them. For a physical guarantee, mount the
seed **read-only** and let the copy be the only writable place (`deploy/compose.ephemeral.yaml`).

A console-started session always gets this shape (container or Pod): read-only seed, copy at `$LIMES_HOME/ephemeral/<session>/work`, and the person's
side at `$LIMES_HOME/human/<session>/inbox.jsonl` mounted read-only at `/human` in the agent — the console writes messages and the host reads them, so
the model can read but not write them.

`LIMES_SKILLS` (default `/skills`) is a **read-only** directory of `SKILL.md` files; the host scans it once per run and writes
`<session>/skills/index.json`, which the prompt points at. Nothing is injected into the prompt — a catalog the model never opens costs no tokens.

`LIMES_AUDIT_FILE` (default `/audit/usage.jsonl`, empty disables) is the gateway's usage ledger: one JSON line per forwarded model call, written
beyond the agent's reach; `meta.json` is a convenience. Shipped manifests mount it as its own volume. On the containerized local path `start` fixes
`LIMES_AUDIT_FILE=/state/audit/usage.jsonl` in the console container (host value ignored), so the console resolves `<home>/audit/usage.jsonl` and the
launcher mounts that directory at `/audit` in the gateway only with `/audit/usage.jsonl`. A hand-run `serve` or legacy launch resolves
`LIMES_AUDIT_FILE` (or `<home>/audit/usage.jsonl`), keeps its basename under `/audit`, and applies the same directory rules; see [audit](audit.md) and
[local-first](local-first.md).

`LIMES_API_TAGS` is a comma-separated list put on the request body as `"tags": [...]`. Some gateways require it for attribution — the Nous Portal, for
example, rejects requests without a `user=…` tag.

## Version control in a session

The shipped image has no VCS, so a session needing local history uses `limes:toolbox` (63 MB, FROM the shipped image) built by `just image-toolbox`
from `deploy/container/Containerfile.toolbox`: the image plus jj 0.48.0 (static musl, sha256-pinned) and **deliberately no git**. It is manual only —
`just image` does not build it, and neither `just check` nor the release workflow references it. The missing git is the boundary: jj's Git backend is
native for local work, so `jj git init --colocate` reads existing `.git/` history and `status`, `diff`, `log`, `describe`, `new`, `absorb`,
`bookmark`, `squash`, `undo` run offline; `clone`, `fetch`, `push` shell out to git and fail (no remote, no credential in a sandbox). Identity is
baked in as `JJ_USER=agent` / `JJ_EMAIL=agent@localhost`; override with `-e`. See [ADR 0007](adr/0007-tools-and-verification.md). Run it by hand:

```bash
just image-toolbox
podman run --rm -it --entrypoint /bin/bash -v "$PWD:/work" -w /work limes:toolbox -lc 'jj status'
```

In a session, `LIMES_WORKDIR` names the tree and the agent image is the toolbox variant, so `bash -lc` gets the same shell plus `jj` and still no
`git`; deployment: [deploy](deploy.md#a-session-that-needs-version-control). The model's instructions are [skills/jj/SKILL.md](../skills/jj/SKILL.md)
— indexed like any other skill, with none of it in the prompt unless the model opens it.

## Durable sessions and external supervisors

A durable session is a session directory plus a workspace and a gateway ledger. The container runtime may restart a process; it does not decide what
the agent does next. Keep these paths on persistent storage:

```text
/state/sessions/<id>/   meta.json, memory/, journal.jsonl, checkpoints/, human/
/work/                  workspace
/audit/                 gateway usage ledger
```

With Docker/Podman, use a named volume or bind mount and a restart policy, then invoke the explicit resume path after the process is restarted:

```sh
docker run --restart=on-failure \
  -v limes-state:/state -v limes-work:/work -v limes-audit:/audit \
  ghcr.io/xudaotutou/limes:edge \
  limes run --session <id> --resume
```

With Kubernetes, a StatefulSet or Job with a PVC and `restartPolicy: OnFailure` is the substrate; the person (or an external supervisor) invokes
`limes run --session <id> --resume`. The console does not auto-resume a session and the host does not auto-retry a journal `started` record.
`journal.jsonl` marks started-without-finished operations `unknown`; inspect external systems before retrying.

**Explicit resume forms (host).** A bare `limes run --session <id> --resume` turns the factual recovery briefing itself into the task (it
errors when the session has no journal: "nothing durable to resume"). `limes run --session <id> --resume "<new task>"` builds the same
briefing and **includes the new task** as this run's task: the briefing states the original task (from the first `session.started` fact,
falling back to `meta.json`), unknown started operations, resume count, delivered human messages, checkpoint state and recent facts, then
`New task from the person: <task>`; it gives no retry/replay advice. A **legacy session with no journal** (or a restored record without
durable facts) still runs the new task and states explicitly that no journal exists; it does not error or invent facts (it writes
`session.started` for the new task, since it has no prior journal events). Ask the model to inspect unknown operations; nothing on the host or
console retries, replays or resumes on its own.

**Console continuation (person-triggered).** For a finished socket session, a message from the console replaces the exited containers and
starts the next run with `--resume <message>`: the new message is the task and the host prepends its factual recovery briefing (the same
facts as above; no auto-retry). This is the only console continuation path; after a crash/restart or container exit nothing resumes
automatically, and K8s and legacy local continuation stay unsupported (`continue_session` refuses; the K8s Pod manifest also refuses a resume
spec). A legacy/no-journal session takes the new-task path above.
The console reads the journal/checkpoint/transcript through the read-only `console/durable` model and exposes them as facts at
`GET /api/sessions/{id}/journal` ([API routes](local-first.md#api-routes)); there is no browser view and no decision, retry, repair or resume
made from those facts. It does not pass `--resume` on its own: continuation is person-triggered only
([ADR 0037](adr/0037-durable-and-sqlite-layers.md)).

Journal events carry a schema version (`v`, currently `1`; a line without it reads as version 1). `session.resumed` records `resume_count`, and the
recovery briefing states that number as a fact (how a person/model sees a crash loop; neither host nor console acts on it). The host journals each
delivered human line as a `human.message` fact (`offset` = end byte offset in the inbox, `bytes`/`sha256` of the line, `preview` capped at 200 chars),
states `Human messages recorded as delivered: N.` when any exist, and on `--resume` restores the checkpoint's `inboxOffset` only from a verified
checkpoint — a message covered by the last verified checkpoint is not delivered again, while a stale or absent checkpoint falls back to byte 0
(at-least-once: a message delivered after the last checkpoint may repeat, never be lost; see [limitations](limitations.md)). `command.started` records
the workdir; `execute-until` adds its `stop_on` list and `hang_s`, and `execute-stream` adds `"stream": true` and `hang_s`. `command.finished` records
status, exit code, duration in ms, `stopped_early` and `truncated`. `task.wait` records the call, waited task id, `timeout_s`, `waited_ms`, returned
`state` (`running`/`done`/`cancelled`/`failed`/`error`) and, when completed, the exit code. A sub-agent's `session.started` records `parent` and
`parent_call_id` (the parent's `task.started` call), so the tree is reconstructible. Pairing uses call id and, for tasks, task id: a finished task is
not reported as unknown.

`limes journal <id> --summary` prints a deterministic read model over the facts: event count and sequence range, resume count, per-kind counts,
started-without-finished operations, wait states, task counts and the last checkpoint. It is derived, not stored, and adds no decision or advice;
`--json` prints the raw events. A checkpoint (`checkpoints/latest.json`, written at a turn boundary from `memory.write`) carries recovery-start facts:
`resumeCount`, `pendingCalls` (unresolved `*.started` operations: `kind`, `call_id`, `task_id` when present, `label` capped at 200 chars) and
`waitingTasks` (sorted task ids a `task.wait` observed running with no `task.finished`). The briefing's `Latest checkpoint:` line and the summary's
`last checkpoint:` line state those counts when present (`(when written: P pending call(s), W waiting task(s))` and `, pendingCalls P, waitingTasks
W`; an older checkpoint omits them). The briefing's line also states whether the checkpoint verifies (`; verified against the transcript and journal`,
or `; stale (<reason>)`); the summary line does not verify. They are a snapshot of facts, not a plan: the journal remains the source of truth.

The console's `POST /api/sessions` accepts an optional `request_id` (1–128 bytes), stored with the launch record in `console.db`
(`launches.request_id`); a duplicate returns the newest launch row for that id as the original session with `"replayed": true` and starts nothing.
This deduplicates sequential retries of our own API — it is not exactly-once for external effects, and two simultaneous requests are not serialised
(single-person console). A new intent needs a new id.

## The Wasm tool loop: build, serve, register, call

The tool loop is closed ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md); [mcp.md](mcp.md#the-tool-loop-closed)). Phase 1
model-proposed tool sedimentation ([ADR 0033](adr/0033-model-proposed-tool-sedimentation.md)) adds the **model-proposed path**: the model proposes an
artifact, the environment validates it, pure-compute tools auto-activate under policy, and capability-bearing tools need a person grant. The
containerized recipe (commands, env, wiring, API curl, toolhost) is [local-first](local-first.md#tools-wasm-tool-artifacts); full contracts are
[mcp.md](mcp.md#model-proposed-tools-adr-0033-phase-1). **Freehand check:** the model decides what to propose/call and whether to retry; the
environment supplies facts/bounds; capability authority stays with the person; no automatic capture, capability-gap counter, `reusable` flag,
auto-deopt, executor routing or workspace tools — [ADR 0033 §Freehand check](adr/0033-model-proposed-tool-sedimentation.md#freehand-check).

### Model-proposed path (Phase 1)

1. **Build and test** in a `limes:code-moonbit` session with `forge` + `shell` granted: `limes-forge build <dir>` writes `<dir>/dist/tool.wasm` +
  `dist/tool.manifest.json`; `limes-forge test <dir>` runs it through `limes-toolhost run`. `allow_forge` is `LIMES_ALLOW_FORGE` in the agent env
  (default off; bare CLI/legacy unset allows); when off the host refuses a command whose first token is `limes-forge` (best-effort; the image is the
  gate).
2. **Propose** from the model: `limes-mcp call limes_control tool.propose '{"manifest_path":"dist/tool.manifest.json"}'`. `limes_control` is the
  console-synthesized MCP server reached through the normal gateway lease (`x-limes-session-id` only for that lease); `tool.propose` is a tool, not a
  sixth import. The console validates manifest/Wasm (≤ 256 KiB manifest, 1 B–32 MiB Wasm, exact schema/digests) and copies candidates to
  `<home>/tools/candidates/<tl_id>/`; quotas 200 live, 64 pending. Empty-permission pure-compute tools auto-activate (session scope;
  `LIMES_TOOL_AUTO_GLOBAL=1` allows shared); capability requests (`fs`/`net`/`env`/`process`) stay pending. Invalid attempts append
  `tool_propose_denied` and never truncate.
3. **Review and grant** in the **Proposals** view or API: `GET /api/tool-proposals`, `GET /api/tool-proposals/{id}`, `POST .../grant` (`{scope?:
  "session"|"shared"}`, default session), `/reject` (pending only), `/revoke` (active only). Unknown 404, wrong state 409, bad body/scope 400,
  materialize failure 500 (rolls back to pending). All transitions append to append-only `control_events` (`tool_proposed`, `tool_activated`,
  `tool_granted`, `tool_rejected`, `tool_revoked`, `tool_propose_denied`), separate from `console_audit`. The grant is a capability/safety decision, not
  a judgment on the abstraction.
4. **Serve:** locally the console's socket launcher starts and reports the managed `limes-toolhost` container from `LIMES_TOOLHOST_IMAGE` (default
   `limes-toolhost:dev`, released as `ghcr.io/xudaotutou/limes-toolhost`), with `<home>/tools/active` mounted read-only at `/tools`, `<home>/tools/state`
   mounted read-write at `/state` and `LIMES_TOOLHOST_STATE=/state/idempotency.json`, and `serve --tools-dir /tools --listen 0.0.0.0:19876`; the
   idempotency facts survive container recreate (still no auto-retry), and status/start/stop/restart are in the **Toolhost** view or
   `/api/toolhost`. A missing image is a soft
   failure reported with a build hint; active tools are then recorded/granted but `served:false`, not listed or callable. `LIMES_TOOLHOST_URL` is only
   an external override (mode `external`; hand-run command: [local-first](local-first.md#3-toolhost-managed-local-container)); K8s keeps its
   pre-v0.21 toolhost Deployment/Service and `LIMES_TOOLHOST_URL`. While served, active DB tools appear as catalog servers `limes_tool_<name>` at
   `<base>/mcp/<name>`; the toolhost scans per request and never reads `console.db` or holds a DB/key/compiler. `LIMES_TOOL_AUTO_GLOBAL=1` /
   `LIMES_TOOL_PROPOSALS=0` tune policy and are forwarded by `start`. `limes_control` appears with `LIMES_TOOL_PROPOSALS` on (default) and
   `LIMES_LAUNCHER_MCP_INTERNAL_URL`; calling it via the gateway also needs `LIMES_MCP_INTERNAL_TOKEN`. Per-session catalogs are
   `<home>/mcp/catalogs/<session>.json`; `<home>/mcp/catalog.json` is the global default; person-created MCP servers may not use `limes_control` or
   `limes_tool_*`.
5. **Call** from a tool-first session (`allow_shell: false`, `allow_forge: false`) via
   `limes-mcp list` / `describe` / `call`; the gateway records `mcp:<server>/<tool>` in the usage
   ledger (e.g. `mcp:limes_tool_word_count/word_count`). No typed `tools` import; each call is one
   shell + CLI round trip (ADR 0029).

### Person-managed MCP servers and external artifacts (ADR 0035)

1. **Serve** manifests directly with `limes-toolhost serve <manifest...> --listen ...` (host loopback, or a `limes-toolhost` container on a private
   network bound to `0.0.0.0` inside; set a persistent `LIMES_TOOLHOST_STATE` when idempotency keys must survive restart — the console-managed
   container already sets `/state/idempotency.json` on `<home>/tools/state`; it records started/succeeded/failed/unknown facts but never retries a
   call itself) or point `LIMES_TOOLHOST_URL` at a hand-run toolhost.
2. **Add the server** in the **MCP** view or `POST /api/mcp-servers`: `{name, url, auth_header?, tools?, artifact?, credential?|credential_ref?,
   sessions?, enabled?}`. The person supplies the tool list (or stores `tools: []` for a later discovery pass); no registry file and no probe on
   add — **Discover tools** runs the console-side probe on demand. For a local Wasm artifact, include the optional `artifact` metadata (`visibility: "session"` requires a non-empty allowlist), and reference a
   secret by id or inline `credential`. Reserved names `limes_control`/`limes_tool_*` are refused.
3. The console rewrites catalogs on the next MCP-touching request from `console.db`; no registry file to watch or hot-reload. A rejected update leaves
   the prior state in place, and the person sees the error in the view/API.

The recipe is [local-first](local-first.md#tools-wasm-tool-artifacts); K8s uses the toolhost example in
[k8s/README.md](../k8s/README.md#tool-sedimentation-phase-1-adr-0033) and [deploying](deploy.md#tools-and-the-toolhost-image). A separated sandbox
still needs the broker deferred in [limitations](limitations.md).
