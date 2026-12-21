//! Black-box tests for `limes-toolhost serve --tools-dir` (ADR 0033 §7) plus the
//! unchanged legacy manifest-serving path. Each test spawns the real binary over
//! loopback HTTP; no DB, compiler, key or console is involved.

use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

const BIN: &str = env!("CARGO_BIN_EXE_limes-toolhost");

// ---------------------------------------------------------------------------
// Temp dirs and artifact fixtures
// ---------------------------------------------------------------------------

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(tag: &str) -> Self {
        static COUNTER: AtomicU64 = AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "limes-toolhost-{tag}-{}-{}",
            std::process::id(),
            COUNTER.fetch_add(1, Ordering::SeqCst)
        ));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).unwrap();
        Self { path }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn sha256(bytes: &[u8]) -> String {
    limes_tool_contract::sha256_bytes(bytes)
}

fn tool_manifest(name: &str, entry: &str, wasm_sha256: &str) -> Value {
    json!({
        "schemaVersion": 1,
        "name": name,
        "version": "0.1.0",
        "description": format!("{name} test tool"),
        "entry": entry,
        "runtime": "moonrun-v1",
        "inputSchema": {"type": "object"},
        "permissions": {},
        "sourceSha256": "0".repeat(64),
        "wasmSha256": wasm_sha256,
    })
}

fn write_manifest(root: &Path, dir: &str, manifest: &Value) -> PathBuf {
    let tool_dir = root.join(dir);
    fs::create_dir_all(&tool_dir).unwrap();
    let path = tool_dir.join("tool.manifest.json");
    fs::write(&path, serde_json::to_vec_pretty(manifest).unwrap()).unwrap();
    path
}

/// Write `<root>/<dir>/tool.wasm` and a matching `tool.manifest.json` declaring `name`.
fn write_tool(root: &Path, dir: &str, name: &str, wasm: &[u8]) -> PathBuf {
    let tool_dir = root.join(dir);
    fs::create_dir_all(&tool_dir).unwrap();
    fs::write(tool_dir.join("tool.wasm"), wasm).unwrap();
    let manifest = tool_manifest(name, "tool.wasm", &sha256(wasm));
    write_manifest(root, dir, &manifest)
}

/// A fake `moonrun` for execution tests: prints the artifact's Wasm bytes followed by the
/// JSON input on stdin, so a test can tell which artifact ran and what it received. When
/// `counter` is given it appends one line per execution, proving replays do not re-run.
#[cfg(unix)]
fn fake_moonrun(dir: &Path, counter: Option<&Path>) -> PathBuf {
    use std::os::unix::fs::PermissionsExt;
    let path = dir.join("fake-moonrun.sh");
    let mut script = String::from("#!/bin/sh\nfor last do :; done\n");
    if let Some(counter) = counter {
        script.push_str(&format!("printf 'x\\n' >> \"{}\"\n", counter.display()));
    }
    script.push_str("cat \"$last\"\ncat\n");
    fs::write(&path, script).unwrap();
    fs::set_permissions(&path, fs::Permissions::from_mode(0o755)).unwrap();
    path
}

// ---------------------------------------------------------------------------
// Server process and HTTP helpers
// ---------------------------------------------------------------------------

struct Server {
    child: Child,
    addr: String,
    lines: Arc<Mutex<Vec<String>>>,
    reader: Option<JoinHandle<()>>,
}

