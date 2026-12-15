//! The launcher contract, exercised over a real socket with a fake container runtime.
//!
//! `LocalLauncher` runs the operator's runtime as a child process, so these tests put a shell
//! script named `podman` in front of it (via `LIMES_LAUNCHER_CMD`, an absolute path, so no
//! test mutates its own process-global `PATH` while other tests run in parallel). The script
//! records every argv and whether the gateway key was in its environment, and answers `run`,
//! `rm` and `inspect` in configurable ways. That is enough to prove the things that matter:
//!
//! - a start runs the runtime twice (agent, then gateway in the agent's network namespace),
//!   with the workspace and state mounts and `LIMES_HOME=/state`;
//! - the provider key reaches the gateway's *environment* only, never an argv and never the
//!   agent;
//! - the generated id is valid, the launch is appended to `launches.jsonl`, and a stop removes
//!   exactly the containers the console started;
//! - a read-only deployment answers 501 and executes nothing.

mod common;

use std::path::PathBuf;

use common::{
    base_config, delete, get, post, post_json, request_with_headers, Fixture, TestServer, TOKEN,
};
use limes_console::config::{AuthSettings, Config, LauncherBackend, LauncherSettings};
use limes_console::ids::validate_session_id;
use limes_console::launcher::{
    append_launch, from_config, handle_for_backend, handle_for_session, pod_name, read_launch,
    session_label_value, K8sLauncher, LaunchRecord, Launcher, LocalLauncher, ModelEndpoint,
    SessionStatus, AGENT_ENTRYPOINT, APP_NAME_LABEL, BACKEND_K8S, DIAGNOSTIC_EVENTS_LIMIT,
    GATEWAY_CONTAINER, KEY_SECRET_FIELD, LAUNCHES_FILE, MANAGED_BY_LABEL, SESSION_LABEL,
};
use serde_json::{json, Value};

/// The provider key the fake key file holds. It must never show up in an argv or a log.
const KEY: &str = "sk-launcher-test-do-not-leak-4f2b";

// --- fake podman -------------------------------------------------------------------------

/// One recorded invocation of the fake runtime.
#[derive(Debug, Clone)]
struct Invocation {
    args: Vec<String>,
    /// Whether the fake runtime saw `LIMES_API_KEY` in its own environment. True only for
    /// the gateway invocation: the key is inherited by the runtime process for that one
    /// container, never placed on a command line.
    key_in_env: bool,
}

impl Invocation {
    fn first(&self) -> &str {
        self.args.first().map(String::as_str).unwrap_or("")
    }

    fn has_arg(&self, arg: &str) -> bool {
        self.args.iter().any(|value| value == arg)
    }

    fn arg_after(&self, flag: &str) -> Option<&str> {
        let index = self.args.iter().position(|value| value == flag)?;
        self.args.get(index + 1).map(String::as_str)
    }
}

/// A fake container runtime: records argv + key presence, answers deterministically.
struct FakePodman {
    command: PathBuf,
    log: PathBuf,
    state: PathBuf,
    key_file: PathBuf,
}

impl FakePodman {
    fn install(fixture: &Fixture) -> Self {
        let root = fixture.home().join("fake-podman");
        let bin = root.join("bin");
        let state = root.join("state");
        std::fs::create_dir_all(&bin).expect("create fake bin dir");
        std::fs::create_dir_all(&state).expect("create fake state dir");
        let log = root.join("invocations.log");
        let command = bin.join("podman");
        let key_file = fixture.home().join("provider.key");

        // Shell braces are doubled for `format!`; `{log}`/`{state}` are the only placeholders.
        let script = format!(
            r#"#!/bin/sh
# Fake podman for console launcher tests: record, then answer.
log='{log}'
state='{state}'
{{
  printf 'INVOCATION\n'
  for arg in "$@"; do printf 'ARG %s\n' "$arg"; done
  if [ -n "${{LIMES_API_KEY+x}}" ]; then printf 'ENV key=present\n'; else printf 'ENV key=absent\n'; fi
  printf 'END\n'
}} >> "$log"
case "${{1:-}}" in
  run) exit 0 ;;
  rm) exit 0 ;;
  inspect)
    case "$*" in
      *ExitCode*) cat "$state/exit-code" 2>/dev/null || printf '1\n'; exit 0 ;;
    esac
    if [ -f "$state/inspect-fails" ]; then exit 125; fi
    if [ -f "$state/running" ]; then printf 'true\n'; else printf 'false\n'; fi
    exit 0 ;;
  *) exit 0 ;;
esac
"#,
            log = log.display(),
            state = state.display(),
        );
        std::fs::write(&command, script).expect("write the fake podman script");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&command, std::fs::Permissions::from_mode(0o755))
                .expect("make the fake podman executable");
        }
        Self {
            command,
            log,
            state,
            key_file,
        }
    }

    /// Write the provider key file the launcher reads, and return its content.
    fn write_key(&self) -> &'static str {
        std::fs::write(&self.key_file, format!("{KEY}\n")).expect("write the fake key file");
        KEY
    }

    /// Settings for a local launcher pointed at this fake runtime.
    fn settings(&self) -> LauncherSettings {
        LauncherSettings {
            backend: LauncherBackend::Local,
            command: self.command.display().to_string(),
            image: "limes:test".to_string(),
            provider_key_file: Some(self.key_file.clone()),
            namespace: Some("limes".to_string()),
            ..LauncherSettings::default()
        }
    }

    fn invocations(&self) -> Vec<Invocation> {
        let Ok(text) = std::fs::read_to_string(&self.log) else {
            return Vec::new();
        };
        let mut invocations = Vec::new();
        let mut current: Option<Invocation> = None;
        for line in text.lines() {
            if line == "INVOCATION" {
                current = Some(Invocation {
                    args: Vec::new(),
                    key_in_env: false,
                });
            } else if line == "END" {
                if let Some(invocation) = current.take() {
                    invocations.push(invocation);
                }
            } else if let Some(invocation) = current.as_mut() {
                if let Some(arg) = line.strip_prefix("ARG ") {
                    invocation.args.push(arg.to_string());
                } else if line == "ENV key=present" {
                    invocation.key_in_env = true;
                }
            }
        }
        invocations
    }

    fn runs(&self) -> Vec<Invocation> {
        self.invocations()
            .into_iter()
            .filter(|invocation| invocation.first() == "run")
            .collect()
    }

    fn set_running(&self, running: bool) {
        let marker = self.state.join("running");
        if running {
            std::fs::write(&marker, "").unwrap();
        } else {
            let _ = std::fs::remove_file(marker);
        }
    }

    fn set_exit_code(&self, code: i32) {
        std::fs::write(self.state.join("exit-code"), format!("{code}\n")).unwrap();
    }

    fn set_inspect_fails(&self, fails: bool) {
        let marker = self.state.join("inspect-fails");
        if fails {
            std::fs::write(&marker, "").unwrap();
        } else {
            let _ = std::fs::remove_file(marker);
        }
    }
}

// --- helpers -----------------------------------------------------------------------------

fn start_session(server: &TestServer, body: &str) -> common::HttpResponse {
    post_json(server.addr, "/api/sessions", Some(TOKEN), body)
}

fn session_id(response: &common::HttpResponse) -> String {
    let handle = response.json();
    handle["session"]
        .as_str()
        .unwrap_or_else(|| panic!("no session id in {handle}"))
        .to_string()
}

fn containers(response: &common::HttpResponse) -> Vec<String> {
    serde_json::from_value(response.json()["containers"].clone()).expect("containers array")
}

fn assert_no_key_anywhere(invocations: &[Invocation]) {
    for invocation in invocations {
        assert!(
            !invocation.args.iter().any(|arg| arg.contains(KEY)),
            "the provider key must never be on a command line: {invocation:?}"
        );
    }
}

// --- tests -------------------------------------------------------------------------------

