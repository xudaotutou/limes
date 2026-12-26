# Archived: legacy host-CLI launcher documentation

**Status: compatibility/test-only; not a deployment shape.** Single-host deployments run the
console as a container through the socket launcher (`LIMES_LAUNCHER=socket`) and the host
entries (`limes-console setup`/`start`/`down` on Linux, `tools/limes-launcher up`/`down` on
Windows/Kiri and macOS). The legacy path still exists in code and is exercised by the
launcher unit tests, but it is no longer documented as a way to run Limes and is not part of
the supported local-first topology.

## What the legacy path was

`serve` with `LIMES_LAUNCHER=local|kiri|docker|podman` (host-CLI launcher): the console
process ran on the host (or in a hand-run container) and launched one container pair per
session through a runtime CLI (`limes`/`kiri`/`docker`/`podman` argv), with the provider key
on the host and the legacy `host.pid` + `SIGUSR1` stop path. `kiri`, `docker` and `podman` are
aliases for `local` with that runtime's argv profile; `serve` with no launcher remains the
read-only env-driven mode. `LIMES_LAUNCHER=k8s` is the separate Pod launcher (parked; K8s
manifests remain in the main tree).

Why it is not a deployment shape any more:

- The console always runs in a container ([ADR 0030](../../docs/adr/0030-containerized-console-and-socket-launcher.md)).
  Host-native `serve` bypasses that contract and needs a runtime CLI plus host-side paths.
- The socket launcher (`LIMES_LAUNCHER=socket`) creates the session containers through the
  Engine API from the container, with provider leasing from the console; it has no provider
  key on the host and works with Kiri, Docker and Podman on Linux, Kiri/WSL on Windows and
  Docker Desktop/OrbStack/Colima on macOS.
- The legacy path keeps the old `host.pid`/SIGUSR1 stop, host provider-key handling and
  runtime-CLI argv model; new work must not build on it.

## Where the code lives

| part | location |
|---|---|
| legacy local/kiri/docker/podman launcher and argv | `console/launcher/local.mbt`, `console/launcher/argv.mbt`, `console/launcher/launcher.mbt`, `console/launcher/config.mbt`, `console/launcher/types.mbt` |
| CLI classification and help text | `console/src/cli.mbt` |
| tests | `console/launcher/local_wbtest.mbt`, `launcher_wbtest.mbt`, `console/src/*_wbtest.mbt` |
| read-only `serve` (kept for the container entrypoint and tests) | `console/src/serve.mbt`, `console/src/main.mbt` |

The legacy code is compiled into the console binary because the same package supplies the
shared launcher records and the compatibility stop path; removing it would be a separate
cleanup that also reworks those tests. Until then it is deliberately kept out of the current
user/ops guides and the local-first architecture diagram.

## Running it for debugging/tests (unsupported)

```sh
# from the console package tests; or a hand-run host binary with a runtime CLI:
LIMES_CONSOLE_TOKEN=... LIMES_LAUNCHER=local LIMES_LAUNCHER_CMD=docker \
  LIMES_LAUNCHER_HOST_HOME="$HOME/.limes" ./limes-console serve
```

Use `limes-console setup`/`start`/`down` for Linux, `tools/limes-launcher up`/`down` for
Windows/Kiri or macOS, or `LIMES_LAUNCHER=k8s` for Kubernetes instead. See
[docs/local-first.md](../../docs/local-first.md), [docs/architecture.md](../../docs/architecture.md)
and [docs/kiri-local.md](../../docs/kiri-local.md).
