///|
/// Whitebox tests for the ADR 0037 Phase 4 transactional outbox (schema v7): the fresh table
/// and its constraints, the v6→v7 migration, enqueue from all six MCP/tool/toolhost
/// mutations (one row each except tool activation/revocation, which enqueue two), rollback
/// atomicity in both directions (including a failing second enqueue), list/filter/order/
/// limit/count semantics and done/failed marking (by open action and by id, attempts,
/// bounded last_error).

///|
fn toolhost_row(
  mode : String,
  url : String,
  image : String,
  status : String,
  detail : String,
  ts : Int64,
) -> ToolhostRow {
  { mode, url, image, status, detail, updated_at: ts, }
}

///|
fn insert_outbox_raw(
  db : ControlDb,
  id : Int64,
  created_at : Int64,
  fact_kind : String,
  fact_id : String,
  action : String,
  target : String,
  attempts : Int64,
  status : String,
  last_error : String,
  detail_json : String,
) -> Unit raise {
  match
    run_write(
      db.handle,
      "INSERT INTO outbox(id, created_at, fact_kind, fact_id, action, target, attempts, status, last_error, detail_json) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
      [
        Bind::Int(id),
        Bind::Int(created_at),
        Bind::Text(fact_kind),
        Bind::Text(fact_id),
        Bind::Text(action),
        Bind::Text(target),
        Bind::Int(attempts),
        Bind::Text(status),
        Bind::Text(last_error),
        Bind::Text(detail_json),
      ],
    ) {
    Ok(_) => ()
    Err(error) => fail("insert outbox raw: " + error)
  }
}

///|
fn expect_outbox_ids(
  rows : Array[OutboxRow],
  expected : Array[Int64],
  what : String,
) -> Unit raise {
  if rows.length() != expected.length() {
    fail(
      what +
      ": expected " +
      expected.length().to_string() +
      " rows, got " +
      rows.length().to_string(),
    )
  }
  for index in 0..<rows.length() {
    if rows[index].id != expected[index] {
      fail(
        what +
        ": index " +
        index.to_string() +
        " expected id " +
        expected[index].to_string() +
        ", got " +
        rows[index].id.to_string(),
      )
    }
  }
}

///|
fn outbox_row_by_id(rows : Array[OutboxRow], id : Int64) -> OutboxRow raise {
  for row in rows {
    if row.id == id {
      return row
    }
  }
  fail("outbox row " + id.to_string() + " missing")
}

///|
test "outbox: fresh DB is schema v7 with the outbox table, defaults, CHECK and (status,id) index" {
  let home = make_home("outbox-schema")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  assert_eq(schema_version, 7L)
  assert_eq(raw_int_one(db.handle, "PRAGMA user_version"), 7L)
  let columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_table_info('outbox') ORDER BY cid",
  )
  let expected : Array[String] = [
    "id", "created_at", "fact_kind", "fact_id", "action", "target", "attempts", "status",
    "last_error", "detail_json",
  ]
  assert_eq(columns.length(), expected.length())
  for index in 0..<expected.length() {
    assert_eq(columns[index], expected[index])
  }
  // `(status, id)` index for open scans and status-filtered lists.
  let indexes = raw_text(
    db.handle,
    "SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'outbox' ORDER BY name",
  )
  check(
    contains_value(indexes, "outbox_status_id"),
    "missing outbox_status_id index: " + indexes.join(","),
  )
  let index_columns = raw_text(
    db.handle,
    "SELECT name FROM pragma_index_info('outbox_status_id') ORDER BY seqno",
  )
  assert_eq(index_columns.length(), 2)
  assert_eq(index_columns[0], "status")
  assert_eq(index_columns[1], "id")
  // The outbox is mutable work state: no append-only triggers.
  let triggers = raw_text(
    db.handle,
    "SELECT name FROM sqlite_master WHERE type = 'trigger' AND tbl_name = 'outbox'",
  )
  assert_eq(triggers.length(), 0)
  // Defaults: a minimal insert is pending with zero attempts, empty error and `{}` detail.
  raw_exec_ok(
    db.handle,
    "INSERT INTO outbox(created_at, fact_kind, fact_id, action, target) VALUES (42, 'mcp_server', 'alpha', 'refresh_mcp_catalogs', 'mcp/catalogs')",
  )
  let rows = unwrap_ok(list_outbox(home, "all", 10), "fresh row")
  assert_eq(rows.length(), 1)
  assert_eq(rows[0].id, 1L)
  assert_eq(rows[0].created_at, 42L)
  assert_eq(rows[0].fact_kind, "mcp_server")
  assert_eq(rows[0].fact_id, "alpha")
  assert_eq(rows[0].action, "refresh_mcp_catalogs")
  assert_eq(rows[0].target, "mcp/catalogs")
  assert_eq(rows[0].attempts, 0L)
  assert_eq(rows[0].status, "pending")
  assert_eq(rows[0].last_error, "")
  assert_eq(rows[0].detail_json, "{}")
  // REOPEN validates the AUTOINCREMENT sequence after an explicit raw insert.
  assert_eq(
    raw_int_one(
      db.handle,
      "SELECT seq FROM sqlite_sequence WHERE name = 'outbox'",
    ),
    1L,
  )
  // The status CHECK refuses anything outside pending|done|failed.
  let bad = raw_exec_error(
    db.handle,
    "INSERT INTO outbox(created_at, fact_kind, fact_id, action, target, status) VALUES (43, 'tool', 't1', 'refresh_mcp_catalogs', 'mcp/catalogs', 'queued')",
  )
  check(
    bad.contains("CHECK constraint failed"),
    "status CHECK should reject 'queued': " + bad,
  )
}

