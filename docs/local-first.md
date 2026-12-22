# Local-first console

The Limes console is the MoonBit control plane and browser UI. It reads the sessions on a
machine, serves the static UI, and starts sessions through a launcher when you ask it to. It
is **single-operator**: one shared bearer token (`LIMES_CONSOLE_TOKEN`) authenticates every
`/api/*` request, and the optional `LIMES_CONSOLE_TOKEN_USER` (default `operator`) labels the
operator on owner and audit fields. With console provider leasing enabled it owns the provider
registry and reads the credential only to lease it to a session gateway; the key still never
enters the agent environment, argv or logs.

Since 2026-12-20 the console server **always runs in a container**
([ADR 0030](adr/0030-containerized-console-and-socket-launcher.md)). "Local-first" now means
the **Linux host bootstrap** that starts the console container and checks its images, socket
and key boundary, not a console process on the host:

```sh
limes-console setup    # probe runtime/socket, check/pull both images, write config.json + provider.key
limes-console start    # start the limes-console container, print URL + token once, open browser, block
limes-console down     # stop and remove the owned console container
```

The console container runs `limes-console serve` with `LIMES_LAUNCHER=socket` and creates
single-host sessions through the Docker-compatible Engine API over a Unix socket. On
Windows/Kiri the same containerized shape uses
[tools/limes-launcher](../tools/limes-launcher/README.md) instead of `setup`/`start`
([Console on Windows and Kiri](kiri-local.md)); on Kubernetes the same
`limes-console:dev` image runs as a Deployment with `LIMES_LAUNCHER=k8s`
([deploying](deploy.md#the-console-optional)). `serve` remains the in-container,
environment-driven entry. The API and launcher contract are in
[console/README.md](../console/README.md); the deployment shapes in
[deploying](deploy.md); the decision in [ADR 0010](adr/0010-moonbit-console.md) and
[ADR 0030](adr/0030-containerized-console-and-socket-launcher.md).

## What runs where

```
Linux host entry: limes-console setup / start / down
        │  starts the container and publishes 127.0.0.1:<port>
        ▼
limes-console container  ── Engine API over /run/runtime.sock ──►  session containers
  on limes-console-net, alias limes-console                         agent + gateway
  /state rw · /config ro · /run/runtime.sock ro                    on limes-console-net
        │  gateway reaches the console at http://limes-console:18991
        ▼
  operator-run limes-toolhost container on limes-console-net (http://limes-toolhost:19876/mcp)
```

| where | what it is |
|---|---|
| host | the host entry (`limes-console` or on Windows `tools/limes-launcher`), the container runtime or socket, `$LIMES_HOME` state, the config dir with `config.json`/`provider.key`, the MCP registry/secrets. It does **not** serve the console. |
| console container | `limes-console:dev` running `serve` with `LIMES_LAUNCHER=socket` on `limes-console-net`; `/state` read-write, `/config` read-only, the socket read-only; one shared token in its environment; no TLS. It also owns the session file store and the control-plane store under `/state`: `console.db` (SQLite WAL: launches, idempotency, audit, file-facts metadata), upload staging, materialized seeds and host-only `files/<session>/` snapshot blobs ([Files and outputs](#files-and-outputs), [Console state store](#console-state-store-sqlite-wal)). |
| session containers | the agent container (`limes` as PID 1, no provider key) and the gateway container (shares only the agent's network namespace; `/audit` read-write only in the gateway). |
| toolhost | operator-managed `limes-toolhost:dev` on the same private network; the console records and leases its URL, never starts it. |

## Build from source

There are no installers and no signed host binaries. Build the host bootstrap, the UI and the
images from the checkout with `just` (the only build front end; there is no Makefile):

```sh
just moon-console        # build/console/limes-console (native host bootstrap; just console)
just image               # limes:dev, the session/runtime image
just console-image       # limes-console:dev, the unified console image (+ kubectl)
just console-image-kiri  # optional: limes-console-kiri:dev, the no-kubectl slim console image
just ui                  # build/ui, needed only to build the console image / a host UI
```

- `just moon-console` needs the MoonBit toolchain (native target) and a C linker; the console
  source packages live under `console/`. The host binary only bootstraps the container and
  answers `help`/`version`; `just moon-console-musl` builds the static Linux binary that the
  console images copy (`scripts/mooncc`).
- `just image` needs podman (or `PODMAN=docker`) and the musl builds it depends on. It builds
  `limes:dev`, the image sessions run. `just console-image` builds `limes-console:dev`; the
  console container serves the UI baked into that image at `/ui`.
- A host UI directory is no longer required for `start`: `setup` records the image's `/ui` when
  no built UI is found. `--ui-dist` / `LIMES_UI_DIST` still select and validate a host UI
  directory if you have one (for example for the legacy host-run `serve`).
- The console's package tests run in `just moon-test` and its source gate
  (`scripts/check-console-security.sh`) runs in `just check`; `just moon-check` type-checks the
  workspace and `just moon-console-smoke` is a loopback smoke against the built binary. The
  Docker/CI-only smoke of the containerized console + socket launcher is
  `just console-container-test` (`tests/console_container_tests.sh`; not in `just check`).

## Quick start

```sh
just moon-console
just image          # if limes:dev does not exist yet
just console-image  # if limes-console:dev does not exist yet

./build/console/limes-console setup   # probe kiri -> docker -> podman, resolve socket, check both images
./build/console/limes-console start   # start the console container, print URL + token, open the browser
```

`setup` probes the local container runtime, resolves the Docker-compatible socket, checks or
pulls the session image and the console image, picks a provider key, and writes the config
directory. It prints a summary (runtime, both images, socket, command, UI, home, config dir,
key) and the next command.

`start` reads that config, re-checks the layout, key, runtime, socket and both images, creates
or reuses the `limes-console-net` network, and starts the `limes-console` container with the
state, config and socket mounts. It waits for `GET /api/health`, prints the URL and a fresh
token once, opens the base URL in a browser, and blocks. Paste the token into the page's token
form; the page keeps it in `sessionStorage` for that browser tab, never in the URL. `--detach`
prints the URL and token and returns without opening the browser; remove the container later
with `down`.

Stop the console with Ctrl-C or `SIGTERM`: the bootstrap stops and removes the container it
started. Use `--detach` to leave the console running and remove it later with
`limes-console down`. The token is not saved: a later `start` prints a new one, and the
previous token stops working. Use `--no-open` when there is no browser (or set
`LIMES_NO_BROWSER=1`).

If you put `build/console` on `PATH`, the same commands are `limes-console setup`,
`limes-console start` and `limes-console down`.

## Commands and flags

The command surface is defined in [`console/src/cli.mbt`](../console/src/cli.mbt); its
`--help` output is the contract. Parsing is strict: unknown commands or options, missing
values, and extra arguments are usage errors on stderr with exit status 2.

```text
usage: limes-console [COMMAND] [OPTIONS]

With no command (or `serve`), run the console from LIMES_* environment variables (the
in-container and K8s mode; this is the console image entrypoint). `setup`, `start`, `down`
and `bridge` are the Linux host entry that configures and runs the `limes-console` container
(local host bridge: P2).

commands:
  (none), serve      run from the environment (default); requires LIMES_CONSOLE_TOKEN
  setup              detect a runtime and socket, check/pull the session and console images,
                     write config.json and provider.key
  start              start the limes-console container, wait for /api/health, print URL/token,
                     open the browser and block (or --detach); also starts the local host bridge
  down               stop the recorded local host bridge and remove the owned limes-console
                     container (session containers and state stay)
  bridge             run the local-only loopback host bridge for folder pick/snapshot/save
                     (started automatically by start; host-owned, internal)
  version            print the version (also --version)
  help [COMMAND]     this help (also --help, -h; COMMAND is serve, setup, start, down or bridge)
```

Value flags accept `--flag value` or `--flag=value`; boolean flags reject a value. The general
help also lists the `serve` environment and the configuration rules; `limes-console help
setup` / `help start` / `help down` / `help serve` print the per-command contract.

### `setup`

```sh
limes-console setup [--runtime kiri|docker|podman] [--image IMG]
                    [--console-image IMG] [--socket PATH] [--ui-dist DIR]
                    [--listen ADDR] [--key-file FILE] [--config-dir DIR]
                    [--no-pull] [--force]
```

| flag | default | meaning |
|---|---|---|
| `--runtime kiri\|docker\|podman` | auto-detect, in the order kiri, docker, podman | Select the runtime profile; the command is looked up on `PATH` or beside the console binary. An explicit `--runtime` **never falls back**. Kiri on Linux also needs a socket (below). |
| `--image IMG` | `limes:dev` | Session/runtime image the launcher runs. |
| `--console-image IMG` | `limes-console:dev` | Console container image `start` runs. |
| `--socket PATH` | resolved (below) | Docker-compatible Engine API socket. Wins over `LIMES_CONSOLE_SOCKET` and the runtime default. |
| `--ui-dist DIR` | optional; image `/ui` when none is found | Host UI directory recorded in `config.json`; explicit values are validated and never silently fall back. |
| `--listen ADDR` | `127.0.0.1:18991` | Host listener address for the published console port; parsed as `IP:port`. Only the port is published, on `127.0.0.1`. |
| `--key-file FILE` | — | Read the provider key from `FILE` when a key is needed or `--force` is set; the key is never printed. |
| `--config-dir DIR` | `LIMES_CONSOLE_CONFIG_DIR` or the platform default | Directory that receives `config.json` and `provider.key`. |
| `--no-pull` | off | Do not pull a missing image; fail and suggest `just image` / `just console-image`. |
| `--force` | off | Replace an existing `provider.key` when `--key-file` or `LIMES_API_KEY` supplies one (see key selection). |
| `--help`, `-h` | — | Show setup help. |

Setup environment:

| variable | meaning |
|---|---|
| `LIMES_API_KEY` | Provider-key fallback when no `provider.key` exists yet (or with `--force`). |
| `LIMES_HOME` | Console state home, default `~/.limes` (`%USERPROFILE%\.limes` on Windows). Must not contain the config dir or the key. |
| `LIMES_UI_DIST` | Host UI directory fallback when `--ui-dist` is absent (optional). |
| `LIMES_CONSOLE_CONFIG_DIR` | Config-directory override when `--config-dir` is absent. |
| `LIMES_CONSOLE_SOCKET` | Runtime socket fallback when `--socket` is absent. |

### Socket resolution

`setup` resolves the container runtime's Docker-compatible socket in this order:

1. `--socket PATH`;
2. `LIMES_CONSOLE_SOCKET`;
3. the runtime default: Docker `/var/run/docker.sock`; Podman
   `$XDG_RUNTIME_DIR/podman/podman.sock` when `XDG_RUNTIME_DIR` is set, else
   `/run/podman/podman.sock` (root also `/run/podman/podman.sock`);
4. Kiri has no fixed default: auto-detection **skips Kiri** when no socket is given, and an
   explicit `--runtime kiri` errors telling you to pass `--socket`/`LIMES_CONSOLE_SOCKET` (or
   use Docker/Podman). On Windows/Kiri, `tools/limes-launcher` discovers the WSL socket itself.

### `start`

```sh
limes-console start [--config-dir DIR] [--no-open] [--detach]
```

| flag | default | meaning |
|---|---|---|
| `--config-dir DIR` | `LIMES_CONSOLE_CONFIG_DIR` or the platform default | Config directory written by `setup`. |
| `--no-open` | off | Do not open the browser (also `LIMES_NO_BROWSER=1`, or `true`/`yes`/`on`). |
| `--detach` | off | Return after printing the URL and token; the container keeps running until `down`. |
| `--help`, `-h` | — | Show start help. |

`start` takes no runtime/image/socket flags: those come from `config.json`. It does not read a
console token from the environment; it generates its own. It forwards the safe operator
settings and mounts the MCP registry/secrets from the environment, and the launcher API
base/style and session user/SELinux settings below also come from the environment. The
**audit file is fixed**: `start` sets `LIMES_AUDIT_FILE=/state/audit/usage.jsonl` inside the
console container so the ledger stays on the mounted state root, and a host
`LIMES_AUDIT_FILE` is ignored by `start` (a hand-run `serve`, the legacy host-CLI launcher and
K8s still honour their own `LIMES_AUDIT_FILE`).

**Host bridge (P2).** Before creating the console container, `start` mints a fresh bridge
token, launches `limes-console bridge` as a detached child (state file
`<home>/host-bridge.json`, `0600`), waits up to 5 s for that state file and `/health`, and
passes `LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` into the console container only when
the bridge came up. The token is never printed, persisted or put in argv; `GET /api/host`
exposes it to the authenticated browser. A bridge that fails to start is a warning and
`start` continues without it (`host_bridge: null`); foreground `start` stops the bridge it
started on exit/SIGINT/SIGTERM, `start --detach` leaves it for `down`, and a previous bridge
recorded in the state file is stopped before a new one starts. `LIMES_HOST_BRIDGE_PICKER` and
`LIMES_HOST_BRIDGE_MAX_*` are read by the bridge child when set (below); the bridge's own
`--listen`/`--allow-origin`/`--state-file` are supplied by `start`, and the console origins
are the published loopback URL(s). The bridge is **local-only**: K8s and remote consoles never
start one and keep `host_bridge: null`.

| variable | effect on `start` |
|---|---|
| `LIMES_HOME` | State home mounted at `/state`; the config dir and key must stay outside it. |
| `LIMES_NO_BROWSER` | `1`/`true`/`yes`/`on` skips opening the browser. |
| `LIMES_CONSOLE_SOCKET` | Runtime socket when `config.json` has none (an older v1 file); Kiri needs it. |
| `LIMES_LAUNCHER_USER` | Agent user inside sessions (default: `1000:1000` as root, else the host uid:gid). |
| `LIMES_LAUNCHER_SELINUX` | `auto\|on\|off`; resolved on the host and passed as `on`/`off` to the console. |
| `LIMES_LAUNCHER_API_BASE` / `LIMES_LAUNCHER_API_STYLE` | Optional provider base and wire style passed to launched sessions. |
| `LIMES_CONSOLE_TOKEN_USER` | Operator label, forwarded to the console container (default `operator`). |
| `LIMES_MAX_SESSIONS_PER_OWNER` | Per-operator session quota, forwarded to the console container. |
| `LIMES_MAX_SPEND_USD_PER_OWNER` | Per-operator spend quota, forwarded to the console container. |
| `LIMES_RETENTION_DAYS` | Retention window, forwarded to the console container. |
| `LIMES_MCP_CONFIG_FILE` | Absolute host path of the MCP registry file, mounted read-only at `/mcp/registry.json`. |
| `LIMES_MCP_SECRETS_DIR` | Host path of the MCP secrets directory, mounted read-only at `/mcp/secrets`. |
| `LIMES_MAX_UPLOAD_BYTES`, `LIMES_MAX_SESSION_SOURCE_BYTES`, `LIMES_MAX_SOURCES`, `LIMES_MAX_ARTIFACT_BYTES`, `LIMES_MAX_ARTIFACTS`, `LIMES_UPLOAD_TTL_SECONDS`, `LIMES_MAX_PREVIEW_BYTES`, `LIMES_MAX_TREE_ENTRIES`, `LIMES_MAX_TREE_DEPTH` | File-I/O limits, forwarded to the console container when set (see [Files and outputs](#files-and-outputs)). |
| `LIMES_HOST_BRIDGE_PICKER` | Optional host-owned picker command for the local host bridge (also `--picker` on `bridge`); when unset Linux auto-detects `zenity`/`kdialog`. Read by the bridge child, not passed to the console container. |
| `LIMES_HOST_BRIDGE_MAX_FILES`, `LIMES_HOST_BRIDGE_MAX_BYTES`, `LIMES_HOST_BRIDGE_MAX_FILE_BYTES` | Optional bridge snapshot limits (defaults 200 / 128 MiB / 32 MiB); read by the bridge child. |

`LIMES_AUDIT_FILE` is **not** forwarded by `start`: the container always gets
`/state/audit/usage.jsonl` so the ledger stays on the state root. To use a different ledger
path, run `serve` directly (or use the legacy host-CLI launcher) with `LIMES_AUDIT_FILE` set
and follow the audit-directory rules.

### `down`

```sh
limes-console down [--config-dir DIR]
```

Reads `config.json`, stops and removes the `limes-console` container **only when all three
ownership labels match** (`app.kubernetes.io/name=limes`, `limes/console-role=console`,
`limes/console-managed-by=limes-console`); a same-named foreign container is refused and not
touched, and an absent container is a success. It also stops the local host bridge recorded
in `<home>/host-bridge.json` (best-effort; it runs even when the console container is already
absent, and never fails because the bridge is already gone) and removes that state file.
Session containers and state files are left alone. There is no `status` subcommand on Linux;
the Windows/Kiri launcher has one.

### `bridge`

```sh
limes-console bridge [--listen ADDR] [--allow-origin URL[,URL...]] [--picker CMD]
                     [--state-file FILE]
```

The local-only loopback host bridge (P2, [ADR 0034](adr/0034-local-host-bridge.md)). `start`
launches it for you; run it directly only for diagnosis or tests. It binds
`127.0.0.1:<port>` (default `127.0.0.1:0`, an ephemeral port), requires
`LIMES_HOST_BRIDGE_TOKEN` in the environment (64 lower-case hex; exit 2 if missing/invalid;
never printed or passed in argv), and optionally writes a `0600` atomic state file
`{pid,url,origins,started_at}` (`--state-file`, removed on clean SIGTERM). `--allow-origin`
lists the console origins allowed by CORS (defaults to the loopback bridge origin);
`--picker CMD` overrides `LIMES_HOST_BRIDGE_PICKER`; `--listen` accepts `127.0.0.1` only
(not `[::1]`). It prints `limes-host-bridge listening on http://127.0.0.1:<port>` (no token) and serves
the protocol in [ADR 0034 §2](adr/0034-local-host-bridge.md#2-browser--bridge-protocol-v1)
(`/health`, `/grants`, `/grants/{id}`, `/grants/{id}/files`, `/grants/{id}/plan`). It never
reads `console.db`, the console token or the provider key.

### `serve`, `version`, `help`

```sh
limes-console            # same as serve
limes-console serve      # env-driven; takes no arguments; the console image entrypoint
limes-console version    # "limes-console 0.1.0"; also --version
limes-console --help     # general help; also -h and "help"
limes-console help setup # per-command help: serve, setup, start, down or bridge
```

`serve` is the in-container deployment mode: the console image and Kubernetes start it with
environment variables and no arguments. `serve --help` is accepted; any other argument is a
usage error. `help` takes at most one command name; an unknown topic is a usage error. The
console binary's version is `cli_version` in `console/src/cli.mbt`; it is not the Limes release
version.

## What `setup` does

1. **Resolve the layout.** The home is `LIMES_HOME` when set, else `~/.limes`
   (`%USERPROFILE%\.limes` on Windows). The config dir is `--config-dir`, else
   `LIMES_CONSOLE_CONFIG_DIR`, else `$HOME/.config/limes` (Windows `%APPDATA%\limes`, falling
   back to `%USERPROFILE%\.config\limes`). Paths are resolved against the nearest existing
   ancestor with `realpath` plus lexical normalization, so a not-yet-created config dir or key
   file is checked at its real location. The config dir must not be the home or inside it,
   `provider.key` must not be inside the home, and the home must not be inside the config dir;
   the error says which rule failed.
2. **Probe the runtime and resolve the socket.** Auto-detection tries `kiri`, then `docker`,
   then `podman`; one probe is bounded by a 10-second timeout and runs `<cmd> version`,
   `<cmd> info` (Kiri falls back to `kiri engine status`) and `<cmd> image inspect`. An
   explicit `--runtime` is probed as given and never falls back; a missing executable, a failed
   `version`, or an engine that is not ready is an error naming the runtime and command. The
   socket resolution is under [Socket resolution](#socket-resolution). The probe never reads
   or logs the provider key.
3. **Check or pull both images.** The probe checks the session image (`--image`, default
   `limes:dev`) and the console image (`--console-image`, default `limes-console:dev`). A
   missing image is pulled with the selected runtime under a separate **5-minute** bound,
   unless `--no-pull` was given; a still-missing image fails naming the image and pointing at
   `just image` (session) or `just console-image` (console). With `--no-pull` a missing image
   fails without pulling.
4. **Record the UI (optional).** Explicit `--ui-dist`, else `LIMES_UI_DIST` (both must be a
   directory containing `index.html` and never fall back), else, in order: `build/ui` relative
   to the current directory, `<exe-dir>/ui`, `<exe-dir>/../share/limes/ui`, `<exe-dir>/../ui`.
   If none is found, setup records `/ui` (the console image's UI) instead of failing; the
   console container always serves its built-in `/ui`.
5. **Select the provider key.** See [Provider key selection](#provider-key-selection).
6. **Write the config files.** The config directory is created mode `0700` if it does not
   exist (an existing directory is accepted as-is; its mode is not tightened). `provider.key`
   and `config.json` are written atomically mode `0600`; an existing key that is kept is
   chmodded to `0600` on POSIX. The key is written to `provider.key` (trimmed of surrounding
   whitespace, trailing newline) and never appears in `config.json`, the summary or any error.
   The summary names the runtime/version, the session image and the console image (and whether
   each was pulled), the socket, command, UI path, home, config dir and provider-key path and
   source, and ends with `next: run limes-console start`:

   ```text
   limes-console setup: wrote /home/you/.config/limes/config.json

     runtime:    docker 27.3.1
     image:      limes:dev
     console:    limes-console:dev
     socket:     /var/run/docker.sock
     command:    /usr/bin/docker
     ui_dist:    /ui
     home:       /home/you/.limes
     config dir: /home/you/.config/limes
     key:        /home/you/.config/limes/provider.key (written from LIMES_API_KEY)

   next: run `limes-console start`
   ```

## What `start` does

1. **Read the config and preflight.** Missing `config.json` is a clear "run setup first" error.
   The config dir and `provider.key` must be outside the home (and the layout checks reject a
   home inside the config dir as well). `provider.key` must exist and be non-empty. The
   configured runtime, both images and the runtime socket are checked with no fallback and
   **no pull**: a missing image fails with a pointer to `just image` / `just console-image`, a
   missing socket names the runtime and `setup --socket`; a missing UI directory does not fail
   the start (the image serves `/ui`). Only the configured runtime's command is used.
2. **Generate the tokens.** A fresh 32-byte console token is rendered as 64 lower-case hex
   characters, plus a fresh `LIMES_MCP_INTERNAL_TOKEN` for the console ↔ gateway service
   channel, and (P2) a fresh 64-hex **host-bridge token**. The console token is printed once
   and never saved to disk; it is not put in the URL, in the console audit trail
   (`console.db`) or in the UI. It is passed to the console container in its
   environment. The bridge token is never printed or persisted either; it is passed only to
   the bridge child and, when the bridge started, to the console container. If you pipe stdout
   somewhere, that stream holds the console token — treat it like a credential.
3. **Ensure the network.** `limes-console-net` is inspected and created if absent (an existing
   network is reused). The console container joins it as `limes-console`; every session pair
   joins the same network.
4. **Start the local host bridge (P2).** Before the container exists, `start` stops any bridge
   recorded in `<home>/host-bridge.json`, starts `limes-console bridge` as a detached child
   with the fresh token and the console origins, and waits up to 5 s for the state file and
   `/health`. A failure prints a warning and continues **without** bridge env
   (`host_bridge: null`); a failed container start stops the bridge it just started.
5. **Run the console container.** An existing `limes-console` carrying all three labels is
   replaced first; a same-named container with other labels is foreign and refused untouched.
   The container is started through the runtime CLI as
   `run -d --name limes-console --label … --network limes-console-net --network-alias
   limes-console -p 127.0.0.1:<port>:18991 --user …` with the mounts and environment below.
   The image is `config.console_image`.
6. **Mounts, user and environment.** See [What the console container gets](#what-the-console-container-gets).
7. **Wait and print.** It polls `http://127.0.0.1:<port>/api/health` for up to 30 s while
   checking the container is still running. On failure it prints the container's log tail
   (token redacted), stops any bridge it started, removes the container it started and exits
   non-zero. On success it prints `URL: http://127.0.0.1:<port>/` and `Token: <token>` once.
8. **Block or detach.** By default it then opens the browser (unless `--no-open` or
   `LIMES_NO_BROWSER` disables it; the opener gets the base URL only and a filtered
   environment: no console token, provider key, service token or bridge token) and blocks
   until the console container exits or the process gets SIGINT/SIGTERM. On a signal it stops
   and removes the container it started **and stops the bridge it started**; a container that
   exits on its own is reported as an error (the bridge is stopped too). With `--detach` it
   returns after printing (it does **not** open the browser); the container and bridge keep
   running, and `limes-console down` stops both.

## What the console container gets

The console container runs the image's own entrypoint (`limes-console`, which runs `serve`
with no arguments) with this environment (names and values are the contract, not examples):

| variable | value |
|---|---|
| `LIMES_CONSOLE_TOKEN` | fresh 64-hex token for this `start` |
| `LIMES_CONSOLE_LISTEN` | `0.0.0.0:18991` (the published port is reached through the network) |
| `LIMES_HOME` | `/state` |
| `LIMES_UI_DIST` | `/ui` |
| `LIMES_LAUNCHER` | `socket` |
| `LIMES_LAUNCHER_PROFILE` | `kiri`, `docker` or `podman` (from `config.json`) |
| `LIMES_LAUNCHER_SOCKET` | `/run/runtime.sock` |
| `LIMES_LAUNCHER_HOST_HOME` | the host's realpath of the state home (daemon-visible) |
| `LIMES_LAUNCHER_NETWORK` | `limes-console-net` |
| `LIMES_LAUNCHER_MCP_INTERNAL_URL` | `http://limes-console:18991` |
| `LIMES_MCP_INTERNAL_TOKEN` | fresh service token for the console ↔ gateway lease/MCP channel |
| `LIMES_PROVIDER_KEY_FILE` | `/config/provider.key` |
| `LIMES_LAUNCHER_IMAGE` | the session image (`config.image`, default `limes:dev`) |
| `LIMES_LAUNCHER_USER` | agent user inside sessions (default `1000:1000` as root, else host uid:gid) |
| `LIMES_LAUNCHER_SELINUX` | `on` or `off`, resolved on the host from `LIMES_LAUNCHER_SELINUX` |
| `LIMES_AUDIT_FILE` | `/state/audit/usage.jsonl` |
| `LIMES_LAUNCHER_API_BASE`, `LIMES_LAUNCHER_API_STYLE` | passed when set on the host |
| `LIMES_MCP_CONFIG_FILE` | `/mcp/registry.json` when the host `LIMES_MCP_CONFIG_FILE` is set |
| `LIMES_MCP_SECRETS_DIR` | `/mcp/secrets` when the host `LIMES_MCP_SECRETS_DIR` is set |
| `LIMES_HOST_BRIDGE_URL`, `LIMES_HOST_BRIDGE_TOKEN` | P2: the local host bridge's loopback URL and per-`start` 64-hex token, set **only when the bridge started** (never logged/persisted; `GET /api/host` returns them as `host_bridge`; absent → `host_bridge: null`) |
| `LIMES_MAX_UPLOAD_BYTES`, `LIMES_MAX_SESSION_SOURCE_BYTES`, `LIMES_MAX_SOURCES`, `LIMES_MAX_ARTIFACT_BYTES`, `LIMES_MAX_ARTIFACTS`, `LIMES_UPLOAD_TTL_SECONDS`, `LIMES_MAX_PREVIEW_BYTES`, `LIMES_MAX_TREE_ENTRIES`, `LIMES_MAX_TREE_DEPTH` | forwarded when set on the host (file-I/O limits; see [Files and outputs](#files-and-outputs)) |

Mounts:

| host source | in the container | mode |
|---|---|---|
| state home (`$LIMES_HOME`) | `/state` | rw |
| config dir (`config.json`, `provider.key`) | `/config` | ro |
| runtime socket | `/run/runtime.sock` | ro |
| `LIMES_MCP_CONFIG_FILE` (absolute host path) | `/mcp/registry.json` | ro |
| `LIMES_MCP_SECRETS_DIR` | `/mcp/secrets` | ro |

**User and ownership.** When `start` runs as root the console container runs as `0:0`; the
existing root ownership rules then hand `sessions/<id>` and `ephemeral/<id>` to
`LIMES_LAUNCHER_USER` and the audit directory (plus an existing regular ledger) to the shipped
image user `1000:1000`. A failed chown fails the start before any container runs. When `start`
runs as a normal user the console container runs as the host `uid:gid` and does no chown; on
Docker/Kiri it also gets the runtime socket's numeric group (`--group-add`) so it can open the
socket, while Podman uses `--userns=keep-id` instead of `--group-add`. SELinux `:z` follows the
resolved `on`/`off` rule. `LIMES_LAUNCHER_USER=0:0` runs session agents as root.

The config dir and key stay outside the state home, so a session bind can never reach them.
The console container mounts `/config` read-only; session containers never receive that mount.

## `config.json` and `provider.key`

`config.json` (`0600`, version 1, pretty-printed with a trailing newline) is intentionally
small and contains no secret:

```json
{
  "version": 1,
  "runtime": "docker",
  "command": "/usr/bin/docker",
  "image": "limes:dev",
  "console_image": "limes-console:dev",
  "ui_dist": "/ui",
  "listen": "127.0.0.1:18991",
  "socket": "/var/run/docker.sock"
}
```

| field | meaning |
|---|---|
| `version` | Config schema version; currently `1`. |
| `runtime` | `kiri`, `docker` or `podman` — the runtime profile. |
| `command` | Resolved runtime command path used for probes and launches. |
| `image` | Session container image (`--image`). |
| `console_image` | Console container image (`--console-image`, default `limes-console:dev`). |
| `ui_dist` | Absolute UI path recorded by setup; `/ui` when no host UI was found. |
| `listen` | Host listen address; default `127.0.0.1:18991` (its port is published). |
| `socket` | Resolved Docker-compatible runtime socket; absent in an older v1 file (derived at `start` from the runtime or `LIMES_CONSOLE_SOCKET`). |

There is no token, provider key, key-file path, operator label, quota or retention field in
`config.json`: those stay environment-driven (the operator label, quotas and retention are
forwarded by `start`), the audit path `start` passes is fixed under `/state`, and the tokens
are generated per start. `console_image` and `socket` were added without bumping
`version`; an older v1 file still loads (`console_image` defaults to `limes-console:dev`, the
socket is derived at `start`). Fields are validated on load: `version` must be the number 1,
`runtime` one of kiri/docker/podman, `ui_dist` an absolute path, `listen` a socket address,
and no required string field may be empty. The config dir is created `0700` when it does not
exist (an existing directory is accepted as-is); `config.json` and `provider.key` are `0600`.
`provider.key` holds the key with a trailing newline. These modes are enforced on POSIX; the
Windows branch is implemented but has not been exercised on Windows, so protect the config
directory with Windows ACLs there.

### Provider key selection

The console's `config.json` names no key and no key path. `setup` writes `provider.key`
beside `config.json`; the console's provider control plane treats that file as the
single-provider credential source (mounted read-only at `/config/provider.key`), and the
launcher either leases it to the gateway or, on the legacy launch path, passes it to the
gateway only.

- **An existing, non-empty `provider.key` is kept** unless `--force` is given; setup prints a
  note saying so and does not read `--key-file` in that case.
- **With no existing key**, the source is `--key-file FILE`, else a non-empty `LIMES_API_KEY`,
  else a clear error telling you to set `LIMES_API_KEY` or pass `--key-file FILE`.
- **With `--force`**, the source is `--key-file FILE`, else a non-empty `LIMES_API_KEY`; if
  neither is provided, the existing key is kept rather than deleted.
- `--key-file` must exist, not be a directory, be readable and be non-empty. Key contents
  are trimmed and never printed, echoed into argv, written to an error, or stored in
  `config.json`.

### Home and config directory are separate on purpose

| what | default | contains |
|---|---|---|
| home | `$LIMES_HOME`, else `~/.limes` (`%USERPROFILE%\.limes` on Windows) | `console.db` (+ `-wal`/`-shm`; SQLite WAL, schema v4: launches, idempotency, console audit, file-facts metadata, projects, tool rows/control events), `sessions/` (the session record), `files/` (host-owned snapshot blobs; legacy `.imported` markers), `tools/` (candidate/active tool artifacts), `ephemeral/`, `human/`, `workspaces/` (including `sources/`), `uploads/` staging, `audit/usage.jsonl`, `mcp/catalog.json` + `mcp/catalogs/<session>.json`; `launches.jsonl` / `console-audit.jsonl` are legacy import inputs only |
| config dir | `--config-dir`, `LIMES_CONSOLE_CONFIG_DIR`, else `$HOME/.config/limes` (Windows `%APPDATA%\limes`) | `config.json`, `provider.key` |

The host, `limes-session`, the launcher and the console share the home rule. A deployment
that relied on the old relative `./.limes` default moves the directory or sets
`LIMES_HOME`. The console token is either generated by the host entry or supplied as
`LIMES_CONSOLE_TOKEN`; it is never stored in the config directory.

The separation is a security property: the state home is mounted read-write at `/state` in the
console container and into session state binds, while the console's launcher reads
`provider.key` from the config dir (mounted read-only at `/config` in the console container
only). If the config dir or key lived under the home, that mount would put the key within the
agent's reach. `setup` and `start` therefore refuse a same-directory, nested or key-inside-home
layout, and supporting a shell whose `HOME` and `LIMES_HOME` overlap requires moving one of
them.

## Sessions: the socket launcher

A session the console starts on a single host is the same sibling pair `deploy/container/run.sh`
creates, made through the Engine API instead of the CLI:

- the **agent container** first (`limes` as PID 1, no provider key, the read-only workspace
  seed, its state directory and the read-only human channel);
- the **gateway container** with `NetworkMode: container:<agent>` (shares only the agent's
  network namespace; holds the provider lease or legacy key; gets the usage-ledger directory at
  `/audit` only);
- both on `limes-console-net` with the session labels, and both removed by
  `DELETE /api/sessions/{id}` after the launcher verifies the labels and the container IDs it
  captured.

`LIMES_LAUNCHER_HOST_HOME` is the daemon-visible state root. The launcher derives the state,
workspace, human and audit bind sources from it and accepts only workspaces under the state
root (`<home>/workspaces/<session>`); a request naming a workspace outside it is refused. The
workspace is the read-only seed; the session's writable copy is
`<home>/ephemeral/<session>/work`, and the human side is `<home>/human/<session>/inbox.jsonl`,
mounted read-only at `/human`.

The gateway reaches the console at `http://limes-console:18991` and the operator-run toolhost at
`http://limes-toolhost:19876/mcp`; the console's internal lease/MCP API is not published on
the host. Provider leasing is enabled when both `LIMES_LAUNCHER_MCP_INTERNAL_URL` and
`LIMES_MCP_INTERNAL_TOKEN` are set, which the host bootstrap always does. The legacy
`LIMES_PROVIDER_KEY_FILE` path is still passed to the gateway only.

### Soft stop

`POST /api/sessions/{id}/stop` for a running socket session resolves the recorded agent
container and sends `POST /containers/<agent>/kill?signal=SIGUSR1` through the Engine API.
`limes` is PID 1 in the agent container (the image entrypoint `exec`s it and socket launches
pass no `LIMES_DONE_FILE`), so the existing human-stop listener fires: the in-flight command's
process group is killed and the run returns exit 130 as a normal tool result. The capability
`stop_command` is true for a running socket session. On error the API returns 409 with a clear
message; the destructive `DELETE /api/sessions/{id}` remains the stop that removes the
containers. Kubernetes stays 501 (a Pod is its own PID namespace), and the legacy host-CLI
`local` launcher keeps `host.pid` + `SIGUSR1`.

### Usage ledger and directory ownership

The socket launcher uses the same local rules the host-native console did:

- **Usage ledger.** On the containerized local path `start` sets
  `LIMES_AUDIT_FILE=/state/audit/usage.jsonl` in the console container (a host
  `LIMES_AUDIT_FILE` is ignored), so the console resolves `<home>/audit/usage.jsonl`, creates
  its host directory and the socket launcher mounts that directory read-write at `/audit` in
  the **gateway container only**, with `LIMES_AUDIT_FILE=/audit/usage.jsonl` on the gateway.
  When the console is run by hand with `serve` or the legacy host-CLI launcher, the launcher
  still resolves `LIMES_AUDIT_FILE` (or `<home>/audit/usage.jsonl`), keeps its basename under
  `/audit`, and applies the same directory rules: inside `LIMES_HOME` only `<home>/audit` and
  its subdirectories are allowed; the home, its ancestors and every other in-home location are
  refused, and a directory outside the home is allowed. K8s keeps its own `/audit` volume.
- **Ownership.** A root bootstrap runs the console container as `0:0` and the existing root
  rules chown `sessions/<id>` and `ephemeral/<id>` to `LIMES_LAUNCHER_USER` and the audit
  directory (plus an existing regular ledger) to `1000:1000`; a non-root bootstrap runs as the
  host uid:gid and does no chown. A failed chown fails the start before any container runs.

## Files and outputs

A person can choose a session's input (uploaded files, a local folder snapshot, a Git
repository, or a **Project**), add **human files** to a running one, take deliverables out,
save chosen files to a local folder, export a patch and push a branch — P0, P0.1, **P1a**,
**P1b** and **P2** of
[ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md); the local folder bridge
shipped in v0.20.0 ([ADR 0034](adr/0034-local-host-bridge.md)). The model is
**Sources → Workspace → Artifacts**, with human files on the human channel beside them:

- **Sources** — either uploaded files materialized under
  `<home>/workspaces/<session>/sources/<relpath>`, **one Git repository** cloned at the seed root
  `<home>/workspaces/<session>/` (`.git` included), or a **Project** (a repo plus operator
  instructions); the seed is read-only to the agent and the metadata lives in host-owned
  `<home>/console.db` (`file_sessions`, `sources`, `projects` tables; schema v4; legacy
  `files/<session>/sources.json` is imported once).
- **Human files** — files a person attaches to a **running** session on the human channel
  (`<home>/human/<session>/files/<relpath>`), read-only at `/human/files/<relpath>` in the
  agent; not sources, no seed copy, no restart, no auto message. Metadata is in `console.db`
  (`human_files`, schema v2). See [Human files](#human-files-in-a-running-session-humanfiles).
- **Workspace** — the session's ephemeral copy, `<home>/ephemeral/<session>/work`, which the
  agent edits; `workspace.diff` is written next to it.
- **Artifacts** — deliverables kept: files under `outputs/` snapshotted once the session is no
  longer running, any workspace file explicitly pinned (the UI's **Keep as output** button),
  and files the model declares in the optional `outputs/artifacts.json` manifest (`from:
  "declared"`); metadata is in `console.db` (`artifacts` table), snapshot bytes under
  host-owned `<home>/files/<session>/artifacts/` (legacy `artifacts.json` is imported once).

### Attach files to a new session

In the New-session form, **Attach files** selects one or more files (multi-select; drag-and-drop
over the form works when the browser supports it). On a local host with the **host bridge**
running, **Open a folder…** is the folder alternative (see
[The local host bridge (P2)](#the-local-host-bridge-p2-open-a-folder--save-to-folder) above):
it stages the chosen folder's files under their relative names through the same upload API.
Each file is staged before submit:
`POST /api/uploads` with `{name, size, sha256?}`, then `PUT /api/uploads/{id}/content` with the
raw bytes. Upload starts when Create is pressed; the form shows progress ("Uploading… n/N"),
reuses already-uploaded staged ids on a retry, and lets you remove a file before submit.
**Run commands** is off by default and attaching files **never** ticks or locks it: it stays
unchecked and enabled until the person ticks it (the control is disabled only while a
create/upload is in flight). With files attached and the box unticked, Create is disabled and
Ctrl/⌘+Enter posts nothing; the hint reads "Files are read through shell commands; tick Run
commands to continue, or remove the files. The agent works in a throwaway copy." and the
blocked submit shows the same sentence. Ticking it grants shell for the files; removing one of
several keeps the person's tick, and removing the last file resets it to off (P0.1 explicit
consent). A repository or project uses the same gate: unticked, Create is disabled and
Ctrl/⌘+Enter shows the hint — for a repository, "A repository is read through shell commands;
tick Run commands to continue, or clear the repository. The agent works in a throwaway copy.";
for a project, "A project clones its repository and reads it through shell commands; tick Run
commands to continue, or clear the project. The agent works in a throwaway copy." Ticked, the
hint confirms Run commands is on and that the agent works in a throwaway copy; clearing the
last source resets the tick to off.

The create body is `{"task": …, "model": …?, "allow_shell": true, "sources":
[{"kind":"upload","upload_id":"…"}]}` (`sources` only when files are attached). API clients
must pass `allow_shell: true` when attaching sources; a tool-first session with sources is
refused with 400 (see [Shell requirement](#shell-requirement)).

### Repository sources (Git, P1b)

The New-session form also accepts a **Repository** (`Repository URL` + optional `Ref`) or a
**Project** select. Its hints say one source per session ("attached files, a repository, or a
project"), that the console clones the repository before launch (`https://`, `http://` or
`file://`; no SSH; credentials come from the console's git token, never typed there), and, for
a selected project, that its repository is cloned into the session and its instructions are
written to `/human/project.md` (the empty list says "No projects yet — create one under
Projects."). The select starts at `No project (plain session)`. One source mode per session:
uploaded files, one repository, or one project — typing a repository clears staged files and
the selected project, selecting a project clears the repository fields and staged files, and
attaching files clears the repository/project; the API refuses a mix (`sources` cannot mix a
Git repository with uploads; `project_id` is mutually exclusive with `sources`) with 400. A
repository or project session is still a **shell session**: it requires `allow_shell: true`
and the explicit **Run commands** tick (exactly like files; choosing a repo/project never ticks
it), the file capability (`files: true`) and, on K8s, the shared session-storage claim. A
tool-first session with a repository/project is refused with the same 400 naming the grant.

- **Seed layout.** The repository is cloned into `<home>/workspaces/<session>/` (the seed root,
  not `sources/`), with `.git` copied into the ephemeral work copy and **excluded from
  `workspace.diff`**: the diff is the reviewable change set, not git metadata. There is no live
  shared checkout; every session gets its own seed. The seed is read-only to the agent at
  `/work`; only the host/launcher writes it.
- **Clone bounds.** `git clone` runs in the console launcher with a 120 s timeout. `HEAD` is
  resolved to a 40-lowercase-hex commit and recorded in `sources.commit`; the whole seed
  (including `.git`) must fit `LIMES_MAX_SESSION_SOURCE_BYTES` (128 MiB default), else the seed
  is removed and the create fails with **413** (`too large: …`). A ref that is a 7–40 hex commit
  does a full clone + detached checkout; any other ref is a shallow `--depth 1` clone
  (`--branch <ref>` when given). Invalid URL/ref and clone/auth/remote failures are **400**;
  a non-empty seed or existing file-facts mode is **409**; missing `git`, a configured
  token-file error, or a DB/human-channel failure is **500**. Any failure leaves no containers
  running; a launch failure rolls the repo seed and DB rows back best-effort and keeps the
  session's file-facts state clean.
- **URLs and refs.** URL: trimmed `https://`, `http://` (local/dev) or `file://` (local/offline
  and tests only); no `ssh://`, `git@host:path`, other schemes, credentials in the URL
  (`user@host`), control/whitespace or a leading `-`. `http(s)` needs a non-empty host; `file://`
  needs an absolute path. An optional ref is ≤200 bytes: branch/tag (shallow; `refs/heads/...`
  allowed) or 7–40 hex commit (full clone); no traversal (`..`, `//`), leading `-`, whitespace/
  control, or `.lock` suffix. All invalid inputs are 400 with a message that never echoes
  credentials. **SSH remotes are not supported** (no keys in the image); use an HTTPS URL with
  a token or a `file://` path for local tests.
- **Token and username (console-side only).** The token is read by the console launcher and
  never appears in argv, logs, `console.db`, source rows, launch records, the gateway or the
  agent environment; errors/stderr are redacted (`<redacted>`). Resolution order:
  1. `LIMES_GIT_TOKEN` (non-empty, trimmed);
  2. `LIMES_GIT_TOKEN_FILE` (explicit path; missing/unreadable/empty → clear error);
  3. when `LIMES_PROVIDER_KEY_FILE` is set, the sibling **`git.token`** in its directory — on
     the local bootstrap that is the config dir's `/config/git.token` beside
     `/config/provider.key`; absent → anonymous; unreadable → error;
  4. otherwise anonymous (public clone).
  `LIMES_GIT_USERNAME` defaults to `x-access-token` (GitHub-style; set `oauth2` for GitLab or
  whatever your host expects). Put `git.token` in the config dir (`$LIMES_CONFIG_DIR`/
  `~/.config/limes`, `0600`, same directory as `provider.key`). The containerized local
  bootstrap mounts that directory read-only at `/config` and sets
  `LIMES_PROVIDER_KEY_FILE=/config/provider.key`, so `start` picks up `/config/git.token`
  automatically; `start` does **not** forward `LIMES_GIT_TOKEN`, `LIMES_GIT_TOKEN_FILE` or
  `LIMES_GIT_USERNAME` from the host environment, so on that path use the config-dir file
  (default username `x-access-token`). The env/file forms and a custom `LIMES_GIT_USERNAME`
  (e.g. `oauth2` for GitLab) are for `serve`, Kubernetes or a hand-run console container. The
  file must be readable by the console process. The token is used only for the `git` child, with `GIT_TERMINAL_PROMPT=0`,
  `GIT_CONFIG_NOSYSTEM=1`, `GIT_CONFIG_GLOBAL=/dev/null` and a credential helper reading it from
  the child env; `LIMES_GIT_TOKEN`/`LIMES_GIT_TOKEN_FILE` are filtered out of every session
  child environment. **Never put credentials in the repository URL.**
- **Sources view/API.** `GET /api/sessions/{id}/sources` returns the Git entry
  `{id, kind:"git", title, path:"", bytes:0, sha256:"", original_name:url, url, ref?, commit,
  created_at}`; the Sources tab renders title, URL, ref (if any) and resolved commit with no
  download button. `GET …/sources/{sid}/content` for a Git source is 400 (`source "<sid>" is a
  git repository, not a downloadable file`); the repository is read in the workspace, not
  downloaded as a source file.

### Projects

A **Project** is a saved `{name, repo_url, ref?, instructions}` template: the repo to clone plus
operator-authored instructions for the task. Projects are persistent console records
(`console.db` `projects` table, schema v4), managed via `/api/projects` (`GET/POST
/api/projects`, `GET/PUT/DELETE /api/projects/{id}`; bearer auth; exact routes; `Allow`
`GET,POST` on the collection and `GET,PUT,DELETE` on an item). The **Projects** view lists,
creates, deletes and uses projects; the UI has **no edit form** — full-replace `PUT` and item
`GET` are API-only.

- **Fields and limits.** `name` is trimmed, 1–100 bytes, no control; `repo_url` follows the Git
  URL rules; `ref` is optional and follows the ref rules; `instructions` is optional (default
  empty) and ≤16,384 bytes; `id` is `prj_<24 hex>`; `created_at`/`updated_at` are Unix seconds.
  `PUT /api/projects/{id}` is a full replace of those fields; `DELETE` returns 204. The audit
  actions are `project_create`, `project_update` and `project_delete`.
- **Using a project for a new session.** Pick it in the New form (or `POST /api/sessions`
  with `{"project_id": "prj_…"}` and no `sources`). The session clones the project's
  `repo_url`/`ref` into its own seed; `project_id` is recorded in the launch record and in the
  session API JSON (list/detail), and the detail header shows a project tag button; the sidebar
  does not show it (it is not a DB foreign key). An unknown id is 400
  (`project "<id>" does not exist`). There is **no live shared checkout**: every session gets
  its own seed and its own ephemeral copy.
- **Instructions at `/human/project.md`.** When the project's instructions are non-empty they
  are written verbatim to `<home>/human/<session>/project.md` (`0644` in `0755` dirs, like
  human files; on K8s the Pod sees it only when the human claim is shared), where the agent
  reads them read-only at `/human/project.md`.
  They are **operator-authored environment input**, not injected into the model's prompt; the
  model decides whether to read the file. The person remains the authority; the host does not
  turn instructions into policy or a prompt.
- **Deleting a project** removes only the project row. Existing sessions keep their repo
  source, seed, launch-record `project_id` and `project.md`; remote branches are untouched.
  Updating or deleting a project never rewrites a running or finished session.

### Export a patch and push a branch

`workspace.diff` is the review unit; the repo session's seed/remote are only touched by the
person's push action.

- **Download patch.** `GET /api/sessions/{id}/export/patch` (and `HEAD`) returns the host-written
  `workspace.diff` as an attachment: `text/plain; charset=utf-8`,
  `Content-Disposition: attachment; filename="limes-<id>.patch"`,
  `X-Content-Type-Options: nosniff`. **404 only before the host has written `workspace.diff`**
  (`no diff has been written for session "<id>" yet` — e.g. while the session is running or
  with no record); a **finished session with no changes has an empty `workspace.diff`**, so
  both `GET …/diff` and `GET/HEAD …/export/patch` return **200 with an empty body** (the patch
  is an empty attachment), not 404. 413 when the stored diff exceeds the 16 MiB diff read
  bound; `HEAD` is metadata only; both are unaudited. The **Download patch** control in the
  Files view fetches it with the bearer token and downloads the blob as `limes-<id>.patch`;
  the 404 pre-write case is reported as "no patch to export yet: no diff has been written for
  this session", while a finished no-change session downloads an empty patch. **Download
  patch** is available whenever the Files view is open (the server allows it for any session,
  running or non-repo included; it returns 404 only until the diff exists); only push is
  gated. It is the same diff the Diff tab shows (not a `git format-patch`); the artifact
  bundle remains individual artifact downloads — a zip bundle is future.
- **Push branch.** `POST /api/sessions/{id}/push` with `{"branch":"…"}` (optional) is a **person
  action** on a finished repo session. The launcher stages all changes in the
  `ephemeral/<session>/work` copy (`git add -A`); if anything is staged it commits with author
  `Limes <agent@localhost>` and message `limes: session <id>`; then it pushes
  `HEAD:refs/heads/<branch>` to the repo source's remote URL **without force**, using the same
  token/env/timeout rules as clone (120 s). The seed, `workspace.diff` and the source row are
  not changed; a commit in the disposable work copy is allowed. The default branch is
  `limes/<session>`; a branch is 1–200 bytes of `[A-Za-z0-9._/-]` with no leading `-`/`/`, no
  `..`/`//`, no `.lock`, no `refs/` prefix (400 otherwise). The response is
  `200 {session, branch, commit, pushed:true}`; `git_push` is the audit action (never the token
  or URL credentials).
- **Push errors.** 409 for: no Git source (`session "<id>" has no git repository source`), still
  running (`session "<id>" is still running: stop it before pushing`), missing work copy (`the
  working copy for session "<id>" is gone; nothing to push`), no changes (`no changes to push:
  session "<id>" has no commits or working-tree changes beyond <base>`; **no remote branch is
  created**), and remote/auth/push failure (`push failed for branch "<branch>": <redacted
  detail>`). Invalid body/branch is 400;
  missing `git`, a configured token-file error or an internal failure is 500. A failed attempt
  after auth/scope is audited as `git_push` false. The UI's **Push branch** control (optional
  branch input, placeholder `limes/<session>`; blank sends `{}` so the server defaults) is
  disabled while the session is running, while sources load, or for a non-repo session, with a
  title explaining why. On success it shows `pushed <branch> at <commit>` and clears the input;
  on failure it keeps the typed branch and shows `could not push the branch (HTTP N): <error>`. There is **no force push, no PR creation/`gh`, no GitHub
  App auth and no push from the model**.

### The local host bridge (P2): Open a folder / Save to folder

**P2** of [ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md) shipped in
v0.20.0 ([ADR 0034](adr/0034-local-host-bridge.md)). On a **local host entry** the console
gains two actions that copy a person's folder in and write chosen files back out — without
host mounts and without live sync:

- **Open a folder…** (New session) — pick a local folder in a host-owned native picker,
  review the summary (including skipped entries), confirm, and the files are staged and
  attached to the new session as ordinary **sources** under their relative names. Nothing
  runs until the person ticks **Run commands** and Creates.
- **Save to folder…** (Files view) — pick artifacts and/or changed workspace files, choose a
  destination folder in the native picker, review any overwrite / changed-since-snapshot
  warnings, confirm, and the chosen files are written into that folder with their
  workspace-relative paths preserved.

The rest of this section is the operator detail; the protocol/limits contract is
[ADR 0034](adr/0034-local-host-bridge.md), the service view is
[Operations: Local host bridge](operations.md#local-host-bridge), and the test coverage is
[Verification](verification.md#the-local-host-bridge-p2).

**Where the bridge runs.** `limes-console start` (Linux) and `tools/limes-launcher up`
(Windows) start a small loopback HTTP bridge (`127.0.0.1:<ephemeral port>`) in addition to the
console container and pass `LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` into the console
container. The **browser talks to the bridge directly** with a bearer token; the console
server never calls the bridge and never learns a folder path. `GET /api/host` reports
`{"files": <bool>, "host_bridge": null}` when no bridge is running (K8s, remote consoles,
`serve` without bridge env, or a local start/up whose bridge failed) and
`{"files": <bool>, "host_bridge": {"url":"http://127.0.0.1:<port>","token":"<64hex>"}}` when
one is. The token is never in `/api/health`, logs, URLs, DB rows, audit, session env or the
prompt; it lives only in the console container env, the `/api/host` answer and the page's
memory. The Linux foreground `start` stops the bridge it started on exit; `start --detach`
leaves it for `down`, and `down` always stops the bridge recorded in
`<home>/host-bridge.json` (`0600`, `{pid,url,origins,started_at}`, never the token). On
Windows/Kiri `up` starts the bridge child before the container and returns after `/api/health`
as before; `down` stops the bridge first, even when the container or Kiri is unavailable, and
maps a WSL-path `--state-dir` to `\\wsl.localhost\<distro>\...\host-bridge.json` for the
Windows Node child. `up`/`down`/`status` remain Windows-only; the internal `bridge` command is
pure Node and cross-platform. `down` is best-effort on the recorded pid: it SIGTERMs that pid
and removes the state file, without a command-line/pid-reuse check, so keep the file in the
state root and let `down` manage it.

**Picker (host-owned — the browser cannot name a path).** Every folder choice goes through a
native picker on the host:

- **Linux:** auto-detects `zenity --file-selection --directory`, then
  `kdialog --getexistingdirectory`. A headless host (or tests) can set
  `LIMES_HOST_BRIDGE_PICKER` (or pass `--picker CMD` to `limes-console bridge`) to a host-owned
  command whose stdout's first line is the chosen directory; it receives
  `LIMES_HOST_BRIDGE_PURPOSE` (`snapshot`/`save`). With neither picker available the page
  shows a clear `503` fact naming `zenity`/`kdialog`/`LIMES_HOST_BRIDGE_PICKER`; uploads, Git
  and Projects still work.
- **Windows:** the native PowerShell `FolderBrowserDialog` (host-owned; `LIMES_HOST_BRIDGE_PICKER`
  overrides it for tests/headless).
- Cancel is a no-op (`{"cancelled":true}`); only one picker may be open at a time (`409`);
  `POST /grants` refuses any `path`/`root`/`folder` field (`400`). The response carries an
  opaque grant id, the folder's display `name` and a summary — never an absolute path.

**Open a folder… (New session).** **Open a folder…** (`#open-folder`, marker classes
`attach-button open-folder`; shown only when `files` is true and a valid `host_bridge` is
present) opens the picker; the `#folder-snapshot` panel appears only on a grant or a picker
error. With `files: false` the existing file controls are off (`#new-files-unavailable`);
with files on but no/invalid bridge the button is hidden and `#open-folder-unavailable`
states the fact. The panel has `#folder-name`, `#folder-summary` ("N files, X MB; skipped M entries"),
`#folder-skipped` (path — reason, bounded) and **Snapshot N files**
(`#folder-snapshot-confirm`, pluralized: "Snapshot 1 file" / "Snapshot 3 files") / Cancel. An
empty folder shows `#folder-empty` ("The folder is empty") and disables confirm; `#folder-error`
carries a bridge/picker error. Nothing is uploaded before confirm. On confirm the page reads
the manifest and each file from the bridge, stages each through the existing
`POST /api/uploads` → `PUT /api/uploads/{id}/content` under its relative name (sending the
bridge SHA-256), shows `#folder-progress`, and adds the uploads to the existing staged list.
Any failure removes the uploads already created, keeps the error, and leaves existing staged
files alone. From there the existing rules apply unchanged: `allow_shell` is still the
person's explicit **Run commands** tick, Create stays blocked until ticked, and limits and
rollback are the console's.

**What a snapshot includes and skips.** The walk is recursive and deterministic (sorted POSIX
relative paths). It **skips and lists** (never follows):

- VCS/build directories: `.git`, `.hg`, `.svn`, `.jj`, `node_modules`, `target`, `_build`,
  `.mooncakes`, `__pycache__`, `.venv`, `venv`, `dist` (one entry per skipped directory, not
  each child).
- symlinks (`symlink`), non-regular files (`not a regular file`) and unreadable entries
  (`unreadable`).
- **secret patterns, always and with no override in P2** (basename, case-insensitive): files
  starting `.env`, names starting `id_rsa`/`id_ed25519`/`id_ecdsa`/`id_dsa`, suffixes
  `.pem`/`.key`/`.p12`/`.pfx`, names `credentials`/`credentials.*`, `.netrc`, `.npmrc`,
  `.git-credentials`, `.pgpass`, `.htpasswd`, `secrets.*`; directories `.ssh`, `.aws`,
  `.gnupg`, `.kube` (`secret pattern (never snapshotted)`).

The summary lists the first 200 skipped entries in byte-sorted order; when there are more,
`truncated: true` and the last entry is `{path:"…", kind:"file", reason:"truncated"}`.
**Limits** mirror the console source defaults: `LIMES_HOST_BRIDGE_MAX_FILES` 200 files,
`LIMES_HOST_BRIDGE_MAX_BYTES` 134217728 (128 MiB) total and
`LIMES_HOST_BRIDGE_MAX_FILE_BYTES` 33554432 (32 MiB) per file; exceeding one fails the grant
with `413` before any bytes move. The three limit variables are read by the bridge child:
unset/blank uses the defaults, and a value must be an integer `1..2147483647` — `0`, a
negative or a non-integer is a startup error naming the variable (Linux and Windows/Node
alike). The console's own `FileLimits` still apply to the uploads.

**Manifest, re-verification and changed-since-snapshot.** The snapshot grant records each
file's size and SHA-256. A read must name exactly one manifest path and never follows
symlinks; the bridge **re-hashes** the file and returns
`409 {"error":"file changed since snapshot: <path>; re-pick the folder"}` when it differs from
the manifest — a fact, not stale bytes. A manifest file that was removed or replaced by a
symlink is the same `409` fact (never followed, never read stale). A file edited after the
snapshot is not uploaded silently: cancel and pick the folder again or remove that file.

**Save to folder… (Files view).** `#files-save-folder` (marker classes `cancel
files-save-folder`) opens `#save-folder-panel`; with files on but no/invalid bridge the
button is hidden and `#save-folder-unavailable` states the fact (with `files: false` the
Files controls are off). Candidates come from
`GET /api/sessions/{id}/artifacts` (checked by default; per-row id `#save-file-<i>` plus the
`.save-check` / `.save-candidate-label` marker classes) and changed workspace files parsed
from `GET /api/sessions/{id}/diff` (default unchecked); artifacts win when a path is in both,
and with nothing to save a hint says so. **Choose folder…** (`#save-pick-folder`) opens the
native picker (save purpose) and shows `#save-destination` (`Destination: <name>`, never a
path); **Save N files** (`#save-confirm`, pluralized: "Save 1 file" / "Save 3 files") is
enabled once there is a destination and at least one selected file.
Bytes are fetched from the existing console download endpoints (artifacts from
`GET /api/sessions/{id}/artifacts/{aid}` — audited `artifact_download`; changed files from
`GET /api/sessions/{id}/workspace/file?path=…&download=1`; a changed file that is now missing
(404) is reported as a fact and skipped, and the success notice appends
`; skipped N file(s) no longer in the workspace`), then the page calls the bridge's `plan`.
The plan writes nothing and reports `overwrites` and changed-since-snapshot files; on Linux a
changed-since-snapshot target is in **both** lists. If either list is non-empty the page shows
`#save-warning` and requires **Overwrite and save** (`#save-confirm-overwrite`). A write is
one raw `POST /grants/{id}/files?path=…&confirm=0|1` per file, written atomically (temp file
in the destination dir, fsync, rename), and a missing parent directory under the destination
is created. A `409` re-plans and shows the warning again rather than retrying blindly;
failures keep the panel/destination and report which files were written and which failed. On
success the panel closes and the notice says `Saved N file(s) to <destination name>`; when
every selected changed file disappeared and nothing was written, the result reads `No files
were written. Skipped (no longer in the workspace): <path>` (no `#save-error`).
**Paths are preserved relative to the destination** (for example `outputs/report.md`), and
export does **not** apply the snapshot skip rules — the person explicitly chose those files.

**Changed-since-snapshot is a bridge-session fact.** It compares a destination file with the
baseline of a snapshot grant **whose root is that same destination folder** and that was
picked in the same bridge session (the most recent matching snapshot). It is not a general
comparison against arbitrary host files, and nothing is persisted: grants are in memory (at
most 64 live, oldest evicted), a bridge restart drops them, and no folder path, grant,
destination or token enters `console.db`, audit or logs. A destination file that exists but
was never snapshotted is still an overwrite and still requires confirmation.

**Limits and safety on write.** Max 200 paths per plan; a relative, normalized path only (no
`..`, absolute path, backslash, NUL, or — on Windows/Node — `:`/drive prefix); symlink targets
and symlink/file parents are refused; the destination root must still exist and be a
directory; a directory target is `409`; one export file is capped at 32 MiB (`413`).
Zero-byte files are allowed. Snapshot reads allow `:` only when it is exactly a manifest
entry; non-ASCII characters in a downloaded file's `Content-Disposition` filename become `_`.
There is no bridge-side directory listing and no way to write outside the picked destination.

**What it does not do.** No host mounts, no live folder sync, no mid-session source changes,
no arbitrary path access, no secret-include override, no zip/archive bundle, no Git through
the bridge, no bridge in K8s/remote, no folder-path persistence, and no model access to the
bridge, folder paths or token. Snapshots are a copy: editing the folder afterwards does not
change the session, and workspace edits do not flow back until the person saves. See
[Limitations](limitations.md#local-host-bridge-p2) for the full list.

### Attach flow

1. **Stage.** `POST /api/uploads` validates the relative name and size before any bytes move
   and creates `<home>/uploads/<upload-id>/` (`meta.json`, `blob`, both `0600` in a `0700`
   directory). `PUT …/content` appends the raw `application/octet-stream` bytes and checks the
   declared size and optional sha256; `upload_finish` marks the staging entry complete. A
   staged upload is **not** a source yet. Staging expires after the TTL (one hour) and is
   removed by the upload TTL sweep (it runs opportunistically when a new upload begins), or
   by `DELETE /api/uploads/{id}`.
2. **Create.** `POST /api/sessions` validates the upload ids (complete, not expired), normalizes
   each relative name to `sources/<relpath>`, enforces the count/total limits and refuses
   duplicate target names (409; the UI renames). The handler resolves the session id and
   **materializes the seed before `launcher.start` creates any container or Pod**: each blob is
   copied into `<home>/workspaces/<session>/sources/<relpath>` and the source metadata is saved
   in one transaction to `console.db` (`file_sessions` + `sources`; no `sources.json` is
   written for a new session). An existing materialized target (or a session already in
   `file_sessions`) is refused, never overwritten. The session record
   (`<home>/sessions/<session>/`) is resolved/created for the launch; the file facts are not
   stored in it.
3. **Run.** The launcher seeds `<home>/ephemeral/<session>/work` from the workspace as before;
   the agent runs with `/work` read-only (the seed, so `/work/sources/…`) and edits only the
   ephemeral copy. The agent never sees a difference between a source and an ordinary seed
   file.
4. **After.** On launch success the consumed staging directories are deleted and an `attach`
   audit row is recorded in `console.db`. On launch failure the materialized seed and the
   session's file-fact rows are rolled back best-effort and the staging directories stay for a
   retry until TTL. A repeated `request_id` replays the original session without materializing
   again (replay reads the newest launch row for that id from `console.db`).

Sources are **fixed at creation**: there is no mid-session add or remove, and their contents are
not injected into the prompt — the person's task or the model's own commands decide what to
read. The console records what was attached, when, and from where; it records no claim that the
model used it.

### Human files in a running session (`/human/files`)

P1a adds **human files** (2026-12-21): in the message composer of a running session, **Attach
file** uploads files through the same two-step staging flow and attaches them to the session's
human channel with `POST /api/sessions/{id}/human-files`. Attaching is not an edit to the
sources: there is no seed copy, no `sources`/`file_sessions` row, no restart and no change to the
source list. The person remains the source authority; the model decides whether to read them.

- **Running session only.** The attach control and API require a running session (a launch
  record with no `stopped_at` and a non-terminal `meta.json`). Otherwise the launcher refuses
  with `409` and a message starting `human files need a running session: …`.
- **Storage, permissions and agent path.** Bytes are written to
  `<home>/human/<session>/files/<relpath>` (host-owned, nested relative names allowed) on the
  human channel the launcher already mounts read-only at `/human`. Human-channel directories are
  created **`0755`** and files **`0644`** (a pre-existing human directory's mode is preserved),
  so the agent can read them even when the root bootstrap runs it as a different uid; the
  sibling `inbox.jsonl` is `0644` for the same reason. They are **not private/secret** like the
  console's `0600` state: anyone who can read `<home>/human/` (or the K8s human claim) can read
  them, and they are person input, untrusted content to the model. The agent reads a file at
  `/human/files/<relpath>` — for example `/human/files/report.csv`; the `/human` mount is
  read-only, so it cannot write them, the launcher is the only writer, and there is no
  overwrite/delete. The workspace copy is untouched.
- **No auto message.** Attaching does not write `inbox.jsonl`, does not send a message and
  leaves the draft untouched. The composer shows a staged row for each file while it uploads
  and attaches (with Retry/Remove); a failure keeps the row and shows an error notice (Retry
  reuses the staged upload when the attach itself failed and re-uploads when the upload
  failed), a success clears the row and reloads the list, and the notice names the attached
  path. The composer lists attached files with their agent path and the hint "The agent can
  read these at /human/files/… (shell sessions)." (hidden when there are none or the endpoint
  is unavailable); the person tells the model where to look.
- **Limits.** Human files **share the source limits** and add no environment variable: one file
  ≤ `LIMES_MAX_UPLOAD_BYTES` (32 MiB), per-session count ≤ `LIMES_MAX_SOURCES` (200),
  per-session total bytes ≤ `LIMES_MAX_SESSION_SOURCE_BYTES` (128 MiB). A duplicate name is
  `409` (no overwrite); the count/total limits are `409`; a file over the per-file or session
  total limit is `413`. An unknown, expired, pending or bad upload reuses the source-upload
  validation statuses (`400`).
- **No delete; persists.** P1a has no delete, rename or overwrite endpoint for human files.
  `down` and `DELETE /api/sessions/{id}` keep them, retention still prunes only `ephemeral/`,
  and they persist with the human channel. The DB row and the file bytes are separate: deleting
  or restoring one without the other leaves a dangling record.
- **Shell sessions in practice.** `/human/files/…` is a filesystem path; the five imports have
  no file read, so only a shell session can read it (`work.execute`). A tool-first session can
  be attached a human file through the API while it runs, but it has no way to read it; the UI
  hint says "(shell sessions)".
- **Kubernetes.** Human-file bytes live on the human claim `limes-human-channels`, not the
  console state PVC: the console mounts it at `/state/human` and each session Pod mounts its
  `<session>` subPath read-only at `/human`. Attaching needs `LIMES_LAUNCHER_HUMAN_PVC` and the
  same reachable-human-channel check as `POST /messages` (`501` when the launch record's
  `human_claim` is missing/mismatched; local/socket have no such check). The `human_files` rows
  are in `console.db` on the console's own PVC.
- **Record and audit.** `console.db` schema v2 records `human_files` rows (`id` `hf_<24 hex>`,
  `session`, `name`, `bytes`, `sha256`, `created_at`, unique per session+name); the seventh
  console audit action is `human_file`, recording success and failed attempts with the session
  id, never file bytes or tokens.

### `outputs/`, declared artifacts, and Keep as output (pin)

Ask the agent to write deliverables under `outputs/` in the workspace (for example
`outputs/report.md`). A session counts as no longer running when its launch record has `stopped_at` or
`sessions/<session>/meta.json` status is terminal (`done`, `failed`, `cancelled`,
`interrupted`). When it is no longer running, reading the artifacts list snapshots every
regular file under `outputs/` (except the manifest `outputs/artifacts.json` itself) into
host-owned `<home>/files/<session>/artifacts/<artifact-id>/<relpath>`, with an immutable
`artifacts` row in `console.db` (`from: "outputs"`, workspace-relative `path`). A re-written
file gets a new artifact id and replaces the earlier entry for the same path; an output removed
from `outputs/` keeps its existing snapshot as history. A running session's `outputs/` is not
snapshotted — the list returns the current artifacts until the session stops.

#### Model-declared artifacts: `outputs/artifacts.json`

The optional **`record_artifact`** path is a **model-written manifest** in the workspace copy,
not an MCP tool or a new binary (the toolhost has no workspace mount; a call form remains
future). The model writes `outputs/artifacts.json` with shell; the manifest is optional, and
`outputs/` convention and pinning work without it. Format:

```json
{
  "version": 1,
  "artifacts": [
    {"path": "outputs/report.md", "title": "Final report"},
    {"path": "analysis/data.csv"}
  ]
}
```

- **Parsing.** The top level must be an object; `version`, when present, must be integer `1`
  (otherwise the manifest is ignored); `artifacts` must be an array (else ignored). Each entry
  is an object with a string `path` and optional string `title`; the title is trimmed, an empty
  or default title falls back to the basename, and a title longer than 200 UTF-8 bytes skips
  that entry. Invalid or malformed entries are skipped tolerantly — a bad manifest never fails
  a snapshot. A missing, non-regular, symlinked or outside-workdir path is skipped; duplicate
  declared paths keep the first; `outputs/artifacts.json` itself is never an artifact and is
  excluded from the `outputs/` collection.
- **Bounds.** The manifest is capped at 256 KiB (a larger file → declarations ignored, no
  error) and at `LIMES_MAX_ARTIFACTS` declared entries (the final artifact count limit still
  applies). A declared file over `LIMES_MAX_ARTIFACT_BYTES` fails the snapshot with
  `too_large: artifact "<path>" is N bytes; the artifact limit is M bytes` (the existing
  outputs message is kept for convention outputs). Paths are workspace-relative, normalized, no
  traversal or symlink, and may be under `outputs/` or anywhere else in the workspace copy.
- **Snapshot semantics (`from: "declared"`).** A declared path under `outputs/` **replaces**
  the convention `from: "outputs"` entry for that path (the declared title wins; no
  duplicate); a declared path elsewhere is an additional artifact with `from: "declared"`.
  Same sha reuses the artifact id and updates `from`/`title` if they changed; a changed sha gets
  a new id and removes the old snapshot. Artifacts for paths no longer in `outputs/` or declared
  are kept as history (like removed outputs), and pinned artifacts are always kept. Snapshot
  bytes are at `files/<session>/artifacts/<artifact-id>/<workspace-relative path>`; rows are
  saved transactionally. New snapshot entries get `created_at` = now (Unix seconds); reused
  same-sha entries and history keep theirs; the list is ordered by `created_at, id`.
- **UI.** The Outputs tab shows the declared title and the label **declared by the agent**
  for `from: "declared"`; it notes that the agent may also declare artifacts in the optional
  model manifest `outputs/artifacts.json` (also when the list is empty), and the empty state
  names `outputs/`.

Any workspace file can also be **pinned**: **Keep as output** in the Workspace view, or
`POST /api/sessions/{id}/artifacts` with `{"path": "…", "title": "…"?}`. Pinning snapshots the
file as `from: "pinned"` (title defaults to the basename). Pinning the same path and bytes again
returns the existing artifact (`201` created, `200` already present); a changed file replaces
the entry for that path. Snapshots outlive the working copy and `ephemeral/` pruning; **listing
or pinning before `DELETE`/retention** is how a deliverable is kept.

### Session views: Sources, Workspace, Outputs, Diff

The session detail's **message composer** is separate from the Files pane: it has **Attach
file** for [human files](#human-files-in-a-running-session-humanfiles) and lists the attached
files with their `/human/files/…` agent path and the "(shell sessions)" hint. Attaching does
not send a message. A project-backed session shows a **project tag** button under the detail
header (`project: <name>` when the project is loaded, else `project: <id>`; clicking opens the
Projects view; the sidebar does not show the tag). The **Files** control opens a pane with four
tabs, plus a Git-actions row (**Download patch** for any session with a diff and **Push
branch** for a finished repository session):

- **Sources** — `GET /api/sessions/{id}/sources`: for uploaded files, title, size and path;
  Download fetches `…/sources/{sid}/content` with the bearer header. For a Git repository the
  row shows the title, repository URL, ref (if requested) and the resolved commit, with **no
  download button** (the repository is the workspace seed, not a downloadable source file).
- **Workspace** — `GET /api/sessions/{id}/workspace`: bounded tree of the working copy (or the
  seed before it exists), with running/seed and diff indicators, entry count, a truncation
  notice and the skipped heavy directories. Clicking a file fetches
  `…/workspace/file?path=…` and previews text or a raster image; unsupported types (`415`) and
  files over the preview limit (`413`) show a download-only message. Every file has a Download
  button (`…&download=1`) and a **Keep as output** (pin) button.
- **Outputs** — `GET /api/sessions/{id}/artifacts`: cards with title, size, `from` (`from
  outputs/`, `kept from workspace`, or **declared by the agent** for `declared`) and creation
  time (`YYYY-MM-DD HH:MM UTC`); Preview (`…/artifacts/{aid}/preview`) and Download
  (`…/artifacts/{aid}`). The tab notes that outputs are collected once the session is no
  longer running and that the agent may also declare artifacts in the optional model manifest
  `outputs/artifacts.json`; the empty state names `outputs/`.
- **Diff** — `GET /api/sessions/{id}/diff`: `workspace.diff` as text; `404` before the host has
  written one ("No diff has been written yet."). A finished session with no changes has an
  empty `workspace.diff`, so `/diff` returns `200` with an empty body.

**Download patch** (`#export-patch`) fetches `GET /api/sessions/{id}/export/patch` with the
bearer header and downloads the diff as `limes-<id>.patch`. A pre-write `404` is reported as
"no patch to export yet: no diff has been written for this session"; a finished no-change
session's empty `workspace.diff` is a `200` empty patch that downloads as an empty file.
**Push branch** (`#push-branch-input` placeholder `limes/<session>`, `#push-branch`) posts
`POST /api/sessions/{id}/push` with `{}` when the branch is blank (server default
`limes/<session>`) or `{branch}` when typed; it is disabled while the session is running, while
sources load, or when the session has no Git source (with a title explaining why), shows
`pushed <branch> at <commit>` and clears the input on success, and keeps the typed input with
`could not push the branch (HTTP N): <error>` on failure. The New form adds **Repository**
(`Repository URL`, optional `Ref`) and **Project** select controls; they are mutually exclusive
with file attach and with each other (choosing one clears/blocks the others; mixing is refused),
and repository/project sessions need the same explicit **Run commands** tick as files — choosing
a repo or project never ticks it, and clearing the last source returns the toggle to off. The
**Projects** view (sidebar **Projects** button; it shares the right pane with Files/Tools)
lists projects (name, repo URL, ref, instructions excerpt, created/updated), creates them via
its form (name, repository URL, optional ref, optional instructions; a success clears the form
and reloads the list), deletes them immediately (no confirmation dialog; the list reloads),
and has **Use for new session** to close the view and select the project in the New form (Run
commands stays off). There is no edit form; `PUT`/item `GET` are API-only. When `files` is
false the view still lists/creates/deletes project records, but **Use for new session** is
disabled with the capability explanation.

Downloads always go through `fetch` with `Authorization: Bearer` and a blob URL — the token is
never put in a URL. Previews are safe by construction: UTF-8 text/code/markdown/JSON/YAML/CSV is
served as `text/plain; charset=utf-8` and escaped by the UI; raster images
(`png`, `jpeg`, `gif`, `webp`, with magic-byte checks) as `image/*`; **HTML and SVG are shown as
source text**, and PDFs and everything else are download-only. Previews never execute uploaded
content on the console origin (where the bearer token lives in `sessionStorage`). Responses
carry `X-Content-Type-Options: nosniff`; downloads carry `Content-Disposition: attachment` with a
percent-encoded filename.

The New form's **Attach files** control, the repository/project sources and the **Files**
control are hidden/disabled when `GET /api/host` reports `files: false`, with a one-line
explanation; the file and human-file endpoints are not called in that state, and a repository or
project create is refused with 400 (the read-only `none` launcher keeps its 501 for create). The composer's human **Attach file** control is enabled
only while the session can receive human input (`send_message`), is running, and this console
serves the file capability (`files: true`); otherwise it is disabled with a title explaining
why (not running, no human channel, or files off).

### Shell requirement

The five imports have no file API: the agent reads and writes the workspace only through
`work.execute` (`bash -lc`). A file, repository or project session is therefore a shell
session; `git` is a console control-plane dependency, not an agent tool, and the agent sees the
cloned repository only as files under `/work`. `allow_shell: true` is required for `sources`
and `project_id` (API clients), and the UI's Run commands toggle sets it only when the person
ticks it — attaching files or choosing a repository/project never ticks it, and Create is
blocked with a hint until it is ticked (P0.1). A tool-first session (`allow_shell: false`)
cannot read sources through the five imports — it can still call MCP tools — so a create with
sources or a project is refused with `400` naming the grant rather than silently doing
nothing. The launcher's recorded capability grant is aligned: `fsRead: true` and
`fsWrite = allow_shell` ([ADR 0017](adr/0017-tool-artifacts-and-toolhost.md) update), so a
shell session's grant says it may write; that write targets the ephemeral copy, not the seed or
a host folder.

### Limits and environment

| variable | default | what it bounds |
|---|---|---|
| `LIMES_MAX_UPLOAD_BYTES` | `33554432` (32 MiB) | one uploaded file / one staging blob (also one human file) |
| `LIMES_MAX_SESSION_SOURCE_BYTES` | `134217728` (128 MiB) | total source bytes per session, also staged total and human-file total |
| `LIMES_MAX_SOURCES` | `200` | sources per session / staged uploads / human files per session |
| `LIMES_MAX_ARTIFACT_BYTES` | `33554432` (32 MiB) | one artifact snapshot (outputs, pinned or declared) |
| `LIMES_MAX_ARTIFACTS` | `200` | artifact snapshots per session / declared manifest entries |
| `LIMES_UPLOAD_TTL_SECONDS` | `3600` | staging lifetime before the TTL sweep removes it |
| `LIMES_MAX_PREVIEW_BYTES` | `2097152` (2 MiB) | inline preview |
| `LIMES_MAX_TREE_ENTRIES` | `2000` | workspace tree entries |
| `LIMES_MAX_TREE_DEPTH` | `8` | workspace tree depth |

Human files share the source limits, and there is no separate human-file limit variable. The
model's `outputs/artifacts.json` manifest has a fixed 256 KiB cap and is also bounded by
`LIMES_MAX_ARTIFACTS`. Repository/project sessions are bounded by the same `FileLimits`:
`LIMES_MAX_SESSION_SOURCE_BYTES` caps the whole cloned seed (including `.git`), and the fixed
bounds are: repository URL 1–2048 bytes, ref 200 bytes, push branch 200 bytes, project name
1–100 bytes, project instructions 16,384 bytes, clone and push timeout 120 s each. There is no
separate Git limit variable. `git` is part of the console image (a control-plane dependency,
not a model tool); the image grows by the `git` package, and the agent image is unchanged. The values are positive integers; a bad value is a `FileLimits` parse
error naming the variable. `FileLimits` is parsed and enforced in `console/launcher/files.mbt`
from the console process environment: `limes-console start` forwards the nine variables from the host
environment when set, and `serve`/Kubernetes read them from the console container's
environment. No `console/core` config field is added. The Windows/Kiri `tools/limes-launcher`
does not forward operator/quota/retention settings or these limits yet (it passes its own
arguments and a fixed environment; see [Console on Windows and Kiri](kiri-local.md)).

**Host bridge limits (P2)** are separate and read by the bridge process, not the console:
`LIMES_HOST_BRIDGE_MAX_FILES` (default `200`), `LIMES_HOST_BRIDGE_MAX_BYTES` (default
`134217728`, 128 MiB) and `LIMES_HOST_BRIDGE_MAX_FILE_BYTES` (default `33554432`, 32 MiB).
They bound the snapshot walk (a grant over a limit is `413` before any bytes move) and the
per-file snapshot read/export write (32 MiB). `LIMES_HOST_BRIDGE_PICKER` selects the
host-owned picker command. The values are read from the host environment by `limes-console
bridge` (and by the launcher's bridge child on Windows); `start`/`up` pass the picker and
limit variables to the bridge child. The console's own `FileLimits` still apply to the
uploads and downloads that follow, so the stricter of the two applies.
Workspace downloads are capped at `max(256 MiB, LIMES_MAX_UPLOAD_BYTES)`; source and
artifact downloads at 512 MiB; the diff read at 16 MiB; a
relative path has at most 16 segments, 255 bytes per segment and 1024 bytes total.
The tree skips `.git`, `target`, `node_modules`, `_build`, `.mooncakes`, `__pycache__` and `.jj`
and never follows symlinks.

### API routes

All routes require the console bearer token and keep auth-before-404/405; `GET`/`HEAD` for
reads, `POST /api/uploads` allows `POST` only, and `PUT` is allowed only for upload content.

| method and path | purpose |
|---|---|
| `POST /api/uploads` | Begin staging: `{name, size, sha256?}` → `201 {upload_id, name, size, expires_at}` |
| `PUT /api/uploads/{id}/content` | Stream raw bytes (`application/octet-stream` or absent) into staging → `200 {upload_id, name, size, bytes, state, sha256, created_at, expires_at}`; 413 over the limit, 415 for another content type, 409 when already complete, 404 unknown id |
| `DELETE /api/uploads/{id}` | Drop a staged upload (idempotent; only staging) → `204` empty |
| `POST /api/sessions` | Existing body + optional `sources` (`upload` or one `{kind:"git",url,ref?}`) or `project_id`; one source mode only; repository/project creation requires `allow_shell: true` and the files capability; unknown project → 400; audit `attach` (and `project_id` in the launch record) |
| `GET /api/projects` | `{projects:[{id,name,repo_url,ref?,instructions,created_at,updated_at}]}` (newest first) |
| `POST /api/projects` | Create `{name, repo_url, ref?, instructions?}` → 201 `{project}`; audits `project_create` |
| `GET /api/projects/{id}` | `{project}`; 404 for an unknown id |
| `PUT /api/projects/{id}` | Full replace (same body) → 200 `{project}`; audits `project_update` |
| `DELETE /api/projects/{id}` | Delete only the project row → 204; audits `project_delete` |
| `GET /api/sessions/{id}/export/patch` | HEAD too: `workspace.diff` as `text/plain; charset=utf-8` attachment `limes-<id>.patch`, `nosniff`; 404 only before the host has written the diff, **200 with an empty body** (empty attachment) for a finished no-change session, 413 over the 16 MiB diff read bound; unaudited |
| `POST /api/sessions/{id}/push` | Person action `{branch?}` → 200 `{session, branch, commit, pushed:true}`; 409 no repo/running/missing work copy/no changes (creates no remote branch)/remote failure, 400 bad body/branch, 500 missing git/token-file/internal failure; audits `git_push` |
| `GET /api/sessions/{id}/human-files` | `{session, files}` from `console.db` (`human_files`; each item `{id, name, path, bytes, sha256, created_at}`, `path` = `/human/files/<name>`); unaudited |
| `POST /api/sessions/{id}/human-files` | Attach `{upload_id}` to a running session: `201 {file}`; 409 not running/conflict, 413 too large, 400 bad upload/path, 400 files off, 501 human channel unavailable on K8s; audited as `human_file` |
| `GET /api/sessions/{id}/sources` | `{session, sources}` from `console.db` (`sources` table; no bytes); a Git entry adds `url`, `ref?`, `commit` and has `path:""`, `bytes:0`, `sha256:""` |
| `GET /api/sessions/{id}/sources/{sid}/content` | Download an uploaded source (attachment; not audited); a Git source is 400 (`… is a git repository, not a downloadable file`) |
| `GET /api/sessions/{id}/workspace` | `{session, root, running, diff, entries, skipped, truncated}` (`root` is `work`/`seed`) |
| `GET /api/sessions/{id}/workspace/file?path=…[&download=1]` | Preview or download one workspace file |
| `GET /api/sessions/{id}/diff` | `workspace.diff` as `text/plain; charset=utf-8`; 404 JSON only before the host has written it; 200 with an empty body for a finished no-change session |
| `GET /api/sessions/{id}/artifacts` | `{session, artifacts}`; snapshots `outputs/` lazily when the session is not running |
| `POST /api/sessions/{id}/artifacts` | Pin `{path, title?}`: 201 `{artifact, created:true}`, 200 `{artifact, created:false}` |
| `GET /api/sessions/{id}/artifacts/{aid}` | Download an artifact (attachment; GET audited as `artifact_download`, HEAD not audited) |
| `GET /api/sessions/{id}/artifacts/{aid}/preview` | Safe preview (415 unsupported, 413 too large; not audited) |
| `GET /api/host` | `{"files": <bool>, "host_bridge": null}` or, when the local host bridge is running, `{"files": <bool>, "host_bridge": {"url":"http://127.0.0.1:<port>","token":"<64hex>"}}`; K8s/remote/no-env is `null` (P2) |

Validation errors are `400`; missing sessions, sources, artifacts, human files, files, diffs
and projects are `404`; duplicate/conflict cases (duplicate source names, duplicate human-file
names, count limits, completed upload, not-running human-file attach, push conflicts) are
`409`; byte limits are `413`; an unsupported preview content type is `415`. IDs are
`up_`/`src_`/`art_`/`hf_`/`prj_` + 24 lowercase hex (a malformed id is `400`); `created_at`, `expires_at` and tree `mtime` are
numeric Unix seconds. See
[the console](../console/README.md#session-files-uploads-sources-artifacts) for the contract and
[operations](operations.md#session-files-and-outputs) for the audit actions and storage story.

### Storage layout, retention and deletion

```text
<home>/
  console.db (+ -wal, -shm)           SQLite WAL (schema v4): launches, idempotency,
                                      console_audit, file_sessions/sources/artifacts metadata,
                                      human_files metadata, projects, tools/tool_builds/
                                      capability_grants/control_events (host-owned, 0600)
  host-bridge.json                    local host bridge pid/state (P2; host-owned, 0600,
                                      {pid,url,origins,started_at}; never the token; no folder
                                      paths or grants; written by start/up, removed by down)
  tools/candidates/<tl_id>/            proposed tool manifest + entry (host-owned)
  tools/active/<name>/                 materialized active DB tools (toolhost reads read-only)
  launches.jsonl.imported             legacy import input (only after a one-time import)
  console-audit.jsonl.imported        legacy import input
  uploads/<upload-id>/meta.json       staging metadata (state pending|complete, size, sha256, expires_at)
  uploads/<upload-id>/blob            staged bytes (append-only while pending)
  files/<session>/artifacts/<artifact-id>/<relpath>   snapshot blobs (host-owned)
  files/<session>/{sources,artifacts}.json.imported   legacy metadata (inert after import)
  human/<session>/inbox.jsonl         the human channel (messages)
  human/<session>/files/<relpath>     human files (0644 in 0755 dirs, readable by the agent at
                                      /human/files/…; read-only mount; not private/secret)
  human/<session>/project.md          P1b project instructions (0644 in 0755 dirs; read-only
                                      at /human/project.md in the agent when the human claim is
                                      shared; operator-authored, not prompt-injected; on the
                                      human claim on K8s when configured)
  sessions/<session>/                 the session record (`meta.json`, memory, logs, exec, human)
  workspaces/<session>/sources/<relpath>                 materialized read-only upload seed
  workspaces/<session>/<repo files> + .git/               cloned Git seed (repo mode; `.git`
                                                          copied to the work copy but excluded
                                                          from workspace.diff)
  ephemeral/<session>/work/                              working copy (agent rw, retention-pruned;
                                                          P1b push commits/pushes from here)
  ephemeral/<session>/workspace.diff                     host-written diff
```

The config dir (outside `<home>`) may hold **`git.token`** beside `provider.key` (`0600`) for
Git-over-HTTPS remotes; it is never in the state root, DB, sources or a session.

**File facts: metadata in `console.db`, snapshot bytes in `files/`, repo bytes in the seed.**
`file_sessions`, `sources`, `artifacts`, `human_files` and `projects` are rows in `console.db`;
`files/<session>/` holds only artifact snapshot blobs (plus any legacy `.imported` markers). A
repo session's repository (including `.git`) is the seed under `workspaces/<session>/`, not a
DB blob; the `sources` row records only `url`/`ref`/resolved `commit` (never a token). A
project's `project.md` is on the human channel, not in the DB; deleting the project leaves it
and the session's source/seed untouched. File-fact rows and snapshot
bytes are host-owned: on the local socket path the agent's `/state` bind is read-only, so it can
read them but not modify them; on Kubernetes they stay on the console's own `/state` PVC
(`limes-console-state`), not on the shared claim the session Pod mounts, so the Pod does not
see them. **Human-file bytes are different:** they live on the human channel
(`<home>/human/<session>/files/`), which is mounted read-only at `/human` in the agent, and on
K8s on the human claim (`limes-human-channels`) rather than the console state PVC; the
`human_files` rows still live in `console.db`. `<home>/sessions/<session>/` keeps the session
record and is model-writable as before. The console resolves the session first (its
`sessions/<id>` directory or a launch row in `console.db`) before serving file routes; the
facts are not a standalone store, and snapshotting `outputs/` also requires the
`sessions/<id>` directory.

`DELETE /api/sessions/{id}` keeps today's meaning: it removes containers/Pods and keeps the
files (seed — including a cloned repository and its `.git` — snapshot blobs, human files,
`project.md`) and the DB rows (launch/audit rows are append-only; file-fact and project rows
stay until a rollback or a future explicit pruning). `DELETE /api/projects/{id}` deletes only
the project row; existing sessions keep their repo source/seed, launch-record `project_id` and
`project.md`, and remote branches are untouched. **Retention prunes only `ephemeral/`** —
sources, artifact snapshots, human files and project files are not pruned by it, and upload
staging is removed by the upload TTL sweep (opportunistic on the next upload); automated
pruning of sources/artifacts is future work, and there is **no human-file delete** in P1a.
`console.db`, `files/`, `workspaces/`, `human/` and `sessions/` therefore grow with sessions and
are the operator's backup/disk responsibility: back up `console.db` (SQLite `.backup`/`VACUUM
INTO`, or stop and copy DB + `-wal`/`-shm` together; it now holds `projects` and Git source
rows), `files/`, `workspaces/<session>/` (including repo seeds and `.git`), `human/<session>/`
and `sessions/<id>/` (and `uploads/` only if you need pending staging); on Kubernetes that
means the console's own `/state` PVC (DB + snapshots), the human claim
(`limes-human-channels`) **and** the shared session-records claim. Pushed branches live in the
remote and are not part of a backup; `git.token` in the config dir is a secret and is backed up
separately (or re-issued). A `human_files` row without its file (or the reverse) is a dangling
record. See [Console state store](#console-state-store-sqlite-wal) for backup, restore and
migration details. Single-operator visibility applies: anyone holding the console token can
read every source, human file, project and artifact under the console's home; there are no
per-file ACLs or share links.

### Kubernetes and `GET /api/host`

On Kubernetes the console's PVC and a session Pod's volumes are different unless they share the
session-storage claim. File sources therefore require **`LIMES_LAUNCHER_STATE_PVC`** set to the
claim (the single-node Kustomize component does this) with the console mounting the claim at
`/state/workspaces` (subPath `workspaces`) and `/state/ephemeral` (subPath `ephemeral`),
alongside its existing `/state/sessions` mount. The session Pod's `workspace` volume becomes a
`persistentVolumeClaim` for that claim and the agent's `/work` mount gets
`subPath: workspaces/<session>` (still `readOnly: true`); without the claim the Pod keeps
`emptyDir` and a plain `/work`. `console.db` (+`-wal`/`-shm`) and the snapshot blobs under
`$LIMES_HOME/files/<session>/` stay on the console's **own** `/state` PVC
(`limes-console-state`); the shared claim carries only `sessions/`, `workspaces/` and
`ephemeral/`, so a session Pod has no `console.db` or `files/` directory and cannot read or
write the console's control-plane store or file facts at all on Kubernetes. Human files are
the exception: their bytes live under `<home>/human/<session>/files/` on the **human claim**
(`limes-human-channels`, `LIMES_LAUNCHER_HUMAN_PVC`), which the console mounts at
`/state/human` and each session Pod mounts read-only at `/human` (`subPath: <session>`) — so
the agent can read `/human/files/…` there, while the `human_files` rows stay in `console.db` on
the console's own PVC. The same `0755`/`0644` modes apply on the claim so the Pod can read the
files as its own uid; the mount stays read-only and the claim is not secret to anything that
can mount/read it. A project session's `project.md` is written under
`<home>/human/<session>/project.md` (`0644`) like human files, and read at `/human/project.md`
when the Pod shares the human claim. Without the human claim the project session is **still created and runs**, but the Pod
cannot see `project.md` (instructions are silently not delivered — there is no separate
refusal). Messages and human-file attach are the operations that are unavailable without the
human claim (501 when the launch record's `human_claim` is missing/mismatched). P1b repo
seeds live on the **session-records claim** (`workspaces/<session>/`, including `.git`), so a
repo session needs `LIMES_LAUNCHER_STATE_PVC` like file sources; `console.db` schema v4
(`projects`, Git source columns, tool tables) stays on the console's own PVC. The console image now carries
`git`; clone/push run in the console container and need egress to the Git remote (HTTPS/HTTP;
`file://` for local/test fixtures — the smoke uses a bare repo under the state root). Provide
the token via a Secret file + `LIMES_GIT_TOKEN_FILE` or an env `LIMES_GIT_TOKEN` from a Secret
(the K8s console normally gets no provider key, so use the Secret file/env there);
`/config/git.token` beside `provider.key` is the local-bootstrap path (or a custom mount that
also provides `/config/provider.key`). The DB also needs
a local POSIX filesystem (WAL), so it cannot move to an NFS/RWX claim; K8s stays single-node
for the console DB in Phase 1, and multi-node/HA is Phase 3 of ADR 0032. With the DB on the
console's own PVC, the single-node Kustomize install still works unchanged; no extra volume is
needed for it.

The console reports the capability at the authenticated `GET /api/host`:
`{"files": <bool>, "host_bridge": null}` on Kubernetes (and remote consoles); `files` is true
for the socket launcher and for Kubernetes with `LIMES_LAUNCHER_STATE_PVC`; with no claim (the
default `deploy/console.yaml` manifest) it is false, the UI hides the file controls, and
uploads or a create with sources, a repository or a project are refused with 400 and a clear
message instead of writing a seed the Pod cannot see. The legacy local launcher also reports
`files: false` and refuses with 400; the read-only `LIMES_LAUNCHER=none` console keeps its
existing **501** for `POST /api/sessions` (its read-only check runs before JSON parsing, so a
create with sources is 501 there, not 400). Repository/project sessions use the same `files`
capability and the same shared claim. A project's `project.md` is written on the human channel
and reaches the Pod only when the human claim is shared; without it the session still starts
and works, but the agent does not see the file (no separate refusal).

**`host_bridge` is non-null only on a local host entry.** On Linux `limes-console start` and
Windows `tools/limes-launcher up`, the host entry starts the local-only host bridge and passes
`LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` to the console container, so `GET /api/host`
returns `host_bridge: {"url","token"}` (the URL is loopback `http://127.0.0.1:<port>`).
Kubernetes, remote consoles and `serve` without a bridge env always return
`host_bridge: null`; no K8s manifest, Secret, env or volume is added for the bridge (see
[k8s/README.md](../k8s/README.md#local-host-bridge-p2)).
The bridge is **not** a host mount or a live sync: a person picks a local folder on a local
host, its files are copied in as uploads, and results are written back only when the person
saves. Multi-node clusters need an RWX storage class for the claim; the shipped single-node
overlays use hostPath and stay single-node. The console container mounts only `/state`,
`/config`, the runtime socket and the optional MCP registry/secrets — no host workspace or
folder is ever mounted into a session, and there is no live folder sync.

### What is not in P0/P1a/P1b/P2

- **No host mount, live sync or arbitrary path access.** Local folders enter only through the
  local host bridge's native picker as an uploaded snapshot (P2), or as uploaded files / one
  repository clone through the console; the browser cannot name a folder path, and K8s/remote
  consoles have no bridge (`host_bridge: null`). The bridge is local-only and copies in/out —
  there is no mount, live sync, mid-session source change or persisted folder path. See
  [The local host bridge (P2)](#the-local-host-bridge-p2-open-a-folder--save-to-folder) and
  [Limitations](limitations.md#local-host-bridge-p2).
- **No connectors** (P3). Sources accept uploads, one Git repository (`https`/`http`/`file`)
  or a project; **SSH remotes**, other schemes, a Git token in the URL and multi-repository or
  mixed upload+repo sessions are refused.
- **No PR creation, `gh`/provider APIs, GitHub App auth, force push or base-branch selection.**
  Push is a person action to `HEAD:refs/heads/<branch>` (default `limes/<session>`) on the
  session's repo source remote; a zip artifact bundle is future (artifacts download
  individually); `workspace.diff` is the patch export, not `git format-patch`.
- **No live shared project checkout or project snapshot:** a Project is a repo+ref+instructions
  template; every session clones its own seed and copies `project.md`; deleting a project
  leaves existing sessions untouched.
- **No mid-session source changes**, no archive extraction and no multipart parser: files are
  uploaded one by one through the two-step API, and sources are fixed at creation. Human files
  are not sources: they need a running session, cannot overwrite or be deleted in P1a, and do
  not touch the source list or seed.
- **No MCP `record_artifact` call and no automatic curation.** Model-declared artifacts are
  the optional model-written `outputs/artifacts.json` manifest; a tool-call form (or a
  workspace-files MCP capability) remains future. Tool-first sessions cannot read human files,
  `project.md` or sources (five imports, no file read); a shell session reads them through
  `work.execute`.
- **Narrow previews** (text + raster images) and **no automated pruning** of sources,
  artifacts, human files or repo seeds; [limitations](limitations.md) records the full list.


## Console state store: SQLite WAL

Since **2026-12-21** (Phase 1 of [ADR 0032](adr/0032-sqlite-wal-control-plane-store.md)) the
console's structured control-plane facts live in one SQLite database, `<home>/console.db`,
not in JSON/JSONL files:

| data | where |
|---|---|
| launch records, newest launch per session, `request_id` idempotency | `console.db` → `launches` (append-only; `record_json` is the exact record) |
| quota/retention inputs and the stop/launch history | the same `launches` rows |
| console audit (eleven actions: launch/stop/message/`attach`/`artifact_pin`/`artifact_download`/`human_file`/`git_push`/`project_create`/`project_update`/`project_delete`) | `console.db` → `console_audit` (append-only) |
| attached-source, human-file, project and artifact metadata | `console.db` → `file_sessions`, `sources` (Git rows carry `url`/`ref`/`commit`), `projects`, `human_files`, `artifacts` (`from` ∈ `outputs`/`pinned`/`declared`) |
| artifact snapshot bytes | files: `<home>/files/<session>/artifacts/<artifact-id>/<relpath>` |
| human-file bytes | files on the human channel: `<home>/human/<session>/files/<relpath>` (dirs `0755`, files `0644`; readable at `/human/files/…` in the agent even for a different uid; read-only mount; not private/secret) |
| project instructions (P1b) | files on the human channel: `<home>/human/<session>/project.md` (operator-authored; read-only at `/human/project.md` when the human claim is shared; on the human claim on K8s when configured; not a DB blob) |
| repository seed bytes (P1b) | files: `<home>/workspaces/<session>/` including `.git` (not a DB blob; the source row records only URL/ref/resolved commit) |
| tool sedimentation (ADR 0033 Phase 1) | `console.db` → `tools`, `tool_builds`, `capability_grants`, `control_events` (append-only; separate from the eleven `console_audit` actions); artifact bytes/ manifests in files: `<home>/tools/candidates/<tl_id>/` and `<home>/tools/active/<name>/` (the active set is read-only for the operator toolhost) |
| MCP catalogs | files: global `<home>/mcp/catalog.json` and per-session `<home>/mcp/catalogs/<session>.json` (derived; the gateway's per-session lease/policy is authoritative); operator registry and secrets stay separate files |
| everything else | files (see [Data, sessions and stopping](#data-sessions-and-stopping)) |

`console/db` reaches SQLite through `moonbit-community/sqlite3@0.2.5` (Apache-2.0; vendored
SQLite 3.49.1; native+wasm; transitive `moonbitlang/async`, declared 0.22.7 and resolved
0.22.11), statically linked into the console binary. The earlier in-repo SQLite 3.55.0
amalgamation, `native.c` and `LICENSE.sqlite` are gone. `console/db` has no C files or
hand-written SQLite bindings; `ffi.mbt` is a thin helper over `@sqlite3` with only two libc
`extern "C"` calls (`chmod` for the `0600` DB file, no-op on Windows; `rename` for the legacy
`.imported` markers). Static musl builds the 7,454,320-byte binary (`not a dynamic executable`)
with the expected `libffi.a(sqlite3.o): unixDlOpen: Using 'dlopen'…` warning from the
unreachable extension loader (plus the pre-existing MoonBit core warnings). The tradeoffs
(3.49.1 vs 3.55.0, the old compile-time flags, no public `exec`/`last_insert_rowid`) are in
[limitations](limitations.md) and the
[ADR 0032 update](adr/0032-sqlite-wal-control-plane-store.md).

`console.db` is created `0600` under `<home>`; SQLite's `console.db-wal` and `console.db-shm`
live beside it. On every open the console sets `journal_mode=WAL` (verified — if the filesystem
refuses WAL the console fails with a clear error and does not fall back),
`synchronous=FULL`, `foreign_keys=ON`, `busy_timeout=5000` and `wal_autocheckpoint=1000`.
`launches`, `console_audit` and `control_events` have append-only triggers; file-facts rows are
replaced transactionally; `human_files` rows are inserted per attach; project rows are
created/updated/deleted; a Git source row is saved once with the resolved commit; tool
proposals/builds/grants/control events are written transactionally by `console/db` (one live
name, unique `(name, version)`, one live grant per tool, scope/session checks). The schema
version is `PRAGMA user_version = 4`: **v2** added `human_files` and widened `artifacts.from`
to include `declared`; **v3** adds nullable `sources.url/ref/commit`, rebuilds `file_sessions`
to allow mode `repo`, and creates `projects`; **v4** adds `tools`, `tool_builds`,
`capability_grants` and `control_events` (ADR 0033). A v1, v2 or v3 DB migrates on first open
with existing rows preserved (legacy rows get `NULL` Git columns; v3→v4 leaves existing tables
untouched and starts the four tool tables empty); a fresh DB ends at v4; an older console
refuses a v4 DB (no downgrade). `request_id` is not unique (stop copies repeat it; replay uses
the newest row).

### Filesystem and replica requirements

- **Local POSIX filesystem only.** WAL uses shared memory and POSIX locking: the state root
  must be on a local disk (a Docker/Podman host directory, a WSL ext4/Kiri volume, a
  node-local PV). Do **not** put `<home>`/`console.db` on NFS, SMB or a Kubernetes RWX claim.
- **Single console replica.** WAL allows concurrent readers with one writer; two console
  replicas must not share one DB. Multi-node/HA is Phase 3 of ADR 0032 (Postgres), not a WAL
  setup.
- **Kubernetes:** `console.db` (+WAL/SHM) lives on the console's own `/state` PVC
  (`limes-console-state`), not on the shared session-records claim; session Pods never see
  it. K8s stays single-node for the console DB in Phase 1.
- **Windows/Kiri:** the state root must be a WSL ext4/Kiri volume, not a Windows DrvFs bind
  mount (`/mnt/c/...`). Set `--state-dir`/`LIMES_HOME` accordingly; a WAL refusal is a clear
  startup error naming the path.
- **Ownership:** the DB is host-owned and outside the agent's write reach (local `/state` is
  read-only for the agent; on K8s the DB is on the console's own PVC). The console is the only
  DB writer; the toolhost reads only the materialized `<home>/tools/active` directory and never
  reads/writes `console.db`. Session records under `sessions/<id>/` remain files and stay
  model-writable as before. Human-file bytes are on the human channel, which is also mounted
  read-only into the agent (`/human`); `human_files` rows are in `console.db`.

### Legacy files: imported once, then `.imported`

On first open a fresh `console.db` imports the old files in one `BEGIN IMMEDIATE` transaction:
`launches.jsonl`, `console-audit.jsonl`, and `files/<session>/{sources,artifacts}.json`;
torn/malformed entries are skipped like the old readers. On success each consumed file is
best-effort renamed `<name>.imported` (`launches.jsonl.imported`,
`console-audit.jsonl.imported`, `files/<session>/sources.json.imported`,
`files/<session>/artifacts.json.imported`); a rename failure is only a warning. A
`legacy_imported` flag in `console.db` prevents re-import, and `.imported` files are inert.
A fresh DB with no legacy files just sets the flag. New sessions never write
`launches.jsonl`, `console-audit.jsonl`, `files/<session>/sources.json` or `artifacts.json`;
the legacy names are import inputs only. `files/<session>/artifacts/...` snapshot directories
are untouched by the import and are reused by the DB rows. The v1→v2, v2→v3 and v3→v4 schema
migrations do not change the legacy importer: it still imports only `outputs`/`pinned` artifact
rows (a legacy entry claiming `from: "declared"` is skipped as malformed legacy input), never
invents `declared` rows, and gives imported source rows `NULL` Git columns.

If an import fails, the error is returned and the DB stays unmarked so a retry can run;
malformed individual entries are not fatal. There is no automatic downgrade: to roll back,
stop the console, back up `console.db`, restore the pre-migration files (or remove the DB and
rename the `.imported` files back), then run the old binary. Keep the DB and `.imported`
files together until you are satisfied; once you delete the `.imported` files, the DB is the
only copy.

### Backup and restore

`console.db` holds launches, idempotency, audit history, file-fact/human-file metadata, (P1b)
`projects` and Git source rows, and (ADR 0033) the tool/build/grant/control-event rows; back it
up with the rest of the state:

- **Online:** `sqlite3 <home>/console.db ".backup /path/console.db"` or
  `sqlite3 <home>/console.db "VACUUM INTO '/path/console.db'"` (SQLite's backup API; safe while
  the console runs).
- **Offline:** stop the console and copy `console.db` **together with** `console.db-wal` and
  `console.db-shm`; copying only `console.db` while it runs can lose committed transactions.
- **Restore:** with the console stopped, place the backup (and its `-wal`/`-shm` if copied)
  back at `<home>/console.db`; the next start opens it normally. The legacy `.imported` files
  are not needed for a DB restore.
- Also back up the snapshot blobs (`files/<session>/artifacts/`), the tool artifacts
  (`tools/candidates/` + `tools/active/`; the DB rows are the control record, but the toolhost
  serves the materialized active files and there is no automatic rematerialization command),
  the seed (`workspaces/<session>/sources/` for uploads; `workspaces/<session>/` including
  `.git` for a repo), the human channel (`human/<session>/`, including `files/` and
  `project.md`), and, for the session summary views, `sessions/<id>/`. Per-session MCP
  catalogs are derived and regenerate; the operator registry/secrets are separate config files.
  On Kubernetes the DB, snapshots, `tools/` and catalogs are on `limes-console-state`, human
  files/`project.md` are on `limes-human-channels`, and repo seeds/session records are on the
  shared session-records claim; back all three up together. Pushed branches live in the remote
  (not in the backup); `git.token` in the config dir is a separate secret. See
  [operations](operations.md#console-state-store-sqlite-wal).
- The console's own audit rows and launches live in the DB; `console-audit.jsonl` and
  `launches.jsonl` are legacy imports. The MCP registry/catalogs, config/keys, the usage ledger
  and session records are still files; tool artifact bytes stay under `<home>/tools/` while
  tool/build/grant/control-event rows are DB rows (ADR 0032, ADR 0033).

### Troubleshooting `console.db`

- `could not open ...` / WAL refused: the state root is not a local POSIX filesystem (NFS/SMB/
  RWX) or is a Windows DrvFs path. Move `<home>` to a local disk / WSL ext4/Kiri volume; do not
  work around it by disabling WAL.
- `database is locked`: two writers hold the DB (usually a second console replica or an
  external `sqlite3` write). Keep one console replica and use read-only queries/`.backup`;
  `busy_timeout` is 5 s.
- `permission denied` on `console.db` or `-wal`/`-shm`: the console user (root bootstrap
  `0:0`, non-root host uid:gid, or the image uid) must own the state directory and DB files.
- A session's file facts disappeared from the Files view: check `console.db` is the same one
  the console opened (same `LIMES_HOME`) and that its `sources`/`artifacts` rows exist; a
  legacy `sources.json` renamed `.imported` is not read again.
- `console.db` lost or corrupted: stop the console and restore a backup; deleting the DB
  discards launch/idempotency/audit/file-fact/human-file/project/Git-source metadata (it does
  not delete snapshots, human-file bytes, `project.md`, repo seeds or session records). Do not
  start an old file-based binary against DB-only state expecting the old files to be recreated.
- `the database schema version 3 is newer than this console supports (v2)` (an older console
  refusing to open): the DB was migrated by a newer console. There is no automatic downgrade;
  stop the console and restore the pre-upgrade backup if you need the older binary. To upgrade,
  let the v3 console open the v2 (or v1) DB — rows are preserved — after taking a backup.
- **Git source failures.** `git is not available in this console image; repository sources need
  git` (500) means the console image was built without git (the shipped console images carry
  it); an unreadable/empty configured token file or a DB/human-channel failure is also 500.
  `repository URL …` / `ref …` errors are 400 validation (only `https://`, `http://`, `file://`;
  no SSH, no credentials in the URL, no traversal in refs). A clone/auth/remote failure is 400
  with redacted git detail: check the URL, the `git.token`/`LIMES_GIT_TOKEN[_FILE]` resolution
  order, the username (`LIMES_GIT_USERNAME`, default `x-access-token`; `oauth2` for GitLab),
  and that the seed (including `.git`) fits the 128 MiB source cap and the 120 s clone timeout;
  `too large:` (413) means the whole seed exceeded the cap.
- **Git source shows no download button / content is 400:** that is expected — a repository is
  the workspace seed (`/work`), not a downloadable source file; `GET …/sources/{sid}/content`
  returns `source "<sid>" is a git repository, not a downloadable file`.
- **Push failures.** `409` no Git source / running / missing work copy / no changes / remote
  failure: push works only for a finished repo session whose `ephemeral/<session>/work` still
  exists and has commits or staged working-tree changes beyond the source commit; use
  **Push branch** (or `POST /api/sessions/{id}/push`) with a valid branch (default
  `limes/<session>`; an invalid branch is 400). A no-change push creates no remote branch (the
  finished session's empty diff is not a pushable change). Missing `git`, a configured
  token-file error or an internal failure is 500. No force push is possible; the remote is
  the source row's URL
  with the console token resolution; local tests use `file://` and no token. A failed attempt
  after auth/scope is audited as `git_push` false; the token/URL credentials never appear in
  the error.
- **Project errors.** `project "<id>" does not exist` (400) for an unknown project; name 1–100
  bytes/no control, `repo_url` Git-URL rules, `ref` rules, instructions ≤16,384 bytes are 400.
  `project_id` and `sources` are mutually exclusive. Deleting a project leaves existing
  sessions and their `project.md` intact; `project.md` is on the human channel (visible to the
  Pod only when the human claim is shared), never prompt-injected, and only present when the
  project had non-empty instructions.
- Human-file attach fails with `409 human files need a running session`, `409` "already
  exists", `409` count limit, `413` size limit or `400` bad upload: the attach requires a
  running session, a complete non-expired staged upload, a name not already used in that
  session, and room under the shared source limits. On K8s a `501` means the launch record has
  no reachable human claim (`LIMES_LAUNCHER_HUMAN_PVC`); local/socket attach has no human-claim
  check.
- A declared artifact expected from `outputs/artifacts.json` is missing: the session may still
  be running (snapshots happen when it is not), the manifest may be malformed/oversized (it is
  ignored, not an error), the entry may be invalid/duplicate, the path may be missing,
  non-regular, a symlink or outside the workspace, or `outputs/artifacts.json` itself is never
  an artifact. Check the list after the session stops; `outputs/` convention and pin still
  work without the manifest.
- A `human_files` row exists but `/human/files/<name>` is gone: the row is in `console.db` and
  the bytes are on the human channel; restore both together (the human claim on K8s) or the
  record is dangling.

## Tools: Wasm tool artifacts

The console serves Wasm tool artifacts built with `limes-forge` and served by
`limes-toolhost` through the same MCP lease path as external tools. The loop is closed
([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)); Phase 1
model-proposed tool sedimentation ([ADR 0033](adr/0033-model-proposed-tool-sedimentation.md))
adds the **model-proposed path** next to the manual/external one:

- a model in a builder session proposes a tool it built and tested via `limes_control` /
  `tool.propose`; the console validates it, empty-permission pure-compute tools auto-activate
  (`session` scope by default), and anything requesting `fs`/`net`/`env`/`process` stays
  pending until the operator grants capabilities through `/api/tool-proposals`;
- the console owns `console.db` schema v4 (`tools`, `tool_builds`, `capability_grants`,
  `control_events`) and the host-owned `<home>/tools/` artifact store; the operator
  pre-provisions `limes-toolhost serve --tools-dir <home>/tools/active` **once** and it serves
  each active tool at `/mcp/<name>` and hot-reloads, never reading the DB;
- the manual path (`limes-toolhost serve <manifest...>` + `limes-toolhost register` +
  operator registry) remains for external MCP servers and manually served artifacts.

This section is the operator recipe for the containerized local stack. The console never
starts a toolhost.

### 1. Build the images and the tool

The builder image is `limes:code-moonbit`; the toolhost service image is `limes-toolhost:dev`:

```sh
just image-code-moonbit   # limes:code-moonbit: MoonBit + limes-forge + limes-toolhost
just image-toolhost       # limes-toolhost:dev: static limes-toolhost + moonrun, no compiler
```

A session builds and tests a tool only when it runs the builder image with `forge` (and
`shell`) granted. The image is a console launch setting, not a per-session field: configure
the session image as `limes:code-moonbit` (`setup --image limes:code-moonbit`, or
`LIMES_LAUNCHER_IMAGE=limes:code-moonbit` under `serve`), or run the builder session directly
in that environment (for example `LIMES_IMAGE=limes:code-moonbit LIMES_ALLOW_SHELL=1
LIMES_ALLOW_FORGE=1 limes run ...`). The browser's New-session form sends `task`/`model` and,
when the **Run commands** toggle is on, `allow_shell: true` (plus `sources` when files are
attached, see [Files and outputs](#files-and-outputs)); `allow_forge` is still an API-only
field. The capability grants are explicit fields of `POST /api/sessions`:

```sh
curl -sS -X POST "http://127.0.0.1:18991/api/sessions" \
  -H "Authorization: Bearer $LIMES_CONSOLE_TOKEN" -H 'Content-Type: application/json' \
  -d '{"task":"build and test the word_count tool","allow_shell":true,"allow_forge":true}'
```

The model writes `tool.json` + `src/main.mbtx` and runs `limes-forge build <dir>` /
`limes-forge test <dir>`; the artifact is `<dir>/dist/tool.manifest.json`. Both grants default
to false for a console-launched session; with `LIMES_ALLOW_FORGE=0` a direct `limes-forge`
command is refused with a message naming the grant. This is a best-effort grant check, not a
security boundary — the builder image is the real gate. A tool-first session (`allow_shell:
false`, `allow_forge: false`, the defaults) can still run on the same builder-image console;
the grants, not the image, keep it to the `limes-mcp` bridge.

### 2. Model-proposed tools (Phase 1, ADR 0033)

This path uses the console as the control plane and DB writer, and the operator-pre-provisioned
toolhost as a DB-free directory server.

**Propose.** In a builder session (`allow_shell` + `allow_forge`), after `limes-forge build`
and `limes-forge test`, the model calls the console-synthesized MCP server directly through
the normal bridge:

```sh
limes-mcp call limes_control tool.propose '{"manifest_path":"dist/tool.manifest.json"}'
```

The console reads only the session's host-owned work copy
(`<home>/ephemeral/<session>/work/<manifest_path>`), validates against the schema plus digest
and size checks, and copies the artifact to `<home>/tools/candidates/<tl_id>/` (0755 dirs /
0644 files). Limits: manifest ≤ 256 KiB, Wasm 1 B–32 MiB, at most 200 live tools and 64
pending, one live name and one row per `(name, version)`; invalid proposals are not stored and
append a `tool_propose_denied` control event. Anything is rejected clearly, never truncated.

- **Empty-permission pure-compute tools** (`permissions_empty`, using the full manifest
  permission grammar: empty/absent arrays for `fs.read`/`fs.write`,
  `net.dns`/`net.connect`/`net.bind`, `env.from_host`/`env.required_from_host`; an
  empty/absent object for `env.set`; `process.spawn` absent or false; `{}` is empty; any
  non-empty value or unknown key/subkey needs a grant) auto-activate with
  `grant_kind='auto'`. Forge emits the full empty object, so a forge-built pure-compute tool
  auto-activates. Scope is **session** by
  default — only the proposing session's catalog/lease allows it. `LIMES_TOOL_AUTO_GLOBAL=1`
  (or `true`/`yes`/`on`) is the operator policy that pre-authorises such tools as **shared**;
  the model cannot choose or widen scope.
- **Tools requesting any capability** (`fs`/`net`/`env`/`process`) stay `pending` with no
  active directory until the operator grants the requested set in full (Phase 1 does not
  narrow capabilities). Grants, rejections and revocations are operator actions and are
  appended to the append-only `control_events` log (`tool_proposed`, `tool_activated`,
  `tool_granted`, `tool_rejected`, `tool_revoked`, `tool_propose_denied`), separate from the
  eleven `console_audit` actions.

**Review and grant.** The operator reviews and acts in the console's **Proposals** view
(sidebar → **Proposals**, after Tools/Projects; v0.19.1) or with the API and console bearer
token. The view shows each proposal's facts — name/version, status, proposing session,
requested capabilities ("none (pure compute)" when empty), validation presence, times and
active **Served**/**Not served** — and offers **Grant capabilities** (session or shared),
**Reject** (optional reason) and **Revoke**. It does not rank, recommend or auto-grant, and
opening it performs no action; see [ui/README.md](../ui/README.md) and the
[v0.19.1 release notes](releases/v0.19.1.md).

The API remains available for automation; unknown ids are 404, wrong states 409, bad
scope/body 400 and materialize failures 500 (the tool rolls back to pending with no
grant/active directory):

```sh
export CONSOLE=http://127.0.0.1:18991
export TOKEN=...   # LIMES_CONSOLE_TOKEN

curl -sS -H "Authorization: Bearer $TOKEN" "$CONSOLE/api/tool-proposals" | jq .
curl -sS -H "Authorization: Bearer $TOKEN" "$CONSOLE/api/tool-proposals" | jq '
  .tools[] | select(.status=="pending") | {id,name,version,scope,requested_permissions,served}'

# grant capabilities to the proposing session (default) or shared:
curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json'   -d '{"scope":"session"}' "$CONSOLE/api/tool-proposals/<tl_id>/grant"
# or reject a pending proposal / revoke an active tool:
curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json'   -d '{"reason":"not now"}' "$CONSOLE/api/tool-proposals/<tl_id>/reject"
curl -sS -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json'   -d '{}' "$CONSOLE/api/tool-proposals/<tl_id>/revoke"
```

Each tool view is `{id,name,version,description,status,scope,session_id,
requested_permissions,validation,created_at,activated_at,revoked_at,served}` and never
includes filesystem paths, manifest text or secrets. `served` is true only for an active tool
when `LIMES_TOOLHOST_URL` is set. `GET /api/tools` remains the operator-registry view; DB
tools are managed only through `/api/tool-proposals`.

**Serve once.** Run the operator toolhost on `limes-console-net` with the console's active
directory mounted read-only at the same path. It reads only that directory, has no DB,
compiler or key, and scans per request so activation, replacement and revocation are hot:

```sh
export LIMES_HOME="$HOME/.limes"
docker run -d --name limes-toolhost --network limes-console-net   -v "$LIMES_HOME/tools/active:/tools/active:ro" limes-toolhost:dev   serve --tools-dir /tools/active --listen 0.0.0.0:19876
```

Create the toolhost with the active directory already present (or mount a host directory of
that name). Per-tool URLs are `http://limes-toolhost:19876/mcp/<name>`; the catalog server is
`limes_tool_<name>`. Unknown `/mcp/<name>` is 404; invalid/duplicate entries are skipped with
a stderr warning and never crash the server. See [Kubernetes
README](../k8s/README.md#tool-sedimentation-phase-1-adr-0033) for the operator-provisioned
Deployment example that mounts `limes-console-state` read-only at `/tools/active`.

**Wire the console.** Export the tool env before `setup`/`start` (or set it under `serve`/K8s):

```sh
export LIMES_TOOLHOST_URL="http://limes-toolhost:19876"   # active DB tools are listed/callable
export LIMES_TOOL_AUTO_GLOBAL=0                           # 1 = empty-permission tools auto-share
export LIMES_TOOL_PROPOSALS=1                             # default on; 0 disables tool.propose
./build/console/limes-console start --no-open
```

`start` forwards `LIMES_TOOLHOST_URL`, `LIMES_TOOL_AUTO_GLOBAL` and `LIMES_TOOL_PROPOSALS`
into the console container when set. The control server (`limes_control`) is offered only when
`LIMES_TOOL_PROPOSALS` is on **and** the console knows its own internal URL
(`LIMES_LAUNCHER_MCP_INTERNAL_URL`, e.g. `http://limes-console:18991`) and
`LIMES_MCP_INTERNAL_TOKEN` — the same pair the gateway uses for MCP/provider leases. The
gateway adds `x-limes-session-id` only for the `limes_control` lease; the model cannot choose
or spoof the session. With `LIMES_TOOLHOST_URL` unset, active DB tools remain recorded but
`served:false` and are not in any catalog or callable — a fact, not an error. With proposals
disabled, existing active DB tools still serve.

Per-session catalogs are written to `<home>/mcp/catalogs/<session>.json` before a session
launches and rewritten when the effective control changes; the agent's `LIMES_MCP_CATALOG`
points at its own file. `<home>/mcp/catalog.json` stays the global default. Operator registry
entries may not use `limes_control` or `limes_tool_*`; DB tools ignore the registry's
`sessions` allowlist (their own scope governs).

**Operator workflow, once per deployment.** (1) build/test in `limes:code-moonbit`; (2) let the
model propose; (3) grant/reject/revoke via the API; (4) run the `--tools-dir` toolhost once and
set `LIMES_TOOLHOST_URL` (plus optional `LIMES_TOOL_AUTO_GLOBAL`); (5) call through
`limes-mcp`. The operator's grant is about capabilities/safety, not whether the abstraction is
worth keeping. The manual path below stays for external MCP servers and manual artifacts.

### 3. Serve the toolhost on `limes-console-net` (manual path)

Run the operator-managed toolhost as a container on the console's private network, bound to
`0.0.0.0:19876` **inside** that network and reachable only from the gateway:

```sh
docker run -d --name limes-toolhost --network limes-console-net \
  -v "$PWD/artifacts:/artifacts:ro" limes-toolhost:dev \
  serve /artifacts/my-tool/dist/tool.manifest.json --listen 0.0.0.0:19876
#   -> register http://limes-toolhost:19876/mcp
```

A container on a private network must bind `0.0.0.0:<port>` inside it and must not publish the
port publicly; `serve` executes artifacts. `LIMES_TOOLHOST_STATE` persists idempotency records
across restarts; mount a writable path when that matters. A host toolhost bound to
`127.0.0.1` is not reachable from a gateway container; the legacy host/Compose shapes are the
only place a loopback toolhost works. Kubernetes uses a Service/Pod name instead.

### 4. Register the artifact (manual path)

`limes-toolhost register` validates the manifest and entry digest, writes the server entry and
merges the allowlist; running it again is idempotent:

```sh
export REGISTRY="$HOME/.config/limes/mcp/registry.json"   # operator-owned, outside LIMES_HOME
export TOOLHOST_URL="http://limes-toolhost:19876/mcp"     # as the gateway reaches it

build/toolhost/limes-toolhost register /path/to/my-tool/dist/tool.manifest.json \
  --registry "$REGISTRY" \
  --url "$TOOLHOST_URL" \
  --server my_tool \
  --session session-b \
  --visibility session
```

- `--session ID` may be repeated; it adds the server to that session's `sessions` allowlist.
  `--visibility shared` (the default for a new entry) means no `sessions` entry allows every
  session; `--visibility session` requires an explicit entry. Updating an existing artifact
  keeps its current visibility unless `--visibility` is given.
- `--url` is required when creating an entry and optional when updating an existing one (the
  old URL is kept). `--server` names the entry (default: the existing server for that artifact,
  else the artifact name); when updating, an explicit `--server` must match the existing
  entry's name. The entry's `credential` defaults to the server name; a toolhost entry is
  public (`auth_header: ""`), so no credential file is read.
- `--print` prints the resulting server entry and writes nothing; use it to inspect before
  writing. A tampered or missing Wasm entry is refused, never registered.
- One artifact per server entry; a server-name collision with another artifact, or a duplicate
  artifact name, is an error. Other entries, sessions and unknown top-level keys are preserved.

The registry entry looks like the example in [mcp.md](mcp.md#artifact-metadata-and-get-apitools);
`limes-toolhost register` writes the `servers` entry and `sessions` allowlist for you. It is a
helper over the same file the console owns, not a second registry.

### 5. Start the console with MCP wired

The host bootstrap mounts the registry and secrets directory into the console container and
wires the internal URL/token itself; the operator exports the two host paths (both **outside
`LIMES_HOME`**) and runs `setup` / `start`:

```sh
export LIMES_HOME="$HOME/.limes"
export LIMES_MCP_CONFIG_FILE="$REGISTRY"
export LIMES_MCP_SECRETS_DIR="$HOME/.config/limes/mcp-secrets" # outside LIMES_HOME; may be empty for public toolhosts

./build/console/limes-console setup --runtime docker --image limes:dev --console-image limes-console:dev
./build/console/limes-console start --no-open
```

`start` mounts `LIMES_MCP_CONFIG_FILE` read-only at `/mcp/registry.json`,
`LIMES_MCP_SECRETS_DIR` at `/mcp/secrets`, passes
`LIMES_LAUNCHER_MCP_INTERNAL_URL=http://limes-console:18991` and a fresh
`LIMES_MCP_INTERNAL_TOKEN`, forwards `LIMES_TOOLHOST_URL`, `LIMES_TOOL_AUTO_GLOBAL` and
`LIMES_TOOL_PROPOSALS` when set, and keeps the session network `limes-console-net`. The
console merges the operator registry (when present) with active DB tools and `limes_control`,
writes `<home>/mcp/catalog.json` plus the per-session
`<home>/mcp/catalogs/<session>.json`, and the launcher points the agent's
`LIMES_MCP_CATALOG` at its own per-session file; the gateway leases
`LIMES_CONSOLE_INTERNAL_URL` / `LIMES_CONSOLE_INTERNAL_TOKEN` and
`LIMES_MCP_SESSION_TOKEN` (and gets no `LIMES_API_KEY` while leasing), and the agent gets
`LIMES_MCP_SESSION_TOKEN`, `LIMES_ALLOW_SHELL`, `LIMES_ALLOW_FORGE` and `LIMES_TOOL_GRANTS`
for that session's grants. A missing or invalid registry at startup leaves operator/external
MCP servers empty with a warning (a later valid file is picked up on the next MCP-touching
request); env-governed DB tools and `limes_control` still follow `LIMES_TOOLHOST_URL`,
`LIMES_TOOL_PROPOSALS` and the self URL/token pair: proposals on + self URL make
`limes_control` appear in the catalogs; the gateway lease that calls it needs
`LIMES_MCP_INTERNAL_TOKEN` as well.

Under `serve` (a hand-run console container or Kubernetes) the same variables configure
it: `LIMES_MCP_CONFIG_FILE`, `LIMES_MCP_SECRETS_DIR`, `LIMES_MCP_INTERNAL_TOKEN`,
`LIMES_LAUNCHER_MCP_INTERNAL_URL`, `LIMES_TOOLHOST_URL`, `LIMES_TOOL_AUTO_GLOBAL` and
`LIMES_TOOL_PROPOSALS` (set by the manifest/compose environment rather than the bootstrap).
Keep `LIMES_MCP_CONFIG_FILE` and `LIMES_MCP_SECRETS_DIR` outside `LIMES_HOME`: the state home
is visible to session state binds, while the config dir is the console container's read-only
mount. The operator registry is optional for DB tools and `limes_control`; it is still needed
for external MCP servers and manually registered artifacts.

### 6. Hot-add and reuse

While the console is running, **model-proposed tools** hot-reload without a restart: a
proposal, grant, reject or revoke updates `console.db`, materializes/removes
`<home>/tools/active/<name>/` and rewrites the catalogs; the `--tools-dir` toolhost scans per
request, so an active tool appears/disappears on the next call. No toolhost restart or registry
edit is needed. **Manual artifacts** still hot-add: register or update one (step 4); the next
MCP-touching request — `GET /api/tools`, `/internal/mcp/lease` or `/internal/mcp/policy`, or
`POST /api/sessions` before the launch — notices the registry file changed on disk, re-reads
and validates it, replaces the in-memory state and rewrites the catalogs. No console restart is
needed; the toolhost process must be running and serving the manifest. A malformed or invalid
edit (including a reserved `limes_control`/`limes_tool_*` name) keeps the last good state and
leaves the catalogs byte-identical, logs a warning, and the same broken text is not re-parsed
on every request; a later valid edit recovers. A registry that was missing or invalid at
startup is likewise picked up once it becomes valid. This means a typo cannot silently disable
the tools that already worked.

A tool-first session (`allow_shell: false`, `allow_forge: false`) reaches the tool through the
constrained bridge:

```sh
limes-mcp list
limes-mcp describe my_tool my_tool
limes-mcp call my_tool my_tool '{"text":"x"}'
```

The call appears in the gateway ledger as `mcp:my_tool/my_tool`; the result is ordinary
untrusted tool output in the transcript. Arbitrary commands are refused by the tool-first
policy, and a call is one shell + CLI round trip (there is no typed `tools` import: ADR 0029).

**Limits and safety.** The console does not start or stop the toolhost; the operator
pre-provisions it once ([ADR 0018](adr/0018-toolhost-lifecycle.md), [ADR 0033](adr/0033-model-proposed-tool-sedimentation.md)).
It reads only the materialized `<home>/tools/active` directory, never `console.db`, and holds
no DB, compiler or key; the console is the only DB writer. `limes:code-moonbit` is the only
builder image; the default `limes:dev` session has no forge or MoonBit toolchain. Keep
`LIMES_MCP_CONFIG_FILE` and `LIMES_MCP_SECRETS_DIR` **outside `LIMES_HOME`** and never publish
the toolhost on a public interface — it executes artifacts. Proposal quotas (200 live, 64
pending), manifest/Wasm size limits and digest validation reject clearly and never truncate;
invalid proposals are not stored. The **Proposals** view is the UI for DB tools (the API
`/api/tool-proposals` stays available); there is no registry UI — manual/external tools are
edited in the registry + `register`. No marketplace/OCI publication. Back up `<home>/tools/` (candidates + active) with `console.db`;
per-session catalogs are derived. A structurally separated sandbox still cannot reach the
gateway, so networked MCP in that mode waits for the broker in
[limitations](limitations.md).

**Freehand check (Phase 1).** The model decides whether an implementation is worth keeping,
what to propose, which tools to call and whether to retry after a rejection. The environment
supplies facts and bounds — validation results, quota/capability denials, pending/granted/
"not served" states — not hidden prompt policy. Capability authority stays with the operator:
the operator grants/denies/revokes and sets auto scope; pure-compute is pre-authorised only by
explicit operator policy (`LIMES_TOOL_AUTO_GLOBAL`, default off); the operator's action is not
a judgment that the abstraction is good. No automatic capture of successful commands, no
capability-gap counter, no `reusable` flag on ordinary calls, no host-side auto-proposal, no
auto-deopt, executor routing or workspace tools. See
[ADR 0033 §Freehand check](adr/0033-model-proposed-tool-sedimentation.md#freehand-check).

## `serve` and the environment-driven console

`serve` (or no command) is the console without `config.json`: the environment is the
configuration. This is the console image's entrypoint (what `start` runs inside the container)
and how the Kubernetes Deployment is configured.

- **Authentication** is one shared bearer token: `serve` requires `LIMES_CONSOLE_TOKEN` at
  startup and refuses to start without one. `LIMES_CONSOLE_TOKEN_USER` (default `operator`)
  labels the operator in owner and audit fields. Only those two variables configure
  authentication; removed authentication variables are ignored. There is no per-user identity,
  alternate authentication mode or administrator-only endpoint: the token holder sees every
  session under the home and may call retention report/prune.
- **`LIMES_CONSOLE_LISTEN`** defaults to `127.0.0.1:18991`; the container sets
  `0.0.0.0:18991` because its port is published through the network. The console has no TLS; it
  is meant for loopback or a private network/TLS-terminating proxy. A non-loopback listener
  prints a warning.
- **`LIMES_HOME`**, **`LIMES_UI_DIST`** and the launcher variables configure state and
  launching: `LIMES_LAUNCHER=none|socket|k8s` (`none` default, read-only; legacy
  `local|kiri|docker|podman` aliases remain), `LIMES_LAUNCHER_PROFILE`,
  `LIMES_LAUNCHER_SOCKET`, `LIMES_LAUNCHER_HOST_HOME`, `LIMES_LAUNCHER_NETWORK`,
  `LIMES_LAUNCHER_MCP_INTERNAL_URL`, `LIMES_MCP_INTERNAL_TOKEN`, `LIMES_LAUNCHER_CMD`,
  `LIMES_LAUNCHER_IMAGE`, `LIMES_PROVIDER_KEY_FILE`, `LIMES_LAUNCHER_KEY_SECRET` (K8s),
  `LIMES_LAUNCHER_NAMESPACE`, the PVC/ConfigMap/API variables, and the runtime knobs
  `LIMES_LAUNCHER_USER` (default `1000:1000`), `LIMES_LAUNCHER_SELINUX` (`auto|on|off`) and
  `LIMES_LAUNCHER_PULL` (`auto|always|never`). The file-I/O limits
  (`LIMES_MAX_UPLOAD_BYTES`, `LIMES_MAX_SESSION_SOURCE_BYTES`, `LIMES_MAX_SOURCES`,
  `LIMES_MAX_ARTIFACT_BYTES`, `LIMES_MAX_ARTIFACTS`, `LIMES_UPLOAD_TTL_SECONDS`,
  `LIMES_MAX_PREVIEW_BYTES`, `LIMES_MAX_TREE_ENTRIES`, `LIMES_MAX_TREE_DEPTH`) are read from
  the same environment by `FileLimits`; `GET /api/host` reports the `files` capability (`true`
  for the socket launcher, or Kubernetes with `LIMES_LAUNCHER_STATE_PVC`; false otherwise) with
  `host_bridge: null`. **Host bridge env (P2):** `LIMES_HOST_BRIDGE_URL` and
  `LIMES_HOST_BRIDGE_TOKEN` (both or neither; URL must be loopback, token 64 hex) turn the
  bridge capability on for this console, and `GET /api/host` then reports the
  `host_bridge: {"url","token"}` object; `start`/`up` set them only when the local bridge came
  up. K8s and a hand-run `serve` without them stay `null`; no other route exposes them. P1b
  Git tokens are separate from the provider/MCP secrets:
  `LIMES_GIT_TOKEN` / `LIMES_GIT_TOKEN_FILE` (and `LIMES_GIT_USERNAME`, default
  `x-access-token`) are read from the **console/launcher** environment, with
  `<config>/git.token` (sibling of `provider.key`) as the local default when
  `LIMES_PROVIDER_KEY_FILE` is set. `start` mounts the config dir at `/config` and forwards
  none of those three variables; use `/config/git.token` (default username) on the local
  bootstrap, and `serve`/K8s env for a custom username or the env/file forms. They never enter
  the provider-key or session env.
- **Operator label, quotas, retention and audit** are environment-driven:
  `LIMES_CONSOLE_TOKEN_USER` (default `operator`), `LIMES_MAX_SESSIONS_PER_OWNER`,
  `LIMES_MAX_SPEND_USD_PER_OWNER`, `LIMES_RETENTION_DAYS` and `LIMES_AUDIT_FILE`. `start`
  forwards the first four to the console container (plus the nine file-I/O limit variables
  when set on the host) and fixes `LIMES_AUDIT_FILE=/state/audit/usage.jsonl` (a host value is
  ignored); a hand-run `serve` container and K8s honour the env's `LIMES_AUDIT_FILE` directly.
  Quotas apply to the operator label; retention report/prune are available to the
  authenticated token holder and prune only `ephemeral/` (sources and artifact snapshots are
  not pruned). The API contract is [the console](../console/README.md); the K8s manifest and
  Secret setup are in [deploying](deploy.md#the-console-optional) and
  [console on kiri](kiri-console-deploy.md).

`setup`/`start`/`down` configure a **single-host** runtime only. Kubernetes remains the
env-driven `serve` path with `deploy/console.yaml` and `LIMES_LAUNCHER=k8s`.

## Legacy: host-CLI launcher and host-run `serve`

The legacy host-CLI launcher (`LIMES_LAUNCHER=local|kiri|docker|podman`) and a host-run
`limes-console serve` still exist for compatibility and tests, but they are **not a deployment
shape**:

- The legacy local backend starts the same two containers through the `kiri`/`docker`/`podman`
  CLI on host paths. It shares a PID namespace with the host, so its soft stop uses
  `host.pid` + `SIGUSR1`; it puts session containers on the runtime's default network (not
  `limes-console-net`), so a gateway cannot reach a toolhost by service name unless you expose
  it on a host address the container can reach.
- The environment-driven `serve` mode still works on a host for a read-only/loopback console
  or for legacy local launches; `start` no longer serves on the host at all.
- The usage-ledger and ownership rules are the same as the socket path; see above.
- Existing `config.json` files keep working; `setup` rewrites them with `console_image` and
  `socket`. The `kiri-socket` launcher name remains accepted as an alias for `socket`.

## Data, sessions and stopping

Under the state home:

| path | written by | purpose |
|---|---|---|
| `host-bridge.json` | the host entry (`start`/`up` startup; `down` removes it) | local host bridge pid/state (P2): `{pid,url,origins,started_at}`, `0600`; never the token, no folder path or grant; the bridge's grants live in its memory only |
| `sessions/<id>/` | the host (`limes run` / a launcher) | the session record: `meta.json`, `memory/transcript.json`, `human/inbox.jsonl`, `log/tasks/index.jsonl`, `exec.jsonl`, `host.pid`, `.lock` (model-writable as before; no file facts) |
| `console.db` (+ `-wal`, `-shm`) | the console's `console/db` package (host-owned, `0600`) | SQLite WAL control-plane store (schema v4): `launches` (append-only), `console_audit` (append-only), `file_sessions` (`files`/`empty`/`repo`), `sources` (upload rows; Git rows with `url`/`ref`/`commit`), `projects`, `artifacts` (`from` may be `declared`), `human_files` metadata, `tools`/`tool_builds`/`capability_grants`/append-only `control_events`; the agent can read it read-only on the local `/state` bind, never write it, and cannot see it on K8s; no Git token |
| `files/<session>/` | the console's launcher (host-owned) | artifact snapshot blobs at `artifacts/<artifact-id>/<relpath>` (plus any legacy `.imported` markers); the agent can read it read-only on the local `/state` bind (not on the K8s shared claim) and never write it |
| `tools/candidates/<tl_id>/`, `tools/active/<name>/` | the console's launcher (`tools.mbt`, host-owned, 0755/0644) | proposed tool manifest+entry and the materialized active set; `active/` is read-only for the operator toolhost and removed on revoke; the agent cannot write `<home>/tools/` |
| `ephemeral/<id>/` | the host (ephemeral runs) | disposable workspace copies and `workspace.diff`; the only thing retention prunes |
| `uploads/<upload-id>/` | the console's launcher | staged upload bytes (`blob`) and `meta.json` while a person composes a session; TTL-swept, never a source until create |
| `human/<session>/inbox.jsonl` | the console or `limes say` | the human channel for a launched session (messages); read-only at `/human/inbox.jsonl` in the agent |
| `human/<session>/files/<relpath>` | the console (P1a human-file attach) | human files attached to a running session (`0755` dirs, `0644` files so a different-uid agent can read them; not private/secret); read-only at `/human/files/<relpath>` in the agent; on K8s on the human claim, not the console state PVC; no delete in P1a |
| `human/<session>/project.md` | the console's launcher (P1b project session) | operator-authored project instructions, verbatim (`0644` in `0755` dirs); read-only at `/human/project.md` in the agent when the human claim is shared; read by the model only if it chooses; on K8s written on the human claim when configured (else on the console state root, not visible to the Pod) |
| `workspaces/<session>/` | the console's launcher | the read-only workspace seed for a session the console started; upload sources are materialized under `sources/` before launch; a repo session clones the repository (including `.git`) at the seed root |
| `<config>/git.token` | the operator (outside `<home>`) | P1b Git over HTTPS token (`0600`, beside `provider.key`); read only by the console/launcher, never in argv/logs/DB/sources/agent env; optional when the repo is public |
| `launches.jsonl` / `console-audit.jsonl` | legacy only | old append logs; imported once into `console.db` (`launches` / `console_audit`) on first open and renamed `.imported`; no longer written or read as the live store |
| `*.imported` (e.g. `launches.jsonl.imported`, `files/<session>/sources.json.imported`) | the legacy importer | inert copies of consumed legacy files; safe to archive/delete once the DB is verified |
| `audit/usage.jsonl` | the gateway | the hash-chained spend ledger; `start` fixes the audit path under `/state` so every socket launch mounts `<home>/audit` at `/audit` in the gateway only; `serve`/legacy launches can name another file with `LIMES_AUDIT_FILE` |
| `mcp/catalog.json`, `mcp/catalogs/<session>.json` | the console | global and per-session catalogs derived from the merged effective control (operator registry + active DB tools + `limes_control`); rewritten on registry reload and tool control changes. The launcher points each agent at `/state/mcp/catalogs/<session>.json`; the global file stays the default/discovery file |

A console-started session is still an ordinary session directory plus a launch record. The
browser and API can:

- **start** a session (`POST /api/sessions`) through the launcher — 501 when
  `LIMES_LAUNCHER=none`;
- **soft-stop** a socket session (`POST /api/sessions/{id}/stop`) through the Engine API kill
  (`SIGUSR1` to the agent container); 409 when the agent container is not running or no live
  session exists; 501 for Kubernetes Pods; the legacy host-CLI `local` backend uses `host.pid`
  + `SIGUSR1`;
- **delete/stop** a session (`DELETE /api/sessions/{id}`), which removes the containers or Pod
  the console started (checking the runtime labels and container ownership before removing)
  and keeps the session record; a local gateway container can outlive its agent until this
  stop;
- **message** a session through its read-only human channel; for a finished socket session a
  message replaces the exited containers and resumes the same session;
- **attach human files** to a running session on the human channel (`POST /api/uploads` →
  `PUT …/content` → `POST /api/sessions/{id}/human-files`, or **Attach file** in the composer)
  and list them at `GET /api/sessions/{id}/human-files`; attaching sends no message and never
  changes sources or the workspace copy ([Human files](#human-files-in-a-running-session-humanfiles));
- **prune** only `ephemeral/` when retention is enabled: `GET /api/retention` reports
  candidates and `POST /api/retention/prune` runs the sweep. Both are available to the
  authenticated token holder; there is no administrator-only gate. The `sources`/`artifacts`
  rows in `console.db` and the snapshot blobs under `files/` are not pruned by retention;
  upload staging is removed by the upload TTL sweep ([Files and outputs](#files-and-outputs)).
- **attach files** to a new session (`POST /api/uploads` → `PUT …/content` → `POST
  /api/sessions` with `sources` and `allow_shell: true`) and read them back through the
  Sources / Workspace / Outputs / Diff views and routes; keep deliverables via `outputs/`,
  Keep as output (pin), or the model-declared `outputs/artifacts.json` manifest; see
  [Files and outputs](#files-and-outputs).
- **create from a repository or project** (`sources:[{kind:"git",url,ref?}]` or
  `{project_id}`, with `allow_shell: true`), manage **Projects** at `/api/projects`, export the
  diff with `GET /api/sessions/{id}/export/patch`, and **push a branch** as a person with
  `POST /api/sessions/{id}/push {branch?}` (default `limes/<session>`, no force); see
  [Repository sources](#repository-sources-git-p1b), [Projects](#projects) and
  [Export and push](#export-a-patch-and-push-a-branch).

`limes watch` / `say` / `stop` remain the terminal door and need no console. The session
files have two readers — Rust `limes-session` for the CLI and `limes watch`, and MoonBit
`console/session` for the console — pinned against each other by shared fixtures and the
golden harness; see [limitations](limitations.md).

## Security notes

- **Provider-key boundary.** The console's `config.json` and argv never contain the provider
  key. `setup` reads the key once (from `--key-file` or `LIMES_API_KEY`) and writes only
  `provider.key`. The console's provider control plane reads that file (or
  `LIMES_PROVIDER_CONFIG_FILE` + `LIMES_PROVIDER_SECRETS_DIR`) and serves one short-lived
  provider lease to the session gateway, which injects it and keeps it only in memory; the
  agent container's argv and environment never contain it. When the console-internal URL/token
  is not configured, the legacy local launcher falls back to passing the key by
  environment-variable name (`-e LIMES_API_KEY`) to the gateway only. For Kubernetes, the
  legacy `LIMES_LAUNCHER_KEY_SECRET` path names a `secretKeyRef` the console does not read,
  while the console-managed path uses the provider registry and lease (ADR 0016). The console
  never prints the key or the lease; the local audit mount gives the gateway only the ledger's
  directory at `/audit` and `LIMES_AUDIT_FILE` (fixed under `/state` by `start`); the agent
  gets neither. Inside `LIMES_HOME`
  only `<home>/audit` and its subdirectories may be mounted; the home itself, its ancestors
  and every other in-home location are refused, while a directory outside the home is
  allowed.
- **The console container is root-equivalent.** It mounts the Docker-compatible runtime socket
  and can create or remove containers with host-level authority, so the console token is a
  root-equivalent bearer credential. Its token is in the container's environment
  (`docker inspect` shows it to anyone who can read the socket), and there is no TLS in the
  console process. Keep the published port on loopback and put a TLS proxy in front of a
  shared deployment. **Kiri is root-equivalent** too: a "container" launched by Kiri is not a
  strong security boundary. Its 0.3.3 launcher profile passes `--user <LIMES_LAUNCHER_USER>`
  (default `1000:1000`; `0:0` runs the agent as root), and a root bootstrap hands the writable
  directories to the container users, but that only chooses the uid inside the container.
  **Treat agents launched through Kiri as downweighted**: give them a disposable workspace, no
  host secrets, and a provider key limited to what the experiment needs. Docker and Podman add
  user mapping and `keep-id`; none of these is a substitute for the gateway boundary.
- **The token is printed once and not persisted by the console.** It is the single shared
  credential for the console: there are no per-user accounts or roles, and anyone holding it
  can read every session under the home, start or stop sessions, and run retention. The host
  entry prints it once (the console container receives it in its environment; restarting
  `start` rotates it). If you lose it, restart. In a shared terminal or CI log, treat the
  captured stdout as a secret.
- **No TLS in the process.** The default listener is loopback; a reachable listener warns.
  Put a TLS proxy in front of a network deployment, and expose the console only to people you
  would give the shared token.
- **MCP secrets stay outside the state home.** The registry file and secrets directory are
  mounted read-only at `/config` in the console container; they must not live under
  `LIMES_HOME`. The toolhost is on the private network and never published publicly.
- **Git token boundary (P1b).** The Git token is console-side and separate from the provider
  key: it is resolved from `LIMES_GIT_TOKEN`, `LIMES_GIT_TOKEN_FILE`, or the config-dir
  `git.token` (normally `/config/git.token`, `0600`) and is passed only into the `git` child
  environment (never argv, logs, `console.db`, source rows, launch records, the gateway or the
  agent; errors redact it). `LIMES_GIT_TOKEN`/`LIMES_GIT_TOKEN_FILE` are filtered out of every
  session child env. Repository URLs are sanitized/validated and must not carry credentials;
  SSH keys are not in the image. The console image carries `git` as a control-plane
  dependency, so the console container already has host-level authority. Push is a person
  action: the model cannot push, and there is no force push or PR creation. **Project
  instructions** are an operator-authored file written to `/human/project.md` (read-only to the
  agent when the human claim is shared), not prompt injection and not a host policy; the model
  decides whether to read it.
- **Source and security gates.** `scripts/check-console-security.sh` (wired into
  `just check`) enforces that only `console/launcher` and `console/src` name a provider key
  or spawn processes, only allow-listed modules write files, and MoonBack is imported only by
  `console/server`. The API's own tests, the black-box harness and the CI container smoke
  cover auth-before-404, constant-time token comparison, the allow-listed writes and
  no-key-in-agent behaviour.
- **Agent downweighting is part of the deployment, not a console switch.** The console's
  owner-attributed quotas and audit trail are guardrails for the operator; they do not isolate
  a hostile agent from the host. See [limitations](limitations.md) and
  [ADR 0005](adr/0005-security-posture.md).

## Runtime profiles and notes

The socket launcher profiles are selected by `LIMES_LAUNCHER_PROFILE=kiri|docker|podman` (from
`config.json`'s `runtime` on the local bootstrap). The legacy host-CLI profiles use the same
names.

| runtime | probe | profile notes |
|---|---|---|
| **Kiri** (socket default / primary) | `kiri version`; `kiri info`, falling back to `kiri engine status`; `kiri image inspect` | `kiri run -d --user <LIMES_LAUNCHER_USER> …`, `--cap-drop=ALL`, `--security-opt no-new-privileges:true`, `--pids-limit=256`, `--memory=1g`, `--cpus=1`, `--read-only`, `/tmp` tmpfs; no `--userns=keep-id`. Root-equivalent runtime; validated against Kiri 0.3.3 on AlmaLinux 9 (`--user 1000:1000` and `0:0`). On Linux it needs an explicit socket; Windows/Kiri uses `limes-launcher`. |
| **Docker** (fallback) | `docker version`, `docker info`, `docker image inspect` | Agent as `LIMES_LAUNCHER_USER` (default `1000:1000`; host directories must be usable by that uid or mapped); no `--userns=keep-id`. |
| **Podman** (supported) | `podman version`, `podman info`, `podman image inspect` | `--userns=keep-id`; SELinux `:z` on Linux. Rootless keep-id maps the invoking host user; state/workspace ownership needs a matching uid mapping. `LIMES_LAUNCHER_SELINUX` (`auto` = `:z` for Podman on Linux; for Docker/Kiri only when the host reports SELinux) and `LIMES_LAUNCHER_PULL` tune labelling and image policy. |
| **Kubernetes** (advanced) | env-driven only | `deploy/console.yaml` runs `limes-console:dev` with `LIMES_LAUNCHER=k8s` and creates a Pod per session with `kubectl`. Not configured by `setup`/`start`. Soft stop is 501; delete the Pod instead. |

All profiles mount the workspace read-only as a seed, mount the session's own state directory
writable under `/state/sessions/<id>`, mount the per-session human directory read-only at
`/human`, and put the gateway in the agent's network namespace
(`--network=container:<agent>`). Every socket launch also mounts the audit ledger's directory
read-write at `/audit` in the **gateway container only**; the agent gets neither that mount
nor `LIMES_AUDIT_FILE`. The agent talks only to the loopback gateway, and the gateway reaches
the console and toolhost on `limes-console-net`. Images must be present locally, or `setup`
can pull them; the runtime's own image policy applies to launches
(`LIMES_LAUNCHER_PULL=auto|always|never`).

## Testing the console

```sh
just moon-check             # type-check the six-module MoonBit workspace
just moon-test              # kernel, gateway, UI and console package tests
just console-test           # console packages' tests only
just moon-console-smoke     # loopback smoke: fail-closed, port 0, auth-before-404, static, body limit, SIGTERM
just moon-console-golden    # 43-case black-box contract against committed golden transcripts
just bridge-test            # P2: built Linux bridge binary E2E with a scripted picker (part of just check)
just ui-test                # jsdom wire test, including Open a folder / Save to folder
```

The black-box harness lives in [`console/tests/`](../console/tests/) and drives the real
binary over loopback with fake runtimes. `just moon-console-golden` — run by CI and release
alongside `just moon-console-smoke`, but not inside `just check` — compares the MoonBit binary
with the 43-entry golden store in `console/tests/golden/`: 18 transcripts captured from the
Rust console before it was removed, plus 25 recorded from the candidate — the eight earlier
candidate cases (`startup/startup_fail_closed` after the single-operator change, the three
`local_create*` launcher cases after the local-audit/Kiri `--user` change, the two `tools_*`
cases for the tool-artifact metadata, `launcher/local_create_idempotent` for the
control-plane `request_id`, and `write/messages_idempotent` for the human-channel
`request_id`) and the 17 re-recorded on 2026-12-21 for the DB-backed store and `console.db`
error text (`read/sessions_launch_only_list`, `write/messages_write`, `write/messages_limits`,
`write/stop_soft`, the five remaining launcher cases and the eight `k8s/*` cases). The
manifest records each case's `recordedFrom` provenance; `console/tests/run.sh` defaults to that golden mode when no
oracle binary is present. New or intentionally changed cases are recorded from the candidate
with `--record-golden --case/--group`
([ADR 0024](adr/0024-candidate-recorded-goldens.md)); the oracle modes (`--oracle-bin`,
`--write-golden`, `--oracle-only`) remain for an externally supplied Rust console binary.
`--strict-runtime-protocol` makes runtime-protocol diffs fatal; they are advisory by default
because the launcher performs the inspect/pull preflight. See the
[harness README](../console/tests/README.md) for options, exit codes and coverage.

The socket launcher, the soft-stop `kill?signal=SIGUSR1` request, the `stop_command`
capability and the `setup`/`start`/`down` container argv/env/mounts/user rules are covered by
the console package tests with a fake runtime runner and fake Engine exchange. **P2** is
covered by `console/src` bridge/picker/walk/grant/start/down tests (in-process loopback
protocol with fake picker dirs), `console/core` config/redaction and `console/server`
`/api/host` tests, the Node `bridge.test.mjs` + launcher entry tests, the Linux binary E2E
`just bridge-test` (`tests/host_bridge_tests.sh`, scripted `LIMES_HOST_BRIDGE_PICKER`, in
`just check`), and the UI js/wire flows. The **containerized end-to-end smoke** is
`just console-container-test` (`tests/console_container_tests.sh`): Docker/CI-only (needs
Docker; not in `just check`; skips cleanly when Docker or the images are missing). It runs
`setup` + `start --detach` on a temp home/config, checks the console container's labels,
network, env and mounts, calls `/api/health` and `/api/tools`, checks the P2 host bridge
(`host_bridge` non-null on local `start`, bridge `/health`, state file `0600`, `down` stops it
and removes the state; `host_bridge: null` where no bridge), creates a session and inspects
the agent/gateway pair on `limes-console-net`, deletes it, and runs `down`. Its **files phase**
(ADR 0031) uploads a file and a nested name, creates a shell session with `sources` from a
mock LLM that writes `outputs/report.md`, checks `GET /api/host`, the sources/workspace/diff
views, the lazy `outputs/` artifact, a pinned workspace file, preview content type, a
traversal refusal and that a tool-first session with sources is refused; it cleans up its
containers. Soft stop is
exercised there with a mock LLM on the host (command exit 130 + `stopped_early`); CI sets
`CONSOLE_CONTAINER_TESTS_REQUIRE=1` so an unreachable mock fails rather than skips, while a
local run without one reports the skipped phase (the request itself stays covered by unit
tests; see [verification](verification.md)). The file store, upload/source/artifact routes,
previews, traversal and K8s manifest shapes are covered offline by the console package tests;
a live Docker/Podman/Kubernetes file run is not recorded yet.

## Troubleshooting

| symptom | what it means / what to do |
|---|---|
| `the config directory … is the same directory` / `is inside the console home` / `the provider key file … is inside the console home` / `the console home … is inside the config directory` | The config dir and key must live outside `LIMES_HOME`, and the home must not sit under the config dir. Move one (for example keep the default `~/.config/limes` and `~/.limes`) or set `--config-dir`. |
| `no config.json at …` (the error says to run `limes-console setup` first) | `start`/`down` need a config written by `setup` in the same config dir (`--config-dir` / `LIMES_CONSOLE_CONFIG_DIR`). |
| `no provider key` / empty key | Run `setup` with `--key-file FILE` or a non-empty `LIMES_API_KEY`, or place `provider.key` in the config dir. For `serve`, set `LIMES_PROVIDER_KEY_FILE` or `LIMES_LAUNCHER_KEY_SECRET` (K8s). |
| `could not run "kiri"` / `probe timed out after 10000ms` / `engine is not ready` | The runtime is not on `PATH`, or its engine/VM is not running. Start it, or pass `--runtime` to setup. A probe is bounded at 10 s. |
| `Kiri on Linux needs a Docker-compatible socket …` | Kiri on Linux has no fixed socket path. Pass `--socket PATH` or set `LIMES_CONSOLE_SOCKET` (or choose `--runtime docker`/`podman`). On Windows/Kiri use `tools/limes-launcher`. |
| `runtime socket "…" does not exist` | The daemon is not running or `config.json`'s `socket` is stale. Start the runtime, or rerun `limes-console setup --socket PATH` (or set `LIMES_CONSOLE_SOCKET`). |
| `image "limes:dev" is not present` / console image missing | Build the session image with `just image`, the console image with `just console-image`, or rerun `setup` without `--no-pull` to pull. `start` never pulls. |
| `no built UI found` / `is not a directory containing index.html` | An explicit `--ui-dist` / `LIMES_UI_DIST` was given and is invalid. Omit it to use the console image's `/ui`, or run `just ui` and point at `build/ui`. |
| `could not listen on …` | The address is in use or invalid. Rerun `limes-console setup --listen 127.0.0.1:18991` (the address is stored in `config.json`); for `serve`, set `LIMES_CONSOLE_LISTEN`. |
| `start` fails after starting the container (`health check failed …`) | The console container did not become healthy. The bootstrap prints the container's log tail with the token redacted and removes the container. Common causes: a missing/bad `provider.key`, an invalid `config.json`, or an image too old for `LIMES_LAUNCHER=socket` (rebuild with `just console-image`). |
| A same-named `limes-console` container is foreign / refused | Something else created a container named `limes-console` without the three ownership labels (`app.kubernetes.io/name=limes`, `limes/console-role=console`, `limes/console-managed-by=limes-console`). Remove or rename it; `start`/`down` never touch a foreign container. |
| `limes-console down` says it removed nothing | No owned container exists (that is a success). Session containers and state are intentionally left alone. |
| The browser did not open | Use the printed base URL and paste the printed token into the page. Openers are best-effort; `--no-open`/`LIMES_NO_BROWSER=1` disable them. |
| The token was lost, or a page says 401 | `start` prints a new token on every run and does not persist the old one; stop and restart `start` and use the new token. `serve` takes its token from `LIMES_CONSOLE_TOKEN`. |
| `LIMES_CONSOLE_TOKEN is not set` | You ran `serve` (or no command) without a token. Use `start`, or set `LIMES_CONSOLE_TOKEN` for the env-driven mode. |
| `permission denied` writing `sessions/` or `/human` | The container user and the home files disagree. Socket sessions run as `LIMES_LAUNCHER_USER` (default `1000:1000`); Podman adds `keep-id`. A root bootstrap chowns the session/ephemeral/audit directories (a failed chown fails the start); a non-root bootstrap runs the console as the host uid:gid and does no chown, so its uid must own the directories or match the mapping. Adjust `LIMES_LAUNCHER_USER` or run as the matching user. |
| A Kiri launch behaves like root unexpectedly | Check `LIMES_LAUNCHER_USER`: it defaults to `1000:1000`, and `0:0` deliberately runs the agent as root. Kiri is still root-equivalent; treat any Kiri-launched agent as downweighted and do not expose host secrets. |
| `could not give … to …: chown exited …` | A root-run bootstrap could not hand the host directories to the container users. Use a numeric `LIMES_LAUNCHER_USER` such as `1000:1000` (or `0:0`), or run the bootstrap as that user instead of root. The start stops before any container runs. |
| `LIMES_AUDIT_FILE` errors (`is empty`, `must name a ledger file`, `would mount the filesystem root`, `is or contains LIMES_HOME`, `is inside LIMES_HOME … but is not under`) | These come from a `serve`, legacy host-CLI or K8s launch that configured `LIMES_AUDIT_FILE`; the containerized `start` does not forward a host `LIMES_AUDIT_FILE` (it fixes `/state/audit/usage.jsonl`). The local audit mount maps `LIMES_AUDIT_FILE`'s parent directory to `/audit`. Use a file path under `<home>/audit/` (default `<home>/audit/usage.jsonl`; subdirectories of `<home>/audit` are allowed) or in a directory outside `LIMES_HOME`; not a directory, a trailing slash, `/`, the home itself or an ancestor of it, or another in-home directory such as `sessions`, `ephemeral`, `human`, `workspaces` or `audit2`. Relative paths resolve against the console's working directory. |
| A `POST /api/sessions` is refused with a workspace error | The socket launcher accepts only workspaces inside the state root (default `<home>/workspaces/<session>`); do not point a launch at a directory outside it. |
| `POST /api/sessions` with `sources` returns 400 about `allow_shell` | File sources are read with shell commands. Pass `allow_shell: true` (in the UI, tick **Run commands** — attaching files does not tick it) or remove the files. A tool-first session cannot read sources through the five imports. |
| `POST /api/sessions` with a `git` source or `project_id` is refused | One source mode per session: a `git` source cannot mix with uploads, and `project_id` cannot combine with `sources` (400). A git/project create needs `allow_shell: true` and the files capability (400), and clone/materialize failures are 400 (URL/ref/clone/auth), 409 (seed conflict), 413 (seed over cap) or 500 (missing `git`, token-file config, a DB failure or a `project.md` write failure) — see **Git source failures** above and [Repository sources](#repository-sources-git-p1b). |
| `POST /api/uploads` or a create with `sources` returns "file sources are not available on this console" (400) / `GET /api/host` shows `files: false` | The console has no shared session storage: on Kubernetes set `LIMES_LAUNCHER_STATE_PVC` to the session-storage claim and mount it at `/state/workspaces` and `/state/ephemeral` in the console (the single-node Kustomize component does both); the default `deploy/console.yaml` emptyDir manifest reports the capability off. The legacy host-CLI launcher does not report the capability and refuses both with 400. A read-only `LIMES_LAUNCHER=none` console answers `POST /api/sessions` with its existing **501** (so a create with sources is 501, not 400), while uploads are still 400. The `console.db` DB and snapshot blobs remain on the console's own `/state` PVC either way. |
| `POST /api/sessions` returns 409 for duplicate source names, or upload returns 413/415 | Duplicate materialized names are a conflict (rename the file); 413 means the upload exceeds `LIMES_MAX_UPLOAD_BYTES`/`LIMES_MAX_SESSION_SOURCE_BYTES` or a preview exceeds `LIMES_MAX_PREVIEW_BYTES`; 415 means the preview content type is not text or a raster image — download the file instead. |
| A source or output is "missing" after retention | Retention prunes only `ephemeral/` (the working copy and diff); the seed under `workspaces/<session>/sources/`, the `sources`/`artifacts` rows in `console.db` and the snapshot blobs under `files/<session>/artifacts/` persist. `outputs/` are snapshotted when the artifacts list is read after the session stops, and a file is kept when pinned (**Keep as output**); list or pin before `DELETE`/retention to keep a deliverable. Sources, human files and artifacts are not pruned by retention. |
| Human-file attach fails (409/413/400/501) | The composer's **Attach file** needs a running session, a complete unexpired staged upload, a name not already used in that session, room under the shared source limits (`LIMES_MAX_UPLOAD_BYTES`, `LIMES_MAX_SOURCES`, `LIMES_MAX_SESSION_SOURCE_BYTES`), and the file capability (`files: true`; 400 when off). On K8s it also needs the human claim (`LIMES_LAUNCHER_HUMAN_PVC`; 501 when the launch record's `human_claim` is missing/mismatched). It sends no message and has no delete/overwrite; list the attached files with their `/human/files/<name>` path. |
| The agent cannot read `/human/files/<name>` (`permission denied`) | Human-channel directories are created `0755` and files `0644` so an agent running as a different uid (root bootstrap, or the K8s Pod's user) can read them; `inbox.jsonl` is `0644` for the same reason. A **pre-existing** human-channel directory keeps its mode — attach does not chmod it — so make sure `<home>/human/<session>` (and `files/`) is traversable (`0755` or at least `o+x`) for the agent's uid. The `/human` mount is read-only regardless, so the agent still cannot write; the launcher is the only writer. Human files are not secret: anyone who can read the human directory/claim can read them. |
| A declared artifact from `outputs/artifacts.json` is missing | The session may still be running (snapshots happen when it stops), the manifest may be malformed/oversized (ignored, not an error; 256 KiB cap), an entry may be invalid/duplicate/over-limit or its path missing/non-regular/symlink/outside the workspace, or the path is `outputs/artifacts.json` itself (never an artifact). Check the Outputs tab after the session stops; `outputs/` and pin still work without the manifest. |
| The console refuses to start with a WAL / `could not open …` error for `console.db` | SQLite WAL needs a local POSIX filesystem. The state root is on NFS/SMB/RWX or a Windows DrvFs mount; move `LIMES_HOME`/`--state-dir` to a local disk or a WSL ext4/Kiri volume. WAL refusal is deliberate — there is no fallback journal mode. |
| `console.db` says `database is locked` or `permission denied` | `database is locked`: a second writer holds the DB (second console replica or an external `sqlite3` write); keep one console replica and use read-only queries/`.backup` (`busy_timeout` is 5 s). `permission denied`: the console user must own `<home>` and the `console.db`/`-wal`/`-shm` files. |
| Legacy `launches.jsonl.imported` / `console-audit.jsonl.imported` / `files/<s>/sources.json.imported` files appear | Expected after the one-time import into `console.db`; they are inert and can be archived/deleted once you have verified the DB. To roll back to the old file-based console, restore a pre-migration backup (or remove the DB and rename the `.imported` files back) with the console stopped. |
| The toolhost is not reachable (`limes-mcp list` empty or fails) | Run `limes-toolhost:dev` on `limes-console-net` bound to `0.0.0.0:19876` and register `http://limes-toolhost:19876/mcp`; make sure the registry file and secrets dir are mounted into the console container and outside `LIMES_HOME`. A host toolhost on `127.0.0.1` is invisible to a gateway container. |
| `POST /api/sessions/{id}/stop` returns 501 or 409 | 501 is Kubernetes (soft stop unavailable; use DELETE). 409 on a socket session means the agent container is not running or the session is not live; use `DELETE /api/sessions/{id}` to clean up. |
| "Open a folder…" / "Choose folder…" fails with `no native folder picker available on this host` (503) | Linux has neither `zenity` nor `kdialog` on the host entry's `PATH`, or a configured `LIMES_HOST_BRIDGE_PICKER` command is missing/failed. Install one of them, or set `LIMES_HOST_BRIDGE_PICKER` (or `--picker CMD` on `limes-console bridge`) to a host-owned command whose first stdout line is the chosen directory. Uploads, Git and Projects still work. |
| "Open a folder…" / "Save to folder…" is not offered; `GET /api/host` shows `host_bridge: null` | No bridge is running for this console: K8s/remote consoles never have one; on a local host the bridge failed to start, was stopped, or `serve` has no bridge env. Check `limes-console start`/`tools/limes-launcher up` warnings, `<home>/host-bridge.json`, and the bridge `/health`; rerun `start`/`up`. |
| A snapshot/save returns `409` (`file changed since snapshot` / `file exists` / `a folder picker is already open` / `a directory`) | `file changed since snapshot`: the host file changed after the snapshot; re-pick the folder or remove that file (it is never uploaded stale). `file exists`: an overwrite or changed-since-snapshot write needs explicit confirmation in the UI (or `confirm=1`). `a folder picker is already open`: finish or cancel the other picker dialog. A directory target is refused (rename/remove it on the host). |
| `start` warns that the host bridge could not start | The console runs normally with `host_bridge: null`; folder pick/save is unavailable until the next `start`/`up`. Check the warning (port/state file/token env), that `LIMES_HOST_BRIDGE_PICKER` names a runnable command if set, and that `<home>` is writable. `setup` is unaffected. |
| `LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` startup error | Both must be set or both empty; the URL must be a loopback `http://127.0.0.1:<port>`/`localhost`/`[::1]` URL and the token 64 lower-case hex. The error names the variable, never the value. `start`/`up` normally set them; fix the env or unset both. |

`limes-console --help`, `limes-console help setup`, `help start`, `help down` and `help bridge`
print the same contract the parser enforces.

## What this page does not cover

- **Installers and signed binaries.** There are none for the console: the host entry is built
  from source and the console is shipped as a container image. No checksum/signature/package
  claim is made here.
- **Real-runtime coverage.** The recorded real-runtime evidence is the earlier host-native
  AlmaLinux 9.9 / Kiri 0.3.3 console flow and the Windows/Kiri console-container E2E; the
  containerized Linux bootstrap and the generalized socket launcher are covered offline by
  package tests with a fake runtime runner and fake Engine exchange and by the Docker/CI-only
  `tests/console_container_tests.sh` Docker smoke, not yet by a recorded live run from this
  tree. Still unverified live: a real provider model over HTTPS (no key was used; the provider
  was a local HTTP mock), real Docker/Podman/kubectl runtimes, Kubernetes or Kiri k3s, a
  desktop browser, Windows native, and installers/signed binaries. See
  [limitations](limitations.md) and the [Kiri console deploy guide](kiri-console-deploy.md).
- **Windows native behaviour.** The Windows branches (paths, `%APPDATA%`, `.exe`/`.cmd`/`.bat`
  launching, browser `cmd.exe` opener, console control events, the bridge child and the
  PowerShell `FolderBrowserDialog` picker) are implemented from the plan but have not been
  exercised on a Windows host here; the Node bridge protocol/walker tests run on Linux with a
  scripted picker and the PowerShell picker command construction is unit-tested. The
  Windows/Kiri entry has its own guide ([kiri-local.md](kiri-local.md)).
- **Kubernetes through setup/start.** Use the env-driven `serve` path and
  `deploy/console.yaml` as described in [deploying](deploy.md#the-console-optional).
- **Live file I/O on a real runtime.** The upload/sources/artifacts flow, previews, path
  traversal and K8s manifest shapes are covered offline by the console package tests and the
  Docker/CI-only container smoke; a recorded live run on Docker/Podman/Kubernetes is still pending
  (see [limitations](limitations.md)).
- **Connectors and the host bridge.** Git sources, Projects, patch export and push are built
  (P1b), and the local host bridge for "Open a folder"/"Save to folder" is built (P2, local
  hosts only); **P3 connectors** are not built, and the bridge is not a live sync or a host
  mount. See [What is not in P0/P1a/P1b/P2](#what-is-not-in-p0p1ap1bp2) and
  [Limitations](limitations.md#local-host-bridge-p2).
- **Operator label, quotas, retention and audit details.** They are unchanged by the
  local-first commands and documented in [the console](../console/README.md).

## Related

- [The console](../console/README.md) — API, launchers, hard contract, MoonBack notes.
- [Console on Windows and Kiri](kiri-local.md) — the same containerized shape through
  `tools/limes-launcher`.
- [Deploying](deploy.md#the-console-optional) — the unified shape, Compose, Kubernetes and the
  console image.
- [Operations](operations.md) — the runtime, the terminal door and the environment.
- [Honest limitations](limitations.md) — what is not proven yet.
- [ADR 0010](adr/0010-moonbit-console.md) and
  [ADR 0030](adr/0030-containerized-console-and-socket-launcher.md) — the console decisions.
- [ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md) — session file I/O:
  sources, workspace, artifacts, the shell requirement and the K8s shared claim.
- [ADR 0034](adr/0034-local-host-bridge.md) — P2 local host bridge: protocol, picker, limits
  and the Open a folder / Save to folder flows.
