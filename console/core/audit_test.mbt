// Black-box tests for the console's append-only action audit (ported from
// console_audit.rs), including JSON escaping and nested home creation.

///|
fn read_audit(home : String) -> String raise {
  @fs.read_file_to_string(home + "/" + @core.CONSOLE_AUDIT_FILE) catch {
    @fs.IOError(message) => fail("could not read the audit file: " + message)
  }
}

///|
fn audit_lines(text : String) -> Array[String] {
  let lines : Array[String] = []
  for line in text.split("\n") {
    if line.length() > 0 {
      lines.push(line.to_owned())
    }
  }
  lines
}

///|
test "audit: entries are appended one per line with the documented fields" {
  let home = temp_dir("audit")
  defer cleanup(home)

  @core.record(home, "alice", @core.ACTION_LAUNCH, "s1", true)
  @core.record(home, "bob", @core.ACTION_MESSAGE, "s1", false)

  let text = read_audit(home)
  let lines = audit_lines(text)
  assert_eq(lines.length(), 2)

  // The field order is part of the documented format: ts, user, action, session, ok.
  assert_eq(lines[0].has_prefix("{\"ts\":"), true)
  let positions : Array[Int32] = []
  for field in ["\"ts\"", "\"user\"", "\"action\"", "\"session\"", "\"ok\""] {
    match lines[0].find(field) {
      Some(index) => positions.push(index)
      None => fail("missing " + field + " in " + lines[0])
    }
  }
  assert_eq(positions[0] < positions[1], true)
  assert_eq(positions[1] < positions[2], true)
  assert_eq(positions[2] < positions[3], true)
  assert_eq(positions[3] < positions[4], true)

  // It is valid JSON with the documented values.
  let first = @json.parse(lines[0]) catch {
    _ => fail("audit line is not JSON")
  }
  match first {
    @json.Json::Object(map) => {
      assert_eq(map.get("user"), Some(@json.Json::string("alice")))
      assert_eq(map.get("action"), Some(@json.Json::string("launch")))
      assert_eq(map.get("session"), Some(@json.Json::string("s1")))
      assert_eq(map.get("ok"), Some(@json.Json::boolean(true)))
      match map.get("ts") {
        Some(@json.Json::Number(ts, ..)) => assert_eq(ts > 0.0, true)
        _ => fail("ts is not a number")
      }
    }
    _ => fail("audit line is not a JSON object")
  }

  let second = @json.parse(lines[1]) catch {
    _ => fail("second audit line is not JSON")
  }
  match second {
    @json.Json::Object(map) => {
      assert_eq(map.get("ok"), Some(@json.Json::boolean(false)))
      assert_eq(map.get("user"), Some(@json.Json::string("bob")))
    }
    _ => fail("second audit line is not a JSON object")
  }
}

///|
test "audit: caller values are JSON-escaped, so a newline cannot forge a record" {
  let home = temp_dir("audit-escape")
  defer cleanup(home)

  // Values are validated upstream, but even an unvalidated value must stay one JSON string
  // on one line.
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
  let text = read_audit(home)
  let lines = audit_lines(text)
  assert_eq(lines.length(), 1)
  let parsed = @json.parse(lines[0]) catch {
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
  let lines = audit_lines(read_audit(home))
  assert_eq(lines.length(), 1)
}
