//! Cross-language parity for the session reader.
//!
//! A session directory has two readers: this crate (the terminal door: `limes sessions`,
//! `show`, `watch`, `say`) and `console/session` in MoonBit (the console API and the browser
//! timeline). They parse the same files and must derive the same record, because a person
//! looking at the terminal and a person looking at the browser are looking at one session.
//!
//! The corpus under `tests/fixtures/sessions/` is the shared contract: every case is a session
//! directory, every case has one golden JSON document under `expected/`, and **both** readers
//! assert they reproduce it (`console/session/parity_test.mbt` is the other half). When both
//! match one golden file they match each other, without either side calling the other.
//!
//! Regenerate the goldens after an intentional change to the record (never to make a red
//! test green without deciding which reader is right):
//!
//! ```sh
//! UPDATE_GOLDEN=1 cargo test -p limes-session --test parity
//! ```
//!
//! The dump shape is test-only: it is the public API's fields, named exactly as the struct
//! fields, so a diff points at the field that drifted.

use std::path::{Path, PathBuf};

use limes_session::Session;
use serde_json::{json, Value};

/// The corpus, shared with the MoonBit tests.
fn corpus_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tests/fixtures/sessions")
}

/// Every session directory in the corpus, sorted by name. `expected/` holds the goldens.
fn cases(root: &Path) -> Vec<(String, PathBuf)> {
    let mut cases = Vec::new();
    for entry in std::fs::read_dir(root).expect("the session corpus must exist") {
        let entry = entry.expect("a readable corpus entry");
        let path = entry.path();
        if !path.is_dir() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().to_string();
        if name == "expected" {
            continue;
        }
        cases.push((name, path));
    }
    cases.sort_by(|a, b| a.0.cmp(&b.0));
    cases
}

/// One session, as the parity corpus records it: the public API's fields per type.
fn dump(session: &Session) -> Value {
    let meta = session.meta();
    let tasks: Vec<Value> = session
        .tasks()
        .into_iter()
        .map(|task| {
            json!({
                "id": task.id,
                "kind": task.kind,
                "harness": task.harness,
                "at": task.at,
                "state": task.state,
                "output": task.output,
            })
        })
        .collect();
    let timeline: Vec<Value> = session
        .timeline(None)
        .into_iter()
        .map(|event| {
            json!({
                "seq": event.seq,
                "kind": event.kind.as_str(),
                "detail": event.detail,
                "at": event.at,
            })
        })
        .collect();
    json!({
        "id": session.id(),
        "meta": {
            "session": meta.session,
            "task": meta.task,
            "turns": meta.turns,
            "in_tokens": meta.in_tokens,
            "out_tokens": meta.out_tokens,
            "cached_tokens": meta.cached_tokens,
            "cost_usd": meta.cost_usd,
            "status": meta.status,
            "started": meta.started,
            "finished": meta.finished,
            "summary": meta.summary,
            "harness": meta.harness,
            "component_sha256": meta.component_sha256,
        },
        "running": session.is_running(),
        "tasks": tasks,
        "timeline": timeline,
    })
}

#[test]
fn the_rust_reader_matches_the_shared_session_corpus() {
    let root = corpus_root();
    let expected_dir = root.join("expected");
    let cases = cases(&root);
    assert!(
        cases.len() >= 5,
        "the corpus must hold every fixture case, found {}",
        cases.len()
    );
    let update = std::env::var_os("UPDATE_GOLDEN").is_some();
    let mut failures = Vec::new();
    for (name, dir) in cases {
        let session = Session::open(&dir).expect("open a corpus session");
        let actual = dump(&session);
        let expected_path = expected_dir.join(format!("{name}.json"));
        if update {
            std::fs::create_dir_all(&expected_dir).expect("create the golden directory");
            let text = serde_json::to_string_pretty(&actual).expect("serialize the record");
            std::fs::write(&expected_path, format!("{text}\n")).expect("write the golden");
            continue;
        }
        let text = std::fs::read_to_string(&expected_path).unwrap_or_else(|_| {
            panic!(
                "missing golden {} — regenerate with \
                 UPDATE_GOLDEN=1 cargo test -p limes-session --test parity",
                expected_path.display()
            )
        });
        let expected: Value = serde_json::from_str(&text).expect("parse the golden");
        if actual != expected {
            failures.push(format!("{name}\n  expected: {expected}\n  actual:   {actual}"));
        }
    }
    assert!(
        failures.is_empty(),
        "the Rust reader drifted from the shared session corpus:\n{}",
        failures.join("\n")
    );
}
