# Cross-language schemas

Two JSON Schemas define the wire shapes the Rust and MoonBit sides exchange. The
schema file — not either language's parser — is the contract (ADR 0022 §3).

| schema | what it describes | who enforces it |
|---|---|---|
| `tool-manifest.v1.json` | the manifest `limes-forge` writes and `limes-toolhost` verifies (`dist/tool.manifest.json`) | the builder executes it (embedded constant, `just schemas`) **and** the Rust verifier reimplements it (`crates/tool-contract`), both against the same corpus |
| `session-capabilities.v1.json` | the operator-granted capabilities for one task boundary | documented shape; the host enforces the grants it receives (`docs/architecture.md`), not this schema at run time |

## The tool manifest, executed on both sides

`forge/` compiles `tool-manifest.v1.json` into the builder as a string constant
(`forge/src/schema_generated.mbt`, written by `just schemas`) and applies it to the
manifest it is about to publish: a manifest the builder cannot justify against the
format is never written. `crates/tool-contract` keeps its **own** parser on purpose
(ADR 0022 exception d — the verifier must not share a bug with the producer), and
`limes-toolhost` applies it before running a Wasm.

The two implementations are pinned to one verdict table:
`tests/fixtures/schemas/tool-manifest/` holds the documents (`index.json` lists
which are valid), the MoonBit side executes the checked-in schema against it
(`forge/src/schema_wbtest.mbt`, `moonbitstack/moonschema`), and the Rust side runs
its parser over the same files (`crates/tool-contract/tests/schema_corpus.rs`).
Adding a rule means: edit the schema, add or change a fixture, update both
validators, run `just schemas` (the gate `just schemas-check` fails when the
embedded constant is stale), and `just check`.

## What validation is, and is not

- It is a **format check on data**: the manifest is well-formed for the ABI it
  names, and the tool may be executed at all.
- It is **not a policy decision**. A valid manifest grants nothing: the operator's
  registry entry decides which server and artifacts exist, the session allowlist
  decides which sessions may call them, and `visibility` decides whether an
  artifact is shared or session-only ([ADR 0017 §4](../docs/adr/0017-tool-artifacts-and-toolhost.md)).
  There is no approval step, no planner and no model-chosen widening in this path.
- It **does not replace the digest check**: `limes-toolhost` hashes the Wasm and
  refuses a mismatch; the manifest's digest fields are claims the runner verifies,
  not evidence it trusts.
- Adding a permission domain (for example a future `clock`) is a format change:
  schema, both validators and the corpus move together, and it is visible in the
  diff — not a switch an operator flips at run time.
