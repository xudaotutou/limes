# ADR 0030 — Containerized console and socket launcher as the unified deployment shape

Status: accepted
Date: 2026-12-20

## Context

The console ended up with three deployment shapes that solved overlapping problems in
different ways:

1. **Linux local-first, host-native.** `limes-console setup` wrote `config.json` and
   `provider.key`; `limes-console start` then served the console in the host process and
   launched sessions by spawning the `kiri`/`docker`/`podman` CLI on host paths
   ([ADR 0010](0010-moonbit-console.md), [ADR 0012](0012-kiri-socket-first.md)). This was the
   only shape where the console server itself ran on the host rather than in a container; it
   needed the local runtime CLI, a host UI directory and host paths, and its soft stop used
   `host.pid` + `SIGUSR1` because the console and host shared a PID namespace.
2. **Windows/Kiri.** The Node host entry (`tools/limes-launcher`) created a console container
   through Kiri's WSL Docker socket; the console spoke the Docker Engine API over
   `LIMES_LAUNCHER=kiri-socket` to create sibling agent + gateway containers on
   `limes-console-net`. That path already had the deployment shape the cloud wanted, but it was
   Kiri-specific (only the Kiri profile was accepted, messages said Kiri), had no soft stop
   (501), and used a Kiri-slim image as the default.
3. **Kubernetes.** A `limes-console:dev` Deployment ran `serve` with `LIMES_LAUNCHER=k8s` and
   created session Pods; the console Service is the internal lease URL and the toolhost is a
   separate Service/Pod.

Since those decisions, the project deferred real OpenSandbox integration and in-house Wasm
workloads ([ADR 0028](0028-wasm-workloads-deferred-adopt-oss.md)) and shipped the Wasm tool
loop closed (builder image, toolhost service image, `register`, hot reload,
[ADR 0029](0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)). The deployment story
therefore needs one shape that carries the same console image, the same MCP/toolhost wiring
and the same session container pair from a laptop to K3s; maintaining a host-native local
path and a container socket path in parallel doubles the surface for no deployment benefit.

**User decision (2026-12-20):** "保证后续上云/k8s都有统一的部署形态，直接完全容器化 + socket
launcher 是最好的选择。" The console server always runs in a container, and session
containers are created through a launcher API — the Docker-compatible Engine API over a Unix
socket on a single host (the **socket launcher**), the Kubernetes API on K8s.

## Decision

### 1. The console server always runs in a container

Local and Kubernetes deployments run the same server binary inside a container via
`limes-console serve` (env-driven). **One console image** is the default:
`limes-console:dev` (the full image: static MoonBit console + browser UI + `curl` +
`kubectl`). `limes-console-kiri:dev` stays available as an optional no-`kubectl` slim image
for local Kiri/Docker/Podman users; there is no separate "local" console image. The K8s
Deployment (`deploy/console.yaml`) keeps its shape — same image, `LIMES_LAUNCHER=k8s`, the
same MCP/toolhost environment names, session Pods unchanged — and the console Service is the
internal lease URL. No local image carries `kubectl` unless it is the full image.

The host no longer serves the console. In every deployment shape the host's job is to
provide the container runtime or cluster, the volumes, the launcher API and the MCP/toolhost
network; the console process lives in its own container.

### 2. Single-host sessions go only through the socket launcher

`LIMES_LAUNCHER=socket` (the former `kiri-socket` stays accepted as an alias) selects the
Engine-API launcher. It speaks the Docker-compatible Engine API over a Unix socket
(`LIMES_LAUNCHER_SOCKET`, default `/var/run/docker.sock`); **`LIMES_LAUNCHER_PROFILE=kiri|docker|podman`**
selects the runtime profile (default `kiri` for `socket`/`kiri-socket` back-compat) and
carries the profile-specific details: Podman adds `UsernsMode: "keep-id"` on the agent
container (as the host-CLI Podman profile did), and SELinux `:z` labelling is profile-based.
It is no longer Kiri-only.

- The console container mounts the runtime socket read-only at `/run/runtime.sock` and runs
  on the user-defined network **`limes-console-net`** with alias/name **`limes-console`**.
- `LIMES_LAUNCHER_HOST_HOME` is the daemon-visible state root; the launcher derives the state,
  workspace, human and audit bind sources from it. A session workspace outside that root is
  refused.
- A session is the existing sibling pair: the agent container first, the gateway container
  with `NetworkMode: container:<agent>` (sharing only its network namespace), both on
  `limes-console-net` with the session labels, the read-only seed/workspace/human mounts, the
  gateway-only audit mount and the existing root/non-root ownership rules.
- The gateway reaches the console at **`http://limes-console:18991`**
  (`LIMES_LAUNCHER_MCP_INTERNAL_URL`) with `LIMES_MCP_INTERNAL_TOKEN`; `continue_session`,
  status, delete, diagnose and the provider/MCP lease all keep working through the Engine API.
- The toolhost is an operator-managed container on the same private network; the registry
  URL is the network name (`http://limes-toolhost:19876/mcp`), the registry file is mounted
  into the console container (`/mcp/registry.json`), and hot reload is unchanged. K8s
  uses the same with Service names.

