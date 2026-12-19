# ADR 0027 — Streaming observations, richer stops and a live tail: implemented

Status: accepted
Date: 2026-12-20

## Context

[ADR 0026](0026-streaming-observations-upstream-ready-deferred.md) established that the async
stack on wasmtime 51.0.2 can carry a Component Model stream from host to guest, recommended an
event/result shape rather than bare `stream<string>`, and deferred Stage C on cost/benefit. It
also named two cheaper steps that needed no WIT change: a richer host-side `execute-until`
(multiple patterns and hang detection) and a live chunk log for `limes watch`.

This ADR records the decision to build all three together, as WIT `limes:agent@0.3.0`: the
guest loop consumes chunks, the host streams commands across the local and OpenSandbox
backends, and a person can follow a running command in `limes watch`. ADR 0026's deferral is
superseded; its upstream analysis, event-shape recommendation and cleanup lesson (group kill,
never a blocking join in an event-loop `Drop`) remain the basis. The Freehand rule is
unchanged: the host records facts and the guest/model decides; there are no automatic retries
and no host planner.

## Decision

### 1. WIT 0.3.0: events and two `work` shapes

`kernel/wit-agent/world.wit` is `package limes:agent@0.3.0`. The package bump is breaking: a
component built for `0.2.0` cannot be loaded by a `0.3.0` host, so every harness component is
rebuilt against the new world. The five imports, zero WASI and the shape of `exec-result` are
unchanged.

```wit
record exec-result { exit-code: u32, output: string, stopped-early: bool }

variant exec-event {
  chunk(string),
  finished(exec-result),
  failed(string),
}

execute-until: async func(shell: string, timeout-s: u32,
                          stop-on: list<string>, hang-s: option<u32>)
  -> result<exec-result, string>;

execute-stream: async func(shell: string, timeout-s: u32, hang-s: option<u32>)
  -> result<stream<exec-event>, string>;
```

`execute-until` keeps its method name and gains a pattern list and an optional silent-command
window. `execute-stream`'s outer `result` reports a failure to start (shell denied, spawn
failure, sandbox unavailable); once the stream exists, chunks and exactly one terminal
`finished` or `failed` event carry the rest. `exec-result.stopped-early` now covers a pattern
match, a hang, and a streaming reader that stopped reading — the field's shape did not change.

### 2. Guest action and policy

The model's single-command `exec` action gains three optional fields beside `shell`,
`timeout_s` and `background`:

| field | accepted | notes |
|---|---|---|
| `stop_on` | a string **or** a list of non-empty strings; at most 16 patterns, each at most 256 chars | empty strings / blank entries are dropped; an all-empty value is absent; errors `bad-stop-on`, `stop-on-too-long`, `stop-on-too-many` |
| `hang_s` | integer 1..=86400 | seconds without any output before the host stops the command; wrong type or out of range is `bad-hang` |
| `stream` | boolean, default `false` | wrong type is `bad-stream` |

`protocol.compile` canonicalises the fields: a single-string `stop_on` becomes
`"stop_on":["…"]`, `hang_s` is emitted when present and `"stream":true` when true. The batch
form (`commands`) is unchanged, and `background:true` keeps the shell-task path; none of the
three fields applies inside a batch item or to a background command.

