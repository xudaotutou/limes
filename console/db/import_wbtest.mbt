///|
/// Whitebox tests for the one-time legacy importer: JSONL launches/audit (torn and
/// invalid lines skipped), legacy `files/<session>/{sources,artifacts}.json`, invalid
/// session names, decoys under `sessions/`, `.imported` renames and rename warnings,
/// re-import prevention, and failure/rollback/retry semantics.

///|
fn source_entry_json(
  id : String,
  path : String,
  bytes : Int64,
  created_at : Int64,
) -> String {
  "{\"id\":\"" +
  id +
  "\",\"kind\":\"upload\",\"title\":\"t\",\"path\":\"" +
  path +
  "\",\"bytes\":" +
  bytes.to_string() +
  ",\"sha256\":\"h\",\"original_name\":\"n\",\"created_at\":" +
  created_at.to_string() +
  "}"
}

///|
fn sources_doc_json(
  session : String,
  mode : String,
  entries : Array[String],
) -> String {
  "{\"version\":1,\"session\":\"" +
  session +
  "\",\"mode\":\"" +
  mode +
  "\",\"sources\":[" +
  entries.join(",") +
  "]}"
}

///|
fn artifact_entry_json(
  id : String,
  path : String,
  from : String,
  created_at : Int64,
) -> String {
  "{\"id\":\"" +
  id +
  "\",\"title\":\"t\",\"path\":\"" +
  path +
  "\",\"bytes\":4,\"sha256\":\"h\",\"from\":\"" +
  from +
  "\",\"created_at\":" +
  created_at.to_string() +
  "}"
}

///|
fn artifacts_doc_json(session : String, entries : Array[String]) -> String {
  "{\"version\":1,\"session\":\"" +
  session +
  "\",\"artifacts\":[" +
  entries.join(",") +
  "]}"
}

///|
fn audit_line_json(
  ts : Int64,
  user : String,
  action : String,
  session : String,
  ok : Bool,
) -> String {
  "{\"ts\":" +
  ts.to_string() +
  ",\"user\":\"" +
  user +
  "\",\"action\":\"" +
  action +
  "\",\"session\":\"" +
  session +
  "\",\"ok\":" +
  (if ok { "true" } else { "false" }) +
  "}"
}

