/// White-box tests for the console's hand-rolled JSON readers and the API response
/// parsers in `main.mbt`.
///
/// They live in `*_wbtest.mbt` because every function under test is package-private: the
/// page's whole public surface is `main`, and widening the API just to reach a parser would
/// expose helpers nothing else is meant to call. Nothing here touches `@js`, the DOM or
/// `sessionStorage` — those are `ui/test/wire.test.mjs`'s job (jsdom), so this file stays a
/// pure data-in/data-out suite and runs offline under `moon test --target js`.

// ---------------------------------------------------------------------------------------
// Field readers: a missing key and a key of the wrong JSON type both have to be tolerated,
// because the console may be older than the UI (or the other way round) and a row it cannot
// read must render as a blank cell, not blank the page.
// ---------------------------------------------------------------------------------------

///|
test "json_string: strings, number coercion, missing and wrong types" {
  let data = parse_json(
    "{\"s\":\"hello\",\"n\":42,\"f\":3.9,\"b\":true,\"z\":null,\"a\":[1],\"o\":{}}",
  )
  assert_eq(json_string(data, "s"), "hello")
  // A number in a string slot is coerced through Int, so 42 renders "42".
  assert_eq(json_string(data, "n"), "42")
  assert_eq(json_string(data, "f"), "3")
  assert_eq(json_string(data, "b"), "")
  assert_eq(json_string(data, "z"), "")
  assert_eq(json_string(data, "a"), "")
  assert_eq(json_string(data, "o"), "")
  assert_eq(json_string(data, "missing"), "")
  assert_eq(json_string(parse_json("[]"), "s"), "")
  assert_eq(json_string(Json::null(), "s"), "")
}

///|
test "json_int: numbers, truncation, missing and wrong types" {
  let data = parse_json(
    "{\"turns\":7,\"half\":2.9,\"neg\":-4,\"str\":\"9\",\"b\":true}",
  )
  assert_eq(json_int(data, "turns"), 7)
  assert_eq(json_int(data, "half"), 2)
  assert_eq(json_int(data, "neg"), -4)
  // A string is not a number even when it looks like one: the cell falls back to 0.
  assert_eq(json_int(data, "str"), 0)
  assert_eq(json_int(data, "b"), 0)
  assert_eq(json_int(data, "missing"), 0)
  assert_eq(json_int(parse_json("\"x\""), "turns"), 0)
}

///|
test "json_double: numbers, missing and wrong types" {
  let data = parse_json("{\"cost\":1.25,\"int\":3,\"str\":\"1.5\",\"b\":false}")
  assert_eq(json_double(data, "cost"), 1.25)
  assert_eq(json_double(data, "int"), 3.0)
  assert_eq(json_double(data, "str"), 0.0)
  assert_eq(json_double(data, "b"), 0.0)
  assert_eq(json_double(data, "missing"), 0.0)
  assert_eq(json_double(parse_json("null"), "cost"), 0.0)
}

///|
test "json_bool: true, false, missing and wrong types" {
  let data = parse_json("{\"yes\":true,\"no\":false,\"one\":1,\"s\":\"true\"}")
  assert_true(json_bool(data, "yes"))
  assert_false(json_bool(data, "no"))
  // Only JSON `true` is true: 1 and "true" are not booleans.
  assert_false(json_bool(data, "one"))
  assert_false(json_bool(data, "s"))
  assert_false(json_bool(data, "missing"))
  assert_false(json_bool(parse_json("[]"), "yes"))
}

// ---------------------------------------------------------------------------------------
// parse_json / api_error
// ---------------------------------------------------------------------------------------

///|
test "parse_json: malformed bodies become Json::null" {
  let malformed : Array[String] = [
    "", "   ", "not json", "{\"a\":", "[1,", "{\"a\":1} trailing", "{'a':1}",
  ]
  for body in malformed {
    assert_true(parse_json(body) is Null, msg="expected null for: \{body}")
  }
}

