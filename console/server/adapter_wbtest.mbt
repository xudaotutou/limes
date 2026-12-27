///|
/// Adapter tests: pure routing/text/static rules plus real-TCP loopback requests against the
/// MoonBack app. The loopback tests exercise the same code path as the binary: middleware,
/// exact-path routing, authentication, 405/404 shapes, static files and the body limit.

///|
priv struct Resp {
  status : Int32
  headers : Map[String, String]
  body : String
}

///|
fn header_of(resp : Resp, name : String) -> String {
  match resp.headers.get(name) {
    Some(value) => value
    None => ""
  }
}

///|
fn find_crlfcrlf(buf : Array[Byte]) -> Int32? {
  let n = buf.length()
  let mut i = 0
  while i + 3 < n {
    if buf[i].to_int() == 13 &&
      buf[i + 1].to_int() == 10 &&
      buf[i + 2].to_int() == 13 &&
      buf[i + 3].to_int() == 10 {
      return Some(i)
    }
    i += 1
  }
  None
}

///|
fn byte_range_string(buf : Array[Byte], start : Int32, end : Int32) -> String {
  let out : Array[Byte] = []
  let mut i = start
  while i < end {
    out.push(buf[i])
    i += 1
  }
  @utf8.decode_lossy(Bytes::from_array(out))
}

///|
fn parse_status_line(line : String) -> Int32 {
  let parts = line.split(" ").collect()
  if parts.length() < 2 {
    return 0
  }
  let token = parts[1].to_owned()
  let bytes = @utf8.encode(token)
  let mut value : Int32 = 0
  for i in 0..<bytes.length() {
    let b = bytes[i].to_int()
    if b < 48 || b > 57 {
      return 0
    }
    value = value * 10 + (b - 48)
  }
  value
}

///|
fn parse_header_lines(text : String) -> (Int32, Map[String, String]) {
  let lines = text.split("\r\n").collect()
  let status = if lines.length() > 0 {
    parse_status_line(lines[0].to_owned())
  } else {
    0
  }
  let headers : Map[String, String] = Map([])
  for line in lines {
    match line.split_once(":") {
      Some((name, value)) => {
        let key = ascii_lower(name.trim().to_owned())
        headers[key] = value.trim().to_owned()
      }
      None => ()
    }
  }
  (status, headers)
}

///|
async fn request(
  port : UInt16,
  verb : String,
  path : String,
  token : String?,
  content_type : String?,
  body : String?,
  extra_headers : Array[(String, String)],
) -> Resp {
  let head = StringBuilder()
  head.write_string(verb + " " + path + " HTTP/1.1\r\nHost: 127.0.0.1\r\n")
  match token {
    Some(value) => head.write_string("Authorization: Bearer " + value + "\r\n")
    None => ()
  }
  match content_type {
    Some(value) => head.write_string("Content-Type: " + value + "\r\n")
    None => ()
  }
  for pair in extra_headers {
    head.write_string(pair.0 + ": " + pair.1 + "\r\n")
  }
  let body_bytes = match body {
    Some(value) => @utf8.encode(value)
    None => @utf8.encode("")
  }
  match body {
    Some(_) =>
      head.write_string(
        "Content-Length: " + body_bytes.length().to_string() + "\r\n",
      )
    None => ()
  }
  head.write_string("\r\n")
  let client = @socket.Tcp::connect_to_host("127.0.0.1", port~)
  defer client.close()
  client.write(@utf8.encode(head.to_string()))
  match body {
    Some(_) => client.write(body_bytes)
    None => ()
  }
  let buf : Array[Byte] = []
  let mut header_end = -1
  let mut expected_length = -1
  let mut complete = false
  let expect_body = verb != "HEAD"
  while !complete {
    let chunk : Bytes? = client.read() catch { _ => None }
    match chunk {
      None => break
      Some(bytes) => buf.push_iter(bytes.iter())
    }
    if header_end < 0 {
      match find_crlfcrlf(buf) {
        Some(index) => {
          let header_text = byte_range_string(buf, 0, index)
          let (_status, headers) = parse_header_lines(header_text)
          let content_length = match headers.get("content-length") {
            Some(raw) => parse_status_line("HTTP/1.1 " + raw).to_int()
            None => 0
          }
          header_end = index + 4
          expected_length = header_end +
            (if expect_body { content_length } else { 0 })
        }
        None => ()
      }
    }
    if header_end >= 0 && buf.length() >= expected_length {
      complete = true
    }
  }
  if header_end < 0 {
    return { status: 0, headers: Map([]), body: "", }
  }
  let header_text = byte_range_string(buf, 0, header_end - 4)
  let (status, headers) = parse_header_lines(header_text)
  let body_text = if expect_body {
    byte_range_string(buf, header_end, buf.length())
  } else {
    ""
  }
  { status, headers, body: body_text, }
}

