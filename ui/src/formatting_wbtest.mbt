/// White-box tests for the console's pure formatting helpers in `main.mbt` (cost label,
/// event-kind CSS class, session lookup) and the two JSON request bodies.
///
/// White-box because these are package-private, like the parsers in
/// `parsing_wbtest.mbt`. Everything here is a pure function of its arguments: no `@js`, no
/// DOM, no `fetch`, so the suite runs offline. Rendering, `sessionStorage` and the HTTP
/// paths stay covered by `ui/test/wire.test.mjs` (jsdom), which this file does not duplicate.

///|
test "compact_cost: blank for zero, dollars otherwise" {
  assert_eq(compact_cost(0.0), "")
  assert_eq(compact_cost(0.25), "$0.25")
  assert_eq(compact_cost(12.5), "$12.50")
  // Spend arrives as a JSON double, so it carries binary noise; the label rounds to cents
  // instead of printing `$0.30000000000000004` or a long tail of digits.
  assert_eq(compact_cost(0.1 + 0.2), "$0.30")
  assert_eq(compact_cost(1.0 / 3.0), "$0.33")
  assert_eq(compact_cost(0.0003), "$0.00")
  assert_eq(compact_cost(1234567.891), "$1234567.89")
  // A rounded-to-zero cost is still a cost: it was not free, it was less than a cent.
  assert_eq(compact_cost(0.004), "$0.00")
}

///|
test "kind_class: known kinds pass through, anything else is unknown" {
  let known : Array[String] = [
    "system", "model", "tool", "human", "status", "task", "done",
  ]
  for kind in known {
    assert_eq(kind_class(kind), kind)
  }
  // The comparison is exact: a new kind from a newer console renders as "unknown"
  // (neutral styling) instead of borrowing another kind's class.
  assert_eq(kind_class("weird"), "unknown")
  assert_eq(kind_class(""), "unknown")
  assert_eq(kind_class("System"), "unknown")
  assert_eq(kind_class("tool "), "unknown")
}

///|
test "session_title and session_task: chosen row, or an empty-ish fallback" {
  let sessions = parse_sessions(
    "[{\"session\":\"s1\",\"task\":\"first\"},{\"session\":\"s2\",\"task\":\"second\"}]",
  )
  assert_eq(session_title(sessions, "s2"), "second")
  assert_eq(session_task(sessions, "s2"), "second")
  // The title falls back to the selected id when the list no longer carries the session;
  // only the task has no fallback, because inventing one would put words in the person's mouth.
  assert_eq(session_title(sessions, "gone"), "gone")
  assert_eq(session_task(sessions, "gone"), "")
  assert_eq(session_title([], "s1"), "s1")
  assert_eq(session_task([], "s1"), "")
}

///|
test "message_body and new_session_body carry exactly their one field, escaped" {
  let text = "hello \"world\"\nline 2"
  let sent = parse_json(message_body(text))
  assert_eq(json_string(sent, "text"), text)
  assert_eq(json_string(sent, "task"), "")

  let created = parse_json(new_session_body("do the thing"))
  assert_eq(json_string(created, "task"), "do the thing")
  assert_eq(json_string(created, "text"), "")

  // Both are JSON objects on the wire, not bare strings.
  assert_true(sent is Object(_))
  assert_true(created is Object(_))
}
