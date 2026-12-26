# Archive: parked and legacy material

This directory holds material that is **not part of the main build, CI or guide path**.
Nothing here is compiled, tested or linked from the current deployment documentation; the
current local-first path is [docs/local-first.md](../docs/local-first.md) and
[docs/architecture.md](../docs/architecture.md).

| directory | what it is | why it is here |
|---|---|---|
| [`k3s/`](k3s/README.md) | The Kiri/K3s single-node channel: `kiri-deploy-console.ps1`, `kiri-session-storage.ps1`, the two `console-k3s-*.yaml` overlays and the `kiri-console-deploy.md` guide | K8s/K3s work is parked. The K8s manifests under `k8s/` and `deploy/` remain for the K8s deployment shape and the full console image still carries `kubectl`; only the K3s-specific scripts/docs/overlays are archived here. |
| [`legacy-host-cli/`](legacy-host-cli/README.md) | Documentation for the legacy host-CLI launcher (`LIMES_LAUNCHER=local|kiri|docker|podman` and host-run `serve`) | Not a deployment shape: single-host deployments use the containerized console + socket launcher. The code stays in `console/` for compatibility and tests; the user/ops guides no longer document it as a way to run Limes. |

The files here were moved unchanged (relative links adjusted) so the history and recovery
steps are preserved. They are not maintained against current schemas, image tags or env
names; expect to update them before use. To restore one, move it back to its original path
(shown in the directory README) and re-add its checks to the build/test path if needed.
