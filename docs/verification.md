# Verification

Everything below is offline: no network, no model API, no container. Real-runtime evidence is
at the end.

```bash
just check   # 1979 shell checks + 266 Rust tests + 850 MoonBit tests, all offline
just moon-test   # the kernel, gateway, UI, console and edge MoonBit tests
just provider-test  # DB provider/MCP registries, write-only secrets + keyless gateway lease
just journal-test  # host-owned durable journal + explicit resume
just tool-test  # builder -> manifest -> digest -> toolhost -> MCP
just tool-loop-test  # closed loop: build -> person MCP server/secret -> serve -> hot add -> tool-first call
just bridge-test  # P2: built Linux host bridge E2E with a scripted picker (in just check)
just ui-test   # build the browser bundle and run its jsdom wire test (CI ui + release artifacts; needs Bun + jsdom@26.1.0)
just edge-test   # optional OpenAI/Anthropic, ACP, A2A and skills adapters
just moon-console-smoke   # console loopback smoke (CI test + release verify)
just moon-console-golden  # console 43-case golden contract suite (CI test + release verify)
# Docker only (not in just check): just console-container-test  (CI packaging + release publish; tests/console_container_tests.sh)
# Node bridge + launcher tests: bun test tools/limes-launcher/test (151 tests: 151 pass on POSIX; 138 pass + 13 POSIX-only skips on Windows; CI runs node --test on Linux)
```

The shell and MoonBit totals are gated here: `scripts/check-docs.sh` fails if README, this
page and `EXPECTED_CHECKS`/`EXPECTED_MOON_TESTS` disagree; `scripts/check-doc-anchors.py`
(also run by `docs-check`) resolves every relative Markdown link and `#fragment` against the
headings of its target across README, AGENTS, docs and component/release READMEs. The Rust
total is published beside them. Every shell suite prints one `ok` line per check, so the split
is visible in the output instead of being repeated in prose where it would rot. The sections
below say what each suite covers, not how many lines it prints.

**Totals on main (post-v0.21.2):** **1979** shell checks (`just check`;
ADR 0035 adds provider/secret/MCP/skill/registry/toolhost assertions across
`provider_lease_tests.sh` 19, `mcp_console_tests.sh` 88, `tool_artifact_tests.sh` 37 and `tool_loop_tests.sh` 284, with deploy 123 and bridge 382; 5 mcp-console checks cover the skill enable/disable/delete lifecycle (3 new enable/disable checks plus 2 delete checks), 5 cover secret-file health and 7 deploy checks cover the K8s secret-store PVC/lease/init container/optional key ref; ADR 0037 adds 6 `journal_tests.sh` checks — 27 ok lines there — and the layer gate's 7 `ok` lines — the 7th is wave 3's core `@fs`-free rule, taking the shell total to 1931; waves 4, 5 and 6 add no shell check or gate line; the **agent bash basics closure** (2026-12-28, including its P0/P1 containment, residual-closure, nested-bwrap, Freehand-alignment, timeout-fact, home==workdir private-state-hiding and agent-kernel edge follow-ups) adds **31** assertions in `tests/host_tests.sh` (234 `ok` lines in that suite) — stdin EOF on plain exec and on a batch command, partial output + deadline marker on a plain timeout and on a batch timeout, a shell task's `workdir` run + parent untouched, `$LIMES_WORKDIR` parity for plain exec and a shell task, escaping shell/agent workdirs rejected with no side effects, a rejected workdir starts no task and creates no agent session, unsupported exec/batch/task fields (including a mixed background/foreground batch and a non-spawn task `workdir`) rejected with reasons and no command run, a timed-out task log keeping partial output and ending with the deadline marker without a blank line, an explicit cancel's log leaving no timeout marker, a timed-out task recording `"timed_out": true` in the journal and task ledger, an explicit cancel recording no `timed_out` in either, `journal` `task.requested` carrying the requested `workdir` (`.data.workdir`), `task all` naming a finished shell task's log path once plus a finished agent task (`$LIMES_SESSION_DIR/agents/agent-1`), a running task and a cancelled task (`$LIMES_SESSION_DIR/log/tasks/1.out`), an all-background batch starting both commands as `[task N] at $LIMES_SESSION_DIR/...` with both logs and both `task all` entries, the `$LIMES_SESSION_DIR/log/tasks/<id>.out` path displayed/readable, and `background:true` + `stop_on` rejection + command not run — plus **15** bwrap assertions in `tests/local_sandbox_tests.sh` (63 `ok` lines with bwrap; a task workdir runs in its subdirectory, the session root stays hidden, an escaping workdir is rejected without touching the session root, six nested-`LIMES_HOME` assertions: the nested CLI run finishes and prints its summary with the workdir as cwd, session records and home state stay hidden behind the fresh tmpfs, `$LIMES_TRANSCRIPT` stays readable inside the hidden home, and the workdir remains writable; and six same-home assertions for `LIMES_HOME == workdir`: the run/summary/cwd, session records + private home trees + `console.db` hidden, `$LIMES_TRANSCRIPT` readable, and the model's own `keep.txt` writable), and **2** LLM-suite checks in `tests/llm_tests.sh` (21→23; the second-overflow scenario: `a second context overflow fails the run with the typed error` (`1|yes`) and `a second overflow keeps memory and makes no third request` (`yes|yes|no|7`)), taking the total to **1979**),
**266** Rust tests (wave 6's 265 + the host unit test `plain_exec_deadline_timeout_keeps_partial_output`), **850** MoonBit tests on main (wasm **117**, js **111**, native **622**; console **560**
= src 98, server **104**, core 66, launcher **148**, session 41, db **58**, repo **3**, durable **42**; wave 5 moved 10 tests from launcher to durable with no net total change: launcher −6 tools −4 secrets, durable +6 tools +4 secret write/delete; the Windows-safe test port then splits two skill-symlink assertions into their own `#cfg(not(platform="windows"))` tests, adding launcher +2; wave 6 adds **16** tests: db +1, repo +1, durable +5 and server +9, taking the total to 849 and native to 622; the **agent bash basics closure** then adds **1** kernel prompt-contract test `prompt: bash basics are stated honestly` — kernel tests run wasm only, so wasm is 117 and native stays 622 — taking the total to **850**), **111** UI js tests, **1,593**
wire assertions, **151** Node bridge/launcher tests (`bun test tools/limes-launcher/test`;
151 pass on POSIX; 138 pass + 13 POSIX-only skips on Windows under Bun; CI runs `node --test tools/limes-launcher/test/*.test.mjs`), golden **43/43**, and **37** ADRs. The managed toolhost
image, container smoke (**817** container assertions, CI-only) and release-image checks run in Docker/CI only
(CI `packaging` + release `verify`/`publish`); they were updated for ADR 0035 (no `provider.key`, the
`/config/secrets` mount, the managed `limes-toolhost` container, Git-imported skills, the
`limes-console-secrets` PVC and schema v6) and ADR 0037 (the managed toolhost's `/state`
bind, `LIMES_TOOLHOST_STATE`, `User: 1000:1000`, `0700` state dir/owner, and no `tools/state`
before explicit start); wave 4 also bumps the smoke's schema assertions to `user_version=7`
and adds the schema-v7 outbox table to its expected table set. The local loop does not run the
Docker smoke; the offline suites above are the wave-5 evidence and CI `packaging` runs it.

