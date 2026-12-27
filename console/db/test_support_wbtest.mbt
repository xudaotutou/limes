///|
/// Shared helpers for the `console/db` whitebox suite: temp state roots, raw access to the
/// open handle for assertion queries, and small row/JSON builders.

///|
fn check(condition : Bool, message : String) -> Unit raise {
  if !condition {
    fail(message)
  }
}

///|
#cfg(platform="windows")
fn temp_base_dir() -> String {
  match @env.get_env_var("TEMP") {
    Some(value) => if value != "" { value } else { temp_base_dir_tmp() }
    None => temp_base_dir_tmp()
  }
}

///|
#cfg(platform="windows")
fn temp_base_dir_tmp() -> String {
  match @env.get_env_var("TMP") {
    Some(value) => if value != "" { value } else { "." }
    None => "."
  }
}

///|
#cfg(not(platform="windows"))
fn temp_base_dir() -> String {
  match @env.get_env_var("TMPDIR") {
    Some(value) if value != "" => value
    _ => "/tmp"
  }
}

///|
fn temp_root(tag : String) -> String {
  let initial = join_path(
    temp_base_dir(),
    "limes-db-" + tag + "-" + @env.now().to_string(),
  )
  let mut path = initial
  let mut suffix = 0
  while @fs.path_exists(path) {
    suffix += 1
    path = initial + "-" + suffix.to_string()
  }
  path
}

///|
fn make_home(tag : String) -> String raise {
  let path = temp_root(tag)
  match ensure_dir_all(path) {
    Ok(_) => ()
    Err(error) => fail("could not create " + path + ": " + error)
  }
  path
}

///|
fn remove_tree(path : String) -> Unit {
  match current_kind(path) {
    @fs.Directory => {
      let names : Array[String] = @fs.read_dir(path).to_owned() catch {
        _ => []
      }
      for name in names {
        remove_tree(join_path(path, name))
      }
      @fs.remove_dir(path) catch {
        _ => ()
      }
    }
    @fs.Unknown => ()
    _ => @fs.remove_file(path) catch { _ => () }
  }
}

///|
fn write_file(path : String, text : String) -> Unit raise {
  let parent = parent_dir(path)
  if parent.length() > 0 && parent != "." {
    match ensure_dir_all(parent) {
      Ok(_) => ()
      Err(error) => fail("could not create " + parent + ": " + error)
    }
  }
  @fs.write_string_to_file(path, text) catch {
    @fs.IOError(message) => fail("could not write " + path + ": " + message)
  }
}

///|
fn exists(path : String) -> Bool {
  @fs.path_exists(path)
}

///|
/// Open the raw handle at `path` (creating the file), for setting up fixtures or asking
/// assertion queries.
fn raw_open_path(path : String) -> @sqlite3.Connection raise {
  match open_raw(path) {
    Ok(handle) => handle
    Err(error) => fail(error)
  }
}

///|
fn raw_close(handle : @sqlite3.Connection) -> Unit {
  close_connection(handle)
}

///|
fn raw_exec_ok(handle : @sqlite3.Connection, sql : String) -> Unit raise {
  match exec_sql(handle, sql) {
    Ok(_) => ()
    Err(error) => fail("exec failed for " + sql + ": " + error)
  }
}

///|
fn raw_exec_error(handle : @sqlite3.Connection, sql : String) -> String {
  match exec_sql(handle, sql) {
    Ok(_) => ""
    Err(error) => error
  }
}

///|
fn raw_text(handle : @sqlite3.Connection, sql : String) -> Array[String] raise {
  match query_text_column(handle, sql, []) {
    Ok(values) => values
    Err(error) => fail("query failed for " + sql + ": " + error)
  }
}

///|
fn raw_text_bind(
  handle : @sqlite3.Connection,
  sql : String,
  binds : Array[Bind],
) -> Array[String] raise {
  match query_text_column(handle, sql, binds) {
    Ok(values) => values
    Err(error) => fail("query failed for " + sql + ": " + error)
  }
}

///|
fn raw_int(handle : @sqlite3.Connection, sql : String) -> Array[Int64] raise {
  match query_int_column(handle, sql, []) {
    Ok(values) => values
    Err(error) => fail("query failed for " + sql + ": " + error)
  }
}

///|
fn raw_text_one(handle : @sqlite3.Connection, sql : String) -> String raise {
  let values = raw_text(handle, sql)
  if values.length() != 1 {
    fail(
      "expected one row from " + sql + ", got " + values.length().to_string(),
    )
  }
  values[0]
}

///|
fn raw_int_one(handle : @sqlite3.Connection, sql : String) -> Int64 raise {
  let values = raw_int(handle, sql)
  if values.length() != 1 {
    fail(
      "expected one row from " + sql + ", got " + values.length().to_string(),
    )
  }
  values[0]
}

