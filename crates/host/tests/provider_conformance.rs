//! Provider conformance: every execution backend the host can be pointed at must pass the
//! same contract, or `LIMES_SANDBOX` is a setting that silently changes what the guest sees.
//!
//! This suite is the executable form of the provider SPI in `crate::sandbox` and of
//! the provider design notes (out of tree). It has two halves:
//!
//! 1. **`MockSandbox` / `MockProvider`** — the in-process reference backend. It is the
//!    baseline every other provider is compared against: exec success and failure,
//!    `execute_until`, `execute_many` ordering, the background-task table, session cancel,
//!    ping and capability declarations.
//! 2. **`OpenSandboxSandbox` over a mock HTTP/SSE server** — the first real provider client,
//!    exercised end-to-end against a local server that speaks the lifecycle and execd shapes
//!    of the published OpenAPI specs. No real OpenSandbox, no network: the server binds
//!    `127.0.0.1:0`, and every assertion is about the client's mapping of the wire protocol,
//!    not about a live provider.
//!
//! Design rules for this file:
//!
//! * **Offline and deterministic.** No DNS, no external endpoints, no sleeps that decide a
//!   result (small timeouts only bound a "must not hang" assertion).
//! * **Assert the contract, not the implementation.** A provider is free to answer with any
//!   transport as long as `ExecResult`, `TaskState`, errors and capabilities mean what
//!   `crate::sandbox` says they mean.
//! * **A conformance failure is a provider gap, not a test bug.** When a case cannot pass
//!   because a provider genuinely cannot express the operation, it must declare a missing
//!   capability and the test should assert the declared degradation instead of pretending
//!   the capability exists.
//!
//! Run with `cargo test -p limes --test provider_conformance`.

use std::sync::{Arc, Mutex};

use limes::sandbox::{
    Command, ExecResult, Isolation, MockProvider, MockSandbox, Sandbox, SandboxCapabilities,
    SandboxError, SandboxProvider, SpawnSpec, TaskKind, TaskState,
};

// ---------------------------------------------------------------------------
// Shared helpers
// ---------------------------------------------------------------------------

/// A result with the fields conformance cares about; `truncated` is host-only and always
/// false in these scripts unless a case tests it.
fn result(exit_code: u32, output: &str) -> ExecResult {
    ExecResult {
        exit_code,
        output: output.to_string(),
        stopped_early: false,
        truncated: false,
    }
}

/// True if the error is the provider saying "this backend cannot do that", which is a
/// declared degradation rather than a protocol violation.
fn is_unsupported(error: &SandboxError) -> bool {
    matches!(error, SandboxError::Unsupported(_))
}

// ---------------------------------------------------------------------------
// MockSandbox conformance
// ---------------------------------------------------------------------------

/// `execute` returns the command's exit code and merged output, and does not turn a non-zero
/// exit into an error: the guest renders `[exit N]` itself and must see both cases the same
/// way whichever backend ran the command.
#[tokio::test]
async fn mock_exec_reports_success_and_failure_as_results() {
    let sandbox = MockSandbox::new()
        .script_exec(result(0, "hello\n"))
        .script_exec(result(2, "boom\n"));

    let ok = sandbox
        .execute("echo hello".to_string(), 30)
        .await
        .expect("a successful command is Ok");
    assert_eq!(ok.exit_code, 0);
    assert_eq!(ok.output, "hello\n");
    assert!(!ok.stopped_early);

    let failed = sandbox
        .execute("exit 2".to_string(), 30)
        .await
        .expect("a non-zero exit is a result, not a transport error");
    assert_eq!(failed.exit_code, 2);
    assert_eq!(failed.output, "boom\n");

    // The calls were recorded in order, with the arguments the contract says they carry.
    let calls = sandbox.calls();
    assert_eq!(calls.len(), 2, "one recorded call per execute: {calls:?}");
}

/// With no scripted result, a provider must still answer deterministically instead of
/// blocking or panicking: an empty script is a valid provider state.
#[tokio::test]
async fn mock_exec_with_empty_script_is_deterministic() {
    let sandbox = MockSandbox::new();
    let first = sandbox.execute("true".to_string(), 5).await;
    let second = sandbox.execute("true".to_string(), 5).await;
    assert!(first.is_ok(), "empty script must not error: {first:?}");
    assert_eq!(first.unwrap().exit_code, second.unwrap().exit_code);
}

/// `execute_until` reports `stopped_early` and passes the stop pattern through to the
/// backend; the guest relies on it to render the "matched" marker.
#[tokio::test]
async fn mock_exec_until_early_stop_is_observable() {
    let mut early = result(124, "waiting\nREADY\n");
    early.stopped_early = true;
    let sandbox = MockSandbox::new().script_until(early);

    let out = sandbox
        .execute_until(
            "loop; echo READY".to_string(),
            60,
            vec!["NEVER".to_string(), "READY".to_string()],
            Some(3),
        )
        .await
        .expect("execute_until must answer");
    assert!(out.stopped_early, "early stop must survive the mapping");
    assert!(out.output.contains("READY"));

    let calls = sandbox.calls();
    assert!(
        format!("{calls:?}").contains("READY"),
        "the stop pattern must reach the backend: {calls:?}"
    );
    assert!(
        matches!(
            &calls[0],
            limes::sandbox::MockCall::ExecuteUntil { stop_on, hang_s, .. }
                if stop_on == &["NEVER".to_string(), "READY".to_string()]
                    && *hang_s == Some(3)
        ),
        "both patterns and the hang window must reach the backend: {calls:?}"
    );
}

/// `execute_stream` delivers scripted chunks in order and one terminal event; the mock
/// records the call with its hang window. A scripted start failure is the outer `Err`.
#[tokio::test]
async fn mock_exec_stream_delivers_chunks_then_terminal_event() {
    use limes::sandbox::StreamMsg;

    let sandbox = MockSandbox::new()
        .script_stream(vec![
            StreamMsg::Chunk("one\n".to_string()),
            StreamMsg::Chunk("two\n".to_string()),
            StreamMsg::Finished(result(0, "one\ntwo\n")),
        ])
        .script_stream_error(SandboxError::Unavailable("sandbox is gone".to_string()));

    let mut stream = sandbox
        .execute_stream("echo one; echo two".to_string(), 30, Some(2))
        .await
        .expect("a scripted stream starts");
    let mut seen = Vec::new();
    while let Some(message) = stream.recv().await {
        seen.push(message);
    }
    assert_eq!(seen.len(), 3, "two chunks and one terminal event: {seen:?}");
    assert!(matches!(&seen[0], StreamMsg::Chunk(text) if text == "one\n"));
    assert!(matches!(&seen[1], StreamMsg::Chunk(text) if text == "two\n"));
    assert!(
        matches!(&seen[2], StreamMsg::Finished(done) if done.exit_code == 0 && done.output == "one\ntwo\n")
    );

    let error = sandbox
        .execute_stream("bad".to_string(), 30, None)
        .await
        .err()
        .expect("a scripted start failure is the outer Err");
    assert!(matches!(error, SandboxError::Unavailable(_)), "{error:?}");

    let calls = sandbox.calls();
    assert_eq!(calls.len(), 2);
    assert!(matches!(
        &calls[0],
        limes::sandbox::MockCall::ExecuteStream { shell, timeout_s, hang_s }
            if shell == "echo one; echo two" && *timeout_s == 30 && *hang_s == Some(2)
    ));
}