#[test]
fn local_start_runs_agent_then_gateway_and_keeps_the_key_out_of_the_agent() {
    let fixture = Fixture::new("launcher-start");
    let fake = FakePodman::install(&fixture);
    let key = fake.write_key();
    let server = TestServer::start_with_launcher(&fixture, fake.settings());

    let response = start_session(&server, r#"{"task":"tidy the build"}"#);
    assert_eq!(response.status, 201, "body: {}", response.body);
    let id = session_id(&response);
    validate_session_id(&id).unwrap_or_else(|error| panic!("{id:?} is not a valid id: {error}"));
    assert_eq!(response.json()["backend"], json!("local"));
    let handle_containers = containers(&response);
    assert_eq!(
        handle_containers,
        vec![format!("limes-{id}"), format!("limes-{id}-gateway")]
    );

    let calls = fake.invocations();
    let runs = fake.runs();
    assert_eq!(
        runs.len(),
        2,
        "one agent run and one gateway run: {calls:?}"
    );
    let (agent, gateway) = (&runs[0], &runs[1]);
    assert_eq!(
        agent.arg_after("--name"),
        Some(format!("limes-{id}").as_str()),
        "the agent container runs first, as in deploy/container/run.sh"
    );
    assert_eq!(
        gateway.arg_after("--name"),
        Some(format!("limes-{id}-gateway").as_str()),
        "the gateway is the second container"
    );

    // Mounts: the workspace as a read-only **seed** (the session works on a copy), /state
    // from the console home read-only with the session directory and the workspace copy
    // writable, and the human's side read-only outside both — so the console can read what
    // the agent wrote while the agent cannot rewrite the launch record, a sibling session, or
    // a message in a person's voice.
    let home = fixture.home().canonicalize().expect("fixture home");
    let session_dir = home.join("sessions").join(&id);
    let workspace = home.join("workspaces").join(&id);
    let human = home.join("human").join(&id);
    for needle in [
        format!(
            "{}:/work:ro,z",
            workspace.canonicalize().expect("workspace").display()
        ),
        format!("{}:/state:ro,z", home.display()),
        format!(
            "{}:/state/sessions/{id}:z",
            session_dir.canonicalize().expect("session dir").display()
        ),
        format!(
            "{}:/state/ephemeral/{id}:z",
            home.join("ephemeral")
                .join(&id)
                .canonicalize()
                .expect("ephemeral")
                .display()
        ),
        format!(
            "{}:/human:ro,z",
            human.canonicalize().expect("human dir").display()
        ),
    ] {
        assert!(
            agent.has_arg(&needle),
            "the agent argv must mount {needle:?}: {:?}",
            agent.args
        );
    }
    assert!(agent.has_arg("LIMES_HOME=/state"), "{:?}", agent.args);
    assert!(agent.has_arg("LIMES_WORKDIR=/work"), "{:?}", agent.args);
    // The two properties the console path used to lose: a copy instead of the real tree, and
    // a human channel the session cannot write.
    assert!(agent.has_arg("LIMES_EPHEMERAL=1"), "{:?}", agent.args);
    assert!(agent.has_arg("LIMES_HUMAN_DIR=/human"), "{:?}", agent.args);
    assert!(agent.has_arg("limes:test"), "{:?}", agent.args);
    // The agent command is `<image> run --session <id> <task>`.
    assert_eq!(
        agent.args[agent.args.len() - 4..].to_vec(),
        vec![
            "run".to_string(),
            "--session".to_string(),
            id.clone(),
            "tidy the build".to_string()
        ],
        "{:?}",
        agent.args
    );
    assert_eq!(
        agent.args.last().map(String::as_str),
        Some("tidy the build")
    );

    // The gateway shares the agent's network namespace and gets the key *by name*.
    assert!(
        gateway.has_arg(&format!("--network=container:limes-{id}")),
        "{:?}",
        gateway.args
    );
    assert!(
        gateway.has_arg("LIMES_GATEWAY_LISTEN=127.0.0.1:18990"),
        "{:?}",
        gateway.args
    );
    let key_index = gateway
        .args
        .iter()
        .position(|arg| arg == "LIMES_API_KEY")
        .expect("the gateway's argv names the key variable");
    assert_eq!(gateway.args[key_index - 1], "-e", "{:?}", gateway.args);

    // Key isolation: the value is in the gateway runtime's environment, never an argv, and
    // the agent runtime's environment does not have it at all.
    assert!(
        gateway.key_in_env,
        "the gateway runtime must inherit the key"
    );
    assert!(
        !agent.key_in_env,
        "the agent invocation must not have the key in its environment: {agent:?}"
    );
    assert!(
        !agent.args.iter().any(|arg| arg.contains("LIMES_API_KEY")),
        "the agent argv must not mention the key at all: {:?}",
        agent.args
    );
    assert_no_key_anywhere(&calls);
    assert!(!calls
        .iter()
        .any(|call| call.args.iter().any(|arg| arg.as_str() == key)));
}

#[test]
fn a_generated_session_id_is_valid_and_the_launch_is_recorded() {
    let fixture = Fixture::new("launcher-record");
    let fake = FakePodman::install(&fixture);
    fake.write_key();
    let server = TestServer::start_with_launcher(&fixture, fake.settings());

    let response = start_session(&server, r#"{"task":"tidy the build"}"#);
    assert_eq!(response.status, 201, "body: {}", response.body);
    let id = session_id(&response);
    validate_session_id(&id).expect("a generated id must pass ids::validate_session_id");
    let parts: Vec<&str> = id.split('-').collect();
    assert_eq!(parts.len(), 2, "{id:?} must be <seconds>-<6 hex>");
    assert!(
        parts[1].len() == 6
            && parts[1]
                .chars()
                .all(|c| c.is_ascii_digit() || ('a'..='f').contains(&c)),
        "{id:?} must end in 6 lowercase hex digits"
    );
    assert!(
        id.chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-'),
        "{id:?} must only contain [a-z0-9-]"
    );

    // The session record the console will read and the workspace the model writes exist.
    let home = fixture.home().canonicalize().expect("fixture home");
    assert!(home.join("sessions").join(&id).is_dir());
    assert!(home.join("workspaces").join(&id).is_dir());

    // And the launch is appended to the console's own evidence file.
    let record_path = home.join(LAUNCHES_FILE);
    let text = std::fs::read_to_string(&record_path).expect("launches.jsonl was written");
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines.len(), 1, "one launch, one line: {text}");
    let record: Value = serde_json::from_str(lines[0]).expect("a valid launch record");
    assert_eq!(record["session"], json!(id));
    assert_eq!(record["backend"], json!("local"));
    assert_eq!(record["task"], json!("tidy the build"));
    assert_eq!(
        record["containers"],
        json!(containers(&response)),
        "the record names what the launcher started"
    );
    assert!(
        record["ts"].as_u64().unwrap_or(0) > 0,
        "the record is timestamped: {record}"
    );
}

#[test]
fn an_explicit_session_id_and_model_are_used_and_an_invalid_one_is_refused() {
    let fixture = Fixture::new("launcher-explicit-id");
    let fake = FakePodman::install(&fixture);
    fake.write_key();
    let server = TestServer::start_with_launcher(&fixture, fake.settings());

    let response = start_session(
        &server,
        r#"{"task":"tidy the build","session":"nightly-abc123","model":"test-model"}"#,
    );
    assert_eq!(response.status, 201, "body: {}", response.body);
    assert_eq!(session_id(&response), "nightly-abc123");
    let agent = &fake.runs()[0];
    assert!(
        agent.has_arg("LIMES_MODEL=test-model"),
        "the requested model reaches the agent: {:?}",
        agent.args
    );
    let records = std::fs::read_to_string(fixture.home().join(LAUNCHES_FILE)).unwrap();
    assert!(
        records.contains("\"session\":\"nightly-abc123\""),
        "{records}"
    );

    // Invalid ids are refused before anything runs, and so is a blank task.
    for body in [
        r#"{"task":"tidy the build","session":"../escape"}"#,
        r#"{"task":"tidy the build","session":"a/b"}"#,
        r#"{"task":"   "}"#,
    ] {
        let response = start_session(&server, body);
        assert_eq!(
            response.status, 400,
            "{body} must be a 400, got {}: {}",
            response.status, response.body
        );
    }
    // Only the one valid start reached the runtime.
    assert_eq!(
        fake.runs().len(),
        2,
        "nothing but the valid start may execute a container: {:?}",
        fake.invocations()
    );
}

#[test]
fn delete_removes_exactly_the_containers_the_console_started() {
    let fixture = Fixture::new("launcher-delete");
    let fake = FakePodman::install(&fixture);
    fake.write_key();
    let server = TestServer::start_with_launcher(&fixture, fake.settings());

    let started = start_session(&server, r#"{"task":"tidy the build"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let id = session_id(&started);
    let expected: Vec<String> = containers(&started);

    let response = delete(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN));
    assert_eq!(response.status, 200, "body: {}", response.body);
    assert_eq!(response.json()["ok"], json!(true));
    assert_eq!(response.json()["stopped"], json!(expected));

    let calls = fake.invocations();
    let removed: Vec<&Invocation> = calls
        .iter()
        .filter(|invocation| invocation.first() == "rm")
        .collect();
    assert_eq!(removed.len(), 1, "one rm call removes both containers");
    let rm = removed[0];
    assert!(
        rm.has_arg("-f"),
        "the runtime must not wait on a stop: {:?}",
        rm.args
    );
    for name in &expected {
        assert!(rm.has_arg(name), "{:?} must include {name}", rm.args);
    }
    // A successful stop appends a stop-marked copy of the launch record; the newest line is
    // what read_launch/read_launches report, and the original launch line stays intact.
    let record = read_launch(fixture.home(), &id)
        .expect("readable launch record")
        .expect("the stop marker is a launch record");
    assert!(record.stopped_at.is_some(), "the newest record is stopped");
    assert_eq!(record.backend, "local");
    assert_eq!(record.session, id);
    let text = std::fs::read_to_string(fixture.home().join(LAUNCHES_FILE)).unwrap();
    assert_eq!(
        text.lines().count(),
        2,
        "append-only: launch + stop marker: {text}"
    );
}

#[test]
fn delete_refuses_a_session_the_console_did_not_start() {
    let fixture = Fixture::new("launcher-delete-foreign");
    let fake = FakePodman::install(&fixture);
    fake.write_key();
    // A session that exists on disk but has no launch record: started by hand, or by another
    // console. The console has no honest way to stop it.
    fixture.write_session("by-hand", "");
    let server = TestServer::start_with_launcher(&fixture, fake.settings());

    let response = delete(server.addr, "/api/sessions/by-hand", Some(TOKEN));
    assert_eq!(response.status, 409, "body: {}", response.body);
    let error = response.json()["error"].as_str().unwrap_or("").to_string();
    assert!(
        error.contains("was not started by this console"),
        "the 409 must say why: {error}"
    );

    // An id with no directory at all is a 404, not a 409: there is nothing to conflict with.
    let response = delete(server.addr, "/api/sessions/never-existed", Some(TOKEN));
    assert_eq!(response.status, 404, "body: {}", response.body);

    assert!(
        fake.invocations().is_empty(),
        "a refused stop must run nothing: {:?}",
        fake.invocations()
    );
}

#[test]
fn a_read_only_deployment_answers_501_and_runs_nothing() {
    let fixture = Fixture::new("launcher-none");
    let fake = FakePodman::install(&fixture);
    fake.write_key();
    // Noop is chosen by the configuration, not by the command; point the command at the fake
    // anyway so a bug that runs it would be visible.
    let settings = LauncherSettings {
        backend: LauncherBackend::None,
        ..fake.settings()
    };
    let server = TestServer::start_with_launcher(&fixture, settings);

    let response = start_session(&server, r#"{"task":"tidy the build"}"#);
    assert_eq!(response.status, 501, "body: {}", response.body);
    let error = response.json()["error"].as_str().unwrap_or("").to_string();
    assert!(
        error.contains("does not start sessions"),
        "the 501 must be explicit: {error}"
    );

    // A stop is refused the same way: this deployment never started anything.
    let response = delete(server.addr, "/api/sessions/whatever", Some(TOKEN));
    assert_eq!(response.status, 501, "body: {}", response.body);

    assert!(
        fake.invocations().is_empty(),
        "a read-only deployment must execute nothing: {:?}",
        fake.invocations()
    );
    assert!(
        !fixture.home().join(LAUNCHES_FILE).exists(),
        "a read-only deployment must not write a launch record"
    );
}

#[test]
fn local_start_without_a_key_file_fails_before_running_anything() {
    let fixture = Fixture::new("launcher-no-key");
    let fake = FakePodman::install(&fixture);
    let settings = LauncherSettings {
        provider_key_file: None,
        ..fake.settings()
    };
    let server = TestServer::start_with_launcher(&fixture, settings);

    let response = start_session(&server, r#"{"task":"tidy the build"}"#);
    assert_eq!(response.status, 500, "body: {}", response.body);
    let error = response.json()["error"].as_str().unwrap_or("").to_string();
    assert!(
        error.contains("provider key file"),
        "the error must name the missing key file: {error}"
    );
    assert!(
        fake.invocations().is_empty(),
        "no container is started without the gateway's key: {:?}",
        fake.invocations()
    );
}

/// `ETXTBSY` is transient, and Linux produces it for reasons that have nothing to do with a
/// test suite: `execve` refuses a file that any process holds open for writing, so an operator
/// upgrading `podman` in place can hit it. Failing the launch is the wrong answer.
///
/// This reproduces the condition deterministically by holding the fake runtime open for writing
/// longer than one attempt: without the retry the status is `Unknown` (the spawn failed), with it
/// the launch comes out the other side.
#[tokio::test]
async fn a_runtime_that_is_being_written_is_waited_out_not_treated_as_missing() {
    let fixture = Fixture::new("launcher-busy-binary");
    let fake = FakePodman::install(&fixture);
    fake.write_key();
    fake.set_running(true);
    let launcher = LocalLauncher::new(fake.settings(), fixture.home().to_path_buf());
    let handle = handle_for_session("busy-check").expect("a valid handle");

    // Linux refuses to exec a file that is open for writing anywhere — including here, in the
    // process that is about to exec it.
    let writer = std::fs::OpenOptions::new()
        .write(true)
        .open(&fake.command)
        .expect("hold the fake runtime open for writing");
    tokio::spawn(async move {
        tokio::time::sleep(std::time::Duration::from_millis(35)).await;
        drop(writer);
    });

    assert_eq!(
        launcher.status(&handle).await.unwrap(),
        SessionStatus::Running,
        "a binary that is busy for a moment is waited out, not reported as unrunnable"
    );
}

#[tokio::test]
async fn status_parses_running_exited_and_unknown() {
    let fixture = Fixture::new("launcher-status");
    let fake = FakePodman::install(&fixture);
    fake.write_key();
    let launcher = LocalLauncher::new(fake.settings(), fixture.home().to_path_buf());
    let handle = handle_for_session("status-check").expect("a valid handle");

    fake.set_running(true);
    assert_eq!(
        launcher.status(&handle).await.unwrap(),
        SessionStatus::Running
    );

    fake.set_running(false);
    fake.set_exit_code(7);
    assert_eq!(
        launcher.status(&handle).await.unwrap(),
        SessionStatus::Exited { code: 7 }
    );

    // An inspect that fails is Unknown: the console never guesses liveness from a transcript.
    fake.set_inspect_fails(true);
    assert_eq!(
        launcher.status(&handle).await.unwrap(),
        SessionStatus::Unknown
    );

    // A runtime that cannot be executed at all is Unknown too, not an error to the caller.
    let missing = LocalLauncher::new(
        LauncherSettings {
            command: "/nonexistent/container-runtime".to_string(),
            ..fake.settings()
        },
        fixture.home().to_path_buf(),
    );
    assert_eq!(
        missing.status(&handle).await.unwrap(),
        SessionStatus::Unknown
    );
}

/// A guard against the tests themselves silently losing the "record is where the console
/// looks" property: `read_launch` must find a record the launcher wrote.
#[test]
fn the_launch_record_is_readable_and_shaped_as_documented() {
    use limes_console::launcher::read_launch;

    let fixture = Fixture::new("launcher-read-record");
    let fake = FakePodman::install(&fixture);
    fake.write_key();
    let server = TestServer::start_with_launcher(&fixture, fake.settings());
    let started = start_session(&server, r#"{"task":"tidy the build"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let id = session_id(&started);

    let record = read_launch(fixture.home(), &id)
        .expect("blameless read")
        .expect("the launch was recorded");
    assert_eq!(record.session, id);
    assert_eq!(record.backend, "local");
    assert_eq!(record.task, "tidy the build");
    assert_eq!(record.containers, containers(&started));
    assert!(record.ts > 0);
    assert_eq!(read_launch(fixture.home(), "never-started").unwrap(), None);
}

/// The launcher-level model endpoint override is the **gateway's** setting, and only when the
/// deployment configured it: the agent must keep talking to its own loopback gateway.
#[test]
fn a_configured_api_base_and_style_reach_the_local_gateway_only() {
    let fixture = Fixture::new("launcher-api-override-local");
    let fake = FakePodman::install(&fixture);
    fake.write_key();
    let settings = LauncherSettings {
        api_base: Some("http://magpie.limes.svc.cluster.local:8080/v1".to_string()),
        api_style: Some("anthropic".to_string()),
        ..fake.settings()
    };
    let server = TestServer::start_with_launcher(&fixture, settings);

    let response = start_session(&server, r#"{"task":"tidy the build"}"#);
    assert_eq!(response.status, 201, "body: {}", response.body);

    let runs = fake.runs();
    assert_eq!(runs.len(), 2, "agent then gateway: {runs:?}");
    let (agent, gateway) = (&runs[0], &runs[1]);
    assert!(
        gateway.has_arg("LIMES_API_BASE=http://magpie.limes.svc.cluster.local:8080/v1"),
        "the gateway is pointed at the configured endpoint: {:?}",
        gateway.args
    );
    assert!(
        gateway.has_arg("LIMES_API_STYLE=anthropic"),
        "the gateway is told the configured wire style: {:?}",
        gateway.args
    );

    // The agent gets the proxy switch and its loopback base, and nothing of the override.
    assert!(agent.has_arg("LIMES_LLM_PROXY=1"), "{:?}", agent.args);
    assert_eq!(
        agent
            .args
            .iter()
            .filter(|arg| arg.starts_with("LIMES_API_BASE="))
            .count(),
        1,
        "the agent has exactly one API base, its loopback gateway: {:?}",
        agent.args
    );
    assert!(
        agent.has_arg("LIMES_API_BASE=http://127.0.0.1:18990/v1"),
        "{:?}",
        agent.args
    );
    assert!(
        !agent.args.iter().any(|arg| arg.contains("LIMES_API_STYLE")),
        "the wire style is the gateway's upstream contract, not the agent's: {:?}",
        agent.args
    );
    assert!(
        !agent.args.iter().any(|arg| arg.contains("magpie")),
        "a model command must not learn where the gateway forwards to: {:?}",
        agent.args
    );
}

/// Unset launcher API settings are absent, not empty values: the gateway image's own default
/// applies, and the console invents no endpoint or style.
#[test]
fn an_unset_api_override_leaves_the_local_gateway_to_its_image_default() {
    let fixture = Fixture::new("launcher-api-default-local");
    let fake = FakePodman::install(&fixture);
    fake.write_key();
    assert_eq!(fake.settings().api_base, None);
    assert_eq!(fake.settings().api_style, None);
    let server = TestServer::start_with_launcher(&fixture, fake.settings());

    let response = start_session(&server, r#"{"task":"tidy the build"}"#);
    assert_eq!(response.status, 201, "body: {}", response.body);
    let runs = fake.runs();
    let gateway = &runs[1];
    assert!(
        !gateway
            .args
            .iter()
            .any(|arg| arg.contains("LIMES_API_BASE") || arg.contains("LIMES_API_STYLE")),
        "unset means the gateway image decides: {:?}",
        gateway.args
    );
    // The agent still has its loopback base: it is not part of the override.
    assert!(runs[0].has_arg("LIMES_API_BASE=http://127.0.0.1:18990/v1"));
}

// =========================================================================================
// K8sLauncher: one Pod per session through a fake `kubectl`
// =========================================================================================
//
// The backend runs `kubectl` as a child process, so the fake is a shell script on
// `LIMES_LAUNCHER_CMD`: it records every argv, every stdin and whether the gateway key was
// in its own environment, then answers `create`, `get` and `delete` from marker files. No
// cluster is needed to prove the manifest shape, the key's single home, the label rule or the
// phase mapping.

/// One recorded `kubectl` invocation.
#[derive(Debug, Clone)]
struct KubectlCall {
    number: usize,
    args: Vec<String>,
    /// Whether the fake `kubectl` saw the gateway key in its own environment. It must never.
    key_in_env: bool,
}

impl KubectlCall {
    fn subcommand(&self) -> &str {
        self.args
            .iter()
            .find(|arg| matches!(arg.as_str(), "create" | "get" | "delete"))
            .map(String::as_str)
            .unwrap_or("")
    }

    fn has_arg(&self, arg: &str) -> bool {
        self.args.iter().any(|value| value == arg)
    }
}

/// A fake `kubectl` that records calls + stdin and answers deterministically.
struct FakeKubectl {
    command: PathBuf,
    state: PathBuf,
    log: PathBuf,
    key_file: PathBuf,
}

impl FakeKubectl {
    fn install(fixture: &Fixture) -> Self {
        let root = fixture.home().join("fake-kubectl");
        let bin = root.join("bin");
        let state = root.join("state");
        std::fs::create_dir_all(&bin).expect("create fake kubectl bin");
        std::fs::create_dir_all(&state).expect("create fake kubectl state");
        let log = root.join("invocations.log");
        let command = bin.join("kubectl");
        let key_file = fixture.home().join("provider.key");

        // Braces are doubled for `format!`; `{log}`/`{state}` are the only placeholders.
        let script = format!(
            r#"#!/bin/sh
state='{state}'
log='{log}'
n=0
if [ -f "$state/count" ]; then n=$(cat "$state/count"); fi
n=$((n + 1))
printf '%s\n' "$n" > "$state/count"
{{
  printf 'INVOCATION %s\n' "$n"
  for arg in "$@"; do printf 'ARG %s\n' "$arg"; done
  if [ -n "${{LIMES_API_KEY+x}}" ]; then printf 'ENV key=present\n'; else printf 'ENV key=absent\n'; fi
  printf 'END\n'
}} >> "$log"
cat > "$state/stdin.$n"
sub=
for arg in "$@"; do
  case "$arg" in create|get|delete) sub=$arg; break ;; esac
done
case "$sub" in
  create)
    if [ -f "$state/create-fails" ]; then
      printf 'error: error validating "STDIN": the Pod is invalid\n' >&2
      exit 1
    fi
    printf 'pod/limes-created\n'
    exit 0 ;;
  get)
    if [ -f "$state/get-fails" ]; then
      printf 'Error from server (Forbidden): pods is forbidden\n' >&2
      exit 1
    fi
    is_events=0
    for arg in "$@"; do
      case "$arg" in events) is_events=1 ;; esac
    done
    if [ "$is_events" = 1 ]; then
      if [ -f "$state/events-fails" ]; then
        printf 'Error from server (Forbidden): events is forbidden\n' >&2
        exit 1
      fi
      if [ -f "$state/events.json" ]; then cat "$state/events.json"; exit 0; fi
      printf '{{"items":[]}}\n'
      exit 0
    fi
    if [ -f "$state/pod.json" ]; then cat "$state/pod.json"; exit 0; fi
    printf 'Error from server (NotFound): pods "limes-x" not found\n' >&2
    exit 1 ;;
  delete)
    if [ -f "$state/delete-fails" ]; then
      printf 'Error from server (Forbidden): pods is forbidden\n' >&2
      exit 1
    fi
    printf 'pod deleted\n'
    exit 0 ;;
  *) exit 0 ;;
esac
"#,
            state = state.display(),
            log = log.display(),
        );
        std::fs::write(&command, script).expect("write the fake kubectl script");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&command, std::fs::Permissions::from_mode(0o755))
                .expect("make the fake kubectl executable");
        }
        Self {
            command,
            state,
            log,
            key_file,
        }
    }

    fn write_key(&self) -> &'static str {
        std::fs::write(&self.key_file, format!("{KEY}\n")).expect("write the fake key file");
        KEY
    }

    /// Settings for a `k8s` launcher that inlines the key file.
    fn settings(&self) -> LauncherSettings {
        LauncherSettings {
            backend: LauncherBackend::K8s,
            command: self.command.display().to_string(),
            image: "limes:test".to_string(),
            provider_key_file: Some(self.key_file.clone()),
            namespace: Some("limes".to_string()),
            ..LauncherSettings::default()
        }
    }

    /// Settings for a `k8s` launcher whose session record and ledger live on claims, so they
    /// outlive the Pod instead of vanishing with an `emptyDir`.
    fn durable_settings(&self, state_pvc: &str, audit_pvc: &str) -> LauncherSettings {
        LauncherSettings {
            state_pvc: Some(state_pvc.to_string()),
            audit_pvc: Some(audit_pvc.to_string()),
            ..self.settings()
        }
    }

    /// Settings for a `k8s` launcher that references an existing Secret instead.
    fn secret_settings(&self, secret: &str) -> LauncherSettings {
        LauncherSettings {
            key_secret: Some(secret.to_string()),
            ..self.settings()
        }
    }

    fn launcher(&self, fixture: &Fixture) -> K8sLauncher {
        K8sLauncher::new(self.settings(), fixture.home().to_path_buf())
            .expect("a valid fake kubectl configuration")
    }

    fn calls(&self) -> Vec<KubectlCall> {
        let Ok(text) = std::fs::read_to_string(&self.log) else {
            return Vec::new();
        };
        let mut calls = Vec::new();
        let mut current: Option<KubectlCall> = None;
        for line in text.lines() {
            if let Some(number) = line.strip_prefix("INVOCATION ") {
                current = Some(KubectlCall {
                    number: number.parse().expect("an invocation number"),
                    args: Vec::new(),
                    key_in_env: false,
                });
            } else if line == "END" {
                if let Some(call) = current.take() {
                    calls.push(call);
                }
            } else if let Some(call) = current.as_mut() {
                if let Some(arg) = line.strip_prefix("ARG ") {
                    call.args.push(arg.to_string());
                } else if line == "ENV key=present" {
                    call.key_in_env = true;
                }
            }
        }
        calls
    }

    fn calls_with(&self, subcommand: &str) -> Vec<KubectlCall> {
        self.calls()
            .into_iter()
            .filter(|call| call.subcommand() == subcommand)
            .collect()
    }

    /// The bytes `kubectl` read on stdin for invocation `number`.
    fn stdin(&self, number: usize) -> String {
        std::fs::read_to_string(self.state.join(format!("stdin.{number}"))).unwrap_or_default()
    }

    /// The Pod manifest the single `create` call received.
    fn manifest(&self) -> Value {
        let creates = self.calls_with("create");
        assert_eq!(creates.len(), 1, "exactly one create: {:?}", self.calls());
        serde_json::from_str(&self.stdin(creates[0].number)).unwrap_or_else(|error| {
            panic!(
                "the create stdin must be JSON ({error}): {}",
                self.stdin(creates[0].number)
            )
        })
    }

    fn write_pod(&self, session: &str, phase: &str, exit: Option<i32>, managed: bool) {
        let name = pod_name(session).expect("a valid pod name");
        let labels = if managed {
            json!({
                APP_NAME_LABEL: "limes",
                MANAGED_BY_LABEL: "console",
                SESSION_LABEL: session_label_value(session).expect("a label value"),
            })
        } else {
            // Some other controller's Pod: same app, no ownership labels.
            json!({ "app": "somebody-else" })
        };
        let mut status = json!({ "phase": phase });
        if let Some(code) = exit {
            status["containerStatuses"] = json!([{
                "name": "agent",
                "state": { "terminated": { "exitCode": code } },
            }]);
        }
        let pod = json!({
            "apiVersion": "v1",
            "kind": "Pod",
            "metadata": { "name": name, "labels": labels },
            "status": status,
        });
        std::fs::write(self.state.join("pod.json"), pod.to_string()).expect("write the fake Pod");
    }

    fn clear_pod(&self) {
        let _ = std::fs::remove_file(self.state.join("pod.json"));
    }

    /// Replace the Pod object wholesale, for status/container-state cases `write_pod`'s
    /// phase + single-exit-code shorthand cannot express.
    fn write_pod_json(&self, pod: &Value) {
        std::fs::write(self.state.join("pod.json"), pod.to_string()).expect("write the fake Pod");
    }

    /// Answer `kubectl get events -o json` with this event list.
    fn write_events(&self, events: &Value) {
        std::fs::write(self.state.join("events.json"), events.to_string())
            .expect("write the fake events");
    }

    fn set_flag(&self, name: &str) {
        std::fs::write(self.state.join(name), "").expect("write a marker");
    }

    fn clear_flag(&self, name: &str) {
        let _ = std::fs::remove_file(self.state.join(name));
    }
}

