# Deploying the console UI to kiri k3s

One command takes a UI edit to a verified console on the local kiri cluster:

```powershell
pwsh scripts/kiri-deploy-console.ps1
```

It builds the MoonBit bundle, builds the console image **in a container**, imports that image
into k3s's own containerd, points the Deployment at it, waits for the rollout, and probes
`/api/health`, `/`, `/app.js` and `/api/sessions` from inside the cluster. It is idempotent:
running it twice is the same as running it once. Every step fails loudly.

The console is the MoonBit control plane on MoonBack 0.9.0 (`console/`); the image contains
a static MoonBit binary, the browser bundle and `kubectl`. The script is the source of truth;
this page explains *why* each step is shaped the way it is, because the image hop is the part
that cost the most time.

## Prerequisites

| what | why |
|---|---|
| Windows + PowerShell (or `pwsh`) | the script is PowerShell, like the rest of this machine's flow |
| `kiri` on PATH, k3s running (`kiri k8s status`) | the cluster *is* a kiri container (`kiri-k8s`) |
| `kubectl` on PATH with a `kiri` context | `kubectl --context kiri -n limes …` |
| the MoonBit toolchain at `C:\Users\<you>\.moon\bin` | `moon build --release`, JS target |
| namespace `limes`, Deployment/Service `limes-console`, Secret `limes-console-token` | created by `deploy/console.yaml` once; the script does not create them |
| image `curlimages/curl` in the cluster | the probe Pod (pulled on first run) |

No musl-gcc, no Cargo cross linker, no Rust on the host: the image build owns the static
MoonBit console build. On a Linux machine with the MoonBit toolchain and a static C link,
`just console-image` builds the same image host-side through `Containerfile.console`.

## What it does

1. **The UI.** `moon build --release ui` (the workspace build; `moon.work` names the module),
   then the `just ui` recipe in PowerShell:
   `_build/js/release/build/limes/ui/src/src.js` → `build/ui/app.js`,
   `ui/site/index.html` → `build/ui/index.html`. `app.js` is what the page loads
   (`<script type="module" src="./app.js">`) and what `ui/test/wire.test.mjs` tests.
   The script prints the bundle's size and sha256, and the probe compares that hash with the
   file the deployed console serves: a passing deploy proves the *new* UI is live, not a
   cached one.
2. **The image.** `deploy/container/Containerfile.console-image` builds `limes-console:dev`
   — the **full** image (`WITH_KUBECTL=1`), because this in-cluster console calls `kubectl`
   to create session Pods through its ServiceAccount. Do not substitute the optional
   no-`kubectl` slim `limes-console-kiri:dev` here.
3. **Into k3s.** two hops, no Pod and no registry: `kiri save` → `kiri cp` →
   `/bin/ctr images import` on the k3s side (see below).
4. **The Deployment.** backs it up, sets `containers[console].image = limes-console:dev` and
   `imagePullPolicy: Never`, stamps the image id into the pod template (see the restart note
   below), waits for `rollout status`, asserts the new Pod reports that image and that the
   token/env the wrapper depends on survived.
5. **Verification.** a throwaway `curl` Pod that reaches the console through the Service
   (ClusterIP + DNS) checks `/api/health` (no auth), `/` and `/app.js` (public), and
   `/api/sessions` with the token from `limes-console-token`. It also compares the served
   `app.js` sha256 with the bundle that was just built.

### The UI bundle is checked before it is believed

`moon build` can report `Finished. moon: no work to do` and still leave `build/ui/app.js`
behind its source, so a stale bundle would be baked in, imported and deployed while everyone
assumed the change shipped. Two independent assertions run before any image is built (and
again on `-Step image`, which skips the rebuild):

1. the bundle's mtime is not older than `ui/src/main.mbt`;
2. the bundle contains the JS symbols of the functions `main.mbt` defines today. MoonBit
   mangles `foo_bar` to `foo__bar` **and** prefixes each symbol with
   `<marker>limes2ui3src<length>` (e.g. `_M0FP35limes2ui3src12json__string`), so the check
   matches the nickname plus a length field plus the mangled name. A plain substring search
   for the source spelling reports a false MISSING on a perfectly good bundle; a handful of
   inlined functions are tolerated (the budget is a quarter of them).