/// `execute_many` returns one slot per command in **input order**, and one command's failure
/// is its own error rather than failing the batch.
#[tokio::test]
async fn mock_exec_many_preserves_input_order_and_per_item_errors() {
    let sandbox = MockSandbox::new().script_many(vec![
        Ok(result(0, "first\n")),
        Ok(result(7, "second\n")),
        Err(SandboxError::Unavailable("third is gone".to_string())),
    ]);

    let commands = vec![
        Command::new("echo first", 10),
        Command::new("echo second", 10),
        Command::new("echo third", 10),
    ];
    let out = sandbox.execute_many(commands).await;
    assert_eq!(out.len(), 3, "one result per command");
    assert_eq!(out[0].as_ref().unwrap().output, "first\n");
    assert_eq!(out[1].as_ref().unwrap().output, "second\n");
    assert_eq!(out[1].as_ref().unwrap().exit_code, 7);
    assert!(
        out[2].is_err(),
        "the third command's error stays local to it"
    );
}

/// Background work: `spawn` returns a handle at once, `poll` observes scripted states,
/// `wait` returns `Running` on its own timeout rather than erroring, `all` lists creation
/// order, and `cancel` ends a handle.
#[tokio::test]
async fn mock_tasks_lifecycle() {
    let sandbox = MockSandbox::new()
        .script_task_state(TaskState::Done {
            exit_code: Some(0),
            output: "log/tasks/1.out".to_string(),
        })
        .script_task_state(TaskState::Running);

    let spawned = sandbox
        .spawn(SpawnSpec::shell("echo bg", 60))
        .await
        .expect("spawn must answer");
    assert_eq!(spawned.kind, TaskKind::Shell);
    assert!(!spawned.at.is_empty(), "a shell task needs a log location");

    let done = sandbox.poll(spawned.id).await.expect("poll must answer");
    assert!(done.is_terminal(), "poll saw the scripted terminal state");

    let timed_out = sandbox
        .wait(spawned.id, 1)
        .await
        .expect("wait must answer Running on its own timeout");
    assert_eq!(timed_out, TaskState::Running);

    let cancelled = sandbox
        .cancel(spawned.id)
        .await
        .expect("cancel must answer");
    assert_eq!(cancelled, TaskState::Cancelled);

    let all = sandbox.all().await.expect("all must answer");
    assert_eq!(all.len(), 1, "one task was ever created: {all:?}");
    assert_eq!(all[0].id, spawned.id);
}

/// `session_cancel` is the teardown the host calls when a person stops the session: every
/// running handle becomes `Cancelled`, and the count says how many were stopped.
#[tokio::test]
async fn mock_session_cancel_stops_running_tasks() {
    let sandbox = MockSandbox::new();
    let a = sandbox
        .spawn(SpawnSpec::shell("sleep 30", 60))
        .await
        .unwrap();
    let b = sandbox
        .spawn(SpawnSpec::shell("sleep 30", 60))
        .await
        .unwrap();

    let cancelled = sandbox
        .cancel_session()
        .await
        .expect("session cancel must answer");
    assert_eq!(cancelled, 2, "both running tasks are stopped");
    assert_eq!(sandbox.cancelled_sessions(), 1, "the call is recorded once");

    for id in [a.id, b.id] {
        assert_eq!(sandbox.poll(id).await.unwrap(), TaskState::Cancelled);
    }
    // Nothing is left Running: a second cancel_session has nothing to do.
    assert_eq!(sandbox.cancel_session().await.unwrap(), 0);
}

/// `ping` is the handshake/doctor surface: it must answer with a transport label and a
/// protocol version, never block.
#[tokio::test]
async fn mock_ping_and_label() {
    let sandbox = MockSandbox::new();
    let info = sandbox.ping().await.expect("ping must answer");
    assert!(
        !info.transport.is_empty(),
        "a backend must name its transport"
    );
    assert!(info.version > 0, "a backend must name its protocol version");
    assert_eq!(sandbox.label(), "mock");
    assert!(!sandbox.describe().is_empty());
}

/// Capabilities are declared, not implied: a provider that cannot stream or kill a process
/// group says so, and `conservative` is the safe default.
#[tokio::test]
async fn mock_capabilities_are_declared() {
    let conservative = MockSandbox::new();
    let caps = conservative.capabilities();
    assert_eq!(caps, SandboxCapabilities::conservative());
    assert_eq!(caps.isolation, Isolation::Unknown);
    assert!(!caps.supports_warm_pool);

    let declared = MockSandbox::with_capabilities(SandboxCapabilities {
        supports_streaming: true,
        supports_kill_group: true,
        supports_persistent_fs: true,
        supports_volume: true,
        supports_background_tasks: true,
        supports_warm_pool: false,
        isolation: Isolation::Gvisor,
        max_timeout_s: Some(3600),
        max_output_bytes: Some(1 << 20),
    });
    let caps = declared.capabilities();
    assert!(caps.supports_streaming);
    assert!(caps.supports_background_tasks);
    assert_eq!(caps.isolation, Isolation::Gvisor);
    assert_eq!(caps.max_timeout_s, Some(3600));
}

/// A spawn that violates the WIT invariants (a shell task with a harness, or an agent task
/// without one) is bad request, not accepted-then-confused.
#[tokio::test]
async fn mock_spawn_rejects_invalid_specs() {
    let sandbox = MockSandbox::new();
    let mut shell_with_harness = SpawnSpec::shell("echo hi", 5);
    shell_with_harness.harness = Some("plan".to_string());
    assert!(
        sandbox.spawn(shell_with_harness).await.is_err(),
        "a shell task must not carry a harness"
    );

    let agent_without_harness = SpawnSpec {
        kind: TaskKind::Agent,
        spec: "do the thing".to_string(),
        timeout_s: None,
        workdir: None,
        harness: None,
    };
    assert!(
        sandbox.spawn(agent_without_harness).await.is_err(),
        "an agent task must name its harness"
    );
}

// ---------------------------------------------------------------------------
// Provider-level conformance
// ---------------------------------------------------------------------------

/// The provider seam hands out sessions that pass the same conformance as a directly built
/// sandbox, and reports its capabilities without opening one.
#[tokio::test]
async fn mock_provider_opens_conforming_sessions() {
    let provider = MockProvider::new().with_capabilities(SandboxCapabilities::local());
    assert_eq!(provider.label(), "mock");
    assert!(provider.capabilities().supports_streaming);
    assert!(!provider.describe().is_empty());

    let session = provider.open().await.expect("open must answer");
    let opened = provider.opened();
    assert_eq!(opened.len(), 1, "the opened session is recorded");

    // A session from the provider is a full Sandbox: run the baseline exec on it.
    let sandbox: Arc<dyn Sandbox> = session;
    let out = sandbox.execute("echo via provider".to_string(), 10).await;
    assert!(out.is_ok(), "provider sessions must execute: {out:?}");
    assert_eq!(sandbox.label(), "mock");
}

