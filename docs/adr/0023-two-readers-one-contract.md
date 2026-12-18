# ADR 0023 — Two readers, one contract: the session record

Status: accepted
Date: 2026-12-18

## Context

A session is a directory, and **two implementations read it**:

| reader | who uses it | implementation |
|---|---|---|
| `crates/session` | the terminal door: `limes sessions` / `show` / `watch` / `say` | Rust, ~1,080 lines (+ ~830 test lines) |
| `console/session` | the console API and the browser timeline | MoonBit, ~3,400 lines including its tests |

Both parse the same files and derive the same record: `meta.json`, `memory/transcript.json`
(with the pre-M2 `transcript.json` fallback), `exec.jsonl`, `log/tasks/index.jsonl`,
`agents/<name>/exec.jsonl`, `human/inbox.jsonl`, and liveness through `flock` on `.lock`.
Both merge transcript → exec → task ledger into one timeline with the same role mapping and
the same phrasing, and their test suites mirror each other case for case.

[ADR 0010](0010-moonbit-console.md) created this split when the console was ported, and
[architecture](../architecture.md) recorded the cost in one sentence: *"They must be kept in
step — a known cost of the split … unifying the readers is future work."* This ADR closes that
intention with a decision.

Why two implementations exist at all: the console cannot link Rust (it is a MoonBit native
binary), and the terminal must work with no service running (so it cannot call the console).
Neither can absorb the other without deleting a door.

What the duplication costs: two parsers of one format, kept in step by hand. What it cannot
cost: the record is **display-only**. The evidence is the gateway's hash-chained `usage.jsonl`
and the host's chained `exec.jsonl`; a reader that disagrees renders a different view, it does
not change what happened. That asymmetry is why a bridge was not worth its price.

## Options considered

| option | what it buys | why it is not the decision |
|---|---|---|
| **A. FFI bridge** — MoonBit static library into the Rust CLI, or a Rust `staticlib` into the console | one implementation | two language runtimes in one static binary (Rust musl + MoonBit native, each with its own allocator/runtime), link-time coupling of two independent build systems, and a JSON marshal per call — for a display-only reader |
| **B. Process hop** — the console shells out to `limes show --json` | one parser | violates the console's no-spawn rule (`scripts/check-console-security.sh`) and adds a process to every timeline poll |
| **C. Writer-owned snapshot** — the host writes a canonical `timeline.json` and both readers only parse it | one logic | write amplification per event, and a snapshot that is stale by construction while the host is still writing — exactly the case `watch` and the browser exist for |
| **D. Shared WebAssembly component** | one logic | the MoonBit native console cannot host a component; adding a component host to it for a reader is a larger surface than the reader |
| **E. Delete one reader** | one logic | deletes a door: the terminal needs no service, the console *is* the service |
| **F. Two implementations, one shared corpus and a golden parity gate** (chosen) | drift becomes a test failure | the duplication stays, but its cost is bounded and visible |

## Decision

1. **Both implementations stay.** They are display-only; no security decision rides on the
   reader, and the two doors are architecture, not accident.
2. **The corpus is the contract.** `tests/fixtures/sessions/` holds one directory per semantic
   case and one golden JSON per case; `crates/session/tests/parity.rs` and
   `console/session/parity_test.mbt` both assert they reproduce every golden. When both match
   one golden they match each other, without either side calling the other. Both run in
   `just check` (`just session-test`, `just moon-test`).
3. **The dump shape is test-only**, named after the public API's fields so a diff names the
   field that drifted. It is not a public API and is not versioned.
4. **The Rust reader is the reference document, not the only implementation.** The goldens are
   generated from it, but a red MoonBit test is not a licence to regenerate: the disagreement
   decides which side is wrong first.
5. **Reopen triggers** — any one of these reopens the question, with the option that fits it:
   - a divergence a golden cannot express (liveness, environment, ordering under concurrent
     writes) that reaches a person;
   - a third reader;
   - the console moving off native (then a shared wasm component becomes possible, option D);
   - `limes show --json` becoming a supported API for external consumers (then the dump shape
     becomes a public, versioned contract — see `schemas/` for the pattern the tool plane uses).

## Non-goals

- Merging the two implementations, or building the FFI/process/snapshot bridges above.
- Making the parity dump a public API.
- Re-deriving the writer's formats here: the host owns writing; the corpus is input.

## Consequences

- A change to a displayed field is one commit that touches the writer, both readers and the
  goldens; otherwise `just check` fails in two suites. That is the point.
- The corpus is deliberately small (five cases: `basic`, `legacy`, `malformed`, `subagents`,
  `empty`). It pins semantics — the role mapping, the merge order, tolerance, the legacy
  transcript, sub-agent interleaving — not every message shape; the per-reader unit tests keep
  the details.
- Liveness and environment resolution stay out of the corpus by construction (a live lock needs
  a held descriptor; `LIMES_HUMAN_DIR` is process-global). Each side keeps its own tests for
  them, and the corpus README says why.
- The duplication cost remains, now stated and measured in one place instead of two prose
  paragraphs: two parsers, one corpus.
