# ADR 0018 — Toolhost lifecycle: operator-managed, not console-spawned

Status: accepted
Date: 2026-12-20

## Context

ADR 0017 makes `limes-toolhost` the minimal runner for one verified tool artifact.
It is loopback-only, holds no provider/MCP credential, has no compiler, and validates
the manifest's Wasm digest before every call. The console owns the MCP registry and
session allowlist, but it is not a process supervisor.

The question is who starts and stops a toolhost for a launched session.

## Options

### A. Operator-managed process or sidecar (chosen)

The operator runs `limes-toolhost serve <manifest> --listen 127.0.0.1:<port>` as a
small process/container and registers its `/mcp` URL as one MCP server in the
console registry. The gateway leases that URL from the console and proxies JSON-RPC
to it. Session allowlists are the existing `sessions` map.

Costs: the operator owns the toolhost's lifetime and must expose it to the gateway's
network namespace. One artifact per process in v1.

Benefits: no new supervisor in the console, no process management in a control plane,
no key/compiler in the agent image, and the toolhost can be restarted independently of
a session.

### B. Console-spawned host process (rejected for v1)

The console could spawn `limes-toolhost` on the host. That makes the console a process
supervisor, adds platform-specific lifecycle/cleanup, and puts a tool execution
process outside the gateway/sandbox boundary. It also makes "the console only reads
and controls" false. A future deployment-specific launcher may do this, but not the
console core.

### C. Per-session sidecar (deferred)

A per-session toolhost sidecar would give stronger per-session isolation and could
mount only that session's artifacts. It also adds a third container/Pod per session
and a lifecycle path in every launcher. Defer until multi-tenant artifact isolation
requires it; one artifact per process is already a clean boundary, while the
toolhost also supports a multi-artifact process with unique tool names.

## Decision

- v1: operator-managed toolhost process/container, registered as one MCP server.
- One artifact remains one manifest identity; a toolhost process may serve one
  or more artifacts and registers as one MCP server entry. Duplicate tool names
  are refused at startup.
- The console records/leases the URL; it does not spawn or stop the process.
- The gateway is the only caller of the toolhost HTTP MCP endpoint.
- The toolhost listens on loopback only. No provider/MCP keys and no compiler are
  present in its environment/image.
- Multi-artifact routing is a later change to `limes-toolhost`, not a console policy.

## Consequences

- Deployment docs must show a toolhost registration example and require the operator
  to start it.
- A toolhost outage is an MCP upstream error, not a session failure.
- The console can be read-only (`LIMES_LAUNCHER=none`) and still lease/route tools.
- Per-session sidecars remain an explicit future option for stronger isolation.