///|
test "parse_json: valid JSON keeps its shape" {
  assert_eq(json_string(parse_json("{\"a\":\"b\"}"), "a"), "b")
  assert_true(parse_json("null") is Null)
  assert_true(parse_json("true") is True)
  assert_true(parse_json("false") is False)
  assert_true(parse_json("3.5") is Number(_))
  assert_true(parse_json("\"x\"") is String("x"))
  assert_true(parse_json("[1,2]") is Array(_))
  assert_true(parse_json("{}") is Object(_))
  // Whitespace around the document is fine.
  assert_eq(json_string(parse_json("  {\"a\": \"b\"}  "), "a"), "b")
}

///|
test "api_error: the console sentence wins, the raw body is the fallback" {
  assert_eq(api_error("{\"error\":\"session not found\"}"), "session not found")
  // A sentence that is not a string still goes through json_string, which coerces numbers.
  assert_eq(api_error("{\"error\":42}"), "42")
  // An empty or non-string `error` is no sentence: the body is shown verbatim.
  assert_eq(api_error("{\"error\":\"\"}"), "{\"error\":\"\"}")
  assert_eq(api_error("{\"error\":true}"), "{\"error\":true}")
  assert_eq(api_error("{\"other\":1}"), "{\"other\":1}")
  assert_eq(api_error("plain text"), "plain text")
  assert_eq(api_error("<html>500</html>"), "<html>500</html>")
  assert_eq(api_error(""), "")
}

// ---------------------------------------------------------------------------------------
// parse_sessions / parse_detail / parse_subtasks / parse_events / max_seq
// ---------------------------------------------------------------------------------------

///|
test "parse_sessions: rows, defaults and unknown fields" {
  let body = "[{\"session\":\"s1\",\"status\":\"running\",\"turns\":3,\"task\":\"do it\"," +
    "\"cost_usd\":0.5,\"extra\":\"ignored\"},{\"session\":\"s2\"}]"
  let rows = parse_sessions(body)
  assert_eq(rows.length(), 2)
  assert_eq(rows[0].id, "s1")
  assert_eq(rows[0].status, "running")
  assert_eq(rows[0].turns, 3)
  assert_eq(rows[0].task, "do it")
  assert_eq(rows[0].cost_usd, 0.5)
  // A row the UI cannot read completely still renders, with blank/zero defaults.
  assert_eq(rows[1].id, "s2")
  assert_eq(rows[1].status, "")
  assert_eq(rows[1].turns, 0)
  assert_eq(rows[1].task, "")
  assert_eq(rows[1].cost_usd, 0.0)
}

///|
test "parse_sessions: empty, non-array and malformed bodies yield no rows" {
  assert_eq(parse_sessions("[]").length(), 0)
  assert_eq(parse_sessions("").length(), 0)
  assert_eq(parse_sessions("not json").length(), 0)
  assert_eq(parse_sessions("{\"session\":\"s1\"}").length(), 0)
  assert_eq(parse_sessions("\"s1\"").length(), 0)
  // Non-object entries are not dropped: each still occupies a row with defaults.
  assert_eq(parse_sessions("[null,1,\"x\"]").length(), 3)
}

