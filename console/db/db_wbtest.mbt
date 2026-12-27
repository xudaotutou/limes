///|
/// Whitebox tests for the SQLite control-plane store: open/pragmas/WAL, schema v7 and
/// migrations, append-only triggers, launches, audit, file facts, human files, git
/// sources, projects, tool sedimentation (in `tools_wbtest.mbt`), one-shot helpers and
/// persistence across reopen.

///|
async test "db: open creates nested home, 0600 file and verified WAL; external read sees commits" {
  let root = temp_root("open")
  let home = join_path(join_path(root, "nested"), "deep")
  defer remove_tree(root)
  let db = open_ok(home)
  let path = control_db_path(home)
  assert_eq(path, join_path(home, "console.db"))
  assert_eq(exists(path), true)
  assert_posix_file_mode_0600(path)
  assert_eq(raw_text_one(db.handle, "PRAGMA journal_mode"), "wal")
  assert_eq(raw_int_one(db.handle, "PRAGMA synchronous"), 2L)
  assert_eq(raw_int_one(db.handle, "PRAGMA foreign_keys"), 1L)
  assert_eq(raw_int_one(db.handle, "PRAGMA busy_timeout"), 5000L)
  assert_eq(raw_int_one(db.handle, "PRAGMA wal_autocheckpoint"), 1000L)
  assert_eq(raw_int_one(db.handle, "PRAGMA user_version"), 7L)
  // WAL side files exist while the console holds the database open and inherit the
  // database's 0600 mode on POSIX platforms (they hold the same control-plane evidence).
  assert_eq(exists(path + "-wal"), true)
  assert_eq(exists(path + "-shm"), true)
  assert_posix_file_mode_0600(path + "-wal")
  assert_posix_file_mode_0600(path + "-shm")
  // A second connection sees committed rows while the console is running. (The community
  // client exposes no read-only open; this is an independent connection on the same file.)
  let line = launch_json(1L, "s1", Some("req-1"))
  match db.append_launch(line) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let ro = match open_raw(path) {
    Ok(conn) => conn
    Err(error) =>
      fail("second connection should open while the console runs: " + error)
  }
  raw_exec_ok(ro, "PRAGMA busy_timeout = 5000")
  let seen = raw_text_bind(
    ro,
    "SELECT record_json FROM launches ORDER BY seq ASC",
    [],
  )
  assert_eq(seen.length(), 1)
  assert_eq(seen[0], line)
  raw_close(ro)
  db.close()
  // Reopen: same schema version, rows persist, WAL still verified.
  let db2 = open_ok(home)
  defer db2.close()
  assert_eq(raw_int_one(db2.handle, "PRAGMA user_version"), 7L)
  assert_eq(raw_text_one(db2.handle, "PRAGMA journal_mode"), "wal")
  let log = match db2.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log.length(), 1)
  assert_eq(log[0], line)
}

///|
/// POSIX-only: Windows has no POSIX 0600 permission bits to tighten or assert.
#cfg(not(platform="windows"))
async test "db: an existing database file with broader permissions is tightened to 0600" {
  let home = make_home("mode")
  defer remove_tree(home)
  let path = control_db_path(home)
  write_file(path, "")
  let db = open_ok(home)
  defer db.close()
  assert_eq(file_mode(path), "600")
  assert_eq(raw_int_one(db.handle, "PRAGMA user_version"), 7L)
}

///|
test "db: schema v7 has the contract tables, indexes, CHECKs and append-only triggers" {
  let home = make_home("schema")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let tables = raw_text(
    db.handle,
    "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name",
  )
  for
    expected in [
      "artifacts", "capability_grants", "console_audit", "control_events", "file_sessions",
      "human_files", "launches", "mcp_server_sessions", "mcp_servers", "meta", "outbox",
      "projects", "provider_sessions", "providers", "secrets", "skills", "sources",
      "tool_builds", "toolhost", "tools",
    ] {
    check(contains_value(tables, expected), "missing table " + expected)
  }
  check(
    !contains_value(tables, "artifacts_v1_old"),
    "v1 artifacts table left behind",
  )
  check(
    !contains_value(tables, "file_sessions_v2_old"),
    "v2 file_sessions table left behind",
  )
  let indexes = raw_text(
    db.handle,
    "SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%' ORDER BY name",
  )
  for
    expected in [
      "artifacts_session", "capability_grants_one_live", "human_files_session", "launches_request_id",
      "launches_session", "mcp_server_sessions_session", "outbox_status_id", "providers_one_default",
      "sources_session", "tools_name_version", "tools_one_live_name",
    ] {
    check(contains_value(indexes, expected), "missing index " + expected)
  }
  for
    expected in [
      "console_audit_no_delete", "console_audit_no_update", "control_events_no_delete",
      "control_events_no_update", "launches_no_delete", "launches_no_update",
    ] {
    check(has_trigger(db.handle, expected), "missing trigger " + expected)
  }
  // launch columns, in contract order
  let columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_table_info('launches') ORDER BY cid",
  )
  assert_eq(columns.length(), 5)
  assert_eq(columns[0], "seq")
  assert_eq(columns[1], "ts")
  assert_eq(columns[2], "session")
  assert_eq(columns[3], "request_id")
  assert_eq(columns[4], "record_json")
  // console_audit columns, including the schema-v6 detail appended last
  let audit_columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_table_info('console_audit') ORDER BY cid",
  )
  assert_eq(audit_columns.length(), 7)
  assert_eq(audit_columns[0], "seq")
  assert_eq(audit_columns[1], "ts")
  assert_eq(audit_columns[2], "user")
  assert_eq(audit_columns[3], "action")
  assert_eq(audit_columns[4], "session")
  assert_eq(audit_columns[5], "ok")
  assert_eq(audit_columns[6], "detail")
  // artifacts columns (quotes "from") and the v2 CHECK
  let artifact_columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_table_info('artifacts') ORDER BY cid",
  )
  assert_eq(artifact_columns.length(), 8)
  assert_eq(artifact_columns[0], "id")
  assert_eq(artifact_columns[1], "session")
  assert_eq(artifact_columns[6], "from")
  assert_eq(artifact_columns[7], "created_at")
  let artifacts_sql = raw_text_one(
    db.handle,
    "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'artifacts'",
  )
  check(
    artifacts_sql.contains("'declared'"),
    "artifacts CHECK should allow declared: " + artifacts_sql,
  )
  // human_files columns, in contract order
  let human_columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_table_info('human_files') ORDER BY cid",
  )
  assert_eq(human_columns.length(), 6)
  assert_eq(human_columns[0], "id")
  assert_eq(human_columns[1], "session")
  assert_eq(human_columns[2], "name")
  assert_eq(human_columns[3], "bytes")
  assert_eq(human_columns[4], "sha256")
  assert_eq(human_columns[5], "created_at")
  // sources columns: the v1 nine plus v3's nullable git columns, appended in this order.
  let source_columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_table_info('sources') ORDER BY cid",
  )
  assert_eq(source_columns.length(), 12)
  assert_eq(source_columns[0], "id")
  assert_eq(source_columns[1], "session")
  assert_eq(source_columns[2], "kind")
  assert_eq(source_columns[3], "title")
  assert_eq(source_columns[4], "path")
  assert_eq(source_columns[5], "bytes")
  assert_eq(source_columns[6], "sha256")
  assert_eq(source_columns[7], "original_name")
  assert_eq(source_columns[8], "created_at")
  assert_eq(source_columns[9], "url")
  assert_eq(source_columns[10], "ref")
  assert_eq(source_columns[11], "commit")
  // file_sessions CHECK admits the P1b repo mode.
  let file_sessions_sql = raw_text_one(
    db.handle,
    "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'file_sessions'",
  )
  check(
    file_sessions_sql.contains("'repo'"),
    "file_sessions CHECK should allow repo: " + file_sessions_sql,
  )
  let bad_mode = raw_exec_error(
    db.handle,
    "INSERT INTO file_sessions(session, mode) VALUES ('bad', 'bogus')",
  )
  check(
    bad_mode.contains("CHECK"),
    "file_sessions should reject bad mode: " + bad_mode,
  )
  // projects columns, in contract order
  let project_columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_table_info('projects') ORDER BY cid",
  )
  assert_eq(project_columns.length(), 7)
  assert_eq(project_columns[0], "id")
  assert_eq(project_columns[1], "name")
  assert_eq(project_columns[2], "repo_url")
  assert_eq(project_columns[3], "ref")
  assert_eq(project_columns[4], "instructions")
  assert_eq(project_columns[5], "created_at")
  assert_eq(project_columns[6], "updated_at")
  // v4 tool-sedimentation columns, in contract order.
  let tool_columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_table_info('tools') ORDER BY cid",
  )
  assert_eq(tool_columns.length(), 16)
  for
    (index, name) in [
      (0, "id"),
      (1, "name"),
      (2, "version"),
      (3, "description"),
      (4, "manifest_json"),
      (5, "manifest_sha256"),
      (6, "wasm_sha256"),
      (7, "entry"),
      (8, "requested_permissions"),
      (9, "status"),
      (10, "scope"),
      (11, "session_id"),
      (12, "created_by"),
      (13, "created_at"),
      (14, "activated_at"),
      (15, "revoked_at"),
    ] {
    assert_eq(tool_columns[index], name)
  }
  let build_columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_table_info('tool_builds') ORDER BY cid",
  )
  assert_eq(build_columns.length(), 9)
  for
    (index, name) in [
      (0, "id"),
      (1, "tool_id"),
      (2, "session_id"),
      (3, "source_sha256"),
      (4, "wasm_sha256"),
      (5, "artifact_dir"),
      (6, "validation_json"),
      (7, "validation_status"),
      (8, "created_at"),
    ] {
    assert_eq(build_columns[index], name)
  }
  let grant_columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_table_info('capability_grants') ORDER BY cid",
  )
  assert_eq(grant_columns.length(), 8)
  for
    (index, name) in [
      (0, "id"),
      (1, "tool_id"),
      (2, "capabilities_json"),
      (3, "granted_by"),
      (4, "grant_kind"),
      (5, "scope"),
      (6, "granted_at"),
      (7, "revoked_at"),
    ] {
    assert_eq(grant_columns[index], name)
  }
  let event_columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_table_info('control_events') ORDER BY cid",
  )
  assert_eq(event_columns.length(), 7)
  for
    (index, name) in [
      (0, "seq"),
      (1, "ts"),
      (2, "actor"),
      (3, "action"),
      (4, "tool_id"),
      (5, "session_id"),
      (6, "detail_json"),
    ] {
    assert_eq(event_columns[index], name)
  }
  // Partial unique indexes carry their predicates.
  let live_name_sql = raw_text_one(
    db.handle,
    "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'tools_one_live_name'",
  )
  check(
    live_name_sql.to_lower().contains("where") &&
    live_name_sql.contains("'pending'") &&
    live_name_sql.contains("'active'"),
    "tools_one_live_name should be partial on pending/active: " + live_name_sql,
  )
  let one_grant_sql = raw_text_one(
    db.handle,
    "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'capability_grants_one_live'",
  )
  check(
    one_grant_sql.to_lower().contains("where") &&
    one_grant_sql.to_lower().contains("revoked_at is null"),
    "capability_grants_one_live should be partial on revoked_at IS NULL: " +
    one_grant_sql,
  )
  // Builds and grants reference tools by foreign key.
  let build_fk = raw_text(
    db.handle,
    "SELECT \"table\" FROM pragma_foreign_key_list('tool_builds')",
  )
  assert_eq(build_fk.length(), 1)
  assert_eq(build_fk[0], "tools")
  let grant_fk = raw_text(
    db.handle,
    "SELECT \"table\" FROM pragma_foreign_key_list('capability_grants')",
  )
  assert_eq(grant_fk.length(), 1)
  assert_eq(grant_fk[0], "tools")
}

