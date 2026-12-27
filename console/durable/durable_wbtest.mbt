///|
/// Whitebox tests for the read-only durable facts model: SHA-256 vectors, journal parsing
/// and hash-chain facts, unknown started operations, bounded event output, checkpoint
/// verification/staleness/invalid shapes, read-only bytes, safe id handling, and the rule
/// that the model never emits recommendation wording.
///
/// Fixtures are real host-format journal lines and checkpoints with SHA-256 hashes
/// computed independently (Python hashlib); the host's `crates/host/src/journal.rs`
/// defines the format and the verification order mirrored here.

// --- independently computed fixtures -------------------------------------------------------

///|
const SHA_EMPTY : String = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

///|
const SHA_EMPTY_ARRAY : String = "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"

///|
const SHA_CHANGED : String = "597125caa8073a4dd534c8b2388a6113d2a2f8539fab91d987b9d4262205b13b"

///|
const GENESIS : String = "0000000000000000000000000000000000000000000000000000000000000000"

///|
let journal_main : String =
  #|{"data":{"task":"tidy the build"},"kind":"session.started","prev":"0000000000000000000000000000000000000000000000000000000000000000","seq":1,"ts":100,"v":1,"hash":"12cfe311593eedd8d96000590109255531fc42eb9ad129ec09f85e3f10e34b00"}
  #|{"data":{"call_id":"cmd-1","label":"make test"},"kind":"command.started","prev":"12cfe311593eedd8d96000590109255531fc42eb9ad129ec09f85e3f10e34b00","seq":2,"ts":101,"v":1,"hash":"307218dda053e1fd6781aafd9b61c15cb6b2f0cb68f68e56500a07a135ff0ee2"}
  #|{"data":{"call_id":"cmd-1","status":"succeeded"},"kind":"command.finished","prev":"307218dda053e1fd6781aafd9b61c15cb6b2f0cb68f68e56500a07a135ff0ee2","seq":3,"ts":102,"v":1,"hash":"d49f6b4938839c8eb89352fad22ead265019fc70123a380aa4e1a168b0dcc4e2"}
  #|{"data":{"call_id":"cmd-2","label":"make lint"},"kind":"command.started","prev":"d49f6b4938839c8eb89352fad22ead265019fc70123a380aa4e1a168b0dcc4e2","seq":4,"ts":103,"v":1,"hash":"a887cad33db0e6efed0159f4554fc4f758d892f8cccd15bb8f4f4b1477296737"}
  #|{"data":{"call_id":"llm-1"},"kind":"llm.started","prev":"a887cad33db0e6efed0159f4554fc4f758d892f8cccd15bb8f4f4b1477296737","seq":5,"ts":104,"v":1,"hash":"234539f00374c8c8c77a56252fce9e39771bf9c0bf2c00415874eb1301e1c2c4"}
  #|{"data":{"call_id":"task-1","kind":"shell","label":"sleep"},"kind":"task.requested","prev":"234539f00374c8c8c77a56252fce9e39771bf9c0bf2c00415874eb1301e1c2c4","seq":6,"ts":105,"v":1,"hash":"1422d7be18a922e6ee414914577b45c4c721f3b2e24d4a351ed48737c2899b09"}
  #|{"data":{"at":1,"call_id":"task-1","kind":"shell","task_id":7},"kind":"task.started","prev":"1422d7be18a922e6ee414914577b45c4c721f3b2e24d4a351ed48737c2899b09","seq":7,"ts":106,"v":1,"hash":"a024a7d6fb7c12e35e5b9c1797834bf216ea1d28efd33bd8c0228fc640fb2f32"}
  #|{"data":{"call_id":"wait-1","state":"running","task_id":7,"timeout_s":30,"waited_ms":5},"kind":"task.wait","prev":"a024a7d6fb7c12e35e5b9c1797834bf216ea1d28efd33bd8c0228fc640fb2f32","seq":8,"ts":107,"v":1,"hash":"0a6eb45350dad8decbaf46349cdd15d22ec45ec9ed3cd5a5ede9c08b6b20e5a3"}
  #|{"data":{"resume_count":1},"kind":"session.resumed","prev":"0a6eb45350dad8decbaf46349cdd15d22ec45ec9ed3cd5a5ede9c08b6b20e5a3","seq":9,"ts":108,"v":1,"hash":"de09ffa858ad7ed76b3d2dae7916017cf1b3b458d3f57d04e82fbd5680a9c03e"}
  #|{"data":{"bytes":26,"offset":27,"preview":"please keep the old output"},"kind":"human.message","prev":"de09ffa858ad7ed76b3d2dae7916017cf1b3b458d3f57d04e82fbd5680a9c03e","seq":10,"ts":109,"v":1,"hash":"751e16f7b9e0fe265b51d3f65801c3124ad004280e5ab6c0e00dc9fd8175c63a"}

///|
let journal_task_finished : String =
  #|{"data":{"status":"succeeded","task_id":7},"kind":"task.finished","prev":"751e16f7b9e0fe265b51d3f65801c3124ad004280e5ab6c0e00dc9fd8175c63a","seq":11,"ts":110,"v":1,"hash":"bb082ed07ed6cda06be88829297e0f11caa78b94509c304d941815c3e6876ff2"}

///|
let journal_resolved : String = journal_main + "\n" + journal_task_finished

///|
let journal_legacy : String =
  #|{"data":{"task":"legacy task"},"kind":"session.started","prev":"0000000000000000000000000000000000000000000000000000000000000000","seq":1,"ts":1,"hash":"3f932abdc70a0b19908e83810c89bacba807e35fb6fadb73349d239b1ee0d886"}

