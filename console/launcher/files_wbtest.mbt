///|
/// Whitebox tests for the session file store (`files.mbt`): path normalization,
/// limits, upload staging, source materialization, workspace reads/previews, artifact
/// snapshots and the K8s workspace volume. Temp directories only; no Docker, no
/// network, deterministic assertions.

// --- shared test helpers --------------------------------------------------------------

///|
async fn fh_home(prefix : String) -> String {
  let root = temp_root(prefix)
  let home = join_path(root, "home")
  @fs.mkdir(home, permission=0o700, recursive=true, allow_existing=true) catch {
    error => fail("could not create test home: " + error.to_string())
  }
  home
}

///|
async fn fh_exists(path : String) -> Bool {
  @fs.exists(path) catch {
    _ => false
  }
}

///|
async fn fh_mkdir(path : String) -> Unit {
  @fs.mkdir(path, permission=0o700, recursive=true, allow_existing=true) catch {
    error => fail("could not create " + path + ": " + error.to_string())
  }
}

///|
async fn fh_write_text_file(path : String, content : String) -> Unit {
  let parent = match path_parent(path, host_platform()) {
    Some(value) => value
    None => ""
  }
  if parent.length() > 0 {
    fh_mkdir(parent)
  }
  @fs.write_text(path, content, create_mode=CreateOrTruncate, permission=0o600) catch {
    error => fail("could not write " + path + ": " + error.to_string())
  }
}

///|
async fn fh_write_bytes_file(path : String, bytes : Bytes) -> Unit {
  let parent = match path_parent(path, host_platform()) {
    Some(value) => value
    None => ""
  }
  if parent.length() > 0 {
    fh_mkdir(parent)
  }
  @fs.write_binary(path, bytes, create_mode=CreateOrTruncate, permission=0o600) catch {
    error => fail("could not write " + path + ": " + error.to_string())
  }
}

///|
async fn fh_read_text_file(path : String) -> String {
  @fs.read_text(path) catch {
    error => fail("could not read " + path + ": " + error.to_string())
  }
}

///|
async fn fh_read_bytes_file(path : String) -> Bytes {
  @fs.read_binary(path) catch {
    error => fail("could not read " + path + ": " + error.to_string())
  }
}

///|
async fn fh_stage(
  home : String,
  name : String,
  bytes : Bytes,
  limits : FileLimits,
) -> UploadInfo {
  let declared = sha256_hex(bytes)
  let ticket = match
    upload_begin(home, name, bytes.length().to_int64(), Some(declared), limits) {
    Ok(value) => value
    Err(error) => fail("upload_begin failed: " + error)
  }
  if bytes.length() > 0 {
    match upload_append(home, ticket.upload_id, bytes, limits) {
      Ok(_) => ()
      Err(error) => fail("upload_append failed: " + error)
    }
  }
  match upload_finish(home, ticket.upload_id, limits) {
    Ok(value) => value
    Err(error) => fail("upload_finish failed: " + error)
  }
}

///|
fn fh_ticket_for(session : String) -> LaunchRecord {
  LaunchRecord::{
    ts: now_seconds(),
    session,
    backend: "socket",
    task: "files test",
    containers: [],
    owner: None,
    model_endpoint: None,
    human_claim: None,
    stopped_at: None,
    runtime: None,
    request_id: None,
    project_id: None,
  }
}

///|
fn fh_launch(home : String, session : String, stopped : Bool) -> Unit raise {
  let record = fh_ticket_for(session)
  let record = if stopped {
    LaunchRecord::{
      ts: record.ts,
      session: record.session,
      backend: record.backend,
      task: record.task,
      containers: record.containers,
      owner: record.owner,
      model_endpoint: record.model_endpoint,
      human_claim: record.human_claim,
      stopped_at: Some(now_seconds()),
      runtime: record.runtime,
      request_id: record.request_id,
      project_id: None,
    }
  } else {
    record
  }
  match append_launch(home, record) {
    Ok(_) => ()
    Err(error) => fail("append_launch failed: " + error)
  }
}

///|
async fn fh_meta(home : String, session : String, status : String) -> Unit {
  fh_write_text_file(
    join_path(session_dir_path(home, session), "meta.json"),
    "{\"session\":\"" +
    session +
    "\",\"status\":\"" +
    status +
    "\",\"task\":\"t\",\"started\":\"epoch:1\"}",
  )
}

///|
async fn fh_rewrite_expiry(
  home : String,
  upload_id : String,
  expires_at : Int64,
) -> Unit {
  let meta = match load_upload_meta(home, upload_id) {
    Ok(Some(value)) => value
    _ => fail("test upload metadata missing for " + upload_id)
  }
  let expired = UploadMeta::{
    upload_id: meta.upload_id,
    name: meta.name,
    size: meta.size,
    sha256: meta.sha256,
    state: meta.state,
    bytes: meta.bytes,
    created_at: meta.created_at,
    expires_at,
  }
  match
    write_text_private_atomic(
      join_path(upload_dir(home, upload_id), "meta.json"),
      upload_meta_to_json(expired).stringify(),
    ) {
    Ok(_) => ()
    Err(error) => fail("could not rewrite upload expiry: " + error)
  }
}

///|
fn fh_error_of(result : Result[String, String]) -> String raise {
  match result {
    Ok(value) => fail("expected an error, got Ok(" + value + ")")
    Err(error) => error
  }
}

///|
fn fh_check_error(
  result : Result[String, String],
  predicate : (String) -> Bool,
  label : String,
) -> Unit raise {
  let error = fh_error_of(result)
  check(predicate(error), label + " (got: " + error + ")")
}

// --- path normalization and identifiers -----------------------------------------------

///|
test "files: normalize_relative_path accepts ordinary relative paths unchanged" {
  for
    accepted in [
      "a.txt", "docs/note.txt", "a/b/c/d.txt", ".gitignore", "Dockerfile", "weird name-1.txt",
      "dot.dir/file", "sources/docs/requirements.pdf",
    ] {
    match normalize_relative_path(accepted) {
      Ok(normalized) =>
        if normalized != accepted {
          fail("normalizer changed " + accepted + " to " + normalized)
        }
      Err(error) =>
        fail("expected " + accepted + " to normalize, got: " + error)
    }
  }
  // 16 segments and a 255-byte segment are still allowed.
  let sixteen = "a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p"
  check(normalize_relative_path(sixteen) is Ok(_), "16 segments allowed")
  let long_segment = StringBuilder()
  for _ in 0..<255 {
    long_segment.write_char('x')
  }
  let long_segment = long_segment.to_string()
  check(
    normalize_relative_path(long_segment) is Ok(_),
    "255-byte segment allowed",
  )
}

///|
test "files: normalize_relative_path rejects traversal, separators and bounds" {
  let rejects = [
    "", "/", "/etc/passwd", "docs/", "docs//note.txt", ".", "..", "./note.txt", "docs/./note.txt",
    "docs/../note.txt", "docs\\note.txt", "C:note.txt", "docs/note:txt", "a\u{0}b",
    "line\nbreak", "tab\tname", "a/b/c/d/e/f/g/h/i/j/k/l/m/n/o/p/q",
  ]
  for raw in rejects {
    let error = fh_error_of(normalize_relative_path(raw))
    check(
      is_invalid_path_error(error),
      "invalid path marker for " + debug_quote(raw) + " (got: " + error + ")",
    )
  }
  let overlong_segment = StringBuilder()
  for _ in 0..<256 {
    overlong_segment.write_char('x')
  }
  fh_check_error(
    normalize_relative_path(overlong_segment.to_string()),
    is_invalid_path_error,
    "256-byte segment rejected",
  )
  let overlong_path = StringBuilder()
  for index in 0..<5 {
    if index > 0 {
      overlong_path.write_char('/')
    }
    for _ in 0..<240 {
      overlong_path.write_char('p')
    }
  }
  fh_check_error(
    normalize_relative_path(overlong_path.to_string()),
    is_invalid_path_error,
    "path over 1024 bytes rejected",
  )
}

///|
test "files: sha256_hex and random ids" {
  @debug.assert_eq(
    sha256_hex(b""),
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  )
  @debug.assert_eq(
    sha256_hex(b"abc"),
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  )
  let first = random_id("up_")
  let second = random_id("up_")
  check(is_valid_upload_id(first), "random upload id is valid")
  check(is_valid_upload_id(second), "second random upload id is valid")
  check(first != second, "two random ids differ")
  check(is_valid_source_id("src_" + first[3:].to_owned()), "source id valid")
  check(
    is_valid_artifact_id("art_" + first[3:].to_owned()),
    "artifact id valid",
  )
  check(!is_valid_upload_id("up_ABCDEF"), "uppercase hex rejected")
  check(!is_valid_upload_id("up_123"), "short id rejected")
  check(
    !is_valid_upload_id("xx_" + first[3:].to_owned()),
    "wrong prefix rejected",
  )
  check(!is_valid_upload_id("up_../../etc/passwd"), "path never an id")
  check(!is_valid_upload_id(""), "empty id rejected")
  check(!is_valid_prefixed_id("abc", "ab"), "short generic id rejected")
}

///|
test "files: error marker predicates are disjoint" {
  check(is_preview_unsupported("unsupported-preview: nope"), "415 marker")
  check(
    !is_preview_too_large("unsupported-preview: nope"),
    "not 413 for unsupported",
  )
  check(is_preview_too_large("preview-too-large: big"), "preview 413 marker")
  check(is_too_large_error("preview-too-large: big"), "preview counts as 413")
  check(is_too_large_error("too large: big"), "too large marker")
  check(is_conflict_error("conflict: dup"), "conflict marker")
  check(is_not_found_error("not found: upload \"up_x\""), "not found marker")
  check(is_invalid_path_error("invalid path: bad"), "invalid path marker")
  check(!is_conflict_error("not found: upload"), "markers do not overlap")
}

// --- limits ---------------------------------------------------------------------------

///|
test "files: FileLimits defaults, env parsing and errors" {
  let defaults = match FileLimits::from_env(fn(_name) { None }) {
    Ok(value) => value
    Err(error) => fail("default limits failed: " + error)
  }
  @debug.assert_eq(defaults.max_upload_bytes, 33554432L)
  @debug.assert_eq(defaults.max_session_source_bytes, 134217728L)
  @debug.assert_eq(defaults.max_sources, 200)
  @debug.assert_eq(defaults.max_artifact_bytes, 33554432L)
  @debug.assert_eq(defaults.max_artifacts, 200)
  @debug.assert_eq(defaults.upload_ttl_seconds, 3600L)
  @debug.assert_eq(defaults.max_preview_bytes, 2097152L)
  @debug.assert_eq(defaults.max_tree_entries, 2000)
  @debug.assert_eq(defaults.max_tree_depth, 8)

  let env : Map[String, String] = Map([])
  env.set("LIMES_MAX_UPLOAD_BYTES", "1024")
  env.set("LIMES_MAX_SESSION_SOURCE_BYTES", "2048")
  env.set("LIMES_MAX_SOURCES", "7")
  env.set("LIMES_MAX_ARTIFACT_BYTES", "4096")
  env.set("LIMES_MAX_ARTIFACTS", "9")
  env.set("LIMES_UPLOAD_TTL_SECONDS", "60")
  env.set("LIMES_MAX_PREVIEW_BYTES", "512")
  env.set("LIMES_MAX_TREE_ENTRIES", "11")
  env.set("LIMES_MAX_TREE_DEPTH", "3")
  env.set("LIMES_MAX_SOURCES_UNUSED", "ignored")
  let get = fn(name : String) -> String? { env.get(name) }
  let parsed = match FileLimits::from_env(get) {
    Ok(value) => value
    Err(error) => fail("custom limits failed: " + error)
  }
  @debug.assert_eq(parsed.max_upload_bytes, 1024L)
  @debug.assert_eq(parsed.max_session_source_bytes, 2048L)
  @debug.assert_eq(parsed.max_sources, 7)
  @debug.assert_eq(parsed.max_artifact_bytes, 4096L)
  @debug.assert_eq(parsed.max_artifacts, 9)
  @debug.assert_eq(parsed.upload_ttl_seconds, 60L)
  @debug.assert_eq(parsed.max_preview_bytes, 512L)
  @debug.assert_eq(parsed.max_tree_entries, 11)
  @debug.assert_eq(parsed.max_tree_depth, 3)

  // Empty values fall back to defaults.
  let blank_env : Map[String, String] = Map([])
  blank_env.set("LIMES_MAX_UPLOAD_BYTES", "  ")
  let blank = match FileLimits::from_env(fn(name) { blank_env.get(name) }) {
    Ok(value) => value
    Err(error) => fail("blank value should use default: " + error)
  }
  @debug.assert_eq(blank.max_upload_bytes, 33554432L)

  // Invalid values error and name the offending variable.
  for bad in ["abc", "0", "-5", "1.5", "99999999999999999999999"] {
    let bad_env : Map[String, String] = Map([])
    bad_env.set("LIMES_MAX_UPLOAD_BYTES", bad)
    match FileLimits::from_env(fn(name) { bad_env.get(name) }) {
      Ok(_) => fail("LIMES_MAX_UPLOAD_BYTES=" + bad + " should fail")
      Err(error) =>
        check(
          contains(error, "LIMES_MAX_UPLOAD_BYTES"),
          "error names the variable: " + error,
        )
    }
  }
  let bad_count_env : Map[String, String] = Map([])
  bad_count_env.set("LIMES_MAX_SOURCES", "0")
  match FileLimits::from_env(fn(name) { bad_count_env.get(name) }) {
    Ok(_) => fail("zero LIMES_MAX_SOURCES should fail")
    Err(error) =>
      check(
        contains(error, "LIMES_MAX_SOURCES"),
        "error names LIMES_MAX_SOURCES: " + error,
      )
  }
  let overflow_env : Map[String, String] = Map([])
  overflow_env.set("LIMES_MAX_ARTIFACTS", "2147483648")
  match FileLimits::from_env(fn(name) { overflow_env.get(name) }) {
    Ok(_) => fail("overflowing LIMES_MAX_ARTIFACTS should fail")
    Err(error) =>
      check(
        contains(error, "LIMES_MAX_ARTIFACTS"),
        "overflow names LIMES_MAX_ARTIFACTS: " + error,
      )
  }
  match FileLimits::from_env_default() {
    Ok(_) => ()
    Err(error) =>
      fail("from_env_default failed in a clean environment: " + error)
  }
}

