# ADR 0022 — MoonBit first: the language policy, and the tool plane's language

Status: accepted
Date: 2026-12-18

## Context

Three facts frame this decision, and none is about taste.

**1. The tree has a language history but no rule for new components.** The gateway was
rewritten in MoonBit because "a single language for brain and edge is worth more than 0.7 MB"
([ADR 0003](0003-isolation-gateway.md)), and the console followed for the same reason
([ADR 0010](0010-moonbit-console.md)). Both were rewrites of existing pieces, and ADR 0010
recorded the partition rather than a default: *"The host, the session reader and the CLI stay
Rust; the console is the one piece that can move without changing the runtime boundary."*
Nothing said what a **new** process should be written in. The result is visible: ADR 0017–0019
added three Rust crates (`tool-contract`, `toolhost`, `forge`) in one pass with no recorded
language decision, and `crates/` is now seven members.

**2. The Rust side pays for its own feedback loop and its own disk.** Measured on 2026-12-18 on
the development machine (Linux AMD64, warm dependency cache, one root `target/`):

| measurement | Rust | MoonBit |
|---|---|---|
| build tree | `target/` **11 GB** — debug 8.4 GB, release 1.3 GB, musl 877 MB | `_build/` **816 MB** |
| third-party packages | **240** in `Cargo.lock` | resolved per module into `.mooncakes/` |
| one-file incremental rebuild | a `crates/host/src` change → `cargo build --release -p limes`: **5m12s** (LTO over wasmtime) | `console/src` change → native console binary: **2m41s**; `kernel/agent` change → seven components: **1m42s** |
| source | 7 crates, 24,776 lines | 5 modules, 54,371 lines |
| a shipped artifact | `limes` 13.2 MB | console 3.4 MB, gateway 2.6 MB, one component 201 KB |

The host's relink is the common edit path, not an edge case: `just check` needs
`target/release/limes` before any suite runs, so a host change costs five minutes before the
loop can start. The disk cost grows with every dependency of every crate that lives beside it.

**3. Only one of the seven crates is structurally forced.** `host` embeds wasmtime, which has a
Rust and a C API and no MoonBit binding, and it owns the OS facts a component cannot have
(process groups, signals, `flock`, subreaper, user+PID namespace, atomic rename). `audit` is a
deliberate second implementation of what the MoonBit gateway writes. `session` is the reader
ADR 0010 keeps on the Rust side for `limes watch`/`say`/`show`. `mcp` is a small static CLI in
the agent image. The three tool-plane crates are **not** forced: two of them shell out to
`moonrun` / `moon build`, all three parse JSON — and MoonBit native already spawns and
supervises processes (`console/launcher/process.mbt` uses
`@process.run`/`@process.spawn`/`@process.hard_cancel`), serves HTTP (the gateway, the
console), and parses a registry (`console/core/mcp.mbt`).

## Decision

### 1. MoonBit is the default for new work

Every new process, library, adapter, verifier or component is MoonBit. Rust is allowed only
when the component needs one of four named things, and the commit or ADR that adds it says
which one:

| # | exception | why Rust is the right answer |
|---|---|---|
| a | the agent host (`crates/host`) | wasmtime embedding has no MoonBit binding, and the OS layer is exactly what the guest cannot have |
| b | a deliberately independent second implementation | `limes-audit` verifies what the MoonBit gateway writes; one language would let one bug pass both sides |
| c | a sandbox CLI that already exists and changes no boundary | `limes-mcp` is a 748 KB static binary inside the agent image; a rewrite buys churn, not safety |
| d | the digest-verifying runner of the tool plane | `limes-toolhost` is the counterpart of the MoonBit control plane's artifact metadata — the same independence argument as (b) |

"It is next to the host" and "the author was already in that crate" are not exceptions.

### 2. Existing Rust is not rewritten for its language

There is no big-bang port and no "Rust debt" list. A crate moves when it is being reworked for
another reason, or when its build cost is the thing in the way. The host never moves: it is the
capability provider ADR 0002 rests on, and moving it would move the boundary.

### 3. The tool plane applies the rule now

ADR 0017–0019 defined the artifact, the builder and the runner without choosing a language.
This ADR chooses:

- **`schemas/tool-manifest.v1.json` is the only cross-language truth.** Each language keeps a
  small validator; no language owns the manifest. The Rust `tool-contract` is today's
  implementation, not the definition.
- **`limes-forge` moves to MoonBit.** It is 197 lines, it already invokes the MoonBit toolchain,
  and it is not in the runtime image (`deploy/container/Containerfile` copies only `limes`, the
  gateway, the components, `limes-mcp` and `limes-audit`), so the move has no boundary effect.
  It is the first migration and the test case for this policy. **The port itself is not part of
  this ADR's change**: it is the next commit, and `just tool-test` is its gate.
- **`limes-toolhost` stays Rust under exception (d)** while it is the digest verifier. Revisit
  triggers: the console needs to execute or verify artifacts itself; `moonrun` grows a policy
  interface that leaves the Rust layer a pure passthrough; or a second artifact runtime appears.
- **The console's artifact metadata (ADR 0017 §4), when it is implemented, is MoonBit** against
  the same schema. Today the console owns the MCP registry and the session allowlist
  (`console/core/mcp.mbt`, `LIMES_TOOL_GRANTS` through the launcher); it does not parse tool
  manifests, and that is a gap to close in MoonBit, not a reason for a fourth Rust crate.

