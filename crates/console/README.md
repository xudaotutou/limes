# limes-console — the Limes control plane

The console is the service the browser UI talks to. It reads a Limes session directory
and exposes it as JSON, serves the static UI `make ui` builds, appends a line to the human's
inbox, signals a session's host to stop the command in flight, and — **when the deployment
opts in** — starts and stops whole sessions. It is the implementation of
[ADR 0006](../../docs/adr/0006-console-control-plane.md): **a control plane outside the
runtime, with its own network, no authority derived from anything the model can write, and
scheduling in the console rather than in the runtime.**

It is multi-user since P2-4: `LIMES_CONSOLE_AUTH` selects the identity mode (`token`,
`header` or `jwt`), sessions are owned by the person who started them, per-owner session and
spend quotas are enforced on start, disposable workspace copies are pruned on a retention
schedule, and every control action is appended to the console's own audit file. The full
contract is [docs/multi-user.md](../../docs/multi-user.md); this README is the operator's view.

```
console/
  src/lib.rs          the router, AppState, serve() / serve_with_shutdown()
  src/config.rs       environment parsing; the fail-closed auth, launcher, quota and retention rules
  src/auth.rs         identity middleware (token / header / jwt) for every route but /api/health
  src/jwt.rs          HS256 verification: base64url + HMAC-SHA256, exp/nbf/iss/aud
  src/ids.rs          session id validation (one path component, never escapes the root)
  src/api.rs          the /api handlers, ownership, quotas and their JSON
  src/launcher.rs     the Launcher seam, launches.jsonl and the per-session owner file
  src/console_audit.rs the console's own append-only action audit
  src/quota.rs        reading the gateway's ledger for the per-owner spend quota
  src/retention.rs    pruning disposable ephemeral/ workspace copies, never session records
  src/assets.rs       static files from build/ui, with a traversal-proof resolver
  src/main.rs         the binary: config, bind, print, serve, retention timer
  tests/common/       fixture home, ephemeral server, hand-written HTTP/1.1 client
  tests/http.rs       the HTTP contract and the security cases
  tests/multiuser.rs  identity modes, ownership, quotas, retention, console audit
  tests/launcher.rs   the launcher contract, with a fake `podman` and a fake `kubectl` shell script
  tests/security.rs   source checks for the ADR 0006 promises
  tests/startup.rs    the process: fail closed, then serve for real
```

## Security model

Everything below is enforced by code and by tests in `tests/`.