### 3. Host entries start the console container; they do not serve it

- **Linux (Docker/Podman/Kiri):** `limes-console setup` writes `config.json` and
  `provider.key`, resolves the runtime and socket and checks both images (session and console);
  `limes-console start` creates the `limes-console` container on `limes-console-net`, publishes
  `127.0.0.1:<port>:18991`, prints the URL and one-time token, opens the browser and either
  blocks (removing the container it started on SIGINT/SIGTERM) or returns with `--detach`;
  `limes-console down` removes the owned console container. Configuration is stored in
  `config.json` (`console_image`, `socket` and the existing fields).
- **Windows/Kiri:** `tools/limes-launcher up|down|status` does the same through Kiri's WSL
  socket with `LIMES_LAUNCHER=socket` + `LIMES_LAUNCHER_PROFILE=kiri`; the default image
  becomes `limes-console:dev` (`--image limes-console-kiri:dev` stays available).
- The **legacy host-CLI launcher** (`LIMES_LAUNCHER=local|kiri|docker|podman`) and the
  hand-run env-driven `serve` mode stay in the tree for compatibility and tests, but they are
  no longer a deployment shape and the docs call them legacy. `start` no longer serves on the
  host; `serve` is the in-container server entry. The old local-first host-native serving note
  in [ADR 0010](0010-moonbit-console.md) is superseded.

### 4. Soft stop is restored on the socket path through the Engine API

The agent container runs `limes` as PID 1 (`deploy/container/entry.sh` ends with
`exec limes "$@"` and socket launches pass no `LIMES_DONE_FILE`). For a socket session,
`POST /api/sessions/{id}/stop` resolves the recorded agent container and sends
`POST /containers/<agent>/kill?signal=SIGUSR1` through the Engine API; the host's existing
human-stop listener fires, the in-flight command's process group is killed and the run returns
exit 130. The capability `stop_command` is true for a running socket session whose local
directory exists, as it is for legacy local sessions. **Kubernetes stays 501** (a Pod is its
own PID namespace; delete is the stop). The **legacy local backend** keeps `host.pid` +
`SIGUSR1`. No regression on the local path.

### 5. Ownership, users and mounts

- The console container is root-equivalent through the mounted runtime socket; the console
  token is a root-equivalent bearer credential under the single-operator model
  ([ADR 0011](0011-single-operator-console.md)).
- **Root bootstrap:** when `limes-console start` runs as root, the console container runs as
  `0:0` and the existing root chown rules hand `sessions/<id>` and `ephemeral/<id>` to
  `LIMES_LAUNCHER_USER` and the audit directory (plus an existing ledger) to the image user
  `1000:1000`. A failed chown fails the start before any container runs.
- **Non-root bootstrap:** the console container runs as the host `uid:gid`; with a Docker
  socket it is added to the socket's group (`--group-add <socket gid>`); the agent runs as
  that uid or the operator's `LIMES_LAUNCHER_USER`.
- **Podman** adds `--userns=keep-id`; **SELinux** uses the same `auto|on|off` `:z` rules as
  the launcher.
- Mounts: state home read-write at `/state`, config directory (key, registry, secrets)
  read-only at `/config`, runtime socket read-only at `/run/runtime.sock`, an optional
  registry file at `/mcp/registry.json` and secrets directory at `/mcp/secrets`.
  The config directory stays outside the state home, so no session bind can reach the key.

### 6. Workspaces stay under the state root

The socket launcher accepts only workspaces inside the state root (the default is
`<home>/workspaces/<session>`). Console-created sessions already use that shape; a request
naming a workspace outside the state root is refused rather than mapped. The workspace is the
read-only seed for the session's ephemeral copy, as before.

### 7. Legacy and K8s are the same seam

The launcher seam is "create session containers/Pods through an API": the Engine API on a
socket for a single host, the Kubernetes API for a cluster. The host entry, image, MCP and
toolhost wiring are the same shape in both. The legacy host-CLI launcher keeps its behaviour
for tests and compatibility but is not documented as a way to deploy.

## Update 2026-12-26: Windows/Kiri and macOS host entries