// --- upload staging -------------------------------------------------------------------

///|
async test "files: upload begin/append/finish/get/delete lifecycle" {
  let home = fh_home("files-upload")
  let limits = FileLimits::default()
  let payload = b"hello world"
  let declared = sha256_hex(payload)
  let ticket = match
    upload_begin(home, "docs/note.txt", 11L, Some(declared), limits) {
    Ok(value) => value
    Err(error) => fail("begin failed: " + error)
  }
  check(is_valid_upload_id(ticket.upload_id), "fresh upload id")
  @debug.assert_eq(ticket.name, "docs/note.txt")
  @debug.assert_eq(ticket.size, 11L)
  check(ticket.expires_at > 0L, "ticket has an expiry")
  let staging = upload_dir(home, ticket.upload_id)
  check(fh_exists(join_path(staging, "meta.json")), "meta.json created")
  check(fh_exists(join_path(staging, "blob")), "blob created")
  @debug.assert_eq(fh_read_text_file(join_path(staging, "blob")), "")

  let pending = match upload_get(home, ticket.upload_id) {
    Ok(Some(value)) => value
    Ok(None) => fail("pending upload disappeared")
    Err(error) => fail("upload_get failed: " + error)
  }
  @debug.assert_eq(pending.state, "pending")
  @debug.assert_eq(pending.bytes, 0L)
  @debug.assert_eq(pending.name, "docs/note.txt")
  @debug.assert_eq(pending.size, 11L)
  @debug.assert_eq(pending.sha256, Some(declared))
  @debug.assert_eq(pending.expires_at, pending.created_at + 3600L)

  let meta_json = parse_json(fh_read_text_file(join_path(staging, "meta.json")))
  @debug.assert_eq(json_path_int32(meta_json, ["version"]), Some(1))
  @debug.assert_eq(
    json_path_string(meta_json, ["upload_id"]),
    Some(ticket.upload_id),
  )
  @debug.assert_eq(json_path_string(meta_json, ["state"]), Some("pending"))
  @debug.assert_eq(json_path_string(meta_json, ["name"]), Some("docs/note.txt"))
  @debug.assert_eq(json_path_string(meta_json, ["sha256"]), Some(declared))

  let total = match upload_append(home, ticket.upload_id, b"hello ", limits) {
    Ok(value) => value
    Err(error) => fail("append 1 failed: " + error)
  }
  @debug.assert_eq(total, 6L)
  let total = match upload_append(home, ticket.upload_id, b"world", limits) {
    Ok(value) => value
    Err(error) => fail("append 2 failed: " + error)
  }
  @debug.assert_eq(total, 11L)
  @debug.assert_eq(fh_read_bytes_file(join_path(staging, "blob")), payload)
  let staged = match upload_get(home, ticket.upload_id) {
    Ok(Some(value)) => value
    Ok(None) => fail("staged upload disappeared")
    Err(error) => fail("upload_get failed: " + error)
  }
  @debug.assert_eq(staged.bytes, 11L)
  @debug.assert_eq(staged.state, "pending")

  // Over-declared append is rejected and leaves the blob/meta untouched.
  let over = match upload_append(home, ticket.upload_id, b"!", limits) {
    Ok(_) => fail("over-size append should fail")
    Err(error) => error
  }
  check(is_too_large_error(over), "over-size marker: " + over)
  @debug.assert_eq(fh_read_bytes_file(join_path(staging, "blob")), payload)
  let after_over = match upload_get(home, ticket.upload_id) {
    Ok(Some(value)) => value
    Ok(None) => fail("upload disappeared after over-append")
    Err(error) => fail("upload_get failed: " + error)
  }
  @debug.assert_eq(after_over.bytes, 11L)

  let complete = match upload_finish(home, ticket.upload_id, limits) {
    Ok(value) => value
    Err(error) => fail("finish failed: " + error)
  }
  @debug.assert_eq(complete.state, "complete")
  @debug.assert_eq(complete.bytes, 11L)
  @debug.assert_eq(complete.sha256, Some(declared))
  @debug.assert_eq(complete.expires_at, complete.created_at + 3600L)

  let again = match upload_finish(home, ticket.upload_id, limits) {
    Ok(value) => value
    Err(error) => fail("idempotent finish failed: " + error)
  }
  @debug.assert_eq(again, complete)

  let late_append = match upload_append(home, ticket.upload_id, b"x", limits) {
    Ok(_) => fail("append after finish should fail")
    Err(error) => error
  }
  check(is_conflict_error(late_append), "complete upload is a conflict")

  let listed : Array[String] = []
  let staged_names = @fs.readdir(uploads_root(home), sort=true) catch {
    _ => []
  }
  for name in staged_names {
    listed.push(name)
  }
  check(array_has(listed, ticket.upload_id), "staging directory listed")

  // A duplicate upload name is allowed (target conflict is checked at create).
  let duplicate = match upload_begin(home, "docs/note.txt", 0L, None, limits) {
    Ok(value) => value
    Err(error) => fail("duplicate pending name should be allowed: " + error)
  }
  check(duplicate.upload_id != ticket.upload_id, "fresh id for duplicate name")

  match upload_delete(home, ticket.upload_id) {
    Ok(_) => ()
    Err(error) => fail("delete failed: " + error)
  }
  check(!fh_exists(staging), "staging directory removed")
  @debug.assert_eq(upload_get(home, ticket.upload_id), Ok(None))
  match upload_delete(home, ticket.upload_id) {
    Ok(_) => ()
    Err(error) => fail("idempotent delete failed: " + error)
  }
  match upload_delete(home, "../escape") {
    Ok(_) => ()
    Err(error) => fail("invalid id delete should be a no-op: " + error)
  }
  cleanup(join_path(home, ".."))
}