///|
test "outbox: a v6 database migrates to v7 keeping pre-existing rows and starting the outbox empty" {
  let home = make_home("outbox-migration-v6-v7")
  defer remove_tree(home)
  let path = control_db_path(home)
  let raw = raw_open_path(path)
  raw_exec_ok(raw, schema_v1_sql)
  raw_exec_ok(raw, schema_v2_sql)
  raw_exec_ok(raw, schema_v3_sql)
  raw_exec_ok(raw, schema_v4_sql)
  raw_exec_ok(raw, schema_v5_sql)
  raw_exec_ok(raw, schema_v6_sql)
  raw_exec_ok(raw, "PRAGMA user_version = 6")
  let launch_line = launch_json(10L, "s1", Some("req-1"))
  raw_exec_ok(
    raw,
    "INSERT INTO launches(ts, session, request_id, record_json) VALUES (10, 's1', 'req-1', '" +
    launch_line +
    "')",
  )
  raw_exec_ok(
    raw, "INSERT INTO console_audit(ts, user, action, session, ok, detail) VALUES (11, 'person', 'mcp_server_create', '', 1, '{\"name\":\"legacy\"}')",
  )
  raw_exec_ok(
    raw, "INSERT INTO mcp_servers(name, url, auth_header, credential_ref, tools_json, artifact_json, enabled, created_at, updated_at) VALUES ('legacy', 'https://legacy.example/mcp', 'authorization', NULL, '[{\"name\":\"echo\"}]', NULL, 1, 50, 60)",
  )
  raw_exec_ok(
    raw, "INSERT INTO projects(id, name, repo_url, ref, instructions, created_at, updated_at) VALUES ('prj_legacy', 'Legacy', 'https://example.com/p.git', 'main', 'do it', 70, 80)",
  )
  raw_exec_ok(
    raw, "INSERT INTO secrets(id, kind, label, fingerprint, created_at, updated_at) VALUES ('sec_legacy', 'api_key', 'old', 'fp', 90, 90)",
  )
  // Pre-migration: version 6, no outbox table.
  assert_eq(raw_int_one(raw, "PRAGMA user_version"), 6L)
  check(
    raw_exec_error(raw, "SELECT * FROM outbox LIMIT 1").contains(
      "no such table",
    ),
    "v6 should not have an outbox table",
  )
  raw_close(raw)
  // Opening runs only v6→v7.
  let db = open_ok(home)
  assert_eq(raw_int_one(db.handle, "PRAGMA user_version"), 7L)
  assert_eq(raw_int_one(db.handle, "SELECT COUNT(*) FROM outbox"), 0L)
  // Every pre-existing row survived.
  let log = match db.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log.length(), 1)
  assert_eq(log[0], launch_line)
  assert_eq(raw_int_one(db.handle, "SELECT COUNT(*) FROM projects"), 1L)
  assert_eq(raw_int_one(db.handle, "SELECT COUNT(*) FROM secrets"), 1L)
  let audits = match db.list_audit() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(audits.length(), 1)
  assert_eq(audits[0].detail, "{\"name\":\"legacy\"}")
  let legacy = expect_some(
    unwrap_ok(get_mcp_server(home, "legacy"), "legacy server"),
    "legacy server",
  )
  assert_eq(legacy.url, "https://legacy.example/mcp")
  assert_eq(legacy.tools_json, "[{\"name\":\"echo\"}]")
  // The new table is usable in the same DB: a real delete enqueues one row.
  assert_eq(unwrap_ok(delete_mcp_server(home, "legacy"), "delete legacy"), true)
  let rows = unwrap_ok(list_outbox(home, "all", 10), "after delete")
  assert_eq(rows.length(), 1)
  assert_eq(rows[0].fact_kind, "mcp_server")
  assert_eq(rows[0].fact_id, "legacy")
  assert_eq(rows[0].action, "refresh_mcp_catalogs")
  assert_eq(rows[0].target, "mcp/catalogs")
  assert_eq(rows[0].status, "pending")
  assert_eq(rows[0].detail_json, "{\"reason\":\"delete_mcp_server\"}")
  db.close()
  // Reopening is a no-op at v7 and the row persists.
  let db2 = open_ok(home)
  defer db2.close()
  assert_eq(raw_int_one(db2.handle, "PRAGMA user_version"), 7L)
  assert_eq(unwrap_ok(list_outbox(home, "all", 10), "after reopen").length(), 1)
}

///|
test "outbox: MCP server upsert/allowlist/delete and toolhost saves enqueue one pending refresh row each" {
  let home = make_home("outbox-enqueue-registry")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  // Create: fact mcp_server/alpha, timestamp from the row's updated_at, fixed reason.
  let created = unwrap_ok(
    upsert_mcp_server(
      home,
      mcp_row("alpha", "https://alpha.example/mcp", None, true, 100L),
    ),
    "create alpha",
  )
  assert_eq(created.created_at, 100L)
  let rows = unwrap_ok(list_outbox(home, "all", 10), "after create")
  assert_eq(rows.length(), 1)
  assert_eq(rows[0].created_at, 100L)
  assert_eq(rows[0].fact_kind, "mcp_server")
  assert_eq(rows[0].fact_id, "alpha")
  assert_eq(rows[0].action, outbox_action_refresh_mcp_catalogs)
  assert_eq(rows[0].target, outbox_target_mcp_catalogs)
  assert_eq(rows[0].action, "refresh_mcp_catalogs")
  assert_eq(rows[0].target, "mcp/catalogs")
  assert_eq(rows[0].attempts, 0L)
  assert_eq(rows[0].status, "pending")
  assert_eq(rows[0].last_error, "")
  assert_eq(rows[0].detail_json, "{\"reason\":\"upsert_mcp_server\"}")
  // Update: one more row, created_at from the new updated_at; created_at on the fact is kept.
  let updated = unwrap_ok(
    upsert_mcp_server(home, {
      ..mcp_row("alpha", "https://alpha2.example/mcp", None, true, 110L),
      tools_json: "[{\"name\":\"echo\"}]",
    }),
    "update alpha",
  )
  assert_eq(updated.created_at, 100L)
  assert_eq(updated.updated_at, 110L)
  let rows2 = unwrap_ok(list_outbox(home, "all", 10), "after update")
  assert_eq(rows2.length(), 2)
  assert_eq(rows2[0].created_at, 110L)
  assert_eq(rows2[0].fact_id, "alpha")
  assert_eq(rows2[0].detail_json, "{\"reason\":\"upsert_mcp_server\"}")
  assert_eq(rows2[1].created_at, 100L)
  // Allowlist set and clear: both enqueue with the current-second fallback timestamp.
  let before_allow = (@env.now() / 1000).reinterpret_as_int64()
  unwrap_ok(
    set_mcp_server_allowlist(home, "alpha", Some(["s1", "s2"])),
    "set allowlist",
  )
  let after_allow = (@env.now() / 1000).reinterpret_as_int64()
  let rows3 = unwrap_ok(list_outbox(home, "all", 10), "after set allowlist")
  assert_eq(rows3.length(), 3)
  assert_eq(rows3[0].fact_kind, "mcp_server")
  assert_eq(rows3[0].fact_id, "alpha")
  assert_eq(rows3[0].detail_json, "{\"reason\":\"set_mcp_server_allowlist\"}")
  check(
    rows3[0].created_at >= before_allow && rows3[0].created_at <= after_allow,
    "allowlist created_at should be current Unix seconds",
  )
  unwrap_ok(set_mcp_server_allowlist(home, "alpha", None), "clear allowlist")
  let rows4 = unwrap_ok(list_outbox(home, "all", 10), "after clear allowlist")
  assert_eq(rows4.length(), 4)
  assert_eq(rows4[0].detail_json, "{\"reason\":\"set_mcp_server_allowlist\"}")
  // Delete: enqueues once; deleting a missing server returns false and enqueues nothing.
  let before_delete = (@env.now() / 1000).reinterpret_as_int64()
  assert_eq(unwrap_ok(delete_mcp_server(home, "alpha"), "delete alpha"), true)
  let after_delete = (@env.now() / 1000).reinterpret_as_int64()
  let rows5 = unwrap_ok(list_outbox(home, "all", 10), "after delete")
  assert_eq(rows5.length(), 5)
  assert_eq(rows5[0].fact_id, "alpha")
  assert_eq(rows5[0].detail_json, "{\"reason\":\"delete_mcp_server\"}")
  check(
    rows5[0].created_at >= before_delete && rows5[0].created_at <= after_delete,
    "delete created_at should be current Unix seconds",
  )
  assert_eq(
    unwrap_ok(delete_mcp_server(home, "alpha"), "delete missing"),
    false,
  )
  assert_eq(
    unwrap_ok(list_outbox(home, "all", 10), "after missing delete").length(),
    5,
  )
  // Toolhost singleton: fact_kind toolhost, fact_id "singleton", created_at = row.updated_at.
  let _ = unwrap_ok(
    save_toolhost(
      home,
      toolhost_row(
        "managed", "http://limes-toolhost:19876", "limes-toolhost:dev", "running",
        "", 200L,
      ),
    ),
    "save toolhost",
  )
  let rows6 = unwrap_ok(list_outbox(home, "all", 10), "after toolhost save")
  assert_eq(rows6.length(), 6)
  assert_eq(rows6[0].created_at, 200L)
  assert_eq(rows6[0].fact_kind, "toolhost")
  assert_eq(rows6[0].fact_id, "singleton")
  assert_eq(rows6[0].detail_json, "{\"reason\":\"save_toolhost\"}")
  // Updating the singleton enqueues again with the new timestamp.
  let _ = unwrap_ok(
    save_toolhost(
      home,
      toolhost_row(
        "managed", "http://limes-toolhost:19876", "limes-toolhost:dev", "stopped",
        "stopped by person", 210L,
      ),
    ),
    "update toolhost",
  )
  let rows7 = unwrap_ok(list_outbox(home, "all", 10), "after toolhost update")
  assert_eq(rows7.length(), 7)
  assert_eq(rows7[0].created_at, 210L)
  assert_eq(rows7[0].fact_kind, "toolhost")
  assert_eq(rows7[0].detail_json, "{\"reason\":\"save_toolhost\"}")
  // A rejected toolhost mode writes nothing and enqueues nothing.
  expect_result_error(
    save_toolhost(home, toolhost_row("other", "", "", "running", "", 220L)),
    "could not save the toolhost state: ",
    "mode must be",
  )
  assert_eq(
    unwrap_ok(list_outbox(home, "all", 10), "after bad toolhost").length(),
    7,
  )
}

