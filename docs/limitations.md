# Honest limitations

What is unsolved is stated here, not implied to be fixed. **Fixed in M0** means the fix and the
regression that pins it are in the tree (`tests/m0_regressions.sh`, wired into `just check`).
**Deferred** means a decision not to fix it yet, recorded in an ADR. When a fix is verified, the
item moves to what it still does not cover; it does not disappear.

The sandbox split ([ADR 0009](adr/0009-execution-sandbox-split.md)) is **provider-based since
the 2026-12-13 update**. M0's baseline defects have fixes and a regression suite in the tree
(`tests/m0_regressions.sh`, wired into `just check`), and a thin `SandboxProvider` SPI, an
OpenSandbox client and the local bubblewrap mode exist. The old in-repo `sandboxd`/UDS backend
was **removed** with its Compose profile, smoke script and tests: `LIMES_SANDBOX` is
`local|auto|opensandbox`, and `uds`/`tcp` are startup errors. **Real OpenSandbox integration
is deferred for now (2026-12-20)**: the client and its mock tests stay; the active execution
sandbox work is the local `bwrap` mode, and in-house Wasm workloads are deferred for a mature
open-source runtime (ADR 0028). What does not exist is a run
against a real provider runtime — no OpenSandbox server has been exercised from this tree, so
gates G1–G3 are open and the shipped default still runs the model's commands in the agent
container (`LIMES_SANDBOX=local`, Tier 0) with `LIMES_LOCAL_SANDBOX=none`. Items below that the
split would close say so, because a plan (and a mock-tested client) is not a property.

- **We pay for async ahead of the capability that needs it.** The shipped CLI runs one root
  session per process, so the async ABI's headline benefit — many instances on one bounded
  thread pool — is not used for concurrent root sessions. The instances that park on that
  pool are sub-agents, which is what it is there for: each sub-agent is another instance of
  the component in the same session tree; the other user is streaming guest-side policy over
  `execute-stream` (below). Meanwhile it costs ~41 KB of component, ~0.8 MB of host and a
  dependency on a feature whose support was labelled incomplete when it was adopted (it is
  Tier 1 in wasmtime 51; see the next bullet).
- **The async ABI is wasmtime's, and its support is Tier 1 but still moving.** Since
  wasmtime 48, `component-model-async` is a **default cargo feature**, so it no longer has to
  be named to get the bindings; the embedder still has to switch it on for the engine
  (`Config::wasm_component_model_async(true)`), which this host does. wasmtime 51.0.2 lists the
  async proposal as **Tier 1** (fuzzed); the old *"very incomplete"*
  caveat now attaches only to off-by-default extensions (`error-context`, more async options,
  async-stackful, threading, memory64, fixed-length lists). It is what this runtime is built on
  now, so that risk is carried: the ABI can still change under us, some host stream/future API
  gaps remain (no `close()` on producer/consumer traits, no cancel of a host-initiated future
  read, no graceful value for a cancelled host async call), and the default per-store fiber cap
  is 64 (`Store::set_max_fibers`).
- **Streaming command output is implemented, with limits.** `limes:agent@0.3.0` adds
  `execute-stream` (chunks plus one terminal result), and `limes watch` tails
  `<session>/log/live-command.txt` while a foreground command runs
  ([ADR 0027](adr/0027-streaming-observations-implemented.md)). What it does **not** change:
  the model still sees output only at the end of the turn — the guest loop and harness react
  mid-command, not the model; an early-stop note built in the guest is assembled from the
  chunks it saw; the live log is best-effort display state (write errors are ignored, it can
  lag, and it is removed when the command ends), and `limes watch` repeats the final command
  row after tailing the output. `stop_on` patterns are literal substrings (at most 16, each at
  most 256 characters, first match in list order); `hang_s` is a no-output window, not a total
  runtime bound. OpenSandbox streaming, patterns and hang are mock-tested only — no real
  server has run them — and the provider's pre-registration stop race below still applies.
  The MoonBit generator still cannot handle `error-context` (`todo!()`), streams cannot
  combine with fixed-length lists, and each concurrent stream consumes fibers against the
  per-store default cap (`max_fibers`, 64). There is no console live view yet.
- **One container, one human task — until a deployment opts into a sandbox.** `limes` runs one
  root session; a session tree (sub-agents) lives in that process; several tasks are several
  deployments, never a built-in scheduler. The spend ceiling is the tree's; what stays per
  process is retries and the log/restart story. [ADR 0009](adr/0009-execution-sandbox-split.md)
  amends the unit to "one task, one session tree, one execution boundary": the agent
  container/Pod plus an optional sandbox container, Pod or provider sandbox. That is still a
  target the default does not use — today it is one container, with `local`/`none`; the
  provider form is mock-tested only (real OpenSandbox integration deferred), and the bwrap form
  is opt-in and still unproven on a real runtime.
- **Process ownership is enforced, and that changes one workflow.** The host declares itself
  a child subreaper and sweeps after every command: anything that reports the host as its
  parent but belongs to no command is killed and reaped. So a `setsid` escapee no longer
  survives its parent, and the sweep cascades through its children. The narrower boundary
  that remains: a process whose parent is *still alive* is not a stray yet, so it is only
  reclaimed once that parent exits (which the group kill guarantees) or at session end. A
  per-command cgroup or PID namespace would close even that, at a cost rootless deployment
  does not justify here.
- **The model's commands no longer share the host's PID namespace, when the host allows it.**
  Each command runs in its own user+PID namespace (`busybox unshare`, measured +1.38 ms per
  command), so a broad `pkill -f` can no longer signal `limes` itself — the incident that
  once killed a benchmark run. Inside the namespace `id` reports `nobody` (the uid is
  unmapped there); file ownership is unchanged. A host that forbids nested namespaces (some
  Kubernetes policies, older kernels) degrades to the shared namespace and `limes doctor`
  says so. What this does **not** separate is the filesystem (same uid, same session
  directory) and the network; those still need a second sandbox —
  [ADR 0004](adr/0004-execution-boundary.md) has the cost of the split, and
  [ADR 0009](adr/0009-execution-sandbox-split.md) is the decision to do it (provider-based;
  gates G1–G3 open, so no deployment has passed it yet).
