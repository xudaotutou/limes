# Console black-box contract harness

```text
console/tests/ -- MoonBit console candidate vs the checked-in golden store
                  + optional oracle-vs-candidate parity against a supplied Rust binary
```

The **golden store** under `golden/` is the contract reference: the normalised transcripts
of 43 scenarios. All 43 are candidate-recorded snapshots under
[ADR 0024](../../docs/adr/0024-candidate-recorded-goldens.md): the 18 originally captured
from the removed Rust console and the 25 candidate-recorded ones were all re-recorded from
the MoonBit candidate for ADR 0035 on 2026-12-22 (the earlier lineage is kept in the
provenance notes below). Each case's lineage is recorded in the manifest's `recordedFrom`
(documented under *Golden mode and the golden store*). This directory drives the **MoonBit
console binary** over real loopback sockets, under isolated throwaway `$LIMES_HOME` fixtures
and fake container runtimes, and diffs everything a caller can observe:

- HTTP status, contract headers, JSON/text bodies (raw path bytes are sent on the
  wire, so `..` and `%2f` traversal cases reach the server un-normalised);
- session files and trees the console writes (`human/…/inbox.jsonl`, `sessions/<id>/owner`,
  the `audit/` usage-ledger directory, the derived `mcp/catalog.json` and
  `mcp/catalogs/<session>.json`, the logical `console.db` tables (`launches`,
  `console_audit`, `file_sessions`, `sources`, `artifacts`, plus the schema-v5 registry
  tables when they hold rows: `providers`, `provider_sessions`, `mcp_servers`,
  `mcp_server_sessions`, `skills`, `secrets` metadata and the `toolhost` singleton),
  retention effects, …). New sessions no longer write `launches.jsonl`,
  `console-audit.jsonl` or `files/<session>/{sources,artifacts}.json`: those legacy files
  are import-only input, consumed once and renamed `.imported`. The console's secret store
  is pointed outside the state home (`{HOME}/../secrets`), so secret bytes never enter a
  golden transcript; generated secret ids are normalised to `<SECRET_ID>`;
- the fake runtime's invocation log: `podman`/`docker`/`kiri` argv, which invocation saw
  `LIMES_API_KEY` in its environment, and `kubectl` argv + stdin Pod manifests.

One scenario is written once. In the default **golden mode** only the candidate runs, and its
normalised transcript is diffed against the golden file; when a Rust console binary is
supplied explicitly (`--oracle-bin`), **parity mode** runs the same scenario on both sides
and diffs the normalised transcripts. There are **43 cases** across 6 groups.

Everything here is test code: no production package, Rust crate, `moon.work` or
`justfile` is modified by this harness.

## Scope: a drift detector, not a specification

The golden store records what the **prototype** console did, not a designed contract: the
Rust console it was captured from was a working prototype, and the MoonBit port matched it
case by case. Neither side was specified beyond these transcripts. So:

- the store's job is to catch **accidental drift** in behaviour that already existed — a
  changed status, header, body, file or runtime invocation shows up as a diff;
- it is **not a coverage target**. A behaviour with no golden case is not "untested" here and
  does not need one to be added; new behaviour is tested where its intent can be expressed —
  package tests (`console/core`, `console/server`), the shell integration suites, the UI wire
  test, the session-reader corpus;
- a missing case for an endpoint is not a hole to fill. Add one when a scenario is worth
  pinning end to end (it touches auth, secrets, files or runtime argv), not to raise a count;
- the oracle transcripts pin prototype behaviour — compatibility with the deleted Rust
  console is not a goal in itself. When a behaviour changes on purpose, the case is
  re-recorded (or added) under ADR 0024 and reviewed as a diff.

## Authentication contract

The console is **single-person** (ADR 0035): one shared bearer token authenticates every
`/api/*` request (except the public `/api/health` probe). `LIMES_CONSOLE_TOKEN` is the
shared token; `LIMES_PERSON_LABEL` (default `person`; the old `LIMES_CONSOLE_TOKEN_USER` is
removed) is the person label it authenticates as. There are no header, JWT, proxy or
administrator modes: owner fields are attribution, not access control, every session under
the console's home is visible to the token holder, retention report/prune are available to
the token holder, and quotas apply to that one person. The harness pins this surface in
`read/auth_token_required`, `write/*`, `retention/*` and the launcher/k8s cases; it does not
test multi-user identities, ownership hiding or administrator-only 403s.

Registries are **person-managed through the console API** (ADR 0035): the harness creates
providers, MCP servers, secrets and skills through `POST /api/providers`,
`/api/mcp-servers`, `/api/secrets` and `/api/skills/import` (see `read/tools_artifacts`);
there are no operator registry/secret files or `provider.key`. The console's secret store is
pointed at `{HOME}/../secrets` (outside the state home, as in a deployment), so secret bytes
never enter a golden transcript; generated `sec_<24hex>` ids are normalised to
`<SECRET_ID>`. The schema-v5 registry tables enter a transcript only when they hold rows.

## Quick start

```sh
# 1. MoonBit candidate (canonical output: build/console/limes-console)
just moon-console

# 2. Run the contract against the golden store. Golden mode is the default; a stale
#    target/debug/limes-console left from the port is never consulted implicitly.
just moon-console-golden
#    or directly (builds nothing; uses build/console/limes-console if present):
console/tests/run.sh --golden
console/tests/run.sh --golden --candidate-bin build/console/limes-console   # same, explicit

# 3. Oracle-vs-candidate parity, only if you supply a Rust console binary explicitly.
#    The in-tree Rust oracle was removed.
console/tests/run.sh --oracle-bin /path/to/limes-console

# 4. Only when intentionally updating the contract from a supplied Rust binary:
#    regenerate goldens, then re-check the candidate.
console/tests/run.sh --write-golden --oracle-bin /path/to/limes-console
console/tests/run.sh --golden

# 5. Record selected scenarios from the candidate (ADR 0024). Explicit selection
#    (--case or --group) is required; recording never diffs and never runs an oracle.
#    Review the golden diff before committing: it is a contract snapshot.
console/tests/run.sh --record-golden --case read/session_my_feature
console/tests/run.sh --record-golden --group read
console/tests/run.sh --golden

# Useful invocations
python3 -m py_compile console/tests/*.py          # harness self-check
console/tests/run.sh --list                       # 43 cases
console/tests/run.sh --oracle-only --oracle-bin /path/to/limes-console   # 43/43 sanity
console/tests/run.sh --group read                 # one group
console/tests/run.sh --case write/messages_write  # one case
console/tests/run.sh --golden --group launcher
console/tests/run.sh --strict-runtime-protocol    # make runtime-command diffs fail too
console/tests/run.sh --candidate-bin _build/native/debug/build/limes/console/src/src.exe
console/tests/run.sh --keep --report /tmp/parity.txt
console/tests/run.sh --write-golden --oracle-bin /path/to/limes-console --case read/health_public
console/tests/run.sh --record-golden --case read/health_public   # candidate-recorded snapshot
```

