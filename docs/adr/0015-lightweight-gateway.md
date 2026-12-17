# ADR 0015 — the credential gateway stays a lightweight raw proxy

Status: accepted
Date: 2026-12-18

## Context

The MoonBit ecosystem now has capable MCP and LLM libraries (`moonbitstack/moonmcp`,
`moonbitstack/moonmuse`, and the lighter `marianoguerra/mcp` protocol family). It is tempting
to put one of them in `limes-llm-gateway` because that process already holds the provider and
MCP credentials.

The gateway is a trusted-computing-base component. It is the process outside the sandbox that
sees model request bodies and MCP traffic, and it is the only process that holds long-lived
credentials. Every package added there inherits that trust. A full MCP client/server stack or
an LLM provider framework also brings transports, TLS, schema, telemetry, OAuth and telemetry
dependencies that the proxy does not need for forwarding.

## Decision

The credential gateway remains a small, raw HTTP proxy with three jobs:

1. authenticate the caller where a capability token is configured;
2. choose the upstream and inject the leased credential;
3. append the usage/audit record and pass bytes through.

It deliberately does **not**:

- parse or validate MCP application messages beyond the small routing/auth/ledger facts it
  already records;
- keep an MCP session, negotiate protocol versions, or parse SSE;
- import a general-purpose MCP SDK, agent framework, or LLM provider framework;
- own the model catalog, tool selection, planning, memory, or approvals.

Protocol clients and application semantics live outside the gateway:

- the agent/sandbox uses the focused `limes-mcp` client (Rust, static, no credential);
- the console owns the MCP registry, policy, credential lease and catalog;
- an optional edge service may use MoonBit protocol packages such as `moonmuse`, `moonmcp`,
  `moonacp` and `moona2a`;
- the model loop and the tool/model policy remain in the limes kernel and its typed imports.

## Consequences

- `gateway/src/moon.pkg` stays limited to the MoonBit core runtime plus the redaction engine.
- A gateway change is reviewed as a credential-boundary change, not as an ecosystem feature.
- `moonmuse`/`moonmcp` dependencies are allowed in the optional edge, but not in the gateway or
  the kernel.
- The gateway can be replaced by another raw proxy without changing the MCP/LLM semantics owned
  by the rest of the system.

This is the lightweight half of the ecosystem plan: protocol richness at the edge, a small
credential boundary in the middle, and Freehand policy only in the loop.