| promise | how |
|---|---|
| No credential of its own | The console never uses a provider key for a model call and has no code path that could. Two narrow exceptions are deliberate and tested: `LocalLauncher` reads `LIMES_PROVIDER_KEY_FILE` at launch time to hand the value to a session's **gateway** container's environment (never an argv); `K8sLauncher` either reads the same file and inlines it into the Pod spec sent to `kubectl` on **stdin**, or — preferred — writes a `secretKeyRef` and never reads the key at all. `tests/security.rs` fails if any module other than `src/launcher.rs` names a provider credential, and `tests/launcher.rs` proves the value is in the gateway's environment only — never an argv, never the agent container, never a log or the launch record. |
| No open control plane | Every mode fails closed on its own terms: `token` requires a non-blank `LIMES_CONSOLE_TOKEN` (unset, blank or whitespace-bearing is a startup failure with instructions); `header` is refused unless the listener is loopback, because trusting a header on a reachable socket delegates authentication to the network; `jwt` requires an HS256 secret and verifies the token. Nothing starts before the mode's rule is satisfied. `LIMES_CONSOLE_AUTH` itself defaults to `token`, so an existing deployment is unchanged. |
| One identity object, three modes | `token` (one shared token → `LIMES_CONSOLE_TOKEN_USER`, administrator), `header` (a trusted loopback proxy's `LIMES_CONSOLE_USER_HEADER`, with an optional `LIMES_CONSOLE_PROXY_SECRET` and one `LIMES_CONSOLE_ADMIN_USER`), `jwt` (an HS256 token from an SSO issuer: `sub` is the user, `roles` decide admin; signature/`exp`/`nbf`/`iss`/`aud` are verified). Every mode yields the same `Identity { user, admin }`, so handlers never branch on the mode. The user name is bounded and control-character-free because it becomes a file's content and an environment value. |
| Ownership is evidence, not content | The authoritative owner is the `owner` field of the console's own append-only `launches.jsonl` (written outside every directory a launched agent can write). `<session>/owner` is a convenience copy, never consulted for authorization. A regular user sees exactly their own sessions; anything else — another user's session, a CLI session, a record from before multi-user — is a **404** identical to a nonexistent id (no existence oracle), and an administrator sees everything, with `owner: null` where there is none. A supplied session id is never adopted: an existing record, `meta.json` or owner file is a 409 for the owner and a 404 for anyone else. |
| Quotas fail closed | `LIMES_MAX_SESSIONS_PER_OWNER` (0 = unlimited) counts the owner's launch records the backend still reports as running, and counts an unanswerable state as active rather than letting a broken runtime bypass it; over the limit is a 409 naming the limit and the count. `LIMES_MAX_SPEND_USD_PER_OWNER` (0 = unlimited) sums only the gateway-ledger lines that carry the optional `owner` field and refuses a start with 403 when the total is over; unattributed lines are skipped, never guessed. |
| Retention cannot touch the record | `LIMES_RETENTION_DAYS` prunes only `$LIMES_HOME/ephemeral/<session>` disposable workspace copies whose newest modification is older than the threshold, once at startup and every six hours, and at the administrator endpoints. `sessions/` is not in scope: the prune code builds every path below `ephemeral/`, and `tests/security.rs` fails if a module outside the three console-owned writers gains the capability. |
| Every control action is audited | `launch`, `message` and `stop` append one `{ts,user,action,session,ok}` line to `$LIMES_HOME/console-audit.jsonl`. It is complementary to the gateway's hash-chained usage ledger (which says what a call cost), not a replacement: the two join on the owner the launcher passes to the gateway as `LIMES_LEDGER_OWNER`. |
| Default deny for data | Identity is one middleware layer on the whole router: every `/api/*` route, including an unknown one (401 before 404, so the difference cannot enumerate the API). Two exemptions, both carrying no session data: `GET /api/health` (a constant) and the page shell (`/`, `/app.js`). |
| The shell is public on purpose | A browser cannot load a page that demands a header before any of its code exists to send one. The shell is the same bytes for every viewer; every piece of session data is under `/api/*` and still needs a valid identity. In `token`/`jwt` mode the page asks for the token once and keeps it in `sessionStorage`; in `header` mode the proxy has already authenticated the person. |
| Constant-time comparison | The token comparison does not return early on the first mismatching byte (`auth::constant_time_eq`). The token is also redacted from `Config`'s `Debug` output. |
| Loopback by default | `LIMES_CONSOLE_LISTEN` defaults to `127.0.0.1:18991`. Binding a non-loopback address prints a warning: the console has no TLS, so put it behind a proxy that terminates TLS or on a private network. `header` mode refuses a non-loopback listener outright. |
| Ids cannot escape | A session id must be one ordinary path component: not empty or blank, at most 128 bytes, no `/` or `\`, no `..`, no leading dot, no control characters. Validation happens before any filesystem call, and the resolved directory is canonicalized and must still be under `$LIMES_HOME/sessions` (so a symlinked session directory cannot escape either). A launcher validates the id it generated with the same rules. |
| Static paths cannot escape | The asset resolver rejects dot segments, hidden segments, separators after percent-decoding and empty segments, then canonicalizes and requires the result to be inside `build/ui`. |
| Read-mostly | Session writes are still only `limes_session::send_human` (append one line to the session's human channel) and a soft stop, which signals the host named by `<session>/host.pid` (SIGUSR1; no file is written). `meta.json` and `transcript.json` are never written. The console's one own file is `$LIMES_HOME/launches.jsonl`, opened append-only in `src/launcher.rs`; a stop appends a stop-marked copy of the newest launch record and never rewrites a line. `tests/security.rs` fails if any other module opens a file for writing or removes/renames state. |
| Starting is opt-in | `LIMES_LAUNCHER` defaults to `none`. In that mode `POST /api/sessions` and `DELETE /api/sessions/{id}` are 501 and no process is executed — a read-only deployment keeps working, and the API says so instead of pretending. `local` and `k8s` are the two opt-in backends; each validates its own command (`podman` / `kubectl`) at startup. |
| Stop only what it started | `DELETE /api/sessions/{id}` requires the session to appear in the console's own append-only `launches.jsonl`; a session started by hand or by another console is a 409. The object names (containers or a Pod) are rebuilt from the validated id and the **recorded backend**, not read out of the record, so a tampered record cannot redirect a stop. The Kubernetes backend additionally reads the Pod back and refuses to delete it unless it carries all three ownership labels. A successful stop appends a stop-marked copy of the newest launch record (`stopped_at`, same session/backend/task/containers/owner/model_endpoint/human_claim) through `src/launcher.rs`; if that append fails the console logs a warning and still returns 200 because the runtime was stopped, and the released lock plus the launch-only status rules let the UI derive stopped. |
| The key stays out of the agent | The launcher assembles the gateway's environment separately from the agent's. For `local`, the key is set in the **runtime child's environment** and passed as `-e LIMES_API_KEY` (name only, no `=value`), so it is not on a command line or in `ps`; the agent invocation explicitly removes it from its environment. For `k8s`, the key value is in the gateway container's `env` of the Pod spec (inlined at launch) or a `secretKeyRef` (never read by the console), and it is sent to `kubectl` on **stdin**, never on an argv. `tests/launcher.rs` asserts the agent container's `env` has no key variable for both backends. |
| A Pod must be provably ours | Kubernetes object names are cluster-wide in effect, so the backend derives the Pod name and the `limes/session` label from the validated session id, and `status`, `diagnose` and `stop` read the Pod back and require `app.kubernetes.io/name=limes`, `limes/managed-by=console` and the session label before acting (a foreign Pod yields no diagnostics as well as a refused status/stop). `create` (not `apply`) is used so a derived name cannot adopt an existing Pod. Tests cover a Pod without the labels: status and stop refuse, diagnostics are absent and nothing is deleted. |
| The launch record is not model-writable | `$LIMES_HOME/launches.jsonl` is written by the console only. A launched agent mounts the console home at `/state` **read-only**, with just its own session directory writable — so it can read its record but cannot forge one, and cannot rewrite a sibling session. |
| One message = one line | A message body with `\n` or `\r` is a 400: the inbox is line-oriented and one request must not become several messages. |
| Capabilities are derived, not guessed | `GET /api/sessions/{id}` always carries `backend` (`local`/`k8s` from the launch record, `null` otherwise) and `capabilities` (`send_message`, `stop_command`, `stop_session`). `send_message` follows the file channel for local/CLI sessions and, for `k8s`, requires a launch `human_claim` equal to the console's current `LIMES_LAUNCHER_HUMAN_PVC` and no stop marker. `stop_command` requires a non-`k8s` session whose host lock is held and whose local session directory exists. `stop_session` requires a launch record, a configured launcher and no stop marker. |
| Untrusted content stays content | `meta.json` and the transcript are model-influenced. The API displays them; liveness is the host's `.lock` (`running`), never `status`. Spend shown is `meta.json`'s convenience value — the authoritative ledger is the gateway's `usage.jsonl`. |

The token is never printed, logged or written to disk. Generate one with:

```sh
export LIMES_CONSOLE_TOKEN="$(openssl rand -hex 32)"
```

## Environment

| variable | default | meaning |
|---|---|---|
| `LIMES_CONSOLE_AUTH` | `token` | Identity mode: `token` (one shared bearer token, one administrator), `header` (a trusted proxy's user header, **loopback listeners only**) or `jwt` (an HS256 JWT from an SSO issuer). An unknown value refuses startup. |
| `LIMES_CONSOLE_TOKEN` | **required in `token` mode** | Bearer token; every request except `GET /api/health` must send it. Missing, blank or whitespace-bearing refuses startup. Ignored in `header`/`jwt` mode. |
| `LIMES_CONSOLE_TOKEN_USER` | `operator` | `token` mode's identity: the name sessions are owned by and actions are audited under. It is always an administrator. |
| `LIMES_CONSOLE_USER_HEADER` | `X-Forwarded-User` | `header` mode: the header a trusted proxy sets to the authenticated user. |
| `LIMES_CONSOLE_PROXY_SECRET` / `_PROXY_SECRET_HEADER` | unset / `X-Proxy-Secret` | `header` mode: when set, the proxy must also send this shared secret (in this header). |
| `LIMES_CONSOLE_ADMIN_USER` | unset | `header` mode: the one user who is an administrator. Unset means no administrator in this mode (the proxy authenticates, it cannot promote). |
| `LIMES_CONSOLE_JWT_SECRET` | **required in `jwt` mode** | The HS256 shared secret the issuer signs with (at least 16 bytes; 32 recommended). The console verifies, it never mints. |
| `LIMES_CONSOLE_JWT_ISSUER` / `_AUDIENCE` | unset | `jwt` mode: when set, `iss` must equal this / `aud` must contain this. |
| `LIMES_CONSOLE_ADMIN_ROLE` | `admin` | `jwt` mode: the `roles` entry that makes an identity an administrator. |
| `LIMES_CONSOLE_JWT_JWKS_FILE` | unset | RS256/JWKS is **not implemented in this build**: setting this is a startup refusal that says so. Use `LIMES_CONSOLE_JWT_SECRET`. |
| `LIMES_MAX_SESSIONS_PER_OWNER` | `0` (unlimited) | Refuse a start with 409 when the owner already has this many sessions the backend reports running. |
| `LIMES_MAX_SPEND_USD_PER_OWNER` | `0` (unlimited) | Refuse a start with 403 when the gateway ledger attributes more than this to the owner. |
| `LIMES_AUDIT_FILE` | `$LIMES_HOME/audit/usage.jsonl` | The gateway's usage ledger the spend quota reads. Lines without an `owner` field are skipped. |
| `LIMES_RETENTION_DAYS` | `0` (never prune) | Prune disposable `$LIMES_HOME/ephemeral/<session>` workspace copies whose newest modification is older than this, once at startup and every 6 hours. Session records are never pruned. |
| `LIMES_CONSOLE_LISTEN` | `127.0.0.1:18991` | Socket address to bind (`host:port`, literal IP; not a hostname). `header` mode requires a loopback address. |
| `LIMES_HOME` | `./.limes` | Sessions live at `$LIMES_HOME/sessions/<id>`, the same rule the host and `limes watch` use. The launch record is `$LIMES_HOME/launches.jsonl`. |
| `LIMES_UI_DIST` | `build/ui` | Where the built static UI lives, if it exists. |
| `LIMES_LAUNCHER` | `none` | `none` (read-only: start/stop answer 501), `local` (one container pair per session via a runtime) or `k8s` (one Pod per session via `kubectl`). An unknown value refuses startup. |
| `LIMES_LAUNCHER_CMD` | `podman` (`kubectl` for `k8s`) | The command the backend executes: a container runtime for `local`, `kubectl` for `k8s`. An absolute path or a name on `PATH`; a wrapper script works. `k8s` fails startup if it is not executable. |
| `LIMES_LAUNCHER_IMAGE` | `limes:dev` | The image a launched session's agent and gateway containers run. |
| `LIMES_LAUNCHER_API_BASE` | unset (the gateway image's default) | The model API base a launched session's **gateway** container is pointed at, copied into its environment as `LIMES_API_BASE`. Trimmed but passed through verbatim — no URL parsing, no invented default — so it may be an in-cluster Service DNS name, a sidecar address or an external endpoint. The **agent** never receives it: its `LIMES_API_BASE` stays `http://127.0.0.1:18990/v1`. |
| `LIMES_LAUNCHER_API_STYLE` | unset (the gateway image's default) | The wire style for that endpoint, copied into the gateway's environment as `LIMES_API_STYLE`: exactly `openai`, `anthropic` or `auto`, lower case. Any other value (including `OpenAI`) refuses startup, naming the variable and its values. |
| `LIMES_PROVIDER_KEY_FILE` | **required when `LIMES_LAUNCHER=local`; one of this or `LIMES_LAUNCHER_KEY_SECRET` for `k8s`** | File holding the provider key for a launched session's gateway. Read at launch time; never printed, logged or written. With `k8s` it is inlined into the Pod spec on stdin; with `local` it is inherited by the runtime child process. |
| `LIMES_LAUNCHER_KEY_SECRET` | unset | `k8s` only. Name of an existing Secret (data key `provider-key`) whose value the session Pod references with `secretKeyRef`. Takes precedence over `LIMES_PROVIDER_KEY_FILE`; the console then never reads the key. |
| `LIMES_LAUNCHER_HUMAN_PVC` | unset | `k8s` only. A PersistentVolumeClaim shared by the console and the session Pod for the human channel. The console mounts it at `$LIMES_HOME/human` (`/state/human` in the shipped Pod), the launcher creates `<home>/human/<session>` before creating the Pod, and the Pod mounts the claim read-only at `/human` with `subPath: <session>` for the agent. A launch with this set records `human_claim`; `POST /api/sessions/{id}/messages` is allowed for a Pod only while that launch claim still equals this setting and the session is not marked stopped. Unset keeps the Pod's private `emptyDir` channel, and messages to that Pod answer 501 naming this variable. |
| `LIMES_LAUNCHER_NAMESPACE` | the current context's | `k8s` only. Namespace every session Pod operation uses (`kubectl --namespace`). |
| `LIMES_LAUNCHER_PULL_POLICY` | `IfNotPresent` | `k8s` only. The session Pod's `imagePullPolicy`: `Always`, `IfNotPresent` or `Never`. |
| `LIMES_LAUNCHER_CPU_REQUEST` / `_CPU_LIMIT` / `_MEMORY_REQUEST` / `_MEMORY_LIMIT` | `250m` / `2` / `256Mi` / `2Gi` | `k8s` only. Resource requests/limits for a session Pod's **agent** container (the gateway's small fixed pair is in the manifest). |
| `LIMES_LAUNCHER_SKILLS_CONFIGMAP` / `_MCP_CONFIGMAP` | unset | `k8s` only. ConfigMaps mounted read-only at `/skills` / `/mcp` in a session Pod; unset means an empty `emptyDir` (no catalog). |

## Running

Read-only (the default; start/stop answer 501):

```sh
export LIMES_CONSOLE_TOKEN="$(openssl rand -hex 32)"
export LIMES_HOME="$PWD/.limes"
cargo run --release -p limes-console
# limes-console listening on http://127.0.0.1:18991
#   sessions: /path/to/.limes/sessions
#   ui:       build/ui (not built; / says how)
#   auth:     bearer token required for everything except /api/health
#   launcher: none (read-only; POST /api/sessions answers 501)
```

Multi-user deployments pick the identity mode. `header` mode is only allowed on loopback, so
the proxy lives on the same host (or in the same Pod as a sidecar):

```sh
export LIMES_CONSOLE_AUTH=header
export LIMES_CONSOLE_LISTEN=127.0.0.1:18991        # required: a header off loopback is refused
export LIMES_CONSOLE_USER_HEADER=X-Forwarded-User  # default
# export LIMES_CONSOLE_PROXY_SECRET="$(openssl rand -hex 32)"   # optional, but recommended
# export LIMES_CONSOLE_ADMIN_USER=ops                          # optional
cargo run --release -p limes-console
#   auth:     user from the "X-Forwarded-User" header on the loopback listener
```

`jwt` mode verifies HS256 tokens an SSO issuer mints (the console never signs):

```sh
export LIMES_CONSOLE_AUTH=jwt
export LIMES_CONSOLE_JWT_SECRET="$(openssl rand -hex 32)"   # share it with the issuer
export LIMES_CONSOLE_JWT_ISSUER=https://sso.example          # optional, checked when set
export LIMES_CONSOLE_JWT_AUDIENCE=limes-console          # optional, checked when set
```

Quotas and retention are opt-in numbers:

```sh
export LIMES_MAX_SESSIONS_PER_OWNER=4
export LIMES_MAX_SPEND_USD_PER_OWNER=25
export LIMES_AUDIT_FILE=/state/audit/usage.jsonl   # the gateway ledger, when it is not $LIMES_HOME/audit/usage.jsonl
export LIMES_RETENTION_DAYS=30
```

See [docs/multi-user.md](../../docs/multi-user.md) for the mode matrix, the ownership rules, how
each quota is counted, and what the spend quota can and cannot prove.

Starting sessions needs a container runtime and the key file the gateway will receive:

```sh
export LIMES_CONSOLE_TOKEN="$(openssl rand -hex 32)"
export LIMES_HOME="$PWD/.limes"
export LIMES_LAUNCHER=local
export LIMES_LAUNCHER_CMD=podman            # default
export LIMES_LAUNCHER_IMAGE=limes:dev   # default
export LIMES_PROVIDER_KEY_FILE=/run/secrets/limes-provider-key
cargo run --release -p limes-console
#   launcher: local (podman; image limes:dev)
```

Starting sessions on Kubernetes is the same shape, with `kubectl` as the command:

```sh
export LIMES_CONSOLE_TOKEN="$(openssl rand -hex 32)"
export LIMES_HOME="$PWD/.limes"
export LIMES_LAUNCHER=k8s
export LIMES_LAUNCHER_CMD=kubectl                  # default; must be on PATH
export LIMES_LAUNCHER_NAMESPACE=limes
export LIMES_LAUNCHER_KEY_SECRET=limes-credentials   # or LIMES_PROVIDER_KEY_FILE
export LIMES_LAUNCHER_HUMAN_PVC=limes-human          # optional: shared human channel claim
export LIMES_LAUNCHER_IMAGE=limes:dev
cargo run --release -p limes-console
#   launcher: k8s (kubectl; image limes:dev; namespace limes; key from a Secret reference)
```

`deploy/console.yaml` is the in-cluster version: a Deployment with a ServiceAccount whose
Role grants only `create`/`get`/`delete` on Pods in its own namespace, a Service and notes on
building a console image that contains `kubectl`. Its bearer-token Secret is created out of
band, before applying (`deploy/console-secret.example.yaml` is a copyable template, not part
of the manifest, so `kubectl apply` cannot overwrite a live token).

The console runs next to the runtime (or cluster credentials) it drives: `LIMES_LAUNCHER_CMD`
is executed as the console's own user, so the console needs the same access an operator has.
It does not need a runtime socket library, a Kubernetes client library, a daemon, or TLS to
one — only the command.

`LIMES_CONSOLE_LISTEN=127.0.0.1:0` binds a kernel-assigned port and the first stdout line
reports the address actually used (the tests use this).

SIGTERM and Ctrl-C drain in-flight requests before exit. Sessions already started keep
running — stopping them is an explicit `DELETE` (or `podman rm -f`), not a side effect of the
console restarting.

## Starting a session

### The local backend

`LocalLauncher` reproduces the shape of [`deploy/container/run.sh`](../../../deploy/container/run.sh) with
`run -d` instead of `run` + `wait`. One session is two containers that share a network
namespace:

| container | what it is | what it gets |
|---|---|---|
| `limes-<id>` | the agent (`<image> run --session <id> <task>`) | `/work` = a workspace, `/state` = the session record, no credential |
| `limes-<id>-gateway` | the credential sidecar (`--entrypoint /usr/local/bin/limes-llm-gateway`, `--network=container:limes-<id>`) | the provider key, the ledger owner, and — when the deployment configures them — `LIMES_API_BASE` / `LIMES_API_STYLE`; nothing the model can reach |

Both are hardened like `run.sh`: `--userns=keep-id`, all capabilities dropped,
`no-new-privileges`, a read-only root filesystem, `/tmp` as a small tmpfs, and
`--pids-limit=256 --memory=1g --cpus=1`.

The mounts are the part worth reading twice:

- `/work` is the workspace the model writes. When the API does not name one (it cannot —
  a browser must not choose a host path to mount), the launcher creates
  `$LIMES_HOME/workspaces/<id>`.
- `/state` is the agent's `LIMES_HOME`, mounted **read-only** from the console's `$LIMES_HOME`,
  with only `$LIMES_HOME/sessions/<id>` mounted writable on top of it. The agent therefore
  writes exactly the session directory the console reads, and nothing else in `$LIMES_HOME`:
  it can read `launches.jsonl` but cannot forge it, and it cannot rewrite a sibling session.

The id is `{unix-seconds}-{6 lowercase hex}` when the caller does not supply one, and it is
validated with `ids::validate_session_id` in both cases. Container names derive from it, so
`podman ps --filter name=limes-<id>` finds the pair.

### When the runtime binary is busy

Linux refuses to `exec` a file that any process holds open for writing (`ETXTBSY`),
which happens when an operator upgrades `podman` or `kubectl` in place, and which the test suite
reproduces under load (one test writes a fake runtime while another thread's `fork` still holds
the write descriptor). A launch waits it out — six attempts, 10 ms apart — and only then reports
the runtime as unrunnable. `console/tests/launcher.rs` holds the binary open for 35 ms to prove
the wait, and fails if the retry is removed.

### Where the key goes

The key is the gateway's, never the console's and never the agent's:

1. `LIMES_LAUNCHER=local` requires `LIMES_PROVIDER_KEY_FILE`; without the variable the
   console refuses to start. A file that is missing or empty fails the launch before any
   container is started (the error names it, and no half-session is left behind).
2. At launch, `LocalLauncher` reads the file and sets `LIMES_API_KEY` in the **runtime child
   process's environment**. The gateway argv contains `-e LIMES_API_KEY` with no `=value`, so
   podman inherits it — the key is never on a command line, in `ps`, in a log or in
   `launches.jsonl`.
3. The agent's argv is assembled from a separate environment list that has no key, and the
   agent invocation explicitly removes `LIMES_API_KEY` from the runtime's environment too.
4. The runtime child also has `LIMES_CONSOLE_TOKEN` removed: the console's own token is not
   part of what a container runtime needs.

`tests/launcher.rs` asserts all four points with a fake `podman` that records argv and
whether the key was in its environment.

### The launch record

Every successful start appends one JSON line to `$LIMES_HOME/launches.jsonl`:

```json
{"ts":1796971891,"session":"1796971891-a37583","backend":"local","task":"build the e2e artifact","containers":["limes-1796971891-a37583","limes-1796971891-a37583-gateway"],"owner":"alice","model_endpoint":{"api_base":"http://magpie.limes.svc.cluster.local:8080/v1","api_style":"anthropic"}}
```

Both backends share this file; `backend` is `local` or `k8s`, and a Kubernetes record names
the Pod:

```json
{"ts":1796971891,"session":"1796971891-a37583","backend":"k8s","task":"build the e2e artifact","containers":["limes-1796971891-a37583"],"owner":"alice","model_endpoint":{"api_base":"http://magpie.limes.svc.cluster.local:8080/v1","api_style":"anthropic"}}
```

The file is append-only and is the console's answer to "who started this session" (ADR 0006:
evidence is the console's launch records plus the gateway ledger, never a model-writable
file). Its `owner` field (P2-4) is also the **authoritative owner** every API route uses; a
record from before multi-user has no owner field and reads as "no owner" (administrator-only).
`owner` is omitted when the launcher was called with no authenticated caller (a unit test, not
the API). If the append fails, the containers/Pod are removed and the start fails — a running
session with no record is an orphan. `DELETE` requires a record, and the object it removes is
rebuilt from the validated session id and the recorded backend rather than read out of the
file.

