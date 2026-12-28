//! OpenSandbox provider client: the first *real* remote [`Sandbox`] backend.
//!
//! This module is a thin adapter, not an isolation layer. It speaks the two HTTP APIs that
//! [OpenSandbox](https://github.com/opensandbox-group/OpenSandbox) publishes, and lets that
//! platform own provisioning, isolation, the process tree and the sandbox filesystem:
//!
//! | Limes operation | OpenSandbox call |
//! |---|---|
//! | session start (lazy, first use) | `POST {endpoint}/v1/sandboxes` |
//! | wait for readiness | `GET  {endpoint}/v1/sandboxes/{id}` until `status.state == "Running"` |
//! | resolve data plane | `GET  {endpoint}/v1/sandboxes/{id}/endpoints/44772` |
//! | `execute` / `execute_until` / `execute_stream` | `POST {execd}/command` with `background:false`, SSE |
//! | `spawn` | `POST {execd}/command` with `background:true`, SSE (init + ack) |
//! | `poll` / `wait` | `GET  {execd}/command/status/{executionId}` |
//! | `cancel` | `DELETE {execd}/command?id={executionId}` (interrupt) |
//! | task logs | `GET  {execd}/command/{executionId}/logs?cursor=N` |
//! | `cancel_session` | interrupt in-flight commands/tasks only; no delete |
//! | `Drop` / `destroy` | `DELETE {endpoint}/v1/sandboxes/{id}` (session-end teardown) |
//! | `ping` | `GET  {endpoint}/v1/sandboxes?pageSize=1` (+ `GET {execd}/ping` once created) |
//!
//! # API shapes this client is written against (fetched 2026-12-13)
//!
//! * Lifecycle API `specs/sandbox-lifecycle.yml` v0.1.0, server base `http://localhost:8080/v1`.
//!   **Auth:** `OPEN-SANDBOX-API-KEY: <key>` (the server also reads `OPEN_SANDBOX_API_KEY`).
//!   Create body fields used here: `image.uri`, `entrypoint`, `env` (a map), `metadata` (map),
//!   `resourceLimits` (`{cpu, memory}`), `timeout`, `volumes` (`[{name, mountPath,
//!   readOnly?, subPath?, host:{path} | pvc:{claimName, createIfNotExists?, ...}}]`),
//!   `networkPolicy` (`{defaultAction, egress[]}`), and the opaque `extensions` map.
//!   `entrypoint` is **required** with `image`; we send `["tail","-f","/dev/null"]` so the
//!   container stays alive while execd is injected.
//!   Create answers `202` with `{id, status:{state}, ...}`; readiness is polled because the
//!   response describes the object, not a promise that execd is reachable yet.
//! * Execd API `specs/execd-api.yaml` v1.0.0, port `44772`. **Auth:** endpoint-specific
//!   headers returned by the lifecycle endpoint lookup (`secureAccess`); a configured
//!   `X-EXECD-ACCESS-TOKEN` is also honoured. The lifecycle API key is deliberately **not**
//!   sent to execd, matching the official SDK's direct mode: the key must never travel into
//!   the untrusted sandbox network.
//!   `POST /command` takes `{command?, argv?, cwd?, background?, timeout (ms), uid?, gid?,
//!   envs?}` and streams `text/event-stream` frames whose JSON payload has a `type` of
//!   `init` (`text` = execution id), `stdout`/`stderr` (`text`), `error`
//!   (`error.ename`, `error.evalue`, `error.exit_code`), `execution_complete`
//!   (`exit_code` present only for a successful foreground exit), plus `status`/`result`/
//!   `ping`/`execution_count` which are ignored. execd accepts both standard `data:` SSE
//!   frames and a legacy bare-JSON framing; the parser below accepts both.
//!   `DELETE /command?id=…` interrupts, `GET /command/status/{id}` reports
//!   `{running, exit_code, error}`, `GET /command/{id}/logs?cursor=N` returns plain text and
//!   the next byte cursor in the `EXECD-COMMANDS-TAIL-CURSOR` response header.
//! * The execd URL is **not** in the sandbox object. It is resolved through the endpoint
//!   API: `{endpoint}` is a `host:port` (a path is possible behind an ingress gateway) and
//!   `headers` must be sent on every execd request.
//!
//! # Volumes: host paths vs. PVC / named volumes
//!
//! The workspace and the session `memory/` directory are two optional volumes in the create
//! body, and each one has **exactly one backend**:
//!
//! * `host` — an absolute host path bind-mounted into the sandbox.
//!   `OPENSANDBOX_WORKDIR_HOST` / `OPENSANDBOX_MEMORY_HOST` (or the legacy
//!   `OPENSANDBOX_MEMORY_DIR`) select it. With neither a host path nor a PVC,
//!   `OPENSANDBOX_WORKDIR` keeps its historical meaning: the same path on the host is mounted
//!   at that path, so the default deployment is unchanged.
//! * `pvc` — a platform-managed named volume: a Kubernetes `PersistentVolumeClaim` in the
//!   server's namespace, or a Docker named volume. `OPENSANDBOX_WORKDIR_PVC` /
//!   `OPENSANDBOX_MEMORY_PVC` name the claim/volume, and `OPENSANDBOX_WORKDIR` /
//!   `OPENSANDBOX_MEMORY` give the mount path inside the sandbox.
//!
//! `OPENSANDBOX_WORKDIR` is always the *sandbox* path: it is both the volume `mountPath` and
//! the `cwd` every command runs in. `OPENSANDBOX_MEMORY` is the sandbox path of the directory
//! that holds `transcript.json`, so a Kubernetes deployment mounts the memory claim at the
//! same absolute session path in the agent Pod and in the sandbox.
//!
//! `createIfNotExists` defaults to **false** on purpose: the operator owns the claim/volume,
//! and a client typo must not silently create storage. Set
//! `OPENSANDBOX_PVC_CREATE_IF_NOT_EXISTS=true` to let the server create a missing volume; the
//! provisioning hints (`OPENSANDBOX_PVC_STORAGE`, `_STORAGE_CLASS`, `_ACCESS_MODES`) are only
//! sent on that path, and setting them without it is a configuration error.
//!
//! `subPath` mounts a subdirectory of either backend (`..._SUBPATH`, a relative path without
//! `..`). Mount paths must be absolute, free of `.`/`..` components, and volume names must be
//! DNS labels (the client sends the fixed names `workdir` and `memory`). Invalid volume
//! configuration is reported as [`SandboxError::Unavailable`] at first use, naming the
//! variable at fault, instead of producing a request the server rejects.
//!
//! # Output parity with `local`
//!
//! The guest renders `ExecResult.output` and ignores `stopped_early`, so this client writes
//! the same markers `LocalSandbox` does, and a model reads the same transcript
//! whichever backend ran the command:
//!
//! * deadline: `exit_code = 124`, `stopped_early = false`, output ends with
//!   `[killed after Ns timeout]` (`CommandTimeout`, a locally observed stream deadline, or a
//!   signal death both map here);
//! * `execute_until` match: `exit_code = 124`, `stopped_early = true`, output ends with
//!   `[stopped early: output matched "…"]`, and the client interrupts the execution before
//!   returning; the first pattern in list order present wins;
//! * `hang_s` (blocking or streaming): a read that blocks for `hang_s` seconds since the
//!   last output is the silent-command watchdog — the client interrupts, and reports
//!   `exit_code = 124`, `stopped_early = true`, output ending with
//!   `[stopped early: no output for Ns]`;
//! * a streaming reader that drops (`execute_stream`): the client interrupts the remote
//!   execution and reports `exit_code = 124`, `stopped_early = true`, output ending with
//!   `[stopped early: the reader stopped reading]`;
//! * output cap: [`MAX_OUTPUT_BYTES`], ending in `[output truncated at N bytes]`, with the
//!   host-only `truncated` bit set (the WIT record has no such field).
//!
//! # Background tasks and the `at` gap
//!
//! Spawn/poll/wait/cancel/all are a host-side table over execd's background command mode:
//! execd acks a background spawn immediately (init + execution_complete), and the command
//! keeps running. **Gap:** a background command's stdout/stderr live in execd, not on a
//! shared filesystem, so `Task.at` cannot be a real path the guest can `cat`. It is set to
//! `{execd}/command/{execution-id}/logs`, and [`OpenSandboxSandbox::task_logs`] is the way to
//! read it incrementally. A real deployment that wants the WIT log-path contract must
//! either mount a shared volume and wrap commands to redirect output into it, or teach the
//! host to fetch logs over the provider API (out of this module's scope).
//!
//! # Lifecycle, failure and cleanup
//!
//! The sandbox is created lazily on first use and one sandbox serves the whole host session
//! (one session tree, one sandbox). `cancel_session` only interrupts running work (so a
//! `limes stop` does not reset the sandbox); `destroy` and dropping the last
//! [`OpenSandboxSandbox`] DELETE it. `Drop` is best-effort (it needs a runtime or spawns
//! a thread) and `destroy` is the deterministic teardown path. Every
//! blocking request has a timeout, so an unreachable server becomes
//! [`SandboxError::Unavailable`] with a clear message instead of a hung session. API keys are
//! never logged: the manual `Debug` impls redact them.
//!
//! # Configuration
//!
//! All of it is environment-first (`OpenSandboxConfig::from_env`), with a public struct so a
//! test or a future `HostState` wiring can build it explicitly. See [`OpenSandboxConfig`] and
//! `from_env` for the variable list. `OPENSANDBOX_SECURE_RUNTIME` is a pass-through to the
//! create request's `extensions` map; note that in the published server the secure runtime
//! (`[secure_runtime]` in `~/.sandbox.toml`) is server-level configuration and callers do not
//! require code changes — a real PoC must confirm whether any runtime accepts a per-sandbox
//! override. `networkPolicy` *is* a core create field and is passed through verbatim.
//!
//! # What is deliberately *not* here
//!
//! * `TaskKind::Agent`: harness tasks need a wasmtime instance and stay in the host process,
//!   so [`Sandbox::spawn`] refuses them with [`SandboxError::Unsupported`].
//! * A capability declaration that is more than a `SandboxProvider`/`Sandbox` impl: see
//!   [`OpenSandboxProvider::capabilities`] and [`Sandbox::capabilities`] below (streaming,
//!   background and kill-group are true; persistent fs when a volume is configured; isolation
//!   is container unless `OPENSANDBOX_SECURE_RUNTIME` names a secure runtime). Warm pools are
//!   not used by this client, so that flag stays false even on a runtime that has them.
//! * PTY, code interpreter, file transfer APIs: not needed by the work contract.
//! * A warm pool / template path: `extensions.poolRef` and `templateId` create modes are
//!   compatible with the create body but not exposed until there is a deployment that needs
//!   them.

use std::fmt;
use std::io::{BufRead, BufReader, Read};
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{json, Map, Value};

use crate::sandbox::{
    protocol, BoxFuture, Command, CommandStream, ExecResult, Isolation, Sandbox,
    SandboxCapabilities, SandboxError, SandboxProvider, SandboxResult, SandboxSession, ServerInfo,
    SpawnSpec, StreamCancel, StreamMsg, Task, TaskKind, TaskState, MAX_OUTPUT_BYTES,
};

/// The label `HostState`/`limes doctor` should print for this backend.
pub const SANDBOX_LABEL: &str = "opensandbox";

/// Lifecycle API key header (lifecycle only; never sent to execd).
pub const API_KEY_HEADER: &str = "OPEN-SANDBOX-API-KEY";

/// Optional execd access token header (execd only).
pub const EXECD_TOKEN_HEADER: &str = "X-EXECD-ACCESS-TOKEN";

/// Response header carrying the next background-log byte cursor.
pub const TAIL_CURSOR_HEADER: &str = "EXECD-COMMANDS-TAIL-CURSOR";

/// Default lifecycle base URL, as in `specs/sandbox-lifecycle.yml` (`servers[0]`).
pub const DEFAULT_ENDPOINT: &str = "http://127.0.0.1:8080";

/// Standard execd HTTP port (also execd's documented dev server).
pub const DEFAULT_EXECD_PORT: u16 = 44772;

/// Default CPU limit, matching the SDKs' suggested default.
pub const DEFAULT_CPU: &str = "500m";
/// Default memory limit, matching the SDKs' suggested default.
pub const DEFAULT_MEMORY: &str = "512Mi";

/// Connect timeout for every HTTP request. Short on purpose: a control plane that cannot be
/// reached in 8 s is down, and a session must not hang on it.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(8);
/// Write timeout for a request body.
const WRITE_TIMEOUT: Duration = Duration::from_secs(8);
/// Read timeout for table operations (status, logs, delete, create poll without its own budget).
const TABLE_TIMEOUT: Duration = Duration::from_secs(10);
/// The read timeout for the create POST (a large image pull is not involved; the server
/// answers as soon as the object exists).
const CREATE_REQUEST_TIMEOUT: Duration = Duration::from_secs(15);
/// Extra streaming margin on top of the command's own deadline. execd enforces the deadline
/// itself; this only bounds a silent/older server.
const STREAM_MARGIN: Duration = Duration::from_secs(10);
/// Timeout for a background spawn acknowledgement.
const BACKGROUND_ACK_TIMEOUT: Duration = Duration::from_secs(15);

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

/// Everything the adapter needs to open one OpenSandbox sandbox.
///
/// `OpenSandboxConfig::from_env` is the deployment path; tests and a future `HostState` wiring
/// build the struct directly. The lifecycle API key and the execd token are redacted by the
/// manual `Debug` impl.
#[derive(Clone)]
pub struct OpenSandboxConfig {
    /// Lifecycle control-plane base URL, e.g. `http://127.0.0.1:8080`. `/v1` is appended.
    pub endpoint: String,
    /// Lifecycle API key (`OPEN-SANDBOX-API-KEY`). Never sent to execd.
    pub api_key: Option<String>,
    /// Sandbox image, required at create time (`image.uri`).
    pub image: Option<String>,
    /// Sandbox path of the workspace: the mount path of the workdir volume and the default
    /// command working directory (`cwd`). `None` = no workspace volume and no `cwd`.
    ///
    /// With a `pvc` backend this is only the mount path. With the host backend and no explicit
    /// host path it keeps its historical meaning: the same absolute path on the host is
    /// bind-mounted at that path (the pre-PVC default).
    pub workdir: Option<String>,
    /// Host path of the workdir bind mount (`host` backend). Mutually exclusive with
    /// [`Self::workdir_pvc`].
    pub workdir_host: Option<String>,
    /// PVC / platform named volume for the workdir (`pvc` backend, `claimName`). Mutually
    /// exclusive with [`Self::workdir_host`].
    pub workdir_pvc: Option<String>,
    /// `subPath` of the workdir backend to mount (relative, no `..`).
    pub workdir_subpath: Option<String>,
    /// Mount the workdir read-only (`readOnly`).
    pub workdir_read_only: bool,
    /// Sandbox path of the session `memory/` directory (the volume that holds
    /// `transcript.json`, so shell edits are visible to the agent container).
    pub memory: Option<String>,
    /// Host path of the memory bind mount (`host` backend). Mutually exclusive with
    /// [`Self::memory_pvc`].
    pub memory_host: Option<String>,
    /// Legacy `OPENSANDBOX_MEMORY_DIR`: a host path that is both the host source and the
    /// sandbox mount path (the pre-PVC default). Superseded by [`Self::memory_host`].
    pub memory_dir: Option<String>,
    /// PVC / platform named volume for the memory volume (`pvc` backend, `claimName`).
    pub memory_pvc: Option<String>,
    /// `subPath` of the memory backend to mount (relative, no `..`).
    pub memory_subpath: Option<String>,
    /// Mount the memory volume read-only (`readOnly`).
    pub memory_read_only: bool,
    /// `pvc.createIfNotExists`: let the server create a missing claim/named volume. Default
    /// `false` — the operator owns the volume, and a typo must not create storage.
    pub pvc_create_if_not_exists: bool,
    /// `pvc.deleteOnSandboxTermination`: remove a server-created volume with the sandbox.
    pub pvc_delete_on_termination: bool,
    /// `pvc.storage` (capacity request for an auto-created PVC).
    pub pvc_storage: Option<String>,
    /// `pvc.storageClass` for an auto-created PVC.
    pub pvc_storage_class: Option<String>,
    /// `pvc.accessModes` for an auto-created PVC.
    pub pvc_access_modes: Vec<String>,
    /// `$LIMES_TRANSCRIPT` injected into the sandbox environment at create time.
    pub transcript: Option<String>,
    /// Parsed `networkPolicy` create field. `None` = omit (server default).
    pub network_policy: Option<Value>,
    /// Pass-through for a secure runtime request, sent as
    /// `extensions["opensandbox.secureRuntime"]`.
    pub secure_runtime: Option<String>,
    /// Extra environment variables injected at create time (`env` map).
    pub env: Vec<(String, String)>,
    /// Extra sandbox metadata (`metadata` map); `name` defaults to `limes-session`.
    pub metadata: Vec<(String, String)>,
    /// CPU limit (`resourceLimits.cpu`).
    pub cpu: String,
    /// Memory limit (`resourceLimits.memory`), from `OPENSANDBOX_MEMORY_LIMIT`. Not to be
    /// confused with [`Self::memory`], the session memory volume's mount path.
    pub memory_limit: String,
    /// Sandbox auto-termination (`timeout`, seconds). `None` = manual cleanup.
    pub sandbox_timeout_s: Option<u64>,
    /// execd port used for endpoint resolution.
    pub execd_port: u16,
    /// Skip endpoint resolution and use this execd base URL (dev/PoC convenience).
    pub execd_endpoint_override: Option<String>,
    /// Optional `X-EXECD-ACCESS-TOKEN` for the execd plane.
    pub execd_token: Option<String>,
    /// How long to wait for `status.state == "Running"`.
    pub create_timeout: Duration,
    /// Delay between readiness polls.
    pub poll_interval: Duration,
    /// A configuration problem detected while parsing the environment. It is surfaced as a
    /// clear error at the first use instead of preventing construction (a diagnostic must be
    /// able to name a misconfigured backend).
    pub config_error: Option<String>,
}

impl Default for OpenSandboxConfig {
    fn default() -> Self {
        Self {
            endpoint: DEFAULT_ENDPOINT.to_string(),
            api_key: None,
            image: None,
            workdir: None,
            workdir_host: None,
            workdir_pvc: None,
            workdir_subpath: None,
            workdir_read_only: false,
            memory: None,
            memory_host: None,
            memory_dir: None,
            memory_pvc: None,
            memory_subpath: None,
            memory_read_only: false,
            pvc_create_if_not_exists: false,
            pvc_delete_on_termination: false,
            pvc_storage: None,
            pvc_storage_class: None,
            pvc_access_modes: Vec::new(),
            transcript: None,
            network_policy: None,
            secure_runtime: None,
            env: Vec::new(),
            metadata: Vec::new(),
            cpu: DEFAULT_CPU.to_string(),
            memory_limit: DEFAULT_MEMORY.to_string(),
            sandbox_timeout_s: Some(3600),
            execd_port: DEFAULT_EXECD_PORT,
            execd_endpoint_override: None,
            execd_token: None,
            create_timeout: Duration::from_secs(60),
            poll_interval: Duration::from_millis(100),
            config_error: None,
        }
    }
}

