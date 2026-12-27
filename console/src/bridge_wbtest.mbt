///|
/// P2 local host bridge tests (ADR 0034): helper units (token/limits/host/origin,
/// query/path, picker, skip/secret walk, hashing, state file), in-process loopback
/// `@http.Server` protocol tests with a scripted host picker, and the `start`/`down`
/// bridge lifecycle with injected spawner/probe/kill seams.

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

///|
fn bridge_test_token() -> String {
  "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
}

///|
fn bridge_other_token() -> String {
  "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
}

///|
fn bridge_check(cond : Bool, message : String) -> Unit raise {
  if !cond {
    fail(message)
  }
}

///|
fn bridge_output(
  exit_code : Int32,
  stdout : String,
  stderr~ : String = "",
) -> @launcher.CommandOutput {
  { exit_code, stdout, stderr, }
}

///|
fn bridge_env_get(env : Map[String, String]) -> (String) -> String? {
  fn(name : String) -> String? { env.get(name) }
}

///|
#cfg(not(platform="windows"))
fn bridge_args_after(args : Array[String], flag : String) -> String? {
  for i in 0..<args.length() {
    if args[i] == flag && i + 1 < args.length() {
      return Some(args[i + 1])
    }
  }
  None
}

///|
#cfg(not(platform="windows"))
fn bridge_sh_quote(text : String) -> String {
  "'" + text.replace_all(old="'", new="'\\''") + "'"
}

///|
/// Write an executable picker script that runs `body` under `/bin/sh`.
#cfg(not(platform="windows"))
async fn bridge_write_picker(
  root : String,
  name : String,
  body : String,
) -> String {
  let path = @core.join_path(root, name)
  @fs.write_text(path, "#!/bin/sh\n" + body + "\n") catch {
    error => fail("could not write picker script: " + error.to_string())
  }
  @fs.chmod(path, 0o755) catch {
    _ => ()
  }
  path
}

///|
/// A picker script that returns `snapshot_dir` for purpose=snapshot and `save_dir`
/// for purpose=save; `cancelled` makes it exit non-zero.
#cfg(not(platform="windows"))
async fn bridge_picker_for(
  root : String,
  name : String,
  snapshot_dir : String?,
  save_dir : String?,
  cancelled~ : Bool = false,
) -> String {
  let snap = match snapshot_dir {
    Some(dir) => "printf '%s\\n' " + bridge_sh_quote(dir)
    None => "exit 1"
  }
  let save = match save_dir {
    Some(dir) => "printf '%s\\n' " + bridge_sh_quote(dir)
    None => "exit 1"
  }
  let body = if cancelled {
    "exit 1"
  } else {
    "case \"$LIMES_HOST_BRIDGE_PURPOSE\" in\n  snapshot) " +
    snap +
    " ;;\n  save) " +
    save +
    " ;;\n  *) exit 1 ;;\nesac"
  }
  bridge_write_picker(root, name, body)
}

///|
struct BridgeRawResponse {
  status : Int32
  headers : Map[String, String]
  body : Bytes
}

///|
fn bridge_headers_get(headers : Map[String, String], name : String) -> String? {
  headers.get(name.to_lower())
}

///|
fn bridge_body_text(response : BridgeRawResponse) -> String {
  @utf8.decode_lossy(response.body)
}

///|
fn bridge_body_json(response : BridgeRawResponse) -> @json.Json raise {
  @json.parse(bridge_body_text(response)) catch {
    _ => {
      fail(
        "response body is not JSON (status \{response.status}): " +
        bridge_body_text(response),
      )
      @json.Json::null()
    }
  }
}

///|
fn bridge_json_error(response : BridgeRawResponse) -> String raise {
  match bridge_body_json(response) {
    @json.Json::Object(map) =>
      match map.get("error") {
        Some(@json.Json::String(message)) => message
        _ => ""
      }
    _ => ""
  }
}

///|
#cfg(not(platform="windows"))
fn bridge_json_strings(value : @json.Json, key : String) -> Array[String] {
  match value {
    @json.Json::Object(map) =>
      match map.get(key) {
        Some(@json.Json::Array(items)) => {
          let out : Array[String] = []
          for item in items {
            match item {
              @json.Json::String(text) => out.push(text)
              _ => ()
            }
          }
          out
        }
        _ => []
      }
    _ => []
  }
}

///|
#cfg(not(platform="windows"))
fn bridge_json_bool(value : @json.Json, key : String) -> Bool {
  match value {
    @json.Json::Object(map) =>
      match map.get(key) {
        Some(@json.Json::True) => true
        _ => false
      }
    _ => false
  }
}

///|
#cfg(not(platform="windows"))
fn bridge_json_int(value : @json.Json, key : String) -> Int32? {
  match value {
    @json.Json::Object(map) =>
      match map.get(key) {
        Some(@json.Json::Number(number, ..)) => Some(number.to_int())
        _ => None
      }
    _ => None
  }
}

///|
fn bridge_find_bytes(
  haystack : Array[Byte],
  needle : Array[Byte],
  from : Int32,
) -> Int32? {
  if needle.length() == 0 || haystack.length() < needle.length() {
    return None
  }
  let mut index = from
  while index + needle.length() <= haystack.length() {
    let mut matched = true
    let mut offset = 0
    while offset < needle.length() {
      if haystack[index + offset] != needle[offset] {
        matched = false
        break
      }
      offset = offset + 1
    }
    if matched {
      return Some(index)
    }
    index = index + 1
  }
  None
}

///|
fn bridge_header_end(buf : Array[Byte]) -> Int32? {
  match bridge_find_bytes(buf, [b'\r', b'\n', b'\r', b'\n'], 0) {
    Some(index) => Some(index + 4)
    None => None
  }
}

///|
fn bridge_parse_status(head : String) -> Int32 {
  // "HTTP/1.1 200 OK"
  let parts : Array[String] = []
  for part in head.split(" ") {
    parts.push(part.to_owned())
  }
  if parts.length() < 2 {
    return 0
  }
  let mut status = 0
  for char in parts[1] {
    if char >= '0' && char <= '9' {
      status = status * 10 + (char.to_int() - 48)
    }
  }
  status
}

///|
fn bridge_response_ready(buf : Array[Byte]) -> Bool {
  match bridge_header_end(buf) {
    None => false
    Some(head_end) => {
      let head = @utf8.decode_lossy(Bytes::from_array(buf[:head_end]))
      let status = bridge_parse_status(head)
      if status == 204 || status == 304 {
        return true
      }
      let mut content_length = 0
      for line in head.split("\r\n") {
        let item = line.to_owned()
        match item.split_once(":") {
          Some((name, value)) =>
            if name.trim().to_owned().to_lower() == "content-length" {
              let text = value.trim()
              let mut parsed = 0
              for char in text {
                if char >= '0' && char <= '9' {
                  parsed = parsed * 10 + (char.to_int() - 48)
                }
              }
              content_length = parsed
            }
          None => ()
        }
      }
      buf.length() >= head_end + content_length
    }
  }
}

///|
fn bridge_parse_response(buf : Array[Byte]) -> BridgeRawResponse {
  let head_end = match bridge_header_end(buf) {
    Some(index) => index
    None => buf.length()
  }
  let head = @utf8.decode_lossy(Bytes::from_array(buf[:head_end]))
  let lines : Array[String] = []
  for line in head.split("\r\n") {
    lines.push(line.to_owned())
  }
  let status = if lines.length() > 0 {
    bridge_parse_status(lines[0])
  } else {
    0
  }
  let headers : Map[String, String] = Map([])
  let mut index = 1
  while index < lines.length() {
    match lines[index].split_once(":") {
      Some((name, value)) =>
        headers.set(name.trim().to_owned().to_lower(), value.trim().to_owned())
      None => ()
    }
    index = index + 1
  }
  let body_bytes : Array[Byte] = []
  let mut body_index = head_end
  while body_index < buf.length() {
    body_bytes.push(buf[body_index])
    body_index = body_index + 1
  }
  { status, headers, body: Bytes::from_array(body_bytes), }
}

///|
/// One raw HTTP/1.1 request against `port`. `host` absent = the bridge's real Host;
/// `host=Some("")` omits Host entirely; `token` adds `Authorization: Bearer`; `origin`
/// adds `Origin`; `content_type` adds `Content-Type`; `body` is sent with
/// `Content-Length`.
async fn bridge_http_call(
  port : Int32,
  meth : String,
  target : String,
  token~ : String? = None,
  origin~ : String? = None,
  host~ : String? = None,
  content_type~ : String? = None,
  body~ : Bytes = b"",
  raw_headers~ : Array[(String, String)] = [],
) -> BridgeRawResponse {
  let request = StringBuilder()
  request.write_string("\{meth} \{target} HTTP/1.1\r\n")
  match host {
    None => request.write_string("Host: 127.0.0.1:\{port}\r\n")
    Some(value) =>
      if value.length() > 0 {
        request.write_string("Host: \{value}\r\n")
      }
  }
  match token {
    Some(value) => request.write_string("Authorization: Bearer \{value}\r\n")
    None => ()
  }
  match origin {
    Some(value) => request.write_string("Origin: \{value}\r\n")
    None => ()
  }
  match content_type {
    Some(value) => request.write_string("Content-Type: \{value}\r\n")
    None => ()
  }
  for pair in raw_headers {
    request.write_string("\{pair.0}: \{pair.1}\r\n")
  }
  if body.length() > 0 || !(meth == "GET" || meth == "OPTIONS") {
    request.write_string("Content-Length: \{body.length()}\r\n")
  }
  request.write_string("\r\n")
  let head_bytes = @utf8.encode(request.to_string())
  let payload : Array[Byte] = []
  for byte in head_bytes {
    payload.push(byte)
  }
  for byte in body {
    payload.push(byte)
  }
  let tcp = @socket.Tcp::connect(@socket.Addr::parse("127.0.0.1:\{port}"))
  tcp.write(Bytes::from_array(payload))
  let received : Array[Byte] = []
  let mut done = false
  while !done {
    let chunk : Bytes? = tcp.read() catch { _ => None }
    match chunk {
      None => done = true
      Some(chunk) => {
        for byte in chunk {
          received.push(byte)
        }
        if bridge_response_ready(received) {
          done = true
        }
      }
    }
  }
  tcp.close()
  bridge_parse_response(received)
}

///|
async fn bridge_sleep_ms(ms : Int32) -> Unit {
  @async.sleep(ms)
}

///|
/// Start an in-process bridge on an ephemeral loopback port and run `body(app, port)`.
async fn with_bridge_server(
  picker : String?,
  limits : BridgeLimits,
  body : async (BridgeApp, Int32) -> Unit,
) -> Unit {
  with_bridge_server_runner(picker, limits, run_program_default, body)
}

///|
async fn with_bridge_server_runner(
  picker : String?,
  limits : BridgeLimits,
  picker_runner : PickerRunner,
  body : async (BridgeApp, Int32) -> Unit,
) -> Unit {
  @async.with_task_group(async fn(group) {
    let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
    let actual = server.local_addr().to_string()
    let port = match @core.ListenAddr::parse(actual) {
      Ok(addr) => addr.port.to_int()
      Err(_) => 0
    }
    let app : BridgeApp = {
      token: bridge_test_token(),
      origins: default_bridge_origins(port),
      port,
      limits,
      picker,
      picker_runner,
      picker_busy: false,
      grants: [],
    }
    group.spawn_bg(async fn() {
      server.run_forever(async fn(
        req : @http.RequestHeader,
        conn : @http.ServerConnection,
      ) {
        handle_bridge_request(app, req, conn)
      })
    })
    bridge_sleep_ms(15)
    body(app, port)
    group.return_immediately()
  })
}

///|
/// A `ProgramRunner` fake for the bridge stop helpers: records `kill ...` calls and
/// reports the process as gone (`kill -0` exits 1) after the SIGTERM.
#cfg(not(platform="windows"))
fn bridge_fake_kill_runner(calls : Array[String]) -> ProgramRunner {
  async fn(
    program : String,
    args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    let line = program + " " + args.join(" ")
    calls.push(line)
    if program == "kill" && args.length() == 2 && args[0] == "-TERM" {
      Ok(bridge_output(0, ""))
    } else if program == "kill" && args.length() == 2 && args[0] == "-0" {
      Ok(bridge_output(1, ""))
    } else {
      Err("unexpected command in bridge stop: " + line)
    }
  }
}

///|
fn bridge_kill_calls(calls : Array[String], prefix : String) -> Bool {
  for call in calls {
    if call.contains(prefix) {
      return true
    }
  }
  false
}

///|
/// A `ProgramRunner` fake for a bridge that ignores SIGTERM and exits only after SIGKILL:
/// `kill -0` reports alive until `kill -KILL` has been sent, then gone.
fn bridge_stubborn_kill_runner(calls : Array[String]) -> ProgramRunner {
  let mut killed = false
  async fn(
    program : String,
    args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    let line = program + " " + args.join(" ")
    calls.push(line)
    if program == "kill" && args.length() == 2 {
      if args[0] == "-TERM" {
        Ok(bridge_output(0, ""))
      } else if args[0] == "-KILL" {
        killed = true
        Ok(bridge_output(0, ""))
      } else if args[0] == "-0" {
        Ok(bridge_output(if killed { 1 } else { 0 }, ""))
      } else {
        Err("unexpected signal in bridge stop: " + line)
      }
    } else {
      Err("unexpected command in bridge stop: " + line)
    }
  }
}

///|
/// A `ProgramRunner` fake for a bridge that survives both SIGTERM and SIGKILL: `kill -0`
/// always reports it alive.
fn bridge_immortal_kill_runner(calls : Array[String]) -> ProgramRunner {
  async fn(
    program : String,
    args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    let line = program + " " + args.join(" ")
    calls.push(line)
    if program == "kill" && args.length() == 2 {
      if args[0] == "-0" {
        Ok(bridge_output(0, ""))
      } else if args[0] == "-TERM" || args[0] == "-KILL" {
        Ok(bridge_output(0, ""))
      } else {
        Err("unexpected signal in bridge stop: " + line)
      }
    } else {
      Err("unexpected command in bridge stop: " + line)
    }
  }
}

// ---------------------------------------------------------------------------
// Pure helper tests
// ---------------------------------------------------------------------------

