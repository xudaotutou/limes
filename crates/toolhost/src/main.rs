//! `limes-toolhost` — the minimal artifact runner.
//!
//! The process has no compiler and no provider/MCP credentials. It verifies the
//! artifact digest, translates the manifest permissions into a moonrun policy,
//! and executes one JSON-in/JSON-out tool.

mod register;

use anyhow::{bail, Context, Result};
use limes_tool_contract::{moonrun_policy, verify_artifact, ToolManifest, MAX_OUTPUT_BYTES};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::thread;
use std::time::Duration;

const USAGE: &str = "\
limes-toolhost — run and register verified Limes tool artifacts

usage:
  limes-toolhost run <tool.manifest.json> [--timeout-ms N]
  limes-toolhost mcp <manifest...>
  limes-toolhost serve <manifest...> --listen 127.0.0.1:PORT
  limes-toolhost serve --tools-dir <DIR> [--listen 127.0.0.1:PORT]
  limes-toolhost register <manifest...> --url URL [--registry FILE] [--server NAME]
      [--session ID]... [--visibility shared|session] [--print]

  serve        serve verified artifacts over HTTP MCP. Give either manifests or
               --tools-dir, never both. Manifest mode serves every artifact at
               /mcp and / (existing behavior). Directory mode reads
               <DIR>/<tool>/tool.manifest.json on every request (hot reload),
               serves each valid tool at /mcp/<tool>, and serves all currently
               valid tools at /mcp (debug/compat). Unknown /mcp/<tool> is 404;
               invalid or duplicate entries are skipped with a stderr warning.
               --listen defaults to 127.0.0.1:0.
  register     verify each artifact, then merge its console MCP registry entry
               and session allowlists atomically (see `register --help`)

environment:
  LIMES_MOONRUN   moonrun executable (default: moonrun)
";

#[derive(Clone)]
struct Artifact {
    path: PathBuf,
    manifest: ToolManifest,
}

/// Per-toolhost durable idempotency records. `LIMES_TOOLHOST_STATE` names a persistent
/// file; without it a per-process temp file is used. The store records started/finished
/// facts but never retries a call itself.
struct IdempotencyStore {
    path: PathBuf,
    entries: Mutex<BTreeMap<String, Value>>,
}

impl IdempotencyStore {
    fn from_env() -> Self {
        let path = match std::env::var_os("LIMES_TOOLHOST_STATE") {
            Some(path) if !path.is_empty() => PathBuf::from(path),
            _ => match std::env::var_os("LIMES_TOOLHOST_STATE_DIR") {
                Some(dir) if !dir.is_empty() => PathBuf::from(dir).join("idempotency.json"),
                _ => std::env::temp_dir().join(format!(
                    "limes-toolhost-idempotency-{}.json",
                    std::process::id()
                )),
            },
        };
        let entries = fs::read_to_string(&path)
            .ok()
            .and_then(|text| serde_json::from_str::<BTreeMap<String, Value>>(&text).ok())
            .unwrap_or_default();
        Self {
            path,
            entries: Mutex::new(entries),
        }
    }

    fn get(&self, key: &str) -> Option<Value> {
        self.entries
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(key)
            .cloned()
    }

    fn save(&self) -> Result<()> {
        let entries = self
            .entries
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let bytes = serde_json::to_vec_pretty(&entries)?;
        let tmp = self.path.with_extension("tmp");
        if let Some(parent) = self.path.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(&tmp, bytes)?;
        fs::rename(&tmp, &self.path)?;
        Ok(())
    }

    fn begin(&self, key: &str) -> Result<Option<Value>> {
        let mut entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(existing) = entries.get(key) {
            return Ok(Some(existing.clone()));
        }
        entries.insert(
            key.to_string(),
            json!({"status": "started", "started_at": now_secs()}),
        );
        drop(entries);
        self.save()?;
        Ok(None)
    }

    fn finish(&self, key: &str, status: &str, result: Value) -> Result<()> {
        let mut entries = self.entries.lock().unwrap_or_else(|e| e.into_inner());
        entries.insert(
            key.to_string(),
            json!({"status": status, "finished_at": now_secs(), "result": result}),
        );
        drop(entries);
        self.save()
    }
}

fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[derive(Debug)]
struct ToolOutcome {
    exit_code: i32,
    stdout: String,
    stderr: String,
    timed_out: bool,
}