impl Server {
    fn start(args: &[&str], envs: &[(&str, &Path)]) -> Self {
        let mut command = Command::new(BIN);
        command
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped());
        for (key, value) in envs {
            command.env(key, value);
        }
        let mut child = command.spawn().expect("spawn limes-toolhost");
        let stderr = child.stderr.take().expect("stderr pipe");
        let lines = Arc::new(Mutex::new(Vec::new()));
        let read_lines = lines.clone();
        let (tx, rx) = mpsc::channel::<String>();
        let reader = thread::spawn(move || {
            for line in BufReader::new(stderr).lines().map_while(Result::ok) {
                read_lines.lock().unwrap().push(line.clone());
                let _ = tx.send(line);
            }
        });
        let deadline = Instant::now() + Duration::from_secs(15);
        let mut addr = None;
        loop {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                break;
            }
            match rx.recv_timeout(remaining) {
                Ok(line) => {
                    if let Some(found) = listening_addr(&line) {
                        addr = Some(found);
                        break;
                    }
                }
                Err(_) => break,
            }
        }
        let Some(addr) = addr else {
            let _ = child.kill();
            let _ = child.wait();
            let _ = reader.join();
            panic!(
                "toolhost did not report a listening address; stderr:\n{}",
                lines.lock().unwrap().join("\n")
            );
        };
        Self {
            child,
            addr,
            lines,
            reader: Some(reader),
        }
    }

    fn addr(&self) -> &str {
        &self.addr
    }

    fn stderr_text(&self) -> String {
        self.lines.lock().unwrap().join("\n")
    }

    fn wait_for_stderr(&self, needle: &str) -> String {
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let text = self.stderr_text();
            if text.contains(needle) || Instant::now() >= deadline {
                return text;
            }
            thread::sleep(Duration::from_millis(10));
        }
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(reader) = self.reader.take() {
            let _ = reader.join();
        }
    }
}

fn listening_addr(line: &str) -> Option<String> {
    let (_, rest) = line.split_once("listening on http://")?;
    Some(rest.split('/').next().unwrap_or(rest).to_string())
}

fn http_request(addr: &str, method: &str, path: &str, body: Option<&str>) -> (u16, String) {
    let mut stream = TcpStream::connect(addr).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(15)))
        .unwrap();
    stream
        .set_write_timeout(Some(Duration::from_secs(15)))
        .unwrap();
    let payload = body.unwrap_or("");
    write!(
        stream,
        "{method} {path} HTTP/1.1\r\nHost: {addr}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{payload}",
        payload.len()
    )
    .unwrap();
    stream.flush().unwrap();
    let mut response = String::new();
    stream.read_to_string(&mut response).unwrap();
    let (head, body) = response.split_once("\r\n\r\n").unwrap_or((&response, ""));
    let status = head
        .lines()
        .next()
        .unwrap()
        .split_whitespace()
        .nth(1)
        .unwrap()
        .parse::<u16>()
        .unwrap();
    (status, body.to_string())
}

fn post_json(addr: &str, path: &str, request: &Value) -> (u16, Value) {
    let (status, body) = http_request(addr, "POST", path, Some(&request.to_string()));
    let parsed = serde_json::from_str(&body)
        .unwrap_or_else(|error| panic!("bad JSON response {status} {body}: {error}"));
    (status, parsed)
}

fn rpc(addr: &str, path: &str, method: &str, params: Value) -> Value {
    let (status, response) = post_json(
        addr,
        path,
        &json!({"jsonrpc": "2.0", "id": 7, "method": method, "params": params}),
    );
    assert_eq!(
        status, 200,
        "RPC {method} on {path} returned HTTP {status}: {response}"
    );
    response
}

fn tool_names(list_response: &Value) -> Vec<String> {
    list_response["result"]["tools"]
        .as_array()
        .unwrap_or_else(|| panic!("tools/list has no tools array: {list_response}"))
        .iter()
        .map(|tool| tool["name"].as_str().unwrap().to_string())
        .collect()
}

fn call_text(response: &Value) -> String {
    response["result"]["content"][0]["text"]
        .as_str()
        .unwrap_or_else(|| panic!("tools/call has no result text: {response}"))
        .to_string()
}

fn call(addr: &str, path: &str, name: &str, arguments: Value) -> Value {
    rpc(
        addr,
        path,
        "tools/call",
        json!({"name": name, "arguments": arguments}),
    )
}

fn temp_env<'a>(state: &'a Path, moonrun: &'a Path) -> Vec<(&'static str, &'a Path)> {
    vec![("LIMES_TOOLHOST_STATE", state), ("LIMES_MOONRUN", moonrun)]
}

fn run_cli(args: &[&str]) -> Output {
    Command::new(BIN)
        .args(args)
        .stdin(Stdio::null())
        .output()
        .expect("run limes-toolhost")
}

// ---------------------------------------------------------------------------
// Tests: CLI usage
// ---------------------------------------------------------------------------

