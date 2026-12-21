# limes-launcher: a Windows host entry for the Limes console on Kiri

`limes-launcher.mjs` starts the `limes-console` container on a Windows machine whose
container runtime is **Kiri 0.3.3**. Kiri exposes its Docker-compatible Engine API on a Unix
socket inside WSL2; the console container mounts that socket and uses the
`LIMES_LAUNCHER=socket` backend (profile `kiri`) to create session containers. This directory
is the thin **Windows host entry** that creates the console container itself, with the
state/config mounts, the Docker socket group and the loopback UI port. It is the Windows
counterpart of the Linux `limes-console setup`/`start`/`down` bootstrap: both start the same
`limes-console:dev` container on `limes-console-net`, and the only real difference is the
Windows path mapping described below. The console server always runs in the container
([ADR 0030](../../docs/adr/0030-containerized-console-and-socket-launcher.md)).

It is **Node.js standard library only** (tested with Node 26.13.1; no npm dependencies).
It does not modify the console, the runtime or the host. The operator guide, with the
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

Run from the repository root with Windows Node:

```powershell
node tools/limes-launcher/limes-launcher.mjs up
node tools/limes-launcher/limes-launcher.mjs status
node tools/limes-launcher/limes-launcher.mjs down
node tools/limes-launcher/limes-launcher.mjs --help
```

| command | does | exit code |
|---|---|---|
| `up` | replaces our console container with a fresh one, waits for `GET /api/health`, prints `URL:` and `Token:` once | 0 healthy; 2 error (a half-started container is removed) |
| `down` | stops and removes only the console container this launcher owns; session containers and state files stay | 0 removed or already absent; 2 error |
| `status` | prints whether our console container is running, its container id and URL, and probes health | 0 running; 1 not running or absent; 2 error or a same-named foreign container |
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
| `--state-dir DIR` | `%USERPROFILE%\.limes` | `LIMES_HOME` |
| `--config-dir DIR` | `%APPDATA%\limes` | `LIMES_CONSOLE_CONFIG_DIR` |
| `--session-image IMAGE` | `limes:dev` | `LIMES_LAUNCHER_IMAGE` |
| `--api-base URL` | unset (gateway default) | `LIMES_LAUNCHER_API_BASE` |
| `--api-style STYLE` | unset (gateway default) | `LIMES_LAUNCHER_API_STYLE` |
| `--wsl-distro NAME` | auto-detect the default WSL distro | `LIMES_LAUNCHER_WSL_DISTRO` |
| `--socket PATH` | `/mnt/wsl/kiri/sockets/<distro>/docker.sock` | `LIMES_CONSOLE_SOCKET` |
| `--timeout SECONDS` | `30` | `LIMES_CONSOLE_TIMEOUT` |
| `--restart POLICY` | `unless-stopped` | `LIMES_CONSOLE_RESTART` |

A flag wins over its environment fallback. `--restart` takes `no`, `always`,
`unless-stopped` or `on-failure[:N]` and is applied to the console container only (see
*What `up` does*). The default image is the **unified** console image `limes-console:dev`
(the static console + UI + curl + `kubectl`; `just console-image`). The no-`kubectl` slim
image `limes-console-kiri:dev` remains available with `--image limes-console-kiri:dev`
(`just console-image-kiri`, or `kiri build -t limes-console-kiri:dev --build-arg
WITH_KUBECTL=0 -f deploy/container/Containerfile.console-image .`); `kubectl` is only used by
the Kubernetes launcher backend (51.8 MiB installed in Alpine 3.20), so the slim image is an
optional way to shrink a local-only install. `up` never pulls images.

A flag wins over its environment fallback. Paths may be absolute Windows paths
(`C:\...`, `E:\...`, or `\wsl.localhost\<distro>\...`) or absolute paths in the
selected WSL distro (`/home/you/...`); see *Path mapping* below. **For the state directory,
pick a WSL ext4/Kiri volume path** (`/home/you/.limes` or
`\wsl.localhost\<distro>\home\you\.limes`): the `%USERPROFILE%\.limes` default maps
to a Windows DrvFs mount under Kiri, which cannot host the console's SQLite WAL database
`console.db`; the console fails at startup with a clear error rather than falling back. See
*State directory* below.

