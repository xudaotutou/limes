//! `limes-toolhost register` — the operator helper that turns verified tool artifacts into
//! console MCP registry entries.
//!
//! The console remains the registry owner and validator (`console/core/mcp.mbt`); this
//! helper only writes the JSON shape it reads (`docs/mcp.md`, "Artifact metadata and
//! GET /api/tools"): one artifact per `servers[]` entry, plus the `sessions` allowlist.
//! Every manifest is checked with the same [`verify_artifact`] the runner uses, so a
//! tampered or escaping artifact cannot be registered. Writes are atomic (temp + rename in
//! the registry's directory) and re-running is byte-identical.

use anyhow::{bail, Context, Result};
use limes_tool_contract::{verify_artifact, ToolManifest};
use serde_json::{json, Map, Value};
use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};

pub const VISIBILITY_SHARED: &str = "shared";
pub const VISIBILITY_SESSION: &str = "session";

pub const USAGE: &str = "\
limes-toolhost register — register verified tool artifacts in the console MCP registry

usage:
  limes-toolhost register <tool.manifest.json...> --url URL [--registry FILE]
      [--server NAME] [--session ID]... [--visibility shared|session] [--print]

  --url         MCP server URL the gateway leases and calls (http:// or https://);
                required when creating an entry, optional when updating one
  --registry    operator registry JSON file (read-modify-write, atomic); required
                unless --print is used
  --server      server entry name (default: the existing entry for that artifact,
                else the artifact name); must match the existing entry when updating
  --session     add the server to this session's allowlist (repeatable)
  --visibility  shared (default for new entries) or session; updating keeps the
                existing value unless this flag is given
  --print       print the resulting server entry JSON and write nothing

A tampered, missing or escaping Wasm entry is refused before the registry is touched.
Re-running the same command is idempotent (byte-identical output).
";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Visibility {
    Shared,
    Session,
}

impl Visibility {
    fn parse(value: &str) -> Result<Self> {
        match value {
            VISIBILITY_SHARED => Ok(Self::Shared),
            VISIBILITY_SESSION => Ok(Self::Session),
            other => bail!("--visibility must be \"shared\" or \"session\" (got {other:?})"),
        }
    }

