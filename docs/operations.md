# Operations: running, steering, moving

## Running in a container

For a deployment — Compose, Kubernetes, or podman without a cluster — see
[deploy](deploy.md). This section is the same arrangement, spelled out as flags.

## The console container: setup, start, down

The console server always runs in a container ([ADR 0030](adr/0030-containerized-console-and-socket-launcher.md)).
On one host the host entry starts the console container and the console creates sessions
through the **socket launcher** (the Docker-compatible Engine API over a Unix socket); on
Kubernetes the same `limes-console:dev` image runs as a Deployment with `LIMES_LAUNCHER=k8s`.

| host entry | commands | what it does |
|---|---|---|
| Linux (Docker / Podman / Kiri) | `limes-console setup`, `start [--detach]`, `down`, `bridge` | `setup` probes the runtime in the order kiri → docker → podman, resolves the socket, checks/pulls the session image and the console image, writes `config.json` + `provider.key`; `start` creates and starts the `limes-console` container on `limes-console-net`, waits for health, prints the URL and one-time token, opens the browser and blocks (or returns with `--detach`), and starts the local host bridge (P2; `bridge` is the host-owned subcommand); `down` stops the recorded bridge and removes the owned console container |
| Windows / Kiri | `node tools/limes-launcher/limes-launcher.mjs up`, `status`, `down`, `bridge` | creates the same console container through Kiri's WSL socket with `LIMES_LAUNCHER=socket` + `LIMES_LAUNCHER_PROFILE=kiri`; `up` replaces the owned container and rotates the token, starts the detached bridge child, `down` stops the bridge and removes only the console container |
| Kubernetes | `deploy/console.yaml` / Kustomize overlays | the `limes-console:dev` Deployment runs `serve` with `LIMES_LAUNCHER=k8s`; the console Service is the internal lease URL; **no host bridge** (`host_bridge: null`) |

The host entry does not serve the console and does not touch session containers beyond what
the console's launcher does. The keystones of the shape:

- **Runtime and socket.** `LIMES_LAUNCHER_PROFILE=kiri|docker|podman` selects the socket
  launcher profile; `LIMES_LAUNCHER_SOCKET` on the host (and `/run/runtime.sock` inside the
  console container) is the Engine API socket. Docker defaults to `/var/run/docker.sock`,
  Podman to `$XDG_RUNTIME_DIR/podman/podman.sock` (or `/run/podman/podman.sock`). Kiri on
  Linux needs an explicit `--socket` / `LIMES_CONSOLE_SOCKET`; Windows/Kiri is
  `limes-launcher`'s job.
- **Network.** The console container is on `limes-console-net` as `limes-console`; every
  session's agent + gateway pair joins the same network. The gateway reaches the console at
  `http://limes-console:18991` and the operator-run toolhost at
  `http://limes-toolhost:19876/mcp`. Keep the toolhost on that private network.
- **Mounts and user.** The state home is `/state` read-write, the config directory (key,
  registry, secrets) `/config` read-only, and the socket `/run/runtime.sock` read-only. A
  root bootstrap runs the console as `0:0` and applies the existing root chown rules (session
  and ephemeral dirs to `LIMES_LAUNCHER_USER`, the audit dir and an existing ledger to
  `1000:1000`); a non-root bootstrap runs the console as the host uid:gid, adding the socket
  group on Docker/Kiri, and Podman uses `--userns=keep-id` instead. SELinux uses the same
  `auto|on|off` rule as the launcher; a custom `LIMES_LAUNCHER_USER` selects the agent uid
  (default `1000:1000`, `0:0` runs the agent as root). The audit file is fixed to
  `/state/audit/usage.jsonl` inside the container, so the ledger stays under `/state`; the
  operator label, quotas and retention (`LIMES_CONSOLE_TOKEN_USER`,
  `LIMES_MAX_SESSIONS_PER_OWNER`, `LIMES_MAX_SPEND_USD_PER_OWNER`, `LIMES_RETENTION_DAYS`)
  are forwarded from the host when set.
- **Soft stop.** For a socket session, `POST /api/sessions/{id}/stop` sends
  `POST /containers/<agent>/kill?signal=SIGUSR1` through the Engine API; the agent
  container's PID 1 is `limes`, so the human-stop listener fires and the in-flight command's
  process group exits 130. The capability `stop_command` is true for a running socket session.
  **Kubernetes stays 501** (delete the Pod instead); the legacy host-CLI `local` backend
  keeps `host.pid` + `SIGUSR1`. The public API contract is
  [the console](../console/README.md); the flags, mounts, config schema and troubleshooting
  are [local-first](local-first.md).
- **MCP and the toolhost.** The console owns the registry file mounted read-only at
  `/mcp/registry.json` (`LIMES_MCP_CONFIG_FILE` on the host) and per-server secrets at
  `/mcp/secrets` (`LIMES_MCP_SECRETS_DIR`), and gives the gateway the internal URL/token
  and `LIMES_MCP_SESSION_TOKEN`; hot reload is unchanged. The toolhost is operator-managed
  (`limes-toolhost:dev` on `limes-console-net`); the console never starts it. On K8s the same
  env names point at Service names.

`limes-console serve` remains the env-driven in-container server entry; `setup`/`start` are the
host bootstrap. The legacy `LIMES_LAUNCHER=local|kiri|docker|podman` host-CLI launcher and
host-run `serve` still work for compatibility and tests but are not a deployment shape.

## Local host bridge

Since v0.20.0 (**P2** of [ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md),
protocol and limits in [ADR 0034](adr/0034-local-host-bridge.md)) the **local host entries**
start a small loopback HTTP service — the **host bridge** — that lets a person pick a local
folder in a host-owned native picker, snapshot it into a session as uploads, and save chosen
artifacts/changed files back into a chosen folder. The operator flow (Open a folder… / Save
to folder…, skip/secret rules, changed-since-snapshot) is in
[local-first](local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder); this
section is the service, lifecycle and env view.

**Lifecycle and state.** The bridge is host-owned and local-only:

- **Linux:** `limes-console start` (and `start --detach`) mints a fresh token, launches
  `limes-console bridge` as a detached child, waits up to 5 s for `<home>/host-bridge.json` and
  `/health`, and passes `LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` into the console
  container only when the bridge is up. Foreground `start` stops the bridge it started on
  exit/SIGINT/SIGTERM; `--detach` leaves it for `down`; a bridge recorded from a previous run
  is stopped before a new one starts. `down` stops the recorded bridge (best-effort, even when
  the console container is already absent) and removes the state file. `down` SIGTERMs the
  recorded pid without a command-line/pid-reuse check, so keep the state file in the state root
  and let `down` manage it. A bridge that fails to start only warns: `start` continues without
  bridge env and `GET /api/host` reports `host_bridge: null`.
- **Windows/Kiri:** `up` already returns after `/api/health`, so the bridge is a detached child
  outliving `up` (internal `bridge` command, standard-library Node); `down` stops the bridge
  **before** touching the container, even when the container or Kiri is unavailable; `status`
  output is unchanged. `up` stops a stale bridge recorded in the state file before starting a
  new one and stops the bridge it started if the container start is rolled back. A WSL-path
  `--state-dir` maps to `\\wsl.localhost\<distro>\...\host-bridge.json` for the Windows Node
  child. `up`/`down`/`status` remain Windows-only; the internal `bridge` command is pure Node
  and cross-platform (tests run it on Linux with a scripted picker).
- **State file:** `<home>/host-bridge.json` (`0600`, written atomically by the host entry),
  `{"pid":<int>,"url":"http://127.0.0.1:<port>","origins":[...],"started_at":<sec>}`. It
  contains **no token**, no folder path and no grant. `down` removes it; a dead bridge with a
  stale state file is cleaned up on the next `start`/`up`/`down`. It is process state, not
  session data: back it up only if you want to reproduce a running bridge (you normally do
  not).
- **`bridge` directly:** `limes-console bridge [--listen ADDR] [--allow-origin URL[,URL...]]
  [--picker CMD] [--state-file FILE]` (token from `LIMES_HOST_BRIDGE_TOKEN`, required). It
  binds `127.0.0.1` only (`--listen` refuses `[::1]`/other hosts), prints
  `limes-host-bridge listening on http://127.0.0.1:<port>` (no token), and removes its state
  file on clean SIGTERM. `--allow-origin` accepts a comma list and may be repeated; `--picker`
  overrides `LIMES_HOST_BRIDGE_PICKER`. Use it for diagnosis/tests; `start` supplies the flags.

**Console env and `/api/host`.** The bridge URL/token reach the console container **only** as
`LIMES_HOST_BRIDGE_URL` (`http://127.0.0.1:<port>`) and `LIMES_HOST_BRIDGE_TOKEN` (64
lower-case hex). Both empty/unset → bridge off; both set → on; a partial pair, a non-loopback
URL or a malformed token is a startup error naming the variable (never the value), and the
config Debug output redacts the token. The authenticated `GET /api/host` returns
`{"files": <bool>, "host_bridge": null}` or
`{"files": <bool>, "host_bridge": {"url":"http://127.0.0.1:<port>","token":"<64hex>"}}`; it is
never in `/api/health`, logs, errors, audit, DB rows, launch records, session env or catalogs.
**K8s, remote consoles and `serve` without the env stay `host_bridge: null`** — no Kubernetes
manifest, Secret, env or volume is added for the bridge. `start`/`up` do not pass the bridge
token to sessions.

**Picker and limits (host-side).** The bridge asks its host picker for a directory; the
browser never supplies a path (`POST /grants` refuses `path`/`root`/`folder`). On Linux the
default is `zenity --file-selection --directory`, then `kdialog --getexistingdirectory`; on
Windows it is a PowerShell `FolderBrowserDialog`. A host can override the picker with
`LIMES_HOST_BRIDGE_PICKER` (or `--picker CMD`), which is also how headless hosts and tests
supply one; without any picker `POST /grants` returns `503` naming the missing picker. Cancel
is `200 {"cancelled":true}`; a second concurrent picker is `409`. Snapshot limits are read by
the bridge process from `LIMES_HOST_BRIDGE_MAX_FILES` (default `200`),
`LIMES_HOST_BRIDGE_MAX_BYTES` (default `134217728`, 128 MiB) and
`LIMES_HOST_BRIDGE_MAX_FILE_BYTES` (default `33554432`, 32 MiB); over a limit is `413` before
any bytes move, and an export write over 32 MiB is `413`. The three limit variables are read
by the bridge child: unset/blank uses the defaults; a value must be an integer
`1..2147483647`, and `0`, a negative or a non-integer is a startup error naming the variable
(Linux and Windows/Node alike). These are separate from the console's `FileLimits` (both
apply); the Windows launcher reads the picker/limit variables for its bridge child but still
does not forward the nine console `LIMES_MAX_*` variables.

