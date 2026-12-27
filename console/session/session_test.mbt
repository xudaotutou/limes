// Blackbox tests for console/session, mirroring crates/session/tests/session.rs: everything
// goes through the public API, the way the console API and the host's terminal commands use it.
// Whitebox-only checks (symlink creation, a held flock, a live SIGUSR1 stop) live in
// session_wbtest.mbt.

///|
const TRANSCRIPT : String = "[{\"role\":\"system\",\"content\":\"you are an agent\"}," +
  "{\"role\":\"user\",\"content\":\"tidy the build\"}," +
  "{\"role\":\"assistant\",\"content\":\"{\\\"action\\\":\\\"exec\\\",\\\"shell\\\":\\\"make\\\"}\"}," +
  "{\"role\":\"user\",\"content\":\"\\n[exit 0]\\nbuild ok\"}," +
  "{\"role\":\"user\",\"content\":\"[human] use make -j4\"}," +
  "{\"role\":\"user\",\"content\":\"[turn 1 | 5 msgs | 3s]\"}]"

///|
const LEDGER : String = "{\"id\":1,\"event\":\"start\",\"kind\":\"shell\",\"at\":\"log/tasks/1.log\"}\n" +
  "{\"id\":1,\"event\":\"end\",\"kind\":\"shell\",\"at\":\"log/tasks/1.log\",\"state\":\"done\",\"exit\":0,\"output\":\"\"}\n" +
  "{\"id\":2,\"event\":\"start\",\"kind\":\"agent\",\"at\":\"agents/agent-2\"}\n" +
  "{\"id\":2,\"event\":\"end\",\"kind\":\"agent\",\"at\":\"agents/agent-2\",\"state\":\"cancelled\"}\n"

///|
fn test_join(base : String, name : String) -> String {
  if name == "" {
    base
  } else if base == "" {
    name
  } else if base.has_suffix("/") {
    base + name
  } else {
    base + "/" + name
  }
}

///|
fn test_dirname(path : String) -> String {
  let trimmed = path.trim_end(chars="/").to_owned()
  if trimmed == "" {
    return ""
  }
  match trimmed.rev_find("/") {
    Some(index) =>
      if index == 0 {
        "/"
      } else {
        trimmed.exact_view(end=index).to_owned()
      }
    None => ""
  }
}

///|
fn test_is_dir(path : String) -> Bool {
  @fs.is_dir(path) catch {
    _ => false
  }
}

///|
fn test_mkdir_all(path : String) -> Unit {
  if path == "" || path == "/" || test_is_dir(path) {
    return
  }
  let parent = test_dirname(path)
  if parent != "" {
    test_mkdir_all(parent)
  }
  @fs.create_dir(path) catch {
    _ => ()
  }
}

///|
fn test_remove_tree(path : String) -> Unit {
  if !@fs.path_exists(path) {
    return
  }
  let names = @fs.read_dir(path) catch { _ => return }
  for name in names.to_owned() {
    let child = test_join(path, name)
    if test_is_dir(child) {
      test_remove_tree(child)
    } else {
      @fs.remove_file(child) catch {
        _ => ()
      }
    }
  }
  @fs.remove_dir(path) catch {
    _ => ()
  }
}

///|
fn test_read_text(path : String) -> String {
  @fs.read_file_to_string(path) catch {
    _ => ""
  }
}

///|
struct Fixture {
  root : String
}

///|
fn fixture_new(tag : String) -> Fixture {
  let base = match @env.get_env_var("TMPDIR") {
    Some(tmp) => if tmp == "" { "/tmp" } else { tmp }
    None => "/tmp"
  }
  let root = base + "/limes-session-mbt-" + tag
  test_remove_tree(root)
  test_mkdir_all(root)
  { root, }
}

///|
fn Fixture::home(self : Fixture) -> String {
  self.root
}

///|
fn Fixture::session_dir(self : Fixture, id : String) -> String {
  let dir = test_join(test_join(self.root, "sessions"), id)
  test_mkdir_all(dir)
  dir
}

///|
fn Fixture::write(
  self : Fixture,
  session : String,
  relative : String,
  text : String,
) -> Unit raise {
  let path = test_join(self.session_dir(session), relative)
  test_mkdir_all(test_dirname(path))
  @fs.write_string_to_file(path, text) catch {
    error =>
      fail("could not write fixture " + path + ": " + @debug.to_string(error))
  }
}

///|
fn Fixture::cleanup(self : Fixture) -> Unit {
  test_remove_tree(self.root)
}

///|
fn open_ok(dir : String) -> @session.Session raise {
  match @session.Session::open(dir) {
    Ok(session) => session
    Err(message) => fail(message)
  }
}

///|
fn expect_err(result : Result[Unit, String]) -> String raise {
  match result {
    Ok(_) => fail("expected an error, got Ok")
    Err(message) => message
  }
}

///|
fn merged_fixture(tag : String) -> (Fixture, @session.Session) raise {
  let fixture = fixture_new(tag)
  fixture.write(
    "demo", "meta.json", "{\"session\":\"demo\",\"task\":\"tidy\",\"started\":\"epoch:200\"}",
  )
  fixture.write("demo", "transcript.json", TRANSCRIPT)
  fixture.write("demo", "log/tasks/index.jsonl", LEDGER)
  let session = open_ok(fixture.session_dir("demo"))
  (fixture, session)
}

///|
fn has_detail(events : Array[@session.Event], text : String) -> Bool {
  for event in events {
    if event.detail == text {
      return true
    }
  }
  false
}

///|
test "blackbox: the canonical transcript is read from the memory directory first" {
  let fixture = fixture_new("memory-first")
  fixture.write("demo", "meta.json", "{\"session\":\"demo\"}")
  fixture.write("demo", "memory/transcript.json", TRANSCRIPT)
  // A stale legacy file must not win over the canonical copy the model edits.
  fixture.write(
    "demo", "transcript.json", "[{\"role\":\"system\",\"content\":\"stale\"}]",
  )
  let dir = fixture.session_dir("demo")
  let session = open_ok(dir)
  assert_eq(
    session.transcript_path(),
    test_join(test_join(dir, "memory"), "transcript.json"),
  )
  let events = session.timeline(None)
  assert_eq(events[0].kind, @session.EventKind::System)
  assert_eq(events[0].detail, "you are an agent")
  fixture.cleanup()
}

///|
test "blackbox: a session that predates the move reads through the legacy path" {
  let (fixture, session) = merged_fixture("legacy-fallback")
  let dir = fixture.session_dir("demo")
  assert_eq(session.transcript_path(), test_join(dir, "transcript.json"))
  assert_eq(session.timeline(None).length() > 0, true)
  fixture.cleanup()
}

