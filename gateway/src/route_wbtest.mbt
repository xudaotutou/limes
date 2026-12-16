// Gateway route tests: health, model paths, MCP paths, methods, 404s and the error body.
// Whitebox: same package as main.mbt, so the private helpers are visible. `moon test`
// (native) runs them; the release build does not include `*_wbtest.mbt`.

///|
test "route: GET /health is the only health route, query ignored" {
  match classify_route("GET", "/health") {
    Health => ()
    _ => fail("expected the health route")
  }
  match classify_route("GET", "/health?verbose=1") {
    Health => ()
    _ => fail("expected the health route with a query string")
  }
}

///|
test "route: the two model POST paths are forwarded and ledgered" {
  match classify_route("POST", "/v1/chat/completions") {
    ModelPost(path) => @debug.assert_eq(path, "/v1/chat/completions")
    _ => fail("expected /v1/chat/completions to be a model POST")
  }
  match classify_route("POST", "/v1/messages?beta=1") {
    ModelPost(path) => @debug.assert_eq(path, "/v1/messages?beta=1")
    _ => fail("expected /v1/messages to be a model POST")
  }
}

///|
test "route: GET /v1/models is forwarded with its query string" {
  match classify_route("GET", "/v1/models") {
    ModelList(path) => @debug.assert_eq(path, "/v1/models")
    _ => fail("expected /v1/models to be a model list")
  }
  match classify_route("GET", "/v1/models?limit=5") {
    ModelList(path) => @debug.assert_eq(path, "/v1/models?limit=5")
    _ => fail("expected the query string to be kept")
  }
}

///|
test "route: a known path with the wrong method is 405" {
  let cases : Array[(String, String)] = [
    ("POST", "/v1/models"),
    ("GET", "/v1/chat/completions"),
    ("PUT", "/v1/messages"),
    ("DELETE", "/v1/chat/completions"),
    ("POST", "/health"),
    ("DELETE", "/health"),
  ]
  for c in cases {
    match classify_route(c.0, c.1) {
      MethodNotAllowed => ()
      _ => fail("expected 405 for " + c.0 + " " + c.1)
    }
  }
}

///|
test "route: unknown paths are 404 and never forwarded" {
  let methods : Array[String] = ["GET", "POST", "DELETE"]
  let paths : Array[String] = [
    "/", "/v1", "/v1/embeddings", "/v1/chat/completions/extra", "/health/extra",
    "/mcpX/github/tool", "/v2/models",
  ]
  for meth in methods {
    for path in paths {
      match classify_route(meth, path) {
        NoSuchPath => ()
        _ => fail("expected 404 for " + meth + " " + path)
      }
    }
  }
}

///|
test "route: POST /mcp/<server>/<tool> names the server and the tool" {
  match classify_route("POST", "/mcp/github/list_issues") {
    Mcp(server, tool) => {
      @debug.assert_eq(server, "github")
      @debug.assert_eq(tool, "list_issues")
    }
    _ => fail("expected an MCP route")
  }
  match classify_route("POST", "/mcp/my-server.v2/tool_1?x=1") {
    Mcp(server, tool) => {
      @debug.assert_eq(server, "my-server.v2")
      @debug.assert_eq(tool, "tool_1")
    }
    _ => fail("expected an MCP route for a folded catalog name")
  }
}

///|
test "route: an MCP path with a non-POST method is 405" {
  match classify_route("GET", "/mcp/github/list_issues") {
    MethodNotAllowed => ()
    _ => fail("expected 405 for GET on an MCP path")
  }
  match classify_route("DELETE", "/mcp/github/list_issues") {
    MethodNotAllowed => ()
    _ => fail("expected 405 for DELETE on an MCP path")
  }
}

///|
test "route: a malformed MCP path is 404, not a forward" {
  let paths : Array[String] = [
    "/mcp", "/mcp/", "/mcp/github/", "/mcp//tool", "/mcp/github/tool/extra",
  ]
  for path in paths {
    match classify_route("POST", path) {
      BadMcpPath => ()
      _ => fail("expected a malformed MCP path for " + path)
    }
  }
}

///|
test "route: the standard MCP endpoint is a JSON-RPC POST" {
  match classify_route("POST", "/mcp/github") {
    McpJson(server) => @debug.assert_eq(server, "github")
    _ => fail("expected the standard MCP JSON-RPC route")
  }
}

///|
test "error body: one JSON object with an escaped error.message" {
  let msg = "gateway: bad \"thing\"\nhappened"
  let text = json_error(msg)
  match @json.parse(text) {
    @json.Json::Object(m) => {
      @debug.assert_eq(m.length(), 1)
      match m.get("error") {
        Some(@json.Json::Object(e)) => {
          @debug.assert_eq(e.length(), 1)
          @debug.assert_eq(json_str(e, "message").unwrap_or(""), msg)
        }
        _ => fail("expected error to be an object")
      }
    }
    _ => fail("expected a JSON object")
  }
  // The raw newline never reaches the wire; it is a JSON escape.
  @debug.assert_eq(text.contains("\n"), false)
  @debug.assert_eq(text.contains("\\n"), true)
}