///|
async fn request_ok(
  port : UInt16,
  verb : String,
  path : String,
  token : String?,
  content_type : String?,
  body : String?,
) -> Resp {
  match
    @async.with_timeout_opt(15000, () => {
      request(port, verb, path, token, content_type, body, [])
    }) {
    Some(resp) => resp
    None => fail("request timed out: " + verb + " " + path)
  }
}

///|
async fn with_app(
  token : String,
  ui_dist : String,
  f : async (UInt16) -> Unit,
) -> Unit {
  let app = build_app(token, ui_dist)
  let server = @moonback.listen(host="127.0.0.1", port=0)
  let port = server.local_addr().port
  @async.with_task_group(group => {
    let task = group.spawn(() => app.serve(server))
    f(port)
    task.cancel()
  })
  app.close()
}

///|
/// Create a symlink for a test fixture. Windows can deny symlink creation without
/// developer mode or the symlink privilege; callers branch on the result there.
/// On other platforms a failed symlink is a test failure.
#cfg(not(platform="windows"))
async fn test_try_symlink(target : String, path : String) -> Bool {
  @fs.symlink(target=target, path)
  true
}

///|
#cfg(platform="windows")
async fn test_try_symlink(target : String, path : String) -> Bool {
  try {
    @fs.symlink(target=target, path)
    true
  } catch {
    _ => false
  }
}

///|
async fn with_temp_ui(f : async (String, String, Bool) -> Unit) -> Unit {
  let root = @fs.tmpdir(prefix="limes-console-ui")
  let platform = @launcher.host_platform()
  let parent = match @launcher.path_parent(root, platform) {
    Some(value) => value
    None => "."
  }
  let base = @launcher.path_basename(root, platform)
  let sentinel = @launcher.join_path(parent, base + "-sentinel.txt")
  @fs.mkdir(root + "/assets", recursive=true, allow_existing=true)
  @fs.write_text(root + "/index.html", "<!DOCTYPE html><html>hi</html>")
  @fs.write_text(root + "/app.js", "console.log('x')")
  @fs.write_text(root + "/assets/app.css", "body{}")
  @fs.write_text(sentinel, "TOP-SECRET-SENTINEL")
  let leak_created = test_try_symlink(sentinel, root + "/leak.txt")
  f(root, sentinel, leak_created)
  @fs.remove(root, recursive=true, allow_missing=true)
  @fs.remove(sentinel, allow_missing=true)
}

// --- pure helpers -------------------------------------------------------------------------

///|
test "safe_relative_path accepts plain files and the root is index.html" {
  assert_eq(safe_relative_path(""), Ok("index.html"))
  assert_eq(safe_relative_path("/"), Ok("index.html"))
  assert_eq(safe_relative_path("app.js"), Ok("app.js"))
  assert_eq(safe_relative_path("/assets/app.js"), Ok("assets/app.js"))
  assert_eq(safe_relative_path("/a/b/c.css"), Ok("a/b/c.css"))
}

///|
test "safe_relative_path refuses escaping, hidden and empty segments" {
  for
    path in [
      "..", "../Cargo.toml", "/../Cargo.toml", "a/../../b", "a/./b", "/.env", "a//b",
      "a/", "..\\windows", "a\\b", "a\u{0}b",
    ] {
    assert_true(
      safe_relative_path(path) is Err(_),
      msg=path + " must be refused",
    )
  }
  assert_eq(
    safe_relative_path("/../Cargo.toml"),
    Err("rejected: the path contains a dot segment"),
  )
  assert_eq(
    safe_relative_path("/.env"),
    Err("rejected: the path contains a hidden segment"),
  )
  assert_eq(
    safe_relative_path("a//b"),
    Err("rejected: the path has an empty segment"),
  )
}