Launcher runtime-command differences are advisory by default in both parity and golden
mode (still shown); API/filesystem/semantic differences fail.

Exit codes: `0` all assessed cases passed (or the selected goldens were written or
recorded); `1` at least one API/golden failure (or a strict runtime-protocol failure); `2`
harness/oracle/golden error (candidate or oracle binary missing, oracle sanity check
failed, oracle scenario crashed, golden file/manifest missing or malformed, golden write
failed, or a `--record-golden` scenario that failed its own checks or crashed — nothing is
written for that case). An oracle named by `--oracle-bin` or `LIMES_CONTRACT_ORACLE_BIN`
that is missing is an error, not a fallback. The harness keeps going after failures and
prints a summary; the full diff report is written to
`/tmp/limes-console-contract-<timestamp>-<pid>.txt` unless `--report` is given.

## Files

| file | role |
|---|---|
| `run.sh` | entry point; resolves the repo root and execs `python3 contract_harness.py` |
| `contract_harness.py` | CLI, mode/binary resolution, per-case oracle/golden/candidate-record run, normalised diff, diff classification, report |
| `harness_lib.py` | raw HTTP/1.1 client, process/server management, fixture helpers, fake runtimes, normalisation, transcript snapshot, registry |
| `golden_lib.py` | golden store format: manifest/case load+write, `recordedFrom` provenance, validation, runtime-invocation canonicalisation |
| `golden/` | checked-in golden store: `manifest.json` plus one normalised reference transcript per case under `<group>/<name>.json`; all 43 cases are candidate-recorded snapshots (the 18 originally oracle-captured and the 25 candidate-recorded ones were re-recorded for ADR 0035; history below); each manifest entry's `recordedFrom` says which |
| `cases_read.py` | read-only, shared-token auth, static/traversal, messages, soft stop, retention, tool artifacts (`GET /api/tools`) |
| `cases_launcher.py` | read-only 501, local launcher (podman/docker/kiri), status/capabilities, K8s launcher |
| `cases_startup.py` | fail-closed single-person configuration, stdout announcement |
| `.gitignore` | ignores `__pycache__` / `*.pyc` and interrupted atomic golden writes (`golden/**/*.tmp.*`) |

Requirements: Linux/POSIX with `python3` ≥ 3.10 (stdlib only; no curl, no network, no
third-party packages). Launcher/K8s cases, soft stop, locks and symlink cases
are Unix-only and are skipped on non-POSIX; the pure read/write/startup logic is
portable Python but **has only been exercised on Linux** here.

## Binaries

**Oracle (removed; supplied only for parity or regeneration)** — the in-tree Rust console
is gone, so there is no built-in oracle and no default oracle binary. Supply one explicitly
with `--oracle-bin PATH` or `LIMES_CONTRACT_ORACLE_BIN` when you need
oracle-vs-candidate parity, `--oracle-only` sanity checks, or to regenerate goldens with
`--write-golden`. A stale `target/debug/limes-console` left over from the port is never
used implicitly. An oracle named by `--oracle-bin` or `LIMES_CONTRACT_ORACLE_BIN` that is
missing is an error (exit 2), never a fallback.

*Default mode selection.* **Golden mode is the default.** With no mode flag the harness
runs the candidate against the checked-in golden store and resolves no oracle. `--golden`
selects the same mode explicitly and ignores any oracle. `--record-golden` selects
candidate recording (ADR 0024) and never resolves or runs an oracle. Supplying
`--oracle-bin` or `LIMES_CONTRACT_ORACLE_BIN` without a mode flag selects
oracle-vs-candidate parity; `--write-golden` and `--oracle-only` require a supplied oracle
binary.

**Candidate** — `--candidate-bin PATH`, `LIMES_CONTRACT_CANDIDATE_BIN`, else in this
preference order:

1. `build/console/limes-console` — the canonical artifact from `just moon-console`;
2. `_build/native/release/build/limes/console/src/src.exe`;
3. `_build/native/debug/build/limes/console/src/src.exe`.

If another candidate artifact is newer than the chosen one the harness prints a
`NOTE`; pass `--candidate-bin` to test that build. (Different agents rebuild
`_build/native/debug` frequently; `build/console` can lag until `just moon-console` runs again.)

## Options

| option | effect |
|---|---|
| `--list` | list cases (group, name, description, Unix-only, expected divergence) |
| `--case NAME` | run one case (repeatable; `group/name` or bare `name`) |
| `--group GROUP` | run a group: `read write retention launcher k8s startup` (repeatable) |
| `--filter TEXT` | run cases whose name or description contains TEXT |
| `--golden` | candidate-only golden mode (the default): run the candidate and diff it against `golden/`; no oracle needed |
| `--write-golden` | run the selected cases against a supplied oracle binary (`--oracle-bin`; the in-tree oracle was removed) and record normalised goldens + manifest (records from the oracle); no candidate run |
| `--record-golden` | candidate-only recording (ADR 0024): run the selected scenarios against the candidate and write their normalised transcripts + manifest provenance; requires `--case` or `--group`; never diffs and never runs an oracle |
| `--oracle-only` | execute only the supplied oracle binary and its sanity checks |
| `--oracle-bin PATH` | supplied Rust oracle binary for parity, `--oracle-only` or `--write-golden` (the in-tree oracle was removed) |
| `--candidate-bin PATH` | explicit MoonBit candidate binary (relative paths are made absolute) |
| `--strict-runtime-protocol` | make launcher runtime-command differences fail in parity and golden modes (default: advisory) |
| `--max-diffs N` | API/golden differences printed per failing case (default 25) |
| `--verbose` | print more runtime/process/error detail for failing cases |
| `--keep` | keep the per-side temp homes and print their paths |
| `--report PATH` | full report path (default `/tmp/limes-console-contract-<ts>-<pid>.txt`); written in every mode |

