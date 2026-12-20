# Roadmap

Done, in the order it happened: one entry per tagged release, saying what changed the shape of
the project and linking the document that argues it. The prototypes before the first tag are not
in here; [ADR 0001](adr/0001-kernel-boundary.md) and [ADR 0002](adr/0002-rust-host.md) record what
they settled. Then what is actually next, then what is refused on purpose.

## v0.6.0 — one runtime, and async imports

The POSIX shell driver was removed: `limes` is the only runtime, one session per process, and
`sessions`/`show`/`ship`/`adopt`/`kernel`/`doctor` moved into it, including moving a session
between nodes with per-file hashes. The agent's WIT imports became `async func` served by one
tokio runtime, so a turn no longer blocks the host (two 1 s commands: 2.02 s → 1.01 s —
[async WIT](async-architecture.md)), and `execute-many` lets the model batch independent commands
in one reply. Background commands got the lifecycle they still have: the model holds a handle and
the host owns the process. A deadline now kills the command's whole **process group** (SIGTERM,
250 ms grace, SIGKILL), so a timed-out `make -j` cannot keep writing after the model was told it
stopped.

## v0.7.0 — the person can talk back

A person could start a session but not answer one. `control` added the human channel, the
transcript learned `[human] ...`, and a session reads its inbox at a turn boundary. The `meter`
gave the model the cost number Freehand's paper says it has, and a cleared transcript is honoured
instead of echoing stale context. Sub-agents arrived opt-in with a workdir each and one registry
per session — off in the environment, on by a flag, because an inherited variable must not start a
second model loop. **Process ownership** landed here: the host became a child subreaper and
sweeps anything reporting it as parent but belonging to no command, so a `setsid` escapee is killed
and reaped instead of leaking.

## v0.8.0 — the key leaves the sandbox

A measurement ended the "the container is enough" assumption: the model could read
`ORBIT_API_KEY` from its own `env` — and after the variable was dropped, from `/proc`. The key
moved to a gateway sidecar that shares only the network namespace, so the container is a trust
boundary again ([ADR 0003](adr/0003-isolation-gateway.md)).

**One task lifecycle** now serves background commands and sub-agents — spawn, poll, wait, cancel —
created on first use rather than with the session, and a stale signal no longer outlives its
process. The four-harness benchmark comparison landed too, which is where the polling tax this
harness pays got named ([benchmarks](benchmarks.md)).

## v0.9.0 — the gateway in MoonBit, and an image you can pull

The credential gateway was rewritten in MoonBit, because the language boundary is a trust
boundary. The first tag published an image to ghcr.io with provenance; Compose and a Kubernetes
Pod became the two deployment files; and the security posture became a written stack rather than a
feature list ([ADR 0005](adr/0005-security-posture.md)). A task's outcome started being appended to
`log/tasks/index.jsonl` as it happens and replayed on resume, so a restart turns "unknown task"
into "exited 0 at log/tasks/3.out" instead of leaving a crashed sub-agent saying "running".

## v0.9.1 — MIT, with the Apache copy the vendored runtime needs

The project was MIT; the vendored MoonBit async runtime is Apache-2.0, so its licence and
per-file headers ship beside it rather than being absorbed.

## v0.10.0 — one reader, and the forgery hole closed

`limes-session` became the one crate that reads a session layout, for the terminal and the
console that was coming. The security work is the important part: a model could speak in a
person's voice (`echo '{"pwned":1}' >> "$ORBIT_INBOX"`), so the inbox variables were stripped from
the command environment, the human directory became a read-only mount with one owner, and session
state moved off the workspace volume. The skills catalog and the gateway ledger started here; a
luna spike proved a browser UI could render and react in a real DOM.

## v0.11.0 — the control plane ships

The console: a JSON API that lists, reads, messages and stops sessions and cannot be talked into
spending money, with a `Launcher` for `local` (podman/docker), `k8s`, and `none` so a read-only
deployment still works ([ADR 0006](adr/0006-console-control-plane.md)). A multi-user identity
layer (alternate authentication modes and per-owner access control) shipped in this release; it
was removed on 2026-12-16 — the console is single-operator now, with one shared bearer token,
an operator label, owner attribution and quotas
([ADR 0011](adr/0011-single-operator-console.md)). MCP tools through the gateway, so the client
holds no credential.
The hash-chained ledger with an independent verifier (`verify`/`summary`/`spend`/`export`/`seal`),
and the disposable workspace: `--ephemeral` copies the tree in and returns `workspace.diff`,
`--apply` carries edits back, and only a person can pass it.