///|
test "static_content_type covers the build output" {
  assert_eq(static_content_type("index.html"), "text/html; charset=utf-8")
  assert_eq(static_content_type("app.js"), "text/javascript; charset=utf-8")
  assert_eq(static_content_type("app.mjs"), "text/javascript; charset=utf-8")
  assert_eq(static_content_type("style.css"), "text/css; charset=utf-8")
  assert_eq(static_content_type("x.JSON"), "application/json")
  assert_eq(static_content_type("x.map"), "application/json")
  assert_eq(static_content_type("app.wasm"), "application/wasm")
  assert_eq(static_content_type("font.woff2"), "font/woff2")
  assert_eq(static_content_type("noext"), "application/octet-stream")
  assert_eq(static_content_type("x.webp"), "application/octet-stream")
}

///|
test "bearer_token parses only one bearer credential" {
  assert_eq(@core.bearer_token(Some("Bearer s3cret")), Some("s3cret"))
  assert_eq(@core.bearer_token(Some("bearer s3cret")), Some("s3cret"))
  assert_eq(@core.bearer_token(Some("BEARER   s3cret")), Some("s3cret"))
  assert_eq(
    @core.bearer_token(Some("Bearer s3cret-1_2.3")),
    Some("s3cret-1_2.3"),
  )
  assert_eq(@core.bearer_token(None), None)
  assert_eq(@core.bearer_token(Some("s3cret")), None)
  assert_eq(@core.bearer_token(Some("Basic dXNlcjpwYXNz")), None)
  assert_eq(@core.bearer_token(Some("Bearer")), None)
  assert_eq(@core.bearer_token(Some("Bearer a b")), None)
  assert_eq(@core.bearer_token(Some("")), None)
}

///|
test "json_mime_ok follows the axum Json extractor" {
  assert_true(json_mime_ok("application/json"))
  assert_true(json_mime_ok("application/json; charset=utf-8"))
  assert_true(json_mime_ok("APPLICATION/JSON"))
  assert_true(json_mime_ok("application/vnd.api+json"))
  assert_true(!json_mime_ok("text/plain"))
  assert_true(!json_mime_ok("application/jsonx"))
  assert_true(!json_mime_ok(""))
}

///|
test "parse_u64 follows Rust usize parsing" {
  assert_eq(parse_u64("0"), Some(0UL))
  assert_eq(parse_u64("42"), Some(42UL))
  assert_eq(parse_u64("+1"), Some(1UL))
  assert_eq(parse_u64("18446744073709551615"), Some(18446744073709551615UL))
  assert_eq(parse_u64("18446744073709551616"), None)
  assert_eq(parse_u64("-1"), None)
  assert_eq(parse_u64(""), None)
  assert_eq(parse_u64(" 1"), None)
  assert_eq(parse_u64("1.5"), None)
  assert_eq(parse_u64("later"), None)
}

///|
test "percent decoding keeps invalid escapes literal and rejects invalid UTF-8" {
  assert_eq(decode_path_param("..%2f..%2fetc", "id"), Ok("../../etc"))
  assert_eq(decode_path_param("%2e%2e", "id"), Ok(".."))
  assert_eq(decode_path_param("%ZZ", "id"), Ok("%ZZ"))
  assert_eq(decode_path_param("%", "id"), Ok("%"))
  assert_eq(
    decode_path_param("%ff", "id"),
    Err("Invalid URL: Invalid UTF-8 in `id`"),
  )
  assert_eq(decode_path_param("a+b", "id"), Ok("a+b"))
}

///|
test "rust_quote matches the Debug output used in error messages" {
  assert_eq(rust_quote("no"), "\"no\"")
  assert_eq(rust_quote("a\"b"), "\"a\\\"b\"")
  assert_eq(rust_quote("a\\b"), "\"a\\\\b\"")
}

