# ADR 0025 — Durable execution: what we take from the mainstream engines

Status: accepted
Date: 2026-12-19

## Context

[ADR 0020](0020-durable-session-journal.md) chose a host-owned append-only `journal.jsonl`
(facts, hash-chained, `started` without `finished` = unknown) and an **explicit**
`limes run --session <id> --resume` that hands the model a factual briefing.
[ADR 0021](0021-lease-and-reaper.md) put ownership/liveness in a deployment-side lease/reaper
contract. Neither says what a mature durable-execution system would add, so this ADR records
that survey and the resulting decision.

Surveyed systems, in two families:

- **Replay family** — replay a durable log through deterministic code after a crash:
  [Temporal](https://docs.temporal.io/workflows.md) (Event History; workflows must be
  deterministic, side effects live in Activities whose results are recorded and reused on
  replay; Signals/Queries, durable timers, Continue-As-New, workflow versioning),
  [Azure Durable Functions](https://learn.microsoft.com/azure/azure-functions/durable/durable-functions-orchestrations)
  (event sourcing; the orchestrator re-runs from the start and short-circuits activities from
  history; durable timers, external events, sub-orchestrations), and
  [Golem](https://learn.golem.cloud/next/concepts/durable-execution) (a WASM agent's every host
  call is an oplog step; replay restores it, with no annotations or determinism rules in the
  agent code).
- **Checkpoint family** — persist a step's result and resume from the last completed step:
  [DBOS](https://docs.dbos.dev/architecture) (library + Postgres, checkpoint workflows/steps,
  recover from the last completed step, durable queues),
  [Inngest](https://www.inngest.com/blog/what-it-means-to-build-boring) (`step.run` memoises its
  result; retries and fan-out; "put the call in a step, record what came back, and decide what
  to do with every kind of answer"),
  [Cloudflare Workflows](https://developers.cloudflare.com/workflows/get-started/guide/)
  (`step.do`, `step.sleep`, retries), [Vercel Workflow DevKit](https://vercel.com/changelog/open-source-workflow-dev-kit-is-now-in-public-beta)
  (`"use workflow"`/`"use step"`), and agent-level
  [LangGraph checkpointers](https://docs.langchain.com/oss/python/langgraph/checkpointers)
  (a state snapshot every super-step, threads, resume, time travel).
- **Orchestration family** — [AWS Step Functions](https://docs.aws.amazon.com/step-functions/latest/dg/welcome.html)
  state machines, notably the callback task token (`waitForTaskToken` + `SendTaskSuccess/Failure`)
  for long-running or human-driven steps.

Two findings matter more than any single feature:

1. **The replay family cannot transfer to an LLM loop.** Its recovery is "re-run the code and
   let the log short-circuit recorded effects". An agent turn is non-deterministic *by
   construction* (the model chooses the next action), and the transcript is the model's own
   memory (ADR 0020: the host never re-serialises over the model's edits). Replaying the same
   history can take a different path — which is also why the experimental Pi Durable only
   replays tools declared `replay: "safe"`, not the run.
2. **What does transfer is the vocabulary of facts**: per-action intent, results, attempts,
   idempotency keys, waits/signals, ownership, checkpoint position, visibility, and schema
   versioning. Pi Durable's own design (per-step checkpoint, `requestId`, signals, restart
   counts) is a checklist of that vocabulary, even though its executor is the opposite of
   Limes'.

The test this ADR applies to every candidate comes from Freehand and ADR 0020:

> **Facts, not judgments.** A new journal field must be something the host *observed*, not
> something the host *concluded* about the task. A new behaviour must not take a decision —
> retry, resume, replay, approve, compact — that belongs to the model, the operator, or the
> deployment.

A classification such as "safe to replay" is a judgment; if it comes from a tool artifact's
manifest it is an operator declaration and must be recorded as such (`declaredBy`), never
inferred by the host. An automatic retry is a decision; recording `attempt` is a fact.

## Decision

1. **Limes stays in the facts-and-explicit-resume model.** It borrows the vocabulary above and
   rejects the executors of both families.
2. **Journal events get a schema version.** Every new line carries `v` (currently `1`); readers
   treat a missing `v` as `1` so old journals keep working. The hash chain keeps covering the
   raw bytes, so old and new lines verify alike. This is the only part of Temporal's
   "versioning" that applies: our journal is read across releases, it is not replayed.
3. **`session.resumed` records `resume_count`**, and the recovery briefing states it. Resumes
   are how a session restarts; the count is a fact an operator or model needs to see a
   crash-loop, not a reason for the host to stop or retry.
4. **Existing command facts are completed, not judged.** `command.started` gains `workdir`;
   `command.finished` gains `duration_ms`. No `replaySafe`, no `retry` recommendation, no
   automatic anything. A per-command idempotency key is **deferred**: the WIT `work.execute`
   call has no such field, and inventing one in the host would be a policy. It arrives with a
   typed tool contract (ADR 0014), where the tool manifest declares it and the journal records
   the declaration with its source.
5. **The control plane gets idempotent intake.** `POST /api/sessions` accepts an optional
   `request_id` (opaque, 1–128 bytes). The id is persisted with the launch record in
   `launches.jsonl`; a duplicate returns the original session with `"replayed": true` and does
   not start anything. This is request deduplication for our own API, **not** exactly-once for
   external effects (ADR 0020 non-goal). Sequential duplicates are covered; two simultaneous
   requests are not serialised — the console is single-operator, and this is stated where the
   API is documented.
6. **What we still reject**, though every surveyed engine has it: automatic replay/retry/
   resume (Temporal activities, DBOS recovery, Inngest `step.run` retries, Golem oplog
   replay), schedulers/queues/worker fleets, in-loop approval (Step Functions callback tasks,
   Temporal signals as approval, Pi Durable `beforeTool` sleep), host compaction, multi-writer
   storage and transactional storage, workflow-code versioning (we have no workflow code), and
   fork/time-travel execution (the journal already allows read-only inspection).
7. **Deferred, with their own decision point** (facts only, not behaviours):
   - **P1 — waiting facts**: `task.wait` with the waited-on task ids and the reason the call
     returned; ownership/parent call ids on `task.started`. No host scheduling.
   - **P1 — a derived summary**: a deterministic read model over the journal (unknown calls,
     waits, resume count, last checkpoint) for `limes journal` and the console — the "visibility"
     idea from Temporal, implemented as a pure function of the journal, not a service.
   - **P2 — checkpoint recovery-start facts** (finished/unknown/waiting call ids) beside the
     current integrity snapshot, and journal segments for very long sessions.
   - **P2 — idempotency for `limes say`/human-channel intake**, once it has a stable message id.
8. **Reopen triggers**: a typed `tools` import (a declared idempotency key and replay class
   would move from "deferred" to "recorded declaration"); a second operator or concurrent
   writers (control-plane dedupe must become serialised); a journal that outgrows one file on
   real sessions; or an operator asking for automatic recovery, which needs its own ADR
   against ADR 0020 rather than a quiet addition here.

## Update (2026-12-20): the typed tools import was rejected

[ADR 0029](0029-wasm-tools-closed-loop-and-no-typed-tools-import.md) rejected the typed
`tools` sixth import, so the per-command idempotency key in item 4 does not arrive through
ADR 0014. The current tool call path is the constrained `limes-mcp` bridge: `limes-mcp call
... --idempotency-key <key>` adds `params.idempotency_key`, the gateway preserves it, and
the toolhost keeps the started/succeeded/failed/unknown record (persisted with
`LIMES_TOOLHOST_STATE`) and never auto-retries an unknown outcome. The journal's command
facts are unchanged, and "a typed `tools` import" is withdrawn as a reopen trigger; a second
operator or concurrent writers still is one.

## Consequences

- Limes' durable layer stays small: a hash-chained journal of facts, a checkpoint, an explicit
  resume, and a deployment-side lease/reaper. The survey changes what the journal *says*, not
  who decides.
- Reading across releases becomes safe: a versioned event can be extended, and an old journal
  keeps parsing.
- A crash-loop is now visible as a number in the briefing without the host acting on it.
- Control-plane retries stop duplicating sessions, with a documented limit (sequential only).
- The comparison with Temporal/DBOS/Inngest/Golem/LangGraph lives here, so a future proposal to
  "add durable workflows" starts from an argument about replay and the Freehand boundary
  instead of a feature list.

## Sources

Temporal [workflows](https://docs.temporal.io/workflows.md); Azure Durable Functions
[orchestrations](https://learn.microsoft.com/azure/azure-functions/durable/durable-functions-orchestrations);
Golem [durable execution](https://learn.golem.cloud/next/concepts/durable-execution); DBOS
[architecture](https://docs.dbos.dev/architecture); Inngest
[what it means to build boring](https://www.inngest.com/blog/what-it-means-to-build-boring);
Cloudflare Workflows [guide](https://developers.cloudflare.com/workflows/get-started/guide/);
Vercel [Workflow DevKit](https://vercel.com/changelog/open-source-workflow-dev-kit-is-now-in-public-beta);
LangGraph [checkpointers](https://docs.langchain.com/oss/python/langgraph/checkpointers); AWS
Step Functions [callback design](https://aws.amazon.com/blogs/compute/how-to-choose-a-callback-design-for-long-running-aws-step-functions-workflows/);
Pi Durable [announcement](https://earendil.com/posts/pi-durable/) and
[README](https://raw.githubusercontent.com/earendil-works/pi/main/packages/durable/README.md).

## Update (2026-12-19)

P1 items 7.1 and 7.2 landed: `task.wait` events (the waited task, `timeout_s`, `waited_ms`,
the returned state, and the exit code when done), sub-agent `session.started`
`parent`/`parent_call_id` facts, and `limes journal <id> --summary`, a deterministic read
model over the same facts. Writing the summary exposed a pre-existing pairing bug —
`task.finished` carries a task id but no call id — so the briefing and the summary now both
resolve started-without-finished operations by call id and, for tasks, by task id. No
executor was added: the briefing and the summary still only state facts.

P2 item 7.3 also landed: a checkpoint carries the recovery-start facts as of the turn that
wrote it — `resumeCount`, `pendingCalls` (kind, call id, task id, label capped at 200 chars)
and `waitingTasks` (sorted ids a `task.wait` observed running with no terminal fact). The
briefing and the summary state those counts when present; old checkpoints render unchanged.
The journal stays the source of truth; the checkpoint is a snapshot, not a plan. Separately,
the console test harness now normalises the launcher's per-launch `LIMES_MCP_SESSION_TOKEN`
to `<TOKEN>` so a recorded argv stays reproducible. The OpenSandbox client's narrow
cancel-before-init window is recorded in `docs/limitations.md`.

P2 human-channel idempotency landed in two layers. **Delivery:** a fresh trace showed
`inboxOffset` was written into the checkpoint but never restored, so `--resume` re-delivered
every consumed human message; the host now journals each delivery as a `human.message` fact
(offset, bytes, sha256, preview) and restores the offset only from a verified checkpoint
(ADR 0021 update), leaving delivery at-least-once. **Intake:** `limes say --request-id` and
`POST /api/sessions/{id}/messages` `request_id` dedupe sequential retries through
`requests.jsonl` beside the inbox; hand-written inbox lines carry no key and are not
deduplicated.
