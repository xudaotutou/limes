# ADR 0012 — Kiri socket-first local console

Status: accepted
Date: 2026-12-17

## Context

The console must run on a Windows/Kiri host and in Kubernetes. The existing local
`LocalLauncher` spawns the `kiri`/`docker`/`podman` CLI and operates on host paths; a console
container cannot see Windows paths or a named pipe. Kiri 0.3.3 exposes a Docker-compatible
Engine API on a Unix socket through its WSL integration
(`/mnt/wsl/kiri/sockets/<distro>/docker.sock`). The console image is already static Linux and
can mount that socket. The session soft-stop mechanism (`host.pid` + SIGUSR1) requires a shared
PID namespace and is not true for sibling containers.

## Decision

- The first shipped local path is **Kiri via the Docker Engine API on a Unix socket**
  (`LIMES_LAUNCHER=kiri-socket`). The console container mounts the socket; the thin host entry
  in `tools/limes-launcher` creates only the console container. Sessions are sibling containers
  created by `KiriSocketLauncher` (`console/launcher/kiri_socket.mbt`). No standalone host
  launcher service or provider-key agent is part of this path.
- The console gets the socket as read-only mount plus a supplementary group. Kiri's bind mount
  reports the socket as `root:root` 0660 in the container even when the host socket is
  `root:<docker-gid>`; the entry adds both the host socket gid and `0` to `GroupAdd`. The
  fine-grained alternative (a socket proxy) remains future work.
- `LIMES_LAUNCHER_HOST_HOME` is the daemon-visible state directory. Bind sources are derived by
  prefix-mapping the console's own state root; `host_home` is never inferred from a container
  path. A session workspace outside that root and an unmappable audit directory are refused.
- The launcher uses a small injectable exchange. Production uses bounded
  `curl --unix-socket` with the JSON body on stdin (so a key never reaches argv or logs);
  tests inject a fake exchange. With provider leasing enabled the gateway receives a console
  lease instead of a key; the legacy path passes the key only in the gateway's create body.
  The agent body has no key and the gateway is the only container with the audit bind.
- Soft stop is unavailable without a shared PID namespace. The socket backend returns the same
  documented 501 as Kubernetes; `DELETE /api/sessions/{id}` validates labels and captured IDs and
  removes gateway then agent. Launch records and session reading are unchanged.
- Docker/Podman local CLI profiles and K8s remain in the enum and code; this ADR adds the primary
  verified path without migrating them. A host launcher agent for named-pipe-only or remote
  runtimes is deferred and is not the default.

## Consequences

The console token has the runtime socket's authority (effective host runtime control) under the
single-operator model. The console image carries `curl` and the Kiri WSL socket mount; it does not
need a Docker/Rust client. The image and Kiri runtime must be built from this tree or newer
(the older prebuilt `ghcr.io/xudaotutou/limes:edge` predates the dynamic-musl gateway TLS fix).
The first Kiri 0.3.3 E2E reached the provider (HTTP 401 from a dummy test key) and the full
session create/gateway/DELETE path passed. After seeding `ephemeral/<session>/work` from the
fresh read-only workspace (the host treats an existing session dir as a resumed run), a
`zai/glm-5.3` session through `host.docker.internal:3425/v1` completed in 3 turns with
summary `KIRI_GLM_OK` and a shell command's `exec.jsonl` entry recorded exit 0. A later
message on that finished session restarts only the exited sibling containers with the same
session id; the transcript, counters, ephemeral work and recovered model are kept (verified
by recalling `42` after the first turn). Running sessions still receive messages through the
inbox; Delete marks the session stopped and is final.

## Update (2026-12-19): why the host entry does not apply Compose

`deploy/compose.yaml` is the single-task development/acceptance manifest; no launcher
applies it. The console's control plane now carries durable session facts (ADR 0020,
ADR 0021, ADR 0025), and those need control that the Compose project model does not give:

- **per-object identity**: a launch captures the container/Pod IDs it created and records
  them; a repeated `request_id` returns the original launch record; rollback and `DELETE`
  touch only IDs captured for that launch, and only after the three ownership labels still
  match;
