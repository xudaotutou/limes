///|
/// Whitebox tests for the repository outbox API (ADR 0037 Phase 4): domain-record mapping
/// over enqueued rows, the explicit-boundary open-action count, list/filter/limit semantics,
/// counts and done/failed marking by open action and by id. Rows are seeded through real
/// `@db` registry mutations so the enqueue contract is exercised end to end.

///|
fn repo_temp_path(tag : String) -> String {
  let base = "/tmp/limes-repo-outbox-" + tag + "-" + @env.now().to_string()
  let mut path = base
  let mut suffix = 0
  while @fs.path_exists(path) {
    suffix += 1
    path = base + "-" + suffix.to_string()
  }
  path
}

///|
fn repo_remove_tree(path : String) -> Unit {
  let kind = @fs.kind(path, follow_symlink=false) catch { _ => @fs.Unknown }
  match kind {
    @fs.Directory => {
      let names : Array[String] = @fs.read_dir(path).to_owned() catch {
        _ => []
      }
      for name in names {
        repo_remove_tree(path + "/" + name)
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
fn[T] repo_ok(result : Result[T, String], what : String) -> T raise {
  match result {
    Ok(value) => value
    Err(error) => fail(what + ": " + error)
  }
}

///|
fn repo_expect_err(
  result : Result[Array[OutboxEntry], String],
  needle : String,
) -> Unit raise {
  match result {
    Ok(_) => fail("expected an error containing [" + needle + "], got Ok")
    Err(error) =>
      if !error.contains(needle) {
        fail("expected [" + needle + "] in error: " + error)
      }
  }
}

///|
fn repo_mcp_row(name : String, url : String, ts : Int64) -> @db.McpServerRow {
  {
    name,
    url,
    auth_header: "authorization",
    credential_ref: None,
    tools_json: "[]",
    artifact_json: None,
    enabled: true,
    created_at: ts,
    updated_at: ts,
  }
}

///|
fn repo_toolhost_row(status : String, ts : Int64) -> @db.ToolhostRow {
  {
    mode: "managed",
    url: "http://limes-toolhost:19876",
    image: "limes-toolhost:dev",
    status,
    detail: "",
    updated_at: ts,
  }
}

///|
fn repo_entry_ids(rows : Array[OutboxEntry]) -> Array[Int64] {
  let ids : Array[Int64] = []
  for row in rows {
    ids.push(row.id)
  }
  ids
}

///|
fn repo_expect_ids(
  rows : Array[OutboxEntry],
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
fn repo_entry_by_id(rows : Array[OutboxEntry], id : Int64) -> OutboxEntry raise {
  for row in rows {
    if row.id == id {
      return row
    }
  }
  fail("outbox entry " + id.to_string() + " missing")
}

///|
fn repo_tool_row(
  hex_digit : String,
  name : String,
  created_at : Int64,
) -> @db.ToolRow {
  {
    id: "tl_" + hex_digit.repeat(24),
    name,
    version: "1.0.0",
    description: "does " + name,
    manifest_json: "{\"name\":\"" + name + "\",\"version\":\"1.0.0\"}",
    manifest_sha256: "a".repeat(64),
    wasm_sha256: "b".repeat(64),
    entry: name + ".wasm",
    requested_permissions: "{}",
    status: "pending",
    scope: "session",
    session_id: Some("s1"),
    created_by: "session:s1",
    created_at,
    activated_at: None,
    revoked_at: None,
  }
}

///|
fn repo_tool_build_row(
  hex_digit : String,
  tool : @db.ToolRow,
  created_at : Int64,
) -> @db.ToolBuildRow {
  {
    id: "tb_" + hex_digit.repeat(24),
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
fn repo_grant_id(hex_digit : String) -> String {
  "tg_" + hex_digit.repeat(24)
}

///|
test "repo outbox: exposes the agreed constants and maps/filters/counts enqueued rows" {
  let home = repo_temp_path("mapping")
  defer repo_remove_tree(home)
  assert_eq(outbox_action_refresh_mcp_catalogs, "refresh_mcp_catalogs")
  assert_eq(outbox_target_mcp_catalogs, "mcp/catalogs")
  assert_eq(outbox_action_sync_tool_active, "sync_tool_active")
  assert_eq(outbox_target_tool_active, "tools/active")
  // Two MCP server writes and one toolhost save enqueue three pending rows.
  let _ = repo_ok(
    @db.upsert_mcp_server(
      home,
      repo_mcp_row("alpha", "https://alpha.example/mcp", 100L),
    ),
    "create alpha",
  )
  let _ = repo_ok(
    @db.upsert_mcp_server(
      home,
      repo_mcp_row("beta", "https://beta.example/mcp", 110L),
    ),
    "create beta",
  )
  let _ = repo_ok(
    @db.save_toolhost(home, repo_toolhost_row("running", 120L)),
    "save toolhost",
  )
  let open = repo_ok(list_open_outbox(home, 10), "open list")
  assert_eq(open.length(), 3)
  // Oldest-first on the open list.
  let first = open[0]
  assert_eq(first.created_at, 100L)
  assert_eq(first.fact_kind, "mcp_server")
  assert_eq(first.fact_id, "alpha")
  assert_eq(first.action, outbox_action_refresh_mcp_catalogs)
  assert_eq(first.target, outbox_target_mcp_catalogs)
  assert_eq(first.attempts, 0L)
  assert_eq(first.status, "pending")
  assert_eq(first.last_error, "")
  assert_eq(first.detail_json, "{\"reason\":\"upsert_mcp_server\"}")
  assert_eq(open[1].fact_id, "beta")
  assert_eq(open[2].fact_kind, "toolhost")
  assert_eq(open[2].fact_id, "singleton")
  assert_eq(open[2].created_at, 120L)
  assert_eq(open[2].detail_json, "{\"reason\":\"save_toolhost\"}")
  // Newest-first on the general list, with status/limit handling.
  let all = repo_ok(list_outbox(home, "all", 10), "all")
  assert_eq(all.length(), 3)
  assert_eq(all[0].fact_kind, "toolhost")
  assert_eq(all[2].fact_id, "alpha")
  repo_expect_ids(all, [3L, 2L, 1L], "all newest-first")
  repo_expect_ids(
    repo_ok(list_outbox(home, "pending", 10), "pending"),
    [3L, 2L, 1L],
    "pending",
  )
  assert_eq(repo_ok(list_outbox(home, "all", 2), "limit 2").length(), 2)
  assert_eq(repo_ok(list_outbox(home, "failed", 10), "failed").length(), 0)
  assert_eq(repo_ok(list_outbox(home, "done", 10), "done").length(), 0)
  assert_eq(repo_ok(list_open_outbox(home, 2), "open limit 2").length(), 2)
  // Counts and the explicit-boundary open-action count.
  let counts = repo_ok(outbox_counts(home), "counts")
  assert_eq(counts.pending, 3L)
  assert_eq(counts.failed, 0L)
  assert_eq(counts.done, 0L)
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_refresh_mcp_catalogs),
      "count open action",
    ),
    3L,
  )
  assert_eq(
    repo_ok(count_open_outbox_action(home, "no_such_action"), "count missing"),
    0L,
  )
  // Explicit boundary: mark the open refresh rows failed, then done.
  assert_eq(
    repo_ok(
      mark_open_outbox_failed(
        home, outbox_action_refresh_mcp_catalogs, "catalog write failed",
      ),
      "mark open failed",
    ),
    3,
  )
  let failed = repo_ok(list_outbox(home, "failed", 10), "failed after mark")
  assert_eq(failed.length(), 3)
  for row in failed {
    assert_eq(row.status, "failed")
    assert_eq(row.attempts, 1L)
    assert_eq(row.last_error, "catalog write failed")
  }
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_refresh_mcp_catalogs),
      "count open after failed",
    ),
    3L,
  )
  let counts_failed = repo_ok(outbox_counts(home), "counts failed")
  assert_eq(counts_failed.pending, 0L)
  assert_eq(counts_failed.failed, 3L)
  assert_eq(counts_failed.done, 0L)
  assert_eq(
    repo_ok(list_outbox(home, "pending", 10), "pending after failed").length(),
    0,
  )
  assert_eq(
    repo_ok(list_open_outbox(home, 10), "open after failed").length(),
    3,
  )
  assert_eq(
    repo_ok(
      mark_open_outbox_done(home, outbox_action_refresh_mcp_catalogs),
      "mark open done",
    ),
    3,
  )
  let done = repo_ok(list_outbox(home, "done", 10), "done after mark")
  assert_eq(done.length(), 3)
  for row in done {
    assert_eq(row.status, "done")
    assert_eq(row.attempts, 2L)
    assert_eq(row.last_error, "")
  }
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_refresh_mcp_catalogs),
      "count open after done",
    ),
    0L,
  )
  assert_eq(repo_ok(list_open_outbox(home, 10), "open after done").length(), 0)
  let counts_done = repo_ok(outbox_counts(home), "counts done")
  assert_eq(counts_done.pending, 0L)
  assert_eq(counts_done.failed, 0L)
  assert_eq(counts_done.done, 3L)
  // No open rows left: both open marks are no-ops.
  assert_eq(
    repo_ok(
      mark_open_outbox_done(home, outbox_action_refresh_mcp_catalogs),
      "done when none open",
    ),
    0,
  )
  assert_eq(
    repo_ok(
      mark_open_outbox_failed(home, outbox_action_refresh_mcp_catalogs, "noop"),
      "failed when none open",
    ),
    0,
  )
  // Adapter validation errors surface unchanged through the repository.
  repo_expect_err(list_outbox(home, "queued", 10), "status must be")
  repo_expect_err(list_outbox(home, "all", 0), "limit must be positive")
  repo_expect_err(list_outbox(home, "all", -1), "limit must be positive")
  match list_open_outbox(home, 0) {
    Ok(_) => fail("list_open_outbox should reject a non-positive limit")
    Err(error) =>
      if !error.contains("limit must be positive") {
        fail("expected limit error, got: " + error)
      }
  }
}