///|
async test "files: upload begin validation and empty upload" {
  let home = fh_home("files-upload-validate")
  let limits = FileLimits::default()
  let too_big = match upload_begin(home, "a.bin", 33554433L, None, limits) {
    Ok(_) => fail("oversize begin should fail")
    Err(error) => error
  }
  check(is_too_large_error(too_big), "oversize marker: " + too_big)
  let negative = match upload_begin(home, "a.bin", -1L, None, limits) {
    Ok(_) => fail("negative size should fail")
    Err(error) => error
  }
  check(contains(negative, "negative"), "negative size error: " + negative)
  let bad_name = match upload_begin(home, "../escape", 1L, None, limits) {
    Ok(_) => fail("traversal name should fail")
    Err(error) => error
  }
  check(is_invalid_path_error(bad_name), "bad name marker: " + bad_name)
  let bad_sha = match upload_begin(home, "a.txt", 1L, Some("ABCDEF"), limits) {
    Ok(_) => fail("bad sha should fail")
    Err(error) => error
  }
  check(contains(bad_sha, "sha256"), "bad sha error: " + bad_sha)
  let upper_sha = match
    upload_begin(
      home,
      "a.txt",
      1L,
      Some("E3B0C44298FC1C149AFBF4C8996FB92427AE41E4649B934CA495991B7852B855"),
      limits,
    ) {
    Ok(_) => fail("uppercase sha should fail")
    Err(error) => error
  }
  check(contains(upper_sha, "sha256"), "uppercase sha error: " + upper_sha)
  // The failed begins left no staging directories behind.
  let leftover = match staged_uploads(home) {
    Ok(value) => value
    Err(error) => fail("staged_uploads failed: " + error)
  }
  @debug.assert_eq(leftover.length(), 0)

  // An empty file is a valid upload and finishes with the empty hash.
  let empty = fh_stage(home, "empty.txt", b"", limits)
  @debug.assert_eq(empty.size, 0L)
  @debug.assert_eq(empty.bytes, 0L)
  @debug.assert_eq(empty.state, "complete")
  @debug.assert_eq(
    empty.sha256,
    Some("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
  )
  // Unknown / invalid ids.
  @debug.assert_eq(upload_get(home, "up_" + "0".repeat(24)), Ok(None))
  @debug.assert_eq(upload_get(home, "../nope"), Ok(None))
  check(
    is_not_found_error(
      match upload_append(home, "up_" + "0".repeat(24), b"x", limits) {
        Ok(_) => fail("append unknown should fail")
        Err(error) => error
      },
    ),
    "append unknown is not found",
  )
  check(
    is_not_found_error(
      match upload_finish(home, "up_" + "0".repeat(24), limits) {
        Ok(_) => fail("finish unknown should fail")
        Err(error) => error
      },
    ),
    "finish unknown is not found",
  )
  check(
    is_not_found_error(
      match upload_append(home, "../escape", b"x", limits) {
        Ok(_) => fail("append invalid id should fail")
        Err(error) => error
      },
    ),
    "invalid append id is not found",
  )
  cleanup(join_path(home, ".."))
}

///|
async test "files: upload finish checks size and declared hash; expiry and prune" {
  let home = fh_home("files-upload-finish")
  let limits = FileLimits::default()
  // Size mismatch: declared 5 bytes, only 4 staged, appending the fifth after the
  // declared size fails, so finish sees the short blob.
  let short = match upload_begin(home, "short.txt", 5L, None, limits) {
    Ok(value) => value
    Err(error) => fail("begin short failed: " + error)
  }
  match upload_append(home, short.upload_id, b"hell", limits) {
    Ok(_) => ()
    Err(error) => fail("append short failed: " + error)
  }
  let incomplete = match upload_finish(home, short.upload_id, limits) {
    Ok(_) => fail("short upload should not finish")
    Err(error) => error
  }
  check(contains(incomplete, "incomplete"), "incomplete error: " + incomplete)
  let still_pending = match upload_get(home, short.upload_id) {
    Ok(Some(value)) => value
    _ => fail("short upload should stay pending")
  }
  @debug.assert_eq(still_pending.state, "pending")

  // Hash mismatch: declared hash of "hello", actual bytes "world".
  let wrong = match
    upload_begin(home, "wrong.txt", 5L, Some(sha256_hex(b"hello")), limits) {
    Ok(value) => value
    Err(error) => fail("begin wrong failed: " + error)
  }
  match upload_append(home, wrong.upload_id, b"world", limits) {
    Ok(_) => ()
    Err(error) => fail("append wrong failed: " + error)
  }
  let mismatch = match upload_finish(home, wrong.upload_id, limits) {
    Ok(_) => fail("hash mismatch should fail finish")
    Err(error) => error
  }
  check(contains(mismatch, "sha256"), "mismatch names sha256: " + mismatch)
  let wrong_state = match upload_get(home, wrong.upload_id) {
    Ok(Some(value)) => value
    _ => fail("mismatched upload should stay pending")
  }
  @debug.assert_eq(wrong_state.state, "pending")
  @debug.assert_eq(wrong_state.sha256, Some(sha256_hex(b"hello")))

  // Append beyond the declared size (even under the global limit) is rejected.
  let tiny = match upload_begin(home, "tiny.txt", 3L, None, limits) {
    Ok(value) => value
    Err(error) => fail("begin tiny failed: " + error)
  }
  let over_declared = match
    upload_append(home, tiny.upload_id, b"abcd", limits) {
    Ok(_) => fail("append beyond declared size should fail")
    Err(error) => error
  }
  check(
    is_too_large_error(over_declared),
    "declared size error: " + over_declared,
  )

  // Expiry: a TTL of 0 makes a new upload immediately expired for append/finish.
  let expired_limits = FileLimits::default()
  expired_limits.upload_ttl_seconds = 0L
  let expired = match
    upload_begin(home, "expired.txt", 1L, None, expired_limits) {
    Ok(value) => value
    Err(error) => fail("begin expired failed: " + error)
  }
  let expired_append = match
    upload_append(home, expired.upload_id, b"x", expired_limits) {
    Ok(_) => fail("expired append should fail")
    Err(error) => error
  }
  check(
    contains(expired_append, "expired"),
    "expired append: " + expired_append,
  )
  let expired_finish = match
    upload_finish(home, expired.upload_id, expired_limits) {
    Ok(_) => fail("expired finish should fail")
    Err(error) => error
  }
  check(
    contains(expired_finish, "expired"),
    "expired finish: " + expired_finish,
  )
  // Still reported by upload_get until pruned.
  check(
    upload_get(home, expired.upload_id) is Ok(Some(_)),
    "expired is still readable",
  )

  // Prune: expired upload removed, fresh upload kept.
  let fresh = fh_stage(home, "fresh.txt", b"fresh", limits)
  let now = now_seconds()
  match prune_uploads(home, now, limits) {
    Ok(_) => ()
    Err(error) => fail("prune failed: " + error)
  }
  @debug.assert_eq(upload_get(home, expired.upload_id), Ok(None))
  check(
    upload_get(home, fresh.upload_id) is Ok(Some(_)),
    "fresh upload survives prune",
  )
  // Pending upload past expires_at is pruned when now is past expiry.
  let pending = match upload_begin(home, "pending.txt", 2L, None, limits) {
    Ok(value) => value
    Err(error) => fail("begin pending failed: " + error)
  }
  match prune_uploads(home, pending.expires_at + 1L, limits) {
    Ok(_) => ()
    Err(error) => fail("prune pending failed: " + error)
  }
  @debug.assert_eq(upload_get(home, pending.upload_id), Ok(None))
  // Corrupt/absent metadata dirs older than the TTL are pruned by mtime.
  let orphan_id = random_id("up_")
  let orphan_dir = upload_dir(home, orphan_id)
  fh_mkdir(orphan_dir)
  fh_write_text_file(join_path(orphan_dir, "notes.txt"), "orphan")
  let old_limits = FileLimits::default()
  old_limits.upload_ttl_seconds = 1L
  match prune_uploads(home, now + 5L, old_limits) {
    Ok(_) => ()
    Err(error) => fail("prune orphan failed: " + error)
  }
  check(!fh_exists(orphan_dir), "orphan staging dir pruned by mtime")
  // Unrelated directories under uploads/ are left alone.
  fh_mkdir(join_path(uploads_root(home), "not-an-upload"))
  match prune_uploads(home, now + 5L, old_limits) {
    Ok(_) => ()
    Err(error) => fail("prune unrelated failed: " + error)
  }
  check(
    fh_exists(join_path(uploads_root(home), "not-an-upload")),
    "non-upload directory untouched",
  )
  cleanup(join_path(home, ".."))
}

// --- source validation and materialization --------------------------------------------

///|
async test "files: validate_sources count, total, duplicate, pending, expired" {
  let home = fh_home("files-validate")
  let limits = FileLimits::default()
  let first = fh_stage(home, "docs/a.txt", b"hello", limits)
  let second = fh_stage(home, "b.txt", b"world", limits)
  let pending = match upload_begin(home, "pending.txt", 3L, None, limits) {
    Ok(value) => value
    Err(error) => fail("begin pending failed: " + error)
  }
  let validated = match
    validate_sources(
      home,
      [
        SourceRequest::{ upload_id: first.upload_id, name: "docs/a.txt", },
        SourceRequest::{ upload_id: second.upload_id, name: "", },
      ],
      limits,
    ) {
    Ok(value) => value
    Err(error) => fail("validate failed: " + error)
  }
  @debug.assert_eq(validated.length(), 2)
  @debug.assert_eq(validated[0].upload_id, first.upload_id)
  @debug.assert_eq(validated[1].upload_id, second.upload_id)

  let duplicate = match
    validate_sources(
      home,
      [
        SourceRequest::{ upload_id: first.upload_id, name: "same.txt", },
        SourceRequest::{ upload_id: second.upload_id, name: "same.txt", },
      ],
      limits,
    ) {
    Ok(_) => fail("duplicate names should fail")
    Err(error) => error
  }
  check(is_conflict_error(duplicate), "duplicate name marker: " + duplicate)

  let count_limits = FileLimits::default()
  count_limits.max_sources = 1
  let too_many = match
    validate_sources(
      home,
      [
        SourceRequest::{ upload_id: first.upload_id, name: "docs/a.txt", },
        SourceRequest::{ upload_id: second.upload_id, name: "b.txt", },
      ],
      count_limits,
    ) {
    Ok(_) => fail("count limit should fail")
    Err(error) => error
  }
  check(is_conflict_error(too_many), "count limit marker: " + too_many)

  let byte_limits = FileLimits::default()
  byte_limits.max_session_source_bytes = 9L
  let too_large = match
    validate_sources(
      home,
      [
        SourceRequest::{ upload_id: first.upload_id, name: "docs/a.txt", },
        SourceRequest::{ upload_id: second.upload_id, name: "b.txt", },
      ],
      byte_limits,
    ) {
    Ok(_) => fail("total bytes limit should fail")
    Err(error) => error
  }
  check(is_too_large_error(too_large), "total bytes marker: " + too_large)

  let not_complete = match
    validate_sources(
      home,
      [SourceRequest::{ upload_id: pending.upload_id, name: "pending.txt", }],
      limits,
    ) {
    Ok(_) => fail("pending upload should fail validation")
    Err(error) => error
  }
  check(
    contains(not_complete, "not complete"),
    "pending error: " + not_complete,
  )

  let unknown = match
    validate_sources(
      home,
      [SourceRequest::{ upload_id: "up_" + "0".repeat(24), name: "x.txt", }],
      limits,
    ) {
    Ok(_) => fail("unknown upload should fail validation")
    Err(error) => error
  }
  check(is_not_found_error(unknown), "unknown upload marker: " + unknown)

  let bad_name = match
    validate_sources(
      home,
      [SourceRequest::{ upload_id: first.upload_id, name: "../escape", }],
      limits,
    ) {
    Ok(_) => fail("traversal name should fail validation")
    Err(error) => error
  }
  check(is_invalid_path_error(bad_name), "traversal name marker: " + bad_name)

  // Expired upload.
  fh_rewrite_expiry(home, first.upload_id, 1L)
  let expired = match
    validate_sources(
      home,
      [SourceRequest::{ upload_id: first.upload_id, name: "docs/a.txt", }],
      limits,
    ) {
    Ok(_) => fail("expired upload should fail validation")
    Err(error) => error
  }
  check(contains(expired, "expired"), "expired validation: " + expired)
  cleanup(join_path(home, ".."))
}

///|
async test "files: materialize sources into the DB, reads, duplicates and rollback" {
  let home = fh_home("files-materialize")
  let limits = FileLimits::default()
  let note = fh_stage(home, "docs/note.txt", b"note", limits)
  let top = fh_stage(home, "top.txt", b"top", limits)
  let requests = [
    SourceRequest::{ upload_id: note.upload_id, name: "docs/note.txt", },
    SourceRequest::{ upload_id: top.upload_id, name: "top.txt", },
  ]
  let sources = match materialize_sources(home, "s-1", requests, limits) {
    Ok(value) => value
    Err(error) => fail("materialize failed: " + error)
  }
  @debug.assert_eq(sources.length(), 2)
  @debug.assert_eq(sources[0].kind, "upload")
  @debug.assert_eq(sources[0].path, "sources/docs/note.txt")
  @debug.assert_eq(sources[0].original_name, "docs/note.txt")
  @debug.assert_eq(sources[0].title, "note.txt")
  @debug.assert_eq(sources[0].bytes, 4L)
  @debug.assert_eq(sources[0].sha256, sha256_hex(b"note"))
  check(is_valid_source_id(sources[0].id), "source id valid")
  check(sources[0].id != sources[1].id, "source ids unique")
  @debug.assert_eq(sources[1].path, "sources/top.txt")
  @debug.assert_eq(sources[1].title, "top.txt")
  check(sources[0].created_at > 0L, "source created_at set")

  let seed_note = join_path(
    join_path(join_path(workspaces_root(home), "s-1"), "sources"),
    "docs/note.txt",
  )
  @debug.assert_eq(fh_read_text_file(seed_note), "note")
  @debug.assert_eq(
    fh_read_text_file(join_path(seed_dir(home, "s-1"), "sources/top.txt")),
    "top",
  )
  // Host facts are rows in console.db; the legacy JSON files are not written.
  @debug.assert_eq(db_facts_mode(home, "s-1"), Some("files"))
  let rows = db_source_rows(home, "s-1")
  @debug.assert_eq(rows.length(), 2)
  @debug.assert_eq(rows[0].id, sources[0].id)
  @debug.assert_eq(rows[0].session, "s-1")
  @debug.assert_eq(rows[0].kind, "upload")
  @debug.assert_eq(rows[0].title, "note.txt")
  @debug.assert_eq(rows[0].path, "sources/docs/note.txt")
  @debug.assert_eq(rows[0].bytes, 4L)
  @debug.assert_eq(rows[0].sha256, sha256_hex(b"note"))
  @debug.assert_eq(rows[0].original_name, "docs/note.txt")
  @debug.assert_eq(rows[1].id, sources[1].id)
  @debug.assert_eq(rows[1].path, "sources/top.txt")
  check(
    !fh_exists(join_path(files_session_dir_path(home, "s-1"), "sources.json")),
    "no legacy sources.json written under files/<session>/",
  )
  check(
    !fh_exists(join_path(session_dir_path(home, "s-1"), "sources.json")),
    "sources metadata is not under the session record directory",
  )
  check(
    !fh_exists(session_dir_path(home, "s-1")),
    "materialize does not create the session record directory",
  )

  let read_back = match session_sources(home, "s-1") {
    Ok(value) => value
    Err(error) => fail("session_sources failed: " + error)
  }
  @debug.assert_eq(read_back.length(), 2)
  @debug.assert_eq(read_back[0].id, sources[0].id)
  @debug.assert_eq(read_back[0].bytes, 4L)
  @debug.assert_eq(session_sources(home, "no-such-session"), Ok([]))

  let path = match source_path(home, "s-1", sources[0].id) {
    Ok(Some(value)) => value
    Ok(None) => fail("source_path returned None for a known source")
    Err(error) => fail("source_path failed: " + error)
  }
  check(path.has_prefix(seed_dir(home, "s-1")), "source path under the seed")
  check(fh_exists(path), "source path exists")
  @debug.assert_eq(source_path(home, "s-1", "../escape"), Ok(None))
  @debug.assert_eq(source_path(home, "s-1", "src_" + "0".repeat(24)), Ok(None))

  let source_file = match read_source_file(home, "s-1", sources[0].id) {
    Ok(value) => value
    Err(error) => fail("read_source_file failed: " + error)
  }
  @debug.assert_eq(source_file.bytes, b"note")
  @debug.assert_eq(source_file.filename, "note.txt")
  @debug.assert_eq(source_file.disposition, "attachment")
  @debug.assert_eq(source_file.content_type, "application/octet-stream")
  @debug.assert_eq(source_file.size, 4L)
  let missing_source = match
    read_source_file(home, "s-1", "src_" + "0".repeat(24)) {
    Ok(_) => fail("missing source should fail")
    Err(error) => error
  }
  check(is_not_found_error(missing_source), "missing source marker")

  // Duplicate target: materialize twice.
  let duplicate = match materialize_sources(home, "s-1", requests, limits) {
    Ok(_) => fail("second materialize should conflict")
    Err(error) => error
  }
  check(
    is_conflict_error(duplicate),
    "already attached/filled conflict: " + duplicate,
  )

  // Non-empty pre-existing seed is refused.
  fh_write_text_file(join_path(seed_dir(home, "s-2"), "existing.txt"), "x")
  let non_empty = match materialize_sources(home, "s-2", requests, limits) {
    Ok(_) => fail("non-empty seed should conflict")
    Err(error) => error
  }
  check(is_conflict_error(non_empty), "non-empty seed conflict: " + non_empty)

  // Duplicate requested names.
  let dup_requests = [
    SourceRequest::{ upload_id: note.upload_id, name: "same.txt", },
    SourceRequest::{ upload_id: top.upload_id, name: "same.txt", },
  ]
  let dup_names = match
    materialize_sources(home, "s-dup", dup_requests, limits) {
    Ok(_) => fail("duplicate names should conflict")
    Err(error) => error
  }
  check(is_conflict_error(dup_names), "duplicate names conflict: " + dup_names)
  check(
    !fh_exists(seed_dir(home, "s-dup")),
    "failed materialize leaves no workspace",
  )
  check(
    !fh_exists(files_session_dir_path(home, "s-dup")),
    "failed materialize leaves no files directory",
  )
  @debug.assert_eq(db_facts_mode(home, "s-dup"), None)
  @debug.assert_eq(db_source_rows(home, "s-dup").length(), 0)

  // A staged blob changed after finish is refused before the seed is touched.
  let tampered = fh_stage(home, "tampered.txt", b"original", limits)
  fh_write_bytes_file(
    join_path(upload_dir(home, tampered.upload_id), "blob"),
    b"modified",
  )
  let changed = match
    materialize_sources(
      home,
      "s-tampered",
      [SourceRequest::{ upload_id: tampered.upload_id, name: "tampered.txt", }],
      limits,
    ) {
    Ok(_) => fail("tampered blob should conflict")
    Err(error) => error
  }
  check(is_conflict_error(changed), "tampered blob conflict: " + changed)
  check(
    !fh_exists(seed_dir(home, "s-tampered")),
    "tampered blob leaves no seed",
  )
  check(
    !fh_exists(files_session_dir_path(home, "s-tampered")),
    "tampered blob leaves no files directory",
  )
  @debug.assert_eq(db_facts_mode(home, "s-tampered"), None)

  // Empty source set writes mode "empty" and creates no workspace.
  let empty_sources = match materialize_sources(home, "s-empty", [], limits) {
    Ok(value) => value
    Err(error) => fail("empty materialize failed: " + error)
  }
  @debug.assert_eq(empty_sources.length(), 0)
  @debug.assert_eq(db_facts_mode(home, "s-empty"), Some("empty"))
  @debug.assert_eq(db_source_rows(home, "s-empty").length(), 0)
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, "s-empty"), "sources.json"),
    ),
    "empty mode writes no legacy sources.json",
  )
  check(
    !fh_exists(join_path(session_dir_path(home, "s-empty"), "sources.json")),
    "empty mode writes nothing under sessions/<session>/",
  )
  check(
    !fh_exists(session_dir_path(home, "s-empty")),
    "empty mode does not create the session record directory",
  )
  check(
    !fh_exists(seed_dir(home, "s-empty")),
    "empty mode creates no workspace",
  )

  // Cleanup removes staging only; the seed and DB rows stay.
  match
    cleanup_uploads(home, [
      note.upload_id,
      top.upload_id,
      "up_" + "0".repeat(24),
    ]) {
    Ok(_) => ()
    Err(error) => fail("cleanup_uploads failed: " + error)
  }
  check(!fh_exists(upload_dir(home, note.upload_id)), "staging removed")
  check(fh_exists(seed_note), "seed kept after cleanup")
  @debug.assert_eq(db_facts_mode(home, "s-1"), Some("files"))
  @debug.assert_eq(db_source_rows(home, "s-1").length(), 2)

  // Rollback for a workspace this create made: removes the DB rows and the seed dir.
  let r1 = fh_stage(home, "rollback1.txt", b"r1", limits)
  let r1_sources = match
    materialize_sources(
      home,
      "s-rollback",
      [SourceRequest::{ upload_id: r1.upload_id, name: "rollback1.txt", }],
      limits,
    ) {
    Ok(value) => value
    Err(error) => fail("rollback materialize failed: " + error)
  }
  @debug.assert_eq(r1_sources.length(), 1)
  check(fh_exists(seed_dir(home, "s-rollback")), "rollback seed created")
  match rollback_materialized_sources(home, "s-rollback", true) {
    Ok(_) => ()
    Err(error) => fail("rollback failed: " + error)
  }
  check(!fh_exists(seed_dir(home, "s-rollback")), "created workspace removed")
  @debug.assert_eq(db_facts_mode(home, "s-rollback"), None)
  @debug.assert_eq(db_source_rows(home, "s-rollback").length(), 0)
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, "s-rollback"), "sources.json"),
    ),
    "no legacy files/<session>/sources.json",
  )
  check(
    !fh_exists(files_session_dir_path(home, "s-rollback")),
    "empty files/<session> directory removed",
  )
  check(
    !fh_exists(session_dir_path(home, "s-rollback")),
    "rollback leaves the session record directory untouched",
  )
  // Idempotent rollback.
  match rollback_materialized_sources(home, "s-rollback", true) {
    Ok(_) => ()
    Err(error) => fail("second rollback failed: " + error)
  }
  // A retry with the same session id works and rewrites both the seed and files/.
  let retried = match
    materialize_sources(
      home,
      "s-rollback",
      [SourceRequest::{ upload_id: r1.upload_id, name: "rollback1.txt", }],
      limits,
    ) {
    Ok(value) => value
    Err(error) => fail("retry materialize after rollback failed: " + error)
  }
  @debug.assert_eq(retried.length(), 1)
  @debug.assert_eq(db_facts_mode(home, "s-rollback"), Some("files"))
  @debug.assert_eq(db_source_rows(home, "s-rollback").length(), 1)
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, "s-rollback"), "sources.json"),
    ),
    "retry writes no legacy sources.json",
  )
  check(
    fh_exists(join_path(seed_dir(home, "s-rollback"), "sources/rollback1.txt")),
    "retry rewrites the seed",
  )

  // Rollback when the seed already existed (empty): only the sources dir is removed.
  let r2 = fh_stage(home, "rollback2.txt", b"r2", limits)
  fh_mkdir(seed_dir(home, "s-rollback2"))
  let r2_sources = match
    materialize_sources(
      home,
      "s-rollback2",
      [SourceRequest::{ upload_id: r2.upload_id, name: "rollback2.txt", }],
      limits,
    ) {
    Ok(value) => value
    Err(error) => fail("existing-empty-seed materialize failed: " + error)
  }
  @debug.assert_eq(r2_sources.length(), 1)
  check(
    fh_exists(join_path(seed_dir(home, "s-rollback2"), "sources/rollback2.txt")),
    "nested seed file created",
  )
  match rollback_materialized_sources(home, "s-rollback2", false) {
    Ok(_) => ()
    Err(error) => fail("rollback on existing workspace failed: " + error)
  }
  check(fh_exists(seed_dir(home, "s-rollback2")), "pre-existing workspace kept")
  check(
    !fh_exists(join_path(seed_dir(home, "s-rollback2"), "sources")),
    "materialized sources removed",
  )
  @debug.assert_eq(db_facts_mode(home, "s-rollback2"), None)
  @debug.assert_eq(db_source_rows(home, "s-rollback2").length(), 0)
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, "s-rollback2"), "sources.json"),
    ),
    "no legacy files/<session>/sources.json for existing workspace",
  )
  check(
    !fh_exists(files_session_dir_path(home, "s-rollback2")),
    "empty files/<session> directory removed for existing workspace",
  )
  check(
    !fh_exists(session_dir_path(home, "s-rollback2")),
    "rollback leaves no session record directory",
  )
  cleanup(join_path(home, ".."))
}

