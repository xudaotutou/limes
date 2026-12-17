# ADR 0003 — The credential gateway: the key lives outside the sandbox

Status: accepted, implemented (`gateway/`, `container/run.sh`); the provider credential's
**source** moved to the console in ADR 0016, while this ADR's gateway boundary is unchanged
Date: 2026-12-10

## Context

The runtime's premise is that the container is the trust boundary, and that the model owns
its own machine. Inside that machine the model runs `bash -lc`, and anything the process can
reach, the model can reach: its environment, its memory, its files.

That premise was broken by a measurement. With the key in the sandbox's environment:

```
$ orbitd run "..."          # ORBIT_API_KEY in the environment
# the model's own command:
$ env | grep -c '^ORBIT_API_KEY='
1
$ echo "${ORBIT_API_KEY:0:7}"
sk-nous
```

Two more measurements decided the fix:

1. **Dropping the variable is not enough.** An unprivileged process can read the
   environment of another process with the same uid:

   ```
   $ env ORBIT_API_KEY=sk-secret sleep 60 & P=$!
   $ cat /proc/$P/environ | tr '\0' '\n' | grep -c ORBIT_API_KEY
   1
   ```

   Cross-uid reads are denied, so per-command uid separation would work; but inside a
   rootless `--userns=keep-id` container there is no mapped root to drop from, and the
   alternative (`--user 0` plus five capabilities) trades the deployment model for the
   fix.

2. **A command-level network namespace is not available either.** `unshare -n` fails with
   EPERM even for the container's root, so "cut the network for each command" is not a flag
   away.

3. **A sidecar sharing the network namespace is reachable on loopback** (measured), which
   makes the arrangement below possible without publishing a port anywhere.

## Decision

Run one process that holds the credential, outside the process that holds the model's
commands, and share only the network namespace:

```
agent container (uid 1000, cap-drop ALL)     gateway sidecar (--network=container:agent)
  orbitd  ---- POST 127.0.0.1:18990/v1 ---->  orbit-llm-gateway
  no ORBIT_API_KEY                            holds the key, adds the auth header
  bash -lc <model command>                    never runs a command, never reads a file
```

- **What changes for the model: nothing.** The command is still `bash -lc` in its own
  container, synchronous, on the same filesystem, with the same process-group and deadline
  semantics. The gateway is not in the action path; it sits where `llm.complete` always sat
  and forwards one HTTP request.
- **What changes for the key: everything.** It is not in the sandbox's environment, not in
  the sandbox's filesystem, and not in the memory of the sandbox's process.
- **The gateway decides nothing.** It adds `Authorization` (or `x-api-key` +
  `anthropic-version`), optionally injects `tags` into an OpenAI body, forwards the request,
  and returns the provider's status and body unchanged — including 429, because retrying is
  the agent's business and retrying in two places would double the wait. It has no
  allowlist, no rewriting, no approval step.

## Rejected alternatives

| Alternative | Why not |
|---|---|
| `env_clear()` on every command | It clears only the child's inherited copy, and the model then reads the parent's instead. Measured, with the key in `orbitd`'s own environment: `tr '\0' '\n' < /proc/$PPID/environ \| grep -c '^ORBIT_API_KEY='` → `1`. **Not implemented**, because it buys nothing: `/proc/<pid>/environ` is world-readable to the owning uid, so the child's environment is not the secret. What works is keeping the key in a different uid entirely — which is the gateway. |
| Per-command uid separation | Needs a mapped root inside the container, i.e. dropping `--userns=keep-id`, plus `SETUID`/`SETGID`/`CHOWN`/`DAC_OVERRIDE`/`KILL`. Measured to work, kept as an option for rootful deployments, rejected as the default. |
| Per-command network namespace | `unshare -n` is EPERM in the container, even as root. |
| Splitting the executor out of the agent (agent in one container, commands in another) | The command becomes an RPC: `podman exec` costs +96 ms per command (164 ms vs 68 ms measured) and killing the client leaves the container's process alive (measured). It also puts a policy layer between the model and its machine. That is an architecture change, not a boundary fix; see the loop-outside discussion. |
| A hosted proxy (litellm, an API gateway) | The same idea with a large dependency and a config surface we would have to trust; ~200 lines of forwarding is smaller than the audit. |

