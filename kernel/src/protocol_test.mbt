// Black-box tests for the model-facing wire protocol: the action matrix, every rejection,
// the clamps, and the escaping a shell command needs. They assert the canonical output the
// loop consumes, so a change in the contract shows up here.

///|
/// Parse a canonical action for field-level assertions; `null` on anything unparsable.
fn parsed(out : String) -> Json {
  @json.parse(out) catch {
    _ => Json::null()
  }
}

///|
fn action_of(out : String) -> String? {
  @protocol.string_field(parsed(out), "action")
}

///|
fn str_of(out : String, key : String) -> String? {
  @protocol.string_field(parsed(out), key)
}

///|
fn int_of(out : String, key : String) -> Int32? {
  @protocol.int_field(parsed(out), key)
}

///|
fn bool_of(out : String, key : String) -> Bool? {
  @protocol.bool_field(parsed(out), key)
}

///|
/// The typed reason of a rejected turn.
fn reason_of(out : String) -> String? {
  str_of(out, "reason")
}

///|
fn repeated(unit : String, n : Int32) -> String {
  unit.repeat(n)
}

///|
/// The commands array of a compiled batch, as JSON objects.
fn batch_of(out : String) -> Array[Json] {
  match @protocol.field(parsed(out), "commands") {
    Some(Json::Array(list)) => list
    _ => abort("a batch must compile to a commands array")
  }
}

// ---------------------------------------------------------------------------
// done
// ---------------------------------------------------------------------------

///|
test "step: a done reply is canonicalised" {
  assert_eq(
    @protocol.step(1, 0, 0, "{\"action\":\"done\",\"summary\":\"built it\"}"),
    "{\"v\":1,\"action\":\"done\",\"summary\":\"built it\"}",
  )
}

///|
test "step: a done summary may be UTF-8" {
  let out = @protocol.step(
    1, 0, 0, "{\"action\":\"done\",\"summary\":\"完成了 你好\"}",
  )
  assert_eq(action_of(out), Some("done"))
  assert_eq(str_of(out, "summary"), Some("完成了 你好"))
}

///|
test "step: a done summary at the limit passes" {
  let summary = repeated("a", 4096)
  let reply = "{\"action\":\"done\",\"summary\":\"" + summary + "\"}"
  let out = @protocol.step(1, 0, 0, reply)
  assert_eq(action_of(out), Some("done"))
  assert_eq(str_of(out, "summary"), Some(summary))
}

///|
test "step: a done summary over the limit is rejected" {
  let reply = "{\"action\":\"done\",\"summary\":\"" +
    repeated("a", 4097) +
    "\"}"
  let out = @protocol.step(1, 0, 0, reply)
  assert_eq(action_of(out), Some("retry"))
  assert_eq(
    reason_of(out),
    Some("summary-too-long: the summary is longer than 4096 characters"),
  )
}

///|
test "step: a done reply needs a non-empty summary" {
  assert_eq(
    reason_of(@protocol.step(1, 0, 0, "{\"action\":\"done\"}")),
    Some("missing-summary: a done reply needs a summary field"),
  )
  assert_eq(
    reason_of(@protocol.step(1, 0, 0, "{\"action\":\"done\",\"summary\":\"\"}")),
    Some("empty-summary: a done reply needs a non-empty summary"),
  )
}

// ---------------------------------------------------------------------------
// exec
// ---------------------------------------------------------------------------

///|
test "step: an exec reply is canonicalised" {
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"exec\",\"shell\":\"ls\",\"timeout_s\":30}",
    ),
    "{\"v\":1,\"action\":\"exec\",\"shell\":\"ls\",\"timeout_s\":30}",
  )
}

///|
test "step: an exec timeout defaults to 120" {
  let out = @protocol.step(1, 0, 0, "{\"action\":\"exec\",\"shell\":\"pwd\"}")
  assert_eq(action_of(out), Some("exec"))
  assert_eq(int_of(out, "timeout_s"), Some(120))
}

///|
/// The stop_on patterns of a compiled exec action, as strings.
fn patterns_of(out : String) -> Array[String] {
  match @protocol.field(parsed(out), "stop_on") {
    Some(Json::Array(list)) => {
      let patterns : Array[String] = []
      for item in list {
        match item {
          String(s) => patterns.push(s)
          _ => abort("stop_on must be an array of strings")
        }
      }
      patterns
    }
    _ => abort("a stop_on pattern list is missing")
  }
}