#[test]
fn serve_usage_errors_name_the_choice() {
    let tmp = TempDir::new("usage");
    let tools = tmp.path().join("tools");
    fs::create_dir_all(&tools).unwrap();
    let manifest = tmp.path().join("tool.manifest.json");
    let tools_arg = tools.to_string_lossy().into_owned();
    let manifest_arg = manifest.to_string_lossy().into_owned();

    // Neither manifests nor --tools-dir.
    for args in [vec!["serve"], vec!["serve", "--listen", "127.0.0.1:0"]] {
        let output = run_cli(&args);
        assert!(!output.status.success(), "{args:?} must fail");
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            stderr.contains("serve needs either <tool.manifest.json>... or --tools-dir <DIR>"),
            "{args:?}: {stderr}"
        );
    }

    // Both manifests and --tools-dir.
    let output = run_cli(&["serve", "--tools-dir", &tools_arg, &manifest_arg]);
    assert!(!output.status.success(), "both forms must fail");
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(stderr.contains("not both"), "{stderr}");

    // Both, with the manifest before the flag.
    let output = run_cli(&["serve", &manifest_arg, "--tools-dir", &tools_arg]);
    assert!(
        !output.status.success(),
        "both forms must fail in any order"
    );
    assert!(String::from_utf8_lossy(&output.stderr).contains("not both"));

    // Missing flag value and duplicate flag.
    let output = run_cli(&["serve", "--tools-dir"]);
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("--tools-dir needs a directory"));

    let output = run_cli(&[
        "serve",
        "--tools-dir",
        &tools_arg,
        "--tools-dir",
        &tools_arg,
    ]);
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("only be given once"));

    // Unknown flag stays an error.
    let output = run_cli(&["serve", "--tools-dir", &tools_arg, "--bogus"]);
    assert!(!output.status.success());
    assert!(String::from_utf8_lossy(&output.stderr).contains("unexpected argument"));
}

#[test]
fn help_documents_directory_mode() {
    let output = run_cli(&["--help"]);
    assert!(output.status.success());
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(stdout.contains("--tools-dir <DIR>"), "{stdout}");
    assert!(stdout.contains("/mcp/<tool>"), "{stdout}");
}

// ---------------------------------------------------------------------------
// Tests: directory loading and routing
// ---------------------------------------------------------------------------

#[test]
fn dir_mode_lists_routes_and_404s() {
    let tmp = TempDir::new("routes");
    let tools = tmp.path().join("tools");
    write_tool(&tools, "alpha", "alpha", b"WASM-ALPHA");
    write_tool(&tools, "beta", "beta", b"WASM-BETA");
    let state = tmp.path().join("state.json");
    let server = Server::start(
        &[
            "serve",
            "--tools-dir",
            tools.to_str().unwrap(),
            "--listen",
            "127.0.0.1:0",
        ],
        &[("LIMES_TOOLHOST_STATE", &state)],
    );
    let addr = server.addr();

    // GET /health stays 200.
    let (status, body) = http_request(addr, "GET", "/health", None);
    assert_eq!(status, 200);
    assert_eq!(body, "{\"ok\":true}");

    // /mcp/alpha lists only alpha; /mcp/beta lists only beta; /mcp lists both.
    assert_eq!(
        tool_names(&rpc(addr, "/mcp/alpha", "tools/list", json!({}))),
        ["alpha"]
    );
    assert_eq!(
        tool_names(&rpc(addr, "/mcp/beta", "tools/list", json!({}))),
        ["beta"]
    );
    assert_eq!(
        tool_names(&rpc(addr, "/mcp", "tools/list", json!({}))),
        ["alpha", "beta"]
    );

    // initialize is handled on a per-tool endpoint too.
    let initialized = rpc(addr, "/mcp/alpha", "initialize", json!({}));
    assert!(
        initialized["result"]["protocolVersion"].is_string(),
        "{initialized}"
    );

    // Unknown /mcp/<name> is 404 (not a JSON-RPC envelope), like any unknown path.
    let (status, body) = http_request(
        addr,
        "POST",
        "/mcp/ghost",
        Some(&json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).to_string()),
    );
    assert_eq!(status, 404, "{body}");
    assert_eq!(body, "{\"error\":\"not found\"}");

    // Nested or empty tool paths, non-POST, and POST to unknown paths are 404.
    for (method, path) in [
        ("POST", "/mcp/"),
        ("POST", "/mcp/alpha/extra"),
        ("GET", "/mcp/alpha"),
        ("POST", "/nope"),
    ] {
        let (status, _) = http_request(
            addr,
            method,
            path,
            Some(&json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).to_string()),
        );
        assert_eq!(status, 404, "{method} {path}");
    }
}