`model_endpoint` is the gateway upstream this deployment configured for that launch
(`LIMES_LAUNCHER_API_BASE` / `LIMES_LAUNCHER_API_STYLE`, both `null` inside the object when
the deployment had no override). It is recorded per launch so a later configuration change
does not misreport an older session; URL userinfo (`user:password@host`) is redacted before
recording and no provider key or Secret reference is ever part of it. A record written before
this field existed simply has no `model_endpoint` and still deserializes — the API omits the
endpoint for it rather than falling back to today's configuration.

Two optional fields record the human channel and the session's end:

- `human_claim` is the claim name a Kubernetes launch mounted into `/human` when
  `LIMES_LAUNCHER_HUMAN_PVC` was set. It is omitted for local launches, Kubernetes launches
  without a shared claim, and records written before the field existed.
- `stopped_at` (Unix seconds) is present only on the stop-marked copy appended by a successful
  `DELETE`; a stop never rewrites an earlier line. Both fields are omitted when `None`, and old
  records deserialize with both absent.

Every launch record is the newest line for its session (`read_launch`/`read_launches`); the
stop marker repeats the session/backend/task/containers/owner/model_endpoint/human_claim fields
and sets `stopped_at`.

Two more owner artifacts:

- `<session>/owner` — one line, written once and never overwritten, as a convenience for an
  operator looking at a session directory. **Not** consulted for authorization: the launched
  agent's session directory is writable, `launches.jsonl` is not.
