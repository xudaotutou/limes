# Limes console on Windows with Kiri (WSL socket)

This is the Windows + **Kiri 0.3.3** path to the Limes console. It is the **same containerized
deployment shape** as Linux ([local-first](local-first.md)): a small Node.js host entry starts
the `limes-console` container through Kiri's Docker-compatible Engine API, which Kiri exposes
on a Unix socket inside WSL2. The console container mounts that socket and runs
`LIMES_LAUNCHER=socket` + `LIMES_LAUNCHER_PROFILE=kiri` to create sibling session containers;
it needs no Docker CLI inside the image and no host `kiri` command in its PATH. The console
server never runs on the host; the difference from the Linux path is the Windows host entry
and the path mapping.

The host entry is [tools/limes-launcher/limes-launcher.mjs](../tools/limes-launcher/README.md)
(Node.js standard library only; no npm dependencies). On Linux the same shape is the
`limes-console setup`/`start`/`down` bootstrap. This page is the Windows/Kiri operator guide;
the launcher and API contract stays in [the console README](../console/README.md), and the
decision is [ADR 0030](adr/0030-containerized-console-and-socket-launcher.md) (generalizing
[ADR 0012](adr/0012-kiri-socket-first.md)).

## What is different on this path

- **the host entry is Windows-only.** `tools/limes-launcher` drives `wsl.exe` and discovers
  Kiri's socket itself; the Linux path is `limes-console setup`/`start`/`down`. On Linux, Kiri
  has no fixed socket path, so `limes-console setup` needs `--socket` / `LIMES_CONSOLE_SOCKET`
  (auto-detection skips Kiri without one).
- **The default WSL distro is the bridge, not a Linux root.** On Windows, Kiri runs its
  engine behind a socket at `/mnt/wsl/kiri/sockets/<distro>/docker.sock`, visible to every
  WSL2 distro. The host entry uses the default distro (`$WSL_DISTRO_NAME`); on this machine
  that is `Ubuntu-20.04`. Kiri also creates a minimal `kiri` distro, but it has no curl,
  python3 or node, so it is not the distro the entry talks through.
