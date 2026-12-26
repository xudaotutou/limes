# console/durable — durable read model and file-store home (ADR 0037)

Read-only durable facts for the console (Phase 2 of [ADR 0037](../../docs/adr/0037-durable-and-sqlite-layers.md)),
plus the target home for the console's durable file/blob store.

## Implemented: read-only facts model + `GET /api/sessions/{id}/journal`

`sha256.mbt` + `journal.mbt` (13 tests) read the host-owned files under
`<home>/sessions/<id>/`:

- `journal.jsonl` — append-only hash-chained events (`ts`, `seq`, `kind`, `data`, `prev`, `hash`, `v`);
- `checkpoints/latest.json` — `journalSeq`, `transcriptSha256`, and optionally `transcriptBytes`,
  `writtenAt`, `resumeCount`, `pendingCalls`, `waitingTasks`, `inboxOffset`;
- `memory/transcript.json` — the model-owned file the checkpoint digest covers.

`read_session_journal(home, id, max_events? = 200)` returns `SessionJournalFacts`:

- tolerant line parsing: malformed lines are warnings and earlier events stay readable;
- SHA-256 hash-chain verification (`verified`/`broken`/`absent`/`unreadable`, with the first
  failing line and valid-record count);
- summary over the **whole** journal: `event_count`, `returned_event_count`,
  `events_truncated`, `first_seq`/`last_seq`, `resume_count`, sorted `kinds`, `unknown` started
  operations (a `task.*` start is resolved by a matching `task.finished` task id), human
  message count, task counts, wait-state counts, waiting task ids;
- checkpoint state: `missing` / `invalid` / `stale` (transcript digest mismatch, or
  `journalSeq` ahead of the journal) / `verified` (digest matches and `journalSeq` is not past
  the journal). A **lagging** checkpoint whose digest matches stays `verified` with a non-zero
  `events_after_checkpoint`; the gap is reported, not hidden. No state is repaired or adopted;
- `events` returns the newest `max_events` valid events (default `MAX_RETURNED_EVENTS = 200`;
  `0` returns none), oldest first, with the host's raw JSON preserved; `summary` and
  `checkpoint` always cover the whole journal;
- `warnings` states factual anomalies (no journal/session dir, malformed line, unsupported
  schema version, broken chain, digest compared against an empty transcript).

`console/server/durable_facts.mbt` exposes it as **`GET /api/sessions/{id}/journal`**:
GET only (`405 Allow: GET` for other verbs incl. `HEAD`), auth `401` before `405`/`404`, a
malformed/traversal id `400` before any filesystem read, the same `404` as `/events` for an
unknown session, and `200 {session, available, events, summary, checkpoint, warnings}`. A
launch-only record with no local session directory reads as `available:false`; a known session
directory without `meta.json` is still readable. The route writes nothing, repairs nothing,
records **no audit row**, returns no token and has no model route or prompt. Raw event objects
are returned as read (`ts`/`seq`/`kind`/`data`/`prev`/`hash`/`v`, integer spelling preserved).

## Still pending (file-store home)

The durable file/blob store is **still in `console/launcher`** (`files.mbt`,
`human_files.mbt`, `artifact_manifest.mbt`, `git.mbt`, `tools.mbt`, `secrets.mbt`,
`skills.mbt`, `toolhost.mbt`) and migrating it here is the remaining Phase 2 work. The read
model projects journal/checkpoint/transcript only; it does not project the gateway usage
ledger or the toolhost idempotency state, and there is no browser journal UI yet (API only).

## Rules

- durable facts are facts: no retry, replay, auto-resume, auto-enable/disable/grant,
  auto-adopt, repair or policy/advice wording (ADR 0037 Freehand check); a stale checkpoint or
  an unknown start is displayed as a fact and never acted on;
- no `@db`/SQLite imports, no process spawn, no provider key/secret values;
- reads never mutate: every file is opened for reading only, nothing is created, renamed or
  rewritten;
- file-store writes will land only through explicit durable operations in the remaining Phase 2
  work.