///|
test "blackbox: meta takes defaults for missing or malformed fields" {
  let fixture = fixture_new("meta")
  let dir = fixture.session_dir("m")

  // No meta.json at all: defaults, no panic.
  let session = open_ok(dir)
  let meta = session.meta()
  assert_eq(meta.status, "unknown")
  assert_eq(meta.turns, 0UL)
  assert_eq(meta.cost_usd, 0.0)
  assert_eq(meta.finished, None)
  assert_eq(meta.summary, None)
  assert_eq(meta.started, "")
  assert_eq(meta.is_running(), false)
  assert_eq(meta.is_terminal(), false)
  assert_eq(session.id(), "m")

  // A partial file keeps what it has and defaults the rest.
  fixture.write("m", "meta.json", "{\"session\":\"m\",\"turns\":7}")
  let meta = session.meta()
  assert_eq(meta.session, "m")
  assert_eq(meta.turns, 7UL)
  assert_eq(meta.status, "unknown")
  assert_eq(meta.cost_usd, 0.0)
  assert_eq(meta.in_tokens, 0UL)
  assert_eq(meta.is_running(), false)
  assert_eq(meta.is_terminal(), false)

  // Garbage is an absence, not a crash; the id falls back to the directory name.
  fixture.write("m", "meta.json", "not json at all")
  let meta = session.meta()
  assert_eq(meta.status, "unknown")
  assert_eq(meta.session, "")
  assert_eq(session.id(), "m")

  // A terminal status is recognised, and a wrong type is ignored rather than fatal.
  fixture.write(
    "m", "meta.json", "{\"session\":\"m\",\"status\":\"done\",\"turns\":\"three\",\"cost_usd\":\"free\",\"finished\":\"epoch:300\"}",
  )
  let meta = session.meta()
  assert_eq(meta.is_terminal(), true)
  assert_eq(meta.is_running(), false)
  assert_eq(meta.finished, Some("epoch:300"))
  assert_eq(meta.turns, 0UL)
  assert_eq(meta.cost_usd, 0.0)

  // A running status is live, not terminal.
  fixture.write("m", "meta.json", "{\"session\":\"m\",\"status\":\"running\"}")
  assert_eq(session.meta().is_running(), true)
  assert_eq(session.meta().is_terminal(), false)

  // Non-object JSON and nulls are an absence too.
  fixture.write("m", "meta.json", "[]")
  assert_eq(session.meta().status, "unknown")
  fixture.write("m", "meta.json", "null")
  assert_eq(session.meta().session, "")
  fixture.cleanup()
}

///|
test "blackbox: timeline merges the transcript then the task ledger" {
  let (fixture, session) = merged_fixture("order")
  let events = session.timeline(None)
  let kinds : Array[@session.EventKind] = [
    @session.EventKind::System,
    @session.EventKind::Tool,
    @session.EventKind::Model,
    @session.EventKind::Tool,
    @session.EventKind::Human,
    @session.EventKind::Status,
    @session.EventKind::Task,
    @session.EventKind::Done,
    @session.EventKind::Task,
    @session.EventKind::Done,
  ]
  let actual_kinds : Array[@session.EventKind] = []
  for event in events {
    actual_kinds.push(event.kind)
  }
  assert_eq(actual_kinds, kinds)
  for index in 0..<events.length() {
    assert_eq(events[index].seq, index)
  }
  // The human line is shown without the guest's [human] transport prefix.
  let human = events[4]
  assert_eq(human.kind, @session.EventKind::Human)
  assert_eq(human.detail, "use make -j4")
  // The assistant reply and the tool output keep their content as written.
  assert_eq(events[2].detail, "{\"action\":\"exec\",\"shell\":\"make\"}")
  assert_eq(events[3].detail, "\n[exit 0]\nbuild ok")
  assert_eq(events[5].detail, "[turn 1 | 5 msgs | 3s]")
  // Task lines are phrased by the crate, not copied as JSON.
  assert_eq(has_detail(events, "shell task 1 started"), true)
  assert_eq(has_detail(events, "shell task 1 done (exit 0)"), true)
  assert_eq(has_detail(events, "agent task 2 started"), true)
  assert_eq(has_detail(events, "agent task 2 cancelled"), true)
  // Neither the transcript nor the task ledger records a timestamp today.
  for event in events {
    assert_eq(event.at, None)
  }
  fixture.cleanup()
}

///|
test "blackbox: timeline since pages by absolute seq" {
  let (fixture, session) = merged_fixture("since")
  let all = session.timeline(None)
  assert_eq(all.length(), 10)
  let first_page = session.timeline(Some(0))
  assert_eq(first_page.length(), 9)
  assert_eq(first_page[0].seq, 1)
  let middle = session.timeline(Some(4))
  assert_eq(middle.length(), 5)
  assert_eq(middle[0].seq, 5)
  assert_eq(middle[middle.length() - 1].seq, 9)
  assert_eq(session.timeline(Some(9)).length(), 0)
  assert_eq(session.timeline(Some(2147483647)).length(), 0)
  fixture.cleanup()
}

///|
test "blackbox: ledger events carry a timestamp when the ledger records one" {
  let fixture = fixture_new("ledger-ts")
  fixture.write("d", "meta.json", "{\"session\":\"d\"}")
  fixture.write(
    "d", "log/tasks/index.jsonl", "{\"id\":3,\"event\":\"end\",\"kind\":\"shell\",\"state\":\"failed\",\"error\":\"boom\",\"ts\":1796842565}\n",
  )
  let session = open_ok(fixture.session_dir("d"))
  let events = session.timeline(None)
  assert_eq(events.length(), 1)
  assert_eq(events[0].kind, @session.EventKind::Done)
  assert_eq(events[0].detail, "shell task 3 failed: boom")
  assert_eq(events[0].at, Some("epoch:1796842565"))
  fixture.cleanup()
}