impl fmt::Debug for OpenSandboxConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OpenSandboxConfig")
            .field("endpoint", &self.endpoint)
            .field("api_key", &self.api_key.as_ref().map(|_| "<redacted>"))
            .field("image", &self.image)
            .field("workdir", &self.workdir)
            .field("workdir_host", &self.workdir_host)
            .field("workdir_pvc", &self.workdir_pvc)
            .field("workdir_subpath", &self.workdir_subpath)
            .field("workdir_read_only", &self.workdir_read_only)
            .field("memory", &self.memory)
            .field("memory_host", &self.memory_host)
            .field("memory_dir", &self.memory_dir)
            .field("memory_pvc", &self.memory_pvc)
            .field("memory_subpath", &self.memory_subpath)
            .field("memory_read_only", &self.memory_read_only)
            .field("pvc_create_if_not_exists", &self.pvc_create_if_not_exists)
            .field("pvc_delete_on_termination", &self.pvc_delete_on_termination)
            .field("pvc_storage", &self.pvc_storage)
            .field("pvc_storage_class", &self.pvc_storage_class)
            .field("pvc_access_modes", &self.pvc_access_modes)
            .field("transcript", &self.transcript)
            .field("network_policy", &self.network_policy)
            .field("secure_runtime", &self.secure_runtime)
            .field("env", &self.env)
            .field("metadata", &self.metadata)
            .field("cpu", &self.cpu)
            .field("memory_limit", &self.memory_limit)
            .field("sandbox_timeout_s", &self.sandbox_timeout_s)
            .field("execd_port", &self.execd_port)
            .field("execd_endpoint_override", &self.execd_endpoint_override)
            .field(
                "execd_token",
                &self.execd_token.as_ref().map(|_| "<redacted>"),
            )
            .field("create_timeout", &self.create_timeout)
            .field("poll_interval", &self.poll_interval)
            .field("config_error", &self.config_error)
            .finish()
    }
}

impl OpenSandboxConfig {
    /// A minimal explicit configuration: lifecycle endpoint + sandbox image, everything else
    /// defaulted.
    pub fn new(endpoint: impl Into<String>, image: impl Into<String>) -> Self {
        Self {
            endpoint: endpoint.into(),
            image: Some(image.into()),
            ..Self::default()
        }
    }

    /// Read the deployment configuration from the process environment.
    ///
    /// Volumes have exactly one backend per mount (see the module docs): a `host` bind mount,
    /// a `pvc` claim/named volume, or the legacy same-path host bind. Naming both a host path
    /// and a PVC for one volume is a configuration error.
    ///
    /// | variable | meaning | default |
    /// |---|---|---|
    /// | `OPENSANDBOX_ENDPOINT` | lifecycle base URL | `http://127.0.0.1:8080` |
    /// | `OPENSANDBOX_API_KEY` | lifecycle key | none |
    /// | `OPENSANDBOX_IMAGE` | sandbox image | none (required at create) |
    /// | `OPENSANDBOX_WORKDIR` | sandbox path of the workspace (mount path + `cwd`); the legacy host path when no host/PVC backend is named | none |
    /// | `OPENSANDBOX_WORKDIR_HOST` | host path for the workdir bind mount (host backend) | none |
    /// | `OPENSANDBOX_WORKDIR_PVC` | PVC / named volume for the workdir (pvc backend) | none |
    /// | `OPENSANDBOX_WORKDIR_SUBPATH` | subdirectory of the workdir backend to mount | none |
    /// | `OPENSANDBOX_WORKDIR_READ_ONLY` | mount the workdir read-only | `false` |
    /// | `OPENSANDBOX_MEMORY` | sandbox path of the session `memory/` volume | none |
    /// | `OPENSANDBOX_MEMORY_HOST` | host path for the memory bind mount (host backend) | none |
    /// | `OPENSANDBOX_MEMORY_PVC` | PVC / named volume for the memory volume (pvc backend) | none |
    /// | `OPENSANDBOX_MEMORY_SUBPATH` | subdirectory of the memory backend to mount | none |
    /// | `OPENSANDBOX_MEMORY_READ_ONLY` | mount the memory volume read-only | `false` |
    /// | `OPENSANDBOX_MEMORY_DIR` | legacy: host path for `memory/`, mounted at the same path | none |
    /// | `OPENSANDBOX_PVC_CREATE_IF_NOT_EXISTS` | let the server create a missing claim/named volume | `false` |
    /// | `OPENSANDBOX_PVC_DELETE_ON_TERMINATION` | delete a server-created volume with the sandbox | `false` |
    /// | `OPENSANDBOX_PVC_STORAGE` / `_STORAGE_CLASS` / `_ACCESS_MODES` | provisioning hints for auto-created PVCs; only sent with `_CREATE_IF_NOT_EXISTS=true` | none |
    /// | `OPENSANDBOX_NETWORK_POLICY` | JSON object, or `allow`/`deny` | none |
    /// | `OPENSANDBOX_SECURE_RUNTIME` | passes through to `extensions` | none |
    /// | `OPENSANDBOX_CPU` / `OPENSANDBOX_MEMORY_LIMIT` | resource limits | `500m` / `512Mi` |
    /// | `OPENSANDBOX_SANDBOX_TIMEOUT_S` | auto-termination; `0` = manual cleanup | `3600` |
    /// | `OPENSANDBOX_EXECD_PORT` | endpoint lookup port | `44772` |
    /// | `OPENSANDBOX_EXECD_ENDPOINT` | skip endpoint resolution | none |
    /// | `OPENSANDBOX_EXECD_TOKEN` | execd access token | none |
    /// | `OPENSANDBOX_CREATE_TIMEOUT_S` / `OPENSANDBOX_POLL_INTERVAL_MS` | readiness budget | `60` / `100` |
    /// | `LIMES_TRANSCRIPT` | injected as the sandbox's `$LIMES_TRANSCRIPT` | none |
    ///
    /// `OPENSANDBOX_MEMORY` used to be the `resourceLimits.memory` field; that is now
    /// `OPENSANDBOX_MEMORY_LIMIT`, and a quantity in `OPENSANDBOX_MEMORY` is reported as an
    /// invalid mount path instead of silently sizing the sandbox.
    ///
    /// A missing `OPENSANDBOX_IMAGE` is not an error here: it is reported at the first use so
    /// `limes doctor` can still name the backend. An unparseable network policy or an invalid
    /// volume configuration is recorded in `config_error` and reported the same way.
    pub fn from_env() -> Self {
        Self::from_lookup(|name| env_nonempty(name))
    }

    /// `from_env` with an injectable variable lookup, so the parser is testable without
    /// mutating the process environment (tests run in parallel in one process).
    fn from_lookup(mut lookup: impl FnMut(&str) -> Option<String>) -> Self {
        let mut config = Self::default();
        let mut errors: Vec<String> = Vec::new();

        if let Some(value) = lookup("OPENSANDBOX_ENDPOINT") {
            config.endpoint = value;
        }
        config.api_key = lookup("OPENSANDBOX_API_KEY");
        config.image = lookup("OPENSANDBOX_IMAGE");
        config.workdir = lookup("OPENSANDBOX_WORKDIR");
        config.workdir_host = lookup("OPENSANDBOX_WORKDIR_HOST");
        config.workdir_pvc = lookup("OPENSANDBOX_WORKDIR_PVC");
        config.workdir_subpath = lookup("OPENSANDBOX_WORKDIR_SUBPATH");
        config.workdir_read_only =
            env_flag(&mut lookup, "OPENSANDBOX_WORKDIR_READ_ONLY", &mut errors);
        config.memory = lookup("OPENSANDBOX_MEMORY");
        config.memory_host = lookup("OPENSANDBOX_MEMORY_HOST");
        config.memory_dir = lookup("OPENSANDBOX_MEMORY_DIR");
        config.memory_pvc = lookup("OPENSANDBOX_MEMORY_PVC");
        config.memory_subpath = lookup("OPENSANDBOX_MEMORY_SUBPATH");
        config.memory_read_only =
            env_flag(&mut lookup, "OPENSANDBOX_MEMORY_READ_ONLY", &mut errors);
        config.pvc_create_if_not_exists = env_flag(
            &mut lookup,
            "OPENSANDBOX_PVC_CREATE_IF_NOT_EXISTS",
            &mut errors,
        );
        config.pvc_delete_on_termination = env_flag(
            &mut lookup,
            "OPENSANDBOX_PVC_DELETE_ON_TERMINATION",
            &mut errors,
        );
        config.pvc_storage = lookup("OPENSANDBOX_PVC_STORAGE");
        config.pvc_storage_class = lookup("OPENSANDBOX_PVC_STORAGE_CLASS");
        config.pvc_access_modes = env_list(
            &mut lookup,
            &[
                "OPENSANDBOX_PVC_ACCESS_MODES",
                "OPENSANDBOX_PVC_ACCESS_MODE",
            ],
        );
        config.transcript = lookup("LIMES_TRANSCRIPT");
        config.secure_runtime = lookup("OPENSANDBOX_SECURE_RUNTIME");
        config.execd_endpoint_override = lookup("OPENSANDBOX_EXECD_ENDPOINT");
        config.execd_token = lookup("OPENSANDBOX_EXECD_TOKEN");

        if let Some(raw) = lookup("OPENSANDBOX_NETWORK_POLICY") {
            match parse_network_policy(&raw) {
                Ok(policy) => config.network_policy = Some(policy),
                Err(error) => errors.push(error),
            }
        }
        if let Some(value) = lookup("OPENSANDBOX_CPU") {
            config.cpu = value;
        }
        if let Some(value) = lookup("OPENSANDBOX_MEMORY_LIMIT") {
            config.memory_limit = value;
        }
        if let Some(raw) = lookup("OPENSANDBOX_SANDBOX_TIMEOUT_S") {
            match raw.parse::<u64>() {
                Ok(0) => config.sandbox_timeout_s = None,
                Ok(seconds) => config.sandbox_timeout_s = Some(seconds),
                Err(error) => errors.push(format!(
                    "OPENSANDBOX_SANDBOX_TIMEOUT_S must be a whole number of seconds: {error}"
                )),
            }
        }
        if let Some(raw) = lookup("OPENSANDBOX_EXECD_PORT") {
            match raw.parse::<u16>() {
                Ok(port) if port > 0 => config.execd_port = port,
                _ => errors.push(format!(
                    "OPENSANDBOX_EXECD_PORT must be a TCP port number, got {raw:?}"
                )),
            }
        }
        if let Some(raw) = lookup("OPENSANDBOX_CREATE_TIMEOUT_S") {
            match raw.parse::<u64>() {
                Ok(seconds) if seconds > 0 => config.create_timeout = Duration::from_secs(seconds),
                _ => errors.push(format!(
                    "OPENSANDBOX_CREATE_TIMEOUT_S must be a positive number of seconds, got {raw:?}"
                )),
            }
        }
        if let Some(raw) = lookup("OPENSANDBOX_POLL_INTERVAL_MS") {
            match raw.parse::<u64>() {
                Ok(ms) if ms > 0 => config.poll_interval = Duration::from_millis(ms),
                _ => errors.push(format!(
                    "OPENSANDBOX_POLL_INTERVAL_MS must be a positive number of milliseconds, got {raw:?}"
                )),
            }
        }

        // Cross-variable validation: the environment is the deployment surface, so an invalid
        // combination must be named once, clearly, at first use (see `create_body`).
        if let Err(error) = volume_specs(&config) {
            errors.push(error);
        }

        if !errors.is_empty() {
            config.config_error = Some(errors.join("; "));
        }
        config
    }

    /// The lifecycle API base: `endpoint` with one `/v1` suffix.
    pub fn lifecycle_base(&self) -> String {
        format!("{}/v1", self.endpoint.trim_end_matches('/'))
    }
}

fn env_nonempty(name: &str) -> Option<String> {
    std::env::var_os(name)
        .filter(|value| !value.is_empty())
        .map(|value| value.to_string_lossy().into_owned())
}

/// Parse a boolean environment variable; an unparseable value is a configuration error and
/// the default (`false`) applies until the error is reported at first use.
fn env_flag<F>(lookup: &mut F, name: &str, errors: &mut Vec<String>) -> bool
where
    F: FnMut(&str) -> Option<String>,
{
    let Some(raw) = lookup(name) else {
        return false;
    };
    match raw.trim().to_ascii_lowercase().as_str() {
        "1" | "true" | "yes" | "on" => true,
        "0" | "false" | "no" | "off" => false,
        _ => {
            errors.push(format!("{name} must be true/false, got {raw:?}"));
            false
        }
    }
}

/// Parse the first set variable from `names` as a comma-separated list.
fn env_list<F>(lookup: &mut F, names: &[&str]) -> Vec<String>
where
    F: FnMut(&str) -> Option<String>,
{
    let Some(raw) = names.iter().find_map(|name| lookup(name)) else {
        return Vec::new();
    };
    raw.split(',')
        .map(str::trim)
        .filter(|item| !item.is_empty())
        .map(str::to_string)
        .collect()
}

fn parse_network_policy(raw: &str) -> Result<Value, String> {
    let trimmed = raw.trim();
    match trimmed.to_ascii_lowercase().as_str() {
        "allow" | "allow-all" => Ok(json!({ "defaultAction": "allow" })),
        "deny" | "deny-all" => Ok(json!({ "defaultAction": "deny" })),
        _ => serde_json::from_str::<Value>(trimmed).map_err(|error| {
            format!(
                "OPENSANDBOX_NETWORK_POLICY must be JSON (a NetworkPolicy object) or \
                 allow/deny, got {trimmed:?}: {error}"
            )
        }),
    }
}

// ---------------------------------------------------------------------------
// Volumes: exactly one backend per mount
// ---------------------------------------------------------------------------

/// The data source of one lifecycle `volumes[]` entry.
#[derive(Debug, Clone, PartialEq, Eq)]
enum VolumeBackend {
    /// `host`: an absolute host path bind-mounted into the sandbox (the pre-PVC mode).
    Host { path: String },
    /// `pvc`: a platform-managed named volume (Kubernetes PVC or Docker named volume).
    Pvc(PvcVolume),
}

/// The `pvc` backend of a volume, mirroring the lifecycle schema's `PVC` object.
#[derive(Debug, Clone, PartialEq, Eq)]
struct PvcVolume {
    claim_name: String,
    create_if_not_exists: bool,
    delete_on_termination: bool,
    storage_class: Option<String>,
    storage: Option<String>,
    access_modes: Vec<String>,
}

/// One resolved `volumes[]` entry: the common mount settings plus its single backend.
#[derive(Debug, Clone, PartialEq, Eq)]
struct VolumeSpec {
    name: String,
    mount_path: String,
    sub_path: Option<String>,
    read_only: bool,
    backend: VolumeBackend,
}

impl VolumeSpec {
    /// The create-body JSON for this volume, exactly as `specs/sandbox-lifecycle.yml` models a
    /// `Volume`: `name`, exactly one of `host`/`pvc`, `mountPath`, and the optional common
    /// settings `subPath`/`readOnly`.
    fn to_json(&self) -> Value {
        let mut volume = Map::new();
        volume.insert("name".to_string(), Value::String(self.name.clone()));
        match &self.backend {
            VolumeBackend::Host { path } => {
                volume.insert("host".to_string(), json!({ "path": path }));
            }
            VolumeBackend::Pvc(pvc) => {
                let mut claim = Map::new();
                claim.insert(
                    "claimName".to_string(),
                    Value::String(pvc.claim_name.clone()),
                );
                claim.insert(
                    "createIfNotExists".to_string(),
                    Value::Bool(pvc.create_if_not_exists),
                );
                // Provisioning hints describe a volume the server is allowed to create; with
                // `createIfNotExists:false` they would only be ignored (and configuration
                // rejects them elsewhere), so they are sent on that path only.
                if pvc.create_if_not_exists {
                    if pvc.delete_on_termination {
                        claim.insert("deleteOnSandboxTermination".to_string(), Value::Bool(true));
                    }
                    if let Some(storage_class) = &pvc.storage_class {
                        claim.insert(
                            "storageClass".to_string(),
                            Value::String(storage_class.clone()),
                        );
                    }
                    if let Some(storage) = &pvc.storage {
                        claim.insert("storage".to_string(), Value::String(storage.clone()));
                    }
                    if !pvc.access_modes.is_empty() {
                        claim.insert("accessModes".to_string(), json!(pvc.access_modes));
                    }
                }
                volume.insert("pvc".to_string(), Value::Object(claim));
            }
        }
        volume.insert(
            "mountPath".to_string(),
            Value::String(self.mount_path.clone()),
        );
        if let Some(sub_path) = &self.sub_path {
            volume.insert("subPath".to_string(), Value::String(sub_path.clone()));
        }
        // `host` bodies have always carried `readOnly` explicitly; a `pvc` body leaves it out
        // at the schema default of false and only says so when the mount is read-only.
        match &self.backend {
            VolumeBackend::Host { .. } => {
                volume.insert("readOnly".to_string(), Value::Bool(self.read_only));
            }
            VolumeBackend::Pvc(_) if self.read_only => {
                volume.insert("readOnly".to_string(), Value::Bool(true));
            }
            VolumeBackend::Pvc(_) => {}
        }
        Value::Object(volume)
    }
}

/// The environment variable names and legacy rule for one volume.
struct VolumeVars {
    /// Fixed volume name in the create body (also validated as a DNS label).
    name: &'static str,
    /// Sandbox mount path variable.
    mount: &'static str,
    /// Explicit host-path variable.
    host: &'static str,
    /// PVC / named-volume variable.
    pvc: &'static str,
    /// Subdirectory variable.
    subpath: &'static str,
    /// Read-only mount variable.
    read_only: &'static str,
    /// True when `<mount>` alone still means "host path mounted at the same path", the
    /// pre-PVC behaviour of `OPENSANDBOX_WORKDIR`.
    legacy_same_path_host: bool,
}

/// Resolve the configured volumes, enforcing "exactly one backend per volume" and every
/// constraint the lifecycle schema puts on a `Volume`. An empty vector means "no volumes".
fn volume_specs(cfg: &OpenSandboxConfig) -> Result<Vec<VolumeSpec>, String> {
    if !cfg.pvc_create_if_not_exists
        && (cfg.pvc_delete_on_termination
            || cfg.pvc_storage.is_some()
            || cfg.pvc_storage_class.is_some()
            || !cfg.pvc_access_modes.is_empty())
    {
        return Err("OPENSANDBOX_PVC_STORAGE / OPENSANDBOX_PVC_STORAGE_CLASS / \
             OPENSANDBOX_PVC_ACCESS_MODES / OPENSANDBOX_PVC_DELETE_ON_TERMINATION only apply \
             when OPENSANDBOX_PVC_CREATE_IF_NOT_EXISTS=true: they describe a volume the server \
             is allowed to create, and the default is that the operator owns the claim"
            .to_string());
    }

    let mut volumes = Vec::new();
    if let Some(volume) = resolve_volume(
        &VolumeVars {
            name: "workdir",
            mount: "OPENSANDBOX_WORKDIR",
            host: "OPENSANDBOX_WORKDIR_HOST",
            pvc: "OPENSANDBOX_WORKDIR_PVC",
            subpath: "OPENSANDBOX_WORKDIR_SUBPATH",
            read_only: "OPENSANDBOX_WORKDIR_READ_ONLY",
            legacy_same_path_host: true,
        },
        cfg,
        cfg.workdir.as_deref(),
        cfg.workdir_host.as_deref(),
        cfg.workdir_pvc.as_deref(),
        cfg.workdir_subpath.as_deref(),
        cfg.workdir_read_only,
    )? {
        volumes.push(volume);
    }
    if let Some(volume) = resolve_volume(
        &VolumeVars {
            name: "memory",
            mount: "OPENSANDBOX_MEMORY",
            host: "OPENSANDBOX_MEMORY_HOST",
            pvc: "OPENSANDBOX_MEMORY_PVC",
            subpath: "OPENSANDBOX_MEMORY_SUBPATH",
            read_only: "OPENSANDBOX_MEMORY_READ_ONLY",
            legacy_same_path_host: false,
        },
        cfg,
        // The legacy `OPENSANDBOX_MEMORY_DIR` is both the host source and the mount path.
        cfg.memory.as_deref().or(cfg.memory_dir.as_deref()),
        cfg.memory_host.as_deref().or(cfg.memory_dir.as_deref()),
        cfg.memory_pvc.as_deref(),
        cfg.memory_subpath.as_deref(),
        cfg.memory_read_only,
    )? {
        volumes.push(volume);
    }
    Ok(volumes)
}