The containerized console and socket launcher contract is unchanged; the host entries are now
closed across platforms. Linux `limes-console start` branches rootless vs rootful Podman
(`--userns=keep-id` only for rootless, also on the session gateway; rootful Podman rejects it),
gives non-root Kiri the socket gid plus group `0`, labels/refuses foreign networks, escalates a
stubborn bridge to SIGKILL while keeping its state file, and refuses `$HOME`/`/`/`/root`/`/tmp`
as state home. `tools/limes-launcher` now covers **Windows/Kiri and macOS**: Windows `up`
forwards the same env knobs as Linux `start` (plus `LIMES_LAUNCHER_USER`, fixed
`LIMES_AUDIT_FILE` and `LIMES_LAUNCHER_SELINUX=off`), probes console + session images, defaults
state to `<WSL home>/.limes` on ext4 and refuses DrvFs/unsafe roots, and stops the bridge before
Docker on `down`; macOS uses a Node Unix-socket transport, a separate host engine socket vs
VM daemon bind, a **named state volume** (`limes-console-state` → `/state`) so SQLite WAL stays
on the VM filesystem, a host `~/.config/limes` config/secrets bind, `User: "0:0"` +
`GroupAdd: ["0"]`, `LIMES_LAUNCHER_USER` sessions, env parity, `osascript` picker and `open`
browser. Live Windows/Kiri/macOS runs remain unverified; see
[tools/limes-launcher/README.md](../../tools/limes-launcher/README.md#macos-docker-desktop-orbstack-colima)
and [docs/limitations.md](../limitations.md).

## Consequences

- **One shape from laptop to K3s.** The same `limes-console:dev` image runs under
  `docker`/`podman`/Kiri and as the K8s Deployment; the same env names configure MCP and the
  toolhost; the same agent + gateway pair is created either as sibling containers or a Pod.
- **Linux local-first no longer works without a container runtime and the console image.**
  `limes-console setup` checks/pulls both the session image and the console image, resolves a
  Docker-compatible socket, and `start` requires a runtime that can create the console
  container. `serve` still runs anywhere the env is supplied.
- **Kiri on Linux needs a Docker-compatible socket** (`--socket` / `LIMES_CONSOLE_SOCKET`);
  Windows/Kiri continues to use `limes-launcher`, which maps WSL paths and starts the console
  container itself.
- **The console container is root-equivalent** (socket) and its token is in the container's
  environment, so `docker inspect` exposes it; there is no TLS in the console process. Keep
  the published port on loopback and put a TLS proxy in front of a shared deployment.
- **K8s soft stop remains 501.** Making it work would need a `kubectl exec`-style signal or an
  in-Pod helper; delete remains the stop.
- **MCP leasing requires a reachable console listen address.** The session gateway reaches
  the console at `http://limes-console:18991` on `limes-console-net`; the toolhost must be on
  that network or otherwise reachable from the gateway.
- **Local sessions launched by one console still share one audit ledger file** and the
  gateway's chain head is process-local, so concurrent local sessions can interleave; this is
  unchanged and documented in [limitations](../limitations.md).
- **ADR 0011, 0017 and 0029 are updated, not rewritten:** the toolhost network recipe is now
  `limes-console-net` + `http://limes-toolhost:19876/mcp` and the registry mount; the
  single-operator and tool-plane decisions stand. ADR 0012's Kiri-specific socket path is
  generalized to the socket launcher with Docker/Podman profiles and soft stop via kill;
  ADR 0010's host-native local-first serving note is superseded.

## Update (2026-12-21): session files stay on the state root

The console's session file I/O ([ADR 0031](0031-session-file-io-sources-workspace-artifacts.md))
fits this shape without a new deployment form: uploads and the host-owned file facts
(`files/<session>/sources.json`, `artifacts.json`, snapshots) are written under the console's
state home (`/state`), the seed is `<home>/workspaces/<session>/sources/…`, and the working
copy stays
`<home>/ephemeral/<session>/work`. No host mount, new write exception or console package is
added: the store lives in the existing `console/launcher/files.mbt`, and `console/server`
remains read-only. On Kubernetes, where the console's PVC and a Pod's volumes are different,
the capability requires the shared session-storage claim (`LIMES_LAUNCHER_STATE_PVC`): the
console mounts it at `/state/workspaces` and `/state/ephemeral`, and the session Pod's
`workspace` volume becomes a read-only `persistentVolumeClaim` with `/work` from
`subPath: workspaces/<session>`; without the claim `GET /api/host` reports `files: false` and
uploads or a create with `sources` are refused with 400 (the legacy local launcher also refuses
with 400; the read-only `none` launcher keeps its 501 for create). §2's single-host launcher and §6's
state-root rule stand.

## Update (2026-12-21): `console.db` stays on the console's own state PVC

Phase 1 of [ADR 0032](0032-sqlite-wal-control-plane-store.md) adds `<home>/console.db`
(SQLite WAL) for the console's structured control-plane facts (launches, `request_id`
idempotency, quota/retention inputs, console audit, file-facts metadata). It fits this
deployment shape unchanged: the DB and its `-wal`/`-shm` files are under `<home>` on the
console container's `/state` (local: host state root; K8s: the console's own
`limes-console-state` PVC), and session Pods never mount them. On Kubernetes the DB is **not**
on the shared session-storage claim: that claim carries `sessions/`, `workspaces/` and
`ephemeral/`, may be RWX, and cannot host a WAL database. WAL needs a local POSIX filesystem,
so the console remains single-replica and K8s remains single-node in Phase 1; multi-node/HA is
Phase 3 of ADR 0032. The console image stays the same static binary (SQLite is linked
statically through the new `console/db` package, the sixth console package), `console/server`
remains read-only, and the `setup`/`start`/`down` host-entry contract is unchanged except that
the state root must support WAL (Windows/Kiri: a WSL ext4/Kiri volume, not DrvFs). `sessions/`,
`workspaces/` and `ephemeral/` stay on the shared claim as described above.