///|
test "repo outbox: marks by id affect only listed non-done rows and empty ids return 0" {
  let home = repo_temp_path("mark-ids")
  defer repo_remove_tree(home)
  let _ = repo_ok(
    @db.upsert_mcp_server(
      home,
      repo_mcp_row("alpha", "https://alpha.example/mcp", 100L),
    ),
    "create alpha",
  )
  let _ = repo_ok(
    @db.upsert_mcp_server(
      home,
      repo_mcp_row("beta", "https://beta.example/mcp", 110L),
    ),
    "create beta",
  )
  let _ = repo_ok(
    @db.save_toolhost(home, repo_toolhost_row("running", 120L)),
    "save toolhost",
  )
  let open = repo_ok(list_open_outbox(home, 10), "open")
  assert_eq(open.length(), 3)
  let alpha_id = open[0].id
  let beta_id = open[1].id
  let toolhost_id = open[2].id
  // Empty id arrays return 0 without touching the DB.
  let missing_home = "/tmp/limes-repo-outbox-no-such-home-" +
    @env.now().to_string()
  assert_eq(repo_ok(mark_outbox_done(missing_home, []), "empty done"), 0)
  assert_eq(
    repo_ok(mark_outbox_failed(missing_home, [], "noop"), "empty failed"),
    0,
  )
  // Mark alpha and the toolhost row failed by id; beta stays pending.
  assert_eq(
    repo_ok(
      mark_outbox_failed(home, [alpha_id, toolhost_id], "partial failure"),
      "mark by id failed",
    ),
    2,
  )
  let rows = repo_ok(list_outbox(home, "all", 10), "after failed by id")
  let alpha = repo_entry_by_id(rows, alpha_id)
  assert_eq(alpha.status, "failed")
  assert_eq(alpha.attempts, 1L)
  assert_eq(alpha.last_error, "partial failure")
  let toolhost = repo_entry_by_id(rows, toolhost_id)
  assert_eq(toolhost.status, "failed")
  assert_eq(toolhost.attempts, 1L)
  assert_eq(toolhost.last_error, "partial failure")
  let beta = repo_entry_by_id(rows, beta_id)
  assert_eq(beta.status, "pending")
  assert_eq(beta.attempts, 0L)
  assert_eq(beta.last_error, "")
  // Mark alpha, beta and a duplicate of beta done: two rows marked, duplicate ignored once.
  assert_eq(
    repo_ok(
      mark_outbox_done(home, [alpha_id, beta_id, beta_id]),
      "mark by id done",
    ),
    2,
  )
  let rows2 = repo_ok(list_outbox(home, "all", 10), "after done by id")
  let alpha2 = repo_entry_by_id(rows2, alpha_id)
  assert_eq(alpha2.status, "done")
  assert_eq(alpha2.attempts, 2L)
  assert_eq(alpha2.last_error, "")
  let beta2 = repo_entry_by_id(rows2, beta_id)
  assert_eq(beta2.status, "done")
  assert_eq(beta2.attempts, 1L)
  assert_eq(beta2.last_error, "")
  let toolhost2 = repo_entry_by_id(rows2, toolhost_id)
  assert_eq(toolhost2.status, "failed")
  assert_eq(toolhost2.attempts, 1L)
  assert_eq(toolhost2.last_error, "partial failure")
  // Done ids are not re-marked and unknown ids are ignored.
  assert_eq(
    repo_ok(mark_outbox_done(home, [alpha_id, beta_id]), "done on done"),
    0,
  )
  assert_eq(
    repo_ok(
      mark_outbox_failed(home, [alpha_id, 999L], "noop"),
      "failed on done/missing",
    ),
    0,
  )
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_refresh_mcp_catalogs),
      "count open",
    ),
    1L,
  )
  // The failed row can be re-marked; last_error is bounded at 1000 code units.
  let long_error = "x".repeat(1500)
  assert_eq(
    repo_ok(
      mark_outbox_failed(home, [toolhost_id], long_error),
      "bounded failure",
    ),
    1,
  )
  let rows3 = repo_ok(list_outbox(home, "all", 10), "after bounded failure")
  let toolhost3 = repo_entry_by_id(rows3, toolhost_id)
  assert_eq(toolhost3.status, "failed")
  assert_eq(toolhost3.attempts, 2L)
  assert_eq(toolhost3.last_error.length(), 1000)
  assert_eq(toolhost3.last_error, "x".repeat(1000))
  let counts = repo_ok(outbox_counts(home), "counts")
  assert_eq(counts.pending, 0L)
  assert_eq(counts.failed, 1L)
  assert_eq(counts.done, 2L)
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_refresh_mcp_catalogs),
      "count open final",
    ),
    1L,
  )
  // No duplicate ids are returned in any list.
  let ids = repo_entry_ids(repo_ok(list_outbox(home, "all", 10), "all final"))
  assert_eq(ids.length(), 3)
  assert_eq(
    repo_ok(list_outbox(home, "failed", 10), "failed final").length(),
    1,
  )
  assert_eq(repo_ok(list_outbox(home, "done", 10), "done final").length(), 2)
  assert_eq(repo_ok(list_open_outbox(home, 10), "open final").length(), 1)
}