## Consequences

- **The sandbox holds no credential.** `orbitd doctor` reports
  `credential: no key here (credential gateway)`; the agent's client sends no auth header
  and the keyless mode is explicit (`ORBIT_LLM_PROXY=1`), so a misconfiguration fails with
  a message naming the alternative rather than with a 401.
- **The gateway is a new process, and a new attack surface.** It accepts loopback HTTP from
  the sandbox, so a model command can call the model API through it: that costs tokens
  (bounded by the provider's quota and the session budget) but cannot exfiltrate anything,
  because the gateway has no filesystem, no commands and no other credential. It is also
  the natural place for an egress policy later, since agent traffic already converges here.
- **Command egress is still open.** The gateway shares the network namespace, so the
  transport that reaches the provider also reaches the internet. A closed network would
  need either the loopback-only sidecar pattern with a per-command netns (unavailable) or a
  microVM platform that supplies egress control. This is documented as a limitation, not
  hidden.
- **The image grows by the gateway binary** (a static build from MoonBit native, 2.6 MB)
  and one entry script: 23.6 MB → 26.5 MB (measured with podman on AlmaLinux 9). The binary links OpenSSL statically because
  that is how MoonBit's native TLS works; there is no libc or libssl dependency at runtime.
- **The old mode still works** (key in the environment) and is marked discouraged; the
  container recipe uses the gateway and the hardened flags by default.

## Implementation note: the gateway is MoonBit

The first implementation was a 1.9 MB Rust binary (ureq + rustls). It was rewritten in
MoonBit and built with the native backend, statically, because the project already carries a
MoonBit toolchain and a single language for brain and edge is worth more than 0.7 MB.

| | Rust (first) | MoonBit native (now) |
|---|---|---|
| binary | 1,958,824 B | 2,631,320 B, static |
| TLS | rustls (in-process, memory safe) | OpenSSL, statically linked |
| body upload | `Content-Length` | `Transfer-Encoding: chunked` |
| build | cargo + musl-gcc | `moon build --target native` + a `gcc -static` wrapper |
| cold build | ~59 s | ~14 s |

Two consequences worth knowing:

- **Requests are forwarded chunked.** MoonBit's HTTP client sends a non-empty body with
  `Transfer-Encoding: chunked` rather than a `Content-Length`. Every HTTP/1.1 server must
  accept that, and the three providers we use do; but a strict proxy in front of them might
  not, so it is recorded here rather than discovered later. The two mock providers in
  `tests/` decode both encodings.
- **TLS is OpenSSL inside the binary.** It is static, so the image still needs no libssl,
  but the gateway's TCB is no longer "all memory-safe Rust". That is the price of the
  language choice, and it is why the gateway is kept as small and as dumb as it is.

## Measurements

| item | value |
|---|---|
| gateway binary (MoonBit native, static) | 2,631,320 bytes |
| added latency per model call | one loopback hop + one header set; below the run-to-run noise of a provider call |
| `podman exec` per command (rejected path) | 164 ms vs 68 ms for a local `bash -lc` |
| key visible to a model command, before | yes (`env`, `/proc`) |
| key visible to a model command, after | no (not present; cross-process read is denied by uid isolation between the two containers) |
| gateway offline checks | 25 in `tests/gateway_tests.sh`, no key and no network |

## Update (v0.16.0 — what a command can still do)

The Consequences section says a direct loopback call "costs tokens (bounded by the provider's
quota and the session budget)". The provider's quota half still holds; the session-budget half
does not. The spend ceiling is the host's tree budget (`host/src/budget.rs`), and the host is
not in that path: a model command can `POST 127.0.0.1:18990/v1/chat/completions` itself and
spend outside the ceiling. The gateway's usage ledger still records each forwarded call (strict
mode turns a failed append into a 500), so the spend is visible, not bounded. The options are an authenticated channel — hard when the
host and the model's commands share one uid, and a token a command can read is not a secret —
or a spend ceiling enforced at the gateway. [The ADR 0005 update](0005-security-posture.md)
records the budget change itself; [limitations](../limitations.md) carries this bypass.

