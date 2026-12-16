# console/launcher

The console's launcher package in MoonBit: local container runtimes (podman, Docker,
Kiri profiles), Kubernetes Pods through `kubectl`, append-only launch records, the
per-session owner file, the human channel, runtime probes, and failure diagnostics.
The Rust sources under `crates/console/src/launcher.rs` and `crates/console/tests/launcher.rs` are
the behavior oracle; this package ports that behavior and adds the runtime-profile
requirements (aliases, `--user`, SELinux, Windows path handling, image policy, probes).

It is a single package `limes/console/launcher` (folder `console/launcher/`) with no dependency on
`console/core`, `console/server` or `console/session`, so it can be tested and used on its own.
`console/server` is the only MoonBack contact; this package only uses MoonBit core
(`async/process`, `async/fs`, `json`, `env`).

## Files

| file | what it holds |
|---|---|
| `types.mbt` | constants, enums (runtime profile, SELinux mode, pull policy, backend), `SessionSpec`/`SessionHandle`/`SessionStatus`, launch record, diagnostics, env types, JSON shapes |
| `config.mbt` | `LauncherSettings::from_env` (the launcher-local parser for every `LIMES_LAUNCHER*` variable) |
| `util.mbt` | paths, env filtering, JSON accessors, boundary-safe truncation, debug quoting, timestamps |
| `process.mbt` | child-process runner: no inherited environment, optional stdin, timeout, Windows `.cmd` handling, `ETXTBSY` retry |
| `argv.mbt` | pure argv/environment builders (agent/gateway, mounts, labels, hardening, image inspect/pull) |
| `types.mbt` / `argv.mbt` | SELinux pure resolution and bind-mount rendering |
| `inspect.mbt` | parsing one local runtime's JSON inspect (ID, labels, state, exit code) |
| `local.mbt` | `LocalLauncher`: start/preflight/rollback/status/stop/diagnose |
| `k8s_names.mbt` | deterministic DNS-1123 Pod names, session label values, label verification |
| `k8s_manifest.mbt` | the Pod manifest JSON (agent + gateway, claims, ConfigMaps, human PVC) |
| `pod_diagnostics.mbt` | Pod status mapping, container diagnostics, bounded event parsing |
| `k8s.mbt` | `K8sLauncher`: kubectl create/get/delete/events, key source, human PVC |
| `records.mbt` | `launches.jsonl` append/read/stop markers, owner file, human channel |
| `probe.mbt` | `probe` / `probe_runtime`: 10 s timeout, version/info/image matrix, Kiri fallback |
| `launcher.mbt` | `Launcher` enum seam, `launcher_from_config`, Noop, `no_launcher_message` |
| `*_wbtest.mbt` | 47 whitebox tests (pure logic, fake podman/kubectl/docker/kiri shell scripts, probes) |
| `support_wbtest.mbt` | test-only fake runtime scripts and invocation parsing |

## Public API (see `pkg.generated.mbti`)

### The seam

```moonbit
pub(all) enum Launcher { Noop; Local(LocalLauncher); K8s(K8sLauncher) }
pub async fn launcher_from_config(settings : LauncherSettings, home : String) -> Result[Launcher, String]
pub async fn Launcher::start(self, spec : SessionSpec) -> Result[SessionHandle, String]
pub async fn Launcher::status(self, handle : SessionHandle) -> Result[SessionStatus, String]
pub async fn Launcher::stop(self, handle : SessionHandle) -> Result[Unit, String]
pub async fn Launcher::diagnose(self, handle : SessionHandle) -> Result[SessionDiagnostics?, String]
```

`launcher_from_config` maps `LauncherBackend::Disabled` to `Noop`, `Local` to `LocalLauncher`
(no validation: like Rust, a missing runtime fails the first start), and `K8s` to
`K8sLauncher::new`, which validates the Kubernetes settings and that `kubectl` is executable
**at startup**. `Noop` refuses a start with `noop_refusal`, reports `Unknown`, stops nothing and has
no diagnostics. The server's 501 text is `no_launcher_message()`.