/// Run one artifact with JSON on stdin. The child receives no inherited environment,
/// is put in its own process group, and is killed on timeout. When `expected_name` is
/// given, the artifact is re-verified and must still declare that tool name (a file
/// swapped between discovery and execution cannot execute as another tool).
fn run_tool(
    manifest_path: &Path,
    input: &str,
    timeout: Duration,
    moonrun: &Path,
    expected_name: Option<&str>,
) -> Result<ToolOutcome> {
    let verified = verify_artifact(manifest_path)?;
    if let Some(expected) = expected_name {
        if verified.manifest.name != expected {
            bail!(
                "tool artifact {} now declares {:?}, expected {expected:?}",
                manifest_path.display(),
                verified.manifest.name
            );
        }
    }
    let manifest = verified.manifest;
    let canonical_entry = verified.entry_path;
    let policy = moonrun_policy(&manifest.permissions)?;
    let policy_path = temp_path("policy.json");
    fs::write(&policy_path, serde_json::to_vec(&policy)?)
        .with_context(|| format!("writing {}", policy_path.display()))?;

    let parent_path = std::env::var("PATH").unwrap_or_default();
    let mut command = Command::new(moonrun);
    command
        .arg("--policy")
        .arg(&policy_path)
        .arg(&canonical_entry)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .env_clear()
        .env("PATH", parent_path);
    #[cfg(unix)]
    {
        use std::os::unix::process::CommandExt;
        unsafe {
            command.pre_exec(|| {
                if libc::setsid() < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
    }
    let mut child = command
        .spawn()
        .with_context(|| format!("starting {}", moonrun.display()))?;
    let pid = child.id();
    if let Some(mut stdin) = child.stdin.take() {
        stdin.write_all(input.as_bytes())?;
    }
    let timeout_flag = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let finished = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let timed = timeout_flag.clone();
    let done = finished.clone();
    let deadline = std::time::Instant::now() + timeout;
    let timer = thread::spawn(move || {
        while std::time::Instant::now() < deadline {
            if done.load(std::sync::atomic::Ordering::SeqCst) {
                return;
            }
            thread::sleep(Duration::from_millis(10));
        }
        if done.load(std::sync::atomic::Ordering::SeqCst) {
            return;
        }
        timed.store(true, std::sync::atomic::Ordering::SeqCst);
        #[cfg(unix)]
        unsafe {
            libc::kill(-(pid as i32), libc::SIGKILL);
            libc::kill(pid as i32, libc::SIGKILL);
        }
    });
    let output = child.wait_with_output()?;
    finished.store(true, std::sync::atomic::Ordering::SeqCst);
    let timed_out = timeout_flag.load(std::sync::atomic::Ordering::SeqCst);
    let _ = timer.join();
    let _ = fs::remove_file(&policy_path);
    if output.stdout.len() > MAX_OUTPUT_BYTES || output.stderr.len() > MAX_OUTPUT_BYTES {
        bail!("tool output exceeded the {MAX_OUTPUT_BYTES}-byte limit");
    }
    Ok(ToolOutcome {
        exit_code: output.status.code().unwrap_or(1),
        stdout: String::from_utf8_lossy(&output.stdout).into_owned(),
        stderr: String::from_utf8_lossy(&output.stderr).into_owned(),
        timed_out,
    })
}

fn temp_path(name: &str) -> PathBuf {
    let nonce = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    std::env::temp_dir().join(format!("limes-tool-{}-{nonce}-{name}", std::process::id()))
}

fn main() {
    if let Err(error) = real_main() {
        eprintln!("limes-toolhost: {error:#}");
        std::process::exit(1);
    }
}

fn real_main() -> Result<()> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("run") => run_command(&args[1..]),
        Some("mcp") => mcp_command(&args[1..]),
        Some("serve") => serve_command(&args[1..]),
        Some("register") => register::register_command(&args[1..]),
        Some("--help" | "-h") | None => {
            println!("{USAGE}");
            Ok(())
        }
        Some(other) => bail!("unknown command {other:?}\n\n{USAGE}"),
    }
}

fn moonrun() -> PathBuf {
    std::env::var_os("LIMES_MOONRUN")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("moonrun"))
}

fn timeout_from(args: &[String]) -> Result<Duration> {
    let mut timeout = Duration::from_secs(30);
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--timeout-ms" => {
                let value = args
                    .get(i + 1)
                    .context("--timeout-ms needs a value")?
                    .parse::<u64>()
                    .context("--timeout-ms is not a number")?;
                if value == 0 {
                    bail!("--timeout-ms must be positive");
                }
                timeout = Duration::from_millis(value);
                i += 2;
            }
            other => bail!("unexpected argument {other:?}"),
        }
    }
    Ok(timeout)
}