- **The local bwrap mode is defense in depth, not a boundary.** `LIMES_LOCAL_SANDBOX=none`
  (the default, kept so an existing run behaves as before) wraps commands the old way;
  `auto` (recommended) uses bubblewrap when it probes usable and otherwise degrades to the
  old wrapper instead of failing; `bwrap` asks for it explicitly. When active, each command
  gets a minimal mount view — the toolchain read-only, the workdir and `<session>/memory`
  writable, the session root, `meta.json`, `exec.jsonl` and the human's directory not
  mounted — so a command can no longer read the session's metadata or rewrite its record.
  What it does **not** do: it is still a process on the same kernel (a kernel bug is shared,
  and there is no seccomp filter and no cgroup CPU/memory/PID limit — `bwrap` has none, and
  `nsjail` is not shipped), and the network is either shared or gone.
  `LIMES_LOCAL_SANDBOX_NET=share` (the default) keeps the host network namespace, so egress
  works *and* the gateway on loopback stays reachable from a command; `isolate` creates a
  namespace with only `lo`, which cuts egress and the gateway together — bwrap alone cannot
  keep one and drop the other without an egress proxy, which is out of scope. Nested
  user namespaces and a `--unshare-pid` proc mount are often denied inside a container: the
  host probes them, omits what fails, and `limes doctor` reports what is actually in force
  instead of pretending the namespace exists. `LIMES_BWRAP` names the binary (the agent image
  installs Alpine's `bubblewrap`, about 72 KB; no nsjail), and each unsupported shape is a PoC
  for the target platform. Production isolation remains the remote sandbox/provider boundary
  ([ADR 0009](adr/0009-execution-sandbox-split.md)).
- **Shell backgrounding is not a lifecycle.** `nohup cmd &` inside a command has no owner, so
  the next sweep takes it. That is deliberate — the `task` action is the managed way to keep
  work running, with a handle, a log and a deadline — but it means a model that backgrounds
  work with `&` will find it gone.
- **`limes` is 13.0 MB of Rust** (static musl), the gateway is ~1.7 MB of MoonBit per artifact
  (dynamic: musl in the image, glibc on the host; it dlopens `libssl.so.3` for TLS, and the
  image installs `libssl3`), and each component is about 200 KB because it ships MoonBit's
  async runtime. The host is the price of embedding wasmtime.
- **The transcript is rewritten wholesale every turn.** Fine at these sizes; a very long
  session would want a log-structured format.
- **Retries are one process's, not a tree's.** A rate limit or a 5xx is retried with backoff,
  honouring `Retry-After` and capped at 60 s (`LIMES_LLM_RETRIES`, default 3), but each process
  retries on its own: there is no tree-wide retry budget. The **spend** ceiling, unlike this,
  is shared by the tree ([budget](../crates/host/src/budget.rs)) — the two are separate mechanisms.
- **The human's side is read-only to the session, and that is the wall.** Every command used
  to inherit `$ORBIT_INBOX`, the absolute path of the human's write surface, so
  `echo '{"pwned":1}' >> "$ORBIT_INBOX"` appended a line the host drained back as
  `[human] ...`: the model speaking in a person's voice. Three things changed: the variable is
  gone from the command environment (only `$LIMES_TRANSCRIPT` and `$LIMES_SESSION_DIR` remain,
  and both inbox names are stripped even when the deployment exports them), the host reads
  `<session>/human/inbox.jsonl` or `$LIMES_HUMAN_DIR/inbox.jsonl`, and the shipped manifests
  mount that directory **read-only** into the agent container. So a model that guesses the path
  still cannot write it. Every path sets it: both manifests, `deploy/container/run.sh` (one directory
  per session under `$STATE_DIR/human/<session>`), and both launchers (a per-session directory
  mounted at `/human:ro`). What remains: a deployment that starts the runtime by hand with no
  `LIMES_HUMAN_DIR` falls back to the session directory, where the model can write — the
  binary alone cannot tell a careful deployment from a careless one.

- **A burst of human messages could lose lines.** *Fixed in M0; regression: `tests/m0_regressions.sh`.* Before M0, the host
  advanced its read offset past every complete line in `inbox.jsonl` while `control.recv`
  returned only the first, so the others were consumed and never shown: one person typing
  three lines before a turn could lose two. The M0 fix consumes exactly one line per delivery
  and keeps the rest; the regression seeds three lines and requires all three, in order.
- **Human messages are delivered at least once across a resume.** The host records each
  delivery as a `human.message` journal fact and restores the inbox offset only from a
  verified checkpoint: a message that reached the transcript before the last verified
  checkpoint is not delivered again, while a message delivered after that checkpoint (or when
  the checkpoint is stale or absent, which falls back to byte 0) is delivered again on
  `--resume`. Delivery never drops a message to avoid a duplicate. Intake keys
  (`limes say --request-id`, `POST /api/sessions/{id}/messages` `request_id`) deduplicate
  sequential retries only; a line a person writes by hand into `inbox.jsonl` has no key and is
  never deduplicated.
- **A `done` on the last turn could discard the message it was answering.** *Fixed in M0; regression: `tests/m0_regressions.sh`.*
  When a human message was waiting at `done`, the loop took one more turn to answer it; with
  the turn budget already spent, that "one more turn" exited the loop and the run ended with
  `stopped after N turns`, losing the message and the summary. The M0 fix persists the message
  and returns the summary when no turn remains.
- **A background edit could be overwritten by the turn it raced.** *Fixed in M0; regression: `tests/m0_regressions.sh`.* The
  transcript was adopted at the top of a turn and after a command, but not after
  `llm.complete` returned, so an edit a background task made while the model call was in
  flight was overwritten by the next persist. The M0 fix adopts again after the model call,
  before every persist that follows it. The file still wins; that is the contract.
- **`stop` was a file a command could forge.** *Fixed in M0; regression: `tests/m0_regressions.sh`.* `limes stop` wrote
  `<session>/stop` and the run polled it; a command ran as the same uid in the same session
  directory, so it could write the same file and the host could not tell a model's stop from
  a person's. The M0 fix is a host-owned signal path (`host.pid` + `SIGUSR1`); writing a `stop`
  file must stop nothing, and `limes stop` must still stop a running command. ADR 0009 removes
  the writable path entirely once the session directory leaves the sandbox.
- **A command inherited too much of the deployment's environment.** *Fixed in M0; regression: `tests/m0_regressions.sh`.* The
  credential and the inbox were stripped, but `LIMES_LLM_PROXY`, `LIMES_API_BASE`,
  `LIMES_MODEL`, `LIMES_HOME` and `LIMES_AGENT_COMPONENT` were not, so a command could start a
  second `limes` session against the same endpoint — outside the tree budget — and point at
  the component. The M0 fix strips them. It is a mitigation: the binary is still in the image
  and the filesystem is still shared, so a command that knows an absolute path can still try.
  The structural fix is ADR 0009's separate image and network namespace, not an environment
  list.
- **Command output was uncapped and `stopped_early` was hardcoded.** *Fixed in M0; regression: `tests/m0_regressions.sh`.* Before
  M0, output was read to the end and placed in the reply (and the transcript), and exec results
  reported `stopped_early: false` regardless of what happened, so a hostile or careless command
  could swamp a session and nothing said it was cut. The M0 fix caps output (default 1 MiB,
  configurable), marks the cut in the text, and reports truncation truthfully.
- **Four sub-agents were four serial runs.** *Fixed in M0; regression: `tests/m0_regressions.sh`.* `MAX_SUBAGENTS` was queue depth:
  one driver thread awaited each sub-agent before starting the next. The M0 fix gives each
  queued job its own worker thread, bounded by the existing caps, so four 1 s sub-agents take
  about a second and a sub-agent waiting on the sandbox does not block its siblings.

- **The Wasm-tool loop is closed, with operator steps and these limits.** M1 shipped
  2026-12-20 ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md),
  [mcp.md](mcp.md#the-tool-loop-closed)): the `limes:code-moonbit` builder image carries
  `limes-forge` + `limes-toolhost` + the MoonBit toolchain, `limes-toolhost:dev` is the
  toolhost service image, `limes-toolhost register` writes the console registry, the console
  hot-reloads registry edits, local MCP is wired through env (now inside the console
  container), and
  `tests/tool_loop_tests.sh` runs the end-to-end session in `just check`. What remains:
  - **Publishing is no longer only an operator action; capability grants are the boundary.**
    Phase 1 model-proposed tool sedimentation ([ADR 0033](adr/0033-model-proposed-tool-sedimentation.md),
    [mcp.md](mcp.md#model-proposed-tools-adr-0033-phase-1)) lets a model explicitly propose a
    tool via `limes_control`/`tool.propose`; the console validates it, empty-permission
    pure-compute tools auto-activate (session scope by default; `LIMES_TOOL_AUTO_GLOBAL=1`
    allows shared), and anything requesting a non-empty capability (the full manifest grammar:
    `fs.read`/`write`, `net.dns`/`connect`/`bind`, `env.from_host`/`required_from_host`,
    `env.set`, `process.spawn`, or any unknown key/subkey) stays pending until the operator
    grants the requested capabilities via `/api/tool-proposals` (grant/reject/revoke).
    The operator's action is a capability/safety decision, not a judgment that the abstraction
    is worth keeping. The model cannot self-grant, widen scope, edit grants/rows or the
    operator registry, reject/revoke, or start a toolhost; there is no automatic capture of
    successful commands, no capability-gap counter and no implicit `reusable` flag. Manual
    `limes-toolhost register`/registry publishing remains for external MCP servers and
    manually served artifacts; `limes_control` and `limes_tool_*` are reserved names.
  - **The model-proposed path has Phase 1 limits.** No auto-deopt, shell fallback/executor
    routing or workspace tools; no capability-grammar v2, partial narrowing or effective
    manifests; no `value_ref`/secret broker; no multi-node; no OCI signing/marketplace; no tool
    version upgrade/rollback beyond one row per `(name, version)` and one live name; no
    automatic tool use, recommendation, prompt injection or usage claims. The operator
    **Proposals** view (v0.19.1) is the only UI for proposals: it shows facts and offers
    grant/reject/revoke, with no quality judgment, ranking, auto-grant, edit form or bulk
    approval; the API remains the path for automation and there is no UI for the operator
    registry. **Freehand check:** the model decides whether an implementation is worth keeping,
    what to propose, which tools to call and whether to retry after a rejection; validation,
    quota/capability denials and `served:false` are facts, not hidden prompt policy; capability
    authority stays with the operator (grant/deny/revoke and auto scope); host records are
    host-owned and the model sees only its per-session catalog and tool results; there is no
    automatic capture, capability-gap counter, `reusable` flag, host-side auto-proposal,
    per-command approval or host rewrite of the model's artifact. See
    [ADR 0033 §Freehand check](adr/0033-model-proposed-tool-sedimentation.md#freehand-check).
    Proposal quotas are 200 live (pending+active) and 64 pending; manifest ≤ 256 KiB,
    Wasm 1 B–32 MiB; reject/revoke keep the DB rows (and candidate artifact) as facts, while
    revoke removes the active directory. There is no automated pruning of tool rows, candidate
    artifacts or `control_events`. `GET /api/tools` stays the operator-registry view; DB tools
    are only via `/api/tool-proposals`.
  - **Serving is an operator pre-provision, not per-tool work.** The operator runs the
    toolhost **once** with `limes-toolhost serve --tools-dir <home>/tools/active`, mounting
    the active directory read-only (local network or K8s `limes-console-state` PVC, single-node
    Phase 1); the console materializes/replaces/removes active directories and rewrites
    catalogs, and the toolhost scans per request; `POST /mcp/<name>` serves that one tool (a
    wrong `params.name` is JSON-RPC -32602; an unknown `/mcp/<name>` is HTTP 404), while
    `/mcp` serves all currently valid tools for debug/compat. Invalid/duplicate entries are
    skipped with a warning. It has no DB, compiler or key and never reads
    `console.db`; it must stay on the private network because it executes artifacts. If
    `LIMES_TOOLHOST_URL` is unset, active DB tools stay recorded/granted but `served:false`,
    are not listed/callable, and a gateway lease for them is HTTP 403. `limes_control` appears
    with `LIMES_TOOL_PROPOSALS` on plus `LIMES_LAUNCHER_MCP_INTERNAL_URL`; the gateway lease
    that calls it needs `LIMES_MCP_INTERNAL_TOKEN`, and a lease with proposals off or self URL
    unset is HTTP 403 with the matching disabled/not-configured fact. A toolhost outage is an
    MCP upstream error, not a session failure, and there is no health reconciliation; the
    toolhost image is built locally (`just image-toolhost`), not published to GHCR in Phase 1.
    One artifact per manual server entry; one process may serve several artifacts, and
    directory mode serves the whole active set.
  - **The builder is `limes:code-moonbit` only.** `limes:dev` has no `limes-forge` and no
    MoonBit toolchain; a session builds only where the builder image is the agent environment.
    Neither `limes:code-moonbit` nor the toolhost image is published by `release.yml`; `just`
    builds them locally and the CI packaging job builds and smokes them, but there is no GHCR
    tag for either, so a deployment must build or pull them out of band.
  - **The `forge` grant is best-effort, not a boundary.** With `LIMES_ALLOW_FORGE=0` the host
    refuses a command whose first token is `limes-forge` (basename match); it does not scan
    the whole command or remove the binary. The builder image is the real gate: a
    shell-enabled session in it can build regardless of the grant. `LIMES_ALLOW_SHELL=0` plus
    the constrained `limes-mcp` bridge is what actually keeps a tool-first session to one
    command shape.
  - **The bridge is the chosen call path, not a stopgap.** The typed `tools` sixth import was
    rejected ([ADR 0029](adr/0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)); the
    five imports stay final. Each call is one shell + CLI round trip, and it needs the gateway
    reachable from where the command runs — the current local/Compose/Kiri deployments share
    the agent's network namespace, while a structurally separated sandbox still needs the
    broker deferred below.
  - **Local MCP needs operator configuration.** On the containerized local console the
    registry file (`LIMES_MCP_CONFIG_FILE`) and secrets directory (`LIMES_MCP_SECRETS_DIR`) are
    mounted read-only into the console container at `/mcp/registry.json` and
    `/mcp/secrets`; `LIMES_LAUNCHER_MCP_INTERNAL_URL` is `http://limes-console:18991`
    on `limes-console-net` with `LIMES_MCP_INTERNAL_TOKEN`. The console UI has the
    **Proposals** view for model-proposed tools (sidebar; separate from the read-only Tools
    panel); there is no console UI for the operator registry. With the registry unset, operator/
    external servers are disabled; DB active tools still work if `LIMES_TOOLHOST_URL` is set,
    and `limes_control` still works if proposals are on and the self URL/token pair is set;
    with none of registry, toolhost URL and control server configured, MCP stays disabled and
    no catalogs are written. A missing or invalid registry at startup leaves operator servers
    disabled (with a warning) until a valid file is picked up by hot reload; a reserved
    `limes_control`/`limes_tool_*` name is rejected with a warning and the last good state
    stays. The launcher URL and internal token must **both** be set for provider leasing; the
    URL alone does not enable it. The console has no TLS, so a non-loopback listener must stay
    on a private network/firewall, and the registry/secrets must stay outside `LIMES_HOME`.
    The toolhost must be reachable as the gateway sees it: an operator container on
    `limes-console-net` at `http://limes-toolhost:19876/mcp` (manual) and
    `http://limes-toolhost:19876/mcp/<name>` (DB tools; bound `0.0.0.0` inside that private
    network, never published publicly); a host toolhost bound to `127.0.0.1` is not reachable
    from a gateway container.
  - **Registry edits hot-reload, but a bad edit is quiet.** The next MCP-touching request
    re-validates the file; an invalid edit keeps the last good state and leaves the catalog
    unchanged, so a typo does not disable working tools but is only visible in the console's
    warning/log, not as a new API state. The model-proposed path hot-reloads separately: DB
    tool activate/grant/reject/revoke writes the catalogs and active directory; the
    `--tools-dir` toolhost rescans per request. `LIMES_TOOLHOST_STATE` is needed if
    idempotency records must survive a toolhost restart.
  - **Not built:** a marketplace, OCI publication/signing
    ([ADR 0019](adr/0019-oci-artifact-distribution.md)), per-session toolhost sidecars, and
    MCP OAuth refresh custody / a stateful SSE client ([mcp.md](mcp.md#phase-2-what-is-deliberately-missing)).
- **Wasm workloads are not supported and are not being built in-house.** The provider executes
  OCI images and commands; there is no artifact model for Wasm modules, no `run_module`/WASI
  policy, no fuel/epoch and no module supply chain. **ADR 0028** defers the P0–P4 runtime in
  favour of adopting a mature open-source runtime when a concrete need appears; the security
  rule (never reuse the agent's five-import linker, separate process/container, WASI-only,
  digest/preopen/fuel) and the adoption checklist are in [Wasm workloads](wasm-provider.md).
  No Wasm-workload provider code exists. The agent loop and Wasm tools are separate layers
  and already ship. Wasm is a language/runtime boundary, not a kernel boundary: wasmtime (the
  chosen runtime; embedded for the loop, separate for tools) disclosed critical sandbox
  escapes in 2026 (CVE-2026-115889 / CVE-2026-115893). The tree pinned 48.0.11 until 2026-12-20; it now
  pins 51.0.2, which carries the 2026 GHSA fixes released in 51.0.1 and 51.0.2 (48.0.12 had
  backported the last three and was skipped). Upstream 52 is at release-candidate, so the
  standing upgrade/security task remains — a bump still means component rebuilds and the full
  gates — and a module that is not trusted still needs a separate process/container. If a
  Wasm workload runtime is adopted later (ADR 0028), the consumer path runs it in its own
  Kiri/Docker container (own network namespace, Kiri's networks/DNS/ports), but single-host
  container networks are NAT, not an egress firewall; egress policy is the cloud's
  NetworkPolicy/CNI or a proxy/firewall on one host. Kiri's shipped Wasm support is its plugin
  sandbox so far, not a general workload runtime.
- **The OpenSandbox provider is a client, and only a mock has ever answered it.**
  Real integration is deferred for now (2026-12-20); the client and its mock tests stay.
  `LIMES_SANDBOX=opensandbox` (or `auto`, which picks it only when `OPENSANDBOX_ENDPOINT` is
  set and otherwise stays `local`) creates one sandbox per session tree through an OpenSandbox
  lifecycle server, executes through the injected `execd` (foreground SSE, `stop_on` patterns,
  `hang_s` and `execute-stream` via `interrupt` and chunk forwarding, `execute-many`,
  background commands with a log cursor), and deletes the sandbox on session end; a configured
  but unreachable provider fails the run instead of silently falling back. What is still
  missing or unproven:
  - **A stop can miss a foreground command before it is registered.** The client registers a
    foreground execution id only after it parses the command's `init` event; a
    `cancel_session` that lands between sending `POST /command` and that moment finds nothing
    in flight and interrupts nothing (it still returns 0 and the command runs to its timeout).
    Any stop after the command has produced output is covered. The unit test waits for the
    client-side registration before cancelling.
  - **No real server has run.** Conformance is against an in-test mock; gates G1 (single host:
    create/exec/files/volumes/network) and G3 (K3s + agent-sandbox + gVisor/Kata + PVC) are
    open. A deployment must pin the server/execd image versions, set `OPENSANDBOX_*`, and run
    `scripts/opensandbox-poc.sh` plus `deploy/opensandbox/` on the target first. The lifecycle
    server is an extra control plane (FastAPI + SQLite + an API key): if it is down no new
    sandbox can be created, though `execd` in a running sandbox keeps executing.
  - **PVC/named-volume mode is written but unproven.** The client builds `pvc` volume requests
    (`OPENSANDBOX_WORKDIR_PVC` / `OPENSANDBOX_MEMORY_PVC` + `_SUBPATH`, legacy host paths still
    supported, `createIfNotExists=false` by owner default) and `deploy/opensandbox/` mounts the
    claims, but no real server or cluster has accepted one: until G1/G3 pass, treat workspace
    and `memory/` sharing as configuration that still needs its PoC.
  - **No task-log path contract.** A background command's output lives in `execd`; `Task.at`
    is an execd URL (`.../command/<id>/logs`), not a path a command can `cat`, and the WIT has
    no log-read call — the client's `task_logs` is host-side and not exposed to the model. So
    `tasks.spawn` gives a handle and a state, not readable output, in this mode. Phase A.
  - **Secure runtime is pass-through, not proof.** `OPENSANDBOX_SECURE_RUNTIME` is forwarded
    to the create request, and capability `isolation` is only what the operator named; whether
    a server accepts a per-sandbox gVisor/Kata override is unverified. Tier 3 remains G3, and
    a deployment must not infer it from a Kubernetes runtime alone.
  - **The profiles are static templates.** `deploy/opensandbox/` was validated syntactically,
    not run; rootless podman uid mapping (same-path host binds) and the provider's
    Kiri/Docker API compatibility need the target-machine PoC (the separate local Kiri 0.3.3
    console smoke did not exercise this profile). The OpenSandbox Compose profile shares a host
    root at the same absolute path and needs that path writable by uid 1000.

- **A disposable workspace is the default only where the console starts the session.** `run --ephemeral` copies
  the tree in and returns a diff, so `rm -rf` costs the copy. But the *source* is still mounted
  where the session can reach it by absolute path unless the deployment mounts it read-only,
  and a copy is a copy: a large tree pays the copy cost, and a session that ignores `$PWD` and
  writes to `/work/...` writes to the real tree when that mount is writable. The shipped
  `compose.ephemeral.yaml` mounts the seed read-only, which is the version with a physical
  guarantee rather than a procedural one. The console's launchers always mount the seed
  read-only; `deploy/container/run.sh` keeps the writable mount by default (`EPHEMERAL=1` switches
  it), because "work in this directory" is that script's bargain.
- **Gateway request redaction protects the model provider, not the sandbox.** With
  `LIMES_GATEWAY_REDACT=1`, the credential gateway replaces secrets in model requests with
  placeholders before forwarding and restores them in the reply, so an API key or private key
  pasted into a prompt or a tool output does not reach the provider. It is a best-effort
  detector over the model's request body (not MCP tool arguments, and not a proof that nothing
  was missed), and it does not stop a shell command that already holds a secret from
  exfiltrating it or writing it to disk; keeping long-lived credentials out of the sandbox is a
  separate boundary. The mapping is held in gateway memory only, so a restart loses it and the
  next request masks the value afresh.
- **Workspace hygiene is a step, not a boundary.** `scripts/workspace-scan.sh` reports the
  credential files it knows about (`.env*`, private keys, `.npmrc`, `.git-credentials`, cloud
  credential files, key material, tokens in `.git/config`, sockets) before a container starts,
  and `STRICT=1` refuses to start. It is a scanner: a secret it does not recognise, or a
  workspace mounted by something other than `deploy/container/run.sh`, is not covered.
- **A harness is chosen at delegation time, and that is the only time it is chosen.** There
  is no hot swap: a session keeps the loop it started with, and a subtask keeps the loop it
  was delegated with. `LIMES_HARNESSES` is a launch-time list of files — no registry, no
  signature policy, no pull. Only `LIMES_AGENT_SHA256` pins a component (the run's own); a
  second harness is loaded without its own digest being pinned — though every record now
  carries the digest that actually ran, so a wrong harness is at least visible afterwards. And the claim
  that model-chosen harnesses beat a fixed one is **not measured yet**: the machinery, the
  two loops and the three-arm runner (`bench/harness-arms.sh`) exist, the numbers do not.
- **The loop choice reaches the root only as a prompt, the new profiles are experimental, and
  the selector is not built.** Whole-task delegation is a capability notice in `minimal`'s
  prompt, not a new component, import, host route or root loop: it needs `--allow-subagents`
  and at least one other offered loop, the root keeps its launch component (its `meta.json`
  still records `minimal`), and the child records the harness it ran. Nothing is hot-swapped.
  `code`, `verify`, `research` and `code-moonbit` exist as components over the same loop and
  the same five imports, are built by `just kernel`, and pass the import audit, but they are
  opt-in experiments, not defaults.
  - **`code` and `verify` need a toolchain image; `code-moonbit` has one.** A harness is policy over the same five
    imports; it cannot install a compiler or a test runner, and `limes:dev` ships bash and
    coreutils rather than a toolchain. Those loops need a deployment image this repository does
    not ship, and a workspace writable where the toolchain expects it. `just image-code-moonbit`
    builds a Debian + MoonBit image (~490 MB) for `code-moonbit`; on the default image the
    profile checks for `moon` and falls back to installing the official toolchain at runtime,
    which can fail offline and is not persisted across a container restart.
  - **`research` has no typed embeddings.** There is no `memory.search` or retrieval import,
    and the model has no embedding call through the gateway; the loop reads files and pages
    with ordinary commands and MCP, which is not the capability the name promises.
  - **The selector and consensus are not implemented.** A component that chooses a loop when
    the model declines is a fallback, not the mechanism, and it depends on the model declining
    often enough to matter. Consensus would run two loops over one task, doubling model spend
    and charging the tree budget twice, and no measurement shows the agreement is worth it.
  - **None of the four profiles has passed the bench gate.** The machinery exists; the
    numbers that would justify calling them an improvement do not.
- **`just bindings` output ordering is not stable.** wit-bindgen emits the same code in a
  different order between runs, so regenerating churns `kernel/gen*` and `kernel/interface/`
  with reorder-only diffs. Validate the component afterwards; do not read a reorder as a
  semantic change.
- **The provider key is long-lived.** It is unreachable from the sandbox, and it still exists
  as a long-lived secret in the deployment: model providers do not mint per-session tokens.
  "Exposure eliminated" is the honest claim, not "key eliminated".
- **Real-runtime verification predates the containerized console, and one provider was a
  local HTTP mock.** On an AlmaLinux 9.9 host with Kiri 0.3.3, the earlier host-native console
  (`setup`/`start` serving on the host, Kiri host-CLI launcher) was exercised against an HTTP
  mock provider at `10.99.0.2:18080`: the non-root `orbitprobe` (uid 1000) flow reached `done`
  with meta/transcript/events, console audit rows and a chained `home/audit/usage.jsonl`; the
  root flow worked with the default `1000:1000` and with `LIMES_LAUNCHER_USER=0:0`; the
  gateway was exercised over HTTPS (host glibc artifact to `example.com`; Alpine image smoke
  10/10; Kiri image smoke). The Windows/Kiri socket E2E (console container, sibling agents,
  provider call, continuation) is recorded under
  [Console on Windows and Kiri](kiri-local.md#verification). The **containerized Linux
  bootstrap** (`limes-console setup`/`start` creating the console container on
  `limes-console-net`, session containers through the socket launcher, soft stop via Engine
  API kill, and `down`) is covered offline by console package tests with a fake runtime runner
  and fake Engine exchange, and by the Docker/CI-only `tests/console_container_tests.sh` on a Docker
  runner (it skips cleanly without Docker or the images). It has **not** been run and recorded
  on a real local Docker/Podman host from this tree yet. Still unverified: a real model
  provider over HTTPS (no key was available; the provider was a local HTTP mock), real
  Docker/Podman/kubectl runtimes, Kubernetes or the Kiri k3s channel, a desktop browser
  opener, Windows, and installers/signed binaries. A fake runtime proves the command shape,
  not that a new engine version accepts it.
- **All views use the Luna CSS Style API, but rendering is still unproven and the sheet is
  runtime-generated.** Since v0.19.3 every browser UI view is styled through the Luna CSS
  Style API (`styles.mbt`, `shell_styles.mbt`, `files_styles.mbt`, plus `bridge_styles.mbt`
  for the v0.20.0 P2 panels); `ui/site/index.html` is a **1,831 B** base/token layer only
  (11 selectors, 39 declarations), with no view selector, `@media` block or keyframe left in
  the shell. The generated `#luna-css` sheet (**8,625 B** / **290 atomic selector rules** /
  **22 media blocks** at v0.20.0; v0.19.3: 8,219 B / 276 / 19, so P2 adds +406 B / +14
  rules / +3 media) is produced at runtime once before first render, not statically compiled; `luna css compile` (Node 24 build step) is a measured-only
  option (earlier ~45 KB recovery for the pilot only), and there is no JS
  minification/code-splitting or further style-runtime trimming. The bundle grew to
  `build/ui/app.js` **1,423,796 B** at v0.20.0 (v0.19.3: 1,248,737 B; v0.19.2: 1,109,975 B;
  v0.19.1: 991,433 B), the cost of the typed Style API for every view plus the P2 views and
  bridge client. The jsdom wire test proves the DOM, classes, declarations and generated rules,
  not real-browser rendering, layout, focus or a live network stack; a Playwright visual
  pass remains the missing half (item 8 in [roadmap](roadmap.md)). No behaviour, policy or
  data rule depends on the styling refactor; DOM ids, marker classes and copy are unchanged.
- **CI/release: tags run only `release.yml`, and some checks are main/PR CI only.** Since
  v0.19.3 `ci.yml` no longer triggers on `v*` tags (a tag runs only `release.yml`), so
  branch/tag-protection or ruleset required checks must use the new job names (`test`, `ui`,
  `integration`, `packaging` for CI; `verify`, `artifacts`, `integration`, `publish` for
  release). Release covers the full offline suite, console smoke/golden, UI bundle + wire
  test, Rust integration/edge/launcher, both published images and the containerized
  console/socket-launcher smoke; the **dev-only images** (`limes-toolhost:dev`,
  `limes:code-moonbit` builder), the Kiri-slim console variant and `just bindings` remain on
  main/PR CI only, and a tag relies on main CI at the same commit for them. Release `verify`
  installs bubblewrap, so the bwrap checks run there as in CI; the timings in the v0.19.3
  notes were measured on branch dispatches and the final main/tag run gates a release. The
  concurrency overlap test uses a 2.5 s command / 4.5 s ceiling margin (queued >5 s,
  overlapping ~3.1–3.3 s; a loaded runner once took 3.26 s against the old 2.6 s ceiling);
  the property is unchanged. **P2 adds no new job or workflow change:** `just bridge-test`
  is inside `just check` (CI `test` + release `verify`), the Node bridge/launcher suite runs
  in CI `test` + release `integration`, and the container smoke's `host_bridge` assertions
  run in CI `packaging` + release `publish`. The container smoke is Docker/CI-only and was not
  run in this dev container.
- **The containerized console + socket launcher is the deployment shape, and these are its
  limits.** The console container mounts the runtime socket and can create or remove
  containers with host-level authority; the console token is a root-equivalent bearer
  credential and is visible in the container's environment (`docker inspect`), with no TLS in
  the console process. Local-first now requires a container runtime and the `limes-console:dev`
  image: `setup` resolves a Docker-compatible socket and checks both images, and `start` creates
  the console container. **Kiri on Linux needs an explicit `--socket` / `LIMES_CONSOLE_SOCKET`**
  because `tools/limes-launcher` is Windows-only; Windows/Kiri uses the launcher. The socket
  launcher accepts only workspaces inside the state root (default
  `<home>/workspaces/<session>`). The
  socket launcher's soft stop (`kill?signal=SIGUSR1` to the agent container, where `limes` is
  PID 1) is covered by unit tests with a fake Engine exchange, and the CI container smoke
  exercises it with a host mock LLM (`CONSOLE_CONTAINER_TESTS_REQUIRE=1` makes that phase
  required in CI). It has not been run from this dev container, so a recorded live soft-stop
  run on Docker/Podman is still pending. **Kubernetes soft stop remains 501.** Root bootstrap
  runs the console container as `0:0` and applies the existing chown rules; non-root runs it
  as the host uid:gid, adding the socket group on Docker/Kiri; Podman `keep-id` and non-1000
  host users are unit-tested, not live-verified. The legacy host-CLI launcher
  (`local`/`kiri`/`docker`/`podman`) stays for compatibility and tests only.
- **Session file I/O is P0/P0.1/P1a/P1b (plus P2's local host bridge below) — uploads, Git repositories, Projects, human files,
  `outputs/`, declared artifacts, pins, patch export/push, host-owned facts — with these
  limits.** Since 2026-12-21
  ([ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md)) a console session can
  be created with uploaded sources, a Git repository or a Project, receive human files while
  running, work in the ephemeral copy, keep deliverables as artifacts (including
  model-declared ones from `outputs/artifacts.json`), export a patch and — as a person — push
  a branch. What is deliberately absent or unproven:
  - **File sessions require `allow_shell: true` — an explicit person consent.** The five
    imports have no file API; the agent reads and writes only through `work.execute`
    (`bash -lc`). Attaching files never ticks the UI's **Run commands** toggle: the person
    ticks it, Create is blocked with a hint until they do, and removing the last file resets
    it (P0.1). A tool-first session cannot read sources (a create with `sources` is 400), and
    the launcher's grant records `fsRead: true`, `fsWrite = allow_shell` — the earlier honesty
    gap where a shell session's grant said `fsWrite: false` is closed
    ([ADR 0017](adr/0017-tool-artifacts-and-toolhost.md) update). A future tool-first file
    path would be an operator-installed **workspace-files MCP capability** with enforced
    `fsRead`/`fsWrite`, not a sixth import and not a harness-specific loophole; the shell
    requirement stands until that exists. P1a's `outputs/artifacts.json` manifest is a
    model-written file, not a capability, and a tool-first session cannot read sources,
    `/human/files/…` or `/human/project.md` through the five imports. Repository/project
    sessions are shell sessions too (`allow_shell: true`); `git` is a console control-plane
    dependency, not an agent/Wasm tool.
  - **Sources are fixed at creation.** There is no mid-session add/remove. The seed is
    materialized before launch; a materialization failure starts nothing, and a launch failure
    rolls the seed back and keeps staging for retry until TTL.
  - **Repository sources and Projects are P1b, deliberately narrow.** One source mode per
    session: uploads, exactly one Git repository, or one Project; mixed upload+repo and
    project+sources are refused (400). The console image carries `git` as a control-plane
    dependency (not a model tool); clone/push run in the launcher with a 120 s timeout, and
    the whole seed (including `.git`) must fit `LIMES_MAX_SESSION_SOURCE_BYTES` (128 MiB).
    URLs accept only `https://`, `http://` and `file://` (local/offline/tests); **SSH
    (`ssh://`, `git@host:path`) is not supported** (no keys in the image), nor are other
    schemes, credentials in the URL (`user@host`), a leading `-`, or a multi-repository
    session. A ref is a branch/tag (shallow `--depth 1`) or a 7–40 hex commit (full clone +
    detached checkout), ≤200 bytes; ref validation rejects traversal, `//`, leading `-` and
    `.lock`. The seed is the repo root under `workspaces/<session>/`; `.git` is copied to the
    work copy and excluded from `workspace.diff`. A project is a persistent
    `{name, repo_url, ref?, instructions}` template (`prj_<24 hex>`; name 1–100 bytes, no
    control; instructions ≤16,384 bytes; `repo_url`/`ref` as above), managed through
    `/api/projects` (and the Projects view, which lists/creates/deletes/uses; no edit form).
    A project session clones its own seed and writes non-empty instructions to
    `<home>/human/<session>/project.md` (`0644`/`0755`, read-only at `/human/project.md` when
    the human claim is shared; without it the session still starts but the Pod cannot see the
    file — no separate refusal); instructions are **operator-authored environment input, not
    prompt injection**, are not stored in the DB and are not rewritten by the host. There is **no
    live/shared project checkout**; `project_id` lives in the launch record, not a DB foreign
    key, and **deleting a project** removes only the project row — existing sessions keep
    their repo, seed, `project_id` and `project.md`, and remote branches are untouched.
    Token resolution and redaction are described under the credential boundary below; the
    token is never in argv/logs/DB/sources/launch records/gateway/agent env, and errors are
    redacted. `file://` is only for local/offline tests and smoke fixtures.
  - **Export is the patch; push is a person action; PR/force/SSH/bundle are not built.**
    `GET/HEAD /api/sessions/{id}/export/patch` returns `workspace.diff` as
    `limes-<id>.patch` (`text/plain; charset=utf-8`, attachment, `nosniff`; **404 only before
    the host has written `workspace.diff`** — e.g. still running/no record; a finished session
    with no changes has an empty `workspace.diff`, so `/diff` and `/export/patch` both return
    **200 with an empty body**/empty attachment; 413 over the 16 MiB diff read bound;
    unaudited). It is the workspace diff, not a
    `git format-patch`; a **zip artifact bundle**
    is future (artifacts download individually). `POST /api/sessions/{id}/push {branch?}` is a
    person action on a finished repo session: it stages changes in `ephemeral/<session>/work`,
    commits them if staged (author `Limes <agent@localhost>`, message `limes: session <id>`),
    and pushes `HEAD:refs/heads/<branch>` (default `limes/<session>`) **without force** to the
    source row's remote; the seed/diff/source row are unchanged. It is 409 for a non-repo
    session, a running session, a missing work copy, no changes beyond the base commit (no
    remote branch is created), or a remote/auth/push failure; 400 for a bad body/branch; 500
    for missing `git`, a configured
    token-file error or an internal failure. There is **no force push, no PR
    creation/`gh`/provider API, no GitHub App flow, no branch-protection/base-branch
    selection, no SSH and no model-initiated push**; a work-copy commit in `ephemeral/` is
    allowed and the remote branch is the durable result (not part of backups).
  - **Human files are not sources, and P1a is deliberately narrow.** A person can attach
    files to a **running** session on the human channel (`POST /api/uploads` → `PUT
    …/content` → `POST /api/sessions/{id}/human-files`; UI **Attach file** in the message
    composer); the agent reads them read-only at `/human/files/<relpath>`. Human-channel
    directories are created `0755` and files `0644` (a pre-existing human directory's mode is
    preserved), so the agent can read them even when the root bootstrap runs it as a different
    uid (`inbox.jsonl` is `0644` for the same reason); they are **not secret** like the `0600`
    console state — anyone who can read the human channel/claim can read them. The `/human`
    mount stays read-only, the launcher is the only writer, and there is no overwrite. They add no seed
    copy, no `sources` row and no restart, and attaching sends **no** automatic message — the
    person tells the model the path. A non-running session is refused (409); an existing name
    is refused (409; no overwrite); a full channel/total is 409 and an over-limit file/total is
    413; human files share the source limits (per file `LIMES_MAX_UPLOAD_BYTES`, count
    `LIMES_MAX_SOURCES`, total `LIMES_MAX_SESSION_SOURCE_BYTES`). There is **no delete, rename
    or overwrite** in P1a; human files persist with the human channel across `down`/`DELETE`,
    retention still prunes only `ephemeral/`, and K8s needs the human claim
    (`LIMES_LAUNCHER_HUMAN_PVC`; 501 when the launch's `human_claim` is missing/mismatched).
    Only a shell session can read `/human/files/…`; `GET /api/sessions/{id}/human-files` is
    unaudited and the attach is audited as `human_file` (the seventh action). A `human_files`
    row and its bytes are a pair on different volumes (DB on the console PVC; bytes on the
    human claim on K8s) — restoring one without the other leaves a dangling record.
  - **Model-declared artifacts are an optional manifest, not an MCP tool.**
    `record_artifact` is realized as a model-written `outputs/artifacts.json` in the workspace
    copy (the toolhost has no workspace mount, so a tool call could not read declared files);
    a call form remains future if a workspace capability lands. Declared paths elsewhere in
    the workspace become `from: "declared"` snapshots; declared paths under `outputs/` replace
    the convention `from: "outputs"` row. The manifest is **model-authored input**: it is
    optional, capped at 256 KiB (larger → declarations ignored, no error), declared entries are
    capped at `LIMES_MAX_ARTIFACTS`, malformed/invalid/duplicate/missing/non-regular/symlink/
    outside paths and `outputs/artifacts.json` itself are skipped tolerantly (never a snapshot
    failure), and titles longer than 200 UTF-8 bytes are skipped. A declared file over
    `LIMES_MAX_ARTIFACT_BYTES` fails the snapshot with `too_large: artifact "<path>" is N
    bytes; the artifact limit is M bytes`; the existing count conflict applies. Declared
    snapshots are still host-owned rows/bytes; the console never treats the manifest as
    instructions or as proof the person kept a file. `outputs/` and pin work without it.
  - **No host mounts or live sync; local folders are a snapshot, not a mount.** Uploaded files
    enter through the console's two-step upload API; a local folder is copied in by the P2
    host bridge's native picker (below) and results are written back only on an explicit save.
    There is no bind mount, no live folder sync, no mid-session source change and no arbitrary
    path from the browser; remote/K8s consoles have no bridge (`host_bridge: null`). See
    [Local host bridge (P2)](#local-host-bridge-p2).
  - **K8s needs the shared session-storage and human claims.** File sources require
    `LIMES_LAUNCHER_STATE_PVC`, the console's `/state/workspaces` + `/state/ephemeral` mounts
    and the session Pod's `/work` from `subPath: workspaces/<session>`; without it the default
    `emptyDir` manifest reports `files: false` and uploads or a create with `sources` are refused
    with 400 (the read-only `none` launcher keeps its 501 for create). `console.db` and the
    snapshot blobs under `files/<session>/` stay on the console's own `/state` PVC and are not
    on the shared claim, so a session Pod does not see them. Human files require the human claim
    (`LIMES_LAUNCHER_HUMAN_PVC`; console `/state/human`, Pod `/human` `subPath: <session>`
    read-only); without it, messages and human-file attach are unavailable (501 when the launch
    record's `human_claim` is missing/mismatched), while `human_files` rows live in `console.db`
    on the console PVC. Declared artifacts need no extra storage (manifest in the workspace;
    snapshot bytes on the console PVC). Multi-node clusters need an RWX storage class for the
    seed/work-copy claim; the shipped overlays are single-node hostPath, and the control-plane
    DB is single-node Phase 1 (see below).
  - **Previews are narrow.** Inline preview is UTF-8 text/code and raster images only; HTML
    and SVG are shown as source text, and PDFs/Office files are download-only. A preview is
    bounded by `LIMES_MAX_PREVIEW_BYTES` (2 MiB default); workspace downloads are capped at
    `max(256 MiB, LIMES_MAX_UPLOAD_BYTES)` (source/artifact downloads at 512 MiB), the diff
    read at 16 MiB, the tree at 2000 entries
    and depth 8 (skipping `.git`, `target`, `node_modules`, `_build`, `.mooncakes`,
    `__pycache__`, `.jj` and symlinks). There is no rich document or in-browser PDF preview.
  - **Storage grows with sessions.** Seeds (`workspaces/<session>/sources/`), the snapshot
    blobs (`files/<session>/artifacts/`), the human channel (`human/<session>/`, including
    `files/`), the `sources`/`artifacts`/`human_files`/`projects` rows and the
    `launches`/`console_audit` rows in `console.db` live in the state root and are **not pruned
    by retention** (only `ephemeral/` is; upload staging is swept opportunistically when a new
    upload begins). A repo seed (including `.git`) and a project's `project.md` persist with the
    session; a pushed branch lives in the remote and `git.token` in the config dir is a separate
    secret.
    `DELETE` removes containers/Pods and keeps the files and DB rows. `outputs/` is only
    snapshotted when the artifacts list is read after the session stops, or when a file is
    pinned/declared — listing/pinning before `DELETE`/retention is how a deliverable is kept.
    Backups must include `console.db` (SQLite `.backup`/`VACUUM INTO`, or stop and copy
    DB + `-wal`/`-shm` together), `files/`, `workspaces/`, `human/` and the `sessions/` record
    (on K8s: the console's own `/state` PVC, the `limes-human-channels` claim and the shared
    session-records claim); automated pruning of sources/artifacts or old launches/audit rows
    is future work, and there is no human-file delete in P1a.
  - **Uploads go through the console.** No multipart parser and no archive extraction: each
    file is one `POST /api/uploads` + one streamed `PUT` with per-file/per-session/count/TTL
    limits; human files reuse the same staging. Sources accept uploads, one Git repository
    (P1b) or a local folder snapshot through the local-only host bridge (P2); **P3**
    connectors remain pending, as do SSH remotes, PR creation, force push, a zip bundle, live
    project checkouts and multi-repo/GitHub App flows.
  - **Single-operator visibility and untrusted input.** Anyone holding the console token can
    read every launch/audit row in `console.db`, every project, Git source row and repo seed,
    and every source, human file, `project.md` and artifact under the home; there are no
    per-file ACLs or share links. Uploaded files, human files and cloned repositories are
    untrusted input to the model (prompt injection, malicious scripts) — the same risk class as
    a model-run command, in a throwaway copy with no provider key. A declared manifest is
    model-authored data, never instructions; the console never treats it as authoritative.
    Project instructions are operator-authored and written to `project.md` as environment
    input, never injected into the prompt or turned into host policy.
  - **Host file facts, human files, repo seeds and Projects are host-owned; session records
    remain model-writable as before.** The metadata lives in `console.db` (`file_sessions`,
    `sources`, `human_files`, `artifacts`, `projects`) and the snapshot bytes under
    `<home>/files/<session>/artifacts/`; both are outside the agent-writable session directory.
    A repo seed (including `.git`) is under `workspaces/<session>/` on the shared claim, and
    `project.md` is on the human channel; neither is model-writable (mounts are read-only to
    the agent). The Git token is never in the DB/sources/seed/agent env; it is a config-dir/
    container secret.
    On the local socket path the agent's `/state` bind is read-only, so it can read them but
    not modify them; on Kubernetes both stay on the console's own `/state` PVC, not on the
    shared claim the Pod mounts, so the Pod does not see them. Human-file bytes live on the
    human channel (`human/<session>/files/`) and are read-only to the agent (`/human/files/…`);
    on K8s they are on the human claim, with rows in `console.db` on the console PVC; the same
    applies to `project.md`. The DB is `0600` and the console re-validates every stored path
    (`sources/`, `artifacts/<id>/`, `human/files/`; normalized, no symlinks or traversal). What remains: the session record
    under `<home>/sessions/<id>/` (including `meta.json`, `exec.jsonl` and the transcript) is
    still writable by the agent as it always was, so those files remain the host's word rather
    than tamper-proof evidence — the existing caveat, not a new one.
  - **Evidence.** The file store, routes, upload streaming, previews, traversal, limits,
    host-owned layout, explicit shell consent and K8s manifest shapes are covered offline by
    the console package tests and the UI wire/unit tests; P1a adds tests for the human-file
    attach/list path, the declared-manifest snapshot and the `human_file` audit, and P1b adds
    tests for schema v4/Projects, token resolution/redaction, URL/ref/branch validation, Git
    clone/push, project materialization/`project.md`, `/api/projects`, `/export/patch`,
    `/push`, the four new audit actions and the UI repo/project/patch/push flows. The
    container smoke's files phase attaches a human file, waits for the mock agent to read
    `/human/files/human-note.txt` and declare `outputs/report.md`, exports a patch, pushes a
    branch to a local bare repo, creates a project session and asserts `project.md`, DB v4,
    `git_push`/`project_*` audit and persistence after `down`; `git` is in the console image.
    The 43-case golden harness stays 43 cases (human files, Projects, Git and push/patch are
    not golden cases). No live Docker/Podman/Kubernetes run is recorded from this tree yet.
    **P2** (the local host bridge) shipped in v0.20.0; **P3** connectors, PR creation/`gh`,
    SSH, force push, a zip bundle, live project checkouts and an MCP `record_artifact` call
    form remain future.

## Local host bridge (P2)

Since v0.20.0 ([ADR 0034](adr/0034-local-host-bridge.md)) the Linux and Windows host entries
can start a loopback bridge for **Open a folder…** and **Save to folder…**. It is
local-only, snapshot-not-sync, and the Windows picker path is unproven live. Limits and
deliberate boundaries:

- **Local-only.** Only `start`/`up` on a local host start a bridge. K8s, remote consoles and a
  hand-run `serve` without bridge env have `host_bridge: null`; there is no bridge manifest,
  Service, pod, volume or new env on Kubernetes, and no native folder picker there. A local
  Linux host without `zenity`/`kdialog` (or a configured `LIMES_HOST_BRIDGE_PICKER`) gets a
  clear `503`; uploads, Git and Projects still work. Linux `--listen` accepts `127.0.0.1` only
  (not `[::1]`), and the bridge limit variables are read by the bridge child: unset/blank uses
  the defaults, and a value must be an integer `1..2147483647` (`0`/negative/non-integer is a
  startup error naming the variable). `up`/`down`/`status` stay Windows-only; the internal
  `bridge` command is pure Node and cross-platform; a WSL-path `--state-dir` maps to
  `\\wsl.localhost\<distro>\...\host-bridge.json` for the Windows Node child.
- **Snapshot, not sync.** A folder is copied in once (walk → summary → confirm → upload) and
  never mounted or watched; editing the folder afterwards does not change the session, and
  workspace edits do not flow back until the person saves. There is no mid-session source
  change, no live sync and no host bind mount.
- **No arbitrary path access.** The browser cannot name a folder; only the host-owned native
  picker creates an opaque grant (the bridge refuses `path`/`root`/`folder` fields), and
  snapshot reads/save writes are scoped to that grant. There is no bridge-side directory
  listing. A direct API caller holding the bridge token can still pick only through the host
  picker.
- **No secret-include override.** Secret patterns are always skipped in P2 (there is no
  "include secrets" flag or confirmation), and skip rules are best-effort hygiene, not a
  guarantee that a folder is free of sensitive files — the person still chooses what to open.
  The skipped list is the first 200 entries in byte-sorted order; when more exist,
  `truncated: true` and the last entry is `{path:"…", kind:"file", reason:"truncated"}`. Export
  applies the person's explicit selection rather than snapshot skip rules; `..`, absolute
  paths, symlink targets/parents and — on Windows/Node — `:`/drive prefixes are refused in
  write paths (snapshot reads allow `:` only for an exact manifest entry); export creates
  missing parent directories under the destination, and non-ASCII `Content-Disposition`
  filename characters become `_`.
- **Changed-since-snapshot is narrow.** It compares a save destination with the baseline of a
  snapshot grant whose root **is that same destination folder** and that was picked in the
  same bridge session (the most recent matching snapshot); it is not a general comparison
  against arbitrary host files. Anything else that exists is still an overwrite requiring
  confirmation; on Linux a changed-since-snapshot target is listed in both `overwrites` and
  `changed_since_snapshot`. Snapshot reads re-verify size/SHA-256 and return `409` on change
  (or when a manifest file was removed or replaced by a symlink); a changed file must be
  re-picked or removed.
- **No persisted grants or folder paths.** Grants are in memory (max 64, oldest evicted; a
  bridge restart drops them and the capability until the next `start`/`up`); no folder path,
  destination name, grant or bridge token is stored in `console.db`, audit or logs. The `0600`
  `<home>/host-bridge.json` holds only `{pid,url,origins,started_at}`. `down` is best-effort on
  the recorded pid: it SIGTERMs that pid and removes the state file without a command-line or
  pid-reuse check (keep the file in the state root and let `down` manage it). `console.db`
  stays schema v4 and there is no new audit action: bridge export writes are host-side and
  **not** console audit rows (snapshot uploads use existing `attach`; artifact downloads use
  existing `artifact_download`).
- **No zip/archive, no Git via the bridge, no model access.** No archive bundle or extraction,
  no Git clone/push through the bridge (Git stays console-side; `.git` is skipped in
  snapshots), and no model tool, WIT import, prompt injection or model-visible folder
  path/secret list/destination. The bridge holds no provider or console token and never reads
  `console.db`.
- **Windows picker path unverified live.** The Node bridge protocol/walker and detached child
  are tested on Linux with a scripted picker, and the PowerShell `FolderBrowserDialog` command
  construction is unit-tested/injectable, but no Windows CI runner or live Windows desktop
  picker test is recorded from this tree.
- **Evidence.** `console/src` bridge/picker/walk/grant/start/down tests (in-process loopback
  protocol with fake picker dirs), `console/core` config/redaction and `console/server`
  `/api/host` tests, the Node `bridge.test.mjs` + launcher tests, the built Linux bridge
  binary E2E (`just bridge-test` / `tests/host_bridge_tests.sh`, scripted picker), the
  container smoke's `host_bridge` lifecycle assertions (`host_bridge` non-null on local
  `start`, bridge `/health`, state file `0600`, `down` stops/removes; `null` where no bridge),
  and the UI js/wire Open a folder and Save to folder flows. The 43-case golden harness stays
  43; no live Windows picker or recorded live Docker run is added.

- **The control-plane store is Phase 1 of ADR 0032 — one SQLite WAL database (`console.db`),
  with these limits.** Since 2026-12-21
  ([ADR 0032](adr/0032-sqlite-wal-control-plane-store.md)) launches, `request_id` idempotency,
  quota/retention inputs, console audit and file-facts metadata live in
  `<home>/console.db` (tables `launches`, `console_audit`, `file_sessions`, `sources`,
  `human_files`, `artifacts`, `projects`, `meta`; schema **v3**: P1a added `human_files` and
  `artifacts.from = 'declared'`, P1b adds Git columns on `sources`, `mode='repo'` on
  `file_sessions` and `projects`); the old JSON/JSONL files are imported once and renamed
  `.imported`. An older console refuses a newer DB.
  What is deliberately out of scope or unproven:
  - **Phase 1 only.** Per-session `session.db` and gateway `usage.db` are **not** built:
    `sessions/<id>/` records and `audit/usage.jsonl` stay files. Postgres and multi-node/HA are
    **not** built (Phase 3); K8s stays local-first and single-node, and the console is one
    replica (WAL is single-writer; two consoles must not share one DB).
  - **WAL needs a local POSIX filesystem.** The state root cannot be NFS/SMB or a Kubernetes
    RWX claim, and `console.db` is on the console's own `limes-console-state` PVC in K8s (not
    on the shared session-records claim). WAL is verified on open; refusal is a clear startup
    error, not a silent fallback journal mode.
  - **Windows/Kiri state root.** It must be a WSL ext4/Kiri volume, not a Windows DrvFs bind
    mount; DrvFs/WAL is unsupported in Phase 1 and untested. A WAL refusal leaves the console
    down until the operator moves `--state-dir`/`LIMES_HOME`.
  - **Legacy import is one-time and forward-only.** `launches.jsonl`, `console-audit.jsonl`
    and `files/<session>/{sources,artifacts}.json` are imported on first open, malformed/torn
    entries are skipped, and consumed files are best-effort renamed `.imported` (rename failure
    is a warning). The `legacy_imported` flag stops re-import; `.imported` files are inert
    clutter that may be archived/deleted. A failed import returns the error and stays
    unmarked. There is no automatic down-migration: rollback means restoring a pre-migration
    backup (or removing the DB and renaming `.imported` files back) with the old binary; an old
    binary cannot read DB-only state.
  - **Backups are the operator's job, and the DB is not encrypted.** Use SQLite `.backup` /
    `VACUUM INTO`, or stop the console and copy `console.db` with `-wal`/`-shm` together;
    copying only `console.db` while it runs can lose committed transactions. Deleting the K8s
    namespace/kustomization deletes the console's `limes-console-state` PVC (and with it the DB
    and `files/` snapshots), while the hostPath session-records directories survive on the
    node. Backups of `console.db` are as sensitive as the session records and audit ledger
    (launch history, operator label, audit rows, file facts); the token holder can read every
    row and there are no per-user ACLs.
  - **No automated DB pruning or admin UI.** `launches`, `console_audit` and `control_events`
    grow with use and are append-only (no `UPDATE`/`DELETE` through the DB; triggers reject
    them). `DELETE` keeps the DB rows and snapshot files; retention still prunes only
    `ephemeral/`; launch/audit/file-fact/tool-record pruning is future work. Rejected/revoked
    tools keep their rows and candidate artifacts; revoke removes the active directory. A
    first-party `limes-console db` inspect/backup command does not exist; use `sqlite3` and the
    documented copy procedure.
  - **MCP registry/catalogs, config, keys, Git token and tool artifact bytes stay files.**
    The MCP registry (operator-edited input), its derived global and per-session catalogs
    (agent-read, rewritten on hot reload/control changes), `config.json`, `provider.key`, MCP
    secrets, P1b `git.token`/`LIMES_GIT_TOKEN[_FILE]` and tool artifact bytes under
    `<home>/tools/` are deliberately not DB rows. Tool proposal/build/grant/control-event rows
    are DB rows (v4); no provider key, MCP secret or Git token enters `console.db`. The Git
    token also never enters sources, launch records, logs, argv or a session environment.
  - **Schema v4 compatibility and migration.** `user_version = 2` added `human_files` and
    rebuilt `artifacts` so `from` allows `declared`; `user_version = 3` adds nullable
    `sources.url/ref/commit`, rebuilds `file_sessions` so `mode` also allows `repo`, and
    creates `projects`; `user_version = 4` adds `tools`, `tool_builds`, `capability_grants`
    and `control_events` with their unique indexes/checks/append-only triggers (existing
    tables untouched; the four start empty). A v1/v2/v3 DB migrates on first open with rows
    preserved (imported sources get `NULL` Git columns), and a fresh DB ends at v4. An **older
    console refuses a newer DB** (no guessing, no downgrade), so keep a pre-upgrade backup if
    you may need to run the old binary; restoring that backup is the only rollback. The legacy
    importer is unchanged (it imports only `outputs`/`pinned` rows and never invents
    `declared` rows). Migration is forward-only; `human_files` rows and their human-channel
    bytes must be backed up/restored together, and `projects`/Git/tool rows, repo seeds,
    `project.md`, snapshots, human files, `tools/` candidates+active and remote branches are
    separate pieces (the remote branch and `git.token` are not in the DB or backups).
  - **A community SQLite client and a sixth package.** `console/db` calls SQLite through
    `moonbit-community/sqlite3@0.2.5` (Apache-2.0; vendored SQLite **3.49.1**; native+wasm;
    transitive `moonbitlang/async`, declared 0.22.7 and resolved 0.22.11), statically linked,
    and is allow-listed for the `.imported` renames; the console package count is six and the
    tracked interface count eighteen. The community client replaced the in-repo SQLite 3.55.0
    amalgamation, `native.c` and `LICENSE.sqlite` (10.5 MB / 291,588 lines removed).
    `console/db` has no C files and no hand-written SQLite bindings; `ffi.mbt` remains a thin
    package-private helper over `@sqlite3` with only two libc `extern "C"` calls — `chmod`
    (keep/pre-create `console.db` at `0600`; a no-op on Windows) and `rename` (the legacy
    importer's `.imported` markers) — plus statement glue (`prepare_next` for nested SQL,
    `Value` for nullable columns, `changes()` via `SELECT changes()`, swallowed
    `Statement::finalize` errors, SQLite error text preserved). There is no vendored SQLite C
    source for the security scan to exclude. Tradeoffs: the engine is **3.49.1** rather than
    3.55.0 (the schema/migrations use no 3.55-only feature and the file format is compatible);
    the old `SQLITE_DQS=0` and `SQLITE_OMIT_LOAD_EXTENSION` compile-time flags are no longer
    set; the binding exposes no public `exec`/`last_insert_rowid` helpers (SQL/prepared
    statements are used instead); and the static musl link prints
    `libffi.a(sqlite3.o): unixDlOpen: Using 'dlopen' in statically linked applications…` from
    the extension loader (compiled in, unreachable through the binding's API), alongside the
    pre-existing MoonBit core `statx`/`getaddrinfo` warnings. `just moon-console-musl` and the
    console images must keep building; future migrations are forward-only.
  - **Evidence.** `console/db` tests (schema/triggers/Projects/Git columns, v2→v3 migration,
    `mode='repo'`, WAL check, launch/audit/file-facts APIs, legacy import
    once/torn/malformed/`.imported`), caller/server tests, re-recorded DB-backed store
    representation (43 cases), the container smoke's `console.db` assertions (v3, `projects`,
    `repo` mode, `git_push`/`project_*` audit) and the static musl link (7,454,320 bytes;
    `not a dynamic executable`; built against `moonbit-community/sqlite3@0.2.5`; the
    `libffi.a(sqlite3.o): unixDlOpen: Using 'dlopen'…` warning and the pre-existing MoonBit
    core `statx`/`getaddrinfo` warnings are expected, not failures) are the evidence; a
    live Docker/Podman/K8s DB run is still CI-only/not recorded from this tree, and
    Windows/Kiri WAL on a WSL ext4/Kiri volume is unverified live.
    Error messages that name `console.db` and the move from JSONL entries to `console.db` rows
    changed the golden transcripts for those cases; the case count stays 43.
- **Kiri is root-equivalent, and its boundary is not made strong by `--user`.** Kiri wraps a
  runtime with root-level authority on the host, so a Kiri "container" is not a strong
  security boundary: agents launched through Kiri are treated as downweighted, not trusted.
  Kiri 0.3.3 on AlmaLinux 9.9 was exercised with `kiri version`, `kiri info`/`engine status`,
  `kiri image inspect` and `kiri run -d --user <spec>` (`1000:1000` and `0:0` both run the
  agent as that uid); the profile is still Docker-shaped and Kiri gets no `--userns=keep-id`.
  `--user` chooses the process uid inside the container; it does not isolate the container
  from a root-equivalent runtime, so the downweighting rule stands. The socket launcher keeps
  the same rule for its `kiri` profile; its `docker` and `podman` profiles are generalized from
  the same code and are not Kiri. Real Docker/Podman/kubectl smoke and the Kiri k3s channel
  remain unverified.
- **Windows native console and `.cmd`/`.bat` runtime handling are untested.** The Windows
  branches are implemented from the plan: `%USERPROFILE%` and `%APPDATA%` path resolution,
  drive-letter and case-insensitive containment rules, `cmd.exe /C start` browser opening,
  console control events in the shutdown shim, and `.exe`/`.cmd`/`.bat` runtime commands in
  the launcher. Pure tests cover the path rules and command selection; the process-spawn path,
  Windows user/keep-id differences, `host.pid`/SIGUSR1 stop, and a real Windows build/run have
  only been exercised on Linux. POSIX `0600`/`0700` modes are not enforced by the Windows
  branch either; protect the config directory with Windows ACLs. Build and smoke on a Windows
  target before claiming support.
- **Provider-key and user mapping on rootless Podman/non-1000 hosts is not proven.** Docker and
  Kiri launch the agent as `LIMES_LAUNCHER_USER` (default `1000:1000`); Podman adds
  `--userns=keep-id`. The home (`/state`), session state directory and `/human` are host bind
  mounts, so the console's host uid, the container's user and the mounted files' ownership must
  agree. A root bootstrap runs the console container as `0:0` and applies the same root chown
  rules: `sessions/<id>` and `ephemeral/<id>` to `LIMES_LAUNCHER_USER`, the audit directory
  (plus an existing regular ledger) to the shipped image user `1000:1000`; a non-root bootstrap
  runs the console container as the host uid:gid, adds the socket's group, and does not chown.
  A failed chown fails the start. A custom image whose gateway user is not `1000:1000` needs
  its audit directory ownership adjusted out of band. `setup` reads the key on the host and
  writes `provider.key` in the config dir (mounted read-only at `/config` in the console
  container, never in `/state` or a session bind); only the gateway gets a lease or the key
  (legacy launches by environment variable from the console's child environment; K8s by
  Secret reference, or inlined into the Pod spec when `LIMES_PROVIDER_KEY_FILE` is used). The
  AlmaLinux 9 Kiri runs used host user 1000 (non-root `orbitprobe`, and root with the default
  `1000:1000` and with `0:0`). Rootless Podman `keep-id`, a non-1000 host user, and the
  containerized Linux bootstrap's root/non-root user paths remain live-unverified; unit tests
  assert the argv, groups and ownership rules. A mismatch shows up as permission errors on the
  session record, the human inbox or the P1a human-file path.
- **The 43-case contract harness runs against golden transcripts, not a live oracle, and is
  not a proof — nor a coverage target.** The Rust console the store was captured from was a
  working prototype, not a specification, so the oracle transcripts pin prototype behaviour:
  treat the store as a *drift detector* (a changed status, body, file or runtime invocation
  shows up as a diff), not as a spec or a checklist to complete. New behaviour is tested where
  its intent can be expressed — package tests, the shell integration suites, the UI wire test
  and the session-reader corpus — and a missing golden case for an endpoint is not a hole.
  The Rust console is no longer in the tree; the harness compares the MoonBit
  binary with the committed golden store in `console/tests/golden/` — 18 transcripts captured
  from the oracle before it was removed and 25 recorded from the candidate (the eight earlier
  candidate cases — `startup/startup_fail_closed` after the single-operator change, the three
  `local_create*` launcher cases after the local-audit/Kiri `--user` change, the two `tools_*`
  cases for the artifact-metadata endpoint, `launcher/local_create_idempotent` for the
  control-plane `request_id`, and `write/messages_idempotent` for the human-channel
  `request_id` — plus the 17 re-recorded on 2026-12-21 for the DB-backed store and
  `console.db` error text) (`just moon-console-golden` /
  `console/tests/run.sh --golden`). A candidate-recorded golden is a contract snapshot, not
  parity evidence: the manifest records `recordedFrom` per case, recording is explicit
  (`--record-golden --case/--group`) and its diff is reviewed
  ([ADR 0024](adr/0024-candidate-recorded-goldens.md)). The oracle modes (`--oracle-bin`,
  `--oracle-only`, `--write-golden`) remain for intentional contract changes when a Rust
  console binary is supplied externally. Runtime-protocol differences are advisory
  by default because the MoonBit launcher does the inspect/pull preflight;
  `--strict-runtime-protocol` makes them fail. The harness runs real binaries over loopback
  but uses fake runtime scripts and Unix-only cases are skipped on non-POSIX; CI and release
  run it and the loopback smoke, but it is not part of `just check`. The source gate
  `scripts/check-console-security.sh` is static, and the loopback smoke covers startup,
  auth-before-404, static/traversal, the body limit and SIGTERM; none of these replaces a real
  runtime or cluster smoke. The separate AlmaLinux 9 Kiri run above is one real-runtime data
  point; it does not cover Docker, Podman, Kubernetes or the Kiri k3s channel.
- **The session layout has two first-party readers.** Rust `limes-session` serves the terminal
  door and `limes watch`; MoonBit `console/session` serves the console.
  `crates/host/src/sessions.rs` is the host's writer-side parser for the lock, `meta.json` and
  the session list. The three parse the same small layout, so a new field has to be added in
  all of them and every suite has to pass; the golden harness and shared fixtures are the
  conformance gate between the two readers. Unifying the CLI and the console on one reader is
  future work, not a silent rewrite of the CLI.

- **The transcript has two names, and the old one is a symlink.** It lives in
  `<session>/memory/transcript.json` (the directory a deployment mounts into the sandbox), and
  `<session>/transcript.json` is a relative symlink the host writes at run start so an older
  reader or a person's `cat` still finds it. A session directory copied *without* preserving
  symlinks (some archive tools unpack a link as a regular file) leaves both names as regular
  files; the next run keeps `memory/` — the copy `$LIMES_TRANSCRIPT` and `memory.write` name —
  and a differing old copy is preserved as `transcript.json.pre-memory` rather than deleted
  (an identical one is simply dropped). Nothing reads that backup: it exists for a person to
  recover from, not for display.

- **The exec record is the host's word, not a proof against the model.** Every command the host
  starts is written to `<session>/exec.jsonl` as a hash-chained line, so a person can see what
  ran instead of what the model says it ran, and an edit breaks the chain where it happened.
  But the file lives in the session directory, which must be writable (the transcript is
  there), and the host and the model's commands share one container and one uid: a model that
  deliberately rewrites the record can. It catches accidents and after-the-fact edits; it is
  not accountability against a hostile model. That needs the executor outside the sandbox —
  [ADR 0004](adr/0004-execution-boundary.md)'s second boundary, now decided as
  [ADR 0009](adr/0009-execution-sandbox-split.md) and implemented by the provider client.
  Once a deployment runs a provider with the session directory unmounted (gate G1/G3), a model
  command loses write access to the record. The record is still the host's word about what it
  ran, not proof that a command did only that.

- **The audit chain proves the ledger was not edited after the fact, and nothing more.** Each
  line carries `prev`/`hash`, so a changed digit or a deleted line is reported where it
  happened; `limes-audit seal` catches the tail truncation a chain cannot. It does not prove
  that nothing was *left out*: a gateway that never wrote a line leaves a perfectly valid
  chain, and a gateway that was modified could write a valid-looking one. Attribution is still
  "the model did it" — the ledger records the gateway's configured owner label, not a
  per-command identity inside a session. The transcript remains the model's draft, not
  evidence.
- **The runtime has no per-command egress policy.** The credential is outside it (see
  [the gateway](operations.md#the-credential-gateway)), but the network is not: a command can
  still reach the internet. `unshare -n` is denied inside the container, so closing this at
  runtime needs a per-command namespace we cannot create or a microVM platform that provides
  one. On Kubernetes the opt-in first step is `deploy/networkpolicy.yaml`, a Pod-level step a
  person applies; the enforcement is the CNI's (`kind`'s default does not enforce one) and it
  is untested on a cluster that enforces one. [ADR 0009](adr/0009-execution-sandbox-split.md)
  decides this stays **open by default** even after the split: only the credential was the
  leak, a separated sandbox cannot reach the gateway structurally, and a deny-all tier would
  break package installs, fetching and networked MCP. A deployment that needs egress control
  gets it from its own CNI/network policy; the runtime does not pretend to provide one.
- **Networked MCP breaks once the sandbox is separated — deferred until the broker.** *Deferred
  (M4).* Today `limes-mcp call` reaches the gateway's `/mcp/...` route because the command
  shares the agent's network namespace. After ADR 0009 that route is structurally gone, so MCP
  needs a broker in the agent container (or a service of its own) with its own authorization
  and metering. Until that lands, a sandboxed deployment has no networked MCP — a documented
  regression, not a silent one.
- **KubeSolo and Swarm are not supported deployment targets.** *Deferred, not planned.*
  [ADR 0009](adr/0009-execution-sandbox-split.md) §8 records why: KubeSolo's default CNI does
  not enforce NetworkPolicy, it has no scheduler and no RuntimeClass, and Swarm gives no Pod,
  no NetworkPolicy and no RuntimeClass for more engineering than Compose. Multi-host is K3s.
  A deployment that needs either reopens the question with its constraints.
- **The gateway's TLS is not self-contained, so its binary must match the target.** On Linux
  the MoonBit runtime's TLS client calls `dlopen("libssl.so.3")` at the first `https://`
  request; a statically linked glibc gateway could only load an OpenSSL built against the
  same glibc, and a mismatch crashed in the loader before any error (SIGFPE on AlmaLinux 9
  with a Debian 12 build; SIGSEGV in the Alpine image with musl OpenSSL). The build is now
  two dynamically linked artifacts — glibc for host/tests, musl for the Alpine image (which
  installs `libssl3`) — and `gateway/tests/tls_smoke.sh` covers the TLS leg offline. The
  remaining constraints: the host artifact must be built on a glibc no newer than the
  target's, the musl artifact only runs in the musl image, and the gateway is no longer one
  static binary. [gateway/README.md](../gateway/README.md) has the root cause and per-target
  guidance. Host HTTPS to a real endpoint (`example.com`, expect 405) and the Alpine/Kiri
  image smokes were verified on AlmaLinux 9; a real model provider was not.
- **Locally launched sessions share one ledger file by default.** The local console mounts its
  one audit file's directory at `/audit` into each session's gateway, so every local launch
  appends to `<home>/audit/usage.jsonl`; on the containerized local path `start` fixes
  `LIMES_AUDIT_FILE=/state/audit/usage.jsonl` (a host `LIMES_AUDIT_FILE` is ignored), while a
  hand-run `serve` or legacy host-CLI launch may name another file. The gateway's chain head
  is process-local and assumes one writer per ledger file: concurrent local sessions from one
  console can interleave and fork the chain. The Kiri smoke was a single session; until a
  per-session local ledger (or a writer lock) exists, serialize local launches or use separate
  consoles/homes when each chain must verify independently. The audit-directory guard allows
  only `<home>/audit` (and its subdirectories) or a directory outside `LIMES_HOME`; the home
  itself, its ancestors and every other in-home location (`sessions`, `ephemeral`, `human`,
  `workspaces`, `audit2`, ...) are refused, so a custom `LIMES_AUDIT_FILE` (under `serve` or
  the legacy launcher) cannot mount session records or other console state into the gateway.
- **The gateway is a loopback HTTP server, and it does not authenticate the caller.** It
  shares the agent's network namespace, and that namespace includes the model's commands, so
  a command can `POST 127.0.0.1:18990/v1/chat/completions` directly: the call is forwarded,
  the tokens are spent, and the host's tree budget is not in that path. The gateway appends a
  ledger line for each forwarded call ([audit](audit.md)) — a failed append is only a 500
  under `LIMES_AUDIT_STRICT=1` — so the spend is visible even when it is outside the ceiling.
  An authenticated channel is hard when the host and the commands
  share one uid — a token a command can read is not a secret
  ([ADR 0003](adr/0003-isolation-gateway.md)) — so a gateway-side spend ceiling is the cheap
  backstop, and it is on the [roadmap](roadmap.md). **Deferred after the split:**
  [ADR 0009](adr/0009-execution-sandbox-split.md) §9 keeps this out of scope. A command can no
  longer reach the loopback at all, so the unauthenticated caller left is the agent container;
  a compromised agent container can still spend outside the tree ceiling, and concurrent
  in-flight calls can overshoot it by at most the in-flight count × one call.
- **A wrong endpoint is a per-call 502, not a startup diagnostic.** The gateway validates
  the credential at startup but not `LIMES_API_BASE`: an unreachable, misspelled or
  unparseable base starts the process and fails every forwarded call with
  `502 {"error":{"message":"gateway: the upstream provider is unreachable"}}`, and the
  sidecar keeps serving (`tests/gateway_tests.sh` pins both halves, including that the
  process is not killed by the failure). So a typo shows up on the first call and in the
  ledger, never as one clear line at boot, and nothing restarts the sidecar with a corrected
  environment. There is also no per-call upstream timeout: a base that blackholes the
  connect leaves the call parked until the OS gives up (measured: an 8 s client timeout
  against `192.0.2.1` fires with the gateway still waiting), so the caller's own timeout is
  the only bound.
- **The credential gateway is not in the action path, and must stay that way.** It was
  rejected as a place to enforce command policy: that would put a decider between the model
  and its machine, which is the one thing this design refuses to do.
- **A task handle is process-local; its record is not.** After a restart the handle is gone
  (there is nothing left to wait on or cancel), but `log/tasks/index.jsonl` keeps what each
  task did, and a resumed session replays it: `poll` answers with the recorded exit code,
  summary or cancellation instead of "unknown task". A task the process died in the middle of
  is recorded as *unfinished*, not as never having existed — that distinction is the whole
  point, because the model asked for the work and its log file may still hold the output.
  Only the most recent 16 records are replayed.
- **The console container's restart policy is the runtime's, not a supervisor's.** The
  Windows/Kiri host entry creates the console with `HostConfig.RestartPolicy: unless-stopped`
  by default (`--restart` overrides it, and Compose is not in this path —
  [ADR 0012](adr/0012-kiri-socket-first.md) update), so the runtime restarts it after an exit
  with the same environment and token. Kiri 0.3.3's Engine API has not been exercised for
  restart policies, and a reboot or `kiri engine restart` is outside a container policy: after
  either, `status`/`up` remains the recovery path. On Linux, `limes-console start` blocks by
  default and removes the container it started on SIGINT/SIGTERM; with `--detach` the container
  keeps running until `limes-console down` removes it (the bootstrap does not install a restart
  policy for the detached container). Neither entry is a health supervisor: an
  unhealthy-but-running console is not restarted, and `start`/`up` probes health at start only.
  Session containers are one-shot and never auto-restarted.
- **The console starts sessions but does not supervise them.** A launched container or Pod is
  recorded in `console.db` (`launches`) and can be stopped from the UI; there is no restart and no health
  reconciliation. Session count and spend have per-operator start-time guardrails
  (`LIMES_MAX_SESSIONS_PER_OWNER`, `LIMES_MAX_SPEND_USD_PER_OWNER`), not Kubernetes
  ResourceQuotas or a running-session supervisor. Kubernetes session Pods run the image
  entrypoint, so the `LIMES_DONE_FILE` handshake fires and the gateway sidecar exits with the
  agent; the socket (and legacy `local`) launcher does not pass a gateway exit file, so a
  local gateway container can outlive its agent until someone stops or deletes it.
- **The console is single-operator and has no per-user access control.** One shared bearer
  token (`LIMES_CONSOLE_TOKEN`) authenticates every `/api/*` request, and
  `LIMES_CONSOLE_TOKEN_USER` (default `operator`) is only an attribution label. Every session
  under the console's home is visible to the token holder, who can start, stop, delete, message
  and run retention report/prune; owner fields are attribution, not an isolation boundary. A
  deployment that needs several people to have separate views must give each their own console
  and home (or put its own authenticated front door in front of the shared token) rather than
  relying on the console for identity.
- **Failed-launch diagnostics are a bounded snapshot, not logs.** For a failed Kubernetes
  launch the API reports the Pod phase, the current `agent`/`gateway` container states and at
  most the newest 10 Pod events, read on request from `kubectl get pod` / `get events`; there
  is no `kubectl logs` streaming, no previous-container log from an earlier restart and no
  stored event history. A missing/foreign Pod or a `kubectl` that cannot answer yields no
  diagnostics (never a 500), so a transient cluster/API failure can leave the detail endpoint
  with only the launcher-derived status. This is enough to make a failed launch visible and
  diagnose common startup errors, not a log viewer.
- **The console's K8s human channel is opt-in storage, and soft stop stays unavailable on
  Kubernetes.** A Kubernetes session can receive console messages and P1a human files only
  when it was launched with a shared `LIMES_LAUNCHER_HUMAN_PVC` claim that the console mounts
  at `<home>/human` and the Pod mounts read-only at `/human` with `subPath: <session>`; without
  that claim `POST /messages` and `POST /human-files` return 501 and the UI disables Send and
  Attach file. P1b project instructions (`project.md`) are written unconditionally under
  `<home>/human/<session>/` when a project session starts; they reach the Pod only when the
  same claim is shared — without it the session still starts and works, but the agent does not
  see `project.md` (no separate refusal; instructions are silently not delivered). Human-file
  bytes and `project.md` live on that claim (`<session>/files/`, `<session>/project.md`) when
  it is configured, while `human_files` rows stay in `console.db` on the console PVC; restore
  the pair together. P1b
  repo seeds (including `.git`) live on the shared session-records claim, and the console
  image carries `git`; clone/push need egress to the Git remote and a token from a Secret
  file/env or `/config/git.token` (never a manifest/DB/source value). Soft stop remains
  501 for Pods (the host pid is in
  another PID namespace); single-host socket sessions do have soft stop through the Engine API
  (`kill?signal=SIGUSR1`, see [architecture](architecture.md#soft-stop-by-launcher)). For a
  Pod the UI calls the destructive action Stop session; it removes the Pod, keeps the session
  record, and derives `stopped` from the released lock or the console's stop marker. A message
  is queued for the agent's next turn, not a live interrupt. Multi-node clusters need a real
  RWX claim for the human channel, session records and the usage ledger; the shipped Kustomize
  component uses single-node hostPath volumes.
- **The budget is per session tree, not per fleet.** Two root sessions (two containers) have
  two ceilings; a fleet-wide ceiling would need an external counter and was deliberately
  dropped with the shell runtime.
- **The socket launcher has one Windows/Kiri provider E2E, not a compatibility matrix.**
  On Windows/Kiri 0.3.3 the console container, socket connection, sibling session containers,
  gateway and DELETE cleanup were exercised, first with a dummy key (HTTP 401) and then with
  the local `zai/glm-5.3` provider through `host.docker.internal`: the session completed in
  3 turns and a shell command's `exec.jsonl` entry recorded exit 0. That E2E predates the
  generalization to `LIMES_LAUNCHER=socket` + `LIMES_LAUNCHER_PROFILE=kiri|docker|podman`:
  Docker and Podman profiles, the Linux `limes-console start` bootstrap, root/non-root
  console-container users, `down`, and soft stop via Engine API `kill` are covered by unit
  tests with a fake runtime runner/Engine exchange and by the Docker/CI-only container smoke, not by
  a recorded live run from this tree. Automatic continuation is a socket-launcher feature
  (exercised only on Kiri): a later message on a finished session replaces the exited
  containers and resumes the same session (verified from a remembered `42` across two turns);
  other launchers still use the inbox-only path. The socket mount gives the console effective
  runtime control (single-operator trust model); Kiri is root-equivalent and the container's
  added root group does not change its UID. The Windows host entry targets Windows/Kiri only.
  See [Console on Windows and Kiri](kiri-local.md).


- **The MCP console credential broker is not a complete OAuth authorization server.** The
  console stores per-server secret files and returns them to an authenticated session gateway;
  static bearer/API-key credentials work end to end. OAuth refresh-token custody and automatic
  refresh are the next increment. Until then, an OAuth-only MCP server needs a pre-exchanged
  access token in its secret file or must wait for that increment. The console registry is an
  operator-managed file, not a UI/API mutation surface; the file is read-only in normal
  operation and must be protected like the provider key.
- **The MCP client is still one request per invocation.** The gateway forwards SSE bytes and
  the standard `/mcp/{server}` route, but `limes-mcp` does not yet parse event streams or keep
  `Mcp-Session-Id` across calls. A stateful client is required for servers that use
  server-initiated notifications or resumable streams.
- **The socket MCP network path is implemented and unit-tested, not live-tested in this pass.**
  The console and session containers share `limes-console-net` (console alias
  `limes-console`), the gateway gets the internal URL and service token, and a wrong/missing
  session token fails closed. The local console container mounts the registry at
  `/mcp/registry.json` and the operator-run toolhost binds on that network; the
  container smoke checks the console's session env and `GET /api/tools`, but an end-to-end
  tool call from a session container on a real runtime is not recorded here. The existing live
  Kiri evidence predates this network path; a fresh Kiri/Docker run should be recorded before
  calling it proven.

- **The credential gateway is deliberately not an MCP/LLM SDK host.** It performs raw
  authenticated forwarding, credential leases and ledger writes; protocol state, OAuth flows,
  tool schemas and provider frameworks belong to `limes-mcp`, the console or the optional edge.
  See ADR 0015. A future need to parse protocol messages in the gateway is a TCB decision, not a
  dependency convenience.

- **The optional edge is an adapter, not a conversation store or a second agent runtime.**
  `limes-edge` maps one external request to one limes session and returns that session's final
  model message. It keeps no OpenAI conversation history, does not stream the kernel's
  intermediate turns, and exposes ACP/A2A only as task adapters (no editor file/terminal
  bridging, no A2A push notifications). It authenticates with the single operator bearer token
  and depends on young 0.x MoonBit protocol packages; treat it as optional deployment surface,
  not part of the credential gateway's TCB. See [edge/README.md](../edge/README.md).

- **Provider leasing is opt-in per launcher path and the gateway caches no lease yet.**
  With `LIMES_PROVIDER_LEASE=1` (or a console-internal URL and service token configured) the
  gateway asks the console for one provider on every model call; a console outage therefore
  fails new calls closed rather than using a stale or environment key. The lease is not
  cached, and the provider registry is an operator file, not a UI/API mutation surface. The
  legacy `LIMES_API_KEY`/`LIMES_GATEWAY_KEY_FILE` path remains for deployments that have not
  opted in. See [ADR 0015](adr/0015-lightweight-gateway.md) and the provider section of
  [architecture](architecture.md).