///|
let journal_future : String =
  #|{"data":{"task":"future task"},"kind":"session.started","prev":"0000000000000000000000000000000000000000000000000000000000000000","seq":1,"ts":1,"v":2,"hash":"5a936033fd28a5eb79567a49c7dfffbc860e11471942c6f28c539dff424f61f4"}

///|
fn checkpoint_text(journal_seq : Int32, transcript_sha : String) -> String {
  "{\"journalSeq\":" +
  journal_seq.to_string() +
  ",\"transcriptSha256\":\"" +
  transcript_sha +
  "\",\"transcriptBytes\":2,\"task\":\"tidy the build\",\"writtenAt\":110,\"resumeCount\":1," +
  "\"pendingCalls\":[{\"kind\":\"command.started\",\"call_id\":\"cmd-2\",\"label\":\"make lint\"},{\"kind\":\"llm.started\",\"call_id\":\"llm-1\"},{\"kind\":\"task.started\",\"call_id\":\"task-1\",\"task_id\":7}]," +
  "\"waitingTasks\":[7],\"inboxOffset\":42}"
}

// --- fixture helpers -----------------------------------------------------------------------

///|
fn t_join(base : String, name : String) -> String {
  if name == "" {
    return base
  }
  if base == "" {
    return name
  }
  if base.has_suffix("/") {
    base + name
  } else {
    base + "/" + name
  }
}

///|
fn cleanup_tree(path : String) -> Unit {
  // Never follow a symlink while cleaning up: a test may deliberately create a symlink to a
  // directory, and removing through it would delete the target (or leave the link behind).
  let kind = @fs.kind(path, follow_symlink=false) catch {
    _ => @fs.FileKind::Unknown
  }
  match kind {
    @fs.SymLink => {
      @fs.remove_file(path) catch {
        _ => ()
      }
      return
    }
    @fs.Directory => ()
    _ => {
      @fs.remove_file(path) catch {
        _ => ()
      }
      return
    }
  }
  let names = @fs.read_dir(path) catch { _ => return }
  for name in names.to_owned() {
    cleanup_tree(t_join(path, name))
  }
  @fs.remove_dir(path) catch {
    _ => ()
  }
}

///|
fn ensure_dir(path : String) -> Unit {
  if path == "" || path == "/" {
    return
  }
  if t_is_dir(path) {
    return
  }
  match path.rev_find("/") {
    Some(index) => if index > 0 { ensure_dir(path[:index].to_owned()) }
    None => ()
  }
  @fs.create_dir(path) catch {
    _ => ()
  }
}

///|
fn t_unique_suffix() -> String {
  match @env.rand(8) {
    Some(bytes) => @crypto.bytes_to_hex_string(bytes)
    None => @env.now().to_string(radix=16)
  }
}

///|
fn fixture_root(tag : String) -> String {
  // Unique per test invocation so concurrent `moon test` processes (or a crashed earlier run)
  // cannot collide on the same /tmp tree; old fixed `/tmp/limes-console-durable-mbt-<tag>` runs
  // are still cleaned lazily by the OS / developer.
  let base = "/tmp"
  let root = t_join(
    base,
    "limes-console-durable-mbt-" + tag + "-" + t_unique_suffix(),
  )
  cleanup_tree(root)
  ensure_dir(root)
  root
}

///|
fn t_is_dir(path : String) -> Bool {
  @fs.is_dir(path) catch {
    _ => false
  }
}

///|
fn write_fixture(root : String, rel : String, text : String) -> Unit {
  let path = t_join(root, rel)
  match path.rev_find("/") {
    Some(index) => ensure_dir(path[:index].to_owned())
    None => ()
  }
  @fs.write_string_to_file(path, text) catch {
    _ => abort("could not write fixture " + path)
  }
}

///|
fn write_fixture_bytes(root : String, rel : String, bytes : Bytes) -> Unit {
  let path = t_join(root, rel)
  match path.rev_find("/") {
    Some(index) => ensure_dir(path[:index].to_owned())
    None => ()
  }
  @fs.write_bytes_to_file(path, bytes) catch {
    _ => abort("could not write fixture " + path)
  }
}

///|
fn read_fixture(path : String) -> Bytes {
  @fs.read_file(path) catch {
    _ => abort("could not read fixture " + path)
  }
}

///|
fn list_dir_sorted(path : String) -> Array[String] {
  let names : Array[String] = []
  let raw = @fs.read_dir(path) catch { _ => return names }
  for name in raw.to_owned() {
    names.push(name)
  }
  names.sort()
  names
}

// --- JSON helpers --------------------------------------------------------------------------

///|
fn t_object(value : @json.Json) -> Map[String, @json.Json] {
  match value {
    @json.Json::Object(fields) => fields
    _ => abort("expected a JSON object, got " + value.stringify())
  }
}

///|
fn t_array(value : @json.Json) -> Array[@json.Json] {
  match value {
    @json.Json::Array(items) => items
    _ => abort("expected a JSON array, got " + value.stringify())
  }
}

///|
fn t_field(fields : Map[String, @json.Json], key : String) -> @json.Json {
  match fields.get(key) {
    Some(value) => value
    None => abort("missing JSON field " + key)
  }
}

///|
fn t_str(value : @json.Json) -> String {
  match value {
    @json.Json::String(text) => text
    _ => abort("expected a JSON string, got " + value.stringify())
  }
}

