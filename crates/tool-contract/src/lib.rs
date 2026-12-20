use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use sha2::{Digest, Sha256};
use std::fs;
use std::path::{Path, PathBuf};

/// The only ABI this first version accepts.
pub const RUNTIME: &str = "moonrun-v1";
pub const MAX_OUTPUT_BYTES: usize = 1 << 20;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ToolManifest {
    pub schema_version: u32,
    pub name: String,
    pub version: String,
    pub description: String,
    pub entry: String,
    pub runtime: String,
    #[serde(default)]
    pub input_schema: Value,
    #[serde(default)]
    pub permissions: Value,
    pub source_sha256: String,
    pub wasm_sha256: String,
    #[serde(default)]
    pub builder: Option<Value>,
}

#[derive(Debug)]
pub struct ToolOutcome {
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
    pub timed_out: bool,
}

/// A manifest whose entry has been proven to live inside the manifest's directory and to
/// hash to `wasmSha256`. The runner and the operator's `register` helper both call
/// [`verify_artifact`], so "the toolhost can run it" and "the console may register it" mean
/// the same thing (ADR 0017 §4).
#[derive(Debug, Clone)]
pub struct VerifiedArtifact {
    pub manifest: ToolManifest,
    pub manifest_path: PathBuf,
    /// Canonical path of the verified entry, safe to hand to the runtime.
    pub entry_path: PathBuf,
}

pub fn sha256_bytes(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for byte in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{byte:02x}");
    }
    out
}

pub fn sha256_file(path: &Path) -> Result<String> {
    let bytes = fs::read(path).with_context(|| format!("reading {}", path.display()))?;
    Ok(sha256_bytes(&bytes))
}

/// The schema's name rule: `^[a-z][a-z0-9_.-]{0,63}$`.
fn validate_name(name: &str) -> Result<()> {
    let mut characters = name.chars();
    match characters.next() {
        Some(first) if first.is_ascii_lowercase() => {}
        _ => bail!("tool name must start with a lowercase ASCII letter"),
    }
    if name.chars().count() > 64 {
        bail!("tool name must be at most 64 characters");
    }
    for character in characters {
        if !(character.is_ascii_lowercase()
            || character.is_ascii_digit()
            || matches!(character, '_' | '-' | '.'))
        {
            bail!("tool name may only contain lowercase ASCII letters, digits, '.', '_' or '-'");
        }
    }
    Ok(())
}

/// The schema's entry rule: a relative path ending in `.wasm` with no `..`.
fn safe_entry(entry: &str) -> bool {
    !entry.is_empty()
        && !entry.starts_with('/')
        && !entry.contains("..")
        && entry.ends_with(".wasm")
}

/// The schema's digest rule: exactly 64 lowercase hex characters.
fn is_lower_hex_64(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_hexdigit() && !byte.is_ascii_uppercase())
}

impl ToolManifest {
    pub fn load(path: &Path) -> Result<Self> {
        let text = fs::read_to_string(path)
            .with_context(|| format!("reading manifest {}", path.display()))?;
        let manifest: Self = serde_json::from_str(&text)
            .with_context(|| format!("parsing manifest {}", path.display()))?;
        manifest.validate()?;
        Ok(manifest)
    }

    pub fn validate(&self) -> Result<()> {
        // These rules mirror `schemas/tool-manifest.v1.json` exactly; the fixture
        // corpus in `tests/fixtures/schemas/tool-manifest/` pins this parser and
        // the builder's schema engine to the same verdicts (ADR 0022 §3).
        if self.schema_version != 1 {
            bail!(
                "unsupported tool manifest schemaVersion {}",
                self.schema_version
            );
        }
        validate_name(&self.name)?;
        if self.version.is_empty() {
            bail!("tool manifest version must not be empty");
        }
        if !safe_entry(&self.entry) {
            bail!("tool entry must be a relative path ending in .wasm without '..'");
        }
        if self.runtime != RUNTIME {
            bail!(
                "unsupported tool runtime {:?}; expected {RUNTIME}",
                self.runtime
            );
        }
        if !self.input_schema.is_object() {
            bail!("tool inputSchema must be a JSON object");
        }
        if !self.permissions.is_object() {
            bail!("tool permissions must be a JSON object");
        }
        if let Some(permissions) = self.permissions.as_object() {
            for key in permissions.keys() {
                if !matches!(key.as_str(), "fs" | "net" | "env" | "process") {
                    bail!(
                        "tool permissions may only name fs, net, env and process (got {key:?})"
                    );
                }
            }
        }
        if !is_lower_hex_64(&self.source_sha256) {
            bail!("tool manifest sourceSha256 must be 64 lowercase hex characters");
        }
        if !is_lower_hex_64(&self.wasm_sha256) {
            bail!("tool manifest wasmSha256 must be 64 lowercase hex characters");
        }
        if let Some(builder) = &self.builder {
            if !builder.is_object() {
                bail!("tool manifest builder must be a JSON object");
            }
        }
        Ok(())
    }

    pub fn entry_path(&self, manifest_path: &Path) -> Result<PathBuf> {
        let dir = manifest_path.parent().unwrap_or_else(|| Path::new("."));
        let path = dir.join(&self.entry);
        Ok(path)
    }
}