- **Bind sources must be daemon-visible.** Kiri's daemon sees Windows drives at
  `/mnt/<letter>` and a distro's root filesystem at `/mnt/wsl/kiri/roots/<distro>`. A path
  such as `/home/you/.limes` inside the distro is *not* `/home/you/.limes` to the daemon.
  The entry computes the daemon view and passes that as `LIMES_LAUNCHER_HOST_HOME` and in
  the bind sources. See [Path mapping](#path-mapping).
- **The console's own container is the only thing the host entry starts.** Session
  containers are created by the console through the socket (`LIMES_LAUNCHER=socket`,
  `LIMES_LAUNCHER_PROFILE=kiri`); the host entry never touches them.
- **Soft stop works through the Engine API.** The agent container runs `limes` as PID 1;
  `POST /api/sessions/{id}/stop` sends `kill?signal=SIGUSR1` through the socket. The old
  "501 like Kubernetes" note from the Kiri-only path is superseded; **Kubernetes** still
  returns 501.
- **Compose is not a launcher backend.** `deploy/compose.yaml` is the single-task
  development/acceptance manifest; durable launches need per-object IDs, ordered
  conditional deletes and label reconciliation, so the console's launchers use Kubernetes
  or the runtime Engine API directly
  ([ADR 0012](adr/0012-kiri-socket-first.md#update-2026-12-19-why-the-host-entry-does-not-apply-compose)).
- **The console image is the unified image.** `limes-console:dev` is the default: the same
  static console + UI + curl + `kubectl` image the K8s Deployment runs. The no-`kubectl`
  slim `limes-console-kiri:dev` remains available with `--image limes-console-kiri:dev`
  (`kubectl` is only needed by the `LIMES_LAUNCHER=k8s` backend; its installed size in
  Alpine 3.20 is 51.8 MiB). An older image built before the socket launcher existed refuses
  `LIMES_LAUNCHER=socket`; rebuild/import the console image with the socket backend before
  the first real run.

## Prerequisites

| what | why |
|---|---|
| Windows with WSL2 and Kiri 0.3.3 running | the Engine API lives on the Kiri WSL socket; `kiri version` shows 0.3.3 and `kiri info` / `kiri engine status` show the engine is up |
| a WSL2 distro the entry can use | the default distro is tried first; it needs `curl` (preferred) or `python3` to talk to the Unix socket |
| Windows Node.js | tested with Node 26.13.1; the entry is standard-library only |
| a console image in Kiri's image store | default `limes-console:dev` (`kiri images`); `--image limes-console-kiri:dev` selects the optional no-`kubectl` slim image; the entry never pulls, so build/import it first |
| a session runtime image in Kiri's image store | default `limes:dev`; override with `--session-image` / `LIMES_LAUNCHER_IMAGE` |
| the provider key in the config dir | default `%APPDATA%\limes\provider.key`; `--config-dir` points elsewhere |

The host entry must run from a checkout (there are no installers or signed binaries).

### The console image

The default image for this path is the unified `limes-console:dev` (`just console-image`),
which carries `git` for P1b repository sources (clone/push run in the console container, never
in the agent; the agent images still have no git; clone/push need egress to the Git remote):

the static MoonBit console + the UI + `curl` (the socket backend speaks HTTP over the Kiri
Unix socket) + `kubectl` for the K8s launcher. The optional slim build
`limes-console-kiri:dev` is the same console without `kubectl` (`WITH_KUBECTL=0`):

- Linux host with the MoonBit toolchain and a static C link: `just console-image-kiri`.
- Windows/macOS (no local static link): from the checkout
  `kiri build -t limes-console-kiri:dev --build-arg WITH_KUBECTL=0 -f deploy/container/Containerfile.console-image .`
  (the `Containerfile.console-image` builder stage compiles the static console).
- The K3s in-cluster console ([Console on Kiri](kiri-console-deploy.md)) needs the full
  `limes-console:dev` because it calls `kubectl`.

### The provider key file

The console image runs `limes-console serve`, so it needs the provider key at
`/config/provider.key`. The entry binds the **config directory** read-only at `/config`.
Create the file with the same layout `limes-console setup` writes — only the key in it —
or point `--config-dir` at an existing config directory:

```powershell
New-Item -ItemType Directory -Force "$env:APPDATA\limes" | Out-Null
Set-Content -NoNewline -Encoding ascii "$env:APPDATA\limes\provider.key" "YOUR_PROVIDER_KEY"
```

If it is missing or empty, `up` fails before any Docker call and prints the key path and
this layout. The config dir and the state dir must be separate and non-nested; the entry
refuses otherwise, because `/state` is shared with session state binds while `/config` is
only for the console. The `provider.key` directory never enters a session container.

## Run it

From the repository root, with Windows Node:

```powershell
node tools/limes-launcher/limes-launcher.mjs up
node tools/limes-launcher/limes-launcher.mjs status
node tools/limes-launcher/limes-launcher.mjs down
```

`up` prints the URL and the token once when the console is healthy:

```text
limes-console: running
URL: http://127.0.0.1:18991/
Token: <64 lower-case hex characters>
The token is shown once and is not written to disk; paste it into the console page.
```

Open the URL and paste the token into the page. The token is generated fresh by every
`up`, is never written to disk by this entry and is not put in the URL. Restarting with
`up` replaces the console container and rotates the token; `down` stops and removes the
console container only (session containers and state files stay). `status` exits 0 while
the console container is running (it also prints a `Health:` line), 1 when it is not
running, and 2 for an error or a same-named container that the launcher does not own.

### Example with explicit directories

```powershell
node tools/limes-launcher/limes-launcher.mjs up `
  --config-dir "$env:APPDATA\limes" `
  --state-dir "$env:USERPROFILE\.limes"
```

`--help` lists every flag and environment fallback. The defaults are: state
`%USERPROFILE%\.limes`, config `%APPDATA%\limes`, image `limes-console:dev`, session
image `limes:dev`, host port `18991` (published on `127.0.0.1` only), health timeout 30 s.
Flags override environment variables; see [the launcher README](../tools/limes-launcher/README.md#defaults-and-options).

### Flags that matter here

| flag | why |
|---|---|
| `--state-dir DIR` | state directory (`LIMES_HOME` on the host, not the container); default `%USERPROFILE%\.limes` |
| `--config-dir DIR` | directory holding `provider.key`; default `%APPDATA%\limes` |
| `--image IMAGE` | console image; default `limes-console:dev` (unified); `limes-console-kiri:dev` is the optional no-`kubectl` slim image; never pulled |
| `--session-image IMAGE` | runtime image for sessions the console launches; default `limes:dev` |
| `--api-base URL` | provider API base for launched sessions, including `/v1`; e.g. `http://host.docker.internal:3425/v1` (inside Kiri a Windows-loopback provider is reachable through `host.docker.internal`, not the container's `127.0.0.1`) |
| `--api-style STYLE` | `openai`, `anthropic` or `auto` for the provider wire style |
| `--wsl-distro NAME` | use a distro other than the default, or one whose socket you navigated to manually |
| `--restart POLICY` | restart policy for the console container: `no`, `always`, `unless-stopped` (default) or `on-failure[:N]`; env `LIMES_CONSOLE_RESTART` |
| `--socket PATH` | non-default Kiri socket path **inside WSL** |
| `--port PORT` | change the loopback host port (default 18991) |
| `--name NAME` | use another container name (default `limes-console`) when running more than one |

`--api-base`/`--api-style` configure the provider; the model stays a per-session choice. In the
New-session form enter it in the model field (for example `zai/glm-5.3`); the API equivalent is
the `model` property of the `POST /api/sessions` body. The host entry does not set a global model.

## What `up` creates

The container is named `limes-console` by default and is created from the image's own
entrypoint and `USER 1000`. It carries three ownership labels:

| label | value |
|---|---|
| `app.kubernetes.io/name` | `limes` |
| `limes/console-managed-by` | `limes-launcher` |
| `limes/console-role` | `console` |

(Linux `limes-console start` writes `limes/console-managed-by=limes-console`; both entries
recognise only their own labels and refuse a foreign `limes-console`.) `up` replaces an
existing container only when all three labels match; `down` verifies them before removing
anything. A same-named container without those labels is foreign: `up` and `down` refuse,
`status` exits 2. Session containers carry different labels (`limes/session`,
`limes/managed-by=console`) and are never stopped or removed here.

| bind source (daemon-visible) | in the container | mode |
|---|---|---|
| state directory | `/state` | `rw` |
| config directory | `/config` | `ro` |
| Kiri Docker socket | `/var/run/docker.sock` | `ro` |

| console environment | value |
|---|---|
| `LIMES_CONSOLE_TOKEN` | fresh 64-hex token for this `up` |
| `LIMES_CONSOLE_LISTEN` | `0.0.0.0:18991` (the published port is reached over the bridge) |
| `LIMES_HOME` | `/state` |
| `LIMES_UI_DIST` | `/ui` |
| `LIMES_LAUNCHER` | `socket` |
| `LIMES_LAUNCHER_PROFILE` | `kiri` |
| `LIMES_LAUNCHER_SOCKET` | `/var/run/docker.sock` |
| `LIMES_LAUNCHER_HOST_HOME` | the daemon-visible state path (see below) |
| `LIMES_LAUNCHER_NETWORK` | `limes-console-net` |
| `LIMES_LAUNCHER_MCP_INTERNAL_URL` | `http://limes-console:18991` |
| `LIMES_MCP_INTERNAL_TOKEN` | fresh service token for the console ↔ gateway lease/MCP channel |
| `LIMES_PROVIDER_KEY_FILE` | `/config/provider.key` |
| `LIMES_LAUNCHER_IMAGE` | the session image |
| `LIMES_LAUNCHER_API_BASE` / `LIMES_LAUNCHER_API_STYLE` | passed when set (`--api-base`, `--api-style`) |
| `LIMES_HOST_BRIDGE_URL` / `LIMES_HOST_BRIDGE_TOKEN` | the local host bridge's loopback URL and per-`up` 64-hex token, **only when the P2 bridge started** (never printed/persisted; `GET /api/host` returns them as `host_bridge`; absent → `host_bridge: null`) |

The Windows entry does not yet expose flags for mounting an MCP registry file/secrets
directory into the console container (the Linux bootstrap does, via `LIMES_MCP_CONFIG_FILE`
and `LIMES_MCP_SECRETS_DIR`), and it does not forward the operator label/quota/retention
variables (`LIMES_CONSOLE_TOKEN_USER`, `LIMES_MAX_SESSIONS_PER_OWNER`,
`LIMES_MAX_SPEND_USD_PER_OWNER`, `LIMES_RETENTION_DAYS`) or the nine file-I/O limits
(`LIMES_MAX_UPLOAD_BYTES`, `LIMES_MAX_SESSION_SOURCE_BYTES`, `LIMES_MAX_SOURCES`,
`LIMES_MAX_ARTIFACT_BYTES`, `LIMES_MAX_ARTIFACTS`, `LIMES_UPLOAD_TTL_SECONDS`,
`LIMES_MAX_PREVIEW_BYTES`, `LIMES_MAX_TREE_ENTRIES`, `LIMES_MAX_TREE_DEPTH`) the way Linux
`start` does; it wires
the network, the internal URL and the internal token, so provider leasing works out of the
box and MCP/operator/file-limit settings need an extended host entry or a hand-run container.
Keep the registry/secrets outside the state directory. Session file I/O itself (attach files,
`sources/`, `outputs/`, artifacts, `GET /api/host` with `files: true`) works on this path
because the state directory at `/state` holds upload staging, `console.db` (file-facts
metadata + launches/audit), the snapshot blobs under `files/<session>/artifacts/`, the
materialized seeds and the session record; the agent's `/state` bind is read-only, so it can
read them but cannot write them. Since v0.20.0 **`up` also starts the local-only P2 host
bridge** ([ADR 0034](adr/0034-local-host-bridge.md)) as a detached child, passes its
`LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` to the console only when healthy, and
`down` stops it (even when the console container is absent) and removes
`<state-dir>/host-bridge.json` (`0600`, `{pid,url,origins,started_at}`, no token). So on
Windows/Kiri `GET /api/host` reports `host_bridge: {"url","token"}` and the UI offers **Open a
folder…** / **Save to folder…**; a failed bridge warns and continues with `host_bridge: null`.
The bridge reads the host-side `LIMES_HOST_BRIDGE_PICKER` (override for tests/headless; default
is a PowerShell `FolderBrowserDialog`) and `LIMES_HOST_BRIDGE_MAX_*` limits. It is local-only:
there is no bridge on K8s (`host_bridge: null`). See
[The local host bridge (P2)](local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder).
The entry also does not set
`LIMES_AUDIT_FILE`: the console defaults to `<home>/audit/usage.jsonl`
(`/state/audit/usage.jsonl` inside the container), so the socket launcher mounts
`<state>/audit` at `/audit` in the gateway only — the same ledger path Linux `start` fixes.

The socket file is `root:docker` mode `0660` on the WSL side (gid 1001 on this
machine). Kiri's bind mount presents it inside the console container as `root:root`
`0660` even when the host gid is passed to `GroupAdd`; uid 1000 is not in group 0 by
default. The entry therefore adds both the socket's numeric gid and `0` as supplementary
groups (`HostConfig.GroupAdd: ["1001", "0"]`, deduplicated). This does not change the
image's `User` (still uid 1000); the root *group* is what the mounted socket requires.
The state directory therefore has to be writable by uid 1000. The default
Windows-profile directory works through Kiri's drvfs mount; a state directory inside the
WSL distro should be created/owned by the WSL user (uid 1000).

The create body also sets `HostConfig.RestartPolicy` from `--restart` (default
`unless-stopped`): if the console process exits, the runtime restarts it with the same
environment — same token, same `/state` — while `down` or an explicit stop does not.
Session containers never get a restart policy; they are one-shot tasks.

`up` publishes `127.0.0.1:<port>` to the console's `18991/tcp`, polls
`GET http://127.0.0.1:<port>/api/health` until it returns HTTP 200 with `{"ok":true}`,
and prints the token only after that. A failed start or unhealthy start prints the tail of
the container's logs with the token redacted, removes the new container, and exits 2. The
entry never pulls images: a missing console image is an error naming `--image`.

**Soft stop** works on this path: the console sends Engine API
`POST /containers/<agent>/kill?signal=SIGUSR1` to the agent container (where `limes` is PID
1), so `POST /api/sessions/{id}/stop` returns 200 and the in-flight command stops with exit
130. Kubernetes stays 501; `up` does not change this — it is the socket launcher's job.

## Continuing the conversation

For a **finished socket session** (`done`, `failed` or interrupted with the session lock
free), typing in the message box continues the conversation: `POST /api/sessions/{id}/messages`
detects that no host is running, recovers `LIMES_MODEL` from the previous agent container, then
verifies labels, removes the exited gateway and agent, and launches a fresh sibling pair for the
same session id with the message as the new task. The host's documented
`limes run --session <id>` behavior keeps the transcript, starts/counters and the ephemeral work
copy, so the next answer still knows what was said before. The response carries
`{"ok":true,"continued":true}`; the UI reloads the timeline and resumes its facts polling.

While the session is actually running, the same endpoint keeps its original meaning: one line is
appended to `human/inbox.jsonl` and the agent reads it at a turn boundary. A session removed with
Delete has a stopped marker and is refused with 409 instead of being resurrected. Only the
socket launcher replaces idle containers; other launchers still use the inbox-only path.

## Path mapping

There are three views of a directory. Only the last one is valid in a bind source:

| view | example |
|---|---|
| what you type on Windows | `C:\Users\you\.limes` |
| inside the WSL distro | `/mnt/c/Users/you/.limes` |
| what Kiri's daemon sees | `/mnt/c/Users/you/.limes` |

For a directory that lives in a WSL distro, the daemon path is different:

| what you type | inside the distro | daemon-visible bind source |
|---|---|---|
| `\wsl.localhost\Ubuntu-20.04\home\you\.limes` | `/home/you/.limes` | `/mnt/wsl/kiri/roots/Ubuntu-20.04/home/you/.limes` |
| `/home/you/.limes` | `/home/you/.limes` | `/mnt/wsl/kiri/roots/Ubuntu-20.04/home/you/.limes` |
| `C:\work\limes\build\state` | `/mnt/c/work/limes/build/state` | `/mnt/c/work/limes/build/state` |

`wslpath -u` converts Windows drive paths; WSL paths get the
`/mnt/wsl/kiri/roots/<distro>` prefix unless they are already daemon-visible
(`/mnt/<letter>/...` or `/mnt/wsl/kiri/roots/...`). `LIMES_LAUNCHER_HOST_HOME` is always
the daemon-visible state path, because the console's socket launcher derives the
session state bind sources from it.

On this machine the socket is `/mnt/wsl/kiri/sockets/Ubuntu-20.04/docker.sock` and the
rootfs prefix is `/mnt/wsl/kiri/roots/Ubuntu-20.04`.

The entry refuses state/config that are the same directory or nested either way, and
refuses a filesystem root, drive root, distro-rootfs root or shared home
(`%USERPROFILE%` itself, `/home/<user>`) as the state or config directory. State is
mounted read-write at `/state`; do not put unrelated files in it — the console and the
state binds its sessions get can see them.

**State root, `console.db` and WAL (ADR 0032).** The console's structured control-plane store
`<home>/console.db` is SQLite in WAL mode, and WAL needs a **local POSIX filesystem**. The
state root must therefore live on a WSL ext4/Kiri volume, not a Windows DrvFs bind mount
(`/mnt/c/...`): the default Windows state directory `%USERPROFILE%\.limes` maps to a DrvFs
path under Kiri and is **not** suitable. Give `--state-dir` (or `LIMES_HOME`) a directory
inside the WSL distro's ext4 rootfs (for example `/home/you/.limes`, passed as a WSL path or
`\\wsl.localhost\<distro>\home\you\.limes`) or a Kiri-managed ext4 volume. If WAL is refused,
the console fails at startup with a clear error naming the path; there is no fallback journal
mode. `console.db` (+ `-wal`/`-shm`) is created `0600` and is at **schema v4** (P1a adds
`human_files` and `artifacts.from = 'declared'`; P1b adds Git columns on `sources`,
`file_sessions.mode='repo'` and `projects`; tool sedimentation adds `tools`, `tool_builds`,
`capability_grants` and append-only `control_events`; a v1/v2/v3 DB migrates on open, rows
preserved; an older console refuses a newer DB, so take a backup before upgrading if you may
need the old binary). The agent's `/state` bind is read-only, so it can read but not write the DB, the
`files/<session>/` snapshot blobs or the human channel; human files live under
`<home>/human/<session>/files/` (dirs `0755`/files `0644` so the agent can read them even as a
different uid under the root bootstrap; not secret) and are read-only at `/human/files/…` in
the agent. P1b repository/project seeds clone into `<home>/workspaces/<session>/` (including
`.git`); a project's instructions are written to `<home>/human/<session>/project.md` and read
at `/human/project.md`. For HTTPS Git remotes, put **`git.token`** (`0600`) in the config dir
beside `provider.key`: the Kiri entry and `limes-console start` mount the config dir read-only
at `/config` and pick up `/config/git.token`, while neither forwards `LIMES_GIT_TOKEN`,
`LIMES_GIT_TOKEN_FILE` or `LIMES_GIT_USERNAME` from the host env (use a hand-run console or
Kubernetes for those, or for a non-default username). The token is console-side only and never
in the DB, sources, logs or the agent. Projects, Git source rows and tool records are in
`console.db` (schema v4). The tool env (`LIMES_TOOLHOST_URL`, `LIMES_TOOL_AUTO_GLOBAL`,
`LIMES_TOOL_PROPOSALS`) is forwarded by `limes-console start`/the env-driven `serve`; the
Windows/Kiri launcher's forwarding gap for newer env is noted in its README. The DB is
one replica only — do not run two consoles against the same state root. Legacy
`launches.jsonl`/`console-audit.jsonl`/`files/<s>/sources.json`/`artifacts.json` are imported
once on first open and renamed `.imported`; back up `console.db` with SQLite `.backup`/`VACUUM
INTO`, or stop the console and copy DB + `-wal`/`-shm` together (copying only the DB while it
runs can lose committed transactions), and include `files/`, `workspaces/` (upload and repo
seeds, `.git`), `human/` (human files and `project.md`) and `sessions/` in the backup set. A
`human_files` row and its human-channel bytes must be restored together; `projects`/Git rows
are in the DB, pushed branches live in the remote, and `git.token` in the config dir is a
separate secret.

## Socket discovery and overrides

With no `--wsl-distro`, the entry runs a tiny probe **in the default WSL distro** (via
`wsl.exe --exec sh -c ...`, never a shell-joined argument list): it reads
`$WSL_DISTRO_NAME` and lists `/mnt/wsl/kiri/sockets/*/docker.sock` sockets. If the default
distro's socket exists it is used; if it does not but exactly one socket directory exists,
that one is used; several candidates produce an error asking for `--wsl-distro`. No
socket at all points at `kiri engine start`. The socket's group id is read with
`stat -c %g` and used as `GroupAdd`.

`--wsl-distro NAME` skips the probe and assumes `/mnt/wsl/kiri/sockets/NAME/docker.sock`
unless `--socket PATH` says otherwise. `--socket` is a path **inside WSL**, not a Windows
path. The distro must have `curl` (preferred) or `python3`; the entry runs the request
body over stdin to `curl --unix-socket` (or a small `python3` HTTP-over-Unix-socket
script), so there is no shell quoting of JSON or tokens.

The minimal `kiri` distro has neither curl nor python3 and is not the default probe
target; the socket directory's name (`Ubuntu-20.04` here) is the ordinary user distro.

## Verification

Offline tests (no Kiri, key or container needed):

```powershell
node --test tools/limes-launcher/test
```

CI runs that suite, builds both console images (`just console-images` with `PODMAN=docker`)
and asserts the Kiri-slim image carries the console, UI and curl but no `kubectl`, while the
full image keeps `kubectl`, and that the console runs on Alpine (`--help`). The Docker/CI-only
`tests/console_container_tests.sh` exercises the containerized console + socket launcher on
Docker (not Kiri): container labels/network/env/mounts, session create/delete, `down`, and
soft stop when a mock LLM is reachable.

They cover argument parsing and environment fallbacks, the Windows/WSL/daemon path
mapping and refusals, the create payload, labels and restart policy, log demuxing/redaction, the curl and
python3 transports, the health probe (a real loopback HTTP server), and `up`/`down`/
`status` flow (replacement, foreign-container refusal, health failure with rollback and
redacted logs, token printed once, exit codes).

Live checks on the authoring machine (Windows, WSL2 Ubuntu-20.04, Node 26.13.1, Kiri
0.3.3, socket `root:docker` gid 1001):

- `node tools/limes-launcher/limes-launcher.mjs status` auto-detected the Kiri socket and
  reported `limes-console: not running (no such container)` (exit 1).
- The Docker API facts the entry relies on were probed with a throwaway
  `python:3.12-alpine` container: a published `127.0.0.1` port was reachable from Windows
  and writes to both a `/mnt/c/...` bind and a WSL-path bind succeeded. The probe container
  was removed. A later check of the real console container showed its socket as
  `root:root` `0660`, so the entry adds group `0` alongside the host socket gid.
- Through the entry's own `WslHost` + `DockerClient` against the live socket, a throwaway
  labelled `alpine:3.20` container came back from `inspect` with the three ownership
  labels under `Config.Labels`, its loopback binding under `NetworkSettings.Ports` (and
  `HostConfig.PortBindings`), `stop` moved it to `exited`, and `remove` made `inspect`
  return null. That probe container was removed too.
- With the pre-socket `limes-console:dev` image (built 2026-12-14), `up` created and
  started the container, captured its `LIMES_LAUNCHER must be ... got "kiri-socket"` log
  with the token redacted, removed the container and exited 2; `status` then reported it
  absent. This exercises the create/start/log/rollback path, not a successful console
  start.
- After rebuilding the console image from the socket-capable tree (the local tag later
  became `limes-console-kiri:dev`, same console) and starting it with `up`,
  `GET /api/health` returned 200 and the console used the mounted socket: inside the
  container `id` showed uid 1000 with groups 0/1000/1001 and `stat /var/run/docker.sock`
  showed `660 0 0`. `kiri ps` showed the sibling containers running. `POST /api/sessions/*/stop`
  returned the then-documented 501 (no shared PID namespace) — **that note predates the
  socket-launcher soft stop**, which now sends `kill?signal=SIGUSR1` through the Engine API
  and is covered by unit tests and the CI smoke; a fresh live Kiri soft-stop run should be
  recorded before calling it proven on Kiri. `DELETE /api/sessions/*` returned 200 and
  removed both containers.
- The first real-provider run completed the model call but every shell command failed with
  ENOENT: the console pre-creates the bind-mount source `ephemeral/<session>`, and the host
  treats an existing session directory as a resumed run without creating its missing
  `work` directory. `SocketLauncher::start` now seeds `ephemeral/<session>/work` from the
  read-only seed before the agent starts.
- After that fix, the full console → Kiri socket → sibling agent/gateway → provider path was
  exercised with `--api-base http://host.docker.internal:3425/v1 --api-style openai` and
  model `zai/glm-5.3` (provider key from the temporary config, not recorded here).
  `POST /api/sessions` returned 201; the session became `done` in 3 turns with summary
  `KIRI_GLM_OK`; `exec.jsonl` recorded `printf KIRI_GLM_OK` with workdir
  `/state/ephemeral/kiri-glm-3/work`, exit 0. A successful provider answer and real shell
  execution through this path are now verified.
- Multi-turn was checked on an isolated console: after an initial turn ending in summary
  `STORED`, a message POST returned `{"ok":true,"continued":true}`; the same session id
  resumed with the recovered model, accumulated from 3 to 5 turns, and finished with summary
  `42` from the earlier context. The original GPU/session state files were kept; only the
  exited gateway/agent containers were replaced. That test console and its state were removed.
  See [verification](verification.md) for the repository-wide evidence table and
  [limitations](limitations.md) for what is not yet proven.

## MCP credential broker on Kiri

The host entry creates the `limes-console-net` Docker network and starts the console on it
with `LIMES_LAUNCHER_NETWORK=limes-console-net`. Session containers join the same network;
each gateway reaches the console at `http://limes-console:18991`, presents
`LIMES_MCP_INTERNAL_TOKEN`, and leases only the MCP servers allowed for its session. The
provider/MCP credentials never enter the agent container. The internal console endpoint is
not published on the host. The network is created once and left in place by `down`; it
carries no credentials. The operator-run toolhost joins `limes-console-net` and is registered
at `http://limes-toolhost:19876/mcp`; mounting an MCP registry file into the console container
is not yet a `limes-launcher` flag (see [Run it](#run-it)).

## Security notes and limits

- **Kiri is root-equivalent.** The console container mounts the Docker socket and can
  create or remove containers with host-level authority; the console token is therefore a
  root-equivalent bearer credential. Give it only to the operator, keep the published port
  on loopback, and do not expose the console without a TLS proxy in front.
- The token is printed once by `up` and not written to disk by the launcher. It is in the
  container's environment, so `docker inspect` (and anyone with the Docker socket) can
  read it; the launcher redacts it from failure log excerpts and never puts it in a URL or
  argv. There is no TLS in the console process.
- The provider key is mounted read-only at `/config` in the console container only, and is
  never part of a session bind; `LIMES_PROVIDER_KEY_FILE=/config/provider.key` is passed to
  the console's launcher, which passes the key to the session's gateway sidecar only. The
  config dir must be outside the state dir (enforced).
- Session containers created through the socket backend keep running when the console is
  replaced or taken down; `down` stops the P2 host bridge and removes only the console
  container. The console container
  itself is created with a restart policy (`--restart`, default `unless-stopped`), so the
  runtime restarts it after an exit with the same environment and token; `down`/stop does
  not restart it. **Kiri 0.3.3's Engine API has not been exercised for restart policies**,
  and a reboot or `kiri engine restart` is outside any container policy: after either,
  check `status`/`up`. An unhealthy-but-running console is not restarted by the runtime
  (there is no health-based supervisor); `up` probes health at start only. Session
  containers are never auto-restarted.
- **P2 host bridge on Windows/Kiri.** `up` starts the bridge child and `down` stops it; the
  Node bridge/protocol/walker tests and the detached-child smoke run on Linux with a scripted
  picker, and the PowerShell `FolderBrowserDialog` command construction is unit-tested and
  injectable, but no Windows CI runner or live Windows desktop picker test is recorded from
  this tree. If the bridge cannot start, `up` warns and continues with `host_bridge: null`;
  `LIMES_HOST_BRIDGE_PICKER` can substitute a scripted/custom picker.
- The entry targets Windows and drives `wsl.exe`; it rejects other platforms. It is not
  an installer or signed binary. Only the default distro, the socket/GroupAdd/port paths
  and Kiri 0.3.3 on x86_64 were exercised; other WSL distros, arm64 and other Kiri
  versions are untested. Docker/Podman/Kubernetes runtimes are separate paths; the Linux
  `limes-console start` bootstrap is the same shape on the other side of the host entry and
  is not exercised by this Windows entry.

## Related

- [Launcher README](../tools/limes-launcher/README.md) — flags, payload, path rules, tests and the code map.
- [Local-first console](local-first.md) — the Linux `limes-console setup`/`start`/`down`
  bootstrap for the same containerized shape.
- [The console](../console/README.md) — API, launcher backends (`socket` included), token auth.
- [Console on kiri](kiri-console-deploy.md) — building the console image and the k3s channel.
- [Operations](operations.md), [Limitations](limitations.md), [Verification](verification.md).
- [ADR 0030](adr/0030-containerized-console-and-socket-launcher.md) — the unified shape.