///|
fn t_bool(value : @json.Json) -> Bool {
  match value {
    @json.Json::True => true
    @json.Json::False => false
    _ => abort("expected a JSON boolean, got " + value.stringify())
  }
}

///|
fn t_u64(value : @json.Json) -> UInt64 {
  match json_u64(value) {
    Some(number) => number
    None => abort("expected an unsigned JSON integer, got " + value.stringify())
  }
}

///|
fn t_int(value : @json.Json) -> Int32 {
  t_u64(value).to_int()
}

///|
fn t_str_field(fields : Map[String, @json.Json], key : String) -> String {
  t_str(t_field(fields, key))
}

///|
fn t_u64_field(fields : Map[String, @json.Json], key : String) -> UInt64 {
  t_u64(t_field(fields, key))
}

///|
fn t_int_field(fields : Map[String, @json.Json], key : String) -> Int32 {
  t_int(t_field(fields, key))
}

///|
fn t_bool_field(fields : Map[String, @json.Json], key : String) -> Bool {
  t_bool(t_field(fields, key))
}

///|
fn t_obj_field(
  fields : Map[String, @json.Json],
  key : String,
) -> Map[String, @json.Json] {
  t_object(t_field(fields, key))
}

///|
fn t_arr_field(
  fields : Map[String, @json.Json],
  key : String,
) -> Array[@json.Json] {
  t_array(t_field(fields, key))
}

///|
fn t_ascii_lower(text : String) -> String {
  let out = StringBuilder()
  for ch in text {
    out.write_char(ch.to_ascii_lowercase())
  }
  out.to_string()
}

///|
/// No fact string in the read model may advise or recommend. Raw fixture event data is
/// controlled here so any forbidden word would come from the model's own wording.
fn assert_no_policy_words(text : String) -> Unit raise {
  let lower = t_ascii_lower(text)
  for
    word in [
      "should", "recommend", "safe to retry", "retry", "suggest", "advice", "next action",
      "next step",
    ] {
    assert_true(
      !lower.contains(word),
      msg="policy wording " + word + " in " + text,
    )
  }
}

// --- tests ---------------------------------------------------------------------------------