///|
async test "files: legacy JSON facts are imported once and drive the readers" {
  let home = fh_home("files-legacy")
  let session = "s-legacy"
  let source_id = "src_" + "1".repeat(24)
  let artifact_id = "art_" + "2".repeat(24)
  let limits = FileLimits::default()
  fh_mkdir(session_dir_path(home, session))
  fh_write_text_file(
    join_path(seed_dir(home, session), "sources/notes.txt"),
    "legacy note",
  )
  fh_write_text_file(
    join_path(
      join_path(artifacts_root(home, session), artifact_id),
      "outputs/report.md",
    ),
    "# legacy report\n",
  )
  fh_write_text_file(
    join_path(files_session_dir_path(home, session), "sources.json"),
    "{\"version\":1,\"session\":\"s-legacy\",\"mode\":\"files\",\"sources\":[{\"id\":\"" +
    source_id +
    "\",\"kind\":\"upload\",\"title\":\"notes.txt\",\"path\":\"sources/notes.txt\",\"bytes\":11,\"sha256\":\"" +
    sha256_hex(b"legacy note") +
    "\",\"original_name\":\"notes.txt\",\"created_at\":7}]}",
  )
  fh_write_text_file(
    join_path(files_session_dir_path(home, session), "artifacts.json"),
    "{\"version\":1,\"session\":\"s-legacy\",\"artifacts\":[{\"id\":\"" +
    artifact_id +
    "\",\"title\":\"report.md\",\"path\":\"outputs/report.md\",\"bytes\":16,\"sha256\":\"" +
    sha256_hex(b"# legacy report\n") +
    "\",\"from\":\"outputs\",\"created_at\":8}]}",
  )
  // Reading through the launcher opens the DB, which imports the legacy files once.
  let sources = match session_sources(home, session) {
    Ok(value) => value
    Err(error) => fail("legacy sources read failed: " + error)
  }
  @debug.assert_eq(sources.length(), 1)
  @debug.assert_eq(sources[0].id, source_id)
  @debug.assert_eq(sources[0].path, "sources/notes.txt")
  @debug.assert_eq(sources[0].bytes, 11L)
  @debug.assert_eq(sources[0].created_at, 7L)
  @debug.assert_eq(db_facts_mode(home, session), Some("files"))
  check(
    !fh_exists(join_path(files_session_dir_path(home, session), "sources.json")),
    "legacy sources.json renamed after import",
  )
  check(
    fh_exists(
      join_path(files_session_dir_path(home, session), "sources.json.imported"),
    ),
    "sources.json.imported kept as inert evidence",
  )
  let artifacts = match list_artifacts(home, session) {
    Ok(value) => value
    Err(error) => fail("legacy artifacts read failed: " + error)
  }
  @debug.assert_eq(artifacts.length(), 1)
  @debug.assert_eq(artifacts[0].id, artifact_id)
  @debug.assert_eq(artifacts[0].from, "outputs")
  @debug.assert_eq(artifacts[0].created_at, 8L)
  let snapshot = match artifact_path(home, session, artifact_id) {
    Ok(Some(value)) => value
    Ok(None) => fail("legacy artifact snapshot path missing")
    Err(error) => fail("legacy artifact_path failed: " + error)
  }
  @debug.assert_eq(fh_read_text_file(snapshot), "# legacy report\n")
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, session), "artifacts.json"),
    ),
    "legacy artifacts.json renamed after import",
  )
  check(
    fh_exists(
      join_path(
        files_session_dir_path(home, session),
        "artifacts.json.imported",
      ),
    ),
    "artifacts.json.imported kept as inert evidence",
  )
  // A session with imported facts still conflicts with a new materialization request.
  let upload = fh_stage(home, "new.txt", b"new", limits)
  let conflict = match
    materialize_sources(
      home,
      session,
      [SourceRequest::{ upload_id: upload.upload_id, name: "new.txt", }],
      limits,
    ) {
    Ok(_) => fail("legacy facts should conflict with a new materialization")
    Err(error) => error
  }
  check(is_conflict_error(conflict), "legacy facts conflict: " + conflict)
  // An artifact imported from a legacy file is still validated when addressable.
  let info = match artifact_info(home, session, artifact_id) {
    Ok(Some(value)) => value
    Ok(None) => fail("legacy artifact info missing")
    Err(error) => fail("legacy artifact_info failed: " + error)
  }
  @debug.assert_eq(info, artifacts[0])
  cleanup(join_path(home, ".."))
}

///|
#cfg(not(platform="windows"))
async test "files: console.db is 0600 under the home and legacy JSON facts are not written" {
  let home = fh_home("files-db-mode")
  let limits = FileLimits::default()
  let upload = fh_stage(home, "a.txt", b"a", limits)
  let session = "s-mode"
  match
    materialize_sources(
      home,
      session,
      [SourceRequest::{ upload_id: upload.upload_id, name: "a.txt", }],
      limits,
    ) {
    Ok(_) => ()
    Err(error) => fail("materialize failed: " + error)
  }
  let db_path = join_path(home, @db.control_db_file)
  check(fh_exists(db_path), "console.db exists under the home")
  @debug.assert_eq(stat_mode(db_path), Some("600"))
  // Facts are DB rows; the legacy metadata files are not written in either directory.
  @debug.assert_eq(db_facts_mode(home, session), Some("files"))
  @debug.assert_eq(db_source_rows(home, session).length(), 1)
  check(
    !fh_exists(join_path(files_session_dir_path(home, session), "sources.json")),
    "no files/<session>/sources.json",
  )
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, session), "artifacts.json"),
    ),
    "no files/<session>/artifacts.json",
  )
  check(
    !fh_exists(join_path(session_dir_path(home, session), "sources.json")),
    "no sessions/<session>/sources.json",
  )
  // A snapshot writes only snapshot bytes under files/<session>/artifacts, no metadata
  // file next to them.
  fh_mkdir(session_dir_path(home, session))
  fh_write_text_file(
    join_path(work_dir(home, session), "outputs/out.txt"),
    "out",
  )
  match snapshot_outputs(home, session, limits) {
    Ok(_) => ()
    Err(error) => fail("snapshot failed: " + error)
  }
  @debug.assert_eq(db_artifact_rows(home, session).length(), 1)
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, session), "artifacts.json"),
    ),
    "no legacy artifacts.json after a snapshot",
  )
  check(
    fh_exists(artifacts_root(home, session)),
    "artifact snapshots live under files/<session>/artifacts",
  )
  cleanup(join_path(home, ".."))
}

// --- workspace tree and reads ---------------------------------------------------------

