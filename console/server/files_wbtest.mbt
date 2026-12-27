///|
/// Session file surface tests: exact route matching and Allow/405/401 for the new routes,
/// `/api/host` capability, the streamed two-step upload, create-with-sources (grant,
/// materialization, replay, rollback), sources/workspace/diff, artifacts and the audit rows.
/// Everything runs over real loopback TCP against temp homes; no Docker or real launcher.

// --- helpers ------------------------------------------------------------------------------

///|
/// The env-sensitive file tests serialize on this lock: MoonBit runs up to ten async
/// tests of one package concurrently in one process, and `FileLimits::from_env_default`
/// reads process env, so a test that sets `LIMES_MAX_*` must not overlap another file test.
let files_test_lock : @async.Mutex = @async.Mutex::Mutex()

///|
async fn files_lock() -> Unit {
  files_test_lock.acquire()
}

///|
fn files_unlock() -> Unit {
  files_test_lock.release()
}

///|
/// The host bridge token used by the `/api/host` tests: 64 lower-case hex characters.
const BRIDGE_TOKEN : String = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

///|
/// The loopback origin the host entry passes as `LIMES_HOST_BRIDGE_URL`.
const BRIDGE_URL : String = "http://127.0.0.1:18992"

///|
fn files_socket_config(home : String, key_file : String) -> @core.Config {
  config_socket(home, key_file, "docker")
}

///|
/// A socket-launcher config (so `files` is true) with the local host bridge pair read from
/// its two environment variables, as the local host entry passes them.
fn files_bridge_config(
  home : String,
  key_file : String,
  url : String,
  bridge_token : String,
) -> @core.Config {
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(TOKEN)
      "LIMES_UI_DIST" => Some(home + "/ui-dist")
      "LIMES_LAUNCHER" => Some("socket")
      "LIMES_LAUNCHER_PROFILE" => Some("docker")
      "LIMES_PROVIDER_KEY_FILE" => Some(key_file)
      "LIMES_LAUNCHER_HOST_HOME" => Some(home)
      "LIMES_HOST_BRIDGE_URL" => Some(url)
      "LIMES_HOST_BRIDGE_TOKEN" => Some(bridge_token)
      _ => None
    }
  }
  match @core.Config::from_source(get, Some(home)) {
    Ok(config) => config
    Err(error) => abort("config: " + error)
  }
}

///|
fn files_k8s_config(
  home : String,
  key_file : String,
  state_pvc : String?,
) -> @core.Config {
  let get = fn(name : String) -> String? {
    match name {
      "LIMES_CONSOLE_TOKEN" => Some(TOKEN)
      "LIMES_UI_DIST" => Some(home + "/ui-dist")
      "LIMES_LAUNCHER" => Some("k8s")
      "LIMES_LAUNCHER_CMD" => Some(home + "/kubectl")
      "LIMES_PROVIDER_KEY_FILE" => Some(key_file)
      "LIMES_LAUNCHER_NAMESPACE" => Some("limes")
      "LIMES_LAUNCHER_STATE_PVC" =>
        match state_pvc {
          Some(value) => Some(value)
          None => None
        }
      _ => None
    }
  }
  match @core.Config::from_source(get, Some(home)) {
    Ok(config) => config
    Err(error) => abort("config: " + error)
  }
}

///|
fn files_path(home : String, rel : String) -> String {
  @core.join_path(home, rel)
}

///|
async fn files_exists(path : String) -> Bool {
  @fs.exists(path) catch {
    _ => false
  }
}

///|
/// A session directory and its working copy with a couple of files; no launch record, so
/// the session is not running and its workspace root is the working copy.
async fn files_seed_session(home : String, session : String) -> Unit {
  @fs.mkdir(
    files_path(home, "sessions/" + session),
    recursive=true,
    allow_existing=true,
  )
  write_at(
    files_path(home, "ephemeral/" + session + "/work/hello.txt"),
    "hello\n",
  )
  write_at(
    files_path(home, "ephemeral/" + session + "/work/notes.txt"),
    "some notes\n",
  )
  write_at(
    files_path(home, "ephemeral/" + session + "/work/outputs/report.md"),
    "# Report\n",
  )
  write_at(
    files_path(home, "ephemeral/" + session + "/work/scripts/run.sh"),
    "#!/bin/sh\necho hi\n",
  )
  write_at(
    files_path(home, "ephemeral/" + session + "/work/skipme/node_modules/x.js"),
    "x",
  )
  write_at(
    files_path(home, "ephemeral/" + session + "/work/.git/config"),
    "[core]",
  )
  // The host writes the diff next to the work copy, not inside it.
  write_at(
    files_path(home, "ephemeral/" + session + "/workspace.diff"),
    "diff --git a/hello.txt b/hello.txt\n--- a/hello.txt\n+++ b/hello.txt\n@@ -1 +1 @@\n-hi\n+hello\n",
  )
}

///|
/// Append one raw launch record to `<home>/console.db`.
fn files_append_launch(home : String, record_json : String) -> Unit {
  match @db.append_launch(home, record_json) {
    Ok(_) => ()
    Err(error) => abort("could not append the launch record: " + error)
  }
}

///|
fn files_write_launch(home : String, session : String, stopped : Bool) -> Unit {
  let stopped_field = if stopped { ",\"stopped_at\":150" } else { "" }
  let record = "{\"ts\":100,\"session\":\"" +
    session +
    "\",\"backend\":\"local\",\"task\":\"tidy the build\",\"containers\":[],\"owner\":\"operator\"" +
    stopped_field +
    "}"
  files_append_launch(home, record)
}

///|
/// Every `launches` row in append order (`[]` when the DB does not exist; never creates
/// the DB).
async fn files_launch_rows(home : String) -> Array[String] {
  if !files_exists(files_path(home, @db.control_db_file)) {
    return []
  }
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => abort("could not open the console DB: " + error)
  }
  defer db.close()
  match db.launch_log_json() {
    Ok(lines) => lines
    Err(error) => abort("could not read the launch rows: " + error)
  }
}

///|
fn files_db_mode(home : String, session : String) -> String? {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => abort("could not open the console DB: " + error)
  }
  defer db.close()
  match db.file_facts_mode(session) {
    Ok(mode) => mode
    Err(error) => abort("could not read the file facts mode: " + error)
  }
}

///|
fn files_db_sources(home : String, session : String) -> Array[@db.SourceRow] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => abort("could not open the console DB: " + error)
  }
  defer db.close()
  match db.list_sources(session) {
    Ok(rows) => rows
    Err(error) => abort("could not read the source rows: " + error)
  }
}

///|
fn files_db_artifacts(
  home : String,
  session : String,
) -> Array[@db.ArtifactRow] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => abort("could not open the console DB: " + error)
  }
  defer db.close()
  match db.list_artifacts(session) {
    Ok(rows) => rows
    Err(error) => abort("could not read the artifact rows: " + error)
  }
}

///|
fn files_sha256(text : String) -> String {
  @launcher.sha256_hex(@utf8.encode(text))
}

///|
/// Every `console_audit` row in append order.
fn files_audit_rows(home : String) -> Array[@db.AuditRow] {
  let db = match @db.open_control_db(home) {
    Ok(value) => value
    Err(error) => abort("could not open the console DB: " + error)
  }
  defer db.close()
  match db.list_audit() {
    Ok(value) => value
    Err(error) => abort("could not read the audit rows: " + error)
  }
}

///|
/// Whether the `console_audit` table has a row with this action, session and ok value.
fn files_audited(
  home : String,
  action : String,
  session : String,
  ok : Bool,
) -> Bool {
  for row in files_audit_rows(home) {
    if row.action == action && row.session == session && row.ok == ok {
      return true
    }
  }
  false
}

///|
/// The 413/415/404 JSON error message from a response.
fn files_error(resp : Resp) -> String {
  field_string(as_object(parse_json(resp.body)), "error")
}

// --- route matching ------------------------------------------------------------------------

///|
test "match_route covers the session file surface exactly" {
  let uploads = match_route("/api/uploads")
  assert_true(uploads.kind is Uploads)
  assert_eq(uploads.allow, "POST")
  let upload_content = match_route("/api/uploads/up_abc123/content")
  assert_true(upload_content.kind is UploadContent)
  assert_eq(upload_content.raw_id, "up_abc123")
  assert_eq(upload_content.allow, "PUT")
  let upload_detail = match_route("/api/uploads/up_abc123")
  assert_true(upload_detail.kind is UploadDetail)
  assert_eq(upload_detail.raw_id, "up_abc123")
  assert_eq(upload_detail.allow, "DELETE")
  let host = match_route("/api/host")
  assert_true(host.kind is Host)
  assert_eq(host.allow, "GET,HEAD")

  let sources = match_route("/api/sessions/demo/sources")
  assert_true(sources.kind is SessionSources)
  assert_eq(sources.raw_id, "demo")
  assert_eq(sources.allow, "GET,HEAD")
  let source_content = match_route("/api/sessions/demo/sources/src_1/content")
  assert_true(source_content.kind is SessionSourceContent)
  assert_eq(source_content.raw_id, "demo")
  assert_eq(source_content.raw_sid, "src_1")
  let workspace = match_route("/api/sessions/demo/workspace")
  assert_true(workspace.kind is SessionWorkspace)
  let workspace_file = match_route("/api/sessions/demo/workspace/file")
  assert_true(workspace_file.kind is SessionWorkspaceFile)
  let diff = match_route("/api/sessions/demo/diff")
  assert_true(diff.kind is SessionDiff)
  let artifacts = match_route("/api/sessions/demo/artifacts")
  assert_true(artifacts.kind is SessionArtifacts)
  assert_eq(artifacts.allow, "GET,HEAD,POST")
  let artifact = match_route("/api/sessions/demo/artifacts/art_9")
  assert_true(artifact.kind is SessionArtifactDetail)
  assert_eq(artifact.raw_aid, "art_9")
  let preview = match_route("/api/sessions/demo/artifacts/art_9/preview")
  assert_true(preview.kind is SessionArtifactPreview)
  assert_eq(preview.raw_aid, "art_9")

  // Existing session routes keep winning over the new suffixes.
  assert_true(match_route("/api/sessions/demo").kind is SessionDetail)
  assert_true(match_route("/api/sessions/demo/events").kind is SessionEvents)
  assert_true(match_route("/api/sessions/demo/stop").kind is SessionStop)
  // Empty session id matches the suffixed routes (matchit behaviour), then fails id
  // validation in the handler as a 400.
  assert_true(match_route("/api/sessions//sources").kind is SessionSources)
  // Trailing slashes, extra segments and unknown suffixes stay on the GET/HEAD catch-all.
  for
    path in [
      "/api/uploads/", "/api/uploads/up_1/", "/api/uploads/up_1/content/", "/api/uploads/up_1/extra",
      "/api/uploads/a/b/content", "/api/sessions/demo/sources/", "/api/sessions/demo/sources/src_1/content/",
      "/api/sessions/demo/sources/src_1", "/api/sessions/demo/sources/src_1/extra",
      "/api/sessions/demo/workspace/", "/api/sessions/demo/workspace/file/", "/api/sessions/demo/diff/",
      "/api/sessions/demo/artifacts/", "/api/sessions/demo/artifacts/a/b", "/api/sessions/demo/artifacts/a/preview/",
      "/api/host/",
    ] {
    assert_true(
      match_route(path).kind is Static,
      msg=path + " must fall to the catch-all",
    )
  }
  // The catch-all stays GET/HEAD: PUT is only allowed on upload content, POST only on the
  // collections and pin, DELETE only on session detail and upload detail.
  let content = match_route("/api/uploads/up_1/content")
  assert_eq(route_allows(content, @http.Put), true)
  assert_eq(route_allows(content, @http.Post), false)
  assert_eq(route_allows(content, @http.Get), false)
  assert_eq(route_allows(match_route("/api/uploads/up_1"), @http.Delete), true)
  assert_eq(route_allows(match_route("/api/uploads"), @http.Post), true)
  assert_eq(route_allows(match_route("/api/uploads"), @http.Get), false)
  assert_eq(
    route_allows(match_route("/api/sessions/x/artifacts"), @http.Post),
    true,
  )
  assert_eq(
    route_allows(match_route("/api/sessions/x/artifacts/a"), @http.Post),
    false,
  )
  assert_eq(
    route_allows(match_route("/api/sessions/x/sources"), @http.Put),
    false,
  )
}