`--golden`, `--write-golden`, `--record-golden` and `--oracle-only` are mutually exclusive.
`--record-golden` cannot be combined with `--oracle-bin` or `--build-oracle` (it records
from the candidate; use `--write-golden --oracle-bin` for an oracle run), and it requires
explicit selection: `--record-golden` without `--case` and without `--group` is a parser
error (`--filter` alone is not enough). `--group`, `--case` and `--filter` work with all
the modes that run cases (with `--write-golden`/`--record-golden`, only the selected cases
are written). Supplying `--oracle-bin` (or `LIMES_CONTRACT_ORACLE_BIN`) without a mode
flag selects oracle-vs-candidate parity; `--golden` always wins over an oracle.

`--ignore-runtime-protocol` is accepted as a hidden no-op for old command lines;
advisory is the default.

## How a case works

Each case is a plain Python function taking a per-side context (`ctx`). It runs once
with `ctx.side == "oracle"` and once with `ctx.side == "candidate"`, in fresh
`TMPDIR` work directories with separate homes, user homes and fake-runtime state.
In golden and record-golden modes only the candidate side runs: the oracle-side sanity
checks (`expect_*`, `ctx.check`) were verified when the golden was written, and are not
re-run; candidate-only checks (`ctx.check_candidate`) still run.

```python
@case("messages_write", "write", "a message appends one line ...", env=token_env())
def messages_write(ctx):
    ctx.write_session("demo")                      # fixture before the first request
    ctx.post_json("message valid 1", "/api/sessions/demo/messages",
                  {"text": "please run the tests"}, token=TOKEN,
                  expect_status=200, expect_json={"ok": True})   # oracle-only sanity
    ...
    ctx.check(lambda: ctx.read("sessions/demo/transcript.json") == TRANSCRIPT,
              "transcript is never touched")        # oracle-only sanity
```

- `ctx.request(name, method, path, token=…, headers=…, body=…)` sends a hand-written
  HTTP/1.1 request over a TCP socket and records a step
  (`status`, contract response headers, parsed JSON or text body). `ctx.get` /
  `ctx.post_json` / `ctx.delete` are thin wrappers. `expect_status`,
  `expect_json`, `expect_error_contains`, `expect_body_contains` and
  `expect_headers` are verified on the oracle in parity/oracle mode (a broken oracle
  aborts the case as a harness error instead of being compared); in golden mode they were
  verified when the golden was written and are not re-run.
- `ctx.write_session`, `ctx.write`, `ctx.mkdir`, `ctx.symlink`, `ctx.write_ui`,
  `ctx.write_usage`, `ctx.append_launch`, `ctx.write_key`, `ctx.age_tree` build the fixture
  (mirroring the original Rust harness's fixture builders plus
  exec/timeline/ledger/launch/usage fixtures).
- `ctx.check(...)` is an oracle-only assertion; `ctx.check_candidate(...)` asserts on
  the candidate in an expected-divergence case; `ctx.observe(name, value)` and
  `ctx.observe_runtime(name)` record intermediate observations.
- `ctx.run_process(name, overrides=…, timeout=3)` records a one-off process run
  (`failed`/`timed_out`/`stdout_has_listening`/stderr `markers`); `ctx.observe_announcement`
  spawns the binary with a pipe, waits for a flushed `listening on http://…` line, probes
  `/api/health`, sends `SIGTERM` and records the clean-drain result.
  This is why the rest of the harness does **not** parse stdout to discover a port:
  the server runs on a chosen free port and readiness is probed with a real
  `GET /api/health`. The MoonBit runtime block-buffers stdout on a pipe, so relying on
  the announcement line would make every case wait for shutdown.
- `ctx.fake` exposes the fake runtime state for launcher cases (see below).

After the case body returns, the harness snapshots the home tree and file
contents (excluding `.fake-runtime/`, `sessions/*/host.pid` content and symlink targets) and
the runtime invocation log. Those plus steps/observations/processes form the
transcript that is normalised and diffed.

The structured store is captured logically: `<home>/console.db` appears in `files` (and in
`tree`) as `files["console.db"]` — a JSON document holding the `launches`,
`console_audit`, `file_sessions`, `sources` and `artifacts` tables in their stable read
order — only when it holds rows, mirroring the old append-only logs that did not exist until
something was written. The physical SQLite bytes and the transient `-wal`/`-shm`/`-journal`
sidecars are never part of the transcript, and renamed `*.imported` legacy files are skipped
(an un-renamed legacy file still shows up and fails the golden). Cases read the store through
`ctx.db_rows(table)` and `ctx.db_count(table)` (missing DB → `[]`/`0`; the helpers never
create a DB on a negative check). `ctx.append_launch` seeds legacy `launches.jsonl` before
the console starts so the one-time importer is exercised; if the console has already imported
(a mid-scenario fixture such as `local_status_view`), it inserts the same row into the
`launches` table instead, because a post-import legacy append would be inert.

### Expected divergence

The harness still supports registering a case with `expected_divergence="why"`: its
transcripts are not diffed, candidate-side `ctx.check_candidate(...)` assertions decide
pass/fail, and the golden file is still stored and listed in the manifest. No current case
uses it; `manifest.json` keeps `expected_divergence: null` for every case.

## Normalisation

