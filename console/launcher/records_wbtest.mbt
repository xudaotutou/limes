///|
/// Launch-record, owner-file and human-channel tests: append-only DB rows, stop
/// markers, legacy/torn-line tolerance, owner never overwritten, and one-line human
/// appends.

///|
async test "records: launch rows are append-only, newest wins, legacy torn lines skipped" {
  let root = @fs.tmpdir(prefix="limes-launcher-records")
  let record = LaunchRecord::{
    ts: 1796971891,
    session: "1a2b3c-abcdef",
    backend: "local",
    task: "tidy the build",
    containers: ["limes-1a2b3c-abcdef", "limes-1a2b3c-abcdef-gateway"],
    owner: Some("alice"),
    model_endpoint: Some(ModelEndpoint::{
      api_base: Some("http://magpie.limes.svc.cluster.local:8080/v1"),
      api_style: Some("anthropic"),
    }),
    human_claim: None,
    stopped_at: None,
    runtime: None,
    request_id: None,
    project_id: None,
  }
  match append_launch(root, record) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let second = LaunchRecord::{
    ts: 1796971892,
    session: "second-1",
    backend: "k8s",
    task: "second",
    containers: ["limes-second-1"],
    owner: None,
    model_endpoint: None,
    human_claim: None,
    stopped_at: None,
    runtime: None,
    request_id: None,
    project_id: None,
  }
  match append_launch(root, second) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  // The launch records live in console.db; the legacy JSONL file is not written.
  check(
    @fs.exists(join_path(root, @db.control_db_file)),
    "console.db exists under the home",
  )
  check(
    !@fs.exists(join_path(root, "launches.jsonl")),
    "launches.jsonl is not written",
  )
  let rows = db_launch_lines(root)
  @debug.assert_eq(rows.length(), 2)
  // The stored record JSON is in Rust serde order, with the endpoint object in its order.
  check(
    rows[0].has_prefix(
      "{\"ts\":1796971891,\"session\":\"1a2b3c-abcdef\",\"backend\":\"local\",\"task\":\"tidy the build\",\"containers\":[\"limes-1a2b3c-abcdef\",\"limes-1a2b3c-abcdef-gateway\"],\"owner\":\"alice\",\"model_endpoint\":{\"api_base\":\"http://magpie.limes.svc.cluster.local:8080/v1\",\"api_style\":\"anthropic\"}}",
    ),
    "launch record order matches Rust serde: " + rows[0],
  )
  let latest = match read_launch(root, "1a2b3c-abcdef") {
    Ok(Some(value)) => value
    Ok(None) => fail("record missing")
    Err(error) => fail(error)
  }
  @debug.assert_eq(latest, record)
  match read_launch(root, "never-started") {
    Ok(None) => ()
    _ => fail("unknown session must have no record")
  }
  let all = match read_launches(root) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(all.length(), 2)
  @debug.assert_eq(all.get("second-1"), Some(second))
  // A missing home is "no records", not an error (and writes no launch row).
  let missing_root = join_path(root, "missing")
  match read_launch(missing_root, "x") {
    Ok(None) => ()
    _ => fail("missing DB must read as no record")
  }
  match read_launches(missing_root) {
    Ok(value) => @debug.assert_eq(value.length(), 0)
    Err(error) => fail(error)
  }
  @debug.assert_eq(db_launch_lines(missing_root).length(), 0)

  // Legacy launches.jsonl: imported once, valid lines kept, torn/garbage lines skipped,
  // and the consumed file is renamed `.imported`.
  let legacy_root = join_path(root, "legacy")
  @fs.mkdir(legacy_root, recursive=true, allow_existing=true)
  @fs.write_text(
    join_path(legacy_root, "launches.jsonl"),
    record.to_json_string() +
    "\n" +
    "not-a-json-line\n" +
    "{\"ts\":1,\"session\":\"torn\"}\n",
  )
  let imported = match read_launch(legacy_root, "1a2b3c-abcdef") {
    Ok(Some(value)) => value
    Ok(None) => fail("legacy record not imported")
    Err(error) => fail(error)
  }
  @debug.assert_eq(imported, record)
  check(
    !@fs.exists(join_path(legacy_root, "launches.jsonl")),
    "legacy launches.jsonl renamed after import",
  )
  check(
    @fs.exists(join_path(legacy_root, "launches.jsonl.imported")),
    "legacy launches.jsonl.imported kept as inert evidence",
  )
  // The valid line plus the row with ts/session (parseable for indexing) are in the DB;
  // garbage is skipped. `read_launches` skips the torn record that cannot parse.
  @debug.assert_eq(db_launch_lines(legacy_root).length(), 2)
  let legacy_all = match read_launches(legacy_root) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(legacy_all.length(), 1)
  cleanup(root)
}