#[test]
fn per_tool_endpoint_rejects_wrong_or_missing_tool_name() {
    let tmp = TempDir::new("wrong-name");
    let tools = tmp.path().join("tools");
    write_tool(&tools, "alpha", "alpha", b"WASM-ALPHA");
    write_tool(&tools, "beta", "beta", b"WASM-BETA");
    let state = tmp.path().join("state.json");
    let server = Server::start(
        &[
            "serve",
            "--tools-dir",
            tools.to_str().unwrap(),
            "--listen",
            "127.0.0.1:0",
        ],
        &[("LIMES_TOOLHOST_STATE", &state)],
    );
    let addr = server.addr();

    // Calling beta through alpha's route is a JSON-RPC error, not beta's result.
    let response = rpc(
        addr,
        "/mcp/alpha",
        "tools/call",
        json!({"name": "beta", "arguments": {}, "idempotency_key": "wrong-key"}),
    );
    assert!(response.get("result").is_none(), "{response}");
    assert_eq!(response["error"]["code"], -32602, "{response}");
    let message = response["error"]["message"].as_str().unwrap();
    assert!(
        message.contains("alpha") && message.contains("beta"),
        "{message}"
    );

    // A missing name, an unknown name and a wrong-name call with an idempotency key
    // never touch the idempotency store (validation happens before replay/recording).
    for params in [
        json!({"arguments": {}}),
        json!({"name": "ghost", "arguments": {}}),
        json!({"name": "beta", "arguments": {}, "idempotency_key": "wrong-key-2"}),
    ] {
        let response = rpc(addr, "/mcp/alpha", "tools/call", params);
        assert!(response.get("result").is_none(), "{response}");
        assert_eq!(response["error"]["code"], -32602, "{response}");
    }
    assert!(
        !state.exists(),
        "wrong-name calls must not record idempotency entries"
    );

    // The all-tools endpoint keeps the existing unknown-tool JSON-RPC error.
    let response = rpc(
        addr,
        "/mcp",
        "tools/call",
        json!({"name": "ghost", "arguments": {}}),
    );
    assert!(response.get("result").is_none(), "{response}");
    assert_eq!(response["error"]["code"], -32601, "{response}");
    assert!(
        !state.exists(),
        "unknown tool calls must not record idempotency entries"
    );
}

// ---------------------------------------------------------------------------
// Tests: execution, hot reload, idempotency (need a fake moonrun: Unix)
// ---------------------------------------------------------------------------

#[cfg(unix)]
#[test]
fn dir_mode_executes_the_routed_tool() {
    let tmp = TempDir::new("execute");
    let tools = tmp.path().join("tools");
    write_tool(&tools, "alpha", "alpha", b"WASM-ALPHA");
    write_tool(&tools, "beta", "beta", b"WASM-BETA");
    let fake = fake_moonrun(tmp.path(), None);
    let state = tmp.path().join("state.json");
    let server = Server::start(
        &[
            "serve",
            "--tools-dir",
            tools.to_str().unwrap(),
            "--listen",
            "127.0.0.1:0",
        ],
        &temp_env(&state, &fake),
    );
    let addr = server.addr();

    let alpha = call(addr, "/mcp/alpha", "alpha", json!({"x": 1}));
    assert_eq!(alpha["result"]["isError"], false, "{alpha}");
    let text = call_text(&alpha);
    assert!(text.contains("WASM-ALPHA"), "{text}");
    assert!(text.contains("\"x\":1"), "{text}");

    let beta = call(addr, "/mcp", "beta", json!({"y": 2}));
    assert_eq!(beta["result"]["isError"], false, "{beta}");
    let text = call_text(&beta);
    assert!(text.contains("WASM-BETA"), "{text}");
    assert!(text.contains("\"y\":2"), "{text}");
}