fn run_command(args: &[String]) -> Result<()> {
    let manifest = args.first().context("run needs a <tool.manifest.json>")?;
    let rest = &args[1..];
    let timeout = timeout_from(rest)?;
    let mut input = String::new();
    io::stdin().read_to_string(&mut input)?;
    let outcome = run_tool(Path::new(manifest), &input, timeout, &moonrun(), None)?;
    if outcome.timed_out {
        bail!("tool timed out after {:?}", timeout);
    }
    print!("{}", outcome.stdout);
    if !outcome.stderr.is_empty() {
        eprint!("{}", outcome.stderr);
    }
    if outcome.exit_code != 0 {
        std::process::exit(outcome.exit_code.clamp(1, 255));
    }
    Ok(())
}

fn load_artifacts(paths: &[String]) -> Result<Vec<Artifact>> {
    if paths.is_empty() {
        bail!("at least one <tool.manifest.json> is required");
    }
    let mut artifacts = Vec::with_capacity(paths.len());
    let mut seen = std::collections::BTreeSet::new();
    for path in paths {
        let manifest = ToolManifest::load(Path::new(path))?;
        if !seen.insert(manifest.name.clone()) {
            bail!("duplicate tool name {:?} in artifact set", manifest.name);
        }
        artifacts.push(Artifact {
            path: PathBuf::from(path),
            manifest,
        });
    }
    Ok(artifacts)
}

/// Scan a materialized tools directory (`<DIR>/<tool>/tool.manifest.json` plus its entry
/// `.wasm`) and return every valid, uniquely named artifact. The tool's identity is the
/// manifest's `name`, not its directory name. Invalid entries (unreadable/malformed
/// manifest, missing entry, digest mismatch, escaping entry) and duplicate names are
/// returned as warnings for the caller to print on stderr; this function never fails and
/// never panics, so a bad entry cannot bring the server down.
///
/// Entries are visited in sorted directory-name order and the first valid artifact for a
/// name wins, so duplicate resolution and the resulting tool order are deterministic.
fn scan_tools_dir(dir: &Path) -> (Vec<Artifact>, Vec<String>) {
    let mut artifacts = Vec::new();
    let mut warnings = Vec::new();
    let entries = match fs::read_dir(dir) {
        Ok(entries) => entries,
        Err(error) => {
            warnings.push(format!(
                "cannot read tools directory {}: {error}",
                dir.display()
            ));
            return (artifacts, warnings);
        }
    };
    let mut tool_dirs = Vec::new();
    for entry in entries {
        match entry {
            Ok(entry) => {
                let path = entry.path();
                if path.is_dir() {
                    tool_dirs.push(path);
                }
            }
            Err(error) => warnings.push(format!(
                "cannot read an entry in tools directory {}: {error}",
                dir.display()
            )),
        }
    }
    tool_dirs.sort();
    let mut first_path_for_name: BTreeMap<String, PathBuf> = BTreeMap::new();
    for tool_dir in tool_dirs {
        let manifest_path = tool_dir.join("tool.manifest.json");
        let verified = match verify_artifact(&manifest_path) {
            Ok(verified) => verified,
            Err(error) => {
                warnings.push(format!(
                    "skipping invalid tool entry {}: {error:#}",
                    manifest_path.display()
                ));
                continue;
            }
        };
        let name = verified.manifest.name.clone();
        if let Some(first) = first_path_for_name.get(&name) {
            warnings.push(format!(
                "skipping duplicate tool {name:?} at {} (already loaded from {})",
                manifest_path.display(),
                first.display()
            ));
            continue;
        }
        first_path_for_name.insert(name, manifest_path.clone());
        artifacts.push(Artifact {
            path: manifest_path,
            manifest: verified.manifest,
        });
    }
    artifacts.sort_by(|left, right| left.manifest.name.cmp(&right.manifest.name));
    (artifacts, warnings)
}

/// Scan and print every skip warning to stderr, returning the valid artifacts.
fn scan_and_report(dir: &Path) -> Vec<Artifact> {
    let (artifacts, warnings) = scan_tools_dir(dir);
    for warning in warnings {
        eprintln!("limes-toolhost: {warning}");
    }
    artifacts
}