///|
test "step: a single stop_on string canonicalises to a one-element list" {
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"exec\",\"shell\":\"make\",\"stop_on\":\"error\"}",
    ),
    "{\"v\":1,\"action\":\"exec\",\"shell\":\"make\",\"timeout_s\":120,\"stop_on\":[\"error\"]}",
  )
  let dropped = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"make\",\"stop_on\":\"\"}",
  )
  assert_eq(str_of(dropped, "stop_on"), None)
  assert_eq(
    dropped, "{\"v\":1,\"action\":\"exec\",\"shell\":\"make\",\"timeout_s\":120}",
  )
}

///|
test "step: a stop_on list keeps order and drops blank entries" {
  let out = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"make\",\"stop_on\":[\"NEVER\",\"\",\"line 5\",\"  \"]}",
  )
  assert_eq(patterns_of(out), ["NEVER", "line 5"])
  assert_eq(
    out, "{\"v\":1,\"action\":\"exec\",\"shell\":\"make\",\"timeout_s\":120,\"stop_on\":[\"NEVER\",\"line 5\"]}",
  )
  let all_blank = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"make\",\"stop_on\":[\"\",\"  \"]}",
  )
  assert_eq(str_of(all_blank, "stop_on"), None)
  let empty_list = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"make\",\"stop_on\":[]}",
  )
  assert_eq(str_of(empty_list, "stop_on"), None)
}

///|
test "step: a stop_on pattern at the limit passes" {
  let pattern = repeated("p", 256)
  let reply = "{\"action\":\"exec\",\"shell\":\"x\",\"stop_on\":\"" +
    pattern +
    "\"}"
  let out = @protocol.step(1, 0, 0, reply)
  assert_eq(action_of(out), Some("exec"))
  assert_eq(patterns_of(out), [pattern])
  let listed = @protocol.step(
    1,
    0,
    0,
    "{\"action\":\"exec\",\"shell\":\"x\",\"stop_on\":[\"" + pattern + "\"]}",
  )
  assert_eq(patterns_of(listed), [pattern])
}

///|
test "step: a stop_on pattern over the limit is rejected" {
  let reply = "{\"action\":\"exec\",\"shell\":\"x\",\"stop_on\":\"" +
    repeated("p", 257) +
    "\"}"
  let out = @protocol.step(1, 0, 0, reply)
  assert_eq(
    reason_of(out),
    Some("stop-on-too-long: stop_on is longer than 256 characters"),
  )
  let listed = @protocol.step(
    1,
    0,
    0,
    "{\"action\":\"exec\",\"shell\":\"x\",\"stop_on\":[\"ok\",\"" +
    repeated("p", 257) +
    "\"]}",
  )
  assert_eq(
    reason_of(listed),
    Some("stop-on-too-long: stop_on is longer than 256 characters"),
  )
}

///|
test "step: a stop_on list of sixteen patterns passes and seventeen is rejected" {
  let mut items = ""
  for i in 0..<16 {
    if i > 0 {
      items = items + ","
    }
    items = items + "\"p" + i.to_string() + "\""
  }
  let out = @protocol.step(
    1,
    0,
    0,
    "{\"action\":\"exec\",\"shell\":\"x\",\"stop_on\":[" + items + "]}",
  )
  assert_eq(action_of(out), Some("exec"))
  assert_eq(patterns_of(out).length(), 16)
  let over = @protocol.step(
    1,
    0,
    0,
    "{\"action\":\"exec\",\"shell\":\"x\",\"stop_on\":[" + items + ",\"p16\"]}",
  )
  assert_eq(
    reason_of(over),
    Some("stop-on-too-many: at most 16 stop_on patterns, got 17"),
  )
}

///|
test "step: a wrongly typed stop_on is rejected" {
  for field in ["5", "true", "{\"a\":1}", "null", "[\"ok\",2]", "[\"ok\",null]"] {
    let reply = "{\"action\":\"exec\",\"shell\":\"x\",\"stop_on\":" +
      field +
      "}"
    let out = @protocol.step(1, 0, 0, reply)
    assert_eq(
      reason_of(out),
      Some(
        "bad-stop-on: stop_on must be a string or a list of non-empty strings",
      ),
    )
  }
}

///|
test "step: a hang_s inside 1..86400 is carried" {
  let low = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"x\",\"hang_s\":1}",
  )
  assert_eq(int_of(low, "hang_s"), Some(1))
  let high = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"x\",\"hang_s\":86400}",
  )
  assert_eq(int_of(high, "hang_s"), Some(86400))
  let absent = @protocol.step(1, 0, 0, "{\"action\":\"exec\",\"shell\":\"x\"}")
  assert_eq(int_of(absent, "hang_s"), None)
}

