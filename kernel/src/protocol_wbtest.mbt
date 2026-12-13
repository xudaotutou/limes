// White-box tests for the protocol compiler's private pieces: the JSON reader, the
// canonical emitters, the timeout clamp and the batch validator. The public action matrix
// is covered in protocol_test.mbt; these pin the building blocks it is assembled from.

///|
fn json(text : String) -> Json {
  match parse_json(text) {
    Some(j) => j
    None => abort("test fixture is not valid JSON: " + text)
  }
}

///|
fn json_list(text : String) -> Array[Json] {
  match parse_json(text) {
    Some(Json::Array(items)) => items
    _ => abort("test fixture is not a JSON array: " + text)
  }
}

///|
test "parse_json round-trips JSON values and rejects everything else" {
  for text in ["{}", "[]", "\"x\"", "1", "true", "null", "{\"a\":[1,2]}"] {
    assert_true(parse_json(text) is Some(_))
  }
  for text in ["", "{", "{\"a\":", "{}x", "not json"] {
    assert_eq(parse_json(text), None)
  }
}

///|
test "obj_field reads one key of an object and nothing else" {
  let j = json("{\"a\":1}")
  assert_true(obj_field(j, "a") is Some(_))
  assert_eq(obj_field(j, "missing"), None)
  assert_eq(obj_field(json("[1]"), "a"), None)
  assert_eq(obj_field(Json::string("x"), "a"), None)
}

///|
test "field_str reads only string fields" {
  let j = json("{\"s\":\"v\",\"n\":1,\"b\":true}")
  assert_eq(field_str(j, "s"), Some("v"))
  assert_eq(field_str(j, "n"), None)
  assert_eq(field_str(j, "b"), None)
  assert_eq(field_str(j, "missing"), None)
  assert_eq(field_str(json("[]"), "s"), None)
}

///|
test "field_int truncates numbers and rejects other kinds" {
  let j = json("{\"i\":7,\"f\":2.9,\"s\":\"7\",\"b\":true}")
  assert_eq(field_int(j, "i"), Some(7))
  assert_eq(field_int(j, "f"), Some(2))
  assert_eq(field_int(j, "s"), None)
  assert_eq(field_int(j, "b"), None)
  assert_eq(field_int(j, "missing"), None)
}

///|
test "field_bool reads only booleans" {
  let j = json("{\"t\":true,\"f\":false,\"n\":1}")
  assert_eq(field_bool(j, "t"), Some(true))
  assert_eq(field_bool(j, "f"), Some(false))
  assert_eq(field_bool(j, "n"), None)
  assert_eq(field_bool(j, "missing"), None)
}

///|
test "emit writes object keys in insertion order" {
  let m : Map[String, Json] = Map::Map([])
  m.set("v", Json::number(1.0))
  m.set("action", Json::string("done"))
  m.set("summary", Json::string("x"))
  assert_eq(emit(m), "{\"v\":1,\"action\":\"done\",\"summary\":\"x\"}")
}

///|
test "emit escapes quotes, newlines and keeps UTF-8" {
  let m : Map[String, Json] = Map::Map([])
  m.set("s", Json::string("a\"b\nc 你好"))
  assert_eq(emit(m), "{\"s\":\"a\\\"b\\nc 你好\"}")
}

///|
test "emit_error is the canonical retry envelope" {
  assert_eq(
    emit_error("bad-op", "nope"),
    "{\"v\":1,\"action\":\"retry\",\"reason\":\"bad-op: nope\"}",
  )
}

///|
test "emit_done is the canonical done envelope" {
  assert_eq(
    emit_done("shipped"),
    "{\"v\":1,\"action\":\"done\",\"summary\":\"shipped\"}",
  )
}

///|
test "emit_command carries background only when true" {
  assert_eq(
    emit_command("ls", 30, false).stringify(),
    "{\"shell\":\"ls\",\"timeout_s\":30}",
  )
  assert_eq(
    emit_command("ls", 30, true).stringify(),
    "{\"shell\":\"ls\",\"timeout_s\":30,\"background\":true}",
  )
}