///|
test "outbox: tool activate and revoke enqueue catalog and tool-active rows with the operation timestamp" {
  let home = make_home("outbox-enqueue-tools")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let tool = tool_row("a", "hello", "1.0.0", "session", Some("s1"), 100L)
  unwrap_ok(
    insert_tool_proposal(home, tool, tool_build_row("a", tool, 100L)),
    "propose tool",
  )
  // Proposing a tool does not derive catalog or active-dir content, so it enqueues nothing.
  assert_eq(
    unwrap_ok(list_outbox(home, "all", 10), "after propose").length(),
    0,
  )
  // Failed activation (invalid scope) writes nothing and enqueues nothing.
  expect_result_error(
    activate_tool(
      home,
      tool.id,
      grant_id("a"),
      "bad",
      "alice",
      "person",
      "{}",
      150L,
    ),
    "could not activate tool: ",
    "scope must be",
  )
  assert_eq(
    unwrap_ok(list_outbox(home, "all", 10), "after bad activate").length(),
    0,
  )
  // Activation: two rows in one transaction, oldest first (id 1 then id 2): fact tool/<id>,
  // created_at = ts, reason activate_tool; catalog row first, tool-active row second.
  unwrap_ok(
    activate_tool(
      home,
      tool.id,
      grant_id("a"),
      "session",
      "alice",
      "person",
      "{}",
      150L,
    ),
    "activate tool",
  )
  let rows = unwrap_ok(list_open_outbox(home, 10), "after activate")
  assert_eq(rows.length(), 2)
  assert_eq(rows[0].id, 1L)
  assert_eq(rows[0].created_at, 150L)
  assert_eq(rows[0].fact_kind, "tool")
  assert_eq(rows[0].fact_id, tool.id)
  assert_eq(rows[0].action, outbox_action_refresh_mcp_catalogs)
  assert_eq(rows[0].action, "refresh_mcp_catalogs")
  assert_eq(rows[0].target, outbox_target_mcp_catalogs)
  assert_eq(rows[0].target, "mcp/catalogs")
  assert_eq(rows[0].attempts, 0L)
  assert_eq(rows[0].status, "pending")
  assert_eq(rows[0].last_error, "")
  assert_eq(rows[0].detail_json, "{\"reason\":\"activate_tool\"}")
  assert_eq(rows[1].id, 2L)
  assert_eq(rows[1].created_at, 150L)
  assert_eq(rows[1].fact_kind, "tool")
  assert_eq(rows[1].fact_id, tool.id)
  assert_eq(rows[1].action, outbox_action_sync_tool_active)
  assert_eq(rows[1].action, "sync_tool_active")
  assert_eq(rows[1].target, outbox_target_tool_active)
  assert_eq(rows[1].target, "tools/active")
  assert_eq(rows[1].attempts, 0L)
  assert_eq(rows[1].status, "pending")
  assert_eq(rows[1].last_error, "")
  assert_eq(rows[1].detail_json, "{\"reason\":\"activate_tool\"}")
  // Newest-first listing shows the tool-active row above the catalog row.
  expect_outbox_ids(
    unwrap_ok(list_outbox(home, "all", 10), "after activate newest-first"),
    [2L, 1L],
    "activation rows newest-first",
  )
  assert_eq(
    unwrap_ok(
      count_open_outbox_action(home, outbox_action_refresh_mcp_catalogs),
      "count open refresh after activate",
    ),
    1L,
  )
  assert_eq(
    unwrap_ok(
      count_open_outbox_action(home, outbox_action_sync_tool_active),
      "count open sync after activate",
    ),
    1L,
  )
  // Failed revokes (missing, then pending) leave the two activation rows and add none.
  expect_result_error(
    revoke_tool(home, "tl_missing", 160L),
    "could not revoke tool: ",
    "does not exist",
  )
  let pending = tool_row("b", "pending", "1.0.0", "session", Some("s1"), 110L)
  unwrap_ok(
    insert_tool_proposal(home, pending, tool_build_row("b", pending, 110L)),
    "propose pending",
  )
  expect_result_error(
    revoke_tool(home, pending.id, 161L),
    "could not revoke tool: ",
    "not active",
  )
  assert_eq(
    unwrap_ok(list_outbox(home, "all", 10), "after failed revokes").length(),
    2,
  )
  // Revocation adds two more rows with created_at = ts and reason revoke_tool; total 4.
  unwrap_ok(revoke_tool(home, tool.id, 170L), "revoke tool")
  let rows2 = unwrap_ok(list_open_outbox(home, 10), "after revoke")
  assert_eq(rows2.length(), 4)
  // The activation pair is unchanged; the revocation pair follows in the same order.
  assert_eq(rows2[0].id, 1L)
  assert_eq(rows2[0].action, "refresh_mcp_catalogs")
  assert_eq(rows2[0].created_at, 150L)
  assert_eq(rows2[1].id, 2L)
  assert_eq(rows2[1].action, "sync_tool_active")
  assert_eq(rows2[1].created_at, 150L)
  assert_eq(rows2[2].id, 3L)
  assert_eq(rows2[2].created_at, 170L)
  assert_eq(rows2[2].fact_kind, "tool")
  assert_eq(rows2[2].fact_id, tool.id)
  assert_eq(rows2[2].action, outbox_action_refresh_mcp_catalogs)
  assert_eq(rows2[2].action, "refresh_mcp_catalogs")
  assert_eq(rows2[2].target, outbox_target_mcp_catalogs)
  assert_eq(rows2[2].target, "mcp/catalogs")
  assert_eq(rows2[2].attempts, 0L)
  assert_eq(rows2[2].status, "pending")
  assert_eq(rows2[2].last_error, "")
  assert_eq(rows2[2].detail_json, "{\"reason\":\"revoke_tool\"}")
  assert_eq(rows2[3].id, 4L)
  assert_eq(rows2[3].created_at, 170L)
  assert_eq(rows2[3].fact_kind, "tool")
  assert_eq(rows2[3].fact_id, tool.id)
  assert_eq(rows2[3].action, outbox_action_sync_tool_active)
  assert_eq(rows2[3].action, "sync_tool_active")
  assert_eq(rows2[3].target, outbox_target_tool_active)
  assert_eq(rows2[3].target, "tools/active")
  assert_eq(rows2[3].attempts, 0L)
  assert_eq(rows2[3].status, "pending")
  assert_eq(rows2[3].last_error, "")
  assert_eq(rows2[3].detail_json, "{\"reason\":\"revoke_tool\"}")
  // A second revoke fails and does not enqueue a fifth row.
  expect_result_error(
    revoke_tool(home, tool.id, 180L),
    "could not revoke tool: ",
    "not active",
  )
  assert_eq(
    unwrap_ok(list_outbox(home, "all", 10), "after second revoke").length(),
    4,
  )
}

