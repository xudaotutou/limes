# ADR 0021 — Lease/reaper contract lives outside the loop

Status: accepted
Date: 2026-12-20

## Context

A journal makes a crashed session recoverable, but two workers resuming the same session at
once would race the transcript, workspace and external side effects. Long-running
deployments need a single-owner lease and a reaper for expired leases. That is
infrastructure, not an agent decision.

## Decision

The lease/reaper contract is external to the Freehand loop:

```text
supervisor
  → claim (session_id, lease_id, expires_at)
  → heartbeat while the process is alive
  → on exit/crash, lease expires
  → reaper makes the session eligible for one new worker
  → worker verifies checkpoint + journal
  → worker invokes limes run --session <id> --resume
```

Rules:

- at most one live owner per session id;
- a lease is a liveness/ownership fact, not permission to retry an action;
- an expired lease does **not** mean the prior action failed; its journal record is
  `unknown` until the model or a person inspects it;
- resume is explicit and operator-triggered; the supervisor does not plan, choose tools or
  approve side effects;
- the console remains the control plane, not the process supervisor (ADR 0018);
- K8s `Lease`/StatefulSet/Job, systemd, or a deployment-specific queue may implement the
  lease. Limes only specifies the contract and the resume command.

A checkpoint is verified before replay: transcript digest must match and its `journalSeq`
must not be ahead of the journal. A stale checkpoint is refused rather than silently
trusted. A torn journal tail is ignored for reads; the chain verifier reports it.

## Non-goals

- Exactly-once external side effects.
- Automatic retry or continuation after a crash.
- In-loop approval.
- A scheduler inside the kernel.

## Consequences

- Deployment operators choose the lease backend.

## Update (2026-12-19)

The checkpoint verification sentence above is now wired at runtime, not only unit tested.
`journal::recovery_briefing` calls `verify_checkpoint` and states the result on the
`Latest checkpoint:` line (`; verified against the transcript and journal` or `; stale
(<reason>)`), and a resume restores the checkpoint's `inboxOffset` only when it verifies: a
stale or absent checkpoint falls back to byte 0 and re-reads the human inbox (at-least-once,
never a lost message). Delivery is journaled as `human.message` facts (ADR 0025 update). The
verification is still read-only: a stale checkpoint is reported, never repaired.
- Limes can grow durable execution without growing a planner.
- Tool idempotency keys remain necessary for side effects that may have started before a
  crash.