**No DB rows, no audit action, no folder paths.** Grants are in memory only (at most 64
live, oldest evicted; ids 32 lower-case hex; restart loses them). The bridge never reads or
writes `console.db`, never touches `audit/`, and holds no console token or provider key; no
folder path, destination name, grant or bridge token is stored in the DB, audit, logs or
launch records. `console.db` stays **schema v4** (no migration) and the eleven console audit
actions are unchanged: **Open a folder** enters through the existing upload/create path (the
`attach` audit is recorded by Create as before; staging uploads themselves are not audited);
**Save to folder** fetches artifacts through the existing `GET /api/sessions/{id}/artifacts/{aid}`
route (audited `artifact_download`) and changed files through the workspace download route
(unaudited as before); the bridge's writes into the person's chosen folder happen on the host
and are **not console audit rows**. The console server remains read-only/no-spawn and never
calls the bridge. See [Session files and outputs](#session-files-and-outputs) for the file
facts and [limitations](limitations.md#local-host-bridge-p2) for what the bridge does not do.

**Write and read facts.** `POST /grants/{id}/plan` writes nothing; on Linux `overwrites`
includes any existing target, including a changed-since-snapshot one (also listed in
`changed_since_snapshot`). Writes are atomic (temp file in the destination dir, fsync, rename),
create missing parent directories under the destination, preserve the relative path, and
refuse a target that is a directory, a symlink, or has a symlink/file parent; a relative,
normalized path only (no `..`, absolute path, backslash, NUL, or — on Windows/Node — `:`/drive
prefix). Export does not apply snapshot skip rules; snapshot reads allow `:` only when it is
exactly a manifest entry. The skipped list is the first 200 entries in byte-sorted order, with
`truncated: true` and a final `{path:"…", kind:"file", reason:"truncated"}` when more exist. A
manifest file that was removed or replaced by a symlink is the same `409` changed fact on read.
Non-ASCII characters in a downloaded file's `Content-Disposition` filename become `_`.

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
| Bridge is running but the page shows no Open a folder / Save to folder | Confirm `GET /api/host` reports both `files: true` and a `host_bridge` object (the controls need both), reload the page after `start`/`up`, and check the browser console for a CORS/Origin refusal (the bridge only allows the console origins `start`/`up` passed). |

## Where the session lives

The shipped manifests give the session its own volume: the agent's `LIMES_HOME` is `/state`
(the `limes_state` named volume in Compose, an `emptyDir` in the Kubernetes Pod), while the
project tree is `/work`. That split is the point — the model's commands can write the
workspace, so a session record kept under `/work` could be rewritten by the model, and
deleting the workspace would delete the record. Deleting `workspace/` therefore does not
delete session records: `limes sessions`, `show`, `ship` and `adopt` read that volume,
and a record can be read from the host with `LIMES_HOME=<the mounted state volume>` and
`limes sessions` (then `limes show <id>`), or followed live with `limes watch`.

The manual `podman run` below and `deploy/container/run.sh` still keep session state inside the
mounted workspace; use the manifests for the separated layout.

### The published image

Every `v*` tag is built by [release.yml](../.github/workflows/release.yml), smoke-tested, and
pushed to GitHub Container Registry with `:<version>`, `:<major.minor>`, `:latest` and
`:sha-<short>`; a manual run publishes `:edge`. A pre-release tag gets only its own version,
so `latest` and the `major.minor` alias always point at a stable release. The workflow attests provenance for the push, so
the digest can be verified rather than trusted:

```bash
docker pull ghcr.io/xudaotutou/limes:latest
cosign verify-attestation --type slsaprovenance \
  --certificate-identity-regexp '^https://github.com/xudaotutou/limes/' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/xudaotutou/limes@sha256:<digest>
```

The v0.16.0 image remains under the pre-rename GHCR package and is verified under the
pre-rename cosign identity: an old tag does not move between packages, so pin the old
digest or the old package if that is what runs. [The rename](rename.md) maps the two.

The image is amd64 only: the host is a musl cross-build and the gateway is a MoonBit native
build through the system C compiler, so an arm64 image needs a separate toolchain job rather
than a matrix.

**How publishing works.** The workflow follows the official GitHub pattern: `build-push-action`
builds and pushes, `metadata-action` derives the tags and labels from the ref, `login-action`
authenticates. The image carries `org.opencontainers.image.source`, and that label is what
GHCR uses to link the package to this repository — a package pushed without it is not linked,
and `GITHUB_TOKEN` may only write a package that is linked. That is the whole reason the first
publish of a tag can be refused with `denied` while the token itself is fine.

If a package with this name already exists and belongs somewhere else, the label cannot
re-link it. Either delete it (the next publish recreates it, linked) or add a repository
secret `GHCR_TOKEN` holding a PAT with `write:packages`, which the workflow prefers over
`GITHUB_TOKEN`.

In a rootless container, with the credential outside the sandbox:

```bash
just image
LIMES_API_KEY=... ./deploy/container/run.sh "inspect this repository"
# WORKDIR=/srv/project SESSION=nightly LIMES_MODEL=... ./deploy/container/run.sh "..."
```

`deploy/container/run.sh` starts two containers that share a network namespace and nothing else:
the agent (`uid 1000`, `--cap-drop=ALL`, `--security-opt no-new-privileges`, read-only root
filesystem with a 64 MB `/tmp`, and the availability ceilings below) and the gateway holding
the key. Before starting, it scans the mounted directory with `scripts/workspace-scan.sh` and
warns about credentials it finds; `STRICT=1` refuses to start instead. The agent gets `LIMES_LLM_PROXY=1` and no key at all; the gateway
answers on `127.0.0.1:18990` and forwards to the provider. Both are the same image, started
with different entry points.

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

Passing `-e LIMES_API_KEY` to the agent container still works and is **discouraged**: the
model's own commands run as the same uid, so they read that variable either way — inherited,
or from `/proc/<pid>/environ` of the host process. Clearing the child's environment does not
help, because the parent's is still readable (measured; see
[ADR 0003](adr/0003-isolation-gateway.md)). Where the key is must be verifiable, not
assumed: `limes doctor` prints `credential: no key here (credential gateway)` when a gateway
holds it, and `credential: key in this process` plus a warning naming both routes to it when
it is in the run's own environment.

`limes doctor` also says how much of the process table a command can see: the line after
`processes:` is `commands:  own PID namespace` when the host permits nested namespaces, and
`commands:  shared PID namespace` when it does not. Each `bash -lc` is wrapped in its own
user+PID namespace with the busybox applet the image already carries
(`busybox unshare -U -p -f --mount-proc`): `ps` shows only that command, `kill -0` on a
process outside it returns `No such process`, and the files it writes are still owned by
uid 1000 (inside the namespace `id` reports `nobody`, because the uid is unmapped). The
process-group semantics do not change — the wrapper is the group leader, so a deadline still
kills the whole group, and an escapee dies with its command's namespace instead of being
swept later. It costs +1.38 ms per command (300 × `bash -lc "echo hi"`: 6.85 → 8.23 ms on
AlmaLinux 9 + podman 5.8.2), it separates process visibility only (the filesystem and the
network stay shared), and a host that forbids nested namespaces degrades to the shared
namespace instead of failing — [ADR 0004](adr/0004-execution-boundary.md) records the
process-isolation revision. Which mode is active is reported, not assumed;
`LIMES_ISOLATE_COMMANDS` is described under [Commands](#commands).

The image is Alpine + three **statically linked** Rust binaries (`limes`, `limes-mcp`,
`limes-audit`) + the dynamic-musl MoonBit gateway (the image installs `libssl3`, which the
gateway dlopens at its first `https://` request; see [gateway/README.md](../gateway/README.md))
+ both harness components. The size that ships is the size of the next tag's build (the
previous static-gateway image measured 28.5 MB on disk, 12.2 MB compressed). It runs as UID
1000 with no daemon inside. `limes` embeds
wasmtime, so there is no `wasmtime` CLI in the image (it existed for the removed shell
driver); `git`, `curl`, `jq` and a MoonBit toolchain are absent too — the host uses `ureq`
and `serde_json`, so this image stays free of version control. A task that wants version
control uses a separate, manually built image instead: `limes:toolbox` (Alpine + bash +
jj 0.48.0 added, deliberately no git, 63 MB) built by `just image-toolbox` — it is built FROM
the shipped image, so the runtime, entrypoint, uid and env are the same —
it is not part of `just image`, `just check` or a release, and it is described under
[Version control in a session](#version-control-in-a-session) and in
[ADR 0007](adr/0007-tools-and-verification.md). `bash` stays — that is how model commands
run. Measured on a real AlmaLinux 9 host with podman 5.8.2: `version`, `doctor`, a
scripted session, a background task, a keyless session through the gateway, and the hardened
flag set all run inside the container. The current image was also run on AlmaLinux 9 with
Kiri 0.3.3 for the console flow and the gateway's HTTPS smoke (see [verification](verification.md)).

Licence: the project is Apache-2.0 — the root `LICENSE` is the licence text, and `NOTICE`
carries the attribution and the bundled third-party licences (the vendored
`kernel/async-core` async runtime, which keeps its own Apache-2.0 copy, and wasmtime,
Apache-2.0 with the LLVM exception). Keep `LICENSE` and `NOTICE` with the image when it is
mirrored or redistributed.

## What the limits are for

Three different things get called "hardening". They are not the same, and only one of them is
about keeping data in:

| class | flags | what it does | what it does not do |
|---|---|---|---|
| **availability** | `--memory`, `--cpus`, `--pids-limit`, tmpfs size | keeps the host up when a command misbehaves | does not stop exfiltration; a leak needs no memory |
| **blast radius** | `LIMES_MAX_TASKS` (8), `LIMES_MAX_SUBAGENTS` (4), `LIMES_MAX_SUBAGENT_DEPTH` (2) | bounds how many independent actors one session can create, and keeps it observable | does not bound what they spend — the tree budget does |
| **economic** | `LIMES_MAX_COST`, `LIMES_PRICE_*` | bounds what one **session tree** may spend: every agent in it charges one counter (`crates/host/src/budget.rs`), and `meter.cost-micros` reports the tree's spend | does not price a call before it is made, so the tree can overshoot by at most one in-flight call per agent |

The security properties come from the layers above these: no credential in the sandbox
(the gateway), and a workspace with nothing secret in it (the scanner).

## Session ids

A session id is a single path component: no `/`, no `..`, no leading dot, at most 128 bytes.
`run --session`, `show`, `ship` and `adopt` all refuse anything else, and `adopt` refuses it
*after* reading the bundle's manifest, because that id came from another machine.

This is a boundary, not pedantry: `adopt` deletes the destination before moving the bundle in,
so an unchecked id from a hand-written bundle is an arbitrary write and an arguably worse
delete. The check is `sessions::validate_id`, and a test builds a bundle that names `../../`
to prove the target survives.

## The credential gateway

The model runs `bash -lc` in the sandbox, so anything that process can reach, the model can
reach. That includes its environment: with `LIMES_API_KEY` in it, one command —
`env | grep LIMES_API_KEY` — reads the key and, because the sandbox has network access,
could send it anywhere. Dropping the variable is not a fix either: a process can read the
environment of another process with the same uid through `/proc`, so the key has to leave
the sandbox, not just its argv. Two things are true and worth stating separately: commands no
longer inherit the key variables at all (`crates/host/src/agent_host.rs::command_env` removes them,
measured by `tests/capability_tests.sh`), and a same-uid process can still read `/proc` of the
host — which is why the deployment form, not the runtime, is the boundary.

So it does. `limes-llm-gateway` is a second, small process that receives a short-lived
provider lease (or the legacy configured key) and shares only the agent's network namespace:

| | agent container | gateway container |
|---|---|---|
| runs | `limes` (the loop, commands, sessions) | `limes-llm-gateway` (HTTP forwarding) |
| holds | processes, disk, budget | the provider credential for one request (a console lease, or legacy config) |
| credentials | none (`LIMES_LLM_PROXY=1`) | a per-session lease from the console, or the legacy `LIMES_API_KEY`/`LIMES_GATEWAY_KEY_FILE` fallback |
| talks to the model | `POST 127.0.0.1:18990/v1/...` | the provider |

The gateway is not in the action path. It adds `Authorization` (or `x-api-key` and
`anthropic-version`), optionally injects `LIMES_API_TAGS` into an OpenAI body, forwards the
request, and returns the provider's status and body unchanged — a 429 stays a 429, because
retrying is the agent's job and retrying in two places would double the wait. It has no
allowlist, no rewriting and no approval step; it never runs a command or reads the
transcript/workspace, and writes only its own usage ledger. In console-leased mode it holds
no key at rest; the legacy mode may read an operator-supplied key file or environment value.

For HTTPS the MoonBit runtime calls `dlopen("libssl.so.3")` at the first request, so the
gateway binary must match the target's libc/OpenSSL: `build/gateway/limes-llm-gateway` is the
dynamic-glibc artifact for the host and tests, and `build/gateway/limes-llm-gateway-musl` is
the dynamic-musl artifact the Alpine image copies (the image installs `libssl3`). A static
glibc gateway crashed in the loader on AlmaLinux 9 and in the Alpine image; see
[gateway/README.md](../gateway/README.md) for the root cause, the per-target guidance and the
offline HTTPS smoke.

Settings live where they belong: model, base, retries and context limit are the agent's
(`LIMES_MODEL`, `LIMES_LLM_PROXY`, `LIMES_API_BASE`); the credential, style and tags are the
gateway's.

**What this does not fix.** The gateway shares the network namespace, so the same transport
that reaches the provider also reaches the internet: command egress is still open. Closing
it needs either a per-command network namespace (`unshare -n` is denied inside the container,
measured) or a microVM platform that supplies egress control. It is listed as a limitation
rather than implied to be solved.

The gateway is also 27 gateway checks of its own — see [Verification](verification.md) — and
the decisions, measurements and rejected alternatives are in
[ADR 0003](adr/0003-isolation-gateway.md).

## Watching and steering a run

`limes run` writes progress to stderr while it works, and every session keeps its state on
disk. The console and the terminal commands below read that same session directory and add
the one thing a reader cannot do: talk back.

The split is a contract: **stdout carries the summary and nothing else**, so
`limes run "…" > summary.txt` is safe to script; **stderr carries what is happening**, one
line per event, so a person watching a ten-minute run sees it move:

```
limes: turn 1 · ctx 2.4k/128.0k · 2.4k in / 39 out · $0.0004
limes: $ sleep 0.5; echo built
limes: turn 2 · ctx 2.4k/128.0k · 4.8k in / 78 out · $0.0008
limes: $ echo a   (2 commands, concurrent)
```

Commands are folded onto one line and bounded, so a heredoc shows what it builds instead of
`cat <<'EOF'`. `LIMES_QUIET=1` silences all of it — for a cron job, or when a caller only
reads the summary. In a container the same lines arrive in `podman logs`, because they are
not gated on a terminal.

Two writers, one surface each — this is the point, not a detail:

| who | file | why |
|---|---|---|
| the model | `memory/transcript.json` | it reads the file at the top of a turn and writes it back after the reply, so a second writer would be silently overwritten |
| a person | `human/inbox.jsonl` | append-only; the guest drains it at a turn boundary and the lines arrive as `[human] ...` |
| a person | `human/files/<relpath>` | P1a human files attached through the console to a running session; read-only at `/human/files/<relpath>` in the agent; never written by the model |
| a person | `<session>/host.pid` (SIGUSR1) | the running host publishes its pid there; `limes stop` and the legacy local console signal it; the socket launcher instead sends the same signal through the Engine API (`kill?signal=SIGUSR1` to the agent container, where `limes` is PID 1). The host kills the command's process group and returns exit 130 as a normal tool result, so the run continues |
| the host | `<session>/log/live-command.txt` | a transient tail for `limes watch`: created at command start with `$ <shell>`, appended as output arrives, removed when the command ends; best-effort display state, not evidence |

The console's message endpoint and `limes say` append to the inbox; both accept an optional
`request_id` (`limes say <id> <text> --request-id KEY`,
`POST /api/sessions/{id}/messages {"text": …, "request_id": …}`). The key is recorded in
`requests.jsonl` beside the inbox (one `{"request_id":"…"}` line per key, per session); a
repeated key returns the first result without appending (`{"ok": true, "replayed": true}` on
the API; `already recorded for <id> (request_id KEY); nothing appended` on the CLI). Keys are
opaque, 1–128 bytes, and cover sequential retries only; a new intent needs a new key. A line
a person writes by hand into `inbox.jsonl` carries no key and is never deduplicated. The
host's stop action and
`limes stop` read the pid published in `<session>/host.pid` and send SIGUSR1. The brake is a
signal, not a file: a model's command runs with the same uid and can write anywhere in its
session directory, so a writable `stop` file let it forge the person's brake (exit 130 plus
`[stopped by the human]`). Writing a file named `stop` now does nothing. No reader writes a
transcript, and a session is started only by a person — with `limes run`, or by the console
through its configured launcher.

The brake is still a signal, but how it reaches `limes` depends on the launcher. `limes stop`
and the legacy host-CLI `local` launcher use the pid published in `<session>/host.pid` and
therefore need the sender and host to share a PID namespace — that is true for a host run and
for `deploy/container/run.sh`. A single host's **socket launcher** does not share one: the
agent container runs `limes` as PID 1, so the console sends `POST
/containers/<agent>/kill?signal=SIGUSR1` through the Engine API and the same listener fires
([architecture](architecture.md#soft-stop-by-launcher)). A Kubernetes Pod is a namespace of its
own, so soft stop stays 501 there and `DELETE /api/sessions/{id}` is the stop.

### The terminal door: watch, say, stop

The console needs a browser and a token. For a run over SSH, in a script, or on a machine
where only files and `limes` exist, the same three things are small commands:

```bash
limes watch <id>          # the timeline plus live command output; exits when the session ends
limes watch <id> --json   # one JSON object per row or live read, for a pipe
limes say <id> "use make -j4"    # append one line to the person's side
limes stop <id>           # ask the host to stop the command in flight
```

`watch` prints what the host saw — the model's steps, the commands and their exit codes from
`exec.jsonl`, the turn status — and then polls every 300 ms. While a single foreground command
is running, the host keeps the raw output in `<session>/log/live-command.txt` (created with
`$ <shell>` at the start, removed when the command ends; background tasks write their own
`log/tasks/<id>.out`, and concurrent batch commands do not share one live tail); `watch` tails
that file with an offset that resets when the file is truncated or removed. In text mode it
prints the new bytes raw; with `--json` it prints one JSON object per read of new output,
`{"kind":"live","detail":"<text>"}`, in which `detail` may hold more than one chunk if several
arrived between polls. The timeline rows still print as before, so the final command row
repeats the output the live tail already showed — expected for a tail, not a duplicate
command. `watch` returns when the session is no longer running and two
consecutive polls bring nothing, so `limes watch "$id" | grep '^\$ '` is a command log and
`limes watch "$id"` is a tail. `say` writes through
`limes_session::send_human` and `stop` calls `limes_session::Session::request_stop`; the
MoonBit console API applies the same resolution and stop rules in `console/session`. A message
to a session the console started lands in `<home>/human/<id>/`, where that session's host
actually reads it.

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

A resumed session keeps its record: `started` never moves, and turns, tokens and cost
accumulate across runs instead of being reset. A run stopped with Ctrl-C is recorded as
`interrupted` (exit code 130) after the host kills whatever was running — the in-flight
command's process group and every background job — so the record never says `running` for
something that is gone.

What travels is **session state**; the project tree is a different volume. In the shipped
deployments the two are separate mounts (`/state` for the session, `/work` for the tree), so
deleting or replacing the workspace leaves the record, and the record is what a bundle moves
to the next node. A bundle carries a manifest with a sha256 per file, and `adopt` refuses a
bundle that does not match it. There is no scheduler or service discovery — several sessions
are several processes, and that is stated plainly rather than implied.

## Session files and outputs

A console session can be created with uploaded files, a **Git repository** or a **Project**,
receive **human files** while running, keep deliverables as **artifacts**, export a patch and
push a branch — P0/P0.1, **P1a** and **P1b** of
[ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md); the operator walkthrough,
limits and UI views are [local-first](local-first.md#files-and-outputs). The files live in the
same session state root as the record:

```text
$LIMES_HOME/
  console.db (+ -wal, -shm)                        SQLite WAL (schema v4): launches, console_audit,
                                                   file_sessions/sources/human_files/artifacts metadata,
                                                   projects, Git source columns (url/ref/commit),
                                                   tools/tool_builds/capability_grants/control_events
  tools/candidates/<tl_id>/                        proposed tool manifest + entry (host-owned; 0755/0644)
  tools/active/<name>/                             materialized active DB tools (read-only for the operator
                                                   toolhost; removed on revoke)
  mcp/catalog.json, mcp/catalogs/<session>.json    global and per-session MCP catalogs (derived; the
                                                   registry file and secrets stay outside <home>)
  uploads/<upload-id>/meta.json, blob              staging before create or human-file attach (TTL, 1 h)
  files/<session>/artifacts/<artifact-id>/<relpath>  snapshot blobs of outputs/, declared and pinned files
  files/<session>/*.json.imported                  legacy metadata imported once (inert)
  human/<session>/inbox.jsonl                      the human channel (messages)
  human/<session>/files/<relpath>                  human files (0755 dirs, 0644 files, readable by
                                                   the agent at /human/files/…; mount read-only; not secret)
  human/<session>/project.md                       P1b project instructions (operator-authored; read-only
                                                   at /human/project.md when the human claim is shared;
                                                   not prompt-injected; no separate refusal without the claim)
  sessions/<session>/                              the session record (meta, memory, logs, exec, human)
  workspaces/<session>/sources/<relpath>           materialized read-only upload seed
  workspaces/<session>/<repo files> + .git/         cloned Git seed (repo mode; `.git` copied to the work
                                                   copy but excluded from workspace.diff)
  ephemeral/<session>/work/                        working copy (retention-pruned; push commits from here)
  ephemeral/<session>/workspace.diff               host-written diff
```

The config dir (outside `<home>`) may hold **`git.token`** beside `provider.key` (`0600`); it is
never in the state root, DB, sources or a session.

**File facts: metadata in `console.db`, snapshot bytes in `files/`, repo bytes in the seed
(ADR 0032 Phase 1 + P1a/P1b schema v2/v3).** `sources`/`artifacts`/`human_files`/`projects`
metadata are rows in `console.db` (`file_sessions`, `sources`, `human_files`, `artifacts`,
`projects`), not `files/<session>/{sources,artifacts}.json`; snapshot blobs stay under
`<home>/files/<session>/artifacts/`. A repo session's repository (including `.git`) is the seed
under `workspaces/<session>/`, not a DB blob; the `sources` Git row records only
`url`/`ref`/resolved `commit` (never a token). A project's `project.md` is on the human channel,
not in the DB; deleting the project leaves it and the session's source/seed untouched. File-fact rows and snapshot bytes are
host-owned: on the local socket path the agent's `/state` bind is read-only, so it can read
them but not modify them; on Kubernetes they stay on the console's own `/state` PVC
(`limes-console-state`) and are **not** on the shared session-storage claim the session Pod
mounts, so the Pod does not see them. **Human-file bytes are a different data class:** they live
on the human channel at `<home>/human/<session>/files/<relpath>`, mounted read-only at `/human`
in the agent and, on K8s, on the human claim (`limes-human-channels`) — the agent can read
`/human/files/…` there, while `human_files` rows remain in `console.db` on the console's own PVC.
The DB file is `0600`; the agent cannot write it or its `-wal`/`-shm`. `<home>/sessions/<session>/`
remains the session record and is model-writable as before (the existing
`meta.json`/`exec.jsonl` caveat). The console resolves the session first (its `sessions/<id>`
directory or a launch row in `console.db`) before serving file routes; the facts are not a
standalone store, and snapshotting `outputs/` also requires the `sessions/<id>` directory.
Legacy `launches.jsonl`, `console-audit.jsonl` and `files/<session>/{sources,artifacts}.json`
are imported once on first open and renamed `.imported`; new sessions do not write them.

- **Create with files.** Browser/API: `POST /api/uploads` (`{name, size, sha256?}`),
  `PUT /api/uploads/{id}/content` (raw `application/octet-stream`, streamed in chunks — the one
  upload path that bypasses the 64 KiB JSON reader), then `POST /api/sessions` with
  `sources: [{"kind":"upload","upload_id":"…"}]` and `allow_shell: true`. The handler
  materializes the seed and saves the session's source metadata to `console.db`
  (`file_sessions` + `sources`) **before** the launcher creates any container/Pod,
  deletes consumed staging after success and rolls the seed and DB rows back on launch
  failure. `sources` accepts uploads or **one** `{kind:"git", url, ref?}`; a repo/project
  session goes through the repository path below and requires the same `allow_shell: true`
  and `files` capability; mixing uploads with Git is 400; `project_id` is mutually exclusive
  with `sources`. On a local host with the **P2 host bridge** running, the browser can fill
  the same uploads from a person-picked folder (**Open a folder…**); `GET /api/host` then
  reports `{"files": <bool>, "host_bridge": {"url","token"}}` and is `host_bridge: null` on
  K8s/remote (see [Local host bridge](#local-host-bridge) and
  [local-first](local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder)).
- **Repository sources and Projects (P1b).** `POST /api/sessions` with
  `sources:[{"kind":"git","url":"https://…","ref":"…"?}]` or `{"project_id":"prj_…"}` clones
  the repository into the seed root `<home>/workspaces/<session>/` (including `.git`; `.git` is
  copied to the work copy and excluded from `workspace.diff`) and saves one Git row in
  `sources` (`url`, `ref?`, 40-hex `commit`; `path=""`, `bytes=0`, `sha256=""`) with
  `file_sessions.mode="repo"` **before** launch; on failure the seed/row are rolled back.
  URL: `https://`, `http://` or `file://` only (no SSH, no credentials in the URL, no leading
  `-`); ref: a 7–40 hex commit (full clone + detached checkout) or a branch/tag (shallow
  `--depth 1`); clone timeout 120 s; the whole seed (including `.git`) must fit
  `LIMES_MAX_SESSION_SOURCE_BYTES` (128 MiB). A project is a persistent
  `{id, name, repo_url, ref?, instructions}` row in `console.db` (`projects`), created and
  managed at `/api/projects` (`GET/POST /api/projects`, `GET/PUT/DELETE /api/projects/{id}`).
  A project session clones the project's repo/ref and writes non-empty instructions verbatim
  to `<home>/human/<session>/project.md` (`0644`, read-only at `/human/project.md`), where the
  agent may read them; instructions are operator-authored environment input, never injected
  into the prompt. `project_id` is recorded in the launch record, not as a DB foreign key;
  deleting a project removes only the project row (existing sessions keep their repo, seed,
  `project_id` and `project.md`). There is no live shared checkout.
- **Git token and credentials (P1b).** The token is console-side and separate from the
  provider key: resolution order is `LIMES_GIT_TOKEN` → `LIMES_GIT_TOKEN_FILE` (explicit;
  missing/unreadable/empty is an error) → sibling `git.token` of `LIMES_PROVIDER_KEY_FILE` (for
  the local bootstrap, `/config/git.token` beside `/config/provider.key`; absent → anonymous;
  unreadable → error) → anonymous. On the containerized local bootstrap `start` mounts the
  config dir read-only at `/config` and does **not** forward `LIMES_GIT_TOKEN`,
  `LIMES_GIT_TOKEN_FILE` or `LIMES_GIT_USERNAME` from the host env, so `/config/git.token` is
  the local default and the username stays `x-access-token`; the env/file forms and a custom
  username are for `serve`, Kubernetes or a hand-run console container.
  `LIMES_GIT_USERNAME` defaults to `x-access-token` (e.g.
  `oauth2` for GitLab). `git` runs in the console launcher with the token only in the child
  environment (never argv, logs, DB, sources, launch records, gateway or agent env); errors and
  stderr are redacted (`<redacted>`), `GIT_TERMINAL_PROMPT=0` and a static credential helper are
  used, and `LIMES_GIT_TOKEN`/`LIMES_GIT_TOKEN_FILE` are filtered out of every session child
  env. Put `git.token` in the config dir (`0600`) or pass the env/file to the console
  container; on K8s use a Secret file + `LIMES_GIT_TOKEN_FILE` or an env from a Secret. SSH
  remotes are not supported (no keys in the image); `file://` is for local/offline/tests.
- **Export a patch and push a branch (P1b).** `GET/HEAD /api/sessions/{id}/export/patch`
  returns `workspace.diff` as a `text/plain; charset=utf-8` attachment
  `limes-<id>.patch` with `nosniff`; **404 only when the host has not written `workspace.diff`
  yet** (`no diff has been written for session "<id>" yet`, e.g. still running or no record);
  a finished session with no changes has an empty `workspace.diff`, so both `/diff` and
  `/export/patch` return **200 with an empty body** (empty attachment); 413 when the stored
  diff exceeds the 16 MiB diff read bound; unaudited (the UI's **Download patch**).
  `POST /api/sessions/{id}/push` `{branch?}` is a **person action** on a finished repo
  session: it stages all changes in `ephemeral/<session>/work`, commits if anything is staged
  (author `Limes <agent@localhost>`, message `limes: session <id>`), and pushes
  `HEAD:refs/heads/<branch>` to the source row's remote **without force** (default branch
  `limes/<session>`; timeout 120 s; same token/env/redaction as clone). It does not change the
  seed, `workspace.diff` or the source row. 409 for no Git source, still running, missing work
  copy, no changes beyond the base commit (it **creates no remote branch**), or remote/auth/
  push failure (redacted detail); 400
  for a bad body/branch; missing `git`, a configured token-file error or an internal failure is
  500. Success is `200 {session, branch, commit, pushed:true}`; `git_push` is audited (never
  the token). No PR creation/`gh`, no force push and no push by the model.
- **Human files (P1a).** For a **running** session: `POST /api/uploads` (`{name, size,
  sha256?}`), `PUT /api/uploads/{id}/content`, then `POST /api/sessions/{id}/human-files` with
  `{"upload_id":"…"}` (`201 {"file":{id,name,path,bytes,sha256,created_at}}`; `path` =
  `/human/files/<name>`). `GET /api/sessions/{id}/human-files` lists them in insertion order
  (`{session, files}`). Attaching writes `<human>/files/<relpath>` (dirs `0755`, files `0644`
  so the agent can read them even under a different uid; a pre-existing human-directory mode is
  preserved; not private/secret), inserts the `human_files` row (id `hf_<24 hex>`) and consumes
  the staging upload; on failure before success the staging stays for retry. It requires a running session (`409` otherwise),
  refuses an existing name (`409`), enforces the **shared source limits** (count/total `409`,
  per-file/total bytes `413`), and on K8s needs a reachable human claim (same check as
  `POST /messages`; `501` when the launch's `human_claim` is missing/mismatched). It sends **no**
  message and does not touch the source list, seed or workspace copy; there is no delete,
  rename or overwrite in P1a.
- **Read and keep.** `GET /api/sessions/{id}/sources` (a Git entry also carries `url`, `ref?`,
  `commit` and has `path:"", bytes:0, sha256:""`; `…/sources/{sid}/content` for a Git source is
  400 — it is the workspace, not a downloadable file), `GET …/export/patch`; the bounded
  `GET …/workspace` tree and `GET …/workspace/file?path=…[&download=1]`; `GET …/diff`;
  `GET …/artifacts` (reads `artifacts` rows; snapshots `outputs/` and the optional
  `outputs/artifacts.json` manifest lazily into `files/<id>/artifacts/` when the session is not
  running; a declared `from: "declared"` row for paths outside `outputs/`, and a declared path
  under `outputs/` replaces the convention `from: "outputs"` row), `POST …/artifacts` (pin any
  workspace file as `from: "pinned"`), `GET …/artifacts/{aid}` and `…/preview`. Declared files
  are model-authored via the manifest; the snapshot rows/bytes are host-owned facts; malformed
  entries, symlinks, missing/non-regular/outside paths and the manifest itself are skipped
  tolerantly. Previews are UTF-8 text or raster images only; HTML/SVG are served as source text
  and PDFs/Office files are download-only. All routes require the bearer token and keep
  auth-before-404/405.
- **Audit actions.** The console audit trail is the `console_audit` table in `console.db`
  (append-only; the old `console-audit.jsonl` is imported once and renamed `.imported`). The
  **eleven** actions are `launch`, `stop`, `message`, `attach` (session created with sources or
  a repo/project), `artifact_pin` (a file pinned), `artifact_download` (an artifact
  downloaded), `human_file` (P1a human-file attach), `git_push` (P1b push), `project_create`,
  `project_update` and `project_delete`, each with the session/project id and success; never
  file bytes, instructions or tokens. `human_file` records `ok: true` on success and `ok: false`
  on a failed attach attempt that passed auth/scope and reached the attach step;
  `git_push` records `ok: false` for a failed push after auth/scope (same store-action rule);
  project create/update/delete record `ok: false` on a failed store step or missing id after
  body validation (validation refusals are not audited). Source downloads, previews, `GET
  …/human-files`, `GET/HEAD …/export/patch` and `GET /api/projects[/{id}]` are not audited.
  **P2 adds no audit action:** an Open a folder snapshot enters through the same upload/create
  path (audited as `attach` by Create; upload staging is unaudited), Save to folder reads
  artifacts through the audited `artifact_download` route (changed-file downloads are
  unaudited), and the host bridge's writes into the person's folder are **not** console audit
  rows ([Local host bridge](#local-host-bridge)).
- **Shell requirement.** File, repository and project sessions require `allow_shell: true`; a
  tool-first session with `sources` or `project_id` is refused with 400 naming the grant. Shell
  consent is explicit in the UI (P0.1/P1b): attaching files or choosing a repository/project
  never ticks **Run commands**; the person ticks it and Create is blocked with a hint until
  they do, and clearing the files/repo/project resets it to off when nothing else needs shell.
  `git` is a console control-plane dependency, not an agent tool. The launcher's
  recorded grant is aligned:
  `fsRead: true`, `fsWrite = allow_shell` ([ADR 0017](adr/0017-tool-artifacts-and-toolhost.md)
  update). `fsWrite` is safe because it targets the ephemeral copy, not the seed.
- **Limits.** The console's `FileLimits` reads `LIMES_MAX_UPLOAD_BYTES` (32 MiB),
  `LIMES_MAX_SESSION_SOURCE_BYTES` (128 MiB), `LIMES_MAX_SOURCES` (200),
  `LIMES_MAX_ARTIFACT_BYTES` (32 MiB), `LIMES_MAX_ARTIFACTS` (200),
  `LIMES_UPLOAD_TTL_SECONDS` (3600), `LIMES_MAX_PREVIEW_BYTES` (2 MiB),
  `LIMES_MAX_TREE_ENTRIES` (2000) and `LIMES_MAX_TREE_DEPTH` (8) from its environment;
  `limes-console start` forwards them from the host when set, and `serve`/Kubernetes read them
  from the console container env (the Windows/Kiri launcher does not forward them yet). Human
  files share the source limits (per-file `LIMES_MAX_UPLOAD_BYTES`, count
  `LIMES_MAX_SOURCES`, total `LIMES_MAX_SESSION_SOURCE_BYTES`); no new env var is added. The
  `outputs/artifacts.json` manifest has a fixed 256 KiB cap and is bounded by
  `LIMES_MAX_ARTIFACTS` entries; declared files use `LIMES_MAX_ARTIFACT_BYTES`.
  Repository/project sessions reuse `LIMES_MAX_SESSION_SOURCE_BYTES` for the whole seed
  (including `.git`) and add fixed bounds: URL 1–2048 bytes, ref 200, push branch 200, project
  name 1–100, instructions 16,384 bytes, clone/push timeout 120 s; `git` in the console image
  is a control-plane dependency (image size grows by the package; the agent image is unchanged).
  Workspace downloads are capped at `max(256 MiB, LIMES_MAX_UPLOAD_BYTES)`; source and
  artifact downloads at 512 MiB; diff reads at 16 MiB. **P2 bridge limits** are separate and
  read by the bridge child: `LIMES_HOST_BRIDGE_MAX_FILES` (200), `LIMES_HOST_BRIDGE_MAX_BYTES`
  (128 MiB) and `LIMES_HOST_BRIDGE_MAX_FILE_BYTES` (32 MiB); the console's own limits still
  apply to the resulting uploads/downloads. The picker is `LIMES_HOST_BRIDGE_PICKER` (or
  `--picker`); see [Local host bridge](#local-host-bridge).
- **Kubernetes prerequisite.** File sources need `LIMES_LAUNCHER_STATE_PVC` set to the shared
  session-storage claim (the single-node Kustomize component sets it and mounts the claim into
  the console at `/state/workspaces` (subPath `workspaces`) and `/state/ephemeral` (subPath
  `ephemeral`), alongside `/state/sessions`). The session Pod's `workspace` volume becomes a
  `persistentVolumeClaim` for that claim with the agent's `/work` from
  `subPath: workspaces/<session>` (read-only). `console.db` (+`-wal`/`-shm`) and the snapshot
  blobs under `$LIMES_HOME/files/<session>/` stay on the console's own `/state` PVC
  (`limes-console-state`) and are not shared with the Pod. The **P2 host bridge is local-only**
  and is not present on Kubernetes: no bridge pod/Service/env/manifest is added and
  `GET /api/host` returns `host_bridge: null` (local folder pick/save is unavailable there;
  uploads, Git and Projects are unchanged). The DB also needs a local POSIX
  filesystem for WAL, so it must not be on an NFS/RWX claim; `deploy/console.yaml` alone
  leaves `console.db` on the console's own `limes-console-state` PVC, and K8s stays
  single-node in Phase 1. Without the shared claim the Pod keeps `emptyDir`, the console
  reports `files: false`, and uploads or a create with `sources` are refused with 400 and
  a clear message (the read-only `none` launcher keeps its 501 for create);
  multi-node clusters need an RWX storage class for the seed/work-copy claim (the shipped
  single-node overlays use hostPath), while multi-node/HA for the control-plane DB itself is
  Phase 3 of ADR 0032 (Postgres). **Human files** need the human claim
  (`LIMES_LAUNCHER_HUMAN_PVC`, `limes-human-channels`): the console mounts it at
  `/state/human` and the Pod at `/human` (`subPath: <session>`); the bytes stay on that claim
  (`0755` dirs/`0644` files so the Pod can read them as its own uid; the mount is read-only),
  while `human_files` rows are in `console.db` on the console's own PVC. Without the claim,
  messages and human-file attach are unavailable (501 when the launch record's `human_claim` is
  missing/mismatched). **P1b repository sources** use the same shared claim for their seed
  (`workspaces/<session>/`, including `.git`). A project session also writes `project.md`
  unconditionally to `<home>/human/<session>/project.md` (`0644`/`0755`); the Pod reads it at
  `/human/project.md` only when the human claim is shared. Without the human claim the project
  session is still created and works, but the agent does not see `project.md` (there is no
  separate refusal; instructions are silently not delivered). The
  console image carries `git`; clone/push run in the console container and need egress to the
  Git remote (HTTPS/HTTP; `file://` only for local/test fixtures). Provide the Git token with a
  Secret file + `LIMES_GIT_TOKEN_FILE` or an env `LIMES_GIT_TOKEN` from a Secret (or
  `/config/git.token`, `0600`); it is never placed in manifests/DB/sources. **Model-declared
  artifacts** need no new storage: the manifest is read from the workspace copy, and the
  snapshot bytes stay under `<home>/files/<session>/artifacts/` on the console's own PVC. See
  [k8s/README.md](../k8s/README.md) for the manifest detail.
- **Backup and storage growth.** `console.db` (+`-wal`/`-shm`; launches, idempotency,
  console audit, file-fact/human-file metadata, `projects` and Git source rows), the snapshot
  blobs (`files/<id>/artifacts/`), the seed (`workspaces/<session>/sources/` for uploads;
  `workspaces/<session>/` including `.git` for a repo), the human channel
  (`human/<session>/`, including `files/` and `project.md`) and the session record
  (`sessions/<id>/`) persist and grow with sessions. **Retention prunes only `ephemeral/`** —
  sources, repo seeds, artifact snapshots, human files and project files are not pruned, and
  upload staging is removed by the upload TTL sweep (opportunistic, when a new upload begins)
  or `DELETE /api/uploads/{id}`. Back up `console.db` (SQLite `.backup` / `VACUUM INTO`, or
  stop and copy DB + `-wal`/`-shm` together), `files/`, `workspaces/`, `human/` and `sessions/`
  together (and `uploads/` only if pending staging matters); on Kubernetes that means the
  console's own `/state` PVC (DB + snapshots), the **human claim** (`limes-human-channels`)
  and the shared session-records claim. Pushed branches live in the remote and `git.token` is
  a separate secret (back it up or re-issue it); neither is in `console.db`. Automated pruning
  of sources/artifacts is future work; human files have no delete in P1a; a repo seed is kept
  with the session.
- **Deletion.** `DELETE /api/sessions/{id}` removes containers/Pods and keeps the files (seed
  including a repo and `.git`, snapshot blobs, human files, `project.md`) and the DB rows:
  `launches`/`console_audit` are append-only, file-fact and `human_files` rows stay until a
  rollback or a future explicit pruning; `ephemeral/` goes with retention. Listing `outputs/`
  after the session stops, pinning a file (**Keep as output**), or declaring it in
  `outputs/artifacts.json`, snapshots it before retention can prune the working copy. Human
  files have no delete, rename or overwrite in P1a; remove them only by stopping the console
  and deleting the file (and its row) deliberately — keep the pair together.
  `DELETE /api/projects/{id}` removes only the project row: existing sessions keep their repo
  source, seed, launch-record `project_id` and `project.md`, and remote branches are untouched.
  Deleting a session never deletes a pushed remote branch; delete that in the remote if
  needed.
- **Visibility.** The console is single-operator: anyone holding the token can read every
  launch/audit row in `console.db`, every project and Git source row, and every source, human
  file, `project.md` and artifact under the console's home; there are no per-file ACLs or
  share links. Project instructions and `project.md` are operator input, not secret to anyone
  who can read the home; the Git token is a separate console secret and is never displayed or
  stored in the DB. Human files are **not secret**:
  they are `0644` under `0755` human dirs (so a different-uid agent can read them) and anyone
  who can read the human channel/claim can read them, unlike the `0600` DB/staging; like
  uploads they are untrusted input to the model. Backups of `console.db` and the human channel
  are as sensitive as the session records and audit ledger.


## Console state store: SQLite WAL

Since 2026-12-21 (Phase 1 of [ADR 0032](adr/0032-sqlite-wal-control-plane-store.md)) the
console's structured control-plane facts live in `<home>/console.db` (SQLite WAL), created
`0600`:

| table | holds | notes |
|---|---|---|
| `launches` | launch records, newest launch per session, `request_id` idempotency, quota/retention inputs | append-only (`seq`, `ts`, `session`, `request_id`, `record_json`); `request_id` is not unique (stop copies repeat it; replay uses the newest row); `record_json` is the exact launch-record JSON |
| `console_audit` | console audit rows (`ts, user, action, session, ok`) | append-only; the old `console-audit.jsonl` rows plus `attach`/`artifact_pin`/`artifact_download`/`human_file` and P1b `git_push`/`project_create`/`project_update`/`project_delete` (eleven actions) |
| `file_sessions`, `sources`, `artifacts` | file-facts metadata (attached sources, artifact entries) | mutable, replaced transactionally; `file_sessions.mode` is `files`/`empty`/`repo`; `sources` upload rows or one Git row (`url`/`ref`/`commit`); `artifacts.from` is `outputs`/`pinned`/`declared`; snapshot bytes are still files under `files/<session>/artifacts/`; repo bytes are in the seed |
| `projects` | P1b project templates (`id`, `name`, `repo_url`, `ref`, `instructions`, `created_at`, `updated_at`) | operator-authored rows; created/updated/deleted via `/api/projects`; no FK from sessions (`project_id` lives in the launch record) |
| `human_files` | human-file metadata (`id`, `session`, `name`, `bytes`, `sha256`, `created_at`; unique per session+name) | inserted per attach; bytes are on the human channel (`human/<session>/files/…`), not in the DB; no overwrite/delete in P1a |
| `tools`, `tool_builds` | ADR 0033 proposals and validated builds | `tools`: `tl_…`, name/version/description, exact manifest/sha, wasm sha/entry, requested permissions, status (`pending`/`active`/`rejected`/`revoked`), scope (`session`/`shared`), session, timestamps; one live name, one row per `(name, version)`. `tool_builds`: `tb_…`, tool, source/wasm digests, relative artifact dir, validation JSON/status (valid/invalid) |
| `capability_grants` | ADR 0033 grants | `tg_…`, tool, granted capabilities JSON, `granted_by`, `grant_kind` (`auto`/`operator`), scope, timestamps; one unrevoked grant per tool |
| `control_events` | ADR 0033 control transitions | append-only (`seq`, `ts`, `actor`, `action`, `tool_id`, `session_id`, `detail_json`); six actions: `tool_propose_denied`, `tool_proposed`, `tool_activated`, `tool_granted`, `tool_rejected`, `tool_revoked` — separate from the eleven `console_audit` actions |
| `meta` | migration flags (`legacy_imported`) | schema version is `PRAGMA user_version = 4` |

On every open the console sets `journal_mode=WAL` (verified; if the filesystem refuses WAL the
console fails with a clear error and does not fall back), `synchronous=FULL`,
`foreign_keys=ON`, `busy_timeout=5000`, `wal_autocheckpoint=1000`. `launches`, `console_audit`
and `control_events` reject `UPDATE`/`DELETE` through triggers. `console.db-wal` and
`console.db-shm` live beside the DB and are part of its state.

**Schema v2/v3/v4 and migration.** `user_version = 2` added `human_files` and rebuilt
`artifacts` so `"from"` accepts `declared` (existing rows preserved). `user_version = 3` (P1b)
adds nullable `sources.url/ref/commit`, rebuilds `file_sessions` so `mode` also allows `repo`
(rows copied), and creates `projects`; existing rows are preserved and imported sources get
`NULL` Git columns. `user_version = 4` (Phase 1 tool sedimentation, ADR 0033) adds `tools`,
`tool_builds`, `capability_grants` and `control_events` with their unique indexes, checks and
append-only triggers; existing tables and rows are untouched and the four tool tables start
empty. All steps run inside the same `BEGIN IMMEDIATE` migration runner: a fresh DB runs
v1 → v2 → v3 → v4 and ends at v4; a v1, v2 or v3 DB migrates on first open; an **older console
refuses a newer DB** (no guessing, no downgrade), so take a backup before upgrading if you may
need to run the old binary, and restore that backup to go back. The legacy importer is
unchanged: it imports only `outputs`/`pinned` artifact rows and never creates `declared` rows.

**What stays a file in Phase 1:** `sessions/<id>/` records, `audit/usage.jsonl` (gateway
ledger), `memory/transcript.json`, the human channel (`human/<session>/inbox.jsonl`,
`human/<session>/files/` and `human/<session>/project.md`), `workspaces/` seeds (including a
repo clone and `.git`), `ephemeral/` working copies and diff, `files/<session>/artifacts/`
snapshot blobs, `tools/candidates/` and `tools/active/` artifact bytes, pushed remote branches,
the MCP registry and per-session catalogs, `config.json`/`provider.key`/`git.token`/MCP
secrets, and (P2, local hosts only) the host bridge's `host-bridge.json` pid/state file (no
token, no folder path/grant; transient process state, not part of a backup). Tool proposals,
builds, grants and control events are DB rows (v4). No provider key,
MCP secret or Git token enters the DB. `human_files` rows are in the DB but the bytes are on the human channel — a
different trust domain from the console PVC; on K8s that is the `limes-human-channels` claim,
shared read-only with the session Pod as `/human`.

**Ownership and security.** `console/db` (the sixth console package, which calls SQLite
through `moonbit-community/sqlite3@0.2.5` — Apache-2.0, SQLite 3.49.1, native+wasm, with
transitive `moonbitlang/async`, declared 0.22.7 and resolved 0.22.11 — and links it statically)
is the only writer; its legacy importer does the one-time file import. `console/db` has no C
files or hand-written SQLite bindings; `ffi.mbt` is a thin helper over `@sqlite3` with only
libc `chmod`/`rename` externs. `console/launcher` and `console/core` call it; `console/server`
writes no files and no launch/file-fact rows directly — its DB writes are project rows for
`/api/projects` and tool/build/grant/control-event rows for `/api/tool-proposals` and `/mcp`
through `console/db`, with artifact files written by `console/launcher/tools.mbt`. The
toolhost reads only the materialized `<home>/tools/active` directory and never reads or writes
`console.db`.
The DB is `0600` under `<home>`, host-owned and outside the agent's write reach (local `/state`
is read-only for the agent; on K8s the DB is on the console's own PVC and the Pod never sees
it). It is not encrypted and there are no per-user ACLs: the token holder can read every row,
and backups must be protected like session records and the audit ledger. `DELETE`/stop/rollback
errors and warnings name `<home>/console.db` where they used to name `launches.jsonl`.

**Legacy import (once).** On first open, a single `BEGIN IMMEDIATE` transaction imports
`launches.jsonl`, `console-audit.jsonl` and `files/<session>/{sources,artifacts}.json`, skipping
torn/malformed entries like the old readers. A `legacy_imported` flag in `meta` prevents
re-import; consumed files are best-effort renamed `<name>.imported` (a rename failure is a
warning, not an import failure), and `.imported` files are inert. A fresh DB with no legacy
files just sets the flag. An import failure returns the error and leaves the DB unmarked for a
retry. New sessions never write the legacy files. Rollback is manual: stop the console, restore
a pre-migration backup (or remove the DB and rename `.imported` files back), and run the old
binary; there is no automatic down-migration. See
[local-first](local-first.md#console-state-store-sqlite-wal) for the operator walkthrough.

**Backup and restore.** Use SQLite's online backup (`sqlite3 <home>/console.db ".backup
/path/console.db"` or `VACUUM INTO`), or stop the console and copy `console.db` together with
`console.db-wal` and `console.db-shm` (never only `console.db` while it runs). Restore with the
console stopped and put the backup (and its `-wal`/`-shm` if copied) back at
`<home>/console.db`. Keep snapshot blobs, `tools/candidates/` + `tools/active/` (the toolhost
serves the materialized files; there is no automatic rematerialization command), seeds
(including repo `.git`), the human channel (`human/`, including `files/` and `project.md`) and
session records in the same backup set; `human_files` rows in the DB and the human-channel
bytes must be restored together, and `projects`/Git/tool rows are in the DB. Per-session MCP
catalogs are derived and regenerate; the registry/secrets are separate config files. On
Kubernetes `console.db` + snapshots + `tools/` + catalogs are on
the console's own `limes-console-state` PVC (deleted with its namespace/PVC), human-file bytes and
`project.md` are on the `limes-human-channels` claim, and repo seeds/session records are on the
shared session-records claim; back all three up separately. A pushed branch lives in the Git
remote (not in any backup); `git.token` in the config dir is a separate secret.

**Retention, quotas and deletion.** The per-operator session quota and retention inputs are
read from `launches`; the audit view reads `console_audit`. Retention still prunes only
`ephemeral/`. `DELETE /api/sessions/{id}` removes containers/Pods and keeps the files and DB
rows (launch/audit rows are append-only; file-fact, `human_files`, project and Git source rows
persist); `DELETE /api/projects/{id}` removes only the project row; upload staging is swept by
TTL; sources, repo seeds, artifacts and human files are not pruned by retention. Tool
proposals/builds/grants/control events are not automatically pruned in Phase 1: rejecting or
revoking keeps the rows (and candidate artifact; revoke removes the active directory) as
facts; quotas cap 200 live and 64 pending tools. A future retention extension may prune old
audit/launch rows, file facts or tool records explicitly; Phase 1 has no automated DB pruning,
and P1a has no human-file delete. A `/human/files` entry's bytes and row are a pair: restoring
one without the other leaves a dangling record.

**Kubernetes and Windows/Kiri.** On K8s the DB (and its `-wal`/`-shm`) is on the console's own
`/state` PVC (`limes-console-state`), not on the shared session-records claim; the shared claim
carries `sessions/`, `workspaces/` (including P1b repo seeds and `.git`) and `ephemeral/` for
session Pods; when configured, the human claim carries `inbox.jsonl`, human files and
`project.md` (without it, a project session still starts and writes `project.md` under the
console state root, but the Pod cannot see it — no separate refusal). The console image
carries `git`; clone/push need egress to the Git remote (HTTPS/HTTP; `file://` only for
local/tests) and a token via Secret file/env or `/config/git.token`. WAL needs a local POSIX
filesystem, so the console DB must not be on NFS/SMB/RWX; K8s is single-node in Phase 1, and
multi-node/HA is Phase 3 of ADR 0032 (Postgres). On Windows/Kiri the state root must be a WSL
ext4/Kiri volume, not a Windows DrvFs path; WAL refusal is a clear startup error. The **P2
host bridge** runs on both local host entries only (Linux `limes-console`, Windows
`tools/limes-launcher`); on K8s there is no bridge (`host_bridge: null`) and no bridge
manifest/env/volume, and a remote console with no bridge env behaves the same.

## Harnesses: what a run may load, and what it records

A session tree runs one loop per agent, chosen by whoever delegated. The operator decides
*which* loops exist, never which one is used:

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

A malformed list is a startup error, not a silently smaller set. `limes doctor` prints what a
run offers and what it was started with:

```
component: build/components/limes-agent.component.wasm
  sha256:  bdf3545a…
harnesses: minimal, plan (default: minimal)
```

An `agent` task must name one of those names; a missing or unknown name is a refused turn that
lists the set, and a `shell` task may not name one. The choice is recorded three times: the
session's `meta.json` (`harness`, `component_sha256`), the task ledger
(`log/tasks/index.jsonl`, one `harness` per delegated task), and the console's session detail
(`harness` plus a `subtasks` array). Recorded is not pinned — only `LIMES_AGENT_SHA256` pins the
run's own component, and the set is a launch-time list of files, not a registry.

The image ships both components (`/opt/limes/limes-agent.component.wasm` and
`limes-harness-plan.component.wasm`), so a container deployment opts in with
`-e LIMES_HARNESSES=plan=/opt/limes/limes-harness-plan.component.wasm`.

## Commands

```
limes run [--session <id>] [--task-file <f>] [--allow-subagents]
           [--ephemeral] [--apply] <task>               run one session
limes sessions [--json]                                list sessions
limes show <id>                                        a session's record and result
limes ship <id> [file]                                 bundle a session for another node
limes adopt <file>                                     unpack and verify a bundle
limes models                                           what the endpoint offers (context, price)
limes watch [<id>] [--json]                            follow a session's timeline and live command output
limes say <id> <text>                                  append a line to the human channel
limes stop <id>                                        stop the command in flight
limes prompt                                           the model-facing prompt
limes version                                          driver and component versions
limes doctor                                           what this process can do
limes kernel prompt|version|step …                      the kernel test fixture

limes-console setup [--runtime kiri|docker|podman] [--image IMG] [--console-image IMG]
                    [--socket PATH] [--ui-dist DIR] [--listen ADDR] [--key-file FILE]
                    [--config-dir DIR] [--no-pull] [--force]
                                                       probe runtime/socket, check/pull both images, write config + key
limes-console start [--config-dir DIR] [--no-open] [--detach]
                                                       start the console container + local host bridge, print URL + token once, open browser
limes-console down [--config-dir DIR]                  stop the recorded host bridge and remove the console container this host entry owns
limes-console bridge [--listen ADDR] [--allow-origin URL[,URL...]] [--picker CMD] [--state-file FILE]
                                                       run the local-only loopback host bridge (started by start; internal)
limes-console serve                                    env-driven in-container console (LIMES_LAUNCHER=socket|k8s)
limes-console version                                  console version (also --version)

limes-toolhost serve <manifest...> --listen 127.0.0.1:PORT   serve tool artifact(s) as HTTP MCP
limes-toolhost mcp <manifest...>                        serve tool artifact(s) over stdio MCP
limes-toolhost run <manifest>                           run one artifact once (JSON on stdin)
limes-toolhost register <manifest...> --url <url> [--registry <file>] [--server <name>]
                          [--session <id>]... [--visibility shared|session] [--print]
                                                        write the console MCP registry entry + allowlist
limes-forge build|test|inspect <tool-dir>               build/digest/test a MoonBit tool artifact
```

`limes` is the runtime; `limes-console` is the MoonBit control plane on MoonBack
(`console/`), `limes-audit` verifies the chained files and `limes-mcp` is the tool client the
model runs. The Rust `limes-session` reader serves the CLI and `limes watch`; the MoonBit
console reads through `console/session`. The console's
endpoints and launcher backends are in [console/README.md](../console/README.md); the
local-first host bootstrap (`setup`/`start`/`down`), its flags, config/key locations,
mounts and troubleshooting are in [local-first](local-first.md). The console owns provider
management and credential leases; its token is generated by the host entry at `start` (or
`up`), passed to the container in its environment, printed once and never written to disk by
the console.

`run` takes one task. Several tasks are several processes:

```bash
limes run "task A" & limes run "task B" & wait
```

Environment, grouped by what it changes. Anything unset keeps the value in the last column.

| variable(s) | what it changes | default |
|---|---|---|
| `LIMES_HOME` | where sessions live; the shipped manifests set `/state` | `~/.limes` (`%USERPROFILE%\.limes` on Windows) |
| `LIMES_WORKDIR` | the directory commands run in | `.` |
| `LIMES_AGENT_COMPONENT` | the component this run starts with | `build/components/limes-agent.component.wasm` |
| `LIMES_AGENT_SHA256` | pin that component: different bytes refuse to start | unset (accept) |
| `LIMES_HARNESSES`, `LIMES_HARNESS_NAME` | the extra loops a delegated task may name, and the name of the run's own | unset, `minimal` ([harnesses](#harnesses-what-a-run-may-load-and-what-it-records)) |
| `LIMES_MAX_COST`, `LIMES_PRICE_IN/OUT/CACHED` | the tree's spend ceiling in USD and the per-1M-token prices that make it real | unset, `0.15/0.60` |
| `LIMES_MAX_TURNS`, `LIMES_CTX_LIMIT` | the turn ceiling, and a context window override (default: the model's own) | `40`, from the endpoint |
| `LIMES_MAX_TASKS`, `LIMES_MAX_SUBAGENTS`, `LIMES_MAX_SUBAGENT_DEPTH` | how many background tasks and sub-agents one session may create, and how deep they nest | `8`, `4`, `2` |
| `LIMES_MAX_COMMAND_TIMEOUT`, `LIMES_ISOLATE_COMMANDS` | an operator cap on a model-chosen timeout, and a force-off for command namespaces | unset, on |
| `LIMES_SANDBOX` | where commands run: `local` (in the agent container), `auto` (OpenSandbox only when `OPENSANDBOX_ENDPOINT` is set) or `opensandbox`; `uds`/`tcp` are startup errors | `local` |
| `LIMES_LOCAL_SANDBOX`, `LIMES_LOCAL_SANDBOX_NET`, `LIMES_BWRAP` | the local bubblewrap form (`none`/`auto`/`bwrap`), its network mode (`share`/`isolate`), and the binary to use | `none`, `share`, `bwrap` in `PATH` |
| `OPENSANDBOX_*` | the provider client's endpoint, image and volume configuration ([deploy](deploy.md#opensandbox-experimental-provider-profile-real-integration-deferred)) | unset |
| `LIMES_ALLOW_SHELL`, `LIMES_ALLOW_FORGE`, `LIMES_ALLOW_NETWORK`, `LIMES_TOOL_GRANTS` | session capability grants set by the console/launcher (`allow_shell`/`allow_forge`; the console defaults both to false, bare CLI/legacy unset allows). `LIMES_ALLOW_SHELL=0` keeps a tool-first session to the constrained `limes-mcp` bridge; `LIMES_ALLOW_FORGE=0` refuses commands whose first token is `limes-forge`; both accept `0`/`false`/`no`/`off` | unset (allowed) |
| `LIMES_MODEL`, `LIMES_API_BASE`, `LIMES_API_STYLE` | which model and endpoint, and `openai`/`anthropic`/`auto` | endpoint's first model / provider default / `auto` |
| `LIMES_API_KEY`, `LIMES_GATEWAY_KEY_FILE`, `LIMES_PROVIDER_LEASE` | legacy gateway credential, or "lease the provider from the console; no key in this process" | unset |
| `LIMES_PROVIDER_CONFIG_FILE`, `LIMES_PROVIDER_SECRETS_DIR`, `LIMES_PROVIDER_NAME` | console-owned provider registry, its credential files, and an optional per-session provider name | unset |
| `LIMES_API_TAGS`, `LIMES_ANTHROPIC_VERSION` | gateway-side request tags, and the Anthropic version header | unset |
| `LIMES_GATEWAY_REDACT`, `LIMES_GATEWAY_REDACT_PII` | gateway-side request masking: replace secrets (and optionally personal data) in model requests with placeholders, restore them in the reply | off |
| `LIMES_LLM_RETRIES`, `LIMES_LLM_MIN_INTERVAL_MS` | retries for 429/5xx, and a floor between calls | `3`, unset |
| `LIMES_MAX_TOKENS`, `LIMES_TEMPERATURE`, `LIMES_RESPONSE_FORMAT` | sampling knobs forwarded to the provider | provider defaults |
| `LIMES_EPHEMERAL`, `LIMES_EXEC_LOG`, `LIMES_HUMAN_DIR`, `LIMES_SKILLS` | copy-in workspace, the command record's path, the human's directory, the skill catalog | off, `<session>/exec.jsonl`, `<session>/human`, `/skills` |
| `LIMES_MAX_UPLOAD_BYTES`, `LIMES_MAX_SESSION_SOURCE_BYTES`, `LIMES_MAX_SOURCES`, `LIMES_MAX_ARTIFACT_BYTES`, `LIMES_MAX_ARTIFACTS`, `LIMES_UPLOAD_TTL_SECONDS`, `LIMES_MAX_PREVIEW_BYTES`, `LIMES_MAX_TREE_ENTRIES`, `LIMES_MAX_TREE_DEPTH` | session file-I/O limits read by the console's `FileLimits` (uploads, sources, artifacts, previews, workspace tree); not used by a bare `limes run` | `33554432`, `134217728`, `200`, `33554432`, `200`, `3600`, `2097152`, `2000`, `8` |
| `LIMES_QUIET` | silence the stderr progress lines | unset |
| `LIMES_MOCK`, `LIMES_MOCK_USAGE`, `LIMES_KERNEL` | scripted model and scripted usage (tests), and the kernel fixture path | unset |
| `LIMES_DEBUG_INBOX`, `LIMES_SWEEP_DEBUG` | debug tracing of the human channel and the subreaper sweep | unset |

The console's variables — `LIMES_CONSOLE_*` (the shared bearer token
`LIMES_CONSOLE_TOKEN`, the operator label `LIMES_CONSOLE_TOKEN_USER`, listener, quotas,
retention and audit), the file-I/O `LIMES_MAX_*`/`LIMES_UPLOAD_TTL_SECONDS` limits,
`LIMES_LAUNCHER*` (including `LIMES_LAUNCHER_STATE_PVC`, the K8s shared session-storage claim
that enables file sources), the console-owned provider registry/secret variables,
the legacy `LIMES_PROVIDER_KEY_FILE` / `LIMES_LAUNCHER_KEY_SECRET` sources,
`LIMES_CONSOLE_INTERNAL_URL`, `LIMES_MCP_INTERNAL_TOKEN`, `LIMES_CONSOLE_CONFIG_DIR` and
`LIMES_NO_BROWSER` — are documented in [the console](../console/README.md) and
[local-first](local-first.md). They configure the control plane, not a `limes run`.
Removed authentication-mode variables are ignored by the console; `LIMES_CONSOLE_TOKEN` is
still required.

MCP (console-owned registry, DB tools and containerized local wiring): `LIMES_MCP_CONFIG_FILE`
names the operator's MCP registry file, `LIMES_MCP_SECRETS_DIR` its per-server credential
files, and `LIMES_LAUNCHER_MCP_INTERNAL_URL` + `LIMES_MCP_INTERNAL_TOKEN` the console-internal
URL/token the launcher hands the gateway; the same pair enables provider leasing and the
`limes_control` control server. On the local socket stack the URL is
`http://limes-console:18991` on `limes-console-net`, the registry file is mounted at
`/mcp/registry.json`, and the toolhost runs on that network (`http://limes-toolhost:19876/mcp`
for manual manifests; `LIMES_TOOLHOST_URL=http://limes-toolhost:19876` gives DB tools
`/mcp/<name>`). `LIMES_MCP_SESSION_TOKEN` is the per-session capability token the console
generates and the agent/gateway receive; `LIMES_MCP_CATALOG` is the agent's read-only
per-session catalog (the launcher sets `/state/mcp/catalogs/<session>.json`, generated by the
console from the merged control; `/state/mcp/catalog.json` remains the global default).
`LIMES_TOOLHOST_URL`, `LIMES_TOOL_AUTO_GLOBAL` and `LIMES_TOOL_PROPOSALS` configure DB tools
and proposals (`start` forwards them); `LIMES_TOOL_PROPOSALS=0` removes `limes_control` and
`/mcp` proposals while existing DB tools serve. The registry is hot-reloaded on the next
MCP-touching request, so a new manual artifact needs no console restart; tool grants/revokes
rewrite catalogs and the `--tools-dir` toolhost hot-reloads the active directory. See
[MCP](mcp.md#model-proposed-tools-adr-0033-phase-1) and
[local-first](local-first.md#tools-wasm-tool-artifacts) for the recipe; the toolhost is
operator-managed, pre-provisioned once, and never started by the console.

`LIMES_SUBAGENTS` is deliberately **ignored**: a second model loop has to be asked for with
`--allow-subagents`, so an inherited environment cannot start one. Commands see
`LIMES_TRANSCRIPT` and `LIMES_SESSION_DIR`; the host strips the human-channel variables and
the credential variables from their environment before it runs them.

`LIMES_EXEC_LOG` (default `<session>/exec.jsonl`) is the host's record of every command it
started: one chained line per command with the shell, its working directory, exit code,
duration, `truncated` and `stopped_early`. A streaming command (`execute-stream`), a
pattern-matched or hang-stopped command (`execute-until`), a human stop and a plain `execute`
all write one `kind: "exec"` row; `stopped_early` is true when a `stop_on` pattern matched, the
command hung, the human stopped it, or the guest stopped reading the stream. It is what the
console (and `limes watch`) show as the commands of a turn, and `limes-audit verify` checks it
with the same code it uses for the usage ledger. The raw live output of a running foreground
command is in `<session>/log/live-command.txt` while it runs, and is removed when it ends; that
file is a best-effort display tail, not evidence.

`LIMES_HUMAN_DIR` (default `<session>/human`) is where the host reads the human side of a
conversation from. It is **not** passed to the model's commands: the human channel is a write
surface with one owner, and the write owner is a person, not the session.

`LIMES_MAX_COMMAND_TIMEOUT` is an operator's ceiling on the timeout the model asks for (a
smaller model-chosen timeout is kept): the enforced half of a fixed-cutoff harness, which is
what the benchmark's `fixed30` arm uses. `LIMES_LLM_MIN_INTERVAL_MS` spaces model requests
apart inside one process, for endpoints that rate-limit by the second.

`LIMES_ISOLATE_COMMANDS=auto|0|1` (default `auto`) controls the per-command user+PID
namespace described under [The published image](#the-published-image). `auto` and `1` probe
the host once, at the first command; `0` forces the shared namespace, which is the fallback
path the subreaper sweep exists for. A host that forbids nested namespaces falls back to the
shared namespace either way rather than failing the run, and `limes doctor` prints the mode
that is actually active, so it can be checked instead of assumed.

### A workspace the session may destroy

`limes run --ephemeral` copies the workspace into the session's state directory, runs there,
and writes a unified diff next to the session record:

```bash
limes run --ephemeral "refactor the parser"      # edits happen in a copy
limes run --ephemeral --apply "refactor the parser"   # a person applies them afterwards
```

The real tree is untouched without `--apply`, so `rm -rf` in the workspace costs the copy.
`LIMES_EPHEMERAL=1` does the same for a container, where the entrypoint passes no flags. The
diff is at `$LIMES_HOME/ephemeral/<session>/workspace.diff`; the console shows it. Copying
skips `target/`, `node_modules/`, `.mooncakes/`, `_build/` and `__pycache__/`, and reproduces
symlinks instead of following them.

For the guarantee to be physical rather than procedural, mount the seed **read-only** and let
the copy be the only writable place (see `deploy/compose.ephemeral.yaml`).

A session the console starts always gets this shape, whether it is a container or a Pod: the
seed is read-only, the copy is `$LIMES_HOME/ephemeral/<session>/work`, and the person's side is
`$LIMES_HOME/human/<session>/inbox.jsonl`, mounted at `/human` read-only inside the agent. The
console writes messages there and the host reads them from there, so the model can read what a
person said and cannot write it — the same property the manifests have, for the path that
starts sessions from the UI.

`LIMES_SKILLS` (default `/skills`) is a **read-only** directory of `SKILL.md` files. The host
scans it once per run and writes `<session>/skills/index.json`; the prompt points at that
index, and the model reads whichever skill it decides it needs. Nothing is injected into the
prompt — a catalog the model never opens costs no tokens.

`LIMES_AUDIT_FILE` (default `/audit/usage.jsonl`, empty disables) is the gateway's usage
ledger: one JSON line per forwarded model call. It is written where the agent's container
cannot reach, so a session cannot rewrite what it spent; `meta.json` is a convenience. The
shipped manifests mount it as its own volume. On the containerized local path `start` fixes
`LIMES_AUDIT_FILE=/state/audit/usage.jsonl` in the console container (a host
`LIMES_AUDIT_FILE` is ignored), so the console's audit file is `<home>/audit/usage.jsonl` and
the socket launcher mounts that directory at `/audit` in the gateway container only, with
`LIMES_AUDIT_FILE=/audit/usage.jsonl`. For a hand-run `serve` or legacy host-CLI launch the
launcher resolves `LIMES_AUDIT_FILE` (or `<home>/audit/usage.jsonl`), keeps its basename under
`/audit`, and applies the same directory rules; see [audit](audit.md) and
[local-first](local-first.md).

`LIMES_API_TAGS` is a comma-separated list put on the request body as `"tags": [...]`. Some
gateways require it for attribution — the Nous Portal, for example, rejects requests without
a `user=…` tag.

## Version control in a session

The shipped image has no VCS at all, so a session that needs local history uses a second one:
`just image-toolbox` builds `limes:toolbox` (63 MB, FROM the shipped image) from
`deploy/container/Containerfile.toolbox` — the shipped image plus jj 0.48.0 (static musl, release
tarball pinned by sha256), and **deliberately no git**. It is manual only:
`just image` does not build it, and neither `just check` nor the release workflow references
it, so a mistake there cannot reach a published tag.

The missing git is the boundary, not an oversight. jj's Git backend is native for local work,
so `jj git init --colocate` reads an existing `.git/` history with no git binary, and
`status`, `diff`, `log`, `describe`, `new`, `absorb`, `bookmark`, `squash` and `undo` all run
offline. `clone`, `fetch` and `push` shell out to `git`, so they fail: there is no remote and
no credential in the image, because credentials live in the gateway and the platform, never in
a sandbox. The identity is baked in as `JJ_USER=agent` / `JJ_EMAIL=agent@localhost`; override
it with `-e JJ_USER=...`. [ADR 0007](adr/0007-tools-and-verification.md) records why jj is
inside the sandbox and why distribution and credentials stay outside it.

Run it against a workspace by hand:

```bash
just image-toolbox
podman run --rm -it --entrypoint /bin/bash -v "$PWD:/work" -w /work limes:toolbox -lc 'jj status'
```

In a session, `LIMES_WORKDIR` names the tree and the agent's image is the toolbox variant, so
the model's `bash -lc` gets the same shell plus `jj` and still no `git`; the deployment shape
is in [deploy](deploy.md#a-session-that-needs-version-control). The model's instructions are
[skills/jj/SKILL.md](../skills/jj/SKILL.md) — indexed like any other skill, with no part of it
in the prompt unless the model opens it.


## Durable sessions and external supervisors

A durable session is a session directory plus a workspace and a gateway ledger. The
container runtime may restart a process; it does not decide what the agent does next.
Keep these paths on persistent storage:

```text
/state/sessions/<id>/   meta.json, memory/, journal.jsonl, checkpoints/, human/
/work/                  workspace
/audit/                 gateway usage ledger
```

With Docker/Podman, use a named volume or bind mount and a restart policy, then invoke
the explicit resume path after the process is restarted:

```sh
docker run --restart=on-failure \
  -v limes-state:/state -v limes-work:/work -v limes-audit:/audit \
  ghcr.io/xudaotutou/limes:edge \
  limes run --session <id> --resume
```

With Kubernetes, a StatefulSet or Job with a PVC and `restartPolicy: OnFailure` is the
substrate; the operator (or an external supervisor) invokes `limes run --session <id>
--resume`. The console does not auto-resume a session and the host does not auto-retry a
journal `started` record. `journal.jsonl` marks started-without-finished operations
`unknown`; inspect external systems before retrying.

Journal events carry a schema version (`v`, currently `1`; an older line without it reads as
version 1). `session.resumed` records `resume_count`, and the recovery briefing states that
number as a fact — it is how an operator or the model sees a crash loop; neither the host nor
the console acts on it. The host journals each delivered human line as a `human.message`
fact (`offset` = end byte offset in the inbox, `bytes`/`sha256` of the delivered line,
`preview` capped at 200 chars), states `Human messages recorded as delivered: N.` in the
briefing when any exist, and on `--resume` restores the checkpoint's `inboxOffset` only from
a verified checkpoint — so a message already covered by the last verified checkpoint is not
delivered again, while a stale or absent checkpoint falls back to byte 0 (at-least-once: a
message delivered after the last checkpoint may repeat, never be lost; see
`docs/limitations.md`). `command.started` records the workdir; `execute-until` adds its
`stop_on` list and `hang_s` when given, and `execute-stream` adds `"stream": true` and
`hang_s`. `command.finished` records the status, exit code, duration in milliseconds,
`stopped_early` and `truncated` (the same facts the exec record keeps). `task.wait` records each
wait on a background task: the call, the waited task id, `timeout_s`, `waited_ms`, the
returned `state` (`running`/`done`/`cancelled`/`failed`/`error`) and, when it completed, the
exit code. A sub-agent's `session.started` records `parent` (the parent session id) and
`parent_call_id` (the parent's `task.started` call), so the tree is reconstructible from
facts. Started-without-finished pairing uses the call id and, for tasks, the task id: a
finished task is not reported as unknown.

`limes journal <id> --summary` prints a deterministic read model over the facts: event count
and sequence range, resume count, per-kind counts, started-without-finished operations, wait
states, task counts and the last checkpoint. It is derived, not stored, and adds no decision
and no advice; `--json` still prints the raw events.

A checkpoint (`checkpoints/latest.json`, written at a turn boundary from `memory.write`) also
carries the recovery-start facts as of that moment, derived from the journal: `resumeCount`,
`pendingCalls` (unresolved `*.started` operations: `kind`, `call_id`, `task_id` when present,
and `label` capped at 200 chars, with the same call-id/task-id pairing the briefing uses) and
`waitingTasks` (sorted task ids a `task.wait` observed running with no `task.finished`). The
briefing's `Latest checkpoint:` line and the summary's `last checkpoint:` line state those
counts when the checkpoint has them (`(when written: P pending call(s), W waiting task(s))`
and `, pendingCalls P, waitingTasks W`); an older checkpoint without the keys omits those
counts (the verification suffix still applies). The `Latest checkpoint:` line also states
whether the checkpoint verifies: `; verified against the transcript and journal` when
`verify_checkpoint` passes, `; stale (<reason>)` otherwise (the summary's checkpoint line
does not verify). They are a snapshot of facts, not a plan: the journal remains the source of
truth.

The console's `POST /api/sessions` accepts an optional `request_id` (1–128 bytes). The id is
stored with the launch record in `console.db` (`launches.request_id`); a duplicate returns the
newest launch row for that id as the original session with `"replayed": true` and starts
nothing. This deduplicates sequential retries of our own API — it is not exactly-once for
external effects, and two simultaneous requests are not serialised (the console is
single-operator). A new intent needs a new id.

## The Wasm tool loop: build, serve, register, call

The tool loop is closed ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md);
[mcp.md](mcp.md#the-tool-loop-closed)). Phase 1 model-proposed tool sedimentation
([ADR 0033](adr/0033-model-proposed-tool-sedimentation.md)) adds the **model-proposed path**:
the model explicitly proposes an artifact, the environment validates it, pure-compute tools
auto-activate under operator policy, and capability-bearing tools need an operator grant.
**Freehand check:** the model decides what to propose/call and whether to retry; the
environment supplies validation, quota/capability facts and "not served", not hidden prompt
policy; the operator grants/denies/revokes capabilities (not whether the abstraction is good);
no automatic capture of successful commands, capability-gap counter, implicit `reusable` flag,
auto-deopt, executor routing or workspace tools; see
[ADR 0033 §Freehand check](adr/0033-model-proposed-tool-sedimentation.md#freehand-check).

### Model-proposed path (Phase 1)

1. **Build and test** in a `limes:code-moonbit` session with `forge` (and `shell`) granted:
   `limes-forge build <dir>` writes `<dir>/dist/tool.wasm` + `dist/tool.manifest.json`;
   `limes-forge test <dir>` runs it through `limes-toolhost run`. The grant is `allow_forge`
   in the console (`LIMES_ALLOW_FORGE` in the agent environment, default off; bare CLI/legacy
   unset allows). With the grant off the host refuses a command whose first token is
   `limes-forge` and names the grant in the refusal. This is a best-effort grant check, not a
   security boundary: the builder image is the real gate.
2. **Propose** from the model: `limes-mcp call limes_control tool.propose
   '{"manifest_path":"dist/tool.manifest.json"}'`. `limes_control` is the console-synthesized
   MCP server, reached through the normal gateway lease (`x-limes-session-id` is added only for
   that lease); `tool.propose` is a tool there, not a sixth import or an automatic capture. The
   console validates the manifest/Wasm (≤ 256 KiB manifest, 1 B–32 MiB Wasm, exact
   schema/digests) and copies candidates to `<home>/tools/candidates/<tl_id>/`; quotas are 200
   live and 64 pending. Empty-permission pure-compute tools auto-activate (session scope by
   default; `LIMES_TOOL_AUTO_GLOBAL=1` allows shared); anything requesting
   `fs`/`net`/`env`/`process` stays pending. Invalid attempts append `tool_propose_denied` and
   return a clear error, never truncating.
3. **Review and grant** in the console's **Proposals** view (sidebar → **Proposals**, v0.19.1;
   facts plus **Grant capabilities** / **Reject** / **Revoke**, no auto-grant or ranking) or
   with the operator token and API: `GET /api/tool-proposals` (newest first),
   `GET /api/tool-proposals/{id}`, `POST /api/tool-proposals/{id}/grant` (`{scope?:
   "session"|"shared"}`, default session), `/reject` (pending only), `/revoke` (active only).
   The operator's action is a capability/safety grant, not a judgment on whether the
   abstraction is worth keeping.
   Unknown ids 404, wrong states 409, bad body/scope 400, materialize failure 500 (rolls back
   to pending with no grant/active dir). All transitions append to the append-only
   `control_events` log (`tool_proposed`, `tool_activated`, `tool_granted`, `tool_rejected`,
   `tool_revoked`, `tool_propose_denied`), separate from the eleven `console_audit` actions.
4. **Serve once**: pre-provision the toolhost with
   `limes-toolhost serve --tools-dir <home>/tools/active --listen …`, mounting the active
   directory read-only; on the local stack `docker run … --network limes-console-net -v
   "$LIMES_HOME/tools/active:/tools/active:ro" limes-toolhost:dev serve --tools-dir
   /tools/active --listen 0.0.0.0:19876`. Set `LIMES_TOOLHOST_URL=http://limes-toolhost:19876`
   (and optionally `LIMES_TOOL_AUTO_GLOBAL=1` / `LIMES_TOOL_PROPOSALS=0`) for the console;
   `start` forwards those env names. Active DB tools appear as catalog servers
   `limes_tool_<name>` at `<base>/mcp/<name>`; the toolhost scans per request, so
   activation/revocation is hot, and it never reads `console.db` or holds a DB/key/compiler.
   With `LIMES_TOOLHOST_URL` unset, active tools are recorded/granted but `served:false` and
   not listed/callable. `limes_control` appears with `LIMES_TOOL_PROPOSALS` on (default) and
   `LIMES_LAUNCHER_MCP_INTERNAL_URL` (console self URL); calling it through the gateway also
   needs `LIMES_MCP_INTERNAL_TOKEN` for the lease. The gateway's per-session lease/policy
   remains authoritative. Per-session catalogs are
   `<home>/mcp/catalogs/<session>.json`; the global `<home>/mcp/catalog.json` stays the default.
   `limes_control` and `limes_tool_*` are reserved in the operator registry.
5. **Call** from a tool-first session (`allow_shell: false`, `allow_forge: false`) through
   `limes-mcp list` / `describe` / `call`. The gateway records `mcp:<server>/<tool>` in the
   usage ledger: e.g. `mcp:limes_tool_word_count/word_count`. There is no typed `tools`
   import; each call is one shell + CLI round trip
   ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)).

### Manual / external path (unchanged)

The manual path remains for external MCP servers and manually served toolhost artifacts:

1. **Serve** manifests directly (`limes-toolhost serve <manifest...> --listen ...` — host
   loopback or the `limes-toolhost:dev` image on a private Compose/session network bound to
   `0.0.0.0` inside; give it a persistent `LIMES_TOOLHOST_STATE` path when idempotency keys
   must survive its restart; it records started/succeeded/failed/unknown facts but never
   retries a call itself).
2. **Register** with `limes-toolhost register <manifest...> --url <url> --registry <file>
   [--session <id>]... [--visibility shared|session]`: it verifies the manifest and entry
   digest, merges the `servers` entry and `sessions` allowlist, is idempotent and writes
   atomically; `--print` previews the entry without writing.
3. The console watches `LIMES_MCP_CONFIG_FILE` and hot-reloads on the next MCP-touching
   request, rewriting the catalogs; a bad edit (including a reserved name) keeps the last good
   state.

The operator recipe for the containerized local console is in
[local-first](local-first.md#tools-wasm-tool-artifacts); K8s uses the operator-provisioned
toolhost example in [k8s/README.md](../k8s/README.md#tool-sedimentation-phase-1-adr-0033) and
[deploying](deploy.md#tools-and-the-toolhost-image). The operator registry is optional for DB
tools and `limes_control`, but still needed for external MCP servers and manually registered
artifacts. A separated sandbox still needs the broker deferred in
[limitations](limitations.md).
