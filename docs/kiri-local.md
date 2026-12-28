# Limes console on Windows with Kiri (WSL socket)

This is the Windows + **Kiri 0.3.4** path to the Limes console: the same containerized
deployment shape as Linux ([local-first](local-first.md)), with the **legacy Kiri 0.3.3
layout retained**. A small Node.js host entry starts the `limes-console` container through
Kiri's Docker-compatible Engine API: on 0.3.4 the daemon runs in the `kiri` WSL distro,
serves `/run/kiri/docker.sock`, and also relays over the Windows named pipe `\\.\pipe\kiri`,
which Node speaks HTTP to directly (no `curl`/`python3` in WSL). Legacy 0.3.3 exposes
`/mnt/wsl/kiri/sockets/<distro>/docker.sock` inside WSL and the entry uses `curl`/`python3`
there. The container mounts the socket and runs `LIMES_LAUNCHER=socket` +
`LIMES_LAUNCHER_PROFILE=kiri` to create sibling session containers, needing no Docker CLI in
the image and no host `kiri` in its PATH. The console server never runs on the host; only the
Windows host entry and path mapping differ from Linux.

The host entry is [tools/limes-launcher/limes-launcher.mjs](../tools/limes-launcher/README.md)
(Node.js standard library only; no npm dependencies); Linux's equivalent is
`limes-console setup`/`start`/`down`. Launcher/API contract: [the console README](../console/README.md);
decision: [ADR 0030](adr/0030-containerized-console-and-socket-launcher.md) (generalizing
[ADR 0012](adr/0012-kiri-socket-first.md)).

## On this page

