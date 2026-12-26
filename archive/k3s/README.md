# Archived: Kiri/K3s single-node console channel

**Status: parked, not built or tested in `just check`/CI.** K8s work is on hold; the local-first
path (containerized console + socket launcher, Linux/Windows/Kiri/macOS) is the active one.
The K8s manifests (`k8s/`, `deploy/kubernetes.yaml`, `deploy/console.yaml`) remain in the
main tree for the K8s deployment shape and still get the full console image with `kubectl`.

Moved here from the main tree:

| archived file | original path |
|---|---|
| [`kiri-deploy-console.ps1`](kiri-deploy-console.ps1) | `scripts/kiri-deploy-console.ps1` |
| [`kiri-session-storage.ps1`](kiri-session-storage.ps1) | `scripts/kiri-session-storage.ps1` |
| [`console-k3s-single-node.yaml`](console-k3s-single-node.yaml) | `deploy/console-k3s-single-node.yaml` |
| [`console-k3s-console-patch.yaml`](console-k3s-console-patch.yaml) | `deploy/console-k3s-console-patch.yaml` |
| [`kiri-console-deploy.md`](kiri-console-deploy.md) | `docs/kiri-console-deploy.md` |

The K8s single-node storage component (`k8s/components/session-storage-single-node/`) and its
deploy-parity checks remain in the main tree; the archived K3s overlays were its original
reference. To restore this channel, move the files back, update the K8s README links, and
restore the deploy checks that compared the component against the archived overlays and
scripts. The archived guide's links and commands have been adjusted to this folder; its
image tags, env names and K3s assumptions may lag the current tree.