Both sides run at different times and in different temp homes, so the following
are replaced before diffing; everything else is compared as-is:

| what | becomes |
|---|---|
| fixture home path (lexical and canonical) | `<HOME>` |
| chosen port in addresses (`127.0.0.1:<port>`, `0.0.0.0:<port>`) | `<PORT>` |
| generated session id `<epoch>-<6 hex>` (paths, argv, JSON, files) | `<SESSION_ID>` |
| JSON `ts` / `stopped_at` / `created_at` numbers (including launch/audit rows in `console.db` and file-fact rows), `epoch:<10+ digits>` strings | `<TS>` / `epoch:<TS>` |
| retention report `cutoff` / `age_days` | `<CUTOFF>` / `<AGE_DAYS>` (fixture `last_modified` is a fixed epoch, so exact) |
| stop error text `pid <n>` | `pid <PID>` |
| per-launch MCP capability token: `LIMES_MCP_SESSION_TOKEN=<64 hex>` in argv/env, or the K8s Pod env entry `{"name":"LIMES_MCP_SESSION_TOKEN","value":"<64 hex>"}` | `LIMES_MCP_SESSION_TOKEN=<TOKEN>` / `"value": "<TOKEN>"` |
| parenthesised serde/JSON parser detail after the handler's fixed rejection prefix (`body must be a JSON object with a "text" string (…)"` / the create variant) | `(<REJECTION_DETAIL>)` |

Notes:

- The parser-prose normalisation is deliberate: the pre-cutover Rust/Axum console appended
  `serde_json`'s line/column wording, which is framework-specific; the status,
  the deterministic handler prefix and the `{"error": "<string>"}` shape remain
  exact. Other error text (OS suffixes, launcher/K8s prose, stop diagnostics) is
  **not** normalised and is compared exactly.
- `host.pid` content (a live pid) is excluded; `stop_soft` observes whether the
  dummy `limes` host was actually terminated by `SIGUSR1` instead.
- `sessions/*/.lock` is empty and included; live-lock cases hold a real `flock` from
  Python while the request runs.
- Symlinked static/session escape attempts are compared by status/body sentinel
  checks; auto file snapshots do not follow symlinks.
- The golden store contains only this normalised output. No fixture home path, port,
  live pid, generated session id or wall-clock timestamp is written to `golden/`; the
  fixed fixture values (`last_modified: 1700000000`, `epoch:200`) are deterministic
  test inputs, not captured clocks.

## Diff classification (API vs runtime protocol)

Each difference is classified by path:

- **api** — request results (`steps.*`), side-effect files (`files.*`), `tree`, non-runtime
  observations, process-level startup results.
- **runtime protocol** — the launcher's command sequence to
  `podman`/`docker`/`kiri`/`kubectl` (`runtime.*` and `observations.*runtime*`).

By default runtime-protocol differences are **advisory** in both parity and golden
mode: they do not fail a case (they are still printed with a compact `runtime shape` and
listed in the report). API/filesystem/semantic differences always fail. Pass
`--strict-runtime-protocol` to make runtime differences fail as well. In golden mode
the reference side is labelled `golden` in diff lines (`golden=… candidate=…`), and
runtime invocations are canonicalised (sorted by argv/stdin) on both sides before
diffing; API steps, observations, files and processes are compared exactly.

The MoonBit local launcher is intentionally hardened beyond the removed Rust console (it
preflights both container names with full JSON `inspect`, honours
`LIMES_LAUNCHER_PULL_POLICY` with `image inspect`/`pull`, adds `--user` and session/owner
`--label` arguments, uses profile-specific hardening, and stops by inspecting and
verifying labels before an ID-based `rm -f`), which is why local-launcher runtime-protocol
differences are advisory. The three local-create goldens (`launcher/local_create`,
`launcher/local_create_docker`, `launcher/local_create_generated_id`) were regenerated
from the candidate for the local usage-ledger mount and Kiri `--user` contract (below), and
the console.db re-record on 2026-12-21 refreshed the runtime-protocol baseline of the eight
local-launcher and four K8s cases in the affected set (see *Current results*). **After the ADR 0035 re-record on 2026-12-22 all 43 goldens carry the current candidate's
runtime protocol, so no case is runtime-advisory** and `--strict-runtime-protocol` passes
43/43. The local launcher now runs with console provider leasing (no `LIMES_API_KEY`
inherited by the gateway; gateway argv/env carry `LIMES_PROVIDER_LEASE=1` and the console
internal URL/token; the agent gets `LIMES_SKILLS=/skills` and the read-only
`<home>/skills:/skills:ro` mount), which was captured in the re-record rather than left as
an advisory diff. Future launcher hardening or tool-env changes still show up as advisory
runtime diffs rather than failing a case. K8s launch invocations and Pod manifests are
candidate-recorded too; the K8s provider-key path stays as-is (out of scope for ADR 0035).

## Golden mode and the golden store

The Rust console is gone; the checked-in golden store under `console/tests/golden/` is
the contract reference. It holds 43 case files plus `manifest.json`. All 43 are now
candidate-recorded (`recordedFrom: "candidate"`): the 18 cases originally captured from the
Rust oracle and the 25 candidate-recorded cases were re-recorded from the MoonBit candidate
for ADR 0035 on 2026-12-22 (the history is described in the provenance notes below).

```text
golden/
  manifest.json                 schema, runtime-protocol note, provenance and every case entry
  read/<name>.json              one normalised reference transcript per case
  write/…  retention/…  launcher/…  k8s/…  startup/…
```