- **Setup:** [What is different on this path](#what-is-different-on-this-path) · [Prerequisites](#prerequisites) · [The console image](#the-console-image) · [The config directory and secret store](#the-config-directory-and-secret-store)
- **Run:** [Run it](#run-it) · [Flags that matter here](#flags-that-matter-here) · [What `up` creates](#what-up-creates) · [Continuing the conversation](#continuing-the-conversation)
- **Paths and limits:** [Path mapping](#path-mapping) · [Socket discovery and overrides](#socket-discovery-and-overrides) · [Verification](#verification) · [MCP credential broker on Kiri](#mcp-credential-broker-on-kiri) · [Security notes and limits](#security-notes-and-limits) · [Related](#related)

## What is different on this path

- **This page covers the Windows/Kiri path.** `tools/limes-launcher` drives `wsl.exe` on
  Windows and discovers Kiri's socket itself; the same Node entry also supports macOS with
  Docker Desktop/OrbStack/Colima ([tools/limes-launcher/README.md](../tools/limes-launcher/README.md#macos-docker-desktop-orbstack-colima)).
  On Linux use `limes-console setup`/`start`/`down` (Kiri has no fixed socket path, so `setup`
  needs `--socket` / `LIMES_CONSOLE_SOCKET`).
- **Kiri 0.3.4 runs its engine in the `kiri` WSL distro; legacy 0.3.3 sockets are still
  found.** On 0.3.4 the socket is `/run/kiri/docker.sock` inside the `kiri` distro (and the
  Engine API is relayed over `\\.\pipe\kiri`). With no `--wsl-distro` the entry probes the
  default distro (`$WSL_DISTRO_NAME`), and if that finds neither the 0.3.4 socket nor a legacy
  socket directory it probes the `kiri` distro by name. A legacy 0.3.3 socket is
  `/mnt/wsl/kiri/sockets/<distro>/docker.sock`, visible to every WSL2 distro; its minimal
  `kiri` distro has no curl, python3 or node and is not that probe target.
- **Bind sources are daemon-visible.** On Kiri 0.3.4 there is no shared roots mount, and a
  WSL path binds **directly** (identity: the chosen `kiri` distro's `/home/you/.limes` is the
  daemon's `/home/you/.limes`). Legacy Kiri 0.3.3's daemon sees Windows drives at
  `/mnt/<letter>` and a distro's root at `/mnt/wsl/kiri/roots/<distro>`, so `/home/you/.limes`
  maps to `/mnt/wsl/kiri/roots/<distro>/home/you/.limes`. A layout with neither a roots mount
  nor direct mapping falls back to named state/config/secrets volumes
  (`limes-console-state`, `limes-console-config`, `limes-console-secrets`). The console runs
  as `0:0` on both direct and fallback layouts so a DrvFs config/secrets directory stays
  usable; sessions stay `LIMES_LAUNCHER_USER` (default `1000:1000`). The entry computes the
  daemon view for `LIMES_LAUNCHER_HOST_HOME` and the bind
  sources ([Path mapping](#path-mapping)).
- **The host entry starts only the console container;** session containers come from the
  console through the socket (`LIMES_LAUNCHER=socket`, `LIMES_LAUNCHER_PROFILE=kiri`).
- **Soft stop works through the Engine API.** The agent container runs `limes` as PID 1;
  `POST /api/sessions/{id}/stop` sends `kill?signal=SIGUSR1` through the socket. The old
  "501 like Kubernetes" note is superseded; **Kubernetes** still returns 501.
- **Compose is not a launcher backend.** `deploy/compose.yaml` is single-task only; durable
  launches need per-object IDs, ordered conditional deletes and label reconciliation, so
  launchers use Kubernetes or the Engine API
  ([ADR 0012](adr/0012-kiri-socket-first.md#update-2026-12-19-why-the-host-entry-does-not-apply-compose)).

## Prerequisites

| what | why |
|---|---|
| Windows with WSL2 and Kiri 0.3.4 (or legacy 0.3.3) running | the Engine API lives on the Kiri native socket/named pipe (0.3.4) or WSL socket (0.3.3); `kiri version` shows the version and `kiri info` / `kiri engine status` show the engine is up |
| a WSL2 distro the entry can use | on Kiri 0.3.4 Node talks to `\\.\pipe\kiri` directly (no `curl`/`python3` needed in WSL); a legacy 0.3.3 socket needs `curl` (preferred) or `python3` in the default distro |
| Windows Node.js | tested with Node 26.13.1; the entry is standard-library only |
| a console image in Kiri's image store | default `limes-console:dev` (`kiri images`): the local slim console image (no `kubectl`); the entry never pulls, so build/import it first |
| a session runtime image in Kiri's image store | default `limes:dev`; override with `--session-image` / `LIMES_LAUNCHER_IMAGE` |
| a writable config directory (no key required) | default `%APPDATA%\limes`; `--config-dir` points elsewhere. `up` creates it and its `0700` `secrets/` store; providers, MCP servers, skills and secrets are configured in the console. |

The host entry must run from a checkout (there are no installers or signed binaries).

### The console image

The default image for this path is the unified `limes-console:dev` (`just console-image`):
the static MoonBit console + UI + `curl` (the socket backend speaks HTTP over the Kiri Unix
socket) + `kubectl` for the K8s launcher, plus `git` for P1b repository sources (clone/push
run in the console, never the agent; agent images have no git; clone/push need egress to the
Git remote). The local image `limes-console:dev` is the slim console (no `kubectl`;
`kubectl` is only needed by `LIMES_LAUNCHER=k8s`, installed size 51.8 MiB on Alpine 3.20; the
Kubernetes image is `limes-console-k8s:dev` / the published GHCR console image); an image built
before the socket launcher refuses `LIMES_LAUNCHER=socket`, so rebuild/import it first:

- Linux host with MoonBit and a static C link: `just console-image`.
- Windows/macOS (no local static link): from the checkout
  `kiri build -t limes-console:dev -f deploy/container/Containerfile.console-image .`
  (its builder stage compiles the static console; add `--build-arg WITH_KUBECTL=1` only for
  a Kubernetes image).
- The parked Kiri/K3s in-cluster channel is archived under [archive/k3s](../archive/k3s/README.md);
  it needed the full console image (with `kubectl`) and is not part of the local path.

### The config directory and secret store

No provider key is needed (ADR 0035): the console image runs `limes-console serve` with provider
leasing enabled and owns providers, MCP servers, skills and secrets in `console.db` + its secret
store. `up` creates the config directory and its `0700` `secrets/` store under WSL, binds the
**config directory** read-only at `/config` and `<config>/secrets` read-write at
`/config/secrets` (the console container only), and creates the state directory. An optional
`<config>/git.token` (`0600`) serves HTTPS repository sources and skill import:

```powershell
# optional Git token; no provider key file is read or written
New-Item -ItemType Directory -Force "$env:APPDATA\limes" | Out-Null
Set-Content -NoNewline -Encoding ascii "$env:APPDATA\limes\git.token" "YOUR_GIT_TOKEN"
```

The config and state dirs must be separate and non-nested; the entry refuses otherwise, because
`/state` is shared with session state binds while `/config` and `/config/secrets` are only for the
console. Neither directory enters a session container; the agent never mounts the secret store.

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

Open the URL and paste the token into the page. The token is generated fresh by every `up`,
never written to disk or put in the URL. Restarting with `up` replaces the console container
and rotates the token; `down` stops and removes the console container only (session containers
and state files stay). `status` exits 0 while the console container runs (it also prints a
`Health:` line), 1 when not running, and 2 for an error or a same-named foreign container.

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
| `--config-dir DIR` | config directory (`git.token`, console-owned `secrets/`); default `%APPDATA%\limes` |
| `--image IMAGE` | console image; default `limes-console:dev` (local slim, no `kubectl`); never pulled |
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

The container is named `limes-console` by default, created from the image's own entrypoint and
`USER 1000`, with three ownership labels:

| label | value |
|---|---|
| `app.kubernetes.io/name` | `limes` |
| `limes/console-managed-by` | `limes-launcher` |
| `limes/console-role` | `console` |

(Linux writes `limes/console-managed-by=limes-console`.) `up` replaces an existing container
only when all three match; `down` verifies them first. A same-named container without the
labels is foreign: `up`/`down` refuse and `status` exits 2. Session containers carry other
labels (`limes/session`, `limes/managed-by=console`) and are never touched here.

| bind source (daemon-visible) | in the container | mode |
|---|---|---|
| state directory | `/state` | `rw` |
| config directory (`git.token`, `config.json`) | `/config` | `ro` |
| `<config>/secrets` (console secret store) | `/config/secrets` | `rw` |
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
| `LIMES_LAUNCHER_HOST_HOME` | the daemon-visible state path: the WSL state path itself on Kiri 0.3.4 (direct bind), `/mnt/wsl/kiri/roots/<distro>/...` on legacy 0.3.3, or the volume `Mountpoint` on the volume fallback (see below) |
| `LIMES_LAUNCHER_NETWORK` | `limes-console-net` |
| `LIMES_LAUNCHER_MCP_INTERNAL_URL` | `http://limes-console:18991` |
| `LIMES_MCP_INTERNAL_TOKEN` | fresh service token for the console ↔ gateway lease/MCP channel |
| `LIMES_LAUNCHER_PROVIDER_LEASE` | `1` — the local gateway always leases from the console (no `provider.key`) |
| `LIMES_CONSOLE_SECRETS_DIR` | `/config/secrets` (the console-owned secret store) |
| `LIMES_CONSOLE_CONFIG_DIR` | `/config` (config-dir `git.token` fallback) |
| `LIMES_TOOLHOST_IMAGE` | managed toolhost image (`LIMES_TOOLHOST_IMAGE` on the host; default `limes-toolhost:dev`) |
| `LIMES_PERSON_LABEL` | passed when set on the host (default in the console: `person`) |
| `LIMES_LAUNCHER_IMAGE` | the session image |
| `LIMES_LAUNCHER_API_BASE` / `LIMES_LAUNCHER_API_STYLE` | passed when set (`--api-base`, `--api-style`) |
| `LIMES_HOST_BRIDGE_URL` / `LIMES_HOST_BRIDGE_TOKEN` | loopback URL and per-`up` 64-hex token, **only when the P2 bridge started**; exposed by `GET /api/host` as `host_bridge`; absent → `host_bridge: null` |

ADR 0035 closes the old registry/provider-key/toolhost gap: there is no registry/secrets mount
or tool env to forward, because providers, MCP servers, skills, secrets and the managed
`limes-toolhost` container are console-side; the entry forwards `LIMES_PERSON_LABEL` and
`LIMES_TOOLHOST_IMAGE` and mounts the secret store. **Environment parity:** `up` now forwards the
same optional knobs as Linux `start` — `LIMES_MAX_SESSIONS_PER_OWNER`,
`LIMES_MAX_SPEND_USD_PER_OWNER`, `LIMES_RETENTION_DAYS`, the nine file-I/O limits
(`LIMES_MAX_UPLOAD_BYTES`, `LIMES_MAX_SESSION_SOURCE_BYTES`, `LIMES_MAX_SOURCES`,
`LIMES_MAX_ARTIFACT_BYTES`, `LIMES_MAX_ARTIFACTS`, `LIMES_UPLOAD_TTL_SECONDS`,
`LIMES_MAX_PREVIEW_BYTES`, `LIMES_MAX_TREE_ENTRIES`, `LIMES_MAX_TREE_DEPTH`),
`LIMES_TOOLHOST_URL`, `LIMES_TOOL_AUTO_GLOBAL`, `LIMES_TOOL_PROPOSALS`, and
`LIMES_LAUNCHER_USER` (`uid:gid`, validated) — plus fixed `LIMES_AUDIT_FILE=/state/audit/usage.jsonl`
and `LIMES_LAUNCHER_SELINUX=off`. `LIMES_GIT_TOKEN*` are not forwarded (use `<config>/git.token`).
It wires the network, internal URL and token, so provider leasing and MCP leases
work; `LIMES_TOOLHOST_IMAGE` lets the console start the managed toolhost from a published tag.
Session file I/O works (`/state` holds upload staging, `console.db`, snapshot blobs, seed
`skills/`, and the session record; the agent's bind is read-only). Since v0.20.0 **`up` also starts the local-only P2 host bridge**
([ADR 0034](adr/0034-local-host-bridge.md)) as a detached child, passes
`LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` to the console only when healthy, and `down`
stops it: SIGTERM, then SIGKILL where the platform supports it (`process.platform !== "win32"`),
and `<state-dir>/host-bridge.json` (`0600`, fields in
[operations](operations.md#local-host-bridge), no token) is removed only once the process is
gone; if it survives, the state file is kept and a warning names the pid. Linux `start`/`down`
apply the same SIGTERM→SIGKILL and state-retention rule. Windows/Kiri therefore report
`host_bridge: {"url","token"}` and offer **Open a folder…** / **Save to folder…**; a failed
bridge warns and continues with `host_bridge: null`. It reads host-side
`LIMES_HOST_BRIDGE_PICKER` (default PowerShell `FolderBrowserDialog`) and
`LIMES_HOST_BRIDGE_MAX_*`, local-only (K8s: `host_bridge: null`); flow:
[local-first](local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder). The
entry sets `LIMES_AUDIT_FILE=/state/audit/usage.jsonl`, so the socket launcher mounts
`<state>/audit` at `/audit` in the gateway only — the same ledger path Linux `start` fixes.

The socket is `root:docker` `0660` on the WSL side (gid 1001 here; `/run/kiri/docker.sock` on
Kiri 0.3.4, bound into the console at `/var/run/docker.sock`). Kiri's bind mount presents it
in the console as `root:root` `0660`; the entry runs the direct-bind console as `User: "0:0"`
with `HostConfig.GroupAdd: ["0"]` (deduplicated), so root opens the socket and the console's
root ownership handoff chowns session/ephemeral/audit directories to `LIMES_LAUNCHER_USER`
(default `1000:1000`) and the image user. The state directory must be on WSL ext4: `up`
defaults `--state-dir` to `<WSL home>/.limes` (on the chosen distro's ext4; the `kiri` distro on
0.3.4), refuses a Windows-drive (DrvFs) state dir before creating anything, and chowns the
state directory to `1000:1000` for the session user. `up` creates the config and `secrets/`
dirs in WSL and `chmod 700` on `secrets`; a DrvFs config dir cannot enforce POSIX modes, so
protect it with Windows ACLs and let the root console write the secret store. On the
named-volume fallback (no roots mount and no direct bind) the console runs as `0:0` with
`GroupAdd: ["0"]` and the state becomes a volume.

`HostConfig.RestartPolicy` comes from `--restart` (default `unless-stopped`): an exited console
is restarted with the same environment and `/state`; `down` or an explicit stop does not.
Session containers never get a restart policy.

`up` publishes `127.0.0.1:<port>` to the console's `18991/tcp`, polls
`GET http://127.0.0.1:<port>/api/health` until HTTP 200 `{"ok":true}`, and prints the token only
then. A failed/unhealthy start prints the tail of container logs with the token redacted,
removes the new container and exits 2.

**Soft stop** works: the console sends Engine API `POST /containers/<agent>/kill?signal=SIGUSR1`
to the agent container (`limes` is PID 1), so `POST /api/sessions/{id}/stop` returns 200 and the
in-flight command stops with exit 130. Kubernetes stays 501; `up` does not change this — it is
the socket launcher's job.

## Continuing the conversation

For a **finished socket session** (`done`, `failed` or interrupted with the session lock
free), typing in the message box continues the conversation: `POST /api/sessions/{id}/messages`
detects that no host is running, recovers `LIMES_MODEL` from the previous agent container,
verifies labels, removes the exited gateway and agent, and launches a fresh sibling pair for
the same session id with the message as the new task. The host's documented
`limes run --session <id>` behavior keeps the transcript, starts/counters and the ephemeral
work copy, so the next answer knows what was said before; the response carries
`{"ok":true,"continued":true}` and the UI reloads the timeline and resumes facts polling.

While the session is running, the endpoint is inbox-only: one line goes to
`human/inbox.jsonl` and the agent reads it at a turn boundary. A session removed with Delete
has a stopped marker and is refused with 409 instead of being resurrected. Only the socket
launcher replaces idle containers; other launchers use the inbox-only path.

## Path mapping

There are three views of a directory. Only the last one is valid in a bind source:

| view | example |
|---|---|
| what you type on Windows | `C:\Users\you\.limes` |
| inside the WSL distro | `/mnt/c/Users/you/.limes` |
| what Kiri's daemon sees | `/mnt/c/Users/you/.limes` |

For a directory that lives in a WSL distro, Kiri 0.3.4 and legacy 0.3.3 differ:

- **Kiri 0.3.4 (direct bind):** the daemon runs in the `kiri` WSL distro and there is no shared
  roots mount, so a WSL path is bound as-is (`identity` mapping).
- **Legacy Kiri 0.3.3 (roots layout):** the daemon sees the distro root at
  `/mnt/wsl/kiri/roots/<distro>`, so a WSL path is prefixed with that.

| what you type | inside the distro | daemon-visible bind source (0.3.4 direct / 0.3.3 roots) |
|---|---|---|
| `\wsl.localhost\kiri\home\you\.limes` | `/home/you/.limes` | `/home/you/.limes` |
| `/home/you/.limes` | `/home/you/.limes` | `/home/you/.limes` (0.3.4) or `/mnt/wsl/kiri/roots/Ubuntu-20.04/home/you/.limes` (0.3.3) |
| `C:\work\limes\build\state` | `/mnt/c/work/limes/build/state` | `/mnt/c/work/limes/build/state` |

`wslpath -u` converts Windows drive paths. On legacy 0.3.3 WSL paths get the
`/mnt/wsl/kiri/roots/<distro>` prefix unless already daemon-visible (`/mnt/<letter>/...` or
`/mnt/wsl/kiri/roots/...`); on 0.3.4 the path binds directly. `LIMES_LAUNCHER_HOST_HOME` is
always the daemon-visible state path, because the console's socket launcher derives the session
state bind sources from it. On a 0.3.3 machine the socket is
`/mnt/wsl/kiri/sockets/Ubuntu-20.04/docker.sock` with rootfs prefix
`/mnt/wsl/kiri/roots/Ubuntu-20.04`; on 0.3.4 it is `/run/kiri/docker.sock` (and `\\.\pipe\kiri`).

The entry refuses state/config that are the same directory or nested either way, and refuses a
filesystem root, drive root, distro-rootfs root or shared home (`%USERPROFILE%` itself,
`/home/<user>`) as either directory. Linux `start` applies the equivalent rule by refusing
`$HOME` itself, `/`, `/root` and `/tmp` as the state home (the default `~/.limes` is a dedicated
directory and keeps working). State is mounted read-write at `/state`; do not put unrelated
files in it — the console and its sessions can see them.

**State root, `console.db` and WAL (ADR 0032).** `<home>/console.db` is SQLite in WAL mode, so
the state root must live on a **local POSIX filesystem**: a WSL ext4/Kiri volume, not a Windows
DrvFs bind mount (`/mnt/c/...`). `up` defaults `--state-dir` to `<WSL home>/.limes` on the
distro's ext4 and **refuses a Windows-drive state dir** before creating anything; an explicit
`--state-dir` (or `LIMES_HOME`) may be a WSL path (e.g. `/home/you/.limes` or
`\\wsl.localhost\<distro>\home\you\.limes`) or a Kiri-managed ext4 volume. A refused WAL fails
startup with a clear error; there is no fallback journal mode. `console.db` (+ `-wal`/`-shm`)
is `0600`, **schema v7** (older versions migrate on open with rows preserved; an older console
refuses a newer DB, so back up before upgrading; v7 adds the ADR 0037 Phase 4 outbox for two derived
projections — MCP catalogs and tool active dirs (`refresh_mcp_catalogs`/`sync_tool_active`; wave 6
adds action values only, schema stays v7) — restored with the DB); schema, legacy import and backup rules are
[local-first](local-first.md#console-state-store-sqlite-wal). The agent's `/state` bind is
read-only, so it cannot write the DB, `files/<session>/` snapshots or the human channel; human
files live under `<home>/human/<session>/files/` (`0755`/`0644`, not secret), read-only at
`/human/files/…`. Repo/project seeds clone into `<home>/workspaces/<session>/` (incl.
`.git`); `project.md` goes to `<home>/human/<session>/`, read at `/human/project.md`. Put
**`git.token`** (`0600`) in the config directory for HTTPS remotes and skill import: the Kiri
entry and `limes-console start` mount `/config` read-only and pick up `/config/git.token`;
neither forwards `LIMES_GIT_TOKEN`, `LIMES_GIT_TOKEN_FILE` or `LIMES_GIT_USERNAME` (use a
hand-run console or Kubernetes for those/non-default names). `LIMES_TOOLHOST_IMAGE` and
`LIMES_PERSON_LABEL` are forwarded; `LIMES_TOOLHOST_URL`/`LIMES_TOOL_AUTO_GLOBAL`/
`LIMES_TOOL_PROPOSALS` are forwarded by Linux `limes-console start`/`serve` only (Kiri's gap is
in its README). One replica only. The secret store (`<config>/secrets`) and imported `skills/`
belong in the same backup set as `console.db`. Back up `console.db` with
`.backup`/`VACUUM INTO` or stop and copy DB + `-wal`/`-shm` with `files/`, `workspaces/`
(incl. `.git`), `human/` and `sessions/`; `human_files` rows/bytes restore together,
`projects`/Git rows are in the DB, pushed branches in the remote, `git.token` separate
([local-first](local-first.md#backup-and-restore)).

## Socket discovery and overrides

With no `--wsl-distro`, the entry probes **in the default WSL distro** (via
`wsl.exe --exec sh -c ...`, never a shell-joined argument list): it reads
`$WSL_DISTRO_NAME`, checks for the Kiri 0.3.4 native socket `/run/kiri/docker.sock`, and lists
`/mnt/wsl/kiri/sockets/*/docker.sock` (legacy 0.3.3). If the default distro has neither, it
probes the `kiri` WSL distro by name for `/run/kiri/docker.sock` (and any legacy socket): a
0.3.4 engine runs there even when the person's default distro is something else. If the
default distro's legacy socket exists it is used; if the native socket exists the chosen
distro is used; otherwise exactly one legacy candidate is used; several candidates produce an
error asking for `--wsl-distro`; no socket points at `kiri engine start`. The socket's group
id is read with `stat -c %g` and used as `GroupAdd` (deduplicated, and `0` is added alongside it
for a non-root Kiri console container, on Windows and Linux alike).

`--wsl-distro NAME` skips the probe and checks `NAME` for the native `/run/kiri/docker.sock`
first, then the legacy `/mnt/wsl/kiri/sockets/NAME/docker.sock`, unless `--socket PATH` says
otherwise. `--socket` is a path **inside WSL**, not a Windows path. On Kiri 0.3.4 the transport
is the Windows named pipe `\\.\pipe\kiri`: Node speaks HTTP to it directly, probing `/version`
and falling back to the in-WSL transports if the pipe does not answer. A legacy socket needs
`curl` (preferred) or `python3` in the distro; the entry sends the request body over stdin to
`curl --unix-socket` (or a small `python3` HTTP-over-Unix-socket script), so JSON and tokens
are never shell-quoted. The minimal `kiri` distro of legacy 0.3.3 has neither and is not the
default probe target; the socket directory's name (`Ubuntu-20.04` here) is the ordinary user
distro. On 0.3.4 the `kiri` distro is the engine's own distro.

## Verification

Offline tests (no Kiri, key or container needed; Windows uses Bun for JS tests):

```powershell
bun test tools/limes-launcher/test
```

On Windows the suite runs 151 tests: **138 pass + 13 platform skips** (the skips are
POSIX-only: Unix sockets, `0600` mode bits, symlink/FS walker cases, SIGTERM cleanup, `/bin/sh`
picker override and macOS path/volume flows). On POSIX those 13 run as well. `just ui-test`
also uses Bun; `just` resolves its Python helpers through `uv` on Windows and `python3` on
Linux/macOS.

CI runs that suite, builds both console images (`just console-images` with `PODMAN=docker`),
asserts the local default `limes-console:dev` carries the console, UI and curl but no
`kubectl` (the K8s `limes-console-k8s:dev` keeps `kubectl`), and that the console runs on
Alpine (`--help`). Docker/CI-only `tests/console_container_tests.sh`
exercises the containerized console + socket launcher on Docker (not Kiri): labels/network/env/
mounts, create/delete, `down`, soft stop with a mock LLM. The unit suite covers argument
parsing/env fallbacks, path mapping/refusals (Kiri 0.3.4 direct binds and legacy 0.3.3 roots,
volume fallback), socket discovery (native `/run/kiri/docker.sock`, the `kiri` distro probe,
legacy sockets), create payload/labels/restart policy, log demuxing/redaction, the named-pipe
transport plus legacy curl/python3 transports, the health probe and `up`/`down`/`status` flow
(replacement, foreign refusal, health-failure rollback with redacted logs, token once, exits).

Live checks on the authoring machine (Windows, WSL2 Ubuntu-20.04, Node 26.13.1, Kiri 0.3.3,
socket `root:docker` gid 1001; the Kiri 0.3.4 native socket/named-pipe path is covered by
offline tests):

- `status` auto-detected the Kiri socket (`limes-console: not running (no such container)`,
  exit 1). A throwaway `python:3.12-alpine` container confirmed Docker API facts (published
  `127.0.0.1` port reachable from Windows; `/mnt/c/...` and WSL-path binds writable), and the
  console socket showed `root:root` `0660` (hence group `0` beside the host gid). A labelled
  `alpine:3.20` probe round-tripped labels, loopback binding, `stop` → `exited`, `remove` →
  null; probes removed.
- With the pre-socket `limes-console:dev` (2026-12-14), `up` captured
  `LIMES_LAUNCHER must be ... got "kiri-socket"` with the token redacted, removed the container
  and exited 2; `status` reported it absent (rollback, not a successful start).
- After rebuilding from the socket-capable tree (the image is now the local slim
  `limes-console:dev`) and starting with `up`, `/api/health` returned 200 and the socket worked (uid 1000,
  groups 0/1000/1001, socket `660 0 0`, sibling containers running); `DELETE /api/sessions/*`
  returned 200. `POST /api/sessions/*/stop` returned the then-documented 501 — **predating the
  socket-launcher soft stop** (`kill?signal=SIGUSR1`), covered by unit tests and the CI smoke;
  a fresh live Kiri soft-stop run should be recorded before calling it proven.
- The first real-provider run completed the model call but shell commands failed with ENOENT:
  the console pre-creates `ephemeral/<session>`, and the host treats an existing session dir as
  a resumed run without creating `work`; `SocketLauncher::start` now seeds
  `ephemeral/<session>/work` from the read-only seed. After that fix, the console → Kiri
  socket → agent/gateway → provider path ran with `--api-base
  http://host.docker.internal:3425/v1 --api-style openai`, model `zai/glm-5.3` (temporary
  config key): `POST /api/sessions` returned 201, the session became `done` in 3
  turns with summary `KIRI_GLM_OK`, and `exec.jsonl` recorded `printf KIRI_GLM_OK` at
  `/state/ephemeral/kiri-glm-3/work`, exit 0.
- Multi-turn on an isolated console: after a turn ending `STORED`, a message POST returned
  `{"ok":true,"continued":true}`; the same session resumed with the recovered model,
  accumulated 3 → 5 turns and finished with summary `42` from earlier context; original
  GPU/session state files were kept and only exited gateway/agent containers were replaced.
  That console and state were removed. Evidence: [verification](verification.md); unproven
  items: [limitations](limitations.md).

## MCP credential broker on Kiri

The host entry creates the `limes-console-net` Docker network with the label
`limes/console-network=limes-launcher` and starts the console on it
(`LIMES_LAUNCHER_NETWORK=limes-console-net`); an existing same-named network is reused only when
it carries that label, and a missing or different label is refused naming it. Linux `start`
applies the same label check and refuses a foreign same-named network before creating anything.
Session containers and the console-managed `limes-toolhost` container join it; each gateway
reaches the console at
`http://limes-console:18991`, presents `LIMES_MCP_INTERNAL_TOKEN`, and leases only the MCP
servers allowed for its session. Providers/MCP servers/skills/secrets are configured in the
console; provider/MCP credentials never enter the agent container, and the secret store is
mounted only into the console container. The endpoint is not published on the host. The network
is created once, left by `down`, and carries no credentials. The console starts the managed
`limes-toolhost` container (`LIMES_TOOLHOST_IMAGE`, active dir read-only at `/tools`) and
reports it at `GET /api/toolhost`; no registry file or mount is involved ([Run it](#run-it)).
The active dir is a derived outbox-backed projection (`sync_tool_active`, wave 6): the console
syncs it from DB active tools + candidates requiring each candidate manifest `name` to match the
desired active name; active-dir mutations/syncs serialize on the process-local `tool_active_lock`
(one console process per home; no cross-process lock) and run at startup (before the existing
lazy toolhost rule), activation, DB-first revoke and the person-triggered reconcile; a failed
activation rolls back from the DB active set (not blind remove-by-name); a persistently failing
revoke active-dir removal can leave a stale dir a
hot-reloading toolhost may still serve until a boundary/reconcile succeeds, last-good bytes can
still be served while a candidate read fails, `lstat` non-not-found errors are treated as
`Unknown`/absent (EACCES/EIO edge), and a failed startup sync does not block the lazy rule.
Windows `up` removes a stale owned `limes-toolhost` before starting a fresh console, and
`down` stops the bridge, removes the console container and then best-effort removes the owned
`limes-toolhost` (only with the console's exact toolhost labels; a foreign same-name container
is left untouched with a warning, and cleanup failures only warn).

## Security notes and limits

- **Kiri is root-equivalent.** The console container mounts the Docker socket and can create or
  remove containers; the console token is a root-equivalent bearer credential. Give it only to
  the person, keep the published port on loopback, and use a TLS proxy for any non-loopback
  exposure. The token is printed once by `up` and not
  written to disk by the launcher, but lives in the container environment (`docker inspect`,
  and anyone with the Docker socket, can read it); the launcher redacts it from failure logs
  and never puts it in a URL or argv. There is no TLS in the console process.
- Credentials live in the console's secret store (`<config>/secrets`, mounted read-write at
  `/config/secrets` in the console container only); the config dir, secret store and optional
  `git.token` never enter a session bind, and the console leases credentials to a session's
  gateway in memory. The config dir and state dir must be separate and not nested.
- Session containers created through the socket backend keep running when the console is
  replaced or taken down; `down` stops the P2 host bridge, removes the console container and
  best-effort removes the owned `limes-toolhost`. Its restart policy (`--restart`, default `unless-stopped`) restarts it after exit
  with the same environment and token; `down`/stop does not. **Kiri's Engine API has not
  been exercised for restart policies**, and a reboot or `kiri engine restart` is outside any
  container policy: after either, check `status`/`up`. An unhealthy-but-running console is not
  restarted (no health supervisor); `up` probes health at start only. Session containers are
  never auto-restarted.
- **P2 host bridge on Windows/Kiri.** `up` starts the bridge child and `down` stops it; the Node
  bridge/protocol/walker tests run on Linux and on Windows under Bun (13 POSIX-only tests
  skip there), with a scripted picker, and the PowerShell `FolderBrowserDialog` construction
  is unit-tested and injectable, but no Windows CI runner or live desktop picker test is
  recorded. If the bridge cannot start, `up` warns and continues with `host_bridge: null`;
  `LIMES_HOST_BRIDGE_PICKER` substitutes a picker.
- The entry targets Windows and drives `wsl.exe`; it rejects other platforms and is not an
  installer or signed binary. The live checks were recorded with Kiri 0.3.3 on x86_64; the
  Kiri 0.3.4 native socket (`/run/kiri/docker.sock`), `\\.\pipe\kiri` named-pipe transport and
  direct WSL path binds are covered by offline tests, not a live 0.3.4 run. Other distros,
  arm64 and other Kiri versions are untested.
  Docker/Podman/Kubernetes are separate paths; Linux `limes-console start` is not exercised by
  this Windows entry.

## Related

- [Launcher README](../tools/limes-launcher/README.md) — flags, payload, path rules, tests, code map.
- [Local-first console](local-first.md) — Linux `limes-console setup`/`start`/`down` for the
  same shape; [The console](../console/README.md) — API, launcher backends, token auth.
- [Archive: Kiri/K3s channel](../archive/k3s/README.md) — parked image build and storage scripts;
  [Operations](operations.md), [Limitations](limitations.md), [Verification](verification.md);
  [ADR 0030](adr/0030-containerized-console-and-socket-launcher.md).