///|
test "step: a hang_s outside 1..86400 or of another type is rejected" {
  for value in ["0", "-1", "86401", "1.5", "\"10\"", "true", "null", "{}"] {
    let reply = "{\"action\":\"exec\",\"shell\":\"x\",\"hang_s\":" + value + "}"
    let out = @protocol.step(1, 0, 0, reply)
    assert_eq(
      reason_of(out),
      Some("bad-hang: hang_s must be an integer between 1 and 86400 seconds"),
    )
  }
}

///|
test "step: stream true is carried and false or absent is omitted" {
  let on = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"x\",\"stream\":true}",
  )
  assert_eq(bool_of(on, "stream"), Some(true))
  let off = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"x\",\"stream\":false}",
  )
  assert_eq(bool_of(off, "stream"), None)
  let absent = @protocol.step(1, 0, 0, "{\"action\":\"exec\",\"shell\":\"x\"}")
  assert_eq(bool_of(absent, "stream"), None)
}

///|
test "step: a non-boolean stream is rejected" {
  for value in ["1", "\"true\"", "null", "{}"] {
    let reply = "{\"action\":\"exec\",\"shell\":\"x\",\"stream\":" + value + "}"
    let out = @protocol.step(1, 0, 0, reply)
    assert_eq(reason_of(out), Some("bad-stream: stream must be true or false"))
  }
}

///|
test "step: stop_on, hang_s and stream combine in canonical order" {
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"exec\",\"shell\":\"make\",\"stop_on\":[\"error\",\"warning\"],\"hang_s\":30,\"stream\":true,\"timeout_s\":10}",
    ),
    "{\"v\":1,\"action\":\"exec\",\"shell\":\"make\",\"timeout_s\":10,\"stop_on\":[\"error\",\"warning\"],\"hang_s\":30,\"stream\":true}",
  )
}

///|
test "step: background true is a shell task and rejects stop_on, hang_s and stream" {
  // A task has no output watcher. Dropping these fields silently would let the model think
  // it asked for an early stop; reject the reply so it can send a foreground command or a
  // plain background task instead.
  let mixed = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"sleep 1\",\"background\":true,\"stop_on\":[\"done\"],\"hang_s\":5,\"stream\":true,\"timeout_s\":5}",
  )
  assert_eq(
    reason_of(mixed),
    Some(
      "bad-background: background work is a plain shell task: stop_on, hang_s and stream apply only to foreground exec; send two replies or use a foreground command",
    ),
  )
  // A plain background exec is still a task.
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"exec\",\"shell\":\"sleep 1\",\"background\":true,\"timeout_s\":5}",
    ),
    "{\"v\":1,\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"sleep 1\",\"timeout_s\":5}",
  )
  // A field the model got wrong is still rejected on the task path rather than silently
  // dropped: the reply is the model's to fix.
  let bad = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"sleep 1\",\"background\":true,\"hang_s\":0}",
  )
  assert_eq(
    reason_of(bad),
    Some("bad-hang: hang_s must be an integer between 1 and 86400 seconds"),
  )
}