// --- manifest helpers ---------------------------------------------------------------------

/// The containers array of a Pod manifest.
fn pod_containers(manifest: &Value) -> &Vec<Value> {
    manifest["spec"]["containers"]
        .as_array()
        .expect("the Pod has a containers array")
}

fn container<'a>(manifest: &'a Value, name: &str) -> &'a Value {
    pod_containers(manifest)
        .iter()
        .find(|container| container["name"].as_str() == Some(name))
        .unwrap_or_else(|| panic!("no {name} container in {manifest}"))
}

fn env_entry<'a>(container: &'a Value, name: &str) -> Option<&'a Value> {
    container["env"]
        .as_array()?
        .iter()
        .find(|entry| entry["name"].as_str() == Some(name))
}

fn env_value(container: &Value, name: &str) -> Option<String> {
    env_entry(container, name)
        .and_then(|entry| entry["value"].as_str())
        .map(str::to_string)
}

fn volume_names(manifest: &Value) -> Vec<String> {
    manifest["spec"]["volumes"]
        .as_array()
        .expect("volumes")
        .iter()
        .map(|volume| volume["name"].as_str().unwrap_or("").to_string())
        .collect()
}

/// DNS-1123 label: lowercase alphanumerics and `-`, alphanumeric ends, at most 63 chars.
fn is_dns1123_label(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 63
        && value.starts_with(|c: char| c.is_ascii_alphanumeric())
        && value.ends_with(|c: char| c.is_ascii_alphanumeric())
        && value
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
}

/// A `Config` built from a variable table, for the startup tests.
fn config_from(vars: &[(&str, &str)]) -> limes_console::config::Config {
    let owned: Vec<(String, String)> = vars
        .iter()
        .map(|(name, value)| ((*name).to_string(), (*value).to_string()))
        .collect();
    Config::from_source(
        move |name| {
            owned
                .iter()
                .find(|(key, _)| key == name)
                .map(|(_, value)| value.clone())
        },
        None,
    )
    .expect("the test configuration is valid")
}

fn assert_container_hardened(container: &Value) {
    let security = &container["securityContext"];
    assert_eq!(
        security["allowPrivilegeEscalation"],
        json!(false),
        "{container}"
    );
    assert_eq!(
        security["readOnlyRootFilesystem"],
        json!(true),
        "{container}"
    );
    assert_eq!(security["runAsNonRoot"], json!(true), "{container}");
    assert_eq!(security["runAsUser"], json!(1000), "{container}");
    assert_eq!(
        security["capabilities"]["drop"],
        json!(["ALL"]),
        "{container}"
    );
    assert_eq!(
        security["seccompProfile"]["type"],
        json!("RuntimeDefault"),
        "{container}"
    );
}

/// A Pod object carrying this console's three ownership labels, for diagnostic tests.
fn managed_pod(session: &str, status: Value) -> Value {
    let name = pod_name(session).expect("a valid pod name");
    json!({
        "apiVersion": "v1",
        "kind": "Pod",
        "metadata": {
            "name": name,
            "labels": {
                APP_NAME_LABEL: "limes",
                MANAGED_BY_LABEL: "console",
                SESSION_LABEL: session_label_value(session).expect("a label value"),
            },
        },
        "status": status,
    })
}

/// A managed Pod with a `spec` attached, to prove diagnostics never copy env/secret refs.
fn managed_pod_with_spec(session: &str, status: Value, spec: Value) -> Value {
    let mut pod = managed_pod(session, status);
    pod["spec"] = spec;
    pod
}

/// A header-mode request as `user`, to exercise ownership on the launch-only list/detail paths.
fn as_user(
    addr: std::net::SocketAddr,
    method: &str,
    path: &str,
    user: &str,
) -> common::HttpResponse {
    request_with_headers(
        addr,
        method,
        path,
        None,
        None,
        &[("X-Forwarded-User", user)],
    )
}

fn post_as_user(
    addr: std::net::SocketAddr,
    path: &str,
    user: &str,
    body: &str,
) -> common::HttpResponse {
    request_with_headers(
        addr,
        "POST",
        path,
        None,
        Some(body),
        &[("X-Forwarded-User", user)],
    )
}

/// A header-mode server over the fake kubectl, for ownership-filtering tests.
fn header_k8s_server(fixture: &Fixture, fake: &FakeKubectl) -> TestServer {
    let mut config = base_config(fixture);
    config.auth = AuthSettings::header_mode("X-Forwarded-User");
    config.launcher = fake.settings();
    TestServer::start_with_config(fixture, config)
}

// --- tests --------------------------------------------------------------------------------

