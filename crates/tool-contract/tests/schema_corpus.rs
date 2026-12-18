// The shared verdict corpus for `schemas/tool-manifest.v1.json` (ADR 0022 §3):
// the builder's schema engine and this verifier must accept and refuse exactly
// the same documents, so nobody owns the format.

use std::path::{Path, PathBuf};

use limes_tool_contract::ToolManifest;

fn corpus_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tests/fixtures/schemas/tool-manifest")
}

fn names(kind: &str) -> Vec<String> {
    let index = corpus_dir().join("index.json");
    let text = std::fs::read_to_string(&index)
        .unwrap_or_else(|error| panic!("reading {}: {error}", index.display()));
    let document: serde_json::Value = serde_json::from_str(&text)
        .unwrap_or_else(|error| panic!("parsing {}: {error}", index.display()));
    document
        .get(kind)
        .and_then(serde_json::Value::as_array)
        .unwrap_or_else(|| panic!("{} has no {kind:?} array", index.display()))
        .iter()
        .map(|item| {
            item.as_str()
                .map(str::to_owned)
                .unwrap_or_else(|| panic!("{}: {kind} must be strings", index.display()))
        })
        .collect()
}

#[test]
fn the_corpus_manifests_the_schema_accepts_load() {
    for name in names("valid") {
        let path = corpus_dir().join("valid").join(&name);
        ToolManifest::load(&path)
            .unwrap_or_else(|error| panic!("{name} must load: {error:#}"));
    }
}

#[test]
fn the_corpus_manifests_the_schema_refuses_are_refused() {
    for name in names("invalid") {
        let path = corpus_dir().join("invalid").join(&name);
        let error = ToolManifest::load(&path)
            .err()
            .unwrap_or_else(|| panic!("{name} must be refused"));
        let message = format!("{error:#}");
        assert!(
            !message.is_empty(),
            "{name} must be refused with a reason"
        );
    }
}

#[test]
fn the_corpus_index_names_only_existing_files() {
    for kind in ["valid", "invalid"] {
        for name in names(kind) {
            let path = corpus_dir().join(kind).join(&name);
            assert!(path.is_file(), "index lists missing file {kind}/{name}");
        }
    }
}