fn handle_mcp_request(
    artifacts: &[Artifact],
    scoped: Option<&str>,
    store: &IdempotencyStore,
    request: &Value,
) -> Value {
    let id = request.get("id").cloned().unwrap_or(Value::Null);
    let method = request
        .get("method")
        .and_then(Value::as_str)
        .unwrap_or_default();
    let result = match method {
        "initialize" => Ok(json!({
            "protocolVersion": "2026-07-28",
            "serverInfo": {"name": "limes-toolhost", "version": env!("CARGO_PKG_VERSION")},
            "capabilities": {"tools": {}}
        })),
        "tools/list" => Ok(json!({
            "tools": artifacts
                .iter()
                .filter(|artifact| scoped.map_or(true, |name| artifact.manifest.name == name))
                .map(|artifact| json!({
                    "name": artifact.manifest.name,
                    "description": artifact.manifest.description,
                    "inputSchema": artifact.manifest.input_schema
                }))
                .collect::<Vec<_>>()
        })),
        "tools/call" => {
            let params = request.get("params").cloned().unwrap_or_else(|| json!({}));
            let name = params
                .get("name")
                .and_then(Value::as_str)
                .unwrap_or_default();
            // A per-tool endpoint (`/mcp/<name>`) serves only its own tool. Check this
            // before the idempotency store so a wrong-name call can never replay or
            // record another tool's result.
            if let Some(expected) = scoped {
                if name != expected {
                    return json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "error": {
                            "code": -32602,
                            "message": format!(
                                "this endpoint serves only tool {expected:?}; tools/call params.name was {name:?}"
                            )
                        }
                    });
                }
            }
            let idempotency_key = params
                .get("idempotency_key")
                .and_then(Value::as_str)
                .filter(|key| !key.is_empty());
            if let Some(key) = idempotency_key {
                if let Some(existing) = store.get(key) {
                    return match existing.get("status").and_then(Value::as_str) {
                        Some("succeeded") | Some("failed") => {
                            let result = existing.get("result").cloned().unwrap_or_else(|| json!({
                                "content": [{"type": "text", "text": "idempotent replay has no stored result"}],
                                "isError": true
                            }));
                            json!({"jsonrpc": "2.0", "id": id, "result": result})
                        }
                        _ => json!({
                            "jsonrpc": "2.0", "id": id,
                            "result": {
                                "content": [{"type": "text", "text": "idempotency key is already started with an unknown outcome; inspect before retrying"}],
                                "isError": true
                            }
                        }),
                    };
                }
                if let Err(error) = store.begin(key) {
                    return json!({
                        "jsonrpc": "2.0", "id": id,
                        "error": {"code": -32603, "message": format!("cannot record idempotency key: {error:#}")}
                    });
                }
            }
            let result = match artifacts
                .iter()
                .find(|artifact| artifact.manifest.name == name)
            {
                None => Err(anyhow::anyhow!("unknown tool {name:?}")),
                Some(artifact) => {
                    let arguments = params
                        .get("arguments")
                        .cloned()
                        .unwrap_or_else(|| json!({}));
                    let input = json!({"arguments": arguments}).to_string();
                    match run_tool(
                        &artifact.path,
                        &input,
                        Duration::from_secs(30),
                        &moonrun(),
                        Some(name),
                    ) {
                        Ok(outcome) if outcome.exit_code == 0 && !outcome.timed_out => Ok(json!({
                            "content": [{"type": "text", "text": outcome.stdout.trim_end()}],
                            "isError": false
                        })),
                        Ok(outcome) => Ok(json!({
                            "content": [{"type": "text", "text": if outcome.stderr.is_empty() { outcome.stdout } else { outcome.stderr }}],
                            "isError": true
                        })),
                        Err(error) => Err(error),
                    }
                }
            };
            if let Some(key) = idempotency_key {
                match &result {
                    Ok(value) => {
                        let status = if value.get("isError").and_then(Value::as_bool) == Some(true)
                        {
                            "failed"
                        } else {
                            "succeeded"
                        };
                        let _ = store.finish(key, status, value.clone());
                    }
                    Err(error) => {
                        let _ = store.finish(
                            key,
                            "failed",
                            json!({
                                "content": [{"type": "text", "text": format!("{error:#}")}],
                                "isError": true
                            }),
                        );
                    }
                }
            }
            result
        }
        _ => Err(anyhow::anyhow!("method not found: {method}")),
    };
    match result {
        Ok(result) => json!({"jsonrpc": "2.0", "id": id, "result": result}),
        Err(error) => json!({
            "jsonrpc": "2.0", "id": id,
            "error": {"code": -32601, "message": error.to_string()}
        }),
    }
}

