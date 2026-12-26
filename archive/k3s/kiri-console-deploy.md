# Deploying the console UI to kiri k3s

One command takes a UI edit to a verified console on the kiri cluster:

```powershell
pwsh archive/k3s/kiri-deploy-console.ps1
```

It builds the MoonBit bundle, builds the console image **in a container**, imports it into
k3s's own containerd, points the Deployment at it, waits for the rollout, and probes
`/api/health`, `/`, `/app.js` and `/api/sessions` from inside the cluster. It is idempotent;
every step fails loudly. The console is the MoonBit control plane on MoonBack 0.9.0
(`console/`); the image contains a static MoonBit binary, the browser bundle and `kubectl`.
The script is the source of truth; this page explains *why*, because the image hop cost most
time.

## On this page

- **Build and deploy:** [Prerequisites](#prerequisites) · [What it does](#what-it-does) · [The MoonBit build](#the-moonbit-build-no-rust-or-cargo-in-the-image) · [The image hop](#the-image-hop-why-it-is-the-hard-part) · [Options](#options) · [Recovering by hand](#recovering-by-hand) · [Verifying by hand](#verifying-by-hand)
- **Limits and storage:** [Known limits](#known-limits) · [Shared storage](#shared-storage-session-records-usage-ledger-and-human-channels) · [The details that are easy to get wrong](#the-details-that-are-easy-to-get-wrong) · [Single-node boundary](#single-node-boundary)

## Prerequisites

| what | why |
|---|---|
| Windows + PowerShell (or `pwsh`) | the script is PowerShell, like the rest of this machine's flow |
| `kiri` on PATH, k3s running (`kiri k8s status`) | the cluster *is* a kiri container (`kiri-k8s`) |
| `kubectl` on PATH with a `kiri` context | `kubectl --context kiri -n limes …` |
| the MoonBit toolchain at `C:\Users\<you>\.moon\bin` | `moon build --release`, JS target |
| namespace `limes`, Deployment/Service `limes-console`, Secret `limes-console-token` | created by `deploy/console.yaml` once; the script does not create them |
| image `curlimages/curl` in the cluster | the probe Pod (pulled on first run) |

No musl-gcc, Cargo cross linker or Rust on the host: the image build owns the static MoonBit
console build; on Linux, `just console-image` builds it through `Containerfile.console`
(MoonBit + static C link).

## What it does

1. **The UI.** `moon build --release ui` (workspace build; `moon.work` names the module), then
   the `just ui` recipe: `_build/js/release/build/limes/ui/src/src.js` → `build/ui/app.js`,
   `ui/site/index.html` → `build/ui/index.html`. `app.js` is what the page loads
   (`<script type="module" src="./app.js">`) and what `ui/test/wire.test.mjs` tests. The
   script prints the bundle's size and sha256; the probe compares that hash with the served
   file, so a passing deploy proves the *new* UI is live, not cached.
2. **The image.** `deploy/container/Containerfile.console-image` builds `limes-console:dev` —
   the **full** image (`WITH_KUBECTL=1`), because this in-cluster console calls `kubectl` to
   create session Pods through its ServiceAccount. Do not substitute the no-`kubectl` slim
   `limes-console-kiri:dev`.
3. **Into k3s.** Two hops, no Pod and no registry: `kiri save` → `kiri cp` →
   `/bin/ctr images import` on the k3s side (below).
4. **The Deployment.** Backs it up, sets `containers[console].image = limes-console:dev` and
   `imagePullPolicy: Never`, stamps the image id into the pod template, waits for `rollout
   status`, and asserts the new Pod reports that image and the wrapper's token/env survived.
5. **Verification.** A throwaway `curl` Pod reaches the console through the Service
   (ClusterIP + DNS), checks `/api/health` (no auth), `/` and `/app.js` (public), and
   `/api/sessions` with the `limes-console-token` token, and compares the served `app.js`
   sha256 with the built bundle.

### The UI bundle is checked before it is believed

`moon build` can report `Finished. moon: no work to do` and still leave `build/ui/app.js`
behind its source, so a stale bundle would be baked in, imported and deployed while everyone
assumed the change shipped. Two assertions run before any image is built (and again on
`-Step image`, which skips the rebuild): (1) the bundle's mtime is not older than
`ui/src/main.mbt`; (2) the bundle contains the JS symbols of the functions `main.mbt` defines
today. MoonBit mangles `foo_bar` to `foo__bar` **and** prefixes each with
`<marker>limes2ui3src<length>` (e.g. `_M0FP35limes2ui3src12json__string`), so the check matches
the nickname plus a length field plus the mangled name; a plain substring search for the
source spelling reports a false MISSING, and a handful of inlined functions is tolerated (a
quarter of them).

After image build, an in-image self-check runs `stat` on `/ui/app.js` and starts the console in
env-driven `serve` mode **without** `LIMES_CONSOLE_TOKEN`: the byte count must equal host
`build/ui/app.js`, and the refusal must name `LIMES_CONSOLE_TOKEN` (the token `serve` requires
and `start`/`up` generates); a stub or old console does not print it. The deploy step finishes
by comparing the *served* `app.js` sha256 with that file.

### A re-imported tag does not restart anything by itself

Changing only the image's *content* leaves the pod template identical, so no rollout happens
and the old Pod keeps the previous bundle (observed: an 8-minute-old Pod still on the old
`app.js` after import). The script stamps `limes.local/image-id=<image id>` into the pod
template so every run restarts, and "served sha256 != built sha256" catches it if the stamp
stops working.

## The MoonBit build: no Rust or Cargo in the image

`limes-console` is a static Linux binary built by `just moon-console-musl`: MoonBit compiles
`console/src` for native, and the link goes through `scripts/mooncc`, a static glibc link that
runs on Alpine without a dynamic loader. The console serves HTTP and never opens TLS, so
`scripts/mooncc` is used only for it; the gateway's TLS client dlopens `libssl.so.3`, so it is
built as two dynamic artifacts (host glibc and image musl) and the Alpine image installs
`libssl3` ([gateway README](../../gateway/README.md)). MoonBack and `moonbitlang/x` come from the
MoonBit registry; there is no Rust crate tree, rustup target or Cargo layer in either console
Containerfile.

- The console image carries **`git`** (P1b: clone/push run in the console, never the agent);
  the image grows by the package and agent images still carry no git. Clone/push need egress
  from the console Pod to the Git remote (HTTPS/HTTP; `file://` only for local tests) and a
  token from a Secret file/env on K8s (or `<config>/git.token` on the local bootstrap); the
  token is never in a manifest, DB, source or session Pod env.
- `deploy/container/Containerfile.console` is **runtime-only** (`just console-image` on
  Linux): it copies host-built `build/console/limes-console` and `build/ui` into
  `alpine:3.20` with `kubectl`; the caller needs MoonBit and a static C link, as for
  `just moon-console-musl`.
- `deploy/container/Containerfile.console-image` is the **container build** for kiri/Windows: a
  builder stage installs MoonBit and builds the static console through `scripts/mooncc` (no
  host musl-gcc or Rust); the runtime stage copies that binary and the caller's `build/ui` into
  the same `alpine:3.20` + `kubectl` image. The builder needs a C toolchain and registry access
  for MoonBack/`moonbitlang/x`; the host needs neither Rust nor a cross linker.
- Runtime stage in both: `alpine:3.20` + kubectl, static console at
  `/usr/local/bin/limes-console`, `build/ui` at `/ui`, uid 1000, no provider key baked in. On
  K8s the console supports provider leasing without a key Secret (the key Secret reference is
  `optional: true`; a configured key source under lease warns once), wires the console secret
  store as the `limes-console-secrets` PVC at `/config/secrets`, and keeps only toolhost/skills
  delivery in the pre-v0.21 shape (ADR 0035); the DB registries work wherever the console runs,
  and the console leases a provider to each session gateway. The image-update script
  (`archive/k3s/kiri-deploy-console.ps1`) points the console image and, when the Deployment has one,
  the `limes-console-secrets-perms` init container at the same local tag with `imagePullPolicy:
  Never`; a manifest change such as the new PVC/init container still requires re-applying the
  Deployment/kustomization once, then `up`/the script can roll both images.
- The builder compiles for its own architecture; the console image is amd64-only. An arm64
  target needs its own builder/target setup.
- The self-check still proves the binary is the console rather than a stub: it checks
  `/ui/app.js` byte-for-byte and runs `limes-console serve` without `LIMES_CONSOLE_TOKEN`,
  requiring the refusal to name it (`--help` too); `-NoCache` rebuilds the builder layer. See
  [ADR 0010](../../docs/adr/0010-moonbit-console.md).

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

What works is a **two-hop** route: `kiri exec kiri-k8s` is a shell *inside the k3s host
container*, with a working `/bin/ctr` (a symlink to `k3s`) whose default endpoint **is** k3s's
own containerd, plus `/var/lib/rancher/k3s` as a normal filesystem. No Pod is needed:

```powershell
# 1. kiri image store -> a tar on the host (`kiri save -o` only writes host paths)
kiri save -o build/kiri-deploy/console-image.tar limes-console:dev
# 2. host -> the k3s host container, which shares /var/lib/rancher/k3s with containerd,
#    then import straight into the store kubelet pulls from
kiri cp build/kiri-deploy/console-image.tar kiri-k8s:/var/lib/rancher/k3s/storage/limes-images/console-image.tar
kiri exec kiri-k8s /bin/ctr -n k8s.io images import --digests \
  /var/lib/rancher/k3s/storage/limes-images/console-image.tar
```

It lands as `docker.io/library/limes-console:dev`, is a no-op when repeated (~0.5 s), and the
tar is deleted afterwards. Use `/bin/ctr`, not `k3s ctr`: this build has no `ctr` subcommand.

**The Deployment must use the local tag.** `IfNotPresent` resolves by *name*: kubelet may find
an image called `limes-console:dev` from a registry and not re-pull a re-imported one, so a
stale image silently keeps running. The script sets `image: limes-console:dev` and
`imagePullPolicy: Never`, making the node store the only answer and failing loudly if the
import did not happen; re-importing a tag a Pod still references can leave it on the old
image, so the restart makes the new one visible.

**Use a strategic merge, never a plain one.** The image is set with `kubectl set image` plus
`kubectl patch --type strategic` naming the `console` container. A plain `--type merge` of a
container list *replaces the list*, stripping every env var — including `LIMES_CONSOLE_TOKEN`
and the `limes-launcher-bin` wrapper's `LIMES_LAUNCHER_CMD` — leaving a console that exits with
`LIMES_CONSOLE_TOKEN is not set` (it took the control plane down once). The script asserts
three env names survived and writes `build/kiri-deploy/deployment-<stamp>.yaml` first.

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
pwsh archive/k3s/kiri-deploy-console.ps1 -Revert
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

- This is a **single-node development channel**: it needs `kiri` and its VM, and copies the
  whole image through the VM; for a real cluster, push the image to a registry.
- `imagePullPolicy: Never` means **every run must import** before the rollout, and a Pod can
  never be scheduled onto a node that lacks the tag. That is the intended trade (a local tag
  can never silently resolve to a registry image), but it also means the Deployment is not
  portable: after `kiri k8s delete`, `-Revert` back to the published image.
- Re-importing a tag an existing Pod references does not re-pull it; the image-id stamp is
  what forces the restart ([above](#a-re-imported-tag-does-not-restart-anything-by-itself)).
- The import leaves no cleanup behind: the tar is deleted from the host and
  `/var/lib/rancher/k3s/storage/limes-images`; only `build/kiri-deploy/` (the last three
  Deployment backups) is kept.
- The import leaves `--digests` aliases in the node's containerd; the tag is what the
  Deployment names.
- The console listens on plaintext HTTP inside the cluster; `deploy/console.yaml`'s decision,
  not this channel's.
- **The local Kiri runtime is verified; this k3s channel is not.** On an AlmaLinux 9.9 host,
  Kiri 0.3.3 ran the earlier host-native console end to end (`--user` `1000:1000`/`0:0`,
  hash-chained audit ledger) and the gateway's HTTPS smoke
  ([verification](../../docs/verification.md)). The containerized console + socket launcher
  ([ADR 0030](../../docs/adr/0030-containerized-console-and-socket-launcher.md)) has since been
  exercised by the Windows/Kiri socket E2E, unit tests and the Docker/CI-only
  `tests/console_container_tests.sh` smoke, not by a recorded live run on this k3s channel.
  The k3s image-hop/deploy script on this page, real Docker/Podman/Kubernetes runtimes, a real
  provider model over HTTPS, Windows and installers/signed binaries remain unverified. Kiri is
  root-equivalent; treat launched agents as downweighted. See [limitations](../../docs/limitations.md).

## Shared storage: session records, usage ledger and human channels

With `deploy/console.yaml` alone a session Pod gets `emptyDir` for `/state` and `/audit` and
there is no shared human claim: records die with the Pod, `GET /api/sessions` stays `[]`,
messages fail and file sources are off (`GET /api/host` reports `files: false`). The claims and
mount shapes match the Kustomize install ([deploy](../../docs/deploy.md#kustomize-install-k3s-and-magpie),
[k8s/README.md](../../k8s/README.md#session-storage-single-node-hostpath)); the K3s-specific facts:

- The console reads `$LIMES_HOME/sessions/<id>/` (`LIMES_HOME=/state`); a session Pod writes
  `/state/sessions/<id>/` on its own volume, so both mount the claim with `subPath: sessions`.
- Human messages/files use the claim root at `/state/human` on the console and read-only
  `subPath: <session>` at `/human` in the Pod; without `LIMES_LAUNCHER_HUMAN_PVC` the message API still refuses messages and human-file
  attach (501 when `human_claim` is missing/mismatched) and the UI disables messaging
  ([local-first](../../docs/local-first.md#files-and-outputs)).
- File sources need the console seed (`workspaces/<session>/sources/`), the Pod's `/work`
  (`workspaces/<session>` subPath) and the console's `ephemeral/<session>/` on one filesystem
  (ADR 0031); `project.md` is written under `<home>/human/<session>/` and reaches the Pod only
  when the human claim is shared (otherwise the project session still runs, no refusal).
- **Host-only facts** (`sources`/`artifacts` rows in `console.db`, snapshots under
  `files/<session>/artifacts/`) and **`console.db`** (SQLite WAL, schema v6: launches,
  idempotency, 25-action audit, file-facts/`human_files`, `projects`, Git rows, tool tables and
  the ADR 0035 person registries) stay on the console's own `/state` PVC (`limes-console-state`),
  never the shared claim: the Pod never sees them, and WAL needs a local POSIX filesystem, so
  K8s stays single-node for the DB in Phase 1. `tools/` candidates/active, imported `skills/`
  and MCP catalogs are there too; the optional K8s toolhost
  (`deploy/toolhost-k8s.example.yaml`, unchanged this iteration) mounts it read-only.
  The console-owned secret store (`LIMES_CONSOLE_SECRETS_DIR=/config/secrets`) is the
  dedicated `limes-console-secrets` RWO PVC, mounted console-only; the
  `limes-console-secrets-perms` init container owns/chmods it to `1000:1000` `0700` before the
  non-root console starts. Back it up together with `console.db`; a DB restore without it
  leaves `credential_health: missing` and leases/discovery fail clearly. Provider lease on K8s
  needs no key Secret (`LIMES_LAUNCHER_KEY_SECRET` is optional and ignored with a warning
  under lease).
  `human_files` rows are in the DB while bytes are on the human claim — back up and restore the
  pair together; declared-artifact rows/blobs stay on the console PVC.
- P1b: the console image carries `git`; repo/project seeds (incl. `.git`) live on the
  session-records claim; `projects`/Git rows are in `console.db`; clone/push run in the console
  and need egress (HTTPS/HTTP; `file://` local tests only) and a token from a Secret file/env
  on K8s (or `<config>/git.token` locally).

All are visible at once only when the same directory is on both sides, needing
ReadWriteMany; k3s's default `local-path` is ReadWriteOnce. The single-node fix is an overlay
plus a script:

```powershell
pwsh archive/k3s/kiri-session-storage.ps1     # prepare host dirs, apply, patch, verify
```

| object | what |
|---|---|
| PV/PVC `limes-session-records` | `hostPath` `/var/lib/limes/session-records`, `ReadWriteMany`, static bind (`storageClassName: ""`) |
| PV/PVC `limes-usage-ledger` | `hostPath` `/var/lib/limes/usage-ledger`, same shape, for the gateway's `usage.jsonl` |
| PV/PVC `limes-human-channels` | `hostPath` `/var/lib/limes/human-channels`, same shape (1Gi), for human messages |
| `archive/k3s/console-k3s-single-node.yaml` | the PVs and PVCs (`kubectl apply`) |
| `archive/k3s/console-k3s-console-patch.yaml` | a **strategic-merge patch** for the Deployment (`kubectl patch`) |

The console then gets `LIMES_LAUNCHER_STATE_PVC`, `LIMES_LAUNCHER_AUDIT_PVC`,
`LIMES_LAUNCHER_HUMAN_PVC` and `LIMES_AUDIT_FILE=/state/audit/usage.jsonl`, and mounts the
claims in its own `/state`: session-records at `/state/sessions` (`subPath: sessions`),
`/state/workspaces` (`subPath: workspaces`) and `/state/ephemeral` (`subPath: ephemeral`),
usage-ledger at `/state/audit`, human-channels at `/state/human`. The `workspaces`/`ephemeral`
mounts turn file sources on: with `LIMES_LAUNCHER_STATE_PVC` the launcher gives each Pod
`/work` from `workspaces/<session>` (read-only), the console materializes the seed under
`<home>/workspaces/<session>/sources/`, and the host writes the work copy/diff under
`<home>/ephemeral/<session>/`; with `LIMES_LAUNCHER_STATE_PVC` the Pod's `/work` is
`workspaces/<session>` (read-only). Human files live at `<home>/human/<session>/files/`
(`0755`/`0644`, read-only `/human`, not secret; an existing dir mode is preserved).
`console.db` (+ `-wal`/`-shm`) and snapshots under `<home>/files/<session>/artifacts/` stay on
`limes-console-state`; the session Pod has neither. First start after upgrade imports legacy
`launches.jsonl`, `console-audit.jsonl` and `files/<session>/{sources,artifacts}.json` once and
renames them `<name>.imported`. Never move the console's `/state` to RWX/NFS; back up
`console.db` with `.backup`/`VACUUM INTO` or stop and copy DB + `-wal`/`-shm` (the PVC dies with
the namespace, so back it up separately from the hostPath directories).
`archive/k3s/kiri-deploy-console.ps1` only updates image and Deployment, not storage. Without the
human claim messages/files fail; without all three mounts and `LIMES_LAUNCHER_STATE_PVC`,
`files` is false and uploads/creates with `sources` get 400 (the read-only `none` launcher keeps
501 for create).

### The details that are easy to get wrong

1. **Mount the `sessions/` subdirectory, not the claim root.** A session Pod mounts the claim
   as its `/state`, so the record lands at `<claim>/sessions/<id>`; mounting the claim root at
   `/state/sessions` exposes `sessions/` and `ephemeral/` as sessions and the API resolves
   nothing. This failed silently the first time; the script's probe writes a real
   `<claim>/sessions/<id>/` and asserts the console lists it **and** it is a directory.
2. **The human channel is the claim root; the Pod gets a session subPath.** The console mounts
   `limes-human-channels` at `/state/human` with **no** subPath and writes
   `$LIMES_HOME/human/<session>/{inbox.jsonl,files/<relpath>}`; the launcher mounts the same
   claim read-only at `/human` in each Pod with `subPath: <session>`, so the host reads
   `/human/inbox.jsonl`, `/human/files/<relpath>` and `/human/project.md` (the console writes;
   the Pod never writes the human claim). `project.md` is written even without the claim, but
   then lands on the console state root unseen by the Pod: project sessions still start and
   work, no separate refusal. Dirs/files are `0755`/`0644` (existing human-dir mode preserved),
   like `inbox.jsonl`, so a different-uid Pod can read them; the mount is read-only and not
   secret. The claim must be writable by console uid 1000 and readable by
   session Pods. Human-file attach requires the launch record's `human_claim` to match the
   configured claim (501 otherwise); `human_files` rows are in `console.db` on the console
   PVC. The script creates a directory under `/var/lib/limes/human-channels` and asserts the
   console sees and can write `/state/human/<session>/`.
3. **`console.db` stays on the console's own PVC — schema v6, WAL and backups.** The console's
   `/state` root (on `limes-console-state`) holds `console.db` (+ `-wal`/`-shm`), snapshots,
   `tools/`, `skills/` and `uploads/`; the claim is mounted only at the three `/state` subPaths.
   v1–v5 migrate on first open with rows preserved; a fresh DB ends at v6; v4→v5 adds the seven
   ADR 0035 registry tables empty (no file-registry import); v5→v6 adds `console_audit.detail`
   (ADR 0036; existing rows `''`); an older console refuses a newer
   DB, so keep a pre-upgrade backup to run the old binary. WAL needs local POSIX storage:
   `limes-console-state` stays node-local (not NFS/RWX), one console replica, multi-node/HA DB
   is Phase 3 Postgres. Back up `console.db` + the `limes-console-secrets` secret-store PVC +
   snapshots + `tools/` + `skills/` **and** the human claim (`inbox.jsonl`, `files/`,
   `project.md`) together: restoring the DB without the human channel leaves dangling
   `human_files` rows and missing instructions. Human bytes are on
   `limes-human-channels`, seeds/work copies on `limes-session-records`; claims delete
   separately. Use `.backup`/`VACUUM INTO` or stop and copy `console.db` with `-wal`/`-shm`; a
   kustomize/namespace delete removes `limes-console-state`, the DB and snapshots. A pushed
   branch lives in the Git remote and `git.token` is a separate secret (neither is in a PVC/DB
   backup). Full rules: [local-first](../../docs/local-first.md#console-state-store-sqlite-wal).
4. **`hostPath` ignores `fsGroup`.** Unlike a local-path claim (`2777`, `0:1000`), a hostPath is
   mounted as the node has it; both writers run as uid 1000, so create the three dirs
   `1000:1000 0777` first — the script runs `install -d -o 1000 -g 1000 -m 0777` through
   `kiri exec` and asserts the mode, because a pre-existing `mkdir -p` does not fix the owner.
5. **File sources need `workspaces/` and `ephemeral/` mounted too, and `LIMES_LAUNCHER_STATE_PVC`.**
   The session-records claim holds `<claim>/workspaces/<session>/sources/…` and
   `<claim>/ephemeral/<session>/`, so the console patch mounts it at `/state/workspaces`
   (`subPath: workspaces`) and `/state/ephemeral` (`subPath: ephemeral`). With
   `LIMES_LAUNCHER_STATE_PVC` set, `console/launcher/k8s_manifest.mbt` gives each Pod `/work`
   from `workspaces/<session>` (read-only) instead of `emptyDir`, while the host writes the
   work copy to `ephemeral/<session>/work`. Without the two mounts the flag alone still reports
   `files: true` at `GET /api/host` but seed/work copy are invisible; without
   the flag the Pod keeps `emptyDir`, `files` is false, and uploads/creates with `sources` get
   400. Host-only facts stay on `limes-console-state`; the Pod never mounts
   them. Keep the `/state/sessions`, `/state/workspaces` and `/state/ephemeral` mounts together.

### Single-node boundary

`hostPath` pins the data to one node: with one node every Pod shares it; with two, a session
Pod scheduled elsewhere writes to its own disk, the console sees nothing and nothing errors.
The script refuses to run unless `kubectl get nodes` returns exactly one, and this is
development-cluster storage, not a backup: a privileged or hostPID Pod on the node can read
every session record and human message.

Multi-node needs a real RWX backend (NFS via `nfs-subdir-external-provisioner`, CephFS,
Longhorn RWX, or a cloud file service): delete the three PVs/PVCs and this overlay, point the
claims at that StorageClass, and keep the `subPath` mounts (`sessions`, `workspaces`,
`ephemeral`), the human claim-root/`subPath: <session>` shape and launcher vars; file
sources and P1b seeds need that RWX claim for every Pod, and human files/`project.md` need the
human claim mounted the same way (`human_files` rows, `projects` and Git rows stay in
`console.db` on the console PVC). Do not put `limes-console-state`/`console.db` on that RWX
backend (WAL needs local POSIX; multi-node/HA DB is Phase 3 Postgres), nor run two replicas on
a shared claim: `console.db` is single-writer WAL on the node-local PVC, which is why
`deploy/console.yaml` pins one replica.