    fn as_str(self) -> &'static str {
        match self {
            Self::Shared => VISIBILITY_SHARED,
            Self::Session => VISIBILITY_SESSION,
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct RegisterArgs {
    pub manifests: Vec<PathBuf>,
    pub url: Option<String>,
    pub registry: Option<PathBuf>,
    pub server: Option<String>,
    pub sessions: Vec<String>,
    pub visibility: Option<Visibility>,
    pub print: bool,
}

fn option_value(args: &[String], index: usize, flag: &str) -> Result<String> {
    let value = args
        .get(index + 1)
        .with_context(|| format!("{flag} needs a value"))?;
    if value.is_empty() || value.starts_with("--") {
        bail!("{flag} needs a value");
    }
    Ok(value.clone())
}

fn validate_url(url: &str) -> Result<()> {
    let rest = url
        .strip_prefix("http://")
        .or_else(|| url.strip_prefix("https://"));
    match rest {
        Some(rest) if !rest.is_empty() && !url.chars().any(char::is_whitespace) => Ok(()),
        _ => bail!("--url must be an http:// or https:// URL"),
    }
}

fn validate_server_name(name: &str) -> Result<()> {
    if name.is_empty() {
        bail!("--server needs a non-empty name");
    }
    if name
        .chars()
        .any(|c| !(c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.')))
    {
        bail!("--server {name:?} may only contain ASCII letters, digits, '.', '_' or '-'");
    }
    Ok(())
}

pub fn parse_args(args: &[String]) -> Result<RegisterArgs> {
    let mut parsed = RegisterArgs::default();
    let mut index = 0;
    while index < args.len() {
        match args[index].as_str() {
            "--url" => {
                let url = option_value(args, index, "--url")?;
                validate_url(&url)?;
                parsed.url = Some(url);
                index += 2;
            }
            "--registry" => {
                parsed.registry = Some(PathBuf::from(option_value(args, index, "--registry")?));
                index += 2;
            }
            "--server" => {
                let name = option_value(args, index, "--server")?;
                validate_server_name(&name)?;
                parsed.server = Some(name);
                index += 2;
            }
            "--session" => {
                let id = option_value(args, index, "--session")?;
                if id.trim().is_empty() {
                    bail!("--session needs a non-empty session id");
                }
                parsed.sessions.push(id);
                index += 2;
            }
            "--visibility" => {
                let value = option_value(args, index, "--visibility")?;
                parsed.visibility = Some(Visibility::parse(&value)?);
                index += 2;
            }
            "--print" => {
                parsed.print = true;
                index += 1;
            }
            other if other.starts_with("--") => {
                bail!("register does not take {other:?}\n\n{USAGE}");
            }
            manifest => {
                parsed.manifests.push(PathBuf::from(manifest));
                index += 1;
            }
        }
    }
    if parsed.manifests.is_empty() {
        bail!("register needs at least one <tool.manifest.json>");
    }
    if parsed.print && parsed.manifests.len() != 1 {
        bail!("--print takes exactly one <tool.manifest.json>");
    }
    if !parsed.print && parsed.registry.is_none() {
        bail!("--registry <file> is required unless --print is used");
    }
    if parsed.server.is_some() && parsed.manifests.len() > 1 {
        bail!(
            "--server names one entry; register multiple manifests without --server \
             (each defaults to its artifact name)"
        );
    }
    Ok(parsed)
}

fn read_registry(path: &Path) -> Result<Map<String, Value>> {
    match fs::read_to_string(path) {
        Ok(text) => {
            let value: Value = serde_json::from_str(&text)
                .with_context(|| format!("registry {} is not valid JSON", path.display()))?;
            match value {
                Value::Object(map) => Ok(map),
                _ => bail!("registry {} must be a JSON object", path.display()),
            }
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Map::new()),
        Err(error) => Err(error).with_context(|| format!("reading registry {}", path.display())),
    }
}

fn registry_bytes(root: &Map<String, Value>) -> Result<Vec<u8>> {
    let mut text = serde_json::to_string_pretty(root)?;
    text.push('\n');
    Ok(text.into_bytes())
}

fn printed_entry(entry: &Value) -> Result<String> {
    let mut text = serde_json::to_string_pretty(entry)?;
    text.push('\n');
    Ok(text)
}

/// Write through a temporary file in the registry's own directory, then rename. A crash
/// leaves either the old registry or the new one, never a half-written mix.
fn write_registry_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    let parent = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)
        .with_context(|| format!("creating registry directory {}", parent.display()))?;
    let file_name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("registry.json");
    let nonce = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_nanos())
        .unwrap_or(0);
    let temporary = parent.join(format!(".{file_name}.tmp-{}-{nonce}", std::process::id()));
    if let Err(error) = fs::write(&temporary, bytes) {
        let _ = fs::remove_file(&temporary);
        return Err(error).with_context(|| format!("writing {}", temporary.display()));
    }
    if let Err(error) = fs::rename(&temporary, path) {
        let _ = fs::remove_file(&temporary);
        return Err(error).with_context(|| format!("replacing registry {}", path.display()));
    }
    Ok(())
}

fn artifact_name_of(server: &Value) -> Option<&str> {
    server.get("artifact")?.get("name")?.as_str()
}

fn server_name_of(server: &Value) -> Option<&str> {
    server.get("name")?.as_str()
}

fn merge_server(
    existing_servers: &[Value],
    manifest: &ToolManifest,
    opts: &RegisterArgs,
) -> Result<(Value, String)> {
    let matches: Vec<usize> = existing_servers
        .iter()
        .enumerate()
        .filter(|(_, server)| artifact_name_of(server) == Some(manifest.name.as_str()))
        .map(|(index, _)| index)
        .collect();
    if matches.len() > 1 {
        let names: Vec<String> = matches
            .iter()
            .filter_map(|&index| server_name_of(&existing_servers[index]).map(str::to_string))
            .collect();
        bail!(
            "registry already contains artifact {:?} on multiple servers ({}); \
             fix the registry before registering",
            manifest.name,
            names.join(", ")
        );
    }
    let existing = matches.first().map(|&index| &existing_servers[index]);
    let existing_name = match existing {
        Some(entry) => Some(
            server_name_of(entry)
                .context("existing server entry has no string name")?
                .to_string(),
        ),
        None => None,
    };
    let target_name = match (&existing_name, &opts.server) {
        (Some(existing), Some(requested)) if existing != requested => bail!(
            "artifact {:?} is already registered on server {:?}; --server {requested:?} \
             does not match (omit --server or use {existing:?})",
            manifest.name,
            existing
        ),
        (Some(existing), _) => existing.clone(),
        (None, Some(requested)) => requested.clone(),
        (None, None) => manifest.name.clone(),
    };
    if existing.is_none() {
        if let Some(collision) = existing_servers
            .iter()
            .find(|server| server_name_of(server) == Some(target_name.as_str()))
        {
            match artifact_name_of(collision) {
                Some(other) => bail!(
                    "server name {target_name:?} is already used by artifact {other:?}; \
                     choose another --server or artifact name"
                ),
                None => bail!(
                    "server name {target_name:?} is already used by a legacy MCP server \
                     (no artifact); choose another --server"
                ),
            }
        }
    }
    let url = match &opts.url {
        Some(url) => url.clone(),
        None => match existing
            .and_then(|entry| entry.get("url"))
            .and_then(Value::as_str)
        {
            Some(url) if !url.is_empty() => url.to_string(),
            _ => bail!(
                "--url is required when creating a new registry entry for artifact {:?}",
                manifest.name
            ),
        },
    };
    let credential = existing
        .and_then(|entry| entry.get("credential"))
        .and_then(Value::as_str)
        .map(str::to_string)
        .unwrap_or_else(|| target_name.clone());
    let visibility = match opts.visibility {
        Some(visibility) => visibility,
        None => match existing
            .and_then(|entry| entry.get("artifact"))
            .and_then(|artifact| artifact.get("visibility"))
        {
            None => Visibility::Shared,
            Some(Value::String(value)) if value == VISIBILITY_SHARED => Visibility::Shared,
            Some(Value::String(value)) if value == VISIBILITY_SESSION => Visibility::Session,
            Some(Value::String(value)) => bail!(
                "existing artifact {:?} has invalid visibility {value:?}; expected \
                 \"shared\" or \"session\" (pass --visibility to replace it)",
                manifest.name
            ),
            Some(_) => bail!(
                "existing artifact {:?} has a non-string visibility (pass --visibility to replace it)",
                manifest.name
            ),
        },
    };

    let mut entry = existing
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    entry.insert("name".to_string(), json!(target_name));
    entry.insert("url".to_string(), json!(url));
    entry.insert("auth_header".to_string(), json!(""));
    entry.insert("credential".to_string(), json!(credential));
    entry.insert(
        "tools".to_string(),
        json!([{
            "name": manifest.name,
            "description": manifest.description,
            "inputSchema": manifest.input_schema,
        }]),
    );
    let mut artifact = existing
        .and_then(|entry| entry.get("artifact"))
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    artifact.insert("name".to_string(), json!(manifest.name));
    artifact.insert("version".to_string(), json!(manifest.version));
    artifact.insert("description".to_string(), json!(manifest.description));
    artifact.insert("runtime".to_string(), json!(manifest.runtime));
    artifact.insert("inputSchema".to_string(), manifest.input_schema.clone());
    artifact.insert("permissions".to_string(), manifest.permissions.clone());
    artifact.insert("sourceSha256".to_string(), json!(manifest.source_sha256));
    artifact.insert("wasmSha256".to_string(), json!(manifest.wasm_sha256));
    artifact.insert("visibility".to_string(), json!(visibility.as_str()));
    entry.insert("artifact".to_string(), Value::Object(artifact));
    Ok((Value::Object(entry), target_name))
}

fn merge_sessions(
    root: &mut Map<String, Value>,
    sessions: &[String],
    server_names: &[String],
) -> Result<()> {
    let mut map = match root.get("sessions") {
        None | Some(Value::Null) => Map::new(),
        Some(Value::Object(map)) => map.clone(),
        Some(_) => bail!("registry 'sessions' must be a JSON object"),
    };
    for session in sessions {
        let mut allowlist = match map.get(session) {
            None => Vec::new(),
            Some(Value::Array(items)) => items.clone(),
            Some(_) => bail!("registry sessions[{session:?}] must be a JSON array of server names"),
        };
        for server in server_names {
            let present = allowlist
                .iter()
                .any(|item| item.as_str() == Some(server.as_str()));
            if !present {
                allowlist.push(Value::String(server.clone()));
            }
        }
        map.insert(session.clone(), Value::Array(allowlist));
    }
    root.insert("sessions".to_string(), Value::Object(map));
    Ok(())
}

/// Merge the verified artifacts into `root` in memory and return the resulting server
/// entries (one per artifact, in input order). Sessions are updated for the produced server
/// names. Unknown fields on the registry, on matched server entries and on their `artifact`
/// objects are preserved.
fn merge_registry(
    root: &mut Map<String, Value>,
    artifacts: &[limes_tool_contract::VerifiedArtifact],
    opts: &RegisterArgs,
) -> Result<Vec<Value>> {
    let mut servers: Vec<Value> = match root.get("servers") {
        None | Some(Value::Null) => Vec::new(),
        Some(Value::Array(items)) => items.clone(),
        Some(_) => bail!("registry 'servers' must be a JSON array"),
    };
    for entry in &servers {
        if !entry.is_object() {
            bail!("registry 'servers' entries must be JSON objects");
        }
    }
    let mut entries = Vec::with_capacity(artifacts.len());
    let mut names = Vec::with_capacity(artifacts.len());
    for artifact in artifacts {
        let (entry, server_name) = merge_server(&servers, &artifact.manifest, opts)?;
        let existing_index = servers
            .iter()
            .position(|server| artifact_name_of(server) == Some(artifact.manifest.name.as_str()));
        match existing_index {
            Some(index) => servers[index] = entry.clone(),
            None => servers.push(entry.clone()),
        }
        names.push(server_name);
        entries.push(entry);
    }
    root.insert("servers".to_string(), Value::Array(servers));
    if !opts.sessions.is_empty() {
        merge_sessions(root, &opts.sessions, &names)?;
    }
    Ok(entries)
}

struct Plan {
    root: Map<String, Value>,
    entries: Vec<Value>,
}

fn plan_registration(opts: &RegisterArgs) -> Result<Plan> {
    // Verify every artifact before touching the registry, so a broken artifact leaves the
    // file (and any merge state) untouched.
    let mut artifacts = Vec::with_capacity(opts.manifests.len());
    let mut seen_names = BTreeSet::new();
    for path in &opts.manifests {
        let verified = verify_artifact(path)
            .with_context(|| format!("verifying artifact {}", path.display()))?;
        if !seen_names.insert(verified.manifest.name.clone()) {
            bail!(
                "duplicate tool artifact {:?} in one register command",
                verified.manifest.name
            );
        }
        artifacts.push(verified);
    }
    let mut root = match &opts.registry {
        Some(path) => read_registry(path)?,
        None => Map::new(),
    };
    let entries = merge_registry(&mut root, &artifacts, opts)?;
    Ok(Plan { root, entries })
}

fn run_with_plan(opts: &RegisterArgs, plan: &Plan) -> Result<()> {
    if opts.print {
        let entry = plan
            .entries
            .first()
            .context("no server entry was produced")?;
        print!("{}", printed_entry(entry)?);
        return Ok(());
    }
    let path = opts
        .registry
        .as_ref()
        .context("--registry <file> is required unless --print is used")?;
    let bytes = registry_bytes(&plan.root)?;
    write_registry_atomic(path, &bytes)?;
    for entry in &plan.entries {
        let artifact = artifact_name_of(entry).unwrap_or("");
        let server = server_name_of(entry).unwrap_or("");
        println!(
            "registered {artifact} as MCP server {server:?} in {}",
            path.display()
        );
    }
    Ok(())
}

pub fn register_command(args: &[String]) -> Result<()> {
    if args.iter().any(|arg| arg == "--help" || arg == "-h") {
        print!("{USAGE}");
        return Ok(());
    }
    let opts = parse_args(args)?;
    let plan = plan_registration(&opts)?;
    run_with_plan(&opts, &plan)
}

#[cfg(test)]
mod tests {
    use super::*;
    use limes_tool_contract::sha256_bytes;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "limes-toolhost-register-{tag}-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_artifact(dir: &Path, name: &str, version: &str, wasm: &[u8]) -> PathBuf {
        let artifact_dir = dir.join(format!("{name}-{version}"));
        fs::create_dir_all(&artifact_dir).unwrap();
        fs::write(artifact_dir.join("tool.wasm"), wasm).unwrap();
        let manifest = json!({
            "schemaVersion": 1,
            "name": name,
            "version": version,
            "description": format!("{name} description"),
            "entry": "tool.wasm",
            "runtime": "moonrun-v1",
            "inputSchema": {"type": "object", "properties": {"text": {"type": "string"}}},
            "permissions": {"fs": {"read": [], "write": []}},
            "sourceSha256": "a".repeat(64),
            "wasmSha256": sha256_bytes(wasm),
            "builder": {"tool": "limes-forge"}
        });
        let path = artifact_dir.join("tool.manifest.json");
        fs::write(&path, serde_json::to_vec_pretty(&manifest).unwrap()).unwrap();
        path
    }

