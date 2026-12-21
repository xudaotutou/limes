///|
/// Model-declared artifacts (P1a): the optional manifest a model writes to
/// `<work>/outputs/artifacts.json`. The snapshot reads it tolerantly: a missing, symlinked,
/// oversized or malformed manifest simply declares nothing; individual bad entries are
/// skipped. Only paths that resolve to regular non-symlink files inside the workspace
/// copy become declarations, and the manifest file itself is never an artifact.
///
/// Shape: `{"version":1,"artifacts":[{"path":"outputs/report.md","title":"Final report"},
/// {"path":"analysis/data.csv"}]}`. `version`, when present, must be the integer 1.
/// Duplicate declared paths keep the first entry. `title` is trimmed; an empty title
/// falls back to the basename, and a title longer than 200 bytes skips the entry.

///|
/// The manifest file name under `outputs/`.
pub let artifacts_manifest_file : String = "artifacts.json"

///|
/// Maximum manifest size (256 KiB); a larger manifest is ignored without error.
pub let max_artifact_manifest_bytes : Int64 = 262144

///|
/// Maximum declared title length in UTF-8 bytes; a longer declared title skips the entry.
pub let max_declared_title_bytes : Int32 = 200

///|
/// One accepted manifest declaration: a normalized workspace-relative path, its resolved
/// title, and the absolute regular file path (already checked to be inside the workspace
/// copy, with no symlink component).
priv struct DeclaredArtifact {
  path : String
  title : String
  abs : String
}

///|
/// The manifest path for a session: `<home>/ephemeral/<session>/work/outputs/artifacts.json`.
fn artifact_manifest_path(home : String, session : String) -> String {
  join_path(
    join_path(work_dir(home, session), "outputs"),
    artifacts_manifest_file,
  )
}

///|
/// Resolve the declared title for one entry. `None` means the entry is malformed (a
/// non-string, non-null title or a title over the byte cap) and is skipped.
fn declared_artifact_title(
  entry : Map[String, @json.Json],
  path : String,
) -> String? {
  let default_title = basename_of(path)
  match entry.get("title") {
    None => Some(default_title)
    Some(@json.Json::Null) => Some(default_title)
    Some(@json.Json::String(value)) => {
      let trimmed = value.trim().to_owned()
      if trimmed.length() == 0 {
        Some(default_title)
      } else if bytes_len(trimmed) > max_declared_title_bytes {
        None
      } else {
        Some(trimmed)
      }
    }
    Some(_) => None
  }
}

///|
/// Read and validate the optional manifest for a session. Never fails: a missing,
/// non-regular, symlinked, oversized, unreadable or malformed manifest yields `[]`, as do
/// individual invalid entries. Accepted declarations are capped at `limits.max_artifacts`
/// (the final snapshot count limit still applies afterwards).
async fn read_declared_artifacts(
  home : String,
  session : String,
  limits : FileLimits,
) -> Array[DeclaredArtifact] {
  let root = work_dir(home, session)
  let manifest_abs = artifact_manifest_path(home, session)
  let manifest_kind = @fs.kind(manifest_abs, follow_symlink=false) catch {
    _ => return []
  }
  match manifest_kind {
    Regular => ()
    _ => return []
  }
  let manifest_size = @fs.file_size(manifest_abs) catch { _ => return [] }
  if manifest_size > max_artifact_manifest_bytes {
    return []
  }
  let text = @fs.read_text(manifest_abs) catch { _ => return [] }
  let parsed = @json.parse(text) catch { _ => return [] }
  let fields = match parsed {
    @json.Json::Object(fields) => fields
    _ => return []
  }
  match fields.get("version") {
    None => ()
    Some(@json.Json::Number(value, ..)) => if value != 1.0 { return [] }
    Some(_) => return []
  }
  let items = match fields.get("artifacts") {
    Some(@json.Json::Array(items)) => items
    _ => return []
  }
  let manifest_path = "outputs/" + artifacts_manifest_file
  let accepted : Array[DeclaredArtifact] = []
  let seen : Map[String, Bool] = Map([])
  for item in items {
    if accepted.length() >= limits.max_artifacts {
      break
    }
    let entry = match item {
      @json.Json::Object(fields) => fields
      _ => continue
    }
    let raw_path = match entry.get("path") {
      Some(@json.Json::String(value)) => value
      _ => continue
    }
    let path = match normalize_relative_path(raw_path) {
      Ok(value) => value
      Err(_) => continue
    }
    if path == manifest_path {
      continue
    }
    match seen.get(path) {
      Some(_) => continue
      None => ()
    }
    let title = match declared_artifact_title(entry, path) {
      Some(value) => value
      None => continue
    }
    // The first structurally valid entry for a path claims it, even if its file is
    // missing; a later duplicate does not resurrect it.
    seen.set(path, true)
    let abs = match
      resolve_regular_under(
        root,
        path,
        "declared artifact " + debug_quote(path),
      ) {
      Ok(value) => value
      Err(_) => continue
    }
    accepted.push(DeclaredArtifact::{ path, title, abs, })
  }
  accepted
}