**On this page:** [Offline suites](#offline-suites) · [CI and release jobs](#ci-and-release-jobs) ·
[The local host bridge (P2)](#the-local-host-bridge-p2) ·
[Real-runtime evidence](#real-runtime-evidence-not-part-of-just-check) ·
[What is not run locally](#what-is-not-run-locally).
## Offline suites
- **Protocol and loop checks**: the kernel fixture's ABI and zero imports, action
  validation and clamping (canonical actions are `exec`, `task` and `done`; `job` and
  `subagent` remain accepted legacy aliases; an unknown action is refused with
  `unknown-action: action must be exec, task or done, got: <x>`, and `retry` is the rejection
  envelope), the `exec` stop/hang/stream fields (`stop_on` as a string or a
  list, the per-pattern and per-list limits, `hang_s` range, `stream` type and typed
  rejections), batch validation (empty, oversized, missing shell, timeout clamping),
  background flags and the `job` action (ops, ids, timeout clamping), the `background:true`
  shorthand rejecting `stop_on`/`hang_s`/`stream` with `bad-background` (`background work is a
  plain shell task: stop_on, hang_s and stream apply only to a single foreground exec`) instead
  of dropping them, strict unsupported-field rejection with typed reasons (exec/batch
  `workdir`/`env` → `bad-workdir`/`bad-env`; batch-level or per-command stop fields →
  `bad-batch-watch`; top-level batch `background` → `bad-batch-background` (`a batch has no
  top-level background: background belongs on each command`); a mixed background/foreground
  batch → `bad-batch-mix` (`a batch is either all background or all foreground; mixed batches
  are rejected`); task `background`/stop fields/`env` → `bad-background`/`bad-task-watch`/
  `bad-env`; a non-spawn task `workdir` → `bad-workdir` naming the op; `done` extras →
  `bad-workdir`/`bad-env`/`bad-background`/`bad-watch`; non-boolean `background` and
  non-string task `workdir` → `bad-background`/`bad-workdir`; watch fields on
  batch/task/background/done refused by presence including `null`/`false`/empty, while
  `background:null` and `workdir:null` stay absent and a single exec's null stop fields keep
  their typed rejections; accepted homogeneous all-background/all-foreground batches,
  per-command batch `background`, task `workdir` and foreground `background:false`/`null`),
  the prompt contract the model is given (`kernel/src/prompt_test.mbt`:
  `prompt: bash basics are stated honestly`; assertions extended for the factual wording and
  the all-or-nothing batch background rule, remote shell absolute workdir, the local-only
  timeout-marker/cancel distinction and the readable local log path vs a remote provider's URL,
  and asserting the prompt carries no workflow advice — no "send two replies", "combine them
  in one line" or "set timeout_s to the time it deserves"; see the Freehand check in
  [architecture](architecture.md#agent-shell-contract)), typed rejections,
  UTF-8 and quotes across the ABI, the full loop against a scripted model (including a
  streaming command's chunks and an early pattern match), budget stops, session resume,
  `ship`/`adopt` between two nodes. The loop's `[harness]` notes use the same factual wording:
  a mixed batch is `a batch is either all background or all foreground; mixed batches are
  rejected`, a malformed batch is `malformed batch: commands must be a list of command
  objects`, and a shell task naming a harness gets `a shell task has no harness field`.
- **The host suite**, including cancellation checks: the guest loop runs commands, output
  reaches the transcript the guest keeps, a prose reply is rejected inside the loop and the
  loop continues, the meter charges reported usage, a turn-budget stop is a typed failure, two
  1 s commands in a batch finish in ~1.15 s with both results in one turn, a timed-out
  command's whole process group is killed, and background tasks behave (handle returned
  without blocking; poll/wait report real state; log carries output; `cancel` and per-task
  deadline kill the group; a session reclaims its tasks; unknown id is an error; concurrency
  cap holds). A resumed session reports how a finished task ended, a task the process died in
  is unfinished rather than unknown, and a sub-agent cancelled at spawn ends cancelled. A
  resumed session keeps start time and accumulates turns/spend; an interrupt exits 130,
  records `interrupted`, and stops the in-flight command's group; a `setsid` escapee is
  reclaimed by the subreaper sweep without touching a running job, right after its deadline;
  every observation carries the status footer; the model's own transcript edit survives; a
  sub-agent gets its own session dir, can be waited on/cancelled, cannot nest past the cap,
  and stops when its parent ends. A `stop_on` command stops on the pattern (0.6 s for a 10 s
  loop), leaves nothing behind, and completes when the pattern never appears. A pattern list
  stops on the first entry in list order; `hang_s` stops a silent command with its marker;
  `stream:true` delivers chunks before the command ends and the guest's early drop kills the
  group; a human `SIGUSR1` stop keeps exit 130; `exec.jsonl`/journal rows carry
  `stopped_early` and stream/hang facts. The human channel: a command no longer sees
  `$LIMES_INBOX`, writing through it fails, a decoy path exported by the deployment is not
  inherited, and a message written to the isolated inbox still reaches the model.
- **Agent bash basics (closed 2026-12-28; P0/P1 containment + residual-closure + nested-bwrap + Freehand-alignment + timeout-fact follow-ups).**
  `tests/host_tests.sh` +31 assertions (234 `ok` lines) pin the contract the prompt states: a
  plain `exec` gets EOF on stdin instead of the host's input (stdin is `/dev/null`); plain and
  batch commands that hit their deadline keep the output printed before it and report
  `[killed after 1s timeout]` + `[exit 124]`; a shell task with `workdir:"sub"` runs there (and
  the parent workdir is untouched); plain exec and a shell task both see `$LIMES_WORKDIR` equal
  to their actual absolute working directory (they match `$PWD`); escaping shell and agent
  workdirs (`../escape`, an absolute path outside the session workdir) are rejected with the
  containment error and leave no directory, task log or file behind, and a rejected workdir
  starts no task and creates no agent session (`agents/` absent and no `task.started`); the
  displayed task log path is `$LIMES_SESSION_DIR/log/tasks/1.out` and the model can read it
  through that path; a `background:true` exec with `stop_on` is rejected with `bad-background:
  background work is a plain shell task: stop_on, hang_s and stream apply only to a single
  foreground exec` while its command does not run; unsupported exec/batch/task fields are
  rejected with their typed reasons (`bad-workdir`, `bad-env`, `bad-batch-watch`,
  `bad-batch-mix` (`mixed batches are rejected`), `bad-task-watch`; the rejected-fields check
  includes a mixed background/foreground batch and a non-spawn `task all` with `workdir`) and
  none of the rejected commands runs; whole-batch stdin is EOF and a timed-out batch command
  keeps its partial output plus the deadline marker/exit 124; a timed-out local background
  shell task's log keeps its partial output and ends with `[killed after 1s timeout]`, while
  `an explicit cancel leaves no timeout marker in the task log`; a timed-out task log is
  `before-task-timeout` then the marker on the next line, **without a blank line**
  (`wc -l` = 1, last line the marker), because markers are appended without doubling a trailing
  newline or adding a leading newline on empty output (the same rule covers plain/batch/watch,
  human and pattern stops and task logs); the timeout is also durable host fact: `a timed-out
  task records timed_out in journal and task ledger` (`true|true`, i.e. the task ledger
  `log/tasks/index.jsonl` end event and journal `task.finished` carry `"timed_out": true`) and
  `an explicit cancel records no timed_out in journal or task ledger` (`absent|absent`); the
  host timeout test now uses `task all` alone (`a job deadline cancels it on its own (observed
  through task all)`), asserts `#1 cancelled at $LIMES_SESSION_DIR/log/tasks/1.out`, and still
  passes the journal/ledger `timed_out` check through that all-only observation; journal
  `task.requested` carries the requested
  `workdir` (the `jq` path is `.data.workdir`, here `"sub"`); `task all` names a finished shell
  task's log path once (`#1 exited with code 0; log $LIMES_SESSION_DIR/log/tasks/1.out`), shows
  a finished agent task with its session path (`#1 finished: the child did its work at
  $LIMES_SESSION_DIR/agents/agent-1`), and shows a running task and a cancelled task with
  `$LIMES_SESSION_DIR/log/tasks/1.out` (`#1 running at ...` / `#1 cancelled at ...`); and an
  all-background batch starts both commands as `[task N] at $LIMES_SESSION_DIR/...` with both
  logs carrying their output and `task all` listing both batch tasks with their log paths.
  The host stop test now waits for `host.pid` before `limes stop` (load-robust under a busy
  suite).
  **Freehand alignment.** The prompt was made factual — capabilities, defaults, bounds, paths
  and wire shapes, not workflow advice: "A local shell task's workdir" (grammar), "Each exec is
  a fresh shell in the task workdir: cd and environment exports do not persist to the next
  command", "a command changes directory or environment with cd or inline assignments",
  "timeout_s sets its deadline" and "A foreground command belongs to the turn; a task outlives
  it"; the "combine them in one line", "use the task action…", "rather than polling" and "send
  two replies" advice is gone. The wire errors match: `bad-batch-mix` ends `mixed batches are
  rejected`, `bad-background` ends `apply only to a single foreground exec` and
  `bad-batch-background` reads `a batch has no top-level background: background belongs on each
  command`. The boundary is recorded as the **Freehand check (agent shell contract)** in
  [architecture](architecture.md#agent-shell-contract) (what stays with the model, what the
  environment enforces, fact vs policy, what the model can see, deliberately not added).
  `timeout_s` 120 is a default when the model did not choose, not a fixed command policy;
  `timeout_s` is clamped to 1–86400.
  `tests/local_sandbox_tests.sh` +15 bwrap assertions (63 `ok` lines with bwrap) pin the sandbox
  side: a shell task's `workdir:"sub"` runs where it was given (`TASK-PWD=.../sub`), the
  session root stays hidden from it (`TASK-META-HIDDEN`), and an escaping workdir
  (`../state/sessions/...`) is rejected without touching the session root; six nested-layout
  assertions run the nested CLI layout (`$work/.limes/sessions/nested` with a session marker
  and a home secret) and verify the run and summary, the workdir as command
  cwd, session records and home state hidden, `$LIMES_TRANSCRIPT` readable inside the hidden
  home, and the workdir still writable; and six same-home assertions run the `LIMES_HOME ==
  workdir` layout (`workdir` and home both `samework` with `sessions/same`, `human/`, `audit/`,
  `files/`, `tools/`, `console.db` and a model-owned `keep.txt`) and verify the run and summary,
  the workdir as cwd, session records + private home trees + `console.db` hidden,
  `$LIMES_TRANSCRIPT` readable, and the model's own `keep.txt` writable. One Rust host unit test
  (`plain_exec_deadline_timeout_keeps_partial_output`) asserts the exact timeout output
  `before\n[killed after 1s timeout]` (no blank line) outside the shell harness; the bwrap unit
  tests pin `BwrapPlan::build` refusing a workdir
  equal to/inside the session directory or a symlinked workdir/session directory, and the
  extended `a_session_inside_the_workdir_is_bound_after_the_workdir` test pins `hidden_paths`
  (whole home when strictly inside the workdir; when `LIMES_HOME == workdir`, every existing
  private home tree is hidden while `keep.txt` is not; nothing for an outside home),
  `hidden_files` (`console.db*`/`host-bridge.json` → `--ro-bind /dev/null <path>`), the work
  bind → home tmpfs → memory bind order, and that the session root itself is never bound; and
  `kernel/src/prompt_test.mbt` pins the prompt wording, with assertions extended for the
  residual closure and Freehand alignment (fresh `bash -lc` per exec, no persisted
  `cd`/exports, closed stdin, `timeout_s` default 120, 1 MiB output cap +
  `[output truncated at N bytes]`, `$LIMES_SESSION_DIR/log/tasks/1.out` "readable with a normal
  command; a remote provider's path may be a URL", the workdir-inside rule with `..`/symlinks
  refused, the local-runtime `$LIMES_WORKDIR` qualification, remote shell absolute sandbox
  path, the batch all-foreground or all-background rule, the local shell timeout ending
  cancelled like a cancel with `[killed after Ns timeout]`, `background:true` shorthand,
  foreground-only `stop_on`/`hang_s`/`stream`, the batch/task field rules and "When the host
  allows it" for the process namespace; and asserting the prompt does **not** contain "send
  two replies", "combine them in one line" or "set timeout_s to the time it deserves"). The
  protocol tests replaced the old "a batch ignores exec-level stop_on, hang_s and stream"
  expectation with strict-rejection coverage plus accepted forms (homogeneous all-background
  and all-foreground batches, per-command batch `background`, task `workdir`, `workdir:null`
  and foreground `background:false`/`null`).
  **Strict fields (nothing silently dropped).** Single/multi `exec` and batch top-level
  `workdir`/`env` are rejected `bad-workdir`/`bad-env`; per-command batch `workdir`/`env` are
  rejected with the same codes naming the command; batch-level or per-command
  `stop_on`/`hang_s`/`stream` → `bad-batch-watch`; batch top-level `background` →
  `bad-batch-background: a batch has no top-level background: background belongs on each
  command` (per-command `background` remains supported); a batch that mixes
  background and foreground commands is rejected as `bad-batch-mix: a batch is either all
  background or all foreground; mixed batches are rejected` (homogeneous all-background and
  all-foreground batches are accepted, and the prompt states the all-or-nothing rule); a task/job/subagent
  `background` → `bad-background`, its stop fields → `bad-task-watch`, its `env` → `bad-env`;
  a non-spawn task op (`poll`/`wait`/`cancel`/`all`) with a non-null `workdir` is
  rejected as `bad-workdir: workdir belongs on a task spawn, not on op <op>`; `done` rejects
  known action extras with `bad-workdir: done has no workdir field`, `bad-env: done has no env
  field`, `bad-background: done has no background field` and `bad-watch: done
  has no output watcher; stop_on, hang_s and stream belong on an exec`; a non-boolean
  `background` on an exec or batch command → `bad-background: background must be true or
  false`; a non-string task `workdir` → `bad-workdir: workdir must be a string path`. Watch
  fields (`stop_on`/`hang_s`/`stream`) on a batch, task, background exec or `done` are
  rejected **by presence**, including `null`/`false`/empty (`bad-batch-watch`/`bad-task-watch`/
  `bad-background`/`bad-watch`); `background:null` and `workdir:null` still count as absent;
  on an exec (or batch command) `background:false`/`null` is still a foreground exec, while a
  task rejects any non-null `background`; a single exec's stop fields with `null` still get
  their typed rejections (`bad-stop-on`/`bad-hang`/`bad-stream`). A rejected reply runs no
  command.
  **Task `workdir` containment.** Both local shell and agent tasks resolve `workdir` relative
  to the session workdir, accept an absolute path only when it is already inside it, create missing
  directories one component at a time, and refuse `..`, root/prefix components and symlinked
  components (`resolve_task_workdir`); agent tasks resolve synchronously in `spawn_agent`
  before the task is recorded, so a rejected task has no meta/ledger row, task directory, log or
  file; the tested escape paths also create no workdir. This closes the bwrap escape where an
  unrestricted shell-task `workdir` could bind the session root or an arbitrary host directory
  read-write. `BwrapPlan::build` additionally refuses a workdir equal to/inside the session
  directory or a symlinked workdir/session directory; the "session root unmounted" guarantee
  assumes the session directory is outside the bound workdir (the deployment's `/state` vs
  `/work`).
  **Nested or same `LIMES_HOME`.** The CLI convenience `LIMES_HOME=$work/.limes` puts the home
  (and session root) inside the bound workdir; `hidden_paths(workdir, session)` now hides it
  with a fresh tmpfs instead of exposing it through the workdir bind: when the home is strictly
  inside the workdir, the whole home is hidden (`--tmpfs <home>` after the workdir bind) and
  only `memory/`, `log/tasks/`, `skills/` and read-only catalogs are bound back inside. When
  `LIMES_HOME` *is* the workdir (the workdir itself cannot be hidden), every existing private
  host home tree — `sessions/`, `human/`, `audit/`, `files/`, `uploads/`, `workspaces/`,
  `ephemeral/`, `mcp/`, `tools/` — is hidden with a fresh tmpfs, and existing host home files
  `console.db`, `console.db-wal`, `console.db-shm` and `host-bridge.json` are replaced with a
  read-only `/dev/null` bind (`--ro-bind /dev/null <path>`); the model's own files in the
  workdir (e.g. `keep.txt`) stay visible and writable. The current session's `memory/`,
  `log/tasks/` and `skills/` are bound back inside the hidden `sessions/` tmpfs, and MCP
  catalog/skills read-only binds under hidden trees still rebind. A home outside the workdir
  (deployment `/state` vs `/work`) or a workdir inside the home needs no hiding.
  `BwrapOptions.hide_paths`/`hide_files` carry the paths, and `Layout` tracks hidden roots (and
  `hide_file`'s `/dev/null` ro-bind) so binds/`--dir` inside the tmpfs are emitted correctly and
  the session root itself is never bound. **Residuals:** the hidden directories appear as empty
  mountpoints (contents hidden); root files not in the known private list remain workdir
  content; and entries in the workdir named like those private home trees or host home files
  are treated as host state and hidden, so a model file with one of those names is hidden too —
  keep `LIMES_WORKDIR` separate from `LIMES_HOME` for a clean model tree. Under the Freehand
  check the model's own workdir files remain, and host state is hidden regardless.
  **Background shell task timeout (local runtime).** A **local** background shell task that
  reaches its own `timeout_s` still ends `Cancelled` on the WIT wire (the lifecycle is pinned;
  WIT has no timeout state), but the timeout is a durable host fact in three layers: (1) its
  log ends with `[killed after Ns timeout]` after the partial output, so a timeout is
  distinguishable from an explicit cancel or a person stop; (2) the **task ledger**
  `log/tasks/index.jsonl` end event gets `"timed_out": true` when the task's own deadline fired
  (absent for an explicit cancel or person stop; replayed from the ledger on resume); (3) the
  **session journal** `task.finished` gets `"timed_out": true` when the terminal is observed
  (poll/wait/cancel/all), with `status` remaining `cancelled` and detail empty (absent otherwise);
  `Tasks::timed_out(id)` feeds it. An explicit cancel leaves **no** timeout marker
  (`an explicit cancel leaves no timeout marker in the task log`) and no `timed_out` in the
  journal or task ledger (`an explicit cancel records no timed_out in journal or task ledger`);
  the prompt states "A local shell task timing out ends cancelled like a cancel; its log ends
  with `[killed after Ns timeout]`". `timeout_s` defaults to 120 when unset and is clamped to
  1–86400. **Marker formatting** is uniform: a factual marker is appended without doubling a
  trailing newline or adding a leading newline on empty output (`before` → `before\n[marker]`,
  `before\n` → `before\n[marker]`, empty → `[marker]`), for plain/batch/watch/human/pattern
  stops and task logs alike; a timed-out task log is `before-task-timeout` then
  `[killed after 1s timeout]` on the next line with no blank line (`wc -l` = 1; the Rust
  timeout test asserts the exact output). Remote timeout state/log is provider-side:
  OpenSandbox maps exit 124 to `Done` and the host appends no marker, `timed_out` or URL log.
  **Model vs host fact (Freehand).** The model still sees only its log marker and `Cancelled`
  state; the ledger/journal `timed_out` facts are host-owned (person-readable, not model-visible
  through the shell). The model acts on the marker/state; the host records the fact and makes no
  auto-retry, auto-cancel or stop decision (see the Freehand check in
  [architecture](architecture.md#agent-shell-contract)).
  **`task all`, journal and `$LIMES_WORKDIR`/remote edges.** `task all` prints a finished
  shell task's line as `#1 exited with code 0; log $LIMES_SESSION_DIR/log/tasks/1.out` once
  (no duplicate `at`), a finished agent task as `#1 finished: <summary> at
  $LIMES_SESSION_DIR/agents/agent-1`, and running/cancelled tasks with their log paths
  (`#1 running at $LIMES_SESSION_DIR/log/tasks/1.out`, `#1 cancelled at
  $LIMES_SESSION_DIR/log/tasks/1.out`); an all-background batch lists both tasks with their
  log paths. `task all` also records terminal `task.finished` facts (including
  `"timed_out": true` for a local timeout) for every terminal local or remote task it observes,
  through the same `journaled_tasks` seen set as poll/wait/cancel — whichever call observes a
  terminal first writes it, so a listing-only model still leaves the outcome in the journal; a
  remote task observed through `task all` records its status but never `timed_out`.
  Journal `task.requested` records the requested `workdir` (null or string; the `jq` path is
  `.data.workdir`, pinned by `journal task.requested carries the requested workdir`). The
  resolved actual directory is recorded in a local shell task's `exec_log` and in an agent
  task's child command facts only when the child runs commands; `task.started` has no
  `workdir`, and a remote shell task's provider `cwd` is not recorded. `command_env` sets
  `LIMES_WORKDIR` to the command's actual absolute workdir for local plain exec, shell tasks
  with a `workdir`, and the child commands of an agent task, so it matches `$PWD` on the local
  runtime. A remote shell task's `workdir` is POSIX: the value is trimmed, `None`/blank means
  absent, and anything not starting with `/` — a relative path or a Windows-style `C:\work` —
  is refused (`a remote shell task's workdir must be an absolute path in the sandbox`); there
  is no local containment/creation check, and the absolute path is handed to the provider as
  `cwd` (OpenSandbox `command_body` pins the override; real OpenSandbox integration stays
  deferred). A remote provider may keep its own environment values (only `$LIMES_TRANSCRIPT` is
  injected) and its own timeout state/log URL (OpenSandbox maps exit 124 to `Done`; no host
  marker). `spawn`/`wait`/`all` render local task `at`/log paths as `$LIMES_SESSION_DIR/...`
  (absolute/URL values stay as given); the prompt tells the model the local log is readable
  with a normal command while a remote provider's path may be a URL. Honest residual edges are
  listed in [limitations](limitations.md#runtime-loop-and-sandbox): exec/batch still take no
  per-command `workdir`/`env` (sending either is rejected); batch/task stop fields are not
  supported (rejected); remote shell `workdir` is provider-defined and POSIX absolute-only, with
  no local containment/creation and a provider that ignores `cwd` keeps its session workdir; remote
  `$LIMES_WORKDIR`/`$LIMES_SESSION_DIR` may differ; a local background shell task's wire state
  stays `Cancelled` on timeout while its log marker, task-ledger end event and journal
  `task.finished` carry the timeout fact (a remote timeout is provider-side, with no host
  marker or `timed_out`); a
  nested `LIMES_HOME` is hidden with a fresh tmpfs (whole home when strictly inside the
  workdir; when `LIMES_HOME == workdir`, existing private home trees get a tmpfs and existing
  `console.db`/`console.db-wal`/`console.db-shm`/`host-bridge.json` get a read-only `/dev/null`
  bind, while the model's own workdir files stay visible; hidden dirs appear as empty
  mountpoints, root files outside the known private list remain workdir content, and a model
  entry named like one of those private trees/files is treated as host state and hidden too —
  keep `LIMES_WORKDIR` separate from `LIMES_HOME` for a clean model tree);
  remote `Task.at` is a provider URL; plain/batch truncation
  keeps head and tail while streaming keeps only the tail; no PTY/interactive stdin; and `&`
  jobs are still not a lifecycle.
- **The session reader parity corpus.** `tests/fixtures/sessions/` holds five session
  directories (`basic`, `legacy`, `malformed`, `subagents`, `empty`) and one golden record per
  case; `crates/session/tests/parity.rs` and `console/session/parity_test.mbt` both assert they
  reproduce every golden, so the terminal's reader and the console's reader cannot drift apart
  silently ([ADR 0023](adr/0023-two-readers-one-contract.md)).
- **The harness set.** The host suite loads a second component
  (`LIMES_HARNESSES`), proves both loops run in one session with the same five imports,
  proves each child's prompt describes the loop it actually runs, that the task ledger records
  which harness ran which subtask, and that a run without the variable offers only its own loop.
  The session records are checked too: the root names `minimal`, each child names its own
  harness, and each `component_sha256` equals the digest of the component file that ran.

- **Harness-conformance checks**: the same script runs against both shipped loops and
  asserts the runtime's promises hold on either — the status footer the prompt promises, the
  human channel, the terminal `done`, the record naming the loop, the ceiling stopping it, a
  streaming `stop_on` command that ends early with the pattern marker and exit 124, and a
  prompt that describes the policy it actually runs (plus the plan checkpoint landing on its
  cadence and not on the minimal loop).

- **Capability checks**: the boundary is measured, not assumed — a command under a
  different identity cannot read the provider key or another session's state, a closed
  loopback port is refused, an agent task without a harness (or with one this run does not
  offer) is refused with the offered set named, and a shell task may not name one. Four
  postures the runtime does not itself enforce (same-uid `/proc`, cross-session files, no
  egress policy, and the unauthenticated loopback gateway) print as explicit gaps, and
  `CAPABILITY_STRICT=1` turns them into failures.

- **The CLI suite**: one run one session, `sessions`/`show`, the refusal of a second task,
  session ids that try to leave the sessions directory (including one arriving inside a bundle,
  which must be refused *and* must leave the directory it named untouched), an error naming its
  cause rather than only its action, `show` printing a readable time, and the stdout-is-the-
  summary / stderr-is-progress split with `LIMES_QUIET=1` silencing the latter,
  `ship`/`adopt` including a damaged bundle, one-owner-per-session locking, `prompt`/`version`
  coming from the component, `sessions --json` being parseable, `doctor` naming where the credential
  lives (and warning when the model can read it), and the component pin: a wrong
  `LIMES_AGENT_SHA256` refuses to start (naming the pin), the right one runs, and `doctor`
  prints the hash. `watch` follows a running command's live output: a chunk written before
  the command ends shows up in text mode while the session is still running, `--json` stays
  parseable line by line, and the final command row is still printed afterwards.
- **The HTTP surface**, against a local mock endpoint: request shape, usage decoding, errors.
- **The model layer** (the 23-test LLM suite): a 429 is retried and `Retry-After` honoured, a
  400 is not retried and is classified, a truncated reply becomes a correction instead of a
  dead run, and `context overflow keeps memory and retries with a bounded request` =
  `yes|no|yes|yes|7` (five exec turns then a 400 overflow then done: `kept-early` stays in the
  transcript, is omitted from the recovery request, the factual `[harness]` note is in both,
  and 7 requests are made; the run exits 0 with summary `recovered without deleting memory`;
  the transcript is unchanged and the next request is a bounded view of system + the most
  recent 8 messages). A **second-overflow** scenario answers `context-overflow` twice (full
  request, then bounded recovery request): the run exits 1 with stderr `the model call failed:
  context-overflow`; the transcript still keeps every message including `kept-early` and one
  `[harness] ... omitted from this request only` note; the recovery request lacks `kept-early`;
  and exactly 7 requests were made (no third attempt) — `a second context overflow fails the
  run with the typed error` (`1|yes`) and `a second overflow keeps memory and makes no third
  request` (`yes|yes|no|7`). The Anthropic
  shape sends `system` at the top level with `max_tokens` and reads its blocks/usage, and
  `limes models` reports the endpoint's context windows. Memory ownership and the
  bounded-request fallback are the
  [Freehand check (agent loop)](architecture.md#freehand-check-agent-loop); there is no
  threshold compaction, automatic summariser or old-message deletion, and a failed run keeps
  the model's memory and fails honestly.
- **Workspace hygiene**: the scanner catches `.env*`, private keys, `.npmrc`,
  `.git-credentials`, key material and a token in `.git/config`; it stays silent on a clean
  tree, skips `node_modules`, and `deploy/container/run.sh` actually consults it (pinned, because a
  scanner nobody calls is a library).
- **Deployment**: the manifests agree with the runtime — the key is in the
  gateway and never in the agent, the agent is keyless, the done-file handshake is on both
  sides with one shared volume, every container drops all capabilities, the Pod does not
  automount a service-account token, the opt-in NetworkPolicy selects that Pod and excludes
  the cloud metadata address, no literal key is committed, and no deployment doc claims the
  session record cannot be rewritten.
- **Deployment state** (`scripts/check-deploy-state.sh`): every shipped manifest keeps
  the session record under `/state` and the workspace at `/work` (including the read-only
  ephemeral compose override), the state volume is declared where the host needs it, and the
  agent's side of the done-file handshake is intact.
- **The credential gateway**: the key is added by the gateway and absent from the
  agent, an OpenAI body carries the injected tags, the Anthropic shape gets `x-api-key` and
  a version header, a 429 is passed through rather than retried twice, an unreachable
  provider is a 502 with no credential in the body, `/v1/models` is forwarded with the
  credential, `/health` answers, an unknown path is a 404, a gateway with no key refuses to
  start, a run with no key and no gateway fails with a message naming the alternative, the
  same run completes through the gateway, `doctor` says where the key lives without printing
  it, and a one-shot deployment can finish: the gateway exits when the session's done file
  appears instead of serving forever. The offline HTTPS leg (`gateway/tests/tls_smoke.sh`,
  in `just check` and `just gateway-test`) runs a loopback HTTPS mock provider with a
  throwaway self-signed certificate trusted through `SSL_CERT_FILE`: the gateway must survive
  `dlopen("libssl.so.3")`, add the key, forward the body over TLS and return 200; a loader
  crash (136/139) fails loudly.
- **Skills**: a catalog is scanned into `<session>/skills/index.json` with names,
  descriptions and absolute paths; a missing or unreadable catalog is a soft failure that
  never stops a run; a directory without a `SKILL.md` or a broken frontmatter falls back to
  the directory name; the prompt names the index exactly once and contains no skill content.
- **The durable journal**: the host writes a hash-chained journal of session, LLM and command
  facts; `limes run --session <id> --resume` marks started-without-finished operations unknown
  and passes a factual recovery briefing without executing a next action. `--resume <new task>`
  builds the same briefing and **includes the new task** as this run's task (original task from
  the first `session.started` fact, falling back to `meta.json`; the task has no
  retry/replay advice; `session.resumed` records the prompt as its task fact; a legacy
  no-journal run writes `session.started` with the new task). A legacy session
  with **no journal** still runs the new task and states explicitly that no journal exists; a
  bare `--resume` with no task still errors. Events carry schema
  `v: 1` (an older line without it reads as 1; the chain covers raw bytes); `session.resumed`
  records `resume_count`, stated as a fact in the briefing; command facts include workdir and
  duration in ms. Waits are facts: `task.wait` records the waited task, `timeout_s`,
  `waited_ms` and returned state; a sub-agent's `session.started` records `parent` and
  `parent_call_id`. `limes journal <id> --summary` prints a deterministic read model (counts,
  resumes, unknowns, waits, last checkpoint), and both summary and briefing pair
  started-without-finished operations by call id and, for tasks, task id. A checkpoint carries
  recovery-start facts as of the writing turn (`resumeCount`, `pendingCalls`, `waitingTasks`),
  reported when present; an older checkpoint renders unchanged. The suite covers journal
  creation, explicit resume, unknown-command facts, `--resume <task>` (briefing + new task,
  unknowns stay unknown, no recommendation words) and the no-journal legacy case (new task
  runs with an explicit "no journal exists" fact; bare `--resume` errors), background task
  started/finished without
  duplicate terminal records, wait facts, sub-agent parent facts, checkpoint recovery facts
  re-derived independently, checkpoint verification wired into resume (stale checkpoint
  reported, falls back to inbox offset 0), human delivery facts (`human.message`, no
  re-delivery when a verified checkpoint covers it), checkpoint digest verification and
  torn-tail detection.
- **Storage layers (ADR 0037)**: `tests/journal_tests.sh` runs the real host
  `--resume <task>` path (briefing + new task in the transcript, unknown operations stay
  unknown, no `should`/`recommend`/`safe to retry` words, `session.resumed` task fact, legacy
  `session.started` with the new task) and
  the legacy/no-journal path (new task runs with an explicit "no journal exists" fact; bare
  `--resume` still exits non-zero). `console/core` blackbox tests cover the audit-sink port
  (in-memory capture, no-sink predictable failure/warning) and provider/MCP control built
  from core domain records (no `@db` rows). `console/server/audit_sink_wbtest.mbt` installs
  the repository-backed sink and asserts the `console_audit` rows, schema-v6 `detail`,
  nested-home creation, idempotent reinstall and best-effort-vs-error failure behaviour; the
  append-only UPDATE/DELETE trigger assertions remain in `console/db/db_wbtest.mbt`.
  `console/launcher` tests cover `SessionSpec.resume` → `--resume` in the socket
  and legacy argv, the K8s Pod manifest refusing a resume spec, the socket continuation
  setting resume only for the person-triggered path, and the managed toolhost create body
  and local argv (state bind rw at `/state`, `LIMES_TOOLHOST_STATE=/state/idempotency.json`,
  launcher user, rootless Podman keep-id, no host port), durable-config reuse/replace, root
  state-dir ownership and lazy start. **Phase 2 durable read model:** `console/durable`
  (`durable_wbtest.mbt`, 13 tests) covers SHA-256 vectors, a valid journal (events, kinds,
  unknown starts, waits, chain facts), finished/task-finished resolution, missing journal
  (`available:false`), torn/malformed tail warnings with earlier events readable, a modified
  hash byte, legacy/future schema versions, checkpoint `verified`/`stale` (digest and ahead)/
  behind/missing/invalid, never repairing bad shapes, the newest-N event bound with
  summary/checkpoint over all, read-only non-mutation of journal/checkpoint/transcript/
  directory, no recommendation wording in any state and traversal-safe ids.
  `console/server/durable_facts_wbtest.mbt` (2 tests) covers the exact GET-only route
  (`405 Allow: GET` for POST/PUT/DELETE/PATCH/HEAD), auth before 405/404, 400 traversal/
  malformed ids, the same 404 as `/events`, 200 facts/unknown op/verified and stale
  checkpoints, the six-key JSON shape, raw event spelling, no token/audit row/file writes,
  trailing-slash/sibling 404 and no-policy words. **Phase 3 repository layer:** the `@db`
  calls, row mapping and use-case transactions live in `console/repo`; `console/server` and
  `console/launcher` call `@repo` (behavior covered by the existing registry/projects/
  files/git/tool/MCP tests, with tests updated only where record types moved).
  **Wave 3 — core filesystem closure:** production `console/core` is now filesystem-free
  (`@fs` only in core test files; `moonbitlang/x/fs` is a test-only import), and
  `scripts/check-console-layers.sh` (in `just check`, **7** `ok` lines, **94** production
  files / 8 manifests after wave 5's net −1: launcher lost `secrets.mbt` and `tools.mbt`,
  durable gained only `tools.mbt` because `secrets.mbt` already existed; 95 after wave 4's
  three outbox files; 92 at wave 3) adds core's no-`@fs` rule while allowing `@db`/`limes/console/db` only
  in `console/db` and `console/repo` (plus server/launcher test-only manifest blocks), keeping
  core and durable off both, and holding the server/launcher direct-`@db` ceilings at **0/0**
  (was 131/28). Core keeps policy/validation/records and three composition-installed ports
  (`ConsoleAuditSink`, `McpCatalogSink`, `SecretReadPort`); the file adapters live in
  `console/durable` and import no core: `retention.mbt` (6 tests — the moved sweep; only
  `ephemeral/`, never `sessions/`; `EPHEMERAL_DIR`/`DAY_SECONDS`/`RETENTION_INTERVAL_SECS`/
  `cutoff_for`/`candidates`/`prune`/`log_report`/`run_periodically`/`now_seconds`/
  `utf8_byte_compare`), `usage_ledger.mbt` (3 tests — `read_usage_ledger` with Rust-style
  errors, missing = empty; core keeps the pure `sum_spend`/`sum_spend_text` and the server
  composes them), `mcp_catalog.mbt` (3 tests — `<home>/mcp/catalog.json` and
  `catalogs/<session>.json`, raw candidate list, exposed as `mcp_catalog_sink()`), and
  `secrets.mbt` (2 tests at wave 3 — `secret_health`/`secret_read_sync`; values never
  logged/DB; wave 5 moves the write/delete side here, below). `console/server`'s
  `build_state` installs the audit sink, the durable MCP catalog sink
  (`install_durable_mcp_catalog_sink()`) and the durable secret read port
  (`install_durable_secret_read_port()`); its retention handlers use `@durable`,
  `enforce_spend_quota` composes `@durable.read_usage_ledger` + `@core.sum_spend_text`, and
  `mcp_registry`/`mcp_discovery`/`registries` keep calling core methods/`secret_*` through the
  installed ports; `console/src/main` uses `@durable.run_periodically`. At wave 3 the security
  gate allowed durable writes only for `console/durable/{retention,mcp_catalog}.mbt`, removed
  the core file-write allow-list entries and checks retention-only-ephemeral on
  `console/durable/retention.mbt`; wave 5 widens that allow-list to
  `console/durable/{retention,mcp_catalog,secrets,tools}.mbt` and scans both `@fs.` and
  `@afs.` writes. Core tests drop retention and quota-file cases and test the secret port with
  a fake plus filesystem-free validation (core 73→66, durable 13→27; MoonBit total 813 at
  wave 3). **Wave 4** adds the outbox/reconciler first slice described below (+18 tests: db
  +9, repo +2, server +7; no shell count change), raising the MoonBit total to 831.
  **Wave 5 — Phase 2a (2026-12-28): secret store + tool artifact store move to durable.** The
  console secret store is wholly owned by `console/durable/secrets.mbt` (existing sync
  `secret_health`/`secret_read_sync` plus moved `secret_id_prefix`/`secret_id_length`/
  `is_secret_id`/`secret_write`/`secret_delete`; async calls use `@afs`, read/health stays on
  `x/fs`; exact bytes, private `0600` temp + atomic rename, dir `0700`, invalid-id/symlink/
  non-dir refusals, idempotent delete that unlinks symlinks; **no secret value appears in an
  error sentence, log, DB, audit or catalog**, and the stable missing/invalid-id/symlink/
  non-regular/no-dir errors (and idempotent missing delete, which returns `Ok`) never include
  the secret-file path — some underlying `x/fs` errors on read/write/chmod/rename/delete may
  include the operation path, and secret-directory setup errors quote `<secrets_dir>`).
  `console/launcher/secrets.mbt` and its tests are deleted and the launcher's unused async
  `secret_read` is gone; `console/server/registries.mbt` calls `@durable` for the moved
  functions and core's `SecretReadPort`/pure `secret_id_is_valid` are unchanged. The tool
  artifact store + manifest validation moved from `console/launcher/tools.mbt` to
  `console/durable/tools.mbt` (same public API/type/constant names, behavior, error text,
  `0755`/`0644` modes and `<home>/tools/` layout; private launcher helper copies kept inside
  durable); `console/server/tool_control.mbt` and `mcp_registry.mbt` call `@durable` (server
  keeps `@launcher.now_seconds`/`random_id`/`sha256_hex`), and the launcher's
  `toolhost_wbtest.mbt` imports durable test-only for `tools_active_nonempty`. No core, repo,
  DB or spawn imports in production durable; `console/durable/moon.pkg` aliases
  `moonbitlang/core/async/fs` as `@afs` and adds `x/crypto` plus test-only `async/process`
  (for `stat -c %a` mode checks). **Move accounting:** launcher −10 tests (tools −6, secrets
  −4), durable +10 (tools +6, secret write/delete +4; durable secrets total 6 including the 2
  read/health tests); MoonBit stays 831 and shell 1931; layer gate 7 `ok` lines, 94
  production files / 8 manifests. No schema/API/route/audit action/WIT change; secrets stay
  out of DB/audit/logs/argv/catalog/errors and at wave 5 tool active dirs remain explicit-boundary
  (not outbox-backed; **wave 6 adds the `sync_tool_active` projection below**); the toolhost stays runtime and reads `<home>/tools/active` read-only.
  No writes go to journal/checkpoint; catalog/retention/secret/tool-artifact writes are
  explicit-boundary durable maintenance (catalogs also driven by open outbox rows and the
  person-triggered reconciler), not policy, advice or automatic retry, and `unknown` stays
  unknown. At wave 5 only MCP catalog projections are outbox-backed: other cross-store writes still use
  explicit-boundary materialization + rollback-on-known-error; the **remaining** main file
  store (`files.mbt` incl. `artifact_manifest.mbt`, `human_files.mbt`, `git.mbt`, `skills.mbt`)
  and toolhost lifecycle still live in `console/launcher` (Phase 2 remainder — Phase 2 is not
  complete), tool manifest validation now lives with the durable store rather than core (core
  policy/validation target debt), the target repository/runtime/durable ports for the
  remaining operations and the Postgres seam remain Phase 3, and there is no journal UI.
  **Wave 6 — Phase 4b (2026-12-28): tool active-directory outbox + DB-first revoke.** The second
  outbox-backed projection is `<home>/tools/active/` (`sync_tool_active`, target `tools/active`;
  schema stays **v7**, no table/index/migration change). `activate_tool`/`revoke_tool` enqueue
  **two rows each in one transaction** (`refresh_mcp_catalogs` first, then `sync_tool_active`,
  same `created_at`/reason; failure of either rolls the tool/grant/revocation and both rows
  back); the other four mutations enqueue one refresh row. `console/durable/tools.mbt` adds
  validated candidate read (`read_tool_candidate_artifact`: id pattern, lstat chain no symlinks,
  regular/cap/UTF-8/manifest/digest checks, writes nothing; operator grant uses it instead of the
  server's direct `@fs` reader) and full idempotent active-dir sync (`sync_active_tools`: names and
  duplicate name/id validated up front — tool-id format is checked when the candidate is read;
  **each candidate manifest `name` must equal the desired active name** (mismatch is a per-tool
  error with last-good preserved, others proceed);
  non-desired entries including stale/orphan/hidden `.tmp-*`/`.old-*` removed first with symlinks
  unlinked, never followed; desired tools materialized atomically `0755`/`0644`; per-tool errors
  joined; last-good active dir preserved; symlinked/non-directory roots refused; empty specs
  create no `tools/`/`active`; candidates never deleted). Server `mcp_registry.mbt` adds
  `load_active_tool_specs`/`sync_tool_active_dirs`/`refresh_tool_active_dirs` and the package-level
  **process-local** `@async.Mutex` `tool_active_lock`; `tool_control.mbt`
  reads candidates through durable for grant, pre-materializes before DB (candidate/materialize
  failure → 500, DB pending unchanged; **DB failure rolls back through a DB-derived active-dir
  refresh — pending orphan removed, other active tools preserved, no blind remove-by-name — and
  returns 500**), syncs after
  committed activation/auto-activation (warn/failed fact, never a post-commit 500) and revokes
  **DB-first** (DB failure leaves the dir untouched/500; committed revoke with sync failure
  returns 200, DB revoked, catalog still removes the tool when its refresh succeeds, failed
  `sync_tool_active` row retried at startup/reconcile; a sync failure never becomes a post-commit
  `500`, while a control-event/DB-read failure after commit can still be a `500`; the old pre-DB `remove_active_tool` is
  gone). Grant, auto activation and revoke run in locked critical sections that acquire
  `tool_active_lock` **before** the pending/live status check and hold it across candidate
  read/pre-materialize, DB commit and active-dir sync + marks (concurrent second grant → one 200,
  one 409; stale DB snapshot cannot re-materialize a revoked tool or mark newer rows done).
  `console/server/outbox.mbt` reconciler handles `sync_tool_active` (load DB active tools →
  durable sync → mark only the group's ids, with the load+sync+mark sequence under
  `tool_active_lock`; load/sync failure is a `200` failed fact; only
  outbox-table read/mark/summary errors are 500; both actions at most once per batch; no DB
  facts/grants/toolhost/audit/journal changes, no toolhost start/stop). Startup runs
  `refresh_tool_active_dirs` (self-locking) **before** the existing lazy toolhost start/refresh check (repairing
  DB-active dirs and removing orphans first; sync itself never starts/stops a toolhost, but the
  existing lazy rule may then start the managed toolhost when active dirs remain nonempty on the
  socket backend; external override/Noop unaffected; **a failed startup sync does not block the
  lazy rule**), then provider reload, catalog refresh and
  the startup report; fresh-home baseline stays one done `toolhost` row and no `tools/`/
  `tools/active` dirs; warning text now ends `retries host-owned projection writes (MCP catalogs,
  tool active dirs)`. Freehand: DB active rows decide the desired set; candidates authority;
  active dirs derived/non-authoritative; last-good preserved; missing candidate failed fact; no
  secret/argv; model cannot write the store; person-triggered reconcile only; no background loop.
  Compatibility: an older wave-5 v7 console treats `sync_tool_active` as an unknown action failed
  fact and does not maintain active dirs (no data loss; keep the pre-upgrade backup). **Residual
  risks:** a persistently failing revoked active-dir removal can leave a stale dir a
  hot-reloading toolhost may still serve until a boundary/reconcile succeeds (catalog no longer
  advertises it; failed fact visible; a person can retry); last-good active bytes for a DB-active
  tool can still be served while its candidate read fails; `lstat` non-not-found errors are treated
  as `Unknown`/absent (host-FS EACCES/EIO edge; a sync could mark done with inaccessible
  remnants); a failed startup sync does not block the lazy toolhost start; candidate read is
  lstat-then-read (host-tamper TOCTOU); the toolhost scans hidden/symlinked entries
  (pre-existing); the lock is process-local only (no cross-process lock); if the catalog refresh
  also fails the old catalog remains (failed refresh row); the pre-existing toolhost
  start/stop-before-row gap remains. Test accounting: db +1, repo +1, durable +5, server +9
  (`outbox` 7→13 and `tool_control` 6→9); console **560**, native **622**, MoonBit **849**; shell
  **1931**/Node **151** unchanged; production files **94**, layer gate 7 `ok`/94/8, security gate 6 ok/94.
  (Wave-6 figures; the agent bash basics closure and its P0/P1 containment, residual-closure,
  nested-bwrap, Freehand-alignment, timeout-fact, home==workdir private-state-hiding and
  agent-kernel edge follow-ups after it add 1 kernel prompt
  test, 1 Rust unit test, 31 `tests/host_tests.sh` assertions, 15
  `tests/local_sandbox_tests.sh` bwrap
  assertions and 2 `tests/llm_tests.sh` checks
  — current totals **850** MoonBit / **266** Rust / **1979** shell, console still
  **560**, Node **151**. The **agent-kernel Freehand-alignment (memory/overflow)** follow-up
  moves the LLM suite **21→23** (same 3 overflow checks plus the second-overflow typed-error
  scenario, new labels), and the loop never trims the transcript; the protocol unknown-action
  message now names `exec, task or done` (with `job`/`subagent` legacy aliases still accepted).)
- **The tool artifact plane**: `limes-forge` builds a `.mbtx` fixture into
  `tool.wasm + tool.manifest.json`, `limes-toolhost` verifies the Wasm digest, translates the
  manifest's deny-by-default permissions into a moonrun policy, and exposes the artifact over
  JSON stdin/stdout, stdio MCP and HTTP MCP. The same suite proves a tampered Wasm is refused,
  a file read is blocked, a runaway tool is killed, output over 1 MiB fails closed, and a
  caller's `LIMES_API_KEY` never reaches the child environment. A bridge check runs
  `limes-mcp -> gateway -> toolhost` with the gateway's environment fallback and proves a
  wrong session token is rejected. The console stores the built artifact's metadata on a
  person-created MCP server row (created with a write-only secret through the API) and checks
  `GET /api/tools` returns it (name, version, both digests, owning server, session allowlist)
  behind the person token, with no URL/credential/secret path or secret id in the body, 401
  without the token and 405 `Allow: GET,HEAD` for POST; unit tests cover the registry
  validation matrix and `visibility: "session"`, which flows through lease and policy. The manifest format is checked on both sides: `limes-forge`
  validates every manifest against the schema compiled into it (`just schemas-check`;
  [schemas/README.md](../schemas/README.md)), the Rust verifier applies its own parser, and
  `tests/fixtures/schemas/tool-manifest/` is the shared verdict corpus both sides assert — a
  widened or narrowed rule fails `just check`.
- **The tool-loop closed loop**: `tests/tool_loop_tests.sh` (in `just check` and
  `just tool-loop-test`) walks the user's scenario offline with real binaries. Manual path:
  session A (`LIMES_ALLOW_FORGE=1`, shell on) writes a tool, builds it with
  `limes-forge build` and tests it with `limes-forge test`; the person creates the MCP server
  through `POST /api/mcp-servers` + a write-only secret and `limes-toolhost` serves it; the
  console writes catalogs and accepts a lease; session B (`LIMES_ALLOW_SHELL=0`,
  `LIMES_ALLOW_FORGE=0`) lists the tool, calls it through `limes-mcp` and gets the result in
  its transcript and `mcp:<server>/<tool>` in the gateway ledger, while an arbitrary command is
  refused. Phase 1 model-proposed path (ADR 0033): a pure-compute tool proposed through
  `limes_control`/`tool.propose` auto-activates (session scope by default), appears in the
  per-session catalog as `limes_tool_<name>` and is called through the gateway at the
  toolhost's `/mcp/<name>`; a capability-bearing tool stays pending, the person grants it
  via `/api/tool-proposals/{id}/grant`, and it becomes callable; reject/revoke, session vs
  shared scope, and the no-toolhost (`served:false` / not listed) fact are asserted. The **Proposals** view consumes the same endpoints (js/wire coverage below). Also
  asserted: the forge refusal (direct `limes-forge` command refused with the grant off; legacy
  unset grant still allows; tool-first + forge on still refuses arbitrary commands) and **hot
  add** (second artifact/session registered while the console process lives appears on the
  next `GET /api/tools`, updates the catalog and leases/calls through the same gateway).
  `limes-toolhost register` unit tests (`cargo test -p limes-toolhost`; contract tests via
  `just tool-test`) cover entry creation, idempotent updates, allowlist merge/dedupe,
  visibility, collision/duplicate errors, tampered-Wasm refusal, preserved unknown keys and
  `--print`; the registry *file* is no longer a console input (ADR 0035). Console package tests
  cover the DB registry (server create/update/delete, allowlist rows, reserved names, write-only
  secrets and rotations, skill import/update/delete, toolhost status; partial provider update and
  disabled-provider override semantics, duplicate-artifact `409`, MCP update rollback, inline
  `secret_set` audit, managed-toolhost `served`, and stale toolhost image/network replacement)
  and MCP wiring (DB server rows reach the catalog, gateway lease env with no provider key,
  agent per-session catalog/token/grants). Post-release adds skills lifecycle tests
  (`console/launcher/skills_wbtest.mbt`: enable/disable moves bytes, re-import re-enables,
  injected DB-trigger failures roll back earlier skills and a staged delete restores on DB
  failure), the `PUT /api/skills/{name}` API/audit path, audit failure-path coverage
  (discovery 404, inline credential write failure, unknown secret delete, provider default
  `source:"default"`, session override `{"provider":...}`) and a wire assertion that in-view
  Proposals Refresh refreshes toolhost before the list and flips `served`. `console/server/mcp_discovery_wbtest.mbt` covers
  MCP discovery response selection (JSON/SSE), error extraction, clipping and page validation
  (bad names/cursors, JSON-RPC errors). Shell `mcp_console_tests.sh` covers the partial/
  disabled/duplicate cases over HTTP, Git skill import, enable/disable/delete and explicit MCP discovery
  (`initialize` → `notifications/initialized` → `tools/list`, auth/session/protocol headers,
  pagination, SSE, JSON-RPC/401/no-credential/404 failures, disabled-server discovery, catalog
  refresh and audit; post-release checks cover `GET /api/secrets` `available`/`problem` and
  `credential_health` on providers/MCP servers when the value file is removed. Post-release
  server tests (`console/server/audit_wbtest.mbt`) cover the schema-v6 `GET,HEAD /api/audit`
  auth/order/limit/cursor and target `detail` (provider/MCP/skill/secret/toolhost, discovery
  vs manual edit, no secret values); `console/db` tests cover v5→v6 migration and cursor/limit;
  `console/core/secrets_test.mbt` covers the pure id shape and the `SecretReadPort` (fake-port
  delegation and missing-port behavior, filesystem-free); `console/durable/secrets_wbtest.mbt`
  (6 tests) covers health/read against real value files (missing/non-regular/symlink/no-dir)
  and the moved write/delete side (exact bytes, `0600`/`0700` modes via `stat -c %a`, atomic
  replacement, invalid-id traversal refusal before any path, symlink delete without following,
  idempotent delete, stable error sentences that expose no value and, for the missing/invalid-id/
  symlink/non-regular/no-dir cases, no secret-file path — some underlying `x/fs` errors may
  include the operation path and directory-setup errors quote `<secrets_dir>`). The UI wire test
  adds Proposals pending-badge/served-refresh and missing-value warnings; the container smoke
  and K8s deploy tests cover the K8s secret PVC, lease-only validation and ignored-key warning.
- **Model-proposed tool sedimentation (ADR 0033 Phase 1)**: `console/db` tests cover schema
  v4 (tables, columns, indexes, CHECKs, foreign keys, append-only `control_events` triggers),
  fresh-v7 creation, v1–v6→v7 migrations preserving rows and refusing newer versions, the
  tool/build/grant/event APIs, one-live-name / one-row-per-`(name, version)` / one-live-grant
  constraints, status transitions (`pending`→`active`/`rejected`, `active`→`revoked`), counts,
  grant revoke and failure atomicity; the ADR 0035 `console/db/registry` tests cover the seven
  new tables and their CRUD/foreign-key/default-provider/allowlist invariants.
  `console/durable/tools` tests (moved there in wave 5 from `console/launcher/tools`; 6 tests)
  cover manifest/path/digest/size validation, `permissions_empty`, the 200-live/64-pending
  quotas, candidate storage, atomic active replacement, removal on revoke, file modes
  (`stat -c %a`, Linux-only gating) and rollback.
  `console/server` tests cover `POST /mcp` (internal bearer + `x-limes-session-id`,
  missing/wrong auth 401, missing/bad session 400/403, wrong method 405 `Allow: POST`,
  `tool.propose` replies, `-32000`/`-32601`/`-32602` errors, proposals disabled), the person
  API (`GET,HEAD` list/detail and `POST` grant/reject/revoke statuses, `control_events`, no
  `console_audit` rows), catalog merge, per-session catalog writes, reserved names and
  `served`. Gateway tests cover `session_header` (only when the lease says true; external/
  legacy unchanged; caller-supplied header never forwarded). `limes-toolhost` tests
  (`crates/toolhost/tests/serve_dir.rs`) cover directory mode: usage errors, per-tool
  `/mcp/<name>` routing, wrong/missing tool name, hot add/remove/replace, invalid/duplicate
  skip with warnings, idempotency, legacy manifest mode. Golden stays 43 cases; ADR 0035 re-recorded all 43 from the candidate (0 advisory runtime-protocol diffs; `--strict-runtime-protocol` passes 43/43).
- **Builder and toolhost images**: the dev container has no container runtime, so the image
  checks run in CI's packaging job (`packaging`, one of the four parallel CI jobs). It builds
  `just image-toolhost` and smokes `limes-toolhost:dev`: `--help`; `/opt/moon/bin/moonrun`
  and `/usr/local/bin/limes-toolhost` present while `moon`, `moonc`, `gcc` and `limes-forge`
  are absent (no compiler, no builder); and a `tool-hello` fixture built into a temp directory,
  mounted read-only and run through the image with stdin `{"arguments":{}}`, prints the tool's
  output. It then builds `just image-code-moonbit` and smokes the in-image builder loop:
  `limes-forge`, `limes-toolhost`, `moon` and `moonrun` are on `PATH`, a tiny tool created
  inside the container passes `limes-forge build` + `limes-forge test`, and the glibc gateway
  artifact loads on bookworm (it refuses for want of a credential, not for a missing libc
  symbol). The job uses the CI-pinned `MOONBIT_VERSION` so builder and toolhost images share
  one `moonrun`. CI `packaging` still builds the dev images; **release now publishes the
  toolhost image** as `ghcr.io/xudaotutou/limes-toolhost` (`verify` builds the image and runs a
  `tool-hello` fixture through it, `artifacts` carries `limes-toolhost-musl`, `publish` rebuilds,
  smokes, pushes and attests it). The `limes:code-moonbit` builder image stays CI-only (not
  published), and because tags run only the release workflow, its dev check relies on main CI
  at the same commit. Locally, the binary-level half is covered by `just forge-static` + a
  static forge build of a fixture, and `just toolhost-musl` + a musl toolhost run of one with a
  copied `moonrun`.

- **The containerized console and socket launcher** (`just console-container-test`, i.e.
  `tests/console_container_tests.sh`): a Docker-host smoke (CI `packaging` and release
  `publish`), not part of `just check`; outside CI it skips cleanly (exit 0 with a message)
  when `docker`, passwordless `sudo` or the images are missing, and CI sets
  `CONSOLE_CONTAINER_TESTS_REQUIRE=1` (and `REQUIRE=1` for the mock phase) so a missing
  precondition fails. It re-execs under `sudo` when a non-root runner can, exercising the root
  bootstrap. With a temp `LIMES_HOME` and a temp config dir + `0700` secrets store (no
  `provider.key`), it runs `setup --runtime docker --image ... --console-image ... --no-pull`
  then `start --detach --no-open`, and asserts the console container has the three ownership
  labels, is on `limes-console-net` with alias `limes-console`, carries the expected env
  (`LIMES_LAUNCHER=socket`, `LIMES_LAUNCHER_PROFILE=docker`, `LIMES_LAUNCHER_HOST_HOME`,
  internal URL/token, `LIMES_LAUNCHER_PROVIDER_LEASE=1`, `LIMES_CONSOLE_SECRETS_DIR=/config/secrets`,
  `LIMES_MCP_INTERNAL_TOKEN`, `LIMES_CONSOLE_TOKEN`, `LIMES_PERSON_LABEL` when set),
  mounts state, config (ro), secrets (rw) and socket, and answers `GET /api/health`,
  `GET /api/tools`, `GET /api/toolhost` (managed status; a missing image is a soft failed
  status and the console stays healthy) and the empty person registries with the printed
  token. The console starts the managed `limes-toolhost` container when `LIMES_TOOLHOST_IMAGE`
  is present (labels, network, `/tools` read-only, no host port, fixed command) and records
  the managed toolhost row; schema registry/outbox tables exist and the CI-only smoke asserts
  `user_version=7` (schema v6 detail; v7 outbox; see
  [What is not run locally](#what-is-not-run-locally)). A session created through the
  API gets agent + gateway containers on `limes-console-net` sharing a network namespace with
  session labels, gateway console-lease env, agent `LIMES_MCP_CATALOG=...`,
  `LIMES_MCP_SESSION_TOKEN` and the `/skills` mount (never the provider key or secret store);
  `DELETE` removes both. Soft stop uses a mock LLM on the host: `POST .../stop` returns 200
  and the in-flight `exec.jsonl` row shows exit 130 and `stopped_early`; `down` removes only
  the console container while state, launch records and session dirs remain, and a second
  `down` is a no-op. CI `packaging` builds `limes:dev` and `limes-console:dev` (+ static
  console) before running it; release `publish` runs it against `:release` images
  (`CONSOLE_IMAGE=limes-console:release`, `SESSION_IMAGE=limes:release`) before pushing. It
  does not run in the dev container or `just check` and is not part of the offline count.
  Since ADR 0031 it also has a **files phase**, extended by P1a human files/declared artifact
  (below).
- **The session file I/O surface (P0 + P0.1 + P1a + P1b)** ([ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md)):
  package tests cover the file store and routes — path normalization (reject `..`, `.`,
  absolute, backslash, colon, NUL/control, over-long/deep), `FileLimits`/bad-env errors,
  upload begin/append/finish/hash/size/oversize/expiry/delete/prune, source validation,
  materialize + `console.db` rows + duplicate refusal + rollback, the **host-owned layout**
  (metadata in `console.db`; snapshots under `files/<session>/artifacts/`, never in
  agent-writable `sessions/<session>/`; decoys ignored; session record resolved before file
  routes), bounded workspace tree (work vs seed, truncation, heavy-dir skip, symlink refusal),
  previews (text allowlist, raster magic, unsupported/oversize), download, diff, artifact
  snapshot/pin/idempotency/replace/limits and the not-running rule, and K8s workspace-volume
  shapes with/without `state_pvc`. **P1a:** `attach_human_file` (running-session requirement,
  staged-upload validation reuse, nested names, conflict/shared-limit errors, `hf_<24 hex>`
  ids, `0755`/`0644` different-uid readability, rollback/pruning, staging consumed only on
  success, no message/workspace/seed change), `list_human_files`, and the
  `outputs/artifacts.json` reader/snapshot (valid/invalid/oversized, title default/length,
  duplicate first-wins, missing/non-regular/symlink/outside skipped, manifest never an
  artifact, declared-under-`outputs/` replaces convention, declared-elsewhere adds
  `from: "declared"`, same-sha keeps id, changed sha replaces, history kept, limits and
  rollback). **P1b:** token resolution (`LIMES_GIT_TOKEN`, `LIMES_GIT_TOKEN_FILE`, config-dir
  `git.token`, anonymous; `LIMES_GIT_USERNAME`), child-env filtering, stderr redaction; URL
  (`https`/`http`/`file`, userinfo/SSH/leading `-` rejected), ref (shallow branch/tag vs 7–40
  hex full clone; traversal/`..`/`//`/`.lock` rejected) and branch validation;
  `materialize_repo_source` (seed-root clone, resolved 40-hex commit, `.git` present/excluded
  from diff, seed cap/rollback, mode conflict, DB rollback), `materialize_project_source`
  (`project_id`, `project.md` content/mode, missing project, rollback), `push_session_branch`
  (default author/message/branch, HEAD==base no-changes, no-force remote failure, missing work
  copy, branch override, token never in errors/argv) and Git-row validation. Server tests
  cover auth-before-404/405, upload streaming past the 64 KiB JSON reader, create-with-sources
  (tool-first refusal, seed + DB rows, staging consumed, `request_id` replay, launch-failure
  rollback), sources list/download, workspace tree/file/HEAD/preview/download/415/413/404 and
  traversal, diff 404, lazy snapshots, pins, audited artifact downloads, `/api/host` (socket
  true, K8s with/without `state_pvc`, no launcher false), the audit actions
  (`attach`/`artifact_pin`/`artifact_download`/`human_file`/`git_push`/`project_create`/
  `project_update`/`project_delete` + launch/message/stop; ADR 0035 adds the fourteen registry
  actions in `console/server` tests), P1b create extensions (one source
  mode, 400s, repo/project require `allow_shell: true` + files capability, rollback,
  `request_id`), `/api/projects` CRUD, `GET/HEAD …/export/patch` (headers/filename, empty 200
  on a finished no-change session, 404 only pre-diff, 413, `HEAD`, unaudited), `POST …/push`
  (validation, 409 cases, no remote branch on no-change, `git_push` audit), and P1a human-file
  routes (auth/405, files-off 400, scope 404, 409, 413, 400, K8s 501, `201 {file}`, unaudited
  list, `human_file` audit, `0755`/`0644` modes). The UI wire test covers the New
  form's attach/upload and **explicit shell consent** (P0.1: attaching never ticks/locks
  **Run commands**; Create disabled and Ctrl/⌘+Enter refused until ticked; removing the last
  file resets; no `/api/uploads`/`/api/sessions` without the tick), Sources/Workspace/Outputs/
  Diff panels, `/api/host` gating, previews, Keep as output, bearer-header blob downloads, the
  P1a composer attach flow/list/declared labels/manifest hint, and P1b New-form
  Repository/Project, Projects view, project tag, Git source row, Download patch and Push
  branch. The container smoke's **files phase** covers upload (incl. nested name), `/api/host`
  `files: true`, a shell session with `sources`, the mock agent reading
  `/human/files/human-note.txt` into `outputs/report.md` and declaring it in
  `outputs/artifacts.json`, human-file attach (201/DB row/host file/list), seed + DB rows, no
  legacy JSON, `/state`+`/work`+`/human` mounts, workspace/diff, lazy/pinned artifacts and
  preview/download, traversal refusal, `human_file` audit, and a tool-first session refused
  (400, no containers); `down` keeps DB rows, human files, seed and snapshots. **P1b phase:**
  bare-repo fixture, repo session with `sources:[{kind:"git",url:"file://…"}]`, mock edit/add,
  Git source entry (URL/ref/40-hex commit), seed (repo + `.git`, `/work` read-only), DB
  `mode=repo` + row, patch export, push `branch:"smoke-branch"` verified with host `git`, a
  no-changes repo session (`/diff` and `/export/patch` 200 empty; push 409 creates no remote
  branch), a project session (`project.md` read by mock; project CRUD/validation), DB v4
  (`user_version==4`, columns, tables), `git_push`/`project_*` audit rows, and `down` keeping
  repo seed and remote branch; no token/key in DB/sources/session env. Not covered: see
  [What is not run locally](#what-is-not-run-locally). Golden stays 43 (`project_id` omitted
  when absent; tool-first `local_create_idempotent` keeps `fsWrite: false`, `allow_shell` off);
  P2 is in [The local host bridge (P2)](#the-local-host-bridge-p2).
- **The SQLite control-plane store (Phase 1 + P1a/P1b schema v2/v3 + tool sedimentation v4 + ADR 0037 wave 4 outbox v7: `console.db`)** ([ADR 0032](adr/0032-sqlite-wal-control-plane-store.md)):
  `console/db` tests run through `moonbit-community/sqlite3@0.2.5` (Apache-2.0; SQLite 3.49.1;
  native+wasm; transitive `moonbitlang/async`, declared 0.22.7, resolved 0.22.11) and cover
  schema v1–v7/`user_version`, the `meta` flag, WAL verification (a refused WAL is a
  clear error, never a silent fallback), append-only triggers on `launches`/`console_audit`,
  launch append/current/all/find-by-`request_id`/log ordering (repeated `request_id` from stop
  copies, newest-row replay), audit order and `ok` encoding, transactional
  `file_sessions`/`sources`/`artifacts` save/list/delete/get and ordering, `human_files`
  insert/list/get/duplicate handling, `projects` CRUD/order/update timestamps, Git source rows
  (`url`/`ref`/`commit`, `mode='repo'`, bad/mixed rejection), v1→v2 (rows preserved;
  `artifacts.from` accepts `declared`; `human_files`), v2→v3 (nullable Git columns,
  `mode='repo'`, `projects`; v3→v4 adds `tools`/`tool_builds`/`capability_grants`/`control_events`
  empty; v4→v5 adds the seven ADR 0035 registry tables empty; v5→v6 adds `console_audit.detail`
  with rows/append-only triggers preserved; v6→v7 adds the `outbox` table and `(status, id)`
  index only, with rows/triggers preserved and the outbox starting empty; fresh DB ends at v7;
  newer schema (e.g. v8) refused and untouched), the schema-v7 outbox
  (`console/db/outbox_wbtest.mbt`: fresh DB v7 with the table/defaults/CHECK/`(status,id)` index,
  v6→v7 migration keeping pre-existing rows, the six enqueue sites — the four MCP/toolhost
  mutations writing one pending `refresh_mcp_catalogs` row each, and `activate_tool`/`revoke_tool`
  writing `refresh_mcp_catalogs` + `sync_tool_active` rows (refresh first) — each with a timestamp and fixed `{"reason":"<mutation>"}`
  detail, a failed outbox insert rolling every mutation back (including a failing second insert rolling the tool/grant/revocation and the first row back), a failed/missing mutation leaving
  no row, filters/order/limits/open-list/counts/`count_open_outbox_action`, and mark by open
  action or ids touching only non-done rows, incrementing `attempts`, clearing `last_error` on
  done and bounding it at 1000 code units on failed), tool/build/grant/event APIs and status/constraints (append-only
  `control_events`, one-live-name/grant), the registry APIs (providers/default/overrides,
  MCP servers/tools/allowlists, skills, secret metadata/refs, toolhost singleton, foreign-key
  and delete-refusal rules), and the legacy import (torn/malformed skipped, `.imported` rename +
  warning, flag prevents re-import, fresh DB sets it, failed import leaves DB unmarked).
  Caller tests cover `console/core` audit and `console/launcher` launch records/file facts,
  rollback/retry and decoys in the agent record; server tests cover DB error text; the golden
  harness reads `launches`/`console_audit` rows through the DB (43 cases, DB-backed store/error
  text only). The container smoke asserts `$STATE/console.db` at `0600` with WAL
  (`-wal`/`-shm`), launches/audit/file-fact rows, P1a `human_files` and P1b
  `projects`/repo/Git rows in the DB, no legacy JSONL/JSON for new sessions, snapshots under
  `files/<id>/artifacts/`, a refused create leaving no rows/seed, and `down` keeping DB, human
  bytes and snapshots. `console/db` has no C files or hand-written SQLite bindings: `ffi.mbt`
  has only libc `chmod` (no-op on Windows) and `rename` externs, plus `prepare_next`, `Value`,
  `changes()`, swallowed `Statement::finalize`, preserved SQLite error text. No HTTP
  status/error text changed. `just moon-console-musl` builds the 8,702,400-byte static binary at v0.20.0
  (`not a dynamic executable`); the link emits `libffi.a(sqlite3.o): unixDlOpen: Using
  'dlopen'…` from the extension loader (compiled in, unreachable through the binding API)
  alongside MoonBit core `statx`/`getaddrinfo` warnings. Tradeoffs of the moved-off client:
  older SQLite **3.49.1** (no schema change), loss of
  `SQLITE_DQS=0`/`SQLITE_OMIT_LOAD_EXTENSION`, no public `exec`/`last_insert_rowid` helpers.
  Deploy parity covers the console's own `limes-console-state` volume and shared-claim mounts
  (`console.db` own PVC; human files/`project.md` human claim; repo seeds shared claim; `git`
  in the console image). Not covered here: see
  [What is not run locally](#what-is-not-run-locally).
- **Derived-projection outbox, facts API and reconciler (ADR 0037 Phase 4a/4b)**:
  the schema-v7 outbox is tested at three layers, plus the durable tool store it drives.
  `console/db/outbox_wbtest.mbt` (10 tests — db 48→58) covers the table/migration/enqueue/rollback/filters/mark
  behaviour listed above, including conservative enqueue for an unchanged allowlist re-set,
  missing/failed deletes leaving no row, the `last_error` bound in code units, tool
  activate/revoke enqueuing **both** `refresh_mcp_catalogs` and `sync_tool_active` rows with the
  operation timestamp, and a failing second enqueue rolling the tool/grant/revocation and the
  first row back. `console/repo/outbox_wbtest.mbt` (3 tests — repo 0→3, the package's first
  tests) covers the agreed action/target constants and mapping/filtering/counting of enqueued
  rows, mark-by-id affecting only listed non-done rows (empty ids return 0), and tool
  activate/revoke two-row enqueue with per-action mark isolation. `console/durable/tools_wbtest.mbt`
  (11 tests — tools 6→11) covers validated candidate read (`read_tool_candidate_artifact`,
  corrupt/missing candidates), symlink refusals for candidate/sync (roots, dirs, manifests,
  entries; symlinked active entries unlinked), `sync_active_tools` materialize/remove/idempotence,
  spec validation plus last-good active-dir preservation on per-tool failures, and the candidate
  manifest-name mismatch case (`kept` keeps last-good, `brandnew` gets no dir, `good` still
  materializes, `revoked` still removed). `console/server/outbox_wbtest.mbt` (13 tests — server
  95→104 overall, with outbox 7→13 and `tool_control` 6→9) covers
  exact routes (`Allow: GET,HEAD` for `/api/outbox`, `Allow: POST` for
  `/api/outbox/reconcile`, trailing-slash/sibling/query paths fall to static), auth 401 before
  405/404, GET defaults (`open`, limit 50), every status filter, 400s for bad status/limit and
  limit clamping to 200, a fresh home's one done `toolhost` baseline row, tolerant `detail`
  parsing and the unknown-action error text, an explicit boundary marking the refresh row done
  and repairing a deleted catalog on an unchanged signature, a forced catalog-write failure
  leaving a failed row with the factual error (not a log line) while the MCP mutation still
  succeeds and a later reconcile repairing it (catalog recreated, attempts incremented,
  `last_error` cleared), bounded batches in id order, an idempotent clean second pass
  (`processed:0`), read-side `GET /api/tools` doing no file I/O with zero open rows, unchanged
  MCP/allowlist/tool/toolhost/audit facts with no audit row, a **restart test** where a
  failed startup row is resolved by the next startup's explicit boundary once the blocker is
  gone (catalog exists, row done, `attempts` 1→2, no reconcile call), and the wave-6 cases:
  activation/revoke explicit boundaries syncing active dirs and marking both rows done, a
  forced active-dir sync failure after the DB commit as a failed fact repaired by reconcile, a
  startup explicit boundary resolving a failed sync row, startup sync removing an orphan active
  entry with the baseline unchanged, startup sync recreating a missing active dir, and both
  projection actions handled in one bounded batch in id order. `console/server/tool_control_wbtest.mbt`
  (9 tests; +3) pins operator grant reading and verifying the candidate through durable;
  **concurrent double grant** serializing to one 200, one 409 (`is not pending`), one
  grant/activation event pair, the winner's active dir intact and no open/failed row from the
  loser; and a **failed grant** rolling back through DB-derived sync, repairing another active
  tool's removed dir and removing a stale/orphan entry plus the pending tool's orphan (no blind
  remove-by-name). No
  audit action, golden case, shell check or model route is added; startup's explicit boundaries
  are not a background/automatic reconciler, and unknown actions remain failed for later passes.
- **The credential-gateway ledger**: one line per forwarded call in both provider
  shapes, a failure line with the status and no tokens, a discovery or health call that
  writes nothing, `LIMES_AUDIT_FILE=""` disabling the ledger, and ten concurrent requests
  producing ten whole JSON documents with no interleaving.
- **The disposable workspace**: the copy is what commands see, the source tree is
  byte-identical afterwards, a same-size edit is still detected, `--apply` carries edits and
  deletions back, `LIMES_EPHEMERAL=1` does the same as the flag, a missing source refuses to
  run rather than editing the wrong tree, and version-control metadata is handled
  deliberately: jj's machine-local `.jj/` is not copied, `.git/` is kept so history inspection
  can be the task, and the diff ignores both.
- **Process isolation** (`tests/isolation_tests.sh`): `limes doctor` reports which
  command-isolation mode is active, a host that forbids nested namespaces degrades to the
  shared PID namespace and says so, `LIMES_ISOLATE_COMMANDS=0` forces the old behaviour, a
  forced-off command still sees the shared process tree, and the deadline still kills the
  whole group under isolation.
- **Sandbox and provider checks**: `tests/local_sandbox_tests.sh` covers the bwrap mode — the
  session root hidden while the workdir and `$LIMES_TRANSCRIPT` stay writable, a shell task's
  `workdir:"sub"` running in its subdirectory with the session root still hidden, an escaping
  task workdir (`../state/sessions/...`) rejected without touching the session root, the nested
  CLI layout (`LIMES_HOME=$work/.limes`) hiding the home and session records behind a fresh tmpfs
  while `$LIMES_TRANSCRIPT` stays readable and the workdir writable, the `share`/`isolate`
  network switch, timeout and stop, and a missing or failing `bwrap` either falling back
  (`auto`) or failing clearly (`bwrap`). The bwrap unit tests also pin refusing a workdir
  equal to/inside the session directory or a symlinked workdir/session directory, and the
  extended `a_session_inside_the_workdir_is_bound_after_the_workdir` test pins `hidden_paths`,
  the work bind → home tmpfs → memory bind order, and that the session root is never bound. The provider conformance suite
  (`crates/host/tests/provider_conformance.rs`, run by `just host-test`, CI's `integration`
  job and release's `integration` job) drives an
  in-test mock OpenSandbox server through lifecycle create/poll/delete, exec SSE, `stop_on`
  patterns and `hang_s` -> interrupt, `execute-stream` forwarding chunks over SSE and
  interrupting on a reader drop, `execute-many`, background commands with cancel, and
  cleanup. The removed
  `sandboxd`/UDS suites and their smoke script are gone with that backend; `LIMES_SANDBOX=uds`
  and `tcp` are startup errors.
- **The exec record** (`tests/exec_log_tests.sh`): every command the host starts appends
  one hash-chained line to `<session>/exec.jsonl` (one line per command, the exit code, the
  workdir, `stopped_early`, sequence numbers from one, genesis as the first `prev`); a
  command stopped by a `stop_on` pattern or a `hang_s` window records `stopped_early: true`
  and the killed exit code. The
  independent `limes-audit` verifier accepts the chain and reports a rewritten command at the
  line it happened; a resumed run appends instead of truncating; `LIMES_EXEC_LOG` moves the
  record; an unwritable record does not fail the session; and the timeline shows the command
  with its exit code and duration.
- **The MoonBit tests** (`just moon-test`): the kernel's `moon test` on the default wasm
  target covers typed action compilation and clamping (including the `stop_on`, `hang_s` and
  `stream` fields, their canonical shape and their typed errors), the prompt the model sees, and
  the wire/format helpers; the UI's js-target tests cover the JSON parsers and formatters behind
  the console page, the Proposals view's pure helpers (status/served/validation/time text,
  permission display, scope choices and action bodies), the v0.19.3 Luna CSS Style API /
  full-migration assertions (`styles_wbtest.mbt`, `styles_migration_wbtest.mbt`; needs node)
  and, since v0.20.0, the P2 host-capability parsing, Open a folder summary/upload and Save
  to folder candidate/plan/warning helpers (`bridge_wbtest.mbt`); the standalone
  `gateway/src/main.mbt` runs its tests on the native target: request/response shapes, routes,
  the ledger line and config; the console
  module's native package tests (`console/src`, `core`, `session`, `launcher`, `server`,
  `db`, `repo`, `durable`) cover the API, token authentication, session reader, launcher, the
  SQLite store, the repository layer (`repo` now has its own tests, 3 in `outbox_wbtest.mbt`;
  the rest is covered through server/launcher and db tests), the durable read model and file adapters (`durable`:
  journal/checkpoint/transcript facts, retention, usage-ledger read, MCP catalog sink, the
  full secret store read/write/delete/health and the tool artifact validation/store), the P2 host
  bridge, the ADR 0035 registries/secrets/skills/toolhost, and the containerized
  bootstrap CLI logic (below). They run before the shell suites, so a broken workspace fails
  first. Offline and key-free like everything else here.
  **MoonBit totals on main: 850** = wasm **117** + js **111** + native **622** (console **560** =
  src 98, server **104**, core 66, launcher **148**, session 41, db **58**, repo **3**, durable **42**; gateway 54;
  forge 8). **Wave 4 (2026-12-27)** adds **18**: `console/db` +9 (`outbox_wbtest.mbt`),
  `console/repo` +2 (`outbox_wbtest.mbt` — the package's first tests), `console/server` +7
  (`outbox_wbtest.mbt`, including the startup explicit-boundary restart test), with no shell
  count change; the wave-3 figure of 813 above remains the
  wave-3 accounting. **Wave 5 (2026-12-28)** moves **10** tests with no net total change:
  launcher −10 (tools −6, secrets −4) and durable +10 (tools +6, secret write/delete +4;
  durable secrets total 6 including the 2 read/health tests), so launcher is **146** and
  durable **37**; the visible suite total is unchanged (`durable 37 + launcher 146 + server
  95 = 278` passed for the touched packages at wave 5). The subsequent Windows-safe test port
  splits two existing skill-symlink assertions into their own POSIX-only tests (`skills: a
  symlink inside a skill is refused (never followed)` and `skills: skill_delete unlinks a
  symlink skill entry without following it`), adding **launcher +2 → 148** and **MoonBit +2 →
  833** (native 606); `durable 37 + launcher 148 + server 95 = 280` passes for the touched
  packages, and shell/Node counts are unchanged (1931/151). **Wave 6 (2026-12-28)** adds **16**
  tests: `console/db` +1 (57→58), `console/repo` +1 (2→3), `console/durable` +5 (37→42; tools
  6→11) and `console/server` +9 (95→104; `outbox_wbtest` 7→13, `tool_control` 6→9), taking
  console to **560** (server **104**, db **58**, repo **3**, durable **42**; launcher stays
  148, src 98, core 66, session 41), native to **622** and the MoonBit total to **849**; shell
  **1931** and Node **151** unchanged; production files **94**, layer gate 7 `ok`/94/8,
  security gate 6 ok/94. **Agent bash basics closure (2026-12-28)** then adds **1** MoonBit
  test in `kernel/src/prompt_test.mbt` (`prompt: bash basics are stated honestly`; kernel
  tests run on the wasm target only, so wasm goes **116→117**, js stays 111 and native stays
  622 — console **560** unchanged), **1** Rust host unit test
  (`plain_exec_deadline_timeout_keeps_partial_output`; Rust **265→266**), **31** host-test assertions
  in `tests/host_tests.sh` (234 `ok` lines; the previous 29 plus **2** timeout-fact checks:
  `a timed-out task records timed_out in journal and task ledger` (`true|true`) and `an explicit
  cancel records no timed_out in journal or task ledger` (`absent|absent`); the earlier 29
  cover `task all` paths (finished agent task `$LIMES_SESSION_DIR/agents/agent-1`, running and
  cancelled tasks `$LIMES_SESSION_DIR/log/tasks/1.out`), an all-background batch starting both
  commands as `[task N] at $LIMES_SESSION_DIR/...` with both logs and both `task all` entries,
  and a timed-out task log with output then marker and no blank line) and **15** bwrap assertions
  in
  `tests/local_sandbox_tests.sh` (63 `ok` lines with bwrap; the previous 9 plus six same-home
  assertions for `LIMES_HOME == workdir`; plus **two** checks in `tests/llm_tests.sh` (21→23:
  the second-overflow scenario) and the protocol unknown-action message correction
  (`exec, task or done`; `job`/`subagent` legacy aliases still accepted); shell
  **1931→1979**, from the P0/P1 containment, residual-closure, nested-bwrap,
  Freehand-alignment, timeout-fact, home==workdir private-state-hiding and agent-kernel edge
  follow-ups; the protocol
  and prompt tests were updated with the factual wording/error strings and no-workflow-advice
  checks, the Rust timeout test now asserts the exact marker output, the timeout-fact assertions
  extend the existing host tests (no new Rust test function), and the bwrap unit test was
  extended (home==workdir cases, `/dev/null` file bind, `keep.txt` not hidden), so MoonBit
  **850** and Rust **266** are unchanged); Node **151**, production files **94**, layer gate 7 `ok`/94/8 and
  security gate 6 ok/94 are unchanged. The **agent-kernel Freehand-alignment (memory/overflow)**
  follow-up adds the second-overflow coverage and moves the LLM suite 21→23 (same 3 overflow
  checks, new labels; the transcript is kept and the next request is a bounded view; a second
  overflow fails with the typed error, memory kept, no third attempt), and the loop's
  `[harness]` notes use the factual wire wording. ADR 0037 Phase 1 added server +3 (`audit_sink_wbtest.mbt`) and launcher +2
  (resume argv / K8s refusal; toolhost state assertions extend existing tests), Rust host +2
  (`journal.rs`), and shell +12 (6 `journal_tests.sh` + 6 layer-gate `ok` lines). The wave-2
  closure on 2026-12-27 adds `console/durable` +13, `console/server` +2
  (`durable_facts_wbtest.mbt`), and no shell count change at wave 2 (1930). Wave 3 (2026-12-27) adds
  `console/durable` +14 (retention +6, usage-ledger +3, MCP-catalog +3, secret read/health +2)
  and `console/core` −7 (6 retention + 2 quota-file tests moved to durable, 1 FS secret test
  replaced by 2 port/validation tests), for +7 MoonBit net (813 total); the layer gate now
  prints 7 `ok` lines; with the new core `@fs`-free gate line the total is 1931. ADR 0035
  adds the registry/secret/skill/toolhost package and UI tests (`registries_wbtest.mbt` +15,
  console packages +32 net); post-release adds audit detail/API (db +2, core +1, server +5),
  K8s lease-only validation (launcher +1), the shared secret-store validation (core +1),
  skills lifecycle/rollback (launcher +1; server skills assertions are added inside existing
  tests), audit failure-path coverage (server +1 test, the inline credential failure;
  further assertions in existing tests) and the core-loop closure pass: Rust workspace tests
  +1 (deletion hunk, one header per multi-hunk file, deleted binary, `new/deleted file mode`
  and `git apply --check` over a real diff), launcher +2 (socket
  continuation recovers grants/model/spend ceiling/project_id; K8s state-PVC seeds
  `workspaces/<session>` for a plain session), deploy +1 (Kiri deploy script pins the
  secret-perms init container to the local tag), shell +1 (`tests/workspace_tests.sh` applies
  the host diff with `git apply --check`), UI wire +1 (deleting the skill being updated
  clears update mode; headerless diff parsing) and endpoint assertions for a skill named
  `import`. The CLI `watch` live-tail test also covers the timeline-renumbering race: `watch`
  now reconciles by row content, so the final turn/status rows are not lost when `seq` shifts.
- **LLM provider/MCP management (ADR 0035)**: `tests/provider_lease_tests.sh` starts a real
  console with a DB provider and a console-store secret (created through the write-only API), a
  real gateway with no provider key and a mock upstream. It checks that the gateway leases the
  provider, injects the console-owned key, prints neither key, and fails closed with 503 when
  the console disappears instead of falling back to an environment key; it also covers the
  provider/MCP APIs (default provider, per-session override, credential rotation, referenced
  secret delete refusal) and `tests/mcp_console_tests.sh` covers DB MCP servers, allowlists,
  write-only secrets, Git skill import and toolhost status.
- **MCP**: `limes-mcp list` and `call`, the JSON-RPC body the upstream really
  receives, a bearer key injected by the gateway and never visible to the client, an
  unconfigured server refused before any upstream call, and every MCP call appearing in the
  ledger as `mcp:<server>/<tool>`.
- **Audit**: a real gateway and mock provider produce a ledger whose chain
  `limes-audit verify` accepts; changing one digit or deleting a line is reported at the
  line it happened; the chain continues across a gateway restart; `summary` totals match;
  CSV export has a stable column order; and `seal` catches the tail truncation a chain cannot.
- **Rename check** (`scripts/check-names.sh`): every current file says Limes — no pre-rename
  product, binary or environment-variable name outside the historical places
  [docs/rename.md](rename.md) lists; the guard exists so a copy-paste cannot bring the old
  name back.
- **The console suite** (MoonBit package tests, black-box contract harness and source gate):
  the API's auth split (data needs the shared bearer token, the page shell does not, 401 before
  404), id/static-path traversal refusal, allow-listed writes, no provider key in
  `console/server`/`core`/`session` or agent env/argv, single-person token/label
  (`LIMES_PERSON_LABEL`), owner attribution with every session visible to the token holder,
  quotas on the person, retention report/prune and the 25-action audit trail; the ADR 0035
  registry APIs (providers, MCP servers, write-only secrets, skills, toolhost) and DB v5
  tests; ADR 0037 storage layers: the audit-sink port and repository-backed sink rows/detail,
  core-owned provider/MCP/active-tool records, `SessionSpec.resume`/continuation argv and
  the K8s resume refusal, managed-toolhost durable state bind/env/user/keep-id/reuse,
  `console/repo` persistence (covered through server/launcher/db), `console/durable` facts
  (hash chain, checkpoint states, bound/summary, read-only), the wave-3 file adapters
  (retention sweep, usage-ledger read, MCP catalog sink/error shapes) plus the wave-5 durable
  secret store (read/health + write/delete, `0600`/`0700`, atomic replace, idempotent
  symlink-safe delete, no secret value in errors, stable missing/invalid-id/symlink/non-regular/
  no-dir errors without the secret-file path — some underlying `x/fs` errors may include the
  operation path and directory-setup errors quote `<secrets_dir>`) and tool artifact store (manifest/path/
  digest/size validation, candidates/active, `0755`/`0644`, atomic replacement, no spawn; wave 6
  adds validated candidate read and full active-dir sync), the
  three composition-installed core ports (audit sink, `McpCatalogSink`, `SecretReadPort` —
  core keeps policy/validation/records and its production code is filesystem-free), and the
  GET-only `GET /api/sessions/{id}/journal` route (401/405/400/404/200, `available:false`, no
  audit, no writes), the two-projection outbox facts/reconciler routes (`GET,HEAD /api/outbox`,
  `POST /api/outbox/reconcile`: auth/Allow/exact-path, facts/validation, explicit-boundary
  marking + deleted-catalog repair, failed-write fact then reconcile repair, bounded/idempotent
  batches, unchanged facts, no audit row, restart/startup explicit-boundary resolution,
  activation/revoke marking both rows done, DB-first revoke with sync failure as a failed fact
  repaired by reconcile, startup sync resolving a failed sync row and repairing/removing active
  dirs, both actions in one batch; failed registry-load/catalog-write/active-tool-load/sync facts
  are `200`, only outbox-table read/mark/summary errors are `500`), and `scripts/check-console-layers.sh` (only
  `console/db` imports SQLite; `@db` confined to `console/db` and `console/repo`; core and
  durable off both; production core uses no `@fs`; server/launcher `@db` **0/0**; 7 `ok` lines,
  **94** production files / 8 manifests — wave 4 added `console/db/outbox.mbt`,
  `console/repo/outbox.mbt`, `console/server/outbox.mbt`; wave 5 removes
  `console/launcher/{secrets,tools}.mbt` and adds `console/durable/tools.mbt`, net −1);
  with fake runtimes/Engine exchange, the
  launcher's argv, labels, rollback and stop, the gateway-only local audit mount and refusal
  rules, the root-console ownership spec (root-only assertions skip when not root), the
  **socket launcher** (`LIMES_LAUNCHER=socket`, `kiri-socket` alias, profiles
  `kiri|docker|podman`, Podman `keep-id`, Engine API soft-stop `kill?signal=SIGUSR1` and
  404/409 errors, `stop_command` true for running socket/false for K8s), the containerized
  bootstrap's `setup`/`start`/`down` flag parsing (`--console-image`, `--socket`), socket
  resolution, path containment, config round-trip/old-file defaults, key selection, config/key
  permissions, console-container argv/env/mounts/labels/network/user/group rules (root vs
  non-root, MCP mounts, foreign container refusal), health-wait/rollback/`down`; the legacy
  host-CLI `setup`/`start` tests remain. Package tests run in `just moon-test`;
  `just moon-console-smoke` drives the built binary over loopback (fail-closed startup, port
  0, auth-before-404, static/traversal, 64 KiB body, SIGTERM drain).
  `scripts/check-console-security.sh` is the `just check` source gate (only launcher/src name a
  key or spawn; only allow-listed modules write files — `console/durable/{retention,mcp_catalog,secrets,tools}.mbt`
  are the only durable writers and core writes none; wave 5 scans both `@fs.` and `@afs.`
  writes; the retention-only-ephemeral rule checks `console/durable/retention.mbt`; `console/db`
  allow-listed for `.imported`; MoonBack imported only by `console/server`). The **43-case** black-box contract
  harness (`console/tests/`, real binary over loopback, fake runtimes/isolated homes,
  candidate-only golden against `console/tests/golden/`) holds 43 candidate-recorded
  transcripts as of ADR 0035 (the 18 originally oracle-captured and 25 candidate-recorded
  cases were all re-recorded from the MoonBit candidate; the store has 0 oracle captures);
  each manifest entry's `recordedFrom` and per-case lineage are in
  [console/tests/README.md](../console/tests/README.md). That launcher case pins
  `POST /api/sessions` idempotency (duplicate `request_id` returns original with `replayed:
  true`, different key for existing id is conflict); the harness normalises per-launch
  `LIMES_MCP_SESSION_TOKEN` to `<TOKEN>`; `run.sh --record-golden --case/--group` is the
  reviewed way to record a changed case ([ADR 0024](adr/0024-candidate-recorded-goldens.md));
  `--oracle-bin`/`--oracle-only`/`--write-golden` remain for intentional changes;
  runtime-protocol diffs are advisory unless `--strict-runtime-protocol`; Unix-only cases skip
  on non-POSIX (harness exercised on Linux only).
- **The UI wire test** (`just ui-test`: `just ui` then `bun ui/test/wire.test.mjs` with jsdom 26.1.0): the
  token form, the `Authorization` header, `sessionStorage` instead of the URL, the incremental
  `?since=` poll, a 401 returning to the token form, and the read-only **Tool artifacts**
  panel — the toggle, one authenticated `GET /api/tools`, the artifact cards (name, version,
  visibility, digests, requested permissions, allowlist, input schema), refresh, the empty,
  `500`, `404` and `401` states, no URL/credential text in the rendered panel, no refetch when
  the view is reopened, and selecting a session closing it.
- **The UI Proposals view** (`ui/src/proposals.mbt`, js package tests + `ui/test/wire.test.mjs`):
  the sidebar toggle and view switching (opening Proposals closes Tools/Files/Projects and vice
  versa; selecting a session closes it), `GET /api/tool-proposals` on open/Refresh plus the
  closed-view pending badge read from the session-list poll (the list is not refetched while
  open), toolhost-state refresh before the list on open, in-view Refresh and successful
  actions (an open waits for an in-flight refresh), header count/Refresh/Close, loading/empty/error states and a 401
  returning to the token form, cards (name/version, status, description, proposing session,
  requested permissions with the full-grammar empty display, validation presence,
  created/activated/revoked times), grant in `session` and `shared` scope, reject with a
  trimmed or blank reason (`{}`), reject/revoke errors, revoke, served vs unserved facts,
  in-flight disabling of controls/Refresh with button labels (`Granting…`/`Rejecting…`/
  `Revoking…`), drafts surviving Refresh/list reloads and background-poll preservation, and the
  Freehand copy (no recommendation/ranking/auto-grant; no tool selected or injected). The
  v0.21.0 **Providers / MCP / Skills / Toolhost / Secrets / Retention** views and the session
  provider control are covered by `registries_wbtest.mbt` (17 tests: parsers, request bodies,
  credential modes, provider api-tags/version, secrets/session-provider helpers, toolhost
  button rules), `retention_wbtest.mbt` (3), `components_wbtest.mbt` (2) and `wire.test.mjs`
  (write-only credential forms, stored-secret picker, optional mcp tools list, skill
  import/update/enable/disable/delete, toolhost status/actions, Secrets list/create/delete/409, session provider
  read/save/clear, Retention report/confirm/prune, 401 handling, view switching). Counts:
  **111** js package tests (84 + 17 `registries_wbtest.mbt` + 2 `components_wbtest.mbt` + 5
  `shell_wbtest.mbt` + 3 `retention_wbtest.mbt`), **1,593** wire assertions (1,297 + 172
  registry + 13 registry in-place/edit-switch + 12 Proposals/Tools + 13 Files/Projects + 12
  session-shell + 43 Secrets/Retention/provider-gap + 7 disabled-provider/retry/artifact
  + 3 New-form provider + 4 MCP Discover tools + 4 Proposals badge/served + 3 secret-health
  + 7 skills lifecycle + 2 in-view Proposals served-refresh + 1 skills delete-while-editing
  assertion; existing 1,297 green).
- **The UI CSS migration (v0.19.2 pilot + v0.19.3 complete + v0.20.0 P2 panels)**
  (`ui/src/styles.mbt`, `shell_styles.mbt`, `files_styles.mbt`, `bridge_styles.mbt`,
  `styles_wbtest.mbt`, `styles_migration_wbtest.mbt`, `ui/test/wire.test.mjs`; v0.21.0 adds a
  fifth module `registries_styles.mbt` to the same sheet): the 5
  `styles_wbtest.mbt` tests cover the deterministic generated sheet
  (`@css.stylesheet(luna_styles())`), declarations, marker-first + atoms, variant selection and
  class stability. The 6 `styles_migration_wbtest.mbt` tests assert the old-declaration
  manifest, helper→atom wiring for shared/shell/Files/Proposals and P2 panels (P2 declarations
  in the migrated manifest, P2 marker selectors in the atomic-only negative list, 28 P2 helper
  cases, P2 state/media atoms and purity), state variants selecting the right atoms/dropping
  the overridden group, and helper purity/stability. The 221 new wire assertions (v0.19.3; the
  910 prior included 48 v0.19.2 pilot assertions) cover the base layer (`index.html` 1,831 B:
  11 selectors, 39 declarations), exactly one `#luna-css` as the last `<head>` style with
  generated rules (8,219 B, 276 atomic selector rules, 19 media blocks at v0.19.3), every
  rendered atom wired per view, marker-plus-atom classes across views, one unchanged
  `#luna-css` across switching/repaints, and no runtime-injected legacy style. P2 panels use
  the same API (`bridge_styles.mbt`, 447 lines / 24 styles / 27 helpers, in
  `bridge_styles()`/`luna_styles()`; sheet **8,625 B** / **290 atomic selector rules** / **22
  media blocks**, +406 B / +14 / +3 over v0.19.3). v0.21.0 adds a fifth module
  `registries_styles.mbt` (11 styles / 25 helpers; five modules now 260 styles / 251 helpers):
  the generated sheet is **8,678 B** / **291 atomic selector rules** / **22 media blocks**;
  wire assertions total **1,593** on main after v0.21.2 (1,297 + 172 registry + 13 registry
  in-place/edit-switch + 12 Proposals/Tools + 13 Files/Projects + 12 session-shell + 43
  Secrets/Retention/provider-gap + 7 disabled-provider/retry/artifact + 3 New-form provider
  + 4 MCP Discover tools + 4 Proposals badge/served + 3 secret-health + 7 skills lifecycle
  + 2 in-view Proposals served-refresh + 1 skills delete-while-editing assertion; the
  v0.21.2 tag had 1,576).
  Detail: [v0.19.3](releases/v0.19.3.md#verification) and
  [v0.20.0](releases/v0.20.0.md#verification) notes; v0.19.2 pilot in
  [its notes](releases/v0.19.2.md#verification).
- Plus the Rust integration tests (`cargo test -p limes --test concurrency`): two sessions in
  one process overlap (2.5 s commands at a 4.5 s ceiling; queued would be >5 s, overlapping
  takes ~3.1–3.3 s), six sessions share one bounded thread pool (~1.4 s, thread count
  unchanged — the property sub-agents will depend on), and a session has exactly one owner.
  The overlap margin was widened for loaded CI runners in v0.19.3 (a runner once took 3.26 s
  against the old 2.6 s ceiling while the sessions did overlap); the property is unchanged.
  These run in CI's `integration` job and release's `integration` job rather than in
  `just check`.

The optional edge has its own `just edge-test` suite (OpenAI/Anthropic wire requests, skill
index + fault checks, an ACP initialize/session-new/prompt turn, an A2A card + SendMessage,
all against a mock console), run by CI `test` and release `integration` as a separate step and
deliberately outside the `just check` aggregate count: the edge carries the MoonBit protocol
ecosystem while the credential gateway stays lightweight.

Every shell suite above is wired into `just check`; the Rust tests run through the same
target (`host --lib`, `session`, `mcp`, `audit`), and the MoonBit tests via `just moon-test`
(before the shell suites), so a break fails the loop. `scripts/check-console-security.sh` is
inside `just check`. Outside it by design: `just moon-console-smoke` and
`just moon-console-golden` / `console/tests/run.sh` (CI `test` + release `verify`), and
`just ui-test` (needs Bun + jsdom@26.1.0; CI `ui` installs Bun/jsdom and runs `ui-check`/`ui`/`ui-test`,
release `artifacts` builds + `ui-test`); MoonBit UI tests are in `just moon-test` (inside `just check`).
## CI and release jobs
**v0.21.0 map (the v0.19.3 CI/release split carries forward). Tags run only `release.yml`.**
`ci.yml` triggers on `main` pushes, pull requests and manual dispatches, with four parallel
jobs: `test` — build (`just kernel && just host && just gateway && just gateway-musl`), `just
bindings`, `just moon-check`, `just moon-test`, console smoke + golden, full `just check`,
`just edge-test`, Node launcher suite (CI runs `node --test tools/limes-launcher/test/*.test.mjs` on
Linux; locally `bun test tools/limes-launcher/test`, 151 tests: 151 pass on POSIX, 138 pass + 13 POSIX-only skips on Windows) and
`just check-imports`; `ui` — Bun 1.4.5 + jsdom 26.1.0 setup, `just ui-check`, `just ui` and `just ui-test`;
`integration` — `just kernel`, `cargo test --release -p limes --test concurrency` and
`--test provider_conformance` (rust-cache `shared-key: test`); `packaging` —
`limes-toolhost:dev` and `limes:code-moonbit` builds + smokes; `limes:dev`; both console
image variants via `just PODMAN=docker console-images` (local default `limes-console:dev` has no `kubectl`, K8s `limes-console-k8s:dev` keeps
it, both `--help` on Alpine); `just console-container-test` with
`CONSOLE_CONTAINER_TESTS_REQUIRE=1` and `LIMES_TOOLHOST_IMAGE=limes-toolhost:dev`.

`release.yml` (main, `v*` tags, dispatch) has four jobs: `verify` (full `just check` with
bubblewrap installed, console smoke + golden, toolhost image build + `tool-hello` fixture
smoke), `artifacts` (Rust musl chain incl. `limes-toolhost-musl` in parallel with the MoonBit
chain incl. static console + UI; Bun 1.4.5 + jsdom 26.1.0 setup and `just ui-test`; uploads `image-artifacts`), `integration`
(Rust integration + edge + launcher), and `publish` (`needs` all three; rebuilds the
`:release` runtime, console and toolhost images, runs baseline image smokes plus
`just console-container-test` against `:release`, then logs in, pushes, attests and writes the
summary). **Coverage:** offline suite/MoonBit/shell/bwrap/security/docs/tool-loop in CI
`test` + release `verify`; console smoke/golden and the toolhost image smoke in `test`/`verify`;
UI bundle + wire in CI `ui` + release `artifacts`; Rust integration/edge/launcher in CI
`integration`/`test` + release `integration`; images + container smoke in CI `packaging` (dev
images) + release `publish` (`:release`), with the toolhost image also published there.
**Main/PR CI only:** the `limes:code-moonbit` builder image, the slim console variant and `just bindings`;
a tag relies on main CI at the same commit. The toolhost image is published by `release.yml`
(and built/smoked in `verify`, carried in `artifacts`, rebuilt/pushed in `publish`). Branch/tag-protection contexts change (`ci` no longer
runs on tags; release jobs are `verify`/`artifacts`/`integration`/`publish`).
`just console-container-test` honours `CONSOLE_BIN`/`CONSOLE_IMAGE`/`SESSION_IMAGE`; release
points it at `:release`.

**Measured wall time** (final branch dispatch, run 50988068014 / 50988072082; baseline in
parentheses): CI `test` **~10m54** (654 s; was 1147 s ≈ 19m07), `ui` ~1m53 (113 s),
`integration` ~3m24 (204 s), `packaging` ~7m17 (437 s; was 428 s); release `verify` ~9m32
(572 s), `artifacts` ~5m27 (327 s), `integration` ~3m53 (233 s), `publish` 62 s (no push; was
part of the 1088 s single job); release wall **~10m34** (was 18m08; a tag ran both CI and
release; earlier runs CI 50981449694 / release 50981453671). The final main/tag run gates a
release; these are branch-dispatch measurements, not a claimed tag result. Full tables and the
two validation findings (missing `just` in
`publish`; the 2.5 s/4.5 s concurrency margin) are in
[development](development.md#ci-and-release-workflows) and the
[v0.19.3 release notes](releases/v0.19.3.md).

The offline suite never calls a model. For that there is `just smoke-model`: one small
self-checking task (the agent must write a file) against a real OpenAI-compatible endpoint.
It skips unless `LIMES_API_KEY` and `LIMES_MODEL` are set, so CI and the local loop stay
key-free. Verified against the Nous Portal's free model `upstage/solar-mini-4-5:free`
(2 turns, $0, `hello.txt` written, record done with a finish time).

The container is verified two ways: by the `release` workflow on a tag (green on `v0.16.0` —
builds musl binaries and both components, runs `version`, `doctor`, an offline session, and
checks the gateway refuses to start without a credential; in v0.19.3 this is `publish` after
`verify`/`artifacts`/`integration`), and by hand on AlmaLinux 9 with podman 5.8.2 (`version`,
`doctor`, a scripted session, a background task, a keyless gateway session, hardened flags).
The current image was later run on AlmaLinux 9 with Kiri 0.3.3; that evidence follows.
## The local host bridge (P2)
The bridge ([ADR 0034](adr/0034-local-host-bridge.md), v0.20.0) is tested at six layers, all
offline and without a GUI:

- **`console/src` (Linux bridge + lifecycle).** Package tests cover picker result/cancel/`503`/
  concurrent-`409`, snapshot walk with skip/secret rules (no override), symlinks/non-regular/
  unreadable entries, sorted POSIX paths, SHA-256 manifest, limits (`413` before a grant),
  path validation, CORS/Origin/Host/Bearer checks, grants (in-memory, 64/oldest-evicted,
  snapshot/save purposes), read re-verification (`409`), `plan` (`overwrites`/
  `changed_since_snapshot`/`requires_confirmation`), atomic write/overwrite confirmation/path+
  symlink refusal, and `bridge` CLI/help/state-file rules; an in-process `@http.Server`
  loopback suite drives the protocol with fake picker dirs; `start`/`down`/`--detach`/
  `--no-open` tests cover spawning, env forwarding only when up, state-file wait, old-bridge
  replacement, bridge-fatal "continue without bridge", `down` stopping it/removing state
  without a container, and CLI parsing.
- **`console/core` + `console/server` (`/api/host`).** Config tests cover both-or-neither
  env, loopback URL validation, 64-hex token validation, variable-naming errors and token
  redaction; server tests cover `GET /api/host` with `host_bridge: null` (unset/K8s) and the
  `{"url","token"}` object when configured, auth-before-404, and that `/api/health` never
  carries it. Counts on main: `console/core` **66** tests and `console/server` **104** tests
  (170 combined; `console/src` 98, `console/launcher` **148**, `console/session` 41,
  `console/db` **58**, `console/durable` **42**; at post-wave-3 the counts were server 88,
  launcher 156, db 48, durable 27).
- **Node bridge + launcher (`tools/limes-launcher`).** `bridge.test.mjs` covers the same
  protocol rules (CORS/auth/Host/picker/invalid path/grant/walk/read/plan/write/
  changed-since-snapshot/limits/traversal) with a fake picker, plus a detached `bridge` child
  smoke on loopback with a scripted picker; `entry.test.mjs`/`args` cover `up`
  spawning/awaiting/rolling back the bridge, env passed only when healthy, `down` stopping it
  without a container, state-file handling and PowerShell picker construction/injection.
  The local-first closure pass adds env-forwarding parity (15 knobs + `LIMES_LAUNCHER_USER`,
  fixed audit/SELinux), session-image preflight, default `<WSL home>/.limes` state, DrvFs and
  WSL-unsafe-root refusal, WSL `chmod 700` secrets, bridge-before-Docker `down`, and a
  `darwin.test.mjs` suite (real HTTP-over-Unix-socket transport, macOS engine detection, state
  volume/create body, root user, config/secrets modes, bridge/browser, osascript picker, plus
  Windows PowerShell/`cmd.exe` picker branches with injected spawn).
  Counts: **151** tests (**138** pass + **13** platform skips on Windows under Bun;
  `bun test tools/limes-launcher/test`, CI runs `node --test tools/limes-launcher/test/*.test.mjs`;
  the skips are POSIX-only: Unix sockets, `0600` mode bits, symlink/FS walker cases, SIGTERM
  cleanup, `/bin/sh` picker override and macOS path/volume flows; the Kiri 0.3.4 native
  socket/named-pipe and direct-bind tests run on both).
  ADR 0035 adds 11 tests for person/lease env, secrets mount and managed-toolhost
  ownership/cleanup).
- **Built Linux binary E2E (`tests/host_bridge_tests.sh`, `just bridge-test`, in `just
  check`).** Drives the real `limes-console bridge` with a scripted
  `LIMES_HOST_BRIDGE_PICKER`: `/health`, token/CORS/Host refusals, snapshot walk/read and
  changed-since-snapshot `409`, save plan/write/overwrite confirmation, traversal/symlink
  refusal, limits, state file `0600` and SIGTERM cleanup. Counts: **382** host-bridge
  assertions (part of the **1979** shell checks in `just check`).
- **UI js + wire.** `ui/src/bridge_wbtest.mbt`/parsing helpers cover host-capability parsing
  (`{files, host_bridge}` with `null`/missing compatibility), skipped summary, changed-path
  parsing, save candidates, plan/warning text and bridge error mapping; the jsdom wire test
  drives a fake bridge server for **Open a folder** (pick, cancelled, error, summary/skipped,
  confirm, manifest+file uploads, cleanup on failure, Run-commands consent unchanged) and
  **Save to folder** (candidates, destination, plan warning, overwrite confirmation,
  changed-since-snapshot, success/error, no-bridge hides controls and shows the
  `#open-folder-unavailable`/`#save-folder-unavailable` fact), plus the existing 1,131 v0.19.3
  assertions. Counts on main (post-v0.21.2; the v0.21.2 tag was **1,576** wire assertions and
  `app.js` **1,746,880 B**): **111** js tests (84 + 17 registry + 2 component + 5 session-shell
  + 3 retention helpers), **1,593** wire assertions (1,297 + 172 registry + 13 registry
  in-place/edit-switch + 12 Proposals/Tools + 13 Files/Projects + 12 session-shell + 43
  Secrets/Retention/provider-gap + 7 disabled-provider/retry/artifact + 3 New-form provider
  + 4 MCP Discover tools + 4 Proposals badge/served + 3 secret-health + 7 skills lifecycle
  + 2 in-view Proposals served-refresh + 1 skills delete-while-editing assertion; existing
  1,297 green); `build/ui/app.js` **1,767,609 B** (+343,813 over v0.20.0),
  `build/ui/index.html` stays the 1,831 B base layer.
- **Container smoke (Docker/CI-only; CI `packaging` + release `publish`).**
  `tests/console_container_tests.sh` asserts `host_bridge` is non-null after local `start`, the
  bridge answers `/health`, the state file is `0600` with a live pid and no token, a second
  `start` replaces the bridge, `down` stops it (pid gone, state removed, `/health`
  unreachable) and removes the container, and `host_bridge` is null where no bridge exists
  (`serve`/K8s). Golden harness: **43/43 unchanged**. No Windows CI runner: Node bridge/
  protocol tests run in CI on Linux with a scripted picker (and on Windows under Bun, where
  13 POSIX-only tests skip); the PowerShell picker is injectable/unit-tested, not exercised
  live on Windows.
## Real-runtime evidence (not part of `just check`)
The offline suite cannot prove an engine accepts the argv or that a runtime's libssl loads.
The recorded evidence below **predates the containerized console**
([ADR 0030](adr/0030-containerized-console-and-socket-launcher.md)): it was gathered with the
earlier host-native Linux console (`setup`/`start` serving on the host) and the Kiri host-CLI
launcher, plus the later Windows/Kiri console-container socket E2E. The containerized Linux
bootstrap and socket launcher have offline unit coverage and the CI smoke; a live recorded
Docker/Podman run is still to be added (see [limitations](limitations.md)).

On an AlmaLinux 9.9 host with Kiri 0.3.3 installed and active, a fresh `limes:dev` built from
the current source was exercised through the real console and gateway:

- **Non-root console (uid 1000, `orbitprobe`).** `limes-console setup --runtime kiri` and
  `start --no-open` (host-native, at the time) against Kiri; a session launched through the
  console ran the agent loop against an HTTP mock provider at `10.99.0.2:18080` (the address
  the Kiri container reached), reached status `done`, wrote `meta.json`/`memory/transcript.json`/
  events, left console audit rows and a hash-chained `home/audit/usage.jsonl`, and
  `DELETE /api/sessions/<id>` removed the containers cleanly.
- **Root console.** The default `LIMES_LAUNCHER_USER=1000:1000` run produced a done session
  with 1000:1000 session/ephemeral directories and a hash-chained `home/audit/usage.jsonl`
  (the root-run console chowned them); `LIMES_LAUNCHER_USER=0:0` also worked, with the agent
  running as root.
- **Gateway HTTPS.** The host glibc-dynamic artifact forwarded a real HTTPS request to
  `example.com` (HTTP 405 as expected for that method/endpoint); the Alpine image's
  `limes-llm-gateway` passed the 10/10 HTTPS smoke; the Kiri-run image gateway passed its
  smoke too, and the gateway tests pass against the host artifact.
- **Windows/Kiri socket E2E.** A console container on Kiri's WSL socket, sibling session
  containers, provider call and continuation were exercised as recorded in
  [Console on Windows and Kiri](kiri-local.md#verification).
- **Windows/Kiri default state + DrvFs config E2E (2026-12-27, Kiri 0.3.4).** `up` with no
  flags started the root console (`User=0:0`, `GroupAdd=[0]`) with the default WSL-ext4 state
  `<WSL home>/.limes` and default DrvFs config `%APPDATA%\limes`; `POST /api/providers`
  returned 201 (credential stored under the DrvFs `secrets/`), `POST /api/sessions` returned
  201, and the session finished `done` (`turns=1`, 120/30 tokens, `summary="KIRI_MOCK_OK"`)
  with transcript, `journal.jsonl`, gateway `audit/usage.jsonl` and workspace evidence. `down`
  and cleanup removed the containers, state and config artifacts.
- **Containerized console on Linux + Kiri (2026-12-26, Alma9).** The Linux host entry was run
  against Kiri 0.3.3 on the Alma9 host (`/run/kiri/docker.sock`, root bootstrap): the console
  image and a fresh `limes:dev` runtime image were built from this tree on the host with
  `kiri build`; `limes-console setup --runtime kiri --socket /run/kiri/docker.sock --no-pull`
  and `start --detach --no-open` created `limes-console` on `limes-console-net`
  (`172.18.0.2`, label `limes/console-network=limes-launcher`, mounts state/config/secrets/
  `/run/runtime.sock`, user `0:0`); `/api/health` returned `{"ok":true}`, `/api/host` exposed
  a live host bridge, and `down` stopped the bridge/removed the console. A seeded provider
  (inline credential, mock at `172.18.0.1:18080`) plus `POST /api/sessions` launched
  `limes-kiri-live-3` agent (`1000:1000`, read-only `/work`, `/state`, `/human`, `/skills` plus
  writable session/ephemeral) and its `NetworkMode=container:<agent>` gateway (only `/audit`
  mounted, lease env set); the gateway leased the provider from the console, wrote the
  hash-chained `audit/usage.jsonl`, and the session finished `done` (`turns=1`, 120/30 tokens,
  `summary="hello from Kiri live smoke"`). The first attempt used Kiri's older pre-lease
  `limes:dev` image and failed with `no credential`, confirming the session image must be built
  from the current tree; the live-built images were not the published release images.
  The lazy toolhost was also exercised live: with no toolhost image and no active tools, `start` logged no toolhost warning, created no
  container and `GET /api/toolhost` reported `stopped`; `POST /api/toolhost/start` returned `failed` naming the missing image while the console
  stayed healthy; creating `tools/active/demo-tool` and restarting made startup attempt the toolhost and log the missing-image warning.
  The CI container smoke (with `limes-toolhost:dev` built) verifies the other half: no toolhost container at startup, explicit
  `POST /api/toolhost/start` running and passing the toolhost container assertions, and restart keeping it running.
- **Not run:** a real model provider over HTTPS (no key; the provider was a local HTTP
  mock), a real Docker/Podman/kubectl runtime, Kubernetes or the Kiri k3s
  channel, a desktop browser, a Windows CI runner, and installers/signed binaries.
  [limitations](limitations.md) records these; the two-artifact gateway fix and its root cause
  are in [gateway/README.md](../gateway/README.md).
## What is not run locally
- **Docker/CI-only, not run in the local loop:** `just console-container-test`
  (`tests/console_container_tests.sh`; **817** container assertions in CI, not part of `just check`; CI sets
  `CONSOLE_CONTAINER_TESTS_REQUIRE=1`; covers
  ADR 0031 files, P2 `host_bridge` and ADR 0035's no-`provider.key`/secrets/registries/managed
  toolhost/skills checks), the builder/toolhost image checks and `limes:dev`/console-image
  smokes (CI `packaging`; release `verify`/`publish` also build and smoke the published
  toolhost image).
  Outside `just check` but run in CI/release: `just moon-console-smoke`/`-golden`,
  `just ui-test`, `just edge-test` and the Node launcher tests (151 via Bun: 151 pass on POSIX;
  138 pass + 13 POSIX-only skips on Windows; CI runs `node --test`).
- **No live recorded run from this tree:** Docker/Podman/Kubernetes console plus
  file/repo/project/DB/tool flows (and P2 host bridge); WAL on Windows/Kiri DrvFs
  (unsupported); macOS launch/volume/picker/browser; rootless vs rootful Podman; a real model
  provider over HTTPS (no key; the provider was a local HTTP mock); a real
  Docker/Podman/kubectl runtime, Kubernetes or the Kiri k3s channel, a desktop browser,
  Windows, and installers/signed binaries; the PowerShell/osascript pickers
  (injectable/unit-tested, no Windows/macOS CI runner). The Alma9/Kiri containerized console
  session above is recorded for the Linux+Kiri shape only.
- **Design limits:** PDF/Office previews are download-only; P1a has no human-file
  delete/overwrite; PR/`gh`, SSH remotes, force push, zip bundles, live project checkouts,
  multi-repo/GitHub App flows, the MCP `record_artifact` call form, a tool-first
  workspace-files capability, P3 connectors, Phase 2 `session.db`/`usage.db` and Phase 3
  Postgres/multi-node/HA are future. ADR 0037 Phase 4 is partial (Phase 4a/4b): **two**
  derived projections are outbox-backed — derived MCP catalogs and derived tool active dirs — so
  a crash between another cross-store DB row and its derived file can still leave it
  missing/stale until the next explicit boundary; other cross-store projections
  (uploads/sources/workspaces/snapshot blobs, human files, Git seeds, skills bytes/enable
  state) have no outbox row. The old "tool revoke removes the active directory before the DB
  revoke" gap is replaced by **DB-first revoke + visible pending repair**: a persistently
  failing active-dir removal can leave a stale directory that a hot-reloading toolhost may still
  serve until a boundary/reconcile succeeds (the catalog no longer advertises it; the failed
  fact is visible); if the catalog refresh also fails the old catalog stays; last-good active bytes
  for a DB-active tool can still be served while its candidate read fails; `lstat` non-not-found
  errors are treated as `Unknown`/absent (host-FS EACCES/EIO edge; a sync could mark done with
  inaccessible remnants); a failed startup sync does not block the lazy toolhost start; candidate
  read is lstat-then-read (host-tamper TOCTOU); the toolhost scans hidden/symlinked entries
  (pre-existing); active-dir mutations/syncs share a process-local `tool_active_lock` only (one
  console process per home; no cross-process lock); the pre-existing
  toolhost start/stop-before-row gap remains. Outbox rows are never pruned yet; there is no
  outbox/reconciler UI and no background/automatic reconciler (startup explicit boundaries sync
  active dirs before the existing lazy toolhost rule, materialize the catalogs and may resolve
  open rows, then warn about the rest); the console enqueues exactly `refresh_mcp_catalogs`
  (target `mcp/catalogs`) and `sync_tool_active` (target `tools/active`); an older wave-5 v7
  console treats `sync_tool_active` as an unknown action failed fact and does not maintain
  active dirs (no data loss; keep the pre-upgrade backup); unknown action rows (manually
  seeded) fail factually and remain failed for later passes with no head-of-line guarantee; the
  handler key is the action only. The global and per-session catalog writes are both attempted and
  joined, so a partial failure can leave one new file: catalogs are non-authoritative and the
  signature/rows stay failed until the next boundary/reconcile repairs them (no atomic rollback
  across catalog files is claimed); active-dir sync fails per tool without aborting the others
  and preserves the last-good dir. **ADR 0037 Phase 2 is partial (wave 5 = Phase 2a):** the
  secret store and tool artifact store now live in `console/durable`, but the remaining main
  file/blob store (`files.mbt` incl. `artifact_manifest.mbt`, `human_files.mbt`, `git.mbt`,
  `skills.mbt`) and toolhost lifecycle still live in `console/launcher`; tool manifest
  validation moved to durable rather than core (core policy/validation target debt); tool
  candidates are authoritative artifact bytes and the active dirs are a derived outbox-backed
  projection (`sync_tool_active`, wave 6) synced from DB active tools + candidates at
  activation/revoke/startup/reconcile boundaries (the model cannot write the store; the candidate
  manifest `name` must equal the desired active name; last-good preserved on per-tool failure;
  candidates never deleted; failed activation rolls back from the DB active set, not blind
  remove-by-name). The CI-only
  container smoke asserts `user_version=7` and the outbox table (updated for wave 4; run by CI
  `packaging`).