///|
test "parse_detail: counters, summary, harness, endpoint and diagnostics" {
  let body = "{\"running\":true,\"status\":\"busy\",\"turns\":4,\"cost_usd\":0.125," +
    "\"summary\":\"done\",\"harness\":\"plan\",\"model_endpoint\":{\"api_base\":" +
    "\"http://magpie.limes.svc.cluster.local:8080/v1\",\"api_style\":\"openai\"}," +
    "\"diagnostics\":{\"phase\":\"Failed\",\"exit_code\":null,\"containers\":[" +
    "{\"name\":\"agent\",\"state\":\"terminated\",\"reason\":\"Error\",\"exit_code\":1," +
    "\"message\":\"agent command failed\"},{\"name\":\"gateway\",\"state\":\"waiting\"," +
    "\"reason\":\"CrashLoopBackOff\",\"exit_code\":null,\"message\":\"back-off\"}]," +
    "\"events\":[{\"type\":\"Warning\",\"reason\":\"Failed\",\"message\":\"agent failed\"}]}," +
    "\"subtasks\":[{\"kind\":\"agent\",\"harness\":\"plan\",\"state\":\"done\"}," +
    "{\"kind\":\"shell\",\"state\":\"running\"}]}"
  match parse_detail(body) {
    Some(detail) => {
      assert_true(detail.running)
      assert_eq(detail.status, "busy")
      assert_eq(detail.turns, 4)
      assert_eq(detail.cost_usd, 0.125)
      assert_eq(detail.summary, "done")
      assert_eq(detail.harness, "plan")
      // No backend/capabilities in the body: the old-console defaults are all enabled.
      assert_eq(detail.backend, "")
      assert_true(detail.send_message)
      assert_true(detail.stop_command)
      assert_true(detail.stop_session)
      assert_eq(
        detail.endpoint,
        "model: http://magpie.limes.svc.cluster.local:8080/v1 (openai)",
      )
      assert_true(detail.has_diagnostics)
      assert_eq(detail.failure_header, "launch failed: Pod phase Failed")
      assert_eq(detail.failure_containers.length(), 2)
      assert_eq(
        detail.failure_containers[0],
        "agent: terminated · Error · exit 1 · agent command failed",
      )
      assert_eq(
        detail.failure_containers[1],
        "gateway: waiting · CrashLoopBackOff · back-off",
      )
      assert_eq(detail.failure_events.length(), 1)
      assert_eq(detail.failure_events[0], "Warning · Failed · agent failed")
      assert_eq(detail.subtasks.length(), 2)
      assert_eq(detail.subtasks[0].kind, "agent")
      assert_eq(detail.subtasks[0].harness, "plan")
      assert_eq(detail.subtasks[0].state, "done")
      // A shell subtask has no harness of its own.
      assert_eq(detail.subtasks[1].kind, "shell")
      assert_eq(detail.subtasks[1].harness, "")
      assert_eq(detail.subtasks[1].state, "running")
    }
    None => fail("expected a detail object")
  }
}

///|
test "parse_detail: missing fields default, non-objects are None" {
  match parse_detail("{\"turns\":2}") {
    Some(detail) => {
      assert_false(detail.running)
      assert_eq(detail.status, "")
      assert_eq(detail.turns, 2)
      assert_eq(detail.cost_usd, 0.0)
      assert_eq(detail.summary, "")
      assert_eq(detail.harness, "")
      // An old console that sends no backend/capabilities must keep the old action behaviour.
      assert_eq(detail.backend, "")
      assert_true(detail.send_message)
      assert_true(detail.stop_command)
      assert_true(detail.stop_session)
      // An old console that sends no endpoint/diagnostics/subtasks must not break the pane.
      assert_eq(detail.endpoint, "")
      assert_false(detail.has_diagnostics)
      assert_eq(detail.failure_header, "")
      assert_eq(detail.failure_containers.length(), 0)
      assert_eq(detail.failure_events.length(), 0)
      assert_eq(detail.subtasks.length(), 0)
    }
    None => fail("expected a detail object")
  }
  assert_true(parse_detail("[]") is None)
  assert_true(parse_detail("not json") is None)
  assert_true(parse_detail("") is None)
  assert_true(parse_detail("null") is None)
}

