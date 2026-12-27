# limes-launcher: the Windows/Kiri and macOS host entry for the Limes console

`limes-launcher.mjs` starts the `limes-console` container on:

- **Windows + Kiri 0.3.4 (legacy 0.3.3 retained)**: Kiri runs its Docker-compatible Engine
  API in the `kiri` WSL distro at `/run/kiri/docker.sock` and relays it over the Windows named
  pipe `\\.\pipe\kiri`, which Node speaks HTTP to directly (no `curl`/`python3` in WSL); WSL
  paths bind directly (identity mapping). Legacy Kiri 0.3.3 exposes
  `/mnt/wsl/kiri/sockets/<distro>/docker.sock` inside WSL with `/mnt/wsl/kiri/roots/<distro>`
  bind mapping, and the entry uses `curl`/`python3` in a WSL distro. The console container
  mounts the socket and uses `LIMES_LAUNCHER=socket` with profile `kiri`. Paths may be
  Windows drives, WSL paths or `\\wsl.localhost\...`.
- **macOS + Docker Desktop / OrbStack / Colima**: Node talks to the host-side engine socket
  directly over HTTP, while the console container binds the VM's `/var/run/docker.sock` and
  uses profile `docker`. The console state is a **named Docker volume** (`limes-console-state`
  → `/state`), keeping SQLite WAL on the VM filesystem; the config dir stays on the host.

This directory is the thin **host entry** that creates the console container itself, with the
state/config mounts, the Docker socket group and the loopback UI port. It is the counterpart
of the Linux `limes-console setup`/`start`/`down` bootstrap: both start the same
`limes-console:dev` container on `limes-console-net`. The console server always runs in the
container ([ADR 0030](../../docs/adr/0030-containerized-console-and-socket-launcher.md)).

It is **Node.js standard library only** (tested with Node 26.13.1 and Node 24; no npm dependencies).
It does not modify the console, the runtime or the host. The person guide, with the
Kiri/WSL layout and current verification status, is
[docs/kiri-local.md](../../docs/kiri-local.md); the launcher contract is in
[the console README](../../console/README.md).

## MCP internal network

`up` creates (or reuses, only if it carries the `limes/console-network=limes-launcher`
label) the user-defined Docker network `limes-console-net`. The console and every session
container join it, so the gateway can reach the console's internal MCP lease API at
`http://limes-console:18991`. The launcher passes a fresh service token to the console as
`LIMES_MCP_INTERNAL_TOKEN`; the console's own launcher forwards it only to session gateways.
The internal API is not published on the host; the console's UI port remains
`127.0.0.1:<port>` only.

## Commands

Run from the repository root with Windows Node (Kiri/WSL) or macOS Node (Docker Desktop,
OrbStack or Colima):

```powershell
node tools/limes-launcher/limes-launcher.mjs up
node tools/limes-launcher/limes-launcher.mjs status
node tools/limes-launcher/limes-launcher.mjs down
node tools/limes-launcher/limes-launcher.mjs bridge --state-file FILE --allow-origin LIST [--picker CMD]
node tools/limes-launcher/limes-launcher.mjs --help
```

| command | does | exit code |
|---|---|---|
| `up` | stops a stale bridge, starts a fresh detached host bridge (P2), replaces our console container with a fresh one, waits for `GET /api/health`, prints `URL:` and `Token:` once | 0 healthy; 2 error (a half-started container is removed and the bridge it started is rolled back) |
| `down` | stops the host bridge recorded in `<state-dir>/host-bridge.json` (even when the console container is already absent), then stops and removes only the console container this launcher owns, then best-effort stops/removes the owned `limes-toolhost` container when it carries the console's exact labels (`app.kubernetes.io/name=limes`, `limes/console-role=toolhost`, `limes/console-managed-by=limes-console`; a foreign same-name container is left untouched with a warning, and toolhost inspect/stop/remove failures only warn and never change the exit code); session containers and other state files stay | 0 removed or already absent; 2 error |
| `status` | prints whether our console container is running, its container id and URL, and probes health (output unchanged; no bridge line) | 0 running; 1 not running or absent; 2 error or a same-named foreign container |
| `bridge` | **internal / host-owned:** run the loopback host bridge that `up` starts detached (P2, [ADR 0034](../../docs/adr/0034-local-host-bridge.md)); token from `LIMES_HOST_BRIDGE_TOKEN`, never argv/logs/state | 0 clean stop; 2 bad token/options or bind error |
| `--help`, `-h` | prints the flag reference | 0 |

`up` is deliberately **not** idempotent as a no-op: it replaces an existing owned
`limes-console` container and prints a new one-time token every time (the token is never
saved, so a restart has to rotate it). An already-running session container is untouched.

## Defaults and options