fn resolve_volume(
    vars: &VolumeVars,
    cfg: &OpenSandboxConfig,
    mount: Option<&str>,
    host: Option<&str>,
    pvc: Option<&str>,
    subpath: Option<&str>,
    read_only: bool,
) -> Result<Option<VolumeSpec>, String> {
    if mount.is_none() && host.is_none() && pvc.is_none() {
        if subpath.is_some() {
            return Err(format!(
                "{} is set but the {} volume has no mount: set {} and one of {} / {}",
                vars.subpath, vars.name, vars.mount, vars.host, vars.pvc
            ));
        }
        if read_only {
            return Err(format!(
                "{} is set but the {} volume has no mount: set {} and one of {} / {}",
                vars.read_only, vars.name, vars.mount, vars.host, vars.pvc
            ));
        }
        return Ok(None);
    }
    if host.is_some() && pvc.is_some() {
        return Err(format!(
            "{} and {} are both set for the {} volume; a volume has exactly one backend \
             (a host bind mount or a PVC/named volume, never both)",
            vars.host, vars.pvc, vars.name
        ));
    }
    let backend_var = if pvc.is_some() { vars.pvc } else { vars.host };
    let mount = mount.ok_or_else(|| {
        format!(
            "{backend_var} is set for the {} volume but {} (the sandbox mount path) is missing; \
             a volume needs an absolute mount path inside the sandbox",
            vars.name, vars.mount
        )
    })?;
    validate_mount_path(vars.mount, mount)?;
    let sub_path = match subpath {
        Some(value) => {
            validate_sub_path(vars.subpath, value)?;
            Some(value.to_string())
        }
        None => None,
    };
    validate_volume_name(vars.name)?;

    let backend = match (host, pvc) {
        (Some(path), None) => {
            validate_host_path(vars.host, path)?;
            VolumeBackend::Host {
                path: path.to_string(),
            }
        }
        (None, Some(claim_name)) => {
            validate_claim_name(vars.pvc, claim_name)?;
            VolumeBackend::Pvc(PvcVolume {
                claim_name: claim_name.to_string(),
                create_if_not_exists: cfg.pvc_create_if_not_exists,
                delete_on_termination: cfg.pvc_delete_on_termination,
                storage_class: cfg.pvc_storage_class.clone(),
                storage: cfg.pvc_storage.clone(),
                access_modes: cfg.pvc_access_modes.clone(),
            })
        }
        (None, None) => {
            if !vars.legacy_same_path_host {
                return Err(format!(
                    "{} is set but the {} volume has no backend: set {} (a host path) or {} \
                     (a PVC/named volume){}",
                    vars.mount,
                    vars.name,
                    vars.host,
                    vars.pvc,
                    if vars.name == "memory" {
                        ", or the legacy OPENSANDBOX_MEMORY_DIR"
                    } else {
                        ""
                    }
                ));
            }
            // Backward compatibility: before the PVC mode `OPENSANDBOX_WORKDIR` was a host
            // path bind-mounted at the same path.
            VolumeBackend::Host {
                path: mount.to_string(),
            }
        }
        (Some(_), Some(_)) => unreachable!("both backends rejected above"),
    };

    Ok(Some(VolumeSpec {
        name: vars.name.to_string(),
        mount_path: mount.to_string(),
        sub_path,
        read_only,
        backend,
    }))
}

/// The schema says a volume `name` is a DNS label (max 63); this client sends the fixed names
/// `workdir` and `memory`, so a failure here is an internal bug, not user input.
fn validate_volume_name(value: &str) -> Result<(), String> {
    if is_dns_label(value, 63) {
        Ok(())
    } else {
        Err(format!(
            "internal error: volume name {value:?} is not a valid DNS label"
        ))
    }
}

/// `mountPath` must be absolute and free of `.` / `..` components (which a runtime would
/// resolve, silently mounting somewhere other than the path the operator wrote).
fn validate_mount_path(var: &str, value: &str) -> Result<(), String> {
    if !value.starts_with('/') {
        // `OPENSANDBOX_MEMORY` used to be the resource-limit variable; say so where a
        // quantity-shaped value lands here.
        let hint = if var == "OPENSANDBOX_MEMORY" {
            "; the memory resource limit is OPENSANDBOX_MEMORY_LIMIT"
        } else {
            ""
        };
        return Err(format!(
            "{var} must be an absolute sandbox path (starting with '/'), got {value:?}{hint}"
        ));
    }
    if value.contains('\0') {
        return Err(format!("{var} must not contain a NUL byte"));
    }
    if has_dot_component(value) {
        return Err(format!(
            "{var} must not contain '.' or '..' path components, got {value:?}"
        ));
    }
    Ok(())
}

/// `subPath` is a relative path below the backend with no `..` components.
fn validate_sub_path(var: &str, value: &str) -> Result<(), String> {
    if value.is_empty() {
        return Err(format!("{var} must not be empty"));
    }
    if value.starts_with('/') {
        return Err(format!(
            "{var} must be a relative path below the volume, got {value:?}"
        ));
    }
    if value.contains('\0') {
        return Err(format!("{var} must not contain a NUL byte"));
    }
    if value
        .split('/')
        .any(|component| component.is_empty() || component == "." || component == "..")
    {
        return Err(format!(
            "{var} must not contain '.', '..', empty or '//' components, got {value:?}"
        ));
    }
    Ok(())
}

/// A `host` backend path must be absolute (Unix, or a Windows drive) and free of `..`.
fn validate_host_path(var: &str, value: &str) -> Result<(), String> {
    let bytes = value.as_bytes();
    let windows_drive = bytes.len() >= 3
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && (bytes[2] == b'/' || bytes[2] == b'\\');
    if !value.starts_with('/') && !windows_drive {
        return Err(format!(
            "{var} must be an absolute host path, got {value:?}"
        ));
    }
    if value.contains('\0') {
        return Err(format!("{var} must not contain a NUL byte"));
    }
    if value.split(['/', '\\']).any(|part| part == "..") {
        return Err(format!(
            "{var} must not contain '..' path components, got {value:?}"
        ));
    }
    Ok(())
}

/// A `pvc.claimName` is a DNS label: in Kubernetes a PVC name (the schema's pattern is the
/// label pattern, with a 253-character cap), in Docker a named volume.
fn validate_claim_name(var: &str, value: &str) -> Result<(), String> {
    if is_dns_label(value, 253) {
        return Ok(());
    }
    Err(format!(
        "{var} must be a DNS label (lowercase letters, digits and '-', starting and ending \
         with an alphanumeric; in Kubernetes the PersistentVolumeClaim name), got {value:?}"
    ))
}

fn is_dns_label(value: &str, max_len: usize) -> bool {
    let bytes = value.as_bytes();
    let alnum = |byte: &u8| byte.is_ascii_lowercase() || byte.is_ascii_digit();
    !bytes.is_empty()
        && bytes.len() <= max_len
        && alnum(&bytes[0])
        && alnum(&bytes[bytes.len() - 1])
        && bytes.iter().all(|byte| alnum(byte) || *byte == b'-')
}

fn has_dot_component(value: &str) -> bool {
    value
        .split('/')
        .any(|component| component == "." || component == "..")
}

// ---------------------------------------------------------------------------
// The client
// ---------------------------------------------------------------------------

/// One resolved sandbox: its lifecycle id and the execd data-plane coordinates.
#[derive(Debug, Clone)]
struct Session {
    id: String,
    /// `scheme://host[:port][/path]`, no trailing slash.
    execd_base: String,
    /// Headers the endpoint lookup said every execd request needs (e.g. secure access).
    execd_headers: Vec<(String, String)>,
}

/// A background command handle; the client's table is the WIT `tasks` namespace.
#[derive(Debug, Clone)]
struct TaskHandle {
    local_id: u32,
    remote_id: String,
    state: TaskState,
    at: String,
}

#[derive(Debug, Default)]
struct Lifecycle {
    session: Option<Session>,
    deleted: bool,
}

struct Inner {
    cfg: OpenSandboxConfig,
    started: Instant,
    create_lock: tokio::sync::Mutex<()>,
    lifecycle: Mutex<Lifecycle>,
    tasks: Mutex<Vec<TaskHandle>>,
    /// Foreground `POST /command` execution ids currently streaming, so `cancel_session` can
    /// interrupt them too (a background handle is in `tasks`; a foreground run is not).
    inflight: Arc<InflightRegistry>,
    next_task: AtomicU32,
    drop_delete_started: AtomicBool,
}

/// The OpenSandbox backend: a lazy lifecycle plus the execd data plane.
///
/// One instance serves one host session. It creates at most one sandbox (on first use) and
/// deletes it on `cancel_session`, `destroy`, or when the last handle is dropped. Cheap to
/// move into a `BoxFuture`; internally everything shared is behind an `Arc`.
pub struct OpenSandboxSandbox {
    inner: Arc<Inner>,
}

impl fmt::Debug for OpenSandboxSandbox {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("OpenSandboxSandbox")
            .field("endpoint", &self.inner.cfg.endpoint)
            .field("sandbox_id", &self.sandbox_id())
            .finish()
    }
}

impl OpenSandboxSandbox {
    /// Build a backend from an explicit configuration.
    pub fn new(config: OpenSandboxConfig) -> Self {
        Self {
            inner: Arc::new(Inner {
                cfg: config,
                started: Instant::now(),
                create_lock: tokio::sync::Mutex::new(()),
                lifecycle: Mutex::new(Lifecycle::default()),
                tasks: Mutex::new(Vec::new()),
                inflight: Arc::new(InflightRegistry::default()),
                next_task: AtomicU32::new(0),
                drop_delete_started: AtomicBool::new(false),
            }),
        }
    }

    /// Build a backend from the process environment; see [`OpenSandboxConfig::from_env`].
    pub fn from_env() -> Self {
        Self::new(OpenSandboxConfig::from_env())
    }

    /// The configuration this client was built with (keys redacted by `Debug`).
    pub fn config(&self) -> &OpenSandboxConfig {
        &self.inner.cfg
    }

    /// The lifecycle sandbox id, once the lazy create has finished.
    pub fn sandbox_id(&self) -> Option<String> {
        snapshot(&self.inner).map(|session| session.id)
    }

    /// The resolved execd base URL, once the sandbox exists.
    pub fn execd_base_url(&self) -> Option<String> {
        snapshot(&self.inner).map(|session| session.execd_base)
    }

    /// Delete the sandbox now. Idempotent: an already-deleted sandbox is `Ok(())`.
    ///
    /// This is the deterministic teardown; `Drop` is the best-effort fallback.
    pub fn destroy(&self) -> BoxFuture<'_, SandboxResult<()>> {
        let inner = self.inner.clone();
        Box::pin(async move {
            let Some(session) = snapshot(&inner) else {
                return Ok(());
            };
            let cfg = inner.cfg.clone();
            let id = session.id.clone();
            run_blocking(move || delete_sandbox_blocking(&cfg, &id)).await?;
            let mut lifecycle = inner.lifecycle.lock().expect("lifecycle mutex");
            lifecycle.session = None;
            lifecycle.deleted = true;
            Ok(())
        })
    }

    /// Read one background command's log page and the cursor for the next read.
    ///
    /// The `at` gap (see the module docs) means this is how a host reads a remote task's
    /// output; `cursor` is the value from the previous call.
    pub fn task_logs(
        &self,
        id: u32,
        cursor: Option<u64>,
    ) -> BoxFuture<'_, SandboxResult<(String, Option<u64>)>> {
        let inner = self.inner.clone();
        Box::pin(async move {
            let remote = {
                let tasks = inner.tasks.lock().expect("task table");
                tasks
                    .iter()
                    .find(|task| task.local_id == id)
                    .map(|task| task.remote_id.clone())
                    .ok_or_else(|| unknown_task(id))?
            };
            let session = ensure_ready(&inner).await?;
            let cfg = inner.cfg.clone();
            run_blocking(move || logs_blocking(&cfg, &session, &remote, cursor)).await
        })
    }
}

impl Drop for OpenSandboxSandbox {
    fn drop(&mut self) {
        let Some(session) = snapshot(&self.inner) else {
            return;
        };
        if self.inner.drop_delete_started.swap(true, Ordering::SeqCst) {
            return;
        }
        // `destroy`/`cancel_session` already cleared the session; the atomic above covers the
        // case where two clones raced (this type is not `Clone`, but options remain).
        {
            let mut lifecycle = self.inner.lifecycle.lock().expect("lifecycle mutex");
            if lifecycle.deleted {
                return;
            }
            lifecycle.deleted = true;
            lifecycle.session = None;
        }
        let cfg = self.inner.cfg.clone();
        let id = session.id;
        // Best effort: a tokio task when there is a runtime, otherwise a plain thread. The
        // DELETE is idempotent and the server also has TTL as a last resort.
        if tokio::runtime::Handle::try_current().is_ok() {
            tokio::spawn(async move {
                let _ =
                    tokio::task::spawn_blocking(move || delete_sandbox_blocking(&cfg, &id)).await;
            });
        } else {
            std::thread::spawn(move || {
                let _ = delete_sandbox_blocking(&cfg, &id);
            });
        }
    }
}

fn shell_disabled() -> SandboxError {
    SandboxError::Unavailable(
        "shell is disabled for this session; the operator must grant shell explicitly at launch"
            .to_string(),
    )
}

impl Sandbox for OpenSandboxSandbox {
    fn execute(&self, shell: String, timeout_s: u32) -> BoxFuture<'_, SandboxResult<ExecResult>> {
        if !crate::agent_host::shell_permitted(&shell) {
            return Box::pin(async { Err(shell_disabled()) });
        }
        let inner = self.inner.clone();
        Box::pin(
            async move { execute_foreground(&inner, shell, timeout_s, Vec::new(), None).await },
        )
    }

    fn execute_until(
        &self,
        shell: String,
        timeout_s: u32,
        stop_on: Vec<String>,
        hang_s: Option<u32>,
    ) -> BoxFuture<'_, SandboxResult<ExecResult>> {
        if !crate::agent_host::shell_permitted(&shell) {
            return Box::pin(async { Err(shell_disabled()) });
        }
        let inner = self.inner.clone();
        Box::pin(async move { execute_foreground(&inner, shell, timeout_s, stop_on, hang_s).await })
    }

    fn execute_stream(
        &self,
        shell: String,
        timeout_s: u32,
        hang_s: Option<u32>,
    ) -> BoxFuture<'_, SandboxResult<CommandStream>> {
        if !crate::agent_host::shell_permitted(&shell) {
            return Box::pin(async { Err(shell_disabled()) });
        }
        let inner = self.inner.clone();
        Box::pin(async move { execute_stream_foreground(&inner, shell, timeout_s, hang_s).await })
    }

    fn execute_many(
        &self,
        commands: Vec<Command>,
    ) -> BoxFuture<'_, Vec<SandboxResult<ExecResult>>> {
        if commands
            .iter()
            .any(|command| !crate::agent_host::shell_permitted(&command.shell))
        {
            return Box::pin(async move {
                commands
                    .into_iter()
                    .map(|_| Err(shell_disabled()))
                    .collect()
            });
        }
        let inner = self.inner.clone();
        Box::pin(async move {
            // One task per command: the lazy create is serialised by `create_lock`, the
            // commands themselves run concurrently. Results keep input order.
            let mut handles = Vec::with_capacity(commands.len());
            for command in commands {
                let inner = inner.clone();
                handles.push(tokio::spawn(async move {
                    execute_foreground(&inner, command.shell, command.timeout_s, Vec::new(), None)
                        .await
                }));
            }
            let mut results = Vec::with_capacity(handles.len());
            for handle in handles {
                results.push(match handle.await {
                    Ok(result) => result,
                    Err(error) => Err(SandboxError::Unavailable(format!(
                        "OpenSandbox command task failed: {error}"
                    ))),
                });
            }
            results
        })
    }

    fn spawn(&self, spec: SpawnSpec) -> BoxFuture<'_, SandboxResult<Task>> {
        if spec.kind == TaskKind::Shell && !crate::agent_host::shell_permitted(&spec.spec) {
            return Box::pin(async { Err(shell_disabled()) });
        }
        let inner = self.inner.clone();
        Box::pin(async move {
            if let Err(error) = spec.validate() {
                return Err(error);
            }
            if spec.kind != TaskKind::Shell {
                return Err(SandboxError::Unsupported(
                    "OpenSandbox runs shell commands only; agent tasks need a host wasmtime \
                     instance and stay local"
                        .to_string(),
                ));
            }
            let session = ensure_ready(&inner).await?;
            let cfg = inner.cfg.clone();
            let spec_for_spawn = spec.clone();
            let remote =
                run_blocking(move || spawn_background_blocking(&cfg, &session, &spec_for_spawn))
                    .await?;
            let id = inner.next_task.fetch_add(1, Ordering::SeqCst) + 1;
            let at = remote.at.clone();
            let task = Task {
                id,
                kind: TaskKind::Shell,
                state: TaskState::Running,
                at: at.clone(),
            };
            inner.tasks.lock().expect("task table").push(TaskHandle {
                local_id: id,
                remote_id: remote.remote_id,
                state: TaskState::Running,
                at,
            });
            Ok(task)
        })
    }

    fn poll(&self, id: u32) -> BoxFuture<'_, SandboxResult<TaskState>> {
        let inner = self.inner.clone();
        Box::pin(async move { poll_state(&inner, id).await })
    }

    fn wait(&self, id: u32, timeout_s: u32) -> BoxFuture<'_, SandboxResult<TaskState>> {
        let inner = self.inner.clone();
        Box::pin(async move {
            let deadline = Instant::now() + Duration::from_secs(u64::from(timeout_s));
            loop {
                let state = poll_state(&inner, id).await?;
                if state.is_terminal() || Instant::now() >= deadline {
                    return Ok(state);
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
        })
    }

    fn cancel(&self, id: u32) -> BoxFuture<'_, SandboxResult<TaskState>> {
        let inner = self.inner.clone();
        Box::pin(async move {
            let existing = {
                let tasks = inner.tasks.lock().expect("task table");
                tasks
                    .iter()
                    .find(|task| task.local_id == id)
                    .cloned()
                    .ok_or_else(|| unknown_task(id))?
            };
            if existing.state.is_terminal() {
                return Ok(existing.state);
            }
            let session = ensure_ready(&inner).await?;
            let cfg = inner.cfg.clone();
            let remote = existing.remote_id.clone();
            // A failed interrupt still moves the handle to `cancelled`: the caller asked for
            // it and a backend that cannot report the kill must not pretend the task runs.
            let _ = run_blocking(move || interrupt_blocking(&cfg, &session, &remote)).await;
            let mut tasks = inner.tasks.lock().expect("task table");
            if let Some(task) = tasks.iter_mut().find(|task| task.local_id == id) {
                task.state = TaskState::Cancelled;
            }
            Ok(TaskState::Cancelled)
        })
    }

    fn all(&self) -> BoxFuture<'_, SandboxResult<Vec<Task>>> {
        let inner = self.inner.clone();
        Box::pin(async move {
            let tasks = inner.tasks.lock().expect("task table");
            Ok(tasks
                .iter()
                .map(|task| Task {
                    id: task.local_id,
                    kind: TaskKind::Shell,
                    state: task.state.clone(),
                    at: task.at.clone(),
                })
                .collect())
        })
    }

    fn cancel_session(&self) -> BoxFuture<'_, SandboxResult<usize>> {
        let inner = self.inner.clone();
        Box::pin(async move {
            let Some(session) = snapshot(&inner) else {
                return Ok(0);
            };
            let mut running: Vec<String> = {
                let tasks = inner.tasks.lock().expect("task table");
                tasks
                    .iter()
                    .filter(|task| !task.state.is_terminal())
                    .map(|task| task.remote_id.clone())
                    .collect()
            };
            // A foreground `execute` is streaming, not a table handle: interrupt it too, or a
            // human stop would leave it running until the sandbox is deleted.
            let foreground: Vec<String> = inner.inflight.running();
            running.extend(foreground.iter().cloned());
            let mut cancelled = 0usize;
            for remote in running {
                // A foreground execution has no table entry: mark it so its reader can tell
                // "the host interrupted this" from "the stream broke".
                inner.inflight.mark_interrupted(&remote);
                let cfg = inner.cfg.clone();
                let session = session.clone();
                if run_blocking(move || interrupt_blocking(&cfg, &session, &remote))
                    .await
                    .is_ok()
                {
                    cancelled += 1;
                }
            }
            {
                let mut tasks = inner.tasks.lock().expect("task table");
                for task in tasks.iter_mut() {
                    if !task.state.is_terminal() {
                        task.state = TaskState::Cancelled;
                    }
                }
            }
            // Interrupt only. Destroying the sandbox here would make every `limes stop`
            // reset the session (installed tools, in-progress files) and force a cold
            // create on the next command; the host's Drop is the session-end teardown.
            Ok(cancelled)
        })
    }

    fn ping(&self) -> BoxFuture<'_, SandboxResult<ServerInfo>> {
        let inner = self.inner.clone();
        Box::pin(async move {
            // Never create a sandbox just to answer a health check: check the control plane,
            // and the data plane only when this session already owns a sandbox.
            let cfg = inner.cfg.clone();
            run_blocking(move || lifecycle_reachable_blocking(&cfg)).await?;
            if let Some(session) = snapshot(&inner) {
                let cfg = inner.cfg.clone();
                run_blocking(move || execd_ping_blocking(&cfg, &session)).await?;
            }
            Ok(ServerInfo {
                version: protocol::VERSION,
                transport: SANDBOX_LABEL.to_string(),
                session: None,
                uptime_ms: inner.started.elapsed().as_millis() as u64,
            })
        })
    }

    fn capabilities(&self) -> SandboxCapabilities {
        capabilities_for(&self.inner.cfg)
    }

    fn label(&self) -> &'static str {
        SANDBOX_LABEL
    }

    fn describe(&self) -> String {
        match self.sandbox_id() {
            Some(id) => format!("{SANDBOX_LABEL}:{} (sandbox {id})", self.inner.cfg.endpoint),
            None => format!("{SANDBOX_LABEL}:{}", self.inner.cfg.endpoint),
        }
    }
}

