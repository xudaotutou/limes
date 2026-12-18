# Session reader parity corpus

Every directory here except `expected/` is one **session record**: the files a host writes
under `$LIMES_HOME/sessions/<id>/`, and `expected/<case>.json` is the record that must be
derived from it.

Two implementations read a session:

| reader | who uses it | source |
|---|---|---|
| `crates/session` (Rust) | `limes sessions` / `show` / `watch` / `say` | `crates/session/src/` |
| `console/session` (MoonBit) | the console API and the browser timeline | `console/session/` |

Both assert that they reproduce every golden file — `crates/session/tests/parity.rs` and
`console/session/parity_test.mbt` — so when both match, they match each other, without either
implementation calling the other. That is the contract [ADR 0023](../../../docs/adr/0023-two-readers-one-contract.md)
decided, and both tests run in `just check` (`just session-test`, `just moon-test`).

## Cases

| case | what it pins |
|---|---|
| `basic` | the whole record: canonical `memory/transcript.json`, the role mapping (system/model/tool/human/status/unknown), the exec phrasing, the task ledger phrasing, meta counters, and the combined ordering |
| `legacy` | a session written before the transcript moved into `memory/`: the old `transcript.json` is still read |
| `malformed` | tolerance: `meta.json` with wrong types, a transcript that is not JSON, an unparseable exec line, a torn last ledger line — all defaulted or skipped, never an error |
| `subagents` | `agents/<name>/exec.jsonl` interleaved by the timestamp each line records, with a tie broken by directory order, plus agent tasks with their `harness` |
| `empty` | a directory with no files at all: defaults everywhere, the id falls back to the directory name |

The golden shape is test-only ([`parity.rs`](../../../crates/session/tests/parity.rs) documents
it): the public API's fields, named exactly as the struct fields, so a diff points at the field
that drifted.

## Regenerating the goldens

```sh
UPDATE_GOLDEN=1 cargo test -p limes-session --test parity   # writes expected/*.json
just session-test && just moon-test                         # both readers must agree
```

Do this only after deciding **which reader is right**. Regenerating to make a red test green
throws away the contract; the red test is the point.

## What a case may not rely on

- **Liveness.** `running` comes from `flock` on `.lock`, which needs a held descriptor, so every
  corpus case is unlocked and asserts `"running": false`. The live-lock cases stay in each
  reader's own unit tests (`crates/session/tests/session.rs`,
  `console/session/session_wbtest.mbt`), not in the shared corpus.
- **Absolute paths or the machine's environment.** A case is read through its directory; no
  case sets `LIMES_HUMAN_DIR` (that resolution is exercised by each side's own tests).
