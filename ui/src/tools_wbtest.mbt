/// White-box tests for the Tool artifacts panel's pure helpers in `main.mbt`: the tolerant
/// `/api/tools` parser, the display helpers (digest shortening, allowlist text, toggle label).
///
/// White-box because these are package-private, like `parsing_wbtest.mbt` and
/// `formatting_wbtest.mbt`. Everything here is a pure function of its arguments: no `@js`, no
/// DOM, no `fetch`, so the suite runs offline. The panel's wiring is covered by
/// `ui/test/wire.test.mjs` (jsdom), which this file does not duplicate.

///|
test "parse_tools: reads all fields and defaults missing or mistyped ones" {
  let body = "{\"tools\":[{\"name\":\"hello_tool\",\"version\":\"0.1.0\"," +
    "\"description\":\"A tiny tool artifact used by the offline tests\"," +
    "\"runtime\":\"moonrun-v1\",\"inputSchema\":{\"type\":\"object\",\"properties\":{}}," +
    "\"permissions\":{\"fs\":{\"read\":[\".\"],\"write\":[]}," +
    "\"net\":{\"connect\":[\"example.com:443\"]},\"process\":{\"spawn\":false}}," +
    "\"sourceSha256\":\"aaaa\",\"wasmSha256\":\"bbbb\",\"visibility\":\"shared\"," +
    "\"server\":\"limes_tools\",\"allowedSessions\":[\"session-a\"]}]}"
  let tools = parse_tools(body)
  assert_eq(tools.length(), 1)
  let tool = tools[0]
  assert_eq(tool.name, "hello_tool")
  assert_eq(tool.version, "0.1.0")
  assert_eq(tool.description, "A tiny tool artifact used by the offline tests")
  assert_eq(tool.runtime, "moonrun-v1")
  assert_eq(
    tool.input_schema.stringify(),
    "{\"type\":\"object\",\"properties\":{}}",
  )
  // The compact JSON is what the card's `.tool-permissions` and `.tool-schema-json` show;
  // insertion order is kept, so the page's text matches the API's object order.
  assert_eq(
    tool.permissions.stringify(),
    "{\"fs\":{\"read\":[\".\"],\"write\":[]},\"net\":{\"connect\":[\"example.com:443\"]}," +
    "\"process\":{\"spawn\":false}}",
  )
  assert_eq(tool.source_sha256, "aaaa")
  assert_eq(tool.wasm_sha256, "bbbb")
  assert_eq(tool.visibility, "shared")
  assert_eq(tool.server, "limes_tools")
  assert_eq(tool.allowed_sessions, Some(["session-a"]))
  // A second artifact with only a name: every string defaults to "", both JSON blocks to {},
  // and an absent allowlist to None (every session).
  let minimal = parse_tools("{\"tools\":[{\"name\":\"bare\"}]}")
  assert_eq(minimal.length(), 1)
  let bare = minimal[0]
  assert_eq(bare.name, "bare")
  assert_eq(bare.version, "")
  assert_eq(bare.description, "")
  assert_eq(bare.runtime, "")
  assert_eq(bare.input_schema.stringify(), "{}")
  assert_eq(bare.permissions.stringify(), "{}")
  assert_eq(bare.source_sha256, "")
  assert_eq(bare.wasm_sha256, "")
  assert_eq(bare.visibility, "")
  assert_eq(bare.server, "")
  assert_eq(bare.allowed_sessions, None)
  // Mistyped fields are tolerated: a number where a string belongs is coerced like elsewhere in
  // the page, a string or number where an object belongs becomes {}, and a string where the
  // allowlist belongs is None.
  let odd = parse_tools(
    "{\"tools\":[{\"name\":7,\"inputSchema\":\"nope\",\"permissions\":42," +
    "\"allowedSessions\":\"session-a\"}]}",
  )
  assert_eq(odd[0].name, "7")
  assert_eq(odd[0].input_schema.stringify(), "{}")
  assert_eq(odd[0].permissions.stringify(), "{}")
  assert_eq(odd[0].allowed_sessions, None)
}

///|
test "parse_tools: allowedSessions null, list and absent; missing or empty tools" {
  let body = "{\"tools\":[" +
    "{\"name\":\"a\",\"allowedSessions\":null}," +
    "{\"name\":\"b\",\"allowedSessions\":[]}," +
    "{\"name\":\"c\",\"allowedSessions\":[\"s1\",\"s2\"]}," +
    "{\"name\":\"d\"}," +
    "{\"name\":\"e\",\"allowedSessions\":[\"s1\",7,\"s2\"]}," +
    "{\"name\":\"f\",\"allowedSessions\":{}}]}"
  let tools = parse_tools(body)
  assert_eq(tools.length(), 6)
  // null, absent and mistyped all mean "every session": None, not Some([]).
  assert_eq(tools[0].allowed_sessions, None)
  // An explicit [] is Some([]) — nobody — and stays distinct from null.
  assert_eq(tools[1].allowed_sessions, Some([]))
  assert_eq(tools[2].allowed_sessions, Some(["s1", "s2"]))
  assert_eq(tools[3].allowed_sessions, None)
  // A malformed entry inside the array is skipped, not turned into None or a blank id.
  assert_eq(tools[4].allowed_sessions, Some(["s1", "s2"]))
  assert_eq(tools[5].allowed_sessions, None)
  // Missing, empty and mistyped tools arrays are all an empty registry; a malformed or
  // non-object body renders no cards either.
  assert_eq(parse_tools("{\"tools\":[]}").length(), 0)
  assert_eq(parse_tools("{}").length(), 0)
  assert_eq(parse_tools("{\"tools\":\"none\"}").length(), 0)
  assert_eq(parse_tools("not json").length(), 0)
  assert_eq(parse_tools("[]").length(), 0)
}

///|
test "short_digest: 12 characters plus an ellipsis only when the digest is longer" {
  assert_eq(short_digest("b".repeat(64)), "bbbbbbbbbbbb…")
  assert_eq(short_digest("a".repeat(12)), "aaaaaaaaaaaa")
  assert_eq(short_digest("a".repeat(13)), "aaaaaaaaaaaa…")
  assert_eq(short_digest(""), "")
  assert_eq(short_digest("abc"), "abc")
}

///|
test "allowlist_text: every session, none, or the joined list" {
  assert_eq(allowlist_text(None), "allowed sessions: every session")
  assert_eq(allowlist_text(Some([])), "allowed sessions: none")
  assert_eq(allowlist_text(Some(["session-a"])), "allowed sessions: session-a")
  assert_eq(
    allowlist_text(Some(["session-a", "session-b"])),
    "allowed sessions: session-a, session-b",
  )
}

///|
test "tools_label: Tools before load and when unsupported, Tools (N) once loaded" {
  assert_eq(tools_label(false, false, 0), "Tools")
  assert_eq(tools_label(false, false, 3), "Tools")
  assert_eq(tools_label(false, true, 0), "Tools")
  assert_eq(tools_label(true, false, 0), "Tools (0)")
  assert_eq(tools_label(true, false, 3), "Tools (3)")
  // A 404 sets tools_loaded too, but an unsupported console has no count to show.
  assert_eq(tools_label(true, true, 0), "Tools")
}