///|
test "import: launches and audit JSONL are imported once, torn lines skipped and files renamed" {
  let home = make_home("import-jsonl")
  defer remove_tree(home)
  let l1 = launch_json(100L, "s1", Some("req-1"))
  let l2 = "{\"ts\":101,\"session\":\"s2\",\"backend\":\"k8s\",\"task\":\"t2\",\"containers\":[\"c2\"],\"request_id\":null}"
  let l3 = "{\"ts\":102,\"session\":\"s1\",\"request_id\":\"req-1\",\"stopped_at\":103}"
  let l4 = "{\"ts\":10,\"session\":\"s-minimal\"}"
  let l_nr = "{\"ts\":104,\"session\":\"s-nr\",\"request_id\":7}"
  let launches_text = l1 +
    "\n" +
    "{\"ts\":999,\"session\":\"torn\"\n" +
    "\n" +
    "not json\n" +
    "{\"session\":\"no-ts\"}\n" +
    "{\"ts\":\"not-an-int\",\"session\":\"bad-ts\"}\n" +
    "{\"ts\":5}\n" +
    l2 +
    "\r\n" +
    l3 +
    "\n" +
    l4 +
    "\n" +
    l_nr +
    "\n"
  let a1 = audit_line_json(100L, "alice", "launch", "s1", true)
  let a2 = audit_line_json(4294967296L, "bob", "message", "s1", false)
  let audit_text = a1 +
    "\n" +
    "{\"ts\":1,\"user\":\"x\"}\n" +
    "not json\n" +
    "{\"ts\":2,\"user\":\"u\",\"action\":\"a\",\"session\":\"s\",\"ok\":\"yes\"}\n" +
    a2 +
    "\n" +
    "{\"ts\":3,\"user\":\"u\",\"action\":\"a\",\"session\":\"s\",\"ok\":true"
  write_file(join_path(home, "launches.jsonl"), launches_text)
  write_file(join_path(home, "console-audit.jsonl"), audit_text)

  let db = open_ok(home)
  let log = match db.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log.length(), 5)
  assert_eq(log[0], l1)
  assert_eq(log[1], l2)
  assert_eq(log[2], l3)
  assert_eq(log[3], l4)
  assert_eq(log[4], l_nr)
  // Newest row per session, and request_id (including stop copies).
  let s1 = match db.current_launch_json("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(s1, "s1 current"), l3)
  let s2 = match db.current_launch_json("s2") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(s2, "s2 current"), l2)
  let s_min = match db.current_launch_json("s-minimal") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(s_min, "s-minimal current"), l4)
  let torn = match db.current_launch_json("torn") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(torn, "torn line must not be imported")
  let found = match db.find_launch_json_by_request_id("req-1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(found, "req-1"), l3)
  let non_string = match db.find_launch_json_by_request_id("7") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(non_string, "non-string request_id")
  let audits = match db.list_audit() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(audits.length(), 2)
  assert_eq(audits[0].ts, 100L)
  assert_eq(audits[0].user, "alice")
  assert_eq(audits[0].action, "launch")
  assert_eq(audits[0].session, "s1")
  assert_eq(audits[0].ok, true)
  assert_eq(audits[1].ts, 4294967296L)
  assert_eq(audits[1].user, "bob")
  assert_eq(audits[1].action, "message")
  assert_eq(audits[1].ok, false)
  // meta flag is set.
  let flag = raw_text_bind(db.handle, "SELECT value FROM meta WHERE key = ?", [
    Bind::Text("legacy_imported"),
  ])
  assert_eq(flag.length(), 1)
  assert_eq(flag[0], "1")
  // Legacy files are renamed to .imported with their original bytes.
  let launches_path = join_path(home, "launches.jsonl")
  let audit_path = join_path(home, "console-audit.jsonl")
  assert_eq(exists(launches_path), false)
  assert_eq(exists(launches_path + ".imported"), true)
  assert_eq(
    read_text_or_fail_import(launches_path + ".imported"),
    launches_text,
  )
  assert_eq(exists(audit_path), false)
  assert_eq(exists(audit_path + ".imported"), true)
  assert_eq(read_text_or_fail_import(audit_path + ".imported"), audit_text)
  db.close()

  // Reopen: nothing is imported twice.
  let db2 = open_ok(home)
  let log2 = match db2.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log2.length(), 5)
  let audits2 = match db2.list_audit() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(audits2.length(), 2)
  db2.close()

  // A legacy file dropped after the flag is set is left alone and not imported.
  let late = launch_json(200L, "late", Some("req-late"))
  write_file(launches_path, late + "\n")
  let db3 = open_ok(home)
  let log3 = match db3.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log3.length(), 5)
  check(!contains_value(log3, late), "late legacy file must not be imported")
  db3.close()
  assert_eq(exists(launches_path), true)
  assert_eq(exists(launches_path + ".imported"), true)
}

///|
fn read_text_or_fail_import(path : String) -> String raise {
  @fs.read_file_to_string(path) catch {
    @fs.IOError(message) => fail("could not read " + path + ": " + message)
  }
}

