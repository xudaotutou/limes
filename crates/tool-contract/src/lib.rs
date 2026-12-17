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
#[serde(rename_all = "camelCase")]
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

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ToolConfig {
    pub name: String,
    pub version: String,
    pub description: String,
    /// Source path inside the tool directory (`src/main.mbtx` by default).
    #[serde(default = "default_source")]
    pub entry: String,
    #[serde(default)]
    pub input_schema: Value,
    #[serde(default)]
    pub permissions: Value,
}

fn default_source() -> String {
    "src/main.mbtx".to_string()
}

#[derive(Debug)]
pub struct ToolOutcome {
    pub exit_code: i32,
    pub stdout: String,
    pub stderr: String,
    pub timed_out: bool,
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
        if self.schema_version != 1 {
            bail!(
                "unsupported tool manifest schemaVersion {}",
                self.schema_version
            );
        }
        if self.runtime != RUNTIME {
            bail!(
                "unsupported tool runtime {:?}; expected {RUNTIME}",
                self.runtime
            );
        }
        if self.name.is_empty()
            || !self.name.chars().all(|c| {
                c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, '_' | '-' | '.')
            })
        {
            bail!("tool name must be lowercase ASCII letters, digits, '.', '_' or '-'");
        }
        if self.entry.starts_with('/') || self.entry.contains("..") {
            bail!("tool entry must be a relative path without '..'");
        }
        if self.wasm_sha256.len() != 64 || self.source_sha256.len() != 64 {
            bail!("manifest digest fields must be 64 lowercase hex characters");
        }
        Ok(())
    }

    pub fn entry_path(&self, manifest_path: &Path) -> Result<PathBuf> {
        let dir = manifest_path.parent().unwrap_or_else(|| Path::new("."));
        let path = dir.join(&self.entry);
        Ok(path)
    }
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

/// Build a manifest from `tool.json` and a compiled Wasm file.
pub fn manifest_from_config(
    config: &ToolConfig,
    artifact_dir: &Path,
    wasm_path: &Path,
    source_path: &Path,
) -> Result<ToolManifest> {
    let wasm_sha256 = sha256_file(wasm_path)?;
    let source_sha256 = sha256_file(source_path)?;
    Ok(ToolManifest {
        schema_version: 1,
        name: config.name.clone(),
        version: config.version.clone(),
        description: config.description.clone(),
        entry: "tool.wasm".to_string(),
        runtime: RUNTIME.to_string(),
        input_schema: config.input_schema.clone(),
        permissions: config.permissions.clone(),
        source_sha256,
        wasm_sha256,
        builder: Some(json!({
            "tool": "limes-forge",
            "artifactDir": artifact_dir.display().to_string(),
        })),
    })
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
}