#[test]
fn k8s_start_creates_one_pod_and_the_key_is_only_in_the_gateway() {
    let fixture = Fixture::new("k8s-start");
    let fake = FakeKubectl::install(&fixture);
    let key = fake.write_key();
    let server = TestServer::start_with_launcher(&fixture, fake.settings());

    let response = start_session(&server, r#"{"task":"tidy the build","model":"test-model"}"#);
    assert_eq!(response.status, 201, "body: {}", response.body);
    let id = session_id(&response);
    validate_session_id(&id).unwrap_or_else(|error| panic!("{id:?} is invalid: {error}"));
    assert_eq!(response.json()["backend"], json!(BACKEND_K8S));

    let pod = pod_name(&id).expect("a valid Pod name");
    assert_eq!(containers(&response), vec![pod.clone()]);
    assert!(pod.starts_with("limes-"), "{pod}");
    assert!(is_dns1123_label(&pod), "{pod:?} must be a DNS-1123 label");

    // One `kubectl create -f -`, with the manifest on stdin only.
    let creates = fake.calls_with("create");
    assert_eq!(creates.len(), 1, "one create: {:?}", fake.calls());
    assert!(creates[0].has_arg("-f"), "{:?}", creates[0].args);
    assert!(creates[0].has_arg("-"), "{:?}", creates[0].args);
    assert_eq!(
        &creates[0].args[..2],
        &["--namespace".to_string(), "limes".to_string()],
        "the configured namespace prefixes every kubectl call: {:?}",
        creates[0].args
    );

    let manifest = fake.manifest();
    assert_eq!(manifest["apiVersion"], json!("v1"));
    assert_eq!(manifest["kind"], json!("Pod"));
    assert_eq!(manifest["metadata"]["name"], json!(pod));
    assert_eq!(
        manifest["metadata"]["labels"][APP_NAME_LABEL],
        json!("limes")
    );
    assert_eq!(
        manifest["metadata"]["labels"][MANAGED_BY_LABEL],
        json!("console")
    );
    assert_eq!(
        manifest["metadata"]["labels"][SESSION_LABEL],
        json!(session_label_value(&id).unwrap())
    );

    // Pod shape: one-shot, shared network namespace, no process namespace, no API token.
    let spec = &manifest["spec"];
    assert_eq!(spec["restartPolicy"], json!("Never"));
    assert_eq!(spec["shareProcessNamespace"], json!(false));
    assert_eq!(spec["automountServiceAccountToken"], json!(false));
    assert_eq!(spec["securityContext"]["runAsNonRoot"], json!(true));
    assert_eq!(spec["securityContext"]["runAsUser"], json!(1000));
    assert_eq!(spec["securityContext"]["fsGroup"], json!(1000));
    assert_eq!(
        spec["securityContext"]["seccompProfile"]["type"],
        json!("RuntimeDefault")
    );
    assert_eq!(pod_containers(&manifest).len(), 2, "agent + gateway");

    // The agent container: the image entrypoint, no key, its own resources.
    let agent = container(&manifest, "agent");
    assert_eq!(agent["image"], json!("limes:test"));
    assert_eq!(agent["imagePullPolicy"], json!("IfNotPresent"));
    assert_eq!(
        agent["command"],
        json!([AGENT_ENTRYPOINT, "run", "--session", id, "tidy the build"]),
        "the agent command starts at the trusted image entrypoint and keeps the runtime argv"
    );
    assert_eq!(
        agent["command"][0].as_str(),
        Some(AGENT_ENTRYPOINT),
        "the entrypoint is what runs: the raw `limes` binary bypasses the done-file handshake"
    );
    assert!(
        agent["command"]
            .as_array()
            .expect("a command array")
            .iter()
            .all(|arg| arg.as_str() != Some("limes")),
        "the command is not the raw binary: {agent}"
    );
    // The handshake the entrypoint implements: the agent writes this file when the session
    // ends, the gateway (below) watches the same path and exits with it.
    assert_eq!(
        env_value(agent, "LIMES_DONE_FILE").as_deref(),
        Some("/session/agent.done")
    );
    assert_eq!(agent["env"][0]["name"], json!("LIMES_LLM_PROXY"));
    assert_eq!(env_value(agent, "LIMES_HOME").as_deref(), Some("/state"));
    assert_eq!(env_value(agent, "LIMES_WORKDIR").as_deref(), Some("/work"));
    // The same two properties the local backend now has: the workspace is a read-only seed
    // and the person's side is read-only, so a Pod session cannot destroy the tree or speak
    // in a person's voice.
    assert_eq!(
        env_value(agent, "LIMES_EPHEMERAL").as_deref(),
        Some("1"),
        "the session must work on a copy"
    );
    assert_eq!(
        env_value(agent, "LIMES_HUMAN_DIR").as_deref(),
        Some("/human"),
        "the host must read the human channel from the read-only mount"
    );
    let agent_mounts = agent["volumeMounts"].as_array().expect("mounts");
    let mount = |name: &str| {
        agent_mounts
            .iter()
            .find(|mount| mount["name"] == json!(name))
            .unwrap_or_else(|| panic!("no {name} mount: {agent_mounts:?}"))
    };
    assert_eq!(
        mount("workspace")["readOnly"],
        json!(true),
        "the workspace is a seed, never a writable mount of the real tree"
    );
    assert_eq!(
        mount("human")["readOnly"],
        json!(true),
        "nothing inside the Pod may write the human's side"
    );
    assert!(
        mount("human").get("subPath").is_none(),
        "without a shared claim the human mount has no subPath: {:?}",
        mount("human")
    );
    let human_volume = manifest["spec"]["volumes"]
        .as_array()
        .expect("volumes")
        .iter()
        .find(|volume| volume["name"] == json!("human"))
        .expect("a human volume");
    assert_eq!(
        human_volume["emptyDir"],
        json!({}),
        "without a human claim the channel stays a private emptyDir: {human_volume}"
    );
    assert_eq!(
        env_value(agent, "LIMES_MODEL").as_deref(),
        Some("test-model")
    );
    assert_eq!(
        env_value(agent, "LIMES_API_BASE").as_deref(),
        Some("http://127.0.0.1:18990/v1")
    );
    assert!(
        env_entry(agent, "LIMES_API_KEY").is_none(),
        "the agent container must have no key variable: {agent}"
    );
    assert!(
        !agent.to_string().contains(key),
        "the key's value must not appear anywhere in the agent container"
    );
    assert_eq!(agent["resources"]["requests"]["cpu"], json!("250m"));
    assert_eq!(agent["resources"]["limits"]["memory"], json!("2Gi"));
    assert_container_hardened(agent);

    // The gateway container: the same image, the key, and nothing of the agent's mounts.
    let gateway = container(&manifest, GATEWAY_CONTAINER);
    assert_eq!(gateway["image"], json!("limes:test"));
    assert_eq!(
        gateway["command"],
        json!(["/usr/local/bin/limes-llm-gateway"])
    );
    assert_eq!(
        env_value(gateway, "LIMES_API_KEY").as_deref(),
        Some(key),
        "the gateway is the key's only home in the Pod"
    );
    assert!(env_entry(gateway, "LIMES_API_KEY").unwrap()["valueFrom"].is_null());
    assert_eq!(
        env_value(gateway, "LIMES_GATEWAY_LISTEN").as_deref(),
        Some("127.0.0.1:18990")
    );
    // No `LIMES_LAUNCHER_API_BASE` / `_STYLE` configured: the gateway has neither variable, so
    // the image's own default applies. The console invents no endpoint. The agent has only its
    // loopback base and never receives a style at all.
    assert!(
        env_entry(gateway, "LIMES_API_BASE").is_none(),
        "unset means absent, not an invented URL: {gateway}"
    );
    assert!(
        env_entry(gateway, "LIMES_API_STYLE").is_none(),
        "unset means absent, not an invented style: {gateway}"
    );
    assert!(
        env_entry(agent, "LIMES_API_STYLE").is_none(),
        "the agent never receives the gateway's wire style: {agent}"
    );
    assert_eq!(
        env_value(gateway, "LIMES_GATEWAY_EXIT_FILE").as_deref(),
        Some("/session/agent.done")
    );
    assert_eq!(
        env_value(gateway, "LIMES_AUDIT_FILE").as_deref(),
        Some("/audit/usage.jsonl")
    );
    assert_container_hardened(gateway);

    // Volumes: workspace and state are separate, and skills/mcp are read-only mounts.
    let volumes = volume_names(&manifest);
    for name in [
        "workspace",
        "state",
        "tmp",
        "session",
        "audit",
        "skills",
        "mcp",
    ] {
        assert!(
            volumes.contains(&name.to_string()),
            "no {name} volume: {volumes:?}"
        );
    }
    let agent_mounts = agent["volumeMounts"].as_array().unwrap();
    assert!(agent_mounts
        .iter()
        .any(|mount| mount["name"] == json!("state") && mount["mountPath"] == json!("/state")));
    assert!(agent_mounts
        .iter()
        .any(|mount| mount["name"] == json!("workspace") && mount["mountPath"] == json!("/work")));
    assert!(agent_mounts
        .iter()
        .any(|mount| mount["name"] == json!("skills") && mount["readOnly"] == json!(true)));
    assert!(agent_mounts
        .iter()
        .any(|mount| mount["name"] == json!("mcp") && mount["readOnly"] == json!(true)));
    // The key's container never mounts the workspace or the state volume.
    let gateway_mount_names: Vec<&str> = gateway["volumeMounts"]
        .as_array()
        .unwrap()
        .iter()
        .map(|mount| mount["name"].as_str().unwrap_or(""))
        .collect();
    assert!(
        !gateway_mount_names.contains(&"workspace"),
        "{gateway_mount_names:?}"
    );
    assert!(
        !gateway_mount_names.contains(&"state"),
        "{gateway_mount_names:?}"
    );

    // The key never reaches a command line or kubectl's environment.
    for call in fake.calls() {
        assert!(
            !call.args.iter().any(|arg| arg.contains(key)),
            "the key must never be in kubectl's argv: {call:?}"
        );
        assert!(
            !call.key_in_env,
            "kubectl's environment must not carry the key: {call:?}"
        );
        assert!(
            !fake.stdin(call.number).contains(key) || call.subcommand() == "create",
            "only the create manifest may carry the key: {call:?}"
        );
    }
    // The manifest is on stdin; no other call gets the key.
    for call in fake
        .calls_with("get")
        .iter()
        .chain(fake.calls_with("delete").iter())
    {
        assert!(!fake.stdin(call.number).contains(key), "{call:?}");
    }

    // The launch record shares launches.jsonl with the local backend and names the Pod.
    let record = read_launch(fixture.home(), &id)
        .expect("readable launch record")
        .expect("the launch was recorded");
    assert_eq!(record.backend, BACKEND_K8S);
    assert_eq!(record.task, "tidy the build");
    assert_eq!(record.containers, vec![pod]);
}

/// The same override, on a Pod: the session gateway container gets `LIMES_API_BASE` /
/// `LIMES_API_STYLE`; the agent keeps its loopback base and never receives the style.
#[test]
fn a_configured_api_base_and_style_reach_the_k8s_gateway_only() {
    let fixture = Fixture::new("launcher-api-override-k8s");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let settings = LauncherSettings {
        api_base: Some("http://magpie.limes.svc.cluster.local:8080/v1".to_string()),
        api_style: Some("auto".to_string()),
        ..fake.settings()
    };
    let server = TestServer::start_with_launcher(&fixture, settings);

    let response = start_session(&server, r#"{"task":"tidy the build"}"#);
    assert_eq!(response.status, 201, "body: {}", response.body);

    let manifest = fake.manifest();
    let gateway = container(&manifest, GATEWAY_CONTAINER);
    assert_eq!(
        env_value(gateway, "LIMES_API_BASE").as_deref(),
        Some("http://magpie.limes.svc.cluster.local:8080/v1"),
        "the Pod's gateway gets the configured endpoint: {gateway}"
    );
    assert_eq!(
        env_value(gateway, "LIMES_API_STYLE").as_deref(),
        Some("auto"),
        "the Pod's gateway gets the configured wire style: {gateway}"
    );

    let agent = container(&manifest, "agent");
    assert_eq!(
        env_value(agent, "LIMES_API_BASE").as_deref(),
        Some("http://127.0.0.1:18990/v1"),
        "the agent's API base is its loopback gateway, never the provider endpoint: {agent}"
    );
    assert!(
        env_entry(agent, "LIMES_API_STYLE").is_none(),
        "the wire style belongs to the gateway: {agent}"
    );
    assert!(
        !agent.to_string().contains("magpie"),
        "a model command must not learn where the gateway forwards to: {agent}"
    );
}

/// The record and the ledger must not die with the Pod.
///
/// An `emptyDir` makes "the session is data you can read afterwards" false on Kubernetes, and
/// it makes the ledger — the authoritative record of what a session spent — disappear with the
/// session it describes. A claim is how the operator keeps the promise the single-host
/// deployment keeps for free.
#[test]
fn k8s_volumes_become_claims_when_the_operator_configures_them() {
    let fixture = Fixture::new("k8s-durable");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let server = TestServer::start_with_launcher(
        &fixture,
        fake.durable_settings("session-records", "usage-ledger"),
    );

    let response = start_session(&server, r#"{"task":"keep the record"}"#);
    assert_eq!(response.status, 201, "body: {}", response.body);

    let manifest = fake.manifest();
    let volumes = manifest["spec"]["volumes"].as_array().expect("volumes");
    let volume = |name: &str| {
        volumes
            .iter()
            .find(|volume| volume["name"] == json!(name))
            .unwrap_or_else(|| panic!("no {name} volume: {volumes:?}"))
    };
    assert_eq!(
        volume("state")["persistentVolumeClaim"]["claimName"],
        json!("session-records"),
        "the session record needs a claim, or it dies with the Pod"
    );
    assert_eq!(
        volume("audit")["persistentVolumeClaim"]["claimName"],
        json!("usage-ledger"),
        "the ledger is the spend record; an emptyDir would erase it"
    );
    // The defaults still work for a deployment that does not want to keep anything.
    let plain = Fixture::new("k8s-empty-ok");
    let fake_plain = FakeKubectl::install(&plain);
    fake_plain.write_key();
    let plain_server = TestServer::start_with_launcher(&plain, fake_plain.settings());
    assert_eq!(
        start_session(&plain_server, r#"{"task":"nothing durable"}"#).status,
        201
    );
    let plain_manifest = fake_plain.manifest();
    let plain_state = plain_manifest["spec"]["volumes"]
        .as_array()
        .expect("volumes")
        .iter()
        .find(|volume| volume["name"] == json!("state"))
        .expect("a state volume");
    assert_eq!(
        plain_state["emptyDir"],
        json!({}),
        "without a claim the default is still an emptyDir: {plain_state}"
    );
}

/// The person's words must land where the agent reads them read-only, not in the one
/// directory the model can write.
///
/// This is the property the launcher path used to lose: the host falls back to
/// `<session>/human/inbox.jsonl` (the session directory is writable, because the transcript
/// lives there), so a launched session could speak in a person's voice.
#[test]
fn a_launched_session_has_its_human_channel_outside_the_session_directory() {
    let fixture = Fixture::new("launcher-human");
    let fake = FakePodman::install(&fixture);
    fake.write_key();
    let server = TestServer::start_with_launcher(&fixture, fake.settings());

    let started = start_session(&server, r#"{"task":"listen to a person"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let id = session_id(&started);

    let home = fixture.home();
    let human = home.join("human").join(&id);
    assert!(
        human.is_dir(),
        "the launch must create the human channel: {}",
        human.display()
    );
    assert!(
        home.join("ephemeral").join(&id).is_dir(),
        "the launch must create the workspace copy's directory"
    );

    let response = post_json(
        server.addr,
        &format!("/api/sessions/{id}/messages"),
        Some(TOKEN),
        r#"{"text":"use make -j4"}"#,
    );
    assert_eq!(response.status, 200, "body: {}", response.body);
    let written = std::fs::read_to_string(human.join("inbox.jsonl")).expect("the message");
    assert_eq!(written, "use make -j4\n", "one message is one line");

    // The session directory has no human inbox: the writable directory holds the transcript,
    // and the model must not be able to write the other side of the conversation.
    assert!(
        !fixture
            .session_dir(&id)
            .join("human")
            .join("inbox.jsonl")
            .exists(),
        "the human channel must not live in the model-writable session directory"
    );
}

/// A Pod's human channel and soft stop are inside the Pod, so pretending to reach them on
/// this host would report success and reach nobody.
#[test]
fn k8s_messages_and_stop_are_refused_with_the_reason() {
    let fixture = Fixture::new("k8s-file-channel");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let server = TestServer::start_with_launcher(&fixture, fake.settings());

    let started = start_session(&server, r#"{"task":"run in a Pod"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let id = session_id(&started);

    let response = post_json(
        server.addr,
        &format!("/api/sessions/{id}/messages"),
        Some(TOKEN),
        r#"{"text":"are you there"}"#,
    );
    assert_eq!(response.status, 501, "body: {}", response.body);
    let error = response.json()["error"]
        .as_str()
        .unwrap_or_default()
        .to_string();
    assert!(
        error.contains("Kubernetes")
            && error.contains("no human_claim")
            && error.contains("LIMES_LAUNCHER_HUMAN_PVC"),
        "the refusal must say why there is no reachable channel and name the shared-claim variable: {error}"
    );

    let response = post(
        server.addr,
        &format!("/api/sessions/{id}/stop"),
        Some(TOKEN),
    );
    assert_eq!(response.status, 501, "body: {}", response.body);
    let error = response.json()["error"]
        .as_str()
        .unwrap_or_default()
        .to_string();
    assert!(
        error.contains("DELETE") && error.contains("Kubernetes"),
        "the refusal must point at the operation that works: {error}"
    );
}

#[test]
fn k8s_start_prefers_an_existing_secret_over_inlining_the_key_file() {
    let fixture = Fixture::new("k8s-secret");
    let fake = FakeKubectl::install(&fixture);
    // Both sources configured: the Secret reference must win, and the key must never be read
    // into the manifest.
    let key = fake.write_key();
    let settings = LauncherSettings {
        provider_key_file: Some(fake.key_file.clone()),
        ..fake.secret_settings("limes-credentials")
    };
    let server = TestServer::start_with_launcher(&fixture, settings);

    let response = start_session(&server, r#"{"task":"tidy the build"}"#);
    assert_eq!(response.status, 201, "body: {}", response.body);
    let manifest = fake.manifest();
    let gateway = container(&manifest, GATEWAY_CONTAINER);
    let entry = env_entry(gateway, "LIMES_API_KEY").expect("the gateway names the key");
    assert_eq!(
        entry["valueFrom"]["secretKeyRef"]["name"],
        json!("limes-credentials")
    );
    assert_eq!(
        entry["valueFrom"]["secretKeyRef"]["key"],
        json!(KEY_SECRET_FIELD)
    );
    assert!(
        entry["value"].is_null(),
        "no inline value when a Secret is used"
    );
    assert!(
        !manifest.to_string().contains(key),
        "the console must not read the key file when a Secret is configured"
    );
    // The agent still has no key variable at all.
    assert!(env_entry(container(&manifest, "agent"), "LIMES_API_KEY").is_none());
}

#[tokio::test]
async fn k8s_status_maps_pod_phases_to_the_console_vocabulary() {
    let fixture = Fixture::new("k8s-status");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let launcher = fake.launcher(&fixture);
    let handle = handle_for_backend("status-check", BACKEND_K8S).expect("a k8s handle");

    fake.write_pod("status-check", "Running", None, true);
    assert_eq!(
        launcher.status(&handle).await.unwrap(),
        SessionStatus::Running
    );

    // Pending is accepted, not unknown: the session has not ended, the image may be pulling.
    fake.write_pod("status-check", "Pending", None, true);
    assert_eq!(
        launcher.status(&handle).await.unwrap(),
        SessionStatus::Running
    );

    fake.write_pod("status-check", "Succeeded", Some(0), true);
    assert_eq!(
        launcher.status(&handle).await.unwrap(),
        SessionStatus::Exited { code: 0 }
    );

    fake.write_pod("status-check", "Failed", Some(1), true);
    assert_eq!(
        launcher.status(&handle).await.unwrap(),
        SessionStatus::Exited { code: 1 }
    );

    // A phase without a container status still ends the session; the fallback is 0/1.
    fake.write_pod("status-check", "Succeeded", None, true);
    assert_eq!(
        launcher.status(&handle).await.unwrap(),
        SessionStatus::Exited { code: 0 }
    );
    fake.write_pod("status-check", "Failed", None, true);
    assert_eq!(
        launcher.status(&handle).await.unwrap(),
        SessionStatus::Exited { code: 1 }
    );

    // A phase this console does not understand is Unknown, never a guess.
    fake.write_pod("status-check", "SomethingNew", None, true);
    assert_eq!(
        launcher.status(&handle).await.unwrap(),
        SessionStatus::Unknown
    );

    // A Pod that is gone is Unknown: there is nothing left to report.
    fake.clear_pod();
    assert_eq!(
        launcher.status(&handle).await.unwrap(),
        SessionStatus::Unknown
    );
}

#[tokio::test]
async fn k8s_status_refuses_a_pod_without_the_console_labels() {
    let fixture = Fixture::new("k8s-status-foreign");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let launcher = fake.launcher(&fixture);
    let handle = handle_for_backend("someone-elses", BACKEND_K8S).expect("a k8s handle");

    fake.write_pod("someone-elses", "Running", None, false);
    let error = launcher
        .status(&handle)
        .await
        .expect_err("a Pod without the console's labels is not ours to read")
        .to_string();
    assert!(
        error.contains("labels") || error.contains("another controller"),
        "the refusal must say why: {error}"
    );
}

#[tokio::test]
async fn k8s_stop_deletes_the_pod_after_verifying_labels_and_is_idempotent() {
    let fixture = Fixture::new("k8s-stop");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let launcher = fake.launcher(&fixture);
    let handle = handle_for_backend("stop-check", BACKEND_K8S).expect("a k8s handle");
    let pod = pod_name("stop-check").unwrap();

    fake.write_pod("stop-check", "Running", None, true);
    launcher
        .stop(&handle)
        .await
        .expect("the Pod is ours to stop");

    let gets = fake.calls_with("get");
    let deletes = fake.calls_with("delete");
    assert_eq!(
        gets.len(),
        1,
        "the label check reads the Pod first: {:?}",
        fake.calls()
    );
    assert_eq!(deletes.len(), 1, "{:?}", fake.calls());
    let delete = &deletes[0];
    assert!(delete.has_arg("delete"), "{:?}", delete.args);
    assert!(delete.has_arg("pod"), "{:?}", delete.args);
    assert!(delete.has_arg(&pod), "{:?}", delete.args);
    assert!(delete.has_arg("--grace-period=5"), "{:?}", delete.args);
    assert!(
        gets[0].number < delete.number,
        "labels are verified before the delete: {:?}",
        fake.calls()
    );

    // A Pod already gone is not an error: the caller's outcome already holds.
    fake.clear_pod();
    launcher
        .stop(&handle)
        .await
        .expect("stopping twice is fine");
    assert_eq!(
        fake.calls_with("delete").len(),
        1,
        "no delete for a Pod that does not exist"
    );
}

#[tokio::test]
async fn k8s_stop_refuses_a_pod_without_the_console_labels() {
    let fixture = Fixture::new("k8s-stop-foreign");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let launcher = fake.launcher(&fixture);
    let handle = handle_for_backend("foreign", BACKEND_K8S).expect("a k8s handle");

    fake.write_pod("foreign", "Running", None, false);
    let error = launcher
        .stop(&handle)
        .await
        .expect_err("a Pod another controller owns must not be deleted")
        .to_string();
    assert!(
        error.contains("labels") || error.contains("another controller"),
        "the refusal must say why: {error}"
    );
    assert!(
        fake.calls_with("delete").is_empty(),
        "a refused stop must not delete anything: {:?}",
        fake.calls()
    );
}

#[test]
fn k8s_delete_route_uses_the_recorded_backend_to_stop_the_pod() {
    let fixture = Fixture::new("k8s-delete");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let server = TestServer::start_with_launcher(&fixture, fake.settings());

    let started = start_session(&server, r#"{"task":"tidy the build"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let id = session_id(&started);
    let pod = pod_name(&id).unwrap();
    // The Pod exists in the cluster (the fake answers `get` from this file).
    fake.write_pod(&id, "Running", None, true);

    let response = delete(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN));
    assert_eq!(response.status, 200, "body: {}", response.body);
    assert_eq!(response.json()["backend"], json!(BACKEND_K8S));
    assert_eq!(response.json()["stopped"], json!([pod]));
    let deletes = fake.calls_with("delete");
    assert_eq!(deletes.len(), 1, "{:?}", fake.calls());
    assert!(deletes[0].has_arg(&pod), "{:?}", deletes[0].args);

    // The record survives the stop, as for the local backend.
    assert!(read_launch(fixture.home(), &id).unwrap().is_some());
}

#[test]
fn k8s_launch_failure_writes_no_record() {
    let fixture = Fixture::new("k8s-create-fails");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    fake.set_flag("create-fails");
    let server = TestServer::start_with_launcher(&fixture, fake.settings());

    let response = start_session(&server, r#"{"task":"tidy the build"}"#);
    assert_eq!(response.status, 500, "body: {}", response.body);
    let error = response.json()["error"].as_str().unwrap_or("").to_string();
    assert!(
        error.contains("could not create Pod"),
        "the error must say the create failed: {error}"
    );
    assert!(
        !fixture.home().join(LAUNCHES_FILE).exists(),
        "a failed start must not be recorded as a launch"
    );
    assert_eq!(fake.calls_with("create").len(), 1, "{:?}", fake.calls());
}

#[test]
fn k8s_without_a_kubectl_fails_at_startup_not_at_the_first_launch() {
    let config = config_from(&[
        ("LIMES_CONSOLE_TOKEN", "t"),
        ("LIMES_LAUNCHER", "k8s"),
        ("LIMES_LAUNCHER_CMD", "/nonexistent/kubectl"),
        ("LIMES_PROVIDER_KEY_FILE", "/nonexistent/provider-key"),
    ]);
    let error = match from_config(&config) {
        Ok(_) => panic!("a k8s launcher without kubectl must not be built"),
        Err(error) => error.to_string(),
    };
    assert!(error.contains("kubectl"), "{error}");
    assert!(error.contains("LIMES_LAUNCHER_CMD"), "{error}");

    // `AppState::new` is what the binary calls before binding, so startup fails too.
    assert!(limes_console::AppState::new(config).is_err());

    // And a k8s config with no key source is refused by config parsing already.
    let error = Config::from_source(
        |name| match name {
            "LIMES_CONSOLE_TOKEN" => Some("t".to_string()),
            "LIMES_LAUNCHER" => Some("k8s".to_string()),
            _ => None,
        },
        None,
    )
    .err()
    .expect("a key source is required")
    .to_string();
    assert!(error.contains("LIMES_PROVIDER_KEY_FILE"), "{error}");
    assert!(error.contains("LIMES_LAUNCHER_KEY_SECRET"), "{error}");
}

#[test]
fn k8s_pod_names_and_labels_are_deterministic_dns_1123_names() {
    // The ordinary id keeps its shape: `limes-<session>`.
    assert_eq!(
        pod_name("1796971891-a37583").unwrap(),
        "limes-1796971891-a37583"
    );
    // Ids the API accepts but DNS does not get a stable lowercase/`-` form.
    assert_eq!(pod_name("Nightly_Run 7").unwrap(), "limes-nightly-run-7");
    assert_eq!(
        pod_name("Nightly_Run 7").unwrap(),
        pod_name("Nightly_Run 7").unwrap(),
        "the mapping must be deterministic"
    );
    // A long id is capped at the 63-character DNS limit with a stable hash suffix, so two
    // different long ids cannot share a Pod name by truncation alone.
    let long_a = "a".repeat(128);
    let long_b = format!("{}b", "a".repeat(127));
    let name_a = pod_name(&long_a).unwrap();
    let name_b = pod_name(&long_b).unwrap();
    assert!(is_dns1123_label(&name_a), "{name_a}");
    assert!(is_dns1123_label(&name_b), "{name_b}");
    assert_ne!(name_a, name_b, "different ids need different Pod names");
    assert!(session_label_value(&long_a).unwrap().len() <= 63);
    // Invalid ids are refused before a name is built.
    assert!(pod_name("../escape").is_err());
    assert!(pod_name("").is_err());

    // A handle rebuilt for the k8s backend names exactly the one Pod.
    let handle = handle_for_backend("1796971891-a37583", BACKEND_K8S).unwrap();
    assert_eq!(handle.backend, BACKEND_K8S);
    assert_eq!(handle.containers, vec!["limes-1796971891-a37583"]);
    // A backend this console does not know refuses rather than guessing.
    assert!(handle_for_backend("1796971891-a37583", "nomad").is_err());
}

// --- the launcher-level model endpoint setting --------------------------------------------

/// `LIMES_LAUNCHER_API_STYLE` selects the gateway's wire format, so a bad value is a startup
/// error that names the variable and its three values rather than a session that fails later.
#[test]
fn an_invalid_api_style_is_refused_by_config_at_startup() {
    let error = Config::from_source(
        |name| match name {
            "LIMES_CONSOLE_TOKEN" => Some("t".to_string()),
            "LIMES_LAUNCHER_API_STYLE" => Some("OpenAI".to_string()),
            _ => None,
        },
        None,
    )
    .expect_err("an unknown style must refuse startup")
    .to_string();
    assert!(
        error.contains("LIMES_LAUNCHER_API_STYLE"),
        "the error names the variable: {error}"
    );
    for allowed in ["openai", "anthropic", "auto"] {
        assert!(
            error.contains(allowed),
            "the error lists {allowed}: {error}"
        );
    }
    assert!(
        error.contains("OpenAI"),
        "the error quotes what was configured: {error}"
    );

    // The three documented values are accepted (lower case exactly), and the base is passed
    // through verbatim — trimmed, but not parsed or rewritten.
    for style in ["openai", "anthropic", "auto"] {
        let config = Config::from_source(
            |name| match name {
                "LIMES_CONSOLE_TOKEN" => Some("t".to_string()),
                "LIMES_LAUNCHER_API_BASE" => {
                    Some(" http://magpie.limes.svc.cluster.local:8080/v1 ".to_string())
                }
                "LIMES_LAUNCHER_API_STYLE" => Some(style.to_string()),
                _ => None,
            },
            None,
        )
        .expect("the documented values are valid");
        assert_eq!(config.launcher.api_style.as_deref(), Some(style));
        assert_eq!(
            config.launcher.api_base.as_deref(),
            Some("http://magpie.limes.svc.cluster.local:8080/v1")
        );
    }

    // Unset is absent, not a default invented by the console.
    let config = config_from(&[("LIMES_CONSOLE_TOKEN", "t")]);
    assert_eq!(config.launcher.api_base, None);
    assert_eq!(config.launcher.api_style, None);
}

// =========================================================================================
// Failed-launch visibility, diagnostics and the effective model endpoint
// =========================================================================================

/// A failed launch with no `meta.json` is still a session row, owned by whoever started it.
/// The list keeps the ownership rule: one user's failed Pod is invisible to another, and an
/// unowned launch record stays administrator-only.
#[test]
fn a_failed_k8s_launch_without_meta_is_listed_and_owned() {
    let fixture = Fixture::new("k8s-failed-list");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let server = header_k8s_server(&fixture, &fake);

    let alice_started = post_as_user(
        server.addr,
        "/api/sessions",
        "alice",
        r#"{"task":"alice's build"}"#,
    );
    assert_eq!(alice_started.status, 201, "body: {}", alice_started.body);
    let alice = session_id(&alice_started);
    let bob_started = post_as_user(
        server.addr,
        "/api/sessions",
        "bob",
        r#"{"task":"bob's build"}"#,
    );
    assert_eq!(bob_started.status, 201, "body: {}", bob_started.body);
    let bob = session_id(&bob_started);
    // The fake runtime starts no host, so neither session has a local record yet.
    for id in [&alice, &bob] {
        assert!(
            !fixture.sessions_root().join(id).exists(),
            "{id} must have no session directory before the host writes meta.json"
        );
    }

    // Bob's Pod is still starting: the launcher reports Running.
    fake.write_pod_json(&managed_pod(
        &bob,
        json!({
            "phase": "Running",
            "containerStatuses": [
                {"name": "agent", "state": {"running": {"startedAt": "2026-12-15T06:00:00Z"}}},
                {"name": "gateway", "state": {"running": {"startedAt": "2026-12-15T06:00:00Z"}}}
            ]
        }),
    ));
    let bob_list = as_user(server.addr, "GET", "/api/sessions", "bob");
    assert_eq!(bob_list.status, 200, "body: {}", bob_list.body);
    assert_eq!(
        bob_list.json(),
        json!([{
            "session": bob,
            "status": "launching",
            "turns": 0,
            "cost_usd": 0.0,
            "task": "bob's build",
            "owner": "bob",
        }]),
        "a launch-only row carries the launch record's task/owner and a launcher-derived status"
    );

    // Alice's Pod failed before the host wrote its record. The row says so, and only Alice
    // (plus an administrator) may see it.
    fake.write_pod_json(&managed_pod(
        &alice,
        json!({
            "phase": "Failed",
            "containerStatuses": [
                {"name": "agent", "state": {"terminated": {"exitCode": 1, "reason": "Error"}}},
                {"name": "gateway", "state": {"terminated": {"exitCode": 0, "reason": "Completed"}}}
            ]
        }),
    ));
    let alice_list = as_user(server.addr, "GET", "/api/sessions", "alice");
    assert_eq!(alice_list.status, 200, "body: {}", alice_list.body);
    assert_eq!(
        alice_list.json(),
        json!([{
            "session": alice,
            "status": "failed",
            "turns": 0,
            "cost_usd": 0.0,
            "task": "alice's build",
            "owner": "alice",
        }])
    );
    assert_eq!(
        as_user(server.addr, "GET", "/api/sessions", "bob")
            .json()
            .as_array()
            .expect("a list")
            .iter()
            .filter(|row| row["session"] == json!(alice))
            .count(),
        0,
        "bob's list must not contain alice's launch"
    );
    // Another user's launch-only detail is the same 404 as an unknown id; the owner can read it.
    let hidden = as_user(server.addr, "GET", &format!("/api/sessions/{alice}"), "bob");
    assert_eq!(hidden.status, 404, "body: {}", hidden.body);
    assert_eq!(
        hidden.json()["error"],
        json!(format!("no session with id {alice:?}"))
    );
    let visible = as_user(
        server.addr,
        "GET",
        &format!("/api/sessions/{alice}"),
        "alice",
    );
    assert_eq!(visible.status, 200, "body: {}", visible.body);
    assert_eq!(visible.json()["status"], json!("failed"));
    assert_eq!(visible.json()["diagnostics"]["phase"], json!("Failed"));

    // An unowned launch record (e.g. a CLI/legacy record) stays administrator-only.
    let orphan = "legacy-1a2b3c";
    append_launch(
        fixture.home(),
        &LaunchRecord {
            ts: 1,
            session: orphan.to_string(),
            backend: BACKEND_K8S.to_string(),
            task: "old launch".to_string(),
            containers: vec![pod_name(orphan).expect("a pod name")],
            owner: None,
            model_endpoint: None,
            human_claim: None,
            stopped_at: None,
        },
    )
    .expect("append the unowned launch record");
    let bob_rows = as_user(server.addr, "GET", "/api/sessions", "bob").json();
    assert!(
        !bob_rows
            .as_array()
            .expect("rows")
            .iter()
            .any(|row| row["session"] == json!(orphan)),
        "an unowned launch record is not visible to a regular user: {bob_rows}"
    );
    drop(server);

    // In token mode the one identity is an administrator and sees every row, with owner null
    // where the record has none.
    let admin = TestServer::start_with_launcher(&fixture, fake.settings());
    let admin_rows = get(admin.addr, "/api/sessions", Some(TOKEN)).json();
    let admin_rows = admin_rows.as_array().expect("rows");
    let row = |id: &str| {
        admin_rows
            .iter()
            .find(|row| row["session"] == json!(id))
            .unwrap_or_else(|| panic!("admin list is missing {id}: {admin_rows:?}"))
            .clone()
    };
    assert_eq!(row(&alice)["owner"], json!("alice"));
    assert_eq!(row(&bob)["owner"], json!("bob"));
    assert_eq!(row(orphan)["owner"], json!(null));
}

/// `session_detail` for a failed Pod returns the kubelet/API-server evidence (phase, both
/// containers' state/reason/exit code/message and a bounded event list), the endpoint recorded
/// at launch, and never the Pod's spec/env, a Secret reference or the provider key.
#[test]
fn a_failed_k8s_launch_detail_carries_kubelet_evidence_and_no_secret() {
    let fixture = Fixture::new("k8s-failed-detail");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let api_base = "http://magpie.limes.svc.cluster.local:8080/v1";
    let settings = LauncherSettings {
        api_base: Some(api_base.to_string()),
        api_style: Some("openai".to_string()),
        ..fake.settings()
    };
    let server = TestServer::start_with_launcher(&fixture, settings);
    let started = start_session(&server, r#"{"task":"tidy the build"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let id = session_id(&started);
    assert!(
        !fixture.sessions_root().join(&id).exists(),
        "the k8s launcher writes no local session directory"
    );

    // A Pod spec that contains the provider key and a Secret reference: none of it may be
    // copied into diagnostics.
    let spec = json!({
        "containers": [
            {"name": "agent", "image": "limes:test"},
            {
                "name": "gateway",
                "image": "limes:test",
                "env": [
                    {"name": "LIMES_API_KEY", "value": KEY},
                    {"name": "LIMES_API_KEY_FROM", "valueFrom": {
                        "secretKeyRef": {"name": "limes-credentials", "key": KEY_SECRET_FIELD}
                    }}
                ]
            }
        ]
    });
    let status = json!({
        "phase": "Failed",
        "containerStatuses": [
            {
                "name": "agent",
                "state": {"terminated": {
                    "exitCode": 1,
                    "reason": "Error",
                    "message": "agent command failed"
                }}
            },
            {
                "name": "gateway",
                "state": {"waiting": {
                    "reason": "CrashLoopBackOff",
                    "message": "back-off restarting failed container"
                }}
            }
        ]
    });
    fake.write_pod_json(&managed_pod_with_spec(&id, status, spec));

    let pod = pod_name(&id).expect("a pod name");
    let mut events = Vec::new();
    for index in 0..DIAGNOSTIC_EVENTS_LIMIT + 2 {
        events.push(json!({
            "type": "Warning",
            "reason": format!("Reason{index}"),
            "message": format!("event message {index}"),
            "lastTimestamp": format!("2026-12-15T06:{:02}:00Z", index),
            "involvedObject": {"kind": "Pod", "name": pod},
        }));
    }
    events.push(json!({
        "type": "Warning",
        "reason": "Other",
        "message": "an unrelated Pod's event",
        "lastTimestamp": "2026-12-15T06:59:00Z",
        "involvedObject": {"kind": "Pod", "name": "limes-other"},
    }));
    fake.write_events(&json!({"items": events}));

    let response = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN));
    assert_eq!(response.status, 200, "body: {}", response.body);
    let detail = response.json();
    assert_eq!(detail["session"], json!(id));
    assert_eq!(detail["task"], json!("tidy the build"));
    assert_eq!(detail["status"], json!("failed"));
    assert_eq!(detail["turns"], json!(0));
    assert_eq!(detail["in_tokens"], json!(0));
    assert_eq!(detail["out_tokens"], json!(0));
    assert_eq!(detail["summary"], json!(null));
    assert_eq!(
        detail["model_endpoint"],
        json!({"api_base": api_base, "api_style": "openai"}),
        "the endpoint recorded at launch is reported for a console-launched session"
    );

    let diagnostics = &detail["diagnostics"];
    assert_eq!(diagnostics["phase"], json!("Failed"));
    assert_eq!(diagnostics["exit_code"], json!(null));
    let containers = diagnostics["containers"].as_array().expect("containers");
    assert_eq!(containers.len(), 2, "agent and gateway: {containers:?}");
    let agent = containers
        .iter()
        .find(|container| container["name"] == json!("agent"))
        .expect("agent container");
    assert_eq!(agent["state"], json!("terminated"));
    assert_eq!(agent["reason"], json!("Error"));
    assert_eq!(agent["exit_code"], json!(1));
    assert_eq!(agent["message"], json!("agent command failed"));
    let gateway = containers
        .iter()
        .find(|container| container["name"] == json!("gateway"))
        .expect("gateway container");
    assert_eq!(gateway["state"], json!("waiting"));
    assert_eq!(gateway["reason"], json!("CrashLoopBackOff"));
    assert_eq!(gateway["exit_code"], json!(null));
    assert_eq!(
        gateway["message"],
        json!("back-off restarting failed container")
    );

    let events = diagnostics["events"].as_array().expect("events");
    assert_eq!(
        events.len(),
        DIAGNOSTIC_EVENTS_LIMIT,
        "the event list is bounded to the newest {DIAGNOSTIC_EVENTS_LIMIT}"
    );
    assert_eq!(events.first().unwrap()["reason"], json!("Reason2"));
    assert_eq!(
        events.last().unwrap()["reason"],
        json!(format!("Reason{}", DIAGNOSTIC_EVENTS_LIMIT + 1))
    );
    assert!(events.iter().all(|event| event["type"] == json!("Warning")));
    assert!(events.iter().all(|event| event["reason"] != json!("Other")));

    // No Pod spec/env, Secret reference or provider key in the response.
    assert!(!response.body.contains(KEY), "the provider key leaked");
    assert!(
        !response.body.contains("LIMES_API_KEY"),
        "an env entry leaked"
    );
    assert!(
        !response.body.contains("secretKeyRef"),
        "a Secret reference leaked"
    );
    assert!(!response.body.contains("\"spec\""), "the Pod spec leaked");
    assert!(
        !response.body.contains("limes:test"),
        "the Pod image leaked"
    );
    assert!(
        !response.body.contains("an unrelated Pod's event"),
        "another Pod's event leaked"
    );

    // The events query is scoped to the Pod and bounded in time; no kubectl call carries a key.
    let events_calls: Vec<KubectlCall> = fake
        .calls_with("get")
        .into_iter()
        .filter(|call| call.has_arg("events"))
        .collect();
    assert_eq!(
        events_calls.len(),
        1,
        "one events query: {:?}",
        fake.calls()
    );
    assert!(
        events_calls[0].has_arg(&format!(
            "--field-selector=involvedObject.kind=Pod,involvedObject.name={pod}"
        )),
        "the events query must be scoped to the Pod: {:?}",
        events_calls[0].args
    );
    assert!(
        events_calls[0]
            .args
            .iter()
            .any(|arg| arg.starts_with("--request-timeout=")),
        "the events query must carry a request timeout: {:?}",
        events_calls[0].args
    );
    assert!(!events_calls[0].key_in_env);
    assert!(events_calls[0].args.iter().all(|arg| !arg.contains(KEY)));
}

/// Best-effort diagnostics: a missing Pod, a failing `kubectl` or a Pod without this console's
/// labels yields no diagnostics and no 500; an events-query failure keeps the Pod/container
/// evidence rather than failing the request.
#[test]
fn missing_failing_or_foreign_kubectl_yields_no_diagnostics_and_no_500() {
    let fixture = Fixture::new("k8s-diagnostics-best-effort");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let server = TestServer::start_with_launcher(&fixture, fake.settings());
    let started = start_session(&server, r#"{"task":"tidy the build"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let id = session_id(&started);

    // No Pod object: detail is still 200, with no diagnostics; the list row says unknown.
    let response = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN));
    assert_eq!(response.status, 200, "body: {}", response.body);
    assert!(
        response.json().get("diagnostics").is_none(),
        "a missing Pod yields no diagnostics: {}",
        response.body
    );
    let list = get(server.addr, "/api/sessions", Some(TOKEN));
    assert_eq!(list.status, 200, "body: {}", list.body);
    assert_eq!(list.json()[0]["status"], json!("unknown"));

    // kubectl answers Forbidden: still 200 and no diagnostics.
    fake.set_flag("get-fails");
    let response = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN));
    assert_eq!(response.status, 200, "body: {}", response.body);
    assert!(
        response.json().get("diagnostics").is_none(),
        "a failing kubectl yields no diagnostics: {}",
        response.body
    );
    let list = get(server.addr, "/api/sessions", Some(TOKEN));
    assert_eq!(list.status, 200, "body: {}", list.body);
    assert_eq!(list.json()[0]["session"], json!(id));
    fake.clear_flag("get-fails");

    // A Pod without the console's three labels is never trusted, even if it says "Failed".
    fake.write_pod(&id, "Failed", Some(1), false);
    let response = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN));
    assert_eq!(response.status, 200, "body: {}", response.body);
    assert!(
        response.json().get("diagnostics").is_none(),
        "a foreign Pod yields no diagnostics: {}",
        response.body
    );

    // The Pod read succeeds but the events query fails: keep the phase/container evidence.
    fake.write_pod_json(&managed_pod(
        &id,
        json!({
            "phase": "Failed",
            "containerStatuses": [
                {"name": "agent", "state": {"terminated": {"exitCode": 1, "reason": "Error"}}}
            ]
        }),
    ));
    fake.set_flag("events-fails");
    let response = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN));
    assert_eq!(response.status, 200, "body: {}", response.body);
    let detail = response.json();
    assert_eq!(detail["diagnostics"]["phase"], json!("Failed"));
    assert_eq!(
        detail["diagnostics"]["containers"][0]["reason"],
        json!("Error")
    );
    assert_eq!(detail["diagnostics"]["events"], json!([]));
}