///|
test "bridge: token, limits, host header and origin validation" {
  bridge_check(is_bridge_token_valid(bridge_test_token()), "64 hex is valid")
  bridge_check(
    !is_bridge_token_valid(
      "0123456789ABCDEF0123456789abcdef0123456789abcdef0123456789abcdef",
    ),
    "upper-case hex is invalid",
  )
  bridge_check(!is_bridge_token_valid("abc"), "short token is invalid")
  bridge_check(
    !is_bridge_token_valid(bridge_test_token() + "0"),
    "long token is invalid",
  )
  bridge_check(
    !is_bridge_token_valid(
      "g123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef0",
    ),
    "non-hex token is invalid",
  )
  let defaults = match parse_bridge_limits(bridge_env_get(Map([]))) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      default_bridge_limits()
    }
  }
  @debug.assert_eq(defaults.max_files, 200)
  @debug.assert_eq(defaults.max_bytes, 134217728)
  @debug.assert_eq(defaults.max_file_bytes, 33554432)
  let custom = match
    parse_bridge_limits(
      bridge_env_get(
        env_map([
          ("LIMES_HOST_BRIDGE_MAX_FILES", "5"),
          ("LIMES_HOST_BRIDGE_MAX_BYTES", "1000"),
          ("LIMES_HOST_BRIDGE_MAX_FILE_BYTES", "100"),
        ]),
      ),
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      default_bridge_limits()
    }
  }
  @debug.assert_eq(custom.max_files, 5)
  @debug.assert_eq(custom.max_bytes, 1000)
  @debug.assert_eq(custom.max_file_bytes, 100)
  for bad in ["0", "-1", "abc", "1.5", "99999999999"] {
    match
      parse_bridge_limits(
        bridge_env_get(env_map([("LIMES_HOST_BRIDGE_MAX_FILES", bad)])),
      ) {
      Err(error) =>
        bridge_check(
          error.contains("LIMES_HOST_BRIDGE_MAX_FILES"),
          "limit error names the variable: " + error,
        )
      Ok(_) => fail("invalid limit must be rejected: " + bad)
    }
  }
  // Host header: loopback names with the real port (or no port); anything else is refused.
  bridge_check(host_header_allowed(Some("127.0.0.1:4242"), 4242), "IPv4 host")
  bridge_check(host_header_allowed(Some("localhost:4242"), 4242), "localhost")
  bridge_check(
    host_header_allowed(Some("LOCALHOST:4242"), 4242),
    "case-insensitive",
  )
  bridge_check(host_header_allowed(Some("[::1]:4242"), 4242), "IPv6 host")
  bridge_check(host_header_allowed(Some("127.0.0.1"), 4242), "port optional")
  bridge_check(host_header_allowed(Some("localhost"), 4242), "port optional")
  bridge_check(host_header_allowed(Some("[::1]"), 4242), "port optional")
  bridge_check(!host_header_allowed(None, 4242), "missing Host")
  bridge_check(!host_header_allowed(Some(""), 4242), "empty Host")
  bridge_check(
    !host_header_allowed(Some("evil.example:4242"), 4242),
    "foreign host",
  )
  bridge_check(
    !host_header_allowed(Some("127.0.0.1.evil.example:4242"), 4242),
    "prefix spoof",
  )
  bridge_check(!host_header_allowed(Some("127.0.0.1:9999"), 4242), "wrong port")
  bridge_check(
    !host_header_allowed(Some("localhost:4242.evil"), 4242),
    "bad port",
  )
  bridge_check(
    !host_header_allowed(Some("[::1]:4242"), 4243),
    "IPv6 wrong port",
  )
  // Origins.
  let origins = match
    parse_origin_list(
      "http://127.0.0.1:18991/, http://localhost:18991,http://127.0.0.1:18991",
    ) {
    Ok(value) => value
    Err(error) => {
      fail(error)
      []
    }
  }
  @debug.assert_eq(origins, ["http://127.0.0.1:18991", "http://localhost:18991"])
  for
    bad in [
      "http://127.0.0.1:1/path", "https://", "http://host?q=1", "ws://host:1", "http://user@host:1",
      "", "http://host:1,,http://host:2",
    ] {
    match parse_origin_list(bad) {
      Err(_) => ()
      Ok(_) => fail("invalid origin list must be rejected: " + bad)
    }
  }
  bridge_check(
    default_bridge_origins(8080).contains("http://127.0.0.1:8080") &&
    default_bridge_origins(8080).contains("http://localhost:8080"),
    "default origins cover both loopback names",
  )
}

///|
test "bridge: query decoding and relative path validation" {
  @debug.assert_eq(
    query_param("/grants/x/files?path=docs%2Fmy%20file.txt", "path"),
    Ok(Some("docs/my file.txt")),
  )
  @debug.assert_eq(
    query_param("/grants/x/files?path=a+b%2Bc.txt", "path"),
    Ok(Some("a b+c.txt")),
  )
  @debug.assert_eq(
    query_param("/grants/x/files?confirm=1&path=out.txt", "path"),
    Ok(Some("out.txt")),
  )
  @debug.assert_eq(query_param("/grants/x/files", "path"), Ok(None))
  match query_param("/grants/x/files?path=%ZZ", "path") {
    Err(_) => ()
    _ => fail("invalid percent-encoding must be rejected")
  }
  for good in ["a.txt", "docs/note.txt", "docs/with space.txt", "a..b", ".env"] {
    @debug.assert_eq(validate_relative_path(good), Ok(good))
  }
  for
    bad in [
      "", "/abs", "../up", "a/../b", "a/./b", "a//b", "a/", "a\\b", "a/\u{0}b",
    ] {
    match validate_relative_path(bad) {
      Err(_) => ()
      Ok(_) => fail("invalid relative path must be rejected: " + bad)
    }
  }
  @debug.assert_eq(validate_relative_path("a/b/../c") is Err(_), true)
}

///|
test "bridge: secret and skip rules, folder names and header filenames" {
  for
    name in [
      ".env", ".env.local", ".envrc", ".ENV", "id_rsa", "id_rsa.pub", "ID_ED25519",
      "id_ecdsa", "id_dsa", "cert.pem", "CERT.PEM", "server.key", "store.p12", "cert.pfx",
      "credentials", "credentials.json", ".netrc", ".npmrc", ".git-credentials",
      ".pgpass", ".htpasswd", "secrets.json", "secrets.yaml",
    ] {
    bridge_check(
      is_secret_file_name(name),
      "must be treated as a secret file: " + name,
    )
  }
  for
    name in [
      "README.md", "notes.txt", "env.txt", "secret.txt", "mycredentials.txt", "myssh",
    ] {
    bridge_check(
      !is_secret_file_name(name),
      "must not be treated as a secret file: " + name,
    )
  }
  @debug.assert_eq(
    skipped_dir_reason(".git"),
    Some("skipped VCS/build directory"),
  )
  @debug.assert_eq(
    skipped_dir_reason(".hg"),
    Some("skipped VCS/build directory"),
  )
  @debug.assert_eq(
    skipped_dir_reason(".svn"),
    Some("skipped VCS/build directory"),
  )
  @debug.assert_eq(
    skipped_dir_reason(".jj"),
    Some("skipped VCS/build directory"),
  )
  for
    name in [
      "node_modules", "target", "_build", ".mooncakes", "__pycache__", ".venv", "venv",
      "dist",
    ] {
    @debug.assert_eq(skipped_dir_reason(name), Some("skipped build directory"))
  }
  for name in [".ssh", ".aws", ".gnupg", ".kube", ".SSH"] {
    @debug.assert_eq(
      skipped_dir_reason(name),
      Some("secret pattern (never snapshotted)"),
    )
  }
  @debug.assert_eq(skipped_dir_reason("src"), None)
  @debug.assert_eq(skipped_dir_reason(".GIT"), None)
  @debug.assert_eq(bridge_folder_name("/"), "folder")
  @debug.assert_eq(bridge_folder_name("/tmp/my-folder/"), "my-folder")
  @debug.assert_eq(bridge_folder_name("/tmp/a/b"), "b")
  @debug.assert_eq(sanitize_header_filename("a\"b\\c.txt"), "a_b_c.txt")
  @debug.assert_eq(sanitize_header_filename("line\nbreak"), "line_break")
}

///|
async test "bridge: picker output, purpose env and auto-detect fallbacks" {
  // Custom picker: first stdout line, trimmed; env carries purpose and no token.
  @env.set_env_var("LIMES_HOST_BRIDGE_TOKEN", "secret-bridge-token-value")
  @env.set_env_var("LIMES_HOST_BRIDGE_PURPOSE", "stale-purpose")
  let calls : Array[String] = []
  let envs : Array[Map[String, String]] = []
  let runner : PickerRunner = async fn(
    program : String,
    args : Array[String],
    env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    calls.push(program + " " + args.join(" "))
    envs.push(env)
    Ok(bridge_output(0, "  /tmp/chosen folder  \nsecond line\n"))
  }
  match pick_folder_with(runner, Some("my-picker --flag"), "snapshot") {
    PickerChosen(value) => @debug.assert_eq(value, "/tmp/chosen folder")
    _ => fail("custom picker output must be chosen")
  }
  @debug.assert_eq(calls[0], "/bin/sh -c my-picker --flag")
  @debug.assert_eq(envs[0].get("LIMES_HOST_BRIDGE_PURPOSE"), Some("snapshot"))
  @debug.assert_eq(envs[0].get("LIMES_HOST_BRIDGE_TOKEN"), None)
  @env.unset_env_var("LIMES_HOST_BRIDGE_TOKEN")
  @env.unset_env_var("LIMES_HOST_BRIDGE_PURPOSE")
  // Cancellation: non-zero exit or empty output (no trailing newline required).
  let cancel_runner : PickerRunner = async fn(
    _program : String,
    _args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    Ok(bridge_output(1, "/tmp/ignored\n"))
  }
  match pick_folder_with(cancel_runner, Some("picker"), "save") {
    PickerCancelled => ()
    _ => fail("non-zero picker exit must be cancelled")
  }
  let empty_runner : PickerRunner = async fn(
    _program : String,
    _args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    Ok(bridge_output(0, "\n  \n"))
  }
  match pick_folder_with(empty_runner, Some("picker"), "save") {
    PickerCancelled => ()
    _ => fail("empty picker output must be cancelled")
  }
  let failed_runner : PickerRunner = async fn(
    _program : String,
    _args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    Err("could not spawn")
  }
  match pick_folder_with(failed_runner, Some("picker"), "save") {
    PickerFailed => ()
    _ => fail("a picker that cannot run must be PickerFailed")
  }
  // Auto-detect: zenity missing -> kdialog; zenity cancelled -> no kdialog; both
  // missing -> PickerMissing; zenity timeout -> PickerFailed.
  let auto_calls : Array[String] = []
  let auto_fallback : PickerRunner = async fn(
    program : String,
    _args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    auto_calls.push(program)
    if program == "zenity" {
      Err("No such file or directory")
    } else {
      Ok(bridge_output(0, "/tmp/from-kdialog\n"))
    }
  }
  match pick_folder_with(auto_fallback, None, "snapshot") {
    PickerChosen(value) => @debug.assert_eq(value, "/tmp/from-kdialog")
    _ => fail("missing zenity should fall back to kdialog")
  }
  @debug.assert_eq(auto_calls, ["zenity", "kdialog"])
  let auto_cancel_calls : Array[String] = []
  let auto_cancel : PickerRunner = async fn(
    program : String,
    _args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    auto_cancel_calls.push(program)
    Ok(bridge_output(1, ""))
  }
  match pick_folder_with(auto_cancel, None, "snapshot") {
    PickerCancelled => ()
    _ => fail("zenity cancellation must not fall back")
  }
  @debug.assert_eq(auto_cancel_calls, ["zenity"])
  let missing_runner : PickerRunner = async fn(
    _program : String,
    _args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    Err("No such file or directory")
  }
  match pick_folder_with(missing_runner, None, "snapshot") {
    PickerMissing => ()
    _ => fail("no zenity and no kdialog must be PickerMissing")
  }
  let timeout_runner : PickerRunner = async fn(
    _program : String,
    _args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    Err("command timed out after 600000ms")
  }
  match pick_folder_with(timeout_runner, None, "snapshot") {
    PickerFailed => ()
    _ => fail("a timed-out auto picker must be PickerFailed")
  }
}

