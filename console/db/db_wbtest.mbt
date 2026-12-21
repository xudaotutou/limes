///|
/// Whitebox tests for the SQLite control-plane store: open/pragmas/WAL, schema v1 and
/// migrations, append-only triggers, launches, audit, file facts, one-shot helpers and
/// persistence across reopen.

///|
test "db: open creates nested home, 0600 file and verified WAL; external read sees commits" {
  let root = temp_root("open")
  let home = join_path(join_path(root, "nested"), "deep")
  defer remove_tree(root)
  let db = open_ok(home)
  let path = control_db_path(home)
  assert_eq(path, home + "/console.db")
  assert_eq(exists(path), true)
  assert_eq(file_mode(path), 0o600)
  assert_eq(raw_text_one(db.handle, "PRAGMA journal_mode"), "wal")
  assert_eq(raw_int_one(db.handle, "PRAGMA synchronous"), 2L)
  assert_eq(raw_int_one(db.handle, "PRAGMA foreign_keys"), 1L)
  assert_eq(raw_int_one(db.handle, "PRAGMA busy_timeout"), 5000L)
  assert_eq(raw_int_one(db.handle, "PRAGMA wal_autocheckpoint"), 1000L)
  assert_eq(raw_int_one(db.handle, "PRAGMA user_version"), 1L)
  // WAL side files exist while the console holds the database open and inherit the
  // database's 0600 mode (they hold the same control-plane evidence).
  assert_eq(exists(path + "-wal"), true)
  assert_eq(exists(path + "-shm"), true)
  assert_eq(file_mode(path + "-wal"), 0o600)
  assert_eq(file_mode(path + "-shm"), 0o600)
  // A separate read-only connection sees committed rows while the console is running.
  let line = launch_json(1L, "s1", Some("req-1"))
  match db.append_launch(line) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let ro = read_only_open(path)
  check(ro != 0, "read-only open should succeed while the console runs")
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
  assert_eq(raw_int_one(db2.handle, "PRAGMA user_version"), 1L)
  assert_eq(raw_text_one(db2.handle, "PRAGMA journal_mode"), "wal")
  let log = match db2.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log.length(), 1)
  assert_eq(log[0], line)
}

///|
test "db: an existing database file with broader permissions is tightened to 0600" {
  let home = make_home("mode")
  defer remove_tree(home)
  let path = control_db_path(home)
  write_file(path, "")
  let db = open_ok(home)
  defer db.close()
  assert_eq(file_mode(path), 0o600)
  assert_eq(raw_int_one(db.handle, "PRAGMA user_version"), 1L)
}

///|
test "db: schema v1 has the contract tables, indexes and append-only triggers" {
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
      "artifacts", "console_audit", "file_sessions", "launches", "meta", "sources",
    ] {
    check(contains_value(tables, expected), "missing table " + expected)
  }
  let indexes = raw_text(
    db.handle,
    "SELECT name FROM sqlite_master WHERE type = 'index' AND name NOT LIKE 'sqlite_%' ORDER BY name",
  )
  for
    expected in [
      "artifacts_session", "launches_request_id", "launches_session", "sources_session",
    ] {
    check(contains_value(indexes, expected), "missing index " + expected)
  }
  for
    expected in [
      "console_audit_no_delete", "console_audit_no_update", "launches_no_delete",
      "launches_no_update",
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
  // sources and artifacts columns (artifacts quotes "from")
  let artifact_columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_table_info('artifacts') ORDER BY cid",
  )
  assert_eq(artifact_columns.length(), 8)
  assert_eq(artifact_columns[0], "id")
  assert_eq(artifact_columns[1], "session")
  assert_eq(artifact_columns[6], "from")
  assert_eq(artifact_columns[7], "created_at")
}

///|
test "db: a newer schema version is refused and left untouched" {
  let home = make_home("migration-newer")
  defer remove_tree(home)
  let path = control_db_path(home)
  let raw = raw_open_path(path)
  raw_exec_ok(raw, "PRAGMA user_version = 2")
  raw_close(raw)
  let error = open_err(home)
  check(
    error.contains("newer than this console supports"),
    "error should mention the newer version: " + error,
  )
  let raw2 = raw_open_path(path)
  assert_eq(raw_int_one(raw2, "PRAGMA user_version"), 2L)
  raw_close(raw2)
}

///|
test "db: a version-0 database with tables already present is brought to v1" {
  let home = make_home("migration-zero")
  defer remove_tree(home)
  let path = control_db_path(home)
  let raw = raw_open_path(path)
  raw_exec_ok(raw, schema_v1_sql)
  assert_eq(raw_int_one(raw, "PRAGMA user_version"), 0L)
  raw_close(raw)
  let db = open_ok(home)
  defer db.close()
  assert_eq(raw_int_one(db.handle, "PRAGMA user_version"), 1L)
  // The idempotent v1 script did not disturb the tables.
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
test "db: one-shot helpers open and close; reads on a fresh home return empty" {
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
  // The one-shot helpers created the file 0600.
  assert_eq(file_mode(control_db_path(home)), 0o600)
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
  check(error.contains("WAL"), "WAL refusal should mention WAL: " + error)
  // No silent fallback to rollback: the DB was not left in WAL mode.
  remove_tree(path + "-wal")
  let raw2 = raw_open_path(path)
  assert_eq(raw_text_one(raw2, "PRAGMA journal_mode"), "delete")
  raw_close(raw2)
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