// --- auth, 405 and Allow -------------------------------------------------------------------

///|
async test "file routes authenticate before 404/405 and carry exact Allow headers" {
  let home = new_home("limes-console-files-routes")
  let config = config_token(home)
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // No token: 401 on every new /api route, with the route's Allow on a wrong method.
    for
      path in [
        "/api/host", "/api/uploads", "/api/uploads/up_1", "/api/uploads/up_1/content",
        "/api/sessions/demo/sources", "/api/sessions/demo/sources/src_1/content",
        "/api/sessions/demo/workspace", "/api/sessions/demo/workspace/file", "/api/sessions/demo/diff",
        "/api/sessions/demo/artifacts", "/api/sessions/demo/artifacts/art_1", "/api/sessions/demo/artifacts/art_1/preview",
      ] {
      let unauth = request_ok(port, "GET", path, None, None, None)
      assert_eq(unauth.status, 401, msg=path)
      assert_eq(header_of(unauth, "www-authenticate"), "Bearer", msg=path)
    }
    let unauth_put = request_ok(
      port,
      "PUT",
      "/api/uploads/up_1/content",
      None,
      Some("application/octet-stream"),
      Some("x"),
    )
    assert_eq(unauth_put.status, 401)
    assert_eq(header_of(unauth_put, "www-authenticate"), "Bearer")
    let wrong = request_ok(port, "GET", "/api/host", Some("nope"), None, None)
    assert_eq(wrong.status, 401)

    // Wrong verb: 405 with the exact Allow and an empty body.
    for
      (verb, path, allow) in [
        ("GET", "/api/uploads", "POST"),
        ("HEAD", "/api/uploads", "POST"),
        ("PUT", "/api/uploads", "POST"),
        ("POST", "/api/uploads/up_1", "DELETE"),
        ("GET", "/api/uploads/up_1", "DELETE"),
        ("GET", "/api/uploads/up_1/content", "PUT"),
        ("POST", "/api/uploads/up_1/content", "PUT"),
        ("DELETE", "/api/uploads/up_1/content", "PUT"),
        ("POST", "/api/sessions/demo/sources", "GET,HEAD"),
        ("DELETE", "/api/sessions/demo/sources", "GET,HEAD"),
        ("POST", "/api/sessions/demo/sources/src_1/content", "GET,HEAD"),
        ("POST", "/api/sessions/demo/workspace", "GET,HEAD"),
        ("POST", "/api/sessions/demo/workspace/file", "GET,HEAD"),
        ("POST", "/api/sessions/demo/diff", "GET,HEAD"),
        ("DELETE", "/api/sessions/demo/artifacts", "GET,HEAD,POST"),
        ("PUT", "/api/sessions/demo/artifacts", "GET,HEAD,POST"),
        ("POST", "/api/sessions/demo/artifacts/art_1", "GET,HEAD"),
        ("POST", "/api/sessions/demo/artifacts/art_1/preview", "GET,HEAD"),
        ("POST", "/api/host", "GET,HEAD"),
        ("DELETE", "/api/host", "GET,HEAD"),
      ] {
      let response = request_ok(port, verb, path, token, None, None)
      assert_eq(response.status, 405, msg=verb + " " + path)
      assert_eq(header_of(response, "allow"), allow, msg=verb + " " + path)
      assert_eq(response.body, "", msg=verb + " " + path)
    }
    // PUT is not silently accepted on the session collection or detail.
    let put_sessions = request_ok(
      port,
      "PUT",
      "/api/sessions",
      token,
      None,
      None,
    )
    assert_eq(put_sessions.status, 405)
    assert_eq(header_of(put_sessions, "allow"), "GET,HEAD,POST")

    // Trailing slashes and unknown suffixes are the GET/HEAD catch-all: GET -> 404 JSON,
    // POST/DELETE -> 405 Allow GET,HEAD (never a silent redirect or a matched route).
    for
      path in [
        "/api/uploads/", "/api/sessions/demo/sources/", "/api/sessions/demo/workspace/file/",
        "/api/sessions/demo/artifacts/", "/api/sessions/demo/sources/src_1/extra",
        "/api/host/",
      ] {
      let get = request_ok(port, "GET", path, token, None, None)
      assert_eq(get.status, 404, msg="GET " + path)
      let post = request_ok(port, "POST", path, token, None, None)
      assert_eq(post.status, 405, msg="POST " + path)
      assert_eq(header_of(post, "allow"), "GET,HEAD", msg="POST " + path)
      let del = request_ok(port, "DELETE", path, token, None, None)
      assert_eq(del.status, 405, msg="DELETE " + path)
      assert_eq(header_of(del, "allow"), "GET,HEAD", msg="DELETE " + path)
    }
    // A malformed percent-encoded parameter is the adapter's plain-text 400.
    let bad = request_ok(
      port,
      "GET",
      "/api/sessions/%FF/sources",
      token,
      None,
      None,
    )
    assert_eq(bad.status, 400)
    assert_true(bad.body.contains("Invalid URL"))
    let bad_upload = request_ok(
      port,
      "DELETE",
      "/api/uploads/%FF",
      token,
      None,
      None,
    )
    assert_eq(bad_upload.status, 400)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

// --- /api/host capability ------------------------------------------------------------------

///|
async test "GET /api/host reports files=true only for socket or k8s with a state claim" {
  let home = new_home("limes-console-files-host")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let token = Some(TOKEN)
  let check = async fn(config : @core.Config, expected : Bool) -> Unit {
    with_configured_app(config, @launcher.Launcher::Noop, port => {
      let response = request_ok(port, "GET", "/api/host", token, None, None)
      assert_eq(response.status, 200, msg=response.body)
      assert_eq(header_of(response, "content-type"), "application/json")
      let body = as_object(parse_json(response.body))
      assert_eq(field_bool(body, "files"), expected, msg=response.body)
      assert_true(field_is_null(body, "host_bridge"))
      assert_eq(
        response.body,
        "{\"files\":" +
        (if expected { "true" } else { "false" }) +
        ",\"host_bridge\":null}",
      )
      let head = request_ok(port, "HEAD", "/api/host", token, None, None)
      assert_eq(head.status, 200)
      assert_eq(head.body, "")
    })
  }
  // The socket launcher shares the state root with the session containers.
  check(files_socket_config(home, key_file), true)
  // Kubernetes shares it only through an explicit state claim.
  check(files_k8s_config(home, key_file, None), false)
  check(files_k8s_config(home, key_file, Some("limes-state")), true)
  // The read-only default and the legacy local launcher report false.
  check(config_token(home), false)
  check(
    config_local(home, home + "/fake-podman/bin/podman", key_file, 0UL),
    false,
  )
  // With the shared claim, uploads are accepted on Kubernetes too.
  with_configured_app(
    files_k8s_config(home, key_file, Some("limes-state")),
    @launcher.Launcher::Noop,
    port => {
      let begin = files_begin_upload(port, "k8s.txt", 3, None)
      assert_eq(begin.status, 201, msg=begin.body)
    },
  )
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "GET /api/host reports the host bridge only when configured, and never leaks it" {
  let home = new_home("limes-console-files-bridge")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let token = Some(TOKEN)
  let bridge_json = "{\"url\":\"" +
    BRIDGE_URL +
    "\",\"token\":\"" +
    BRIDGE_TOKEN +
    "\"}"
  let config = files_bridge_config(home, key_file, BRIDGE_URL, BRIDGE_TOKEN)
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    // Authenticated GET: files stays true and the bridge object carries the exact origin
    // and token, in that order.
    let response = request_ok(port, "GET", "/api/host", token, None, None)
    assert_eq(response.status, 200, msg=response.body)
    assert_eq(header_of(response, "content-type"), "application/json")
    let expected = "{\"files\":true,\"host_bridge\":" + bridge_json + "}"
    assert_eq(response.body, expected)
    let body = as_object(parse_json(response.body))
    assert_eq(field_bool(body, "files"), true)
    let bridge = as_object(
      match body.get("host_bridge") {
        Some(value) => value
        None => abort("missing host_bridge")
      },
    )
    assert_eq(field_string(bridge, "url"), BRIDGE_URL)
    assert_eq(field_string(bridge, "token"), BRIDGE_TOKEN)

    // HEAD keeps the status and has no body.
    let head = request_ok(port, "HEAD", "/api/host", token, None, None)
    assert_eq(head.status, 200)
    assert_eq(head.body, "")

    // Auth is still required, and the bridge token is not accepted as the console token.
    for bad_auth in [None, Some("nope"), Some(BRIDGE_TOKEN)] {
      let unauth = request_ok(port, "GET", "/api/host", bad_auth, None, None)
      assert_eq(unauth.status, 401)
      assert_eq(header_of(unauth, "www-authenticate"), "Bearer")
      assert_eq(unauth.body.contains(BRIDGE_TOKEN), false)
      assert_eq(unauth.body.contains(BRIDGE_URL), false)
    }

    // Wrong verbs stay 405 with Allow: GET,HEAD and an empty body.
    for verb in ["POST", "PUT", "DELETE"] {
      let wrong = request_ok(port, verb, "/api/host", token, None, None)
      assert_eq(wrong.status, 405, msg=verb)
      assert_eq(header_of(wrong, "allow"), "GET,HEAD")
      assert_eq(wrong.body, "")
    }

    // The bridge appears only in /api/host: not in /api/health, other route bodies, or
    // 404/405 errors.
    let health = request_ok(port, "GET", "/api/health", None, None, None)
    assert_eq(health.status, 200)
    assert_eq(health.body, "{\"ok\":true}")
    assert_eq(health.body.contains(BRIDGE_TOKEN), false)
    assert_eq(health.body.contains(BRIDGE_URL), false)
    let sessions = request_ok(port, "GET", "/api/sessions", token, None, None)
    assert_eq(sessions.status, 200, msg=sessions.body)
    assert_eq(sessions.body.contains(BRIDGE_TOKEN), false)
    assert_eq(sessions.body.contains(BRIDGE_URL), false)
    let missing = request_ok(
      port,
      "GET",
      "/api/sessions/nope",
      token,
      None,
      None,
    )
    assert_eq(missing.status, 404)
    assert_eq(missing.body.contains(BRIDGE_TOKEN), false)
    assert_eq(missing.body.contains(BRIDGE_URL), false)
    let no_route = request_ok(port, "GET", "/api/host/", token, None, None)
    assert_eq(no_route.status, 404)
    assert_eq(no_route.body.contains(BRIDGE_TOKEN), false)
    assert_eq(no_route.body.contains(BRIDGE_URL), false)
  })

  // The bridge does not change `files`: the read-only config reports files=false and still
  // exposes the bridge pair.
  let read_only = config_token(home)
  read_only.host_bridge_url = BRIDGE_URL
  read_only.host_bridge_token = BRIDGE_TOKEN
  with_configured_app(read_only, @launcher.Launcher::Noop, port => {
    let response = request_ok(port, "GET", "/api/host", token, None, None)
    assert_eq(response.status, 200, msg=response.body)
    assert_eq(
      response.body,
      "{\"files\":false,\"host_bridge\":" + bridge_json + "}",
    )
  })

  // A manually built half pair stays disabled instead of exposing an unusable bridge.
  let partial = config_token(home)
  partial.host_bridge_url = BRIDGE_URL
  with_configured_app(partial, @launcher.Launcher::Noop, port => {
    let response = request_ok(port, "GET", "/api/host", token, None, None)
    assert_eq(response.status, 200, msg=response.body)
    assert_eq(response.body, "{\"files\":false,\"host_bridge\":null}")
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

// --- uploads: the streaming two-step flow --------------------------------------------------

///|
async fn files_begin_upload(
  port : UInt16,
  name : String,
  size : Int64,
  sha256 : String?,
) -> Resp {
  let mut body = "{\"name\":" +
    @json.Json::string(name).stringify() +
    ",\"size\":" +
    size.to_string()
  match sha256 {
    Some(value) =>
      body += ",\"sha256\":" + @json.Json::string(value).stringify()
    None => ()
  }
  body += "}"
  request_ok(
    port,
    "POST",
    "/api/uploads",
    Some(TOKEN),
    Some("application/json"),
    Some(body),
  )
}

///|
async fn files_begin_id(
  port : UInt16,
  name : String,
  size : Int64,
  sha256 : String?,
) -> String {
  let begin = files_begin_upload(port, name, size, sha256)
  assert_eq(begin.status, 201, msg=begin.body)
  field_string(as_object(parse_json(begin.body)), "upload_id")
}

///|
async fn files_upload_text(
  port : UInt16,
  name : String,
  text : String,
) -> String {
  let begin = files_begin_upload(port, name, text.length().to_int64(), None)
  assert_eq(begin.status, 201, msg=begin.body)
  let ticket = as_object(parse_json(begin.body))
  let upload_id = field_string(ticket, "upload_id")
  let put = request_ok(
    port,
    "PUT",
    "/api/uploads/" + upload_id + "/content",
    Some(TOKEN),
    Some("application/octet-stream"),
    Some(text),
  )
  assert_eq(put.status, 200, msg=put.body)
  upload_id
}

///|
async test "uploads stream bytes, enforce limits and hash, and delete cleanly" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-files-upload")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let config = files_socket_config(home, key_file)
  let token = Some(TOKEN)
  with_configured_app(config, @launcher.Launcher::Noop, port => {
    // Begin: direct ticket shape, expires in the future.
    let begin = files_begin_upload(port, "docs/note.txt", 11, None)
    assert_eq(begin.status, 201, msg=begin.body)
    let ticket = as_object(parse_json(begin.body))
    let upload_id = field_string(ticket, "upload_id")
    assert_true(upload_id.has_prefix("up_"))
    assert_eq(field_string(ticket, "name"), "docs/note.txt")
    assert_eq(field_int(ticket, "size"), 11)
    assert_eq(field_int(ticket, "expires_at") > 0, true)
    assert_true(!ticket.contains("created_at"))
    // A malformed relative name, a missing size, a negative/fractional size and a bad
    // hash are refused at begin (400), before any byte moves.
    for
      body in [
        "{\"name\":\"../evil.txt\",\"size\":1}", "{\"name\":\"a//b.txt\",\"size\":1}",
        "{\"name\":\"C:\\\\evil.txt\",\"size\":1}", "{\"name\":\"ok.txt\"}", "{\"name\":\"ok.txt\",\"size\":-1}",
        "{\"name\":\"ok.txt\",\"size\":1.5}", "{\"name\":\"ok.txt\",\"size\":\"1\"}",
        "{\"name\":\"ok.txt\",\"size\":1,\"sha256\":\"abc\"}", "{\"size\":1}",
      ] {
      let response = request_ok(
        port,
        "POST",
        "/api/uploads",
        token,
        Some("application/json"),
        Some(body),
      )
      assert_eq(response.status, 400, msg=body + " -> " + response.body)
    }
    // JSON content type is required for begin.
    let wrong_ct = request_ok(
      port,
      "POST",
      "/api/uploads",
      token,
      Some("text/plain"),
      Some("{\"name\":\"a.txt\",\"size\":1}"),
    )
    assert_eq(wrong_ct.status, 400)
    // A file larger than max_upload_bytes is refused before staging.
    let oversized = files_begin_upload(port, "big.bin", 33554433, None)
    assert_eq(oversized.status, 413, msg=oversized.body)
    assert_true(files_error(oversized).contains("LIMES_MAX_UPLOAD_BYTES"))

    // PUT: absent Content-Type is accepted, bytes are checked against size, the finish
    // body carries the actual sha256 and complete state.
    let put0 = request_ok(
      port,
      "PUT",
      "/api/uploads/" + upload_id + "/content",
      token,
      None,
      Some("hello world"),
    )
    assert_eq(put0.status, 200, msg=put0.body)
    let info = as_object(parse_json(put0.body))
    assert_eq(field_string(info, "upload_id"), upload_id)
    assert_eq(field_string(info, "state"), "complete")
    assert_eq(field_int(info, "size"), 11)
    assert_eq(field_int(info, "bytes"), 11)
    assert_eq(field_string(info, "sha256"), files_sha256("hello world"))
    assert_eq(
      field_string(info, "sha256"),
      "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9",
    )
    assert_true(field_int(info, "created_at") > 0)
    // Finishing again is a conflict, not a second append.
    let again = request_ok(
      port,
      "PUT",
      "/api/uploads/" + upload_id + "/content",
      token,
      Some("application/octet-stream"),
      Some("hello world"),
    )
    assert_eq(again.status, 409, msg=again.body)
    assert_true(files_error(again).contains("already complete"))

    // Unknown id: 404 PUT, 204 idempotent DELETE.
    let missing = request_ok(
      port,
      "PUT",
      "/api/uploads/up_000000000000000000000000/content",
      token,
      Some("application/octet-stream"),
      Some("x"),
    )
    assert_eq(missing.status, 404)
    let missing_delete = request_ok(
      port,
      "DELETE",
      "/api/uploads/up_000000000000000000000000",
      token,
      None,
      None,
    )
    assert_eq(missing_delete.status, 204)
    assert_eq(missing_delete.body, "")
    // A malformed id is a 400 on PUT and DELETE.
    let bad_id = request_ok(
      port,
      "DELETE",
      "/api/uploads/UP-bad",
      token,
      None,
      None,
    )
    assert_eq(bad_id.status, 400)
    let bad_put = request_ok(
      port,
      "PUT",
      "/api/uploads/UP-bad/content",
      token,
      Some("application/octet-stream"),
      Some("x"),
    )
    assert_eq(bad_put.status, 400)

    // Overwrite / overflow: a body longer than the declared size is a 413 and the staging
    // is removed (a retry is a 404).
    let over_id = files_begin_id(port, "over.bin", 5, None)
    let over = request_ok(
      port,
      "PUT",
      "/api/uploads/" + over_id + "/content",
      token,
      Some("application/octet-stream"),
      Some("123456"),
    )
    assert_eq(over.status, 413, msg=over.body)
    assert_true(files_error(over).contains("5 bytes"), msg=over.body)
    let gone = files_exists(files_path(home, "uploads/" + over_id))
    assert_true(!gone)
    let over_retry = request_ok(
      port,
      "PUT",
      "/api/uploads/" + over_id + "/content",
      token,
      Some("application/octet-stream"),
      Some("12345"),
    )
    assert_eq(over_retry.status, 404)

    // Short body (EOF before size) is a 400 and removes staging.
    let short_id = files_begin_id(port, "short.bin", 5, None)
    let short = request_ok(
      port,
      "PUT",
      "/api/uploads/" + short_id + "/content",
      token,
      Some("application/octet-stream"),
      Some("abc"),
    )
    assert_eq(short.status, 400, msg=short.body)
    assert_true(files_error(short).contains("start a new upload"))
    let gone = files_exists(files_path(home, "uploads/" + short_id))
    assert_true(!gone)

    // Hash mismatch: 400 and staging removed.
    let hash_id = files_begin_id(
      port,
      "hash.bin",
      5,
      Some(files_sha256("hello")),
    )
    let mismatch = request_ok(
      port,
      "PUT",
      "/api/uploads/" + hash_id + "/content",
      token,
      Some("application/octet-stream"),
      Some("world"),
    )
    assert_eq(mismatch.status, 400, msg=mismatch.body)
    assert_true(
      files_error(mismatch).contains("sha256") ||
      files_error(mismatch).contains("hash"),
    )
    let gone = files_exists(files_path(home, "uploads/" + hash_id))
    assert_true(!gone)

    // A matching declared hash completes.
    let good_hash_id = files_begin_id(
      port,
      "hash-ok.bin",
      5,
      Some(files_sha256("hello")),
    )
    let good_hash = request_ok(
      port,
      "PUT",
      "/api/uploads/" + good_hash_id + "/content",
      token,
      Some("application/octet-stream"),
      Some("hello"),
    )
    assert_eq(good_hash.status, 200, msg=good_hash.body)

    // Wrong content type is 415 and leaves the staging pending: the client can retry the
    // PUT with application/octet-stream.
    let ct_id = files_begin_id(port, "ct.bin", 2, None)
    let wrong = request_ok(
      port,
      "PUT",
      "/api/uploads/" + ct_id + "/content",
      token,
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(wrong.status, 415, msg=wrong.body)
    let retry = request_ok(
      port,
      "PUT",
      "/api/uploads/" + ct_id + "/content",
      token,
      Some("application/octet-stream"),
      Some("ok"),
    )
    assert_eq(retry.status, 200, msg=retry.body)
    // DELETE removes a completed staged upload (204, idempotent).
    let del = request_ok(
      port,
      "DELETE",
      "/api/uploads/" + ct_id,
      token,
      None,
      None,
    )
    assert_eq(del.status, 204)
    assert_eq(del.body, "")
    let gone = files_exists(files_path(home, "uploads/" + ct_id))
    assert_true(!gone)

    // An upload with no Content-Length and no bytes is the zero-byte upload.
    let zero_id = files_begin_id(port, "empty.txt", 0, None)
    let zero = request_ok(
      port,
      "PUT",
      "/api/uploads/" + zero_id + "/content",
      token,
      None,
      None,
    )
    assert_eq(zero.status, 200, msg=zero.body)
    assert_eq(field_int(as_object(parse_json(zero.body)), "bytes"), 0)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "an upload larger than the 64 KiB JSON cap streams and finishes" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-files-upload-big")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  with_configured_app(
    files_socket_config(home, key_file),
    @launcher.Launcher::Noop,
    port => {
      let token = Some(TOKEN)
      // 70 KiB + 3 bytes: past the 64 KiB JSON field cap, so it can only travel through the
      // raw streaming PUT (not the JSON reader).
      let body = "a".repeat(70 * 1024) + "end"
      let size = body.length().to_int64()
      let begin = files_begin_upload(
        port,
        "big.txt",
        size,
        Some(files_sha256(body)),
      )
      assert_eq(begin.status, 201, msg=begin.body)
      let upload_id = field_string(
        as_object(parse_json(begin.body)),
        "upload_id",
      )
      let put = request_ok(
        port,
        "PUT",
        "/api/uploads/" + upload_id + "/content",
        token,
        Some("application/octet-stream"),
        Some(body),
      )
      assert_eq(put.status, 200, msg=put.body)
      let info = as_object(parse_json(put.body))
      assert_eq(field_int(info, "size"), body.length())
      assert_eq(field_int(info, "bytes"), body.length())
      assert_eq(field_string(info, "sha256"), files_sha256(body))
      assert_eq(field_string(info, "state"), "complete")
    },
  )
  @fs.remove(home, recursive=true, allow_missing=true)
}

// --- upload limits from the environment ------------------------------------------------------

///|
async test "upload limits come from the environment and count against staged bytes" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-files-upload-limits")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let token = Some(TOKEN)
  with_configured_app(
    files_socket_config(home, key_file),
    @launcher.Launcher::Noop,
    port => {
      // LIMES_MAX_UPLOAD_BYTES bounds a single upload before any byte moves.
      @env.set_env_var("LIMES_MAX_UPLOAD_BYTES", "5")
      defer @env.unset_env_var("LIMES_MAX_UPLOAD_BYTES")
      let too_big = files_begin_upload(port, "big.bin", 6, None)
      assert_eq(too_big.status, 413, msg=too_big.body)
      assert_true(files_error(too_big).contains("LIMES_MAX_UPLOAD_BYTES"))
      let first = files_begin_upload(port, "small.bin", 5, None)
      assert_eq(first.status, 201, msg=first.body)
      let first_id = field_string(
        as_object(parse_json(first.body)),
        "upload_id",
      )

      // LIMES_MAX_SOURCES bounds the number of staged uploads (409).
      @env.set_env_var("LIMES_MAX_SOURCES", "1")
      defer @env.unset_env_var("LIMES_MAX_SOURCES")
      let second = files_begin_upload(port, "second.bin", 1, None)
      assert_eq(second.status, 409, msg=second.body)
      assert_true(files_error(second).contains("limit"), msg=second.body)
      let deleted = request_ok(
        port,
        "DELETE",
        "/api/uploads/" + first_id,
        token,
        None,
        None,
      )
      assert_eq(deleted.status, 204)
      @env.unset_env_var("LIMES_MAX_SOURCES")

      // LIMES_MAX_SESSION_SOURCE_BYTES bounds the staged total (413).
      @env.set_env_var("LIMES_MAX_SESSION_SOURCE_BYTES", "5")
      defer @env.unset_env_var("LIMES_MAX_SESSION_SOURCE_BYTES")
      let five = files_begin_upload(port, "five.bin", 5, None)
      assert_eq(five.status, 201, msg=five.body)
      let six = files_begin_upload(port, "six.bin", 1, None)
      assert_eq(six.status, 413, msg=six.body)
      assert_true(files_error(six).contains("limit"), msg=six.body)
    },
  )
  @env.unset_env_var("LIMES_MAX_UPLOAD_BYTES")
  @env.unset_env_var("LIMES_MAX_SOURCES")
  @env.unset_env_var("LIMES_MAX_SESSION_SOURCE_BYTES")
  @fs.remove(home, recursive=true, allow_missing=true)
}

// --- create with sources ---------------------------------------------------------------------

///|
async test "file sources are refused on a console without shared session storage" {
  let home = new_home("limes-console-files-unavailable")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let token = Some(TOKEN)
  // Kubernetes without LIMES_LAUNCHER_STATE_PVC and the legacy local launcher have
  // files=false: uploads and create-with-sources are refused with the capability message.
  for
    config in [
      files_k8s_config(home, key_file, None),
      config_local(home, home + "/fake-podman/bin/podman", key_file, 0UL),
    ] {
    with_configured_app(config, @launcher.Launcher::Noop, port => {
      let begin = request_ok(
        port,
        "POST",
        "/api/uploads",
        token,
        Some("application/json"),
        Some("{\"name\":\"a.txt\",\"size\":1}"),
      )
      assert_eq(begin.status, 400, msg=begin.body)
      assert_true(files_error(begin).contains("file sources"))
      let create = request_ok(
        port,
        "POST",
        "/api/sessions",
        token,
        Some("application/json"),
        Some(
          "{\"task\":\"read\",\"session\":\"no-files\",\"allow_shell\":true,\"sources\":[{\"kind\":\"upload\",\"upload_id\":\"up_000000000000000000000000\"}]}",
        ),
      )
      assert_eq(create.status, 400, msg=create.body)
      assert_true(files_error(create).contains("file sources"))
    })
  }
  // Kubernetes without the claim names the shared-storage variable in the refusal.
  with_configured_app(
    files_k8s_config(home, key_file, None),
    @launcher.Launcher::Noop,
    port => {
      let create = request_ok(
        port,
        "POST",
        "/api/sessions",
        token,
        Some("application/json"),
        Some(
          "{\"task\":\"read\",\"session\":\"no-files\",\"allow_shell\":true,\"sources\":[{\"kind\":\"upload\",\"upload_id\":\"up_000000000000000000000000\"}]}",
        ),
      )
      assert_true(
        files_error(create).contains("LIMES_LAUNCHER_STATE_PVC"),
        msg=create.body,
      )
    },
  )
  // The read-only default keeps its documented 501 for POST /api/sessions (before any
  // body parse), while uploads are still refused with the file capability message.
  with_configured_app(config_token(home), @launcher.Launcher::Noop, port => {
    let begin = request_ok(
      port,
      "POST",
      "/api/uploads",
      token,
      Some("application/json"),
      Some("{\"name\":\"a.txt\",\"size\":1}"),
    )
    assert_eq(begin.status, 400, msg=begin.body)
    let create = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"read\",\"session\":\"no-files\",\"allow_shell\":true,\"sources\":[{\"kind\":\"upload\",\"upload_id\":\"up_000000000000000000000000\"}]}",
      ),
    )
    assert_eq(create.status, 501, msg=create.body)
    assert_true(files_error(create).contains("LIMES_LAUNCHER=none"))
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
#cfg(not(platform="windows"))
async test "create with sources materializes the seed, requires shell, and replays" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-files-create")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let config = files_socket_config(home, key_file)
  let settings = launcher_settings_from(config)
  let calls : Array[String] = []
  let create_bodies : Array[String] = []
  let exchange = async fn(
    request : @launcher.SocketRequest,
  ) -> Result[@launcher.SocketResponse, String] {
    let _ = @async.sleep(0)
    calls.push(request.verb + " " + request.path)
    match request.body {
      Some(body) =>
        if request.verb == "POST" &&
          request.path.has_prefix("/containers/create?name=") {
          create_bodies.push(body)
        }
      None => ()
    }
    if request.verb == "GET" {
      if request.path.has_prefix("/images/") {
        return Ok(@launcher.SocketResponse::{ status: 200, body: "{}", })
      }
      if request.path.contains("/containers/") {
        return Ok(@launcher.SocketResponse::{
          status: 404,
          body: "{\"message\":\"no such container\"}",
        })
      }
    }
    if request.verb == "POST" &&
      request.path.has_prefix("/containers/create?name=") {
      if request.path.contains("gateway") {
        return Ok(@launcher.SocketResponse::{
          status: 201,
          body: "{\"Id\":\"gateway-id\"}",
        })
      }
      return Ok(@launcher.SocketResponse::{
        status: 201,
        body: "{\"Id\":\"agent-id\"}",
      })
    }
    if request.verb == "POST" && request.path.has_suffix("/start") {
      return Ok(@launcher.SocketResponse::{ status: 204, body: "", })
    }
    Ok(@launcher.SocketResponse::{ status: 500, body: "unexpected", })
  }
  let launcher = @launcher.Launcher::Socket(
    @launcher.SocketLauncher::with_exchange(
      settings,
      home,
      @core.join_path(home, "audit/usage.jsonl"),
      exchange,
    ),
  )
  with_configured_app(config, launcher, port => {
    let token = Some(TOKEN)
    let notes_id = files_upload_text(port, "notes.txt", "hello world")
    let plan_id = files_upload_text(port, "docs/plan.md", "# Plan\n")

    // Tool-first sessions cannot read files: refused with a clear message, no seed, no
    // container, and the uploads stay staged for a retry.
    let tool_first = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"read the notes\",\"session\":\"files-tool\",\"sources\":[{\"kind\":\"upload\",\"upload_id\":\"" +
        notes_id +
        "\"}]}",
      ),
    )
    assert_eq(tool_first.status, 400, msg=tool_first.body)
    let tool_error = files_error(tool_first)
    assert_true(tool_error.contains("allow_shell"), msg=tool_error)
    assert_true(tool_error.contains("Run commands"), msg=tool_error)
    let tool_ws = files_exists(files_path(home, "workspaces/files-tool"))
    assert_true(!tool_ws)
    assert_eq(calls.length(), 0)
    let notes_staged = files_exists(files_path(home, "uploads/" + notes_id))
    assert_true(notes_staged)

    // Unknown kind, unknown upload, malformed upload id, missing upload_id and a
    // pending upload are all 400s; nothing starts. (P1b supports "upload" and "git"; an
    // unknown kind names both.)
    let unsupported = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"read\",\"session\":\"files-svn\",\"allow_shell\":true,\"sources\":[{\"kind\":\"svn\",\"url\":\"https://example.com/x\"}]}",
      ),
    )
    assert_eq(unsupported.status, 400, msg=unsupported.body)
    assert_eq(
      files_error(unsupported),
      "sources[0]: sources kind \"svn\" is not supported; use \"upload\" or \"git\"",
    )
    let unknown = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"read\",\"session\":\"files-unknown\",\"allow_shell\":true,\"sources\":[{\"kind\":\"upload\",\"upload_id\":\"up_000000000000000000000000\"}]}",
      ),
    )
    assert_eq(unknown.status, 400, msg=unknown.body)
    assert_true(files_error(unknown).contains("no upload with id"))
    let bad_id = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"read\",\"session\":\"files-badid\",\"allow_shell\":true,\"sources\":[{\"kind\":\"upload\",\"upload_id\":\"nope\"}]}",
      ),
    )
    assert_eq(bad_id.status, 400, msg=bad_id.body)
    assert_true(files_error(bad_id).contains("upload id"))
    assert_true(files_error(bad_id).contains("sources[0]"))
    let no_id = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"read\",\"session\":\"files-noid\",\"allow_shell\":true,\"sources\":[{\"kind\":\"upload\"}]}",
      ),
    )
    assert_eq(no_id.status, 400, msg=no_id.body)
    assert_true(files_error(no_id).contains("upload_id is required"))
    let not_array = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"read\",\"session\":\"files-arr\",\"allow_shell\":true,\"sources\":{}}",
      ),
    )
    assert_eq(not_array.status, 400, msg=not_array.body)
    assert_true(files_error(not_array).contains("sources"))
    let pending_begin = files_begin_upload(port, "pending.txt", 3, None)
    let pending_id = field_string(
      as_object(parse_json(pending_begin.body)),
      "upload_id",
    )
    let pending = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"read\",\"session\":\"files-pending\",\"allow_shell\":true,\"sources\":[{\"kind\":\"upload\",\"upload_id\":\"" +
        pending_id +
        "\"}]}",
      ),
    )
    assert_eq(pending.status, 400, msg=pending.body)
    assert_true(files_error(pending).contains("still pending"))
    let no_launch = files_launch_rows(home).join("\n")
    assert_true(!no_launch.contains("files-tool"))
    assert_true(!no_launch.contains("files-unknown"))
    assert_true(!files_exists(files_path(home, "launches.jsonl")))
    assert_eq(calls.length(), 0)

    // Two uploads with the same target name conflict at create (409), after both finish.
    let dup_a = files_upload_text(port, "dup.txt", "first\n")
    let dup_b = files_upload_text(port, "dup.txt", "second\n")
    let dup = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"read\",\"session\":\"files-dup\",\"allow_shell\":true,\"sources\":[{\"kind\":\"upload\",\"upload_id\":\"" +
        dup_a +
        "\"},{\"kind\":\"upload\",\"upload_id\":\"" +
        dup_b +
        "\"}]}",
      ),
    )
    assert_eq(dup.status, 409, msg=dup.body)
    assert_true(files_error(dup).contains("duplicate source path"))
    let dup_ws = files_exists(files_path(home, "workspaces/files-dup"))
    assert_true(!dup_ws)

    // A valid create: seed + DB source rows + ephemeral copy, staging consumed, shell
    // grant and fsWrite reflected in LIMES_TOOL_GRANTS, audit attach ok.
    let create_body = "{\"task\":\"read the notes\",\"session\":\"files-demo\",\"allow_shell\":true,\"request_id\":\"req-files\",\"sources\":[{\"kind\":\"upload\",\"upload_id\":\"" +
      notes_id +
      "\"},{\"kind\":\"upload\",\"upload_id\":\"" +
      plan_id +
      "\"}]}"
    let created = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(create_body),
    )
    assert_eq(created.status, 201, msg=created.body)
    let handle = as_object(parse_json(created.body))
    assert_eq(field_string(handle, "session"), "files-demo")
    assert_eq(field_string(handle, "backend"), "local")
    assert_eq(
      field_string(handle, "session"),
      "files-demo",
      msg="the resolved id is the started session",
    )
    assert_true(!handle.contains("sources"))
    let containers = as_array(handle.get("containers").unwrap())
    assert_eq(containers.length(), 2)
    let seed_note = read_text_or_empty(
      files_path(home, "workspaces/files-demo/sources/notes.txt"),
    )
    assert_eq(seed_note, "hello world")
    let seed_plan = read_text_or_empty(
      files_path(home, "workspaces/files-demo/sources/docs/plan.md"),
    )
    assert_eq(seed_plan, "# Plan\n")
    // Host facts are rows in console.db; the legacy metadata files are not written and
    // the agent-writable session directory must not carry a copy.
    assert_eq(files_db_mode(home, "files-demo"), Some("files"))
    let source_rows = files_db_sources(home, "files-demo")
    assert_eq(source_rows.length(), 2)
    let mut saw_notes_row = false
    let mut saw_plan_row = false
    for row in source_rows {
      if row.path == "sources/notes.txt" && row.original_name == "notes.txt" {
        saw_notes_row = true
      }
      if row.path == "sources/docs/plan.md" &&
        row.original_name == "docs/plan.md" {
        saw_plan_row = true
      }
    }
    assert_true(saw_notes_row)
    assert_true(saw_plan_row)
    assert_true(
      !files_exists(files_path(home, "files/files-demo/sources.json")),
    )
    assert_true(
      !files_exists(files_path(home, "sessions/files-demo/sources.json")),
    )
    let notes_gone = files_exists(files_path(home, "uploads/" + notes_id))
    assert_true(!notes_gone)
    let plan_gone = files_exists(files_path(home, "uploads/" + plan_id))
    assert_true(!plan_gone)
    let work_note = read_text_or_empty(
      files_path(home, "ephemeral/files-demo/work/sources/notes.txt"),
    )
    assert_eq(work_note, "hello world")
    let started_calls = calls.length()
    assert_true(started_calls > 0)
    let mut saw_grants = false
    for body in create_bodies {
      if body.contains("LIMES_TOOL_GRANTS=") {
        saw_grants = true
        assert_true(
          body.contains("\\\"shell\\\":true"),
          msg="shell grant in LIMES_TOOL_GRANTS: " + body,
        )
        assert_true(
          body.contains("\\\"fsWrite\\\":true"),
          msg="fsWrite = allow_shell in LIMES_TOOL_GRANTS: " + body,
        )
      }
    }
    assert_true(saw_grants)
    let attach_ok = files_audited(home, "attach", "files-demo", true)
    assert_true(attach_ok)
    let launch_ok = files_audited(home, "launch", "files-demo", true)
    assert_true(launch_ok)

    // Replaying the same request_id returns the original handle marked replayed and does
    // not materialize again (the uploads are already consumed) or start containers.
    let replay = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(create_body),
    )
    assert_eq(replay.status, 201, msg=replay.body)
    let replay_body = as_object(parse_json(replay.body))
    assert_eq(field_string(replay_body, "session"), "files-demo")
    assert_eq(field_bool(replay_body, "replayed"), true)
    assert_eq(calls.length(), started_calls)

    // A create without an explicit session id resolves the id before materializing.
    let extra_id = files_upload_text(port, "extra.txt", "extra\n")
    let generated = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"read extra\",\"allow_shell\":true,\"sources\":[{\"kind\":\"upload\",\"upload_id\":\"" +
        extra_id +
        "\"}]}",
      ),
    )
    assert_eq(generated.status, 201, msg=generated.body)
    let generated_body = as_object(parse_json(generated.body))
    let generated_session = field_string(generated_body, "session")
    assert_true(generated_session.length() > 0)
    let generated_seed = read_text_or_empty(
      files_path(home, "workspaces/" + generated_session + "/sources/extra.txt"),
    )
    assert_eq(generated_seed, "extra\n")

    // A tampered copy in the agent-writable session directory is ignored: the list reads
    // the `sources` rows in console.db.
    write_at(
      files_path(home, "sessions/files-demo/sources.json"),
      "{\"version\":1,\"session\":\"files-demo\",\"mode\":\"files\",\"sources\":[]}",
    )
    // Sources list: envelope + exact fields (created_at is Unix seconds).
    let listed = request_ok(
      port,
      "GET",
      "/api/sessions/files-demo/sources",
      token,
      None,
      None,
    )
    assert_eq(listed.status, 200, msg=listed.body)
    let listed_body = as_object(parse_json(listed.body))
    assert_eq(field_string(listed_body, "session"), "files-demo")
    let sources_decoy = read_text_or_empty(
      files_path(home, "sessions/files-demo/sources.json"),
    )
    assert_true(
      sources_decoy.contains("\"sources\":[]"),
      msg="the session-dir decoy must not be rewritten: " + sources_decoy,
    )
    let items = as_array(listed_body.get("sources").unwrap())
    assert_eq(items.length(), 2)
    assert_eq(files_db_sources(home, "files-demo").length(), 2)
    let mut notes_source : Map[String, @json.Json]? = None
    for item in items {
      let obj = as_object(item)
      if field_string(obj, "original_name") == "notes.txt" {
        notes_source = Some(obj)
      }
    }
    let src = match notes_source {
      Some(value) => value
      None => fail("notes source not listed: " + listed.body)
    }
    let sid = field_string(src, "id")
    assert_true(sid.has_prefix("src_"))
    assert_eq(field_string(src, "kind"), "upload")
    assert_eq(field_string(src, "title"), "notes.txt")
    assert_eq(field_string(src, "path"), "sources/notes.txt")
    assert_eq(field_int(src, "bytes"), 11)
    assert_eq(field_string(src, "sha256"), files_sha256("hello world"))
    assert_true(field_int(src, "created_at") > 0)

    // Source download: attachment, exact bytes, nosniff; HEAD has headers only.
    let content = request_ok(
      port,
      "GET",
      "/api/sessions/files-demo/sources/" + sid + "/content",
      token,
      None,
      None,
    )
    assert_eq(content.status, 200, msg=content.body)
    assert_eq(content.body, "hello world")
    assert_eq(header_of(content, "content-type"), "application/octet-stream")
    assert_eq(header_of(content, "content-length"), "11")
    assert_eq(header_of(content, "x-content-type-options"), "nosniff")
    assert_eq(
      header_of(content, "content-disposition"),
      "attachment; filename*=UTF-8''notes.txt",
    )
    let content_head = request_ok(
      port,
      "HEAD",
      "/api/sessions/files-demo/sources/" + sid + "/content",
      token,
      None,
      None,
    )
    assert_eq(content_head.status, 200)
    assert_eq(content_head.body, "")
    assert_eq(header_of(content_head, "content-length"), "11")
    let missing_source = request_ok(
      port,
      "GET",
      "/api/sessions/files-demo/sources/src_000000000000000000000000/content",
      token,
      None,
      None,
    )
    assert_eq(missing_source.status, 404, msg=missing_source.body)
    let bad_source = request_ok(
      port,
      "GET",
      "/api/sessions/files-demo/sources/not-an-id/content",
      token,
      None,
      None,
    )
    assert_eq(bad_source.status, 400)
    let bad_source_head = request_ok(
      port,
      "HEAD",
      "/api/sessions/files-demo/sources/not-an-id/content",
      token,
      None,
      None,
    )
    assert_eq(bad_source_head.status, 400)

    // A session with no source rows lists an empty array; an unknown session is 404.
    @fs.mkdir(
      files_path(home, "sessions/plain"),
      recursive=true,
      allow_existing=true,
    )
    let empty = request_ok(
      port,
      "GET",
      "/api/sessions/plain/sources",
      token,
      None,
      None,
    )
    assert_eq(empty.status, 200, msg=empty.body)
    assert_eq(
      as_array(as_object(parse_json(empty.body)).get("sources").unwrap()).length(),
      0,
    )
    let unknown_session = request_ok(
      port,
      "GET",
      "/api/sessions/nope/sources",
      token,
      None,
      None,
    )
    assert_eq(unknown_session.status, 404)

    // The workspace tree sees the seeded working copy; no diff yet.
    let tree = request_ok(
      port,
      "GET",
      "/api/sessions/files-demo/workspace",
      token,
      None,
      None,
    )
    assert_eq(tree.status, 200, msg=tree.body)
    let tree_body = as_object(parse_json(tree.body))
    assert_eq(field_string(tree_body, "session"), "files-demo")
    assert_eq(field_string(tree_body, "root"), "work")
    assert_eq(field_bool(tree_body, "running"), true)
    assert_eq(field_bool(tree_body, "diff"), false)
    let entries = as_array(tree_body.get("entries").unwrap())
    let paths : Array[String] = []
    for entry in entries {
      paths.push(field_string(as_object(entry), "path"))
    }
    assert_true(paths.contains("sources/notes.txt"), msg=paths.join(","))
    assert_true(paths.contains("sources/docs/plan.md"), msg=paths.join(","))

    // No diff has been written for a just-started session: 404 JSON.
    let no_diff = request_ok(
      port,
      "GET",
      "/api/sessions/files-demo/diff",
      token,
      None,
      None,
    )
    assert_eq(no_diff.status, 404, msg=no_diff.body)
    assert_true(files_error(no_diff).contains("no diff"))
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "a failed launch rolls the seed back, keeps staging, and audits attach false" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-files-create-fail")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let config = files_socket_config(home, key_file)
  let settings = launcher_settings_from(config)
  let exchange = async fn(
    request : @launcher.SocketRequest,
  ) -> Result[@launcher.SocketResponse, String] {
    let _ = @async.sleep(0)
    let _ = request
    Ok(@launcher.SocketResponse::{
      status: 500,
      body: "{\"message\":\"runtime exploded\"}",
    })
  }
  let launcher = @launcher.Launcher::Socket(
    @launcher.SocketLauncher::with_exchange(
      settings,
      home,
      @core.join_path(home, "audit/usage.jsonl"),
      exchange,
    ),
  )
  with_configured_app(config, launcher, port => {
    let token = Some(TOKEN)
    let upload_id = files_upload_text(port, "fail.txt", "do not lose me\n")
    let created = request_ok(
      port,
      "POST",
      "/api/sessions",
      token,
      Some("application/json"),
      Some(
        "{\"task\":\"fail please\",\"session\":\"files-fail\",\"allow_shell\":true,\"sources\":[{\"kind\":\"upload\",\"upload_id\":\"" +
        upload_id +
        "\"}]}",
      ),
    )
    assert_eq(created.status, 500, msg=created.body)
    assert_true(files_error(created).contains("could not start the session"))
    // The seed and DB rows materialized for a session that never started are gone.
    let seed_gone = files_exists(files_path(home, "workspaces/files-fail"))
    assert_true(!seed_gone)
    assert_eq(files_db_mode(home, "files-fail"), None)
    assert_eq(files_db_sources(home, "files-fail").length(), 0)
    assert_true(
      !files_exists(files_path(home, "files/files-fail/sources.json")),
    )
    let old_meta_gone = files_exists(
      files_path(home, "sessions/files-fail/sources.json"),
    )
    assert_true(!old_meta_gone)
    // Staging stays for a retry: both meta.json and blob are still there.
    let meta_kept = files_exists(
      files_path(home, "uploads/" + upload_id + "/meta.json"),
    )
    assert_true(meta_kept)
    let blob_kept = files_exists(
      files_path(home, "uploads/" + upload_id + "/blob"),
    )
    assert_true(blob_kept)
    // Audit: attach false for the resolved session; a supplied id also gets launch false.
    let attach_failed = files_audited(home, "attach", "files-fail", false)
    assert_true(attach_failed)
    let launch_failed = files_audited(home, "launch", "files-fail", false)
    assert_true(launch_failed)
    let launch_ok = files_audited(home, "launch", "files-fail", true)
    assert_true(!launch_ok)
    // No launch row was written for the failed session.
    let launches = files_launch_rows(home).join("\n")
    assert_true(!launches.contains("files-fail"))
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "create with sources enforces the source count limit (409)" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-files-create-limit")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  let token = Some(TOKEN)
  with_configured_app(
    files_socket_config(home, key_file),
    @launcher.Launcher::Noop,
    port => {
      let first = files_upload_text(port, "a.txt", "aa")
      let second = files_upload_text(port, "b.txt", "bb")
      @env.set_env_var("LIMES_MAX_SOURCES", "1")
      defer @env.unset_env_var("LIMES_MAX_SOURCES")
      let created = request_ok(
        port,
        "POST",
        "/api/sessions",
        token,
        Some("application/json"),
        Some(
          "{\"task\":\"read\",\"session\":\"files-count\",\"allow_shell\":true,\"sources\":[{\"kind\":\"upload\",\"upload_id\":\"" +
          first +
          "\"},{\"kind\":\"upload\",\"upload_id\":\"" +
          second +
          "\"}]}",
        ),
      )
      assert_eq(created.status, 409, msg=created.body)
      assert_true(files_error(created).contains("LIMES_MAX_SOURCES"))
      let seed_gone = files_exists(files_path(home, "workspaces/files-count"))
      assert_true(!seed_gone)
      @env.unset_env_var("LIMES_MAX_SOURCES")
    },
  )
  @env.unset_env_var("LIMES_MAX_SOURCES")
  @fs.remove(home, recursive=true, allow_missing=true)
}

// --- workspace tree, safe previews, downloads and diff --------------------------------------

///|
async fn files_write_bytes(home : String, rel : String, bytes : Bytes) -> Unit {
  let path = files_path(home, rel)
  match path.rev_find("/") {
    Some(index) => {
      let parent = path[:index].to_owned()
      @fs.mkdir(parent, recursive=true, allow_existing=true)
    }
    None => ()
  }
  @fs.write_binary(path, bytes) catch {
    error => fail("write " + rel + ": " + error.to_string())
  }
}

///|
async test "workspace tree, safe previews, downloads and diff" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-files-workspace")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  files_seed_session(home, "fixture")
  write_at(files_path(home, "ephemeral/fixture/work/my file.txt"), "spaced\n")
  let png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR"
  files_write_bytes(home, "ephemeral/fixture/work/image.png", png)
  files_write_bytes(
    home, "ephemeral/fixture/work/secret.bin", b"\x00\x01\x02\x03",
  )
  write_at(files_path(home, "outside.txt"), "OUTSIDE-SECRET")
  let link_created = test_try_symlink(
    files_path(home, "outside.txt"),
    files_path(home, "ephemeral/fixture/work/link.txt"),
  )
  // A seed-only session (no working copy yet): the tree is rooted at the seed.
  @fs.mkdir(
    files_path(home, "sessions/seedonly"),
    recursive=true,
    allow_existing=true,
  )
  write_at(files_path(home, "workspaces/seedonly/seed.txt"), "seed\n")
  // A session directory with neither root has no workspace.
  @fs.mkdir(
    files_path(home, "sessions/empty"),
    recursive=true,
    allow_existing=true,
  )
  with_configured_app(config_token(home), @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // Tree: working copy root, heavy dirs skipped, symlink not listed or followed.
    let tree = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/workspace",
      token,
      None,
      None,
    )
    assert_eq(tree.status, 200, msg=tree.body)
    let tree_body = as_object(parse_json(tree.body))
    assert_eq(field_string(tree_body, "session"), "fixture")
    assert_eq(field_string(tree_body, "root"), "work")
    assert_eq(field_bool(tree_body, "running"), false)
    assert_eq(field_bool(tree_body, "diff"), true)
    assert_eq(field_bool(tree_body, "truncated"), false)
    let paths : Array[String] = []
    for entry in as_array(tree_body.get("entries").unwrap()) {
      paths.push(field_string(as_object(entry), "path"))
    }
    assert_true(paths.contains("hello.txt"), msg=paths.join(","))
    assert_true(paths.contains("my file.txt"))
    assert_true(paths.contains("outputs/report.md"))
    assert_true(paths.contains("image.png"))
    assert_true(!paths.contains("seed.txt"))
    // Windows without the symlink privilege cannot create the fixture link.
    if link_created {
      assert_true(!paths.contains("link.txt"), msg="symlinks are skipped")
    }
    assert_true(!paths.contains(".git/config"), msg=".git is not descended")
    let skipped : Array[String] = []
    for item in as_array(tree_body.get("skipped").unwrap()) {
      match item {
        @json.Json::String(value) => skipped.push(value)
        _ => fail("skipped entries must be strings: " + tree.body)
      }
    }
    assert_true(skipped.contains(".git"), msg=skipped.join(","))
    assert_true(skipped.contains("skipme/node_modules"), msg=skipped.join(","))
    let head = request_ok(
      port,
      "HEAD",
      "/api/sessions/fixture/workspace",
      token,
      None,
      None,
    )
    assert_eq(head.status, 200)
    assert_eq(head.body, "")
    assert_eq(header_of(head, "content-length"), tree.body.length().to_string())

    // Seed-only root and "no workspace" 404s.
    let seed = request_ok(
      port,
      "GET",
      "/api/sessions/seedonly/workspace",
      token,
      None,
      None,
    )
    assert_eq(seed.status, 200, msg=seed.body)
    assert_eq(field_string(as_object(parse_json(seed.body)), "root"), "seed")
    let empty = request_ok(
      port,
      "GET",
      "/api/sessions/empty/workspace",
      token,
      None,
      None,
    )
    assert_eq(empty.status, 404, msg=empty.body)
    let unknown = request_ok(
      port,
      "GET",
      "/api/sessions/nope/workspace",
      token,
      None,
      None,
    )
    assert_eq(unknown.status, 404, msg=unknown.body)

    // Text preview: inline, UTF-8 text/plain, escaped by the UI, nosniff.
    let hello = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/workspace/file?path=hello.txt",
      token,
      None,
      None,
    )
    assert_eq(hello.status, 200, msg=hello.body)
    assert_eq(hello.body, "hello\n")
    assert_eq(header_of(hello, "content-type"), "text/plain; charset=utf-8")
    assert_eq(
      header_of(hello, "content-disposition"),
      "inline; filename*=UTF-8''hello.txt",
    )
    assert_eq(header_of(hello, "x-content-type-options"), "nosniff")
    assert_eq(header_of(hello, "content-length"), "6")
    let hello_head = request_ok(
      port,
      "HEAD",
      "/api/sessions/fixture/workspace/file?path=hello.txt",
      token,
      None,
      None,
    )
    assert_eq(hello_head.status, 200)
    assert_eq(hello_head.body, "")
    assert_eq(
      header_of(hello_head, "content-type"),
      "text/plain; charset=utf-8",
    )
    assert_eq(header_of(hello_head, "content-length"), "6")

    // Download: attachment + octet-stream, same bytes; HEAD from metadata only.
    let download = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/workspace/file?path=hello.txt&download=1",
      token,
      None,
      None,
    )
    assert_eq(download.status, 200, msg=download.body)
    assert_eq(download.body, "hello\n")
    assert_eq(header_of(download, "content-type"), "application/octet-stream")
    assert_eq(
      header_of(download, "content-disposition"),
      "attachment; filename*=UTF-8''hello.txt",
    )
    let download_head = request_ok(
      port,
      "HEAD",
      "/api/sessions/fixture/workspace/file?path=hello.txt&download=1",
      token,
      None,
      None,
    )
    assert_eq(download_head.status, 200)
    assert_eq(download_head.body, "")
    assert_eq(
      header_of(download_head, "content-type"),
      "application/octet-stream",
    )
    assert_eq(header_of(download_head, "content-length"), "6")

    // Query decoding: %20 and %2F; the decoded path is normalized by the launcher.
    let spaced = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/workspace/file?path=my%20file.txt",
      token,
      None,
      None,
    )
    assert_eq(spaced.status, 200, msg=spaced.body)
    assert_eq(spaced.body, "spaced\n")
    let nested = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/workspace/file?path=outputs%2Freport.md",
      token,
      None,
      None,
    )
    assert_eq(nested.status, 200, msg=nested.body)
    assert_eq(nested.body, "# Report\n")
    let seed_file = request_ok(
      port,
      "GET",
      "/api/sessions/seedonly/workspace/file?path=seed.txt",
      token,
      None,
      None,
    )
    assert_eq(seed_file.status, 200, msg=seed_file.body)
    assert_eq(seed_file.body, "seed\n")

    // Raster image preview by extension + magic; secret.bin is download-only (415).
    let image = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/workspace/file?path=image.png",
      token,
      None,
      None,
    )
    assert_eq(image.status, 200)
    assert_eq(header_of(image, "content-type"), "image/png")
    assert_eq(
      header_of(image, "content-disposition"),
      "inline; filename*=UTF-8''image.png",
    )
    assert_eq(header_of(image, "content-length"), png.length().to_string())
    let image_head = request_ok(
      port,
      "HEAD",
      "/api/sessions/fixture/workspace/file?path=image.png",
      token,
      None,
      None,
    )
    assert_eq(image_head.status, 200)
    assert_eq(header_of(image_head, "content-type"), "image/png")
    let secret = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/workspace/file?path=secret.bin",
      token,
      None,
      None,
    )
    assert_eq(secret.status, 415, msg=secret.body)
    assert_eq(
      files_error(secret),
      "preview is not available for this file type; use download",
    )
    let secret_head = request_ok(
      port,
      "HEAD",
      "/api/sessions/fixture/workspace/file?path=secret.bin",
      token,
      None,
      None,
    )
    assert_eq(secret_head.status, 415)
    let secret_download = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/workspace/file?path=secret.bin&download=1",
      token,
      None,
      None,
    )
    assert_eq(secret_download.status, 200)
    assert_eq(header_of(secret_download, "content-length"), "4")

    // Traversal, absolute paths, dot segments, symlinks and malformed queries are 400s
    // and never leak the outside file; a missing file is a 404.
    for
      query in [
        "?path=../outside.txt", "?path=..%2F..%2Fetc%2Fpasswd", "?path=%2Fetc%2Fpasswd",
        "?path=.", "?path=outputs/../hello.txt", "?path=a//b.txt", "?path=", "",
        "?path=hello.txt&download=yes",
      ] {
      let bad = request_ok(
        port,
        "GET",
        "/api/sessions/fixture/workspace/file" + query,
        token,
        None,
        None,
      )
      assert_eq(bad.status, 400, msg=query + " -> " + bad.body)
      assert_true(!bad.body.contains("OUTSIDE-SECRET"))
    }
    let link = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/workspace/file?path=link.txt",
      token,
      None,
      None,
    )
    if link_created {
      assert_eq(link.status, 400, msg=link.body)
    } else {
      assert_eq(
        link.status,
        404,
        msg="no symlink fixture on this Windows host: " + link.body,
      )
    }
    assert_true(!link.body.contains("OUTSIDE-SECRET"))
    let missing_file = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/workspace/file?path=missing.txt",
      token,
      None,
      None,
    )
    assert_eq(missing_file.status, 404, msg=missing_file.body)
    let missing_file_head = request_ok(
      port,
      "HEAD",
      "/api/sessions/fixture/workspace/file?path=missing.txt",
      token,
      None,
      None,
    )
    assert_eq(missing_file_head.status, 404)
    let bad_session = request_ok(
      port,
      "GET",
      "/api/sessions/..%2Foutside/workspace/file?path=hello.txt",
      token,
      None,
      None,
    )
    assert_eq(bad_session.status, 400, msg=bad_session.body)
    let unknown_file = request_ok(
      port,
      "GET",
      "/api/sessions/nope/workspace/file?path=hello.txt",
      token,
      None,
      None,
    )
    assert_eq(unknown_file.status, 404, msg=unknown_file.body)

    // Diff: text/plain with the host-written file; HEAD has no body; absent diff is 404.
    let diff = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/diff",
      token,
      None,
      None,
    )
    assert_eq(diff.status, 200, msg=diff.body)
    assert_eq(header_of(diff, "content-type"), "text/plain; charset=utf-8")
    assert_true(diff.body.contains("diff --git a/hello.txt b/hello.txt"))
    assert_true(diff.body.contains("+hello"))
    let diff_head = request_ok(
      port,
      "HEAD",
      "/api/sessions/fixture/diff",
      token,
      None,
      None,
    )
    assert_eq(diff_head.status, 200)
    assert_eq(diff_head.body, "")
    assert_eq(
      header_of(diff_head, "content-length"),
      diff.body.length().to_string(),
    )
    let no_diff = request_ok(
      port,
      "GET",
      "/api/sessions/seedonly/diff",
      token,
      None,
      None,
    )
    assert_eq(no_diff.status, 404, msg=no_diff.body)
    let no_diff_head = request_ok(
      port,
      "HEAD",
      "/api/sessions/seedonly/diff",
      token,
      None,
      None,
    )
    assert_eq(no_diff_head.status, 404)
    assert_true(files_error(no_diff).contains("no diff"))
    let unknown_diff = request_ok(
      port,
      "GET",
      "/api/sessions/nope/diff",
      token,
      None,
      None,
    )
    assert_eq(unknown_diff.status, 404)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "workspace tree depth, entry and preview limits come from the environment" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-files-workspace-limits")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  files_seed_session(home, "fixture")
  write_at(files_path(home, "ephemeral/fixture/work/aaa.txt"), "a")
  write_at(files_path(home, "ephemeral/fixture/work/deep/b/c.txt"), "c")
  with_configured_app(config_token(home), @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // LIMES_MAX_TREE_ENTRIES=1: at most one entry, truncated flag set.
    @env.set_env_var("LIMES_MAX_TREE_ENTRIES", "1")
    defer @env.unset_env_var("LIMES_MAX_TREE_ENTRIES")
    let tree = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/workspace",
      token,
      None,
      None,
    )
    assert_eq(tree.status, 200, msg=tree.body)
    let tree_body = as_object(parse_json(tree.body))
    assert_eq(as_array(tree_body.get("entries").unwrap()).length(), 1)
    assert_eq(field_bool(tree_body, "truncated"), true)
    @env.unset_env_var("LIMES_MAX_TREE_ENTRIES")

    // LIMES_MAX_TREE_DEPTH=1: `deep/` is listed at depth 1, its child would be depth 2.
    @env.set_env_var("LIMES_MAX_TREE_DEPTH", "1")
    defer @env.unset_env_var("LIMES_MAX_TREE_DEPTH")
    let shallow = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/workspace",
      token,
      None,
      None,
    )
    assert_eq(shallow.status, 200, msg=shallow.body)
    let shallow_body = as_object(parse_json(shallow.body))
    assert_eq(field_bool(shallow_body, "truncated"), true)
    let shallow_paths : Array[String] = []
    for entry in as_array(shallow_body.get("entries").unwrap()) {
      shallow_paths.push(field_string(as_object(entry), "path"))
    }
    assert_true(shallow_paths.contains("deep"), msg=shallow_paths.join(","))
    assert_true(!shallow_paths.contains("deep/b"), msg=shallow_paths.join(","))
    @env.unset_env_var("LIMES_MAX_TREE_DEPTH")

    // LIMES_MAX_PREVIEW_BYTES=3: a 6-byte text file is too large to preview (413) for
    // both GET and HEAD, but still downloads.
    @env.set_env_var("LIMES_MAX_PREVIEW_BYTES", "3")
    defer @env.unset_env_var("LIMES_MAX_PREVIEW_BYTES")
    let too_large = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/workspace/file?path=hello.txt",
      token,
      None,
      None,
    )
    assert_eq(too_large.status, 413, msg=too_large.body)
    assert_eq(
      files_error(too_large),
      "file is too large to preview; download it",
    )
    let too_large_head = request_ok(
      port,
      "HEAD",
      "/api/sessions/fixture/workspace/file?path=hello.txt",
      token,
      None,
      None,
    )
    assert_eq(too_large_head.status, 413)
    let still_downloads = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/workspace/file?path=hello.txt&download=1",
      token,
      None,
      None,
    )
    assert_eq(still_downloads.status, 200)
    assert_eq(still_downloads.body, "hello\n")
    @env.unset_env_var("LIMES_MAX_PREVIEW_BYTES")
  })
  @env.unset_env_var("LIMES_MAX_TREE_ENTRIES")
  @env.unset_env_var("LIMES_MAX_TREE_DEPTH")
  @env.unset_env_var("LIMES_MAX_PREVIEW_BYTES")
  @fs.remove(home, recursive=true, allow_missing=true)
}