///|
test "blackbox: ledger phrasing covers done with exit, failed default, cancelled and other states" {
  let fixture = fixture_new("ledger-phrasing")
  fixture.write("d", "meta.json", "{\"session\":\"d\"}")
  fixture.write(
    "d",
    "log/tasks/index.jsonl",
    "{\"id\":1,\"event\":\"end\",\"kind\":\"shell\",\"state\":\"done\"}\n" +
    "{\"id\":2,\"event\":\"end\",\"state\":\"failed\"}\n" +
    "{\"id\":3,\"event\":\"end\",\"kind\":\"agent\",\"state\":\"cancelled\"}\n" +
    "{\"id\":4,\"event\":\"end\",\"kind\":\"agent\",\"state\":\"paused\"}\n" +
    "{\"id\":5,\"event\":\"end\",\"kind\":\"shell\",\"state\":\"done\",\"exit\":7}\n",
  )
  let session = open_ok(fixture.session_dir("d"))
  let events = session.timeline(None)
  assert_eq(events.length(), 5)
  assert_eq(events[0].detail, "shell task 1 done")
  assert_eq(events[0].kind, @session.EventKind::Done)
  assert_eq(events[1].detail, "shell task 2 failed: unknown error")
  assert_eq(events[1].kind, @session.EventKind::Done)
  assert_eq(events[2].detail, "agent task 3 cancelled")
  assert_eq(events[2].kind, @session.EventKind::Done)
  assert_eq(events[3].detail, "agent task 4 paused")
  assert_eq(events[3].kind, @session.EventKind::Task)
  assert_eq(events[4].detail, "shell task 5 done (exit 7)")
  fixture.cleanup()
}

///|
test "blackbox: timeline tolerates a torn transcript and ledger" {
  let fixture = fixture_new("torn")
  fixture.write("t", "meta.json", "{\"session\":\"t\"}")
  // A rename caught mid-write is not valid JSON; a partial ledger line is skipped.
  fixture.write(
    "t", "transcript.json", "[{\"role\":\"user\",\"content\":\"half",
  )
  fixture.write(
    "t", "log/tasks/index.jsonl", "{\"id\":1,\"event\":\"start\",\"kind\":\"shell\"}\n{\"id\":2,\"event\":\"st",
  )
  let session = open_ok(fixture.session_dir("t"))
  let events = session.timeline(None)
  assert_eq(events.length(), 1)
  assert_eq(events[0].detail, "shell task 1 started")
  fixture.cleanup()
}

///|
test "blackbox: transcript shapes: blocks, unknown roles, missing content, leading whitespace" {
  let fixture = fixture_new("shapes")
  fixture.write("t", "meta.json", "{\"session\":\"t\"}")
  fixture.write(
    "t",
    "transcript.json",
    "[" +
    "{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"first\"},{\"text\":\"second\"},{\"content\":\"third\"},{\"other\":1}]}," +
    "{\"role\":\"user\",\"content\":\"  \\n[human]   padded  \"}," +
    "{\"role\":\"user\",\"content\":\"  [turn 2 | 1 msg | 1s]\"}," +
    "{\"role\":\"tool\",\"content\":\"what\"}," +
    "{\"role\":\"user\",\"content\":null}," +
    "{\"role\":\"assistant\",\"content\":123}," +
    "{\"role\":\"assistant\"}," +
    "42," +
    "{\"role\":\"system\",\"content\":\"\"}," +
    "{\"role\":\"assistant\",\"content\":{\"b\":2,\"a\":1}}," +
    "{\"role\":\"assistant\",\"content\":true}" +
    "]",
  )
  let session = open_ok(fixture.session_dir("t"))
  let events = session.timeline(None)
  assert_eq(events.length(), 11)
  assert_eq(events[0].kind, @session.EventKind::Model)
  assert_eq(events[0].detail, "first\nsecond\nthird")
  assert_eq(events[1].kind, @session.EventKind::Human)
  assert_eq(events[1].detail, "padded  ")
  assert_eq(events[2].kind, @session.EventKind::Status)
  assert_eq(events[2].detail, "  [turn 2 | 1 msg | 1s]")
  assert_eq(events[3].kind, @session.EventKind::Unknown)
  assert_eq(events[3].detail, "what")
  assert_eq(events[4].kind, @session.EventKind::Tool)
  assert_eq(events[4].detail, "")
  assert_eq(events[5].kind, @session.EventKind::Model)
  assert_eq(events[5].detail, "123")
  assert_eq(events[6].kind, @session.EventKind::Model)
  assert_eq(events[6].detail, "")
  // A message that is not an object has no role (unknown) and no content (null -> "").
  assert_eq(events[7].kind, @session.EventKind::Unknown)
  assert_eq(events[7].detail, "")
  assert_eq(events[8].kind, @session.EventKind::System)
  assert_eq(events[8].detail, "")
  // Other JSON content renders the way serde_json's Display does: compact, object
  // keys sorted (serde_json's default map is a BTreeMap).
  assert_eq(events[9].kind, @session.EventKind::Model)
  assert_eq(events[9].detail, "{\"a\":1,\"b\":2}")
  assert_eq(events[10].kind, @session.EventKind::Model)
  assert_eq(events[10].detail, "true")
  // A transcript that is not an array is an empty timeline, not an error.
  fixture.write("t", "transcript.json", "{\"role\":\"system\"}")
  assert_eq(session.timeline(None).length(), 0)
  fixture.cleanup()
}

///|
test "blackbox: send_human appends to the human inbox and never rewrites the transcript" {
  @env.unset_env_var("LIMES_HUMAN_DIR")
  let fixture = fixture_new("send")
  fixture.write("demo", "meta.json", "{\"session\":\"demo\"}")
  fixture.write("demo", "transcript.json", "ORIGINAL TRANSCRIPT")
  let dir = fixture.session_dir("demo")
  let session = open_ok(dir)
  assert_eq(
    expect_err(session.send_human("")),
    "refusing to send an empty message to the human inbox",
  )
  assert_eq(
    expect_err(session.send_human("  \n")),
    "refusing to send an empty message to the human inbox",
  )
  assert_eq(
    expect_err(session.send_human("\n\n")),
    "refusing to send an empty message to the human inbox",
  )
  assert_eq(
    expect_err(session.send_human("\u{00A0}")),
    "refusing to send an empty message to the human inbox",
  )
  assert_eq(session.send_human("please run the tests"), Ok(()))
  assert_eq(session.send_human("and then stop"), Ok(()))
  let inbox = test_join(test_join(dir, "human"), "inbox.jsonl")
  assert_eq(@fs.path_exists(inbox), true)
  assert_eq(test_read_text(inbox), "please run the tests\nand then stop\n")
  // Append-only: the legacy location is not written and the transcript is untouched.
  assert_eq(@fs.path_exists(test_join(dir, "inbox.jsonl")), false)
  assert_eq(
    test_read_text(test_join(dir, "transcript.json")),
    "ORIGINAL TRANSCRIPT",
  )
  // Trailing CR/LF is stripped; interior and trailing spaces are content.
  assert_eq(session.send_human("line with newline\r\n\n"), Ok(()))
  assert_eq(session.send_human("trailing space  "), Ok(()))
  assert_eq(
    test_read_text(inbox),
    "please run the tests\nand then stop\nline with newline\ntrailing space  \n",
  )
  fixture.cleanup()
}

