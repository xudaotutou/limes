# Verification

Everything in the suites below is offline: no network, no model API, no container. The
separately recorded real-runtime evidence is at the end.

```bash
just check   # 1825 shell checks + 252 Rust tests + 698 MoonBit tests, all offline
just moon-test   # the kernel, gateway, UI, console and edge MoonBit tests
just provider-test  # console provider registry + keyless gateway lease
just journal-test  # host-owned durable journal + explicit resume
just tool-test  # builder -> manifest -> digest -> toolhost -> MCP
just tool-loop-test  # closed loop: build -> register -> serve -> hot add -> tool-first call
just bridge-test  # P2: built Linux host bridge E2E with a scripted picker (in just check)
just ui-test   # build the browser bundle and run its jsdom wire test (CI ui + release artifacts; needs node + jsdom)
just edge-test   # optional OpenAI/Anthropic, ACP, A2A and skills adapters
just moon-console-smoke   # console loopback smoke (CI test + release verify)
just moon-console-golden  # console 43-case golden contract suite (CI test + release verify)
# Docker only (not in just check): just console-container-test  (CI packaging + release publish; tests/console_container_tests.sh)
# Node bridge + launcher tests: node --test tools/limes-launcher/test/*.test.mjs (CI test + release integration)
```

The shell and MoonBit totals are gated here: `scripts/check-docs.sh` fails if README, this
page and `EXPECTED_CHECKS`/`EXPECTED_MOON_TESTS` disagree; `scripts/check-doc-anchors.py`
(also run by `docs-check`) resolves every relative Markdown link and `#fragment` against
the headings of its target across README, AGENTS, docs and component/release READMEs. The Rust total is published beside
them. Every shell suite prints one `ok` line per check, so the
split is visible in the output instead of being repeated in prose where it would rot. The
sections below say what each suite covers, not how many lines it prints.

**v0.20.0 totals:** **1825** shell checks (`just check`; v0.19.3's 1441 + 382 `bridge-test`
+ 2 deploy = 1825, deploy 122, tool-loop 289), **252** Rust tests (unchanged), **698**
MoonBit tests (wasm 116, js **84**, native **498**; v0.19.3 was 662 = 116/73/473, so +11 UI
bridge tests and native +25: console/src 72→89, core 60→67, server 66→67), **84** UI js tests,
**1297** wire assertions, **114** Node bridge/launcher tests (`node --test
tools/limes-launcher/test/*.test.mjs`, 114 pass), golden **43/43**, and **34** ADRs. The
container smoke is Docker/CI-only (not in `just check`; CI `packaging` + release `publish`); it was updated for the P2
`host_bridge` lifecycle, is not part of `just check`, and was not run in the local loop.

