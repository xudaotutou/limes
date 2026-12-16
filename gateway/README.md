# limes credential gateway

The credential gateway holds the provider key, adds it to model requests, and forwards HTTP
to the provider. It runs no command and decides nothing; `src/main.mbt` documents the
contract, the usage ledger and the configuration. This file covers how the native binary is
built and tested, because that is where TLS is not self-contained.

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

- `moon test gateway/src` (or `just moon-test`) covers config, routes, auth/tags, ledger and
  MCP helpers offline.
- `tests/gateway_tests.sh` and `tests/gateway_ledger_tests.sh` drive the host artifact over
  loopback against an HTTP mock provider.
- `gateway/tests/tls_smoke.sh [binary]` is the HTTPS counterpart: a loopback HTTPS mock
  provider with a throwaway self-signed certificate, trusted by the gateway through
  `SSL_CERT_FILE`. It needs no network, and it exercises the exact `dlopen` leg that breaks
  on mismatched libc. `just check` and `just gateway-test` run it against the host artifact;
  `just gateway-tls-test` runs it alone.
- To check the image artifact, run `sh gateway/tests/tls_smoke.sh` inside the Alpine image
  (mount the repo and the musl binary; the image needs `python3`, `openssl` and `curl`).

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