///|
test "emit_exec_many preserves command order and fields" {
  let out = emit_exec_many(["a", "b"], [1, 2], [false, true])
  assert_eq(
    out, "{\"v\":1,\"action\":\"exec\",\"commands\":[{\"shell\":\"a\",\"timeout_s\":1},{\"shell\":\"b\",\"timeout_s\":2,\"background\":true}]}",
  )
}

///|
test "emit_exec carries stop_on only when given" {
  assert_eq(
    emit_exec("make", 9, false, Some("error")),
    "{\"v\":1,\"action\":\"exec\",\"shell\":\"make\",\"timeout_s\":9,\"stop_on\":\"error\"}",
  )
  assert_eq(
    emit_exec("make", 9, false, None),
    "{\"v\":1,\"action\":\"exec\",\"shell\":\"make\",\"timeout_s\":9}",
  )
}

///|
test "emit_task writes its optional fields in canonical order" {
  let out = emit_task(
    "spawn",
    Some(4),
    Some("agent"),
    Some("do it"),
    Some(9),
    Some("work"),
    Some("plan"),
  )
  assert_eq(
    out, "{\"v\":1,\"action\":\"task\",\"op\":\"spawn\",\"id\":4,\"kind\":\"agent\",\"spec\":\"do it\",\"timeout_s\":9,\"workdir\":\"work\",\"harness\":\"plan\"}",
  )
}

///|
test "clamp_timeout defaults and clamps to 1..86400" {
  assert_eq(clamp_timeout(None), 120)
  assert_eq(clamp_timeout(Some(0)), 120)
  assert_eq(clamp_timeout(Some(-9)), 120)
  assert_eq(clamp_timeout(Some(1)), 1)
  assert_eq(clamp_timeout(Some(120)), 120)
  assert_eq(clamp_timeout(Some(86400)), 86400)
  assert_eq(clamp_timeout(Some(86401)), 86400)
}

///|
test "compile_batch canonicalises a two-command batch" {
  let out = compile_batch(
    json_list("[{\"shell\":\"a\"},{\"shell\":\"b\",\"timeout_s\":7}]"),
  )
  assert_eq(
    out, "{\"v\":1,\"action\":\"exec\",\"commands\":[{\"shell\":\"a\",\"timeout_s\":120},{\"shell\":\"b\",\"timeout_s\":7}]}",
  )
}

///|
test "compile_batch rejects an empty batch" {
  let out = compile_batch(json_list("[]"))
  assert_eq(
    out, "{\"v\":1,\"action\":\"retry\",\"reason\":\"empty-batch: commands was empty; use action done or one shell\"}",
  )
}

///|
test "compile_batch rejects more than eight commands" {
  let out = compile_batch(
    json_list(
      "[{\"shell\":\"1\"},{\"shell\":\"2\"},{\"shell\":\"3\"},{\"shell\":\"4\"},{\"shell\":\"5\"},{\"shell\":\"6\"},{\"shell\":\"7\"},{\"shell\":\"8\"},{\"shell\":\"9\"}]",
    ),
  )
  assert_eq(
    out, "{\"v\":1,\"action\":\"retry\",\"reason\":\"too-many-commands: at most 8 commands per turn, got 9\"}",
  )
}

///|
test "compile_batch treats a non-boolean background as false" {
  let out = compile_batch(
    json_list("[{\"shell\":\"a\",\"background\":\"yes\"}]"),
  )
  assert_eq(
    out, "{\"v\":1,\"action\":\"exec\",\"commands\":[{\"shell\":\"a\",\"timeout_s\":120}]}",
  )
}

///|
test "compile_batch clamps every command timeout" {
  let out = compile_batch(
    json_list(
      "[{\"shell\":\"a\",\"timeout_s\":0},{\"shell\":\"b\",\"timeout_s\":999999}]",
    ),
  )
  assert_eq(
    out, "{\"v\":1,\"action\":\"exec\",\"commands\":[{\"shell\":\"a\",\"timeout_s\":120},{\"shell\":\"b\",\"timeout_s\":86400}]}",
  )
}

///|
test "compile_batch rejects an element that is not an object" {
  let out = compile_batch(json_list("[1,2]"))
  assert_eq(
    out, "{\"v\":1,\"action\":\"retry\",\"reason\":\"missing-shell: command 0 has no shell\"}",
  )
}