///|
#cfg(not(platform="windows"))
async test "files: workspace tree roots, skipped dirs, symlinks and bounds" {
  let home = fh_home("files-tree")
  let limits = FileLimits::default()
  let seed = seed_dir(home, "s-seed")
  fh_write_text_file(join_path(seed, "a.txt"), "a")
  fh_write_text_file(join_path(seed, "sub/b.md"), "bb")
  fh_write_text_file(join_path(seed, "target/x"), "x")
  fh_write_text_file(join_path(seed, ".git/config"), "cfg")
  fh_write_text_file(join_path(seed, "node_modules/pkg/index.js"), "js")
  fh_write_text_file(join_path(seed, "_build/out"), "out")
  fh_write_text_file(join_path(seed, ".jj/state"), "state")
  fh_write_text_file(join_path(seed, "__pycache__/m.pyc"), "pyc")
  fh_write_text_file(join_path(seed, ".mooncakes/x"), "mc")
  // Symlinks (file and directory) must never be followed or listed.
  @fs.symlink(target="a.txt", join_path(seed, "link.txt")) catch {
    error => fail("could not create file symlink: " + error.to_string())
  }
  @fs.symlink(target="sub", join_path(seed, "linkdir")) catch {
    error => fail("could not create dir symlink: " + error.to_string())
  }
  let tree = match workspace_tree(home, "s-seed", limits) {
    Ok(value) => value
    Err(error) => fail("workspace_tree failed: " + error)
  }
  @debug.assert_eq(tree.root, "seed")
  @debug.assert_eq(tree.running, false)
  @debug.assert_eq(tree.diff, false)
  @debug.assert_eq(tree.truncated, false)
  let paths : Array[String] = []
  for entry in tree.entries {
    paths.push(entry.path)
  }
  @debug.assert_eq(paths, ["a.txt", "sub", "sub/b.md"])
  @debug.assert_eq(tree.entries[0].kind, "file")
  @debug.assert_eq(tree.entries[0].bytes, 1L)
  check(tree.entries[0].mtime > 0L, "mtime recorded")
  @debug.assert_eq(tree.entries[1].kind, "dir")
  @debug.assert_eq(tree.entries[1].bytes, 0L)
  @debug.assert_eq(tree.entries[2].bytes, 2L)
  @debug.assert_eq(tree.skipped, [
    ".git", ".jj", ".mooncakes", "__pycache__", "_build", "node_modules", "target",
  ])
  for path in paths {
    check(path != "link.txt" && path != "linkdir", "symlink never listed")
  }

  // Symlinks are rejected on read (file symlink, and a path through a dir symlink).
  let link_error = match
    read_workspace_file(home, "s-seed", "link.txt", limits, false) {
    Ok(_) => fail("file symlink should be rejected")
    Err(error) => error
  }
  check(is_invalid_path_error(link_error), "file symlink marker: " + link_error)
  let dir_link_error = match
    read_workspace_file(home, "s-seed", "linkdir/b.md", limits, false) {
    Ok(_) => fail("path through dir symlink should be rejected")
    Err(error) => error
  }
  check(
    is_invalid_path_error(dir_link_error),
    "dir symlink marker: " + dir_link_error,
  )

  // The working copy wins over the seed when it exists.
  let work = work_dir(home, "s-work")
  fh_write_text_file(join_path(work, "out.txt"), "work-out")
  fh_write_text_file(join_path(seed_dir(home, "s-work"), "seed.txt"), "seed")
  let work_tree = match workspace_tree(home, "s-work", limits) {
    Ok(value) => value
    Err(error) => fail("work tree failed: " + error)
  }
  @debug.assert_eq(work_tree.root, "work")
  let work_paths : Array[String] = []
  for entry in work_tree.entries {
    work_paths.push(entry.path)
  }
  @debug.assert_eq(work_paths, ["out.txt"])

  // running: launch record without a terminal meta is running; a terminal meta (or
  // stopped_at) makes it not running. diff reports workspace.diff.
  fh_launch(home, "s-work", false)
  let running_tree = match workspace_tree(home, "s-work", limits) {
    Ok(value) => value
    Err(error) => fail("running tree failed: " + error)
  }
  @debug.assert_eq(running_tree.running, true)
  @debug.assert_eq(running_tree.diff, false)
  check(session_running(home, "s-work"), "no meta yet => running")
  fh_meta(home, "s-work", "done")
  check(!session_running(home, "s-work"), "terminal meta => not running")
  fh_write_text_file(diff_file_path(home, "s-work"), "--- a\n+++ b\n")
  let finished_tree = match workspace_tree(home, "s-work", limits) {
    Ok(value) => value
    Err(error) => fail("finished tree failed: " + error)
  }
  @debug.assert_eq(finished_tree.running, false)
  @debug.assert_eq(finished_tree.diff, true)
  // A stop marker also means not running even without a terminal meta.
  fh_launch(home, "s-stopped", true)
  fh_mkdir(work_dir(home, "s-stopped"))
  check(!session_running(home, "s-stopped"), "stopped record => not running")

  // Entry bound and depth bound set truncated.
  let by_entries = FileLimits::default()
  by_entries.max_tree_entries = 2
  let truncated = match workspace_tree(home, "s-seed", by_entries) {
    Ok(value) => value
    Err(error) => fail("entry-bound tree failed: " + error)
  }
  @debug.assert_eq(truncated.entries.length(), 2)
  @debug.assert_eq(truncated.truncated, true)
  let by_depth = FileLimits::default()
  by_depth.max_tree_depth = 1
  let shallow = match workspace_tree(home, "s-seed", by_depth) {
    Ok(value) => value
    Err(error) => fail("depth-bound tree failed: " + error)
  }
  let shallow_paths : Array[String] = []
  for entry in shallow.entries {
    shallow_paths.push(entry.path)
  }
  @debug.assert_eq(shallow_paths, ["a.txt", "sub"])
  @debug.assert_eq(shallow.truncated, true)

  // Missing workspace.
  let missing = match workspace_tree(home, "s-missing", limits) {
    Ok(_) => fail("missing workspace should fail")
    Err(error) => error
  }
  check(is_not_found_error(missing), "missing workspace marker: " + missing)
  cleanup(join_path(home, ".."))
}

///|
async test "files: workspace previews by allow-list and magic; downloads; stat; diff" {
  let home = fh_home("files-preview")
  let limits = FileLimits::default()
  let work = work_dir(home, "s-view")
  fh_write_text_file(join_path(work, "text.md"), "# hi\n")
  fh_write_text_file(join_path(work, "page.html"), "<script>alert(1)</script>")
  fh_write_text_file(join_path(work, "Dockerfile"), "FROM scratch")
  fh_write_text_file(join_path(work, "Makefile"), "all:\n")
  fh_write_text_file(join_path(work, "justfile"), "x:")
  fh_write_text_file(join_path(work, "Containerfile"), "FROM x")
  fh_write_text_file(join_path(work, "sub/dir.txt"), "nested")
  fh_write_bytes_file(join_path(work, "bin.dat"), b"\x00\x01\x02")
  fh_write_bytes_file(join_path(work, "notutf8.txt"), b"\xff\xfe")
  fh_write_text_file(join_path(work, "big.txt"), "0123456789")
  fh_write_bytes_file(
    join_path(work, "img.png"),
    b"\x89PNG\r\n\x1a\nrest-of-png",
  )
  fh_write_bytes_file(join_path(work, "photo.jpg"), b"\xff\xd8\xff\xe0rest")
  fh_write_bytes_file(join_path(work, "anim.gif"), b"GIF89a-rest")
  fh_write_bytes_file(
    join_path(work, "pic.webp"),
    b"RIFF\x00\x00\x00\x00WEBPrest",
  )
  fh_write_text_file(join_path(work, "fake.png"), "this is not a png")
  // Seed content for the same session must be ignored while the work root exists.
  fh_write_text_file(join_path(seed_dir(home, "s-view"), "text.md"), "seed")
  fh_write_text_file(
    join_path(seed_dir(home, "s-view"), "seed-only.txt"),
    "seed",
  )
  // A seed-root session.
  fh_write_text_file(
    join_path(seed_dir(home, "s-seedonly"), "seed-only.txt"),
    "seed",
  )

  let text = match
    read_workspace_file(home, "s-view", "text.md", limits, false) {
    Ok(value) => value
    Err(error) => fail("text preview failed: " + error)
  }
  @debug.assert_eq(text.bytes, b"# hi\n")
  @debug.assert_eq(text.content_type, "text/plain; charset=utf-8")
  @debug.assert_eq(text.disposition, "inline")
  @debug.assert_eq(text.filename, "text.md")
  @debug.assert_eq(text.size, 5L)
  @debug.assert_eq(text.truncated_preview, Some(false))

  // HTML/SVG are source text, never served as active content.
  let html = match
    read_workspace_file(home, "s-view", "page.html", limits, false) {
    Ok(value) => value
    Err(error) => fail("html preview failed: " + error)
  }
  @debug.assert_eq(html.content_type, "text/plain; charset=utf-8")
  @debug.assert_eq(html.disposition, "inline")

  for name in ["Dockerfile", "Makefile", "justfile", "Containerfile"] {
    let preview = match
      read_workspace_file(home, "s-view", name, limits, false) {
      Ok(value) => value
      Err(error) => fail(name + " preview failed: " + error)
    }
    @debug.assert_eq(preview.content_type, "text/plain; charset=utf-8")
  }
  let nested = match
    read_workspace_file(home, "s-view", "sub/dir.txt", limits, false) {
    Ok(value) => value
    Err(error) => fail("nested preview failed: " + error)
  }
  @debug.assert_eq(nested.bytes, b"nested")
  @debug.assert_eq(nested.filename, "dir.txt")

  for
    pair in [
      ("img.png", "image/png"),
      ("photo.jpg", "image/jpeg"),
      ("anim.gif", "image/gif"),
      ("pic.webp", "image/webp"),
    ] {
    let (name, expected) = pair
    let image = match read_workspace_file(home, "s-view", name, limits, false) {
      Ok(value) => value
      Err(error) => fail(name + " preview failed: " + error)
    }
    @debug.assert_eq(image.content_type, expected)
    @debug.assert_eq(image.disposition, "inline")
  }

  // Unsupported types, bad magic and invalid UTF-8 are 415, not errors with bytes.
  for name in ["bin.dat", "fake.png", "notutf8.txt"] {
    let error = match read_workspace_file(home, "s-view", name, limits, false) {
      Ok(_) => fail(name + " should not preview")
      Err(value) => value
    }
    check(
      is_preview_unsupported(error),
      name + " should be unsupported-preview: " + error,
    )
  }

  // Oversize preview: 413 marker; the same file downloads whole.
  let tiny_preview = FileLimits::default()
  tiny_preview.max_preview_bytes = 5L
  let too_big = match
    read_workspace_file(home, "s-view", "big.txt", tiny_preview, false) {
    Ok(_) => fail("oversize preview should fail")
    Err(error) => error
  }
  check(is_preview_too_large(too_big), "preview-too-large marker: " + too_big)
  check(is_too_large_error(too_big), "preview-too-large counts as 413")
  let big_download = match
    read_workspace_file(home, "s-view", "big.txt", tiny_preview, true) {
    Ok(value) => value
    Err(error) => fail("big download failed: " + error)
  }
  @debug.assert_eq(big_download.bytes, b"0123456789")
  @debug.assert_eq(big_download.content_type, "application/octet-stream")
  @debug.assert_eq(big_download.disposition, "attachment")
  @debug.assert_eq(big_download.filename, "big.txt")
  @debug.assert_eq(big_download.size, 10L)
  @debug.assert_eq(big_download.truncated_preview, None)
  let binary_download = match
    read_workspace_file(home, "s-view", "bin.dat", tiny_preview, true) {
    Ok(value) => value
    Err(error) => fail("binary download failed: " + error)
  }
  @debug.assert_eq(binary_download.bytes, b"\x00\x01\x02")

  // Work copy preferred; a seed-only session reads from the seed.
  let seed_preview = match
    read_workspace_file(home, "s-seedonly", "seed-only.txt", limits, false) {
    Ok(value) => value
    Err(error) => fail("seed preview failed: " + error)
  }
  @debug.assert_eq(seed_preview.bytes, b"seed")
  // The work root is exclusive: seed-only files are not merged into it.
  let shadow_error = match
    read_workspace_file(home, "s-view", "seed-only.txt", limits, false) {
    Ok(_) => fail("seed-only file should not be visible under the work root")
    Err(error) => error
  }
  check(
    is_not_found_error(shadow_error),
    "work root is exclusive: " + shadow_error,
  )

  // Errors: missing, traversal and directory reads.
  let missing = match
    read_workspace_file(home, "s-view", "nope.txt", limits, false) {
    Ok(_) => fail("missing file should fail")
    Err(error) => error
  }
  check(is_not_found_error(missing), "missing file marker: " + missing)
  let traversal = match
    read_workspace_file(home, "s-view", "../../etc/passwd", limits, false) {
    Ok(_) => fail("traversal should fail")
    Err(error) => error
  }
  check(is_invalid_path_error(traversal), "traversal marker: " + traversal)
  let directory = match
    read_workspace_file(home, "s-view", "sub", limits, false) {
    Ok(_) => fail("directory read should fail")
    Err(error) => error
  }
  check(is_invalid_path_error(directory), "directory marker: " + directory)

  // HEAD metadata.
  let stat = match workspace_file_stat(home, "s-view", "text.md") {
    Ok(value) => value
    Err(error) => fail("stat failed: " + error)
  }
  @debug.assert_eq(stat.size, 5L)
  @debug.assert_eq(stat.filename, "text.md")
  @debug.assert_eq(
    stat.content_type_for_preview,
    Some("text/plain; charset=utf-8"),
  )
  let image_stat = match workspace_file_stat(home, "s-view", "img.png") {
    Ok(value) => value
    Err(error) => fail("image stat failed: " + error)
  }
  @debug.assert_eq(image_stat.content_type_for_preview, Some("image/png"))
  let fake_stat = match workspace_file_stat(home, "s-view", "fake.png") {
    Ok(value) => value
    Err(error) => fail("fake image stat failed: " + error)
  }
  @debug.assert_eq(fake_stat.content_type_for_preview, None)
  let binary_stat = match workspace_file_stat(home, "s-view", "bin.dat") {
    Ok(value) => value
    Err(error) => fail("binary stat failed: " + error)
  }
  @debug.assert_eq(binary_stat.content_type_for_preview, None)
  @debug.assert_eq(binary_stat.size, 3L)

  // Diff: absent until the host writes it.
  @debug.assert_eq(read_diff(home, "s-diff"), Ok(None))
  fh_write_text_file(diff_file_path(home, "s-diff"), "--- a\n+++ b\n")
  let diff = match read_diff(home, "s-diff") {
    Ok(Some(value)) => value
    Ok(None) => fail("diff should be present")
    Err(error) => fail("read_diff failed: " + error)
  }
  @debug.assert_eq(diff, "--- a\n+++ b\n")
  // Binary diff bytes decode lossily instead of failing.
  fh_write_bytes_file(diff_file_path(home, "s-bindiff"), b"\xff\xfe")
  let lossy = match read_diff(home, "s-bindiff") {
    Ok(Some(value)) => value
    Ok(None) => fail("binary diff should be present")
    Err(error) => fail("binary read_diff failed: " + error)
  }
  check(lossy.length() > 0, "lossy diff has replacement characters")
  cleanup(join_path(home, ".."))
}