- `LIMES_LEDGER_OWNER` — passed to the session's **gateway** container (`local`: an `-e
  LIMES_LEDGER_OWNER=<owner>` argument; `k8s`: an `env` entry in the Pod's gateway container),
  never to the agent. The gateway's ledger writer records it as the optional `owner` field, so
  the spend quota can attribute cost.

## The Kubernetes backend

`K8sLauncher` implements the same three methods and is selected with `LIMES_LAUNCHER=k8s`.
One session is one **Pod** with the same two containers; the Pod's network namespace is shared
by construction, so the agent reaches the gateway on `127.0.0.1:18990` and has no address of
its own. The manifest is built as JSON with `serde_json` and the shape follows
[`deploy/kubernetes.yaml`](../../deploy/kubernetes.yaml).

### Why `kubectl` and not a client library

The backend is a child process (`LIMES_LAUNCHER_CMD`, default `kubectl`), not a library:

- **The dependency rule.** This crate is pure Rust by design: no TLS stack, no container SDK,
  no socket client, and the musl build has no C dependency. `kube`/`k8s-openapi` would pull a
  large tree in for three subcommands.
- **Operations already solved it.** An operator configures a ServiceAccount, a Role and a
  kubeconfig; `kubectl` uses them, including in-cluster credentials. The console needs no
  second way to authenticate.
- **The cost, stated honestly.** There is no watch stream: `status` polls
  `kubectl get pod -o json`, one process per call, so it is not a low-latency event feed, and
  a caller must poll it. That is acceptable for the console's current `/events?since=N`
  polling UI and is the documented next step for a real dashboard.

`start` runs `kubectl create -f -` and pipes the manifest to its **stdin**. `create` rather
than `apply` is deliberate: Pod names are derived from session ids, and `apply` would adopt
and rewrite a Pod this console did not create. `stop` runs
`kubectl delete pod <name> --grace-period=5`.

### The Pod

| container | command | what it gets |
|---|---|---|
| `agent` | `["/usr/local/bin/limes-entrypoint","run","--session","<id>","<task>"]` | `/work` (workspace), `/state` (session record), `/session` (handshake), `/skills` and `/mcp` read-only; **no credential** |
| `gateway` | `["/usr/local/bin/limes-llm-gateway"]` | `LIMES_API_KEY` from the Secret or inlined at launch, `LIMES_API_BASE`/`LIMES_API_STYLE` when configured, `/audit` for the usage ledger, `/session` for the exit handshake |

Pod-level and per-container hardening: `runAsNonRoot`, `runAsUser: 1000`, `runAsGroup:
1000`, `fsGroup: 1000` (so the uid-1000 containers can write the `emptyDir` volumes),
`allowPrivilegeEscalation: false`, `readOnlyRootFilesystem: true`, `capabilities.drop:
["ALL"]`, `seccompProfile: RuntimeDefault`; `restartPolicy: Never`,
`shareProcessNamespace: false`, `automountServiceAccountToken: false`. The workspace, the
state, `/tmp`, the handshake dir and the audit ledger are separate volumes: `emptyDir` by
default, or a `persistentVolumeClaim` when the operator configures `LIMES_LAUNCHER_STATE_PVC` /
`LIMES_LAUNCHER_AUDIT_PVC`. `/skills` and `/mcp` come from ConfigMaps when
`LIMES_LAUNCHER_SKILLS_CONFIGMAP` / `LIMES_LAUNCHER_MCP_CONFIGMAP` are set, else empty ones.
Image pull policy and the agent's requests/limits are configuration
(`LIMES_LAUNCHER_PULL_POLICY`, `LIMES_LAUNCHER_*_REQUEST|LIMIT`).

The human channel is the exception that makes a Pod reachable from the console. Without
`LIMES_LAUNCHER_HUMAN_PVC` it is a private `emptyDir` mounted read-only at `/human` (no
`subPath`). With it, the launcher creates `<home>/human/<session>` before creating the Pod,
the Pod's `human` volume is a `persistentVolumeClaim`, and the agent mounts it **read-only**
at `/human` with `subPath: <session>`; the console mounts the same claim at
`$LIMES_HOME/human`, so `POST /api/sessions/{id}/messages` appends to
`<home>/human/<session>/inbox.jsonl` and the Pod reads that file. The launch fails clearly,
before `kubectl create`, if that directory cannot be created. The mount is never writable:
the agent can only read a person's words.

The backend sets `command` explicitly: the image's own entrypoint,
`/usr/local/bin/limes-entrypoint`, followed by `run --session <id> <task>`. That is the same
argv `deploy/kubernetes.yaml` passes as `args`, named in the manifest so the Pod spec is
self-contained, and there is no shell in between. The entrypoint matters for the handshake:
it waits for the gateway's port before running `limes`, and — because the agent container sets
`LIMES_DONE_FILE=/session/agent.done` — it writes that file when the session ends. The
gateway's `LIMES_GATEWAY_EXIT_FILE` is the same path, so the sidecar leaves with the agent and
a one-shot Pod reaches `Succeeded`/`Failed` instead of keeping a finished session's gateway
alive until deletion. The entrypoint is a trusted constant in `src/launcher.rs`, not
configuration.

The gateway's upstream endpoint is configuration too: `LIMES_LAUNCHER_API_BASE` and
`LIMES_LAUNCHER_API_STYLE` are copied into the **gateway** container's `env` as
`LIMES_API_BASE` / `LIMES_API_STYLE` (both backends, never the agent). Unset means the entry
is absent and the image's gateway default applies.

### Where the key goes

Two modes, in priority order:

1. **A Secret reference (recommended).** `LIMES_LAUNCHER_KEY_SECRET` names an existing
   Secret with data key `provider-key`. The Pod spec gets
   `env: [{name: LIMES_API_KEY, valueFrom: {secretKeyRef: {...}}}]`; the console never reads
   the key, never has it in memory, and the kubelet delivers it to the gateway container only.
   The console's Role needs no access to Secrets.
2. **The key file, inlined at launch.** With `LIMES_PROVIDER_KEY_FILE` (and no Secret name),
   the console reads the file at launch time, puts the value in the **gateway container's
   `env`** of the Pod spec, and sends the spec on `kubectl`'s stdin. The console writes no
   Secret and no temp file, so it creates no artifact of its own; because the Pod object is
   what the API server stores, the value lives in that Pod object for exactly the Pod's
   lifetime (deleting the Pod removes it) — unlike `kubectl create secret`, which leaves a
   separate long-lived Secret behind. Avoid creating the Secret from the command line if you
   care about shell history and on-disk kubeconfigs; the Secret-reference mode is better
   whenever one already exists.

Either way the agent container's `env` has no key variable, and `tests/launcher.rs` asserts
that from the actual manifest `kubectl` received.

### Names, labels, and not deleting someone else's Pod

- Pod name: `limes-<session>`. A session id only has to be one path component, so the
  name is lowercased and every non-DNS character becomes `-`; an over-long id keeps a prefix
  plus a stable 8-hex hash of the full id (never a bare truncation, which could collide).
  Names are always rebuilt from the id, so a stop can only address a Pod this scheme named.
- Labels on every Pod: `app.kubernetes.io/name=limes`, `limes/managed-by=console`,
  `limes/session=<id>` (same DNS-safe form).
- `status` and `stop` both `get` the Pod first and refuse unless **all three labels match the
  session**. A Pod created by another controller is refused and never touched; the tests
  cover that for both methods.
- `create`, never `apply`: a name collision is an error instead of an adoption.

This label check is defense in depth, not a security boundary — anyone allowed to create
Pods in the namespace can forge labels. What it prevents is the realistic accident: a console
bug, a stale record or a mistyped namespace deleting a Pod some other controller owns.

### Status mapping

`status` reads `kubectl get pod <name> -o json` and maps phase to the console's vocabulary:

| Pod phase | `SessionStatus` | why |
|---|---|---|
| `Running` | `Running` | the session is alive |
| `Pending` | `Running` | accepted, not finished (the image may still be pulling); mapping it to `Unknown` would make every fresh session look unknown |
| `Succeeded` | `Exited { code }` | the agent container's terminated exit code, `0` if the API server reported none |
| `Failed` | `Exited { code }` | the agent container's terminated exit code, `1` if none |
| anything else | `Unknown` | never guess |
| Pod not found | `Unknown` | there is nothing left to report |
| `kubectl` cannot run/answer | `Unknown` | the backend cannot answer; it does not invent a state |

`status` is also where the ownership labels are enforced, so a foreign Pod is an error, not a
status. The API uses it for list rows that have a launch record but no `meta.json` yet (the
`launching`/`failed`/`exited`/`unknown` status) and for `DELETE`, while the detail endpoint's
`running` field is still the host's lock, not a Pod phase.

### Failure diagnostics

When a launch fails before the host writes `meta.json` the session stays visible: `GET
/api/sessions` includes its launch record, and `GET /api/sessions/{id}` returns the launch
record's task, zero counters and, for a Kubernetes Pod, a `diagnostics` object. The backend
method is `Launcher::diagnose`:

- **Kubernetes** reads the Pod back and applies the same three-label ownership check as
  `status`/`stop` before trusting anything in it. A Pod is a failure when its phase is
  `Failed`, or an `agent`/`gateway` container is waiting for a reason other than
  `ContainerCreating`/`PodInitializing`, or is terminated with a non-zero exit code or a
  reason other than `Completed`/`Succeeded`. The response carries the Pod `phase`, per-container
  `state`/`reason`/`exit_code`/`message` for `agent` and `gateway`, and at most the newest 10
  Pod events (`type`/`reason`/`message`). The events query is scoped to the Pod with a field
  selector and bounded in time by kubectl's `--request-timeout` plus an outer timeout, and in
  output by that 10-event cap; each message is truncated to 2,000 bytes. Only `status` fields
  and events are copied — never the Pod spec, container `env`, a Secret reference or a provider
  key.
- **Local** returns only a non-zero container exit code (phase/containers/events empty).
- **Noop / any other backend** returns no diagnostics (the trait default).

Diagnostics are best-effort snapshots: a missing Pod, a Pod without the console's labels, or a
`kubectl` that cannot run/answer yields no diagnostics and never a 500, and an events-query
failure keeps whatever Pod/container evidence was already read. Diagnostics are never derived
from `meta.json` or any other model-writable file. There is no log streaming or stored event
history; see "Deliberately not here yet" and [docs/limitations.md](../../docs/limitations.md).

### The Kubernetes key is the gateway's only

`tests/launcher.rs` drives the whole backend through a fake `kubectl` shell script that
records every argv, every stdin and whether the key was in its environment. The assertions
are: the manifest has exactly two containers; the agent's `env` has no key under either mode;
the gateway has the inline value or the `secretKeyRef`; both security contexts are complete;
the labels are exact; `stop` deletes only after the label check; and no `kubectl` invocation
ever carries the key on argv or in its environment.


## API

All endpoints are under `/api` and return JSON. Every one requires a valid identity — a
bearer token in `token`/`jwt` mode, the proxy's user header in `header` mode — except
`GET /api/health`. Errors have one shape: `{"error": "..."}` with 400 (bad input), 401
(missing/invalid identity), **403** (not an administrator; spend quota reached), 404 (no such
session **or a session the caller may not see**), 409 (session quota, an existing session id,
a stop of a session this console did not start, or a soft stop with no live host to signal),
413 (message/task too long), 500 (the filesystem, the container runtime or `kubectl` refused)
or 501 (the deployment has no launcher). An unknown path under `/api` is a JSON `{"error": "no such endpoint"}` 404 — after
authentication, so paths cannot be enumerated without an identity.

**Visibility.** A regular user sees and can act on exactly the sessions they own; another
user's session and a session with no owner both answer 404 with the same body as a nonexistent
id (no existence oracle). An administrator sees every session. See
[docs/multi-user.md](../../docs/multi-user.md).

### `GET /api/health` — public

```json
{"ok": true}
```

### `GET /api/sessions`

The sessions the caller may see, newest first. A row is exactly these six fields. The rows are
the sessions with a `meta.json` (`limes_session::Session::list`) **plus** any launch record in
`launches.jsonl` whose session has no `meta.json` yet — a session that is still starting or
whose Pod failed before the host wrote its record is therefore visible and selectable, not
silently absent. An unreadable root is `[]`, not an error.

```json
[
  {"session": "s1765400000-1234", "status": "running", "turns": 3, "cost_usd": 0.25, "task": "tidy the build", "owner": "alice"},
  {"session": "bench", "status": "done", "turns": 7, "cost_usd": 0.5, "task": "benchmark it", "owner": null},
  {"session": "1796971891-a37583", "status": "failed", "turns": 0, "cost_usd": 0.0, "task": "build the e2e artifact", "owner": "alice"}
]
```

`owner` is the launch record's owner, or `null` when there is none (a CLI session: visible to
administrators only). A regular user's list contains only their own sessions; a launch record
for another owner or with no owner is filtered by the same `may_see` rule as a `meta.json`
session. For a session with `meta.json`, `status` is what `meta.json` claims **except** that a
`meta.status` of `running` whose host lock is not held is reported as `stopped` (the stale
status is derived in the response, `meta.json` is never rewritten); terminal statuses such as
`done` and `failed` are left unchanged. For a launch-only row, a launcher failure still shows
as `failed` (including a `Pending` Pod with a failing container) or a non-zero exit; with no
failure and a stop marker on the launch record it is `stopped`; otherwise it is
launcher-derived: `launching` while the runtime/Pod reports running, `failed` when the
launcher sees a failure, `exited` for a clean exit, `unknown` when the backend cannot answer.
Such a row takes its `task`, `owner` and start time from the launch record and has zero
turns/cost. `running` on the detail endpoint is the honest host-lock signal, not a Pod phase.

### `POST /api/sessions`

Start a session through the configured launcher. Body:

```json
{"task": "build the release artifact", "session": "nightly-1a2b3c", "model": "gpt-4o-mini"}
```

Only `task` is required; `session` and `model` are optional. A supplied `session` must pass
the same id rules as a URL id and is used verbatim; otherwise the launcher generates
`{unix-seconds}-{6 hex}`. The workspace is not caller-controlled — the launcher uses
`$LIMES_HOME/workspaces/<id>` (a browser naming a host path would mount the operator's
filesystem into a container the model can write).

201 returns the handle the other endpoints and `DELETE` use:

```json
{
  "session": "1796971891-a37583",
  "backend": "local",
  "containers": ["limes-1796971891-a37583", "limes-1796971891-a37583-gateway"]
}
```

The `backend` field is `local` or `k8s`; for `k8s`, `containers` holds the one Pod name
(`limes-<id>`). A blank task, a malformed body or an invalid id is a 400 and starts
nothing. A deployment with no launcher (`LIMES_LAUNCHER=none`) is a 501 with an explicit
message. A runtime (or `kubectl`) that refuses to start is a 500 with its stderr; half a
session is cleaned up before the error is returned, and a failed Kubernetes launch is never
recorded.

The caller becomes the session's owner (recorded in `launches.jsonl`, `<session>/owner`, and
passed to the gateway as `LIMES_LEDGER_OWNER`). Two quotas can refuse the start before
anything runs:

- **409** — `LIMES_MAX_SESSIONS_PER_OWNER` reached. The message names the owner, the number of
  active sessions, the limit and the variable. "Active" is what the backend reports as
  running; a session it cannot describe counts as active.
- **403** — `LIMES_MAX_SPEND_USD_PER_OWNER` reached, read from the gateway's ledger. The
  message names the spend it read, the limit and the file; ledger lines without an `owner`
  field are not counted.

An explicitly supplied `session` id is never reused or adopted: an existing launch record,
`meta.json` or owner file is a 409 for its owner and a 404 for anyone else.

### `DELETE /api/sessions/{id}`

Stop a session **this console started**. Ownership comes first: a session belonging to
another user is a 404 (indistinguishable from a nonexistent id) and the caller's own session
proceeds. "Started by this console" is then answered by the console's own `launches.jsonl`, so
a session started by hand with `deploy/container/run.sh` (or by another console) is a 409 for an
administrator — the console has no handle it can honestly stop. For `local`, containers are
removed with `<runtime> rm -f <agent> <gateway>`; for `k8s`, the Pod is deleted only after its
ownership labels are verified. The names are rebuilt from the validated id and the recorded
backend, never read out of the record.

```json
{"ok": true, "session": "1796971891-a37583", "backend": "local",
 "stopped": ["limes-1796971891-a37583", "limes-1796971891-a37583-gateway"]}