///|
test "parse_detail: backend and capabilities are read exactly when present" {
  let k8s = parse_detail(
    "{\"backend\":\"k8s\",\"capabilities\":{\"send_message\":false," +
    "\"stop_command\":false,\"stop_session\":true}}",
  )
  match k8s {
    Some(detail) => {
      assert_eq(detail.backend, "k8s")
      assert_false(detail.send_message)
      assert_false(detail.stop_command)
      assert_true(detail.stop_session)
    }
    None => fail("expected a detail object")
  }
  // A capabilities object present with a missing flag reads that flag as false, not as the
  // old-console "enabled" default.
  match
    parse_detail(
      "{\"backend\":\"local\",\"capabilities\":{\"stop_session\":false}}",
    ) {
    Some(detail) => {
      assert_eq(detail.backend, "local")
      assert_false(detail.send_message)
      assert_false(detail.stop_command)
      assert_false(detail.stop_session)
    }
    None => fail("expected a detail object")
  }
  // A null backend (a CLI/foreign session) is the same as an absent field for the UI.
  match
    parse_detail(
      "{\"backend\":null,\"capabilities\":{\"send_message\":true," +
      "\"stop_command\":false,\"stop_session\":false}}",
    ) {
    Some(detail) => {
      assert_eq(detail.backend, "")
      assert_true(detail.send_message)
      assert_false(detail.stop_command)
      assert_false(detail.stop_session)
    }
    None => fail("expected a detail object")
  }
  // capabilities: null (or the wrong type) is treated as absent, i.e. all enabled.
  match parse_detail("{\"capabilities\":null}") {
    Some(detail) => {
      assert_true(detail.send_message)
      assert_true(detail.stop_command)
      assert_true(detail.stop_session)
    }
    None => fail("expected a detail object")
  }
}

///|
test "parse_subtasks: a missing or wrong-typed array is empty" {
  assert_eq(parse_subtasks(parse_json("{}")).length(), 0)
  assert_eq(parse_subtasks(parse_json("{\"subtasks\":\"nope\"}")).length(), 0)
  assert_eq(parse_subtasks(parse_json("{\"subtasks\":{}}")).length(), 0)
  assert_eq(parse_subtasks(parse_json("[]")).length(), 0)
  let rows = parse_subtasks(
    parse_json(
      "{\"subtasks\":[{\"kind\":\"agent\",\"harness\":\"minimal\",\"state\":\"queued\"}]}",
    ),
  )
  assert_eq(rows.length(), 1)
  assert_eq(rows[0].kind, "agent")
  assert_eq(rows[0].harness, "minimal")
  assert_eq(rows[0].state, "queued")
}

///|
test "parse_events: rows, defaults and unknown fields" {
  let body = "[{\"seq\":1,\"kind\":\"system\",\"detail\":\"hi\",\"extra\":1},{\"seq\":2}]"
  let events = parse_events(body)
  assert_eq(events.length(), 2)
  assert_eq(events[0].seq, 1)
  assert_eq(events[0].kind, "system")
  assert_eq(events[0].detail, "hi")
  assert_eq(events[1].seq, 2)
  assert_eq(events[1].kind, "")
  assert_eq(events[1].detail, "")
}

///|
test "parse_events: empty, non-array and malformed bodies yield no events" {
  assert_eq(parse_events("[]").length(), 0)
  assert_eq(parse_events("").length(), 0)
  assert_eq(parse_events("not json").length(), 0)
  assert_eq(parse_events("{\"seq\":1}").length(), 0)
  assert_eq(parse_events("[{\"seq\":3},{\"seq\":4}]").length(), 2)
}

///|
test "max_seq: the highest seq seen, and -1 when there is nothing" {
  assert_eq(max_seq([]), -1)
  let events = parse_events(
    "[{\"seq\":3},{\"seq\":1},{\"seq\":9},{\"seq\":9},{\"seq\":0}]",
  )
  assert_eq(max_seq(events), 9)
  // The cursor starts at -1 and only rises, so a page of (unexpected) negative seqs
  // leaves it at -1: `since=-1` re-reads them rather than skipping the timeline.
  let negative : Array[TimelineEvent] = [
    { seq: -5, kind: "system", detail: "", },
    { seq: -2, kind: "system", detail: "", },
  ]
  assert_eq(max_seq(negative), -1)
  // A zero seq is a real maximum once there is a page.
  assert_eq(max_seq(parse_events("[{\"seq\":0}]")), 0)
}
