# ADR 0020 — A host-owned journal, not a host planner

Status: accepted
Date: 2026-12-20

## Context

Container runtimes can keep a process alive and restart it, but they cannot say what the
agent had already done. A crashed tool call, a killed command and a restart in the middle
of a turn differ: some may have had external effects, some definitely finished, and some
definitely did not. The transcript is the model's memory and may be rewritten; it is not
the host's evidence.

Long-running work therefore needs a durable *fact* layer. Freehand forbids turning that
layer into a planner, compactor or approval gate.

## Decision

Each session gets an append-only, hash-chained `<session>/journal.jsonl`, written by the
host and not by the model:

- `session.started` / `session.resumed`
- `llm.started` / `llm.finished` (digests and a bounded preview, not the whole transcript)
- `command.started` / `command.finished`
- later: tool and sub-agent lifecycle records with stable call ids

A started record without a matching finished record is **unknown**, not failed. The host
does not retry it.

`limes run --session <id> --resume` reads the journal, marks unknown operations, builds a
factual recovery briefing and passes it to the model. The model decides whether to inspect,
retry, ask a human, or stop. Host and container runtime do not execute a recovered action
on the model's behalf.

The transcript remains `memory/transcript.json` and is still model-owned. The journal is
host-owned and may be read by the model; it is not a second memory store and is not
compacted into the prompt automatically.

## Non-goals

- Automatic continuation, retry, replanning or tool chaining.
- Transcript compaction or summarisation.
- Exactly-once semantics for arbitrary external APIs.
- A built-in scheduler or process supervisor.
- Replacing container liveness/restart policy.

## Consequences

- A restart becomes a factual recovery point rather than a fresh run.
- A command/tool with an unknown outcome stays visible instead of disappearing.
- Tool idempotency keys and external side-effect records are a separate follow-up.
- Container deployment still owns restartPolicy, PVCs, liveness and lease/reaper policy.