/// Opening twice yields two independent sessions; a provider must not share one session's
/// task table or cancel state between sessions.
#[tokio::test]
async fn mock_provider_sessions_are_independent() {
    let provider = MockProvider::new();
    let a = provider.open().await.expect("first open");
    let b = provider.open().await.expect("second open");
    assert_eq!(provider.opened().len(), 2);

    let task = a
        .spawn(SpawnSpec::shell("sleep 30", 60))
        .await
        .expect("spawn on session A");
    assert_eq!(a.all().await.unwrap().len(), 1);
    assert!(
        b.all().await.unwrap().is_empty(),
        "session B never saw session A's task"
    );

    a.cancel_session().await.expect("cancel A");
    assert_eq!(a.poll(task.id).await.unwrap(), TaskState::Cancelled);
    assert!(b.cancel_session().await.unwrap() == 0);
}

/// An unsupported operation is reported as such (`Unsupported`), never as a hang or as a
/// silently wrong answer. This documents the contract for backends like `LocalSandbox`
/// whose `tasks.*` is still `Unsupported`.
#[tokio::test]
async fn unsupported_is_a_declared_error_not_a_hang() {
    // The conservative MockSandbox answers everything, so this asserts the classification
    // helper contract used by the rest of the suite: Unsupported is degraded, anything else
    // is a conformance failure.
    let error = SandboxError::Unsupported("no background tasks".to_string());
    assert!(is_unsupported(&error));
    assert!(!is_unsupported(&SandboxError::Unavailable(
        "gone".to_string()
    )));
}

// ---------------------------------------------------------------------------
// OpenSandbox conformance — an in-test mock HTTP/SSE server
// ---------------------------------------------------------------------------
//
// The client under test is `limes::sandbox_opensandbox::OpenSandboxSandbox`, a thin adapter
// for the OpenSandbox lifecycle API and its per-sandbox `execd` data plane. There is no real
// OpenSandbox here: two loopback HTTP servers stand in for the lifecycle control plane and
// `execd`, speaking the shapes the published OpenAPI specs define and recording every
// request the client makes. The two servers are deliberately separate so "endpoint
// resolution" is a real assertion — the client must send exec traffic to the address
// `GET /v1/sandboxes/{id}/endpoints/44772` returned, not to the lifecycle server.

use limes::sandbox_opensandbox::{OpenSandboxConfig, OpenSandboxSandbox};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream};
use std::time::{Duration, Instant};

/// One request the mock provider received, exactly as it arrived.
#[derive(Debug, Clone)]
struct RecordedRequest {
    server: &'static str,
    method: String,
    /// Path plus query string, as the client sent it.
    target: String,
    headers: Vec<(String, String)>,
    body: String,
}

impl RecordedRequest {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.as_str())
    }

    fn path(&self) -> &str {
        self.target.split('?').next().unwrap_or(&self.target)
    }
}

/// Scripted state shared by the lifecycle and execd servers. One mutex is enough: the tests
/// drive one client sequentially (execute_many is the only concurrent case, and it only
/// appends commands).
#[derive(Default)]
struct MockState {
    requests: Vec<RecordedRequest>,
    /// Sandbox id the create call returned.
    sandbox_id: Option<String>,
    created: usize,
    deleted: Vec<String>,
    /// How many `GET /v1/sandboxes/{id}` polls happened (the first answers Pending).
    status_polls: usize,
    /// Next background execution id to hand out.
    next_exec: u32,
    /// Last foreground/background execution id started.
    last_exec: Option<String>,
    /// How many status polls each background execution has answered.
    bg_status_polls: HashMap<String, usize>,
    /// Execution ids the client interrupted with `DELETE /command?id=`.
    interrupts: Vec<String>,
    /// The execd address the lifecycle server advertises in the endpoint response.
    execd_addr: Option<String>,
}

struct MockServer {
    addr: SocketAddr,
    state: Arc<Mutex<MockState>>,
}

impl MockServer {
    /// Start a lifecycle server and its execd sibling. The lifecycle server advertises the
    /// execd server's address, so every exec call has to travel to it.
    fn pair() -> (Self, Self) {
        let state = Arc::new(Mutex::new(MockState::default()));
        let execd = Self::start(Arc::clone(&state), "execd");
        state.lock().unwrap().execd_addr = Some(execd.endpoint());
        let lifecycle = Self::start(Arc::clone(&state), "lifecycle");
        (lifecycle, execd)
    }

    fn start(state: Arc<Mutex<MockState>>, server: &'static str) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").expect("bind a loopback mock server");
        let addr = listener.local_addr().expect("mock server address");
        let shared = Arc::clone(&state);
        std::thread::Builder::new()
            .name(format!("mock-{server}"))
            .spawn(move || {
                for stream in listener.incoming().flatten() {
                    let state = Arc::clone(&shared);
                    std::thread::spawn(move || handle_connection(stream, state, server));
                }
            })
            .expect("spawn mock server thread");
        Self { addr, state }
    }

    fn endpoint(&self) -> String {
        format!("http://{}", self.addr)
    }

    fn requests(&self) -> Vec<RecordedRequest> {
        self.state.lock().unwrap().requests.clone()
    }

    /// How many requests of `method` whose path ends with `suffix` arrived on `server`.
    fn count(&self, server: &str, method: &str, path_suffix: &str) -> usize {
        self.requests()
            .iter()
            .filter(|request| {
                request.server == server
                    && request.method == method
                    && request.path().ends_with(path_suffix)
            })
            .count()
    }
}

fn handle_connection(mut stream: TcpStream, state: Arc<Mutex<MockState>>, server: &'static str) {
    let Some(request) = read_request(&stream, server) else {
        return;
    };
    let method = request.method.clone();
    let path = request.path().to_string();
    let query = request
        .target
        .split_once('?')
        .map(|(_, query)| query.to_string())
        .unwrap_or_default();
    state.lock().unwrap().requests.push(request.clone());

    // The two planes share one handler with a flat route table; a path that belongs to the
    // other plane is a test bug, so answer 404 loudly rather than pretending.
    let routed = match server {
        "lifecycle" => route_lifecycle(&method, &path, &stream, &state),
        "execd" => route_execd(&method, &path, &query, &request.body, &stream, &state),
        _ => false,
    };
    if !routed {
        respond_json(
            &mut stream,
            404,
            &json!({"error": format!("mock: unrouted {method} {path}")}),
            &[],
        );
    }
    let _ = stream.shutdown(Shutdown::Both);
}