- **Protocol and loop checks**: the kernel fixture's ABI and zero imports, action
  validation and clamping, the `exec` stop/hang/stream fields (`stop_on` as a string or a
  list, the per-pattern and per-list limits, `hang_s` range, `stream` type and typed
  rejections), batch validation (empty, oversized, missing shell, timeout clamping),
  background flags and the `job` action (ops, ids, timeout clamping), typed rejections,
  UTF-8 and quotes across the ABI, the full loop against a scripted model (including a
  streaming command's chunks and an early pattern match), budget stops, session resume,
  `ship`/`adopt` between two nodes.
- **The host suite**, including the cancellation checks: the guest loop really runs commands,
  its output reaches the transcript the guest keeps, a prose reply is rejected inside the loop
  and the loop continues, the meter charges reported usage, a turn-budget stop is a typed
  failure, a batch of two 1 s commands finishes in ~1.15 s with both results in one turn, a
  timed-out command's whole process group is killed, and background tasks behave: handle
  returned without blocking, poll/wait report the real state, the log carries output, `cancel`
  and the per-task deadline kill the group, a session reclaims its tasks, an unknown id is an
  error, and the concurrency cap holds. A resumed session still reports how a finished task
  ended, a task the process died in the middle of is reported as unfinished rather than
  unknown, and a sub-agent cancelled the moment it was spawned ends as cancelled instead of
  running on. A resumed session keeps its start time and accumulates its turns and spend, an
  interrupt exits 130, records `interrupted`, and stops the in-flight command's whole group;
  and a `setsid` escapee is reclaimed by the subreaper sweep without touching a running job,
  the escapee is reclaimed right after its deadline rather than at session end, every
  observation carries the status footer, and the model's own edit to its transcript survives
  the session, and a sub-agent gets its own session directory, can be waited on or cancelled,
  cannot nest past the cap, and is stopped when its parent ends. A command with `stop_on`
  stops on the pattern (0.6 s for a 10 s loop), leaves nothing behind, and runs to completion
  when the pattern never appears. The richer stop and streaming paths are covered too: a
  pattern list stops on the first entry (in list order) that matches, `hang_s` stops a
  silent command with its marker, `stream:true` delivers chunks before the command ends and
  the guest's early drop kills the command's process group, a human `SIGUSR1` stop keeps exit
  130, and the `exec.jsonl`/journal rows carry `stopped_early` and the stream/hang facts. The
  human channel is covered here too: a command no longer
  sees `$LIMES_INBOX`, writing through it fails, a decoy path exported by the deployment is
  not inherited, and a message written to the isolated inbox still reaches the model.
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
- **The model layer**: a 429 is retried and `Retry-After` honoured, a 400 is not
  retried and is classified, a truncated reply becomes a correction instead of a dead run, a
  context overflow makes the guest trim and recover, the Anthropic shape sends `system` at
  the top level with `max_tokens` and reads its blocks/usage, and `limes models` reports the
  endpoint's context windows.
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
- **The durable journal**: the host writes a hash-chained journal of session, LLM and
  command facts; `limes run --session <id> --resume` marks started-without-finished
  operations unknown and passes a factual recovery briefing to the model without
  executing a next action. Events carry a schema version (`v: 1`; an older line without it
  reads as 1, and the hash chain covers the raw bytes either way), `session.resumed`
  records `resume_count`, the briefing states that count as a fact, and the command facts
  include the workdir and the duration in milliseconds. Waits are facts too: `task.wait`
  records the waited task, `timeout_s`, `waited_ms` and the returned state, and a sub-agent's
  `session.started` records `parent` and `parent_call_id`. `limes journal <id> --summary`
  prints a deterministic read model over the same facts (counts, resumes, unknowns, waits,
  last checkpoint), and both it and the briefing pair started-without-finished operations by
  call id and, for tasks, by task id. A checkpoint also carries the recovery-start facts as
  of the turn that wrote it — `resumeCount`, `pendingCalls`, `waitingTasks` — which the
  briefing and summary lines report when present; an older checkpoint without them renders
  unchanged. The suite covers journal creation, explicit resume, the unknown-command fact,
  background task started/finished facts without duplicate terminal records, the wait fact,
  sub-agent parent facts, checkpoint recovery facts re-derived independently from the
  journal, checkpoint verification wired into resume (a stale checkpoint is reported and
  falls back to inbox offset 0), human delivery facts (`human.message`, and no re-delivery
  of a message that a verified checkpoint already covers), checkpoint digest verification and
  torn-tail detection.

- **The tool artifact plane**: `limes-forge` builds a `.mbtx` fixture into
  `tool.wasm + tool.manifest.json`, `limes-toolhost` verifies the Wasm digest,
  translates the manifest's deny-by-default permissions into a moonrun policy,
  and exposes the artifact over JSON stdin/stdout, stdio MCP and HTTP MCP. The
  same suite proves a tampered Wasm is refused, a file read is blocked, a
  runaway tool is killed, output over 1 MiB fails closed, and a caller's
  `LIMES_API_KEY` never reaches the child environment. A final bridge check runs
  `limes-mcp -> gateway -> toolhost` with the gateway's environment fallback and
  proves a wrong session token is rejected. The console section also registers
  the built artifact's metadata on its MCP registry entry and checks
  `GET /api/tools` returns it (name, version, both digests, owning server and the
  session allowlist) behind the operator token, with no URL, credential or
  secret path in the body, 401 without the token and 405 with `Allow: GET,HEAD`
  for POST; the console's unit tests cover the registry validation matrix and the
  `visibility: "session"` rule, which flows through lease and policy.
  The manifest format itself is checked on both sides of the plane: `limes-forge` validates
  every manifest against the schema compiled into it (`just schemas-check` keeps that
  constant honest; [schemas/README.md](../schemas/README.md) describes the gate), while the
  Rust verifier applies its own parser, and `tests/fixtures/schemas/tool-manifest/` is the
  shared verdict corpus both sides assert — a widened or narrowed rule fails `just check`.

- **The tool-loop closed loop**: `tests/tool_loop_tests.sh` (wired into `just check` and
  `just tool-loop-test`) walks the user's scenario offline with the real binaries. The manual
  path: session A (`LIMES_ALLOW_FORGE=1`, shell on) writes a tool, builds it with
  `limes-forge build` and tests it with `limes-forge test`; the operator runs
  `limes-toolhost register` twice (proving idempotency) and `limes-toolhost serve`; the
  console serves the registry, writes the catalogs and accepts a lease; session B
  (`LIMES_ALLOW_SHELL=0`, `LIMES_ALLOW_FORGE=0`) lists the tool, calls it through `limes-mcp`
  and gets the tool result in its transcript and the `mcp:<server>/<tool>` line in the
  gateway ledger, while an arbitrary command is refused. The Phase 1 model-proposed path
  (ADR 0033): a pure-compute tool proposed through `limes_control`/`tool.propose`
  auto-activates (session scope by default), appears in the per-session catalog as
  `limes_tool_<name>` and is called through the gateway at the toolhost's `/mcp/<name>`; a
  capability-bearing tool stays pending, the operator grants it via
  `/api/tool-proposals/{id}/grant`, and it becomes callable; reject/revoke, session versus
  shared scope, and the no-`LIMES_TOOLHOST_URL` (`served:false` / not listed) fact are
  asserted. The operator's **Proposals** view consumes those same `/api/tool-proposals`
  endpoints; its js package tests and wire-test coverage are described below. The suite also asserts the forge refusal (a direct `limes-forge` command with the
  grant off is refused with the forge message; a legacy unset grant still allows it; a
  tool-first session with forge on still refuses arbitrary commands) and the **hot add** (a
  second artifact and session registered while the console is still the same running process
  appear on the next `GET /api/tools`, update the catalog, and lease/call through the same
  gateway). `limes-toolhost register` has unit tests (`cargo test -p limes-toolhost`; the
  tool-contract tests run through `just tool-test`) for entry creation, idempotent updates,
  allowlist merge/dedupe, visibility, collision/duplicate errors, tampered-Wasm refusal,
  preserved unknown keys and `--print`; the console's package tests cover the registry
  hot-reload semantics (A → A+B without restart, catalog rewrite, last-good state and
  byte-identical catalog on a bad edit, recovery after a later valid edit, lease after
  reload) and the MCP wiring (the MCP variables reach the console catalog, the gateway gets
  the lease env and no provider key, and the agent gets its per-session catalog, session
  token and grants).

- **Model-proposed tool sedimentation (ADR 0033 Phase 1)**: `console/db` tests cover schema
  v4 (tables, columns, indexes, CHECKs, foreign keys and append-only `control_events`
  triggers), fresh-v4 creation, v1/v2/v3→v4 migrations with rows preserved and newer-version
  refusal, the tool/build/grant/event APIs, one-live-name / one-row-per-`(name, version)` /
  one-live-grant constraints, status transitions (`pending`→`active`/`rejected`,
  `active`→`revoked`), counts, grant revoke and failure atomicity. `console/launcher/tools`
  tests cover manifest/path/digest/size validation, `permissions_empty`, the 200-live/64-
  pending quotas, candidate storage, atomic active replacement, removal on revoke, file modes
  and rollback. `console/server` tests cover `POST /mcp` (internal bearer +
  `x-limes-session-id`, missing/wrong auth 401, missing/bad session 400/403, wrong method 405
  `Allow: POST`, `tool.propose` replies, `-32000`/`-32601`/`-32602` errors, proposals
  disabled), the operator API (`GET,HEAD` list/detail and `POST` grant/reject/revoke statuses,
  `control_events`, no `console_audit` rows), catalog merge, per-session catalog writes,
  reserved names and `served`. Gateway tests cover `session_header` (added only when the lease
  says true; external/legacy unchanged; caller-supplied session header never forwarded).
  `limes-toolhost` tests (`crates/toolhost/tests/serve_dir.rs`) cover directory mode: usage
  errors, per-tool `/mcp/<name>` routing, wrong/missing tool name rejection, hot add/remove/
  replace, invalid/duplicate skip with warnings, idempotency and legacy manifest mode. The
  golden contract stays at 43 cases (12 advisory runtime-protocol diffs are not golden
  changes; no golden edits).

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
  one `moonrun`. It is part of CI, not `just check` and not the release workflow — neither
  image is published to GHCR, and because tags run only the release workflow, release relies
  on main CI at the same commit for these dev-image checks. Locally, the binary-level half is
  covered by `just forge-static` + a static forge build of a fixture, and `just toolhost-musl`
  + a musl toolhost run of one with a copied `moonrun`.

- **The containerized console and socket launcher** (`just console-container-test`, i.e. `tests/console_container_tests.sh`): a
  Docker-host smoke (CI `packaging` and release `publish`), not part of `just check`; run
  outside CI it skips cleanly
  (exit 0 with a message) when `docker`, passwordless `sudo` or the images are missing, and CI
  sets
  `CONSOLE_CONTAINER_TESTS_REQUIRE=1` so a missing precondition fails instead of skipping. It
  re-execs under `sudo` when a non-root runner can, so the root bootstrap is exercised. With a
  temp `LIMES_HOME`, temp config dir and
  a dummy `provider.key` written by `limes-console setup`, it runs
  `setup --runtime docker --image ... --console-image ... --no-pull` then `start --detach
  --no-open`, and asserts the console container carries the three ownership labels, is on
  `limes-console-net` with alias `limes-console`, has the expected env (`LIMES_LAUNCHER=socket`,
  `LIMES_LAUNCHER_PROFILE=docker`, `LIMES_LAUNCHER_HOST_HOME`, the internal URL/token, the
  provider-key path, `LIMES_MCP_INTERNAL_TOKEN`, `LIMES_CONSOLE_TOKEN`), mounts
  state/config/socket, and answers `GET /api/health` and `GET /api/tools` with the printed
  token. It creates a session through the API and inspects the agent and gateway containers:
  both on `limes-console-net`, sharing a network namespace, with the session labels, the
  gateway carrying the console lease env and the agent carrying
  `LIMES_MCP_CATALOG=/state/mcp/catalogs/<session>.json` and `LIMES_MCP_SESSION_TOKEN` (never
  the provider key); `DELETE /api/sessions/<id>` removes both. Soft stop is exercised with a mock
  LLM on the host: `POST /api/sessions/<id>/stop` must return 200 and the in-flight command's
  `exec.jsonl` row must show exit 130 and `stopped_early` (CI's `REQUIRE=1` turns an
  unreachable mock into a failure rather than a skip; a local run reports the skipped phase
  and the launcher/server unit tests still cover the request). `limes-console down` must
  remove only the console container while state, launch records and session directories
  remain, and a second `down` is a no-op. CI's `packaging` job builds `limes:dev` and
  `limes-console:dev` (and the static console) before running it, alongside the existing
  smokes; release's `publish` job runs the same smoke against the `:release` images it built
  (`CONSOLE_IMAGE=limes-console:release`, `SESSION_IMAGE=limes:release`) before pushing
  anything. It does not run in the dev container or in `just check`, so it is not part of the
  published offline check count. Since ADR 0031 it also has a **files phase**, extended by
  P1a with human files and a model-declared artifact (below).

- **The session file I/O surface (P0 + P0.1 + P1a + P1b)** ([ADR 0031](adr/0031-session-file-io-sources-workspace-artifacts.md)):
  the console package tests cover the launcher's file store — relative-path normalization
  (accept/reject: `..`, `.`, absolute, backslash, colon, NUL/control, over-long and over-deep
  paths), `FileLimits` parsing and bad-env errors, upload
  begin/append/finish/hash-mismatch/size-mismatch/oversize/expiry/delete/prune, source
  validation (count/total/duplicate/expired), materialize + source rows in `console.db` (no
  `sources.json` written for new sessions) + duplicate-target refusal + rollback, the
  **host-owned layout** (metadata in `console.db` `file_sessions`/`sources`/`artifacts`;
  snapshot blobs under `files/<session>/artifacts/`; never under the agent-writable
  `sessions/<session>/`; decoys in the session dir are ignored; the console resolves a session
  (record or launch record) before file routes and snapshotting requires the session record
  directory; rollback removes the `files/` dir it created), the bounded workspace tree (work copy vs seed, truncation,
  heavy-dir skipping, symlink refusal), previews (text allowlist, raster magic,
  unsupported-type and oversize markers), download, diff read, artifact
  snapshot/pin/idempotency/replace/limits and the not-running rule, the K8s manifest's
  workspace volume with and without `state_pvc`, and the **P1a human-file and declared-manifest
  paths**: `attach_human_file` (running-session requirement, staged-upload validation reuse,
  normalized nested names, same-name/conflict and shared source-limit errors, `hf_<24 hex>`
  ids, `0755` human dirs/`0644` files readable by a different-uid agent with a pre-existing
  human-dir mode preserved, DB failure rollback/pruning, staging consumed only on success, no
  message written, no workspace/seed change) and `list_human_files`; the
  `outputs/artifacts.json` reader/snapshot (valid/invalid/oversized manifests, title
  default/length, duplicate first-wins, missing/non-regular/symlink/outside paths skipped,
  manifest excluded from outputs, declared-under-`outputs/` replaces the convention entry,
  declared-elsewhere adds a `from: "declared"` entry, same-sha keeps the id and updates
  `from`/`title`, changed sha replaces, history kept, declared per-file/count limits,
  transaction rollback), and the **P1b repository/Projects paths**: token resolution
  (`LIMES_GIT_TOKEN`, `LIMES_GIT_TOKEN_FILE` missing/unreadable/empty, config-dir `git.token`
  sibling of the provider key, anonymous; `LIMES_GIT_USERNAME`), child-env filtering
  (`LIMES_GIT_TOKEN`/`_FILE` excluded from session children), stderr redaction; URL validation
  (`https`/`http`/`file` only, userinfo/SSH/leading `-` rejected), ref (branch/tag shallow vs
  7–40 hex commit full clone, traversal/`..`/`//`/`.lock` rejected), branch validation;
  `materialize_repo_source` (clone into the seed root, resolved 40-hex commit, `.git`
  present/excluded from diff, seed-size cap/rollback, duplicate seed/mode conflict, DB-failure
  rollback); `materialize_project_source` (`project_id` lookup, repo clone, `project.md`
  content/mode, missing project, rollback), `push_session_branch` (staged commit with the
  default message/author, default branch `limes/<session>`, HEAD==base no-changes conflict,
  remote failure/no-force, missing work copy, branch override, token never in errors/argv) and
  the `sources` Git row/URL/ref/commit validation.
  The server tests cover the new routes: auth-before-404/405, `PUT` allowed only for upload
  content, upload streaming that bypasses the 64 KiB JSON reader, hash/size/unknown-id errors,
  create-with-sources (tool-first refusal, materialized seed + DB source rows, consumed
  staging, `request_id` replay not re-materializing, launch-failure rollback with staging
  kept), sources list/download, workspace tree/file/HEAD/preview/download/415/413/404 and
  traversal, diff 404, lazy artifact snapshot (including declared `from: "declared"` rows and
  replacement of convention outputs), pin 200/201, artifact download with its
  `artifact_download` audit row, preview, the `/api/host` capability (socket true, K8s
  with/without `state_pvc`, no launcher false), the **eleven audit actions**
  (`attach`/`artifact_pin`/`artifact_download`/`human_file`/`git_push`/`project_create`/
  `project_update`/`project_delete` plus launch/message/stop), P1b's create extensions
  (`sources:[{kind:"git",...}]`, `project_id`, mixed/project+sources 400, unknown project 400,
  invalid URL/ref 400, repo/project require `allow_shell: true` and the files capability,
  repo seed + Git row + `project_id` in the launch record, rollback on clone/start failure,
  `request_id` replay, no staging consumed), `/api/projects` CRUD (exact routes, `Allow`,
  validation, 404, no audit on reads, audit on create/update/delete), `GET/HEAD
  /api/sessions/{id}/export/patch` (headers/filename, **200 with an empty body for a finished
  no-change session**, `GET /diff` empty there too, 404 only before the host has written the
  diff, 413, `HEAD`, unaudited), `POST /api/sessions/{id}/push` (body/branch validation,
  non-repo/running/missing-work-copy/no-changes/remote 409, a no-change push creates no
  remote branch, success shape, `git_push` audit true/false), a Git source in
  `GET /sources` and 400 on `…/content`, and the P1a routes: `GET`/`POST
  /api/sessions/{id}/human-files` (auth-before-404/405,
  `Allow: GET,POST`, exact path, files-off 400, scope 404, not-running/conflict 409, too-large
  413, bad upload 400, K8s human-claim 501, `201 {file}`, unaudited list, `human_file` audit
  ok true/false on the attach rule); the human-file tests also assert the channel modes
  (`0755` dirs, `0644` files so a different-uid agent can read them; a pre-existing human
  directory's mode is kept), and the container smoke asserts the same modes on the host human
  directory, its `files/` dir and `human-note.txt`; a repo session appears in the source list
  as a Git entry (URL/ref/resolved commit, no download) and `project.md` is read-only at
  `/human/project.md` in the project session. The 43-case golden harness stays 43 cases
  (`project_id` is omitted when absent, so existing transcripts stay identical);
  cases whose transcripts observed the legacy JSONL store/error text are re-recorded from the
  candidate for the `console.db` representation (still 43 cases), and the tool-first
  `launcher/local_create_idempotent` case keeps `fsWrite: false`
  because `allow_shell` is false there. The UI wire test exercises the New form's attach/upload flow and **explicit
  shell consent** (P0.1: attaching files never ticks or locks **Run commands**; Create is
  disabled and Ctrl/⌘+Enter refused with a hint until the person ticks it; removing the last
  file resets it to off; no `/api/uploads` or `/api/sessions` request is sent without the
  tick), the
  Sources/Workspace/Outputs/Diff panels, `/api/host` gating (including no file call when
  `files: false`), safe text/image rendering, the download-only (415) and too-large (413)
  preview states, Keep as output, blob downloads with the token only in the
  `Authorization` header, and the P1a UI: composer **Attach file** (enabled only while
  `send_message && running && files: true`, disabled otherwise with a reason title;
  two-step upload → `POST /human-files`; staged rows with Retry/Remove; success clears the
  entry and refreshes the list; failure keeps the entry/error visible and shows a notice;
  retry after an attach failure reuses the staged upload; no auto message and the draft is
  untouched), the human-files list (name, `/human/files/<name>` path, bytes, "(shell
  sessions)" hint; hidden when empty or on non-200; late responses for a previous session
  ignored), the declared-artifact label/title (`from: "declared"` → "declared by the agent"),
  and the Outputs manifest hint (`outputs/artifacts.json`, populated and empty states), and the
  **P1b UI**: New-form Repository (`#new-repo-url`, `#new-repo-ref`, `#new-repo-hint`) and
  Project select (`#new-project`, `#new-project-hint`, `#new-source-hint`; single source mode,
  mutual clearing with staged files, explicit **Run commands** consent for repo/project,
  request bodies for files/repo/project/plain), the Projects view (`#projects-view`,
  `#project-form`, cards, list/create/delete/use-for-new-session, immediate delete, no edit
  form, error/empty/401 states, files-off still lists/creates/deletes but Use disabled), the
  project tag button (`#project-tag`, `project: <name>` / id fallback, opens Projects), the Git
  source row (`#source-row-<sid>`; title, URL, ref, commit, no download), **Download patch**
  (`#export-patch`; bearer fetch, blob, `limes-<id>.patch`, 404 notice "no patch to export yet:
  no diff has been written for this session"), and **Push branch** (`#push-branch-input`,
  `#push-branch`; blank sends `{}` → default `limes/<session>`, success notice `pushed <branch>
  at <commit>` clears input, error keeps input and shows `could not push the branch (HTTP N):
  …`, disabled while running/sources loading/non-repo; the 404 pre-write notice shows, while
  an empty finished diff downloads an empty patch). The
  CI/release container smoke's **files phase** now uploads a file and a nested name, `GET /api/host` reports `files: true`, creates a shell session with
  `sources` from a mock model that waits (bounded) for `/human/files/human-note.txt`, includes
  it in `outputs/report.md` and writes `outputs/artifacts.json` declaring `outputs/report.md`
  with title "Smoke report"; it attaches a human file via two-step upload +
  `POST human-files` (201, DB `human_files` row, host `<state>/human/<sid>/files/human-note.txt`,
  GET list), verifies the seed and DB source rows (nothing under `sessions/<id>/`; legacy JSON
  absent or `.imported`), the agent's `/state` + `/work` + `/human` mounts, list sources and
  download their bytes, check the workspace and diff, the lazy artifact (DB rows + snapshot
  blobs under `files/<id>/artifacts/`; `from: "declared"` report with the declared title and
  the human-note content, plus the pinned note) and its preview/download, a pinned workspace
  file, a traversal refusal, `human_file` audit, and a tool-first session with sources refused
  (400, no containers); `down` leaves the DB rows, human-file row/file, seed and snapshot
  blobs (including the declared artifact) in place. **P1b phase:** the smoke creates a local
  bare repo fixture under the state root, creates a repo session with
  `sources:[{kind:"git",url:"file://…"}]`, has the mock agent edit a tracked file and add one,
  asserts the Git source entry (URL/ref/40-hex commit), the seed (repo + `.git`, `/work`
  read-only to the agent) and DB `mode=repo`/source row, exports the patch attachment with the
  change, pushes `branch:"smoke-branch"` to the bare remote (file://, no token) and verifies
  the remote branch/commit/file with host `git`; a second, **no-changes repo session** asserts
  both `/diff` and `/export/patch` return **200 with an empty body** (an empty attachment;
  the 404 is only before the diff exists, e.g. while running) and that a push answers 409
  `no changes to push` and creates no remote branch; it then creates a project (`POST
  /api/projects`) and
  a project session (instructions read by the mock from `/human/project.md` into the report),
  checks project CRUD/validation, DB v4 (`user_version==4`, `sources` columns, `projects`,
  `mode=repo`, tool tables), the `git_push`/`project_create`/`project_*` audit rows, and that `down` keeps
  the repo seed and the remote branch; no token/key appears in the DB, sources or session env.
  What is not covered here: a recorded live
  file run on Docker/Podman/Kubernetes; PDF/Office previews (download-only by design); PR
  creation/`gh`, SSH remotes, force push, a zip artifact bundle, live project checkouts and
  multi-repo/GitHub App flows (future); the MCP `record_artifact` call form (P1a realizes it as
  the `outputs/artifacts.json` manifest); a tool-first workspace-files capability; P3
  connectors; no human-file delete/overwrite exists in P1a. The **P2 host bridge** is covered in
  [The local host bridge (P2)](#the-local-host-bridge-p2); the 43-case golden harness stays 43 cases.

- **The SQLite control-plane store (Phase 1 + P1a/P1b schema v2/v3 + tool sedimentation v4: `console.db`)** ([ADR 0032](adr/0032-sqlite-wal-control-plane-store.md)):
  the `console/db` package tests run through `moonbit-community/sqlite3@0.2.5` (Apache-2.0;
  vendored SQLite 3.49.1; native+wasm; transitive `moonbitlang/async`, declared 0.22.7 and
  resolved 0.22.11) and cover schema v1/v2/v3/v4/`user_version`, the `meta` flag, WAL
  verification (a refused WAL is a clear error, never a silent fallback), append-only triggers
  on `launches`/`console_audit`, launch append/current/all/find-by-`request_id`/log ordering
  (including repeated `request_id` from stop copies and newest-row replay), audit append/list
  order and `ok` encoding, transactional `file_sessions`/`sources`/`artifacts` save/list/
  delete/get and ordering, `human_files` insert/list/get/duplicate handling, `projects` CRUD/
  ordering/update timestamps, Git source rows (`url`/`ref`/`commit`, `mode='repo'`, validation
  rejecting bad Git rows and mixed modes), the v1→v2 migration (rows preserved;
  `artifacts.from` accepts `declared`; `human_files` created), the v2→v3 migration (rows
  preserved; nullable Git columns; `file_sessions.mode='repo'`; `projects`; fresh DB ends at
  v4; a newer schema is refused and left untouched), the v3→v4 migration (rows preserved;
  `tools`/`tool_builds`/`capability_grants`/`control_events` added empty; fresh DB ends at
  v4; a newer schema refused), tool/build/grant/event API and status/constraint tests
  (including append-only `control_events` and one-live-name/grant rules), and the one-time legacy import
  (torn/malformed lines and entries skipped, `.imported` rename and warning, flag prevents
  re-import, a fresh DB sets the flag, a failed import returns an error and leaves the DB
  unmarked). Caller tests cover `console/core`
  audit and `console/launcher` launch records/file facts through `console/db`, rollback/retry
  and decoys in the agent record; server tests cover the `console.db` error text; the golden
  harness reads `launches`/`console_audit` rows through the DB and its re-recorded cases change
  only the DB-backed store/error representation (43 cases). The container smoke asserts `$STATE/console.db`
  exists at mode `0600` with WAL active (`-wal`/`-shm`), launches/audit/file-fact rows, P1a
  `human_files` rows and P1b `projects`/repo-mode/Git-source rows are in the DB, no legacy
  `launches.jsonl`/`console-audit.jsonl`/`files/<id>/{sources,artifacts}.json` is written for
  new sessions, snapshots remain under `files/<id>/artifacts/` (including the declared
  artifact), a refused create leaves no rows/seed, and `down` leaves the DB, human-file bytes
  and snapshots. `console/db` has no C files or hand-written SQLite bindings: `ffi.mbt` is a
  thin helper over `@sqlite3` with only two libc `extern "C"` calls (`chmod` for the `0600` DB
  file, a no-op on Windows, and `rename` for `.imported`), plus statement glue (`prepare_next`
  for nested SQL, `Value` for nullable columns, `changes()` via `SELECT changes()`, swallowed
  `Statement::finalize` errors, SQLite error text preserved). No HTTP status or error text
  changed, so the loopback and container smoke need no adjustment. `just moon-console-musl` builds
  the 7,454,320-byte static binary (`not a dynamic executable`) against
  `moonbit-community/sqlite3@0.2.5`; the link emits
  `libffi.a(sqlite3.o): unixDlOpen: Using 'dlopen' in statically linked applications…` from the
  extension loader (compiled in, unreachable through the binding's API), alongside the
  pre-existing MoonBit core `statx`/`getaddrinfo` warnings. The moved-off client tradeoffs
  are the older SQLite **3.49.1** engine (no schema change), the loss of the old
  `SQLITE_DQS=0`/`SQLITE_OMIT_LOAD_EXTENSION` compile flags, and the absence of public
  `exec`/`last_insert_rowid` helpers (SQL/prepared statements are used). Deploy parity covers
  the console's own `limes-console-state` volume and the shared-claim mounts, with the
  manifests/README pinning
  `console.db` to the own PVC (not the shared claim), human files/`project.md` to the human
  claim, and repo seeds to the shared claim; the console image carries `git` for clone/push
  (image size note in deploy/README). Not covered here: a live Docker/Podman/K8s
  DB run; WAL on Windows/Kiri DrvFs (unsupported); Phase 2 `session.db`/`usage.db`; Phase 3
  Postgres/multi-node/HA.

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
  session root hidden while the workdir and `$LIMES_TRANSCRIPT` stay writable, the
  `share`/`isolate` network switch, timeout and stop, and a missing or failing `bwrap` either
  falling back (`auto`) or failing clearly (`bwrap`). The provider conformance suite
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
  `db`) cover the API, token authentication, session reader, launcher, the SQLite store,
  the P2 host bridge (console/src 89, core 67, server 67; **436** console package tests in
  all) and the containerized bootstrap CLI logic (below). They run before the shell suites,
  so a broken workspace fails first. Offline and key-free like everything else here.
  **v0.20.0 MoonBit totals: 698** = wasm 116 + js **84** (v0.19.3: 73, +11 P2 bridge tests) +
  native **498** (v0.19.3: 473; console 411→436, including the gateway's 54).
- **LLM provider management**: `tests/provider_lease_tests.sh` starts a real console with
  a provider registry and secret file, a real gateway with no provider key and a mock
  upstream. It checks that the gateway leases the provider, injects the console-owned key,
  prints neither key, and fails closed with 503 when the console disappears instead of
  falling back to an environment key.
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
- **The console suite** (MoonBit package tests, black-box contract harness and source
  gate): the API's auth split (data needs the shared bearer token, the page shell does not,
  401 before 404), id and static-path traversal refusal, the allow-listed writes, no provider
  key in `console/server`/`core`/`session` or the agent's environment/argv, the
  single-operator token and operator label, owner attribution with every session visible to
  the token holder, quotas applied to the operator, retention report/prune open to the token
  holder, and the console audit trail; and — with fake container runtimes and a fake Engine
  exchange — the launcher's argv, labels, rollback and stop, the gateway-only local audit
  mount and its refusal rules, the root-console ownership spec (root-only assertions skip
  when the runner is not root), the **socket launcher** (`LIMES_LAUNCHER=socket`, the
  `kiri-socket` alias, profile parsing for `kiri|docker|podman`, Podman `keep-id`, the
  Engine API soft-stop `kill?signal=SIGUSR1` request and its 404/409 errors, and the
  `stop_command` capability: true for a running socket session, false for K8s), plus the
  containerized bootstrap's `setup`/`start`/`down` flag parsing (including
  `--console-image` and `--socket`), socket resolution, path containment, config round-trip
  and old-file defaults, key selection, config/key permissions, the console-container
  argv/env/mounts/labels/network/user/group rules (root vs non-root, MCP mounts, foreign
  container refusal), and the health-wait/rollback/`down` flow. The legacy host-CLI
  launcher's `setup`/`start` tests remain.
  The package tests are in `console/src`, `console/core`, `console/session`,
  `console/launcher`, `console/server` and `console/db` and run in `just moon-test`. `just moon-console-smoke` drives the built
  binary over loopback (fail-closed startup, port 0, auth-before-404, static/traversal, the
  64 KiB body limit, SIGTERM drain). `scripts/check-console-security.sh`, wired into
  `just check`, is the source gate: only `console/launcher`/`console/src` name a key or spawn
  a process, only allow-listed modules write files (`console/db` is allow-listed for the
  legacy `.imported` renames; with the community SQLite client there is no vendored
  `sqlite3.c` to exclude from the source scan), and MoonBack is imported only by
  `console/server`. The 43-case black-box contract harness in `console/tests/` runs the real
  binary over loopback with fake runtimes and isolated homes, in candidate-only golden mode
  against `console/tests/golden/` — 18 normalised transcripts captured from the Rust console
  before it was removed and 25 recorded from the candidate: 3 earlier candidate snapshots plus
  22 re-recorded on 2026-12-21 for the DB-backed store and `console.db` error text (17 of those
  previously oracle-captured and 5 earlier candidate snapshots re-recorded again). The manifest
  records each case's `recordedFrom`; the per-case lineage is in `console/tests/README.md`
  (`just moon-console-golden` / `console/tests/run.sh --golden`).
  That launcher case also pins `POST /api/sessions` idempotency: a duplicate `request_id`
  returns the original session with `replayed: true` and starts nothing, while a different
  key for an existing session id is still refused as a conflict. The harness normalises the
  launcher's per-launch `LIMES_MCP_SESSION_TOKEN` to `<TOKEN>` so a recorded argv stays
  reproducible.
  The manifest records each case's `recordedFrom` provenance (`oracle` or `candidate`), and
  `run.sh --record-golden --case/--group` is the explicit, reviewed way a new or intentionally
  changed case is recorded from the candidate ([ADR 0024](adr/0024-candidate-recorded-goldens.md)).
  `run.sh` defaults to golden mode when no oracle binary is present; the oracle modes
  (`--oracle-bin`, `--oracle-only`, `--write-golden`) remain for intentional contract
  changes with an externally supplied Rust console binary. CI and release run the golden
  suite and `just moon-console-smoke`, not `just check`. Runtime-protocol diffs are advisory
  unless `--strict-runtime-protocol`; Unix-only cases skip on non-POSIX (the harness itself
  has only been exercised on Linux). See
  [console/tests/README.md](../console/tests/README.md).
- **The UI wire test** (`just ui-test`: `just ui` then `node ui/test/wire.test.mjs`, jsdom): the
  token form, the `Authorization` header, `sessionStorage` instead of the URL, the incremental
  `?since=` poll, a 401 returning to the token form, and the read-only **Tool artifacts**
  panel — the toggle, one authenticated `GET /api/tools`, the artifact cards (name, version,
  visibility, digests, requested permissions, allowlist, input schema), refresh, the empty,
  `500`, `404` and `401` states, no URL/credential text in the rendered panel, no refetch when
  the view is reopened, and selecting a session closing it.
- **The UI Proposals view** (`ui/src/proposals.mbt`, js package tests + `ui/test/wire.test.mjs`):
  the sidebar toggle and view switching (opening Proposals closes Tools/Files/Projects and
  vice versa; selecting a session closes it), lazy `GET /api/tool-proposals` on open/refresh
  (no proposals polling, no action on open), header count/Refresh/Close, loading/empty/error
  states and a 401 returning to the token form, cards (name/version, status, description,
  proposing session, requested permissions with the full-grammar empty display, validation
  presence, created/activated/revoked times), grant in `session` and `shared` scope, reject
  with a trimmed reason and with a blank reason (`{}`), reject/revoke errors, revoke, served
  vs unserved facts, in-flight disabling of all card controls/Refresh with the button labels
  (`Granting…`/`Rejecting…`/`Revoking…`), drafts surviving Refresh/list reloads and
  background-poll preservation, and the Freehand copy (no recommendation/ranking/auto-grant;
  no tool selected or injected). The test count is **84** js package tests and **1,297** wire
  assertions (v0.19.3: 73 / 1,131; v0.20.0 adds 11 P2 bridge-helper tests and 166 bridge wire
  assertions). The existing checks remain green (904 prior labels unchanged and 6 retargeted
  to the base/generated split at v0.19.3).
- **The UI CSS migration (v0.19.2 pilot + v0.19.3 complete + v0.20.0 P2 panels)**
  (`ui/src/styles.mbt`, `ui/src/shell_styles.mbt`, `ui/src/files_styles.mbt`,
  `ui/src/bridge_styles.mbt`, `ui/src/styles_wbtest.mbt`,
  `ui/src/styles_migration_wbtest.mbt`, `ui/test/wire.test.mjs`): the 5
  `styles_wbtest.mbt` tests cover the deterministic generated sheet
  (`@css.stylesheet(luna_styles())`), declarations (layout/border/status-colour/hover/
  focus-visible/disabled/placeholder/`@media`), marker-first + atoms, variant selection and
  class stability. The 6 `styles_migration_wbtest.mbt` tests assert the full old-declaration
  manifest, helper→atom wiring for shared/shell/Files/Proposals and the v0.20.0 P2 panel
  helpers (`bridge_styles.mbt`; P2 declarations in the migrated manifest, P2 marker selectors
  in the atomic-only negative list, 28 P2 helper cases, P2 state/media atoms and purity), state
  variants selecting the right atoms and dropping the overridden group, and helper
  purity/stability. The 221 new
  wire assertions (v0.19.3; the 910 prior already included the 48 v0.19.2 pilot assertions)
  cover the base layer (`index.html` 1,831 B: 11 selectors, 39 declarations), exactly one
  `#luna-css` as the last `<head>` style
  with generated rules (8,219 B, 276 atomic selector rules, 19 media blocks at v0.19.3), every
  rendered atom wired per view, marker-plus-atom classes across the views, one unchanged
  `#luna-css` across view switching/repaints, and no runtime-injected legacy style. P2's Open
  a folder / Save to folder panels are on the same Luna Style API (`bridge_styles.mbt`,
  447 lines / 24 styles / 27 helpers, included in `bridge_styles()`/`luna_styles()`; the sheet
  is **8,625 B** / **290 atomic selector rules** / **22 media blocks**, +406 B / +14 / +3 over
  v0.19.3) and add 166 wire assertions (total 1,297). Full detail is in the
  [v0.19.3 release notes](releases/v0.19.3.md#verification) and
  [v0.20.0 release notes](releases/v0.20.0.md#verification); the v0.19.2 pilot is
  historical in its [release notes](releases/v0.19.2.md#verification).
- Plus the Rust integration tests (`cargo test -p limes --test concurrency`): two sessions in
  one process overlap (2.5 s commands at a 4.5 s ceiling; queued would be >5 s, overlapping
  takes ~3.1–3.3 s), six sessions share one bounded thread pool (~1.4 s, thread count
  unchanged — the property sub-agents will depend on), and a session has exactly one owner.
  The overlap margin was widened for loaded CI runners in v0.19.3 (a runner once took 3.26 s
  against the old 2.6 s ceiling while the sessions did overlap); the property is unchanged.
  These run in CI's `integration` job and release's `integration` job rather than in
  `just check`.

The optional edge has its own `just edge-test` suite (OpenAI/Anthropic wire requests, skill
index + fault checks, an ACP initialize/session-new/prompt turn, and an A2A card + SendMessage,
all against a mock console). It is run by CI's `test` job and release's `integration` job as a
separate step and is deliberately not part of the `just check` aggregate count: the edge
carries the MoonBit protocol ecosystem while the credential gateway stays lightweight.

Every shell suite above is wired into `just check`; none is a side script someone has to
remember. The Rust tests are run by the same target (`host --lib`, `session`, `mcp`, `audit`),
and so are the MoonBit tests (`just moon-test`, before the shell suites), so a change that
breaks one fails the loop. The console's source gate
(`scripts/check-console-security.sh`) is inside `just check`. Two gates are deliberately
outside it: the console's loopback smoke and black-box contract harness
(`just moon-console-smoke`, `just moon-console-golden` / `console/tests/run.sh`), which CI
`test` and release `verify` run as separate steps, and the browser wire test (`just ui-test`),
which needs node/jsdom and is run by CI's `ui` job (`just ui-check`, `just ui`, `just
ui-test`) and release's `artifacts` job (build + `just ui-test`); the MoonBit UI tests run in
`just moon-test` (inside `just check`).

**CI and release jobs (v0.19.3).** Tags run only `release.yml`; `ci.yml` triggers on `main`
pushes, pull requests and manual dispatches, with four parallel jobs:

- `test` — build (`just kernel && just host && just gateway && just gateway-musl`),
  `just bindings`, `just moon-check`, `just moon-test`, console smoke + golden, full
  `just check`, `just edge-test`, Node launcher suite (`node --test
  tools/limes-launcher/test/*.test.mjs`) and `just check-imports`.
- `ui` — `just ui-check`, `just ui`, jsdom setup and `just ui-test`.
- `integration` — `just kernel`, `cargo test --release -p limes --test concurrency` and
  `--test provider_conformance` (rust-cache `shared-key: test`).
- `packaging` — `limes-toolhost:dev` and `limes:code-moonbit` builds + smokes; `limes:dev`;
  both console image variants via `just PODMAN=docker console-images`, asserting the
  Kiri-slim image has no `kubectl`, the full image keeps it, and both `--help` on Alpine;
  `just console-container-test` with `CONSOLE_CONTAINER_TESTS_REQUIRE=1`.

`release.yml` (main, `v*` tags, dispatch) has four jobs: `verify` (full `just check` with
bubblewrap installed, console smoke + golden), `artifacts` (Rust musl chain in parallel with
the MoonBit chain incl. static console + UI; `just ui-test`; uploads `image-artifacts`),
`integration` (Rust integration + edge + launcher), and `publish` (`needs` all three;
rebuilds both `:release` images, runs the baseline image smokes plus
`just console-container-test` against `:release`, then logs in, pushes, attests and writes
the summary). **Coverage:** full offline suite/MoonBit/shell/bwrap/security/docs/tool-loop in
CI `test` + release `verify`; console smoke/golden in `test` + `verify`; UI bundle + wire in
CI `ui` + release `artifacts`; Rust integration/edge/launcher in CI
`integration`/`test` + release `integration`; images + container smoke in CI `packaging`
(dev images) + release `publish` (`:release` images). **Main/PR CI only:** dev-only images
(`limes-toolhost:dev`, `limes:code-moonbit` builder), the Kiri-slim console variant and
`just bindings`; a tag relies on main CI at the same commit for those, and release does not
publish the builder/toolhost images. Branch/tag-protection contexts change (`ci` no longer
runs on tags; release jobs are `verify`/`artifacts`/`integration`/`publish`).
`just console-container-test` honours `CONSOLE_BIN`/`CONSOLE_IMAGE`/`SESSION_IMAGE` overrides
(defaults unchanged); release points it at `:release`.

**Measured wall time** (final branch dispatch, run 50988068014 / 50988072082; baseline in
parentheses): CI `test` **~10m54** (654 s; was 1147 s ≈ 19m07), `ui` ~1m53 (113 s),
`integration` ~3m24 (204 s), `packaging` ~7m17 (437 s; was 428 s); release `verify` ~9m32
(572 s), `artifacts` ~5m27 (327 s), `integration` ~3m53 (233 s), `publish` 62 s (no push; was
part of the 1088 s single job); release wall **~10m34** (was 18m08).
(baseline single `publish` 1088 s ≈ 18m08; a tag ran both CI and release). Runs: CI
50981449694 / release 50981453671; post-fix dispatch CI 50988068014 / release 50988072082.
The final main/tag run gates a release; these are branch-dispatch measurements, not a
claimed tag result. Full tables and the two validation findings (missing `just` in `publish`;
the 2.5 s/4.5 s concurrency margin) are in
[development](development.md#ci-and-release-workflows) and the
[v0.19.3 release notes](releases/v0.19.3.md).

The offline suite never calls a model. For that there is `just smoke-model`: one small
self-checking task (the agent must write a file) against a real OpenAI-compatible endpoint.
It skips unless `LIMES_API_KEY` and `LIMES_MODEL` are set, so CI and the local loop stay
key-free. Verified against the Nous Portal's free model `upstage/solar-mini-4-5:free`
(2 turns, $0, `hello.txt` written, record done with a finish time).

The container is verified two ways: by the `release` workflow on a tag (green on `v0.16.0` — it
builds the musl binaries and both components, runs `version` and `doctor`, runs an offline
session, and checks that the gateway refuses to start without a credential; in the v0.19.3
workflow this is the `publish` job after `verify`/`artifacts`/`integration`), and by hand on an AlmaLinux 9 host
with podman 5.8.2 — `version`, `doctor`, a scripted session, a background task, a keyless
session through the gateway, and the hardened flag set. The current image was later run on
AlmaLinux 9 with Kiri 0.3.3; that evidence follows.

## The local host bridge (P2)

The bridge ([ADR 0034](adr/0034-local-host-bridge.md), v0.20.0) is tested at four layers, all
offline and without a GUI:

- **`console/src` (Linux bridge + lifecycle).** Package tests cover the picker result/cancel/
  `503`/concurrent-`409`, snapshot walk with the skip and secret rules (no override),
  symlinks/non-regular/unreadable entries, sorted POSIX paths, SHA-256 manifest, limits
  (`413` before a grant), path validation, CORS/Origin/Host/Bearer checks, grant operations
  (in-memory, 64/oldest-evicted, snapshot/save purposes), read re-verification (`409` on
  change), `plan` (`overwrites`/`changed_since_snapshot`/`requires_confirmation`), atomic
  write/overwrite confirmation/path+symlink refusal, and the `bridge` CLI/help/state-file
  rules; an in-process `@http.Server` loopback suite drives the protocol with fake picker
  dirs; `start`/`down`/`--detach`/`--no-open` bootstrap tests cover spawning the bridge,
  env forwarding only when it is up, state-file wait, old-bridge replacement, bridge-fatal
  "continue without bridge", `down` stopping it and removing state even when the container
  is absent, and CLI parsing.
- **`console/core` + `console/server` (`/api/host`).** Config tests cover both-or-neither
  env, loopback URL validation, 64-hex token validation, variable-naming errors and token
  redaction; server tests cover `GET /api/host` with `host_bridge: null` (unset/K8s) and
  the `{"url","token"}` object when configured, auth-before-404, and that `/api/health`
  never carries it. Counts: `console/core` **67** tests and `console/server` **67** tests
  (134 combined; +7 config and +1 `/api/host` tests).
- **Node bridge + launcher (`tools/limes-launcher`).** `bridge.test.mjs` covers the same
  protocol rules (CORS/auth/Host/picker/invalid path/grant/walk/read/plan/write/
  changed-since-snapshot/limits/traversal) with a fake picker, plus a real detached
  `bridge` child smoke on loopback with a scripted picker command; `entry.test.mjs`/`args`
  tests cover `up` spawning/awaiting/rolling back the bridge, env passed to the console
  only when healthy, `down` stopping the bridge without a container, state-file handling
  and PowerShell picker command construction/injection. Counts: **114** tests, **114** pass
  (`node --test tools/limes-launcher/test/*.test.mjs`; the seven existing files plus
  `bridge.test.mjs`).
- **Built Linux binary E2E (`tests/host_bridge_tests.sh`, `just bridge-test`, in `just
  check`).** Drives the real `limes-console bridge` with a scripted
  `LIMES_HOST_BRIDGE_PICKER`: `/health`, token/CORS/Host refusals, snapshot walk/read and
  changed-since-snapshot `409`, save plan/write/overwrite confirmation, traversal/symlink
  refusal, limits, state file `0600` and SIGTERM cleanup. Counts: **382** host-bridge assertions (part of
  the **1825** shell checks in `just check`).
- **UI js + wire.** `ui/src/bridge_wbtest.mbt`/parsing helpers cover host-capability parsing
  (`{files, host_bridge}` with `null`/missing backwards compatibility), skipped summary,
  changed-path parsing, save candidates, plan/warning text and bridge error mapping; the
  jsdom wire test drives a fake bridge server for **Open a folder** (pick, cancelled,
  error, summary/skipped, confirm, manifest+file uploads, cleanup on failure, Run-commands
  consent unchanged) and **Save to folder** (candidates, destination, plan warning,
  overwrite confirmation, changed-since-snapshot, success/error, no-bridge hides the controls
  and shows the `#open-folder-unavailable`/`#save-folder-unavailable` fact), plus the existing
  1,131 v0.19.3 assertions. Counts: **84** js tests (73 + 11 bridge helper tests) and **1,297**
  wire assertions (1,131 + 166 new; the existing 1,131 stay green); `build/ui/app.js`
  **1,423,796 B** and `build/ui/index.html` stays the 1,831 B base layer.
- **Container smoke (Docker/CI-only; CI `packaging` + release `publish`).** `tests/console_container_tests.sh` asserts `host_bridge` is
  non-null after local `start`, the recorded bridge answers `/health`, the state file is
  `0600` with a live pid and no token, a second `start` replaces the bridge, `down` stops it
  (pid gone, state removed, `/health` unreachable) and removes the container, and
  `host_bridge` is null where no bridge exists (`serve`/K8s). Golden harness: **43/43
  unchanged**. No Windows CI runner: the Node bridge/protocol tests run on Linux with a
  scripted picker, and the PowerShell picker itself is injectable/unit-tested, not exercised
  on Windows.

## Real-runtime evidence (not part of `just check`)

The offline suite cannot prove an engine accepts the argv or that a runtime's libssl loads.
The recorded evidence below **predates the containerized console**
([ADR 0030](adr/0030-containerized-console-and-socket-launcher.md)): it was gathered with the
earlier host-native Linux console (`setup`/`start` serving on the host) and the Kiri host-CLI
launcher, plus the later Windows/Kiri console-container socket E2E. The containerized Linux
bootstrap and the generalized socket launcher have offline unit coverage and the
CI-`packaging`/release-`publish` `tests/console_container_tests.sh` smoke; a live recorded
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
- **Not run:** a real model provider over HTTPS (no key was available; the provider was the
  a local HTTP mock), a real Docker/Podman/kubectl runtime, Kubernetes or the Kiri k3s
  channel, a desktop browser, Windows, and installers/signed binaries.
  [limitations](limitations.md) records these; the two-artifact gateway fix and its root cause
  are in [gateway/README.md](../gateway/README.md).