///|
test "blackbox: send_human follows LIMES_HUMAN_DIR like the host does" {
  @env.unset_env_var("LIMES_HUMAN_DIR")
  let fixture = fixture_new("human-dir")
  fixture.write("a", "meta.json", "{\"session\":\"a\"}")
  let dir_a = fixture.session_dir("a")
  let moved = test_join(fixture.home(), "moved-human")
  @env.set_env_var("LIMES_HUMAN_DIR", moved)
  let session = open_ok(dir_a)
  assert_eq(session.send_human("through the moved dir"), Ok(()))
  @env.unset_env_var("LIMES_HUMAN_DIR")
  assert_eq(
    test_read_text(test_join(moved, "inbox.jsonl")),
    "through the moved dir\n",
  )
  assert_eq(@fs.path_exists(test_join(dir_a, "human")), false)

  // Relative: joined onto the session directory, like the host.
  fixture.write("b", "meta.json", "{\"session\":\"b\"}")
  let dir_b = fixture.session_dir("b")
  @env.set_env_var("LIMES_HUMAN_DIR", "outside-human")
  let session_b = open_ok(dir_b)
  assert_eq(session_b.send_human("relative"), Ok(()))
  @env.unset_env_var("LIMES_HUMAN_DIR")
  assert_eq(
    test_read_text(test_join(test_join(dir_b, "outside-human"), "inbox.jsonl")),
    "relative\n",
  )

  // The same resolution through the free functions.
  assert_eq(
    @session.human_inbox_path(dir_b),
    test_join(test_join(dir_b, "human"), "inbox.jsonl"),
  )
  assert_eq(
    @session.human_inbox_for(fixture.home(), "b"),
    test_join(test_join(dir_b, "human"), "inbox.jsonl"),
  )
  fixture.cleanup()
}

///|
test "blackbox: top-level send_human and send_human_at resolve and append raw lines" {
  @env.unset_env_var("LIMES_HUMAN_DIR")
  let fixture = fixture_new("top-send")
  let home = fixture.home()
  fixture.write("demo", "meta.json", "{\"session\":\"demo\"}")
  fixture.write("demo", "transcript.json", "ORIGINAL")
  // Launched sessions have <home>/human/<id>; that directory wins over <session>/human.
  test_mkdir_all(test_join(test_join(home, "human"), "demo"))
  assert_eq(@session.send_human(home, "demo", "via launched"), Ok(()))
  assert_eq(
    test_read_text(
      test_join(test_join(test_join(home, "human"), "demo"), "inbox.jsonl"),
    ),
    "via launched\n",
  )
  let dir_demo = fixture.session_dir("demo")
  assert_eq(@fs.path_exists(test_join(dir_demo, "human")), false)
  // A session started by hand has no <home>/human/<id>, so <session>/human is used.
  fixture.write("manual", "meta.json", "{\"session\":\"manual\"}")
  assert_eq(@session.send_human(home, "manual", "via session"), Ok(()))
  let dir_manual = fixture.session_dir("manual")
  assert_eq(
    test_read_text(test_join(test_join(dir_manual, "human"), "inbox.jsonl")),
    "via session\n",
  )
  // The low-level door writes text + newline as given (Rust limes_session::send_human):
  // no trimming, no blank check. The HTTP handler validates its own body first.
  assert_eq(@session.send_human(home, "manual", "raw\r\n"), Ok(()))
  assert_eq(
    test_read_text(test_join(test_join(dir_manual, "human"), "inbox.jsonl")),
    "via session\nraw\r\n\n",
  )
  assert_eq(@session.send_human(home, "manual", ""), Ok(()))
  // send_human_at resolves an explicit human directory, for the launcher's shared claim.
  let claim = test_join(home, "claim")
  assert_eq(@session.send_human_at(claim, "through the claim"), Ok(()))
  assert_eq(
    test_read_text(test_join(claim, "inbox.jsonl")),
    "through the claim\n",
  )
  assert_eq(
    @session.human_inbox_for(home, "manual"),
    test_join(test_join(dir_manual, "human"), "inbox.jsonl"),
  )
  fixture.cleanup()
}

///|
test "blackbox: request_stop without a host pid appends the io error like Rust" {
  let fixture = fixture_new("stop-missing")
  fixture.write("demo", "meta.json", "{\"session\":\"demo\"}")
  fixture.write("demo", "transcript.json", "ORIGINAL TRANSCRIPT")
  let dir = fixture.session_dir("demo")
  let session = open_ok(dir)
  let error = expect_err(session.request_stop())
  // The context is anyhow's with_context: it appends std::io::Error's Display.
  assert_eq(
    error,
    "no running host for this session (" +
    test_join(dir, "host.pid") +
    " is missing; only a live `limes run` publishes it): No such file or directory (os error 2)",
  )
  // Nothing was signalled, nothing was written: no stop file, transcript untouched.
  assert_eq(@fs.path_exists(test_join(dir, "stop")), false)
  assert_eq(
    test_read_text(test_join(dir, "transcript.json")),
    "ORIGINAL TRANSCRIPT",
  )
  fixture.cleanup()
}

