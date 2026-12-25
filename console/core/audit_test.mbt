// Black-box tests for the console's append-only action audit (ported from
// console_audit.rs), including JSON escaping, nested home creation and the DB rows.
// Append-only immutability (UPDATE/DELETE triggers) is enforced by `console/db` and
// covered by its own tests; this file asserts the rows the console writes.

///|
fn open_audit_db(home : String) -> @db.ControlDb raise {
  match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => fail("could not open the console DB: " + error)
  }
}

///|
fn audit_rows(home : String) -> Array[@db.AuditRow] raise {
  let db = open_audit_db(home)
  defer db.close()
  match db.list_audit() {
    Ok(rows) => rows
    Err(error) => fail("could not list the audit rows: " + error)
  }
}

///|
test "audit: entries are appended as rows with the documented fields" {
  let home = temp_dir("audit")
  defer cleanup(home)

  @core.record(home, "alice", @core.ACTION_LAUNCH, "s1", true)
  @core.record(home, "bob", @core.ACTION_MESSAGE, "s1", false)

  let rows = audit_rows(home)
  assert_eq(rows.length(), 2)
  assert_eq(rows[0].user, "alice")
  assert_eq(rows[0].action, "launch")
  assert_eq(rows[0].session, "s1")
  assert_eq(rows[0].ok, true)
  assert_eq(rows[0].ts > 0L, true)
  assert_eq(rows[0].seq < rows[1].seq, true)
  assert_eq(rows[1].user, "bob")
  assert_eq(rows[1].action, "message")
  assert_eq(rows[1].session, "s1")
  assert_eq(rows[1].ok, false)
  assert_eq(rows[1].ts > 0L, true)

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
test "audit: caller values are stored verbatim and JSON escaping cannot forge a record" {
  let home = temp_dir("audit-escape")
  defer cleanup(home)

  // Values are validated upstream, but even an unvalidated value must stay one value
  // (typed SQLite columns, and one escaped JSON string in the pure serializer).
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
  let rows = audit_rows(home)
  assert_eq(rows.length(), 1)
  assert_eq(rows[0].user, "a\"b\\c\nd")
  assert_eq(rows[0].ts, 42L)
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
test "audit: append creates the home directory when it does not exist" {
  let root = temp_dir("audit-nested")
  defer cleanup(root)
  let home = root + "/nested/deep"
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
  let rows = audit_rows(home)
  assert_eq(rows.length(), 1)
  assert_eq(rows[0].action, "stop")
  assert_eq(rows[0].ts, 1L)
}

///|
test "audit: the eleven action constants keep their documented wire values" {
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
}

///|
test "audit: optional detail is stored on the row, defaults empty and keeps the legacy line shape" {
  let home = temp_dir("audit-detail")
  defer cleanup(home)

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

  let rows = audit_rows(home)
  assert_eq(rows.length(), 3)
  assert_eq(rows[0].detail, "{\"name\":\"p1\"}")
  assert_eq(rows[1].detail, "")
  assert_eq(
    rows[2].detail,
    "{\"id\":\"sec_1\",\"kind\":\"api_key\",\"label\":\"label\"}",
  )
  // The pure pre-SQLite line serializer is unchanged: detail is a DB column, not part of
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