### 4. Entry points are `just` recipes, never `sh path/to/script.sh`

A person or an agent runs `just <recipe>`. `scripts/*.sh` and `tests/*.sh` are what a recipe
*calls*, not what a README tells you to call. `just` is one binary per platform and a recipe
owns its shell, its PATH and its quoting; `sh path/to/x.sh` inherits all three from the caller
— which is the failure mode that has nothing to do with the check being run and that a Windows
(or Git-Bash-on-Windows) caller hits first.

- `just --list` is the entry surface. A new script is not a documented entry point until it has
  a recipe, and a new check adds its recipe and its line in `check` together.
- The justfile is the only place that names `sh` (and it must: `set shell := ["sh", "-c"]`).
  The remaining cross-platform requirement is that `sh` exists while `just` runs a recipe; that
  is a documented toolchain requirement ([development](../development.md)), not something each
  caller re-encodes in a command line.
- Two places legitimately invoke a script without `just`, and say so where they appear: a gate
  that runs *inside* the runtime image (the image has no `just`) and a container entrypoint
  (`deploy/container/run.sh`).

## Non-goals

- A language by decree. Exceptions (a)–(d) exist, and (b)/(d) would be *worse* in MoonBit.
- Porting `host`, `session`, `mcp` or `audit`.
- A sixth WIT import, a plugin API for the loop, or moving the loop out of the component.
- A tool registry, marketplace or OCI distribution path ([ADR 0019](0019-oci-artifact-distribution.md)).
- Renaming or moving existing directories to make the tree look consistent.
- Making the recipes shell-free. The justfile's recipes are POSIX `sh` today and a Windows
  caller uses Git Bash; rewriting them into a shell-free form is a separate change with its own
  ADR and its own cost.

## Consequences

- A new component's cost is predictable: a MoonBit module's ~2 minute rebuild and ~0.8 GB tree,
  instead of the host's 5m12s relink and an 11 GB `target/`.
- `crates/` is now an exception list rather than the default home. A new Rust crate requires
  extending the table above, deliberately.
- A documented command is a recipe or it does not exist: `just --list` is the complete entry
  surface, and `scripts/` and `tests/` are implementation. Three recipes were added with this
  ADR — `just deploy-test`, `just workspace-scan <dir>`, `just opensandbox-poc` — because those
  scripts were documented as things to run by hand.
- The three tool-plane crates stop being an accident: two have a stated reason, one has a
  migration.
- [AGENTS.md](../../AGENTS.md) and [development](../development.md) point here, so an agent
  adding a component reads the policy before choosing a language.
- The Rust tree stays large. This lowers the rate at which it grows; it does not shrink the
  host, and `just host` remains the slow first step of a checkout.

## Alternatives rejected

- **"Rust for anything the host touches."** That is how the tool plane arrived, and it makes
  the compile and disk cost grow with every feature instead of with the one crate that needs
  Rust.
- **"Rewrite the whole tool plane in MoonBit now."** `toolhost` is the digest verifier;
  rewriting it in the console's language erases the independence that exception (d) buys, and
  the runner is not in the runtime image, so there is no boundary to gain either.
- **"Rewrite the host in MoonBit."** No wasmtime binding, and the OS facts are the point.
- **"Keep the implicit default."** The status quo already produced seven crates with no
  recorded decision; an unwritten default is what this ADR exists to replace.

## Update (2026-12-18): the forge port landed

`limes-forge` is now the MoonBit module `forge/` (`preferred_target = native`): `just forge`
builds `build/forge/limes-forge`, `crates/forge` is deleted and `crates/` is six crates.
§3's first migration needed no WIT or host change: `just tool-test` still drives builder →
manifest → digest → toolhost → MCP, and the "a failed build must not leave a publishable
artifact" case still passes with the builder removing `dist/` before compiling.

The verifier side stayed Rust under exception (d) — `crates/toolhost` plus
`crates/tool-contract` — so the builder and the digest checker remain separate languages.
`schemas/tool-manifest.v1.json` is unchanged; the MoonBit builder writes it, the Rust
verifier re-reads it.

## Update (2026-12-19): the builder executes the schema it writes

§3 said `schemas/tool-manifest.v1.json` is the cross-language truth and each language keeps
a small validator. The MoonBit builder now applies the schema itself instead of re-encoding
its rules by hand: `forge/src/schema_generated.mbt` (written by `just schemas`, checked by
`just schemas-check` in `just check`) embeds the schema, and `limes-forge` validates every
manifest against it before publishing — a build whose output the format refuses writes
nothing. The Rust verifier keeps its own parser on purpose (exception d) and was aligned to
the same rules; both sides are now pinned to one verdict table,
`tests/fixtures/schemas/tool-manifest/`, which the MoonBit tests execute against the
checked-in schema and the Rust tests run through `crates/tool-contract`.

This is the ecosystem survey's first applied finding (`docs/moonbit-ecosystem.md`): a
community JSON Schema engine (`moonbitstack/moonschema`) replaces our handwritten copy of the
rules rather than adding a fourth one. It stays a **format check on data**, not a policy
mechanism: a valid manifest grants no tool, session or capability; the operator's registry
and the session allowlist still decide that, and the digest check still hashes the Wasm. The
corpus is the same shape as the two-reader session corpus ([ADR 0023](0023-two-readers-one-contract.md)):
one table, both implementations, drift fails `just check`.