/// The endpoint is recorded per launch: a later configuration change must not rewrite what an
/// older session was started with, and a record without the new field still lists/details.
#[test]
fn a_launch_records_the_model_endpoint_and_a_later_config_change_does_not_rewrite_it() {
    let fixture = Fixture::new("k8s-endpoint-record");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let first_launcher = LauncherSettings {
        api_base: Some("http://first.example:8080/v1".to_string()),
        api_style: Some("anthropic".to_string()),
        ..fake.settings()
    };
    let server = TestServer::start_with_launcher(&fixture, first_launcher);
    let started = start_session(&server, r#"{"task":"first task"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let first_id = session_id(&started);

    let record = read_launch(fixture.home(), &first_id)
        .expect("readable launch record")
        .expect("the launch was recorded");
    assert_eq!(
        record.model_endpoint,
        Some(ModelEndpoint {
            api_base: Some("http://first.example:8080/v1".to_string()),
            api_style: Some("anthropic".to_string()),
        })
    );
    let raw = std::fs::read_to_string(fixture.home().join(LAUNCHES_FILE)).expect("launches");
    assert!(
        raw.contains(
            "\"model_endpoint\":{\"api_base\":\"http://first.example:8080/v1\",\"api_style\":\"anthropic\"}"
        ),
        "the record carries the endpoint at launch: {raw}"
    );
    assert!(
        !raw.contains(KEY),
        "the launch record must not carry the key: {raw}"
    );
    let first_detail = get(
        server.addr,
        &format!("/api/sessions/{first_id}"),
        Some(TOKEN),
    );
    assert_eq!(first_detail.status, 200, "body: {}", first_detail.body);
    assert_eq!(
        first_detail.json()["model_endpoint"],
        json!({"api_base": "http://first.example:8080/v1", "api_style": "anthropic"})
    );
    drop(server);

    // A console configured differently still reports the endpoint recorded for the old launch.
    let second_launcher = LauncherSettings {
        api_base: Some("http://second.example:8080/v1".to_string()),
        api_style: Some("openai".to_string()),
        ..fake.settings()
    };
    let server = TestServer::start_with_launcher(&fixture, second_launcher);
    let old_detail = get(
        server.addr,
        &format!("/api/sessions/{first_id}"),
        Some(TOKEN),
    );
    assert_eq!(old_detail.status, 200, "body: {}", old_detail.body);
    assert_eq!(
        old_detail.json()["model_endpoint"],
        json!({"api_base": "http://first.example:8080/v1", "api_style": "anthropic"}),
        "a config change must not misreport an older session"
    );
    assert!(
        old_detail.json().get("diagnostics").is_none(),
        "no Pod is present, so there is no diagnostics claim"
    );

    let started = start_session(&server, r#"{"task":"second task"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let second_id = session_id(&started);
    let record = read_launch(fixture.home(), &second_id)
        .expect("readable launch record")
        .expect("the second launch was recorded");
    assert_eq!(
        record.model_endpoint,
        Some(ModelEndpoint {
            api_base: Some("http://second.example:8080/v1".to_string()),
            api_style: Some("openai".to_string()),
        })
    );
}

/// A launch record written before `model_endpoint` existed still deserializes, lists and details;
/// the API omits the endpoint rather than inventing today's configuration.
#[test]
fn a_legacy_launch_record_without_an_endpoint_still_lists_and_details() {
    let fixture = Fixture::new("k8s-legacy-record");
    let fake = FakeKubectl::install(&fixture);
    let server = TestServer::start_with_launcher(&fixture, fake.settings());
    let id = "legacy-1a2b3c";
    append_launch(
        fixture.home(),
        &LaunchRecord {
            ts: 100,
            session: id.to_string(),
            backend: BACKEND_K8S.to_string(),
            task: "an old launch".to_string(),
            containers: vec![pod_name(id).expect("a pod name")],
            owner: Some("alice".to_string()),
            model_endpoint: None,
            human_claim: None,
            stopped_at: None,
        },
    )
    .expect("append a legacy-shaped record");

    let rows = get(server.addr, "/api/sessions", Some(TOKEN)).json();
    assert_eq!(rows[0]["session"], json!(id));
    assert_eq!(rows[0]["task"], json!("an old launch"));
    assert_eq!(rows[0]["status"], json!("unknown"));
    let detail = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN));
    assert_eq!(detail.status, 200, "body: {}", detail.body);
    assert_eq!(detail.json()["task"], json!("an old launch"));
    assert_eq!(detail.json()["owner"], json!("alice"));
    assert!(
        detail.json().get("model_endpoint").is_none(),
        "an old record has no recorded endpoint to report: {}",
        detail.body
    );
    assert!(detail.json().get("diagnostics").is_none());
}