fn route_lifecycle(
    method: &str,
    path: &str,
    stream: &TcpStream,
    state: &Arc<Mutex<MockState>>,
) -> bool {
    let mut state = state.lock().unwrap();
    match (method, path) {
        ("POST", "/v1/sandboxes") => {
            state.created += 1;
            let id = format!("sbx-test-{}", state.created);
            state.sandbox_id = Some(id.clone());
            respond_json(
                stream,
                202,
                &json!({"id": id, "status": {"state": "Pending"}}),
                &[],
            );
        }
        ("GET", "/v1/sandboxes") => {
            respond_json(stream, 200, &json!({"items": [], "pageSize": 1}), &[]);
        }
        ("GET", _) if path.starts_with("/v1/sandboxes/") && path.ends_with("/endpoints/44772") => {
            let execd = state
                .execd_addr
                .clone()
                .expect("execd server recorded before the lifecycle server started");
            let endpoint = execd.trim_start_matches("http://").to_string();
            // The endpoint response's headers are the execd authentication channel; the
            // client must forward them, and must never forward the lifecycle API key.
            respond_json(
                stream,
                200,
                &json!({
                    "endpoint": endpoint,
                    "headers": {"X-EXECD-ACCESS-TOKEN": "execd-token-1"},
                }),
                &[],
            );
        }
        ("GET", _) if path.starts_with("/v1/sandboxes/") => {
            state.status_polls += 1;
            let id = state
                .sandbox_id
                .clone()
                .unwrap_or_else(|| "sbx-test-1".to_string());
            // The first poll is deliberately not Running: the client must poll until the
            // sandbox is ready instead of assuming create == ready.
            let status = if state.status_polls >= 2 {
                "Running"
            } else {
                "Pending"
            };
            respond_json(
                stream,
                200,
                &json!({"id": id, "status": {"state": status}}),
                &[],
            );
        }
        ("DELETE", _) if path.starts_with("/v1/sandboxes/") => {
            let id = path.rsplit('/').next().unwrap_or("").to_string();
            state.deleted.push(id);
            respond_empty(stream, 204);
        }
        _ => return false,
    }
    true
}

fn route_execd(
    method: &str,
    path: &str,
    query: &str,
    body: &str,
    stream: &TcpStream,
    state: &Arc<Mutex<MockState>>,
) -> bool {
    match (method, path) {
        ("GET", "/ping") => {
            respond_text(stream, 200, "ok");
        }
        ("POST", "/command") => {
            let request: Value = serde_json::from_str(body).unwrap_or(Value::Null);
            let command = request
                .get("command")
                .and_then(Value::as_str)
                .unwrap_or("")
                .to_string();
            let background = request
                .get("background")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            if background {
                let id = {
                    let mut state = state.lock().unwrap();
                    state.next_exec += 1;
                    let id = format!("cmd-bg-{}", state.next_exec);
                    state.last_exec = Some(id.clone());
                    id
                };
                sse_begin(stream);
                sse_event(stream, &json!({"type": "init", "text": id}));
                sse_event(
                    stream,
                    &json!({"type": "execution_complete", "exit_code": 0}),
                );
            } else {
                let id = {
                    let mut state = state.lock().unwrap();
                    state.next_exec += 1;
                    let id = format!("cmd-fg-{}", state.next_exec);
                    state.last_exec = Some(id.clone());
                    id
                };
                run_foreground(stream, &command, &id);
            }
        }
        ("DELETE", "/command") => {
            let id = query
                .split('&')
                .find_map(|pair| pair.strip_prefix("id="))
                .unwrap_or("")
                .to_string();
            state.lock().unwrap().interrupts.push(id);
            respond_empty(stream, 200);
        }
        ("GET", _) if path.starts_with("/command/status/") => {
            let id = path.rsplit('/').next().unwrap_or("").to_string();
            let polls = {
                let mut state = state.lock().unwrap();
                let counter = state.bg_status_polls.entry(id.clone()).or_insert(0);
                *counter += 1;
                *counter
            };
            // Running for the first two polls, then finished: the client must observe both
            // a non-terminal and a terminal state, and `wait` must not invent one.
            let body = if polls <= 2 {
                json!({"id": id, "running": true})
            } else {
                json!({"id": id, "running": false, "exit_code": 0})
            };
            respond_json(stream, 200, &body, &[]);
        }
        ("GET", _) if path.ends_with("/logs") => {
            respond_text_with_headers(
                stream,
                200,
                "BG-OK\n",
                &[("EXECD-COMMANDS-TAIL-CURSOR", "6")],
            );
        }
        _ => return false,
    }
    true
}

/// Stream one foreground command: output, an optional error event, then completion. The
/// command text selects the scenario, which keeps the mock deterministic without a scripting
/// DSL (the client is a thin mapping, not a shell).
fn run_foreground(stream: &TcpStream, command: &str, id: &str) {
    sse_begin(stream);
    sse_event(stream, &json!({"type": "init", "text": id}));
    if command.contains("SLOW") {
        // Out-of-order completion for the execute_many test: this command is slower than the
        // one the client sent second, so input order can only survive if the client collects
        // by position rather than by completion.
        std::thread::sleep(Duration::from_millis(250));
        sse_event(stream, &json!({"type": "stdout", "text": "SLOW-OK\n"}));
        sse_event(
            stream,
            &json!({"type": "execution_complete", "exit_code": 0}),
        );
    } else if command.contains("FAST") {
        sse_event(stream, &json!({"type": "stdout", "text": "FAST-OK\n"}));
        sse_event(
            stream,
            &json!({"type": "execution_complete", "exit_code": 0}),
        );
    } else if command.contains("exit 3") {
        sse_event(stream, &json!({"type": "stdout", "text": "boom\n"}));
        sse_event(
            stream,
            &json!({
                "type": "error",
                "error": {"ename": "CommandExecError", "evalue": "exit status 3", "exit_code": 3},
            }),
        );
    } else if command.contains("READY") {
        // Stop-on scenario: the pattern arrives mid-stream; the client must interrupt the
        // execution rather than draining the rest of a long-running command.
        sse_event(stream, &json!({"type": "stdout", "text": "waiting\n"}));
        sse_event(stream, &json!({"type": "stdout", "text": "READY\n"}));
        std::thread::sleep(Duration::from_millis(400));
        sse_event(
            stream,
            &json!({"type": "execution_complete", "exit_code": 0}),
        );
    } else if command.contains("STREAMDROP") {
        // Streaming scenario: one chunk, then a pause so the reader can drop the stream and
        // interrupt; the completion follows either way so the stream always ends.
        sse_event(stream, &json!({"type": "stdout", "text": "chunk-one\n"}));
        std::thread::sleep(Duration::from_millis(350));
        sse_event(stream, &json!({"type": "stdout", "text": "chunk-two\n"}));
        sse_event(
            stream,
            &json!({"type": "execution_complete", "exit_code": 0}),
        );
    } else if command.contains("STREAMHANG") {
        // Hang watchdog scenario: one chunk, then silence longer than the client's `hang_s`.
        sse_event(stream, &json!({"type": "stdout", "text": "s1\n"}));
        std::thread::sleep(Duration::from_millis(3000));
        sse_event(
            stream,
            &json!({"type": "execution_complete", "exit_code": 0}),
        );
    } else if command.contains("SILENT") {
        // Blocking execute-until hang scenario.
        sse_event(stream, &json!({"type": "stdout", "text": "first\n"}));
        std::thread::sleep(Duration::from_millis(3000));
        sse_event(
            stream,
            &json!({"type": "execution_complete", "exit_code": 0}),
        );
    } else if command.contains("STREAMOK") {
        // Streaming scenario: two chunks with a short gap, then a normal completion.
        sse_event(stream, &json!({"type": "stdout", "text": "s1\n"}));
        std::thread::sleep(Duration::from_millis(150));
        sse_event(stream, &json!({"type": "stdout", "text": "s2\n"}));
        sse_event(
            stream,
            &json!({"type": "execution_complete", "exit_code": 0}),
        );
    } else {
        sse_event(stream, &json!({"type": "stdout", "text": "hello\n"}));
        sse_event(stream, &json!({"type": "stderr", "text": "warn\n"}));
        sse_event(
            stream,
            &json!({"type": "execution_complete", "exit_code": 0}),
        );
    }
}

