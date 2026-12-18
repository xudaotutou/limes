# Tool-manifest validity corpus

`index.json` lists the documents both sides of the tool plane must agree on. Each
`valid/*.json` is a manifest that `schemas/tool-manifest.v1.json` accepts and that
`limes-toolhost` must run; each `invalid/*.json` is a document the schema refuses
and the verifier must refuse. The directory names are the expectation.

Why both hands touch the same files (ADR 0022 §3): the schema is the cross-language
truth, the builder (`forge/`, MoonBit + the schema engine) and the verifier
(`crates/tool-contract`, Rust, kept separate on purpose) each implement it, and a
drift in either direction has to fail the suite. The MoonBit side executes the
schema itself (`forge/src/schema_wbtest.mbt` loads the checked-in schema with
`moonbitstack/moonschema`); the Rust side exercises its own parser
(`crates/tool-contract/tests/schema_corpus.rs`). Both read `index.json`, so adding a
fixture is one file plus one line.

These are fixtures, not policy. A valid manifest does not grant a tool to anyone:
the operator's registry entry and the session allowlist still decide what a session
may call (ADR 0017 §4).