The loop chooses the host call: `stream:true` uses `work.execute-stream`; otherwise a non-empty
`stop_on` or a `hang_s` uses `work.execute-until`; plain `exec` keeps `work.execute`. In the
streaming read loop the guest accumulates chunks and reads until a terminal event. On the
first pattern in list order that appears, the guest drops the stream (the host kills the
command's process group) and writes `output` plus `[stopped early: output matched "<pattern>"]`
and `[exit 124]`. `finished(res)` contributes `res.output` and `[exit N]`; `failed(msg)` becomes
`[harness] the command could not run: <msg>`; a stream that closes without a terminal event
becomes `[harness] the command stream ended without a result`. Non-streaming `execute-until`
uses the host's existing note format. The prompt tells the model the same thing the runtime
does: chunks let the harness react and stop early, but the model still receives the result at
the end of the turn — it does not observe the command live.

### 3. Host semantics, streaming and the live log

`stop_on` is a literal substring match over the accumulated output; the first pattern in list
order that appears wins. A match, a `hang_s` silent window (reset on every chunk), or a reader
drop kills the command's process group, sets `stopped_early`, and leaves exit code 124 (the
human's `SIGUSR1` stop keeps exit 130 and its existing marker). The model's own `timeout_s`
deadline is not `stopped_early`; it keeps `[killed after <N>s timeout]`. When the guest drops a
stream, the host appends `[stopped early: the reader stopped reading]`; a terminal event may
be discarded. Chunks are raw (UTF-8 lossy) and uncapped mid-stream; `finished.output` and the
exec record keep the same `trim_tail` cap as `execute`.

A streaming command writes one `kind: "exec"` row to `exec.jsonl`, one `command.started`
journal fact (with `"stream": true` and `hang_s` when given) and one `command.finished` fact,
and `log/last-command.txt` on completion or reader drop, exactly like `execute-until` and
`execute`. The local backend pumps stdout/stderr chunks (`run_shell_watch`, `run_shell_stream`)
with the existing process-group, human-stop, timeout, truncation and escapee-sweep logic. The
mock sandbox scripts patterns, hang and stream sequences for host tests; the OpenSandbox
client extends its foreground SSE loop so patterns, hang and a streaming variant work and a
reader drop interrupts the command. `SandboxCapabilities::supports_streaming` stays accurate.

While a single foreground command runs (plain `execute`, `execute-until` or `execute-stream`; a
background task writes its own log under `log/tasks/`, and concurrent `execute-many` commands
do not share one live tail), the host keeps a best-effort live log at
`<session>/log/live-command.txt`: created or truncated at command start with `$ <shell>\n`,
raw output appended and flushed as chunks arrive, and removed when the command ends
(completion, stop, hang, drop, or a start failure after creation). Write errors are ignored
and never fail the command. `limes watch` tails that file while the session runs, with offset
tracking that resets on truncation or removal; text mode prints the new bytes raw and `--json`
prints one JSON object per read of new output (`{"kind":"live","detail":"<text>"}`); the
timeline rows still print as before, so the finished command row repeats what the tail already
showed.

### 4. What stayed

Five typed imports and zero WASI; the `exec-result` record; `last-command.txt`;
`exec.jsonl`'s chain; the human `SIGUSR1` stop (exit 130) and the deadline timeout (not
`stopped_early`); the batch action; the background-task path; and the boundary that the model
still acts at turn boundaries. Streaming changes *who decides* mid-command — the guest/harness
can now apply stateful policy to chunks — not what the model observes during the command. No
new process or scheduler was added; every streaming command is still one process group owned
by the host, killed on drop, hang or session end.

## Consequences and remaining limits

- The model still sees command output only at turn end; streaming serves guest/harness policy
  (pattern lists, hang detection, early drop), not live model observation.
- A streaming early stop's guest-side note is built from the chunks the guest saw; the host's
  own record (`exec.jsonl`, journal, `last-command.txt`) is where the host's word lives.
- `<session>/log/live-command.txt` is best-effort display state, not evidence: it can lag or
  miss writes and is removed when the command ends. `limes watch` prints the live bytes and
  then the timeline row, so the final command row repeats the output it already tailed.
- `stop_on` matching is literal substring matching, first pattern in list order; there is no
  regex, and patterns are bounded (16 entries, 256 chars each). `hang_s` is a no-output window,
  not a total runtime bound; `timeout_s` remains the deadline.
- OpenSandbox streaming, patterns and hang are exercised against the in-test mock server only;
  no real OpenSandbox server has run this tree, and the existing "a stop can miss a foreground
  command before it is registered" gap is unchanged.
- `error-context` is still unsupported by the MoonBit generator (`todo!()`), streams still
  cannot combine with fixed-length lists, and each concurrent stream consumes fibers against
  the per-store default cap (`max_fibers`, 64). A console live view is not implemented; the
  live log is read by `limes watch` today.

## Verification

The change is covered in the tree by the host unit and integration tests (pattern lists,
hang, chunks arriving before the end, reader drop killing the process group, human stop,
`exec_log`/journal rows, scripted mock sandbox, and OpenSandbox SSE streaming in the provider
conformance suite), the offline shell suites (`tests/host_tests.sh` for the end-to-end
`stop_on`/`hang_s`/`stream` actions, `tests/cli_tests.sh` for the live `watch` tail and JSON
mode, `tests/exec_log_tests.sh` for the `stopped_early` rows, and the harness-conformance check
that a streamed `stop_on` command ends early under both shipped loops), and the kernel tests
for action compilation and prompt text. The root revalidates the build,
suites, scripted end-to-end runs and `just docs-check` before commit; the exact gate results
belong to that run, not to this ADR.
