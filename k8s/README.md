# Installing Limes with Kustomize (K3s / Magpie)

A one-command install of the console control plane, the shared session storage (session
records, usage ledger, human channels and the file-source workspaces/working copies) and the
runtime image its launcher uses, for a single-node K3s cluster whose model endpoint is
Magpie. It replaces editing `deploy/console.yaml` by hand: the overlays set the images, the
model endpoint and the session-storage wiring, and no Secret or key is ever written into a
file. The storage component is single-node only; a multi-node cluster must replace its three
hostPath volumes with an RWX backend (see
[Session storage](#session-storage-single-node-hostpath)). With the component installed,
file sources are available (`GET /api/host` reports `files: true`); the default
`deploy/console.yaml` leaves them off (see [Files and outputs](#files-and-outputs-file-sources)).
The console's launch/audit/file-facts/tool-sedimentation database (`console.db`, SQLite WAL,
schema v4) and artifact snapshots/tool artifacts/catalogs live on the console's own
`limes-console-state` PVC, not on the shared claim (see
[Control-plane database](#control-plane-database-consoledb) and
[Tool sedimentation](#tool-sedimentation-phase-1-adr-0033)).

```sh
# after the host directories, Namespace and the two Secrets below exist:
kubectl --context <context> apply -k k8s/overlays/magpie-in-cluster
```

`<context>` is the cluster in your kubeconfig. Pass it on every command (or pick it once with
`kubectl config use-context`) so the Secrets and the install land in the same cluster.

## Layout

| path | what it is |
|---|---|
| [`deploy/kustomization.yaml`](../deploy/kustomization.yaml) | the base: `deploy/kubernetes.yaml` (minimal session Pod) and `deploy/console.yaml` (control plane), referenced, not copied. `kubectl apply -k deploy` applies both as-is; a manual `kubectl apply -f` keeps working. |
| [`k8s/overlays/magpie-in-cluster/`](overlays/magpie-in-cluster/kustomization.yaml) | the install when Magpie is a Service in this cluster: endpoint = Service DNS. |
| [`k8s/overlays/magpie-external/`](overlays/magpie-external/kustomization.yaml) | the install when Magpie is outside the cluster: endpoint = public HTTPS URL (a placeholder to edit), plus the egress notes. |
| [`k8s/components/session-storage-single-node/`](components/session-storage-single-node/kustomization.yaml) | the storage component both overlays include: the three hostPath PVs/PVCs (session records, usage ledger, human channels) and the console Deployment patch that make records persist, the spend ledger reachable, human messages cross between the console and session Pods, and file sources/workspace views work (the patch mounts the session-records claim at `/state/sessions`, `/state/workspaces` and `/state/ephemeral`). Single-node only. |
| [`deploy/console-k3s-single-node.yaml`](../deploy/console-k3s-single-node.yaml), [`deploy/console-k3s-console-patch.yaml`](../deploy/console-k3s-console-patch.yaml), [`scripts/kiri-session-storage.ps1`](../scripts/kiri-session-storage.ps1) | the equivalent validated design for the Kiri single-node channel, with the same claim names and shape; apply one path, not both. |

```sh
kubectl --context <context> apply -k k8s/overlays/magpie-in-cluster   # Magpie is a Service here
kubectl --context <context> apply -k k8s/overlays/magpie-external     # Magpie is a public URL
```

The overlays live outside `deploy/` on purpose. Kustomize refuses to load a *file* from
outside the kustomization directory (`LoadRestrictionsRootOnly`), so a base in a
subdirectory could not reference the two canonical manifests without copying them; and
loading `deploy/` as a resource from a kustomization *inside* `deploy/` is rejected as a
cycle. Keeping the base at `deploy/` and the overlays in `k8s/` is what makes plain
`kubectl apply -k` work with one copy of each manifest. The storage component in
`k8s/components/` is loaded the same way: its own files live inside its directory, and
kustomize's component loader accepts it under the default root-only load restriction.

## Before the apply: host directories, Namespace and the two Secrets (plus an optional git token)

The console and the session Pods share three host directories through the storage component
(session records — which also hold file-source `workspaces/` and `ephemeral/` — usage ledger
and human channels). A hostPath volume is not chowned by
`fsGroup` the way a local-path claim is, so the directories must already exist and be
writable by uid 1000 on the (single) node; that one rule also lets uid 1000 write seeds,
working copies and sessions under `session-records`. Then create
the Namespace and the two required credentials. A third, optional Secret carries a git token
for repository sources/push (see [Git repository sources and push](#git-repository-sources-and-push)
below); any of the three can also be supplied to the console as a mounted Secret file. None of
these credentials is part of any kustomization here
(there is no `Secret` object and no `secretGenerator` in `deploy/` or `k8s/`, so re-applying
can never overwrite a real token or key). Do it in this order:

```sh
# 0. the three host directories the hostPath PVs name, on the node (single-node clusters).
#    On a Kiri node use: kiri exec kiri-k8s install -d -o 1000 -g 1000 -m 0777 ...
#    or run: pwsh scripts/kiri-session-storage.ps1
sudo install -d -o 1000 -g 1000 -m 0777 \
  /var/lib/limes/session-records /var/lib/limes/usage-ledger \
  /var/lib/limes/human-channels

# 1. the namespace the console and the install use
kubectl --context <context> create namespace limes        # ignore AlreadyExists on a re-run

# 2. the console's bearer token (data key: token) — the browser asks for it once
kubectl --context <context> -n limes create secret generic limes-console-token \
  --from-literal=token="$(openssl rand -hex 32)"

# 3. the provider key every session gateway reads (data key: provider-key)
kubectl --context <context> -n limes create secret generic limes-credentials \
  --from-file=provider-key=/secure/limes-provider-key

# 4. (optional) a git token for private repository sources and push — any name/key works;
#    it is only referenced, never part of the install (see "Git repository sources and push")
kubectl --context <context> -n limes create secret generic limes-git-token \
  --from-literal=token="$(secret-tool lookup service github-token)"

# 5. the install
kubectl --context <context> apply -k k8s/overlays/magpie-in-cluster
```

A missing host directory does not stop the console from starting (its own `/state` is the
`limes-console-state` claim), but session Pods then fail to write their record and ledger,
and the console cannot write a human inbox — see
[Session storage](#session-storage-single-node-hostpath). `console.db` and the artifact
snapshots are not in those host directories: they live on the console's own
`limes-console-state` PVC, so the host-directory step does not cover them — see
[Control-plane database](#control-plane-database-consoledb) for their backup guidance. A
missing Secret does not fail
this command either: it leaves the console Pod in `CreateContainerConfigError` (or a session
Pod in the same state), which is why the order matters. `limes-credentials` is only
referenced — the console hands the Secret *name* to each session Pod's gateway, it never
reads the key. A missing git token Secret only affects authenticated clone/push; anonymous
and `file://` remotes keep working, and repo sessions fail with a clear error when the remote
needs credentials.

### Git repository sources and push

The console image carries `git` (the runtime stage of both `Containerfile.console` and
`Containerfile.console-image` installs it; the Kiri-slim `WITH_KUBECTL=0` image gets it too).
The console's launcher clones a repository source into the session seed
(`workspaces/<session>`, including `.git`, on the `session-records` claim) and pushes a
finished session's branch to that repository remote from the console Pod — a **person
action** (`POST /api/sessions/{id}/push`), never the model and never the session Pod. Push is
a normal non-force push (`HEAD:refs/heads/<branch>`, default `limes/<session>`); there is no
PR creation and no force push in P1b. The console Pod therefore needs network egress to an
`https://` remote (see [Egress](#egress)); `file://` remotes only work on the single node
where that path exists, so they are a local/offline/test shape.

The git token is a **console-side runtime secret** and is never in the image, a manifest, a
URL, `console.db`, the `sources` table, logs, errors (redacted), an audit row or any agent
container. Supply it in one of these ways (resolution order: env, explicit file, then the
config-dir sibling):

1. `LIMES_GIT_TOKEN` from a Secret (`secretKeyRef`, e.g. the optional `limes-git-token`
   Secret created above; only a commented example in `deploy/console.yaml`);
2. a mounted Secret file in the console Pod and `LIMES_GIT_TOKEN_FILE=/secure/git.token`
   (mount the Secret read-only at `/secure`; see the commented example in
   `deploy/console.yaml`);
3. on the local/Kiri path, `git.token` in the config directory beside `provider.key`
   (`/config/git.token`, mode 0600); the console reads it automatically when
   `LIMES_PROVIDER_KEY_FILE` is set and no explicit token/file is configured.

`LIMES_GIT_USERNAME` overrides the username (default `x-access-token` for GitHub-style
tokens; set `oauth2` for GitLab). SSH remotes (`git@host:...`, `ssh://`) are not supported in
P1b — there are no keys in the image; only `https://`, `http://` (local dev) and `file://`
URLs are accepted. Anonymous clones/pushes work without a token.

## Session storage (single-node hostPath)

`deploy/console.yaml` leaves `LIMES_LAUNCHER_STATE_PVC`, `LIMES_LAUNCHER_AUDIT_PVC` and
`LIMES_LAUNCHER_HUMAN_PVC` unset, so a console-launched session Pod gets `emptyDir` for
`/state` and `/audit`, and no shared human channel exists: the record and the usage ledger
die with the Pod, `GET /api/sessions` cannot show the session afterwards, and messages do
not work. Both sides must mount the same ReadWriteMany storage, while the k3s default
`local-path` provisioner is ReadWriteOnce. Both overlays therefore include
`k8s/components/session-storage-single-node` by default:

| object | what it is |
|---|---|
| PV/PVC `limes-session-records` | static `hostPath` `/var/lib/limes/session-records`, `ReadWriteMany`, `storageClassName: ""`, reclaim `Retain`; the claim is bound to the PV by `volumeName` |
| PV/PVC `limes-usage-ledger` | static `hostPath` `/var/lib/limes/usage-ledger`, same shape, for the gateway's `usage.jsonl` |
| PV/PVC `limes-human-channels` | static `hostPath` `/var/lib/limes/human-channels`, same shape, 1Gi, for the human channel: messages (`<session>/inbox.jsonl`) and human files (`<session>/files/...`) |
| console Deployment patch | `LIMES_LAUNCHER_STATE_PVC=limes-session-records`, `LIMES_LAUNCHER_AUDIT_PVC=limes-usage-ledger`, `LIMES_LAUNCHER_HUMAN_PVC=limes-human-channels`, `LIMES_AUDIT_FILE=/state/audit/usage.jsonl`; mounts `session-records` at `/state/sessions` (`subPath: sessions`), `/state/workspaces` (`subPath: workspaces`) and `/state/ephemeral` (`subPath: ephemeral`), `usage-ledger` at `/state/audit`, and `human-channels` at `/state/human` (the claim root, no subPath) |

Why `subPath: sessions` (and `workspaces`/`ephemeral`): a session Pod mounts the claim as
its whole `/state`, writes its record at `<claim>/sessions/<id>` and its working copy under
`<claim>/ephemeral/<id>`, while the console materializes the seed at
`<claim>/workspaces/<id>`; the console reads `$LIMES_HOME/sessions/<id>`,
`$LIMES_HOME/workspaces/<id>` and `$LIMES_HOME/ephemeral/<id>` with `LIMES_HOME=/state`.
Mounting the claim root at `/state/sessions` would expose `sessions/` and `ephemeral/` as if
they were sessions. The same three subdirectories are mounted separately so the console's
session, seed and working-copy paths are each the same directory the session Pod sees. The
ledger has the same shape: the gateway writes `<claim>/usage.jsonl`, read at
`/state/audit/usage.jsonl`.

The host-only file facts are the exception: their metadata lives in `console.db` and the
artifact snapshots under `/state/files/<session>/artifacts/<artifact-id>/<relpath>`, both on
the console's own `limes-console-state` volume, **not** on the shared session-records claim.
The session Pod never mounts that volume (`files/` or `console.db`), so the agent/model cannot
rewrite the facts; only the seed (`workspaces/<session>`) and the work copy/diff
(`ephemeral/<session>`) need to be shared.

The human channel has the opposite shape: the console mounts the claim **root** at
`/state/human` (no subPath) and writes `$LIMES_HOME/human/<session>/inbox.jsonl`; for human
files attached to a running session it also writes
`$LIMES_HOME/human/<session>/files/<relpath>`. Each session Pod mounts the same claim
read-only at `/human` with `subPath: <session>`, so the host reads `/human/inbox.jsonl` and
the agent reads `/human/files/<relpath>` (read-only; human files are never copied into the
seed, `sources` or the DB's `sources`/`file_sessions` tables). The claim must be writable by the console's
uid 1000 and readable by the session Pods. Human files are created **agent-readable**: the
session's `files/` directory (and a session directory the console creates) are `0755` and each
human file is `0644` — the same readability as `inbox.jsonl` — because under the root
bootstrap the console runs as `0:0` while the session Pod runs as uid 1000; a pre-existing
human directory's mode is left unchanged. They are deliberately not private `0700`/`0600`.
Messages work only when this claim
is configured (`LIMES_LAUNCHER_HUMAN_PVC`) and mounted on both sides: without it the console's
message API still refuses and the UI disables messaging, while the rest of the console keeps
working. Human files have the same requirement: `POST /api/sessions/{id}/human-files` answers
501 when the launch record has no matching `human_claim`, and the UI disables the attach
control. Human files share the source limits (`LIMES_MAX_UPLOAD_BYTES` per file,
`LIMES_MAX_SOURCES` count, `LIMES_MAX_SESSION_SOURCE_BYTES` per session; no new variables),
are refused for a non-running session (409), never overwrite an existing name (409), and stay
on the human-channels claim: they survive `DELETE` and `down` (retention prunes only
`ephemeral/`) and are not on the session-records claim. A human file is not auto-announced in
the inbox; the person tells the model the `/human/files/<name>` path.

The three claim names, host paths and shape are the same as the validated Kiri single-node
design (`deploy/console-k3s-single-node.yaml`, `deploy/console-k3s-console-patch.yaml`, and
`scripts/kiri-session-storage.ps1`; see [the Kiri channel](../docs/kiri-console-deploy.md)).
Both install paths can share the claims; apply one path, not both. To opt out, remove the
`components:` entry from the overlay: session Pods return to `emptyDir`, messages and human
files are unavailable, and file sources are off (`GET /api/host` reports `files: false`).

**Single-node only.** `hostPath` pins all three directories to one node. On a multi-node
cluster a session Pod scheduled on another node sees a different, empty directory and the
console loses the record again (and, for file sessions, the seed and work copy). Do not use
this component there. Replace the three PVs/PVCs
with a ReadWriteMany backend (NFS, CephFS, Longhorn RWX, EFS/azurefile, or a cloud RWX
`StorageClass`): copy `session-storage.yaml` and swap in the backend's PV/PVC definitions
with the same names `limes-session-records`, `limes-usage-ledger` and
`limes-human-channels` (or use PVCs with your RWX `StorageClass` and no static hostPath PV),
keep `console-patch.yaml` unchanged, and point the overlay's `components:` entry at your
copy. The launcher variables, mount paths, `subPath: sessions`, `subPath: workspaces`,
`subPath: ephemeral` and the human channel's claim-root/`subPath: <session>` shape stay the
same. File sources require that RWX claim: the session Pod's `/work` is
`workspaces/<session>` on the same claim the console writes. Human messages and human files
similarly need the shared `limes-human-channels` claim mounted by both the console and every
session Pod; `hostPath` cannot serve a multi-node cluster for that either.

The console's own `console.db` is a separate constraint: SQLite WAL needs a local POSIX
filesystem, so it stays on the RWO `limes-console-state` PVC and must never be moved to the
RWX/NFS claim. This install is single-node only; multi-node/HA needs the Phase 2 store
(Postgres), not this SQLite database on a shared volume.

**Host directories.** A hostPath is mounted exactly as the node has it — `fsGroup` is ignored
— and both writers run as uid 1000. Create the directories `1000:1000` mode `0777` first (the
`install -d` command above; on Kiri, `kiri exec kiri-k8s install -d -o 1000 -g 1000 -m 0777
...` or `pwsh scripts/kiri-session-storage.ps1`, which also asserts the mode). Without that
step the console starts but every session fails to write its record and ledger, and the
console cannot write a human inbox or human files: the PV's `DirectoryOrCreate` only creates
a root-owned directory when the path is missing, which uid 1000 cannot write. The
`human-channels` directory holds each session's `inbox.jsonl` and `files/` subdirectory; the
console creates `files/` as `0755` and files as `0644` inside it (agent-readable across uids),
while the host directory itself stays writable by uid 1000 (`0777`/`0775`).

**Not a security boundary or a backup.** A privileged or hostPID Pod on the node can read
every session record and human message under `/var/lib/limes/`, and nothing backs those
directories up. That is acceptable for a local development cluster, not for a shared one. A
`hostPath` PV is not a backup either: copy or snapshot the three directories if the records
matter.

### Files and outputs (file sources)

The overlays include the storage component, so a session can be created with attached files
(file sources), and the console can show its sources, workspace, diff and artifacts. Three
things line up to make that work:

- `LIMES_LAUNCHER_STATE_PVC=limes-session-records` tells the launcher that each session
  Pod's `/work` is the claim's `workspaces/<session>` subPath (read-only) and its `/state` is
  the whole claim (`k8s_manifest.mbt`). Without the variable the Pod gets `emptyDir` and a
  plain `/work`, and file sources are refused.
- The console patch mounts the same claim at `/state/workspaces` (`subPath: workspaces`) and
  `/state/ephemeral` (`subPath: ephemeral`), alongside `/state/sessions` (`subPath:
  sessions`). The console materializes the seed at
  `<home>/workspaces/<session>/sources/<relpath>` before launch; the host copies that seed
  to `<home>/ephemeral/<session>/work`, where the agent writes and the host records
  `workspace.diff`. The host-only file-facts metadata (file mode, sources, artifacts) is
  written to `console.db` on the console's own `limes-console-state` volume; only the artifact
  snapshot bytes remain files, at `files/<session>/artifacts/<artifact-id>/<relpath>`. The
  session Pod never mounts that volume, so the agent cannot rewrite the facts; new sessions
  write no `sources.json`/`artifacts.json` (legacy ones are imported once — see
  [Control-plane database](#control-plane-database-consoledb)).
- The `limes-session-records` host directory is writable by uid 1000 (the rule above), so the
  console can write `workspaces/` and `ephemeral/` and each session Pod can write its
  `sessions/<id>` record, its `/state` and its `/work`. `workspaces/` and `ephemeral/` are
  subdirectories of the same host directory; no extra host directory is needed for the shared
  seed and work copy. The console's own `/state` volume (`limes-console-state`) holds
  `console.db` and the artifact snapshot bytes under `files/`; it is neither a hostPath nor
  mounted into session Pods.

**Repository sources, Projects, patch export and push (P1b).** A session can be created from
one git repository instead of uploaded sources (`POST /api/sessions` with
`sources:[{"kind":"git","url":"https://…","ref":"main"}]`, `allow_shell: true`): the launcher
clones it into the seed (`workspaces/<session>` on the `session-records` claim, including
`.git`; `ref` optional — a commit-like ref is a full clone + detach, a branch/tag is a shallow
`--depth 1` clone), records one `sources` row (`kind:"git"`, `url`, `ref`, resolved 40-hex
`commit`, `path:""`, `bytes:0`, `sha256:""`), and sets `file_sessions.mode="repo"`. One source
mode per session (`files`, `repo` or `empty`); mixing uploads and git or combining
`sources` with `project_id` is refused (400). The seed size (all files including `.git`) is
bounded by the source limit (128 MiB) and clone/push time out after 120 s. `.git` stays in the
seed but is excluded from `workspace.diff`; the seed is read-only at `/work` in the session
Pod.

**Projects** are persistent `{name, repo_url, ref?, instructions}` records in the
`projects` table of `console.db` (`prj_…`, `GET/POST /api/projects`,
`GET/PUT/DELETE /api/projects/{id}`; audit `project_create`/`project_update`/
`project_delete`). Creating a session with `{task, project_id, allow_shell: true}` clones the
project's repo the same way (own seed per session, no live shared checkout) and, when the
project has instructions, writes them verbatim to
`<home>/human/<session>/project.md` (0644 in 0755 dirs) under the console's `<home>/human/`;
when the human-channels claim is configured and shared, the Pod reads them read-only at
`/human/project.md`. Without the shared human claim a project session is still created and
runs, but the Pod cannot see `project.md` (there is no separate refusal; the instructions are
silently not delivered). The launch record carries `project_id` and sessions show it. Deleting
a project does not touch existing sessions, seeds or `project.md`.

**Patch export** is `GET`/`HEAD /api/sessions/{id}/export/patch`: it returns the host-written
`workspace.diff` as `text/plain; charset=utf-8`, `Content-Disposition: attachment;
filename="limes-<id>.patch"`, `nosniff`; 404 only before the host has written the diff (e.g. a
running session or no record). A finished session with no changes has an empty
`workspace.diff`, so `/diff` and `/export/patch` both return 200 with an empty body (an empty
attachment); unaudited. Artifact bundles stay individual artifact downloads (a zip bundle is
future).

**Push** is the person action `POST /api/sessions/{id}/push` with an optional
`{"branch":"…"}` (default `limes/<session>`; validated branch names only): the launcher, in
the finished session's work copy, stages uncommitted changes (`add -A`), commits them when
needed as `Limes <agent@localhost>` with message `limes: session <id>`, and pushes
`HEAD:refs/heads/<branch>` to the repository source's remote URL without force. A missing
git source, a still-running session, a missing work copy, a no-op push (HEAD equals the seed's
base commit; **no remote branch is created**) and remote/auth failures are 409; invalid
branch/body is 400; success is 200
`{session, branch, commit, pushed:true}` and is audited `git_push` (failed attempts after
auth/scope are audited `ok:false`). Push never changes the seed or `workspace.diff`. On K8s
it runs from the console Pod against the remote URL, so an `https://` push needs console
egress; the `file://` test shape only works where the path exists on that node.

**Model-declared artifacts and human files (P1a).** The agent can declare deliverables by
writing an optional manifest `outputs/artifacts.json` in its workspace copy
(`{"version":1,"artifacts":[{"path":"outputs/report.md","title":"Final report"},{"path":"analysis/data.csv"}]}`).
When the session is no longer running, the snapshot copies each valid declared file with
`from: "declared"` and the declared title: a declared path under `outputs/` replaces the
convention `from: "outputs"` entry for that path (declared title wins), a declared path
elsewhere in the work copy is an additional declared artifact, and `outputs/artifacts.json`
itself is never an artifact. Manifest validation is tolerant (malformed entries/paths are
skipped; the manifest is capped at 256 KiB); snapshot blobs still land under
`files/<session>/artifacts/<artifact-id>/<relpath>` on `limes-console-state`, and human pins
remain `from: "pinned"`. `from` is now `outputs|pinned|declared`.

A person can also attach **human files** to a *running* session (the composer's Attach file):
the console writes them to `<home>/human/<session>/files/<relpath>` on the human-channels
claim and the agent reads them read-only at `/human/files/<relpath>`. They are not sources —
nothing is copied into the seed or `sources`, no restart happens — and they are listed from
the `human_files` table in `console.db`. Human files are written `0644` in `0755`
`files/` directories (agent-readable even when the agent uid differs from the console's under
the root bootstrap; a pre-existing human directory mode is preserved). Limits are shared with
sources, and on K8s the human-channel claim is required (same as messages).

With all three, `GET /api/host` returns `{"files": true, "host_bridge": null}` — the
`host_bridge` object is present only on a **local** host entry with the P2 bridge running,
never on Kubernetes ([Local host bridge (P2)](#local-host-bridge-p2)) — and the UI offers
attaching files, the session Files view, and attaching human files to a running session. It
does **not** offer Open a folder… / Save to folder… on K8s. A file session must be created
with
`allow_shell: true` (sources are read with shell commands; a tool-first session with sources
is refused with 400 before any Pod is created). Sources are fixed at creation and are not
injected into the prompt; the agent reads them under `<workdir>/sources/` and deliverables
belong under `<workdir>/outputs/`. Sources and artifact snapshots are not pruned by
retention: the source seed (upload `sources/` or a cloned repository with `.git`) lives on
the `session-records` claim (10Gi in the component), human files and (when the human claim is
configured) `project.md` live on the `human-channels` claim (without the claim, `project.md`
is written on the console state root and the Pod cannot see it — a project session still
starts; no separate refusal), while `console.db` (including `projects`) and the artifact snapshots
under `files/` live on `limes-console-state` (1Gi by default in `deploy/console.yaml`). Budget
and back up all of them; Kubernetes does not back up the three host directories or the
console state PVC. Repository clones and push run in the console Pod, so the console image
must carry `git` and the Pod needs egress for `https://` remotes.

The default `deploy/console.yaml` (without this component or the Kiri patch) has no
`LIMES_LAUNCHER_STATE_PVC` and no `/state/workspaces` or `/state/ephemeral` mounts, so
`GET /api/host` reports `files: false`, the UI hides the attach/Files controls, and a request
with `sources` is refused before any session starts. Sessions without files work exactly as
before. On a multi-node cluster, replace the hostPath PVs with an RWX backend as described
above and keep the same claim names and mount/subPath shape: file sources need every session
Pod to see the console's seed and work copy, which RWO or node-local storage cannot do.

### Local host bridge (P2)

The **P2 local host bridge** ([ADR 0034](../docs/adr/0034-local-host-bridge.md), v0.20.0) is
**local-only** and deliberately has no Kubernetes form:

- **No bridge on K8s.** The bridge is started only by the local host entries (`limes-console
  start` on Linux, `tools/limes-launcher up` on Windows), which pass
  `LIMES_HOST_BRIDGE_URL`/`LIMES_HOST_BRIDGE_TOKEN` into the console container; authenticated
  `GET /api/host` then returns `host_bridge: {"url","token"}`. On Kubernetes there is no
  bridge process, no manifest, no Service, no volume and no new env: `GET /api/host` returns
  `host_bridge: null`, the UI hides **Open a folder…** / **Save to folder…**, and local
  folders cannot be picked. Uploads, Git repository sources and Projects are unchanged, as
  are the file-source claims and mounts above.
- **No bridge env in a manifest.** The bridge token is per-start and loopback-only (a
  console Pod cannot reach the operator's loopback bridge, and the token must never be baked
  into a Deployment/Secret); `deploy/console.yaml` carries only a comment documenting this,
  and `tests/deploy_tests.sh` fails if a Kubernetes/Compose console manifest sets
  `LIMES_HOST_BRIDGE_URL`/`_TOKEN`. `serve`/K8s stay `host_bridge: null` unless an operator
  deliberately sets a valid loopback pair (which would still not cross the Pod boundary).
- **No host mounts or live sync are added.** The local bridge copies a person-picked folder in
  as ordinary uploads and writes chosen files out on an explicit save; on K8s the only file
  paths remain uploads, one Git repository/clone or a Project, the shared session-storage
  claim, the human claim and the console's own `limes-console-state` PVC
  ([docs/local-first.md](../docs/local-first.md#the-local-host-bridge-p2-open-a-folder--save-to-folder)).
- **No DB/audit change.** `console.db` stays schema v4 and the eleven audit actions are
  unchanged; there is no bridge table, column, migration or Service. The container smoke
  asserts `host_bridge: null` where no bridge exists (K8s/`serve`) and the local lifecycle
  only on `start`/`down`.

### Control-plane database (`console.db`)

The console's launch log, console audit log and file-facts metadata live in a SQLite database
at `<home>/console.db` (SQLite WAL through `moonbit-community/sqlite3@0.2.5`: SQLite 3.49.1,
native+wasm, Apache-2.0, statically linked, with transitive `moonbitlang/async`, declared 0.22.7 and resolved 0.22.11;
`console.db-wal`/`console.db-shm` are transient sidecars
that exist while a connection is open) on the console's own `/state` PVC
(`limes-console-state`), not on the shared
`session-records` claim and not in a session Pod:

| table | holds |
|---|---|
| `launches` | every launch record (append-only, including stop-marked copies); `record_json` is the exact record JSON |
| `console_audit` | one row per control action (`launch`, `stop`, `message`, `attach`, `human_file`, `artifact_pin`, `artifact_download`, `git_push`, `project_create`, `project_update`, `project_delete`): `ts, user, action, session, ok` |
| `file_sessions`, `sources`, `artifacts` | file mode (`files`, `repo` or `empty`), source metadata (upload rows plus git rows with `url`/`ref`/`commit`; git rows have `path:""`, `bytes:0`, `sha256:""`) and artifact metadata (`artifacts.from` is `outputs`, `pinned` or `declared`); artifact snapshot bytes remain files under `files/<session>/artifacts/<artifact-id>/<relpath>` |
| `human_files` | human files attached to a running session: `id` (`hf_…`), `session`, `name`, `bytes`, `sha256`, `created_at`; the bytes live under `<home>/human/<session>/files/<relpath>` on the human-channels claim |
| `projects` | persistent Projects: `id` (`prj_…`), `name`, `repo_url`, `ref`, `instructions`, `created_at`, `updated_at`; a session created from a project carries `project_id` in its launch record (no FK), and the instructions are written to `<home>/human/<session>/project.md` on the human-channels claim |
| `tools`, `tool_builds`, `capability_grants`, `control_events` | Phase 1 tool sedimentation (ADR 0033): proposed tools (`tl_…`, status `pending`/`active`/`rejected`/`revoked`, scope `session`/`shared`), their build/validation records, capability grants (`auto` for empty permissions, `operator` otherwise) and the append-only control-event log (`tool_propose_denied`, `tool_proposed`, `tool_activated`, `tool_granted`, `tool_rejected`, `tool_revoked`). Candidate artifacts live under `<home>/tools/candidates/<tl_id>/` and materialized active artifacts under `<home>/tools/active/<name>/` on `limes-console-state` |

`launches.jsonl`, `console-audit.jsonl` and `files/<session>/{sources,artifacts}.json` are
legacy names only: the first open of a fresh database imports them once and renames each file
to `<name>.imported` (a malformed line is skipped, not fatal). After that they are inert, and
new sessions write no JSON facts. `files/<session>/` is still used for artifact snapshot
bytes and stays on `limes-console-state` alongside the database.

**Schema v4 and migration.** A fresh database ends at `PRAGMA user_version = 4`. Opening an
older database migrates it in place on first open (inside the open transaction): v1→v2 adds
`human_files` and widens `artifacts.from` to `declared`; v2→v3 adds the nullable
`sources.url`/`ref`/`commit` columns, rebuilds `file_sessions` so its mode also allows `repo`,
and creates `projects`; v3→v4 adds `tools`, `tool_builds`, `capability_grants` and
`control_events` (with the append-only trigger); existing rows, candidates/active artifacts
and snapshot blobs are preserved. An older console build refuses a v2/v3/v4 database, so back
it up before downgrading. No manual step is needed on upgrade — the first console start
against the existing `limes-console-state` PVC migrates it.

The database file is created mode 0600 with `journal_mode=WAL` (the open fails clearly if the
filesystem refuses WAL), `synchronous=FULL` and `busy_timeout=5000`. **WAL needs a local POSIX
filesystem**: the single-node local-path/hostPath storage here qualifies; NFS, RWX claims and
other network filesystems do not. That is one more reason this install is **single-node
only**; multi-node/HA needs the Phase 2 store (Postgres), not this SQLite database on a shared
volume. On Windows/Kiri the console state root must be on a WSL ext4 or Kiri volume that
supports WAL — never a Windows DrvFs bind mount.

**Backups.** A running WAL database cannot be backed up by copying only `console.db`. Use
SQLite's own copy (`sqlite3 /state/console.db ".backup '/backup/console.db'"` or
`VACUUM INTO`), or stop the console and copy `console.db` **together with** its `-wal`/`-shm`
files when they are present, consistently. Copy `files/<session>/artifacts/...` alongside the database, because the
`artifacts` rows reference those snapshot blobs. Human files and (when the human claim is
configured) `project.md` live on the human-channels claim
(`/var/lib/limes/human-channels/<session>/files/...` and `.../<session>/project.md`); without
that claim, `project.md` is on `limes-console-state` under `/state/human/<session>/` and the
Pod cannot see it, and repository seeds live on the session-records claim
(`workspaces/<session>`, including `.git`), so include both host directories in the backup
too. `projects` rows and the tool-sedimentation rows are in `console.db` on `limes-console-state`.
Proposed/active tool artifacts under `/state/tools/candidates/` and `/state/tools/active/`
are host-owned files on that same PVC (the `mcp/` catalogs are derived and regenerated), so
include `tools/` in the state backup; manifests/artifacts carry no secrets. `limes-console-state`
is a PVC, not a backup; Kubernetes does not back it up.

### Tool sedimentation (Phase 1, ADR 0033)

A model can propose a validated Wasm tool from its session work copy through the
`limes_control` MCP server (`tool.propose`, served by the console at `POST /mcp`; the gateway
adds `x-limes-session-id` only for that control lease). The console validates the
manifest/digest, records the proposal in `console.db` schema v4 and keeps the candidate under
`/state/tools/candidates/<tl_id>/`; nothing is captured from ordinary commands. Pure-compute
tools (the full manifest permission grammar is empty: empty/absent arrays for
`fs.read`/`write`, `net.dns`/`connect`/`bind`, `env.from_host`/`required_from_host`; an
empty/absent `env.set` object; `process.spawn` false; no unknown keys; forge emits the full
empty object) auto-activate, `session` scope by default;
tools with any non-empty capability or unknown key/subkey stay `pending` until the operator
grants capabilities with
`POST /api/tool-proposals/{id}/grant` (reject/revoke are operator actions too). The operator
grants capabilities, not the abstraction.

**Console env (all optional; commented examples in `deploy/console.yaml`):**

| variable | effect |
|---|---|
| `LIMES_TOOLHOST_URL` | Base URL of the operator-run toolhost, e.g. `http://limes-toolhost:19876` (trailing `/` trimmed). Active DB tools appear in catalogs as `limes_tool_<name>` with URL `<base>/mcp/<name>` and are callable through the gateway. Unset: they activate/are recorded, `served:false`, and are not listed or callable — a fact, not an error. |
| `LIMES_TOOL_AUTO_GLOBAL` | `1`/`true`/`yes`/`on` lets empty-permission proposals auto-activate `shared`; default off = `session` scope (the model cannot choose or widen scope). |
| `LIMES_TOOL_PROPOSALS` | Default on. `0`/`false`/`no`/`off` disables `POST /mcp` proposals and removes `limes_control` from catalogs/leases; existing active DB tools still serve. |
| `LIMES_LAUNCHER_MCP_INTERNAL_URL` + `LIMES_MCP_INTERNAL_TOKEN` | The console's own internal URL (`http://limes-console:18991`) and the service token the gateways use for MCP/provider leases. The self URL makes `limes_control` appear when proposals are on; both are required for the gateway lease path that calls it and for provider/MCP leasing. The token must come from a Secret (create `limes-mcp-internal` key `token` out of band, or reuse your existing internal service token), never inline. |

Attaching only `LIMES_TOOLHOST_URL` is enough to make DB tools callable once the toolhost Pod
exists; proposals additionally need the internal URL (and the token for the gateway lease).

**Serving: the toolhost is operator-provisioned; the console never starts it.** The toolhost
reads only the materialized directory, never `console.db`, and holds no key or compiler. An
applyable example is [`deploy/toolhost-k8s.example.yaml`](../deploy/toolhost-k8s.example.yaml)
(not part of the Kustomize base/overlays):

```sh
just image-toolhost                      # builds limes-toolhost:dev locally (not released by release.yml)
# load it into the node (k3s ctr images import / k3d image import / docker save | ...)
kubectl --context <context> -n limes apply -f deploy/toolhost-k8s.example.yaml
```

It runs one `Deployment/limes-toolhost` + `Service/limes-toolhost` (port 19876) as uid 1000
with a read-only root filesystem and mounts the console's `limes-console-state` PVC
**read-only** at `/tools/active`; the container command is
`limes-toolhost serve --tools-dir /tools/active --listen 0.0.0.0:19876` (YAML form:
`["/usr/local/bin/limes-toolhost", "serve", "--tools-dir", "/tools/active", "--listen", "0.0.0.0:19876"]`).

The console writes `/state/tools/active/<name>/tool.manifest.json` + `<entry>` as 0755 dirs /
0644 files (readable by uid 1000), and the toolhost serves each at `/mcp/<name>`, scanning per
request so activations, replacements and revocations are hot. Invalid/duplicate entries are
skipped with a warning. **Single-node only in Phase 1**: both Pods mount the console's RWO
`limes-console-state` PVC on the same node; multi-node needs Phase 2+ storage and the Phase 3
Postgres store. The Service is cluster-internal (it executes Wasm artifacts; keep it off
public networks). For local Compose/Docker, run the same image on `limes-console-net` with
`<console host home>/tools/active` mounted read-only at `/tools/active`; see
[local-first](../docs/local-first.md#tools-wasm-tool-artifacts).

**Reserved names.** The operator registry (`LIMES_MCP_CONFIG_FILE`) may not name a server
`limes_control` or `limes_tool_*` — those are synthesized by the console from the DB;
a registry edit that uses them is rejected and the console keeps its last good state (a
startup warning, not a crash). Operator-registered artifacts (`limes-toolhost register`) and
external MCP servers keep working as before; `GET /api/tools` remains the operator-registry
view while DB tools are managed through `GET,HEAD /api/tool-proposals` and the operator POSTs. DB tools ignore the
operator registry's `sessions` allowlist: session-scoped tools are visible only to their
proposing session's catalog and lease, shared ones to every session.

## In-cluster Magpie vs outside

| | in-cluster overlay | external overlay |
|---|---|---|
| `LIMES_LAUNCHER_API_BASE` | `http://magpie.limes.svc.cluster.local:3425/v1` — the Service DNS a session Pod resolves. Service name `magpie`, port `3425`, namespace `limes`; edit it if yours differ. | `https://magpie.example.com/v1` — a placeholder; replace it with the public endpoint. |
| `LIMES_LAUNCHER_API_STYLE` | `openai` | `openai` |
| network | cluster-internal, no egress needed for Magpie | session Pods need DNS and HTTPS (443) to the public endpoint; its certificate must validate in the Pod (the image ships `ca-certificates`) |
| TLS | none (Service traffic) | terminate at Magpie / the endpoint; a self-signed certificate is not trusted by default |

`openai` is explicit in both overlays. Magpie speaks the OpenAI API; `anthropic` is accepted
and `auto` infers the style from an Anthropic-shaped URL, but an explicit style cannot be
guessed wrong. These are launcher settings: the console copies them into every session
gateway container, and the console itself never calls Magpie.

Do not use `127.0.0.1` for Magpie. Inside a Pod that address is the Pod itself — the agent's
gateway sidecar, at `http://127.0.0.1:18990/v1` in the session Pod — never the node or your
workstation.

### Egress

`deploy/networkpolicy.yaml` is opt-in and separate from the install (apply it with
`kubectl apply -f deploy/networkpolicy.yaml`). For an external Magpie:

- its public address is allowed by the policy's public-address egress; DNS must stay
  allowed (the policy keeps it);
- if Magpie is on a **private** network, add its CIDR to the policy's `except` list or the
  session loses its model — a private-range endpoint is blocked by the default policy;
- enforcement is the CNI's. K3s' default flannel does not enforce `NetworkPolicy` at all;
- the policy selects `app: limes`, which is the standalone Pod in `deploy/kubernetes.yaml`.
  Session Pods the console launches carry `app.kubernetes.io/name: limes` and are **not**
  selected — the install has no per-session egress policy of its own.

## Changing the install

Everything an operator edits is in the overlay's `kustomization.yaml` (plus the storage
component for a multi-node RWX swap):

- **Images.** The `images:` block pins `ghcr.io/xudaotutou/limes:edge` (runtime) and
  `ghcr.io/xudaotutou/limes-console:edge` (console). Pin a release with `newTag: 0.20.0` or
  `digest: sha256:...`, or use a mirror with `newName`. Keep two values in step: the applied
  console image, and `LIMES_LAUNCHER_IMAGE` in the console patch, which is the string the
  console copies into each session Pod (kustomize's `images:` transformer does not rewrite an
  env value). Both overlays set it; change them together.
- **Model endpoint.** `LIMES_LAUNCHER_API_BASE` / `LIMES_LAUNCHER_API_STYLE` in the same
  patch, as above.
- **Session storage.** Both overlays include
  `../../components/session-storage-single-node`. Remove that `components:` entry to return
  session Pods to `emptyDir` and disable messages and file sources (`GET /api/host` then
  reports `files: false`); on a multi-node cluster replace the
  component's PV/PVC definitions with an RWX backend as described in
  [Session storage](#session-storage-single-node-hostpath) (file sources need that claim).
  `console.db` and the artifact snapshots stay on the console's own `limes-console-state`
  PVC; do not move the database to an RWX/NFS volume (SQLite WAL needs a local POSIX
  filesystem). The namespace move below also
  moves the three storage PVCs, because kustomize's namespace transformer rewrites namespaced
  objects (the PVs are cluster-scoped and keep their names).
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
`Role`/`RoleBinding` (create/get/delete Pods in this namespace only, no access to Secrets),
`PersistentVolumeClaim/limes-console-state` (1Gi `ReadWriteOnce` — `console.db` schema v4
with its transient `-wal`/`-shm` files for launches, console audit, file facts, `human_files`,
`projects` and the tool-sedimentation rows, artifact snapshots under
`files/<session>/artifacts/` (outputs, declared and pinned), proposed/active tool artifacts
under `tools/candidates/` + `tools/active/`, MCP catalogs, and disposable workspace copies),
the three storage objects
`PersistentVolume`/`PersistentVolumeClaim` pairs `limes-session-records`,
`limes-usage-ledger` and `limes-human-channels` (static hostPath, `ReadWriteMany`,
`storageClassName: ""`, reclaim `Retain`; the PVs are cluster-scoped and the claims are bound
by `volumeName`), and `Deployment/limes-console` (one replica, `ClusterIP` `Service` on port
18991). The console Deployment gets `LIMES_LAUNCHER_STATE_PVC`, `LIMES_LAUNCHER_AUDIT_PVC`,
`LIMES_LAUNCHER_HUMAN_PVC` and `LIMES_AUDIT_FILE`, and mounts `session-records` at
`/state/sessions`, `/state/workspaces` and `/state/ephemeral`, `usage-ledger` at
`/state/audit` and `human-channels` at `/state/human`, as described in
[Session storage](#session-storage-single-node-hostpath). That storage is single-node only;
the `session-records` claim also holds the file-source `workspaces/` and `ephemeral/`
directories, so file sources, repository seeds and human files/messages work through the
claims (`workspaces/<session>` also holds the cloned repo with `.git`, and
`human/<session>/project.md` holds project instructions); `console.db` (including `projects`)
and the artifact snapshot bytes under `files/<session>/artifacts/` stay on
`limes-console-state` (not on the claim), and `console.db` needs that local POSIX volume
(single-node; HA is Phase 2). The console image carries `git` for repository clone/push; the
git token, if any, is an out-of-band Secret referenced from the console env/mount only, never
part of the install. Tool-sedimentation serving is **not** installed by the overlays: the
operator runs the toolhost example (above) and sets `LIMES_TOOLHOST_URL` /
`LIMES_TOOL_AUTO_GLOBAL` / `LIMES_TOOL_PROPOSALS` plus the internal URL/token pair as needed;
`limes-toolhost:dev` is built locally (`just image-toolhost`), not released.

Not installed: the two Secrets (created above), any `Secret` object, and the **one-off
session Pod** `deploy/kubernetes.yaml` describes. The base carries it on purpose —
`kubectl apply -k deploy` is a way to run exactly one task — and the overlays delete it with
a `$patch: delete` so an install never starts (and bills) a sample session. The console
starts sessions instead, one Pod per `POST /api/sessions`.

`Deployment/limes-console` is the only way in: the Service is `ClusterIP` and the console has
no TLS. Port-forward for a one-off, or terminate TLS in your proxy in front of it:

```sh
kubectl --context <context> -n limes port-forward svc/limes-console 18991:18991
```

The browser asks for the token once and keeps it in `sessionStorage`. The console is
single-replica by design: `console.db` is a local SQLite WAL database (single writer) on the
PVC, and WAL needs a local POSIX filesystem.

The standalone Pod, when you do want one (the image must be reachable; the overlay's
`images:` values do not apply here):

```sh
kubectl --context <context> apply -f deploy/kubernetes.yaml    # or: kubectl apply -k deploy
kubectl --context <context> logs -f limes-session -c agent
```

## Upgrades and removal

Re-applying an overlay is the upgrade: the Deployment restarts on a changed console image and
the console patch is re-merged, the PVCs (and therefore `console.db` with its `-wal`/`-shm`
files — migrated to schema v4 (v1→v2→v3→v4) on the first start — and the artifact snapshots
under `files/` plus the `tools/candidates` and `tools/active` artifacts in
`limes-console-state`, plus the shared session records, file-source
workspaces and cloned repository seeds/working copies, usage ledger, and human channels
(messages, human files, `project.md`)) are kept, the PVs and their host directories are
untouched, and the Secrets (including any git token or internal MCP token Secret) are
untouched because no kustomization defines them. Session Pods already launched keep running.
The operator-applied toolhost example (if used) is outside the overlays and is not touched
by a re-apply; it picks up new/changed/removed active artifacts on the next request. Back up
`console.db`, the snapshot blobs and `tools/` before upgrading in case you need to restore or
downgrade; an older console refuses a v2/v3/v4 database.

```sh
kubectl --context <context> delete -k k8s/overlays/magpie-in-cluster
```

deletes the Namespace (so every session Pod in it is gone) together with the console
Deployment, Service and RBAC, all four PVCs, and the three cluster-scoped
`PersistentVolume` objects; the PVs can stay pending until their claims are released. The
PVs use reclaim policy `Retain`, and Kubernetes never deletes a `hostPath` directory:
**the session records (including file-source `workspaces/` and `ephemeral/`), usage ledger
and human channel (inbox, human files and `project.md`) under
`/var/lib/limes/session-records`, `/var/lib/limes/usage-ledger` and
`/var/lib/limes/human-channels` survive on the node**, so a later apply recreates the same
PV/PVC names and picks up the existing data. The console's own `console.db` (launches,
console audit, file facts), the artifact snapshots under `files/<session>/artifacts/` and
disposable workspaces live on `limes-console-state`, whose claim does go with the namespace:
back up the database with `.backup`/`VACUUM INTO` (or a consistent DB+WAL/SHM copy) and copy
the snapshot files first if that record or the artifacts matter. To delete the shared records
too, remove the host directories on the node by hand (`sudo rm -rf
/var/lib/limes/session-records /var/lib/limes/usage-ledger
/var/lib/limes/human-channels`, or `kiri exec ...` on Kiri).

`hostPath` is not a security boundary and not a backup: a privileged or hostPID Pod on the
node can read every session record and human message, and nothing backs those directories
up. `limes-console-state` (with `console.db` and the artifact snapshots) is not backed up by
Kubernetes either — use SQLite's `.backup`/`VACUUM INTO` plus a copy of the snapshots.
Copy or snapshot the shared directories if the records matter (see
[Session storage](#session-storage-single-node-hostpath)).

## Checking it here

The overlays are plain kustomize and build without a cluster:

```sh
kubectl kustomize k8s/overlays/magpie-in-cluster >/dev/null
kubectl kustomize k8s/overlays/magpie-external   >/dev/null
# no kubectl? the standalone CLI with the same default load restriction:
kustomize build --load-restrictor=LoadRestrictionsRootOnly k8s/overlays/magpie-in-cluster >/dev/null
```

`just deploy-test` keeps this tree wired to the manifests offline (images, endpoint
env, base references, the storage PV/PVC names and console env/mounts, single-node caveats,
no Secret objects), and renders both overlays with `kubectl kustomize` or `kustomize build`
when one is installed to assert the PV/PVC objects and the merged console Deployment (all
original env vars plus the new ones, the mounts and the volumes; no Secret, no session Pod).
When neither tool is on `PATH` it prints a stable skip line for each of those kustomize
checks, so the check count does not depend on the machine. `docs/deploy.md` has the wider
Kubernetes story. The hostPath storage design is the one validated on the Kiri single-node
channel; these Kustomize overlays have not been applied to a real K3s cluster from this
environment, so verify the DNS name, the token Secret, the host directories and Magpie's
reachability on your cluster.