// --- artifacts ------------------------------------------------------------------------

///|
async test "files: snapshot_outputs snapshots lazily, keeps history and replaces changed files" {
  let home = fh_home("files-artifacts-out")
  let limits = FileLimits::default()
  let session = "s-out"
  fh_launch(home, session, false)
  fh_meta(home, session, "done")
  let work = work_dir(home, session)
  fh_write_text_file(join_path(work, "outputs/report.md"), "report v1")
  fh_write_text_file(join_path(work, "outputs/sub/data.csv"), "a,b\n")
  check(!session_running(home, session), "terminal meta => not running")

  // A running session is not snapshotted: snapshot_outputs returns current artifacts.
  let running_session = "s-running-out"
  fh_launch(home, running_session, false)
  fh_write_text_file(
    join_path(work_dir(home, running_session), "outputs/early.txt"),
    "early",
  )
  check(session_running(home, running_session), "no meta => running")
  let while_running = match snapshot_outputs(home, running_session, limits) {
    Ok(value) => value
    Err(error) => fail("running snapshot failed: " + error)
  }
  @debug.assert_eq(while_running.length(), 0)
  @debug.assert_eq(db_artifact_rows(home, running_session).length(), 0)
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, running_session), "artifacts.json"),
    ),
    "running session gets no legacy artifacts.json",
  )
  check(
    !fh_exists(join_path(artifacts_root(home, running_session), "early.txt")),
    "running session gets no snapshot",
  )
  check(
    !fh_exists(files_session_dir_path(home, running_session)),
    "running session gets no files/<session> directory",
  )

  let first = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("first snapshot failed: " + error)
  }
  @debug.assert_eq(first.length(), 2)
  let mut report_artifact : Artifact? = None
  let mut data_artifact : Artifact? = None
  for artifact in first {
    check(artifact.from == "outputs", "from outputs")
    check(artifact.id.has_prefix("art_"), "artifact id prefix")
    check(artifact.created_at > 0L, "created_at set")
    check(artifact.bytes > 0L, "bytes set")
    check(artifact.sha256.length() == 64, "sha256 recorded")
    if artifact.path == "outputs/report.md" {
      report_artifact = Some(artifact)
    }
    if artifact.path == "outputs/sub/data.csv" {
      data_artifact = Some(artifact)
    }
  }
  let report = match report_artifact {
    Some(value) => value
    None => fail("report artifact missing")
  }
  let data = match data_artifact {
    Some(value) => value
    None => fail("data artifact missing")
  }
  @debug.assert_eq(report.title, "report.md")
  @debug.assert_eq(data.title, "data.csv")
  @debug.assert_eq(report.sha256, sha256_hex(b"report v1"))
  @debug.assert_eq(data.sha256, sha256_hex(b"a,b\n"))
  for index in 1..<first.length() {
    check(
      artifact_compare(first[index - 1], first[index]) <= 0,
      "artifacts ordered by created_at then id",
    )
  }
  let report_id = report.id
  let data_id = data.id
  let report_snapshot = match artifact_path(home, session, report_id) {
    Ok(Some(value)) => value
    Ok(None) => fail("report snapshot path missing")
    Err(error) => fail("artifact_path failed: " + error)
  }
  @debug.assert_eq(
    report_snapshot,
    join_path(
      join_path(
        join_path(artifacts_root(home, session), report_id),
        "outputs",
      ),
      "report.md",
    ),
  )
  @debug.assert_eq(fh_read_text_file(report_snapshot), "report v1")
  let data_snapshot = match artifact_path(home, session, data_id) {
    Ok(Some(value)) => value
    Ok(None) => fail("data snapshot path missing")
    Err(error) => fail("artifact_path failed: " + error)
  }
  @debug.assert_eq(fh_read_text_file(data_snapshot), "a,b\n")
  let rows = db_artifact_rows(home, session)
  @debug.assert_eq(rows.length(), 2)
  let mut row_report_id = ""
  let mut row_data_id = ""
  for row in rows {
    @debug.assert_eq(row.session, session)
    @debug.assert_eq(row.from, "outputs")
    match row.path {
      "outputs/report.md" => row_report_id = row.id
      "outputs/sub/data.csv" => row_data_id = row.id
      _ => fail("unexpected artifact row in DB: " + row.path)
    }
  }
  @debug.assert_eq(row_report_id, report_id)
  @debug.assert_eq(row_data_id, data_id)
  check(
    report_snapshot.has_prefix(files_session_dir_path(home, session)),
    "artifact snapshots live under files/<session>/",
  )
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, session), "artifacts.json"),
    ),
    "no legacy artifacts.json written under files/<session>/",
  )
  check(
    !fh_exists(join_path(session_dir_path(home, session), "artifacts.json")),
    "artifact metadata is not under the session record directory",
  )
  check(
    !fh_exists(join_path(session_dir_path(home, session), "artifacts")),
    "artifact snapshots are not under the session record directory",
  )

  // Idempotent: unchanged outputs keep the same artifact ids and count.
  let second = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("second snapshot failed: " + error)
  }
  @debug.assert_eq(second.length(), 2)
  let mut second_report_id = ""
  let mut second_data_id = ""
  for artifact in second {
    if artifact.path == "outputs/report.md" {
      second_report_id = artifact.id
    }
    if artifact.path == "outputs/sub/data.csv" {
      second_data_id = artifact.id
    }
  }
  @debug.assert_eq(second_report_id, report_id)
  @debug.assert_eq(second_data_id, data_id)

  // A missing snapshot for an unchanged artifact is repaired under the same id.
  @fs.remove(report_snapshot, allow_missing=true) catch {
    error =>
      fail("could not remove snapshot for repair test: " + error.to_string())
  }
  let repaired = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("repair snapshot failed: " + error)
  }
  let mut repaired_report_id = ""
  for artifact in repaired {
    if artifact.path == "outputs/report.md" {
      repaired_report_id = artifact.id
    }
  }
  @debug.assert_eq(repaired_report_id, report_id)
  @debug.assert_eq(fh_read_text_file(report_snapshot), "report v1")

  // Changed output gets a new id, replaces the entry and removes the old snapshot dir.
  fh_write_text_file(join_path(work, "outputs/report.md"), "report v2")
  let third = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("third snapshot failed: " + error)
  }
  @debug.assert_eq(third.length(), 2)
  let mut third_report : Artifact? = None
  let mut third_data_id = ""
  for artifact in third {
    if artifact.path == "outputs/report.md" {
      third_report = Some(artifact)
    }
    if artifact.path == "outputs/sub/data.csv" {
      third_data_id = artifact.id
    }
  }
  let new_report_meta = match third_report {
    Some(value) => value
    None => fail("changed report missing from snapshot")
  }
  check(new_report_meta.id != report_id, "changed output gets a new id")
  @debug.assert_eq(third_data_id, data_id)
  check(
    !fh_exists(join_path(artifacts_root(home, session), report_id)),
    "old snapshot directory removed",
  )
  @debug.assert_eq(artifact_path(home, session, report_id), Ok(None))
  let new_report = match artifact_path(home, session, new_report_meta.id) {
    Ok(Some(value)) => value
    Ok(None) => fail("new report snapshot missing")
    Err(error) => fail("artifact_path failed: " + error)
  }
  @debug.assert_eq(fh_read_text_file(new_report), "report v2")

  // New output adds an artifact; removing an output keeps its snapshot as history.
  fh_write_text_file(join_path(work, "outputs/third.txt"), "third")
  let fourth = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("fourth snapshot failed: " + error)
  }
  @debug.assert_eq(fourth.length(), 3)
  let mut third_id = ""
  for artifact in fourth {
    if artifact.path == "outputs/third.txt" {
      third_id = artifact.id
    }
  }
  check(third_id.length() > 0, "third artifact recorded")
  @fs.remove(join_path(work, "outputs/third.txt")) catch {
    error => fail("could not remove third output: " + error.to_string())
  }
  let fifth = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("fifth snapshot failed: " + error)
  }
  @debug.assert_eq(fifth.length(), 3)
  let mut third_kept = false
  for artifact in fifth {
    if artifact.path == "outputs/third.txt" && artifact.id == third_id {
      third_kept = true
    }
  }
  check(third_kept, "removed output keeps its artifact")
  check(
    artifact_path(home, session, third_id) is Ok(Some(_)),
    "removed output snapshot still readable",
  )

  // list_artifacts returns the same metadata without snapshotting.
  let listed = match list_artifacts(home, session) {
    Ok(value) => value
    Err(error) => fail("list_artifacts failed: " + error)
  }
  @debug.assert_eq(listed.length(), 3)

  // A session directory without a launch record is not running and can snapshot.
  let no_record = "s-norecord"
  fh_mkdir(session_dir_path(home, no_record))
  fh_write_text_file(
    join_path(work_dir(home, no_record), "outputs/note.txt"),
    "note",
  )
  let norecord = match snapshot_outputs(home, no_record, limits) {
    Ok(value) => value
    Err(error) => fail("no-record snapshot failed: " + error)
  }
  @debug.assert_eq(norecord.length(), 1)
  @debug.assert_eq(norecord[0].path, "outputs/note.txt")
  @debug.assert_eq(db_artifact_rows(home, no_record).length(), 1)
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, no_record), "artifacts.json"),
    ),
    "no-record snapshot writes no legacy artifacts.json",
  )
  check(
    !fh_exists(join_path(session_dir_path(home, no_record), "artifacts.json")),
    "no-record snapshot writes nothing under sessions/<session>/",
  )

  // A stopped launch record is not running even without a meta.json.
  let stopped = "s-stopped-out"
  fh_launch(home, stopped, true)
  fh_mkdir(session_dir_path(home, stopped))
  fh_write_text_file(join_path(work_dir(home, stopped), "outputs/x.txt"), "x")
  let stopped_snapshot = match snapshot_outputs(home, stopped, limits) {
    Ok(value) => value
    Err(error) => fail("stopped snapshot failed: " + error)
  }
  @debug.assert_eq(stopped_snapshot.length(), 1)
  @debug.assert_eq(db_artifact_rows(home, stopped).length(), 1)
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, stopped), "artifacts.json"),
    ),
    "stopped snapshot writes no legacy artifacts.json",
  )

  // No record and no session directory is not found.
  let missing = match snapshot_outputs(home, "s-missing-all", limits) {
    Ok(_) => fail("missing session should fail")
    Err(error) => error
  }
  check(is_not_found_error(missing), "missing session marker: " + missing)

  // A finished session with no outputs snapshots to an empty list.
  let empty = "s-empty-out"
  fh_launch(home, empty, true)
  fh_mkdir(session_dir_path(home, empty))
  let empty_snapshot = match snapshot_outputs(home, empty, limits) {
    Ok(value) => value
    Err(error) => fail("empty snapshot failed: " + error)
  }
  @debug.assert_eq(empty_snapshot.length(), 0)
  @debug.assert_eq(db_artifact_rows(home, empty).length(), 0)
  check(
    !fh_exists(join_path(files_session_dir_path(home, empty), "artifacts.json")),
    "empty snapshot writes no legacy artifacts.json",
  )
  cleanup(join_path(home, ".."))
}