#[cfg(unix)]
#[test]
fn hot_reload_adds_removes_and_replaces_tools() {
    let tmp = TempDir::new("hot");
    let tools = tmp.path().join("tools");
    let fake = fake_moonrun(tmp.path(), None);
    let state = tmp.path().join("state.json");
    // Start before the directory even exists: empty, not a crash.
    let server = Server::start(
        &[
            "serve",
            "--tools-dir",
            tools.to_str().unwrap(),
            "--listen",
            "127.0.0.1:0",
        ],
        &temp_env(&state, &fake),
    );
    let addr = server.addr();
    assert_eq!(
        tool_names(&rpc(addr, "/mcp", "tools/list", json!({}))),
        Vec::<String>::new()
    );
    let (status, _) = http_request(
        addr,
        "POST",
        "/mcp/alpha",
        Some(&json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).to_string()),
    );
    assert_eq!(status, 404);
    assert!(
        server
            .wait_for_stderr("cannot read tools directory")
            .contains("cannot read tools directory"),
        "{}",
        server.stderr_text()
    );

    // Hot add: alpha appears without a restart.
    write_tool(&tools, "alpha", "alpha", b"WASM-V1");
    let text = call_text(&call(addr, "/mcp/alpha", "alpha", json!({})));
    assert!(text.contains("WASM-V1"), "{text}");

    // Hot add a second tool.
    write_tool(&tools, "beta", "beta", b"WASM-BETA");
    assert_eq!(
        tool_names(&rpc(addr, "/mcp", "tools/list", json!({}))),
        ["alpha", "beta"]
    );
    let text = call_text(&call(addr, "/mcp/beta", "beta", json!({})));
    assert!(text.contains("WASM-BETA"), "{text}");

    // Hot replace: same tool name, new Wasm + manifest digest.
    write_tool(&tools, "alpha", "alpha", b"WASM-V2");
    let text = call_text(&call(addr, "/mcp/alpha", "alpha", json!({})));
    assert!(text.contains("WASM-V2"), "{text}");
    assert!(!text.contains("WASM-V1"), "{text}");

    // Hot remove: beta disappears, alpha keeps working.
    fs::remove_dir_all(tools.join("beta")).unwrap();
    let (status, _) = http_request(
        addr,
        "POST",
        "/mcp/beta",
        Some(&json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).to_string()),
    );
    assert_eq!(status, 404);
    assert_eq!(
        tool_names(&rpc(addr, "/mcp", "tools/list", json!({}))),
        ["alpha"]
    );
    assert!(call_text(&call(addr, "/mcp/alpha", "alpha", json!({}))).contains("WASM-V2"));

    // A replacement that fails digest verification is skipped, with a warning,
    // and does not take the server down; a later valid replacement recovers.
    fs::write(tools.join("alpha/tool.wasm"), b"TAMPERED").unwrap();
    let (status, _) = http_request(
        addr,
        "POST",
        "/mcp/alpha",
        Some(&json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).to_string()),
    );
    assert_eq!(status, 404);
    assert_eq!(
        tool_names(&rpc(addr, "/mcp", "tools/list", json!({}))),
        Vec::<String>::new()
    );
    let stderr = server.wait_for_stderr("digest mismatch");
    assert!(
        stderr.contains("alpha") && stderr.contains("skipping invalid tool entry"),
        "{stderr}"
    );

    write_tool(&tools, "alpha", "alpha", b"WASM-V3");
    let text = call_text(&call(addr, "/mcp/alpha", "alpha", json!({})));
    assert!(text.contains("WASM-V3"), "{text}");
}