`LauncherBackend` variants are `Disabled | Local | K8s`. `Disabled.as_str() == "none"`; the
variant is not called `None` because that would shadow `Option::None` in MoonBit.

The handle is passed by value. `status` returns `Result[SessionStatus, String]` (Rust parity; callers
may `unwrap_or(SessionStatus::Unknown)`). `diagnose` is best effort on Kubernetes: a
kubectl that cannot run/answer, a missing Pod or a foreign Pod returns `Ok(None)`.

### Launch records, owner, human channel

All are async fs functions; call these instead of hand-writing `launches.jsonl`:

```moonbit
pub async fn append_launch(home, record : LaunchRecord) -> Result[Unit, String]
pub async fn read_launch(home, session) -> Result[LaunchRecord?, String]
pub async fn read_launches(home) -> Result[Map[String, LaunchRecord], String]
pub async fn record_stop(home, record) -> Result[Unit, String]
pub async fn read_owner_file(state_dir) -> String?
pub async fn write_owner_if_absent(state_dir, owner) -> Result[Unit, String]
pub async fn append_human(dir, text) -> Result[Unit, String]
pub async fn ensure_human_dir(home, session) -> Result[String, String]
pub fn human_dir(home, session) -> String
```

`LaunchRecord` fields: `ts : Int64`, `session`, `backend`, `task`, `containers`,
`owner?`, `model_endpoint?` (`api_base?`, `api_style?`), `human_claim?`, `stopped_at?`,
`runtime?`. On disk this package writes the **Rust serde shape and order**: `ts`,
`session`, `backend`, `task`, `containers`, then optional fields in the order
`owner`, `model_endpoint` (`api_base` then `api_style`, nulls preserved), `human_claim`,
`stopped_at`. `runtime` is parsed if a record carries it but is **not written** by a launch,
so `launches.jsonl` matches the Rust oracle; the local profile lives in the in-memory
`SessionHandle.runtime` only. A torn/non-JSON line is skipped, a missing file means no
records. `SessionHandle::to_json` emits `{session, backend, containers}` (Rust shape);
`runtime` stays an in-memory field. `ModelEndpoint::to_json`/`LaunchRecord::to_json` are also
available for callers that build their own JSON.

`human_dir(home, session)` is `<home>/human/<session>`; `append_human` writes one line to
`inbox.jsonl`, creating the directory. `write_owner_if_absent` creates `<session>/owner`
once with `create_new`: the same owner is a no-op, another owner is an error, control
characters are refused before any file exists.

### Probes (shared with setup)

```moonbit
pub let probe_timeout_ms : Int32 = 10_000
pub(all) struct ProbeResult {
  ok : Bool; profile : RuntimeProfile; version : String
  engine_ready : Bool; image_present : Bool?; message : String
}
pub async fn probe(settings : LauncherSettings, timeout_ms? : Int32) -> ProbeResult
pub async fn probe_runtime(profile, command, image : String?, timeout_ms? : Int32) -> ProbeResult
```

The whole probe (`version`, `info`, `image inspect`) is bounded by `@async.with_timeout`
(10 s default; children are hard-cancelled on timeout). Matrix:

| profile | version | engine | image |
|---|---|---|---|
| Podman | `<cmd> version` | `<cmd> info` | `<cmd> image inspect <image>` |
| Docker | `<cmd> version` | `<cmd> info` | `<cmd> image inspect <image>` |
| Kiri | `kiri version` | `kiri info`, falling back to `kiri engine status` | `kiri image inspect <image>` |

`ok` = version ran (exit 0) and engine is ready and (when checked) the image is present.
The result reports the profile it was given; the probe never falls back to another
runtime (setup enforces "explicit `--runtime` must not fall back"). `image_present` is `None`
when no image was requested.

### Pure helpers useful to setup/tests