/// A launched session that does have `meta.json` still uses the meta for its counters/task,
/// reports its launch-record endpoint, and adds the same failure diagnostics from the Pod.
#[test]
fn a_launched_session_with_meta_keeps_meta_and_still_exposes_endpoint_and_diagnostics() {
    let fixture = Fixture::new("k8s-meta-diagnostics");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let settings = LauncherSettings {
        api_base: Some("http://magpie.limes.svc.cluster.local:8080/v1".to_string()),
        api_style: Some("anthropic".to_string()),
        ..fake.settings()
    };
    let server = TestServer::start_with_launcher(&fixture, settings);
    let started = start_session(&server, r#"{"task":"launch record task"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let id = session_id(&started);

    // The host wrote its record (a different task, as a resumed/edited record may have).
    fixture.write_session(
        &id,
        &format!(
            r#"{{"session":"{id}","task":"meta task","turns":2,"in_tokens":11,"out_tokens":5,"cached_tokens":1,"cost_usd":0.01,"status":"failed","started":"epoch:200","finished":"epoch:300","summary":"lock at meta"}}"#
        ),
    );
    fake.write_pod_json(&managed_pod(
        &id,
        json!({
            "phase": "Failed",
            "containerStatuses": [
                {"name": "agent", "state": {"terminated": {"exitCode": 2, "reason": "Error"}}},
                {"name": "gateway", "state": {"terminated": {"exitCode": 0, "reason": "Completed"}}}
            ]
        }),
    ));
    fake.write_events(&json!({"items": [
        {"type": "Warning", "reason": "Failed", "message": "agent failed",
         "involvedObject": {"kind": "Pod", "name": pod_name(&id).unwrap()}}
    ]}));

    let detail = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN));
    assert_eq!(detail.status, 200, "body: {}", detail.body);
    let detail = detail.json();
    assert_eq!(
        detail["task"],
        json!("meta task"),
        "meta.json wins over the launch record"
    );
    assert_eq!(detail["turns"], json!(2));
    assert_eq!(detail["in_tokens"], json!(11));
    assert_eq!(detail["out_tokens"], json!(5));
    assert_eq!(detail["cost_usd"], json!(0.01));
    assert_eq!(detail["summary"], json!("lock at meta"));
    assert_eq!(detail["started"], json!("epoch:200"));
    assert_eq!(detail["finished"], json!("epoch:300"));
    assert_eq!(
        detail["model_endpoint"],
        json!({"api_base": "http://magpie.limes.svc.cluster.local:8080/v1", "api_style": "anthropic"})
    );
    assert_eq!(detail["diagnostics"]["phase"], json!("Failed"));
    assert_eq!(
        detail["diagnostics"]["containers"][0]["exit_code"],
        json!(2)
    );
    assert_eq!(
        detail["diagnostics"]["events"][0]["message"],
        json!("agent failed")
    );

    // The list still has one row for the session, using meta's fields and the record's owner.
    let rows = get(server.addr, "/api/sessions", Some(TOKEN)).json();
    let matching: Vec<&Value> = rows
        .as_array()
        .expect("rows")
        .iter()
        .filter(|row| row["session"] == json!(id))
        .collect();
    assert_eq!(matching.len(), 1, "meta session is not duplicated: {rows}");
    assert_eq!(matching[0]["task"], json!("meta task"));
    assert_eq!(matching[0]["status"], json!("failed"));
    assert_eq!(matching[0]["owner"], json!("operator"));
}

