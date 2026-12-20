# ADR 0014 — A typed tool capability, after the MCP proxy is real

Status: rejected (2026-12-20) — option B, a typed `tools` sixth import, is not planned; see
[ADR 0029](0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)
Date: 2026-12-18

## Context

ADR 0013 gives the model MCP tools through `limes-mcp list|describe|call` in the shell. That
is enough to use the MCP gateway without changing the WIT contract, but it has two limits:

- the shell CLI is not available when a provider sandbox is separated from the host network;
- the model pays an extra process and shell round trip for every tool call.

The obvious alternative is to add a typed `tools` import. That would be a sixth import and a
new authority, so it must be judged against the Freehand invariants rather than added for
convenience.

## Options

### A. Keep CLI-only MCP

- no WIT change;
- no host protocol implementation;
- works only where the sandbox can reach the gateway.

This is the v1 shipped path. It is honest but not the final interface for separated sandboxes.

### B. Add a typed `tools` import

```wit
interface tools {
  list: func() -> list<tool>
  describe: func(server: string, tool: string) -> tool-schema
  call: func(server: string, tool: string, args: string) -> tool-result
}
```

The guest receives a capability, not a policy. The host implements the same MCP client used by
`limes-mcp`, but through the gateway credential proxy. The model chooses the tool; the host
lists, describes and executes only tools allowed by the session policy.

Costs: the five-import invariant changes, every harness is rebuilt, the import audit is updated,
and the host gains a protocol implementation. It is a real capability, so it needs its own ADR
and tests.

### C. Extend the JSON action protocol

A new `{"action":"tool",...}` reply could be compiled by the guest into calls through the
existing imports, or the host could interpret it. The first form still needs a host import to
execute the call; the second makes the host parse model text, which violates the current rule
that the guest compiles the action enum. This is not a real saving.

## Decision

Recommend option B only after:

1. the MCP proxy has a stable policy/lease API;
2. `crates/mcp` is a reusable client library;
3. a separated-sandbox test proves the CLI path cannot reach the gateway;
4. the five-import contract is re-reviewed with an explicit import audit update.

Until then, keep the CLI path and do not add a tool capability by accident.

## Freehand rules for the future capability

- `tools.list` and `tools.describe` are discovery; they never choose a tool.
- `tools.call` executes the tool the model named. The host does not auto-select, auto-chain,
  retry a different tool, or inject a plan.
- Policy is an environment allowlist: unavailable tools fail with an explicit reason. The
  prompt must not contain approval rules or a hidden policy.
- Tool results are untrusted content returned to the model's transcript. The model decides what
  to do next.
- Result size is a resource bound, not a reason to silently summarize or replace the result.
- The host must not add a planner, compactor, scheduler or approval loop.

## Open questions

- Does `args: string` (JSON from the model) or a typed per-tool schema fit the WIT contract?
- Should `tools.list` return descriptions and schemas to the guest, or should the host inject a
  compact catalog into the prompt and expose only `call`?
- How does a separated sandbox authenticate to the host tool bridge without receiving a
  credential? (The answer must not be an MCP key in the sandbox.)
- What is the component digest and import-audit update for all six harnesses?

## Consequences

The MCP proxy and CLI path can ship now. A typed tool import remains a deliberate, measured
next step, not a side effect of adding MCP.

## Update (2026-12-20): rejected — no typed `tools` import

**Option B is rejected, not deferred.** When the Wasm tools closed loop was completed
([ADR 0029](0029-wasm-tools-closed-loop-and-no-typed-tools-import.md)), the project decided
that a sixth `tools` import is not a clean design: the constrained `limes-mcp` bridge already
carries the MCP protocol over a capability the model has, while a typed import would duplicate
the registry, schema and allowlist policy in the host and guest and tie every harness rebuild
to MCP protocol evolution. The five-import contract (`work`, `control`, `memory`, `llm`,
`state`; zero WASI) stays final; the bridge's one-shell-round-trip and gateway-reachability
limits are accepted and recorded in [limitations](../limitations.md).

The preconditions in the Decision above are therefore moot as a gate for a sixth import. This
ADR is kept for the option analysis and the Freehand rules it recorded; those rules still apply
to any future capability proposal, and a typed tool capability would need a new ADR that
reopens this decision explicitly.