fn mcp_command(args: &[String]) -> Result<()> {
    let artifacts = load_artifacts(args)?;
    let store = IdempotencyStore::from_env();
    let stdin = io::stdin();
    let mut stdout = io::stdout();
    for line in stdin.lock().lines() {
        let line = line?;
        if line.trim().is_empty() {
            continue;
        }
        let request: Value = serde_json::from_str(&line).context("MCP request is not JSON")?;
        let reply = handle_mcp_request(&artifacts, None, &store, &request);
        writeln!(stdout, "{}", serde_json::to_string(&reply)?)?;
        stdout.flush()?;
    }
    Ok(())
}

enum ServeState {
    /// Legacy manifest mode: verified once at startup; `/mcp` and `/` serve all.
    Manifests(Vec<Artifact>),
    /// Directory mode: `<DIR>/<tool>/tool.manifest.json` is scanned on every MCP request.
    Directory(PathBuf),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Route<'a> {
    /// `POST /mcp` or `POST /`: every currently valid tool.
    All,
    /// `POST /mcp/<name>` (directory mode only): exactly that tool.
    One(&'a str),
}

fn route_for<'a>(state: &ServeState, method: &str, path: &'a str) -> Option<Route<'a>> {
    if method != "POST" {
        return None;
    }
    if path == "/mcp" || path == "/" {
        return Some(Route::All);
    }
    if matches!(state, ServeState::Directory(_)) {
        if let Some(name) = path.strip_prefix("/mcp/") {
            if !name.is_empty() && !name.contains('/') {
                return Some(Route::One(name));
            }
        }
    }
    None
}

fn serve_command(args: &[String]) -> Result<()> {
    let mut manifests = Vec::new();
    let mut tools_dir: Option<String> = None;
    let mut listen = "127.0.0.1:0".to_string();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--listen" => {
                listen = args
                    .get(i + 1)
                    .context("--listen needs an address")?
                    .clone();
                i += 2;
            }
            "--tools-dir" => {
                if tools_dir.is_some() {
                    bail!("--tools-dir may only be given once");
                }
                let dir = args
                    .get(i + 1)
                    .context("--tools-dir needs a directory")?
                    .clone();
                if dir.is_empty() {
                    bail!("--tools-dir needs a directory");
                }
                tools_dir = Some(dir);
                i += 2;
            }
            other if other.starts_with("--") => bail!("unexpected argument {other:?}"),
            manifest => {
                manifests.push(manifest.to_string());
                i += 1;
            }
        }
    }
    let state = match (tools_dir, manifests.is_empty()) {
        (Some(_), false) => {
            bail!("serve accepts either <tool.manifest.json>... or --tools-dir <DIR>, not both")
        }
        (None, true) => {
            bail!("serve needs either <tool.manifest.json>... or --tools-dir <DIR>")
        }
        (Some(dir), true) => ServeState::Directory(PathBuf::from(dir)),
        (None, false) => ServeState::Manifests(load_artifacts(&manifests)?),
    };
    let listener = TcpListener::bind(&listen)
        .with_context(|| format!("binding toolhost HTTP listener {listen}"))?;
    let local = listener.local_addr()?;
    match &state {
        ServeState::Manifests(artifacts) => eprintln!(
            "limes-toolhost listening on http://{local}/mcp ({} tool(s))",
            artifacts.len()
        ),
        ServeState::Directory(dir) => {
            let artifacts = scan_and_report(dir);
            eprintln!(
                "limes-toolhost listening on http://{local}/mcp/<tool> (tools dir {}, {} tool(s); /mcp serves all)",
                dir.display(),
                artifacts.len()
            );
        }
    }
    let state = std::sync::Arc::new(state);
    let store = std::sync::Arc::new(IdempotencyStore::from_env());
    for stream in listener.incoming() {
        let stream = match stream {
            Ok(stream) => stream,
            Err(error) => {
                eprintln!("limes-toolhost: accept failed: {error}");
                continue;
            }
        };
        let state = state.clone();
        let store = store.clone();
        thread::spawn(move || {
            if let Err(error) = serve_one(stream, &state, &store) {
                eprintln!("limes-toolhost: request failed: {error:#}");
            }
        });
    }
    Ok(())
}