## v0.11.1 — a launched session keeps the manifest's properties

A session the console launched kept the hardened container's properties only by coincidence. The
launcher now builds the same mounts and environment the manifests do, so a launched session is not
a weaker session.

## v0.11.2 — the numbers are gated on the chain

`summary`/`spend`/`export` used to report numbers from a tampered ledger with exit 0. They now
refuse to (`--allow-broken` looks anyway), and a gateway call whose line cannot be written is a
500 with the setting named, not a silent 200.

## v0.12.0 — what actually ran

The transcript is the model's memory and `meta.json` is the outcome, so "which commands ran on
this machine?" had no answer but the model's own word. The host now appends one hash-chained line
per command to `<session>/exec.jsonl`, and the same verifier checks it, so an edit breaks at the
line it happened. It is the host's word, not a proof against the model: the file is in a
directory the model can write, and the limitation is written down rather than papered over
([audit](audit.md), [limitations](limitations.md)).

## v0.13.0 — the terminal door

`limes watch` / `say` / `stop`: what the full-screen TUI did, without the full-screen
application, so a machine with no service still has a way in and the same three actions compose
in a pipeline. One function now decides where a person's message goes — the console and the
terminal used to write different files, so a message sent to a console-launched session landed
in a file the host never reads while the terminal said it was delivered.

## v0.14.0 — the browser can start sessions, and the TUI is gone

`POST /api/sessions` and `DELETE /api/sessions/{id}` existed since the launcher landed, but only
curl could reach them. The page got a New-session form and a two-click Delete, and shows the
API's refusals verbatim — a read-only deployment answers 501 and the page says so in the
console's own words. The TUI was deleted in the same release: its reason to exist was being the
only interface, and the browser took one half while `watch`/`say`/`stop` took the other. The
wire test (98 assertions in jsdom) runs in CI.

## v0.15.0 — the command gets its own namespace, and a toolbox

Each command now runs in its own user+PID namespace (`busybox unshare`, +1.38 ms measured), so a
broad `pkill -f` cannot signal `limes` and `ps` shows only that command. A host that forbids
nested namespaces degrades to the shared namespace rather than failing, and `limes doctor` says
which mode is active ([ADR 0004](adr/0004-execution-boundary.md), revision). A separate toolbox
image — the shipped runtime plus jj 0.48.0, deliberately without git or a remote — gives a session
local history without adding tools to the image that ships
([ADR 0007](adr/0007-tools-and-verification.md)). The project licence moved to Apache-2.0, with a
`NOTICE` that carries what is bundled.

## v0.16.0 — the harness is a choice, and the budget is the tree's

The loop became a library and a harness became a policy component over it (`kernel/loop/`,
with `minimal` and `plan` shipping), so the operator loads a named set (`LIMES_HARNESSES`) and
the **model** picks one when it delegates: `work.spawn(kind=agent)` must name a harness, an
unknown or missing name is a refused turn, and a shell task may not name one. Choosing a loop
cannot buy a capability — every harness is loaded with the same linker and the same typed
imports ([ADR 0008](adr/0008-harness-selection.md)). The choice is evidence, not a claim: the
session record carries `harness` plus the component digest, the task ledger names the harness of
every delegated task, `limes doctor` lists the set, and the console shows the loop on the
session and on each subtask.

The ceiling moved from the process to the tree: every agent under a session charges one counter
(`crates/host/src/budget.rs`), so a sub-agent can no longer spend a budget its parent already used, and
`state.usage().cost-micros` reports what the tree has spent. A resumed session keeps what earlier runs
spent. The same pass removed the provider credential variables from every command's environment.

The experiment this exists for ships as a runner (`bench/harness-arms.sh`: minimal, plan, and
model-chosen) and is honestly labelled unmeasured until it runs against a frontier model. Also
new: `AGENTS.md` as the map an agent reads first, and `scripts/check-docs.sh` in `just check` so
links, page indexing, ADR headers and the published check counts cannot rot silently.

## The contract regrouped: five imports (WIT 0.2.0)