///|
test "db: a newer schema version is refused and left untouched" {
  let home = make_home("migration-newer")
  defer remove_tree(home)
  let path = control_db_path(home)
  let raw = raw_open_path(path)
  raw_exec_ok(raw, "PRAGMA user_version = 8")
  raw_close(raw)
  let error = open_err(home)
  check(
    error.contains("newer than this console supports"),
    "error should mention the newer version: " + error,
  )
  check(
    error.contains("(v7)"),
    "error should name the supported version: " + error,
  )
  let raw2 = raw_open_path(path)
  assert_eq(raw_int_one(raw2, "PRAGMA user_version"), 8L)
  raw_close(raw2)
}

///|
test "db: a version-0 database with tables already present is brought to v7" {
  let home = make_home("migration-zero")
  defer remove_tree(home)
  let path = control_db_path(home)
  let raw = raw_open_path(path)
  raw_exec_ok(raw, schema_v1_sql)
  assert_eq(raw_int_one(raw, "PRAGMA user_version"), 0L)
  raw_close(raw)
  let db = open_ok(home)
  defer db.close()
  assert_eq(raw_int_one(db.handle, "PRAGMA user_version"), 7L)
  // v1 ran (idempotently), then v2 (artifacts/human_files), v3 (git columns/repo
  // mode/projects), v4 (tool sedimentation), v5 (person registries), v6 (audit detail) and
  // v7 (outbox) migrated the existing tables.
  let tables = raw_text(
    db.handle,
    "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name",
  )
  for
    expected in [
      "capability_grants", "control_events", "human_files", "outbox", "projects",
      "tool_builds", "tools",
    ] {
    check(contains_value(tables, expected), expected + " should exist")
  }
  let source_columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_table_info('sources') ORDER BY cid",
  )
  assert_eq(source_columns.length(), 12)
  let log = match db.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log.length(), 0)
}

///|
test "db: append-only triggers reject UPDATE and DELETE on launches and console_audit" {
  let home = make_home("append-only")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let line = launch_json(10L, "s1", Some("req-1"))
  match db.append_launch(line) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match db.append_audit(11L, "alice", "launch", "s1", true) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let launch_update = raw_exec_error(
    db.handle,
    "UPDATE launches SET record_json = '{}' WHERE seq = 1",
  )
  check(
    launch_update.contains("append-only"),
    "launch UPDATE: " + launch_update,
  )
  let launch_delete = raw_exec_error(db.handle, "DELETE FROM launches")
  check(
    launch_delete.contains("append-only"),
    "launch DELETE: " + launch_delete,
  )
  let audit_update = raw_exec_error(
    db.handle,
    "UPDATE console_audit SET ok = 0 WHERE seq = 1",
  )
  check(audit_update.contains("append-only"), "audit UPDATE: " + audit_update)
  let audit_delete = raw_exec_error(db.handle, "DELETE FROM console_audit")
  check(audit_delete.contains("append-only"), "audit DELETE: " + audit_delete)
  // Rows are intact.
  let log = match db.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log.length(), 1)
  assert_eq(log[0], line)
  let audit = match db.list_audit() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(audit.length(), 1)
  assert_eq(audit[0].ok, true)
}

///|
test "db: launches append, newest-wins, stop copies repeat request_id and log is ordered" {
  let home = make_home("launches")
  defer remove_tree(home)
  let r1 = launch_json(10L, "s1", Some("req-1"))
  let r2 = launch_json(11L, "s2", None)
  // A stop-marked copy: same launch fields and request_id, plus stopped_at.
  let r3 = "{\"ts\":10,\"session\":\"s1\",\"backend\":\"local\",\"task\":\"task\",\"containers\":[\"c1\"],\"request_id\":\"req-1\",\"stopped_at\":12}"
  let r4 = launch_json(13L, "s2", Some("req-2"))
  let r5 = "{\"ts\":20,\"session\":\"s3\",\"request_id\":7}"
  let db = open_ok(home)
  for line in [r1, r2, r3, r4, r5] {
    match db.append_launch(line) {
      Ok(_) => ()
      Err(error) => fail(error)
    }
  }
  // Every row in append order, exact JSON preserved.
  let log = match db.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log.length(), 5)
  assert_eq(log[0], r1)
  assert_eq(log[1], r2)
  assert_eq(log[2], r3)
  assert_eq(log[3], r4)
  assert_eq(log[4], r5)
  // Newest row for a session.
  let s1 = match db.current_launch_json("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(s1, "s1 current"), r3)
  let s2 = match db.current_launch_json("s2") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(s2, "s2 current"), r4)
  let unknown = match db.current_launch_json("missing") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(unknown, "missing session")
  // One row per session, newest.
  let current = match db.current_launches_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(current.length(), 3)
  check(contains_value(current, r3), "current-all should contain s1 stop copy")
  check(contains_value(current, r4), "current-all should contain s2 newest")
  check(contains_value(current, r5), "current-all should contain s3 newest")
  // A stop copy repeats request_id; find returns the newest row carrying it.
  let found = match db.find_launch_json_by_request_id("req-1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(found, "req-1"), r3)
  let found2 = match db.find_launch_json_by_request_id("req-2") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(found2, "req-2"), r4)
  let missing = match db.find_launch_json_by_request_id("req-missing") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(missing, "req-missing")
  // A non-string request_id is stored as NULL, so it is not findable.
  let found7 = match db.find_launch_json_by_request_id("7") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(found7, "non-string request_id")
  db.close()
  // Reopen: rows persist and the newest row is still the same.
  let db2 = open_ok(home)
  defer db2.close()
  let reopened = match db2.current_launch_json("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(reopened, "s1 reopened"), r3)
  let log2 = match db2.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log2.length(), 5)
}

