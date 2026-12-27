///|
/// Whitebox tests for the durable MCP catalog file store (ADR 0037 Phase 3): recursive
/// directory creation and writes for the global and per-session catalogs, overwrite
/// behavior, the raw session-id listing (`.json` stripped, invalid names kept raw for core
/// to reject), missing/non-directory listing as empty, and the pre-port error text shapes
/// (`cannot create the MCP catalog directory: ...`, `cannot write the MCP catalog: ...`,
/// `cannot write the MCP catalog for session "...": ...`).
///
/// The core-side validation, dedupe/sort and rewrite ordering are exercised by the server
/// catalog tests (`mcp_reload_wbtest`, `registries_wbtest`, `tool_control_wbtest`) through
/// the installed port; these tests pin the file store the port calls.

///|
fn mcp_catalog_json_global() -> @json.Json {
  @json.Json::object({
    "session_id": @json.Json::string(""),
    "servers": @json.Json::array([]),
  })
}

///|
fn mcp_catalog_json_session(session_id : String) -> @json.Json {
  @json.Json::object({
    "session_id": @json.Json::string(session_id),
    "servers": @json.Json::array([
      @json.Json::object({
        "name": @json.Json::string("echo"),
        "url": @json.Json::string("http://127.0.0.1:9876/mcp"),
        "tools": @json.Json::array([]),
      }),
    ]),
  })
}

///|
fn mcp_catalog_read_text(path : String) -> String {
  @utf8.decode(read_fixture(path)) catch {
    _ => abort("catalog is not valid UTF-8: " + path)
  }
}

///|
test "mcp catalog sink: writes global and session catalogs, creating directories recursively and overwriting" {
  let root = fixture_root("mcp-catalog-write")
  defer cleanup_tree(root)
  // The home does not exist yet: the store must create `<home>/mcp` and
  // `<home>/mcp/catalogs` recursively.
  let home = root + "/nested/home"
  let sink = mcp_catalog_sink()

  let global = mcp_catalog_json_global()
  match (sink.write_catalog)(home, global) {
    Ok(_) => ()
    Err(error) => fail("write_catalog failed: " + error)
  }
  assert_eq(
    mcp_catalog_read_text(home + "/mcp/catalog.json"),
    global.stringify(),
  )
  assert_eq(list_dir_sorted(home + "/mcp"), ["catalog.json"])

  let session_a = mcp_catalog_json_session("session-a")
  match (sink.write_session_catalog)(home, "session-a", session_a) {
    Ok(_) => ()
    Err(error) => fail("write_session_catalog failed: " + error)
  }
  assert_eq(
    mcp_catalog_read_text(home + "/mcp/catalogs/session-a.json"),
    session_a.stringify(),
  )
  assert_eq(list_dir_sorted(home + "/mcp/catalogs"), ["session-a.json"])

  // A second session writes its own file without disturbing the first, and a new global
  // catalog replaces the old contents.
  let session_b = mcp_catalog_json_session("session-b")
  match (sink.write_session_catalog)(home, "session-b", session_b) {
    Ok(_) => ()
    Err(error) => fail("write_session_catalog failed: " + error)
  }
  let global_updated = @json.Json::object({
    "session_id": @json.Json::string(""),
    "servers": @json.Json::array([
      @json.Json::object({ "name": @json.Json::string("echo") }),
    ]),
  })
  match (sink.write_catalog)(home, global_updated) {
    Ok(_) => ()
    Err(error) => fail("write_catalog overwrite failed: " + error)
  }
  assert_eq(
    mcp_catalog_read_text(home + "/mcp/catalog.json"),
    global_updated.stringify(),
  )
  // The old global content is gone, not appended.
  assert_true(
    !mcp_catalog_read_text(home + "/mcp/catalog.json").contains(
      "\"servers\":[]",
    ),
  )
  assert_eq(
    mcp_catalog_read_text(home + "/mcp/catalogs/session-a.json"),
    session_a.stringify(),
  )
  assert_eq(
    mcp_catalog_read_text(home + "/mcp/catalogs/session-b.json"),
    session_b.stringify(),
  )
  assert_eq(list_dir_sorted(home + "/mcp/catalogs"), [
    "session-a.json", "session-b.json",
  ])
}