///|
test "repo outbox: tool activate and revoke enqueue two rows and per-action marks stay independent" {
  let home = repo_temp_path("tool-two-rows")
  defer repo_remove_tree(home)
  assert_eq(outbox_action_sync_tool_active, "sync_tool_active")
  assert_eq(outbox_target_tool_active, "tools/active")
  let tool = repo_tool_row("a", "hello", 100L)
  let _ = repo_ok(
    @db.insert_tool_proposal(home, tool, repo_tool_build_row("a", tool, 100L)),
    "propose tool",
  )
  // Proposing derives nothing: no outbox row yet.
  assert_eq(
    repo_ok(list_open_outbox(home, 10), "open after propose").length(),
    0,
  )
  // Activation enqueues two rows in one transaction: catalog first (id 1), tool-active second
  // (id 2), both fact tool/<id>, created_at = ts, reason activate_tool, pending, attempts 0.
  let _ = repo_ok(
    @db.activate_tool(
      home,
      tool.id,
      repo_grant_id("a"),
      "session",
      "alice",
      "person",
      "{}",
      150L,
    ),
    "activate tool",
  )
  let open = repo_ok(list_open_outbox(home, 10), "open after activate")
  assert_eq(open.length(), 2)
  repo_expect_ids(open, [1L, 2L], "activation rows oldest-first")
  let refresh = open[0]
  assert_eq(refresh.created_at, 150L)
  assert_eq(refresh.fact_kind, "tool")
  assert_eq(refresh.fact_id, tool.id)
  assert_eq(refresh.action, "refresh_mcp_catalogs")
  assert_eq(refresh.action, outbox_action_refresh_mcp_catalogs)
  assert_eq(refresh.target, "mcp/catalogs")
  assert_eq(refresh.target, outbox_target_mcp_catalogs)
  assert_eq(refresh.attempts, 0L)
  assert_eq(refresh.status, "pending")
  assert_eq(refresh.last_error, "")
  assert_eq(refresh.detail_json, "{\"reason\":\"activate_tool\"}")
  let sync = open[1]
  assert_eq(sync.created_at, 150L)
  assert_eq(sync.fact_kind, "tool")
  assert_eq(sync.fact_id, tool.id)
  assert_eq(sync.action, "sync_tool_active")
  assert_eq(sync.action, outbox_action_sync_tool_active)
  assert_eq(sync.target, "tools/active")
  assert_eq(sync.target, outbox_target_tool_active)
  assert_eq(sync.attempts, 0L)
  assert_eq(sync.status, "pending")
  assert_eq(sync.last_error, "")
  assert_eq(sync.detail_json, "{\"reason\":\"activate_tool\"}")
  // Open counts are separate per action.
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_refresh_mcp_catalogs),
      "count refresh after activate",
    ),
    1L,
  )
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_sync_tool_active),
      "count sync after activate",
    ),
    1L,
  )
  let counts_after_activate = repo_ok(
    outbox_counts(home),
    "counts after activate",
  )
  assert_eq(counts_after_activate.pending, 2L)
  assert_eq(counts_after_activate.failed, 0L)
  assert_eq(counts_after_activate.done, 0L)
  // Failing the catalog action touches only the catalog row; the tool-active row stays open.
  assert_eq(
    repo_ok(
      mark_open_outbox_failed(
        home, outbox_action_refresh_mcp_catalogs, "catalog write failed",
      ),
      "mark refresh failed",
    ),
    1,
  )
  let after_refresh_failed = repo_ok(
    list_outbox(home, "all", 10),
    "after refresh failed",
  )
  let refresh_failed = repo_entry_by_id(after_refresh_failed, 1L)
  assert_eq(refresh_failed.status, "failed")
  assert_eq(refresh_failed.attempts, 1L)
  assert_eq(refresh_failed.last_error, "catalog write failed")
  let sync_pending = repo_entry_by_id(after_refresh_failed, 2L)
  assert_eq(sync_pending.status, "pending")
  assert_eq(sync_pending.attempts, 0L)
  assert_eq(sync_pending.last_error, "")
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_refresh_mcp_catalogs),
      "refresh open after failed",
    ),
    1L,
  )
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_sync_tool_active),
      "sync open after refresh failed",
    ),
    1L,
  )
  // Marking the catalog action done leaves the tool-active row open and untouched.
  assert_eq(
    repo_ok(
      mark_open_outbox_done(home, outbox_action_refresh_mcp_catalogs),
      "mark refresh done",
    ),
    1,
  )
  let after_refresh_done = repo_ok(
    list_outbox(home, "all", 10),
    "after refresh done",
  )
  let refresh_done = repo_entry_by_id(after_refresh_done, 1L)
  assert_eq(refresh_done.status, "done")
  assert_eq(refresh_done.attempts, 2L)
  assert_eq(refresh_done.last_error, "")
  let sync_still_pending = repo_entry_by_id(after_refresh_done, 2L)
  assert_eq(sync_still_pending.status, "pending")
  assert_eq(sync_still_pending.attempts, 0L)
  assert_eq(
    repo_ok(list_open_outbox(home, 10), "open after refresh done").length(),
    1,
  )
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_refresh_mcp_catalogs),
      "refresh open after done",
    ),
    0L,
  )
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_sync_tool_active),
      "sync open after refresh done",
    ),
    1L,
  )
  let counts_after_refresh_done = repo_ok(
    outbox_counts(home),
    "counts after refresh done",
  )
  assert_eq(counts_after_refresh_done.pending, 1L)
  assert_eq(counts_after_refresh_done.failed, 0L)
  assert_eq(counts_after_refresh_done.done, 1L)
  // A failed mark on the already-done catalog action is a no-op and leaves sync open.
  assert_eq(
    repo_ok(
      mark_open_outbox_failed(home, outbox_action_refresh_mcp_catalogs, "noop"),
      "failed on done catalog action",
    ),
    0,
  )
  // Failing the tool-active action leaves the catalog row done; a later done mark clears it.
  assert_eq(
    repo_ok(
      mark_open_outbox_failed(
        home, outbox_action_sync_tool_active, "active dir write failed",
      ),
      "mark sync failed",
    ),
    1,
  )
  let after_sync_failed = repo_ok(
    list_outbox(home, "all", 10),
    "after sync failed",
  )
  assert_eq(repo_entry_by_id(after_sync_failed, 1L).status, "done")
  let sync_failed = repo_entry_by_id(after_sync_failed, 2L)
  assert_eq(sync_failed.status, "failed")
  assert_eq(sync_failed.attempts, 1L)
  assert_eq(sync_failed.last_error, "active dir write failed")
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_refresh_mcp_catalogs),
      "refresh open after sync failed",
    ),
    0L,
  )
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_sync_tool_active),
      "sync open after failed",
    ),
    1L,
  )
  assert_eq(
    repo_ok(
      mark_open_outbox_done(home, outbox_action_sync_tool_active),
      "mark sync done",
    ),
    1,
  )
  let after_sync_done = repo_ok(list_outbox(home, "all", 10), "after sync done")
  let sync_done = repo_entry_by_id(after_sync_done, 2L)
  assert_eq(sync_done.status, "done")
  assert_eq(sync_done.attempts, 2L)
  assert_eq(sync_done.last_error, "")
  let counts_after_sync_done = repo_ok(
    outbox_counts(home),
    "counts after sync done",
  )
  assert_eq(counts_after_sync_done.pending, 0L)
  assert_eq(counts_after_sync_done.failed, 0L)
  assert_eq(counts_after_sync_done.done, 2L)
  // Revocation enqueues two more rows in the same order: catalog (id 3), tool-active (id 4),
  // both created_at = ts with reason revoke_tool.
  let _ = repo_ok(@db.revoke_tool(home, tool.id, 170L), "revoke tool")
  let open_after_revoke = repo_ok(
    list_open_outbox(home, 10),
    "open after revoke",
  )
  assert_eq(open_after_revoke.length(), 2)
  repo_expect_ids(open_after_revoke, [3L, 4L], "revocation rows oldest-first")
  let revoke_refresh = open_after_revoke[0]
  assert_eq(revoke_refresh.created_at, 170L)
  assert_eq(revoke_refresh.fact_kind, "tool")
  assert_eq(revoke_refresh.fact_id, tool.id)
  assert_eq(revoke_refresh.action, "refresh_mcp_catalogs")
  assert_eq(revoke_refresh.target, outbox_target_mcp_catalogs)
  assert_eq(revoke_refresh.detail_json, "{\"reason\":\"revoke_tool\"}")
  let revoke_sync = open_after_revoke[1]
  assert_eq(revoke_sync.created_at, 170L)
  assert_eq(revoke_sync.fact_kind, "tool")
  assert_eq(revoke_sync.fact_id, tool.id)
  assert_eq(revoke_sync.action, "sync_tool_active")
  assert_eq(revoke_sync.target, outbox_target_tool_active)
  assert_eq(revoke_sync.detail_json, "{\"reason\":\"revoke_tool\"}")
  // Open counts stay per action after the second mutation; the old pair remains done.
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_refresh_mcp_catalogs),
      "refresh open after revoke",
    ),
    1L,
  )
  assert_eq(
    repo_ok(
      count_open_outbox_action(home, outbox_action_sync_tool_active),
      "sync open after revoke",
    ),
    1L,
  )
  let all_after_revoke = repo_ok(
    list_outbox(home, "all", 10),
    "all after revoke",
  )
  assert_eq(all_after_revoke.length(), 4)
  let counts_after_revoke = repo_ok(outbox_counts(home), "counts after revoke")
  assert_eq(counts_after_revoke.pending, 2L)
  assert_eq(counts_after_revoke.failed, 0L)
  assert_eq(counts_after_revoke.done, 2L)
  // A second revoke fails and enqueues nothing.
  match @db.revoke_tool(home, tool.id, 180L) {
    Ok(_) => fail("second revoke should be refused")
    Err(error) =>
      if !error.contains("not active") {
        fail("expected a not-active revoke error, got: " + error)
      }
  }
  assert_eq(
    repo_ok(outbox_counts(home), "counts after second revoke").pending,
    2L,
  )
  assert_eq(
    repo_ok(list_outbox(home, "all", 10), "all after second revoke").length(),
    4,
  )
}