///|
test "step: unsupported or silently-dropped fields are rejected" {
  // exec/batch have no per-command workdir/env; tasks have no output watcher and no env.
  // Every such field is refused with a typed reason instead of being ignored.
  let cases : Array[(String, String)] = [
    (
      "{\"action\":\"exec\",\"shell\":\"x\",\"workdir\":\"sub\"}", "bad-workdir: exec has no workdir field; cd inside the shell or use a task's workdir",
    ),
    (
      "{\"action\":\"exec\",\"shell\":\"x\",\"env\":{\"A\":\"1\"}}", "bad-env: exec has no env field; set variables inline in the shell",
    ),
    (
      "{\"action\":\"exec\",\"shell\":\"x\",\"background\":\"yes\"}", "bad-background: background must be true or false",
    ),
    (
      "{\"action\":\"exec\",\"commands\":[{\"shell\":\"x\",\"stop_on\":\"done\"}]}",
      "bad-batch-watch: command 0: stop_on, hang_s and stream apply only to a single foreground exec",
    ),
    (
      "{\"action\":\"exec\",\"commands\":[{\"shell\":\"x\"}],\"stop_on\":\"done\"}",
      "bad-batch-watch: a batch has no output watcher: stop_on, hang_s and stream apply only to a single foreground exec",
    ),
    (
      "{\"action\":\"exec\",\"commands\":[{\"shell\":\"x\",\"workdir\":\"sub\"}]}",
      "bad-workdir: command 0 has no workdir field; cd inside its shell or use a task's workdir",
    ),
    (
      "{\"action\":\"exec\",\"commands\":[{\"shell\":\"x\",\"env\":{\"A\":\"1\"}}]}",
      "bad-env: command 0 has no env field; set variables inline in its shell",
    ),
    (
      "{\"action\":\"exec\",\"commands\":[{\"shell\":\"x\"}],\"background\":true}",
      "bad-batch-background: put background on each command in the batch, not on the batch itself",
    ),
    (
      "{\"action\":\"exec\",\"commands\":[{\"shell\":\"x\",\"background\":1}]}",
      "bad-background: background must be true or false",
    ),
    (
      "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"x\",\"stop_on\":\"done\"}",
      "bad-task-watch: a task has no output watcher: stop_on, hang_s and stream apply only to a single foreground exec",
    ),
    (
      "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"x\",\"background\":true}",
      "bad-background: a task is background work already; background belongs on a foreground exec",
    ),
    (
      "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"x\",\"env\":{\"A\":\"1\"}}",
      "bad-env: a task has no env field; set variables inline in the shell",
    ),
    (
      "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"x\",\"workdir\":7}",
      "bad-workdir: workdir must be a string path",
    ),
    (
      "{\"action\":\"job\",\"op\":\"spawn\",\"shell\":\"x\",\"hang_s\":5}", "bad-task-watch: a task has no output watcher: stop_on, hang_s and stream apply only to a single foreground exec",
    ),
    (
      "{\"action\":\"subagent\",\"op\":\"spawn\",\"task\":\"kid\",\"stream\":true}",
      "bad-task-watch: a task has no output watcher: stop_on, hang_s and stream apply only to a single foreground exec",
    ),
    (
      "{\"action\":\"exec\",\"commands\":[{\"shell\":\"a\"},{\"shell\":\"b\",\"background\":true}]}",
      "bad-batch-mix: a batch is either all background or all foreground; send two replies instead",
    ),
    (
      "{\"action\":\"exec\",\"commands\":[{\"shell\":\"a\",\"stream\":null}]}", "bad-batch-watch: command 0: stop_on, hang_s and stream apply only to a single foreground exec",
    ),
    (
      "{\"action\":\"task\",\"op\":\"poll\",\"id\":1,\"workdir\":\"sub\"}", "bad-workdir: workdir belongs on a task spawn, not on op poll",
    ),
    (
      "{\"action\":\"task\",\"op\":\"all\",\"workdir\":7}", "bad-workdir: workdir belongs on a task spawn, not on op all",
    ),
    (
      "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"x\",\"stream\":false}",
      "bad-task-watch: a task has no output watcher: stop_on, hang_s and stream apply only to a single foreground exec",
    ),
    (
      "{\"action\":\"done\",\"summary\":\"d\",\"workdir\":\"sub\"}", "bad-workdir: done has no workdir field",
    ),
    (
      "{\"action\":\"done\",\"summary\":\"d\",\"env\":{\"A\":\"1\"}}", "bad-env: done has no env field",
    ),
    (
      "{\"action\":\"done\",\"summary\":\"d\",\"background\":true}", "bad-background: done is not work; drop the background field",
    ),
    (
      "{\"action\":\"done\",\"summary\":\"d\",\"stream\":false}", "bad-watch: done has no output watcher; stop_on, hang_s and stream belong on an exec",
    ),
    (
      "{\"action\":\"exec\",\"shell\":\"x\",\"background\":true,\"stop_on\":[]}",
      "bad-background: background work is a plain shell task: stop_on, hang_s and stream apply only to foreground exec; send two replies or use a foreground command",
    ),
    (
      "{\"action\":\"exec\",\"shell\":\"x\",\"background\":true,\"stream\":false}",
      "bad-background: background work is a plain shell task: stop_on, hang_s and stream apply only to foreground exec; send two replies or use a foreground command",
    ),
  ]
  for pair in cases {
    assert_eq(reason_of(@protocol.step(1, 0, 0, pair.0)), Some(pair.1))
  }
  // The accepted forms still compile: per-command background in a batch, a task workdir
  // (including null as absent), and a batch with no stop fields.
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"exec\",\"commands\":[{\"shell\":\"a\",\"background\":true},{\"shell\":\"b\",\"background\":true}]}",
    ),
    "{\"v\":1,\"action\":\"exec\",\"commands\":[{\"shell\":\"a\",\"timeout_s\":120,\"background\":true},{\"shell\":\"b\",\"timeout_s\":120,\"background\":true}]}",
  )
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"x\",\"workdir\":\"sub\"}",
    ),
    "{\"v\":1,\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"x\",\"timeout_s\":120,\"workdir\":\"sub\"}",
  )
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"x\",\"workdir\":null}",
    ),
    "{\"v\":1,\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"x\",\"timeout_s\":120}",
  )
  // `background: null` and `false` are still foreground execs.
  assert_eq(
    action_of(
      @protocol.step(
        1, 0, 0, "{\"action\":\"exec\",\"shell\":\"x\",\"background\":false}",
      ),
    ),
    Some("exec"),
  )
  assert_eq(
    action_of(
      @protocol.step(
        1, 0, 0, "{\"action\":\"exec\",\"shell\":\"x\",\"background\":null}",
      ),
    ),
    Some("exec"),
  )
}

