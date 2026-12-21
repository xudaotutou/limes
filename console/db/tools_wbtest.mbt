///|
/// Whitebox tests for Phase 1 tool sedimentation (schema v4): the v3→v4 migration,
/// `tools`/`tool_builds`/`capability_grants`/`control_events`, their constraints and
/// append-only triggers, the public tool APIs and transitions, counts and rollback.

///|
fn raw_insert_tool(
  conn : @sqlite3.Connection,
  hex_digit : String,
  name : String,
  version : String,
  status : String,
  scope : String,
  session_id : String?,
) -> String {
  let sid = match session_id {
    Some(value) => "'" + value + "'"
    None => "NULL"
  }
  raw_exec_error(
    conn,
    "INSERT INTO tools(id, name, version, description, manifest_json, manifest_sha256, wasm_sha256, entry, requested_permissions, status, scope, session_id, created_by, created_at, activated_at, revoked_at) VALUES ('" +
    tool_id(hex_digit) +
    "', '" +
    name +
    "', '" +
    version +
    "', 'd', '{}', 'mm', 'ww', 'e.wasm', '{}', '" +
    status +
    "', '" +
    scope +
    "', " +
    sid +
    ", 'session:s1', 1, NULL, NULL)",
  )
}

///|
fn raw_insert_grant_row(
  conn : @sqlite3.Connection,
  hex_digit : String,
  tool : String,
  revoked : Bool,
) -> String {
  let revoked_sql = if revoked { "2" } else { "NULL" }
  raw_exec_error(
    conn,
    "INSERT INTO capability_grants(id, tool_id, capabilities_json, granted_by, grant_kind, scope, granted_at, revoked_at) VALUES ('" +
    grant_id(hex_digit) +
    "', '" +
    tool +
    "', '{}', 'operator', 'operator', 'session', 9, " +
    revoked_sql +
    ")",
  )
}