Then, after the image is built, an in-image self-check runs `stat` on `/ui/app.js` and
starts the console in its env-driven `serve` mode **without** `LIMES_CONSOLE_TOKEN`: the byte
count must equal the host `build/ui/app.js`, and the refusal must name
`LIMES_CONSOLE_TOKEN` — the token `serve` requires and the host entry (`start` or `up`) generates. A
stub or an old console does not print that refusal. The deploy step finishes by comparing the
*served* `app.js` sha256 with that same file.

### A re-imported tag does not restart anything by itself

Changing only the image's *content* leaves the pod template identical, so the ReplicaSet is
unchanged and no rollout happens: the old Pod keeps serving the previous bundle (observed: an
8-minute-old Pod still on the old `app.js` after a successful import). The script stamps
`limes.local/image-id=<image id>` into the pod template, so every run is a real restart, and
the "served sha256 != built sha256" assertion is what catches it if the stamp ever stops
working.

## The MoonBit build: no Rust or Cargo in the image

`limes-console` is a static Linux binary built by `just moon-console-musl`: MoonBit compiles
`console/src` for the native target and the link goes through `scripts/mooncc`, a static glibc
link that runs on Alpine without a dynamic loader. The console serves HTTP and never opens a
TLS connection, so `scripts/mooncc` is still used only for it; the gateway is different — its
TLS client dlopens `libssl.so.3`, so it is built as two dynamic artifacts (host glibc and
image musl) and the Alpine image installs `libssl3` ([gateway README](../gateway/README.md)).
The console module's MoonBack and `moonbitlang/x` dependencies come from the MoonBit registry;
there is no Rust crate tree, no rustup target and no Cargo layer in either console
Containerfile.

- The console image now carries **`git`** (P1b repository sources: clone/push run in the
  console, never in the agent); the image grows by the package, and the agent images still
  carry no git. Clone/push need egress from the console Pod to the Git remote (HTTPS/HTTP;
  `file://` only for local tests) and a token from a Secret file/env on K8s (or
  `/config/git.token` beside `provider.key` on the local bootstrap); the token is never in a
  manifest, DB, source or Pod env of a session.
- `deploy/container/Containerfile.console` is **runtime-only** (the `just console-image`
  path on Linux): it copies the host-built `build/console/limes-console` and `build/ui` into
  `alpine:3.20` with `kubectl`. The caller needs the MoonBit toolchain and a static C link,
  exactly as for `just moon-console-musl`.
- `deploy/container/Containerfile.console-image` is the **container build** the kiri/Windows
  path uses: a builder stage installs the MoonBit toolchain and builds the static console
  through `scripts/mooncc` (no host musl-gcc or Rust); the runtime stage copies that binary
  from the builder and the caller's `build/ui` into the same `alpine:3.20` + `kubectl`
  image. The builder needs a C toolchain for the static link and registry access for
  MoonBack/`moonbitlang/x`; the host needs neither Rust nor a cross linker.
- The runtime stage is the same in both: `alpine:3.20` + kubectl, the static console at
  `/usr/local/bin/limes-console`, `build/ui` at `/ui`, uid 1000, and no provider key baked
  into the image. The deployment mounts `provider.key` or configures the console provider
  registry/secrets; the console then leases a provider to each session gateway.
- The builder compiles for its own architecture; the console image is amd64-only for now. An
  arm64 target needs its own builder/target setup.
- The image self-check still proves the binary is the console rather than a stub: it checks
  `/ui/app.js` byte-for-byte and runs `limes-console serve` without
  `LIMES_CONSOLE_TOKEN`, requiring the refusal to name that variable (the general `--help`
  names it too). `-NoCache` rebuilds the MoonBit builder layer. See
  [ADR 0010](../docs/adr/0010-moonbit-console.md) for the rewrite.

## The image hop: why it is the hard part

k3s runs **its own containerd**; `kiri build` writes into **kiri's** image store. Nothing links
the two, and the networking does not help either:

| road | why it does not work here |
|---|---|
| k3s registry mirror / `k3d image import` | those are for k3s/runtime *control plane* containers; this k3s is kiri-managed |
| push to a registry | no reachable registry, and a public one would leak the image |
| k3s automatic tarball import (`/var/lib/rancher/k3s/agent/images/`) | that directory does not exist in this setup and k3s may import before the UI build finishes |
| mount kiri's docker socket into a Pod + `docker save`/tag | kiri's socket is a **named pipe** (`//./pipe/kiri`), not a unix socket; not how kiri is built |
| `hostPath` the **containerd socket** into a Pod | k3s mounts containerd's rootfs away from the node filesystem the Pods see, so the socket is not there to mount; only `/run/k3s/containerd/containerd.sock` in the node's *own* mount namespace is real, and Pods cannot enter it |
| a Pod importing the tar (any CRI/`ctr` route) | the Pod has no containerd socket to reach (row above), so there is nothing in a Pod to import *with*; the import has to happen on the k3s side |
| `kubectl cp` with a Windows path | `kubectl` rejects `C:\…` ("must be a local file specification"). Irrelevant now that no Pod is involved, but it is why the abandoned Pod route needed a UNC path |

What works is a **two-hop** route, because `kiri exec kiri-k8s` is not a bare busybox shell: it
is a shell *inside the k3s host container*, which has a working `/bin/ctr` (a symlink to the
`k3s` binary) whose default endpoint **is** k3s's own containerd, plus a view of
`/var/lib/rancher/k3s` as a normal filesystem. So the import needs no Pod at all:

```powershell
# 1. kiri image store -> a tar on the host (`kiri save -o` only writes host paths)
kiri save -o build/kiri-deploy/console-image.tar limes-console:dev
# 2. host -> the k3s host container, which shares /var/lib/rancher/k3s with containerd,
#    then import straight into the store kubelet pulls from
kiri cp build/kiri-deploy/console-image.tar kiri-k8s:/var/lib/rancher/k3s/storage/limes-images/console-image.tar
kiri exec kiri-k8s /bin/ctr -n k8s.io images import --digests \
  /var/lib/rancher/k3s/storage/limes-images/console-image.tar
```

That lands as `docker.io/library/limes-console:dev`, is a no-op when repeated (about 0.5 s), and
the tar is deleted afterwards. Note `/bin/ctr` and not `k3s ctr`: this build has no `ctr`
subcommand, so `/bin/ctr` is the entrypoint to use.

**Then the Deployment must be told to use the local tag.** `IfNotPresent` resolves by *name*:
kubelet finds an image called `limes-console:dev` (if it ever came from a registry) and may not
re-pull a re-imported one, so a stale image silently keeps running. The script sets both
`image: limes-console:dev` and `imagePullPolicy: Never`, which makes the node's store the only
answer and fails loudly if the import did not happen. Re-importing a tag that a Pod still
references can leave the running Pod on the old image; the restart is what makes the new one
visible.

**Use a strategic merge, never a plain one.** The image is set with `kubectl set image` plus
`kubectl patch --type strategic` naming the `console` container. A plain `--type merge` of a
container list *replaces the list*, which strips every env var — including
`LIMES_CONSOLE_TOKEN` and the `limes-launcher-bin` wrapper's `LIMES_LAUNCHER_CMD` — and leaves
a console that exits immediately with `LIMES_CONSOLE_TOKEN is not set`. That is what took the
control plane down once during this work. The script now asserts three of those env names are
still present after the patch, and writes `build/kiri-deploy/deployment-<stamp>.yaml` before
touching anything.

## Options

| flag | does |
|---|---|
| `-Tag limes-console:x` | build and deploy under another local tag |
| `-Step ui\|image\|import\|deploy\|verify` | run one step only; `import` = the image hop + deploy + verify, the re-runnable inner loop |
| `-SkipBuild` | skip UI + image + import (`1`–`3`); patch and restart with what is there |
| `-NoCache` | rebuild the image from scratch (the MoonBit builder layer included) |
| `-TimeoutSeconds 900` | rollout/probe budget (default 1200) |
| `-Revert` | apply the newest backup from `build/kiri-deploy/` and wait for the roll |

## Recovering by hand

The script never edits `deploy/console.yaml`; it patches the live object and writes
`build/kiri-deploy/deployment-<stamp>.yaml` before the first patch. If the Deployment cannot
start with the local image (for example the import was interrupted), put the published image
back:

```powershell
pwsh scripts/kiri-deploy-console.ps1 -Revert
# or, from the published manifest:
kubectl --context kiri -n limes set image deploy/limes-console console=ghcr.io/xudaotutou/limes-console:edge
kubectl --context kiri -n limes patch deploy limes-console --type strategic -p '{"spec":{"template":{"spec":{"containers":[{"name":"console","imagePullPolicy":"IfNotPresent"}]}}}}'
kubectl --context kiri -n limes rollout undo deploy/limes-console   # if the last revision is the good one
```