///|
test "blackbox: request_stop malformed pid messages carry Rust's ParseIntError text" {
  let fixture = fixture_new("stop-malformed")
  fixture.write("demo", "meta.json", "{\"session\":\"demo\"}")
  fixture.write("demo", "transcript.json", "ORIGINAL TRANSCRIPT")
  let dir = fixture.session_dir("demo")
  let session = open_ok(dir)
  let context = test_join(dir, "host.pid") + " does not name a process id: "
  let cases : Array[(String, String)] = [
    ("not-a-pid\n", "\"not-a-pid\": invalid digit found in string"),
    ("", "\"\": cannot parse integer from empty string"),
    ("  \n\t", "\"\": cannot parse integer from empty string"),
    ("+\n", "\"+\": invalid digit found in string"),
    ("-\n", "\"-\": invalid digit found in string"),
    ("12x\n", "\"12x\": invalid digit found in string"),
    ("5.0\n", "\"5.0\": invalid digit found in string"),
    ("0x10\n", "\"0x10\": invalid digit found in string"),
    // The trimmed text is rendered with Rust's Debug for str ({:?}): quotes,
    // backslashes and control characters are escaped; single quotes are not.
    ("a\"b\n", "\"a\\\"b\": invalid digit found in string"),
    ("a\\b\n", "\"a\\\\b\": invalid digit found in string"),
    ("a'b\n", "\"a'b\": invalid digit found in string"),
    ("a\tb\n", "\"a\\tb\": invalid digit found in string"),
    ("a\u{1}b\n", "\"a\\u{1}b\": invalid digit found in string"),
    ("a\u{7f}b\n", "\"a\\u{7f}b\": invalid digit found in string"),
    ("  x  \n", "\"x\": invalid digit found in string"),
    ("2147483648\n", "\"2147483648\": number too large to fit in target type"),
    ("-2147483649\n", "\"-2147483649\": number too small to fit in target type"),
    (
      "99999999999999999999\n", "\"99999999999999999999\": number too large to fit in target type",
    ),
    (
      "99999999999999999999x\n", "\"99999999999999999999x\": number too large to fit in target type",
    ),
    (
      "-99999999999999999999x\n", "\"-99999999999999999999x\": number too small to fit in target type",
    ),
  ]
  for case in cases {
    fixture.write("demo", "host.pid", case.0)
    assert_eq(expect_err(session.request_stop()), context + case.1)
  }
  assert_eq(
    test_read_text(test_join(dir, "transcript.json")),
    "ORIGINAL TRANSCRIPT",
  )
  fixture.cleanup()
}

///|
test "blackbox: request_stop stale and invalid-pid errors have no inner suffix" {
  let fixture = fixture_new("stop-stale")
  fixture.write("demo", "meta.json", "{\"session\":\"demo\"}")
  fixture.write("demo", "transcript.json", "ORIGINAL TRANSCRIPT")
  let dir = fixture.session_dir("demo")
  let session = open_ok(dir)
  let pid_path = test_join(dir, "host.pid")
  // A pid no process can hold: liveness fails before any signal is sent.
  fixture.write("demo", "host.pid", "2147483647\n")
  assert_eq(
    expect_err(session.request_stop()),
    pid_path +
    " names pid 2147483647, which is not a running limes host; the file is stale",
  )
  // Zero / negative pids are rejected as invalid before liveness is asked.
  fixture.write("demo", "host.pid", "0\n")
  assert_eq(
    expect_err(session.request_stop()),
    pid_path + " names an invalid pid 0",
  )
  fixture.write("demo", "host.pid", "-7\n")
  assert_eq(
    expect_err(session.request_stop()),
    pid_path + " names an invalid pid -7",
  )
  assert_eq(
    test_read_text(test_join(dir, "transcript.json")),
    "ORIGINAL TRANSCRIPT",
  )
  fixture.cleanup()
}

///|
#cfg(not(platform="windows"))
test "blackbox: request_stop read failures append the io error like Rust" {
  let fixture = fixture_new("stop-readerr")
  // host.pid is a directory: open succeeds, read fails with EISDIR.
  let dir = fixture.session_dir("dirpid")
  test_mkdir_all(test_join(dir, "host.pid"))
  let session = open_ok(dir)
  assert_eq(
    expect_err(session.request_stop()),
    "no running host for this session (" +
    test_join(dir, "host.pid") +
    " is missing; only a live `limes run` publishes it): Is a directory (os error 21)",
  )
  // Invalid UTF-8: Rust read_to_string's io::Error text.
  let dir = fixture.session_dir("badutf8")
  @fs.write_file(
    test_join(dir, "host.pid"),
    b"\xff\xfe",
    sync=@fs.SyncMode::NoSync,
  ) catch {
    _ => fail("could not write invalid UTF-8 host.pid")
  }
  let session = open_ok(dir)
  assert_eq(
    expect_err(session.request_stop()),
    "no running host for this session (" +
    test_join(dir, "host.pid") +
    " is missing; only a live `limes run` publishes it): stream did not contain valid UTF-8",
  )
  fixture.cleanup()
}

///|
test "blackbox: list finds sessions newest first and skips non-sessions" {
  let fixture = fixture_new("list")
  fixture.write(
    "old", "meta.json", "{\"session\":\"old\",\"started\":\"epoch:100\"}",
  )
  fixture.write(
    "new", "meta.json", "{\"session\":\"new\",\"started\":\"epoch:200\"}",
  )
  // Order is byte-lexicographic (Rust String Ord), not numeric and not shortlex:
  // descending on "epoch:90" vs "epoch:200" puts "epoch:90" first because '9' > '2'
  // (shortlex would put the longer "epoch:200" first), and the epoch:200 tie breaks
  // by session id: "a-very-long-id" before "ab" because '-' < 'b'.
  fixture.write(
    "short", "meta.json", "{\"session\":\"short\",\"started\":\"epoch:90\"}",
  )
  fixture.write(
    "alpha", "meta.json", "{\"session\":\"alpha\",\"started\":\"epoch:200\"}",
  )
  fixture.write(
    "ab", "meta.json", "{\"session\":\"ab\",\"started\":\"epoch:200\"}",
  )
  fixture.write(
    "a-very-long-id", "meta.json", "{\"session\":\"a-very-long-id\",\"started\":\"epoch:200\"}",
  )
  // A directory with no meta.json is not a session yet.
  ignore(fixture.session_dir("not-yet"))
  // A meta.json without a session id is not one either.
  fixture.write("nameless", "meta.json", "{\"turns\":3}")
  // A plain file under sessions/ is not a session either.
  @fs.write_string_to_file(
    test_join(test_join(fixture.home(), "sessions"), "file.txt"),
    "x",
  ) catch {
    _ => ()
  }

  let sessions = @session.Session::list(fixture.home())
  let ids : Array[String] = []
  for info in sessions {
    ids.push(info.id())
  }
  assert_eq(ids, ["short", "a-very-long-id", "ab", "alpha", "new", "old"])
  for info in sessions {
    assert_eq(info.running, false)
  }
  assert_eq(sessions[0].session() is Ok(_), true)
  fixture.cleanup()
}

///|
test "blackbox: list of a missing home is empty rather than an error" {
  let missing = "/tmp/limes-session-mbt-no-home"
  test_remove_tree(missing)
  let sessions = @session.Session::list(missing)
  assert_eq(sessions.length(), 0)
}