/// Load one manifest and verify its artifact exactly as the runner does: the entry must
/// resolve to a path inside the manifest's directory (a symlink may not escape it) and its
/// bytes must match `wasmSha256`. A broken or tampered artifact never reaches the runtime or
/// the registry.
pub fn verify_artifact(manifest_path: &Path) -> Result<VerifiedArtifact> {
    let manifest = ToolManifest::load(manifest_path)?;
    let entry = manifest.entry_path(manifest_path)?;
    let canonical_manifest_dir = manifest_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .canonicalize()
        .with_context(|| format!("resolving {}", manifest_path.display()))?;
    let canonical_entry = entry
        .canonicalize()
        .with_context(|| format!("resolving tool entry {}", entry.display()))?;
    if !canonical_entry.starts_with(&canonical_manifest_dir) {
        bail!("tool entry escaped its artifact directory");
    }
    let actual = sha256_file(&canonical_entry)?;
    if actual != manifest.wasm_sha256 {
        bail!(
            "tool digest mismatch: manifest says {}, entry is {}",
            manifest.wasm_sha256,
            actual
        );
    }
    Ok(VerifiedArtifact {
        manifest,
        manifest_path: manifest_path.to_path_buf(),
        entry_path: canonical_entry,
    })
}

/// Translate the manifest's requested permissions into the exact policy document
/// consumed by `moonrun`. Omitted domains are empty/deny-all.
pub fn moonrun_policy(permissions: &Value) -> Result<Value> {
    let object = permissions
        .as_object()
        .context("manifest permissions must be a JSON object")?;
    let mut policy = Map::new();
    let fs = object.get("fs").cloned().unwrap_or_else(|| json!({}));
    let net = object.get("net").cloned().unwrap_or_else(|| json!({}));
    let env = object.get("env").cloned().unwrap_or_else(|| json!({}));
    let process = object.get("process").cloned().unwrap_or_else(|| json!({}));
    policy.insert("fs".to_string(), fs);
    policy.insert("net".to_string(), net);
    policy.insert("env".to_string(), env);
    policy.insert("process".to_string(), process);
    Ok(Value::Object(policy))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn policy_is_deny_by_default_when_domains_are_omitted() {
        let policy = moonrun_policy(&json!({})).unwrap();
        assert_eq!(policy["fs"], json!({}));
        assert_eq!(policy["net"], json!({}));
        assert_eq!(policy["env"], json!({}));
        assert_eq!(policy["process"], json!({}));
    }

    #[test]
    fn policy_carries_requested_permissions_through() {
        let policy = moonrun_policy(&json!({
            "fs": {"read": ["."], "write": []},
            "net": {"connect": ["example.com:443"]},
            "process": {"spawn": false}
        }))
        .unwrap();
        assert_eq!(policy["fs"]["read"], json!(["."]));
        assert_eq!(policy["net"]["connect"], json!(["example.com:443"]));
        assert_eq!(policy["process"]["spawn"], json!(false));
    }

    #[test]
    fn manifest_rejects_entry_traversal() {
        let mut manifest = ToolManifest {
            schema_version: 1,
            name: "safe_tool".into(),
            version: "0.1.0".into(),
            description: "x".into(),
            entry: "../escape.wasm".into(),
            runtime: RUNTIME.into(),
            input_schema: json!({"type": "object"}),
            permissions: json!({}),
            source_sha256: "0".repeat(64),
            wasm_sha256: "0".repeat(64),
            builder: None,
        };
        assert!(manifest.validate().is_err());
        manifest.entry = "tool.wasm".into();
        assert!(manifest.validate().is_ok());
    }

    #[test]
    fn digest_is_lowercase_hex() {
        let digest = sha256_bytes(b"hello");
        assert_eq!(digest.len(), 64);
        assert!(digest
            .chars()
            .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase()));
    }

    fn artifact_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "limes-tool-contract-{tag}-{}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn write_manifest(dir: &Path, wasm: &[u8]) -> PathBuf {
        let manifest = ToolManifest {
            schema_version: 1,
            name: "verified_tool".into(),
            version: "0.1.0".into(),
            description: "x".into(),
            entry: "tool.wasm".into(),
            runtime: RUNTIME.into(),
            input_schema: json!({"type": "object"}),
            permissions: json!({}),
            source_sha256: "0".repeat(64),
            wasm_sha256: sha256_bytes(wasm),
            builder: None,
        };
        fs::write(dir.join("tool.wasm"), wasm).unwrap();
        let path = dir.join("tool.manifest.json");
        fs::write(&path, serde_json::to_vec_pretty(&manifest).unwrap()).unwrap();
        path
    }

    #[test]
    fn verify_artifact_accepts_a_matching_entry() {
        let dir = artifact_dir("ok");
        let path = write_manifest(&dir, b"wasm-bytes");
        let verified = verify_artifact(&path).unwrap();
        assert_eq!(verified.manifest.name, "verified_tool");
        assert_eq!(verified.entry_path, dir.join("tool.wasm").canonicalize().unwrap());
        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn verify_artifact_rejects_a_tampered_entry() {
        let dir = artifact_dir("tampered");
        let path = write_manifest(&dir, b"wasm-bytes");
        fs::write(dir.join("tool.wasm"), b"wasm-bytes-plus").unwrap();
        let error = format!("{:#}", verify_artifact(&path).unwrap_err());
        assert!(error.contains("digest mismatch"), "{error}");
        let _ = fs::remove_dir_all(dir);
    }

    #[cfg(unix)]
    #[test]
    fn verify_artifact_rejects_an_entry_that_escapes_by_symlink() {
        let dir = artifact_dir("escape");
        let outside = std::env::temp_dir().join(format!(
            "limes-tool-contract-outside-{}.wasm",
            std::process::id()
        ));
        fs::write(&outside, b"wasm-bytes").unwrap();
        let path = write_manifest(&dir, b"wasm-bytes");
        fs::remove_file(dir.join("tool.wasm")).unwrap();
        std::os::unix::fs::symlink(&outside, dir.join("tool.wasm")).unwrap();
        let error = format!("{:#}", verify_artifact(&path).unwrap_err());
        assert!(error.contains("escaped its artifact directory"), "{error}");
        let _ = fs::remove_file(&outside);
        let _ = fs::remove_dir_all(dir);
    }
}