`profile_from_command`, `resolve_local_profile`, `resolve_selinux`, `selinux_mount_suffix`,
`bind_mount`, `profile_supports_user`, `hardening_arguments`,
`local_agent_arguments`/`local_gateway_arguments`/`local_label_arguments`,
`gateway_environment`, `agent_environment`, `podman_env_arguments`, `pod_manifest`,
`pod_name`, `session_label_value`, `valid_dns1123_label`/`valid_dns1123_subdomain`,
`validate_session_id`, `generate_session_id`, `container_names`, `handle_for_session`,
`handle_for_backend`, `parse_inspect`, `parse_launch_record`, `status_from_pod`,
`diagnostics_from_pod`, `parse_pod_events`, `public_endpoint_base`.

## Adapter: core.LauncherSettings -> launcher.LauncherSettings

@@BT@@console/core@@BT@@ owns the deployment config, and its @@BT@@LauncherSettings@@BT@@ (in
@@BT@@console/core/config.mbt@@BT@@) now mirrors this package's fields and enum variants. The two
types are deliberately separate packages (the launcher has no core dependency), so
@@BT@@console/server@@BT@@ (or a small adapter module) maps them once, field by field. Both
structs have the same mutable field names and an inherent @@BT@@LauncherSettings::default()@@BT@@;
the only name differences are:

| core | launcher | why |
|---|---|---|
| @@BT@@LauncherBackend::NoLauncher@@BT@@ | @@BT@@LauncherBackend::Disabled@@BT@@ | MoonBit's @@BT@@Option::None@@BT@@ would be shadowed by a variant named @@BT@@None@@BT@@; @@BT@@as_str()@@BT@@ is still @@BT@@none@@BT@@ |
| @@BT@@namespace : String?@@BT@@ | @@BT@@kube_namespace : String?@@BT@@ | @@BT@@namespace@@BT@@ is a reserved word in MoonBit |
| @@BT@@core.RuntimeProfile@@BT@@ / @@BT@@SelinuxMode@@BT@@ / @@BT@@PullPolicy@@BT@@ | launcher enums of the same names | same variants (@@BT@@Podman/Docker/Kiri@@BT@@, @@BT@@Auto/On/Off@@BT@@, @@BT@@IfMissing/Always/Never@@BT@@) |

Everything else @@BT@@(backend, profile, command, image, provider_key_file, key_secret,
image_pull_policy, api_base, api_style, cpu_request, cpu_limit, memory_request,
memory_limit, skills_config_map, mcp_config_map, state_pvc, audit_pvc, human_pvc,
user, selinux, pull)@@BT@@ maps one to one. The adapter is then:

@@BT@@@@BT@@@@BT@@moonbit
fn launcher_settings_from_core(core : @core.LauncherSettings) -> @launcher.LauncherSettings {
  let settings = @launcher.LauncherSettings::default()
  settings.backend = match core.backend {
    @core.LauncherBackend::NoLauncher => @launcher.LauncherBackend::Disabled
    @core.LauncherBackend::Local => @launcher.LauncherBackend::Local
    @core.LauncherBackend::K8s => @launcher.LauncherBackend::K8s
  }
  settings.profile = match core.profile {
    @core.RuntimeProfile::Podman => @launcher.RuntimeProfile::Podman
    @core.RuntimeProfile::Docker => @launcher.RuntimeProfile::Docker
    @core.RuntimeProfile::Kiri => @launcher.RuntimeProfile::Kiri
  }
  settings.command = core.command
  settings.image = core.image
  settings.provider_key_file = core.provider_key_file
  settings.kube_namespace = core.namespace
  settings.key_secret = core.key_secret
  settings.image_pull_policy = core.image_pull_policy
  settings.api_base = core.api_base
  settings.api_style = core.api_style
  settings.cpu_request = core.cpu_request
  settings.cpu_limit = core.cpu_limit
  settings.memory_request = core.memory_request
  settings.memory_limit = core.memory_limit
  settings.skills_config_map = core.skills_config_map
  settings.mcp_config_map = core.mcp_config_map
  settings.state_pvc = core.state_pvc
  settings.audit_pvc = core.audit_pvc
  settings.human_pvc = core.human_pvc
  settings.user = core.user
  settings.selinux = match core.selinux {
    @core.SelinuxMode::Auto => @launcher.SelinuxMode::Auto
    @core.SelinuxMode::On => @launcher.SelinuxMode::On
    @core.SelinuxMode::Off => @launcher.SelinuxMode::Off
  }
  settings.pull = match core.pull {
    @core.PullPolicy::IfMissing => @launcher.PullPolicy::IfMissing
    @core.PullPolicy::Always => @launcher.PullPolicy::Always
    @core.PullPolicy::Never => @launcher.PullPolicy::Never
  }
  settings
}
@@BT@@@@BT@@@@BT@@

