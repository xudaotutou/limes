# Deploying Limes

**On this page:** [Unified shape](#the-unified-deployment-shape) · [OpenSandbox](#opensandbox-experimental-provider-profile-real-integration-deferred) · [Tools/toolhost](#tools-and-the-toolhost-image) · [Compose](#compose-one-host-one-session) · [Kubernetes](#kubernetes-one-session-one-pod) · [Console](#the-console-optional) · [Troubleshooting](#troubleshooting)

One human task is one **container pair**: the runtime (`limes`, running the model loop) and the credential gateway (`limes-llm-gateway`, injecting the provider credential — a console lease when provider management is enabled, or the legacy configured key in standalone profiles). They share a network namespace and nothing else. Several tasks are several pairs — no scheduler, so a deployment is a loop over pairs, not a queue.

Two base manifests ship with the repository, plus provider profiles, the sandbox toolchain image and an optional NetworkPolicy. `deploy/compose.yaml` is the single-task development/acceptance manifest; console launchers do not apply it — durable launches use Kubernetes or the runtime Engine API directly ([ADR 0012](adr/0012-kiri-socket-first.md#update-2026-12-19-why-the-host-entry-does-not-apply-compose)).

## The unified deployment shape

Since 2026-12-20 the console runs in a container in **every** deployment shape, and sessions are created through a launcher API ([ADR 0030](adr/0030-containerized-console-and-socket-launcher.md)). The shape is the same from one host to a cluster; only the API the console calls differs:

```
[ single host ]                                       [ Kubernetes cluster ]
  host entry: limes-console setup/start                 Deployment: limes-console:dev
  (Linux) or tools/limes-launcher up/down/status        LIMES_LAUNCHER=k8s
  (Windows/Kiri)                                        │
        │ starts console container                      │ creates
        ▼                                               ▼
  limes-console container                              session Pod (agent + gateway)
   on limes-console-net            Engine API ───►      toolhost (managed locally / K8s Pod)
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
| toolhost | console-managed `limes-toolhost` container on `limes-console-net` from `ghcr.io/xudaotutou/limes-toolhost` (dev tag `limes-toolhost:dev`); `http://limes-toolhost:19876/mcp` | separately applied Service/Pod (`deploy/toolhost-k8s.example.yaml`, unchanged this iteration) |
| soft stop | Engine API `kill?signal=SIGUSR1` to the agent container (`limes` is PID 1) | 501; delete the Pod |
| console image | one source image: local slim `limes-console:dev` (no `kubectl`); K8s full `limes-console-k8s:dev` / GHCR `limes-console` (with `kubectl`) | the full image |

`deploy/compose.yaml` and `deploy/container/run.sh` are **not** launcher backends and do not run the console: Compose is the single-task development/acceptance manifest, and `run.sh` is the two-container CLI direct shape. Console paths: [Local-first console](local-first.md); Windows/Kiri: [Console on Windows and Kiri](kiri-local.md).

| file | runs where | verified how |
|---|---|---|
| [`deploy/compose.yaml`](../deploy/compose.yaml) | Docker Compose or `docker-compose` over podman | ran on AlmaLinux 9 + podman 5.8.2: task completed, file landed in the host workspace |
| [`deploy/kubernetes.yaml`](../deploy/kubernetes.yaml) | Kubernetes, or `podman play kube` without a cluster | schema-validated with `kubeconform -strict`; run with `podman play kube`: both containers exited, summary and file read back |
| [`deploy/networkpolicy.yaml`](../deploy/networkpolicy.yaml) | Kubernetes only, opt-in (`podman play kube` ignores NetworkPolicy) | not applied here; enforcement is the CNI's ([Egress on Kubernetes](#egress-on-kubernetes-opt-in)) |
| [`deploy/secret.yaml`](../deploy/secret.yaml) | provider-key template (data key `provider-key`) | never committed filled in |
| [`deploy/console-secret.example.yaml`](../deploy/console-secret.example.yaml) | `limes-console-token` template; create the real Secret with `kubectl create secret` before applying the console | never applied over a real token |
| [`deploy/kustomization.yaml`](../deploy/kustomization.yaml), [`k8s/overlays/`](../k8s/overlays) and [`k8s/components/session-storage-single-node/`](../k8s/components/session-storage-single-node/) | Kustomize install: base references the two manifests (no copy); overlays set images + Magpie endpoint and include the single-node storage component (three hostPath PVs/PVCs + console env/mount patch) | `kubectl kustomize` / `kustomize build` validated (v5); not applied to a cluster here |
| [`deploy/container/Containerfile.sandbox`](../deploy/container/Containerfile.sandbox) | sandbox toolchain image for the OpenSandbox provider (`limes-sandbox:dev`): Alpine + bash/coreutils, no `limes`/key/daemon entrypoint | built by `just image-sandbox`; the provider PoC starts it via the lifecycle server |
| [`deploy/opensandbox/compose.yaml`](../deploy/opensandbox/compose.yaml), [`deploy/opensandbox/kubernetes.yaml`](../deploy/opensandbox/kubernetes.yaml) | OpenSandbox provider (experimental): one host with lifecycle server + named volumes; K3s/agent-sandbox shape with PVCs | YAML/TOML validated here only; `scripts/opensandbox-poc.sh` is the no-key real-runtime PoC (named-volume and host-dir modes) |

`just check` re-checks the manifests against the runtime: key stays in the gateway, handshake is on both sides, capabilities are dropped everywhere, so they cannot silently drift. `scripts/check-deploy-state.sh` guards the state split: it fails if the agent's `LIMES_HOME` moves back under `/work`, or if the `/state` mount disappears from either manifest. The split is also what the `bwrap` local sandbox's "session root unmounted" guarantee assumes: task `workdir`s are constrained inside the task workdir (so a model-chosen task cannot bind the session root or another host directory read-write), and `BwrapPlan::build` refuses a workdir equal to/inside the session or a symlinked workdir/session directory. A CLI run whose `LIMES_HOME` is nested under the workdir (`LIMES_HOME=$work/.limes`) is hidden with a fresh tmpfs over the home (`--tmpfs <home>` after the workdir bind, with only `memory/`, `log/tasks/`, `skills/` and read-only catalogs bound back inside). If `LIMES_HOME` *is* the workdir (the workdir itself cannot be hidden), every existing private host home tree — `sessions/`, `human/`, `audit/`, `files/`, `uploads/`, `workspaces/`, `ephemeral/`, `mcp/`, `tools/` — is hidden with a fresh tmpfs and existing host home files `console.db`, `console.db-wal`, `console.db-shm` and `host-bridge.json` are replaced with a read-only `/dev/null` bind, while the model's own files in the workdir stay visible and writable; hidden dirs appear as empty mountpoints, root files outside the known private list remain workdir content, and an entry named like a private tree/file is treated as host state and hidden too — keep `LIMES_WORKDIR` separate from `LIMES_HOME` for a clean model tree (under the Freehand check the model's own workdir files remain and host state is hidden regardless). The deployment `/state` vs `/work` shape needs no hiding and is unchanged.

Neither manifest was applied to a real Kubernetes cluster here; the Pod manifest was exercised through `podman play kube`, which consumes the same Pod spec.


## The removed split-executor profile

An earlier build shipped `deploy/compose.sandbox.yaml`, a three-service profile (agent + gateway + `sandboxd`) where the agent reached a `sandboxd` daemon over a Unix socket in a shared volume. That backend, its image role, smoke script and test suites were **removed**; `LIMES_SANDBOX=uds` is a startup error. The remote split is the OpenSandbox provider below (mock-tested; real integration deferred); the local lightweight form is `LIMES_LOCAL_SANDBOX=none|auto|bwrap` ([limitations](limitations.md), [ADR 0009](adr/0009-execution-sandbox-split.md)).

`deploy/container/Containerfile.sandbox` remains as the sandbox **toolchain image** (`limes-sandbox:dev`): Alpine + bash/coreutils, uid 1000, `/work`, no `limes`, no provider key and no service entrypoint — the provider injects its own data plane. Build with `just image-sandbox` (or `podman build -f deploy/container/Containerfile.sandbox .`).

## OpenSandbox (experimental provider profile; real integration deferred)

**Not being integrated for now (2026-12-20).** The client, profiles and `scripts/opensandbox-poc.sh` stay for when a real deployment is wanted, but active execution-sandbox work is the local sandbox (`bwrap` + per-command namespaces); in-house Wasm workloads are deferred for a mature open-source runtime (ADR 0028, [wasm-provider.md](wasm-provider.md)). Nothing else in this section changed.

The split-executor shape is the provider: [OpenSandbox](https://open-sandbox.ai/), an Apache-2.0 sandbox platform whose lifecycle server creates one sandbox container per session and whose injected `execd` serves commands, background tasks and file transfer. `limes` calls that API (`LIMES_SANDBOX=opensandbox`, `OPENSANDBOX_ENDPOINT`); isolation, process groups, deadlines and cleanup belong to the provider (ADR 0009's 2026-12-13b revision; status in [architecture](architecture.md)). A remote shell task's `workdir` is a **POSIX absolute sandbox path**: the value is trimmed, blank means absent, and anything not starting with `/` — a relative path or Windows-style `C:\work` — is refused with `a remote shell task's workdir must be an absolute path in the sandbox`; it is passed to the provider as `cwd` (the `command_body` test pins the override) without the local containment/creation check, and the provider `cwd` is not recorded in the journal; a provider that ignores `cwd` keeps the session workdir. A local background shell task that hits its own `timeout_s` stays `Cancelled` on the WIT wire while its log marker (`[killed after Ns timeout]`), task-ledger end event and journal `task.finished` record the timeout (`"timed_out": true`; absent for a cancel/person stop; observed through poll/wait/cancel/all, with `task all` also recording terminal `task.finished` facts; the model still sees only the marker/state), whereas a remote provider's timeout state/log is provider-side (OpenSandbox maps exit 124 to `Done`; the host appends no host marker, `timed_out` or URL log), and a remote `Task.at` is the provider's URL, not a readable local path. Remote providers may keep their own `$LIMES_WORKDIR`/`$LIMES_SESSION_DIR` values (only `$LIMES_TRANSCRIPT` is injected by the provider), so the local `$LIMES_WORKDIR == $PWD` parity is a local-runtime guarantee; real OpenSandbox integration stays deferred. The agent shell contract (closed stdin, timeout partial-output/exit-124 marker, contained local shell/agent task workdirs, readable local task-log paths, strict rejection of unsupported exec/batch/task fields including mixed background/foreground batches, markers appended without blank lines, and factual prompt/wire wording with no workflow advice) is summarized in [architecture — Agent shell contract](architecture.md#agent-shell-contract); its Freehand boundaries and residual edges — including that local containment does not apply to the provider's sandbox path — are described there and in [limitations](limitations.md#runtime-loop-and-sandbox). A provider's HTTP 400 context-too-long reaches the loop as typed `context-overflow`: the loop keeps `memory/transcript.json` unchanged, adds one factual `[harness]` note and retries the next request with a bounded view (system + most recent 8 messages); a second overflow on that bounded view exits 1 with `the model call failed: context-overflow`, keeps every transcript message and makes no third request rather than deleting memory. Wire actions are canonical `exec`, `task` and `done`; `job` and `subagent` remain accepted legacy aliases, and an unknown action is refused with `unknown-action: action must be exec, task or done, got: <x>` (`retry` is the rejection envelope) — [architecture — Freehand check (agent loop)](architecture.md#freehand-check-agent-loop).

| file | shape |
|---|---|
| [`deploy/opensandbox/compose.yaml`](../deploy/opensandbox/compose.yaml) | one host: `opensandbox-server` (Docker runtime, mounts the container socket, SQLite store, API key), the `gateway`/`agent` pair, a one-shot `volume-init`, and named volumes for the workspace, the session record and `memory/` |
| [`deploy/opensandbox/kubernetes.yaml`](../deploy/opensandbox/kubernetes.yaml) | K3s: namespaces, server ConfigMap/Deployment/Service/RBAC, the server-state PVC and the two session-volume PVCs, opt-in NetworkPolicies, the agent-Pod overlay requirements, and a reference `SandboxTemplate` |
| [`scripts/opensandbox-poc.sh`](../scripts/opensandbox-poc.sh) | no-key, real-runtime PoC: start the server, create a sandbox with a named volume (or a host directory), `printf OSB-OK`, write/read through the volume, upload/download a file, delete, prove the volume outlives the sandbox, print versions/digests |

The client (`crates/host/src/sandbox_opensandbox.rs`) implements the `pvc`/`_SUBPATH` contract below and these profiles wire it up; nothing here has been run against a real OpenSandbox release from this environment. The PoC script is the gate.

### The volume contract: `host` vs `pvc`

The session's workspace and the `memory/` directory holding `transcript.json` are two optional volumes in the create request. Each has **exactly one** backend, selected by environment:

| mount | sandbox path (`mountPath`; workdir is also `cwd`) | platform volume (`pvc`) | host path backend |
|---|---|---|---|
| workspace | `OPENSANDBOX_WORKDIR` | `OPENSANDBOX_WORKDIR_PVC` + optional `OPENSANDBOX_WORKDIR_SUBPATH` | `OPENSANDBOX_WORKDIR_HOST` + optional `_SUBPATH` (legacy: `OPENSANDBOX_WORKDIR` alone) |
| `memory/` | `OPENSANDBOX_MEMORY` | `OPENSANDBOX_MEMORY_PVC` + optional `OPENSANDBOX_MEMORY_SUBPATH` | `OPENSANDBOX_MEMORY_HOST` + optional `_SUBPATH` (legacy: `OPENSANDBOX_MEMORY_DIR`, same path in and out) |

Rules the client enforces (a bad configuration fails the first command naming the variable, not at process start, because the sandbox is created lazily):

- exactly one backend per mount: `_PVC` together with a host path (or legacy `OPENSANDBOX_MEMORY_DIR`) is a configuration error, as is `_PVC` without its mount path;
- `OPENSANDBOX_WORKDIR`/`OPENSANDBOX_MEMORY` are always **sandbox** paths: absolute, no `.`/`..`; the host backend's source path comes from `_HOST` (or legacy variables), and the mount path stays the sandbox path;
- `_SUBPATH` is relative, non-empty, without `.`/`..`; volume names sent to the API are the client's fixed `workdir` and `memory`; a claim/volume name must be a DNS label (lowercase letters, digits, `-`; no `.`/`_` — Compose's default `limes-opensandbox_workdir` is invalid as a claim name);
- `createIfNotExists` is **false** by default: the person owns the claim/volume. `OPENSANDBOX_PVC_CREATE_IF_NOT_EXISTS=true` lets the server create a missing one, with optional hints `OPENSANDBOX_PVC_STORAGE`, `OPENSANDBOX_PVC_STORAGE_CLASS`, `OPENSANDBOX_PVC_ACCESS_MODES`, `OPENSANDBOX_PVC_DELETE_ON_TERMINATION` (sent only on that path; setting them without it is an error);
- `OPENSANDBOX_WORKDIR_READ_ONLY`/`OPENSANDBOX_MEMORY_READ_ONLY` mount either read-only (`memory/` must stay writable for `memory.write`, so that one is a special case);
- the sandbox memory **limit** is `OPENSANDBOX_MEMORY_LIMIT` (default `512Mi`), not `OPENSANDBOX_MEMORY` (now the mount path); `OPENSANDBOX_CPU` stays the CPU limit.

What `pvc` buys: a platform-managed volume at the **same absolute path** in agent and sandbox, no host bind mount. On Docker the claim is a named volume; on Kubernetes a PVC in the server's workload namespace. That keeps the workspace and shell editing of `$LIMES_TRANSCRIPT` working across sandbox recreation and removes the node-local `hostPath` problem.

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

Compose interpolates `${OPENSANDBOX_VOLUME_PREFIX:-limes-osb}` into both volume names and the agent's `OPENSANDBOX_*_PVC`, so they agree. Names are pinned (not Compose-default) because the claim-name pattern rejects `_`. Results live in the named volumes; copy out with e.g. `docker run --rm -v limes-osb-s1-workdir:/w -v "$PWD:/out" alpine cp -a /w/. /out/`.

#### Host-path alternative

The legacy backend still works: one host directory bind-mounted at the same absolute path in the agent, allowed by the server's `[storage] allowed_host_paths` (already `/srv/limes` in the profile). Override the agent:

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

Create and own the host root first (`sudo mkdir -p /srv/limes/work /srv/limes/state`, `chown -R 1000:1000 /srv/limes`; on rootless podman the container's uid 1000 is a subuid on the host, so run the agent with `userns_mode: keep-id` or make the mapped uid owner — verify on the target). Compose implementations differ on whether an override's `volumes:` list replaces or appends; the override lists every bind mount the agent needs, and if it appends the unused named-volume mounts are harmless.

`podman` uses the same files through its Docker-compatible API (`DOCKER_SOCKET` and, if the bridge gateway differs, `eip`/`publish_host` in the embedded TOML); Kiri is a Docker Engine API runtime, driven through the `docker` CLI with `DOCKER_CONTEXT`/`docker context use`. The `configs: content:` fallback needs `docker compose` 2.23+; with older or `podman-compose`, extract the TOML to a file and bind-mount it.

### Kubernetes: PVC mode

[`deploy/opensandbox/kubernetes.yaml`](../deploy/opensandbox/kubernetes.yaml) is the control plane plus storage: it defines `opensandbox-state` (the server's SQLite store) and the two shared session claims. It assumes the cluster already has the agent-sandbox CRDs/controller (`agents.x-k8s.io/v1beta1`, v0.5.0+; or the BatchSandbox controller if you switch `workload_provider`), `RuntimeClass` gVisor/Kata on every node, a StorageClass, and a NetworkPolicy-enforcing CNI (K3s' default flannel does not enforce it).

The claims and the namespace rule:

| claim | mounted by the sandbox at | mounted by the agent Pod at |
|---|---|---|
| `limes-osb-workdir` | `/work` (`subPath: <session-id>`) | `/work` (`subPath: <session-id>`) |
| `limes-osb-memory` | `/state/sessions/<session-id>/memory` (`subPath: <session-id>`) | the same path, same `subPath` |

A PVC is namespaced, and the lifecycle server creates sandbox Pods in `[kubernetes].namespace` (`opensandbox`). The agent Pod must run in the **same namespace** to mount the same claims (apply `deploy/kubernetes.yaml` merged with the overlay there, or start sessions with `LIMES_LAUNCHER_NAMESPACE=opensandbox`) and needs the `app.kubernetes.io/name: limes` label the ingress policy selects. Claims are person-owned (`createIfNotExists=false`), hence in the manifest rather than provider-created.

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

`LIMES_WORKDIR=/work` and `LIMES_HOME=/state` stay as they are; only `memory/` is carved out of the agent's state volume onto the shared claim. The sandbox create request then carries (built from the environment above):

```json
"volumes": [
  {"name": "workdir", "pvc": {"claimName": "limes-osb-workdir", "createIfNotExists": false},
   "mountPath": "/work", "subPath": "<session-id>"},
  {"name": "memory", "pvc": {"claimName": "limes-osb-memory", "createIfNotExists": false},
   "mountPath": "/state/sessions/<session-id>/memory", "subPath": "<session-id>"}
]
```

Access mode and subPath: with `ReadWriteOnce` both Pods must land on the node owning the claim (single-node K3s is the easy case); on multi-node use a `ReadWriteMany` StorageClass, or provision a claim per session and pin `podAffinity`. `subPath` directories must exist before mount; the init container creates them (some kubelets do, some fail — the init container makes it deterministic). Never mount `transcript.json` as a single file: `memory.write` is tmp+rename, so mount the directory.

Known limit: the console's `k8s` launcher does not yet pass `OPENSANDBOX_*` or mount `osb-workdir`, so a console-launched session still uses the local executor. The hand-applied Pod overlay above is the supported path; making the console a provider client is later work. NetworkPolicies select sandbox Pods by the `app.kubernetes.io/component: sandbox` label set in the Sandbox CR template — verify the provider carries it to the Pod (`kubectl -n opensandbox get pods --show-labels`); if not, the policies match nothing and are inert rather than breaking the session.

### What remains to verify on a target machine

Docker, Podman, K3s and a real OpenSandbox server have not been run for this profile, so the following are written down rather than measured (the separate local Kiri 0.3.3 console smoke is in [verification](verification.md)):

- run `just opensandbox-poc` ([`scripts/opensandbox-poc.sh`](../scripts/opensandbox-poc.sh)) in both volume modes (`OSB_VOLUME=pvc` and `OSB_VOLUME=host`) on Docker, rootless podman and Kiri; it asserts lifecycle, mounted-volume write/read, execd SSE, the file round-trip, delete, and that the named volume outlives the sandbox, then prints image digests to pin;
- the provider's `pvc` backend on the real release: named volume mounted at `mountPath`, `createIfNotExists=false` fails clearly on a missing claim, `subPath` honored for a named volume (the K8s agent Pod mounts the same `subPath`, so they must agree);
- Compose `volume-init`/uid on rootless podman and the server's `eip`/`publish_host` matching the bridge gateway the agent reaches (`172.17.0.1` Docker, usually `10.88.0.1` rootless podman);
- the Kubernetes path end to end: claims bound in `opensandbox`, agent Pod in the same namespace with the overlay, RWX (or single-node RWO), `subPath` dirs, label propagation from Sandbox CR template to Pods for NetworkPolicies, and `[secure_runtime]` gVisor/Kata on the node (the M3a go/no-go in ADR 0009);
- background tasks, cancellation, `stop_on`, `hang_s` and streaming foreground commands (`execute-stream`) against execd's real SSE/log-cursor behaviour, plus a shell task's POSIX absolute `workdir` (trimmed) arriving as `cwd` (and a relative or Windows-style remote `workdir` being refused before reaching the provider, blank treated as absent), plain/batch deadline partial output matching the host's `[killed after Ns timeout]`/exit-124 shape, and the provider-side remote timeout state/log URL (OpenSandbox exit 124 → `Done`, no host marker).

The `deploy/opensandbox/` files were **not** run on a real runtime here: YAML/TOML are validated, every assumption is written in the files, and the PoC script is the gate before calling this profile supported.

## Before the containers: what is in the workspace

The workspace is bind-mounted, so every file in it is readable by every command the model runs. `deploy/container/run.sh` scans it first with `scripts/workspace-scan.sh`:

```bash
just workspace-scan /srv/project     # exit 1 if it finds something
STRICT=1 WORKDIR=/srv/project ./deploy/container/run.sh "..."   # refuse to start instead
```

It reports `.env*`, private keys, `.npmrc`/`.netrc`/`.pgpass`/`.git-credentials`, cloud credential files, key material, unix sockets, and tokens embedded in `.git/config` remotes. Compose and Kubernetes start containers directly, so scanning is the person's step — run the scanner on `WORKDIR` before `docker compose up` or on the directory you copy in.

Prefer a copy over a mount when the directory matters: `cp -a project /tmp/session && WORKDIR=/tmp/session`.

## Prerequisites

```bash
just image                     # ~2 minutes: musl binaries + Alpine image (installs libssl3; GHCR has the exact size)
export LIMES_API_KEY=sk-...    # the key never enters the agent container
export LIMES_MODEL=gpt-4o-mini
```

The image must exist where the runtime looks: locally for Compose/`podman play kube` (`just image` builds `limes:dev`), or in a registry/`kind load docker-image` for a cluster (change the two `image:` lines). `release.yml` publishes `ghcr.io/<repo>:edge` and `:sha-<short>` on `main`, `:<version>`/`:latest` on `v*` tags, and `ghcr.io/<repo>-console` likewise; `deploy/kubernetes.yaml`/`deploy/console.yaml` default to those GHCR images. `just image`/`just console-image` build local `limes:dev`/`limes-console:dev` (the local slim image, no `kubectl`); `just console-image-k8s` builds the full `limes-console-k8s:dev` for Kubernetes ([Console on Windows and Kiri](kiri-local.md)).

Mirroring: the project is Apache-2.0, so keep the root `LICENSE` and `NOTICE` with a redistribution — `NOTICE` carries attribution and bundled third-party licences (the vendored async runtime, keeping its own Apache-2.0 copy, and wasmtime).

## A session that needs version control

The shipping **agent** image has no `git`/`jj`, so a session needing local history runs a second image (the **console** image carries `git` as a P1b control-plane dependency; clone/push run there, never in the session). `just image-toolbox` builds `limes:toolbox` (~63 MB, manual only, not in `just image`/`just check`/release) **from the shipped image** — identical runtime/entrypoint/uid/env — adding jj 0.48.0 (static musl, sha256-pinned), deliberately **no git**, and `JJ_USER=agent`/`JJ_EMAIL=agent@localhost`. Local jj works (`jj git init --colocate` reads existing git history; native `status`/`diff`/`log`/`describe`/`new`/`absorb`/`bookmark`/`squash`/`undo`), while `clone`/`fetch`/`push` shell out to `git` and fail — no git or credential enters the sandbox; publishing is a platform step ([ADR 0007](adr/0007-tools-and-verification.md), [operations](operations.md#version-control-in-a-session)).

## The code-moonbit builder image

`just image-code-moonbit` builds `limes:code-moonbit`: Debian bookworm (glibc), MoonBit under `/opt/moon`, static `limes`/MCP/audit binaries, the glibc gateway artifact (musl cannot run) and six harness components. It is also the **builder image for the Wasm tool loop** ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)): `/usr/local/bin/limes-forge` (`just forge-static`) and `/usr/local/bin/limes-toolhost` (`just toolhost-musl`) beside `moon`/`moonrun`, so a shell-enabled session with the `forge` grant builds/tests a tool. No provider/MCP key or session data. Use it for `code-moonbit`, tool building or a workspace without MoonBit:

```bash
MOONBIT_VERSION=latest just image-code-moonbit   # pin a version for a reproducible build
LIMES_IMAGE=limes:code-moonbit LIMES_TASK="..." WORKDIR=/srv/project \
  docker compose -f deploy/compose.yaml up
```

The image is ~490 MB and is not built by `just image`, `just check` or a release. On default `limes:dev`, the profile's prompt checks for `moon` and attempts the official installer at runtime; that can fail offline and the install is session-local — and `limes:dev` has neither `limes-forge` nor the MoonBit toolchain.

## Tools and the toolhost image

The tool plane's loop is closed ([mcp.md](mcp.md#the-tool-loop-closed)): a session builds a tool in `limes:code-moonbit`; in Phase 1 (ADR 0033) the model proposes it via `limes_control`/`tool.propose`, the console validates it into `<home>/tools/` and `console.db` schema v7, and the person grants capabilities via `/api/tool-proposals` (empty-permission pure-compute tools auto-activate, session scope default). The console syncs the derived active-dir projection under `<home>/tools/active/<name>/` from DB active tools + candidates (outbox-backed `sync_tool_active`, wave 6; the candidate manifest `name` must match the desired active name; grant/auto/revoke/reconcile/startup active-dir work serializes on the process-local `tool_active_lock`; revoke is DB-first and a persistently failing removal can leave a stale dir a hot-reloading toolhost may still serve until a boundary/reconcile succeeds); `limes-toolhost` serves them at `/mcp/<name>` without reading `console.db`. Locally the console manages the toolhost container from a **dedicated image**; an external toolhost is a `LIMES_TOOLHOST_URL` override. Person-configured MCP servers cover external/manual tools (the old registry file is removed).

`just image-toolhost` builds the local dev tag `limes-toolhost:dev` from `deploy/container/Containerfile.toolhost`: Debian slim with static-musl `limes-toolhost` and `moonrun` under `/opt/moon/bin`, user `1000:1000`, no compiler, registry or provider/MCP key. Release publishes the same image as `ghcr.io/xudaotutou/limes-toolhost` with the runtime/console tag scheme. `LIMES_TOOLHOST_IMAGE` overrides the image the console starts (default `limes-toolhost:dev`; a published tag works). Its `serve` executes artifacts, so:

- a **host process** binds `127.0.0.1:<port>`;
- a **container** on a private Compose/session network binds `0.0.0.0:<port>` inside that network and must be reachable **only from the gateway** — never publish the port publicly. It executes artifacts; keep it on the private network with no key/DB.

### The local socket stack: `limes-console-net`

On one host (Docker, Podman or Kiri), the console and every session container share `limes-console-net`, and the console is reachable as `limes-console`. The console's socket launcher manages one container named `limes-toolhost` on that network:

- image `LIMES_TOOLHOST_IMAGE`; command `serve --tools-dir /tools --listen 0.0.0.0:19876`; `<host_home>/tools/active` mounted read-only at `/tools` and `<host_home>/tools/state` read-write at `/state` with `LIMES_TOOLHOST_STATE=/state/idempotency.json` (runs as the launcher user; rootless Podman keep-id); **no host port**;
- ownership labels `app.kubernetes.io/name=limes`, `limes/console-role=toolhost`, `limes/console-managed-by=limes-console`;
- started lazily by the console (at startup only after the explicit-boundary active-dir sync leaves active tools on the socket backend — the sync itself never starts/stops the container — on first tool activation, or on `POST /api/toolhost/start`); stopped/restarted by `POST /api/toolhost/stop|restart`; `limes-console down` removes it best-effort (only with matching labels); a running owned container is reused only when image, network and durable-state bind/env/user match, otherwise replaced;
- status is reported from real runtime state at `GET /api/toolhost` and in the **Toolhost** view: `running`, `stopped`, `starting`, `failed`, `unsupported`, `external`, with a `detail` sentence. A missing image is a soft `failed` with a `just image-toolhost` hint; the console still runs and DB tools stay unserved.

Per-tool URL: `http://limes-toolhost:19876/mcp/<name>` (catalog server `limes_tool_<name>`). The toolhost scans per request (hot activation/revocation), skips invalid/duplicate entries with a warning, and 404s unknown `/mcp/<name>`. `LIMES_TOOL_AUTO_GLOBAL=1` lets empty-permission tools auto-activate shared (default session); `LIMES_TOOL_PROPOSALS=0` disables `/mcp`/`limes_control` while existing DB tools serve. `start` forwards `LIMES_TOOLHOST_IMAGE`, `LIMES_TOOLHOST_URL` (when set), `LIMES_TOOL_AUTO_GLOBAL` and `LIMES_TOOL_PROPOSALS`; `limes_control` uses `LIMES_LAUNCHER_MCP_INTERNAL_URL` + `LIMES_MCP_INTERNAL_TOKEN`.

`LIMES_TOOLHOST_URL` (trailing `/` trimmed) is only an **external override** for a hand-run toolhost: when set, the console reports mode `external` and does not start/stop a container; a hand-run container can be started with the same image and the active directory mounted read-only:

```sh
docker run -d --name limes-toolhost-external --network limes-console-net \
  -v "$LIMES_HOME/tools/active:/tools:ro" limes-toolhost:dev \
  serve --tools-dir /tools --listen 0.0.0.0:19876
# console env: LIMES_TOOLHOST_URL=http://limes-toolhost-external:19876
```

`LIMES_TOOLHOST_URL` unset with no running managed container leaves active DB tools `served:false`. Local recipe: [local-first](local-first.md#tools-wasm-tool-artifacts).

### Compose example

Compose already puts the gateway on the stack's private network (the agent shares the gateway's namespace), so a toolhost on the same network is reachable by service name. Raw `deploy/compose.yaml` has no console, so it cannot use DB-backed model-proposed tools or person MCP servers: use the console shape (`deploy/console.yaml` or the local `limes-console` stack) for that. For a console-less Compose run, the gateway's env relay and a hand-written catalog remain: add a `toolhost` service with `serve <manifest...> --listen 0.0.0.0:19876`, set `LIMES_MCP_WORD_COUNT_URL=http://toolhost:19876/mcp` on the gateway, and list `word_count` in the catalog under `MCP_CATALOG_DIR` ([`deploy/mcp/README.md`](../deploy/mcp/README.md)). This manual override mounts built artifacts read-only:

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

The toolhost container runs as uid 1000, so mounted artifact files must be readable by that uid. `limes-toolhost register --print <manifest...> --url http://toolhost:19876/mcp` prints a verified server entry to transcribe into `POST /api/mcp-servers` on a console-managed deployment; its `--registry` file is no longer read by the console.

### Kubernetes: separately applied toolhost (unchanged this iteration)

**K8s toolhost lifecycle is out of scope for v0.21.0 (ADR 0035):** the manifests, Service and skill delivery keep their pre-v0.21 shape. [`deploy/toolhost-k8s.example.yaml`](../deploy/toolhost-k8s.example.yaml) remains the applyable example (not in the Kustomize base/overlays): `Deployment/limes-toolhost` + `Service/limes-toolhost` (port 19876), uid 1000, read-only root filesystem, mounting the console's `limes-console-state` PVC **read-only** at `/tools/active`, running:

```sh
limes-toolhost serve --tools-dir /tools/active --listen 0.0.0.0:19876
```

The example still uses the local dev tag `limes-toolhost:dev` (`just image-toolhost`); the dedicated image is also released as `ghcr.io/xudaotutou/limes-toolhost` for deployments that prefer a published tag. Apply it after the console, and set console env `LIMES_TOOLHOST_URL=http://limes-toolhost:19876` (plus optional `LIMES_TOOL_AUTO_GLOBAL=1`/`LIMES_TOOL_PROPOSALS=0`; `deploy/console.yaml` has commented examples). `limes_control` appears with proposals on and `LIMES_LAUNCHER_MCP_INTERNAL_URL=http://limes-console:18991`; the gateway lease needs the `LIMES_MCP_INTERNAL_TOKEN` Secret. Active DB tools are at `http://limes-toolhost:19876/mcp/<name>` (catalog `limes_tool_<name>`). Single-node Phase 1 (both Pods mount the RWO `limes-console-state` PVC on one node); the toolhost has no DB, key, compiler or Secret — keep the Service cluster-internal. Wave 6 adds no K8s manifest/PVC/env change: the console syncs the derived `<home>/tools/active/` projection on `limes-console-state` (outbox-backed `sync_tool_active`; DB-first revoke; startup sync before the existing lazy rule), and the example toolhost mounts it read-only. Details: [k8s/README.md](../k8s/README.md#tool-sedimentation-phase-1-adr-0033).

With the console (`deploy/console.yaml`), MCP servers and credentials live in `console.db` + the console secret store and the console writes catalogs and gives the gateway `LIMES_CONSOLE_INTERNAL_URL`/token. Locally the managed toolhost runs on `limes-console-net` (`http://limes-toolhost:19876`; [local-first](local-first.md#tools-wasm-tool-artifacts)). Plain `deploy/compose.yaml` without a console does **not** read any registry: use `LIMES_MCP_<SERVER>_URL=...` plus the server/tool in the catalog under `MCP_CATALOG_DIR`. An artifact server's `mcp_servers` row carries the [artifact metadata](mcp.md#artifact-metadata-and-get-apitools) (`artifact` object, `tools` list, optional credential). Keep the toolhost off public networks and out of agent mounts: no key, DB or compiler, but it executes artifacts. `deploy/toolhost-k8s.example.yaml` is the optional K8s Deployment/Service mounting `limes-console-state` read-only at `/tools/active`; not in the Kustomize base/overlays.

In Compose, keep the gateway on the shipped image and give only the agent the toolbox image — the minimal override pins one service:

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

The workspace is still `WORKDIR` at `/work` and session state is still `/state`. On a tree without starting a session:

```bash
podman run --rm -it --entrypoint /bin/bash -v "$PWD:/work" -w /work limes:toolbox -lc 'jj status'
```

Do not add a git binary or credential to either **agent/sandbox** image to make `push` work: the sandbox is a trust boundary, the console owns long-lived credentials (including P1b's Git token), and the gateway receives only a per-session lease or legacy key, so publishing is a platform step — P1b's person-initiated push from the console's work copy — not a capability inside the session.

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
| `LIMES_MAX_TURNS`, `LIMES_MAX_COST` | ceilings; `LIMES_MAX_COST` is **USD** (the console/host converts it to micro-dollars) | unset |
| `AGENT_MEMORY`, `AGENT_CPUS` | container ceilings | `1g`, `1` |
| `LIMES_IMAGE` | image tag to run | `limes:dev` |
| `LIMES_AGENT_SHA256` | pin the run's own component: a different file refuses to run | unset (accept) |
| `LIMES_HARNESSES` | extra loops an agent task may name, `name=path` comma-separated; the image ships `plan`, `code`, `verify`, `research`, `code-moonbit` under `/opt/limes/` | unset (only the run's own loop) |

`LIMES_AGENT_SHA256` and `LIMES_HARNESSES` are forwarded by both Compose and `deploy/container/run.sh`; in Compose, harness paths
are container paths such as `/opt/limes/limes-harness-plan.component.wasm`.

`deploy/container/run.sh` has its own names: `IMAGE` (default `limes:dev`), `TASK` (or the first argument), `WORKDIR`, `SESSION`,
`NAME`, `STATE_DIR` (default `.limes-state`), `HUMAN_DIR`, `MEMORY` (`1g`), `CPUS` (`1`), `PIDS` (`256`), `GATEWAY_PORT` (`18990`),
`EPHEMERAL=1` (work in a copy and return a diff), and `STRICT=1` (make the workspace scan refuse to start). It also forwards
`LIMES_MODEL`/`LIMES_API_STYLE`/sampling, `LIMES_LLM_RETRIES`/`LIMES_LLM_MIN_INTERVAL_MS`, `LIMES_CTX_LIMIT`, `LIMES_MAX_COST`,
`LIMES_AGENT_SHA256` and `LIMES_HARNESSES` when set. Compose's `LIMES_TASK`, `LIMES_IMAGE`, `AGENT_MEMORY` and `AGENT_CPUS` are
Compose names, not `run.sh` variables.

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

A bare session needs no console; everything above works without one. The console turns "one container per session" into something a person drives: a MoonBit control plane on MoonBack 0.9.0 (`console/`) with JSON API, static browser UI and a launcher. Since [ADR 0030](adr/0030-containerized-console-and-socket-launcher.md) it always runs in a container: `limes-console setup`/`start` (or `tools/limes-launcher` on Windows/Kiri) starts `limes-console:dev` with `LIMES_LAUNCHER=socket`; on Kubernetes the same image is a Deployment (`LIMES_LAUNCHER=k8s`) ([Local-first console](local-first.md), [Console on Windows and Kiri](kiri-local.md)).

```bash
export LIMES_CONSOLE_TOKEN="$(openssl rand -hex 32)"   # required; it refuses to start without
LIMES_LAUNCHER=none \
  LIMES_HOME=/var/lib/limes \
  LIMES_UI_DIST=build/ui \
  limes-console                                          # listens on 127.0.0.1:18991
```

That env-driven invocation still works for a read-only or hand-run console; it is what `serve` inside the container does. Launcher choices:

- **`LIMES_LAUNCHER=none` is the read-only default**: list, read, message, stop — but `POST /api/sessions` answers 501 with the reason, so a console without a container runtime is still useful (the browser shows that sentence verbatim).
- **`socket`** (former `kiri-socket` alias) is the single-host launcher: Docker-compatible Engine API over a Unix socket (`LIMES_LAUNCHER_SOCKET`, default `/var/run/docker.sock`) with `LIMES_LAUNCHER_PROFILE=kiri|docker|podman`; it creates the sibling agent + gateway containers on `limes-console-net` with the console at `http://limes-console:18991`. A local launch mounts the console's usage-ledger directory read-write at `/audit` in the gateway container only. That is what `limes-console start` and `tools/limes-launcher up` configure.
- **`k8s`** creates one Pod per session with `kubectl`; the console Service is the internal lease URL and the toolhost a separate Service/Pod.
- **`local` / `kiri` / `docker` / `podman`** are the legacy host-CLI launcher, kept for compatibility and tests — not a deployment shape (the console would run on the host with the runtime CLI); `serve` with one still works.

Local/socket launchers need no provider key: the console owns `providers`/`provider_sessions` in `console.db` and the credentials in its secret store, and the gateway leases from the console (internal URL/token; `LIMES_LAUNCHER_PROVIDER_LEASE=1`). `serve` and `start` work without a configured provider; lease requests fail clearly until the person adds one. **K8s supports console leasing too:** `validate_k8s_settings` accepts `LIMES_LAUNCHER_PROVIDER_LEASE=1` (with the internal URL/token pair) without a key file/Secret; setting both `LIMES_LAUNCHER_MCP_INTERNAL_URL` and `LIMES_MCP_INTERNAL_TOKEN` auto-enables leasing even without the explicit flag, and a still-configured `LIMES_LAUNCHER_KEY_SECRET`/`LIMES_PROVIDER_KEY_FILE` is then ignored with a one-line startup warning. The console secret store is the dedicated `limes-console-secrets` RWO PVC mounted at `/config/secrets` (`LIMES_CONSOLE_SECRETS_DIR`), owned/chmodded for uid 1000 by the `limes-console-secrets-perms` init container (needed because PVC roots are root-owned and the console runs non-root); back it up together with `console.db`. K8s toolhost lifecycle and skill delivery remain out of scope.

- **Provider/MCP registries and credentials.** The console owns the provider, MCP server, skill, secret-metadata and toolhost registries in `console.db` schema v7 and the secret store, and leases credentials to each session gateway without putting a key in the agent; it decides nothing from model-written content. Security: [ADR 0006](adr/0006-console-control-plane.md), [0010](adr/0010-moonbit-console.md), [0011](adr/0011-single-operator-console.md), [0035](adr/0035-person-console-registries-and-toolhost.md); options: [console/README.md](../console/README.md); setup/start: [local-first](local-first.md).
- **Single-person.** `LIMES_CONSOLE_TOKEN` is the only credential and authenticates every `/api/*` request; `LIMES_PERSON_LABEL` (default `person`; `LIMES_CONSOLE_TOKEN_USER` removed) labels the person on owner/audit fields. No per-user identities, roles, alternate auth modes or admin-only endpoints; the token holder sees every session under the home and may call retention report/prune. Removed auth-mode variables are ignored; the token is still required.
- **Kubernetes.** `deploy/console.yaml` is the Namespace, Deployment, Service, ServiceAccount, minimal Role (create/get/delete Pods in one namespace) and the PVCs `limes-console-state` + `limes-console-secrets`. No Secret: `limes-console-token` must already exist, and `limes-credentials` is required for the default provider-key mode (optional under console leasing, where it is ignored with a startup warning; below). It needs an image with console + `kubectl`; the workspace image lacks it.
- **Single replica by design.** `console.db` (launches, `request_id` idempotency, console audit, file-facts metadata) is a SQLite WAL DB on its own volume; two replicas would have two answers and cannot share it. Multi-node/HA is Phase 3 ([ADR 0032](adr/0032-sqlite-wal-control-plane-store.md)).
- **Console image.** `Containerfile.console` is runtime-only: static console (`build/console/limes-console`, `just moon-console-musl`) and `build/ui` into `alpine:3.20`, plus `git`, `ca-certificates`, `curl` for P1b repo sources/push; `kubectl` is added only with `WITH_KUBECTL=1` (the Kubernetes build). `Containerfile.console-image` builds the static console on hosts without a local link (Windows/Kiri) via a Debian MoonBit builder stage (`scripts/mooncc`, gcc `-static`); UI is the caller's `build/ui`. Only the console image gets `git` (agent/sandbox unchanged). The default is slim: `just console-image` builds `limes-console:dev` without `kubectl` for local hosts, `just console-image-k8s` builds the full `limes-console-k8s:dev` with it, and `console-images` builds both from one static build. One Containerfile serves local and K8s ([ADR 0030](adr/0030-containerized-console-and-socket-launcher.md)); `release.yml` builds the full image with `WITH_KUBECTL=1`, smoke-tests it and publishes `ghcr.io/xudaotutou/limes-console` (K8s) — local hosts use `just console-image`.

### Console on Kubernetes

Create the namespace and both Secrets **before** applying `deploy/console.yaml`, and pass the same `--context` to every command:

```bash
# The manifest applies the `limes` Namespace; create it first so the Secrets can exist
# before that apply (the manifest's apply then updates the existing Namespace).
kubectl --context <context> create namespace limes

# The console's bearer token (data key: token).
kubectl --context <context> -n limes create secret generic limes-console-token \
  --from-literal=token="$(openssl rand -hex 32)"

# The provider key each session Pod's gateway reads (data key: provider-key).
# Required for the default provider-key mode; optional under console provider leasing
# (LIMES_LAUNCHER_MCP_INTERNAL_URL + LIMES_MCP_INTERNAL_TOKEN, or
# LIMES_LAUNCHER_PROVIDER_LEASE=1; a still-configured Secret is then ignored with a warning).
kubectl --context <context> -n limes create secret generic limes-credentials \
  --from-file=provider-key=/secure/limes-provider-key

kubectl --context <context> apply -f deploy/console.yaml
```

`deploy/console.yaml` defines no Secret: `kubectl apply -f deploy/console.yaml` cannot overwrite a real token. [`deploy/console-secret.example.yaml`](../deploy/console-secret.example.yaml) shows `limes-console-token`'s shape, but it is a template — never apply it over an existing Secret, which would replace the token with the placeholder. Create Secrets before the apply: a missing `limes-console-token` leaves the console Pod in `CreateContainerConfigError`; `limes-credentials` is required in provider-key mode (the console fails startup validation without a key source and session Pods reference the Secret) but optional in console-lease mode, because the console Deployment's `secretKeyRef` is `optional: true` (the env is simply unset, and a present key Secret is ignored with a startup warning).

**P1b Git token (optional).** For private HTTPS remotes, create a third Secret (e.g. `limes-git-token`, key `token`) and set it on the console Deployment: mount it as a file (e.g. `/secure/git.token`) with `LIMES_GIT_TOKEN_FILE=/secure/git.token`, or pass `LIMES_GIT_TOKEN` via `secretKeyRef`; commented examples are in `deploy/console.yaml`, and the base ships neither so public clones run anonymously. Never put the token in the image, a manifest value, `console.db`, a source row or a session Pod env. SSH remotes are unsupported; clone/push need console egress (HTTPS/HTTP; `file://` local tests).

`LIMES_LAUNCHER_API_BASE`/`LIMES_LAUNCHER_API_STYLE` (`openai`, `anthropic` or `auto`, lower-case) become each session gateway's `LIMES_API_BASE`/`LIMES_API_STYLE`; commented out in the manifest, unset by default, passed verbatim — the console invents no URL. For Magpie use its in-cluster Service DNS, e.g. `http://magpie.<namespace>.svc.cluster.local:<port>/v1` (or `http://magpie:<port>/v1` in the same namespace), or an outside URL the Pods reach. `127.0.0.1` inside a session Pod is that Pod; it reaches only its own gateway sidecar (`127.0.0.1:18990`).

### Kustomize install (K3s and Magpie)

`deploy/kustomization.yaml` is the Kustomize base for the two manifests above — it references them, not copies — and `k8s/overlays/` holds `magpie-in-cluster` (Magpie Service in the same cluster) and `magpie-external` (public endpoint, placeholder URL to edit). An overlay sets both images (`ghcr.io/xudaotutou/limes:edge` runtime, `ghcr.io/xudaotutou/limes-console:edge` console), `LIMES_LAUNCHER_API_BASE`/`_STYLE`, and deletes the one-off session Pod so an install does not start/bill a sample task. Neither kustomization includes a Secret or `secretGenerator`.

Both overlays include `k8s/components/session-storage-single-node/`: three static hostPath PVs/PVCs (`limes-session-records` → `/var/lib/limes/session-records`, `limes-usage-ledger` → `/var/lib/limes/usage-ledger`, `limes-human-channels` → `/var/lib/limes/human-channels`; `ReadWriteMany`, `storageClassName: ""`, reclaim `Retain`) and a console Deployment patch adding the claim env vars (`LIMES_LAUNCHER_STATE_PVC`/`_AUDIT_PVC`/`_HUMAN_PVC`), `LIMES_AUDIT_FILE=/state/audit/usage.jsonl`, and the `/state/{sessions,workspaces,ephemeral,audit,human}` mounts. Without it Pods use `emptyDir`, records vanish, messages fail, and file sources are off (`GET /api/host` reports `files: false`; 400 on uploads/sources). P2 host bridge is absent on K8s (`host_bridge: null`, no new manifest/Service/volume/env; UI hides folder controls). `console.db`, snapshots and `tools/` stay on the console's `limes-console-state` PVC; WAL needs local POSIX FS, so single-node in Phase 1. Details: [k8s/README.md](../k8s/README.md#session-storage-single-node-hostpath).

| variable | console mount | session Pod mount | purpose |
|---|---|---|---|
| `LIMES_LAUNCHER_STATE_PVC` | claim `sessions/` at `/state/sessions` (`subPath: sessions`), `workspaces/` at `/state/workspaces` (`subPath: workspaces`), `ephemeral/` at `/state/ephemeral` (`subPath: ephemeral`) | claim at `/state`; `/work` = `workspaces/<session>` (`subPath`, read-only) | session records outlive the Pod and `GET /api/sessions` sees them; the claim makes **file sources and P1b repo/project seeds** work (`files: true`) — console materializes uploads under `workspaces/<session>/sources/` or clones a repo there (incl. `.git`), and reads work copy/diff from `ephemeral/<session>/`; `console.db`/snapshots stay on the console PVC |
| `LIMES_LAUNCHER_AUDIT_PVC` | claim at `/state/audit` | claim at `/audit` | the gateway's `usage.jsonl` ledger for the spend quota |
| `LIMES_LAUNCHER_HUMAN_PVC` | claim root at `/state/human` (no subPath) | same claim read-only at `/human` (`subPath: <session>`) | human messages, P1a files and P1b `project.md`: console writes `<home>/human/<session>/{inbox.jsonl,files/<relpath>,project.md}`; host reads `/human/{inbox.jsonl,files/<relpath>,project.md}`; when not shared the Pod sees neither human files nor `project.md`; `human_files` rows stay in `console.db` |

**Human claim (`limes-human-channels`).** The claim is writable by console uid 1000 and readable by session Pods. Messages and P1a human-file attach work only when `LIMES_LAUNCHER_HUMAN_PVC` is configured and mounted on both sides; unset/not mounted → the message API still refuses (501 when the launch record's `human_claim` is missing/mismatched) and the UI disables messaging; human-file attach follows the same rule. P1b `project.md` is written under `<home>/human/<session>/` but reaches the Pod only when the human claim is shared (otherwise silently not delivered, no separate refusal). Bytes live at `<home>/human/<session>/files/<relpath>`; host reads `/human/files/<relpath>`, `/human/inbox.jsonl` and `/human/project.md`; `human_files` rows are in `console.db` on the console PVC — back up DB and human claim together. Dirs `0755`, files `0644` so the Pod reads `/human/files/…` as its own uid; `/human` is read-only in the Pod; human files are not secret. **File sources** need `LIMES_LAUNCHER_STATE_PVC`, the console's `/state/workspaces` + `/state/ephemeral` mounts and the Pod's `/work` = `workspaces/<session>` (read-only); `console-patch.yaml` turns these on. Git token on K8s: Secret file (`LIMES_GIT_TOKEN_FILE`) or env `LIMES_GIT_TOKEN`; never in a manifest, DB, source URL or Pod env. See [Files and outputs](local-first.md#files-and-outputs), [k8s/README.md](../k8s/README.md#files-and-outputs-file-sources).

**Console DB, migration and backups.** `limes-console-state` (1Gi in `deploy/console.yaml`) holds `console.db` (SQLite WAL, `0600`, plus `-wal`/`-shm`; **schema v7**), upload staging, snapshot blobs, `tools/candidates/` + `tools/active/` (candidates are authoritative artifact bytes; `tools/active/` is a derived outbox-backed projection (`sync_tool_active`); both written only by `console/durable/tools.mbt` at explicit validated boundaries), imported `skills/`, MCP catalogs and other state. `limes-console-secrets` (1Gi RWO, mounted at `/config/secrets` console-only) holds the console secret store values (written/deleted only by `console/durable/secrets.mbt`; sole value owner since ADR 0037 wave 5); the DB holds only `credential_ref` metadata. Schema v3 adds Git columns/`mode='repo'`/`projects`; v4 adds the four tool tables and append-only `control_events` (ADR 0033); v5 adds the seven ADR 0035 registry tables (providers, provider sessions, MCP servers, MCP server allowlists, skills, secret metadata, toolhost), empty (no v4 file-registry import); v6 adds `console_audit.detail` (ADR 0036) and the read API `GET,HEAD /api/audit` (newest first, `limit` ≤ 500, exclusive `before` seq cursor; detail JSON names the provider/MCP/skill/secret/toolhost target and marks MCP discovery with `source:"discover"`); v7 adds the ADR 0037 Phase 4 transactional `outbox` table and `(status, id)` index for two derived projections — MCP catalogs (`refresh_mcp_catalogs`) and tool active dirs (`sync_tool_active`; wave 6 adds action values only, no schema/migration change) (existing rows/triggers untouched; outbox starts empty; rows are never deleted/pruned yet). First start after upgrade imports legacy `launches.jsonl`, `console-audit.jsonl` and `files/<session>/{sources,artifacts}.json` once and renames consumed files `<name>.imported` (inert; rename failure warns). Any older DB migrates to v7 with rows preserved; an older console refuses a newer DB, so back up before upgrading (wave 6 adds no schema bump: an older wave-5 v7 console opens the same DB but treats `sync_tool_active` as an unknown action failed fact and does not maintain active dirs). Back up with `.backup`/`VACUUM INTO` or stop-and-copy DB + `-wal`/`-shm` (never the DB alone while running). Outbox rows, derived MCP catalogs and derived tool active dirs need no separate backup item beyond `console.db` and the state PVC (active dirs regenerate from DB active tools + candidates at the next boundary/startup/reconcile); on startup the explicit boundaries first sync the active dirs (before the existing lazy toolhost rule) and materialize the derived catalogs, may resolve open rows for both actions, and remaining unresolved rows are reported as a warning only — the person triggers `POST /api/outbox/reconcile` (no background loop or automatic reconciler; [operations](operations.md#console-state-store-sqlite-wal)). A persistently failing revoke active-dir removal is a stale-dir residual risk (a hot-reloading toolhost may still serve it until a boundary/reconcile succeeds; catalog no longer advertises it); last-good active bytes can still be served while a candidate read fails; `lstat` non-not-found errors are treated as `Unknown`/absent (EACCES/EIO edge); a failed startup sync does not block the lazy toolhost rule; candidate read is lstat-then-read (TOCTOU); the toolhost scans hidden/symlinked entries (pre-existing); the serialization lock is process-local only (one console process per home — single replica; no cross-process lock). `limes-console-state` dies with the namespace/PVC: hostPath session records, repo seeds, work copies, human-file bytes and `project.md` survive; DB rows (`projects`/Git/tool/audits/`human_files`/registries/outbox), snapshots/files/`tools/`/`skills/` do not — restore `human_files` rows only with the human channel. Full rules: [ADR 0032](adr/0032-sqlite-wal-control-plane-store.md), [ADR 0037](adr/0037-durable-and-sqlite-layers.md), [operations](operations.md#console-state-store-sqlite-wal).

The order is: host directories first, then Namespace and both Secrets, then one command. A `hostPath` volume ignores `fsGroup`; its directories must exist owned by uid/gid 1000 and writable (`install -d ... 0777`), or the console starts and sessions fail to write.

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

**Single-node only:** `hostPath` pins all three directories to one node. On multi-node, replace the three PVs/PVCs with a ReadWriteMany backend under the same names and keep the console patch, `subPath` shapes and the human channel's claim-root/`subPath: <session>` shape. `workspaces/` and `ephemeral/` are subdirectories of `session-records`; `limes-console-state` stays node-local (multi-node/HA DB is Phase 3 Postgres). The human claim carries `inbox.jsonl`, P1a `files/` and P1b `project.md`; `human_files` rows stay in `console.db`; Clone/push need console-Pod egress and a token from a Secret file/env. [k8s/README.md](../k8s/README.md#session-storage-single-node-hostpath) has the replacement recipe and notes a hostPath is neither a security boundary nor a backup.

The in-cluster overlay uses Magpie's Service DNS, `http://magpie.limes.svc.cluster.local:3425/v1` (Service `magpie`, port `3425`, namespace `limes` — edit if yours differ); Pods need no egress for it. The external overlay uses `https://magpie.example.com/v1` as a placeholder — `kubectl --context <context> apply -k k8s/overlays/magpie-external` — and documents egress: DNS + HTTPS (443) to that address, a trusted certificate, and a CIDR outside the private ranges `deploy/networkpolicy.yaml` excludes (or added to `except`).

Override the install in the overlay's `kustomization.yaml`: `images[].newTag`/`newName`, `LIMES_LAUNCHER_API_BASE`/`_STYLE`, or `namespace:` (also rename the `Namespace` object; `LIMES_LAUNCHER_IMAGE` is a string, not an image reference; [k8s/README.md](../k8s/README.md) has the two-step recipe and egress caveats). Deleting the kustomization deletes the state PVCs (incl. `limes-console-state`), the three storage PVCs/PVs and the namespace, but never a `hostPath` directory — session records (upload/repo seeds incl. `.git`, work copies), usage ledger and human channels survive on the node. Back up `limes-console-state` and the human channel together: DB rows (`projects`/Git, launches, audit, file facts, `human_files`, snapshots) do not survive namespace deletion.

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

Podman needs the key as a Kubernetes `Secret` object — hence `deploy/secret.yaml`; `kubectl create secret` is unavailable without a cluster.

## What a deployment does not give you

- **Command egress is open.** The agent container needs a network so the gateway (same namespace) reaches the provider; a model command can reach the same network. See [limitations](limitations.md), [ADR 0004](adr/0004-execution-boundary.md). The runtime has no per-command egress policy; the Pod-level NetworkPolicy is a manifest the person opts into, not a runtime guarantee.
- **The kernel is shared.** A container boundary, not a VM boundary.
- **The workspace is disposable; the session record is not.** In Compose the workspace is a bind mount while `LIMES_HOME` is the `limes_state` named volume; in Kubernetes they are two separate `emptyDir`s. Delete/replace `workspace/` and the record survives, so `limes sessions`, `show`, `ship` and `adopt` keep working. What does not survive is a replaced Pod's `emptyDir`, or a compose `down -v` — move a session with `limes ship`/`limes adopt` rather than a shared filesystem.
- **No queue and no scheduler.** Four tasks are four pairs; the runtime will not grow one.

## Troubleshooting

| symptom | cause |
|---|---|
| the agent waits ~10 s then exits "no credential gateway at 127.0.0.1:18990" | gateway container did not start; check its logs |
| gateway logs `Connection Failed` / `unreachable`; agent reports a network error | provider not reachable from the container network (proxy, DNS, egress policy) or wrong `LIMES_API_BASE` — must be reachable from *inside* the deployment |
| stack hangs after the summary | done file never appeared: both containers must share `/session` and set `LIMES_DONE_FILE`/`LIMES_GATEWAY_EXIT_FILE` to the same path |
| `Permission denied` writing the workspace | image runs as uid 1000; `chown 1000 workspace` or mount a volume that allows it |
| `Permission denied` writing `/state` (Compose) | fresh named volume is root-owned and the image does not own `/state`; `docker run --rm -v limes_state:/state alpine chown 1000:1000 /state` |
| session records gone after `docker compose down` | `down -v` deletes the `limes_state` volume and handshake volume; plain `down` keeps them |
| `the agent component does not match LIMES_AGENT_SHA256` | image component differs from the pin: check the image tag, or unset the pin |
| Pod stays `Running` after the session ends | gateway still up — see the done-file row |
