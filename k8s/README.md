# Installing Limes with Kustomize (K3s / Magpie)

A one-command install of the console control plane, the shared session storage (session
records, usage ledger, human channels and file-source workspaces/working copies) and the
session runtime image, for a single-node K3s cluster whose model endpoint is Magpie. The
overlays set images, endpoint and storage wiring; no Secret or key is written into a file.
Storage is single-node only (multi-node needs RWX — [Session storage](#session-storage-single-node-hostpath)).
Installed, it enables file sources (`GET /api/host` reports `files: true`; default
`deploy/console.yaml` leaves them off — [Files and outputs](#files-and-outputs-file-sources)).
`console.db` (SQLite WAL, schema v7), snapshots, tool artifacts, imported skills and catalogs
live on the console's own `limes-console-state` PVC, not the shared claim ([Control-plane
database](#control-plane-database-consoledb), [Tool sedimentation](#tool-sedimentation-phase-1-adr-0033)).
The console-owned **secret store** lives on its own `limes-console-secrets` RWO PVC, mounted at
`/config/secrets` only in the console container (`LIMES_CONSOLE_SECRETS_DIR=/config/secrets`);
an init container owns/chmods that mount for uid 1000 before the non-root console starts.
**K8s toolhost lifecycle and skill delivery remain out of scope** (ADR 0035/0036): the
manifests keep the separately applied toolhost example and skills ConfigMap shape. General
Kustomize/console background: [docs/deploy.md](../docs/deploy.md#kustomize-install-k3s-and-magpie).

```sh
# after the host directories, Namespace and the Secrets below exist:
kubectl --context <context> apply -k k8s/overlays/magpie-in-cluster
```

`<context>` is the cluster in your kubeconfig. Pass it on every command (or pick it once with
`kubectl config use-context`) so the Secrets and the install land in the same cluster.

## On this page

- **Install:** [Layout](#layout) · [Before the apply](#before-the-apply-host-directories-namespace-and-the-two-secrets-plus-an-optional-git-token) · [In-cluster Magpie vs outside](#in-cluster-magpie-vs-outside) · [Changing the install](#changing-the-install)
- **Storage and files:** [Session storage](#session-storage-single-node-hostpath) · [Files and outputs](#files-and-outputs-file-sources) · [Control-plane database](#control-plane-database-consoledb) · [Local host bridge (P2)](#local-host-bridge-p2)
- **Tools and checks:** [Tool sedimentation](#tool-sedimentation-phase-1-adr-0033) · [What gets installed](#what-gets-installed-and-what-does-not) · [Upgrades and removal](#upgrades-and-removal) · [Checking it here](#checking-it-here)

## Layout

| path | what it is |
|---|---|
| [`deploy/kustomization.yaml`](../deploy/kustomization.yaml) | the base: `deploy/kubernetes.yaml` (minimal session Pod) and `deploy/console.yaml` (control plane), referenced, not copied. `kubectl apply -k deploy` applies both as-is; a manual `kubectl apply -f` keeps working. |
| [`k8s/overlays/magpie-in-cluster/`](overlays/magpie-in-cluster/kustomization.yaml) | the install when Magpie is a Service in this cluster: endpoint = Service DNS. |
| [`k8s/overlays/magpie-external/`](overlays/magpie-external/kustomization.yaml) | the install when Magpie is outside the cluster: endpoint = public HTTPS URL (a placeholder to edit), plus the egress notes. |
| [`k8s/components/session-storage-single-node/`](components/session-storage-single-node/kustomization.yaml) | the storage component both overlays include: the three hostPath PVs/PVCs (session records, usage ledger, human channels) and the console Deployment patch that make records persist, the spend ledger reachable, human messages cross between the console and session Pods, and file sources/workspace views work (the patch mounts the session-records claim at `/state/sessions`, `/state/workspaces` and `/state/ephemeral`). Single-node only. |
| [`archive/k3s/`](../archive/k3s/README.md) | **Archived (parked).** The Kiri/K3s single-node channel (`kiri-deploy-console.ps1`, `kiri-session-storage.ps1`, `console-k3s-*.yaml`, `kiri-console-deploy.md`), kept for reference only; it is not built or tested. The Kustomize component above is the maintained single-node K8s shape. |

```sh
kubectl --context <context> apply -k k8s/overlays/magpie-in-cluster   # Magpie is a Service here
kubectl --context <context> apply -k k8s/overlays/magpie-external     # Magpie is a public URL
```

Overlay/base placement follows Kustomize's root-only load restriction; background:
[docs/deploy.md](../docs/deploy.md#kustomize-install-k3s-and-magpie).

## Before the apply: host directories, Namespace and the two Secrets (plus an optional git token)

The console and session Pods share three host directories through the storage component
(session records — also holding `workspaces/` and `ephemeral/` — usage ledger, human channels).
A hostPath ignores `fsGroup`, so create them writable by uid 1000 on the node (which also lets
uid 1000 write seeds, work copies and sessions). Then create the Namespace and the two required
credentials; an optional third Secret carries a git token ([Git repository sources and push](#git-repository-sources-and-push)).
Any can also be a mounted Secret file, and none is part of a kustomization (no `Secret`
object/`secretGenerator` in `deploy/` or `k8s/`), so re-applying never overwrites a token or
key. Order:

```sh
# 0. the three host directories the hostPath PVs name, on the node (single-node clusters).
sudo install -d -o 1000 -g 1000 -m 0777 \
  /var/lib/limes/session-records /var/lib/limes/usage-ledger \
  /var/lib/limes/human-channels

# 1. the namespace the console and the install use
kubectl --context <context> create namespace limes        # ignore AlreadyExists on a re-run

# 2. the console's bearer token (data key: token) — the browser asks for it once
kubectl --context <context> -n limes create secret generic limes-console-token \
  --from-literal=token="$(openssl rand -hex 32)"

# 3. the provider key every session gateway reads (data key: provider-key).
#    Required for the default provider-key mode; OPTIONAL for a lease-only install. The console
#    Deployment references it with `optional: true`, so omitting the Secret in lease mode leaves
#    the env unset instead of blocking the Pod. Enable console leasing with
#    LIMES_LAUNCHER_MCP_INTERNAL_URL + LIMES_MCP_INTERNAL_TOKEN (which also switches the MCP
#    lease on); a still-configured limes-credentials is then ignored with a startup warning.
#    The console secret store (below) must be writable either way.
kubectl --context <context> -n limes create secret generic limes-credentials \
  --from-file=provider-key=/secure/limes-provider-key

# 4. (optional) a git token for private repository sources and push — any name/key works;
#    it is only referenced, never part of the install (see "Git repository sources and push")
kubectl --context <context> -n limes create secret generic limes-git-token \
  --from-literal=token="$(secret-tool lookup service github-token)"

# 5. the install
kubectl --context <context> apply -k k8s/overlays/magpie-in-cluster
```

A missing host directory does not stop the console (its own `/state` is on
`limes-console-state`), but session Pods then fail to write record and ledger and no human
inbox can be written; `console.db` and snapshots are not there either
([Control-plane database](#control-plane-database-consoledb)). A missing `limes-console-token`
leaves the console Pod in `CreateContainerConfigError`; the key Secret is referenced with
`optional: true` on the console, so lease-only installs can omit `limes-credentials`. In key
mode a missing `limes-credentials` makes the console fail startup validation with a clear
log sentence and leaves session Pods unable to mount their key — create it before applying.
`limes-credentials` is only referenced — the console hands the Secret *name* to each session
Pod's gateway, never the key. Under console provider leasing the gateway receives no key or
API base; the lease supplies the provider's base URL/wire style at call time. Enabling the
internal URL/token pair auto-enables leasing even without `LIMES_LAUNCHER_PROVIDER_LEASE=1`,
so a key Secret left configured is ignored (startup warns once) and provider/MCP credentials
live in the `limes-console-secrets` PVC (`/config/secrets`, mounted console-only; the
`limes-console-secrets-perms` init container chowns/chmods it for uid 1000). Back that PVC
up together with `console.db`. A missing git token Secret affects only authenticated clone/push
(anonymous and `file://` remotes work; credential-needing remotes fail clearly). Base
manifests and Secret order: [docs/deploy.md](../docs/deploy.md#console-on-kubernetes).

### Git repository sources and push

The console image carries `git` (runtime stage of both `Containerfile.console` and
`Containerfile.console-image`, slim or full; the local slim `limes-console:dev` too). The launcher clones a
repository source into the seed (`workspaces/<session>`, including `.git`, on
`session-records`) and pushes a finished session's branch from the console Pod — a **person
action** (`POST /api/sessions/{id}/push`), never the model or the session Pod. Push is
non-force (`HEAD:refs/heads/<branch>`, default `limes/<session>`), with no PR creation in P1b.
The console Pod needs egress to an `https://` remote ([Egress](#egress)); `file://` works only
on the single node where that path exists. General P1b:
[local-first](../docs/local-first.md#repository-sources-git-p1b),
[export/push](../docs/local-first.md#export-a-patch-and-push-a-branch).

The git token is a **console-side runtime secret**, never in the image, a manifest, a URL,
`console.db`, the `sources` table, logs, errors (redacted), an audit row or any agent
container. Supply it in one of these ways (resolution order: env, explicit file, config-dir
sibling):

1. `LIMES_GIT_TOKEN` from a Secret (`secretKeyRef`, e.g. the optional `limes-git-token`
   Secret created above; only a commented example in `deploy/console.yaml`);
2. a mounted Secret file in the console Pod and `LIMES_GIT_TOKEN_FILE=/secure/git.token`
   (mount the Secret read-only at `/secure`; commented example in `deploy/console.yaml`);
3. on the local/Kiri path, `git.token` in the config directory (`<config>/git.token`, mode
   0600; found via `LIMES_CONSOLE_SECRETS_DIR`'s parent or `LIMES_CONSOLE_CONFIG_DIR`); the
   console reads it automatically when no explicit token/file is configured (this iteration's
   K8s manifests still pass `LIMES_GIT_TOKEN[_FILE]` from a Secret).

`LIMES_GIT_USERNAME` overrides the username (default `x-access-token`; set `oauth2` for
GitLab). SSH remotes (`git@host:...`, `ssh://`) are unsupported in P1b — no keys in the image;
only `https://`, `http://` (local dev) and `file://` URLs are accepted. Anonymous
clones/pushes work without a token.

## Session storage (single-node hostPath)

`deploy/console.yaml` leaves `LIMES_LAUNCHER_STATE_PVC`, `LIMES_LAUNCHER_AUDIT_PVC` and
`LIMES_LAUNCHER_HUMAN_PVC` unset: session Pods get `emptyDir` for `/state` and `/audit`,
records and ledger die with the Pod, `GET /api/sessions` loses the session and messages fail.
Both sides need ReadWriteMany storage; k3s `local-path` is ReadWriteOnce, so both overlays
include `k8s/components/session-storage-single-node` (contract:
[docs/deploy.md](../docs/deploy.md#kustomize-install-k3s-and-magpie)).

| object | what it is |
|---|---|
| PV/PVC `limes-session-records` | static `hostPath` `/var/lib/limes/session-records`, `ReadWriteMany`, `storageClassName: ""`, reclaim `Retain`; the claim is bound to the PV by `volumeName` |
| PV/PVC `limes-usage-ledger` | static `hostPath` `/var/lib/limes/usage-ledger`, same shape, for the gateway's `usage.jsonl` |
| PV/PVC `limes-human-channels` | static `hostPath` `/var/lib/limes/human-channels`, same shape, 1Gi, for the human channel: messages (`<session>/inbox.jsonl`) and human files (`<session>/files/...`) |
| console Deployment patch | `LIMES_LAUNCHER_STATE_PVC=limes-session-records`, `LIMES_LAUNCHER_AUDIT_PVC=limes-usage-ledger`, `LIMES_LAUNCHER_HUMAN_PVC=limes-human-channels`, `LIMES_AUDIT_FILE=/state/audit/usage.jsonl`; mounts `session-records` at `/state/sessions` (`subPath: sessions`), `/state/workspaces` (`subPath: workspaces`) and `/state/ephemeral` (`subPath: ephemeral`), `usage-ledger` at `/state/audit`, and `human-channels` at `/state/human` (the claim root, no subPath) |

The claim layout is `sessions/<id>`, `workspaces/<id>`, `ephemeral/<id>`, `usage.jsonl`. A Pod
mounts the whole claim at `/state`, writes `<claim>/sessions/<id>` and `<claim>/ephemeral/<id>`;
the console materializes seeds at `<claim>/workspaces/<id>` and reads
`$LIMES_HOME/{sessions,workspaces,ephemeral}/<id>` (`LIMES_HOME=/state`) — hence the three
`subPath` mounts, which keep `sessions/` and `ephemeral/` from appearing as sessions. The
gateway writes `<claim>/usage.jsonl`, read at `/state/audit/usage.jsonl`.

Host-only file facts are the exception: metadata in `console.db` and snapshots under
`/state/files/<session>/artifacts/<artifact-id>/<relpath>` stay on `limes-console-state`,
**not** the shared claim; the Pod never mounts that volume, so the agent cannot rewrite the
facts. Only the seed and work copy/diff (`workspaces/`, `ephemeral/`) are shared.

The human channel has the opposite shape: the console mounts the claim **root** at
`/state/human` (no subPath) and writes
`$LIMES_HOME/human/<session>/{inbox.jsonl,files/<relpath>}`; each session Pod mounts it
read-only at `/human` with `subPath: <session>`; the host reads `/human/inbox.jsonl`,
`/human/files/<relpath>` and `/human/project.md`. It must be writable by the console (uid
1000) and readable by session Pods. Human files are **agent-readable** (`0755` dirs, `0644` files, like
`inbox.jsonl`): the root bootstrap runs the console as `0:0` while the Pod runs as uid 1000; a
pre-existing human directory mode is unchanged (not `0700`/`0600`). Messages work only when
the claim is configured (`LIMES_LAUNCHER_HUMAN_PVC`) and mounted on both sides; otherwise the
message API still refuses and the UI disables messaging while the rest works. Human files need the
same: `POST /api/sessions/{id}/human-files` answers 501 when the launch record has no matching
`human_claim`, and the UI disables attach. They share the source limits
(`LIMES_MAX_UPLOAD_BYTES`, `LIMES_MAX_SOURCES`, `LIMES_MAX_SESSION_SOURCE_BYTES`; no new
variables), are refused for a non-running session (409), never overwrite (409), and stay on
the human-channels claim: they survive `DELETE` and `down` (retention prunes only
`ephemeral/`). A human file is not auto-announced; the person gives the model the
`/human/files/<name>` path.

The claim names, host paths and shape are the K8s single-node design; the K3s-specific channel
that was validated alongside it is parked under [`archive/k3s/`](../archive/k3s/README.md)
(not built/tested). Removing `components:` returns Pods to `emptyDir`, disables messages/human
files and file sources (`files: false`).

**Single-node only.** `hostPath` pins all three directories to one node; a Pod scheduled
elsewhere sees a different, empty directory and the console loses the record (and the seed and
work copy for file sessions). Replace the three PVs/PVCs with a ReadWriteMany backend (NFS,
CephFS, Longhorn RWX, EFS/azurefile, or a cloud RWX `StorageClass`): copy
`session-storage.yaml`, swap the PV/PVC definitions for the backend under the same names
`limes-session-records`, `limes-usage-ledger` and `limes-human-channels` (or use PVCs with
your RWX `StorageClass`, no static hostPath PV), keep `console-patch.yaml`, and point the
overlay's `components:` at your copy. Launcher variables, mount paths, the three `subPath`s
and the human channel's claim-root/`subPath: <session>` shape stay the same;
file sources need that RWX claim (`/work` = `workspaces/<session>`), and messages/files need
the shared `limes-human-channels` claim on both sides. `console.db` stays on the RWO
`limes-console-state` PVC: SQLite WAL needs a local POSIX filesystem, never the RWX/NFS claim;
multi-node/HA needs the Phase 2 store (Postgres).

**Host directories.** A hostPath is mounted as the node has it — `fsGroup` is ignored — and
both writers run as uid 1000. Create them `1000:1000` mode `0777` first (the `install -d` above). Otherwise the console
starts but sessions fail to write records and ledger, and no human inbox/files can be written:
`DirectoryOrCreate` only makes a root-owned directory when missing, which uid 1000 cannot
write. `human-channels` holds each session's `inbox.jsonl` and `files/` (`0755` dirs, `0644`
files), and the host directory stays writable by uid 1000 (`0777`/`0775`).

**Not a security boundary or a backup.** A privileged or hostPID Pod can read every session
record and human message under `/var/lib/limes/`, and nothing backs those directories up —
acceptable for a local development cluster, not a shared one; a `hostPath` PV is not a backup
either. See
[docs/limitations.md](../docs/limitations.md#console-deployment-and-session-files).

### Files and outputs (file sources)

With the storage component, a session can use file sources and the console shows sources,
workspace, diff and artifacts:

- `LIMES_LAUNCHER_STATE_PVC=limes-session-records` makes each session Pod's `/work` the
  claim's `workspaces/<session>` subPath (read-only) and its `/state` the whole claim
  (`k8s_manifest.mbt`); without it the Pod gets `emptyDir` and a plain `/work`, and file
  sources are refused. The launcher **pre-creates `workspaces/<session>` before `create` for
  every session, plain sessions included** — the Pod mounts that subPath at `/work`, and a
  plain session with no uploads/repo/project creates no seed directory otherwise.
- The console patch mounts the claim at `/state/workspaces` (`subPath: workspaces`) and
  `/state/ephemeral` (`subPath: ephemeral`) beside `/state/sessions`; `limes-session-records`
  is writable by uid 1000, so the console writes `workspaces/` and `ephemeral/` and each Pod
  writes `sessions/<id>`, `/state` and `/work`. Because `/state` is the whole claim mounted
  read-write inside the Pod, the seed (and other sessions on the claim) is writable via
  `/state/workspaces/...` even though `/work` is read-only; the claim is a single-node
  storage boundary, not per-session isolation. The console materializes the seed at
  `<home>/workspaces/<session>/sources/<relpath>`; the host copies it to
  `<home>/ephemeral/<session>/work`, where the agent writes and the host records
  `workspace.diff`. File-fact metadata is in `console.db` and snapshots under
  `files/<session>/artifacts/<artifact-id>/<relpath>`, both on `limes-console-state`; the Pod
  never mounts that volume. New sessions write no `sources.json`/`artifacts.json` (legacy ones
  are imported once — [Control-plane database](#control-plane-database-consoledb)).

**Repository sources, Projects, patch export and push (P1b).** A session can start from one
git repository (`POST /api/sessions` with `sources:[{"kind":"git","url":"https://…","ref":"main"}]`,
`allow_shell: true`): the launcher clones it into the seed (`workspaces/<session>` on
`session-records`, including `.git`), records one `sources` row (`kind:"git"`, `url`, `ref`,
resolved 40-hex `commit`), and sets `file_sessions.mode="repo"`. One source mode per session
(`files`/`repo`/`empty`); mixing uploads and git or `sources` with `project_id` is refused
(400). The seed (incl. `.git`) is bounded by the 128 MiB limit, clone/push time out at 120 s,
`.git` is excluded from `workspace.diff`, and `/work` is read-only. Full rules (refs, row
fields): [local-first](../docs/local-first.md#repository-sources-git-p1b).

**Projects** are `{name, repo_url, ref?, instructions}` rows in `console.db` (`prj_…`, `/api/projects`;
audit `project_create`/`project_update`/`project_delete`). A session with
`{task, project_id, allow_shell: true}` clones the project repo into its own seed (no live
shared checkout) and writes instructions verbatim to
`<home>/human/<session>/project.md` (`0644` in `0755` dirs) when present; with the shared
human claim the Pod reads `/human/project.md`. Without the claim a project session still
starts but the Pod cannot see `project.md` (no separate refusal; instructions silently not
delivered). The launch record carries `project_id`; deleting a project does not touch
sessions, seeds or `project.md`.

**Patch export** is `GET`/`HEAD /api/sessions/{id}/export/patch`: the host-written
`workspace.diff` as `text/plain; charset=utf-8`, attachment `limes-<id>.patch`, `nosniff`;
404 only before the diff is written, 200 with an empty body for a finished no-change session,
unaudited. Semantics: [local-first](../docs/local-first.md#export-a-patch-and-push-a-branch).

**Push** is the person action `POST /api/sessions/{id}/push` with optional `{"branch":"…"}`
(default `limes/<session>`): the launcher commits uncommitted changes in the finished work
copy and pushes `HEAD:refs/heads/<branch>` without force, never changing the seed or
`workspace.diff`; a no-op push creates **no remote branch**. On K8s it runs from the console
Pod, so an `https://` push needs console egress; `file://` only works where the path exists on
that node. Status codes, commit/audit details and refusals:
[local-first](../docs/local-first.md#export-a-patch-and-push-a-branch).

**Model-declared artifacts and human files (P1a).** The agent can declare deliverables in an
optional `outputs/artifacts.json` in its workspace copy; when the session stops, each valid
declared file is snapshotted with `from: "declared"` and the declared title (a path under
`outputs/` replaces that path's `from: "outputs"` entry; `outputs/artifacts.json` itself is
never an artifact; validation is tolerant, 256 KiB cap). Snapshot blobs are under
`files/<session>/artifacts/<artifact-id>/<relpath>` on `limes-console-state`; human pins stay
`from: "pinned"`; `from` is `outputs|pinned|declared`. A person can attach **human files** to
a *running* session (composer's Attach file): the console writes
`<home>/human/<session>/files/<relpath>` on the human-channels claim and the agent reads it
read-only at `/human/files/<relpath>`. They are not sources — nothing is copied into the seed
or `sources`, no restart — and are listed from `human_files` in `console.db`. Files are `0644`
in `0755` `files/` dirs (agent-readable across uids; an existing human directory mode is
preserved); limits are shared with sources, and the human claim is required on K8s (same as
messages). Full rules: [local-first](../docs/local-first.md#files-and-outputs).

With all three, `GET /api/host` returns `{"files": true, "host_bridge": null}` — `host_bridge`
exists only on a **local** host entry with the P2 bridge running, never on Kubernetes
([Local host bridge (P2)](#local-host-bridge-p2)) — and the UI offers attach, the Files view
and human-file attach, but not Open a folder… / Save to folder… on K8s. A file session needs
`allow_shell: true` (tool-first + sources is refused with 400 before any Pod is created).
Sources are fixed at creation and not injected into the prompt; the agent reads
`<workdir>/sources/` and deliverables belong under `<workdir>/outputs/`. Sources and
snapshots are not pruned by retention: the seed is on `session-records` (10Gi in the
component), human files and (when configured) `project.md` are on `human-channels` (without
the claim, `project.md` lands on the console state root unseen by the Pod; a project session
still starts, no separate refusal), while `console.db` (incl. `projects`) and snapshots under
`files/` are on `limes-console-state` (1Gi default in `deploy/console.yaml`). Budget and back
up all of them; Kubernetes does not back up the three host directories or the console state
PVC.

The default `deploy/console.yaml` (no storage component) has no
`LIMES_LAUNCHER_STATE_PVC` and no `/state/workspaces` or `/state/ephemeral` mounts, so
`GET /api/host` reports `files: false`, the UI hides attach/Files, and a request with `sources`
is refused before any session starts; sessions without files work as before. On multi-node,
replace the hostPath PVs with an RWX backend and keep the same claim names and mount/subPath
shape: file sources need every session Pod to see the console's seed and work copy.

### Session Pod resources and ConfigMaps

The console's `k8s` launcher builds every session Pod with resource requests/limits and optional read-only
ConfigMap mounts, configured on the **console Deployment** environment (commented examples in
`deploy/console.yaml`; defaults shown):

| variable | what it sets on session Pods | default |
|---|---|---|
| `LIMES_LAUNCHER_CPU_REQUEST`, `LIMES_LAUNCHER_CPU_LIMIT` | CPU request and limit | `250m`, `2` |
| `LIMES_LAUNCHER_MEMORY_REQUEST`, `LIMES_LAUNCHER_MEMORY_LIMIT` | memory request and limit | `256Mi`, `2Gi` |
| `LIMES_LAUNCHER_SKILLS_CONFIGMAP` | ConfigMap mounted read-only at `/skills` (skill catalog) | unset (emptyDir) |
| `LIMES_LAUNCHER_MCP_CONFIGMAP` | ConfigMap mounted read-only at `/mcp` (MCP catalog/registry files) | unset (emptyDir) |

ConfigMap names must be valid lowercase DNS-1123 subdomains; an invalid name is a configuration error. These are
launcher settings, not session env: the session process only sees the mounted files and its existing
`LIMES_*` env. **K8s skill delivery is not updated this iteration (ADR 0035):** the skills ConfigMap path
above is the pre-v0.21 shape; the local/socket path mounts `<home>/skills` read-only at `/skills` instead,
and K8s skills delivery is the follow-up. The separately applied toolhost
(`deploy/toolhost-k8s.example.yaml`) and the local-only host bridge are separate; see
[Local host bridge (P2)](#local-host-bridge-p2).

### Local host bridge (P2)

The **P2 local host bridge** ([ADR 0034](../docs/adr/0034-local-host-bridge.md), v0.20.0) is
**local-only** and deliberately has no Kubernetes form (limits:
[docs/limitations.md](../docs/limitations.md#local-host-bridge-p2); person flow:
[local-first](../docs/local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder);
lifecycle: [operations](../docs/operations.md#local-host-bridge)):

- **No bridge on K8s.** Only the local host entries (`limes-console start` on Linux,
  `tools/limes-launcher up` on Windows) start it and pass
  `LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` to the console container; `GET /api/host`
  then returns `host_bridge: {"url","token"}`. On Kubernetes there is no bridge process,
  manifest, Service, volume or new env: `GET /api/host` returns `host_bridge: null`, the UI
  hides **Open a folder…** / **Save to folder…**, and local folders cannot be picked. Uploads,
  Git repository sources and Projects are unchanged, as are the claims and mounts above.
- **No bridge env in a manifest.** The token is per-start and loopback-only (a Pod cannot
  reach a host running the bridge; never bake it into a Deployment/Secret);
  `deploy/console.yaml` carries only a comment, and `tests/deploy_tests.sh` fails if a
  Kubernetes/Compose console manifest sets `LIMES_HOST_BRIDGE_URL`/`_TOKEN`. `serve`/K8s stay
  `host_bridge: null` unless a person deliberately sets a valid loopback pair (which still
  would not cross the Pod boundary).
- **No host mounts or live sync are added.** The bridge copies a person-picked folder in as
  uploads and writes chosen files out on explicit save; on K8s the only file paths remain
  uploads, one Git repo/clone or a Project, the shared session-storage claim, the human claim
  and `limes-console-state`.
- **No bridge DB/audit change.** The bridge adds no table, column, migration, audit action or
  Service; `console.db` is schema v7 since ADR 0037 wave 4 [v6 audit detail since ADR 0036; v5 since ADR 0035] and its 25 audit actions are unchanged by
  P2. The container smoke asserts `host_bridge: null` where no bridge exists (K8s/`serve`) and
  the local lifecycle only on `start`/`down`.

### Control-plane database (`console.db`)

The console's launch log, console audit log and file-facts metadata live in a SQLite database
at `<home>/console.db` (SQLite WAL through `moonbit-community/sqlite3@0.2.5`: SQLite 3.49.1,
native+wasm, Apache-2.0, statically linked; transitive `moonbitlang/async`, declared 0.22.7 and
resolved 0.22.11; `console.db-wal`/`-shm` are transient sidecars) on `limes-console-state`, not
on `session-records` and not in a session Pod:

| table | holds |
|---|---|
| `launches` | every launch record (append-only, including stop-marked copies); `record_json` is the exact record JSON |
| `console_audit` | one row per control action (25 actions: the eleven session/file actions `launch`, `stop`, `message`, `attach`, `human_file`, `artifact_pin`, `artifact_download`, `git_push`, `project_create`, `project_update`, `project_delete`, plus ADR 0035's `provider_create`/`update`/`delete`, `mcp_server_create`/`update`/`delete`, `skill_import`/`update`/`delete`, `secret_set`/`delete`, `toolhost_start`/`stop`/`restart`): `ts, user, action, session, ok, detail`, never a secret value; `detail` is the schema-v6 JSON target (provider/MCP/skill/secret/toolhost name/id, `source:"discover"` for MCP discovery, `source:"default"` for a provider default, `{"provider":...}` for a session override, `{"name","enabled"}` for `skill_update`), readable via `GET,HEAD /api/audit` ([ADR 0036](../docs/adr/0036-console-audit-detail.md)) |
| `file_sessions`, `sources`, `artifacts` | file mode (`files`, `repo` or `empty`), source metadata (upload rows plus git rows with `url`/`ref`/`commit`; git rows have `path:""`, `bytes:0`, `sha256:""`) and artifact metadata (`artifacts.from` is `outputs`, `pinned` or `declared`); artifact snapshot bytes remain files under `files/<session>/artifacts/<artifact-id>/<relpath>` |
| `human_files` | human files attached to a running session: `id` (`hf_…`), `session`, `name`, `bytes`, `sha256`, `created_at`; the bytes live under `<home>/human/<session>/files/<relpath>` on the human-channels claim |
| `projects` | persistent Projects: `id` (`prj_…`), `name`, `repo_url`, `ref`, `instructions`, `created_at`, `updated_at`; a session created from a project carries `project_id` in its launch record (no FK), and the instructions are written to `<home>/human/<session>/project.md` on the human-channels claim |
| `tools`, `tool_builds`, `capability_grants`, `control_events` | Phase 1 tool sedimentation (ADR 0033): proposed tools (`tl_…`, status `pending`/`active`/`rejected`/`revoked`, scope `session`/`shared`), their build/validation records, capability grants (`auto` for empty permissions, `person` for a person grant; a v4→v5 migration rewrites legacy `operator` rows) and the append-only control-event log (`tool_propose_denied`, `tool_proposed`, `tool_activated`, `tool_granted`, `tool_rejected`, `tool_revoked`). Candidate artifacts live under `<home>/tools/candidates/<tl_id>/` and materialized active artifacts under `<home>/tools/active/<name>/` on `limes-console-state` |
| `providers`, `provider_sessions`, `mcp_servers`, `mcp_server_sessions`, `skills`, `secrets`, `toolhost` | ADR 0035 person registries (schema v5/v6): provider metadata + per-session overrides, MCP server metadata/optional tools/artifact/allowlists, Git-imported skill metadata, secret **metadata only** (id/kind/label/fingerprint; values are not in the DB), and the toolhost singleton; all rows are in `console.db` on `limes-console-state`; secret values are on `limes-console-secrets` |
| `outbox` | ADR 0037 Phase 4a/4b (schema v7): derived-projection work rows for two actions — `refresh_mcp_catalogs` (`mcp/catalogs`; four MCP/toolhost mutations enqueue one refresh row; `activate_tool`/`revoke_tool` enqueue refresh + `sync_tool_active` in one transaction) and `sync_tool_active` (`tools/active`); `id`, `created_at`, `fact_kind`, `fact_id`, `action`, `target`, `attempts`, `status` (`pending`/`done`/`failed`), bounded `last_error` (no secret value; may name the failed catalog/active/candidate path), fixed `detail_json`; `(status,id)` index; rows are not pruned yet; `GET,HEAD /api/outbox` facts and person-triggered `POST /api/outbox/reconcile` (no auto retry, no audit row, no model route); rows live in `console.db` on `limes-console-state` and need no extra PVC/manifest |

Secret values live in the console secret store (`LIMES_CONSOLE_SECRETS_DIR=/config/secrets`
on its own `limes-console-secrets` PVC; one 0600 file per secret, console container only, never
mounted into session Pods). The console writes and reads registry credentials there; the
schema-v7 DB holds metadata/`credential_ref` only. Imported skill bytes live under
`<home>/skills/` (host-owned); the manifests' skills ConfigMap path is unchanged.

Full schemas, write ownership and walkthrough:
[operations](../docs/operations.md#console-state-store-sqlite-wal),
[local-first](../docs/local-first.md#console-state-store-sqlite-wal). `launches.jsonl`,
`console-audit.jsonl` and `files/<session>/{sources,artifacts}.json` are legacy names: the first
open of a fresh DB imports them once and renames each `<name>.imported` (malformed lines are
skipped); after that they are inert, new sessions write no JSON facts, and `files/<session>/`
still holds snapshot bytes on `limes-console-state`.

**Schema v7 and migration.** A fresh database ends at `PRAGMA user_version = 7`. An older one
migrates in place on first open: v1→v2 adds `human_files` and widens `artifacts.from` to
`declared`; v2→v3 adds nullable `sources.url`/`ref`/`commit`, rebuilds `file_sessions` to allow
`repo`, and creates `projects`; v3→v4 adds `tools`, `tool_builds`, `capability_grants` and
`control_events` (with the append-only trigger); v4→v5 adds the seven ADR 0035 registry tables
empty (rows, candidates/active artifacts and snapshot blobs are preserved; there is no import
from the removed file registries); v5→v6 adds `console_audit.detail` (ADR 0036), preserving
existing rows with `''`; v6→v7 adds the `outbox` table/index (ADR 0037 wave 4), preserving all
rows/triggers. An older console refuses a newer v2/v3/v4/v5/v6/v7 database, so back it up
before downgrading (a v0.21.2 console refuses a v7 DB; a v0.21.2 console running on a v6 DB
migrates it to v7 on first start, which is forward-only). No manual step: the first console
start against the existing `limes-console-state` PVC migrates it. Outbox rows live in
`console.db`, so they are backed up/restored with it; a restored pending/failed row is reported
at startup as a warning and retried only by the person (`POST /api/outbox/reconcile`) or the
next explicit boundary, never silently.

The DB is created 0600 with `journal_mode=WAL` (open fails clearly if WAL is refused),
`synchronous=FULL`, `busy_timeout=5000`. **WAL needs a local POSIX filesystem**: the
single-node local-path/hostPath storage qualifies; NFS, RWX claims and other network
filesystems do not — one more reason this install is **single-node only**; multi-node/HA needs
the Phase 2 store (Postgres). On Windows/Kiri the state root must be on a WSL ext4 or Kiri
volume supporting WAL, never a DrvFs bind mount.

**Backups.** A running WAL database cannot be backed up by copying only `console.db`. Use
`sqlite3 /state/console.db ".backup '/backup/console.db'"` or `VACUUM INTO`, or stop the
console and copy `console.db` **with** `-wal`/`-shm` when present; full rules:
[local-first](../docs/local-first.md#backup-and-restore). Copy `files/<session>/artifacts/...`
too (`artifacts` rows reference those blobs). Human files and (when configured) `project.md`
live on `human-channels` (`/var/lib/limes/human-channels/<session>/files/...` and
`.../<session>/project.md`); without it, `project.md` is on `limes-console-state` under
`/state/human/<session>/` (unseen by the Pod); repository seeds are on `session-records`
(`workspaces/<session>`, including `.git`). Include both host directories, `console.db` (`projects`, tool rows,
`tools/candidates/` (authoritative artifact bytes) + `tools/active/` (derived outbox-backed
projection; regenerates from DB active tools + candidates at startup/reconcile), `skills/`;
`mcp/` catalogs are derived) and the snapshot files; manifests/artifacts carry no secrets. **Back up the `limes-console-secrets`
PVC together with `console.db`** (the DB holds only `credential_ref` ids; a DB restored
without the store leaves providers/MCP servers with missing credential files, reported by
`credential_health` / `available=false` in the APIs and UI and refused at lease/discovery
time). `limes-console-state` and `limes-console-secrets` are PVCs, not backups; Kubernetes
does not back them up.

### Tool sedimentation (Phase 1, ADR 0033)

A model can propose a validated Wasm tool from its session work copy through the
`limes_control` MCP server (`tool.propose`, served by the console at `POST /mcp`; the gateway
adds `x-limes-session-id` only for that control lease). The console validates manifest/digest,
records the proposal in `console.db` schema v7 and keeps the candidate under
`/state/tools/candidates/<tl_id>/`; nothing is captured from ordinary commands. Pure-compute
tools (full permission grammar empty: empty/absent `fs`/`net`/`env.from_host` arrays, empty or
absent `env.set`, `process.spawn` false, no unknown keys; forge emits the full empty object)
auto-activate, `session` scope by default; any other capability or unknown key/subkey stays
`pending` until the person grants it with `POST /api/tool-proposals/{id}/grant` (reject/revoke
are person actions too). The person grants capabilities, not the abstraction. Validation,
API states and Freehand rules:
[docs/mcp.md](../docs/mcp.md#model-proposed-tools-adr-0033-phase-1); general toolhost:
[docs/deploy.md](../docs/deploy.md#kubernetes-separately-applied-toolhost-unchanged-this-iteration).

**Console env (all optional; commented examples in `deploy/console.yaml`):**

| variable | effect |
|---|---|
| `LIMES_TOOLHOST_URL` | Base URL of the separately applied K8s toolhost, e.g. `http://limes-toolhost:19876` (trailing `/` trimmed). Active DB tools appear in catalogs as `limes_tool_<name>` with URL `<base>/mcp/<name>` and are callable through the gateway. Unset: they activate/are recorded, `served:false`, and are not listed or callable — a fact, not an error. |
| `LIMES_TOOL_AUTO_GLOBAL` | `1`/`true`/`yes`/`on` lets empty-permission proposals auto-activate `shared`; default off = `session` scope (the model cannot choose or widen scope). |
| `LIMES_TOOL_PROPOSALS` | Default on. `0`/`false`/`no`/`off` disables `POST /mcp` proposals and removes `limes_control` from catalogs/leases; existing active DB tools still serve. |
| `LIMES_LAUNCHER_MCP_INTERNAL_URL` + `LIMES_MCP_INTERNAL_TOKEN` | The console's own internal URL (`http://limes-console:18991`) and the service token the gateways use for MCP/provider leases. The self URL makes `limes_control` appear when proposals are on; both are required for the gateway lease path that calls it and for provider/MCP leasing. The token must come from a Secret (create `limes-mcp-internal` key `token` out of band, or reuse your existing internal service token), never inline. |

`LIMES_TOOLHOST_URL` alone makes DB tools callable once the toolhost Pod exists; proposals
also need the internal URL (and token).

**Serving on K8s: separately applied; the K8s console does not manage it (out of scope this
iteration, ADR 0035).** The toolhost reads only the materialized directory, never
`console.db`, and holds no key or compiler. An applyable example is
[`deploy/toolhost-k8s.example.yaml`](../deploy/toolhost-k8s.example.yaml) (not part of the
Kustomize base/overlays):

```sh
just image-toolhost                      # builds limes-toolhost:dev; release also publishes ghcr.io/xudaotutou/limes-toolhost
# load it into the node (k3s ctr images import / k3d image import / docker save | ...)
kubectl --context <context> -n limes apply -f deploy/toolhost-k8s.example.yaml
```

It runs one `Deployment/limes-toolhost` + `Service/limes-toolhost` (port 19876) as uid 1000
with a read-only root filesystem and mounts the console's `limes-console-state` PVC
**read-only** at `/tools/active`; the container command is
`limes-toolhost serve --tools-dir /tools/active --listen 0.0.0.0:19876` (YAML form:
`["/usr/local/bin/limes-toolhost", "serve", "--tools-dir", "/tools/active", "--listen", "0.0.0.0:19876"]`).

The console syncs the derived `/state/tools/active/<name>/tool.manifest.json` + `<entry>` from
DB active tools + `tools/candidates/` at activation/revoke/startup/reconcile boundaries (DB-first
revoke; 0755 dirs / 0644 files, readable by uid 1000); the toolhost serves each at `/mcp/<name>`,
scanning per request so activations, replacements and revocations are hot. Invalid/duplicate entries are
skipped with a warning. **Single-node only in Phase 1**: both Pods mount the console's RWO
`limes-console-state` PVC on the same node; multi-node needs Phase 2+ storage and the Phase 3
Postgres store. The Service is cluster-internal (it executes Wasm artifacts; keep it off
public networks). Local Compose/Docker: the same image on `limes-console-net`, with
`<console host home>/tools/active` read-only at `/tools/active`
([local-first](../docs/local-first.md#tools-wasm-tool-artifacts)).

**Reserved names and registries.** The file registry is gone (ADR 0035). Person-created MCP
servers (`mcp_servers` rows, managed in the **MCP** view or `/api/mcp-servers`) may not be
named `limes_control` or start with `limes_tool_*` — those are synthesized by the console from
the DB; an invalid create/update is refused and the prior row is kept. `GET /api/tools` is
the readable artifact view over DB `mcp_servers` rows with `artifact` metadata; DB tools use
`GET,HEAD /api/tool-proposals`. DB tools ignore the `mcp_servers` allowlists: session-scoped
tools are visible only to their proposing session's catalog and lease, shared ones to every
session. On K8s, person MCP servers and secrets are still console-managed rows; only the
managed-local toolhost lifecycle and K8s skill delivery are deferred.

## In-cluster Magpie vs outside

| | in-cluster overlay | external overlay |
|---|---|---|
| `LIMES_LAUNCHER_API_BASE` | `http://magpie.limes.svc.cluster.local:3425/v1` — the Service DNS a session Pod resolves. Service name `magpie`, port `3425`, namespace `limes`; edit it if yours differ. | `https://magpie.example.com/v1` — a placeholder; replace it with the public endpoint. |
| `LIMES_LAUNCHER_API_STYLE` | `openai` | `openai` |
| network | cluster-internal, no egress needed for Magpie | session Pods need DNS and HTTPS (443) to the public endpoint; its certificate must validate in the Pod (the image ships `ca-certificates`) |
| TLS | none (Service traffic) | terminate at Magpie / the endpoint; a self-signed certificate is not trusted by default |

`openai` is explicit in both overlays. Magpie speaks the OpenAI API; `anthropic` is accepted
and `auto` infers the style from an Anthropic-shaped URL. The console copies these launcher
settings into every session gateway container and never calls Magpie itself. Do not use
`127.0.0.1` for Magpie — inside a Pod that is the agent's gateway sidecar at
`http://127.0.0.1:18990/v1` in the session Pod, never the node or your workstation.

### Egress

`deploy/networkpolicy.yaml` is opt-in and separate from the install (apply it with
`kubectl apply -f deploy/networkpolicy.yaml`). For an external Magpie:

- its public address is allowed by the policy's public-address egress, and DNS stays allowed;
- if Magpie is on a **private** network, add its CIDR to the policy's `except` list or the
  session loses its model — a private-range endpoint is blocked by the default policy;
- enforcement is the CNI's. K3s' default flannel does not enforce `NetworkPolicy` at all;
- the policy selects `app: limes`, the standalone Pod in `deploy/kubernetes.yaml`. Session
  Pods the console launches carry `app.kubernetes.io/name: limes` and are **not** selected —
  the install has no per-session egress policy. General egress:
  [docs/deploy.md](../docs/deploy.md#egress-on-kubernetes-opt-in).

## Changing the install

Everything a person edits is in the overlay's `kustomization.yaml` (plus the storage
component for a multi-node RWX swap):

- **Images.** The `images:` block pins `ghcr.io/xudaotutou/limes:edge` (runtime) and
  `ghcr.io/xudaotutou/limes-console:edge` (console/toolhost images publish with the same tag scheme). Pin a release with `newTag: 0.21.0` or
  `digest: sha256:...`, or use a mirror with `newName`. Keep two values in step: the applied
  console image, and `LIMES_LAUNCHER_IMAGE` in the console patch, which the console copies
  into each session Pod (kustomize's `images:` transformer does not rewrite an env value).
  Both overlays set it; change them together.
- **Model endpoint.** `LIMES_LAUNCHER_API_BASE` / `LIMES_LAUNCHER_API_STYLE` in the same
  patch, as above.
- **Session storage.** Both overlays include `../../components/session-storage-single-node`.
  Remove that entry to return Pods to `emptyDir` and disable messages/file sources
  (`files: false`); on multi-node swap the component's PV/PVCs for an RWX backend
  ([Session storage](#session-storage-single-node-hostpath)). `console.db` and snapshots stay
  on `limes-console-state` (never RWX/NFS: WAL needs local POSIX storage); the namespace move
  also moves the three storage PVCs (PVs are cluster-scoped).
- **Namespace.** The base installs into `limes`. Kustomize can move namespaced objects but
  does not rename a cluster-scoped `Namespace` object, so a different name is two steps. Create
  `k8s/overlays/my-namespace/kustomization.yaml`:

  ```yaml
  apiVersion: kustomize.config.k8s.io/v1beta1
  kind: Kustomization
  namespace: limes-prod
  resources:
    - ../magpie-in-cluster      # or ../magpie-external
    - namespace.yaml
  patches:
    - target: { kind: Namespace, name: limes }
      patch: |-
        apiVersion: v1
        kind: Namespace
        metadata:
          name: limes
        $patch: delete
  ```

  with `namespace.yaml` holding `Namespace/limes-prod`, and change the namespace inside
  `LIMES_LAUNCHER_API_BASE` to match. Then
  `kubectl --context <context> apply -k k8s/overlays/my-namespace`. Create the two Secrets in
  the new namespace.

## What gets installed, and what does not

Installed by an overlay: `Namespace/limes`, `ServiceAccount/limes-console`,
`Role`/`RoleBinding` (create/get/delete Pods in this namespace only, no Secrets access),
`PersistentVolumeClaim/limes-console-state` (1Gi `ReadWriteOnce` — `console.db` schema v7 with
`-wal`/`-shm`, including outbox rows, artifact snapshots under `files/<session>/artifacts/`, tool artifacts under
`tools/candidates/` + `tools/active/`, imported `skills/`, MCP catalogs, disposable workspaces),
`PersistentVolumeClaim/limes-console-secrets` (1Gi `ReadWriteOnce` — the console secret store
at `/config/secrets`), the
`PersistentVolume`/`PersistentVolumeClaim` pairs `limes-session-records`,
`limes-usage-ledger` and `limes-human-channels` (static hostPath, `ReadWriteMany`,
`storageClassName: ""`, reclaim `Retain`; PVs cluster-scoped, claims bound by `volumeName`),
and `Deployment/limes-console` (one replica, `ClusterIP` `Service` port 18991). The console
Deployment gets `LIMES_LAUNCHER_STATE_PVC`, `LIMES_LAUNCHER_AUDIT_PVC`,
`LIMES_LAUNCHER_HUMAN_PVC`, `LIMES_AUDIT_FILE`, `LIMES_CONSOLE_SECRETS_DIR=/config/secrets`
and the mounts in
[Session storage](#session-storage-single-node-hostpath). That storage is single-node only;
`session-records` holds `workspaces/` (incl. cloned repo with `.git`) and `ephemeral/`,
`human-channels` `human/<session>/project.md`, while `console.db` and snapshots stay on
`limes-console-state` (local POSIX volume). The image carries `git`; any git token is an
out-of-band Secret referenced from the console env/mount only. Tool-sedimentation
serving is **not** installed: run the toolhost example and set `LIMES_TOOLHOST_URL` /
`LIMES_TOOL_AUTO_GLOBAL` / `LIMES_TOOL_PROPOSALS` plus the internal URL/token pair. The
example still uses `limes-toolhost:dev` (`just image-toolhost`); release also publishes the
same Containerfile as `ghcr.io/xudaotutou/limes-toolhost`. K8s toolhost management and skill
delivery stay out of scope in v0.21.0.

Not installed: the two Secrets (created above), any `Secret` object, and the **one-off
session Pod** `deploy/kubernetes.yaml` describes. The base carries it on purpose
(`kubectl apply -k deploy` runs exactly one task); the overlays delete it with `$patch:
delete` so an install never starts (and bills) a sample session. The console starts one Pod
per `POST /api/sessions`.

`Deployment/limes-console` is the only way in: the Service is `ClusterIP` and the console has
no TLS. Port-forward for a one-off, or terminate TLS in a proxy in front:

```sh
kubectl --context <context> -n limes port-forward svc/limes-console 18991:18991
```

The browser keeps the token in `sessionStorage`. The console is single-replica: `console.db`
is a local SQLite WAL DB on the PVC (one writer; local POSIX only).

Standalone Pod, if you want one (image must be reachable; overlay `images:` do not apply):

```sh
kubectl --context <context> apply -f deploy/kubernetes.yaml    # or: kubectl apply -k deploy
kubectl --context <context> logs -f limes-session -c agent
```

## Upgrades and removal

Re-applying an overlay is the upgrade: the Deployment restarts on a changed console image and
the console patch re-merges; the PVCs (`console.db` + `-wal`/`-shm`, migrated to v7 on first
start; `files/` snapshots; `tools/candidates` + derived `tools/active`; `skills/`; `limes-console-secrets`
secret values; session records, workspaces, repo seeds/working copies, usage ledger, human
channels with `inbox.jsonl`, human files and `project.md`) are kept; PVs, host directories and Secrets (git token, internal MCP
token; no kustomization defines them) are untouched. Launched Pods keep running; the
separately applied toolhost example is outside the overlays and picks up active-artifact
changes on the next request. Back up `console.db`, the `limes-console-secrets` PVC, snapshot blobs, `tools/` and `skills/`
before upgrading; an older console refuses a v2/v3/v4/v5/v6/v7 database. Wave 6 adds no
schema bump (still v7): an older wave-5 v7 console opens the DB but treats `sync_tool_active`
as an unknown-action failed fact and does not maintain `tools/active/`; startup explicit
boundaries sync active dirs before the existing lazy toolhost rule.

```sh
kubectl --context <context> delete -k k8s/overlays/magpie-in-cluster
```

deletes the Namespace (with every session Pod), console Deployment, Service and RBAC, all five
PVCs (`limes-console-state`, `limes-console-secrets`, and the three session-storage claims), and
the three cluster-scoped `PersistentVolume` objects (which can stay pending until
claims are released). PVs use reclaim `Retain` and Kubernetes never deletes a `hostPath`
directory: **the session records (including `workspaces/` and `ephemeral/`), usage ledger and
human channel (inbox, human files, `project.md`) under
`/var/lib/limes/session-records`, `/var/lib/limes/usage-ledger` and
`/var/lib/limes/human-channels` survive on the node**, so a later apply recreates the same
PV/PVC names and picks up existing data. `console.db`, snapshots under
`files/<session>/artifacts/` and disposable workspaces live on `limes-console-state`, whose
claim goes with the namespace: back up with `.backup`/`VACUUM INTO` (or a consistent
DB+WAL/SHM copy) and copy snapshots first if that record or the artifacts matter. To delete
shared records too, remove the host directories by hand (`sudo rm -rf
/var/lib/limes/session-records /var/lib/limes/usage-ledger /var/lib/limes/human-channels`, or
or run the equivalent command on the node).

`hostPath` is not a security boundary or a backup: a privileged or hostPID Pod can read every
session record and human message, and nothing backs those directories up;
`limes-console-state` (with `console.db` and snapshots) is not backed up by Kubernetes either
— use `.backup`/`VACUUM INTO` plus a snapshot copy, and copy the shared directories if records
matter ([Session storage](#session-storage-single-node-hostpath)).

## Checking it here

The overlays are plain kustomize and build without a cluster:

```sh
kubectl kustomize k8s/overlays/magpie-in-cluster >/dev/null
kubectl kustomize k8s/overlays/magpie-external   >/dev/null
# no kubectl? the standalone CLI with the same default load restriction:
kustomize build --load-restrictor=LoadRestrictionsRootOnly k8s/overlays/magpie-in-cluster >/dev/null
```

`just deploy-test` keeps this tree wired to the manifests offline (images, endpoint env, base
references, storage PV/PVC names and console env/mounts, single-node caveats, no Secret
objects), and renders both overlays with `kubectl kustomize` or `kustomize build` when
installed to assert the PV/PVC objects and the merged console Deployment (all original env
vars plus the new ones, mounts and volumes; no Secret, no session Pod); without either tool it
prints a stable skip line for each check. `docs/deploy.md` has the wider Kubernetes story. The
hostPath design follows the now-parked Kiri/K3s single-node channel ([archive/k3s/](../archive/k3s/README.md));
these overlays have not been applied to a real K3s cluster, so verify the DNS name, token
Secret, host directories and Magpie reachability on your cluster.