```

This removes the containers/Pod; it does not delete the session directory (or the Pod's own
volumes) or the launch record — the record of what happened stays. On success the console
appends a stop-marked copy of the newest launch record (`stopped_at` set to now, same
session/backend/task/containers/owner/model_endpoint/human_claim) through `src/launcher.rs`, so
only that module writes `launches.jsonl`; the response shape is unchanged. If the append fails
the console logs a warning and still returns 200 because the runtime was already stopped — the
released lock and the status/capability rules then derive stopped. A terminal `meta.status`
(`done`/`failed`) is never overwritten by a stop marker; a stale `running` meta or a
launch-only record without a failure reports `stopped`. `POST /api/sessions/{id}/stop` is the
softer action that asks the running agent to stop its current command.

### `GET /api/sessions/{id}`

`meta.json` plus the model's summary, whether the host holds the lock right now, the launch
record's effective model endpoint, the session's backend and capability contract, and — for a
failed console launch — the launcher's diagnostics. Missing `meta.json` fields take the session
crate's defaults rather than failing, so a half-written session still answers. A
console-launched session whose host has not written `meta.json` yet still answers (not a 404):
`task`/`started`/`owner` come from the launch record, turns/tokens/cost are zero and `summary`
is `null`. Unknown and invisible ids keep the indistinguishable 404.

```json
{
  "session": "demo", "task": "tidy the build", "status": "done", "turns": 5,
  "in_tokens": 100, "out_tokens": 20, "cached_tokens": 7, "cost_usd": 0.125,
  "started": "epoch:200", "finished": "epoch:300", "summary": "all clean",
  "running": false, "owner": "alice",
  "backend": "local",
  "capabilities": {"send_message": true, "stop_command": false, "stop_session": true},
  "harness": "minimal", "component_sha256": "bdf3545a…",
  "subtasks": [
    {"id": 1, "kind": "agent", "harness": "plan", "at": "agents/agent-1",
     "state": "done", "output": "planned it"},
    {"id": 2, "kind": "shell", "harness": null, "at": "log/tasks/2.out",
     "state": "done", "output": "log/tasks/2.out"}
  ],
  "model_endpoint": {
    "api_base": "http://magpie.limes.svc.cluster.local:8080/v1",
    "api_style": "anthropic"
  }
}
```

A failed Kubernetes launch adds the diagnostics block:

```json
{
  "session": "1796971891-a37583", "task": "build the e2e artifact", "status": "failed",
  "turns": 0, "in_tokens": 0, "out_tokens": 0, "cached_tokens": 0, "cost_usd": 0.0,
  "started": "epoch:1796971891", "finished": null, "summary": null,
  "running": false, "owner": "alice",
  "backend": "k8s",
  "capabilities": {"send_message": false, "stop_command": false, "stop_session": true},
  "harness": null, "component_sha256": null, "subtasks": [],
  "model_endpoint": {
    "api_base": "http://magpie.limes.svc.cluster.local:8080/v1",
    "api_style": "anthropic"
  },
  "diagnostics": {
    "phase": "Failed", "exit_code": null,
    "containers": [
      {"name": "agent", "state": "terminated", "reason": "Error", "exit_code": 1,
       "message": "agent command failed"},
      {"name": "gateway", "state": "waiting", "reason": "CrashLoopBackOff", "exit_code": null,
       "message": "back-off restarting failed container"}
    ],
    "events": [
      {"type": "Warning", "reason": "Failed", "message": "agent container exited with error"}
    ]
  }
}
```

`owner` is `null` for a session with no launch record (administrator-only; a regular user
gets a 404 first).

`backend` is the backend recorded when this console launched the session (`local` or `k8s`),
or `null` when this console did not launch it (a CLI session, another console's session).
`capabilities` is always present and tells the UI which actions the fixed contract currently
allows:

- `send_message` — `true` for the local/CLI file channel (unchanged); for a `k8s` session
  `true` only when the launch record's `human_claim` is `Some` and equals this console's
  current `LIMES_LAUNCHER_HUMAN_PVC`, and the session is not marked stopped. A stopped
  Kubernetes session, an old record without `human_claim`, a mismatched claim and an unset
  console setting all make it `false`.
- `stop_command` — `true` only when `backend` is not `k8s`, the host's lock says the session
  is running (`running == true`) and a local session directory exists; `false` otherwise
  (notably always `false` for `k8s`).
- `stop_session` — `true` only when a launch record exists, this console's configured
  launcher backend is not `none`, and the record is not marked stopped. `false` for CLI,
  foreign and stopped sessions.

`status` follows the derived rule described under `GET /api/sessions`: a stale `meta.json`
`running` with no held lock becomes `stopped` without rewriting meta, terminal statuses stay
as recorded, and a launch-only record with no failure and a stop marker becomes `stopped`
while failure diagnostics still win. The stop marker never hides `done`/`failed`.

`model_endpoint` is the deployment's configured gateway upstream for a console-launched
session (`LIMES_LAUNCHER_API_BASE` / `LIMES_LAUNCHER_API_STYLE`), read from that session's
launch record rather than current configuration, so changing the launcher's endpoint later
does not rewrite older sessions. `api_base`/`api_style` are `null` when the deployment had no
override for that launch; URL userinfo is redacted and no key or Secret reference is included.
The field is omitted for a CLI session and for a launch record written before it existed. The
UI renders it as a compact `model: <base> (<style>)` line.

`diagnostics` is omitted unless the launcher sees a failure. Its shape and bounds are described
under "Failure diagnostics" above: `phase`, per-container `state`/`reason`/`exit_code`/`message`
for `agent` and `gateway`, and at most 10 recent Pod `events` (`type`/`reason`/`message`). It is
never a copy of the Pod spec/env, never a Secret reference, and never derived from
`meta.json` or the transcript. If `kubectl` fails, the Pod is gone/foreign, or a local
container's runtime cannot answer, the field is absent and the response is still 200.

`harness` and `component_sha256` are what the host recorded about the loop that ran the
session: the name and the digest of the component bytes. They are **recorded, not pinned** —
the API shows what ran, it does not vouch for it. `subtasks` is the session's append-only task
ledger (`log/tasks/index.jsonl`) merged by id: one row per background task, and for a delegated
`agent` task the harness the model chose. A `shell` task has `harness: null` because it has no
loop of its own. Older records answer `null` for both fields and an empty `subtasks` list.

### `GET /api/sessions/{id}/events?since=N`

The merged timeline: transcript events in transcript order, then the task ledger in ledger
order. `seq` is absolute and 0-based, so paging composes. `since` is the last `seq` already
seen (events with a greater `seq` are returned); a missing or empty `since` means everything,
and a malformed one is a 400. `kind` is one of `system`, `model`, `tool`, `human`, `status`,
`task`, `done`, `unknown`. Read-only. A visible launch-only session with no local session
directory (a Kubernetes Pod whose record lives in the Pod) answers an empty array rather than
a 404: there is simply no local timeline to page yet.

```json
[
  {"seq": 0, "kind": "system", "detail": "you are an agent"},
  {"seq": 4, "kind": "human", "detail": "use make -j4"},
  {"seq": 6, "kind": "task", "detail": "shell task 1 started"},
  {"seq": 7, "kind": "done", "detail": "shell task 1 done (exit 0)", "at": "epoch:1796842565"}
]
```

`at` appears only when the source recorded a time (`epoch:<secs>`); today the transcript does
not and the ledger only sometimes does.

### `POST /api/sessions/{id}/messages`

Body `{"text": "..."}`. Appends one line to the session's human channel through
`limes_session::send_human`, creating the directory if needed. That function picks the channel
for every door: `LIMES_HUMAN_DIR` when the deployment moved it, else `<home>/human/<id>/` when a
launcher created it, else `<session>/human/`. It rejected one class of bug: the console wrote
one place and the terminal wrote another, so a message to a launched session vanished. That is
the console → agent direction by design: the agent may only read the inbox. A blank `text`, an
embedded newline, a body over 64 KiB or malformed JSON is a 400/413 and writes nothing.

For a `local` or CLI session the file channel is unchanged. For a `k8s` session the Pod's
`/human` is a separate volume, so the console may write the inbox only through a shared claim:
the request is allowed only when the launch record's `human_claim` is `Some` and equals this
console's current `LIMES_LAUNCHER_HUMAN_PVC`, and the session is not marked stopped. An allowed
Pod message writes `<home>/human/<id>/inbox.jsonl` through the same `send_human` path — the
directory the console mounts at `/state/human` and the Pod mounts read-only with
`subPath: <session>`. A stopped Pod session answers **409** explaining it is stopped. A Pod with
no `human_claim`, a mismatched claim (including the console's setting changed or unset), or an
old record answers **501**, naming `LIMES_LAUNCHER_HUMAN_PVC` and why the channel is not
reachable; nothing is written on the wrong host.

```json
{"ok": true}
```

### `POST /api/sessions/{id}/stop`

Reads `<session>/host.pid` and sends SIGUSR1 to that process: the host stops the command
running now and returns exit 130 to the model, so the run continues. It does not kill a
session or a container. `{"ok": true}` means the signal was **delivered**; a missing,
malformed or stale pid file is a 409 naming the problem. There is no stop file any more — a
model's command can write files in its session directory, so a writable `stop` could forge the
person's brake. The host and the console must share a PID namespace for this to work (they do
in the shipped deployments); a Kubernetes Pod does not, so soft stop is a **501** there and
`DELETE /api/sessions/{id}` is the stop. The detail capability `stop_command` mirrors this
rule: it is `true` only for a non-`k8s` session whose host lock is held and whose local
session directory exists, and always `false` for `k8s`.

### `GET /api/retention` and `POST /api/retention/prune` — administrators only

The retention sweep, exposed. A regular user gets a 403. `GET` reports what the next sweep
would remove without removing it:

```json
{
  "days": 30, "enabled": true, "cutoff": 1794384000, "root": "/state/ephemeral",
  "candidates": [
    {"session": "1793000000-a1b2c3", "path": "ephemeral/1793000000-a1b2c3",
     "last_modified": 1793000000, "age_days": 61, "bytes": 1048576}
  ]
}
```

`POST` runs the same sweep now and reports what it did:

```json
{"days": 30, "cutoff": 1794384000, "removed": ["1793000000-a1b2c3"],
 "bytes_freed": 1048576, "errors": []}