| flag | default | environment fallback |
|---|---|---|
| `--image IMAGE` | `limes-console:dev` | `LIMES_CONSOLE_IMAGE` |
| `--name NAME` | `limes-console` | `LIMES_CONSOLE_NAME` |
| `--port PORT` | `18991` | `LIMES_CONSOLE_PORT` |
| `--state-dir DIR` | Windows: `<WSL home>/.limes` (resolved after Kiri; on the chosen distro's ext4, the `kiri` distro on 0.3.4; bound directly on 0.3.4, `/mnt/wsl/kiri/roots/<distro>` mapped on legacy 0.3.3); macOS: the host bridge-state dir `~/.limes` (`~/.config` not used for state) | `LIMES_HOME` |
| `--config-dir DIR` | Windows: `%APPDATA%\limes` (fallback `%USERPROFILE%\.config\limes`); macOS: `~/.config/limes` (`$XDG_CONFIG_HOME/limes`) | `LIMES_CONSOLE_CONFIG_DIR` |
| `--session-image IMAGE` | `limes:dev` | `LIMES_LAUNCHER_IMAGE` |
| `--api-base URL` | unset (gateway default) | `LIMES_LAUNCHER_API_BASE` |
| `--api-style STYLE` | unset (gateway default) | `LIMES_LAUNCHER_API_STYLE` |
| `--wsl-distro NAME` | auto-detect the default WSL distro, then the `kiri` distro for Kiri 0.3.4 | `LIMES_LAUNCHER_WSL_DISTRO` |
| `--socket PATH` | Windows: `/run/kiri/docker.sock` (Kiri 0.3.4; probed in the default distro, then the `kiri` distro) or legacy `/mnt/wsl/kiri/sockets/<distro>/docker.sock`; macOS: auto-detect (`/var/run/docker.sock`, `~/.docker/run/docker.sock`, `~/.orbstack/run/docker.sock`, `~/.colima/default/docker.sock`, `~/.colima/docker.sock`) | `LIMES_CONSOLE_SOCKET` |
| `--state-volume NAME` | macOS, and Kiri layouts with no daemon-visible rootfs mount: `limes-console-state` (mounted at `/state`) | `LIMES_CONSOLE_STATE_VOLUME` |
| `--daemon-socket PATH` | macOS only: `/var/run/docker.sock` (the socket path **inside the engine VM** bound into the console) | `LIMES_CONSOLE_DAEMON_SOCKET` |
| `--no-open` | macOS: do not open the browser after `up` | `LIMES_NO_BROWSER=1` |
| `--timeout SECONDS` | `30` | `LIMES_CONSOLE_TIMEOUT` |
| `--restart POLICY` | `unless-stopped` | `LIMES_CONSOLE_RESTART` |
| `--state-file FILE` | `up`: `<state-dir>/host-bridge.json` | — (bridge command only) |
| `--allow-origin LIST` | bridge auto-allows its own loopback origins | — (bridge command only; `up` passes `http://127.0.0.1:<port>,http://localhost:<port>`) |
| `--picker CMD` | Windows PowerShell `FolderBrowserDialog` | `LIMES_HOST_BRIDGE_PICKER` (bridge command only; `up` passes the host env) |

`--state-file`, `--allow-origin` and `--picker` are valid only with the `bridge` command.
`--wsl-distro` and `--state-volume`/`--daemon-socket`/`--no-open` are platform-specific
(Windows and macOS respectively) and are rejected on the other platform.
The `bridge` command takes `LIMES_HOST_BRIDGE_TOKEN` from the environment (required; 64
lower-case hex), and reads `LIMES_HOST_BRIDGE_MAX_FILES`/`_MAX_BYTES`/`_MAX_FILE_BYTES`
(defaults 200 / 128 MiB / 32 MiB) and `LIMES_HOST_BRIDGE_PICKER` (host-owned override; tests
and headless hosts use it instead of the PowerShell dialog). The default picker is a
PowerShell STA `System.Windows.Forms.FolderBrowserDialog`; its command construction is
unit-tested and the picker is injectable, so tests need no GUI.

A flag wins over its environment fallback. `--restart` takes `no`, `always`,
`unless-stopped` or `on-failure[:N]` and is applied to the console container only (see
*What `up` does*). **Environment parity with Linux `start`:** `up` forwards the same optional
console knobs when set on the host: `LIMES_MAX_SESSIONS_PER_OWNER`,
`LIMES_MAX_SPEND_USD_PER_OWNER`, `LIMES_RETENTION_DAYS`, the nine file limits
(`LIMES_MAX_UPLOAD_BYTES`, `LIMES_MAX_SESSION_SOURCE_BYTES`, `LIMES_MAX_SOURCES`,
`LIMES_MAX_ARTIFACT_BYTES`, `LIMES_MAX_ARTIFACTS`, `LIMES_UPLOAD_TTL_SECONDS`,
`LIMES_MAX_PREVIEW_BYTES`, `LIMES_MAX_TREE_ENTRIES`, `LIMES_MAX_TREE_DEPTH`),
`LIMES_TOOLHOST_URL`, `LIMES_TOOL_AUTO_GLOBAL`, `LIMES_TOOL_PROPOSALS`, and
`LIMES_LAUNCHER_USER` (validated `uid:gid`; on macOS defaults to `1000:1000` for session
containers). `LIMES_AUDIT_FILE` is always `/state/audit/usage.jsonl` and
`LIMES_LAUNCHER_SELINUX` is always `off` on these entries; Linux `start` resolves SELinux on
the host. `LIMES_GIT_TOKEN*` are never forwarded: use `<config>/git.token`. Invalid numeric /
URL values are rejected by the console at startup; `LIMES_LAUNCHER_USER` is validated before
the container is created. The default image is the **unified** console image `limes-console:dev`
(the static console + UI + curl + `kubectl`; `just console-image`). The no-`kubectl` slim
`limes-console:dev` is the local slim image (no `kubectl`): `just console-image`, or
`kiri build -t limes-console:dev -f deploy/container/Containerfile.console-image .`;
`kubectl` is only used by the Kubernetes launcher backend (51.8 MiB installed in Alpine 3.20),
so local installs no longer carry it. The full `limes-console-k8s:dev` (or published
`ghcr.io/xudaotutou/limes-console`) is for Kubernetes; pass `--image` if you only have that
one. `up` never pulls images. Two further environment-only settings are passed through:
`LIMES_PERSON_LABEL` (forwarded only when non-empty; the console defaults to `person`) and
`LIMES_TOOLHOST_IMAGE` (the image for the console-managed local `limes-toolhost` container;
default `limes-toolhost:dev`; a published tag such as `ghcr.io/xudaotutou/limes-toolhost:0.21.0`
works).

A flag wins over its environment fallback. Windows paths may be absolute Windows paths
(`C:\...`, `E:\...`, or `\wsl.localhost\<distro>\...`) or absolute paths in the
selected WSL distro (`/home/you/...`); see *Path mapping* below. **Windows/Kiri:** the state
directory defaults to `<WSL home>/.limes` on the distro's ext4 (resolved after Kiri is known);
a Windows-drive (DrvFs) state dir is refused before anything is created because it cannot host
the console's SQLite WAL `console.db`. **macOS:** the console state is the named volume
`limes-console-state`; `--state-dir` defaults to `~/.limes` and holds only `host-bridge.json` on
the host. See *State directory* below.

## What `up` does

1. Finds the engine socket. **Windows/Kiri:** in the default WSL distro it reads
   `$WSL_DISTRO_NAME`, checks for the Kiri 0.3.4 native socket `/run/kiri/docker.sock`, and
   looks for legacy `/mnt/wsl/kiri/sockets/<name>/docker.sock`; if the default distro has
   neither, it probes the `kiri` WSL distro for `/run/kiri/docker.sock` (Kiri 0.3.4 runs its
   engine there). If the default distro has no socket but exactly one other legacy socket
   directory exists, that one is used; several candidates need `--wsl-distro`. `--socket`
   overrides the path (and `--wsl-distro NAME` checks `NAME`'s native socket first, then the
   legacy one). The socket's numeric group id is read with `stat -c %g`. On Kiri 0.3.4 the
   transport is the Windows named pipe `\\.\pipe\kiri` (Node HTTP directly, probing
   `/version`); legacy 0.3.3 uses `curl` or `python3` inside WSL. **macOS:** `--socket` /
   `LIMES_CONSOLE_SOCKET`, then `DOCKER_HOST=unix://...`, then the first reachable candidate
   (Docker Desktop, OrbStack, Colima); an explicit socket must answer. Node talks to the host
   socket over HTTP; the console container binds `--daemon-socket` (default
   `/var/run/docker.sock`, the VM-side socket), never the host forwarder.
2. Maps the state and config directories to daemon-visible paths and refuses unsafe
   layouts: state and config may not be the same or nested either way; a filesystem root,
   drive root, distro rootfs root or shared home (`%USERPROFILE%` itself, `/home/<user>`,
   `/root`, `/tmp`, distro root) cannot be the state/config directory. On Windows the default
   state dir is `<WSL home>/.limes` on the chosen distro's ext4; Kiri 0.3.4 binds WSL paths
   directly (identity), legacy 0.3.3 maps them under `/mnt/wsl/kiri/roots/<distro>`, and a
   layout with neither falls back to the named state/config/secrets volumes (console `0:0`).
   A Windows-drive (DrvFs) state dir is refused before anything is created because SQLite WAL
   cannot live there. On macOS the state is a named volume, and `--state-dir` is only the
   host bridge-state directory. There is **no `provider.key`** (ADR 0035): after the preflight
   passes it creates the state directory, the config directory and its `0700` `secrets/` store
   (on Windows `chmod 700` in WSL; DrvFs config dirs cannot enforce POSIX modes and need
   Windows ACLs). The WSL-ext4 state directory is chowned `1000:1000` so the uid-1000 console
   can write `console.db` even when the default `<WSL home>/.limes` sits under root-owned
   `/root`; a chown failure stops `up` before Docker or the bridge. Nothing is created before
   these checks.
3. Checks that the console image and the session image are present (`GET
   /images/<image>/json`, `GET /images/<sessionImage>/json`). **It never pulls**: a missing
   image is an error naming `--image` / `--session-image`. On macOS it also ensures the
   state volume exists and reads its `Mountpoint` for `LIMES_LAUNCHER_HOST_HOME`.
4. If a container named `<name>` exists, verifies all three ownership labels. A foreign
   container is refused and not touched. An owned console is stopped and removed first; a
   stale owned `limes-toolhost` (running or stopped) is also removed best-effort so the new
   console starts a fresh one with the right state bind/image (a foreign same-name toolhost
   is never touched; the console reports the toolhost failure itself).
   **Host bridge (P2, before the container):** `up` stops any stale bridge recorded in
   `<state-dir>/host-bridge.json`, mints a fresh 64-hex bridge token (never printed), spawns
   this launcher's own `bridge` command as a **detached child** (state file
   `<state-dir>/host-bridge.json`, `0600`, `{pid,url,origins,started_at}`, no token; env
   `LIMES_HOST_BRIDGE_TOKEN` + filtered host env including `LIMES_HOST_BRIDGE_PICKER`/limits),
   waits up to 5 s for the state file and `/health`, and passes `LIMES_HOST_BRIDGE_URL`/
   `LIMES_HOST_BRIDGE_TOKEN` into the console container only when it came up. Because `up`
   returns after `/api/health`, the bridge must outlive it; `down` stops it. A bridge failure
   prints a warning (secrets redacted) and continues without bridge env (`host_bridge: null`);
   a failed container start rolls back the bridge this `up` started.