///|
test "match_route mirrors axum exact paths and Allow headers" {
  let health = match_route("/api/health")
  assert_true(health.kind is Health)
  assert_eq(health.allow, "GET,HEAD")
  let sessions = match_route("/api/sessions")
  assert_true(sessions.kind is Sessions)
  assert_eq(sessions.allow, "GET,HEAD,POST")
  let detail = match_route("/api/sessions/demo")
  assert_true(detail.kind is SessionDetail)
  assert_eq(detail.raw_id, "demo")
  assert_eq(detail.allow, "GET,HEAD,DELETE")
  let events = match_route("/api/sessions/demo/events")
  assert_true(events.kind is SessionEvents)
  assert_eq(events.raw_id, "demo")
  assert_eq(events.allow, "GET,HEAD")
  let messages = match_route("/api/sessions/demo/messages")
  assert_true(messages.kind is SessionMessages)
  assert_eq(messages.allow, "POST")
  let stop = match_route("/api/sessions/demo/stop")
  assert_true(stop.kind is SessionStop)
  assert_eq(stop.allow, "POST")
  // Empty id matches only the suffixed routes (matchit behaviour).
  let empty_events = match_route("/api/sessions//events")
  assert_true(empty_events.kind is SessionEvents)
  assert_eq(empty_events.raw_id, "")
  // Trailing slash, extra segments and the bare collection slash fall to the catch-all.
  assert_true(match_route("/api/sessions/").kind is Static)
  assert_true(match_route("/api/sessions/demo/").kind is Static)
  assert_true(match_route("/api/sessions/demo/events/").kind is Static)
  assert_true(match_route("/api/sessions/demo//events").kind is Static)
  assert_true(
    match_route("/api/sessions/../outside/evil/events").kind is Static,
  )
  // The catch-all captures the path without one leading slash.
  assert_eq(match_route("/").raw_tail, "")
  assert_eq(match_route("/api/nope").raw_tail, "api/nope")
  assert_eq(match_route("//etc/passwd").raw_tail, "/etc/passwd")
  assert_eq(match_route("/lychee").raw_tail, "lychee")
}

// --- loopback: health, auth, 404/405 -------------------------------------------------------

///|
async test "health is public and HEAD/405 follow the oracle" {
  with_app("test-token-2f8c1d7a-but-longer", "/nonexistent-ui-dir", port => {
    let health = request_ok(port, "GET", "/api/health", None, None, None)
    assert_eq(health.status, 200)
    assert_eq(header_of(health, "content-type"), "application/json")
    assert_eq(health.body, "{\"ok\":true}")
    // A wrong token is irrelevant: the probe is public.
    let wrong = request_ok(port, "GET", "/api/health", Some("nope"), None, None)
    assert_eq(wrong.status, 200)
    // HEAD carries content-length and no body.
    let head = request_ok(port, "HEAD", "/api/health", None, None, None)
    assert_eq(head.status, 200)
    assert_eq(header_of(head, "content-length"), "11")
    assert_eq(head.body, "")
    // Wrong verb: 405 with Allow and empty body, even without a token.
    let post = request_ok(port, "POST", "/api/health", None, None, None)
    assert_eq(post.status, 405)
    assert_eq(header_of(post, "allow"), "GET,HEAD")
    assert_eq(header_of(post, "content-length"), "0")
    assert_eq(post.body, "")
  })
}

///|
async test "auth runs before 404 and before 405" {
  with_app("test-token-2f8c1d7a-but-longer", "/nonexistent-ui-dir", port => {
    let token = Some("test-token-2f8c1d7a-but-longer")
    for
      path in [
        "/api/sessions", "/api/sessions/demo", "/api/sessions/demo/events", "/api/sessions/demo/events?since=0",
        "/api/unknown",
      ] {
      let response = request_ok(port, "GET", path, None, None, None)
      assert_eq(response.status, 401, msg="GET " + path)
      assert_eq(
        header_of(response, "www-authenticate"),
        "Bearer",
        msg="GET " + path,
      )
      assert_eq(
        header_of(response, "allow"),
        "",
        msg="401 for an allowed GET must not carry Allow",
      )
      assert_eq(
        response.body,
        "{\"error\":\"missing or invalid bearer token\"}",
        msg="GET " + path,
      )
    }
    // A wrong token, including a one-character-short prefix, is refused.
    for bad in ["wrong", "test-token-2f8c1d7a-but-longe", ""] {
      let response = request_ok(
        port,
        "GET",
        "/api/sessions",
        Some(bad),
        None,
        None,
      )
      assert_eq(response.status, 401, msg=bad)
    }
    // Unknown API path: 404 JSON only once authenticated.
    let unknown = request_ok(port, "GET", "/api/nope", token, None, None)
    assert_eq(unknown.status, 404)
    assert_eq(unknown.body, "{\"error\":\"no such endpoint\"}")
    // A path outside /api is public (the shell), including the bare /api.
    let shell = request_ok(port, "GET", "/", None, None, None)
    assert_eq(shell.status, 200)
    let bare_api = request_ok(port, "GET", "/api", None, None, None)
    assert_eq(bare_api.status, 404)
    assert_eq(bare_api.body, "{\"error\":\"no such endpoint\"}")
    let encoded = request_ok(port, "GET", "/api%2fnope", None, None, None)
    assert_eq(encoded.status, 404)
    // /api/health/ is not the public path: it demands a token, then is a JSON 404.
    let health_slash = request_ok(port, "GET", "/api/health/", None, None, None)
    assert_eq(health_slash.status, 401)
    let health_slash_auth = request_ok(
      port,
      "GET",
      "/api/health/",
      token,
      None,
      None,
    )
    assert_eq(health_slash_auth.status, 404)
  })
}