/// What this provider deployment can honour, from the configuration alone.
///
/// Conservative in the sense that matters: the flags are only set when the adapter really
/// implements the behaviour, and `isolation` is `Container` unless the operator named a
/// secure runtime. It is the same value for the provider (before a session exists) and the
/// session it opens.
pub fn capabilities_for(cfg: &OpenSandboxConfig) -> SandboxCapabilities {
    // Only claim volume support when at least one volume actually resolves; an invalid volume
    // configuration must not be advertised as a capability.
    let mounted = volume_specs(cfg)
        .map(|volumes| !volumes.is_empty())
        .unwrap_or(false);
    SandboxCapabilities {
        // `execute_until` matches `stop_on` against the live SSE stream.
        supports_streaming: true,
        // execd's interrupt targets the process group, so a cancel kills the tree.
        supports_kill_group: true,
        // One sandbox serves every command: files persist for the session.
        supports_persistent_fs: true,
        // Only claim volumes when a mount was configured; otherwise the host would have to
        // copy the workspace in.
        supports_volume: mounted,
        // Native execd background commands + status/log cursor.
        supports_background_tasks: true,
        // No pool/template path in this client.
        supports_warm_pool: false,
        isolation: isolation_for(cfg.secure_runtime.as_deref()),
        // execd takes a millisecond timeout with no documented ceiling; the host's own
        // `LIMES_MAX_COMMAND_TIMEOUT` stays the authority.
        max_timeout_s: None,
        // The client caps the reply so a huge command cannot exhaust host memory.
        max_output_bytes: Some(MAX_OUTPUT_BYTES),
    }
}

/// `OPENSANDBOX_SECURE_RUNTIME` -> the isolation the operator asked the *server* for.
fn isolation_for(secure_runtime: Option<&str>) -> Isolation {
    match secure_runtime
        .map(str::trim)
        .map(str::to_ascii_lowercase)
        .as_deref()
    {
        None | Some("") | Some("container") | Some("runc") => Isolation::Container,
        Some("gvisor") | Some("runsc") => Isolation::Gvisor,
        Some("kata") | Some("kata-qemu") | Some("kata-clh") => Isolation::Kata,
        // Kata-Firecracker and friends are microVM-backed sandboxes.
        Some("firecracker") | Some("kata-fc") | Some("microvm") => Isolation::Microvm,
        Some(_) => Isolation::Unknown,
    }
}

/// The provider seam: one OpenSandbox sandbox per host session.
///
/// [`SandboxProvider::open`] probes the lifecycle control plane (a bounded `GET`, no sandbox
/// created) and hands back the lazy [`OpenSandboxSandbox`], so an unreachable control plane
/// fails the session at startup instead of on its first command. The sandbox object itself is
/// still created on first use, which keeps `limes doctor` and a no-command session free.
#[derive(Debug, Clone)]
pub struct OpenSandboxProvider {
    cfg: OpenSandboxConfig,
}

impl OpenSandboxProvider {
    /// Build a provider from an explicit configuration.
    pub fn new(config: OpenSandboxConfig) -> Self {
        Self { cfg: config }
    }

    /// Build a provider from the process environment; see [`OpenSandboxConfig::from_env`].
    pub fn from_env() -> Self {
        Self::new(OpenSandboxConfig::from_env())
    }

    /// The configuration this provider was built with (keys redacted by `Debug`).
    pub fn config(&self) -> &OpenSandboxConfig {
        &self.cfg
    }
}

impl SandboxProvider for OpenSandboxProvider {
    fn label(&self) -> &'static str {
        SANDBOX_LABEL
    }

    fn capabilities(&self) -> SandboxCapabilities {
        capabilities_for(&self.cfg)
    }

    fn open(&self) -> BoxFuture<'_, SandboxResult<SandboxSession>> {
        let cfg = self.cfg.clone();
        Box::pin(async move {
            let sandbox = OpenSandboxSandbox::new(cfg);
            // Startup probe only: reachable + authorised. It does not create the sandbox.
            sandbox.ping().await?;
            Ok(Arc::new(sandbox) as SandboxSession)
        })
    }

    fn describe(&self) -> String {
        format!("{SANDBOX_LABEL}:{}", self.cfg.endpoint)
    }
}

// ---------------------------------------------------------------------------
// Lazy lifecycle
// ---------------------------------------------------------------------------

fn snapshot(inner: &Arc<Inner>) -> Option<Session> {
    inner
        .lifecycle
        .lock()
        .expect("lifecycle mutex")
        .session
        .clone()
}

async fn ensure_ready(inner: &Arc<Inner>) -> SandboxResult<Session> {
    if let Some(session) = snapshot(inner) {
        return Ok(session);
    }
    if let Some(error) = &inner.cfg.config_error {
        return Err(SandboxError::Unavailable(error.clone()));
    }
    // Serialise creation: concurrent `execute_many` calls all wait on the same sandbox.
    let _guard = inner.create_lock.lock().await;
    if let Some(session) = snapshot(inner) {
        return Ok(session);
    }
    let cfg = inner.cfg.clone();
    let session = run_blocking(move || create_sandbox_blocking(&cfg)).await?;
    let mut lifecycle = inner.lifecycle.lock().expect("lifecycle mutex");
    lifecycle.session = Some(session.clone());
    lifecycle.deleted = false;
    Ok(session)
}

fn create_sandbox_blocking(cfg: &OpenSandboxConfig) -> SandboxResult<Session> {
    let body = create_body(cfg)?;
    let url = format!("{}/sandboxes", cfg.lifecycle_base());
    let response = http_call(
        cfg,
        "POST",
        &url,
        &lifecycle_headers(cfg),
        Some(&body),
        CREATE_REQUEST_TIMEOUT,
        "lifecycle",
    )?;
    if !matches!(response.status, 200 | 201 | 202) {
        return Err(status_error(
            "lifecycle",
            response.status,
            "creating the sandbox",
            &response.body,
        ));
    }
    let created = parse_json(&response, "the create-sandbox response")?;
    let id = created
        .get("id")
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| {
            SandboxError::Wire(protocol::WireError::protocol(
                "the OpenSandbox create response has no \"id\"",
            ))
        })?
        .to_string();

    wait_until_running(cfg, &id)?;
    resolve_execd(cfg, &id)
}

fn wait_until_running(cfg: &OpenSandboxConfig, id: &str) -> SandboxResult<()> {
    let url = format!("{}/sandboxes/{}", cfg.lifecycle_base(), path_segment(id));
    let deadline = Instant::now() + cfg.create_timeout;
    loop {
        let response = http_call(
            cfg,
            "GET",
            &url,
            &lifecycle_headers(cfg),
            None,
            TABLE_TIMEOUT,
            "lifecycle",
        )?;
        match response.status {
            200 => {
                let sandbox = parse_json(&response, "the get-sandbox response")?;
                let status = sandbox.get("status").cloned().unwrap_or(Value::Null);
                let state = status
                    .get("state")
                    .and_then(Value::as_str)
                    .unwrap_or("unknown")
                    .to_string();
                if state.eq_ignore_ascii_case("Running") {
                    return Ok(());
                }
                if state.eq_ignore_ascii_case("Failed")
                    || state.eq_ignore_ascii_case("Terminated")
                    || state.eq_ignore_ascii_case("Stopping")
                {
                    let reason = status
                        .get("reason")
                        .and_then(Value::as_str)
                        .unwrap_or("no reason");
                    let message = status
                        .get("message")
                        .and_then(Value::as_str)
                        .unwrap_or("no message");
                    return Err(SandboxError::Unavailable(format!(
                        "OpenSandbox sandbox {id} is {state} (reason: {reason}): {message}"
                    )));
                }
                if Instant::now() >= deadline {
                    return Err(SandboxError::Unavailable(format!(
                        "OpenSandbox sandbox {id} did not reach Running within {:?} \
                         (last state: {state})",
                        cfg.create_timeout
                    )));
                }
            }
            404 => {
                return Err(SandboxError::Unavailable(format!(
                    "OpenSandbox sandbox {id} disappeared while it was provisioning"
                )))
            }
            status => {
                return Err(status_error(
                    "lifecycle",
                    status,
                    "polling sandbox readiness",
                    &response.body,
                ))
            }
        }
        std::thread::sleep(cfg.poll_interval);
    }
}

fn resolve_execd(cfg: &OpenSandboxConfig, id: &str) -> SandboxResult<Session> {
    if let Some(override_base) = &cfg.execd_endpoint_override {
        return Ok(Session {
            id: id.to_string(),
            execd_base: override_base.trim_end_matches('/').to_string(),
            execd_headers: execd_headers(cfg, &[]),
        });
    }
    let url = format!(
        "{}/sandboxes/{}/endpoints/{}",
        cfg.lifecycle_base(),
        path_segment(id),
        cfg.execd_port
    );
    let response = http_call(
        cfg,
        "GET",
        &url,
        &lifecycle_headers(cfg),
        None,
        TABLE_TIMEOUT,
        "lifecycle",
    )?;
    if response.status != 200 {
        return Err(status_error(
            "lifecycle",
            response.status,
            &format!("resolving the execd endpoint on port {}", cfg.execd_port),
            &response.body,
        ));
    }
    let endpoint = parse_json(&response, "the endpoint-resolution response")?;
    let address = endpoint
        .get("endpoint")
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .ok_or_else(|| {
            SandboxError::Wire(protocol::WireError::protocol(
                "the endpoint-resolution response has no \"endpoint\"",
            ))
        })?;
    let scheme = if cfg.endpoint.trim_start().starts_with("https://") {
        "https"
    } else {
        "http"
    };
    let execd_base = if address.starts_with("http://") || address.starts_with("https://") {
        address.trim_end_matches('/').to_string()
    } else {
        format!("{scheme}://{}", address.trim_end_matches('/'))
    };
    let endpoint_headers: Vec<(String, String)> = endpoint
        .get("headers")
        .and_then(Value::as_object)
        .map(|headers| {
            headers
                .iter()
                .filter_map(|(name, value)| {
                    value
                        .as_str()
                        .map(|value| (name.clone(), value.to_string()))
                })
                .collect()
        })
        .unwrap_or_default();
    if !execd_base.contains("://") {
        return Err(SandboxError::Wire(protocol::WireError::protocol(format!(
            "the endpoint-resolution response is not a usable URL: {execd_base:?}"
        ))));
    }
    Ok(Session {
        id: id.to_string(),
        execd_base,
        execd_headers: execd_headers(cfg, &endpoint_headers),
    })
}

fn create_body(cfg: &OpenSandboxConfig) -> SandboxResult<Value> {
    if let Some(error) = &cfg.config_error {
        return Err(SandboxError::Unavailable(error.clone()));
    }
    let image = cfg.image.as_deref().filter(|value| !value.is_empty());
    let image = image.ok_or_else(|| {
        SandboxError::Unavailable(
            "OPENSANDBOX_IMAGE is not set; OpenSandbox needs an image with execd injected \
             (see deploy/opensandbox/)"
                .to_string(),
        )
    })?;

    let mut env = Map::new();
    if let Some(transcript) = &cfg.transcript {
        env.insert(
            "LIMES_TRANSCRIPT".to_string(),
            Value::String(transcript.clone()),
        );
    }
    for (name, value) in &cfg.env {
        env.insert(name.clone(), Value::String(value.clone()));
    }

    let mut metadata = Map::new();
    metadata.insert(
        "name".to_string(),
        Value::String("limes-session".to_string()),
    );
    for (name, value) in &cfg.metadata {
        metadata.insert(name.clone(), Value::String(value.clone()));
    }

    let mut body = Map::new();
    body.insert("image".to_string(), json!({ "uri": image }));
    // Required with `image`; keeps the sandbox container alive while execd is injected and
    // the real commands run through execd.
    body.insert("entrypoint".to_string(), json!(["tail", "-f", "/dev/null"]));
    body.insert(
        "resourceLimits".to_string(),
        json!({ "cpu": cfg.cpu, "memory": cfg.memory_limit }),
    );
    body.insert("env".to_string(), Value::Object(env));
    body.insert("metadata".to_string(), Value::Object(metadata));
    if let Some(timeout) = cfg.sandbox_timeout_s {
        body.insert("timeout".to_string(), json!(timeout));
    }

    let volumes = volume_specs(cfg).map_err(|error| {
        SandboxError::Unavailable(format!("invalid OpenSandbox volume configuration: {error}"))
    })?;
    if !volumes.is_empty() {
        body.insert(
            "volumes".to_string(),
            Value::Array(volumes.iter().map(VolumeSpec::to_json).collect()),
        );
    }
    if let Some(policy) = &cfg.network_policy {
        body.insert("networkPolicy".to_string(), policy.clone());
    }
    if let Some(runtime) = &cfg.secure_runtime {
        // There is no per-create secure-runtime field in the published lifecycle spec; the
        // chain is `extensions` (opaque pass-through). A server may ignore it, in which case
        // the runtime stays the server-level `[secure_runtime]` choice.
        body.insert(
            "extensions".to_string(),
            json!({ "opensandbox.secureRuntime": runtime }),
        );
    }
    Ok(Value::Object(body))
}

fn lifecycle_reachable_blocking(cfg: &OpenSandboxConfig) -> SandboxResult<()> {
    let url = format!("{}/sandboxes?pageSize=1", cfg.lifecycle_base());
    let response = http_call(
        cfg,
        "GET",
        &url,
        &lifecycle_headers(cfg),
        None,
        TABLE_TIMEOUT,
        "lifecycle",
    )?;
    if response.status == 200 {
        Ok(())
    } else {
        Err(status_error(
            "lifecycle",
            response.status,
            "probing the control plane",
            &response.body,
        ))
    }
}

fn execd_ping_blocking(cfg: &OpenSandboxConfig, session: &Session) -> SandboxResult<()> {
    let url = format!("{}/ping", session.execd_base);
    let response = http_call(
        cfg,
        "GET",
        &url,
        &session.execd_headers,
        None,
        TABLE_TIMEOUT,
        "execd",
    )?;
    if response.status == 200 {
        Ok(())
    } else {
        Err(status_error(
            "execd",
            response.status,
            "pinging execd",
            &response.body,
        ))
    }
}

// ---------------------------------------------------------------------------
// Foreground execution over SSE
// ---------------------------------------------------------------------------

struct BackgroundAck {
    remote_id: String,
    at: String,
}

/// How long a foreground SSE read waits before it reports silence.
///
/// Without a hang window this is the model's deadline plus a margin (execd enforces the
/// deadline itself); with `hang_s` a read that blocks for `hang_s` seconds is the silent-command
/// watchdog firing.
fn foreground_read_timeout(timeout_s: u32, hang_s: Option<u32>) -> Duration {
    let base = Duration::from_secs(u64::from(timeout_s.max(1)))
        .saturating_add(STREAM_MARGIN)
        .max(STREAM_MARGIN);
    match hang_s {
        Some(hang) => base.min(Duration::from_secs(u64::from(hang.max(1)))),
        None => base,
    }
}

/// The first pattern in list order that appears in `text` (empty patterns never match).
fn first_matching_pattern<'a>(text: &str, patterns: &'a [String]) -> Option<&'a str> {
    patterns
        .iter()
        .filter(|pattern| !pattern.is_empty())
        .find(|pattern| text.contains(pattern.as_str()))
        .map(String::as_str)
}

/// The streaming side of a foreground command, when the caller asked for a stream.
struct ForegroundStream {
    tx: tokio::sync::mpsc::UnboundedSender<StreamMsg>,
    cancel: tokio::sync::watch::Receiver<bool>,
    execution_id: Arc<Mutex<Option<String>>>,
}

/// What the foreground SSE loop produced: a result, or a failure the caller maps to an
/// outer `Err` (blocking execute) or a terminal `failed` event (streaming execute).
enum ForegroundEnd {
    Finished(ExecResult),
    Error(SandboxError),
}

async fn execute_foreground(
    inner: &Arc<Inner>,
    shell: String,
    timeout_s: u32,
    stop_on: Vec<String>,
    hang_s: Option<u32>,
) -> SandboxResult<ExecResult> {
    let session = ensure_ready(inner).await?;
    let cfg = inner.cfg.clone();
    let inflight = inner.inflight.clone();
    run_blocking(move || {
        execute_foreground_blocking(
            &cfg, &session, &shell, timeout_s, &stop_on, hang_s, &inflight,
        )
    })
    .await
}

fn execute_foreground_blocking(
    cfg: &OpenSandboxConfig,
    session: &Session,
    shell: &str,
    timeout_s: u32,
    stop_on: &[String],
    hang_s: Option<u32>,
    inflight: &Arc<InflightRegistry>,
) -> SandboxResult<ExecResult> {
    let url = format!("{}/command", session.execd_base);
    let body = command_body(cfg, shell, false, Some(timeout_s), None);
    let read_timeout = foreground_read_timeout(timeout_s, hang_s);
    let reader = open_sse(cfg, &url, &session.execd_headers, &body, read_timeout)?;
    match run_foreground_loop(
        cfg, session, timeout_s, stop_on, hang_s, inflight, reader, None,
    ) {
        ForegroundEnd::Finished(result) => Ok(result),
        ForegroundEnd::Error(error) => Err(error),
    }
}