> **Provenance note:** `golden/startup/startup_fail_closed.json` was regenerated from the
> MoonBit candidate's normalised transcript after the multi-user removal (header, JWT,
> administrator and proxy scenarios deleted; single-person scenarios kept) and again for
> ADR 0035 (`LIMES_PERSON_LABEL`, no provider-key startup requirement). Do not use the old
> Rust oracle to regenerate this case: it predates the single-person contract and its
> auth-mode scenarios are gone.
>
> **Provenance note (local-create goldens):** `golden/launcher/local_create.json`,
> `golden/launcher/local_create_docker.json` and
> `golden/launcher/local_create_generated_id.json` were regenerated from the MoonBit
> candidate's normalised transcript when the local launcher began creating and bind-mounting
> the usage-ledger directory (`$LIMES_HOME/audit/`, or a custom `LIMES_AUDIT_FILE`'s
> parent directory, at `/audit` in the gateway, with `LIMES_AUDIT_FILE=/audit/<file>` in
> the gateway env) and the Kiri profile began passing `--user`. The reviewed API delta is
> exactly the new `audit/` home-tree entry: `steps`, `files`, `processes` and
> non-runtime observations are unchanged from the previous goldens. The runtime calls
> record the candidate's `--user` and audit mount/env argv, so these three cases were no
> longer runtime-advisory at that point (`local_delete` still showed the Kiri `--user` diff
> as advisory; later candidate tool-env additions made the three advisory again — see
> *Current results*). Do not use the old Rust oracle to regenerate these cases: it predates
> this contract. The other 36 goldens were not touched then; 35 were still Rust-console
> captures and `startup/startup_fail_closed` the earlier candidate-derived exception.
>
> **Provenance note (candidate goldens, ADR 0024):** `golden/read/tools_artifacts.json`,
> `golden/read/tools_empty.json`, `golden/launcher/local_create_idempotent.json` and
> `golden/write/messages_idempotent.json` were recorded from the MoonBit candidate with
> `console/tests/run.sh --record-golden --case …` when `GET /api/tools`, the
> `POST /api/sessions` `request_id` intake and the messages `request_id` intake landed. They
> are candidate contract snapshots, not oracle-parity evidence; the same behaviour is covered
> by the console unit/whitebox tests, the shell integration suite and (for tools) the browser
> wire test. At that point the store was 43 cases: 35 `oracle` + 8 `candidate`
> (`startup/startup_fail_closed`, the three local-create goldens, the two `read/tools_*`
> cases, `launcher/local_create_idempotent`, and `write/messages_idempotent`). The manifest
> is the source of truth for that lineage.
>
> **Provenance note (console.db store, 2026-12-21, ADR 0032):** 22 cases were re-recorded
> from the MoonBit candidate with `console/tests/run.sh --record-golden --case …` when
> launches, console audit and file-fact metadata moved into `<home>/console.db`:
> `read/sessions_launch_only_list`, the four `write/*` cases, the nine `launcher/local_*`
> cases other than `readonly_501` (`local_create`, `local_create_docker`,
> `local_create_generated_id`, `local_create_validation`, `local_create_conflicts`,
> `local_create_idempotent`, `local_start_failures`, `local_delete`, `local_status_view`),
> and all eight `k8s/*` cases. The reviewed API delta is limited to:
>
> - `files`: `launches.jsonl` / `console-audit.jsonl` entries replaced by `console.db` tables
>   whose rows are the migrated records (the torn launch line in
>   `read/sessions_launch_only_list` is skipped by the importer, and its valid rows are now
>   timestamp-normalised instead of stored as a raw string);
> - `tree`: the legacy log entries replaced by `console.db`; four local cases
>   (`local_create_validation`, `local_create_conflicts`, `local_start_failures`,
>   `local_delete`) also gain the `audit/` directory entry their stale goldens had been
>   missing (previously hidden by the 200-diff cap, now fixed in `contract_harness.py`);
> - `steps`: `launcher/local_delete`'s foreign-session error names `<HOME>/console.db`
>   instead of `<HOME>/launches.jsonl`;
> - `launcher/local_status_view` seeds its third launch record into the `launches` table
>   after the one-time importer has run (`ctx.append_launch`), so the steps/observations stay
>   identical.
>
> Because `--record-golden` records the whole candidate transcript, the 12 cases that
> previously carried advisory runtime-protocol diffs (8 local launcher, 4 K8s launcher) also
> refreshed that baseline to the current candidate's MCP/tool env and launcher hardening
> argv; those runtime diffs were pre-existing and unrelated to the DB change. The four K8s
> goldens were recorded once more after the harness began normalising the K8s
> `LIMES_MCP_SESSION_TOKEN` env value to `<TOKEN>`. The store is 18 `oracle` + 25
> `candidate`; at that re-record no case had a runtime-protocol advisory difference. Since
> v0.20.0 the per-session `LIMES_MCP_CATALOG` path again produced 12 advisory diffs until
> the ADR 0035 re-record below.

> **Provenance note (ADR 0035 person registries, 2026-12-22):** all 43 cases were
> re-recorded from the MoonBit candidate with `console/tests/run.sh --record-golden --group
> {read,write,retention,launcher,k8s,startup}` because the console now (a) starts without
> `provider.key` and records the managed/external/unsupported `toolhost` row and derived MCP
> catalogs, (b) labels the person `person` (default `LIMES_PERSON_LABEL`; the old
> `LIMES_CONSOLE_TOKEN_USER` is removed) on owner, audit and gateway-ledger fields, and
> (c) seeds `read/tools_artifacts` through the person API (`POST /api/secrets` and
> `POST /api/mcp-servers`) instead of operator registry/secret files. The reviewed delta is:
> `console.db` v5 gains the `toolhost` row (and registry rows where seeded), and every case
> gains the startup-written `mcp/catalog.json` (plus per-session catalogs for fixture
> sessions); local launcher cases lose `provider.key`, gain the `skills/` dir, the agent's
> `LIMES_SKILLS=/skills` + `<home>/skills:/skills:ro` mount, and the gateway's lease env in
> place of the inherited `LIMES_API_KEY`; local/case owner fields and audit users read
> `person`; `startup_fail_closed` uses `LIMES_PERSON_LABEL` and no longer expects a provider
> key for local; `read/tools_artifacts` lists `chat_tool` before `hello_tool` (DB order) and
> returns `allowedSessions` from the explicit allowlists. No case carried a runtime-protocol
> advisory after this re-record (43/43 also under `--strict-runtime-protocol`). The manifest
> is 43 `candidate`; the historical `oracle` captures are no longer in the store (their
> history is in the notes above).