    fn args(values: &[&str]) -> Vec<String> {
        values.iter().map(|value| value.to_string()).collect()
    }

    /// `values` are written like the CLI invocation; the leading `register` word is the
    /// command main already matched, so the helper strips it.
    fn register(values: &[&str]) -> Result<()> {
        let values = match values.first() {
            Some(&"register") => &values[1..],
            _ => values,
        };
        register_command(&args(values))
    }

    fn read_json(path: &Path) -> Value {
        serde_json::from_str(&fs::read_to_string(path).unwrap()).unwrap()
    }

    #[test]
    fn creates_an_entry_and_session_allowlist() {
        let dir = temp_dir("create");
        let manifest = write_artifact(&dir, "loop_tool", "0.1.0", b"wasm-one");
        let registry = dir.join("mcp.json");
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
            "--url",
            "http://127.0.0.1:9000/mcp",
            "--session",
            "session-b",
        ])
        .unwrap();
        let root = read_json(&registry);
        assert_eq!(root["servers"].as_array().unwrap().len(), 1);
        let entry = &root["servers"][0];
        assert_eq!(entry["name"], "loop_tool");
        assert_eq!(entry["url"], "http://127.0.0.1:9000/mcp");
        assert_eq!(entry["auth_header"], "");
        assert_eq!(entry["credential"], "loop_tool");
        assert_eq!(entry["tools"][0]["name"], "loop_tool");
        assert_eq!(entry["tools"][0]["description"], "loop_tool description");
        assert_eq!(entry["tools"][0]["inputSchema"]["type"], "object");
        assert_eq!(entry["artifact"]["name"], "loop_tool");
        assert_eq!(entry["artifact"]["version"], "0.1.0");
        assert_eq!(entry["artifact"]["runtime"], "moonrun-v1");
        assert_eq!(entry["artifact"]["visibility"], "shared");
        assert_eq!(entry["artifact"]["sourceSha256"], "a".repeat(64));
        assert_eq!(entry["artifact"]["wasmSha256"], sha256_bytes(b"wasm-one"));
        assert!(!entry["artifact"].get("builder").is_some());
        assert_eq!(root["sessions"]["session-b"], json!(["loop_tool"]));
        assert_eq!(root["sessions"].as_object().unwrap().len(), 1);
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn custom_server_name_defaults_credential_and_allowlist_to_it() {
        let dir = temp_dir("server-name");
        let manifest = write_artifact(&dir, "loop_tool", "0.1.0", b"wasm-one");
        let registry = dir.join("mcp.json");
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
            "--url",
            "http://127.0.0.1:9000/mcp",
            "--server",
            "loop_tools",
            "--session",
            "session-b",
        ])
        .unwrap();
        let root = read_json(&registry);
        let entry = &root["servers"][0];
        assert_eq!(entry["name"], "loop_tools");
        assert_eq!(entry["credential"], "loop_tools");
        assert_eq!(entry["tools"][0]["name"], "loop_tool");
        assert_eq!(entry["artifact"]["name"], "loop_tool");
        assert_eq!(root["sessions"]["session-b"], json!(["loop_tools"]));
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn rerunning_is_byte_identical_and_updating_preserves_url_and_credential() {
        let dir = temp_dir("idempotent");
        let manifest = write_artifact(&dir, "loop_tool", "0.1.0", b"wasm-one");
        let registry = dir.join("mcp.json");
        let url = "http://127.0.0.1:9000/mcp";
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
            "--url",
            url,
            "--session",
            "session-b",
        ])
        .unwrap();
        let first = fs::read(&registry).unwrap();
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
            "--url",
            url,
            "--session",
            "session-b",
        ])
        .unwrap();
        assert_eq!(
            first,
            fs::read(&registry).unwrap(),
            "re-run changed the file"
        );

        // Upgrade the artifact's version/digest; omit --url and --session to prove the
        // existing URL and allowlist are preserved.
        let upgraded = write_artifact(&dir, "loop_tool", "0.2.0", b"wasm-two");
        register(&[
            "register",
            upgraded.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
        ])
        .unwrap();
        let root = read_json(&registry);
        assert_eq!(root["servers"].as_array().unwrap().len(), 1);
        let entry = &root["servers"][0];
        assert_eq!(entry["url"], url);
        assert_eq!(entry["credential"], "loop_tool");
        assert_eq!(entry["artifact"]["version"], "0.2.0");
        assert_eq!(entry["artifact"]["wasmSha256"], sha256_bytes(b"wasm-two"));
        assert_eq!(root["sessions"]["session-b"], json!(["loop_tool"]));
        let bytes = fs::read(&registry).unwrap();
        register(&[
            "register",
            upgraded.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
        ])
        .unwrap();
        assert_eq!(
            bytes,
            fs::read(&registry).unwrap(),
            "update re-run changed the file"
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn preserves_unknown_fields_and_other_entries() {
        let dir = temp_dir("preserve");
        let manifest = write_artifact(&dir, "loop_tool", "0.1.0", b"wasm-one");
        let registry = dir.join("mcp.json");
        let seeded = json!({
            "unknown_top": {"keep": [1, 2, 3]},
            "servers": [
                {"name": "legacy", "url": "http://127.0.0.1:1/mcp", "tools": [], "custom": true},
                {
                    "name": "other_tool",
                    "url": "http://127.0.0.1:2/mcp",
                    "auth_header": "",
                    "credential": "other_secret",
                    "tools": [{"name": "other_tool", "description": "x", "inputSchema": {}}],
                    "artifact": {"name": "other_tool", "version": "1.0.0", "extra": "keep"},
                    "note": "keep me"
                }
            ],
            "sessions": {"session-x": ["legacy", "other_tool"]},
            "unknown_bottom": [true]
        });
        fs::write(&registry, serde_json::to_vec_pretty(&seeded).unwrap()).unwrap();
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
            "--url",
            "http://127.0.0.1:9000/mcp",
            "--session",
            "session-b",
        ])
        .unwrap();
        let root = read_json(&registry);
        assert_eq!(root["unknown_top"], seeded["unknown_top"]);
        assert_eq!(root["unknown_bottom"], seeded["unknown_bottom"]);
        assert_eq!(root["servers"][0], seeded["servers"][0]);
        assert_eq!(root["servers"][1], seeded["servers"][1]);
        assert_eq!(
            root["sessions"]["session-x"],
            json!(["legacy", "other_tool"])
        );
        assert_eq!(root["sessions"]["session-b"], json!(["loop_tool"]));
        assert_eq!(root["servers"][2]["artifact"]["name"], "loop_tool");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn updating_an_entry_keeps_its_unknown_fields_credential_url_and_visibility() {
        let dir = temp_dir("update-unknown");
        let manifest = write_artifact(&dir, "loop_tool", "0.2.0", b"wasm-two");
        let registry = dir.join("mcp.json");
        let seeded = json!({
            "servers": [{
                "name": "loop_tools",
                "url": "http://127.0.0.1:9000/old",
                "auth_header": "x-api-key",
                "credential": "custom_secret",
                "tools": [{"name": "loop_tool", "description": "old", "inputSchema": {}}],
                "artifact": {
                    "name": "loop_tool",
                    "version": "0.1.0",
                    "description": "old",
                    "runtime": "moonrun-v1",
                    "sourceSha256": "0".repeat(64),
                    "wasmSha256": "0".repeat(64),
                    "visibility": "session",
                    "keep_artifact": {"a": 1}
                },
                "keep_server": "yes"
            }],
            "sessions": {"session-b": ["loop_tools"]}
        });
        fs::write(&registry, serde_json::to_vec_pretty(&seeded).unwrap()).unwrap();
        // No --url, --server, --visibility, --credential: update in place and keep them.
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
        ])
        .unwrap();
        let root = read_json(&registry);
        let entry = &root["servers"][0];
        assert_eq!(entry["name"], "loop_tools");
        assert_eq!(entry["url"], "http://127.0.0.1:9000/old");
        assert_eq!(entry["auth_header"], "");
        assert_eq!(entry["credential"], "custom_secret");
        assert_eq!(entry["keep_server"], "yes");
        assert_eq!(entry["artifact"]["keep_artifact"], json!({"a": 1}));
        assert_eq!(entry["artifact"]["visibility"], "session");
        assert_eq!(entry["artifact"]["version"], "0.2.0");
        assert_eq!(entry["artifact"]["wasmSha256"], sha256_bytes(b"wasm-two"));
        assert_eq!(root["sessions"]["session-b"], json!(["loop_tools"]));
        assert_eq!(root["servers"].as_array().unwrap().len(), 1);

        // Passing --server naming the existing entry is allowed, and --visibility replaces.
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
            "--server",
            "loop_tools",
            "--visibility",
            "shared",
            "--url",
            "http://127.0.0.1:9000/new",
        ])
        .unwrap();
        let root = read_json(&registry);
        let entry = &root["servers"][0];
        assert_eq!(entry["url"], "http://127.0.0.1:9000/new");
        assert_eq!(entry["artifact"]["visibility"], "shared");
        assert_eq!(entry["artifact"]["keep_artifact"], json!({"a": 1}));
        assert_eq!(entry["keep_server"], "yes");
        assert_eq!(entry["credential"], "custom_secret");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn session_allowlists_merge_and_dedupe() {
        let dir = temp_dir("sessions");
        let manifest = write_artifact(&dir, "loop_tool", "0.1.0", b"wasm-one");
        let registry = dir.join("mcp.json");
        fs::write(
            &registry,
            serde_json::to_vec_pretty(&json!({
                "servers": [],
                "sessions": {
                    "session-a": ["other_tool"],
                    "session-b": ["other_tool", "loop_tool"],
                    "session-c": []
                }
            }))
            .unwrap(),
        )
        .unwrap();
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
            "--url",
            "http://127.0.0.1:9000/mcp",
            "--session",
            "session-a",
            "--session",
            "session-b",
            "--session",
            "session-a",
            "--session",
            "session-c",
            "--session",
            "session-d",
        ])
        .unwrap();
        let root = read_json(&registry);
        assert_eq!(
            root["sessions"]["session-a"],
            json!(["other_tool", "loop_tool"])
        );
        assert_eq!(
            root["sessions"]["session-b"],
            json!(["other_tool", "loop_tool"]),
            "an existing allowlist keeps its order and gets no duplicate"
        );
        assert_eq!(root["sessions"]["session-c"], json!(["loop_tool"]));
        assert_eq!(root["sessions"]["session-d"], json!(["loop_tool"]));
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn multiple_manifests_create_one_entry_each() {
        let dir = temp_dir("multi");
        let first = write_artifact(&dir, "first_tool", "0.1.0", b"wasm-first");
        let second = write_artifact(&dir, "second_tool", "0.1.0", b"wasm-second");
        let registry = dir.join("mcp.json");
        register(&[
            "register",
            first.to_str().unwrap(),
            second.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
            "--url",
            "http://127.0.0.1:9000/mcp",
            "--session",
            "session-b",
        ])
        .unwrap();
        let root = read_json(&registry);
        assert_eq!(root["servers"].as_array().unwrap().len(), 2);
        assert_eq!(root["servers"][0]["name"], "first_tool");
        assert_eq!(root["servers"][1]["name"], "second_tool");
        assert_eq!(root["servers"][0]["artifact"]["name"], "first_tool");
        assert_eq!(root["servers"][1]["artifact"]["name"], "second_tool");
        assert_eq!(root["servers"][0]["tools"].as_array().unwrap().len(), 1);
        assert_eq!(root["servers"][1]["tools"].as_array().unwrap().len(), 1);
        assert_eq!(
            root["sessions"]["session-b"],
            json!(["first_tool", "second_tool"])
        );
        let bytes = fs::read(&registry).unwrap();
        register(&[
            "register",
            first.to_str().unwrap(),
            second.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
            "--url",
            "http://127.0.0.1:9000/mcp",
            "--session",
            "session-b",
        ])
        .unwrap();
        assert_eq!(bytes, fs::read(&registry).unwrap());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn server_name_collisions_are_refused() {
        let dir = temp_dir("collisions");
        let manifest = write_artifact(&dir, "loop_tool", "0.1.0", b"wasm-one");
        let registry = dir.join("mcp.json");

        // A legacy server owns the artifact's default name.
        fs::write(
            &registry,
            serde_json::to_vec_pretty(&json!({
                "servers": [{"name": "loop_tool", "url": "http://127.0.0.1:1/mcp", "tools": []}]
            }))
            .unwrap(),
        )
        .unwrap();
        let before = fs::read(&registry).unwrap();
        let error = format!(
            "{:#}",
            register(&[
                "register",
                manifest.to_str().unwrap(),
                "--registry",
                registry.to_str().unwrap(),
                "--url",
                "http://127.0.0.1:9000/mcp",
            ])
            .unwrap_err()
        );
        assert!(error.contains("legacy MCP server"), "{error}");
        assert_eq!(
            before,
            fs::read(&registry).unwrap(),
            "a refusal changed the registry"
        );

        // A different artifact owns the requested --server name.
        fs::write(
            &registry,
            serde_json::to_vec_pretty(&json!({
                "servers": [{
                    "name": "taken",
                    "url": "http://127.0.0.1:1/mcp",
                    "tools": [],
                    "artifact": {
                        "name": "other_tool", "version": "0.1.0", "description": "x",
                        "runtime": "moonrun-v1", "sourceSha256": "0".repeat(64),
                        "wasmSha256": "0".repeat(64), "visibility": "shared"
                    }
                }]
            }))
            .unwrap(),
        )
        .unwrap();
        let error = format!(
            "{:#}",
            register(&[
                "register",
                manifest.to_str().unwrap(),
                "--registry",
                registry.to_str().unwrap(),
                "--url",
                "http://127.0.0.1:9000/mcp",
                "--server",
                "taken",
            ])
            .unwrap_err()
        );
        assert!(error.contains("already used by artifact"), "{error}");

        // A different --server name cannot rename the entry that already owns the artifact.
        fs::write(
            &registry,
            serde_json::to_vec_pretty(&json!({
                "servers": [{
                    "name": "existing",
                    "url": "http://127.0.0.1:1/mcp",
                    "tools": [],
                    "artifact": {
                        "name": "loop_tool", "version": "0.1.0", "description": "x",
                        "runtime": "moonrun-v1", "sourceSha256": "0".repeat(64),
                        "wasmSha256": "0".repeat(64), "visibility": "shared"
                    }
                }]
            }))
            .unwrap(),
        )
        .unwrap();
        let error = format!(
            "{:#}",
            register(&[
                "register",
                manifest.to_str().unwrap(),
                "--registry",
                registry.to_str().unwrap(),
                "--server",
                "renamed",
            ])
            .unwrap_err()
        );
        assert!(error.contains("does not match"), "{error}");

        // Duplicate artifacts already in a hand-edited registry are refused, not merged.
        fs::write(
            &registry,
            serde_json::to_vec_pretty(&json!({
                "servers": [
                    {"name": "a", "url": "http://127.0.0.1:1/mcp", "tools": [], "artifact": {"name": "loop_tool"}},
                    {"name": "b", "url": "http://127.0.0.1:2/mcp", "tools": [], "artifact": {"name": "loop_tool"}}
                ]
            }))
            .unwrap(),
        )
        .unwrap();
        let error = format!(
            "{:#}",
            register(&[
                "register",
                manifest.to_str().unwrap(),
                "--registry",
                registry.to_str().unwrap(),
                "--url",
                "http://127.0.0.1:9000/mcp",
            ])
            .unwrap_err()
        );
        assert!(error.contains("multiple servers"), "{error}");

        // The same artifact twice in one command is refused.
        let fresh = dir.join("fresh.json");
        let error = format!(
            "{:#}",
            register(&[
                "register",
                manifest.to_str().unwrap(),
                manifest.to_str().unwrap(),
                "--registry",
                fresh.to_str().unwrap(),
                "--url",
                "http://127.0.0.1:9000/mcp",
            ])
            .unwrap_err()
        );
        assert!(error.contains("duplicate tool artifact"), "{error}");
        assert!(!fresh.exists());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_legacy_collision_can_be_avoided_with_another_server_name() {
        let dir = temp_dir("legacy-rename");
        let manifest = write_artifact(&dir, "loop_tool", "0.1.0", b"wasm-one");
        let registry = dir.join("mcp.json");
        fs::write(
            &registry,
            serde_json::to_vec_pretty(&json!({
                "servers": [{"name": "loop_tool", "url": "http://127.0.0.1:1/mcp", "tools": []}]
            }))
            .unwrap(),
        )
        .unwrap();
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
            "--url",
            "http://127.0.0.1:9000/mcp",
            "--server",
            "loop_tools",
            "--session",
            "session-b",
        ])
        .unwrap();
        let root = read_json(&registry);
        assert_eq!(root["servers"].as_array().unwrap().len(), 2);
        assert_eq!(root["servers"][0]["name"], "loop_tool");
        assert_eq!(root["servers"][1]["name"], "loop_tools");
        assert_eq!(root["servers"][1]["artifact"]["name"], "loop_tool");
        assert_eq!(root["sessions"]["session-b"], json!(["loop_tools"]));
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn tampered_or_missing_artifacts_are_refused_without_touching_the_registry() {
        let dir = temp_dir("tampered");
        let manifest = write_artifact(&dir, "loop_tool", "0.1.0", b"wasm-one");
        let registry = dir.join("mcp.json");
        fs::write(&registry, "{\"servers\":[],\"keep\":1}\n").unwrap();
        let before = fs::read(&registry).unwrap();
        let artifact_dir = manifest.parent().unwrap();
        fs::write(artifact_dir.join("tool.wasm"), b"wasm-one-tampered").unwrap();
        let error = format!(
            "{:#}",
            register(&[
                "register",
                manifest.to_str().unwrap(),
                "--registry",
                registry.to_str().unwrap(),
                "--url",
                "http://127.0.0.1:9000/mcp",
            ])
            .unwrap_err()
        );
        assert!(error.contains("digest mismatch"), "{error}");
        assert_eq!(before, fs::read(&registry).unwrap());

        fs::remove_file(artifact_dir.join("tool.wasm")).unwrap();
        let error = format!(
            "{:#}",
            register(&[
                "register",
                manifest.to_str().unwrap(),
                "--registry",
                registry.to_str().unwrap(),
                "--url",
                "http://127.0.0.1:9000/mcp",
            ])
            .unwrap_err()
        );
        assert!(error.contains("resolving tool entry"), "{error}");
        assert_eq!(before, fs::read(&registry).unwrap());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn url_is_required_to_create_and_optional_to_update() {
        let dir = temp_dir("url-rule");
        let manifest = write_artifact(&dir, "loop_tool", "0.1.0", b"wasm-one");
        let registry = dir.join("mcp.json");
        let error = format!(
            "{:#}",
            register(&[
                "register",
                manifest.to_str().unwrap(),
                "--registry",
                registry.to_str().unwrap(),
            ])
            .unwrap_err()
        );
        assert!(error.contains("--url is required"), "{error}");
        assert!(!registry.exists(), "a refused create left a registry file");

        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
            "--url",
            "http://127.0.0.1:9000/mcp",
        ])
        .unwrap();
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
        ])
        .unwrap();
        assert_eq!(
            read_json(&registry)["servers"][0]["url"],
            "http://127.0.0.1:9000/mcp"
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn print_outputs_the_entry_and_writes_nothing() {
        let dir = temp_dir("print");
        let manifest = write_artifact(&dir, "loop_tool", "0.1.0", b"wasm-one");
        let registry = dir.join("never-created.json");
        let opts = parse_args(&args(&[
            manifest.to_str().unwrap(),
            "--print",
            "--url",
            "http://127.0.0.1:9000/mcp",
            "--registry",
            registry.to_str().unwrap(),
            "--session",
            "session-b",
        ]))
        .unwrap();
        let plan = plan_registration(&opts).unwrap();
        let printed = printed_entry(&plan.entries[0]).unwrap();
        let entry: Value = serde_json::from_str(&printed).unwrap();
        assert!(printed.ends_with('\n'));
        assert_eq!(entry["name"], "loop_tool");
        assert_eq!(entry["url"], "http://127.0.0.1:9000/mcp");
        assert_eq!(entry["artifact"]["visibility"], "shared");
        assert!(entry.get("sessions").is_none());
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--print",
            "--url",
            "http://127.0.0.1:9000/mcp",
            "--registry",
            registry.to_str().unwrap(),
            "--session",
            "session-b",
        ])
        .unwrap();
        assert!(!registry.exists(), "--print wrote to --registry");

        // --print on an existing registry previews the merged entry without editing it.
        let existing = dir.join("existing.json");
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--registry",
            existing.to_str().unwrap(),
            "--url",
            "http://127.0.0.1:9000/mcp",
        ])
        .unwrap();
        let before = fs::read(&existing).unwrap();
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--print",
            "--registry",
            existing.to_str().unwrap(),
            "--visibility",
            "session",
        ])
        .unwrap();
        assert_eq!(before, fs::read(&existing).unwrap());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn visibility_defaults_shared_and_is_explicit() {
        let dir = temp_dir("visibility");
        let manifest = write_artifact(&dir, "loop_tool", "0.1.0", b"wasm-one");
        let registry = dir.join("mcp.json");
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
            "--url",
            "http://127.0.0.1:9000/mcp",
            "--session",
            "session-b",
            "--visibility",
            "session",
        ])
        .unwrap();
        assert_eq!(
            read_json(&registry)["servers"][0]["artifact"]["visibility"],
            "session"
        );
        // Re-running without --visibility preserves the existing value.
        register(&[
            "register",
            manifest.to_str().unwrap(),
            "--registry",
            registry.to_str().unwrap(),
        ])
        .unwrap();
        assert_eq!(
            read_json(&registry)["servers"][0]["artifact"]["visibility"],
            "session"
        );
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn cli_validation_names_the_problem() {
        let dir = temp_dir("cli");
        let manifest = write_artifact(&dir, "loop_tool", "0.1.0", b"wasm-one");
        let path = manifest.to_str().unwrap();
        let second = write_artifact(&dir, "second_tool", "0.1.0", b"wasm-two");
        let second_path = second.to_str().unwrap();
        let registry = dir.join("mcp.json");
        let registry = registry.to_str().unwrap();
        for (values, expected) in [
            (vec!["register"], "at least one"),
            (
                vec![
                    "register",
                    path,
                    second_path,
                    "--print",
                    "--url",
                    "http://127.0.0.1:9000/mcp",
                    "--registry",
                    registry,
                ],
                "exactly one",
            ),
            (
                vec!["register", path, "--url", "http://127.0.0.1:9000/mcp"],
                "--registry",
            ),
            (vec!["register", path, "--registry", registry], "--url"),
            (
                vec!["register", path, "--registry", registry, "--url", "ftp://x"],
                "http:// or https://",
            ),
            (
                vec![
                    "register",
                    path,
                    "--registry",
                    registry,
                    "--url",
                    "http://127.0.0.1:9000/mcp",
                    "--visibility",
                    "public",
                ],
                "shared",
            ),
            (
                vec![
                    "register",
                    path,
                    "--registry",
                    registry,
                    "--url",
                    "http://127.0.0.1:9000/mcp",
                    "--server",
                    "bad name",
                ],
                "may only contain",
            ),
            (
                vec![
                    "register",
                    path,
                    "--registry",
                    registry,
                    "--url",
                    "http://127.0.0.1:9000/mcp",
                    "--session",
                    "",
                ],
                "value",
            ),
            (
                vec!["register", path, "--registry", registry, "--url"],
                "needs a value",
            ),
            (vec!["register", path, "--bogus"], "does not take"),
        ] {
            let error = format!("{:#}", register(&values).unwrap_err());
            assert!(error.contains(expected), "{values:?}: {error}");
        }
        // Two manifests with --server cannot name one entry.
        let error = format!(
            "{:#}",
            register(&[
                "register",
                path,
                second_path,
                "--registry",
                registry,
                "--url",
                "http://127.0.0.1:9000/mcp",
                "--server",
                "one",
            ])
            .unwrap_err()
        );
        assert!(error.contains("--server names one entry"), "{error}");
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn a_malformed_registry_is_refused_not_overwritten() {
        let dir = temp_dir("malformed");
        let manifest = write_artifact(&dir, "loop_tool", "0.1.0", b"wasm-one");
        let registry = dir.join("mcp.json");
        fs::write(&registry, "{not json").unwrap();
        let before = fs::read(&registry).unwrap();
        let error = format!(
            "{:#}",
            register(&[
                "register",
                manifest.to_str().unwrap(),
                "--registry",
                registry.to_str().unwrap(),
                "--url",
                "http://127.0.0.1:9000/mcp",
            ])
            .unwrap_err()
        );
        assert!(error.contains("not valid JSON"), "{error}");
        assert_eq!(before, fs::read(&registry).unwrap());

        fs::write(&registry, "[]").unwrap();
        let before = fs::read(&registry).unwrap();
        let error = format!(
            "{:#}",
            register(&[
                "register",
                manifest.to_str().unwrap(),
                "--registry",
                registry.to_str().unwrap(),
                "--url",
                "http://127.0.0.1:9000/mcp",
            ])
            .unwrap_err()
        );
        assert!(error.contains("must be a JSON object"), "{error}");
        assert_eq!(before, fs::read(&registry).unwrap());
        let _ = fs::remove_dir_all(dir);
    }
}