///|
test "db: invalid launch records are rejected without writing a row" {
  let home = make_home("launches-invalid")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  for
    bad in [
      "", "   ", "not json", "[]", "\"a string\"", "{}", "{\"ts\":\"10\",\"session\":\"s1\"}",
      "{\"ts\":null,\"session\":\"s1\"}", "{\"ts\":10}", "{\"session\":\"s1\"}",
      "{\"ts\":10,\"session\":5}", "{\"ts\":10,\"session\":null}",
    ] {
    match db.append_launch(bad) {
      Ok(_) => fail("append_launch should reject: " + bad)
      Err(error) =>
        check(
          error.has_prefix("could not append the launch record: "),
          "error prefix for [" + bad + "]: " + error,
        )
    }
  }
  let log = match db.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log.length(), 0)
  // One-shot form has the same prefix and also writes nothing.
  match append_launch(home, "{}") {
    Ok(_) => fail("one-shot append_launch should reject {}")
    Err(error) =>
      check(
        error.has_prefix("could not append the launch record: "),
        "one-shot error prefix: " + error,
      )
  }
  let log2 = match db.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log2.length(), 0)
}

///|
test "db: audit rows append in order with fields, booleans and Int64 timestamps preserved" {
  let home = make_home("audit")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  match db.append_audit(100L, "alice", "launch", "s1", true) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match db.append_audit(4294967296L, "bob \"quoted\"", "message", "s1", false) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match db.append_audit(101L, "carol", "stop", "s2", true) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let rows = match db.list_audit() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(rows.length(), 3)
  check(rows[0].seq < rows[1].seq && rows[1].seq < rows[2].seq, "seq ascending")
  assert_eq(rows[0].ts, 100L)
  assert_eq(rows[0].user, "alice")
  assert_eq(rows[0].action, "launch")
  assert_eq(rows[0].session, "s1")
  assert_eq(rows[0].ok, true)
  assert_eq(rows[1].ts, 4294967296L)
  assert_eq(rows[1].user, "bob \"quoted\"")
  assert_eq(rows[1].ok, false)
  assert_eq(rows[2].user, "carol")
  assert_eq(rows[2].action, "stop")
  assert_eq(rows[2].session, "s2")
  assert_eq(rows[2].ok, true)
  // Legacy/other rows default to an empty detail; a written detail survives verbatim.
  assert_eq(rows[0].detail, "")
  match
    db.append_audit(
      102L,
      "person",
      "provider_create",
      "",
      true,
      detail="{\"name\":\"p1\"}",
    ) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let with_detail = match db.list_audit() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(with_detail.length(), 4)
  assert_eq(with_detail[3].detail, "{\"name\":\"p1\"}")
}

///|
test "db: audit events page newest-first with exclusive before cursor and limit" {
  let home = make_home("audit-page")
  defer remove_tree(home)
  let db = open_ok(home)
  for i in 1..<6 {
    let detail = if i == 1 { "" } else { "{\"n\":" + i.to_string() + "}" }
    match
      db.append_audit(
        100L + i.to_int64(),
        "person",
        "secret_set",
        "",
        true,
        detail~,
      ) {
      Ok(_) => ()
      Err(error) => fail(error)
    }
  }
  let first = match db.list_audit_events(2, None) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(first.events.length(), 2)
  assert_eq(first.events[0].seq, 5L)
  assert_eq(first.events[0].detail, "{\"n\":5}")
  assert_eq(first.events[1].seq, 4L)
  assert_eq(first.has_more, true)
  let second = match db.list_audit_events(2, Some(first.events[1].seq)) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(second.events.length(), 2)
  assert_eq(second.events[0].seq, 3L)
  assert_eq(second.events[1].seq, 2L)
  assert_eq(second.has_more, true)
  let last = match db.list_audit_events(2, Some(second.events[1].seq)) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(last.events.length(), 1)
  assert_eq(last.events[0].seq, 1L)
  assert_eq(last.events[0].detail, "")
  assert_eq(last.has_more, false)
  let none = match db.list_audit_events(2, Some(0L)) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(none.events.length(), 0)
  assert_eq(none.has_more, false)
  let all = match db.list_audit_events(10, None) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(all.events.length(), 5)
  assert_eq(all.has_more, false)
  let exact = match db.list_audit_events(5, None) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(exact.events.length(), 5)
  assert_eq(exact.has_more, false)
  match db.list_audit_events(0, None) {
    Ok(_) => fail("limit 0 should be refused by the DB helper")
    Err(error) => check(error.contains("positive"), "limit error: " + error)
  }
  db.close()
  // The one-shot helper opens, reads the same page and closes again.
  let one_shot = match list_audit_events(home, 2, None) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(one_shot.events.length(), 2)
  assert_eq(one_shot.events[0].seq, 5L)
  assert_eq(one_shot.has_more, true)
}

///|
test "db: a v5 database migrates to v7 adding audit detail and outbox with rows preserved" {
  let home = make_home("migration-v5-v6")
  defer remove_tree(home)
  let path = control_db_path(home)
  let raw = raw_open_path(path)
  raw_exec_ok(raw, schema_v1_sql)
  raw_exec_ok(raw, schema_v2_sql)
  raw_exec_ok(raw, schema_v3_sql)
  raw_exec_ok(raw, schema_v4_sql)
  raw_exec_ok(raw, schema_v5_sql)
  raw_exec_ok(raw, "PRAGMA user_version = 5")
  raw_exec_ok(
    raw, "INSERT INTO console_audit(ts, user, action, session, ok) VALUES (11, 'person', 'provider_create', '', 1)",
  )
  raw_exec_ok(
    raw, "INSERT INTO secrets(id, kind, label, fingerprint, created_at, updated_at) VALUES ('sec_000000000000000000000001', 'api_key', 'old', 'fp', 1, 1)",
  )
  assert_eq(raw_int_one(raw, "PRAGMA user_version"), 5L)
  check(
    raw_exec_error(raw, "SELECT detail FROM console_audit").contains(
      "no such column",
    ),
    "v5 should not have a console_audit.detail column",
  )
  raw_close(raw)
  let db = open_ok(home)
  assert_eq(raw_int_one(db.handle, "PRAGMA user_version"), 7L)
  let audits = match db.list_audit() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(audits.length(), 1)
  assert_eq(audits[0].user, "person")
  assert_eq(audits[0].action, "provider_create")
  assert_eq(audits[0].ok, true)
  assert_eq(audits[0].detail, "")
  assert_eq(raw_int_one(db.handle, "SELECT COUNT(*) FROM secrets"), 1L)
  // The append-only triggers survive ALTER TABLE ADD COLUMN.
  check(
    raw_exec_error(db.handle, "UPDATE console_audit SET detail = 'x'").contains(
      "append-only",
    ),
    "audit UPDATE should still be rejected after v5→v7",
  )
  check(
    raw_exec_error(db.handle, "DELETE FROM console_audit").contains(
      "append-only",
    ),
    "audit DELETE should still be rejected after v5→v7",
  )
  match
    db.append_audit(
      12L,
      "person",
      "provider_update",
      "",
      true,
      detail="{\"name\":\"p1\"}",
    ) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  db.close()
  let db2 = open_ok(home)
  defer db2.close()
  assert_eq(raw_int_one(db2.handle, "PRAGMA user_version"), 7L)
  let saved = match db2.list_audit() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(saved.length(), 2)
  assert_eq(saved[0].detail, "")
  assert_eq(saved[1].detail, "{\"name\":\"p1\"}")
}