///|
test "outbox: a failed outbox insert rolls back every mutation" {
  let home = make_home("outbox-rollback-outbox-fail")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  // Seed existing facts (their enqueues form the baseline).
  let _ = unwrap_ok(
    upsert_mcp_server(
      home,
      mcp_row("alpha", "https://alpha.example/mcp", None, true, 100L),
    ),
    "seed alpha",
  )
  let _ = unwrap_ok(
    save_toolhost(
      home,
      toolhost_row(
        "managed", "http://limes-toolhost:19876", "limes-toolhost:dev", "running",
        "", 200L,
      ),
    ),
    "seed toolhost",
  )
  let pending_tool = tool_row(
    "a",
    "hello",
    "1.0.0",
    "session",
    Some("s1"),
    100L,
  )
  unwrap_ok(
    insert_tool_proposal(
      home,
      pending_tool,
      tool_build_row("a", pending_tool, 100L),
    ),
    "seed pending tool",
  )
  let active_tool = tool_row(
    "b",
    "active",
    "1.0.0",
    "session",
    Some("s1"),
    110L,
  )
  unwrap_ok(
    insert_tool_proposal(
      home,
      active_tool,
      tool_build_row("b", active_tool, 110L),
    ),
    "seed active tool",
  )
  unwrap_ok(
    activate_tool(
      home,
      active_tool.id,
      grant_id("b"),
      "session",
      "alice",
      "person",
      "{}",
      120L,
    ),
    "activate seed tool",
  )
  // Baseline: alpha (1) + toolhost (1) + active-tool activation (2) = 4 pending rows.
  let baseline = unwrap_ok(outbox_counts(home), "baseline counts")
  assert_eq(baseline.pending, 4L)
  assert_eq(baseline.failed, 0L)
  assert_eq(baseline.done, 0L)
  raw_exec_ok(
    db.handle,
    "CREATE TRIGGER block_outbox BEFORE INSERT ON outbox BEGIN SELECT RAISE(ABORT, 'outbox insert blocked'); END",
  )
  // 1) MCP server create rolls back.
  expect_result_error(
    upsert_mcp_server(
      home,
      mcp_row("beta", "https://beta.example/mcp", None, true, 130L),
    ),
    "could not save MCP server: ",
    "outbox insert blocked",
  )
  expect_none(
    unwrap_ok(get_mcp_server(home, "beta"), "beta"),
    "beta rolled back",
  )
  // 2) MCP server update rolls back to the old values.
  expect_result_error(
    upsert_mcp_server(home, {
      ..mcp_row("alpha", "https://changed.example/mcp", None, true, 140L),
      tools_json: "[\"changed\"]",
    }),
    "could not save MCP server: ",
    "outbox insert blocked",
  )
  let alpha = expect_some(
    unwrap_ok(get_mcp_server(home, "alpha"), "alpha"),
    "alpha",
  )
  assert_eq(alpha.url, "https://alpha.example/mcp")
  assert_eq(alpha.tools_json, "[]")
  assert_eq(alpha.updated_at, 100L)
  // 3) Allowlist replace rolls back.
  expect_result_error(
    set_mcp_server_allowlist(home, "alpha", Some(["s1"])),
    "could not save the MCP server allowlist: ",
    "outbox insert blocked",
  )
  assert_eq(
    unwrap_ok(list_mcp_server_allowlist(home, "alpha"), "alpha allowlist").length(),
    0,
  )
  // 4) MCP server delete rolls back.
  expect_result_error(
    delete_mcp_server(home, "alpha"),
    "could not delete MCP server: ",
    "outbox insert blocked",
  )
  let _ = expect_some(
    unwrap_ok(get_mcp_server(home, "alpha"), "alpha after delete"),
    "alpha",
  )
  // 5) Toolhost save rolls back to the old row.
  expect_result_error(
    save_toolhost(
      home,
      toolhost_row(
        "managed", "http://changed:1", "img:changed", "stopped", "changed", 210L,
      ),
    ),
    "could not save the toolhost state: ",
    "outbox insert blocked",
  )
  let toolhost = expect_some(
    unwrap_ok(get_toolhost(home), "toolhost"),
    "toolhost",
  )
  assert_eq(toolhost.url, "http://limes-toolhost:19876")
  assert_eq(toolhost.image, "limes-toolhost:dev")
  assert_eq(toolhost.status, "running")
  assert_eq(toolhost.updated_at, 200L)
  // 6) Tool activation rolls back the status change and the grant insert.
  expect_result_error(
    activate_tool(
      home,
      pending_tool.id,
      grant_id("a"),
      "session",
      "alice",
      "person",
      "{}",
      150L,
    ),
    "could not activate tool: ",
    "outbox insert blocked",
  )
  let still_pending = expect_some(
    unwrap_ok(get_tool(home, pending_tool.id), "pending tool"),
    "pending tool",
  )
  assert_eq(still_pending.status, "pending")
  assert_eq(raw_grant_rows(db.handle, pending_tool.id).length(), 0)
  // 7) Tool revocation rolls back the status and the grant's revoked_at.
  expect_result_error(
    revoke_tool(home, active_tool.id, 180L),
    "could not revoke tool: ",
    "outbox insert blocked",
  )
  let still_active = expect_some(
    unwrap_ok(get_tool(home, active_tool.id), "active tool"),
    "active tool",
  )
  assert_eq(still_active.status, "active")
  expect_none(still_active.revoked_at, "active tool revoked_at after rollback")
  let grants = raw_grant_rows(db.handle, active_tool.id)
  assert_eq(grants.length(), 1)
  expect_none(grants[0].revoked_at, "grant revoked_at after rollback")
  // No mutation left an outbox row behind.
  let counts = unwrap_ok(outbox_counts(home), "counts after blocked inserts")
  assert_eq(counts.pending, baseline.pending)
  assert_eq(counts.failed, 0L)
  assert_eq(counts.done, 0L)
  raw_exec_ok(db.handle, "DROP TRIGGER block_outbox")
  // Once outbox inserts work again, the same mutation commits and enqueues.
  let _ = unwrap_ok(
    upsert_mcp_server(
      home,
      mcp_row("gamma", "https://gamma.example/mcp", None, true, 250L),
    ),
    "gamma after trigger drop",
  )
  assert_eq(
    unwrap_ok(outbox_counts(home), "counts after drop").pending,
    baseline.pending + 1L,
  )
}

