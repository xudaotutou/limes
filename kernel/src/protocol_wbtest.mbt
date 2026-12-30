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
test "emit_exec writes stop_on, hang_s and stream only when present" {
  assert_eq(
    emit_exec("make", 9, ["error"], None, false),
    "{\"v\":1,\"action\":\"exec\",\"shell\":\"make\",\"timeout_s\":9,\"stop_on\":[\"error\"]}",
  )
  assert_eq(
    emit_exec("make", 9, [], None, false),
    "{\"v\":1,\"action\":\"exec\",\"shell\":\"make\",\"timeout_s\":9}",
  )
  assert_eq(
    emit_exec("make", 9, ["err", "warn"], Some(30), true),
    "{\"v\":1,\"action\":\"exec\",\"shell\":\"make\",\"timeout_s\":9,\"stop_on\":[\"err\",\"warn\"],\"hang_s\":30,\"stream\":true}",
  )
}

///|
test "parse_stop_on accepts one string or a list, and drops blank entries" {
  match parse_stop_on(json("{\"stop_on\":\"error\"}")) {
    Ok(patterns) => assert_eq(patterns, ["error"])
    Err(e) => abort("unexpected rejection: " + e)
  }
  match parse_stop_on(json("{\"stop_on\":[\"err\",\"\",\"  \",\"warn\"]}")) {
    Ok(patterns) => assert_eq(patterns, ["err", "warn"])
    Err(e) => abort("unexpected rejection: " + e)
  }
  match parse_stop_on(json("{\"stop_on\":\"\"}")) {
    Ok(patterns) => assert_eq(patterns.length(), 0)
    Err(e) => abort("unexpected rejection: " + e)
  }
  match parse_stop_on(json("{\"stop_on\":[]}")) {
    Ok(patterns) => assert_eq(patterns.length(), 0)
    Err(e) => abort("unexpected rejection: " + e)
  }
  match parse_stop_on(json("{}")) {
    Ok(patterns) => assert_eq(patterns.length(), 0)
    Err(e) => abort("unexpected rejection: " + e)
  }
}

///|
test "parse_stop_on rejects wrong types, long patterns and too many patterns" {
  for
    text in [
      "{\"stop_on\":5}", "{\"stop_on\":true}", "{\"stop_on\":{}}", "{\"stop_on\":null}",
      "{\"stop_on\":[\"ok\",2]}",
    ] {
    let out = parse_stop_on(json(text))
    match out {
      Err(e) => assert_true(e.contains("\"reason\":\"bad-stop-on:"))
      Ok(_) => abort("expected bad-stop-on for " + text)
    }
  }
  let long = parse_stop_on(json("{\"stop_on\":\"" + "p".repeat(257) + "\"}"))
  match long {
    Err(e) =>
      assert_eq(
        e, "{\"v\":1,\"action\":\"retry\",\"reason\":\"stop-on-too-long: stop_on is longer than 256 characters\"}",
      )
    Ok(_) => abort("expected stop-on-too-long")
  }
  let long_entry = parse_stop_on(
    json("{\"stop_on\":[\"ok\",\"" + "p".repeat(257) + "\"]}"),
  )
  match long_entry {
    Err(e) => assert_true(e.contains("\"reason\":\"stop-on-too-long:"))
    Ok(_) => abort("expected stop-on-too-long for a list entry")
  }
  let mut items = ""
  for i in 0..<17 {
    if i > 0 {
      items = items + ","
    }
    items = items + "\"p" + i.to_string() + "\""
  }
  let many = parse_stop_on(json("{\"stop_on\":[" + items + "]}"))
  match many {
    Err(e) =>
      assert_true(
        e.contains(
          "\"reason\":\"stop-on-too-many: at most 16 stop_on patterns, got 17\"",
        ),
      )
    Ok(_) => abort("expected stop-on-too-many")
  }
  // Sixteen non-blank patterns pass; blank entries are dropped and do not count.
  let mut sixteen_items = ""
  for i in 0..<16 {
    if i > 0 {
      sixteen_items = sixteen_items + ","
    }
    sixteen_items = sixteen_items + "\"p" + i.to_string() + "\""
  }
  let sixteen = parse_stop_on(
    json("{\"stop_on\":[" + sixteen_items + ",\"\",\"  \"]}"),
  )
  match sixteen {
    Err(e) => abort("unexpected rejection: " + e)
    Ok(patterns) => assert_eq(patterns.length(), 16)
  }
}

///|
test "parse_hang_s accepts integers in 1..=86400 and rejects everything else" {
  assert_true(parse_hang_s(json("{}")) is Ok(None))
  assert_true(parse_hang_s(json("{\"hang_s\":1}")) is Ok(Some(1)))
  assert_true(parse_hang_s(json("{\"hang_s\":86400}")) is Ok(Some(86400)))
  for
    text in [
      "{\"hang_s\":0}", "{\"hang_s\":-1}", "{\"hang_s\":86401}", "{\"hang_s\":1.5}",
      "{\"hang_s\":\"10\"}", "{\"hang_s\":true}", "{\"hang_s\":null}",
    ] {
    match parse_hang_s(json(text)) {
      Err(e) =>
        assert_eq(
          e, "{\"v\":1,\"action\":\"retry\",\"reason\":\"bad-hang: hang_s must be an integer between 1 and 86400 seconds\"}",
        )
      Ok(_) => abort("expected bad-hang for " + text)
    }
  }
}

///|
test "parse_stream accepts only booleans" {
  assert_true(parse_stream(json("{}")) is Ok(false))
  assert_true(parse_stream(json("{\"stream\":true}")) is Ok(true))
  assert_true(parse_stream(json("{\"stream\":false}")) is Ok(false))
  for text in ["{\"stream\":1}", "{\"stream\":\"true\"}", "{\"stream\":null}"] {
    match parse_stream(json(text)) {
      Err(e) =>
        assert_eq(
          e, "{\"v\":1,\"action\":\"retry\",\"reason\":\"bad-stream: stream must be true or false\"}",
        )
      Ok(_) => abort("expected bad-stream for " + text)
    }
  }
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
    out, "{\"v\":1,\"action\":\"retry\",\"reason\":\"empty-batch: commands was empty; a batch needs at least one command\"}",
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
test "compile_batch rejects a non-boolean background" {
  let out = compile_batch(
    json_list("[{\"shell\":\"a\",\"background\":\"yes\"}]"),
  )
  assert_eq(
    out, "{\"v\":1,\"action\":\"retry\",\"reason\":\"bad-background: background must be true or false\"}",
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