// --- artifacts -----------------------------------------------------------------------------

///|
async test "artifacts snapshot outputs lazily, pins files, downloads with audit and previews" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-files-artifacts")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  files_seed_session(home, "fixture")
  let png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR"
  files_write_bytes(home, "ephemeral/fixture/work/image.png", png)
  files_write_bytes(
    home, "ephemeral/fixture/work/secret.bin", b"\x00\x01\x02\x03",
  )
  // A naturally finished (stopped) session snapshots; a running one does not.
  @fs.mkdir(
    files_path(home, "sessions/running"),
    recursive=true,
    allow_existing=true,
  )
  write_at(files_path(home, "ephemeral/running/work/outputs/new.md"), "new\n")
  // A session that finished naturally carries a terminal meta.json status, not a stop
  // marker row in console.db; it must still snapshot (the launcher's running rule).
  @fs.mkdir(
    files_path(home, "sessions/finished"),
    recursive=true,
    allow_existing=true,
  )
  write_at(
    files_path(home, "sessions/finished/meta.json"),
    "{\"session\":\"finished\",\"status\":\"done\"}",
  )
  write_at(
    files_path(home, "ephemeral/finished/work/outputs/final.md"),
    "final\n",
  )
  // A seed-only session can pin from the seed root.
  @fs.mkdir(
    files_path(home, "sessions/seedonly"),
    recursive=true,
    allow_existing=true,
  )
  write_at(files_path(home, "workspaces/seedonly/seed.txt"), "seed\n")
  for
    record in [
      "{\"ts\":100,\"session\":\"fixture\",\"backend\":\"local\",\"task\":\"tidy\",\"containers\":[],\"owner\":\"operator\",\"stopped_at\":150}",
      "{\"ts\":100,\"session\":\"running\",\"backend\":\"local\",\"task\":\"tidy\",\"containers\":[],\"owner\":\"operator\"}",
      "{\"ts\":100,\"session\":\"finished\",\"backend\":\"local\",\"task\":\"tidy\",\"containers\":[],\"owner\":\"operator\"}",
      "{\"ts\":100,\"session\":\"seedonly\",\"backend\":\"local\",\"task\":\"tidy\",\"containers\":[],\"owner\":\"operator\",\"stopped_at\":150}",
    ] {
    files_append_launch(home, record)
  }
  with_configured_app(config_token(home), @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // Lazy snapshot of the stopped session's outputs/: one artifact, snapshot file present.
    let listed = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/artifacts",
      token,
      None,
      None,
    )
    assert_eq(listed.status, 200, msg=listed.body)
    let listed_body = as_object(parse_json(listed.body))
    assert_eq(field_string(listed_body, "session"), "fixture")
    let arts = as_array(listed_body.get("artifacts").unwrap())
    assert_eq(arts.length(), 1)
    let report = as_object(arts[0])
    let report_id = field_string(report, "id")
    assert_true(report_id.has_prefix("art_"))
    assert_eq(field_string(report, "title"), "report.md")
    assert_eq(field_string(report, "path"), "outputs/report.md")
    assert_eq(field_int(report, "bytes"), 9)
    assert_eq(field_string(report, "sha256"), files_sha256("# Report\n"))
    assert_eq(field_string(report, "from"), "outputs")
    assert_true(field_int(report, "created_at") > 0)
    let snapshot = read_text_or_empty(
      files_path(
        home,
        "files/fixture/artifacts/" + report_id + "/outputs/report.md",
      ),
    )
    assert_eq(snapshot, "# Report\n")
    let artifact_rows = files_db_artifacts(home, "fixture")
    assert_eq(artifact_rows.length(), 1)
    assert_eq(artifact_rows[0].id, report_id)
    assert_eq(artifact_rows[0].path, "outputs/report.md")
    // Host facts: rows in console.db; the legacy metadata file is not written and nothing
    // lands in the agent-writable session directory.
    assert_true(!files_exists(files_path(home, "files/fixture/artifacts.json")))
    let old_meta = files_exists(
      files_path(home, "sessions/fixture/artifacts.json"),
    )
    assert_true(!old_meta)
    // Listing again is idempotent: same id, no duplicate.
    let again = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/artifacts",
      token,
      None,
      None,
    )
    let again_body = as_object(parse_json(again.body))
    assert_eq(as_array(again_body.get("artifacts").unwrap()).length(), 1)
    assert_eq(
      field_string(
        as_object(as_array(again_body.get("artifacts").unwrap())[0]),
        "id",
      ),
      report_id,
    )
    // A running session is not snapshotted: its outputs are still being written. A
    // tampered artifacts.json in the agent-writable session directory is ignored: the
    // session has no artifact rows in console.db, so the list is empty.
    write_at(
      files_path(home, "sessions/running/artifacts.json"),
      "{\"version\":1,\"session\":\"running\",\"artifacts\":[{\"id\":\"art_000000000000000000000000\",\"title\":\"fake\",\"path\":\"outputs/fake.md\",\"bytes\":1,\"sha256\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"from\":\"pinned\",\"created_at\":1}]}",
    )
    let running = request_ok(
      port,
      "GET",
      "/api/sessions/running/artifacts",
      token,
      None,
      None,
    )
    assert_eq(running.status, 200, msg=running.body)
    assert_eq(
      as_array(as_object(parse_json(running.body)).get("artifacts").unwrap()).length(),
      0,
    )
    assert_eq(files_db_artifacts(home, "running").length(), 0)
    assert_true(!files_exists(files_path(home, "files/running/artifacts.json")))
    let running_decoy = read_text_or_empty(
      files_path(home, "sessions/running/artifacts.json"),
    )
    assert_true(
      running_decoy.contains("\"title\":\"fake\""),
      msg="the session-dir decoy must not be rewritten: " + running_decoy,
    )
    // A naturally finished session (meta status "done", no stopped_at) is snapshotted.
    let finished = request_ok(
      port,
      "GET",
      "/api/sessions/finished/artifacts",
      token,
      None,
      None,
    )
    assert_eq(finished.status, 200, msg=finished.body)
    let finished_arts = as_array(
      as_object(parse_json(finished.body)).get("artifacts").unwrap(),
    )
    assert_eq(finished_arts.length(), 1)
    let final_art = as_object(finished_arts[0])
    assert_eq(field_string(final_art, "path"), "outputs/final.md")
    assert_eq(field_string(final_art, "from"), "outputs")
    let final_snapshot = read_text_or_empty(
      files_path(
        home,
        "files/finished/artifacts/" +
        field_string(final_art, "id") +
        "/outputs/final.md",
      ),
    )
    assert_eq(final_snapshot, "final\n")

    // Pin a workspace file: 201 created, immutable snapshot at the workspace-relative path.
    let pinned = request_ok(
      port,
      "POST",
      "/api/sessions/fixture/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"notes.txt\",\"title\":\"My notes\"}"),
    )
    assert_eq(pinned.status, 201, msg=pinned.body)
    let pinned_body = as_object(parse_json(pinned.body))
    assert_eq(field_bool(pinned_body, "created"), true)
    let notes_art = as_object(pinned_body.get("artifact").unwrap())
    let notes_aid = field_string(notes_art, "id")
    assert_eq(field_string(notes_art, "from"), "pinned")
    assert_eq(field_string(notes_art, "path"), "notes.txt")
    assert_eq(field_string(notes_art, "title"), "My notes")
    assert_eq(field_int(notes_art, "bytes"), 11)
    assert_eq(field_string(notes_art, "sha256"), files_sha256("some notes\n"))
    let notes_snapshot = read_text_or_empty(
      files_path(home, "files/fixture/artifacts/" + notes_aid + "/notes.txt"),
    )
    assert_eq(notes_snapshot, "some notes\n")
    // Pinning the same path+content again returns the existing artifact (200, created false).
    let pinned_again = request_ok(
      port,
      "POST",
      "/api/sessions/fixture/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"notes.txt\",\"title\":\"My notes\"}"),
    )
    assert_eq(pinned_again.status, 200, msg=pinned_again.body)
    let pinned_again_body = as_object(parse_json(pinned_again.body))
    assert_eq(field_bool(pinned_again_body, "created"), false)
    assert_eq(
      field_string(as_object(pinned_again_body.get("artifact").unwrap()), "id"),
      notes_aid,
    )
    // Pinning a file that is already an outputs artifact creates a separate pinned one.
    let pin_output = request_ok(
      port,
      "POST",
      "/api/sessions/fixture/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"outputs/report.md\"}"),
    )
    assert_eq(pin_output.status, 201, msg=pin_output.body)
    let pin_output_body = as_object(parse_json(pin_output.body))
    let pinned_report = as_object(pin_output_body.get("artifact").unwrap())
    let pinned_report_id = field_string(pinned_report, "id")
    assert_true(pinned_report_id != report_id)
    assert_eq(field_string(pinned_report, "from"), "pinned")
    assert_eq(field_string(pinned_report, "title"), "report.md")
    let pin_output_again = request_ok(
      port,
      "POST",
      "/api/sessions/fixture/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"outputs/report.md\"}"),
    )
    assert_eq(pin_output_again.status, 200, msg=pin_output_again.body)
    // Pin an image and a binary for the preview policy checks below.
    let pin_image = request_ok(
      port,
      "POST",
      "/api/sessions/fixture/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"image.png\"}"),
    )
    assert_eq(pin_image.status, 201, msg=pin_image.body)
    let image_aid = field_string(
      as_object(as_object(parse_json(pin_image.body)).get("artifact").unwrap()),
      "id",
    )
    let pin_secret = request_ok(
      port,
      "POST",
      "/api/sessions/fixture/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"secret.bin\"}"),
    )
    assert_eq(pin_secret.status, 201, msg=pin_secret.body)
    let secret_aid = field_string(
      as_object(as_object(parse_json(pin_secret.body)).get("artifact").unwrap()),
      "id",
    )
    // A seed-only session pins from the seed root.
    let pin_seed = request_ok(
      port,
      "POST",
      "/api/sessions/seedonly/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"seed.txt\"}"),
    )
    assert_eq(pin_seed.status, 201, msg=pin_seed.body)
    let seed_art = as_object(
      as_object(parse_json(pin_seed.body)).get("artifact").unwrap(),
    )
    assert_eq(field_string(seed_art, "path"), "seed.txt")
    assert_eq(field_string(seed_art, "from"), "pinned")

    // Pin refusals: missing file 404, bad/empty path 400, malformed body 400, unknown
    // session 404; refusals after a valid session/id are audited as artifact_pin false.
    let pin_missing = request_ok(
      port,
      "POST",
      "/api/sessions/fixture/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"missing.txt\"}"),
    )
    assert_eq(pin_missing.status, 404, msg=pin_missing.body)
    let pin_bad_path = request_ok(
      port,
      "POST",
      "/api/sessions/fixture/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"../outside.txt\"}"),
    )
    assert_eq(pin_bad_path.status, 400, msg=pin_bad_path.body)
    let pin_empty_path = request_ok(
      port,
      "POST",
      "/api/sessions/fixture/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"\"}"),
    )
    assert_eq(pin_empty_path.status, 400, msg=pin_empty_path.body)
    let pin_no_path = request_ok(
      port,
      "POST",
      "/api/sessions/fixture/artifacts",
      token,
      Some("application/json"),
      Some("{}"),
    )
    assert_eq(pin_no_path.status, 400)
    assert_true(files_error(pin_no_path).contains("missing field `path`"))
    let pin_bad_title = request_ok(
      port,
      "POST",
      "/api/sessions/fixture/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"notes.txt\",\"title\":7}"),
    )
    assert_eq(pin_bad_title.status, 400)
    let pin_wrong_ct = request_ok(
      port,
      "POST",
      "/api/sessions/fixture/artifacts",
      token,
      Some("text/plain"),
      Some("{\"path\":\"notes.txt\"}"),
    )
    assert_eq(pin_wrong_ct.status, 400)
    let pin_unknown_session = request_ok(
      port,
      "POST",
      "/api/sessions/nope/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"notes.txt\"}"),
    )
    assert_eq(pin_unknown_session.status, 404)
    let pin_failed_audited = files_audited(
      home, "artifact_pin", "fixture", false,
    )
    assert_true(pin_failed_audited)
    let pin_ok_audited = files_audited(home, "artifact_pin", "fixture", true)
    assert_true(pin_ok_audited)

    // Artifact download: attachment, octet-stream, nosniff, exact bytes; HEAD has headers
    // only; every attempt after a valid session+id is audited.
    let dl = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/artifacts/" + report_id,
      token,
      None,
      None,
    )
    assert_eq(dl.status, 200, msg=dl.body)
    assert_eq(dl.body, "# Report\n")
    assert_eq(header_of(dl, "content-type"), "application/octet-stream")
    assert_eq(
      header_of(dl, "content-disposition"),
      "attachment; filename*=UTF-8''report.md",
    )
    assert_eq(header_of(dl, "x-content-type-options"), "nosniff")
    assert_eq(header_of(dl, "content-length"), "9")
    let dl_head = request_ok(
      port,
      "HEAD",
      "/api/sessions/fixture/artifacts/" + report_id,
      token,
      None,
      None,
    )
    assert_eq(dl_head.status, 200)
    assert_eq(dl_head.body, "")
    assert_eq(header_of(dl_head, "content-length"), "9")
    assert_eq(
      header_of(dl_head, "content-disposition"),
      "attachment; filename*=UTF-8''report.md",
    )
    let dl_ok_audited = files_audited(
      home, "artifact_download", "fixture", true,
    )
    assert_true(dl_ok_audited)
    let dl_missing = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/artifacts/art_000000000000000000000000",
      token,
      None,
      None,
    )
    assert_eq(dl_missing.status, 404, msg=dl_missing.body)
    let dl_missing_head = request_ok(
      port,
      "HEAD",
      "/api/sessions/fixture/artifacts/art_000000000000000000000000",
      token,
      None,
      None,
    )
    assert_eq(dl_missing_head.status, 404)
    let dl_failed_audited = files_audited(
      home, "artifact_download", "fixture", false,
    )
    assert_true(dl_failed_audited)
    let dl_bad_id = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/artifacts/not-an-id",
      token,
      None,
      None,
    )
    assert_eq(dl_bad_id.status, 400)
    let dl_unknown_session = request_ok(
      port,
      "GET",
      "/api/sessions/nope/artifacts/" + report_id,
      token,
      None,
      None,
    )
    assert_eq(dl_unknown_session.status, 404)

    // Artifact previews follow the workspace policy: text and raster inline, everything
    // else 415; HEAD and 404 behave like GET.
    let preview_text = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/artifacts/" + report_id + "/preview",
      token,
      None,
      None,
    )
    assert_eq(preview_text.status, 200, msg=preview_text.body)
    assert_eq(preview_text.body, "# Report\n")
    assert_eq(
      header_of(preview_text, "content-type"),
      "text/plain; charset=utf-8",
    )
    assert_eq(
      header_of(preview_text, "content-disposition"),
      "inline; filename*=UTF-8''report.md",
    )
    assert_eq(header_of(preview_text, "x-content-type-options"), "nosniff")
    assert_eq(header_of(preview_text, "content-length"), "9")
    let preview_head = request_ok(
      port,
      "HEAD",
      "/api/sessions/fixture/artifacts/" + report_id + "/preview",
      token,
      None,
      None,
    )
    assert_eq(preview_head.status, 200)
    assert_eq(preview_head.body, "")
    assert_eq(header_of(preview_head, "content-length"), "9")
    assert_eq(
      header_of(preview_head, "content-type"),
      "text/plain; charset=utf-8",
    )
    let preview_image = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/artifacts/" + image_aid + "/preview",
      token,
      None,
      None,
    )
    assert_eq(preview_image.status, 200, msg=preview_image.body)
    assert_eq(header_of(preview_image, "content-type"), "image/png")
    assert_eq(
      header_of(preview_image, "content-disposition"),
      "inline; filename*=UTF-8''image.png",
    )
    let preview_secret = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/artifacts/" + secret_aid + "/preview",
      token,
      None,
      None,
    )
    assert_eq(preview_secret.status, 415, msg=preview_secret.body)
    assert_eq(
      files_error(preview_secret),
      "preview is not available for this file type; use download",
    )
    let preview_missing = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/artifacts/art_000000000000000000000000/preview",
      token,
      None,
      None,
    )
    assert_eq(preview_missing.status, 404, msg=preview_missing.body)
    let preview_bad_id = request_ok(
      port,
      "GET",
      "/api/sessions/fixture/artifacts/not-an-id/preview",
      token,
      None,
      None,
    )
    assert_eq(preview_bad_id.status, 400)
  })
  @fs.remove(home, recursive=true, allow_missing=true)
}