```

Only `$LIMES_HOME/ephemeral/<session>` entries are removed. `sessions/` is never in scope. With
`LIMES_RETENTION_DAYS=0` the sweep is disabled: `GET` returns no candidates and `POST` removes
nothing.

### Static UI

`GET /` serves `$LIMES_UI_DIST/index.html` (default `build/ui`), and any other path serves the
matching file from that directory. With no build present, `GET /` returns 200 with one line
saying how to build it (`make ui`) and every other asset path is a 404. Static files sit
behind the same bearer token as the API.

One integration detail today: `make ui` writes the compiled module to `build/ui/app.js`, while
the page that loads it is `ui/site/index.html` (and `ui/site/app.js`). So the service can be
pointed at either — `LIMES_UI_DIST=ui/site` serves the working pair today, and
`LIMES_UI_DIST=build/ui` (the default) will serve the page once the UI build copies
`index.html` next to `app.js`. The console does not guess: a missing `index.html` is a 404
with the file name in it.

## Building and testing

The five crates share one Cargo workspace, so the console builds into the repository's
`target/` next to the host's: dependencies compile once and a debug binary is always at
`target/debug/<name>`. The release profile carries LTO and `codegen-units = 1`, so a
one-line change costs a ~40 s relink — which is why the inner loop is `cargo check`:

```sh
make console-check   # type-check only, sub-second once warm
make console-dev     # a debug binary, when one is needed by hand
make console-test    # 144 tests: unit, HTTP, launcher, multi-user, security, startup
make console         # the release build that ships
```

`tests/launcher.rs` drives both real backends through fakes: `LocalLauncher` gets a shell
script on `LIMES_LAUNCHER_CMD` that records every argv and whether the gateway key was in its
environment and answers `run`/`rm`/`inspect`; `K8sLauncher` gets a fake `kubectl` that records
every argv and every stdin and answers `create`/`get`/`delete` from marker files, plus `get
events` for the bounded diagnostics query. No container runtime and no cluster are needed to
run the suite, and the tests prove the argv shape, the Pod manifest, the key isolation, the
label check, the phase mapping, the launch record, launch-only visibility and ownership, the
per-launch model endpoint, the backend/capability contract (local/CLI/k8s), the shared-claim
Kubernetes human channel and its refusal rules, stop markers and derived stopped status, and
that failed-Pod diagnostics carry kubelet evidence without the Pod spec/env/key.

`tests/multiuser.rs` drives the real router with the three identity modes, the same fake
runtime and a real fixture home: ownership (another user's session is a 404 with the same body
as a nonexistent id), the two quotas, the owner propagation into the gateway argv/Pod `env`,
the console audit trail, and a retention sweep over a 60-day-old `ephemeral/` copy. It signs
its own HS256 tokens with the public building blocks in `src/jwt.rs` (`base64url_encode`,
`hmac_sha256`), so no JOSE crate is needed anywhere.

The static Linux build (what a container image would copy):

```sh
make console-musl
# target/x86_64-unknown-linux-musl/release/limes-console
# (~1.2 MB, statically linked)
```

`make console-musl` does the same. The dependency tree is pure Rust (axum → hyper/tower/
matchit, tokio, serde), so nothing needs OpenSSL, OpenSSL headers or a C library beyond the
linker.

## Dependencies and why

- **axum 0.8 + tokio** — the server itself. axum's router, extractors and middleware give a
  small, typed surface (including the catch-all route and the `from_fn_with_state` auth
  layer) without a framework's config system. Both cross-compile to musl with no C
  dependencies, which a TLS-based stack would not. tokio's `process` feature is enabled for
  exactly one thing: the launcher executes the operator's container runtime or `kubectl` as a
  child process. `io-util` is enabled for exactly one write: the Kubernetes backend pipes the
  Pod manifest to `kubectl`'s stdin. There is no container SDK, no Kubernetes client library,
  no runtime socket client and no new crate.
- **limes-session (path)** — the shared session reader. Depending on it, rather than parsing
  again, is the point: the console and the host's terminal commands cannot drift. No UI or
  runtime dependency comes with it.
- **serde / serde_json** — request bodies and JSON responses, the launch record, the console
  audit and the JWT claims.
- **sha2** — SHA-256 for HS256 verification in `src/jwt.rs`. It is the same pure-Rust
  RustCrypto crate `host/` and `audit/` already use, so it adds no C dependency and the musl
  build stays static. HMAC (RFC 2104) and base64url are twenty lines on top of it, which is
  why there is no `hmac`, `jsonwebtoken` or other JOSE crate.
- **anyhow** — startup errors with the instructions attached.
- **No test dependencies.** The tests speak HTTP/1.1 over `std::net::TcpStream` by hand,
  because a high-level client normalizes `..` and `%2f` — exactly the bytes the traversal
  tests must deliver unchanged — and because an HTTP client would be the only test-only
  dependency in the crate. The launcher tests use a shell script as the runtime and the tokio
  the crate already depends on.

## Deliberately not here yet

- **A watch stream for Kubernetes.** `status` and failure diagnostics poll `kubectl get pod -o
  json` on demand; there is no watch stream and no Pod-phase field for a session that already
  has `meta.json`. `kubectl get --watch` would give a much better dashboard, and a long-running
  process or an in-cluster informer is the next step if latency matters. The command-based
  backend was chosen for its dependency cost; that is the price paid here.
- **Failure diagnostics are one bounded snapshot, not logs.** A failed launch shows the Pod
  phase, the current `agent`/`gateway` container states and at most the newest 10 events at
  request time. Container logs (`kubectl logs`), previous-container logs from earlier restarts
  and a stored event history are not collected or streamed; a later request may see fewer
  events as the cluster expires them, and if `kubectl` cannot answer there is no diagnostics
  block at all. It is enough to answer "why did this launch fail" for common startup errors,
  not a log viewer.
- **Soft-stopping a Kubernetes command, and messages without a shared claim.** A Pod's host
  process lives in the Pod's own PID namespace, so the console cannot signal it from here:
  `POST /api/sessions/{id}/stop` answers **501** for a Pod and `DELETE /api/sessions/{id}` is
  the session stop. The human channel **is** reachable when `LIMES_LAUNCHER_HUMAN_PVC` names a
  claim shared by the console (`/state/human`) and the Pod (`/human` with `subPath: <session>`);
  without that claim — or when the console's configured claim differs from the launch record's
  `human_claim`, or once the session is marked stopped — `POST /api/sessions/{id}/messages`
  answers **501** (or **409** when stopped) rather than writing on the wrong host. A Pod
  launched before the claim existed has no `human_claim` and cannot gain one retroactively;
  changing the console's claim does not retarget an existing Pod. Soft stop still needs a pid
  the console can reach (a shared PID namespace, or an API-mediated signal).
- **The record, the ledger and the human channel need a claim to outlive the Pod.**
  `LIMES_LAUNCHER_STATE_PVC`, `LIMES_LAUNCHER_AUDIT_PVC` and `LIMES_LAUNCHER_HUMAN_PVC` switch
  `/state`, `/audit` and `/human` from `emptyDir` to a `persistentVolumeClaim`; without them
  the session record dies with the Pod, the "authoritative" usage ledger dies with the session
  it describes, and the console has no channel it can write into. The defaults stay `emptyDir`
  because a cluster may have no default StorageClass, and a manifest that fails to schedule is
  worse than one that keeps nothing.
- **Kubernetes network isolation and tenancy.** Session Pods share a flat cluster network:
  there is no `NetworkPolicy` restricting egress, no Multus/secondary network and no per-user
  namespace in the shipped manifests. `deploy/console.yaml` gives the console the minimum
  RBAC it needs (pods: create/get/delete in one namespace) but the sessions are not yet
  isolated from each other or from the cluster's other workloads.
- **Cost attribution per Kubernetes session.** The gateway's `usage.jsonl` is per Pod and its
  `emptyDir` disappears with the Pod, so the authoritative spend record is lost when a session
  ends unless the operator ships it elsewhere. A PVC for `/audit`, or a collector that reads
  each Pod's ledger before deletion, is needed before spend can be charged back.
- **A workspace picker.** The API does not accept a host path: the launcher uses
  `$LIMES_HOME/workspaces/<id>` unless a caller of the library names one. A path from HTTP
  would turn the API into a way to mount the operator's filesystem into a container, so a real
  picker needs an allow-list decision, not a parameter. When a path *is* named by an embedding
  caller it is mounted **read-only as a seed** and the session works on a copy (`LIMES_EPHEMERAL`).
- **Runtime multi-tenancy.** The console now has identities, ownership, quotas and retention
  (P2-4), but it does not partition the runtime: a locally launched agent still mounts
  `$LIMES_HOME` read-only and can *read* its siblings' record directories (not write them),
  and Kubernetes session Pods still share a flat cluster network with no per-user namespace
  or `NetworkPolicy`. Per-user isolation is a runtime/platform concern that this phase did
  not decide. See [docs/multi-user.md](../../docs/multi-user.md), "Not here yet".
- **RS256 and key rotation.** `jwt` mode verifies one HS256 secret: no JWKS, no `kid`, no
  rotation. Rotating invalidates every live token; RS256 is a documented future step, not a
  half-built verifier.
- **Per-user storage and cluster quotas.** Retention is time-based, not per-owner; the console
  quotas are console-level guardrails, not Kubernetes `ResourceQuota`s.
- **TLS.** The console is built to listen on loopback or behind a proxy. A public listener is
  a warning, not a supported deployment.
- **A browser token bootstrap.** Because every route but the health probe requires the bearer
  header, a browser cannot load `index.html` unauthenticated. That is intentional for now;
  the luna UI's fetch wiring (P1-5) needs a deliberate decision about how the page gets the
  token (same-origin proxy, a short-lived cookie exchanged for a token, or query-token
  bootstrap restricted to `/` and assets). Nothing weaker is worth guessing at here.
- **Streaming / SSE.** `/events?since=N` is polling. A long-poll or SSE endpoint would be a
  small, additive change once the UI's loop is real.
- **Caching the timeline.** `/events` re-parses the transcript and ledger per request
  (`TimelineCache` exists in the session crate but is not wired in, because the console is
  stateless across requests). Fine for a polling UI on small sessions; revisit when a
  transcript is large and polled often. File reads are synchronous inside handlers for the
  same reason: the files are small and the code is easier to audit; moving them to
  `spawn_blocking` is the next step if latency ever shows.