///|
test "first_matching_pattern returns the first listed pattern that appears" {
  assert_eq(
    @protocol.first_matching_pattern("chunk-1\nchunk-2\nchunk-4\n", [
      "chunk-4", "chunk-2",
    ]),
    Some("chunk-4"),
  )
  assert_eq(
    @protocol.first_matching_pattern("chunk-1\nchunk-2\n", ["NEVER", "chunk-2"]),
    Some("chunk-2"),
  )
  assert_eq(
    @protocol.first_matching_pattern("chunk-1\n", ["NEVER", "chunk-9"]),
    None,
  )
  assert_eq(@protocol.first_matching_pattern("anything", []), None)
  // A pattern that spans two chunks is found once the accumulated text contains it.
  assert_eq(
    @protocol.first_matching_pattern("chunk-" + "2\n", ["chunk-2"]),
    Some("chunk-2"),
  )
}

///|
test "step: exec background true becomes a shell task; false stays foreground" {
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"exec\",\"shell\":\"sleep 1\",\"background\":true,\"timeout_s\":5}",
    ),
    "{\"v\":1,\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"sleep 1\",\"timeout_s\":5}",
  )
  let foreground = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"x\",\"background\":false}",
  )
  assert_eq(action_of(foreground), Some("exec"))
  assert_eq(bool_of(foreground, "background"), None)
}

///|
test "step: an exec shell is bounded at 8192 characters" {
  let shell = repeated("a", 8192)
  let at_limit = @protocol.step(
    1,
    0,
    0,
    "{\"action\":\"exec\",\"shell\":\"" + shell + "\"}",
  )
  assert_eq(action_of(at_limit), Some("exec"))
  assert_eq(str_of(at_limit, "shell"), Some(shell))
  let over = @protocol.step(
    1,
    0,
    0,
    "{\"action\":\"exec\",\"shell\":\"" + repeated("a", 8193) + "\"}",
  )
  assert_eq(
    reason_of(over),
    Some("shell-too-long: the shell command is longer than 8192 characters"),
  )
}

///|
test "step: an exec needs a shell" {
  assert_eq(
    reason_of(@protocol.step(1, 0, 0, "{\"action\":\"exec\"}")),
    Some("missing-shell: an exec reply needs a shell field"),
  )
  assert_eq(
    reason_of(@protocol.step(1, 0, 0, "{\"action\":\"exec\",\"shell\":\"\"}")),
    Some("empty-shell: the shell command was empty"),
  )
}

///|
test "step: timeouts outside 1..86400 fall back or clamp" {
  for raw in ["0", "-5"] {
    let reply = "{\"action\":\"exec\",\"shell\":\"x\",\"timeout_s\":" +
      raw +
      "}"
    assert_eq(int_of(@protocol.step(1, 0, 0, reply), "timeout_s"), Some(120))
  }
  let high = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"x\",\"timeout_s\":999999}",
  )
  assert_eq(int_of(high, "timeout_s"), Some(86400))
}

///|
test "step: the timeout bounds pass through untouched" {
  let low = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"x\",\"timeout_s\":1}",
  )
  assert_eq(int_of(low, "timeout_s"), Some(1))
  let high = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"x\",\"timeout_s\":86400}",
  )
  assert_eq(int_of(high, "timeout_s"), Some(86400))
}

///|
test "step: non-numeric and fractional timeouts" {
  let from_string = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"x\",\"timeout_s\":\"30\"}",
  )
  assert_eq(int_of(from_string, "timeout_s"), Some(120))
  let fractional = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"shell\":\"x\",\"timeout_s\":1.9}",
  )
  assert_eq(int_of(fractional, "timeout_s"), Some(1))
}

// ---------------------------------------------------------------------------
// exec with a batch of commands
// ---------------------------------------------------------------------------

