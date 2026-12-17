# ADR 0016 — the console owns LLM provider management

Status: accepted
Date: 2026-12-18

## Context

Provider credentials used to be injected into each session's gateway at launch time
(`LIMES_API_KEY` or a mounted key file). MCP credentials had already moved to a console-owned
registry with a per-session lease, but LLM providers had not. That left two sources of truth:
the console launcher and the gateway environment, plus a Kubernetes `secretKeyRef` path that
the console never read.

The model endpoint, wire style, model choice and provider key are operator policy. They belong
with the control plane, not with every session's process environment.

## Decision

The console is the source of truth for LLM provider management:

- a provider registry (`LIMES_PROVIDER_CONFIG_FILE`) names providers, base URLs, wire styles and
  credential files; the existing single-provider `LIMES_PROVIDER_KEY_FILE` + launcher
  `api_base`/`api_style` configuration is promoted into one provider named `default`;
- provider credential files live in `LIMES_PROVIDER_SECRETS_DIR` (or the configured absolute
  key-file path) and are readable by the console only;
- the console-internal API exposes `POST /internal/provider/lease`, authenticated by the same
  service token as the MCP lease API;
- a session gateway in lease mode receives no provider key. On each model call it sends its
  `session_id` (and optional provider name) to the console and receives one provider's base
  URL, resolved wire style, tags, version and API key; it uses that lease only for the call;
- if the console is unavailable, refuses the lease, or returns an empty credential, the model
  call fails closed with 503. A gateway environment key is never used as a fallback while
  leasing is enabled;
- the legacy `LIMES_API_KEY` / `LIMES_GATEWAY_KEY_FILE` path remains only for deployments that
  have not opted into console leasing.

The launcher enables leasing when the console-internal URL and service token are configured
(or with `LIMES_LAUNCHER_PROVIDER_LEASE=1`). The lease is intentionally not cached in the first
implementation: rotation and fail-closed behaviour are more important than saving one loopback
HTTP request per model call.

## Consequences

- One place to rotate keys, restrict providers per session, and choose the model endpoint.
- The gateway still holds the plaintext key transiently in memory because the provider requires
  it in an authorization header; "single source" means single authority, not single process.
- The console's TCB now includes provider credentials as well as MCP credentials. Under the
  single-operator model it already has launcher/runtime authority; deployments must keep its
  internal API private and protect its credential directory like any other operator secret.
- A console outage blocks new model calls in lease mode. This is deliberate fail-closed
  behaviour; a later cache/TTL can soften it without reintroducing an independent key path.
- The credential gateway stays a lightweight raw proxy (ADR 0015): it reads one lease and
  injects headers; it does not become an LLM provider framework.