#[cfg(unix)]
#[test]
fn invalid_entries_are_skipped_with_warnings() {
    let tmp = TempDir::new("invalid");
    let tools = tmp.path().join("tools");
    write_tool(&tools, "good", "alpha", b"WASM-GOOD");

    // Digest mismatch: manifest declares one hash, the entry is another.
    let bad = tools.join("bad-digest");
    fs::create_dir_all(&bad).unwrap();
    fs::write(bad.join("tool.wasm"), b"TAMPERED").unwrap();
    write_manifest(
        &tools,
        "bad-digest",
        &tool_manifest("bad_digest", "tool.wasm", &sha256(b"DECLARED")),
    );

    // Malformed manifest JSON.
    let malformed = tools.join("bad-json");
    fs::create_dir_all(&malformed).unwrap();
    fs::write(malformed.join("tool.manifest.json"), b"{not json").unwrap();

    // A subdirectory without tool.manifest.json.
    let no_manifest = tools.join("no-manifest");
    fs::create_dir_all(&no_manifest).unwrap();
    fs::write(no_manifest.join("tool.wasm"), b"WASM-ORPHAN").unwrap();

    // A manifest whose entry was never materialized.
    let no_entry = tools.join("no-entry");
    fs::create_dir_all(&no_entry).unwrap();
    write_manifest(
        &tools,
        "no-entry",
        &tool_manifest("no_entry", "tool.wasm", &sha256(b"ABSENT")),
    );

    let fake = fake_moonrun(tmp.path(), None);
    let state = tmp.path().join("state.json");
    let server = Server::start(
        &[
            "serve",
            "--tools-dir",
            tools.to_str().unwrap(),
            "--listen",
            "127.0.0.1:0",
        ],
        &temp_env(&state, &fake),
    );
    let addr = server.addr();

    // Only the valid tool is listed and callable; the server is alive.
    assert_eq!(
        tool_names(&rpc(addr, "/mcp", "tools/list", json!({}))),
        ["alpha"]
    );
    assert!(call_text(&call(addr, "/mcp/alpha", "alpha", json!({}))).contains("WASM-GOOD"));

    let (status, _) = http_request(
        addr,
        "POST",
        "/mcp/bad-digest",
        Some(&json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).to_string()),
    );
    assert_eq!(status, 404);

    let stderr = server.wait_for_stderr("bad-digest");
    assert!(stderr.contains("skipping invalid tool entry"), "{stderr}");
    assert!(stderr.contains("digest mismatch"), "{stderr}");
    for name in ["bad-json", "no-manifest", "no-entry"] {
        assert!(
            stderr.contains(name),
            "missing warning for {name}:\n{stderr}"
        );
    }

    // An invalid artifact added while running is also skipped (with a warning), and a
    // later valid addition is still picked up.
    let late = tools.join("late-invalid");
    fs::create_dir_all(&late).unwrap();
    fs::write(late.join("tool.wasm"), b"WASM-LATE").unwrap();
    write_manifest(
        &tools,
        "late-invalid",
        &tool_manifest("late_invalid", "tool.wasm", &sha256(b"OTHER")),
    );
    assert_eq!(
        tool_names(&rpc(addr, "/mcp", "tools/list", json!({}))),
        ["alpha"]
    );
    let stderr = server.wait_for_stderr("late-invalid");
    assert!(stderr.contains("late-invalid"), "{stderr}");

    write_tool(&tools, "beta", "beta", b"WASM-BETA");
    assert_eq!(
        tool_names(&rpc(addr, "/mcp", "tools/list", json!({}))),
        ["alpha", "beta"]
    );
}

#[cfg(unix)]
#[test]
fn duplicate_names_keep_the_first_sorted_directory() {
    let tmp = TempDir::new("duplicate");
    let tools = tmp.path().join("tools");
    // Both directories declare the same manifest name; identity is the manifest name,
    // not the directory name, and the first directory in sorted order wins.
    write_tool(&tools, "dup-a", "dup", b"WASM-FIRST");
    write_tool(&tools, "dup-b", "dup", b"WASM-SECOND");
    let fake = fake_moonrun(tmp.path(), None);
    let state = tmp.path().join("state.json");
    let server = Server::start(
        &[
            "serve",
            "--tools-dir",
            tools.to_str().unwrap(),
            "--listen",
            "127.0.0.1:0",
        ],
        &temp_env(&state, &fake),
    );
    let addr = server.addr();

    assert_eq!(
        tool_names(&rpc(addr, "/mcp", "tools/list", json!({}))),
        ["dup"]
    );
    let text = call_text(&call(addr, "/mcp/dup", "dup", json!({})));
    assert!(text.contains("WASM-FIRST"), "{text}");
    assert!(!text.contains("WASM-SECOND"), "{text}");

    let stderr = server.wait_for_stderr("duplicate");
    assert!(
        stderr.contains("skipping duplicate tool \"dup\""),
        "{stderr}"
    );
    assert!(
        stderr.contains("dup-a") && stderr.contains("dup-b"),
        "{stderr}"
    );

    // Routing is by manifest name, not directory name.
    let (status, _) = http_request(
        addr,
        "POST",
        "/mcp/dup-a",
        Some(&json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).to_string()),
    );
    assert_eq!(status, 404);
}

