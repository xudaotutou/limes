# Deploying the console UI to kiri k3s

One command takes a UI edit to a verified console on the local kiri cluster:

```powershell
pwsh scripts/kiri-deploy-console.ps1
```

It builds the MoonBit bundle, builds the console image **in a container**, imports that image
into k3s's own containerd, points the Deployment at it, waits for the rollout, and probes
`/api/health`, `/`, `/app.js` and `/api/sessions` from inside the cluster. It is idempotent:
running it twice is the same as running it once. Every step fails loudly.

The script is the source of truth; this page explains *why* each step is shaped the way it is,
because the image hop is the part that cost the most time.

## Prerequisites

| what | why |
|---|---|
| Windows + PowerShell (or `pwsh`) | the script is PowerShell, like the rest of this machine's flow |
| `kiri` on PATH, k3s running (`kiri k8s status`) | the cluster *is* a kiri container (`kiri-k8s`) |
| `kubectl` on PATH with a `kiri` context | `kubectl --context kiri -n limes …` |
| the MoonBit toolchain at `C:\Users\<you>\.moon\bin` | `moon build --release`, JS target |
| namespace `limes`, Deployment/Service `limes-console`, Secret `limes-console-token` | created by `deploy/console.yaml` once; the script does not create them |
| image `curlimages/curl` in the cluster | the probe Pod (pulled on first run) |

No musl-gcc, no Cargo cross linker, no Rust on the host: the image build owns the Rust build.

## What it does

1. **The UI.** `moon build --release ui` (the workspace build; `moon.work` names the module),
   then the `make ui` recipe in PowerShell:
   `_build/js/release/build/limes/ui/src/src.js` → `build/ui/app.js`,
   `ui/site/index.html` → `build/ui/index.html`. `app.js` is what the page loads
   (`<script type="module" src="./app.js">`) and what `ui/test/wire.test.mjs` tests.
   The script prints the bundle's size and sha256, and the probe compares that hash with the
   file the deployed console serves: a passing deploy proves the *new* UI is live, not a
   cached one.
2. **The image.** `deploy/container/Containerfile.console-image` builds `limes-console:dev`.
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

Then, after the image is built, an in-image self-check runs `stat` on `/ui/app.js` and the
binary's `--help`: the byte count must equal the host `build/ui/app.js`, and the binary must
still refuse a missing `LIMES_CONSOLE_TOKEN`. The deploy step finishes by comparing the
*served* `app.js` sha256 with that same file.

### A re-imported tag does not restart anything by itself

Changing only the image's *content* leaves the pod template identical, so the ReplicaSet is
unchanged and no rollout happens: the old Pod keeps serving the previous bundle (observed: an
8-minute-old Pod still on the old `app.js` after a successful import). The script stamps
`limes.local/image-id=<image id>` into the pod template, so every run is a real restart, and
the "served sha256 != built sha256" assertion is what catches it if the stamp ever stops
working.

## The Rust build: no musl-gcc on Windows

`make console-musl` (`cargo build --release --target x86_64-unknown-linux-musl`) cannot link
on Windows: there is no musl C toolchain, and rustc's bundled `rust-lld` alone is not enough to
build a *workspace* that contains the host's dependency tree. The route that works is to build
**on musl, in the image build**:

- `deploy/container/Containerfile.console-image` stage `build` runs on `alpine:3.20` (musl host),
  installs rustup `1.99.1` (the version `rustc` reports on this machine), adds the
  `x86_64-unknown-linux-musl` target, and runs the same cargo line the Makefile uses:
  `cargo build --release --target x86_64-unknown-linux-musl -p limes-console`.
- Building *on* musl is the trick: the console tree is pure Rust, so the only linker needed is
  rustc's own `rust-lld` — but a `--target`-ed build still cannot produce build-script
  binaries (`cc`) or LTO archives (`ar`) without a host C toolchain. `gcc musl-dev binutils`
  supply those; `musl-gcc` itself is never invoked. (`RUSTFLAGS=-C linker=rust-lld` is what
  keeps the final link free of a cross `cc`.)
- `target/` lives in the builder stage (`CARGO_TARGET_DIR=/out/target`), so the host tree is
  never polluted with Linux artifacts and `.dockerignore` needs no change.
- Layers are ordered manifests → stub sources → first build → real sources → rebuild. A UI-only
  change reuses the dependency layer and pays only the console + session link (measured ~40 s);
  `-NoCache` (or `--no-cache`) rebuilds the Rust layer too (~2 min here: crates.io download
  dominated).