///|
test "outbox: a failing second enqueue rolls back activation/revocation and the first row" {
  let home = make_home("outbox-rollback-second-enqueue")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  // Seed one pending tool and one active tool; activating the latter adds 2 baseline rows.
  let pending_tool = tool_row(
    "a",
    "hello",
    "1.0.0",
    "session",
    Some("s1"),
    100L,
  )
  unwrap_ok(
    insert_tool_proposal(
      home,
      pending_tool,
      tool_build_row("a", pending_tool, 100L),
    ),
    "seed pending tool",
  )
  let active_tool = tool_row(
    "b",
    "active",
    "1.0.0",
    "session",
    Some("s1"),
    110L,
  )
  unwrap_ok(
    insert_tool_proposal(
      home,
      active_tool,
      tool_build_row("b", active_tool, 110L),
    ),
    "seed active tool",
  )
  unwrap_ok(
    activate_tool(
      home,
      active_tool.id,
      grant_id("b"),
      "session",
      "alice",
      "person",
      "{}",
      120L,
    ),
    "activate seed tool",
  )
  let baseline = unwrap_ok(outbox_counts(home), "baseline counts")
  assert_eq(baseline.pending, 2L)
  assert_eq(baseline.failed, 0L)
  assert_eq(baseline.done, 0L)
  // A trigger that fails ONLY the second insert (`sync_tool_active`): the refresh row is
  // inserted first, so rollback must remove it together with the tool update and grant.
  raw_exec_ok(
    db.handle,
    "CREATE TRIGGER block_sync_outbox BEFORE INSERT ON outbox WHEN NEW.action = 'sync_tool_active' BEGIN SELECT RAISE(ABORT, 'sync_tool_active blocked'); END",
  )
  expect_result_error(
    activate_tool(
      home,
      pending_tool.id,
      grant_id("a"),
      "session",
      "alice",
      "person",
      "{}",
      150L,
    ),
    "could not activate tool: ",
    "sync_tool_active blocked",
  )
  let still_pending = expect_some(
    unwrap_ok(get_tool(home, pending_tool.id), "pending tool"),
    "pending tool",
  )
  assert_eq(still_pending.status, "pending")
  assert_eq(raw_grant_rows(db.handle, pending_tool.id).length(), 0)
  expect_result_error(
    revoke_tool(home, active_tool.id, 180L),
    "could not revoke tool: ",
    "sync_tool_active blocked",
  )
  let still_active = expect_some(
    unwrap_ok(get_tool(home, active_tool.id), "active tool"),
    "active tool",
  )
  assert_eq(still_active.status, "active")
  expect_none(
    still_active.revoked_at,
    "active tool revoked_at after second-enqueue rollback",
  )
  let grants = raw_grant_rows(db.handle, active_tool.id)
  assert_eq(grants.length(), 1)
  expect_none(
    grants[0].revoked_at,
    "grant revoked_at after second-enqueue rollback",
  )
  let after_sync_block = unwrap_ok(
    outbox_counts(home),
    "counts after sync block",
  )
  assert_eq(after_sync_block.pending, baseline.pending)
  assert_eq(after_sync_block.failed, 0L)
  assert_eq(after_sync_block.done, 0L)
  let open_after_sync_block = unwrap_ok(
    list_open_outbox(home, 10),
    "open after sync block",
  )
  assert_eq(open_after_sync_block.length(), 2)
  for row in open_after_sync_block {
    assert_eq(row.fact_id, active_tool.id)
    assert_eq(row.detail_json, "{\"reason\":\"activate_tool\"}")
  }
  raw_exec_ok(db.handle, "DROP TRIGGER block_sync_outbox")
  // A trigger that fails the FIRST insert (`refresh_mcp_catalogs`): the second insert is
  // never reached and both mutations roll back completely.
  raw_exec_ok(
    db.handle,
    "CREATE TRIGGER block_refresh_outbox BEFORE INSERT ON outbox WHEN NEW.action = 'refresh_mcp_catalogs' BEGIN SELECT RAISE(ABORT, 'refresh_mcp_catalogs blocked'); END",
  )
  expect_result_error(
    activate_tool(
      home,
      pending_tool.id,
      grant_id("a"),
      "session",
      "alice",
      "person",
      "{}",
      150L,
    ),
    "could not activate tool: ",
    "refresh_mcp_catalogs blocked",
  )
  let pending_again = expect_some(
    unwrap_ok(
      get_tool(home, pending_tool.id),
      "pending tool after refresh block",
    ),
    "pending tool",
  )
  assert_eq(pending_again.status, "pending")
  assert_eq(raw_grant_rows(db.handle, pending_tool.id).length(), 0)
  expect_result_error(
    revoke_tool(home, active_tool.id, 180L),
    "could not revoke tool: ",
    "refresh_mcp_catalogs blocked",
  )
  let active_again = expect_some(
    unwrap_ok(get_tool(home, active_tool.id), "active tool after refresh block"),
    "active tool",
  )
  assert_eq(active_again.status, "active")
  expect_none(
    active_again.revoked_at,
    "active tool revoked_at after refresh rollback",
  )
  let grants_again = raw_grant_rows(db.handle, active_tool.id)
  assert_eq(grants_again.length(), 1)
  expect_none(
    grants_again[0].revoked_at,
    "grant revoked_at after refresh rollback",
  )
  let after_refresh_block = unwrap_ok(
    outbox_counts(home),
    "counts after refresh block",
  )
  assert_eq(after_refresh_block.pending, baseline.pending)
  assert_eq(after_refresh_block.failed, 0L)
  assert_eq(after_refresh_block.done, 0L)
  let open_after_refresh_block = unwrap_ok(
    list_open_outbox(home, 10),
    "open after refresh block",
  )
  assert_eq(open_after_refresh_block.length(), 2)
  raw_exec_ok(db.handle, "DROP TRIGGER block_refresh_outbox")
  // With the blockers gone, the same mutations commit and enqueue both rows in order:
  // catalog first (lower id), tool-active second.
  unwrap_ok(
    activate_tool(
      home,
      pending_tool.id,
      grant_id("a"),
      "session",
      "alice",
      "person",
      "{}",
      150L,
    ),
    "activate after drop",
  )
  let open = unwrap_ok(list_open_outbox(home, 10), "open after activation")
  assert_eq(open.length(), 4)
  assert_eq(open[2].action, outbox_action_refresh_mcp_catalogs)
  assert_eq(open[3].action, outbox_action_sync_tool_active)
  check(
    open[2].id < open[3].id,
    "activation refresh row should have the lower id",
  )
  assert_eq(open[2].created_at, 150L)
  assert_eq(open[3].created_at, 150L)
  assert_eq(open[2].fact_id, pending_tool.id)
  assert_eq(open[3].fact_id, pending_tool.id)
  assert_eq(open[2].detail_json, "{\"reason\":\"activate_tool\"}")
  assert_eq(open[3].detail_json, "{\"reason\":\"activate_tool\"}")
  assert_eq(
    unwrap_ok(
      count_open_outbox_action(home, outbox_action_refresh_mcp_catalogs),
      "count open refresh after activation",
    ),
    2L,
  )
  assert_eq(
    unwrap_ok(
      count_open_outbox_action(home, outbox_action_sync_tool_active),
      "count open sync after activation",
    ),
    2L,
  )
  unwrap_ok(revoke_tool(home, active_tool.id, 180L), "revoke after drop")
  let open2 = unwrap_ok(list_open_outbox(home, 10), "open after revocation")
  assert_eq(open2.length(), 6)
  assert_eq(open2[4].action, outbox_action_refresh_mcp_catalogs)
  assert_eq(open2[5].action, outbox_action_sync_tool_active)
  check(
    open2[4].id < open2[5].id,
    "revocation refresh row should have the lower id",
  )
  assert_eq(open2[4].created_at, 180L)
  assert_eq(open2[5].created_at, 180L)
  assert_eq(open2[4].fact_id, active_tool.id)
  assert_eq(open2[5].fact_id, active_tool.id)
  assert_eq(open2[4].target, outbox_target_mcp_catalogs)
  assert_eq(open2[5].target, outbox_target_tool_active)
  assert_eq(open2[4].detail_json, "{\"reason\":\"revoke_tool\"}")
  assert_eq(open2[5].detail_json, "{\"reason\":\"revoke_tool\"}")
}