///|
test "db: sources save, list in insertion order, replace by mode and isolate sessions" {
  let home = make_home("sources")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let a = source_row("s1", "a", "a.txt", 100L)
  let b = source_row("s1", "b", "b.txt", 101L)
  let c = source_row("s2", "c", "c.txt", 102L)
  let mode0 = match db.file_facts_mode("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(mode0, "s1 mode before save")
  match db.save_sources("s1", "files", [a, b]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let mode1 = match db.file_facts_mode("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(mode1, "s1 mode"), "files")
  let listed = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(listed.length(), 2)
  assert_eq(listed[0].id, a.id)
  assert_eq(listed[0].session, "s1")
  assert_eq(listed[0].kind, "upload")
  assert_eq(listed[0].title, "a.txt")
  assert_eq(listed[0].path, "sources/a.txt")
  assert_eq(listed[0].bytes, 3L)
  assert_eq(listed[0].sha256, a.sha256)
  assert_eq(listed[0].original_name, "a.txt")
  assert_eq(listed[0].created_at, 100L)
  assert_eq(listed[1].id, b.id)
  // Another session is independent.
  match db.save_sources("s2", "files", [c]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let s2 = match db.list_sources("s2") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(s2.length(), 1)
  assert_eq(s2[0].id, c.id)
  // Replacing with empty mode drops the old rows.
  match db.save_sources("s1", "empty", []) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let mode2 = match db.file_facts_mode("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(mode2, "s1 mode empty"), "empty")
  let empty = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(empty.length(), 0)
  // Replace with a different list: old rows are gone, new row in place.
  match db.save_sources("s1", "files", [b]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let replaced = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(replaced.length(), 1)
  assert_eq(replaced[0].id, b.id)
  // Unknown session reads as no row.
  let none = match db.list_sources("never") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(none.length(), 0)
}

///|
test "db: save_sources rejects bad modes/sessions and rolls back on constraint failure" {
  let home = make_home("sources-rollback")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let a = source_row("s1", "a", "a.txt", 100L)
  let b = source_row("s1", "b", "b.txt", 101L)
  match db.save_sources("s1", "files", [a]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  // Invalid mode.
  match db.save_sources("s1", "bogus", [b]) {
    Ok(_) => fail("invalid mode should be rejected")
    Err(error) =>
      check(
        error.has_prefix("could not save sources: "),
        "mode error prefix: " + error,
      )
  }
  // Row belonging to another session.
  match db.save_sources("s1", "files", [source_row("s2", "c", "c.txt", 1L)]) {
    Ok(_) => fail("session mismatch should be rejected")
    Err(error) =>
      check(
        error.has_prefix("could not save sources: "),
        "session error prefix: " + error,
      )
  }
  // Duplicate id inside the batch.
  let dup_id = source_row("s1", "b", "other.txt", 102L)
  match db.save_sources("s1", "files", [b, dup_id]) {
    Ok(_) => fail("duplicate id should be rejected")
    Err(error) =>
      check(
        error.has_prefix("could not save sources: "),
        "duplicate id error prefix: " + error,
      )
  }
  // Duplicate path inside the batch (different id).
  let dup_path = source_row("s1", "d", "b.txt", 103L)
  match db.save_sources("s1", "files", [b, dup_path]) {
    Ok(_) => fail("duplicate path should be rejected")
    Err(error) =>
      check(
        error.has_prefix("could not save sources: "),
        "duplicate path error prefix: " + error,
      )
  }
  // Every failure rolled back: the original row and mode are untouched.
  let mode = match db.file_facts_mode("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(mode, "s1 mode after rollbacks"), "files")
  let listed = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(listed.length(), 1)
  assert_eq(listed[0].id, a.id)
}

///|
test "db: delete_sources removes sources and mode but leaves artifacts untouched" {
  let home = make_home("delete-sources")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let a = source_row("s1", "a", "a.txt", 100L)
  let artifact = artifact_row("s1", "1", "outputs/x.txt", "outputs", 10L)
  match db.save_sources("s1", "files", [a]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match db.save_artifacts("s1", [artifact]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match db.delete_sources("s1") {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let mode = match db.file_facts_mode("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(mode, "s1 mode after delete")
  let sources = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(sources.length(), 0)
  let artifacts = match db.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(artifacts.length(), 1)
  assert_eq(artifacts[0].id, artifact.id)
  // Deleting an unknown session is a no-op, not an error.
  match db.delete_sources("never") {
    Ok(_) => ()
    Err(error) => fail(error)
  }
}

///|
test "db: artifacts order by created_at then id, get by session, replace and roll back" {
  let home = make_home("artifacts")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let a = artifact_row("s1", "a", "outputs/a.txt", "outputs", 20L)
  let b = artifact_row("s1", "b", "outputs/b.txt", "pinned", 10L)
  let c = artifact_row("s1", "c", "outputs/c.txt", "outputs", 10L)
  // Inserted out of order: equal timestamps sort by id byte order ("b" before "c").
  match db.save_artifacts("s1", [a, c, b]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let listed = match db.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(listed.length(), 3)
  assert_eq(listed[0].id, b.id)
  assert_eq(listed[0].from, "pinned")
  assert_eq(listed[0].title, "outputs/b.txt")
  assert_eq(listed[0].bytes, 4L)
  assert_eq(listed[0].sha256, b.sha256)
  assert_eq(listed[0].created_at, 10L)
  assert_eq(listed[1].id, c.id)
  assert_eq(listed[2].id, a.id)
  assert_eq(listed[2].created_at, 20L)
  // get_artifact is scoped to the session.
  let found = match db.get_artifact("s1", c.id) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  match found {
    Some(row) => {
      assert_eq(row.id, c.id)
      assert_eq(row.session, "s1")
      assert_eq(row.path, "outputs/c.txt")
      assert_eq(row.from, "outputs")
    }
    None => fail("get_artifact should find the row")
  }
  let wrong_session = match db.get_artifact("s2", c.id) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(wrong_session, "artifact of another session")
  let missing = match db.get_artifact("s1", "art_" + "f".repeat(24)) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(missing, "unknown artifact id")
  // Replace the list.
  match db.save_artifacts("s1", [b]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let replaced = match db.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(replaced.length(), 1)
  assert_eq(replaced[0].id, b.id)
  // Invalid from value and wrong session are rejected, leaving the old list intact.
  let bad_from = artifact_row("s1", "d", "outputs/d.txt", "bogus", 1L)
  match db.save_artifacts("s1", [bad_from]) {
    Ok(_) => fail("invalid from should be rejected")
    Err(error) =>
      check(
        error.has_prefix("could not save artifacts: "),
        "from error prefix: " + error,
      )
  }
  match
    db.save_artifacts("s1", [
      artifact_row("s2", "e", "outputs/e.txt", "outputs", 1L),
    ]) {
    Ok(_) => fail("session mismatch should be rejected")
    Err(error) =>
      check(
        error.has_prefix("could not save artifacts: "),
        "session error prefix: " + error,
      )
  }
  // Duplicate id inside the batch rolls back the delete+insert.
  let dup = artifact_row("s1", "f", "outputs/dup.txt", "outputs", 2L)
  match
    db.save_artifacts("s1", [
      artifact_row("s1", "f", "outputs/f.txt", "outputs", 3L),
      dup,
    ]) {
    Ok(_) => fail("duplicate id should be rejected")
    Err(error) =>
      check(
        error.has_prefix("could not save artifacts: "),
        "duplicate error prefix: " + error,
      )
  }
  let after = match db.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(after.length(), 1)
  assert_eq(after[0].id, b.id)
  // Another session's artifacts are isolated.
  match
    db.save_artifacts("s2", [
      artifact_row("s2", "9", "outputs/z.txt", "outputs", 5L),
    ]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let s2 = match db.list_artifacts("s2") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(s2.length(), 1)
  let s1_again = match db.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(s1_again.length(), 1)
  // An empty list clears the session's artifacts.
  match db.save_artifacts("s1", []) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let cleared = match db.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(cleared.length(), 0)
}

///|
async test "db: one-shot helpers open and close; reads on a fresh home return empty" {
  let root = temp_root("oneshot")
  let home = join_path(root, "state")
  defer remove_tree(root)
  let line = launch_json(50L, "s1", Some("req-50"))
  match append_launch(home, line) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let current = match current_launch_json(home, "s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(current, "one-shot current"), line)
  let all = match current_launches_json(home) {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(all.length(), 1)
  assert_eq(all[0], line)
  let found = match find_launch_json_by_request_id(home, "req-50") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(found, "one-shot find"), line)
  match append_audit(home, 60L, "alice", "launch", "s1", true) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let db = open_ok(home)
  defer db.close()
  let audit = match db.list_audit() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(audit.length(), 1)
  assert_eq(audit[0].ts, 60L)
  assert_eq(audit[0].user, "alice")
  // The one-shot helpers created the file 0600 on POSIX platforms.
  assert_posix_file_mode_0600(control_db_path(home))
  // Reads on a home that does not exist yet are "no records", not an error.
  let empty_home = join_path(root, "empty")
  let none = match current_launch_json(empty_home, "x") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(none, "fresh home current")
  let empty_all = match current_launches_json(empty_home) {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(empty_all.length(), 0)
}

///|
#cfg(platform="windows")
fn wal_refusal_detail_ok(error : String) -> Bool {
  error.contains("WAL") || error.contains("unable to open database file")
}

///|
#cfg(not(platform="windows"))
fn wal_refusal_detail_ok(error : String) -> Bool {
  error.contains("WAL")
}

///|
#cfg(platform="windows")
fn wal_refusal_keeps_delete_mode() -> Bool {
  false
}

///|
#cfg(not(platform="windows"))
fn wal_refusal_keeps_delete_mode() -> Bool {
  true
}

///|
test "db: a filesystem that refuses WAL fails with a clear error, never a silent fallback" {
  let home = make_home("wal-refusal")
  defer remove_tree(home)
  let path = control_db_path(home)
  // Put the DB in the default rollback journal mode, then make the WAL side file
  // impossible to create (a directory at console.db-wal). PRAGMA journal_mode=WAL fails.
  let raw = raw_open_path(path)
  raw_exec_ok(raw, "CREATE TABLE probe (a INTEGER)")
  assert_eq(raw_text_one(raw, "PRAGMA journal_mode"), "delete")
  raw_close(raw)
  match ensure_dir_all(path + "-wal") {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let error = open_err(home)
  check(
    error.has_prefix("could not open " + path + ": "),
    "WAL refusal should name the database path: " + error,
  )
  check(
    wal_refusal_detail_ok(error),
    "WAL refusal should mention WAL: " + error,
  )
  // No silent fallback to rollback: the DB was not left in WAL mode. SQLite on Windows
  // leaves the header in WAL mode after the refused open while still returning an error,
  // so this sub-assertion is POSIX-only.
  if wal_refusal_keeps_delete_mode() {
    remove_tree(path + "-wal")
    let raw2 = raw_open_path(path)
    assert_eq(raw_text_one(raw2, "PRAGMA journal_mode"), "delete")
    raw_close(raw2)
  }
}

///|
test "db: open fails clearly for a home that is a file, a directory db and a corrupt db" {
  let root = temp_root("failures")
  defer remove_tree(root)
  // home exists as a regular file
  let home_file = join_path(root, "home-file")
  write_file(home_file, "not a directory")
  let error = open_err(home_file)
  check(
    error.has_prefix("could not create " + home_file + ": "),
    "home-file error: " + error,
  )
  // console.db exists as a directory
  let home_dir = join_path(root, "home-dir")
  match ensure_dir_all(join_path(home_dir, "console.db")) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let dir_error = open_err(home_dir)
  check(
    dir_error.has_prefix("could not open " + control_db_path(home_dir) + ": "),
    "db-dir error: " + dir_error,
  )
  // console.db is not a SQLite database
  let home_corrupt = join_path(root, "home-corrupt")
  write_file(control_db_path(home_corrupt), "this is not a SQLite database")
  let corrupt_error = open_err(home_corrupt)
  check(
    corrupt_error.has_prefix(
      "could not open " + control_db_path(home_corrupt) + ": ",
    ),
    "corrupt error: " + corrupt_error,
  )
}

///|
test "db: a v1 database migrates to v7 preserving rows and admitting declared, human files, git, projects, tools, audit detail and outbox" {
  let home = make_home("migration-v1-v3")
  defer remove_tree(home)
  let path = control_db_path(home)
  let src_a = "src_" + "a".repeat(24)
  let art_a = "art_" + "a".repeat(24)
  let art_b = "art_" + "b".repeat(24)
  let launch_line = launch_json(10L, "s1", Some("req-1"))
  // Build a real Phase 1 database by hand: v1 schema, user_version=1, rows in every table.
  let raw = raw_open_path(path)
  raw_exec_ok(raw, schema_v1_sql)
  raw_exec_ok(raw, "PRAGMA user_version = 1")
  raw_exec_ok(
    raw,
    "INSERT INTO launches(ts, session, request_id, record_json) VALUES (10, 's1', 'req-1', '" +
    launch_line +
    "')",
  )
  raw_exec_ok(
    raw, "INSERT INTO console_audit(ts, user, action, session, ok) VALUES (11, 'alice', 'launch', 's1', 1)",
  )
  raw_exec_ok(
    raw, "INSERT INTO file_sessions(session, mode) VALUES ('s1', 'files')",
  )
  raw_exec_ok(
    raw,
    "INSERT INTO sources(id, session, kind, title, path, bytes, sha256, original_name, created_at) VALUES ('" +
    src_a +
    "', 's1', 'upload', 'a.txt', 'sources/a.txt', 3, 'h', 'a.txt', 100)",
  )
  raw_exec_ok(
    raw,
    "INSERT INTO artifacts(id, session, title, path, bytes, sha256, \"from\", created_at) VALUES ('" +
    art_a +
    "', 's1', 'A', 'outputs/a.txt', 4, 'h', 'outputs', 20)",
  )
  raw_exec_ok(
    raw,
    "INSERT INTO artifacts(id, session, title, path, bytes, sha256, \"from\", created_at) VALUES ('" +
    art_b +
    "', 's1', 'B', 'outputs/b.txt', 5, 'h', 'pinned', 10)",
  )
  // v1's CHECK rejects "declared" before the migration.
  let v1_declared = raw_exec_error(
    raw,
    "INSERT INTO artifacts(id, session, title, path, bytes, sha256, \"from\", created_at) VALUES ('art_" +
    "c".repeat(24) +
    "', 's1', 'C', 'outputs/c.txt', 1, 'h', 'declared', 1)",
  )
  check(
    v1_declared.contains("CHECK"),
    "v1 should reject declared: " + v1_declared,
  )
  raw_close(raw)

  // The first open runs the v1→v2, v2→v3, v3→v4, v4→v5, v5→v6 and v6→v7 steps in place.
  let db = open_ok(home)
  assert_eq(raw_int_one(db.handle, "PRAGMA user_version"), 7L)
  // Every v1 row survived.
  let log = match db.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log.length(), 1)
  assert_eq(log[0], launch_line)
  let audits = match db.list_audit() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(audits.length(), 1)
  assert_eq(audits[0].user, "alice")
  assert_eq(audits[0].ok, true)
  assert_eq(audits[0].detail, "")
  let mode = match db.file_facts_mode("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(mode, "s1 mode"), "files")
  let sources = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(sources.length(), 1)
  assert_eq(sources[0].id, src_a)
  // The v3 git columns are NULL on rows that existed before the migration.
  expect_none(sources[0].url, "legacy source url")
  expect_none(sources[0].ref, "legacy source ref")
  expect_none(sources[0].commit, "legacy source commit")
  let artifacts = match db.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(artifacts.length(), 2)
  assert_eq(artifacts[0].id, art_b)
  assert_eq(artifacts[0].from, "pinned")
  assert_eq(artifacts[0].title, "B")
  assert_eq(artifacts[0].bytes, 5L)
  assert_eq(artifacts[0].created_at, 10L)
  assert_eq(artifacts[1].id, art_a)
  assert_eq(artifacts[1].from, "outputs")
  assert_eq(artifacts[1].title, "A")
  // The rebuild left no old table behind and recreated both indexes and all triggers.
  let tables = raw_text(
    db.handle,
    "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name",
  )
  for
    expected in [
      "capability_grants", "control_events", "human_files", "projects", "tool_builds",
      "tools",
    ] {
    check(
      contains_value(tables, expected),
      expected + " should exist after migration",
    )
  }
  check(
    !contains_value(tables, "artifacts_v1_old"),
    "artifacts_v1_old should be dropped",
  )
  check(
    !contains_value(tables, "file_sessions_v2_old"),
    "file_sessions_v2_old should be dropped",
  )
  let indexes = raw_text(
    db.handle,
    "SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%' ORDER BY name",
  )
  check(
    contains_value(indexes, "artifacts_session"),
    "artifacts_session should be recreated",
  )
  check(
    contains_value(indexes, "human_files_session"),
    "human_files_session should exist",
  )
  for
    trigger in [
      "console_audit_no_delete", "console_audit_no_update", "launches_no_delete",
      "launches_no_update",
    ] {
    check(
      has_trigger(db.handle, trigger),
      "missing trigger " + trigger + " after migration",
    )
  }
  // Append-only triggers still reject UPDATE/DELETE after the migration.
  check(
    raw_exec_error(db.handle, "UPDATE launches SET ts = 1").contains(
      "append-only",
    ),
    "launch UPDATE should still be rejected",
  )
  check(
    raw_exec_error(db.handle, "DELETE FROM console_audit").contains(
      "append-only",
    ),
    "audit DELETE should still be rejected",
  )
  // The migrated artifacts table now admits "declared" through the API.
  let declared = artifact_row("s1", "d", "analysis/data.csv", "declared", 30L)
  match db.save_artifacts("s1", [declared]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let after = match db.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(after.length(), 1)
  assert_eq(after[0].id, declared.id)
  assert_eq(after[0].from, "declared")
  // New human files can be stored in the same migrated DB.
  let human = human_row("s1", "1", "note.txt", 5L, 100L)
  match db.insert_human_file(human) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let humans = match db.list_human_files("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(humans.length(), 1)
  assert_eq(humans[0].id, human.id)
  db.close()
  // Reopen: still v7, rows persist, and no second migration/rebuild happens.
  let db2 = open_ok(home)
  defer db2.close()
  assert_eq(raw_int_one(db2.handle, "PRAGMA user_version"), 7L)
  let artifacts2 = match db2.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(artifacts2.length(), 1)
  assert_eq(artifacts2[0].from, "declared")
  let humans2 = match db2.list_human_files("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(humans2.length(), 1)
  assert_eq(humans2[0].name, "note.txt")
}

///|
test "db: human files insert, list in insertion order, get by session and reject duplicates" {
  let home = make_home("human-files")
  defer remove_tree(home)
  let db = open_ok(home)
  let a = human_row("s1", "a", "note.txt", 5L, 100L)
  let b = human_row("s1", "b", "dir/deep.txt", 7L, 101L)
  let c = human_row("s2", "c", "note.txt", 3L, 102L)
  // Empty before the first insert.
  let empty = match db.list_human_files("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(empty.length(), 0)
  for row in [a, b, c] {
    match db.insert_human_file(row) {
      Ok(_) => ()
      Err(error) => fail(error)
    }
  }
  // rowid ASC = insertion order, and every field round-trips.
  let listed = match db.list_human_files("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(listed.length(), 2)
  assert_eq(listed[0].id, a.id)
  assert_eq(listed[0].session, "s1")
  assert_eq(listed[0].name, "note.txt")
  assert_eq(listed[0].bytes, 5L)
  assert_eq(listed[0].sha256, a.sha256)
  assert_eq(listed[0].created_at, 100L)
  assert_eq(listed[1].id, b.id)
  assert_eq(listed[1].name, "dir/deep.txt")
  assert_eq(listed[1].bytes, 7L)
  // Another session is isolated; the same name may exist in a different session.
  let s2 = match db.list_human_files("s2") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(s2.length(), 1)
  assert_eq(s2[0].id, c.id)
  let other = human_row("s3", "d", "note.txt", 1L, 103L)
  match db.insert_human_file(other) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  // get_human_file is scoped to the session.
  let found = match db.get_human_file("s1", a.id) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  match found {
    Some(row) => {
      assert_eq(row.id, a.id)
      assert_eq(row.name, "note.txt")
      assert_eq(row.bytes, 5L)
    }
    None => fail("get_human_file should find the row")
  }
  let wrong_session = match db.get_human_file("s2", a.id) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(wrong_session, "human file of another session")
  let missing = match db.get_human_file("s1", "hf_" + "f".repeat(24)) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(missing, "unknown human file id")
  // Duplicate id is rejected.
  match db.insert_human_file(human_row("s1", "a", "other.txt", 1L, 1L)) {
    Ok(_) => fail("duplicate id should be rejected")
    Err(error) =>
      check(
        error.has_prefix("could not insert the human file: "),
        "duplicate id prefix: " + error,
      )
  }
  // Duplicate (session, name) with a fresh id is rejected.
  match db.insert_human_file(human_row("s1", "e", "note.txt", 1L, 1L)) {
    Ok(_) => fail("duplicate (session, name) should be rejected")
    Err(error) =>
      check(
        error.has_prefix("could not insert the human file: "),
        "duplicate name prefix: " + error,
      )
  }
  // Rejected inserts did not change the stored rows.
  let after = match db.list_human_files("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(after.length(), 2)
  assert_eq(after[0].id, a.id)
  assert_eq(after[1].id, b.id)
  db.close()
  // Persistence across reopen.
  let db2 = open_ok(home)
  defer db2.close()
  let persisted = match db2.list_human_files("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(persisted.length(), 2)
  assert_eq(persisted[0].name, "note.txt")
  assert_eq(persisted[1].name, "dir/deep.txt")
  let got = match db2.get_human_file("s1", b.id) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  match got {
    Some(row) => assert_eq(row.name, "dir/deep.txt")
    None => fail("human file should persist across reopen")
  }
}

///|
test "db: declared artifacts save, list and get like outputs and pinned" {
  let home = make_home("declared-artifacts")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let a = artifact_row("s1", "a", "outputs/a.txt", "outputs", 10L)
  let b = artifact_row("s1", "b", "analysis/data.csv", "declared", 20L)
  match db.save_artifacts("s1", [a, b]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let listed = match db.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(listed.length(), 2)
  assert_eq(listed[0].id, a.id)
  assert_eq(listed[1].id, b.id)
  assert_eq(listed[1].from, "declared")
  assert_eq(listed[1].path, "analysis/data.csv")
  assert_eq(listed[1].title, "analysis/data.csv")
  let got = match db.get_artifact("s1", b.id) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  match got {
    Some(row) => {
      assert_eq(row.from, "declared")
      assert_eq(row.path, "analysis/data.csv")
    }
    None => fail("declared artifact should be found by get_artifact")
  }
  // Replacing with a declared-only list works and keeps the value.
  match db.save_artifacts("s1", [b]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let replaced = match db.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(replaced.length(), 1)
  assert_eq(replaced[0].from, "declared")
  // Unknown from values are still rejected.
  match
    db.save_artifacts("s1", [
      artifact_row("s1", "c", "outputs/c.txt", "invented", 1L),
    ]) {
    Ok(_) => fail("invented from should be rejected")
    Err(error) =>
      check(
        error.has_prefix("could not save artifacts: "),
        "invented from prefix: " + error,
      )
  }
  let after = match db.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(after.length(), 1)
  assert_eq(after[0].id, b.id)
}

///|
test "db: a v2 database migrates to v7 preserving rows and admitting repo mode, git sources, projects, tools, audit detail and outbox" {
  let home = make_home("migration-v2-v3")
  defer remove_tree(home)
  let path = control_db_path(home)
  let src_a = "src_" + "a".repeat(24)
  let art_a = "art_" + "a".repeat(24)
  let art_b = "art_" + "b".repeat(24)
  let art_d = "art_" + "d".repeat(24)
  let hf_a = "hf_" + "a".repeat(24)
  let launch_line = launch_json(10L, "s1", Some("req-1"))
  // Build a real Phase 2 (schema v2) database: v1 + v2 scripts, user_version=2, rows in
  // the v2 tables (sources without git columns, file_sessions limited to files/empty).
  let raw = raw_open_path(path)
  raw_exec_ok(raw, schema_v1_sql)
  raw_exec_ok(raw, schema_v2_sql)
  raw_exec_ok(raw, "PRAGMA user_version = 2")
  raw_exec_ok(
    raw,
    "INSERT INTO launches(ts, session, request_id, record_json) VALUES (10, 's1', 'req-1', '" +
    launch_line +
    "')",
  )
  raw_exec_ok(
    raw, "INSERT INTO console_audit(ts, user, action, session, ok) VALUES (11, 'alice', 'launch', 's1', 1)",
  )
  raw_exec_ok(
    raw, "INSERT INTO file_sessions(session, mode) VALUES ('s1', 'files')",
  )
  raw_exec_ok(
    raw, "INSERT INTO file_sessions(session, mode) VALUES ('s2', 'empty')",
  )
  raw_exec_ok(
    raw,
    "INSERT INTO sources(id, session, kind, title, path, bytes, sha256, original_name, created_at) VALUES ('" +
    src_a +
    "', 's1', 'upload', 'a.txt', 'sources/a.txt', 3, 'h', 'a.txt', 100)",
  )
  raw_exec_ok(
    raw,
    "INSERT INTO artifacts(id, session, title, path, bytes, sha256, \"from\", created_at) VALUES ('" +
    art_b +
    "', 's1', 'B', 'outputs/b.txt', 5, 'h', 'pinned', 10)",
  )
  raw_exec_ok(
    raw,
    "INSERT INTO artifacts(id, session, title, path, bytes, sha256, \"from\", created_at) VALUES ('" +
    art_a +
    "', 's1', 'A', 'outputs/a.txt', 4, 'h', 'outputs', 20)",
  )
  raw_exec_ok(
    raw,
    "INSERT INTO artifacts(id, session, title, path, bytes, sha256, \"from\", created_at) VALUES ('" +
    art_d +
    "', 's1', 'D', 'analysis/data.csv', 6, 'h', 'declared', 30)",
  )
  raw_exec_ok(
    raw,
    "INSERT INTO human_files(id, session, name, bytes, sha256, created_at) VALUES ('" +
    hf_a +
    "', 's1', 'note.txt', 5, 'h', 100)",
  )
  // Pre-migration shape: v2 file_sessions CHECK rejects "repo", sources has 9 columns and
  // projects does not exist yet.
  let v2_repo = raw_exec_error(
    raw, "INSERT INTO file_sessions(session, mode) VALUES ('r1', 'repo')",
  )
  check(v2_repo.contains("CHECK"), "v2 should reject repo mode: " + v2_repo)
  let source_columns_before = raw_text(
    raw, "SELECT name FROM pragma_table_info('sources') ORDER BY cid",
  )
  assert_eq(source_columns_before.length(), 9)
  let tables_before = raw_text(
    raw, "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name",
  )
  check(
    !contains_value(tables_before, "projects"),
    "v2 should not have projects yet",
  )
  raw_close(raw)

  // First open runs the v2→v3, v3→v4, v4→v5, v5→v6 and v6→v7 steps.
  let db = open_ok(home)
  assert_eq(raw_int_one(db.handle, "PRAGMA user_version"), 7L)
  // Every v2 row survived the migration.
  let log = match db.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log.length(), 1)
  assert_eq(log[0], launch_line)
  let audits = match db.list_audit() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(audits.length(), 1)
  assert_eq(audits[0].user, "alice")
  let s1_mode = match db.file_facts_mode("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(s1_mode, "s1 mode"), "files")
  let s2_mode = match db.file_facts_mode("s2") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(s2_mode, "s2 mode"), "empty")
  let sources = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(sources.length(), 1)
  assert_eq(sources[0].id, src_a)
  expect_none(sources[0].url, "migrated source url")
  expect_none(sources[0].ref, "migrated source ref")
  expect_none(sources[0].commit, "migrated source commit")
  let artifacts = match db.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(artifacts.length(), 3)
  assert_eq(artifacts[0].id, art_b)
  assert_eq(artifacts[0].from, "pinned")
  assert_eq(artifacts[1].id, art_a)
  assert_eq(artifacts[1].from, "outputs")
  assert_eq(artifacts[2].id, art_d)
  assert_eq(artifacts[2].from, "declared")
  let humans = match db.list_human_files("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(humans.length(), 1)
  assert_eq(humans[0].id, hf_a)
  assert_eq(humans[0].name, "note.txt")
  // Schema v3 pieces: projects table, 12 source columns, rebuilt file_sessions CHECK, no
  // old tables left behind.
  let tables = raw_text(
    db.handle,
    "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name",
  )
  for
    expected in [
      "capability_grants", "control_events", "projects", "tool_builds", "tools",
    ] {
    check(
      contains_value(tables, expected),
      expected + " should exist after migration",
    )
  }
  check(
    !contains_value(tables, "file_sessions_v2_old"),
    "file_sessions_v2_old should be dropped",
  )
  check(
    !contains_value(tables, "artifacts_v1_old"),
    "artifacts_v1_old should be dropped",
  )
  let source_columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_table_info('sources') ORDER BY cid",
  )
  assert_eq(source_columns.length(), 12)
  assert_eq(source_columns[9], "url")
  assert_eq(source_columns[10], "ref")
  assert_eq(source_columns[11], "commit")
  let file_sessions_sql = raw_text_one(
    db.handle,
    "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'file_sessions'",
  )
  check(
    file_sessions_sql.contains("'repo'"),
    "rebuilt file_sessions should allow repo: " + file_sessions_sql,
  )
  let bad_mode = raw_exec_error(
    db.handle,
    "INSERT INTO file_sessions(session, mode) VALUES ('bad', 'git')",
  )
  check(
    bad_mode.contains("CHECK"),
    "rebuilt file_sessions should still reject bad modes: " + bad_mode,
  )
  // A repo mode + git source row is accepted after the migration.
  let git = git_source_row(
    "r1",
    "1",
    "https://example.com/repo.git",
    Some("main"),
    commit_sha("a"),
    300L,
  )
  match db.save_sources("r1", "repo", [git]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let r1_mode = match db.file_facts_mode("r1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(r1_mode, "r1 mode"), "repo")
  let git_rows = match db.list_sources("r1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(git_rows.length(), 1)
  assert_eq(git_rows[0].kind, "git")
  assert_eq(git_rows[0].path, "")
  assert_eq(git_rows[0].bytes, 0L)
  assert_eq(git_rows[0].sha256, "")
  assert_eq(git_rows[0].original_name, "https://example.com/repo.git")
  assert_eq(git_rows[0].url, Some("https://example.com/repo.git"))
  assert_eq(git_rows[0].ref, Some("main"))
  assert_eq(git_rows[0].commit, Some(commit_sha("a")))
  // The projects table is usable after the migration.
  let project = project_row(
    "a",
    "Alpha",
    "https://example.com/alpha.git",
    Some("main"),
    "do the thing",
    300L,
    300L,
  )
  match db.insert_project(project) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let fetched = match db.get_project(project.id) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(fetched, "project").name, "Alpha")
  db.close()
  // Reopen: still v7, the new repo source and project persist.
  let db2 = open_ok(home)
  defer db2.close()
  assert_eq(raw_int_one(db2.handle, "PRAGMA user_version"), 7L)
  let git_rows2 = match db2.list_sources("r1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(git_rows2.length(), 1)
  assert_eq(git_rows2[0].commit, Some(commit_sha("a")))
  let projects2 = match db2.list_projects() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(projects2.length(), 1)
  assert_eq(projects2[0].id, project.id)
}

///|
test "db: save_sources enforces the files/empty/repo source matrix" {
  let home = make_home("source-matrix")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let upload = source_row("s1", "a", "a.txt", 100L)
  let upload2 = source_row("s1", "b", "b.txt", 101L)
  let git = git_source_row(
    "s1",
    "c",
    "https://example.com/repo.git",
    Some("main"),
    commit_sha("a"),
    200L,
  )
  let git2 = git_source_row(
    "s1",
    "d",
    "file:///tmp/repo",
    None,
    commit_sha("b"),
    201L,
  )
  // files: uploads only, git columns NULL, paths under sources/.
  match db.save_sources("s1", "files", [upload, upload2]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let files_mode = match db.file_facts_mode("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(files_mode, "files mode"), "files")
  let uploads = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(uploads.length(), 2)
  assert_eq(uploads[0].kind, "upload")
  assert_eq(uploads[0].path, "sources/a.txt")
  expect_none(uploads[0].url, "upload url")
  expect_none(uploads[0].ref, "upload ref")
  expect_none(uploads[0].commit, "upload commit")
  assert_eq(uploads[1].id, upload2.id)
  // Invalid modes.
  expect_save_error(db, "s1", "bogus", [], "mode must be")
  expect_save_error(db, "s1", "git", [], "mode must be")
  // files: a git row, git columns on an upload, or a bad path are all rejected.
  expect_save_error(db, "s1", "files", [git], "git repository")
  expect_save_error(
    db,
    "s1",
    "files",
    [{ ..upload, url: Some("https://example.com/x"), }],
    "must not carry url/ref/commit",
  )
  expect_save_error(
    db,
    "s1",
    "files",
    [{ ..upload, ref: Some("main"), }],
    "must not carry url/ref/commit",
  )
  expect_save_error(
    db,
    "s1",
    "files",
    [{ ..upload, commit: Some(commit_sha("a")), }],
    "must not carry url/ref/commit",
  )
  expect_save_error(
    db,
    "s1",
    "files",
    [{ ..upload, path: "a.txt", }],
    "under \"sources/\"",
  )
  expect_save_error(
    db,
    "s1",
    "files",
    [{ ..upload, path: "sources/../a.txt", }],
    "under \"sources/\"",
  )
  expect_save_error(
    db,
    "s1",
    "files",
    [{ ..upload, session: "s2", }],
    "belongs to session",
  )
  // empty: no rows at all.
  expect_save_error(db, "s1", "empty", [upload], "takes no source rows")
  // repo: exactly one consistent git row, no uploads.
  expect_save_error(db, "s1", "repo", [], "requires exactly one git source row")
  expect_save_error(
    db,
    "s1",
    "repo",
    [git, git2],
    "requires exactly one git source row",
  )
  expect_save_error(db, "s1", "repo", [upload], "has kind \"upload\"")
  expect_save_error(
    db,
    "s1",
    "repo",
    [git, upload],
    "requires exactly one git source row",
  )
  expect_save_error(db, "s1", "repo", [{ ..git, url: None, }], "non-empty url")
  expect_save_error(
    db,
    "s1",
    "repo",
    [{ ..git, url: Some(""), }],
    "non-empty url",
  )
  expect_save_error(
    db,
    "s1",
    "repo",
    [{ ..git, original_name: "other", }],
    "original_name must equal its url",
  )
  expect_save_error(
    db,
    "s1",
    "repo",
    [{ ..git, path: "sources/x", }],
    "must have path \"\"",
  )
  expect_save_error(
    db,
    "s1",
    "repo",
    [{ ..git, bytes: 1L, }],
    "must have bytes 0",
  )
  expect_save_error(
    db,
    "s1",
    "repo",
    [{ ..git, sha256: "x", }],
    "must have sha256 \"\"",
  )
  expect_save_error(
    db,
    "s1",
    "repo",
    [{ ..git, ref: Some(""), }],
    "ref must be null or non-empty",
  )
  expect_save_error(
    db,
    "s1",
    "repo",
    [{ ..git, commit: None, }],
    "commit must be 40 lowercase hex",
  )
  expect_save_error(
    db,
    "s1",
    "repo",
    [{ ..git, commit: Some("a".repeat(39)), }],
    "commit must be 40 lowercase hex",
  )
  expect_save_error(
    db,
    "s1",
    "repo",
    [{ ..git, commit: Some("A".repeat(40)), }],
    "commit must be 40 lowercase hex",
  )
  expect_save_error(
    db,
    "s1",
    "repo",
    [{ ..git, commit: Some("g".repeat(40)), }],
    "commit must be 40 lowercase hex",
  )
  // None of the rejected saves changed the stored files-mode rows.
  let still_files = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(still_files.length(), 2)
  assert_eq(still_files[0].id, upload.id)
  let still_mode = match db.file_facts_mode("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(still_mode, "mode after rejects"), "files")
  // Valid repo rows: one git source, ref optional, and no uploads mixed in.
  match db.save_sources("s1", "repo", [git]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let repo_mode = match db.file_facts_mode("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(repo_mode, "repo mode"), "repo")
  let repo_rows = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(repo_rows.length(), 1)
  assert_eq(repo_rows[0].id, git.id)
  assert_eq(repo_rows[0].kind, "git")
  assert_eq(repo_rows[0].title, "repo")
  assert_eq(repo_rows[0].path, "")
  assert_eq(repo_rows[0].bytes, 0L)
  assert_eq(repo_rows[0].sha256, "")
  assert_eq(repo_rows[0].original_name, "https://example.com/repo.git")
  assert_eq(repo_rows[0].created_at, 200L)
  assert_eq(repo_rows[0].url, Some("https://example.com/repo.git"))
  assert_eq(repo_rows[0].ref, Some("main"))
  assert_eq(repo_rows[0].commit, Some(commit_sha("a")))
  // A rejected repo save leaves the valid repo row intact.
  expect_save_error(
    db,
    "s1",
    "repo",
    [{ ..git, commit: Some("short"), }],
    "commit must be 40 lowercase hex",
  )
  let after_reject = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(after_reject.length(), 1)
  assert_eq(after_reject[0].id, git.id)
  // A repo row with no ref stores NULL and reads back None.
  match db.save_sources("s1", "repo", [git2]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let no_ref = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(no_ref.length(), 1)
  assert_eq(no_ref[0].id, git2.id)
  assert_eq(no_ref[0].url, Some("file:///tmp/repo"))
  expect_none(no_ref[0].ref, "git ref None")
  assert_eq(no_ref[0].commit, Some(commit_sha("b")))
  // empty: replaces the repo row and mode with an empty file session.
  match db.save_sources("s1", "empty", []) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let empty_mode = match db.file_facts_mode("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(empty_mode, "empty mode"), "empty")
  let empty_rows = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(empty_rows.length(), 0)
  // delete_sources clears a repo mode/source too.
  match db.save_sources("s1", "repo", [git]) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match db.delete_sources("s1") {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let deleted_mode = match db.file_facts_mode("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(deleted_mode, "mode after delete_sources")
  let deleted_rows = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(deleted_rows.length(), 0)
}

///|
test "db: projects insert, list by created_at DESC then id, update and delete" {
  let home = make_home("projects")
  defer remove_tree(home)
  let db = open_ok(home)
  let p1 = project_row(
    "a",
    "Alpha",
    "https://example.com/alpha.git",
    Some("main"),
    "instructions A",
    100L,
    100L,
  )
  let p2 = project_row(
    "b",
    "Beta",
    "https://example.com/beta.git",
    None,
    "",
    200L,
    200L,
  )
  let p3 = project_row(
    "c",
    "Gamma",
    "file:///tmp/gamma.git",
    Some("refs/heads/dev"),
    "instructions C",
    100L,
    100L,
  )
  let empty = match db.list_projects() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(empty.length(), 0)
  for row in [p1, p2, p3] {
    match db.insert_project(row) {
      Ok(_) => ()
      Err(error) => fail(error)
    }
  }
  // created_at DESC, then id ASC: p2 (200), then p1/p3 (100, "a" before "c").
  let listed = match db.list_projects() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(listed.length(), 3)
  assert_eq(listed[0].id, p2.id)
  assert_eq(listed[0].name, "Beta")
  assert_eq(listed[0].ref, None)
  assert_eq(listed[0].instructions, "")
  assert_eq(listed[1].id, p1.id)
  assert_eq(listed[1].name, "Alpha")
  assert_eq(listed[1].repo_url, "https://example.com/alpha.git")
  assert_eq(listed[1].ref, Some("main"))
  assert_eq(listed[1].instructions, "instructions A")
  assert_eq(listed[1].created_at, 100L)
  assert_eq(listed[1].updated_at, 100L)
  assert_eq(listed[2].id, p3.id)
  assert_eq(listed[2].ref, Some("refs/heads/dev"))
  // get_project by id, missing -> None.
  let fetched = match db.get_project(p1.id) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  match fetched {
    Some(row) => {
      assert_eq(row.id, p1.id)
      assert_eq(row.name, "Alpha")
      assert_eq(row.ref, Some("main"))
    }
    None => fail("get_project should find the row")
  }
  let missing_get = match db.get_project("prj_" + "f".repeat(24)) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(missing_get, "unknown project")
  // Duplicate id is rejected.
  match
    db.insert_project(
      project_row(
        "a",
        "Duplicate",
        "https://example.com/dup.git",
        None,
        "",
        1L,
        1L,
      ),
    ) {
    Ok(_) => fail("duplicate project id should be rejected")
    Err(error) => {
      check(
        error.has_prefix("could not insert the project: "),
        "duplicate project prefix: " + error,
      )
      check(error.contains("UNIQUE"), "duplicate project detail: " + error)
    }
  }
  let after_dup = match db.list_projects() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(after_dup.length(), 3)
  // update_project replaces mutable fields, preserves created_at from the stored row, and
  // returns the updated row.
  let update_input : ProjectRow = {
    id: p1.id,
    name: "Alpha 2",
    repo_url: "https://example.com/alpha2.git",
    ref: None,
    instructions: "new instructions",
    created_at: 999L, // must be ignored: the original created_at is preserved
    updated_at: 300L,
  }
  let updated = match db.update_project(update_input) {
    Ok(row) => row
    Err(error) => fail(error)
  }
  assert_eq(updated.id, p1.id)
  assert_eq(updated.name, "Alpha 2")
  assert_eq(updated.repo_url, "https://example.com/alpha2.git")
  assert_eq(updated.ref, None)
  assert_eq(updated.instructions, "new instructions")
  assert_eq(updated.created_at, 100L)
  assert_eq(updated.updated_at, 300L)
  let refetched = match db.get_project(p1.id) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  match refetched {
    Some(row) => {
      assert_eq(row.name, "Alpha 2")
      assert_eq(row.created_at, 100L)
      assert_eq(row.updated_at, 300L)
    }
    None => fail("updated project should still exist")
  }
  // Ordering is by created_at (not updated_at): p1 stays between p2 and p3.
  let after_update = match db.list_projects() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(after_update.length(), 3)
  assert_eq(after_update[0].id, p2.id)
  assert_eq(after_update[1].id, p1.id)
  assert_eq(after_update[2].id, p3.id)
  // Updating a missing project is an error and never inserts.
  let ghost = project_row(
    "f",
    "Ghost",
    "https://example.com/ghost.git",
    None,
    "",
    1L,
    1L,
  )
  match db.update_project(ghost) {
    Ok(_) => fail("updating a missing project should fail")
    Err(error) => {
      check(
        error.has_prefix("could not update the project: "),
        "missing update prefix: " + error,
      )
      check(error.contains("does not exist"), "missing update detail: " + error)
    }
  }
  let ghost_get = match db.get_project(ghost.id) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(ghost_get, "ghost project after failed update")
  // delete_project reports whether a row was removed.
  match db.delete_project(p2.id) {
    Ok(true) => ()
    Ok(false) => fail("deleting an existing project should return true")
    Err(error) => fail(error)
  }
  let p2_get = match db.get_project(p2.id) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(p2_get, "deleted project")
  match db.delete_project(p2.id) {
    Ok(false) => ()
    Ok(true) => fail("deleting the same project twice should return false")
    Err(error) => fail(error)
  }
  match db.delete_project("prj_" + "e".repeat(24)) {
    Ok(false) => ()
    Ok(true) => fail("deleting a missing project should return false")
    Err(error) => fail(error)
  }
  let after_delete = match db.list_projects() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(after_delete.length(), 2)
  assert_eq(after_delete[0].id, p1.id)
  assert_eq(after_delete[1].id, p3.id)
  db.close()
  // Persistence across reopen: projects and their updates/deletes survive; user_version 7.
  let db2 = open_ok(home)
  defer db2.close()
  assert_eq(raw_int_one(db2.handle, "PRAGMA user_version"), 7L)
  let persisted = match db2.list_projects() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(persisted.length(), 2)
  assert_eq(persisted[0].id, p1.id)
  assert_eq(persisted[0].name, "Alpha 2")
  assert_eq(persisted[0].updated_at, 300L)
  assert_eq(persisted[1].id, p3.id)
  let p2_after = match db2.get_project(p2.id) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(p2_after, "deleted project after reopen")
}