Seven imports became five by pure regrouping: `work` (`executor` + `tasks`), `control`,
`memory`, `llm`, and `state` (`config` + `meter`). The package is `limes:agent@0.2.0`, so a
harness built for `0.1.0` must be rebuilt; the Freehand invariants are unchanged. See the
2026-12-14 update of [ADR 0002](adr/0002-rust-host.md). (The current package is `0.3.0`,
which keeps the five imports and adds the streaming and stop/hang shapes — see #5 below and
[ADR 0027](adr/0027-streaming-observations-implemented.md).)

## Reopened: the command runs in the agent's container, until a deployment opts in

ADR 0004 left the model's commands in the agent's own container and recorded four triggers for
reopening it, with the measured cost of a second sandbox (+96 ms through `podman exec`, +1–3 ms
for a socket design). Two triggers fired — real egress control and a microVM-class platform —
and [ADR 0009](adr/0009-execution-sandbox-split.md) decided the split: the executor becomes its
own boundary, described by the Tier the deployment reaches, and production is K3s with a
gVisor/Kata RuntimeClass.

The first implementation was in-repo: `crates/sandboxd` and `LIMES_SANDBOX=uds`, plus a Compose
profile and its own test suites. It was **removed on 2026-12-13** in favour of a provider —
OpenSandbox behind a thin `SandboxProvider`/`SandboxSession` SPI — because remote isolation,
lifecycle and process supervision are a product's job, not this runtime's. `LIMES_SANDBOX` is
`local|auto|opensandbox`; the local lightweight form is bubblewrap
(`LIMES_LOCAL_SANDBOX=none|auto|bwrap`). The default is still `local`/`none`, and the provider
path is mock-tested only: gates G1–G3 in ADR 0009 are open, so no Tier claim outruns them.
**On 2026-12-20 the real OpenSandbox integration was deferred**: the provider SPI, the
OpenSandbox client and its mock tests stay in the tree, while the active execution-sandbox
work is the local sandbox and the Wasm sandbox.
The **consumer path** (2026-12-19) keeps the container pair on Kiri/Docker/Podman without
K3s, narrows the shell with `bwrap` inside the agent container, and runs Wasm in a separate
`wasmtime` runtime container on the same network — its own container and network namespace,
not inside the agent container and not the agent's embedded engine; a standalone host
process is the no-container fallback; see [Wasm workloads](wasm-provider.md).

## What is next

The first three are the security stack of [ADR 0005](adr/0005-security-posture.md) in the order it
argues for: economic authority at the gateway, credential issuance, then visibility. The
runtime-side features follow them. After the 2026-12-20 priority change, the execution-sandbox
work is the **local sandbox** and the **Wasm sandbox**; real OpenSandbox integration is
deferred (its provider SPI, client and mock tests stay in the tree).

1. **What the gateway may refuse.** MCP routes now require the per-session capability token,
   but the model routes remain an unauthenticated loopback server in the agent's network
   namespace, so a command can still spend through them outside the host's tree budget (the
   ledger records it). An authenticated channel is hard when both share a uid; a
   gateway-side spend ceiling is the cheap backstop. Decide before calling the economics done.
2. **Credential issuance, as a platform capability.** Short-lived, per-repository tokens
   (GitHub App installation tokens, OIDC → STS) are what makes "no long-lived key in the
   workspace" true by construction. The runtime should not grow an issuer: it should accept what
   a platform mints. Model-provider keys cannot be made ephemeral — see ADR 0005 — which is why
   the gateway/console lease stays the answer for that one (console management landed in
   ADR 0016).
3. **A record that is evidence, not just a record.** `exec.jsonl` exists and is chained, but it
   lives where the model can write, so "who can prove what happened" still ends at the gateway.
   Making the host's record tamper-evident needs a witness outside the sandbox — a signing
   route, an append-only sink, or ADR 0004's second execution boundary.
4. **Command egress control.** The credential is out of the sandbox but the network is not, and
   `unshare -n` is denied inside the container (measured). ADR 0009 kept egress **open by
   default** and moved the question to the provider; with OpenSandbox real integration deferred,
   the same question belongs to the local and Wasm sandbox work. On Kubernetes there is a
   cheaper first step: the session Pod has unrestricted egress by default and no NetworkPolicy
   is applied, so it can reach cluster services and, on a cloud, the node metadata service.
   `deploy/networkpolicy.yaml` is the opt-in first step now — a Pod-level step a person
   applies — but enforcement is the CNI's (`kind`'s default does not enforce one) and it is
   untested on a cluster that enforces one.
