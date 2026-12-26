///|
/// Composition-time SQLite audit sink tests. `console/core` owns the audit vocabulary, entry
/// shape and best-effort policy, while the server installs the `console/db` sink through
/// `install_db_audit_sink` in `build_state`. These tests assert the `console_audit` rows and
/// schema-v6 `detail` that `@core.append`/`@core.record` write through that sink; the core
/// tests cover the port and the no-sink behavior.

///|
/// Every `console_audit` row in append order.
fn audit_sink_rows(home : String) -> Array[@db.AuditRow] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => abort("could not open the console DB: " + error)
  }
  defer db.close()
  match db.list_audit() {
    Ok(value) => value
    Err(error) => abort("could not read the audit rows: " + error)
  }
}

///|
async test "audit sink: core append and record write console_audit rows with detail" {
  let home = new_home("limes-audit-sink")
  install_db_audit_sink()
  @core.record(home, "alice", @core.ACTION_LAUNCH, "s1", true)
  @core.record(
    home,
    "person",
    @core.ACTION_PROVIDER_CREATE,
    "",
    true,
    detail="{\"name\":\"p1\"}",
  )
  match
    @core.append(
      home,
      {
        ts: 42UL,
        user: "a\"b\\c\nd",
        action: @core.ACTION_SECRET_SET,
        session: "",
        ok: false,
      },
      detail="{\"id\":\"sec_1\",\"kind\":\"api_key\",\"label\":\"label\"}",
    ) {
    Ok(_) => ()
    Err(error) => fail("append with detail failed: " + error)
  }
  let rows = audit_sink_rows(home)
  assert_eq(rows.length(), 3)
  assert_eq(rows[0].user, "alice")
  assert_eq(rows[0].action, "launch")
  assert_eq(rows[0].session, "s1")
  assert_eq(rows[0].ok, true)
  assert_eq(rows[0].ts > 0L, true)
  assert_eq(rows[0].detail, "")
  assert_eq(rows[1].user, "person")
  assert_eq(rows[1].action, "provider_create")
  assert_eq(rows[1].detail, "{\"name\":\"p1\"}")
  assert_eq(rows[2].user, "a\"b\\c\nd")
  assert_eq(rows[2].action, "secret_set")
  assert_eq(rows[2].session, "")
  assert_eq(rows[2].ok, false)
  assert_eq(rows[2].ts, 42L)
  assert_eq(
    rows[2].detail,
    "{\"id\":\"sec_1\",\"kind\":\"api_key\",\"label\":\"label\"}",
  )
  assert_eq(rows[0].seq < rows[1].seq, true)
  assert_eq(rows[1].seq < rows[2].seq, true)
  // The legacy JSONL file is still not written.
  assert_true(!path_is_regular(home + "/" + @core.CONSOLE_AUDIT_FILE))
}

///|
async test "audit sink: installing is idempotent and append creates a nested home" {
  let root = new_home("limes-audit-sink-nested")
  let home = root + "/nested/deep"
  install_db_audit_sink()
  install_db_audit_sink()
  match
    @core.append(home, {
      ts: 1UL,
      user: "alice",
      action: @core.ACTION_STOP,
      session: "s1",
      ok: true,
    }) {
    Ok(_) => ()
    Err(error) => fail("append failed: " + error)
  }
  let rows = audit_sink_rows(home)
  assert_eq(rows.length(), 1)
  assert_eq(rows[0].user, "alice")
  assert_eq(rows[0].action, "stop")
  assert_eq(rows[0].session, "s1")
  assert_eq(rows[0].ts, 1L)
}

///|
async test "audit sink: a failing store is a warning for record and an error for append" {
  let root = new_home("limes-audit-sink-fail")
  let blocked = root + "/blocked"
  write_at(blocked, "not a directory")
  let bad_home = blocked + "/child"
  install_db_audit_sink()
  // `record` is best effort: no exception escapes even though the store cannot be opened.
  @core.record(bad_home, "alice", @core.ACTION_STOP, "s1", true)
  // `append` surfaces the adapter error instead of pretending the row was written.
  match
    @core.append(bad_home, {
      ts: 1UL,
      user: "alice",
      action: @core.ACTION_STOP,
      session: "s1",
      ok: true,
    }) {
    Ok(_) => fail("append must surface a store failure")
    Err(error) =>
      assert_true(error.contains("could not append the audit record"))
  }
}
