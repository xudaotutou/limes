# limes-console (MoonBit)

The Limes control plane, written in MoonBit on
[MoonBack 0.9.0](https://github.com/moonbitlang/moonback) and `moonbitlang/x`. It replaced
the earlier Rust console, which was kept as the behaviour oracle during the port and has
since been removed. The Rust host, `crates/session` and the gateway are unchanged.

The operator guide is [docs/local-first.md](../docs/local-first.md): build, `limes-console
setup` / `start` / `serve`, every flag, config/key locations, runtime notes, troubleshooting
and limits. The decision record is [ADR 0010](../docs/adr/0010-moonbit-console.md).

## Status

Feature-complete: the API, the local-first `setup`/`start` CLI and the golden black-box
contract are implemented, and `just console*` / the console Containerfiles build this module.
The 39-case contract runs against a checked-in golden store: 38 transcripts captured from the
Rust console before it was removed, plus `startup/startup_fail_closed` regenerated from the
MoonBit candidate after the single-operator change. Nothing here depends on that console.

| package | owns | state |
|---|---|---|
| `console/src/` | executable: CLI parsing and help (`cli.mbt`), path/config/UI rules (`paths.mbt`), `setup`/`start`, banner, listener, signals, env-driven `serve` | complete |
| `console/server/` | **the only package that imports MoonBack**: adapter, routing, middleware, static files, bounded bodies, JSON responses | complete |
| `console/core/` | config, ids, token authentication, console audit, quota, retention | complete |
| `console/launcher/` | runtime profiles (Kiri/Docker/Podman), K8s, launch records, labels, probes, image policy, key passing | complete |
| `console/session/` | session reader: meta, transcript, timeline, tasks, exec, human channel, soft stop | complete |
| `console/tests/` | black-box 39-case contract harness, fixtures, fake runtimes, golden store | complete (golden mode; oracle modes kept for contract changes) |

Contract state measured on 2026-12-16: **39/39 golden harness cases pass**
(`just moon-console-golden`), with launcher cases carrying runtime-protocol advisory
differences: the MoonBit launcher performs the new preflight — inspect both names before
running, image inspect/pull — which is recorded as runtime protocol and is advisory rather
than a semantic difference; API, filesystem and semantic checks are strict. The golden store
holds 38 normalised transcripts captured from the Rust oracle before it was removed plus one
(`startup/startup_fail_closed`) regenerated from the MoonBit candidate after the
single-operator change; the suite runs in candidate-only golden mode. Package tests: core 65,
session 40, launcher 47, server 23, src 46; `just moon-test` runs them (with the rest of the
workspace), or `just console-test` for the console packages only.

## Build and test

All commands go through `just` (`just` is the only build front-end; there is no Makefile):

```sh
just moon-check             # type-check the four-module MoonBit workspace (--deny-warn)
just moon-test              # every MoonBit module: kernel, gateway, UI and console
just console-check          # type-check the console packages only
just console-test           # run the console packages' tests only
just moon-console           # build build/console/limes-console (native); alias: just console
just moon-console-musl      # static Linux binary via scripts/mooncc; alias: just console-musl
just moon-console-smoke     # loopback smoke: fail-closed, port 0, auth, static, body, SIGTERM
just moon-console-golden    # 39-case contract harness against console/tests/golden/
just console-image          # runtime image: static MoonBit console + build/ui + kubectl
```

`just moon-console-smoke` and `just moon-console-golden` are **CI and release gates**; they
are not inside `just check`. `just moon-console-golden` and `console/tests/run.sh --golden`
run the MoonBit binary against the committed transcripts in `console/tests/golden/`.
`console/tests/run.sh` defaults to that golden mode when no oracle binary is present; the
oracle modes (`--oracle-bin`, `--write-golden`, `--oracle-only`) remain for intentional
contract changes when a Rust console binary is supplied externally. See
[console/tests/README.md](tests/README.md). `scripts/check-console-security.sh` (in
`just check`) is the source gate described below.

## Local-first: `setup`, `start`, `serve`

- `limes-console setup` probes a local runtime in the order **kiri → docker → podman** (an
  explicit `--runtime` never falls back), checks/pulls the image, discovers the built UI, picks
  the provider key, and writes:
  - config dir: ``$HOME/.config/limes`` on Unix, `%APPDATA%\limes` on Windows (or
    `--config-dir` / `LIMES_CONSOLE_CONFIG_DIR`), created `0700` if absent (an existing
    directory is accepted as-is);
  - `config.json` (`0600`): `{version:1, runtime, command, image, ui_dist, listen}` — no
    token, no key, no key path;
  - `provider.key` (`0600`): the key with a trailing newline.
  The config dir and `provider.key` must be outside the console home
  (`$LIMES_HOME`, default `~/.limes`), and the home must not sit under the config dir; a
  same-directory, inside-home, key-inside-home or home-inside-config layout is refused.
- `limes-console start` reads `config.json`, re-checks the layout and key, preflights the
  configured runtime and image (no fallback, no pull), generates a fresh 32-byte token
  (64 lower-case hex, printed once, never saved, never in the URL/argv/audit), prints the
  home and URL, opens the base URL in a browser (unless `--no-open` / `LIMES_NO_BROWSER=1`),
  and serves. It sets the serving environment from the config; other `LIMES_*` settings still
  apply.
- `limes-console serve` (and the default with no command) is the environment-driven mode the
  containers and Kubernetes use: `LIMES_CONSOLE_TOKEN` is required;
  `LIMES_CONSOLE_TOKEN_USER` (default `operator`) labels the operator; and the
  `LIMES_LAUNCHER*`, quota, retention and audit variables configure it. Removed
  authentication-mode variables are ignored.

Every flag and error is documented in [docs/local-first.md](../docs/local-first.md). The
command contract is the help text in `console/src/cli.mbt`.

## Hard contract (must not drift)

- HTTP routes, JSON field names, error shapes, status codes; `/api/health` and the static page
  shell are public; every other `/api/*` path authenticates before 404; static paths cannot
  escape `LIMES_UI_DIST`.
- `LIMES_*` variables, defaults and error text; the single shared bearer token
  (`LIMES_CONSOLE_TOKEN`) and operator label (`LIMES_CONSOLE_TOKEN_USER`, default
  `operator`); quotas, retention, audit and launcher variables; removed
  authentication-mode variables are ignored.
- Session files: `meta.json`, `memory/transcript.json`, `human/inbox.jsonl`,
  `log/tasks/index.jsonl`, `exec.jsonl`, `host.pid`/`.lock`;
  `launches.jsonl`, `console-audit.jsonl`, `usage.jsonl`.
- Security: the provider key never enters argv, the agent environment or logs; `serve` never
  prints the environment token, while `start` prints its freshly generated token exactly once
  and no token is written to disk; only the allow-listed files are written; soft stop checks
  the pid and sends SIGUSR1; token comparisons are constant-time. Owner fields are attribution
  for the operator: there is no per-user visibility filter and no administrator-only gate, so
  every session under the home is visible to the token holder.
- `SessionHandle.backend` and `launches.jsonl.backend` stay `local` or `k8s`;
  `LIMES_LAUNCHER=kiri|docker` is a local runtime profile.
- `scripts/check-console-security.sh` enforces the module boundaries: only
  `console/launcher` and `console/src` name a provider key or spawn a process; writes are
  allow-listed per module; MoonBack is imported only by `console/server`.

## Decisions

- **Home and config are separate.** The home is `$LIMES_HOME` else `~/.limes`
  (`%USERPROFILE%\.limes` on Windows) for the host, CLI, Rust session crate and MoonBit
  console. `config.json`/`provider.key` live in the platform config dir instead, so the home
  mounted read-only into a launched agent never exposes the key directory.
- **Single-operator authentication**: `LIMES_CONSOLE_TOKEN` is a shared bearer token;
  `LIMES_CONSOLE_TOKEN_USER` (default `operator`) labels the operator on owner and audit
  fields. Token comparison is constant-time. There are no per-user identities, alternate
  authentication modes, or administrator-only endpoints; owner fields on launch records,
  console audit rows and the gateway ledger are attribution (and quota input), not access
  control. Records the console creates carry the operator label; sessions started by the CLI
  or another console may be ownerless (null).
- **One MoonBack contact point**: only `console/server` imports `moonbitlang/moonback`; token
  and config, launcher and session logic stay framework-free and testable without a socket.
- **Two session readers**: Rust `limes-session` serves the CLI and `limes watch`; MoonBit
  `console/session` serves the console. The golden harness and shared fixtures pin observable
  parity; unifying the CLI and console on one reader is future work.
- **One environment parser**: `console/core` parses all `LIMES_*` variables, including the
  launcher aliases and the runtime/user/SELinux/pull knobs; the launcher receives a mapped
  settings value rather than reading env itself.
- **Local-first setup/start**: `setup` writes `config.json` + `0600` `provider.key` outside
  `$LIMES_HOME`, probes the runtime/image and discovers the UI; `start` generates and prints
  the console token once, never persists it, and opens the base URL (never a token URL);
  `serve` stays the env-driven container/K8s mode. Kubernetes is not configured by
  `setup`/`start`.
- **Runtime profiles**: Kiri is primary, Docker the fallback, Podman supported; Kiri is
  root-equivalent and its profile omits `--user` until that flag is verified, so Kiri-launched
  agents are treated as downweighted.

## MoonBack findings (0.9.0)

These were verified against a real server over loopback, not just from the documentation. They
are historical notes from the port, when the Rust/Axum console still defined the contract; the
MoonBit adapter owns the current behaviour, and the golden transcripts pin the contract.

- **Middleware runs on unmatched paths.** `App::dispatch_request` picks
  `default_handler` when no route matches and wraps that with the app
  middleware chain, so "authenticate every `/api/*` before 404" is enforceable
  at the app level.
- **Wrong methods are not 405.** The router returns `None` for a known path
  with an unmatched method, which reaches the default 404. A route-guard
  middleware (after auth) restores the 405/Allow semantics the original Axum console
  exposed; the golden transcripts pin the exact headers and ordering.
- **Catch-all is `/*name` and is method-specific.** The server does not route
  `POST` to a catch-all; the guard handles non-GET shell requests.
- **Request bodies are buffered by default.** `req.body.text()/json()/binary()`
  read everything. The console uses `req.body.reader(no_buffer=true)` with a
  2 MiB raw bound (Axum's default) and then the field limits: `text` and
  `task` at 64 KiB, so the JSON envelope around an exactly-64 KiB string is
  accepted and 65537 bytes is 413, matching the original contract.
- **Port 0 works**, and `server.local_addr()` reports the chosen port. Startup
  lines are written and flushed explicitly so a container log sees the address
  before shutdown.
- **Graceful shutdown works**, but the installed MoonBit toolchain's global
  cancellation-signal handler did not deliver `SIGTERM` reliably on Linux
  (the process exited 143). `console/src/shutdown.c` is a tiny native shim
  that records SIGINT/SIGTERM and lets the MoonBit watcher cancel the serving
  task group; MoonBack then drains connections. The runtime signal handler is
  disabled for this process. Windows uses `SetConsoleCtrlHandler` in the same
  shim.
- **MoonBack's unstable static middleware was only the Phase 0 shortcut.** It
  percent-decodes and rejects traversal, but its 404/redirect/header details
  differ from Axum. The production adapter owns the resolver that matches the
  contract pinned by the golden transcripts.

## Known gaps / limits

- **No real Kiri, Docker, Podman or kubectl ran in this environment.** Runtime probes, image
  inspect/pull, argv, labels, rollback, stop and UI discovery are covered by pure tests and
  fake-runtime scripts; real Kiri 0.3.3 / Docker 27.5.1 / Podman / Kubernetes smoke must run
  on the target machine. Kiri's CLI is assumed Docker-compatible, and its `--user` support is
  unverified (the profile omits it). Kiri is root-equivalent.
- **`setup`/`start` are new and only offline-tested.** Parsing, path containment, key
  selection, config/key permissions, token generation and browser command selection have
  tests; an end-to-end run against a real runtime and a desktop browser has not been done here.
  K8s stays the env-driven `serve` path.
- **Windows native and `.cmd`/`.bat` handling are implemented but not exercised** on this
  Linux host. The Windows path, `%APPDATA%`/`%USERPROFILE%`, browser and console-control
  branches are tested purely where possible; POSIX `0600`/`0700` modes are not enforced by
  the Windows branch.
- **Provider-key/user mapping on rootless Podman (`keep-id`) and non-1000 hosts is not
  proven.** Docker/Kiri run the agent as `LIMES_LAUNCHER_USER` (default `1000:1000`);
  Podman adds `--userns=keep-id`. The home, session state and human mounts must agree with
  the mapped uid.
- **The black-box contract harness runs in golden mode.** 39 cases with fake runtimes compare
  the MoonBit binary against `console/tests/golden/`; CI and release run it alongside the
  loopback smoke, but neither is in `just check`. Runtime-protocol differences are advisory
  unless `--strict-runtime-protocol`; Unix-only cases skip on non-POSIX. Oracle modes remain
  for intentional contract changes with an externally supplied Rust console binary.
- **Installers and signed binaries are out of scope.** The console is built from source or
  shipped as a container image; no host installer or signed binary is produced.

See [docs/limitations.md](../docs/limitations.md) for the tree-wide list, and
[docs/local-first.md](../docs/local-first.md) for the operator-facing version.