///|
test "tools: a v3 database migrates to v4 preserving rows and adding the tool tables" {
  let home = make_home("migration-v3-v4")
  defer remove_tree(home)
  let path = control_db_path(home)
  let src_up = "src_" + "a".repeat(24)
  let src_git = "src_" + "b".repeat(24)
  let art_a = "art_" + "a".repeat(24)
  let hf_a = "hf_" + "a".repeat(24)
  let launch_line = launch_json(10L, "s1", Some("req-1"))
  let raw = raw_open_path(path)
  raw_exec_ok(raw, schema_v1_sql)
  raw_exec_ok(raw, schema_v2_sql)
  raw_exec_ok(raw, schema_v3_sql)
  raw_exec_ok(raw, "PRAGMA user_version = 3")
  // Rows in every existing table, including the v3-only git columns/repo mode/projects.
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
    raw, "INSERT INTO file_sessions(session, mode) VALUES ('r1', 'repo')",
  )
  raw_exec_ok(
    raw,
    "INSERT INTO sources(id, session, kind, title, path, bytes, sha256, original_name, created_at) VALUES ('" +
    src_up +
    "', 's1', 'upload', 'a.txt', 'sources/a.txt', 3, 'h', 'a.txt', 100)",
  )
  raw_exec_ok(
    raw,
    "INSERT INTO sources(id, session, kind, title, path, bytes, sha256, original_name, created_at, url, ref, \"commit\") VALUES ('" +
    src_git +
    "', 'r1', 'git', 'repo', '', 0, '', 'https://example.com/r.git', 101, 'https://example.com/r.git', 'main', '" +
    "d".repeat(40) +
    "')",
  )
  raw_exec_ok(
    raw,
    "INSERT INTO artifacts(id, session, title, path, bytes, sha256, \"from\", created_at) VALUES ('" +
    art_a +
    "', 's1', 'A', 'outputs/a.txt', 4, 'h', 'declared', 20)",
  )
  raw_exec_ok(
    raw,
    "INSERT INTO human_files(id, session, name, bytes, sha256, created_at) VALUES ('" +
    hf_a +
    "', 's1', 'note.txt', 5, 'h', 100)",
  )
  raw_exec_ok(
    raw, "INSERT INTO projects(id, name, repo_url, ref, instructions, created_at, updated_at) VALUES ('pj_a', 'Proj', 'https://example.com/p.git', 'main', 'do it', 50, 60)",
  )
  // Pre-migration: v4 tables do not exist yet and the version is 3.
  assert_eq(raw_int_one(raw, "PRAGMA user_version"), 3L)
  let before_tools = raw_exec_error(raw, "SELECT * FROM tools LIMIT 1")
  check(
    before_tools.contains("no such table"),
    "v3 should not have a tools table: " + before_tools,
  )
  raw_close(raw)
  // Opening migrates v3→v4 in place.
  let db = open_ok(home)
  assert_eq(raw_int_one(db.handle, "PRAGMA user_version"), 4L)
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
  let r1_mode = match db.file_facts_mode("r1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(r1_mode, "r1 mode"), "repo")
  let git_sources = match db.list_sources("r1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(git_sources.length(), 1)
  assert_eq(git_sources[0].id, src_git)
  assert_eq(git_sources[0].kind, "git")
  assert_eq(
    expect_some(git_sources[0].url, "git url"),
    "https://example.com/r.git",
  )
  assert_eq(expect_some(git_sources[0].ref, "git ref"), "main")
  assert_eq(expect_some(git_sources[0].commit, "git commit"), "d".repeat(40))
  let sources = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(sources.length(), 1)
  assert_eq(sources[0].id, src_up)
  expect_none(sources[0].url, "upload source url")
  let artifacts = match db.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(artifacts.length(), 1)
  assert_eq(artifacts[0].id, art_a)
  assert_eq(artifacts[0].from, "declared")
  let human = match db.list_human_files("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(human.length(), 1)
  assert_eq(human[0].id, hf_a)
  let projects = match db.list_projects() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(projects.length(), 1)
  assert_eq(projects[0].id, "pj_a")
  // The new tables exist, start empty, and their triggers/indexes are present.
  let tables = raw_text(
    db.handle,
    "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name",
  )
  for
    expected in ["capability_grants", "control_events", "tool_builds", "tools"] {
    check(
      contains_value(tables, expected),
      expected + " should exist after migration",
    )
  }
  for expected in ["control_events_no_delete", "control_events_no_update"] {
    check(
      has_trigger(db.handle, expected),
      "missing trigger after migration: " + expected,
    )
  }
  assert_eq(raw_int_one(db.handle, "SELECT COUNT(*) FROM tools"), 0L)
  assert_eq(raw_int_one(db.handle, "SELECT COUNT(*) FROM control_events"), 0L)
  db.close()
  // The migrated DB supports the full tool flow through the one-shot APIs.
  let tool = tool_row(
    "a",
    "migrated-tool",
    "1.0.0",
    "session",
    Some("s1"),
    200L,
  )
  let build = tool_build_row("b", tool, 200L)
  unwrap_ok(insert_tool_proposal(home, tool, build), "proposal")
  unwrap_ok(
    activate_tool(
      home,
      tool.id,
      grant_id("c"),
      "session",
      "operator",
      "operator",
      "{}",
      201L,
    ),
    "activate",
  )
  unwrap_ok(
    append_control_event(
      home,
      "operator",
      "tool_granted",
      Some(tool.id),
      Some("s1"),
      "{\"ok\":true}",
      201L,
    ),
    "event",
  )
  // Reopen: still v4, migrated rows and the new tool rows persist.
  let db2 = open_ok(home)
  defer db2.close()
  assert_eq(raw_int_one(db2.handle, "PRAGMA user_version"), 4L)
  assert_eq(
    expect_some(unwrap_ok(get_tool(home, tool.id), "get"), "tool").status,
    "active",
  )
  assert_eq(unwrap_ok(list_control_events(home), "events").length(), 1)
  let artifacts2 = match db2.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(artifacts2.length(), 1)
}

///|
test "tools: a failing v3→v4 migration rolls back and leaves v3 intact" {
  let home = make_home("migration-v4-rollback")
  defer remove_tree(home)
  let path = control_db_path(home)
  let raw = raw_open_path(path)
  raw_exec_ok(raw, schema_v1_sql)
  raw_exec_ok(raw, schema_v2_sql)
  raw_exec_ok(raw, schema_v3_sql)
  raw_exec_ok(raw, "PRAGMA user_version = 3")
  raw_exec_ok(
    raw, "INSERT INTO launches(ts, session, request_id, record_json) VALUES (10, 's1', 'req-1', '{}')",
  )
  // A conflicting pre-existing `tools` table makes the v4 index creation fail (the table
  // creation is skipped by IF NOT EXISTS), after the migration has already begun.
  raw_exec_ok(raw, "CREATE TABLE tools (bogus TEXT)")
  raw_close(raw)
  let error = open_err(home)
  check(
    error.contains("could not open " + path + ": "),
    "open failure should name the DB path: " + error,
  )
  check(
    error.contains("could not migrate the schema from v3 to v4: "),
    "open failure should name the v3→v4 step: " + error,
  )
  // The whole migration rolled back: still v3, no v4 tables, existing rows intact.
  let raw2 = raw_open_path(path)
  assert_eq(raw_int_one(raw2, "PRAGMA user_version"), 3L)
  let tables = raw_text(
    raw2, "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name",
  )
  check(
    contains_value(tables, "tools"),
    "pre-existing tools table should remain",
  )
  check(
    !contains_value(tables, "tool_builds"),
    "tool_builds should not be left behind by the failed migration",
  )
  check(
    !contains_value(tables, "capability_grants"),
    "capability_grants should not be left behind by the failed migration",
  )
  check(
    !contains_value(tables, "control_events"),
    "control_events should not be left behind by the failed migration",
  )
  assert_eq(raw_text_one(raw2, "SELECT record_json FROM launches"), "{}")
  raw_close(raw2)
}

///|
test "tools: proposal insert is atomic; reads, lookups and counts match contract order" {
  let home = make_home("tools-read")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let tool_a = tool_row("a", "zeta", "1.0.0", "session", Some("s1"), 100L)
  let build_a = tool_build_row("a", tool_a, 100L)
  let tool_b = tool_row("b", "alpha", "1.0.0", "session", Some("s2"), 300L)
  let build_b = tool_build_row("b", tool_b, 300L)
  let tool_c = tool_row("c", "beta", "2.0.0", "session", Some("s1"), 300L)
  let build_c = tool_build_row("c", tool_c, 300L)
  unwrap_ok(insert_tool_proposal(home, tool_a, build_a), "insert a")
  unwrap_ok(insert_tool_proposal(home, tool_b, build_b), "insert b")
  unwrap_ok(insert_tool_proposal(home, tool_c, build_c), "insert c")
  // Exact round trip of every ToolRow field.
  let got_a = expect_some(unwrap_ok(get_tool(home, tool_a.id), "get a"), "a")
  assert_eq(got_a.id, tool_a.id)
  assert_eq(got_a.name, "zeta")
  assert_eq(got_a.version, "1.0.0")
  assert_eq(got_a.description, "does zeta")
  assert_eq(got_a.manifest_json, "{\"name\":\"zeta\",\"version\":\"1.0.0\"}")
  assert_eq(got_a.manifest_sha256, "a".repeat(64))
  assert_eq(got_a.wasm_sha256, "b".repeat(64))
  assert_eq(got_a.entry, "zeta.wasm")
  assert_eq(got_a.requested_permissions, "{}")
  assert_eq(got_a.status, "pending")
  assert_eq(got_a.scope, "session")
  assert_eq(expect_some(got_a.session_id, "session_id"), "s1")
  assert_eq(got_a.created_by, "session:s1")
  assert_eq(got_a.created_at, 100L)
  expect_none(got_a.activated_at, "activated_at")
  expect_none(got_a.revoked_at, "revoked_at")
  // Exact round trip of the build row.
  let got_build = expect_some(
    unwrap_ok(get_tool_build(home, tool_a.id), "get build a"),
    "build a",
  )
  assert_eq(got_build.id, build_a.id)
  assert_eq(got_build.tool_id, tool_a.id)
  assert_eq(expect_some(got_build.session_id, "build session"), "s1")
  assert_eq(got_build.source_sha256, "c".repeat(64))
  assert_eq(got_build.wasm_sha256, "b".repeat(64))
  assert_eq(got_build.artifact_dir, "candidates/" + tool_a.id)
  assert_eq(got_build.validation_json, "{\"ok\":true}")
  assert_eq(got_build.validation_status, "valid")
  assert_eq(got_build.created_at, 100L)
  // Unknown ids are None.
  expect_none(
    unwrap_ok(get_tool(home, "tl_missing"), "get missing"),
    "missing tool",
  )
  expect_none(
    unwrap_ok(get_tool_build(home, "tl_missing"), "build missing"),
    "missing build",
  )
  // Lookups.
  assert_eq(
    expect_some(
      unwrap_ok(find_live_tool_by_name(home, "zeta"), "live zeta"),
      "zeta",
    ).id,
    tool_a.id,
  )
  assert_eq(
    expect_some(
      unwrap_ok(find_live_tool_by_name(home, "alpha"), "live alpha"),
      "alpha",
    ).id,
    tool_b.id,
  )
  expect_none(
    unwrap_ok(find_live_tool_by_name(home, "missing"), "live missing"),
    "missing name",
  )
  assert_eq(
    expect_some(
      unwrap_ok(
        find_tool_by_name_version(home, "beta", "2.0.0"),
        "by name/version",
      ),
      "beta",
    ).id,
    tool_c.id,
  )
  expect_none(
    unwrap_ok(find_tool_by_name_version(home, "beta", "9.9.9"), "wrong version"),
    "wrong version",
  )
  // Lists are newest first, id ASC on created_at ties.
  let all = unwrap_ok(list_tools(home), "list")
  assert_eq(all.length(), 3)
  assert_eq(all[0].id, tool_b.id)
  assert_eq(all[1].id, tool_c.id)
  assert_eq(all[2].id, tool_a.id)
  assert_eq(unwrap_ok(list_active_tools(home), "active").length(), 0)
  assert_eq(unwrap_ok(count_live_tools(home), "live count"), 3L)
  assert_eq(unwrap_ok(count_pending_tools(home), "pending count"), 3L)
  // A build that names another tool is refused before any row is written.
  let tool_d = tool_row("d", "delta", "1.0.0", "session", Some("s1"), 400L)
  let wrong_build = { ..tool_build_row("d", tool_d, 400L), tool_id: tool_a.id, }
  expect_result_error(
    insert_tool_proposal(home, tool_d, wrong_build),
    "could not insert the tool proposal: ",
    "belongs to tool",
  )
  expect_none(unwrap_ok(get_tool(home, tool_d.id), "get d"), "d after mismatch")
  assert_eq(raw_int_one(db.handle, "SELECT COUNT(*) FROM tools"), 3L)
  // Reject zeta 1.0.0 so its name is no longer live; now a second (zeta, 1.0.0) can
  // only collide with the global (name, version) index, not the one-live-name index.
  unwrap_ok(reject_tool(home, tool_a.id, 450L), "reject a")
  let dup_version = tool_row("e", "zeta", "1.0.0", "session", Some("s1"), 500L)
  let dup_version_build = tool_build_row("e", dup_version, 500L)
  expect_result_error(
    insert_tool_proposal(home, dup_version, dup_version_build),
    "could not insert the tool proposal: ",
    "UNIQUE constraint failed: tools.name, tools.version",
  )
  expect_none(
    unwrap_ok(get_tool(home, dup_version.id), "get dup"),
    "dup version tool",
  )
  expect_none(
    unwrap_ok(get_tool_build(home, dup_version.id), "dup build"),
    "dup version build",
  )
  // Re-proposing the rejected name with a new version succeeds; then a second live row
  // for that name is refused by the partial index.
  let zeta_v2 = tool_row("f", "zeta", "2.0.0", "session", Some("s1"), 500L)
  unwrap_ok(
    insert_tool_proposal(home, zeta_v2, tool_build_row("f", zeta_v2, 500L)),
    "zeta v2",
  )
  let dup_live = tool_row("g", "zeta", "3.0.0", "session", Some("s1"), 500L)
  let dup_live_build = tool_build_row("g", dup_live, 500L)
  expect_result_error(
    insert_tool_proposal(home, dup_live, dup_live_build),
    "could not insert the tool proposal: ",
    "UNIQUE constraint failed: tools.name",
  )
  expect_none(
    unwrap_ok(get_tool(home, dup_live.id), "get dup live"),
    "dup live tool",
  )
  expect_none(
    unwrap_ok(get_tool_build(home, dup_live.id), "dup live build"),
    "dup live build",
  )
  // A duplicate build id rolls the new tool row back as well.
  let tool_h = tool_row("h", "eta", "1.0.0", "session", Some("s1"), 500L)
  let colliding_build = { ..tool_build_row("h", tool_h, 500L), id: build_a.id, }
  expect_result_error(
    insert_tool_proposal(home, tool_h, colliding_build),
    "could not insert the tool proposal: ",
    "UNIQUE constraint failed: tool_builds.id",
  )
  expect_none(
    unwrap_ok(get_tool(home, tool_h.id), "get h"),
    "h after build collision",
  )
  // a, b, c, zeta v2 (a rejected but retained) and their builds.
  assert_eq(raw_int_one(db.handle, "SELECT COUNT(*) FROM tools"), 4L)
  assert_eq(raw_int_one(db.handle, "SELECT COUNT(*) FROM tool_builds"), 4L)
}

///|
test "tools: schema constraints reject invalid tool, build, grant and live-name states" {
  let home = make_home("tools-constraints")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  // A valid pending tool to reference from builds/grants.
  let tool_a = tool_row("a", "alpha", "1.0.0", "session", Some("s1"), 10L)
  unwrap_ok(
    insert_tool_proposal(home, tool_a, tool_build_row("a", tool_a, 10L)),
    "insert valid",
  )
  // A second pending row for a live name collides with the one-live-name index (SQLite
  // reports the columns of the first violated unique index).
  let dup = raw_insert_tool(
    db.handle,
    "b",
    "alpha",
    "1.0.0",
    "pending",
    "session",
    Some("s1"),
  )
  check(
    dup.contains("UNIQUE constraint failed: tools.name"),
    "second live name should fail: " + dup,
  )
  // (name, version) is globally unique even across statuses: a rejected history row
  // blocks a new proposal of the same name/version (and only that index can conflict).
  assert_eq(
    raw_insert_tool(
      db.handle,
      "j",
      "hist",
      "1.0.0",
      "rejected",
      "session",
      Some("s1"),
    ),
    "",
  )
  let dup_hist = raw_insert_tool(
    db.handle,
    "k",
    "hist",
    "1.0.0",
    "pending",
    "session",
    Some("s1"),
  )
  check(
    dup_hist.contains("UNIQUE constraint failed: tools.name, tools.version"),
    "duplicate name/version after rejection should fail: " + dup_hist,
  )
  // A new version for the rejected name is allowed (no live row for it).
  assert_eq(
    raw_insert_tool(
      db.handle,
      "l",
      "hist",
      "2.0.0",
      "pending",
      "session",
      Some("s1"),
    ),
    "",
  )
  // One live (pending|active) row per name; rejected/revoked rows do not count.
  let live = raw_insert_tool(
    db.handle,
    "c",
    "alpha",
    "2.0.0",
    "pending",
    "session",
    Some("s1"),
  )
  check(
    live.contains("UNIQUE constraint failed: tools.name"),
    "second live name should fail: " + live,
  )
  assert_eq(
    raw_insert_tool(
      db.handle,
      "d",
      "alpha",
      "2.0.0",
      "rejected",
      "session",
      Some("s1"),
    ),
    "",
  )
  assert_eq(
    raw_insert_tool(
      db.handle,
      "e",
      "alpha",
      "3.0.0",
      "revoked",
      "session",
      Some("s1"),
    ),
    "",
  )
  // scope/session_id CHECK: session requires a session, shared forbids one.
  let session_null = raw_insert_tool(
    db.handle,
    "f",
    "scope-a",
    "1.0.0",
    "pending",
    "session",
    None,
  )
  check(
    session_null.contains("CHECK constraint failed"),
    "session scope without session_id should fail: " + session_null,
  )
  let shared_some = raw_insert_tool(
    db.handle,
    "g",
    "scope-b",
    "1.0.0",
    "pending",
    "shared",
    Some("s1"),
  )
  check(
    shared_some.contains("CHECK constraint failed"),
    "shared scope with session_id should fail: " + shared_some,
  )
  let bad_status = raw_insert_tool(
    db.handle,
    "h",
    "status-bad",
    "1.0.0",
    "draft",
    "session",
    Some("s1"),
  )
  check(
    bad_status.contains("CHECK constraint failed"),
    "unknown tool status should fail: " + bad_status,
  )
  let bad_scope = raw_insert_tool(
    db.handle,
    "i",
    "scope-bad",
    "1.0.0",
    "pending",
    "global",
    Some("s1"),
  )
  check(
    bad_scope.contains("CHECK constraint failed"),
    "unknown tool scope should fail: " + bad_scope,
  )
  // Builds: duplicate id, FK to tools, validation_status CHECK.
  let valid_build_row = "INSERT INTO tool_builds(id, tool_id, session_id, source_sha256, wasm_sha256, artifact_dir, validation_json, validation_status, created_at) VALUES ('" +
    build_id("x") +
    "', '" +
    tool_a.id +
    "', 's1', 's', 'w', 'candidates/x', '{}', 'valid', 20)"
  assert_eq(raw_exec_error(db.handle, valid_build_row), "")
  let dup_build = raw_exec_error(
    db.handle,
    "INSERT INTO tool_builds(id, tool_id, session_id, source_sha256, wasm_sha256, artifact_dir, validation_json, validation_status, created_at) VALUES ('" +
    build_id("x") +
    "', '" +
    tool_a.id +
    "', 's1', 's', 'w', 'candidates/x', '{}', 'valid', 21)",
  )
  check(
    dup_build.contains("UNIQUE constraint failed: tool_builds.id"),
    "duplicate build id should fail: " + dup_build,
  )
  let orphan_build = raw_exec_error(
    db.handle,
    "INSERT INTO tool_builds(id, tool_id, session_id, source_sha256, wasm_sha256, artifact_dir, validation_json, validation_status, created_at) VALUES ('" +
    build_id("y") +
    "', '" +
    tool_id("z") +
    "', 's1', 's', 'w', 'candidates/y', '{}', 'valid', 22)",
  )
  check(
    orphan_build.contains("FOREIGN KEY constraint failed"),
    "build for an unknown tool should fail: " + orphan_build,
  )
  let bad_validation = raw_exec_error(
    db.handle,
    "INSERT INTO tool_builds(id, tool_id, session_id, source_sha256, wasm_sha256, artifact_dir, validation_json, validation_status, created_at) VALUES ('" +
    build_id("v") +
    "', '" +
    tool_a.id +
    "', 's1', 's', 'w', 'candidates/v', '{}', 'maybe', 23)",
  )
  check(
    bad_validation.contains("CHECK constraint failed"),
    "unknown validation_status should fail: " + bad_validation,
  )
  // An 'invalid' build row is representable (caller decides not to store proposals
  // with one); get_tool_build returns the latest build for the tool.
  let invalid_build = raw_exec_error(
    db.handle,
    "INSERT INTO tool_builds(id, tool_id, session_id, source_sha256, wasm_sha256, artifact_dir, validation_json, validation_status, created_at) VALUES ('" +
    build_id("i") +
    "', '" +
    tool_a.id +
    "', 's1', 's', 'w', 'candidates/i', '{}', 'invalid', 24)",
  )
  assert_eq(invalid_build, "")
  let latest_build = expect_some(
    unwrap_ok(get_tool_build(home, tool_a.id), "latest build"),
    "latest build",
  )
  assert_eq(latest_build.id, build_id("i"))
  // Grants: FK, enum CHECKs and one live grant per tool (partial unique index).
  let valid_grant = "INSERT INTO capability_grants(id, tool_id, capabilities_json, granted_by, grant_kind, scope, granted_at, revoked_at) VALUES ('" +
    grant_id("a") +
    "', '" +
    tool_a.id +
    "', '{}', 'operator', 'operator', 'session', 30, NULL)"
  assert_eq(raw_exec_error(db.handle, valid_grant), "")
  let second_live = raw_exec_error(
    db.handle,
    "INSERT INTO capability_grants(id, tool_id, capabilities_json, granted_by, grant_kind, scope, granted_at, revoked_at) VALUES ('" +
    grant_id("b") +
    "', '" +
    tool_a.id +
    "', '{}', 'operator', 'operator', 'session', 31, NULL)",
  )
  check(
    second_live.contains("UNIQUE constraint failed: capability_grants.tool_id"),
    "second live grant should fail: " + second_live,
  )
  let orphan_grant = raw_exec_error(
    db.handle,
    "INSERT INTO capability_grants(id, tool_id, capabilities_json, granted_by, grant_kind, scope, granted_at, revoked_at) VALUES ('" +
    grant_id("c") +
    "', '" +
    tool_id("z") +
    "', '{}', 'operator', 'operator', 'session', 32, NULL)",
  )
  check(
    orphan_grant.contains("FOREIGN KEY constraint failed"),
    "grant for an unknown tool should fail: " + orphan_grant,
  )
  let bad_kind = raw_exec_error(
    db.handle,
    "INSERT INTO capability_grants(id, tool_id, capabilities_json, granted_by, grant_kind, scope, granted_at, revoked_at) VALUES ('" +
    grant_id("d") +
    "', '" +
    tool_id("d") +
    "', '{}', 'operator', 'manual', 'session', 33, NULL)",
  )
  check(
    bad_kind.contains("CHECK constraint failed"),
    "unknown grant_kind should fail: " + bad_kind,
  )
  let bad_grant_scope = raw_exec_error(
    db.handle,
    "INSERT INTO capability_grants(id, tool_id, capabilities_json, granted_by, grant_kind, scope, granted_at, revoked_at) VALUES ('" +
    grant_id("e") +
    "', '" +
    tool_id("d") +
    "', '{}', 'operator', 'operator', 'global', 34, NULL)",
  )
  check(
    bad_grant_scope.contains("CHECK constraint failed"),
    "unknown grant scope should fail: " + bad_grant_scope,
  )
}

///|
test "tools: operator activation grants the requested capabilities in one transaction" {
  let home = make_home("tools-activate")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let tool = {
    ..tool_row("a", "reader", "1.0.0", "session", Some("s1"), 100L),
    requested_permissions: "{\"fs\":true}",
  }
  unwrap_ok(
    insert_tool_proposal(home, tool, tool_build_row("a", tool, 100L)),
    "propose",
  )
  // Bad scope/grant_kind are rejected before touching the row.
  expect_result_error(
    activate_tool(
      home,
      tool.id,
      grant_id("x"),
      "global",
      "operator",
      "operator",
      "{}",
      200L,
    ),
    "could not activate tool: ",
    "scope must be",
  )
  expect_result_error(
    activate_tool(
      home,
      tool.id,
      grant_id("x"),
      "session",
      "operator",
      "manual",
      "{}",
      200L,
    ),
    "could not activate tool: ",
    "grant_kind must be",
  )
  let still_pending = expect_some(
    unwrap_ok(get_tool(home, tool.id), "pending tool"),
    "pending tool",
  )
  assert_eq(still_pending.status, "pending")
  expect_none(still_pending.activated_at, "activated_at before grant")
  assert_eq(raw_grant_rows(db.handle, tool.id).length(), 0)
  // The operator grants the requested set for this session.
  unwrap_ok(
    activate_tool(
      home,
      tool.id,
      grant_id("a"),
      "session",
      "alice",
      "operator",
      "{\"fs\":true}",
      200L,
    ),
    "activate",
  )
  let active = expect_some(
    unwrap_ok(get_tool(home, tool.id), "active tool"),
    "active",
  )
  assert_eq(active.status, "active")
  assert_eq(active.scope, "session")
  assert_eq(expect_some(active.session_id, "active session"), "s1")
  assert_eq(expect_some(active.activated_at, "activated_at"), 200L)
  expect_none(active.revoked_at, "revoked_at on active")
  let grants = raw_grant_rows(db.handle, tool.id)
  assert_eq(grants.length(), 1)
  let grant = grants[0]
  assert_eq(grant.id, grant_id("a"))
  assert_eq(grant.tool_id, tool.id)
  assert_eq(grant.capabilities_json, "{\"fs\":true}")
  assert_eq(grant.granted_by, "alice")
  assert_eq(grant.grant_kind, "operator")
  assert_eq(grant.scope, "session")
  assert_eq(grant.granted_at, 200L)
  expect_none(grant.revoked_at, "grant revoked_at")
  // Reads reflect activation immediately.
  assert_eq(unwrap_ok(list_active_tools(home), "active list").length(), 1)
  assert_eq(
    expect_some(
      unwrap_ok(find_live_tool_by_name(home, "reader"), "live"),
      "live",
    ).status,
    "active",
  )
  assert_eq(unwrap_ok(count_live_tools(home), "live count"), 1L)
  assert_eq(unwrap_ok(count_pending_tools(home), "pending count"), 0L)
  // Re-activation is refused and changes nothing.
  expect_result_error(
    activate_tool(
      home,
      tool.id,
      grant_id("b"),
      "shared",
      "alice",
      "operator",
      "{}",
      300L,
    ),
    "could not activate tool: ",
    "already active",
  )
  let unchanged = expect_some(
    unwrap_ok(get_tool(home, tool.id), "unchanged"),
    "unchanged",
  )
  assert_eq(unchanged.status, "active")
  assert_eq(expect_some(unchanged.activated_at, "unchanged activated_at"), 200L)
  assert_eq(unchanged.scope, "session")
  assert_eq(raw_grant_rows(db.handle, tool.id).length(), 1)
  // Unknown id is a clear error.
  expect_result_error(
    activate_tool(
      home,
      "tl_missing",
      grant_id("z"),
      "session",
      "alice",
      "operator",
      "{}",
      300L,
    ),
    "could not activate tool: ",
    "does not exist",
  )
  // A colliding grant id rolls back the second tool's activation (still pending, no grant).
  let tool_b = tool_row("b", "writer", "1.0.0", "session", Some("s1"), 110L)
  unwrap_ok(
    insert_tool_proposal(home, tool_b, tool_build_row("b", tool_b, 110L)),
    "propose b",
  )
  expect_result_error(
    activate_tool(
      home,
      tool_b.id,
      grant_id("a"),
      "session",
      "alice",
      "operator",
      "{}",
      210L,
    ),
    "could not activate tool: ",
    "UNIQUE constraint failed: capability_grants.id",
  )
  let b_after = expect_some(unwrap_ok(get_tool(home, tool_b.id), "b"), "b")
  assert_eq(b_after.status, "pending")
  expect_none(b_after.activated_at, "b activated_at after rollback")
  assert_eq(raw_grant_rows(db.handle, tool_b.id).length(), 0)
  // The original grant is untouched.
  assert_eq(raw_grant_rows(db.handle, tool.id).length(), 1)
  let active_after = unwrap_ok(
    list_active_tools(home),
    "active list after rollback",
  )
  assert_eq(active_after.length(), 1)
  assert_eq(active_after[0].id, tool.id)
}

///|
test "tools: scope rules clear session_id for shared, require it for session; auto grants work" {
  let home = make_home("tools-scope")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  // Shared activation of a session-proposed tool clears its proposing session_id.
  let tool_a = tool_row(
    "a",
    "shared-tool",
    "1.0.0",
    "session",
    Some("s1"),
    100L,
  )
  unwrap_ok(
    insert_tool_proposal(home, tool_a, tool_build_row("a", tool_a, 100L)),
    "propose a",
  )
  unwrap_ok(
    activate_tool(
      home,
      tool_a.id,
      grant_id("a"),
      "shared",
      "alice",
      "operator",
      "{}",
      110L,
    ),
    "activate shared",
  )
  let a = expect_some(unwrap_ok(get_tool(home, tool_a.id), "a"), "a")
  assert_eq(a.status, "active")
  assert_eq(a.scope, "shared")
  expect_none(a.session_id, "shared session_id cleared")
  assert_eq(expect_some(a.activated_at, "a activated"), 110L)
  let a_grant = raw_grant_rows(db.handle, tool_a.id)[0]
  assert_eq(a_grant.scope, "shared")
  // A pending shared row has no proposing session, so session activation must refuse it.
  let tool_e = tool_row("e", "no-session", "1.0.0", "shared", None, 120L)
  unwrap_ok(
    insert_tool_proposal(home, tool_e, tool_build_row("e", tool_e, 120L)),
    "propose e",
  )
  expect_result_error(
    activate_tool(
      home,
      tool_e.id,
      grant_id("e"),
      "session",
      "alice",
      "operator",
      "{}",
      121L,
    ),
    "could not activate tool: ",
    "proposing session_id",
  )
  let e = expect_some(unwrap_ok(get_tool(home, tool_e.id), "e"), "e")
  assert_eq(e.status, "pending")
  assert_eq(raw_grant_rows(db.handle, tool_e.id).length(), 0)
  // An auto-proposal inserted directly as active (no live grant yet) can attach its grant.
  let tool_b = {
    ..tool_row("b", "pure", "1.0.0", "shared", None, 130L),
    status: "active",
    activated_at: Some(130L),
  }
  unwrap_ok(
    insert_tool_proposal(home, tool_b, tool_build_row("b", tool_b, 130L)),
    "propose active b",
  )
  assert_eq(raw_grant_rows(db.handle, tool_b.id).length(), 0)
  // Session scope still requires a proposing session even for an active row.
  expect_result_error(
    activate_tool(
      home,
      tool_b.id,
      grant_id("b"),
      "session",
      "auto",
      "auto",
      "{}",
      131L,
    ),
    "could not activate tool: ",
    "proposing session_id",
  )
  let b_still = expect_some(
    unwrap_ok(get_tool(home, tool_b.id), "b still"),
    "b",
  )
  assert_eq(b_still.status, "active")
  assert_eq(expect_some(b_still.activated_at, "b activated_at unchanged"), 130L)
  // Now grant it shared via the auto policy.
  unwrap_ok(
    activate_tool(
      home,
      tool_b.id,
      grant_id("b"),
      "shared",
      "auto",
      "auto",
      "{}",
      131L,
    ),
    "auto activate shared",
  )
  let b = expect_some(unwrap_ok(get_tool(home, tool_b.id), "b"), "b")
  assert_eq(b.status, "active")
  assert_eq(b.scope, "shared")
  expect_none(b.session_id, "auto shared session_id")
  assert_eq(expect_some(b.activated_at, "auto activated_at"), 131L)
  let b_grant = raw_grant_rows(db.handle, tool_b.id)[0]
  assert_eq(b_grant.grant_kind, "auto")
  assert_eq(b_grant.granted_by, "auto")
  assert_eq(b_grant.scope, "shared")
  // Auto activation for a session-scoped pure-compute tool keeps the proposing session.
  let tool_c = tool_row(
    "c",
    "pure-session",
    "1.0.0",
    "session",
    Some("s2"),
    140L,
  )
  unwrap_ok(
    insert_tool_proposal(home, tool_c, tool_build_row("c", tool_c, 140L)),
    "propose c",
  )
  unwrap_ok(
    activate_tool(
      home,
      tool_c.id,
      grant_id("c"),
      "session",
      "auto",
      "auto",
      "{}",
      141L,
    ),
    "auto activate session",
  )
  let c = expect_some(unwrap_ok(get_tool(home, tool_c.id), "c"), "c")
  assert_eq(c.status, "active")
  assert_eq(c.scope, "session")
  assert_eq(expect_some(c.session_id, "c session"), "s2")
  let c_grant = raw_grant_rows(db.handle, tool_c.id)[0]
  assert_eq(c_grant.grant_kind, "auto")
  assert_eq(c_grant.granted_by, "auto")
  assert_eq(c_grant.scope, "session")
  // Four live tools total (a, b, c active; e pending).
  assert_eq(unwrap_ok(count_live_tools(home), "live count"), 4L)
  assert_eq(unwrap_ok(count_pending_tools(home), "pending count"), 1L)
}

///|
test "tools: reject moves pending to rejected, frees the live name and keeps history" {
  let home = make_home("tools-reject")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let tool_a = tool_row("a", "foo", "1.0.0", "session", Some("s1"), 100L)
  let tool_b = tool_row("b", "bar", "1.0.0", "session", Some("s1"), 110L)
  unwrap_ok(
    insert_tool_proposal(home, tool_a, tool_build_row("a", tool_a, 100L)),
    "a",
  )
  unwrap_ok(
    insert_tool_proposal(home, tool_b, tool_build_row("b", tool_b, 110L)),
    "b",
  )
  unwrap_ok(reject_tool(home, tool_a.id, 150L), "reject a")
  let rejected = expect_some(
    unwrap_ok(get_tool(home, tool_a.id), "rejected a"),
    "rejected",
  )
  assert_eq(rejected.status, "rejected")
  assert_eq(rejected.scope, "session")
  assert_eq(expect_some(rejected.session_id, "rejected session"), "s1")
  expect_none(rejected.activated_at, "rejected activated_at")
  expect_none(rejected.revoked_at, "rejected revoked_at")
  expect_none(
    unwrap_ok(find_live_tool_by_name(home, "foo"), "live foo"),
    "rejected name should not be live",
  )
  assert_eq(
    expect_some(
      unwrap_ok(
        find_tool_by_name_version(home, "foo", "1.0.0"),
        "by name/version",
      ),
      "rejected foo",
    ).status,
    "rejected",
  )
  assert_eq(unwrap_ok(count_live_tools(home), "live count"), 1L)
  assert_eq(unwrap_ok(count_pending_tools(home), "pending count"), 1L)
  // Invalid transitions and unknown id.
  expect_result_error(
    reject_tool(home, tool_a.id, 151L),
    "could not reject tool: ",
    "is not pending (status \"rejected\")",
  )
  expect_result_error(
    activate_tool(
      home,
      tool_a.id,
      grant_id("x"),
      "session",
      "alice",
      "operator",
      "{}",
      152L,
    ),
    "could not activate tool: ",
    "is rejected; only a pending tool can be activated",
  )
  expect_result_error(
    revoke_tool(home, tool_a.id, 153L),
    "could not revoke tool: ",
    "is not active (status \"rejected\")",
  )
  expect_result_error(
    reject_tool(home, "tl_missing", 154L),
    "could not reject tool: ",
    "does not exist",
  )
  // The same (name, version) stays unique even after rejection (no live foo exists yet,
  // so only the (name, version) index can conflict).
  let foo_v1_again = tool_row("d", "foo", "1.0.0", "session", Some("s1"), 161L)
  expect_result_error(
    insert_tool_proposal(
      home,
      foo_v1_again,
      tool_build_row("d", foo_v1_again, 161L),
    ),
    "could not insert the tool proposal: ",
    "UNIQUE constraint failed: tools.name, tools.version",
  )
  // Re-proposing the rejected name with a new version succeeds.
  let foo_v2 = tool_row("c", "foo", "2.0.0", "session", Some("s2"), 160L)
  unwrap_ok(
    insert_tool_proposal(home, foo_v2, tool_build_row("c", foo_v2, 160L)),
    "foo v2",
  )
  // An active tool cannot be rejected.
  unwrap_ok(
    activate_tool(
      home,
      tool_b.id,
      grant_id("b"),
      "session",
      "alice",
      "operator",
      "{}",
      170L,
    ),
    "activate b",
  )
  expect_result_error(
    reject_tool(home, tool_b.id, 171L),
    "could not reject tool: ",
    "is not pending (status \"active\")",
  )
  let b = expect_some(unwrap_ok(get_tool(home, tool_b.id), "b"), "b")
  assert_eq(b.status, "active")
}

///|
test "tools: revoke moves active to revoked, revokes the live grant and frees the name" {
  let home = make_home("tools-revoke")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let tool_a = tool_row("a", "foo", "1.0.0", "session", Some("s1"), 100L)
  unwrap_ok(
    insert_tool_proposal(home, tool_a, tool_build_row("a", tool_a, 100L)),
    "a",
  )
  unwrap_ok(
    activate_tool(
      home,
      tool_a.id,
      grant_id("a"),
      "session",
      "alice",
      "operator",
      "{\"net\":true}",
      120L,
    ),
    "activate a",
  )
  // Pending rows cannot be revoked.
  let tool_p = tool_row(
    "p",
    "foo-pending",
    "1.0.0",
    "session",
    Some("s1"),
    101L,
  )
  unwrap_ok(
    insert_tool_proposal(home, tool_p, tool_build_row("p", tool_p, 101L)),
    "pending p",
  )
  expect_result_error(
    revoke_tool(home, tool_p.id, 121L),
    "could not revoke tool: ",
    "is not active (status \"pending\")",
  )
  // Revoke the active tool and its grant in one step.
  unwrap_ok(revoke_tool(home, tool_a.id, 200L), "revoke a")
  let revoked = expect_some(
    unwrap_ok(get_tool(home, tool_a.id), "revoked a"),
    "revoked",
  )
  assert_eq(revoked.status, "revoked")
  assert_eq(revoked.scope, "session")
  assert_eq(expect_some(revoked.session_id, "revoked session"), "s1")
  assert_eq(expect_some(revoked.activated_at, "revoked activated_at"), 120L)
  assert_eq(expect_some(revoked.revoked_at, "revoked_at"), 200L)
  let grants = raw_grant_rows(db.handle, tool_a.id)
  assert_eq(grants.length(), 1)
  assert_eq(grants[0].capabilities_json, "{\"net\":true}")
  assert_eq(expect_some(grants[0].revoked_at, "grant revoked_at"), 200L)
  // Not live/active anymore, but still found by name/version.
  expect_none(
    unwrap_ok(find_live_tool_by_name(home, "foo"), "live foo"),
    "revoked name should not be live",
  )
  assert_eq(
    expect_some(
      unwrap_ok(
        find_tool_by_name_version(home, "foo", "1.0.0"),
        "by name/version",
      ),
      "revoked foo",
    ).status,
    "revoked",
  )
  assert_eq(unwrap_ok(list_active_tools(home), "active list").length(), 0)
  assert_eq(unwrap_ok(count_live_tools(home), "live count"), 1L)
  assert_eq(unwrap_ok(count_pending_tools(home), "pending count"), 1L)
  // Invalid transitions and unknown id.
  expect_result_error(
    revoke_tool(home, tool_a.id, 201L),
    "could not revoke tool: ",
    "is not active (status \"revoked\")",
  )
  expect_result_error(
    reject_tool(home, tool_a.id, 202L),
    "could not reject tool: ",
    "is not pending (status \"revoked\")",
  )
  expect_result_error(
    activate_tool(
      home,
      tool_a.id,
      grant_id("x"),
      "session",
      "alice",
      "operator",
      "{}",
      203L,
    ),
    "could not activate tool: ",
    "is revoked; only a pending tool can be activated",
  )
  expect_result_error(
    revoke_tool(home, "tl_missing", 204L),
    "could not revoke tool: ",
    "does not exist",
  )
  // A revoked name can be proposed again with a new version, keeping old history.
  let foo_v2 = tool_row("b", "foo", "2.0.0", "session", Some("s2"), 210L)
  unwrap_ok(
    insert_tool_proposal(home, foo_v2, tool_build_row("b", foo_v2, 210L)),
    "foo v2",
  )
  unwrap_ok(
    activate_tool(
      home,
      foo_v2.id,
      grant_id("b"),
      "shared",
      "alice",
      "operator",
      "{}",
      220L,
    ),
    "activate foo v2",
  )
  let v2_grants = raw_grant_rows(db.handle, foo_v2.id)
  assert_eq(v2_grants.length(), 1)
  expect_none(v2_grants[0].revoked_at, "v2 grant live")
  let v1_grants = raw_grant_rows(db.handle, tool_a.id)
  assert_eq(v1_grants.length(), 1)
  assert_eq(
    expect_some(v1_grants[0].revoked_at, "v1 grant stays revoked"),
    200L,
  )
  assert_eq(unwrap_ok(count_live_tools(home), "live count"), 2L)
  // An active row without a live grant (auto-inserted active) can still be revoked.
  let tool_n = {
    ..tool_row("n", "no-grant", "1.0.0", "shared", None, 230L),
    status: "active",
    activated_at: Some(230L),
  }
  unwrap_ok(
    insert_tool_proposal(home, tool_n, tool_build_row("n", tool_n, 230L)),
    "insert active n",
  )
  unwrap_ok(revoke_tool(home, tool_n.id, 240L), "revoke n")
  let n = expect_some(unwrap_ok(get_tool(home, tool_n.id), "n"), "n")
  assert_eq(n.status, "revoked")
  assert_eq(expect_some(n.revoked_at, "n revoked_at"), 240L)
  assert_eq(raw_grant_rows(db.handle, tool_n.id).length(), 0)
}

///|
test "tools: control events are append-only and read back in sequence order" {
  let home = make_home("tools-events")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let tool = tool_row("a", "evt-tool", "1.0.0", "session", Some("s1"), 100L)
  unwrap_ok(
    append_control_event(
      home,
      "session:s1",
      "tool_propose_denied",
      None,
      None,
      "{\"reason\":\"bad manifest\"}",
      10L,
    ),
    "event 1",
  )
  unwrap_ok(
    append_control_event(
      home,
      "auto",
      "tool_proposed",
      Some(tool.id),
      Some("s1"),
      "{}",
      11L,
    ),
    "event 2",
  )
  unwrap_ok(
    append_control_event(
      home,
      "alice",
      "tool_granted",
      Some(tool.id),
      None,
      "{\"note\":\"caf\\u00e9 \\\"quoted\\\"\"}",
      12L,
    ),
    "event 3",
  )
  // Events do not require an existing tool (denied proposals have no tool row).
  unwrap_ok(
    append_control_event(
      home,
      "session:s1",
      "tool_propose_denied",
      Some("tl_unknown"),
      Some("s1"),
      "{}",
      13L,
    ),
    "event 4",
  )
  let events = unwrap_ok(list_control_events(home), "list events")
  assert_eq(events.length(), 4)
  assert_eq(events[0].seq, 1L)
  assert_eq(events[0].ts, 10L)
  assert_eq(events[0].actor, "session:s1")
  assert_eq(events[0].action, "tool_propose_denied")
  expect_none(events[0].tool_id, "event1 tool_id")
  expect_none(events[0].session_id, "event1 session_id")
  assert_eq(events[0].detail_json, "{\"reason\":\"bad manifest\"}")
  assert_eq(events[1].seq, 2L)
  assert_eq(expect_some(events[1].tool_id, "event2 tool_id"), tool.id)
  assert_eq(expect_some(events[1].session_id, "event2 session_id"), "s1")
  assert_eq(events[2].seq, 3L)
  assert_eq(events[2].actor, "alice")
  assert_eq(events[2].action, "tool_granted")
  assert_eq(events[2].detail_json, "{\"note\":\"caf\\u00e9 \\\"quoted\\\"\"}")
  expect_none(events[2].session_id, "event3 session_id")
  assert_eq(events[3].seq, 4L)
  assert_eq(expect_some(events[3].tool_id, "event4 tool_id"), "tl_unknown")
  assert_eq(expect_some(events[3].session_id, "event4 session_id"), "s1")
  // Append-only: UPDATE and DELETE are refused by triggers and change nothing.
  let update_error = raw_exec_error(
    db.handle,
    "UPDATE control_events SET action = 'rewritten' WHERE seq = 1",
  )
  check(
    update_error.contains("append-only"),
    "control_events UPDATE should be refused: " + update_error,
  )
  let delete_error = raw_exec_error(
    db.handle,
    "DELETE FROM control_events WHERE seq = 1",
  )
  check(
    delete_error.contains("append-only"),
    "control_events DELETE should be refused: " + delete_error,
  )
  let after = unwrap_ok(list_control_events(home), "after trigger tests")
  assert_eq(after.length(), 4)
  assert_eq(after[0].action, "tool_propose_denied")
  // Reopen: events persist and the next append gets seq 5.
  db.close()
  unwrap_ok(
    append_control_event(home, "alice", "tool_rejected", None, None, "{}", 14L),
    "event 5",
  )
  let db2 = open_ok(home)
  defer db2.close()
  let persisted = unwrap_ok(list_control_events(home), "persisted events")
  assert_eq(persisted.length(), 5)
  assert_eq(persisted[4].seq, 5L)
  assert_eq(persisted[4].action, "tool_rejected")
}

///|
test "tools: failed activation and revocation roll back atomically" {
  let home = make_home("tools-rollback")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  // A pending row that already has a live grant (inconsistent raw state): activation's
  // grant insert hits the partial unique index and the status/scope update rolls back.
  let tool_a = tool_row(
    "a",
    "inconsistent",
    "1.0.0",
    "session",
    Some("s1"),
    100L,
  )
  unwrap_ok(
    insert_tool_proposal(home, tool_a, tool_build_row("a", tool_a, 100L)),
    "propose a",
  )
  assert_eq(raw_insert_grant_row(db.handle, "a", tool_a.id, false), "")
  expect_result_error(
    activate_tool(
      home,
      tool_a.id,
      grant_id("x"),
      "shared",
      "alice",
      "operator",
      "{}",
      200L,
    ),
    "could not activate tool: ",
    "UNIQUE constraint failed: capability_grants.tool_id",
  )
  let a_after = expect_some(unwrap_ok(get_tool(home, tool_a.id), "a"), "a")
  assert_eq(a_after.status, "pending")
  assert_eq(a_after.scope, "session")
  assert_eq(expect_some(a_after.session_id, "a session"), "s1")
  expect_none(a_after.activated_at, "a activated_at")
  let a_grants = raw_grant_rows(db.handle, tool_a.id)
  assert_eq(a_grants.length(), 1)
  assert_eq(a_grants[0].id, grant_id("a"))
  expect_none(a_grants[0].revoked_at, "original grant untouched")
  // A failure while revoking the grant must roll back the tool's status/revoked_at too.
  let tool_b = tool_row(
    "b",
    "revoke-blocked",
    "1.0.0",
    "session",
    Some("s1"),
    110L,
  )
  unwrap_ok(
    insert_tool_proposal(home, tool_b, tool_build_row("b", tool_b, 110L)),
    "propose b",
  )
  unwrap_ok(
    activate_tool(
      home,
      tool_b.id,
      grant_id("b"),
      "session",
      "alice",
      "operator",
      "{}",
      210L,
    ),
    "activate b",
  )
  raw_exec_ok(
    db.handle,
    "CREATE TRIGGER block_grant_revoke BEFORE UPDATE ON capability_grants WHEN NEW.revoked_at IS NOT NULL BEGIN SELECT RAISE(ABORT, 'grant revoke blocked'); END",
  )
  expect_result_error(
    revoke_tool(home, tool_b.id, 220L),
    "could not revoke tool: ",
    "grant revoke blocked",
  )
  let b_after = expect_some(unwrap_ok(get_tool(home, tool_b.id), "b"), "b")
  assert_eq(b_after.status, "active")
  expect_none(b_after.revoked_at, "b revoked_at after rollback")
  let b_grants = raw_grant_rows(db.handle, tool_b.id)
  assert_eq(b_grants.length(), 1)
  expect_none(b_grants[0].revoked_at, "b grant still live after rollback")
  raw_exec_ok(db.handle, "DROP TRIGGER block_grant_revoke")
  unwrap_ok(revoke_tool(home, tool_b.id, 221L), "revoke b after drop")
  let b_revoked = expect_some(
    unwrap_ok(get_tool(home, tool_b.id), "b revoked"),
    "b",
  )
  assert_eq(b_revoked.status, "revoked")
  assert_eq(expect_some(b_revoked.revoked_at, "b revoked_at"), 221L)
  assert_eq(
    expect_some(
      raw_grant_rows(db.handle, tool_b.id)[0].revoked_at,
      "b grant revoked",
    ),
    221L,
  )
}

///|
test "tools: counts cover pending+active live rows and pending-only rows" {
  let home = make_home("tools-counts")
  defer remove_tree(home)
  let db = open_ok(home)
  defer db.close()
  let p1 = tool_row("a", "p1", "1.0.0", "session", Some("s1"), 100L)
  let p2 = tool_row("b", "p2", "1.0.0", "session", Some("s1"), 110L)
  let act = tool_row("c", "act", "1.0.0", "session", Some("s1"), 120L)
  let rej = tool_row("d", "rej", "1.0.0", "session", Some("s1"), 130L)
  let rev = tool_row("e", "rev", "1.0.0", "session", Some("s1"), 140L)
  unwrap_ok(insert_tool_proposal(home, p1, tool_build_row("a", p1, 100L)), "p1")
  unwrap_ok(insert_tool_proposal(home, p2, tool_build_row("b", p2, 110L)), "p2")
  unwrap_ok(
    insert_tool_proposal(home, act, tool_build_row("c", act, 120L)),
    "act",
  )
  unwrap_ok(
    insert_tool_proposal(home, rej, tool_build_row("d", rej, 130L)),
    "rej",
  )
  unwrap_ok(
    insert_tool_proposal(home, rev, tool_build_row("e", rev, 140L)),
    "rev",
  )
  assert_eq(unwrap_ok(count_live_tools(home), "live all pending"), 5L)
  assert_eq(unwrap_ok(count_pending_tools(home), "pending all"), 5L)
  unwrap_ok(
    activate_tool(
      home,
      act.id,
      grant_id("c"),
      "session",
      "alice",
      "operator",
      "{}",
      150L,
    ),
    "activate act",
  )
  assert_eq(unwrap_ok(count_live_tools(home), "live after activate"), 5L)
  assert_eq(unwrap_ok(count_pending_tools(home), "pending after activate"), 4L)
  unwrap_ok(reject_tool(home, rej.id, 151L), "reject rej")
  assert_eq(unwrap_ok(count_live_tools(home), "live after reject"), 4L)
  assert_eq(unwrap_ok(count_pending_tools(home), "pending after reject"), 3L)
  unwrap_ok(revoke_tool(home, act.id, 152L), "revoke act")
  assert_eq(unwrap_ok(count_live_tools(home), "live after revoke"), 3L)
  assert_eq(unwrap_ok(count_pending_tools(home), "pending after revoke"), 3L)
  unwrap_ok(
    activate_tool(
      home,
      rev.id,
      grant_id("e"),
      "session",
      "alice",
      "operator",
      "{}",
      153L,
    ),
    "activate rev",
  )
  assert_eq(unwrap_ok(count_live_tools(home), "live after revoke pending"), 3L)
  assert_eq(
    unwrap_ok(count_pending_tools(home), "pending after revoke pending"),
    2L,
  )
  unwrap_ok(revoke_tool(home, rev.id, 154L), "revoke rev")
  assert_eq(unwrap_ok(count_live_tools(home), "live final"), 2L)
  assert_eq(unwrap_ok(count_pending_tools(home), "pending final"), 2L)
}