/// Open the SSE stream and return a [`CommandStream`] over it.
///
/// The connection is opened before the handle is returned, so a sandbox that cannot be
/// reached or an execd that refuses the command is the outer `Err` ("could not start").
/// After that, a blocking pump forwards chunks, watches the reader's cancel signal (a
/// separate watcher interrupts the remote execution when the guest drops the stream) and
/// emits exactly one terminal event.
async fn execute_stream_foreground(
    inner: &Arc<Inner>,
    shell: String,
    timeout_s: u32,
    hang_s: Option<u32>,
) -> SandboxResult<CommandStream> {
    let session = ensure_ready(inner).await?;
    let cfg = inner.cfg.clone();
    let url = format!("{}/command", session.execd_base);
    let body = command_body(&cfg, &shell, false, Some(timeout_s), None);
    let read_timeout = foreground_read_timeout(timeout_s, hang_s);
    let open_cfg = cfg.clone();
    let headers = session.execd_headers.clone();
    let reader =
        run_blocking(move || open_sse(&open_cfg, &url, &headers, &body, read_timeout)).await?;

    let (tx, rx) = tokio::sync::mpsc::unbounded_channel::<StreamMsg>();
    let (cancel, cancel_rx) = StreamCancel::new();
    let execution_id: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
    let inflight = inner.inflight.clone();
    let pump_cfg = cfg.clone();
    let pump_session = session.clone();
    let pump_id = execution_id.clone();
    let terminal_tx = tx.clone();
    tokio::task::spawn_blocking(move || {
        let stream = ForegroundStream {
            tx,
            cancel: cancel_rx,
            execution_id: pump_id,
        };
        let end = run_foreground_loop(
            &pump_cfg,
            &pump_session,
            timeout_s,
            &[],
            hang_s,
            &inflight,
            reader,
            Some(&stream),
        );
        match end {
            ForegroundEnd::Finished(result) => {
                let _ = terminal_tx.send(StreamMsg::Finished(result));
            }
            ForegroundEnd::Error(error) => {
                let _ = terminal_tx.send(StreamMsg::Failed(error.to_wit_string()));
            }
        }
    });

    // A blocked SSE read cannot notice the cancel flag by itself: interrupt the remote
    // command as soon as the reader drops, which closes or completes the event stream.
    let watcher_cancel = cancel.clone();
    let watcher_cfg = cfg;
    let watcher_session = session;
    let watcher_id = execution_id;
    tokio::spawn(async move {
        let mut rx = watcher_cancel.subscribe();
        loop {
            match rx.changed().await {
                Ok(()) if *rx.borrow() => break,
                Ok(()) => continue,
                Err(_) => return,
            }
        }
        // The execution id arrives with the `init` event; wait briefly for it so the
        // interrupt names the running command.
        for _ in 0..250 {
            let id = { watcher_id.lock().expect("execution id").clone() };
            if let Some(id) = id {
                let cfg = watcher_cfg.clone();
                let session = watcher_session.clone();
                let _ =
                    tokio::task::spawn_blocking(move || interrupt_blocking(&cfg, &session, &id))
                        .await;
                return;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    });

    Ok(CommandStream::new(rx, cancel))
}

/// Read SSE events for one foreground command and build its [`ExecResult`].
///
/// Shared by blocking `execute`/`execute-until` and the streaming pump. `stream` is `Some`
/// only when the guest asked for chunks: each non-empty stdout/stderr text is forwarded raw
/// before it is folded into the capped result, and a dropped reader (send failure or cancel)
/// stops the command and reports the reader-stopped marker.
#[allow(clippy::too_many_arguments)]
fn run_foreground_loop(
    cfg: &OpenSandboxConfig,
    session: &Session,
    timeout_s: u32,
    stop_on: &[String],
    hang_s: Option<u32>,
    inflight: &Arc<InflightRegistry>,
    reader: Box<dyn Read + Send + Sync>,
    stream: Option<&ForegroundStream>,
) -> ForegroundEnd {
    let mut events = SseStream::new(reader);
    let started = Instant::now();
    let mut last_chunk = Instant::now();
    // The guard removes the id on every exit path (completion, stop, timeout, error).
    let mut registered: Option<InflightCommand> = None;

    let mut output = String::new();
    let mut match_text = String::new();
    let mut truncated = false;
    let mut execution_id: Option<String> = None;
    let mut exit_code: Option<u32> = None;
    let mut exec_error: Option<ExecError> = None;
    let mut completed = false;
    let mut matched: Option<String> = None;
    let mut hung: Option<u32> = None;
    let mut timed_out = false;
    let mut cancelled = false;

    loop {
        if let Some(s) = stream {
            if *s.cancel.borrow() || s.tx.is_closed() {
                cancelled = true;
                break;
            }
        }
        match events.next_event() {
            Ok(Some(event)) => {
                let event_type = event.get("type").and_then(Value::as_str).unwrap_or("");
                match event_type {
                    "init" => {
                        if execution_id.is_none() {
                            execution_id = event
                                .get("text")
                                .and_then(Value::as_str)
                                .filter(|text| !text.is_empty())
                                .map(str::to_string);
                            if let Some(id) = &execution_id {
                                registered = Some(InflightCommand::register(inflight, id));
                                if let Some(s) = stream {
                                    *s.execution_id.lock().expect("execution id") =
                                        Some(id.clone());
                                }
                            }
                        }
                    }
                    "stdout" | "stderr" => {
                        let text = event.get("text").and_then(Value::as_str).unwrap_or("");
                        if text.is_empty() {
                            continue;
                        }
                        last_chunk = Instant::now();
                        append_capped(&mut output, text, &mut truncated);
                        append_match_tail(&mut match_text, text);
                        if let Some(s) = stream {
                            if s.tx.send(StreamMsg::Chunk(text.to_string())).is_err() {
                                cancelled = true;
                                break;
                            }
                        }
                        if let Some(pattern) = first_matching_pattern(&match_text, stop_on) {
                            matched = Some(pattern.to_string());
                            break;
                        }
                    }
                    "error" => {
                        exec_error = Some(ExecError::from_event(&event));
                    }
                    "execution_complete" => {
                        completed = true;
                        if let Some(code) = event.get("exit_code").and_then(Value::as_i64) {
                            exit_code = Some(normalize_exit_code(code));
                        }
                    }
                    _ => {}
                }
            }
            Ok(None) => break,
            Err(error) if is_timeout_io(&error) => {
                if let Some(s) = stream {
                    if *s.cancel.borrow() || s.tx.is_closed() {
                        cancelled = true;
                        break;
                    }
                }
                let timeout_first = match hang_s {
                    Some(hang) => timeout_s <= hang,
                    None => true,
                };
                let hang_elapsed = hang_s.is_some_and(|hang| {
                    last_chunk.elapsed() >= Duration::from_secs(u64::from(hang))
                });
                let timeout_elapsed =
                    started.elapsed() >= Duration::from_secs(u64::from(timeout_s.max(1)));
                if hang_s.is_some() && hang_elapsed && !(timeout_elapsed && timeout_first) {
                    hung = hang_s;
                } else {
                    timed_out = true;
                }
                break;
            }
            Err(error) => {
                if let Some(s) = stream {
                    if *s.cancel.borrow() || s.tx.is_closed() {
                        cancelled = true;
                        break;
                    }
                }
                // The sandbox was torn down under this reader: that is a stop, not a
                // transport failure.
                if execution_id
                    .as_ref()
                    .is_some_and(|id| inflight.was_interrupted(id))
                {
                    break;
                }
                return ForegroundEnd::Error(SandboxError::Unavailable(format!(
                    "reading the execd event stream: {error}"
                )));
            }
        }
    }

    if !cancelled {
        if let Some(s) = stream {
            // The reader may have dropped while the read was blocked and the server closed
            // the stream before the loop's next cancel check: re-read the signal once.
            if *s.cancel.borrow() || s.tx.is_closed() {
                cancelled = true;
            }
        }
    }
    let interrupted = execution_id
        .as_ref()
        .is_some_and(|id| inflight.was_interrupted(id));
    drop(registered);
    if cancelled || matched.is_some() || hung.is_some() || timed_out {
        if let Some(id) = &execution_id {
            let _ = interrupt_blocking(cfg, session, id);
        }
    }

    let mut result = ExecResult {
        exit_code: 0,
        output,
        stopped_early: false,
        truncated,
    };
    if truncated {
        result.output.push_str(&truncation_marker());
    }
    if cancelled {
        result.exit_code = 124;
        result.stopped_early = true;
        result
            .output
            .push_str("\n[stopped early: the reader stopped reading]");
        return ForegroundEnd::Finished(result);
    }
    if let Some(pattern) = matched {
        result.exit_code = 124;
        result.stopped_early = true;
        result
            .output
            .push_str(&format!("\n[stopped early: output matched {pattern:?}]"));
        return ForegroundEnd::Finished(result);
    }
    if let Some(hang) = hung {
        result.exit_code = 124;
        result.stopped_early = true;
        result
            .output
            .push_str(&format!("\n[stopped early: no output for {hang}s]"));
        return ForegroundEnd::Finished(result);
    }
    if timed_out || exec_error.as_ref().is_some_and(ExecError::is_timeout) {
        result.exit_code = 124;
        result.output.push_str(&timeout_marker(timeout_s));
        return ForegroundEnd::Finished(result);
    }
    if let Some(error) = exec_error {
        match error.exit_code {
            Some(code) => result.exit_code = normalize_exit_code(code),
            None => {
                return ForegroundEnd::Error(SandboxError::Wire(protocol::WireError::internal(
                    format!("execd could not start the command: {}", error.value),
                )))
            }
        }
    } else if !completed {
        if !interrupted {
            return ForegroundEnd::Error(SandboxError::Unavailable(
                "execd closed the event stream before execution_complete".to_string(),
            ));
        }
        // The host interrupted this execution (`cancel_session`, e.g. a person's stop). Exit
        // 124 is the host's "the sandbox killed it" convention; `agent_host` relabels it
        // `[stopped by the human]` when it saw the signal.
        result.exit_code = 124;
    } else {
        // A successful foreground completion carries `exit_code: 0`; older servers may omit
        // it on the completion event, in which case "completed without an error" is success.
        result.exit_code = exit_code.unwrap_or(0);
    }
    ForegroundEnd::Finished(result)
}

/// The parts of an `error` SSE event this client uses.
#[derive(Debug, Clone)]
struct ExecError {
    name: String,
    value: String,
    exit_code: Option<i64>,
}

impl ExecError {
    fn from_event(event: &Value) -> Self {
        let error = event.get("error").cloned().unwrap_or(Value::Null);
        Self {
            name: error
                .get("ename")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string(),
            value: error
                .get("evalue")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string(),
            exit_code: error.get("exit_code").and_then(Value::as_i64),
        }
    }

    fn is_timeout(&self) -> bool {
        self.name.eq_ignore_ascii_case("CommandTimeout")
    }
}

fn command_body(
    cfg: &OpenSandboxConfig,
    shell: &str,
    background: bool,
    timeout_s: Option<u32>,
    workdir: Option<&str>,
) -> Value {
    let mut body = Map::new();
    body.insert("command".to_string(), Value::String(shell.to_string()));
    if background {
        body.insert("background".to_string(), Value::Bool(true));
    }
    let cwd = workdir.or(cfg.workdir.as_deref());
    if let Some(cwd) = cwd {
        body.insert("cwd".to_string(), Value::String(cwd.to_string()));
    }
    if let Some(timeout_s) = timeout_s.filter(|seconds| *seconds > 0) {
        body.insert(
            "timeout".to_string(),
            json!(u64::from(timeout_s).saturating_mul(1000)),
        );
    }
    Value::Object(body)
}

// ---------------------------------------------------------------------------
// Background tasks
// ---------------------------------------------------------------------------

fn spawn_background_blocking(
    cfg: &OpenSandboxConfig,
    session: &Session,
    spec: &SpawnSpec,
) -> SandboxResult<BackgroundAck> {
    let url = format!("{}/command", session.execd_base);
    let body = command_body(
        cfg,
        &spec.spec,
        true,
        spec.timeout_s,
        spec.workdir.as_deref(),
    );
    let reader = open_sse(
        cfg,
        &url,
        &session.execd_headers,
        &body,
        BACKGROUND_ACK_TIMEOUT,
    )?;
    let mut events = SseStream::new(reader);
    let mut execution_id: Option<String> = None;
    loop {
        match events.next_event() {
            Ok(Some(event)) => {
                let event_type = event.get("type").and_then(Value::as_str).unwrap_or("");
                match event_type {
                    "init" => {
                        if execution_id.is_none() {
                            execution_id = event
                                .get("text")
                                .and_then(Value::as_str)
                                .filter(|text| !text.is_empty())
                                .map(str::to_string);
                        }
                    }
                    // execd acks a background spawn with execution_complete immediately; the
                    // command itself keeps running and is polled through its status id.
                    "execution_complete" => break,
                    "error" => {
                        let error = ExecError::from_event(&event);
                        return Err(SandboxError::Wire(protocol::WireError::internal(format!(
                            "execd could not start the background command: {}",
                            error.value
                        ))));
                    }
                    _ => {}
                }
            }
            Ok(None) => break,
            Err(error) if is_timeout_io(&error) => {
                return Err(SandboxError::Unavailable(
                    "execd did not acknowledge the background command before the deadline"
                        .to_string(),
                ))
            }
            Err(error) => {
                return Err(SandboxError::Unavailable(format!(
                    "reading the execd event stream: {error}"
                )))
            }
        }
    }
    let remote_id = execution_id.ok_or_else(|| {
        SandboxError::Unavailable(
            "execd acknowledged the background command without an execution id".to_string(),
        )
    })?;
    Ok(BackgroundAck {
        at: format!(
            "{}/command/{}/logs",
            session.execd_base,
            path_segment(&remote_id)
        ),
        remote_id,
    })
}

#[derive(Debug, Clone)]
struct StatusReply {
    running: bool,
    exit_code: Option<i64>,
    error: Option<String>,
}

fn status_blocking(
    cfg: &OpenSandboxConfig,
    session: &Session,
    remote_id: &str,
) -> SandboxResult<StatusReply> {
    let url = format!(
        "{}/command/status/{}",
        session.execd_base,
        path_segment(remote_id)
    );
    let response = http_call(
        cfg,
        "GET",
        &url,
        &session.execd_headers,
        None,
        TABLE_TIMEOUT,
        "execd",
    )?;
    if response.status == 404 {
        return Ok(StatusReply {
            running: false,
            exit_code: None,
            error: Some(format!("execd no longer knows command {remote_id}")),
        });
    }
    if response.status != 200 {
        return Err(status_error(
            "execd",
            response.status,
            "reading command status",
            &response.body,
        ));
    }
    let status = parse_json(&response, "the command-status response")?;
    Ok(StatusReply {
        running: status
            .get("running")
            .and_then(Value::as_bool)
            .unwrap_or(false),
        exit_code: status.get("exit_code").and_then(Value::as_i64),
        error: status
            .get("error")
            .and_then(Value::as_str)
            .map(str::to_string)
            .filter(|message| !message.is_empty()),
    })
}

impl StatusReply {
    fn into_state(self, at: &str) -> TaskState {
        if self.running {
            return TaskState::Running;
        }
        match (self.exit_code, self.error) {
            (Some(code), _) => TaskState::Done {
                exit_code: Some(normalize_exit_code(code)),
                output: at.to_string(),
            },
            (None, Some(message)) => TaskState::Failed(message),
            (None, None) => TaskState::Failed(
                "execd reported the command finished without an exit code".to_string(),
            ),
        }
    }
}

async fn poll_state(inner: &Arc<Inner>, id: u32) -> SandboxResult<TaskState> {
    let existing = {
        let tasks = inner.tasks.lock().expect("task table");
        tasks
            .iter()
            .find(|task| task.local_id == id)
            .cloned()
            .ok_or_else(|| unknown_task(id))?
    };
    if existing.state.is_terminal() {
        return Ok(existing.state);
    }
    let session = ensure_ready(inner).await?;
    let cfg = inner.cfg.clone();
    let remote = existing.remote_id.clone();
    let reply = run_blocking(move || status_blocking(&cfg, &session, &remote)).await?;
    let state = reply.into_state(&existing.at);
    let mut tasks = inner.tasks.lock().expect("task table");
    if let Some(task) = tasks.iter_mut().find(|task| task.local_id == id) {
        task.state = state.clone();
    }
    Ok(state)
}

fn logs_blocking(
    cfg: &OpenSandboxConfig,
    session: &Session,
    remote_id: &str,
    cursor: Option<u64>,
) -> SandboxResult<(String, Option<u64>)> {
    let mut url = format!(
        "{}/command/{}/logs",
        session.execd_base,
        path_segment(remote_id)
    );
    if let Some(cursor) = cursor {
        url.push_str(&format!("?cursor={cursor}"));
    }
    let response = http_call(
        cfg,
        "GET",
        &url,
        &session.execd_headers,
        None,
        TABLE_TIMEOUT,
        "execd",
    )?;
    if response.status != 200 {
        return Err(status_error(
            "execd",
            response.status,
            "reading background command logs",
            &response.body,
        ));
    }
    Ok((response.body, response.tail_cursor))
}

fn interrupt_blocking(
    cfg: &OpenSandboxConfig,
    session: &Session,
    remote_id: &str,
) -> SandboxResult<()> {
    let url = format!(
        "{}/command?id={}",
        session.execd_base,
        query_escape(remote_id)
    );
    let response = http_call(
        cfg,
        "DELETE",
        &url,
        &session.execd_headers,
        None,
        TABLE_TIMEOUT,
        "execd",
    )?;
    match response.status {
        200 | 204 | 404 => Ok(()),
        status => Err(status_error(
            "execd",
            status,
            "interrupting the command",
            &response.body,
        )),
    }
}

fn unknown_task(id: u32) -> SandboxError {
    SandboxError::Wire(protocol::WireError::not_found(format!(
        "no task {id} in this OpenSandbox session"
    )))
}

/// Foreground execution ids the host may need to interrupt (they have no task-table handle)
/// plus the ids already interrupted, so a reader can tell a stop from a broken stream.
#[derive(Default)]
struct InflightRegistry {
    running: Mutex<Vec<String>>,
    interrupted: Mutex<Vec<String>>,
}

impl InflightRegistry {
    fn begin(&self, id: &str) {
        self.running
            .lock()
            .expect("inflight running")
            .push(id.to_string());
    }

    fn end(&self, id: &str) {
        let mut running = self.running.lock().expect("inflight running");
        if let Some(position) = running.iter().position(|running| running == id) {
            running.remove(position);
        }
        drop(running);
        let mut interrupted = self.interrupted.lock().expect("inflight interrupted");
        if let Some(position) = interrupted.iter().position(|entry| entry == id) {
            interrupted.remove(position);
        }
    }

    fn running(&self) -> Vec<String> {
        self.running.lock().expect("inflight running").clone()
    }

    fn mark_interrupted(&self, id: &str) {
        let mut interrupted = self.interrupted.lock().expect("inflight interrupted");
        if !interrupted.iter().any(|entry| entry == id) {
            interrupted.push(id.to_string());
        }
    }

    fn was_interrupted(&self, id: &str) -> bool {
        self.interrupted
            .lock()
            .expect("inflight interrupted")
            .iter()
            .any(|entry| entry == id)
    }
}

/// Records a foreground execution id for the duration of its SSE read.
struct InflightCommand {
    registry: Arc<InflightRegistry>,
    id: String,
}

impl InflightCommand {
    fn register(registry: &Arc<InflightRegistry>, id: &str) -> Self {
        registry.begin(id);
        Self {
            registry: registry.clone(),
            id: id.to_string(),
        }
    }
}

impl Drop for InflightCommand {
    fn drop(&mut self) {
        self.registry.end(&self.id);
    }
}

// ---------------------------------------------------------------------------
// HTTP plumbing (ureq + spawn_blocking; no async HTTP stack)
// ---------------------------------------------------------------------------

struct HttpResponse {
    status: u16,
    body: String,
    tail_cursor: Option<u64>,
}

async fn run_blocking<T, F>(work: F) -> SandboxResult<T>
where
    T: Send + 'static,
    F: FnOnce() -> SandboxResult<T> + Send + 'static,
{
    tokio::task::spawn_blocking(work).await.map_err(|error| {
        SandboxError::Unavailable(format!("OpenSandbox request task failed: {error}"))
    })?
}

fn http_agent(read_timeout: Duration) -> ureq::Agent {
    ureq::AgentBuilder::new()
        .timeout_connect(CONNECT_TIMEOUT)
        .timeout_read(read_timeout.max(Duration::from_secs(1)))
        .timeout_write(WRITE_TIMEOUT)
        .build()
}

fn lifecycle_headers(cfg: &OpenSandboxConfig) -> Vec<(String, String)> {
    match &cfg.api_key {
        Some(key) => vec![(API_KEY_HEADER.to_string(), key.clone())],
        None => Vec::new(),
    }
}

fn execd_headers(
    cfg: &OpenSandboxConfig,
    endpoint_headers: &[(String, String)],
) -> Vec<(String, String)> {
    let mut headers = endpoint_headers.to_vec();
    if let Some(token) = &cfg.execd_token {
        headers.push((EXECD_TOKEN_HEADER.to_string(), token.clone()));
    }
    headers
}

/// One JSON HTTP call. A non-2xx status is *not* an error here: the caller decides what a
/// status means. Only a transport/connect failure becomes [`SandboxError::Unavailable`].
fn http_call(
    _cfg: &OpenSandboxConfig,
    method: &str,
    url: &str,
    headers: &[(String, String)],
    body: Option<&Value>,
    timeout: Duration,
    plane: &str,
) -> SandboxResult<HttpResponse> {
    let agent = http_agent(timeout);
    let mut request = agent.request(method, url);
    for (name, value) in headers {
        request = request.set(name, value);
    }
    if body.is_some() {
        request = request.set("Content-Type", "application/json");
    }
    let sent = match body {
        Some(body) => request.send_string(&body.to_string()),
        None => request.call(),
    };
    match sent {
        Ok(response) => {
            let status = response.status();
            let tail_cursor = response
                .header(TAIL_CURSOR_HEADER)
                .and_then(|value| value.parse::<u64>().ok());
            let body = response.into_string().unwrap_or_default();
            Ok(HttpResponse {
                status,
                body,
                tail_cursor,
            })
        }
        Err(ureq::Error::Status(status, response)) => Ok(HttpResponse {
            status,
            body: response.into_string().unwrap_or_default(),
            tail_cursor: None,
        }),
        Err(ureq::Error::Transport(error)) => Err(SandboxError::Unavailable(format!(
            "cannot reach the OpenSandbox {plane} server at {url}: {error}"
        ))),
    }
}

/// Open the SSE stream for `POST /command`; a non-2xx becomes the same structured error the
/// JSON path produces.
fn open_sse(
    _cfg: &OpenSandboxConfig,
    url: &str,
    headers: &[(String, String)],
    body: &Value,
    read_timeout: Duration,
) -> SandboxResult<Box<dyn Read + Send + Sync>> {
    let agent = http_agent(read_timeout);
    let mut request = agent
        .request("POST", url)
        .set("Content-Type", "application/json")
        .set("Accept", "text/event-stream")
        .set("Cache-Control", "no-cache");
    for (name, value) in headers {
        request = request.set(name, value);
    }
    match request.send_string(&body.to_string()) {
        Ok(response) => Ok(response.into_reader()),
        Err(ureq::Error::Status(status, response)) => {
            let body = response.into_string().unwrap_or_default();
            Err(status_error("execd", status, "running the command", &body))
        }
        Err(ureq::Error::Transport(error)) => Err(SandboxError::Unavailable(format!(
            "cannot reach the OpenSandbox execd server at {url}: {error}"
        ))),
    }
}

fn status_error(plane: &str, status: u16, what: &str, body: &str) -> SandboxError {
    let snippet = snippet(body);
    match status {
        401 | 403 => SandboxError::Unavailable(format!(
            "OpenSandbox {plane} rejected {what} with HTTP {status} \
             (check OPENSANDBOX_API_KEY for lifecycle; X-EXECD-ACCESS-TOKEN for execd): {snippet}"
        )),
        404 => SandboxError::Wire(protocol::WireError::not_found(format!(
            "OpenSandbox {plane}: {what}: HTTP 404: {snippet}"
        ))),
        429 | 500..=599 => SandboxError::Unavailable(format!(
            "OpenSandbox {plane} could not {what} right now (HTTP {status}): {snippet}"
        )),
        _ => SandboxError::Wire(protocol::WireError::internal(format!(
            "OpenSandbox {plane}: {what}: HTTP {status}: {snippet}"
        ))),
    }
}

fn snippet(body: &str) -> String {
    const MAX: usize = 300;
    let trimmed = body.trim();
    if trimmed.is_empty() {
        return "<empty body>".to_string();
    }
    if trimmed.len() <= MAX {
        return trimmed.to_string();
    }
    let mut end = MAX;
    while !trimmed.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}…", &trimmed[..end])
}

fn parse_json(response: &HttpResponse, what: &str) -> SandboxResult<Value> {
    serde_json::from_str(&response.body).map_err(|error| {
        SandboxError::Wire(protocol::WireError::protocol(format!(
            "{what} is not JSON: {error}; body: {}",
            snippet(&response.body)
        )))
    })
}

fn delete_sandbox_blocking(cfg: &OpenSandboxConfig, id: &str) -> SandboxResult<()> {
    let url = format!("{}/sandboxes/{}", cfg.lifecycle_base(), path_segment(id));
    let response = http_call(
        cfg,
        "DELETE",
        &url,
        &lifecycle_headers(cfg),
        None,
        TABLE_TIMEOUT,
        "lifecycle",
    )?;
    match response.status {
        // 204 is "deletion accepted"; a 404 means it is already gone (a repeated drop, TTL).
        200 | 202 | 204 | 404 => Ok(()),
        status => Err(status_error(
            "lifecycle",
            status,
            "deleting the sandbox",
            &response.body,
        )),
    }
}

/// Path-segment escaping for ids the server generates (`cmd-…`, `sbx-…` are safe, but a
/// provider is free to return anything).
fn path_segment(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for byte in value.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(char::from(byte))
            }
            _ => out.push_str(&format!("%{byte:02X}")),
        }
    }
    out
}