///|
test "outbox: a failed mutation leaves no outbox row" {
  let home = make_home("outbox-rollback-mutation-fail")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  // Argument/validation failures happen before any write or enqueue.
  expect_result_error(
    upsert_mcp_server(
      home,
      mcp_row("  ", "https://e.example/mcp", None, true, 100L),
    ),
    "could not save MCP server: ",
    "must not be empty",
  )
  expect_result_error(
    upsert_mcp_server(
      home,
      mcp_row("bad", "https://bad.example/mcp", Some("sec_missing"), true, 101L),
    ),
    "could not save MCP server: ",
    "FOREIGN KEY",
  )
  expect_none(unwrap_ok(get_mcp_server(home, "bad"), "bad"), "bad server")
  assert_eq(
    unwrap_ok(delete_mcp_server(home, "missing"), "delete missing"),
    false,
  )
  expect_result_error(
    set_mcp_server_allowlist(home, "missing", Some(["s1"])),
    "could not save the MCP server allowlist: ",
    "does not exist",
  )
  expect_result_error(
    save_toolhost(home, toolhost_row("other", "", "", "running", "", 102L)),
    "could not save the toolhost state: ",
    "mode must be",
  )
  expect_result_error(
    activate_tool(
      home,
      "tl_missing",
      grant_id("a"),
      "session",
      "alice",
      "person",
      "{}",
      103L,
    ),
    "could not activate tool: ",
    "does not exist",
  )
  expect_result_error(
    revoke_tool(home, "tl_missing", 104L),
    "could not revoke tool: ",
    "does not exist",
  )
  assert_eq(
    unwrap_ok(list_outbox(home, "all", 10), "after validation failures").length(),
    0,
  )
  // A mutation that fails inside its transaction enqueues nothing. Seed alpha (one row).
  let _ = unwrap_ok(
    upsert_mcp_server(
      home,
      mcp_row("alpha", "https://alpha.example/mcp", None, true, 110L),
    ),
    "seed alpha",
  )
  assert_eq(unwrap_ok(outbox_counts(home), "after seed").pending, 1L)
  // UPDATE blocked: the outbox insert (which comes later) is never reached.
  raw_exec_ok(
    db.handle,
    "CREATE TRIGGER block_mcp_update BEFORE UPDATE ON mcp_servers BEGIN SELECT RAISE(ABORT, 'server update blocked'); END",
  )
  expect_result_error(
    upsert_mcp_server(home, {
      ..mcp_row("alpha", "https://changed.example/mcp", None, true, 120L),
      tools_json: "[\"x\"]",
    }),
    "could not save MCP server: ",
    "server update blocked",
  )
  let stored = expect_some(
    unwrap_ok(get_mcp_server(home, "alpha"), "alpha"),
    "alpha",
  )
  assert_eq(stored.url, "https://alpha.example/mcp")
  assert_eq(
    unwrap_ok(list_outbox(home, "all", 10), "after blocked update").length(),
    1,
  )
  raw_exec_ok(db.handle, "DROP TRIGGER block_mcp_update")
  // DELETE blocked: same, no outbox row and the server remains.
  raw_exec_ok(
    db.handle,
    "CREATE TRIGGER block_mcp_delete BEFORE DELETE ON mcp_servers BEGIN SELECT RAISE(ABORT, 'server delete blocked'); END",
  )
  expect_result_error(
    delete_mcp_server(home, "alpha"),
    "could not delete MCP server: ",
    "server delete blocked",
  )
  let _ = expect_some(
    unwrap_ok(get_mcp_server(home, "alpha"), "alpha after blocked delete"),
    "alpha",
  )
  assert_eq(
    unwrap_ok(list_outbox(home, "all", 10), "after blocked delete").length(),
    1,
  )
  raw_exec_ok(db.handle, "DROP TRIGGER block_mcp_delete")
  // A grant insert that fails rolls the tool activation back and enqueues nothing.
  let tool = tool_row("c", "tool", "1.0.0", "session", Some("s1"), 130L)
  unwrap_ok(
    insert_tool_proposal(home, tool, tool_build_row("c", tool, 130L)),
    "propose tool",
  )
  expect_result_error(
    revoke_tool(home, tool.id, 140L),
    "could not revoke tool: ",
    "not active",
  )
  raw_exec_ok(
    db.handle,
    "CREATE TRIGGER block_grant_insert BEFORE INSERT ON capability_grants BEGIN SELECT RAISE(ABORT, 'grant insert blocked'); END",
  )
  expect_result_error(
    activate_tool(
      home,
      tool.id,
      grant_id("c"),
      "session",
      "alice",
      "person",
      "{}",
      150L,
    ),
    "could not activate tool: ",
    "grant insert blocked",
  )
  let pending_after = expect_some(
    unwrap_ok(get_tool(home, tool.id), "tool"),
    "tool",
  )
  assert_eq(pending_after.status, "pending")
  assert_eq(raw_grant_rows(db.handle, tool.id).length(), 0)
  raw_exec_ok(db.handle, "DROP TRIGGER block_grant_insert")
  let counts = unwrap_ok(outbox_counts(home), "final counts")
  assert_eq(counts.pending, 1L)
  assert_eq(counts.failed, 0L)
  assert_eq(counts.done, 0L)
}