///|
test "import: legacy file facts import valid sources/artifacts, skip bad entries and decoys" {
  let home = make_home("import-facts")
  defer remove_tree(home)
  let src_a = "src_" + "a".repeat(24)
  let src_b = "src_" + "b".repeat(24)
  let src_c = "src_" + "c".repeat(24)
  let src_d = "src_" + "d".repeat(24)
  let src_e = "src_" + "e".repeat(24)
  let src_f = "src_" + "f".repeat(24)
  let src_decoy = "src_" + "e".repeat(24)
  let art_a = "art_" + "a".repeat(24)
  let art_b = "art_" + "b".repeat(24)
  let art_c = "art_" + "c".repeat(24)
  let art_d = "art_" + "d".repeat(24)
  let art_only = "art_" + "1".repeat(24)
  let art_decoy = "art_" + "e".repeat(24)
  let art_decl = "art_" + "9".repeat(24)
  let s1_entries = [
    source_entry_json(src_a, "sources/a.txt", 3L, 100L),
    source_entry_json("../escape", "sources/evil.txt", 1L, 1L),
    source_entry_json(src_b, "sources/b.txt", 4L, 101L),
    source_entry_json(src_d, "sources/b.txt", 5L, 102L),
    source_entry_json(src_a, "sources/dup.txt", 6L, 103L),
    "{\"id\":\"" +
    src_c +
    "\",\"kind\":\"upload\",\"path\":\"sources/c.txt\",\"bytes\":1,\"sha256\":\"h\",\"original_name\":\"c\",\"created_at\":1}",
    source_entry_json(src_e, "sources/../evil.txt", 1L, 1L),
    source_entry_json(src_f, "sources/f.txt", -1L, 1L),
    "\"not an object\"",
  ]
  let s1_artifacts = [
    artifact_entry_json(art_b, "outputs/b.txt", "pinned", 10L),
    artifact_entry_json(art_a, "outputs/a.txt", "outputs", 20L),
    // Schema v2 allows "declared" for new rows, but the legacy importer is frozen at the
    // v1 readers' rules and must skip it.
    artifact_entry_json(art_decl, "outputs/declared.txt", "declared", 15L),
    artifact_entry_json("art_short", "outputs/x.txt", "outputs", 1L),
    artifact_entry_json(art_c, "outputs/c.txt", "bogus", 1L),
    artifact_entry_json(art_d, "../escape", "outputs", 1L),
    "{\"id\":\"" +
    art_a +
    "1\",\"title\":\"t\",\"path\":\"outputs/y.txt\",\"sha256\":\"h\",\"from\":\"outputs\",\"created_at\":1}",
    artifact_entry_json(art_a, "outputs/dup.txt", "outputs", 1L),
    "\"not an object\"",
  ]
  write_file(
    join_path(home, "files/s1/sources.json"),
    sources_doc_json("s1", "files", s1_entries),
  )
  write_file(
    join_path(home, "files/s1/artifacts.json"),
    artifacts_doc_json("s1", s1_artifacts),
  )
  // Snapshot blobs are left untouched.
  write_file(join_path(home, "files/s1/artifacts/" + art_a + "/a.txt"), "aaaa")
  write_file(join_path(home, "files/s1/artifacts/" + art_b + "/b.txt"), "bbbb")
  // Empty mode session.
  write_file(
    join_path(home, "files/s2/sources.json"),
    sources_doc_json("s2", "empty", []),
  )
  write_file(
    join_path(home, "files/s2/artifacts.json"),
    artifacts_doc_json("s2", []),
  )
  // Artifacts without any sources file: no file_sessions row.
  write_file(
    join_path(home, "files/only-artifacts/artifacts.json"),
    artifacts_doc_json("only-artifacts", [
      artifact_entry_json(art_only, "outputs/only.txt", "outputs", 5L),
    ]),
  )
  // Invalid session directory names are skipped and their files left alone.
  write_file(
    join_path(home, "files/.hidden/sources.json"),
    sources_doc_json(".hidden", "files", [
      source_entry_json(src_c, "sources/h.txt", 1L, 1L),
    ]),
  )
  write_file(
    join_path(home, "files/bad..name/artifacts.json"),
    artifacts_doc_json("bad..name", [
      artifact_entry_json(art_c, "outputs/h.txt", "outputs", 1L),
    ]),
  )
  // Structurally malformed documents are skipped as a whole (still renamed after commit).
  write_file(
    join_path(home, "files/mismatch/sources.json"),
    sources_doc_json("other", "files", [
      source_entry_json(src_d, "sources/m.txt", 1L, 1L),
    ]),
  )
  write_file(
    join_path(home, "files/oldversion/sources.json"),
    "{\"version\":2,\"session\":\"oldversion\",\"mode\":\"files\",\"sources\":[]}",
  )
  // Decoys inside the agent-writable sessions/ record directory are never imported.
  write_file(
    join_path(home, "sessions/s1/sources.json"),
    sources_doc_json("s1", "files", [
      source_entry_json(src_decoy, "sources/decoy.txt", 1L, 1L),
    ]),
  )
  write_file(
    join_path(home, "sessions/s1/artifacts.json"),
    artifacts_doc_json("s1", [
      artifact_entry_json(art_decoy, "outputs/decoy.txt", "outputs", 1L),
    ]),
  )
  let decoy_sources_text = read_text_or_fail_import(
    join_path(home, "sessions/s1/sources.json"),
  )

  let db = open_ok(home)
  // s1: two valid sources in document order, bad entries skipped.
  let sources = match db.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(sources.length(), 2)
  assert_eq(sources[0].id, src_a)
  assert_eq(sources[0].path, "sources/a.txt")
  assert_eq(sources[0].bytes, 3L)
  assert_eq(sources[0].created_at, 100L)
  assert_eq(sources[1].id, src_b)
  assert_eq(sources[1].path, "sources/b.txt")
  // Legacy source rows are uploads: the schema v3 git columns stay NULL.
  expect_none(sources[0].url, "legacy source url")
  expect_none(sources[0].ref, "legacy source ref")
  expect_none(sources[0].commit, "legacy source commit")
  let mode = match db.file_facts_mode("s1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(mode, "s1 mode"), "files")
  // s1 artifacts ordered by created_at then id, bad entries skipped.
  let artifacts = match db.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(artifacts.length(), 2)
  assert_eq(artifacts[0].id, art_b)
  assert_eq(artifacts[0].from, "pinned")
  assert_eq(artifacts[0].created_at, 10L)
  assert_eq(artifacts[1].id, art_a)
  assert_eq(artifacts[1].from, "outputs")
  assert_eq(artifacts[1].created_at, 20L)
  let got = match db.get_artifact("s1", art_a) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  match got {
    Some(row) => assert_eq(row.path, "outputs/a.txt")
    None => fail("imported artifact should be found by get_artifact")
  }
  // Snapshot blobs are untouched.
  assert_eq(
    read_text_or_fail_import(
      join_path(home, "files/s1/artifacts/" + art_a + "/a.txt"),
    ),
    "aaaa",
  )
  assert_eq(
    read_text_or_fail_import(
      join_path(home, "files/s1/artifacts/" + art_b + "/b.txt"),
    ),
    "bbbb",
  )
  // s2: empty mode, no sources, no artifacts.
  let s2_mode = match db.file_facts_mode("s2") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  assert_eq(expect_some(s2_mode, "s2 mode"), "empty")
  let s2_sources = match db.list_sources("s2") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(s2_sources.length(), 0)
  let s2_artifacts = match db.list_artifacts("s2") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(s2_artifacts.length(), 0)
  // Artifacts-only session: artifact imported, no file_sessions row.
  let only_mode = match db.file_facts_mode("only-artifacts") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(only_mode, "only-artifacts mode")
  let only_artifacts = match db.list_artifacts("only-artifacts") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(only_artifacts.length(), 1)
  assert_eq(only_artifacts[0].id, art_only)
  // Invalid session names were skipped.
  let hidden_sources = match db.list_sources(".hidden") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(hidden_sources.length(), 0)
  let hidden_mode = match db.file_facts_mode(".hidden") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  expect_none(hidden_mode, ".hidden mode")
  let bad_artifacts = match db.list_artifacts("bad..name") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(bad_artifacts.length(), 0)
  // Malformed/mismatched/old-version documents imported nothing, but were consumed.
  for session in ["mismatch", "oldversion"] {
    let mode = match db.file_facts_mode(session) {
      Ok(value) => value
      Err(error) => fail(error)
    }
    expect_none(mode, session + " mode")
    let sources = match db.list_sources(session) {
      Ok(values) => values
      Err(error) => fail(error)
    }
    assert_eq(sources.length(), 0)
    assert_eq(
      exists(join_path(home, "files/" + session + "/sources.json")),
      false,
    )
    assert_eq(
      exists(join_path(home, "files/" + session + "/sources.json.imported")),
      true,
    )
  }
  // Invalid session directories keep their legacy files untouched.
  assert_eq(exists(join_path(home, "files/.hidden/sources.json")), true)
  assert_eq(exists(join_path(home, "files/bad..name/artifacts.json")), true)
  // Decoys under sessions/ are untouched and not in the DB.
  let source_ids : Array[String] = []
  for source in sources {
    source_ids.push(source.id)
  }
  check(!contains_value(source_ids, src_decoy), "decoy source imported")
  let artifact_ids : Array[String] = []
  for artifact in artifacts {
    artifact_ids.push(artifact.id)
  }
  check(!contains_value(artifact_ids, art_decoy), "decoy artifact imported")
  check(
    !contains_value(artifact_ids, art_decl),
    "legacy declared artifact must be skipped by the importer",
  )
  assert_eq(
    read_text_or_fail_import(join_path(home, "sessions/s1/sources.json")),
    decoy_sources_text,
  )
  // Consumed legacy fact files are renamed.
  for
    pair in [
      "files/s1/sources.json", "files/s1/artifacts.json", "files/s2/sources.json",
      "files/s2/artifacts.json", "files/only-artifacts/artifacts.json",
    ] {
    assert_eq(exists(join_path(home, pair)), false)
    assert_eq(exists(join_path(home, pair + ".imported")), true)
  }
  // Reopen: rows persist and are not imported twice.
  let log_before = match db.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log_before.length(), 0)
  db.close()
  let db2 = open_ok(home)
  defer db2.close()
  let sources2 = match db2.list_sources("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(sources2.length(), 2)
  let artifacts2 = match db2.list_artifacts("s1") {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(artifacts2.length(), 2)
}

///|
test "import: a fresh home with no legacy files just sets the flag" {
  let home = make_home("import-fresh")
  defer remove_tree(home)
  let db = open_ok(home)
  let flag = raw_text_bind(db.handle, "SELECT value FROM meta WHERE key = ?", [
    Bind::Text("legacy_imported"),
  ])
  assert_eq(flag.length(), 1)
  assert_eq(flag[0], "1")
  let log = match db.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log.length(), 0)
  let audits = match db.list_audit() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(audits.length(), 0)
  db.close()
  // No legacy directory was created by the import pass.
  assert_eq(exists(join_path(home, "files")), false)
  let db2 = open_ok(home)
  defer db2.close()
  assert_eq(
    raw_text_bind(db2.handle, "SELECT value FROM meta WHERE key = ?", [
      Bind::Text("legacy_imported"),
    ]).length(),
    1,
  )
}

///|
test "import: an unreadable legacy path fails the open, leaves the flag unset and retries" {
  let home = make_home("import-io-failure")
  defer remove_tree(home)
  let db_path = control_db_path(home)
  // `files` is a regular file: scanning it fails.
  write_file(join_path(home, "files"), "not a directory")
  let first = open_err(home)
  check(
    first.has_prefix("could not import legacy state into " + db_path + ": "),
    "files-not-dir error: " + first,
  )
  check(first.contains("is not a directory"), "files-not-dir detail: " + first)
  let raw = raw_open_path(db_path)
  let meta = raw_text(
    raw, "SELECT value FROM meta WHERE key = 'legacy_imported'",
  )
  assert_eq(meta.length(), 0)
  raw_close(raw)
  // Replace `files` with a directory, but make launches.jsonl a directory.
  remove_tree(join_path(home, "files"))
  match ensure_dir_all(join_path(home, "launches.jsonl")) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let second = open_err(home)
  check(
    second.has_prefix("could not import legacy state into " + db_path + ": "),
    "launches-dir error: " + second,
  )
  check(
    second.contains("could not read legacy file"),
    "launches-dir detail: " + second,
  )
  let raw2 = raw_open_path(db_path)
  let meta2 = raw_text(
    raw2, "SELECT value FROM meta WHERE key = 'legacy_imported'",
  )
  assert_eq(meta2.length(), 0)
  raw_close(raw2)
  // Fix both and retry: the import now succeeds and marks the flag.
  remove_tree(join_path(home, "launches.jsonl"))
  let line = launch_json(1L, "s1", Some("req-1"))
  write_file(join_path(home, "launches.jsonl"), line + "\n")
  let db = open_ok(home)
  let log = match db.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log.length(), 1)
  assert_eq(log[0], line)
  assert_eq(exists(join_path(home, "launches.jsonl.imported")), true)
  let flag = raw_text_bind(db.handle, "SELECT value FROM meta WHERE key = ?", [
    Bind::Text("legacy_imported"),
  ])
  assert_eq(flag.length(), 1)
  assert_eq(flag[0], "1")
  db.close()
}

