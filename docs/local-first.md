# Local-first console

The Limes console is the MoonBit control plane and browser UI. It reads the sessions on a
machine, serves the static UI, and starts sessions through a launcher when you ask it to. It
is **single-operator**: one shared bearer token (`LIMES_CONSOLE_TOKEN`) authenticates every
`/api/*` request, and the optional `LIMES_CONSOLE_TOKEN_USER` (default `operator`) labels
the operator on owner and audit fields. With console provider leasing enabled it owns the
provider registry and reads the credential only to lease it to a session gateway; the key still
never enters the agent environment, argv or logs. The local-first commands turn a checkout into
a usable console with one runtime and one key:

```sh
limes-console setup    # find a runtime, check the image and UI, write config.json + provider.key
limes-console start    # preflight, generate and print a one-time token, open the browser, serve
```

`serve` remains the environment-driven mode that containers and Kubernetes use. This page is
the operator guide for the local path; the API and launcher contract are in
[console/README.md](../console/README.md), the deployment shapes in [deploying](deploy.md), and
the decision in [ADR 0010](adr/0010-moonbit-console.md). On Windows, the console can instead run in a
container launched through Kiri's WSL Unix socket; see [Console on Windows and Kiri](kiri-local.md)
and [ADR 0012](adr/0012-kiri-socket-first.md).

## Build from source

There are no installers and no signed host binaries. Build the console, the UI and the runtime
image from the checkout with `just` (the only build front end; there is no Makefile):

```sh
just moon-console       # build/console/limes-console (native, for local work)
just moon-console-musl  # static Linux binary at build/console/limes-console, via scripts/mooncc
just ui                 # build/ui/{index.html,app.js}: the browser bundle setup looks for
just image              # limes:dev, the runtime image a local launch runs (podman, musl builds)
```

- `just moon-console` needs the MoonBit toolchain (native target) and a C linker; the console
  source packages live under `console/`.
- `just moon-console-musl` compiles through `scripts/mooncc` and links statically
  (`gcc -static`; the recipe name is historical — the binary is self-contained and runs on
  Alpine without a dynamic loader); that is the artifact the console images copy. A
  Windows/macOS host that cannot do a static Linux link locally can build the image instead:
  `Containerfile.console-image` builds the static MoonBit console in its builder stage, so no
  host static linker is needed there.
- `just ui` needs the MoonBit JS target; `just image` needs podman and the musl builds it
  depends on. The default image name is `limes:dev`.
- A runtime is only needed to start sessions. `setup`/`start` always configure one local
  runtime; the env-driven `serve` with `LIMES_LAUNCHER=none` is a useful read/message/stop
  view without one.

