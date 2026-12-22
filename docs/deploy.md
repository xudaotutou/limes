# Deploying Limes

One human task is one **container pair** (two containers): the runtime (`limes`, which runs
the model loop) and the credential gateway (`limes-llm-gateway`, which injects the provider
credential). The credential is a console lease when provider management is enabled, or the
legacy directly configured key in standalone profiles. They share a network namespace and
nothing else. Several tasks are several pairs — the runtime has
no scheduler, so a deployment is a loop over pairs, not a service with a queue.

Two base deployment manifests ship with the repository, plus the provider profiles, the sandbox
toolchain image and an optional NetworkPolicy. `deploy/compose.yaml` is the single-task
development/acceptance manifest; the console's own launchers do not apply it — durable
launches use Kubernetes or the runtime Engine API directly
([ADR 0012](adr/0012-kiri-socket-first.md#update-2026-12-19-why-the-host-entry-does-not-apply-compose)).

## The unified deployment shape

Since 2026-12-20 the console runs in a container in **every** deployment shape, and sessions
are created through a launcher API ([ADR 0030](adr/0030-containerized-console-and-socket-launcher.md)).
The shape is the same from one host to a cluster; only the API the console calls differs:

```
[ single host ]                                       [ Kubernetes cluster ]
  host entry: limes-console setup/start                 Deployment: limes-console:dev
  (Linux) or tools/limes-launcher up/down/status        LIMES_LAUNCHER=k8s
  (Windows/Kiri)                                        │
        │ starts console container                      │ creates
        ▼                                               ▼
  limes-console container                              session Pod (agent + gateway)
   on limes-console-net            Engine API ───►      toolhost Service/Pod
   LIMES_LAUNCHER=socket
        │ creates via Engine API socket
        ▼
  agent + gateway containers on limes-console-net
```

| | single host (Docker / Podman / Kiri) | Kubernetes |
|---|---|---|
| host entry | `limes-console setup`/`start`/`down` on Linux; `tools/limes-launcher up`/`down`/`status` on Windows/Kiri | `kubectl` / the Kustomize overlays |
| console | `limes-console:dev` container, `LIMES_LAUNCHER=socket`, `LIMES_LAUNCHER_PROFILE=kiri\|docker\|podman` | `limes-console:dev` Deployment, `LIMES_LAUNCHER=k8s` |
| sessions | sibling agent + gateway containers; the gateway shares the agent's network namespace | one Pod with the same two containers |
| gateway → console | `http://limes-console:18991` on `limes-console-net` | the console Service URL |
| toolhost | operator container on `limes-console-net`; `http://limes-toolhost:19876/mcp` | operator Service/Pod, Service name in the registry |
| soft stop | Engine API `kill?signal=SIGUSR1` to the agent container (`limes` is PID 1) | 501; delete the Pod |
| console image | one image, `limes-console:dev` (`limes-console-kiri:dev` is an optional no-`kubectl` slim build) | the same image |

`deploy/compose.yaml` and `deploy/container/run.sh` are **not** launcher backends and do not
run the console: Compose is the single-task development/acceptance manifest, and `run.sh` is
the two-container CLI direct shape. The console's local path is
[Local-first console](local-first.md); Windows/Kiri is [Console on Windows and Kiri](kiri-local.md).

| file | runs where | verified how |
|---|---|---|
| [`deploy/compose.yaml`](../deploy/compose.yaml) | Docker Compose or `docker-compose` over podman | ran on AlmaLinux 9 + podman 5.8.2: the task completed, its file landed in the host workspace |
| [`deploy/kubernetes.yaml`](../deploy/kubernetes.yaml) | Kubernetes, or `podman play kube` without a cluster | schema-validated with `kubeconform -strict`, and run with `podman play kube`: both containers exited, the summary and the file were read back |
| [`deploy/networkpolicy.yaml`](../deploy/networkpolicy.yaml) | Kubernetes only, opt-in: `podman play kube` does not apply NetworkPolicy | not applied here; enforcement is the CNI's (see [Egress on Kubernetes](#egress-on-kubernetes-opt-in)) |
| [`deploy/secret.yaml`](../deploy/secret.yaml) | a template for the provider key (data key `provider-key`) | never committed filled in |
| [`deploy/console-secret.example.yaml`](../deploy/console-secret.example.yaml) | a template for the console's `limes-console-token` Secret; create the real one with `kubectl create secret` before applying the console | never applied over a real token |
| [`deploy/kustomization.yaml`](../deploy/kustomization.yaml), [`k8s/overlays/`](../k8s/overlays) and [`k8s/components/session-storage-single-node/`](../k8s/components/session-storage-single-node/) | the Kustomize install path: the base references the two manifests above (no copy), the overlays set both images and the Magpie endpoint for K3s, and both include the single-node session-storage component (three hostPath PVs/PVCs for session records, usage ledger and human channels, plus the console env/mount patch) | build-validated with `kubectl kustomize` and `kustomize build` here (kustomize v5); not applied to a cluster in this environment |
| [`deploy/container/Containerfile.sandbox`](../deploy/container/Containerfile.sandbox) | the sandbox toolchain image the OpenSandbox provider runs (`limes-sandbox:dev`): Alpine + bash/coreutils, no `limes`, no key, no daemon entrypoint | built by `just image-sandbox`; the provider PoC starts it through the lifecycle server |
| [`deploy/opensandbox/compose.yaml`](../deploy/opensandbox/compose.yaml) and [`deploy/opensandbox/kubernetes.yaml`](../deploy/opensandbox/kubernetes.yaml) | OpenSandbox as the execution provider (experimental): one host with the lifecycle server and named volumes, and the K3s/agent-sandbox shape with PVCs | YAML/TOML validated here only; `scripts/opensandbox-poc.sh` is the no-key real-runtime PoC (named-volume and host-directory modes) |

`just check` re-checks the manifests against the runtime on every run: the key stays in the
gateway, the handshake is on both sides, capabilities are dropped everywhere — so they cannot
silently drift. `scripts/check-deploy-state.sh` is the narrow guard for the
state split described below: it fails if the agent's `LIMES_HOME` moves back under `/work`,
or if the `/state` mount disappears from either manifest.

Neither manifest was applied to a real Kubernetes cluster in this environment; the pod
manifest was exercised through `podman play kube`, which consumes the same Pod spec.


## The removed split-executor profile

An earlier build shipped `deploy/compose.sandbox.yaml`, a three-service profile (agent +
gateway + `sandboxd`) where the agent reached a `sandboxd` daemon over a Unix socket in a
shared volume. That backend, its image role, its smoke script and its test suites were
**removed**; `LIMES_SANDBOX=uds` is a startup error. The remote split is the OpenSandbox
provider below (mock-tested; real integration is deferred for now), and the local lightweight
form is `LIMES_LOCAL_SANDBOX=none|auto|bwrap`
([limitations](limitations.md), [ADR 0009](adr/0009-execution-sandbox-split.md)).

`deploy/container/Containerfile.sandbox` remains as the sandbox **toolchain image**
(`limes-sandbox:dev`): Alpine + bash/coreutils, uid 1000, `/work`, no `limes`, no provider
key and no service entrypoint — the provider injects its own data plane. Build it with
`just image-sandbox` (or `podman build -f deploy/container/Containerfile.sandbox .`).

## OpenSandbox (experimental provider profile; real integration deferred)

**Not being integrated for now (2026-12-20).** The client, these profiles and
`scripts/opensandbox-poc.sh` stay in the tree for when a real deployment is wanted, but the
active execution-sandbox work is the local sandbox (`bwrap` + per-command namespaces); in-house
Wasm workloads are deferred for a mature open-source runtime (ADR 0028,
[wasm-provider.md](wasm-provider.md)). Nothing else in this section changed.

The split-executor shape in this repository is the provider: the executor is
[OpenSandbox](https://open-sandbox.ai/), an Apache-2.0 sandbox platform whose
lifecycle server creates one sandbox container per session and whose injected `execd` daemon
serves commands, background tasks and file transfer. `limes` calls that API
(`LIMES_SANDBOX=opensandbox`, `OPENSANDBOX_ENDPOINT`), so isolation, process groups,
deadlines and cleanup belong to the provider — the thin-client/provider SPI is
[ADR 0009](adr/0009-execution-sandbox-split.md)'s 2026-12-13b revision; the long-form
evaluation notes were moved out of the repository (the decision and its status live in the ADR
and [architecture](architecture.md)).

| file | shape |
|---|---|
| [`deploy/opensandbox/compose.yaml`](../deploy/opensandbox/compose.yaml) | one host: `opensandbox-server` (Docker runtime, mounts the container socket, SQLite store, API key), the `gateway`/`agent` pair, a one-shot `volume-init`, and named volumes for the workspace, the session record and `memory/` |
| [`deploy/opensandbox/kubernetes.yaml`](../deploy/opensandbox/kubernetes.yaml) | K3s: namespaces, server ConfigMap/Deployment/Service/RBAC, the server-state PVC and the two session-volume PVCs, opt-in NetworkPolicies, the agent-Pod overlay requirements, and a reference `SandboxTemplate` |
| [`scripts/opensandbox-poc.sh`](../scripts/opensandbox-poc.sh) | no-key, real-runtime PoC: start the server, create a sandbox with a named volume (or a host directory), `printf OSB-OK`, write/read through the volume, upload/download a file, delete, prove the volume outlives the sandbox, print versions/digests |

The client (`crates/host/src/sandbox_opensandbox.rs`) implements the `pvc`/`_SUBPATH` contract
below and these profiles wire it up; nothing in this section has been run against a real
OpenSandbox release from this environment. The PoC script is the gate.

### The volume contract: `host` vs `pvc`

The session's workspace and the `memory/` directory holding `transcript.json` are two optional
volumes in the create request. Each one has **exactly one** backend, selected by environment:

| mount | sandbox path (`mountPath`; workdir is also `cwd`) | platform volume (`pvc`) | host path backend |
|---|---|---|---|
| workspace | `OPENSANDBOX_WORKDIR` | `OPENSANDBOX_WORKDIR_PVC` + optional `OPENSANDBOX_WORKDIR_SUBPATH` | `OPENSANDBOX_WORKDIR_HOST` + optional `_SUBPATH` (legacy: `OPENSANDBOX_WORKDIR` alone) |
| `memory/` | `OPENSANDBOX_MEMORY` | `OPENSANDBOX_MEMORY_PVC` + optional `OPENSANDBOX_MEMORY_SUBPATH` | `OPENSANDBOX_MEMORY_HOST` + optional `_SUBPATH` (legacy: `OPENSANDBOX_MEMORY_DIR`, same path in and out) |

Rules the client enforces (a bad configuration fails the first command with a message naming
the variable, not at process start, because the sandbox is created lazily):

- exactly one backend per mount: `_PVC` together with a host path (or the legacy
  `OPENSANDBOX_MEMORY_DIR`) is a configuration error, as is `_PVC` without its mount path;
- `OPENSANDBOX_WORKDIR` / `OPENSANDBOX_MEMORY` are always **sandbox** paths: absolute, no
  `.`/`..` components; the host backend's source path comes from `_HOST` (or the legacy
  variables), and the mount path stays the sandbox path;
- `_SUBPATH` is relative, non-empty, without `.`/`..`; the volume names sent to the API are
  the client's fixed `workdir` and `memory`; a claim/volume name must be a DNS label
  (lowercase letters, digits, `-`; no `.` or `_` — Compose's default
  `limes-opensandbox_workdir` is therefore invalid as a claim name);
- `createIfNotExists` is **false** by default: the operator owns the claim/volume. Set
  `OPENSANDBOX_PVC_CREATE_IF_NOT_EXISTS=true` to let the server create a missing one, with
  optional hints `OPENSANDBOX_PVC_STORAGE`, `OPENSANDBOX_PVC_STORAGE_CLASS`,
  `OPENSANDBOX_PVC_ACCESS_MODES`, `OPENSANDBOX_PVC_DELETE_ON_TERMINATION` (sent only on that
  path; setting them without it is an error);
- `OPENSANDBOX_WORKDIR_READ_ONLY` / `OPENSANDBOX_MEMORY_READ_ONLY` mount either volume
  read-only (`memory/` must stay writable for `memory.write`, so that one is for a special
  case, not the default);
- the sandbox memory **limit** is `OPENSANDBOX_MEMORY_LIMIT` (default `512Mi`), not
  `OPENSANDBOX_MEMORY`, which is now the memory mount path; `OPENSANDBOX_CPU` stays the CPU
  limit.

What `pvc` buys you: a platform-managed volume mounted at the **same absolute path** in the
agent and in the sandbox, with no host bind mount. On Docker the claim is a named volume; on
Kubernetes it is a PVC in the server's workload namespace. That is what keeps the workspace
and shell editing of `$LIMES_TRANSCRIPT` working across a sandbox recreation, and it removes
the node-local `hostPath` problem the K8s profile previously had.

### One host: the Compose profile (named volumes)

```sh
just image image-sandbox
export OPENSANDBOX_API_KEY="$(openssl rand -hex 32)"   # local control-plane key, not a model key
export LIMES_API_KEY=sk-... LIMES_MODEL=gpt-4o-mini LIMES_SESSION_ID=s1
# One volume set per session. The prefix becomes the lifecycle claimName, so it must be a
# DNS label (default: limes-osb). Change it per session, or `down -v` between sessions.
export OPENSANDBOX_VOLUME_PREFIX="limes-osb-$LIMES_SESSION_ID"
docker compose -f deploy/opensandbox/compose.yaml up -d opensandbox-server gateway
curl -fsS -H "OPEN-SANDBOX-API-KEY: $OPENSANDBOX_API_KEY" http://127.0.0.1:8090/health
export LIMES_TASK="write hello.txt"
docker compose -f deploy/opensandbox/compose.yaml up \
  --abort-on-container-exit --exit-code-from agent
docker compose -f deploy/opensandbox/compose.yaml down       # named volumes survive
docker compose -f deploy/opensandbox/compose.yaml down -v    # + delete workdir/memory/state
```

What the profile creates:

| service / volume | purpose |
|---|---|
| `opensandbox-server` | lifecycle API on loopback `127.0.0.1:8090`, Docker socket mounted, SQLite store on `limes-osb-server-state` |
| `gateway` | the provider credential (direct in this standalone profile, or leased from the console) and the usage ledger; not reachable from the sandbox |
| `volume-init` | one-shot as root: creates `/state/sessions/<id>/memory` and `chown 1000:1000` the named volumes (a fresh volume is root-owned; the agent runs read-only as uid 1000) |
| `agent` | `LIMES_HOME=/state`, `LIMES_WORKDIR=/work`, `LIMES_TRANSCRIPT=/state/sessions/<id>/memory/transcript.json`; mounts `workdir` at `/work`, `state` at `/state`, `memory` at `/state/sessions/<id>/memory` |
| `limes-osb-<prefix>-workdir`, `-memory`, `-state` | the volumes the sandbox mounts too; `_WORKDIR_PVC` / `_MEMORY_PVC` name them |

Compose interpolates `${OPENSANDBOX_VOLUME_PREFIX:-limes-osb}` into both the volume names and
the agent's `OPENSANDBOX_*_PVC`, so they always agree. The names are pinned rather than
Compose-default because the claim-name pattern rejects `_`. Results live in the named volumes;
copy them out with a throwaway container, e.g.
`docker run --rm -v limes-osb-s1-workdir:/w -v "$PWD:/out" alpine cp -a /w/. /out/`.

#### Host-path alternative

The legacy backend still works: one host directory, bind-mounted at the same absolute path in
the agent, and the server's `[storage] allowed_host_paths` (already `/srv/limes` in the
profile) allows it. Override the agent:

```yaml
# /tmp/osb-host-override.yaml
#   docker compose -f deploy/opensandbox/compose.yaml -f /tmp/osb-host-override.yaml up ...
services:
  agent:
    environment:
      LIMES_HOME: /srv/limes/state
      LIMES_WORKDIR: /srv/limes/work
      LIMES_TRANSCRIPT: /srv/limes/state/sessions/s1/memory/transcript.json
      # An empty value counts as unset, which switches that mount back to the host backend.
      OPENSANDBOX_WORKDIR_PVC: ""
      OPENSANDBOX_WORKDIR: /srv/limes/work
      OPENSANDBOX_WORKDIR_HOST: /srv/limes/work
      OPENSANDBOX_MEMORY_PVC: ""
      OPENSANDBOX_MEMORY: /srv/limes/state/sessions/s1/memory
      OPENSANDBOX_MEMORY_HOST: /srv/limes/state/sessions/s1/memory
    volumes:
      - /srv/limes:/srv/limes
      - ../../skills:/skills:ro
      - ../../human:/human:ro
      - ../mcp:/mcp:ro
      - session:/session
```

Create and own the host root first (`sudo mkdir -p /srv/limes/work /srv/limes/state`,
`chown -R 1000:1000 /srv/limes`; on rootless podman the container's uid 1000 is a subuid on
the host, so either run the agent with `userns_mode: keep-id` or make the mapped uid the
owner — verify on the target). Compose implementations differ on whether an override's
`volumes:` list replaces or appends to the base one, so the override lists every bind mount
the agent needs; if the implementation appends, the unused named-volume mounts are harmless.

`podman` uses the same files through its Docker-compatible API (`DOCKER_SOCKET` and, if the
bridge gateway differs, `eip`/`publish_host` in the embedded TOML); Kiri is a Docker Engine API
runtime and is driven through the `docker` CLI with `DOCKER_CONTEXT`/`docker context use`. The
`configs: content:` fallback needs a Compose implementation that supports file `content`
(`docker compose` 2.23+); with an older or `podman-compose` provider, extract the TOML to a
file and bind-mount it.

### Kubernetes: PVC mode

[`deploy/opensandbox/kubernetes.yaml`](../deploy/opensandbox/kubernetes.yaml) is the control
plane plus storage: it defines `opensandbox-state` (the server's SQLite store) and the two
shared session claims. It assumes, and says so, that the cluster already has the agent-sandbox
CRDs/controller (`agents.x-k8s.io/v1beta1`, v0.5.0+; or the BatchSandbox controller if you
switch `workload_provider`), `RuntimeClass` gVisor/Kata installed on every node, a
StorageClass, and a NetworkPolicy-enforcing CNI (K3s' default flannel does not enforce it).

The claims and the namespace rule:

| claim | mounted by the sandbox at | mounted by the agent Pod at |
|---|---|---|
| `limes-osb-workdir` | `/work` (`subPath: <session-id>`) | `/work` (`subPath: <session-id>`) |
| `limes-osb-memory` | `/state/sessions/<session-id>/memory` (`subPath: <session-id>`) | the same path, same `subPath` |

A PVC is namespaced, and the lifecycle server creates its sandbox Pods in
`[kubernetes].namespace` (`opensandbox`). The agent Pod must therefore run in the **same
namespace** to mount the same claims: apply the agent Pod (`deploy/kubernetes.yaml` merged
with the overlay below) in that namespace, e.g. `kubectl -n opensandbox apply -f
your-agent-pod.yaml`, or start console sessions with `LIMES_LAUNCHER_NAMESPACE=opensandbox`.
The agent Pod also needs the `app.kubernetes.io/name: limes` label the ingress policy selects
(the console's launcher sets it; add it to a hand-applied Pod). The claims are operator-owned
(`createIfNotExists=false`), which is why they are in the manifest rather than created by the
provider.

Required agent-Pod overlay (the manifest does not own the agent Pod; the full snippet is in
the Kubernetes file's header):

```yaml
metadata:
  namespace: opensandbox
  labels:
    app.kubernetes.io/name: limes
spec:
  initContainers:                       # subPath directories, if the kubelet does not create them
    - name: osb-volume-layout
      image: busybox:1.36
      command: ["sh", "-c", "mkdir -p /osb/workdir/<session-id> /osb/memory/<session-id>"]
      securityContext: { runAsNonRoot: true, runAsUser: 1000, allowPrivilegeEscalation: false }
      volumeMounts:
        - { name: osb-workdir, mountPath: /osb/workdir }
        - { name: osb-memory, mountPath: /osb/memory }
  containers:
    - name: agent
      env:
        - { name: LIMES_SANDBOX, value: opensandbox }
        - { name: OPENSANDBOX_ENDPOINT, value: "http://opensandbox-server.opensandbox-system.svc:8080" }
        - { name: OPENSANDBOX_WORKDIR, value: /work }
        - { name: OPENSANDBOX_WORKDIR_PVC, value: limes-osb-workdir }
        - { name: OPENSANDBOX_WORKDIR_SUBPATH, value: "<session-id>" }
        - { name: OPENSANDBOX_MEMORY, value: "/state/sessions/<session-id>/memory" }
        - { name: OPENSANDBOX_MEMORY_PVC, value: limes-osb-memory }
        - { name: OPENSANDBOX_MEMORY_SUBPATH, value: "<session-id>" }
        - { name: OPENSANDBOX_PVC_CREATE_IF_NOT_EXISTS, value: "false" }
        # + OPENSANDBOX_API_KEY (from the Secret), OPENSANDBOX_IMAGE, OPENSANDBOX_SECURE_RUNTIME
      volumeMounts:
        - { name: osb-workdir, mountPath: /work, subPath: "<session-id>" }
        - { name: osb-memory, mountPath: "/state/sessions/<session-id>/memory", subPath: "<session-id>" }
  volumes:
    - { name: osb-workdir, persistentVolumeClaim: { claimName: limes-osb-workdir } }
    - { name: osb-memory, persistentVolumeClaim: { claimName: limes-osb-memory } }
```

`LIMES_WORKDIR=/work` and `LIMES_HOME=/state` stay as they are; only `memory/` is carved out of
the agent's state volume onto the shared claim. The sandbox create request then carries (the
client builds it from the environment above):

```json
"volumes": [
  {"name": "workdir", "pvc": {"claimName": "limes-osb-workdir", "createIfNotExists": false},
   "mountPath": "/work", "subPath": "<session-id>"},
  {"name": "memory", "pvc": {"claimName": "limes-osb-memory", "createIfNotExists": false},
   "mountPath": "/state/sessions/<session-id>/memory", "subPath": "<session-id>"}
]
```

Access mode and subPath: with `ReadWriteOnce` both Pods must land on the node that owns the
claim (single-node K3s is the easy case); on a multi-node cluster use a `ReadWriteMany`
StorageClass, or provision a claim per session and pin `podAffinity`. `subPath` directories
must exist before the mount; the init container above creates them (some kubelets create
them, some fail the mount — the init container makes it deterministic). Never mount
`transcript.json` as a single file: `memory.write` is tmp+rename, so the mount is the
directory.

Known limit: the console's `k8s` launcher does not yet pass the `OPENSANDBOX_*` variables or
mount `osb-workdir`, so a console-launched session still uses the local executor. The
hand-applied Pod overlay above is the path this profile supports; making the console a
provider client is later work. The NetworkPolicies select sandbox Pods by the
`app.kubernetes.io/component: sandbox` label set in the Sandbox CR template — verify the
provider carries it to the Pod (`kubectl -n opensandbox get pods --show-labels`); if it does
not, the policies match nothing and are inert rather than breaking the session.

### What remains to verify on a target machine

Docker, Podman, K3s and a real OpenSandbox server have not been run for this profile, so
the following are written down rather than measured (the separate local Kiri 0.3.3 console
smoke is recorded in [verification](verification.md)):

- run `just opensandbox-poc` (the script behind it is
  [`scripts/opensandbox-poc.sh`](../scripts/opensandbox-poc.sh)) in both volume modes
  (`OSB_VOLUME=pvc` and `OSB_VOLUME=host`) on Docker, rootless podman and Kiri; it asserts
  lifecycle, a mounted-volume write/read, execd SSE, the file round-trip, delete, and that the
  named volume outlives the sandbox, then prints the image digests to pin;
- the provider's `pvc` backend on the real release: a named volume is mounted at the requested
  `mountPath`, `createIfNotExists=false` fails clearly on a missing claim, and `subPath` is
  honored for a named volume (the K8s agent Pod mounts the same `subPath` itself, so the two
  must agree);
- the Compose `volume-init`/uid story on rootless podman (named volume ownership) and the
  server's `eip`/`publish_host` matching the bridge gateway the agent reaches
  (`172.17.0.1` for Docker, usually `10.88.0.1` for rootless podman);
- the Kubernetes path end to end: claims bound in `opensandbox`, agent Pod in the same
  namespace with the overlay, RWX (or single-node RWO), `subPath` directories, label
  propagation from the Sandbox CR template to the Pods for the NetworkPolicies, and
  `[secure_runtime]` gVisor/Kata on the node (the M3a go/no-go in ADR 0009);
- background tasks, cancellation, `stop_on` patterns, `hang_s` and streaming foreground
  commands (`execute-stream`) against execd's real SSE/log-cursor behaviour.

The `deploy/opensandbox/` files were **not** run on a real runtime in this environment: YAML
and TOML are validated, every assumption above is written in the files, and the PoC script is
the gate before calling this profile supported.

## Before the containers: what is in the workspace

The workspace is bind-mounted, so every file in it is readable by every command the model
runs. `deploy/container/run.sh` scans it first with `scripts/workspace-scan.sh`:

```bash
just workspace-scan /srv/project     # exit 1 if it finds something
STRICT=1 WORKDIR=/srv/project ./deploy/container/run.sh "..."   # refuse to start instead
```

It reports `.env*`, private keys, `.npmrc`/`.netrc`/`.pgpass`/`.git-credentials`, cloud
credential files, key material, unix sockets, and tokens embedded in `.git/config` remotes.
Compose and Kubernetes start containers directly, so there it is the operator's step — run
the scanner on `WORKDIR` before `docker compose up`, or on the directory you copy in.

Prefer a copy over a mount when the directory matters: `cp -a project /tmp/session && WORKDIR=/tmp/session`.

## Prerequisites

```bash
just image                     # ~2 minutes: musl binaries + Alpine image (installs libssl3; GHCR has the exact size)
export LIMES_API_KEY=sk-...    # the key never enters the agent container
export LIMES_MODEL=gpt-4o-mini
```

The image has to exist where the runtime looks for it: locally for Compose and
`podman play kube` (`just image` builds `limes:dev`, which both manifests use by
default), in a registry or loaded with `kind load docker-image` for a cluster — in that case
change the two `image:` lines to your tag. The published v0.16.0 image stays under the
pre-rename GHCR package and is verified under the pre-rename cosign identity; the two
packages are separate, and [the rename](rename.md) has the mapping.
`release.yml` publishes `ghcr.io/<repo>:edge` and `:sha-<short>` on every `main` push,
and `:<version>` / `:latest` on `v*` tags; it also publishes
`ghcr.io/<repo>-console` with the same tag policy. `deploy/kubernetes.yaml` and
`deploy/console.yaml` default to those GHCR images; `just image` / `just console-image`
still build local `limes:dev` / `limes-console:dev` (full, with kubectl) for podman
workflows. The unified local image is `limes-console:dev`; `just console-image-kiri` builds
the kubectl-less `limes-console-kiri:dev`, kept as an optional slim image for local
Kiri/Docker use ([Console on Windows and Kiri](kiri-local.md)).

Mirroring it: the project is Apache-2.0, so keep the root `LICENSE` and `NOTICE` with a
redistribution — `NOTICE` carries the attribution and the bundled third-party licences (the
vendored async runtime, which keeps its own Apache-2.0 copy, and wasmtime).

## A session that needs version control

The shipping **agent** image has no `git` and no `jj`, so a session that needs local history
runs a second image. (The **console** image is different: it carries `git` as a control-plane
dependency for P1b repository sources and push — see below; the agent image still has no git
and the console runs clone/push itself, never inside the session.) `just image-toolbox` builds `limes:toolbox` (~63 MB, manual only — not part
of `just image`, `just check` or a release): it is built **from the shipped image**, so the
runtime, entrypoint, uid and env are identical, with jj 0.48.0 added (static musl, tarball
pinned by sha256), deliberately **no git**, and `JJ_USER=agent` / `JJ_EMAIL=agent@localhost`
baked in. The missing git is the boundary, not an oversight: local
jj operations work (`jj git init --colocate` reads an existing git history with no git
binary; `status`, `diff`, `log`, `describe`, `new`, `absorb`, `bookmark`, `squash` and `undo`
are all native), while `clone`/`fetch`/`push` shell out to `git` and fail — no git binary and
no credential ever go into the sandbox, and publishing stays a platform step after the
session ([ADR 0007](adr/0007-tools-and-verification.md),
[operations](operations.md#version-control-in-a-session)).

## The code-moonbit builder image

`just image-code-moonbit` builds `limes:code-moonbit`, a Debian (bookworm, glibc) image with
the MoonBit toolchain under `/opt/moon` plus the same static `limes`/MCP/audit binaries, the
dynamically linked host gateway artifact (bookworm's glibc/OpenSSL; the musl artifact cannot
run here) and six harness components. It is also the **builder image for the Wasm tool loop**
([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)): it carries
`/usr/local/bin/limes-forge` (static; `just forge-static`) and
`/usr/local/bin/limes-toolhost` (static; `just toolhost-musl`) beside `moon` and `moonrun`,
so a shell-enabled session with the `forge` grant can build and test a tool artifact. It holds
no provider/MCP key and no session data. Use it when a session needs the `code-moonbit` profile,
builds tools, or the workspace does not already carry a MoonBit toolchain:

```bash
MOONBIT_VERSION=latest just image-code-moonbit   # pin a version for a reproducible build
LIMES_IMAGE=limes:code-moonbit LIMES_TASK="..." WORKDIR=/srv/project \
  docker compose -f deploy/compose.yaml up
```

The image is ~490 MB and is not built by `just image`, `just check` or a release. On the
default `limes:dev` image the profile's prompt checks for `moon` and attempts the official
installer at runtime; that path can fail offline and its install is session-local — and
`limes:dev` has neither `limes-forge` nor the MoonBit toolchain.

## Tools and the toolhost image

The tool plane's loop is closed ([mcp.md](mcp.md#the-tool-loop-closed)): a session builds a
tool in `limes:code-moonbit`; in Phase 1 model-proposed tool sedimentation (ADR 0033) the
model proposes it through `limes_control`/`tool.propose`, the console validates it into
host-owned `<home>/tools/` and `console.db` schema v4, and the operator grants capabilities
via `/api/tool-proposals` (empty-permission pure-compute tools auto-activate, session scope by
default). The operator pre-provisions the toolhost **once** with
`serve --tools-dir <home>/tools/active`, mounting the active directory read-only; it serves
each active tool at `/mcp/<name>` and hot-reloads, without reading `console.db`. The manual
path — serve explicit manifests + `limes-toolhost register` — remains for external MCP servers
and manually served artifacts. Later tool-first sessions call either kind through `limes-mcp`
→ gateway. The **toolhost service image** is separate from the builder image:

`just image-toolhost` builds `limes-toolhost:dev` (`deploy/container/Containerfile.toolhost`):
a Debian slim runtime with the static-musl `limes-toolhost` and `moonrun` under
`/opt/moon/bin`, user `1000:1000`, no compiler, no registry and no provider/MCP key.
`LIMES_TOOLHOST_IMAGE` overrides the tag. The image's `serve` executes artifacts, so its
network rule is:

- a **host process** binds `127.0.0.1:<port>`;
- a **container** on a private Compose/session network binds `0.0.0.0:<port>` inside that
  network and must be reachable **only from the gateway** — never publish the port on a public
  interface. It executes artifacts; keep it on the private network and give it no key/DB.

### The local socket stack: `limes-console-net`

On one host (Docker, Podman or Kiri), the console and every session container share the
private network `limes-console-net`, and the console container is reachable on it as
`limes-console`. Run the operator-managed toolhost on that same network, bind it inside the
network and register its network name — the gateway resolves it there:

**Model-proposed (Phase 1): serve the active directory once.** The console materializes active
DB tools under `<home>/tools/active/<name>/`; mount that directory read-only at the same path
and pass `--tools-dir`:

```sh
docker run -d --name limes-toolhost --network limes-console-net \
  -v "$LIMES_HOME/tools/active:/tools/active:ro" limes-toolhost:dev \
  serve --tools-dir /tools/active --listen 0.0.0.0:19876
# console env: LIMES_TOOLHOST_URL=http://limes-toolhost:19876
# per-tool URL: http://limes-toolhost:19876/mcp/<name>  (catalog server limes_tool_<name>)
```

`LIMES_TOOLHOST_URL` (base, trailing `/` trimmed) makes active DB tools callable; unset leaves
them `served:false` and not listed. `LIMES_TOOL_AUTO_GLOBAL=1` lets empty-permission tools
auto-activate shared (default: session); `LIMES_TOOL_PROPOSALS=0` disables `/mcp` proposals and
`limes_control` while existing DB tools keep serving. `start` forwards those three env names;
the console self URL for `limes_control` is `LIMES_LAUNCHER_MCP_INTERNAL_URL` and the service
token is `LIMES_MCP_INTERNAL_TOKEN` (same pair the gateway uses for leases). The toolhost
scans per request, so activation/replacement/revocation is hot; invalid/duplicate entries are
skipped with a warning and an unknown `/mcp/<name>` is 404. On K8s, apply
`deploy/toolhost-k8s.example.yaml` (below) and mount the console state PVC read-only; Phase 1 is
single-node. The manual manifest-register recipe follows. The console container mounts the
registry file read-only at `/mcp/registry.json`
(`LIMES_MCP_CONFIG_FILE`) and, when present, the secrets directory at
`/mcp/secrets` (`LIMES_MCP_SECRETS_DIR`); `start`/`launcher` mounts them. The
containerized local stack recipe is
[local-first](local-first.md#tools-wasm-tool-artifacts). Do not publish the toolhost port
outside the private network; it executes artifacts.

### Compose example

Compose already puts the gateway on the stack's private network (and the agent shares the
gateway's network namespace), so a toolhost service on the same network is reachable by its
service name. The raw two-container `deploy/compose.yaml` has no console, so it cannot use
DB-backed model-proposed tools; for that use the console shape (`deploy/console.yaml` or the
local `limes-console` stack above). This manual override mounts built artifacts read-only:

```yaml
# /tmp/toolhost-overlay.yaml
services:
  toolhost:
    image: limes-toolhost:dev
    command: ["serve", "/artifacts/word_count/dist/tool.manifest.json", "--listen", "0.0.0.0:19876"]
    volumes:
      - ${TOOLHOST_ARTIFACTS:-./artifacts}:/artifacts:ro
    read_only: true
    tmpfs:
      - /tmp:rw,size=8m
    cap_drop: ["ALL"]
    security_opt:
      - no-new-privileges:true
    restart: "no"
```

```bash
just image-toolhost
TOOLHOST_ARTIFACTS=/srv/tool-artifacts LIMES_IMAGE=limes:code-moonbit \
  docker compose -f deploy/compose.yaml -f /tmp/toolhost-overlay.yaml up
```

Register the artifact on the host (the container URL is the Compose service name; the
gateway resolves it on the stack network):

```bash
build/toolhost/limes-toolhost register /srv/tool-artifacts/word_count/dist/tool.manifest.json \
  --registry ./deploy/toolhost-registry.json \
  --url http://toolhost:19876/mcp \
  --server word_count --session session-b
```

Keep the registry file outside `MCP_CATALOG_DIR` (that directory is mounted into the agent
as `/mcp`) and outside `LIMES_HOME`; it is operator state, not discovery data. The toolhost
container runs as uid 1000, so the mounted artifact files must be readable by that uid.

### Kubernetes: operator-provisioned toolhost

For the model-proposed path on K8s, [`deploy/toolhost-k8s.example.yaml`](../deploy/toolhost-k8s.example.yaml)
is an applyable example (not part of the Kustomize base/overlays): a
`Deployment/limes-toolhost` + `Service/limes-toolhost` (port 19876) running as uid 1000 with a
read-only root filesystem, mounting the console's `limes-console-state` PVC **read-only** at
`/tools/active` and running:

```sh
limes-toolhost serve --tools-dir /tools/active --listen 0.0.0.0:19876
```

Build/load `limes-toolhost:dev` locally first (`just image-toolhost`; not published to GHCR
in Phase 1), apply it after the console install, and set the console env
`LIMES_TOOLHOST_URL=http://limes-toolhost:19876` (plus optional `LIMES_TOOL_AUTO_GLOBAL=1` /
`LIMES_TOOL_PROPOSALS=0`; `deploy/console.yaml` has commented examples). `limes_control`
appears with proposals on and `LIMES_LAUNCHER_MCP_INTERNAL_URL=http://limes-console:18991`;
the gateway lease that calls it needs the `LIMES_MCP_INTERNAL_TOKEN` Secret. Active DB tools are then served at
`http://limes-toolhost:19876/mcp/<name>` (catalog server `limes_tool_<name>`). Phase 1 is
single-node: both Pods mount the RWO `limes-console-state` PVC on the same node. The toolhost
has no DB, key or compiler and no Secret; keep the Service cluster-internal. Details are in
[k8s/README.md](../k8s/README.md#tool-sedimentation-phase-1-adr-0033).

The `gateway` service needs the console lease/registry path for that registry to be used:
with the console (`deploy/console.yaml`, below) the console's `LIMES_MCP_CONFIG_FILE` names the
registry, hot-reloads it, writes the catalogs, and gives the gateway `LIMES_CONSOLE_INTERNAL_URL`
/ token; the operator then starts sessions through the console. For the containerized local
stack the toolhost runs on `limes-console-net` and the registry URL is
`http://limes-toolhost:19876/mcp`; the recipe is in
[local-first](local-first.md#tools-wasm-tool-artifacts). Plain
`deploy/compose.yaml` without a console does **not** read the registry: use the Phase 1
environment path instead — set `LIMES_MCP_<SERVER>_URL=http://toolhost:19876/mcp` on the
gateway and put the server/tool in the catalog under `MCP_CATALOG_DIR` (see
[`deploy/mcp/README.md`](../deploy/mcp/README.md)). The registry file written by `register` is
the same format as the [artifact metadata example](mcp.md#artifact-metadata-and-get-apitools):

```json
{
  "servers": [
    {
      "name": "word_count",
      "url": "http://toolhost:19876/mcp",
      "auth_header": "",
      "credential": "word_count",
      "tools": [{"name": "word_count", "description": "Count words in a UTF-8 text",
                 "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}}}],
      "artifact": {
        "name": "word_count", "version": "0.1.0",
        "description": "Count words in a UTF-8 text", "runtime": "moonrun-v1",
        "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}},
        "permissions": {"fs": {"read": [], "write": []}},
        "sourceSha256": "<64 lowercase hex>", "wasmSha256": "<64 lowercase hex>",
        "visibility": "shared"
      }
    }
  ],
  "sessions": {"session-b": ["word_count"]}
}
```

The toolhost is operator-managed ([ADR 0018](adr/0018-toolhost-lifecycle.md),
[ADR 0033](adr/0033-model-proposed-tool-sedimentation.md)): the console records/leases the URL
and materializes the active directory, but never starts or stops the process. The console
pre-provisions it once; per-tool restarts/registry edits are not needed for DB tools. With no
registry, no `LIMES_TOOLHOST_URL` and no control server configured, MCP stays disabled and no
catalog is written; with the registry unset but a toolhost URL and/or control server
configured, DB tools/`limes_control` still work. Keep the toolhost off public networks and out
of the agent's mounts except as needed: it holds no key, DB or compiler, but it executes
artifacts. `deploy/toolhost-k8s.example.yaml` is the optional K8s Deployment/Service that
mounts `limes-console-state` read-only at `/tools/active`; it is not part of the Kustomize
base/overlays (the image is built locally with `just image-toolhost` and loaded into the
node).

In Compose, keep the gateway on the shipped image and give only the agent the toolbox image —
the minimal override pins one service:

```bash
just image image-toolbox
cat > /tmp/toolbox-agent.yaml <<'EOF'
services:
  agent:
    image: limes:toolbox
EOF
LIMES_TASK="record your changes with jj as you go" WORKDIR=/srv/project \
  docker compose -f deploy/compose.yaml -f /tmp/toolbox-agent.yaml up
```

The workspace is still `WORKDIR` at `/work` and session state is still `/state`. To use the
toolbox on a tree without starting a session at all:

```bash
podman run --rm -it --entrypoint /bin/bash -v "$PWD:/work" -w /work limes:toolbox -lc 'jj status'
```

Do not add a git binary or a credential to either **agent/sandbox** image to make `push` work:
the sandbox is a trust boundary, the console owns long-lived credentials (including P1b's Git
token) and the gateway receives only a per-session lease or legacy key, so publishing is a
platform step — P1b's person-initiated push from the console's work copy — not a capability
inside the session.

## Compose: one host, one session

From the repository root:

```bash
mkdir -p workspace
docker compose -f deploy/compose.yaml up
```

That is the whole deployment. It ends by itself: the agent writes `/session/agent.done`
when its session finishes, and the gateway — which serves forever otherwise — exits when it
sees that file. To get the session's exit code as the command's exit code (for scripts):

```bash
docker compose -f deploy/compose.yaml up --abort-on-container-exit --exit-code-from agent
```

What each service is:

| service | holds | network |
|---|---|---|
| `gateway` | a console provider lease or legacy `LIMES_API_KEY`; listens on `127.0.0.1:18990` | its own address on the compose network |
| `agent` | the model loop and the model's `bash -lc` commands; no key | joins the gateway's namespace, so loopback only |

Session state is kept apart from the workspace, on two separate mounts:

| mount | holds |
|---|---|
| `${WORKDIR:-./workspace}` → `/work` (bind) | the project tree and everything the model writes |
| `limes_state` (Compose key `state`) → `/state` (named volume) | `LIMES_HOME`: transcripts, `meta.json`, logs |

The split is the point: `/work` is writable by the model's commands, so a session record kept
inside it could be rewritten by the model, and deleting the workspace would delete the record.
`limes_state` survives deleting `workspace/`; `docker compose down` keeps it, `down -v`
deletes it. The image has to own `/state` for uid 1000; with an image that does not, make the
fresh volume writable once:
`docker run --rm -v limes_state:/state alpine chown 1000:1000 /state`.

Knobs, all environment variables on the `up` line:

| variable | meaning | default |
|---|---|---|
| `LIMES_TASK` | the task text | "say hello and write it to hello.txt" |
| `WORKDIR` | host directory mounted at `/work` | `./workspace` (relative to `deploy/`) |
| `LIMES_MODEL` | model id | `gpt-4o-mini` |
| `LIMES_API_BASE`, `LIMES_API_STYLE` | provider base and shape (`openai`/`anthropic`) | OpenAI |
| `LIMES_MAX_TURNS`, `LIMES_MAX_COST` | ceilings; `LIMES_MAX_COST` is micro-dollars | unset |
| `AGENT_MEMORY`, `AGENT_CPUS` | container ceilings | `1g`, `1` |
| `LIMES_IMAGE` | image tag to run | `limes:dev` |
| `STRICT` | `1` makes the workspace scan refuse to start | unset (warn) |
| `LIMES_AGENT_SHA256` | pin the run's own component: a different file refuses to run | unset (accept) |
| `LIMES_HARNESSES` | extra loops an agent task may name, `name=path` comma-separated; the image ships `plan`, `code`, `verify`, `research`, `code-moonbit` under `/opt/limes/` | unset (only the run's own loop) |

`podman` instead of Docker: the file works through the Docker-compatible API, e.g.
`DOCKER_HOST=unix:///run/podman/podman.sock docker compose -f deploy/compose.yaml up`
(this is how it was verified). `podman-compose` is not tested.

### Where the results are

- the session's exit code (and its one-line summary on stdout),
- the session record on the `limes_state` volume, at `/state/sessions/<id>/` inside the
  container: `transcript.json`, `meta.json`, `log/tasks/index.jsonl`. It is outside `/work`,
  so deleting `workspace/` does not delete the record,
- whatever the model wrote into `workspace/`,
- `limes sessions` / `limes show <id>` against that `LIMES_HOME`, without starting the
  stack again:

  ```bash
  docker run --rm -e LIMES_HOME=/state -v limes_state:/state \
    --entrypoint limes limes:dev sessions
  ```

  The same volume can be mounted on the host and read with
  `LIMES_HOME=<mount> limes sessions` (or followed with `limes watch`), or copied out with a
  throwaway container.

## Kubernetes: one session, one Pod

The Pod has the same two containers. Containers in a Pod share a network namespace, which
is exactly what the gateway arrangement needs.

```bash
# 1. make the image reachable by the cluster
docker tag limes:dev registry.example.com/limes:0.16.0
docker push registry.example.com/limes:0.16.0
#    or, with kind:
#    kind load docker-image limes:dev
#    then edit both `image:` lines in deploy/kubernetes.yaml

# 2. the provider key, once — create the Secret BEFORE applying the Pod
kubectl --context <context> create secret generic limes-credentials \
  --from-literal=provider-key="$LIMES_API_KEY"

# 3. run one session
kubectl --context <context> apply -f deploy/kubernetes.yaml
kubectl --context <context> logs -f limes-session -c agent
```

`<context>` is the cluster in your kubeconfig: pass `--context` on every command (or pick it
once with `kubectl config use-context`) so the Secret and the Pod land in the same cluster.
The Secret must exist before the Pod is created, with data key `provider-key`. This standalone
Pod profile uses the legacy direct-secret path; the console manifest can also lease this
Secret's provider through the console registry (the opt-in provider-lease path, ADR 0016).

The gateway's `LIMES_API_BASE` and `LIMES_API_STYLE` (`openai` or `anthropic`) name the model
endpoint the gateway itself calls. If that is Magpie, use its in-cluster Service DNS, e.g.
`http://magpie.<namespace>.svc.cluster.local:<port>/v1` (or `http://magpie:<port>/v1` from a
Pod in the same namespace), or an outside URL the Pod can reach. `127.0.0.1` inside a Pod is
that Pod — never the node or your workstation. The agent's own `LIMES_API_BASE` is
`http://127.0.0.1:18990/v1`, the gateway sidecar in the same Pod; that loopback is what keeps
the agent keyless.

The Pod reaches `Succeeded` on its own: the agent writes `/session/agent.done` (an
`emptyDir` shared by the two containers) and the gateway exits when it appears. Without
that handshake a sidecar that serves forever would keep the Pod `Running` after the session
had finished.

The Pod carries the same split as Compose: `workspace` (`emptyDir` at `/work`) for the
project tree, `state` (`emptyDir` at `/state`, the agent's `LIMES_HOME`) for the session
record. `emptyDir` is deliberate for the state too — a session is one Pod, so its record
needs no life beyond the Pod, and moving a session to another node is `limes ship` /
`limes adopt` (a verified bundle), not a shared filesystem. Swap in a
`PersistentVolumeClaim` when records must outlive the Pod on this cluster. For
console-launched Pods on K3s, the Kustomize install below does this with shared claims (see
[Kustomize install](#kustomize-install-k3s-and-magpie)).

Getting the work out:

```bash
kubectl cp limes-session:/work ./session-output -c agent
kubectl cp limes-session:/state ./session-record -c agent
kubectl logs limes-session -c gateway        # the gateway's own errors, if any
```

Keeping it beyond the Pod: replace either `emptyDir` with a `PersistentVolumeClaim` (both
have the lines to swap). For the memory ceiling, `emptyDir: { medium: Memory }` if you
prefer tmpfs semantics.

### As a Job instead of a bare Pod

A bare Pod is the one kind both `kubectl apply` and `podman play kube` accept. On a real
cluster you probably want a Job for completion tracking, retries and a deadline:

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  name: limes-session
spec:
  backoffLimit: 0            # every retry spends tokens; retry only known-transient failures
  activeDeadlineSeconds: 1800
  template: <the Pod spec from deploy/kubernetes.yaml without its metadata>
```

A Job finishes when every container terminates, which is why the done-file handshake above
matters here too.

### Egress on Kubernetes (opt-in)

[`deploy/networkpolicy.yaml`](../deploy/networkpolicy.yaml) is an optional NetworkPolicy for
the session Pod: no ingress, and egress only to DNS plus public addresses. It excludes the
private ranges (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, and IPv6 `fc00::/7`,
`fe80::/10`) and the cloud metadata address `169.254.169.254`, so a model command cannot
reach cluster-internal services or take node credentials, while DNS and the provider's public
endpoint still work:

```bash
kubectl apply -f deploy/networkpolicy.yaml
```

Three caveats decide whether it does anything. It is **opt-in** and separate from
`deploy/kubernetes.yaml` on purpose — that Pod manifest stays consumable by `podman play
kube`, which does not apply NetworkPolicy. **Enforcement is the CNI's**: a cluster whose
plugin does not implement NetworkPolicy accepts the object and enforces nothing. And if the
model endpoint is on a **private network**, its CIDR has to be added to the `except` list or
the session loses its provider. It has not been tested here on a cluster with an enforcing
CNI.

## The console (optional)

A bare session needs no console, and everything above works without one. The console is what
turns "one container per session" into something a person can drive: a MoonBit control plane
on MoonBack 0.9.0 (`console/`) with a JSON API over the sessions on this machine, the browser
UI as static files, and a launcher that starts the containers or Pods itself. Since
[ADR 0030](adr/0030-containerized-console-and-socket-launcher.md) the console server always
runs in a container: on one host the `limes-console setup` / `start` host entry (or
`tools/limes-launcher` on Windows/Kiri) starts the `limes-console:dev` container, which runs
`serve` with `LIMES_LAUNCHER=socket`; on Kubernetes the same image runs as the Deployment with
`LIMES_LAUNCHER=k8s` ([Local-first console](local-first.md),
[Console on Windows and Kiri](kiri-local.md)). The rest of this section covers the console
image, the K8s Deployment and their env.

```bash
export LIMES_CONSOLE_TOKEN="$(openssl rand -hex 32)"   # required; it refuses to start without
LIMES_LAUNCHER=none \
  LIMES_HOME=/var/lib/limes \
  LIMES_UI_DIST=build/ui \
  limes-console                                          # listens on 127.0.0.1:18991
```

That env-driven invocation still works for a read-only or hand-run console; it is what
`serve` inside the container does. The launcher choices:

- **`LIMES_LAUNCHER=none` is the read-only default**: list, read, message, stop — but
  `POST /api/sessions` answers 501 and says why, so a console without a container runtime is
  still useful (and the browser shows that sentence verbatim).
- **`socket`** (the former `kiri-socket` is an alias) is the single-host launcher: it speaks
  the Docker-compatible Engine API over a Unix socket (`LIMES_LAUNCHER_SOCKET`, default
  `/var/run/docker.sock`) with `LIMES_LAUNCHER_PROFILE=kiri|docker|podman`, and creates the
  sibling agent + gateway containers on `limes-console-net` with the console reachable as
  `http://limes-console:18991`. A local launch mounts the console's usage-ledger directory
  read-write at `/audit` in the gateway container only. That is what `limes-console start` and
  `tools/limes-launcher up` configure.
- **`k8s`** creates one Pod per session with `kubectl`; the console Service is the internal
  lease URL and the toolhost is a separate Service/Pod.
- **`local` / `kiri` / `docker` / `podman`** are the legacy host-CLI launcher, kept for
  compatibility and tests; they are not a deployment shape (the console would have to run on
  the host with the runtime CLI). `serve` with one of these still works.

All of them need a provider source: the console-owned provider registry/lease
(`LIMES_PROVIDER_CONFIG_FILE` plus `LIMES_PROVIDER_SECRETS_DIR`, with the internal console
URL/token) or the legacy `LIMES_LAUNCHER_KEY_SECRET` / `LIMES_PROVIDER_KEY_FILE` path.
- **It can own the provider registry and credential files** and leases one provider to each
  session gateway without putting the key in the agent; it decides nothing from
  model-written content; the
  security model is [ADR 0006](adr/0006-console-control-plane.md),
  [ADR 0010](adr/0010-moonbit-console.md) and
  [ADR 0011](adr/0011-single-operator-console.md), the options are in
  [console/README.md](../console/README.md), and the local setup/start flow is in
  [local-first](local-first.md).
- **It is single-operator.** `LIMES_CONSOLE_TOKEN` is the only credential and authenticates
  every `/api/*` request; `LIMES_CONSOLE_TOKEN_USER` (default `operator`) labels the
  operator on owner and audit fields. There are no per-user identities, alternate
  authentication modes, or administrator-only endpoints: the token holder sees every session
  under the home and may call retention report/prune. Removed authentication-mode variables
  are ignored; the token is still required.
- **Kubernetes**: `deploy/console.yaml` is the Namespace, Deployment, Service, ServiceAccount
  and the minimal Role (create/get/delete Pods in one namespace). It defines no Secret: both
  `limes-console-token` and `limes-credentials` must already exist (see below). It needs an
  image that contains the console and `kubectl`; the workspace image does not.
- The console is **single-replica by design**: `console.db` (launches, `request_id`
  idempotency, console audit, file-facts metadata) lives on its own volume and is a SQLite
  WAL database (single writer), so two replicas would have two answers and cannot share one
  DB. Multi-node/HA is Phase 3 of [ADR 0032](adr/0032-sqlite-wal-control-plane-store.md)
  (Postgres).
- **The console image.** `deploy/container/Containerfile.console` is runtime-only: it copies
  the static MoonBit console (`build/console/limes-console`, built by
  `just moon-console-musl`) and `build/ui` into `alpine:3.20` with `kubectl`, and installs
  `git` (plus `ca-certificates`/`curl`) for P1b repository sources and push — a console
  control-plane dependency, not a model/agent tool. `Containerfile.console-image` is for hosts
  without a local static link (Windows/kiri): its Debian builder stage installs the MoonBit
  toolchain, runs `moon update`, builds the static console through `scripts/mooncc`
  (gcc `-static`) and copies that binary into the same runtime stage, which also carries
  `git`; the UI is still the caller's `build/ui`. The image therefore grows by the `git`
  package; the console is the only image that gets git for clone/push (the agent/sandbox
  images remain unchanged, and `limes-console-kiri:dev` carries git too for local Kiri). `just console-image` builds
  `limes-console:dev`; `just console-image-kiri` builds the same console without `kubectl`
  (`limes-console-kiri:dev`, an optional slim image); `just console-images` builds both from
  one static console build. `limes-console:dev` is the single image for both local and K8s
  deployments ([ADR 0030](adr/0030-containerized-console-and-socket-launcher.md)).
  `release.yml` runs the console smoke and golden suite, builds the static console,
  smoke-tests the image, and publishes both images to GHCR.

### Console on Kubernetes

Create the namespace and both Secrets **before** applying `deploy/console.yaml`, and pass the
same `--context` to every command:

```bash
# The manifest applies the `limes` Namespace; create it first so the Secrets can exist
# before that apply (the manifest's apply then updates the existing Namespace).
kubectl --context <context> create namespace limes

# The console's bearer token (data key: token).
kubectl --context <context> -n limes create secret generic limes-console-token \
  --from-literal=token="$(openssl rand -hex 32)"

# The provider key each session Pod's gateway reads (data key: provider-key).
kubectl --context <context> -n limes create secret generic limes-credentials \
  --from-file=provider-key=/secure/limes-provider-key

kubectl --context <context> apply -f deploy/console.yaml
```

`deploy/console.yaml` defines no Secret object: `kubectl apply -f deploy/console.yaml` cannot
overwrite a real token. [`deploy/console-secret.example.yaml`](../deploy/console-secret.example.yaml)
shows `limes-console-token`'s shape, but it is a template — never apply it over an existing
Secret, because apply would replace the token with the placeholder. Creating the Secrets before
the apply is the rule: a missing Secret leaves the console Pod or a session Pod in
`CreateContainerConfigError`.

**P1b Git token (optional).** For private HTTPS remotes, create a third Secret (e.g.
`limes-git-token`, key `token`) and set it on the console Deployment: either mount it as a
file (e.g. `/secure/git.token`) and set `LIMES_GIT_TOKEN_FILE=/secure/git.token`, or pass
`LIMES_GIT_TOKEN` via `secretKeyRef`. The commented examples in `deploy/console.yaml` show
both, plus the `/secure` mount; the base manifest ships neither, so public clones run
anonymously. The token is a console-side runtime secret: never in the image, a manifest value,
`console.db`, a source row or a session Pod env. SSH remotes are not supported (no keys in the
image); clone/push need console egress to the remote (HTTPS/HTTP, `file://` only for local
tests).

The launcher's `LIMES_LAUNCHER_API_BASE` and `LIMES_LAUNCHER_API_STYLE` (`openai`, `anthropic`
or `auto`, lower-case) become each session gateway container's `LIMES_API_BASE` and
`LIMES_API_STYLE`; they are commented out in the manifest. Both are unset by default and
passed through verbatim — unset leaves the gateway image's default, and the console invents no
URL. For Magpie use its in-cluster Service DNS, e.g.
`http://magpie.<namespace>.svc.cluster.local:<port>/v1` (or `http://magpie:<port>/v1` from a
Pod in the same namespace), or its outside URL when session Pods can reach it. `127.0.0.1`
inside a session Pod is that Pod, not the node or your workstation, so it can reach only the
Pod's own gateway sidecar (`127.0.0.1:18990`), never a Magpie outside the Pod.

### Kustomize install (K3s and Magpie)

`deploy/kustomization.yaml` is the Kustomize base for the two manifests above — it references
them, it does not copy them — and `k8s/overlays/` holds the install overlays:
`magpie-in-cluster` for a Magpie Service in the same cluster and `magpie-external` for a
public endpoint (a placeholder URL to edit). An overlay sets both images
(`ghcr.io/xudaotutou/limes:edge` for the runtime, `ghcr.io/xudaotutou/limes-console:edge` for
the console), the console's `LIMES_LAUNCHER_API_BASE`/`LIMES_LAUNCHER_API_STYLE`, and deletes
the one-off session Pod, so applying an install does not start (and bill) a sample task. No
Secret object and no `secretGenerator` is part of either kustomization.

Both overlays also include `k8s/components/session-storage-single-node/`: three static
hostPath PVs/PVCs (`limes-session-records` → `/var/lib/limes/session-records`,
`limes-usage-ledger` → `/var/lib/limes/usage-ledger`, `limes-human-channels` →
`/var/lib/limes/human-channels`; `ReadWriteMany`, `storageClassName: ""`, reclaim `Retain`)
and a strategic-merge patch on the console Deployment adding `LIMES_LAUNCHER_STATE_PVC`,
`LIMES_LAUNCHER_AUDIT_PVC`, `LIMES_LAUNCHER_HUMAN_PVC`,
`LIMES_AUDIT_FILE=/state/audit/usage.jsonl`, `/state/sessions` (`subPath: sessions`),
`/state/workspaces` (`subPath: workspaces`) and `/state/ephemeral` (`subPath: ephemeral`)
mounts of the session-records claim, a `/state/audit` mount and a `/state/human` mount (the
claim root). Without it, session Pods use `emptyDir`, the console cannot see their records
after the Pod ends, messages do not work, and file sources are off (`GET /api/host` reports
`files: false`; uploads and a create with `sources` are refused with 400 and a clear message).
The **P2 local host bridge** is local-only and does not exist on Kubernetes: `GET /api/host`
keeps `host_bridge: null`, no manifest/Service/volume/new env is added, and the UI hides
Open a folder… / Save to folder… there ([k8s/README.md](../k8s/README.md#local-host-bridge-p2)).
The console's control-plane store and host-only file facts are not on that shared claim:
`console.db` (+ `-wal`/`-shm`; launches, idempotency, audit, file-facts metadata) and the
artifact snapshot blobs under `$LIMES_HOME/files/<session>/artifacts/` stay on the console's
own `/state` PVC (`limes-console-state`, from `deploy/console.yaml`), so the session Pod never
sees them. Because WAL needs a local POSIX filesystem, `console.db` must not be placed on an
NFS/SMB/RWX claim; K8s stays single-node for the console DB in Phase 1. The claim names, host
paths and shape are shared with the validated Kiri single-node design
(`scripts/kiri-session-storage.ps1`); apply one path, not both.

| variable | console mount | session Pod mount | purpose |
|---|---|---|---|
| `LIMES_LAUNCHER_STATE_PVC` | claim's `sessions/` at `/state/sessions` (`subPath: sessions`), `workspaces/` at `/state/workspaces` (`subPath: workspaces`) and `ephemeral/` at `/state/ephemeral` (`subPath: ephemeral`) | claim at `/state`; `/work` is `workspaces/<session>` (`subPath`, read-only) | session records outlive the Pod and `GET /api/sessions` sees them; the shared claim makes **file sources and P1b repository/project seeds** work (`GET /api/host` `files: true`) — the console materializes uploads under `workspaces/<session>/sources/` or clones a repo into `workspaces/<session>/` (including `.git`) and reads the work copy/diff from `ephemeral/<session>/`; `console.db` and snapshot blobs (`files/<session>/artifacts/`) stay on the console's own `limes-console-state` PVC, not on this claim |
| `LIMES_LAUNCHER_AUDIT_PVC` | claim at `/state/audit` | claim at `/audit` | the gateway's `usage.jsonl` ledger for the spend quota |
| `LIMES_LAUNCHER_HUMAN_PVC` | claim root at `/state/human` (no subPath) | same claim read-only at `/human` (`subPath: <session>`) | human messages, P1a human files and P1b `project.md`: console writes `<home>/human/<session>/inbox.jsonl`, `<home>/human/<session>/files/<relpath>` and `<home>/human/<session>/project.md`; host reads `/human/inbox.jsonl`, `/human/files/<relpath>` and `/human/project.md`; when this claim is not shared the Pod sees human files/`project.md` only if they exist in its own mount (i.e. `project.md` is not delivered — the session still starts, no separate refusal); `human_files` rows stay in `console.db` on the console's own PVC |

The human claim must be writable by console uid 1000 and readable by the session Pods.
Messages and P1a human-file attach work only when `LIMES_LAUNCHER_HUMAN_PVC` is configured and
the claim is mounted on both sides; when it is unset or not mounted, the console's
message API still refuses, human-file attach is refused (501 when the launch record's
`human_claim` is missing/mismatched), and the UI disables messaging/human-file attach, while
the rest of the console keeps working. P1b `project.md` is written unconditionally under
`<home>/human/<session>/`; it reaches the Pod only when the human claim is shared — without it
a project session is still created and works, but the agent does not see `project.md` (there is
no separate refusal; instructions are silently not delivered). Human-file bytes live on this claim at
`<home>/human/<session>/files/<relpath>`; `human_files` rows are in `console.db` on the
console's own PVC, so back up the DB and the human claim together. Human-channel directories
are created `0755` and files `0644` (a pre-existing human directory's mode is preserved) so
the Pod can read `/human/files/…` as its own uid; `inbox.jsonl` is `0644` for the same reason.
The Pod's `/human` mount is read-only, the console is the only writer, and human files are not
secret (readable by anything that can read the claim); `project.md` follows the same
`0644`/`0755` rules. Declared artifacts (`outputs/artifacts.json`) need no new storage: the
manifest is read from the workspace copy and snapshot bytes stay under
`<home>/files/<session>/artifacts/` on the console's own PVC. **P1b repository/project
sessions** need the shared session-records claim for their seed; `project.md` reaches the Pod
only when the human claim is also shared (no separate refusal). The console image carries
`git`, and clone/push need egress to the Git remote plus a token. On K8s use a
Secret file (`LIMES_GIT_TOKEN_FILE`, e.g. mounted at `/secure/git.token`) or an env
`LIMES_GIT_TOKEN` sourced from a Secret; `/config/git.token` (`0600`) beside
`/config/provider.key` is the local-bootstrap path (the K8s console normally gets no provider
key). Never put the token in a manifest, the DB, a source URL or a session Pod env. **File sources** need
`LIMES_LAUNCHER_STATE_PVC` **and** the console's `/state/workspaces` + `/state/ephemeral`
mounts; the session Pod's `/work` is the claim's `workspaces/<session>` subPath (read-only)
so the seed the console writes is the seed the Pod reads, and the host writes its working
copy to `ephemeral/<session>/work`. `console.db` (+ `-wal`/`-shm`) and the snapshot blobs
under `$LIMES_HOME/files/` are on the console's own `limes-console-state` PVC, independent of
the shared claim; the DB is not on the RWX claim and K8s stays single-node for it in Phase 1.
`deploy/console.yaml` alone leaves the claim unset and
file sources off; the component's `console-patch.yaml` is what turns them on. See
[Files and outputs](local-first.md#files-and-outputs) for the operator flow,
[Console state store](local-first.md#console-state-store-sqlite-wal) for the DB/WAL/backup
rules, and [k8s/README.md](../k8s/README.md#files-and-outputs-file-sources) for the mount
detail.

**Console DB, migration and backups.** `limes-console-state` (1Gi in `deploy/console.yaml`)
holds `console.db` (SQLite WAL, `0600`, plus `-wal`/`-shm`; **schema v4**), upload staging, the
file-store snapshot blobs, `tools/candidates/` + `tools/active/`, the MCP catalogs and the
console's other state. Schema v3 adds nullable `sources.url/ref/commit`,
`file_sessions.mode='repo'` and the `projects` table; schema v4 adds `tools`, `tool_builds`,
`capability_grants` and append-only `control_events` (ADR 0033). On the first start after the
upgrade, the console imports any legacy `launches.jsonl`, `console-audit.jsonl` and
`files/<session>/{sources,artifacts}.json` into `console.db` once and renames consumed files
`<name>.imported` (inert; a rename failure is only a warning). A v1 DB migrates to v2 on first
open with rows preserved (`human_files` added; `artifacts.from` widened to include `declared`);
a v2 DB migrates to v3 (Git columns, `mode='repo'`, `projects`), and a v3 DB migrates to v4
(tool tables added; existing tables untouched); a fresh DB ends at v4; an older console
refuses a newer DB, so take a pre-upgrade backup if you may need to run the old binary. The
legacy importer is unchanged (it imports only `outputs`/`pinned` rows, never `declared`;
imported sources get `NULL` Git columns). Back up the DB with SQLite's
`.backup`/`VACUUM INTO` or stop the console and copy `console.db` **with** `-wal`/`-shm`;
copying only `console.db` while it runs can lose committed transactions. The DB lives on the
console's PVC, which is deleted with the namespace/PVC — back it up separately from the
hostPath session-records and human-channels directories (session records, repo seeds, work
copies, human-file bytes and `project.md` survive on the node; `console.db` including
`projects`/Git/tool rows and control events, snapshots, `tools/`, launch/audit history,
`human_files` rows and file facts do not, and `human_files` rows must be restored with the
human-channel files or they dangle).
Pushed branches live in the Git remote (not in any backup); `git.token` is a separate secret. WAL needs
a local POSIX filesystem; do not move the console's `/state` to an RWX/NFS claim. See
[ADR 0032](adr/0032-sqlite-wal-control-plane-store.md) and
[operations](operations.md#console-state-store-sqlite-wal).

The order is: host directories first, then Namespace and both Secrets, then one command. A
`hostPath` volume ignores `fsGroup`; its directories must exist owned by uid/gid 1000 and
writable (`install -d ... 0777`), or the console starts and sessions fail to write.

```bash
sudo install -d -o 1000 -g 1000 -m 0777 \
  /var/lib/limes/session-records /var/lib/limes/usage-ledger \
  /var/lib/limes/human-channels

kubectl --context <context> create namespace limes
kubectl --context <context> -n limes create secret generic limes-console-token \
  --from-literal=token="$(openssl rand -hex 32)"
kubectl --context <context> -n limes create secret generic limes-credentials \
  --from-file=provider-key=/secure/limes-provider-key

kubectl --context <context> apply -k k8s/overlays/magpie-in-cluster
```

**Single-node only:** `hostPath` pins all three directories to one node. On a multi-node
cluster, replace the three PVs/PVCs with a ReadWriteMany backend under the same names
(`limes-session-records`, `limes-usage-ledger`, `limes-human-channels`) and keep the console
patch's env/mounts, the `subPath: sessions`, `subPath: workspaces` and `subPath: ephemeral`
shapes and the human channel's claim-root/`subPath: <session>` shape unchanged — file sources
on multi-node need that RWX claim for the same reason. The host directories stay the same
three: `workspaces/` and `ephemeral/` are subdirectories of `session-records`. The console's
own `limes-console-state` PVC (holding `console.db` + snapshots) stays node-local; multi-node
and HA for the control-plane DB are Phase 3 (Postgres), not a shared WAL file. The human claim
(`limes-human-channels`) carries `inbox.jsonl`, P1a `files/` and P1b `project.md` and keeps the
claim-root/`subPath: <session>` shape; `human_files` rows stay in `console.db` on the console
PVC. P1b repo/project seeds (including `.git`) live on the shared `limes-session-records`
claim; `projects`/Git source rows stay in `console.db` on the console PVC; declared artifacts
need no new volume. The console image carries `git`; clone/push need egress from the console
Pod to the Git remote (HTTPS/HTTP; `file://` only for local/test fixtures) and a token from a
Secret file/env (or `/config/git.token` beside `provider.key` on the local bootstrap).
[k8s/README.md](../k8s/README.md#session-storage-single-node-hostpath) has the replacement
recipe, the host-directory failure mode, and the note that a hostPath is neither a security
boundary nor a backup.

The in-cluster overlay uses Magpie's Service DNS,
`http://magpie.limes.svc.cluster.local:3425/v1` (Service `magpie`, port `3425`, namespace
`limes` — edit those if yours differ); session Pods need no egress for it. The external
overlay uses `https://magpie.example.com/v1` as a placeholder — apply it with
`kubectl --context <context> apply -k k8s/overlays/magpie-external` — and documents the
egress: session Pods need DNS and HTTPS (443) to that public address and a certificate the
Pod trusts, and when [`deploy/networkpolicy.yaml`](../deploy/networkpolicy.yaml) is applied
the address must not sit in the private ranges that policy excludes (or add its CIDR to the
policy's `except` list). `127.0.0.1` is never Magpie: inside a Pod it is that Pod itself (see
above).

Override the install by editing the overlay's `kustomization.yaml`: `images[].newTag` /
`newName`, `LIMES_LAUNCHER_API_BASE`/`_STYLE` in the console patch, or `namespace:` — a
namespace change also needs the `Namespace` object renamed, and
[k8s/README.md](../k8s/README.md) has the exact two-step recipe, the image/launcher pairing
(`LIMES_LAUNCHER_IMAGE` is a string, not an image reference), the egress caveats (the shipped
NetworkPolicy does not select console-launched Pods) and the removal warning: deleting the
kustomization deletes the state PVCs (including the console's `limes-console-state`, which
holds `console.db` with launches/idempotency/audit/file-fact/`human_files` metadata and the
snapshot blobs `files/<session>/artifacts/`), the three storage PVCs and their PVs, and
the namespace, but Kubernetes never deletes a `hostPath` directory — the session records
(including upload seeds, repo seeds/`.git` and working copies), usage ledger and human channels
(including human-file bytes and `project.md`) survive on the node (copy or snapshot them if
they matter). Back up `limes-console-state` and the human channel together: the DB (including
`projects`/Git source rows), launch/audit history, file facts, `human_files` rows and snapshots
do not survive the namespace deletion, and a DB restored without the human channel leaves
dangling `human_files` rows. Pushed branches live in the remote, not in any PVC.

## podman, no cluster

Two ways, both supported:

```bash
# the imperative one: it builds the same two containers with the same flags
LIMES_API_KEY=... ./deploy/container/run.sh "inspect this repository"

# the kube one: the same manifest, no cluster
sed "s|REPLACE_ME|$LIMES_API_KEY|" deploy/secret.yaml > /tmp/limes-secret.yaml
podman secret create limes-credentials /tmp/limes-secret.yaml
podman play kube deploy/kubernetes.yaml
podman logs limes-session-agent
podman play kube --down deploy/kubernetes.yaml
```

Podman needs the key as a Kubernetes `Secret` object, which is why `deploy/secret.yaml`
exists; `kubectl create secret` is not available without a cluster.

## What a deployment does not give you

- **Command egress is open.** The agent's container has a network so that the gateway (in the
  same namespace) can reach the provider; a model command can reach the same network. See
  [limitations](limitations.md) and [ADR 0004](adr/0004-execution-boundary.md). The runtime
  still has no per-command egress policy; the Pod-level NetworkPolicy above is a manifest an
  operator opts into, not a runtime guarantee.
- **The kernel is shared.** This is a container boundary, not a VM boundary.
- **The workspace is disposable; the session record is not.** In Compose the workspace is a
  bind mount while `LIMES_HOME` is the `limes_state` named volume; in Kubernetes they are two
  separate `emptyDir`s. Delete or replace `workspace/` and the record survives, so
  `limes sessions`, `show`, `ship` and `adopt` keep working. What does not survive is a
  replaced Pod's `emptyDir`, or a compose `down -v` — move a session with
  `limes ship` / `limes adopt` rather than with a shared filesystem.
- **No queue and no scheduler.** Four tasks are four pairs; the runtime will not grow one.

## Troubleshooting

| symptom | cause |
|---|---|
| the agent waits ~10 s then exits "no credential gateway at 127.0.0.1:18990" | the gateway container did not start; check its logs |
| gateway logs `Connection Failed` / `unreachable` and the agent reports a network error | the provider is not reachable from the container network (proxy, DNS, egress policy, or a wrong `LIMES_API_BASE` — it must be reachable from *inside* the deployment, not from your shell) |
| the stack hangs after the session's summary | the done file never appeared: check that both containers mount the same `/session` volume and have `LIMES_DONE_FILE` / `LIMES_GATEWAY_EXIT_FILE` set to the same path |
| `Permission denied` writing the workspace | the image runs as uid 1000; `chown 1000 workspace` or mount a volume that allows it |
| `Permission denied` writing `/state` (Compose) | the fresh named volume is root-owned and the image does not own `/state`; `docker run --rm -v limes_state:/state alpine chown 1000:1000 /state` |
| session records are gone after `docker compose down` | `down -v` deletes the `limes_state` volume along with the handshake volume; plain `down` keeps it |
| `the agent component does not match LIMES_AGENT_SHA256` | the image's component is not the one you pinned: check the image tag, or unset the pin |
| the Pod stays `Running` after the session ends | the gateway is still up — see the done-file row above |
