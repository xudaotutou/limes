///|
/// Launch-record, owner-file and human-channel tests: append-only records, stop
/// markers, torn-line tolerance, owner never overwritten, and one-line human appends.

///|
async test "records: append-only launch records, newest wins, torn lines skipped" {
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
  }
  match append_launch(root, second) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  // A torn/garbage line between records must not hide the earlier one.
  let path = join_path(root, launches_file)
  let text = @fs.read_text(path) catch { _ => "" }
  @fs.write_text(path, text + "not-a-json-line\n")
  @fs.write_text(
    path,
    text + "not-a-json-line\n" + "{\"ts\":1,\"session\":\"torn\"}\n",
  )
  let latest = match read_launch(root, "1a2b3c-abcdef") {
    Ok(Some(value)) => value
    Ok(None) => fail("record missing after torn lines")
    Err(error) => fail(error)
  }
  @debug.assert_eq(latest, record)
  // The appended line is in Rust serde order, with the endpoint object in its order.
  let raw = @fs.read_text(join_path(root, launches_file)) catch { _ => "" }
  check(
    raw.has_prefix(
      "{\"ts\":1796971891,\"session\":\"1a2b3c-abcdef\",\"backend\":\"local\",\"task\":\"tidy the build\",\"containers\":[\"limes-1a2b3c-abcdef\",\"limes-1a2b3c-abcdef-gateway\"],\"owner\":\"alice\",\"model_endpoint\":{\"api_base\":\"http://magpie.limes.svc.cluster.local:8080/v1\",\"api_style\":\"anthropic\"}}",
    ),
    "launch record line order matches Rust serde: " + raw,
  )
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
  // A missing home is "no records", not an error.
  let missing_root = join_path(root, "missing")
  match read_launch(missing_root, "x") {
    Ok(None) => ()
    _ => fail("missing file must read as no record")
  }
  match read_launches(missing_root) {
    Ok(value) => @debug.assert_eq(value.length(), 0)
    Err(error) => fail(error)
  }
  cleanup(root)
}

///|
async test "records: stop marker appends a copy and the newest line wins" {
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
  }
  match append_launch(root, record) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match record_stop(root, record) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let text = @fs.read_text(join_path(root, launches_file)) catch { _ => "" }
  let lines : Array[String] = []
  for line in text.split("\n") {
    let owned = line.to_owned()
    if owned.length() > 0 {
      lines.push(owned)
    }
  }
  @debug.assert_eq(lines.length(), 2)
  let first = match parse_launch_record(lines[0]) {
    Some(value) => value
    None => fail("original line must stay parseable")
  }
  @debug.assert_eq(first, record)
  let latest = match read_launch(root, "stop-check") {
    Ok(Some(value)) => value
    Ok(None) => fail("stopped record missing")
    Err(error) => fail(error)
  }
  check(latest.stopped_at is Some(_), "newest line carries stopped_at")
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
  let text2 = @fs.read_text(join_path(root, launches_file)) catch { _ => "" }
  let count = text2.split("\n").to_array().length()
  @debug.assert_eq(count, 4) // 3 records + trailing empty piece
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