///|
test "step: a batch of two commands is canonicalised" {
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"exec\",\"commands\":[{\"shell\":\"a\",\"background\":true},{\"shell\":\"b\",\"timeout_s\":7,\"background\":true}]}",
    ),
    "{\"v\":1,\"action\":\"exec\",\"commands\":[{\"shell\":\"a\",\"timeout_s\":120,\"background\":true},{\"shell\":\"b\",\"timeout_s\":7,\"background\":true}]}",
  )
  // A mixed batch is refused: the loop would refuse it later, and the model should get a
  // typed reason instead of a half-started turn.
  assert_eq(
    reason_of(
      @protocol.step(
        1, 0, 0, "{\"action\":\"exec\",\"commands\":[{\"shell\":\"a\"},{\"shell\":\"b\",\"background\":true}]}",
      ),
    ),
    Some(
      "bad-batch-mix: a batch is either all background or all foreground; send two replies instead",
    ),
  )
}

///|
test "step: a batch of eight commands passes" {
  let mut items = ""
  for i in 0..<8 {
    if i > 0 {
      items = items + ","
    }
    items = items + "{\"shell\":\"c" + i.to_string() + "\"}"
  }
  let out = @protocol.step(
    1,
    0,
    0,
    "{\"action\":\"exec\",\"commands\":[" + items + "]}",
  )
  assert_eq(action_of(out), Some("exec"))
  assert_eq(batch_of(out).length(), 8)
}

///|
test "step: a batch of nine commands is rejected" {
  let mut items = ""
  for i in 0..<9 {
    if i > 0 {
      items = items + ","
    }
    items = items + "{\"shell\":\"c" + i.to_string() + "\"}"
  }
  let out = @protocol.step(
    1,
    0,
    0,
    "{\"action\":\"exec\",\"commands\":[" + items + "]}",
  )
  assert_eq(
    reason_of(out),
    Some("too-many-commands: at most 8 commands per turn, got 9"),
  )
}

///|
test "step: an empty batch is rejected" {
  let out = @protocol.step(1, 0, 0, "{\"action\":\"exec\",\"commands\":[]}")
  assert_eq(
    reason_of(out),
    Some("empty-batch: commands was empty; use action done or one shell"),
  )
}

///|
test "step: a non-list commands field is rejected" {
  let out = @protocol.step(1, 0, 0, "{\"action\":\"exec\",\"commands\":\"no\"}")
  assert_eq(
    reason_of(out),
    Some("bad-commands: commands must be a list of {shell, timeout_s} objects"),
  )
}

///|
test "step: every batch command needs a plausible shell" {
  assert_eq(
    reason_of(
      @protocol.step(1, 0, 0, "{\"action\":\"exec\",\"commands\":[{}]}"),
    ),
    Some("missing-shell: command 0 has no shell"),
  )
  assert_eq(
    reason_of(
      @protocol.step(
        1, 0, 0, "{\"action\":\"exec\",\"commands\":[{\"shell\":\"\"}]}",
      ),
    ),
    Some("empty-shell: command 0 had an empty shell"),
  )
  let over = @protocol.step(
    1,
    0,
    0,
    "{\"action\":\"exec\",\"commands\":[{\"shell\":\"" +
    repeated("a", 8193) +
    "\"}]}",
  )
  assert_eq(
    reason_of(over),
    Some("shell-too-long: command 0 is longer than 8192 characters"),
  )
}

///|
test "step: batch timeouts clamp per command" {
  let out = @protocol.step(
    1, 0, 0, "{\"action\":\"exec\",\"commands\":[{\"shell\":\"a\",\"timeout_s\":0},{\"shell\":\"b\",\"timeout_s\":999999}]}",
  )
  let commands = batch_of(out)
  assert_eq(int_of(commands[0].stringify(), "timeout_s"), Some(120))
  assert_eq(int_of(commands[1].stringify(), "timeout_s"), Some(86400))
}

// ---------------------------------------------------------------------------
// task: background work
// ---------------------------------------------------------------------------

///|
test "step: a task spawn defaults to a shell task" {
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"task\",\"op\":\"spawn\",\"spec\":\"sleep 3\"}",
    ),
    "{\"v\":1,\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"sleep 3\",\"timeout_s\":120}",
  )
}

///|
test "step: a task spawn carries a workdir but drops an empty one" {
  let with_workdir = @protocol.step(
    1, 0, 0, "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"make\",\"workdir\":\"sub\"}",
  )
  assert_eq(str_of(with_workdir, "workdir"), Some("sub"))
  let empty = @protocol.step(
    1, 0, 0, "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"make\",\"workdir\":\"\"}",
  )
  assert_eq(str_of(empty, "workdir"), None)
}

///|
test "step: a task spawn rejects a too-long workdir" {
  let reply = "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"x\",\"workdir\":\"" +
    repeated("d", 8193) +
    "\"}"
  let out = @protocol.step(1, 0, 0, reply)
  assert_eq(
    reason_of(out),
    Some("workdir-too-long: the workdir path is too long"),
  )
}