fn read_chunked(reader: &mut BufReader<TcpStream>) -> Result<Vec<u8>> {
    let mut body = Vec::new();
    loop {
        let mut size_line = String::new();
        reader.read_line(&mut size_line)?;
        let size_text = size_line.trim().split(';').next().unwrap_or("").trim();
        let size = usize::from_str_radix(size_text, 16)
            .with_context(|| format!("invalid chunk size {size_text:?}"))?;
        if size == 0 {
            loop {
                let mut trailer = String::new();
                if reader.read_line(&mut trailer)? == 0 || trailer == "\r\n" || trailer == "\n" {
                    break;
                }
            }
            break;
        }
        let mut chunk = vec![0u8; size];
        reader.read_exact(&mut chunk)?;
        body.extend_from_slice(&chunk);
        let mut crlf = [0u8; 2];
        reader.read_exact(&mut crlf)?;
        if &crlf != b"\r\n" {
            bail!("malformed chunked body: missing CRLF");
        }
    }
    Ok(body)
}

fn read_body(
    reader: &mut BufReader<TcpStream>,
    content_length: usize,
    chunked: bool,
) -> Result<Vec<u8>> {
    if chunked {
        read_chunked(reader)
    } else {
        let mut body = vec![0u8; content_length];
        reader.read_exact(&mut body)?;
        Ok(body)
    }
}

fn serve_one(mut stream: TcpStream, state: &ServeState, store: &IdempotencyStore) -> Result<()> {
    stream.set_read_timeout(Some(Duration::from_secs(10)))?;
    stream.set_write_timeout(Some(Duration::from_secs(10)))?;
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut request_line = String::new();
    reader.read_line(&mut request_line)?;
    if request_line.trim().is_empty() {
        return Ok(());
    }
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or_default();
    let path = parts.next().unwrap_or_default();
    let mut content_length = 0usize;
    let mut chunked = false;
    loop {
        let mut line = String::new();
        if reader.read_line(&mut line)? == 0 {
            break;
        }
        if line == "\r\n" || line == "\n" {
            break;
        }
        if let Some(value) = line
            .split_once(':')
            .filter(|(name, _)| name.eq_ignore_ascii_case("content-length"))
            .map(|(_, value)| value.trim())
        {
            content_length = value.parse().context("invalid Content-Length")?;
        }
        if let Some(value) = line
            .split_once(':')
            .filter(|(name, _)| name.eq_ignore_ascii_case("transfer-encoding"))
            .map(|(_, value)| value.trim())
        {
            chunked = value.eq_ignore_ascii_case("chunked");
        }
    }
    let route = route_for(state, method, path);
    let (status, body) = match route {
        Some(route) => {
            let body = read_body(&mut reader, content_length, chunked)?;
            // Directory mode rescans here, so additions, removals and replacements
            // are picked up on the next request without a restart.
            let artifacts = match state {
                ServeState::Manifests(artifacts) => artifacts.clone(),
                ServeState::Directory(dir) => scan_and_report(dir),
            };
            let target: Option<Option<&str>> = match route {
                Route::All => Some(None),
                // Unknown `/mcp/<name>`: 404, same body as any other unknown path.
                Route::One(name) => artifacts
                    .iter()
                    .any(|artifact| artifact.manifest.name == name)
                    .then_some(Some(name)),
            };
            match target {
                None => ("404 Not Found", b"{\"error\":\"not found\"}".to_vec()),
                Some(scoped) => match serde_json::from_slice::<Value>(&body) {
                    Ok(request) => (
                        "200 OK",
                        serde_json::to_vec(&handle_mcp_request(
                            &artifacts, scoped, store, &request,
                        ))?,
                    ),
                    Err(error) => (
                        "400 Bad Request",
                        serde_json::to_vec(&json!({
                            "jsonrpc": "2.0",
                            "id": Value::Null,
                            "error": {"code": -32700, "message": format!("parse error: {error}")}
                        }))?,
                    ),
                },
            }
        }
        None if method == "GET" && path == "/health" => ("200 OK", b"{\"ok\":true}".to_vec()),
        None => {
            // Drain any request body before closing (including a GET carrying one), so a
            // client that sent one gets the unchanged 404 response instead of a TCP reset.
            let _ = read_body(&mut reader, content_length, chunked);
            ("404 Not Found", b"{\"error\":\"not found\"}".to_vec())
        }
    };
    write!(
        stream,
        "HTTP/1.1 {status}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    )?;
    stream.write_all(&body)?;
    stream.flush()?;
    Ok(())
}