///|
/// POSIX-only: creating symlinks needs a privilege Windows test hosts do not hold, and
/// mkfifo has no Windows equivalent in the Git-for-Windows environment used by the suite.
#cfg(not(platform="windows"))
async test "bridge: deterministic walk sorts byte-wise, hashes, skips and never follows symlinks" {
  let root = @fs.tmpdir(prefix="limes-bridge-walk-")
  let outside = @fs.tmpdir(prefix="limes-bridge-outside-")
  let write = async fn(rel : String, content : String) -> Unit {
    let path = @core.join_path(root, rel)
    let parent = match path.rev_split_once("/") {
      Some((dir, _)) => dir.to_owned()
      None => root
    }
    @fs.mkdir(parent, recursive=true, allow_existing=true) catch {
      _ => ()
    }
    @fs.write_text(path, content) catch {
      _ => ()
    }
  }
  write("README.md", "hello")
  write("binary.bin", "abc")
  write("data/empty.txt", "")
  write("docs/note.txt", "note")
  write("docs/with space.txt", "space")
  write("sub/deep/file.txt", "deep")
  write(".env", "SECRET=1")
  write(".env.local", "SECRET=2")
  write(".git/config", "git")
  write(".hg/x", "hg")
  write(".svn/x", "svn")
  write(".jj/x", "jj")
  write("node_modules/pkg/index.js", "nm")
  write("target/out", "target")
  write("_build/x", "build")
  write(".mooncakes/x", "mooncakes")
  write("__pycache__/x.pyc", "pyc")
  write(".venv/x", "venv")
  write("venv/x", "venv2")
  write("dist/x", "dist")
  write(".ssh/id_rsa", "key")
  write(".aws/credentials", "creds")
  write(".gnupg/secring", "gpg")
  write(".kube/config", "kube")
  write("credentials.json", "{}")
  write("id_rsa.pub", "pub")
  write("cert.PEM", "pem")
  write("a.key", "key")
  write("secrets.json", "{}")
  write(".netrc", "netrc")
  write("empty-dir/.keep", "") // keep the dir present; .keep is a normal file
  @fs.mkdir(
    @core.join_path(root, "truly-empty"),
    recursive=true,
    allow_existing=true,
  ) catch {
    _ => ()
  }
  @fs.write_text(@core.join_path(outside, "secret.txt"), "outside")
  @fs.symlink(
    target=@core.join_path(outside, "secret.txt"),
    @core.join_path(root, "link.txt"),
  ) catch {
    _ => ()
  }
  @fs.symlink(target=outside, @core.join_path(root, "linkdir")) catch {
    _ => ()
  }
  // A FIFO is a non-regular file and must be skipped, not opened.
  let fifo = @core.join_path(root, "pipe.fifo")
  match
    @launcher.run_program(
      "mkfifo",
      [fifo],
      @launcher.filtered_env(),
      None,
      Some(5000),
    ) {
    Ok(output) => ignore(output)
    Err(_) => ()
  }
  let limits = default_bridge_limits()
  let walk = match walk_snapshot(root, limits) {
    Ok(value) => value
    Err(_) => {
      fail("walk_snapshot failed")
      { files: [], bytes: 0, skipped: [], truncated: false, }
    }
  }
  let paths = walk.files.map(fn(file) { file.path })
  // Byte-wise UTF-8 order, NOT MoonBit's length-first String::compare.
  @debug.assert_eq(paths, [
    "README.md", "binary.bin", "data/empty.txt", "docs/note.txt", "docs/with space.txt",
    "empty-dir/.keep", "sub/deep/file.txt",
  ])
  @debug.assert_eq(walk.files.length(), 7)
  @debug.assert_eq(walk.bytes, 5 + 3 + 0 + 4 + 5 + 0 + 4)
  let readme = walk.files[0]
  @debug.assert_eq(
    readme.sha256,
    "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824",
  )
  @debug.assert_eq(readme.size, 5)
  let empty = walk.files[2]
  @debug.assert_eq(
    empty.sha256,
    "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
  )
  @debug.assert_eq(walk.truncated, false)
  let skipped_by_path : Map[String, SkippedEntry] = Map([])
  for entry in walk.skipped {
    skipped_by_path.set(entry.path, entry)
  }
  @debug.assert_eq(
    skipped_by_path.get(".git").map(fn(e) { e.reason }),
    Some("skipped VCS/build directory"),
  )
  @debug.assert_eq(
    skipped_by_path.get(".git").map(fn(e) { e.kind }),
    Some("dir"),
  )
  @debug.assert_eq(
    skipped_by_path.get("node_modules").map(fn(e) { e.reason }),
    Some("skipped build directory"),
  )
  @debug.assert_eq(
    skipped_by_path.get(".env").map(fn(e) { e.reason }),
    Some("secret pattern (never snapshotted)"),
  )
  @debug.assert_eq(
    skipped_by_path.get(".ssh").map(fn(e) { e.reason }),
    Some("secret pattern (never snapshotted)"),
  )
  @debug.assert_eq(
    skipped_by_path.get("link.txt").map(fn(e) { e.reason }),
    Some("symlink"),
  )
  @debug.assert_eq(
    skipped_by_path.get("linkdir").map(fn(e) { e.reason }),
    Some("symlink"),
  )
  @debug.assert_eq(
    skipped_by_path.get("pipe.fifo").map(fn(e) { e.reason }),
    Some("not a regular file"),
  )
  // Secret files are skipped (listed, never in the manifest); children of skipped
  // directories and symlink targets never appear at all.
  for hidden in ["id_rsa.pub", "cert.PEM", ".env.local", "a.key"] {
    bridge_check(
      skipped_by_path.contains(hidden) && !paths.contains(hidden),
      "secret file is skipped, not snapshotted: " + hidden,
    )
  }
  for
    hidden in [
      ".git/config", "node_modules/pkg/index.js", "link.txt/secret.txt", "linkdir/secret.txt",
    ] {
    bridge_check(
      !skipped_by_path.contains(hidden) && !paths.contains(hidden),
      "must not list " + hidden,
    )
  }
  // Limits: each fails the whole walk with the attempted totals.
  let limit_root = @fs.tmpdir(prefix="limes-bridge-limit-")
  @fs.write_text(@core.join_path(limit_root, "a.txt"), "12345")
  @fs.write_text(@core.join_path(limit_root, "b.txt"), "12345")
  @fs.write_text(@core.join_path(limit_root, "c.txt"), "12345")
  match
    walk_snapshot(limit_root, {
      max_files: 2,
      max_bytes: 1000,
      max_file_bytes: 1000,
    }) {
    Err(WalkTooLarge(files, bytes)) => {
      @debug.assert_eq(files, 3)
      @debug.assert_eq(bytes, 15)
    }
    _ => fail("too many files must fail the walk")
  }
  match
    walk_snapshot(limit_root, {
      max_files: 10,
      max_bytes: 10,
      max_file_bytes: 1000,
    }) {
    Err(WalkTooLarge(files, bytes)) => {
      @debug.assert_eq(files, 3)
      @debug.assert_eq(bytes, 15)
    }
    _ => fail("too many bytes must fail the walk")
  }
  match
    walk_snapshot(limit_root, {
      max_files: 10,
      max_bytes: 1000,
      max_file_bytes: 4,
    }) {
    Err(WalkTooLarge(files, bytes)) => {
      @debug.assert_eq(files, 1)
      @debug.assert_eq(bytes, 5)
    }
    _ => fail("a too-large file must fail the walk")
  }
  // An empty folder is allowed and yields an empty manifest.
  let empty_root = @fs.tmpdir(prefix="limes-bridge-empty-")
  match walk_snapshot(empty_root, default_bridge_limits()) {
    Ok(value) => {
      @debug.assert_eq(value.files.length(), 0)
      @debug.assert_eq(value.bytes, 0)
      @debug.assert_eq(value.skipped.length(), 0)
    }
    Err(_) => fail("an empty folder must walk")
  }
  // Skipped entries are capped at 200, sorted byte-wise, with a `truncated` last reason.
  let many_root = @fs.tmpdir(prefix="limes-bridge-many-")
  let mut i = 0
  while i < 205 {
    @fs.write_text(@core.join_path(many_root, ".env-" + i.to_string()), "x") catch {
      _ => ()
    }
    i = i + 1
  }
  match walk_snapshot(many_root, default_bridge_limits()) {
    Ok(value) => {
      @debug.assert_eq(value.files.length(), 0)
      @debug.assert_eq(value.skipped.length(), 200)
      @debug.assert_eq(value.truncated, true)
      @debug.assert_eq(value.skipped[199].reason, "truncated")
      bridge_check(
        value.skipped[0].path == ".env-0",
        "skipped list is byte-sorted: " + value.skipped[0].path,
      )
    }
    Err(_) => fail("many skipped files must still walk")
  }
  @fs.remove(root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
  @fs.remove(outside, recursive=true, allow_missing=true) catch {
    _ => ()
  }
  @fs.remove(limit_root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
  @fs.remove(empty_root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
  @fs.remove(many_root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
}

///|
test "bridge: grant table evicts oldest at 64 and baselines pick the newest snapshot root" {
  let app : BridgeApp = {
    token: bridge_test_token(),
    origins: [],
    port: 18991,
    limits: default_bridge_limits(),
    picker: None,
    picker_runner: run_program_default,
    picker_busy: false,
    grants: [],
  }
  let ids : Array[String] = []
  let mut index = 0
  while index < 65 {
    let id = "id-\{index}"
    ids.push(id)
    add_grant(app, id, BridgeGrant::Save({ id, name: "dest", root: "/dest", }))
    index = index + 1
  }
  @debug.assert_eq(app.grants.length(), 64)
  bridge_check(find_grant(app, "id-0") is None, "oldest grant evicted")
  bridge_check(find_grant(app, "id-1") is Some(_), "second-oldest survives")
  bridge_check(find_grant(app, "id-64") is Some(_), "newest survives")
  // Newest snapshot root for a path wins; other roots and paths have no baseline.
  let older : SnapshotGrantData = {
    id: "snap-old",
    name: "dest",
    root: "/dest",
    files: [
      { path: "a.txt", size: 3, sha256: "old-sha", },
      { path: "b.txt", size: 4, sha256: "b-sha", },
    ],
    summary: { files: 2, bytes: 7, skipped: [], truncated: false, },
  }
  let newer : SnapshotGrantData = {
    id: "snap-new",
    name: "dest",
    root: "/dest",
    files: [{ path: "a.txt", size: 5, sha256: "new-sha", }],
    summary: { files: 1, bytes: 5, skipped: [], truncated: false, },
  }
  add_grant(app, "snap-old", BridgeGrant::Snapshot(older))
  add_grant(app, "snap-new", BridgeGrant::Snapshot(newer))
  @debug.assert_eq(
    latest_baseline(app, "/dest", "a.txt").map(fn(f) { f.sha256 }),
    Some("new-sha"),
  )
  @debug.assert_eq(
    latest_baseline(app, "/dest", "b.txt").map(fn(f) { f.sha256 }),
    Some("b-sha"),
  )
  @debug.assert_eq(latest_baseline(app, "/other", "a.txt"), None)
  @debug.assert_eq(latest_baseline(app, "/dest", "missing.txt"), None)
}

///|
/// Assert the bridge state file has POSIX mode 0600. Windows has no POSIX permission bits,
/// so only the portable atomic/token-free/parsing assertions run there.
#cfg(not(platform="windows"))
async fn assert_bridge_state_mode_0600(path : String) -> Unit raise {
  match
    @launcher.run_program(
      "stat",
      ["-c", "%a", path],
      @launcher.filtered_env(),
      None,
      Some(5000),
    ) {
    Ok(output) => @debug.assert_eq(output.stdout.trim(), "600")
    Err(error) => fail("stat failed for " + path + ": " + error)
  }
}

///|
#cfg(platform="windows")
fn assert_bridge_state_mode_0600(_path : String) -> Unit {
  ()
}

///|
async test "bridge: state file is atomic, 0600, token-free and parses strictly" {
  let root = @fs.tmpdir(prefix="limes-bridge-state-")
  let path = @core.join_path(root, "host-bridge.json")
  let state : BridgeState = {
    pid: 4242,
    url: "http://127.0.0.1:34567",
    origins: ["http://127.0.0.1:18991", "http://localhost:18991"],
    started_at: 1797916605L,
  }
  match write_bridge_state(path, state) {
    Ok(_) => ()
    Err(error) => fail("state write failed: " + error)
  }
  let loaded = match read_bridge_state(path) {
    Ok(Some(value)) => value
    Ok(None) => {
      fail("state file missing after write")
      state
    }
    Err(error) => {
      fail("state read failed: " + error)
      state
    }
  }
  @debug.assert_eq(loaded.pid, 4242)
  @debug.assert_eq(loaded.url, "http://127.0.0.1:34567")
  @debug.assert_eq(loaded.origins, [
    "http://127.0.0.1:18991", "http://localhost:18991",
  ])
  @debug.assert_eq(loaded.started_at, 1797916605L)
  let text = @fs.read_text(path) catch { _ => "" }
  bridge_check(!text.contains("token"), "state file never holds a token")
  bridge_check(text.contains("\"pid\":4242"), "state file holds pid: " + text)
  // POSIX mode 0600 and no temp file left behind.
  assert_bridge_state_mode_0600(path)
  let leftovers : Array[String] = []
  let names = @fs.readdir(root, sort=true) catch { _ => [] }
  for name in names {
    if name.contains(".tmp.") {
      leftovers.push(name)
    }
  }
  @debug.assert_eq(leftovers, [])
  @debug.assert_eq(
    read_bridge_state(@core.join_path(root, "absent.json")),
    Ok(None),
  )
  // A second write replaces atomically.
  let updated = { ..state, pid: 5252, }
  match write_bridge_state(path, updated) {
    Ok(_) => ()
    Err(error) => fail("state rewrite failed: " + error)
  }
  @debug.assert_eq(
    read_bridge_state(path).map(fn(value) { value.map(fn(s) { s.pid }) }),
    Ok(Some(5252)),
  )
  // Malformed or unsafe state is refused.
  for
    bad in [
      "not json", "[]", "{\"pid\":0,\"url\":\"http://127.0.0.1:1\",\"origins\":[],\"started_at\":1}",
      "{\"pid\":1,\"url\":\"http://evil.example:1\",\"origins\":[],\"started_at\":1}",
      "{\"pid\":1,\"url\":\"http://127.0.0.1:1\",\"origins\":[],\"started_at\":\"x\"}",
      "{\"pid\":1,\"url\":\"http://127.0.0.1:1\",\"started_at\":1}",
    ] {
    match parse_bridge_state(bad) {
      Err(_) => ()
      Ok(_) => fail("malformed state must be refused: " + bad)
    }
  }
  @fs.remove(root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
}

// ---------------------------------------------------------------------------
// start / down lifecycle (injected spawner, probe and kill runner)
// ---------------------------------------------------------------------------

///|
#cfg(not(platform="windows"))
fn bridge_start_env(
  root : String,
  extra : Array[(String, String)],
) -> Map[String, String] {
  let pairs : Array[(String, String)] = [
    ("LIMES_HOME", @core.join_path(root, "home")),
  ]
  for pair in extra {
    pairs.push(pair)
  }
  env_map(pairs)
}

///|
#cfg(not(platform="windows"))
async test "start bridge: replacement, spawn env, attach env and foreground/detached stop" {
  let root = @fs.tmpdir(prefix="limes-bridge-start-")
  let prepared = prepared_docker(root, ConsoleIdentity::root(), [])
  let get = bridge_env_get(
    bridge_start_env(root, [
      ("LIMES_HOST_BRIDGE_PICKER", "/opt/host/picker --flag"),
      ("LIMES_HOST_BRIDGE_MAX_FILES", "7"),
      ("LIMES_HOST_BRIDGE_MAX_BYTES", "7000"),
      ("LIMES_HOST_BRIDGE_MAX_FILE_BYTES", "700"),
    ]),
  )
  let state_file = @core.join_path(prepared.home, bridge_state_file_name)
  // Before the bridge starts, no LIMES_HOST_BRIDGE_* reaches the container env.
  let before = env_map_of(prepared.env)
  @debug.assert_eq(before.get("LIMES_HOST_BRIDGE_URL"), None)
  @debug.assert_eq(before.get("LIMES_HOST_BRIDGE_TOKEN"), None)
  // A previous run's state file is stopped before the new bridge starts.
  let old_state : BridgeState = {
    pid: 777,
    url: "http://127.0.0.1:11111",
    origins: [],
    started_at: 1L,
  }
  match write_bridge_state(state_file, old_state) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let spawn_programs : Array[String] = []
  let spawn_args : Array[Array[String]] = []
  let spawn_envs : Array[Map[String, String]] = []
  let new_state : BridgeState = {
    pid: 4242,
    url: "http://127.0.0.1:34567",
    origins: ["http://127.0.0.1:18991", "http://localhost:18991"],
    started_at: 1797916605L,
  }
  let spawner : BridgeSpawner = async fn(
    program : String,
    args : Array[String],
    env : Map[String, String],
  ) -> Result[Int32, String] {
    spawn_programs.push(program)
    spawn_args.push(args)
    spawn_envs.push(env)
    match write_bridge_state(state_file, new_state) {
      Ok(_) => Ok(4242)
      Err(error) => Err(error)
    }
  }
  let probe : async (String) -> Bool = async fn(url : String) -> Bool {
    let _ = @async.sleep(0)
    url == "http://127.0.0.1:34567"
  }
  let kill_calls : Array[String] = []
  let kill = bridge_fake_kill_runner(kill_calls)
  let (updated, running) = match
    start_bridge_for_start(prepared, get, "self-exe", spawner, probe, kill) {
    Ok(value) => value
    Err(error) => {
      fail("start_bridge_for_start failed: " + error)
      (prepared, None)
    }
  }
  let running = match running {
    Some(value) => value
    None => {
      fail("the bridge should have started")
      BridgeRunning::{ pid: 0, url: "", state_file, }
    }
  }
  @debug.assert_eq(running.pid, 4242)
  @debug.assert_eq(running.url, "http://127.0.0.1:34567")
  @debug.assert_eq(running.state_file, state_file)
  // The old bridge was stopped first, then the new child spawned with the plan args/env.
  bridge_check(
    bridge_kill_calls(kill_calls, "kill -TERM 777"),
    "old bridge must be stopped first: " + kill_calls.join("; "),
  )
  @debug.assert_eq(spawn_programs, ["self-exe"])
  let args = spawn_args[0]
  @debug.assert_eq(args[0], "bridge")
  @debug.assert_eq(bridge_args_after(args, "--listen"), Some("127.0.0.1:0"))
  @debug.assert_eq(
    bridge_args_after(args, "--allow-origin"),
    Some("http://127.0.0.1:18991,http://localhost:18991"),
  )
  @debug.assert_eq(bridge_args_after(args, "--state-file"), Some(state_file))
  let spawn_env = spawn_envs[0]
  let bridge_token = match spawn_env.get("LIMES_HOST_BRIDGE_TOKEN") {
    Some(value) => value
    None => {
      fail("bridge child env needs the bridge token")
      ""
    }
  }
  @debug.assert_eq(bridge_token.length(), 64)
  bridge_check(is_bridge_token_valid(bridge_token), "bridge token is 64 hex")
  @debug.assert_eq(
    spawn_env.get("LIMES_HOST_BRIDGE_PICKER"),
    Some("/opt/host/picker --flag"),
  )
  @debug.assert_eq(spawn_env.get("LIMES_HOST_BRIDGE_MAX_FILES"), Some("7"))
  @debug.assert_eq(spawn_env.get("LIMES_HOST_BRIDGE_MAX_BYTES"), Some("7000"))
  @debug.assert_eq(
    spawn_env.get("LIMES_HOST_BRIDGE_MAX_FILE_BYTES"),
    Some("700"),
  )
  @debug.assert_eq(spawn_env.get("LIMES_API_KEY"), None)
  @debug.assert_eq(spawn_env.get("LIMES_CONSOLE_TOKEN"), None)
  @debug.assert_eq(spawn_env.get("LIMES_HOST_BRIDGE_URL"), None)
  // The token is fresh, distinct from the console/MCP tokens, and never in argv.
  bridge_check(bridge_token != prepared.token, "bridge token is distinct")
  bridge_check(bridge_token != prepared.mcp_token, "bridge token is distinct")
  bridge_check(
    !args.join(" ").contains(bridge_token),
    "token not in bridge argv",
  )
  // The container env gets the bridge URL/token only because the bridge came up.
  let after = env_map_of(updated.env)
  @debug.assert_eq(
    after.get("LIMES_HOST_BRIDGE_URL"),
    Some("http://127.0.0.1:34567"),
  )
  @debug.assert_eq(after.get("LIMES_HOST_BRIDGE_TOKEN"), Some(bridge_token))
  @debug.assert_eq(after.get("LIMES_CONSOLE_TOKEN"), Some(prepared.token))
  @debug.assert_eq(
    after.get("LIMES_MCP_INTERNAL_TOKEN"),
    Some(prepared.mcp_token),
  )
  // The token is forwarded into the runtime by NAME only (never argv), like the other secrets.
  let argv = console_run_argv(updated.run_spec)
  let env_args = env_pairs_in_argv(argv)
  bridge_check(
    env_args.contains("LIMES_HOST_BRIDGE_TOKEN"),
    "bridge token by name",
  )
  bridge_check(
    !env_args.contains("LIMES_HOST_BRIDGE_TOKEN=" + bridge_token),
    "bridge token value never argv",
  )
  bridge_check(
    env_args.contains("LIMES_HOST_BRIDGE_URL=http://127.0.0.1:34567"),
    "bridge URL env pair",
  )
  bridge_check(
    !argv.join(" ").contains(bridge_token),
    "token not in runtime argv",
  )
  let run_env = console_run_process_env(updated.run_spec)
  @debug.assert_eq(run_env.get("LIMES_HOST_BRIDGE_TOKEN"), Some(bridge_token))
  // Detached start leaves the bridge running; foreground stop kills it and removes state.
  let kill_before = kill_calls.length()
  finish_start_bridge(true, Some(running), kill)
  @debug.assert_eq(kill_calls.length(), kill_before)
  bridge_check(
    @fs.exists(state_file) catch {
      _ => false
    },
    "detach leaves state",
  )
  finish_start_bridge(false, Some(running), kill)
  bridge_check(
    bridge_kill_calls(kill_calls, "kill -TERM 4242"),
    "foreground exit stops the bridge",
  )
  bridge_check(
    !(@fs.exists(state_file) catch { _ => false }),
    "foreground exit removes the state file",
  )
  @fs.remove(root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
}

///|
#cfg(not(platform="windows"))
async test "start bridge: spawn failure or unready bridge warns and continues without env" {
  let root = @fs.tmpdir(prefix="limes-bridge-fail-")
  let prepared = prepared_docker(root, ConsoleIdentity::root(), [])
  let get = bridge_env_get(bridge_start_env(root, []))
  let state_file = @core.join_path(prepared.home, bridge_state_file_name)
  // Spawn failure: warning + no bridge env.
  let failing : BridgeSpawner = async fn(
    _program : String,
    _args : Array[String],
    _env : Map[String, String],
  ) -> Result[Int32, String] {
    let _ = @async.sleep(0)
    Err("spawn refused")
  }
  let probe_true : async (String) -> Bool = async fn(_url : String) -> Bool {
    let _ = @async.sleep(0)
    true
  }
  let kill_calls : Array[String] = []
  let kill = bridge_fake_kill_runner(kill_calls)
  let (updated, running) = match
    start_bridge_for_start(prepared, get, "self-exe", failing, probe_true, kill) {
    Ok(value) => value
    Err(error) => {
      fail("a bridge failure must not fail start: " + error)
      (prepared, None)
    }
  }
  bridge_check(running is None, "no bridge running after spawn failure")
  let after = env_map_of(updated.env)
  @debug.assert_eq(after.get("LIMES_HOST_BRIDGE_URL"), None)
  @debug.assert_eq(after.get("LIMES_HOST_BRIDGE_TOKEN"), None)
  @debug.assert_eq(
    env_map_of(updated.run_spec.env).get("LIMES_HOST_BRIDGE_TOKEN"),
    None,
  )
  bridge_check(
    !console_run_argv(updated.run_spec).join(" ").contains("LIMES_HOST_BRIDGE"),
    "no bridge env in runtime argv after failure",
  )
  // Timeout: child runs but never answers /health; state and child are cleaned up.
  let spawner : BridgeSpawner = async fn(
    _program : String,
    _args : Array[String],
    _env : Map[String, String],
  ) -> Result[Int32, String] {
    match
      write_bridge_state(state_file, {
        pid: 999,
        url: "http://127.0.0.1:39999",
        origins: [],
        started_at: 1L,
      }) {
      Ok(_) => Ok(999)
      Err(error) => Err(error)
    }
  }
  let probe_false : async (String) -> Bool = async fn(_url : String) -> Bool {
    let _ = @async.sleep(0)
    false
  }
  let plan = build_bridge_plan(
    prepared.home,
    prepared.config.listen,
    bridge_test_token(),
    get,
  )
  let ready = start_bridge_with(
    plan,
    "self-exe",
    spawner,
    probe_false,
    kill,
    timeout_ms=40,
    poll_ms=5,
  )
  match ready {
    Err(error) =>
      bridge_check(
        error.contains("not answering /health"),
        "timeout error explains the failed health probe: " + error,
      )
    Ok(_) => fail("an unready bridge must time out")
  }
  bridge_check(
    bridge_kill_calls(kill_calls, "kill -TERM 999"),
    "timed-out bridge child is stopped",
  )
  bridge_check(
    !(@fs.exists(state_file) catch { _ => false }),
    "timed-out bridge state file is removed",
  )
  @fs.remove(root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
}

///|
#cfg(not(platform="windows"))
async test "down: stops the bridge recorded in home state even without the console container" {
  let root = @fs.tmpdir(prefix="limes-bridge-down-")
  install_fake(root, "docker")
  fake_mark(root, "docker", "has-image")
  let _ = create_socket_placeholder(root)
  let env = write_start_fixture(
    root,
    @launcher.RuntimeProfile::Docker,
    Some(resolved_console_socket(root)),
  )
  let real_root = @fs.realpath(root) catch { _ => root }
  let home = @core.join_path(real_root, "home")
  @fs.mkdir(home, recursive=true, allow_existing=true) catch {
    _ => ()
  }
  let state_file = @core.join_path(home, bridge_state_file_name)
  let runtime_calls : Array[String] = []
  let runtime_envs : Array[Map[String, String]] = []
  let runtime = fake_runtime(
    FakeRuntimeState::new(),
    runtime_calls,
    runtime_envs,
  )
  let kill_calls : Array[String] = []
  let kill = bridge_fake_kill_runner(kill_calls)
  let options = DownOptions::default()
  options.config_dir = Some(config_dir(root))
  // 1. No console container, bridge state present: stop bridge + absent container is success.
  match
    write_bridge_state(state_file, {
      pid: 5555,
      url: "http://127.0.0.1:40555",
      origins: [],
      started_at: 1L,
    }) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  match
    down_all_with(
      options,
      env_get(env),
      root,
      "linux",
      runtime,
      kill,
      bridge_wait_ms=10,
    ) {
    Ok(outcome) => @debug.assert_eq(outcome, DownOutcome::Absent)
    Err(error) => fail("down failed: " + error)
  }
  bridge_check(
    bridge_kill_calls(kill_calls, "kill -TERM 5555"),
    "down SIGTERMs the bridge pid: " + kill_calls.join("; "),
  )
  bridge_check(
    !(@fs.exists(state_file) catch { _ => false }),
    "down removes the bridge state file",
  )
  bridge_check(
    runtime_calls.length() == 2 &&
    runtime_calls[0].has_suffix("inspect limes-console") &&
    runtime_calls[1].has_suffix("inspect limes-toolhost"),
    "down still inspects the console and managed toolhost: " +
    runtime_calls.join("; "),
  )
  // 2. Malformed state: removed without killing anything; down still succeeds.
  let kill_before = kill_calls.length()
  @fs.write_text(state_file, "not a bridge state") catch {
    _ => ()
  }
  let runtime2_calls : Array[String] = []
  let runtime2 = fake_runtime(FakeRuntimeState::new(), runtime2_calls, [])
  match
    down_all_with(
      options,
      env_get(env),
      root,
      "linux",
      runtime2,
      kill,
      bridge_wait_ms=10,
    ) {
    Ok(_) => ()
    Err(error) => fail("down with malformed state failed: " + error)
  }
  @debug.assert_eq(kill_calls.length(), kill_before)
  bridge_check(
    !(@fs.exists(state_file) catch { _ => false }),
    "malformed state file is removed",
  )
  // 3. No config.json: down errors on the container side, but the bridge is still stopped.
  match
    write_bridge_state(state_file, {
      pid: 6666,
      url: "http://127.0.0.1:40666",
      origins: [],
      started_at: 1L,
    }) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let no_config_root = @fs.tmpdir(prefix="limes-bridge-down-noconfig-")
  let no_config_env = runtime_env(no_config_root, [])
  let no_config_home = @core.join_path(
    @fs.realpath(no_config_root) catch {
      _ => no_config_root
    },
    "home",
  )
  @fs.mkdir(no_config_home, recursive=true, allow_existing=true) catch {
    _ => ()
  }
  let no_config_state = @core.join_path(no_config_home, bridge_state_file_name)
  match
    write_bridge_state(no_config_state, {
      pid: 7777,
      url: "http://127.0.0.1:40777",
      origins: [],
      started_at: 1L,
    }) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let runtime3_calls : Array[String] = []
  let runtime3 = fake_runtime(FakeRuntimeState::new(), runtime3_calls, [])
  let no_config_options = DownOptions::default()
  no_config_options.config_dir = Some(config_dir(no_config_root))
  match
    down_all_with(
      no_config_options,
      env_get(no_config_env),
      no_config_root,
      "linux",
      runtime3,
      kill,
      bridge_wait_ms=10,
    ) {
    Err(error) =>
      bridge_check(error.contains("no config.json at"), "config error reported")
    Ok(_) => fail("down without config.json must fail the container side")
  }
  bridge_check(
    bridge_kill_calls(kill_calls, "kill -TERM 7777"),
    "the bridge is stopped even when down fails on config",
  )
  bridge_check(
    !(@fs.exists(no_config_state) catch { _ => false }),
    "the bridge state is removed even when down fails on config",
  )
  @fs.remove(root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
  @fs.remove(no_config_root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
}

///|
async test "bridge stop: escalates SIGTERM to SIGKILL for a stubborn process and then removes state" {
  let root = @fs.tmpdir(prefix="limes-bridge-stubborn-")
  let state_file = @core.join_path(root, bridge_state_file_name)
  match
    write_bridge_state(state_file, {
      pid: 4242,
      url: "http://127.0.0.1:41414",
      origins: [],
      started_at: 1L,
    }) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let calls : Array[String] = []
  let runner = bridge_stubborn_kill_runner(calls)
  stop_bridge_at(state_file, runner, wait_ms=10, kill_wait_ms=10)
  bridge_check(
    bridge_kill_calls(calls, "kill -TERM 4242"),
    "SIGTERM is sent first: " + calls.join("; "),
  )
  bridge_check(
    bridge_kill_calls(calls, "kill -KILL 4242"),
    "a stubborn process is escalated to SIGKILL: " + calls.join("; "),
  )
  let mut term_index = -1
  let mut kill_index = -1
  for i in 0..<calls.length() {
    if calls[i] == "kill -TERM 4242" {
      term_index = i
    }
    if calls[i] == "kill -KILL 4242" {
      kill_index = i
    }
  }
  bridge_check(
    term_index >= 0 && kill_index > term_index,
    "SIGKILL comes after SIGTERM: " + calls.join("; "),
  )
  let mut last_alive_check = -1
  for i in 0..<calls.length() {
    if calls[i] == "kill -0 4242" {
      last_alive_check = i
    }
  }
  bridge_check(
    last_alive_check > kill_index,
    "liveness is re-checked after SIGKILL: " + calls.join("; "),
  )
  bridge_check(
    !(@fs.exists(state_file) catch { _ => false }),
    "state is removed once the process is gone",
  )
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
async test "bridge stop: keeps host-bridge.json and warns when the process survives SIGKILL" {
  let root = @fs.tmpdir(prefix="limes-bridge-immortal-")
  let state_file = @core.join_path(root, bridge_state_file_name)
  match
    write_bridge_state(state_file, {
      pid: 5555,
      url: "http://127.0.0.1:41515",
      origins: [],
      started_at: 1L,
    }) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let calls : Array[String] = []
  let runner = bridge_immortal_kill_runner(calls)
  stop_bridge_pid(state_file, 5555, runner, wait_ms=10, kill_wait_ms=10)
  bridge_check(
    bridge_kill_calls(calls, "kill -TERM 5555") &&
    bridge_kill_calls(calls, "kill -KILL 5555"),
    "both signals are attempted: " + calls.join("; "),
  )
  bridge_check(
    @fs.exists(state_file) catch {
      _ => false
    },
    "the state file is kept while the process may still be running",
  )
  match read_bridge_state(state_file) {
    Ok(Some(state)) => @debug.assert_eq(state.pid, 5555)
    _ => fail("the kept state file must still be readable")
  }
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "down: a bridge that survives SIGKILL keeps its state and down still succeeds" {
  let root = @fs.tmpdir(prefix="limes-bridge-down-immortal-")
  install_fake(root, "docker")
  fake_mark(root, "docker", "has-image")
  let _ = create_socket_placeholder(root)
  let env = write_start_fixture(
    root,
    @launcher.RuntimeProfile::Docker,
    Some(resolved_console_socket(root)),
  )
  let real_root = @fs.realpath(root) catch { _ => root }
  let home = @core.join_path(real_root, "home")
  @fs.mkdir(home, recursive=true, allow_existing=true) catch {
    _ => ()
  }
  let state_file = @core.join_path(home, bridge_state_file_name)
  match
    write_bridge_state(state_file, {
      pid: 5555,
      url: "http://127.0.0.1:41515",
      origins: [],
      started_at: 1L,
    }) {
    Ok(_) => ()
    Err(error) => fail(error)
  }
  let runtime_calls : Array[String] = []
  let runtime = fake_runtime(FakeRuntimeState::new(), runtime_calls, [])
  let kill_calls : Array[String] = []
  let kill = bridge_immortal_kill_runner(kill_calls)
  let options = DownOptions::default()
  options.config_dir = Some(config_dir(root))
  match
    down_all_with(
      options,
      env_get(env),
      root,
      "linux",
      runtime,
      kill,
      bridge_wait_ms=10,
      bridge_kill_wait_ms=10,
    ) {
    Ok(_) => ()
    Err(error) =>
      fail("down must still succeed when the bridge is stubborn: " + error)
  }
  bridge_check(
    bridge_kill_calls(kill_calls, "kill -TERM 5555") &&
    bridge_kill_calls(kill_calls, "kill -KILL 5555"),
    "down escalates to SIGKILL: " + kill_calls.join("; "),
  )
  bridge_check(
    @fs.exists(state_file) catch {
      _ => false
    },
    "down keeps the state file while the old bridge may still be alive",
  )
  @fs.remove(root, recursive=true, allow_missing=true)
}

///|
test "bridge: console container env carries host bridge URL/token only when both are set" {
  let base : ConsoleEnvInput = {
    token: "console-token",
    mcp_token: "mcp-token",
    profile: @launcher.RuntimeProfile::Docker,
    session_image: "limes:test",
    launcher_user: "1000:1000",
    selinux: false,
    host_home: "/state",
    toolhost_image: "limes-toolhost:dev",
    person_label: None,
    api_base: None,
    api_style: None,
    host_bridge_url: Some("http://127.0.0.1:45678"),
    host_bridge_token: Some(bridge_test_token()),
  }
  let with_bridge = env_map_of(console_container_env(base))
  @debug.assert_eq(
    with_bridge.get("LIMES_HOST_BRIDGE_URL"),
    Some("http://127.0.0.1:45678"),
  )
  @debug.assert_eq(
    with_bridge.get("LIMES_HOST_BRIDGE_TOKEN"),
    Some(bridge_test_token()),
  )
  let no_bridge = env_map_of(
    console_container_env({
      ..base,
      host_bridge_url: None,
      host_bridge_token: None,
    }),
  )
  @debug.assert_eq(no_bridge.get("LIMES_HOST_BRIDGE_URL"), None)
  @debug.assert_eq(no_bridge.get("LIMES_HOST_BRIDGE_TOKEN"), None)
  let half = env_map_of(
    console_container_env({ ..base, host_bridge_token: None, }),
  )
  @debug.assert_eq(half.get("LIMES_HOST_BRIDGE_URL"), None)
  @debug.assert_eq(half.get("LIMES_HOST_BRIDGE_TOKEN"), None)
  // The bridge token is a runtime secret: forwarded by name, never argv.
  let spec = ConsoleRunSpec::{
    command: "/usr/bin/docker",
    name: "limes-console",
    image: "limes-console:dev",
    network: "limes-console-net",
    network_alias: "limes-console",
    port: 18991,
    user: "0:0",
    group_add: [],
    userns_keep_id: false,
    selinux: false,
    home: "/state",
    config_dir: "/config",
    secrets_dir: Some("/config/secrets"),
    socket: "/run/docker.sock",
    env: console_container_env(base),
  }
  let argv = console_run_argv(spec)
  let env_args = env_pairs_in_argv(argv)
  bridge_check(env_args.contains("LIMES_HOST_BRIDGE_TOKEN"), "token by name")
  bridge_check(
    !env_args.contains("LIMES_HOST_BRIDGE_TOKEN=" + bridge_test_token()),
    "token value never in argv",
  )
  bridge_check(
    env_args.contains("LIMES_HOST_BRIDGE_URL=http://127.0.0.1:45678"),
    "URL is a plain env pair",
  )
  let run_env = console_run_process_env(spec)
  @debug.assert_eq(
    run_env.get("LIMES_HOST_BRIDGE_TOKEN"),
    Some(bridge_test_token()),
  )
  bridge_check(
    console_secret_env_names().contains("LIMES_HOST_BRIDGE_TOKEN"),
    "bridge token is a declared secret env name",
  )
}

// ---------------------------------------------------------------------------
// In-process loopback protocol tests
// ---------------------------------------------------------------------------

///|
fn bridge_bytes(text : String) -> Bytes {
  @utf8.encode(text)
}

///|
#cfg(not(platform="windows"))
async fn bridge_fixture(path : String, content : String) -> Unit {
  match path.rev_split_once("/") {
    Some((dir, _)) =>
      @fs.mkdir(dir.to_owned(), recursive=true, allow_existing=true) catch {
        _ => ()
      }
    None => ()
  }
  @fs.write_text(path, content) catch {
    _ => ()
  }
}

///|
#cfg(not(platform="windows"))
async fn bridge_mkdirp(path : String) -> Unit {
  @fs.mkdir(path, recursive=true, allow_existing=true) catch {
    _ => ()
  }
}

///|
/// Collect file paths under `dir` whose basename starts with `.limes-bridge-tmp-`.
#cfg(not(platform="windows"))
async fn bridge_find_temp_files(dir : String) -> Array[String] {
  let found : Array[String] = []
  let stack : Array[String] = [dir]
  while stack.length() > 0 {
    let current = stack.pop().unwrap()
    let names = @fs.readdir(current, sort=true) catch { _ => [] }
    for name in names {
      let path = @core.join_path(current, name)
      let kind = @fs.kind(path, follow_symlink=false) catch {
        _ => @fs.FileKind::Unknown
      }
      match kind {
        @fs.FileKind::Directory => stack.push(path)
        _ => if name.has_prefix(".limes-bridge-tmp-") { found.push(path) }
      }
    }
  }
  found
}

///|
#cfg(not(platform="windows"))
fn bridge_json_body(purpose : String) -> Bytes {
  bridge_bytes("{\"purpose\":\"" + purpose + "\"}")
}

///|
#cfg(not(platform="windows"))
fn bridge_plan_body(paths : Array[String]) -> Bytes {
  let builder = StringBuilder()
  builder.write_string("{\"paths\":[")
  let mut index = 0
  while index < paths.length() {
    if index > 0 {
      builder.write_string(",")
    }
    builder.write_string("\"")
    builder.write_string(
      paths[index]
      .replace_all(old="\\", new="\\\\")
      .replace_all(old="\"", new="\\\""),
    )
    builder.write_string("\"")
    index = index + 1
  }
  builder.write_string("]}")
  bridge_bytes(builder.to_string())
}

///|
async test "bridge protocol: health, CORS preflight, origin/host/token gates and routes" {
  with_bridge_server(None, default_bridge_limits(), async fn(app, port) {
    let token = app.token
    let origin = "http://127.0.0.1:" + port.to_string()
    let other_origin = "http://evil.example"
    // GET /health: no auth, exact body, no-store/nosniff, no CORS without Origin.
    let health = bridge_http_call(port, "GET", "/health")
    @debug.assert_eq(health.status, 200)
    @debug.assert_eq(
      bridge_body_text(health),
      "{\"ok\":true,\"service\":\"limes-host-bridge\"}",
    )
    @debug.assert_eq(
      bridge_headers_get(health.headers, "content-type"),
      Some("application/json"),
    )
    @debug.assert_eq(
      bridge_headers_get(health.headers, "cache-control"),
      Some("no-store"),
    )
    @debug.assert_eq(
      bridge_headers_get(health.headers, "x-content-type-options"),
      Some("nosniff"),
    )
    @debug.assert_eq(
      bridge_headers_get(health.headers, "access-control-allow-origin"),
      None,
    )
    // Allowed Origin gets CORS headers; disallowed Origin is refused before routing.
    let health_cors = bridge_http_call(
      port,
      "GET",
      "/health",
      origin=Some(origin),
    )
    @debug.assert_eq(health_cors.status, 200)
    @debug.assert_eq(
      bridge_headers_get(health_cors.headers, "access-control-allow-origin"),
      Some(origin),
    )
    @debug.assert_eq(
      bridge_headers_get(health_cors.headers, "vary"),
      Some("Origin"),
    )
    let health_bad_origin = bridge_http_call(
      port,
      "GET",
      "/health",
      origin=Some(other_origin),
    )
    @debug.assert_eq(health_bad_origin.status, 403)
    @debug.assert_eq(bridge_json_error(health_bad_origin), "origin not allowed")
    @debug.assert_eq(
      bridge_headers_get(
        health_bad_origin.headers,
        "access-control-allow-origin",
      ),
      None,
    )
    @debug.assert_eq(
      bridge_headers_get(health_bad_origin.headers, "cache-control"),
      Some("no-store"),
    )
    // OPTIONS preflight: allowed Origin -> 204 with the exact CORS headers (no auth).
    let preflight = bridge_http_call(
      port,
      "OPTIONS",
      "/grants",
      origin=Some(origin),
    )
    @debug.assert_eq(preflight.status, 204)
    @debug.assert_eq(
      bridge_headers_get(preflight.headers, "access-control-allow-origin"),
      Some(origin),
    )
    @debug.assert_eq(
      bridge_headers_get(preflight.headers, "vary"),
      Some("Origin"),
    )
    @debug.assert_eq(
      bridge_headers_get(preflight.headers, "access-control-allow-methods"),
      Some("GET, POST, OPTIONS"),
    )
    @debug.assert_eq(
      bridge_headers_get(preflight.headers, "access-control-allow-headers"),
      Some("authorization, content-type"),
    )
    @debug.assert_eq(
      bridge_headers_get(preflight.headers, "access-control-max-age"),
      Some("600"),
    )
    @debug.assert_eq(
      bridge_headers_get(preflight.headers, "access-control-allow-credentials"),
      None,
    )
    // Disallowed or missing preflight Origin -> 403.
    let preflight_bad = bridge_http_call(
      port,
      "OPTIONS",
      "/grants",
      origin=Some(other_origin),
    )
    @debug.assert_eq(preflight_bad.status, 403)
    @debug.assert_eq(bridge_json_error(preflight_bad), "origin not allowed")
    let preflight_bare = bridge_http_call(port, "OPTIONS", "/grants")
    @debug.assert_eq(preflight_bare.status, 403)
    // Auth: missing/wrong token -> 401 with WWW-Authenticate and no token echo.
    let no_auth = bridge_http_call(port, "GET", "/grants")
    @debug.assert_eq(no_auth.status, 401)
    @debug.assert_eq(
      bridge_headers_get(no_auth.headers, "www-authenticate"),
      Some("Bearer"),
    )
    bridge_check(
      !bridge_body_text(no_auth).contains(token),
      "401 never echoes the token",
    )
    bridge_check(
      bridge_json_error(no_auth).length() > 0,
      "401 has an error sentence",
    )
    let wrong = bridge_http_call(
      port,
      "GET",
      "/grants",
      token=Some(bridge_other_token()),
    )
    @debug.assert_eq(wrong.status, 401)
    // Auth first for unknown routes.
    let unknown_no_auth = bridge_http_call(port, "GET", "/nope")
    @debug.assert_eq(unknown_no_auth.status, 401)
    // Host header must be a loopback name (DNS-rebinding defense), before auth.
    for
      bad_host in [
        "evil.example:" + port.to_string(),
        "127.0.0.1:" + (port + 1).to_string(),
        "127.0.0.1.evil.example:" + port.to_string(),
        "",
      ] {
      let bad = bridge_http_call(port, "GET", "/health", host=Some(bad_host))
      @debug.assert_eq(bad.status, 403)
      @debug.assert_eq(bridge_json_error(bad), "host not allowed")
    }
    // localhost and [::1] Host names are accepted with the bridge port.
    let localhost_host = bridge_http_call(
      port,
      "GET",
      "/health",
      host=Some("LOCALHOST:" + port.to_string()),
    )
    @debug.assert_eq(localhost_host.status, 200)
    let ipv6_host = bridge_http_call(
      port,
      "GET",
      "/health",
      host=Some("[::1]:" + port.to_string()),
    )
    @debug.assert_eq(ipv6_host.status, 200)
    // Routing with auth: wrong methods carry Allow; unknown paths are 404.
    let get_grants = bridge_http_call(port, "GET", "/grants", token=Some(token))
    @debug.assert_eq(get_grants.status, 405)
    @debug.assert_eq(
      bridge_headers_get(get_grants.headers, "allow"),
      Some("POST"),
    )
    let post_health = bridge_http_call(
      port,
      "POST",
      "/health",
      token=Some(token),
    )
    @debug.assert_eq(post_health.status, 405)
    @debug.assert_eq(
      bridge_headers_get(post_health.headers, "allow"),
      Some("GET"),
    )
    let unknown = bridge_http_call(port, "GET", "/nope", token=Some(token))
    @debug.assert_eq(unknown.status, 404)
    @debug.assert_eq(bridge_json_error(unknown), "not found")
    @debug.assert_eq(
      bridge_headers_get(unknown.headers, "cache-control"),
      Some("no-store"),
    )
    let unknown_post = bridge_http_call(
      port,
      "POST",
      "/nope",
      token=Some(token),
      body=bridge_bytes("{}"),
    )
    @debug.assert_eq(unknown_post.status, 404)
    let get_unknown_grant = bridge_http_call(
      port,
      "GET",
      "/grants/does-not-exist",
      token=Some(token),
    )
    @debug.assert_eq(get_unknown_grant.status, 404)
    @debug.assert_eq(bridge_json_error(get_unknown_grant), "unknown grant")
    let delete_grant = bridge_http_call(
      port,
      "DELETE",
      "/grants/abc",
      token=Some(token),
    )
    @debug.assert_eq(delete_grant.status, 405)
    @debug.assert_eq(
      bridge_headers_get(delete_grant.headers, "allow"),
      Some("GET"),
    )
    let put_plan = bridge_http_call(
      port,
      "PUT",
      "/grants/abc/plan",
      token=Some(token),
    )
    @debug.assert_eq(put_plan.status, 405)
    @debug.assert_eq(
      bridge_headers_get(put_plan.headers, "allow"),
      Some("POST"),
    )
    let delete_files = bridge_http_call(
      port,
      "DELETE",
      "/grants/abc/files",
      token=Some(token),
    )
    @debug.assert_eq(delete_files.status, 405)
    @debug.assert_eq(
      bridge_headers_get(delete_files.headers, "allow"),
      Some("GET, POST"),
    )
    let bad_sub = bridge_http_call(
      port,
      "POST",
      "/grants/abc/unknown",
      token=Some(token),
      body=bridge_bytes("{}"),
    )
    @debug.assert_eq(bad_sub.status, 404)
  })
}

///|
/// POSIX-only: the scripted host picker is a `/bin/sh` script (see bridge_write_picker).
#cfg(not(platform="windows"))
async test "bridge protocol: picker, snapshot grant, manifest, verified reads and changed files" {
  let root = @fs.tmpdir(prefix="limes-bridge-snapshot-")
  let snap = @core.join_path(root, "snap")
  let save = @core.join_path(root, "save")
  let outside = @core.join_path(root, "outside")
  bridge_mkdirp(snap)
  bridge_mkdirp(save)
  bridge_mkdirp(outside)
  bridge_fixture(@core.join_path(snap, "README.md"), "hello")
  bridge_fixture(@core.join_path(snap, "data/empty.txt"), "")
  bridge_fixture(@core.join_path(snap, "docs/with space.txt"), "space")
  bridge_fixture(@core.join_path(snap, "docs/ünïcode.txt"), "u")
  bridge_fixture(@core.join_path(snap, "sub/deep.txt"), "deep")
  bridge_fixture(@core.join_path(snap, ".env"), "SECRET=1")
  bridge_fixture(@core.join_path(snap, ".git/config"), "git")
  bridge_fixture(@core.join_path(snap, "node_modules/x.js"), "nm")
  bridge_fixture(@core.join_path(outside, "secret.txt"), "outside-secret")
  bridge_fixture(@core.join_path(outside, "deep.txt"), "OUTSIDE-DEEP-BYTES")
  @fs.symlink(
    target=@core.join_path(outside, "secret.txt"),
    @core.join_path(snap, "link.txt"),
  ) catch {
    _ => ()
  }
  let purpose_log = @core.join_path(root, "purpose.log")
  let picker_ctrl = @core.join_path(root, "picker.ctrl")
  @fs.write_text(picker_ctrl, "ok") catch {
    _ => ()
  }
  let original_picker_body = "printf '%s\\n' \"$LIMES_HOST_BRIDGE_PURPOSE\" >> " +
    bridge_sh_quote(purpose_log) +
    "\nmode=$(cat " +
    bridge_sh_quote(picker_ctrl) +
    " 2>/dev/null)\nif [ \"$mode\" = \"cancel\" ]; then exit 1; fi\ncase \"$LIMES_HOST_BRIDGE_PURPOSE\" in\n  snapshot) printf '%s\\n' " +
    bridge_sh_quote(snap) +
    " ;;\n  save) printf '%s\\n' " +
    bridge_sh_quote(save) +
    " ;;\n  *) exit 1 ;;\nesac"
  let picker = bridge_write_picker(root, "picker.sh", original_picker_body)
  with_bridge_server(Some(picker), default_bridge_limits(), async fn(
    app,
    port,
  ) {
    let token = app.token
    let origin = "http://127.0.0.1:" + port.to_string()
    let json_ct = Some("application/json")
    // POST /grants refuses browser-named paths; bad purposes/bodies are 400.
    for field in ["path", "root", "folder"] {
      let response = bridge_http_call(
        port,
        "POST",
        "/grants",
        token=Some(token),
        content_type=json_ct,
        body=bridge_bytes("{\"purpose\":\"snapshot\",\"\{field}\":\"/etc\"}"),
      )
      @debug.assert_eq(response.status, 400)
      @debug.assert_eq(
        bridge_json_error(response),
        "the bridge chooses folders only through the host picker",
      )
    }
    for
      bad in [
        "{\"paths\":[]}", "[]", "{", "{\"purpose\":\"other\"}", "{\"purpose\":1}",
        "{\"purpose\":\"snapshot\"} trailing",
      ] {
      let response = bridge_http_call(
        port,
        "POST",
        "/grants",
        token=Some(token),
        content_type=json_ct,
        body=bridge_bytes(bad),
      )
      @debug.assert_eq(response.status, 400)
    }
    // Cancellation: exit non-zero is 200 {"cancelled":true}, no grant.
    @fs.write_text(picker_ctrl, "cancel") catch {
      _ => ()
    }
    let cancelled = bridge_http_call(
      port,
      "POST",
      "/grants",
      token=Some(token),
      content_type=json_ct,
      body=bridge_json_body("snapshot"),
    )
    @debug.assert_eq(cancelled.status, 200)
    @debug.assert_eq(
      bridge_body_json(cancelled),
      @json.Json::object({ "cancelled": @json.Json::boolean(true) }),
    )
    @debug.assert_eq(app.grants.length(), 0)
    @fs.write_text(picker_ctrl, "ok") catch {
      _ => ()
    }
    // Snapshot grant: opaque id, display name, summary; never an absolute path.
    let created = bridge_http_call(
      port,
      "POST",
      "/grants",
      token=Some(token),
      origin=Some(origin),
      content_type=json_ct,
      body=bridge_json_body("snapshot"),
    )
    @debug.assert_eq(created.status, 200)
    @debug.assert_eq(
      bridge_headers_get(created.headers, "access-control-allow-origin"),
      Some(origin),
    )
    let created_text = bridge_body_text(created)
    bridge_check(
      !created_text.contains(root) && !created_text.contains(snap),
      "the snapshot response never exposes the absolute folder path",
    )
    let created_json = bridge_body_json(created)
    let grant_id = match created_json {
      @json.Json::Object(map) =>
        match map.get("grant_id") {
          Some(@json.Json::String(value)) => value
          _ => {
            fail("snapshot grant_id missing")
            ""
          }
        }
      _ => {
        fail("snapshot response is not an object")
        ""
      }
    }
    @debug.assert_eq(grant_id.length(), 32)
    for char in grant_id {
      bridge_check(
        (char >= '0' && char <= '9') || (char >= 'a' && char <= 'f'),
        "grant id is lower-case hex",
      )
    }
    @debug.assert_eq(
      match created_json {
        @json.Json::Object(map) => map.get("name")
        _ => None
      },
      Some(@json.Json::string("snap")),
    )
    bridge_check(
      created_text.contains("\"purpose\":\"snapshot\""),
      "snapshot grant has purpose snapshot",
    )
    let summary = match created_json {
      @json.Json::Object(map) => map.get("summary")
      _ => None
    }
    match summary {
      Some(value) => {
        @debug.assert_eq(bridge_json_int(value, "files"), Some(5))
        @debug.assert_eq(
          bridge_json_int(value, "bytes"),
          Some(5 + 0 + 5 + 1 + 4),
        )
        @debug.assert_eq(bridge_json_bool(value, "truncated"), false)
        let skipped = match value {
          @json.Json::Object(map) =>
            match map.get("skipped") {
              Some(@json.Json::Array(items)) => items
              _ => []
            }
          _ => []
        }
        @debug.assert_eq(skipped.length(), 4)
        let skip_text = value.stringify()
        bridge_check(
          skip_text.contains("\"path\":\".git\"") &&
          skip_text.contains("\"reason\":\"skipped VCS/build directory\"") &&
          skip_text.contains("\"path\":\".env\"") &&
          skip_text.contains("\"path\":\"link.txt\"") &&
          skip_text.contains("\"reason\":\"symlink\"") &&
          skip_text.contains("\"path\":\"node_modules\""),
          "skipped entries list VCS/secret/symlink/build: " + skip_text,
        )
      }
      None => fail("snapshot response has no summary")
    }
    // Manifest: sorted byte-wise with sizes and SHA-256.
    let meta = bridge_http_call(
      port,
      "GET",
      "/grants/" + grant_id,
      token=Some(token),
    )
    @debug.assert_eq(meta.status, 200)
    let meta_text = bridge_body_text(meta)
    bridge_check(
      !meta_text.contains(root) && !meta_text.contains(snap),
      "manifest never exposes the absolute folder path",
    )
    let meta_json = bridge_body_json(meta)
    let manifest_paths = emitted_manifest_paths(meta_json)
    @debug.assert_eq(manifest_paths, [
      "README.md", "data/empty.txt", "docs/with space.txt", "docs/ünïcode.txt",
      "sub/deep.txt",
    ])
    bridge_check(
      meta_text.contains(
        "\"sha256\":\"2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824\"",
      ),
      "manifest carries the SHA-256",
    )
    // Verified reads: raw bytes, octet-stream, attachment filename, no-store/nosniff.
    let readme = bridge_http_call(
      port,
      "GET",
      "/grants/" + grant_id + "/files?path=README.md",
      token=Some(token),
      origin=Some(origin),
    )
    @debug.assert_eq(readme.status, 200)
    @debug.assert_eq(bridge_body_text(readme), "hello")
    @debug.assert_eq(
      bridge_headers_get(readme.headers, "content-type"),
      Some("application/octet-stream"),
    )
    @debug.assert_eq(
      bridge_headers_get(readme.headers, "content-length"),
      Some("5"),
    )
    @debug.assert_eq(
      bridge_headers_get(readme.headers, "content-disposition"),
      Some("attachment; filename=\"README.md\""),
    )
    @debug.assert_eq(
      bridge_headers_get(readme.headers, "cache-control"),
      Some("no-store"),
    )
    @debug.assert_eq(
      bridge_headers_get(readme.headers, "x-content-type-options"),
      Some("nosniff"),
    )
    @debug.assert_eq(
      bridge_headers_get(readme.headers, "access-control-allow-origin"),
      Some(origin),
    )
    let spaced = bridge_http_call(
      port,
      "GET",
      "/grants/" + grant_id + "/files?path=docs%2Fwith%20space.txt",
      token=Some(token),
    )
    @debug.assert_eq(spaced.status, 200)
    @debug.assert_eq(bridge_body_text(spaced), "space")
    @debug.assert_eq(
      bridge_headers_get(spaced.headers, "content-disposition"),
      Some("attachment; filename=\"with space.txt\""),
    )
    let unicode = bridge_http_call(
      port,
      "GET",
      "/grants/" + grant_id + "/files?path=docs%2F%C3%BCn%C3%AFcode.txt",
      token=Some(token),
    )
    @debug.assert_eq(unicode.status, 200)
    @debug.assert_eq(bridge_body_text(unicode), "u")
    let empty = bridge_http_call(
      port,
      "GET",
      "/grants/" + grant_id + "/files?path=data%2Fempty.txt",
      token=Some(token),
    )
    @debug.assert_eq(empty.status, 200)
    @debug.assert_eq(empty.body.length(), 0)
    @debug.assert_eq(
      bridge_headers_get(empty.headers, "content-length"),
      Some("0"),
    )
    // Path protection: traversal/absolute/backslash/NUL -> 400; not-in-manifest -> 404.
    for
      bad_path in [
        "..%2Foutside%2Fsecret.txt", "%2Fetc%2Fpasswd", "sub%5Cdeep.txt", "sub%00.txt",
        "data%2F%2Fempty.txt", "data%2F", "",
      ] {
      let response = bridge_http_call(
        port,
        "GET",
        "/grants/" + grant_id + "/files?path=" + bad_path,
        token=Some(token),
      )
      @debug.assert_eq(response.status, 400)
      bridge_check(
        !bridge_body_text(response).contains("outside-secret"),
        "path error never leaks a file",
      )
    }
    let missing_query = bridge_http_call(
      port,
      "GET",
      "/grants/" + grant_id + "/files",
      token=Some(token),
    )
    @debug.assert_eq(missing_query.status, 400)
    let not_in_manifest = bridge_http_call(
      port,
      "GET",
      "/grants/" + grant_id + "/files?path=missing.txt",
      token=Some(token),
    )
    @debug.assert_eq(not_in_manifest.status, 404)
    // Save grant: metadata only; reads/plans/writes on the wrong grant kind are refused.
    let save_created = bridge_http_call(
      port,
      "POST",
      "/grants",
      token=Some(token),
      content_type=json_ct,
      body=bridge_json_body("save"),
    )
    @debug.assert_eq(save_created.status, 200)
    let save_text = bridge_body_text(save_created)
    bridge_check(
      !save_text.contains(root) && !save_text.contains(save),
      "save grant never exposes the destination path",
    )
    let save_json = bridge_body_json(save_created)
    let save_id = match save_json {
      @json.Json::Object(map) =>
        match map.get("grant_id") {
          Some(@json.Json::String(value)) => value
          _ => ""
        }
      _ => ""
    }
    @debug.assert_eq(save_id.length(), 32)
    bridge_check(
      save_text.contains("\"purpose\":\"save\"") &&
      save_text.contains("\"summary\":{}"),
      "save grant has purpose save and an empty summary: " + save_text,
    )
    let save_meta = bridge_http_call(
      port,
      "GET",
      "/grants/" + save_id,
      token=Some(token),
    )
    @debug.assert_eq(save_meta.status, 200)
    bridge_check(
      bridge_body_text(save_meta).contains("\"summary\":{}"),
      "save metadata summary is empty",
    )
    let read_on_save = bridge_http_call(
      port,
      "GET",
      "/grants/" + save_id + "/files?path=x.txt",
      token=Some(token),
    )
    @debug.assert_eq(read_on_save.status, 409)
    let plan_on_snapshot = bridge_http_call(
      port,
      "POST",
      "/grants/" + grant_id + "/plan",
      token=Some(token),
      content_type=json_ct,
      body=bridge_plan_body(["README.md"]),
    )
    @debug.assert_eq(plan_on_snapshot.status, 409)
    let write_on_snapshot = bridge_http_call(
      port,
      "POST",
      "/grants/" + grant_id + "/files?path=README.md",
      token=Some(token),
      content_type=Some("application/octet-stream"),
      body=bridge_bytes("x"),
    )
    @debug.assert_eq(write_on_snapshot.status, 409)
    // A changed file is a 409 fact with no stale or new bytes.
    bridge_fixture(@core.join_path(snap, "README.md"), "UPDATED-CONTENT")
    let changed = bridge_http_call(
      port,
      "GET",
      "/grants/" + grant_id + "/files?path=README.md",
      token=Some(token),
    )
    @debug.assert_eq(changed.status, 409)
    @debug.assert_eq(
      bridge_json_error(changed),
      "file changed since snapshot: README.md; re-pick the folder",
    )
    bridge_check(
      !bridge_body_text(changed).contains("UPDATED-CONTENT") &&
      !bridge_body_text(changed).contains("hello"),
      "a changed file's bytes are never returned",
    )
    // Deleted file -> 409.
    @fs.remove(@core.join_path(snap, "data/empty.txt"), allow_missing=true) catch {
      _ => ()
    }
    let deleted = bridge_http_call(
      port,
      "GET",
      "/grants/" + grant_id + "/files?path=data%2Fempty.txt",
      token=Some(token),
    )
    @debug.assert_eq(deleted.status, 409)
    // Replaced by a symlink -> 409 and the target's bytes never leak.
    @fs.remove(@core.join_path(snap, "docs/with space.txt")) catch {
      _ => ()
    }
    @fs.symlink(
      target=@core.join_path(outside, "secret.txt"),
      @core.join_path(snap, "docs/with space.txt"),
    ) catch {
      _ => ()
    }
    let symlinked = bridge_http_call(
      port,
      "GET",
      "/grants/" + grant_id + "/files?path=docs%2Fwith%20space.txt",
      token=Some(token),
    )
    @debug.assert_eq(symlinked.status, 409)
    bridge_check(
      !bridge_body_text(symlinked).contains("outside-secret"),
      "a symlink target's bytes never leak",
    )
    // A symlinked parent directory -> 409, even when the outside file has the same bytes.
    @fs.rename(@core.join_path(snap, "sub"), @core.join_path(snap, "sub-real")) catch {
      _ => ()
    }
    @fs.symlink(target=outside, @core.join_path(snap, "sub")) catch {
      _ => ()
    }
    let symlink_parent = bridge_http_call(
      port,
      "GET",
      "/grants/" + grant_id + "/files?path=sub%2Fdeep.txt",
      token=Some(token),
    )
    @debug.assert_eq(symlink_parent.status, 409)
    bridge_check(
      !bridge_body_text(symlink_parent).contains("OUTSIDE-DEEP-BYTES"),
      "a symlinked parent directory is never followed",
    )
    // The picker always saw the purpose in its environment.
    let purpose_text = @fs.read_text(purpose_log) catch { _ => "" }
    bridge_check(
      purpose_text.contains("snapshot") && purpose_text.contains("save"),
      "picker env carries LIMES_HOST_BRIDGE_PURPOSE: " + purpose_text,
    )
  })
  @fs.remove(root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
}

///|
/// Extract the manifest's `files[].path` list from a `GET /grants/{id}` response.
#cfg(not(platform="windows"))
fn emitted_manifest_paths(meta : @json.Json) -> Array[String] {
  match meta {
    @json.Json::Object(map) =>
      match map.get("files") {
        Some(@json.Json::Array(items)) => {
          let out : Array[String] = []
          for item in items {
            match item {
              @json.Json::Object(entry) =>
                match entry.get("path") {
                  Some(@json.Json::String(path)) => out.push(path)
                  _ => ()
                }
              _ => ()
            }
          }
          out
        }
        _ => []
      }
    _ => []
  }
}

///|
/// POSIX-only: the scripted host picker is a `/bin/sh` script (see bridge_write_picker).
#cfg(not(platform="windows"))
async test "bridge protocol: export plan, overwrite/changed confirmation, atomic writes and traversal refusal" {
  let root = @fs.tmpdir(prefix="limes-bridge-export-")
  let save = @core.join_path(root, "save")
  let outside = @core.join_path(root, "outside")
  bridge_mkdirp(save)
  bridge_mkdirp(outside)
  bridge_mkdirp(@core.join_path(save, "direxists"))
  bridge_fixture(@core.join_path(save, "existing.txt"), "old")
  bridge_fixture(@core.join_path(save, "unchanged.txt"), "keep")
  bridge_fixture(@core.join_path(save, "changed.txt"), "before")
  bridge_fixture(@core.join_path(outside, "secret.txt"), "outside-secret")
  @fs.symlink(
    target=@core.join_path(outside, "secret.txt"),
    @core.join_path(save, "link.txt"),
  ) catch {
    _ => ()
  }
  @fs.symlink(target=outside, @core.join_path(save, "linkdir")) catch {
    _ => ()
  }
  // The picker returns the save folder for both purposes: the snapshot grant is
  // rooted there (the baseline for changed-since-snapshot) and the save grant uses
  // the same destination. No control file is rewritten while the bridge runs.
  let picker = bridge_picker_for(root, "picker.sh", Some(save), Some(save))
  with_bridge_server(Some(picker), default_bridge_limits(), async fn(
    app,
    port,
  ) {
    let token = app.token
    let json_ct = Some("application/json")
    let octet = Some("application/octet-stream")
    let baseline = bridge_http_call(
      port,
      "POST",
      "/grants",
      token=Some(token),
      content_type=json_ct,
      body=bridge_json_body("snapshot"),
    )
    @debug.assert_eq(baseline.status, 200)
    let baseline_id = match bridge_body_json(baseline) {
      @json.Json::Object(map) =>
        match map.get("grant_id") {
          Some(@json.Json::String(value)) => value
          _ => ""
        }
      _ => ""
    }
    bridge_check(
      bridge_body_text(baseline).contains("\"name\":\"save\""),
      "baseline snapshot is rooted at the save folder (status " +
      baseline.status.to_string() +
      "): " +
      bridge_body_text(baseline),
    )
    let save_created = bridge_http_call(
      port,
      "POST",
      "/grants",
      token=Some(token),
      content_type=json_ct,
      body=bridge_json_body("save"),
    )
    @debug.assert_eq(save_created.status, 200)
    let save_id = match bridge_body_json(save_created) {
      @json.Json::Object(map) =>
        match map.get("grant_id") {
          Some(@json.Json::String(value)) => value
          _ => ""
        }
      _ => ""
    }
    bridge_check(
      save_id.length() == 32,
      "save grant id missing (status " +
      save_created.status.to_string() +
      "): " +
      bridge_body_text(save_created),
    )
    // Change one baseline file after the snapshot: it is now changed-since-snapshot.
    bridge_fixture(@core.join_path(save, "changed.txt"), "after")
    // Plan: existing/changed/new/nested classification, no writes.
    let plan = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/plan",
      token=Some(token),
      content_type=json_ct,
      body=bridge_plan_body([
        "existing.txt", "changed.txt", "new.txt", "nested/out.txt",
      ]),
    )
    @debug.assert_eq(plan.status, 200)
    let plan_json = bridge_body_json(plan)
    @debug.assert_eq(bridge_json_strings(plan_json, "overwrites"), [
      "existing.txt", "changed.txt",
    ])
    @debug.assert_eq(bridge_json_strings(plan_json, "changed_since_snapshot"), [
      "changed.txt",
    ])
    @debug.assert_eq(bridge_json_bool(plan_json, "requires_confirmation"), true)
    let files = match plan_json {
      @json.Json::Object(map) =>
        match map.get("files") {
          Some(@json.Json::Array(items)) => items
          _ => []
        }
      _ => []
    }
    @debug.assert_eq(files.length(), 4)
    let expected_flags : Array[(Bool, Bool)] = [
      (true, false),
      (true, true),
      (false, false),
      (false, false),
    ]
    let mut file_index = 0
    while file_index < files.length() {
      let item = files[file_index]
      @debug.assert_eq(
        bridge_json_bool(item, "exists"),
        expected_flags[file_index].0,
      )
      @debug.assert_eq(
        bridge_json_bool(item, "changed_since_snapshot"),
        expected_flags[file_index].1,
      )
      file_index = file_index + 1
    }
    bridge_check(
      !(@fs.exists(@core.join_path(save, "new.txt")) catch { _ => false }) &&
      !(@fs.exists(@core.join_path(save, "nested")) catch { _ => false }),
      "plan writes nothing",
    )
    // Plan with only new paths requires no confirmation.
    let plan_clean = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/plan",
      token=Some(token),
      content_type=json_ct,
      body=bridge_plan_body(["fresh/file.txt"]),
    )
    @debug.assert_eq(plan_clean.status, 200)
    @debug.assert_eq(
      bridge_json_bool(bridge_body_json(plan_clean), "requires_confirmation"),
      false,
    )
    // Plan errors: bad bodies, duplicates, empty, too many, traversal, symlinks, dirs.
    for
      bad_body in [
        "[]", "{}", "{\"paths\":[]}", "{\"paths\":\"a\"}", "{\"paths\":[1]}", "{\"paths\":[\"a\",\"a\"]}",
        "{\"paths\":[\"../x\"]}", "{\"paths\":[\"/abs\"]}", "{\"paths\":[\"a\\\\b\"]}",
        "{\"paths\":[\"\"]}", "not json",
      ] {
      let response = bridge_http_call(
        port,
        "POST",
        "/grants/" + save_id + "/plan",
        token=Some(token),
        content_type=json_ct,
        body=bridge_bytes(bad_body),
      )
      @debug.assert_eq(response.status, 400)
    }
    let many : Array[String] = []
    let mut many_index = 0
    while many_index < 201 {
      many.push("f\{many_index}.txt")
      many_index = many_index + 1
    }
    let too_many = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/plan",
      token=Some(token),
      content_type=json_ct,
      body=bridge_plan_body(many),
    )
    @debug.assert_eq(too_many.status, 400)
    let plan_symlink = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/plan",
      token=Some(token),
      content_type=json_ct,
      body=bridge_plan_body(["link.txt"]),
    )
    @debug.assert_eq(plan_symlink.status, 400)
    @debug.assert_eq(
      bridge_json_error(plan_symlink),
      "refusing to write through a symlink: link.txt",
    )
    let plan_symlink_parent = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/plan",
      token=Some(token),
      content_type=json_ct,
      body=bridge_plan_body(["linkdir/out.txt"]),
    )
    @debug.assert_eq(plan_symlink_parent.status, 400)
    @debug.assert_eq(
      bridge_json_error(plan_symlink_parent),
      "refusing to write through a symlink: linkdir/out.txt",
    )
    let plan_dir = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/plan",
      token=Some(token),
      content_type=json_ct,
      body=bridge_plan_body(["direxists"]),
    )
    @debug.assert_eq(plan_dir.status, 409)
    let plan_unknown = bridge_http_call(
      port,
      "POST",
      "/grants/nope/plan",
      token=Some(token),
      content_type=json_ct,
      body=bridge_plan_body(["a"]),
    )
    @debug.assert_eq(plan_unknown.status, 404)
    let plan_snapshot = bridge_http_call(
      port,
      "POST",
      "/grants/" + baseline_id + "/plan",
      token=Some(token),
      content_type=json_ct,
      body=bridge_plan_body(["a"]),
    )
    @debug.assert_eq(plan_snapshot.status, 409)
    // Write a new file and a nested path: parents are created, bytes match, no temp files.
    let write_new = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=new.txt",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("new content"),
    )
    @debug.assert_eq(write_new.status, 200)
    let write_new_json = bridge_body_json(write_new)
    @debug.assert_eq(bridge_json_int(write_new_json, "bytes"), Some(11))
    @debug.assert_eq(bridge_json_bool(write_new_json, "overwritten"), false)
    @debug.assert_eq(
      @fs.read_text(@core.join_path(save, "new.txt")) catch {
        _ => ""
      },
      "new content",
    )
    let write_nested = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=nested%2Fout.txt",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("nested"),
    )
    @debug.assert_eq(write_nested.status, 200)
    @debug.assert_eq(
      @fs.read_text(@core.join_path(save, "nested/out.txt")) catch {
        _ => ""
      },
      "nested",
    )
    let write_zero = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=zero.bin",
      token=Some(token),
      content_type=octet,
      body=b"",
    )
    @debug.assert_eq(write_zero.status, 200)
    @debug.assert_eq(
      bridge_json_int(bridge_body_json(write_zero), "bytes"),
      Some(0),
    )
    bridge_check(
      (@fs.file_size(@core.join_path(save, "zero.bin")) catch { _ => 1L }) == 0L,
      "a zero-byte export writes an empty file",
    )
    // Existing target: 409 without confirm, overwrite with confirm=1.
    let no_confirm = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=existing.txt",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("new-old"),
    )
    @debug.assert_eq(no_confirm.status, 409)
    @debug.assert_eq(
      bridge_json_error(no_confirm),
      "file exists: existing.txt; set confirm=1 to overwrite",
    )
    @debug.assert_eq(
      bridge_json_strings(bridge_body_json(no_confirm), "conflicts"),
      ["existing.txt"],
    )
    @debug.assert_eq(
      bridge_json_strings(
        bridge_body_json(no_confirm),
        "changed_since_snapshot",
      ),
      [],
    )
    @debug.assert_eq(
      @fs.read_text(@core.join_path(save, "existing.txt")) catch {
        _ => ""
      },
      "old",
    )
    let overwrite = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=existing.txt&confirm=1",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("new-old"),
    )
    @debug.assert_eq(overwrite.status, 200)
    @debug.assert_eq(
      bridge_json_bool(bridge_body_json(overwrite), "overwritten"),
      true,
    )
    @debug.assert_eq(
      @fs.read_text(@core.join_path(save, "existing.txt")) catch {
        _ => ""
      },
      "new-old",
    )
    // Changed-since-snapshot: 409 without confirm (both list fields), 200 with confirm=1.
    let changed_no_confirm = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=changed.txt",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("after-write"),
    )
    @debug.assert_eq(changed_no_confirm.status, 409)
    @debug.assert_eq(
      bridge_json_strings(
        bridge_body_json(changed_no_confirm),
        "changed_since_snapshot",
      ),
      ["changed.txt"],
    )
    @debug.assert_eq(
      bridge_json_strings(bridge_body_json(changed_no_confirm), "conflicts"),
      ["changed.txt"],
    )
    @debug.assert_eq(
      @fs.read_text(@core.join_path(save, "changed.txt")) catch {
        _ => ""
      },
      "after",
    )
    let changed_confirm = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=changed.txt&confirm=1",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("after-write"),
    )
    @debug.assert_eq(changed_confirm.status, 200)
    @debug.assert_eq(
      @fs.read_text(@core.join_path(save, "changed.txt")) catch {
        _ => ""
      },
      "after-write",
    )
    // Re-planning now reports the overwritten file as changed from the baseline.
    let replan = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/plan",
      token=Some(token),
      content_type=json_ct,
      body=bridge_plan_body(["existing.txt"]),
    )
    @debug.assert_eq(
      bridge_json_strings(bridge_body_json(replan), "changed_since_snapshot"),
      ["existing.txt"],
    )
    // Export does not apply snapshot skip rules: the person chose these paths.
    let dot_env = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=.env",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("X=1"),
    )
    @debug.assert_eq(dot_env.status, 200)
    @debug.assert_eq(
      @fs.read_text(@core.join_path(save, ".env")) catch {
        _ => ""
      },
      "X=1",
    )
    let git_config = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=.git%2Fconfig",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("git"),
    )
    @debug.assert_eq(git_config.status, 200)
    // Content type: absent or octet-stream is accepted; JSON/other is 415.
    let no_ct = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=noct.txt",
      token=Some(token),
      body=bridge_bytes("no ct"),
    )
    @debug.assert_eq(no_ct.status, 200)
    let json_body = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=json.txt",
      token=Some(token),
      content_type=json_ct,
      body=bridge_bytes("{\"x\":1}"),
    )
    @debug.assert_eq(json_body.status, 415)
    let text_ct = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=text.txt",
      token=Some(token),
      content_type=Some("text/plain"),
      body=bridge_bytes("hi"),
    )
    @debug.assert_eq(text_ct.status, 415)
    bridge_check(
      !(@fs.exists(@core.join_path(save, "json.txt")) catch { _ => false }) &&
      !(@fs.exists(@core.join_path(save, "text.txt")) catch { _ => false }),
      "415 writes nothing",
    )
    // Query/path validation: bad confirm, traversal, missing path, symlinks, directory.
    for bad_query in ["path=trail.txt&confirm=2", "path=trail.txt&confirm=yes"] {
      let response = bridge_http_call(
        port,
        "POST",
        "/grants/" + save_id + "/files?" + bad_query,
        token=Some(token),
        content_type=octet,
        body=bridge_bytes("x"),
      )
      @debug.assert_eq(response.status, 400)
    }
    for
      bad_path in [
        "..%2Fescape.txt", "%2Fabs.txt", "a%5Cb.txt", "a%00b.txt", "a%2F%2Fb.txt",
        "",
      ] {
      let response = bridge_http_call(
        port,
        "POST",
        "/grants/" + save_id + "/files?path=" + bad_path,
        token=Some(token),
        content_type=octet,
        body=bridge_bytes("x"),
      )
      @debug.assert_eq(response.status, 400)
    }
    let no_path = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("x"),
    )
    @debug.assert_eq(no_path.status, 400)
    let symlink_target = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=link.txt&confirm=1",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("pwned"),
    )
    @debug.assert_eq(symlink_target.status, 400)
    @debug.assert_eq(
      bridge_json_error(symlink_target),
      "refusing to write through a symlink: link.txt",
    )
    let symlink_parent = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=linkdir%2Fout.txt&confirm=1",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("pwned"),
    )
    @debug.assert_eq(symlink_parent.status, 400)
    @debug.assert_eq(
      bridge_json_error(symlink_parent),
      "refusing to write through a symlink: linkdir/out.txt",
    )
    @debug.assert_eq(
      @fs.read_text(@core.join_path(outside, "secret.txt")) catch {
        _ => ""
      },
      "outside-secret",
    )
    bridge_check(
      !(@fs.exists(@core.join_path(outside, "out.txt")) catch { _ => false }),
      "a symlinked parent never receives a write",
    )
    let dir_target = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=direxists&confirm=1",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("x"),
    )
    @debug.assert_eq(dir_target.status, 409)
    let write_unknown = bridge_http_call(
      port,
      "POST",
      "/grants/nope/files?path=a.txt",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("x"),
    )
    @debug.assert_eq(write_unknown.status, 404)
    let write_snapshot = bridge_http_call(
      port,
      "POST",
      "/grants/" + baseline_id + "/files?path=a.txt",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("x"),
    )
    @debug.assert_eq(write_snapshot.status, 409)
    let write_missing_path = bridge_http_call(
      port,
      "POST",
      "/grants/" + save_id + "/files?path=a.txt&confirm=1",
      token=Some(token),
      content_type=octet,
      body=bridge_bytes("ok"),
    )
    @debug.assert_eq(write_missing_path.status, 200)
    // No temp file survives anywhere under the destination root.
    let leftovers = bridge_find_temp_files(save)
    @debug.assert_eq(leftovers, [])
  })
  @fs.remove(root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
}

