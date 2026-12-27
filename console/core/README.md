# console/core

The framework-free, **filesystem-free** core of the MoonBit console: startup configuration,
session-id validation, single-person bearer-token authentication, the console's own audit
trail port (25 actions; the SQLite `console_audit` rows are written by the sink
`console/server` installs), provider/MCP control over core records and the console secret
store, the catalog shape/enable rule/rewrite set, the pure per-owner spend summation and the
secret-id shape.

It has no MoonBack dependency, no socket code, **no `console/db` import and no filesystem I/O
in production** (ADR 0037): `@fs` is a test-only import. Core keeps policy, validation and
records behind three composition-installed ports: `ConsoleAuditSink`, `McpCatalogSink` (the
`<home>/mcp` catalogs) and `SecretReadPort` (the secret store's read/health side). The server
maps `console/repo` records onto core `ProviderRecord`/`McpServerRecord`/`ActiveToolRecord`
values; `console/server` maps HTTP requests onto these functions and installs the
repository-backed audit sink (`repo.audit_sink()`) plus the durable catalog sink and secret
read port; `console/durable` owns the file adapters (retention, usage-ledger read, MCP
catalogs, the full secret store read/write/delete/health and the tool artifact store) and
imports no core; `console/launcher` and `console/src`
consume the configuration. The port
follows the earlier Rust console's rules and error text, with the intentional differences
listed under "Differences from Rust".

The console is single-person: one shared bearer token (`LIMES_CONSOLE_TOKEN`) authenticates
every `/api/*` request except the public `/api/health` probe and the page shell, and
`LIMES_PERSON_LABEL` (default `person`; `LIMES_CONSOLE_TOKEN_USER` is removed) labels that
person on owner and audit fields. There are no per-user identities, roles, alternate
authentication modes or JWT/SSO support. Owner fields are attribution, not access control.

The one non-negotiable rule lives in config: **no token, no process**. `console/core` itself
names no secret value; `provider.mbt`/`mcp.mbt` resolve a `credential_ref` through the
composition-installed `SecretReadPort` (the file read is `console/durable/secrets.mbt`) only
to build an internal lease, and config parses the secret-store path
(`LIMES_CONSOLE_SECRETS_DIR`), the toolhost settings and (K8s/legacy only) the *path* of a
gateway key file / the *name* of a K8s Secret (`LauncherSettings.provider_key_file` /
`key_secret`).

## Build and test

    moon test --target native --deny-warn console/core
    moon check --target native --deny-warn console/core

Tests are black-box (`*_test.mbt`) and entirely offline: config defaults/refusals for every
`LIMES_*` variable (including the removed auth variables being ignored), id traversal rules,
the shared-token identity and user-name rules, public paths and 401s, audit behaviour with an
in-memory sink and the no-sink path (the SQLite rows are covered by
`console/server/audit_sink_wbtest.mbt` and `console/db` tests), the pure quota summation,
secret-id shape validation and the `SecretReadPort` (fake-port delegation and missing-port
behaviour), and the `McpCatalogSink` port (an in-memory sink plus no-sink failure). Core tests
may use the test-only `@fs` import to build small fixtures; the file-backed retention,
usage-ledger, catalog, secret-store and tool-artifact tests live in `console/durable`. The
layer gate checks that production core stays filesystem-free.

## Public API

Every name below is exported by `limes/console/core`; the checked-in
`pkg.generated.mbti` is the authoritative signature list. Enums derive `Eq` and `Debug`;
settings structs have mutable public fields and `Show` implementations that redact
secrets.

### Configuration (`config.mbt`)

- `Config` (public mutable fields): `home : String`, `auth : AuthSettings`,
  `listen : ListenAddr`, `ui_dist : String`, `launcher : LauncherSettings`,
  `max_sessions_per_owner : UInt64`, `max_spend_usd_per_owner : Double`,
  `retention_days : UInt64`, `audit_file : String`.
- `Config::from_env() -> Result[Config, String]` — production entry point; reads the
  process environment.
- `Config::from_source(get : (String) -> String?, home : String?) -> Result[Config,
  String]` — the testable core; `get` returns a variable's raw value, `home` overrides the
  resolved `LIMES_HOME` (fixtures pass a throwaway home instead of mutating globals).
- `ListenAddr { host : String, port : UInt16 }` with
  `ListenAddr::parse(String) -> Result[ListenAddr, String]`, `to_string()` (Rust
  `SocketAddr` display: `127.0.0.1:18991`, `[::1]:18991`, IPv4-mapped
  `[::ffff:127.0.0.1]:80`), `is_loopback()` (IPv4 `127/8` or `::1` only; an IPv4-mapped
  address is not loopback, as in Rust). Hostnames, bare IPv6:port, leading-zero IPv4
  octets, bracketed IPv4, zone ids and out-of-range ports are refused.
- `AuthSettings` (public mutable fields; constructors `AuthSettings::default()`,
  `token_mode(token)`, `token_mode_for(token, user)`): `token : String` and
  `token_user : String` (the person label; `PERSON_LABEL_VAR`/`DEFAULT_PERSON_LABEL`). `Show` redacts the token. There is no mode field: the console
  authenticates with the shared token only.
- `LauncherSettings` (public mutable fields; `LauncherSettings::default()`) — the Rust
  oracle fields plus the rewrite's local-runtime knobs:
  `backend : LauncherBackend` (`NoLauncher`, `Local`, `Socket`, `K8s`; `as_str()` is
  `none` / `local` / `socket` / `k8s`), `profile : RuntimeProfile` (`Podman`, `Docker`,
  `Kiri`; the socket backend defaults to Kiri),
  `command`, `image`, `provider_key_file`, `namespace`, `key_secret`,
  `image_pull_policy`, `api_base`, `api_style`, `cpu_request`, `cpu_limit`,
  `memory_request`, `memory_limit`, `skills_config_map`, `mcp_config_map`, `state_pvc`,
  `audit_pvc`, `human_pvc`, `user : String`, `selinux : SelinuxMode` (`Auto`, `On`,
  `Off`; `as_str()` `auto`/`on`/`off`), `pull : PullPolicy` (`IfMissing`, `Always`,
  `Never`; `as_str()` `auto`/`always`/`never`).
  **Note:** the no-launcher variant is `NoLauncher`, not `None`, so it cannot collide with
  `Option::None` in MoonBit pattern matching; `as_str()` and the JSON/launch records still
  say `none`. `RuntimeProfile::from_name`, `SelinuxMode::from_name`,
  `PullPolicy::from_name` and `profile_from_command(command)` are exported for adapters.
- Constants for every variable and default: `TOKEN_VAR`, `PERSON_LABEL_VAR`,
  `DEFAULT_PERSON_LABEL`, `CONSOLE_SECRETS_DIR_VAR`, `TOOLHOST_URL_VAR`,
  `TOOLHOST_IMAGE_VAR`, `DEFAULT_TOOLHOST_IMAGE`, `MANAGED_TOOLHOST_URL`,
  `LISTEN_VAR`, `HOME_VAR`, `UI_DIST_VAR`, `LAUNCHER_VAR`, `LAUNCHER_PROFILE_VAR`,
  `LAUNCHER_CMD_VAR`, `LAUNCHER_IMAGE_VAR`, `LAUNCHER_NAMESPACE_VAR`,
  `LAUNCHER_KEY_SECRET_VAR`,
  `LAUNCHER_PULL_POLICY_VAR`, `LAUNCHER_API_BASE_VAR`, `LAUNCHER_API_STYLE_VAR`,
  `LAUNCHER_CPU_REQUEST_VAR`, `LAUNCHER_CPU_LIMIT_VAR`,
  `LAUNCHER_MEMORY_REQUEST_VAR`, `LAUNCHER_MEMORY_LIMIT_VAR`,
  `LAUNCHER_SKILLS_CONFIGMAP_VAR`, `LAUNCHER_MCP_CONFIGMAP_VAR`,
  `LAUNCHER_STATE_PVC_VAR`, `LAUNCHER_AUDIT_PVC_VAR`, `LAUNCHER_HUMAN_PVC_VAR`,
  `LAUNCHER_USER_VAR`, `LAUNCHER_SELINUX_VAR`, `LAUNCHER_PULL_VAR`,
  `PROVIDER_KEY_FILE_VAR`, `MAX_SESSIONS_VAR`, `MAX_SPEND_VAR`,
  `RETENTION_DAYS_VAR`, `AUDIT_FILE_VAR`, `DEFAULT_*`, `api_styles`.
  `RETENTION_DAYS_VAR` stays in config; `EPHEMERAL_DIR`, `DAY_SECONDS` and
  `RETENTION_INTERVAL_SECS` (6 h) moved to `console/durable` with the sweep.
- Removed variables are ignored, never read and never refused: `LIMES_CONSOLE_AUTH`,
  `LIMES_CONSOLE_USER_HEADER`, `LIMES_CONSOLE_PROXY_SECRET`,
  `LIMES_CONSOLE_PROXY_SECRET_HEADER`, `LIMES_CONSOLE_ADMIN_USER`,
  `LIMES_CONSOLE_ADMIN_ROLE`, `LIMES_CONSOLE_JWT_SECRET`,
  `LIMES_CONSOLE_JWT_JWKS_FILE`, `LIMES_CONSOLE_JWT_ISSUER`,
  `LIMES_CONSOLE_JWT_AUDIENCE`. Removed registry/auth variables (`LIMES_CONSOLE_TOKEN_USER`,
  `LIMES_PROVIDER_CONFIG_FILE`, `LIMES_PROVIDER_SECRETS_DIR`, `LIMES_MCP_CONFIG_FILE`,
  `LIMES_MCP_SECRETS_DIR`) are likewise ignored, not read; `LIMES_PERSON_LABEL` replaces the
  person label. The bearer token is still required.
- `Show for Config` / `Show for AuthSettings` print redacted settings; the bearer token
  never appears in the output.

#### Launcher parsing rules

`LIMES_LAUNCHER` accepts `none` (default), `local`, `k8s`, `socket` (alias
`kiri-socket`) and the legacy local aliases `kiri`, `docker` and `podman`. `socket` selects
the Engine API backend: it needs `LIMES_LAUNCHER_HOST_HOME` (the host-visible state root),
the internal lease URL/token (provider/MCP leasing), and optionally `LIMES_LAUNCHER_SOCKET`
(default `/var/run/docker.sock`) and `LIMES_LAUNCHER_NETWORK`; it creates the session
containers itself (and the managed local toolhost). `LIMES_LAUNCHER_PROFILE` accepts `kiri|docker|podman` (trimmed, case-insensitive)
and is validated for every backend; for `socket`/`kiri-socket` it selects the profile and
defaults to `kiri`, and for `local` it overrides the profile/command derivation below.
An alias selects `backend = Local` and `profile` Kiri/Docker/Podman, with default command
`kiri`/`docker`/`podman` unless `LIMES_LAUNCHER_CMD` overrides it; the legacy local
provider-key/lease path still applies there. Without an alias, `local` derives `profile` from the command's
basename (both path separators, trailing `.exe` stripped, unknown names use the podman
shape — same as `console/launcher`); `none` and `k8s` keep `Podman`. `k8s` defaults the
command to `kubectl` and accepts either `LIMES_PROVIDER_KEY_FILE` or
`LIMES_LAUNCHER_KEY_SECRET` (K8s/legacy wiring, unchanged this iteration). `LIMES_LAUNCHER_USER` defaults to `1000:1000` and must be one
token (no whitespace/control characters, at most 128 bytes);
`LIMES_LAUNCHER_SELINUX` defaults to `auto` and accepts `auto|on|off` (trimmed,
case-insensitive); `LIMES_LAUNCHER_PULL` defaults to `auto` and accepts
`auto|missing|if-missing|ifmissing|always|never` (trimmed, case-insensitive). Defaults and
error messages mirror `console/launcher/config.mbt`.

### Session ids (`ids.mbt`)

- `MAX_ID_LEN` (128 bytes), `InvalidSessionId { message }` (`message()`, `Show`),
  `validate_session_id(String) -> Result[Unit, InvalidSessionId]`.
- Refused: empty/blank, over 128 UTF-8 bytes, either path separator, `..` anywhere, a
  leading dot, control characters and NUL. Percent-decoded `%2f` arrives as `/` and is
  refused here; the router's segment matching is not trusted as validation.

### Authentication (`auth.mbt`)

- `Identity { user : String }` with `Identity::new(user)`.
- `Unauthorized { message, challenge }`; `Unauthorized::bearer(message)` sets
  `challenge = true` (render `WWW-Authenticate: Bearer`) and `Unauthorized::plain(message)`
  sets it false. `authenticate_request` always returns a bearer challenge.
- `authenticate_request(settings : AuthSettings, path : String, get_header : (String) ->
  String?) -> Result[Identity?, Unauthorized]`:
  `Ok(None)` for `GET /api/health` and every non-`/api/` path (the page shell),
  `Ok(Some)` for an authenticated API request, `Err` for the 401. `get_header` must be
  case-insensitive on the header name (MoonBack's `Headers::get` is). Unknown `/api/*`
  paths are authenticated before 404.
- `token_identity(settings, get_header) -> Result[Identity, Unauthorized]` checks the
  `Authorization: Bearer <token>` against `settings.token` in constant time and yields
  `Identity::new(settings.token_user)`; a missing, malformed, wrong or foreign credential
  is the same 401: `missing or invalid bearer token`.
- `is_shell(path)`, `is_public_path(path)`, `PUBLIC_PATH` (`/api/health`).
- `MAX_SUBJECT_BYTES` (128); `bearer_token(authorization : String?) -> String?`
  (case-insensitive scheme, no extra parts), `constant_time_eq(Bytes, Bytes)`,
  `constant_time_eq_str(String, String)`.
- `validate_user_name(user, source) -> Result[Unit, String]` — non-blank, at most 128
  UTF-8 bytes, no control characters. The same rule validates `LIMES_PERSON_LABEL` at
  startup.
- Server call site:
  `match @core.authenticate_request(config.auth, req.path.to_owned(), fn(n) {
  req.headers.get(n).map(v => v.to_owned()) }) { ... }`.

### Console audit (`audit.mbt`)

- `CONSOLE_AUDIT_FILE` is the **legacy** name `console-audit.jsonl` only: the one-time
  importer reads it into `console_audit` and renames it `console-audit.jsonl.imported`; the
  console no longer writes it. There are **25** action constants: the eleven session/file
  actions (`ACTION_LAUNCH`, `ACTION_STOP`, `ACTION_MESSAGE`, `ACTION_ATTACH`,
  `ACTION_ARTIFACT_PIN`, `ACTION_ARTIFACT_DOWNLOAD`, P1a `ACTION_HUMAN_FILE`, P1b
  `ACTION_GIT_PUSH`, `ACTION_PROJECT_CREATE`, `ACTION_PROJECT_UPDATE`,
  `ACTION_PROJECT_DELETE`) and the fourteen ADR 0035 person registry actions
  (`provider_create`/`update`/`delete`, `mcp_server_create`/`update`/`delete`,
  `skill_import`/`update`/`delete`, `secret_set`/`delete`, `toolhost_start`/`stop`/`restart`).
  Registry rows record the action/person and the schema-v6 target `detail`, never a secret value.
- `ConsoleAuditEntry { ts : UInt64, user : String, action : String, session : String,
  ok : Bool }` with `to_json_line()` (the pre-SQLite line shape, kept for the pure serializer
  and tests; documented field order `ts, user, action, session, ok`; JSON-escaped user/session
  so a newline cannot forge a record).
- `ConsoleAuditSink { append : (String, ConsoleAuditEntry, String) -> Result[Unit, String],
  store_path : (String) -> String }` is the port `install_audit_sink(sink)` installs at
  composition time (`clear_audit_sink()` removes it; tests use it). `console/server/audit.mbt`
  installs the repository-backed sink (`repo.audit_sink()`; ADR 0037 Phase 3, previously
  `@db.append_audit`/`@db.control_db_path` directly), so the same
  `console_audit` rows (schema-v6 `detail` included) are still written by `console/db`.
- `append(home, entry, detail~ = "") -> Result[Unit, String]` forwards to the installed sink;
  with no sink installed it fails predictably. `detail` is the optional schema-v6 target JSON
  object string (never a secret value). `record(home, user, action, session, ok,
  detail~ = "")` is the best-effort wrapper that prints
  `limes-console: warning: could not append to <home>/console.db: ...` (through the sink's
  store path) to stderr instead of failing a request whose action already happened. The table
  is append-only (triggers reject `UPDATE`/`DELETE`, asserted in `console/db` tests); audit
  rows, like launches, live in the host-owned DB outside the agent's write reach and are not
  pruned by retention.

### Spend quota (`quota.mbt`)

- `sum_spend(lines : Iter[String], owner) -> Double` and
  `sum_spend_text(text : String, owner) -> Double`: only JSON objects carrying
  `"owner": "<owner>"` count; `cost_usd` must be a finite positive number (negative
  corrections clamp to zero, `null`/non-number lines are skipped); malformed lines are
  skipped.
- The file read moved to `console/durable/usage_ledger.mbt` (`read_usage_ledger`: a missing
  ledger — including a broken symlink — reads as empty; unreadable paths carry Rust
  `std::io::Error` display text `<strerror> (os error <errno>)`, e.g. `Is a directory (os
  error 21)`; strict UTF-8, invalid bytes report `stream did not contain valid UTF-8`,
  never a lossy read). `console/server` composes it with `sum_spend_text` for
  `LIMES_MAX_SPEND_USD_PER_OWNER`; core no longer touches the ledger file.

### Ports (`mcp_catalog.mbt`, `secrets.mbt`)

- `McpCatalogSink { write_catalog : (String, @json.Json) -> Result[Unit, String],
  write_session_catalog : (String, String, @json.Json) -> Result[Unit, String],
  list_session_ids : (String) -> Array[String] }` — installed at composition
  (`install_mcp_catalog_sink`; `clear_mcp_catalog_sink` for tests). `McpControl`'s
  `write_catalog` / `write_session_catalog` / `write_all_session_catalogs` keep the enable
  rule, session-id validation, dedupe and UTF-8 sort, then delegate the file I/O and raw
  candidate listing to the sink; without an installed sink they fail predictably.
  `console/server` installs `@durable.mcp_catalog_sink()` (mapped field-for-field onto this
  port; durable imports no core).
- `SecretReadPort { read : (String, String) -> Result[String, String],
  health : (String, String) -> String }` — installed by the server
  (`install_secret_read_port`; `clear_secret_read_port` for tests). `secret_health` keeps the
  pure `no-dir`/`invalid-id` short-circuits and delegates the rest (stable strings: `ok`,
  `missing`, `symlink`, `not-regular`, `invalid-id`, `no-dir`, `unavailable` without a
  port); `secret_read_sync` delegates the value read (predictable error without a port).
  `console/server` installs `@durable.secret_read_sync`/`secret_health`. The server's
  `mcp_registry`/`mcp_discovery`/`registries` keep calling core's methods/`secret_*`, which
  now route through the installed ports.
- `secret_id_is_valid(id)` is the pure `sec_` + 24 lower-case hex shape; the read/health and
  write/delete file I/O all live in `console/durable/secrets.mbt`, which is the sole production
  secret-value reader/writer since ADR 0037 wave 5 (`console/launcher/secrets.mbt` is removed;
  writes only from the person-authenticated registry API, reads only via this port / the
  person-triggered discovery), and values are never logged, stored in the DB or passed
  in argv or error sentences.
- Retention is no longer in core: the sweep (`EPHEMERAL_DIR`, `DAY_SECONDS`,
  `RETENTION_INTERVAL_SECS`, `PruneCandidate`, `PruneReport`, `cutoff_for`, `candidates`,
  `prune`, `log_report`, `run_periodically`, `now_seconds`, `utf8_byte_compare`) lives in
  `console/durable/retention.mbt` and is driven by the server's retention handlers and
  `console/src/main`. The FS helpers (`lstat_kind`, `create_dir_all`, `remove_entry`) moved
  with it; `internal.mbt` keeps only the pure helpers (`now_seconds`,
  `utf8_byte_compare`, `debug_quote`, `join_path`, `dirname`).

## Differences from Rust

1. **Home default.** `LIMES_HOME` when set, else `~/.limes` (`$HOME/.limes`; Windows
   `%USERPROFILE%\.limes`), else the relative `.limes` when neither variable is set. Rust
   used to fall back to `./.limes`; the Rust tree (`crates/session/src/lib.rs`,
   `crates/host/src/sessions.rs`) was synced to the same rule, so the host and the console
   resolve one home.
2. **Single person.** The console authenticates with one shared bearer token
   (`LIMES_CONSOLE_TOKEN`) and labels that person with `LIMES_PERSON_LABEL` (default
   `person`; the v0.20.0 `LIMES_CONSOLE_TOKEN_USER`/`operator` is removed). The earlier
   header-proxy and JWT/SSO modes, administrator roles, proxy secrets and JWT secret floor
   are removed; the removed environment variables are ignored.
3. **Launcher extension.** The rewrite's plan adds `LIMES_LAUNCHER=kiri|docker|podman`
   aliases, the `socket`/`kiri-socket` Engine API backend, `LIMES_LAUNCHER_PROFILE`, and
   `LIMES_LAUNCHER_USER` / `LIMES_LAUNCHER_SELINUX` / `LIMES_LAUNCHER_PULL` plus the
   runtime profile to `LauncherSettings`; the existing Rust-oracle fields and their defaults
   are unchanged. The `LIMES_LAUNCHER` error text lists every accepted value, and
   `console/launcher/config.mbt` mirrors the same defaults and errors. The Rust config
   remains the oracle for the original variables.
4. **MoonBit naming.** `LauncherBackend::NoLauncher` corresponds to Rust's
   `LauncherBackend::None` (`as_str()` is still `none`); `AuthSettings` and
   `LauncherSettings` are structs with mutable public fields rather than Rust builders;
   `AuthSettings::default()` / `LauncherSettings::default()` are inherent functions (the
   `Default` trait is implemented too).

## Known gaps / notes

- The usage-ledger file semantics that used to live in `quota.mbt` — missing vs unreadable,
  Rust-style `<strerror> (os error <errno>)` text, `Is a directory (os error 21)` pinned on
  Unix, strict UTF-8 — now live in `console/durable/usage_ledger.mbt` and its tests; core only
  keeps the pure sum. Core still exports the pure helpers (`now_seconds`,
  `utf8_byte_compare`, `join_path`, `dirname`, `debug_quote`) for adapters/tests.
- Audit appends rely on the single-threaded event loop and one synchronous append per line
  rather than a Rust-style mutex; `O_APPEND` still makes a second process's line appends
  atomic.
- Retention's `read_dir` recursion and its non-UTF-8 entry handling live in
  `console/durable/retention.mbt`; core no longer reads or writes the filesystem.
- String ordering that is part of the output contract uses UTF-8 byte order (Rust
  `String::cmp`): retention candidates and, through them, `PruneReport.removed` / `errors`
  and `log_report` in `console/durable/retention.mbt`, which carries its own
  `utf8_byte_compare` (MoonBit's `String::compare` is shortlex/length-first, so it must not
  be used for any ordering a client can observe). Core has no other observable String
  ordering: quota sums follow ledger line order, audit writes one line per action, and
  config/auth only test equality.
