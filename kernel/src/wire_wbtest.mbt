// White-box tests for the pure wire helpers the loop shares with this package: one message,
// transcript (de)serialisation, the guest's memory trim, the status-footer formatting and
// the harness pairing. They need no host, no interface package and no component.

///|
fn wired_message(role : String, content : String) -> Json {
  message(role, content)
}

///|
fn role_of(j : Json) -> String? {
  string_field(j, "role")
}

///|
fn content_of(j : Json) -> String? {
  string_field(j, "content")
}

///|
test "message is one role/content object" {
  assert_eq(
    messages_json([wired_message("system", "hi")]),
    "[{\"role\":\"system\",\"content\":\"hi\"}]",
  )
}

///|
test "message escapes its content and keeps UTF-8" {
  assert_eq(
    messages_json([wired_message("user", "a\"b\nc 你好")]),
    "[{\"role\":\"user\",\"content\":\"a\\\"b\\nc 你好\"}]",
  )
}

///|
test "messages_json renders the empty transcript" {
  let empty : Array[Json] = []
  assert_eq(messages_json(empty), "[]")
}

///|
test "messages_json preserves message order" {
  let out = messages_json([
    wired_message("system", "s"),
    wired_message("user", "u"),
  ])
  assert_eq(
    out, "[{\"role\":\"system\",\"content\":\"s\"},{\"role\":\"user\",\"content\":\"u\"}]",
  )
}

///|
test "parse_messages reads a transcript" {
  let msgs = parse_messages(
    "[{\"role\":\"system\",\"content\":\"a\"},{\"role\":\"user\",\"content\":\"b\"}]",
  )
  assert_eq(msgs.length(), 2)
  assert_eq(role_of(msgs[0]), Some("system"))
  assert_eq(content_of(msgs[1]), Some("b"))
}

///|
test "parse_messages falls back to empty for nothing usable" {
  for text in ["", "not json", "{\"role\":\"system\"}", "42"] {
    assert_eq(parse_messages(text).length(), 0)
  }
}

///|
test "parse_messages_opt distinguishes nothing from an empty array" {
  // A deliberate clear is "[]"; a missing or broken transcript is None.
  for text in ["", "not json", "{\"role\":\"system\"}", "42"] {
    assert_eq(parse_messages_opt(text), None)
  }
  match parse_messages_opt("[]") {
    Some(msgs) => assert_eq(msgs.length(), 0)
    None => fail("an empty array must be honoured as a deliberate clear")
  }
}

///|
test "trim leaves a short transcript alone" {
  let msgs = [wired_message("system", "s0"), wired_message("user", "u1")]
  assert_eq(trim(msgs, 8).length(), 2)
}

///|
test "trim with keep zero is a no-op" {
  let msgs = [
    wired_message("system", "s0"),
    wired_message("user", "u1"),
    wired_message("assistant", "a2"),
  ]
  assert_eq(trim(msgs, 0).length(), 3)
  assert_eq(trim(msgs, -4).length(), 3)
}

///|
test "trim keeps the system message and the most recent turns" {
  let msgs = [
    wired_message("system", "s0"),
    wired_message("user", "u1"),
    wired_message("assistant", "a2"),
    wired_message("user", "u3"),
    wired_message("assistant", "a4"),
    wired_message("user", "u5"),
  ]
  let out = trim(msgs, 3)
  assert_eq(out.length(), 4)
  assert_eq(role_of(out[0]), Some("system"))
  assert_eq(content_of(out[0]), Some("s0"))
  assert_eq(content_of(out[1]), Some("u3"))
  assert_eq(content_of(out[2]), Some("a4"))
  assert_eq(content_of(out[3]), Some("u5"))
}

///|
test "trim stops at the keep+1 boundary" {
  let msgs = [
    wired_message("system", "s0"),
    wired_message("user", "u1"),
    wired_message("assistant", "a2"),
    wired_message("user", "u3"),
    wired_message("assistant", "a4"),
    wired_message("user", "u5"),
  ]
  // length 6 <= keep 5 + 1, so nothing is dropped.
  assert_eq(trim(msgs, 5).length(), 6)
}

///|
test "human_tokens prints small counts plainly" {
  assert_eq(human_tokens(0), "0")
  assert_eq(human_tokens(7), "7")
  assert_eq(human_tokens(999), "999")
}

///|
test "human_tokens switches to k at a thousand" {
  assert_eq(human_tokens(1000), "1.0k")
  assert_eq(human_tokens(1234), "1.2k")
  assert_eq(human_tokens(18400), "18.4k")
  assert_eq(human_tokens(999999), "999.9k")
}

///|
test "human_tokens switches to M at a million" {
  assert_eq(human_tokens(1000000), "1.0M")
  assert_eq(human_tokens(1234567), "1.2M")
}

///|
test "human_duration prints seconds below a minute" {
  assert_eq(human_duration(0L), "0s")
  assert_eq(human_duration(999L), "0s")
  assert_eq(human_duration(1000L), "1s")
  assert_eq(human_duration(59999L), "59s")
}

///|
test "human_duration prints minutes below an hour" {
  assert_eq(human_duration(60000L), "1m0s")
  assert_eq(human_duration(61000L), "1m1s")
  assert_eq(human_duration(3599000L), "59m59s")
}

///|
test "human_duration prints hours at an hour" {
  assert_eq(human_duration(3600000L), "1h0m")
  assert_eq(human_duration(3661000L), "1h1m")
  assert_eq(human_duration(90061000L), "25h1m")
}

///|
test "harness_pairs zips names and hints in order" {
  let pairs = harness_pairs(["plan", "minimal"], [
    "re-state the plan", "just do it",
  ])
  assert_eq(pairs.length(), 2)
  let (first_name, first_hint) = pairs[0]
  assert_eq(first_name, "plan")
  assert_eq(first_hint, "re-state the plan")
  let (second_name, second_hint) = pairs[1]
  assert_eq(second_name, "minimal")
  assert_eq(second_hint, "just do it")
}

///|
test "harness_pairs is empty for an empty run" {
  assert_eq(harness_pairs([], []).length(), 0)
}

///|
test "harness_pairs keeps a name whose hint is missing" {
  let pairs = harness_pairs(["plan"], [])
  assert_eq(pairs.length(), 1)
  let (name, hint) = pairs[0]
  assert_eq(name, "plan")
  assert_eq(hint, "")
}

///|
test "harness_names joins the offered loops" {
  assert_eq(harness_names([]), "")
  assert_eq(harness_names(["plan"]), "plan")
  assert_eq(harness_names(["plan", "minimal", "audit"]), "plan, minimal, audit")
}