`manifest.json` lists each registered case by `case` (`group/name`), `group`,
`description`, `file`, `unix_only`, `expected_divergence` and, where recorded, the
optional `recordedFrom` (`"oracle"` or `"candidate"`; a missing field on an old entry
means the historical provenance above, not a default the harness invents). A case file is:

```json
{
  "schema": 1,
  "case": "read/health_public",
  "group": "read",
  "runtime_protocol": "advisory",
  "transcript": {
    "steps": {},
    "observations": {},
    "processes": {},
    "runtime": {},
    "files": {},
    "tree": []
  }
}
```

The golden file itself carries no `recordedFrom`; provenance lives only in
`manifest.json`.

- **Record from the candidate (ADR 0024):** `console/tests/run.sh --record-golden
  --case NAME` (or `--group GROUP`) runs the selected scenarios against the candidate,
  keeps their own candidate-side checks, and writes their normalised transcripts plus a
  manifest that preserves every untouched case's `recordedFrom` and stamps the written
  cases `"candidate"`. Selection is explicit: `--record-golden` without `--case` and
  without `--group` is a parser error, and `--record-golden` refuses `--oracle-bin` /
  `--build-oracle` and is mutually exclusive with `--golden`, `--write-golden` and
  `--oracle-only`. It never diffs and never marks a case passed; a scenario that fails
  its own checks or crashes is an error (exit `2`) and writes nothing for that case. The
  printed lines are `RECORDED <case> (<file>)` and `summary: N golden file(s) written, …`.
  Run `console/tests/run.sh --golden` afterwards to check the candidate against the new
  transcripts.
- **Generate/update from an oracle:** `console/tests/run.sh --write-golden --oracle-bin
  PATH` runs a supplied Rust console binary for the selected cases, verifies its sanity
  checks, and records normalised transcripts; it then rewrites `manifest.json` from the
  case registry, preserving untouched cases' `recordedFrom` and stamping written cases
  `"oracle"`. Add `--case`, `--group` or `--filter` to regenerate a subset (other golden
  files are untouched). `--write-golden` never runs the candidate: only the supplied
  oracle binary is the source. It exits `2` on an oracle sanity/crash error, a missing
  oracle binary, or a write failure. Run `console/tests/run.sh --golden` afterwards to
  check the candidate.
- **Provenance is preserved and validated.** `manifest.json` entries may carry
  `recordedFrom: "oracle" | "candidate"`; the golden transcript files stay unchanged (the
  field is not written into them). Both recording modes carry over untouched cases'
  provenance, and `load_manifest` rejects any other value as a malformed store naming the
  case and the bad value. A malformed manifest fails `--record-golden` with exit `2`
  before anything is written; fix the store first.
- **Check:** `console/tests/run.sh --golden` (or `just moon-console-golden`, which
  builds the candidate and passes `--candidate-bin build/console/limes-console`)
  runs only the candidate, normalises it, and diffs against each golden file. Diffs are
  printed and reported with the same `[api]`/`[runtime]` classification; API
  differences fail, runtime differences are advisory unless `--strict-runtime-protocol`.
  A missing/malformed manifest or golden file is a harness error (`ERROR`, exit 2)
  naming the path; the other selected cases still run.
- **Runtime protocol is marked advisory, not silently dropped.** `transcript.runtime`
  and the runtime observations are stored with the file's
  `"runtime_protocol": "advisory"` marker and compared under the same rules as parity.
  Because the Rust oracle iterates some container/session sets in hash order, runtime
  invocations are sorted by argv/stdin on write *and* before a golden diff, so
  regenerating an unchanged contract is byte-for-byte deterministic and order-only
  oracle noise cannot fail or churn a golden. API steps, observations, files, processes
  and the tree are never reordered. `--strict-runtime-protocol` still turns actual
  runtime argv/stdin differences into failures.
- **Expected divergence:** supported by the harness but unused by any current case; see
  *Expected divergence* above.
- **Default mode:** see *Binaries*. Golden mode is the default, so plain
  `console/tests/run.sh` runs the candidate against this store without resolving an oracle
  (a stale `target/debug/limes-console` is ignored). The report records
  `comparison: candidate-only golden mode …` and the store path. With `--golden` no oracle
  is resolved at all (the justfile recipe `moon-console-golden` also builds the candidate
  first). CI and release run `just moon-console-golden`.
- **A red `--golden` run is never resolved by recording.** ADR 0024's review rule: read
  the diff first; if the mismatch is a real bug, fix the candidate (or report it).
  Recording is for a new scenario or a decided, intentional change to the contract, and
  the commit that records says whether the case is new or the change is intentional. Do
  not hand-edit goldens to make a candidate pass. If the contract intentionally changed,
  update the scenario and regenerate from a supplied Rust console binary
  (`--write-golden --oracle-bin PATH`), or record the reviewed candidate snapshot with
  `--record-golden` when no oracle binary is available. The multi-user-removal update to
  `startup/startup_fail_closed` and the local usage-ledger/Kiri `--user` update to the
  three local-create goldens are such reviewed candidate-derived updates; the two
  `read/tools_*` goldens are the first cases recorded under ADR 0024.

## Fake runtimes

`ctx.fake` installs deterministic POSIX-shell scripts under
`<home>/.fake-runtime/bin/`: `podman`, `docker`, `kiri` (one generic local runtime, logging
to `.fake-runtime/<name>.log`) and `kubectl` (logging argv + `stdin.N` to
`.fake-runtime/kubectl.log`). Scripts are installed automatically when an env value
points at `.fake-runtime/bin/…`; every `{HOME}/.fake-runtime/…` case is
automatically Unix-only.