///|
test "import: a DB failure mid-import rolls back, leaves the flag unset and retries" {
  let home = make_home("import-db-failure")
  defer remove_tree(home)
  let db_path = control_db_path(home)
  // Pre-create the v1 DB with a trigger that aborts audit inserts, so the audit row
  // fails after launches were already inserted into the same transaction.
  let raw = raw_open_path(db_path)
  raw_exec_ok(raw, schema_v1_sql)
  raw_exec_ok(raw, "PRAGMA user_version = 1")
  raw_exec_ok(
    raw, "CREATE TRIGGER test_abort_audit BEFORE INSERT ON console_audit BEGIN SELECT RAISE(ABORT, 'boom'); END;",
  )
  raw_close(raw)
  let launch_line = launch_json(10L, "s1", Some("req-1"))
  let audit_line = audit_line_json(11L, "alice", "launch", "s1", true)
  write_file(join_path(home, "launches.jsonl"), launch_line + "\n")
  write_file(join_path(home, "console-audit.jsonl"), audit_line + "\n")
  let error = open_err(home)
  check(
    error.has_prefix("could not import legacy state into " + db_path + ": "),
    "db-failure error: " + error,
  )
  check(error.contains("boom"), "db-failure detail: " + error)
  // Let WAL checkpoint/close, then inspect: the launch row was rolled back too.
  let raw2 = raw_open_path(db_path)
  assert_eq(raw_int_one(raw2, "SELECT COUNT(*) FROM launches"), 0L)
  assert_eq(raw_int_one(raw2, "SELECT COUNT(*) FROM console_audit"), 0L)
  let meta = raw_text(
    raw2, "SELECT value FROM meta WHERE key = 'legacy_imported'",
  )
  assert_eq(meta.length(), 0)
  raw_close(raw2)
  // Files were not renamed.
  assert_eq(exists(join_path(home, "launches.jsonl")), true)
  assert_eq(exists(join_path(home, "launches.jsonl.imported")), false)
  assert_eq(exists(join_path(home, "console-audit.jsonl")), true)
  // Remove the fault and retry: the import completes once.
  let raw3 = raw_open_path(db_path)
  raw_exec_ok(raw3, "DROP TRIGGER test_abort_audit")
  raw_close(raw3)
  let db = open_ok(home)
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
  assert_eq(exists(join_path(home, "launches.jsonl.imported")), true)
  assert_eq(exists(join_path(home, "console-audit.jsonl.imported")), true)
  db.close()
}

