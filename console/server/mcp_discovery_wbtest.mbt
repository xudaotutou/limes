///|
/// Unit tests for the pure MCP discovery helpers: response selection (JSON vs SSE), error
/// extraction, clipping and page validation. The HTTP/header/pagination/auth paths are
/// covered end to end by `tests/mcp_console_tests.sh`.
test "mcp discovery selects JSON and SSE responses and extracts errors" {
  // Direct JSON response.
  let direct = mcp_discovery_select_response(
    "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"result\":{\"tools\":[]}}", "x",
  )
  match direct {
    Ok(obj) => assert_true(obj.get("result") is Some(_))
    Err(error) => fail("direct JSON: " + error)
  }
  // SSE with a notification first and the matching response second.
  let sse = "event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\"}\n\n" +
    "event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":\"x\",\"result\":{\"tools\":[{\"name\":\"a\"}]}}\n\n"
  match mcp_discovery_select_response(sse, "x") {
    Ok(obj) =>
      assert_true(
        match obj.get("result") {
          Some(@json.Json::Object(map)) => map.get("tools") is Some(_)
          _ => false
        },
      )
    Err(error) => fail("SSE: " + error)
  }
  // An SSE body whose matching id is absent still returns the first result/error object.
  match
    mcp_discovery_select_response(
      "data: {\"jsonrpc\":\"2.0\",\"id\":\"other\",\"result\":{}}\n\n", "x",
    ) {
    Ok(_) => ()
    Err(error) => fail("SSE fallback: " + error)
  }
  // JSON-RPC errors are extracted with their code, and non-JSON bodies are not echoed.
  let err = mcp_discovery_rpc_error(
    match
      @json.parse(
        "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"error\":{\"code\":-32603,\"message\":\"boom\"}}",
      ) {
      @json.Json::Object(map) => map
      _ => fail("fixture")
    },
  )
  assert_eq(err, Some("boom (JSON-RPC code -32603)"))
  assert_eq(mcp_discovery_rpc_error(Map([])), None)
  assert_eq(
    mcp_discovery_http_detail("{\"error\":\"plain error\"}"),
    "plain error",
  )
  assert_eq(mcp_discovery_http_detail("not json at all"), "")
  // A long error detail is clipped; a short one is untouched.
  let long = mcp_discovery_clip("abcdefghij".repeat(50), 8)
  assert_true(long.has_prefix("abcdefgh") && long.has_suffix("…"))
  assert_eq(mcp_discovery_clip("short", 8), "short")
  // Empty and non-JSON/non-SSE bodies are errors, not silent empty results.
  assert_true(mcp_discovery_select_response("", "x") is Err(_))
  assert_true(mcp_discovery_select_response("plain text", "x") is Err(_))
}

///|
test "mcp discovery page validates tools, cursors and JSON-RPC errors" {
  let ok = match
    @json.parse(
      "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"result\":{\"tools\":[{\"name\":\"echo\",\"description\":\"Echo\",\"inputSchema\":{\"type\":\"object\"}},{\"name\":\"search\"}],\"nextCursor\":\"page-2\"}}",
    ) {
    @json.Json::Object(map) => map
    _ => fail("fixture")
  }
  match mcp_discovery_page("srv", ok) {
    Ok((tools, cursor)) => {
      assert_eq(tools.length(), 2)
      assert_eq(tools[0].name, "echo")
      assert_eq(tools[1].name, "search")
      assert_eq(tools[1].description, "")
      assert_eq(cursor, Some("page-2"))
    }
    Err((_, message)) => fail("valid page: " + message)
  }
  // Blank/null nextCursor means the last page; missing tools means an empty list.
  let last = match
    @json.parse(
      "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"result\":{\"tools\":[],\"nextCursor\":null}}",
    ) {
    @json.Json::Object(map) => map
    _ => fail("fixture")
  }
  match mcp_discovery_page("srv", last) {
    Ok((tools, cursor)) => {
      assert_eq(tools.length(), 0)
      assert_eq(cursor, None)
    }
    Err((_, message)) => fail("last page: " + message)
  }
  // A bad tool name, a non-array tools field, a bad cursor and a JSON-RPC error are 502s.
  let bad_tool = match
    @json.parse(
      "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"result\":{\"tools\":[{\"name\":\"bad/name\"}]}}",
    ) {
    @json.Json::Object(map) => map
    _ => fail("fixture")
  }
  match mcp_discovery_page("srv", bad_tool) {
    Ok(_) => fail("a bad tool name must be refused")
    Err((status, message)) => {
      assert_eq(status, 502)
      assert_true(message.contains("invalid tools"))
    }
  }
  let bad_tools = match
    @json.parse(
      "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"result\":{\"tools\":\"nope\"}}",
    ) {
    @json.Json::Object(map) => map
    _ => fail("fixture")
  }
  match mcp_discovery_page("srv", bad_tools) {
    Ok(_) => fail("a non-array tools field must be refused")
    Err((status, message)) => {
      assert_eq(status, 502)
      assert_true(message.contains("non-array tools"))
    }
  }
  let bad_cursor = match
    @json.parse(
      "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"result\":{\"tools\":[],\"nextCursor\":3}}",
    ) {
    @json.Json::Object(map) => map
    _ => fail("fixture")
  }
  match mcp_discovery_page("srv", bad_cursor) {
    Ok(_) => fail("a non-string nextCursor must be refused")
    Err((status, message)) => {
      assert_eq(status, 502)
      assert_true(message.contains("invalid nextCursor"))
    }
  }
  let rpc_error = match
    @json.parse(
      "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"error\":{\"code\":-32603,\"message\":\"tools failed\"}}",
    ) {
    @json.Json::Object(map) => map
    _ => fail("fixture")
  }
  match mcp_discovery_page("srv", rpc_error) {
    Ok(_) => fail("a JSON-RPC error must be refused")
    Err((status, message)) => {
      assert_eq(status, 502)
      assert_true(message.contains("tools failed"))
    }
  }
}