// --- tiny HTTP server helpers (std only; no extra test dependency) ---

fn read_request(stream: &TcpStream, server: &'static str) -> Option<RecordedRequest> {
    let mut reader = BufReader::new(stream.try_clone().ok()?);
    let mut line = String::new();
    if reader.read_line(&mut line).ok()? == 0 {
        return None;
    }
    let mut parts = line.split_whitespace();
    let method = parts.next()?.to_string();
    let target = parts.next()?.to_string();

    let mut headers = Vec::new();
    let mut content_length = 0usize;
    loop {
        let mut header = String::new();
        if reader.read_line(&mut header).ok()? == 0 {
            break;
        }
        let header = header.trim_end();
        if header.is_empty() {
            break;
        }
        if let Some((name, value)) = header.split_once(':') {
            let name = name.trim().to_string();
            let value = value.trim().to_string();
            if name.eq_ignore_ascii_case("content-length") {
                content_length = value.parse().unwrap_or(0);
            }
            headers.push((name, value));
        }
    }
    let mut body = vec![0u8; content_length];
    if content_length > 0 {
        reader.read_exact(&mut body).ok()?;
    }
    Some(RecordedRequest {
        server,
        method,
        target,
        headers,
        body: String::from_utf8_lossy(&body).into_owned(),
    })
}

fn write_head(stream: &TcpStream, status: u16, content_type: &str, extra: &[(&str, &str)]) {
    let reason = match status {
        200 => "OK",
        202 => "Accepted",
        204 => "No Content",
        _ => "Error",
    };
    let mut out = format!("HTTP/1.1 {status} {reason}\r\n");
    if status != 204 {
        out.push_str(&format!("Content-Type: {content_type}\r\n"));
    }
    for (name, value) in extra {
        out.push_str(&format!("{name}: {value}\r\n"));
    }
    out.push_str("Connection: close\r\n\r\n");
    let mut stream_ref = stream;
    let _ = stream_ref.write_all(out.as_bytes());
    let _ = stream_ref.flush();
}

fn respond_json(stream: &TcpStream, status: u16, body: &Value, extra: &[(&str, &str)]) {
    let bytes = body.to_string();
    let mut stream_ref = stream;
    let reason = if status == 202 { "Accepted" } else { "OK" };
    let mut out = format!("HTTP/1.1 {status} {reason}\r\n");
    out.push_str("Content-Type: application/json\r\n");
    out.push_str(&format!("Content-Length: {}\r\n", bytes.len()));
    for (name, value) in extra {
        out.push_str(&format!("{name}: {value}\r\n"));
    }
    out.push_str("Connection: close\r\n\r\n");
    out.push_str(&bytes);
    let _ = stream_ref.write_all(out.as_bytes());
    let _ = stream_ref.flush();
}

fn respond_empty(stream: &TcpStream, status: u16) {
    write_head(stream, status, "text/plain", &[]);
}

fn respond_text(stream: &TcpStream, status: u16, body: &str) {
    respond_text_with_headers(stream, status, body, &[]);
}

fn respond_text_with_headers(stream: &TcpStream, status: u16, body: &str, extra: &[(&str, &str)]) {
    let mut out = format!(
        "HTTP/1.1 {status} OK\r\nContent-Type: text/plain\r\nContent-Length: {}\r\n",
        body.len()
    );
    for (name, value) in extra {
        out.push_str(&format!("{name}: {value}\r\n"));
    }
    out.push_str("Connection: close\r\n\r\n");
    out.push_str(body);
    let mut stream_ref = stream;
    let _ = stream_ref.write_all(out.as_bytes());
    let _ = stream_ref.flush();
}

fn sse_begin(stream: &TcpStream) {
    let mut stream_ref = stream;
    let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n";
    let _ = stream_ref.write_all(head.as_bytes());
    let _ = stream_ref.flush();
}

fn sse_event(stream: &TcpStream, value: &Value) {
    let mut stream_ref = stream;
    let _ = stream_ref.write_all(format!("data: {value}\n\n").as_bytes());
    let _ = stream_ref.flush();
}

// ---------------------------------------------------------------------------
// OpenSandbox conformance cases
// ---------------------------------------------------------------------------

/// Point a client at a mock lifecycle server. The image is required by the create body; the
/// mock never starts one.
fn sandbox_at(lifecycle: &MockServer) -> OpenSandboxSandbox {
    let config = OpenSandboxConfig {
        endpoint: lifecycle.endpoint(),
        image: Some("limes-sandbox:test".to_string()),
        ..OpenSandboxConfig::default()
    };
    OpenSandboxSandbox::new(config)
}

fn sandbox_at_with_key(lifecycle: &MockServer, api_key: &str) -> OpenSandboxSandbox {
    let config = OpenSandboxConfig {
        endpoint: lifecycle.endpoint(),
        image: Some("limes-sandbox:test".to_string()),
        api_key: Some(api_key.to_string()),
        ..OpenSandboxConfig::default()
    };
    OpenSandboxSandbox::new(config)
}

/// Poll `condition` until true or `timeout` passes. Used only for asynchronous cleanup
/// (`Drop`), never to wait for a command result: those have real deadlines in the client.
async fn wait_for(mut condition: impl FnMut() -> bool, timeout: Duration) -> bool {
    let deadline = Instant::now() + timeout;
    while Instant::now() < deadline {
        if condition() {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    condition()
}

/// Lifecycle: lazy create, poll until Running, resolve the execd endpoint from the lifecycle
/// response, run the command on the *execd* server, then delete the sandbox on destroy.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opensandbox_lifecycle_exec_and_cleanup() {
    let (lifecycle, execd) = MockServer::pair();
    let sandbox = sandbox_at(&lifecycle);

    let out = sandbox
        .execute("echo hello".to_string(), 30)
        .await
        .expect("execute must reach the mock execd");
    assert_eq!(out.exit_code, 0);
    assert!(
        out.output.contains("hello"),
        "stdout is in the result: {out:?}"
    );
    assert!(
        out.output.contains("warn"),
        "stderr is merged into output, as the guest renders it: {out:?}"
    );

    // Create happened exactly once, and the client polled the sandbox until Running.
    assert_eq!(lifecycle.count("lifecycle", "POST", "/v1/sandboxes"), 1);
    assert!(
        lifecycle.count("lifecycle", "GET", "/v1/sandboxes/sbx-test-1") >= 1,
        "the client must poll the lifecycle state: {:?}",
        lifecycle.requests()
    );
    // Endpoint resolution is visible on the wire...
    assert_eq!(
        lifecycle.count("lifecycle", "GET", "/endpoints/44772"),
        1,
        "the client must resolve the execd endpoint"
    );
    // ...and exec traffic went to the advertised endpoint, not the lifecycle server.
    assert_eq!(execd.count("execd", "POST", "/command"), 1);
    assert_eq!(lifecycle.count("lifecycle", "POST", "/command"), 0);
    assert_eq!(sandbox.sandbox_id().as_deref(), Some("sbx-test-1"));

    sandbox.destroy().await.expect("destroy must answer");
    assert_eq!(
        lifecycle.count("lifecycle", "DELETE", "/v1/sandboxes/sbx-test-1"),
        1,
        "destroy must delete the sandbox: {:?}",
        lifecycle.requests()
    );
}

/// A non-zero command exit is an `ExecResult` with that exit code, not a transport error.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opensandbox_exec_failure_is_a_result() {
    let (lifecycle, _execd) = MockServer::pair();
    let sandbox = sandbox_at(&lifecycle);

    let out = sandbox
        .execute("exit 3".to_string(), 30)
        .await
        .expect("a command that ran and failed is a result, not an error");
    assert_eq!(out.exit_code, 3);
    assert!(
        out.output.contains("boom"),
        "partial output is kept: {out:?}"
    );
    assert!(!out.stopped_early);
}