## What `up` does

1. Finds the Kiri socket. In the default WSL distro it reads `$WSL_DISTRO_NAME` and looks
   for `/mnt/wsl/kiri/sockets/<name>/docker.sock`; if the default distro has no socket but
   exactly one other socket directory exists, that one is used; several candidates need
   `--wsl-distro`. `--socket` overrides the path. The socket's numeric group id is read with
   `stat -c %g`.
2. Maps the state and config directories to daemon-visible paths and refuses unsafe
   layouts: state and config may not be the same or nested either way; a filesystem root,
   drive root, distro rootfs root or shared home (`%USERPROFILE%` itself, `/home/<user>`)
   cannot be the state/config directory. It requires a non-empty `provider.key` in the
   config directory, and only after the preflight passes does it create the state
   directory (inside WSL). Nothing is created before these checks.
3. Checks that the console image is present (`GET /images/<image>/json`). **It never
   pulls**: a missing image is an error naming `--image`.
4. If a container named `<name>` exists, verifies all three ownership labels. A foreign
   container is refused and not touched. An owned console is stopped and removed first.
5. Creates the container through the Docker Engine API (via `curl` in WSL, falling back
   to `python3`) and starts it. The create body sets `HostConfig.RestartPolicy` from
   `--restart` (default `unless-stopped`): if the console process exits, the runtime
   restarts it with the same environment — same token, same `/state` — while `down` or an
   explicit stop does not. Session containers never get a restart policy: they are one-shot
   tasks (see [ADR 0012](../../docs/adr/0012-kiri-socket-first.md#update-2026-12-19-why-the-host-entry-does-not-apply-compose)).
   On a start error or an unhealthy start it reads the tail of the container logs (token
   redacted), prints them, removes the new container and exits 2.
6. Polls `http://127.0.0.1:<port>/api/health` until it returns HTTP 200 with `{"ok":true}`
   (default 30 s). It meanwhile inspects the container about once a second so a crash is
   reported at once instead of after the timeout.
7. Prints `URL:` and `Token:` once. The token is 32 random bytes as 64 lower-case hex.

The container is created from the image's own entrypoint (`limes-console`); `up` does not
override `Cmd` or `User`. It publishes `127.0.0.1:<port>` to the console's `18991/tcp` and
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
| `LIMES_LAUNCHER_PROFILE` | `kiri` |
| `LIMES_LAUNCHER_SOCKET` | `/var/run/docker.sock` |
| `LIMES_LAUNCHER_HOST_HOME` | daemon-visible path of the state bind source |
| `LIMES_PROVIDER_KEY_FILE` | `/config/provider.key` (sibling `/config/git.token`, if present, is the P1b Git token) |
| `LIMES_LAUNCHER_IMAGE` | the session image (`--session-image`, default `limes:dev`) |
| `LIMES_LAUNCHER_API_BASE` | optional provider base for launched sessions (`--api-base`, e.g. `http://host.docker.internal:3425/v1`) |
| `LIMES_LAUNCHER_API_STYLE` | optional wire style (`--api-style`: `openai`, `anthropic`, `auto`) |

### Mounts, user and labels

| daemon-visible bind source | in the container | mode |
|---|---|---|
| state directory | `/state` | `rw` |
| config directory | `/config` | `ro` |
| Kiri's Docker socket | `/var/run/docker.sock` | `ro` |

The image runs as uid 1000. The socket is `root:<gid>` mode `0660` on the WSL side and
Kiri presents it as `root:root` `0660` inside the container, so the container gets
`HostConfig.GroupAdd = [<socket gid>, "0"]` (1001 on the authoring machine); `up` does not
change `User`. The state directory must therefore be writable by uid 1000. The config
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

Kiri's daemon sees Windows drives at `/mnt/<letter>` and a WSL distro's root filesystem at
`/mnt/wsl/kiri/roots/<distro>`. It does **not** see the distro's `/home/...` as `/home/...`.
`up` computes both views and passes only daemon-visible paths in bind sources:

| what | where it is | daemon-visible bind source |
|---|---|---|
| state on Windows | `C:\Users\you\.limes` | `/mnt/c/Users/you/.limes` |
| config on Windows | `C:\Users\you\AppData\Roaming\limes` | that same `/mnt/c/...` path |
| state in the WSL distro | `/home/you/.limes` | `/mnt/wsl/kiri/roots/<distro>/home/you/.limes` |
| the socket | `/mnt/wsl/kiri/sockets/<distro>/docker.sock` | the same path |

`wslpath -u` converts a Windows drive path; a WSL path gets the rootfs prefix (an already
host-visible `/mnt/wsl/kiri/roots/...` path is kept). `\wsl.localhost\<distro>\...` is
accepted when `<distro>` is the selected distro. `LIMES_LAUNCHER_HOST_HOME` is always the
daemon-visible state path, because the console's socket launcher builds session state bind
sources from it.

The state directory is mounted read-write at `/state`. Anything inside it is reachable by
the console and by the state binds its sessions get; do not put unrelated files in it.
The config directory must stay outside it (enforced), so `provider.key` cannot appear in a
state bind. For P1b HTTPS Git remotes, **`git.token`** (`0600`) goes beside `provider.key` in
the config directory: the directory is mounted read-only at `/config`, and the console
launcher reads `/config/git.token` as the sibling of `LIMES_PROVIDER_KEY_FILE`. The token is
then used only for `git` clone/push children (never argv/logs/DB/sources/session env). `up`
passes a fixed environment and does not forward `LIMES_GIT_TOKEN`/`LIMES_GIT_TOKEN_FILE` (or
`LIMES_GIT_USERNAME`); use the config-dir file on this path, or a hand-run console/K8s
environment for the env/file forms. Put `git.token` in the config dir, never the state dir.
Since ADR 0031 the state directory also holds the session file store — upload staging
(`uploads/`), snapshot blobs under `files/<session>/artifacts/`, upload seeds
(`workspaces/<session>/sources/`), P1b repository seeds (`workspaces/<session>/` including
`.git`), and the session record (`sessions/<session>/`) — so the
socket launcher reports `files: true` at `GET /api/host` and file sources work without extra
mounts. Since ADR 0032 Phase 1 it also holds the console's SQLite WAL control-plane store,
`console.db` (+ `-wal`/`-shm`), which carries launches, `request_id` idempotency, console
audit and the file-facts metadata (`file_sessions`, `sources`, `artifacts`); the legacy
`launches.jsonl`, `console-audit.jsonl` and `files/<session>/{sources,artifacts}.json` are
imported once on first open and renamed `.imported`. The agent's `/state` bind is read-only,
so it can read `console.db`/`files/` but cannot write them; the DB and file facts are
host-owned.

**WAL needs a WSL ext4/Kiri volume, not a Windows DrvFs bind mount.** SQLite WAL uses shared
memory and POSIX file locking, so the state directory (mounted at `/state` in the console
container) must live on a WSL ext4/Kiri volume, not on `/mnt/c/...` (the default
`%USERPROFILE%\.limes` maps to DrvFs under Kiri and is not suitable). Pass a WSL-path
`--state-dir`/`LIMES_HOME` (for example `/home/you/.limes` or
`\\wsl.localhost\<distro>\home\you\.limes`) or a Kiri-managed ext4 volume. If WAL is
refused, the console fails at startup with a clear error naming the path; there is no fallback
journal mode. Keep one console container per state root (single writer), and back up
`console.db` with SQLite `.backup`/`VACUUM INTO`, or stop the console and copy the DB with
`-wal`/`-shm` together — copying only the DB while it runs can lose committed transactions.
The DB lives on the state directory, which is not backed up by this launcher; the state/DB
rules are in [docs/local-first.md](../../docs/local-first.md#console-state-store-sqlite-wal).
The console's P0.1 file-I/O limits (`LIMES_MAX_*`, `LIMES_UPLOAD_TTL_SECONDS`), the
operator label/quota/retention settings and the Phase 1 tool env
(`LIMES_TOOLHOST_URL`, `LIMES_TOOL_AUTO_GLOBAL`, `LIMES_TOOL_PROPOSALS`) are not forwarded
by `up` yet: they are read from the console container's environment, and `up` passes a fixed
set (see *Environment passed to the console container*). Model-proposed tools/DB serving on
Windows/Kiri therefore need a hand-run console or K8s `serve` until the launcher forwards
them; `limes-console start` on Linux does forward the three tool variables.

## Talking to the Docker API

The host entry runs `wsl.exe -d <distro> --exec curl ...` (or `python3`) with the request
body on stdin and does not build a shell command line. `--exec` is important: it passes the
argument vector directly to `execve`; the plain `--` form lets WSL re-parse the line as a
shell command and breaks on spaces/quotes. The token travels in the create request's JSON
body, never in a command line argument. If the distro has neither curl nor Python 3 the
entry errors with that name.

## Tests

```powershell
node --test tools/limes-launcher/test
```

The suite is offline: fake Docker clients/WSL runners for the commands and transports, a
real loopback HTTP server for the health probe, and subprocess checks of `--help`. It does
not need Kiri, a key or a container. The live Kiri checks are described in
[docs/kiri-local.md](../../docs/kiri-local.md).

Layout:

| file | role |
|---|---|
| `limes-launcher.mjs` | executable entrypoint; `runCli` + exit code |
| `lib/args.mjs` | parser, defaults, environment fallbacks, `--help` |
| `lib/cli.mjs` | WSL/socket resolution, path preflight, command dispatch |
| `lib/paths.mjs` | Windows/WSL/daemon path mapping and refusal rules |
| `lib/wsl.mjs` | `wsl.exe --exec`, distro/socket probe, curl/python3 transport |
| `lib/docker.mjs` | Docker API client, create payload, labels, log demux, redaction |
| `lib/entry.mjs` | `up`/`down`/`status` orchestration and health wait |
| `lib/probe.mjs` | loopback `/api/health` probe |
| `lib/errors.mjs` | error types with exit codes |
| `test/*.test.mjs` | `node --test` suite |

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
- The provider key is only bind-mounted read-only at `/config` in the console container.
- P1b: the console image carries `git` and clone/push run in the console container with the
  config-dir `git.token`; the Git token never reaches a session container. `git` is not in the
  agent image.
  Agent/gateway session containers never receive that mount; the state directory is the
  only directory whose subdirectories become session bind sources.
- `up` never pulls images, never touches containers without the three labels, and removes
  only the console container it created during a failed start. It does not remove session
  containers or state. It is not a health supervisor: the container's restart policy
  (default `unless-stopped`, from `--restart`) is the only auto-restart, an
  unhealthy-but-running console is not restarted, and after a reboot or `kiri engine
  restart` run `status` / `up`.
- **No native folder bridge yet (P2).** `up` does not start a loopback host bridge for
  folder pick/save; `GET /api/host` reports `host_bridge: null` and local files enter only as
  uploaded sources through the console API. The P2 bridge in [ADR 0031](../../docs/adr/0031-session-file-io-sources-workspace-artifacts.md)
  is the planned Windows counterpart of the Linux host entry. File I/O itself (upload,
  `sources/`, `outputs/`, artifacts, `GET /api/host` `files: true`) works through the socket
  launcher and the state mount above; see [docs/local-first.md](../../docs/local-first.md#files-and-outputs).
- Windows only. The entry drives `wsl.exe` and rejects another platform with a clear
  message. It has no installer or signed binary; run it from the checkout.