If `-Revert` fails with `Operation cannot be fulfilled ... the object has been modified`, the
backup's `resourceVersion` is stale; strip it and force-replace:

```powershell
$b = Get-ChildItem build/kiri-deploy/deployment-*.yaml | Sort-Object LastWriteTime -Descending | Select-Object -First 1
(Get-Content $b | Where-Object { $_ -notmatch '^\s*(resourceVersion|uid|creationTimestamp|generation):' }) |
  Set-Content build/kiri-deploy/restore.yaml
kubectl --context kiri -n limes replace -f build/kiri-deploy/restore.yaml --force --grace-period=0
```

## Verifying by hand

```powershell
kubectl --context kiri -n limes get pods -l app=limes-console
kubectl --context kiri -n limes port-forward svc/limes-console 18992:18991
# in another shell:
curl http://127.0.0.1:18992/api/health
curl -H "Authorization: Bearer $(kubectl --context kiri -n limes get secret limes-console-token -o jsonpath='{.data.token}' | %{[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($_))})" http://127.0.0.1:18992/api/sessions
```

## Known limits

- This is a **single-node development channel**: it needs `kiri` and its VM, and it copies the
  whole image through the VM. For a real cluster, push the image to a registry instead.
- `imagePullPolicy: Never` means **every run must import** before the rollout, and a Pod can
  never be scheduled onto a node that lacks the tag. That is the intended trade (a local tag
  can never silently resolve to a registry image), but it also means the Deployment is not
  portable: after `kiri k8s delete`, `-Revert` back to the published image.
- Re-importing a tag an existing Pod already references does not re-pull it; the image-id
  stamp in the pod template is what forces the restart.
- The import leaves no cleanup behind: the tar is deleted from the host and from
  `/var/lib/rancher/k3s/storage/limes-images` on the k3s side. Only `build/kiri-deploy/`
  (the last three Deployment backups) is kept.
- The import leaves `--digests` aliases in the node's containerd; the tag is what the
  Deployment names.
- The console listens on plaintext HTTP inside the cluster; that is `deploy/console.yaml`'s
  decision, not this channel's.
- **The local Kiri runtime is verified; this k3s channel is not.** On an AlmaLinux 9.9 host,
  Kiri 0.3.3 ran the earlier host-native console end to end (non-root and root flows,
  `--user` `1000:1000`/`0:0`, the hash-chained local audit ledger) and the gateway's HTTPS
  smoke ([verification](verification.md)). The containerized console + socket launcher
  ([ADR 0030](adr/0030-containerized-console-and-socket-launcher.md)) has since been
  exercised by the Windows/Kiri socket E2E and by unit tests plus the Docker/CI-only
  `tests/console_container_tests.sh` Docker smoke, not by a recorded live run on this k3s
  channel. The k3s image-hop/deploy script on this page, real Docker/Podman/Kubernetes
  runtimes, a real provider model over HTTPS, Windows and installers/signed binaries remain
  unverified. Kiri is root-equivalent; treat launched agents as downweighted. See
  [limitations](limitations.md).

## Shared storage: session records, usage ledger and human channels

Deploying the image is not enough for a useful console: with `deploy/console.yaml` alone every
session Pod gets `emptyDir` for `/state` and `/audit`, and the human channel has no shared
claim, so the record dies with the Pod, the console's `GET /api/sessions` is permanently `[]`,
messages do not work, and file sources are off (`GET /api/host` reports `files: false`).
Six facts make that the case:

- the console reads `$LIMES_HOME/sessions/<id>/` (`console/session`, `LIMES_HOME=/state`);
- a session Pod writes to `/state/sessions/<id>/` on **its own** volume;
- the console writes `<home>/human/<session>/inbox.jsonl` and P1a human files under
  `<home>/human/<session>/files/`, while a session Pod reads `/human/inbox.jsonl` and
  `/human/files/…` on a claim mounted at `/human` read-only with `subPath: <session>`; the
  console cannot reach a Pod's local filesystem. Without the claim, messages and human-file
  attach are unavailable (501 when the launch record's `human_claim` is missing/mismatched);
  `human_files` rows are in `console.db` on the console PVC;
- a file session needs the console's seed (`workspaces/<session>/sources/`), the Pod's `/work`
  (the same claim's `workspaces/<session>` subPath) and the console's view of
  `ephemeral/<session>/` on one filesystem, so the shared session-storage claim is also what
  enables file I/O (ADR 0031);
- the **host-only file facts** do not belong on that claim: `sources`/`artifacts` metadata
  are rows in `console.db` and snapshot bytes are under `files/<session>/artifacts/`; the
  console keeps both on its own `/state` PVC, so a session Pod never mounts or sees them and
  the agent cannot rewrite the console's record (P0.1, ADR 0032);
- the console's **SQLite WAL database** `console.db` (schema v4: launches, idempotency, audit,
  file-facts/`human_files` metadata, `projects`, Git source rows and the tool-sedimentation
  `tools`/`tool_builds`/`capability_grants`/`control_events` tables) is also on the console's
  own `/state` PVC, never on the shared claim: WAL needs a local POSIX filesystem, so it
  cannot live on the RWX/NFS claim; K8s stays single-node for the DB in Phase 1. `tools/`
  candidate/active artifacts and the MCP catalogs live on that PVC too; the optional
  operator-provisioned toolhost (`deploy/toolhost-k8s.example.yaml`) mounts it read-only. The `human_files` rows are in the DB on
  the console PVC while their bytes are on the human claim — back up and restore the pair
  together. Declared-artifact rows/snapshot bytes stay on the console PVC (`files/`), with the
  manifest read from the workspace copy. Those six facts still hold with P1b: the console image
  carries `git` (`Containerfile.console-image`); repository/project seeds (including `.git`)
  live on the shared session-records claim; project instructions are written unconditionally to
  `<home>/human/<session>/project.md` and reach the Pod only when the human claim is shared
  (without it the project session still starts and works, but the agent does not see the file —
  no separate refusal); `projects`/Git source rows are in `console.db` on the console PVC. Clone
  and push run in the console container and need egress to the Git remote (HTTPS/HTTP;
  `file://` only for local tests) and a token from a Secret file/env on K8s (or
  `/config/git.token` beside `provider.key` on the local bootstrap).

All of these are only visible at once if they are the same directory on both sides, which needs
ReadWriteMany — and the k3s default `local-path` provisioner is ReadWriteOnce. The single-node
fix is an overlay plus a script:

```powershell
pwsh scripts/kiri-session-storage.ps1     # prepare host dirs, apply, patch, verify
```

| object | what |
|---|---|
| PV/PVC `limes-session-records` | `hostPath` `/var/lib/limes/session-records`, `ReadWriteMany`, static bind (`storageClassName: ""`) |
| PV/PVC `limes-usage-ledger` | `hostPath` `/var/lib/limes/usage-ledger`, same shape, for the gateway's `usage.jsonl` |
| PV/PVC `limes-human-channels` | `hostPath` `/var/lib/limes/human-channels`, same shape (1Gi), for human messages |
| `deploy/console-k3s-single-node.yaml` | the PVs and PVCs (`kubectl apply`) |
| `deploy/console-k3s-console-patch.yaml` | a **strategic-merge patch** for the Deployment (`kubectl patch`) |

The console then gets `LIMES_LAUNCHER_STATE_PVC`, `LIMES_LAUNCHER_AUDIT_PVC`,
`LIMES_LAUNCHER_HUMAN_PVC` and `LIMES_AUDIT_FILE=/state/audit/usage.jsonl`, and mounts the
three claims inside its own `/state`: the session-records claim at `/state/sessions`
(`subPath: sessions`), `/state/workspaces` (`subPath: workspaces`) and `/state/ephemeral`
(`subPath: ephemeral`), the usage-ledger claim at `/state/audit`, and the human-channels
claim at `/state/human`. The `/state/workspaces` and `/state/ephemeral` mounts are what turn
file sources on: the launcher sees `LIMES_LAUNCHER_STATE_PVC`, gives each session Pod `/work`
from the claim's `workspaces/<session>` subPath (read-only), the console materializes the
seed under `<home>/workspaces/<session>/sources/` before launch, and the host writes its
working copy and diff under `<home>/ephemeral/<session>/`; human files live on the human claim
at `<home>/human/<session>/files/` (`0755` dirs/`0644` files so the Pod can read them as its own
uid; a pre-existing human-dir mode is preserved; the `/human` mount is read-only and the files
are not secret). `console.db` (+ `-wal`/`-shm`) and the snapshot blobs under
`<home>/files/<session>/artifacts/` stay on the console's own `/state` PVC
(`limes-console-state`), not on the shared session-records claim; the session Pod has no
`console.db` or `files/` directory. On the first start after the upgrade the console
imports any legacy `launches.jsonl`, `console-audit.jsonl` and
`files/<session>/{sources,artifacts}.json` once into `console.db` and renames consumed files
`<name>.imported` (inert). Because WAL needs a local POSIX filesystem, do not move the
console's `/state` to an RWX/NFS claim; back up `console.db` with SQLite `.backup`/`VACUUM INTO`
or stop the console and copy the DB with `-wal`/`-shm` together (the PVC is deleted with the
namespace, so back it up separately from the hostPath session-records directories).
`scripts/kiri-deploy-console.ps1`
only updates the image and Deployment; it does not configure storage. Messages work only when
the human claim is configured and mounted on both sides; when it is not, the console's
message API still refuses and the UI disables messaging, while the rest of the console keeps
working.
File sources work only when the session-records claim is mounted at all three session paths
and `LIMES_LAUNCHER_STATE_PVC` is set; otherwise `GET /api/host` reports `files: false`, the
UI hides attach/Files, and uploads or a create with `sources` are refused with 400 and a clear
message (on a console whose launcher shares no state root; the read-only `none` launcher keeps
its 501 for create).

### The details that are easy to get wrong

1. **Mount the `sessions/` subdirectory, not the claim root.** A session Pod mounts the claim as
   its `/state`, so the record lands at `<claim>/sessions/<id>`. Mounting the claim at the
   console's `/state/sessions` therefore exposes `sessions/` and `ephemeral/` *as if they were
   sessions*, and the API resolves nothing. The mount needs `subPath: sessions`. This failed
   silently the first time; the script's probe now writes a real `<claim>/sessions/<id>/`
   directory and asserts the console lists it **and** that it is a directory.
2. **The human channel is the claim root, and the Pod gets a session subPath.** The console
   mounts `limes-human-channels` at `/state/human` with **no** subPath and writes
   `$LIMES_HOME/human/<session>/inbox.jsonl` and P1a `$LIMES_HOME/human/<session>/files/<relpath>`.
   The launcher mounts the same claim read-only at `/human` in each session Pod with `subPath:
   <session>`, so the host reads `/human/inbox.jsonl`, `/human/files/<relpath>` and (P1b)
   `/human/project.md` (the console writes the files; the Pod never writes the human claim).
   `project.md` is written even when the human claim is absent, but then it lands on the
   console state root and the Pod does not see it: project sessions still start and work, with
   no separate refusal (instructions silently not delivered). Human dirs/files are `0755`/`0644`
   (a pre-existing human-dir mode is preserved), matching `inbox.jsonl`'s `0644`, so a Pod
   running as a different uid can read them; the mount is read-only and the files are not
   secret. The claim must be writable by console uid 1000 and readable by session Pods.
   Human-file attach requires the launch
   record's `human_claim` to match the configured claim (501 otherwise); `human_files` rows
   are in `console.db` on the console PVC. The script probes the console side by creating a
   directory under the node's `/var/lib/limes/human-channels` and asserting the console sees
   and can write `/state/human/<session>/`.
3. **`console.db` schema v4 and backups.** A v1/v2/v3 database migrates on first open (rows
   preserved: v2 adds `human_files` and `artifacts.from = 'declared'`; v3 adds nullable Git
   columns on `sources`, `file_sessions.mode='repo'` and the `projects` table; v4 adds
   `tools`/`tool_builds`/`capability_grants`/`control_events`); a fresh DB ends at v4; an older
   console refuses a newer DB, so keep a pre-upgrade backup if you may need to run the old
   binary. Back up `console.db` + the snapshot blobs + `tools/` (console PVC) **and** the
   human claim (`inbox.jsonl`, `files/` and `project.md`) together: restoring the DB without
   the human channel leaves dangling `human_files` rows and missing instructions. `console.db`
   and snapshots are on `limes-console-state`, human-file bytes/`project.md` on
   `limes-human-channels`, and repo/upload seeds and work copies on `limes-session-records`;
   the three claims are deleted separately. A pushed branch lives in the Git remote, and
   `git.token` is a separate secret (neither is in a PVC/DB backup).
4. **`hostPath` ignores `fsGroup`.** Unlike a local-path claim (the provisioner creates it
   `2777` owned by `0:1000`), a hostPath is mounted exactly as it is on the node. Both writers
   run as uid 1000, so the three directories must be created `1000:1000 0777` up front — the
   script runs `install -d -o 1000 -g 1000 -m 0777` through `kiri exec` and asserts the mode,
   because a `mkdir -p` that already exists does not fix the owner.
5. **File sources need `workspaces/` and `ephemeral/` mounted too, and `LIMES_LAUNCHER_STATE_PVC`.**
   The session-records claim already holds them (`<claim>/workspaces/<session>/sources/…` and
   `<claim>/ephemeral/<session>/`), so the console patch mounts the same claim at
   `/state/workspaces` (`subPath: workspaces`) and `/state/ephemeral` (`subPath: ephemeral`).
   With `LIMES_LAUNCHER_STATE_PVC` set, `console/launcher/k8s_manifest.mbt` gives each session
   Pod `/work` from `workspaces/<session>` (read-only) instead of an `emptyDir`, while the host
   writes the working copy to `ephemeral/<session>/work`. Without the two mounts the
   `LIMES_LAUNCHER_STATE_PVC` flag alone still reports `files: true` at `GET /api/host` but the
   seed and work copy are not visible to the console; without the flag the Pod keeps
   `emptyDir`, `files` is false, and uploads or a create with `sources` are refused with 400.
   The host-only facts (`console.db` and the `files/<session>/artifacts/` snapshot blobs)
   stay on the console Deployment's own `/state` PVC (`limes-console-state`), not on this
   claim; the Pod never mounts them. Keep the `/state/sessions`, `/state/workspaces` and
   `/state/ephemeral` mounts together.
6. **`console.db` stays on the console's own PVC, separate from the shared claim.** The
   console's `/state` root (on `limes-console-state`) holds `console.db` (+ `-wal`/`-shm`),
   the snapshot blobs, `uploads/` and the rest of the console state; the session-records claim
   is mounted only at `/state/sessions`, `/state/workspaces` and `/state/ephemeral`. WAL needs
   a local POSIX filesystem: `limes-console-state` must stay node-local (not NFS/RWX), the
   console stays one replica, and multi-node/HA for the control-plane DB is Phase 3 of
   ADR 0032 (Postgres). Back up the DB with `.backup`/`VACUUM INTO` or stop the console and
   copy `console.db` with `-wal`/`-shm`; a kustomize/namespace delete removes
   `limes-console-state` and with it the DB and snapshots.

### Single-node boundary

`hostPath` pins the data to one node. With one node that is a *feature*: every Pod trivially
shares the directory. With two it silently breaks — a session Pod scheduled elsewhere writes to
its own disk, the console sees nothing, and nothing errors. The script therefore refuses to run
unless `kubectl get nodes` returns exactly one, and this is development-cluster storage, not a
backup: a privileged or hostPID Pod on the node can read every session record and human
message.

Multi-node needs a real RWX backend (NFS via `nfs-subdir-external-provisioner`, CephFS,
Longhorn RWX, or a cloud file service). Delete the three PVs/PVCs and this overlay, point the
claims at that StorageClass instead, and keep the `subPath` mounts (`sessions`, `workspaces`,
`ephemeral`), the human channel's claim-root/`subPath: <session>` shape and the launcher
variables — those do not change; file sources and P1b repository/project seeds need that RWX
claim so every session Pod sees the console's seed and work copy, and human files/`project.md`
need the human claim mounted the same way (the human claim's `subPath: <session>` shape is
unchanged; `human_files` rows, `projects` and Git source rows stay in `console.db` on the
console PVC). Do not put the console's `limes-console-state` (and its `console.db`) on that
RWX backend: WAL needs a local POSIX filesystem, so multi-node/HA of the
control-plane store is Phase 3 of ADR 0032 (Postgres), and K8s stays single-node for the DB.
Do not put two console replicas on a shared claim either: `console.db` is a single-writer WAL
database on the console's node-local PVC, which is why `deploy/console.yaml` pins one replica.