5. **Local sandbox as the default isolation story.** `LIMES_LOCAL_SANDBOX=auto` already picks
   bubblewrap when the host probes it usable and otherwise degrades, and commands already run
   in their own user/PID namespace where the host allows it; `tests/local_sandbox_tests.sh`
   covers the mount view, `share`/`isolate` network, deadline kill and `limes stop`. What is
   still open: (a) decide whether `auto` (rather than today's `none`) becomes the default once
   it is proven on the target runtimes — Docker/Kiri, where nested user namespaces and
   `--unshare-pid` proc mounts are often denied; (b) prove the bwrap + per-command namespace
   combination on a real Docker/Kiri host, not only in this dev container; (c) the limits that
   stay: no seccomp filter, no cgroup CPU/memory/PID limit, `LIMES_LOCAL_SANDBOX_NET=share`
   keeps the gateway reachable while `isolate` cuts egress and the gateway together; (d) keep
   `limes doctor` reporting what is actually in force. Egress (item 4) and these gaps are the
   work; the container remains the real boundary.
6. **Wasm sandbox in the provider (P0 → P1 → P2).** The provider is OCI/command-only today.
   The first delivery is **P1 Wasm-in-OCI**: a sandbox image that carries `wasmtime`; a module
   arrives by volume/URL and the model invokes it through `work.execute` (no WIT change, gate
   W1). **P0** is the provider-layer artifact model (`WorkloadArtifact::{OciImage, WasmModule}`,
   capability flags). **P2** is a native `WasmSandbox`: a separate `Engine`/`Store`/`Linker`
   (WASI-only, never the agent's five imports), `run_module -> {stdout, stderr, exit,
   fuel_used}`, epoch cancellation, preopen allowlist, digest pin and a module cache (gates
   W2–W4; a `workload` variant on `work` only if the model must invoke it directly — still
   five imports). P3 K8s RuntimeClass only if that deployment is wanted; P4 is the supply chain.
   Nothing is implemented yet; design and gates are in [Wasm workloads](wasm-provider.md). The
   runtime is `wasmtime` (two instantiations: embedded for the loop, separate for
   tools/workloads); the consumer route is the Kiri/Docker container pair + `bwrap` + that
   separate runtime in its own container (standalone host process only as the no-container
   fallback), with cloud portability through the same artifact/manifest. The pinned wasmtime
   (51.0.2, 2026-12-20; upstream 52 is at release-candidate) is a standing upgrade/security
   task — a bump needs component rebuilds and the full gates.
7. **Tool plane: v1 shipped; the typed capability is the next contract step.** Distinct from
   Wasm workloads: the tool plane runs Wasm **tools** through the existing MCP path, and it is
   shipped end to end — `limes-forge` (`build`/`test`/`inspect`, manifest schema, source and
   Wasm digests), `limes-toolhost` (digest verification, manifest permissions translated to a
   deny-by-default `moonrun` policy, timeout, 1 MiB output cap, cleared environment,
   idempotency store, multi-artifact stdio + loopback HTTP MCP), the `limes-mcp -> gateway ->
   toolhost` bridge, console registry metadata/allowlist + `GET /api/tools` + UI, the
   `create-tool` skill, and `tests/tool_artifact_tests.sh` in `just check`
   ([ADR 0017](adr/0017-tool-artifacts-and-toolhost.md), [ADR 0018](adr/0018-toolhost-lifecycle.md)).
   What is still open: (a) the typed `tools` WIT import (a **sixth** import; full harness
   rebuild and import audit) — until it lands, a tool-first session uses the constrained
   `limes-mcp` bridge with shell off; (b) operator packaging — toolhost and forge are not in
   the runtime images and there is no toolhost container image yet, so the operator builds
   them and needs `moonrun`; (c) OCI publication/signing was deliberately out of scope for v1
   (artifacts are distributed by digest through the operator MCP registry); (d) wider
   real-world artifacts beyond the offline fixtures.
8. **Streaming, richer stops and a live tail — implemented (WIT 0.3.0).**
   Stage C shipped on 2026-12-20: `limes:agent@0.3.0` adds `execute-stream` over an
   `exec-event` stream (`chunk` / `finished` / `failed`), gives `execute-until` a pattern list
   and a `hang_s` silent-command window, and the guest loop reads chunks and can drop the
   stream to stop the command. The host streams across the local, mock and OpenSandbox
   backends (the OpenSandbox path stays mock-tested while its real integration is deferred); a
   streaming command's `exec.jsonl`/journal rows and `last-command.txt` are the same as before
   ([ADR 0027](adr/0027-streaming-observations-implemented.md)). The two cheap wins that did
   not need their own WIT bump landed with it: multiple host-side patterns plus hang detection,
   and a live `<session>/log/live-command.txt` that `limes watch` tails while the command runs
   (the final timeline row still repeats the output). What the capability changes is *who
   decides* mid-command (guest/harness stateful policy vs one host substring): the model still
   runs only at turn boundaries, so it receives output at the end of the turn. Still open: a
   console live view and `error-context`, which the MoonBit generator still cannot handle.
9. **A real browser in CI.** The wire test proves the DOM and the requests against jsdom; it does
   not prove rendering, layout or focus. A Playwright job is the missing half, and it belongs in
   CI because the development container has no `libglib`/`nss`.
10. **Keep the image job honest.** It is manual/`v*`-only by design and it now runs on a tag —
    green on `v0.15.0` (musl build, `version`, `doctor`, an offline session, and the gateway
    refusing to start without a credential). The next tags should keep paying that cost so the
    path cannot rot.

## Loops: implemented and next

The work here is loops, not a new runtime. Whole-task delegation and four profile harnesses
are implemented as experimental, opt-in code; the selector and consensus are the next designs.

**Implemented (experimental).**

1. **Delegate the root task.** With sub-agents enabled and more than one loop offered,
   `minimal`'s prompt tells the model it may hand the whole task to another offered loop —
   spawn an agent task with the entire task as its spec, wait, and return the child's summary.
   The human's set is unchanged, the host still routes nothing, and `--allow-subagents` still
   gates the second model loop. The root stays on its launch component and its record still
   says `minimal`; the child's record carries the chosen harness. Nothing is hot-swapped.
   [ADR 0008](adr/0008-harness-selection.md) records the decision and its boundary.
2. **`code`, `verify`, `research` and `code-moonbit` profiles.** Four components over the
   same shared loop and the same five imports, no WASI, built by `just kernel`; the
   `limes:dev` image carries all four and a run names them with `LIMES_HARNESSES`. `code`
   acts by writing and running code, `verify` drafts and checks with real commands and tests,
   `research` scopes, gathers, reads and cites, and `code-moonbit` edits and checks MoonBit.
   `code` and `verify` still need a toolchain-carrying image and a writable workspace;
   `code-moonbit` has a dedicated Debian + MoonBit image (`just image-code-moonbit`) and a
   runtime check/install fallback; `research` still has no typed embedding or retrieval
   import. None has passed
   the bench gate.

**Next.**

3. **The selector.** A loop that chooses a loop when the model declines is a fallback, not the
   mechanism. It is not implemented, and it is conditional on the model declining often enough
   that a fallback pays for its own loop.
4. **Consensus.** Two loops agreeing means two model loops per turn; it is deferred until the
   single-loop arms show a gap that agreement closes, which no measurement shows today.

**The bench gate.** No new loop ships on a design argument. It enters as its own arm in
`bench/harness-arms.sh`, over the same tasks and model, and ships only if it beats `minimal` on
success, or matches it at lower cost, at the pre-registered bar for that task set; otherwise it
stays a branch and [limitations](limitations.md) says so. Having code in the tree is not
passing the gate: `code`, `verify`, `research` and `code-moonbit` remain opt-in experiments until their arms
run, and the selector is conditional on the same measurement.

## Deliberately not built

- **An approval step inside the loop.** It would make the harness decide, which is the one thing
  Freehand's design refuses. The gate belongs in the environment: no credential, no route, a
  workspace that can be thrown away, deployment files reviewed by a person.
- **A scheduler.** One root session per process; one human task is one agent boundary
  (optionally plus a sandbox); several tasks are several deployments. The console's `Launcher`
  starts them; the runtime still does not schedule them.
- **A credential issuer in the runtime.** Minting tokens is a platform property; the runtime
  consumes what it is given.
- **A memory compactor.** The model owns its memory; deleting stale context is its decision.
- **A second execution boundary** is now a provider decision, not a new runtime subsystem:
  [ADR 0009](adr/0009-execution-sandbox-split.md) (OpenSandbox / optional bwrap), with
  [ADR 0004](adr/0004-execution-boundary.md) kept as the original trigger analysis.
