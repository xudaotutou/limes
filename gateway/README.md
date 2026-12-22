# limes credential gateway

The credential gateway injects the provider credential, forwards model requests, and runs no
command. The provider key can come from the console as a per-call lease
(`LIMES_PROVIDER_LEASE=1`, the console-owned path) or from the legacy
`LIMES_API_KEY`/`LIMES_GATEWAY_KEY_FILE` configuration; either way the gateway holds only an
in-memory copy for the request. It decides nothing; `src/main.mbt` documents the contract,
the usage ledger and the configuration. This file covers how the native binary is built and
tested, because that is where TLS is not self-contained.

## Provider lease

With `LIMES_PROVIDER_LEASE=1`, the gateway starts without a provider key. On every model call
it sends `{"session_id": ...}` to the console-internal `POST /internal/provider/lease`, using
`LIMES_CONSOLE_INTERNAL_TOKEN`, and receives `{base_url, style, api_key, api_tags,
anthropic_version?}`. The lease is used for that request only; a missing console, a refused
session/provider, or an empty credential is a 503 and never falls back to an environment key.
The console owns the `providers`/`provider_sessions` rows in `console.db` (schema v5, ADR 0035)
and the credential values in its secret store (`LIMES_CONSOLE_SECRETS_DIR`, local
`/config/secrets`); the gateway receives only the per-session lease. MCP leases use the same
pattern: `POST /internal/mcp/lease` (with the session capability token) returns a server URL
and optional credential from the console's `mcp_servers` row + secret store, and the gateway
adds the auth header; `session_header: true` adds `x-limes-session-id` only for the
`limes_control` lease. The legacy `LIMES_API_KEY`/`LIMES_GATEWAY_KEY_FILE` and
`LIMES_MCP_<SERVER>_*` environment paths remain only for console-less Compose/manual gateway
deployments. `limes-console start`/`up` always pass the lease configuration; there is no
`provider.key`.

## Request redaction

With `LIMES_GATEWAY_REDACT=1` (or `true`/`yes`), the gateway masks secrets in model request
bodies before forwarding them to the provider and puts the values back in the provider's
reply. `LIMES_GATEWAY_REDACT_PII=1` also masks the personal-data categories the detector
knows (emails, phone numbers, ...). Both are off by default.

- **Scope:** `POST /v1/chat/completions` and `POST /v1/messages` only. MCP tool arguments,
  `/v1/models`, the provider credential header and the usage ledger are not masked or
  rewritten; the ledger records the upstream reply as the provider sent it (placeholders,
  never restored values).
- **How:** the rules and Vault are from `yzyqwd/moonleak` (`gateway/src/redact.mbt`). Requests
  use MoonLeak's JSON syntax mode so escaped PEM blocks are matched and the body stays valid
  JSON. The response is restored before it is written to the caller.
- **State:** one `Engine` and one in-memory `Vault` per gateway process (a session sidecar
  is one session). The same secret gets the same placeholder across turns; nothing is
  written to disk, and a restart loses the mapping (the next request masks the value afresh).
- **Fail closed:** if redaction is on and the engine cannot start, the gateway exits before
  serving; if the handler has no redactor, the request is refused with a 500 rather than
  forwarded in clear.
- **Not a sandbox boundary:** this protects the model provider from accidental pastes and
  tool output; it does not stop a command that already has a secret from using or exfiltrating
  it. Credentials meant for tools still belong in the gateway/broker, not the sandbox.

## Two build artifacts

The gateway is a MoonBit native module (`preferred_target = "native"`). On Linux its TLS
client is the MoonBit runtime's OpenSSL loader: at the first `https://` request it calls
`dlopen("libssl.so.3")` in the running process and resolves the SSL symbols from that
library. That has a consequence a normal program does not have: **the runtime libc and the
OpenSSL loaded at run time must match the libc the gateway itself was linked against.**

A statically linked glibc binary cannot satisfy that off its build host. glibc's static
loader may only dlopen libraries built against the exact same glibc, and it aborts inside the
loader before any error can be returned:

- On AlmaLinux 9 (glibc 2.34), a static glibc 2.36 build from Debian 12 dies with SIGFPE in
  `__libc_early_init` (exit 136) while the static loader loads the host's glibc-2.34
  `libssl.so.3`. The 2.34 libc reads its expected `_rtld_global_ro` fields from the 2.36
  loader's structure; one offset holds zero where a divisor is expected.
- In the Alpine runtime image, the same static glibc binary loads musl-linked libssl and
  dies with SIGSEGV inside musl (container exit 139).
- A build with matching glibc (the same binary run in a Debian 12 container) works.

So the repository builds two dynamically linked artifacts:

| artifact | recipe | linked against | used by |
|---|---|---|---|
| `build/gateway/limes-llm-gateway` | `just gateway` | host glibc (`scripts/mooncc-host`) | `just check`, the gateway shell suites, a direct host run |
| `build/gateway/limes-llm-gateway-musl` | `just gateway-musl` | musl (`scripts/mooncc-musl`) | `deploy/container/Containerfile` (Alpine image: podman, Kiri, K8s) |

`deploy/container/Containerfile` installs `libssl3` and copies the musl artifact.
`deploy/container/Containerfile.code-moonbit` is Debian bookworm (glibc) and copies the host
artifact. Never copy the host glibc artifact into the Alpine image, and never copy the musl
artifact into a glibc container: neither starts.

`scripts/mooncc` still links statically; it is used only by the MoonBit console, which serves
HTTP and never opens a TLS connection. Do not use it for the gateway.

## Tests

- `moon test gateway/src` (or `just moon-test`) covers config, routes, auth/tags, ledger,
  request masking/restoration and MCP helpers offline.
- `tests/gateway_tests.sh` and `tests/gateway_ledger_tests.sh` drive the host artifact over
  loopback against an HTTP mock provider.
- `gateway/tests/tls_smoke.sh [binary]` is the HTTPS counterpart: a loopback HTTPS mock
  provider with a throwaway self-signed certificate, trusted by the gateway through
  `SSL_CERT_FILE`. It needs no network, and it exercises the exact `dlopen` leg that breaks
  on mismatched libc. `just check` and `just gateway-test` run it against the host artifact;
  `just gateway-tls-test` runs it alone.
- To check the image artifact, run `sh gateway/tests/tls_smoke.sh` inside the Alpine image
  (mount the repo and the musl binary; the image needs `python3`, `openssl` and `curl`). The
  image has no `just`, which is why this one call is not a recipe.

## If you only have a binary built elsewhere

- Use the artifact built for the target: the musl artifact inside the Alpine image; a
  glibc-dynamic artifact on the glibc host (built on that host, or on a distro whose glibc is
  no newer than the target's).
- Do not run a static glibc gateway on a host with a different glibc. If the target's libc
  does not match the build's, the process starts and only crashes at the first HTTPS request.
- Without a matching binary, point `LIMES_API_BASE` at an `http://` endpoint (a local
  TLS-terminating proxy) until the gateway is rebuilt; plain HTTP does not touch OpenSSL.
- `tls_smoke.sh` prints the gateway's exit status and the runtime libc on failure, which
  distinguishes the loader mismatch (136/SIGFPE or 139/SIGSEGV) from a network error.