///|
test "mcp catalog sink: raw session ids strip .json from catalogs, keep invalid names raw, and missing dirs list empty" {
  let sink = mcp_catalog_sink()

  // Neither `<home>/mcp/catalogs` nor `<home>/sessions` exists: empty, no error.
  let empty_home = fixture_root("mcp-catalog-list-empty")
  defer cleanup_tree(empty_home)
  assert_eq((sink.list_session_ids)(empty_home).length(), 0)

  // A regular file where each directory would be is not traversed: empty, matching the
  // previous lstat-based reader.
  let blocked_home = fixture_root("mcp-catalog-list-blocked")
  defer cleanup_tree(blocked_home)
  write_fixture(blocked_home, "mcp/catalogs", "not a directory")
  write_fixture(blocked_home, "sessions", "not a directory")
  assert_eq((sink.list_session_ids)(blocked_home).length(), 0)

  // Only the catalog directory contributes `.json` names; only the sessions directory
  // contributes its raw entries. Invalid session ids (a leading dot, a dot-dot substring,
  // a space) stay raw for core to validate; non-`.json` catalog files are skipped.
  let home = fixture_root("mcp-catalog-list-raw")
  defer cleanup_tree(home)
  write_fixture(home, "mcp/catalogs/alpha.json", "{}")
  write_fixture(home, "mcp/catalogs/beta.json.json", "{}")
  write_fixture(home, "mcp/catalogs/bad name.json", "{}")
  write_fixture(home, "mcp/catalogs/notes.txt", "{}")
  write_fixture(home, "mcp/catalogs/dup.json", "{}")
  ensure_dir(home + "/sessions/gamma")
  ensure_dir(home + "/sessions/.hidden")
  ensure_dir(home + "/sessions/dup")
  write_fixture(home, "sessions/with.json", "{}")
  write_fixture(home, "sessions/bad..name", "{}")

  let listed = (sink.list_session_ids)(home)
  listed.sort()
  let expected : Array[String] = [
    "alpha", "beta.json", "bad name", "dup", "dup", "gamma", ".hidden", "with.json",
    "bad..name",
  ]
  expected.sort()
  assert_eq(listed, expected)

  // Either directory alone is enough; the other may be absent.
  let catalogs_only = fixture_root("mcp-catalog-list-catalogs-only")
  defer cleanup_tree(catalogs_only)
  write_fixture(catalogs_only, "mcp/catalogs/only-one.json", "{}")
  assert_eq((sink.list_session_ids)(catalogs_only), ["only-one"])

  let sessions_only = fixture_root("mcp-catalog-list-sessions-only")
  defer cleanup_tree(sessions_only)
  ensure_dir(sessions_only + "/sessions/only-session")
  assert_eq((sink.list_session_ids)(sessions_only), ["only-session"])
}

///|
test "mcp catalog sink: durable write failures keep the pre-port error text shapes" {
  let sink = mcp_catalog_sink()
  let global = mcp_catalog_json_global()
  let session = mcp_catalog_json_session("s1")

  // A regular file where the home directory would be makes directory creation fail; both
  // writers report the create-directory shape.
  let blocked_root = fixture_root("mcp-catalog-err-create")
  defer cleanup_tree(blocked_root)
  write_fixture(blocked_root, "blocker", "file")
  let blocked_home = blocked_root + "/blocker"
  match (sink.write_catalog)(blocked_home, global) {
    Ok(_) => fail("write_catalog into a file path must fail")
    Err(error) => {
      assert_true(
        error.has_prefix("cannot create the MCP catalog directory: "),
        msg="create error prefix: " + error,
      )
      assert_true(
        error.length() > "cannot create the MCP catalog directory: ".length(),
      )
    }
  }
  match (sink.write_session_catalog)(blocked_home, "s1", session) {
    Ok(_) => fail("write_session_catalog into a file path must fail")
    Err(error) =>
      assert_true(
        error.has_prefix("cannot create the MCP catalog directory: "),
        msg="create error prefix: " + error,
      )
  }

  // A directory where the catalog file belongs makes the write fail; the global and
  // per-session writers keep their distinct message shapes and quote the session id.
  let global_root = fixture_root("mcp-catalog-err-global")
  defer cleanup_tree(global_root)
  ensure_dir(global_root + "/mcp/catalog.json")
  match (sink.write_catalog)(global_root, global) {
    Ok(_) => fail("write_catalog over a directory must fail")
    Err(error) =>
      assert_true(
        error.has_prefix("cannot write the MCP catalog: "),
        msg="global write error prefix: " + error,
      )
  }

  let session_root = fixture_root("mcp-catalog-err-session")
  defer cleanup_tree(session_root)
  ensure_dir(session_root + "/mcp/catalogs/s1.json")
  match (sink.write_session_catalog)(session_root, "s1", session) {
    Ok(_) => fail("write_session_catalog over a directory must fail")
    Err(error) =>
      assert_true(
        error.has_prefix("cannot write the MCP catalog for session \"s1\": "),
        msg="session write error prefix: " + error,
      )
  }
}
