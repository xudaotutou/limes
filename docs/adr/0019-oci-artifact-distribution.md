# ADR 0019 — OCI and signed artifact distribution are deferred

Status: accepted
Date: 2026-12-20

## Context

v1 stores a built tool as a directory containing `tool.wasm` and
`tool.manifest.json`, and distributes it through the operator's MCP registry by
name/version/digest. We need to decide whether to build an OCI registry and signing
pipeline now.

## Decision

Not now. v1 distribution is:

```text
operator MCP registry entry
  + artifact name/version
  + wasmSha256/sourceSha256
  + visibility/session allowlist
```

`limes-toolhost` verifies `manifest.wasmSha256` before executing, regardless of how
the bytes arrived. This is the security invariant that must not depend on a registry.

A later OCI profile may package:

```text
tool.wasm
tool.manifest.json
metadata (source URL, builder versions, expected permissions)
```

with `application/vnd.limes.tool.v1` media types. If signatures are added, they are
optional cosign/Sigstore attestations over the manifest and Wasm digest. Pulling an
artifact must not give the toolhost credentials; it remains a read-only byte fetch
performed by the operator or a separate fetcher.

## Out of scope

- A public marketplace.
- Automatic publishing from the create loop.
- Registry-hosted credential injection.
- Replacing the digest check with registry trust.

## Consequences

- The create-tool skill tells the model to hand the artifact/digest to an operator.
- OCI, version/yank and signing need a future ADR before they enter the runtime.