/// `execute_until`: the client matches the pattern in the SSE stream, interrupts the
/// execution on execd (`DELETE /command?id=…`) and returns `stopped_early = true` with the
/// bytes it had already read.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opensandbox_exec_until_interrupts_on_match() {
    let (lifecycle, execd) = MockServer::pair();
    let sandbox = sandbox_at(&lifecycle);

    let out = sandbox
        .execute_until(
            "loop; echo READY".to_string(),
            30,
            vec!["NEVER".to_string(), "READY".to_string()],
            None,
        )
        .await
        .expect("execute_until must answer");
    assert!(out.stopped_early, "the match must be reported: {out:?}");
    assert!(out.output.contains("READY"), "partial output is returned");
    assert!(
        out.output.contains("stopped early"),
        "the guest-visible marker is appended: {out:?}"
    );

    let interrupts: Vec<String> = {
        let requests = execd.requests();
        requests
            .iter()
            .filter(|request| request.method == "DELETE" && request.path() == "/command")
            .map(|request| request.target.clone())
            .collect()
    };
    assert_eq!(interrupts.len(), 1, "exactly one interrupt: {interrupts:?}");
    assert!(
        interrupts[0].contains("id=cmd-fg-"),
        "the interrupt names the running execution: {interrupts:?}"
    );
}

/// `execute_until` with `hang_s`: a command that prints once and then goes silent is stopped
/// by the client's watchdog, with the hang marker and an interrupt on execd.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opensandbox_exec_until_hang_interrupts_on_silence() {
    let (lifecycle, execd) = MockServer::pair();
    let sandbox = sandbox_at(&lifecycle);
    let started = Instant::now();

    let out = sandbox
        .execute_until("SILENT".to_string(), 20, Vec::new(), Some(1))
        .await
        .expect("execute_until must answer");
    assert!(out.stopped_early, "the hang must be reported: {out:?}");
    assert_eq!(out.exit_code, 124);
    assert!(
        out.output.contains("first"),
        "output before the hang is kept: {out:?}"
    );
    assert!(
        out.output.contains("[stopped early: no output for 1s]"),
        "the guest-visible hang marker is appended: {out:?}"
    );
    assert!(
        started.elapsed() < Duration::from_secs(6),
        "the hang watchdog did not fire promptly: {:?}",
        started.elapsed()
    );
    let interrupts: Vec<String> = execd
        .requests()
        .into_iter()
        .filter(|request| request.method == "DELETE" && request.path() == "/command")
        .map(|request| request.target)
        .collect();
    assert_eq!(interrupts.len(), 1, "exactly one interrupt: {interrupts:?}");
    assert!(interrupts[0].contains("id=cmd-fg-"), "{interrupts:?}");
}

/// `execute_stream`: chunks arrive as SSE events, then one `Finished` carries the capped
/// output and exit code; a normal completion sends no interrupt.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opensandbox_exec_stream_chunks_then_finished() {
    use limes::sandbox::StreamMsg;

    let (lifecycle, execd) = MockServer::pair();
    let sandbox = sandbox_at(&lifecycle);

    let mut stream = sandbox
        .execute_stream("STREAMOK".to_string(), 20, None)
        .await
        .expect("execute_stream must start");
    let mut chunks = Vec::new();
    let mut finished = None;
    while let Some(message) = stream.recv().await {
        match message {
            StreamMsg::Chunk(text) => chunks.push(text),
            StreamMsg::Finished(result) => {
                finished = Some(result);
                break;
            }
            StreamMsg::Failed(message) => panic!("unexpected failed event: {message}"),
        }
    }
    assert_eq!(chunks, vec!["s1\n".to_string(), "s2\n".to_string()]);
    let finished = finished.expect("a terminal finished event");
    assert_eq!(finished.exit_code, 0);
    assert_eq!(finished.output, "s1\ns2\n");
    assert!(!finished.stopped_early);
    assert_eq!(
        execd.count("execd", "DELETE", "/command"),
        0,
        "a normal stream completion must not interrupt: {:?}",
        execd.requests()
    );
}

/// Dropping a stream's reader interrupts the remote execution and yields the reader-stopped
/// result (exit 124, `stopped_early`, the marker) rather than letting the command run on.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opensandbox_exec_stream_cancel_interrupts() {
    use limes::sandbox::StreamMsg;

    let (lifecycle, execd) = MockServer::pair();
    let sandbox = sandbox_at(&lifecycle);

    let mut stream = sandbox
        .execute_stream("STREAMDROP".to_string(), 20, None)
        .await
        .expect("execute_stream must start");
    let first = stream.recv().await.expect("a first event");
    assert!(
        matches!(&first, StreamMsg::Chunk(text) if text == "chunk-one\n"),
        "the first chunk arrives before the drop: {first:?}"
    );
    // What the host pump does when the guest drops the stream.
    stream.cancel();

    let mut finished = None;
    while let Some(message) = stream.recv().await {
        match message {
            StreamMsg::Chunk(_) => continue,
            StreamMsg::Finished(result) => {
                finished = Some(result);
                break;
            }
            StreamMsg::Failed(message) => panic!("unexpected failed event: {message}"),
        }
    }
    let finished = finished.expect("a terminal finished event after the reader dropped");
    assert_eq!(finished.exit_code, 124);
    assert!(
        finished.stopped_early,
        "a reader drop is stopped_early: {finished:?}"
    );
    assert!(finished.output.contains("chunk-one"), "{finished:?}");
    assert!(
        finished
            .output
            .contains("[stopped early: the reader stopped reading]"),
        "the reader-stopped marker is appended: {finished:?}"
    );

    let interrupted = wait_for(
        || {
            execd.requests().iter().any(|request| {
                request.method == "DELETE"
                    && request.path() == "/command"
                    && request.target.contains("id=cmd-fg-")
            })
        },
        Duration::from_secs(3),
    )
    .await;
    assert!(
        interrupted,
        "a reader drop must interrupt execd: {:?}",
        execd.requests()
    );
}