fn query_escape(value: &str) -> String {
    path_segment(value)
}

// ---------------------------------------------------------------------------
// SSE frame parsing
// ---------------------------------------------------------------------------

/// A tolerant SSE reader for execd.
///
/// execd emits standard `data: {json}\n\n` frames; older versions emitted a bare JSON object
/// followed by a blank line (the official SDK normalises that too). Both are accepted, and
/// `event:`/`id:`/comment lines are ignored because the JSON payload's `type` is authoritative.
struct SseStream {
    reader: BufReader<Box<dyn Read + Send + Sync>>,
}

impl SseStream {
    fn new(reader: Box<dyn Read + Send + Sync>) -> Self {
        Self {
            reader: BufReader::new(reader),
        }
    }

    fn next_event(&mut self) -> std::io::Result<Option<Value>> {
        let mut data = String::new();
        loop {
            let mut line = String::new();
            let read = self.reader.read_line(&mut line)?;
            if read == 0 {
                if data.trim().is_empty() {
                    return Ok(None);
                }
                return parse_sse_data(&data).map(Some);
            }
            let line = line.trim_end_matches(&['\r', '\n'][..]);
            if line.is_empty() {
                if data.trim().is_empty() {
                    continue;
                }
                return parse_sse_data(&data).map(Some);
            }
            if let Some(payload) = line.strip_prefix("data:") {
                if !data.is_empty() {
                    data.push('\n');
                }
                data.push_str(payload.strip_prefix(' ').unwrap_or(payload));
            } else if line.starts_with("event:")
                || line.starts_with("id:")
                || line.starts_with("retry:")
                || line.starts_with(':')
            {
                continue;
            } else if data.trim().is_empty() && line.trim_start().starts_with('{') {
                // Legacy execd framing: one bare JSON object per blank-line-delimited frame.
                return parse_sse_data(line.trim()).map(Some);
            }
        }
    }
}

fn parse_sse_data(data: &str) -> std::io::Result<Value> {
    let data = data.trim();
    if data.is_empty() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            "empty SSE data frame",
        ));
    }
    serde_json::from_str::<Value>(data).map_err(|error| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!(
                "execd sent an unreadable SSE event ({error}): {}",
                snippet(data)
            ),
        )
    })
}

fn is_timeout_io(error: &std::io::Error) -> bool {
    matches!(
        error.kind(),
        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
    )
}

// ---------------------------------------------------------------------------
// Output helpers (shared conventions with LocalSandbox)
// ---------------------------------------------------------------------------

fn append_capped(output: &mut String, text: &str, truncated: &mut bool) {
    if *truncated {
        return;
    }
    let room = MAX_OUTPUT_BYTES.saturating_sub(output.len());
    if text.len() <= room {
        output.push_str(text);
        return;
    }
    let mut end = room.min(text.len());
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    output.push_str(&text[..end]);
    *truncated = true;
}

/// Keep a bounded rolling tail for `stop_on` matching, including matches split across events.
fn append_match_tail(tail: &mut String, text: &str) {
    const KEEP: usize = 8192;
    tail.push_str(text);
    if tail.len() > KEEP * 2 {
        let mut start = tail.len() - KEEP;
        while !tail.is_char_boundary(start) {
            start += 1;
        }
        tail.drain(..start);
    }
}

fn truncation_marker() -> String {
    format!("\n[output truncated at {MAX_OUTPUT_BYTES} bytes]")
}

fn timeout_marker(timeout_s: u32) -> String {
    format!("\n[killed after {timeout_s}s timeout]")
}

/// execd reports `-1` for "terminated by a signal"; the host's convention for a sandbox kill
/// is `124` (the same number `LocalSandbox` reports).
fn normalize_exit_code(code: i64) -> u32 {
    if code < 0 {
        124
    } else {
        code.min(i64::from(u32::MAX)) as u32
    }
}

