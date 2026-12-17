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