Then call @@BT@@@launcher.launcher_from_config(settings, config.home)@@BT@@ once at startup.
@@BT@@LauncherSettings::from_env(get)@@BT@@ in this package mirrors the core parser's defaults, aliases
(@@BT@@kiri@@BT@@/@@BT@@docker@@BT@@ -> local + profile + default command), validation and messages for
every @@BT@@LIMES_LAUNCHER*@@BT@@ variable, including @@BT@@LIMES_LAUNCHER_USER@@BT@@,
@@BT@@LIMES_LAUNCHER_SELINUX@@BT@@ and @@BT@@LIMES_LAUNCHER_PULL@@BT@@; it exists so the launcher is
testable without core. Prefer the adapter above when core has already parsed the
environment, so there is one config source of truth.

## Runtime profiles, argv and the new knobs

- `SessionHandle.backend` and `launches.jsonl.backend` stay exactly `local` or `k8s`.
- Hardening (both containers): `--cap-drop=ALL`, `--security-opt`, `--pids-limit=256`,
  `--memory=1g`, `--cpus=1`, `--read-only`, `--tmpfs /tmp:rw,size=64m`.
  Podman adds `--userns=keep-id` and uses `no-new-privileges`; Docker/Kiri omit
  `keep-id` and use `no-new-privileges:true`.
- `LIMES_LAUNCHER_USER` (default `1000:1000`): Podman and Docker pass `--user <spec>` to
  the **agent** container on Linux and Windows. The gateway keeps the image user. Kiri's
  `--user` support is unverified here, so the builder omits `--user` for Kiri and is
  profile-aware (`profile_supports_user`); flip that predicate when Kiri confirms the flag.
- SELinux: `On` adds `:z` (or `ro,z`) to **bind mounts only**; `Off` never does; `Auto`
  enables it for Podman on Linux and, for Docker/Kiri, when the host reports SELinux
  (`/sys/fs/selinux/enforce` or `getenforce`). Windows and macOS never append it.
  `resolve_selinux(profile, mode, platform, host_selinux)` is the pure decision used by both
  runtime code and tests.
- Windows: profile detection strips a trailing `.exe`; a `.cmd`/`.bat` command is run through
  `cmd.exe /C` instead of being exec'd directly; `\\\\?\\` prefixes are stripped from bind-mount
  sources. `--user` uses the same default.
- Image policy on local starts: `IfMissing` runs `<cmd> image inspect <image>` first and runs
  `<cmd> pull <image>` only when missing (never on every start); `Always` pulls;
  `Never` skips both.
- K8s `imagePullPolicy` stays the Rust knob (Pod field).

## High-risk behavior

- **Preflight**: before starting or pulling, both deterministic container names are
  inspected; if either exists the start is refused (external same-name containers are
  never adopted). `inspect <name>` is the full-JSON form.
- **Capture and rollback**: `run -d` stdout gives the actual container ID (fallback to the
  deterministic name only if the runtime prints none). If the gateway start fails, only
  the captured agent ID is removed; if the launch-record append fails, the captured agent
  and gateway IDs are removed. Rollback never addresses a container by name and never
  touches an external same-name container.