///|
test "sha256 matches FIPS 180-4 vectors and the host transcript digest" {
  assert_eq(sha256_hex_text(""), SHA_EMPTY)
  assert_eq(
    sha256_hex_text("abc"),
    "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
  )
  assert_eq(
    sha256_hex_text("hello"),
    "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
  )
  assert_eq(sha256_hex_text("[]"), SHA_EMPTY_ARRAY)
  // Two-block vector: exercises the padding and the second compression block.
  assert_eq(
    sha256_hex_text("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
    "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
  )
  // The host reads the transcript as UTF-8 text; the digest covers those bytes.
  assert_eq(sha256_hex_text("[{\"role\":\"user\"}]"), SHA_CHANGED)
}

///|
test "valid journal: events, kinds, unknown starts, waits and chain facts" {
  let root = fixture_root("valid")
  write_fixture(root, "sessions/s1/journal.jsonl", journal_main)
  let facts = read_session_journal(root, "s1")
  assert_true(facts.session_dir_present)
  assert_true(facts.available)
  assert_eq(facts.session, "s1")
  assert_eq(facts.event_count, 10)
  assert_eq(facts.events.length(), 10)
  assert_eq(facts.events_truncated, false)
  // Raw events keep the host's fields and values.
  let first = t_object(facts.events[0])
  assert_eq(t_u64_field(first, "ts"), 100UL)
  assert_eq(t_u64_field(first, "seq"), 1UL)
  assert_eq(t_str_field(first, "kind"), "session.started")
  assert_eq(t_str_field(t_obj_field(first, "data"), "task"), "tidy the build")
  assert_eq(t_str_field(first, "prev"), GENESIS)
  assert_eq(t_str_field(first, "hash").length(), 64)
  assert_eq(t_u64_field(first, "v"), 1UL)
  let fourth = t_object(facts.events[3])
  assert_eq(t_str_field(fourth, "kind"), "command.started")
  assert_eq(t_str_field(t_obj_field(fourth, "data"), "call_id"), "cmd-2")
  assert_eq(t_str_field(t_obj_field(fourth, "data"), "label"), "make lint")

  let summary = facts.summary
  assert_eq(summary.first_seq, 1UL)
  assert_eq(summary.last_seq, 10UL)
  assert_eq(summary.resume_count, 1)
  assert_eq(summary.kinds, [
    ("command.finished", 1),
    ("command.started", 2),
    ("human.message", 1),
    ("llm.started", 1),
    ("session.resumed", 1),
    ("session.started", 1),
    ("task.requested", 1),
    ("task.started", 1),
    ("task.wait", 1),
  ])
  // cmd-1 was finished; cmd-2, llm-1 and task-1 (task_id 7) have no finished record.
  assert_eq(summary.unknown.length(), 3)
  let u0 = summary.unknown[0]
  assert_eq(u0.kind, "command.started")
  assert_eq(u0.call_id, "cmd-2")
  assert_eq(u0.label, Some("make lint"))
  assert_eq(u0.task_id, None)
  let u1 = summary.unknown[1]
  assert_eq(u1.kind, "llm.started")
  assert_eq(u1.call_id, "llm-1")
  assert_eq(u1.label, None)
  assert_eq(u1.task_id, None)
  let u2 = summary.unknown[2]
  assert_eq(u2.kind, "task.started")
  assert_eq(u2.call_id, "task-1")
  assert_eq(u2.label, None)
  assert_eq(u2.task_id, Some(7UL))
  assert_eq(summary.human_message_count, 1)
  assert_eq(summary.task_requested, 1)
  assert_eq(summary.task_started, 1)
  assert_eq(summary.task_finished, 0)
  assert_eq(summary.waits.total, 1)
  assert_eq(summary.waits.running, 1)
  assert_eq(summary.waits.done, 0)
  assert_eq(summary.waiting_tasks.length(), 1)
  assert_eq(summary.waiting_tasks[0], 7UL)
  assert_eq(summary.chain.state, "verified")
  assert_eq(summary.chain.reason, "journal chain ok (10 records)")
  assert_eq(summary.chain.records, 10)

  // No checkpoint: an explicit factual state, never repaired or invented.
  let checkpoint = facts.checkpoint
  assert_eq(checkpoint.present, false)
  assert_eq(checkpoint.state, "missing")
  assert_eq(checkpoint.reason, "no checkpoint exists")
  assert_eq(checkpoint.journal_seq, None)
  assert_eq(checkpoint.latest_journal_seq, 10UL)
  assert_eq(checkpoint.events_after_checkpoint, 0)
  assert_eq(checkpoint.resume_count, None)
  assert_eq(checkpoint.pending_calls, None)
  assert_eq(checkpoint.waiting_tasks, None)
  assert_eq(checkpoint.inbox_offset, None)
  assert_eq(facts.warnings.length(), 0)

  // The JSON projection carries the same facts and no advice.
  let json = facts.to_json()
  let obj = t_object(json)
  assert_eq(t_str_field(obj, "session"), "s1")
  assert_eq(t_bool_field(obj, "available"), true)
  assert_eq(t_arr_field(obj, "events").length(), 10)
  let summary_json = t_obj_field(obj, "summary")
  assert_eq(t_int_field(summary_json, "event_count"), 10)
  assert_eq(t_int_field(summary_json, "returned_event_count"), 10)
  assert_eq(t_bool_field(summary_json, "events_truncated"), false)
  assert_eq(t_int_field(summary_json, "resume_count"), 1)
  assert_eq(t_int_field(summary_json, "human_message_count"), 1)
  assert_eq(t_arr_field(summary_json, "unknown").length(), 3)
  let waiting_json = t_arr_field(summary_json, "waiting_tasks")
  assert_eq(waiting_json.length(), 1)
  assert_eq(t_u64(waiting_json[0]), 7UL)
  assert_eq(
    t_str_field(t_obj_field(summary_json, "chain"), "state"),
    "verified",
  )
  assert_eq(t_str_field(t_obj_field(obj, "checkpoint"), "state"), "missing")
  assert_eq(t_arr_field(obj, "warnings").length(), 0)
  // The event numbers keep the host's integer spelling (no float `.0` rewriting).
  let raw = json.stringify()
  assert_true(raw.contains("\"ts\":100"))
  assert_true(!raw.contains("\"ts\":100.0"))
  assert_true(raw.contains("\"seq\":1"))
  assert_true(!raw.contains("\"seq\":1.0"))
  assert_true(raw.contains("\"kind\":\"session.started\""))
  assert_true(raw.contains("\"task\":\"tidy the build\""))
  assert_no_policy_words(raw)
  cleanup_tree(root)
}

///|
test "finished calls and task.finished resolve started operations" {
  let root = fixture_root("resolved")
  write_fixture(root, "sessions/s1/journal.jsonl", journal_resolved)
  let facts = read_session_journal(root, "s1")
  assert_eq(facts.event_count, 11)
  assert_eq(facts.summary.task_finished, 1)
  // task-1 (task_id 7) is resolved by task.finished; only cmd-2 and llm-1 stay unknown.
  assert_eq(facts.summary.unknown.length(), 2)
  assert_eq(facts.summary.unknown[0].call_id, "cmd-2")
  assert_eq(facts.summary.unknown[1].call_id, "llm-1")
  // Task 7 finished, so the running wait no longer counts as a waiting task.
  assert_eq(facts.summary.waiting_tasks, [])
  let summary_json = t_obj_field(t_object(facts.to_json()), "summary")
  let task_counts = t_obj_field(summary_json, "task_counts")
  assert_eq(t_int_field(task_counts, "requested"), 1)
  assert_eq(t_int_field(task_counts, "started"), 1)
  assert_eq(t_int_field(task_counts, "finished"), 1)
  cleanup_tree(root)
}

///|
test "missing journal is available:false with a factual warning and absent chain" {
  let root = fixture_root("missing-journal")
  ensure_dir(t_join(t_join(root, "sessions"), "s1"))
  let facts = read_session_journal(root, "s1")
  assert_true(facts.session_dir_present)
  assert_eq(facts.available, false)
  assert_eq(facts.events.length(), 0)
  assert_eq(facts.event_count, 0)
  assert_eq(facts.events_truncated, false)
  assert_eq(facts.summary.chain.state, "absent")
  assert_eq(facts.summary.chain.reason, "no journal exists for this session")
  assert_eq(facts.summary.first_seq, 0UL)
  assert_eq(facts.summary.last_seq, 0UL)
  assert_eq(facts.summary.unknown.length(), 0)
  assert_eq(facts.checkpoint.state, "missing")
  assert_eq(facts.checkpoint.latest_journal_seq, 0UL)
  assert_eq(facts.warnings.length(), 1)
  assert_true(facts.warnings[0].contains("no journal.jsonl"))
  let obj = t_object(facts.to_json())
  assert_eq(t_bool_field(obj, "available"), false)
  assert_eq(t_arr_field(obj, "events"), [])
  assert_eq(t_int_field(t_obj_field(obj, "summary"), "event_count"), 0)
  assert_no_policy_words(facts.to_json().stringify())

  // A session directory that is not present at all: launch-only / unknown to the disk.
  let ghost = read_session_journal(root, "ghost")
  assert_eq(ghost.session_dir_present, false)
  assert_eq(ghost.available, false)
  assert_eq(ghost.events.length(), 0)
  assert_eq(ghost.warnings.length(), 1)
  assert_true(ghost.warnings[0].contains("session directory is not present"))
  cleanup_tree(root)
}

///|
test "torn tail and malformed lines are warnings; earlier events stay readable" {
  let root = fixture_root("torn")
  // A crash can leave a torn final line. Reads keep the 10 valid events; the chain no
  // longer verifies (the host reports the same: reads tolerate it, verification fails).
  write_fixture(
    root,
    "sessions/torn/journal.jsonl",
    journal_main + "\n{\"broken\":",
  )
  let torn = read_session_journal(root, "torn")
  assert_true(torn.available)
  assert_eq(torn.event_count, 10)
  assert_eq(torn.events.length(), 10)
  assert_eq(torn.summary.chain.state, "broken")
  assert_eq(torn.summary.chain.records, 10)
  assert_eq(torn.summary.chain.reason, "line 11 is not valid JSON")
  assert_eq(torn.warnings.length(), 2)
  assert_true(torn.warnings[0].contains("journal line 11 is not valid JSON"))
  assert_true(torn.warnings[0].contains("skipped"))
  assert_eq(
    torn.warnings[1],
    "journal hash chain does not verify: line 11 is not valid JSON",
  )

  // A valid JSON line without the journal event fields is malformed too.
  write_fixture(
    root,
    "sessions/nofields/journal.jsonl",
    journal_main + "\n{\"ts\":200,\"seq\":11,\"kind\":\"mystery\"}",
  )
  let nofields = read_session_journal(root, "nofields")
  assert_eq(nofields.event_count, 10)
  assert_eq(nofields.summary.chain.state, "broken")
  assert_eq(nofields.summary.chain.reason, "line 11 is not a journal event")
  assert_true(
    nofields.warnings[0].contains("does not have the journal event fields"),
  )

  // Blank lines are skipped by the host's verify and do not break the chain.
  write_fixture(
    root,
    "sessions/blanks/journal.jsonl",
    journal_main.replace_all(old="\n", new="\n\n"),
  )
  let blanks = read_session_journal(root, "blanks")
  assert_true(blanks.available)
  assert_eq(blanks.event_count, 10)
  assert_eq(blanks.summary.chain.state, "verified")
  assert_eq(blanks.warnings.length(), 0)

  // A journal whose only content is torn still exists (available:true) with no events.
  write_fixture(root, "sessions/onlytorn/journal.jsonl", "{\"broken\":")
  let onlytorn = read_session_journal(root, "onlytorn")
  assert_true(onlytorn.available)
  assert_eq(onlytorn.event_count, 0)
  assert_eq(onlytorn.events.length(), 0)
  assert_eq(onlytorn.summary.chain.state, "broken")
  assert_eq(onlytorn.warnings.length(), 2)
  assert_no_policy_words(torn.to_json().stringify())
  assert_no_policy_words(nofields.to_json().stringify())
  cleanup_tree(root)
}

///|
test "a modified byte is reported as a hash mismatch at its line" {
  let root = fixture_root("tamper")
  write_fixture(
    root,
    "sessions/s1/journal.jsonl",
    journal_main.replace_all(old="make lint", new="make lint!"),
  )
  let facts = read_session_journal(root, "s1")
  assert_eq(facts.event_count, 10)
  assert_eq(facts.summary.chain.state, "broken")
  assert_eq(facts.summary.chain.reason, "line 4: hash mismatch")
  assert_eq(
    facts.warnings[0],
    "journal hash chain does not verify: line 4: hash mismatch",
  )
  // The event itself is still returned as written; the chain is what flags the edit.
  let fourth = t_object(facts.events[3])
  assert_eq(t_str_field(t_obj_field(fourth, "data"), "label"), "make lint!")
  assert_no_policy_words(facts.to_json().stringify())
  cleanup_tree(root)
}

///|
test "legacy lines without v verify; a future schema version warns but is read" {
  let root = fixture_root("schema")
  write_fixture(root, "sessions/legacy/journal.jsonl", journal_legacy)
  let legacy = read_session_journal(root, "legacy")
  assert_eq(legacy.event_count, 1)
  assert_eq(legacy.summary.chain.state, "verified")
  assert_eq(legacy.summary.chain.reason, "journal chain ok (1 records)")
  assert_eq(legacy.warnings.length(), 0)
  let event = t_object(legacy.events[0])
  assert_eq(event.get("v"), None)
  assert_eq(t_str_field(event, "kind"), "session.started")

  write_fixture(root, "sessions/future/journal.jsonl", journal_future)
  let future = read_session_journal(root, "future")
  assert_eq(future.event_count, 1)
  assert_eq(future.summary.chain.state, "verified")
  assert_eq(future.warnings.length(), 1)
  assert_true(future.warnings[0].contains("unsupported schema version (2)"))
  let future_event = t_object(future.events[0])
  assert_eq(t_u64_field(future_event, "v"), 2UL)
  cleanup_tree(root)
}

///|
test "checkpoint verified, stale by digest, stale ahead, behind and missing" {
  let root = fixture_root("checkpoint")
  write_fixture(root, "sessions/s1/journal.jsonl", journal_main)
  write_fixture(root, "sessions/s1/memory/transcript.json", "[]")
  write_fixture(
    root,
    "sessions/s1/checkpoints/latest.json",
    checkpoint_text(10, SHA_EMPTY_ARRAY),
  )
  let verified = read_session_journal(root, "s1")
  let cp = verified.checkpoint
  assert_eq(cp.present, true)
  assert_eq(cp.state, "verified")
  assert_eq(cp.reason, "checkpoint verified against the transcript and journal")
  assert_eq(cp.journal_seq, Some(10UL))
  assert_eq(cp.latest_journal_seq, 10UL)
  assert_eq(cp.events_after_checkpoint, 0)
  assert_eq(cp.resume_count, Some(1UL))
  assert_eq(cp.pending_calls, Some(3))
  assert_eq(cp.waiting_tasks, Some(1))
  assert_eq(cp.inbox_offset, Some(42UL))
  assert_eq(cp.transcript_sha256, Some(SHA_EMPTY_ARRAY))
  assert_eq(cp.transcript_bytes, Some(2UL))
  assert_eq(cp.written_at, Some(110UL))
  assert_eq(verified.warnings.length(), 0)
  let cp_json = t_obj_field(t_object(verified.to_json()), "checkpoint")
  assert_eq(t_str_field(cp_json, "state"), "verified")
  assert_eq(t_u64_field(cp_json, "journal_seq"), 10UL)
  assert_eq(t_u64_field(cp_json, "inbox_offset"), 42UL)
  assert_eq(t_u64_field(cp_json, "resume_count"), 1UL)

  // A checkpoint over a non-empty transcript verifies only when the digest matches.
  write_fixture(
    root, "sessions/other/memory/transcript.json", "[{\"role\":\"user\"}]",
  )
  write_fixture(root, "sessions/other/journal.jsonl", journal_main)
  write_fixture(
    root,
    "sessions/other/checkpoints/latest.json",
    checkpoint_text(10, SHA_CHANGED),
  )
  assert_eq(read_session_journal(root, "other").checkpoint.state, "verified")

  // A changed transcript makes the checkpoint stale (factual reason, never repaired).
  write_fixture(
    root, "sessions/s1/memory/transcript.json", "[{\"role\":\"user\"}]",
  )
  let stale = read_session_journal(root, "s1")
  assert_eq(stale.checkpoint.present, true)
  assert_eq(stale.checkpoint.state, "stale")
  assert_eq(stale.checkpoint.reason, "checkpoint transcript digest is stale")
  assert_eq(stale.checkpoint.journal_seq, Some(10UL))
  assert_eq(stale.checkpoint.transcript_sha256, Some(SHA_EMPTY_ARRAY))
  assert_eq(stale.warnings.length(), 0)
  assert_no_policy_words(stale.to_json().stringify())

  // A checkpoint pointing past the durable journal is stale, with the host's reason.
  write_fixture(root, "sessions/s1/memory/transcript.json", "[]")
  write_fixture(
    root,
    "sessions/s1/checkpoints/latest.json",
    checkpoint_text(11, SHA_EMPTY_ARRAY),
  )
  let ahead = read_session_journal(root, "s1")
  assert_eq(ahead.checkpoint.state, "stale")
  assert_eq(
    ahead.checkpoint.reason,
    "checkpoint points past the durable journal",
  )
  assert_eq(ahead.checkpoint.journal_seq, Some(11UL))
  assert_eq(ahead.checkpoint.events_after_checkpoint, 0)

  // A lagging checkpoint whose digest matches is verified (the host accepts it), and
  // the gap is reported as a count instead of being hidden.
  write_fixture(
    root,
    "sessions/s1/checkpoints/latest.json",
    checkpoint_text(8, SHA_EMPTY_ARRAY),
  )
  let behind = read_session_journal(root, "s1")
  assert_eq(behind.checkpoint.state, "verified")
  assert_eq(behind.checkpoint.journal_seq, Some(8UL))
  assert_eq(behind.checkpoint.events_after_checkpoint, 2)
  assert_true(behind.checkpoint.reason.contains("2 journal event(s)"))
  assert_true(
    behind.checkpoint.reason.contains("above the checkpoint journalSeq"),
  )
  assert_eq(behind.warnings.length(), 0)

  // Removing the checkpoint returns the explicit missing state.
  @fs.remove_file(
    t_join(
      t_join(t_join(t_join(root, "sessions"), "s1"), "checkpoints"),
      "latest.json",
    ),
  ) catch {
    _ => abort("could not remove checkpoint fixture")
  }
  let missing = read_session_journal(root, "s1")
  assert_eq(missing.checkpoint.present, false)
  assert_eq(missing.checkpoint.state, "missing")
  assert_eq(missing.checkpoint.reason, "no checkpoint exists")
  assert_eq(missing.warnings.length(), 0)
  cleanup_tree(root)
}

///|
test "invalid checkpoint shapes are reported, never repaired; old shapes stay absent facts" {
  let root = fixture_root("checkpoint-invalid")
  write_fixture(root, "sessions/s1/journal.jsonl", journal_main)
  write_fixture(root, "sessions/s1/memory/transcript.json", "[]")
  let cp_path = "sessions/s1/checkpoints/latest.json"

  // Torn/invalid JSON.
  write_fixture(root, cp_path, "{\"journalSeq\":10,")
  let torn = read_session_journal(root, "s1")
  assert_eq(torn.checkpoint.present, true)
  assert_eq(torn.checkpoint.state, "invalid")
  assert_true(torn.checkpoint.reason.contains("not valid JSON"))
  assert_eq(torn.checkpoint.latest_journal_seq, 10UL)
  // The JSON did not parse, so no checkpoint field is claimed.
  assert_eq(torn.checkpoint.journal_seq, None)

  // Not an object.
  write_fixture(root, cp_path, "[]")
  let not_object = read_session_journal(root, "s1")
  assert_eq(not_object.checkpoint.state, "invalid")
  assert_eq(not_object.checkpoint.reason, "checkpoint is not a JSON object")

  // No transcript digest.
  write_fixture(root, cp_path, "{\"journalSeq\":10}")
  let no_digest = read_session_journal(root, "s1")
  assert_eq(no_digest.checkpoint.state, "invalid")
  assert_eq(no_digest.checkpoint.reason, "checkpoint has no transcriptSha256")
  assert_eq(no_digest.checkpoint.journal_seq, Some(10UL))
  assert_eq(no_digest.checkpoint.transcript_sha256, None)
  assert_no_policy_words(no_digest.to_json().stringify())

  // An older checkpoint without recovery facts: those facts are null, not invented.
  write_fixture(
    root,
    cp_path,
    "{\"journalSeq\":10,\"transcriptSha256\":\"" + SHA_EMPTY_ARRAY + "\"}",
  )
  let old = read_session_journal(root, "s1")
  assert_eq(old.checkpoint.state, "verified")
  assert_eq(old.checkpoint.resume_count, None)
  assert_eq(old.checkpoint.pending_calls, None)
  assert_eq(old.checkpoint.waiting_tasks, None)
  assert_eq(old.checkpoint.inbox_offset, None)
  assert_eq(old.checkpoint.transcript_bytes, None)
  assert_eq(old.checkpoint.written_at, None)

  // No journalSeq: compared as 0 (host's unwrap_or(0)); the gap and the reason are stated.
  write_fixture(
    root,
    cp_path,
    "{\"transcriptSha256\":\"" + SHA_EMPTY_ARRAY + "\"}",
  )
  let no_seq = read_session_journal(root, "s1")
  assert_eq(no_seq.checkpoint.state, "verified")
  assert_eq(no_seq.checkpoint.journal_seq, None)
  assert_eq(no_seq.checkpoint.events_after_checkpoint, 10)
  assert_eq(no_seq.warnings.length(), 1)
  assert_true(no_seq.warnings[0].contains("no usable journalSeq"))

  // A missing transcript is compared as empty (the host's `unwrap_or_default`), so a
  // checkpoint over the empty transcript verifies and the empty comparison is warned.
  write_fixture(root, "sessions/notranscript/journal.jsonl", journal_main)
  write_fixture(
    root,
    "sessions/notranscript/checkpoints/latest.json",
    "{\"journalSeq\":10,\"transcriptSha256\":\"" + SHA_EMPTY + "\"}",
  )
  let no_transcript = read_session_journal(root, "notranscript")
  assert_eq(no_transcript.checkpoint.state, "verified")
  assert_eq(no_transcript.warnings.length(), 1)
  assert_true(
    no_transcript.warnings[0].contains("memory/transcript.json is not present"),
  )

  // A transcript that is not valid UTF-8 is also compared as empty, with a warning.
  write_fixture(root, "sessions/badutf8/journal.jsonl", journal_main)
  write_fixture_bytes(
    root,
    "sessions/badutf8/memory/transcript.json",
    Bytes::from_array([b'\xff', b'\xfe']),
  )
  write_fixture(
    root,
    "sessions/badutf8/checkpoints/latest.json",
    "{\"journalSeq\":10,\"transcriptSha256\":\"" + SHA_EMPTY + "\"}",
  )
  let bad_utf8 = read_session_journal(root, "badutf8")
  assert_eq(bad_utf8.checkpoint.state, "verified")
  assert_eq(bad_utf8.warnings.length(), 1)
  assert_true(bad_utf8.warnings[0].contains("not valid UTF-8"))
  cleanup_tree(root)
}

///|
test "events are bounded to the newest N while summary covers the whole journal" {
  let root = fixture_root("bounded")
  write_fixture(root, "sessions/s1/journal.jsonl", journal_main)

  let limited = read_session_journal(root, "s1", max_events=3)
  assert_eq(limited.event_count, 10)
  assert_eq(limited.events.length(), 3)
  assert_eq(limited.events_truncated, true)
  assert_eq(t_u64_field(t_object(limited.events[0]), "seq"), 8UL)
  assert_eq(t_u64_field(t_object(limited.events[1]), "seq"), 9UL)
  assert_eq(t_u64_field(t_object(limited.events[2]), "seq"), 10UL)
  // The summary still counts every valid event, including starts outside the page.
  assert_eq(limited.summary.first_seq, 1UL)
  assert_eq(limited.summary.last_seq, 10UL)
  assert_eq(limited.summary.unknown.length(), 3)
  assert_eq(limited.summary.resume_count, 1)
  let summary_json = t_obj_field(t_object(limited.to_json()), "summary")
  assert_eq(t_int_field(summary_json, "event_count"), 10)
  assert_eq(t_int_field(summary_json, "returned_event_count"), 3)
  assert_eq(t_bool_field(summary_json, "events_truncated"), true)

  let none_returned = read_session_journal(root, "s1", max_events=0)
  assert_eq(none_returned.events.length(), 0)
  assert_eq(none_returned.event_count, 10)
  assert_eq(none_returned.events_truncated, true)

  let negative = read_session_journal(root, "s1", max_events=-5)
  assert_eq(negative.events.length(), 0)
  assert_eq(negative.events_truncated, true)

  let all_returned = read_session_journal(root, "s1", max_events=50)
  assert_eq(all_returned.events.length(), 10)
  assert_eq(all_returned.events_truncated, false)
  let obj = t_object(all_returned.to_json())
  assert_eq(
    t_int_field(t_obj_field(obj, "summary"), "returned_event_count"),
    10,
  )
  assert_eq(
    t_bool_field(t_obj_field(obj, "summary"), "events_truncated"),
    false,
  )
  cleanup_tree(root)
}

///|
test "reads never mutate the journal, checkpoint, transcript or session directory" {
  let root = fixture_root("read-only")
  let session_dir = t_join(t_join(root, "sessions"), "s1")
  let journal_path = t_join(session_dir, "journal.jsonl")
  let transcript_path = t_join(t_join(session_dir, "memory"), "transcript.json")
  let checkpoint_path = t_join(
    t_join(session_dir, "checkpoints"),
    "latest.json",
  )
  let meta_path = t_join(session_dir, "meta.json")
  write_fixture(root, "sessions/s1/journal.jsonl", journal_main)
  write_fixture(root, "sessions/s1/memory/transcript.json", "[]")
  write_fixture(
    root,
    "sessions/s1/checkpoints/latest.json",
    checkpoint_text(10, SHA_EMPTY_ARRAY),
  )
  write_fixture(root, "sessions/s1/meta.json", "{\"session\":\"s1\"}")
  let before_journal = read_fixture(journal_path)
  let before_transcript = read_fixture(transcript_path)
  let before_checkpoint = read_fixture(checkpoint_path)
  let before_meta = read_fixture(meta_path)
  let before_entries = list_dir_sorted(session_dir)

  // Read in several states and project twice: none of it may write.
  let first = read_session_journal(root, "s1")
  let _ = first.to_json().stringify()
  let _ = read_session_journal(root, "s1", max_events=1).to_json()
  write_fixture(
    root, "sessions/s1/memory/transcript.json", "[{\"role\":\"user\"}]",
  )
  let second = read_session_journal(root, "s1")
  assert_eq(second.checkpoint.state, "stale")
  let _ = second.to_json().stringify()

  // Restore the transcript text and compare every byte and the directory listing.
  @fs.write_string_to_file(transcript_path, "[]") catch {
    _ => abort("could not restore transcript fixture")
  }
  assert_eq(read_fixture(journal_path), before_journal)
  assert_eq(read_fixture(checkpoint_path), before_checkpoint)
  assert_eq(read_fixture(meta_path), before_meta)
  assert_eq(read_fixture(transcript_path), before_transcript)
  assert_eq(list_dir_sorted(session_dir), before_entries)
  cleanup_tree(root)
}

///|
test "the durable read model emits no recommendation wording in any state" {
  let root = fixture_root("no-policy")
  write_fixture(root, "sessions/s1/journal.jsonl", journal_main)
  write_fixture(root, "sessions/s1/memory/transcript.json", "[]")
  write_fixture(
    root,
    "sessions/s1/checkpoints/latest.json",
    checkpoint_text(10, SHA_EMPTY_ARRAY),
  )
  // Verified, stale, torn and invalid views: all facts, no advice.
  assert_no_policy_words(read_session_journal(root, "s1").to_json().stringify())
  write_fixture(
    root,
    "sessions/s1/checkpoints/latest.json",
    checkpoint_text(10, SHA_CHANGED),
  )
  assert_no_policy_words(read_session_journal(root, "s1").to_json().stringify())
  write_fixture(
    root, "sessions/s1/checkpoints/latest.json", "{\"journalSeq\":10,",
  )
  assert_no_policy_words(read_session_journal(root, "s1").to_json().stringify())
  write_fixture(root, "sessions/s1/journal.jsonl", "{\"broken\":")
  assert_no_policy_words(read_session_journal(root, "s1").to_json().stringify())
  assert_no_policy_words(
    read_session_journal(root, "does-not-exist").to_json().stringify(),
  )
  cleanup_tree(root)
}

///|
test "invalid session ids never read outside the sessions root" {
  let root = fixture_root("safe-id")
  ensure_dir(t_join(root, "sessions"))
  // A journal placed outside <home>/sessions must never be reachable through the id.
  write_fixture(root, "outside/journal.jsonl", journal_main)
  for id in ["../outside", "s1/../outside", "..", ".hidden", "a/b", "a\\b"] {
    let facts = read_session_journal(root, id)
    assert_eq(facts.available, false, msg="id " + id)
    assert_eq(facts.event_count, 0, msg="id " + id)
    assert_eq(facts.events.length(), 0, msg="id " + id)
    assert_eq(facts.session_dir_present, false, msg="id " + id)
    assert_eq(facts.warnings.length(), 1, msg="id " + id)
    assert_true(
      facts.warnings[0].contains("not one ordinary path component"),
      msg="id " + id,
    )
  }
  // A session directory without meta.json is still a session directory for durable facts.
  write_fixture(root, "sessions/plain/journal.jsonl", journal_main)
  let plain = read_session_journal(root, "plain")
  assert_true(plain.available)
  assert_eq(plain.event_count, 10)
  cleanup_tree(root)
}