///|
async test "405 carries the route Allow header and an empty body" {
  with_app("test-token-2f8c1d7a-but-longer", "/nonexistent-ui-dir", port => {
    let token = Some("test-token-2f8c1d7a-but-longer")
    // Known routes with a wrong verb.
    for
      (verb, path, allow) in [
        ("PUT", "/api/sessions", "GET,HEAD,POST"),
        ("DELETE", "/api/sessions", "GET,HEAD,POST"),
        ("PATCH", "/api/sessions/demo", "GET,HEAD,DELETE"),
        ("POST", "/api/sessions/demo/events", "GET,HEAD"),
        ("GET", "/api/sessions/demo/messages", "POST"),
        ("DELETE", "/api/sessions/demo/stop", "POST"),
        ("GET", "/api/retention/prune", "POST"),
        ("POST", "/api/retention", "GET,HEAD"),
      ] {
      let response = request_ok(port, verb, path, token, None, None)
      assert_eq(response.status, 405, msg=verb + " " + path)
      assert_eq(header_of(response, "allow"), allow, msg=verb + " " + path)
      assert_eq(response.body, "", msg=verb + " " + path)
    }
    // The catch-all is GET/HEAD only: non-GET shell paths are 405, not 404.
    for path in ["/", "/app.js", "/api/nope", "/api", "/missing.js"] {
      let response = request_ok(port, "POST", path, token, None, None)
      assert_eq(response.status, 405, msg="POST " + path)
      assert_eq(header_of(response, "allow"), "GET,HEAD", msg="POST " + path)
      assert_eq(response.body, "", msg="POST " + path)
    }
    // An unauthenticated wrong-verb API request is 401 and still carries Allow.
    let unauth = request_ok(port, "PUT", "/api/sessions", None, None, None)
    assert_eq(unauth.status, 401)
    assert_eq(header_of(unauth, "allow"), "GET,HEAD,POST")
    assert_eq(header_of(unauth, "www-authenticate"), "Bearer")
    // Exact paths: trailing slashes are not silently normalized.
    let trailing = request_ok(port, "GET", "/api/sessions/", token, None, None)
    assert_eq(trailing.status, 404)
    let trailing_post = request_ok(
      port,
      "POST",
      "/api/sessions/",
      token,
      None,
      None,
    )
    assert_eq(trailing_post.status, 405)
    assert_eq(header_of(trailing_post, "allow"), "GET,HEAD")
  })
}

// --- loopback: static UI -------------------------------------------------------------------

///|
async test "the built UI is served with the assets.rs headers" {
  with_temp_ui((ui, _sentinel, _leak_created) => {
    with_app("test-token-2f8c1d7a-but-longer", ui, port => {
      let index = request_ok(port, "GET", "/", None, None, None)
      assert_eq(index.status, 200)
      assert_eq(header_of(index, "content-type"), "text/html; charset=utf-8")
      assert_eq(header_of(index, "x-content-type-options"), "nosniff")
      assert_eq(header_of(index, "cache-control"), "no-cache")
      assert_true(index.body.contains("<!DOCTYPE html>"))
      let js = request_ok(port, "GET", "/app.js", None, None, None)
      assert_eq(js.status, 200)
      assert_eq(header_of(js, "content-type"), "text/javascript; charset=utf-8")
      assert_eq(js.body, "console.log('x')")
      let css = request_ok(port, "GET", "/assets/app.css", None, None, None)
      assert_eq(css.status, 200)
      assert_eq(header_of(css, "content-type"), "text/css; charset=utf-8")
      let head = request_ok(port, "HEAD", "/app.js", None, None, None)
      assert_eq(head.status, 200)
      assert_eq(header_of(head, "content-length"), "16")
      assert_eq(head.body, "")
      let missing = request_ok(port, "GET", "/missing.js", None, None, None)
      assert_eq(missing.status, 404)
      assert_eq(header_of(missing, "content-type"), "text/plain; charset=utf-8")
      assert_eq(missing.body, "not found: /missing.js\n")
      // A symlink out of the root is refused even though the target exists. When
      // Windows denies the symlink privilege the fixture has no link file, so the
      // same request is a plain not-found 404.
      let leak = request_ok(port, "GET", "/leak.txt", None, None, None)
      assert_eq(leak.status, 404)
      assert_true(!leak.body.contains("TOP-SECRET-SENTINEL"))
      // The shell is public; the API is not.
      let api = request_ok(port, "GET", "/api/sessions", None, None, None)
      assert_eq(api.status, 401)
    })
  })
}