- **Stop**: each container is inspected; all three labels must match
  (`app.kubernetes.io/name=limes`, `limes/managed-by=console`, `limes/session=<DNS-safe id>`).
  The container is then removed by its **captured ID** (`rm -f <ids>`). A missing container
  is already stopped (idempotent); a container without the labels (old or foreign) is
  refused with a manual `rm -f <name>` hint and is never removed; a runtime error during
  inspect (not a "no such" error) or `rm` is an error, not silent success.
- **Key**: the provider key is read at launch time and goes only into the gateway
  runtime child's environment (podman/docker/kiri `-e LIMES_API_KEY` inherits it; the argv
  names the variable without a value) or into the gateway's Pod env inline / via
  `secretKeyRef`. It is never on argv, in kubectl's environment, in logs, in a launch
  record, or in diagnostics. Every child is built with `inherit_env=false` and a filtered
  environment that strips `LIMES_API_KEY`, `LIMES_CONSOLE_TOKEN` and
  `LIMES_PROVIDER_KEY_FILE`; only the gateway invocation adds the key back.
- **ETXTBSY retry**: exec'ing a runtime that is momentarily open for writing retries up
  to 10 times at 10 ms (the Rust launcher's busy-binary behavior), so concurrent test
  scripts or an in-place runtime upgrade do not turn into bogus failures.
- **Human channel**: local sessions create `<home>/human/<session>` and mount it read-only
  at `/human`; K8s with `LIMES_LAUNCHER_HUMAN_PVC` creates the subPath directory before
  `kubectl create` and mounts the claim read-only at `/human` with `subPath: <session>`; the
  record carries `human_claim` and the gateway never mounts it.
- **Diagnostics**: local reports only a non-zero exit code. K8s reports phase,
  `agent`/`gateway` container states, and at most 10 newest events scoped to the Pod,
  with a `--request-timeout=5s` and an outer 5 s child bound; only status fields are
  copied, never spec/env/Secret material. Events are queried only after a failure was
  found; an events failure keeps the Pod evidence.

## Tests

Command: `moon test --target native console/launcher` (from the repository root; add
`/root/.moon/bin` to PATH if moon is not on it). 47 tests, all passing, with
`--deny-warn` too:

- `logic_wbtest.mbt`: ids, handles, profiles, Windows path/@BT@@.cmd` handling, SELinux, argv and
  user/SELinux/profile differences, env isolation, `from_env`, endpoint redaction,
  launch-record parse/serialize, Pod names/labels, manifest shape (inline/Secret,
  claims, human PVC, API override), diagnostics, events, inspect parsing.
- `local_wbtest.mbt`: fake podman/docker/kiri scripts covering start ordering, key
  isolation, mounts, preflight refusal, rollback on gateway/record failure, label-checked
  stop by ID, idempotent second stop, foreign/old container refusal, inspect/`rm` error
  reporting, status Running/Exited/Unknown, diagnostics, image policy, invalid input
  refusals, profile argv shapes, and `ETXTBSY` retry.
- `k8s_wbtest.mbt`: fake kubectl covering manifest on stdin, Secret precedence, create
  failure, startup validation, phase mapping, label-checked stop, diagnostics with
  bounded events and best-effort behavior, human PVC.
- `probe_wbtest.mbt`: Podman probe, missing image, Kiri info fallback, engine/version
  failures, missing command, timeout.
- `records_wbtest.mbt`: append-only `launches.jsonl`, torn lines, Rust serde order,
  stop markers, owner file, human channel.
- `launcher_wbtest.mbt`: Noop, `launcher_from_config` for Local/K8s, 501 text.

### Contract harness (black-box parity against the Rust oracle)

Run against a rebuilt candidate (@@BT@@moon build --release console/src@@BT@@ -> @@BT@@_build/native/release/build/limes/console/src/src.exe@@BT@@):

@@BT@@@@BT@@@@BT@@sh
python3 console/tests/contract_harness.py --ignore-runtime-protocol \
  --candidate-bin _build/native/release/build/limes/console/src/src.exe \
  --group launcher --group k8s
@@BT@@@@BT@@@@BT@@

- @@BT@@launcher@@BT@@ group: **9/9 pass** (readonly_501, local_create, local_create_docker,
  local_create_generated_id, local_create_validation, local_create_conflicts,
  local_start_failures, local_delete, local_status_view). The 8 live-launch cases carry
  runtime-protocol advisories (our plan-required preflight @@BT@@inspect@@BT@@ of both names and
  @@BT@@image inspect@@BT@@/@@BT@@pull@@BT@@ make the fake-runtime call log longer than the Rust oracle's);
  API, filesystem and process-visible outcomes match.
- @@BT@@k8s@@BT@@ group: **8/8 pass** (k8s_create_and_manage, k8s_human_claim_rules,
  k8s_no_human_inline, k8s_key_secret, k8s_human_subpath_failure, k8s_create_failure,
  k8s_key_file_missing, k8s_diagnostics).

The harness was built as a black-box oracle comparison by the contract-tests task; the
filesystem/API parity includes @@BT@@launches.jsonl@@BT@@ lines, owner files, human inboxes and error
shapes. @@BT@@rust_io_detail@@BT@@ maps MoonBit OS errors to Rust's @@BT@@No such file or directory (os error 2)@@BT@@
and @@BT@@Not a directory (os error 20)@@BT@@ wording for the error details both consoles surface.

## Known gaps / limits

- **No real runtime in this environment**: no `podman`, `docker`, `kiri` or `kubectl` is
  installed here, so no real smoke was run. Tests use fake runtime scripts and pure
  logic; `kiri` CLI specifics are unverified (see `--user` above; `image inspect` and
  `engine status` are assumed Docker-compatible). Real Kiri/Docker smoke is the main
  remaining gap before cutover.
- **Kiri `--user`**: omitted pending CLI confirmation. `--userns=keep-id` is podman-only.
- **Windows `.cmd` execution** is implemented as `cmd.exe /C` in `program_for_command` and
  covered by a pure test, but was not executed on a Windows host here.
- **`--user 1000:1000` with `--userns=keep-id` and host-owned bind mounts**: the default is
  what the plan asks for; on a root/operator host, container uid 1000 may not be able
  to write the host state/ephemeral directories unless the operator runs the console
  as uid 1000 or adjusts ownership. This is an operational limitation to verify with a
  real runtime.
- **Id validation** is duplicated from `crates/console/src/ids.rs` inside this package
  (`validate_session_id`) so the launcher does not depend on `console/core`. The rules
  match Rust; when core exports its own validator, dedupe (the launcher accepts any
  validator with the same contract).
- **Stop inspects by name to obtain the ID and labels, then deletes by ID** (the handle
  is rebuilt from the session id and carries names, not IDs). External same-name
  containers are still never removed; this is the closest faithful reading of "validate
  labels, inspect by ID, delete by ID" with the Rust handle shape.
- **`runtime` is in-memory only on the launch record path** (see above). If the console later
  wants the profile persisted for UI/debugging, set `record.runtime = Some(profile)` in
  `LocalLauncher::start`; `to_json_string` already serializes it in Rust's optional-field
  position, at the cost of one extra key versus the Rust oracle.
- **`LIMES_LAUNCHER_PULL`** is a plan-added variable with values `auto`/`missing`/`if-missing`
  (default), `always`, `never`. It is parsed by the launcher; `core` must pass it
  through (or call `LauncherSettings::from_env`).
- The `K8sLauncher::new` command check uses `@fs.kind` + `can_execute` and PATH
  lookup; a Windows `.cmd` kubectl wrapper may need `PATHEXT`-aware checking that was not
  exercised here.