Local runtime commands (both launchers' shapes are supported):

| command | behaviour |
|---|---|
| `run -d --name <name> [--label k=v …] …` | creates a running container `state/containers/<sha256(name)>/`, prints its 64-hex id to stdout |
| `inspect <id-or-name>` | full JSON array (`Id`, `Name`, `State.Running`, `State.ExitCode`, `Config.Labels`); missing → stderr + exit 125 |
| `inspect --format {{.State.Running}} <name>` / `{{.State.ExitCode}}` | `true`/`false` or the exit code (Rust launcher shape); missing → exit 125 |
| `rm -f <id-or-name> …` | removes matching containers; missing refs → "no such container" exit 1 |
| `image inspect <image>` / `pull <image>` | image present / pull success unless marked |

State controls on `ctx.fake`: `create_container(name, running=, exit_code=, labels=)`,
`set_running(bool)` (flips existing containers; exited ones get exit code from
`set_exit_code` or 1), `set_exit_code(code)`, `containers()`; marker flags via
`set_flag`/`clear_flag`: `run-fails`, `gateway-fails` (by `-gateway` container
name), `rm-fails`, `inspect-fails`, `image-missing`, `pull-fails`. Containers created by
`run` are running with exit code 0; an absent container is "no such container",
matching real runtimes. Negating markers with `clear_flag` restores the working path.

Fake `kubectl`: `--namespace <ns> create -f -` (stdin captured; success prints
`pod/limes-created`), `--namespace <ns> get pod <name> -o json` (serves
`state/pod.json` or a NotFound stderr/exit 1), `get events … -o json`
(`state/events.json` or `{"items":[]}`), `delete pod <name> --grace-period=5`.
Markers: `create-fails`, `get-fails`, `events-fails`, `delete-fails`; fixtures:
`write_pod_json`, `write_managed_pod(session, phase=…, status=…, managed=…, exit_code=…)`,
`write_events`, `clear_pod`. Every invocation records whether `LIMES_API_KEY` was in
the child environment; the K8s cases assert `kubectl` never inherits it and that the
provider key value never appears in argv. Local `run` invocations record the same
presence bit, so the cases verify the key is in the gateway child's environment only,
never in argv and never in the agent invocation. The test provider key is
`sk-contract-test-do-not-leak-4f2b`.

## Coverage (43 cases)

Run `console/tests/run.sh --list` for descriptions. Group summary:

- **read (17)** — `health_public`, `auth_token_required`, `unknown_api_404`,
  `api_methods_and_edges`, `sessions_list`, `session_detail`,
  `session_detail_live_lock`, `session_detail_harness_subtasks`,
  `sessions_events`, `events_rich_timeline`, `sessions_launch_only_list`,
  `static_ui_built`, `static_traversal`, `static_ui_missing`,
  `session_ids_traversal`, `tools_artifacts`, `tools_empty`.
- **write (4)** — `messages_write`, `messages_limits`, `messages_idempotent`, `stop_soft`.
- **retention (2)** — `retention_disabled`, `retention_enabled`.
- **launcher (10)** — `readonly_501`, `local_create`, `local_create_docker`,
  `local_create_generated_id`, `local_create_idempotent`, `local_create_validation`,
  `local_create_conflicts`, `local_start_failures`, `local_delete`,
  `local_status_view`.
- **k8s (8)** — `k8s_create_and_manage`, `k8s_human_claim_rules`,
  `k8s_no_human_inline`, `k8s_key_secret`, `k8s_human_subpath_failure`,
  `k8s_create_failure`, `k8s_key_file_missing`, `k8s_diagnostics`.
- **startup (2)** — `startup_fail_closed`, `startup_announcement`.

The multi-user group (10 header/JWT/ownership/quota/retention-admin cases) and the JWT
32-byte floor divergence case were removed with multi-user auth. Single-person token auth,
person attribution, retention and startup quota validation stay covered by `read/`,
`write/`, `retention/`, the launcher/k8s cases and `startup/startup_fail_closed`; runtime
quota enforcement is not covered by a dedicated remaining case.

Fixture coverage explicitly exercises: `meta.json` defaults/tolerance, legacy and canonical
`memory/transcript.json`, content blocks, `exec.jsonl` (root + sub-agent), task-ledger
merges/harnesses/torn lines, human inbox channels, `console.db` launch/stop rows and
`console_audit` rows (seeded through legacy `launches.jsonl` / `console-audit.jsonl` where
the importer is under test; torn launch lines are skipped by the importer), owner fields and
labels, UI dists with MIME types and escape
sentinels, ephemeral workspaces (empty/old/young/hidden/stray/symlink),
`host.pid`/`.lock` liveness, and the DB-managed MCP registry with tool-artifact metadata
(`GET /api/tools` populated from API-created servers and empty).

## Current results and known differences (snapshot 2026-12-22)

Candidate: `build/console/limes-console`, a release build from `just moon-console` with the
ADR 0035 person registries. The in-tree oracle is gone; the golden store holds 43 reference
cases, all candidate-recorded (`recordedFrom: "candidate"`; see the ADR 0035 provenance note
above).

| run | result |
|---|---|
| `console/tests/run.sh --golden --candidate-bin build/console/limes-console` / `just moon-console-golden` | **43 passed, 0 failed, 0 errors** |
| plain `console/tests/run.sh` | same golden run (golden is the default; a stale `target/debug` oracle is ignored) |
| `--oracle-only` / oracle-vs-candidate parity | not applicable: the in-tree Rust oracle was removed; available only with a supplied `--oracle-bin` |
| golden mode, `--strict-runtime-protocol` | **43 passed, 0 failed** (no runtime-protocol-only diffs remain) |

All 43 cases pass against the current candidate in golden mode with no runtime-protocol
advisory diffs, so `--strict-runtime-protocol` also passes 43/43. The 2026-12-22 ADR 0035
re-record captured the current launcher runtime protocol (local lease env, agent skills
mount, per-session catalogs) and added the schema-v5 `toolhost` row and derived catalogs to
every transcript; the K8s provider-key path is unchanged (out of scope for ADR 0035). The
K8s session token is normalised to `<TOKEN>` in both argv/env and Pod manifest entries, so
those cases are deterministic across runs. `read/tools_artifacts` and `read/tools_empty`
are candidate snapshots (manifest `recordedFrom: "candidate"`), like every other case.

Local usage-ledger and Kiri `--user` contract (2026-12-16): a local launch creates
`$LIMES_HOME/audit/` (the default host ledger is `$LIMES_HOME/audit/usage.jsonl`; a custom
`LIMES_AUDIT_FILE` mounts its parent directory at `/audit`). The gateway container gets a
read-write bind mount of that directory at `/audit` and
`LIMES_AUDIT_FILE=/audit/<file>`; the agent container gets neither. The local launcher
passes `--user 1000:1000` (or `LIMES_LAUNCHER_USER`) to the agent for podman and docker,
and for Kiri too; Kiri remains root-equivalent.

History: the multi-user removal deleted `cases_multiuser.py` (10 cases), its
`golden/multiuser/` files, and `startup/jwt_secret_floor_divergence`;
`startup/startup_fail_closed` was trimmed to single-person scenarios and its golden
regenerated from the candidate. The store went from 50 to 39 cases. The 2026-12-16
local usage-ledger/Kiri `--user` change regenerated the three local-create goldens from the
candidate; the reviewed API delta was the single `audit/` tree entry. The two
`read/tools_*` cases (ADR 0024) took the store from **39 to 41**;
the `launcher/local_create_idempotent` case then took it to **42**, and
`write/messages_idempotent` to **43**. The `console.db` re-record on 2026-12-21 (22 cases,
17 of them previously `oracle`) moved the store to 18 `oracle` + 25 `candidate`. The ADR
0035 re-record on 2026-12-22 (all 43 cases) moved it to 43 `candidate` and removed the
remaining runtime-protocol advisory diffs.

## Adding a case

```python
# in the relevant cases_*.py (imports from harness_lib)
@case("session_my_feature", "read", "what this pins", env=token_env())
def session_my_feature(ctx):
    ctx.write_session("demo")
    r = ctx.get("GET detail", "/api/sessions/demo", token=TOKEN,
                expect_status=200)
    ctx.check(lambda: r.json_or({}).get("status") == "stopped",
              "stale running derives stopped")          # sanity check when an oracle runs
    ctx.observe("my_flag", True)                        # compared on both sides
```

Use `expect_*` for straightforward sanity checks, `ctx.check(lambda: …)` for richer
ones (the lambda is only evaluated on an oracle side), and `ctx.fake` for
launcher scenarios. Keep requests named uniquely. If a new fixture shape is
needed, prefer adding a helper to `harness_lib.py` over ad-hoc file writes.

If you have a supplied Rust console binary, capture the new case's golden from it:

```sh
console/tests/run.sh --write-golden --oracle-bin /path/to/limes-console \
  --case read/session_my_feature
```

Without a supplied oracle binary, record the reviewed candidate snapshot under ADR 0024:

```sh
console/tests/run.sh --record-golden --case read/session_my_feature
console/tests/run.sh --golden --case read/session_my_feature
```

Recording needs `--case` or `--group` (there is no record-everything shortcut), runs the
scenario's own candidate-side checks, and stamps the manifest entry
`"recordedFrom": "candidate"` while preserving the other entries' provenance. Read the
golden diff and commit message: a commit that records a golden says whether the case is
new or the contract change intentional (ADR 0024's review rule). A registered case with
no golden file (or no manifest entry) fails in golden mode with `ERROR` and exit 2 until
captured, so the gate cannot silently skip it. Regenerating with `--write-golden` or
`--record-golden` also refreshes the manifest's descriptions and
`unix_only`/`expected_divergence` flags from the registry.

## Caveats / gaps

- The harness lives in `console/tests/` only; it never edits production code.
- `just moon-console-golden` builds the candidate and runs this suite with `--golden`;
  CI and release run it (and `just moon-console-smoke`). For oracle-vs-candidate parity,
  supply `--oracle-bin PATH` to `console/tests/run.sh`. The harness is not part of
  `just check`; the justfile is lead-owned. `just moon-console` produces the canonical
  candidate artifact this suite prefers.
- Windows: launcher/K8s/lock/symlink cases are skipped and the fake-runtime
  scripts are POSIX shell; the pure read/write/startup cases have not been run
  on Windows in this environment.
- The K8s fake serves one `state/pod.json` regardless of requested Pod name; the
  foreign-label and missing-Pod behaviours are exercised by overwriting/removing
  that fixture, and the label/name verification is validated by the resulting
  diagnostics/status checks rather than by per-name fixture routing.
- Oracle sanity is scenario-level (statuses, key JSON, invariants), not a
  replacement for the console package tests (`just console-test` / `just moon-test`);
  the golden store is not a substitute for the full suite either. This harness compares
  observable behaviour across binaries. `--oracle-only` and `--write-golden` run the
  oracle-side sanity checks; `--golden` trusts the sanity checks that passed when the
  golden was written; `--record-golden` runs the scenario's candidate-side checks but no
  oracle sanity checks. The candidate-regenerated `startup/startup_fail_closed` golden was
  validated with the same process assertions (non-zero exit, no listener, expected stderr
  markers) when it was captured, and the three local-create goldens were validated against
  the previous goldens: only the new `audit/` tree entry changed in the API surface, while
  steps, files, processes and non-runtime observations stayed identical (their runtime argv
  records the candidate's audit mount/env and `--user` flags). The two `read/tools_*`
  candidate-recorded goldens are contract snapshots of `GET /api/tools`; their behaviour is
  independently covered by console unit/whitebox tests, the shell integration suite and the
  browser wire test (ADR 0024).
- Golden mode only exercises the MoonBit candidate; it cannot detect a contract bug
  that was already present in the reference snapshot, and a candidate-recorded golden can
  encode a candidate bug as "expected" if its diff is not reviewed. When the contract
  intentionally changes, change the scenario and regenerate from a supplied Rust console
  binary (`--write-golden --oracle-bin PATH`), or record a deliberate, reviewed candidate
  snapshot with `--record-golden` when no oracle binary is available (as done for
  `startup/startup_fail_closed` after the multi-user removal, the three local-create
  goldens after the local usage-ledger/Kiri `--user` change, and the two `read/tools_*`
  cases under ADR 0024).