///|
test "outbox: list filters, order, limits, open list, counts and count_open_outbox_action" {
  let home = make_home("outbox-list")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  // id 1 pending refresh; id 2 failed refresh; id 3 pending other; id 4 done refresh;
  // id 5 failed refresh.
  insert_outbox_raw(
    db, 1L, 100L, "mcp_server", "a", "refresh_mcp_catalogs", "mcp/catalogs", 0L,
    "pending", "", "{\"reason\":\"upsert_mcp_server\"}",
  )
  insert_outbox_raw(
    db, 2L, 101L, "mcp_server", "b", "refresh_mcp_catalogs", "mcp/catalogs", 2L,
    "failed", "boom", "{\"reason\":\"upsert_mcp_server\"}",
  )
  insert_outbox_raw(
    db, 3L, 102L, "tool", "tl_c", "other_action", "other/target", 0L, "pending",
    "", "{\"reason\":\"test\"}",
  )
  insert_outbox_raw(
    db, 4L, 103L, "toolhost", "singleton", "refresh_mcp_catalogs", "mcp/catalogs",
    1L, "done", "", "{\"reason\":\"save_toolhost\"}",
  )
  insert_outbox_raw(
    db, 5L, 104L, "tool", "tl_e", "refresh_mcp_catalogs", "mcp/catalogs", 1L, "failed",
    "later boom", "{\"reason\":\"revoke_tool\"}",
  )
  // Newest first (id DESC) for every filter.
  expect_outbox_ids(
    unwrap_ok(list_outbox(home, "all", 10), "all"),
    [5L, 4L, 3L, 2L, 1L],
    "all",
  )
  expect_outbox_ids(
    unwrap_ok(list_outbox(home, "open", 10), "open"),
    [5L, 3L, 2L, 1L],
    "open",
  )
  expect_outbox_ids(
    unwrap_ok(list_outbox(home, "pending", 10), "pending"),
    [3L, 1L],
    "pending",
  )
  expect_outbox_ids(
    unwrap_ok(list_outbox(home, "failed", 10), "failed"),
    [5L, 2L],
    "failed",
  )
  expect_outbox_ids(
    unwrap_ok(list_outbox(home, "done", 10), "done"),
    [4L],
    "done",
  )
  // Limits bound the result after ordering.
  expect_outbox_ids(
    unwrap_ok(list_outbox(home, "all", 2), "all limit 2"),
    [5L, 4L],
    "all limit 2",
  )
  expect_outbox_ids(
    unwrap_ok(list_outbox(home, "open", 1), "open limit 1"),
    [5L],
    "open limit 1",
  )
  // The open list is oldest-first (id ASC) and contains pending + failed only.
  expect_outbox_ids(
    unwrap_ok(list_open_outbox(home, 10), "open list"),
    [1L, 2L, 3L, 5L],
    "open list",
  )
  expect_outbox_ids(
    unwrap_ok(list_open_outbox(home, 2), "open list limit 2"),
    [1L, 2L],
    "open list limit 2",
  )
  expect_outbox_ids(
    unwrap_ok(list_outbox(home, "done", 10), "done again"),
    [4L],
    "done again",
  )
  // Row mapping carries every column.
  let all = unwrap_ok(list_outbox(home, "all", 10), "all mapping")
  let two = outbox_row_by_id(all, 2L)
  assert_eq(two.created_at, 101L)
  assert_eq(two.fact_kind, "mcp_server")
  assert_eq(two.fact_id, "b")
  assert_eq(two.action, "refresh_mcp_catalogs")
  assert_eq(two.target, "mcp/catalogs")
  assert_eq(two.attempts, 2L)
  assert_eq(two.status, "failed")
  assert_eq(two.last_error, "boom")
  assert_eq(two.detail_json, "{\"reason\":\"upsert_mcp_server\"}")
  // Counts partition the table.
  let counts = unwrap_ok(outbox_counts(home), "counts")
  assert_eq(counts.pending, 2L)
  assert_eq(counts.failed, 2L)
  assert_eq(counts.done, 1L)
  // count_open_outbox_action counts pending + failed rows for exactly that action.
  assert_eq(
    unwrap_ok(
      count_open_outbox_action(home, outbox_action_refresh_mcp_catalogs),
      "count refresh open",
    ),
    3L,
  )
  assert_eq(
    unwrap_ok(
      count_open_outbox_action(home, "other_action"),
      "count other open",
    ),
    1L,
  )
  assert_eq(
    unwrap_ok(count_open_outbox_action(home, "missing_action"), "count missing"),
    0L,
  )
  // Invalid status/limit are refused with the operation prefix.
  expect_result_error(
    list_outbox(home, "queued", 10),
    "could not read outbox: ",
    "status must be",
  )
  expect_result_error(
    list_outbox(home, "all", 0),
    "could not read outbox: ",
    "limit must be positive",
  )
  expect_result_error(
    list_outbox(home, "all", -3),
    "could not read outbox: ",
    "limit must be positive",
  )
  expect_result_error(
    list_open_outbox(home, 0),
    "could not read outbox: ",
    "limit must be positive",
  )
}

///|
test "outbox: mark by open action updates non-done rows, increments attempts and clears last_error on done" {
  let home = make_home("outbox-mark-open")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  insert_outbox_raw(
    db, 1L, 100L, "mcp_server", "a", "refresh_mcp_catalogs", "mcp/catalogs", 0L,
    "pending", "", "{\"reason\":\"upsert_mcp_server\"}",
  )
  insert_outbox_raw(
    db, 2L, 101L, "mcp_server", "b", "refresh_mcp_catalogs", "mcp/catalogs", 2L,
    "failed", "old boom", "{\"reason\":\"upsert_mcp_server\"}",
  )
  insert_outbox_raw(
    db, 3L, 102L, "tool", "tl_c", "other_action", "other/target", 0L, "pending",
    "", "{\"reason\":\"test\"}",
  )
  insert_outbox_raw(
    db, 4L, 103L, "toolhost", "singleton", "refresh_mcp_catalogs", "mcp/catalogs",
    1L, "done", "stale done error", "{\"reason\":\"save_toolhost\"}",
  )
  insert_outbox_raw(
    db, 5L, 104L, "tool", "tl_e", "refresh_mcp_catalogs", "mcp/catalogs", 1L, "failed",
    "boom", "{\"reason\":\"revoke_tool\"}",
  )
  // Failed mark applies to every non-done row of the action (pending and failed alike),
  // increments attempts and stores the bounded error.
  let long_error = "e".repeat(1500)
  assert_eq(
    unwrap_ok(
      mark_open_outbox_failed(
        home, outbox_action_refresh_mcp_catalogs, long_error,
      ),
      "mark open failed",
    ),
    3,
  )
  let rows = unwrap_ok(list_outbox(home, "all", 10), "after failed mark")
  let one = outbox_row_by_id(rows, 1L)
  assert_eq(one.status, "failed")
  assert_eq(one.attempts, 1L)
  assert_eq(one.last_error.length(), 1000)
  assert_eq(one.last_error, "e".repeat(1000))
  let two = outbox_row_by_id(rows, 2L)
  assert_eq(two.status, "failed")
  assert_eq(two.attempts, 3L)
  assert_eq(two.last_error.length(), 1000)
  let five = outbox_row_by_id(rows, 5L)
  assert_eq(five.status, "failed")
  assert_eq(five.attempts, 2L)
  assert_eq(five.last_error.length(), 1000)
  // Other action and already-done rows are untouched.
  let three = outbox_row_by_id(rows, 3L)
  assert_eq(three.status, "pending")
  assert_eq(three.attempts, 0L)
  assert_eq(three.last_error, "")
  let four = outbox_row_by_id(rows, 4L)
  assert_eq(four.status, "done")
  assert_eq(four.attempts, 1L)
  assert_eq(four.last_error, "stale done error")
  // Open count is still 3 (failed rows stay open).
  assert_eq(
    unwrap_ok(
      count_open_outbox_action(home, outbox_action_refresh_mcp_catalogs),
      "count after failed",
    ),
    3L,
  )
  // A second failed mark touches the same non-done rows again and refreshes last_error.
  assert_eq(
    unwrap_ok(
      mark_open_outbox_failed(
        home, outbox_action_refresh_mcp_catalogs, "second failure",
      ),
      "mark open failed again",
    ),
    3,
  )
  let rows2 = unwrap_ok(
    list_outbox(home, "all", 10),
    "after second failed mark",
  )
  let one2 = outbox_row_by_id(rows2, 1L)
  assert_eq(one2.attempts, 2L)
  assert_eq(one2.last_error, "second failure")
  assert_eq(outbox_row_by_id(rows2, 2L).attempts, 4L)
  assert_eq(outbox_row_by_id(rows2, 5L).attempts, 3L)
  // Done mark applies to the three non-done rows: attempts increment, last_error clears.
  assert_eq(
    unwrap_ok(
      mark_open_outbox_done(home, outbox_action_refresh_mcp_catalogs),
      "mark open done",
    ),
    3,
  )
  let rows3 = unwrap_ok(list_outbox(home, "all", 10), "after done mark")
  for id in [1L, 2L, 5L] {
    let row = outbox_row_by_id(rows3, id)
    assert_eq(row.status, "done")
    assert_eq(row.last_error, "")
  }
  assert_eq(outbox_row_by_id(rows3, 1L).attempts, 3L)
  assert_eq(outbox_row_by_id(rows3, 2L).attempts, 5L)
  assert_eq(outbox_row_by_id(rows3, 5L).attempts, 4L)
  // Other action and the older done row are still untouched.
  let three3 = outbox_row_by_id(rows3, 3L)
  assert_eq(three3.status, "pending")
  assert_eq(three3.attempts, 0L)
  let four3 = outbox_row_by_id(rows3, 4L)
  assert_eq(four3.status, "done")
  assert_eq(four3.attempts, 1L)
  assert_eq(four3.last_error, "stale done error")
  let counts = unwrap_ok(outbox_counts(home), "counts after done")
  assert_eq(counts.pending, 1L)
  assert_eq(counts.failed, 0L)
  assert_eq(counts.done, 4L)
  // Nothing open for the action now: both marks return 0 and change nothing.
  assert_eq(
    unwrap_ok(
      mark_open_outbox_done(home, outbox_action_refresh_mcp_catalogs),
      "done when none open",
    ),
    0,
  )
  assert_eq(
    unwrap_ok(
      mark_open_outbox_failed(home, outbox_action_refresh_mcp_catalogs, "noop"),
      "failed when none open",
    ),
    0,
  )
  let rows4 = unwrap_ok(list_outbox(home, "all", 10), "after no-op marks")
  assert_eq(outbox_row_by_id(rows4, 1L).attempts, 3L)
  assert_eq(outbox_row_by_id(rows4, 1L).last_error, "")
  // The action filter scopes independently: marking "other_action" touches only its row.
  assert_eq(
    unwrap_ok(mark_open_outbox_done(home, "other_action"), "mark other done"),
    1,
  )
  let rows5 = unwrap_ok(list_outbox(home, "all", 10), "after other action done")
  let three5 = outbox_row_by_id(rows5, 3L)
  assert_eq(three5.status, "done")
  assert_eq(three5.attempts, 1L)
  assert_eq(three5.last_error, "")
  assert_eq(
    unwrap_ok(
      mark_open_outbox_failed(home, "other_action", "noop"),
      "mark other failed",
    ),
    0,
  )
  let counts5 = unwrap_ok(outbox_counts(home), "counts after other action")
  assert_eq(counts5.pending, 0L)
  assert_eq(counts5.failed, 0L)
  assert_eq(counts5.done, 5L)
}