5. Creates the container through the Docker Engine API (via the Windows named pipe on Kiri
   0.3.4; legacy falls back to `curl` in WSL, then `python3`) and starts it. The create body
   sets `HostConfig.RestartPolicy` from
   `--restart` (default `unless-stopped`): if the console process exits, the runtime
   restarts it with the same environment — same token, same `/state` — while `down` or an
   explicit stop does not. Session containers never get a restart policy: they are one-shot
   tasks (see [ADR 0012](../../docs/adr/0012-kiri-socket-first.md#update-2026-12-19-why-the-host-entry-does-not-apply-compose)).
   On a start error or an unhealthy start it reads the tail of the container logs (token
   redacted), prints them, removes the new container and exits 2.
6. Polls `http://127.0.0.1:<port>/api/health` until it returns HTTP 200 with `{"ok":true}`
   (default 30 s). It meanwhile inspects the container about once a second so a crash is
   reported at once instead of after the timeout.
7. Prints `URL:` and `Token:` once. The token is 32 random bytes as 64 lower-case hex. On
   macOS it then opens the URL with `open` best-effort unless `--no-open`/`LIMES_NO_BROWSER=1`
   is set; a browser failure is only a warning.

The container is created from the image's own entrypoint (`limes-console`); `up` does not
override `Cmd` or `User` on Windows/Kiri. On macOS it sets `User: "0:0"` and
`GroupAdd: ["0"]` (the console root ownership handoff then works against the state volume,
while session containers still run as `LIMES_LAUNCHER_USER`, default `1000:1000`). It publishes `127.0.0.1:<port>` to the console's `18991/tcp` and
sets `LIMES_CONSOLE_LISTEN=0.0.0.0:18991` inside the container, because a published port is
reached through the bridge network rather than the container's loopback.

**Soft stop** works on this path: the console sends Engine API
`POST /containers/<agent>/kill?signal=SIGUSR1` to the agent container (where `limes` is PID
1), so `POST /api/sessions/{id}/stop` returns 200 and the in-flight command stops with exit
130. Kubernetes stays 501; `up` does not change this — it is the socket launcher's job.

## Why not Compose?

`deploy/compose.yaml` is the single-task development/acceptance manifest, not a launcher
backend. Durable launches need per-object IDs, ordered conditional deletes, label
reconciliation and a narrow runtime client, which the Compose project model does not
provide; the only thing Compose would add for the console container — auto-restart — is one
`HostConfig.RestartPolicy` field. See
[ADR 0012](../../docs/adr/0012-kiri-socket-first.md#update-2026-12-19-why-the-host-entry-does-not-apply-compose).

### Environment passed to the console container

| variable | value |
|---|---|
| `LIMES_CONSOLE_TOKEN` | fresh 64-hex token for this `up` |
| `LIMES_CONSOLE_LISTEN` | `0.0.0.0:18991` |
| `LIMES_HOME` | `/state` |
| `LIMES_UI_DIST` | `/ui` |
| `LIMES_LAUNCHER` | `socket` |
| `LIMES_LAUNCHER_PROFILE` | `kiri` on Windows/Kiri; `docker` on macOS |
| `LIMES_LAUNCHER_SOCKET` | `/var/run/docker.sock` |
| `LIMES_LAUNCHER_HOST_HOME` | daemon-visible path of the state root: the WSL-ext4 state dir itself on Kiri 0.3.4 (direct bind), `/mnt/wsl/kiri/roots/<distro>/...` on legacy 0.3.3, or the state volume's `Mountpoint` on macOS / the volume fallback |
| `LIMES_LAUNCHER_PROVIDER_LEASE` | `1` — the local gateway leases from the console (no `provider.key`) |
| `LIMES_CONSOLE_CONFIG_DIR` | `/config` (config-dir `git.token` fallback) |
| `LIMES_CONSOLE_SECRETS_DIR` | `/config/secrets` (the console-owned secret store) |
| `LIMES_TOOLHOST_IMAGE` | image for the optional, lazily started console-managed `limes-toolhost` container (`LIMES_TOOLHOST_IMAGE` on the host; default `limes-toolhost:dev`; no container starts while no Wasm tool is active) |
| `LIMES_PERSON_LABEL` | the person label when `LIMES_PERSON_LABEL` is set on the host (otherwise the console's `person` default) |
| `LIMES_LAUNCHER_IMAGE` | the session image (`--session-image`, default `limes:dev`) |
| `LIMES_LAUNCHER_API_BASE` | optional provider base for launched sessions (`--api-base`, e.g. `http://host.docker.internal:3425/v1`) |
| `LIMES_LAUNCHER_API_STYLE` | optional wire style (`--api-style`: `openai`, `anthropic`, `auto`) |
| `LIMES_AUDIT_FILE` | `/state/audit/usage.jsonl` (fixed under the state mount) |
| `LIMES_LAUNCHER_SELINUX` | `off` on Windows/Kiri and macOS |
| `LIMES_LAUNCHER_USER` | optional host env `LIMES_LAUNCHER_USER` (`uid:gid`); macOS defaults to `1000:1000` |
| forwarded settings | the quota/retention/file-limit/toolhost envs listed under *Defaults and options*, each only when set on the host |
| `LIMES_HOST_BRIDGE_URL` | the local host bridge's loopback URL (`http://127.0.0.1:<port>`), set **only when the bridge started** (P2); read by the console and returned by authenticated `GET /api/host` as `host_bridge.url` |
| `LIMES_HOST_BRIDGE_TOKEN` | the per-`up` 64-hex bridge token, set **only when the bridge started**; never logged/printed/persisted, never in a URL; returned only by `GET /api/host` as `host_bridge.token` |

Both bridge variables are absent when the bridge could not start, so `GET /api/host` reports
`host_bridge: null` and the UI hides Open a folder / Save to folder. The bridge child also
receives the host-side `LIMES_HOST_BRIDGE_PICKER` and `LIMES_HOST_BRIDGE_MAX_*` values
(`filterHostEnv`), never the console token or provider key.

### Mounts, user and labels

| daemon-visible bind source | in the container | mode |
|---|---|---|
| state directory (Windows/Kiri; bound directly on 0.3.4, roots-mapped on legacy 0.3.3) or named volume `limes-console-state` (macOS / volume fallback) | `/state` | `rw` |
| config directory (`git.token`) or named volume `limes-console-config` (volume fallback) | `/config` | `ro` |
| `<config>/secrets` (console secret store) or named volume `limes-console-secrets` (volume fallback) | `/config/secrets` | `rw` |
| Kiri's Docker socket (Windows; `/run/kiri/docker.sock` on 0.3.4, bound at `/var/run/docker.sock` in the console); `--daemon-socket`, default `/var/run/docker.sock` (macOS VM-side socket) | `/var/run/docker.sock` | `ro` |

**Windows/Kiri:** on the direct-bind layout the console runs as `User: "0:0"` with
`HostConfig.GroupAdd = ["0"]`. Running as root is required because a Windows-drive (DrvFs)
config directory stays root-owned and rejects `chmod`/writes from uid 1000; the root console
can enforce and write `<config>/secrets` and hands the per-session, ephemeral and audit
directories to `LIMES_LAUNCHER_USER` (default `1000:1000`) and the image user itself, just
like Linux `start`. The socket is `root:<gid>` mode `0660` on the WSL side; Kiri presents it
as `root:root` `0660` inside the container, which root can open without supplementary groups.
`up` still chowns the WSL-ext4 state directory to `1000:1000` after creating it (its contents
are left alone) so session containers can traverse the state tree. On the named-volume
fallback (no roots mount and no direct bind) the console is also `User: "0:0"` with
`GroupAdd: ["0"]`. **macOS:** the console runs as `User: "0:0"` with `GroupAdd: ["0"]`;
session containers still run as `LIMES_LAUNCHER_USER` (default `1000:1000`), and the existing
console root ownership handoff chowns per-session dirs against the state volume. The config
directory is mounted only into the console container, never into session containers.

The console container carries exactly these ownership labels:

| label | value |
|---|---|
| `app.kubernetes.io/name` | `limes` |
| `limes/console-managed-by` | `limes-launcher` |
| `limes/console-role` | `console` |

`up` (replacement), `down` and `status` require all three; a same-named container with
other labels is reported as foreign (exit 2 for `status`, a refusal for `up`/`down`) and
is never removed. These are not the session labels (`limes/session`,
`limes/managed-by=console`), which the session launcher puts on agent/gateway containers.

## Path mapping (Windows -> WSL -> Kiri daemon)

Windows drives are `/mnt/<letter>` to Kiri's daemon under both layouts. For WSL paths: on
**Kiri 0.3.4** the daemon runs in the `kiri` WSL distro with no shared roots mount, so a WSL
path binds **directly** (`identity`); on **legacy Kiri 0.3.3** the daemon sees a distro's root
filesystem at `/mnt/wsl/kiri/roots/<distro>`, so `/home/...` maps under that prefix. `up`
computes both views and passes only daemon-visible paths in bind sources:

| what | where it is | daemon-visible bind source |
|---|---|---|
| state on Windows | `C:\Users\you\.limes` | `/mnt/c/Users/you/.limes` |
| config on Windows | `C:\Users\you\AppData\Roaming\limes` | that same `/mnt/c/...` path |
| state in the WSL distro (0.3.4) | `/home/you/.limes` | `/home/you/.limes` |
| state in the WSL distro (legacy 0.3.3) | `/home/you/.limes` | `/mnt/wsl/kiri/roots/<distro>/home/you/.limes` |
| the socket (0.3.4) | `/run/kiri/docker.sock` | the same path (and `\\.\pipe\kiri` for Node) |
| the socket (legacy 0.3.3) | `/mnt/wsl/kiri/sockets/<distro>/docker.sock` | the same path |

`wslpath -u` converts a Windows drive path; on legacy 0.3.3 a WSL path gets the rootfs prefix
(an already host-visible `/mnt/wsl/kiri/roots/...` path is kept), while on 0.3.4 it binds
directly. `\wsl.localhost\<distro>\...` is accepted when `<distro>` is the selected distro.
`LIMES_LAUNCHER_HOST_HOME` is always the daemon-visible state path, because the console's
socket launcher builds session state bind sources from it.

**Windows/Kiri:** the state directory is mounted read-write at `/state`. Anything inside it
is reachable by the console and by the state binds its sessions get; do not put unrelated
files in it. The P2 host bridge's `host-bridge.json` (`0600`, `{pid,url,origins,started_at}`,
never the token, no folder path or grant) lives beside the state, written by `up`/`bridge`
and removed by `down`/clean SIGTERM. A WSL-path `--state-dir` is mapped to its
`\\wsl.localhost\<distro>\...` form for the Windows Node bridge process; the state file is
host-side process state, not part of the console's backup set. **macOS:** `/state` is the
named volume `--state-volume`; the host `--state-dir` (default `~/.limes`) holds only
`host-bridge.json` and is separate from `<config>` as well.
The config directory must stay outside the state (enforced), so `git.token` and the secret
store cannot appear in a state bind. `up` creates `<config>/secrets`, `chmod 700` in WSL, and
mounts it read-write at `/config/secrets` into the console container only; that is the
console-owned secret store for provider/MCP credentials (values are files, DB holds only
`credential_ref` ids). On a DrvFs config dir POSIX `0700` is not enforced; protect it with
Windows ACLs. For P1b HTTPS Git remotes and skill import, **`git.token`** (`0600`) goes in the
config directory: the directory is mounted read-only at `/config`, and the console launcher
reads `/config/git.token` via `LIMES_CONSOLE_SECRETS_DIR`'s parent / `LIMES_CONSOLE_CONFIG_DIR`.
The token is then used only for `git` clone/push children (never argv/logs/DB/sources/session
env). `up` does not forward `LIMES_GIT_TOKEN`/`LIMES_GIT_TOKEN_FILE` (or `LIMES_GIT_USERNAME`);
use the config-dir file on this path, or a hand-run console/K8s environment for the env/file
forms. Put `git.token` in the config dir, never the state dir.
Since ADR 0031 the state directory also holds the session file store — upload staging
(`uploads/`), snapshot blobs under `files/<session>/artifacts/`, upload seeds
(`workspaces/<session>/sources/`), P1b repository seeds (`workspaces/<session>/` including
`.git`), and the session record (`sessions/<session>/`) — so the
socket launcher reports `files: true` at `GET /api/host` and file sources work without extra
mounts. Since ADR 0032 Phase 1 it also holds the console's SQLite WAL control-plane store,
`console.db` (+ `-wal`/`-shm`), which carries launches, `request_id` idempotency, console
audit (25 actions), the file-facts metadata (`file_sessions`, `sources`, `artifacts`) and
the ADR 0035 person registries (`providers`, `mcp_servers`, `skills`, `secrets` metadata,
`toolhost`); the legacy
`launches.jsonl`, `console-audit.jsonl` and `files/<session>/{sources,artifacts}.json` are
imported once on first open and renamed `.imported`. The agent's `/state` bind is read-only,
so it can read `console.db`/`files/` but cannot write them; the DB and file facts are
host-owned.

**WAL needs WSL ext4 or a VM volume, never a Windows DrvFs bind or a macOS VirtioFS bind.**
SQLite WAL uses shared memory and POSIX file locking. On **Windows/Kiri** the state directory
must live on WSL ext4: `up` defaults `--state-dir` to `<WSL home>/.limes` (on the chosen
distro's ext4) and **refuses a Windows-drive (DrvFs) state dir before creating anything**;
pass a WSL path explicitly (`/home/you/.limes` or `\\wsl.localhost\<distro>\home\you\.limes`).
Kiri 0.3.4 binds that WSL path directly; legacy 0.3.3 maps it under the roots mount; a layout
with neither falls back to the named volume `limes-console-state`. On **macOS** the console
state is the named Docker volume `--state-volume` (`limes-console-state`), which lives on the
VM's local ext4; `--state-dir` is only the host bridge-state directory, not a `/state` bind.
Keep one console per state root (single writer).
Back up `console.db` with SQLite `.backup`/`VACUUM INTO`, or stop the console and copy the DB
with `-wal`/`-shm` together; on macOS export the state volume (stop the console first) plus
`<config>/secrets` and `git.token`. The DB is not backed up by this launcher; rules are in
[docs/local-first.md](../../docs/local-first.md#console-state-store-sqlite-wal).

ADR 0035 closed the previous registry/provider-key/toolhost gap. `up` forwards the same
quota/retention/file-limit/toolhost knobs as Linux `start` (see *Environment passed to the
console container*), plus `LIMES_PERSON_LABEL`, `LIMES_TOOLHOST_IMAGE` and the `0700`
secret-store mount; `LIMES_GIT_TOKEN*` are not forwarded (use `<config>/git.token`). The P2
bridge is separate: its child receives the host-side `LIMES_HOST_BRIDGE_PICKER` and
`LIMES_HOST_BRIDGE_MAX_*` values, and `up` passes `LIMES_HOST_BRIDGE_URL`/`_TOKEN` into the
console only when the bridge started (and never into a session).

## Talking to the Docker API

**Windows/Kiri 0.3.4:** Node speaks HTTP over the Windows named pipe `\\.\pipe\kiri`
(`http.request({socketPath})`) and probes `/version`; if the pipe does not answer it falls
back to the in-WSL transports below, so legacy Kiri keeps working. **Legacy Windows/Kiri
0.3.3:** the host entry runs `wsl.exe -d <distro> --exec curl ...` (or `python3`) with the
request body on stdin and does not build a shell command line. `--exec` is important: it
passes the argument vector directly to `execve`; the plain `--` form lets WSL re-parse the
line as a shell command and breaks on spaces/quotes. The token travels in the create request's
JSON body, never in a command line argument. If the distro has neither curl nor Python 3 the
entry errors with that name.

**macOS:** Node uses `http.request({socketPath})` against the host forwarder socket and sends
the same JSON body; no curl/Python is required on the host. `--daemon-socket` is the separate
VM-side path bound into the console (default `/var/run/docker.sock`; Docker Desktop, OrbStack
and Colima all expose that path inside the VM). Docker Desktop Enhanced Container Isolation
may block socket mounts unless the image is allowlisted.

## macOS (Docker Desktop, OrbStack, Colima)

`up`/`down`/`status` work on `darwin` with the same console image, network, labels, bridge and
env contract as Windows/Kiri:

- **State:** named volume `--state-volume` (default `limes-console-state`), mounted
  `volume:/state:rw`, daemon-visible `Mountpoint` passed as `LIMES_LAUNCHER_HOST_HOME`.
  `down` leaves the volume; remove it deliberately (`docker volume rm`).
- **Config:** `~/.config/limes` (`$XDG_CONFIG_HOME/limes`) on the host, bind-mounted
  `/config:ro` + `secrets` rw; `up` creates it and `chmod 700` on `secrets`.
- **Bridge state:** `--state-dir` (default `~/.limes`) is host-side only and holds
  `host-bridge.json` (`0600`, no token); `down` stops the bridge before touching Docker.
- **User/socket:** `.User = "0:0"`, `GroupAdd: ["0"]`, profile `docker`, daemon socket bind
  `/var/run/docker.sock`; host-side engine detection order is `--socket`/`LIMES_CONSOLE_SOCKET`
  → `DOCKER_HOST=unix://...` → `/var/run/docker.sock` → `~/.docker/run/docker.sock` →
  `~/.orbstack/run/docker.sock` → `~/.colima/default/docker.sock` → `~/.colima/docker.sock`.
- **Picker/browser:** the bridge default picker is `osascript` (`choose folder`, purpose-aware);
  `LIMES_HOST_BRIDGE_PICKER`/`--picker` still win. `up` opens the URL with `open` unless
  `--no-open`/`LIMES_NO_BROWSER=1`.
- **Images:** `up` never pulls. Release images are built on the CI runner architecture
  (amd64); Apple Silicon needs Rosetta emulation or locally built arm64 images (the console
  image can be built natively from `Containerfile.console-image`; `limes:dev`/toolhost have
  no arm64 build path in this tree yet).
- **Not supported:** Podman machine (`podman machine inspect` sockets are dynamic and the
  daemon bind path is not `/var/run/docker.sock`); use Docker Desktop/OrbStack/Colima, or
  Linux `limes-console start` with a Linux VM.
- **Live-unverified:** socket bind, volume `Mountpoint`, root chown on the volume, osascript,
  `open`, WAL-on-volume and Apple Silicon images have offline fake-engine tests only; no
  macOS runner or live mac run is recorded in this tree.

## Tests

```powershell
bun test tools/limes-launcher/test
```

Windows uses Bun for JS tests (`just ui-test` also invokes `bun`; `just` resolves its Python
helpers through `uv` on Windows and `python3` on Linux/macOS). The suite is **151 tests**:
**138 pass + 13 platform skips** on Windows (the skips are POSIX-only: Unix sockets, `0600`
mode bits, symlink/FS walker cases, SIGTERM cleanup, `/bin/sh` picker override and macOS
path/volume flows); on POSIX those 13 run too. The suite is offline: fake Docker clients/WSL
runners for the commands and transports, a real loopback HTTP server for the health probe,
fake picker dirs and a fake picker for the bridge tests, and subprocess checks of `--help`.
`test/bridge.test.mjs` covers the bridge protocol (CORS/Origin/Host/Bearer, picker
cancel/`503`/concurrent `409`, walk/skip/secret rules, sorted POSIX paths + SHA-256 manifest,
limits, read re-verification, `plan`, atomic write/overwrite confirmation, symlink/traversal
refusal), the PowerShell picker command construction/injection, and state-file handling, with
fake pickers (injected spawn on Windows), plus a real detached `bridge` child smoke on
loopback with a scripted picker (`--picker` and the env fallback). `test/entry.test.mjs`,
`test/cli.test.mjs` and `test/args.test.mjs` cover `up` starting a detached bridge / passing
env only when healthy / rollback on failure, `down` stopping it without a container, env
forwarding, WSL-state defaults/chown-to-1000/DrvFs refusal/path safety, session image preflight and the
bridge CLI/env parsing. `test/wsl.test.mjs` covers the named-pipe transport
(`\\.\pipe\kiri`), Kiri 0.3.4 `/run/kiri/docker.sock` discovery (including the `kiri` distro
probe), direct WSL path mapping and the retained legacy 0.3.3 roots/socket layout; the
transport/mapping suites prefer the pipe on Windows and fall back to curl/python3.
`test/darwin.test.mjs` covers the Unix-socket transport (against a real local
HTTP-over-Unix server), macOS engine detection, volume/state create body, config/secrets
modes, bridge-before-Docker `down`, osascript picker and browser open, plus the Windows
picker PowerShell/`cmd.exe` branches with an injected spawn. The suite needs no Kiri, no
Docker, no GUI, no key or container (runs on Linux and on Windows under Bun with fake
engines; the real PowerShell dialog/osascript and live macOS/Kiri behaviour are not exercised
without a runner). Live Kiri checks are described in [docs/kiri-local.md](../../docs/kiri-local.md).

Layout:

| file | role |
|---|---|
| `limes-launcher.mjs` | executable entrypoint; `runCli` + exit code |
| `lib/args.mjs` | parser, defaults, environment fallbacks, `--help` (incl. `bridge`) |
| `lib/cli.mjs` | WSL/socket resolution, path preflight, command dispatch, env forwarding, bridge state file / `up`/`down` wiring |
| `lib/unix.mjs` | macOS host-side Unix-socket Docker transport and engine-socket detection |
| `lib/darwin.mjs` | macOS host entry: state volume, config/secrets, root user, `up`/`down`/`status`, browser open |
| `lib/paths.mjs` | Windows/WSL/daemon path mapping and refusal rules; Kiri 0.3.4 direct vs legacy 0.3.3 roots layout |
| `lib/wsl.mjs` | `wsl.exe --exec`, distro/socket probe (native `/run/kiri/docker.sock` + legacy), named-pipe and curl/python3 transports |
| `lib/docker.mjs` | Docker API client, create payload, labels, log demux, redaction |
| `lib/entry.mjs` | `up`/`down`/`status` orchestration, health wait and bridge lifecycle |
| `lib/bridge.mjs` | P2 host bridge protocol: loopback HTTP, walker/skip/secret/hash, grants, picker (PowerShell/override), plan/write/path checks (pure Node stdlib) |
| `lib/bridge-main.mjs` | P2 bridge child/lifecycle: `bridge` run, token env, state-file read/write/cleanup, detached spawn, health probe, `up`/`down` start/stop |
| `lib/probe.mjs` | loopback `/api/health` probe |
| `lib/errors.mjs` | error types with exit codes |
| `test/*.test.mjs` | `bun test` suite (`bridge.test.mjs`, `entry.test.mjs`, `args.test.mjs`, ...; 151 tests, 13 POSIX-only skips on Windows) |

## Security notes and limits

- **Kiri is root-equivalent.** The console container mounts the Docker socket and can
  create/remove containers with host-level authority. Anyone holding the console token can
  reach that API. Treat the console as a root-equivalent control plane; expose it only on
  loopback and with a token you would give to someone who may do that.
- The token is generated by `up`, printed once on stdout and never written to disk by the
  launcher. It is part of the container's environment (`docker inspect` shows it to anyone
  who can read the Docker socket) and is redacted from failure log excerpts; it is not in
  the URL or in any argv.
- The console has no TLS. `up` binds the published port to `127.0.0.1` only; put a TLS
  proxy in front if you change that.
- No provider key is required or mounted. Credentials live in the console secret store
  (`<config>/secrets`, mounted read-write at `/config/secrets` in the console container only)
  and are leased to a session's gateway in memory; the config dir and secret store never enter
  a session container.
- P1b: the console image carries `git` and clone/push run in the console container with the
  config-dir `git.token`; the Git token never reaches a session container. `git` is not in the
  agent image.
  Agent/gateway session containers never receive that mount; the state directory is the
  only directory whose subdirectories become session bind sources.
- `up` never pulls images, never touches containers without the three labels, and removes
  only the console container it created during a failed start. It also replaces a stale
  console-owned `limes-toolhost` (exact labels, mirrored from
  `console/launcher/toolhost.mbt`), and `down` best-effort stops/removes the owned toolhost
  after the console; a foreign same-name container is left untouched. It does not remove
  session containers or state. It is not a health supervisor: the container's restart policy
  (default `unless-stopped`, from `--restart`) is the only auto-restart, an
  unhealthy-but-running console is not restarted, and after a reboot or `kiri engine
  restart` run `status` / `up`.
- **Local host bridge (P2, ADR 0034).** `up` starts the loopback host bridge as a detached
  child and passes its URL/token to the console container; `down` stops it (even when the
  console container is already gone) and removes `<state-dir>/host-bridge.json`. The browser
  talks to the bridge directly for **Open a folder…** / **Save to folder…**; the console
  server stays read-only and never learns a folder path. The bridge is loopback-only with
  CORS restricted to the console origins, a per-`up` bearer token, a host-owned native picker
  (PowerShell `FolderBrowserDialog` on Windows, `osascript` on macOS, zenity/kdialog for the
  generic Linux `bridge` command, or `--picker`/`LIMES_HOST_BRIDGE_PICKER` for tests and
  headless hosts), the snapshot skip/secret rules (no override), SHA-256 re-verified reads
  (`409` changed since snapshot), and save `plan` + atomic writes with explicit overwrite/
  changed-since-snapshot confirmation and symlink/traversal refusal. Grants live in bridge
  memory (max 64, oldest evicted; a bridge restart drops them); no folder path, grant or token
  enters `console.db`, audit or logs; the bridge adds no migration and no audit action
  (`console.db` is schema v6 since ADR 0036 [v5 since ADR 0035]; bridge export writes are not console audit rows;
  snapshot uploads use the existing `attach` audit on create and artifact downloads use
  `artifact_download`). The bridge is not
  a host mount or live sync, does not work in K8s/remote consoles (`host_bridge: null` there),
  and does not give the model folder access. See
  [ADR 0034](../../docs/adr/0034-local-host-bridge.md),
  [docs/local-first.md](../../docs/local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder)
  and [docs/operations.md](../../docs/operations.md#local-host-bridge). File I/O itself
  (upload, `sources/`, `outputs/`, artifacts, `GET /api/host` `files: true`) still works
  through the socket launcher and the state mount above.
- Supported platforms: `up`/`down`/`status` run on **Windows (Kiri/WSL)** and **macOS
  (Docker Desktop/OrbStack/Colima)**; on Linux use `limes-console setup`/`start`/`down` (the
  internal `bridge` command is pure Node and runs on any platform with a host picker; tests
  run it with a scripted `LIMES_HOST_BRIDGE_PICKER`). The Node suite runs under Bun on Linux
  and on Windows (where 13 POSIX-only tests skip) against fake engines/transports; there is no
  Windows CI runner, and real PowerShell/osascript, WSL socket/GroupAdd/uid-1000 ownership,
  the Kiri 0.3.4 named pipe, macOS socket bind, volume `Mountpoint` and WAL-on-volume remain
  live-unverified. No installer or signed binary; run from the checkout.