// =========================================================================================
// Capability contract, the shared Kubernetes human channel and stop markers
// =========================================================================================

/// A Pod launched with `LIMES_LAUNCHER_HUMAN_PVC` mounts the shared claim read-only at the
/// session's subPath; the console and the Pod then share one inbox, so messages are allowed
/// and land in `<home>/human/<id>/inbox.jsonl`.
#[test]
fn k8s_human_pvc_mounts_the_shared_claim_and_messages_reach_the_inbox() {
    let fixture = Fixture::new("k8s-human-pvc");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let settings = LauncherSettings {
        human_pvc: Some("limes-human".to_string()),
        ..fake.settings()
    };
    let server = TestServer::start_with_launcher(&fixture, settings);

    let started = start_session(&server, r#"{"task":"talk to me"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let id = session_id(&started);

    let manifest = fake.manifest();
    let human_volume = manifest["spec"]["volumes"]
        .as_array()
        .expect("volumes")
        .iter()
        .find(|volume| volume["name"] == json!("human"))
        .expect("a human volume");
    assert_eq!(
        human_volume["persistentVolumeClaim"]["claimName"],
        json!("limes-human"),
        "the human volume is the shared claim: {human_volume}"
    );
    assert!(
        human_volume.get("emptyDir").is_none(),
        "a claim replaces emptyDir: {human_volume}"
    );
    let agent = container(&manifest, "agent");
    let human_mount = agent["volumeMounts"]
        .as_array()
        .expect("mounts")
        .iter()
        .find(|mount| mount["name"] == json!("human"))
        .expect("a human mount");
    assert_eq!(human_mount["mountPath"], json!("/human"));
    assert_eq!(
        human_mount["readOnly"],
        json!(true),
        "the agent may only read a person's messages: {human_mount}"
    );
    assert_eq!(
        human_mount["subPath"],
        json!(id),
        "each Pod sees only its own session's human subdirectory: {human_mount}"
    );
    let gateway_mounts = container(&manifest, GATEWAY_CONTAINER)["volumeMounts"]
        .as_array()
        .expect("gateway mounts");
    assert!(
        !gateway_mounts
            .iter()
            .any(|mount| mount["name"] == json!("human")),
        "the gateway never needs the human channel: {gateway_mounts:?}"
    );

    let human_dir = fixture.home().join("human").join(&id);
    assert!(
        human_dir.is_dir(),
        "the launcher creates the subPath directory before the Pod: {}",
        human_dir.display()
    );
    let record = read_launch(fixture.home(), &id)
        .expect("readable launch record")
        .expect("the launch was recorded");
    assert_eq!(record.human_claim.as_deref(), Some("limes-human"));
    assert_eq!(record.stopped_at, None);

    let detail = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN)).json();
    assert_eq!(detail["backend"], json!(BACKEND_K8S));
    assert_eq!(
        detail["capabilities"],
        json!({
            "send_message": true,
            "stop_command": false,
            "stop_session": true,
        })
    );

    let response = post_json(
        server.addr,
        &format!("/api/sessions/{id}/messages"),
        Some(TOKEN),
        r#"{"text":"hello Pod"}"#,
    );
    assert_eq!(response.status, 200, "body: {}", response.body);
    assert_eq!(response.json(), json!({ "ok": true }));
    assert_eq!(
        std::fs::read_to_string(human_dir.join("inbox.jsonl")).expect("the shared inbox"),
        "hello Pod\n",
        "the message is written to the directory the Pod mounts as its /human subPath"
    );
}