- **ordered, conditional lifecycle**: gateway first (key or lease, audit bind, network
  alias), then the agent joining its network namespace; the pair is one-shot
  (`restart: "no"` in compose, `restartPolicy: Never` in Pods — auto-restarting a task would
  repeat side effects and must not refresh its budget). Recovery is explicit resume, not a
  restart;
- **reconciliation**: status, diagnostics and the lease/reaper ask the runtime "which
  containers carry this session's labels", not "is this Compose project up";
- **a deliberately narrow client**: the console image has no Docker client and no compose;
  the socket backend speaks bounded `curl --unix-socket` with the body on stdin.

A Compose project per session would put the compose CLI and project files into the console
image, add a second ownership record (project names) to reconcile against launch records and
labels, and still wrap `up` for token generation, health-gated printing, log redaction,
foreign-container refusal and rollback. Compose's "self-scheduling" is the daemon's restart
policy plus start ordering: for the console container that is one `HostConfig.RestartPolicy`
field (the Kiri entry passes `unless-stopped` by default, `--restart` overrides it); for
sessions it is deliberately off.

The two launcher backends therefore stay: Kubernetes (`deploy/kubernetes.yaml` and
`deploy/console.yaml`; the cluster schedules and restarts, the console remains the control
plane and not the supervisor) and the runtime Engine API (`kiri-socket`; the local CLI
profiles remain for docker/podman/kiri). A Compose file for a console stack becomes worth
considering only if the console gains long-lived companion services, or if the Windows/Kiri
entry gives up its token/health/ownership semantics and becomes a Compose wrapper in WSL.

## Update (2026-12-20): generalized to the socket launcher, and soft stop via kill

The Kiri-specific socket path is generalized into the **socket launcher** and becomes the only
single-host deployment launcher ([ADR 0030](0030-containerized-console-and-socket-launcher.md)):

- `LIMES_LAUNCHER=socket` (the former `kiri-socket` remains an alias) speaks the
  Docker-compatible Engine API over a Unix socket (`LIMES_LAUNCHER_SOCKET`, default
  `/var/run/docker.sock`); **`LIMES_LAUNCHER_PROFILE=kiri|docker|podman`** selects the
  runtime profile (default `kiri` for socket/`kiri-socket` back-compat). The Kiri-only
  profile refusal is gone; Podman adds `UsernsMode: keep-id` on the agent and SELinux `:z`
  stays profile-based. The launcher creates the same sibling agent + gateway pair on
  `limes-console-net` with the console alias `limes-console`; `LIMES_LAUNCHER_HOST_HOME`
  remains the daemon-visible state root and only workspaces under it are accepted.
- **Soft stop is restored on the socket path.** A running session's agent container runs
  `limes` as PID 1; `POST /api/sessions/{id}/stop` sends
  `POST /containers/<agent>/kill?signal=SIGUSR1` through the Engine API, so the existing
  human-stop listener fires and the capability `stop_command` is true. The 2026-12-17
  "501 like Kubernetes" note is superseded for the socket backend; **Kubernetes still
  returns 501** and the legacy host-CLI `local` backend keeps `host.pid` + `SIGUSR1`.
- The Linux local-first path runs the console in a container too: `limes-console start`
  bootstraps the console container on the same network, and the Windows/Kiri host entry
  (`tools/limes-launcher`) uses the same `socket` + `kiri` profile with `limes-console:dev`
  as the default image (`limes-console-kiri:dev` optional). Windows path mapping remains the
  difference between the two host entries.
- Kiri on Windows remains the entry; Kiri on Linux needs a Docker-compatible socket
  (`--socket` / `LIMES_CONSOLE_SOCKET`) because the host entry is Windows-only. The Composer
  reasoning above is unchanged.

The rest of this ADR — the Engine API over a Unix socket, the read-only socket mount and
supplementary group, `LIMES_LAUNCHER_HOST_HOME` as the daemon-visible root, the injectable
exchange with `curl --unix-socket` and the body on stdin, the gateway-only audit bind, and
the container-pair/session-record contract — stands and now covers Docker and Podman as
well as Kiri.