///|
test "step: a task spawn agent carries its harness and no timeout" {
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"agent\",\"spec\":\"do it\",\"harness\":\"plan\",\"timeout_s\":9}",
    ),
    "{\"v\":1,\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"agent\",\"spec\":\"do it\",\"harness\":\"plan\"}",
  )
}

///|
test "step: a task spawn with an unknown kind is rejected" {
  let out = @protocol.step(
    1, 0, 0, "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"robot\",\"spec\":\"x\"}",
  )
  assert_eq(
    reason_of(out),
    Some("bad-kind: kind must be shell or agent, got: robot"),
  )
}

///|
test "step: a task spawn needs a plausible spec" {
  assert_eq(
    reason_of(
      @protocol.step(
        1, 0, 0, "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\"}",
      ),
    ),
    Some(
      "missing-spec: a spawn needs the command (shell) or the task text (agent)",
    ),
  )
  assert_eq(
    reason_of(
      @protocol.step(
        1, 0, 0, "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"\"}",
      ),
    ),
    Some("empty-spec: the task payload was empty"),
  )
  let over = @protocol.step(
    1,
    0,
    0,
    "{\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"" +
    repeated("s", 8193) +
    "\"}",
  )
  assert_eq(
    reason_of(over),
    Some("spec-too-long: the task payload is too long"),
  )
}

///|
test "step: a task poll reads its id and has no timeout" {
  let out = @protocol.step(
    1, 0, 0, "{\"action\":\"task\",\"op\":\"poll\",\"id\":3}",
  )
  assert_eq(action_of(out), Some("task"))
  assert_eq(str_of(out, "op"), Some("poll"))
  assert_eq(int_of(out, "id"), Some(3))
  assert_eq(int_of(out, "timeout_s"), None)
}

///|
test "step: a task wait clamps or defaults its timeout" {
  let clamped = @protocol.step(
    1, 0, 0, "{\"action\":\"task\",\"op\":\"wait\",\"id\":3,\"timeout_s\":999999}",
  )
  assert_eq(int_of(clamped, "timeout_s"), Some(86400))
  let defaulted = @protocol.step(
    1, 0, 0, "{\"action\":\"task\",\"op\":\"wait\",\"id\":3}",
  )
  assert_eq(int_of(defaulted, "timeout_s"), Some(120))
}

///|
test "step: a task cancel accepts id zero" {
  let out = @protocol.step(
    1, 0, 0, "{\"action\":\"task\",\"op\":\"cancel\",\"id\":0}",
  )
  assert_eq(str_of(out, "op"), Some("cancel"))
  assert_eq(int_of(out, "id"), Some(0))
}

///|
test "step: task all needs nothing" {
  assert_eq(
    @protocol.step(1, 0, 0, "{\"action\":\"task\",\"op\":\"all\"}"),
    "{\"v\":1,\"action\":\"task\",\"op\":\"all\"}",
  )
}

///|
test "step: a task needs a non-negative id" {
  assert_eq(
    reason_of(@protocol.step(1, 0, 0, "{\"action\":\"task\",\"op\":\"poll\"}")),
    Some("missing-task-id: a task reply needs an integer id"),
  )
  assert_eq(
    reason_of(
      @protocol.step(1, 0, 0, "{\"action\":\"task\",\"op\":\"poll\",\"id\":-2}"),
    ),
    Some("bad-task-id: the task id must not be negative"),
  )
}

///|
test "step: an unknown task op is rejected" {
  let out = @protocol.step(1, 0, 0, "{\"action\":\"task\",\"op\":\"nope\"}")
  assert_eq(
    reason_of(out),
    Some("bad-op: task op must be spawn, poll, wait, cancel or all, got: nope"),
  )
}

// ---------------------------------------------------------------------------
// the old action names
// ---------------------------------------------------------------------------

///|
test "step: the old job name is a legacy shell task" {
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"job\",\"op\":\"spawn\",\"shell\":\"echo hi\"}",
    ),
    "{\"v\":1,\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"shell\",\"spec\":\"echo hi\",\"timeout_s\":120}",
  )
  let out = @protocol.step(
    1, 0, 0, "{\"action\":\"job\",\"op\":\"spawn\",\"shell\":\"id\"}",
  )
  assert_eq(str_of(out, "spec"), Some("id"))
  assert_eq(str_of(out, "kind"), Some("shell"))
}