The console's package tests run in `just moon-test` and its source gate
(`scripts/check-console-security.sh`) runs in `just check`; `just moon-check` type-checks the
workspace and `just moon-console-smoke` is a loopback smoke you run against the built binary.
The black-box contract harness is described under [Testing the console](#testing-the-console).

## Quick start

```sh
just moon-console
just ui
just image          # only if limes:dev does not exist yet

./build/console/limes-console setup
./build/console/limes-console start
```

`setup` probes the local container runtime in the order **kiri, docker, podman**, checks the
image and the built UI, picks a provider key, and writes the config directory. It prints a
summary and the next command.

`start` reads that config, re-checks the layout, the key, the runtime and the image, generates
a fresh console token, binds the listener, prints the URL, home and token once, opens the base
URL in a browser, and serves. Paste the token into the page's token form; the page keeps it in
`sessionStorage` for that browser tab, never in the URL.

Stop the console with Ctrl-C or `SIGTERM`; it drains in-flight requests. The token is not
saved: a later `start` prints a new one, and the previous token stops working. Use
`--no-open` when there is no browser (or set `LIMES_NO_BROWSER=1`).

If you put `build/console` on `PATH`, the same commands are `limes-console setup` and
`limes-console start`.

## Commands and flags

The command surface is defined in [`console/src/cli.mbt`](../console/src/cli.mbt); its
`--help` output is the contract. Parsing is strict: unknown commands or options, missing
values, and extra arguments are usage errors on stderr with exit status 2.

```text
usage: limes-console [COMMAND] [OPTIONS]

With no command (or `serve`), run the console from LIMES_* environment variables.

commands:
  (none), serve      run from the environment (default); requires LIMES_CONSOLE_TOKEN
  setup              detect a runtime, check/pull the image, discover the UI, write config.json and provider.key
  start              read config.json, preflight the runtime, print the token once and serve
  version            print the version (also --version)
  help [COMMAND]     this help (also --help, -h; COMMAND is serve, setup or start)
```

Value flags accept `--flag value` or `--flag=value`; boolean flags reject a value. The
general help also lists the `serve` environment (`LIMES_CONSOLE_TOKEN`,
`LIMES_CONSOLE_LISTEN`, `LIMES_UI_DIST`, `LIMES_HOME`, `LIMES_LAUNCHER`), and
`limes-console help setup` / `help start` / `help serve` print the per-command contract.

### `setup`

```sh
limes-console setup [--runtime kiri|docker|podman] [--image IMG] [--ui-dist DIR]
                    [--listen ADDR] [--key-file FILE] [--config-dir DIR]
                    [--no-pull] [--force]
```

| flag | default | meaning |
|---|---|---|
| `--runtime kiri\|docker\|podman` | auto-detect, in the order kiri, docker, podman | Select the local runtime profile; the command is looked up on `PATH` or beside the console binary. An explicit `--runtime` **never falls back** to another runtime. |
| `--image IMG` | `limes:dev` | Container image the launcher will run. |
| `--ui-dist DIR` | discovered (see below) | Built UI directory; must contain `index.html`. An explicit value is validated and never silently falls back. |
| `--listen ADDR` | `127.0.0.1:18991` | Listener address; parsed as an IP socket address (`IP:port`). |
| `--key-file FILE` | — | Read the provider key from `FILE` when a key is needed or `--force` is set; the key is never printed. |
| `--config-dir DIR` | `LIMES_CONSOLE_CONFIG_DIR` or the platform default | Directory that receives `config.json` and `provider.key`. |
| `--no-pull` | off | Do not pull a missing image; fail and suggest `just image`. |
| `--force` | off | Replace an existing `provider.key` when `--key-file` or `LIMES_API_KEY` supplies one (see key selection). |
| `--help`, `-h` | — | Show setup help. |

Setup environment:

| variable | meaning |
|---|---|
| `LIMES_API_KEY` | Provider-key fallback when no `provider.key` exists yet (or with `--force`). |
| `LIMES_HOME` | Console home, default `~/.limes` (`%USERPROFILE%\.limes` on Windows). Must not contain the config dir or the key. |
| `LIMES_UI_DIST` | UI directory fallback when `--ui-dist` is absent. |
| `LIMES_CONSOLE_CONFIG_DIR` | Config-directory override when `--config-dir` is absent. |

### `start`

```sh
limes-console start [--config-dir DIR] [--no-open]
```

| flag | default | meaning |
|---|---|---|
| `--config-dir DIR` | `LIMES_CONSOLE_CONFIG_DIR` or the platform default | Config directory written by `setup`. |
| `--no-open` | off | Do not open the browser (also `LIMES_NO_BROWSER=1`, or `true`/`yes`/`on`). |
| `--help`, `-h` | — | Show start help. |

`start` takes no runtime/image/UI flags: those come from `config.json`. It does not read a
console token from the environment; it generates its own. Other `LIMES_*` settings (operator
label, quotas, retention, audit file) still come from the environment and still apply.

### `serve`, `version`, `help`

```sh
limes-console            # same as serve
limes-console serve      # env-driven; takes no arguments
limes-console version    # "limes-console 0.1.0"; also --version
limes-console --help     # general help; also -h and "help"
limes-console help setup # per-command help: serve, setup or start
```

`serve` is the deployment mode: containers and Kubernetes start it with environment
variables and no arguments. `serve --help` is accepted; any other argument is a usage error.
`help` takes at most one command name; an unknown topic is a usage error.
The console binary's version is `cli_version` in `console/src/cli.mbt`; it is not the Limes
release version.

## What `setup` does

1. **Resolve the layout.** The home is `LIMES_HOME` when set, else `~/.limes`
   (`%USERPROFILE%\.limes` on Windows). The config dir is `--config-dir`, else
   `LIMES_CONSOLE_CONFIG_DIR`, else `$HOME/.config/limes` (Windows `%APPDATA%\limes`, falling
   back to `%USERPROFILE%\.config\limes`). Paths are resolved against the nearest existing
   ancestor with `realpath` plus lexical normalization, so a not-yet-created config dir or key
   file is checked at its real location. The config dir must not be the home or inside it,
   `provider.key` must not be inside the home, and the home must not be inside the config dir;
   the error says which rule failed.
2. **Probe the runtime.** Auto-detection tries `kiri`, then `docker`, then `podman`. One probe
   is bounded by a 10-second timeout (the whole version/info/image check, not each command)
   and runs:
   - `<cmd> version` — must exit 0; its trimmed stdout becomes the reported version. For Kiri,
     `kiri version` prints a Docker-style multi-line report; setup takes Kiri's own version
     from the trailing `Kiri:` block (`kiri 0.3.3`), and probe errors quote that compact
     version instead of the full report. Docker and Podman keep their single-line version;
   - `<cmd> info` — engine readiness; for Kiri only, a failed `info` falls back to
     `kiri engine status`;
   - `<cmd> image inspect <image>` — image presence.
   An explicit `--runtime` is probed as given and never falls back; a missing executable,
   a failed `version`, or an engine that is not ready is an error naming the runtime and
   command. The probe never reads or logs the provider key.
3. **Check or pull the image.** If the probe reports the image missing and `--no-pull` was not
   given, setup pulls it with the selected runtime (`<cmd> pull <image>`) under a separate
   **5-minute** bound (a real pull can take minutes; the probe itself stays at 10 s), then
   probes again. If the image is still absent it reports the runtime, the image and how to
   build it with `just image`. With `--no-pull` a missing image is a failure that points at
   `just image` instead of pulling.
4. **Discover the UI.** Explicit `--ui-dist`, else `LIMES_UI_DIST` (both must be a directory
   containing `index.html` and never fall back), else, in order:
   `build/ui` relative to the current directory, `<exe-dir>/ui`, `<exe-dir>/../share/limes/ui`,
   `<exe-dir>/../ui`. The stored path is absolute (a realpath when it exists). If none is
   found, the error lists what was tried and says `just ui`.
5. **Select the provider key.** See [Provider key selection](#provider-key-selection).
6. **Write the config files.** The config directory is created mode `0700` if it does not
   exist (an existing directory is accepted as-is; its mode is not tightened).
   `provider.key` and `config.json` are written atomically mode `0600`; an existing key
   that is kept is chmodded to `0600` on POSIX. The key is written to `provider.key`
   (trimmed of surrounding whitespace, trailing newline) and never appears in `config.json`,
   the summary or any error. The summary names the runtime/version (compacted for Kiri as
   above), image (and whether it was pulled), command, UI path, home, config dir and
   provider-key path and source, and ends with the next step:

   ```text
   limes-console setup: wrote /home/you/.config/limes/config.json

     runtime:    kiri 0.3.3
     image:      limes:dev
     command:    /usr/local/bin/kiri
     ui_dist:    /home/you/src/limes/build/ui
     home:       /home/you/.limes
     config dir: /home/you/.config/limes
     key:        /home/you/.config/limes/provider.key (written from LIMES_API_KEY)

   next: run `limes-console start`
   ```

## Provider key selection

The console's `config.json` names no key and no key path. `setup` writes `provider.key`
beside `config.json`; the console's provider control plane treats that file as the
single-provider credential source, and the launcher either leases it to the gateway or, on
the legacy local path, passes it to the gateway only.

- **An existing, non-empty `provider.key` is kept** unless `--force` is given; setup prints
  a note saying so and does not read `--key-file` in that case.
- **With no existing key**, the source is `--key-file FILE`, else a non-empty
  `LIMES_API_KEY`, else a clear error telling you to set `LIMES_API_KEY` or pass
  `--key-file FILE`.
- **With `--force`**, the source is `--key-file FILE`, else a non-empty `LIMES_API_KEY`;
  if neither is provided, the existing key is kept rather than deleted.
- `--key-file` must exist, not be a directory, be readable and be non-empty. Key contents
  are trimmed and never printed, echoed into argv, written to an error, or stored in
  `config.json`.

## What `start` does

1. **Read and validate the config.** Missing `config.json` is a clear "run setup first" error.
   The config dir and `provider.key` must be outside the home (and the layout checks reject a
   home inside the config dir as well). `provider.key` must exist and be non-empty.
2. **Preflight.** The configured runtime profile, command and image are probed with the same
   matrix as setup. `start` never falls back to another runtime and **never pulls**: a missing
   image fails with a pointer to build/pull it (see [Troubleshooting](#troubleshooting)).
   `start` does not require the UI directory to exist; if it is missing, the server still runs
   and `/` serves its "UI not built" note. `setup` is the step that requires a valid UI.
3. **Generate the token.** A fresh 32-byte random value is rendered as 64 lower-case hex
   characters. It is generated on every `start`, printed once, and never saved to disk. It
   is not put in the URL, in argv, in `console-audit.jsonl`, or in the UI; the only output
   that carries it is stdout (it is also in the serving process's environment as
   `LIMES_CONSOLE_TOKEN`, which the launcher and browser opener filter out of their children).
   If you pipe stdout somewhere, that stream holds the token — treat it like a credential.
4. **Serve from the config.** `start` maps `config.json` onto the same serving path as
   `serve` by setting the process environment before the core config is read:
   `LIMES_CONSOLE_TOKEN` (the generated token), `LIMES_HOME` (the absolute home),
   `LIMES_LAUNCHER` (`kiri` or `docker` for those profiles, `local` for podman),
   `LIMES_LAUNCHER_CMD`, `LIMES_LAUNCHER_IMAGE`, `LIMES_UI_DIST`,
   `LIMES_PROVIDER_KEY_FILE` (`<config dir>/provider.key`) and `LIMES_CONSOLE_LISTEN`.
   Other `LIMES_*` variables still apply.
5. **Print and open.** After the listener is bound (so `--listen 127.0.0.1:0` reports its real
   port), it prints the banner — listener URL, home, sessions path, UI, the auth line (bearer
   token; operator label), launcher and retention — then a line with the base URL and a line
   with the token marked as shown once.
   Unless `--no-open` or `LIMES_NO_BROWSER` disables it, it launches the platform opener
   (`xdg-open URL`, `open URL` on macOS, `cmd.exe /C start "" URL` on Windows) detached,
   with the base URL as the only argument and a filtered environment (no console token,
   provider key or gateway key). Opener failures are ignored: open the URL yourself.
6. **Run and stop.** The console serves until SIGINT/SIGTERM, then drains in-flight requests.
   The retention background sweep runs if `LIMES_RETENTION_DAYS` is non-zero.

The browser UI stores the token in `sessionStorage` and sends it as
`Authorization: Bearer …` on every `/api/*` request. The console is single-operator:
`LIMES_CONSOLE_TOKEN` is the only credential and the token holder sees every session under
the home. The optional `LIMES_CONSOLE_TOKEN_USER` (default `operator`) labels the operator
on owner and audit fields; it does not create per-user accounts or roles.

### Local launches: the usage ledger and directory ownership

When a local session is launched (`start`, or `serve` with a local launcher), the launcher
does two things before any container runs:

- **Usage ledger.** It resolves the audit file the same way the console's spend quota does:
  `LIMES_AUDIT_FILE` when set and non-blank, otherwise `<home>/audit/usage.jsonl`. It creates
  the host directory and mounts that directory read-write at `/audit` in the **gateway
  container only**, with `LIMES_AUDIT_FILE=/audit/<basename>` on the gateway. The gateway
  therefore appends to the exact host file the console reads for
  `LIMES_MAX_SPEND_USD_PER_OWNER`. The agent container gets neither the mount nor the
  variable. For the default that is `-v <home>/audit:/audit` and
  `LIMES_AUDIT_FILE=/audit/usage.jsonl`; a custom path keeps its basename under `/audit`
  (for example `/var/lib/limes-audit/spend.jsonl` becomes `-v /var/lib/limes-audit:/audit`
  and `/audit/spend.jsonl`).
  - A relative `LIMES_AUDIT_FILE` is resolved against the console's working directory.
  - The path is refused when it is empty, when it names a directory or ends in a slash, or
    when its directory is the filesystem root. Inside `LIMES_HOME`, only `<home>/audit` and
    its subdirectories are allowed; the home itself, its ancestors and every other in-home
    location (`sessions`, `ephemeral`, `human`, `workspaces`, `audit2`, ...) are refused,
    because mounting any of them read-write at `/audit` would expose console state to the
    gateway. A ledger directory outside `LIMES_HOME` is allowed.
  - The mounted directory is the unit, not the file, so a gateway with a read-only root
    filesystem can create `usage.jsonl`; a failed directory creation fails the start before
    any runtime command. Kubernetes is unchanged: the Pod mounts its own `/audit` volume and
    `LIMES_AUDIT_FILE=/audit/usage.jsonl` ([deploying](deploy.md#the-console-optional)).
- **Root console ownership (Linux).** A console run as root creates root-owned host
  directories, while the agent container runs as `LIMES_LAUNCHER_USER` and the gateway keeps
  the image's default user (`1000:1000` on `limes:dev`). On Linux, a root run therefore
  chowns `sessions/<id>` and `ephemeral/<id>` to `LIMES_LAUNCHER_USER`, and the audit
  directory (plus an existing regular ledger file) to `1000:1000`. A non-root console does
  nothing: its uid already owns the directories. Root is detected with `id -u`; `chown` is
  invoked with an argv array, never a shell. A failed chown fails the start before any
  container runs and names the path and owner. `LIMES_LAUNCHER_USER=0:0` runs the agent as
  root. A custom image whose gateway user is not `1000:1000` needs its audit directory
  ownership adjusted out of band. Windows and macOS are unchanged.

## `config.json` and `provider.key`

`config.json` (`0600`, version 1, pretty-printed with a trailing newline) is intentionally
small and contains no secret:

```json
{
  "version": 1,
  "runtime": "kiri",
  "command": "/usr/local/bin/kiri",
  "image": "limes:dev",
  "ui_dist": "/home/you/src/limes/build/ui",
  "listen": "127.0.0.1:18991"
}
```

| field | meaning |
|---|---|
| `version` | Config schema version; currently `1`. |
| `runtime` | `kiri`, `docker` or `podman` — the local runtime profile. |
| `command` | Resolved runtime command path used for probes and launches. |
| `image` | Container image passed to the launcher. |
| `ui_dist` | Absolute path to the UI directory containing `index.html`. |
| `listen` | Listener address; default `127.0.0.1:18991`. |

There is no token, provider key, key-file path, operator label, quota or retention field in
`config.json`: those stay environment-driven (the operator label, quotas, retention) or are
generated per start (the token). Fields are validated on load: `version` must be the number 1,
`runtime` one of kiri/docker/podman, `ui_dist` an absolute path, `listen` a socket address,
and no string field may be empty. The config dir is created `0700` when it does not exist
(an existing directory is accepted as-is); `config.json` and `provider.key` are `0600`.
`provider.key` holds the key with a trailing newline. These modes are enforced on POSIX; the
Windows branch is implemented but has not been exercised on Windows, so protect the config
directory with Windows ACLs there.

### Home and config directory are separate on purpose

| what | default | contains |
|---|---|---|
| home | `$LIMES_HOME`, else `~/.limes` (`%USERPROFILE%\.limes` on Windows) | `sessions/`, `ephemeral/`, `human/`, `launches.jsonl`, `console-audit.jsonl`, `audit/usage.jsonl`, `mcp/catalog.json` |
| config dir | `--config-dir`, `LIMES_CONSOLE_CONFIG_DIR`, else `$HOME/.config/limes` (Windows `%APPDATA%\limes`) | `config.json`, `provider.key` |

The host, `limes-session`, the launcher and the console share the home rule. A deployment
that relied on the old relative `./.limes` default moves the directory or sets
`LIMES_HOME`. The console token is either generated by `start` or supplied as
`LIMES_CONSOLE_TOKEN`; it is never stored in the config directory.

The separation is a security property: a local launch bind-mounts the home (read-only) at
`/state` in the agent container and the per-session human directory at `/human`, and the
console's launcher reads `provider.key` from the config dir. If the config dir or key lived
under the home, that mount would put the key's path and bytes within the agent's reach.
`setup` and `start` therefore refuse a same-directory, nested or key-inside-home layout, and
supporting a shell whose `HOME` and `LIMES_HOME` overlap requires moving one of them.

## `serve` and the environment-driven console

`serve` (or no command) is the same console without `config.json`: the environment is the
configuration. This is how the console image and `deploy/console.yaml` run it, and how the
Kubernetes deployment is configured.

- **Authentication** is one shared bearer token: `serve` requires `LIMES_CONSOLE_TOKEN` at
  startup and refuses to start without one. `LIMES_CONSOLE_TOKEN_USER` (default `operator`)
  labels the operator in owner and audit fields. Only those two variables configure
  authentication; removed authentication variables are ignored. There is no per-user identity,
  alternate authentication mode or administrator-only endpoint: the token holder sees every
  session under the home and may call retention report/prune.
- **`LIMES_CONSOLE_LISTEN`** defaults to `127.0.0.1:18991`. The console has no TLS; it is
  meant for loopback or a TLS-terminating proxy. A non-loopback listener prints a warning.
- **`LIMES_HOME`**, **`LIMES_UI_DIST`** and the launcher variables configure state and
  launching: `LIMES_LAUNCHER=none|local|k8s|kiri|docker` (`none` default, read-only),
  `LIMES_LAUNCHER_CMD`, `LIMES_LAUNCHER_IMAGE`, `LIMES_PROVIDER_KEY_FILE`,
  `LIMES_LAUNCHER_KEY_SECRET` (K8s), `LIMES_LAUNCHER_NAMESPACE`, the PVC/ConfigMap/API
  variables, and the runtime knobs `LIMES_LAUNCHER_USER` (default `1000:1000`),
  `LIMES_LAUNCHER_SELINUX` (`auto|on|off`) and `LIMES_LAUNCHER_PULL` (`auto|always|never`).
- **Operator label, quotas, retention and audit** are environment-driven in both `serve` and
  `start`: `LIMES_CONSOLE_TOKEN_USER` (default `operator`),
  `LIMES_MAX_SESSIONS_PER_OWNER`, `LIMES_MAX_SPEND_USD_PER_OWNER`,
  `LIMES_RETENTION_DAYS` and `LIMES_AUDIT_FILE`. Quotas apply to the operator label;
  retention report/prune are available to the authenticated token holder. The API contract is
  [the console](../console/README.md); the K8s manifest and Secret setup are in
  [deploying](deploy.md#the-console-optional) and [console on kiri](kiri-console-deploy.md).

`setup`/`start` configure a **local** runtime only. Kubernetes remains the env-driven
`serve` path with `deploy/console.yaml` and `LIMES_LAUNCHER=k8s`.

## Tools: Wasm tool artifacts

The local-first console can serve Wasm tool artifacts built with `limes-forge` and served by
`limes-toolhost` through the same MCP lease path as external tools. The loop is closed
([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)); this section is
the operator recipe. The console's registry is still an operator file: the console validates
it, hot-reloads it and writes the catalog, and never starts a toolhost.

### 1. Build the images and the tool

The builder image is `limes:code-moonbit`; the toolhost service image is `limes-toolhost:dev`:

```sh
just image-code-moonbit   # limes:code-moonbit: MoonBit + limes-forge + limes-toolhost
just image-toolhost       # limes-toolhost:dev: static limes-toolhost + moonrun, no compiler
```

A session builds and tests a tool only when it runs the builder image with `forge` (and
`shell`) granted. The image is a console launch setting, not a per-session field: run the
console with `limes:code-moonbit` (`setup --image limes:code-moonbit`, or
`LIMES_LAUNCHER_IMAGE=limes:code-moonbit` under `serve`), or run the builder session directly
in that environment (for example `LIMES_IMAGE=limes:code-moonbit LIMES_ALLOW_SHELL=1
LIMES_ALLOW_FORGE=1 limes run ...`). The browser's New-session form only sends `task`/`model`;
the capability grants are explicit fields of `POST /api/sessions`:

```sh
curl -sS -X POST "http://<console>:<port>/api/sessions" \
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

### 2. Serve the toolhost

Either a host process or the service image; in both cases the **gateway** must be able to
reach it, and the URL goes into the registry:

```sh
# A. Host process (loopback; works when the gateway is on the host network, not a container):
build/toolhost/limes-toolhost serve /path/to/my-tool/dist/tool.manifest.json \
  --listen 127.0.0.1:19876

# B. Container on a private network shared with the gateway, reachable by name
#    (Kiri socket's `limes-console-net`, or a Compose stack network):
docker run -d --name limes-toolhost --network limes-console-net \
  -v "$PWD/artifacts:/artifacts:ro" limes-toolhost:dev \
  serve /artifacts/my-tool/dist/tool.manifest.json --listen 0.0.0.0:19876
#   -> register http://limes-toolhost:19876/mcp
```

A container on a private Compose/session network must bind `0.0.0.0:<port>` **inside** that
network and be reachable only from the gateway; `serve` executes artifacts, so do not publish
it on a public interface. `LIMES_TOOLHOST_STATE` persists idempotency records across restarts;
give the container a writable `/work` or a mounted state path when that matters. A host-run
console using the `local`/`kiri`/`docker` launcher puts session containers on the runtime's
default network, not on `limes-console-net`: for those, either run the console through
Kiri-socket/Compose on a shared private network, or expose the toolhost only on a private host
address the session container can reach (never a public interface).

### 3. Register the artifact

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

### 4. Start the console with MCP wired

The console reads the same `LIMES_MCP_*` variables in `start` and `serve`; `start` leaves other
`LIMES_*` settings untouched. The console **and** the gateway inside each session must reach
the console, so pick a listen address that is container-reachable and set the launcher URL to
the same address:

```sh
export LIMES_HOME="$HOME/.limes"
export LIMES_MCP_CONFIG_FILE="$REGISTRY"
export LIMES_MCP_SECRETS_DIR="$HOME/.config/limes/mcp-secrets" # outside LIMES_HOME; may be empty for public toolhosts
export LIMES_MCP_INTERNAL_TOKEN="$(openssl rand -hex 16)"      # console <-> gateway service token
export LIMES_LAUNCHER_MCP_INTERNAL_URL="http://<container-reachable-console-address>:18991"

# --listen is stored in config.json; use the IP the containers can reach, not 127.0.0.1
./build/console/limes-console setup --listen <container-reachable-console-address>:18991
./build/console/limes-console start --no-open
```

`LIMES_LAUNCHER_MCP_INTERNAL_URL` + `LIMES_MCP_INTERNAL_TOKEN` are also what enables provider
leasing for local launches, so the gateway does not receive a long-lived key
(`LIMES_LAUNCHER_PROVIDER_LEASE=1` is inferred when **both** are set — the URL alone does not
enable leasing; set the flag explicitly if you prefer). `start` still runs its normal preflight
and requires `provider.key` (written by `setup`), which stays the console's fallback provider
lease source. The console writes the catalog to `<home>/mcp/catalog.json` from the registry and
the launcher points the agent at `/state/mcp/catalog.json`; the gateway leases
`LIMES_CONSOLE_INTERNAL_URL` / `LIMES_CONSOLE_INTERNAL_TOKEN` and `LIMES_MCP_SESSION_TOKEN`
(and gets no `LIMES_API_KEY` while leasing), and the agent gets `LIMES_MCP_SESSION_TOKEN`,
`LIMES_ALLOW_SHELL`, `LIMES_ALLOW_FORGE` and `LIMES_TOOL_GRANTS` for that session's grants. If
the registry file is missing or invalid at startup, the console still starts with MCP disabled
and logs a warning; a later valid file is picked up on the next MCP-touching request.

Reachability is the one thing an operator must get right, because the gateway runs inside the
session container's network namespace:

- `127.0.0.1` in `LIMES_LAUNCHER_MCP_INTERNAL_URL` would point at the gateway's own container,
  not the console on the host. Bind the console to a private interface address the container
  can reach (or a shared network hostname) and put that same address in the URL. In the
  Kiri-socket deployment the session containers join `limes-console-net` and the console is
  `http://limes-console:18991` ([Kiri local](kiri-local.md#mcp-credential-broker-on-kiri)).
- The console has no TLS. A non-loopback listener is a network service: keep it on a private
  network/firewall and do not expose it publicly.
- For the toolhost, register the URL **as the gateway sees it**: a service name on the shared
  private network (for example `http://limes-toolhost:19876/mcp`) or a host address reachable
  from the container. A host toolhost bound to `127.0.0.1` is not reachable from the gateway
  container; run it on a shared network, or use a host address it can reach (and bind
  accordingly).

With the registry unset the console simply runs with MCP disabled, as before. For `serve`,
Compose and Kubernetes, the same four variables configure the console and the catalog/lease
environment is generated by the manifest template; see [deploying](deploy.md#tools-and-the-toolhost-image).

### 5. Hot-add and reuse

While the console is running, register or update an artifact (step 3); the next MCP-touching
request — `GET /api/tools`, `/internal/mcp/lease` or `/internal/mcp/policy`, or
`POST /api/sessions` before the launch — notices the registry file changed, re-reads and
validates it, replaces the in-memory state and rewrites `<home>/mcp/catalog.json`. No console
restart is needed; the toolhost process must be running and serving the manifest. A malformed
or invalid edit keeps the last good state and leaves the catalog byte-identical, logs a
warning, and the same broken text is not re-parsed on every request; a later valid edit
recovers. A registry that was missing or invalid at startup is likewise picked up once it
becomes valid. This means a typo cannot silently disable the tools that already worked.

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

**Limits and safety.** The console does not start or stop the toolhost; the operator does
([ADR 0018](adr/0018-toolhost-lifecycle.md)). `limes:code-moonbit` is the only builder image;
the default `limes:dev` session has no forge or MoonBit toolchain. Keep
`LIMES_MCP_CONFIG_FILE` and `LIMES_MCP_SECRETS_DIR` **outside `LIMES_HOME`**: the home is
mounted read-only at `/state` in the agent, so a credential file under it would be readable by
the model's commands (toolhost entries with `auth_header: ""` need no secret file at all).
A structurally separated sandbox still cannot reach the gateway, so networked MCP in that mode
waits for the broker in [limitations](limitations.md). There is no registry UI/API and no
marketplace/OCI publication: publishing is the operator's file edit plus `register`.

## Data, sessions and stopping

Under the home:

| path | written by | purpose |
|---|---|---|
| `sessions/<id>/` | the host (`limes run` / a launcher) | the session record: `meta.json`, `memory/transcript.json`, `human/inbox.jsonl`, `log/tasks/index.jsonl`, `exec.jsonl`, `host.pid`, `.lock` |
| `ephemeral/<id>/` | the host (ephemeral runs) | disposable workspace copies; the only thing retention prunes |
| `human/<session>/inbox.jsonl` | the console or `limes say` | the human channel for a launched session |
| `launches.jsonl` | the console's launcher | append-only record of sessions the console started, including the operator label (`owner`; null for sessions started outside this console) |
| `console-audit.jsonl` | the console | append-only launch/message/stop audit rows |
| `audit/usage.jsonl` | the gateway | the hash-chained spend ledger; a local launch mounts its directory at `/audit` in the gateway only, or `LIMES_AUDIT_FILE` names another file |
| `mcp/catalog.json` | the console | the validated MCP registry's tool catalog (written when a registry is configured, rewritten on hot reload); the launcher points the agent at it as `/state/mcp/catalog.json` |

A console-started session is still an ordinary session directory plus a launch record. The
browser and API can:

- **start** a session (`POST /api/sessions`) through the launcher — 501 when
  `LIMES_LAUNCHER=none`;
- **soft-stop** a local session (`POST /api/sessions/{id}/stop`), which sends `SIGUSR1` to a
  live `host.pid` after checking it; 409 when no live host exists, 501 for Kubernetes Pods
  (the host pid is in another PID namespace);
- **delete/stop** a session (`DELETE /api/sessions/{id}`), which removes the containers or Pod
  the console started (checking the runtime labels and container ownership before removing)
  and keeps the session record; a local gateway container can outlive its agent until this
  stop;
- **message** a session through its read-only human channel;
- **prune** only `ephemeral/` when retention is enabled: `GET /api/retention` reports
  candidates and `POST /api/retention/prune` runs the sweep. Both are available to the
  authenticated token holder; there is no administrator-only gate.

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
  is not configured, the local launcher falls back to passing the key by environment-variable
  name (`-e LIMES_API_KEY`) to the gateway only. For Kubernetes, the legacy
  `LIMES_LAUNCHER_KEY_SECRET` path names a `secretKeyRef` the console does not read, while the
  console-managed path uses the provider registry and lease (ADR 0016). The console never
  prints the key or the lease; the local audit mount gives the gateway only the ledger's
  directory at `/audit` and `LIMES_AUDIT_FILE`; the agent gets neither. Inside `LIMES_HOME`
  only `<home>/audit` and its subdirectories may be mounted; the home itself, its ancestors
  and every other in-home location are refused, while a directory outside the home is
  allowed.
- **Kiri is root-equivalent.** Kiri wraps a container runtime that runs with root-level
  authority on the machine. A "container" launched by Kiri is not a strong security boundary.
  Its 0.3.3 launcher profile now passes `--user <LIMES_LAUNCHER_USER>` (default `1000:1000`;
  `0:0` runs the agent as root), and a root-run console hands the writable directories to the
  container users, but that only chooses the uid inside the container — it does not make Kiri
  a strong boundary. **Treat agents launched through Kiri as downweighted**: give them a
  disposable workspace, no host secrets, and a provider key limited to what the experiment
  needs. Docker and Podman add user mapping and `keep-id`; none of these is a substitute for
  the gateway boundary.
- **The token is printed once and not persisted.** It is the single shared credential for the
  console: there are no per-user accounts or roles, and anyone holding it can read every
  session under the home, start or stop sessions, and run retention. It is not saved, hashed,
  or shown in the banner; restarting `start` rotates it. If you lose it, restart. In a shared
  terminal or CI log, treat the captured stdout as a secret.
- **No TLS in the process.** The default listener is loopback; a reachable listener warns.
  Put a TLS proxy in front of a network deployment, and expose the console only to people you
  would give the shared token.
- **Source and security gates.** `scripts/check-console-security.sh` (wired into
  `just check`) enforces that only `console/launcher` and `console/src` name a provider key
  or spawn processes, only allow-listed modules write files, and MoonBack is imported only by
  `console/server`. The API's own tests and the black-box harness cover auth-before-404,
  constant-time token comparison, the allow-listed writes and no-key-in-agent behaviour.
- **Agent downweighting is part of the deployment, not a console switch.** The console's
  owner-attributed quotas and audit trail are guardrails for the operator; they do not isolate
  a hostile agent from the host. See [limitations](limitations.md) and
  [ADR 0005](adr/0005-security-posture.md).

## Runtime profiles and notes

`setup` writes one of these local profiles. The same profiles are selectable through
`LIMES_LAUNCHER=kiri|docker` or `LIMES_LAUNCHER=local` with `LIMES_LAUNCHER_CMD`.

| runtime | probe | launch argv shape | notes |
|---|---|---|---|
| **Kiri** (primary) | `kiri version`; `kiri info`, falling back to `kiri engine status`; `kiri image inspect` | `kiri run -d --user <LIMES_LAUNCHER_USER> …`, `--cap-drop=ALL`, `--security-opt no-new-privileges:true`, `--pids-limit=256`, `--memory=1g`, `--cpus=1`, `--read-only`, `/tmp` tmpfs; no `--userns=keep-id` | Root-equivalent runtime; validated against Kiri 0.3.3 on AlmaLinux 9 (`--user 1000:1000` and `--user 0:0` both work). `LIMES_LAUNCHER_USER=0:0` runs the agent as root. Treat agents as downweighted. |
| **Docker** (fallback) | `docker version`, `docker info`, `docker image inspect` | `docker run -d --user 1000:1000 …`, `no-new-privileges:true`; no `--userns=keep-id` | Runs the agent as `LIMES_LAUNCHER_USER` (default `1000:1000`); host directories must be usable by that uid. |
| **Podman** (supported) | `podman version`, `podman info`, `podman image inspect` | `podman run -d --user 1000:1000 --userns=keep-id …`, `no-new-privileges`; SELinux `:z` on Linux | Rootless keep-id maps the invoking host user; state/workspace ownership needs a matching uid mapping. `LIMES_LAUNCHER_SELINUX` (`auto` = `:z` for Podman on Linux; for Docker/Kiri only when the host reports SELinux) and `LIMES_LAUNCHER_PULL` tune labelling and image policy. |
| **Kubernetes** (advanced) | env-driven only | `kubectl` Pod manifest per session | Not configured by `setup`/`start`; use `LIMES_LAUNCHER=k8s` with `serve`, `deploy/console.yaml`, and [deploying](deploy.md). Soft stop is unavailable; the console deletes the Pod instead. |

All local profiles mount the workspace read-only as a seed, mount the session's own state
directory writable under `/state/sessions/<id>`, mount the per-session human directory
read-only at `/human`, and put the gateway in the agent's network namespace
(`--network=container:<agent>`). Every local launch also mounts the audit ledger's directory
read-write at `/audit` in the **gateway container only** (see [Local launches](#local-launches-the-usage-ledger-and-directory-ownership)); the agent gets neither that mount nor `LIMES_AUDIT_FILE`. The agent talks only to the loopback gateway. Images must be
present locally, or setup can pull one; the runtime's own image policy applies to launches
(`LIMES_LAUNCHER_PULL=auto|always|never`).

## Testing the console

```sh
just moon-check             # type-check the four-module MoonBit workspace
just moon-test              # kernel, gateway, UI and console package tests
just console-test           # console packages' tests only
just moon-console-smoke     # loopback smoke: fail-closed, port 0, auth-before-404, static, body limit, SIGTERM
just moon-console-golden    # 43-case black-box contract against committed golden transcripts
```

The black-box harness lives in [`console/tests/`](../console/tests/) and drives the real
binary over loopback with fake runtimes. `just moon-console-golden` — run by CI and release
alongside `just moon-console-smoke`, but not inside `just check` — compares the MoonBit binary
with the 43-entry golden store in `console/tests/golden/`: 35 transcripts captured from the
Rust console before it was removed, plus eight recorded from the candidate
(`startup/startup_fail_closed` after the single-operator change, the three `local_create*`
launcher cases after the local-audit/Kiri `--user` change, the two `tools_*` cases for the
tool-artifact metadata, `launcher/local_create_idempotent` for the control-plane `request_id`,
and `write/messages_idempotent` for the human-channel `request_id`). The manifest records each case's `recordedFrom` provenance;
`console/tests/run.sh` defaults to that golden mode when no oracle binary is present. New or
intentionally changed cases are recorded from the candidate with `--record-golden --case/--group`
([ADR 0024](adr/0024-candidate-recorded-goldens.md)); the oracle modes (`--oracle-bin`,
`--write-golden`, `--oracle-only`) remain for an externally supplied Rust console binary. `--strict-runtime-protocol` makes runtime-protocol diffs fatal; they are
advisory by default because the MoonBit launcher performs the inspect/pull preflight. See the
[harness README](../console/tests/README.md) for options, exit codes and coverage.

## Troubleshooting

| symptom | what it means / what to do |
|---|---|
| `the config directory … is the same directory` / `is inside the console home` / `the provider key file … is inside the console home` / `the console home … is inside the config directory` | The config dir and key must live outside `LIMES_HOME`, and the home must not sit under the config dir. Move one (for example keep the default `~/.config/limes` and `~/.limes`) or set `--config-dir`. |
| `no config.json at …` (the error says to run `limes-console setup` first) | `start` needs a config written by `setup` in the same config dir (`--config-dir` / `LIMES_CONSOLE_CONFIG_DIR`). |
| `no provider key` / empty key | Run `setup` with `--key-file FILE` or a non-empty `LIMES_API_KEY`, or place `provider.key` in the config dir. For `serve`, set `LIMES_PROVIDER_KEY_FILE` or `LIMES_LAUNCHER_KEY_SECRET` (K8s). |
| `could not run "kiri"` / `probe timed out after 10000ms` / `engine is not ready` | The runtime is not on `PATH`, or its engine/VM is not running. Start it, check the command with `LIMES_LAUNCHER_CMD`, or pass `--runtime` to setup. A probe is bounded at 10 s. |
| `image "limes:dev" is not present` | Build it with `just image`, or rerun `setup` without `--no-pull` to pull it. `start` never pulls. |
| `no built UI found` / `is not a directory containing index.html` | Run `just ui` from the repository root, or pass `--ui-dist` / set `LIMES_UI_DIST` to the directory holding `index.html` and `app.js`. |
| `could not listen on …` | The address is in use or invalid. For `start`, rerun `limes-console setup --listen 127.0.0.1:18991` (the address is stored in `config.json`); for `serve`, set `LIMES_CONSOLE_LISTEN`. `127.0.0.1:0` lets the OS choose and prints the port. |
| The browser did not open | Use the printed base URL and paste the printed token into the page. Openers are best-effort; `--no-open`/`LIMES_NO_BROWSER=1` disable them. |
| The token was lost, or a page says 401 | `start` prints a new token on every run and does not persist the old one; restart `start` and use the new token. `serve` takes its token from `LIMES_CONSOLE_TOKEN`. |
| `LIMES_CONSOLE_TOKEN is not set` | You ran `serve` (or no command) without a token. Use `start`, or set `LIMES_CONSOLE_TOKEN` for the env-driven mode. |
| `permission denied` writing `sessions/` or `/human` | The container user and the home files disagree. Kiri/Docker run as `LIMES_LAUNCHER_USER` (default `1000:1000`); Podman adds `keep-id`. A root console on Linux chowns the session/ephemeral/audit directories (a failed chown fails the start); a non-root console does not, so its uid must own the directories or match the mapping. Adjust `LIMES_LAUNCHER_USER` or run the console as the matching user. |
| A Kiri launch behaves like root unexpectedly | Check `LIMES_LAUNCHER_USER`: it defaults to `1000:1000`, and `0:0` deliberately runs the agent as root. Kiri is still root-equivalent; treat any Kiri-launched agent as downweighted and do not expose host secrets. |
| `could not give … to …: chown exited …` | A root-run console could not hand the host directories to the container users. Use a numeric `LIMES_LAUNCHER_USER` such as `1000:1000` (or `0:0`), or run the console as that user instead of root. The start stops before any container runs. |
| `LIMES_AUDIT_FILE` errors (`is empty`, `must name a ledger file`, `would mount the filesystem root`, `is or contains LIMES_HOME`, `is inside LIMES_HOME … but is not under`) | The local audit mount maps `LIMES_AUDIT_FILE`'s parent directory to `/audit`. Use a file path under `<home>/audit/` (default `<home>/audit/usage.jsonl`; subdirectories of `<home>/audit` are allowed) or in a directory outside `LIMES_HOME`; not a directory, a trailing slash, `/`, the home itself or an ancestor of it, or another in-home directory such as `sessions`, `ephemeral`, `human`, `workspaces` or `audit2`. Relative paths resolve against the console's working directory. |

`limes-console --help`, `limes-console setup --help` and `limes-console start --help` print the
same contract the parser enforces.

## What this page does not cover

- **Installers and signed binaries.** There are none for the console: it is built from source
  and shipped as container images. No checksum/signature/package claim is made here.
- **Real-runtime coverage.** Verified on an AlmaLinux 9.9 host with Kiri 0.3.3: the non-root
  `setup`/`start` flow end to end (fresh `limes:dev`, local HTTP mock provider, status `done`,
  meta/transcript/events, console audit, DELETE cleanup), a root console with the default
  `1000:1000` user (1000:1000 session directories and a hash-chained
  `home/audit/usage.jsonl`) and with `LIMES_LAUNCHER_USER=0:0`, and the image's gateway over
  HTTPS. Still unverified: a real provider model over HTTPS (no key was used; the provider
  was a local HTTP mock), real Docker/Podman/kubectl runtimes, Kubernetes or Kiri k3s, a
  desktop browser, Windows, and installers/signed binaries. See
  [limitations](limitations.md) and the [Kiri console deploy guide](kiri-console-deploy.md).
- **Windows native behaviour.** The Windows branches (paths, `%APPDATA%`, `.exe`/`.cmd`/`.bat`
  launching, browser `cmd.exe` opener, console control events) are implemented from the plan
  but have not been exercised on a Windows host here.
- **Kubernetes through setup/start.** Use the env-driven `serve` path and
  `deploy/console.yaml` as described in [deploying](deploy.md#the-console-optional).
- **Operator label, quotas, retention and audit details.** They are unchanged by the local-first
  commands and documented in [the console](../console/README.md).

## Related

- [The console](../console/README.md) — API, launchers, hard contract, MoonBack notes.
- [Deploying](deploy.md#the-console-optional) — Compose, Kubernetes and the console image.
- [Console on kiri](kiri-console-deploy.md) — building the UI/image and deploying locally.
- [Operations](operations.md) — the runtime, the terminal door and the environment.
- [Honest limitations](limitations.md) — what is not proven yet.
- [ADR 0010](adr/0010-moonbit-console.md) — the MoonBit console decision.
