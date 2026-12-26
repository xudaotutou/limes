// Black-box tests for the console's append-only action audit: the entry shape, the pure
// JSON serializer, the action vocabulary, the composition-time audit-sink port and its
// predictable no-sink behavior. The SQLite `console_audit` rows written by the installed
// sink (including `detail`, nested home creation and append-only triggers) are covered by
// the server audit-sink tests and `console/db` tests.

///|
/// A minimal in-memory sink: captures each forwarded append and reports `<home>/console.db`
/// as its store path.
fn audit_capture_sink(
  homes : Array[String],
  entries : Array[@core.ConsoleAuditEntry],
  details : Array[String],
) -> @core.ConsoleAuditSink {
  @core.ConsoleAuditSink::{
    append: fn(home, entry, detail) {
      homes.push(home)
      entries.push(entry)
      details.push(detail)
      Ok(())
    },
    store_path: fn(home) { home + "/console.db" },
  }
}

///|
test "audit: entries are forwarded through the installed sink with the documented fields" {
  let home = temp_dir("audit")
  defer cleanup(home)
  let homes : Array[String] = []
  let entries : Array[@core.ConsoleAuditEntry] = []
  let details : Array[String] = []
  @core.install_audit_sink(audit_capture_sink(homes, entries, details))
  defer @core.clear_audit_sink()

  @core.record(home, "alice", @core.ACTION_LAUNCH, "s1", true)
  @core.record(home, "bob", @core.ACTION_MESSAGE, "s1", false)

  assert_eq(entries.length(), 2)
  assert_eq(homes[0], home)
  assert_eq(homes[1], home)
  assert_eq(entries[0].user, "alice")
  assert_eq(entries[0].action, "launch")
  assert_eq(entries[0].session, "s1")
  assert_eq(entries[0].ok, true)
  assert_eq(entries[0].ts > 0UL, true)
  assert_eq(entries[1].user, "bob")
  assert_eq(entries[1].action, "message")
  assert_eq(entries[1].session, "s1")
  assert_eq(entries[1].ok, false)
  assert_eq(entries[1].ts > 0UL, true)
  assert_eq(entries[1].ts >= entries[0].ts, true)
  assert_eq(details[0], "")
  assert_eq(details[1], "")

  // The legacy JSONL file is no longer written by the console.
  assert_eq(@fs.path_exists(home + "/" + @core.CONSOLE_AUDIT_FILE), false)

  // The pure serializer still documents the field order: ts, user, action, session, ok.
  let line = @core.ConsoleAuditEntry::{
    ts: 42UL,
    user: "alice",
    action: "launch",
    session: "s1",
    ok: true,
  }.to_json_line()
  assert_eq(line.has_prefix("{\"ts\":"), true)
  let positions : Array[Int32] = []
  for field in ["\"ts\"", "\"user\"", "\"action\"", "\"session\"", "\"ok\""] {
    match line.find(field) {
      Some(index) => positions.push(index)
      None => fail("missing " + field + " in " + line)
    }
  }
  assert_eq(positions[0] < positions[1], true)
  assert_eq(positions[1] < positions[2], true)
  assert_eq(positions[2] < positions[3], true)
  assert_eq(positions[3] < positions[4], true)
  let first = @json.parse(line) catch { _ => fail("audit line is not JSON") }
  match first {
    @json.Json::Object(map) => {
      assert_eq(map.get("user"), Some(@json.Json::string("alice")))
      assert_eq(map.get("action"), Some(@json.Json::string("launch")))
      assert_eq(map.get("session"), Some(@json.Json::string("s1")))
      assert_eq(map.get("ok"), Some(@json.Json::boolean(true)))
      assert_eq(map.get("ts"), Some(@json.Json::number(42.0)))
    }
    _ => fail("audit line is not a JSON object")
  }
}

///|
test "audit: caller values are forwarded verbatim and JSON escaping cannot forge a record" {
  let home = temp_dir("audit-escape")
  defer cleanup(home)
  let homes : Array[String] = []
  let entries : Array[@core.ConsoleAuditEntry] = []
  let details : Array[String] = []
  @core.install_audit_sink(audit_capture_sink(homes, entries, details))
  defer @core.clear_audit_sink()

  // Values are validated upstream, but even an unvalidated value must stay one value
  // (typed entries, and one escaped JSON string in the pure serializer).
  let entry : @core.ConsoleAuditEntry = {
    ts: 42UL,
    user: "a\"b\\c\nd",
    action: "message",
    session: "s1",
    ok: true,
  }
  match @core.append(home, entry) {
    Ok(_) => ()
    Err(error) => fail("append failed: " + error)
  }
  assert_eq(entries.length(), 1)
  assert_eq(homes[0], home)
  assert_eq(entries[0].user, "a\"b\\c\nd")
  assert_eq(entries[0].ts, 42UL)
  assert_eq(details[0], "")
  let line = entry.to_json_line()
  assert_eq(line.contains("\n"), false)
  let parsed = @json.parse(line) catch {
    _ => fail("escaped audit line is not JSON")
  }
  match parsed {
    @json.Json::Object(map) => {
      assert_eq(map.get("user"), Some(@json.Json::string("a\"b\\c\nd")))
      assert_eq(map.get("ts"), Some(@json.Json::number(42.0)))
    }
    _ => fail("escaped audit line is not an object")
  }
  assert_eq(@core.json_escape("tab\there"), "tab\\there")
}