///|
test "outbox: mark by ids targets only listed non-done rows and empty ids return 0" {
  let home = make_home("outbox-mark-ids")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  insert_outbox_raw(
    db, 1L, 100L, "mcp_server", "a", "refresh_mcp_catalogs", "mcp/catalogs", 0L,
    "pending", "", "{\"reason\":\"upsert_mcp_server\"}",
  )
  insert_outbox_raw(
    db, 2L, 101L, "mcp_server", "b", "refresh_mcp_catalogs", "mcp/catalogs", 1L,
    "failed", "old", "{\"reason\":\"upsert_mcp_server\"}",
  )
  insert_outbox_raw(
    db, 3L, 102L, "tool", "tl_c", "refresh_mcp_catalogs", "mcp/catalogs", 2L, "done",
    "old done", "{\"reason\":\"activate_tool\"}",
  )
  insert_outbox_raw(
    db, 4L, 103L, "tool", "tl_d", "other_action", "other/target", 0L, "pending",
    "", "{\"reason\":\"test\"}",
  )
  insert_outbox_raw(
    db, 5L, 104L, "tool", "tl_e", "other_action", "other/target", 0L, "failed", "x",
    "{\"reason\":\"test\"}",
  )
  // Empty id lists return 0 before touching the DB (the home does not exist).
  let missing_home = "/tmp/limes-db-outbox-no-such-home-" +
    @env.now().to_string()
  assert_eq(unwrap_ok(mark_outbox_done(missing_home, []), "empty done mark"), 0)
  assert_eq(
    unwrap_ok(mark_outbox_failed(missing_home, [], "noop"), "empty failed mark"),
    0,
  )
  // By ids: pending and failed rows are marked; done and unknown ids are ignored.
  assert_eq(
    unwrap_ok(
      mark_outbox_failed(home, [1L, 2L, 3L, 4L, 99L], "by id failure"),
      "mark failed by ids",
    ),
    3,
  )
  let rows = unwrap_ok(list_outbox(home, "all", 10), "after failed by ids")
  let one = outbox_row_by_id(rows, 1L)
  assert_eq(one.status, "failed")
  assert_eq(one.attempts, 1L)
  assert_eq(one.last_error, "by id failure")
  let two = outbox_row_by_id(rows, 2L)
  assert_eq(two.status, "failed")
  assert_eq(two.attempts, 2L)
  assert_eq(two.last_error, "by id failure")
  let three = outbox_row_by_id(rows, 3L)
  assert_eq(three.status, "done")
  assert_eq(three.attempts, 2L)
  assert_eq(three.last_error, "old done")
  let four = outbox_row_by_id(rows, 4L)
  assert_eq(four.status, "failed")
  assert_eq(four.attempts, 1L)
  assert_eq(four.last_error, "by id failure")
  // Id 5 (not listed) is untouched.
  let five = outbox_row_by_id(rows, 5L)
  assert_eq(five.status, "failed")
  assert_eq(five.attempts, 0L)
  assert_eq(five.last_error, "x")
  // By ids done: only non-done listed rows update; a duplicate id counts once.
  assert_eq(
    unwrap_ok(mark_outbox_done(home, [1L, 2L, 2L, 3L, 4L]), "mark done by ids"),
    3,
  )
  let rows2 = unwrap_ok(list_outbox(home, "all", 10), "after done by ids")
  let one2 = outbox_row_by_id(rows2, 1L)
  assert_eq(one2.status, "done")
  assert_eq(one2.attempts, 2L)
  assert_eq(one2.last_error, "")
  let two2 = outbox_row_by_id(rows2, 2L)
  assert_eq(two2.status, "done")
  assert_eq(two2.attempts, 3L)
  assert_eq(two2.last_error, "")
  let three2 = outbox_row_by_id(rows2, 3L)
  assert_eq(three2.status, "done")
  assert_eq(three2.attempts, 2L)
  assert_eq(three2.last_error, "old done")
  let four2 = outbox_row_by_id(rows2, 4L)
  assert_eq(four2.status, "done")
  assert_eq(four2.attempts, 2L)
  assert_eq(four2.last_error, "")
  let five2 = outbox_row_by_id(rows2, 5L)
  assert_eq(five2.status, "failed")
  assert_eq(five2.attempts, 0L)
  assert_eq(five2.last_error, "x")
  let counts = unwrap_ok(outbox_counts(home), "counts after id marks")
  assert_eq(counts.pending, 0L)
  assert_eq(counts.failed, 1L)
  assert_eq(counts.done, 4L)
  // Already-done ids and unknown ids change nothing.
  assert_eq(unwrap_ok(mark_outbox_done(home, [1L, 3L]), "done on done"), 0)
  assert_eq(
    unwrap_ok(
      mark_outbox_failed(home, [1L, 3L, 404L], "noop"),
      "failed on done",
    ),
    0,
  )
  let rows3 = unwrap_ok(list_outbox(home, "all", 10), "after no-op id marks")
  assert_eq(outbox_row_by_id(rows3, 1L).attempts, 2L)
  assert_eq(outbox_row_by_id(rows3, 1L).last_error, "")
  assert_eq(outbox_row_by_id(rows3, 3L).attempts, 2L)
  assert_eq(outbox_row_by_id(rows3, 3L).last_error, "old done")
  // A failed id mark then done clears its error and increments attempts again.
  assert_eq(
    unwrap_ok(mark_outbox_failed(home, [5L], "retry failed"), "failed id 5"),
    1,
  )
  assert_eq(unwrap_ok(mark_outbox_done(home, [5L]), "done id 5"), 1)
  let five_after = outbox_row_by_id(
    unwrap_ok(list_outbox(home, "all", 10), "after 5"),
    5L,
  )
  assert_eq(five_after.status, "done")
  assert_eq(five_after.attempts, 2L)
  assert_eq(five_after.last_error, "")
}