///|
/// POSIX-only: the scripted host picker is a `/bin/sh` script (see bridge_write_picker).
#cfg(not(platform="windows"))
async test "bridge protocol: snapshot limits, raw upload limit, no picker and single picker" {
  // 1. Snapshot limits: max 1 file / 100 bytes / 5 bytes per file.
  let root = @fs.tmpdir(prefix="limes-bridge-limits-")
  let two_files = @core.join_path(root, "two")
  let one_big = @core.join_path(root, "big")
  bridge_mkdirp(two_files)
  bridge_mkdirp(one_big)
  bridge_fixture(@core.join_path(two_files, "a.txt"), "aaaa")
  bridge_fixture(@core.join_path(two_files, "b.txt"), "bbbb")
  bridge_fixture(@core.join_path(one_big, "big.txt"), "123456")
  let picker_ctrl = @core.join_path(root, "picker.ctrl")
  @fs.write_text(picker_ctrl, two_files) catch {
    _ => ()
  }
  let picker_two = bridge_write_picker(
    root,
    "picker.sh",
    "cat " + bridge_sh_quote(picker_ctrl),
  )
  with_bridge_server(
    Some(picker_two),
    { max_files: 1, max_bytes: 100, max_file_bytes: 5, },
    async fn(app, port) {
      let token = app.token
      let json_ct = Some("application/json")
      let over_files = bridge_http_call(
        port,
        "POST",
        "/grants",
        token=Some(token),
        content_type=json_ct,
        body=bridge_json_body("snapshot"),
      )
      @debug.assert_eq(over_files.status, 413)
      @debug.assert_eq(
        bridge_json_error(over_files),
        "folder snapshot is too large: 2 files / 8 bytes (bridge limit 1 files, 100 bytes; per file 5)",
      )
      @debug.assert_eq(app.grants.length(), 0)
      @fs.write_text(picker_ctrl, one_big) catch {
        _ => ()
      }
      let over_file = bridge_http_call(
        port,
        "POST",
        "/grants",
        token=Some(token),
        content_type=json_ct,
        body=bridge_json_body("snapshot"),
      )
      @debug.assert_eq(over_file.status, 413)
      @debug.assert_eq(
        bridge_json_error(over_file),
        "folder snapshot is too large: 1 files / 6 bytes (bridge limit 1 files, 100 bytes; per file 5)",
      )
      @debug.assert_eq(app.grants.length(), 0)
    },
  )
  // 2. Total-bytes limit (max 2 files? no: max 2 files, 6 bytes total, 10 per file).
  let bytes_root = @fs.tmpdir(prefix="limes-bridge-bytes-")
  let bytes_dir = @core.join_path(bytes_root, "dir")
  bridge_mkdirp(bytes_dir)
  bridge_fixture(@core.join_path(bytes_dir, "a.txt"), "aaaa")
  bridge_fixture(@core.join_path(bytes_dir, "b.txt"), "bbbb")
  let bytes_picker = bridge_picker_for(
    bytes_root,
    "picker.sh",
    Some(bytes_dir),
    None,
  )
  with_bridge_server(
    Some(bytes_picker),
    { max_files: 2, max_bytes: 6, max_file_bytes: 10, },
    async fn(app, port) {
      let token = app.token
      let response = bridge_http_call(
        port,
        "POST",
        "/grants",
        token=Some(token),
        content_type=Some("application/json"),
        body=bridge_json_body("snapshot"),
      )
      @debug.assert_eq(response.status, 413)
      @debug.assert_eq(
        bridge_json_error(response),
        "folder snapshot is too large: 2 files / 8 bytes (bridge limit 2 files, 6 bytes; per file 10)",
      )
      @debug.assert_eq(app.grants.length(), 0)
    },
  )
  // 3. Raw upload larger than the per-file limit -> 413, nothing written.
  let write_root = @fs.tmpdir(prefix="limes-bridge-write-limit-")
  let dest = @core.join_path(write_root, "dest")
  bridge_mkdirp(dest)
  let write_picker = bridge_picker_for(
    write_root,
    "picker.sh",
    None,
    Some(dest),
  )
  with_bridge_server(
    Some(write_picker),
    { max_files: 10, max_bytes: 100, max_file_bytes: 5, },
    async fn(app, port) {
      let token = app.token
      let created = bridge_http_call(
        port,
        "POST",
        "/grants",
        token=Some(token),
        content_type=Some("application/json"),
        body=bridge_json_body("save"),
      )
      let save_id = match bridge_body_json(created) {
        @json.Json::Object(map) =>
          match map.get("grant_id") {
            Some(@json.Json::String(value)) => value
            _ => ""
          }
        _ => ""
      }
      let too_big = bridge_http_call(
        port,
        "POST",
        "/grants/" + save_id + "/files?path=big.bin",
        token=Some(token),
        content_type=Some("application/octet-stream"),
        body=bridge_bytes("123456"),
      )
      @debug.assert_eq(too_big.status, 413)
      bridge_check(
        !(@fs.exists(@core.join_path(dest, "big.bin")) catch { _ => false }),
        "413 writes nothing",
      )
      // A body at the limit is accepted.
      let at_limit = bridge_http_call(
        port,
        "POST",
        "/grants/" + save_id + "/files?path=ok.bin",
        token=Some(token),
        content_type=Some("application/octet-stream"),
        body=bridge_bytes("12345"),
      )
      @debug.assert_eq(at_limit.status, 200)
    },
  )
  // 4. No picker: zenity and kdialog both missing -> 503 with the contract message.
  let no_picker_runner : PickerRunner = async fn(
    _program : String,
    _args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    Err("No such file or directory")
  }
  with_bridge_server_runner(None, default_bridge_limits(), no_picker_runner, async fn(
    app,
    port,
  ) {
    let token = app.token
    let response = bridge_http_call(
      port,
      "POST",
      "/grants",
      token=Some(token),
      content_type=Some("application/json"),
      body=bridge_json_body("snapshot"),
    )
    @debug.assert_eq(response.status, 503)
    @debug.assert_eq(
      bridge_json_error(response),
      "no native folder picker available on this host (install zenity or kdialog, or set LIMES_HOST_BRIDGE_PICKER)",
    )
    @debug.assert_eq(app.grants.length(), 0)
  })
  // 5. A picker that fails to run -> 503; one picker at a time -> concurrent 409.
  let slow_root = @fs.tmpdir(prefix="limes-bridge-slow-")
  let slow_dir = @core.join_path(slow_root, "dir")
  bridge_mkdirp(slow_dir)
  bridge_fixture(@core.join_path(slow_dir, "a.txt"), "a")
  let slow_picker = bridge_write_picker(
    slow_root,
    "slow.sh",
    "sleep 0.4\nprintf '%s\\n' " + bridge_sh_quote(slow_dir),
  )
  let timeout_runner : PickerRunner = async fn(
    _program : String,
    _args : Array[String],
    _env : Map[String, String],
    _timeout : Int32?,
  ) -> Result[@launcher.CommandOutput, String] {
    let _ = @async.sleep(0)
    Err("command timed out after 600000ms")
  }
  with_bridge_server_runner(
    Some("whatever"),
    default_bridge_limits(),
    timeout_runner,
    async fn(app, port) {
      let token = app.token
      let failed = bridge_http_call(
        port,
        "POST",
        "/grants",
        token=Some(token),
        content_type=Some("application/json"),
        body=bridge_json_body("snapshot"),
      )
      @debug.assert_eq(failed.status, 503)
      bridge_check(
        bridge_json_error(failed).contains("folder picker failed to run"),
        "picker failure is a 503 fact: " + bridge_json_error(failed),
      )
      @debug.assert_eq(app.grants.length(), 0)
    },
  )
  with_bridge_server(Some(slow_picker), default_bridge_limits(), async fn(
    app,
    port,
  ) {
    let token = app.token
    let first_results : Array[BridgeRawResponse] = []
    let second_results : Array[BridgeRawResponse] = []
    @async.with_task_group(async fn(group) {
      group.spawn_bg(async fn() {
        let response = bridge_http_call(
          port,
          "POST",
          "/grants",
          token=Some(token),
          content_type=Some("application/json"),
          body=bridge_json_body("snapshot"),
        )
        first_results.push(response)
      })
      bridge_sleep_ms(100)
      group.spawn_bg(async fn() {
        let response = bridge_http_call(
          port,
          "POST",
          "/grants",
          token=Some(token),
          content_type=Some("application/json"),
          body=bridge_json_body("snapshot"),
        )
        second_results.push(response)
      })
    })
    @debug.assert_eq(first_results.length(), 1)
    @debug.assert_eq(second_results.length(), 1)
    @debug.assert_eq(first_results[0].status, 200)
    @debug.assert_eq(second_results[0].status, 409)
    @debug.assert_eq(
      bridge_json_error(second_results[0]),
      "a folder picker is already open",
    )
    @debug.assert_eq(app.grants.length(), 1)
    // Once the first picker closed, the next request can open one again.
    let third = bridge_http_call(
      port,
      "POST",
      "/grants",
      token=Some(token),
      content_type=Some("application/json"),
      body=bridge_json_body("snapshot"),
    )
    @debug.assert_eq(third.status, 200)
    @debug.assert_eq(app.grants.length(), 2)
  })
  @fs.remove(root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
  @fs.remove(bytes_root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
  @fs.remove(write_root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
  @fs.remove(slow_root, recursive=true, allow_missing=true) catch {
    _ => ()
  }
}