///|
test "blackbox: open refuses a missing directory and a non-directory" {
  let missing = "/tmp/limes-session-mbt-missing-session"
  test_remove_tree(missing)
  let error = match @session.Session::open(missing) {
    Ok(_) => fail("expected open to refuse a missing directory")
    Err(message) => message
  }
  assert_eq(error.contains("no session directory"), true, msg=error)
  let fixture = fixture_new("open-file")
  let file = test_join(fixture.home(), "not-a-dir")
  @fs.write_string_to_file(file, "x") catch {
    _ => fail("write")
  }
  let error = match @session.Session::open(file) {
    Ok(_) => fail("expected open to refuse a regular file")
    Err(message) => message
  }
  assert_eq(error.contains("no session directory"), true, msg=error)
  fixture.cleanup()
}

///|
test "blackbox: the timeline cache refreshes only when a source changed" {
  let fixture = fixture_new("cache")
  fixture.write("demo", "meta.json", "{\"session\":\"demo\"}")
  fixture.write(
    "demo", "transcript.json", "[{\"role\":\"user\",\"content\":\"one\"}]",
  )
  let dir = fixture.session_dir("demo")
  let session = open_ok(dir)
  let cache = @session.TimelineCache::new()
  assert_eq(cache.events(session).length(), 1)
  let first_stamp = session.source_stamp()
  // Same fingerprint: the cached copy is reused.
  assert_eq(cache.events(session).length(), 1)
  assert_eq(session.source_stamp(), first_stamp)
  fixture.write(
    "demo", "transcript.json", "[{\"role\":\"user\",\"content\":\"one\"},{\"role\":\"assistant\",\"content\":\"two\"}]",
  )
  let events = cache.events(session)
  assert_eq(events.length(), 2)
  assert_eq(events[1].kind, @session.EventKind::Model)
  assert_eq(events[1].seq, 1)
  let after = cache.since(session, Some(0))
  assert_eq(after.length(), 1)
  assert_eq(after[0].seq, 1)
  fixture.write(
    "demo", "log/tasks/index.jsonl", "{\"id\":4,\"event\":\"start\",\"kind\":\"shell\"}\n",
  )
  assert_eq(cache.events(session).length(), 3)
  // invalidate() drops the cache; the next call re-reads the same answer.
  cache.invalidate()
  assert_eq(cache.events(session).length(), 3)
  assert_eq(cache.since(session, None).length(), 3)
  fixture.cleanup()
}

///|
test "blackbox: the exec record appears in the timeline" {
  let fixture = fixture_new("exec-timeline")
  let dir = fixture.session_dir("s")
  fixture.write(
    "s",
    "exec.jsonl",
    "{\"ts\":1700000000,\"seq\":1,\"kind\":\"exec\",\"shell\":\"make -j4\"," +
    "\"workdir\":\"/work\",\"exit\":0,\"duration_ms\":1200,\"truncated\":false," +
    "\"stopped_early\":false,\"prev\":\"00\",\"hash\":\"11\"}\n" +
    "{\"ts\":1700000001,\"seq\":2,\"kind\":\"background\",\"shell\":\"tail -f log\"," +
    "\"workdir\":\"/work\",\"exit\":null,\"duration_ms\":0,\"truncated\":false," +
    "\"stopped_early\":false,\"prev\":\"11\",\"hash\":\"22\"}\n",
  )
  let session = open_ok(dir)
  let events = session.timeline(None)
  let commands : Array[String] = []
  let ats : Array[String?] = []
  for event in events {
    if event.detail.has_prefix("$ ") {
      commands.push(event.detail)
      ats.push(event.at)
    }
  }
  assert_eq(commands, [
    "$ make -j4 → exit 0, 1200 ms", "$ tail -f log → started in the background",
  ])
  assert_eq(ats, [Some("epoch:1700000000"), Some("epoch:1700000001")])
  for event in events {
    assert_eq(event.kind, @session.EventKind::Tool)
  }
  fixture.cleanup()
}

///|
test "blackbox: exec events from agents are prefixed, sorted by timestamp, ties in insertion order" {
  let fixture = fixture_new("exec-agents")
  fixture.write(
    "s",
    "exec.jsonl",
    "{\"ts\":100,\"shell\":\"s1\",\"exit\":0,\"duration_ms\":1}\n" +
    "{\"ts\":50,\"shell\":\"s2\",\"exit\":2,\"duration_ms\":3,\"stopped_early\":true}\n",
  )
  // Agent directories are sorted lexicographically (agent-10 before agent-2), not
  // shortlex; ties on ts then keep that insertion order via a stable sort.
  fixture.write(
    "s", "agents/agent-2/exec.jsonl", "{\"ts\":50,\"shell\":\"two\",\"exit\":null,\"duration_ms\":0,\"stopped_early\":true}\n",
  )
  fixture.write(
    "s", "agents/agent-10/exec.jsonl", "{\"ts\":50,\"shell\":\"ten\",\"exit\":0,\"duration_ms\":1}\n",
  )
  fixture.write(
    "s", "agents/agent-b/exec.jsonl", "{\"ts\":100,\"shell\":\"b1\",\"exit\":1,\"duration_ms\":1}\n",
  )
  // A non-directory under agents/ is not an agent.
  fixture.write("s", "agents/notes.txt", "ignore me")
  let session = open_ok(fixture.session_dir("s"))
  let events = session.timeline(None)
  let details : Array[String] = []
  for event in events {
    details.push(event.detail)
  }
  // Sorted by ts ascending (50 then 100); equal timestamps keep insertion order:
  // session commands first (s1 ts=100, s2 ts=50), then agents sorted lexicographically
  // (agent-10, agent-2, agent-b).
  assert_eq(details, [
    "$ s2 → exit 2, 3 ms, stopped early", "[agent-10] $ ten → exit 0, 1 ms",
    "[agent-2] $ two → started in the background, stopped early", "$ s1 → exit 0, 1 ms",
    "[agent-b] $ b1 → exit 1, 1 ms",
  ])
  fixture.cleanup()
}

///|
test "blackbox: the exec record goes between the transcript and the task ledger" {
  let fixture = fixture_new("exec-order")
  fixture.write("s", "meta.json", "{\"session\":\"s\"}")
  fixture.write(
    "s", "transcript.json", "[{\"role\":\"system\",\"content\":\"sys\"}]",
  )
  fixture.write(
    "s", "exec.jsonl", "{\"ts\":5,\"shell\":\"echo hi\",\"exit\":0,\"duration_ms\":2}\n",
  )
  fixture.write(
    "s", "log/tasks/index.jsonl", "{\"id\":1,\"event\":\"start\",\"kind\":\"shell\"}\n",
  )
  let session = open_ok(fixture.session_dir("s"))
  let events = session.timeline(None)
  let kinds : Array[@session.EventKind] = []
  for event in events {
    kinds.push(event.kind)
  }
  assert_eq(kinds, [
    @session.EventKind::System,
    @session.EventKind::Tool,
    @session.EventKind::Task,
  ])
  assert_eq(events[0].seq, 0)
  assert_eq(events[1].seq, 1)
  assert_eq(events[2].seq, 2)
  assert_eq(events[1].at, Some("epoch:5"))
  fixture.cleanup()
}