///|
/// The permission bits of `path` as the octal digits `stat -c %a` prints ("600"). The
/// community SQLite client exposes no stat/mode API, so the tests ask the system; this is
/// test tooling only (Linux/CI), not production code.
#cfg(not(platform="windows"))
async fn file_mode(path : String) -> String {
  let result = @process.run(
    "stat",
    ["-c", "%a", path],
    inherit_env=true,
    stdin=Empty,
    stdout=Collect,
    stderr=Collect,
    cancel_handler=@process.hard_cancel(),
  ) catch {
    error => fail("could not stat " + path + ": " + error.to_string())
  }
  if result.exit_code != 0 {
    fail(
      "stat failed for " +
      path +
      ": " +
      @utf8.decode_lossy(result.stderr_binary()),
    )
  }
  @utf8.decode_lossy(result.stdout_binary()).trim().to_owned()
}

///|
/// Assert `path` has owner-only POSIX mode 0600. Windows has no POSIX permission bits, so
/// this assertion is POSIX-only; the portable assertions around it still run everywhere.
#cfg(not(platform="windows"))
async fn assert_posix_file_mode_0600(path : String) -> Unit raise {
  let mode = file_mode(path)
  if mode != "600" {
    fail("expected " + path + " to have mode 600, got " + mode)
  }
}

///|
#cfg(platform="windows")
fn assert_posix_file_mode_0600(_path : String) -> Unit {
  ()
}

///|
#cfg(platform="windows")
async test "db: Windows async process runtime is available" {
  @async.sleep(0)
  let result = @process.run(
    "cmd",
    ["/c", "exit", "0"],
    inherit_env=true,
    stdin=Empty,
    stdout=Collect,
    stderr=Collect,
    cancel_handler=@process.hard_cancel(),
  ) catch {
    error => fail("could not run cmd: " + error.to_string())
  }
  if result.exit_code != 0 {
    fail("cmd exited with " + result.exit_code.to_string())
  }
}

///|
fn open_ok(home : String) -> ControlDb raise {
  match open_control_db(home) {
    Ok(db) => db
    Err(error) => fail("open_control_db failed: " + error)
  }
}

///|
fn open_err(home : String) -> String raise {
  match open_control_db(home) {
    Ok(db) => {
      db.close()
      fail("open_control_db should have failed for " + home)
    }
    Err(error) => error
  }
}

///|
/// A minimal valid launch record JSON line (the full record shape the launcher writes).
fn launch_json(ts : Int64, session : String, request_id : String?) -> String {
  let base = "{\"ts\":" +
    ts.to_string() +
    ",\"session\":\"" +
    session +
    "\",\"backend\":\"local\",\"task\":\"task\",\"containers\":[\"c1\"]"
  match request_id {
    Some(value) => base + ",\"request_id\":\"" + value + "\"}"
    None => base + "}"
  }
}

///|
fn source_row(
  session : String,
  hex_digit : String,
  name : String,
  created_at : Int64,
) -> SourceRow {
  {
    id: "src_" + hex_digit.repeat(24),
    session,
    kind: "upload",
    title: name,
    path: "sources/" + name,
    bytes: 3L,
    sha256: "a".repeat(64),
    original_name: name,
    created_at,
    url: None,
    ref: None,
    commit: None,
  }
}

///|
/// A 40-lowercase-hex commit id made of one repeated hex digit (for git source rows).
fn commit_sha(hex_digit : String) -> String {
  hex_digit.repeat(40)
}

///|
/// A valid git source row for `save_sources(..., "repo", [row])`.
fn git_source_row(
  session : String,
  hex_digit : String,
  url : String,
  ref : String?,
  commit : String,
  created_at : Int64,
) -> SourceRow {
  {
    id: "src_" + hex_digit.repeat(24),
    session,
    kind: "git",
    title: "repo",
    path: "",
    bytes: 0L,
    sha256: "",
    original_name: url,
    created_at,
    url: Some(url),
    ref,
    commit: Some(commit),
  }
}

///|
fn project_row(
  hex_digit : String,
  name : String,
  repo_url : String,
  ref : String?,
  instructions : String,
  created_at : Int64,
  updated_at : Int64,
) -> ProjectRow {
  {
    id: "prj_" + hex_digit.repeat(24),
    name,
    repo_url,
    ref,
    instructions,
    created_at,
    updated_at,
  }
}

///|
fn artifact_row(
  session : String,
  hex_digit : String,
  path : String,
  from : String,
  created_at : Int64,
) -> ArtifactRow {
  {
    id: "art_" + hex_digit.repeat(24),
    session,
    title: path,
    path,
    bytes: 4L,
    sha256: "b".repeat(64),
    from,
    created_at,
  }
}

///|
fn has_trigger(handle : @sqlite3.Connection, name : String) -> Bool raise {
  let rows = raw_text_bind(
    handle,
    "SELECT name FROM sqlite_master WHERE type = 'trigger' AND name = ?",
    [Bind::Text(name)],
  )
  rows.length() == 1
}

///|
fn[T] expect_some(value : T?, what : String) -> T raise {
  match value {
    Some(text) => text
    None => fail("expected Some for " + what)
  }
}