///|
async test "records: stop marker appends a copy and the newest row wins" {
  let root = @fs.tmpdir(prefix="limes-launcher-stopmark")
  let record = LaunchRecord::{
    ts: 1796971891,
    session: "stop-check",
    backend: "k8s",
    task: "stop me",
    containers: ["limes-stop-check"],
    owner: Some("alice"),
    model_endpoint: Some(ModelEndpoint::{
      api_base: Some("http://magpie.limes.svc.cluster.local:8080/v1"),
      api_style: Some("anthropic"),
    }),
    human_claim: Some("limes-human"),
    stopped_at: None,
    runtime: None,
    request_id: None,
    project_id: None,
  }
  match append_launch(root, record) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match record_stop(root, record) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let rows = db_launch_lines(root)
  @debug.assert_eq(rows.length(), 2)
  let first = match parse_launch_record(rows[0]) {
    Some(value) => value
    None => fail("original row must stay parseable")
  }
  @debug.assert_eq(first, record)
  let latest = match read_launch(root, "stop-check") {
    Ok(Some(value)) => value
    Ok(None) => fail("stopped record missing")
    Err(error) => fail(error)
  }
  check(latest.stopped_at is Some(_), "newest row carries stopped_at")
  @debug.assert_eq(latest.ts, record.ts)
  @debug.assert_eq(latest.session, record.session)
  @debug.assert_eq(latest.backend, record.backend)
  @debug.assert_eq(latest.task, record.task)
  @debug.assert_eq(latest.containers, record.containers)
  @debug.assert_eq(latest.owner, record.owner)
  @debug.assert_eq(latest.model_endpoint, record.model_endpoint)
  @debug.assert_eq(latest.human_claim, record.human_claim)
  let all = match read_launches(root) {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(all.get("stop-check"), Some(latest))
  // Stopping an already-stopped record appends another marker, never rewrites.
  match record_stop(root, latest) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let newest = match read_launch(root, "stop-check") {
    Ok(Some(value)) => value
    Ok(None) => fail("newest record missing")
    Err(error) => fail(error)
  }
  let before = match latest.stopped_at {
    Some(value) => value
    None => fail("no stop time")
  }
  let after = match newest.stopped_at {
    Some(value) => value
    None => fail("no second stop time")
  }
  check(after >= before, "later stop marker is not older")
  // Three rows are present; the `launches` table's append-only triggers refuse rewrites.
  @debug.assert_eq(db_launch_lines(root).length(), 3)
  check(
    !@fs.exists(join_path(root, "launches.jsonl")),
    "stop markers are rows in console.db, not a JSONL append",
  )
  // A home that cannot be written (a file) is an error for record_stop.
  let file_home = join_path(root, "not-a-directory")
  @fs.write_text(file_home, "x")
  check(
    record_stop(file_home, record) is Err(_),
    "record_stop on a file home errors",
  )
  cleanup(root)
}

///|
async test "records: stop copy repeats request_id and find_by_request_id sees the newest copy" {
  let root = @fs.tmpdir(prefix="limes-launcher-request-id")
  let record = LaunchRecord::{
    ts: 1796971900,
    session: "idem-1",
    backend: "local",
    task: "repeat me",
    containers: ["limes-idem-1"],
    owner: Some("alice"),
    model_endpoint: None,
    human_claim: None,
    stopped_at: None,
    runtime: None,
    request_id: Some("req-42"),
    project_id: None,
  }
  match append_launch(root, record) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let first = match find_by_request_id(root, "req-42") {
    Ok(Some(value)) => value
    Ok(None) => fail("request id not found")
    Err(error) => fail(error)
  }
  @debug.assert_eq(first, record)
  match record_stop(root, record) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let newest = match find_by_request_id(root, "req-42") {
    Ok(Some(value)) => value
    Ok(None) => fail("stopped request id not found")
    Err(error) => fail(error)
  }
  check(newest.stopped_at is Some(_), "newest copy is the stop copy")
  @debug.assert_eq(newest.request_id, Some("req-42"))
  @debug.assert_eq(newest.session, "idem-1")
  // Both rows repeat the request id, so the index finds either copy.
  let rows = db_launch_lines(root)
  @debug.assert_eq(rows.length(), 2)
  for row in rows {
    check(
      row.contains("\"request_id\":\"req-42\""),
      "row repeats request_id: " + row,
    )
  }
  match find_by_request_id(root, "no-such-request") {
    Ok(None) => ()
    _ => fail("unknown request id must not match")
  }
  cleanup(root)
}

///|
async test "owner: written once, never overwritten, control characters refused" {
  let root = @fs.tmpdir(prefix="limes-launcher-owner")
  match write_owner_if_absent(root, "alice") {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  @debug.assert_eq(read_owner_file(root), Some("alice"))
  let raw = @fs.read_text(join_path(root, owner_file)) catch { _ => "" }
  @debug.assert_eq(raw, "alice\n")
  // Same owner retry is a no-op.
  match write_owner_if_absent(root, "alice") {
    Ok(_) => ()
    Err(error) => fail("same owner retry must be a no-op: \{error}")
  }
  // Different owner is refused, file unchanged.
  let error = match write_owner_if_absent(root, "bob") {
    Ok(_) => fail("different owner must be refused")
    Err(error) => error
  }
  check(error.contains("never overwritten"), "owner error: \{error}")
  @debug.assert_eq(read_owner_file(root), Some("alice"))
  // Control characters are refused before creating any file.
  let fresh = join_path(root, "fresh")
  @fs.mkdir(fresh, recursive=true, allow_existing=true)
  check(
    write_owner_if_absent(fresh, "alice\nmallory") is Err(_),
    "newline in owner refused",
  )
  check(
    !@fs.exists(join_path(fresh, owner_file)),
    "no owner file for a refused name",
  )
  // Empty/missing owner file reads as None.
  let empty = join_path(root, "empty")
  @fs.mkdir(empty, recursive=true, allow_existing=true)
  @fs.write_text(join_path(empty, owner_file), "  \n")
  @debug.assert_eq(read_owner_file(empty), None)
  cleanup(root)
}

///|
async test "human: one line per append, append-only, directory ensured" {
  let root = @fs.tmpdir(prefix="limes-launcher-human")
  let dir = human_dir(root, "session-1")
  @debug.assert_eq(dir, join_path(join_path(root, human_root_dir), "session-1"))
  let ensured = match ensure_human_dir(root, "session-1") {
    Ok(value) => value
    Err(error) => fail(error)
  }
  @debug.assert_eq(ensured, dir)
  check(@fs.exists(dir), "human dir created")
  match append_human(dir, "use make -j4") {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match append_human(dir, "and then test") {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let text = @fs.read_text(join_path(dir, "inbox.jsonl")) catch { _ => "" }
  @debug.assert_eq(text, "use make -j4\nand then test\n")
  // A restart appends: it must not truncate the conversation.
  match append_human(dir, "third") {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let text2 = @fs.read_text(join_path(dir, "inbox.jsonl")) catch { _ => "" }
  @debug.assert_eq(text2, "use make -j4\nand then test\nthird\n")
  cleanup(root)
}

///|
async test "records: project_id is omitted when absent, roundtrips and is copied by record_stop" {
  let root = @fs.tmpdir(prefix="limes-launcher-project-id")
  let project_pid = "prj_" + "a".repeat(24)
  let without = LaunchRecord::{
    ts: 1,
    session: "plain",
    backend: "local",
    task: "t",
    containers: [],
    owner: None,
    model_endpoint: None,
    human_claim: None,
    stopped_at: None,
    runtime: None,
    request_id: None,
    project_id: None,
  }
  check(
    !without.to_json_string().contains("project_id"),
    "a record without a project omits project_id: " + without.to_json_string(),
  )
  let with_project = LaunchRecord::{
    ts: 2,
    session: "project",
    backend: "socket",
    task: "t",
    containers: ["c"],
    owner: Some("alice"),
    model_endpoint: None,
    human_claim: None,
    stopped_at: None,
    runtime: None,
    request_id: Some("req-p"),
    project_id: Some(project_pid),
  }
  check(
    with_project
    .to_json_string()
    .has_suffix("\"project_id\":\"" + project_pid + "\"}"),
    "project_id is the last JSON field: " + with_project.to_json_string(),
  )
  match parse_launch_record(with_project.to_json_string()) {
    Some(record) => @debug.assert_eq(record, with_project)
    None => fail("a project record should parse")
  }
  match append_launch(root, with_project) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let stored = match read_launch(root, "project") {
    Ok(Some(value)) => value
    Ok(None) => fail("record missing")
    Err(error) => fail(error)
  }
  @debug.assert_eq(stored.project_id, Some(project_pid))
  match record_stop(root, stored) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let stopped = match read_launch(root, "project") {
    Ok(Some(value)) => value
    Ok(None) => fail("stop copy missing")
    Err(error) => fail(error)
  }
  @debug.assert_eq(stopped.project_id, Some(project_pid))
  @debug.assert_eq(stopped.request_id, Some("req-p"))
  check(stopped.stopped_at is Some(_), "stop copy is newest")
  cleanup(root)
}