/// `execute_stream` with `hang_s`: silence after one chunk is the host watchdog, emitted as a
/// `Finished` result with the hang marker, and execd is interrupted.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opensandbox_exec_stream_hang_finishes_with_marker() {
    use limes::sandbox::StreamMsg;

    let (lifecycle, execd) = MockServer::pair();
    let sandbox = sandbox_at(&lifecycle);
    let started = Instant::now();

    let mut stream = sandbox
        .execute_stream("STREAMHANG".to_string(), 20, Some(1))
        .await
        .expect("execute_stream must start");
    let mut chunks = Vec::new();
    let mut finished = None;
    while let Some(message) = stream.recv().await {
        match message {
            StreamMsg::Chunk(text) => chunks.push(text),
            StreamMsg::Finished(result) => {
                finished = Some(result);
                break;
            }
            StreamMsg::Failed(message) => panic!("unexpected failed event: {message}"),
        }
    }
    assert_eq!(chunks, vec!["s1\n".to_string()]);
    let finished = finished.expect("a terminal finished event on hang");
    assert_eq!(finished.exit_code, 124);
    assert!(finished.stopped_early);
    assert!(finished.output.contains("s1"), "{finished:?}");
    assert!(
        finished
            .output
            .contains("[stopped early: no output for 1s]"),
        "the hang marker is in the finished output: {finished:?}"
    );
    assert!(
        started.elapsed() < Duration::from_secs(6),
        "the hang watchdog did not fire promptly: {:?}",
        started.elapsed()
    );
    let interrupted = wait_for(
        || {
            execd.requests().iter().any(|request| {
                request.method == "DELETE"
                    && request.path() == "/command"
                    && request.target.contains("id=cmd-fg-")
            })
        },
        Duration::from_secs(3),
    )
    .await;
    assert!(
        interrupted,
        "a hang must interrupt execd: {:?}",
        execd.requests()
    );
}

/// `execute_many` runs concurrently and returns slots in input order: the first command is
/// the slower one in the mock, so completion order is the reverse of input order.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opensandbox_execute_many_preserves_input_order() {
    let (lifecycle, execd) = MockServer::pair();
    let sandbox = sandbox_at(&lifecycle);

    // Create the sandbox first so this is about execute_many, not about lazy-create racing.
    sandbox
        .execute("echo warm".to_string(), 30)
        .await
        .expect("warm-up execute");

    let out = sandbox
        .execute_many(vec![
            Command::new("echo SLOW", 30),
            Command::new("echo FAST", 30),
        ])
        .await;
    assert_eq!(out.len(), 2, "one slot per command");
    let first = out[0].as_ref().expect("first command succeeded");
    let second = out[1].as_ref().expect("second command succeeded");
    assert!(
        first.output.contains("SLOW-OK"),
        "slot 0 belongs to the first command, not the fastest: {first:?}"
    );
    assert!(
        second.output.contains("FAST-OK"),
        "slot 1 belongs to the second command: {second:?}"
    );
    assert_eq!(execd.count("execd", "POST", "/command"), 3, "warm-up + two");
    assert_eq!(
        lifecycle.count("lifecycle", "POST", "/v1/sandboxes"),
        1,
        "execute_many reuses the session's sandbox"
    );
}

/// Background execution: `spawn` starts an execd background command and returns a handle at
/// once, `wait` observes the terminal status, `all` keeps creation order, and `cancel`
/// interrupts the right execution.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opensandbox_background_tasks() {
    let (lifecycle, execd) = MockServer::pair();
    let sandbox = sandbox_at(&lifecycle);

    let first = sandbox
        .spawn(SpawnSpec::shell("sleep 300", 60))
        .await
        .expect("spawn must answer");
    assert_eq!(first.kind, TaskKind::Shell);
    assert!(
        first.at.contains("/command/") && first.at.contains("/logs"),
        "the handle names where its logs are: {first:?}"
    );

    // The background flag and the command must be on the wire.
    let spawn_request = execd
        .requests()
        .into_iter()
        .find(|request| request.server == "execd" && request.method == "POST")
        .expect("the spawn POST reached execd");
    assert!(
        spawn_request.body.contains("\"background\":true"),
        "spawn must use execd background mode: {}",
        spawn_request.body
    );

    let waited = sandbox.wait(first.id, 10).await.expect("wait must answer");
    match waited {
        TaskState::Done { exit_code, .. } => assert_eq!(exit_code, Some(0)),
        other => panic!("wait must observe the terminal state, got {other:?}"),
    }

    let second = sandbox
        .spawn(SpawnSpec::shell("sleep 300", 60))
        .await
        .expect("second spawn must answer");
    let cancelled = sandbox.cancel(second.id).await.expect("cancel must answer");
    assert_eq!(cancelled, TaskState::Cancelled);
    let interrupts: Vec<String> = execd
        .requests()
        .into_iter()
        .filter(|request| request.method == "DELETE" && request.path() == "/command")
        .map(|request| request.target)
        .collect();
    assert!(
        interrupts.iter().any(|target| target.contains("cmd-bg-2")),
        "cancel interrupts the second background execution: {interrupts:?}"
    );

    let all = sandbox.all().await.expect("all must answer");
    assert_eq!(all.len(), 2, "creation order, both handles: {all:?}");
    assert_eq!(all[0].id, first.id);
    assert_eq!(all[1].id, second.id);
    assert!(
        sandbox.poll(9999).await.is_err(),
        "an unknown handle is a not-found error"
    );

    // Session cancel is the host's "stop", not the session end: it interrupts running work.
    // (The provider client documents this in `cancel_session`'s implementation; the trait
    // docs say "teardown", so this test pins the behaviour the adapter actually honours.)
    let third = sandbox
        .spawn(SpawnSpec::shell("sleep 300", 60))
        .await
        .expect("third spawn must answer");
    let cancelled = sandbox
        .cancel_session()
        .await
        .expect("cancel_session must answer");
    assert_eq!(cancelled, 1, "the one running background task is stopped");
    assert_eq!(sandbox.poll(third.id).await.unwrap(), TaskState::Cancelled);
    assert!(
        execd
            .requests()
            .iter()
            .any(|request| request.method == "DELETE"
                && request.path() == "/command"
                && request.target.contains("cmd-bg-3")),
        "cancel_session interrupts the running execution: {:?}",
        execd.requests()
    );

    // Teardown is `destroy` (and Drop): the sandbox, not just the work, is deleted.
    sandbox.destroy().await.expect("destroy must answer");
    assert_eq!(
        lifecycle.count("lifecycle", "DELETE", "/v1/sandboxes/sbx-test-1"),
        1,
        "destroy deletes the sandbox: {:?}",
        lifecycle.requests()
    );
}

/// Auth: the lifecycle API key is sent as `OPEN-SANDBOX-API-KEY` only to the lifecycle
/// server; execd gets the endpoint response headers and never the lifecycle key.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opensandbox_auth_pass_through() {
    let (lifecycle, execd) = MockServer::pair();
    let sandbox = sandbox_at_with_key(&lifecycle, "test-api-key");
    sandbox
        .execute("echo hello".to_string(), 30)
        .await
        .expect("execute with an api key");

    let lifecycle_requests = lifecycle.requests();
    let create = lifecycle_requests
        .iter()
        .find(|request| request.method == "POST" && request.path() == "/v1/sandboxes")
        .expect("create request");
    assert_eq!(
        create.header("OPEN-SANDBOX-API-KEY"),
        Some("test-api-key"),
        "the lifecycle key is sent as OPEN-SANDBOX-API-KEY"
    );

    let exec_request = execd
        .requests()
        .into_iter()
        .find(|request| request.method == "POST" && request.path() == "/command")
        .expect("exec request");
    assert_eq!(
        exec_request.header("X-EXECD-ACCESS-TOKEN"),
        Some("execd-token-1"),
        "execd auth comes from the endpoint response headers"
    );
    assert_eq!(
        exec_request.header("OPEN-SANDBOX-API-KEY"),
        None,
        "the lifecycle API key must never reach the sandbox data plane"
    );
}

