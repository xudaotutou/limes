# ADR 0024 — Candidate-recorded goldens for the console contract

Status: accepted
Date: 2026-12-18

## Context

The console's black-box contract harness (`console/tests/`) compares the MoonBit console's
observable behaviour — status codes, headers, bodies, files on disk, runtime invocations —
against a checked-in golden store of normalised transcripts. [ADR 0010](0010-moonbit-console.md)
moved the console to MoonBit and kept the Rust console as the behaviour oracle during the port;
that oracle was then removed from the tree. The store was captured while it existed: 35 of the
39 cases from the Rust oracle, four (`startup/startup_fail_closed`, `launcher/local_create`,
`launcher/local_create_docker`, `launcher/local_create_generated_id`) regenerated from the
MoonBit candidate when their behaviour intentionally changed.

The harness has one way to write a golden: `--write-golden`, and it requires a supplied Rust
`--oracle-bin`. Since the cutover that binary no longer exists in the tree, so in practice the
store has been **read-only**: a new endpoint cannot enter the suite and an intentional change
to an existing response cannot be recorded without rebuilding the deleted console. The gap is
concrete: `GET /api/tools` (a29d5f0) has console unit tests, a shell integration test and a
browser wire test, but no golden case, because it cannot be recorded. The same is true of every
future endpoint.

Options:

| option | what it buys | why not / why chosen |
|---|---|---|
| **A. Freeze the store** (oracle-only updates) | nothing can silently ratify a regression | the contract suite's coverage stops at the cutover's endpoint set; every new endpoint is tested only at the unit/integration level from then on |
| **B. Candidate recording, explicit and provenance-tracked** (chosen) | new scenarios and intentional changes can enter the suite | adds a second recording path and a review obligation; see below |
| **C. Drop the golden suite** in favour of unit/integration/wire tests | one less mechanism | the golden suite is the only end-to-end check over a real loopback of status/headers/bodies/files/runtime protocol, and the 35 oracle-captured transcripts are the strongest evidence that the port preserved the control plane's behaviour |
| **D. Keep an oracle binary in-tree** | oracle-recorded updates | ADR 0010 deleted it deliberately; reviving a second console implementation to write JSON files is the cost the port removed |

## Decision

1. **Candidate recording is an explicit mode.** `console/tests/run.sh --record-golden` runs the
   selected scenarios against the MoonBit candidate and writes their normalised transcripts into
   the golden store and the manifest. `--write-golden --oracle-bin` remains the oracle-recording
   path when an oracle binary is supplied; the two modes are mutually exclusive, and
   `--record-golden` cannot be combined with `--oracle-bin`.
2. **Selection is explicit.** A recording run requires `--case` or `--group`; there is no
   "record everything" shortcut (`--filter` alone is not enough). Recording never diffs and
   never marks a case passed; a scenario that fails its own sanity checks or crashes is an
   error (exit 2) and writes nothing for that case.
3. **Provenance is part of the store.** Each manifest entry may carry
   `recordedFrom: "oracle" | "candidate"`. The 39 pre-existing entries are annotated once from
   what the docs recorded: 35 `oracle`, four `candidate`. Recording preserves the provenance of
   every untouched case and stamps the ones it writes; the manifest is the source, the golden
   transcript files stay unchanged. The manifest schema is not bumped: the field is optional and
   additive (an old reader ignores it; a missing field on an old entry means the docs' history,
   not a default we invent).
4. **A candidate-recorded golden is a contract snapshot, not parity evidence.** It ratifies
   what the MoonBit console does now. That is acceptable only because:
   - recording is explicit, and the JSON diff is reviewed in the commit that adds or changes
     the golden; the commit says whether the case is new or the change intentional;
   - the same behaviour has independent tests (console unit/whitebox tests, the shell
     integration suite, the browser wire test) that do not depend on the golden;
   - provenance is visible in the manifest, so a reader can tell oracle lineage from a
     candidate snapshot;
   - **a red `--golden` run is never resolved by recording.** The diff is read first; recording
     is for a new scenario or a decided change to the contract.
5. **Oracle parity remains available** to anyone who supplies a Rust console binary
   (`--oracle-bin` / `LIMES_CONTRACT_ORACLE_BIN`). When an oracle binary is available again,
   new or changed goldens should be recorded from it; the manifest then shows which ones were
   recorded from the candidate instead.
6. **What golden mode still means.** `--golden` (the default) runs the candidate against the
   committed transcripts and diffs everything a caller can observe; launcher runtime-protocol
   differences stay advisory unless `--strict-runtime-protocol`. Recording changes the
   reference, never the comparison: the scenarios' own checks still run and still fail a case
   on their own.

## Non-goals

- Putting the golden suite inside `just check` (it needs python3, a loopback port and the built
  console binary; CI and release run it as separate gates, unchanged).
- Auto-recording in CI, or recording without an explicit `--case` / `--group`.
- Rebuilding or preserving the Rust console as an in-tree oracle (ADR 0010 stands).
- Turning the golden store into a complete API specification, or replacing handler, shell or
  wire tests.
- A candidate-recorded golden standing in for an oracle transcript where one exists.

## Consequences

- New scenarios and intentional contract changes can enter the suite; the first application is
  `GET /api/tools` (two new cases: populated artifacts and the empty/disabled registry),
  recorded from the candidate and marked `recordedFrom: "candidate"`. The store grows from 39 to
  41 cases; the published counts and the coverage list change with it.
- The manifest becomes self-describing: which cases have oracle lineage and which are candidate
  snapshots.
- A candidate-recorded golden can encode a candidate bug as "expected" if the diff is not
  reviewed. The only guard is the review rule in decision 4 — stated here, not implied as
  automatic.
- The harness gains one mode, one manifest field and one validation: an entry naming a
  `recordedFrom` other than `oracle`/`candidate` is a malformed store.

## Update (2026-12-19): scope — a drift detector, not a specification

The oracle this store was captured from was the Rust console in its prototype form, not a
specified contract; the MoonBit port matched it case by case. The store therefore pins what
that prototype did, and its purpose is to catch accidental drift in behaviour that already
existed — not to serve as a specification or a coverage target. New behaviour is tested where
its intent can be expressed (package tests, the shell integration suites, the UI wire test,
the session-reader corpus); a missing golden case for an endpoint is not a hole to fill, and
compatibility with the deleted Rust console is not a goal in itself. The recording rules
above are unchanged: a changed behaviour is re-recorded (or a new case added) explicitly,
with its provenance stamped and its diff reviewed.