///|
fn[T] expect_none(value : T?, what : String) -> Unit raise {
  match value {
    None => ()
    Some(_) => fail("expected None for " + what)
  }
}

///|
fn contains_value(values : Array[String], target : String) -> Bool {
  for value in values {
    if value == target {
      return true
    }
  }
  false
}

///|
fn human_row(
  session : String,
  hex_digit : String,
  name : String,
  bytes : Int64,
  created_at : Int64,
) -> HumanFileRow {
  {
    id: "hf_" + hex_digit.repeat(24),
    session,
    name,
    bytes,
    sha256: "c".repeat(64),
    created_at,
  }
}

///|
/// Assert `save_sources` rejects the input with the `could not save sources: ` prefix and
/// a message containing `needle`.
fn expect_save_error(
  db : ControlDb,
  session : String,
  mode : String,
  rows : Array[SourceRow],
  needle : String,
) -> Unit raise {
  match db.save_sources(session, mode, rows) {
    Ok(_) =>
      fail(
        "save_sources should fail (expected " +
        needle +
        ") for mode " +
        mode +
        " with " +
        rows.length().to_string() +
        " rows",
      )
    Err(error) => {
      check(
        error.has_prefix("could not save sources: "),
        "error prefix: " + error,
      )
      check(error.contains(needle), "expected [" + needle + "] in: " + error)
    }
  }
}

///|
fn tool_id(hex_digit : String) -> String {
  "tl_" + hex_digit.repeat(24)
}

///|
fn build_id(hex_digit : String) -> String {
  "tb_" + hex_digit.repeat(24)
}

///|
fn grant_id(hex_digit : String) -> String {
  "tg_" + hex_digit.repeat(24)
}

///|
/// A pending tool row with pure-compute defaults (`requested_permissions="{}"`). Tests
/// mutate fields with struct-update syntax (`{ ..tool_row(...), requested_permissions: ... }`).
fn tool_row(
  hex_digit : String,
  name : String,
  version : String,
  scope : String,
  session_id : String?,
  created_at : Int64,
) -> ToolRow {
  {
    id: tool_id(hex_digit),
    name,
    version,
    description: "does " + name,
    manifest_json: "{\"name\":\"" + name + "\",\"version\":\"" + version + "\"}",
    manifest_sha256: "a".repeat(64),
    wasm_sha256: "b".repeat(64),
    entry: name + ".wasm",
    requested_permissions: "{}",
    status: "pending",
    scope,
    session_id,
    created_by: "session:s1",
    created_at,
    activated_at: None,
    revoked_at: None,
  }
}

///|
fn tool_build_row(
  hex_digit : String,
  tool : ToolRow,
  created_at : Int64,
) -> ToolBuildRow {
  {
    id: build_id(hex_digit),
    tool_id: tool.id,
    session_id: tool.session_id,
    source_sha256: "c".repeat(64),
    wasm_sha256: tool.wasm_sha256,
    artifact_dir: "candidates/" + tool.id,
    validation_json: "{\"ok\":true}",
    validation_status: "valid",
    created_at,
  }
}

///|
fn[T] expect_result_error(
  result : Result[T, String],
  prefix : String,
  needle : String,
) -> Unit raise {
  match result {
    Ok(_) => fail("expected an error containing [" + needle + "], got Ok")
    Err(error) => {
      check(
        error.has_prefix(prefix),
        "expected prefix [" + prefix + "] in: " + error,
      )
      check(error.contains(needle), "expected [" + needle + "] in: " + error)
    }
  }
}

///|
/// All capability-grant rows for a tool, in insertion order (whitebox assertion helper).
fn raw_grant_rows(
  conn : @sqlite3.Connection,
  tool : String,
) -> Array[CapabilityGrantRow] raise {
  let stmt = match
    prepare_stmt(
      conn, "SELECT id, tool_id, capabilities_json, granted_by, grant_kind, scope, granted_at, revoked_at FROM capability_grants WHERE tool_id = ? ORDER BY rowid ASC",
    ) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  defer finalize_stmt(stmt)
  match bind_stmt(stmt, [Bind::Text(tool)]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let rows : Array[CapabilityGrantRow] = []
  while true {
    match step_stmt(stmt) {
      Ok(true) => {
        let row : CapabilityGrantRow = {
          id: column_text(stmt, 0),
          tool_id: column_text(stmt, 1),
          capabilities_json: column_text(stmt, 2),
          granted_by: column_text(stmt, 3),
          grant_kind: column_text(stmt, 4),
          scope: column_text(stmt, 5),
          granted_at: column_int64(stmt, 6),
          revoked_at: column_int64_opt(stmt, 7),
        }
        rows.push(row)
      }
      Ok(false) => break
      Err(error) => fail(error)
    }
  }
  rows
}

///|
fn[T] unwrap_ok(result : Result[T, String], what : String) -> T raise {
  match result {
    Ok(value) => value
    Err(error) => fail(what + ": " + error)
  }
}