///|
async test "files: pin_artifact snapshots, replaces, enforces limits; artifact previews and errors" {
  let home = fh_home("files-artifacts-pin")
  let limits = FileLimits::default()
  let session = "s-pin"
  let work = work_dir(home, session)
  fh_write_text_file(join_path(work, "notes.txt"), "v1")
  fh_write_text_file(join_path(work, "outputs/report.md"), "report")
  fh_write_text_file(join_path(work, "sources/docs/note.txt"), "source note")
  fh_write_bytes_file(join_path(work, "bin.dat"), b"\x00\x01")
  fh_write_text_file(join_path(work, "big.txt"), "0123456789")
  // Seed copy of notes.txt must lose to the working copy.
  fh_write_text_file(join_path(seed_dir(home, session), "notes.txt"), "seed")

  let (notes, created) = match
    pin_artifact(home, session, "notes.txt", None, limits) {
    Ok(value) => value
    Err(error) => fail("pin notes failed: " + error)
  }
  check(created, "first pin is created")
  @debug.assert_eq(notes.path, "notes.txt")
  @debug.assert_eq(notes.title, "notes.txt")
  @debug.assert_eq(notes.from, "pinned")
  @debug.assert_eq(notes.bytes, 2L)
  @debug.assert_eq(notes.sha256, sha256_hex(b"v1"))
  let notes_snapshot = match artifact_path(home, session, notes.id) {
    Ok(Some(value)) => value
    Ok(None) => fail("pinned snapshot missing")
    Err(error) => fail("artifact_path failed: " + error)
  }
  @debug.assert_eq(
    notes_snapshot,
    join_path(join_path(artifacts_root(home, session), notes.id), "notes.txt"),
  )
  check(
    notes_snapshot.has_prefix(files_session_dir_path(home, session)),
    "pinned snapshot lives under files/<session>/",
  )
  @debug.assert_eq(fh_read_text_file(notes_snapshot), "v1")
  let pinned_rows = db_artifact_rows(home, session)
  @debug.assert_eq(pinned_rows.length(), 1)
  @debug.assert_eq(pinned_rows[0].id, notes.id)
  @debug.assert_eq(pinned_rows[0].from, "pinned")
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, session), "artifacts.json"),
    ),
    "pin writes no legacy artifacts.json",
  )
  check(
    !fh_exists(join_path(session_dir_path(home, session), "artifacts.json")),
    "pin writes no artifacts.json under sessions/<session>/",
  )
  check(
    !fh_exists(session_dir_path(home, session)),
    "pin does not create the session record directory",
  )
  // The seed file copies nothing implicitly.
  check(
    !fh_exists(join_path(work, "notes-seed-copy")),
    "pin does not copy seed content",
  )

  // Same path + same sha returns the existing artifact, created = false.
  let (again, created_again) = match
    pin_artifact(home, session, "notes.txt", Some("ignored title"), limits) {
    Ok(value) => value
    Err(error) => fail("second pin failed: " + error)
  }
  check(!created_again, "second pin is not created")
  @debug.assert_eq(again, notes)
  let after_again = match list_artifacts(home, session) {
    Ok(value) => value
    Err(error) => fail("list_artifacts failed: " + error)
  }
  @debug.assert_eq(after_again.length(), 1)

  // Changed file replaces the pinned entry with a new id and title.
  fh_write_text_file(join_path(work, "notes.txt"), "v2")
  let (changed, changed_created) = match
    pin_artifact(home, session, "notes.txt", Some("My notes"), limits) {
    Ok(value) => value
    Err(error) => fail("changed pin failed: " + error)
  }
  check(changed_created, "changed pin is created")
  check(changed.id != notes.id, "changed pin gets a new id")
  @debug.assert_eq(changed.path, "notes.txt")
  @debug.assert_eq(changed.title, "My notes")
  @debug.assert_eq(changed.sha256, sha256_hex(b"v2"))
  check(
    !fh_exists(join_path(artifacts_root(home, session), notes.id)),
    "old pinned snapshot removed",
  )
  let listed = match list_artifacts(home, session) {
    Ok(value) => value
    Err(error) => fail("list_artifacts failed: " + error)
  }
  @debug.assert_eq(listed.length(), 1)
  @debug.assert_eq(listed[0].id, changed.id)

  // Blank title falls back to the basename.
  let (source_note, _) = match
    pin_artifact(home, session, "sources/docs/note.txt", Some("  "), limits) {
    Ok(value) => value
    Err(error) => fail("pin source failed: " + error)
  }
  @debug.assert_eq(source_note.path, "sources/docs/note.txt")
  @debug.assert_eq(source_note.title, "note.txt")
  @debug.assert_eq(source_note.from, "pinned")
  let source_snapshot = match artifact_path(home, session, source_note.id) {
    Ok(Some(value)) => value
    Ok(None) => fail("source snapshot missing")
    Err(error) => fail("artifact_path failed: " + error)
  }
  @debug.assert_eq(
    source_snapshot,
    join_path(
      join_path(
        join_path(
          join_path(artifacts_root(home, session), source_note.id),
          "sources",
        ),
        "docs",
      ),
      "note.txt",
    ),
  )
  @debug.assert_eq(fh_read_text_file(source_snapshot), "source note")

  // A pinned output coexists with the outputs artifact for the same path.
  let (report_pin, _) = match
    pin_artifact(home, session, "outputs/report.md", None, limits) {
    Ok(value) => value
    Err(error) => fail("pin report failed: " + error)
  }
  @debug.assert_eq(report_pin.from, "pinned")
  // Snapshotting requires the session record directory to exist; pinning did not create it.
  fh_mkdir(session_dir_path(home, session))
  let snapshot = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("snapshot with pinned failed: " + error)
  }
  // Three pinned artifacts (notes, source note, pinned report) plus one outputs entry.
  @debug.assert_eq(snapshot.length(), 4)
  let mut outputs_report = 0
  let mut pinned_report = 0
  for artifact in snapshot {
    if artifact.path == "outputs/report.md" && artifact.from == "outputs" {
      outputs_report += 1
    }
    if artifact.path == "outputs/report.md" && artifact.from == "pinned" {
      pinned_report += 1
    }
  }
  @debug.assert_eq(outputs_report, 1)
  @debug.assert_eq(pinned_report, 1)
  @debug.assert_eq(db_artifact_rows(home, session).length(), 4)
  check(
    !fh_exists(join_path(session_dir_path(home, session), "artifacts.json")),
    "snapshot facts stay out of the session record directory",
  )
  check(
    !fh_exists(join_path(session_dir_path(home, session), "artifacts")),
    "snapshot directories stay out of the session record directory",
  )

  // Seed-only session: pin resolves under the seed when no work copy exists.
  fh_write_text_file(
    join_path(seed_dir(home, "s-seedpin"), "only-seed.txt"),
    "seed",
  )
  let (seed_pin, seed_created) = match
    pin_artifact(home, "s-seedpin", "only-seed.txt", None, limits) {
    Ok(value) => value
    Err(error) => fail("seed pin failed: " + error)
  }
  check(seed_created, "seed pin created")
  @debug.assert_eq(seed_pin.bytes, 4L)
  @debug.assert_eq(db_artifact_rows(home, "s-seedpin").length(), 1)
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, "s-seedpin"), "artifacts.json"),
    ),
    "seed-only pin writes no legacy artifacts.json",
  )
  check(
    !fh_exists(session_dir_path(home, "s-seedpin")),
    "seed-only pin does not create the session record directory",
  )

  // Errors on pin.
  let missing = match pin_artifact(home, session, "nope.txt", None, limits) {
    Ok(_) => fail("missing pin should fail")
    Err(error) => error
  }
  check(is_not_found_error(missing), "missing pin marker: " + missing)
  let directory = match pin_artifact(home, session, "sources", None, limits) {
    Ok(_) => fail("directory pin should fail")
    Err(error) => error
  }
  check(is_invalid_path_error(directory), "directory pin marker: " + directory)
  let traversal = match pin_artifact(home, session, "../escape", None, limits) {
    Ok(_) => fail("traversal pin should fail")
    Err(error) => error
  }
  check(is_invalid_path_error(traversal), "traversal pin marker: " + traversal)

  // Byte limit on pin and on snapshot outputs.
  let small_artifacts = FileLimits::default()
  small_artifacts.max_artifact_bytes = 5L
  let big_pin = match
    pin_artifact(home, session, "big.txt", None, small_artifacts) {
    Ok(_) => fail("oversize pin should fail")
    Err(error) => error
  }
  check(is_too_large_error(big_pin), "oversize pin marker: " + big_pin)

  // Artifact previews and downloads.
  let report_preview = match
    artifact_preview(home, session, report_pin.id, limits) {
    Ok(value) => value
    Err(error) => fail("artifact preview failed: " + error)
  }
  @debug.assert_eq(report_preview.bytes, b"report")
  @debug.assert_eq(report_preview.content_type, "text/plain; charset=utf-8")
  @debug.assert_eq(report_preview.disposition, "inline")
  @debug.assert_eq(report_preview.filename, "report.md")
  let report_bytes = match artifact_bytes(home, session, report_pin.id) {
    Ok(value) => value
    Err(error) => fail("artifact_bytes failed: " + error)
  }
  @debug.assert_eq(report_bytes, b"report")
  let info = match artifact_info(home, session, report_pin.id) {
    Ok(Some(value)) => value
    Ok(None) => fail("artifact_info returned None")
    Err(error) => fail("artifact_info failed: " + error)
  }
  @debug.assert_eq(info.path, "outputs/report.md")

  // Binary artifact: download works, preview is 415.
  let (binary, _) = match pin_artifact(home, session, "bin.dat", None, limits) {
    Ok(value) => value
    Err(error) => fail("pin binary failed: " + error)
  }
  let binary_preview = match
    artifact_preview(home, session, binary.id, limits) {
    Ok(_) => fail("binary artifact should not preview")
    Err(error) => error
  }
  check(
    is_preview_unsupported(binary_preview),
    "binary artifact preview marker: " + binary_preview,
  )
  let binary_bytes = match artifact_bytes(home, session, binary.id) {
    Ok(value) => value
    Err(error) => fail("binary artifact_bytes failed: " + error)
  }
  @debug.assert_eq(binary_bytes, b"\x00\x01")

  // Oversize artifact preview is 413.
  let (big, _) = match pin_artifact(home, session, "big.txt", None, limits) {
    Ok(value) => value
    Err(error) => fail("pin big failed: " + error)
  }
  let tiny_preview = FileLimits::default()
  tiny_preview.max_preview_bytes = 4L
  let big_preview = match
    artifact_preview(home, session, big.id, tiny_preview) {
    Ok(_) => fail("oversize artifact preview should fail")
    Err(error) => error
  }
  check(
    is_preview_too_large(big_preview),
    "artifact preview 413 marker: " + big_preview,
  )

  // Unknown / invalid artifact ids.
  @debug.assert_eq(
    artifact_path(home, session, "art_" + "0".repeat(24)),
    Ok(None),
  )
  @debug.assert_eq(artifact_path(home, session, "../escape"), Ok(None))
  @debug.assert_eq(artifact_info(home, session, "../escape"), Ok(None))
  let unknown_preview = match
    artifact_preview(home, session, "art_" + "0".repeat(24), limits) {
    Ok(_) => fail("unknown artifact preview should fail")
    Err(error) => error
  }
  check(is_not_found_error(unknown_preview), "unknown preview marker")
  let unknown_bytes = match
    artifact_bytes(home, session, "art_" + "0".repeat(24)) {
    Ok(_) => fail("unknown artifact download should fail")
    Err(error) => error
  }
  check(is_not_found_error(unknown_bytes), "unknown bytes marker")

  // Count limit and replacement at the limit.
  let limit_home = fh_home("files-artifacts-limit")
  let limit_session = "s-limit"
  let limit_work = work_dir(limit_home, limit_session)
  fh_write_text_file(join_path(limit_work, "a.txt"), "a1")
  fh_write_text_file(join_path(limit_work, "b.txt"), "b")
  let limit_limits = FileLimits::default()
  limit_limits.max_artifacts = 1
  let (first_art, _) = match
    pin_artifact(limit_home, limit_session, "a.txt", None, limit_limits) {
    Ok(value) => value
    Err(error) => fail("limit pin a failed: " + error)
  }
  let over_count = match
    pin_artifact(limit_home, limit_session, "b.txt", None, limit_limits) {
    Ok(_) => fail("second artifact should hit the count limit")
    Err(error) => error
  }
  check(is_conflict_error(over_count), "artifact count marker: " + over_count)
  fh_write_text_file(join_path(limit_work, "a.txt"), "a2")
  let (replaced, replaced_created) = match
    pin_artifact(limit_home, limit_session, "a.txt", None, limit_limits) {
    Ok(value) => value
    Err(error) => fail("pin replacement at the limit failed: " + error)
  }
  check(replaced_created, "replacement is created")
  check(replaced.id != first_art.id, "replacement gets a new id")
  let final_list = match list_artifacts(limit_home, limit_session) {
    Ok(value) => value
    Err(error) => fail("limit list_artifacts failed: " + error)
  }
  @debug.assert_eq(final_list.length(), 1)

  cleanup(join_path(home, ".."))
  cleanup(join_path(limit_home, ".."))
}

// --- K8s workspace volume -------------------------------------------------------------

///|
fn fh_mount(mounts : Array[Json], name : String) -> Json raise {
  for mount in mounts {
    if json_get_string(mount, "name") == Some(name) {
      return mount
    }
  }
  fail("missing volumeMount " + name)
}