///|
test "import: a failed .imported rename is a warning, not an import failure" {
  let home = make_home("import-rename-warning")
  defer remove_tree(home)
  let line = launch_json(10L, "s1", Some("req-1"))
  let launches_path = join_path(home, "launches.jsonl")
  write_file(launches_path, line + "\n")
  // A non-empty directory at the destination makes POSIX rename(file, dir) fail.
  let blocked = launches_path + ".imported"
  write_file(join_path(blocked, "keep.txt"), "in the way")
  let db = open_ok(home)
  let log = match db.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log.length(), 1)
  assert_eq(log[0], line)
  let flag = raw_text_bind(db.handle, "SELECT value FROM meta WHERE key = ?", [
    Bind::Text("legacy_imported"),
  ])
  assert_eq(flag.length(), 1)
  assert_eq(flag[0], "1")
  db.close()
  // The original was left in place because the rename failed; the flag still prevents a
  // second import (no duplicate row) and the obstacle is untouched.
  assert_eq(exists(launches_path), true)
  assert_eq(exists(join_path(blocked, "keep.txt")), true)
  let db2 = open_ok(home)
  defer db2.close()
  let log2 = match db2.launch_log_json() {
    Ok(values) => values
    Err(error) => fail(error)
  }
  assert_eq(log2.length(), 1)
}