///|
test "blackbox: a record names the harness and its bytes" {
  let fixture = fixture_new("meta-harness")
  fixture.write(
    "h", "meta.json", "{\"session\":\"h\",\"task\":\"split it\",\"harness\":\"plan\",\"component_sha256\":\"deadbeef\",\"in_tokens\":11,\"out_tokens\":22,\"cached_tokens\":3,\"turns\":2,\"cost_usd\":0.25}",
  )
  let session = open_ok(fixture.session_dir("h"))
  let meta = session.meta()
  assert_eq(meta.harness, Some("plan"))
  assert_eq(meta.component_sha256, Some("deadbeef"))
  assert_eq(meta.in_tokens, 11UL)
  assert_eq(meta.out_tokens, 22UL)
  assert_eq(meta.cached_tokens, 3UL)
  assert_eq(meta.turns, 2UL)
  assert_eq(meta.cost_usd, 0.25)
  // A record written before harnesses existed reads as "unknown loop", not an error.
  fixture.write("old", "meta.json", "{\"session\":\"old\",\"task\":\"t\"}")
  let old = open_ok(fixture.session_dir("old"))
  assert_eq(old.meta().harness, None)
  assert_eq(old.meta().component_sha256, None)
  fixture.cleanup()
}

///|
test "blackbox: tasks merge start and end and keep the loop that ran each one" {
  let fixture = fixture_new("tasks")
  fixture.write(
    "t",
    "log/tasks/index.jsonl",
    "{\"id\":1,\"event\":\"start\",\"kind\":\"agent\",\"at\":\"agents/agent-1\",\"harness\":\"plan\"}\n" +
    "{\"id\":1,\"event\":\"end\",\"kind\":\"agent\",\"at\":\"agents/agent-1\",\"state\":\"done\",\"output\":\"planned\"}\n" +
    "{\"id\":2,\"event\":\"start\",\"kind\":\"shell\",\"at\":\"log/tasks/2.out\"}\n" +
    "{\"id\":3,\"event\":\"start\",\"kind\":\"agent\",\"at\":\"agents/agent-3\",\"harness\":\"minimal\"}\n",
  )
  let session = open_ok(fixture.session_dir("t"))
  let tasks = session.tasks()
  assert_eq(tasks.length(), 3)
  assert_eq(tasks[0].id, 1)
  assert_eq(tasks[0].kind, "agent")
  assert_eq(tasks[0].harness, Some("plan"))
  assert_eq(tasks[0].at, "agents/agent-1")
  assert_eq(tasks[0].state, "done")
  assert_eq(tasks[0].output, Some("planned"))
  assert_eq(tasks[1].kind, "shell")
  assert_eq(tasks[1].harness, None)
  assert_eq(tasks[1].state, "running")
  assert_eq(tasks[1].output, None)
  assert_eq(tasks[2].harness, Some("minimal"))
  assert_eq(tasks[2].state, "running")
  fixture.cleanup()
}

///|
test "blackbox: tasks tolerate an end without a start, duplicates, bad lines and missing ledger" {
  let fixture = fixture_new("tasks-edge")
  fixture.write(
    "t",
    "log/tasks/index.jsonl",
    "{\"id\":9,\"event\":\"end\",\"kind\":\"agent\",\"at\":\"agents/agent-9\",\"harness\":\"plan\",\"state\":\"done\",\"output\":\"ok\"}\n" +
    "not json\n" +
    "{\"event\":\"start\",\"kind\":\"shell\"}\n" +
    "{\"id\":4,\"event\":\"end\",\"state\":\"failed\"}\n" +
    "{\"id\":5,\"event\":\"other\",\"kind\":\"shell\"}\n" +
    "{\"id\":6,\"event\":\"end\",\"state\":\"cancelled\"}\n",
  )
  let session = open_ok(fixture.session_dir("t"))
  let tasks = session.tasks()
  assert_eq(tasks.length(), 3)
  assert_eq(tasks[0].id, 9)
  assert_eq(tasks[0].kind, "agent")
  assert_eq(tasks[0].harness, Some("plan"))
  assert_eq(tasks[0].at, "agents/agent-9")
  assert_eq(tasks[0].state, "done")
  assert_eq(tasks[0].output, Some("ok"))
  assert_eq(tasks[1].id, 4)
  assert_eq(tasks[1].kind, "")
  assert_eq(tasks[1].state, "failed")
  assert_eq(tasks[1].output, None)
  assert_eq(tasks[2].id, 6)
  assert_eq(tasks[2].state, "cancelled")
  // A missing ledger is an empty task list.
  let fixture2 = fixture_new("tasks-missing")
  let session2 = open_ok(fixture2.session_dir("n"))
  assert_eq(session2.tasks().length(), 0)
  fixture.cleanup()
  fixture2.cleanup()
}

///|
test "blackbox: EventKind names match the console JSON vocabulary" {
  assert_eq(@session.EventKind::System.as_str(), "system")
  assert_eq(@session.EventKind::Model.as_str(), "model")
  assert_eq(@session.EventKind::Tool.as_str(), "tool")
  assert_eq(@session.EventKind::Human.as_str(), "human")
  assert_eq(@session.EventKind::Status.as_str(), "status")
  assert_eq(@session.EventKind::Task.as_str(), "task")
  assert_eq(@session.EventKind::Done.as_str(), "done")
  assert_eq(@session.EventKind::Unknown.as_str(), "unknown")
  assert_eq(@session.EventKind::Human.to_string(), "human")
  // Variant order follows the Rust derive, for anything that sorts kinds.
  let kinds : Array[@session.EventKind] = [
    @session.EventKind::System,
    @session.EventKind::Model,
    @session.EventKind::Tool,
    @session.EventKind::Human,
    @session.EventKind::Status,
    @session.EventKind::Task,
    @session.EventKind::Done,
    @session.EventKind::Unknown,
  ]
  assert_eq(kinds.is_sorted(), true)
  assert_eq(@session.Meta::new().status, "unknown")
  assert_eq(@session.Meta::new().is_terminal(), false)
}