## Update (2026-12-16 — TLS is not self-contained: two gateway artifacts)

The Implementation note above says the gateway is built statically with OpenSSL linked
statically, and the Consequences say the image needs no libssl. A real AlmaLinux 9 run
falsified that: MoonBit's native TLS client does not link OpenSSL statically — at the first
`https://` request the runtime calls `dlopen("libssl.so.3")` in the running process. A
statically linked glibc binary can only dlopen an OpenSSL built against the exact same glibc,
and the mismatch crashed inside the loader before any error could be returned: on AlmaLinux 9
(glibc 2.34) a glibc-2.36 build died with SIGFPE in `__libc_early_init` (exit 136), and in the
Alpine image a static glibc loader loading musl-linked libssl died with SIGSEGV (exit 139).

The gateway is therefore built as **two dynamically linked artifacts**:
`build/gateway/limes-llm-gateway` (host glibc, used by `just check`, the gateway shell suites
and a direct host run) and `build/gateway/limes-llm-gateway-musl` (musl, copied by
`deploy/container/Containerfile`, which now installs `libssl3`).
`deploy/container/Containerfile.code-moonbit` is Debian bookworm (glibc) and copies the host
artifact. `scripts/mooncc` remains a static link used only by the console, which serves HTTP
and never opens a TLS connection. The earlier static-build numbers and the "no libssl
at runtime" statement are kept as history, not current fact.

The gateway now also mounts one directory in the local console deployment: the launcher
resolves the console's usage-ledger file (`LIMES_AUDIT_FILE` or
`<home>/audit/usage.jsonl`), mounts that directory read-write at `/audit` in the **gateway
container only** and sets `LIMES_AUDIT_FILE=/audit/<basename>`, so the console's spend quota
reads the ledger the gateway appends. The agent never receives that mount or variable. The
mount is refused unless its directory is `<home>/audit` (or a subdirectory of it) or outside
`LIMES_HOME`: the home itself, its ancestors and other in-home locations (`sessions`,
`ephemeral`, `human`, `workspaces`, `audit2`, ...) are refused. The earlier
"no filesystem" shorthand is therefore now "no workspace or transcript access, and only its
ledger directory"; K8s keeps its own `/audit` volume.

[gateway/README.md](../../gateway/README.md) records the root cause, the per-target guidance
and the offline HTTPS smoke (`gateway/tests/tls_smoke.sh`, wired into `just check` and
`just gateway-test`). Verified on AlmaLinux 9: the host artifact forwarded HTTPS to
`example.com` (HTTP 405 as expected), the Alpine image passed the 10/10 HTTPS smoke, the
Kiri-run image gateway passed its smoke, and the gateway tests pass. A real model provider
over HTTPS was not run (no key; a local HTTP mock was used).

## Update (2026-12-16 — optional request redaction)

The gateway gains one opt-in exceptional transform: with `LIMES_GATEWAY_REDACT=1` it masks
secrets in model request bodies (`/v1/chat/completions`, `/v1/messages`) with placeholders
from the `yzyqwd/moonleak` engine and restores them in the provider's reply. This is a
confidentiality transform for accidental pastes and tool output, not a decision about the
task, routing or spend, and it is off by default.

The properties the ADR assumes still hold: the provider key remains in this process only;
the agent component's five typed imports and zero-WASI contract are unchanged; MCP tool
arguments are not rewritten; the ledger sees the upstream body (placeholders, never restored
values); and the placeholder mapping lives in gateway memory, which is already outside the
sandbox and is not persisted. Adding a parser and rule set to the gateway does enlarge its
TCB versus the "forwards HTTP and nothing else" line above, which is why the feature is
explicitly opt-in and documented in [gateway/README.md](../../gateway/README.md). A deployment
that already masks at Magpie should leave this off to avoid a second substitution pass.
