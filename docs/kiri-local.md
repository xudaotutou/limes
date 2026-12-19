# Limes console on Windows with Kiri (WSL socket)

This is the Windows + **Kiri 0.3.3** path to the Limes console. A small Node.js host
entry starts the console container through Kiri's Docker-compatible Engine API, which Kiri
exposes on a Unix socket inside WSL2. The console container mounts that same socket and
uses the `LIMES_LAUNCHER=kiri-socket` backend to create session containers; it needs no
Docker CLI inside the image and no host `kiri` command in its PATH.

The host entry is [tools/limes-launcher/limes-launcher.mjs](../tools/limes-launcher/README.md)
(Node.js standard library only; no npm dependencies). The Linux local-first path
(`limes-console setup`/`start`, runtime profiles `kiri`/`docker`/`podman`) is unchanged and
documented in [local-first](local-first.md). This page is the Windows/Kiri operator guide;
the launcher and API contract stays in [the console README](../console/README.md).

## What is different on this path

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
  containers are created by the console through the socket (`LIMES_LAUNCHER=kiri-socket`);
  the host entry never touches them.
- **Compose is not a launcher backend.** `deploy/compose.yaml` is the single-task
  development/acceptance manifest; durable launches need per-object IDs, ordered
  conditional deletes and label reconciliation, so the console's launchers use Kubernetes
  or the runtime Engine API directly ([ADR 0012](adr/0012-kiri-socket-first.md#update-2026-12-19-why-the-host-entry-does-not-apply-compose)).
- **The console image is the Kiri-slim build.** The local path uses
  `limes-console-kiri:dev`, built with `WITH_KUBECTL=0`: the same static console + UI + curl
  as the full `limes-console:dev`, minus `kubectl` (only the `LIMES_LAUNCHER=k8s` backend
  uses kubectl; its installed size in Alpine 3.20 is 51.8 MiB). See
  [The console image](#the-console-image-kiri-slim) for the build commands. The full
  `limes-console:dev` (`just console-image`, default `WITH_KUBECTL=1`) still works with
  `--image limes-console:dev`. An older image built before the socket launcher existed
  refuses `LIMES_LAUNCHER=kiri-socket`; rebuild/import the console image with the socket
  backend before the first real run.

## Prerequisites

| what | why |
|---|---|
| Windows with WSL2 and Kiri 0.3.3 running | the Engine API lives on the Kiri WSL socket; `kiri version` shows 0.3.3 and `kiri info` / `kiri engine status` show the engine is up |
| a WSL2 distro the entry can use | the default distro is tried first; it needs `curl` (preferred) or `python3` to talk to the Unix socket |
| Windows Node.js | tested with Node 26.13.1; the entry is standard-library only |
| a console image in Kiri's image store | default `limes-console-kiri:dev` (`kiri images`), the Kiri-slim build; `--image limes-console:dev` selects the full image; the entry never pulls, so build/import it first |
| a session runtime image in Kiri's image store | default `limes:dev`; override with `--session-image` / `LIMES_LAUNCHER_IMAGE` |
| the provider key in the config dir | default `%APPDATA%\limes\provider.key`; `--config-dir` points elsewhere |

The host entry must run from a checkout (there are no installers or signed binaries).

### The console image (Kiri-slim)

The default image for this path is `limes-console-kiri:dev`, built from this tree with
`WITH_KUBECTL=0`: the static MoonBit console + the UI + `curl` (the socket backend speaks
HTTP over the Kiri Unix socket), without `kubectl`. `kubectl` is only used by the
`LIMES_LAUNCHER=k8s` backend and costs 51.8 MiB installed in Alpine 3.20, so the local Kiri
image drops it.

- Linux host with the MoonBit toolchain and a static C link: `just console-image-kiri`.
- Windows/macOS (no local static link): from the checkout
  `kiri build -t limes-console-kiri:dev --build-arg WITH_KUBECTL=0 -f deploy/container/Containerfile.console-image .`
  (the `Containerfile.console-image` builder stage compiles the static console).
- The full `limes-console:dev` (`just console-image`, or the same `kiri build` without the
  build arg) still works with `--image limes-console:dev`; the K3s in-cluster console
  ([Console on Kiri](kiri-console-deploy.md)) needs that full image because it calls
  `kubectl`.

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
`%USERPROFILE%\.limes`, config `%APPDATA%\limes`, image `limes-console-kiri:dev`, session
image `limes:dev`, host port `18991` (published on `127.0.0.1` only), health timeout 30 s.
Flags override environment variables; see [the launcher README](../tools/limes-launcher/README.md#defaults-and-options).

### Flags that matter here

| flag | why |
|---|---|
| `--state-dir DIR` | state directory (`LIMES_HOME` on the host, not the container); default `%USERPROFILE%\.limes` |
| `--config-dir DIR` | directory holding `provider.key`; default `%APPDATA%\limes` |
| `--image IMAGE` | console image; default `limes-console-kiri:dev` (Kiri-slim); `limes-console:dev` is the full image with kubectl; never pulled |
| `--session-image IMAGE` | runtime image for sessions the console launches; default `limes:dev` |
| `--api-base URL` | provider API base for launched sessions, including `/v1`; e.g. `http://host.docker.internal:3425/v1` (inside Kiri a Windows-loopback provider is reachable through `host.docker.internal`, not the container's `127.0.0.1`) |
| `--api-style STYLE` | `openai`, `anthropic` or `auto` for the provider wire style |
| `--wsl-distro NAME` | use a distro other than the default, or one whose socket you navigated to manually |
| `--restart POLICY` | restart policy for the console container: `no`, `always`, `unless-stopped` (default) or `on-failure[:N]`; env `LIMES_CONSOLE_RESTART` |

`--api-base`/`--api-style` configure the provider; the model stays a per-session choice. In the
New-session form enter it in the model field (for example `zai/glm-5.3`); the API equivalent is
the `model` property of the `POST /api/sessions` body. The host entry does not set a global model.
| `--socket PATH` | non-default Kiri socket path **inside WSL** |
| `--port PORT` | change the loopback host port (default 18991) |
| `--name NAME` | use another container name (default `limes-console`) when running more than one |

## What `up` creates

The container is named `limes-console` by default and is created from the image's own
entrypoint and `USER 1000`. It carries three ownership labels:

| label | value |
|---|---|
| `app.kubernetes.io/name` | `limes` |
| `limes/console-managed-by` | `limes-launcher` |
| `limes/console-role` | `console` |

`up` replaces an existing container only when all three labels match; `down` verifies them
before removing anything. A same-named container without those labels is foreign: `up`
and `down` refuse, `status` exits 2. Session containers carry different labels
(`limes/session`, `limes/managed-by=console`) and are never stopped or removed here.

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
| `LIMES_LAUNCHER` | `kiri-socket` |
| `LIMES_LAUNCHER_SOCKET` | `/var/run/docker.sock` |
| `LIMES_LAUNCHER_HOST_HOME` | the daemon-visible state path (see below) |
| `LIMES_PROVIDER_KEY_FILE` | `/config/provider.key` |
| `LIMES_LAUNCHER_IMAGE` | the session image |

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

## Continuing the conversation

For a **finished Kiri socket session** (`done`, `failed` or interrupted with the session lock
free), typing in the message box continues the conversation: `POST /api/sessions/{id}/messages`
detects that no host is running, recovers `LIMES_MODEL` from the previous agent container, then
verifies labels, removes the exited gateway and agent, and launches a fresh sibling pair for the
same session id with the message as the new task. The host's documented
`limes run --session <id>` behavior keeps the transcript, starts/counters and the ephemeral work
copy, so the next answer still knows what was said before. The response carries
`{"ok":true,"continued":true}`; the UI reloads the timeline and resumes its facts polling.

While the session is actually running, the same endpoint keeps its original meaning: one line is
appended to `human/inbox.jsonl` and the agent reads it at a turn boundary. A session removed with
Delete has a stopped marker and is refused with 409 instead of being resurrected. Only the Kiri
socket backend replaces idle containers; other launchers still use the inbox-only path.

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
the daemon-visible state path, because the console's `kiri-socket` launcher derives the
session state bind sources from it.

On this machine the socket is `/mnt/wsl/kiri/sockets/Ubuntu-20.04/docker.sock` and the
rootfs prefix is `/mnt/wsl/kiri/roots/Ubuntu-20.04`.

The entry refuses state/config that are the same directory or nested either way, and
refuses a filesystem root, drive root, distro-rootfs root or shared home
(`%USERPROFILE%` itself, `/home/<user>`) as the state or config directory. State is
mounted read-write at `/state`; do not put unrelated files in it — the console and the
state binds its sessions get can see them.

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
full image keeps `kubectl`, and that the console runs on Alpine (`--help`).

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
- After rebuilding `limes-console:dev` from this tree (static MoonBit console + curl; the
  local tag is now `limes-console-kiri:dev` with `WITH_KUBECTL=0`, same console) and
  starting it with `up`, `GET /api/health` returned 200 and the console used the mounted
  socket: inside the container `id` showed uid 1000 with groups 0/1000/1001 and
  `stat /var/run/docker.sock` showed `660 0 0`. `POST /api/sessions` returned 201 with
  `backend: local` and containers `limes-kiri-e2e-4` / `limes-kiri-e2e-4-gateway`;
  `kiri ps` showed both running and the gateway stayed up. The agent reached its gateway
  and the provider returned HTTP 401 for the dummy test key, so the remaining step in this
  run is provider authentication, not container creation. `POST /api/sessions/*/stop`
  returned the documented 501 (no shared PID namespace); `DELETE /api/sessions/*`
  returned 200 and removed both containers. That run used the updated
  `ghcr.io/xudaotutou/limes:edge` image (the older local copy predated the gateway's
  dynamic-musl TLS fix and segfaulted at the first HTTPS call).
- The first real-provider run completed the model call but every shell command failed with
  ENOENT: the console pre-creates the bind-mount source `ephemeral/<session>`, and the host
  treats an existing session directory as a resumed run without creating its missing
  `work` directory. `KiriSocketLauncher::start` now seeds `ephemeral/<session>/work` from
  the read-only seed before the agent starts.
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
  See
  [verification](verification.md) for the repository-wide evidence table and
  [limitations](limitations.md) for what is not yet proven.

## MCP credential broker on Kiri

The host entry creates the `limes-console-net` Docker network and starts the console on it.
Session containers join the same network; each gateway reaches the console at
`http://limes-console:18991`, presents `LIMES_MCP_INTERNAL_TOKEN`, and leases only the MCP
servers allowed for its session. The provider/MCP credentials never enter the agent
container. The internal console endpoint is not published on the host. The network is
created once and left in place by `down`; it carries no credentials.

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
  replaced or taken down; `down` only removes the console container. The console container
  itself is created with a restart policy (`--restart`, default `unless-stopped`), so the
  runtime restarts it after an exit with the same environment and token; `down`/stop does
  not restart it. **Kiri 0.3.3's Engine API has not been exercised for restart policies**,
  and a reboot or `kiri engine restart` is outside any container policy: after either,
  check `status`/`up`. An unhealthy-but-running console is not restarted by the runtime
  (there is no health-based supervisor); `up` probes health at start only. Session
  containers are never auto-restarted.
- The entry targets Windows and drives `wsl.exe`; it rejects other platforms. It is not
  an installer or signed binary. Only the default distro, the socket/GroupAdd/port paths
  and Kiri 0.3.3 on x86_64 were exercised; other WSL distros, arm64 and other Kiri
  versions are untested. Docker/Podman/Kubernetes runtimes are separate paths.

## Related

- [Launcher README](../tools/limes-launcher/README.md) — flags, payload, path rules, tests and the code map.
- [Local-first console](local-first.md) — the Linux `setup`/`start` path this page complements.
- [The console](../console/README.md) — API, launcher backends (`kiri-socket` included), token auth.
- [Console on kiri](kiri-console-deploy.md) — building the console image and the k3s channel.
- [Operations](operations.md), [Limitations](limitations.md), [Verification](verification.md).