///|
test "blackbox: JSON integers must be integer literals, like serde_json" {
  let fixture = fixture_new("json-int")
  fixture.write("t", "meta.json", "{\"session\":\"t\"}")
  // A float id is not a u64 id; a float exit is not an integer exit; a float ts is
  // not a timestamp. Rust serde_json's as_u64/as_i64 return None for all of them.
  fixture.write(
    "t",
    "log/tasks/index.jsonl",
    "{\"id\":1.0,\"event\":\"start\",\"kind\":\"shell\"}\n" +
    "{\"id\":2,\"event\":\"end\",\"kind\":\"shell\",\"state\":\"done\",\"exit\":1.0}\n" +
    "{\"id\":3,\"event\":\"start\",\"kind\":\"agent\",\"harness\":\"plan\"}\n",
  )
  fixture.write(
    "t", "exec.jsonl", "{\"ts\":1700000001.0,\"shell\":\"floats\",\"exit\":2.0,\"duration_ms\":5}\n",
  )
  let session = open_ok(fixture.session_dir("t"))
  let events = session.timeline(None)
  let details : Array[String] = []
  for event in events {
    details.push(event.detail)
  }
  assert_eq(details, [
    "$ floats → started in the background", "shell task 2 done", "agent task 3 started",
  ])
  assert_eq(events[0].at, None)
  let tasks = session.tasks()
  assert_eq(tasks.length(), 2)
  assert_eq(tasks[0].id, 2)
  assert_eq(tasks[0].state, "done")
  assert_eq(tasks[0].kind, "shell")
  assert_eq(tasks[1].id, 3)
  assert_eq(tasks[1].state, "running")
  assert_eq(tasks[1].harness, Some("plan"))
  fixture.cleanup()
}

///|
test "blackbox: source_stamp fingerprints the three timeline sources" {
  let fixture = fixture_new("stamp")
  let dir = fixture.session_dir("s")
  let session = open_ok(dir)
  let empty = session.source_stamp()
  assert_eq(empty.transcript_len, 0UL)
  assert_eq(empty.transcript_mtime, 0UL)
  assert_eq(empty.ledger_len, 0UL)
  assert_eq(empty.ledger_mtime, 0UL)
  assert_eq(empty.exec_len, 0UL)
  assert_eq(empty.exec_mtime, 0UL)
  fixture.write(
    "s", "transcript.json", "[{\"role\":\"system\",\"content\":\"x\"}]",
  )
  fixture.write("s", "exec.jsonl", "{\"shell\":\"x\"}\n")
  fixture.write(
    "s", "log/tasks/index.jsonl", "{\"id\":1,\"event\":\"start\"}\n",
  )
  let filled = session.source_stamp()
  assert_eq(filled.transcript_len, 33UL)
  assert_eq(filled.exec_len, 14UL)
  assert_eq(filled.ledger_len, 25UL)
  assert_eq(filled.transcript_mtime > 0UL, true)
  assert_eq(filled.exec_mtime > 0UL, true)
  assert_eq(filled.ledger_mtime > 0UL, true)
  fixture.cleanup()
}

///|
#cfg(platform="windows")
fn default_home_env_var() -> String {
  "USERPROFILE"
}

///|
#cfg(not(platform="windows"))
fn default_home_env_var() -> String {
  "HOME"
}

///|
#cfg(platform="windows")
fn other_home_env_var() -> String {
  "HOME"
}

///|
#cfg(not(platform="windows"))
fn other_home_env_var() -> String {
  "USERPROFILE"
}

///|
#cfg(platform="windows")
fn default_home_sample() -> String {
  "C:\\Users\\alice"
}

///|
#cfg(not(platform="windows"))
fn default_home_sample() -> String {
  "/home/alice"
}

///|
fn test_restore_env(name : String, value : String?) -> Unit {
  match value {
    Some(saved) => @env.set_env_var(name, saved)
    None => @env.unset_env_var(name)
  }
}

///|
test "blackbox: default_home is LIMES_HOME else the user home/.limes else .limes" {
  let base_var = default_home_env_var()
  let other_var = other_home_env_var()
  let base = default_home_sample()
  let expected_with_base = test_join(base, ".limes")
  let saved_limes_home = @env.get_env_var("LIMES_HOME")
  let saved_base = @env.get_env_var(base_var)
  let saved_other = @env.get_env_var(other_var)

  @env.unset_env_var("LIMES_HOME")
  @env.unset_env_var(base_var)
  @env.unset_env_var(other_var)
  // No home variable at all: the relative .limes is the last resort.
  let no_home = @session.default_home()
  let no_home_base = @session.default_home_base()

  @env.set_env_var(base_var, base)
  let with_home = @session.default_home()
  let with_home_base = @session.default_home_base()

  // A trailing slash on the user-home variable does not double the separator (Rust
  // Path::join).
  @env.set_env_var(base_var, base + "/")
  let trailing_slash = @session.default_home()

  // An empty home variable counts as unset, like Rust's non-empty filter.
  @env.set_env_var(base_var, "")
  let empty_home = @session.default_home()

  // LIMES_HOME wins over the user home, and is used verbatim.
  @env.set_env_var(base_var, base)
  @env.set_env_var("LIMES_HOME", "/state")
  let limes_home = @session.default_home()

  // An empty LIMES_HOME falls back to the user home/.limes.
  @env.set_env_var("LIMES_HOME", "")
  let empty_limes_home = @session.default_home()

  // On Unix only HOME is consulted (Windows reads USERPROFILE instead), so with the
  // platform's user-home variable unset the other platform's variable cannot supply a base.
  @env.unset_env_var(base_var)
  @env.unset_env_var("LIMES_HOME")
  @env.set_env_var(other_var, base)
  let other_ignored = @session.default_home()

  test_restore_env("LIMES_HOME", saved_limes_home)
  test_restore_env(base_var, saved_base)
  test_restore_env(other_var, saved_other)

  assert_eq(no_home, ".limes")
  assert_eq(no_home_base, ".limes")
  assert_eq(with_home, expected_with_base)
  assert_eq(with_home_base, expected_with_base)
  assert_eq(trailing_slash, expected_with_base)
  assert_eq(empty_home, ".limes")
  assert_eq(limes_home, "/state")
  assert_eq(empty_limes_home, expected_with_base)
  assert_eq(other_ignored, ".limes")
  // Public constants match the layout the host writes.
  assert_eq(@session.MEMORY_DIR, "memory")
  assert_eq(@session.HUMAN_DIR, "human")
  assert_eq(@session.HOST_PID_FILE, "host.pid")
}