- **The stub build must not share a target dir with the real build.** Cargo fingerprints on
  (mtime, size), and a `COPY`'s timestamps do not reliably beat a same-second stub write, so a
  second build in the same `CARGO_TARGET_DIR` finished in 0.1 s *without recompiling* and the
  image shipped `fn main() {}` — a 370 KB binary that exits 0 and serves nothing. The stub
  compile now goes to a throwaway `STUB_TARGET_DIR`, leaving the real build a clean target dir.
- The build refuses to finish unless the binary is the console: a standalone `set -eu` step
  checks the size (> 800 KB) **and** that `limes-console --help` without a token prints
  `LIMES_CONSOLE_TOKEN`, which a stub never does. A size-only check would not have caught the
  stub in the layer that was meant to catch it.
- The runtime stage is the same as `Containerfile.console`: `alpine:3.20` + kubectl, the static
  console at `/usr/local/bin/limes-console` (~1.6 MB, statically linked), `build/ui` at `/ui`.
- The binary is amd64-only (`--platform=$BUILDPLATFORM`, a Go-style cross build). An arm64 host
  needs its own musl target in that stage.

`make console-image` keeps the other road (host-side `make console-musl`, then the
context-only `Containerfile.console`) for a Linux machine that has musl-gcc.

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
| `-NoCache` | rebuild the image's Rust layer |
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

## Shared storage: session records, usage ledger and human channels

Deploying the image is not enough for a useful console: with `deploy/console.yaml` alone every
session Pod gets `emptyDir` for `/state` and `/audit`, and the human channel has no shared
claim, so the record dies with the Pod, the console's `GET /api/sessions` is permanently `[]`,
and messages do not work. Three facts make that the case:

- the console reads `$LIMES_HOME/sessions/<id>/` (`crates/console/src/api.rs`, `LIMES_HOME=/state`);
- a session Pod writes to `/state/sessions/<id>/` on **its own** volume;
- the console writes `<home>/human/<session>/inbox.jsonl`, while a session Pod reads
  `/human/inbox.jsonl` on a claim mounted at `/human` read-only with `subPath: <session>`; the
  console cannot reach a Pod's local filesystem.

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
three claims inside its own `/state`. `scripts/kiri-deploy-console.ps1` only updates the image
and Deployment; it does not configure storage. Messages work only when the human claim is
configured and mounted on both sides; when it is not, the console's message API still refuses
and the UI disables messaging, while the rest of the console keeps working.

### The details that are easy to get wrong

1. **Mount the `sessions/` subdirectory, not the claim root.** A session Pod mounts the claim as
   its `/state`, so the record lands at `<claim>/sessions/<id>`. Mounting the claim at the
   console's `/state/sessions` therefore exposes `sessions/` and `ephemeral/` *as if they were
   sessions*, and the API resolves nothing. The mount needs `subPath: sessions`. This failed
   silently the first time; the script's probe now writes a real `<claim>/sessions/<id>/`
   directory and asserts the console lists it **and** that it is a directory.
2. **The human channel is the claim root, and the Pod gets a session subPath.** The console
   mounts `limes-human-channels` at `/state/human` with **no** subPath and writes
   `$LIMES_HOME/human/<session>/inbox.jsonl`. The launcher mounts the same claim read-only at
   `/human` in each session Pod with `subPath: <session>`, so the host reads
   `/human/inbox.jsonl`. The claim must be writable by console uid 1000 and readable by
   session Pods. The script probes the console side by creating a directory under the node's
   `/var/lib/limes/human-channels` and asserting the console sees and can write
   `/state/human/<session>/`.
3. **`hostPath` ignores `fsGroup`.** Unlike a local-path claim (the provisioner creates it
   `2777` owned by `0:1000`), a hostPath is mounted exactly as it is on the node. Both writers
   run as uid 1000, so the three directories must be created `1000:1000 0777` up front — the
   script runs `install -d -o 1000 -g 1000 -m 0777` through `kiri exec` and asserts the mode,
   because a `mkdir -p` that already exists does not fix the owner.

### Single-node boundary

`hostPath` pins the data to one node. With one node that is a *feature*: every Pod trivially
shares the directory. With two it silently breaks — a session Pod scheduled elsewhere writes to
its own disk, the console sees nothing, and nothing errors. The script therefore refuses to run
unless `kubectl get nodes` returns exactly one, and this is development-cluster storage, not a
backup: a privileged or hostPID Pod on the node can read every session record and human
message.

Multi-node needs a real RWX backend (NFS via `nfs-subdir-external-provisioner`, CephFS,
Longhorn RWX, or a cloud file service). Delete the three PVs/PVCs and this overlay, point the
claims at that StorageClass instead, and keep the `subPath` mounts, the human channel's
claim-root/`subPath: <session>` shape and the launcher variables — those do not change. Do not
put two console replicas on a shared claim: the launch record is a local append-only file,
which is why `deploy/console.yaml` pins one replica.