///|
test "audit: append fails predictably and record warns without an installed sink" {
  let home = temp_dir("audit-no-sink")
  defer cleanup(home)
  @core.clear_audit_sink()
  let entry : @core.ConsoleAuditEntry = {
    ts: 1UL,
    user: "alice",
    action: @core.ACTION_STOP,
    session: "s1",
    ok: true,
  }
  match @core.append(home, entry) {
    Ok(_) => fail("append must fail without an installed sink")
    Err(error) => assert_true(error.contains("audit sink is not installed"))
  }
  // `record` stays best-effort: a missing sink is a warning, never a failed call or a
  // legacy JSONL write.
  @core.record(home, "alice", @core.ACTION_STOP, "s1", true)
  assert_eq(@fs.path_exists(home + "/" + @core.CONSOLE_AUDIT_FILE), false)

  // A failing sink is likewise best-effort for `record`, while `append` surfaces the error.
  @core.install_audit_sink(@core.ConsoleAuditSink::{
    append: fn(_home, _entry, _detail) { Err("store unavailable") },
    store_path: fn(home) { home + "/console.db" },
  })
  defer @core.clear_audit_sink()
  @core.record(home, "alice", @core.ACTION_STOP, "s1", true)
  match @core.append(home, entry) {
    Ok(_) => fail("append must surface the sink error")
    Err(error) => assert_eq(error, "store unavailable")
  }
}

///|
test "audit: the 25 action constants keep their documented wire values" {
  assert_eq(@core.ACTION_LAUNCH, "launch")
  assert_eq(@core.ACTION_STOP, "stop")
  assert_eq(@core.ACTION_MESSAGE, "message")
  assert_eq(@core.ACTION_ATTACH, "attach")
  assert_eq(@core.ACTION_ARTIFACT_PIN, "artifact_pin")
  assert_eq(@core.ACTION_ARTIFACT_DOWNLOAD, "artifact_download")
  assert_eq(@core.ACTION_HUMAN_FILE, "human_file")
  assert_eq(@core.ACTION_GIT_PUSH, "git_push")
  assert_eq(@core.ACTION_PROJECT_CREATE, "project_create")
  assert_eq(@core.ACTION_PROJECT_UPDATE, "project_update")
  assert_eq(@core.ACTION_PROJECT_DELETE, "project_delete")
  assert_eq(@core.ACTION_PROVIDER_CREATE, "provider_create")
  assert_eq(@core.ACTION_PROVIDER_UPDATE, "provider_update")
  assert_eq(@core.ACTION_PROVIDER_DELETE, "provider_delete")
  assert_eq(@core.ACTION_MCP_SERVER_CREATE, "mcp_server_create")
  assert_eq(@core.ACTION_MCP_SERVER_UPDATE, "mcp_server_update")
  assert_eq(@core.ACTION_MCP_SERVER_DELETE, "mcp_server_delete")
  assert_eq(@core.ACTION_SKILL_IMPORT, "skill_import")
  assert_eq(@core.ACTION_SKILL_UPDATE, "skill_update")
  assert_eq(@core.ACTION_SKILL_DELETE, "skill_delete")
  assert_eq(@core.ACTION_SECRET_SET, "secret_set")
  assert_eq(@core.ACTION_SECRET_DELETE, "secret_delete")
  assert_eq(@core.ACTION_TOOLHOST_START, "toolhost_start")
  assert_eq(@core.ACTION_TOOLHOST_STOP, "toolhost_stop")
  assert_eq(@core.ACTION_TOOLHOST_RESTART, "toolhost_restart")
}

///|
test "audit: optional detail is forwarded, defaults empty and keeps the legacy line shape" {
  let home = temp_dir("audit-detail")
  defer cleanup(home)
  let homes : Array[String] = []
  let entries : Array[@core.ConsoleAuditEntry] = []
  let details : Array[String] = []
  @core.install_audit_sink(audit_capture_sink(homes, entries, details))
  defer @core.clear_audit_sink()

  @core.record(
    home,
    "person",
    @core.ACTION_PROVIDER_CREATE,
    "",
    true,
    detail="{\"name\":\"p1\"}",
  )
  @core.record(home, "person", @core.ACTION_LAUNCH, "s1", true)
  match
    @core.append(
      home,
      {
        ts: 7UL,
        user: "alice",
        action: @core.ACTION_SECRET_SET,
        session: "",
        ok: false,
      },
      detail="{\"id\":\"sec_1\",\"kind\":\"api_key\",\"label\":\"label\"}",
    ) {
    Ok(_) => ()
    Err(error) => fail("append with detail failed: " + error)
  }

  assert_eq(entries.length(), 3)
  assert_eq(details[0], "{\"name\":\"p1\"}")
  assert_eq(details[1], "")
  assert_eq(
    details[2],
    "{\"id\":\"sec_1\",\"kind\":\"api_key\",\"label\":\"label\"}",
  )
  assert_eq(entries[2].ts, 7UL)
  // The pure pre-SQLite line serializer is unchanged: detail is a store column, not part of
  // the historical JSONL shape.
  let line = @core.ConsoleAuditEntry::{
    ts: 42UL,
    user: "alice",
    action: "launch",
    session: "s1",
    ok: true,
  }.to_json_line()
  assert_eq(line.contains("detail"), false)
  assert_eq(
    line, "{\"ts\":42,\"user\":\"alice\",\"action\":\"launch\",\"session\":\"s1\",\"ok\":true}",
  )
}