///|
test "files: k8s manifest workspace volume follows state_pvc" {
  let session = "sess-1"
  // Without a shared claim: emptyDir workspace and a plain /work mount.
  let plain = LauncherSettings::new()
  plain.image = "limes:test"
  let manifest = match
    pod_manifest(
      plain,
      session,
      SessionSpec::new("task"),
      GatewayKeySource::Secret("limes-credentials"),
    ) {
    Ok(value) => value
    Err(error) => fail("pod_manifest failed: " + error)
  }
  let volumes = k8s_manifest_volumes(manifest)
  @debug.assert_eq(volumes.length(), 8)
  let workspace_volume = k8s_volume(volumes, "workspace")
  check(
    json_get(workspace_volume, "emptyDir") is Some(_),
    "workspace is emptyDir without state_pvc",
  )
  check(
    json_get(workspace_volume, "persistentVolumeClaim") is None,
    "no workspace claim without state_pvc",
  )
  let state_volume = k8s_volume(volumes, "state")
  check(
    json_get(state_volume, "emptyDir") is Some(_),
    "state is emptyDir without state_pvc",
  )
  let agent = k8s_container(k8s_manifest_containers(manifest), "agent")
  let agent_mounts = match json_path(agent, ["volumeMounts"]) {
    Some(Array(items)) => items
    _ => fail("agent has no volumeMounts")
  }
  let plain_mount = fh_mount(agent_mounts, "workspace")
  @debug.assert_eq(json_path_string(plain_mount, ["mountPath"]), Some("/work"))
  @debug.assert_eq(json_path_bool(plain_mount, ["readOnly"]), Some(true))
  check(
    json_get(plain_mount, "subPath") is None,
    "no subPath without state_pvc",
  )

  // With the shared claim: the workspace volume is that claim and /work is its
  // workspaces/<session> subPath, still read-only.
  let claimed = LauncherSettings::new()
  claimed.image = "limes:test"
  claimed.state_pvc = Some("limes-session-records")
  let manifest2 = match
    pod_manifest(
      claimed,
      session,
      SessionSpec::new("task"),
      GatewayKeySource::Secret("limes-credentials"),
    ) {
    Ok(value) => value
    Err(error) => fail("pod_manifest with claim failed: " + error)
  }
  let volumes2 = k8s_manifest_volumes(manifest2)
  @debug.assert_eq(volumes2.length(), 8)
  let workspace_volume2 = k8s_volume(volumes2, "workspace")
  @debug.assert_eq(
    json_path_string(workspace_volume2, ["persistentVolumeClaim", "claimName"]),
    Some("limes-session-records"),
  )
  check(
    json_get(workspace_volume2, "emptyDir") is None,
    "workspace is not emptyDir with state_pvc",
  )
  let state_volume2 = k8s_volume(volumes2, "state")
  @debug.assert_eq(
    json_path_string(state_volume2, ["persistentVolumeClaim", "claimName"]),
    Some("limes-session-records"),
  )
  let agent2 = k8s_container(k8s_manifest_containers(manifest2), "agent")
  let agent_mounts2 = match json_path(agent2, ["volumeMounts"]) {
    Some(Array(items)) => items
    _ => fail("agent has no volumeMounts")
  }
  let claimed_mount = fh_mount(agent_mounts2, "workspace")
  @debug.assert_eq(
    json_path_string(claimed_mount, ["mountPath"]),
    Some("/work"),
  )
  @debug.assert_eq(
    json_path_string(claimed_mount, ["subPath"]),
    Some("workspaces/" + session),
  )
  @debug.assert_eq(json_path_bool(claimed_mount, ["readOnly"]), Some(true))
  // Other mounts are unchanged: no human claim here, no subPath on /human.
  let human_mount = fh_mount(agent_mounts2, "human")
  @debug.assert_eq(json_path_string(human_mount, ["mountPath"]), Some("/human"))
  check(
    json_get(human_mount, "subPath") is None,
    "human mount without human_pvc has no subPath",
  )
  // The gateway never gets the workspace mount.
  let gateway = k8s_container(k8s_manifest_containers(manifest2), "gateway")
  let gateway_mounts = match json_path(gateway, ["volumeMounts"]) {
    Some(Array(items)) => items
    _ => fail("gateway has no volumeMounts")
  }
  for mount in gateway_mounts {
    check(
      json_get_string(mount, "name") != Some("workspace"),
      "gateway has no workspace mount",
    )
  }
}

// --- begin quotas and tampered metadata -----------------------------------------------

///|
async test "files: upload begin enforces staged count and total byte quota" {
  let home = fh_home("files-begin-quota")
  let limits = FileLimits::default()
  let _ = fh_stage(home, "first.txt", b"hello", limits)

  let count_limits = FileLimits::default()
  count_limits.max_sources = 1
  let too_many = match
    upload_begin(home, "second.txt", 1L, None, count_limits) {
    Ok(_) => fail("staged count limit should reject begin")
    Err(error) => error
  }
  check(is_conflict_error(too_many), "staged count marker: " + too_many)

  let byte_limits = FileLimits::default()
  byte_limits.max_session_source_bytes = 7L
  let over_total = match
    upload_begin(home, "second.txt", 3L, None, byte_limits) {
    Ok(_) => fail("staged byte quota should reject begin")
    Err(error) => error
  }
  check(is_too_large_error(over_total), "staged byte marker: " + over_total)
  // Exactly reaching the quota is allowed (5 staged + 2 new = 7).
  let at_total = match upload_begin(home, "second.txt", 2L, None, byte_limits) {
    Ok(value) => value
    Err(error) => fail("exactly at the byte quota should succeed: " + error)
  }
  check(is_valid_upload_id(at_total.upload_id), "second upload allocated")
  cleanup(join_path(home, ".."))
}

///|
async test "files: artifact snapshot limit, DB facts, session decoys and tampered rows" {
  let home = fh_home("files-tampered")
  let session = "s-limit-out"
  fh_launch(home, session, true)
  fh_mkdir(session_dir_path(home, session))
  // Decoys in the agent-writable session record directory must be ignored: host file
  // facts are rows in console.db and snapshots live under files/<session>/.
  fh_write_text_file(
    join_path(session_dir_path(home, session), "sources.json"),
    "{\"not\":\"the real sources\"}",
  )
  fh_write_text_file(
    join_path(session_dir_path(home, session), "artifacts.json"),
    "{\"not\":\"the real artifacts\"}",
  )
  check(
    artifacts_root(home, session) ==
    join_path(files_session_dir_path(home, session), "artifacts"),
    "artifact snapshot root is files/<session>/artifacts",
  )
  let no_sources = match session_sources(home, session) {
    Ok(value) => value
    Err(error) => fail("decoy sources.json should be ignored: " + error)
  }
  @debug.assert_eq(no_sources.length(), 0)
  let no_artifacts = match list_artifacts(home, session) {
    Ok(value) => value
    Err(error) => fail("decoy artifacts.json should be ignored: " + error)
  }
  @debug.assert_eq(no_artifacts.length(), 0)
  @debug.assert_eq(db_facts_mode(home, session), None)
  @debug.assert_eq(db_artifact_rows(home, session).length(), 0)
  let work = work_dir(home, session)
  fh_write_text_file(join_path(work, "outputs/a.txt"), "a")
  fh_write_text_file(join_path(work, "outputs/b.txt"), "b")

  // Snapshot count limit: two outputs with max_artifacts = 1 is a conflict, and
  // nothing is written under files/<session>/ or console.db either.
  let count_limits = FileLimits::default()
  count_limits.max_artifacts = 1
  let too_many = match snapshot_outputs(home, session, count_limits) {
    Ok(_) => fail("snapshot count limit should conflict")
    Err(error) => error
  }
  check(is_conflict_error(too_many), "snapshot count marker: " + too_many)
  @debug.assert_eq(db_artifact_rows(home, session).length(), 0)
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, session), "artifacts.json"),
    ),
    "failed snapshot writes no legacy artifacts.json",
  )
  check(
    !fh_exists(artifacts_root(home, session)),
    "failed snapshot writes no snapshot dirs",
  )
  check(
    !fh_exists(files_session_dir_path(home, session)),
    "failed snapshot creates no files/<session> directory",
  )

  // A valid snapshot works and lists both outputs; the decoys are still ignored.
  let limits = FileLimits::default()
  let artifacts = match snapshot_outputs(home, session, limits) {
    Ok(value) => value
    Err(error) => fail("valid snapshot failed: " + error)
  }
  @debug.assert_eq(artifacts.length(), 2)
  let rows = db_artifact_rows(home, session)
  @debug.assert_eq(rows.length(), 2)
  check(
    !fh_exists(
      join_path(files_session_dir_path(home, session), "artifacts.json"),
    ),
    "snapshot writes no legacy artifacts.json",
  )
  for artifact in artifacts {
    let snapshot_path = match artifact_path(home, session, artifact.id) {
      Ok(Some(value)) => value
      Ok(None) => fail("snapshot path missing for " + artifact.id)
      Err(error) => fail("artifact_path failed: " + error)
    }
    check(
      snapshot_path.has_prefix(files_session_dir_path(home, session)),
      "artifact snapshot lives under files/<session>/",
    )
    check(
      !snapshot_path.has_prefix(session_dir_path(home, session)),
      "artifact snapshot is not under sessions/<session>/",
    )
  }
  let decoy_artifacts = fh_read_text_file(
    join_path(session_dir_path(home, session), "artifacts.json"),
  )
  check(
    contains(decoy_artifacts, "the real artifacts"),
    "decoy artifacts.json in sessions/ is left untouched",
  )
  let decoy_sources = fh_read_text_file(
    join_path(session_dir_path(home, session), "sources.json"),
  )
  check(
    contains(decoy_sources, "the real sources"),
    "decoy sources.json in sessions/ is left untouched",
  )

  // Tampered artifact rows in the DB: an id that would escape the artifact store is
  // rejected on load, so list/artifact_path never build a path from it.
  let tamper = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => fail("could not open the DB for tampering: " + error)
  }
  defer tamper.close()
  match
    tamper.save_artifacts(session, [
      @db.ArtifactRow::{
        id: "../escape",
        session,
        title: "x",
        path: "outputs/a.txt",
        bytes: 1L,
        sha256: sha256_hex(b"a"),
        from: "outputs",
        created_at: 1L,
      },
    ]) {
    Ok(_) => ()
    Err(error) => fail("could not write a tampered artifact row: " + error)
  }
  let tampered = match list_artifacts(home, session) {
    Ok(_) => fail("tampered artifact row should be rejected")
    Err(error) => error
  }
  check(contains(tampered, "invalid id"), "tampered id error: " + tampered)
  @debug.assert_eq(artifact_path(home, session, "../escape"), Ok(None))

  // A valid artifact id with an escaping stored path is rejected too.
  let bad_id = "art_" + "0".repeat(24)
  match
    tamper.save_artifacts(session, [
      @db.ArtifactRow::{
        id: bad_id,
        session,
        title: "x",
        path: "../escape",
        bytes: 1L,
        sha256: sha256_hex(b"a"),
        from: "outputs",
        created_at: 1L,
      },
    ]) {
    Ok(_) => ()
    Err(error) => fail("could not write a tampered artifact path: " + error)
  }
  let tampered_path = match list_artifacts(home, session) {
    Ok(_) => fail("tampered artifact path should be rejected")
    Err(error) => error
  }
  check(
    contains(tampered_path, "invalid path"),
    "tampered path error: " + tampered_path,
  )
  let info_error = match artifact_info(home, session, bad_id) {
    Ok(_) => fail("tampered artifact row should be rejected by artifact_info")
    Err(error) => error
  }
  check(
    contains(info_error, "invalid path"),
    "tampered info error: " + info_error,
  )
  let path_error = match artifact_path(home, session, bad_id) {
    Ok(_) => fail("tampered artifact row should be rejected by artifact_path")
    Err(error) => error
  }
  check(
    contains(path_error, "invalid path"),
    "tampered artifact_path error: " + path_error,
  )

  // A tampered source row with an escaping path cannot even be saved: the DB's
  // save_sources validation rejects an upload path outside "sources/".
  let bad_src_id = "src_" + "0".repeat(24)
  let bad_path_save = match
    tamper.save_sources(session, "files", [
      @db.SourceRow::{
        id: bad_src_id,
        session,
        kind: "upload",
        title: "x",
        path: "../escape",
        bytes: 1L,
        sha256: sha256_hex(b"a"),
        original_name: "x",
        created_at: 1L,
        url: None,
        ref: None,
        commit: None,
      },
    ]) {
    Ok(_) =>
      fail("an upload source path outside sources/ must be rejected by the DB")
    Err(error) => error
  }
  check(
    contains(bad_path_save, "path must be a relative path under"),
    "tampered source path save error: " + bad_path_save,
  )

  // A tampered source id is rejected too.
  match
    tamper.save_sources(session, "files", [
      @db.SourceRow::{
        id: "../escape",
        session,
        kind: "upload",
        title: "x",
        path: "sources/a.txt",
        bytes: 1L,
        sha256: sha256_hex(b"a"),
        original_name: "a.txt",
        created_at: 1L,
        url: None,
        ref: None,
        commit: None,
      },
    ]) {
    Ok(_) => ()
    Err(error) => fail("could not write a tampered source id: " + error)
  }
  let tampered_source_id = match session_sources(home, session) {
    Ok(_) => fail("tampered source id should be rejected")
    Err(error) => error
  }
  check(
    contains(tampered_source_id, "invalid id"),
    "tampered source id error: " + tampered_source_id,
  )
  cleanup(join_path(home, ".."))
}