// ---------------------------------------------------------------------------
// Tests: a self-contained mock lifecycle + execd server (std sockets, no new deps)
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write as _;
    use std::net::{TcpListener, TcpStream};
    use std::sync::atomic::AtomicUsize;

    const TEST_KEY: &str = "test-api-key-000";

    #[derive(Default)]
    struct Recorder {
        lifecycle_auth: Mutex<Vec<Option<String>>>,
        execd_headers: Mutex<Vec<Vec<(String, String)>>>,
        create_bodies: Mutex<Vec<Value>>,
        methods: Mutex<Vec<(String, String)>>,
        interrupts: Mutex<Vec<String>>,
        deletes: Mutex<Vec<String>>,
        running_polls: AtomicUsize,
        commands: AtomicUsize,
        require_key: Mutex<Option<String>>,
    }

    impl Recorder {
        fn has_method(&self, method: &str, path_fragment: &str) -> bool {
            self.methods
                .lock()
                .expect("methods")
                .iter()
                .any(|(m, p)| m == method && p.contains(path_fragment))
        }
    }

    struct MockServer {
        lifecycle_endpoint: String,
        rec: Arc<Recorder>,
        shutdown: Arc<AtomicBool>,
        threads: Vec<std::thread::JoinHandle<()>>,
    }

    impl MockServer {
        fn start(require_key: Option<&str>) -> Self {
            let lifecycle = TcpListener::bind("127.0.0.1:0").expect("bind lifecycle");
            let execd = TcpListener::bind("127.0.0.1:0").expect("bind execd");
            lifecycle
                .set_nonblocking(true)
                .expect("nonblocking lifecycle");
            execd.set_nonblocking(true).expect("nonblocking execd");
            let lifecycle_addr = lifecycle.local_addr().expect("lifecycle addr");
            let execd_addr = execd.local_addr().expect("execd addr");
            let rec = Arc::new(Recorder::default());
            *rec.require_key.lock().expect("require_key") = require_key.map(str::to_string);
            let shutdown = Arc::new(AtomicBool::new(false));

            let execd_endpoint = format!("http://{}", execd_addr);
            let threads = vec![
                spawn_accept_loop(
                    lifecycle,
                    rec.clone(),
                    shutdown.clone(),
                    ServerPlane::Lifecycle {
                        execd_endpoint: execd_endpoint.clone(),
                    },
                ),
                spawn_accept_loop(execd, rec.clone(), shutdown.clone(), ServerPlane::Execd),
            ];
            Self {
                lifecycle_endpoint: format!("http://{}", lifecycle_addr),
                rec,
                shutdown,
                threads,
            }
        }
    }

    impl Drop for MockServer {
        fn drop(&mut self) {
            self.shutdown.store(true, Ordering::SeqCst);
            for thread in self.threads.drain(..) {
                let _ = thread.join();
            }
        }
    }

    #[derive(Clone)]
    enum ServerPlane {
        Lifecycle { execd_endpoint: String },
        Execd,
    }

    fn spawn_accept_loop(
        listener: TcpListener,
        rec: Arc<Recorder>,
        shutdown: Arc<AtomicBool>,
        plane: ServerPlane,
    ) -> std::thread::JoinHandle<()> {
        std::thread::spawn(move || {
            while !shutdown.load(Ordering::SeqCst) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        let rec = rec.clone();
                        let plane = plane.clone();
                        std::thread::spawn(move || handle_connection(stream, rec, plane));
                    }
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                        std::thread::sleep(Duration::from_millis(5));
                    }
                    Err(_) => break,
                }
            }
        })
    }

    struct HttpRequest {
        method: String,
        path: String,
        headers: Vec<(String, String)>,
        body: Vec<u8>,
    }

    impl HttpRequest {
        fn header(&self, name: &str) -> Option<String> {
            self.headers
                .iter()
                .find(|(header, _)| header.eq_ignore_ascii_case(name))
                .map(|(_, value)| value.clone())
        }

        fn json(&self) -> Option<Value> {
            serde_json::from_slice(&self.body).ok()
        }
    }

    fn read_request(stream: &TcpStream) -> std::io::Result<HttpRequest> {
        let mut reader = BufReader::new(stream.try_clone()?);
        let mut request_line = String::new();
        reader.read_line(&mut request_line)?;
        let mut parts = request_line.split_whitespace();
        let method = parts.next().unwrap_or("").to_string();
        let path = parts.next().unwrap_or("").to_string();
        let mut headers = Vec::new();
        let mut content_length = 0usize;
        loop {
            let mut line = String::new();
            if reader.read_line(&mut line)? == 0 {
                break;
            }
            let line = line.trim_end_matches(&['\r', '\n'][..]);
            if line.is_empty() {
                break;
            }
            if let Some((name, value)) = line.split_once(':') {
                let name = name.trim().to_string();
                let value = value.trim().to_string();
                if name.eq_ignore_ascii_case("content-length") {
                    content_length = value.parse().unwrap_or(0);
                }
                headers.push((name, value));
            }
        }
        let mut body = vec![0u8; content_length];
        reader.read_exact(&mut body)?;
        Ok(HttpRequest {
            method,
            path,
            headers,
            body,
        })
    }

    fn send_response(
        stream: &mut TcpStream,
        status: u16,
        extra_headers: &[(String, String)],
        body: &[u8],
    ) {
        let reason = match status {
            200 => "OK",
            202 => "Accepted",
            204 => "No Content",
            401 => "Unauthorized",
            404 => "Not Found",
            _ => "Error",
        };
        let mut head = format!(
            "HTTP/1.1 {status} {reason}\r\nConnection: close\r\nContent-Length: {}\r\n",
            body.len()
        );
        for (name, value) in extra_headers {
            head.push_str(&format!("{name}: {value}\r\n"));
        }
        head.push_str("\r\n");
        stream.write_all(head.as_bytes()).ok();
        stream.write_all(body).ok();
        stream.flush().ok();
    }

    fn json_response(stream: &mut TcpStream, status: u16, value: &Value) {
        send_response(
            stream,
            status,
            &[("Content-Type".to_string(), "application/json".to_string())],
            value.to_string().as_bytes(),
        );
    }

    fn handle_connection(mut stream: TcpStream, rec: Arc<Recorder>, plane: ServerPlane) {
        let request = match read_request(&stream) {
            Ok(request) => request,
            Err(_) => return,
        };
        rec.methods
            .lock()
            .expect("methods")
            .push((request.method.clone(), request.path.clone()));
        match plane {
            ServerPlane::Lifecycle { execd_endpoint } => {
                handle_lifecycle(&mut stream, &request, &rec, &execd_endpoint)
            }
            ServerPlane::Execd => handle_execd(&mut stream, &request, &rec),
        }
    }

    fn handle_lifecycle(
        stream: &mut TcpStream,
        request: &HttpRequest,
        rec: &Arc<Recorder>,
        execd_endpoint: &str,
    ) {
        let auth = request.header(API_KEY_HEADER);
        rec.lifecycle_auth
            .lock()
            .expect("lifecycle auth")
            .push(auth.clone());
        if let Some(required) = rec.require_key.lock().expect("require key").as_deref() {
            if auth.as_deref() != Some(required) {
                json_response(
                    stream,
                    401,
                    &json!({ "code": "UNAUTHORIZED", "message": "invalid api key" }),
                );
                return;
            }
        }
        let path = request.path.split('?').next().unwrap_or("");
        match (request.method.as_str(), path) {
            ("POST", "/v1/sandboxes") => {
                if let Some(body) = request.json() {
                    rec.create_bodies.lock().expect("create bodies").push(body);
                }
                json_response(
                    stream,
                    202,
                    &json!({
                        "id": "sbx-test",
                        "status": { "state": "Pending", "reason": "", "message": "" },
                        "createdAt": "2026-12-13T00:00:00Z",
                        "entrypoint": ["tail", "-f", "/dev/null"],
                    }),
                );
            }
            ("GET", "/v1/sandboxes/sbx-test") => {
                let poll = rec.running_polls.fetch_add(1, Ordering::SeqCst) + 1;
                let state = if poll >= 2 { "Running" } else { "Pending" };
                json_response(
                    stream,
                    200,
                    &json!({
                        "id": "sbx-test",
                        "status": { "state": state },
                        "createdAt": "2026-12-13T00:00:00Z",
                        "entrypoint": ["tail", "-f", "/dev/null"],
                    }),
                );
            }
            ("GET", "/v1/sandboxes/sbx-test/endpoints/44772") => {
                let address = execd_endpoint
                    .trim_start_matches("http://")
                    .trim_start_matches("https://");
                json_response(
                    stream,
                    200,
                    &json!({
                        "endpoint": address,
                        "headers": { "X-Test-Header": "from-endpoint" },
                    }),
                );
            }
            ("DELETE", "/v1/sandboxes/sbx-test") => {
                rec.deletes
                    .lock()
                    .expect("deletes")
                    .push("sbx-test".to_string());
                send_response(stream, 204, &[], b"");
            }
            ("GET", "/v1/sandboxes") => {
                json_response(
                    stream,
                    200,
                    &json!({
                        "items": [],
                        "pagination": { "page": 1, "pageSize": 1, "totalItems": 0, "totalPages": 0, "hasNextPage": false },
                    }),
                );
            }
            _ => json_response(
                stream,
                404,
                &json!({ "code": "NOT_FOUND", "message": "no such lifecycle route" }),
            ),
        }
    }

    fn handle_execd(stream: &mut TcpStream, request: &HttpRequest, rec: &Arc<Recorder>) {
        rec.execd_headers
            .lock()
            .expect("execd headers")
            .push(request.headers.clone());
        let path = request.path.split('?').next().unwrap_or("");
        match (request.method.as_str(), path) {
            ("GET", "/ping") => send_response(stream, 200, &[], b"ok"),
            ("POST", "/command") => {
                let body = request.json().unwrap_or(Value::Null);
                let command = body
                    .get("command")
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string();
                let background = body
                    .get("background")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
                let id = format!("cmd-{}", rec.commands.fetch_add(1, Ordering::SeqCst) + 1);
                send_sse_headers(stream);
                write_sse_event(stream, &json!({ "type": "init", "text": id }));
                if background {
                    write_sse_event(stream, &json!({ "type": "execution_complete" }));
                    return;
                }
                if command.contains("READY") {
                    write_sse_event(stream, &json!({ "type": "stdout", "text": "READY\n" }));
                    // Hold the stream open until the client interrupts (or a bound elapses).
                    let deadline = Instant::now() + Duration::from_secs(3);
                    while Instant::now() < deadline {
                        if rec
                            .interrupts
                            .lock()
                            .expect("interrupts")
                            .iter()
                            .any(|interrupted| interrupted == &id)
                        {
                            return;
                        }
                        std::thread::sleep(Duration::from_millis(10));
                    }
                    write_sse_event(
                        stream,
                        &json!({ "type": "execution_complete", "exit_code": 0 }),
                    );
                } else if command.contains("SILENT") {
                    write_sse_event(stream, &json!({ "type": "stdout", "text": "first\n" }));
                    let deadline = Instant::now() + Duration::from_secs(3);
                    while Instant::now() < deadline {
                        if rec
                            .interrupts
                            .lock()
                            .expect("interrupts")
                            .iter()
                            .any(|interrupted| interrupted == &id)
                        {
                            return;
                        }
                        std::thread::sleep(Duration::from_millis(10));
                    }
                    write_sse_event(
                        stream,
                        &json!({ "type": "execution_complete", "exit_code": 0 }),
                    );
                } else if command.contains("DELAY") {
                    write_sse_event(stream, &json!({ "type": "stdout", "text": "one\n" }));
                    std::thread::sleep(Duration::from_millis(150));
                    write_sse_event(stream, &json!({ "type": "stdout", "text": "two\n" }));
                    write_sse_event(
                        stream,
                        &json!({ "type": "execution_complete", "exit_code": 0 }),
                    );
                } else if command.contains("FAIL") {
                    write_sse_event(stream, &json!({ "type": "stderr", "text": "bad\n" }));
                    write_sse_event(
                        stream,
                        &json!({
                            "type": "error",
                            "error": { "ename": "CommandExecError", "evalue": "exit status 3", "exit_code": 3 },
                        }),
                    );
                } else if command.contains("TIMEOUT") {
                    write_sse_event(stream, &json!({ "type": "stdout", "text": "partial\n" }));
                    write_sse_event(
                        stream,
                        &json!({
                            "type": "error",
                            "error": { "ename": "CommandTimeout", "evalue": "command timed out", "exit_code": -1 },
                        }),
                    );
                } else {
                    write_sse_event(stream, &json!({ "type": "stdout", "text": "hello\n" }));
                    write_sse_event(stream, &json!({ "type": "stderr", "text": "warn\n" }));
                    write_sse_event(
                        stream,
                        &json!({ "type": "execution_complete", "exit_code": 0 }),
                    );
                }
            }
            ("DELETE", "/command") => {
                let id = request
                    .path
                    .split_once("id=")
                    .map(|(_, id)| id.to_string())
                    .unwrap_or_default();
                rec.interrupts.lock().expect("interrupts").push(id);
                send_response(stream, 200, &[], b"");
            }
            ("GET", path) if path.starts_with("/command/status/") => {
                json_response(
                    stream,
                    200,
                    &json!({ "id": "cmd", "running": false, "exit_code": 0, "error": "" }),
                );
            }
            ("GET", path) if path.starts_with("/command/") && path.ends_with("/logs") => {
                send_response(
                    stream,
                    200,
                    &[
                        ("Content-Type".to_string(), "text/plain".to_string()),
                        (TAIL_CURSOR_HEADER.to_string(), "12".to_string()),
                    ],
                    b"log line 1\n",
                );
            }
            _ => json_response(
                stream,
                404,
                &json!({ "code": "NOT_FOUND", "message": "no such execd route" }),
            ),
        }
    }

    fn send_sse_headers(stream: &mut TcpStream) {
        stream
            .write_all(
                b"HTTP/1.1 200 OK\r\nConnection: close\r\n\
                  Content-Type: text/event-stream\r\nCache-Control: no-cache\r\n\r\n",
            )
            .ok();
        stream.flush().ok();
    }

    fn write_sse_event(stream: &mut TcpStream, event: &Value) {
        stream
            .write_all(format!("data: {event}\n\n").as_bytes())
            .ok();
        stream.flush().ok();
    }

    fn test_config(mock: &MockServer, key: Option<&str>) -> OpenSandboxConfig {
        OpenSandboxConfig {
            endpoint: mock.lifecycle_endpoint.clone(),
            api_key: key.map(str::to_string),
            image: Some("limes-sandbox:test".to_string()),
            workdir: Some("/work".to_string()),
            memory_dir: Some("/state/memory".to_string()),
            transcript: Some("/state/memory/transcript.json".to_string()),
            network_policy: Some(json!({ "defaultAction": "allow" })),
            create_timeout: Duration::from_secs(5),
            poll_interval: Duration::from_millis(10),
            ..OpenSandboxConfig::default()
        }
    }

    #[tokio::test]
    async fn lifecycle_create_exec_and_delete_contract() {
        let mock = MockServer::start(Some(TEST_KEY));
        let sandbox = OpenSandboxSandbox::new(test_config(&mock, Some(TEST_KEY)));

        let result = sandbox
            .execute("echo hi".to_string(), 5)
            .await
            .expect("execute");
        assert_eq!(result.exit_code, 0);
        assert!(
            result.output.contains("hello"),
            "output: {:?}",
            result.output
        );
        assert!(
            result.output.contains("warn"),
            "output: {:?}",
            result.output
        );
        assert!(!result.stopped_early);
        assert!(!result.truncated);

        // Lazy lifecycle: create -> poll -> endpoint, in that order.
        let methods = mock.rec.methods.lock().expect("methods").clone();
        let create_at = methods
            .iter()
            .position(|(method, path)| method == "POST" && path == "/v1/sandboxes")
            .expect("create captured");
        let poll_at = methods
            .iter()
            .position(|(method, path)| method == "GET" && path == "/v1/sandboxes/sbx-test")
            .expect("poll captured");
        let endpoint_at = methods
            .iter()
            .position(|(method, path)| {
                method == "GET" && path == "/v1/sandboxes/sbx-test/endpoints/44772"
            })
            .expect("endpoint captured");
        assert!(create_at < poll_at && poll_at < endpoint_at);

        // Lifecycle auth header on every lifecycle call, API key never on the execd plane.
        let auths = mock.rec.lifecycle_auth.lock().expect("auth");
        assert!(!auths.is_empty());
        assert!(auths.iter().all(|auth| auth.as_deref() == Some(TEST_KEY)));
        drop(auths);
        let execd_headers = mock.rec.execd_headers.lock().expect("execd headers");
        assert!(!execd_headers.is_empty());
        for headers in execd_headers.iter() {
            assert!(
                !headers
                    .iter()
                    .any(|(name, _)| name.eq_ignore_ascii_case(API_KEY_HEADER)),
                "the lifecycle API key must not reach execd"
            );
            assert!(
                headers
                    .iter()
                    .any(|(name, value)| name.eq_ignore_ascii_case("X-Test-Header")
                        && value == "from-endpoint"),
                "endpoint headers must be forwarded to execd"
            );
        }
        drop(execd_headers);

        // Create body carries image, env, volumes and the network policy.
        let creates = mock.rec.create_bodies.lock().expect("creates");
        let body = creates.first().expect("create body");
        assert_eq!(body["image"]["uri"], "limes-sandbox:test");
        assert_eq!(body["entrypoint"], json!(["tail", "-f", "/dev/null"]));
        assert_eq!(
            body["env"]["LIMES_TRANSCRIPT"],
            "/state/memory/transcript.json"
        );
        assert_eq!(body["networkPolicy"]["defaultAction"], "allow");
        assert_eq!(body["resourceLimits"]["cpu"], DEFAULT_CPU);
        let volumes = body["volumes"].as_array().expect("volumes");
        assert!(volumes
            .iter()
            .any(|volume| volume["mountPath"] == "/work" && volume["host"]["path"] == "/work"));
        assert!(volumes.iter().any(|volume| {
            volume["mountPath"] == "/state/memory" && volume["host"]["path"] == "/state/memory"
        }));
        drop(creates);

        assert_eq!(sandbox.sandbox_id().as_deref(), Some("sbx-test"));
        sandbox.destroy().await.expect("destroy");
        assert!(sandbox.sandbox_id().is_none());
        assert_eq!(
            mock.rec.deletes.lock().expect("deletes").as_slice(),
            ["sbx-test"]
        );
        assert!(mock.rec.has_method("DELETE", "/v1/sandboxes/sbx-test"));
    }

    #[tokio::test]
    async fn execute_until_matches_stop_on_and_interrupts() {
        let mock = MockServer::start(None);
        let sandbox = OpenSandboxSandbox::new(test_config(&mock, None));
        let started = Instant::now();
        let result = sandbox
            .execute_until(
                "echo READY; sleep 30".to_string(),
                10,
                vec!["READY".to_string()],
                None,
            )
            .await
            .expect("execute_until");
        let elapsed = started.elapsed();
        assert!(result.stopped_early, "expected stopped_early: {result:?}");
        assert_eq!(result.exit_code, 124);
        assert!(result.output.contains("READY"));
        assert!(result
            .output
            .contains("[stopped early: output matched \"READY\"]"));
        assert!(elapsed < Duration::from_secs(3), "elapsed: {elapsed:?}");
        assert!(
            !mock.rec.interrupts.lock().expect("interrupts").is_empty(),
            "a stop_on match must interrupt the execution"
        );
    }

    #[tokio::test]
    async fn execute_until_hang_stops_a_silent_command_and_ignores_other_patterns() {
        let mock = MockServer::start(None);
        let sandbox = OpenSandboxSandbox::new(test_config(&mock, None));
        let started = Instant::now();
        let result = sandbox
            .execute_until("SILENT".to_string(), 20, vec!["NEVER".to_string()], Some(1))
            .await
            .expect("execute_until");
        let elapsed = started.elapsed();
        assert!(result.stopped_early, "expected stopped_early: {result:?}");
        assert_eq!(result.exit_code, 124);
        assert!(result.output.contains("first"), "{:?}", result.output);
        assert!(
            result.output.contains("[stopped early: no output for 1s]"),
            "expected the hang marker: {:?}",
            result.output
        );
        assert!(elapsed < Duration::from_secs(5), "elapsed: {elapsed:?}");
        assert!(
            !mock.rec.interrupts.lock().expect("interrupts").is_empty(),
            "a hang must interrupt the execution"
        );
    }

    #[tokio::test]
    async fn execute_stream_forwards_chunks_then_finishes() {
        use crate::sandbox::StreamMsg;

        let mock = MockServer::start(None);
        let sandbox = OpenSandboxSandbox::new(test_config(&mock, None));
        let mut stream = sandbox
            .execute_stream("DELAY".to_string(), 10, None)
            .await
            .expect("execute_stream starts");
        let mut chunks = Vec::new();
        let mut finished = None;
        while let Some(message) = stream.recv().await {
            match message {
                StreamMsg::Chunk(text) => chunks.push(text),
                StreamMsg::Finished(result) => {
                    finished = Some(result);
                    break;
                }
                StreamMsg::Failed(message) => panic!("unexpected failure: {message}"),
            }
        }
        assert_eq!(chunks, vec!["one\n".to_string(), "two\n".to_string()]);
        let finished = finished.expect("a terminal finished event");
        assert_eq!(finished.exit_code, 0);
        assert_eq!(finished.output, "one\ntwo\n");
        assert!(!finished.stopped_early);
        assert!(
            mock.rec.interrupts.lock().expect("interrupts").is_empty(),
            "a completed stream is not interrupted"
        );
    }

    #[tokio::test]
    async fn execute_stream_reader_drop_interrupts_and_is_stopped_early() {
        use crate::sandbox::StreamMsg;

        let mock = MockServer::start(None);
        let sandbox = OpenSandboxSandbox::new(test_config(&mock, None));
        let mut stream = sandbox
            .execute_stream("READY".to_string(), 10, None)
            .await
            .expect("execute_stream starts");
        let first = stream.recv().await.expect("first event");
        assert!(
            matches!(&first, StreamMsg::Chunk(text) if text == "READY\n"),
            "{first:?}"
        );
        stream.cancel();
        let mut finished = None;
        while let Some(message) = stream.recv().await {
            match message {
                StreamMsg::Chunk(_) => continue,
                StreamMsg::Finished(result) => {
                    finished = Some(result);
                    break;
                }
                StreamMsg::Failed(message) => panic!("unexpected failure: {message}"),
            }
        }
        let finished = finished.expect("a terminal finished event");
        assert_eq!(finished.exit_code, 124);
        assert!(
            finished.stopped_early,
            "reader drop is stopped_early: {finished:?}"
        );
        assert!(finished.output.contains("READY"), "{:?}", finished.output);
        assert!(
            finished
                .output
                .contains("[stopped early: the reader stopped reading]"),
            "{:?}",
            finished.output
        );
        assert!(
            !mock.rec.interrupts.lock().expect("interrupts").is_empty(),
            "a reader drop must interrupt the remote execution"
        );
    }

    #[tokio::test]
    async fn execute_many_runs_concurrently_in_input_order_and_maps_exit_codes() {
        let mock = MockServer::start(None);
        let sandbox = OpenSandboxSandbox::new(test_config(&mock, None));

        let started = Instant::now();
        let commands = vec![
            Command::new("DELAY-1", 5),
            Command::new("DELAY-2", 5),
            Command::new("DELAY-3", 5),
        ];
        let results = sandbox.execute_many(commands).await;
        let elapsed = started.elapsed();
        assert_eq!(results.len(), 3);
        for result in &results {
            let result = result.as_ref().expect("command result");
            assert_eq!(result.exit_code, 0);
            assert_eq!(result.output, "one\ntwo\n");
        }
        // Sequential would be >= 450ms (three 150ms mock delays); concurrent is ~150ms.
        assert!(elapsed < Duration::from_millis(400), "elapsed: {elapsed:?}");

        let failure = sandbox
            .execute("FAIL".to_string(), 5)
            .await
            .expect("failure result");
        assert_eq!(failure.exit_code, 3);
        assert!(failure.output.contains("bad"));

        let timeout = sandbox
            .execute("TIMEOUT".to_string(), 7)
            .await
            .expect("timeout result");
        assert_eq!(timeout.exit_code, 124);
        assert!(!timeout.stopped_early);
        assert!(timeout.output.contains("[killed after 7s timeout]"));
    }

    #[tokio::test]
    async fn background_tasks_spawn_poll_logs_cancel_and_all() {
        let mock = MockServer::start(None);
        let sandbox = OpenSandboxSandbox::new(test_config(&mock, None));

        let task = sandbox
            .spawn(SpawnSpec::shell("echo TASK-OK; sleep 30", 30))
            .await
            .expect("spawn");
        assert_eq!(task.kind, TaskKind::Shell);
        assert_eq!(task.state, TaskState::Running);
        assert!(task.at.contains("/command/") && task.at.ends_with("/logs"));

        let state = sandbox.poll(task.id).await.expect("poll");
        match &state {
            TaskState::Done { exit_code, output } => {
                assert_eq!(*exit_code, Some(0));
                assert_eq!(output, &task.at);
            }
            other => panic!("expected done, got {other:?}"),
        }

        let (logs, cursor) = sandbox.task_logs(task.id, None).await.expect("logs");
        assert!(logs.contains("log line 1"));
        assert_eq!(cursor, Some(12));

        let second = sandbox
            .spawn(SpawnSpec::shell("sleep 30", 30))
            .await
            .expect("spawn second");
        let cancelled = sandbox.cancel(second.id).await.expect("cancel");
        assert_eq!(cancelled, TaskState::Cancelled);
        assert_eq!(
            sandbox
                .poll(second.id)
                .await
                .expect("poll cancelled")
                .label(),
            "cancelled"
        );
        assert!(!mock.rec.interrupts.lock().expect("interrupts").is_empty());

        let all = sandbox.all().await.expect("all");
        assert_eq!(all.len(), 2);
        assert_eq!(all[0].id, task.id);
        assert_eq!(all[1].id, second.id);

        let unsupported = sandbox
            .spawn(SpawnSpec::agent("do something", "plan", None))
            .await;
        assert!(matches!(unsupported, Err(SandboxError::Unsupported(_))));

        // Session teardown interrupts live tasks and deletes the sandbox.
        let third = sandbox
            .spawn(SpawnSpec::shell("sleep 30", 30))
            .await
            .expect("spawn third");
        assert_eq!(third.state, TaskState::Running);
        let cancelled = sandbox.cancel_session().await.expect("cancel_session");
        assert!(cancelled >= 1);
        // Interrupt-only: the sandbox survives a human stop; Drop is the teardown.
        assert!(!mock.rec.has_method("DELETE", "/v1/sandboxes/sbx-test"));
        assert!(sandbox.sandbox_id().is_some());
    }

    #[tokio::test]
    async fn cancel_session_interrupts_a_foreground_command() {
        let mock = MockServer::start(None);
        let sandbox = Arc::new(OpenSandboxSandbox::new(test_config(&mock, None)));
        let runner = {
            let sandbox = sandbox.clone();
            tokio::spawn(async move {
                // No `stop_on`: the client streams `READY` and waits; only the session cancel
                // can end this command. The mock closes the stream once interrupted.
                sandbox.execute("READY".to_string(), 30).await
            })
        };
        // Wait for the client to register the foreground command: the mock's `POST /command`
        // log is not enough, because the client registers the execution id only after parsing
        // the stream's `init` event, and `cancel_session` can only interrupt what
        // `inner.inflight` reports.
        let deadline = Instant::now() + Duration::from_secs(5);
        while Instant::now() < deadline && sandbox.inner.inflight.running().is_empty() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(
            !sandbox.inner.inflight.running().is_empty(),
            "the foreground command was not registered in inner.inflight within 5s; \
             cancel_session would have nothing to interrupt"
        );
        let started = Instant::now();
        let cancelled = sandbox.cancel_session().await.expect("cancel_session");
        assert!(cancelled >= 1, "the foreground command must be interrupted");
        let result = runner
            .await
            .expect("join")
            .expect("a human stop is a result, not an error");
        assert_eq!(result.exit_code, 124);
        assert!(started.elapsed() < Duration::from_secs(5));
        assert!(
            !mock.rec.interrupts.lock().expect("interrupts").is_empty(),
            "cancel_session must send DELETE /command?id=…"
        );
        // Interrupt-only: the sandbox survives a human stop; Drop is the session-end teardown.
        assert!(sandbox.sandbox_id().is_some());
    }

    #[tokio::test]
    async fn unreachable_server_fails_fast_without_hanging() {
        // Bind-then-drop gives a port nothing listens on.
        let port = {
            let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
            listener.local_addr().expect("addr").port()
        };
        let config = OpenSandboxConfig {
            endpoint: format!("http://127.0.0.1:{port}"),
            image: Some("limes-sandbox:test".to_string()),
            create_timeout: Duration::from_secs(2),
            ..OpenSandboxConfig::default()
        };
        let sandbox = OpenSandboxSandbox::new(config);

        let started = Instant::now();
        let error = sandbox
            .execute("true".to_string(), 5)
            .await
            .expect_err("must fail");
        let elapsed = started.elapsed();
        match &error {
            SandboxError::Unavailable(message) => {
                assert!(
                    message.contains("cannot reach the OpenSandbox lifecycle server"),
                    "message: {message}"
                );
            }
            other => panic!("expected Unavailable, got {other:?}"),
        }
        assert!(elapsed < Duration::from_secs(10), "elapsed: {elapsed:?}");

        let ping = sandbox.ping().await.expect_err("ping must fail");
        assert!(matches!(ping, SandboxError::Unavailable(_)));
    }

    #[tokio::test]
    async fn dropping_the_last_handle_deletes_the_sandbox() {
        let mock = MockServer::start(None);
        let sandbox = OpenSandboxSandbox::new(test_config(&mock, None));
        sandbox
            .execute("echo hi".to_string(), 5)
            .await
            .expect("execute");
        assert_eq!(sandbox.sandbox_id().as_deref(), Some("sbx-test"));
        drop(sandbox);

        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline && mock.rec.deletes.lock().expect("deletes").is_empty() {
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        assert_eq!(
            mock.rec.deletes.lock().expect("deletes").as_slice(),
            ["sbx-test"],
            "Drop must DELETE the sandbox"
        );
    }

    #[tokio::test]
    async fn auth_failure_is_clear_and_never_echoes_the_key() {
        let mock = MockServer::start(Some(TEST_KEY));
        let wrong_key = "definitely-wrong-key";
        let sandbox = OpenSandboxSandbox::new(test_config(&mock, Some(wrong_key)));
        let error = sandbox
            .execute("true".to_string(), 5)
            .await
            .expect_err("wrong key must fail");
        match &error {
            SandboxError::Unavailable(message) => {
                assert!(message.contains("401"), "message: {message}");
                assert!(
                    message.contains("OPENSANDBOX_API_KEY"),
                    "message: {message}"
                );
                assert!(!message.contains(wrong_key), "the key must not be echoed");
            }
            other => panic!("expected Unavailable, got {other:?}"),
        }

        // No key at all is the same class of failure, with the same guidance.
        let no_key = OpenSandboxSandbox::new(test_config(&mock, None));
        let error = no_key
            .execute("true".to_string(), 5)
            .await
            .expect_err("missing key must fail");
        assert!(matches!(error, SandboxError::Unavailable(_)));
    }

    #[tokio::test]
    async fn ping_probes_the_control_plane_without_creating_a_sandbox() {
        let mock = MockServer::start(None);
        let sandbox = OpenSandboxSandbox::new(test_config(&mock, None));
        let info = sandbox.ping().await.expect("ping");
        assert_eq!(info.version, protocol::VERSION);
        assert_eq!(info.transport, SANDBOX_LABEL);
        assert!(sandbox.sandbox_id().is_none(), "ping must not create");
        assert!(mock.rec.has_method("GET", "/v1/sandboxes?pageSize=1"));
    }

    #[tokio::test]
    async fn provider_capabilities_and_open_contract() {
        let mock = MockServer::start(None);
        let provider = OpenSandboxProvider::new(test_config(&mock, None));
        let capabilities = provider.capabilities();
        assert!(capabilities.supports_streaming);
        assert!(capabilities.supports_kill_group);
        assert!(capabilities.supports_persistent_fs);
        assert!(capabilities.supports_volume, "workdir + memory are mounted");
        assert!(capabilities.supports_background_tasks);
        assert!(!capabilities.supports_warm_pool);
        assert_eq!(capabilities.isolation, Isolation::Container);
        assert_eq!(capabilities.max_output_bytes, Some(MAX_OUTPUT_BYTES));
        assert_eq!(
            provider.describe(),
            format!("opensandbox:{}", mock.lifecycle_endpoint)
        );

        let session = provider.open().await.expect("open");
        assert_eq!(session.label(), SANDBOX_LABEL);
        assert_eq!(
            session.capabilities().supports_streaming,
            capabilities.supports_streaming
        );
        // `open` is a bounded control-plane probe: it must not have created a sandbox yet.
        assert!(
            !mock.rec.has_method("POST", "/v1/sandboxes"),
            "open must not create a sandbox"
        );
        let response = session
            .execute("echo hi".to_string(), 5)
            .await
            .expect("session execute");
        assert_eq!(response.exit_code, 0);
        session.cancel_session().await.expect("session teardown");

        // An unreachable control plane fails `open` rather than handing back a session.
        let port = {
            let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
            listener.local_addr().expect("addr").port()
        };
        let unreachable = OpenSandboxProvider::new(OpenSandboxConfig {
            endpoint: format!("http://127.0.0.1:{port}"),
            ..OpenSandboxConfig::default()
        });
        let started = Instant::now();
        match unreachable.open().await {
            Ok(_) => panic!("open must fail when the control plane is unreachable"),
            Err(SandboxError::Unavailable(_)) => {}
            Err(other) => panic!("expected Unavailable, got {other:?}"),
        }
        assert!(started.elapsed() < Duration::from_secs(10));
    }

    #[test]
    fn capabilities_derive_isolation_from_the_configured_runtime() {
        let mut config = OpenSandboxConfig::default();
        assert_eq!(isolation_for(None), Isolation::Container);
        assert_eq!(isolation_for(Some("gvisor")), Isolation::Gvisor);
        assert_eq!(isolation_for(Some("runsc")), Isolation::Gvisor);
        assert_eq!(isolation_for(Some("kata")), Isolation::Kata);
        assert_eq!(isolation_for(Some("kata-fc")), Isolation::Microvm);
        assert_eq!(isolation_for(Some("firecracker")), Isolation::Microvm);
        assert_eq!(isolation_for(Some("something-else")), Isolation::Unknown);
        // No volume configured -> the provider must not claim volume support.
        config.workdir = None;
        config.memory_dir = None;
        assert!(!capabilities_for(&config).supports_volume);
    }

    #[test]
    fn config_from_env_parses_defaults_and_policies() {
        // Environment variables are process-global, so this test only checks the pure parser
        // and the struct defaults (the env path is exercised in a subprocess-free way by
        // `parse_network_policy`).
        let defaults = OpenSandboxConfig::default();
        assert_eq!(defaults.endpoint, DEFAULT_ENDPOINT);
        assert_eq!(defaults.execd_port, DEFAULT_EXECD_PORT);
        assert_eq!(defaults.lifecycle_base(), "http://127.0.0.1:8080/v1");
        // Volumes are opt-in, no claim is auto-created, and the memory resource limit lives in
        // its own field (`OPENSANDBOX_MEMORY` is the mount path).
        assert!(defaults.workdir.is_none() && defaults.memory.is_none());
        assert!(!defaults.pvc_create_if_not_exists);
        assert_eq!(defaults.memory_limit, DEFAULT_MEMORY);
        assert_eq!(
            parse_network_policy("allow").unwrap()["defaultAction"],
            "allow"
        );
        assert_eq!(
            parse_network_policy("deny").unwrap()["defaultAction"],
            "deny"
        );
        assert_eq!(
            parse_network_policy(r#"{"defaultAction":"deny","egress":[]}"#).unwrap()
                ["defaultAction"],
            "deny"
        );
        assert!(parse_network_policy("nonsense").is_err());
        assert_eq!(normalize_exit_code(-1), 124);
        assert_eq!(normalize_exit_code(3), 3);
        assert_eq!(path_segment("cmd-a b"), "cmd-a%20b");
    }

    /// Build a configuration the way `from_env` does, from an explicit variable set, so the
    /// parser is testable without mutating the process environment (parallel tests share it).
    fn config_from(pairs: &[(&str, &str)]) -> OpenSandboxConfig {
        OpenSandboxConfig::from_lookup(|name| {
            pairs
                .iter()
                .find(|(key, _)| *key == name)
                .map(|(_, value)| (*value).to_string())
        })
    }

    /// `create_body`'s `volumes` array, or an empty vector when no volume is configured.
    fn create_volumes(config: &OpenSandboxConfig) -> Vec<Value> {
        let body = create_body(config).expect("create body");
        body["volumes"].as_array().cloned().unwrap_or_default()
    }

    #[test]
    fn legacy_host_env_keeps_the_historical_host_volume_bodies() {
        let config = config_from(&[
            ("OPENSANDBOX_IMAGE", "limes-sandbox:test"),
            ("OPENSANDBOX_WORKDIR", "/work"),
            ("OPENSANDBOX_MEMORY_DIR", "/state/sessions/s1/memory"),
            (
                "LIMES_TRANSCRIPT",
                "/state/sessions/s1/memory/transcript.json",
            ),
        ]);
        assert_eq!(config.config_error, None, "legacy env must parse cleanly");
        assert_eq!(
            create_volumes(&config),
            vec![
                json!({
                    "name": "workdir",
                    "host": { "path": "/work" },
                    "mountPath": "/work",
                    "readOnly": false,
                }),
                json!({
                    "name": "memory",
                    "host": { "path": "/state/sessions/s1/memory" },
                    "mountPath": "/state/sessions/s1/memory",
                    "readOnly": false,
                }),
            ],
            "host-path bodies must be unchanged by the PVC mode"
        );
    }

    #[test]
    fn pvc_env_builds_pvc_volume_bodies_with_absolute_mounts() {
        let config = config_from(&[
            ("OPENSANDBOX_IMAGE", "limes-sandbox:test"),
            ("OPENSANDBOX_WORKDIR", "/work"),
            ("OPENSANDBOX_WORKDIR_PVC", "limes-work"),
            ("OPENSANDBOX_WORKDIR_SUBPATH", "sessions/s1/work"),
            ("OPENSANDBOX_MEMORY", "/state/sessions/s1/memory"),
            ("OPENSANDBOX_MEMORY_PVC", "limes-memory"),
            (
                "LIMES_TRANSCRIPT",
                "/state/sessions/s1/memory/transcript.json",
            ),
        ]);
        assert_eq!(config.config_error, None, "pvc env must parse cleanly");
        let body = create_body(&config).expect("create body");
        assert_eq!(
            body["env"]["LIMES_TRANSCRIPT"],
            "/state/sessions/s1/memory/transcript.json"
        );
        assert_eq!(
            body["volumes"],
            json!([
                {
                    "name": "workdir",
                    "pvc": { "claimName": "limes-work", "createIfNotExists": false },
                    "mountPath": "/work",
                    "subPath": "sessions/s1/work",
                },
                {
                    "name": "memory",
                    "pvc": { "claimName": "limes-memory", "createIfNotExists": false },
                    "mountPath": "/state/sessions/s1/memory",
                },
            ]),
            "a PVC body must use pvc, the sandbox mountPath and optional subPath only"
        );
        // `cwd` is the sandbox path (the mount path), never a host path.
        let command = command_body(&config, "pwd", false, None, None);
        assert_eq!(command["cwd"], "/work");
        // A task's own workdir overrides the session cwd for that command.
        let sub = command_body(&config, "pwd", true, Some(5), Some("/work/sub"));
        assert_eq!(sub["cwd"], "/work/sub");
        assert_eq!(sub["background"], true);
    }

    #[test]
    fn host_backend_can_mount_a_different_sandbox_path() {
        let config = config_from(&[
            ("OPENSANDBOX_IMAGE", "img"),
            ("OPENSANDBOX_WORKDIR", "/work"),
            ("OPENSANDBOX_WORKDIR_HOST", "/srv/limes/work"),
            ("OPENSANDBOX_MEMORY", "/state/sessions/s1/memory"),
            (
                "OPENSANDBOX_MEMORY_HOST",
                "/srv/limes/state/sessions/s1/memory",
            ),
        ]);
        assert_eq!(config.config_error, None);
        let volumes = create_volumes(&config);
        assert_eq!(volumes[0]["host"]["path"], "/srv/limes/work");
        assert_eq!(volumes[0]["mountPath"], "/work");
        assert_eq!(
            volumes[1]["host"]["path"],
            "/srv/limes/state/sessions/s1/memory"
        );
        assert_eq!(volumes[1]["mountPath"], "/state/sessions/s1/memory");
    }

    #[test]
    fn pvc_create_if_not_exists_defaults_false_and_hints_require_it() {
        let plain = config_from(&[
            ("OPENSANDBOX_IMAGE", "img"),
            ("OPENSANDBOX_WORKDIR", "/work"),
            ("OPENSANDBOX_WORKDIR_PVC", "limes-work"),
        ]);
        assert_eq!(plain.config_error, None);
        assert!(!plain.pvc_create_if_not_exists);
        let volumes = create_volumes(&plain);
        assert_eq!(volumes[0]["pvc"]["createIfNotExists"], false);
        assert!(
            volumes[0]["pvc"].get("storageClass").is_none(),
            "no provisioning hints without createIfNotExists"
        );

        // Hints describe a volume the server may create; without the switch they are a
        // configuration error rather than silently dropped.
        let hints_without_create = config_from(&[
            ("OPENSANDBOX_IMAGE", "img"),
            ("OPENSANDBOX_WORKDIR", "/work"),
            ("OPENSANDBOX_WORKDIR_PVC", "limes-work"),
            ("OPENSANDBOX_PVC_STORAGE", "1Gi"),
        ]);
        let error = hints_without_create
            .config_error
            .clone()
            .expect("hints without create must be a config error");
        assert!(
            error.contains("OPENSANDBOX_PVC_CREATE_IF_NOT_EXISTS"),
            "error: {error}"
        );
        assert!(matches!(
            create_body(&hints_without_create),
            Err(SandboxError::Unavailable(_))
        ));

        let created = config_from(&[
            ("OPENSANDBOX_IMAGE", "img"),
            ("OPENSANDBOX_WORKDIR", "/work"),
            ("OPENSANDBOX_WORKDIR_PVC", "limes-work"),
            ("OPENSANDBOX_PVC_CREATE_IF_NOT_EXISTS", "true"),
            ("OPENSANDBOX_PVC_STORAGE", "2Gi"),
            ("OPENSANDBOX_PVC_STORAGE_CLASS", "fast-ssd"),
            (
                "OPENSANDBOX_PVC_ACCESS_MODES",
                "ReadWriteMany, ReadOnlyMany",
            ),
            ("OPENSANDBOX_PVC_DELETE_ON_TERMINATION", "true"),
        ]);
        assert_eq!(created.config_error, None);
        assert_eq!(
            create_volumes(&created)[0]["pvc"],
            json!({
                "claimName": "limes-work",
                "createIfNotExists": true,
                "deleteOnSandboxTermination": true,
                "storage": "2Gi",
                "storageClass": "fast-ssd",
                "accessModes": ["ReadWriteMany", "ReadOnlyMany"],
            })
        );
    }

    #[test]
    fn volume_configuration_errors_name_the_variable() {
        let cases: Vec<(Vec<(&str, &str)>, &str)> = vec![
            (
                vec![
                    ("OPENSANDBOX_IMAGE", "img"),
                    ("OPENSANDBOX_WORKDIR_PVC", "limes-work"),
                ],
                "OPENSANDBOX_WORKDIR",
            ),
            (
                vec![
                    ("OPENSANDBOX_IMAGE", "img"),
                    ("OPENSANDBOX_MEMORY_PVC", "limes-memory"),
                ],
                "OPENSANDBOX_MEMORY",
            ),
            (
                vec![
                    ("OPENSANDBOX_IMAGE", "img"),
                    ("OPENSANDBOX_MEMORY", "/state/memory"),
                ],
                "no backend",
            ),
            (
                vec![
                    ("OPENSANDBOX_IMAGE", "img"),
                    ("OPENSANDBOX_WORKDIR", "/work"),
                    ("OPENSANDBOX_WORKDIR_HOST", "/host/work"),
                    ("OPENSANDBOX_WORKDIR_PVC", "limes-work"),
                ],
                "exactly one backend",
            ),
            (
                vec![
                    ("OPENSANDBOX_IMAGE", "img"),
                    ("OPENSANDBOX_MEMORY", "/state/memory"),
                    ("OPENSANDBOX_MEMORY_DIR", "/host/memory"),
                    ("OPENSANDBOX_MEMORY_PVC", "limes-memory"),
                ],
                "exactly one backend",
            ),
            (
                vec![
                    ("OPENSANDBOX_IMAGE", "img"),
                    ("OPENSANDBOX_WORKDIR", "work"),
                ],
                "absolute sandbox path",
            ),
            (
                vec![
                    ("OPENSANDBOX_IMAGE", "img"),
                    ("OPENSANDBOX_WORKDIR", "/work/../etc"),
                ],
                "path components",
            ),
            (
                vec![
                    ("OPENSANDBOX_IMAGE", "img"),
                    ("OPENSANDBOX_WORKDIR", "/work"),
                    ("OPENSANDBOX_WORKDIR_SUBPATH", "../escape"),
                ],
                "OPENSANDBOX_WORKDIR_SUBPATH",
            ),
            (
                vec![
                    ("OPENSANDBOX_IMAGE", "img"),
                    ("OPENSANDBOX_WORKDIR", "/work"),
                    ("OPENSANDBOX_WORKDIR_SUBPATH", "/absolute"),
                ],
                "relative path",
            ),
            (
                vec![
                    ("OPENSANDBOX_IMAGE", "img"),
                    ("OPENSANDBOX_WORKDIR", "/work"),
                    ("OPENSANDBOX_WORKDIR_HOST", "rel/work"),
                ],
                "absolute host path",
            ),
            (
                vec![
                    ("OPENSANDBOX_IMAGE", "img"),
                    ("OPENSANDBOX_WORKDIR", "/work"),
                    ("OPENSANDBOX_WORKDIR_PVC", "Bad_Claim"),
                ],
                "DNS label",
            ),
        ];
        for (pairs, expected) in cases {
            let config = config_from(&pairs);
            let error = config
                .config_error
                .clone()
                .unwrap_or_else(|| panic!("{pairs:?} must be a configuration error"));
            assert!(
                error.contains(expected),
                "{pairs:?} error {error:?} must mention {expected:?}"
            );
            // The same validation runs when a caller builds the struct explicitly.
            match create_body(&config) {
                Err(SandboxError::Unavailable(message)) => assert!(
                    message.contains(expected),
                    "{pairs:?} create-body error {message:?} must mention {expected:?}"
                ),
                other => panic!("{pairs:?} must be refused at create time, got {other:?}"),
            }
        }
    }

    #[test]
    fn explicit_config_is_validated_by_the_create_body() {
        let config = OpenSandboxConfig {
            image: Some("img".to_string()),
            workdir_pvc: Some("limes-work".to_string()),
            ..OpenSandboxConfig::default()
        };
        match create_body(&config) {
            Err(SandboxError::Unavailable(message)) => {
                assert!(
                    message.contains("OPENSANDBOX_WORKDIR"),
                    "message: {message}"
                );
            }
            other => panic!("expected a volume configuration error, got {other:?}"),
        }
    }

    #[test]
    fn memory_env_is_the_mount_path_and_the_limit_has_its_own_variable() {
        // A quantity in the old `OPENSANDBOX_MEMORY` place is refused and points at the new
        // variable instead of silently becoming a mount path.
        let config = config_from(&[
            ("OPENSANDBOX_IMAGE", "img"),
            ("OPENSANDBOX_MEMORY", "512Mi"),
        ]);
        let error = config
            .config_error
            .expect("a quantity in the mount path variable is an error");
        assert!(error.contains("OPENSANDBOX_MEMORY_LIMIT"), "error: {error}");

        let config = config_from(&[
            ("OPENSANDBOX_IMAGE", "img"),
            ("OPENSANDBOX_CPU", "1"),
            ("OPENSANDBOX_MEMORY_LIMIT", "1Gi"),
        ]);
        assert_eq!(config.memory_limit, "1Gi");
        let body = create_body(&config).expect("create body");
        assert_eq!(
            body["resourceLimits"],
            json!({ "cpu": "1", "memory": "1Gi" })
        );
    }

    #[test]
    fn read_only_mounts_are_marked_for_either_backend() {
        let host = config_from(&[
            ("OPENSANDBOX_IMAGE", "img"),
            ("OPENSANDBOX_WORKDIR", "/work"),
            ("OPENSANDBOX_WORKDIR_READ_ONLY", "true"),
        ]);
        assert_eq!(create_volumes(&host)[0]["readOnly"], true);

        let pvc = config_from(&[
            ("OPENSANDBOX_IMAGE", "img"),
            ("OPENSANDBOX_MEMORY", "/state/sessions/s1/memory"),
            ("OPENSANDBOX_MEMORY_PVC", "limes-memory"),
            ("OPENSANDBOX_MEMORY_READ_ONLY", "true"),
        ]);
        assert_eq!(pvc.config_error, None);
        assert_eq!(create_volumes(&pvc)[0]["readOnly"], true);
    }

    #[test]
    fn capabilities_support_volume_for_either_backend() {
        let none = config_from(&[("OPENSANDBOX_IMAGE", "img")]);
        assert!(!capabilities_for(&none).supports_volume);

        let pvc = config_from(&[
            ("OPENSANDBOX_IMAGE", "img"),
            ("OPENSANDBOX_WORKDIR", "/work"),
            ("OPENSANDBOX_WORKDIR_PVC", "limes-work"),
            ("OPENSANDBOX_MEMORY", "/state/sessions/s1/memory"),
            ("OPENSANDBOX_MEMORY_PVC", "limes-memory"),
        ]);
        assert_eq!(pvc.config_error, None);
        assert!(capabilities_for(&pvc).supports_volume);

        let invalid = config_from(&[
            ("OPENSANDBOX_IMAGE", "img"),
            ("OPENSANDBOX_WORKDIR", "/work"),
            ("OPENSANDBOX_WORKDIR_HOST", "/host/work"),
            ("OPENSANDBOX_WORKDIR_PVC", "limes-work"),
        ]);
        assert!(
            !capabilities_for(&invalid).supports_volume,
            "an invalid volume configuration must not claim volume support"
        );
    }
}