///|
async test "static traversal attempts are refused and never read outside the root" {
  with_temp_ui((ui, _sentinel, _leak_created) => {
    with_app("test-token-2f8c1d7a-but-longer", ui, port => {
      let token = Some("test-token-2f8c1d7a-but-longer")
      for
        (path, expected_status) in [
          ("/../Cargo.toml", 400),
          ("/%2e%2e/Cargo.toml", 400),
          ("/..%2fCargo.toml", 400),
          ("/assets/../../Cargo.toml", 400),
          ("/.env", 400),
          ("//etc/passwd", 404),
          ("/%2e%2e%2f%2e%2e%2fetc%2fpasswd", 400),
          ("/a//b", 400),
          ("/assets/", 400),
          ("/app.js%00", 400),
        ] {
        let response = request_ok(port, "GET", path, token, None, None)
        assert_eq(response.status, expected_status, msg="GET " + path)
        assert_true(!response.body.contains("[package]"), msg="GET " + path)
        assert_true(
          !response.body.contains("TOP-SECRET-SENTINEL"),
          msg="GET " + path,
        )
      }
      let dot = request_ok(port, "GET", "/../Cargo.toml", token, None, None)
      assert_eq(dot.body, "rejected: the path contains a dot segment\n")
      let hidden = request_ok(port, "GET", "/.env", token, None, None)
      assert_eq(hidden.body, "rejected: the path contains a hidden segment\n")
      // Percent-encoded API paths reach the JSON 404 even though auth saw a shell path.
      let encoded_api = request_ok(port, "GET", "/%61pi/nope", None, None, None)
      assert_eq(encoded_api.status, 404)
      assert_eq(encoded_api.body, "{\"error\":\"no such endpoint\"}")
      // Invalid UTF-8 in the catch-all is a plain 400 from the Path extractor.
      let bad_utf8 = request_ok(port, "GET", "/%ff", None, None, None)
      assert_eq(bad_utf8.status, 400)
      assert_eq(bad_utf8.body, "Invalid URL: Invalid UTF-8 in `path`")
    })
  })
}

///|
async test "a missing UI build answers the root with a one-line note" {
  with_app("test-token-2f8c1d7a-but-longer", "/no/such/ui/build", port => {
    let root = request_ok(port, "GET", "/", None, None, None)
    assert_eq(root.status, 200)
    assert_eq(header_of(root, "content-type"), "text/plain; charset=utf-8")
    assert_true(root.body.contains("just ui"))
    assert_eq(root.body.split("\n").collect().length(), 2)
    let asset = request_ok(port, "GET", "/app.js", None, None, None)
    assert_eq(asset.status, 404)
    assert_eq(asset.body, "limes console: no UI build at /no/such/ui/build\n")
    // The API still works without a UI.
    let health = request_ok(port, "GET", "/api/health", None, None, None)
    assert_eq(health.status, 200)
  })
}

// --- loopback: body reading -----------------------------------------------------------------

///|
async test "a body over 64 KiB is refused with 413 and a small one is bounded" {
  with_app("test-token-2f8c1d7a-but-longer", "/no/such/ui/build", port => {
    let token = Some("test-token-2f8c1d7a-but-longer")
    let small = request_ok(
      port,
      "POST",
      "/api/echo",
      token,
      Some("application/json"),
      Some("{\"text\":\"hi\"}"),
    )
    assert_eq(small.status, 200)
    assert_eq(small.body, "{\"bytes\":13}")
    let big = StringBuilder()
    big.write_string("{\"text\":\"")
    for _ in 0..<70000 {
      big.write_string("a")
    }
    big.write_string("\"}")
    let huge = request_ok(
      port,
      "POST",
      "/api/echo",
      token,
      Some("application/json"),
      Some(big.to_string()),
    )
    assert_eq(huge.status, 413)
    assert_eq(
      huge.body,
      "{\"error\":\"request body must be at most 65536 bytes\"}",
    )
    // The connection/app stays usable after the early refusal.
    let after = request_ok(port, "GET", "/api/health", None, None, None)
    assert_eq(after.status, 200)
  })
}