///|
test "step: the old subagent name is a legacy agent task" {
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"subagent\",\"op\":\"spawn\",\"task\":\"do it\",\"harness\":\"plan\"}",
    ),
    "{\"v\":1,\"action\":\"task\",\"op\":\"spawn\",\"kind\":\"agent\",\"spec\":\"do it\",\"harness\":\"plan\"}",
  )
  let without_harness = @protocol.step(
    1, 0, 0, "{\"action\":\"subagent\",\"op\":\"spawn\",\"task\":\"x\"}",
  )
  assert_eq(action_of(without_harness), Some("task"))
  assert_eq(str_of(without_harness, "harness"), None)
}

///|
test "step: an unknown action is rejected" {
  let out = @protocol.step(1, 0, 0, "{\"action\":\"dance\"}")
  assert_eq(
    reason_of(out),
    Some(
      "unknown-action: action must be exec, job, subagent or done, got: dance",
    ),
  )
}

// ---------------------------------------------------------------------------
// malformed envelopes
// ---------------------------------------------------------------------------

///|
test "step: a turn number must be positive" {
  assert_eq(
    reason_of(
      @protocol.step(0, 0, 0, "{\"action\":\"done\",\"summary\":\"x\"}"),
    ),
    Some("bad-turn: the turn number must be positive"),
  )
  assert_eq(
    action_of(
      @protocol.step(-3, 0, 0, "{\"action\":\"done\",\"summary\":\"x\"}"),
    ),
    Some("retry"),
  )
}

///|
test "step: an empty reply is rejected" {
  let out = @protocol.step(1, 0, 0, "")
  assert_eq(
    reason_of(out),
    Some("empty-reply: reply with one JSON object as the protocol describes"),
  )
}

///|
test "step: a non-JSON or malformed reply is rejected" {
  let out = @protocol.step(1, 0, 0, "I would like to run ls")
  assert_eq(
    reason_of(out),
    Some(
      "not-json: the reply was not a JSON object; reply with exactly one JSON object and no other text",
    ),
  )
  assert_eq(action_of(@protocol.step(1, 0, 0, "{\"action\":")), Some("retry"))
  assert_eq(action_of(@protocol.step(1, 0, 0, "{}x")), Some("retry"))
}

///|
test "step: JSON without an action is rejected" {
  for reply in ["[1,2]", "null", "{\"action\":5}"] {
    assert_eq(
      reason_of(@protocol.step(1, 0, 0, reply)),
      Some("missing-action: the reply had no action field"),
    )
  }
}

// ---------------------------------------------------------------------------
// escaping and UTF-8
// ---------------------------------------------------------------------------

///|
test "step: UTF-8 survives the round trip" {
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"exec\",\"shell\":\"echo 你好\",\"timeout_s\":1}",
    ),
    "{\"v\":1,\"action\":\"exec\",\"shell\":\"echo 你好\",\"timeout_s\":1}",
  )
}

///|
test "step: quotes, newlines and backslashes are escaped" {
  assert_eq(
    @protocol.step(
      1, 0, 0, "{\"action\":\"exec\",\"shell\":\"echo \\\"hi\\\"\"}",
    ),
    "{\"v\":1,\"action\":\"exec\",\"shell\":\"echo \\\"hi\\\"\",\"timeout_s\":120}",
  )
  assert_eq(
    @protocol.step(1, 0, 0, "{\"action\":\"exec\",\"shell\":\"a\\nb\"}"),
    "{\"v\":1,\"action\":\"exec\",\"shell\":\"a\\nb\",\"timeout_s\":120}",
  )
  assert_eq(
    @protocol.step(1, 0, 0, "{\"action\":\"exec\",\"shell\":\"a\\\\b\"}"),
    "{\"v\":1,\"action\":\"exec\",\"shell\":\"a\\\\b\",\"timeout_s\":120}",
  )
}

///|
test "step: every reply compiles to one JSON object with an action" {
  for
    reply in [
      "{\"action\":\"done\",\"summary\":\"x\"}", "{\"action\":\"exec\",\"shell\":\"ls\"}",
      "{\"action\":\"exec\",\"commands\":[{\"shell\":\"ls\"}]}", "{\"action\":\"task\",\"op\":\"all\"}",
      "{\"action\":\"task\",\"op\":\"poll\",\"id\":1}", "not json at all", "",
    ] {
    assert_true(action_of(@protocol.step(1, 0, 0, reply)) is Some(_))
  }
}

// ---------------------------------------------------------------------------
// version
// ---------------------------------------------------------------------------

///|
test "version_line is the component contract" {
  assert_eq(
    @protocol.version_line(),
    "limes-kernel 0.21.2 (component model, wasi-preview2)",
  )
}