/// `ping` is a health probe, not a lifecycle action: it must not create a sandbox (and must
/// not hang when nothing has been created yet).
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opensandbox_ping_without_creating() {
    let (lifecycle, _execd) = MockServer::pair();
    let sandbox = sandbox_at(&lifecycle);

    let info = sandbox.ping().await.expect("ping must answer");
    assert!(!info.transport.is_empty());
    assert_eq!(
        lifecycle.count("lifecycle", "POST", "/v1/sandboxes"),
        0,
        "ping must not create a sandbox: {:?}",
        lifecycle.requests()
    );
    assert!(lifecycle
        .requests()
        .iter()
        .any(|request| request.path() == "/v1/sandboxes"));
}

/// A missing lifecycle server is a clear `Unavailable`, not a hang: the client's HTTP calls
/// are bounded, and the test still wraps the call in an outer timeout to fail fast if that
/// contract regresses.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opensandbox_missing_server_is_a_clear_error() {
    // Bind then drop, so the port is almost certainly closed.
    let probe = TcpListener::bind("127.0.0.1:0").expect("reserve a port");
    let dead_endpoint = format!("http://{}", probe.local_addr().unwrap());
    drop(probe);

    let config = OpenSandboxConfig {
        endpoint: dead_endpoint.clone(),
        image: Some("limes-sandbox:test".to_string()),
        ..OpenSandboxConfig::default()
    };
    let sandbox = OpenSandboxSandbox::new(config);

    let result = tokio::time::timeout(
        Duration::from_secs(20),
        sandbox.execute("echo hello".to_string(), 5),
    )
    .await
    .expect("execute must fail fast, not hang");

    match result {
        Err(SandboxError::Unavailable(message)) => {
            assert!(
                message.contains("cannot reach") || message.contains("OpenSandbox"),
                "the error must name the unreachable provider: {message}"
            );
            assert!(
                message.contains(&dead_endpoint) || message.contains("127.0.0.1"),
                "the error must name the endpoint: {message}"
            );
            assert!(
                !message.contains("test-api-key"),
                "the error must not echo credentials: {message}"
            );
        }
        other => panic!("expected SandboxError::Unavailable, got {other:?}"),
    }
}

/// Dropping the session deletes its sandbox: the provider owns the lifecycle, and a host that
/// forgets to call `destroy` must not leak sandboxes.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opensandbox_drop_deletes_sandbox() {
    let (lifecycle, _execd) = MockServer::pair();
    {
        let sandbox = sandbox_at(&lifecycle);
        sandbox
            .execute("echo hello".to_string(), 30)
            .await
            .expect("execute before drop");
        assert_eq!(sandbox.sandbox_id().as_deref(), Some("sbx-test-1"));
        // Dropped here.
    }

    let deleted = wait_for(
        || lifecycle.count("lifecycle", "DELETE", "/v1/sandboxes/sbx-test-1") >= 1,
        Duration::from_secs(3),
    )
    .await;
    assert!(
        deleted,
        "drop must delete the sandbox: {:?}",
        lifecycle.requests()
    );
}

// ---------------------------------------------------------------------------
// Provider-level conformance (OpenSandbox implements the provider seam too)
// ---------------------------------------------------------------------------

/// `SandboxProvider::open` must probe the control plane without creating anything, hand back
/// a session that reports the same declared capabilities, and that session must execute.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn opensandbox_provider_opens_without_creating() {
    use limes::sandbox_opensandbox::OpenSandboxProvider;

    let (lifecycle, _execd) = MockServer::pair();
    let provider = OpenSandboxProvider::new(OpenSandboxConfig {
        endpoint: lifecycle.endpoint(),
        image: Some("limes-sandbox:test".to_string()),
        ..OpenSandboxConfig::default()
    });

    assert_eq!(provider.label(), "opensandbox");
    assert!(provider.describe().contains("opensandbox"));

    let caps = provider.capabilities();
    assert!(
        caps.supports_streaming,
        "stop_on matches the live SSE stream"
    );
    assert!(caps.supports_background_tasks, "execd background commands");
    assert!(caps.supports_kill_group, "execd interrupt kills the group");
    assert!(
        caps.supports_persistent_fs,
        "one sandbox serves the session"
    );
    assert!(!caps.supports_warm_pool, "this client has no pool path");
    assert_eq!(
        caps.isolation,
        Isolation::Container,
        "no secure runtime named"
    );
    assert!(caps.max_output_bytes.is_some(), "the client caps replies");

    let session = provider.open().await.expect("open must answer");
    assert_eq!(session.label(), "opensandbox");
    assert_eq!(
        session.capabilities(),
        caps,
        "the provider and the session it opens must agree"
    );

    // Opening is a health probe, not a lifecycle action.
    assert_eq!(
        lifecycle.count("lifecycle", "POST", "/v1/sandboxes"),
        0,
        "open must not create a sandbox: {:?}",
        lifecycle.requests()
    );
    assert!(
        lifecycle
            .requests()
            .iter()
            .any(|request| request.method == "GET" && request.path() == "/v1/sandboxes"),
        "open probes the control plane: {:?}",
        lifecycle.requests()
    );

    let out = session
        .execute("echo hello".to_string(), 30)
        .await
        .expect("a provider session must execute");
    assert_eq!(out.exit_code, 0);
}

/// Capability declarations are a function of configuration: a mounted workdir claims volumes,
/// a named secure runtime claims the matching isolation, and an unknown runtime is `Unknown`
/// rather than a guess.
#[test]
fn opensandbox_capabilities_follow_configuration() {
    use limes::sandbox_opensandbox::capabilities_for;

    let plain = capabilities_for(&OpenSandboxConfig {
        image: Some("limes-sandbox:test".to_string()),
        ..OpenSandboxConfig::default()
    });
    assert!(
        !plain.supports_volume,
        "no mount configured, no volume claimed"
    );
    assert_eq!(plain.isolation, Isolation::Container);

    let mounted = capabilities_for(&OpenSandboxConfig {
        image: Some("limes-sandbox:test".to_string()),
        workdir: Some("/work".to_string()),
        memory_dir: Some("/state/sessions/s1/memory".to_string()),
        ..OpenSandboxConfig::default()
    });
    assert!(mounted.supports_volume, "a configured mount is claimed");

    for (runtime, expected) in [
        ("gvisor", Isolation::Gvisor),
        ("runsc", Isolation::Gvisor),
        ("kata", Isolation::Kata),
        ("firecracker", Isolation::Microvm),
        ("runc", Isolation::Container),
        ("some-future-runtime", Isolation::Unknown),
    ] {
        let caps = capabilities_for(&OpenSandboxConfig {
            image: Some("limes-sandbox:test".to_string()),
            secure_runtime: Some(runtime.to_string()),
            ..OpenSandboxConfig::default()
        });
        assert_eq!(
            caps.isolation, expected,
            "OPENSANDBOX_SECURE_RUNTIME={runtime} must map to {expected:?}"
        );
    }
}