///|
test "import: session-name, relative-path and id validators reject the documented cases" {
  // Plain session names: one component, not hidden, no "..", not blank.
  for good in ["s1", "a-b_c", "session 1"] {
    assert_eq(is_plain_session_name(good), true)
  }
  for bad in ["", ".", "..", ".hidden", "a/b", "a\\b", "a..b", "   ", "x\ny"] {
    assert_eq(is_plain_session_name(bad), false)
  }
  // Relative paths: no escape, no empty segment, no separator/colon/control.
  for good in ["sources/a.txt", "outputs/x/y.png", "a"] {
    assert_eq(is_valid_relative_path(good), true)
  }
  for
    bad in [
      "", "/a", "a/", "../a", "a/../b", "a/./b", "a//b", "a\\b", "a:b", "a\nb",
    ] {
    assert_eq(is_valid_relative_path(bad), false)
  }
  let deep = "a/".repeat(17) + "f"
  assert_eq(is_valid_relative_path(deep), false)
  let long_segment = "a".repeat(256)
  assert_eq(is_valid_relative_path(long_segment), false)
  // Prefixed ids: prefix + 24 lowercase hex.
  assert_eq(is_valid_prefixed_id("src_" + "0".repeat(24), "src_"), true)
  assert_eq(is_valid_prefixed_id("src_" + "a".repeat(24), "src_"), true)
  assert_eq(is_valid_prefixed_id("src_" + "0".repeat(23), "src_"), false)
  assert_eq(is_valid_prefixed_id("src_" + "A".repeat(24), "src_"), false)
  assert_eq(is_valid_prefixed_id("art_" + "0".repeat(24), "src_"), false)
  assert_eq(is_valid_prefixed_id("src_" + "g".repeat(24), "src_"), false)
}