#[cfg(unix)]
#[test]
fn idempotency_store_applies_to_directory_mode() {
    let tmp = TempDir::new("idempotency");
    let tools = tmp.path().join("tools");
    write_tool(&tools, "alpha", "alpha", b"WASM-IDEM");
    let counter = tmp.path().join("counter.txt");
    let fake = fake_moonrun(tmp.path(), Some(&counter));
    let state = tmp.path().join("idempotency-state.json");
    let server = Server::start(
        &[
            "serve",
            "--tools-dir",
            tools.to_str().unwrap(),
            "--listen",
            "127.0.0.1:0",
        ],
        &temp_env(&state, &fake),
    );
    let addr = server.addr();

    let first = rpc(
        addr,
        "/mcp/alpha",
        "tools/call",
        json!({"name": "alpha", "arguments": {"v": 1}, "idempotency_key": "dir-key"}),
    );
    let first_text = call_text(&first);
    assert!(first_text.contains("WASM-IDEM"), "{first_text}");
    assert!(first_text.contains("\"v\":1"), "{first_text}");

    // Same key, different arguments: the stored result is replayed without re-running.
    let replay = rpc(
        addr,
        "/mcp/alpha",
        "tools/call",
        json!({"name": "alpha", "arguments": {"v": 2}, "idempotency_key": "dir-key"}),
    );
    assert_eq!(call_text(&replay), first_text);
    assert_eq!(
        fs::read_to_string(&counter).unwrap().lines().count(),
        1,
        "the tool must run once for one idempotency key"
    );

    // The existing LIMES_TOOLHOST_STATE store is used unchanged.
    let stored = fs::read_to_string(&state).unwrap();
    assert!(
        stored.contains("dir-key") && stored.contains("succeeded"),
        "{stored}"
    );
}

// ---------------------------------------------------------------------------
// Tests: legacy manifest mode regression
// ---------------------------------------------------------------------------

#[cfg(unix)]
#[test]
fn legacy_manifest_serve_and_stdio_are_unchanged() {
    let tmp = TempDir::new("legacy");
    let tools = tmp.path().join("artifacts");
    let manifest = write_tool(&tools, "alpha", "alpha", b"WASM-LEGACY");
    let fake = fake_moonrun(tmp.path(), None);
    let state = tmp.path().join("state.json");

    let manifest_arg = manifest.to_string_lossy().into_owned();
    let server = Server::start(
        &["serve", &manifest_arg, "--listen", "127.0.0.1:0"],
        &temp_env(&state, &fake),
    );
    let addr = server.addr();

    // Existing /mcp behavior: all tools; /mcp/<name> stays unknown in manifest mode.
    assert_eq!(
        tool_names(&rpc(addr, "/mcp", "tools/list", json!({}))),
        ["alpha"]
    );
    let text = call_text(&call(addr, "/mcp", "alpha", json!({"legacy": true})));
    assert!(text.contains("WASM-LEGACY"), "{text}");
    assert!(text.contains("\"legacy\":true"), "{text}");
    let (status, _) = http_request(
        addr,
        "POST",
        "/mcp/alpha",
        Some(&json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).to_string()),
    );
    assert_eq!(status, 404, "manifest mode must keep /mcp/<name> unknown");
    let (status, body) = http_request(addr, "GET", "/health", None);
    assert_eq!(status, 200);
    assert_eq!(body, "{\"ok\":true}");

    // The stdio `mcp` command is unchanged.
    let mut child = Command::new(BIN)
        .arg("mcp")
        .arg(&manifest)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .env("LIMES_MOONRUN", &fake)
        .env("LIMES_TOOLHOST_STATE", &state)
        .spawn()
        .expect("spawn limes-toolhost mcp");
    {
        let stdin = child.stdin.as_mut().unwrap();
        writeln!(
            stdin,
            "{}",
            json!({"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
        )
        .unwrap();
    }
    drop(child.stdin.take());
    let output = child.wait_with_output().unwrap();
    assert!(output.status.success());
    let stdout = String::from_utf8_lossy(&output.stdout);
    let reply: Value = serde_json::from_str(stdout.trim()).unwrap();
    assert_eq!(tool_names(&reply), ["alpha"]);
}