/// The Pod's `/human` subPath must exist before `kubectl create` runs; if the launcher cannot
/// create `<home>/human/<session>`, the launch fails clearly and creates nothing.
#[test]
fn k8s_human_claim_launch_fails_clearly_when_the_subpath_cannot_be_created() {
    let fixture = Fixture::new("k8s-human-subpath-fails");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    // A file where the human root directory must be makes create_dir_all fail.
    std::fs::write(fixture.home().join("human"), "not a directory").expect("block the human root");
    let server = TestServer::start_with_launcher(
        &fixture,
        LauncherSettings {
            human_pvc: Some("limes-human".to_string()),
            ..fake.settings()
        },
    );

    let response = start_session(&server, r#"{"task":"cannot mount"}"#);
    assert_eq!(response.status, 500, "body: {}", response.body);
    let error = response.json()["error"].as_str().unwrap_or("").to_string();
    assert!(
        error.contains("human channel directory") && error.contains("LIMES_LAUNCHER_HUMAN_PVC"),
        "the launch failure names what could not be created and why it matters: {error}"
    );
    assert!(
        fake.calls_with("create").is_empty(),
        "no Pod is created for a missing subPath: {:?}",
        fake.calls()
    );
    assert!(
        !fixture.home().join(LAUNCHES_FILE).exists(),
        "a failed human-channel setup writes no launch record"
    );
}

/// A Kubernetes message needs a launch record whose `human_claim` equals this console's
/// current `LIMES_LAUNCHER_HUMAN_PVC`; mismatch, old records and stopped sessions refuse.
#[test]
fn k8s_messages_require_a_matching_human_claim_and_refuse_old_or_stopped_sessions() {
    let fixture = Fixture::new("k8s-human-claim-rules");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let settings = LauncherSettings {
        human_pvc: Some("claim-a".to_string()),
        ..fake.settings()
    };
    let server = TestServer::start_with_launcher(&fixture, settings);
    let started = start_session(&server, r#"{"task":"talk to me"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let id = session_id(&started);

    // The Pod was launched with claim-a; this console's claim is claim-b.
    let other = TestServer::start_with_launcher(
        &fixture,
        LauncherSettings {
            human_pvc: Some("claim-b".to_string()),
            ..fake.settings()
        },
    );
    let detail = get(other.addr, &format!("/api/sessions/{id}"), Some(TOKEN)).json();
    assert_eq!(
        detail["capabilities"],
        json!({
            "send_message": false,
            "stop_command": false,
            "stop_session": true,
        }),
        "a mismatched claim disables messaging but not stopping: {detail}"
    );
    let response = post_json(
        other.addr,
        &format!("/api/sessions/{id}/messages"),
        Some(TOKEN),
        r#"{"text":"wrong claim"}"#,
    );
    assert_eq!(response.status, 501, "body: {}", response.body);
    let error = response.json()["error"].as_str().unwrap_or("").to_string();
    assert!(
        error.contains("LIMES_LAUNCHER_HUMAN_PVC")
            && error.contains("claim-a")
            && error.contains("claim-b"),
        "the refusal names the variable and both claims: {error}"
    );

    // The console has no shared claim configured at all.
    let unconfigured = TestServer::start_with_launcher(&fixture, fake.settings());
    let response = post_json(
        unconfigured.addr,
        &format!("/api/sessions/{id}/messages"),
        Some(TOKEN),
        r#"{"text":"no claim"}"#,
    );
    assert_eq!(response.status, 501, "body: {}", response.body);
    let error = response.json()["error"].as_str().unwrap_or("").to_string();
    assert!(
        error.contains("LIMES_LAUNCHER_HUMAN_PVC") && error.contains("unset"),
        "the refusal names the variable and says it is unset: {error}"
    );

    // An old record written before `human_claim` existed still deserializes, has no claim,
    // and refuses messaging even with a configured claim.
    let legacy = "legacy-k8s";
    let legacy_line = format!(
        r#"{{"ts":1,"session":"{legacy}","backend":"k8s","task":"old Pod launch","containers":["{}"]}}"#,
        pod_name(legacy).expect("a pod name")
    );
    let mut text = std::fs::read_to_string(fixture.home().join(LAUNCHES_FILE)).unwrap_or_default();
    text.push_str(&legacy_line);
    text.push('\n');
    std::fs::write(fixture.home().join(LAUNCHES_FILE), text).expect("append the legacy record");

    let detail = get(server.addr, &format!("/api/sessions/{legacy}"), Some(TOKEN)).json();
    assert_eq!(detail["backend"], json!(BACKEND_K8S));
    assert_eq!(detail["capabilities"]["send_message"], json!(false));
    let response = post_json(
        server.addr,
        &format!("/api/sessions/{legacy}/messages"),
        Some(TOKEN),
        r#"{"text":"old Pod"}"#,
    );
    assert_eq!(response.status, 501, "body: {}", response.body);
    let error = response.json()["error"].as_str().unwrap_or("").to_string();
    assert!(
        error.contains("LIMES_LAUNCHER_HUMAN_PVC") && error.contains("human_claim"),
        "the refusal names the missing launch claim: {error}"
    );

    // A stopped session is a conflict naming the stop, even when its claim matches.
    let response = delete(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN));
    assert_eq!(response.status, 200, "body: {}", response.body);
    let response = post_json(
        server.addr,
        &format!("/api/sessions/{id}/messages"),
        Some(TOKEN),
        r#"{"text":"after stop"}"#,
    );
    assert_eq!(response.status, 409, "body: {}", response.body);
    let error = response.json()["error"].as_str().unwrap_or("").to_string();
    assert!(
        error.contains("stopped"),
        "the conflict explains the session is stopped: {error}"
    );
    let detail = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN)).json();
    assert_eq!(
        detail["capabilities"],
        json!({
            "send_message": false,
            "stop_command": false,
            "stop_session": false,
        }),
        "a stopped launch disables both actions: {detail}"
    );
    assert!(
        !fixture
            .home()
            .join("human")
            .join(&id)
            .join("inbox.jsonl")
            .exists(),
        "no refused message was written"
    );
    assert!(
        !fixture.home().join("human").join(legacy).exists(),
        "an old Pod record creates no human channel"
    );
}

/// A launch record with a matching `human_claim` writes into the shared directory even if the
/// directory is absent on this host; `send_human` must not fall back into the model-writable
/// session directory.
#[test]
fn k8s_human_claim_message_prepares_the_shared_directory() {
    let fixture = Fixture::new("k8s-human-claim-dir");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let id = "seeded-k8s";
    append_launch(
        fixture.home(),
        &LaunchRecord {
            ts: 1,
            session: id.to_string(),
            backend: BACKEND_K8S.to_string(),
            task: "seeded launch".to_string(),
            containers: vec![pod_name(id).expect("a pod name")],
            owner: Some("operator".to_string()),
            model_endpoint: None,
            human_claim: Some("limes-human".to_string()),
            stopped_at: None,
        },
    )
    .expect("append the seeded launch record");
    let server = TestServer::start_with_launcher(
        &fixture,
        LauncherSettings {
            human_pvc: Some("limes-human".to_string()),
            ..fake.settings()
        },
    );

    assert!(
        !fixture.home().join("human").join(id).exists(),
        "the fixture creates no human directory"
    );
    let response = post_json(
        server.addr,
        &format!("/api/sessions/{id}/messages"),
        Some(TOKEN),
        r#"{"text":"seeded hello"}"#,
    );
    assert_eq!(response.status, 200, "body: {}", response.body);
    assert_eq!(
        std::fs::read_to_string(fixture.home().join("human").join(id).join("inbox.jsonl"))
            .expect("the shared inbox"),
        "seeded hello\n"
    );
    assert!(
        !fixture
            .sessions_root()
            .join(id)
            .join("human")
            .join("inbox.jsonl")
            .exists(),
        "the message must not fall back into the session directory"
    );
}

/// A successful DELETE appends a stop-marked copy of the newest launch record; a launch-only
/// row/detail then reports `stopped`, and `stop_session` is false.
#[test]
fn a_stop_marker_makes_launch_only_list_and_detail_stopped() {
    let fixture = Fixture::new("k8s-stop-marker");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let server = TestServer::start_with_launcher(&fixture, fake.settings());
    let started = start_session(&server, r#"{"task":"stop me"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let id = session_id(&started);

    let before = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN)).json();
    assert_eq!(
        before["capabilities"]["stop_session"],
        json!(true),
        "a live launch can be stopped: {before}"
    );
    let response = delete(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN));
    assert_eq!(response.status, 200, "body: {}", response.body);

    let record = read_launch(fixture.home(), &id)
        .expect("readable launch record")
        .expect("the record survives the stop");
    assert!(
        record.stopped_at.is_some(),
        "the newest line is the stop marker"
    );
    assert_eq!(record.backend, BACKEND_K8S);
    let latest = limes_console::launcher::read_launches(fixture.home())
        .unwrap()
        .remove(&id)
        .expect("the stopped record");
    assert_eq!(latest, record, "read_launches returns the newest line");
    let text = std::fs::read_to_string(fixture.home().join(LAUNCHES_FILE)).unwrap();
    assert_eq!(
        text.lines().count(),
        2,
        "append-only: launch + stop marker: {text}"
    );

    let rows = get(server.addr, "/api/sessions", Some(TOKEN)).json();
    let row = rows
        .as_array()
        .expect("rows")
        .iter()
        .find(|row| row["session"] == json!(id))
        .expect("the stopped launch-only row");
    assert_eq!(row["status"], json!("stopped"));

    let detail = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN)).json();
    assert_eq!(detail["status"], json!("stopped"));
    assert_eq!(detail["running"], json!(false));
    assert_eq!(detail["backend"], json!(BACKEND_K8S));
    assert_eq!(
        detail["capabilities"],
        json!({
            "send_message": false,
            "stop_command": false,
            "stop_session": false,
        })
    );
}

/// A stop marker never rewrites a terminal status the host already recorded in `meta.json`.
#[test]
fn a_stop_marker_never_overwrites_terminal_meta_status() {
    let fixture = Fixture::new("k8s-stop-terminal-meta");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let server = TestServer::start_with_launcher(&fixture, fake.settings());
    let started = start_session(&server, r#"{"task":"done soon"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let done_id = session_id(&started);
    let started = start_session(&server, r#"{"task":"failed soon"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let failed_id = session_id(&started);

    for (id, status) in [(&done_id, "done"), (&failed_id, "failed")] {
        fixture.write(
            id,
            "meta.json",
            &format!(
                r#"{{"session":"{id}","task":"terminal","turns":1,"cost_usd":0.0,"status":"{status}","started":"epoch:200"}}"#
            ),
        );
    }
    for id in [&done_id, &failed_id] {
        let response = delete(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN));
        assert_eq!(response.status, 200, "body: {}", response.body);
        assert!(read_launch(fixture.home(), id)
            .unwrap()
            .unwrap()
            .stopped_at
            .is_some());
    }

    let rows = get(server.addr, "/api/sessions", Some(TOKEN)).json();
    let row = |id: &str| {
        rows.as_array()
            .expect("rows")
            .iter()
            .find(|row| row["session"] == json!(id))
            .unwrap_or_else(|| panic!("no row for {id}: {rows}"))
            .clone()
    };
    assert_eq!(row(&done_id)["status"], json!("done"));
    assert_eq!(row(&failed_id)["status"], json!("failed"));
    let done = get(
        server.addr,
        &format!("/api/sessions/{done_id}"),
        Some(TOKEN),
    )
    .json();
    assert_eq!(done["status"], json!("done"));
    assert_eq!(done["capabilities"]["stop_session"], json!(false));
    let failed = get(
        server.addr,
        &format!("/api/sessions/{failed_id}"),
        Some(TOKEN),
    )
    .json();
    assert_eq!(failed["status"], json!("failed"));
}

/// Capabilities for CLI and local sessions: the file channel stays messagable, soft stop is
/// only offered for a non-Kubernetes session whose lock is actually held and whose local
/// directory exists, and DELETE is offered only for an unserialized launch this console can stop.
#[cfg(unix)]
#[test]
fn capabilities_cover_cli_and_local_sessions() {
    let fixture = Fixture::new("capabilities-local-cli");
    let fake = FakePodman::install(&fixture);
    fake.write_key();
    fixture.write_session("cli-session", "");
    let server = TestServer::start_with_launcher(&fixture, fake.settings());

    // A CLI session has no launch record: file messaging works, stopping does not.
    let cli = get(server.addr, "/api/sessions/cli-session", Some(TOKEN)).json();
    assert_eq!(cli["backend"], json!(null));
    assert_eq!(
        cli["status"],
        json!("stopped"),
        "stale meta running is derived stopped"
    );
    assert_eq!(
        cli["capabilities"],
        json!({
            "send_message": true,
            "stop_command": false,
            "stop_session": false,
        })
    );

    let started = start_session(&server, r#"{"task":"local session"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let id = session_id(&started);
    let detail = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN)).json();
    assert_eq!(detail["backend"], json!("local"));
    assert_eq!(
        detail["capabilities"],
        json!({
            "send_message": true,
            "stop_command": false,
            "stop_session": true,
        }),
        "without a held lock there is no command to soft-stop: {detail}"
    );

    // While the host holds the lock, the local session's command can be soft-stopped.
    {
        let _lock = common::hold_session_lock(&fixture.session_dir(&id));
        let detail = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN)).json();
        assert_eq!(detail["running"], json!(true));
        assert_eq!(
            detail["capabilities"],
            json!({
                "send_message": true,
                "stop_command": true,
                "stop_session": true,
            }),
            "a held lock and local directory enable soft stop: {detail}"
        );
    }
    let detail = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN)).json();
    assert_eq!(detail["capabilities"]["stop_command"], json!(false));

    // The local file channel still accepts a message.
    let response = post_json(
        server.addr,
        &format!("/api/sessions/{id}/messages"),
        Some(TOKEN),
        r#"{"text":"local hello"}"#,
    );
    assert_eq!(response.status, 200, "body: {}", response.body);
    assert_eq!(
        std::fs::read_to_string(fixture.home().join("human").join(&id).join("inbox.jsonl"))
            .expect("the local human channel"),
        "local hello\n"
    );

    // After DELETE the stop marker removes stop_session but keeps the file channel.
    let response = delete(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN));
    assert_eq!(response.status, 200, "body: {}", response.body);
    let detail = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN)).json();
    assert_eq!(
        detail["capabilities"],
        json!({
            "send_message": true,
            "stop_command": false,
            "stop_session": false,
        })
    );
}

/// K8s never offers soft stop, even if a session directory and lock happen to exist locally.
#[cfg(unix)]
#[test]
fn k8s_soft_stop_is_never_a_capability() {
    let fixture = Fixture::new("capabilities-k8s-stop-command");
    let fake = FakeKubectl::install(&fixture);
    fake.write_key();
    let server = TestServer::start_with_launcher(&fixture, fake.settings());
    let started = start_session(&server, r#"{"task":"pod session"}"#);
    assert_eq!(started.status, 201, "body: {}", started.body);
    let id = session_id(&started);
    let _lock = common::hold_session_lock(&fixture.session_dir(&id));
    let detail = get(server.addr, &format!("/api/sessions/{id}"), Some(TOKEN)).json();
    assert_eq!(detail["running"], json!(true));
    assert_eq!(detail["backend"], json!(BACKEND_K8S));
    assert_eq!(
        detail["capabilities"]["stop_command"],
        json!(false),
        "a Pod's host process is unreachable even with a local lock: {detail}"
    );
    assert_eq!(detail["capabilities"]["stop_session"], json!(true));
}