///|
async test "artifact byte, count and preview limits come from the environment" {
  files_lock()
  defer files_unlock()
  let home = new_home("limes-console-files-artifact-limits")
  let key_file = home + "/provider.key"
  @fs.write_text(key_file, "test-key\n")
  @fs.mkdir(
    files_path(home, "sessions/lims"),
    recursive=true,
    allow_existing=true,
  )
  write_at(files_path(home, "ephemeral/lims/work/a.txt"), "12345")
  write_at(files_path(home, "ephemeral/lims/work/b.txt"), "123456")
  write_at(files_path(home, "ephemeral/lims/work/c.txt"), "abcde")
  files_write_launch(home, "lims", true)
  with_configured_app(config_token(home), @launcher.Launcher::Noop, port => {
    let token = Some(TOKEN)
    // LIMES_MAX_ARTIFACT_BYTES: a 6-byte file cannot be pinned (413).
    @env.set_env_var("LIMES_MAX_ARTIFACT_BYTES", "5")
    defer @env.unset_env_var("LIMES_MAX_ARTIFACT_BYTES")
    let too_big = request_ok(
      port,
      "POST",
      "/api/sessions/lims/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"b.txt\"}"),
    )
    assert_eq(too_big.status, 413, msg=too_big.body)
    assert_true(
      files_error(too_big).contains("artifact limit"),
      msg=too_big.body,
    )
    let ok = request_ok(
      port,
      "POST",
      "/api/sessions/lims/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"a.txt\"}"),
    )
    assert_eq(ok.status, 201, msg=ok.body)
    @env.unset_env_var("LIMES_MAX_ARTIFACT_BYTES")

    // LIMES_MAX_ARTIFACTS: one pinned artifact already; a second is a 409.
    @env.set_env_var("LIMES_MAX_ARTIFACTS", "1")
    defer @env.unset_env_var("LIMES_MAX_ARTIFACTS")
    let too_many = request_ok(
      port,
      "POST",
      "/api/sessions/lims/artifacts",
      token,
      Some("application/json"),
      Some("{\"path\":\"c.txt\"}"),
    )
    assert_eq(too_many.status, 409, msg=too_many.body)
    assert_true(files_error(too_many).contains("limit"), msg=too_many.body)
    @env.unset_env_var("LIMES_MAX_ARTIFACTS")

    // Preview size limit applies to artifacts too (413), downloads still work.
    @env.set_env_var("LIMES_MAX_PREVIEW_BYTES", "3")
    defer @env.unset_env_var("LIMES_MAX_PREVIEW_BYTES")
    let listed = request_ok(
      port,
      "GET",
      "/api/sessions/lims/artifacts",
      token,
      None,
      None,
    )
    assert_eq(listed.status, 200, msg=listed.body)
    let arts = as_array(
      as_object(parse_json(listed.body)).get("artifacts").unwrap(),
    )
    assert_eq(arts.length(), 1)
    let aid = field_string(as_object(arts[0]), "id")
    let preview = request_ok(
      port,
      "GET",
      "/api/sessions/lims/artifacts/" + aid + "/preview",
      token,
      None,
      None,
    )
    assert_eq(preview.status, 413, msg=preview.body)
    assert_eq(files_error(preview), "file is too large to preview; download it")
    let download = request_ok(
      port,
      "GET",
      "/api/sessions/lims/artifacts/" + aid,
      token,
      None,
      None,
    )
    assert_eq(download.status, 200)
    assert_eq(download.body, "12345")
    @env.unset_env_var("LIMES_MAX_PREVIEW_BYTES")
  })
  @env.unset_env_var("LIMES_MAX_ARTIFACT_BYTES")
  @env.unset_env_var("LIMES_MAX_ARTIFACTS")
  @env.unset_env_var("LIMES_MAX_PREVIEW_BYTES")
  @fs.remove(home, recursive=true, allow_missing=true)
}
